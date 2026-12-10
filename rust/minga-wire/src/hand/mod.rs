//! Hand-written decoders, one module per `beam_to_frontend` opcode the schema does not describe whole.
//!
//! Each module has its final `decode` signature, and the generated `Command` decoder calls it. A module whose opcode is custom-framed also has `size`, which finds the command's end without decoding it. A ticket that writes one of these decoders edits only its module, and removes the opcode's fixtures from the expected-failure list in `golden_tests.rs` if it has any. `agent_conversation` is not an opcode: it holds the transcript payload and message bodies that the agent conversation opcodes share. Nor are `rich_lines`, the styled lines `gui_completion_selection` and `gui_hover_popup` share, `window_rows`, the rows the window opcodes share, or `skip`, which moves past strings for the `size` functions.

pub mod agent_conversation;
pub mod agent_desktop_notification;
pub mod application_quit_response;
pub mod begin_frame;
pub mod clipboard_write;
pub mod commit_frame;
pub mod gui_agent_chat;
pub mod gui_agent_help;
pub mod gui_agent_transcript;
pub mod gui_completion_selection;
pub mod gui_config_state;
pub mod gui_cursor_animation;
pub mod gui_drop_result;
pub mod gui_edit_timeline;
pub mod gui_empty_state;
pub mod gui_extension_panel;
pub mod gui_extension_runtime;
pub mod gui_file_location_action;
pub mod gui_file_tree;
pub mod gui_file_tree_selection;
pub mod gui_float_popup;
pub mod gui_hover_action;
pub mod gui_hover_popup;
pub mod gui_indent_guides;
pub mod gui_line_spacing;
pub mod gui_menu_bar;
pub mod gui_minibuffer;
pub mod gui_observatory;
pub mod gui_picker_preview;
pub mod gui_picker_selection;
pub mod gui_request;
pub mod gui_resident_semantics;
pub mod gui_sidebars;
pub mod gui_signature_help;
pub mod gui_split_separators;
pub mod gui_status_bar;
pub mod gui_subagent_peek_transcript;
pub mod gui_text_presentation;
pub mod gui_theme;
pub mod gui_which_key;
pub mod gui_window_content;
pub mod gui_window_overlay_delta;
pub mod gui_window_rows_delta;
pub mod gui_window_viewport_delta;
pub mod presentation_operation;
pub mod presentation_target;
pub mod protocol_error;
pub mod register_font;
pub mod renderer_shutdown;
pub mod rich_lines;
pub mod set_cursor_shape;
pub mod set_font;
pub mod set_font_fallback;
pub mod set_link_cursor;
pub mod set_title;
pub mod set_window_bg;
pub mod skip;
pub mod window_rows;

#[cfg(test)]
mod chrome_cut_tests;
#[cfg(test)]
mod panel_cut_tests;
#[cfg(test)]
mod session_tests;
