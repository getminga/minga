//! Closed enums, wire constants, and typed structs for all parser Port commands and events.

/// Protocol opcode constants for `beam_to_parser` commands.
pub const OP_SET_LANGUAGE: u8 = 0x20;
pub const OP_PARSE_BUFFER: u8 = 0x21;
pub const OP_SET_HIGHLIGHT_QUERY: u8 = 0x22;
pub const OP_LOAD_GRAMMAR: u8 = 0x23;
pub const OP_SET_INJECTION_QUERY: u8 = 0x24;
pub const OP_QUERY_LANGUAGE_AT: u8 = 0x25;
pub const OP_EDIT_BUFFER: u8 = 0x26;
pub const OP_SET_FOLD_QUERY: u8 = 0x28;
pub const OP_SET_INDENT_QUERY: u8 = 0x29;
pub const OP_REQUEST_INDENT: u8 = 0x2A;
pub const OP_SET_TEXTOBJECT_QUERY: u8 = 0x2B;
pub const OP_REQUEST_TEXTOBJECT: u8 = 0x2C;
pub const OP_CLOSE_BUFFER: u8 = 0x2D;
pub const OP_REQUEST_MATCH_ITEM: u8 = 0x2E;
pub const OP_REQUEST_STRUCTURAL_NAV: u8 = 0x2F;
pub const OP_SET_TAGS_QUERY: u8 = 0x40;
pub const OP_REQUEST_TEXTOBJECT_TARGET: u8 = 0x42;
pub const OP_REQUEST_DOCUMENT_SYMBOLS: u8 = 0x43;
pub const OP_SET_BUDGET: u8 = 0x44;
pub const OP_PREPARE_LANGUAGE: u8 = 0x46;
pub const OP_REQUEST_ANCESTOR_CHAIN: u8 = 0x47;

/// Protocol opcode constants for `parser_to_beam` events.
pub const OP_HIGHLIGHT_NAMES: u8 = 0x31;
pub const OP_GRAMMAR_LOADED: u8 = 0x32;
pub const OP_LANGUAGE_AT_RESPONSE: u8 = 0x33;
pub const OP_INJECTION_RANGES: u8 = 0x34;
pub const OP_FOLD_RANGES: u8 = 0x36;
pub const OP_INDENT_RESULT: u8 = 0x37;
pub const OP_TEXTOBJECT_RESULT: u8 = 0x38;
pub const OP_TEXTOBJECT_TARGET_RESULT: u8 = 0x39;
pub const OP_CONCEAL_SPANS: u8 = 0x3A;
pub const OP_REQUEST_REPARSE: u8 = 0x3B;
pub const OP_MATCH_ITEM_RESULT: u8 = 0x3C;
pub const OP_NODE_INFO: u8 = 0x3D;
pub const OP_DOCUMENT_SYMBOLS_RESULT: u8 = 0x3E;
pub const OP_PARSE_COMPLETE: u8 = 0x3F;
pub const OP_HIGHLIGHT_LINE_SPANS: u8 = 0x41;
pub const OP_BUDGET_EXCEEDED: u8 = 0x45;
pub const OP_ANCESTOR_CHAIN_RESULT: u8 = 0x48;
pub const OP_LOG_MESSAGE: u8 = 0x60;

/// Synthetic buffer ID used by the BEAM worker as a synchronous FIFO barrier (`0xFFFF_FFFF`).
pub const BARRIER_BUFFER_ID: u32 = 0xFFFF_FFFF;

/// Wire byte size of one `edit_buffer` delta header before its inserted text.
pub const EDIT_DELTA_MIN_BYTES: usize = 40;

/// Wire byte size of one `highlight_line_spans` record.
pub const LINE_SPAN_RECORD_SIZE: usize = 19;

/// Sentinel `end_col` indicating a highlight span continues past the end of the line.
pub const LINE_SPAN_OPEN_END: u32 = 0xFFFF_FFFF;

/// Line-span record flag: the span started on an earlier line.
pub const LINE_SPAN_CONTINUED_ABOVE: u8 = 0x01;

/// Line-span record flag: the span continues on the next line.
pub const LINE_SPAN_CONTINUES_BELOW: u8 = 0x02;

/// Maximum UTF-8 byte length of a `node_info` type name on the wire.
pub const MAX_NODE_TYPE_NAME_BYTES: usize = 255;

/// Wire text-object kind IDs (shared between `minga-parser` and `Minga.Parser.Protocol`).
pub const TEXTOBJ_FUNCTION: u8 = 0;
pub const TEXTOBJ_CLASS: u8 = 1;
pub const TEXTOBJ_PARAMETER: u8 = 2;
pub const TEXTOBJ_BLOCK: u8 = 3;
pub const TEXTOBJ_COMMENT: u8 = 4;
pub const TEXTOBJ_TEST: u8 = 5;
pub const TEXTOBJ_TYPE_COUNT: u8 = 6;

/// Wire text-object direction IDs.
pub const TEXTOBJ_DIR_NEXT: u8 = 0;
pub const TEXTOBJ_DIR_PREV: u8 = 1;

/// Wire document symbol kind IDs (shared between `minga-parser` and `Minga.Parser.Protocol`).
pub const SYMBOL_FUNCTION: u8 = 0;
pub const SYMBOL_MODULE: u8 = 1;
pub const SYMBOL_METHOD: u8 = 2;
pub const SYMBOL_INTERFACE: u8 = 3;
pub const SYMBOL_TEST: u8 = 4;

/// Wire budget-exceeded subject IDs.
pub const BUDGET_SUBJECT_PARSE: u8 = 0;
pub const BUDGET_SUBJECT_REQUEST: u8 = 1;

/// Wire log level IDs.
pub const LOG_LEVEL_ERR: u8 = 0;
pub const LOG_LEVEL_WARN: u8 = 1;
pub const LOG_LEVEL_INFO: u8 = 2;
pub const LOG_LEVEL_DEBUG: u8 = 3;

/// Bounded capacity constants for protocol collections and state slots.
pub const MAX_EDITS_PER_COMMAND: usize = 65_535;
pub const MAX_HIGHLIGHT_NAMES: usize = 65_535;
pub const MAX_BUFFERS: usize = 4_096;
pub const MAX_LANGUAGES: usize = 256;

/// Text-object kind for `request_textobject_target` (`0x42`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TextobjectKind {
    Function,
    Class,
    Parameter,
    Block,
    Comment,
    Test,
}

impl TextobjectKind {
    /// Decodes a closed wire kind byte.
    pub fn from_wire(raw: u8) -> Option<Self> {
        match raw {
            TEXTOBJ_FUNCTION => Some(Self::Function),
            TEXTOBJ_CLASS => Some(Self::Class),
            TEXTOBJ_PARAMETER => Some(Self::Parameter),
            TEXTOBJ_BLOCK => Some(Self::Block),
            TEXTOBJ_COMMENT => Some(Self::Comment),
            TEXTOBJ_TEST => Some(Self::Test),
            _ => None,
        }
    }

    /// Encodes the kind to its wire byte.
    pub fn to_wire(self) -> u8 {
        match self {
            Self::Function => TEXTOBJ_FUNCTION,
            Self::Class => TEXTOBJ_CLASS,
            Self::Parameter => TEXTOBJ_PARAMETER,
            Self::Block => TEXTOBJ_BLOCK,
            Self::Comment => TEXTOBJ_COMMENT,
            Self::Test => TEXTOBJ_TEST,
        }
    }
}

/// Direction for `request_textobject_target` (`0x42`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TextobjectDirection {
    Next,
    Prev,
}

impl TextobjectDirection {
    /// Decodes a closed wire direction byte.
    pub fn from_wire(raw: u8) -> Option<Self> {
        match raw {
            TEXTOBJ_DIR_NEXT => Some(Self::Next),
            TEXTOBJ_DIR_PREV => Some(Self::Prev),
            _ => None,
        }
    }

    /// Encodes the direction to its wire byte.
    pub fn to_wire(self) -> u8 {
        match self {
            Self::Next => TEXTOBJ_DIR_NEXT,
            Self::Prev => TEXTOBJ_DIR_PREV,
        }
    }
}

/// Structural AST navigation action for `request_structural_nav` (`0x2F`).
///
/// Values `4..=255` are invalid on the wire and rejected as `UnknownEnumValue`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StructuralNavAction {
    Parent,
    FirstChild,
    NextSibling,
    PrevSibling,
}

impl StructuralNavAction {
    /// Decodes a closed structural navigation action byte.
    pub fn from_wire(raw: u8) -> Option<Self> {
        match raw {
            0 => Some(Self::Parent),
            1 => Some(Self::FirstChild),
            2 => Some(Self::NextSibling),
            3 => Some(Self::PrevSibling),
            _ => None,
        }
    }

    /// Encodes the action to its wire byte.
    pub fn to_wire(self) -> u8 {
        match self {
            Self::Parent => 0,
            Self::FirstChild => 1,
            Self::NextSibling => 2,
            Self::PrevSibling => 3,
        }
    }
}

/// Document symbol kind for `document_symbols_result` (`0x3E`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SymbolKind {
    Function,
    Module,
    Method,
    Interface,
    Test,
}

impl SymbolKind {
    /// Decodes a closed wire symbol kind byte.
    pub fn from_wire(raw: u8) -> Option<Self> {
        match raw {
            SYMBOL_FUNCTION => Some(Self::Function),
            SYMBOL_MODULE => Some(Self::Module),
            SYMBOL_METHOD => Some(Self::Method),
            SYMBOL_INTERFACE => Some(Self::Interface),
            SYMBOL_TEST => Some(Self::Test),
            _ => None,
        }
    }

    /// Encodes the symbol kind to its wire byte.
    pub fn to_wire(self) -> u8 {
        match self {
            Self::Function => SYMBOL_FUNCTION,
            Self::Module => SYMBOL_MODULE,
            Self::Method => SYMBOL_METHOD,
            Self::Interface => SYMBOL_INTERFACE,
            Self::Test => SYMBOL_TEST,
        }
    }
}

/// Subject stopped by `budget_exceeded` (`0x45`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BudgetSubject {
    Parse,
    Request,
}

impl BudgetSubject {
    /// Decodes a closed wire budget subject byte.
    pub fn from_wire(raw: u8) -> Option<Self> {
        match raw {
            BUDGET_SUBJECT_PARSE => Some(Self::Parse),
            BUDGET_SUBJECT_REQUEST => Some(Self::Request),
            _ => None,
        }
    }

    /// Encodes the subject to its wire byte.
    pub fn to_wire(self) -> u8 {
        match self {
            Self::Parse => BUDGET_SUBJECT_PARSE,
            Self::Request => BUDGET_SUBJECT_REQUEST,
        }
    }
}

/// Log severity level for `log_message` (`0x60`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LogLevel {
    Err,
    Warn,
    Info,
    Debug,
}

impl LogLevel {
    /// Decodes a closed wire log level byte.
    pub fn from_wire(raw: u8) -> Option<Self> {
        match raw {
            LOG_LEVEL_ERR => Some(Self::Err),
            LOG_LEVEL_WARN => Some(Self::Warn),
            LOG_LEVEL_INFO => Some(Self::Info),
            LOG_LEVEL_DEBUG => Some(Self::Debug),
            _ => None,
        }
    }

    /// Encodes the log level to its wire byte.
    pub fn to_wire(self) -> u8 {
        match self {
            Self::Err => LOG_LEVEL_ERR,
            Self::Warn => LOG_LEVEL_WARN,
            Self::Info => LOG_LEVEL_INFO,
            Self::Debug => LOG_LEVEL_DEBUG,
        }
    }
}

// ── BEAM → Parser commands (20 opcodes) ──

/// `set_language` (`0x20`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SetLanguage {
    pub buffer_id: u32,
    pub name: Vec<u8>,
}

/// `parse_buffer` (`0x21`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ParseBuffer {
    pub buffer_id: u32,
    pub version: u32,
    pub source: Vec<u8>,
}

/// `set_highlight_query` (`0x22`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SetHighlightQuery {
    pub buffer_id: u32,
    pub query: Vec<u8>,
}

/// `load_grammar` (`0x23`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LoadGrammar {
    pub name: Vec<u8>,
    pub path: Vec<u8>,
}

/// `set_injection_query` (`0x24`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SetInjectionQuery {
    pub buffer_id: u32,
    pub query: Vec<u8>,
}

/// `query_language_at` (`0x25`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct QueryLanguageAt {
    pub buffer_id: u32,
    pub request_id: u32,
    pub byte_offset: u32,
}

/// One incremental edit delta inside `edit_buffer` (`0x26`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct EditDelta {
    pub start_byte: u32,
    pub old_end_byte: u32,
    pub new_end_byte: u32,
    pub start_row: u32,
    pub start_col: u32,
    pub old_end_row: u32,
    pub old_end_col: u32,
    pub new_end_row: u32,
    pub new_end_col: u32,
    pub text: Vec<u8>,
}

/// `edit_buffer` (`0x26`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct EditBuffer {
    pub buffer_id: u32,
    pub version: u32,
    pub edits: Vec<EditDelta>,
}

/// `set_fold_query` (`0x28`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SetFoldQuery {
    pub buffer_id: u32,
    pub query: Vec<u8>,
}

/// `set_indent_query` (`0x29`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SetIndentQuery {
    pub buffer_id: u32,
    pub query: Vec<u8>,
}

/// `request_indent` (`0x2A`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RequestIndent {
    pub buffer_id: u32,
    pub request_id: u32,
    pub line: u32,
}

/// `set_textobject_query` (`0x2B`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SetTextobjectQuery {
    pub buffer_id: u32,
    pub query: Vec<u8>,
}

/// `request_textobject` (`0x2C`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RequestTextobject {
    pub buffer_id: u32,
    pub request_id: u32,
    pub row: u32,
    pub col: u32,
    pub capture_name: Vec<u8>,
}

/// `close_buffer` (`0x2D`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CloseBuffer {
    pub buffer_id: u32,
}

/// `request_match_item` (`0x2E`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RequestMatchItem {
    pub buffer_id: u32,
    pub request_id: u32,
    pub row: u32,
    pub col: u32,
}

/// `request_structural_nav` (`0x2F`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RequestStructuralNav {
    pub buffer_id: u32,
    pub request_id: u32,
    pub row: u32,
    pub col: u32,
    pub action: StructuralNavAction,
}

/// `request_ancestor_chain` (`0x47`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RequestAncestorChain {
    pub buffer_id: u32,
    pub request_id: u32,
    pub row: u32,
    pub col: u32,
}

/// `set_tags_query` (`0x40`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SetTagsQuery {
    pub buffer_id: u32,
    pub query: Vec<u8>,
}

/// `request_textobject_target` (`0x42`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RequestTextobjectTarget {
    pub buffer_id: u32,
    pub request_id: u32,
    pub row: u32,
    pub col: u32,
    pub kind: TextobjectKind,
    pub direction: TextobjectDirection,
    pub count: u16,
}

/// `request_document_symbols` (`0x43`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RequestDocumentSymbols {
    pub buffer_id: u32,
    pub request_id: u32,
}

/// `set_budget` (`0x44`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SetBudget {
    pub milliseconds: u32,
}

/// `prepare_language` (`0x46`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PrepareLanguage {
    pub name: Vec<u8>,
}

/// Every command the BEAM sends to `minga-parser`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ParserCommand {
    SetLanguage(SetLanguage),
    ParseBuffer(ParseBuffer),
    SetHighlightQuery(SetHighlightQuery),
    LoadGrammar(LoadGrammar),
    SetInjectionQuery(SetInjectionQuery),
    QueryLanguageAt(QueryLanguageAt),
    EditBuffer(EditBuffer),
    SetFoldQuery(SetFoldQuery),
    SetIndentQuery(SetIndentQuery),
    RequestIndent(RequestIndent),
    SetTextobjectQuery(SetTextobjectQuery),
    RequestTextobject(RequestTextobject),
    CloseBuffer(CloseBuffer),
    RequestMatchItem(RequestMatchItem),
    RequestStructuralNav(RequestStructuralNav),
    SetTagsQuery(SetTagsQuery),
    RequestTextobjectTarget(RequestTextobjectTarget),
    RequestDocumentSymbols(RequestDocumentSymbols),
    SetBudget(SetBudget),
    PrepareLanguage(PrepareLanguage),
    RequestAncestorChain(RequestAncestorChain),
}

impl ParserCommand {
    /// Returns the wire opcode byte for this command.
    pub fn opcode(&self) -> u8 {
        match self {
            Self::SetLanguage(_) => OP_SET_LANGUAGE,
            Self::ParseBuffer(_) => OP_PARSE_BUFFER,
            Self::SetHighlightQuery(_) => OP_SET_HIGHLIGHT_QUERY,
            Self::LoadGrammar(_) => OP_LOAD_GRAMMAR,
            Self::SetInjectionQuery(_) => OP_SET_INJECTION_QUERY,
            Self::QueryLanguageAt(_) => OP_QUERY_LANGUAGE_AT,
            Self::EditBuffer(_) => OP_EDIT_BUFFER,
            Self::SetFoldQuery(_) => OP_SET_FOLD_QUERY,
            Self::SetIndentQuery(_) => OP_SET_INDENT_QUERY,
            Self::RequestIndent(_) => OP_REQUEST_INDENT,
            Self::SetTextobjectQuery(_) => OP_SET_TEXTOBJECT_QUERY,
            Self::RequestTextobject(_) => OP_REQUEST_TEXTOBJECT,
            Self::CloseBuffer(_) => OP_CLOSE_BUFFER,
            Self::RequestMatchItem(_) => OP_REQUEST_MATCH_ITEM,
            Self::RequestStructuralNav(_) => OP_REQUEST_STRUCTURAL_NAV,
            Self::SetTagsQuery(_) => OP_SET_TAGS_QUERY,
            Self::RequestTextobjectTarget(_) => OP_REQUEST_TEXTOBJECT_TARGET,
            Self::RequestDocumentSymbols(_) => OP_REQUEST_DOCUMENT_SYMBOLS,
            Self::SetBudget(_) => OP_SET_BUDGET,
            Self::PrepareLanguage(_) => OP_PREPARE_LANGUAGE,
            Self::RequestAncestorChain(_) => OP_REQUEST_ANCESTOR_CHAIN,
        }
    }
}

// ── Zero-copy borrowed BEAM → Parser commands ──

/// Zero-copy borrowed `set_language` (`0x20`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SetLanguageRef<'a> {
    pub buffer_id: u32,
    pub name: &'a [u8],
}

/// Zero-copy borrowed `parse_buffer` (`0x21`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ParseBufferRef<'a> {
    pub buffer_id: u32,
    pub version: u32,
    pub source: &'a [u8],
}

/// Zero-copy borrowed `set_highlight_query` (`0x22`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SetHighlightQueryRef<'a> {
    pub buffer_id: u32,
    pub query: &'a [u8],
}

/// Zero-copy borrowed `load_grammar` (`0x23`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct LoadGrammarRef<'a> {
    pub name: &'a [u8],
    pub path: &'a [u8],
}

/// Zero-copy borrowed `set_injection_query` (`0x24`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SetInjectionQueryRef<'a> {
    pub buffer_id: u32,
    pub query: &'a [u8],
}

/// Zero-copy borrowed incremental edit delta inside `edit_buffer` (`0x26`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct EditDeltaRef<'a> {
    pub start_byte: u32,
    pub old_end_byte: u32,
    pub new_end_byte: u32,
    pub start_row: u32,
    pub start_col: u32,
    pub old_end_row: u32,
    pub old_end_col: u32,
    pub new_end_row: u32,
    pub new_end_col: u32,
    pub text: &'a [u8],
}

impl EditDeltaRef<'_> {
    /// Copies this borrowed delta into an owned [`EditDelta`].
    pub fn to_owned(&self) -> EditDelta {
        EditDelta {
            start_byte: self.start_byte,
            old_end_byte: self.old_end_byte,
            new_end_byte: self.new_end_byte,
            start_row: self.start_row,
            start_col: self.start_col,
            old_end_row: self.old_end_row,
            old_end_col: self.old_end_col,
            new_end_row: self.new_end_row,
            new_end_col: self.new_end_col,
            text: self.text.to_vec(),
        }
    }
}

/// Validated zero-allocation view over serialized edit deltas in an `edit_buffer` (`0x26`) command.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct EditDeltaSlice<'a> {
    pub(crate) count: u16,
    pub(crate) wire: &'a [u8],
}

impl<'a> EditDeltaSlice<'a> {
    /// Creates a slice wrapper from a pre-validated entry count and wire payload slice.
    #[inline]
    pub(crate) fn from_validated(count: u16, wire: &'a [u8]) -> Self {
        Self { count, wire }
    }
}

/// Borrowing iterator over [`EditDeltaRef`] entries inside an [`EditDeltaSlice`].
#[derive(Clone, Debug)]
pub struct EditDeltaIter<'a> {
    pub(crate) remaining: u16,
    pub(crate) wire: &'a [u8],
}

/// Zero-copy borrowed `edit_buffer` (`0x26`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct EditBufferRef<'a> {
    pub buffer_id: u32,
    pub version: u32,
    pub edits: EditDeltaSlice<'a>,
}

/// Zero-copy borrowed `set_fold_query` (`0x28`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SetFoldQueryRef<'a> {
    pub buffer_id: u32,
    pub query: &'a [u8],
}

/// Zero-copy borrowed `set_indent_query` (`0x29`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SetIndentQueryRef<'a> {
    pub buffer_id: u32,
    pub query: &'a [u8],
}

/// Zero-copy borrowed `set_textobject_query` (`0x2B`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SetTextobjectQueryRef<'a> {
    pub buffer_id: u32,
    pub query: &'a [u8],
}

/// Zero-copy borrowed `request_textobject` (`0x2C`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RequestTextobjectRef<'a> {
    pub buffer_id: u32,
    pub request_id: u32,
    pub row: u32,
    pub col: u32,
    pub capture_name: &'a [u8],
}

/// Zero-copy borrowed `set_tags_query` (`0x40`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SetTagsQueryRef<'a> {
    pub buffer_id: u32,
    pub query: &'a [u8],
}

/// Zero-copy borrowed `prepare_language` (`0x46`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PrepareLanguageRef<'a> {
    pub name: &'a [u8],
}

/// Zero-copy borrowed representation of every command the BEAM sends to `minga-parser`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ParserCommandRef<'a> {
    SetLanguage(SetLanguageRef<'a>),
    ParseBuffer(ParseBufferRef<'a>),
    SetHighlightQuery(SetHighlightQueryRef<'a>),
    LoadGrammar(LoadGrammarRef<'a>),
    SetInjectionQuery(SetInjectionQueryRef<'a>),
    QueryLanguageAt(QueryLanguageAt),
    EditBuffer(EditBufferRef<'a>),
    SetFoldQuery(SetFoldQueryRef<'a>),
    SetIndentQuery(SetIndentQueryRef<'a>),
    RequestIndent(RequestIndent),
    SetTextobjectQuery(SetTextobjectQueryRef<'a>),
    RequestTextobject(RequestTextobjectRef<'a>),
    CloseBuffer(CloseBuffer),
    RequestMatchItem(RequestMatchItem),
    RequestStructuralNav(RequestStructuralNav),
    SetTagsQuery(SetTagsQueryRef<'a>),
    RequestTextobjectTarget(RequestTextobjectTarget),
    RequestDocumentSymbols(RequestDocumentSymbols),
    SetBudget(SetBudget),
    PrepareLanguage(PrepareLanguageRef<'a>),
    RequestAncestorChain(RequestAncestorChain),
}

impl ParserCommandRef<'_> {
    /// Returns the wire opcode byte for this borrowed command.
    #[inline]
    pub fn opcode(&self) -> u8 {
        match self {
            Self::SetLanguage(_) => OP_SET_LANGUAGE,
            Self::ParseBuffer(_) => OP_PARSE_BUFFER,
            Self::SetHighlightQuery(_) => OP_SET_HIGHLIGHT_QUERY,
            Self::LoadGrammar(_) => OP_LOAD_GRAMMAR,
            Self::SetInjectionQuery(_) => OP_SET_INJECTION_QUERY,
            Self::QueryLanguageAt(_) => OP_QUERY_LANGUAGE_AT,
            Self::EditBuffer(_) => OP_EDIT_BUFFER,
            Self::SetFoldQuery(_) => OP_SET_FOLD_QUERY,
            Self::SetIndentQuery(_) => OP_SET_INDENT_QUERY,
            Self::RequestIndent(_) => OP_REQUEST_INDENT,
            Self::SetTextobjectQuery(_) => OP_SET_TEXTOBJECT_QUERY,
            Self::RequestTextobject(_) => OP_REQUEST_TEXTOBJECT,
            Self::CloseBuffer(_) => OP_CLOSE_BUFFER,
            Self::RequestMatchItem(_) => OP_REQUEST_MATCH_ITEM,
            Self::RequestStructuralNav(_) => OP_REQUEST_STRUCTURAL_NAV,
            Self::SetTagsQuery(_) => OP_SET_TAGS_QUERY,
            Self::RequestTextobjectTarget(_) => OP_REQUEST_TEXTOBJECT_TARGET,
            Self::RequestDocumentSymbols(_) => OP_REQUEST_DOCUMENT_SYMBOLS,
            Self::SetBudget(_) => OP_SET_BUDGET,
            Self::PrepareLanguage(_) => OP_PREPARE_LANGUAGE,
            Self::RequestAncestorChain(_) => OP_REQUEST_ANCESTOR_CHAIN,
        }
    }

    /// Converts this borrowed command into an owned [`ParserCommand`].
    pub fn to_owned(&self) -> ParserCommand {
        match self {
            Self::SetLanguage(c) => ParserCommand::SetLanguage(SetLanguage {
                buffer_id: c.buffer_id,
                name: c.name.to_vec(),
            }),
            Self::ParseBuffer(c) => ParserCommand::ParseBuffer(ParseBuffer {
                buffer_id: c.buffer_id,
                version: c.version,
                source: c.source.to_vec(),
            }),
            Self::SetHighlightQuery(c) => ParserCommand::SetHighlightQuery(SetHighlightQuery {
                buffer_id: c.buffer_id,
                query: c.query.to_vec(),
            }),
            Self::LoadGrammar(c) => ParserCommand::LoadGrammar(LoadGrammar {
                name: c.name.to_vec(),
                path: c.path.to_vec(),
            }),
            Self::SetInjectionQuery(c) => ParserCommand::SetInjectionQuery(SetInjectionQuery {
                buffer_id: c.buffer_id,
                query: c.query.to_vec(),
            }),
            Self::QueryLanguageAt(c) => ParserCommand::QueryLanguageAt(*c),
            Self::EditBuffer(c) => ParserCommand::EditBuffer(EditBuffer {
                buffer_id: c.buffer_id,
                version: c.version,
                edits: c.edits.to_owned_vec(),
            }),
            Self::SetFoldQuery(c) => ParserCommand::SetFoldQuery(SetFoldQuery {
                buffer_id: c.buffer_id,
                query: c.query.to_vec(),
            }),
            Self::SetIndentQuery(c) => ParserCommand::SetIndentQuery(SetIndentQuery {
                buffer_id: c.buffer_id,
                query: c.query.to_vec(),
            }),
            Self::RequestIndent(c) => ParserCommand::RequestIndent(*c),
            Self::SetTextobjectQuery(c) => ParserCommand::SetTextobjectQuery(SetTextobjectQuery {
                buffer_id: c.buffer_id,
                query: c.query.to_vec(),
            }),
            Self::RequestTextobject(c) => ParserCommand::RequestTextobject(RequestTextobject {
                buffer_id: c.buffer_id,
                request_id: c.request_id,
                row: c.row,
                col: c.col,
                capture_name: c.capture_name.to_vec(),
            }),
            Self::CloseBuffer(c) => ParserCommand::CloseBuffer(*c),
            Self::RequestMatchItem(c) => ParserCommand::RequestMatchItem(*c),
            Self::RequestStructuralNav(c) => ParserCommand::RequestStructuralNav(*c),
            Self::SetTagsQuery(c) => ParserCommand::SetTagsQuery(SetTagsQuery {
                buffer_id: c.buffer_id,
                query: c.query.to_vec(),
            }),
            Self::RequestTextobjectTarget(c) => ParserCommand::RequestTextobjectTarget(*c),
            Self::RequestDocumentSymbols(c) => ParserCommand::RequestDocumentSymbols(*c),
            Self::SetBudget(c) => ParserCommand::SetBudget(*c),
            Self::PrepareLanguage(c) => ParserCommand::PrepareLanguage(PrepareLanguage {
                name: c.name.to_vec(),
            }),
            Self::RequestAncestorChain(c) => ParserCommand::RequestAncestorChain(*c),
        }
    }
}

// ── Parser → BEAM events (18 opcodes) ──

/// `highlight_names` (`0x31`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HighlightNames {
    pub buffer_id: u32,
    pub names: Vec<Vec<u8>>,
}

/// `grammar_loaded` (`0x32`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GrammarLoaded {
    pub success: bool,
    pub name: Vec<u8>,
}

/// `language_at_response` (`0x33`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LanguageAtResponse {
    pub request_id: u32,
    pub name: Vec<u8>,
}

/// One language injection range inside `injection_ranges` (`0x34`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct InjectionRange {
    pub start_byte: u32,
    pub end_byte: u32,
    pub language: Vec<u8>,
}

/// `injection_ranges` (`0x34`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct InjectionRanges {
    pub buffer_id: u32,
    pub ranges: Vec<InjectionRange>,
}

/// One foldable line interval inside `fold_ranges` (`0x36`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct FoldRange {
    pub start_line: u32,
    pub end_line: u32,
}

/// `fold_ranges` (`0x36`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FoldRanges {
    pub buffer_id: u32,
    pub version: u32,
    pub ranges: Vec<FoldRange>,
}

/// `indent_result` (`0x37`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct IndentResult {
    pub request_id: u32,
    pub line: u32,
    pub indent_level: i32,
}

/// A half-open range of zero-based rows and byte columns.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TextRange {
    pub start_row: u32,
    pub start_col: u32,
    pub end_row: u32,
    pub end_col: u32,
}

/// `textobject_result` (`0x38`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TextobjectResult {
    pub request_id: u32,
    pub range: Option<TextRange>,
}

/// A 2D `(row, col)` position for `textobject_target_result` and `match_item_result`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Position {
    pub row: u32,
    pub col: u32,
}

/// `textobject_target_result` (`0x39`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TextobjectTargetResult {
    pub request_id: u32,
    pub position: Option<Position>,
}

/// One conceal span inside `conceal_spans` (`0x3A`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ConcealSpan {
    pub start_byte: u32,
    pub end_byte: u32,
    pub replacement: Vec<u8>,
}

/// `conceal_spans` (`0x3A`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ConcealSpans {
    pub buffer_id: u32,
    pub version: u32,
    pub spans: Vec<ConcealSpan>,
}

/// `request_reparse` (`0x3B`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RequestReparse {
    pub buffer_id: u32,
}

/// `match_item_result` (`0x3C`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MatchItemResult {
    pub request_id: u32,
    pub position: Option<Position>,
}

/// Found payload for `node_info` (`0x3D`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NodeInfoPayload {
    pub start_row: u32,
    pub start_col: u32,
    pub end_row: u32,
    pub end_col: u32,
    pub type_name: Vec<u8>,
}

/// `node_info` (`0x3D`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NodeInfo {
    pub request_id: u32,
    pub info: Option<NodeInfoPayload>,
}

/// One document symbol inside `document_symbols_result` (`0x3E`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DocumentSymbol {
    pub kind: SymbolKind,
    pub name: Vec<u8>,
    pub start_row: u32,
    pub start_col: u32,
    pub end_row: u32,
    pub end_col: u32,
}

/// `document_symbols_result` (`0x3E`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DocumentSymbolsResult {
    pub request_id: u32,
    pub symbols: Vec<DocumentSymbol>,
}

/// `parse_complete` (`0x3F`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ParseComplete {
    pub buffer_id: u32,
    pub version: u32,
}

/// One 19-byte highlight line span record inside `highlight_line_spans` (`0x41`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct LineSpanRecord {
    pub start_col: u32,
    pub end_col: u32,
    pub width: u32,
    pub capture_id: u16,
    pub pattern_index: u16,
    pub layer: u16,
    pub flags: u8,
}

/// `highlight_line_spans` (`0x41`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HighlightLineSpans {
    pub buffer_id: u32,
    pub version: u32,
    pub lines: Vec<Vec<LineSpanRecord>>,
}

/// `budget_exceeded` (`0x45`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BudgetExceeded {
    pub subject: BudgetSubject,
    pub buffer_id: u32,
    pub id: u32,
}

/// `ancestor_chain_result` (`0x48`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AncestorChainResult {
    pub request_id: u32,
    /// Tightest range first; `None` means no complete chain was available.
    pub ranges: Option<Vec<TextRange>>,
}

/// `log_message` (`0x60`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LogMessage {
    pub level: LogLevel,
    pub msg: Vec<u8>,
}

/// Every event `minga-parser` sends to the BEAM.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ParserEvent {
    LogMessage(LogMessage),
    HighlightLineSpans(HighlightLineSpans),
    HighlightNames(HighlightNames),
    GrammarLoaded(GrammarLoaded),
    LanguageAtResponse(LanguageAtResponse),
    InjectionRanges(InjectionRanges),
    FoldRanges(FoldRanges),
    IndentResult(IndentResult),
    TextobjectResult(TextobjectResult),
    TextobjectTargetResult(TextobjectTargetResult),
    ConcealSpans(ConcealSpans),
    RequestReparse(RequestReparse),
    MatchItemResult(MatchItemResult),
    NodeInfo(NodeInfo),
    DocumentSymbolsResult(DocumentSymbolsResult),
    ParseComplete(ParseComplete),
    BudgetExceeded(BudgetExceeded),
    AncestorChainResult(AncestorChainResult),
}

impl ParserEvent {
    /// Returns the wire opcode byte for this event.
    pub fn opcode(&self) -> u8 {
        match self {
            Self::LogMessage(_) => OP_LOG_MESSAGE,
            Self::HighlightLineSpans(_) => OP_HIGHLIGHT_LINE_SPANS,
            Self::HighlightNames(_) => OP_HIGHLIGHT_NAMES,
            Self::GrammarLoaded(_) => OP_GRAMMAR_LOADED,
            Self::LanguageAtResponse(_) => OP_LANGUAGE_AT_RESPONSE,
            Self::InjectionRanges(_) => OP_INJECTION_RANGES,
            Self::FoldRanges(_) => OP_FOLD_RANGES,
            Self::IndentResult(_) => OP_INDENT_RESULT,
            Self::TextobjectResult(_) => OP_TEXTOBJECT_RESULT,
            Self::TextobjectTargetResult(_) => OP_TEXTOBJECT_TARGET_RESULT,
            Self::ConcealSpans(_) => OP_CONCEAL_SPANS,
            Self::RequestReparse(_) => OP_REQUEST_REPARSE,
            Self::MatchItemResult(_) => OP_MATCH_ITEM_RESULT,
            Self::NodeInfo(_) => OP_NODE_INFO,
            Self::DocumentSymbolsResult(_) => OP_DOCUMENT_SYMBOLS_RESULT,
            Self::ParseComplete(_) => OP_PARSE_COMPLETE,
            Self::BudgetExceeded(_) => OP_BUDGET_EXCEEDED,
            Self::AncestorChainResult(_) => OP_ANCESTOR_CHAIN_RESULT,
        }
    }
}
