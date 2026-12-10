//! One test per state-related bug configuration in `specs/frame-protocol/bugs/`, written against the `FrameModel` trait.
//!
//! Each function here is the test for the configuration it is named after. It builds its frames by hand, says what status each one must get and what the committed state must then be, and returns the first thing that was wrong. None of them runs the reference: what they expect is written out, so they also hold the reference to the model (`tests/reference.rs` runs them on it).
//!
//! `frame_model_tests!` turns them into `#[test]` functions for a model type, together with the generated comparison and the corpus replay.

use minga_wire::Command;
use minga_wire::generated::enums::FrameRejectionReason;
use minga_wire::generated::messages::{
    GuiWindowContentGeometry, GuiWindowContentScrollPresentation, Rect,
};
use minga_wire::hand::gui_theme::GuiTheme;

use crate::build::{
    Entry, Splice, SpliceList, hydration, indent_guides, overlay_delta, register_font, rows_delta,
    theme, theme_slots, viewport_delta,
};
use crate::frame::{Frame, FrameEnd, Status};
use crate::generate::{
    content_hash, full_window, plain_semantics, rows_delta_header, sections_of, semantics_delta,
    spliced_semantics, viewport_delta_header, window_commands,
};
use crate::harness::{FrameModel, first_difference};
use crate::reference::theme_colors;
use crate::rows::{ROW_NORMAL, ROW_WRAP_CONTINUATION, SCROLL_WRAPPED};
use crate::state::{Committed, Cursor, Font, Identity, Row, StoreMode, ThemeColor, Window};

/// The colours `build::theme(seed)` leaves committed.
pub fn theme_state(seed: u32) -> Vec<ThemeColor> {
    theme_colors(&GuiTheme {
        slots: theme_slots(seed),
    })
}

/// One normal row on source line `line` of window `window_id`.
pub fn text_row(window_id: u16, line: u32, text: &str) -> Row {
    let mut row = Row {
        row_type: ROW_NORMAL,
        row_id: u64::from(window_id) * 1000 + u64::from(line),
        buf_line: line,
        content_hash: 0,
        source_lines: 1,
        text: text.as_bytes().to_vec(),
        spans: Vec::new(),
        inline_objects: Vec::new(),
    };
    row.content_hash = content_hash(&row);
    row
}

/// A valid window of store mode `mode` with one normal row per text, on lines 0, 1, 2 and so on. `full_window` of it is a command that leaves exactly this window committed.
pub fn text_window(window_id: u16, content_epoch: u32, mode: StoreMode, texts: &[&str]) -> Window {
    let mut rows = Vec::new();
    for (line, text) in texts.iter().enumerate() {
        rows.push(text_row(window_id, line as u32, text));
    }
    let mut window = Window {
        window_id,
        content_epoch,
        mode,
        rows,
        ..Window::default()
    };
    set_resident_sections(&mut window);
    window
}

/// `window` with plain semantics for its rows (`generate::plain_semantics`, revision 1), which `generate::window_commands` then sends as a keyframe `gui_resident_semantics`.
pub fn with_semantics(mut window: Window) -> Window {
    window.semantics = Some(plain_semantics(&window, 1, 1));
    window
}

/// Gives a resident window the pane geometry that counts its rows, and a wrapped one its scroll presentation, both anchored on line 0, and its semantics when it has none, because a wrapped window is never committed without them. A windowed window is left alone.
pub fn set_resident_sections(window: &mut Window) {
    if window.mode == StoreMode::Windowed {
        return;
    }
    if window.mode == StoreMode::ResidentWrapped && window.semantics.is_none() {
        window.semantics = Some(plain_semantics(window, 1, 1));
    }
    let rect = Rect {
        row: 0,
        col: 0,
        width: 80,
        height: 24,
    };
    let mut lines = 0;
    for row in &window.rows {
        lines += row.source_lines;
    }
    window.geometry = Some(GuiWindowContentGeometry {
        window_id: window.window_id,
        total_rect: rect.clone(),
        content_rect: rect.clone(),
        text_rect: rect.clone(),
        gutter_rect: rect.clone(),
        clip_rect: rect,
        viewport_rows: 24,
        viewport_cols: 80,
        viewport_total_lines: lines,
        viewport_total_visual_rows: window.rows.len() as u32,
        ..GuiWindowContentGeometry::default()
    });
    if window.mode == StoreMode::ResidentWrapped {
        window.scroll_presentation = Some(GuiWindowContentScrollPresentation {
            window_id: window.window_id,
            flags: SCROLL_WRAPPED,
            content_epoch: window.content_epoch,
            ..GuiWindowContentScrollPresentation::default()
        });
    }
}

/// The `gui_window_rows_delta` that appends one row to `window`, and the window it leaves. For a window with semantics this is only the row command; `append_row_commands` adds the `gui_resident_semantics` that must follow it.
pub fn append_row(window: &Window, text: &str) -> (Command, Window) {
    let (mut commands, after) = append_row_commands(window, text);
    (commands.remove(0), after)
}

/// The commands that append one row to `window`, and the window they leave: the `gui_window_rows_delta`, and for a window with semantics the delta `gui_resident_semantics` with the same splice.
pub fn append_row_commands(window: &Window, text: &str) -> (Vec<Command>, Window) {
    let mut after = window.clone();
    after
        .rows
        .push(text_row(window.window_id, window.rows.len() as u32, text));
    set_resident_sections(&mut after);
    let count = window.rows.len() as u32;
    let command = rows_delta(
        Some(&rows_delta_header(&after)),
        None,
        Some(&SpliceList {
            base_row_count: count,
            result_row_count: count + 1,
            splices: vec![Splice {
                start_index: count,
                delete_count: 0,
                insert: vec![Entry::Full(after.rows[count as usize].clone())],
            }],
        }),
        &sections_of(&after),
    );
    let mut commands = vec![command];
    if let Some(held) = &window.semantics {
        let splice = [(count, 0, 1)];
        let (semantics, inserted) = spliced_semantics(held, &after, &splice, 0);
        commands.push(semantics_delta(
            window.window_id,
            held.revision,
            &semantics,
            &splice,
            &inserted,
        ));
        after.semantics = Some(semantics);
    }
    (commands, after)
}

/// A `gui_window_rows_delta` for `window` that inserts a ref to a row the window does not hold.
pub fn missing_row_delta(window: &Window) -> Command {
    let count = window.rows.len() as u32;
    rows_delta(
        Some(&rows_delta_header(window)),
        None,
        Some(&SpliceList {
            base_row_count: count,
            result_row_count: count + 1,
            splices: vec![Splice {
                start_index: count,
                delete_count: 0,
                insert: vec![Entry::Ref {
                    row_id: 999_999,
                    content_hash: 1,
                }],
            }],
        }),
        &sections_of(window),
    )
}

/// A cursor move for a window nothing holds.
fn absent_window_command() -> Command {
    overlay_delta(77, 1, Cursor::default(), None, None)
}

/// A model under test and the committed state it must hold.
struct Script<M: FrameModel> {
    model: M,
    expected: Committed,
    name: &'static str,
}

impl<M: FrameModel> Script<M> {
    /// A new model, which must hold nothing.
    fn new(name: &'static str) -> Result<Script<M>, String> {
        let script = Script {
            model: M::new(),
            expected: Committed::default(),
            name,
        };
        script.check_state("a new model")?;
        Ok(script)
    }

    fn check_state(&self, what: &str) -> Result<(), String> {
        match first_difference(&self.expected, &self.model.committed()) {
            None => Ok(()),
            Some(difference) => Err(format!(
                "{}: after {what}, the committed state is wrong: {difference}",
                self.name
            )),
        }
    }

    fn check_status(
        &self,
        what: &str,
        status: &Option<Status>,
        expected: &Option<Status>,
    ) -> Result<(), String> {
        if status == expected {
            Ok(())
        } else {
            Err(format!(
                "{}: {what} was answered with {status:?}, expected {expected:?}",
                self.name
            ))
        }
    }

    /// The frame must be applied, answered with `frame_applied` for it, and leave `theme`, `fonts` and `windows` committed under its identity.
    fn applies(
        &mut self,
        what: &str,
        frame: &Frame,
        theme: Vec<ThemeColor>,
        fonts: Vec<Font>,
        windows: Vec<Window>,
    ) -> Result<(), String> {
        let status = self.model.apply(frame);
        self.check_status(what, &status, &Some(Status::applied(frame)))?;
        self.expected = Committed {
            identity: Some(Identity {
                generation: frame.generation(),
                frame_seq: frame.frame_seq(),
            }),
            theme,
            fonts,
            windows,
        };
        self.check_state(what)
    }

    /// The frame must be answered with `frame_rejected` for `reason`, naming the committed `frame_seq`, and change nothing.
    fn rejects(
        &mut self,
        what: &str,
        frame: &Frame,
        reason: FrameRejectionReason,
    ) -> Result<(), String> {
        let last_applied = self.expected.last_applied_frame_seq();
        let status = self.model.apply(frame);
        self.check_state(what)?;
        self.check_status(
            what,
            &status,
            &Some(Status::rejected(frame, last_applied, reason)),
        )
    }

    /// The frame must be answered with `window_ref_miss` for `window_id`, naming the committed `frame_seq`, and change nothing.
    fn misses(&mut self, what: &str, frame: &Frame, window_id: u16) -> Result<(), String> {
        let last_applied = self.expected.last_applied_frame_seq();
        let status = self.model.apply(frame);
        self.check_state(what)?;
        self.check_status(
            what,
            &status,
            &Some(Status::ref_miss(frame, last_applied, window_id)),
        )
    }

    /// The frame must get no status at all and change nothing.
    fn drops(&mut self, what: &str, frame: &Frame) -> Result<(), String> {
        let status = self.model.apply(frame);
        self.check_state(what)?;
        self.check_status(what, &status, &None)
    }
}

/// `rust-ack-before-publish.cfg`: `frame_applied` comes only from the result of a publish.
///
/// Every frame the model answers with `frame_applied` must be the committed frame at that moment, with its content readable, and every frame that cannot be published must get another answer. The second half is where the bug shows: a frontend that acknowledges on receipt says "applied" for a frame whose content then fails.
pub fn rust_ack_before_publish<M: FrameModel>() -> Result<(), String> {
    let mut script = Script::<M>::new("rust-ack-before-publish")?;
    let one = text_window(1, 1, StoreMode::Windowed, &["one", "two"]);

    // A keyframe whose last command fails: by the time the fault is found, the theme and a whole window have been read.
    let failing_keyframe = Frame::committed(
        1,
        1,
        0,
        vec![theme(1), full_window(&one), absent_window_command()],
    );
    script.rejects(
        "a keyframe whose last command fails",
        &failing_keyframe,
        FrameRejectionReason::MissingWindowReference,
    )?;

    let keyframe = Frame::committed(1, 2, 0, vec![theme(1), full_window(&one)]);
    script.applies(
        "a valid keyframe",
        &keyframe,
        theme_state(1),
        Vec::new(),
        vec![one.clone()],
    )?;

    // A delta that is valid until its last command.
    let (append, _) = append_row(&one, "three");
    let failing_delta = Frame::committed(1, 3, 2, vec![append.clone(), missing_row_delta(&one)]);
    script.misses(
        "a delta whose last command refers to a row nobody holds",
        &failing_delta,
        1,
    )?;

    // A frame that never reached its commit_frame.
    let cut_short = Frame::committed(1, 4, 2, vec![append.clone()]).with_end(FrameEnd::Truncated);
    script.rejects(
        "a delta that was cut short",
        &cut_short,
        FrameRejectionReason::Truncation,
    )?;

    let (append, two_rows_more) = append_row(&one, "three");
    let delta = Frame::committed(1, 5, 2, vec![append]);
    script.applies(
        "a valid delta",
        &delta,
        theme_state(1),
        Vec::new(),
        vec![two_rows_more],
    )
}

/// `rust-rejected-frame-publishes-part.cfg`: a frame that fails leaves the committed state equal to what it was, `frame_seq` included.
///
/// Each failing frame here changes several things before it fails: the theme, a font, a retained window, a new window. None of it may show.
pub fn rust_rejected_frame_publishes_part<M: FrameModel>() -> Result<(), String> {
    let mut script = Script::<M>::new("rust-rejected-frame-publishes-part")?;
    let one = text_window(1, 1, StoreMode::Windowed, &["one", "two"]);
    let two = text_window(2, 2, StoreMode::Resident, &["alpha", "beta", "gamma"]);
    let fonts = vec![Font {
        id: 1,
        name: b"Mono".to_vec(),
    }];
    let keyframe = Frame::committed(
        1,
        10,
        0,
        vec![
            theme(1),
            register_font(1, "Mono"),
            full_window(&one),
            full_window(&two),
        ],
    );
    let windows = vec![one.clone(), two.clone()];
    script.applies(
        "the keyframe",
        &keyframe,
        theme_state(1),
        fonts.clone(),
        windows.clone(),
    )?;

    let (append_one, _) = append_row(&one, "three");
    let (append_two, _) = append_row(&two, "delta");
    let three = text_window(3, 3, StoreMode::ResidentWrapped, &["new"]);
    let changes = vec![
        theme(2),
        register_font(1, "Renamed"),
        register_font(2, "Second"),
        append_one,
        append_two,
        full_window(&three),
        hydration(3, &plain_semantics(&three, 1, 1)),
        overlay_delta(
            1,
            1,
            Cursor {
                visible: true,
                row: 1,
                col: 1,
                shape: 1,
            },
            None,
            None,
        ),
    ];

    let mut commands = changes.clone();
    commands.push(absent_window_command());
    script.misses(
        "a delta that fails on its last command",
        &Frame::committed(1, 11, 10, commands),
        77,
    )?;

    let mut commands = changes.clone();
    commands.push(indent_guides(42));
    script.misses(
        "a delta that fails when it is finished",
        &Frame::committed(1, 12, 10, commands),
        42,
    )?;

    let mut stale_epoch = one.clone();
    stale_epoch.content_epoch = 9;
    let mut commands = changes.clone();
    commands.push(append_row(&stale_epoch, "late").0);
    script.rejects(
        "a delta that fails on a content epoch",
        &Frame::committed(1, 13, 10, commands),
        FrameRejectionReason::WindowEpochMismatch,
    )?;

    script.rejects(
        "a delta whose commit_frame names another frame",
        &Frame::committed(1, 14, 10, changes.clone()).with_end(FrameEnd::Commit(
            minga_wire::hand::commit_frame::CommitFrame {
                frame_seq: 15,
                input_seq: 0,
            },
        )),
        FrameRejectionReason::CommitSequenceMismatch,
    )?;

    script.rejects(
        "a delta that did not decode",
        &Frame::committed(1, 15, 10, changes.clone()).with_end(FrameEnd::DecodeFailure),
        FrameRejectionReason::DecodeFailure,
    )?;

    // A keyframe that fails must not empty the windows either.
    let mut commands = vec![theme(3), full_window(&three)];
    commands.push(absent_window_command());
    script.rejects(
        "a keyframe that fails on its last command",
        &Frame::committed(2, 16, 0, commands),
        FrameRejectionReason::MissingWindowReference,
    )?;
    script.rejects(
        "a keyframe with no theme",
        &Frame::committed(2, 17, 0, vec![full_window(&three)]),
        FrameRejectionReason::MissingTheme,
    )?;

    // The state is still the keyframe's, so a delta on it still applies.
    let (append_one, one_more) = append_row(&one, "three");
    script.applies(
        "a delta on the frame that was committed all along",
        &Frame::committed(1, 18, 10, vec![append_one]),
        theme_state(1),
        fonts,
        vec![one_more, two],
    )
}

/// `rust-keyframe-seeded-from-retained-state.cfg`: a keyframe starts from empty state and applies whatever the retained state holds, including windows that switched kind.
pub fn rust_keyframe_seeded_from_retained_state<M: FrameModel>() -> Result<(), String> {
    let mut script = Script::<M>::new("rust-keyframe-seeded-from-retained-state")?;
    let one = text_window(1, 1, StoreMode::Windowed, &["one", "two"]);
    let two = with_semantics(text_window(2, 2, StoreMode::Resident, &["alpha", "beta"]));
    let three = text_window(3, 3, StoreMode::ResidentWrapped, &["x"]);
    script.applies(
        "the first keyframe",
        &Frame::committed(
            1,
            1,
            0,
            [
                vec![theme(1)],
                window_commands(&one),
                window_commands(&two),
                window_commands(&three),
            ]
            .concat(),
        ),
        theme_state(1),
        Vec::new(),
        vec![one.clone(), two.clone(), three.clone()],
    )?;

    // Window 1 comes back as a resident store and window 2 as content with no resident semantics, both under the content epochs they had, with other rows. Window 3 is not sent.
    let one_resident = text_window(1, 1, StoreMode::Resident, &["uno", "dos", "tres"]);
    let two_plain = text_window(2, 2, StoreMode::Resident, &["only"]);
    // In a delta that switch is refused: window 2 held semantics, so new rows for it need new semantics.
    script.rejects(
        "a delta that switches a window's kind",
        &Frame::committed(1, 2, 1, vec![full_window(&two_plain)]),
        FrameRejectionReason::InvalidRetainedRows,
    )?;
    // In a keyframe it applies, because a keyframe owes nothing to what was retained. This is #3886: a frontend that remembered window 2's semantics refused this keyframe and every one after it.
    script.applies(
        "a keyframe whose windows switched kind",
        &Frame::committed(
            1,
            2,
            0,
            vec![
                theme(1),
                full_window(&one_resident),
                full_window(&two_plain),
            ],
        ),
        theme_state(1),
        Vec::new(),
        vec![one_resident.clone(), two_plain.clone()],
    )?;

    // Window 3 was retained before the keyframe and is gone after it.
    script.misses(
        "a delta for a window the keyframe did not send",
        &Frame::committed(1, 3, 2, vec![append_row(&three, "y").0]),
        3,
    )?;

    // A keyframe cannot lean on a retained window, nor on a retained row.
    let (append_two, _) = append_row(&two_plain, "more");
    script.rejects(
        "a keyframe with a delta for a retained window",
        &Frame::committed(1, 4, 0, vec![theme(1), append_two]),
        FrameRejectionReason::MissingWindowReference,
    )?;
    script.rejects(
        "a keyframe that names a retained window",
        &Frame::committed(1, 5, 0, vec![theme(1), indent_guides(1)]),
        FrameRejectionReason::MissingWindowReference,
    )?;

    // A keyframe with no windows leaves none, and one in the wrapped kind applies over a windowed one.
    script.applies(
        "a keyframe with no windows",
        &Frame::committed(1, 6, 0, vec![theme(1)]),
        theme_state(1),
        Vec::new(),
        Vec::new(),
    )?;
    let two_wrapped = text_window(2, 2, StoreMode::ResidentWrapped, &["wrapped"]);
    script.applies(
        "a keyframe after an empty one",
        &Frame::committed(
            2,
            7,
            0,
            [vec![theme(2)], window_commands(&two_wrapped)].concat(),
        ),
        theme_state(2),
        Vec::new(),
        vec![two_wrapped],
    )
}

/// `rust-keeps-pipes-across-manager-restart.cfg`: a new state starts with nothing retained.
///
/// One model is driven to a committed frame with a theme, a font and windows. A second, new model must hold none of it: not the frame identity, not the theme, not the font, not the windows.
pub fn rust_keeps_pipes_across_manager_restart<M: FrameModel>() -> Result<(), String> {
    let name = "rust-keeps-pipes-across-manager-restart";
    let one = text_window(1, 1, StoreMode::Windowed, &["one", "two"]);
    let mut font_row = text_row(2, 0, "styled");
    font_row.spans = vec![minga_wire::generated::messages::Span {
        end_col: 6,
        font_id: 1,
        ..Default::default()
    }];
    font_row.content_hash = content_hash(&font_row);
    let mut styled = text_window(2, 2, StoreMode::Windowed, &[]);
    styled.rows = vec![font_row];

    let mut old = Script::<M>::new(name)?;
    old.applies(
        "the old connection's keyframe",
        &Frame::committed(
            5,
            40,
            0,
            vec![theme(1), register_font(1, "Mono"), full_window(&one)],
        ),
        theme_state(1),
        vec![Font {
            id: 1,
            name: b"Mono".to_vec(),
        }],
        vec![one.clone()],
    )?;

    let mut new = Script::<M>::new(name)?;
    // The old frame is not this state's base.
    new.rejects(
        "a delta on the old connection's frame",
        &Frame::committed(5, 41, 40, vec![append_row(&one, "three").0]),
        FrameRejectionReason::BaseSequenceMismatch,
    )?;
    // The old theme is not this state's theme, and the old font is not registered here.
    new.rejects(
        "a keyframe that leans on the old theme",
        &Frame::committed(5, 42, 0, vec![full_window(&one)]),
        FrameRejectionReason::MissingTheme,
    )?;
    new.rejects(
        "a keyframe that leans on the old font",
        &Frame::committed(5, 43, 0, vec![theme(2), full_window(&styled)]),
        FrameRejectionReason::MissingFontResource,
    )?;
    // Nothing is committed here, so a lower generation and a lower frame_seq than the old connection's are both new.
    new.applies(
        "a keyframe older than the old connection's frame",
        &Frame::committed(1, 3, 0, vec![theme(2)]),
        theme_state(2),
        Vec::new(),
        Vec::new(),
    )?;
    // The old window is not retained here.
    new.misses(
        "a delta for the old connection's window",
        &Frame::committed(1, 4, 3, vec![append_row(&one, "three").0]),
        1,
    )?;
    // And the old model is untouched by any of it.
    old.check_state("the new model's frames")
}

/// `3274-renderer-restart-reuses-generation.cfg`: a frame from an older generation is dropped with no status, a frame whose `frame_seq` is not greater than the committed one is rejected, and neither changes state.
pub fn bug_3274_renderer_restart_reuses_generation<M: FrameModel>() -> Result<(), String> {
    let mut script = Script::<M>::new("3274-renderer-restart-reuses-generation")?;
    let one = text_window(1, 1, StoreMode::Windowed, &["one"]);
    let other = text_window(1, 2, StoreMode::Windowed, &["other"]);
    script.applies(
        "the keyframe",
        &Frame::committed(2, 10, 0, vec![theme(1), full_window(&one)]),
        theme_state(1),
        Vec::new(),
        vec![one.clone()],
    )?;

    // An older generation gets no answer, however new its frame_seq and whatever else is wrong with it.
    let stale_keyframe = Frame::committed(1, 11, 0, vec![theme(2), full_window(&other)]);
    script.drops("a valid keyframe from an older generation", &stale_keyframe)?;
    script.drops(
        "a delta from an older generation",
        &Frame::committed(1, 12, 10, vec![append_row(&one, "two").0]),
    )?;
    script.drops(
        "a frame from an older generation with an old frame_seq",
        &Frame::committed(1, 4, 0, vec![theme(2)]),
    )?;
    script.drops(
        "a frame from an older generation that was cut short",
        &stale_keyframe.with_end(FrameEnd::Truncated),
    )?;
    script.drops(
        "a frame from an older generation with a failing command",
        &Frame::committed(0, 13, 0, vec![absent_window_command()]),
    )?;

    // In the committed generation, and in a newer one, a frame_seq that is not greater is rejected.
    let not_increasing = FrameRejectionReason::FrameSequenceNotIncreasing;
    script.rejects(
        "the committed frame sent again",
        &Frame::committed(2, 10, 0, vec![theme(1), full_window(&one)]),
        not_increasing,
    )?;
    script.rejects(
        "a keyframe with a lower frame_seq",
        &Frame::committed(2, 9, 0, vec![theme(2), full_window(&other)]),
        not_increasing,
    )?;
    script.rejects(
        "a delta with the committed frame_seq",
        &Frame::committed(2, 10, 10, vec![append_row(&one, "two").0]),
        not_increasing,
    )?;
    script.rejects(
        "a keyframe from a newer generation that reuses the committed frame_seq",
        &Frame::committed(3, 10, 0, vec![theme(2), full_window(&other)]),
        not_increasing,
    )?;
    script.rejects(
        "a keyframe from a newer generation with a lower frame_seq",
        &Frame::committed(3, 1, 0, vec![theme(2), full_window(&other)]),
        not_increasing,
    )?;

    // A new generation with a new frame_seq is the recovery, and it applies.
    script.applies(
        "a keyframe from a newer generation with a new frame_seq",
        &Frame::committed(3, 11, 0, vec![theme(2), full_window(&other)]),
        theme_state(2),
        Vec::new(),
        vec![other],
    )?;
    // Generation 2 is now the older one.
    script.drops(
        "a frame from the generation that was replaced",
        &Frame::committed(2, 12, 0, vec![theme(1), full_window(&one)]),
    )
}

/// `3278-delayed-request-cancels-newer-work.cfg`: every status carries the generation, the `frame_seq` and the last applied `frame_seq` of the frame it is about.
///
/// The BEAM matches a status to the request it made by these three numbers. A status that names another frame's numbers, or the wrong last applied frame, can cancel a newer request. Every frame here has numbers no other frame has, and the committed frame moves between them.
pub fn bug_3278_delayed_request_cancels_newer_work<M: FrameModel>() -> Result<(), String> {
    let mut script = Script::<M>::new("3278-delayed-request-cancels-newer-work")?;
    let one = text_window(1, 1, StoreMode::Windowed, &["one"]);

    // Before anything is committed, the last applied frame_seq is 0.
    script.rejects(
        "a delta before any keyframe",
        &Frame::committed(4, 21, 20, vec![append_row(&one, "two").0]),
        FrameRejectionReason::BaseSequenceMismatch,
    )?;
    script.applies(
        "the keyframe",
        &Frame::committed(4, 22, 0, vec![theme(1), full_window(&one)]),
        theme_state(1),
        Vec::new(),
        vec![one.clone()],
    )?;
    // A rejection and a reference miss name the committed frame, 22, as last applied.
    script.rejects(
        "a delta on a frame that was never applied",
        &Frame::committed(4, 24, 23, vec![append_row(&one, "two").0]),
        FrameRejectionReason::BaseSequenceMismatch,
    )?;
    script.misses(
        "a delta with a missing row",
        &Frame::committed(4, 25, 22, vec![missing_row_delta(&one)]),
        1,
    )?;
    // A rejected frame from a newer generation is answered in that generation, and the last applied frame is still 22.
    script.rejects(
        "a keyframe from a newer generation that fails",
        &Frame::committed(6, 30, 0, vec![theme(2), absent_window_command()]),
        FrameRejectionReason::MissingWindowReference,
    )?;
    // The committed frame moves, and the next statuses follow it.
    let (append, two_rows) = append_row(&one, "two");
    script.applies(
        "a delta that skips frame_seqs",
        &Frame::committed(4, 31, 22, vec![append]),
        theme_state(1),
        Vec::new(),
        vec![two_rows.clone()],
    )?;
    script.rejects(
        "a delta on the frame before the committed one",
        &Frame::committed(4, 32, 22, vec![append_row(&two_rows, "three").0]),
        FrameRejectionReason::BaseSequenceMismatch,
    )?;
    script.misses(
        "a delta for a window nobody holds",
        &Frame::committed(5, 33, 31, vec![absent_window_command()]),
        77,
    )?;
    script.applies(
        "a keyframe from a newer generation",
        &Frame::committed(7, 40, 0, vec![theme(3)]),
        theme_state(3),
        Vec::new(),
        Vec::new(),
    )?;
    script.rejects(
        "a frame that repeats the committed frame_seq",
        &Frame::committed(8, 40, 0, vec![theme(1)]),
        FrameRejectionReason::FrameSequenceNotIncreasing,
    )
}

/// `3886-keyframes-rejected-forever.cfg`: after a rejected delta, the recovery keyframe applies, and the next delta on it applies.
///
/// The bug was a frontend that, once it had rejected a delta, held on to something from it (a base, a generation, a window) and refused every frame after it.
pub fn bug_3886_keyframes_rejected_forever<M: FrameModel>() -> Result<(), String> {
    let mut script = Script::<M>::new("3886-keyframes-rejected-forever")?;
    let one = with_semantics(text_window(1, 1, StoreMode::Resident, &["one", "two"]));
    script.applies(
        "the keyframe",
        &Frame::committed(1, 1, 0, [vec![theme(1)], window_commands(&one)].concat()),
        theme_state(1),
        Vec::new(),
        vec![one.clone()],
    )?;

    // The delta that started it (the shape change of the configuration): window 1 turns into content with no resident semantics, which a delta cannot do to a window that holds semantics.
    let review = text_window(1, 2, StoreMode::Resident, &["a review"]);
    script.rejects(
        "a delta that switches the window's kind",
        &Frame::committed(1, 2, 1, vec![full_window(&review)]),
        FrameRejectionReason::InvalidRetainedRows,
    )?;
    // Rows that do not fit the retained store are refused the same way: an unwrapped resident store takes no wrap continuation.
    let mut continuation = text_row(1, 7, "wrapped");
    continuation.row_type = ROW_WRAP_CONTINUATION;
    continuation.source_lines = 0;
    script.rejects(
        "a delta with rows of another kind of store",
        &Frame::committed(
            1,
            2,
            1,
            vec![viewport_delta(
                Some(&viewport_delta_header(&one)),
                Some(&[
                    Entry::to(&one.rows[0]),
                    Entry::Full(continuation),
                    Entry::to(&one.rows[1]),
                ]),
                &sections_of(&one),
            )],
        ),
        FrameRejectionReason::InvalidRetainedRows,
    )?;

    script.rejects(
        "a delta on the wrong base",
        &Frame::committed(1, 3, 2, vec![append_row(&one, "three").0]),
        FrameRejectionReason::BaseSequenceMismatch,
    )?;
    // The BEAM kept sending deltas on the frame it believed applied.
    script.rejects(
        "the delta after the rejected one",
        &Frame::committed(1, 4, 3, vec![append_row(&one, "three").0]),
        FrameRejectionReason::BaseSequenceMismatch,
    )?;

    // The recovery keyframe: a new generation, base 0, everything in it. Window 1 is now content with no semantics, which is what the rejected delta tried to make it.
    let recovered = text_window(1, 2, StoreMode::Resident, &["one", "two", "three"]);
    script.applies(
        "the recovery keyframe",
        &Frame::committed(2, 5, 0, vec![theme(1), full_window(&recovered)]),
        theme_state(1),
        Vec::new(),
        vec![recovered.clone()],
    )?;
    let (append, four_rows) = append_row(&recovered, "four");
    script.applies(
        "the delta on the recovery keyframe",
        &Frame::committed(2, 6, 5, vec![append]),
        theme_state(1),
        Vec::new(),
        vec![four_rows.clone()],
    )?;

    // A delta that fails on content, a reference miss, and a keyframe that fails: recovery works after each, in the same generation too.
    script.misses(
        "a delta with a missing row",
        &Frame::committed(2, 7, 6, vec![missing_row_delta(&four_rows)]),
        1,
    )?;
    let mut stale_epoch = four_rows.clone();
    stale_epoch.content_epoch = 1;
    script.rejects(
        "a delta for the content epoch before the recovery",
        &Frame::committed(2, 8, 6, vec![append_row(&stale_epoch, "five").0]),
        FrameRejectionReason::WindowEpochMismatch,
    )?;
    script.rejects(
        "a keyframe that fails",
        &Frame::committed(3, 9, 0, vec![theme(1), absent_window_command()]),
        FrameRejectionReason::MissingWindowReference,
    )?;
    let again = text_window(1, 3, StoreMode::Windowed, &["again"]);
    script.applies(
        "a second recovery keyframe",
        &Frame::committed(3, 10, 0, vec![theme(1), full_window(&again)]),
        theme_state(1),
        Vec::new(),
        vec![again.clone()],
    )?;
    let (append, after) = append_row(&again, "and again");
    script.applies(
        "the delta on the second recovery keyframe",
        &Frame::committed(3, 11, 10, vec![append]),
        theme_state(1),
        Vec::new(),
        vec![after],
    )
}

/// Every bug test by the name of its configuration, for a caller that wants to run them all.
pub fn all<M: FrameModel>() -> Vec<(&'static str, Result<(), String>)> {
    vec![
        ("rust-ack-before-publish", rust_ack_before_publish::<M>()),
        (
            "rust-rejected-frame-publishes-part",
            rust_rejected_frame_publishes_part::<M>(),
        ),
        (
            "rust-keyframe-seeded-from-retained-state",
            rust_keyframe_seeded_from_retained_state::<M>(),
        ),
        (
            "rust-keeps-pipes-across-manager-restart",
            rust_keeps_pipes_across_manager_restart::<M>(),
        ),
        (
            "3274-renderer-restart-reuses-generation",
            bug_3274_renderer_restart_reuses_generation::<M>(),
        ),
        (
            "3278-delayed-request-cancels-newer-work",
            bug_3278_delayed_request_cancels_newer_work::<M>(),
        ),
        (
            "3886-keyframes-rejected-forever",
            bug_3886_keyframes_rejected_forever::<M>(),
        ),
    ]
}

/// Expands to the whole test suite for one model type: one `#[test]` per bug configuration, the generated comparison with the reference, and the corpus replay.
///
/// ```ignore
/// minga_reference::frame_model_tests!(minga_model::State);
/// ```
#[macro_export]
macro_rules! frame_model_tests {
    ($model:ty) => {
        fn passes(result: ::std::result::Result<(), ::std::string::String>) {
            if let Err(problem) = result {
                panic!("{problem}");
            }
        }

        #[test]
        fn rust_ack_before_publish() {
            passes($crate::bugs::rust_ack_before_publish::<$model>());
        }

        #[test]
        fn rust_rejected_frame_publishes_part() {
            passes($crate::bugs::rust_rejected_frame_publishes_part::<$model>());
        }

        #[test]
        fn rust_keyframe_seeded_from_retained_state() {
            passes($crate::bugs::rust_keyframe_seeded_from_retained_state::<
                $model,
            >());
        }

        #[test]
        fn rust_keeps_pipes_across_manager_restart() {
            passes($crate::bugs::rust_keeps_pipes_across_manager_restart::<
                $model,
            >());
        }

        #[test]
        fn bug_3274_renderer_restart_reuses_generation() {
            passes($crate::bugs::bug_3274_renderer_restart_reuses_generation::<
                $model,
            >());
        }

        #[test]
        fn bug_3278_delayed_request_cancels_newer_work() {
            passes($crate::bugs::bug_3278_delayed_request_cancels_newer_work::<
                $model,
            >());
        }

        #[test]
        fn bug_3886_keyframes_rejected_forever() {
            passes($crate::bugs::bug_3886_keyframes_rejected_forever::<$model>());
        }

        #[test]
        fn matches_the_reference_on_generated_frames() {
            $crate::harness::assert_matches_reference::<$model>();
        }

        #[test]
        fn replays_the_conformance_corpus() {
            $crate::corpus::assert_replays::<$model>();
        }
    };
}
