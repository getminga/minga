//! Font metrics and row shaping: Pango turns a row's text into glyphs, and every glyph is then put on the column the BEAM assigned.
//!
//! A row is never laid out as a Pango paragraph, which would apply bidi reordering and the fonts' own advances. Instead each style run is itemized (so fallback fonts and scripts still shape correctly), and each shaping cluster is moved onto its columns from [`RowColumns`]: centred in the cells its graphemes take, so a wide character, a combining sequence, an emoji or a right-to-left letter occupies exactly the columns the BEAM counted, in logical order.

use gtk::pango;
use gtk4 as gtk;

use super::columns::{Cluster, RowColumns};
use super::source::{
    INLINE_OBJECT_FILE, INLINE_OBJECT_IMAGE, INLINE_OBJECT_PASTE, Row, SpanStyle, attrs,
    is_capsule_inline_object,
};
use crate::style::Rgb;

/// Pango's empty glyph: draws nothing. Used for zero-width graphemes such as a tab, which the BEAM expands itself.
const GLYPH_EMPTY: u32 = 0x0FFF_FFFF;

/// The editor's font as the caller sets it (`set_font` and `gui_line_spacing`).
#[derive(Clone, Debug, PartialEq)]
pub struct FontSpec {
    pub family: String,
    /// Size in CSS pixels, which is a macOS point at scale 1.
    pub size_px: f64,
    /// The BEAM's line spacing multiplier, at least 1.
    pub line_spacing: f64,
    /// The families `register_font` named, by font id. A span whose font id is missing here, or whose family is empty, uses `family`.
    pub registered: Vec<(u8, String)>,
}

impl Default for FontSpec {
    /// 13 px monospace: the size the boards are drawn at (`design/boards/README.md`).
    fn default() -> FontSpec {
        FontSpec {
            family: "monospace".into(),
            size_px: 13.0,
            line_spacing: 1.0,
            registered: Vec::new(),
        }
    }
}

impl FontSpec {
    pub fn description(&self, bold: bool, italic: bool) -> pango::FontDescription {
        self.description_for(0, bold, italic)
    }

    /// The description of font `font_id`: a registered family, or the primary family for id 0, an unregistered id or an empty name.
    pub fn description_for(&self, font_id: u8, bold: bool, italic: bool) -> pango::FontDescription {
        let family = self
            .registered
            .iter()
            .find(|(id, name)| *id == font_id && font_id != 0 && !name.is_empty())
            .map_or(self.family.as_str(), |(_, name)| name.as_str());
        let mut desc = pango::FontDescription::new();
        desc.set_family(family);
        desc.set_absolute_size(self.size_px * f64::from(pango::SCALE));
        if bold {
            desc.set_weight(pango::Weight::Bold);
        }
        if italic {
            desc.set_style(pango::Style::Italic);
        }
        desc
    }
}

/// The cell grid in logical pixels.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct CellMetrics {
    /// One column: the font's advance.
    pub cell_w: f64,
    /// One unspaced row: ascent, descent and line gap, rounded up (`FontFace.cellHeight` on macOS).
    pub cell_h: f64,
    /// One row as drawn: `cell_h` times the line spacing (`displayCellH`).
    pub pitch: f64,
    /// The baseline's distance from the top of a row; the text's ink is centred in the row pitch, as on macOS (`textYOffset`).
    pub baseline: f64,
    pub underline_y: f64,
    pub underline_thickness: f64,
    pub strike_y: f64,
    pub strike_thickness: f64,
}

impl CellMetrics {
    pub fn measure(context: &pango::Context, font: &FontSpec) -> CellMetrics {
        let desc = font.description(false, false);
        let metrics = context.metrics(Some(&desc), None);
        let scale = f64::from(pango::SCALE);
        let layout = pango::Layout::new(context);
        layout.set_font_description(Some(&desc));
        layout.set_text("M");
        let advance = f64::from(layout.extents().1.width()) / scale;
        let ascent = f64::from(metrics.ascent()) / scale;
        let descent = f64::from(metrics.descent()) / scale;
        let height = f64::from(metrics.height()) / scale;
        let cell_h = height.max(ascent + descent).ceil();
        let pitch = cell_h * font.line_spacing.max(1.0);
        let baseline = (pitch - cell_h) / 2.0 + ascent + (cell_h - ascent - descent) / 2.0;
        CellMetrics {
            cell_w: if advance > 0.0 {
                advance
            } else {
                font.size_px * 0.6
            },
            cell_h,
            pitch,
            baseline,
            underline_y: baseline - f64::from(metrics.underline_position()) / scale,
            underline_thickness: (f64::from(metrics.underline_thickness()) / scale).max(1.0),
            strike_y: baseline - f64::from(metrics.strikethrough_position()) / scale,
            strike_thickness: (f64::from(metrics.strikethrough_thickness()) / scale).max(1.0),
        }
    }
}

/// A colour a shaped row refers to: the span's own, or the theme's text colour, resolved when the node is built so a theme change never reshapes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Ink {
    Text,
    Rgb(Rgb),
}

/// Glyphs in one font and one ink, each already placed on its columns.
#[derive(Clone, Debug)]
pub struct GlyphRun {
    pub font: pango::Font,
    pub glyphs: pango::GlyphString,
    pub ink: Ink,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DecorationKind {
    Underline,
    Curl,
    Strike,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Decoration {
    pub kind: DecorationKind,
    pub x: f64,
    pub width: f64,
    pub ink: Ink,
}

/// Which icon and behaviour an inline object capsule carries.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CapsuleKind {
    Image,
    Paste,
    File,
}

impl CapsuleKind {
    pub fn from_wire(kind: u8) -> Option<CapsuleKind> {
        match kind {
            INLINE_OBJECT_IMAGE => Some(CapsuleKind::Image),
            INLINE_OBJECT_PASTE => Some(CapsuleKind::Paste),
            INLINE_OBJECT_FILE => Some(CapsuleKind::File),
            _ => None,
        }
    }
}

/// Horizontal padding constants for capsules laid out proportionally.
const PROPORTIONAL_CAPSULE_ICON_PAD_LEFT: f64 = 4.0;
const PROPORTIONAL_CAPSULE_ICON_GAP: f64 = 2.0;
const PROPORTIONAL_CAPSULE_TRAILING_PAD: f64 = 6.0;
/// Matches `paint::CAPSULE_HEIGHT_RATIO` without coupling `text` to `paint`.
const CAPSULE_HEIGHT_RATIO: f64 = 0.875;

/// An inline object's capsule over its columns.
#[derive(Clone, Debug)]
pub struct Capsule {
    pub kind: CapsuleKind,
    pub object_id: u32,
    pub start_col: u16,
    pub end_col: u16,
    pub x: f64,
    pub width: f64,
    /// Leading edge and width of the capsule's icon/thumbnail/remove-button slot, in row-local pixels.
    pub icon_x: f64,
    pub icon_width: f64,
    /// The span background the BEAM tinted the object's cells with, or `None` for the resting tint.
    pub tint: Option<Rgb>,
    /// The span foreground for the caption label, or `None` for the theme foreground.
    pub fg: Option<Rgb>,
    /// The shaped caption glyphs ("Image 1", "pasted 12 lines") positioned at their display columns so cursor, selection, hover and rest states can recolour them without reshaping.
    pub caption_runs: Vec<GlyphRun>,
    /// Cleaned caption text ("Image 1", "pasted 12 lines") for popovers and fallback accessibility.
    pub label: String,
    /// Spoken accessibility description sent by the BEAM.
    pub accessibility_label: String,
}

/// One laid-out visual grapheme cluster or inline capsule on a proportional row, stored in visual left-to-right order so both LTR and RTL runs keep their exact Pango positions.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct VisualCluster {
    pub start_col: u32,
    pub end_col: u32,
    pub x: f64,
    pub width: f64,
    /// True when Pango resolved this cluster in a right-to-left bidi run (`analysis.level() & 1 == 1`).
    pub rtl: bool,
}

impl VisualCluster {
    /// Visual x of the logical start boundary (`start_col`): left edge for LTR, right edge for RTL.
    pub fn leading_edge_x(&self) -> f64 {
        if self.rtl {
            self.x + self.width
        } else {
            self.x
        }
    }

    /// Visual x of the logical end boundary (`end_col`): right edge for LTR, left edge for RTL.
    pub fn trailing_edge_x(&self) -> f64 {
        if self.rtl {
            self.x
        } else {
            self.x + self.width
        }
    }
}

/// One row ready to draw in any theme.
#[derive(Clone, Debug, Default)]
pub struct ShapedRow {
    pub backgrounds: Vec<(f64, f64, Rgb)>,
    pub capsules: Vec<Capsule>,
    pub runs: Vec<GlyphRun>,
    pub decorations: Vec<Decoration>,
    /// The row's text width in columns.
    pub width_cols: u32,
    /// Whether this row was shaped proportionally (with variable glyph advances) rather than on a fixed cell grid.
    pub proportional: bool,
    /// True when the row's base paragraph direction (from visible non-capsule text) is right-to-left.
    pub row_rtl: bool,
    /// The row's shaped width in logical pixels. Only populated for proportional rows.
    pub width_px: f64,
    /// Laid-out clusters in visual left-to-right order (non-decreasing `x`). Empty for monospaced rows.
    pub visual_clusters: Vec<VisualCluster>,
    /// `(start_col, visual_index)` pairs sorted by logical `start_col` for O(log n) caret/selection lookup on both LTR and RTL rows. Empty for monospaced rows.
    pub by_col: Vec<(u32, usize)>,
}

impl ShapedRow {
    /// Whether this row was shaped proportionally (with variable glyph advances) rather than on a fixed cell grid.
    pub fn is_proportional(&self) -> bool {
        self.proportional
    }

    /// Returns the visual cluster covering logical display column `col`, if any.
    pub fn cluster_at_col(&self, col: u32) -> Option<VisualCluster> {
        if self.by_col.is_empty() {
            return None;
        }
        match self.by_col.binary_search_by_key(&col, |&(c, _)| c) {
            Ok(idx) => self.visual_clusters.get(self.by_col[idx].1).copied(),
            Err(0) => None,
            Err(idx) => {
                let cluster = self.visual_clusters.get(self.by_col[idx - 1].1).copied()?;
                (col < cluster.end_col).then_some(cluster)
            }
        }
    }

    /// Logical x offset of display column `col` from the row's left edge.
    /// For monospaced rows this is `col * cell_w`.
    /// For proportional rows this returns the exact visual x of the cluster covering `col` (handling both LTR and RTL runs).
    pub fn x_at_col(&self, col: u32, cell_w: f64) -> f64 {
        if !self.proportional {
            return f64::from(col) * cell_w;
        }
        if let Some(cluster) = self.cluster_at_col(col) {
            return cluster.x;
        }
        if col >= self.width_cols {
            self.width_px + f64::from(col - self.width_cols) * cell_w
        } else {
            0.0
        }
    }

    /// Visual x of the logical insertion boundary at `col` (for Insert beam carets and drop carets).
    /// Uses the row's paragraph base direction for paragraph start/end and bidi segment seams so
    /// preview markers and committed inline capsules always agree in LTR, RTL, and mixed drafts.
    pub fn insertion_x_at_col(&self, col: u32, cell_w: f64) -> f64 {
        if !self.proportional {
            return f64::from(col) * cell_w;
        }
        if self.by_col.is_empty() {
            return f64::from(col) * cell_w;
        }
        if col == 0 {
            return if self.row_rtl { self.width_px } else { 0.0 };
        }
        if col >= self.width_cols {
            return if self.row_rtl {
                0.0
            } else {
                self.width_px + f64::from(col - self.width_cols) * cell_w
            };
        }
        if let Some(idx) = self.by_col.iter().position(|&(c, _)| c == col) {
            let cur = self.visual_clusters[self.by_col[idx].1];
            if idx > 0 {
                let prev = self.visual_clusters[self.by_col[idx - 1].1];
                if prev.rtl != cur.rtl {
                    return if prev.rtl == self.row_rtl {
                        prev.trailing_edge_x()
                    } else {
                        cur.leading_edge_x()
                    };
                }
            }
            return cur.leading_edge_x();
        }
        if let Some(cluster) = self.cluster_at_col(col) {
            return cluster.leading_edge_x();
        }
        if self.row_rtl { 0.0 } else { self.width_px }
    }

    /// Horizontal `(x, width)` of the character or capsule covering display column `col`, for block and underline carets.
    pub fn caret_span_at_col(&self, col: u32, cell_w: f64) -> (f64, f64) {
        if !self.proportional {
            return (f64::from(col) * cell_w, cell_w);
        }
        if let Some(cluster) = self.cluster_at_col(col) {
            let w = if cluster.width > 0.0 {
                cluster.width
            } else {
                cell_w
            };
            return (cluster.x, w);
        }
        (self.insertion_x_at_col(col, cell_w), cell_w)
    }

    /// Merged visual `(x, width)` intervals covering logical column range `[start_col, end_col)`.
    /// Preserves disjoint visual intervals for mixed LTR/RTL runs without collapsing RTL spans.
    pub fn x_ranges_for_cols(&self, start_col: u32, end_col: u32, cell_w: f64) -> Vec<(f64, f64)> {
        if end_col <= start_col {
            return Vec::new();
        }
        if !self.proportional {
            return vec![(
                f64::from(start_col) * cell_w,
                f64::from(end_col - start_col) * cell_w,
            )];
        }
        let mut ranges: Vec<(f64, f64)> = Vec::new();
        for cluster in &self.visual_clusters {
            if cluster.start_col < end_col && cluster.end_col > start_col && cluster.width > 0.0 {
                let left = cluster.x;
                let right = cluster.x + cluster.width;
                if let Some((prev_left, prev_w)) = ranges.last_mut()
                    && (left - (*prev_left + *prev_w)).abs() < 0.05
                {
                    *prev_w = right - *prev_left;
                } else {
                    ranges.push((left, right - left));
                }
            }
        }
        ranges
    }

    /// Maps a row-local logical x coordinate to the display column of the glyph under the pointer (floor semantics for Normal/Visual clicks and drags).
    pub fn col_at_x(&self, local_x: f64, cell_w: f64) -> u32 {
        if !self.proportional {
            return if cell_w > 0.0 {
                (local_x / cell_w).floor().max(0.0) as u32
            } else {
                0
            };
        }
        let Some(first) = self.visual_clusters.first() else {
            return 0;
        };
        if local_x < first.x {
            return first.start_col;
        }
        for cluster in &self.visual_clusters {
            if local_x < cluster.x + cluster.width {
                return cluster.start_col;
            }
        }
        self.width_cols
    }

    /// Maps a row-local logical x coordinate to the nearest display-column insertion boundary (for drop carets and capsule edges).
    /// Minimizes visual distance to `insertion_x_at_col` across valid cluster boundaries and row ends so preview markers and committed placements always agree in LTR, RTL, and mixed drafts.
    pub fn snap_col_at_x(&self, local_x: f64, cell_w: f64) -> u32 {
        if !self.proportional {
            return if cell_w > 0.0 {
                (local_x / cell_w).round().max(0.0) as u32
            } else {
                0
            };
        }
        if self.by_col.is_empty() {
            return 0;
        }
        let mut best_col = self.by_col[0].0;
        let mut best_dist = (local_x - self.insertion_x_at_col(best_col, cell_w)).abs();
        for &(col, _) in &self.by_col[1..] {
            let dist = (local_x - self.insertion_x_at_col(col, cell_w)).abs();
            if dist < best_dist {
                best_dist = dist;
                best_col = col;
            }
        }
        let end_dist = (local_x - self.insertion_x_at_col(self.width_cols, cell_w)).abs();
        if end_dist < best_dist {
            best_col = self.width_cols;
        }
        best_col
    }

    /// Right edge of the row's content in logical pixels.
    pub fn end_x(&self, cell_w: f64) -> f64 {
        if !self.proportional {
            f64::from(self.width_cols) * cell_w
        } else {
            self.width_px
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct RunStyle {
    ink: Ink,
    bold: bool,
    italic: bool,
    attrs: u8,
    font_id: u8,
}

impl RunStyle {
    const PLAIN: RunStyle = RunStyle {
        ink: Ink::Text,
        bold: false,
        italic: false,
        attrs: 0,
        font_id: 0,
    };

    fn of(span: &SpanStyle) -> RunStyle {
        RunStyle {
            ink: span.fg.map_or(Ink::Text, Ink::Rgb),
            bold: span.bold(),
            italic: span.italic(),
            attrs: span.attrs,
            font_id: span.font_id,
        }
    }
}

/// The text of an inline object's capsule, as columns inside the object: "Image 1" of "󰋩 [Image 1]" or "pasted 12 lines" of "󰆏 [pasted 12 lines]" (`inlineObjectCaption` on macOS).
fn caption_cols(label: &str, start_col: u32, strip_brackets: bool) -> Option<(u32, u32)> {
    let columns = RowColumns::new(label);
    if strip_brackets {
        let (open, close) = (label.find('[')?, label.rfind(']')?);
        return (open < close).then(|| {
            (
                start_col + columns.col_at_byte(open as u32 + 1),
                start_col + columns.col_at_byte(close as u32),
            )
        });
    }
    let icon = label.chars().next()?;
    let after_icon_raw = icon.len_utf8();
    let after_icon = match label[after_icon_raw..].find(|ch: char| !ch.is_whitespace()) {
        Some(offset) => after_icon_raw + offset,
        None => label.len(),
    };
    let trimmed_end = label.trim_end().len();
    (after_icon < trimmed_end).then(|| {
        (
            start_col + columns.col_at_byte(after_icon as u32),
            start_col + columns.col_at_byte(trimmed_end as u32),
        )
    })
}

/// Subtracts half-open `exclusions` from `[start, end)` and yields the remaining non-empty column intervals.
fn subtract_ranges(start: u32, end: u32, exclusions: &[(u32, u32)]) -> Vec<(u32, u32)> {
    let mut intervals = vec![(start, end)];
    for &(ex_start, ex_end) in exclusions {
        let mut next = Vec::with_capacity(intervals.len());
        for (a, b) in intervals {
            if ex_end <= a || ex_start >= b {
                next.push((a, b));
            } else {
                if ex_start > a {
                    next.push((a, ex_start));
                }
                if ex_end < b {
                    next.push((ex_end, b));
                }
            }
        }
        intervals = next;
    }
    intervals
}

/// The graphemes whose first column is in `start..end`. Clusters are in column order, so two binary searches find them, and a span costs the graphemes it covers rather than the whole row.
fn cluster_range(clusters: &[Cluster], start: u32, end: u32) -> std::ops::Range<usize> {
    let first = clusters.partition_point(|c| c.col < start);
    let last = clusters.partition_point(|c| c.col < end).max(first);
    first..last
}

/// Shapes `row` with the editor font on the cell grid.
pub fn shape_row(
    context: &pango::Context,
    font: &FontSpec,
    metrics: &CellMetrics,
    row: &Row<'_>,
) -> ShapedRow {
    let text = row.text.as_ref();
    let columns = RowColumns::new(text);
    let clusters = columns.clusters();
    let cw = metrics.cell_w;
    let mut shaped = ShapedRow {
        width_cols: columns.width(),
        proportional: false,
        ..ShapedRow::default()
    };

    let capsule_ranges: Vec<(u32, u32)> = row
        .inline_objects
        .iter()
        .filter(|o| is_capsule_inline_object(o.kind) && o.start_col < o.end_col)
        .map(|o| (u32::from(o.start_col), u32::from(o.end_col)))
        .collect();

    // Each grapheme's style, and whether an inline object hides it.
    let mut style_of: Vec<Option<RunStyle>> = vec![Some(RunStyle::PLAIN); clusters.len()];
    for span in &row.spans {
        let (start, end) = (u32::from(span.start_col), u32::from(span.end_col));
        if let Some(bg) = span.bg {
            if capsule_ranges.is_empty() {
                if end > start {
                    shaped.backgrounds.push((
                        f64::from(start) * cw,
                        f64::from(end - start) * cw,
                        bg,
                    ));
                }
            } else {
                for (bg_start, bg_end) in subtract_ranges(start, end, &capsule_ranges) {
                    if bg_end > bg_start {
                        shaped.backgrounds.push((
                            f64::from(bg_start) * cw,
                            f64::from(bg_end - bg_start) * cw,
                            bg,
                        ));
                    }
                }
            }
        }
        let style = RunStyle::of(span);
        for slot in &mut style_of[cluster_range(clusters, start, end)] {
            *slot = Some(style);
        }
    }
    for object in &row.inline_objects {
        let Some(kind) = CapsuleKind::from_wire(object.kind) else {
            continue;
        };
        let (start, end) = (u32::from(object.start_col), u32::from(object.end_col));
        if end <= start {
            continue;
        }
        let covering_span = row
            .spans
            .iter()
            .find(|s| s.start_col <= object.start_col && s.end_col >= object.end_col);
        let tint = covering_span.and_then(|s| s.bg);
        let fg = covering_span.and_then(|s| s.fg);
        let mut caption_runs = Vec::new();
        if let Some((cap_start, cap_end)) =
            caption_cols(&object.label, start, kind != CapsuleKind::File)
        {
            let cap_range = cluster_range(clusters, cap_start, cap_end);
            if !cap_range.is_empty() {
                let start_byte = clusters[cap_range.start].byte as usize;
                let last = &clusters[cap_range.end - 1];
                let end_byte = (last.byte + last.len) as usize;
                let mut temp = ShapedRow::default();
                shape_run(
                    context,
                    font,
                    metrics,
                    text,
                    &columns,
                    start_byte,
                    end_byte,
                    RunStyle::PLAIN,
                    &mut temp,
                );
                caption_runs = temp.runs;
            }
        }
        let cap_x = f64::from(start) * cw;
        shaped.capsules.push(Capsule {
            kind,
            object_id: object.object_id,
            start_col: object.start_col,
            end_col: object.end_col,
            x: cap_x,
            width: f64::from(end - start) * cw,
            icon_x: cap_x + cw,
            icon_width: 2.0 * cw,
            tint,
            fg,
            caption_runs,
            label: crate::assets::caption_for_label(&object.label),
            accessibility_label: object.accessibility_label.clone(),
        });
        for slot in &mut style_of[cluster_range(clusters, start, end)] {
            *slot = None;
        }
    }

    // Shape each run of graphemes that share a style.
    let mut index = 0;
    while index < clusters.len() {
        let Some(style) = style_of[index] else {
            index += 1;
            continue;
        };
        let mut end = index + 1;
        while end < clusters.len() && style_of[end] == Some(style) {
            end += 1;
        }
        let start_byte = clusters[index].byte as usize;
        let end_byte = (clusters[end - 1].byte + clusters[end - 1].len) as usize;
        shape_run(
            context,
            font,
            metrics,
            text,
            &columns,
            start_byte,
            end_byte,
            style,
            &mut shaped,
        );
        let x = f64::from(clusters[index].col) * cw;
        let last = &clusters[end - 1];
        let width = f64::from(last.col + u32::from(last.width) - clusters[index].col) * cw;
        for (bit, kind) in [
            (attrs::UNDERLINE, DecorationKind::Underline),
            (attrs::CURL_UNDERLINE, DecorationKind::Curl),
            (attrs::STRIKETHROUGH, DecorationKind::Strike),
        ] {
            if style.attrs & bit != 0 && width > 0.0 {
                shaped.decorations.push(Decoration {
                    kind,
                    x,
                    width,
                    ink: style.ink,
                });
            }
        }
        index = end;
    }
    shaped
}

/// Shapes `row` either on the fixed cell grid or with natural proportional glyph advances.
pub fn shape_row_with_mode(
    context: &pango::Context,
    font: &FontSpec,
    metrics: &CellMetrics,
    row: &Row<'_>,
    proportional: bool,
) -> ShapedRow {
    if proportional {
        shape_row_proportional(context, font, metrics, row)
    } else {
        shape_row(context, font, metrics, row)
    }
}

/// Shapes `row` with the font's natural proportional advances (ligatures disabled so wrapping matches `WidthOracle.Proportional`).
pub fn shape_row_proportional(
    context: &pango::Context,
    font: &FontSpec,
    metrics: &CellMetrics,
    row: &Row<'_>,
) -> ShapedRow {
    let text = row.text.as_ref();
    let columns = RowColumns::new(text);
    let clusters = columns.clusters();
    let cw = metrics.cell_w;
    let scale = f64::from(pango::SCALE);
    let mut shaped = ShapedRow {
        width_cols: columns.width(),
        proportional: true,
        ..ShapedRow::default()
    };

    let capsule_ranges: Vec<(u32, u32)> = row
        .inline_objects
        .iter()
        .filter(|o| is_capsule_inline_object(o.kind) && o.start_col < o.end_col)
        .map(|o| (u32::from(o.start_col), u32::from(o.end_col)))
        .collect();

    let mut style_of: Vec<Option<RunStyle>> = vec![Some(RunStyle::PLAIN); clusters.len()];
    for span in &row.spans {
        let (start, end) = (u32::from(span.start_col), u32::from(span.end_col));
        let style = RunStyle::of(span);
        for slot in &mut style_of[cluster_range(clusters, start, end)] {
            *slot = Some(style);
        }
    }
    for &(start, end) in &capsule_ranges {
        for slot in &mut style_of[cluster_range(clusters, start, end)] {
            *slot = None;
        }
    }

    /// Shapes a segment (either one styled text run or one inline capsule) in row-local coordinates starting at `0.0`.
    struct ShapedSegment {
        width_px: f64,
        runs: Vec<GlyphRun>,
        decorations: Vec<Decoration>,
        capsules: Vec<Capsule>,
        visual_clusters: Vec<VisualCluster>,
    }

    let shift_run = |run: &mut GlyphRun, offset_pango: i32| {
        if offset_pango == 0 {
            return;
        }
        for glyph in run.glyphs.glyph_info_mut() {
            let g = glyph.geometry_mut();
            g.set_x_offset(g.x_offset().saturating_add(offset_pango));
        }
    };

    // Determine row base direction from visible non-capsule text so inline capsules
    // inserted at the logical start/end of an RTL draft appear on the matching visual edge.
    let mut visible_text = String::with_capacity(text.len());
    for (i, cluster) in clusters.iter().enumerate() {
        if style_of[i].is_some() {
            let b0 = cluster.byte as usize;
            let b1 = (cluster.byte + cluster.len) as usize;
            if let Some(slice) = text.get(b0..b1) {
                visible_text.push_str(slice);
            }
        }
    }
    let row_rtl = pango::find_base_dir(&visible_text) == pango::Direction::Rtl;

    let mut segments: Vec<ShapedSegment> = Vec::new();
    let mut index = 0;
    while index < clusters.len() {
        let Some(style) = style_of[index] else {
            let col = clusters[index].col;
            if let Some(object) = row.inline_objects.iter().find(|o| {
                is_capsule_inline_object(o.kind)
                    && o.start_col < o.end_col
                    && u32::from(o.start_col) <= col
                    && col < u32::from(o.end_col)
            }) && let Some(kind) = CapsuleKind::from_wire(object.kind)
            {
                let (start, end) = (u32::from(object.start_col), u32::from(object.end_col));
                let icon_slot_w = (metrics.cell_h * CAPSULE_HEIGHT_RATIO).round().max(12.0);
                let icon_x = PROPORTIONAL_CAPSULE_ICON_PAD_LEFT;
                let caption_start_x = icon_x + icon_slot_w + PROPORTIONAL_CAPSULE_ICON_GAP;

                let covering_span = row
                    .spans
                    .iter()
                    .find(|s| s.start_col <= object.start_col && s.end_col >= object.end_col);
                let tint = covering_span.and_then(|s| s.bg);
                let fg = covering_span.and_then(|s| s.fg);
                let mut caption_runs = Vec::new();
                let mut caption_width = 0.0_f64;
                if let Some((cap_start, cap_end)) =
                    caption_cols(&object.label, start, kind != CapsuleKind::File)
                {
                    let cap_range = cluster_range(clusters, cap_start, cap_end);
                    if !cap_range.is_empty() {
                        let start_byte = clusters[cap_range.start].byte as usize;
                        let last = &clusters[cap_range.end - 1];
                        let end_byte = (last.byte + last.len) as usize;
                        let mut cap_pen = caption_start_x * scale;
                        let mut dummy_clusters = Vec::new();
                        let mut temp = ShapedRow::default();
                        shape_run_proportional(
                            context,
                            font,
                            text,
                            &columns,
                            start_byte,
                            end_byte,
                            RunStyle::PLAIN,
                            &mut cap_pen,
                            &mut dummy_clusters,
                            &mut temp,
                        );
                        caption_width = (cap_pen / scale - caption_start_x).max(0.0);
                        caption_runs = temp.runs;
                    }
                }
                let cap_width = (PROPORTIONAL_CAPSULE_ICON_PAD_LEFT
                    + icon_slot_w
                    + PROPORTIONAL_CAPSULE_ICON_GAP
                    + caption_width
                    + PROPORTIONAL_CAPSULE_TRAILING_PAD)
                    .max(cw * 2.0);
                segments.push(ShapedSegment {
                    width_px: cap_width,
                    runs: Vec::new(),
                    decorations: Vec::new(),
                    capsules: vec![Capsule {
                        kind,
                        object_id: object.object_id,
                        start_col: object.start_col,
                        end_col: object.end_col,
                        x: 0.0,
                        width: cap_width,
                        icon_x,
                        icon_width: icon_slot_w,
                        tint,
                        fg,
                        caption_runs,
                        label: crate::assets::caption_for_label(&object.label),
                        accessibility_label: object.accessibility_label.clone(),
                    }],
                    visual_clusters: vec![VisualCluster {
                        start_col: start,
                        end_col: end,
                        x: 0.0,
                        width: cap_width,
                        rtl: row_rtl,
                    }],
                });
                while index < clusters.len() && clusters[index].col < end {
                    index += 1;
                }
            } else {
                index += 1;
            }
            continue;
        };
        let mut end = index + 1;
        while end < clusters.len() && style_of[end] == Some(style) {
            end += 1;
        }
        let start_byte = clusters[index].byte as usize;
        let end_byte = (clusters[end - 1].byte + clusters[end - 1].len) as usize;
        let mut seg_pen = 0.0_f64;
        let mut seg_clusters = Vec::new();
        let mut seg_shaped = ShapedRow::default();
        shape_run_proportional(
            context,
            font,
            text,
            &columns,
            start_byte,
            end_byte,
            style,
            &mut seg_pen,
            &mut seg_clusters,
            &mut seg_shaped,
        );
        let width = (seg_pen / scale).max(0.0);
        let mut seg_decorations = Vec::new();
        for (bit, kind) in [
            (attrs::UNDERLINE, DecorationKind::Underline),
            (attrs::CURL_UNDERLINE, DecorationKind::Curl),
            (attrs::STRIKETHROUGH, DecorationKind::Strike),
        ] {
            if style.attrs & bit != 0 && width > 0.0 {
                seg_decorations.push(Decoration {
                    kind,
                    x: 0.0,
                    width,
                    ink: style.ink,
                });
            }
        }
        segments.push(ShapedSegment {
            width_px: width,
            runs: seg_shaped.runs,
            decorations: seg_decorations,
            capsules: Vec::new(),
            visual_clusters: seg_clusters,
        });
        index = end;
    }

    if row_rtl {
        segments.reverse();
    }

    let mut visual_clusters: Vec<VisualCluster> = Vec::with_capacity(clusters.len());
    let mut pen_px = 0.0_f64;
    for mut seg in segments {
        let offset_px = pen_px;
        let offset_pango = (offset_px * scale).round() as i32;
        for run in &mut seg.runs {
            shift_run(run, offset_pango);
            shaped.runs.push(run.clone());
        }
        for mut dec in seg.decorations {
            dec.x += offset_px;
            shaped.decorations.push(dec);
        }
        for mut cap in seg.capsules {
            cap.x += offset_px;
            cap.icon_x += offset_px;
            for run in &mut cap.caption_runs {
                shift_run(run, offset_pango);
            }
            shaped.capsules.push(cap);
        }
        for mut vc in seg.visual_clusters {
            vc.x += offset_px;
            visual_clusters.push(vc);
        }
        pen_px += seg.width_px;
    }

    let width_px = pen_px.max(0.0);
    visual_clusters.sort_by(|a, b| a.x.total_cmp(&b.x));
    let mut by_col: Vec<(u32, usize)> = visual_clusters
        .iter()
        .enumerate()
        .map(|(idx, c)| (c.start_col, idx))
        .collect();
    by_col.sort_by_key(|&(col, _)| col);
    by_col.dedup_by_key(|entry| entry.0);
    shaped.row_rtl = row_rtl;
    shaped.width_px = width_px;
    shaped.visual_clusters = visual_clusters;
    shaped.by_col = by_col;

    for span in &row.spans {
        let Some(bg) = span.bg else { continue };
        let (start, end) = (u32::from(span.start_col), u32::from(span.end_col));
        let ranges = if capsule_ranges.is_empty() {
            vec![(start, end)]
        } else {
            subtract_ranges(start, end, &capsule_ranges)
        };
        for (bg_start, bg_end) in ranges {
            for (left, width) in shaped.x_ranges_for_cols(bg_start, bg_end, cw) {
                if width > 0.0 {
                    shaped.backgrounds.push((left, width, bg));
                }
            }
        }
    }
    shaped
}

/// OpenType features disabled in proportional composer layout so shaping matches per-character `WidthOracle.Proportional` advances exactly.
const PROPORTIONAL_FONT_FEATURES: &str = "liga=0,clig=0,dlig=0,kern=0";

/// Measures the proportional advance of `text` in logical pixels using the exact same `itemize` + `shape_full` path as [`shape_row_proportional`].
pub fn measure_proportional_advance_px(
    context: &pango::Context,
    font: &FontSpec,
    text: &str,
) -> f64 {
    if text.is_empty() {
        return 0.0;
    }
    let scale = f64::from(pango::SCALE);
    let attributes = pango::AttrList::new();
    attributes.insert(pango::AttrFontDesc::new(&font.description(false, false)));
    attributes.insert(pango::AttrFontFeatures::new(PROPORTIONAL_FONT_FEATURES));
    let items = pango::itemize(context, text, 0, text.len() as i32, &attributes, None);
    let mut total_pango: i64 = 0;
    for item in items {
        let offset = item.offset() as usize;
        let length = item.length() as usize;
        let mut glyphs = pango::GlyphString::new();
        pango::shape_full(
            &text[offset..offset + length],
            Some(text),
            item.analysis(),
            &mut glyphs,
        );
        for glyph in glyphs.glyph_info() {
            total_pango += i64::from(glyph.geometry().width());
        }
    }
    (total_pango as f64 / scale).max(0.0)
}

#[allow(clippy::too_many_arguments)]
fn shape_run_proportional(
    context: &pango::Context,
    font: &FontSpec,
    text: &str,
    columns: &RowColumns,
    start: usize,
    end: usize,
    style: RunStyle,
    pen_pango: &mut f64,
    visual_clusters: &mut Vec<VisualCluster>,
    shaped: &mut ShapedRow,
) {
    if start >= end {
        return;
    }
    let scale = f64::from(pango::SCALE);
    let attributes = pango::AttrList::new();
    attributes.insert(pango::AttrFontDesc::new(&font.description_for(
        style.font_id,
        style.bold,
        style.italic,
    )));
    // Disable ligatures and kerning so run shaping matches `measure_proportional_advance_px` and `WidthOracle.Proportional`.
    attributes.insert(pango::AttrFontFeatures::new(PROPORTIONAL_FONT_FEATURES));
    let items = pango::itemize(
        context,
        &text[start..end],
        0,
        (end - start) as i32,
        &attributes,
        None,
    );
    for item in items {
        let offset = start + item.offset() as usize;
        let length = item.length() as usize;
        let analysis = item.analysis();
        let is_rtl = analysis.level() & 1 == 1;
        let mut glyphs = pango::GlyphString::new();
        pango::shape_full(
            &text[offset..offset + length],
            Some(text),
            analysis,
            &mut glyphs,
        );
        let clusters: Vec<i32> = glyphs.log_clusters().to_vec();
        let mut starts = clusters.clone();
        starts.sort_unstable();
        starts.dedup();
        let infos = glyphs.glyph_info_mut();
        let mut i = 0;
        while i < infos.len() {
            let mut j = i + 1;
            while j < infos.len() && clusters[j] == clusters[i] {
                j += 1;
            }
            let cluster_start = offset + clusters[i] as usize;
            let next = starts
                .get(starts.partition_point(|s| *s <= clusters[i]))
                .map_or(offset + length, |s| offset + *s as usize);
            let first_col = columns.col_at_byte(cluster_start as u32);
            let end_col = columns.col_at_byte(next as u32).max(first_col);
            let cells = end_col - first_col;
            let zero_width = columns
                .cluster_at_byte(cluster_start as u32)
                .is_some_and(|c| c.width == 0 && c.byte as usize == cluster_start && cells == 0);
            let cluster_x = *pen_pango;
            let mut pen = 0i32;
            for glyph in &mut infos[i..j] {
                let geometry = glyph.geometry();
                let (width, x_offset) = (geometry.width(), geometry.x_offset());
                if zero_width {
                    glyph.set_glyph(GLYPH_EMPTY);
                    let geometry = glyph.geometry_mut();
                    geometry.set_x_offset(cluster_x.round() as i32);
                    geometry.set_width(0);
                } else {
                    let geometry = glyph.geometry_mut();
                    geometry.set_x_offset((cluster_x + f64::from(pen + x_offset)).round() as i32);
                    geometry.set_width(0);
                    pen += width;
                }
            }
            if !zero_width {
                let cluster_end = end_col.max(first_col + 1);
                visual_clusters.push(VisualCluster {
                    start_col: first_col,
                    end_col: cluster_end,
                    x: cluster_x / scale,
                    width: f64::from(pen) / scale,
                    rtl: is_rtl,
                });
                *pen_pango += f64::from(pen);
            }
            i = j;
        }
        shaped.runs.push(GlyphRun {
            font: analysis.font(),
            glyphs,
            ink: style.ink,
        });
    }
}

#[allow(clippy::too_many_arguments)]
fn shape_run(
    context: &pango::Context,
    font: &FontSpec,
    metrics: &CellMetrics,
    text: &str,
    columns: &RowColumns,
    start: usize,
    end: usize,
    style: RunStyle,
    shaped: &mut ShapedRow,
) {
    if start >= end {
        return;
    }
    let attributes = pango::AttrList::new();
    attributes.insert(pango::AttrFontDesc::new(&font.description_for(
        style.font_id,
        style.bold,
        style.italic,
    )));
    // The binding copies the text it itemizes, so it gets only this run: itemizing the run inside the whole row would copy the row once per run, which is quadratic in a long row with many spans.
    let items = pango::itemize(
        context,
        &text[start..end],
        0,
        (end - start) as i32,
        &attributes,
        None,
    );
    let cell = metrics.cell_w * f64::from(pango::SCALE);
    for item in items {
        let offset = start + item.offset() as usize;
        let length = item.length() as usize;
        let analysis = item.analysis();
        let mut glyphs = pango::GlyphString::new();
        pango::shape_full(
            &text[offset..offset + length],
            Some(text),
            analysis,
            &mut glyphs,
        );
        let clusters: Vec<i32> = glyphs.log_clusters().to_vec();
        let mut starts = clusters.clone();
        starts.sort_unstable();
        starts.dedup();
        let infos = glyphs.glyph_info_mut();
        let mut i = 0;
        while i < infos.len() {
            let mut j = i + 1;
            while j < infos.len() && clusters[j] == clusters[i] {
                j += 1;
            }
            let cluster_start = offset + clusters[i] as usize;
            let next = starts
                .get(starts.partition_point(|s| *s <= clusters[i]))
                .map_or(offset + length, |s| offset + *s as usize);
            let first_col = columns.col_at_byte(cluster_start as u32);
            let end_col = columns.col_at_byte(next as u32).max(first_col);
            let cells = end_col - first_col;
            let zero_width = columns
                .cluster_at_byte(cluster_start as u32)
                .is_some_and(|c| c.width == 0 && c.byte as usize == cluster_start && cells == 0);
            let advance: i32 = infos[i..j].iter().map(|g| g.geometry().width()).sum();
            let left =
                f64::from(first_col) * cell + (f64::from(cells) * cell - f64::from(advance)) / 2.0;
            let left = if cells == 0 {
                f64::from(first_col) * cell
            } else {
                left
            };
            let mut pen = 0i32;
            for glyph in &mut infos[i..j] {
                let geometry = glyph.geometry();
                let (width, x_offset) = (geometry.width(), geometry.x_offset());
                if zero_width {
                    glyph.set_glyph(GLYPH_EMPTY);
                }
                let geometry = glyph.geometry_mut();
                geometry.set_x_offset((left + f64::from(pen + x_offset)).round() as i32);
                geometry.set_width(0);
                pen += width;
            }
            i = j;
        }
        shaped.runs.push(GlyphRun {
            font: analysis.font(),
            glyphs,
            ink: style.ink,
        });
    }
}

/// Shapes a short string of columns-wide characters, such as a line number, starting at column 0.
pub fn shape_label(
    context: &pango::Context,
    font: &FontSpec,
    metrics: &CellMetrics,
    text: &str,
    bold: bool,
) -> ShapedRow {
    let span = SpanStyle {
        start_col: 0,
        end_col: u16::MAX,
        fg: None,
        bg: None,
        attrs: if bold { attrs::BOLD } else { 0 },
        font_weight: 0,
        font_id: 0,
    };
    let row = Row {
        row_id: 0,
        content_hash: 0,
        row_type: 0,
        text: text.into(),
        spans: vec![span],
        inline_objects: Vec::new(),
    };
    let mut shaped = shape_row(context, font, metrics, &row);
    // The caller picks the colour.
    for run in &mut shaped.runs {
        run.ink = Ink::Text;
    }
    shaped
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_image_or_paste_caption_sits_inside_its_brackets() {
        assert_eq!(caption_cols("󰋩 [Image 1]", 10, true), Some((13, 20)));
        assert_eq!(caption_cols("󰆏 [pasted 12 lines]", 0, true), Some((3, 18)));
        assert_eq!(caption_cols("󰆏 [pasted 1 line]", 0, true), Some((3, 16)));
        assert_eq!(caption_cols("plain", 0, true), None);
    }

    #[test]
    fn subtract_ranges_omits_capsule_span_backgrounds() {
        assert_eq!(subtract_ranges(0, 19, &[(0, 19)]), Vec::<(u32, u32)>::new());
        assert_eq!(subtract_ranges(0, 25, &[(4, 15)]), vec![(0, 4), (15, 25)]);
        assert_eq!(subtract_ranges(0, 10, &[]), vec![(0, 10)]);
    }

    #[test]
    fn capsule_kind_decodes_image_and_paste_and_skips_unknown() {
        assert_eq!(
            CapsuleKind::from_wire(INLINE_OBJECT_IMAGE),
            Some(CapsuleKind::Image)
        );
        assert_eq!(
            CapsuleKind::from_wire(INLINE_OBJECT_PASTE),
            Some(CapsuleKind::Paste)
        );
        assert_eq!(
            CapsuleKind::from_wire(INLINE_OBJECT_FILE),
            Some(CapsuleKind::File)
        );
        assert_eq!(
            caption_cols("󰈔  lib/minga/buffer/author.ex", 0, false),
            Some((3, 29))
        );
        assert_eq!(
            caption_cols("󰈔  app/pages/[id].tsx", 0, false),
            Some((3, 21))
        );
        assert_eq!(CapsuleKind::from_wire(0), None);
        assert_eq!(CapsuleKind::from_wire(99), None);
    }

    #[test]
    fn span_without_explicit_foreground_uses_theme_default_ink() {
        let unstyled = SpanStyle {
            start_col: 0,
            end_col: 14,
            fg: None,
            bg: None,
            attrs: 0,
            font_weight: 0,
            font_id: 0,
        };
        let styled = SpanStyle {
            fg: Some(Rgb(0xFF, 0x7A, 0xB2)),
            ..unstyled
        };
        assert_eq!(RunStyle::of(&unstyled).ink, Ink::Text);
        assert_eq!(RunStyle::of(&styled).ink, Ink::Rgb(Rgb(0xFF, 0x7A, 0xB2)));
    }

    #[test]
    fn proportional_visual_clusters_handle_ltr_rtl_floor_click_and_snap() {
        // Synthetic LTR stops: "i"(4), "i"(4), "W"(14), "W"(14), "漢"(18, 2 cols), "😀"(18, 2 cols)
        let visual_clusters = vec![
            VisualCluster {
                start_col: 0,
                end_col: 1,
                x: 0.0,
                width: 4.0,
                rtl: false,
            },
            VisualCluster {
                start_col: 1,
                end_col: 2,
                x: 4.0,
                width: 4.0,
                rtl: false,
            },
            VisualCluster {
                start_col: 2,
                end_col: 3,
                x: 8.0,
                width: 14.0,
                rtl: false,
            },
            VisualCluster {
                start_col: 3,
                end_col: 4,
                x: 22.0,
                width: 14.0,
                rtl: false,
            },
            VisualCluster {
                start_col: 4,
                end_col: 6,
                x: 36.0,
                width: 18.0,
                rtl: false,
            },
            VisualCluster {
                start_col: 6,
                end_col: 8,
                x: 54.0,
                width: 18.0,
                rtl: false,
            },
        ];
        let by_col = vec![(0, 0), (1, 1), (2, 2), (3, 3), (4, 4), (6, 5)];
        let row = ShapedRow {
            width_cols: 8,
            proportional: true,
            width_px: 72.0,
            visual_clusters,
            by_col,
            ..ShapedRow::default()
        };
        assert!(row.is_proportional());
        assert_eq!(row.x_at_col(0, 10.0), 0.0);
        assert_eq!(row.x_at_col(2, 10.0), 8.0);
        assert_eq!(row.x_at_col(4, 10.0), 36.0);
        // Column inside a 2-col wide glyph snaps to its leading edge.
        assert_eq!(row.x_at_col(5, 10.0), 36.0);
        assert_eq!(row.x_at_col(8, 10.0), 72.0);
        assert_eq!(row.x_at_col(9, 10.0), 82.0);

        // Block caret spans follow exact character widths.
        assert_eq!(row.caret_span_at_col(0, 10.0), (0.0, 4.0));
        assert_eq!(row.caret_span_at_col(2, 10.0), (8.0, 14.0));
        assert_eq!(row.caret_span_at_col(4, 10.0), (36.0, 18.0));
        assert_eq!(row.caret_span_at_col(8, 10.0), (72.0, 10.0));

        // Normal/Visual click targets the glyph UNDER the pointer (3/4 across col 2 'W' stays col 2).
        assert_eq!(row.col_at_x(-3.0, 10.0), 0);
        assert_eq!(row.col_at_x(8.0 + 14.0 * 0.75, 10.0), 2);
        assert_eq!(row.col_at_x(44.9, 10.0), 4);
        assert_eq!(row.col_at_x(53.9, 10.0), 4);
        assert_eq!(row.col_at_x(90.0, 10.0), 8);

        // Insertion/drop-caret snapping uses nearest boundary (3/4 across col 2 'W' snaps to col 3).
        assert_eq!(row.snap_col_at_x(8.0 + 14.0 * 0.75, 10.0), 3);
        assert_eq!(row.snap_col_at_x(44.9, 10.0), 4);
        assert_eq!(row.snap_col_at_x(45.1, 10.0), 6);

        // RTL row ("שלום" in visual order: col 3 leftmost, col 0 rightmost).
        let rtl_visual = vec![
            VisualCluster {
                start_col: 3,
                end_col: 4,
                x: 0.0,
                width: 9.0,
                rtl: true,
            },
            VisualCluster {
                start_col: 2,
                end_col: 3,
                x: 9.0,
                width: 6.0,
                rtl: true,
            },
            VisualCluster {
                start_col: 1,
                end_col: 2,
                x: 15.0,
                width: 8.0,
                rtl: true,
            },
            VisualCluster {
                start_col: 0,
                end_col: 1,
                x: 23.0,
                width: 10.0,
                rtl: true,
            },
        ];
        let rtl_by_col = vec![(0, 3), (1, 2), (2, 1), (3, 0)];
        let rtl = ShapedRow {
            width_cols: 4,
            proportional: true,
            row_rtl: true,
            width_px: 33.0,
            visual_clusters: rtl_visual,
            by_col: rtl_by_col,
            ..ShapedRow::default()
        };
        assert_eq!(rtl.x_at_col(0, 10.0), 23.0);
        assert_eq!(rtl.x_at_col(1, 10.0), 15.0);
        assert_eq!(rtl.x_at_col(2, 10.0), 9.0);
        assert_eq!(rtl.x_at_col(3, 10.0), 0.0);
        assert_eq!(rtl.insertion_x_at_col(0, 10.0), 33.0);
        assert_eq!(rtl.insertion_x_at_col(1, 10.0), 23.0);
        assert_eq!(rtl.insertion_x_at_col(2, 10.0), 15.0);
        assert_eq!(rtl.insertion_x_at_col(3, 10.0), 9.0);
        assert_eq!(rtl.insertion_x_at_col(4, 10.0), 0.0);
        assert_eq!(rtl.snap_col_at_x(0.0, 10.0), 4);
        assert_eq!(rtl.snap_col_at_x(2.0, 10.0), 4);
        assert_eq!(rtl.snap_col_at_x(7.0, 10.0), 3);
        assert_eq!(rtl.snap_col_at_x(33.0, 10.0), 0);
        assert_eq!(rtl.col_at_x(2.0, 10.0), 3);
        assert_eq!(rtl.col_at_x(12.0, 10.0), 2);
        assert_eq!(rtl.col_at_x(19.0, 10.0), 1);
        assert_eq!(rtl.col_at_x(28.0, 10.0), 0);
        assert_eq!(rtl.x_ranges_for_cols(0, 2, 10.0), vec![(15.0, 18.0)]);

        // Mixed LTR+RTL row ("abc שלום", LTR base dir):
        // "abc " at [0, 26), "שלום" at [26, 58) with visual order ם(7),ו(6),ל(5),ש(4).
        let mixed_visual = vec![
            VisualCluster {
                start_col: 0,
                end_col: 1,
                x: 0.0,
                width: 7.0,
                rtl: false,
            },
            VisualCluster {
                start_col: 1,
                end_col: 2,
                x: 7.0,
                width: 7.0,
                rtl: false,
            },
            VisualCluster {
                start_col: 2,
                end_col: 3,
                x: 14.0,
                width: 7.0,
                rtl: false,
            },
            VisualCluster {
                start_col: 3,
                end_col: 4,
                x: 21.0,
                width: 5.0,
                rtl: false,
            },
            VisualCluster {
                start_col: 7,
                end_col: 8,
                x: 26.0,
                width: 8.0,
                rtl: true,
            },
            VisualCluster {
                start_col: 6,
                end_col: 7,
                x: 34.0,
                width: 6.0,
                rtl: true,
            },
            VisualCluster {
                start_col: 5,
                end_col: 6,
                x: 40.0,
                width: 8.0,
                rtl: true,
            },
            VisualCluster {
                start_col: 4,
                end_col: 5,
                x: 48.0,
                width: 10.0,
                rtl: true,
            },
        ];
        let mixed_by_col = vec![
            (0, 0),
            (1, 1),
            (2, 2),
            (3, 3),
            (4, 7),
            (5, 6),
            (6, 5),
            (7, 4),
        ];
        let mixed = ShapedRow {
            width_cols: 8,
            proportional: true,
            row_rtl: false,
            width_px: 58.0,
            visual_clusters: mixed_visual,
            by_col: mixed_by_col,
            ..ShapedRow::default()
        };
        // Seam between "abc " and "שלום" is col 4 at x=26; paragraph end is col 8 at x=58.
        assert_eq!(mixed.insertion_x_at_col(4, 10.0), 26.0);
        assert_eq!(mixed.insertion_x_at_col(8, 10.0), 58.0);
        assert_eq!(mixed.snap_col_at_x(26.0, 10.0), 4);
        assert_eq!(mixed.snap_col_at_x(58.0, 10.0), 8);

        // Mixed LTR+RTL+LTR row ("abc שלום xyz", LTR base dir): both seams around Hebrew are distinct and reachable.
        let mut tri_visual = mixed.visual_clusters.clone();
        tri_visual.extend([
            VisualCluster {
                start_col: 8,
                end_col: 9,
                x: 58.0,
                width: 5.0,
                rtl: false,
            },
            VisualCluster {
                start_col: 9,
                end_col: 10,
                x: 63.0,
                width: 7.0,
                rtl: false,
            },
            VisualCluster {
                start_col: 10,
                end_col: 11,
                x: 70.0,
                width: 7.0,
                rtl: false,
            },
            VisualCluster {
                start_col: 11,
                end_col: 12,
                x: 77.0,
                width: 7.0,
                rtl: false,
            },
        ]);
        let mut tri_by_col = mixed.by_col.clone();
        tri_by_col.extend([(8, 8), (9, 9), (10, 10), (11, 11)]);
        let tri = ShapedRow {
            width_cols: 12,
            proportional: true,
            row_rtl: false,
            width_px: 84.0,
            visual_clusters: tri_visual,
            by_col: tri_by_col,
            ..ShapedRow::default()
        };
        assert_eq!(tri.insertion_x_at_col(4, 10.0), 26.0);
        assert_eq!(tri.insertion_x_at_col(8, 10.0), 58.0);
        assert_eq!(tri.snap_col_at_x(26.0, 10.0), 4);
        assert_eq!(tri.snap_col_at_x(58.0, 10.0), 8);
        assert_eq!(tri.snap_col_at_x(63.0, 10.0), 9);

        // Monospaced row stays on the fixed cell grid.
        let mono = ShapedRow {
            width_cols: 4,
            ..ShapedRow::default()
        };
        assert!(!mono.is_proportional());
        assert_eq!(mono.x_at_col(2, 8.0), 16.0);
        assert_eq!(mono.col_at_x(15.0, 8.0), 1);
        assert_eq!(mono.snap_col_at_x(15.0, 8.0), 2);
    }
}
