//! Content the editor sample, the frame-time benchmark and the tests draw: the boards' editor areas, one scene per state the acceptance criteria name, and a large file.
//!
//! Every scene's rows are encoded with the wire crate's writers and decoded with its decoders into a [`WireSource`], so they reach the widget the way the BEAM's rows do; the overlays are built as the wire crate's decoded sections. Colours are Catppuccin Frappé, the default theme the boards use (`Theme_frappe_V41Edit`, `Linux_FocusLost`).

use minga_wire::generated::messages::{
    DiagnosticRange, GuiGutter, GuiGutterAuthorship, GuiGutterConfig,
    GuiWindowContentAccessibility, GuiWindowContentCursorline, GuiWindowContentGeometry,
    GuiWindowContentHeader, GuiWindowContentMingaCursor, GuiWindowContentSelection,
    GutterAuthoredRegion, GutterEntry, PaneMingaCursor,
};
use minga_wire::hand::gui_indent_guides::GuiIndentGuides;
use minga_wire::hand::gui_window_content::GuiWindowContent;

use super::columns::RowColumns;
use super::source::attrs;
use super::wire_source::{RowSpec, WireSource, row_list};

/// Frappé syntax colours as the BEAM resolves them.
pub mod frappe {
    pub const TEXT: u32 = 0xA5ADCE;
    pub const KEYWORD: u32 = 0xF4B8E4;
    pub const MODULE: u32 = 0xCA9EE6;
    pub const STRING: u32 = 0xA6D189;
    pub const COMMENT: u32 = 0x737994;
    pub const NUMBER: u32 = 0xEF9F76;
    /// The board's cursor line: white at 3.5% over the Frappé base.
    pub const CURSORLINE: u32 = 0x373B4C;
    pub const RED: u32 = 0xE78284;
    pub const CAPSULE: u32 = 0x414559;
}

/// One run of a scene line: its text, its colour, and its attribute bits.
pub type Run<'a> = (&'a str, u32, u8);

/// A row of runs, with every run spanned as the BEAM spans highlighted text.
pub fn line(id: u64, buf_line: u32, runs: &[Run<'_>]) -> RowSpec {
    let mut text = String::new();
    let mut spans = Vec::new();
    for (part, fg, bits) in runs {
        let start = RowColumns::new(&text).width();
        text.push_str(part);
        let end = RowColumns::new(&text).width();
        if end > start {
            spans.push((start as u16, end as u16, *fg, 0, *bits));
        }
    }
    let content_hash = hash(&text, &spans);
    RowSpec {
        row_id: id,
        content_hash,
        buf_line,
        text,
        spans,
        ..RowSpec::default()
    }
}

/// A stand-in for the BEAM's content hash: anything that changes when the text or spans change.
pub fn hash(text: &str, spans: &[(u16, u16, u32, u32, u8)]) -> u32 {
    let mut h: u32 = 0x811C_9DC5;
    let mut feed = |b: u8| {
        h ^= u32::from(b);
        h = h.wrapping_mul(0x0100_0193);
    };
    text.bytes().for_each(&mut feed);
    for &(s, e, fg, bg, a) in spans {
        for b in [s.to_be_bytes(), e.to_be_bytes()].concat() {
            feed(b);
        }
        for b in [fg.to_be_bytes(), bg.to_be_bytes()].concat() {
            feed(b);
        }
        feed(a);
    }
    h
}

/// What a scene shows besides its rows.
#[derive(Clone, Debug, Default)]
pub struct Overlays {
    pub top_line: u32,
    pub cursor: Option<(u16, u16, u8)>,
    pub cursorline: Option<u16>,
    /// `(type, start_row, start_col, end_row, end_col)`.
    pub selection: Option<(u8, u16, u16, u16, u16)>,
    /// `(row, start_col, end_col, severity)`.
    pub diagnostics: Vec<(u16, u16, u16, u8)>,
    /// `(row_id, column, label_column)`.
    pub minga: Option<(u64, u32, u32)>,
    pub cursor_line: u32,
    pub signs: Vec<(u32, u8)>,
    /// Authored regions as `(role, first_line, last_line)`, sent as a snapshot.
    pub authored: Vec<(u8, u32, u32)>,
    pub guides: Option<(Vec<u16>, u16, Vec<u8>)>,
    pub label: String,
}

/// A source for `rows` with `overlays`, numbered from `overlays.top_line`.
pub fn scene(rows: Vec<RowSpec>, overlays: &Overlays) -> WireSource {
    let mut content = GuiWindowContent {
        header: Some(GuiWindowContentHeader {
            window_id: 1,
            flags: if overlays.cursor.is_some() { 0x02 } else { 0 },
            cursor_row: overlays.cursor.map_or(0, |c| c.0),
            cursor_col: overlays.cursor.map_or(0, |c| c.1),
            cursor_shape: overlays.cursor.map_or(0, |c| c.2),
            ..Default::default()
        }),
        rows: Some(row_list(&rows)),
        ..Default::default()
    };
    let s = &mut content.sections;
    s.geometry = Some(GuiWindowContentGeometry {
        window_id: 1,
        viewport_top: overlays.top_line,
        ..Default::default()
    });
    s.cursorline = overlays.cursorline.map(|row| GuiWindowContentCursorline {
        row,
        bg: frappe::CURSORLINE,
    });
    s.selection = overlays
        .selection
        .map(|(t, sr, sc, er, ec)| GuiWindowContentSelection {
            type_: t,
            start_row: sr,
            start_col: sc,
            end_row: er,
            end_col: ec,
        });
    s.diagnostic_ranges = Some(
        overlays
            .diagnostics
            .iter()
            .map(|&(row, start, end, severity)| DiagnosticRange {
                start_row: row,
                start_col: start,
                end_row: row,
                end_col: end,
                severity,
            })
            .collect(),
    );
    s.minga_cursor =
        overlays.minga.map(
            |(row_id, column, label_column)| GuiWindowContentMingaCursor {
                cursor: PaneMingaCursor {
                    row_id,
                    column,
                    label_column,
                    title: b"Clarify the plan limit message".to_vec(),
                    target: b"agent_open_conversation:1".to_vec(),
                    label: Vec::new(),
                },
            },
        );
    s.accessibility = Some(GuiWindowContentAccessibility {
        generation: 1,
        cursor_row: overlays.cursor.map_or(0xFFFF, |c| c.0),
        cursor_utf16: overlays.cursor.map_or(0xFFFF_FFFF, |c| u32::from(c.1)),
        selection_ranges: Vec::new(),
        label: overlays.label.clone().into_bytes(),
    });
    let gutter = GuiGutter {
        config: Some(GuiGutterConfig {
            cursor_line: overlays.cursor_line,
            line_number_style: 1,
            line_number_width: 5,
            sign_col_width: 2,
        }),
        entries: Some(
            overlays
                .signs
                .iter()
                .map(|&(line, sign)| GutterEntry {
                    buf_line: line,
                    sign_type: sign,
                    ..Default::default()
                })
                .collect(),
        ),
        authorship: (!overlays.authored.is_empty()).then_some(GuiGutterAuthorship {
            kind: 0,
            base_revision: 0,
            revision: 1,
        }),
        authorship_added: (!overlays.authored.is_empty()).then(|| {
            overlays
                .authored
                .iter()
                .map(|&(role, first_line, last_line)| GutterAuthoredRegion {
                    role,
                    unit: if role <= 1 { 1 } else { 0 },
                    first_line,
                    first_column: 0,
                    last_line,
                })
                .collect()
        }),
        ..Default::default()
    };
    let guides = overlays
        .guides
        .as_ref()
        .map(|(cols, active, levels)| GuiIndentGuides {
            window_id: 1,
            tab_width: 2,
            active_guide_col: *active,
            guide_cols: cols.clone(),
            indent_levels: Some(levels.clone()),
        });
    WireSource::new(content, Some(&gutter), guides.as_ref())
}

/// The editor area of `Theme_frappe_V41Edit`: lines 229 to 248 of `chrome_state.ex`, the caret at the end of line 235, Minga's caret on 236 and a diagnostic on 240.
pub fn v41_edit() -> WireSource {
    let overlays = Overlays {
        top_line: 228,
        cursor: Some((6, 33, 0)),
        cursorline: Some(6),
        diagnostics: vec![(11, 21, 32, 0)],
        minga: Some((1007, 39, 39)),
        cursor_line: 234,
        // Rows 234 to 237 are Minga's pending change, braided; 239 to 241 are the user's own uncommitted change.
        authored: V41_AUTHORED.to_vec(),
        label: "chrome_state.ex".into(),
        ..Overlays::default()
    };
    scene(v41_rows(), &overlays)
}

/// Authored regions of the V41Edit scene, as `(role, first_line, last_line)`.
pub const V41_AUTHORED: [(u8, u32, u32); 2] = [(0, 233, 236), (3, 238, 240)];

/// The V41Edit rows and authored regions with the pane's top at `top_line` and nothing else drawn over them, to check a pinned authorship head.
pub fn v41_pinned(top_line: u32) -> WireSource {
    scene(
        v41_rows(),
        &Overlays {
            top_line,
            cursor_line: top_line,
            authored: V41_AUTHORED.to_vec(),
            ..Overlays::default()
        },
    )
}

fn v41_rows() -> Vec<RowSpec> {
    use frappe::*;
    let k = |t| (t, KEYWORD, 0);
    let t = |t| (t, TEXT, 0);
    let m = |t| (t, MODULE, 0);
    let s = |t| (t, STRING, 0);
    let lines: Vec<Vec<Run<'_>>> = vec![
        vec![k("defp"), t(" chrome_state(ws) "), k("do")],
        vec![t(
            "  %{status: workspace_agent_status(ws), limit: usage_limit(ws)}",
        )],
        vec![k("end")],
        vec![],
        vec![(
            "# Status comes from one owner: the session's presence.",
            COMMENT,
            attrs::ITALIC,
        )],
        vec![
            k("@spec"),
            t(" workspace_agent_status("),
            m("Workspace"),
            t(".t()) :: "),
            m("AgentPresence"),
            t(".state()"),
        ],
        vec![k("defp"), t(" workspace_agent_status(ws) "), k("do")],
        vec![t("  ws |> payload() |> "), m("AgentPresence"), t(".of()")],
        vec![k("end")],
        vec![],
        vec![k("defp"), t(" usage_limit(ws) "), k("do")],
        vec![t("  ws |> payload() |> limit_label()")],
        vec![k("end")],
        vec![],
        vec![
            k("def"),
            t(" agent_label(%{state: :working, action: a}), "),
            k("do"),
            t(": a"),
        ],
        vec![
            k("def"),
            t(" agent_label(%{state: :needs_you}), "),
            k("do"),
            t(": "),
            s("\"Needs you\""),
        ],
        vec![
            k("def"),
            t(" agent_label(%{state: :done}), "),
            k("do"),
            t(": "),
            s("\"Done\""),
        ],
        vec![
            k("def"),
            t(" agent_label(_), "),
            k("do"),
            t(": "),
            s("\"\""),
        ],
        vec![],
        vec![
            k("defp"),
            t(" payload(%"),
            m("Workspace"),
            t("{payload: p}), "),
            k("do"),
            t(": p"),
        ],
    ];
    lines
        .iter()
        .enumerate()
        .map(|(i, runs)| line(1000 + i as u64, 228 + i as u32, runs))
        .collect()
}

/// The editor of `Linux_FocusLost`: lines 237 to 245 of `retry.ex` with the caret on 239.
pub fn retry_ex() -> WireSource {
    use frappe::*;
    let k = |t| (t, KEYWORD, 0);
    let t = |t| (t, TEXT, 0);
    let lines: Vec<Vec<Run<'_>>> = vec![
        vec![k("def"), t(" classify(status, headers) "), k("do")],
        vec![t("  "), k("case"), t(" status "), k("do")],
        vec![
            t("    429 -> {:rate_limited, "),
            (("Retry"), MODULE, 0),
            t("."),
            ("after_ms(headers, :ms)", TEXT, attrs::CURL_UNDERLINE),
            t("}"),
        ],
        vec![t("    529 -> {:overloaded, backoff_ms(2)}")],
        vec![t("    _ -> {:fatal, status}")],
        vec![t("  "), k("end")],
        vec![k("end")],
        vec![],
        vec![k("defp"), t(" backoff_ms(n), "), k("do"), t(": n * 1_000")],
    ];
    let rows: Vec<RowSpec> = lines
        .iter()
        .enumerate()
        .map(|(i, runs)| line(2000 + i as u64, 236 + i as u32, runs))
        .collect();
    scene(
        rows,
        &Overlays {
            top_line: 236,
            cursor: Some((2, 4, 0)),
            cursorline: Some(2),
            cursor_line: 238,
            guides: Some((vec![0, 2], 2, vec![0, 1, 2, 2, 2, 1, 0, 0, 0])),
            label: "retry.ex".into(),
            ..Overlays::default()
        },
    )
}

/// Rows that exercise text: wide characters, combining marks, emoji, right-to-left text, every text attribute, a span background and an image object.
pub fn text_rows() -> Vec<RowSpec> {
    use frappe::*;
    let mut rows = vec![
        line(
            1,
            0,
            &[("# Columns the BEAM assigned:", COMMENT, attrs::ITALIC)],
        ),
        line(
            2,
            1,
            &[
                ("ascii |", TEXT, 0),
                ("abcdefghij", STRING, 0),
                ("|", TEXT, 0),
            ],
        ),
        line(
            3,
            2,
            &[
                ("wide  |", TEXT, 0),
                ("你好世界一", STRING, 0),
                ("|", TEXT, 0),
            ],
        ),
        line(
            4,
            3,
            &[
                ("marks |", TEXT, 0),
                (
                    "e\u{301}a\u{308}n\u{303}o\u{302}u\u{300}cafe\u{301}",
                    STRING,
                    0,
                ),
                ("|", TEXT, 0),
            ],
        ),
        line(
            5,
            4,
            &[
                ("emoji |", TEXT, 0),
                ("👍🏽🎉👩\u{200D}👩\u{200D}👧✨🚀", STRING, 0),
                ("|", TEXT, 0),
            ],
        ),
        line(
            6,
            5,
            &[
                ("rtl   |", TEXT, 0),
                ("שלום עולם", STRING, 0),
                ("|", TEXT, 0),
            ],
        ),
        line(
            7,
            6,
            &[
                ("arab  |", TEXT, 0),
                ("مرحبا بالعالم", STRING, 0),
                ("|", TEXT, 0),
            ],
        ),
        line(
            8,
            7,
            &[
                ("bold ", TEXT, attrs::BOLD),
                ("italic ", TEXT, attrs::ITALIC),
                ("under ", TEXT, attrs::UNDERLINE),
                ("curl ", RED, attrs::CURL_UNDERLINE),
                ("strike", TEXT, attrs::STRIKETHROUGH),
            ],
        ),
        line(
            9,
            8,
            &[
                ("ruler |", TEXT, 0),
                ("0123456789", NUMBER, 0),
                ("|", TEXT, 0),
            ],
        ),
    ];
    let mut tinted = line(10, 9, &[("  hunk ", TEXT, 0), ("+ added line", STRING, 0)]);
    tinted.spans.push((0, 40, STRING, 0x3B4252, 0));
    tinted.spans.rotate_right(1);
    tinted.content_hash ^= 1;
    rows.push(tinted);
    let label = "󰋩 [Image 1]";
    let mut image = line(
        11,
        10,
        &[
            ("Look at ", TEXT, 0),
            (label, TEXT, 0),
            (" please", TEXT, 0),
        ],
    );
    image.inline_objects.push((
        8,
        19,
        1,
        1,
        label.into(),
        "Image 1, shot.png, PNG, 412 kilobytes".into(),
    ));
    image.content_hash ^= 2;
    rows.push(image);
    rows
}

/// A state scene: the text rows with one caret shape and selection.
pub fn text_scene(
    cursor: Option<(u16, u16, u8)>,
    selection: Option<(u8, u16, u16, u16, u16)>,
) -> WireSource {
    scene(
        text_rows(),
        &Overlays {
            cursor,
            selection,
            cursorline: cursor.map(|c| c.0),
            cursor_line: cursor.map_or(0, |c| u32::from(c.0)),
            signs: vec![(1, 1), (2, 2), (3, 3)],
            label: "unicode.ex".into(),
            ..Overlays::default()
        },
    )
}

/// `count` rows of Elixir-like code, each highlighted, every one distinct.
pub fn large_file(count: usize) -> Vec<RowSpec> {
    use frappe::*;
    (0..count)
        .map(|i| {
            let n = i.to_string();
            let runs: Vec<Run<'_>> = match i % 6 {
                0 => vec![
                    ("  ", TEXT, 0),
                    ("def", KEYWORD, 0),
                    (" handle_event(", TEXT, 0),
                    ("Event", MODULE, 0),
                    (".t(), state) ", TEXT, 0),
                    ("do", KEYWORD, 0),
                ],
                1 => vec![
                    ("    value = ", TEXT, 0),
                    (&n, NUMBER, 0),
                    (" * state.scale + offset(state, :row)", TEXT, 0),
                ],
                2 => vec![
                    ("    ", TEXT, 0),
                    ("Logger", MODULE, 0),
                    (".debug(", TEXT, 0),
                    ("\"row #{value} of the large file\"", STRING, 0),
                    (")", TEXT, 0),
                ],
                3 => vec![
                    (
                        "    # keep the accumulator small; line ",
                        COMMENT,
                        attrs::ITALIC,
                    ),
                    (&n, COMMENT, attrs::ITALIC),
                ],
                4 => vec![
                    ("    {:noreply, %{state | count: state.count + ", TEXT, 0),
                    (&n, NUMBER, 0),
                    ("}}", TEXT, 0),
                ],
                _ => vec![("  ", TEXT, 0), ("end", KEYWORD, 0)],
            };
            let mut spec = line(i as u64 + 1, i as u32, &runs);
            spec.content_hash = hash(&spec.text, &spec.spans) ^ i as u32;
            spec
        })
        .collect()
}

/// A source over `rows` with the caret at `caret` (presented row, column) and the view's top at `top`.
pub fn large_source(rows: &[RowSpec], top: u32, caret: (usize, u16)) -> WireSource {
    large_source_with_shape(rows, top, caret, 1)
}

/// [`large_source`] with the caret in `shape` (0 block, 1 beam, 2 underline).
pub fn large_source_with_shape(
    rows: &[RowSpec],
    top: u32,
    caret: (usize, u16),
    shape: u8,
) -> WireSource {
    let local = caret.0.saturating_sub(top as usize).min(u16::MAX as usize) as u16;
    scene(
        rows.to_vec(),
        &Overlays {
            top_line: top,
            cursor: Some((local, caret.1, shape)),
            cursorline: Some(local),
            cursor_line: caret.0 as u32,
            label: "large.ex".into(),
            ..Overlays::default()
        },
    )
}

/// A row of `rows` replaced as if one character were typed into it at column `col`.
pub fn typed(rows: &[RowSpec], index: usize, col: usize, ch: char) -> RowSpec {
    let mut row = rows[index].clone();
    let at = row
        .text
        .char_indices()
        .nth(col)
        .map_or(row.text.len(), |(b, _)| b);
    row.text.insert(at, ch);
    if let Some(span) = row.spans.last_mut() {
        span.1 = RowColumns::new(&row.text).width() as u16;
    }
    row.content_hash = hash(&row.text, &row.spans) ^ (index as u32).rotate_left(7);
    row
}
