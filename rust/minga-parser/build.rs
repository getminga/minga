use std::collections::BTreeSet;
use std::env;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};

const QUERY_FILES: &[(&str, &str)] = &[
    ("highlights.scm", "Highlights"),
    ("injections.scm", "Injections"),
    ("folds.scm", "Folds"),
    ("indents.scm", "Indents"),
    ("textobjects.scm", "Textobjects"),
    ("tags.scm", "Tags"),
];

fn main() {
    let manifest_dir =
        PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR"));
    let out_dir = PathBuf::from(env::var_os("OUT_DIR").expect("OUT_DIR"));

    generate_language_aliases(&manifest_dir, &out_dir);
    generate_embedded_queries(&manifest_dir, &out_dir);
}

fn generate_language_aliases(manifest_dir: &Path, out_dir: &Path) {
    let aliases_path = manifest_dir.join("../../config/language_aliases.json");
    println!("cargo:rerun-if-changed={}", aliases_path.display());

    let raw = fs::read_to_string(&aliases_path)
        .unwrap_or_else(|err| panic!("failed to read {}: {err}", aliases_path.display()));
    let aliases = parse_language_aliases(&raw);

    let mut targets = BTreeSet::new();
    for (_, to) in &aliases {
        targets.insert(to.as_str());
    }

    let dest = out_dir.join("language_aliases.rs");
    let mut out = Vec::new();
    writeln!(
        out,
        "// Generated from config/language_aliases.json by build.rs. Do not edit by hand."
    )
    .expect("write");
    writeln!(out, "pub const ALIASES: &[(&str, &str)] = &[").expect("write");
    for (from, to) in &aliases {
        writeln!(out, "    ({from:?}, {to:?}),").expect("write");
    }
    writeln!(out, "];").expect("write");
    writeln!(out, "pub const TARGETS: &[&str] = &[").expect("write");
    for target in &targets {
        writeln!(out, "    {target:?},").expect("write");
    }
    writeln!(out, "];").expect("write");

    write_if_changed(&dest, &out);
}

fn parse_language_aliases(raw: &str) -> Vec<(String, String)> {
    let bytes = raw.as_bytes();
    let mut i = 0;
    let mut result = Vec::new();

    skip_ws(bytes, &mut i);
    expect_byte(bytes, &mut i, b'{');

    loop {
        skip_ws(bytes, &mut i);
        if peek_byte(bytes, i) == Some(b'}') {
            break;
        }
        let key = parse_json_string(bytes, &mut i);
        skip_ws(bytes, &mut i);
        expect_byte(bytes, &mut i, b':');
        skip_ws(bytes, &mut i);

        if key == "aliases" {
            expect_byte(bytes, &mut i, b'[');
            loop {
                skip_ws(bytes, &mut i);
                if peek_byte(bytes, i) == Some(b']') {
                    i += 1;
                    break;
                }
                let (from, to) = parse_alias_object(bytes, &mut i);
                result.push((from, to));
                skip_ws(bytes, &mut i);
                match peek_byte(bytes, i) {
                    Some(b',') => i += 1,
                    Some(b']') => {
                        i += 1;
                        break;
                    }
                    other => panic!("unexpected byte in aliases array: {other:?}"),
                }
            }
        } else {
            panic!("unexpected top-level key in language_aliases.json: {key}");
        }

        skip_ws(bytes, &mut i);
        match peek_byte(bytes, i) {
            Some(b',') => i += 1,
            Some(b'}') => {
                let _ = i;
                break;
            }
            other => panic!("unexpected byte in language_aliases.json: {other:?}"),
        }
    }

    result
}

fn parse_alias_object(bytes: &[u8], i: &mut usize) -> (String, String) {
    expect_byte(bytes, i, b'{');
    let mut from: Option<String> = None;
    let mut to: Option<String> = None;

    loop {
        skip_ws(bytes, i);
        if peek_byte(bytes, *i) == Some(b'}') {
            *i += 1;
            break;
        }
        let key = parse_json_string(bytes, i);
        skip_ws(bytes, i);
        expect_byte(bytes, i, b':');
        skip_ws(bytes, i);
        let value = parse_json_string(bytes, i);
        match key.as_str() {
            "from" => from = Some(value),
            "to" => to = Some(value),
            other => panic!("unexpected key in alias object: {other}"),
        }
        skip_ws(bytes, i);
        match peek_byte(bytes, *i) {
            Some(b',') => *i += 1,
            Some(b'}') => {
                *i += 1;
                break;
            }
            other => panic!("unexpected byte in alias object: {other:?}"),
        }
    }

    (
        from.expect("missing 'from' field in alias object"),
        to.expect("missing 'to' field in alias object"),
    )
}

fn skip_ws(bytes: &[u8], i: &mut usize) {
    while let Some(&b) = bytes.get(*i) {
        if matches!(b, b' ' | b'\n' | b'\r' | b'\t') {
            *i += 1;
        } else {
            break;
        }
    }
}

fn peek_byte(bytes: &[u8], i: usize) -> Option<u8> {
    bytes.get(i).copied()
}

fn expect_byte(bytes: &[u8], i: &mut usize, expected: u8) {
    let actual = bytes.get(*i).copied();
    assert_eq!(
        actual,
        Some(expected),
        "expected byte {:?} at offset {}",
        expected as char,
        *i
    );
    *i += 1;
}

fn parse_json_string(bytes: &[u8], i: &mut usize) -> String {
    expect_byte(bytes, i, b'"');
    let mut out = String::new();
    while let Some(&b) = bytes.get(*i) {
        *i += 1;
        match b {
            b'"' => return out,
            b'\\' => {
                let esc = *bytes.get(*i).expect("truncated escape in JSON string");
                *i += 1;
                match esc {
                    b'"' => out.push('"'),
                    b'\\' => out.push('\\'),
                    b'/' => out.push('/'),
                    b'n' => out.push('\n'),
                    b'r' => out.push('\r'),
                    b't' => out.push('\t'),
                    other => panic!("unsupported JSON escape: \\{other}"),
                }
            }
            other => out.push(other as char),
        }
    }
    panic!("unterminated JSON string");
}

fn generate_embedded_queries(manifest_dir: &Path, out_dir: &Path) {
    let queries_root = manifest_dir.join("../../priv/queries");
    println!("cargo:rerun-if-changed={}", queries_root.display());

    let mut lang_dirs: Vec<String> = fs::read_dir(&queries_root)
        .unwrap_or_else(|err| panic!("failed to read {}: {err}", queries_root.display()))
        .filter_map(|entry| {
            let entry = entry.ok()?;
            let ft = entry.file_type().ok()?;
            if ft.is_dir() {
                entry.file_name().into_string().ok()
            } else {
                None
            }
        })
        .collect();
    lang_dirs.sort();

    let canonical_queries_root = fs::canonicalize(&queries_root).unwrap_or(queries_root);

    let dest = out_dir.join("embedded_queries.rs");
    let mut out = Vec::new();
    writeln!(
        out,
        "// Generated from priv/queries/ by build.rs. Do not edit by hand."
    )
    .expect("write");
    writeln!(
        out,
        "pub fn embedded_raw_query(name: &str, qtype: QueryType) -> Option<&'static str> {{"
    )
    .expect("write");
    writeln!(out, "    match (name, qtype) {{").expect("write");

    for lang in &lang_dirs {
        let lang_dir = canonical_queries_root.join(lang);
        println!("cargo:rerun-if-changed={}", lang_dir.display());
        for &(filename, variant) in QUERY_FILES {
            let scm_path = lang_dir.join(filename);
            if scm_path.is_file() {
                println!("cargo:rerun-if-changed={}", scm_path.display());
                let path_str = scm_path.to_string_lossy();
                writeln!(
                    out,
                    "        ({lang:?}, QueryType::{variant}) => Some(include_str!({path_str:?})),"
                )
                .expect("write");
            }
        }
    }

    writeln!(out, "        _ => None,").expect("write");
    writeln!(out, "    }}").expect("write");
    writeln!(out, "}}").expect("write");

    write_if_changed(&dest, &out);
}

fn write_if_changed(path: &Path, contents: &[u8]) {
    if fs::read(path).ok().as_deref() == Some(contents) {
        return;
    }
    fs::write(path, contents)
        .unwrap_or_else(|err| panic!("failed to write {}: {err}", path.display()));
}
