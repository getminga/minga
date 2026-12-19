//! What the core commits from each BEAM-encoded editor command in the protocol golden fixtures, and what it hands the shell for each out-of-band command.
//!
//! minga-wire's golden tests prove the decoders read every fixture as the BEAM's encoder was given it. These prove the next step, which macOS used to check against its own Swift decoder (#5959): a keyframe holding a fixture's command publishes exactly those values in the committed model and chrome, with text checked as the core checks it, and an out-of-band command becomes one effect holding them. The fixtures are read only through minga-wire's reader (`minga_wire::test_support`).

use minga_frontend_core::Effect;
use minga_frontend_core::columns::checked_text;
use minga_model::pure::text::text_or_empty;
use minga_wire::generated::golden::{
    GoldenValue, golden_diagnostic_range, golden_document_highlight, golden_gui_focus_owner,
    golden_gui_window_content_accessibility, golden_gui_window_content_geometry,
    golden_gui_window_content_scroll_presentation, golden_gui_window_content_selection,
    golden_gutter_diagnostic_mark, golden_gutter_review_mark, golden_pane_file_icon,
    golden_pane_file_identity, golden_pane_minga_cursor, golden_search_match, golden_span,
};
use minga_wire::test_support::{Json, load_fixtures, matches, name_of, payload_of};

use minga_model::pure::theme::REQUIRED_THEME_SLOTS;
use minga_wire::codec::write_string16;
use minga_wire::generated::enums::FrameRejectionReason;
use minga_wire::generated::opcodes;

use crate::state::{MingaCore, SettleStep, SettledStatus};
use crate::stream::PacketAssembler;
use crate::tests::{begin_frame, commit_frame, full_theme_cmd, gui_window_content_cmd, packet4};

/// The fixtures of one message; panics when there are none, so a renamed message cannot pass silently.
fn fixtures(message: &str) -> Vec<Json> {
    let found: Vec<Json> = load_fixtures("beam_to_frontend.json")
        .into_iter()
        .filter(|f| f.get("message").and_then(Json::as_str) == Some(message))
        .collect();
    assert!(!found.is_empty(), "no golden fixture for {message}");
    found
}

fn expected<'a>(fixture: &'a Json, key: &str) -> &'a Json {
    fixture
        .get("expected")
        .and_then(|e| e.get(key))
        .unwrap_or_else(|| panic!("{}: no expected {key}", name_of(fixture)))
}

fn field<'a>(value: &'a Json, key: &str) -> &'a Json {
    value
        .get(key)
        .unwrap_or_else(|| panic!("no {key} in {value:?}"))
}

fn int_of(value: &Json, key: &str) -> u64 {
    field(value, key)
        .as_u64()
        .unwrap_or_else(|| panic!("{key} is not an integer in {value:?}"))
}

fn bytes_of(value: &Json, key: &str) -> Vec<u8> {
    field(value, key)
        .as_bytes()
        .unwrap_or_else(|| panic!("{key} is not bytes in {value:?}"))
}

fn same(fixture: &Json, what: &str, got: &GoldenValue, want: &Json) {
    assert!(
        matches(got, want),
        "{}: {what} committed as {got:?}, sent {want:?}",
        name_of(fixture)
    );
}

fn list<T>(items: &[T], golden: fn(&T) -> GoldenValue) -> GoldenValue {
    GoldenValue::List(items.iter().map(golden).collect())
}

fn keyframe(commands: &[&[u8]]) -> Vec<u8> {
    let mut frame = begin_frame(1, 0, 1);
    frame.extend(full_theme_cmd());
    for command in commands {
        frame.extend_from_slice(command);
    }
    frame.extend(commit_frame(1, 0));
    frame
}

/// A core that committed one keyframe holding the theme and `commands`.
fn committed_keyframe(fixture: &Json, commands: &[&[u8]]) -> MingaCore {
    let mut core = MingaCore::new();
    let summary = core.feed_bytes(&packet4(&keyframe(commands)));
    assert!(
        summary.ok && summary.frames_committed == 1,
        "{}: the keyframe holding it commits ({summary:?})",
        name_of(fixture)
    );
    core
}

/// How the core settles one keyframe holding the theme and `commands`.
fn settled_keyframe(commands: &[&[u8]]) -> SettledStatus {
    let mut framer = PacketAssembler::default();
    framer.push(&packet4(&keyframe(commands)));
    let deliveries = framer
        .next_packet_deliveries()
        .unwrap()
        .expect("a whole packet");
    let mut core = MingaCore::new();
    core.receive(deliveries);
    match core.settle_step() {
        SettleStep::Settled(settlement) => settlement.status,
        other => panic!("{other:?}"),
    }
}

/// Every `gui_window_content` fixture commits the window it describes: its header, every row with its spans and inline objects, each overlay section, its geometry and scroll presentation, and the pane facts the chrome keeps beside it. Text is checked as the core checks it (UTF-8 without a leading byte order mark, empty otherwise).
#[test]
fn every_window_content_fixture_commits_the_window_it_describes() {
    for fixture in fixtures("gui_window_content") {
        let payload = payload_of(&fixture).expect("payload");
        // A span may name only a registered font, so the frame registers each one the fixture's spans name.
        let mut fonts = Vec::new();
        for row in expected(&fixture, "Rows").as_array().unwrap_or(&[]) {
            for span in field(row, "Spans").as_array().unwrap_or(&[]) {
                let id = int_of(span, "FontID") as u8;
                if id != 0 {
                    let mut register = vec![opcodes::REGISTER_FONT, id];
                    write_string16(&mut register, b"Fixture Mono").unwrap();
                    fonts.extend(register);
                }
            }
        }
        let header = expected(&fixture, "Header");
        // Header flags 0x04 and 0x08 mark a resident store. The resident fixtures pin the wire shape of that header; their rows do not fill the viewport totals a final resident store must sum to (`resident_wrapped` sends no viewport at all), so the core refuses them and commits nothing. minga-model's reference corpus replays committed resident stores.
        if int_of(header, "Flags") & 0x0C != 0 {
            let status = settled_keyframe(&[&fonts, &payload]);
            assert!(
                matches!(status, SettledStatus::Rejected { reason, .. } if reason == FrameRejectionReason::InvalidRetainedRows.to_wire()),
                "{}: {status:?}",
                name_of(&fixture)
            );
            continue;
        }
        let core = committed_keyframe(&fixture, &[&fonts, &payload]);
        let window_id = int_of(header, "WindowID") as u16;
        let window = core
            .committed()
            .window(window_id)
            .unwrap_or_else(|| panic!("{}: window {window_id}", name_of(&fixture)));
        let pane = core
            .chrome()
            .window(window_id)
            .unwrap_or_else(|| panic!("{}: pane chrome {window_id}", name_of(&fixture)));
        let cursor = window.cursor();
        assert_eq!(
            [
                u64::from(window.content_epoch()),
                u64::from(cursor.row),
                u64::from(cursor.col),
                u64::from(cursor.shape),
                u64::from(window.scroll_left()),
            ],
            [
                int_of(header, "ContentEpoch"),
                int_of(header, "CursorRow"),
                int_of(header, "CursorCol"),
                int_of(header, "CursorShape"),
                int_of(header, "ScrollLeft"),
            ],
            "{}: header",
            name_of(&fixture)
        );

        let rows = expected(&fixture, "Rows").as_array().unwrap_or(&[]);
        let store = window.store();
        assert_eq!(store.len(), rows.len(), "{}: row count", name_of(&fixture));
        for (index, want) in rows.iter().enumerate() {
            let row = store.row(index).expect("row");
            let context = format!("{} row {index}", name_of(&fixture));
            assert_eq!(
                [
                    u64::from(row.row_type()),
                    row.row_id(),
                    u64::from(row.sent_buf_line()),
                    u64::from(row.content_hash()),
                    u64::from(row.source_lines()),
                ],
                [
                    int_of(want, "RowType"),
                    int_of(want, "RowID"),
                    int_of(want, "BufLine"),
                    int_of(want, "ContentHash"),
                    int_of(want, "SourceLines"),
                ],
                "{context}"
            );
            assert_eq!(
                row.text(),
                text_or_empty(&bytes_of(want, "Text")),
                "{context}: text"
            );
            same(
                &fixture,
                &format!("row {index} spans"),
                &list(row.spans(), golden_span),
                field(want, "Spans"),
            );
            let objects = field(want, "InlineObjects").as_array().unwrap_or(&[]);
            assert_eq!(
                row.inline_objects().len(),
                objects.len(),
                "{context}: objects"
            );
            for (object, sent) in row.inline_objects().iter().zip(objects) {
                assert_eq!(
                    [
                        u64::from(object.start_col),
                        u64::from(object.end_col),
                        u64::from(object.kind),
                        u64::from(object.object_id),
                    ],
                    [
                        int_of(sent, "StartCol"),
                        int_of(sent, "EndCol"),
                        int_of(sent, "Kind"),
                        int_of(sent, "ObjectID"),
                    ],
                    "{context}: object"
                );
                assert_eq!(&*object.label, text_or_empty(&bytes_of(sent, "Label")));
                assert_eq!(
                    &*object.accessibility_label,
                    text_or_empty(&bytes_of(sent, "AccessibilityLabel"))
                );
            }
        }

        let fields = fixture.get("expected").expect("expected values");
        let sent = |key: &str| fields.get(key);
        // A selection of type 0 is no selection.
        match sent("Selection") {
            Some(want) if int_of(want, "Type") != 0 => same(
                &fixture,
                "selection",
                &golden_gui_window_content_selection(window.selection().expect("a selection")),
                want,
            ),
            _ => assert!(window.selection().is_none(), "{}", name_of(&fixture)),
        }
        let empty = Json::Array(Vec::new());
        same(
            &fixture,
            "search matches",
            &list(window.search_matches(), golden_search_match),
            sent("SearchMatches").unwrap_or(&empty),
        );
        same(
            &fixture,
            "diagnostic ranges",
            &list(window.diagnostic_ranges(), golden_diagnostic_range),
            sent("DiagnosticRanges").unwrap_or(&empty),
        );
        same(
            &fixture,
            "document highlights",
            &list(window.document_highlights(), golden_document_highlight),
            sent("DocumentHighlights").unwrap_or(&empty),
        );
        let annotations = sent("Annotations").and_then(Json::as_array).unwrap_or(&[]);
        assert_eq!(window.annotations().len(), annotations.len());
        for (annotation, want) in window.annotations().iter().zip(annotations) {
            assert_eq!(
                [
                    u64::from(annotation.row),
                    u64::from(annotation.kind),
                    u64::from(annotation.fg),
                    u64::from(annotation.bg),
                ],
                [
                    int_of(want, "Row"),
                    int_of(want, "Kind"),
                    int_of(want, "FG"),
                    int_of(want, "BG"),
                ],
                "{}: annotation",
                name_of(&fixture)
            );
            assert_eq!(&*annotation.text, text_or_empty(&bytes_of(want, "Text")));
        }
        match sent("Geometry") {
            Some(want) => same(
                &fixture,
                "geometry",
                &golden_gui_window_content_geometry(window.geometry().expect("geometry")),
                want,
            ),
            None => assert!(window.geometry().is_none()),
        }
        match sent("Cursorline") {
            Some(want) => {
                let cursorline = window.cursorline().expect("a cursorline");
                assert_eq!(
                    [u64::from(cursorline.row), u64::from(cursorline.bg)],
                    [int_of(want, "Row"), int_of(want, "BG")]
                );
            }
            None => assert!(window.cursorline().is_none()),
        }
        match sent("ScrollPresentation") {
            Some(want) => same(
                &fixture,
                "scroll presentation",
                &golden_gui_window_content_scroll_presentation(
                    window.scroll_presentation().expect("scroll presentation"),
                ),
                want,
            ),
            None => assert!(window.scroll_presentation().is_none()),
        }
        let hidden = sent("HiddenRows").and_then(Json::as_array).unwrap_or(&[]);
        assert_eq!(
            window
                .hidden_rows()
                .iter()
                .map(|r| [u64::from(r.start_row), u64::from(r.row_count)])
                .collect::<Vec<_>>(),
            hidden
                .iter()
                .map(|r| [int_of(r, "StartRow"), int_of(r, "RowCount")])
                .collect::<Vec<_>>(),
            "{}: hidden rows",
            name_of(&fixture)
        );

        match sent("Accessibility") {
            Some(want) => same(
                &fixture,
                "accessibility",
                &golden_gui_window_content_accessibility(
                    pane.accessibility.as_deref().expect("accessibility"),
                ),
                want,
            ),
            None => assert!(pane.accessibility.is_none()),
        }
        let inner = |key: &str, inner: &str| sent(key).map(|section| field(section, inner));
        match inner("FileIdentity", "Identity") {
            Some(want) => same(
                &fixture,
                "file identity",
                &golden_pane_file_identity(pane.file_identity.as_ref().expect("file identity")),
                want,
            ),
            None => assert!(pane.file_identity.is_none()),
        }
        match inner("FileIcon", "Icon") {
            Some(want) => same(
                &fixture,
                "file icon",
                &golden_pane_file_icon(pane.file_icon.as_ref().expect("file icon")),
                want,
            ),
            None => assert!(pane.file_icon.is_none()),
        }
        match inner("ReviewSource", "Source") {
            Some(want) => same(
                &fixture,
                "review source",
                &minga_wire::generated::golden::golden_pane_review_source(
                    pane.review_source.as_ref().expect("review source"),
                ),
                want,
            ),
            None => assert!(pane.review_source.is_none()),
        }
        // The task cursors: the primary first, then the list.
        let mut cursors: Vec<Json> = inner("MingaCursor", "Cursor")
            .into_iter()
            .cloned()
            .collect();
        cursors.extend(
            sent("MingaCursors")
                .and_then(Json::as_array)
                .unwrap_or(&[])
                .iter()
                .cloned(),
        );
        same(
            &fixture,
            "task cursors",
            &list(&pane.minga_cursors, golden_pane_minga_cursor),
            &Json::Array(cursors),
        );
        // `ReviewFrame` is the one section the core reads only for its limits: no surface draws it, so nothing commits it.
    }
}

/// A windowed window of `rows` rows for a gutter of the same window to annotate.
fn windowed_window(window_id: u16, rows: usize) -> Vec<u8> {
    let texts: Vec<(u64, u32, &[u8])> = (0..rows)
        .map(|row| (row as u64 + 1, row as u32, b"line".as_slice()))
        .collect();
    gui_window_content_cmd(window_id, 0, 0, &texts)
}

/// A dense `gui_gutter` fixture commits its window, config, entries in the order sent, cursor diagnostic as sent, diagnostic overview and review marks. The resident fixtures patch or retain a gutter an earlier frame committed, which a lone keyframe does not hold, so `minga-frontend-core`'s gutter tests and the Swift committed-state suite cover them.
#[test]
fn the_dense_gutter_fixture_commits_what_it_sends() {
    let fixture = fixtures("gui_gutter")
        .into_iter()
        .find(|f| name_of(f) == "gui_gutter.windowed_snapshot")
        .expect("the windowed gutter fixture");
    let window = expected(&fixture, "Window");
    let window_id = int_of(window, "WindowID") as u16;
    let entries = expected(&fixture, "Entries").as_array().expect("entries");
    let payload = payload_of(&fixture).expect("payload");
    let core = committed_keyframe(
        &fixture,
        &[&windowed_window(window_id, entries.len()), &payload],
    );
    let gutter = core
        .chrome()
        .window(window_id)
        .and_then(|pane| pane.gutter.as_deref())
        .expect("a committed gutter");

    same(
        &fixture,
        "window",
        &minga_wire::generated::golden::golden_gui_gutter_window(&gutter.window),
        window,
    );
    let config = expected(&fixture, "Config");
    assert_eq!(
        gutter.cursor_line.map(u64::from),
        Some(int_of(config, "CursorLine"))
    );
    assert_eq!(
        u64::from(gutter.number_style.to_wire()),
        int_of(config, "LineNumberStyle")
    );
    same(
        &fixture,
        "entries",
        &list(
            &gutter.dense_entries,
            minga_wire::generated::golden::golden_gutter_entry,
        ),
        expected(&fixture, "Entries"),
    );
    assert_eq!(
        gutter.cursor_diagnostic.as_deref(),
        Some(bytes_of(expected(&fixture, "CursorDiagnostic"), "Message").as_slice())
    );
    assert_eq!(
        gutter.overview_revision,
        Some(int_of(expected(&fixture, "DiagnosticOverview"), "Revision"))
    );
    same(
        &fixture,
        "overview marks",
        &list(&gutter.overview_marks, golden_gutter_diagnostic_mark),
        expected(&fixture, "DiagnosticOverviewMarks"),
    );
    same(
        &fixture,
        "review marks",
        &list(&gutter.review_marks, golden_gutter_review_mark),
        expected(&fixture, "ReviewMarks"),
    );
    let authorship = gutter.authorship.as_deref().expect("authorship");
    assert_eq!(
        authorship.revision,
        int_of(expected(&fixture, "Authorship"), "Revision")
    );
    for label in expected(&fixture, "AuthorshipLabels")
        .as_array()
        .expect("labels")
    {
        assert_eq!(
            authorship
                .unit_labels
                .get(&int_of(label, "Unit"))
                .map(String::as_str),
            Some(text_or_empty(&bytes_of(label, "Label")))
        );
    }
}

/// The per-window chrome commands commit for the window they name: the indent guides as sent, and the text presentation identity pointer and input method intents name.
#[test]
fn indent_guide_and_text_presentation_fixtures_commit_for_their_window() {
    for fixture in fixtures("gui_indent_guides") {
        let payload = payload_of(&fixture).expect("payload");
        let window_id = int_of(fixture.get("expected").unwrap(), "WindowID") as u16;
        let core = committed_keyframe(&fixture, &[&windowed_window(window_id, 1), &payload]);
        let guides = core
            .chrome()
            .window(window_id)
            .and_then(|pane| pane.guides.as_deref())
            .unwrap_or_else(|| panic!("{}: guides", name_of(&fixture)));
        let want = fixture.get("expected").unwrap();
        assert_eq!(
            [
                u64::from(guides.tab_width),
                u64::from(guides.active_guide_col)
            ],
            [int_of(want, "TabWidth"), int_of(want, "ActiveGuideCol")],
            "{}",
            name_of(&fixture)
        );
        let ints = |key: &str| -> Option<Vec<u64>> {
            want.get(key).map(|v| {
                v.as_array()
                    .unwrap_or(&[])
                    .iter()
                    .map(|n| n.as_u64().unwrap())
                    .collect()
            })
        };
        assert_eq!(
            Some(guides.guide_cols.iter().map(|&c| u64::from(c)).collect()),
            ints("GuideCols")
        );
        assert_eq!(
            guides
                .indent_levels
                .as_ref()
                .map(|levels| levels.iter().map(|&l| u64::from(l)).collect()),
            ints("IndentLevels"),
            "{}",
            name_of(&fixture)
        );
    }
    for fixture in fixtures("gui_text_presentation") {
        let payload = payload_of(&fixture).expect("payload");
        let want = fixture.get("expected").unwrap();
        let window_id = int_of(want, "WindowID") as u16;
        let core = committed_keyframe(&fixture, &[&windowed_window(window_id, 1), &payload]);
        let pane = core.chrome().window(window_id).expect("pane chrome");
        assert_eq!(
            pane.presentation_id,
            Some(int_of(want, "PresentationID")),
            "{}",
            name_of(&fixture)
        );
    }
}

/// The editor-wide commands inside a frame commit as the chrome and model the shell draws from: the cursor shape, split separators, focus owner, presentation target, line spacing, cursor animation and theme.
#[test]
fn editor_wide_fixtures_commit_what_they_send() {
    for fixture in fixtures("set_cursor_shape") {
        let core = committed_keyframe(&fixture, &[&payload_of(&fixture).unwrap()]);
        let shape = core.chrome().cursor_shape().expect("a cursor shape");
        assert_eq!(
            u64::from(shape.to_wire()),
            int_of(fixture.get("expected").unwrap(), "Shape")
        );
    }
    for fixture in fixtures("gui_split_separators") {
        let core = committed_keyframe(&fixture, &[&payload_of(&fixture).unwrap()]);
        let separators = core.chrome().split_separators().expect("split separators");
        let want = fixture.get("expected").unwrap();
        assert_eq!(u64::from(separators.bg), int_of(want, "BG"));
        assert_eq!(
            separators
                .verticals
                .iter()
                .map(|v| [
                    u64::from(v.col),
                    u64::from(v.start_row),
                    u64::from(v.end_row)
                ])
                .collect::<Vec<_>>(),
            field(want, "Verticals")
                .as_array()
                .unwrap_or(&[])
                .iter()
                .map(|v| [int_of(v, "Col"), int_of(v, "StartRow"), int_of(v, "EndRow")])
                .collect::<Vec<_>>(),
            "{}",
            name_of(&fixture)
        );
        assert_eq!(
            separators
                .horizontals
                .iter()
                .map(|h| [u64::from(h.row), u64::from(h.col), u64::from(h.width)])
                .collect::<Vec<_>>(),
            field(want, "Horizontals")
                .as_array()
                .unwrap_or(&[])
                .iter()
                .map(|h| [int_of(h, "Row"), int_of(h, "Col"), int_of(h, "Width")])
                .collect::<Vec<_>>(),
            "{}",
            name_of(&fixture)
        );
    }
    for fixture in fixtures("gui_focus_owner") {
        let core = committed_keyframe(&fixture, &[&payload_of(&fixture).unwrap()]);
        same(
            &fixture,
            "focus owner",
            &golden_gui_focus_owner(core.chrome().focus().expect("a focus owner")),
            fixture.get("expected").unwrap(),
        );
    }
    for fixture in fixtures("presentation_target") {
        let core = committed_keyframe(&fixture, &[&payload_of(&fixture).unwrap()]);
        let target = core
            .chrome()
            .presentation_target()
            .expect("a presentation target");
        let want = fixture.get("expected").unwrap();
        assert_eq!(
            [
                target.token,
                u64::from(target.window_id),
                u64::from(target.revision),
                u64::from(target.focus_required),
            ],
            [
                int_of(want, "Token"),
                int_of(want, "WindowID"),
                int_of(want, "Revision"),
                int_of(want, "FocusRequired"),
            ],
            "{}",
            name_of(&fixture)
        );
    }
    for fixture in fixtures("gui_line_spacing") {
        let core = committed_keyframe(&fixture, &[&payload_of(&fixture).unwrap()]);
        assert_eq!(
            u64::from(core.chrome().line_spacing_x100()),
            int_of(fixture.get("expected").unwrap(), "SpacingX100"),
            "{}",
            name_of(&fixture)
        );
    }
    for fixture in fixtures("gui_cursor_animation") {
        let core = committed_keyframe(&fixture, &[&payload_of(&fixture).unwrap()]);
        assert_eq!(
            core.chrome().cursor_animation().map(u64::from),
            Some(int_of(fixture.get("expected").unwrap(), "Enabled")),
            "{}",
            name_of(&fixture)
        );
    }
    // A theme replaces the committed one, and a frame whose theme lacks a required slot is refused (`incomplete_theme`), so a fixture's theme follows a keyframe's full one: it commits when it carries every required slot, and otherwise the core keeps the full theme.
    for fixture in fixtures("gui_theme") {
        let mut core = committed_keyframe(&fixture, &[]);
        let before = core.committed().theme().clone();
        let mut delta = begin_frame(2, 1, 1);
        delta.extend(payload_of(&fixture).unwrap());
        delta.extend(commit_frame(2, 0));
        let summary = core.feed_bytes(&packet4(&delta));
        let slots = expected(&fixture, "Slots").as_array().unwrap_or(&[]);
        let complete = REQUIRED_THEME_SLOTS.iter().all(|&required| {
            slots
                .iter()
                .any(|slot| int_of(slot, "SlotID") == u64::from(required))
        });
        let theme = core.committed().theme();
        if complete {
            assert_eq!(summary.frames_committed, 1, "{}", name_of(&fixture));
            assert_eq!(theme.colors().len(), slots.len(), "{}", name_of(&fixture));
            for slot in slots {
                let rgb = (int_of(slot, "R") << 16) | (int_of(slot, "G") << 8) | int_of(slot, "B");
                assert_eq!(
                    theme.color(int_of(slot, "SlotID") as u8).map(u64::from),
                    Some(rgb),
                    "{}",
                    name_of(&fixture)
                );
            }
        } else {
            assert_eq!(summary.frames_rejected, 1, "{}", name_of(&fixture));
            assert_eq!(*theme, before, "{}", name_of(&fixture));
        }
    }
}

/// The one effect a command the BEAM sent outside a frame queues.
fn out_of_band_effects(fixture: &Json) -> Vec<Effect> {
    let mut core = MingaCore::new();
    assert!(
        core.feed_bytes(&packet4(&payload_of(fixture).unwrap())).ok,
        "{}",
        name_of(fixture)
    );
    std::iter::from_fn(|| core.take_effect()).collect()
}

/// Every out-of-band command the shell acts on reaches it as one effect holding what the BEAM's encoder was given: display text checked as UTF-8 (empty when it is not, and fallback families that are not dropped), and the quit response and notification identity as sent.
#[test]
fn every_out_of_band_fixture_becomes_one_effect_holding_the_beams_values() {
    let checked = |want: &Json, key: &str| checked_text(&bytes_of(want, key)).into_owned();
    for message in [
        "set_title",
        "set_window_bg",
        "clipboard_write",
        "set_font",
        "set_font_fallback",
        "protocol_error",
        "agent_desktop_notification",
        "renderer_shutdown",
        "application_quit_response",
    ] {
        for fixture in fixtures(message) {
            let want = fixture.get("expected").unwrap();
            let effects = out_of_band_effects(&fixture);
            let context = name_of(&fixture);
            let [effect] = effects.as_slice() else {
                panic!("{context}: {effects:?}")
            };
            match effect {
                Effect::Title(title) => assert_eq!(*title, checked(want, "Title"), "{context}"),
                Effect::WindowBackground(rgb) => assert_eq!(
                    u64::from(*rgb),
                    (int_of(want, "R") << 16) | (int_of(want, "G") << 8) | int_of(want, "B"),
                    "{context}"
                ),
                Effect::Clipboard { target, text } => {
                    assert_eq!(u64::from(target.to_wire()), int_of(want, "Target"));
                    assert_eq!(*text, checked(want, "Text"), "{context}");
                }
                Effect::Font(font) => {
                    assert_eq!(
                        [
                            u64::from(font.size),
                            u64::from(font.weight.to_wire()),
                            u64::from(font.ligatures),
                        ],
                        [
                            int_of(want, "Size"),
                            int_of(want, "Weight"),
                            int_of(want, "Ligatures"),
                        ],
                        "{context}"
                    );
                    assert_eq!(font.name, bytes_of(want, "Name"), "{context}");
                }
                Effect::FontFallback(families) => {
                    let sent: Vec<String> = field(want, "Families")
                        .as_array()
                        .unwrap_or(&[])
                        .iter()
                        .map(|family| {
                            checked_text(&family.as_bytes().expect("family bytes")).into_owned()
                        })
                        .filter(|family| !family.is_empty())
                        .collect();
                    assert_eq!(*families, sent, "{context}");
                }
                Effect::ProtocolError(error) => {
                    assert_eq!(*error, checked(want, "Message"), "{context}");
                }
                Effect::AgentDesktopNotification(notification) => {
                    assert_eq!(u64::from(notification.kind.to_wire()), int_of(want, "Kind"));
                    assert_eq!(
                        notification.identity.to_vec(),
                        bytes_of(want, "Identity"),
                        "{context}"
                    );
                }
                Effect::Shutdown => assert_eq!(message, "renderer_shutdown"),
                Effect::QuitResponse(response) => {
                    assert_eq!(
                        [
                            u64::from(response.request_id),
                            u64::from(response.outcome.to_wire()),
                            u64::from(response.dirty_count),
                        ],
                        [
                            int_of(want, "RequestID"),
                            int_of(want, "Outcome"),
                            int_of(want, "DirtyCount"),
                        ],
                        "{context}"
                    );
                    assert_eq!(response.buffer_name, bytes_of(want, "BufferName"));
                    assert_eq!(response.detail, bytes_of(want, "Detail"), "{context}");
                }
                other => panic!("{context}: unexpected effect {other:?}"),
            }
        }
    }
}
