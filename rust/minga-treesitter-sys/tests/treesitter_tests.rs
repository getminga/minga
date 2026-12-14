use std::collections::HashSet;
use std::env;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use minga_treesitter_sys::{
    BUILTIN_LANGUAGES, CancellationFlag, DynamicLanguage, DynamicLoadError, InputEdit,
    LANGUAGE_VERSION, LookaheadIterator, MIN_COMPATIBLE_LANGUAGE_VERSION, Point, Query,
    QueryCursor, QueryErrorKind, Range, builtin_language,
};

fn queries_dir() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../priv/queries")
}

fn load_query_with_inherits(lang: &str, kind: &str, depth: usize) -> Option<String> {
    assert!(depth <= 8, "circular query inheritance for {lang}/{kind}");
    let path = queries_dir().join(lang).join(format!("{kind}.scm"));
    let raw = fs::read_to_string(path).ok()?;
    let prefix = "; inherits: ";
    if let Some(rest) = raw.strip_prefix(prefix) {
        let (parents_line, own_query) = match rest.split_once('\n') {
            Some((line, tail)) => (line, tail),
            None => (rest, ""),
        };
        let mut combined = String::new();
        for parent in parents_line
            .split(',')
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            if let Some(parent_src) = load_query_with_inherits(parent, kind, depth + 1) {
                combined.push_str(&parent_src);
                combined.push('\n');
            }
        }
        combined.push_str(own_query);
        Some(combined)
    } else {
        Some(raw)
    }
}

#[test]
fn all_49_builtin_languages_load_and_report_valid_abi_and_counts() {
    assert_eq!(BUILTIN_LANGUAGES.len(), 49);
    let unique: HashSet<&str> = BUILTIN_LANGUAGES.iter().copied().collect();
    assert_eq!(unique.len(), 49);

    let fieldless = [
        "css",
        "graphql",
        "heex",
        "html",
        "kotlin",
        "markdown_inline",
        "scss",
        "toml",
    ];
    for &name in BUILTIN_LANGUAGES {
        let lang = builtin_language(name)
            .unwrap_or_else(|| panic!("builtin_language({name:?}) returned None"));
        let version = lang.version();
        assert!(
            (MIN_COMPATIBLE_LANGUAGE_VERSION..=LANGUAGE_VERSION).contains(&version),
            "{name}: ABI version {version} out of supported range {MIN_COMPATIBLE_LANGUAGE_VERSION}..={LANGUAGE_VERSION}"
        );
        assert!(
            lang.is_parseable(),
            "{name}: expected language to be parseable"
        );
        assert!(
            lang.symbol_count() > 0,
            "{name}: expected non-zero symbol_count"
        );
        assert!(
            lang.state_count() > 0,
            "{name}: expected non-zero state_count"
        );
        if fieldless.contains(&name) {
            assert_eq!(lang.field_count(), 0, "{name}: expected 0 fields");
        } else {
            assert!(
                lang.field_count() > 0,
                "{name}: expected non-zero field_count"
            );
        }
    }

    assert!(builtin_language("nonexistent_language").is_none());
}

#[test]
fn parse_and_incremental_edit_across_representative_languages() {
    // Elixir
    {
        let lang = builtin_language("elixir").expect("elixir");
        let mut parser = minga_treesitter_sys::Parser::new();
        parser.set_language(&lang).expect("set elixir");
        let src1 = "defmodule Foo do\n  def bar(x), do: x + 1\nend\n";
        let mut tree1 = parser.parse_str(src1, None).expect("parse elixir");
        assert!(!tree1.root_node().has_error());

        // Change `x + 1` -> `x + 22`
        let start_byte = src1.find("1\n").expect("1") as u32;
        tree1.edit(&InputEdit {
            start_byte,
            old_end_byte: start_byte + 1,
            new_end_byte: start_byte + 2,
            start_point: Point::new(1, 22),
            old_end_point: Point::new(1, 23),
            new_end_point: Point::new(1, 24),
        });
        let src2 = "defmodule Foo do\n  def bar(x), do: x + 22\nend\n";
        let tree2 = parser
            .parse_str(src2, Some(&tree1))
            .expect("reparse elixir");
        assert!(!tree2.root_node().has_error());
        assert_eq!(tree2.root_node().kind(), "source");
    }

    // Rust
    {
        let lang = builtin_language("rust").expect("rust");
        let mut parser = minga_treesitter_sys::Parser::new();
        parser.set_language(&lang).expect("set rust");
        let src1 = "fn add(a: i32, b: i32) -> i32 { a + b }\n";
        let mut tree1 = parser.parse_str(src1, None).expect("parse rust");
        assert!(!tree1.root_node().has_error());
        let fn_node = tree1.root_node().named_child(0).expect("fn item");
        assert_eq!(fn_node.kind(), "function_item");
        let name_node = fn_node.child_by_field_name("name").expect("name field");
        assert_eq!(name_node.utf8_text(src1.as_bytes()).expect("utf8"), "add");

        // Rename `add` -> `sum`
        let start = name_node.start_byte();
        let end = name_node.end_byte();
        tree1.edit(&InputEdit {
            start_byte: start,
            old_end_byte: end,
            new_end_byte: start + 3,
            start_point: name_node.start_position(),
            old_end_point: name_node.end_position(),
            new_end_point: Point::new(0, start + 3),
        });
        let src2 = "fn sum(a: i32, b: i32) -> i32 { a + b }\n";
        let tree2 = parser.parse_str(src2, Some(&tree1)).expect("reparse rust");
        assert!(!tree2.root_node().has_error());
        let renamed = tree2
            .root_node()
            .named_child(0)
            .expect("fn")
            .child_by_field_name("name")
            .expect("name");
        assert_eq!(renamed.utf8_text(src2.as_bytes()).expect("utf8"), "sum");
    }

    // JSON
    {
        let lang = builtin_language("json").expect("json");
        let mut parser = minga_treesitter_sys::Parser::new();
        parser.set_language(&lang).expect("set json");
        let src1 = "{\"a\": 1, \"b\": [true, false]}\n";
        let mut tree1 = parser.parse_str(src1, None).expect("parse json");
        assert!(!tree1.root_node().has_error());

        let pos = src1.find('1').expect("1") as u32;
        tree1.edit(&InputEdit {
            start_byte: pos,
            old_end_byte: pos + 1,
            new_end_byte: pos + 3,
            start_point: Point::new(0, pos),
            old_end_point: Point::new(0, pos + 1),
            new_end_point: Point::new(0, pos + 3),
        });
        let src2 = "{\"a\": 123, \"b\": [true, false]}\n";
        let tree2 = parser.parse_str(src2, Some(&tree1)).expect("reparse json");
        assert!(!tree2.root_node().has_error());
        assert!(
            !tree1.changed_ranges(&tree2).is_empty()
                || tree2.root_node().end_byte() == src2.len() as u32
        );
    }

    // YAML (external scanner with -fno-sanitize=undefined)
    {
        let lang = builtin_language("yaml").expect("yaml");
        let mut parser = minga_treesitter_sys::Parser::new();
        parser.set_language(&lang).expect("set yaml");
        let src1 = "services:\n  web:\n    port: 8080\n";
        let mut tree1 = parser.parse_str(src1, None).expect("parse yaml");
        assert!(!tree1.root_node().has_error());

        let pos = src1.find("8080").expect("8080") as u32;
        tree1.edit(&InputEdit {
            start_byte: pos,
            old_end_byte: pos + 4,
            new_end_byte: pos + 4,
            start_point: Point::new(2, 10),
            old_end_point: Point::new(2, 14),
            new_end_point: Point::new(2, 14),
        });
        let src2 = "services:\n  web:\n    port: 9090\n";
        let tree2 = parser.parse_str(src2, Some(&tree1)).expect("reparse yaml");
        assert!(!tree2.root_node().has_error());
    }

    // Markdown + Markdown Inline
    {
        let md = builtin_language("markdown").expect("markdown");
        let md_inline = builtin_language("markdown_inline").expect("markdown_inline");
        let mut parser = minga_treesitter_sys::Parser::new();

        parser.set_language(&md).expect("set markdown");
        let md_src = "# Heading\n\nParagraph with *emphasis*.\n";
        let md_tree = parser.parse_str(md_src, None).expect("parse markdown");
        assert!(!md_tree.root_node().has_error());

        let mut cursor = md_tree.root_node().walk();
        assert!(cursor.goto_first_child());
        let mut inline_range = None;
        loop {
            let node = cursor.node();
            if node.kind() == "paragraph"
                && let Some(child) = node.named_child(0)
            {
                inline_range = Some(child.range());
                break;
            }
            if cursor.goto_first_child() {
                continue;
            }
            while !cursor.goto_next_sibling() {
                if !cursor.goto_parent() {
                    break;
                }
            }
            if cursor.depth() == 0 {
                break;
            }
        }
        let range = inline_range.expect("paragraph inline child");
        parser
            .set_language(&md_inline)
            .expect("set markdown_inline");
        parser
            .set_included_ranges(&[Range {
                start_point: range.start_point,
                end_point: range.end_point,
                start_byte: range.start_byte,
                end_byte: range.end_byte,
            }])
            .expect("included ranges");
        let inline_tree = parser
            .parse_str(md_src, None)
            .expect("parse markdown_inline");
        assert!(!inline_tree.root_node().has_error());
        assert_eq!(inline_tree.included_ranges().len(), 1);
        assert!(inline_tree.root_node().to_sexp().contains("emphasis"));
    }

    // C++
    {
        let lang = builtin_language("cpp").expect("cpp");
        let mut parser = minga_treesitter_sys::Parser::new();
        parser.set_language(&lang).expect("set cpp");
        let src1 = "namespace n { int f(int x) { return x + 1; } }\n";
        let mut tree1 = parser.parse_str(src1, None).expect("parse cpp");
        assert!(!tree1.root_node().has_error());

        let pos = src1.find("x + 1").expect("expr") as u32;
        tree1.edit(&InputEdit {
            start_byte: pos + 4,
            old_end_byte: pos + 5,
            new_end_byte: pos + 5,
            start_point: Point::new(0, pos + 4),
            old_end_point: Point::new(0, pos + 5),
            new_end_point: Point::new(0, pos + 5),
        });
        let src2 = "namespace n { int f(int x) { return x + 2; } }\n";
        let tree2 = parser.parse_str(src2, Some(&tree1)).expect("reparse cpp");
        assert!(!tree2.root_node().has_error());
    }
}

#[test]
fn elixir_highlights_query_compiles_and_matches() {
    let lang = builtin_language("elixir").expect("elixir");
    let query_src =
        load_query_with_inherits("elixir", "highlights", 0).expect("elixir highlights.scm");
    let query = Query::new(&lang, &query_src).expect("compile elixir highlights query");
    assert!(query.pattern_count() > 0);
    assert!(query.capture_count() > 0);

    let mut parser = minga_treesitter_sys::Parser::new();
    parser.set_language(&lang).expect("set elixir");
    let source =
        "defmodule Demo do\n  @doc \"hi\"\n  def greet(name), do: \"hello #{name}\"\nend\n";
    let tree = parser.parse_str(source, None).expect("parse elixir");

    let mut cursor = QueryCursor::new();
    let mut seen_captures = HashSet::new();
    {
        let mut matches = cursor.matches(&query, tree.root_node());
        while let Some(m) = matches.next_match() {
            for cap in m.captures() {
                if let Some(name) = query.capture_name(cap.index) {
                    seen_captures.insert(name.to_owned());
                }
            }
        }
    }
    assert!(
        seen_captures.iter().any(|name| name.starts_with("keyword")),
        "expected keyword capture in {seen_captures:?}"
    );
    assert!(
        seen_captures.iter().any(|name| name.starts_with("string")),
        "expected string capture in {seen_captures:?}"
    );

    let mut cap_stream = cursor.captures(&query, tree.root_node());
    let mut capture_count = 0usize;
    while let Some((_m, _idx)) = cap_stream.next_capture() {
        capture_count += 1;
    }
    assert!(capture_count > 0);
}

#[test]
fn all_shipped_highlight_queries_compile_against_builtin_grammars() {
    for &name in BUILTIN_LANGUAGES {
        let Some(query_src) = load_query_with_inherits(name, "highlights", 0) else {
            continue;
        };
        let lang = builtin_language(name).expect("builtin language");
        Query::new(&lang, &query_src).unwrap_or_else(|err| {
            panic!("failed to compile highlights.scm for {name}: {err}");
        });
    }
}

#[test]
fn invalid_query_reports_structured_error() {
    let lang = builtin_language("json").expect("json");
    let err = Query::new(&lang, "(nonexistent_node_xyz) @foo").expect_err("expected error");
    assert_eq!(err.kind, QueryErrorKind::NodeType);

    let syntax_err = Query::new(&lang, "(object").expect_err("expected syntax error");
    assert_eq!(syntax_err.kind, QueryErrorKind::Syntax);
}

#[test]
fn parse_cancellation_and_timeout_stop_unfinished_parse() {
    let lang = builtin_language("json").expect("json");
    let mut parser = minga_treesitter_sys::Parser::new();
    parser.set_language(&lang).expect("set json");

    // Large JSON array so tree-sitter invokes progress_callback multiple times.
    let mut large = String::with_capacity(200_000);
    large.push('[');
    for i in 0..20_000 {
        if i > 0 {
            large.push(',');
        }
        large.push_str("{\"k\":1}");
    }
    large.push(']');

    let flag = CancellationFlag::new();
    flag.cancel();
    assert!(flag.is_cancelled());

    let cancelled = parser.parse_with_cancellation(large.as_bytes(), None, &flag);
    assert!(
        cancelled.is_none(),
        "pre-set cancellation flag should abort parse"
    );

    // Reset parser and ensure resetting flag allows full parse.
    parser.reset();
    flag.reset();
    assert!(!flag.is_cancelled());
    let completed = parser.parse_with_cancellation(large.as_bytes(), None, &flag);
    assert!(
        completed.is_some(),
        "cleared cancellation flag should complete parse"
    );

    // Zero timeout should expire immediately on the first progress check.
    let timed_out = parser.parse_with_timeout(large.as_bytes(), None, Duration::ZERO);
    assert!(timed_out.is_none(), "zero timeout should abort large parse");

    // Progress callback halting after N checks.
    parser.reset();
    let checks = AtomicUsize::new(0);
    let stopped = parser.parse_with_progress(large.as_bytes(), None, |_| {
        checks.fetch_add(1, Ordering::Relaxed) >= 1
    });
    assert!(stopped.is_none());
    assert!(checks.load(Ordering::Relaxed) >= 2);

    // QueryCursor cancellation stops iteration early.
    parser.reset();
    let tree = parser.parse_str(&large, None).expect("full parse");
    let query = Query::new(&lang, "(pair) @p").expect("pair query");
    let mut cursor = QueryCursor::new();
    let qflag = CancellationFlag::new();
    qflag.cancel();
    let mut matches = cursor.matches_with_cancellation(&query, tree.root_node(), &qflag);
    let mut yielded = 0usize;
    while matches.next_match().is_some() {
        yielded += 1;
    }
    assert!(
        yielded < 20_000,
        "query cancellation should halt before all 20000 pairs (got {yielded})"
    );
}

#[test]
fn lookahead_iterator_yields_valid_symbols() {
    let lang = builtin_language("json").expect("json");
    let mut parser = minga_treesitter_sys::Parser::new();
    parser.set_language(&lang).expect("set json");
    let tree = parser.parse_str("{\"a\": 1}", None).expect("parse");
    let root = tree.root_node();
    let mut it = LookaheadIterator::new(&lang, root.parse_state()).expect("lookahead iterator");
    let mut saw_symbol = false;
    while it.advance() {
        if it.current_symbol_name().is_some() {
            saw_symbol = true;
            break;
        }
    }
    assert!(saw_symbol);
}

#[test]
fn dynamic_language_load_errors_and_lifecycle() {
    // Error paths without needing a compiled library.
    assert_eq!(
        DynamicLanguage::load("", Path::new("/nonexistent/lib.so")).unwrap_err(),
        DynamicLoadError::InvalidName
    );
    assert!(matches!(
        DynamicLanguage::load("ini", Path::new("/nonexistent/does_not_exist_12345.dylib")),
        Err(DynamicLoadError::LibraryLoadFailed(_))
    ));

    // Compile the vendored `ini` grammar into a temporary shared library to exercise real dlopen/dlsym.
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .expect("clock")
        .as_nanos();
    let ext = if cfg!(target_os = "macos") {
        "dylib"
    } else {
        "so"
    };
    let temp_dir =
        env::temp_dir().join(format!("minga_ts_dyn_test_{stamp}_{}", std::process::id()));
    fs::create_dir_all(&temp_dir).expect("create temp dir");
    let lib_path = temp_dir.join(format!("libts_ini.{ext}"));

    let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let parser_c = manifest_dir.join("../../zig/vendor/grammars/ini/src/parser.c");
    let ts_inc = manifest_dir.join("../../zig/vendor/tree-sitter/include");
    let cc = env::var("CC").unwrap_or_else(|_| "cc".to_owned());

    let status = Command::new(&cc)
        .arg("-shared")
        .arg("-fPIC")
        .arg("-std=c11")
        .arg("-O2")
        .arg("-I")
        .arg(&ts_inc)
        .arg(&parser_c)
        .arg("-o")
        .arg(&lib_path)
        .status()
        .expect("invoke C compiler");
    assert!(
        status.success(),
        "failed to compile temporary shared library"
    );

    // Wrong symbol name returns SymbolNotFound and closes handle cleanly.
    let err = DynamicLanguage::load("wrong_symbol", &lib_path).unwrap_err();
    assert!(
        matches!(err, DynamicLoadError::SymbolNotFound { .. }),
        "got {err:?}"
    );

    // Valid load, parse, and drop DynamicLanguage while Tree remains alive.
    let dyn_lang = DynamicLanguage::load("ini", &lib_path).expect("load ini dynamically");
    assert_eq!(dyn_lang.name(), "ini");
    let lang = dyn_lang.language();
    assert!(lang.version() >= MIN_COMPATIBLE_LANGUAGE_VERSION);

    let mut parser = minga_treesitter_sys::Parser::new();
    parser.set_language(&lang).expect("set dynamic language");
    let tree = parser
        .parse_str("[section]\nkey = value\n", None)
        .expect("parse with dynamic language");
    assert!(!tree.root_node().has_error());

    // Drop DynamicLanguage and Language handle; Parser and Tree still keep the dlopen handle alive until dropped.
    drop(lang);
    drop(dyn_lang);
    assert_eq!(tree.root_node().kind(), "document");
    assert!(tree.root_node().to_sexp().contains("section"));

    drop(tree);
    drop(parser);
    let _ = fs::remove_dir_all(&temp_dir);
}
