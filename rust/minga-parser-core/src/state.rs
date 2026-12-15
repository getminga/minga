//! Pure, HashMap-free per-buffer parser state machine modeling `ParserLifecycle.tla` and `ParserKeyOrder.tla`.
//!
//! Tracks bounded buffer slots with generation fencing across close/reopen,
//! monotonic document sequence fencing, incremental edit range bounds validation,
//! `prepare_language` / grammar availability readiness, per-frame `set_budget`
//! tracking in microseconds, and synchronous FIFO barrier responses.

use crate::types::{
    AncestorChainResult, BARRIER_BUFFER_ID, BudgetExceeded, BudgetSubject, DocumentSymbolsResult,
    EditBuffer, EditDelta, GrammarLoaded, LanguageAtResponse, MAX_BUFFERS, MAX_LANGUAGES,
    MatchItemResult, NodeInfo, ParseBuffer, ParserCommand, ParserEvent, QueryLanguageAt,
    RequestReparse, TextobjectResult, TextobjectTargetResult,
};

/// Which query table a `set_*_query` command updates.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum QueryKind {
    Highlight,
    Injection,
    Fold,
    Indent,
    Textobject,
    Tags,
}

/// Which synchronous AST/query request was admitted for execution.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RequestKind {
    LanguageAt,
    Indent,
    Textobject,
    MatchItem,
    StructuralNav,
    AncestorChain,
    TextobjectTarget,
    DocumentSymbols,
}

/// Pure side-effect decision produced by a `ParserState` transition.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Effect {
    EmitEvent(ParserEvent),
    /// Sends the short form of `indent_result` with the incoming request ID.
    IndentUnavailable(u32),
    LoadGrammar {
        name: Vec<u8>,
        path: Vec<u8>,
    },
    PrepareLanguage {
        name: Vec<u8>,
    },
    SetLanguage {
        buffer_id: u32,
        generation: u64,
        name: Vec<u8>,
    },
    SetQuery {
        buffer_id: u32,
        kind: QueryKind,
        query: Vec<u8>,
    },
    RunFullParse {
        buffer_id: u32,
        generation: u64,
        version: u32,
        source_len: usize,
    },
    RunIncrementalParse {
        buffer_id: u32,
        generation: u64,
        version: u32,
        edit_count: usize,
        new_source_len: usize,
    },
    ExecuteRequest {
        buffer_id: u32,
        generation: u64,
        version: u32,
        kind: RequestKind,
        request_id: u32,
    },
    CloseBuffer {
        buffer_id: u32,
        previous_generation: u64,
    },
}

/// High-level outcome status of applying one command.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TransitionStatus {
    Applied,
    StaleEdit,
    BudgetExceeded,
    LanguageUnavailable,
    AlreadyPrepared,
    BarrierAnswered,
    BufferMissingOrClosed,
    CapacityExceeded,
}

/// Result of one pure state transition on `ParserState`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TransitionOutcome {
    pub status: TransitionStatus,
    pub effects: Vec<Effect>,
}

/// Snapshot of a buffer's `(buffer_id, generation, sequence)` attached to an async request (`ParserKeyOrder.tla`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RequestFence {
    pub buffer_id: u32,
    pub generation: u64,
    pub sequence: u64,
}

/// Verdict when checking whether an async response still matches the buffer state that requested it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FenceVerdict {
    Valid,
    StaleClosed,
    StaleGeneration,
    StaleSequence,
    UnusableTree,
}

/// Per-frame microsecond budget state (`set_budget` 0x44).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BudgetState {
    /// `None` means unlimited (`set_budget(0)` or no `set_budget` in the current frame).
    pub limit_micros: Option<u64>,
    pub spent_micros: u64,
}

impl BudgetState {
    /// Unlimited budget with zero elapsed microseconds.
    pub fn unlimited() -> Self {
        Self {
            limit_micros: None,
            spent_micros: 0,
        }
    }

    /// Installs a millisecond limit (`0` means unlimited) and resets elapsed microseconds.
    pub fn set_milliseconds(&mut self, milliseconds: u32) {
        self.limit_micros = if milliseconds == 0 {
            None
        } else {
            Some(u64::from(milliseconds) * 1_000)
        };
        self.spent_micros = 0;
    }

    /// Returns `true` if adding `additional_micros` would exceed the active limit.
    pub fn is_exceeded_after(&self, additional_micros: u64) -> bool {
        match self.limit_micros {
            None => false,
            Some(limit) => {
                if self.spent_micros >= limit {
                    true
                } else {
                    additional_micros > limit - self.spent_micros
                }
            }
        }
    }

    /// Adds `additional_micros` using overflow-safe comparison and returns whether the budget is exceeded.
    pub fn charge(&mut self, additional_micros: u64) -> bool {
        let exceeded = self.is_exceeded_after(additional_micros);
        if additional_micros > u64::MAX - self.spent_micros {
            self.spent_micros = u64::MAX;
        } else {
            self.spent_micros += additional_micros;
        }
        exceeded
    }
}

/// Lifecycle state of one buffer slot.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BufferSlot {
    pub buffer_id: u32,
    pub active: bool,
    pub generation: u64,
    pub current_version: u32,
    pub sequence: u64,
    pub has_parsed: bool,
    pub has_tree: bool,
    pub source_len: usize,
    pub language: Option<Vec<u8>>,
}

/// Readiness entry for one grammar/language.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LanguageSlot {
    pub name: Vec<u8>,
    pub loaded: bool,
    pub prepared: bool,
    pub highlight_query_set: bool,
    pub injection_query_set: bool,
    pub fold_query_set: bool,
    pub indent_query_set: bool,
    pub textobject_query_set: bool,
    pub tags_query_revisions: u64,
}

/// Pure, bounded state machine for the `minga-parser` Port process.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ParserState {
    slots: Vec<BufferSlot>,
    languages: Vec<LanguageSlot>,
    last_language: Option<Vec<u8>>,
    next_generation: u64,
    budget: BudgetState,
    max_buffers: usize,
    max_languages: usize,
}

impl Default for ParserState {
    fn default() -> Self {
        Self::new()
    }
}

impl ParserState {
    /// Creates an empty parser state with default bounded capacities.
    pub fn new() -> Self {
        Self {
            slots: Vec::new(),
            languages: Vec::new(),
            last_language: None,
            next_generation: 1,
            budget: BudgetState::unlimited(),
            max_buffers: MAX_BUFFERS,
            max_languages: MAX_LANGUAGES,
        }
    }

    /// Creates a parser state with explicit slot bounds (clamped to protocol maximums).
    pub fn with_bounds(max_buffers: usize, max_languages: usize) -> Self {
        let clamped_buffers = if max_buffers > MAX_BUFFERS {
            MAX_BUFFERS
        } else {
            max_buffers
        };
        let clamped_languages = if max_languages > MAX_LANGUAGES {
            MAX_LANGUAGES
        } else {
            max_languages
        };
        Self {
            slots: Vec::new(),
            languages: Vec::new(),
            last_language: None,
            next_generation: 1,
            budget: BudgetState::unlimited(),
            max_buffers: clamped_buffers,
            max_languages: clamped_languages,
        }
    }

    /// Clears the per-frame budget at the start of a new Port packet/frame.
    pub fn begin_frame(&mut self) {
        self.budget = BudgetState::unlimited();
    }

    /// Returns the active frame budget state.
    pub fn budget(&self) -> BudgetState {
        self.budget
    }

    /// Registers a built-in or preloaded grammar as available.
    pub fn register_language(&mut self, name: &[u8]) -> bool {
        match self.find_language_index(name) {
            Some(idx) => {
                if idx < self.languages.len() {
                    self.languages[idx].loaded = true;
                }
                true
            }
            None => {
                if self.languages.len() >= self.max_languages {
                    return false;
                }
                self.languages.push(LanguageSlot {
                    name: copy_bytes(name),
                    loaded: true,
                    prepared: false,
                    highlight_query_set: false,
                    injection_query_set: false,
                    fold_query_set: false,
                    indent_query_set: false,
                    textobject_query_set: false,
                    tags_query_revisions: 0,
                });
                true
            }
        }
    }

    /// Records the result of an asynchronous `LoadGrammar` operation and emits `GrammarLoaded`.
    pub fn complete_grammar_load(&mut self, name: &[u8], success: bool) -> TransitionOutcome {
        if success && !self.register_language(name) {
            return TransitionOutcome {
                status: TransitionStatus::CapacityExceeded,
                effects: vec![Effect::EmitEvent(ParserEvent::GrammarLoaded(
                    GrammarLoaded {
                        success: false,
                        name: copy_bytes(name),
                    },
                ))],
            };
        }
        TransitionOutcome {
            status: TransitionStatus::Applied,
            effects: vec![Effect::EmitEvent(ParserEvent::GrammarLoaded(
                GrammarLoaded {
                    success,
                    name: copy_bytes(name),
                },
            ))],
        }
    }

    /// Returns a shared reference to a buffer slot by `buffer_id`, if allocated.
    pub fn buffer(&self, buffer_id: u32) -> Option<&BufferSlot> {
        let idx = match self.find_slot_index(buffer_id) {
            Some(i) => i,
            None => return None,
        };
        self.slots.get(idx)
    }

    /// Returns a shared reference to a language slot by name, if registered.
    pub fn language(&self, name: &[u8]) -> Option<&LanguageSlot> {
        let idx = match self.find_language_index(name) {
            Some(i) => i,
            None => return None,
        };
        self.languages.get(idx)
    }

    /// Captures the current `(buffer_id, generation, sequence)` fence for a usable tree.
    pub fn capture_fence(&self, buffer_id: u32) -> Option<RequestFence> {
        let slot = match self.buffer(buffer_id) {
            Some(s) => s,
            None => return None,
        };
        if !slot.active || !slot.has_tree {
            return None;
        }
        Some(RequestFence {
            buffer_id,
            generation: slot.generation,
            sequence: slot.sequence,
        })
    }

    /// Checks whether an async request answer still matches the buffer's generation and document sequence.
    pub fn check_response_fence(&self, fence: RequestFence) -> FenceVerdict {
        let slot = match self.buffer(fence.buffer_id) {
            Some(s) => s,
            None => return FenceVerdict::StaleClosed,
        };
        if !slot.active {
            return FenceVerdict::StaleClosed;
        }
        if slot.generation != fence.generation {
            return FenceVerdict::StaleGeneration;
        }
        if !slot.has_parsed || slot.sequence != fence.sequence {
            return FenceVerdict::StaleSequence;
        }
        if !slot.has_tree {
            return FenceVerdict::UnusableTree;
        }
        FenceVerdict::Valid
    }

    /// Checks whether a parse completion is fresh for `(buffer_id, generation, version)`.
    pub fn is_completion_fresh(&self, buffer_id: u32, generation: u64, version: u32) -> bool {
        let slot = match self.buffer(buffer_id) {
            Some(s) => s,
            None => return false,
        };
        if !slot.active || !slot.has_parsed {
            return false;
        }
        if slot.generation != generation {
            return false;
        }
        slot.has_tree && version == slot.current_version
    }

    /// Applies one decoded `ParserCommand` with zero simulated work cost.
    pub fn apply_command(&mut self, cmd: &ParserCommand) -> TransitionOutcome {
        self.apply_command_with_cost(cmd, 0)
    }

    /// Applies one decoded `ParserCommand` charging `work_micros` against the active frame budget.
    pub fn apply_command_with_cost(
        &mut self,
        cmd: &ParserCommand,
        work_micros: u64,
    ) -> TransitionOutcome {
        match cmd {
            ParserCommand::SetLanguage(c) => self.handle_set_language(c.buffer_id, &c.name),
            ParserCommand::ParseBuffer(c) => self.handle_parse_buffer(c, work_micros),
            ParserCommand::EditBuffer(c) => self.handle_edit_buffer(c, work_micros),
            ParserCommand::CloseBuffer(c) => self.handle_close_buffer(c.buffer_id),
            ParserCommand::SetBudget(c) => {
                self.budget.set_milliseconds(c.milliseconds);
                TransitionOutcome {
                    status: TransitionStatus::Applied,
                    effects: Vec::new(),
                }
            }
            ParserCommand::PrepareLanguage(c) => self.handle_prepare_language(&c.name),
            ParserCommand::LoadGrammar(c) => TransitionOutcome {
                status: TransitionStatus::Applied,
                effects: vec![Effect::LoadGrammar {
                    name: copy_bytes(&c.name),
                    path: copy_bytes(&c.path),
                }],
            },
            ParserCommand::QueryLanguageAt(c) => self.handle_query_language_at(c),
            ParserCommand::SetHighlightQuery(c) => {
                self.handle_set_query(c.buffer_id, QueryKind::Highlight, &c.query)
            }
            ParserCommand::SetInjectionQuery(c) => {
                self.handle_set_query(c.buffer_id, QueryKind::Injection, &c.query)
            }
            ParserCommand::SetFoldQuery(c) => {
                self.handle_set_query(c.buffer_id, QueryKind::Fold, &c.query)
            }
            ParserCommand::SetIndentQuery(c) => {
                self.handle_set_query(c.buffer_id, QueryKind::Indent, &c.query)
            }
            ParserCommand::SetTextobjectQuery(c) => {
                self.handle_set_query(c.buffer_id, QueryKind::Textobject, &c.query)
            }
            ParserCommand::SetTagsQuery(c) => {
                self.handle_set_query(c.buffer_id, QueryKind::Tags, &c.query)
            }
            ParserCommand::RequestIndent(c) => self.handle_budgeted_request(
                c.buffer_id,
                c.request_id,
                RequestKind::Indent,
                work_micros,
            ),
            ParserCommand::RequestTextobject(c) => self.handle_budgeted_request(
                c.buffer_id,
                c.request_id,
                RequestKind::Textobject,
                work_micros,
            ),
            ParserCommand::RequestTextobjectTarget(c) => self.handle_budgeted_request(
                c.buffer_id,
                c.request_id,
                RequestKind::TextobjectTarget,
                work_micros,
            ),
            ParserCommand::RequestDocumentSymbols(c) => self.handle_budgeted_request(
                c.buffer_id,
                c.request_id,
                RequestKind::DocumentSymbols,
                work_micros,
            ),
            ParserCommand::RequestMatchItem(c) => {
                self.handle_unbudgeted_request(c.buffer_id, c.request_id, RequestKind::MatchItem)
            }
            ParserCommand::RequestStructuralNav(c) => self.handle_unbudgeted_request(
                c.buffer_id,
                c.request_id,
                RequestKind::StructuralNav,
            ),
            ParserCommand::RequestAncestorChain(c) => self.handle_budgeted_request(
                c.buffer_id,
                c.request_id,
                RequestKind::AncestorChain,
                work_micros,
            ),
        }
    }

    fn handle_set_language(&mut self, buffer_id: u32, name: &[u8]) -> TransitionOutcome {
        let lang_idx = match self.find_language_index(name) {
            Some(i) => i,
            None => {
                return TransitionOutcome {
                    status: TransitionStatus::LanguageUnavailable,
                    effects: Vec::new(),
                };
            }
        };
        if lang_idx >= self.languages.len() || !self.languages[lang_idx].loaded {
            return TransitionOutcome {
                status: TransitionStatus::LanguageUnavailable,
                effects: Vec::new(),
            };
        }
        self.languages[lang_idx].prepared = true;
        self.last_language = Some(copy_bytes(name));
        let slot_idx = match self.ensure_open_slot(buffer_id) {
            Some(i) => i,
            None => {
                return TransitionOutcome {
                    status: TransitionStatus::CapacityExceeded,
                    effects: Vec::new(),
                };
            }
        };
        if slot_idx >= self.slots.len() {
            return TransitionOutcome {
                status: TransitionStatus::CapacityExceeded,
                effects: Vec::new(),
            };
        }
        let changed = match &self.slots[slot_idx].language {
            Some(prev) => !bytes_equal(prev, name),
            None => true,
        };
        if changed {
            self.slots[slot_idx].has_tree = false;
        }
        self.slots[slot_idx].language = Some(copy_bytes(name));
        let generation = self.slots[slot_idx].generation;
        TransitionOutcome {
            status: TransitionStatus::Applied,
            effects: vec![Effect::SetLanguage {
                buffer_id,
                generation,
                name: copy_bytes(name),
            }],
        }
    }

    fn handle_prepare_language(&mut self, name: &[u8]) -> TransitionOutcome {
        let idx = match self.find_language_index(name) {
            Some(i) => i,
            None => {
                return TransitionOutcome {
                    status: TransitionStatus::LanguageUnavailable,
                    effects: Vec::new(),
                };
            }
        };
        if idx >= self.languages.len() || !self.languages[idx].loaded {
            return TransitionOutcome {
                status: TransitionStatus::LanguageUnavailable,
                effects: Vec::new(),
            };
        }
        if self.languages[idx].prepared {
            return TransitionOutcome {
                status: TransitionStatus::AlreadyPrepared,
                effects: Vec::new(),
            };
        }
        self.languages[idx].prepared = true;
        TransitionOutcome {
            status: TransitionStatus::Applied,
            effects: vec![Effect::PrepareLanguage {
                name: copy_bytes(name),
            }],
        }
    }

    fn handle_parse_buffer(&mut self, cmd: &ParseBuffer, work_micros: u64) -> TransitionOutcome {
        let slot_idx = match self.ensure_open_slot(cmd.buffer_id) {
            Some(i) => i,
            None => {
                return TransitionOutcome {
                    status: TransitionStatus::CapacityExceeded,
                    effects: Vec::new(),
                };
            }
        };
        if slot_idx >= self.slots.len() {
            return TransitionOutcome {
                status: TransitionStatus::CapacityExceeded,
                effects: Vec::new(),
            };
        }
        if self.slots[slot_idx].language.is_none() {
            return TransitionOutcome {
                status: TransitionStatus::LanguageUnavailable,
                effects: Vec::new(),
            };
        }
        let exceeded = self.budget.charge(work_micros);
        self.slots[slot_idx].current_version = cmd.version;
        self.slots[slot_idx].sequence = self.slots[slot_idx].sequence.saturating_add(1);
        self.slots[slot_idx].has_parsed = true;
        self.slots[slot_idx].source_len = cmd.source.len();
        if exceeded {
            self.slots[slot_idx].has_tree = false;
            return TransitionOutcome {
                status: TransitionStatus::BudgetExceeded,
                effects: vec![Effect::EmitEvent(ParserEvent::BudgetExceeded(
                    BudgetExceeded {
                        subject: BudgetSubject::Parse,
                        buffer_id: cmd.buffer_id,
                        id: cmd.version,
                    },
                ))],
            };
        }
        self.slots[slot_idx].has_tree = true;
        let generation = self.slots[slot_idx].generation;
        TransitionOutcome {
            status: TransitionStatus::Applied,
            effects: vec![Effect::RunFullParse {
                buffer_id: cmd.buffer_id,
                generation,
                version: cmd.version,
                source_len: cmd.source.len(),
            }],
        }
    }

    fn handle_edit_buffer(&mut self, cmd: &EditBuffer, work_micros: u64) -> TransitionOutcome {
        let slot_idx = match self.find_slot_index(cmd.buffer_id) {
            Some(i) => i,
            None => return stale_edit_outcome(cmd.buffer_id),
        };
        if slot_idx >= self.slots.len() || !self.slots[slot_idx].active {
            return stale_edit_outcome(cmd.buffer_id);
        }
        if !self.slots[slot_idx].has_tree {
            return stale_edit_outcome(cmd.buffer_id);
        }
        let new_len = match validate_edit_deltas(self.slots[slot_idx].source_len, &cmd.edits) {
            Some(len) => len,
            _ => {
                self.slots[slot_idx].has_tree = false;
                self.slots[slot_idx].source_len = 0;
                return stale_edit_outcome(cmd.buffer_id);
            }
        };
        let exceeded = self.budget.charge(work_micros);
        self.slots[slot_idx].source_len = new_len;
        self.slots[slot_idx].current_version = cmd.version;
        self.slots[slot_idx].sequence = self.slots[slot_idx].sequence.saturating_add(1);
        self.slots[slot_idx].has_parsed = true;
        if exceeded {
            self.slots[slot_idx].has_tree = false;
            return TransitionOutcome {
                status: TransitionStatus::BudgetExceeded,
                effects: vec![Effect::EmitEvent(ParserEvent::BudgetExceeded(
                    BudgetExceeded {
                        subject: BudgetSubject::Parse,
                        buffer_id: cmd.buffer_id,
                        id: cmd.version,
                    },
                ))],
            };
        }
        self.slots[slot_idx].has_tree = true;
        let generation = self.slots[slot_idx].generation;
        TransitionOutcome {
            status: TransitionStatus::Applied,
            effects: vec![Effect::RunIncrementalParse {
                buffer_id: cmd.buffer_id,
                generation,
                version: cmd.version,
                edit_count: cmd.edits.len(),
                new_source_len: new_len,
            }],
        }
    }

    fn handle_close_buffer(&mut self, buffer_id: u32) -> TransitionOutcome {
        let idx = match self.find_slot_index(buffer_id) {
            Some(i) => i,
            None => {
                return TransitionOutcome {
                    status: TransitionStatus::BufferMissingOrClosed,
                    effects: Vec::new(),
                };
            }
        };
        if idx >= self.slots.len() || !self.slots[idx].active {
            return TransitionOutcome {
                status: TransitionStatus::BufferMissingOrClosed,
                effects: Vec::new(),
            };
        }
        let previous_generation = self.slots[idx].generation;
        self.slots[idx].active = false;
        self.slots[idx].has_tree = false;
        self.slots[idx].has_parsed = false;
        self.slots[idx].current_version = 0;
        self.slots[idx].sequence = 0;
        self.slots[idx].source_len = 0;
        self.slots[idx].language = None;
        TransitionOutcome {
            status: TransitionStatus::Applied,
            effects: vec![Effect::CloseBuffer {
                buffer_id,
                previous_generation,
            }],
        }
    }

    fn handle_set_query(
        &mut self,
        buffer_id: u32,
        kind: QueryKind,
        query: &[u8],
    ) -> TransitionOutcome {
        let buf_lang = self
            .buffer(buffer_id)
            .filter(|slot| slot.active)
            .and_then(|slot| slot.language.clone());
        let target_lang = buf_lang.or_else(|| self.last_language.clone());
        let Some(lang_name) = target_lang else {
            return TransitionOutcome {
                status: TransitionStatus::LanguageUnavailable,
                effects: Vec::new(),
            };
        };
        let Some(lang_idx) = self.find_language_index(&lang_name) else {
            return TransitionOutcome {
                status: TransitionStatus::LanguageUnavailable,
                effects: Vec::new(),
            };
        };
        if lang_idx >= self.languages.len() || !self.languages[lang_idx].loaded {
            return TransitionOutcome {
                status: TransitionStatus::LanguageUnavailable,
                effects: Vec::new(),
            };
        }
        self.last_language = Some(lang_name);

        let lang = &mut self.languages[lang_idx];
        match kind {
            QueryKind::Tags => {
                lang.tags_query_revisions = lang.tags_query_revisions.saturating_add(1);
            }
            QueryKind::Highlight => {
                if lang.highlight_query_set {
                    return TransitionOutcome {
                        status: TransitionStatus::AlreadyPrepared,
                        effects: Vec::new(),
                    };
                }
                lang.highlight_query_set = true;
            }
            QueryKind::Injection => {
                if lang.injection_query_set {
                    return TransitionOutcome {
                        status: TransitionStatus::AlreadyPrepared,
                        effects: Vec::new(),
                    };
                }
                lang.injection_query_set = true;
            }
            QueryKind::Fold => {
                if lang.fold_query_set {
                    return TransitionOutcome {
                        status: TransitionStatus::AlreadyPrepared,
                        effects: Vec::new(),
                    };
                }
                lang.fold_query_set = true;
            }
            QueryKind::Indent => {
                if lang.indent_query_set {
                    return TransitionOutcome {
                        status: TransitionStatus::AlreadyPrepared,
                        effects: Vec::new(),
                    };
                }
                lang.indent_query_set = true;
            }
            QueryKind::Textobject => {
                if lang.textobject_query_set {
                    return TransitionOutcome {
                        status: TransitionStatus::AlreadyPrepared,
                        effects: Vec::new(),
                    };
                }
                lang.textobject_query_set = true;
            }
        }

        TransitionOutcome {
            status: TransitionStatus::Applied,
            effects: vec![Effect::SetQuery {
                buffer_id,
                kind,
                query: copy_bytes(query),
            }],
        }
    }

    fn handle_query_language_at(&self, cmd: &QueryLanguageAt) -> TransitionOutcome {
        if cmd.buffer_id == BARRIER_BUFFER_ID {
            return TransitionOutcome {
                status: TransitionStatus::BarrierAnswered,
                effects: vec![Effect::EmitEvent(ParserEvent::LanguageAtResponse(
                    LanguageAtResponse {
                        request_id: cmd.request_id,
                        name: Vec::new(),
                    },
                ))],
            };
        }
        self.handle_unbudgeted_request(cmd.buffer_id, cmd.request_id, RequestKind::LanguageAt)
    }

    fn handle_budgeted_request(
        &mut self,
        buffer_id: u32,
        request_id: u32,
        kind: RequestKind,
        work_micros: u64,
    ) -> TransitionOutcome {
        let (active, has_tree, generation, version) = self.active_tree_info(buffer_id);
        if !active || !has_tree {
            return missing_request_outcome(kind, request_id);
        }
        if self.budget.charge(work_micros) {
            return TransitionOutcome {
                status: TransitionStatus::BudgetExceeded,
                effects: vec![Effect::EmitEvent(ParserEvent::BudgetExceeded(
                    BudgetExceeded {
                        subject: BudgetSubject::Request,
                        buffer_id,
                        id: request_id,
                    },
                ))],
            };
        }
        TransitionOutcome {
            status: TransitionStatus::Applied,
            effects: vec![Effect::ExecuteRequest {
                buffer_id,
                generation,
                version,
                kind,
                request_id,
            }],
        }
    }

    fn handle_unbudgeted_request(
        &self,
        buffer_id: u32,
        request_id: u32,
        kind: RequestKind,
    ) -> TransitionOutcome {
        let (active, has_tree, generation, version) = self.active_tree_info(buffer_id);
        if !active || !has_tree {
            return missing_request_outcome(kind, request_id);
        }
        TransitionOutcome {
            status: TransitionStatus::Applied,
            effects: vec![Effect::ExecuteRequest {
                buffer_id,
                generation,
                version,
                kind,
                request_id,
            }],
        }
    }

    fn active_tree_info(&self, buffer_id: u32) -> (bool, bool, u64, u32) {
        match self.buffer(buffer_id) {
            Some(slot) => (
                slot.active,
                slot.has_tree,
                slot.generation,
                slot.current_version,
            ),
            None => (false, false, 0, 0),
        }
    }

    fn allocate_generation(&mut self) -> u64 {
        let gen_id = self.next_generation;
        self.next_generation = self.next_generation.saturating_add(1);
        gen_id
    }

    fn ensure_open_slot(&mut self, buffer_id: u32) -> Option<usize> {
        if let Some(idx) = self.find_slot_index(buffer_id) {
            if idx < self.slots.len() && !self.slots[idx].active {
                let gen_id = self.allocate_generation();
                reset_slot(&mut self.slots[idx], buffer_id, gen_id);
            }
            return Some(idx);
        }
        if self.slots.len() < self.max_buffers {
            let gen_id = self.allocate_generation();
            let idx = self.slots.len();
            self.slots.push(BufferSlot {
                buffer_id,
                active: true,
                generation: gen_id,
                current_version: 0,
                sequence: 0,
                has_parsed: false,
                has_tree: false,
                source_len: 0,
                language: None,
            });
            return Some(idx);
        }
        if let Some(closed_idx) = self.find_closed_slot_index() {
            if closed_idx < self.slots.len() {
                let gen_id = self.allocate_generation();
                reset_slot(&mut self.slots[closed_idx], buffer_id, gen_id);
            }
            return Some(closed_idx);
        }
        None
    }

    fn find_slot_index(&self, buffer_id: u32) -> Option<usize> {
        let mut index = 0;
        while index < self.slots.len() {
            if self.slots[index].buffer_id == buffer_id {
                return Some(index);
            }
            index += 1;
        }
        None
    }

    fn find_closed_slot_index(&self) -> Option<usize> {
        let mut index = 0;
        while index < self.slots.len() {
            if !self.slots[index].active {
                return Some(index);
            }
            index += 1;
        }
        None
    }

    fn find_language_index(&self, name: &[u8]) -> Option<usize> {
        let mut index = 0;
        while index < self.languages.len() {
            if bytes_equal(&self.languages[index].name, name) {
                return Some(index);
            }
            index += 1;
        }
        None
    }
}

fn reset_slot(slot: &mut BufferSlot, buffer_id: u32, generation: u64) {
    slot.buffer_id = buffer_id;
    slot.active = true;
    slot.generation = generation;
    slot.current_version = 0;
    slot.sequence = 0;
    slot.has_parsed = false;
    slot.has_tree = false;
    slot.source_len = 0;
    slot.language = None;
}

/// Validates a sequence of `EditDelta`s against `initial_len`, returning the resulting source length.
///
/// Rejects any delta where `old_end_byte < start_byte` or `old_end_byte > current_len`,
/// or where the resulting byte length would overflow `usize`.
pub fn validate_edit_deltas(initial_len: usize, edits: &[EditDelta]) -> Option<usize> {
    let mut len = initial_len;
    let mut index = 0;
    while index < edits.len() {
        let delta = match edits.get(index) {
            Some(d) => d,
            None => return None,
        };
        if delta.old_end_byte < delta.start_byte {
            return None;
        }
        let start = delta.start_byte as usize;
        let old_end = delta.old_end_byte as usize;
        if old_end > len {
            return None;
        }
        let deleted = old_end - start;
        let after_delete = len - deleted;
        let inserted = delta.text.len();
        if inserted > usize::MAX - after_delete {
            return None;
        }
        len = after_delete + inserted;
        index += 1;
    }
    Some(len)
}

fn stale_edit_outcome(buffer_id: u32) -> TransitionOutcome {
    TransitionOutcome {
        status: TransitionStatus::StaleEdit,
        effects: vec![Effect::EmitEvent(ParserEvent::RequestReparse(
            RequestReparse { buffer_id },
        ))],
    }
}

fn missing_request_outcome(kind: RequestKind, request_id: u32) -> TransitionOutcome {
    let effects = match kind {
        RequestKind::Indent => vec![Effect::IndentUnavailable(request_id)],
        RequestKind::LanguageAt => vec![Effect::EmitEvent(ParserEvent::LanguageAtResponse(
            LanguageAtResponse {
                request_id,
                name: Vec::new(),
            },
        ))],
        RequestKind::Textobject => vec![Effect::EmitEvent(ParserEvent::TextobjectResult(
            TextobjectResult {
                request_id,
                range: None,
            },
        ))],
        RequestKind::MatchItem => vec![Effect::EmitEvent(ParserEvent::MatchItemResult(
            MatchItemResult {
                request_id,
                position: None,
            },
        ))],
        RequestKind::StructuralNav => vec![Effect::EmitEvent(ParserEvent::NodeInfo(NodeInfo {
            request_id,
            info: None,
        }))],
        RequestKind::AncestorChain => vec![Effect::EmitEvent(ParserEvent::AncestorChainResult(
            AncestorChainResult {
                request_id,
                ranges: None,
            },
        ))],
        RequestKind::TextobjectTarget => {
            vec![Effect::EmitEvent(ParserEvent::TextobjectTargetResult(
                TextobjectTargetResult {
                    request_id,
                    position: None,
                },
            ))]
        }
        RequestKind::DocumentSymbols => {
            vec![Effect::EmitEvent(ParserEvent::DocumentSymbolsResult(
                DocumentSymbolsResult {
                    request_id,
                    symbols: Vec::new(),
                },
            ))]
        }
    };
    TransitionOutcome {
        status: TransitionStatus::BufferMissingOrClosed,
        effects,
    }
}

fn copy_bytes(bytes: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        if let Some(&b) = bytes.get(index) {
            out.push(b);
        }
        index += 1;
    }
    out
}

fn bytes_equal(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut index = 0;
    while index < a.len() {
        if a.get(index) != b.get(index) {
            return false;
        }
        index += 1;
    }
    true
}
