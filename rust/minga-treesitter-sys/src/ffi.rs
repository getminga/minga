//! Raw C FFI declarations matching `zig/vendor/tree-sitter/include/tree_sitter/api.h`.

use std::ffi::{c_char, c_int, c_void};

pub const TREE_SITTER_LANGUAGE_VERSION: u32 = 15;
pub const TREE_SITTER_MIN_COMPATIBLE_LANGUAGE_VERSION: u32 = 13;

pub type TSStateId = u16;
pub type TSSymbol = u16;
pub type TSFieldId = u16;

#[repr(C)]
pub struct TSLanguage {
    _private: [u8; 0],
}

#[repr(C)]
pub struct TSParser {
    _private: [u8; 0],
}

#[repr(C)]
pub struct TSTree {
    _private: [u8; 0],
}

#[repr(C)]
pub struct TSQuery {
    _private: [u8; 0],
}

#[repr(C)]
pub struct TSQueryCursor {
    _private: [u8; 0],
}

#[repr(C)]
pub struct TSLookaheadIterator {
    _private: [u8; 0],
}

pub type TSDecodeFunction =
    Option<unsafe extern "C" fn(string: *const u8, length: u32, code_point: *mut i32) -> u32>;

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TSInputEncoding {
    UTF8 = 0,
    UTF16LE = 1,
    UTF16BE = 2,
    Custom = 3,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TSSymbolType {
    Regular = 0,
    Anonymous = 1,
    Supertype = 2,
    Auxiliary = 3,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TSPoint {
    pub row: u32,
    pub column: u32,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TSRange {
    pub start_point: TSPoint,
    pub end_point: TSPoint,
    pub start_byte: u32,
    pub end_byte: u32,
}

#[repr(C)]
pub struct TSInput {
    pub payload: *mut c_void,
    pub read: Option<
        unsafe extern "C" fn(
            payload: *mut c_void,
            byte_index: u32,
            position: TSPoint,
            bytes_read: *mut u32,
        ) -> *const c_char,
    >,
    pub encoding: TSInputEncoding,
    pub decode: TSDecodeFunction,
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct TSParseState {
    pub payload: *mut c_void,
    pub current_byte_offset: u32,
    pub has_error: bool,
}

#[repr(C)]
pub struct TSParseOptions {
    pub payload: *mut c_void,
    pub progress_callback: Option<unsafe extern "C" fn(state: *mut TSParseState) -> bool>,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TSLogType {
    Parse = 0,
    Lex = 1,
}

#[repr(C)]
pub struct TSLogger {
    pub payload: *mut c_void,
    pub log: Option<
        unsafe extern "C" fn(payload: *mut c_void, log_type: TSLogType, buffer: *const c_char),
    >,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TSInputEdit {
    pub start_byte: u32,
    pub old_end_byte: u32,
    pub new_end_byte: u32,
    pub start_point: TSPoint,
    pub old_end_point: TSPoint,
    pub new_end_point: TSPoint,
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct TSNode {
    pub context: [u32; 4],
    pub id: *const c_void,
    pub tree: *const TSTree,
}

#[repr(C)]
pub struct TSTreeCursor {
    pub tree: *const c_void,
    pub id: *const c_void,
    pub context: [u32; 3],
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct TSQueryCapture {
    pub node: TSNode,
    pub index: u32,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TSQuantifier {
    Zero = 0,
    ZeroOrOne = 1,
    ZeroOrMore = 2,
    One = 3,
    OneOrMore = 4,
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct TSQueryMatch {
    pub id: u32,
    pub pattern_index: u16,
    pub capture_count: u16,
    pub captures: *const TSQueryCapture,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TSQueryPredicateStepType {
    Done = 0,
    Capture = 1,
    String = 2,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TSQueryPredicateStep {
    pub step_type: TSQueryPredicateStepType,
    pub value_id: u32,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TSQueryError {
    None = 0,
    Syntax = 1,
    NodeType = 2,
    Field = 3,
    Capture = 4,
    Structure = 5,
    Language = 6,
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct TSQueryCursorState {
    pub payload: *mut c_void,
    pub current_byte_offset: u32,
}

#[repr(C)]
pub struct TSQueryCursorOptions {
    pub payload: *mut c_void,
    pub progress_callback: Option<unsafe extern "C" fn(state: *mut TSQueryCursorState) -> bool>,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TSLanguageMetadata {
    pub major_version: u8,
    pub minor_version: u8,
    pub patch_version: u8,
}

#[allow(unsafe_code)]
unsafe extern "C" {
    // Parser
    pub fn ts_parser_new() -> *mut TSParser;
    pub fn ts_parser_delete(self_: *mut TSParser);
    pub fn ts_parser_language(self_: *const TSParser) -> *const TSLanguage;
    pub fn ts_parser_set_language(self_: *mut TSParser, language: *const TSLanguage) -> bool;
    pub fn ts_parser_set_included_ranges(
        self_: *mut TSParser,
        ranges: *const TSRange,
        count: u32,
    ) -> bool;
    pub fn ts_parser_included_ranges(self_: *const TSParser, count: *mut u32) -> *const TSRange;
    pub fn ts_parser_parse(
        self_: *mut TSParser,
        old_tree: *const TSTree,
        input: TSInput,
    ) -> *mut TSTree;
    pub fn ts_parser_parse_with_options(
        self_: *mut TSParser,
        old_tree: *const TSTree,
        input: TSInput,
        parse_options: TSParseOptions,
    ) -> *mut TSTree;
    pub fn ts_parser_parse_string(
        self_: *mut TSParser,
        old_tree: *const TSTree,
        string: *const c_char,
        length: u32,
    ) -> *mut TSTree;
    pub fn ts_parser_parse_string_encoding(
        self_: *mut TSParser,
        old_tree: *const TSTree,
        string: *const c_char,
        length: u32,
        encoding: TSInputEncoding,
    ) -> *mut TSTree;
    pub fn ts_parser_reset(self_: *mut TSParser);
    pub fn ts_parser_set_logger(self_: *mut TSParser, logger: TSLogger);
    pub fn ts_parser_logger(self_: *const TSParser) -> TSLogger;
    pub fn ts_parser_print_dot_graphs(self_: *mut TSParser, fd: c_int);

    // Tree
    pub fn ts_tree_copy(self_: *const TSTree) -> *mut TSTree;
    pub fn ts_tree_delete(self_: *mut TSTree);
    pub fn ts_tree_root_node(self_: *const TSTree) -> TSNode;
    pub fn ts_tree_root_node_with_offset(
        self_: *const TSTree,
        offset_bytes: u32,
        offset_extent: TSPoint,
    ) -> TSNode;
    pub fn ts_tree_language(self_: *const TSTree) -> *const TSLanguage;
    pub fn ts_tree_included_ranges(self_: *const TSTree, length: *mut u32) -> *mut TSRange;
    pub fn ts_tree_edit(self_: *mut TSTree, edit: *const TSInputEdit);
    pub fn ts_tree_get_changed_ranges(
        old_tree: *const TSTree,
        new_tree: *const TSTree,
        length: *mut u32,
    ) -> *mut TSRange;
    pub fn ts_tree_print_dot_graph(self_: *const TSTree, file_descriptor: c_int);

    // Node
    pub fn ts_node_type(self_: TSNode) -> *const c_char;
    pub fn ts_node_symbol(self_: TSNode) -> TSSymbol;
    pub fn ts_node_language(self_: TSNode) -> *const TSLanguage;
    pub fn ts_node_grammar_type(self_: TSNode) -> *const c_char;
    pub fn ts_node_grammar_symbol(self_: TSNode) -> TSSymbol;
    pub fn ts_node_start_byte(self_: TSNode) -> u32;
    pub fn ts_node_start_point(self_: TSNode) -> TSPoint;
    pub fn ts_node_end_byte(self_: TSNode) -> u32;
    pub fn ts_node_end_point(self_: TSNode) -> TSPoint;
    pub fn ts_node_string(self_: TSNode) -> *mut c_char;
    pub fn ts_node_is_null(self_: TSNode) -> bool;
    pub fn ts_node_is_named(self_: TSNode) -> bool;
    pub fn ts_node_is_missing(self_: TSNode) -> bool;
    pub fn ts_node_is_extra(self_: TSNode) -> bool;
    pub fn ts_node_has_changes(self_: TSNode) -> bool;
    pub fn ts_node_has_error(self_: TSNode) -> bool;
    pub fn ts_node_is_error(self_: TSNode) -> bool;
    pub fn ts_node_parse_state(self_: TSNode) -> TSStateId;
    pub fn ts_node_next_parse_state(self_: TSNode) -> TSStateId;
    pub fn ts_node_parent(self_: TSNode) -> TSNode;
    pub fn ts_node_child_with_descendant(self_: TSNode, descendant: TSNode) -> TSNode;
    pub fn ts_node_child(self_: TSNode, child_index: u32) -> TSNode;
    pub fn ts_node_field_name_for_child(self_: TSNode, child_index: u32) -> *const c_char;
    pub fn ts_node_field_name_for_named_child(
        self_: TSNode,
        named_child_index: u32,
    ) -> *const c_char;
    pub fn ts_node_child_count(self_: TSNode) -> u32;
    pub fn ts_node_named_child(self_: TSNode, child_index: u32) -> TSNode;
    pub fn ts_node_named_child_count(self_: TSNode) -> u32;
    pub fn ts_node_child_by_field_name(
        self_: TSNode,
        name: *const c_char,
        name_length: u32,
    ) -> TSNode;
    pub fn ts_node_child_by_field_id(self_: TSNode, field_id: TSFieldId) -> TSNode;
    pub fn ts_node_next_sibling(self_: TSNode) -> TSNode;
    pub fn ts_node_prev_sibling(self_: TSNode) -> TSNode;
    pub fn ts_node_next_named_sibling(self_: TSNode) -> TSNode;
    pub fn ts_node_prev_named_sibling(self_: TSNode) -> TSNode;
    pub fn ts_node_first_child_for_byte(self_: TSNode, byte: u32) -> TSNode;
    pub fn ts_node_first_named_child_for_byte(self_: TSNode, byte: u32) -> TSNode;
    pub fn ts_node_descendant_count(self_: TSNode) -> u32;
    pub fn ts_node_descendant_for_byte_range(self_: TSNode, start: u32, end: u32) -> TSNode;
    pub fn ts_node_descendant_for_point_range(
        self_: TSNode,
        start: TSPoint,
        end: TSPoint,
    ) -> TSNode;
    pub fn ts_node_named_descendant_for_byte_range(self_: TSNode, start: u32, end: u32) -> TSNode;
    pub fn ts_node_named_descendant_for_point_range(
        self_: TSNode,
        start: TSPoint,
        end: TSPoint,
    ) -> TSNode;
    pub fn ts_node_edit(self_: *mut TSNode, edit: *const TSInputEdit);
    pub fn ts_node_eq(self_: TSNode, other: TSNode) -> bool;
    pub fn ts_point_edit(point: *mut TSPoint, point_byte: *mut u32, edit: *const TSInputEdit);
    pub fn ts_range_edit(range: *mut TSRange, edit: *const TSInputEdit);

    // TreeCursor
    pub fn ts_tree_cursor_new(node: TSNode) -> TSTreeCursor;
    pub fn ts_tree_cursor_delete(self_: *mut TSTreeCursor);
    pub fn ts_tree_cursor_reset(self_: *mut TSTreeCursor, node: TSNode);
    pub fn ts_tree_cursor_reset_to(dst: *mut TSTreeCursor, src: *const TSTreeCursor);
    pub fn ts_tree_cursor_current_node(self_: *const TSTreeCursor) -> TSNode;
    pub fn ts_tree_cursor_current_field_name(self_: *const TSTreeCursor) -> *const c_char;
    pub fn ts_tree_cursor_current_field_id(self_: *const TSTreeCursor) -> TSFieldId;
    pub fn ts_tree_cursor_goto_parent(self_: *mut TSTreeCursor) -> bool;
    pub fn ts_tree_cursor_goto_next_sibling(self_: *mut TSTreeCursor) -> bool;
    pub fn ts_tree_cursor_goto_previous_sibling(self_: *mut TSTreeCursor) -> bool;
    pub fn ts_tree_cursor_goto_first_child(self_: *mut TSTreeCursor) -> bool;
    pub fn ts_tree_cursor_goto_last_child(self_: *mut TSTreeCursor) -> bool;
    pub fn ts_tree_cursor_goto_descendant(self_: *mut TSTreeCursor, goal_descendant_index: u32);
    pub fn ts_tree_cursor_current_descendant_index(self_: *const TSTreeCursor) -> u32;
    pub fn ts_tree_cursor_current_depth(self_: *const TSTreeCursor) -> u32;
    pub fn ts_tree_cursor_goto_first_child_for_byte(
        self_: *mut TSTreeCursor,
        goal_byte: u32,
    ) -> i64;
    pub fn ts_tree_cursor_goto_first_child_for_point(
        self_: *mut TSTreeCursor,
        goal_point: TSPoint,
    ) -> i64;
    pub fn ts_tree_cursor_copy(cursor: *const TSTreeCursor) -> TSTreeCursor;

    // Query
    pub fn ts_query_new(
        language: *const TSLanguage,
        source: *const c_char,
        source_len: u32,
        error_offset: *mut u32,
        error_type: *mut TSQueryError,
    ) -> *mut TSQuery;
    pub fn ts_query_delete(self_: *mut TSQuery);
    pub fn ts_query_copy(self_: *const TSQuery) -> *mut TSQuery;
    pub fn ts_query_pattern_count(self_: *const TSQuery) -> u32;
    pub fn ts_query_capture_count(self_: *const TSQuery) -> u32;
    pub fn ts_query_string_count(self_: *const TSQuery) -> u32;
    pub fn ts_query_start_byte_for_pattern(self_: *const TSQuery, pattern_index: u32) -> u32;
    pub fn ts_query_end_byte_for_pattern(self_: *const TSQuery, pattern_index: u32) -> u32;
    pub fn ts_query_predicates_for_pattern(
        self_: *const TSQuery,
        pattern_index: u32,
        step_count: *mut u32,
    ) -> *const TSQueryPredicateStep;
    pub fn ts_query_is_pattern_rooted(self_: *const TSQuery, pattern_index: u32) -> bool;
    pub fn ts_query_is_pattern_non_local(self_: *const TSQuery, pattern_index: u32) -> bool;
    pub fn ts_query_is_pattern_guaranteed_at_step(self_: *const TSQuery, byte_offset: u32) -> bool;
    pub fn ts_query_capture_name_for_id(
        self_: *const TSQuery,
        index: u32,
        length: *mut u32,
    ) -> *const c_char;
    pub fn ts_query_capture_quantifier_for_id(
        self_: *const TSQuery,
        pattern_index: u32,
        capture_index: u32,
    ) -> TSQuantifier;
    pub fn ts_query_string_value_for_id(
        self_: *const TSQuery,
        index: u32,
        length: *mut u32,
    ) -> *const c_char;
    pub fn ts_query_disable_capture(self_: *mut TSQuery, name: *const c_char, length: u32);
    pub fn ts_query_disable_pattern(self_: *mut TSQuery, pattern_index: u32);

    // QueryCursor
    pub fn ts_query_cursor_new() -> *mut TSQueryCursor;
    pub fn ts_query_cursor_delete(self_: *mut TSQueryCursor);
    pub fn ts_query_cursor_exec(self_: *mut TSQueryCursor, query: *const TSQuery, node: TSNode);
    pub fn ts_query_cursor_exec_with_options(
        self_: *mut TSQueryCursor,
        query: *const TSQuery,
        node: TSNode,
        query_options: *const TSQueryCursorOptions,
    );
    pub fn ts_query_cursor_did_exceed_match_limit(self_: *const TSQueryCursor) -> bool;
    pub fn ts_query_cursor_match_limit(self_: *const TSQueryCursor) -> u32;
    pub fn ts_query_cursor_set_match_limit(self_: *mut TSQueryCursor, limit: u32);
    pub fn ts_query_cursor_set_byte_range(
        self_: *mut TSQueryCursor,
        start_byte: u32,
        end_byte: u32,
    ) -> bool;
    pub fn ts_query_cursor_set_point_range(
        self_: *mut TSQueryCursor,
        start_point: TSPoint,
        end_point: TSPoint,
    ) -> bool;
    pub fn ts_query_cursor_set_containing_byte_range(
        self_: *mut TSQueryCursor,
        start_byte: u32,
        end_byte: u32,
    ) -> bool;
    pub fn ts_query_cursor_set_containing_point_range(
        self_: *mut TSQueryCursor,
        start_point: TSPoint,
        end_point: TSPoint,
    ) -> bool;
    pub fn ts_query_cursor_next_match(self_: *mut TSQueryCursor, match_: *mut TSQueryMatch)
    -> bool;
    pub fn ts_query_cursor_remove_match(self_: *mut TSQueryCursor, match_id: u32);
    pub fn ts_query_cursor_next_capture(
        self_: *mut TSQueryCursor,
        match_: *mut TSQueryMatch,
        capture_index: *mut u32,
    ) -> bool;
    pub fn ts_query_cursor_set_max_start_depth(self_: *mut TSQueryCursor, max_start_depth: u32);

    // Language
    pub fn ts_language_copy(self_: *const TSLanguage) -> *const TSLanguage;
    pub fn ts_language_delete(self_: *const TSLanguage);
    pub fn ts_language_is_parseable(self_: *const TSLanguage) -> bool;
    pub fn ts_language_symbol_count(self_: *const TSLanguage) -> u32;
    pub fn ts_language_state_count(self_: *const TSLanguage) -> u32;
    pub fn ts_language_symbol_for_name(
        self_: *const TSLanguage,
        string: *const c_char,
        length: u32,
        is_named: bool,
    ) -> TSSymbol;
    pub fn ts_language_field_count(self_: *const TSLanguage) -> u32;
    pub fn ts_language_field_name_for_id(self_: *const TSLanguage, id: TSFieldId) -> *const c_char;
    pub fn ts_language_field_id_for_name(
        self_: *const TSLanguage,
        name: *const c_char,
        name_length: u32,
    ) -> TSFieldId;
    pub fn ts_language_supertypes(self_: *const TSLanguage, length: *mut u32) -> *const TSSymbol;
    pub fn ts_language_subtypes(
        self_: *const TSLanguage,
        supertype: TSSymbol,
        length: *mut u32,
    ) -> *const TSSymbol;
    pub fn ts_language_symbol_name(self_: *const TSLanguage, symbol: TSSymbol) -> *const c_char;
    pub fn ts_language_symbol_type(self_: *const TSLanguage, symbol: TSSymbol) -> TSSymbolType;
    pub fn ts_language_abi_version(self_: *const TSLanguage) -> u32;
    pub fn ts_language_metadata(self_: *const TSLanguage) -> *const TSLanguageMetadata;
    pub fn ts_language_next_state(
        self_: *const TSLanguage,
        state: TSStateId,
        symbol: TSSymbol,
    ) -> TSStateId;
    pub fn ts_language_name(self_: *const TSLanguage) -> *const c_char;

    // LookaheadIterator
    pub fn ts_lookahead_iterator_new(
        self_: *const TSLanguage,
        state: TSStateId,
    ) -> *mut TSLookaheadIterator;
    pub fn ts_lookahead_iterator_delete(self_: *mut TSLookaheadIterator);
    pub fn ts_lookahead_iterator_reset_state(
        self_: *mut TSLookaheadIterator,
        state: TSStateId,
    ) -> bool;
    pub fn ts_lookahead_iterator_reset(
        self_: *mut TSLookaheadIterator,
        language: *const TSLanguage,
        state: TSStateId,
    ) -> bool;
    pub fn ts_lookahead_iterator_language(self_: *const TSLookaheadIterator) -> *const TSLanguage;
    pub fn ts_lookahead_iterator_next(self_: *mut TSLookaheadIterator) -> bool;
    pub fn ts_lookahead_iterator_current_symbol(self_: *const TSLookaheadIterator) -> TSSymbol;
    pub fn ts_lookahead_iterator_current_symbol_name(
        self_: *const TSLookaheadIterator,
    ) -> *const c_char;
}
