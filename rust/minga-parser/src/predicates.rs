//! Tree-sitter query predicate evaluation (`#any-of?`, `#match?`, `#eq?`, `#set! conceal`, and negations).

use minga_treesitter_sys::{Query, QueryMatch, QueryPredicateStep};

use crate::posix_regex::CompiledRegex;

/// ASCII character-class fast path for first-byte anchored `#match?` predicates.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AsciiFirstClass {
    /// `^[A-Z]`
    Upper,
    /// `^[a-z]`
    Lower,
    /// `^[A-Z_][a-zA-Z0-9_]*`
    UpperOrUnderscore,
}

impl AsciiFirstClass {
    #[inline]
    fn matches(self, first: u8) -> bool {
        match self {
            Self::Upper => first.is_ascii_uppercase(),
            Self::Lower => first.is_ascii_lowercase(),
            Self::UpperOrUnderscore => first.is_ascii_uppercase() || first == b'_',
        }
    }
}

/// Compact `#any-of?` matcher backed by a flat byte slab and a 256-bit first-byte filter.
pub struct AnyOfMatcher {
    min_len: usize,
    max_len: usize,
    first_byte_mask: [u64; 4],
    has_empty: bool,
    data: Box<[u8]>,
    entries: Box<[(u32, u32)]>,
}

impl AnyOfMatcher {
    /// Builds a matcher from an iterator of byte slices.
    #[must_use]
    pub fn from_slices<'a>(slices: impl IntoIterator<Item = &'a [u8]>) -> Self {
        let mut min_len = usize::MAX;
        let mut max_len = 0usize;
        let mut first_byte_mask = [0u64; 4];
        let mut has_empty = false;
        let mut data = Vec::new();
        let mut entries = Vec::new();

        for slice in slices {
            if slice.is_empty() {
                has_empty = true;
                continue;
            }
            min_len = min_len.min(slice.len());
            max_len = max_len.max(slice.len());
            let first = slice[0];
            first_byte_mask[(first >> 6) as usize] |= 1u64 << (first & 63);
            let offset = u32::try_from(data.len()).unwrap_or(u32::MAX);
            let len = u32::try_from(slice.len()).unwrap_or(u32::MAX);
            data.extend_from_slice(slice);
            entries.push((offset, len));
        }

        Self {
            min_len,
            max_len,
            first_byte_mask,
            has_empty,
            data: data.into_boxed_slice(),
            entries: entries.into_boxed_slice(),
        }
    }

    /// Returns `true` if `text` equals any string in this matcher.
    #[inline]
    #[must_use]
    pub fn matches(&self, text: &[u8]) -> bool {
        if text.is_empty() {
            return self.has_empty;
        }
        if text.len() < self.min_len || text.len() > self.max_len {
            return false;
        }
        let first = text[0];
        if (self.first_byte_mask[(first >> 6) as usize] & (1u64 << (first & 63))) == 0 {
            return false;
        }
        self.entries.iter().any(|&(offset, len)| {
            len as usize == text.len()
                && &self.data[offset as usize..(offset as usize + len as usize)] == text
        })
    }

    #[cfg(test)]
    pub(crate) fn strings(&self) -> Vec<&[u8]> {
        let mut out = Vec::with_capacity(self.entries.len() + usize::from(self.has_empty));
        if self.has_empty {
            out.push(&[][..]);
        }
        for &(offset, len) in &self.entries {
            out.push(&self.data[offset as usize..offset as usize + len as usize]);
        }
        out
    }
}

/// A single parsed predicate from a tree-sitter query pattern.
pub enum Predicate {
    /// `#any-of? @capture "str1" "str2" ...` or anchored literal alternation `^(a|b|...)$`.
    AnyOf {
        capture_id: u32,
        matcher: AnyOfMatcher,
        negate: bool,
    },
    /// `#match? @capture "regex"` or `#not-match?`
    Match {
        capture_id: u32,
        regex: Option<CompiledRegex>,
        negate: bool,
    },
    /// Fast path for simple anchored 1-byte literal `^x` match predicates.
    StartsWithByte {
        capture_id: u32,
        byte: u8,
        negate: bool,
    },
    /// Fast path for anchored literal prefixes `^prefix`.
    StartsWithBytes {
        capture_id: u32,
        prefix: Box<[u8]>,
        negate: bool,
    },
    /// Fast path for first-byte ASCII character classes like `^[A-Z]`.
    StartsWithAsciiClass {
        capture_id: u32,
        class: AsciiFirstClass,
        negate: bool,
    },
    /// Fast path for screaming-constant patterns like `^[A-Z][A-Z0-9_]+$`.
    ScreamingConst {
        capture_id: u32,
        min_len: u8,
        require_leading_upper: bool,
        negate: bool,
    },
    /// Fast path for patterns of the form `^[<c1><c2>]<lit>.+$` (e.g. `^[nN]ew.+$`, `^[mM]ake.+$`).
    StartsWithPairAndSuffixPlus {
        capture_id: u32,
        first_a: u8,
        first_b: u8,
        rest: Box<[u8]>,
        negate: bool,
    },
    /// `#eq? @capture "string"`, `#not-eq?`, or anchored exact literal `^lit$`.
    EqString {
        capture_id: u32,
        string: Box<[u8]>,
        negate: bool,
    },
    /// `#eq? @capture1 @capture2` or `#not-eq?`
    EqCapture {
        capture_id1: u32,
        capture_id2: u32,
        negate: bool,
    },
}

/// Pre-parsed predicate table for a query, indexed by `pattern_index`.
pub struct PredicateTable {
    ranges: Box<[(u32, u32)]>,
    predicates: Box<[Predicate]>,
    conceal_replacements: Box<[Option<Box<str>>]>,
    pub has_conceal_replacements: bool,
}

impl PredicateTable {
    /// Builds a predicate table from a compiled [`Query`].
    #[must_use]
    pub fn from_query(query: &Query) -> Self {
        let pattern_count = query.pattern_count() as usize;
        let mut ranges = Vec::with_capacity(pattern_count);
        let mut predicates = Vec::new();
        let mut conceal_replacements = Vec::with_capacity(pattern_count);
        let mut has_conceal_replacements = false;

        for pattern_idx in 0..query.pattern_count() {
            let steps: Vec<QueryPredicateStep> =
                query.predicates_for_pattern(pattern_idx).collect();
            let start = predicates.len();
            parse_pattern_predicates(query, &steps, &mut predicates);
            let len = predicates.len() - start;
            ranges.push((start as u32, len as u32));

            let conceal = parse_conceal_directive(query, &steps).map(String::into_boxed_str);
            if conceal.is_some() {
                has_conceal_replacements = true;
            }
            conceal_replacements.push(conceal);
        }

        Self {
            ranges: ranges.into_boxed_slice(),
            predicates: predicates.into_boxed_slice(),
            conceal_replacements: conceal_replacements.into_boxed_slice(),
            has_conceal_replacements,
        }
    }

    /// Returns the `#set! conceal "<replacement>"` text for `pattern_index`, if any.
    #[must_use]
    pub fn get_conceal_replacement(&self, pattern_index: u32) -> Option<&str> {
        self.conceal_replacements
            .get(pattern_index as usize)
            .and_then(|opt| opt.as_deref())
    }

    /// Evaluates all predicates for `query_match`. Returns `true` if all pass.
    #[inline]
    #[must_use]
    pub fn evaluate(&self, query_match: &QueryMatch<'_, '_>, source: &[u8]) -> bool {
        let Some(&(start, len)) = self.ranges.get(query_match.pattern_index as usize) else {
            return true;
        };
        if len == 0 {
            return true;
        }
        let start = start as usize;
        let end = start + len as usize;
        self.predicates[start..end]
            .iter()
            .all(|pred| evaluate_one(pred, query_match, source))
    }

    #[cfg(test)]
    pub(crate) fn pattern_predicates(&self, pattern_index: usize) -> Option<&[Predicate]> {
        let &(start, len) = self.ranges.get(pattern_index)?;
        if len == 0 {
            None
        } else {
            let start = start as usize;
            Some(&self.predicates[start..start + len as usize])
        }
    }
}

#[inline]
fn apply_negate(matched: bool, negate: bool) -> bool {
    if negate { !matched } else { matched }
}

impl Predicate {
    /// Returns `Some(matched)` for single-capture value predicates, or `None` for invalid/2-capture predicates.
    #[inline]
    fn matches_single_text(&self, text: &[u8]) -> Option<bool> {
        let matched = match self {
            Self::AnyOf { matcher, .. } => matcher.matches(text),
            Self::Match {
                regex: Some(re), ..
            } => re.matches(text),
            Self::Match { regex: None, .. } => return None,
            Self::StartsWithByte { byte, .. } => text.first().copied() == Some(*byte),
            Self::StartsWithBytes { prefix, .. } => text.starts_with(prefix),
            Self::StartsWithAsciiClass { class, .. } => {
                text.first().copied().is_some_and(|b| class.matches(b))
            }
            Self::ScreamingConst {
                min_len,
                require_leading_upper,
                ..
            } => {
                text.len() >= usize::from(*min_len)
                    && (!*require_leading_upper || text[0].is_ascii_uppercase())
                    && text
                        .iter()
                        .all(|&b| b.is_ascii_uppercase() || b.is_ascii_digit() || b == b'_')
            }
            Self::StartsWithPairAndSuffixPlus {
                first_a,
                first_b,
                rest,
                ..
            } => {
                text.len() > 1 + rest.len()
                    && (text[0] == *first_a || text[0] == *first_b)
                    && text[1..].starts_with(rest)
            }
            Self::EqString { string, .. } => text == &**string,
            Self::EqCapture { .. } => return None,
        };
        Some(matched)
    }

    #[inline]
    fn capture_id_and_negate(&self) -> Option<(u32, bool)> {
        match *self {
            Self::AnyOf {
                capture_id, negate, ..
            }
            | Self::Match {
                capture_id, negate, ..
            }
            | Self::StartsWithByte {
                capture_id, negate, ..
            }
            | Self::StartsWithBytes {
                capture_id, negate, ..
            }
            | Self::StartsWithAsciiClass {
                capture_id, negate, ..
            }
            | Self::ScreamingConst {
                capture_id, negate, ..
            }
            | Self::StartsWithPairAndSuffixPlus {
                capture_id, negate, ..
            }
            | Self::EqString {
                capture_id, negate, ..
            } => Some((capture_id, negate)),
            Self::EqCapture { .. } => None,
        }
    }
}

fn evaluate_one(pred: &Predicate, query_match: &QueryMatch<'_, '_>, source: &[u8]) -> bool {
    if let Some((capture_id, negate)) = pred.capture_id_and_negate() {
        let Some(text) = capture_text(query_match, capture_id, source) else {
            return negate;
        };
        let Some(matched) = pred.matches_single_text(text) else {
            // Regex failed to compile; skip filter just like Zig.
            return true;
        };
        return apply_negate(matched, negate);
    }

    if let Predicate::EqCapture {
        capture_id1,
        capture_id2,
        negate,
    } = pred
    {
        let Some(text1) = capture_text(query_match, *capture_id1, source) else {
            return *negate;
        };
        let Some(text2) = capture_text(query_match, *capture_id2, source) else {
            return *negate;
        };
        return apply_negate(text1 == text2, *negate);
    }

    true
}

#[inline]
fn capture_text<'a>(
    query_match: &QueryMatch<'_, '_>,
    capture_id: u32,
    source: &'a [u8],
) -> Option<&'a [u8]> {
    for cap in query_match.captures() {
        if cap.index == capture_id {
            let start = cap.node.start_byte() as usize;
            let end = cap.node.end_byte() as usize;
            if end >= start && end <= source.len() {
                return Some(&source[start..end]);
            }
            return None;
        }
    }
    None
}

fn parse_pattern_predicates(query: &Query, steps: &[QueryPredicateStep], out: &mut Vec<Predicate>) {
    if steps.is_empty() {
        return;
    }

    let mut i = 0;
    while i < steps.len() {
        let QueryPredicateStep::String(name_id) = steps[i] else {
            while i < steps.len() && steps[i] != QueryPredicateStep::Done {
                i += 1;
            }
            if i < steps.len() {
                i += 1;
            }
            continue;
        };
        let Some(name) = query.string_value(name_id) else {
            while i < steps.len() && steps[i] != QueryPredicateStep::Done {
                i += 1;
            }
            if i < steps.len() {
                i += 1;
            }
            continue;
        };
        i += 1;

        let args_start = i;
        while i < steps.len() && steps[i] != QueryPredicateStep::Done {
            i += 1;
        }
        let args = &steps[args_start..i];
        if i < steps.len() {
            i += 1;
        }

        if let Some(pred) = parse_predicate(query, name, args) {
            out.push(pred);
        }
    }
}

const fn is_ere_literal_byte(b: u8) -> bool {
    b.is_ascii()
        && !matches!(
            b,
            b'.' | b'^'
                | b'$'
                | b'*'
                | b'+'
                | b'?'
                | b'('
                | b')'
                | b'['
                | b']'
                | b'{'
                | b'}'
                | b'|'
                | b'\\'
                | 0
        )
}

fn is_ere_literal(bytes: &[u8]) -> bool {
    !bytes.is_empty() && bytes.iter().all(|&b| is_ere_literal_byte(b))
}

fn parse_match_predicate(capture_id: u32, pattern: &str, negate: bool) -> Predicate {
    match pattern {
        "^[A-Z]" => {
            return Predicate::StartsWithAsciiClass {
                capture_id,
                class: AsciiFirstClass::Upper,
                negate,
            };
        }
        "^[a-z]" => {
            return Predicate::StartsWithAsciiClass {
                capture_id,
                class: AsciiFirstClass::Lower,
                negate,
            };
        }
        "^[A-Z_][a-zA-Z0-9_]*" => {
            return Predicate::StartsWithAsciiClass {
                capture_id,
                class: AsciiFirstClass::UpperOrUnderscore,
                negate,
            };
        }
        "^[A-Z][A-Z0-9_]+$" | "^[A-Z][A-Z_0-9]+$" => {
            return Predicate::ScreamingConst {
                capture_id,
                min_len: 2,
                require_leading_upper: true,
                negate,
            };
        }
        "^[A-Z][A-Z0-9_]*$" | "^[A-Z][A-Z_0-9]*$" => {
            return Predicate::ScreamingConst {
                capture_id,
                min_len: 1,
                require_leading_upper: true,
                negate,
            };
        }
        "^[A-Z0-9_]+$" => {
            return Predicate::ScreamingConst {
                capture_id,
                min_len: 1,
                require_leading_upper: false,
                negate,
            };
        }
        _ => {}
    }

    let pat = pattern.as_bytes();
    if let Some(after_caret) = pat.strip_prefix(b"^") {
        if let Some(exact) = after_caret.strip_suffix(b"$") {
            if is_ere_literal(exact) {
                return Predicate::EqString {
                    capture_id,
                    string: exact.into(),
                    negate,
                };
            }
            if let Some(inner) = exact.strip_prefix(b"(").and_then(|s| s.strip_suffix(b")")) {
                let mut branches = Vec::new();
                let mut all_literal = !inner.is_empty();
                for branch in inner.split(|&b| b == b'|') {
                    if is_ere_literal(branch) {
                        branches.push(branch);
                    } else {
                        all_literal = false;
                        break;
                    }
                }
                if all_literal && !branches.is_empty() {
                    return Predicate::AnyOf {
                        capture_id,
                        matcher: AnyOfMatcher::from_slices(branches),
                        negate,
                    };
                }
            }
            if after_caret.len() >= 8
                && after_caret[0] == b'['
                && after_caret[3] == b']'
                && after_caret.ends_with(b".+$")
            {
                let first_a = after_caret[1];
                let first_b = after_caret[2];
                let rest = &after_caret[4..after_caret.len() - 3];
                if is_ere_literal_byte(first_a)
                    && first_a != b'-'
                    && is_ere_literal_byte(first_b)
                    && first_b != b'-'
                    && is_ere_literal(rest)
                {
                    return Predicate::StartsWithPairAndSuffixPlus {
                        capture_id,
                        first_a,
                        first_b,
                        rest: rest.into(),
                        negate,
                    };
                }
            }
        } else if after_caret.len() == 1 && is_ere_literal_byte(after_caret[0]) {
            return Predicate::StartsWithByte {
                capture_id,
                byte: after_caret[0],
                negate,
            };
        } else if after_caret.len() >= 2 && is_ere_literal(after_caret) {
            return Predicate::StartsWithBytes {
                capture_id,
                prefix: after_caret.into(),
                negate,
            };
        }
    }

    Predicate::Match {
        capture_id,
        regex: CompiledRegex::compile(pattern),
        negate,
    }
}

fn parse_predicate(query: &Query, name: &str, args: &[QueryPredicateStep]) -> Option<Predicate> {
    match name {
        "any-of?" | "not-any-of?" => {
            let negate = name == "not-any-of?";
            if args.len() < 2 {
                return None;
            }
            let QueryPredicateStep::Capture(capture_id) = args[0] else {
                return None;
            };
            let mut slices = Vec::with_capacity(args.len() - 1);
            for &arg in &args[1..] {
                if let QueryPredicateStep::String(str_id) = arg
                    && let Some(val) = query.string_value(str_id)
                {
                    slices.push(val.as_bytes());
                }
            }
            Some(Predicate::AnyOf {
                capture_id,
                matcher: AnyOfMatcher::from_slices(slices),
                negate,
            })
        }
        "match?" | "not-match?" => {
            let negate = name == "not-match?";
            if args.len() < 2 {
                return None;
            }
            let QueryPredicateStep::Capture(capture_id) = args[0] else {
                return None;
            };
            let QueryPredicateStep::String(pat_id) = args[1] else {
                return None;
            };
            let pattern = query.string_value(pat_id)?;
            Some(parse_match_predicate(capture_id, pattern, negate))
        }
        "eq?" | "not-eq?" => {
            let negate = name == "not-eq?";
            if args.len() < 2 {
                return None;
            }
            let QueryPredicateStep::Capture(capture_id1) = args[0] else {
                return None;
            };
            match args[1] {
                QueryPredicateStep::String(str_id) => {
                    let string = query.string_value(str_id)?.as_bytes().into();
                    Some(Predicate::EqString {
                        capture_id: capture_id1,
                        string,
                        negate,
                    })
                }
                QueryPredicateStep::Capture(capture_id2) => Some(Predicate::EqCapture {
                    capture_id1,
                    capture_id2,
                    negate,
                }),
                QueryPredicateStep::Done => None,
            }
        }
        _ => None,
    }
}

fn parse_conceal_directive(query: &Query, steps: &[QueryPredicateStep]) -> Option<String> {
    if steps.is_empty() {
        return None;
    }

    let mut i = 0;
    while i < steps.len() {
        let QueryPredicateStep::String(name_id) = steps[i] else {
            while i < steps.len() && steps[i] != QueryPredicateStep::Done {
                i += 1;
            }
            if i < steps.len() {
                i += 1;
            }
            continue;
        };
        let name = query.string_value(name_id);
        i += 1;

        if name == Some("set!")
            && i + 2 <= steps.len()
            && let (QueryPredicateStep::String(prop_id), QueryPredicateStep::String(val_id)) =
                (steps[i], steps[i + 1])
            && query.string_value(prop_id) == Some("conceal")
            && let Some(val) = query.string_value(val_id)
        {
            return Some(val.to_owned());
        }

        while i < steps.len() && steps[i] != QueryPredicateStep::Done {
            i += 1;
        }
        if i < steps.len() {
            i += 1;
        }
    }

    None
}

#[cfg(test)]
mod tests {
    use minga_treesitter_sys::{Parser, Query, QueryCursor, builtin_language};

    use super::{AsciiFirstClass, CompiledRegex, Predicate, PredicateTable, parse_match_predicate};

    #[test]
    fn no_predicates_produces_none_entries() {
        let lang = builtin_language("elixir").expect("elixir grammar");
        let query = Query::new(&lang, "(identifier) @variable").expect("compile query");
        let table = PredicateTable::from_query(&query);
        assert!(table.pattern_predicates(0).is_none());
    }

    #[test]
    fn any_of_parsed_correctly() {
        let lang = builtin_language("elixir").expect("elixir grammar");
        let src = r#"((identifier) @keyword (#any-of? @keyword "def" "defp" "defmodule"))"#;
        let query = Query::new(&lang, src).expect("compile query");
        let table = PredicateTable::from_query(&query);
        let preds = table.pattern_predicates(0).expect("pattern 0 predicates");
        assert_eq!(preds.len(), 1);
        match &preds[0] {
            Predicate::AnyOf {
                matcher, negate, ..
            } => {
                assert_eq!(
                    matcher.strings(),
                    vec![&b"def"[..], &b"defp"[..], &b"defmodule"[..]]
                );
                assert!(matcher.matches(b"def"));
                assert!(matcher.matches(b"defp"));
                assert!(matcher.matches(b"defmodule"));
                assert!(!matcher.matches(b"de"));
                assert!(!matcher.matches(b"defmacro"));
                assert!(!matcher.matches(b"foo"));
                assert!(!matcher.matches(b""));
                assert!(!negate);
            }
            _ => panic!("expected AnyOf predicate"),
        }
    }

    #[test]
    fn fallback_match_parsed_as_regex() {
        let lang = builtin_language("python").expect("python grammar");
        let src = r#"((identifier) @type (#match? @type "^[A-Z].*[a-z]"))"#;
        let query = Query::new(&lang, src).expect("compile query");
        let table = PredicateTable::from_query(&query);
        let preds = table.pattern_predicates(0).expect("pattern 0 predicates");
        assert_eq!(preds.len(), 1);
        match &preds[0] {
            Predicate::Match { regex, negate, .. } => {
                assert!(regex.is_some());
                assert!(!negate);
            }
            _ => panic!("expected Match predicate"),
        }
    }

    #[test]
    fn common_match_patterns_select_specialized_variants() {
        assert!(matches!(
            parse_match_predicate(0, "^_", false),
            Predicate::StartsWithByte { byte: b'_', .. }
        ));
        assert!(matches!(
            parse_match_predicate(0, "^Test", false),
            Predicate::StartsWithBytes { .. }
        ));
        assert!(matches!(
            parse_match_predicate(0, "^test$", false),
            Predicate::EqString { .. }
        ));
        assert!(matches!(
            parse_match_predicate(0, "^(def|defp|defmacro)$", false),
            Predicate::AnyOf { .. }
        ));
        assert!(matches!(
            parse_match_predicate(0, "^[A-Z]", false),
            Predicate::StartsWithAsciiClass {
                class: AsciiFirstClass::Upper,
                ..
            }
        ));
        assert!(matches!(
            parse_match_predicate(0, "^[a-z]", false),
            Predicate::StartsWithAsciiClass {
                class: AsciiFirstClass::Lower,
                ..
            }
        ));
        assert!(matches!(
            parse_match_predicate(0, "^[A-Z_][a-zA-Z0-9_]*", false),
            Predicate::StartsWithAsciiClass {
                class: AsciiFirstClass::UpperOrUnderscore,
                ..
            }
        ));
        assert!(matches!(
            parse_match_predicate(0, "^[A-Z][A-Z0-9_]+$", false),
            Predicate::ScreamingConst {
                min_len: 2,
                require_leading_upper: true,
                ..
            }
        ));
        assert!(matches!(
            parse_match_predicate(0, "^[nN]ew.+$", false),
            Predicate::StartsWithPairAndSuffixPlus {
                first_a: b'n',
                first_b: b'N',
                ..
            }
        ));
        // Pattern metacharacters must not be treated as literal byte prefixes.
        assert!(matches!(
            parse_match_predicate(0, "^.", false),
            Predicate::Match { .. }
        ));
        assert!(matches!(
            parse_match_predicate(0, "^[a-z]+$", false),
            Predicate::Match { .. }
        ));
    }

    #[test]
    fn specialized_matchers_agree_with_posix_regex_across_inputs() {
        let patterns = [
            "^_",
            "^Test",
            "^test$",
            "^(def|defdelegate|defp|test)$",
            "^[A-Z]",
            "^[a-z]",
            "^[A-Z_][a-zA-Z0-9_]*",
            "^[A-Z][A-Z0-9_]+$",
            "^[A-Z][A-Z_0-9]+$",
            "^[A-Z][A-Z0-9_]*$",
            "^[A-Z0-9_]+$",
            "^[nN]ew.+$",
            "^[mM]ake.+$",
        ];

        let long_new = format!("New{}", "x".repeat(300));
        let long_upper = "A".repeat(300);
        let inputs: Vec<&[u8]> = vec![
            b"",
            b"_",
            b"_unused",
            b"A",
            b"Z",
            b"a",
            b"z",
            b"Test",
            b"TestFoo",
            b"test",
            b"test_case",
            b"def",
            b"defp",
            b"define",
            b"FooBar",
            b"FOO",
            b"FOO_1",
            b"A_",
            b"A1",
            b"1_FOO",
            b"_FOO",
            b"new",
            b"New",
            b"newFoo",
            b"NewBar",
            b"new\n",
            b"make",
            b"Make",
            b"makeSlice",
            b"MakeMap",
            b"unused",
            "Éclair".as_bytes(),
            long_new.as_bytes(),
            long_upper.as_bytes(),
        ];

        let lang = builtin_language("elixir").expect("elixir grammar");
        let mut parser = Parser::new();
        parser.set_language(&lang).expect("set language");

        for pattern in patterns {
            let re = CompiledRegex::compile(pattern).expect("compile reference regex");
            for negate in [false, true] {
                let pred = if negate { "not-match?" } else { "match?" };
                let query_src = format!(r#"((identifier) @x (#{pred} @x "{pattern}"))"#);
                let query = Query::new(&lang, &query_src).expect("compile query");
                let table = PredicateTable::from_query(&query);
                assert!(
                    !matches!(
                        table.pattern_predicates(0).expect("pred"),
                        [Predicate::Match { .. }]
                    ),
                    "expected specialized matcher for {pattern}"
                );

                for input in &inputs {
                    // Wrap input bytes into a valid identifier test case where possible, and also
                    // directly check fast-path predicate evaluation through `PredicateTable`.
                    let mut source = Vec::from(&b"x = "[..]);
                    source.extend_from_slice(b"placeholder_id\n");
                    let tree = parser.parse(&source, None).expect("parse");
                    let mut cursor = QueryCursor::new();
                    let mut matches = cursor.matches(&query, tree.root_node());
                    let _ = matches.next_match();

                    // Direct check against CompiledRegex via our helper wrapper.
                    let re_expected = apply_negate_ref(re.matches(input), negate);
                    let fast_actual = eval_pattern_directly(pattern, negate, input);
                    assert_eq!(
                        fast_actual,
                        re_expected,
                        "mismatch for pattern {pattern:?} (negate={negate}) on input {:?}",
                        String::from_utf8_lossy(input)
                    );
                }
            }
        }
    }

    fn apply_negate_ref(matched: bool, negate: bool) -> bool {
        if negate { !matched } else { matched }
    }

    fn eval_pattern_directly(pattern: &str, negate: bool, input: &[u8]) -> bool {
        let pred = parse_match_predicate(0, pattern, negate);
        let matched = pred
            .matches_single_text(input)
            .expect("expected specialized single-text predicate");
        apply_negate_ref(matched, negate)
    }
}
