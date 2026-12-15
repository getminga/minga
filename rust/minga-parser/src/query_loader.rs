//! Query loader with `; inherits:` resolution and `MINGA_QUERIES_DIR` runtime overrides.
//!
//! Tree-sitter query files can declare `; inherits: lang1,lang2` on their first line.
//! This module resolves that directive recursively (up to depth 8) by prepending parent
//! queries before compilation.

use std::env;
use std::fs;
use std::path::Path;

const MAX_INHERIT_DEPTH: usize = 8;
const INHERITS_PREFIX: &str = "; inherits: ";

/// Query kind selector matching filenames in `priv/queries/<lang>/`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum QueryType {
    Highlights,
    Injections,
    Folds,
    Indents,
    Textobjects,
    Tags,
}

impl QueryType {
    /// Returns the `.scm` filename for this query type.
    #[must_use]
    pub const fn filename(self) -> &'static str {
        match self {
            Self::Highlights => "highlights.scm",
            Self::Injections => "injections.scm",
            Self::Folds => "folds.scm",
            Self::Indents => "indents.scm",
            Self::Textobjects => "textobjects.scm",
            Self::Tags => "tags.scm",
        }
    }
}

include!(concat!(env!("OUT_DIR"), "/embedded_queries.rs"));

/// Resolves a query with `; inherits:` directive expansion.
///
/// Checks `MINGA_QUERIES_DIR/<name>/<filename>` when `MINGA_QUERIES_DIR` is set and non-empty,
/// falling back to the embedded `priv/queries/` content.
#[must_use]
pub fn resolve(name: &str, qtype: QueryType) -> Option<String> {
    let override_dir = env::var_os("MINGA_QUERIES_DIR").filter(|v| !v.is_empty());
    resolve_with_dir(name, qtype, override_dir.as_deref().map(Path::new))
}

/// Resolves a query with an explicit optional queries override directory.
#[must_use]
pub fn resolve_with_dir(
    name: &str,
    qtype: QueryType,
    override_dir: Option<&Path>,
) -> Option<String> {
    resolve_impl(name, qtype, 0, override_dir)
}

fn resolve_impl(
    name: &str,
    qtype: QueryType,
    depth: usize,
    override_dir: Option<&Path>,
) -> Option<String> {
    if depth > MAX_INHERIT_DEPTH {
        return None;
    }

    let raw = lookup_raw(name, qtype, override_dir)?;
    let Some(rest) = raw.strip_prefix(INHERITS_PREFIX) else {
        return Some(raw);
    };

    let (parents_str, own_query) = match rest.split_once('\n') {
        Some((first_line, tail)) => (first_line.trim_end_matches('\r'), tail),
        None => (rest.trim_end_matches('\r'), ""),
    };

    let mut result = String::new();
    for parent in parents_str.split(',') {
        let parent_name = parent.trim_matches(|c| c == ' ' || c == '\t');
        if parent_name.is_empty() {
            continue;
        }
        if let Some(parent_query) = resolve_impl(parent_name, qtype, depth + 1, override_dir) {
            result.push_str(&parent_query);
            result.push('\n');
        }
    }
    result.push_str(own_query);
    Some(result)
}

fn lookup_raw(name: &str, qtype: QueryType, override_dir: Option<&Path>) -> Option<String> {
    if let Some(dir) = override_dir {
        let path = dir.join(name).join(qtype.filename());
        if let Ok(contents) = fs::read_to_string(&path) {
            return Some(contents);
        }
    }
    embedded_raw_query(name, qtype).map(str::to_owned)
}

#[cfg(test)]
mod tests {
    use std::fs;
    use std::time::{SystemTime, UNIX_EPOCH};

    use super::{QueryType, resolve, resolve_with_dir};

    #[test]
    fn resolve_no_inheritance_returns_raw() {
        let res = resolve("elixir", QueryType::Highlights).expect("elixir highlights");
        assert!(!res.starts_with("; inherits:"));
        assert!(!res.is_empty());
    }

    #[test]
    fn resolve_typescript_inherits_ecma() {
        let res = resolve("typescript", QueryType::Highlights).expect("ts highlights");
        assert!(res.contains("arrow_function"));
        assert!(res.contains("type_identifier"));
        assert!(!res.starts_with("; inherits:"));
    }

    #[test]
    fn resolve_tsx_multilevel_inheritance() {
        let res = resolve("tsx", QueryType::Highlights).expect("tsx highlights");
        assert!(res.contains("arrow_function"));
        assert!(res.contains("jsx_element"));
        assert!(!res.starts_with("; inherits:"));
    }

    #[test]
    fn resolve_javascript_inherits_ecma_and_jsx() {
        let res = resolve("javascript", QueryType::Highlights).expect("js highlights");
        assert!(res.contains("arrow_function"));
        assert!(res.contains("jsx_element"));
    }

    #[test]
    fn resolve_cpp_inherits_c() {
        let res = resolve("cpp", QueryType::Highlights).expect("cpp highlights");
        assert!(res.contains("primitive_type"));
        assert!(res.contains("namespace_identifier"));
    }

    #[test]
    fn resolve_scss_inherits_css() {
        let res = resolve("scss", QueryType::Highlights).expect("scss highlights");
        assert!(res.contains("property_name"));
    }

    #[test]
    fn resolve_html_inherits_html_tags() {
        let res = resolve("html", QueryType::Highlights).expect("html highlights");
        assert!(!res.is_empty());
        assert!(!res.starts_with("; inherits:"));
    }

    #[test]
    fn resolve_php_inherits_php_only() {
        let res = resolve("php", QueryType::Highlights).expect("php highlights");
        assert!(!res.is_empty());
        assert!(!res.starts_with("; inherits:"));
    }

    #[test]
    fn resolve_nonexistent_returns_none() {
        assert!(resolve("nonexistent", QueryType::Highlights).is_none());
    }

    #[test]
    fn resolve_missing_query_type_returns_none() {
        assert!(resolve("dockerfile", QueryType::Folds).is_none());
    }

    #[test]
    fn resolve_zig_folds() {
        let res = resolve("zig", QueryType::Folds).expect("zig folds");
        assert!(res.contains("@fold"));
    }

    #[test]
    fn resolve_with_override_dir_prefers_disk_and_expands_inherits() {
        let unique = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("clock")
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("minga-query-override-{unique}"));
        fs::create_dir_all(dir.join("typescript")).expect("mkdir");
        fs::write(
            dir.join("typescript/highlights.scm"),
            "; inherits: ecma\n(type_identifier) @custom.type\n",
        )
        .expect("write");

        let resolved =
            resolve_with_dir("typescript", QueryType::Highlights, Some(&dir)).expect("resolved");
        assert!(resolved.contains("arrow_function"));
        assert!(resolved.contains("@custom.type"));
        assert!(!resolved.starts_with("; inherits:"));

        fs::remove_dir_all(&dir).expect("cleanup");
    }
}
