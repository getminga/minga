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

/// An inline object's capsule over its columns.
#[derive(Clone, Debug)]
pub struct Capsule {
    pub kind: CapsuleKind,
    pub object_id: u32,
    pub start_col: u16,
    pub end_col: u16,
    pub x: f64,
    pub width: f64,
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

/// One row ready to draw in any theme.
#[derive(Clone, Debug, Default)]
pub struct ShapedRow {
    pub backgrounds: Vec<(f64, f64, Rgb)>,
    pub capsules: Vec<Capsule>,
    pub runs: Vec<GlyphRun>,
    pub decorations: Vec<Decoration>,
    /// The row's text width in columns.
    pub width_cols: u32,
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
        shaped.capsules.push(Capsule {
            kind,
            object_id: object.object_id,
            start_col: object.start_col,
            end_col: object.end_col,
            x: f64::from(start) * cw,
            width: f64::from(end - start) * cw,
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
}
