//! Builds a typed `minga_wire::outbound::Outbound` from the flat slot descriptor the macOS shell fills in, so every byte the macOS app sends to the BEAM is written by `minga_wire::outbound::encode_outbound`.
//!
//! The shell names the message (`opcode`, and `action` for `gui_action`), picks a variant with `kind` where a message has several, and puts each field in a numbered slot of its type. Each arm of [`build`] says which slot holds which field; the shell's mapping (`macos/Sources/Protocol/OutboundWireMessage.swift`) mirrors it. The shell decides nothing about layout, field order, widths, length prefixes or framing: a field it puts in the wrong slot builds a message the golden fixtures in `test/fixtures/protocol_golden/frontend_to_beam.json` reject.
//!
//! A descriptor that names no message this frontend sends, or holds a value outside a closed vocabulary (an unknown enum byte, a codepoint that is not a scalar value, a fixed identity that is not 16 bytes), builds `None`.

use std::num::NonZeroU64;

use minga_wire::generated::enums::{PopoverCardSurface, StructuredListSurface};
use minga_wire::generated::opcodes as op;
use minga_wire::outbound::{
    ActMenuAction, ActMenuTarget, AgentQueueAction, ApplicationQuitDecision,
    ApplicationQuitRequest, ApprovalDecision, ConfigValue, DropTarget, EditorTextEvent,
    EvidenceBoundary, FileDialogOutcome, FontSizeAdjustment, FrameApplied, FrameRejected,
    FrontendForeground, GuiAction, HorizontalPan, InlineObjectOperation, InputBarrier, KeyPress,
    LogMessage, MAX_DROP_IMAGE_BYTES, MouseEvent, NativeOutcome, NativePresentationObservation,
    OnboardingGatewayUpdate, OperationNativeResult, Outbound, PasteEvent, PresentationLifetime,
    PromptProportionalMetrics, QuestionActionId, QuestionIndex, QuestionStep, QueueKind, QueueRow,
    QuitDecision, Ready, ReadyBody, RequestKeyframe, Resize, RibbonUnitKind, SINGLETON_OFFER,
    SURFACE_EMPTY_STATE, SURFACE_EXTENSION_CARD_FOCUS, SURFACE_MESSAGE_IMAGES,
    SURFACE_NEW_PROJECT_MODAL, SURFACE_ONBOARDING, SURFACE_REMOTE_CONVERSATION, ScrollBatch,
    ScrollDirection, SemanticActivation, SpaceLeaderGesture, StartRemedy, SubagentPeekAction,
    TaskReviewCommand, TaskReviewDecision, TasksDrawerInput, TextCommit, TextPosition,
    TextPresentationState, WindowRefMiss,
};

use crate::encode::default_macos_capabilities;

/// One outbound message as the shell describes it: a message name and typed, numbered slots. Unused slots are zero or empty.
#[derive(Clone, Debug, Default)]
pub struct OutboundSlots<'a> {
    /// The `frontend_to_beam` opcode.
    pub opcode: u8,
    /// The `gui_action` code when `opcode` is `gui_action` (0x07).
    pub action: u8,
    /// The variant within the message, where it has several.
    pub kind: u8,
    pub u8s: [u8; 4],
    pub flags: [bool; 3],
    pub u16s: [u16; 4],
    pub i32s: [i32; 2],
    pub u32s: [u32; 6],
    pub u64s: [u64; 4],
    pub bytes: [&'a [u8]; 4],
    pub list: Vec<&'a [u8]>,
}

impl OutboundSlots<'_> {
    fn bytes(&self, index: usize) -> Vec<u8> {
        self.bytes[index].to_vec()
    }

    fn list(&self) -> Vec<Vec<u8>> {
        self.list.iter().map(|item| item.to_vec()).collect()
    }

    fn char(&self, index: usize) -> Option<char> {
        char::from_u32(self.u32s[index])
    }

    fn i16(&self, index: usize) -> Option<i16> {
        i16::try_from(self.i32s[index]).ok()
    }

    fn i8(&self, index: usize) -> Option<i8> {
        i8::try_from(self.i32s[index]).ok()
    }

    fn identity(&self, index: usize) -> Option<[u8; 16]> {
        <[u8; 16]>::try_from(self.bytes[index]).ok()
    }

    /// `u64s[0]` and `u64s[1]` as one 16-byte big-endian identity (high, then low).
    fn offer128(&self) -> [u8; 16] {
        let mut out = [0u8; 16];
        out[..8].copy_from_slice(&self.u64s[0].to_be_bytes());
        out[8..].copy_from_slice(&self.u64s[1].to_be_bytes());
        out
    }

    /// A text position: `u16s[0]` window, `u64s[0]` presentation, `u32s[0]` row index, `u64s[1]` row id, `u32s[1]` UTF-16 offset.
    fn text_position(&self) -> TextPosition {
        TextPosition {
            window_id: self.u16s[0],
            presentation_id: self.u64s[0],
            row_index: self.u32s[0],
            row_id: self.u64s[1],
            utf16_offset: self.u32s[1],
        }
    }

    /// A queue row from `u64s[index]` (id) and `u64s[index + 1]` (revision); `None` when both are zero.
    fn queue_row(&self, index: usize) -> Option<QueueRow> {
        let (id, revision) = (self.u64s[index], self.u64s[index + 1]);
        if id == 0 && revision == 0 {
            None
        } else {
            Some(QueueRow { id, revision })
        }
    }
}

/// Builds the message the slots describe, or `None` when they name nothing this frontend sends.
pub fn build(slots: &OutboundSlots<'_>) -> Option<Outbound> {
    let s = slots;
    let message = match s.opcode {
        // key_press: u32s[0] codepoint, u8s[0] modifiers, u32s[1] seq, u64s[0] offer (0 = none).
        op::KEY_PRESS => Outbound::KeyPress(KeyPress {
            codepoint: s.char(0)?,
            modifiers: s.u8s[0],
            seq: s.u32s[1],
            offer: NonZeroU64::new(s.u64s[0]),
        }),
        // resize: u16s[0] width, u16s[1] height, flags[0] has a text inset, u8s[0] text inset.
        op::RESIZE => Outbound::Resize(Resize {
            width: s.u16s[0],
            height: s.u16s[1],
            text_inset: s.flags[0].then_some(s.u8s[0]),
        }),
        // ready: u16s[0] width, u16s[1] height, u16s[2] protocol version (0 = this build's), flags[0] has a text inset, u8s[0] text inset, flags[1] has conn_epoch, u32s[0] conn_epoch. The capabilities are the macOS frontend's.
        op::READY => Outbound::Ready(Ready {
            width: s.u16s[0],
            height: s.u16s[1],
            body: {
                let protocol_version = match s.u16s[2] {
                    0 => op::PROTOCOL_VERSION,
                    version => version,
                };
                if s.flags[1] {
                    ReadyBody::VersionedWithEpoch {
                        capabilities: default_macos_capabilities(),
                        protocol_version,
                        text_inset: s.u8s[0],
                        conn_epoch: s.u32s[0],
                    }
                } else {
                    ReadyBody::Versioned {
                        capabilities: default_macos_capabilities(),
                        protocol_version,
                        text_inset: s.flags[0].then_some(s.u8s[0]),
                    }
                }
            },
        }),
        // mouse_event: i32s[0] row, i32s[1] col, u8s[0] button, u8s[1] modifiers, u8s[2] event type, u8s[3] click count.
        op::MOUSE_EVENT => Outbound::MouseEvent(MouseEvent {
            row: s.i16(0)?,
            col: s.i16(1)?,
            button: s.u8s[0],
            modifiers: s.u8s[1],
            event_type: s.u8s[2],
            click_count: s.u8s[3],
        }),
        // paste_event: bytes[0] text.
        op::PASTE_EVENT => Outbound::PasteEvent(PasteEvent { text: s.bytes(0) }),
        op::GUI_ACTION => Outbound::GuiAction(build_action(s)?),
        // request_keyframe: u32s[0] last good frame seq, u32s[1] failed generation.
        op::REQUEST_KEYFRAME => Outbound::RequestKeyframe(RequestKeyframe {
            last_good_frame_seq: s.u32s[0],
            failed_generation: s.u32s[1],
        }),
        // scroll_batch: u16s[0] window, u8s[0] flags, i32s[0] delta rows, kind direction (0 down, 1 up), u32s[0] seq, u32s[1] anchor line, u16s[1] anchor offset, u64s[0] buffer sequence, u64s[1] authoritative scroll seq (an opaque ordered token echoed unchanged), u32s[2] fold generation, u32s[3] content epoch.
        op::SCROLL_BATCH => Outbound::ScrollBatch(ScrollBatch {
            window_id: s.u16s[0],
            flags: s.u8s[0],
            delta_rows: s.i16(0)?,
            direction: match s.kind {
                0 => ScrollDirection::Down,
                1 => ScrollDirection::Up,
                _ => return None,
            },
            seq: s.u32s[0],
            anchor_line: s.u32s[1],
            anchor_offset: s.u16s[1],
            buffer_sequence: s.u64s[0],
            authoritative_scroll_seq: s.u64s[1],
            fold_generation: s.u32s[2],
            content_epoch: s.u32s[3],
        }),
        // frame_applied: u32s[0] generation, u32s[1] frame seq.
        op::FRAME_APPLIED => Outbound::FrameApplied(FrameApplied {
            generation: s.u32s[0],
            frame_seq: s.u32s[1],
        }),
        // frame_rejected: u32s[0] generation, u32s[1] frame seq, u32s[2] last applied frame seq, u8s[0] reason, u8s[1] disposition.
        op::FRAME_REJECTED => Outbound::FrameRejected(FrameRejected {
            generation: s.u32s[0],
            frame_seq: s.u32s[1],
            last_applied_frame_seq: s.u32s[2],
            reason: s.u8s[0],
            disposition: s.u8s[1],
        }),
        // window_ref_miss: u32s[0] generation, u32s[1] frame seq, u32s[2] last applied frame seq, u16s[0] window.
        op::WINDOW_REF_MISS => Outbound::WindowRefMiss(WindowRefMiss {
            generation: s.u32s[0],
            frame_seq: s.u32s[1],
            last_applied_frame_seq: s.u32s[2],
            window_id: s.u16s[0],
        }),
        // application_quit_request: u32s[0] request id.
        op::APPLICATION_QUIT_REQUEST => Outbound::ApplicationQuitRequest(ApplicationQuitRequest {
            request_id: s.u32s[0],
        }),
        // application_quit_decision: u32s[0] request id, kind decision (0 save, 1 discard, 2 cancel).
        op::APPLICATION_QUIT_DECISION => {
            Outbound::ApplicationQuitDecision(ApplicationQuitDecision {
                request_id: s.u32s[0],
                decision: match s.kind {
                    0 => QuitDecision::Save,
                    1 => QuitDecision::Discard,
                    2 => QuitDecision::Cancel,
                    _ => return None,
                },
            })
        }
        // operation_native_result: u64s[0] operation, u64s[1] target token, u32s[0] generation, u32s[1] frame seq, u16s[0] window, kind outcome, flags[0] focus ready, u8s[0] boundary, u32s[2] application revision; the last visible evidence in u64s[2], u32s[3], u32s[4], u16s[1], flags[1], u32s[5].
        op::OPERATION_NATIVE_RESULT => Outbound::OperationNativeResult(OperationNativeResult {
            operation_id: s.u64s[0],
            target_token: s.u64s[1],
            generation: s.u32s[0],
            frame_seq: s.u32s[1],
            window_id: s.u16s[0],
            outcome: match s.kind {
                0 => NativeOutcome::Ready,
                1 => NativeOutcome::PresentationFailed,
                2 => NativeOutcome::Hidden,
                3 => NativeOutcome::Unavailable,
                4 => NativeOutcome::Superseded,
                _ => return None,
            },
            focus_ready: s.flags[0],
            boundary: evidence_boundary(s.u8s[0])?,
            application_revision: s.u32s[2],
            last_token: s.u64s[2],
            last_generation: s.u32s[3],
            last_frame_seq: s.u32s[4],
            last_window_id: s.u16s[1],
            last_focus_ready: s.flags[1],
            last_application_revision: s.u32s[5],
        }),
        // native_presentation_observation: u64s[0] target token, u32s[0] application revision, u32s[1] generation, u32s[2] frame seq, u16s[0] window, flags[0] focus ready.
        op::NATIVE_PRESENTATION_OBSERVATION => {
            Outbound::NativePresentationObservation(NativePresentationObservation {
                target_token: s.u64s[0],
                application_revision: s.u32s[0],
                generation: s.u32s[1],
                frame_seq: s.u32s[2],
                window_id: s.u16s[0],
                focus_ready: s.flags[0],
            })
        }
        // editor_text_event: the text position, then u8s[0..4] button, modifiers, event type, click count, i32s[0] scroll x, i32s[1] scroll y, u16s[1] anchor row, u16s[2] anchor col, u16s[3] terminal caret row.
        op::EDITOR_TEXT_EVENT => {
            let position = s.text_position();
            Outbound::EditorTextEvent(EditorTextEvent {
                window_id: position.window_id,
                presentation_id: position.presentation_id,
                row_index: position.row_index,
                row_id: position.row_id,
                utf16_offset: position.utf16_offset,
                button: s.u8s[0],
                modifiers: s.u8s[1],
                event_type: s.u8s[2],
                click_count: s.u8s[3],
                scroll_x: s.i8(0)?,
                scroll_y: s.i8(1)?,
                anchor_row: s.u16s[1],
                anchor_col: s.u16s[2],
                terminal_caret_row: s.u16s[3],
            })
        }
        // text_presentation_state: u16s[0] window, u64s[0] presentation, kind state (0 discarded, 1 active).
        op::TEXT_PRESENTATION_STATE => Outbound::TextPresentationState(TextPresentationState {
            window_id: s.u16s[0],
            presentation_id: s.u64s[0],
            state: match s.kind {
                0 => PresentationLifetime::Discarded,
                1 => PresentationLifetime::Active,
                _ => return None,
            },
        }),
        // horizontal_pan: u16s[0] window, i32s[0] delta columns, u32s[0] input seq.
        op::HORIZONTAL_PAN => Outbound::HorizontalPan(HorizontalPan {
            window_id: s.u16s[0],
            delta_columns: s.i16(0)?,
            input_seq: s.u32s[0],
        }),
        op::SIDEBAR_CAPACITY if s.u8s[0] <= 2 && !s.u64s[..3].contains(&0) => {
            Outbound::SidebarCapacity {
                window_token: s.u64s[0],
                layout_epoch: s.u64s[1],
                sample_seq: s.u64s[2],
                slots: s.u8s[0],
            }
        }
        // input_barrier: u32s[0] input seq.
        op::INPUT_BARRIER => Outbound::InputBarrier(InputBarrier {
            input_seq: s.u32s[0],
        }),
        // log_message: u8s[0] level, bytes[0] message.
        op::LOG_MESSAGE => Outbound::LogMessage(LogMessage {
            level: s.u8s[0],
            message: s.bytes(0),
        }),
        // frontend_foreground: flags[0] foreground.
        op::FRONTEND_FOREGROUND => Outbound::FrontendForeground(FrontendForeground {
            foreground: s.flags[0],
        }),
        _ => return None,
    };
    Some(message)
}

fn evidence_boundary(raw: u8) -> Option<EvidenceBoundary> {
    match raw {
        0 => Some(EvidenceBoundary::None),
        1 => Some(EvidenceBoundary::MetalDrawableCompleted),
        _ => None,
    }
}

/// The semantic activation a surface and intent name, as `SemanticActivation` writes them.
fn semantic_activation(surface: u8, intent: u8) -> Option<SemanticActivation> {
    use SemanticActivation::*;
    let activation = match (surface, intent) {
        (1, 1) => CompletionAccept,
        (2, 1) => PickerActivateItem,
        (2, 3) => PickerDismiss,
        (3, 1) => FileTreePrimary,
        (3, 2) => FileTreeToggle,
        (3, 3) => FileTreeOpenInSplit,
        (3, 4) => FileTreeDelete,
        (3, 5) => FileTreeRename,
        (3, 6) => FileTreeDuplicate,
        (3, 7) => FileTreeNewFile,
        (3, 8) => FileTreeNewFolder,
        (4, 1) => CommandCompletionAccept,
        (5, 1) => TimelineNavigate,
        (5, 2) => TimelineReviewFile,
        (6, 1) => ReviewBackToChat,
        (6, 2) => ReviewReviewFile,
        (6, 3) => ReviewKeepMine,
        (6, 4) => ReviewUseAgentVersion,
        (7, 1) => AgentPromptCompletionAccept,
        _ => return None,
    };
    Some(activation)
}

fn build_action(s: &OutboundSlots<'_>) -> Option<GuiAction> {
    let action = match s.action {
        // toggle_panel: u8s[0] panel.
        op::GUI_ACTION_TOGGLE_PANEL => GuiAction::TogglePanel { panel: s.u8s[0] },
        // open_file: bytes[0] path.
        op::GUI_ACTION_OPEN_FILE => GuiAction::OpenFile { path: s.bytes(0) },
        op::GUI_ACTION_FILE_TREE_COLLAPSE_ALL => GuiAction::FileTreeCollapseAll,
        op::GUI_ACTION_FILE_TREE_REFRESH => GuiAction::FileTreeRefresh,
        // agent_tool_toggle: u32s[0] message.
        op::GUI_ACTION_AGENT_TOOL_TOGGLE => GuiAction::AgentToolToggle {
            message_id: s.u32s[0],
        },
        // execute_command: bytes[0] name.
        op::GUI_ACTION_EXECUTE_COMMAND => GuiAction::ExecuteCommand { name: s.bytes(0) },
        // find_pasteboard_search: u8s[0] direction, bytes[0] text.
        op::GUI_ACTION_FIND_PASTEBOARD_SEARCH => GuiAction::FindPasteboardSearch {
            direction: s.u8s[0],
            text: s.bytes(0),
        },
        // file_tree_edit_confirm: u32s[0] edit token, bytes[0] text.
        op::GUI_ACTION_FILE_TREE_EDIT_CONFIRM => GuiAction::FileTreeEditConfirm {
            edit_token: s.u32s[0],
            text: s.bytes(0),
        },
        op::GUI_ACTION_FILE_TREE_EDIT_CANCEL => GuiAction::FileTreeEditCancel,
        // scroll_to_line: u16s[0] window, u64s[0] generation, u32s[0] line.
        op::GUI_ACTION_SCROLL_TO_LINE => GuiAction::ScrollToLine {
            window_id: s.u16s[0],
            generation: s.u64s[0],
            line: s.u32s[0],
        },
        op::GUI_ACTION_SYSTEM_WILL_SLEEP => GuiAction::SystemWillSleep,
        op::GUI_ACTION_SYSTEM_DID_WAKE => GuiAction::SystemDidWake,
        op::GUI_ACTION_CMD_COPY => GuiAction::CmdCopy,
        op::GUI_ACTION_CMD_CUT => GuiAction::CmdCut,
        // file_tree_drop: u16s[0] target index, u32s[0] target path hash, flags[0] target is a directory, u8s[0] modifiers, bytes[0] target id, bytes[1] target path, list sources, u32s[1] generation.
        op::GUI_ACTION_FILE_TREE_DROP => GuiAction::FileTreeDrop {
            target_index: s.u16s[0],
            target_path_hash: s.u32s[0],
            target_is_directory: s.flags[0],
            modifiers: s.u8s[0],
            target_id: s.bytes(0),
            target_path: s.bytes(1),
            sources: s.list(),
            generation: s.u32s[1],
        },
        // fold_toggle_at_line: u16s[0] window, u64s[0] generation, u32s[0] buffer line.
        op::GUI_ACTION_FOLD_TOGGLE_AT_LINE => GuiAction::FoldToggleAtLine {
            window_id: s.u16s[0],
            generation: s.u64s[0],
            buffer_line: s.u32s[0],
        },
        // config_update: bytes[0] key; kind value type (1 boolean in flags[0], 2 integer in i32s[0], 3 string and 4 atom in bytes[1], 5 float bits in u64s[0]).
        op::GUI_ACTION_CONFIG_UPDATE => GuiAction::ConfigUpdate {
            key: s.bytes(0),
            value: match s.kind {
                1 => ConfigValue::Boolean(s.flags[0]),
                2 => ConfigValue::Integer(s.i32s[0]),
                3 => ConfigValue::String(s.bytes(1)),
                4 => ConfigValue::Atom(s.bytes(1)),
                5 => ConfigValue::Float(f64::from_bits(s.u64s[0])),
                _ => return None,
            },
        },
        op::GUI_ACTION_CONFIG_QUERY => GuiAction::ConfigQuery,
        // notification_dismiss: bytes[0] id.
        op::GUI_ACTION_NOTIFICATION_DISMISS => GuiAction::NotificationDismiss { id: s.bytes(0) },
        // notification_action: bytes[0] id, bytes[1] action id.
        op::GUI_ACTION_NOTIFICATION_ACTION => GuiAction::NotificationAction {
            id: s.bytes(0),
            action_id: s.bytes(1),
        },
        // power_thermal_state: flags[0] low power, u8s[0] thermal state.
        op::GUI_ACTION_POWER_THERMAL_STATE => GuiAction::PowerThermalState {
            low_power: s.flags[0],
            thermal_state: s.u8s[0],
        },
        // font_size_adjust: kind adjustment (0 decrease, 1 increase, 2 reset).
        op::GUI_ACTION_FONT_SIZE_ADJUST => GuiAction::FontSizeAdjust {
            adjustment: match s.kind {
                0 => FontSizeAdjustment::Decrease,
                1 => FontSizeAdjustment::Increase,
                2 => FontSizeAdjustment::Reset,
                _ => return None,
            },
        },
        // search_query: u32s[0] session, u32s[1] edit seq, bytes[0] query, u8s[0] flags.
        op::GUI_ACTION_SEARCH_QUERY => GuiAction::SearchQuery {
            session_id: s.u32s[0],
            edit_seq: s.u32s[1],
            query: s.bytes(0),
            flags: s.u8s[0],
        },
        op::GUI_ACTION_SEARCH_NEXT => GuiAction::SearchNext,
        op::GUI_ACTION_SEARCH_PREV => GuiAction::SearchPrev,
        // search_replace and search_replace_all: bytes[0] replacement.
        op::GUI_ACTION_SEARCH_REPLACE => GuiAction::SearchReplace {
            replacement: s.bytes(0),
        },
        op::GUI_ACTION_SEARCH_REPLACE_ALL => GuiAction::SearchReplaceAll {
            replacement: s.bytes(0),
        },
        op::GUI_ACTION_SEARCH_DISMISS => GuiAction::SearchDismiss,
        // extension_action: bytes[0] extension, bytes[1] action, bytes[2] payload.
        op::GUI_ACTION_EXTENSION_ACTION => GuiAction::ExtensionAction {
            extension_id: s.bytes(0),
            action: s.bytes(1),
            payload: s.bytes(2),
        },
        // system_will_unmount: bytes[0] path.
        op::GUI_ACTION_SYSTEM_WILL_UNMOUNT => GuiAction::SystemWillUnmount { path: s.bytes(0) },
        // empty_state_activate: bytes[0] item id.
        op::GUI_ACTION_EMPTY_STATE_ACTIVATE => GuiAction::EmptyStateActivate {
            item_id: s.bytes(0),
        },
        op::GUI_ACTION_ONBOARDING_OAUTH_START => GuiAction::OnboardingOauthStart,
        op::GUI_ACTION_ONBOARDING_OAUTH_CANCEL => GuiAction::OnboardingOauthCancel,
        op::GUI_ACTION_ONBOARDING_OAUTH_SIGN_OUT => GuiAction::OnboardingOauthSignOut,
        // onboarding_api_key_save: bytes[0] provider id, bytes[1] api key.
        op::GUI_ACTION_ONBOARDING_API_KEY_SAVE => GuiAction::OnboardingApiKeySave {
            provider_id: s.bytes(0),
            api_key: s.bytes(1),
        },
        // onboarding_api_key_delete: bytes[0] provider id.
        op::GUI_ACTION_ONBOARDING_API_KEY_DELETE => GuiAction::OnboardingApiKeyDelete {
            provider_id: s.bytes(0),
        },
        // onboarding_gateway_update: kind (0 name, 1 base_url, 2 token, 3 toggle_model, 4 upsert_manual_model, 5 remove_manual_model).
        op::GUI_ACTION_ONBOARDING_GATEWAY_UPDATE => {
            let update = match s.kind {
                0 => OnboardingGatewayUpdate::SetName { name: s.bytes(0) },
                1 => OnboardingGatewayUpdate::SetBaseUrl {
                    base_url: s.bytes(0),
                },
                2 => OnboardingGatewayUpdate::SetToken { token: s.bytes(0) },
                3 => OnboardingGatewayUpdate::ToggleModel {
                    model_id: s.bytes(0),
                    selected: s.flags[0],
                },
                4 => OnboardingGatewayUpdate::UpsertManualModel {
                    model_id: s.bytes(0),
                    tools: s.flags[0],
                    context_window: s.u32s[0],
                    max_output: s.u32s[1],
                },
                5 => OnboardingGatewayUpdate::RemoveManualModel {
                    model_id: s.bytes(0),
                },
                _ => return None,
            };
            GuiAction::OnboardingGatewayUpdate(update)
        }
        op::GUI_ACTION_ONBOARDING_GATEWAY_VERIFY => GuiAction::OnboardingGatewayVerify,
        op::GUI_ACTION_ONBOARDING_GATEWAY_DISCARD_DRAFT => GuiAction::OnboardingGatewayDiscardDraft,
        // onboarding_ai_input_focus: flags[0] focused.
        op::GUI_ACTION_ONBOARDING_AI_INPUT_FOCUS => GuiAction::OnboardingAiInputFocus {
            focused: s.flags[0],
        },
        op::GUI_ACTION_CHAT_SCROLLED_AWAY_FROM_BOTTOM => GuiAction::ChatScrolledAwayFromBottom,
        op::GUI_ACTION_CHAT_RETURNED_TO_BOTTOM => GuiAction::ChatReturnedToBottom,
        // chat_visible_anchor: u32s[0] epoch, u32s[1] entry id, i32s[0] block index (-1 whole entry/rail, >= 0 code block).
        op::GUI_ACTION_CHAT_VISIBLE_ANCHOR => GuiAction::ChatVisibleAnchor {
            epoch: s.u32s[0],
            entry_id: s.u32s[1],
            block_index: s.i32s[0],
        },
        // picker_query_changed: u32s[0] generation, u32s[1] edit seq, bytes[0] query.
        op::GUI_ACTION_PICKER_QUERY_CHANGED => GuiAction::PickerQueryChanged {
            generation: s.u32s[0],
            edit_seq: s.u32s[1],
            query: s.bytes(0),
        },
        // picker_item_activate: u32s[0] activation generation, u32s[1] activation id.
        op::GUI_ACTION_PICKER_ITEM_ACTIVATE => GuiAction::PickerItemActivate {
            activation_generation: s.u32s[0],
            activation_id: s.u32s[1],
        },
        // search_focus: flags[0] replace mode.
        op::GUI_ACTION_SEARCH_FOCUS => GuiAction::SearchFocus {
            replace_mode: s.flags[0],
        },
        // file_dialog_result: u32s[0] request; kind outcome (0 cancel, 1 open with list paths, 2 save as with bytes[0] path).
        op::GUI_ACTION_FILE_DIALOG_RESULT => GuiAction::FileDialogResult {
            request_id: s.u32s[0],
            outcome: match s.kind {
                0 => FileDialogOutcome::Cancel,
                1 => FileDialogOutcome::Open(s.list()),
                2 => FileDialogOutcome::SaveAs(s.bytes(0)),
                _ => return None,
            },
        },
        // focus_window: u16s[0] window, u64s[0] generation.
        op::GUI_ACTION_FOCUS_WINDOW => GuiAction::FocusWindow {
            window_id: s.u16s[0],
            generation: s.u64s[0],
        },
        // pane_row_fit: u16s[0] window, u64s[0] generation, u16s[1] rows.
        op::GUI_ACTION_PANE_ROW_FIT => GuiAction::PaneRowFit {
            window_id: s.u16s[0],
            generation: s.u64s[0],
            rows: s.u16s[1],
        },
        // semantic_item_activate: u8s[0] surface, u8s[1] intent, u32s[0] generation, bytes[0] item id.
        op::GUI_ACTION_SEMANTIC_ITEM_ACTIVATE => GuiAction::SemanticItemActivate {
            activation: semantic_activation(s.u8s[0], s.u8s[1])?,
            generation: s.u32s[0],
            item_id: s.bytes(0),
        },
        // agent_prompt_fit: u16s[0] window, u64s[0] generation, u16s[1] columns, u16s[2] max rows, optional bytes[0] (196 bytes) proportional metrics.
        op::GUI_ACTION_AGENT_PROMPT_FIT => {
            let proportional = if s.bytes[0].is_empty() {
                None
            } else {
                Some(Box::new(parse_prompt_proportional_metrics(s.bytes[0])?))
            };
            GuiAction::AgentPromptFit {
                window_id: s.u16s[0],
                generation: s.u64s[0],
                columns: s.u16s[1],
                max_rows: s.u16s[2],
                proportional,
            }
        }
        // agent_prompt_scroll: u16s[0] window, u64s[0] generation, i32s[0] delta rows.
        op::GUI_ACTION_AGENT_PROMPT_SCROLL => GuiAction::AgentPromptScroll {
            window_id: s.u16s[0],
            generation: s.u64s[0],
            delta_rows: s.i32s[0],
        },
        // agent_tool_approval: bytes[0] session, bytes[1] request, bytes[2] tool call, kind decision (1 approve .. 6 approve rule for the project).
        op::GUI_ACTION_AGENT_TOOL_APPROVAL => GuiAction::AgentToolApproval {
            session_id: s.bytes(0),
            request_id: s.bytes(1),
            tool_call_id: s.bytes(2),
            decision: match s.kind {
                1 => ApprovalDecision::Approve,
                2 => ApprovalDecision::ApproveSession,
                3 => ApprovalDecision::ApproveTurn,
                4 => ApprovalDecision::Reject,
                5 => ApprovalDecision::ApproveRuleSession,
                6 => ApprovalDecision::ApproveRuleProject,
                _ => return None,
            },
        },
        // scroll_to_visual_rank: u16s[0] window, u64s[0] presentation, u32s[0] rank.
        op::GUI_ACTION_SCROLL_TO_VISUAL_RANK => GuiAction::ScrollToVisualRank {
            window_id: s.u16s[0],
            presentation_id: s.u64s[0],
            rank: s.u32s[0],
        },
        // agent tool offers: u32s[0] message, u64s[0] and u64s[1] the offer's high and low halves.
        op::GUI_ACTION_AGENT_READ_RETAINED_OUTPUT => GuiAction::AgentReadRetainedOutput {
            message_id: s.u32s[0],
            retained_output_offer: s.offer128(),
        },
        op::GUI_ACTION_AGENT_OPEN_TRANSCRIPT_SOURCE => GuiAction::AgentOpenTranscriptSource {
            message_id: s.u32s[0],
            source_offer: s.offer128(),
        },
        op::GUI_ACTION_AGENT_FOLDER_RECOVERY => GuiAction::AgentFolderRecovery {
            message_id: s.u32s[0],
            folder_recovery_offer: s.offer128(),
        },
        // agent_composer_submit: u64s[0] prompt generation, u64s[1] attachment offer.
        op::GUI_ACTION_AGENT_COMPOSER_SUBMIT => GuiAction::AgentComposerSubmit {
            prompt_generation: s.u64s[0],
            attachment_offer: s.u64s[1],
        },
        // agent_question_action: u64s[0] offer, u8s[0] step, u8s[1] action, u8s[2] index.
        op::GUI_ACTION_AGENT_QUESTION_ACTION => GuiAction::AgentQuestionAction {
            offer: s.u64s[0],
            step: QuestionStep::new(s.u8s[0])?,
            action: QuestionActionId::new(s.u8s[1])?,
            index: QuestionIndex::new(s.u8s[2])?,
        },
        // agent_stop_turn and agent_continue_turn: bytes[0] session, bytes[1] request.
        op::GUI_ACTION_AGENT_STOP_TURN => GuiAction::AgentStopTurn {
            session_id: s.bytes(0),
            request_id: s.bytes(1),
        },
        op::GUI_ACTION_AGENT_CONTINUE_TURN => GuiAction::AgentContinueTurn {
            session_id: s.bytes(0),
            request_id: s.bytes(1),
        },
        // agent_composer_queue: u64s[0] prompt generation, u64s[1] attachment offer, kind (0 steering, 1 follow-up), bytes[0] session, bytes[1] request, u64s[2] sequence.
        op::GUI_ACTION_AGENT_COMPOSER_QUEUE => GuiAction::AgentComposerQueue {
            prompt_generation: s.u64s[0],
            attachment_offer: s.u64s[1],
            kind: match s.kind {
                0 => QueueKind::Steering,
                1 => QueueKind::FollowUp,
                _ => return None,
            },
            session_id: s.bytes(0),
            request_id: s.bytes(1),
            sequence: s.u64s[2],
        },
        // agent_start_remedy: kind (1 retry, 2 set up a provider).
        op::GUI_ACTION_AGENT_START_REMEDY => GuiAction::AgentStartRemedy {
            remedy: match s.kind {
                1 => StartRemedy::Retry,
                2 => StartRemedy::SetUpProvider,
                _ => return None,
            },
        },
        // picker_fit: u32s[0] generation, u16s[0] rows.
        op::GUI_ACTION_PICKER_FIT => GuiAction::PickerFit {
            generation: s.u32s[0],
            rows: s.u16s[0],
        },
        // tasks_drawer_action: u64s[0] offer, flags[0] target visible; kind 0 a click (bytes[0] row, bytes[1] action) or 1 a key (u32s[0] codepoint, u8s[0] modifiers).
        op::GUI_ACTION_TASKS_DRAWER_ACTION => GuiAction::TasksDrawerAction {
            offer: s.u64s[0],
            target_visible: s.flags[0],
            input: match s.kind {
                0 => TasksDrawerInput::Click {
                    row_id: s.bytes(0),
                    action: s.bytes(1),
                },
                1 => TasksDrawerInput::Key {
                    codepoint: s.char(0)?,
                    modifiers: s.u8s[0],
                },
                _ => return None,
            },
        },
        // agent_notification_open: bytes[0] the 16-byte alert identity.
        op::GUI_ACTION_AGENT_NOTIFICATION_OPEN => GuiAction::AgentNotificationOpen {
            identity: s.identity(0)?,
        },
        // which_key_press: bytes[0] path, u32s[0] codepoint, u8s[0] modifiers.
        op::GUI_ACTION_WHICH_KEY_PRESS => GuiAction::WhichKeyPress {
            path: s.bytes(0),
            codepoint: s.char(0)?,
            modifiers: s.u8s[0],
        },
        // which_key_back: bytes[0] path.
        op::GUI_ACTION_WHICH_KEY_BACK => GuiAction::WhichKeyBack { path: s.bytes(0) },
        op::GUI_ACTION_AGENT_QUEUE_ACTION => GuiAction::AgentQueueAction(queue_action(s)?),
        op::GUI_ACTION_SUBAGENT_PEEK_ACTION => GuiAction::SubagentPeekAction(peek_action(s)?),
        // act_menu_action: kind 0 a pointer (u64s[0] offer, u16s[0] action, flags[0] whether the target visibility is known, flags[1] target visible), 1 a key (u64s[0] offer, u32s[0] codepoint, u8s[0] modifiers, flags[1] target visible), 2 filter text (u64s[0] offer, bytes[0] text).
        op::GUI_ACTION_ACT_MENU_ACTION => GuiAction::ActMenuAction(match s.kind {
            0 if s.flags[0] => ActMenuAction::PointerBound {
                offer_id: s.u64s[0],
                action_id: s.u16s[0],
                target_visible: s.flags[1],
            },
            0 => ActMenuAction::Pointer {
                offer_id: s.u64s[0],
                action_id: s.u16s[0],
            },
            1 => ActMenuAction::Key {
                offer_id: s.u64s[0],
                codepoint: s.char(0)?,
                modifiers: s.u8s[0],
                target_visible: s.flags[1],
            },
            2 => ActMenuAction::FilterText {
                offer_id: s.u64s[0],
                text: s.bytes(0),
            },
            _ => return None,
        }),
        // review_ribbon_act: u16s[0] window, u64s[0] gutter revision, kind unit kind (0 text, 1 gap), u64s[1] unit, u32s[0] source line, u32s[1] byte column, u16s[1] screen row, u16s[2] screen column.
        op::GUI_ACTION_REVIEW_RIBBON_ACT => GuiAction::ReviewRibbonAct {
            window_id: s.u16s[0],
            gutter_revision: s.u64s[0],
            kind: match s.kind {
                0 => RibbonUnitKind::Text,
                1 => RibbonUnitKind::Gap,
                _ => return None,
            },
            unit: s.u64s[1],
            source_line: s.u32s[0],
            byte_column: s.u32s[1],
            screen_row: s.u16s[1],
            screen_column: s.u16s[2],
        },
        // act_menu_target: kind 0 picker (u32s[0] generation, u32s[1] activation), 1 fold (u16s[0] window, u64s[0] generation, u32s[0] source line), 2 file tree (u64s[0] generation, bytes[0] item), 3 approval (bytes[0] session, bytes[1] request, bytes[2] tool call), 4 tasks row (bytes[0] row, u64s[0] approval offer).
        op::GUI_ACTION_ACT_MENU_TARGET => GuiAction::ActMenuTarget(match s.kind {
            0 => ActMenuTarget::Picker {
                generation: s.u32s[0],
                activation_id: s.u32s[1],
            },
            1 => ActMenuTarget::Fold {
                window_id: s.u16s[0],
                generation: s.u64s[0],
                source_line: s.u32s[0],
            },
            2 => ActMenuTarget::FileTree {
                generation: s.u64s[0],
                item_id: s.bytes(0),
            },
            3 => ActMenuTarget::Approval {
                session_id: s.bytes(0),
                request_id: s.bytes(1),
                tool_call_id: s.bytes(2),
            },
            4 => ActMenuTarget::TasksRow {
                row_id: s.bytes(0),
                approval_offer: s.u64s[0],
            },
            _ => return None,
        }),
        // surface_action: u8s[0] surface_id (0 diagnostics, 1 quickfix, 2 output, 3 install_output, 4 observatory, 5 edit_timeline, 7 extension_sidebar, 128 hover, 129 signature_help, 130 float_popup, 131 extension_panel, 192 empty_state, 193 new_project_modal, 194 onboarding), u64s[0] offer, bytes[0] action_id, u64s[1] row_id.
        op::GUI_ACTION_SURFACE_ACTION => {
            let surface_id = s.u8s[0];
            let offer = s.u64s[0];
            let action_id = s.bytes(0);
            let row_id = s.u64s[1];
            if offer == 0 || action_id.is_empty() || action_id.len() > 255 {
                return None;
            }
            match surface_id {
                0 | 1 => match (action_id.as_slice(), row_id) {
                    (b"close" | b"lsp_restart" | b"lsp_info" | b"tool_manage", r) if r != 0 => {
                        return None;
                    }
                    (b"visit", 0) => return None,
                    _ => {}
                },
                2 => match (action_id.as_slice(), row_id) {
                    (
                        b"close" | b"reset_filters" | b"follow_latest" | b"open_query"
                        | b"open_levels" | b"open_subsystems",
                        r,
                    ) if r != 0 => return None,
                    (b"visit" | b"select", 0) => return None,
                    (b"toggle_level", r) if r > 3 => return None,
                    (b"toggle_subsystem", r) if r > 7 => return None,
                    (b"resize", r) if !(10..=60).contains(&r) => return None,
                    _ => {}
                },
                3 => match (action_id.as_slice(), row_id) {
                    (b"close" | b"retry", 0) => {}
                    (b"select", r) if r != 0 => {}
                    _ => return None,
                },
                4 => match (action_id.as_slice(), row_id) {
                    (b"close", r) if r != 0 => return None,
                    (b"inspect" | b"toggle" | b"visit", 0) => return None,
                    _ => {}
                },
                5 => match (action_id.as_slice(), row_id) {
                    (b"browse_files", r) if r != 0 => return None,
                    (b"visit" | b"review_file" | b"navigate", 0) => return None,
                    _ => {}
                },
                7 => {}
                8 => match (action_id.as_slice(), row_id) {
                    (b"filter_offer" | b"set_query", _) => return None,
                    (b"close" | b"finish_filter" | b"clear_filter", r) if r != 0 => {
                        return None;
                    }
                    _ => {}
                },
                128..=131 => match (action_id.as_slice(), row_id) {
                    (b"open" | b"actions" | b"focus" | b"copy" | b"close", r) if r != 0 => {
                        return None;
                    }
                    (b"link", 0) => return None,
                    _ => {}
                },
                SURFACE_EMPTY_STATE => {
                    if offer != SINGLETON_OFFER {
                        return None;
                    }
                    match (action_id.as_slice(), row_id) {
                        (b"composer_focus", r) if r > 1 => return None,
                        (b"activate_item", _) => return None,
                        (
                            b"composer_submit"
                            | b"composer_insert_newline"
                            | b"pick_model"
                            | b"review",
                            r,
                        ) if r != 0 => return None,
                        _ => {}
                    }
                }
                SURFACE_NEW_PROJECT_MODAL => {
                    if offer != SINGLETON_OFFER {
                        return None;
                    }
                    match (action_id.as_slice(), row_id) {
                        (b"submit" | b"cancel", r) if r != 0 => return None,
                        _ => {}
                    }
                }
                SURFACE_ONBOARDING => {
                    if offer != SINGLETON_OFFER {
                        return None;
                    }
                    match (action_id.as_slice(), row_id) {
                        (
                            b"next"
                            | b"back"
                            | b"finish"
                            | b"skip"
                            | b"cancel"
                            | b"copy_config_preview"
                            | b"retry_failed"
                            | b"open_home",
                            r,
                        ) if r != 0 => return None,
                        (
                            b"set_editing_model"
                            | b"custom_font_focus"
                            | b"set_font_ligatures"
                            | b"adjust_font_size"
                            | b"set_apple_intelligence"
                            | b"set_gateway_expanded",
                            r,
                        ) if r > 1 => return None,
                        (b"set_font_size", r) if r > 255 => return None,
                        (b"set_ai_plugin_selected", _) => return None,
                        _ => {}
                    }
                }
                SURFACE_REMOTE_CONVERSATION if action_id == b"activate_remote" && row_id == 0 => {}
                SURFACE_EXTENSION_CARD_FOCUS
                    if matches!(
                        action_id.as_slice(),
                        b"enter" | b"leave" | b"rail_enter" | b"rail_leave"
                    ) && row_id == 0 => {}
                _ => return None,
            }
            GuiAction::SurfaceAction {
                surface_id,
                offer,
                action_id,
                row_id,
            }
        }
        // surface_action_payload: u8s[0] surface_id (0..=5, 7, 128..=131, or 192..=195), u64s[0] offer, bytes[0] action_id, u64s[1] row_id, u64s[2] aux_id, bytes[1] payload.
        op::GUI_ACTION_SURFACE_ACTION_PAYLOAD => {
            let surface_id = s.u8s[0];
            let offer = s.u64s[0];
            let action_id = s.bytes(0);
            let row_id = s.u64s[1];
            let aux_id = s.u64s[2];
            let payload = s.bytes(1);
            let valid_surface = StructuredListSurface::from_wire(surface_id).is_some()
                || PopoverCardSurface::from_wire(surface_id).is_some()
                || matches!(
                    surface_id,
                    SURFACE_EMPTY_STATE
                        | SURFACE_NEW_PROJECT_MODAL
                        | SURFACE_ONBOARDING
                        | SURFACE_MESSAGE_IMAGES
                );
            if !valid_surface
                || offer == 0
                || action_id.is_empty()
                || action_id.len() > 255
                || payload.len() > u16::MAX as usize
            {
                return None;
            }
            match surface_id {
                3 => return None,
                8 if matches!(
                    action_id.as_slice(),
                    b"filter_offer" | b"finish_filter" | b"clear_filter"
                ) =>
                {
                    return None;
                }
                8 if action_id == b"set_query"
                    && (row_id != 0 || aux_id != 0 || std::str::from_utf8(&payload).is_err()) =>
                {
                    return None;
                }
                2 => match action_id.as_slice() {
                    b"set_query" if row_id != 0 || aux_id != 0 => return None,
                    b"scroll_away"
                        if row_id == 0
                            || aux_id == 0
                            || aux_id > u32::MAX as u64
                            || !payload.is_empty() =>
                    {
                        return None;
                    }
                    b"observe_viewport"
                        if row_id == 0 || aux_id > u32::MAX as u64 || !payload.is_empty() =>
                    {
                        return None;
                    }
                    _ => {}
                },
                SURFACE_EMPTY_STATE => {
                    if offer != SINGLETON_OFFER {
                        return None;
                    }
                    match action_id.as_slice() {
                        b"composer_change" if row_id != 0 || aux_id != 0 => return None,
                        b"activate_item" => {
                            let suffix = payload
                                .strip_prefix(b"action-")
                                .or_else(|| payload.strip_prefix(b"task-"));
                            if row_id != 0
                                || aux_id != 0
                                || payload.len() > 255
                                || suffix.is_none_or(|id| {
                                    id.is_empty() || std::str::from_utf8(id).is_err()
                                })
                            {
                                return None;
                            }
                        }
                        _ => {}
                    }
                }
                SURFACE_NEW_PROJECT_MODAL => {
                    if offer != SINGLETON_OFFER
                        || (action_id == b"change" && (row_id != 0 || aux_id != 0))
                    {
                        return None;
                    }
                }
                SURFACE_ONBOARDING => {
                    if offer != SINGLETON_OFFER {
                        return None;
                    }
                    match action_id.as_slice() {
                        b"select_step"
                            if row_id != 0
                                || aux_id != 0
                                || payload.is_empty()
                                || payload.len() > 255 =>
                        {
                            return None;
                        }
                        b"set_ai_plugin_selected"
                            if row_id > 1
                                || aux_id != 0
                                || payload.is_empty()
                                || payload.len() > 255
                                || std::str::from_utf8(&payload).is_err() =>
                        {
                            return None;
                        }
                        b"adjust_font_size"
                        | b"set_apple_intelligence"
                        | b"set_gateway_expanded"
                        | b"retry_failed"
                        | b"open_home" => return None,
                        b"set_theme"
                        | b"set_font_family"
                        | b"custom_font_change"
                        | b"set_available_fonts"
                            if row_id != 0 || aux_id != 0 =>
                        {
                            return None;
                        }
                        _ => {}
                    }
                }
                SURFACE_MESSAGE_IMAGES => {
                    if offer != SINGLETON_OFFER {
                        return None;
                    }
                    if action_id == b"open_image"
                        && (row_id == 0 || aux_id > 1 || payload.is_empty())
                    {
                        return None;
                    }
                }
                _ => {}
            }
            GuiAction::SurfaceActionPayload {
                surface_id,
                offer,
                action_id,
                row_id,
                aux_id,
                payload,
            }
        }
        // task_review_action: u16s[0] window, u64s[0] generation; kind 0 a field press (u64s[1] offer, u32s[0] line, u16s[1] field), 1 keep, 2 reject, 3 keep all, 5 diff (each u64s[1] offer), 4 fit (u16s[1] columns, u16s[2] rows).
        op::GUI_ACTION_TASK_REVIEW_ACTION => GuiAction::TaskReviewAction {
            window_id: s.u16s[0],
            generation: s.u64s[0],
            command: match s.kind {
                0 => TaskReviewCommand::Press {
                    offer: s.u64s[1],
                    line: s.u32s[0],
                    field_index: s.u16s[1],
                },
                1 => review_decision(s, TaskReviewDecision::Keep),
                2 => review_decision(s, TaskReviewDecision::Reject),
                3 => review_decision(s, TaskReviewDecision::KeepAll),
                5 => review_decision(s, TaskReviewDecision::Diff),
                4 => TaskReviewCommand::Fit {
                    columns: s.u16s[1],
                    rows: s.u16s[2],
                },
                _ => return None,
            },
        },
        // space_leader_gesture: kind 0 begin, 1 tap, 2 repeat initial, 3 repeat next, 4 chord (u32s[0] codepoint, u8s[0] modifiers), 5 cancel.
        op::GUI_ACTION_SPACE_LEADER_GESTURE => GuiAction::SpaceLeaderGesture(match s.kind {
            0 => SpaceLeaderGesture::Begin,
            1 => SpaceLeaderGesture::Tap,
            2 => SpaceLeaderGesture::RepeatInitial,
            3 => SpaceLeaderGesture::RepeatNext,
            4 => SpaceLeaderGesture::Chord {
                codepoint: s.char(0)?,
                modifiers: s.u8s[0],
            },
            5 => SpaceLeaderGesture::Cancel,
            _ => return None,
        }),
        // text_commit: kind 0 ordered (bytes[0] text) or 1 a document composition (u16s[0] window, u64s[0] presentation, bytes[0] text).
        op::GUI_ACTION_TEXT_COMMIT => GuiAction::TextCommit(match s.kind {
            0 => TextCommit::Ordered { text: s.bytes(0) },
            1 => TextCommit::DocumentComposition {
                window_id: s.u16s[0],
                presentation_id: s.u64s[0],
                text: s.bytes(0),
            },
            _ => return None,
        }),
        // drop_files: u32s[2] drop id; kind 0 a text position, 1 the transcript, 2 the Home offer (u64s[0]); list paths.
        op::GUI_ACTION_DROP_FILES => GuiAction::DropFiles {
            drop_id: s.u32s[2],
            target: match s.kind {
                0 => DropTarget::Text(s.text_position()),
                1 => DropTarget::Transcript,
                2 if s.u64s[0] != 0 => DropTarget::Home(s.u64s[0]),
                _ => return None,
            },
            paths: s.list(),
        },
        // drop_image_data: u32s[2] drop id; kind 0 a text position, 1 the transcript, 2 the Home offer (u64s[0]); bytes[0] media type, bytes[1] suggested name, bytes[2] source label, bytes[3] raw image bytes (1..=25 MiB).
        op::GUI_ACTION_DROP_IMAGE_DATA => {
            let media_type = s.bytes(0);
            let suggested_name = s.bytes(1);
            let source_label = s.bytes(2);
            let data = s.bytes(3);
            if data.is_empty()
                || data.len() > MAX_DROP_IMAGE_BYTES
                || media_type.len() > u16::MAX as usize
                || suggested_name.len() > u16::MAX as usize
                || source_label.len() > u16::MAX as usize
            {
                return None;
            }
            GuiAction::DropImageData {
                drop_id: s.u32s[2],
                target: match s.kind {
                    0 => DropTarget::Text(s.text_position()),
                    1 => DropTarget::Transcript,
                    2 if s.u64s[0] != 0 => DropTarget::Home(s.u64s[0]),
                    _ => return None,
                },
                media_type,
                suggested_name,
                source_label,
                data,
            }
        }
        // inline_object_action: u32s[2] object; kind 0 open, 1 remove, 2 act menu, 3 move (the text position).
        op::GUI_ACTION_INLINE_OBJECT_ACTION => GuiAction::InlineObjectAction {
            object_id: s.u32s[2],
            operation: match s.kind {
                0 => InlineObjectOperation::Open,
                1 => InlineObjectOperation::Remove,
                2 => InlineObjectOperation::Menu,
                3 => InlineObjectOperation::Move(s.text_position()),
                _ => return None,
            },
        },
        _ => return None,
    };
    Some(action)
}

fn review_decision(s: &OutboundSlots<'_>, decision: TaskReviewDecision) -> TaskReviewCommand {
    TaskReviewCommand::Decision {
        offer: s.u64s[1],
        decision,
    }
}

/// agent_queue_action: kind the queue action (0 select, 1 remove, 2 paste after, 3 paste before, 4 edit, 5 close, 6 composer, 7 send now), u32s[0] workspace, bytes[0] record; the row in u64s[0] (id) and u64s[1] (revision), the removed row in u64s[2] and u64s[3], each zero when absent.
fn queue_action(s: &OutboundSlots<'_>) -> Option<AgentQueueAction> {
    let workspace_id = s.u32s[0];
    let record_id = s.bytes(0);
    let row = s.queue_row(0);
    let removed = s.queue_row(2);
    let action = match s.kind {
        0 => AgentQueueAction::Select {
            workspace_id,
            record_id,
            row: row?,
        },
        1 => AgentQueueAction::Remove {
            workspace_id,
            record_id,
            row: row?,
        },
        2 => AgentQueueAction::PasteAfter {
            workspace_id,
            record_id,
            beside: row,
            removed: removed?,
        },
        3 => AgentQueueAction::PasteBefore {
            workspace_id,
            record_id,
            beside: row,
            removed: removed?,
        },
        4 => AgentQueueAction::Edit {
            workspace_id,
            record_id,
            row: row?,
        },
        5 => AgentQueueAction::Close {
            workspace_id,
            record_id,
        },
        6 => AgentQueueAction::Composer {
            workspace_id,
            record_id,
        },
        7 => AgentQueueAction::SendNow {
            workspace_id,
            record_id,
            row: row?,
        },
        _ => return None,
    };
    Some(action)
}

/// subagent_peek_action: kind the peek action (0 started, 1 sibling, 2 brief, 3 compose, 4 submit, 5 close, 6 inspect, 7 started from a key, 8 insert text), u16s[0] window, bytes[0] displayed, bytes[1] target (or the inserted text), u32s[0] row and u32s[1] column for compose.
fn peek_action(s: &OutboundSlots<'_>) -> Option<SubagentPeekAction> {
    let window_id = s.u16s[0];
    let displayed = s.bytes(0);
    let target = s.bytes(1);
    let action = match s.kind {
        0 => SubagentPeekAction::Started { window_id, target },
        1 => SubagentPeekAction::Sibling {
            window_id,
            displayed,
            target,
        },
        2 => SubagentPeekAction::Brief {
            window_id,
            displayed,
        },
        3 => SubagentPeekAction::Compose {
            window_id,
            displayed,
            row: s.u32s[0],
            column: s.u32s[1],
        },
        4 => SubagentPeekAction::Submit {
            window_id,
            displayed,
        },
        5 => SubagentPeekAction::Close {
            window_id,
            displayed,
        },
        6 => SubagentPeekAction::Inspect {
            window_id,
            displayed,
        },
        7 => SubagentPeekAction::StartedKey {
            window_id,
            displayed,
            target,
        },
        8 => SubagentPeekAction::InsertText {
            window_id,
            displayed,
            text: target,
        },
        _ => return None,
    };
    Some(action)
}

fn parse_prompt_proportional_metrics(bytes: &[u8]) -> Option<PromptProportionalMetrics> {
    if bytes.len() != PromptProportionalMetrics::ENCODED_LEN {
        return None;
    }
    let read_nonzero_u16 = |offset: usize| -> Option<u16> {
        let value = u16::from_be_bytes([bytes[offset], bytes[offset + 1]]);
        (value > 0).then_some(value)
    };
    let width_dpt = read_nonzero_u16(0)?;
    let fallback_narrow_dpt = read_nonzero_u16(2)?;
    let fallback_wide_dpt = read_nonzero_u16(4)?;
    let mut ascii_advances = [0u16; 95];
    for (i, slot) in ascii_advances.iter_mut().enumerate() {
        *slot = read_nonzero_u16(6 + i * 2)?;
    }
    Some(PromptProportionalMetrics {
        width_dpt,
        fallback_narrow_dpt,
        fallback_wide_dpt,
        ascii_advances,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use minga_wire::outbound::encode_outbound;

    fn encoded(slots: &OutboundSlots<'_>) -> Vec<u8> {
        let message = build(slots).expect("the slots name a message");
        let mut out = Vec::new();
        encode_outbound(&message, &mut out).expect("the message fits its wire format");
        out
    }

    #[test]
    fn ready_carries_the_macos_capabilities_the_build_version_and_the_text_inset() {
        let slots = OutboundSlots {
            opcode: op::READY,
            u16s: [120, 40, 0, 0],
            flags: [true, false, false],
            u8s: [3, 0, 0, 0],
            ..OutboundSlots::default()
        };
        let bytes = encoded(&slots);
        assert_eq!(bytes.len(), 30);
        assert_eq!(&bytes[..5], &[op::READY, 0, 120, 0, 40]);
        assert_eq!(&bytes[27..29], &op::PROTOCOL_VERSION.to_be_bytes());
        assert_eq!(bytes[29], 3);

        let epoch_slots = OutboundSlots {
            opcode: op::READY,
            u16s: [120, 40, 0, 0],
            flags: [true, true, false],
            u8s: [3, 0, 0, 0],
            u32s: [77, 0, 0, 0, 0, 0],
            ..OutboundSlots::default()
        };
        let epoch_bytes = encoded(&epoch_slots);
        assert_eq!(epoch_bytes.len(), 34);
        assert_eq!(&epoch_bytes[..30], &bytes[..30]);
        assert_eq!(&epoch_bytes[30..34], &77u32.to_be_bytes());
    }

    #[test]
    fn a_scroll_batch_writes_its_authoritative_token_and_content_epoch() {
        let slots = OutboundSlots {
            opcode: op::SCROLL_BATCH,
            kind: 1,
            i32s: [-2, 0],
            u16s: [7, 0, 0, 0],
            u32s: [1, 0, 0, 9, 0, 0],
            u64s: [0, 3, 0, 0],
            ..OutboundSlots::default()
        };
        let bytes = encoded(&slots);
        assert_eq!(bytes.len(), 41);
        assert_eq!(&bytes[25..33], &3u64.to_be_bytes());
        assert_eq!(&bytes[bytes.len() - 4..], &9u32.to_be_bytes());
    }

    #[test]
    fn a_value_outside_a_closed_vocabulary_builds_nothing() {
        let bad_direction = OutboundSlots {
            opcode: op::SCROLL_BATCH,
            kind: 2,
            ..OutboundSlots::default()
        };
        assert!(build(&bad_direction).is_none());
        let surrogate = OutboundSlots {
            opcode: op::KEY_PRESS,
            u32s: [0xD800, 0, 0, 0, 0, 0],
            ..OutboundSlots::default()
        };
        assert!(build(&surrogate).is_none());
        let short_identity = OutboundSlots {
            opcode: op::GUI_ACTION,
            action: op::GUI_ACTION_AGENT_NOTIFICATION_OPEN,
            bytes: [&[1, 2, 3], &[], &[], &[]],
            ..OutboundSlots::default()
        };
        assert!(build(&short_identity).is_none());
        let unknown_opcode = OutboundSlots {
            opcode: 0xEE,
            ..OutboundSlots::default()
        };
        assert!(build(&unknown_opcode).is_none());
    }

    #[test]
    fn every_semantic_activation_round_trips_through_its_surface_and_intent() {
        for surface in 0..=8u8 {
            for intent in 0..=9u8 {
                if let Some(activation) = semantic_activation(surface, intent) {
                    let message = Outbound::GuiAction(GuiAction::SemanticItemActivate {
                        activation,
                        generation: 1,
                        item_id: vec![],
                    });
                    let mut out = Vec::new();
                    encode_outbound(&message, &mut out).unwrap();
                    assert_eq!((out[2], out[3]), (surface, intent));
                }
            }
        }
    }

    #[test]
    fn agent_prompt_fit_encodes_monospaced_and_proportional_and_rejects_invalid_metrics() {
        let mono = OutboundSlots {
            opcode: op::GUI_ACTION,
            action: op::GUI_ACTION_AGENT_PROMPT_FIT,
            u16s: [65_534, 80, 12, 0],
            u64s: [3, 0, 0, 0],
            ..OutboundSlots::default()
        };
        let mono_bytes = encoded(&mono);
        // opcode(1) + action(1) + window(2) + generation(8) + columns(2) + max_rows(2)
        assert_eq!(mono_bytes.len(), 16);

        let mut metrics_bytes = Vec::with_capacity(PromptProportionalMetrics::ENCODED_LEN);
        metrics_bytes.extend_from_slice(&7260u16.to_be_bytes());
        metrics_bytes.extend_from_slice(&88u16.to_be_bytes());
        metrics_bytes.extend_from_slice(&135u16.to_be_bytes());
        for i in 0..95u16 {
            metrics_bytes.extend_from_slice(&(30 + i).to_be_bytes());
        }
        let prop = OutboundSlots {
            opcode: op::GUI_ACTION,
            action: op::GUI_ACTION_AGENT_PROMPT_FIT,
            u16s: [65_534, 93, 8, 0],
            u64s: [9, 0, 0, 0],
            bytes: [&metrics_bytes, &[], &[], &[]],
            ..OutboundSlots::default()
        };
        let prop_bytes = encoded(&prop);
        assert_eq!(
            prop_bytes.len(),
            16 + 1 + PromptProportionalMetrics::ENCODED_LEN
        );
        assert_eq!(prop_bytes[16], 1);
        assert_eq!(&prop_bytes[17..19], &7260u16.to_be_bytes());
        assert_eq!(&prop_bytes[23..25], &30u16.to_be_bytes());
        assert_eq!(&prop_bytes[prop_bytes.len() - 2..], &124u16.to_be_bytes());

        let truncated = OutboundSlots {
            opcode: op::GUI_ACTION,
            action: op::GUI_ACTION_AGENT_PROMPT_FIT,
            bytes: [&metrics_bytes[..10], &[], &[], &[]],
            ..OutboundSlots::default()
        };
        assert!(build(&truncated).is_none());

        let mut zero_advance = metrics_bytes;
        zero_advance[6] = 0;
        zero_advance[7] = 0;
        let zeroed = OutboundSlots {
            opcode: op::GUI_ACTION,
            action: op::GUI_ACTION_AGENT_PROMPT_FIT,
            bytes: [&zero_advance, &[], &[], &[]],
            ..OutboundSlots::default()
        };
        assert!(build(&zeroed).is_none());
    }

    #[test]
    fn a_promised_home_drop_addresses_the_same_offer_at_reservation_and_resolution() {
        let drop_id = 23;
        let offer = 0x1_0000_0001;
        let action = b"composer_image_promise";
        let reservation = OutboundSlots {
            opcode: op::GUI_ACTION,
            action: op::GUI_ACTION_SURFACE_ACTION_PAYLOAD,
            u8s: [SURFACE_EMPTY_STATE, 0, 0, 0],
            u64s: [SINGLETON_OFFER, u64::from(drop_id), offer, 0],
            bytes: [action, &[], &[], &[]],
            ..OutboundSlots::default()
        };
        let mut expected = vec![
            op::GUI_ACTION,
            op::GUI_ACTION_SURFACE_ACTION_PAYLOAD,
            SURFACE_EMPTY_STATE,
        ];
        expected.extend_from_slice(&SINGLETON_OFFER.to_be_bytes());
        expected.push(u8::try_from(action.len()).unwrap());
        expected.extend_from_slice(action);
        expected.extend_from_slice(&u64::from(drop_id).to_be_bytes());
        expected.extend_from_slice(&offer.to_be_bytes());
        expected.extend_from_slice(&[0, 0]);
        assert_eq!(encoded(&reservation), expected);

        let resolution = OutboundSlots {
            opcode: op::GUI_ACTION,
            action: op::GUI_ACTION_DROP_FILES,
            kind: 2,
            u32s: [0, 0, drop_id, 0, 0, 0],
            u64s: [offer, 0, 0, 0],
            list: vec![b"/shot.png"],
            ..OutboundSlots::default()
        };
        let mut expected = vec![op::GUI_ACTION, op::GUI_ACTION_DROP_FILES];
        expected.extend_from_slice(&drop_id.to_be_bytes());
        expected.push(2);
        expected.extend_from_slice(&offer.to_be_bytes());
        expected.extend_from_slice(b"\x00\x01\x00\x09/shot.png");
        assert_eq!(encoded(&resolution), expected);
    }

    #[test]
    fn singleton_surface_actions_require_offer_one() {
        let unit = |surface_id: u8, offer: u64, action_id: &'static [u8]| OutboundSlots {
            opcode: op::GUI_ACTION,
            action: op::GUI_ACTION_SURFACE_ACTION,
            u8s: [surface_id, 0, 0, 0],
            u64s: [offer, 0, 0, 0],
            bytes: [action_id, &[], &[], &[]],
            ..OutboundSlots::default()
        };
        let with_payload =
            |surface_id: u8, offer: u64, action_id: &'static [u8], payload: &'static [u8]| {
                OutboundSlots {
                    opcode: op::GUI_ACTION,
                    action: op::GUI_ACTION_SURFACE_ACTION_PAYLOAD,
                    u8s: [surface_id, 0, 0, 0],
                    u64s: [offer, 0, 0, 0],
                    bytes: [action_id, payload, &[], &[]],
                    ..OutboundSlots::default()
                }
            };

        for (surface_id, unit_action, payload_action, payload) in [
            (
                SURFACE_EMPTY_STATE,
                &b"composer_submit"[..],
                &b"composer_change"[..],
                &b"hi"[..],
            ),
            (
                SURFACE_NEW_PROJECT_MODAL,
                &b"submit"[..],
                &b"change"[..],
                &b"~/code/app"[..],
            ),
            (
                SURFACE_ONBOARDING,
                &b"next"[..],
                &b"select_step"[..],
                &b"keys"[..],
            ),
        ] {
            assert!(build(&unit(surface_id, SINGLETON_OFFER, unit_action)).is_some());
            assert!(
                build(&with_payload(
                    surface_id,
                    SINGLETON_OFFER,
                    payload_action,
                    payload
                ))
                .is_some()
            );
            assert!(build(&unit(surface_id, 0, unit_action)).is_none());
            assert!(build(&unit(surface_id, 2, unit_action)).is_none());
            assert!(build(&with_payload(surface_id, 0, payload_action, payload)).is_none());
            assert!(build(&with_payload(surface_id, 2, payload_action, payload)).is_none());
        }

        assert!(build(&unit(0, 2, b"close")).is_some());
        assert!(build(&unit(128, 2, b"close")).is_some());
        assert!(build(&with_payload(2, 2, b"set_query", b"warn")).is_some());
    }

    #[test]
    fn surface_action_payload_rejects_retired_git_status_id_6_and_accepts_7() {
        let with_payload = |surface_id: u8| OutboundSlots {
            opcode: op::GUI_ACTION,
            action: op::GUI_ACTION_SURFACE_ACTION_PAYLOAD,
            u8s: [surface_id, 0, 0, 0],
            u64s: [9, 0, 0, 0],
            bytes: [b"commit", b"fix", &[], &[]],
            ..OutboundSlots::default()
        };
        assert!(build(&with_payload(6)).is_none());
        assert!(build(&with_payload(7)).is_some());
    }

    #[test]
    fn drop_image_data_encodes_targets_and_enforces_size_bounds() {
        let png = b"\x89PNG\r\n\x1a\n\x00\x00\x00\r";
        let text_slots = OutboundSlots {
            opcode: op::GUI_ACTION,
            action: op::GUI_ACTION_DROP_IMAGE_DATA,
            kind: 0,
            u16s: [3, 0, 0, 0],
            u32s: [10, 12, 1, 0, 0, 0],
            u64s: [9, 11, 0, 0],
            bytes: [b"image/png", "shot λ.png".as_bytes(), b"Firefox", png],
            ..OutboundSlots::default()
        };
        let bytes = encoded(&text_slots);
        assert_eq!(
            &bytes[..2],
            &[op::GUI_ACTION, op::GUI_ACTION_DROP_IMAGE_DATA]
        );

        let transcript_slots = OutboundSlots {
            opcode: op::GUI_ACTION,
            action: op::GUI_ACTION_DROP_IMAGE_DATA,
            kind: 1,
            u32s: [0, 0, 7, 0, 0, 0],
            bytes: [b"", b"", b"", png],
            ..OutboundSlots::default()
        };
        assert!(build(&transcript_slots).is_some());

        let home_slots = OutboundSlots {
            opcode: op::GUI_ACTION,
            action: op::GUI_ACTION_DROP_IMAGE_DATA,
            kind: 2,
            u32s: [0, 0, 4, 0, 0, 0],
            u64s: [91, 0, 0, 0],
            bytes: [b"image/webp", b"clip.webp", b"Safari", png],
            ..OutboundSlots::default()
        };
        assert!(build(&home_slots).is_some());

        let zero_home = OutboundSlots {
            u64s: [0, 0, 0, 0],
            ..home_slots.clone()
        };
        assert!(build(&zero_home).is_none());

        let empty_data = OutboundSlots {
            bytes: [b"image/png", b"a.png", b"", b""],
            ..transcript_slots.clone()
        };
        assert!(build(&empty_data).is_none());

        let six_mb = vec![0x55u8; 6 * 1024 * 1024];
        let large_ok = OutboundSlots {
            bytes: [b"image/png", b"retina.png", b"Preview", &six_mb],
            ..transcript_slots.clone()
        };
        assert!(build(&large_ok).is_some());

        let oversized = vec![0u8; MAX_DROP_IMAGE_BYTES + 1];
        let too_big = OutboundSlots {
            bytes: [b"image/png", b"big.png", b"", &oversized],
            ..transcript_slots
        };
        assert!(build(&too_big).is_none());
    }
}
