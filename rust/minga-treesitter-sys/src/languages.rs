//! Registry of the 49 built-in tree-sitter grammars compiled from `zig/vendor/grammars/`.

use crate::Language;
use crate::ffi::TSLanguage;

#[allow(unsafe_code)]
unsafe extern "C" {
    fn tree_sitter_elixir() -> *const TSLanguage;
    fn tree_sitter_heex() -> *const TSLanguage;
    fn tree_sitter_json() -> *const TSLanguage;
    fn tree_sitter_yaml() -> *const TSLanguage;
    fn tree_sitter_toml() -> *const TSLanguage;
    fn tree_sitter_markdown() -> *const TSLanguage;
    fn tree_sitter_markdown_inline() -> *const TSLanguage;
    fn tree_sitter_ruby() -> *const TSLanguage;
    fn tree_sitter_javascript() -> *const TSLanguage;
    fn tree_sitter_typescript() -> *const TSLanguage;
    fn tree_sitter_tsx() -> *const TSLanguage;
    fn tree_sitter_go() -> *const TSLanguage;
    fn tree_sitter_rust() -> *const TSLanguage;
    fn tree_sitter_zig() -> *const TSLanguage;
    fn tree_sitter_erlang() -> *const TSLanguage;
    fn tree_sitter_bash() -> *const TSLanguage;
    fn tree_sitter_c() -> *const TSLanguage;
    fn tree_sitter_cpp() -> *const TSLanguage;
    fn tree_sitter_html() -> *const TSLanguage;
    fn tree_sitter_css() -> *const TSLanguage;
    fn tree_sitter_lua() -> *const TSLanguage;
    fn tree_sitter_python() -> *const TSLanguage;
    fn tree_sitter_kotlin() -> *const TSLanguage;
    fn tree_sitter_gleam() -> *const TSLanguage;
    fn tree_sitter_java() -> *const TSLanguage;
    fn tree_sitter_c_sharp() -> *const TSLanguage;
    fn tree_sitter_php_only() -> *const TSLanguage;
    fn tree_sitter_dockerfile() -> *const TSLanguage;
    fn tree_sitter_hcl() -> *const TSLanguage;
    fn tree_sitter_scss() -> *const TSLanguage;
    fn tree_sitter_graphql() -> *const TSLanguage;
    fn tree_sitter_nix() -> *const TSLanguage;
    fn tree_sitter_ocaml() -> *const TSLanguage;
    fn tree_sitter_haskell() -> *const TSLanguage;
    fn tree_sitter_scala() -> *const TSLanguage;
    fn tree_sitter_r() -> *const TSLanguage;
    fn tree_sitter_dart() -> *const TSLanguage;
    fn tree_sitter_make() -> *const TSLanguage;
    fn tree_sitter_diff() -> *const TSLanguage;
    fn tree_sitter_clojure() -> *const TSLanguage;
    fn tree_sitter_objc() -> *const TSLanguage;
    fn tree_sitter_sql() -> *const TSLanguage;
    fn tree_sitter_xml() -> *const TSLanguage;
    fn tree_sitter_ini() -> *const TSLanguage;
    fn tree_sitter_swift() -> *const TSLanguage;
    fn tree_sitter_vim() -> *const TSLanguage;
    fn tree_sitter_proto() -> *const TSLanguage;
    fn tree_sitter_fish() -> *const TSLanguage;
    fn tree_sitter_perl() -> *const TSLanguage;
}

/// Canonical names of all 49 compiled-in grammars, matching `zig/build.zig` and `zig/src/highlighter.zig`.
pub const BUILTIN_LANGUAGES: &[&str] = &[
    "elixir",
    "heex",
    "json",
    "yaml",
    "toml",
    "markdown",
    "markdown_inline",
    "ruby",
    "javascript",
    "typescript",
    "tsx",
    "go",
    "rust",
    "zig",
    "erlang",
    "bash",
    "c",
    "cpp",
    "html",
    "css",
    "lua",
    "python",
    "kotlin",
    "gleam",
    "java",
    "c_sharp",
    "php",
    "dockerfile",
    "hcl",
    "scss",
    "graphql",
    "nix",
    "ocaml",
    "haskell",
    "scala",
    "r",
    "dart",
    "make",
    "diff",
    "clojure",
    "objc",
    "sql",
    "xml",
    "ini",
    "swift",
    "vim",
    "protobuf",
    "fish",
    "perl",
];

/// Returns the built-in `Language` for a canonical grammar name, or `None` if not compiled in.
#[must_use]
pub fn builtin_language(name: &str) -> Option<Language> {
    #[allow(unsafe_code)]
    let ctor: unsafe extern "C" fn() -> *const TSLanguage = match name {
        "elixir" => tree_sitter_elixir,
        "heex" => tree_sitter_heex,
        "json" => tree_sitter_json,
        "yaml" => tree_sitter_yaml,
        "toml" => tree_sitter_toml,
        "markdown" => tree_sitter_markdown,
        "markdown_inline" => tree_sitter_markdown_inline,
        "ruby" => tree_sitter_ruby,
        "javascript" => tree_sitter_javascript,
        "typescript" => tree_sitter_typescript,
        "tsx" => tree_sitter_tsx,
        "go" => tree_sitter_go,
        "rust" => tree_sitter_rust,
        "zig" => tree_sitter_zig,
        "erlang" => tree_sitter_erlang,
        "bash" => tree_sitter_bash,
        "c" => tree_sitter_c,
        "cpp" => tree_sitter_cpp,
        "html" => tree_sitter_html,
        "css" => tree_sitter_css,
        "lua" => tree_sitter_lua,
        "python" => tree_sitter_python,
        "kotlin" => tree_sitter_kotlin,
        "gleam" => tree_sitter_gleam,
        "java" => tree_sitter_java,
        "c_sharp" => tree_sitter_c_sharp,
        "php" => tree_sitter_php_only,
        "dockerfile" => tree_sitter_dockerfile,
        "hcl" => tree_sitter_hcl,
        "scss" => tree_sitter_scss,
        "graphql" => tree_sitter_graphql,
        "nix" => tree_sitter_nix,
        "ocaml" => tree_sitter_ocaml,
        "haskell" => tree_sitter_haskell,
        "scala" => tree_sitter_scala,
        "r" => tree_sitter_r,
        "dart" => tree_sitter_dart,
        "make" => tree_sitter_make,
        "diff" => tree_sitter_diff,
        "clojure" => tree_sitter_clojure,
        "objc" => tree_sitter_objc,
        "sql" => tree_sitter_sql,
        "xml" => tree_sitter_xml,
        "ini" => tree_sitter_ini,
        "swift" => tree_sitter_swift,
        "vim" => tree_sitter_vim,
        "protobuf" => tree_sitter_proto,
        "fish" => tree_sitter_fish,
        "perl" => tree_sitter_perl,
        _ => return None,
    };

    #[allow(unsafe_code)]
    let ptr = unsafe { ctor() };
    #[allow(unsafe_code)]
    unsafe {
        Language::from_static_ptr(ptr)
    }
}
