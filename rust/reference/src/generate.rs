//! Generates sequences of frames, valid and invalid, from a seed.
//!
//! The generator plays the BEAM. Before each frame it is shown the state a correct frontend holds, and it builds either a frame that state accepts or one with a fault in it: a stale generation, a repeated, lower or skipped `frame_seq`, a delta on the wrong base, a delta before any keyframe, a keyframe after a rejected delta, windows that switch store mode, a missing retained window or row, a missing or incomplete theme, a missing font, malformed rows and splices, and a transaction that was cut short. After a frame fails it usually recovers the way the BEAM does, with a keyframe in a new generation.
//!
//! It has its own small random number generator, so a seed is all a failure needs to be replayed, on any machine and any toolchain.

use minga_wire::Command;
use minga_wire::generated::messages::{
    Annotation, DiagnosticRange, DocumentHighlight, GuiWindowContentGeometry,
    GuiWindowContentHeader, GuiWindowContentScrollPresentation, GuiWindowContentSelection,
    GuiWindowRowsDeltaHeader, GuiWindowViewportDeltaHeader, HitRegion, Rect, SearchMatch, Span,
};
use minga_wire::hand::begin_frame::BeginFrame;
use minga_wire::hand::commit_frame::CommitFrame;
use minga_wire::hand::gui_theme::GuiTheme;

use minga_wire::hand::gui_resident_semantics::{
    ResidentCursorline, ResidentMode, ResidentSelection, SelectionType,
};

use crate::build::{
    Entry, Sections, Splice, SpliceList, guide_replacement, hydration, indent_guides,
    overlay_delta, register_font, resident_semantics, rows_delta, theme, theme_slots,
    viewport_delta, window_content,
};
use crate::frame::{Frame, FrameEnd};
use crate::reference::{Decision, decide};
use crate::rows::{
    ROW_BLOCK_DECORATION, ROW_FOLD_START, ROW_NORMAL, ROW_VIRTUAL_LINE, ROW_WRAP_CONTINUATION,
    SCROLL_WRAPPED, anchor_index, is_hidden, source_lines,
};
use crate::state::{
    Committed, Conversation, Cursor, Cursorline, HiddenRange, Identity, InlineObject, Row,
    Semantics, StoreMode, Window,
};
use crate::window::{
    DELTA_FLAG_CURSOR_VISIBLE, FLAG_CURSOR_VISIBLE, FLAG_RESIDENT, FLAG_RESIDENT_WRAPPED,
};

/// SplitMix64: small, fast, and the same on every platform.
#[derive(Clone, Debug)]
pub struct Rng(u64);

impl Rng {
    pub fn new(seed: u64) -> Rng {
        Rng(seed)
    }

    pub fn next_u64(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }

    /// A number below `bound`, which must not be 0.
    pub fn below(&mut self, bound: u64) -> u64 {
        self.next_u64() % bound
    }

    /// True `percent` times in a hundred.
    pub fn chance(&mut self, percent: u64) -> bool {
        self.below(100) < percent
    }
}

/// The window ids the generator uses. There are few, so the same id comes back with another store mode and another epoch.
const WINDOW_IDS: [u16; 4] = [1, 2, 3, 4];
/// A window id no generated window ever has.
const ABSENT_WINDOW: u16 = 9;
/// A font id no generated frame ever registers.
const ABSENT_FONT: u8 = 200;
/// A row id no generated row ever has.
const ABSENT_ROW: u64 = u64::MAX;
/// A row type the protocol does not define.
const UNKNOWN_ROW_TYPE: u8 = 7;

const TEXTS: [&str; 8] = [
    "",
    "fn main() {",
    "    let total = rows.len();",
    "}",
    "héllo wörld",
    "日本語のテキスト",
    "\tdefmodule Minga do",
    "🙂 emoji and ✓ marks",
];

/// One generated frame before it is assembled.
struct Plan {
    generation: u32,
    frame_seq: u32,
    base_frame_seq: u32,
    commands: Vec<Command>,
    end: Option<FrameEnd>,
}

/// A generator of frame sequences.
pub struct Generator {
    rng: Rng,
    /// The BEAM's frame counter: the last `frame_seq` it used.
    frame_seq: u32,
    /// The BEAM's recovery generation.
    generation: u32,
    next_row_id: u64,
    next_epoch: u32,
    /// The identity of the frame sent last, to tell whether it was applied.
    last_sent: Option<Identity>,
    /// A `frame_seq` that was sent and not applied, for deltas built on a frame the frontend never committed.
    unapplied_seq: Option<u32>,
}

impl Generator {
    pub fn new(seed: u64) -> Generator {
        let mut rng = Rng::new(seed);
        // Some sequences start where a real session does, and some start high, as a frontend attached to a running BEAM sees.
        let frame_seq = if rng.chance(70) {
            0
        } else {
            rng.below(1000) as u32
        };
        Generator {
            rng,
            frame_seq,
            generation: 1,
            next_row_id: 1,
            next_epoch: 1,
            last_sent: None,
            unapplied_seq: None,
        }
    }

    /// The next frame, given the state a correct frontend holds now.
    pub fn next_frame(&mut self, held: &Committed) -> Frame {
        let recovering = self.last_sent.is_some() && held.identity != self.last_sent;
        if recovering && let Some(sent) = self.last_sent {
            self.unapplied_seq = Some(sent.frame_seq);
        }
        if let Some(identity) = &held.identity {
            self.generation = self.generation.max(identity.generation);
            self.frame_seq = self.frame_seq.max(identity.frame_seq);
        }
        self.frame_seq += if self.rng.chance(10) {
            2 + self.rng.below(4) as u32
        } else {
            1
        };

        let keyframe = match (&held.identity, recovering) {
            (None, _) => self.rng.chance(85),
            (Some(_), true) => self.rng.chance(60),
            (Some(_), false) => self.rng.chance(12),
        };
        let mut plan = if keyframe {
            if recovering || self.rng.chance(20) {
                self.generation += 1;
            }
            self.valid_keyframe(held)
        } else {
            self.valid_delta(held)
        };

        let fault = self.rng.below(100);
        if (62..82).contains(&fault) || fault >= 96 {
            self.add_content_fault(&mut plan, held);
        }
        if fault >= 82 {
            self.add_envelope_fault(&mut plan, held);
        }

        let input_seq = self.rng.below(50) as u32;
        let end = plan.end.unwrap_or(FrameEnd::Commit(CommitFrame {
            frame_seq: plan.frame_seq,
            input_seq,
        }));
        self.last_sent = Some(Identity {
            generation: plan.generation,
            frame_seq: plan.frame_seq,
        });
        let begin = BeginFrame {
            frame_seq: plan.frame_seq,
            base_frame_seq: plan.base_frame_seq,
            generation: plan.generation,
        };
        Frame::new(begin, plan.commands, end).expect("the generator builds no frame markers")
    }

    fn pick<T: Copy>(&mut self, items: &[T]) -> T {
        items[self.rng.below(items.len() as u64) as usize]
    }

    fn pick_mode(&mut self) -> StoreMode {
        self.pick(&[
            StoreMode::Windowed,
            StoreMode::Windowed,
            StoreMode::Resident,
            StoreMode::Resident,
            StoreMode::ResidentWrapped,
        ])
    }

    /// The state a frame leaves, when the reference accepts it.
    fn published(held: &Committed, plan: &Plan) -> Option<Committed> {
        let frame = Frame::committed(
            plan.generation,
            plan.frame_seq,
            plan.base_frame_seq,
            plan.commands.clone(),
        );
        // These frames carry no agent conversation command, so the conversation they are judged against does not matter.
        match decide(held, &Conversation::default(), &frame) {
            Decision::Publish(state, _) => Some(state),
            _ => None,
        }
    }

    /// A keyframe a correct frontend accepts: a complete theme, maybe fonts, and one to three windows of any store mode.
    fn valid_keyframe(&mut self, held: &Committed) -> Plan {
        // Content the reference refuses is a mistake in this generator, not a fault worth sending, so it is built again.
        for _ in 0..8 {
            let plan = Plan {
                generation: self.generation,
                frame_seq: self.frame_seq,
                base_frame_seq: 0,
                commands: self.keyframe_commands(held),
                end: None,
            };
            if Generator::published(held, &plan).is_some() {
                return plan;
            }
        }
        Plan {
            generation: self.generation,
            frame_seq: self.frame_seq,
            base_frame_seq: 0,
            commands: vec![theme(1)],
            end: None,
        }
    }

    fn keyframe_commands(&mut self, held: &Committed) -> Vec<Command> {
        let mut commands = vec![theme(self.rng.below(1 << 24) as u32)];
        let mut fonts: Vec<u8> = held.fonts.iter().map(|font| font.id).collect();
        if self.rng.chance(30) {
            let id = 1 + self.rng.below(5) as u8;
            commands.push(register_font(id, "Generated Font"));
            fonts.push(id);
        }
        let count = 1 + self.rng.below(3);
        let mut used: Vec<u16> = Vec::new();
        for _ in 0..count {
            let id = self.pick(&WINDOW_IDS);
            if used.contains(&id) {
                continue;
            }
            used.push(id);
            let mode = self.pick_mode();
            let window = self.new_window(id, mode, &fonts);
            commands.extend(window_commands(&window));
            if self.rng.chance(20) {
                commands.push(self.cursor_move(&window));
            }
            if self.rng.chance(20) {
                commands.push(indent_guides(id));
            }
        }
        commands
    }

    /// A delta on the committed frame that a correct frontend accepts, or one on a made-up base when nothing is committed, which no frontend accepts.
    fn valid_delta(&mut self, held: &Committed) -> Plan {
        let (generation, base_frame_seq) = match &held.identity {
            Some(identity) => (identity.generation, identity.frame_seq),
            None => (self.generation, 1 + self.rng.below(3) as u32),
        };
        for _ in 0..8 {
            let plan = Plan {
                generation,
                frame_seq: self.frame_seq,
                base_frame_seq,
                commands: self.delta_commands(held),
                end: None,
            };
            if held.identity.is_none() || Generator::published(held, &plan).is_some() {
                return plan;
            }
        }
        Plan {
            generation,
            frame_seq: self.frame_seq,
            base_frame_seq,
            commands: Vec::new(),
            end: None,
        }
    }

    /// One to three changes, each to a different window.
    fn delta_commands(&mut self, held: &Committed) -> Vec<Command> {
        let mut commands = Vec::new();
        let mut fonts: Vec<u8> = held.fonts.iter().map(|font| font.id).collect();
        let mut touched: Vec<u16> = Vec::new();
        let count = 1 + self.rng.below(3);
        for _ in 0..count {
            match self.rng.below(100) {
                0..=4 => commands.push(theme(self.rng.below(1 << 24) as u32)),
                5..=11 => {
                    let id = 1 + self.rng.below(5) as u8;
                    commands.push(register_font(id, "Delta Font"));
                    fonts.push(id);
                }
                12..=24 => {
                    // A full window: a new one, or one that replaces a retained window, often with another store mode.
                    let id = self.pick(&WINDOW_IDS);
                    if touched.contains(&id) {
                        continue;
                    }
                    touched.push(id);
                    let mode = self.pick_mode();
                    let mut window = self.new_window(id, mode, &fonts);
                    if let Some(retained) = held.window(id)
                        && self.rng.chance(50)
                    {
                        window.content_epoch = retained.content_epoch;
                        if let Some(scroll) = &mut window.scroll_presentation {
                            scroll.content_epoch = retained.content_epoch;
                        }
                        if let Some(semantics) = &mut window.semantics {
                            semantics.content_epoch = retained.content_epoch;
                        }
                    }
                    commands.extend(window_commands(&window));
                }
                _ => {
                    if held.windows.is_empty() {
                        continue;
                    }
                    let index = self.rng.below(held.windows.len() as u64) as usize;
                    let window = &held.windows[index];
                    if touched.contains(&window.window_id) {
                        continue;
                    }
                    touched.push(window.window_id);
                    let roll = self.rng.below(100);
                    if let Some(semantics) = &window.semantics
                        && roll < 12
                    {
                        // Semantics alone: the rows stay, so the update has no splices.
                        let (mut after, _) = spliced_semantics(semantics, window, &[], 0);
                        self.decorate(&mut after);
                        commands.push(semantics_delta(
                            window.window_id,
                            semantics.revision,
                            &after,
                            &[],
                            &[],
                        ));
                    } else if roll < 35 {
                        commands.push(self.cursor_move(window));
                    } else {
                        commands.extend(self.row_change(window, &fonts));
                    }
                    if self.rng.chance(15) {
                        commands.push(indent_guides(window.window_id));
                    }
                }
            }
        }
        commands
    }

    /// A `gui_window_overlay_delta` for `window`.
    fn cursor_move(&mut self, window: &Window) -> Command {
        let cursor = self.cursor();
        let cursorline = if self.rng.chance(50) {
            Some(Cursorline {
                row: self.rng.below(20) as u16,
                bg: self.rng.below(1 << 24) as u32,
            })
        } else {
            None
        };
        let hover = if self.rng.chance(40) {
            Some(self.highlights())
        } else {
            None
        };
        overlay_delta(
            window.window_id,
            window.content_epoch,
            cursor,
            cursorline,
            hover,
        )
    }

    fn cursor(&mut self) -> Cursor {
        Cursor {
            visible: self.rng.chance(70),
            row: self.rng.below(30) as u16,
            col: self.rng.below(80) as u16,
            shape: self.rng.below(3) as u8,
        }
    }

    fn highlights(&mut self) -> Vec<DocumentHighlight> {
        let count = self.rng.below(3);
        let mut highlights = Vec::new();
        for index in 0..count {
            highlights.push(DocumentHighlight {
                start_row: index as u16,
                start_col: self.rng.below(10) as u16,
                end_row: index as u16,
                end_col: 10 + self.rng.below(10) as u16,
                kind: 1 + self.rng.below(4) as u8,
            });
        }
        highlights
    }

    fn text(&mut self) -> Vec<u8> {
        self.pick(&TEXTS).as_bytes().to_vec()
    }

    /// A new row of `row_type`, with a row id no other row has. `fonts` are the fonts its spans may name besides font 0.
    fn row(&mut self, row_type: u8, source_lines: u32, buf_line: u32, fonts: &[u8]) -> Row {
        let row_id = self.next_row_id;
        self.next_row_id += 1;
        let mut spans = Vec::new();
        let span_count = self.rng.below(3);
        for index in 0..span_count {
            let font_id = if !fonts.is_empty() && self.rng.chance(30) {
                self.pick(fonts)
            } else {
                0
            };
            spans.push(Span {
                start_col: (index * 4) as u16,
                end_col: (index * 4 + 3) as u16,
                fg: self.rng.below(1 << 24) as u32,
                bg: if self.rng.chance(30) {
                    self.rng.below(1 << 24) as u32
                } else {
                    0
                },
                attrs: self.rng.below(32) as u8,
                font_weight: self.rng.below(8) as u8,
                font_id,
            });
        }
        let mut inline_objects = Vec::new();
        if self.rng.chance(8) {
            inline_objects.push(InlineObject {
                start_col: 0,
                end_col: 9,
                kind: 1,
                object_id: self.rng.below(100) as u32,
                label: "[Image 1]".as_bytes().to_vec(),
                accessibility_label: "Image 1, shot.png".as_bytes().to_vec(),
            });
        }
        let mut row = Row {
            row_type,
            row_id,
            buf_line,
            content_hash: 0,
            source_lines,
            text: self.text(),
            spans,
            inline_objects,
        };
        row.content_hash = content_hash(&row);
        row
    }

    /// Rows that are valid for `mode`. A resident store that has rows has a row that counts a line, so its anchor can name one.
    fn rows(&mut self, mode: StoreMode, fonts: &[u8]) -> Vec<Row> {
        let count = self.rng.below(8);
        let mut rows: Vec<Row> = Vec::new();
        let mut line: u32 = self.rng.below(4) as u32;
        for index in 0..count {
            let roll = self.rng.below(100);
            let row = match mode {
                StoreMode::Windowed => match roll {
                    0..=59 => {
                        line += 1;
                        self.row(ROW_NORMAL, 1, line, fonts)
                    }
                    60..=69 => {
                        line += 1;
                        let hidden = 1 + self.rng.below(5) as u32;
                        let row = self.row(ROW_FOLD_START, hidden, line, fonts);
                        line += hidden - 1;
                        row
                    }
                    70..=84 => self.row(ROW_VIRTUAL_LINE, 0, line, fonts),
                    _ => self.row(ROW_WRAP_CONTINUATION, 0, line, fonts),
                },
                StoreMode::Resident => match roll {
                    0..=64 => self.row(ROW_NORMAL, 1, 0, fonts),
                    65..=74 => self.row(ROW_FOLD_START, 1, 0, fonts),
                    75..=89 => self.row(ROW_VIRTUAL_LINE, 0, 0, fonts),
                    _ => self.row(ROW_BLOCK_DECORATION, 0, 0, fonts),
                },
                StoreMode::ResidentWrapped => {
                    let can_continue = matches!(
                        rows.last().map(|row| row.row_type),
                        Some(ROW_NORMAL) | Some(ROW_FOLD_START) | Some(ROW_WRAP_CONTINUATION)
                    );
                    match roll {
                        0..=29 if can_continue => self.row(ROW_WRAP_CONTINUATION, 0, 0, fonts),
                        30..=39 if index > 0 => {
                            let hidden = 1 + self.rng.below(4) as u32;
                            self.row(ROW_FOLD_START, hidden, 0, fonts)
                        }
                        40..=47 if index > 0 => self.row(ROW_VIRTUAL_LINE, 0, 0, fonts),
                        _ => self.row(ROW_NORMAL, 1, 0, fonts),
                    }
                }
            };
            rows.push(row);
        }
        if mode != StoreMode::Windowed
            && !rows.is_empty()
            && rows.iter().all(|row| row.source_lines == 0)
        {
            rows.push(self.row(ROW_NORMAL, 1, 0, fonts));
        }
        if mode != StoreMode::Windowed {
            let lines = source_lines(&rows);
            for (row, line) in rows.iter_mut().zip(lines) {
                row.buf_line = line;
            }
        }
        rows
    }

    /// A whole new window, valid for `mode`, with a new content epoch.
    fn new_window(&mut self, window_id: u16, mode: StoreMode, fonts: &[u8]) -> Window {
        let content_epoch = self.next_epoch;
        self.next_epoch += 1;
        let rows = self.rows(mode, fonts);
        let mut window = Window {
            window_id,
            content_epoch,
            mode,
            cursor: self.cursor(),
            scroll_left: self.rng.below(5) as u16,
            rows,
            ..Window::default()
        };
        self.dress(&mut window);
        // A wrapped resident window is never without its semantics. An unwrapped one has them once the BEAM has sent some, and from then on every change to its rows brings them again.
        if mode == StoreMode::ResidentWrapped
            || (mode == StoreMode::Resident && self.rng.chance(50))
        {
            window.semantics = Some(self.semantics(&window));
        }
        window
    }

    /// New semantics for the rows `window` holds, as a keyframe 0xA9 would leave them.
    fn semantics(&mut self, window: &Window) -> Semantics {
        let revision = 1 + self.rng.below(4) as u32;
        let row_revision = 1 + self.rng.below(4) as u32;
        let mut semantics = plain_semantics(window, revision, row_revision);
        for level in &mut semantics.guide_levels {
            *level = self.rng.below(3) as u16;
        }
        self.decorate(&mut semantics);
        semantics
    }

    /// Gives semantics a random cursor, cursorline, selection and guide configuration that are valid for their row count. The header and the guide levels are left alone.
    fn decorate(&mut self, semantics: &mut Semantics) {
        semantics.tab_width = 1 + self.rng.below(8) as u8;
        semantics.active_guide_col = if self.rng.chance(50) { 0xFFFF } else { 4 };
        semantics.guide_cols = if self.rng.chance(50) {
            vec![2, 4, 8]
        } else {
            Vec::new()
        };
        semantics.cursor_eligible = false;
        semantics.cursor_row = 0;
        semantics.cursor_col = self.rng.below(80) as u16;
        semantics.cursorline = None;
        semantics.selection = None;
        let rows = u64::from(semantics.row_count);
        if rows == 0 {
            return;
        }
        semantics.cursor_eligible = self.rng.chance(70);
        semantics.cursor_row = self.rng.below(rows) as u32;
        if self.rng.chance(40) {
            semantics.cursorline = Some(ResidentCursorline {
                row: semantics.cursor_row,
                bg: self.rng.below(1 << 24) as u32,
            });
        }
        if self.rng.chance(25) {
            let start_row = self.rng.below(rows) as u32;
            let end_row = start_row + self.rng.below(rows - u64::from(start_row)) as u32;
            semantics.selection = Some(ResidentSelection {
                selection_type: if self.rng.chance(50) {
                    SelectionType::Character
                } else {
                    SelectionType::Line
                },
                start_row,
                start_col: self.rng.below(8) as u16,
                end_row,
                end_col: self.rng.below(8) as u16,
            });
        }
    }

    /// Gives a window whose rows are final the sections a valid store of its mode needs, and a random choice of the others.
    fn dress(&mut self, window: &mut Window) {
        let row_count = window.rows.len() as u32;
        let line_count: u32 = window.rows.iter().map(|row| row.source_lines).sum();

        window.hidden_rows = Vec::new();
        if window.mode == StoreMode::Resident && row_count > 2 && self.rng.chance(40) {
            let mut start = 1 + self.rng.below(2) as u32;
            while start < row_count && window.hidden_rows.len() < 2 {
                let count = 1 + self.rng.below(2) as u32;
                if start + count > row_count {
                    break;
                }
                window.hidden_rows.push(HiddenRange {
                    start_row: start,
                    row_count: count,
                });
                start += count + 1 + self.rng.below(2) as u32;
            }
        }

        // The anchor: a random line whose first row exists and shows, or line 0, whose row is the first row and is never hidden.
        let mut anchor_line = 0;
        if window.mode != StoreMode::Windowed && line_count > 0 {
            let line = self.rng.below(u64::from(line_count)) as u32;
            if let Some(index) = anchor_index(&window.rows, line, 0)
                && !is_hidden(&window.hidden_rows, index)
            {
                anchor_line = line;
            }
        }

        let needs_geometry = window.mode != StoreMode::Windowed;
        window.geometry = if needs_geometry || self.rng.chance(50) {
            let rect = Rect {
                row: 1,
                col: 0,
                width: 80,
                height: 24,
            };
            Some(GuiWindowContentGeometry {
                window_id: window.window_id,
                total_rect: rect.clone(),
                content_rect: rect.clone(),
                text_rect: rect.clone(),
                gutter_rect: rect.clone(),
                clip_rect: rect.clone(),
                viewport_top: anchor_line,
                viewport_left: 0,
                viewport_rows: 24,
                viewport_cols: 80,
                viewport_total_lines: line_count,
                viewport_visual_row_offset: 0,
                viewport_total_visual_rows: row_count,
                line_number_width: 4,
                sign_col_width: 2,
                hit_regions: vec![HitRegion {
                    kind: 1,
                    rect,
                    id: window.window_id,
                }],
            })
        } else {
            None
        };

        let needs_scroll = window.mode == StoreMode::ResidentWrapped;
        window.scroll_presentation = if needs_scroll || self.rng.chance(50) {
            let mut flags = self.rng.below(2) as u8;
            if window.mode == StoreMode::ResidentWrapped
                || (window.mode == StoreMode::Windowed && self.rng.chance(30))
            {
                flags |= SCROLL_WRAPPED;
            }
            Some(GuiWindowContentScrollPresentation {
                window_id: window.window_id,
                flags,
                anchor_top: anchor_line,
                anchor_left: 0,
                anchor_visual_row_offset: 0,
                visible_start_line: anchor_line,
                visible_end_line: anchor_line + 24,
                overscan_start_line: 0,
                overscan_end_line: line_count,
                content_epoch: window.content_epoch,
                layout_generation: self.rng.below(9) as u32,
                scroll_seq: self.rng.below(9) as u32,
                horizontal_pan_ack: 0,
                horizontal_pan_limit: 40,
                scroll_ack: 0,
                authoritative_scroll_seq: 0,
                fold_generation: 0,
                buffer_sequence: 0,
            })
        } else {
            None
        };

        window.selection = if self.rng.chance(30) {
            Some(GuiWindowContentSelection {
                type_: 1 + self.rng.below(3) as u8,
                start_row: 0,
                start_col: self.rng.below(8) as u16,
                end_row: 1,
                end_col: self.rng.below(8) as u16,
            })
        } else {
            None
        };
        window.search_matches = if self.rng.chance(25) {
            vec![SearchMatch {
                row: self.rng.below(5) as u16,
                start_col: 1,
                end_col: 4,
                is_current: self.rng.below(2) as u8,
            }]
        } else {
            Vec::new()
        };
        window.diagnostic_ranges = if self.rng.chance(25) {
            vec![DiagnosticRange {
                start_row: 0,
                start_col: 0,
                end_row: 0,
                end_col: 5,
                severity: self.rng.below(4) as u8,
            }]
        } else {
            Vec::new()
        };
        window.document_highlights = if self.rng.chance(25) {
            self.highlights()
        } else {
            Vec::new()
        };
        window.annotations = if self.rng.chance(25) {
            vec![Annotation {
                row: self.rng.below(5) as u16,
                kind: self.rng.below(3) as u8,
                fg: 0x00FF_FFFF,
                bg: 0x0010_2030,
                text: "blame · 3 days ago".as_bytes().to_vec(),
            }]
        } else {
            Vec::new()
        };
        window.cursorline = if self.rng.chance(40) {
            Some(Cursorline {
                row: self.rng.below(10) as u16,
                bg: self.rng.below(1 << 24) as u32,
            })
        } else {
            None
        };
    }

    /// A row delta for `window`: some rows deleted, some new rows put in, some rows replaced under the same row id, as a viewport delta, as splices or as the legacy snapshot.
    fn row_change(&mut self, window: &Window, fonts: &[u8]) -> Vec<Command> {
        let (rows, semantics, _) = self.row_change_parts(window, fonts);
        let mut commands = vec![rows];
        commands.extend(semantics);
        commands
    }

    /// The parts of `row_change`: the row command, the `gui_resident_semantics` that must follow it when the window has semantics, and the window the two leave.
    fn row_change_parts(
        &mut self,
        window: &Window,
        fonts: &[u8],
    ) -> (Command, Option<Command>, Window) {
        let base = &window.rows;
        let mut splices: Vec<Splice> = Vec::new();
        let mut result: Vec<Row> = Vec::new();
        let mut retained: Vec<bool> = Vec::new();
        let mut next = 0;
        let splice_count = self.rng.below(3);
        for _ in 0..splice_count {
            if next > base.len() {
                break;
            }
            let start = next + self.rng.below((base.len() - next) as u64 + 1) as usize;
            let delete = (self.rng.below(3) as usize).min(base.len() - start);
            for row in &base[next..start] {
                result.push(row.clone());
                retained.push(true);
            }
            let line = if start > 0 {
                base[start - 1].buf_line
            } else {
                0
            };
            let mut insert = Vec::new();
            if delete == 1 && self.rng.chance(15) {
                // Kept by ref: the row is deleted and put back as it is.
                insert.push(Entry::to(&base[start]));
                result.push(base[start].clone());
                retained.push(true);
            } else if delete == 1 && self.rng.chance(30) {
                // The same row with new content: the row id stays and the content hash changes.
                let mut row = base[start].clone();
                row.text = self.text();
                row.text.extend_from_slice(b" (edited)");
                row.content_hash = content_hash(&row);
                insert.push(Entry::Full(row.clone()));
                result.push(row);
                retained.push(false);
            } else {
                let insert_count = self.rng.below(3);
                for _ in 0..insert_count {
                    let after_text_row = matches!(
                        result.last().map(|row| row.row_type),
                        Some(ROW_NORMAL) | Some(ROW_FOLD_START) | Some(ROW_WRAP_CONTINUATION)
                    );
                    let row_type = match window.mode {
                        StoreMode::Windowed => {
                            self.pick(&[ROW_NORMAL, ROW_NORMAL, ROW_VIRTUAL_LINE])
                        }
                        StoreMode::Resident => self.pick(&[
                            ROW_NORMAL,
                            ROW_NORMAL,
                            ROW_VIRTUAL_LINE,
                            ROW_BLOCK_DECORATION,
                        ]),
                        StoreMode::ResidentWrapped if after_text_row => {
                            self.pick(&[ROW_NORMAL, ROW_WRAP_CONTINUATION])
                        }
                        StoreMode::ResidentWrapped => ROW_NORMAL,
                    };
                    let counts = u32::from(row_type == ROW_NORMAL);
                    let row = self.row(row_type, counts, line, fonts);
                    insert.push(Entry::Full(row.clone()));
                    result.push(row);
                    retained.push(false);
                }
            }
            if delete > 0 || !insert.is_empty() {
                splices.push(Splice {
                    start_index: start as u32,
                    delete_count: delete as u32,
                    insert,
                });
            }
            next = start + delete + 1;
            if start + delete < base.len() {
                result.push(base[start + delete].clone());
                retained.push(true);
            }
        }
        if next < base.len() {
            for row in &base[next..] {
                result.push(row.clone());
                retained.push(true);
            }
        }

        let mut after = window.clone();
        after.rows = result;
        if after.mode != StoreMode::Windowed {
            let lines = source_lines(&after.rows);
            for (row, line) in after.rows.iter_mut().zip(lines) {
                row.buf_line = line;
            }
        }
        after.cursor = self.cursor();
        after.scroll_left = self.rng.below(5) as u16;
        self.dress(&mut after);
        let sections = sections_of(&after);

        let mut snapshot: Vec<Entry> = Vec::new();
        for (row, retained) in after.rows.iter().zip(&retained) {
            if *retained && self.rng.chance(85) {
                snapshot.push(Entry::to(row));
            } else {
                snapshot.push(Entry::Full(row.clone()));
            }
        }
        let form = if window.mode == StoreMode::ResidentWrapped {
            0
        } else {
            self.rng.below(3)
        };

        let shape: Vec<(u32, u32, u32)> = splices
            .iter()
            .map(|splice| {
                (
                    splice.start_index,
                    splice.delete_count,
                    splice.insert.len() as u32,
                )
            })
            .collect();
        let mut semantic_command = None;
        match &window.semantics {
            // A wrapped store whose rows did not change owes no semantics, so sometimes none are sent.
            Some(_)
                if form == 0
                    && shape.is_empty()
                    && window.mode == StoreMode::ResidentWrapped
                    && self.rng.chance(50) => {}
            // Splices are followed by a delta with the same splices.
            Some(held) if form == 0 => {
                let level = self.rng.below(3) as u16;
                let (mut semantics, inserted) = spliced_semantics(held, &after, &shape, level);
                self.decorate(&mut semantics);
                semantic_command = Some(semantics_delta(
                    window.window_id,
                    held.revision,
                    &semantics,
                    &shape,
                    &inserted,
                ));
                after.semantics = Some(semantics);
            }
            // A snapshot is followed by a keyframe.
            Some(_) => {
                let semantics = self.semantics(&after);
                semantic_command = Some(hydration(window.window_id, &semantics));
                after.semantics = Some(semantics);
            }
            // The first semantics of an unwrapped resident window may arrive with any row change.
            None if window.mode == StoreMode::Resident && self.rng.chance(15) => {
                let semantics = self.semantics(&after);
                semantic_command = Some(hydration(window.window_id, &semantics));
                after.semantics = Some(semantics);
            }
            None => {}
        }

        let row_command = match form {
            0 => rows_delta(
                Some(&rows_delta_header(&after)),
                None,
                Some(&SpliceList {
                    base_row_count: base.len() as u32,
                    result_row_count: after.rows.len() as u32,
                    splices,
                }),
                &sections,
            ),
            1 => viewport_delta(
                Some(&viewport_delta_header(&after)),
                Some(&snapshot),
                &sections,
            ),
            _ => rows_delta(
                Some(&rows_delta_header(&after)),
                Some(&snapshot),
                None,
                &sections,
            ),
        };
        (row_command, semantic_command, after)
    }

    /// Adds one command that a correct frontend refuses, built against the windows the frame holds so far.
    fn add_content_fault(&mut self, plan: &mut Plan, held: &Committed) {
        let is_keyframe = plan.base_frame_seq == 0;
        let after = Generator::published(held, plan);
        let windows: Vec<Window> = match &after {
            Some(state) => state.windows.clone(),
            None if is_keyframe => Vec::new(),
            None => held.windows.clone(),
        };
        let fonts: Vec<u8> = held.fonts.iter().map(|font| font.id).collect();
        let target = if windows.is_empty() {
            None
        } else {
            Some(windows[self.rng.below(windows.len() as u64) as usize].clone())
        };
        let id = self.pick(&WINDOW_IDS);
        let any_mode = self.pick_mode();
        let coin = self.rng.chance(50);

        let command = match (self.rng.below(31), &target) {
            // A window the frame does not hold.
            (0, _) => overlay_delta(ABSENT_WINDOW, 1, self.cursor(), None, None),
            (1, _) => indent_guides(ABSENT_WINDOW),
            (2, _) => {
                let mut absent = self.new_window(ABSENT_WINDOW, StoreMode::Windowed, &fonts);
                absent.rows = Vec::new();
                viewport_delta(
                    Some(&viewport_delta_header(&absent)),
                    Some(&[]),
                    &Sections::default(),
                )
            }
            // A window the frontend retains but a keyframe did not send again.
            (3, _) if is_keyframe => {
                let retained = held.windows.iter().find(|window| {
                    !windows
                        .iter()
                        .any(|sent| sent.window_id == window.window_id)
                });
                match retained {
                    Some(window) if coin => self.cursor_move(window),
                    Some(window) => self.keep_rows(window, false),
                    None => overlay_delta(ABSENT_WINDOW, 1, self.cursor(), None, None),
                }
            }
            // A theme with a slot missing.
            (4, _) => {
                let mut slots = theme_slots(7);
                slots.remove(self.rng.below(slots.len() as u64) as usize);
                Command::GuiTheme(GuiTheme { slots })
            }
            // A font no frame registered.
            (5, _) => {
                let mut window = self.new_window(id, StoreMode::Windowed, &[]);
                let mut row = self.row(ROW_NORMAL, 1, u32::MAX, &[]);
                row.spans = vec![Span {
                    start_col: 0,
                    end_col: 2,
                    fg: 1,
                    bg: 0,
                    attrs: 0,
                    font_weight: 2,
                    font_id: ABSENT_FONT,
                }];
                window.rows.push(row);
                full_window(&window)
            }
            // Full windows that are not valid stores.
            (6, _) => {
                let mut window = self.new_window(id, StoreMode::Windowed, &fonts);
                let row = self.row(ROW_NORMAL, 1, u32::MAX, &fonts);
                let mut twin = self.row(ROW_VIRTUAL_LINE, 0, u32::MAX, &fonts);
                twin.row_id = row.row_id;
                window.rows.push(row);
                window.rows.push(twin);
                full_window(&window)
            }
            (7, _) => {
                let mut window = self.new_window(id, any_mode, &fonts);
                let mut row = self.row(ROW_NORMAL, 1, u32::MAX, &fonts);
                match self.rng.below(3) {
                    0 => row.source_lines = 0,
                    1 => {
                        row.row_type = ROW_VIRTUAL_LINE;
                        row.source_lines = 2;
                    }
                    _ => row.row_type = UNKNOWN_ROW_TYPE,
                }
                window.rows.push(row);
                full_window(&window)
            }
            (8, _) => {
                let mut window = self.new_window(id, StoreMode::Windowed, &fonts);
                window.rows = vec![
                    self.row(ROW_NORMAL, 1, 5, &fonts),
                    self.row(ROW_NORMAL, 1, 2, &fonts),
                ];
                full_window(&window)
            }
            (9, _) => {
                // A hidden-row section where no store may have one, or a list that is not well formed.
                let mode = if coin {
                    StoreMode::Windowed
                } else {
                    StoreMode::Resident
                };
                let window = self.new_window(id, mode, &fonts);
                let mut sections = sections_of(&window);
                sections.hidden_rows = Some(match (mode, self.rng.below(4)) {
                    (StoreMode::Windowed, _) => Vec::new(),
                    (_, 0) => vec![HiddenRange {
                        start_row: 0,
                        row_count: 1,
                    }],
                    (_, 1) => vec![HiddenRange {
                        start_row: 1,
                        row_count: 0,
                    }],
                    (_, 2) => vec![
                        HiddenRange {
                            start_row: 1,
                            row_count: 1,
                        },
                        HiddenRange {
                            start_row: 2,
                            row_count: 1,
                        },
                    ],
                    _ => vec![HiddenRange {
                        start_row: window.rows.len() as u32 + 1,
                        row_count: 2,
                    }],
                });
                window_content(
                    Some(&content_header(&window)),
                    Some(&window.rows),
                    &sections,
                )
            }
            (10, _) => {
                // A resident store whose geometry is missing or does not count its rows.
                let mode = if coin {
                    StoreMode::Resident
                } else {
                    StoreMode::ResidentWrapped
                };
                let window = self.new_window(id, mode, &fonts);
                let mut sections = sections_of(&window);
                match (self.rng.below(3), &mut sections.geometry) {
                    (0, geometry) => *geometry = None,
                    (1, Some(geometry)) => geometry.viewport_total_visual_rows += 1,
                    (_, Some(geometry)) => geometry.viewport_total_lines += 1,
                    (_, None) => {}
                }
                window_content(
                    Some(&content_header(&window)),
                    Some(&window.rows),
                    &sections,
                )
            }
            (11, _) => {
                // A wrapped store without a scroll presentation, a scroll presentation for another window, or an anchor on a line the store does not have.
                let mut window = self.new_window(id, any_mode, &fonts);
                if any_mode == StoreMode::ResidentWrapped && coin {
                    window.scroll_presentation = None;
                } else if any_mode != StoreMode::Windowed && coin {
                    let lines: u32 = window.rows.iter().map(|row| row.source_lines).sum();
                    if let Some(geometry) = &mut window.geometry {
                        geometry.viewport_top = lines + 3;
                    }
                    if let Some(scroll) = &mut window.scroll_presentation {
                        scroll.anchor_top = lines + 3;
                    }
                    // An empty store has no row for any anchor to miss, so it gets a row of no known type instead.
                    if window.rows.is_empty() {
                        window.rows = vec![self.row(UNKNOWN_ROW_TYPE, 1, 0, &fonts)];
                    }
                } else if let Some(scroll) = &mut window.scroll_presentation {
                    scroll.window_id += 1;
                } else {
                    window.rows = vec![self.row(UNKNOWN_ROW_TYPE, 1, 0, &fonts)];
                }
                full_window(&window)
            }
            (12, _) => {
                // A full window with no header, no rows, or both resident flags.
                let window = self.new_window(id, StoreMode::Windowed, &fonts);
                let mut header = content_header(&window);
                let sections = sections_of(&window);
                match self.rng.below(3) {
                    0 => window_content(None, Some(&window.rows), &sections),
                    1 => window_content(Some(&header), None, &sections),
                    _ => {
                        header.flags |= FLAG_RESIDENT | FLAG_RESIDENT_WRAPPED;
                        window_content(Some(&header), Some(&window.rows), &sections)
                    }
                }
            }
            // Deltas a retained window refuses.
            (13, Some(window)) => {
                // A delta for an epoch the window is not at.
                let mut stale = window.clone();
                stale.content_epoch += 1 + self.rng.below(3) as u32;
                if let Some(scroll) = &mut stale.scroll_presentation {
                    scroll.content_epoch = stale.content_epoch;
                }
                match self.rng.below(3) {
                    0 => self.cursor_move(&stale),
                    1 => self.keep_rows(&stale, false),
                    _ => self.keep_rows(&stale, true),
                }
            }
            (14, Some(window)) => {
                // A ref to a row the window does not hold, or holds with another hash.
                let missing = match window.rows.first() {
                    Some(row) if coin => Entry::Ref {
                        row_id: row.row_id,
                        content_hash: row.content_hash.wrapping_add(1),
                    },
                    _ => Entry::Ref {
                        row_id: ABSENT_ROW,
                        content_hash: 1,
                    },
                };
                if self.rng.chance(50) {
                    let mut entries: Vec<Entry> = window.rows.iter().map(Entry::to).collect();
                    entries.push(missing);
                    viewport_delta(
                        Some(&viewport_delta_header(window)),
                        Some(&entries),
                        &sections_of(window),
                    )
                } else {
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
                                insert: vec![missing],
                            }],
                        }),
                        &sections_of(window),
                    )
                }
            }
            (15, Some(window)) => {
                // Splices that do not fit the rows the window holds.
                let count = window.rows.len() as u32;
                let empty = |start_index| Splice {
                    start_index,
                    delete_count: 0,
                    insert: Vec::new(),
                };
                let list = match self.rng.below(5) {
                    0 => SpliceList {
                        base_row_count: count + 1,
                        result_row_count: count + 1,
                        splices: Vec::new(),
                    },
                    1 => SpliceList {
                        base_row_count: count,
                        result_row_count: count + 2,
                        splices: Vec::new(),
                    },
                    2 => SpliceList {
                        base_row_count: count,
                        result_row_count: count,
                        splices: vec![empty(count + 1)],
                    },
                    3 => SpliceList {
                        base_row_count: count,
                        result_row_count: 0,
                        splices: vec![Splice {
                            start_index: 0,
                            delete_count: count + 1,
                            insert: Vec::new(),
                        }],
                    },
                    _ => SpliceList {
                        base_row_count: count,
                        result_row_count: count,
                        splices: vec![empty(0), empty(0)],
                    },
                };
                rows_delta(
                    Some(&rows_delta_header(window)),
                    None,
                    Some(&list),
                    &sections_of(window),
                )
            }
            (16, Some(window)) => {
                // Both row forms, or neither.
                let entries: Vec<Entry> = window.rows.iter().map(Entry::to).collect();
                let count = window.rows.len() as u32;
                let list = SpliceList {
                    base_row_count: count,
                    result_row_count: count,
                    splices: Vec::new(),
                };
                if coin {
                    rows_delta(
                        Some(&rows_delta_header(window)),
                        Some(&entries),
                        Some(&list),
                        &sections_of(window),
                    )
                } else {
                    rows_delta(
                        Some(&rows_delta_header(window)),
                        None,
                        None,
                        &sections_of(window),
                    )
                }
            }
            (17, Some(window)) => {
                // A row whose id the window already holds, put in beside it, or a row of no known type.
                let count = window.rows.len() as u32;
                let mut bad = self.row(UNKNOWN_ROW_TYPE, 1, u32::MAX, &fonts);
                if let Some(row) = window.rows.last() {
                    bad = self.row(ROW_VIRTUAL_LINE, 0, row.buf_line, &fonts);
                    bad.row_id = row.row_id;
                }
                if coin {
                    let mut entries: Vec<Entry> = window.rows.iter().map(Entry::to).collect();
                    entries.push(Entry::Full(bad));
                    viewport_delta(
                        Some(&viewport_delta_header(window)),
                        Some(&entries),
                        &sections_of(window),
                    )
                } else {
                    rows_delta(
                        Some(&rows_delta_header(window)),
                        None,
                        Some(&SpliceList {
                            base_row_count: count,
                            result_row_count: count + 1,
                            splices: vec![Splice {
                                start_index: count,
                                delete_count: 0,
                                insert: vec![Entry::Full(bad)],
                            }],
                        }),
                        &sections_of(window),
                    )
                }
            }
            (18, Some(window)) => {
                // A hidden-row section on a delta: refused by a windowed or wrapped store, and out of the store on an unwrapped resident one.
                let mut sections = sections_of(window);
                sections.hidden_rows = Some(vec![HiddenRange {
                    start_row: window.rows.len() as u32 + 1,
                    row_count: 1,
                }]);
                let count = window.rows.len() as u32;
                rows_delta(
                    Some(&rows_delta_header(window)),
                    None,
                    Some(&SpliceList {
                        base_row_count: count,
                        result_row_count: count,
                        splices: Vec::new(),
                    }),
                    &sections,
                )
            }
            (19, Some(window)) => {
                // A delta with no header or no rows.
                if coin {
                    viewport_delta(None, Some(&[]), &sections_of(window))
                } else {
                    viewport_delta(
                        Some(&viewport_delta_header(window)),
                        None,
                        &sections_of(window),
                    )
                }
            }
            (20, Some(window)) => {
                // One row in place of all of them: a wrap continuation with no line before it, or a row of no known type.
                let row_type = if window.mode == StoreMode::Windowed {
                    UNKNOWN_ROW_TYPE
                } else {
                    ROW_WRAP_CONTINUATION
                };
                let row = self.row(row_type, 0, 0, &fonts);
                let count = window.rows.len() as u32;
                rows_delta(
                    Some(&rows_delta_header(window)),
                    None,
                    Some(&SpliceList {
                        base_row_count: count,
                        result_row_count: 1,
                        splices: vec![Splice {
                            start_index: 0,
                            delete_count: count,
                            insert: vec![Entry::Full(row)],
                        }],
                    }),
                    &sections_of(window),
                )
            }
            (21, Some(window)) => {
                // A delta whose scroll presentation is for another epoch.
                let mut sections = sections_of(window);
                let mut scroll = sections.scroll_presentation.clone().unwrap_or_default();
                scroll.window_id = window.window_id;
                scroll.content_epoch = window.content_epoch + 1;
                sections.scroll_presentation = Some(scroll);
                let entries: Vec<Entry> = window.rows.iter().map(Entry::to).collect();
                viewport_delta(
                    Some(&viewport_delta_header(window)),
                    Some(&entries),
                    &sections,
                )
            }
            (22, Some(window)) => {
                // A delta that adds a row and leaves out the geometry, so a resident store keeps geometry that counts the old rows. The row also names a font nobody registered, so a windowed store refuses it too.
                let mut row = self.row(ROW_NORMAL, 1, u32::MAX, &fonts);
                row.spans = vec![Span {
                    font_id: ABSENT_FONT,
                    end_col: 1,
                    ..Span::default()
                }];
                let count = window.rows.len() as u32;
                let mut sections = sections_of(window);
                sections.geometry = None;
                rows_delta(
                    Some(&rows_delta_header(window)),
                    None,
                    Some(&SpliceList {
                        base_row_count: count,
                        result_row_count: count + 1,
                        splices: vec![Splice {
                            start_index: count,
                            delete_count: 0,
                            insert: vec![Entry::Full(row)],
                        }],
                    }),
                    &sections,
                )
            }
            // A wrapped resident window with no semantics in the frame.
            (23, _) => {
                let window = self.new_window(id, StoreMode::ResidentWrapped, &fonts);
                full_window(&window)
            }
            // Semantics for a window the frame does not hold, which is invalid and not a missing reference, and semantics for a windowed window.
            (24, _) => {
                let absent = self.new_window(ABSENT_WINDOW, StoreMode::ResidentWrapped, &fonts);
                let semantics = self.semantics(&absent);
                hydration(ABSENT_WINDOW, &semantics)
            }
            (25, _) => {
                let window = self.new_window(id, StoreMode::Windowed, &fonts);
                let semantics = self.semantics(&window);
                plan.commands.push(full_window(&window));
                hydration(id, &semantics)
            }
            // A wrapped resident window whose keyframe semantics are wrong in one way.
            (26, _) | (27, _) => {
                let mode = if coin {
                    StoreMode::ResidentWrapped
                } else {
                    StoreMode::Resident
                };
                let window = self.new_window(id, mode, &fonts);
                let mut semantics = self.semantics(&window);
                let whole = guide_replacement(&semantics.guide_levels, 0, semantics.row_count);
                plan.commands.push(full_window(&window));
                let keyframe = ResidentMode::Keyframe;
                match self.rng.below(12) {
                    0 => resident_semantics(
                        id,
                        ResidentMode::Delta,
                        0,
                        &semantics,
                        &[],
                        vec![whole],
                        true,
                    ),
                    1 => {
                        semantics.row_count += 1;
                        resident_semantics(id, keyframe, 0, &semantics, &[], vec![whole], true)
                    }
                    2 => {
                        semantics.first_row_id = ABSENT_ROW;
                        resident_semantics(id, keyframe, 0, &semantics, &[], vec![whole], true)
                    }
                    3 => {
                        semantics.last_row_id = ABSENT_ROW;
                        resident_semantics(id, keyframe, 0, &semantics, &[], vec![whole], true)
                    }
                    4 => {
                        semantics.content_epoch += 1;
                        resident_semantics(id, keyframe, 0, &semantics, &[], vec![whole], true)
                    }
                    5 => {
                        semantics.revision = 0;
                        resident_semantics(id, keyframe, 0, &semantics, &[], vec![whole], true)
                    }
                    6 => {
                        semantics.row_revision = 0;
                        resident_semantics(id, keyframe, 0, &semantics, &[], vec![whole], true)
                    }
                    7 => {
                        semantics.tab_width = 0;
                        resident_semantics(id, keyframe, 0, &semantics, &[], vec![whole], true)
                    }
                    8 => {
                        semantics.cursor_row = semantics.row_count;
                        semantics.cursor_eligible = true;
                        resident_semantics(id, keyframe, 0, &semantics, &[], vec![whole], true)
                    }
                    // No guide levels, a base revision on a keyframe, and retained layers on a keyframe.
                    9 => resident_semantics(id, keyframe, 0, &semantics, &[], Vec::new(), true),
                    10 => resident_semantics(id, keyframe, 1, &semantics, &[], vec![whole], true),
                    _ => resident_semantics(id, keyframe, 0, &semantics, &[], vec![whole], false),
                }
            }
            // Rows that change under semantics the frame does not send again.
            (28, Some(window)) => self.row_change_parts(window, &fonts).0,
            // Rows that change, followed by semantics that are not the ones the change calls for: a keyframe where a wrapped store waits for its splices, or a delta with other splices.
            (29, Some(window)) => {
                let (rows, _, after) = self.row_change_parts(window, &fonts);
                plan.commands.push(rows);
                let held = window.semantics.clone().unwrap_or_default();
                if coin && after.mode == StoreMode::ResidentWrapped {
                    let semantics = self.semantics(&after);
                    hydration(after.window_id, &semantics)
                } else {
                    let other = [(after.rows.len() as u32, 0, 2)];
                    let (semantics, inserted) = spliced_semantics(&held, &after, &[], 0);
                    semantics_delta(
                        after.window_id,
                        held.revision,
                        &semantics,
                        &other,
                        &inserted,
                    )
                }
            }
            // A delta on a revision the window does not hold.
            (30, Some(window)) => {
                let held = window.semantics.clone().unwrap_or_default();
                let (semantics, _) = spliced_semantics(&held, window, &[], 0);
                semantics_delta(window.window_id, held.revision + 7, &semantics, &[], &[])
            }
            _ => overlay_delta(ABSENT_WINDOW, 1, self.cursor(), None, None),
        };
        if self.rng.chance(25) {
            plan.commands.insert(0, command);
        } else {
            plan.commands.push(command);
        }
    }

    /// A delta that keeps every row of `window` by ref, as a viewport delta or the legacy rows snapshot.
    fn keep_rows(&mut self, window: &Window, legacy: bool) -> Command {
        let entries: Vec<Entry> = window.rows.iter().map(Entry::to).collect();
        if legacy {
            rows_delta(
                Some(&rows_delta_header(window)),
                Some(&entries),
                None,
                &sections_of(window),
            )
        } else {
            viewport_delta(
                Some(&viewport_delta_header(window)),
                Some(&entries),
                &sections_of(window),
            )
        }
    }

    /// Changes what the transaction says about itself: its generation, its `frame_seq`, its base, its theme, or how it ends.
    fn add_envelope_fault(&mut self, plan: &mut Plan, held: &Committed) {
        let committed_seq = held.last_applied_frame_seq();
        let committed_generation = held.identity.map_or(0, |identity| identity.generation);
        match self.rng.below(13) {
            0 | 1 if committed_generation > 0 => {
                // An older generation: the one before, or the first.
                plan.generation = if self.rng.chance(50) {
                    committed_generation - 1
                } else {
                    0
                };
            }
            2 => plan.frame_seq = committed_seq,
            3 if committed_seq > 1 => {
                plan.frame_seq = 1 + self.rng.below(u64::from(committed_seq) - 1) as u32;
            }
            4 => plan.base_frame_seq = committed_seq + 1,
            5 if committed_seq > 1 => plan.base_frame_seq = committed_seq - 1,
            6 => {
                // A rejected attempt can reuse the committed sequence; it is not an unknown base.
                plan.base_frame_seq = self
                    .unapplied_seq
                    .filter(|seq| *seq != committed_seq)
                    .unwrap_or(plan.frame_seq);
            }
            7 => plan.end = Some(FrameEnd::Truncated),
            8 => plan.end = Some(FrameEnd::DecodeFailure),
            9 => {
                plan.end = Some(FrameEnd::Commit(CommitFrame {
                    frame_seq: plan.frame_seq.wrapping_add(1 + self.rng.below(3) as u32),
                    input_seq: 0,
                }));
            }
            10 | 11 => {
                // A keyframe with no theme, which is refused even when the frontend holds one: a keyframe carries everything it needs.
                plan.commands
                    .retain(|command| !matches!(command, Command::GuiTheme(_)));
                plan.base_frame_seq = 0;
            }
            _ if plan.base_frame_seq == 0 => {
                // Keyframes can move to a newer generation without a base.
                plan.generation += 1;
                self.generation = self.generation.max(plan.generation);
            }
            _ => {}
        }
    }
}

/// FNV-1a over everything a content hash covers. The real hash is the BEAM's and is opaque to a frontend; all that matters here is that rows with different content get different hashes.
pub fn content_hash(row: &Row) -> u32 {
    let mut bytes: Vec<u8> = vec![row.row_type];
    bytes.extend_from_slice(&row.source_lines.to_be_bytes());
    bytes.extend_from_slice(&row.text);
    for span in &row.spans {
        bytes.extend_from_slice(&span.start_col.to_be_bytes());
        bytes.extend_from_slice(&span.end_col.to_be_bytes());
        bytes.extend_from_slice(&span.fg.to_be_bytes());
        bytes.extend_from_slice(&span.bg.to_be_bytes());
        bytes.extend_from_slice(&[span.attrs, span.font_weight, span.font_id]);
    }
    for object in &row.inline_objects {
        bytes.extend_from_slice(&object.object_id.to_be_bytes());
        bytes.extend_from_slice(&object.label);
    }
    let mut hash: u32 = 0x811C_9DC5;
    for byte in bytes {
        hash ^= u32::from(byte);
        hash = hash.wrapping_mul(0x0100_0193);
    }
    hash
}

/// The `gui_window_content` header that describes `window`.
pub fn content_header(window: &Window) -> GuiWindowContentHeader {
    let mut flags = 0x01;
    if window.cursor.visible {
        flags |= FLAG_CURSOR_VISIBLE;
    }
    match window.mode {
        StoreMode::Windowed => {}
        StoreMode::Resident => flags |= FLAG_RESIDENT,
        StoreMode::ResidentWrapped => flags |= FLAG_RESIDENT_WRAPPED,
    }
    GuiWindowContentHeader {
        window_id: window.window_id,
        flags,
        cursor_row: window.cursor.row,
        cursor_col: window.cursor.col,
        cursor_shape: window.cursor.shape,
        scroll_left: window.scroll_left,
        content_epoch: window.content_epoch,
    }
}

fn delta_flags(window: &Window) -> u8 {
    if window.cursor.visible {
        DELTA_FLAG_CURSOR_VISIBLE
    } else {
        0
    }
}

/// The `gui_window_viewport_delta` header that carries `window`'s cursor.
pub fn viewport_delta_header(window: &Window) -> GuiWindowViewportDeltaHeader {
    GuiWindowViewportDeltaHeader {
        window_id: window.window_id,
        content_epoch: window.content_epoch,
        flags: delta_flags(window),
        cursor_row: window.cursor.row,
        cursor_col: window.cursor.col,
        cursor_shape: window.cursor.shape,
        scroll_left: window.scroll_left,
    }
}

/// The `gui_window_rows_delta` header that carries `window`'s cursor.
pub fn rows_delta_header(window: &Window) -> GuiWindowRowsDeltaHeader {
    GuiWindowRowsDeltaHeader {
        window_id: window.window_id,
        content_epoch: window.content_epoch,
        flags: delta_flags(window),
        cursor_row: window.cursor.row,
        cursor_col: window.cursor.col,
        cursor_shape: window.cursor.shape,
        scroll_left: window.scroll_left,
    }
}

/// The sections that carry everything `window` holds besides its header and rows. An empty list is left out, which means the same on the wire.
pub fn sections_of(window: &Window) -> Sections {
    fn some_if_any<T: Clone>(items: &[T]) -> Option<Vec<T>> {
        if items.is_empty() {
            None
        } else {
            Some(items.to_vec())
        }
    }
    Sections {
        selection: window.selection.clone(),
        search_matches: some_if_any(&window.search_matches),
        diagnostic_ranges: some_if_any(&window.diagnostic_ranges),
        document_highlights: some_if_any(&window.document_highlights),
        annotations: some_if_any(&window.annotations),
        geometry: window.geometry.clone(),
        cursorline: window.cursorline,
        scroll_presentation: window.scroll_presentation.clone(),
        hidden_rows: some_if_any(&window.hidden_rows),
    }
}

/// The `gui_window_content` that sends `window` whole. A model that applies it holds exactly `window`.
pub fn full_window(window: &Window) -> Command {
    window_content(
        Some(&content_header(window)),
        Some(&window.rows),
        &sections_of(window),
    )
}

/// Semantics that describe the rows `window` holds, with nothing else in them: no eligible cursor, no cursorline, no selection, and guide level 0 on every row.
pub fn plain_semantics(window: &Window, revision: u32, row_revision: u32) -> Semantics {
    Semantics {
        content_epoch: window.content_epoch,
        revision,
        row_revision,
        row_count: window.rows.len() as u32,
        first_row_id: window.rows.first().map_or(0, |row| row.row_id),
        last_row_id: window.rows.last().map_or(0, |row| row.row_id),
        tab_width: 2,
        active_guide_col: 0xFFFF,
        guide_levels: vec![0; window.rows.len()],
        ..Semantics::default()
    }
}

/// The commands that send `window` whole: its `gui_window_content`, and the keyframe `gui_resident_semantics` for its semantics when it has any. A model that applies them holds exactly `window`.
pub fn window_commands(window: &Window) -> Vec<Command> {
    let mut commands = vec![full_window(window)];
    if let Some(semantics) = &window.semantics {
        commands.push(hydration(window.window_id, semantics));
    }
    commands
}

/// The semantics a window holds after its rows were spliced: `held` with the header moved on to the rows `after` holds, one semantic revision and one row revision later, and the guide levels spliced as the rows were, with `level` for every inserted row. Also returns the final row ranges the splices inserted, which are the ranges a delta must send guide levels for.
pub fn spliced_semantics(
    held: &Semantics,
    after: &Window,
    splices: &[(u32, u32, u32)],
    level: u16,
) -> (Semantics, Vec<(u32, u32)>) {
    let mut levels: Vec<u16> = Vec::new();
    let mut inserted: Vec<(u32, u32)> = Vec::new();
    let mut copied = 0;
    for (start, delete, insert) in splices {
        levels.extend_from_slice(&held.guide_levels[copied..*start as usize]);
        if *insert > 0 {
            let first = levels.len() as u32;
            inserted.push((first, first + insert));
        }
        for _ in 0..*insert {
            levels.push(level);
        }
        copied = (start + delete) as usize;
    }
    levels.extend_from_slice(&held.guide_levels[copied..]);
    let mut semantics = plain_semantics(
        after,
        held.revision + 1,
        held.row_revision + u32::from(!splices.is_empty()),
    );
    semantics.tab_width = held.tab_width;
    semantics.active_guide_col = held.active_guide_col;
    semantics.guide_cols = held.guide_cols.clone();
    semantics.guide_levels = levels;
    (semantics, inserted)
}

/// The delta `gui_resident_semantics` that turns the semantics a window holds, at revision `base_revision`, into `after`: mode 1, the row splices, a guide replacement for each of the `inserted` row ranges, and retained diagnostics and annotations.
pub fn semantics_delta(
    window_id: u16,
    base_revision: u32,
    after: &Semantics,
    splices: &[(u32, u32, u32)],
    inserted: &[(u32, u32)],
) -> Command {
    let guides = inserted
        .iter()
        .map(|(start, end)| guide_replacement(&after.guide_levels, *start, *end))
        .collect();
    resident_semantics(
        window_id,
        ResidentMode::Delta,
        base_revision,
        after,
        splices,
        guides,
        false,
    )
}
