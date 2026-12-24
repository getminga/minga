//! Builds an `Outbound` from one `frontend_to_beam.json` fixture's `expected` values and encodes it, so `golden_tests` can compare the bytes with the ones the BEAM's decoder read.
//!
//! The fixtures key every field by the protocol's name in Go PascalCase, write integers as JSON numbers, text as a JSON string or `{"base64": ...}` when it is not UTF-8, and leave out an optional field that was not sent. A fixture this module cannot read panics with its name, because the fixtures and this converter must agree exactly.

use std::num::NonZeroU64;

use super::*;
use crate::test_support::{Json, base64_decode};

/// The bytes this crate writes for one outbound fixture, or `None` when the fixture names a message this crate has no type for.
pub(crate) fn encode_fixture(fixture: &Json) -> Option<Vec<u8>> {
    let message = build(fixture)?;
    let mut out = Vec::new();
    match encode_outbound(&message, &mut out) {
        Ok(()) => Some(out),
        Err(e) => panic!("fixture {}: encoder refused: {e}", name_of(fixture)),
    }
}

fn name_of(fixture: &Json) -> String {
    match fixture.get("name").and_then(Json::as_str) {
        Some(name) => name.to_string(),
        None => "<unnamed>".to_string(),
    }
}

fn field<'a>(v: &'a Json, key: &str) -> &'a Json {
    match v.get(key) {
        Some(found) => found,
        None => panic!("expected values have no {key}: {v:?}"),
    }
}

fn uint(v: &Json, key: &str) -> u64 {
    match field(v, key).as_u64() {
        Some(n) => n,
        None => panic!("{key} is not an unsigned integer: {v:?}"),
    }
}

fn u8_of(v: &Json, key: &str) -> u8 {
    u8::try_from(uint(v, key)).unwrap_or_else(|_| panic!("{key} does not fit u8"))
}

fn optional_u8(v: &Json, key: &str) -> Option<u8> {
    v.get(key).map(|_| u8_of(v, key))
}

fn u16_of(v: &Json, key: &str) -> u16 {
    u16::try_from(uint(v, key)).unwrap_or_else(|_| panic!("{key} does not fit u16"))
}

fn u32_of(v: &Json, key: &str) -> u32 {
    u32::try_from(uint(v, key)).unwrap_or_else(|_| panic!("{key} does not fit u32"))
}

fn u64_of(v: &Json, key: &str) -> u64 {
    uint(v, key)
}

fn signed(v: &Json, key: &str) -> i64 {
    match field(v, key) {
        Json::Number(text) => match text.parse::<i64>() {
            Ok(n) => n,
            Err(_) => panic!("{key} is not a signed integer: {text}"),
        },
        other => panic!("{key} is not a number: {other:?}"),
    }
}

fn i8_of(v: &Json, key: &str) -> i8 {
    i8::try_from(signed(v, key)).unwrap_or_else(|_| panic!("{key} does not fit i8"))
}

fn i16_of(v: &Json, key: &str) -> i16 {
    i16::try_from(signed(v, key)).unwrap_or_else(|_| panic!("{key} does not fit i16"))
}

fn i32_of(v: &Json, key: &str) -> i32 {
    i32::try_from(signed(v, key)).unwrap_or_else(|_| panic!("{key} does not fit i32"))
}

fn float(v: &Json, key: &str) -> f64 {
    match field(v, key) {
        Json::Number(text) => match text.parse::<f64>() {
            Ok(n) => n,
            Err(_) => panic!("{key} is not a float: {text}"),
        },
        other => panic!("{key} is not a number: {other:?}"),
    }
}

fn flag(v: &Json, key: &str) -> bool {
    match uint(v, key) {
        0 => false,
        1 => true,
        other => panic!("{key} is not a flag: {other}"),
    }
}

fn bytes_of(value: &Json, key: &str) -> Vec<u8> {
    match value {
        Json::String(text) => text.as_bytes().to_vec(),
        Json::Object(_) => match value.get("base64").and_then(Json::as_str) {
            Some(encoded) => base64_decode(encoded).unwrap_or_else(|e| panic!("{key}: {e}")),
            None => panic!("{key} is an object without base64: {value:?}"),
        },
        other => panic!("{key} is not text: {other:?}"),
    }
}

fn bytes(v: &Json, key: &str) -> Vec<u8> {
    bytes_of(field(v, key), key)
}

fn byte_array(v: &Json, key: &str) -> [u8; 16] {
    match <[u8; 16]>::try_from(bytes(v, key)) {
        Ok(array) => array,
        Err(_) => panic!("{key} is not 16 bytes"),
    }
}

fn byte_list(v: &Json, key: &str) -> Vec<Vec<u8>> {
    let items = match field(v, key) {
        Json::Array(items) => items.as_slice(),
        Json::Null => &[],
        other => panic!("{key} is not a list: {other:?}"),
    };
    let mut list = Vec::new();
    let mut index = 0;
    while index < items.len() {
        list.push(bytes_of(&items[index], key));
        index += 1;
    }
    list
}

fn capabilities(v: &Json) -> Capabilities {
    let caps = field(v, "Capabilities");
    let v3 = match uint(v, "CapsVersion") {
        2 => None,
        3 => Some(CapabilitiesV3 {
            platform: u8_of(caps, "Platform"),
            presentation_boundary: u8_of(caps, "PresentationBoundary"),
            focus_evidence: u8_of(caps, "FocusEvidence"),
        }),
        other => panic!("unknown CapsVersion {other}"),
    };
    Capabilities {
        frontend_type: u8_of(caps, "FrontendType"),
        color_depth: u8_of(caps, "ColorDepth"),
        unicode_width: u8_of(caps, "UnicodeWidth"),
        image_support: u8_of(caps, "ImageSupport"),
        float_support: u8_of(caps, "FloatSupport"),
        text_rendering: u8_of(caps, "TextRendering"),
        semantic_ui: u8_of(caps, "SemanticUi"),
        resource_policy_version: u8_of(caps, "ResourcePolicyVersion"),
        max_frame_bytes: u32_of(caps, "MaxFrameBytes"),
        max_frame_commands: u32_of(caps, "MaxFrameCommands"),
        max_window_rows: u32_of(caps, "MaxWindowRows"),
        v3,
    }
}

fn codepoint(v: &Json) -> char {
    match char::from_u32(u32_of(v, "Codepoint")) {
        Some(c) => c,
        None => panic!("Codepoint is not a char: {v:?}"),
    }
}

fn text_position(v: &Json) -> TextPosition {
    TextPosition {
        window_id: u16_of(v, "WindowID"),
        presentation_id: uint(v, "PresentationID"),
        row_index: u32_of(v, "RowIndex"),
        row_id: uint(v, "RowID"),
        utf16_offset: u32_of(v, "Utf16Offset"),
    }
}

fn git_file(v: &Json) -> GitFileRef {
    GitFileRef {
        panel_id: uint(v, "PanelID"),
        path: bytes(v, "Path"),
        section: match uint(v, "Section") {
            0 => GitSection::Staged,
            1 => GitSection::Changes,
            2 => GitSection::Untracked,
            3 => GitSection::Conflicts,
            other => panic!("unknown git Section {other}"),
        },
    }
}

fn build(fixture: &Json) -> Option<Outbound> {
    let message = fixture.get("message").and_then(Json::as_str)?;
    let v = fixture.get("expected")?;
    let built = match message {
        "key_press" => Outbound::KeyPress(KeyPress {
            codepoint: codepoint(v),
            modifiers: u8_of(v, "Modifiers"),
            seq: u32_of(v, "Seq"),
            offer: match v.get("Offer") {
                Some(_) => NonZeroU64::new(uint(v, "Offer")),
                None => None,
            },
        }),
        "resize" => Outbound::Resize(Resize {
            width: u16_of(v, "Width"),
            height: u16_of(v, "Height"),
            text_inset: optional_u8(v, "TextInset"),
        }),
        "ready" => Outbound::Ready(Ready {
            width: u16_of(v, "Width"),
            height: u16_of(v, "Height"),
            body: match (
                v.get("Capabilities"),
                v.get("ProtocolVersion"),
                v.get("ConnEpoch"),
            ) {
                (None, None, None) => ReadyBody::Short,
                (Some(_), None, None) => ReadyBody::Unversioned(capabilities(v)),
                (Some(_), Some(_), None) => ReadyBody::Versioned {
                    capabilities: capabilities(v),
                    protocol_version: u16_of(v, "ProtocolVersion"),
                    text_inset: optional_u8(v, "TextInset"),
                },
                (Some(_), Some(_), Some(_)) => ReadyBody::VersionedWithEpoch {
                    capabilities: capabilities(v),
                    protocol_version: u16_of(v, "ProtocolVersion"),
                    text_inset: v.get("TextInset").map_or(0, |_| u8_of(v, "TextInset")),
                    conn_epoch: u32_of(v, "ConnEpoch"),
                },
                _ => panic!("invalid ready fixture fields: {v:?}"),
            },
        }),
        "mouse_event" => Outbound::MouseEvent(MouseEvent {
            row: i16_of(v, "Row"),
            col: i16_of(v, "Col"),
            button: u8_of(v, "Button"),
            modifiers: u8_of(v, "Modifiers"),
            event_type: u8_of(v, "EventType"),
            click_count: u8_of(v, "ClickCount"),
        }),
        "capabilities_updated" => Outbound::CapabilitiesUpdated(CapabilitiesUpdated {
            capabilities: capabilities(v),
        }),
        "paste_event" => Outbound::PasteEvent(PasteEvent {
            text: bytes(v, "Text"),
        }),
        "gui_action" => {
            let action = fixture.get("action").and_then(Json::as_str)?;
            Outbound::GuiAction(build_action(action, v)?)
        }
        "request_keyframe" => Outbound::RequestKeyframe(RequestKeyframe {
            last_good_frame_seq: u32_of(v, "LastGoodFrameSeq"),
            failed_generation: u32_of(v, "FailedGeneration"),
        }),
        "scroll_batch" => Outbound::ScrollBatch(ScrollBatch {
            window_id: u16_of(v, "WindowID"),
            flags: u8_of(v, "Flags"),
            delta_rows: i16_of(v, "DeltaRows"),
            direction: match uint(v, "Direction") {
                0 => ScrollDirection::Down,
                1 => ScrollDirection::Up,
                other => panic!("unknown scroll Direction {other}"),
            },
            seq: u32_of(v, "Seq"),
            anchor_line: u32_of(v, "AnchorLine"),
            anchor_offset: u16_of(v, "AnchorOffset"),
            buffer_sequence: u64_of(v, "BufferSequence"),
            authoritative_scroll_seq: u64_of(v, "AuthoritativeScrollSeq"),
            fold_generation: u32_of(v, "FoldGeneration"),
            content_epoch: u32_of(v, "ContentEpoch"),
        }),
        "frame_applied" => Outbound::FrameApplied(FrameApplied {
            generation: u32_of(v, "Generation"),
            frame_seq: u32_of(v, "FrameSeq"),
        }),
        "frame_rejected" => Outbound::FrameRejected(FrameRejected {
            generation: u32_of(v, "Generation"),
            frame_seq: u32_of(v, "FrameSeq"),
            last_applied_frame_seq: u32_of(v, "LastAppliedFrameSeq"),
            reason: u8_of(v, "Reason"),
            disposition: u8_of(v, "Disposition"),
        }),
        "window_ref_miss" => Outbound::WindowRefMiss(WindowRefMiss {
            generation: u32_of(v, "Generation"),
            frame_seq: u32_of(v, "FrameSeq"),
            last_applied_frame_seq: u32_of(v, "LastAppliedFrameSeq"),
            window_id: u16_of(v, "WindowID"),
        }),
        "application_quit_request" => Outbound::ApplicationQuitRequest(ApplicationQuitRequest {
            request_id: u32_of(v, "RequestID"),
        }),
        "application_quit_decision" => Outbound::ApplicationQuitDecision(ApplicationQuitDecision {
            request_id: u32_of(v, "RequestID"),
            decision: match uint(v, "Decision") {
                0 => QuitDecision::Save,
                1 => QuitDecision::Discard,
                2 => QuitDecision::Cancel,
                other => panic!("unknown quit Decision {other}"),
            },
        }),
        "operation_native_result" => Outbound::OperationNativeResult(OperationNativeResult {
            operation_id: uint(v, "OperationID"),
            target_token: uint(v, "TargetToken"),
            generation: u32_of(v, "Generation"),
            frame_seq: u32_of(v, "FrameSeq"),
            window_id: u16_of(v, "WindowID"),
            outcome: match uint(v, "Outcome") {
                0 => NativeOutcome::Ready,
                1 => NativeOutcome::PresentationFailed,
                2 => NativeOutcome::Hidden,
                3 => NativeOutcome::Unavailable,
                4 => NativeOutcome::Superseded,
                other => panic!("unknown native Outcome {other}"),
            },
            focus_ready: flag(v, "FocusReady"),
            boundary: match uint(v, "Boundary") {
                0 => EvidenceBoundary::None,
                1 => EvidenceBoundary::MetalDrawableCompleted,
                other => panic!("unknown Boundary {other}"),
            },
            application_revision: u32_of(v, "ApplicationRevision"),
            last_token: uint(v, "LastToken"),
            last_generation: u32_of(v, "LastGeneration"),
            last_frame_seq: u32_of(v, "LastFrameSeq"),
            last_window_id: u16_of(v, "LastWindowID"),
            last_focus_ready: flag(v, "LastFocusReady"),
            last_application_revision: u32_of(v, "LastApplicationRevision"),
        }),
        "native_presentation_observation" => {
            Outbound::NativePresentationObservation(NativePresentationObservation {
                target_token: uint(v, "TargetToken"),
                application_revision: u32_of(v, "ApplicationRevision"),
                generation: u32_of(v, "Generation"),
                frame_seq: u32_of(v, "FrameSeq"),
                window_id: u16_of(v, "WindowID"),
                focus_ready: flag(v, "FocusReady"),
            })
        }
        "editor_text_event" => Outbound::EditorTextEvent(EditorTextEvent {
            window_id: u16_of(v, "WindowID"),
            presentation_id: uint(v, "PresentationID"),
            row_index: u32_of(v, "RowIndex"),
            row_id: uint(v, "RowID"),
            utf16_offset: u32_of(v, "Utf16Offset"),
            button: u8_of(v, "Button"),
            modifiers: u8_of(v, "Modifiers"),
            event_type: u8_of(v, "EventType"),
            click_count: u8_of(v, "ClickCount"),
            scroll_x: i8_of(v, "ScrollX"),
            scroll_y: i8_of(v, "ScrollY"),
            anchor_row: u16_of(v, "AnchorRow"),
            anchor_col: u16_of(v, "AnchorCol"),
            terminal_caret_row: u16_of(v, "TerminalCaretRow"),
        }),
        "text_presentation_state" => Outbound::TextPresentationState(TextPresentationState {
            window_id: u16_of(v, "WindowID"),
            presentation_id: uint(v, "PresentationID"),
            state: match uint(v, "State") {
                0 => PresentationLifetime::Discarded,
                1 => PresentationLifetime::Active,
                other => panic!("unknown presentation State {other}"),
            },
        }),
        "horizontal_pan" => Outbound::HorizontalPan(HorizontalPan {
            window_id: u16_of(v, "WindowID"),
            delta_columns: i16_of(v, "DeltaColumns"),
            input_seq: u32_of(v, "InputSeq"),
        }),
        "input_barrier" => Outbound::InputBarrier(InputBarrier {
            input_seq: u32_of(v, "InputSeq"),
        }),
        "log_message" => Outbound::LogMessage(LogMessage {
            level: u8_of(v, "Level"),
            message: bytes(v, "Msg"),
        }),
        "terminal_report" => {
            let items = match field(v, "Features") {
                Json::Array(items) => items.as_slice(),
                Json::Null => &[],
                other => panic!("Features is not a list: {other:?}"),
            };
            let mut features = Vec::new();
            let mut index = 0;
            while index < items.len() {
                features.push(TerminalFeatureReport {
                    feature: u8_of(&items[index], "Feature"),
                    status: u8_of(&items[index], "Status"),
                    source: u8_of(&items[index], "Source"),
                });
                index += 1;
            }
            Outbound::TerminalReport(TerminalReport { features })
        }
        "frontend_foreground" => Outbound::FrontendForeground(FrontendForeground {
            foreground: flag(v, "Foreground"),
        }),
        _ => return None,
    };
    Some(built)
}

fn build_action(action: &str, v: &Json) -> Option<GuiAction> {
    let built = match action {
        "toggle_panel" => GuiAction::TogglePanel {
            panel: u8_of(v, "Panel"),
        },
        "open_file" => GuiAction::OpenFile {
            path: bytes(v, "Path"),
        },
        "file_tree_collapse_all" => GuiAction::FileTreeCollapseAll,
        "file_tree_refresh" => GuiAction::FileTreeRefresh,
        "agent_tool_toggle" => GuiAction::AgentToolToggle {
            message_id: u32_of(v, "MessageID"),
        },
        "execute_command" => GuiAction::ExecuteCommand {
            name: bytes(v, "Name"),
        },
        "git_stage_file" => GuiAction::GitStageFile(git_file(v)),
        "git_unstage_file" => GuiAction::GitUnstageFile(git_file(v)),
        "git_discard_file" => GuiAction::GitDiscardFile(git_file(v)),
        "git_stage_all" => GuiAction::GitStageAll {
            panel_id: uint(v, "PanelID"),
        },
        "git_unstage_all" => GuiAction::GitUnstageAll {
            panel_id: uint(v, "PanelID"),
        },
        "git_commit" => GuiAction::GitCommit {
            panel_id: uint(v, "PanelID"),
            amend: flag(v, "Amend"),
            message: bytes(v, "Msg"),
        },
        "git_open_file" => GuiAction::GitOpenFile(git_file(v)),
        "find_pasteboard_search" => GuiAction::FindPasteboardSearch {
            direction: u8_of(v, "Direction"),
            text: bytes(v, "Text"),
        },
        "file_tree_edit_confirm" => GuiAction::FileTreeEditConfirm {
            edit_token: u32_of(v, "EditToken"),
            text: bytes(v, "Text"),
        },
        "file_tree_edit_cancel" => GuiAction::FileTreeEditCancel,
        "scroll_to_line" => GuiAction::ScrollToLine {
            window_id: u16_of(v, "WindowID"),
            generation: uint(v, "Generation"),
            line: u32_of(v, "Line"),
        },
        "system_will_sleep" => GuiAction::SystemWillSleep,
        "system_did_wake" => GuiAction::SystemDidWake,
        "cmd_copy" => GuiAction::CmdCopy,
        "cmd_cut" => GuiAction::CmdCut,
        "git_push" => GuiAction::GitPush {
            panel_id: uint(v, "PanelID"),
        },
        "git_pull" => GuiAction::GitPull {
            panel_id: uint(v, "PanelID"),
        },
        "git_fetch" => GuiAction::GitFetch {
            panel_id: uint(v, "PanelID"),
        },
        "git_commit_amend" => GuiAction::GitCommitAmend {
            panel_id: uint(v, "PanelID"),
            message: bytes(v, "Msg"),
        },
        "git_pull_and_retry" => GuiAction::GitPullAndRetry {
            toast_id: uint(v, "ToastID"),
        },
        "file_tree_drop" => GuiAction::FileTreeDrop {
            target_index: u16_of(v, "TargetIndex"),
            target_path_hash: u32_of(v, "TargetPathHash"),
            target_is_directory: flag(v, "TargetKind"),
            modifiers: u8_of(v, "Modifiers"),
            target_id: bytes(v, "TargetID"),
            target_path: bytes(v, "TargetPath"),
            sources: byte_list(v, "Sources"),
            generation: u32_of(v, "Generation"),
        },
        "fold_toggle_at_line" => GuiAction::FoldToggleAtLine {
            window_id: u16_of(v, "WindowID"),
            generation: uint(v, "Generation"),
            buffer_line: u32_of(v, "BufferLine"),
        },
        "git_open_diff" => GuiAction::GitOpenDiff(git_file(v)),
        "config_update" => GuiAction::ConfigUpdate {
            key: bytes(v, "Key"),
            value: match uint(v, "TypeTag") {
                1 => ConfigValue::Boolean(flag(v, "Value")),
                2 => ConfigValue::Integer(i32_of(v, "Value")),
                3 => ConfigValue::String(bytes(v, "Value")),
                4 => ConfigValue::Atom(bytes(v, "Value")),
                5 => ConfigValue::Float(float(v, "Value")),
                other => panic!("unknown config TypeTag {other}"),
            },
        },
        "config_query" => GuiAction::ConfigQuery,
        "notification_dismiss" => GuiAction::NotificationDismiss { id: bytes(v, "ID") },
        "notification_action" => GuiAction::NotificationAction {
            id: bytes(v, "ID"),
            action_id: bytes(v, "ActionID"),
        },
        "power_thermal_state" => GuiAction::PowerThermalState {
            low_power: flag(v, "LowPower"),
            thermal_state: u8_of(v, "ThermalState"),
        },
        "observatory_inspect" => GuiAction::ObservatoryInspect {
            pid: bytes(v, "Pid"),
        },
        "font_size_adjust" => GuiAction::FontSizeAdjust {
            adjustment: match uint(v, "Adjustment") {
                0 => FontSizeAdjustment::Decrease,
                1 => FontSizeAdjustment::Increase,
                2 => FontSizeAdjustment::Reset,
                other => panic!("unknown font size Adjustment {other}"),
            },
        },
        "search_query" => GuiAction::SearchQuery {
            session_id: u32_of(v, "SessionID"),
            edit_seq: u32_of(v, "EditSeq"),
            query: bytes(v, "Query"),
            flags: u8_of(v, "Flags"),
        },
        "search_next" => GuiAction::SearchNext,
        "search_prev" => GuiAction::SearchPrev,
        "search_replace" => GuiAction::SearchReplace {
            replacement: bytes(v, "Replacement"),
        },
        "search_replace_all" => GuiAction::SearchReplaceAll {
            replacement: bytes(v, "Replacement"),
        },
        "search_dismiss" => GuiAction::SearchDismiss,
        "extension_action" => GuiAction::ExtensionAction {
            extension_id: bytes(v, "ExtensionID"),
            action: bytes(v, "Action"),
            payload: bytes(v, "ExtensionPayload"),
        },
        "system_will_unmount" => GuiAction::SystemWillUnmount {
            path: bytes(v, "Path"),
        },
        "empty_state_activate" => GuiAction::EmptyStateActivate {
            item_id: bytes(v, "ItemID"),
        },
        "empty_state_composer_focus" => GuiAction::EmptyStateComposerFocus {
            focused: flag(v, "Focused"),
        },
        "empty_state_composer_change" => GuiAction::EmptyStateComposerChange {
            text: bytes(v, "Text"),
        },
        "empty_state_composer_submit" => GuiAction::EmptyStateComposerSubmit,
        "empty_state_composer_insert_newline" => GuiAction::EmptyStateComposerInsertNewline,
        "empty_state_pick_model" => GuiAction::EmptyStatePickModel,
        "empty_state_review" => GuiAction::EmptyStateReview,
        "new_project_modal_change" => GuiAction::NewProjectModalChange {
            path_text: bytes(v, "PathText"),
        },
        "new_project_modal_submit" => GuiAction::NewProjectModalSubmit,
        "new_project_modal_cancel" => GuiAction::NewProjectModalCancel,
        "onboarding_select_step" => GuiAction::OnboardingSelectStep {
            step_id: bytes(v, "StepID"),
        },
        "onboarding_next" => GuiAction::OnboardingNext,
        "onboarding_back" => GuiAction::OnboardingBack,
        "onboarding_finish" => GuiAction::OnboardingFinish,
        "onboarding_skip" => GuiAction::OnboardingSkip,
        "onboarding_cancel" => GuiAction::OnboardingCancel,
        "onboarding_set_editing_model" => GuiAction::OnboardingSetEditingModel {
            editing_model: u8_of(v, "EditingModel"),
        },
        "onboarding_set_theme" => GuiAction::OnboardingSetTheme {
            theme_id: bytes(v, "ThemeID"),
        },
        "onboarding_set_font_family" => GuiAction::OnboardingSetFontFamily {
            font_family: bytes(v, "FontFamily"),
        },
        "onboarding_custom_font_focus" => GuiAction::OnboardingCustomFontFocus {
            focused: flag(v, "Focused"),
        },
        "onboarding_custom_font_change" => GuiAction::OnboardingCustomFontChange {
            text: bytes(v, "Text"),
        },
        "onboarding_set_font_size" => GuiAction::OnboardingSetFontSize {
            font_size: u8_of(v, "FontSize"),
        },
        "onboarding_set_font_ligatures" => GuiAction::OnboardingSetFontLigatures {
            enabled: flag(v, "Enabled"),
        },
        "onboarding_copy_config_preview" => GuiAction::OnboardingCopyConfigPreview,
        "onboarding_set_available_fonts" => GuiAction::OnboardingSetAvailableFonts {
            families: bytes(v, "Families"),
        },
        "chat_scrolled_away_from_bottom" => GuiAction::ChatScrolledAwayFromBottom,
        "chat_returned_to_bottom" => GuiAction::ChatReturnedToBottom,
        "chat_visible_anchor" => GuiAction::ChatVisibleAnchor {
            epoch: u32_of(v, "Epoch"),
            entry_id: u32_of(v, "EntryID"),
            block_index: u32_of(v, "BlockIndex") as i32,
        },
        "picker_query_changed" => GuiAction::PickerQueryChanged {
            generation: u32_of(v, "Generation"),
            edit_seq: u32_of(v, "EditSeq"),
            query: bytes(v, "Query"),
        },
        "picker_item_activate" => GuiAction::PickerItemActivate {
            activation_generation: u32_of(v, "ActivationGeneration"),
            activation_id: u32_of(v, "ActivationID"),
        },
        "search_focus" => GuiAction::SearchFocus {
            replace_mode: flag(v, "ReplaceMode"),
        },
        "file_dialog_result" => GuiAction::FileDialogResult {
            request_id: u32_of(v, "RequestID"),
            outcome: match uint(v, "Outcome") {
                0 => FileDialogOutcome::Cancel,
                1 => FileDialogOutcome::Open(byte_list(v, "Paths")),
                2 => {
                    let mut paths = byte_list(v, "Paths");
                    match (paths.pop(), paths.is_empty()) {
                        (Some(path), true) => FileDialogOutcome::SaveAs(path),
                        _ => panic!("a save-as result names exactly one path"),
                    }
                }
                other => panic!("unknown file dialog Outcome {other}"),
            },
        },
        "focus_window" => GuiAction::FocusWindow {
            window_id: u16_of(v, "WindowID"),
            generation: uint(v, "Generation"),
        },
        "pane_row_fit" => GuiAction::PaneRowFit {
            window_id: u16_of(v, "WindowID"),
            generation: uint(v, "Generation"),
            rows: u16_of(v, "Rows"),
        },
        "semantic_item_activate" => GuiAction::SemanticItemActivate {
            activation: semantic_activation(v),
            generation: u32_of(v, "Generation"),
            item_id: bytes(v, "ItemID"),
        },
        "agent_prompt_fit" => GuiAction::AgentPromptFit {
            window_id: u16_of(v, "WindowID"),
            generation: uint(v, "Generation"),
            columns: u16_of(v, "Columns"),
            max_rows: u16_of(v, "MaxRows"),
            proportional: None,
        },
        "agent_prompt_scroll" => GuiAction::AgentPromptScroll {
            window_id: u16_of(v, "WindowID"),
            generation: uint(v, "Generation"),
            delta_rows: i32_of(v, "DeltaRows"),
        },
        "agent_tool_approval" => GuiAction::AgentToolApproval {
            session_id: bytes(v, "SessionID"),
            request_id: bytes(v, "RequestID"),
            tool_call_id: bytes(v, "ToolCallID"),
            decision: match uint(v, "Decision") {
                1 => ApprovalDecision::Approve,
                2 => ApprovalDecision::ApproveSession,
                3 => ApprovalDecision::ApproveTurn,
                4 => ApprovalDecision::Reject,
                5 => ApprovalDecision::ApproveRuleSession,
                6 => ApprovalDecision::ApproveRuleProject,
                other => panic!("unknown approval Decision {other}"),
            },
        },
        "scroll_to_visual_rank" => GuiAction::ScrollToVisualRank {
            window_id: u16_of(v, "WindowID"),
            presentation_id: uint(v, "PresentationID"),
            rank: u32_of(v, "Rank"),
        },
        "agent_read_retained_output" => GuiAction::AgentReadRetainedOutput {
            message_id: u32_of(v, "MessageID"),
            retained_output_offer: byte_array(v, "RetainedOutputOffer"),
        },
        "agent_composer_submit" => GuiAction::AgentComposerSubmit {
            prompt_generation: uint(v, "PromptGeneration"),
            attachment_offer: uint(v, "AttachmentOffer"),
        },
        "agent_question_action" => GuiAction::AgentQuestionAction {
            offer: uint(v, "Offer"),
            step: QuestionStep::new(u8_of(v, "Step")).expect("Step is within its bound"),
            action: QuestionActionId::new(u8_of(v, "Action")).expect("Action is within its bound"),
            index: QuestionIndex::new(u8_of(v, "Index")).expect("Index is within its bound"),
        },
        "agent_stop_turn" => GuiAction::AgentStopTurn {
            session_id: bytes(v, "SessionID"),
            request_id: bytes(v, "RequestID"),
        },
        "agent_composer_queue" => GuiAction::AgentComposerQueue {
            prompt_generation: uint(v, "PromptGeneration"),
            attachment_offer: uint(v, "AttachmentOffer"),
            kind: match uint(v, "Kind") {
                0 => QueueKind::Steering,
                1 => QueueKind::FollowUp,
                other => panic!("unknown queue Kind {other}"),
            },
            session_id: bytes(v, "SessionID"),
            request_id: bytes(v, "RequestID"),
            sequence: uint(v, "Sequence"),
        },
        "agent_start_remedy" => GuiAction::AgentStartRemedy {
            remedy: match uint(v, "Remedy") {
                1 => StartRemedy::Retry,
                2 => StartRemedy::SetUpProvider,
                other => panic!("unknown Remedy {other}"),
            },
        },
        "picker_fit" => GuiAction::PickerFit {
            generation: u32_of(v, "Generation"),
            rows: u16_of(v, "Rows"),
        },
        "tasks_drawer_action" => {
            let flags = u8_of(v, "Flags");
            GuiAction::TasksDrawerAction {
                offer: uint(v, "Offer"),
                target_visible: flags & 2 != 0,
                input: match flags & 1 {
                    0 => TasksDrawerInput::Click {
                        row_id: bytes(v, "RowID"),
                        action: bytes(v, "Action"),
                    },
                    _ => TasksDrawerInput::Key {
                        codepoint: codepoint(v),
                        modifiers: u8_of(v, "Modifiers"),
                    },
                },
            }
        }
        "agent_notification_open" => GuiAction::AgentNotificationOpen {
            identity: byte_array(v, "Identity"),
        },
        "which_key_press" => GuiAction::WhichKeyPress {
            path: bytes(v, "Path"),
            codepoint: codepoint(v),
            modifiers: u8_of(v, "Modifiers"),
        },
        "which_key_back" => GuiAction::WhichKeyBack {
            path: bytes(v, "Path"),
        },
        "agent_continue_turn" => GuiAction::AgentContinueTurn {
            session_id: bytes(v, "SessionID"),
            request_id: bytes(v, "RequestID"),
        },
        "agent_queue_action" => GuiAction::AgentQueueAction(queue_action(v)),
        "subagent_peek_action" => GuiAction::SubagentPeekAction(peek_action(v)),
        "act_menu_action" => GuiAction::ActMenuAction(if v.get("TextMarker").is_some() {
            ActMenuAction::FilterText {
                offer_id: uint(v, "OfferID"),
                text: bytes(v, "Text"),
            }
        } else if v.get("Codepoint").is_some() {
            ActMenuAction::Key {
                offer_id: uint(v, "OfferID"),
                codepoint: codepoint(v),
                modifiers: u8_of(v, "Modifiers"),
                target_visible: flag(v, "TargetVisible"),
            }
        } else if v.get("TargetVisible").is_some() {
            ActMenuAction::PointerBound {
                offer_id: uint(v, "OfferID"),
                action_id: u16_of(v, "ActionID"),
                target_visible: flag(v, "TargetVisible"),
            }
        } else {
            ActMenuAction::Pointer {
                offer_id: uint(v, "OfferID"),
                action_id: u16_of(v, "ActionID"),
            }
        }),
        "review_ribbon_act" => GuiAction::ReviewRibbonAct {
            window_id: u16_of(v, "WindowID"),
            gutter_revision: uint(v, "GutterRevision"),
            kind: match uint(v, "Kind") {
                0 => RibbonUnitKind::Text,
                1 => RibbonUnitKind::Gap,
                other => panic!("unknown ribbon Kind {other}"),
            },
            unit: uint(v, "Unit"),
            source_line: u32_of(v, "SourceLine"),
            byte_column: u32_of(v, "ByteColumn"),
            screen_row: u16_of(v, "ScreenRow"),
            screen_column: u16_of(v, "ScreenColumn"),
        },
        "act_menu_target" => GuiAction::ActMenuTarget(match uint(v, "Kind") {
            0 => ActMenuTarget::Picker {
                generation: u32_of(v, "Generation"),
                activation_id: u32_of(v, "ActivationID"),
            },
            1 => ActMenuTarget::Fold {
                window_id: u16_of(v, "WindowID"),
                generation: uint(v, "Generation"),
                source_line: u32_of(v, "SourceLine"),
            },
            2 => ActMenuTarget::FileTree {
                generation: uint(v, "Generation"),
                item_id: bytes(v, "ItemID"),
            },
            3 => ActMenuTarget::Approval {
                session_id: bytes(v, "SessionID"),
                request_id: bytes(v, "RequestID"),
                tool_call_id: bytes(v, "ToolCallID"),
            },
            4 => ActMenuTarget::TasksRow {
                row_id: bytes(v, "RowID"),
                approval_offer: uint(v, "ApprovalOffer"),
            },
            other => panic!("unknown act menu target Kind {other}"),
        }),
        "output_drawer_action" => GuiAction::OutputDrawerAction {
            offer: uint(v, "Offer"),
            stream_instance: u32_of(v, "StreamInstance"),
            command: match uint(v, "Kind") {
                0 => OutputDrawerCommand::Close,
                1 => OutputDrawerCommand::Visit {
                    row_id: u32_of(v, "RowID"),
                },
                2 => OutputDrawerCommand::ToggleLevel {
                    index: u8_of(v, "Index"),
                },
                3 => OutputDrawerCommand::ToggleSubsystem {
                    index: u8_of(v, "Index"),
                },
                4 => OutputDrawerCommand::SetQuery {
                    query: bytes(v, "Query"),
                },
                5 => OutputDrawerCommand::ResetFilters,
                6 => OutputDrawerCommand::ScrollAway {
                    row_id: u32_of(v, "RowID"),
                    scroll_seq: u32_of(v, "ScrollSeq"),
                },
                7 => OutputDrawerCommand::FollowLatest,
                8 => OutputDrawerCommand::Resize {
                    height_percent: u8_of(v, "HeightPercent"),
                },
                9 => OutputDrawerCommand::Select {
                    row_id: u32_of(v, "RowID"),
                },
                10 => OutputDrawerCommand::OpenQuery,
                11 => OutputDrawerCommand::OpenLevels,
                12 => OutputDrawerCommand::OpenSubsystems,
                13 => OutputDrawerCommand::ObserveViewport {
                    row_id: u32_of(v, "RowID"),
                    resume_generation: u32_of(v, "ResumeGeneration"),
                },
                other => panic!("unknown output drawer Kind {other}"),
            },
        },
        "surface_action" => GuiAction::SurfaceAction {
            surface_id: u8_of(v, "SurfaceID"),
            offer: uint(v, "Offer"),
            action_id: bytes(v, "ActionID"),
            row_id: uint(v, "RowID"),
        },
        "surface_action_payload" => GuiAction::SurfaceActionPayload {
            surface_id: u8_of(v, "SurfaceID"),
            offer: uint(v, "Offer"),
            action_id: bytes(v, "ActionID"),
            row_id: uint(v, "RowID"),
            aux_id: uint(v, "AuxID"),
            payload: bytes(v, "Payload"),
        },
        "agent_folder_recovery" => GuiAction::AgentFolderRecovery {
            message_id: u32_of(v, "MessageID"),
            folder_recovery_offer: byte_array(v, "FolderRecoveryOffer"),
        },
        "task_review_action" => GuiAction::TaskReviewAction {
            window_id: u16_of(v, "WindowID"),
            generation: uint(v, "Generation"),
            command: match uint(v, "Kind") {
                0 => TaskReviewCommand::Press {
                    offer: uint(v, "Offer"),
                    line: u32_of(v, "Line"),
                    field_index: u16_of(v, "FieldIndex"),
                },
                1 => decision(v, TaskReviewDecision::Keep),
                2 => decision(v, TaskReviewDecision::Reject),
                3 => decision(v, TaskReviewDecision::KeepAll),
                4 => TaskReviewCommand::Fit {
                    columns: u16_of(v, "Columns"),
                    rows: u16_of(v, "Rows"),
                },
                5 => decision(v, TaskReviewDecision::Diff),
                other => panic!("unknown task review Kind {other}"),
            },
        },
        "agent_open_transcript_source" => GuiAction::AgentOpenTranscriptSource {
            message_id: u32_of(v, "MessageID"),
            source_offer: byte_array(v, "SourceOffer"),
        },
        "space_leader_gesture" => GuiAction::SpaceLeaderGesture(match uint(v, "Phase") {
            0 => SpaceLeaderGesture::Begin,
            1 => SpaceLeaderGesture::Tap,
            2 => SpaceLeaderGesture::RepeatInitial,
            3 => SpaceLeaderGesture::RepeatNext,
            4 => SpaceLeaderGesture::Chord {
                codepoint: codepoint(v),
                modifiers: u8_of(v, "Modifiers"),
            },
            5 => SpaceLeaderGesture::Cancel,
            other => panic!("unknown gesture Phase {other}"),
        }),
        "text_commit" => GuiAction::TextCommit(match uint(v, "Origin") {
            0 => TextCommit::Ordered {
                text: bytes(v, "Text"),
            },
            1 => TextCommit::DocumentComposition {
                window_id: u16_of(v, "WindowID"),
                presentation_id: uint(v, "PresentationID"),
                text: bytes(v, "Text"),
            },
            other => panic!("unknown text commit Origin {other}"),
        }),
        "drop_files" => GuiAction::DropFiles {
            drop_id: u32_of(v, "DropID"),
            target: match uint(v, "Target") {
                0 => DropTarget::Text(text_position(v)),
                1 => DropTarget::Transcript,
                other => panic!("unknown drop Target {other}"),
            },
            paths: byte_list(v, "Paths"),
        },
        "inline_object_action" => GuiAction::InlineObjectAction {
            object_id: u32_of(v, "ObjectID"),
            operation: match uint(v, "Action") {
                0 => InlineObjectOperation::Open,
                1 => InlineObjectOperation::Remove,
                2 => InlineObjectOperation::Menu,
                3 => InlineObjectOperation::Move(text_position(v)),
                other => panic!("unknown inline object Action {other}"),
            },
        },
        _ => return None,
    };
    Some(built)
}

fn decision(v: &Json, decision: TaskReviewDecision) -> TaskReviewCommand {
    TaskReviewCommand::Decision {
        offer: uint(v, "Offer"),
        decision,
    }
}

fn semantic_activation(v: &Json) -> SemanticActivation {
    match (uint(v, "Surface"), uint(v, "Intent")) {
        (1, 1) => SemanticActivation::CompletionAccept,
        (2, 1) => SemanticActivation::PickerActivateItem,
        (2, 3) => SemanticActivation::PickerDismiss,
        (3, 1) => SemanticActivation::FileTreePrimary,
        (3, 2) => SemanticActivation::FileTreeToggle,
        (3, 3) => SemanticActivation::FileTreeOpenInSplit,
        (3, 4) => SemanticActivation::FileTreeDelete,
        (3, 5) => SemanticActivation::FileTreeRename,
        (3, 6) => SemanticActivation::FileTreeDuplicate,
        (3, 7) => SemanticActivation::FileTreeNewFile,
        (3, 8) => SemanticActivation::FileTreeNewFolder,
        (4, 1) => SemanticActivation::CommandCompletionAccept,
        (5, 1) => SemanticActivation::TimelineNavigate,
        (5, 2) => SemanticActivation::TimelineReviewFile,
        (6, 1) => SemanticActivation::ReviewBackToChat,
        (6, 2) => SemanticActivation::ReviewReviewFile,
        (6, 3) => SemanticActivation::ReviewKeepMine,
        (6, 4) => SemanticActivation::ReviewUseAgentVersion,
        (7, 1) => SemanticActivation::AgentPromptCompletionAccept,
        other => panic!("unknown surface and intent {other:?}"),
    }
}

fn queue_row(v: &Json, id: &str, revision: &str) -> Option<QueueRow> {
    match (uint(v, id), uint(v, revision)) {
        (0, 0) => None,
        (id, revision) => Some(QueueRow { id, revision }),
    }
}

fn queue_action(v: &Json) -> AgentQueueAction {
    let workspace_id = u32_of(v, "WorkspaceID");
    let record_id = bytes(v, "RecordID");
    let row = queue_row(v, "RowID", "RowRevision");
    let removed = queue_row(v, "RemovedID", "RemovedRevision");
    match (uint(v, "Action"), row, removed) {
        (0, Some(row), None) => AgentQueueAction::Select {
            workspace_id,
            record_id,
            row,
        },
        (1, Some(row), None) => AgentQueueAction::Remove {
            workspace_id,
            record_id,
            row,
        },
        (2, beside, Some(removed)) => AgentQueueAction::PasteAfter {
            workspace_id,
            record_id,
            beside,
            removed,
        },
        (3, beside, Some(removed)) => AgentQueueAction::PasteBefore {
            workspace_id,
            record_id,
            beside,
            removed,
        },
        (4, Some(row), None) => AgentQueueAction::Edit {
            workspace_id,
            record_id,
            row,
        },
        (5, None, None) => AgentQueueAction::Close {
            workspace_id,
            record_id,
        },
        (6, None, None) => AgentQueueAction::Composer {
            workspace_id,
            record_id,
        },
        (7, Some(row), None) => AgentQueueAction::SendNow {
            workspace_id,
            record_id,
            row,
        },
        other => panic!("queue action does not fit a variant: {other:?}"),
    }
}

fn peek_action(v: &Json) -> SubagentPeekAction {
    let window_id = u16_of(v, "WindowID");
    let displayed = bytes(v, "Displayed");
    let target = bytes(v, "Target");
    match uint(v, "Kind") {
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
            row: u32_of(v, "Row"),
            column: u32_of(v, "Column"),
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
        other => panic!("unknown peek Kind {other}"),
    }
}
