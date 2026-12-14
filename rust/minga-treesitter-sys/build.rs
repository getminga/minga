use std::env;
use std::num::NonZeroUsize;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::thread;

struct GrammarSpec {
    name: &'static str,
    has_scanner: bool,
    scanner_extra_flags: &'static [&'static str],
}

/// Exact 49-grammar table matching `zig/build.zig`.
const GRAMMARS: &[GrammarSpec] = &[
    GrammarSpec {
        name: "elixir",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "heex",
        has_scanner: false,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "json",
        has_scanner: false,
        scanner_extra_flags: &[],
    },
    // YAML scanner casts char* to int16_t* without alignment guarantees.
    GrammarSpec {
        name: "yaml",
        has_scanner: true,
        scanner_extra_flags: &["-fno-sanitize=undefined"],
    },
    GrammarSpec {
        name: "toml",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "markdown",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "markdown_inline",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "ruby",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "javascript",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "typescript",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "tsx",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "go",
        has_scanner: false,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "rust",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "zig",
        has_scanner: false,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "erlang",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "bash",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "c",
        has_scanner: false,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "cpp",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "html",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "css",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "lua",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "python",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "kotlin",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "gleam",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "java",
        has_scanner: false,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "c_sharp",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "php",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "dockerfile",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "hcl",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "scss",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "graphql",
        has_scanner: false,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "nix",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "ocaml",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "haskell",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "scala",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "r",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "dart",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "make",
        has_scanner: false,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "diff",
        has_scanner: false,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "clojure",
        has_scanner: false,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "objc",
        has_scanner: false,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "sql",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "xml",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "ini",
        has_scanner: false,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "swift",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "vim",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "protobuf",
        has_scanner: false,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "fish",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
    GrammarSpec {
        name: "perl",
        has_scanner: true,
        scanner_extra_flags: &[],
    },
];

struct CompileUnit {
    source: PathBuf,
    out_dir: PathBuf,
    includes: Vec<PathBuf>,
    flags: Vec<&'static str>,
}

fn probe_supported_flags(candidates: &[&'static str]) -> Vec<&'static str> {
    let probe = cc::Build::new();
    candidates
        .iter()
        .copied()
        .filter(|flag| probe.is_flag_supported(flag).unwrap_or(false))
        .collect()
}

fn compile_unit(unit: &CompileUnit) -> PathBuf {
    let mut build = cc::Build::new();
    build
        .file(&unit.source)
        .out_dir(&unit.out_dir)
        .opt_level(2)
        .cargo_warnings(false);
    for inc in &unit.includes {
        build.include(inc);
    }
    for flag in &unit.flags {
        build.flag(flag);
    }
    let objs = build.compile_intermediates();
    assert_eq!(
        objs.len(),
        1,
        "expected 1 object for {}",
        unit.source.display()
    );
    objs.into_iter().next().expect("missing object path")
}

fn emit_rerun_dir(path: &Path) {
    println!("cargo:rerun-if-changed={}", path.display());
}

fn main() {
    let manifest_dir =
        PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR"));
    let out_dir = PathBuf::from(env::var_os("OUT_DIR").expect("OUT_DIR"));

    let vendor_dir = manifest_dir.join("../../zig/vendor");
    let ts_src_dir = vendor_dir.join("tree-sitter/src");
    let ts_include_dir = vendor_dir.join("tree-sitter/include");
    let grammars_dir = vendor_dir.join("grammars");

    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-changed=src/abi_check.c");
    emit_rerun_dir(&ts_src_dir);
    emit_rerun_dir(&ts_include_dir);

    let grammar_warning_flags = probe_supported_flags(&[
        "-Wno-unused-parameter",
        "-Wno-unused-but-set-variable",
        "-Wno-sign-compare",
        "-Wno-type-limits",
        "-Wno-unused-function",
        "-Wno-implicit-fallthrough",
    ]);

    let mut units = Vec::with_capacity(2 + GRAMMARS.len() * 2);

    // Tree-sitter C runtime (always -O2 to match zig/build.zig).
    units.push(CompileUnit {
        source: ts_src_dir.join("lib.c"),
        out_dir: out_dir.join("objs/runtime"),
        includes: vec![ts_src_dir.clone(), ts_include_dir.clone()],
        flags: vec!["-std=c11", "-D_GNU_SOURCE"],
    });

    // ABI layout verification helper compiled against tree_sitter/api.h.
    units.push(CompileUnit {
        source: manifest_dir.join("src/abi_check.c"),
        out_dir: out_dir.join("objs/abi_check"),
        includes: vec![ts_include_dir.clone()],
        flags: vec!["-std=c11"],
    });

    // All 49 vendored grammars.
    for grammar in GRAMMARS {
        let src_dir = grammars_dir.join(grammar.name).join("src");
        emit_rerun_dir(&src_dir);
        if grammar.name == "xml" {
            emit_rerun_dir(&grammars_dir.join("xml/common"));
        }

        let includes = vec![src_dir.clone(), ts_include_dir.clone()];

        let mut parser_flags = vec!["-std=c11"];
        parser_flags.extend_from_slice(&grammar_warning_flags);
        units.push(CompileUnit {
            source: src_dir.join("parser.c"),
            out_dir: out_dir.join("objs/grammars").join(grammar.name),
            includes: includes.clone(),
            flags: parser_flags,
        });

        if grammar.has_scanner {
            let mut scanner_flags = vec!["-std=c11"];
            scanner_flags.extend_from_slice(&grammar_warning_flags);
            for &extra in grammar.scanner_extra_flags {
                if !probe_supported_flags(&[extra]).is_empty() {
                    scanner_flags.push(extra);
                }
            }
            units.push(CompileUnit {
                source: src_dir.join("scanner.c"),
                out_dir: out_dir.join("objs/grammars").join(grammar.name),
                includes,
                flags: scanner_flags,
            });
        }
    }

    let total = units.len();
    let next_idx = AtomicUsize::new(0);
    let workers = thread::available_parallelism()
        .map_or(4, NonZeroUsize::get)
        .min(total);

    let compiled_results: Vec<Option<PathBuf>> = thread::scope(|scope| {
        let handles: Vec<_> = (0..workers)
            .map(|_| {
                scope.spawn(|| {
                    let mut local = Vec::new();
                    loop {
                        let idx = next_idx.fetch_add(1, Ordering::Relaxed);
                        if idx >= total {
                            break;
                        }
                        local.push((idx, compile_unit(&units[idx])));
                    }
                    local
                })
            })
            .collect();

        let mut ordered = vec![None; total];
        for handle in handles {
            for (idx, obj) in handle.join().expect("C compile worker panicked") {
                ordered[idx] = Some(obj);
            }
        }
        ordered
    });

    let objects: Vec<PathBuf> = compiled_results
        .into_iter()
        .map(|entry| entry.expect("missing compiled object"))
        .collect();

    let mut archive_builder = cc::Build::new();
    archive_builder.out_dir(&out_dir).cargo_warnings(false);

    let runtime_archive = archive_builder.create_archive("minga_tree_sitter", &objects[..2]);
    cc::emit_link_directives(&archive_builder, &runtime_archive);

    let grammars_archive = archive_builder.create_archive("minga_ts_grammars", &objects[2..]);
    cc::emit_link_directives(&archive_builder, &grammars_archive);
}
