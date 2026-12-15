//! Pure, Aeneas-friendly parser Port protocol framing, decoders, encoders, and lifecycle state machine.

#![forbid(unsafe_code)]
#![allow(clippy::question_mark)]

pub mod codec;
pub mod decode;
pub mod encode;
pub mod framing;
pub mod state;
pub mod types;

pub use codec::{Cursor, DecodeError, EncodeError, EncodeErrorKind, ErrorKind, TooLarge};
pub use decode::{
    decode_command, decode_command_at, decode_command_ref, decode_command_ref_at, decode_packet,
    decode_packet_ref,
};
pub use encode::{
    encode_budget_exceeded_fixed, encode_event, encode_event_into, encode_indent_result_fixed,
    encode_indent_unavailable_fixed, encode_match_item_result_fixed, encode_parse_complete_fixed,
    encode_request_reparse_fixed, encode_textobject_result_fixed,
    encode_textobject_target_result_fixed, encoded_event_len,
};
pub use framing::{
    CommandSpan, MAX_PACKET_BYTES, PacketSpan, encode_packet, encode_packet_into, next_command,
    next_packet, split_commands, split_packets,
};
pub use state::{
    BudgetState, BufferSlot, Effect, FenceVerdict, LanguageSlot, ParserState, QueryKind,
    RequestFence, RequestKind, TransitionOutcome, TransitionStatus, validate_edit_deltas,
};
pub use types::{
    AncestorChainResult, BARRIER_BUFFER_ID, BUDGET_SUBJECT_PARSE, BUDGET_SUBJECT_REQUEST,
    BudgetExceeded, BudgetSubject, CloseBuffer, ConcealSpan, ConcealSpans, DocumentSymbol,
    DocumentSymbolsResult, EDIT_DELTA_MIN_BYTES, EditBuffer, EditBufferRef, EditDelta,
    EditDeltaIter, EditDeltaRef, EditDeltaSlice, FoldRange, FoldRanges, GrammarLoaded,
    HighlightLineSpans, HighlightNames, IndentResult, InjectionRange, InjectionRanges,
    LINE_SPAN_CONTINUED_ABOVE, LINE_SPAN_CONTINUES_BELOW, LINE_SPAN_OPEN_END,
    LINE_SPAN_RECORD_SIZE, LOG_LEVEL_DEBUG, LOG_LEVEL_ERR, LOG_LEVEL_INFO, LOG_LEVEL_WARN,
    LanguageAtResponse, LineSpanRecord, LoadGrammar, LoadGrammarRef, LogLevel, LogMessage,
    MAX_BUFFERS, MAX_EDITS_PER_COMMAND, MAX_HIGHLIGHT_NAMES, MAX_LANGUAGES,
    MAX_NODE_TYPE_NAME_BYTES, MatchItemResult, NodeInfo, NodeInfoPayload, OP_ANCESTOR_CHAIN_RESULT,
    OP_BUDGET_EXCEEDED, OP_CLOSE_BUFFER, OP_CONCEAL_SPANS, OP_DOCUMENT_SYMBOLS_RESULT,
    OP_EDIT_BUFFER, OP_FOLD_RANGES, OP_GRAMMAR_LOADED, OP_HIGHLIGHT_LINE_SPANS, OP_HIGHLIGHT_NAMES,
    OP_INDENT_RESULT, OP_INJECTION_RANGES, OP_LANGUAGE_AT_RESPONSE, OP_LOAD_GRAMMAR,
    OP_LOG_MESSAGE, OP_MATCH_ITEM_RESULT, OP_NODE_INFO, OP_PARSE_BUFFER, OP_PARSE_COMPLETE,
    OP_PREPARE_LANGUAGE, OP_QUERY_LANGUAGE_AT, OP_REQUEST_ANCESTOR_CHAIN,
    OP_REQUEST_DOCUMENT_SYMBOLS, OP_REQUEST_INDENT, OP_REQUEST_MATCH_ITEM, OP_REQUEST_REPARSE,
    OP_REQUEST_STRUCTURAL_NAV, OP_REQUEST_TEXTOBJECT, OP_REQUEST_TEXTOBJECT_TARGET, OP_SET_BUDGET,
    OP_SET_FOLD_QUERY, OP_SET_HIGHLIGHT_QUERY, OP_SET_INDENT_QUERY, OP_SET_INJECTION_QUERY,
    OP_SET_LANGUAGE, OP_SET_TAGS_QUERY, OP_SET_TEXTOBJECT_QUERY, OP_TEXTOBJECT_RESULT,
    OP_TEXTOBJECT_TARGET_RESULT, ParseBuffer, ParseBufferRef, ParseComplete, ParserCommand,
    ParserCommandRef, ParserEvent, Position, PrepareLanguage, PrepareLanguageRef, QueryLanguageAt,
    RequestAncestorChain, RequestDocumentSymbols, RequestIndent, RequestMatchItem, RequestReparse,
    RequestStructuralNav, RequestTextobject, RequestTextobjectRef, RequestTextobjectTarget,
    SYMBOL_FUNCTION, SYMBOL_INTERFACE, SYMBOL_METHOD, SYMBOL_MODULE, SYMBOL_TEST, SetBudget,
    SetFoldQuery, SetFoldQueryRef, SetHighlightQuery, SetHighlightQueryRef, SetIndentQuery,
    SetIndentQueryRef, SetInjectionQuery, SetInjectionQueryRef, SetLanguage, SetLanguageRef,
    SetTagsQuery, SetTagsQueryRef, SetTextobjectQuery, SetTextobjectQueryRef, StructuralNavAction,
    SymbolKind, TEXTOBJ_BLOCK, TEXTOBJ_CLASS, TEXTOBJ_COMMENT, TEXTOBJ_DIR_NEXT, TEXTOBJ_DIR_PREV,
    TEXTOBJ_FUNCTION, TEXTOBJ_PARAMETER, TEXTOBJ_TEST, TEXTOBJ_TYPE_COUNT, TextRange,
    TextobjectDirection, TextobjectKind, TextobjectResult, TextobjectTargetResult,
};

#[cfg(test)]
mod golden_tests;
