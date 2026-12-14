#include <stddef.h>
#include "tree_sitter/api.h"

typedef struct {
    size_t sizeof_state_id;
    size_t sizeof_symbol;
    size_t sizeof_field_id;

    size_t sizeof_input_encoding;
    size_t sizeof_symbol_type;
    size_t sizeof_log_type;
    size_t sizeof_quantifier;
    size_t sizeof_predicate_step_type;
    size_t sizeof_query_error;

    size_t sizeof_point;
    size_t offset_point_row;
    size_t offset_point_column;

    size_t sizeof_range;
    size_t offset_range_start_point;
    size_t offset_range_end_point;
    size_t offset_range_start_byte;
    size_t offset_range_end_byte;

    size_t sizeof_input;
    size_t offset_input_payload;
    size_t offset_input_read;
    size_t offset_input_encoding;
    size_t offset_input_decode;

    size_t sizeof_parse_state;
    size_t offset_parse_state_payload;
    size_t offset_parse_state_current_byte_offset;
    size_t offset_parse_state_has_error;

    size_t sizeof_parse_options;
    size_t offset_parse_options_payload;
    size_t offset_parse_options_progress_callback;

    size_t sizeof_logger;
    size_t offset_logger_payload;
    size_t offset_logger_log;

    size_t sizeof_input_edit;
    size_t offset_input_edit_start_byte;
    size_t offset_input_edit_old_end_byte;
    size_t offset_input_edit_new_end_byte;
    size_t offset_input_edit_start_point;
    size_t offset_input_edit_old_end_point;
    size_t offset_input_edit_new_end_point;

    size_t sizeof_node;
    size_t offset_node_context;
    size_t offset_node_id;
    size_t offset_node_tree;

    size_t sizeof_tree_cursor;
    size_t offset_tree_cursor_tree;
    size_t offset_tree_cursor_id;
    size_t offset_tree_cursor_context;

    size_t sizeof_query_capture;
    size_t offset_query_capture_node;
    size_t offset_query_capture_index;

    size_t sizeof_query_match;
    size_t offset_query_match_id;
    size_t offset_query_match_pattern_index;
    size_t offset_query_match_capture_count;
    size_t offset_query_match_captures;

    size_t sizeof_query_predicate_step;
    size_t offset_query_predicate_step_type;
    size_t offset_query_predicate_step_value_id;

    size_t sizeof_query_cursor_state;
    size_t offset_query_cursor_state_payload;
    size_t offset_query_cursor_state_current_byte_offset;

    size_t sizeof_query_cursor_options;
    size_t offset_query_cursor_options_payload;
    size_t offset_query_cursor_options_progress_callback;

    size_t sizeof_language_metadata;
    size_t offset_language_metadata_major_version;
    size_t offset_language_metadata_minor_version;
    size_t offset_language_metadata_patch_version;
} MingaTsAbiLayout;

void minga_ts_abi_layout(MingaTsAbiLayout *out) {
    out->sizeof_state_id = sizeof(TSStateId);
    out->sizeof_symbol = sizeof(TSSymbol);
    out->sizeof_field_id = sizeof(TSFieldId);

    out->sizeof_input_encoding = sizeof(TSInputEncoding);
    out->sizeof_symbol_type = sizeof(TSSymbolType);
    out->sizeof_log_type = sizeof(TSLogType);
    out->sizeof_quantifier = sizeof(TSQuantifier);
    out->sizeof_predicate_step_type = sizeof(TSQueryPredicateStepType);
    out->sizeof_query_error = sizeof(TSQueryError);

    out->sizeof_point = sizeof(TSPoint);
    out->offset_point_row = offsetof(TSPoint, row);
    out->offset_point_column = offsetof(TSPoint, column);

    out->sizeof_range = sizeof(TSRange);
    out->offset_range_start_point = offsetof(TSRange, start_point);
    out->offset_range_end_point = offsetof(TSRange, end_point);
    out->offset_range_start_byte = offsetof(TSRange, start_byte);
    out->offset_range_end_byte = offsetof(TSRange, end_byte);

    out->sizeof_input = sizeof(TSInput);
    out->offset_input_payload = offsetof(TSInput, payload);
    out->offset_input_read = offsetof(TSInput, read);
    out->offset_input_encoding = offsetof(TSInput, encoding);
    out->offset_input_decode = offsetof(TSInput, decode);

    out->sizeof_parse_state = sizeof(TSParseState);
    out->offset_parse_state_payload = offsetof(TSParseState, payload);
    out->offset_parse_state_current_byte_offset = offsetof(TSParseState, current_byte_offset);
    out->offset_parse_state_has_error = offsetof(TSParseState, has_error);

    out->sizeof_parse_options = sizeof(TSParseOptions);
    out->offset_parse_options_payload = offsetof(TSParseOptions, payload);
    out->offset_parse_options_progress_callback = offsetof(TSParseOptions, progress_callback);

    out->sizeof_logger = sizeof(TSLogger);
    out->offset_logger_payload = offsetof(TSLogger, payload);
    out->offset_logger_log = offsetof(TSLogger, log);

    out->sizeof_input_edit = sizeof(TSInputEdit);
    out->offset_input_edit_start_byte = offsetof(TSInputEdit, start_byte);
    out->offset_input_edit_old_end_byte = offsetof(TSInputEdit, old_end_byte);
    out->offset_input_edit_new_end_byte = offsetof(TSInputEdit, new_end_byte);
    out->offset_input_edit_start_point = offsetof(TSInputEdit, start_point);
    out->offset_input_edit_old_end_point = offsetof(TSInputEdit, old_end_point);
    out->offset_input_edit_new_end_point = offsetof(TSInputEdit, new_end_point);

    out->sizeof_node = sizeof(TSNode);
    out->offset_node_context = offsetof(TSNode, context);
    out->offset_node_id = offsetof(TSNode, id);
    out->offset_node_tree = offsetof(TSNode, tree);

    out->sizeof_tree_cursor = sizeof(TSTreeCursor);
    out->offset_tree_cursor_tree = offsetof(TSTreeCursor, tree);
    out->offset_tree_cursor_id = offsetof(TSTreeCursor, id);
    out->offset_tree_cursor_context = offsetof(TSTreeCursor, context);

    out->sizeof_query_capture = sizeof(TSQueryCapture);
    out->offset_query_capture_node = offsetof(TSQueryCapture, node);
    out->offset_query_capture_index = offsetof(TSQueryCapture, index);

    out->sizeof_query_match = sizeof(TSQueryMatch);
    out->offset_query_match_id = offsetof(TSQueryMatch, id);
    out->offset_query_match_pattern_index = offsetof(TSQueryMatch, pattern_index);
    out->offset_query_match_capture_count = offsetof(TSQueryMatch, capture_count);
    out->offset_query_match_captures = offsetof(TSQueryMatch, captures);

    out->sizeof_query_predicate_step = sizeof(TSQueryPredicateStep);
    out->offset_query_predicate_step_type = offsetof(TSQueryPredicateStep, type);
    out->offset_query_predicate_step_value_id = offsetof(TSQueryPredicateStep, value_id);

    out->sizeof_query_cursor_state = sizeof(TSQueryCursorState);
    out->offset_query_cursor_state_payload = offsetof(TSQueryCursorState, payload);
    out->offset_query_cursor_state_current_byte_offset = offsetof(TSQueryCursorState, current_byte_offset);

    out->sizeof_query_cursor_options = sizeof(TSQueryCursorOptions);
    out->offset_query_cursor_options_payload = offsetof(TSQueryCursorOptions, payload);
    out->offset_query_cursor_options_progress_callback = offsetof(TSQueryCursorOptions, progress_callback);

    out->sizeof_language_metadata = sizeof(TSLanguageMetadata);
    out->offset_language_metadata_major_version = offsetof(TSLanguageMetadata, major_version);
    out->offset_language_metadata_minor_version = offsetof(TSLanguageMetadata, minor_version);
    out->offset_language_metadata_patch_version = offsetof(TSLanguageMetadata, patch_version);
}
