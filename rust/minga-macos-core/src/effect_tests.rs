//! The effects of the shell commands Swift's decoder used to serve alone (`set_link_cursor`, `register_font`, `presentation_operation`, `gui_request`, `gui_file_location_action`, `gui_drop_result`), checked against the BEAM's encoder inputs in the protocol golden fixtures and through the C ABI the shell reads them with; and what a published frame changed, through the editor snapshot.

use std::ptr;
use std::slice;

use minga_frontend_core::Effect;
use minga_wire::generated::golden::GoldenValue;
use minga_wire::generated::opcodes;
use minga_wire::test_support::{Json, load_fixtures, matches, name_of, payload_of};

use crate::ffi::{
    MingaCoreEffect, MingaFeedStatus, minga_core_feed_bytes, minga_core_free,
    minga_core_free_effect, minga_core_new, minga_core_take_effect,
};
use crate::ffi::{
    MingaFrameFacts, MingaWindowIds, minga_core_editor_snapshot, minga_editor_snapshot_frame_facts,
    minga_editor_snapshot_free,
};
use crate::state::{MingaCore, SettleStep, SettledStatus, Settlement, SwiftInput};
use crate::stream::PacketAssembler;
use crate::tests::{begin_frame, commit_frame, full_theme_cmd, gui_window_content_cmd, packet4};

/// The fixtures for the six shell commands, by message name.
const MESSAGES: [&str; 6] = [
    "set_link_cursor",
    "register_font",
    "presentation_operation",
    "gui_request",
    "gui_file_location_action",
    "gui_drop_result",
];

fn shell_fixtures() -> Vec<Json> {
    let fixtures: Vec<Json> = load_fixtures("beam_to_frontend.json")
        .into_iter()
        .filter(|f| {
            f.get("message")
                .and_then(Json::as_str)
                .is_some_and(|message| MESSAGES.contains(&message))
        })
        .collect();
    for message in MESSAGES {
        assert!(
            fixtures
                .iter()
                .any(|f| f.get("message").and_then(Json::as_str) == Some(message)),
            "no golden fixture for {message}"
        );
    }
    fixtures
}

fn expected<'a>(fixture: &'a Json, key: &str) -> &'a Json {
    fixture
        .get("expected")
        .and_then(|e| e.get(key))
        .unwrap_or_else(|| panic!("{}: no expected {key}", name_of(fixture)))
}

fn int(fixture: &Json, key: &str, got: u64) {
    assert!(
        matches(&GoldenValue::Int(got), expected(fixture, key)),
        "{}: {key} is {got}",
        name_of(fixture)
    );
}

fn bytes(fixture: &Json, key: &str, got: &[u8]) {
    assert!(
        matches(&GoldenValue::Bytes(got.to_vec()), expected(fixture, key)),
        "{}: {key} is {got:?}",
        name_of(fixture)
    );
}

/// The one effect a command the BEAM sent outside a frame queues.
fn out_of_band_effect(payload: &[u8]) -> Effect {
    let mut core = MingaCore::new();
    assert!(core.feed_bytes(&packet4(payload)).ok);
    let effect = core.take_effect().expect("an effect");
    assert_eq!(core.take_effect(), None);
    effect
}

/// Every golden case of the six shell commands reaches the shell as an effect holding what the BEAM's encoder was given: outside content (paths, the drop announcement) keeps its bytes even when they are not UTF-8, and a font family that is not UTF-8 is the primary font, as the committed model registers it.
#[test]
fn every_shell_command_fixture_becomes_an_effect_holding_the_beams_values() {
    for fixture in shell_fixtures() {
        let payload = payload_of(&fixture).expect("payload");
        match out_of_band_effect(&payload) {
            Effect::LinkCursor(active) => int(&fixture, "Active", u64::from(active)),
            Effect::RegisterFont(font) => {
                int(&fixture, "FontID", u64::from(font.id));
                let name = expected(&fixture, "Name").as_bytes().expect("name bytes");
                assert_eq!(&*font.family, std::str::from_utf8(&name).unwrap_or(""));
            }
            Effect::PresentationOperation(operation) => {
                int(&fixture, "OperationID", operation.operation_id);
                int(&fixture, "TargetToken", operation.target_token);
                int(&fixture, "WindowID", u64::from(operation.window_id));
                int(
                    &fixture,
                    "ApplicationRevision",
                    u64::from(operation.application_revision),
                );
                int(
                    &fixture,
                    "Postcondition",
                    u64::from(operation.postcondition.to_wire()),
                );
            }
            Effect::FileDialog(request) => {
                int(&fixture, "RequestID", u64::from(request.request_id));
                int(
                    &fixture,
                    "RequestType",
                    u64::from(request.request_type.to_wire()),
                );
                bytes(&fixture, "SuggestedPath", &request.suggested_path);
            }
            Effect::FileLocation(action) => {
                int(&fixture, "Kind", u64::from(action.kind.to_wire()));
                bytes(&fixture, "Path", &action.path);
            }
            Effect::DropResult(result) => {
                int(&fixture, "DropID", u64::from(result.drop_id));
                int(&fixture, "Outcome", u64::from(result.outcome.to_wire()));
                bytes(&fixture, "Announcement", &result.announcement);
            }
            other => panic!("{}: unexpected effect {other:?}", name_of(&fixture)),
        }
    }
}

/// One effect as the shell reads it through the C ABI, with its text copied out.
struct FfiEffect {
    raw: MingaCoreEffect,
    text: Vec<u8>,
}

fn ffi_effects(payload: &[u8]) -> Vec<FfiEffect> {
    let mut out = Vec::new();
    // SAFETY: the handle is created, used and freed here; every effect is freed after its text is copied.
    unsafe {
        let handle = minga_core_new();
        let packet = packet4(payload);
        let mut status = MingaFeedStatus::default();
        assert!(minga_core_feed_bytes(
            handle,
            packet.as_ptr(),
            packet.len(),
            &mut status
        ));
        let mut raw = MingaCoreEffect::default();
        while minga_core_take_effect(handle, &mut raw) {
            let text = if raw.text_buf.ptr.is_null() {
                Vec::new()
            } else {
                slice::from_raw_parts(raw.text_buf.ptr, raw.text_buf.len).to_vec()
            };
            out.push(FfiEffect { raw, text });
            minga_core_free_effect(raw);
        }
        minga_core_free(handle);
    }
    out
}

/// The C ABI hands the shell each field of each effect, text as UTF-8 with U+FFFD where the BEAM's bytes were not, and says whether a path is one the shell may act on.
#[test]
fn every_shell_command_fixture_reaches_the_c_abi_with_its_fields() {
    for fixture in shell_fixtures() {
        let payload = payload_of(&fixture).expect("payload");
        let effects = ffi_effects(&payload);
        assert_eq!(effects.len(), 1, "{}", name_of(&fixture));
        let FfiEffect { raw, text } = &effects[0];
        let text = std::str::from_utf8(text).expect("effect text is UTF-8");
        let lossy = |key: &str| {
            String::from_utf8_lossy(&expected(&fixture, key).as_bytes().expect("bytes"))
                .into_owned()
        };
        match fixture.get("message").and_then(Json::as_str).unwrap() {
            "set_link_cursor" => {
                assert_eq!(raw.kind, 12);
                int(&fixture, "Active", u64::from(raw.u32_arg));
            }
            "register_font" => {
                assert_eq!(raw.kind, 13);
                int(&fixture, "FontID", u64::from(raw.u32_arg));
                let name = expected(&fixture, "Name").as_bytes().unwrap();
                assert_eq!(text, std::str::from_utf8(&name).unwrap_or(""));
            }
            "presentation_operation" => {
                assert_eq!(raw.kind, 14);
                int(&fixture, "OperationID", raw.u64_arg);
                int(&fixture, "TargetToken", raw.u64_aux);
                int(&fixture, "ApplicationRevision", u64::from(raw.u32_arg));
                int(&fixture, "WindowID", u64::from(raw.u32_aux & 0xFFFF));
                int(&fixture, "Postcondition", u64::from(raw.u32_aux >> 16));
            }
            "gui_request" => {
                assert_eq!(raw.kind, 15);
                int(&fixture, "RequestID", u64::from(raw.u32_arg));
                int(&fixture, "RequestType", u64::from(raw.u32_aux & 0xFF));
                let sent = expected(&fixture, "SuggestedPath").as_bytes().unwrap();
                let exact = std::str::from_utf8(&sent).is_ok();
                assert_eq!(raw.u32_aux & 0x100 != 0, exact, "{}", name_of(&fixture));
                assert_eq!(text, lossy("SuggestedPath"));
            }
            "gui_file_location_action" => {
                assert_eq!(raw.kind, 16);
                int(&fixture, "Kind", u64::from(raw.u32_arg));
                let sent = expected(&fixture, "Path").as_bytes().unwrap();
                let openable = std::str::from_utf8(&sent).is_ok_and(|p| p.starts_with('/'));
                assert_eq!(raw.u32_aux == 1, openable, "{}", name_of(&fixture));
                assert_eq!(text, lossy("Path"));
            }
            "gui_drop_result" => {
                assert_eq!(raw.kind, 17);
                int(&fixture, "DropID", u64::from(raw.u32_arg));
                int(&fixture, "Outcome", u64::from(raw.u32_aux));
                assert_eq!(text, lossy("Announcement"));
            }
            other => panic!("unexpected message {other}"),
        }
    }
}

/// A shell command inside a frame runs once, after the frame publishes, and never for a frame the core refused.
#[test]
fn a_shell_command_inside_a_frame_runs_only_when_the_frame_publishes() {
    let link = [opcodes::SET_LINK_CURSOR, 1];
    let mut good = begin_frame(1, 0, 1);
    good.extend(full_theme_cmd());
    good.extend(gui_window_content_cmd(1, 0, 0, &[(1, 0, b"hello")]));
    good.extend(link);
    good.extend(commit_frame(1, 0));
    let mut core = MingaCore::new();
    assert_eq!(core.feed_bytes(&packet4(&good)).frames_committed, 1);
    assert_eq!(core.take_effect(), Some(Effect::LinkCursor(true)));

    // A delta whose base the core does not hold is refused, so its link cursor never reaches the shell.
    let mut refused = begin_frame(3, 9, 1);
    refused.extend(link);
    refused.extend(commit_frame(3, 0));
    assert_eq!(core.feed_bytes(&packet4(&refused)).frames_rejected, 1);
    assert_eq!(core.take_effect(), None);
}

fn ids(list: MingaWindowIds) -> Vec<u16> {
    if list.len == 0 {
        return Vec::new();
    }
    // SAFETY: the list borrows from a snapshot that is still live.
    unsafe { slice::from_raw_parts(list.ptr, list.len) }.to_vec()
}

/// The editor snapshot reports which windows the frame it publishes changed, as the shell reuses every window the frame left alone.
#[test]
fn the_editor_snapshot_reports_which_windows_its_frame_changed() {
    let mut keyframe = begin_frame(1, 0, 1);
    keyframe.extend(full_theme_cmd());
    keyframe.extend(gui_window_content_cmd(1, 0, 0, &[(1, 0, b"one")]));
    keyframe.extend(gui_window_content_cmd(2, 0, 0, &[(2, 0, b"two")]));
    keyframe.extend(commit_frame(1, 0));
    let mut delta = begin_frame(2, 1, 1);
    delta.extend(gui_window_content_cmd(2, 0, 0, &[(3, 0, b"three")]));
    delta.extend(crate::tests::gui_line_spacing_cmd(150));
    delta.extend(commit_frame(2, 0));

    // SAFETY: the handle and every snapshot are created, read and freed here.
    unsafe {
        let handle = minga_core_new();
        let mut status = MingaFeedStatus::default();
        let read = |handle| {
            let snapshot = minga_core_editor_snapshot(handle);
            assert!(!snapshot.is_null());
            let mut facts = MingaFrameFacts::default();
            assert!(minga_editor_snapshot_frame_facts(snapshot, &mut facts));
            let lists = [
                facts.content_changed,
                facts.chrome_changed,
                facts.full_refresh,
                facts.rows_changed,
                facts.state_changed,
            ]
            .map(ids);
            (facts, lists, snapshot)
        };

        let packet = packet4(&keyframe);
        assert!(minga_core_feed_bytes(
            handle,
            packet.as_ptr(),
            packet.len(),
            &mut status
        ));
        let (facts, lists, first) = read(handle);
        assert!(facts.keyframe && !facts.editor_changed && !facts.has_line_spacing);
        assert_eq!(lists[0], vec![1, 2]);

        let packet = packet4(&delta);
        assert!(minga_core_feed_bytes(
            handle,
            packet.as_ptr(),
            packet.len(),
            &mut status
        ));
        let (facts, lists, second) = read(handle);
        assert!(!facts.keyframe);
        assert!(facts.editor_changed && facts.text_metrics_changed);
        assert!(facts.has_line_spacing);
        assert_eq!(facts.line_spacing_x100, 150);
        assert!(!facts.has_cursor_animation);
        assert_eq!(lists[0], vec![2]);
        assert!(lists[1].is_empty());
        assert!(lists[2].is_empty());
        assert_eq!(lists[3], vec![2]);
        assert_eq!(lists[4], vec![2]);

        // A snapshot keeps the facts of the frame it was taken for, and a refused frame changes none.
        let mut refused = begin_frame(4, 9, 1);
        refused.extend(commit_frame(4, 0));
        let packet = packet4(&refused);
        assert!(minga_core_feed_bytes(
            handle,
            packet.as_ptr(),
            packet.len(),
            &mut status
        ));
        let mut kept = MingaFrameFacts::default();
        assert!(minga_editor_snapshot_frame_facts(first, &mut kept));
        assert!(kept.keyframe);
        let (facts, _, third) = read(handle);
        assert!(!facts.keyframe && facts.has_line_spacing);

        minga_core_free(handle);
        // The lists borrow from the snapshot, which outlives the session.
        assert_eq!(ids(kept.content_changed), vec![1, 2]);
        for snapshot in [first, second, third] {
            minga_editor_snapshot_free(snapshot);
        }
        assert!(!minga_editor_snapshot_frame_facts(ptr::null(), &mut kept));
    }
}

/// A settlement names the presentation target its frame sent even when the core refused the frame, so the shell fails the operation waiting on it at once.
#[test]
fn a_refused_frame_still_reports_its_presentation_target() {
    let mut target = vec![opcodes::PRESENTATION_TARGET];
    target.extend(77u64.to_be_bytes());
    target.extend(1u16.to_be_bytes());
    target.extend(5u32.to_be_bytes());
    target.push(1);
    let mut refused = begin_frame(2, 9, 1);
    refused.extend(&target);
    refused.extend(commit_frame(2, 0));
    let mut framer = PacketAssembler::default();
    framer.push(&packet4(&refused));
    let deliveries = framer
        .next_packet_deliveries()
        .unwrap()
        .expect("a whole packet");
    let mut core = MingaCore::new();
    core.receive(deliveries);
    let settlement: Settlement = match core.settle_step(SwiftInput::CoreOnly) {
        SettleStep::Settled(settlement) => settlement,
        other => panic!("{other:?}"),
    };
    assert!(matches!(settlement.status, SettledStatus::Rejected { .. }));
    let found = settlement.presentation_target.expect("the frame's target");
    assert_eq!(
        (
            found.token,
            found.window_id,
            found.revision,
            found.focus_required
        ),
        (77, 1, 5, true)
    );
}
