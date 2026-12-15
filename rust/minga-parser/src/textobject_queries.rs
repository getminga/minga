//! Text-object queries for one language, compiled from `textobjects.scm`.
//!
//! Selections (`vif`, `vac`) need `.inside` and `.around` captures. Jump positions (`]f`, `[t`)
//! need only `.around` captures and predicate operands, so positions run from a second
//! compilation of the same source with every other capture disabled.

use minga_treesitter_sys::{Language, Query, QueryError, QueryPredicateStep};

use crate::predicates::PredicateTable;

/// Compiled selection and position queries for text objects, sharing one predicate table.
pub struct TextobjectQueries {
    /// The query as written, used by `find_textobject`.
    pub selection: Query,
    /// Derived query with non-`.around`, non-predicate-operand captures disabled.
    positions: Option<Query>,
    /// Predicates parsed from `selection` (valid for both because pattern/capture IDs match).
    pub predicates: PredicateTable,
}

impl TextobjectQueries {
    /// Compiles `source` against `language` into selection and positions queries plus predicates.
    pub fn compile(language: &Language, source: &str) -> Result<Self, QueryError> {
        let selection = Query::new(language, source)?;
        let positions = match Query::new(language, source) {
            Ok(mut q) => {
                disable_captures_positions_do_not_read(&mut q);
                Some(q)
            }
            Err(_) => None,
        };
        let predicates = PredicateTable::from_query(&selection);
        Ok(Self {
            selection,
            positions,
            predicates,
        })
    }

    /// Returns the optimized positions query (falling back to `selection` if unavailable).
    #[must_use]
    pub fn positions_query(&self) -> &Query {
        self.positions.as_ref().unwrap_or(&self.selection)
    }
}

fn disable_captures_positions_do_not_read(query: &mut Query) {
    let capture_count = query.capture_count();
    let mut to_disable = Vec::new();
    for capture_id in 0..capture_count {
        let Some(name) = query.capture_name(capture_id) else {
            continue;
        };
        if name.ends_with(".around") || is_predicate_operand(query, capture_id) {
            continue;
        }
        to_disable.push(name.to_owned());
    }
    for name in to_disable {
        query.disable_capture(&name);
    }
}

fn is_predicate_operand(query: &Query, capture_id: u32) -> bool {
    for pattern_idx in 0..query.pattern_count() {
        for step in query.predicates_for_pattern(pattern_idx) {
            if step == QueryPredicateStep::Capture(capture_id) {
                return true;
            }
        }
    }
    false
}
