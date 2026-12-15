//! `{:packet, 4}` outbound message encoders wrapping `minga_wire::outbound`.

use std::num::NonZeroU64;

use minga_wire::MAX_PACKET_BYTES;
use minga_wire::generated::opcodes as op;
use minga_wire::outbound::{
    ApprovalDecision, Capabilities, CapabilitiesV3, ConfigValue, FontSizeAdjustment, GitFileRef,
    GitSection, GuiAction, KeyPress, MouseEvent, Outbound, PasteEvent, Ready, ReadyBody, Resize,
    ScrollBatch, ScrollDirection, SpaceLeaderGesture, StartRemedy, TextCommit, encode_outbound,
};

/// Encodes one `Outbound` message with a 4-byte big-endian `{:packet, 4}` length prefix.
pub fn encode_packet4(message: &Outbound) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(64);
    out.extend_from_slice(&[0u8; 4]);
    if encode_outbound(message, &mut out).is_err() {
        return None;
    }
    let payload_len = out.len().saturating_sub(4);
    if payload_len > MAX_PACKET_BYTES {
        return None;
    }
    let len_u32 = u32::try_from(payload_len).ok()?;
    let len_bytes = len_u32.to_be_bytes();
    out[0..4].copy_from_slice(&len_bytes);
    Some(out)
}

/// Default macOS GUI capabilities (format 2).
pub fn default_macos_capabilities() -> Capabilities {
    Capabilities {
        frontend_type: 1,                  // FRONTEND_NATIVE_GUI
        color_depth: 2,                    // COLOR_RGB
        unicode_width: 1,                  // UNICODE_15
        image_support: 3,                  // IMAGE_NATIVE
        float_support: 1,                  // FLOAT_NATIVE
        text_rendering: 1,                 // TEXT_PROPORTIONAL
        semantic_ui: 1,                    // SEMANTIC_UI_ENABLED
        resource_policy_version: 1,        // RESOURCE_POLICY_VERSION
        max_frame_bytes: 64 * 1024 * 1024, // RESOURCE_MAX_FRAME_BYTES
        max_frame_commands: 0,
        max_window_rows: 0,
        v3: None,
    }
}

/// Encodes a `{:packet, 4}`-framed `ready` message.
pub fn encode_ready_packet4(
    width: u16,
    height: u16,
    capabilities: Capabilities,
    protocol_version: u16,
) -> Option<Vec<u8>> {
    let version = if protocol_version == 0 {
        op::PROTOCOL_VERSION
    } else {
        protocol_version
    };
    encode_packet4(&Outbound::Ready(Ready {
        width,
        height,
        body: ReadyBody::Versioned {
            capabilities,
            protocol_version: version,
        },
    }))
}

/// Builds `Capabilities` from C ABI components.
#[allow(clippy::too_many_arguments)]
pub fn make_capabilities(
    frontend_type: u8,
    color_depth: u8,
    unicode_width: u8,
    image_support: u8,
    float_support: u8,
    text_rendering: u8,
    semantic_ui: u8,
    resource_policy_version: u8,
    max_frame_bytes: u32,
    max_frame_commands: u32,
    max_window_rows: u32,
    v3: Option<(u8, u8, u8)>,
) -> Capabilities {
    Capabilities {
        frontend_type,
        color_depth,
        unicode_width,
        image_support,
        float_support,
        text_rendering,
        semantic_ui,
        resource_policy_version,
        max_frame_bytes,
        max_frame_commands,
        max_window_rows,
        v3: v3.map(
            |(platform, presentation_boundary, focus_evidence)| CapabilitiesV3 {
                platform,
                presentation_boundary,
                focus_evidence,
            },
        ),
    }
}

/// Encodes a `{:packet, 4}`-framed `key_press` message.
pub fn encode_key_packet4(codepoint: u32, modifiers: u8, seq: u32, offer: u64) -> Option<Vec<u8>> {
    let ch = char::from_u32(codepoint)?;
    encode_packet4(&Outbound::KeyPress(KeyPress {
        codepoint: ch,
        modifiers,
        seq,
        offer: NonZeroU64::new(offer),
    }))
}

/// Encodes a `{:packet, 4}`-framed `resize` message.
pub fn encode_resize_packet4(width: u16, height: u16) -> Option<Vec<u8>> {
    encode_packet4(&Outbound::Resize(Resize { width, height }))
}

/// Encodes a `{:packet, 4}`-framed `mouse_event` message.
pub fn encode_mouse_packet4(
    row: i16,
    col: i16,
    button: u8,
    modifiers: u8,
    event_type: u8,
    click_count: u8,
) -> Option<Vec<u8>> {
    encode_packet4(&Outbound::MouseEvent(MouseEvent {
        row,
        col,
        button,
        modifiers,
        event_type,
        click_count,
    }))
}

/// Encodes a `{:packet, 4}`-framed `scroll_batch` message.
#[allow(clippy::too_many_arguments)]
pub fn encode_scroll_packet4(
    window_id: u16,
    delta_rows: i16,
    direction: u8,
    flags: u8,
    seq: u32,
    anchor_line: u32,
    anchor_offset: u16,
    buffer_sequence: u64,
    authoritative_scroll_seq: u32,
    fold_generation: u32,
) -> Option<Vec<u8>> {
    let dir = match direction {
        0 => ScrollDirection::Down,
        1 => ScrollDirection::Up,
        _ => return None,
    };
    encode_packet4(&Outbound::ScrollBatch(ScrollBatch {
        window_id,
        flags,
        delta_rows,
        direction: dir,
        seq,
        anchor_line,
        anchor_offset,
        buffer_sequence,
        authoritative_scroll_seq,
        fold_generation,
    }))
}

/// Encodes a `{:packet, 4}`-framed `paste_event` message.
pub fn encode_paste_packet4(text: &[u8]) -> Option<Vec<u8>> {
    encode_packet4(&Outbound::PasteEvent(PasteEvent {
        text: text.to_vec(),
    }))
}

/// Decoded inputs for building a `GuiAction` across the C ABI.
pub struct GuiActionArgs<'a> {
    pub action_code: u8,
    pub sub_kind: u8,
    pub u64_a: u64,
    pub u64_b: u64,
    pub u32_a: u32,
    pub u32_b: u32,
    pub i32_a: i32,
    pub u16_a: u16,
    pub u16_b: u16,
    pub u16_c: u16,
    pub u8_a: u8,
    pub flag_a: bool,
    pub bytes_a: &'a [u8],
    pub bytes_b: &'a [u8],
    pub bytes_c: &'a [u8],
}

fn git_section(raw: u8) -> Option<GitSection> {
    match raw {
        0 => Some(GitSection::Staged),
        1 => Some(GitSection::Changes),
        2 => Some(GitSection::Untracked),
        3 => Some(GitSection::Conflicts),
        _ => None,
    }
}

fn git_file_ref(args: &GuiActionArgs<'_>) -> Option<GitFileRef> {
    Some(GitFileRef {
        panel_id: args.u64_a,
        path: args.bytes_a.to_vec(),
        section: git_section(args.u8_a)?,
    })
}

/// Encodes a `{:packet, 4}`-framed `gui_action` message.
pub fn encode_gui_action_packet4(args: &GuiActionArgs<'_>) -> Option<Vec<u8>> {
    let action = match args.action_code {
        op::GUI_ACTION_TOGGLE_PANEL => GuiAction::TogglePanel { panel: args.u8_a },
        op::GUI_ACTION_OPEN_FILE => GuiAction::OpenFile {
            path: args.bytes_a.to_vec(),
        },
        op::GUI_ACTION_FILE_TREE_COLLAPSE_ALL => GuiAction::FileTreeCollapseAll,
        op::GUI_ACTION_FILE_TREE_REFRESH => GuiAction::FileTreeRefresh,
        op::GUI_ACTION_AGENT_TOOL_TOGGLE => GuiAction::AgentToolToggle {
            message_id: args.u32_a,
        },
        op::GUI_ACTION_EXECUTE_COMMAND => GuiAction::ExecuteCommand {
            name: args.bytes_a.to_vec(),
        },
        op::GUI_ACTION_GIT_STAGE_FILE => GuiAction::GitStageFile(git_file_ref(args)?),
        op::GUI_ACTION_GIT_UNSTAGE_FILE => GuiAction::GitUnstageFile(git_file_ref(args)?),
        op::GUI_ACTION_GIT_DISCARD_FILE => GuiAction::GitDiscardFile(git_file_ref(args)?),
        op::GUI_ACTION_GIT_OPEN_FILE => GuiAction::GitOpenFile(git_file_ref(args)?),
        op::GUI_ACTION_GIT_OPEN_DIFF => GuiAction::GitOpenDiff(git_file_ref(args)?),
        op::GUI_ACTION_GIT_STAGE_ALL => GuiAction::GitStageAll {
            panel_id: args.u64_a,
        },
        op::GUI_ACTION_GIT_UNSTAGE_ALL => GuiAction::GitUnstageAll {
            panel_id: args.u64_a,
        },
        op::GUI_ACTION_GIT_COMMIT => GuiAction::GitCommit {
            panel_id: args.u64_a,
            amend: args.flag_a,
            message: args.bytes_a.to_vec(),
        },
        op::GUI_ACTION_GIT_PUSH => GuiAction::GitPush {
            panel_id: args.u64_a,
        },
        op::GUI_ACTION_GIT_PULL => GuiAction::GitPull {
            panel_id: args.u64_a,
        },
        op::GUI_ACTION_GIT_FETCH => GuiAction::GitFetch {
            panel_id: args.u64_a,
        },
        op::GUI_ACTION_GIT_COMMIT_AMEND => GuiAction::GitCommitAmend {
            panel_id: args.u64_a,
            message: args.bytes_a.to_vec(),
        },
        op::GUI_ACTION_GIT_PULL_AND_RETRY => GuiAction::GitPullAndRetry {
            toast_id: args.u64_a,
        },
        op::GUI_ACTION_FIND_PASTEBOARD_SEARCH => GuiAction::FindPasteboardSearch {
            direction: args.u8_a,
            text: args.bytes_a.to_vec(),
        },
        op::GUI_ACTION_FILE_TREE_EDIT_CONFIRM => GuiAction::FileTreeEditConfirm {
            edit_token: args.u32_a,
            text: args.bytes_a.to_vec(),
        },
        op::GUI_ACTION_FILE_TREE_EDIT_CANCEL => GuiAction::FileTreeEditCancel,
        op::GUI_ACTION_SCROLL_TO_LINE => GuiAction::ScrollToLine {
            window_id: args.u16_a,
            generation: args.u64_a,
            line: args.u32_a,
        },
        op::GUI_ACTION_SYSTEM_WILL_SLEEP => GuiAction::SystemWillSleep,
        op::GUI_ACTION_SYSTEM_DID_WAKE => GuiAction::SystemDidWake,
        op::GUI_ACTION_CMD_COPY => GuiAction::CmdCopy,
        op::GUI_ACTION_CMD_CUT => GuiAction::CmdCut,
        op::GUI_ACTION_HOVER_OPEN_ACTION => GuiAction::HoverOpenAction {
            offer_id: args.u64_a,
            action_id: args.u16_a,
        },
        op::GUI_ACTION_FOLD_TOGGLE_AT_LINE => GuiAction::FoldToggleAtLine {
            window_id: args.u16_a,
            generation: args.u64_a,
            buffer_line: args.u32_a,
        },
        op::GUI_ACTION_CONFIG_UPDATE => {
            let value = match args.sub_kind {
                1 => ConfigValue::Boolean(args.flag_a),
                2 => ConfigValue::Integer(args.i32_a),
                3 => ConfigValue::String(args.bytes_b.to_vec()),
                4 => ConfigValue::Atom(args.bytes_b.to_vec()),
                5 => ConfigValue::Float(f64::from_bits(args.u64_a)),
                _ => return None,
            };
            GuiAction::ConfigUpdate {
                key: args.bytes_a.to_vec(),
                value,
            }
        }
        op::GUI_ACTION_CONFIG_QUERY => GuiAction::ConfigQuery,
        op::GUI_ACTION_NOTIFICATION_DISMISS => GuiAction::NotificationDismiss {
            id: args.bytes_a.to_vec(),
        },
        op::GUI_ACTION_NOTIFICATION_ACTION => GuiAction::NotificationAction {
            id: args.bytes_a.to_vec(),
            action_id: args.bytes_b.to_vec(),
        },
        op::GUI_ACTION_POWER_THERMAL_STATE => GuiAction::PowerThermalState {
            low_power: args.flag_a,
            thermal_state: args.u8_a,
        },
        op::GUI_ACTION_OBSERVATORY_INSPECT => GuiAction::ObservatoryInspect {
            pid: args.bytes_a.to_vec(),
        },
        op::GUI_ACTION_FONT_SIZE_ADJUST => {
            let adjustment = match args.sub_kind {
                0 => FontSizeAdjustment::Decrease,
                1 => FontSizeAdjustment::Increase,
                2 => FontSizeAdjustment::Reset,
                _ => return None,
            };
            GuiAction::FontSizeAdjust { adjustment }
        }
        op::GUI_ACTION_SEARCH_QUERY => GuiAction::SearchQuery {
            session_id: args.u32_a,
            edit_seq: args.u32_b,
            query: args.bytes_a.to_vec(),
            flags: args.u8_a,
        },
        op::GUI_ACTION_SEARCH_NEXT => GuiAction::SearchNext,
        op::GUI_ACTION_SEARCH_PREV => GuiAction::SearchPrev,
        op::GUI_ACTION_SEARCH_REPLACE => GuiAction::SearchReplace {
            replacement: args.bytes_a.to_vec(),
        },
        op::GUI_ACTION_SEARCH_REPLACE_ALL => GuiAction::SearchReplaceAll {
            replacement: args.bytes_a.to_vec(),
        },
        op::GUI_ACTION_SEARCH_DISMISS => GuiAction::SearchDismiss,
        op::GUI_ACTION_EXTENSION_ACTION => GuiAction::ExtensionAction {
            extension_id: args.bytes_a.to_vec(),
            action: args.bytes_b.to_vec(),
            payload: args.bytes_c.to_vec(),
        },
        op::GUI_ACTION_FLOAT_POPUP_DISMISS => GuiAction::FloatPopupDismiss,
        op::GUI_ACTION_SYSTEM_WILL_UNMOUNT => GuiAction::SystemWillUnmount {
            path: args.bytes_a.to_vec(),
        },
        op::GUI_ACTION_EMPTY_STATE_ACTIVATE => GuiAction::EmptyStateActivate {
            item_id: args.bytes_a.to_vec(),
        },
        op::GUI_ACTION_CHAT_SCROLLED_AWAY_FROM_BOTTOM => GuiAction::ChatScrolledAwayFromBottom,
        op::GUI_ACTION_CHAT_RETURNED_TO_BOTTOM => GuiAction::ChatReturnedToBottom,
        op::GUI_ACTION_PICKER_QUERY_CHANGED => GuiAction::PickerQueryChanged {
            generation: args.u32_a,
            edit_seq: args.u32_b,
            query: args.bytes_a.to_vec(),
        },
        op::GUI_ACTION_PICKER_ITEM_ACTIVATE => GuiAction::PickerItemActivate {
            activation_generation: args.u32_a,
            activation_id: args.u32_b,
        },
        op::GUI_ACTION_SEARCH_FOCUS => GuiAction::SearchFocus {
            replace_mode: args.flag_a,
        },
        op::GUI_ACTION_FOCUS_WINDOW => GuiAction::FocusWindow {
            window_id: args.u16_a,
            generation: args.u64_a,
        },
        op::GUI_ACTION_PANE_ROW_FIT => GuiAction::PaneRowFit {
            window_id: args.u16_a,
            generation: args.u64_a,
            rows: args.u16_b,
        },
        op::GUI_ACTION_AGENT_PROMPT_FIT => GuiAction::AgentPromptFit {
            window_id: args.u16_a,
            generation: args.u64_a,
            columns: args.u16_b,
            max_rows: args.u16_c,
        },
        op::GUI_ACTION_AGENT_PROMPT_SCROLL => GuiAction::AgentPromptScroll {
            window_id: args.u16_a,
            generation: args.u64_a,
            delta_rows: args.i32_a,
        },
        op::GUI_ACTION_AGENT_TOOL_APPROVAL => {
            let decision = match args.u8_a {
                1 => ApprovalDecision::Approve,
                2 => ApprovalDecision::ApproveSession,
                3 => ApprovalDecision::ApproveTurn,
                4 => ApprovalDecision::Reject,
                5 => ApprovalDecision::ApproveRuleSession,
                6 => ApprovalDecision::ApproveRuleProject,
                _ => return None,
            };
            GuiAction::AgentToolApproval {
                session_id: args.bytes_a.to_vec(),
                request_id: args.bytes_b.to_vec(),
                tool_call_id: args.bytes_c.to_vec(),
                decision,
            }
        }
        op::GUI_ACTION_SCROLL_TO_VISUAL_RANK => GuiAction::ScrollToVisualRank {
            window_id: args.u16_a,
            presentation_id: args.u64_a,
            rank: args.u32_a,
        },
        op::GUI_ACTION_AGENT_COMPOSER_SUBMIT => GuiAction::AgentComposerSubmit {
            prompt_generation: args.u64_a,
            attachment_offer: args.u64_b,
        },
        op::GUI_ACTION_AGENT_STOP_TURN => GuiAction::AgentStopTurn {
            session_id: args.bytes_a.to_vec(),
            request_id: args.bytes_b.to_vec(),
        },
        op::GUI_ACTION_AGENT_CONTINUE_TURN => GuiAction::AgentContinueTurn {
            session_id: args.bytes_a.to_vec(),
            request_id: args.bytes_b.to_vec(),
        },
        op::GUI_ACTION_AGENT_START_REMEDY => {
            let remedy = match args.u8_a {
                1 => StartRemedy::Retry,
                2 => StartRemedy::SetUpProvider,
                _ => return None,
            };
            GuiAction::AgentStartRemedy { remedy }
        }
        op::GUI_ACTION_PICKER_FIT => GuiAction::PickerFit {
            generation: args.u32_a,
            rows: args.u16_a,
        },
        op::GUI_ACTION_WHICH_KEY_PRESS => GuiAction::WhichKeyPress {
            path: args.bytes_a.to_vec(),
            codepoint: char::from_u32(args.u32_a)?,
            modifiers: args.u8_a,
        },
        op::GUI_ACTION_WHICH_KEY_BACK => GuiAction::WhichKeyBack {
            path: args.bytes_a.to_vec(),
        },
        op::GUI_ACTION_HOVER_FOCUS => GuiAction::HoverFocus {
            offer_id: args.u64_a,
        },
        op::GUI_ACTION_SPACE_LEADER_GESTURE => {
            let gesture = match args.sub_kind {
                0 => SpaceLeaderGesture::Begin,
                1 => SpaceLeaderGesture::Tap,
                2 => SpaceLeaderGesture::RepeatInitial,
                3 => SpaceLeaderGesture::RepeatNext,
                4 => SpaceLeaderGesture::Chord {
                    codepoint: char::from_u32(args.u32_a)?,
                    modifiers: args.u8_a,
                },
                5 => SpaceLeaderGesture::Cancel,
                _ => return None,
            };
            GuiAction::SpaceLeaderGesture(gesture)
        }
        op::GUI_ACTION_TEXT_COMMIT => {
            let commit = match args.sub_kind {
                0 => TextCommit::Ordered {
                    text: args.bytes_a.to_vec(),
                },
                1 => TextCommit::DocumentComposition {
                    window_id: args.u16_a,
                    presentation_id: args.u64_a,
                    text: args.bytes_a.to_vec(),
                },
                _ => return None,
            };
            GuiAction::TextCommit(commit)
        }
        _ => return None,
    };
    encode_packet4(&Outbound::GuiAction(action))
}
