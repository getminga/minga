//! Tree-sitter query predicate evaluation (`#any-of?`, `#match?`, `#eq?`, `#set! conceal`, and negations).

use minga_treesitter_sys::{Query, QueryMatch, QueryPredicateStep};

use crate::posix_regex::CompiledRegex;

/// A single parsed predicate from a tree-sitter query pattern.
pub enum Predicate {
    /// `#any-of? @capture "str1" "str2" ...` or `#not-any-of?`
    AnyOf {
        capture_id: u32,
        strings: Vec<Vec<u8>>,
        negate: bool,
    },
    /// `#match? @capture "regex"` or `#not-match?`
    Match {
        capture_id: u32,
        regex: Option<CompiledRegex>,
        negate: bool,
    },
    /// Fast path for simple `^x` match predicates.
    StartsWithByte {
        capture_id: u32,
        byte: u8,
        negate: bool,
    },
    /// `#eq? @capture "string"` or `#not-eq?`
    EqString {
        capture_id: u32,
        string: Vec<u8>,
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
    entries: Vec<Option<Vec<Predicate>>>,
    conceal_replacements: Vec<Option<String>>,
    pub has_conceal_replacements: bool,
}

impl PredicateTable {
    /// Builds a predicate table from a compiled [`Query`].
    #[must_use]
    pub fn from_query(query: &Query) -> Self {
        let pattern_count = query.pattern_count() as usize;
        let mut entries = Vec::with_capacity(pattern_count);
        let mut conceal_replacements = Vec::with_capacity(pattern_count);
        let mut has_conceal_replacements = false;

        for pattern_idx in 0..query.pattern_count() {
            let steps: Vec<QueryPredicateStep> =
                query.predicates_for_pattern(pattern_idx).collect();
            entries.push(parse_pattern_predicates(query, &steps));
            let conceal = parse_conceal_directive(query, &steps);
            if conceal.is_some() {
                has_conceal_replacements = true;
            }
            conceal_replacements.push(conceal);
        }

        Self {
            entries,
            conceal_replacements,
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
    #[must_use]
    pub fn evaluate(&self, query_match: &QueryMatch<'_, '_>, source: &[u8]) -> bool {
        let Some(Some(preds)) = self.entries.get(query_match.pattern_index as usize) else {
            return true;
        };
        preds
            .iter()
            .all(|pred| evaluate_one(pred, query_match, source))
    }

    #[cfg(test)]
    pub(crate) fn pattern_predicates(&self, pattern_index: usize) -> Option<&[Predicate]> {
        self.entries
            .get(pattern_index)
            .and_then(|opt| opt.as_deref())
    }
}

fn evaluate_one(pred: &Predicate, query_match: &QueryMatch<'_, '_>, source: &[u8]) -> bool {
    match pred {
        Predicate::AnyOf {
            capture_id,
            strings,
            negate,
        } => {
            let Some(text) = capture_text(query_match, *capture_id, source) else {
                return *negate;
            };
            let matched = strings.iter().any(|s| s.as_slice() == text);
            if *negate { !matched } else { matched }
        }
        Predicate::Match {
            capture_id,
            regex,
            negate,
        } => {
            let Some(text) = capture_text(query_match, *capture_id, source) else {
                return *negate;
            };
            let Some(re) = regex else {
                // Regex failed to compile; skip filter just like Zig.
                return true;
            };
            let matched = re.matches(text);
            if *negate { !matched } else { matched }
        }
        Predicate::StartsWithByte {
            capture_id,
            byte,
            negate,
        } => {
            let Some(text) = capture_text(query_match, *capture_id, source) else {
                return *negate;
            };
            let matched = text.first().copied() == Some(*byte);
            if *negate { !matched } else { matched }
        }
        Predicate::EqString {
            capture_id,
            string,
            negate,
        } => {
            let Some(text) = capture_text(query_match, *capture_id, source) else {
                return *negate;
            };
            let equal = text == string.as_slice();
            if *negate { !equal } else { equal }
        }
        Predicate::EqCapture {
            capture_id1,
            capture_id2,
            negate,
        } => {
            let Some(text1) = capture_text(query_match, *capture_id1, source) else {
                return *negate;
            };
            let Some(text2) = capture_text(query_match, *capture_id2, source) else {
                return *negate;
            };
            let equal = text1 == text2;
            if *negate { !equal } else { equal }
        }
    }
}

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

fn parse_pattern_predicates(query: &Query, steps: &[QueryPredicateStep]) -> Option<Vec<Predicate>> {
    if steps.is_empty() {
        return None;
    }

    let mut preds = Vec::new();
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
            preds.push(pred);
        }
    }

    if preds.is_empty() { None } else { Some(preds) }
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
            let mut strings = Vec::with_capacity(args.len() - 1);
            for &arg in &args[1..] {
                if let QueryPredicateStep::String(str_id) = arg
                    && let Some(val) = query.string_value(str_id)
                {
                    strings.push(val.as_bytes().to_vec());
                }
            }
            Some(Predicate::AnyOf {
                capture_id,
                strings,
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
            let pat_bytes = pattern.as_bytes();
            if pat_bytes.len() == 2 && pat_bytes[0] == b'^' {
                return Some(Predicate::StartsWithByte {
                    capture_id,
                    byte: pat_bytes[1],
                    negate,
                });
            }
            let regex = CompiledRegex::compile(pattern);
            Some(Predicate::Match {
                capture_id,
                regex,
                negate,
            })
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
                    let string = query.string_value(str_id)?.as_bytes().to_vec();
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
    use minga_treesitter_sys::{Query, builtin_language};

    use super::{Predicate, PredicateTable};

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
                strings, negate, ..
            } => {
                assert_eq!(
                    strings,
                    &[b"def".to_vec(), b"defp".to_vec(), b"defmodule".to_vec()]
                );
                assert!(!negate);
            }
            _ => panic!("expected AnyOf predicate"),
        }
    }

    #[test]
    fn match_parsed_correctly() {
        let lang = builtin_language("elixir").expect("elixir grammar");
        let src = r#"((identifier) @type (#match? @type "^[A-Z]"))"#;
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
}
