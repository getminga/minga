//! Optional query-cursor and injection work counters for `highlight-bench` (`feature = "work-counters"`).

use std::time::Instant;

/// Query category whose cursor work is tracked separately.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(usize)]
pub enum WorkQuery {
    Highlights = 0,
    Injections = 1,
    InjectedHighlights = 2,
    Folds = 3,
    TextobjectPositions = 4,
    Symbols = 5,
}

impl WorkQuery {
    pub const ALL: [Self; 6] = [
        Self::Highlights,
        Self::Injections,
        Self::InjectedHighlights,
        Self::Folds,
        Self::TextobjectPositions,
        Self::Symbols,
    ];

    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Self::Highlights => "highlights",
            Self::Injections => "injections",
            Self::InjectedHighlights => "injected_highlights",
            Self::Folds => "folds",
            Self::TextobjectPositions => "textobject_positions",
            Self::Symbols => "symbols",
        }
    }
}

/// Deterministic cursor counts for one query kind.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct QueryWork {
    pub cursors: u64,
    pub matches: u64,
    pub captures: u64,
}

/// Per-language work counters for up to 8 injected languages.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct InjectedLanguageWork {
    pub language: String,
    pub regions: u64,
    pub layers: u64,
    pub parses: u64,
    pub parse_ns: u64,
    pub query_ns: u64,
}

/// Work recorded since the last `reset_work`.
#[derive(Clone, Debug, Default)]
pub struct Work {
    pub queries: [QueryWork; 6],
    pub injection_regions: u64,
    pub injected_parses: u64,
    pub injected_layers_kept: u64,
    pub injected_parse_ns: u64,
    pub injected_query_ns: u64,
    pub injected_languages: Vec<InjectedLanguageWork>,
}

impl Work {
    /// Resets all counters to zero.
    pub fn reset(&mut self) {
        *self = Self::default();
    }

    #[inline]
    pub fn count_cursor(&mut self, query: WorkQuery) {
        #[cfg(feature = "work-counters")]
        {
            self.queries[query as usize].cursors += 1;
        }
        #[cfg(not(feature = "work-counters"))]
        let _ = query;
    }

    #[inline]
    pub fn count_match(&mut self, query: WorkQuery, capture_count: usize) {
        #[cfg(feature = "work-counters")]
        {
            let entry = &mut self.queries[query as usize];
            entry.matches += 1;
            entry.captures += capture_count as u64;
        }
        #[cfg(not(feature = "work-counters"))]
        let _ = (query, capture_count);
    }

    #[inline]
    pub fn add_injection_regions(&mut self, count: usize) {
        #[cfg(feature = "work-counters")]
        {
            self.injection_regions += count as u64;
        }
        #[cfg(not(feature = "work-counters"))]
        let _ = count;
    }

    #[inline]
    #[must_use]
    pub fn start_timer() -> Option<Instant> {
        #[cfg(feature = "work-counters")]
        {
            Some(Instant::now())
        }
        #[cfg(not(feature = "work-counters"))]
        {
            None
        }
    }

    #[inline]
    pub fn record_injected_layer(
        &mut self,
        language: &str,
        regions: usize,
        kept: bool,
        parse_ns: u64,
    ) -> Option<usize> {
        #[cfg(feature = "work-counters")]
        {
            if kept {
                self.injected_layers_kept += 1;
            } else {
                self.injected_parses += 1;
                self.injected_parse_ns += parse_ns;
            }

            let idx = if let Some(pos) = self
                .injected_languages
                .iter()
                .position(|entry| entry.language == language)
            {
                pos
            } else if self.injected_languages.len() < 8 {
                self.injected_languages.push(InjectedLanguageWork {
                    language: language.to_owned(),
                    ..Default::default()
                });
                self.injected_languages.len() - 1
            } else {
                return None;
            };

            let slot = &mut self.injected_languages[idx];
            slot.regions += regions as u64;
            slot.layers += 1;
            if !kept {
                slot.parses += 1;
                slot.parse_ns += parse_ns;
            }
            Some(idx)
        }
        #[cfg(not(feature = "work-counters"))]
        {
            let _ = (language, regions, kept, parse_ns);
            None
        }
    }

    #[inline]
    pub fn record_injected_query_time(&mut self, slot_idx: Option<usize>, query_ns: u64) {
        #[cfg(feature = "work-counters")]
        {
            self.injected_query_ns += query_ns;
            if let Some(idx) = slot_idx
                && let Some(slot) = self.injected_languages.get_mut(idx)
            {
                slot.query_ns += query_ns;
            }
        }
        #[cfg(not(feature = "work-counters"))]
        let _ = (slot_idx, query_ns);
    }
}
