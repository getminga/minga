//! Tests for chrome staging: what a frame leaves beside the model, and the frames it refuses.

use std::sync::Arc;

use minga_model::model::Font;
use minga_model::{FrameEnd, Model, Status};
use minga_reference::bugs::text_window;
use minga_reference::build::{Entry, overlay_delta, theme, viewport_delta};
use minga_reference::frame::Frame as ReferenceFrame;
use minga_reference::generate::{full_window, sections_of, viewport_delta_header};
use minga_reference::state::{InlineObject, StoreMode};
use minga_wire::generated::encode::{
    encode_gui_gutter_diagnostic_overview_marks, encode_gui_gutter_review_marks,
};
use minga_wire::generated::enums::{
    FrameRejectionDisposition, FrameRejectionReason, InstallOutputAction, InstallStage,
    TaskReviewFieldRole, TaskReviewNodeKind,
};
use minga_wire::generated::messages::{
    ActMenuRow, CompletionItem, GuiActMenu, GuiAgentChatHeader, GuiAgentChatPaneTarget,
    GuiAgentQueue, GuiCompletion, GuiFocusOwner, GuiGutter, GuiGutterAuthorship,
    GuiGutterDiagnosticOverview, GuiGutterResident, GuiGutterWindow, GuiInstallOutputDrawer,
    GuiOutputDrawer, GuiPicker, GuiPickerHeader, GuiPickerQuery, GuiSearchState,
    GuiStatusBarReview, GuiSubagentPeek, GuiSurfaceLayout, GuiTaskReview, GuiTasksDrawer,
    GuiWhichKeyPanel, GuiWindowContentAccessibility, GuiWindowContentFileIcon,
    GuiWindowContentFileIdentity, GuiWindowContentReviewSource, GuiWindowRowsDeltaHeader,
    GutterDiagnosticMark, GutterEntry, GutterReviewMark, InstallOutputHint, InstallOutputLine,
    OutputDrawerRow, PaneFileIcon, PaneFileIdentity, PaneReviewSource, PickerItem, Rect,
    SubagentPeekPane, SurfacePlacement, TaskReviewField, TaskReviewFold, TaskReviewNode,
    WhichKeyPanelEntry,
};
use minga_wire::hand::agent_conversation::{
    MessageBody, Transcript, TranscriptMessage, TranscriptUpdate,
};
use minga_wire::hand::agent_desktop_notification::{AgentDesktopNotification, NotificationKind};
use minga_wire::hand::gui_agent_chat::{AgentChatSection, GuiAgentChat};
use minga_wire::hand::gui_agent_help::{GuiAgentHelp, HelpBinding, HelpGroup};
use minga_wire::hand::gui_completion_selection::GuiCompletionSelection;
use minga_wire::hand::gui_drop_result::{DropOutcome, GuiDropResult};
use minga_wire::hand::gui_file_location_action::{FileLocationKind, GuiFileLocationAction};
use minga_wire::hand::gui_float_popup::{FloatPopup, GuiFloatPopup};
use minga_wire::hand::gui_hover_action::{GuiHoverAction, HoverOffer};
use minga_wire::hand::gui_hover_popup::{GuiHoverPopup, HoverPopup};
use minga_wire::hand::gui_line_spacing::GuiLineSpacing;
use minga_wire::hand::gui_minibuffer::{GuiMinibuffer, MinibufferMode, MinibufferPanel};
use minga_wire::hand::gui_picker_preview::{GuiPickerPreview, PreviewLine, PreviewSegment};
use minga_wire::hand::gui_picker_selection::GuiPickerSelection;
use minga_wire::hand::gui_request::{GuiRequest, RequestType};
use minga_wire::hand::gui_signature_help::{GuiSignatureHelp, Signature, SignatureHelp};
use minga_wire::hand::gui_split_separators::{
    GuiSplitSeparators, HorizontalSeparator, VerticalSeparator,
};
use minga_wire::hand::gui_status_bar::{
    GuiStatusBar, MODELINE_FORMAT_4, Modeline, ModelineSegment, NeedsYou, ReviewConflict,
};
use minga_wire::hand::gui_text_presentation::GuiTextPresentation;
use minga_wire::hand::gui_which_key::{GuiWhichKey, WhichKeyPanel};
use minga_wire::hand::gui_window_rows_delta::GuiWindowRowsDelta;
use minga_wire::hand::presentation_operation::{Postcondition, PresentationOperation};
use minga_wire::hand::register_font::RegisterFont;
use minga_wire::hand::rich_lines;
use minga_wire::hand::set_link_cursor::SetLinkCursor;
use minga_wire::hand::set_title::SetTitle;
use minga_wire::hand::window_rows::{RowBuffer, RowSplices, WindowSections};
use minga_wire::{Command, decode_command, encode_command};

use super::{Chrome, Effect, Staged, effect_of};
use crate::surface::SurfaceKind;

/// Applies `frame` to `model` with `chrome` staged beside it, as the shell does, and returns the staged chrome or the reason the frame was refused. A refused frame must leave the model where it was.
fn stage(
    model: &mut Model,
    chrome: &Chrome,
    frame: &ReferenceFrame,
) -> Result<Staged, FrameRejectionReason> {
    let end = match frame.end() {
        minga_reference::FrameEnd::Commit(commit) => FrameEnd::Commit(commit),
        other => panic!("tests stage only committed frames, got {other:?}"),
    };
    let before = model.committed().last_applied_frame_seq();
    let (status, staged) = model.apply_checked(
        &minga_model::Frame {
            begin: frame.begin(),
            commands: frame.commands(),
            end,
        },
        |next, frame| chrome.stage(next, frame),
    );
    match (status, staged) {
        (Some(Status::Applied(_)), Some(staged)) => Ok(staged),
        (Some(Status::Rejected(rejected)), None) => {
            assert_eq!(model.committed().last_applied_frame_seq(), before);
            Err(FrameRejectionReason::from_wire(rejected.reason).expect("a known reason"))
        }
        other => panic!("unexpected outcome {other:?}"),
    }
}

fn keyframe(frame_seq: u32, mut commands: Vec<Command>) -> ReferenceFrame {
    commands.insert(0, theme(1));
    ReferenceFrame::committed(1, frame_seq, 0, commands)
}

fn delta(frame_seq: u32, commands: Vec<Command>) -> ReferenceFrame {
    ReferenceFrame::committed(1, frame_seq, frame_seq - 1, commands)
}

fn resident_window(window_id: u16) -> Command {
    full_window(&text_window(
        window_id,
        4,
        StoreMode::Resident,
        &["one", "two", "three"],
    ))
}

fn gutter_window(window_id: u16) -> GuiGutterWindow {
    GuiGutterWindow {
        window_id,
        content_height: 3,
        content_width: 20,
        is_active: 1,
        ..GuiGutterWindow::default()
    }
}

fn sign(buf_line: u32) -> GutterEntry {
    GutterEntry {
        buf_line,
        sign_text: b"E".to_vec(),
        ..GutterEntry::default()
    }
}

/// A resident gutter for `window_id`, which sends `overrides` or, with `None`, retains the committed ones.
fn resident_gutter(
    window_id: u16,
    line_count: u32,
    overrides: Option<Vec<GutterEntry>>,
) -> Command {
    Command::GuiGutter(GuiGutter {
        window: Some(gutter_window(window_id)),
        resident: Some(GuiGutterResident {
            content_epoch: 4,
            line_count,
            retain_overrides: u8::from(overrides.is_none()),
        }),
        resident_overrides: overrides,
        ..GuiGutter::default()
    })
}

#[test]
fn a_resident_gutter_is_published_with_its_window_and_retained_by_the_next_frame() {
    let mut model = Model::new();
    let staged = stage(
        &mut model,
        &Chrome::default(),
        &keyframe(
            1,
            vec![
                resident_window(1),
                resident_gutter(1, 3, Some(vec![sign(2)])),
            ],
        ),
    )
    .unwrap();
    let gutter = staged
        .chrome
        .window(1)
        .and_then(|w| w.gutter.clone())
        .unwrap();
    assert_eq!(gutter.resident, Some((4, 3)));
    assert_eq!(
        gutter.entries.get(&2).map(|e| e.sign_text.clone()),
        Some(b"E".to_vec())
    );

    let retained = stage(
        &mut model,
        &staged.chrome,
        &delta(2, vec![resident_gutter(1, 3, None)]),
    )
    .unwrap();
    let kept = retained
        .chrome
        .window(1)
        .and_then(|w| w.gutter.clone())
        .unwrap();
    assert!(Arc::ptr_eq(&kept.entries, &gutter.entries));
}

#[test]
fn a_gutter_that_does_not_match_its_window_refuses_the_frame() {
    let mut model = Model::new();
    let refused = stage(
        &mut model,
        &Chrome::default(),
        &keyframe(
            1,
            vec![resident_window(1), resident_gutter(1, 7, Some(Vec::new()))],
        ),
    );
    assert_eq!(
        refused.unwrap_err(),
        FrameRejectionReason::InvalidRetainedRows
    );
}

#[test]
fn a_resident_retain_byte_the_protocol_does_not_name_refuses_the_frame() {
    let mut model = Model::new();
    let Command::GuiGutter(mut gutter) = resident_gutter(1, 3, Some(Vec::new())) else {
        unreachable!("resident_gutter builds a gui_gutter")
    };
    gutter
        .resident
        .as_mut()
        .expect("a resident header")
        .retain_overrides = 2;
    let refused = stage(
        &mut model,
        &Chrome::default(),
        &keyframe(1, vec![resident_window(1), Command::GuiGutter(gutter)]),
    );
    assert_eq!(
        refused.unwrap_err(),
        FrameRejectionReason::InvalidRetainedRows
    );
}

#[test]
fn a_retain_with_nothing_committed_to_retain_refuses_the_frame() {
    let mut model = Model::new();
    let refused = stage(
        &mut model,
        &Chrome::default(),
        &keyframe(1, vec![resident_window(1), resident_gutter(1, 3, None)]),
    );
    assert_eq!(
        refused.unwrap_err(),
        FrameRejectionReason::InvalidRetainedRows
    );
}

#[test]
fn an_override_past_the_last_line_or_twice_on_one_line_refuses_the_frame() {
    for overrides in [vec![sign(3)], vec![sign(1), sign(1)]] {
        let mut model = Model::new();
        let refused = stage(
            &mut model,
            &Chrome::default(),
            &keyframe(
                1,
                vec![resident_window(1), resident_gutter(1, 3, Some(overrides))],
            ),
        );
        assert_eq!(
            refused.unwrap_err(),
            FrameRejectionReason::InvalidRetainedRows
        );
    }
}

fn gutter_with_mark_chunks(
    overview: Option<GuiGutterDiagnosticOverview>,
    chunks: &[(u8, Vec<u8>)],
) -> Command {
    let mut packet = Vec::new();
    encode_command(
        &Command::GuiGutter(GuiGutter {
            window: Some(gutter_window(1)),
            entries: Some(Vec::new()),
            diagnostic_overview: overview,
            ..GuiGutter::default()
        }),
        &mut packet,
    )
    .unwrap();
    packet[1] += u8::try_from(chunks.len()).unwrap();
    for (id, body) in chunks {
        packet.push(*id);
        packet.extend_from_slice(&u16::try_from(body.len()).unwrap().to_be_bytes());
        packet.extend_from_slice(body);
    }
    let (command, end) = decode_command(&packet, 0).expect("chunked gutter decodes on the wire");
    assert_eq!(end, packet.len());
    command
}

fn diagnostic_mark_chunk(lines: &[u32]) -> (u8, Vec<u8>) {
    let marks: Vec<_> = lines
        .iter()
        .map(|&line| GutterDiagnosticMark { line, severity: 0 })
        .collect();
    let mut body = Vec::new();
    encode_gui_gutter_diagnostic_overview_marks(&marks, &mut body).unwrap();
    (0x0B, body)
}

fn review_mark_chunk(row_ids: &[u64]) -> (u8, Vec<u8>) {
    let marks: Vec<_> = row_ids
        .iter()
        .map(|&row_id| GutterReviewMark { row_id, kind: 1 })
        .collect();
    let mut body = Vec::new();
    encode_gui_gutter_review_marks(&marks, &mut body).unwrap();
    (0x0C, body)
}

#[test]
fn gutter_diagnostic_mark_lines_must_increase_across_chunks() {
    for (first_line_in_second_chunk, accepted) in [(4, true), (3, false), (2, false)] {
        let gutter = gutter_with_mark_chunks(
            Some(GuiGutterDiagnosticOverview {
                revision: 7,
                retain: 0,
            }),
            &[
                diagnostic_mark_chunk(&[1, 3]),
                diagnostic_mark_chunk(&[first_line_in_second_chunk, 5]),
            ],
        );
        let staged = stage(
            &mut Model::new(),
            &Chrome::default(),
            &keyframe(1, vec![resident_window(1), gutter]),
        );

        if accepted {
            let staged = staged.unwrap();
            let gutter = staged.chrome.window(1).unwrap().gutter.as_ref().unwrap();
            assert_eq!(gutter.overview_revision, Some(7));
        } else {
            assert_eq!(
                staged.unwrap_err(),
                FrameRejectionReason::InvalidRetainedRows
            );
        }
    }
}

#[test]
fn gutter_diagnostic_overview_distinguishes_absent_and_empty_mark_chunks() {
    let overview = Some(GuiGutterDiagnosticOverview {
        revision: 7,
        retain: 0,
    });

    let mut model = Model::new();
    let chrome = Chrome::default();
    for invalid in [
        gutter_with_mark_chunks(overview.clone(), &[]),
        gutter_with_mark_chunks(None, &[diagnostic_mark_chunk(&[])]),
    ] {
        assert_eq!(
            stage(
                &mut model,
                &chrome,
                &keyframe(1, vec![resident_window(1), invalid]),
            )
            .unwrap_err(),
            FrameRejectionReason::InvalidRetainedRows
        );
    }

    let empty = gutter_with_mark_chunks(overview, &[diagnostic_mark_chunk(&[])]);
    let staged = stage(
        &mut model,
        &chrome,
        &keyframe(1, vec![resident_window(1), empty]),
    )
    .unwrap();
    let gutter = staged.chrome.window(1).unwrap().gutter.as_ref().unwrap();
    assert_eq!(gutter.overview_revision, Some(7));

    let retain = Some(GuiGutterDiagnosticOverview {
        revision: 7,
        retain: 1,
    });
    let empty_retain = gutter_with_mark_chunks(retain.clone(), &[diagnostic_mark_chunk(&[])]);
    assert_eq!(
        stage(&mut model, &staged.chrome, &delta(2, vec![empty_retain])).unwrap_err(),
        FrameRejectionReason::InvalidRetainedRows
    );
    let retained = gutter_with_mark_chunks(retain, &[]);
    let staged = stage(&mut model, &staged.chrome, &delta(2, vec![retained])).unwrap();
    let gutter = staged.chrome.window(1).unwrap().gutter.as_ref().unwrap();
    assert_eq!(gutter.overview_revision, Some(7));
}

#[test]
fn gutter_review_mark_row_ids_must_be_unique_across_chunks() {
    for (last_row_id, accepted) in [(4, true), (9, false)] {
        let gutter = gutter_with_mark_chunks(
            None,
            &[
                review_mark_chunk(&[9, 3]),
                review_mark_chunk(&[2, last_row_id]),
            ],
        );
        let staged = stage(
            &mut Model::new(),
            &Chrome::default(),
            &keyframe(1, vec![resident_window(1), gutter]),
        );

        if accepted {
            staged.unwrap();
        } else {
            assert_eq!(
                staged.unwrap_err(),
                FrameRejectionReason::InvalidRetainedRows
            );
        }
    }
}

#[test]
fn two_gutters_for_one_window_in_a_frame_refuse_it() {
    let mut model = Model::new();
    let refused = stage(
        &mut model,
        &Chrome::default(),
        &keyframe(
            1,
            vec![
                resident_window(1),
                resident_gutter(1, 3, Some(Vec::new())),
                resident_gutter(1, 3, Some(Vec::new())),
            ],
        ),
    );
    assert_eq!(
        refused.unwrap_err(),
        FrameRejectionReason::InvalidRetainedRows
    );
}

#[test]
fn a_keyframe_clears_retained_chrome_but_keeps_the_settings() {
    let mut model = Model::new();
    let first = stage(
        &mut model,
        &Chrome::default(),
        &keyframe(
            1,
            vec![
                resident_window(1),
                Command::GuiTextPresentation(GuiTextPresentation {
                    window_id: 1,
                    presentation_id: 9,
                }),
                Command::GuiFocusOwner(GuiFocusOwner {
                    surface: 0,
                    window_id: 1,
                    ..GuiFocusOwner::default()
                }),
                Command::GuiLineSpacing(GuiLineSpacing { spacing_x100: 120 }),
                Command::GuiWhichKey(GuiWhichKey::Hidden),
            ],
        ),
    )
    .unwrap();
    assert_eq!(
        first.chrome.window(1).and_then(|w| w.presentation_id),
        Some(9)
    );
    assert!(first.chrome.focus().is_some());
    assert!(!first.chrome.is_open(SurfaceKind::WhichKey));

    let second = stage(
        &mut model,
        &first.chrome,
        &keyframe(2, vec![resident_window(1)]),
    )
    .unwrap();
    assert_eq!(
        second.chrome.window(1).and_then(|w| w.presentation_id),
        None
    );
    assert!(second.chrome.focus().is_none());
    assert_eq!(second.chrome.line_spacing(), 1.2);
}

#[test]
fn chrome_goes_with_its_window() {
    let mut model = Model::new();
    let first = stage(
        &mut model,
        &Chrome::default(),
        &keyframe(
            1,
            vec![
                resident_window(1),
                resident_window(2),
                Command::GuiTextPresentation(GuiTextPresentation {
                    window_id: 2,
                    presentation_id: 5,
                }),
            ],
        ),
    )
    .unwrap();
    assert!(first.chrome.window(2).is_some());
    let second = stage(
        &mut model,
        &first.chrome,
        &keyframe(2, vec![resident_window(1)]),
    )
    .unwrap();
    assert!(second.chrome.window(2).is_none());
}

#[test]
fn a_frames_effects_run_after_it_and_surfaces_follow_what_the_beam_says_is_open() {
    let mut model = Model::new();
    let staged = stage(
        &mut model,
        &Chrome::default(),
        &keyframe(
            1,
            vec![
                resident_window(1),
                Command::SetTitle(SetTitle {
                    title: b"draft.txt - Minga".to_vec(),
                }),
                Command::GuiWhichKey(GuiWhichKey::Visible(Default::default())),
            ],
        ),
    )
    .unwrap();
    assert_eq!(
        staged.effects,
        vec![Effect::Title("draft.txt - Minga".to_string())]
    );
    assert!(staged.chrome.is_open(SurfaceKind::WhichKey));
    assert_eq!(
        staged.chrome.open_surfaces().collect::<Vec<_>>(),
        vec![SurfaceKind::WhichKey]
    );
}

/// A resident gutter with an authorship update of `kind` (0 snapshot, 1 retain) at `revision`.
fn authored_gutter(kind: u8, revision: u64) -> Command {
    let Command::GuiGutter(mut gutter) = resident_gutter(1, 3, Some(Vec::new())) else {
        unreachable!()
    };
    gutter.authorship = Some(GuiGutterAuthorship {
        kind,
        base_revision: if kind == 1 { revision } else { 0 },
        revision,
    });
    Command::GuiGutter(gutter)
}

/// Applies `frame` as the shell does: the staged chrome replaces `chrome` only when the frame is published.
fn publish(
    model: &mut Model,
    chrome: &mut Chrome,
    frame: &ReferenceFrame,
) -> Result<(), FrameRejectionReason> {
    let staged = stage(model, chrome, frame)?;
    *chrome = staged.chrome;
    Ok(())
}

fn authorship_revision(chrome: &Chrome) -> Option<u64> {
    chrome
        .window(1)
        .and_then(|w| w.gutter.as_ref())
        .and_then(|g| g.authorship.as_ref())
        .map(|a| a.revision)
}

#[test]
fn an_authorship_retain_that_does_not_match_refuses_the_frame_and_changes_nothing() {
    let mut model = Model::new();
    let mut chrome = Chrome::default();
    publish(
        &mut model,
        &mut chrome,
        &keyframe(1, vec![resident_window(1), authored_gutter(0, 1)]),
    )
    .unwrap();
    assert_eq!(authorship_revision(&chrome), Some(1));

    // The frame also adds a window, changes window 1's presentation and retains a revision that was never published.
    let refused = publish(
        &mut model,
        &mut chrome,
        &delta(
            2,
            vec![
                resident_window(2),
                Command::GuiTextPresentation(GuiTextPresentation {
                    window_id: 1,
                    presentation_id: 3,
                }),
                authored_gutter(1, 7),
            ],
        ),
    );
    assert_eq!(
        refused.unwrap_err(),
        FrameRejectionReason::InvalidRetainedRows
    );
    assert_eq!(model.committed().last_applied_frame_seq(), 1);
    assert!(model.committed().window(1).is_some());
    assert!(model.committed().window(2).is_none());
    assert_eq!(chrome.window(1).and_then(|w| w.presentation_id), None);
    assert_eq!(authorship_revision(&chrome), Some(1));

    // A retain of the published revision is accepted on the same model.
    publish(
        &mut model,
        &mut chrome,
        &delta(2, vec![authored_gutter(1, 1)]),
    )
    .unwrap();
    assert_eq!(model.committed().last_applied_frame_seq(), 2);
    assert_eq!(authorship_revision(&chrome), Some(1));
}

#[test]
fn which_key_and_minibuffer_payloads_retain_across_deltas_and_clear_on_hidden_or_keyframe() {
    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let wk = WhichKeyPanel {
        path: b"SPC".to_vec(),
        ..WhichKeyPanel::default()
    };
    let mb = MinibufferPanel {
        mode: MinibufferMode::Command,
        cursor_pos: 1,
        prompt: b":".to_vec(),
        input: b"w".to_vec(),
        ..MinibufferPanel::default()
    };
    publish(
        &mut model,
        &mut chrome,
        &keyframe(
            1,
            vec![
                resident_window(1),
                Command::GuiWhichKey(GuiWhichKey::Visible(wk.clone())),
                Command::GuiMinibuffer(GuiMinibuffer::Visible(mb.clone())),
            ],
        ),
    )
    .unwrap();
    assert_eq!(chrome.which_key(), Some(&wk));
    assert_eq!(chrome.minibuffer(), Some(&mb));

    // A delta frame with no which-key or minibuffer commands retains both.
    publish(&mut model, &mut chrome, &delta(2, vec![])).unwrap();
    assert_eq!(chrome.which_key(), Some(&wk));
    assert_eq!(chrome.minibuffer(), Some(&mb));

    // Hidden clears them.
    publish(
        &mut model,
        &mut chrome,
        &delta(
            3,
            vec![
                Command::GuiWhichKey(GuiWhichKey::Hidden),
                Command::GuiMinibuffer(GuiMinibuffer::Hidden),
            ],
        ),
    )
    .unwrap();
    assert_eq!(chrome.which_key(), None);
    assert_eq!(chrome.minibuffer(), None);

    // A keyframe starts from empty chrome.
    publish(
        &mut model,
        &mut chrome,
        &keyframe(
            4,
            vec![
                resident_window(1),
                Command::GuiMinibuffer(GuiMinibuffer::Visible(mb.clone())),
            ],
        ),
    )
    .unwrap();
    assert_eq!(chrome.minibuffer(), Some(&mb));
    publish(
        &mut model,
        &mut chrome,
        &keyframe(5, vec![resident_window(1)]),
    )
    .unwrap();
    assert_eq!(chrome.minibuffer(), None);
}

#[test]
fn gui_which_key_panel_stores_retains_and_clears_on_hidden_or_keyframe() {
    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let panel = GuiWhichKeyPanel {
        visible: 1,
        path: b"SPC a".to_vec(),
        entries: vec![WhichKeyPanelEntry {
            kind: 0,
            key: b"l".to_vec(),
            codepoint: 'l' as u32,
            label: b"Agents".to_vec(),
            icon: b"list".to_vec(),
            ..WhichKeyPanelEntry::default()
        }],
        ..GuiWhichKeyPanel::default()
    };

    publish(
        &mut model,
        &mut chrome,
        &keyframe(
            1,
            vec![resident_window(1), Command::GuiWhichKeyPanel(panel.clone())],
        ),
    )
    .unwrap();
    assert!(chrome.is_open(SurfaceKind::WhichKey));
    assert_eq!(chrome.which_key_panel(), Some(&panel));

    // A delta without GuiWhichKeyPanel retains both open state and payload.
    publish(&mut model, &mut chrome, &delta(2, vec![])).unwrap();
    assert!(chrome.is_open(SurfaceKind::WhichKey));
    assert_eq!(chrome.which_key_panel(), Some(&panel));

    // Sending visible == 0 closes and clears.
    publish(
        &mut model,
        &mut chrome,
        &delta(
            3,
            vec![Command::GuiWhichKeyPanel(GuiWhichKeyPanel {
                visible: 0,
                ..GuiWhichKeyPanel::default()
            })],
        ),
    )
    .unwrap();
    assert!(!chrome.is_open(SurfaceKind::WhichKey));
    assert_eq!(chrome.which_key_panel(), None);

    // Reopen then verify keyframe without GuiWhichKeyPanel clears via Chrome::default().
    publish(
        &mut model,
        &mut chrome,
        &delta(4, vec![Command::GuiWhichKeyPanel(panel.clone())]),
    )
    .unwrap();
    assert!(chrome.is_open(SurfaceKind::WhichKey));
    assert_eq!(chrome.which_key_panel(), Some(&panel));

    publish(
        &mut model,
        &mut chrome,
        &keyframe(5, vec![resident_window(1)]),
    )
    .unwrap();
    assert!(!chrome.is_open(SurfaceKind::WhichKey));
    assert_eq!(chrome.which_key_panel(), None);
}

#[test]
fn desktop_notification_stages_effect_both_in_frame_and_out_of_band() {
    let notif = AgentDesktopNotification {
        kind: NotificationKind::NeedsYou,
        identity: [7u8; 16],
    };
    let cmd = Command::AgentDesktopNotification(notif.clone());
    assert_eq!(
        effect_of(&cmd),
        Some(Effect::AgentDesktopNotification(notif.clone()))
    );

    let mut model = Model::new();
    let staged = stage(
        &mut model,
        &Chrome::default(),
        &keyframe(1, vec![resident_window(1), cmd]),
    )
    .unwrap();
    assert_eq!(
        staged.effects,
        vec![Effect::AgentDesktopNotification(notif)]
    );
}

#[test]
fn shell_commands_inside_a_frame_stage_their_effects_in_wire_order() {
    let link = Command::SetLinkCursor(SetLinkCursor { active: true });
    let font = Command::RegisterFont(RegisterFont {
        font_id: 3,
        name: b"Iosevka\xff".to_vec(),
    });
    let operation = PresentationOperation {
        operation_id: 9,
        target_token: 11,
        window_id: 1,
        application_revision: 4,
        postcondition: Postcondition::EditorVisibleFocused,
    };
    let request = GuiRequest {
        request_id: 5,
        request_type: RequestType::SaveAs,
        suggested_path: b"/tmp/\xffnotes.md".to_vec(),
    };
    let location = GuiFileLocationAction {
        kind: FileLocationKind::Terminal,
        path: b"/tmp".to_vec(),
    };
    let drop = GuiDropResult {
        drop_id: 2,
        outcome: DropOutcome::Refused,
        announcement: b"No \xfffiles".to_vec(),
    };
    let commands = vec![
        resident_window(1),
        link,
        font,
        Command::PresentationOperation(operation.clone()),
        Command::GuiRequest(request.clone()),
        Command::GuiFileLocationAction(location.clone()),
        Command::GuiDropResult(drop.clone()),
    ];

    let mut model = Model::new();
    let staged = stage(&mut model, &Chrome::default(), &keyframe(1, commands)).unwrap();

    // The core holds what the BEAM sent: a font name that is not UTF-8 is the primary font, as the committed model registers it, and outside content keeps its bytes.
    let registered = Font {
        id: 3,
        family: "".into(),
    };
    assert_eq!(
        staged.effects,
        vec![
            Effect::LinkCursor(true),
            Effect::RegisterFont(registered.clone()),
            Effect::PresentationOperation(operation),
            Effect::FileDialog(request),
            Effect::FileLocation(location),
            Effect::DropResult(drop),
        ]
    );
    assert_eq!(model.committed().fonts().get(&3), Some(&registered));
}

#[test]
fn needs_you_count_tracks_status_bar_section_and_segment_fallback() {
    let mut model = Model::new();
    let mut chrome = Chrome::default();

    let bar_with_section = GuiStatusBar {
        needs_you: Some(NeedsYou { needs_you_count: 3 }),
        ..GuiStatusBar::default()
    };
    let staged1 = stage(
        &mut model,
        &chrome,
        &keyframe(
            1,
            vec![resident_window(1), Command::GuiStatusBar(bar_with_section)],
        ),
    )
    .unwrap();
    assert_eq!(staged1.chrome.needs_you_count(), 3);
    assert_eq!(staged1.effects, vec![Effect::NeedsYouCount(3)]);
    chrome = staged1.chrome;

    // A delta without GuiStatusBar keeps 3 and emits no duplicate effect.
    let staged2 = stage(&mut model, &chrome, &delta(2, vec![])).unwrap();
    assert_eq!(staged2.chrome.needs_you_count(), 3);
    assert!(staged2.effects.is_empty());
    chrome = staged2.chrome;

    // A GuiStatusBar with no 0x14 section but a needs_you modeline segment falls back to the segment count.
    let bar_with_segment = GuiStatusBar {
        modeline: Some(Modeline {
            format: MODELINE_FORMAT_4,
            left_segments: vec![ModelineSegment {
                name: b"needs_you".to_vec(),
                text: b"2 agents need you".to_vec(),
                compact: b"2".to_vec(),
                ..ModelineSegment::default()
            }],
            right_segments: Vec::new(),
        }),
        ..GuiStatusBar::default()
    };
    let staged3 = stage(
        &mut model,
        &chrome,
        &delta(3, vec![Command::GuiStatusBar(bar_with_segment)]),
    )
    .unwrap();
    assert_eq!(staged3.chrome.needs_you_count(), 2);
    assert_eq!(staged3.effects, vec![Effect::NeedsYouCount(2)]);
    chrome = staged3.chrome;

    // A keyframe without GuiStatusBar resets needs_you_count back to 0.
    let staged4 = stage(&mut model, &chrome, &keyframe(4, vec![resident_window(1)])).unwrap();
    assert_eq!(staged4.chrome.needs_you_count(), 0);
    assert_eq!(staged4.effects, vec![Effect::NeedsYouCount(0)]);
}

#[test]
fn a_status_bar_is_one_command_until_the_next_one_and_refused_where_the_protocol_does_not_name_it()
{
    let mut model = Model::new();
    let review = |freshness: u8, generation: u32, item_id: &[u8]| GuiStatusBarReview {
        path: b"lib/a.ex".to_vec(),
        freshness,
        generation,
        item_id: item_id.to_vec(),
    };
    let bar = |review: Option<GuiStatusBarReview>, conflict: Option<u32>| {
        Command::GuiStatusBar(GuiStatusBar {
            review,
            review_conflict: conflict.map(|conflict_index| ReviewConflict { conflict_index }),
            ..GuiStatusBar::default()
        })
    };

    let first = stage(
        &mut model,
        &Chrome::default(),
        &keyframe(
            1,
            vec![
                resident_window(1),
                bar(Some(review(1, 4, b"hunk")), Some(2)),
            ],
        ),
    )
    .unwrap()
    .chrome;
    assert!(!first.same_status_bar_command(&Chrome::default()));

    // A frame that does not send it keeps the very command; one that sends it again, unchanged, holds a new one.
    let kept = stage(&mut model, &first, &delta(2, vec![])).unwrap().chrome;
    assert!(kept.same_status_bar_command(&first));
    let resent = stage(
        &mut model,
        &kept,
        &delta(3, vec![bar(Some(review(1, 4, b"hunk")), Some(2))]),
    )
    .unwrap()
    .chrome;
    assert!(!resent.same_status_bar_command(&kept));
    assert_eq!(resent.status_bar(), kept.status_bar());

    for (label, refused) in [
        ("freshness 2", bar(Some(review(2, 4, b"hunk")), None)),
        ("conflict 0", bar(Some(review(0, 4, b"hunk")), Some(0))),
        ("conflict without a review", bar(None, Some(1))),
        (
            "conflict on generation 0",
            bar(Some(review(0, 0, b"hunk")), Some(1)),
        ),
        ("conflict on no item", bar(Some(review(0, 4, b"")), Some(1))),
    ] {
        assert_eq!(
            stage(&mut model, &resent, &delta(4, vec![refused])).err(),
            Some(FrameRejectionReason::DecodeFailure),
            "{label}"
        );
    }

    // A keyframe that does not send one leaves none.
    let cleared = stage(&mut model, &resent, &keyframe(4, vec![resident_window(1)]))
        .unwrap()
        .chrome;
    assert!(cleared.status_bar().is_none());
    assert!(!cleared.same_status_bar_command(&resent));
    assert!(cleared.same_status_bar_command(&Chrome::default()));
}

#[test]
fn surface_layout_is_retained_across_deltas_and_cleared_on_keyframe() {
    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let layout = GuiSurfaceLayout {
        placements: Some(vec![SurfacePlacement {
            surface_id: 4,
            rect: Rect {
                row: 1,
                col: 41,
                width: 39,
                height: 23,
            },
            z: 2,
            hit_kind: 1,
        }]),
    };
    publish(
        &mut model,
        &mut chrome,
        &keyframe(
            1,
            vec![
                resident_window(1),
                Command::GuiSurfaceLayout(layout.clone()),
            ],
        ),
    )
    .unwrap();
    assert_eq!(chrome.surface_layout(), Some(&layout));
    assert_eq!(
        chrome.surface_rect(4),
        Some(Rect {
            row: 1,
            col: 41,
            width: 39,
            height: 23,
        })
    );
    assert_eq!(chrome.surface_rect(99), None);

    // Delta without GuiSurfaceLayout retains it.
    publish(&mut model, &mut chrome, &delta(2, vec![])).unwrap();
    assert_eq!(chrome.surface_layout(), Some(&layout));

    // Keyframe resets it.
    publish(
        &mut model,
        &mut chrome,
        &keyframe(3, vec![resident_window(1)]),
    )
    .unwrap();
    assert_eq!(chrome.surface_layout(), None);
    assert_eq!(chrome.surface_rect(4), None);
}

#[test]
fn agent_queue_help_and_subagent_peek_retain_across_deltas_and_clear_on_hide_or_keyframe() {
    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let queue = GuiAgentQueue {
        visible: 1,
        focused: 1,
        workspace_id: 1,
        record_id: b"rec-1".to_vec(),
        title: b"Queued".to_vec(),
        ..GuiAgentQueue::default()
    };
    let help = GuiAgentHelp::Visible(vec![HelpGroup {
        title: b"Agent".to_vec(),
        bindings: vec![HelpBinding {
            key: b"q".to_vec(),
            description: b"Close help".to_vec(),
        }],
    }]);
    let peek = GuiSubagentPeek {
        parent_window_id: 2,
        steps: Vec::new(),
        panes: vec![SubagentPeekPane {
            window_id: 3,
            token: b"sub-1".to_vec(),
            title: b"Auditor".to_vec(),
            ..SubagentPeekPane::default()
        }],
    };
    publish(
        &mut model,
        &mut chrome,
        &keyframe(
            1,
            vec![
                resident_window(1),
                Command::GuiAgentQueue(queue.clone()),
                Command::GuiAgentHelp(help.clone()),
                Command::GuiSubagentPeek(peek.clone()),
            ],
        ),
    )
    .unwrap();
    assert_eq!(chrome.agent_queue(), Some(&queue));
    assert_eq!(chrome.agent_help(), Some(&help));
    assert_eq!(chrome.subagent_peek(), Some(&peek));
    assert!(chrome.is_open(SurfaceKind::AgentQueue));
    assert!(chrome.is_open(SurfaceKind::AgentHelp));
    assert!(chrome.is_open(SurfaceKind::SubagentPeek));

    // Delta retains all three.
    publish(&mut model, &mut chrome, &delta(2, vec![])).unwrap();
    assert_eq!(chrome.agent_queue(), Some(&queue));
    assert_eq!(chrome.agent_help(), Some(&help));
    assert_eq!(chrome.subagent_peek(), Some(&peek));

    // Hidden / empty clears them.
    publish(
        &mut model,
        &mut chrome,
        &delta(
            3,
            vec![
                Command::GuiAgentQueue(GuiAgentQueue {
                    visible: 0,
                    ..GuiAgentQueue::default()
                }),
                Command::GuiAgentHelp(GuiAgentHelp::Hidden),
                Command::GuiSubagentPeek(GuiSubagentPeek::default()),
            ],
        ),
    )
    .unwrap();
    assert_eq!(chrome.agent_queue(), None);
    assert_eq!(chrome.agent_help(), None);
    assert_eq!(chrome.subagent_peek(), None);
    assert!(!chrome.is_open(SurfaceKind::AgentQueue));
    assert!(!chrome.is_open(SurfaceKind::AgentHelp));
    assert!(!chrome.is_open(SurfaceKind::SubagentPeek));

    // Keyframe resets retained payloads.
    publish(
        &mut model,
        &mut chrome,
        &keyframe(
            4,
            vec![
                resident_window(1),
                Command::GuiAgentQueue(queue.clone()),
                Command::GuiAgentHelp(help.clone()),
                Command::GuiSubagentPeek(peek.clone()),
            ],
        ),
    )
    .unwrap();
    publish(
        &mut model,
        &mut chrome,
        &keyframe(5, vec![resident_window(1)]),
    )
    .unwrap();
    assert_eq!(chrome.agent_queue(), None);
    assert_eq!(chrome.agent_help(), None);
    assert_eq!(chrome.subagent_peek(), None);
}

#[test]
fn subagent_peek_commit_owner_gates_on_agent_surface_focus_and_editing_flags() {
    use crate::keys::CommitOwner;

    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let peek = |token: &[u8], flags: u8| {
        Command::GuiSubagentPeek(GuiSubagentPeek {
            parent_window_id: 1,
            steps: Vec::new(),
            panes: vec![SubagentPeekPane {
                window_id: 2,
                token: token.to_vec(),
                flags,
                ..SubagentPeekPane::default()
            }],
        })
    };

    // Focused + editing on surface == 2 gives SubagentPeek commit owner and insert target.
    publish(
        &mut model,
        &mut chrome,
        &keyframe(
            1,
            vec![
                resident_window(1),
                Command::GuiFocusOwner(GuiFocusOwner {
                    surface: 2,
                    ..GuiFocusOwner::default()
                }),
                peek(b"child-a", 0x03),
            ],
        ),
    )
    .unwrap();
    let owner_a = chrome.commit_owner();
    assert!(matches!(
        owner_a,
        CommitOwner::SubagentPeek { window_id: 2, .. }
    ));
    assert_eq!(
        chrome.active_subagent_peek_insert_target(),
        Some((2, b"child-a".as_slice()))
    );

    // Switching sibling token changes token_hash so in-flight compositions cancel.
    publish(
        &mut model,
        &mut chrome,
        &delta(2, vec![peek(b"child-b", 0x03)]),
    )
    .unwrap();
    let owner_b = chrome.commit_owner();
    assert!(matches!(
        owner_b,
        CommitOwner::SubagentPeek { window_id: 2, .. }
    ));
    assert_ne!(owner_a, owner_b);

    // When a modal overlay takes focus (surface != 2), commit_owner falls back to Other even if pane flags remain 0x03.
    publish(
        &mut model,
        &mut chrome,
        &delta(
            3,
            vec![Command::GuiFocusOwner(GuiFocusOwner {
                surface: 4,
                ..GuiFocusOwner::default()
            })],
        ),
    )
    .unwrap();
    assert_eq!(chrome.commit_owner(), CommitOwner::Other);
    assert_eq!(chrome.active_subagent_peek_insert_target(), None);

    // Returning to surface == 2 in inspect mode (not editing) also yields Other.
    publish(
        &mut model,
        &mut chrome,
        &delta(
            4,
            vec![
                Command::GuiFocusOwner(GuiFocusOwner {
                    surface: 2,
                    ..GuiFocusOwner::default()
                }),
                peek(b"child-b", 0x01),
            ],
        ),
    )
    .unwrap();
    assert_eq!(chrome.commit_owner(), CommitOwner::Other);
    assert_eq!(chrome.active_subagent_peek_insert_target(), None);
}

#[test]
fn task_review_retains_nodes_across_metadata_deltas_and_clears_on_zero_or_keyframe() {
    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let node = TaskReviewNode {
        id: b"change:1".to_vec(),
        parent_id: b"file:a".to_vec(),
        kind: TaskReviewNodeKind::Change,
        line: 2,
        flags: 1,
        fields: vec![TaskReviewField {
            role: TaskReviewFieldRole::Current,
            state: 0,
            action: 1,
            first_byte: 0,
            last_byte: 4,
            text: b"@@ 1".to_vec(),
        }],
    };
    let initial = GuiTaskReview {
        window_id: 7,
        generation: 1,
        offer: 101,
        selected_line: 2,
        closed_groups: Vec::new(),
        replace_nodes: 1,
        nodes: vec![node.clone()],
    };
    publish(
        &mut model,
        &mut chrome,
        &keyframe(1, vec![resident_window(1), Command::GuiTaskReview(initial)]),
    )
    .unwrap();
    assert!(chrome.is_open(SurfaceKind::TaskReview));
    assert_eq!(chrome.task_review().map(|r| r.offer), Some(101));
    assert_eq!(chrome.task_review().map(|r| r.nodes.len()), Some(1));

    // A metadata delta (`replace_nodes == 0`, `nodes == []`) retains prior nodes and updates offer/folds.
    let metadata_delta = GuiTaskReview {
        window_id: 7,
        generation: 1,
        offer: 202,
        selected_line: u32::MAX,
        closed_groups: vec![TaskReviewFold { line: 2 }],
        replace_nodes: 0,
        nodes: Vec::new(),
    };
    publish(
        &mut model,
        &mut chrome,
        &delta(2, vec![Command::GuiTaskReview(metadata_delta)]),
    )
    .unwrap();
    assert!(chrome.is_open(SurfaceKind::TaskReview));
    let retained = chrome.task_review().unwrap();
    assert_eq!(retained.offer, 202);
    assert_eq!(retained.selected_line, u32::MAX);
    assert_eq!(retained.closed_groups, vec![TaskReviewFold { line: 2 }]);
    assert_eq!(retained.nodes, vec![node]);

    // A metadata delta with a mismatched generation is rejected without changing chrome.
    let wrong_gen = GuiTaskReview {
        window_id: 7,
        generation: 99,
        offer: 303,
        selected_line: 2,
        closed_groups: Vec::new(),
        replace_nodes: 0,
        nodes: Vec::new(),
    };
    let refused = publish(
        &mut model,
        &mut chrome,
        &delta(3, vec![Command::GuiTaskReview(wrong_gen)]),
    );
    assert_eq!(refused, Err(FrameRejectionReason::MissingWindowReference));
    assert_eq!(chrome.task_review().map(|r| r.offer), Some(202));

    // Closing (`generation == 0`) clears task_review and marks the surface closed.
    publish(
        &mut model,
        &mut chrome,
        &delta(
            3,
            vec![Command::GuiTaskReview(GuiTaskReview {
                window_id: 0,
                generation: 0,
                offer: 0,
                selected_line: u32::MAX,
                closed_groups: Vec::new(),
                replace_nodes: 1,
                nodes: Vec::new(),
            })],
        ),
    )
    .unwrap();
    assert!(!chrome.is_open(SurfaceKind::TaskReview));
    assert_eq!(chrome.task_review(), None);

    // Keyframe clears any previously open task_review.
    publish(
        &mut model,
        &mut chrome,
        &keyframe(
            4,
            vec![
                resident_window(1),
                Command::GuiTaskReview(GuiTaskReview {
                    window_id: 7,
                    generation: 2,
                    offer: 0,
                    selected_line: u32::MAX,
                    closed_groups: Vec::new(),
                    replace_nodes: 1,
                    nodes: Vec::new(),
                }),
            ],
        ),
    )
    .unwrap();
    assert!(chrome.is_open(SurfaceKind::TaskReview));
    publish(
        &mut model,
        &mut chrome,
        &keyframe(5, vec![resident_window(1)]),
    )
    .unwrap();
    assert!(!chrome.is_open(SurfaceKind::TaskReview));
    assert_eq!(chrome.task_review(), None);
}

#[test]
fn tasks_drawer_is_stored_retained_hidden_and_cleared_on_keyframe() {
    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let drawer = GuiTasksDrawer {
        visible: 1,
        focused: 1,
        name: b"*minga-tasks*".to_vec(),
        title: b"Agents".to_vec(),
        ..GuiTasksDrawer::default()
    };

    publish(
        &mut model,
        &mut chrome,
        &keyframe(
            1,
            vec![resident_window(1), Command::GuiTasksDrawer(drawer.clone())],
        ),
    )
    .unwrap();
    assert!(chrome.is_open(SurfaceKind::TasksDrawer));
    assert_eq!(chrome.tasks_drawer(), Some(&drawer));

    // Delta without GuiTasksDrawer retains the drawer state.
    publish(&mut model, &mut chrome, &delta(2, vec![])).unwrap();
    assert!(chrome.is_open(SurfaceKind::TasksDrawer));
    assert_eq!(chrome.tasks_drawer(), Some(&drawer));

    // Sending visible = 0 closes the surface and clears the stored payload.
    publish(
        &mut model,
        &mut chrome,
        &delta(
            3,
            vec![Command::GuiTasksDrawer(GuiTasksDrawer {
                visible: 0,
                ..GuiTasksDrawer::default()
            })],
        ),
    )
    .unwrap();
    assert!(!chrome.is_open(SurfaceKind::TasksDrawer));
    assert_eq!(chrome.tasks_drawer(), None);

    // Re-open on delta, then clear on keyframe without GuiTasksDrawer.
    publish(
        &mut model,
        &mut chrome,
        &delta(4, vec![Command::GuiTasksDrawer(drawer.clone())]),
    )
    .unwrap();
    assert!(chrome.is_open(SurfaceKind::TasksDrawer));
    assert_eq!(chrome.tasks_drawer(), Some(&drawer));

    publish(
        &mut model,
        &mut chrome,
        &keyframe(5, vec![resident_window(1)]),
    )
    .unwrap();
    assert!(!chrome.is_open(SurfaceKind::TasksDrawer));
    assert_eq!(chrome.tasks_drawer(), None);
}

#[test]
fn install_output_drawer_appends_prunes_and_starts_over_on_a_new_run() {
    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let lines = |lines: &[(u32, &str)]| {
        lines
            .iter()
            .map(|&(id, text)| InstallOutputLine {
                id,
                text: text.as_bytes().to_vec(),
            })
            .collect()
    };
    let ids = |chrome: &Chrome| {
        chrome
            .install_output_drawer()
            .unwrap()
            .lines
            .iter()
            .map(|line| line.id)
            .collect::<Vec<_>>()
    };
    let run = GuiInstallOutputDrawer {
        offer: 7,
        focused: 1,
        name: b"minga_org".to_vec(),
        stage: InstallStage::Compiling,
        stage_label: b"Compiling".to_vec(),
        caption: b"install output".to_vec(),
        hints: vec![InstallOutputHint {
            action: InstallOutputAction::Close,
            key: b"q".to_vec(),
            label: b"close".to_vec(),
        }],
        follow: 1,
        replace_lines: 1,
        first_retained_id: 1,
        lines: lines(&[(1, "Resolving"), (2, "==> minga_org")]),
        ..GuiInstallOutputDrawer::default()
    };
    publish(
        &mut model,
        &mut chrome,
        &keyframe(
            1,
            vec![
                resident_window(1),
                Command::GuiInstallOutputDrawer(run.clone()),
            ],
        ),
    )
    .unwrap();
    assert!(chrome.is_open(SurfaceKind::InstallOutputDrawer));

    let append = |first_retained_id, new: &[(u32, &str)]| GuiInstallOutputDrawer {
        replace_lines: 0,
        first_retained_id,
        lines: lines(new),
        ..run.clone()
    };
    publish(
        &mut model,
        &mut chrome,
        &delta(
            2,
            vec![Command::GuiInstallOutputDrawer(append(
                1,
                &[(3, "Compiling 4 files")],
            ))],
        ),
    )
    .unwrap();
    assert_eq!(ids(&chrome), [1, 2, 3]);
    assert_eq!(
        chrome.install_output_drawer().unwrap().line_index(3),
        Some(2)
    );
    assert!(
        chrome
            .install_output_drawer()
            .unwrap()
            .presentation
            .lines
            .is_empty()
    );

    // Pruning drops the lines below first_retained_id; past every held line, the next starts at first_retained_id.
    publish(
        &mut model,
        &mut chrome,
        &delta(
            3,
            vec![Command::GuiInstallOutputDrawer(append(3, &[(4, "ok")]))],
        ),
    )
    .unwrap();
    assert_eq!(ids(&chrome), [3, 4]);
    publish(
        &mut model,
        &mut chrome,
        &delta(
            4,
            vec![Command::GuiInstallOutputDrawer(append(9, &[(9, "later")]))],
        ),
    )
    .unwrap();
    assert_eq!(ids(&chrome), [9]);

    // An append with a gap, one that repeats a line, or one for another offer is malformed, and the frame is refused.
    for bad in [
        append(9, &[(11, "gap")]),
        append(9, &[(9, "again")]),
        GuiInstallOutputDrawer {
            offer: 8,
            ..append(9, &[(10, "other run")])
        },
    ] {
        assert_eq!(
            publish(
                &mut model,
                &mut chrome,
                &delta(5, vec![Command::GuiInstallOutputDrawer(bad)])
            )
            .err(),
            Some(FrameRejectionReason::DecodeFailure)
        );
    }
    assert_eq!(ids(&chrome), [9]);

    let retry = GuiInstallOutputDrawer {
        offer: 9,
        lines: lines(&[(1, "Resolving")]),
        ..run
    };
    publish(
        &mut model,
        &mut chrome,
        &delta(5, vec![Command::GuiInstallOutputDrawer(retry)]),
    )
    .unwrap();
    assert_eq!(ids(&chrome), [1]);

    let hidden = GuiInstallOutputDrawer {
        replace_lines: 1,
        ..GuiInstallOutputDrawer::default()
    };
    publish(
        &mut model,
        &mut chrome,
        &delta(6, vec![Command::GuiInstallOutputDrawer(hidden)]),
    )
    .unwrap();
    assert!(chrome.install_output_drawer().is_none());
    assert!(!chrome.is_open(SurfaceKind::InstallOutputDrawer));
}

#[test]
fn install_output_drawer_keeps_the_very_lines_until_a_command_replaces_prunes_or_appends() {
    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let line = |id: u32, text: &[u8]| InstallOutputLine {
        id,
        text: text.to_vec(),
    };
    let run = GuiInstallOutputDrawer {
        offer: 7,
        name: b"minga_org".to_vec(),
        stage: InstallStage::Compiling,
        follow: 1,
        replace_lines: 1,
        first_retained_id: 1,
        // Installer output is held as sent, even when it is not UTF-8.
        lines: vec![line(1, b"Resolving"), line(2, b"caf\xC3(")],
        ..GuiInstallOutputDrawer::default()
    };
    let header = |selected_id, first_retained_id, lines| GuiInstallOutputDrawer {
        selected_id,
        follow: 0,
        replace_lines: 0,
        first_retained_id,
        lines,
        ..run.clone()
    };
    publish(
        &mut model,
        &mut chrome,
        &keyframe(
            1,
            vec![
                resident_window(1),
                Command::GuiInstallOutputDrawer(run.clone()),
            ],
        ),
    )
    .unwrap();
    let first = chrome.clone();
    assert_eq!(
        first.install_output_drawer().unwrap().lines[1].text,
        b"caf\xC3(".to_vec()
    );

    // A frame that does not send the drawer keeps the very command and lines.
    publish(&mut model, &mut chrome, &delta(2, vec![])).unwrap();
    assert!(chrome.same_install_output_drawer_command(&first));
    assert!(chrome.same_install_output_drawer_lines(&first));

    // A header update that neither prunes nor appends is a new command with the very lines.
    publish(
        &mut model,
        &mut chrome,
        &delta(
            3,
            vec![Command::GuiInstallOutputDrawer(header(2, 1, vec![]))],
        ),
    )
    .unwrap();
    let selected = chrome.clone();
    assert!(!selected.same_install_output_drawer_command(&first));
    assert!(selected.same_install_output_drawer_lines(&first));
    assert_eq!(
        selected
            .install_output_drawer()
            .unwrap()
            .presentation
            .selected_id,
        2
    );

    // An append, and a prune with nothing appended, each renew the lines.
    publish(
        &mut model,
        &mut chrome,
        &delta(
            4,
            vec![Command::GuiInstallOutputDrawer(header(
                2,
                1,
                vec![line(3, b"ok")],
            ))],
        ),
    )
    .unwrap();
    let appended = chrome.clone();
    assert!(!appended.same_install_output_drawer_lines(&selected));
    publish(
        &mut model,
        &mut chrome,
        &delta(
            5,
            vec![Command::GuiInstallOutputDrawer(header(3, 3, vec![]))],
        ),
    )
    .unwrap();
    assert!(!chrome.same_install_output_drawer_lines(&appended));
    assert_eq!(chrome.install_output_drawer().unwrap().lines.len(), 1);

    // A replacement renews them, and the hidden drawer holds none.
    publish(
        &mut model,
        &mut chrome,
        &delta(6, vec![Command::GuiInstallOutputDrawer(run.clone())]),
    )
    .unwrap();
    let replaced = chrome.clone();
    assert!(!replaced.same_install_output_drawer_lines(&first));
    let hidden = GuiInstallOutputDrawer {
        replace_lines: 1,
        ..GuiInstallOutputDrawer::default()
    };
    publish(
        &mut model,
        &mut chrome,
        &delta(7, vec![Command::GuiInstallOutputDrawer(hidden)]),
    )
    .unwrap();
    assert!(!chrome.same_install_output_drawer_command(&replaced));
    assert!(!chrome.same_install_output_drawer_lines(&replaced));
    assert!(chrome.same_install_output_drawer_lines(&Chrome::default()));
}

#[test]
fn install_output_drawer_refuses_malformed_headers() {
    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let shown = GuiInstallOutputDrawer {
        offer: 7,
        name: b"minga_org".to_vec(),
        replace_lines: 1,
        first_retained_id: 1,
        ..GuiInstallOutputDrawer::default()
    };
    let hint = |action| InstallOutputHint {
        action,
        key: b"k".to_vec(),
        label: b"label".to_vec(),
    };
    for bad in [
        // The hidden drawer always replaces and carries nothing else.
        GuiInstallOutputDrawer::default(),
        GuiInstallOutputDrawer {
            replace_lines: 1,
            focused: 1,
            ..GuiInstallOutputDrawer::default()
        },
        GuiInstallOutputDrawer {
            hints: vec![hint(InstallOutputAction::Select)],
            ..shown.clone()
        },
        GuiInstallOutputDrawer {
            hints: vec![
                hint(InstallOutputAction::Close),
                hint(InstallOutputAction::Close),
            ],
            ..shown.clone()
        },
        GuiInstallOutputDrawer {
            marked_id: 1,
            ..shown.clone()
        },
        GuiInstallOutputDrawer {
            focused: 2,
            ..shown.clone()
        },
    ] {
        assert_eq!(
            publish(
                &mut model,
                &mut chrome,
                &keyframe(
                    1,
                    vec![resident_window(1), Command::GuiInstallOutputDrawer(bad)]
                )
            )
            .err(),
            Some(FrameRejectionReason::DecodeFailure)
        );
    }
}

#[test]
fn output_drawer_retains_only_matching_rows_and_replaces_or_hides_on_frame_changes() {
    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let rows = |ids: &[u32]| {
        ids.iter()
            .map(|&id| OutputDrawerRow {
                id,
                ..OutputDrawerRow::default()
            })
            .collect()
    };
    let messages = GuiOutputDrawer {
        offer: 4,
        stream_instance: 2,
        focused: 1,
        title: b"Messages".to_vec(),
        level_mask: 14,
        subsystem_mask: 4,
        query: b"index".to_vec(),
        selected_id: 20,
        follow: 1,
        height_percent: 35,
        replace_rows: 1,
        first_retained_id: 10,
        rows: rows(&[10, 20, 40]),
        level_label: b"Info and up".to_vec(),
        subsystem_label: b"LSP only".to_vec(),
        filters_changed: 1,
        ..GuiOutputDrawer::default()
    };
    publish(
        &mut model,
        &mut chrome,
        &keyframe(
            1,
            vec![resident_window(1), Command::GuiOutputDrawer(messages)],
        ),
    )
    .unwrap();
    let original = chrome.output_drawer().unwrap().clone();

    publish(&mut model, &mut chrome, &delta(2, vec![])).unwrap();
    assert!(Arc::ptr_eq(chrome.output_drawer().unwrap(), &original));

    let metadata = GuiOutputDrawer {
        focused: 0,
        selected_id: 40,
        follow: 0,
        replace_rows: 0,
        anchor_id: 20,
        resume_generation: 3,
        scroll_sequence: 7,
        ..original.presentation.clone()
    };
    publish(
        &mut model,
        &mut chrome,
        &delta(3, vec![Command::GuiOutputDrawer(metadata.clone())]),
    )
    .unwrap();
    let retained = chrome.output_drawer().unwrap();
    assert_eq!(retained.presentation, metadata);
    assert!(retained.same_row_generation(&original));
    assert_eq!(retained.row_index(10), Some(0));
    assert_eq!(retained.row_index(40), Some(2));

    let appended = GuiOutputDrawer {
        first_retained_id: 15,
        rows: rows(&[20, 40, 50]),
        ..metadata
    };
    publish(
        &mut model,
        &mut chrome,
        &delta(4, vec![Command::GuiOutputDrawer(appended)]),
    )
    .unwrap();
    let retained = chrome.output_drawer().unwrap().clone();
    assert!(retained.same_row_generation(&original));
    assert_eq!(
        retained.rows.iter().map(|row| row.id).collect::<Vec<_>>(),
        [20, 40, 50]
    );
    assert_eq!(original.row_index(10), Some(0));
    assert_eq!(retained.row_index(10), None);
    assert_eq!(retained.clamped_index(10), Some(0));
    assert_eq!(retained.clamped_index(30), Some(1));
    assert_eq!(retained.clamped_index(60), Some(2));

    let warnings = GuiOutputDrawer {
        offer: 5,
        title: b"Warnings".to_vec(),
        level_mask: 12,
        level_label: b"Warnings and errors".to_vec(),
        replace_rows: 1,
        ..retained.presentation.clone()
    };
    publish(
        &mut model,
        &mut chrome,
        &delta(5, vec![Command::GuiOutputDrawer(warnings)]),
    )
    .unwrap();
    assert!(chrome.is_open(SurfaceKind::OutputDrawer));
    let empty = chrome.output_drawer().unwrap().clone();
    assert!(!empty.same_row_generation(&retained));
    assert_eq!(empty.clamped_index(20), None);

    let mismatched = GuiOutputDrawer {
        replace_rows: 0,
        query: b"other".to_vec(),
        rows: rows(&[60]),
        ..empty.presentation.clone()
    };
    publish(
        &mut model,
        &mut chrome,
        &delta(6, vec![Command::GuiOutputDrawer(mismatched)]),
    )
    .unwrap();
    assert!(!chrome.is_open(SurfaceKind::OutputDrawer));
    assert!(chrome.output_drawer().is_none());

    publish(
        &mut model,
        &mut chrome,
        &delta(
            7,
            vec![Command::GuiOutputDrawer(empty.presentation.clone())],
        ),
    )
    .unwrap();
    assert!(chrome.is_open(SurfaceKind::OutputDrawer));

    publish(
        &mut model,
        &mut chrome,
        &keyframe(8, vec![resident_window(1)]),
    )
    .unwrap();
    assert!(!chrome.is_open(SurfaceKind::OutputDrawer));
    assert!(chrome.output_drawer().is_none());
}

#[test]
fn window_chrome_metadata_stages_preserves_across_deltas_and_clears_sentinels() {
    let mut model = Model::new();
    let mut chrome = Chrome::default();

    let mut win1 = match resident_window(1) {
        Command::GuiWindowContent(c) => c,
        other => panic!("expected GuiWindowContent, got {other:?}"),
    };
    let content_epoch = win1.header.as_ref().expect("header").content_epoch;
    let identity = PaneFileIdentity {
        flags: 0x07,
        basename: b"editor.rs".to_vec(),
        directory: b"rust/minga-gtk/src/surface".to_vec(),
        qualifier: Vec::new(),
    };
    let icon = PaneFileIcon {
        icon: "\u{e7a8}".as_bytes().to_vec(),
        color: 0xDE935F,
    };
    let review = PaneReviewSource {
        ordinal: 2,
        total: 5,
        path: b"rust/minga-gtk/src/surface/editor.rs".to_vec(),
    };
    win1.sections.file_identity = Some(GuiWindowContentFileIdentity {
        identity: identity.clone(),
    });
    win1.sections.file_icon = Some(GuiWindowContentFileIcon { icon: icon.clone() });
    win1.sections.review_source = Some(GuiWindowContentReviewSource {
        source: review.clone(),
    });
    win1.sections.accessibility = Some(GuiWindowContentAccessibility {
        generation: 42,
        ..GuiWindowContentAccessibility::default()
    });

    chrome = stage(
        &mut model,
        &chrome,
        &keyframe(1, vec![Command::GuiWindowContent(win1), resident_window(2)]),
    )
    .unwrap()
    .chrome;

    let wc1 = chrome.window(1).expect("window 1 chrome");
    assert_eq!(wc1.file_identity.as_ref(), Some(&identity));
    assert_eq!(wc1.file_icon.as_ref(), Some(&icon));
    assert_eq!(wc1.review_source.as_ref(), Some(&review));
    assert_eq!(wc1.accessibility_generation, 42);

    // A delta omitting file_identity/file_icon/review_source preserves them.
    let preserve_delta = Command::GuiWindowRowsDelta(GuiWindowRowsDelta {
        header: Some(GuiWindowRowsDeltaHeader {
            window_id: 1,
            content_epoch,
            flags: 1,
            ..GuiWindowRowsDeltaHeader::default()
        }),
        rows: None,
        row_splices: Some(RowSplices {
            base_row_count: 3,
            result_row_count: 3,
            splices: Vec::new(),
            entries: Vec::new(),
            buffer: RowBuffer::default(),
        }),
        sections: WindowSections::default(),
    });
    chrome = stage(&mut model, &chrome, &delta(2, vec![preserve_delta]))
        .unwrap()
        .chrome;
    let wc1 = chrome.window(1).expect("window 1 retained");
    assert_eq!(wc1.file_identity.as_ref(), Some(&identity));
    assert_eq!(wc1.file_icon.as_ref(), Some(&icon));
    assert_eq!(wc1.review_source.as_ref(), Some(&review));
    assert_eq!(wc1.accessibility_generation, 42);

    // Clear sentinels reset the metadata fields to None, and updating accessibility updates generation.
    let clear_delta = Command::GuiWindowRowsDelta(GuiWindowRowsDelta {
        header: Some(GuiWindowRowsDeltaHeader {
            window_id: 1,
            content_epoch,
            flags: 1,
            ..GuiWindowRowsDeltaHeader::default()
        }),
        rows: None,
        row_splices: Some(RowSplices {
            base_row_count: 3,
            result_row_count: 3,
            splices: Vec::new(),
            entries: Vec::new(),
            buffer: RowBuffer::default(),
        }),
        sections: WindowSections {
            file_identity: Some(GuiWindowContentFileIdentity::default()),
            file_icon: Some(GuiWindowContentFileIcon::default()),
            review_source: Some(GuiWindowContentReviewSource::default()),
            accessibility: Some(GuiWindowContentAccessibility {
                generation: 99,
                ..GuiWindowContentAccessibility::default()
            }),
            ..WindowSections::default()
        },
    });
    chrome = stage(&mut model, &chrome, &delta(3, vec![clear_delta]))
        .unwrap()
        .chrome;
    let wc1 = chrome.window(1).expect("window 1 cleared");
    assert_eq!(wc1.file_identity, None);
    assert_eq!(wc1.file_icon, None);
    assert_eq!(wc1.review_source, None);
    assert_eq!(wc1.accessibility_generation, 99);

    // Keyframe removing window 2 drops its chrome entry.
    assert!(chrome.window(2).is_some());
    chrome = stage(&mut model, &chrome, &keyframe(4, vec![resident_window(1)]))
        .unwrap()
        .chrome;
    assert!(chrome.window(2).is_none());
}

#[test]
fn agent_pane_target_and_split_separators_stage_and_clear() {
    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let seps = GuiSplitSeparators {
        bg: 0x3b4252,
        verticals: vec![VerticalSeparator {
            col: 60,
            start_row: 1,
            end_row: 40,
        }],
        horizontals: vec![HorizontalSeparator {
            row: 20,
            col: 0,
            width: 60,
        }],
    };
    let target = GuiAgentChatPaneTarget {
        window_id: 7,
        generation: 12,
    };

    chrome = stage(
        &mut model,
        &chrome,
        &keyframe(
            1,
            vec![
                resident_window(1),
                Command::GuiSplitSeparators(seps.clone()),
                Command::GuiAgentChat(GuiAgentChat {
                    sections: vec![
                        AgentChatSection::Header(GuiAgentChatHeader {
                            visible: 1,
                            status: 1,
                        }),
                        AgentChatSection::PaneTarget(target.clone()),
                    ],
                }),
            ],
        ),
    )
    .unwrap()
    .chrome;
    assert_eq!(chrome.split_separators(), Some(&seps));
    assert_eq!(chrome.agent_pane_target(), Some(target));

    // Hiding GuiAgentChat or omitting PaneTarget clears agent_pane_target.
    chrome = stage(
        &mut model,
        &chrome,
        &delta(
            2,
            vec![Command::GuiAgentChat(GuiAgentChat {
                sections: vec![AgentChatSection::Header(GuiAgentChatHeader {
                    visible: 0,
                    status: 0,
                })],
            })],
        ),
    )
    .unwrap()
    .chrome;
    assert_eq!(chrome.agent_pane_target(), None);

    // A keyframe without GuiSplitSeparators clears split_separators.
    chrome = stage(&mut model, &chrome, &keyframe(3, vec![resident_window(1)]))
        .unwrap()
        .chrome;
    assert_eq!(chrome.split_separators(), None);
}

#[test]
fn act_menu_is_stored_retained_hidden_and_cleared_on_keyframe() {
    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let menu = GuiActMenu {
        visible: 1,
        offer_id: 42,
        role: 1,
        bound_keys: 1,
        anchor_row: 3,
        anchor_column: 5,
        selected: 1,
        title: b"Minga's change".to_vec(),
        query: Vec::new(),
        lead: vec![ActMenuRow {
            id: 1,
            key: b"y".to_vec(),
            label: b"Keep".to_vec(),
            hint: b"SPC a y".to_vec(),
            detail: b"Accept 4 lines".to_vec(),
            section: b"This change".to_vec(),
            destructive: 0,
        }],
        rows: Vec::new(),
    };

    publish(
        &mut model,
        &mut chrome,
        &keyframe(
            1,
            vec![resident_window(1), Command::GuiActMenu(menu.clone())],
        ),
    )
    .unwrap();
    assert!(chrome.is_open(SurfaceKind::ActMenu));
    assert_eq!(chrome.act_menu(), Some(&menu));

    publish(&mut model, &mut chrome, &delta(2, vec![])).unwrap();
    assert!(chrome.is_open(SurfaceKind::ActMenu));
    assert_eq!(chrome.act_menu(), Some(&menu));

    publish(
        &mut model,
        &mut chrome,
        &delta(
            3,
            vec![Command::GuiActMenu(GuiActMenu {
                visible: 0,
                ..GuiActMenu::default()
            })],
        ),
    )
    .unwrap();
    assert!(!chrome.is_open(SurfaceKind::ActMenu));
    assert_eq!(chrome.act_menu(), None);

    publish(
        &mut model,
        &mut chrome,
        &delta(4, vec![Command::GuiActMenu(menu.clone())]),
    )
    .unwrap();
    assert!(chrome.is_open(SurfaceKind::ActMenu));
    assert_eq!(chrome.act_menu(), Some(&menu));

    publish(
        &mut model,
        &mut chrome,
        &keyframe(5, vec![resident_window(1)]),
    )
    .unwrap();
    assert!(!chrome.is_open(SurfaceKind::ActMenu));
    assert_eq!(chrome.act_menu(), None);
}

#[test]
fn picker_stages_selection_by_generation_and_item_id_and_clears_on_close_or_keyframe() {
    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let item = |id: u32, label: &[u8]| PickerItem {
        activation_id: id,
        label: label.to_vec(),
        ..PickerItem::default()
    };
    let open_picker = GuiPicker {
        header: Some(GuiPickerHeader {
            visible: 1,
            selected_index: 0,
            filtered_count: 3,
            total_count: 3,
            has_preview: 1,
            title: b"Find File".to_vec(),
            activation_generation: 7,
            list_revision: 1,
            presentation: 0,
        }),
        query: Some(GuiPickerQuery {
            text: b"ed".to_vec(),
            generation: 2,
            acknowledged_edit_seq: 1,
        }),
        items: Some(vec![
            item(101, b"editor.ex"),
            item(202, b"editor_test.exs"),
            item(303, b"edit_mode.ex"),
        ]),
        ..GuiPicker::default()
    };
    let preview_lines = vec![PreviewLine {
        segments: vec![PreviewSegment {
            fg: 0xAABBCC,
            flags: 1,
            text: b"defmodule Editor".to_vec(),
        }],
    }];

    publish(
        &mut model,
        &mut chrome,
        &keyframe(
            1,
            vec![
                resident_window(1),
                Command::GuiPicker(open_picker),
                Command::GuiPickerPreview(GuiPickerPreview::Visible(preview_lines.clone())),
                Command::GuiFocusOwner(GuiFocusOwner {
                    responder: 1,
                    surface: 8,
                    window_id: 1,
                    generation: 7,
                }),
            ],
        ),
    )
    .unwrap();
    assert!(chrome.is_open(SurfaceKind::Picker));
    assert!(chrome.picker_query_owns_focus());
    assert!(!chrome.is_switcher_open());
    assert_eq!(chrome.picker().unwrap().header.selected_index, 0);
    assert_eq!(chrome.picker().unwrap().selected_item_id, 101);
    assert_eq!(chrome.picker_preview(), Some(preview_lines.as_slice()));

    // Selection update for matching generation resolves opaque activation_id to index 2.
    publish(
        &mut model,
        &mut chrome,
        &delta(
            2,
            vec![Command::GuiPickerSelection(GuiPickerSelection {
                activation_generation: 7,
                selected_item_id: 303,
                reserved_zero: 0,
            })],
        ),
    )
    .unwrap();
    assert_eq!(chrome.picker().unwrap().header.selected_index, 2);
    assert_eq!(chrome.picker().unwrap().selected_item_id, 303);

    // Stale generation or unknown item_id is ignored without disturbing selection.
    publish(
        &mut model,
        &mut chrome,
        &delta(
            3,
            vec![
                Command::GuiPickerSelection(GuiPickerSelection {
                    activation_generation: 6,
                    selected_item_id: 202,
                    reserved_zero: 0,
                }),
                Command::GuiPickerSelection(GuiPickerSelection {
                    activation_generation: 7,
                    selected_item_id: 999,
                    reserved_zero: 0,
                }),
            ],
        ),
    )
    .unwrap();
    assert_eq!(chrome.picker().unwrap().header.selected_index, 2);
    assert_eq!(chrome.picker().unwrap().selected_item_id, 303);

    // Preview Hidden clears preview while picker remains open.
    publish(
        &mut model,
        &mut chrome,
        &delta(4, vec![Command::GuiPickerPreview(GuiPickerPreview::Hidden)]),
    )
    .unwrap();
    assert!(chrome.is_open(SurfaceKind::Picker));
    assert_eq!(chrome.picker_preview(), None);

    // Empty GuiPicker closes the picker and clears preview.
    publish(
        &mut model,
        &mut chrome,
        &delta(5, vec![Command::GuiPicker(GuiPicker::default())]),
    )
    .unwrap();
    assert!(!chrome.is_open(SurfaceKind::Picker));
    assert_eq!(chrome.picker(), None);
    assert_eq!(chrome.picker_preview(), None);
    assert!(!chrome.picker_query_owns_focus());

    // Switcher presentation reports is_switcher_open and clears on a fresh keyframe without GuiPicker.
    let switcher = GuiPicker {
        header: Some(GuiPickerHeader {
            visible: 1,
            presentation: 1,
            activation_generation: 8,
            ..GuiPickerHeader::default()
        }),
        ..GuiPicker::default()
    };
    publish(
        &mut model,
        &mut chrome,
        &delta(6, vec![Command::GuiPicker(switcher)]),
    )
    .unwrap();
    assert!(chrome.is_switcher_open());

    publish(
        &mut model,
        &mut chrome,
        &keyframe(7, vec![resident_window(1)]),
    )
    .unwrap();
    assert!(!chrome.is_open(SurfaceKind::Picker));
    assert!(!chrome.is_switcher_open());
    assert_eq!(chrome.picker(), None);
}

#[test]
fn extension_overlay_and_panel_visibility_track_independently() {
    use minga_wire::generated::messages::{ExtensionOverlayEntry, GuiExtensionOverlay};
    use minga_wire::hand::gui_extension_panel::{ExtensionPanel, GuiExtensionPanel};

    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let non_empty_overlay = || {
        Command::GuiExtensionOverlay(GuiExtensionOverlay {
            entries: vec![ExtensionOverlayEntry::default()],
        })
    };
    let empty_overlay = || Command::GuiExtensionOverlay(GuiExtensionOverlay::default());
    let non_empty_panel = || {
        Command::GuiExtensionPanel(GuiExtensionPanel {
            panels: vec![ExtensionPanel::default()],
        })
    };
    let empty_panel = || Command::GuiExtensionPanel(GuiExtensionPanel::default());

    // Non-empty overlay followed by empty panel in one frame keeps Extension open.
    publish(
        &mut model,
        &mut chrome,
        &keyframe(
            1,
            vec![resident_window(1), non_empty_overlay(), empty_panel()],
        ),
    )
    .unwrap();
    assert!(chrome.is_open(SurfaceKind::Extension));
    assert_ne!(
        chrome.open_surfaces_mask() & SurfaceKind::Extension.bit(),
        0
    );

    // Non-empty panel followed by empty overlay keeps Extension open.
    publish(
        &mut model,
        &mut chrome,
        &delta(2, vec![non_empty_panel(), empty_overlay()]),
    )
    .unwrap();
    assert!(chrome.is_open(SurfaceKind::Extension));

    // Re-opening overlay while closing panel keeps Extension open.
    publish(
        &mut model,
        &mut chrome,
        &delta(3, vec![non_empty_overlay(), empty_panel()]),
    )
    .unwrap();
    assert!(chrome.is_open(SurfaceKind::Extension));

    // Closing the last open sub-surface closes Extension.
    publish(&mut model, &mut chrome, &delta(4, vec![empty_overlay()])).unwrap();
    assert!(!chrome.is_open(SurfaceKind::Extension));
    assert_eq!(
        chrome.open_surfaces_mask() & SurfaceKind::Extension.bit(),
        0
    );
}

#[test]
fn gui_task_review_delta_miss_records_window_ref_while_keyframe_does_not() {
    let mut model = Model::new();
    let chrome = Chrome::default();
    let missing_review = GuiTaskReview {
        window_id: 7,
        generation: 1,
        offer: 50,
        selected_line: 0,
        closed_groups: Vec::new(),
        replace_nodes: 0,
        nodes: Vec::new(),
    };

    // Base-0 keyframe miss must not record a delta window_ref_miss.
    let kf = keyframe(
        1,
        vec![
            resident_window(1),
            Command::GuiTaskReview(missing_review.clone()),
        ],
    );
    let mut kf_miss = None;
    let kf_end = match kf.end() {
        minga_reference::FrameEnd::Commit(commit) => FrameEnd::Commit(commit),
        _ => unreachable!(),
    };
    let (kf_status, _) = model.apply_checked(
        &minga_model::Frame {
            begin: kf.begin(),
            commands: kf.commands(),
            end: kf_end,
        },
        |next, frame| chrome.stage_recording_miss(next, frame, &mut kf_miss),
    );
    assert_eq!(kf_miss, None);
    assert!(matches!(kf_status, Some(Status::Rejected(_))));

    // Establish baseline window 1 on frame 1 so frame 2 can run as a delta.
    let mut active_chrome = Chrome::default();
    let staged = stage(
        &mut model,
        &active_chrome,
        &keyframe(1, vec![resident_window(1)]),
    )
    .unwrap();
    active_chrome = staged.chrome;

    // Delta miss records the targeted window_id so app.rs emits window_ref_miss.
    let d = delta(2, vec![Command::GuiTaskReview(missing_review)]);
    let mut delta_miss = None;
    let d_end = match d.end() {
        minga_reference::FrameEnd::Commit(commit) => FrameEnd::Commit(commit),
        _ => unreachable!(),
    };
    let (d_status, _) = model.apply_checked(
        &minga_model::Frame {
            begin: d.begin(),
            commands: d.commands(),
            end: d_end,
        },
        |next, frame| active_chrome.stage_recording_miss(next, frame, &mut delta_miss),
    );
    assert_eq!(delta_miss, Some(7));
    assert!(matches!(d_status, Some(Status::Rejected(_))));
}

fn stage_with_limits(
    model: &mut Model,
    chrome: &Chrome,
    frame: &ReferenceFrame,
    limits: super::FrameLimits,
) -> Result<Staged, (u8, u8)> {
    let end = match frame.end() {
        minga_reference::FrameEnd::Commit(commit) => FrameEnd::Commit(commit),
        other => panic!("tests stage only committed frames, got {other:?}"),
    };
    let mut missed = None;
    let (status, staged) = model.apply_checked(
        &minga_model::Frame {
            begin: frame.begin(),
            commands: frame.commands(),
            end,
        },
        |next, frame| chrome.stage_with_limits(next, frame, limits, &mut missed),
    );
    match (status, staged) {
        (Some(Status::Applied(_)), Some(staged)) => Ok(staged),
        (Some(Status::Rejected(rejected)), None) => Err((rejected.reason, rejected.disposition)),
        other => panic!("unexpected outcome {other:?}"),
    }
}

#[test]
fn chrome_resource_budget_rejects_excess_with_resource_policy() {
    let mut model = Model::new();
    let chrome = Chrome::default();
    let frame_ref = keyframe(1, vec![resident_window(1)]);
    let tight = super::FrameLimits {
        commands: 1,
        window_rows: 10,
        staging_bytes: 1024,
    };
    assert_eq!(
        stage_with_limits(&mut model, &chrome, &frame_ref, tight).err(),
        Some((
            FrameRejectionReason::ResourcePolicy.to_wire(),
            FrameRejectionDisposition::TerminalFrontendFailure.to_wire(),
        ))
    );
}

#[test]
fn chrome_resource_budget_enforces_window_row_limit() {
    let mut model = Model::new();
    let chrome = Chrome::default();
    let frame_ref = keyframe(1, vec![resident_window(1)]);
    let tight = super::FrameLimits {
        commands: 16,
        window_rows: 2,
        staging_bytes: 4096,
    };
    assert_eq!(
        stage_with_limits(&mut model, &chrome, &frame_ref, tight).err(),
        Some((
            FrameRejectionReason::ResourcePolicy.to_wire(),
            FrameRejectionDisposition::TerminalFrontendFailure.to_wire(),
        ))
    );
}

#[test]
fn chrome_resource_budget_counts_inline_labels_and_skips_retained_rows_on_cursor_delta() {
    let mut win = text_window(1, 4, StoreMode::Resident, &["alpha", "beta", "gamma"]);
    win.rows[0].inline_objects.push(InlineObject {
        start_col: 0,
        end_col: 1,
        kind: 1,
        object_id: 9,
        label: vec![b'L'; 40],
        accessibility_label: vec![b'A'; 40],
    });
    let content_cmd = full_window(&win);

    // Inline labels + row text (14 + 80 = 94 bytes) exceed a 64-byte staging budget.
    let mut rejected_model = Model::new();
    let rejected = stage_with_limits(
        &mut rejected_model,
        &Chrome::default(),
        &keyframe(1, vec![content_cmd.clone()]),
        super::FrameLimits {
            commands: 16,
            window_rows: 64,
            staging_bytes: 64,
        },
    );
    assert_eq!(
        rejected.err(),
        Some((
            FrameRejectionReason::ResourcePolicy.to_wire(),
            FrameRejectionDisposition::TerminalFrontendFailure.to_wire(),
        ))
    );

    // Stage cleanly under a generous initial limit, then issue both a cursor-only overlay delta
    // and a ref-only viewport delta with a 16-byte limit smaller than the retained 94-byte window.
    let mut model = Model::new();
    let staged = stage(
        &mut model,
        &Chrome::default(),
        &keyframe(1, vec![content_cmd]),
    )
    .unwrap();
    win.cursor.row = 2;
    let overlay_cmd = overlay_delta(win.window_id, win.content_epoch, win.cursor, None, None);
    let overlay_result = stage_with_limits(
        &mut model,
        &staged.chrome,
        &delta(2, vec![overlay_cmd]),
        super::FrameLimits {
            commands: 16,
            window_rows: 64,
            staging_bytes: 16,
        },
    );
    assert!(
        overlay_result.is_ok(),
        "cursor-only overlay delta must not re-bill retained rows: {}",
        overlay_result
            .err()
            .map_or_else(String::new, |e| format!("{e:?}"))
    );
    let chrome_after_overlay = overlay_result.unwrap().chrome;

    win.cursor.col = 3;
    let delta_header = viewport_delta_header(&win);
    let refs: Vec<Entry> = win.rows.iter().map(Entry::to).collect();
    let ref_only_cmd = viewport_delta(Some(&delta_header), Some(&refs), &sections_of(&win));
    let delta_result = stage_with_limits(
        &mut model,
        &chrome_after_overlay,
        &delta(3, vec![ref_only_cmd]),
        super::FrameLimits {
            commands: 16,
            window_rows: 64,
            staging_bytes: 16,
        },
    );
    assert!(
        delta_result.is_ok(),
        "ref-only viewport delta must not re-bill retained rows: {}",
        delta_result
            .err()
            .map_or_else(String::new, |e| format!("{e:?}"))
    );
}

#[test]
fn chrome_resource_budget_counts_agent_and_peek_transcripts() {
    let big_transcript = |epoch: u32| Transcript {
        epoch,
        truncated: false,
        update: TranscriptUpdate::FullReplace,
        messages: vec![TranscriptMessage {
            id: 1,
            body: MessageBody::User {
                text: vec![b'x'; 200],
            },
        }],
    };
    let tight = super::FrameLimits {
        commands: 16,
        window_rows: 64,
        staging_bytes: 100,
    };

    let mut agent_model = Model::new();
    assert_eq!(
        stage_with_limits(
            &mut agent_model,
            &Chrome::default(),
            &keyframe(
                1,
                vec![
                    resident_window(1),
                    Command::GuiAgentTranscript(big_transcript(1)),
                ],
            ),
            tight,
        )
        .err(),
        Some((
            FrameRejectionReason::ResourcePolicy.to_wire(),
            FrameRejectionDisposition::TerminalFrontendFailure.to_wire(),
        ))
    );

    let mut peek_model = Model::new();
    let peek = GuiSubagentPeek {
        parent_window_id: 1,
        steps: Vec::new(),
        panes: vec![SubagentPeekPane {
            window_id: 2,
            token: b"sub-1".to_vec(),
            title: b"Auditor".to_vec(),
            ..SubagentPeekPane::default()
        }],
    };
    assert_eq!(
        stage_with_limits(
            &mut peek_model,
            &Chrome::default(),
            &keyframe(
                1,
                vec![
                    resident_window(1),
                    Command::GuiSubagentPeek(peek),
                    Command::GuiSubagentPeekTranscript(big_transcript(1)),
                ],
            ),
            tight,
        )
        .err(),
        Some((
            FrameRejectionReason::ResourcePolicy.to_wire(),
            FrameRejectionDisposition::TerminalFrontendFailure.to_wire(),
        ))
    );
}

#[test]
fn chrome_resource_budget_counts_task_review_nodes_and_retained_copies() {
    // Each node sits on its own line, because the core refuses two review nodes on one line.
    let review_node = |line: u32, id: &[u8], body: &[u8]| TaskReviewNode {
        id: id.to_vec(),
        parent_id: Vec::new(),
        kind: TaskReviewNodeKind::Change,
        line,
        flags: 0,
        fields: vec![TaskReviewField {
            role: TaskReviewFieldRole::Current,
            state: 0,
            action: 1,
            first_byte: 0,
            last_byte: body.len() as u32,
            text: body.to_vec(),
        }],
    };
    let nodes_cmd = Command::GuiTaskReview(GuiTaskReview {
        window_id: 1,
        generation: 7,
        offer: 11,
        selected_line: 0,
        closed_groups: Vec::new(),
        replace_nodes: 1,
        nodes: vec![
            review_node(1, b"n-1", &[b'R'; 60]),
            review_node(2, b"n-2", &[b'S'; 60]),
        ],
    });

    // Exceeding node count fails before staging.
    let mut over_count_model = Model::new();
    assert_eq!(
        stage_with_limits(
            &mut over_count_model,
            &Chrome::default(),
            &keyframe(1, vec![resident_window(1), nodes_cmd.clone()]),
            super::FrameLimits {
                commands: 16,
                window_rows: 1,
                staging_bytes: 4096,
            },
        )
        .err(),
        Some((
            FrameRejectionReason::ResourcePolicy.to_wire(),
            FrameRejectionDisposition::TerminalFrontendFailure.to_wire(),
        ))
    );

    // Commit initial review under generous limits, then verify replace_nodes == 0 accounts for cloning prev.nodes.
    let mut model = Model::new();
    let seeded = stage(
        &mut model,
        &Chrome::default(),
        &keyframe(1, vec![resident_window(1), nodes_cmd]),
    )
    .unwrap();
    let retain_cmd = Command::GuiTaskReview(GuiTaskReview {
        window_id: 1,
        generation: 7,
        offer: 12,
        selected_line: 1,
        closed_groups: Vec::new(),
        replace_nodes: 0,
        nodes: Vec::new(),
    });
    assert_eq!(
        stage_with_limits(
            &mut model,
            &seeded.chrome,
            &delta(2, vec![retain_cmd.clone()]),
            super::FrameLimits {
                commands: 16,
                window_rows: 64,
                staging_bytes: 80,
            },
        )
        .err(),
        Some((
            FrameRejectionReason::ResourcePolicy.to_wire(),
            FrameRejectionDisposition::TerminalFrontendFailure.to_wire(),
        ))
    );
    assert!(
        stage_with_limits(
            &mut model,
            &seeded.chrome,
            &delta(2, vec![retain_cmd]),
            super::FrameLimits {
                commands: 16,
                window_rows: 64,
                staging_bytes: 256,
            },
        )
        .is_ok()
    );
}

#[test]
fn extension_overlay_and_panel_are_held_until_a_keyframe_leaves_them_out() {
    use minga_wire::generated::enums::ExtensionOverlayShape;
    use minga_wire::generated::messages::{ExtensionOverlayEntry, GuiExtensionOverlay};
    use minga_wire::hand::gui_extension_panel::{
        Block, ExtensionPanel, GuiExtensionPanel, PanelPosition, PanelSize,
    };

    let overlay = GuiExtensionOverlay {
        entries: vec![ExtensionOverlayEntry {
            extension: b"jump".to_vec(),
            overlay_id: b"hint".to_vec(),
            window_id: 1,
            row: 2,
            col: 3,
            shape: ExtensionOverlayShape::Label,
            fg: 0x112233,
            opacity: 200,
            content: b"\xFFab".to_vec(),
        }],
    };
    let panel = GuiExtensionPanel {
        panels: vec![ExtensionPanel {
            extension: b"todo".to_vec(),
            panel_id: b"list".to_vec(),
            title: b"Todo".to_vec(),
            position: PanelPosition::Right,
            size: PanelSize::Lines(12),
            // A hidden panel is held as sent; the shell decides not to draw it.
            visible: 0,
            blocks: vec![Block::Text(b"one".to_vec()), Block::Separator],
        }],
    };
    let mut model = Model::new();
    let mut chrome = Chrome::default();
    publish(
        &mut model,
        &mut chrome,
        &keyframe(
            1,
            vec![
                resident_window(1),
                Command::GuiExtensionOverlay(overlay.clone()),
                Command::GuiExtensionPanel(panel.clone()),
            ],
        ),
    )
    .unwrap();
    assert_eq!(chrome.extension_overlay(), Some(&overlay));
    assert_eq!(chrome.extension_panel(), Some(&panel));
    assert!(chrome.is_open(SurfaceKind::Extension));

    // A delta that sends neither keeps the very commands the keyframe sent.
    let before = chrome.clone();
    publish(&mut model, &mut chrome, &delta(2, vec![])).unwrap();
    assert!(chrome.same_extension_overlay_command(&before));
    assert!(chrome.same_extension_panel_command(&before));

    // Sending the same overlay again is a new command; the panel stays the one the keyframe sent.
    publish(
        &mut model,
        &mut chrome,
        &delta(3, vec![Command::GuiExtensionOverlay(overlay.clone())]),
    )
    .unwrap();
    assert!(!chrome.same_extension_overlay_command(&before));
    assert!(chrome.same_extension_panel_command(&before));
    assert_eq!(chrome.extension_overlay(), Some(&overlay));

    // A keyframe that leaves them out starts without them.
    publish(
        &mut model,
        &mut chrome,
        &keyframe(4, vec![resident_window(1)]),
    )
    .unwrap();
    assert_eq!(chrome.extension_overlay(), None);
    assert_eq!(chrome.extension_panel(), None);
    assert!(!chrome.is_open(SurfaceKind::Extension));
    assert!(chrome.same_extension_overlay_command(&Chrome::default()));
}

#[test]
fn extension_runtime_messages_are_effects_of_their_frame_in_wire_order() {
    use minga_wire::hand::clipboard_write::{ClipboardTarget, ClipboardWrite};
    use minga_wire::hand::gui_extension_runtime::GuiExtensionRuntime;

    let runtime = |channel: &[u8], payload: &[u8]| GuiExtensionRuntime {
        extension_id: b"board".to_vec(),
        channel: channel.to_vec(),
        payload: payload.to_vec(),
    };
    let first = runtime(b"open", &[0, 0xFF, 1]);
    let second = runtime(b"open", &[0, 0xFF, 1]);
    let title = Command::SetTitle(SetTitle {
        title: b"draft.txt - Minga".to_vec(),
    });
    let clipboard = Command::ClipboardWrite(ClipboardWrite {
        target: ClipboardTarget::General,
        text: b"copied".to_vec(),
    });

    // Outside a frame a runtime message is not an effect: only a published frame delivers one.
    assert_eq!(
        effect_of(&Command::GuiExtensionRuntime(first.clone())),
        None
    );

    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let staged = stage(
        &mut model,
        &chrome,
        &keyframe(
            1,
            vec![
                resident_window(1),
                Command::GuiExtensionRuntime(first.clone()),
                title,
                Command::GuiExtensionRuntime(second.clone()),
                clipboard,
            ],
        ),
    )
    .unwrap();
    // Two identical messages are two deliveries, in the order the frame carried them among its other effects.
    assert_eq!(
        staged.effects,
        vec![
            Effect::ExtensionRuntime(first),
            Effect::Title("draft.txt - Minga".to_string()),
            Effect::ExtensionRuntime(second),
            Effect::Clipboard {
                target: ClipboardTarget::General,
                text: "copied".to_string(),
            },
        ]
    );
    chrome = staged.chrome;
    assert!(!chrome.is_open(SurfaceKind::Extension));

    // The messages are not retained: the next frame delivers nothing again.
    let next = stage(&mut model, &chrome, &delta(2, vec![])).unwrap();
    assert!(next.effects.is_empty());
}

fn focus(responder: u8, surface: u8) -> Command {
    Command::GuiFocusOwner(GuiFocusOwner {
        responder,
        surface,
        window_id: 1,
        generation: 0,
    })
}

fn search(status: u8) -> Command {
    Command::GuiSearchState(GuiSearchState {
        active: 1,
        match_count: 3,
        current_index: 1,
        query: "needle".into(),
        session_id: 2,
        status,
        ..GuiSearchState::default()
    })
}

#[test]
fn a_focus_owner_the_protocol_does_not_name_refuses_the_frame() {
    for (responder, surface) in [(4, 0), (0, 21), (1, 16), (2, 19), (1, 20)] {
        let mut model = Model::new();
        let refused = stage(
            &mut model,
            &Chrome::default(),
            &keyframe(1, vec![resident_window(1), focus(responder, surface)]),
        );
        assert_eq!(
            refused.err(),
            Some(FrameRejectionReason::DecodeFailure),
            "responder {responder} surface {surface}"
        );
    }
    for (responder, surface) in [(3, 15), (0, 16), (0, 19), (0, 20)] {
        let mut model = Model::new();
        let staged = stage(
            &mut model,
            &Chrome::default(),
            &keyframe(1, vec![resident_window(1), focus(responder, surface)]),
        )
        .expect("a named owner commits");
        assert_eq!(staged.chrome.focus().map(|f| f.surface), Some(surface));
    }
}

#[test]
fn a_search_status_the_protocol_does_not_name_refuses_the_frame() {
    let mut model = Model::new();
    let refused = stage(
        &mut model,
        &Chrome::default(),
        &keyframe(1, vec![resident_window(1), search(4)]),
    );
    assert_eq!(refused.err(), Some(FrameRejectionReason::DecodeFailure));

    // The query is UTF-8 text, as `docs/GUI_PROTOCOL.md` names it.
    let invalid_query = Command::GuiSearchState(GuiSearchState {
        query: vec![b'a', 0xFF],
        ..GuiSearchState::default()
    });
    let refused = stage(
        &mut model,
        &Chrome::default(),
        &keyframe(1, vec![resident_window(1), invalid_query]),
    );
    assert_eq!(refused.err(), Some(FrameRejectionReason::DecodeFailure));
}

#[test]
fn a_retained_focus_or_search_state_is_the_same_command_until_a_frame_sends_it_again() {
    let mut model = Model::new();
    let first = stage(
        &mut model,
        &Chrome::default(),
        &keyframe(1, vec![resident_window(1), focus(0, 0), search(0)]),
    )
    .unwrap();
    assert!(!first.chrome.same_focus_command(&Chrome::default()));
    assert!(!first.chrome.same_search_state_command(&Chrome::default()));

    let retained = stage(&mut model, &first.chrome, &delta(2, vec![])).unwrap();
    assert!(retained.chrome.same_focus_command(&first.chrome));
    assert!(retained.chrome.same_search_state_command(&first.chrome));

    // The same values sent again are a new command, which a shell applies again.
    let resent = stage(
        &mut model,
        &retained.chrome,
        &delta(3, vec![focus(0, 0), search(0)]),
    )
    .unwrap();
    assert_eq!(resent.chrome.focus(), retained.chrome.focus());
    assert!(!resent.chrome.same_focus_command(&retained.chrome));
    assert!(!resent.chrome.same_search_state_command(&retained.chrome));
}

#[test]
fn a_malformed_unit_label_refuses_the_frame_as_a_decode_failure_and_keeps_the_committed_authorship()
{
    use minga_wire::generated::messages::GutterAuthoredLabel;
    let labelled = |kind: u8, revision: u64, labels: Vec<(u64, &[u8])>| {
        let Command::GuiGutter(mut gutter) = authored_gutter(kind, revision) else {
            unreachable!()
        };
        if kind == 2
            && let Some(header) = gutter.authorship.as_mut()
        {
            header.base_revision = 1;
        }
        gutter.authorship_labels = Some(
            labels
                .into_iter()
                .map(|(unit, label)| GutterAuthoredLabel {
                    unit,
                    label: label.to_vec(),
                })
                .collect(),
        );
        Command::GuiGutter(gutter)
    };
    let committed_label = |chrome: &Chrome| {
        chrome
            .window(1)
            .and_then(|w| w.gutter.as_ref())
            .and_then(|g| g.authorship.as_ref())
            .and_then(|a| a.unit_labels.get(&7).cloned())
    };
    let mut model = Model::new();
    let mut chrome = Chrome::default();
    publish(
        &mut model,
        &mut chrome,
        &keyframe(
            1,
            vec![resident_window(1), labelled(0, 1, vec![(7, b"agent")])],
        ),
    )
    .unwrap();
    assert_eq!(committed_label(&chrome).as_deref(), Some("agent"));

    for labels in [
        vec![(0, b"none" as &[u8])],
        vec![(7, b"")],
        vec![(7, b"\xFF\xFE")],
        vec![(7, b"a"), (7, b"b")],
    ] {
        let refused = publish(
            &mut model,
            &mut chrome,
            &delta(2, vec![labelled(2, 2, labels)]),
        );
        assert_eq!(refused, Err(FrameRejectionReason::DecodeFailure));
        assert_eq!(model.committed().last_applied_frame_seq(), 1);
        assert_eq!(authorship_revision(&chrome), Some(1));
        assert_eq!(committed_label(&chrome).as_deref(), Some("agent"));
    }
}

fn shown_act_menu() -> GuiActMenu {
    GuiActMenu {
        visible: 1,
        offer_id: 9,
        role: 2,
        bound_keys: 0,
        anchor_row: 0xFFFE,
        anchor_column: 0xFFFE,
        lead: vec![ActMenuRow::default(), ActMenuRow::default()],
        ..GuiActMenu::default()
    }
}

#[test]
fn an_act_menu_the_protocol_does_not_name_refuses_the_frame() {
    let refused = [
        GuiActMenu {
            visible: 2,
            ..GuiActMenu::default()
        },
        GuiActMenu {
            role: 3,
            ..shown_act_menu()
        },
        GuiActMenu {
            offer_id: 0,
            ..shown_act_menu()
        },
        GuiActMenu {
            lead: vec![ActMenuRow::default(); 3],
            ..shown_act_menu()
        },
        GuiActMenu {
            bound_keys: 2,
            ..shown_act_menu()
        },
        GuiActMenu {
            anchor_row: 0xFFFE,
            anchor_column: 4,
            ..shown_act_menu()
        },
        GuiActMenu {
            anchor_row: 4,
            anchor_column: 0xFFFF,
            ..shown_act_menu()
        },
    ];
    for menu in refused {
        let mut model = Model::new();
        let staged = stage(
            &mut model,
            &Chrome::default(),
            &keyframe(
                1,
                vec![resident_window(1), Command::GuiActMenu(menu.clone())],
            ),
        );
        assert_eq!(
            staged.err(),
            Some(FrameRejectionReason::DecodeFailure),
            "{menu:?}"
        );
    }
    let accepted = [
        shown_act_menu(),
        GuiActMenu {
            anchor_row: 0xFFFF,
            anchor_column: 0xFFFF,
            bound_keys: 1,
            ..shown_act_menu()
        },
        GuiActMenu {
            anchor_row: 12,
            anchor_column: 40,
            ..shown_act_menu()
        },
        // A hidden menu carries nothing else to check.
        GuiActMenu::default(),
    ];
    for menu in accepted {
        let mut model = Model::new();
        let staged = stage(
            &mut model,
            &Chrome::default(),
            &keyframe(
                1,
                vec![resident_window(1), Command::GuiActMenu(menu.clone())],
            ),
        );
        assert!(staged.is_ok(), "{menu:?}");
    }
}

#[test]
fn a_which_key_panel_visible_byte_above_one_refuses_the_frame() {
    let mut model = Model::new();
    let staged = stage(
        &mut model,
        &Chrome::default(),
        &keyframe(
            1,
            vec![
                resident_window(1),
                Command::GuiWhichKeyPanel(GuiWhichKeyPanel {
                    visible: 2,
                    ..GuiWhichKeyPanel::default()
                }),
            ],
        ),
    );
    assert_eq!(staged.err(), Some(FrameRejectionReason::DecodeFailure));
}

#[test]
fn overlay_commands_keep_their_identity_until_a_frame_sends_them_again() {
    let mut model = Model::new();
    let picker = Command::GuiPicker(GuiPicker {
        header: Some(GuiPickerHeader {
            visible: 1,
            activation_generation: 7,
            ..GuiPickerHeader::default()
        }),
        items: Some(vec![
            PickerItem {
                activation_id: 1,
                ..PickerItem::default()
            },
            PickerItem {
                activation_id: 2,
                ..PickerItem::default()
            },
        ]),
        ..GuiPicker::default()
    });
    let selection = |selected_item_id: u32| {
        Command::GuiPickerSelection(GuiPickerSelection {
            activation_generation: 7,
            selected_item_id,
            reserved_zero: 0,
        })
    };
    let overlays = || {
        vec![
            Command::GuiWhichKeyPanel(GuiWhichKeyPanel {
                visible: 1,
                ..GuiWhichKeyPanel::default()
            }),
            Command::GuiMinibuffer(GuiMinibuffer::Visible(MinibufferPanel::default())),
            Command::GuiActMenu(shown_act_menu()),
            Command::GuiPickerPreview(GuiPickerPreview::Visible(Vec::new())),
        ]
    };
    let mut first = vec![resident_window(1), picker.clone()];
    first.extend(overlays());
    let first = stage(&mut model, &Chrome::default(), &keyframe(1, first))
        .unwrap()
        .chrome;
    let empty = Chrome::default();
    assert!(!first.same_which_key_command(&empty));
    assert!(!first.same_minibuffer_command(&empty));
    assert!(!first.same_act_menu_command(&empty));
    assert!(!first.same_picker_command(&empty));
    assert!(!first.same_picker_preview_command(&empty));
    assert!(first.same_picker_selection_command(&empty));
    assert_eq!(first.picker_selection(), None);

    // A frame that sends none of them keeps every one.
    let retained = stage(&mut model, &first, &delta(2, vec![])).unwrap().chrome;
    assert!(retained.same_which_key_command(&first));
    assert!(retained.same_minibuffer_command(&first));
    assert!(retained.same_act_menu_command(&first));
    assert!(retained.same_picker_command(&first));
    assert!(retained.same_picker_preview_command(&first));

    // A selection is its own command: merged into the picker, it leaves the picker command as it was.
    let selected = stage(&mut model, &retained, &delta(3, vec![selection(2)]))
        .unwrap()
        .chrome;
    assert!(selected.same_picker_command(&retained));
    assert!(!selected.same_picker_selection_command(&retained));
    assert_eq!(selected.picker().unwrap().selected_item_id, 2);
    assert_eq!(
        selected.picker_selection().map(|s| s.selected_item_id),
        Some(2)
    );

    // One the picker does not hold is still sent, but changes no row.
    let unknown = stage(&mut model, &selected, &delta(4, vec![selection(9)]))
        .unwrap()
        .chrome;
    assert!(!unknown.same_picker_selection_command(&selected));
    assert_eq!(unknown.picker().unwrap().selected_item_id, 2);

    // The same values sent again are new commands; a new picker command drops the selection.
    let mut again = vec![picker];
    again.extend(overlays());
    let resent = stage(&mut model, &unknown, &delta(5, again))
        .unwrap()
        .chrome;
    assert!(!resent.same_which_key_command(&unknown));
    assert!(!resent.same_minibuffer_command(&unknown));
    assert!(!resent.same_act_menu_command(&unknown));
    assert!(!resent.same_picker_command(&unknown));
    assert!(!resent.same_picker_preview_command(&unknown));
    assert_eq!(resent.picker_selection(), None);

    // Hiding is a change; a closed picker holds no command, selection or preview.
    let hidden = stage(
        &mut model,
        &resent,
        &delta(
            6,
            vec![Command::GuiPicker(GuiPicker::default()), selection(1)],
        ),
    )
    .unwrap()
    .chrome;
    assert!(!hidden.same_picker_command(&resent));
    assert!(hidden.picker().is_none() && hidden.picker_preview().is_none());
    assert_eq!(
        hidden.picker_selection().map(|s| s.selected_item_id),
        Some(1)
    );
}

fn review_node(line: u32, id: &[u8], flags: u8) -> TaskReviewNode {
    TaskReviewNode {
        id: id.to_vec(),
        parent_id: Vec::new(),
        kind: TaskReviewNodeKind::File,
        line,
        flags,
        fields: vec![TaskReviewField {
            role: TaskReviewFieldRole::File,
            state: 0,
            action: 1,
            first_byte: 0,
            last_byte: 4,
            text: b"a.ex".to_vec(),
        }],
    }
}

fn review(
    generation: u64,
    replace: bool,
    selected_line: u32,
    folds: &[u32],
    nodes: Vec<TaskReviewNode>,
) -> Command {
    Command::GuiTaskReview(GuiTaskReview {
        window_id: 1,
        generation,
        offer: 7,
        selected_line,
        closed_groups: folds.iter().map(|&line| TaskReviewFold { line }).collect(),
        replace_nodes: u8::from(replace),
        nodes,
    })
}

#[test]
fn task_review_nodes_keep_their_identity_across_metadata_updates_and_malformed_reviews_are_refused()
{
    let mut model = Model::new();
    let nodes = || vec![review_node(0, b"a", 1), review_node(1, b"b", 0)];
    let first = stage(
        &mut model,
        &Chrome::default(),
        &keyframe(
            1,
            vec![resident_window(1), review(3, true, 1, &[0], nodes())],
        ),
    )
    .unwrap()
    .chrome;
    assert!(!first.same_task_review_nodes(&Chrome::default()));
    assert!(!first.same_task_review_command(&Chrome::default()));

    // A metadata update is a new review command on the very same nodes.
    let moved = stage(
        &mut model,
        &first,
        &delta(2, vec![review(3, false, 0, &[], vec![])]),
    )
    .unwrap()
    .chrome;
    assert!(moved.same_task_review_nodes(&first));
    assert!(!moved.same_task_review_command(&first));
    assert_eq!(moved.task_review().map(|r| r.selected_line), Some(0));

    // A frame that does not send it keeps both; one that replaces the nodes, even with the same ones, holds new nodes.
    let kept = stage(&mut model, &moved, &delta(3, vec![])).unwrap().chrome;
    assert!(kept.same_task_review_nodes(&moved) && kept.same_task_review_command(&moved));
    let replaced = stage(
        &mut model,
        &kept,
        &delta(4, vec![review(3, true, 1, &[], nodes())]),
    )
    .unwrap()
    .chrome;
    assert!(!replaced.same_task_review_nodes(&kept));

    let close = Command::GuiTaskReview(GuiTaskReview {
        selected_line: u32::MAX,
        ..GuiTaskReview::default()
    });
    let refused = |name: &str, command: Command| {
        let mut model = Model::new();
        let base = stage(
            &mut model,
            &Chrome::default(),
            &keyframe(
                1,
                vec![resident_window(1), review(3, true, u32::MAX, &[], nodes())],
            ),
        )
        .unwrap()
        .chrome;
        assert_eq!(
            stage(&mut model, &base, &delta(2, vec![command])).err(),
            Some(FrameRejectionReason::DecodeFailure),
            "{name}"
        );
    };
    let mut bad_field = review_node(0, b"a", 1);
    bad_field.fields[0].action = 5;
    let mut backwards = review_node(0, b"a", 1);
    backwards.fields[0].first_byte = 9;
    refused(
        "replace_nodes 2",
        match review(3, true, u32::MAX, &[], nodes()) {
            Command::GuiTaskReview(mut r) => {
                r.replace_nodes = 2;
                Command::GuiTaskReview(r)
            }
            _ => unreachable!(),
        },
    );
    refused(
        "close naming an offer",
        match close.clone() {
            Command::GuiTaskReview(mut r) => {
                r.offer = 1;
                Command::GuiTaskReview(r)
            }
            _ => unreachable!(),
        },
    );
    refused(
        "close naming a selection",
        match close.clone() {
            Command::GuiTaskReview(mut r) => {
                r.selected_line = 0;
                Command::GuiTaskReview(r)
            }
            _ => unreachable!(),
        },
    );
    refused(
        "open review on window 0",
        match review(3, true, u32::MAX, &[], nodes()) {
            Command::GuiTaskReview(mut r) => {
                r.window_id = 0;
                Command::GuiTaskReview(r)
            }
            _ => unreachable!(),
        },
    );
    refused("action 5", review(3, true, u32::MAX, &[], vec![bad_field]));
    refused(
        "backwards range",
        review(3, true, u32::MAX, &[], vec![backwards]),
    );
    refused(
        "two nodes on one line",
        review(
            3,
            true,
            u32::MAX,
            &[],
            vec![review_node(0, b"a", 1), review_node(0, b"b", 0)],
        ),
    );
    refused(
        "two nodes with one id",
        review(
            3,
            true,
            u32::MAX,
            &[],
            vec![review_node(0, b"a", 1), review_node(1, b"a", 0)],
        ),
    );
    // A fold or selection that names no node is held as sent: the BEAM can send one, and the frontend's document decides what it shows.
    let unnamed = stage(
        &mut model,
        &replaced,
        &delta(5, vec![review(3, false, 9, &[1, 9], vec![])]),
    )
    .unwrap()
    .chrome;
    assert!(unnamed.same_task_review_nodes(&replaced));
    assert_eq!(
        unnamed.task_review().map(|r| r.closed_groups.len()),
        Some(2)
    );

    // A close clears the review and its nodes.
    let closed = stage(&mut model, &unnamed, &delta(6, vec![close]))
        .unwrap()
        .chrome;
    assert!(closed.task_review().is_none() && closed.same_task_review_nodes(&Chrome::default()));
}

#[test]
fn agent_surfaces_are_one_command_until_the_next_and_a_queue_the_protocol_does_not_name_is_refused()
{
    use minga_wire::generated::enums::AgentQueueAction;
    use minga_wire::generated::messages::{
        AgentQueueAttachment, AgentQueueHint, AgentQueueRow, EmptyList,
    };

    let mut model = Model::new();
    let drawer = Command::GuiTasksDrawer(GuiTasksDrawer {
        visible: 1,
        ..GuiTasksDrawer::default()
    });
    let layout = Command::GuiSurfaceLayout(GuiSurfaceLayout {
        placements: Some(vec![]),
    });
    let row = AgentQueueRow {
        id: 1,
        revision: 1,
        kind: 1,
        ..AgentQueueRow::default()
    };
    let queue = |row: AgentQueueRow, action: AgentQueueAction, focused: u8| {
        Command::GuiAgentQueue(GuiAgentQueue {
            visible: 1,
            focused,
            hints: vec![AgentQueueHint {
                action,
                key: b"q".to_vec(),
                label: b"close".to_vec(),
            }],
            pending: vec![row],
            ..GuiAgentQueue::default()
        })
    };
    let help = Command::GuiAgentHelp(GuiAgentHelp::Visible(vec![HelpGroup {
        title: b"Chat".to_vec(),
        bindings: vec![HelpBinding {
            key: b"q".to_vec(),
            description: b"close".to_vec(),
        }],
    }]));
    let all = || {
        vec![
            drawer.clone(),
            layout.clone(),
            queue(row.clone(), AgentQueueAction::Close, 1),
            help.clone(),
        ]
    };

    let first = stage(
        &mut model,
        &Chrome::default(),
        &keyframe(1, [vec![resident_window(1)], all()].concat()),
    )
    .unwrap()
    .chrome;
    let empty = Chrome::default();
    assert!(!first.same_tasks_drawer_command(&empty) && !first.same_surface_layout_command(&empty));
    assert!(!first.same_agent_queue_command(&empty) && !first.same_agent_help_command(&empty));
    let kept = stage(&mut model, &first, &delta(2, vec![])).unwrap().chrome;
    assert!(kept.same_tasks_drawer_command(&first) && kept.same_surface_layout_command(&first));
    assert!(kept.same_agent_queue_command(&first) && kept.same_agent_help_command(&first));
    let resent = stage(&mut model, &kept, &delta(3, all())).unwrap().chrome;
    assert!(!resent.same_tasks_drawer_command(&kept) && !resent.same_surface_layout_command(&kept));
    assert!(!resent.same_agent_queue_command(&kept) && !resent.same_agent_help_command(&kept));
    assert_eq!(resent.agent_queue(), kept.agent_queue());

    for (name, bad) in [
        ("focused 2", queue(row.clone(), AgentQueueAction::Close, 2)),
        (
            "unknown hint action",
            queue(row.clone(), AgentQueueAction::Unknown, 1),
        ),
        (
            "row id 0",
            queue(
                AgentQueueRow {
                    id: 0,
                    ..row.clone()
                },
                AgentQueueAction::Close,
                1,
            ),
        ),
        (
            "row revision 0",
            queue(
                AgentQueueRow {
                    revision: 0,
                    ..row.clone()
                },
                AgentQueueAction::Close,
                1,
            ),
        ),
        (
            "row kind 2",
            queue(
                AgentQueueRow {
                    kind: 2,
                    ..row.clone()
                },
                AgentQueueAction::Close,
                1,
            ),
        ),
        (
            "send now 2",
            queue(
                AgentQueueRow {
                    send_now: 2,
                    ..row.clone()
                },
                AgentQueueAction::Close,
                1,
            ),
        ),
        (
            "visible 2",
            Command::GuiAgentQueue(GuiAgentQueue {
                visible: 2,
                ..GuiAgentQueue::default()
            }),
        ),
        (
            "a record id that is not UTF-8",
            Command::GuiAgentQueue(GuiAgentQueue {
                visible: 1,
                record_id: b"conv\xff".to_vec(),
                ..GuiAgentQueue::default()
            }),
        ),
    ] {
        assert_eq!(
            stage(&mut model, &resent, &delta(4, vec![bad])).err(),
            Some(FrameRejectionReason::DecodeFailure),
            "{name}"
        );
    }

    // A hidden queue is never checked beyond its visibility.
    let hidden = stage(
        &mut model,
        &resent,
        &delta(
            4,
            vec![Command::GuiAgentQueue(GuiAgentQueue {
                visible: 0,
                focused: 9,
                ..GuiAgentQueue::default()
            })],
        ),
    )
    .unwrap()
    .chrome;
    assert!(hidden.agent_queue().is_none());

    // The shared empty state is held as sent, as every `empty_list` is.
    let lenient_empty = stage(
        &mut model,
        &hidden,
        &delta(
            5,
            vec![Command::GuiAgentQueue(GuiAgentQueue {
                visible: 1,
                empty: EmptyList {
                    title: b"\xff".to_vec(),
                    ..EmptyList::default()
                },
                ..GuiAgentQueue::default()
            })],
        ),
    )
    .unwrap()
    .chrome;
    assert_eq!(
        lenient_empty.agent_queue().map(|q| q.empty.title.clone()),
        Some(b"\xff".to_vec())
    );
    let hidden = lenient_empty;

    // Display text that is not UTF-8 is held as sent: the queue's header, hints and rows, and agent help. Only the record id, which queue actions echo to the BEAM, must be UTF-8.
    let display_queue = Command::GuiAgentQueue(GuiAgentQueue {
        visible: 1,
        record_id: b"conversation".to_vec(),
        title: b"\xff".to_vec(),
        summary: b"\xfe".to_vec(),
        removed_note: b"\xc0".to_vec(),
        hints: vec![AgentQueueHint {
            action: AgentQueueAction::Close,
            key: b"\xff".to_vec(),
            label: b"\xfe".to_vec(),
        }],
        pending: vec![AgentQueueRow {
            label: b"\xc0".to_vec(),
            preview: b"bad \xff\xfe text \xc0".to_vec(),
            attachments: vec![AgentQueueAttachment {
                label: b"\xc0".to_vec(),
            }],
            ..row.clone()
        }],
        ..GuiAgentQueue::default()
    });
    let display_help = GuiAgentHelp::Visible(vec![HelpGroup {
        title: b"\xc0".to_vec(),
        bindings: vec![HelpBinding {
            key: b"\xfe".to_vec(),
            description: b"\xff".to_vec(),
        }],
    }]);
    let shown = stage(
        &mut model,
        &hidden,
        &delta(
            6,
            vec![
                display_queue.clone(),
                Command::GuiAgentHelp(display_help.clone()),
            ],
        ),
    )
    .unwrap()
    .chrome;
    let Command::GuiAgentQueue(sent_queue) = &display_queue else {
        unreachable!()
    };
    assert_eq!(shown.agent_queue(), Some(sent_queue));
    assert_eq!(shown.agent_help(), Some(&display_help));

    // A keyframe that sends none leaves none.
    let cleared = stage(&mut model, &shown, &keyframe(7, vec![resident_window(1)]))
        .unwrap()
        .chrome;
    assert!(
        cleared.tasks_drawer().is_none()
            && cleared.surface_layout().is_none()
            && cleared.agent_help().is_none()
    );
    assert!(cleared.same_surface_layout_command(&Chrome::default()));
}

fn completion(generation: u32, ids: &[&[u8]]) -> Command {
    Command::GuiCompletion(GuiCompletion {
        visible: 1,
        cursor_row: 3,
        cursor_col: 4,
        items: ids
            .iter()
            .map(|id| CompletionItem {
                id: id.to_vec(),
                label: id.to_vec(),
                ..CompletionItem::default()
            })
            .collect(),
        selected_item_id: ids.first().map_or_else(Vec::new, |id| id.to_vec()),
        generation,
        ..GuiCompletion::default()
    })
}

/// `documentation` as `RichLineEncoder` writes one plain line of `text`.
fn rich_line(style: u8, link_id: Option<u16>, text: &[u8]) -> Vec<u8> {
    let mut bytes = vec![0, 1, 0, 0, 1, style];
    if let Some(id) = link_id {
        bytes.extend_from_slice(&id.to_be_bytes());
    }
    bytes.extend_from_slice(&(text.len() as u16).to_be_bytes());
    bytes.extend_from_slice(text);
    bytes
}

fn completion_selection(generation: u32, id: &[u8], documentation: Vec<u8>) -> Command {
    Command::GuiCompletionSelection(GuiCompletionSelection {
        generation,
        selected_item_id: id.to_vec(),
        documentation,
    })
}

#[test]
fn completion_selection_lands_only_on_the_completion_of_its_generation_that_holds_its_item() {
    let mut model = Model::new();
    let first = stage(
        &mut model,
        &Chrome::default(),
        &keyframe(1, vec![resident_window(1), completion(7, &[b"a", b"b"])]),
    )
    .unwrap()
    .chrome;
    assert!(first.is_open(SurfaceKind::Completion));
    assert!(!first.same_completion_command(&Chrome::default()));
    assert!(first.same_completion_selection_command(&Chrome::default()));
    let held = first.completion().unwrap();
    assert_eq!(held.completion.selected_item_id, b"a");
    assert!(held.documentation.is_empty());

    // A selection of the same generation for an item the list holds merges into the completion and keeps its command.
    let selected = stage(
        &mut model,
        &first,
        &delta(
            2,
            vec![completion_selection(7, b"b", rich_line(0, None, b"docs"))],
        ),
    )
    .unwrap()
    .chrome;
    assert!(selected.same_completion_command(&first));
    assert!(!selected.same_completion_selection_command(&first));
    let merged = selected.completion().unwrap();
    assert_eq!(merged.completion.selected_item_id, b"b");
    assert_eq!(merged.documentation.len(), 1);
    assert_eq!(merged.documentation[0].segments[0].text, b"docs");
    assert_eq!(
        selected.completion_selection().unwrap().selected_item_id,
        b"b"
    );

    // Another generation, or an item the list does not hold, is still sent but changes nothing it shows.
    for (seq, generation, id) in [(3, 8, &b"a"[..]), (4, 7, &b"z"[..])] {
        let stale = stage(
            &mut model,
            &selected,
            &delta(seq, vec![completion_selection(generation, id, Vec::new())]),
        )
        .unwrap()
        .chrome;
        assert!(!stale.same_completion_selection_command(&selected));
        assert_eq!(stale.completion(), selected.completion());
        assert_eq!(
            stale.completion_selection().unwrap().selected_item_id,
            id.to_vec()
        );
        // The model moves with the frame either way, so later frames base on it.
        if seq == 4 {
            // A new completion command is a new command and drops the selection.
            let resent = stage(
                &mut model,
                &stale,
                &delta(5, vec![completion(7, &[b"a", b"b"])]),
            )
            .unwrap()
            .chrome;
            assert!(!resent.same_completion_command(&stale));
            assert!(resent.completion_selection().is_none());
            assert_eq!(
                resent.completion().unwrap().completion.selected_item_id,
                b"a"
            );

            // A hidden completion holds nothing; a selection after it is held but lands nowhere.
            let hidden = stage(
                &mut model,
                &resent,
                &delta(
                    6,
                    vec![
                        Command::GuiCompletion(GuiCompletion::default()),
                        completion_selection(7, b"a", Vec::new()),
                    ],
                ),
            )
            .unwrap()
            .chrome;
            assert!(!hidden.is_open(SurfaceKind::Completion));
            assert!(hidden.completion().is_none());
            assert!(!hidden.same_completion_command(&resent));
            assert!(hidden.completion_selection().is_some());

            // Documentation that does not decode, or links a footer action, refuses the frame.
            for documentation in [vec![0, 1, 0], rich_line(14, Some(1), b"x")] {
                assert_eq!(
                    stage(
                        &mut model,
                        &hidden,
                        &delta(7, vec![completion_selection(7, b"a", documentation)]),
                    )
                    .unwrap_err(),
                    FrameRejectionReason::DecodeFailure
                );
            }

            // A selected item id that is not UTF-8 refuses the frame.
            assert_eq!(
                stage(
                    &mut model,
                    &hidden,
                    &delta(7, vec![completion_selection(7, &[0xFF], Vec::new())]),
                )
                .unwrap_err(),
                FrameRejectionReason::DecodeFailure
            );

            // A keyframe that sends no completion clears it.
            let cleared = stage(&mut model, &resent, &keyframe(7, vec![resident_window(1)]))
                .unwrap()
                .chrome;
            assert!(cleared.completion().is_none() && cleared.completion_selection().is_none());
        }
    }
}

fn hover_popup(text: &[u8]) -> Command {
    Command::GuiHoverPopup(GuiHoverPopup::Visible(HoverPopup {
        anchor_row: 2,
        anchor_col: 5,
        lines: rich_lines::decode_lines(&rich_line(0, None, text)).unwrap(),
        ..HoverPopup::default()
    }))
}

fn hover_offer(offer_id: u64) -> Command {
    Command::GuiHoverAction(GuiHoverAction::Offer(HoverOffer {
        offer_id,
        flags: 0x01,
        open_label: b"Open".to_vec(),
        ..HoverOffer::default()
    }))
}

#[test]
fn hover_action_merges_into_the_open_popup_whatever_its_place_in_the_frame() {
    let mut model = Model::new();
    let empty = Chrome::default();
    let offer_of = |chrome: &Chrome| {
        chrome
            .hover()
            .and_then(|h| h.offer.as_ref().map(|o| o.offer_id))
    };

    // An action with no popup open is ignored.
    let alone = stage(
        &mut model,
        &empty,
        &keyframe(1, vec![resident_window(1), hover_offer(5)]),
    )
    .unwrap()
    .chrome;
    assert!(alone.hover().is_none() && alone.same_hover_command(&empty));

    // An action before its popup in one frame still lands on it.
    let shown = stage(
        &mut model,
        &alone,
        &delta(2, vec![hover_offer(9), hover_popup(b"one")]),
    )
    .unwrap()
    .chrome;
    assert!(shown.is_open(SurfaceKind::Hover));
    assert_eq!(offer_of(&shown), Some(9));
    assert_eq!(
        shown.hover().unwrap().popup.lines[0].segments[0].text,
        b"one"
    );

    // A popup command without an action keeps the earlier offer.
    let moved = stage(&mut model, &shown, &delta(3, vec![hover_popup(b"two")]))
        .unwrap()
        .chrome;
    assert!(!moved.same_hover_command(&shown));
    assert_eq!(offer_of(&moved), Some(9));

    // An action alone replaces the offer on the open popup; no offer clears it.
    let replaced = stage(&mut model, &moved, &delta(4, vec![hover_offer(11)]))
        .unwrap()
        .chrome;
    assert_eq!(offer_of(&replaced), Some(11));
    assert_eq!(
        replaced.hover().unwrap().popup,
        moved.hover().unwrap().popup
    );
    let cleared = stage(
        &mut model,
        &replaced,
        &delta(5, vec![Command::GuiHoverAction(GuiHoverAction::NoOffer)]),
    )
    .unwrap()
    .chrome;
    assert!(cleared.hover().is_some() && offer_of(&cleared).is_none());

    // A frame with no hover command keeps the very hover.
    let kept = stage(&mut model, &cleared, &delta(6, vec![]))
        .unwrap()
        .chrome;
    assert!(kept.same_hover_command(&cleared));

    // A hidden popup hides it, its offer with it, and a later popup starts without one.
    let hidden = stage(
        &mut model,
        &kept,
        &delta(
            7,
            vec![
                hover_offer(12),
                Command::GuiHoverPopup(GuiHoverPopup::Hidden),
            ],
        ),
    )
    .unwrap()
    .chrome;
    assert!(hidden.hover().is_none() && !hidden.is_open(SurfaceKind::Hover));
    let reopened = stage(&mut model, &hidden, &delta(8, vec![hover_popup(b"three")]))
        .unwrap()
        .chrome;
    assert!(offer_of(&reopened).is_none());

    // A link to a footer action refuses the frame: link ids start at 2, and 0 and 1 name Open and Actions.
    let footer_link = Command::GuiHoverPopup(GuiHoverPopup::Visible(HoverPopup {
        lines: rich_lines::decode_lines(&rich_line(15, Some(0), b"x")).unwrap(),
        ..HoverPopup::default()
    }));
    assert_eq!(
        stage(&mut model, &reopened, &delta(9, vec![footer_link])).unwrap_err(),
        FrameRejectionReason::DecodeFailure
    );

    // Offer 0 and an unknown flag are accepted and held as sent: only Swift's retired decoder refused them.
    let unknown_flag = Command::GuiHoverAction(GuiHoverAction::Offer(HoverOffer {
        offer_id: 3,
        flags: 0x20,
        ..HoverOffer::default()
    }));
    let zero = stage(&mut model, &reopened, &delta(9, vec![hover_offer(0)]))
        .unwrap()
        .chrome;
    assert_eq!(offer_of(&zero), Some(0));
    let flagged = stage(&mut model, &zero, &delta(10, vec![unknown_flag]))
        .unwrap()
        .chrome;
    assert_eq!(
        flagged
            .hover()
            .and_then(|h| h.offer.as_ref())
            .map(|o| o.flags),
        Some(0x20)
    );

    // A keyframe that sends no hover clears it.
    let after = stage(
        &mut model,
        &flagged,
        &keyframe(11, vec![resident_window(1)]),
    )
    .unwrap()
    .chrome;
    assert!(after.hover().is_none());
}

#[test]
fn signature_help_and_float_popup_replace_per_command_and_clear_on_keyframe() {
    let mut model = Model::new();
    let help = || {
        Command::GuiSignatureHelp(GuiSignatureHelp::Visible(SignatureHelp {
            anchor_row: 1,
            active_parameter: 1,
            signatures: vec![Signature {
                label: b"f(a, b)".to_vec(),
                ..Signature::default()
            }],
            ..SignatureHelp::default()
        }))
    };
    let popup = || {
        Command::GuiFloatPopup(GuiFloatPopup::Visible(FloatPopup {
            width: 40,
            height: 10,
            title: b"*Help*".to_vec(),
            lines: vec![b"line".to_vec()],
        }))
    };
    let first = stage(
        &mut model,
        &Chrome::default(),
        &keyframe(1, vec![resident_window(1), help(), popup()]),
    )
    .unwrap()
    .chrome;
    assert!(first.is_open(SurfaceKind::SignatureHelp) && first.is_open(SurfaceKind::FloatPopup));
    assert_eq!(
        first.signature_help().unwrap().signatures[0].label,
        b"f(a, b)"
    );
    assert_eq!(first.float_popup().unwrap().title, b"*Help*");

    let kept = stage(&mut model, &first, &delta(2, vec![])).unwrap().chrome;
    assert!(kept.same_signature_help_command(&first) && kept.same_float_popup_command(&first));

    let resent = stage(&mut model, &kept, &delta(3, vec![help(), popup()]))
        .unwrap()
        .chrome;
    assert!(!resent.same_signature_help_command(&kept) && !resent.same_float_popup_command(&kept));

    let hidden = stage(
        &mut model,
        &resent,
        &delta(
            4,
            vec![
                Command::GuiSignatureHelp(GuiSignatureHelp::Hidden),
                Command::GuiFloatPopup(GuiFloatPopup::Hidden),
            ],
        ),
    )
    .unwrap()
    .chrome;
    assert!(hidden.signature_help().is_none() && hidden.float_popup().is_none());
    assert!(
        !hidden.is_open(SurfaceKind::SignatureHelp) && !hidden.is_open(SurfaceKind::FloatPopup)
    );

    let cleared = stage(&mut model, &resent, &keyframe(5, vec![resident_window(1)]))
        .unwrap()
        .chrome;
    assert!(cleared.signature_help().is_none() && cleared.float_popup().is_none());
}

mod sidebar {
    use minga_wire::generated::enums::{FrameRejectionReason, GitToastAction, GitToastLevel};
    use minga_wire::generated::messages::{
        EmptyList, EmptyListAction, GitStatusEntry, GitToast, GuiGitStatus,
    };
    use minga_wire::hand::gui_file_tree::{FileTreeRow, GuiFileTree, TreeState};
    use minga_wire::hand::gui_file_tree_selection::GuiFileTreeSelection;
    use minga_wire::hand::gui_observatory::{
        GuiObservatory, ObservatoryHeader, ObservatoryNode, ObservatorySparkline,
    };
    use minga_wire::hand::gui_sidebars::{GuiSidebars, Sidebar};
    use std::sync::Arc;

    use super::*;

    fn tree(generation: u32, state: TreeState, ids: &[&[u8]]) -> GuiFileTree {
        GuiFileTree {
            tree_flags: 0x01,
            tree_state: state,
            generation,
            selected_id: ids.first().map_or_else(Vec::new, |id| id.to_vec()),
            root: b"/project".to_vec(),
            tree_width: 30,
            rows: ids
                .iter()
                .map(|id| FileTreeRow {
                    id: id.to_vec(),
                    name: id.to_vec(),
                    ..FileTreeRow::default()
                })
                .collect(),
            ..GuiFileTree::default()
        }
    }

    fn file_tree(generation: u32, ids: &[&[u8]]) -> Command {
        Command::GuiFileTree(tree(generation, TreeState::Ready, ids))
    }

    fn selection(generation: u32, id: &[u8], focused: bool) -> Command {
        Command::GuiFileTreeSelection(GuiFileTreeSelection {
            flags: u8::from(focused),
            generation,
            selected_id: id.to_vec(),
        })
    }

    #[test]
    fn a_file_tree_selection_lands_only_on_the_tree_of_its_generation() {
        let mut model = Model::new();
        let first = stage(
            &mut model,
            &Chrome::default(),
            &keyframe(1, vec![resident_window(1), file_tree(5, &[b"a", b"b"])]),
        )
        .unwrap()
        .chrome;
        assert!(first.is_open(SurfaceKind::FileTree));
        assert!(!first.same_file_tree_command(&Chrome::default()));
        assert!(first.same_file_tree_selection_command(&Chrome::default()));
        let held = first.file_tree().unwrap();
        assert_eq!(
            (held.selected_id.as_slice(), held.focused),
            (&b"a"[..], false)
        );

        // A selection of the tree's generation for a row it holds moves the selection and focus and keeps the command.
        let selected = stage(
            &mut model,
            &first,
            &delta(2, vec![selection(5, b"b", true)]),
        )
        .unwrap()
        .chrome;
        assert!(selected.same_file_tree_command(&first));
        assert!(!selected.same_file_tree_selection_command(&first));
        let merged = selected.file_tree().unwrap();
        assert_eq!(
            (merged.selected_id.as_slice(), merged.focused),
            (&b"b"[..], true)
        );
        assert!(Arc::ptr_eq(&merged.tree, &held.tree));

        // Another generation leaves the tree as it was; the selection is still held, so the shell discards its local preview.
        let stale = stage(
            &mut model,
            &selected,
            &delta(3, vec![selection(4, b"a", false)]),
        )
        .unwrap()
        .chrome;
        assert_eq!(stale.file_tree(), selected.file_tree());
        assert!(!stale.same_file_tree_selection_command(&selected));
        assert_eq!(stale.file_tree_selection().unwrap().generation, 4);

        // An id the tree does not hold still moves focus, and keeps the selected row.
        let unheld = stage(
            &mut model,
            &stale,
            &delta(4, vec![selection(5, b"zz", false)]),
        )
        .unwrap()
        .chrome;
        let kept = unheld.file_tree().unwrap();
        assert_eq!(
            (kept.selected_id.as_slice(), kept.focused),
            (&b"b"[..], false)
        );
        assert!(unheld.same_file_tree_command(&first));

        // A new tree command is a new command and drops the selection, even with the same bytes; a selection after it in the frame lands on it.
        let resent = stage(
            &mut model,
            &unheld,
            &delta(
                5,
                vec![file_tree(6, &[b"a", b"b"]), selection(6, b"b", true)],
            ),
        )
        .unwrap()
        .chrome;
        assert!(!resent.same_file_tree_command(&unheld));
        assert_eq!(resent.file_tree().unwrap().selected_id, b"b");
        let plain = stage(
            &mut model,
            &resent,
            &delta(6, vec![file_tree(6, &[b"a", b"b"])]),
        )
        .unwrap()
        .chrome;
        assert!(plain.file_tree_selection().is_none());
        assert_eq!(plain.file_tree().unwrap().selected_id, b"a");

        // A hidden tree is held with its root, so the shell keeps the project root; a selection does not land on it.
        let hidden = stage(
            &mut model,
            &plain,
            &delta(
                7,
                vec![
                    Command::GuiFileTree(tree(0, TreeState::Hidden, &[])),
                    selection(0, b"", true),
                ],
            ),
        )
        .unwrap()
        .chrome;
        assert!(!hidden.is_open(SurfaceKind::FileTree));
        let hidden_tree = hidden.file_tree().unwrap();
        assert!(!hidden_tree.visible() && !hidden_tree.focused);
        assert_eq!(hidden_tree.tree.root, b"/project");
        assert!(hidden.file_tree_selection().is_some());

        // An empty list on anything but an empty folder refuses the frame.
        let mut stray = tree(8, TreeState::Ready, &[b"a"]);
        stray.empty_list = Some(EmptyList::default());
        assert_eq!(
            stage(
                &mut model,
                &hidden,
                &delta(8, vec![Command::GuiFileTree(stray)])
            )
            .unwrap_err(),
            FrameRejectionReason::DecodeFailure
        );
        let mut empty = tree(8, TreeState::Empty, &[]);
        empty.empty_list = Some(EmptyList {
            title: b"notes/ is empty.".to_vec(),
            ..EmptyList::default()
        });
        empty.close_hint = Some(EmptyListAction {
            id: b"tree_close:8".to_vec(),
            ..EmptyListAction::default()
        });
        let folder = stage(
            &mut model,
            &hidden,
            &delta(8, vec![Command::GuiFileTree(empty)]),
        )
        .unwrap()
        .chrome;
        assert!(folder.file_tree().unwrap().tree.close_hint.is_some());

        // A keyframe that sends no tree leaves none.
        let cleared = stage(&mut model, &folder, &keyframe(9, vec![resident_window(1)]))
            .unwrap()
            .chrome;
        assert!(cleared.file_tree().is_none() && cleared.file_tree_selection().is_none());
    }

    fn git_status(panel_id: u64, sections: &[u8]) -> GuiGitStatus {
        GuiGitStatus {
            syncing: 1,
            branch: b"main".to_vec(),
            entries: sections
                .iter()
                .map(|section| GitStatusEntry {
                    section: *section,
                    path: format!("file{section}").into_bytes(),
                    ..GitStatusEntry::default()
                })
                .collect(),
            toast: GitToast {
                present: 1,
                level: GitToastLevel::Error,
                action: GitToastAction::PullAndRetry,
                message: b"rejected".to_vec(),
                id: 9,
            },
            panel_id,
            commit_target_id: panel_id,
            ..GuiGitStatus::default()
        }
    }

    #[test]
    fn git_status_is_held_shown_or_hidden_by_panel_id_and_warns_for_unknown_sections() {
        let mut model = Model::new();
        // A hidden panel still carries its toast and syncing state; it draws no entries, so it warns about none.
        let hidden = stage(
            &mut model,
            &Chrome::default(),
            &keyframe(
                1,
                vec![
                    resident_window(1),
                    Command::GuiGitStatus(git_status(0, &[0, 9])),
                ],
            ),
        )
        .unwrap()
        .chrome;
        let held = hidden.git_status().unwrap();
        assert!(!held.visible());
        assert_eq!((held.status.syncing, held.status.toast.id), (1, 9));
        assert!(held.warnings.is_empty());

        // A shown panel keeps the entries of sections it draws and warns once for each it drops; a section the frontend does not draw is not refused.
        let shown = stage(
            &mut model,
            &hidden,
            &delta(
                2,
                vec![Command::GuiGitStatus(git_status(4, &[0, 1, 7, 3, 200]))],
            ),
        )
        .unwrap()
        .chrome;
        let status = shown.git_status().unwrap();
        assert!(status.visible() && !shown.same_git_status_command(&hidden));
        assert_eq!(
            status
                .status
                .entries
                .iter()
                .map(|e| e.section)
                .collect::<Vec<_>>(),
            vec![0, 1, 3]
        );
        assert_eq!(
            status.warnings,
            vec![
                "Invalid git status section: 7".to_string(),
                "Invalid git status section: 200".to_string()
            ]
        );
        let kept = stage(&mut model, &shown, &delta(3, vec![])).unwrap().chrome;
        assert!(kept.same_git_status_command(&shown));

        // Display text that is not UTF-8 is held as sent: the branch, the last commit message and the toast message.
        let mut display = git_status(4, &[1]);
        display.branch = vec![b'm', 0xFF];
        display.last_commit_message = b"fix \xc0 it".to_vec();
        display.toast.present = 1;
        display.toast.message = vec![0xFE];
        let shown = stage(
            &mut model,
            &kept,
            &delta(4, vec![Command::GuiGitStatus(display.clone())]),
        )
        .unwrap()
        .chrome;
        assert_eq!(shown.git_status().unwrap().status, display);
        let kept = stage(
            &mut model,
            &shown,
            &delta(5, vec![Command::GuiGitStatus(git_status(4, &[]))]),
        )
        .unwrap()
        .chrome;

        // Values only Swift's retired decoder refused are accepted: a syncing byte above 1, a toast present byte above 1 (which carries no toast), and a panel without a commit target or the reverse.
        let mut syncing = git_status(4, &[]);
        syncing.syncing = 2;
        let mut present = git_status(4, &[]);
        present.toast.present = 2;
        let mut unpaired = git_status(4, &[]);
        unpaired.commit_target_id = 0;
        let mut target_only = git_status(0, &[]);
        target_only.commit_target_id = 9;
        let mut held = kept;
        for (seq, status) in (6..).zip([syncing, present, unpaired, target_only]) {
            held = stage(
                &mut model,
                &held,
                &delta(seq, vec![Command::GuiGitStatus(status.clone())]),
            )
            .unwrap()
            .chrome;
            assert_eq!(held.git_status().unwrap().status, status);
        }

        let cleared = stage(&mut model, &held, &keyframe(10, vec![resident_window(1)]))
            .unwrap()
            .chrome;
        assert!(cleared.git_status().is_none());
    }

    fn observatory(visible: u8, pids: &[&[u8]], sparklines: &[(&[u8], u16)]) -> GuiObservatory {
        GuiObservatory {
            header: Some(ObservatoryHeader {
                visible,
                node_count: pids.len() as u16,
            }),
            nodes: pids
                .iter()
                .map(|pid| ObservatoryNode {
                    pid: pid.to_vec(),
                    ..ObservatoryNode::default()
                })
                .collect(),
            sparklines: sparklines
                .iter()
                .map(|(pid, sample)| ObservatorySparkline {
                    pid: pid.to_vec(),
                    samples: vec![*sample],
                })
                .collect(),
        }
    }

    #[test]
    fn sidebars_and_the_observatory_are_one_command_until_the_next_and_a_keyframe_clears_them() {
        let mut model = Model::new();
        let sidebars = GuiSidebars {
            active_id: b"git".to_vec(),
            sidebars: vec![Sidebar {
                id: b"git".to_vec(),
                semantic_kind: b"git_status".to_vec(),
                flags: 0x01,
                ..Sidebar::default()
            }],
        };
        let first = stage(
            &mut model,
            &Chrome::default(),
            &keyframe(
                1,
                vec![
                    resident_window(1),
                    Command::GuiSidebars(sidebars.clone()),
                    Command::GuiObservatory(observatory(
                        1,
                        &[b"<0.1.0>", b"<0.2.0>"],
                        &[(b"<0.1.0>", 1), (b"<0.9.0>", 2), (b"<0.1.0>", 3)],
                    )),
                ],
            ),
        )
        .unwrap()
        .chrome;
        assert!(first.is_open(SurfaceKind::Sidebar));
        assert_eq!(first.sidebars(), Some(&sidebars));
        // The last sparkline sent for a pid is its node's; a node with none has no samples.
        let shown = first.observatory().unwrap();
        assert_eq!((shown.samples(0), shown.samples(1)), (&[3][..], &[][..]));

        let kept = stage(&mut model, &first, &delta(2, vec![])).unwrap().chrome;
        assert!(kept.same_sidebars_command(&first) && kept.same_observatory_command(&first));
        let resent = stage(
            &mut model,
            &kept,
            &delta(3, vec![Command::GuiSidebars(sidebars.clone())]),
        )
        .unwrap()
        .chrome;
        assert!(!resent.same_sidebars_command(&kept) && resent.same_observatory_command(&kept));

        // A hidden Observatory, or one with no header, holds nothing.
        let mut previous = resent.clone();
        for (seq, hidden) in [
            (4, observatory(0, &[], &[])),
            (5, GuiObservatory::default()),
        ] {
            let closed = stage(
                &mut model,
                &previous,
                &delta(seq, vec![Command::GuiObservatory(hidden)]),
            )
            .unwrap()
            .chrome;
            assert!(closed.observatory().is_none());
            previous = closed;
        }

        // A header that counts other than the nodes sent refuses the frame.
        let mut miscounted = observatory(1, &[b"<0.1.0>"], &[]);
        miscounted.header.as_mut().unwrap().node_count = 2;
        assert_eq!(
            stage(
                &mut model,
                &previous,
                &delta(6, vec![Command::GuiObservatory(miscounted)])
            )
            .unwrap_err(),
            FrameRejectionReason::DecodeFailure
        );

        let cleared = stage(
            &mut model,
            &previous,
            &keyframe(6, vec![resident_window(1)]),
        )
        .unwrap()
        .chrome;
        assert!(cleared.sidebars().is_none() && cleared.observatory().is_none());
        assert!(!cleared.is_open(SurfaceKind::Sidebar));
    }

    /// Bytes that are not UTF-8.
    const NOT_UTF8: &[u8] = &[b'a', 0xFF];

    /// Stages a keyframe holding a ready tree of rows `a` and `b` and then `command`, and returns the core's verdict.
    fn staged_after_a_tree(command: Command) -> Result<Chrome, FrameRejectionReason> {
        stage(
            &mut Model::new(),
            &Chrome::default(),
            &keyframe(
                1,
                vec![resident_window(1), file_tree(5, &[b"a", b"b"]), command],
            ),
        )
        .map(|staged| staged.chrome)
    }

    fn refuses(command: Command) {
        assert_eq!(
            staged_after_a_tree(command).unwrap_err(),
            FrameRejectionReason::DecodeFailure
        );
    }

    fn tree_with(edit: impl FnOnce(&mut GuiFileTree)) -> Command {
        let mut tree = tree(6, TreeState::Ready, &[b"a", b"b"]);
        edit(&mut tree);
        Command::GuiFileTree(tree)
    }

    /// Filesystem paths the BEAM sends as the filesystem's bytes, which the core holds as sent so the frame commits.
    #[test]
    fn file_tree_paths_that_are_not_utf8_are_held_as_sent() {
        let tree = tree_with(|tree| {
            tree.selected_id = NOT_UTF8.to_vec();
            tree.root = NOT_UTF8.to_vec();
            tree.rows[1].id = NOT_UTF8.to_vec();
            tree.rows[1].path = NOT_UTF8.to_vec();
            tree.rows[1].rel_path = NOT_UTF8.to_vec();
        });
        let held = staged_after_a_tree(tree.clone()).unwrap();
        let Command::GuiFileTree(tree) = tree else {
            unreachable!()
        };
        assert_eq!(*held.file_tree().unwrap().tree, tree);
        assert_eq!(held.file_tree().unwrap().selected_id, NOT_UTF8);
    }

    #[test]
    fn a_file_tree_selection_of_a_row_whose_id_is_not_utf8_lands() {
        let mut model = Model::new();
        let shown = stage(
            &mut model,
            &Chrome::default(),
            &keyframe(1, vec![resident_window(1), file_tree(5, &[b"a", NOT_UTF8])]),
        )
        .unwrap()
        .chrome;
        let selected = stage(
            &mut model,
            &shown,
            &delta(2, vec![selection(5, NOT_UTF8, true)]),
        )
        .unwrap()
        .chrome;
        assert_eq!(selected.file_tree().unwrap().selected_id, NOT_UTF8);
        assert_eq!(
            selected.file_tree_selection().unwrap().selected_id,
            NOT_UTF8
        );
    }

    #[test]
    fn git_status_paths_that_are_not_utf8_are_held_as_sent() {
        let mut status = git_status(4, &[1]);
        status.entry_base_path = NOT_UTF8.to_vec();
        status.entries[0].path = NOT_UTF8.to_vec();
        let held = staged_after_a_tree(Command::GuiGitStatus(status.clone())).unwrap();
        assert_eq!(held.git_status().unwrap().status, status);
    }

    #[test]
    fn a_file_tree_close_hint_id_that_is_not_utf8_refuses_the_frame() {
        refuses(tree_with(|tree| {
            tree.close_hint = Some(EmptyListAction {
                id: NOT_UTF8.to_vec(),
                key: b"q".to_vec(),
                label: b"close".to_vec(),
            });
        }));
    }

    fn sidebars_with(edit: impl FnOnce(&mut GuiSidebars)) -> Command {
        let mut sidebars = GuiSidebars {
            active_id: b"git".to_vec(),
            sidebars: vec![Sidebar {
                id: b"git".to_vec(),
                semantic_kind: b"git_status".to_vec(),
                flags: 0x01,
                ..Sidebar::default()
            }],
        };
        edit(&mut sidebars);
        Command::GuiSidebars(sidebars)
    }

    #[test]
    fn a_sidebar_host_active_id_that_is_not_utf8_refuses_the_frame() {
        refuses(sidebars_with(|host| host.active_id = NOT_UTF8.to_vec()));
    }

    #[test]
    fn a_sidebar_id_that_is_not_utf8_refuses_the_frame() {
        refuses(sidebars_with(|host| {
            host.sidebars[0].id = NOT_UTF8.to_vec()
        }));
    }

    #[test]
    fn an_observatory_pid_that_is_not_utf8_refuses_the_frame() {
        let mut shown = observatory(1, &[b"<0.1.0>"], &[]);
        shown.nodes[0].pid = NOT_UTF8.to_vec();
        refuses(Command::GuiObservatory(shown));
    }

    #[test]
    fn an_observatory_parent_pid_that_is_not_utf8_refuses_the_frame() {
        let mut shown = observatory(1, &[b"<0.1.0>"], &[]);
        shown.nodes[0].parent_pid = NOT_UTF8.to_vec();
        refuses(Command::GuiObservatory(shown));
    }

    #[test]
    fn sidebar_display_text_that_is_not_utf8_is_held_as_sent() {
        let tree = tree_with(|tree| {
            tree.rows[1].name = NOT_UTF8.to_vec();
            tree.rows[1].icon = NOT_UTF8.to_vec();
            tree.rows[1].editing_text = NOT_UTF8.to_vec();
            tree.error_reason = NOT_UTF8.to_vec();
            tree.close_hint = Some(EmptyListAction {
                id: b"tree_close:6".to_vec(),
                key: NOT_UTF8.to_vec(),
                label: NOT_UTF8.to_vec(),
            });
        });
        let host = sidebars_with(|host| {
            host.sidebars[0].display_name = NOT_UTF8.to_vec();
            host.sidebars[0].icon = NOT_UTF8.to_vec();
            host.sidebars[0].semantic_kind = NOT_UTF8.to_vec();
        });
        let mut shown = observatory(1, &[b"<0.1.0>"], &[(NOT_UTF8, 4)]);
        shown.nodes[0].name = NOT_UTF8.to_vec();
        let held = stage(
            &mut Model::new(),
            &Chrome::default(),
            &keyframe(
                1,
                vec![
                    resident_window(1),
                    tree.clone(),
                    host.clone(),
                    Command::GuiObservatory(shown.clone()),
                ],
            ),
        )
        .unwrap()
        .chrome;
        let Command::GuiFileTree(tree) = tree else {
            unreachable!()
        };
        let Command::GuiSidebars(host) = host else {
            unreachable!()
        };
        assert_eq!(*held.file_tree().unwrap().tree, tree);
        assert_eq!(held.sidebars(), Some(&host));
        assert_eq!(held.observatory().unwrap().observatory, shown);
    }
}

mod drawers {
    use minga_wire::generated::messages::{
        DiagnosticsDrawerRow, GuiDiagnosticsDrawer, GuiOutputDrawer, GuiQuickfixDrawer,
        OutputDrawerRow, QuickfixDrawerRow,
    };
    use std::sync::Arc;

    use super::*;

    fn diagnostic(id: u64) -> DiagnosticsDrawerRow {
        DiagnosticsDrawerRow {
            id,
            severity: 1,
            message: format!("problem {id}").into_bytes(),
            ..DiagnosticsDrawerRow::default()
        }
    }

    fn diagnostics(offer: u64, selected_id: u64, rows: Option<Vec<u64>>) -> Command {
        Command::GuiDiagnosticsDrawer(GuiDiagnosticsDrawer {
            offer,
            selected_id,
            title: b"Diagnostics".to_vec(),
            replace_rows: u8::from(rows.is_some()),
            rows: rows
                .unwrap_or_default()
                .into_iter()
                .map(diagnostic)
                .collect(),
            ..GuiDiagnosticsDrawer::default()
        })
    }

    fn quickfix(offer: u64, selected_id: u32, rows: Option<&[&[u8]]>) -> Command {
        Command::GuiQuickfixDrawer(GuiQuickfixDrawer {
            offer,
            selected_id,
            title: b"grep".to_vec(),
            replace_rows: u8::from(rows.is_some()),
            rows: rows
                .unwrap_or_default()
                .iter()
                .map(|text| QuickfixDrawerRow {
                    location: b"lib/a.ex:1".to_vec(),
                    text: text.to_vec(),
                })
                .collect(),
            ..GuiQuickfixDrawer::default()
        })
    }

    fn output_row(id: u32) -> OutputDrawerRow {
        OutputDrawerRow {
            id,
            level: 2,
            subsystem: 1,
            text: format!("message {id}").into_bytes(),
            ..OutputDrawerRow::default()
        }
    }

    fn output(replace: bool, first_retained_id: u32, ids: &[u32]) -> GuiOutputDrawer {
        GuiOutputDrawer {
            offer: 41,
            stream_instance: 7,
            title: b"Messages".to_vec(),
            level_mask: 14,
            subsystem_mask: 255,
            follow: 1,
            replace_rows: u8::from(replace),
            first_retained_id,
            rows: ids.iter().copied().map(output_row).collect(),
            ..GuiOutputDrawer::default()
        }
    }

    fn output_ids(chrome: &Chrome) -> Vec<u32> {
        chrome
            .output_drawer()
            .map_or_else(Vec::new, |d| d.rows.iter().map(|row| row.id).collect())
    }

    fn diagnostic_ids(chrome: &Chrome) -> Vec<u64> {
        chrome
            .diagnostics_drawer()
            .map_or_else(Vec::new, |d| d.rows.iter().map(|row| row.id).collect())
    }

    #[test]
    fn diagnostics_keep_their_rows_only_for_a_metadata_update_of_the_same_offer() {
        let mut model = Model::new();
        let first = stage(
            &mut model,
            &Chrome::default(),
            &keyframe(
                1,
                vec![resident_window(1), diagnostics(5, 1, Some(vec![1, 4]))],
            ),
        )
        .unwrap()
        .chrome;
        assert!(first.is_open(SurfaceKind::DiagnosticsDrawer));
        assert_eq!(diagnostic_ids(&first), [1, 4]);
        assert!(first.diagnostics_drawer().unwrap().drawer.rows.is_empty());
        assert!(!first.same_diagnostics_drawer_command(&Chrome::default()));

        // A metadata update of the offer is a new command that keeps the very rows.
        let moved = stage(&mut model, &first, &delta(2, vec![diagnostics(5, 4, None)]))
            .unwrap()
            .chrome;
        assert!(!moved.same_diagnostics_drawer_command(&first));
        assert!(moved.same_diagnostics_drawer_rows(&first));
        assert_eq!(moved.diagnostics_drawer().unwrap().drawer.selected_id, 4);
        assert_eq!(diagnostic_ids(&moved), [1, 4]);

        // A metadata update of another offer lands with no rows: the drawer keeps rows only for the same offer.
        let ignored = stage(&mut model, &moved, &delta(3, vec![diagnostics(6, 1, None)]))
            .unwrap()
            .chrome;
        assert!(!ignored.same_diagnostics_drawer_command(&moved));
        assert!(ignored.is_open(SurfaceKind::DiagnosticsDrawer));
        assert_eq!(ignored.diagnostics_drawer().unwrap().drawer.offer, 6);
        assert!(diagnostic_ids(&ignored).is_empty());

        // A replacement and a metadata update in one frame apply in wire order.
        let replaced = stage(
            &mut model,
            &ignored,
            &delta(
                4,
                vec![diagnostics(6, 2, Some(vec![2, 3])), diagnostics(6, 3, None)],
            ),
        )
        .unwrap()
        .chrome;
        assert!(!replaced.same_diagnostics_drawer_rows(&ignored));
        assert_eq!(diagnostic_ids(&replaced), [2, 3]);
        assert_eq!(replaced.diagnostics_drawer().unwrap().drawer.selected_id, 3);

        // Offer 0 is held as the hidden drawer, and a metadata update of offer 0 lands on it with no rows.
        let hidden = stage(
            &mut model,
            &replaced,
            &delta(
                5,
                vec![diagnostics(0, 0, Some(vec![])), diagnostics(0, 0, None)],
            ),
        )
        .unwrap()
        .chrome;
        assert!(!hidden.is_open(SurfaceKind::DiagnosticsDrawer));
        assert_eq!(hidden.diagnostics_drawer().unwrap().drawer.offer, 0);
        assert!(diagnostic_ids(&hidden).is_empty());

        // A keyframe that sends none leaves none, and a metadata update then opens its offer with no rows.
        let cleared = stage(&mut model, &hidden, &keyframe(6, vec![resident_window(1)]))
            .unwrap()
            .chrome;
        assert!(cleared.diagnostics_drawer().is_none());
        assert!(!cleared.is_open(SurfaceKind::DiagnosticsDrawer));
        let reopened = stage(
            &mut model,
            &cleared,
            &keyframe(7, vec![resident_window(1), diagnostics(5, 1, None)]),
        )
        .unwrap()
        .chrome;
        assert!(reopened.is_open(SurfaceKind::DiagnosticsDrawer));
        assert!(diagnostic_ids(&reopened).is_empty());
    }

    #[test]
    fn diagnostics_refuse_only_ids_that_do_not_ascend() {
        let mut model = Model::new();
        let base = stage(
            &mut model,
            &Chrome::default(),
            &keyframe(
                1,
                vec![resident_window(1), diagnostics(5, 1, Some(vec![1]))],
            ),
        )
        .unwrap()
        .chrome;
        let Command::GuiDiagnosticsDrawer(good) = diagnostics(5, 1, Some(vec![1, 2])) else {
            unreachable!()
        };
        // Row ids that do not ascend are refused: the protocol gives them in document order.
        let mut unordered = good.clone();
        unordered.rows.reverse();
        let mut repeated = good.clone();
        repeated.rows[1].id = 1;
        for bad in [unordered, repeated] {
            assert_eq!(
                stage(
                    &mut model,
                    &base,
                    &delta(2, vec![Command::GuiDiagnosticsDrawer(bad)])
                )
                .unwrap_err(),
                FrameRejectionReason::DecodeFailure
            );
        }

        // Values only Swift's retired decoder refused are accepted: a replace flag above 1 replaces, rows on a metadata update are ignored, and a severity outside 1 to 4 is held as sent.
        let mut bad_replace = good.clone();
        bad_replace.replace_rows = 2;
        let replaced = stage(
            &mut model,
            &base,
            &delta(2, vec![Command::GuiDiagnosticsDrawer(bad_replace)]),
        )
        .unwrap()
        .chrome;
        assert_eq!(diagnostic_ids(&replaced), [1, 2]);
        let mut rows_on_update = good.clone();
        rows_on_update.replace_rows = 0;
        rows_on_update.rows = vec![diagnostic(7)];
        let kept = stage(
            &mut model,
            &replaced,
            &delta(3, vec![Command::GuiDiagnosticsDrawer(rows_on_update)]),
        )
        .unwrap()
        .chrome;
        assert_eq!(diagnostic_ids(&kept), [1, 2]);
        assert!(kept.same_diagnostics_drawer_rows(&replaced));
        let mut severity = good;
        severity.rows[0].severity = 0;
        severity.rows[1].severity = 5;
        let odd = stage(
            &mut model,
            &kept,
            &delta(4, vec![Command::GuiDiagnosticsDrawer(severity)]),
        )
        .unwrap()
        .chrome;
        let held = odd.diagnostics_drawer().unwrap();
        assert_eq!(
            held.rows.iter().map(|row| row.severity).collect::<Vec<_>>(),
            [0, 5]
        );
    }

    #[test]
    fn quickfix_keeps_its_rows_only_for_a_metadata_update_of_the_same_offer() {
        let mut model = Model::new();
        let first = stage(
            &mut model,
            &Chrome::default(),
            &keyframe(
                1,
                vec![resident_window(1), quickfix(9, 1, Some(&[b"a", b"b"]))],
            ),
        )
        .unwrap()
        .chrome;
        assert!(first.is_open(SurfaceKind::QuickfixDrawer));
        let moved = stage(&mut model, &first, &delta(2, vec![quickfix(9, 2, None)]))
            .unwrap()
            .chrome;
        assert!(!moved.same_quickfix_drawer_command(&first));
        assert!(moved.same_quickfix_drawer_rows(&first));
        assert_eq!(moved.quickfix_drawer().unwrap().drawer.selected_id, 2);
        assert_eq!(moved.quickfix_drawer().unwrap().rows.len(), 2);

        // A metadata update of another offer lands with no rows.
        let other = stage(&mut model, &moved, &delta(3, vec![quickfix(10, 1, None)]))
            .unwrap()
            .chrome;
        assert!(other.is_open(SurfaceKind::QuickfixDrawer));
        assert_eq!(other.quickfix_drawer().unwrap().drawer.offer, 10);
        assert!(other.quickfix_drawer().unwrap().rows.is_empty());
        let ignored = stage(
            &mut model,
            &other,
            &delta(4, vec![quickfix(9, 1, Some(&[b"a", b"b"]))]),
        )
        .unwrap()
        .chrome;

        // Rows on a metadata update are ignored and a replace flag above 1 replaces: only Swift's retired decoder refused them.
        let Command::GuiQuickfixDrawer(mut on_update) = quickfix(9, 1, Some(&[b"z"])) else {
            unreachable!()
        };
        on_update.replace_rows = 0;
        let updated = stage(
            &mut model,
            &ignored,
            &delta(5, vec![Command::GuiQuickfixDrawer(on_update)]),
        )
        .unwrap()
        .chrome;
        assert!(updated.same_quickfix_drawer_rows(&ignored));
        let Command::GuiQuickfixDrawer(mut flag) = quickfix(9, 1, Some(&[b"c"])) else {
            unreachable!()
        };
        flag.replace_rows = 2;
        let replaced = stage(
            &mut model,
            &updated,
            &delta(6, vec![Command::GuiQuickfixDrawer(flag)]),
        )
        .unwrap()
        .chrome;
        assert_eq!(replaced.quickfix_drawer().unwrap().rows.len(), 1);

        let cleared = stage(
            &mut model,
            &replaced,
            &keyframe(7, vec![resident_window(1)]),
        )
        .unwrap()
        .chrome;
        assert!(cleared.quickfix_drawer().is_none());
        assert!(!cleared.is_open(SurfaceKind::QuickfixDrawer));
    }

    /// The packet sequence `minga-gtk/tests/popups.rs` sends: a fresh offer with no replace flag opens the drawer, and the default command, offer 0 with no replace flag, hides the open drawer (`docs/GUI_PROTOCOL.md`, 0xB3 and 0xB5: an offer of zero hides the drawer).
    #[test]
    fn a_list_drawer_opens_on_a_fresh_offer_and_hides_on_offer_zero_whatever_the_replace_flag() {
        let mut model = Model::new();
        let base = stage(
            &mut model,
            &Chrome::default(),
            &keyframe(1, vec![resident_window(1)]),
        )
        .unwrap()
        .chrome;
        let opened = stage(
            &mut model,
            &base,
            &delta(
                2,
                vec![
                    Command::GuiTasksDrawer(GuiTasksDrawer::default()),
                    Command::GuiDiagnosticsDrawer(GuiDiagnosticsDrawer {
                        offer: 1,
                        ..GuiDiagnosticsDrawer::default()
                    }),
                    Command::GuiQuickfixDrawer(GuiQuickfixDrawer {
                        offer: 2,
                        ..GuiQuickfixDrawer::default()
                    }),
                ],
            ),
        )
        .unwrap()
        .chrome;
        assert!(opened.is_open(SurfaceKind::DiagnosticsDrawer));
        assert!(opened.is_open(SurfaceKind::QuickfixDrawer));
        assert!(diagnostic_ids(&opened).is_empty());
        assert!(opened.quickfix_drawer().unwrap().rows.is_empty());

        // Offer 0 with no replace flag hides a drawer that holds rows for a visible offer.
        let filled = stage(
            &mut model,
            &opened,
            &delta(
                3,
                vec![
                    diagnostics(5, 1, Some(vec![1, 2])),
                    quickfix(9, 1, Some(&[b"a"])),
                ],
            ),
        )
        .unwrap()
        .chrome;
        assert!(filled.is_open(SurfaceKind::DiagnosticsDrawer));
        assert!(filled.is_open(SurfaceKind::QuickfixDrawer));
        let hidden = stage(
            &mut model,
            &filled,
            &delta(
                4,
                vec![
                    Command::GuiDiagnosticsDrawer(GuiDiagnosticsDrawer::default()),
                    Command::GuiQuickfixDrawer(GuiQuickfixDrawer::default()),
                ],
            ),
        )
        .unwrap()
        .chrome;
        assert!(!hidden.is_open(SurfaceKind::DiagnosticsDrawer));
        assert!(!hidden.is_open(SurfaceKind::QuickfixDrawer));
        assert_eq!(hidden.diagnostics_drawer().unwrap().drawer.offer, 0);
        assert_eq!(hidden.quickfix_drawer().unwrap().drawer.offer, 0);
        assert!(diagnostic_ids(&hidden).is_empty());
        assert!(hidden.quickfix_drawer().unwrap().rows.is_empty());
    }

    /// Offer 0 hides the open output drawer whatever its replace flag and stream instance (`docs/GUI_PROTOCOL.md`, 0xB4).
    #[test]
    fn the_output_drawer_hides_on_offer_zero_without_a_replace_flag() {
        let mut model = Model::new();
        let open = stage(
            &mut model,
            &Chrome::default(),
            &keyframe(
                1,
                vec![
                    resident_window(1),
                    Command::GuiOutputDrawer(output(true, 1, &[1, 2])),
                ],
            ),
        )
        .unwrap()
        .chrome;
        assert!(open.is_open(SurfaceKind::OutputDrawer));
        let hidden = stage(
            &mut model,
            &open,
            &delta(
                2,
                vec![Command::GuiOutputDrawer(GuiOutputDrawer {
                    offer: 0,
                    ..output(false, 1, &[])
                })],
            ),
        )
        .unwrap()
        .chrome;
        assert!(!hidden.is_open(SurfaceKind::OutputDrawer));
        assert!(hidden.output_drawer().is_none());
        let reopened = stage(
            &mut model,
            &hidden,
            &delta(3, vec![Command::GuiOutputDrawer(output(true, 1, &[1, 2]))]),
        )
        .unwrap()
        .chrome;
        assert!(reopened.is_open(SurfaceKind::OutputDrawer));
        let hidden_by_default = stage(
            &mut model,
            &reopened,
            &delta(
                4,
                vec![Command::GuiOutputDrawer(GuiOutputDrawer::default())],
            ),
        )
        .unwrap()
        .chrome;
        assert!(!hidden_by_default.is_open(SurfaceKind::OutputDrawer));
    }

    #[test]
    fn an_output_delta_replayed_with_nothing_to_prune_or_append_keeps_the_very_rows() {
        let mut model = Model::new();
        let first = stage(
            &mut model,
            &Chrome::default(),
            &keyframe(
                1,
                vec![
                    resident_window(1),
                    Command::GuiOutputDrawer(output(true, 1, &[1, 3, 5])),
                ],
            ),
        )
        .unwrap()
        .chrome;
        let appended = stage(
            &mut model,
            &first,
            &delta(
                2,
                vec![Command::GuiOutputDrawer(output(false, 3, &[5, 6, 8]))],
            ),
        )
        .unwrap()
        .chrome;
        assert!(!appended.same_output_drawer_rows(&first));

        // The same delta again prunes nothing and appends nothing, since every row it carries is already held, so the rows keep their identity.
        let replayed = stage(
            &mut model,
            &appended,
            &delta(
                3,
                vec![Command::GuiOutputDrawer(output(false, 3, &[5, 6, 8]))],
            ),
        )
        .unwrap()
        .chrome;
        assert!(!replayed.same_output_drawer_command(&appended));
        assert!(replayed.same_output_drawer_rows(&appended));
        assert_eq!(output_ids(&replayed), [3, 5, 6, 8]);
    }

    #[test]
    fn output_deltas_prune_and_append_against_the_same_stream_and_filter() {
        let mut model = Model::new();
        let first = stage(
            &mut model,
            &Chrome::default(),
            &keyframe(
                1,
                vec![
                    resident_window(1),
                    Command::GuiOutputDrawer(output(true, 1, &[1, 3, 5])),
                ],
            ),
        )
        .unwrap()
        .chrome;
        assert!(first.is_open(SurfaceKind::OutputDrawer));
        assert_eq!(output_ids(&first), [1, 3, 5]);
        assert!(first.output_drawer().unwrap().presentation.rows.is_empty());

        // A delta prunes below the first retained id and appends only rows newer than the last one kept; the rows it keeps are shared, not copied.
        let appended = stage(
            &mut model,
            &first,
            &delta(
                2,
                vec![Command::GuiOutputDrawer(output(false, 3, &[5, 6, 8]))],
            ),
        )
        .unwrap()
        .chrome;
        assert_eq!(output_ids(&appended), [3, 5, 6, 8]);
        assert!(!appended.same_output_drawer_rows(&first));
        assert!(Arc::ptr_eq(
            &first.output_drawer().unwrap().rows[1],
            &appended.output_drawer().unwrap().rows[0]
        ));

        // A presentation-only delta is a new command that keeps the very rows.
        let mut moved = output(false, 3, &[]);
        moved.selected_id = 6;
        moved.follow = 0;
        moved.anchor_id = 5;
        let moved = stage(
            &mut model,
            &appended,
            &delta(3, vec![Command::GuiOutputDrawer(moved)]),
        )
        .unwrap()
        .chrome;
        assert!(!moved.same_output_drawer_command(&appended));
        assert!(moved.same_output_drawer_rows(&appended));
        assert_eq!(moved.output_drawer().unwrap().presentation.anchor_id, 5);

        // A delta can prune every row and append nothing.
        let emptied = stage(
            &mut model,
            &moved,
            &delta(4, vec![Command::GuiOutputDrawer(output(false, 20, &[]))]),
        )
        .unwrap()
        .chrome;
        assert!(output_ids(&emptied).is_empty());
        assert!(emptied.is_open(SurfaceKind::OutputDrawer));

        // A replacement and the deltas after it in one frame apply in wire order.
        let same_frame = stage(
            &mut model,
            &emptied,
            &delta(
                5,
                vec![
                    Command::GuiOutputDrawer(output(true, 20, &[20, 21])),
                    Command::GuiOutputDrawer(output(false, 21, &[22])),
                    Command::GuiOutputDrawer(output(false, 21, &[23])),
                ],
            ),
        )
        .unwrap()
        .chrome;
        assert_eq!(output_ids(&same_frame), [21, 22, 23]);

        // A delta of another offer, stream instance, level mask, subsystem mask or query hides the drawer, as Swift's drawer state did.
        let mismatches: [fn(&mut GuiOutputDrawer); 5] = [
            |d| d.offer = 42,
            |d| d.stream_instance = 8,
            |d| d.level_mask = 12,
            |d| d.subsystem_mask = 4,
            |d| d.query = b"PARSE".to_vec(),
        ];
        let mut seq = 6;
        for mismatch in mismatches {
            let mut drawer = output(false, 21, &[24]);
            mismatch(&mut drawer);
            let hidden = stage(
                &mut model,
                &same_frame,
                &delta(seq, vec![Command::GuiOutputDrawer(drawer)]),
            )
            .unwrap()
            .chrome;
            assert!(hidden.output_drawer().is_none());
            assert!(!hidden.is_open(SurfaceKind::OutputDrawer));
            model = Model::new();
            stage(
                &mut model,
                &Chrome::default(),
                &keyframe(seq, vec![resident_window(1)]),
            )
            .unwrap();
            seq += 1;
        }

        // A hidden drawer takes no delta; the next stream starts from a replacement.
        let hidden_offer = stage(
            &mut model,
            &same_frame,
            &delta(
                seq,
                vec![
                    Command::GuiOutputDrawer(GuiOutputDrawer::default()),
                    Command::GuiOutputDrawer(output(false, 1, &[30])),
                ],
            ),
        )
        .unwrap()
        .chrome;
        assert!(hidden_offer.output_drawer().is_none());
        let mut no_stream = output(true, 1, &[1]);
        no_stream.stream_instance = 0;
        let hidden_stream = stage(
            &mut model,
            &same_frame,
            &delta(seq + 1, vec![Command::GuiOutputDrawer(no_stream)]),
        )
        .unwrap()
        .chrome;
        assert!(hidden_stream.output_drawer().is_none());

        let cleared = stage(
            &mut model,
            &same_frame,
            &keyframe(seq + 2, vec![resident_window(1)]),
        )
        .unwrap()
        .chrome;
        assert!(cleared.output_drawer().is_none());
    }

    #[test]
    fn output_refuses_only_rows_out_of_id_order() {
        let mut model = Model::new();
        let base = stage(
            &mut model,
            &Chrome::default(),
            &keyframe(1, vec![resident_window(1)]),
        )
        .unwrap()
        .chrome;
        let good = output(true, 2, &[2, 3]);
        // Rows that do not ascend from the first retained id are refused: the drawer finds, prunes and appends rows by id order.
        let mut unordered = good.clone();
        unordered.rows.reverse();
        let mut evicted_row = good.clone();
        evicted_row.first_retained_id = 3;
        for bad in [unordered, evicted_row] {
            assert_eq!(
                stage(
                    &mut model,
                    &base,
                    &delta(2, vec![Command::GuiOutputDrawer(bad.clone())])
                )
                .unwrap_err(),
                FrameRejectionReason::DecodeFailure,
                "{bad:?}"
            );
        }

        // Values only Swift's retired decoder refused are accepted and held as sent: flags above 1, an anchor while following, an anchor whose row has expired, and a level, subsystem or source byte the frontend does not know.
        let mut flags = good.clone();
        flags.focused = 2;
        flags.follow = 2;
        flags.replace_rows = 2;
        flags.filters_changed = 2;
        let mut following_anchor = good.clone();
        following_anchor.anchor_id = 3;
        let mut expired_anchor = good.clone();
        expired_anchor.follow = 0;
        expired_anchor.anchor_id = 1;
        let mut unknown = good.clone();
        unknown.rows[0].level = 4;
        unknown.rows[0].subsystem = 8;
        unknown.rows[0].has_source = 2;
        let mut held = base;
        for (seq, drawer) in (2..).zip([flags, following_anchor, expired_anchor, unknown]) {
            held = stage(
                &mut model,
                &held,
                &delta(seq, vec![Command::GuiOutputDrawer(drawer.clone())]),
            )
            .unwrap()
            .chrome;
            let shown = held.output_drawer().unwrap();
            assert_eq!(output_ids(&held), [2, 3]);
            assert_eq!(shown.presentation.anchor_id, drawer.anchor_id);
            assert_eq!(shown.presentation.follow, drawer.follow);
            assert_eq!(*shown.rows[0], drawer.rows[0]);
        }

        // A hidden drawer that carries rows or a scroll position hides the drawer.
        let mut hidden_rows = good.clone();
        hidden_rows.offer = 0;
        let hidden_scroll = GuiOutputDrawer {
            scroll_sequence: 1,
            ..GuiOutputDrawer::default()
        };
        for (seq, drawer) in (6..).zip([hidden_rows, hidden_scroll]) {
            held = stage(
                &mut model,
                &held,
                &delta(seq, vec![Command::GuiOutputDrawer(drawer)]),
            )
            .unwrap()
            .chrome;
            assert!(held.output_drawer().is_none());
            assert!(!held.is_open(SurfaceKind::OutputDrawer));
        }
    }
}

mod shell {
    use minga_wire::generated::enums::NotificationLevel;
    use minga_wire::generated::messages::{
        EditTimelineEntry, EditTimelineFile, GuiNotifications, NotificationCard,
        NotificationCardAction,
    };
    use minga_wire::hand::gui_config_state::{
        ConfigKeybinding, ConfigOption, GuiConfigState, OptionValue, ThemePreview,
    };
    use minga_wire::hand::gui_edit_timeline::{GuiEditTimeline, TimelineVisibility};
    use minga_wire::hand::gui_empty_state::{
        EmptyStateHome, EmptyStateItem, EmptyStateSection, GuiEmptyState, ItemKind, SectionId,
    };
    use minga_wire::hand::gui_menu_bar::{GuiMenuBar, MenuBarItem, MenuItemKind};

    use super::*;

    fn notifications(version: u8, ids: &[&[u8]]) -> Command {
        Command::GuiNotifications(GuiNotifications {
            version,
            notifications: ids
                .iter()
                .map(|id| NotificationCard {
                    id: id.to_vec(),
                    level: NotificationLevel::Error,
                    // Bodies are not refused when they are not UTF-8.
                    body: b"bad \xFF text".to_vec(),
                    ..NotificationCard::default()
                })
                .collect(),
        })
    }

    fn timeline(visible: bool) -> Command {
        Command::GuiEditTimeline(GuiEditTimeline {
            viewing_index: 0xFFFF,
            visibility: if visible {
                TimelineVisibility::Visible {
                    generation: 3,
                    entry_ids: Vec::new(),
                }
            } else {
                TimelineVisibility::Hidden
            },
            ..GuiEditTimeline::default()
        })
    }

    fn empty_state(visible: bool) -> Command {
        Command::GuiEmptyState(if visible {
            GuiEmptyState::Visible(EmptyStateHome {
                title: b"minga".to_vec(),
                ..EmptyStateHome::default()
            })
        } else {
            GuiEmptyState::Hidden
        })
    }

    fn config(tab_width: i32) -> Command {
        Command::GuiConfigState(GuiConfigState {
            options: vec![ConfigOption {
                name: b"tab_width".to_vec(),
                value: OptionValue::Integer(tab_width),
            }],
            theme_previews: Vec::new(),
            keybindings: Vec::new(),
        })
    }

    fn menu(label: &[u8]) -> Command {
        Command::GuiMenuBar(GuiMenuBar {
            items: vec![MenuBarItem {
                path: b"f".to_vec(),
                label: label.to_vec(),
                section: Vec::new(),
                kind: MenuItemKind::Group,
                command: Vec::new(),
                platform_key: Vec::new(),
            }],
        })
    }

    #[test]
    fn each_shell_surface_is_one_command_until_the_next_and_settings_outlive_a_keyframe() {
        let mut model = Model::new();
        let first = stage(
            &mut model,
            &Chrome::default(),
            &keyframe(
                1,
                vec![
                    notifications(2, &[b"n-1"]),
                    timeline(true),
                    empty_state(true),
                    config(4),
                    menu(b"File"),
                ],
            ),
        )
        .unwrap()
        .chrome;
        assert_eq!(first.notification_list().unwrap().len(), 1);
        assert!(matches!(
            first.edit_timeline().unwrap().visibility,
            TimelineVisibility::Visible { generation: 3, .. }
        ));
        assert!(matches!(
            first.empty_state(),
            Some(GuiEmptyState::Visible(_))
        ));
        assert_eq!(first.config_state().unwrap().options.len(), 1);
        assert_eq!(first.menu_bar().unwrap().items[0].label, b"File");
        for kind in [
            SurfaceKind::Notifications,
            SurfaceKind::EditTimeline,
            SurfaceKind::EmptyState,
        ] {
            assert!(first.is_open(kind), "{kind:?} open");
        }
        let empty = Chrome::default();
        assert!(!first.same_notifications_command(&empty));
        assert!(!first.same_edit_timeline_command(&empty));
        assert!(!first.same_empty_state_command(&empty));
        assert!(!first.same_config_state_command(&empty));
        assert!(!first.same_menu_bar_command(&empty));

        // A frame that sends none keeps the very commands.
        let kept = stage(&mut model, &first, &delta(2, Vec::new()))
            .unwrap()
            .chrome;
        assert!(kept.same_notifications_command(&first));
        // GTK reads the cards through `notifications()`, which keeps the very list too.
        assert!(Arc::ptr_eq(kept.notifications(), first.notifications()));
        assert!(kept.same_edit_timeline_command(&first));
        assert!(kept.same_empty_state_command(&first));
        assert!(kept.same_config_state_command(&first));
        assert!(kept.same_menu_bar_command(&first));

        // Sent again, even unchanged, each is a new command; the last of a frame wins; hidden ones close their surface.
        let resent = stage(
            &mut model,
            &kept,
            &delta(
                3,
                vec![
                    notifications(2, &[b"n-1"]),
                    notifications(2, &[]),
                    timeline(false),
                    empty_state(false),
                    config(4),
                    config(8),
                    menu(b"File"),
                ],
            ),
        )
        .unwrap()
        .chrome;
        assert!(!resent.same_notifications_command(&kept));
        assert!(resent.notification_list().unwrap().is_empty());
        assert!(!resent.same_config_state_command(&kept));
        assert_eq!(
            resent.config_state().unwrap().options[0].value,
            OptionValue::Integer(8)
        );
        assert!(!resent.same_menu_bar_command(&kept));
        assert!(matches!(
            resent.edit_timeline().unwrap().visibility,
            TimelineVisibility::Hidden
        ));
        assert!(matches!(resent.empty_state(), Some(GuiEmptyState::Hidden)));
        for kind in [
            SurfaceKind::Notifications,
            SurfaceKind::EditTimeline,
            SurfaceKind::EmptyState,
        ] {
            assert!(!resent.is_open(kind), "{kind:?} closed");
        }

        // A keyframe that sends none clears the frame state and keeps the settings.
        let cleared = stage(&mut model, &resent, &keyframe(4, Vec::new()))
            .unwrap()
            .chrome;
        assert!(cleared.notification_list().is_none());
        assert!(cleared.notifications().is_empty());
        assert!(!Arc::ptr_eq(cleared.notifications(), first.notifications()));
        assert!(cleared.edit_timeline().is_none());
        assert!(cleared.empty_state().is_none());
        assert!(cleared.same_config_state_command(&resent));
        assert!(cleared.same_menu_bar_command(&resent));
    }

    #[test]
    fn notifications_refuse_a_payload_version_the_protocol_does_not_name() {
        let mut model = Model::new();
        let first = stage(
            &mut model,
            &Chrome::default(),
            &keyframe(1, vec![notifications(2, &[b"n-1"])]),
        )
        .unwrap()
        .chrome;
        for version in [0, 1, 3] {
            assert_eq!(
                stage(
                    &mut model,
                    &first,
                    &delta(2, vec![notifications(version, &[])])
                )
                .err(),
                Some(FrameRejectionReason::DecodeFailure),
                "version {version}"
            );
        }
    }

    #[test]
    fn the_theme_is_the_committed_models_and_keeps_its_identity_until_a_frame_sends_one() {
        let mut model = Model::new();
        let first = stage(&mut model, &Chrome::default(), &keyframe(1, Vec::new()))
            .unwrap()
            .chrome;
        assert_eq!(first.theme(), model.committed().theme());
        assert!(!first.theme().colors().is_empty());
        assert!(!first.same_theme(&Chrome::default()));
        assert!(Chrome::default().same_theme(&Chrome::default()));

        let kept = stage(&mut model, &first, &delta(2, Vec::new()))
            .unwrap()
            .chrome;
        assert!(kept.same_theme(&first));

        // The same colours sent again are a new theme, which the shell applies again, as it applied every gui_theme.
        let resent = stage(&mut model, &kept, &delta(3, vec![theme(1)]))
            .unwrap()
            .chrome;
        assert!(!resent.same_theme(&kept));
        assert_eq!(resent.theme(), kept.theme());

        let changed = stage(&mut model, &resent, &delta(4, vec![theme(9)]))
            .unwrap()
            .chrome;
        assert_eq!(changed.theme(), model.committed().theme());
        assert_ne!(changed.theme(), resent.theme());
    }

    /// Bytes that are not UTF-8.
    const BAD: &[u8] = b"bad \xFF text";

    /// A notification list whose one card has id `id`, display text `BAD` and one action with id `action_id`.
    fn notification_card(id: &[u8], action_id: &[u8]) -> Command {
        Command::GuiNotifications(GuiNotifications {
            version: 2,
            notifications: vec![NotificationCard {
                id: id.to_vec(),
                title: BAD.to_vec(),
                body: BAD.to_vec(),
                source: BAD.to_vec(),
                actions: vec![NotificationCardAction {
                    id: action_id.to_vec(),
                    label: BAD.to_vec(),
                    key: BAD.to_vec(),
                }],
                ..NotificationCard::default()
            }],
        })
    }

    /// A visible edit timeline with one entry whose id is `entry_id`, and one file at `path`; the tool name is `BAD`.
    fn timeline_entry(entry_id: &[u8], path: &[u8]) -> Command {
        Command::GuiEditTimeline(GuiEditTimeline {
            viewing_index: 0,
            entries: vec![EditTimelineEntry {
                index: 0,
                tool_name: BAD.to_vec(),
                timestamp_delta: 5,
            }],
            files: vec![EditTimelineFile {
                path: path.to_vec(),
                entry_count: 1,
                ..EditTimelineFile::default()
            }],
            visibility: TimelineVisibility::Visible {
                generation: 2,
                entry_ids: vec![entry_id.to_vec()],
            },
        })
    }

    /// A visible project home focused on `focused_id` with one item `item_id`; every display string is `BAD`.
    fn home(focused_id: &[u8], item_id: &[u8]) -> Command {
        Command::GuiEmptyState(GuiEmptyState::Visible(EmptyStateHome {
            title: BAD.to_vec(),
            path: BAD.to_vec(),
            status: BAD.to_vec(),
            note: BAD.to_vec(),
            focused_id: focused_id.to_vec(),
            sections: vec![EmptyStateSection {
                section_id: SectionId::RecentFiles,
                title: BAD.to_vec(),
                empty: BAD.to_vec(),
                items: vec![EmptyStateItem {
                    kind: ItemKind::RecentFile,
                    id: item_id.to_vec(),
                    label: BAD.to_vec(),
                    detail: BAD.to_vec(),
                    meta: BAD.to_vec(),
                    jump_key: BAD.to_vec(),
                    chord: BAD.to_vec(),
                    icon: BAD.to_vec(),
                    icon_color: 0x112233,
                    state: BAD.to_vec(),
                }],
            }],
        }))
    }

    /// Config state with one option `name` holding a string and an atom value of `BAD`, one theme preview `atom`, and one keybinding whose text is `BAD`.
    fn settings(name: &[u8], atom: &[u8]) -> Command {
        Command::GuiConfigState(GuiConfigState {
            options: vec![
                ConfigOption {
                    name: name.to_vec(),
                    value: OptionValue::String(BAD.to_vec()),
                },
                ConfigOption {
                    name: b"theme".to_vec(),
                    value: OptionValue::Atom(BAD.to_vec()),
                },
            ],
            theme_previews: vec![ThemePreview {
                display_name: BAD.to_vec(),
                atom: atom.to_vec(),
                editor_bg: 1,
                editor_fg: 2,
                accent: 3,
            }],
            keybindings: vec![ConfigKeybinding {
                mode: BAD.to_vec(),
                key: BAD.to_vec(),
                command: BAD.to_vec(),
                description: BAD.to_vec(),
            }],
        })
    }

    /// A menu bar with one command item; its label and section are `BAD`.
    fn menu_item(path: &[u8], command: &[u8], platform_key: &[u8]) -> Command {
        Command::GuiMenuBar(GuiMenuBar {
            items: vec![MenuBarItem {
                path: path.to_vec(),
                label: BAD.to_vec(),
                section: BAD.to_vec(),
                kind: MenuItemKind::Command,
                command: command.to_vec(),
                platform_key: platform_key.to_vec(),
            }],
        })
    }

    #[test]
    fn shell_chrome_refuses_each_identifier_the_beam_makes_that_is_not_utf8() {
        let refused = [
            ("project home focused id", home(BAD, b"recent-1")),
            ("project home item id", home(b"recent-1", BAD)),
            ("config option name", settings(BAD, b"doom_one")),
            ("theme preview atom", settings(b"font_family", BAD)),
            ("menu bar path", menu_item(BAD, b"save", b"")),
            ("menu bar command", menu_item(b"f s", BAD, b"")),
            ("menu bar platform key", menu_item(b"f s", b"save", BAD)),
        ];
        for (field, command) in refused {
            let mut model = Model::new();
            assert_eq!(
                stage(&mut model, &Chrome::default(), &keyframe(1, vec![command])).err(),
                Some(FrameRejectionReason::DecodeFailure),
                "{field}"
            );
        }
    }

    #[test]
    fn shell_chrome_holds_every_other_identity_and_display_text_as_sent() {
        let mut model = Model::new();
        let chrome = stage(
            &mut model,
            &Chrome::default(),
            &keyframe(
                1,
                vec![
                    notification_card(BAD, BAD),
                    timeline_entry(BAD, BAD),
                    home(b"recent-1", b"recent-1"),
                    settings(b"font_family", b"doom_one"),
                    menu_item(b"f s", b"save", "\u{2318}S".as_bytes()),
                ],
            ),
        )
        .unwrap()
        .chrome;

        let card = &chrome.notification_list().unwrap()[0];
        assert_eq!(card.id, BAD, "a notification id can carry a root path");
        assert_eq!(card.actions[0].id, BAD, "as the BEAM's golden sends one");
        for text in [&card.title, &card.body, &card.source] {
            assert_eq!(text, BAD);
        }
        assert_eq!(card.actions[0].label, BAD);
        assert_eq!(card.actions[0].key, BAD);

        let timeline = chrome.edit_timeline().unwrap();
        assert_eq!(timeline.files[0].path, BAD, "a file path is held as sent");
        assert!(matches!(
            &timeline.visibility,
            TimelineVisibility::Visible { entry_ids, .. } if entry_ids == &[BAD.to_vec()]
        ));
        assert_eq!(timeline.entries[0].tool_name, BAD);

        let Some(GuiEmptyState::Visible(home)) = chrome.empty_state() else {
            panic!("the project home shows");
        };
        for text in [&home.title, &home.path, &home.status, &home.note] {
            assert_eq!(text, BAD);
        }
        let section = &home.sections[0];
        assert_eq!(section.title, BAD);
        assert_eq!(section.empty, BAD);
        let item = &section.items[0];
        for text in [
            &item.label,
            &item.detail,
            &item.meta,
            &item.jump_key,
            &item.chord,
            &item.icon,
            &item.state,
        ] {
            assert_eq!(text, BAD);
        }

        let config = chrome.config_state().unwrap();
        assert_eq!(config.options[0].value, OptionValue::String(BAD.to_vec()));
        assert_eq!(config.options[1].value, OptionValue::Atom(BAD.to_vec()));
        assert_eq!(config.theme_previews[0].display_name, BAD);
        let binding = &config.keybindings[0];
        for text in [
            &binding.mode,
            &binding.key,
            &binding.command,
            &binding.description,
        ] {
            assert_eq!(text, BAD);
        }

        let menu = &chrome.menu_bar().unwrap().items[0];
        assert_eq!(menu.label, BAD);
        assert_eq!(menu.section, BAD);
    }
}

/// A rows delta for resident window 1 that keeps its rows and carries `sections`.
fn sections_delta(content_epoch: u32, sections: WindowSections) -> Command {
    Command::GuiWindowRowsDelta(GuiWindowRowsDelta {
        header: Some(GuiWindowRowsDeltaHeader {
            window_id: 1,
            content_epoch,
            flags: 1,
            ..GuiWindowRowsDeltaHeader::default()
        }),
        rows: None,
        row_splices: Some(RowSplices {
            base_row_count: 3,
            result_row_count: 3,
            splices: Vec::new(),
            entries: Vec::new(),
            buffer: RowBuffer::default(),
        }),
        sections,
    })
}

fn task_cursor(row_id: u64, title: &[u8]) -> minga_wire::generated::messages::PaneMingaCursor {
    minga_wire::generated::messages::PaneMingaCursor {
        row_id,
        column: 1,
        label_column: 3,
        title: title.to_vec(),
        target: b"task".to_vec(),
        label: b"Minga".to_vec(),
    }
}

#[test]
fn a_window_keeps_its_accessibility_text_and_task_cursors_as_sent_and_an_overlay_delta_moves_only_the_accessible_cursor()
 {
    use minga_wire::generated::messages::{
        AccessibilityRange, GuiWindowContentMingaCursor, PaneMingaCursor,
    };
    use minga_wire::hand::gui_window_overlay_delta::{CursorShape, GuiWindowOverlayDelta};

    let mut model = Model::new();
    let mut window = match resident_window(1) {
        Command::GuiWindowContent(content) => content,
        other => panic!("expected GuiWindowContent, got {other:?}"),
    };
    let epoch = window.header.as_ref().expect("header").content_epoch;
    // A label that is not UTF-8 is held as sent.
    let label = vec![b'a', 0xFF, b'b'];
    window.sections.accessibility = Some(GuiWindowContentAccessibility {
        generation: 7,
        cursor_row: 1,
        cursor_utf16: 4,
        selection_ranges: vec![AccessibilityRange {
            row: 1,
            start_utf16: 0,
            end_utf16: 2,
        }],
        label: label.clone(),
    });
    window.sections.minga_cursor = Some(GuiWindowContentMingaCursor {
        cursor: task_cursor(2, b"first"),
    });
    window.sections.minga_cursors = Some(vec![task_cursor(3, b"second")]);
    let chrome = stage(
        &mut model,
        &Chrome::default(),
        &keyframe(1, vec![Command::GuiWindowContent(window)]),
    )
    .unwrap()
    .chrome;
    let held = chrome.window(1).unwrap();
    let accessibility = held.accessibility.as_deref().unwrap();
    assert_eq!(accessibility.label, label);
    assert_eq!(accessibility.selection_ranges.len(), 1);
    assert_eq!(held.accessibility_cursor, Some((1, 4)));
    let titles: Vec<&[u8]> = held
        .minga_cursors
        .iter()
        .map(|c| c.title.as_slice())
        .collect();
    assert_eq!(titles, [b"first".as_slice(), b"second".as_slice()]);

    // A delta with neither section keeps both.
    let chrome = stage(
        &mut model,
        &chrome,
        &delta(2, vec![sections_delta(epoch, WindowSections::default())]),
    )
    .unwrap()
    .chrome;
    let held = chrome.window(1).unwrap();
    assert_eq!(held.accessibility.as_deref().unwrap().label, label);
    assert_eq!(held.minga_cursors.len(), 2);

    // An overlay delta moves the accessible cursor to its own row, and u32::MAX takes it away; nothing else changes.
    let overlay = |utf16: u32| {
        Command::GuiWindowOverlayDelta(GuiWindowOverlayDelta {
            window_id: 1,
            content_epoch: epoch,
            flags: 0,
            cursor_row: 2,
            cursor_col: 0,
            cursor_shape: CursorShape::Block,
            cursorline: None,
            accessibility_cursor_utf16: utf16,
            hover_source: None,
        })
    };
    let chrome = stage(&mut model, &chrome, &delta(3, vec![overlay(9)]))
        .unwrap()
        .chrome;
    let held = chrome.window(1).unwrap();
    assert_eq!(held.accessibility_cursor, Some((2, 9)));
    assert_eq!(held.accessibility.as_deref().unwrap().label, label);
    let chrome = stage(&mut model, &chrome, &delta(4, vec![overlay(u32::MAX)]))
        .unwrap()
        .chrome;
    assert_eq!(chrome.window(1).unwrap().accessibility_cursor, None);

    // An all-zero primary with no list clears the cursors; a list alone sets them.
    let clear = WindowSections {
        minga_cursor: Some(GuiWindowContentMingaCursor {
            cursor: PaneMingaCursor::default(),
        }),
        ..WindowSections::default()
    };
    let chrome = stage(
        &mut model,
        &chrome,
        &delta(5, vec![sections_delta(epoch, clear)]),
    )
    .unwrap()
    .chrome;
    assert!(chrome.window(1).unwrap().minga_cursors.is_empty());
    let list_only = WindowSections {
        minga_cursors: Some(vec![task_cursor(1, b"only")]),
        ..WindowSections::default()
    };
    let chrome = stage(
        &mut model,
        &chrome,
        &delta(6, vec![sections_delta(epoch, list_only)]),
    )
    .unwrap()
    .chrome;
    assert_eq!(chrome.window(1).unwrap().minga_cursors.len(), 1);

    // A window content command without the sections leaves no label and no cursors.
    let chrome = stage(&mut model, &chrome, &keyframe(7, vec![resident_window(1)]))
        .unwrap()
        .chrome;
    let held = chrome.window(1).unwrap();
    assert!(held.accessibility.is_none());
    assert_eq!(held.accessibility_cursor, None);
    assert!(held.minga_cursors.is_empty());
}

#[test]
fn a_gutter_keeps_its_overview_marks_review_marks_and_cursor_diagnostic_and_a_retain_keeps_the_marks()
 {
    use minga_wire::generated::messages::GuiGutterCursorDiagnostic;

    let mut model = Model::new();
    let mut sent = match gutter_with_mark_chunks(
        Some(GuiGutterDiagnosticOverview {
            revision: 7,
            retain: 0,
        }),
        &[diagnostic_mark_chunk(&[1, 3]), review_mark_chunk(&[9, 4])],
    ) {
        Command::GuiGutter(gutter) => gutter,
        other => panic!("expected GuiGutter, got {other:?}"),
    };
    sent.cursor_diagnostic = Some(GuiGutterCursorDiagnostic {
        message: vec![b'x', 0xFE],
    });
    let staged = stage(
        &mut model,
        &Chrome::default(),
        &keyframe(1, vec![resident_window(1), Command::GuiGutter(sent)]),
    )
    .unwrap();
    let gutter = staged.chrome.window(1).unwrap().gutter.as_deref().unwrap();
    let lines: Vec<u32> = gutter.overview_marks.iter().map(|m| m.line).collect();
    assert_eq!(lines, [1, 3]);
    let rows: Vec<u64> = gutter.review_marks.iter().map(|m| m.row_id).collect();
    assert_eq!(rows, [9, 4]);
    assert_eq!(
        gutter.cursor_diagnostic.as_deref(),
        Some([b'x', 0xFE].as_slice())
    );

    // A retain of the same revision keeps the marks; the review marks and the diagnostic are the new command's.
    let retain = gutter_with_mark_chunks(
        Some(GuiGutterDiagnosticOverview {
            revision: 7,
            retain: 1,
        }),
        &[],
    );
    let staged = stage(&mut model, &staged.chrome, &delta(2, vec![retain])).unwrap();
    let gutter = staged.chrome.window(1).unwrap().gutter.as_deref().unwrap();
    assert_eq!(gutter.overview_marks.len(), 2);
    assert!(gutter.review_marks.is_empty());
    assert_eq!(gutter.cursor_diagnostic, None);

    // A gutter without an overview has no marks.
    let none = gutter_with_mark_chunks(None, &[]);
    let staged = stage(&mut model, &staged.chrome, &delta(3, vec![none])).unwrap();
    let gutter = staged.chrome.window(1).unwrap().gutter.as_deref().unwrap();
    assert!(gutter.overview_marks.is_empty());
    assert_eq!(gutter.overview_revision, None);
}

#[test]
fn the_cursor_shape_is_a_setting_the_gutter_separator_goes_with_a_keyframe_and_a_presentation_target_names_only_its_frame()
 {
    use minga_wire::generated::messages::GuiGutterSep;
    use minga_wire::hand::presentation_target::PresentationTarget;
    use minga_wire::hand::set_cursor_shape::{CursorShape, SetCursorShape};

    let mut model = Model::new();
    let target = PresentationTarget {
        token: 5,
        window_id: 1,
        revision: 2,
        focus_required: true,
    };
    let chrome = stage(
        &mut model,
        &Chrome::default(),
        &keyframe(
            1,
            vec![
                resident_window(1),
                Command::SetCursorShape(SetCursorShape {
                    shape: CursorShape::Beam,
                }),
                Command::GuiGutterSep(GuiGutterSep {
                    col: 6,
                    bg: 0x123456,
                }),
                Command::PresentationTarget(target.clone()),
            ],
        ),
    )
    .unwrap()
    .chrome;
    assert_eq!(chrome.cursor_shape(), Some(CursorShape::Beam));
    assert_eq!(
        chrome.gutter_separator().map(|s| (s.col, s.bg)),
        Some((6, 0x123456))
    );
    assert_eq!(chrome.presentation_target(), Some(&target));

    let chrome = stage(&mut model, &chrome, &delta(2, Vec::new()))
        .unwrap()
        .chrome;
    assert_eq!(chrome.presentation_target(), None);
    assert!(chrome.gutter_separator().is_some());

    let chrome = stage(&mut model, &chrome, &keyframe(3, vec![resident_window(1)]))
        .unwrap()
        .chrome;
    assert_eq!(chrome.cursor_shape(), Some(CursorShape::Beam));
    assert!(chrome.gutter_separator().is_none());
}
