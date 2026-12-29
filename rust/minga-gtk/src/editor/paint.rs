//! Render nodes: a shaped row in a theme, and the shapes the widget draws over rows.

use gtk::{gdk, graphene, gsk, prelude::*};
use gtk4 as gtk;

use super::text::{Capsule, CellMetrics, DecorationKind, Ink, ShapedRow};
use super::theme::{EditorTheme, mix};
use crate::style::Rgb;

/// An inline object's capsule is 0.875 of a text line tall (`inlineObjectHeightRatio`, `macos/Sources/Renderer/CoreTextMetalRenderer+InlineObjects.swift`).
pub const CAPSULE_HEIGHT_RATIO: f64 = 0.875;
/// The resting capsule tint: the muted role mixed 30% over the background (`foldCapsuleRestMix`, `CoreTextMetalRenderer+Gutter.swift`).
const CAPSULE_REST_MIX: f32 = 0.30;
/// A hovered capsule mixes the same muted role at 48% over the background (`foldCapsuleHoverMix`, `CoreTextMetalRenderer+Gutter.swift`).
const CAPSULE_HOVER_MIX: f32 = 0.48;

/// Visual state of an inline object capsule (image marker or collapsed paste).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CapsuleState {
    Rest,
    Hover,
    Selected,
    Cursor,
}

/// The hovered fill of a capsule: `fill` carried further from `surface` at 48% instead of 30% (`foldCapsuleHoverFill`, `CoreTextMetalRenderer+Gutter.swift`).
pub fn capsule_hover_fill(fill: Rgb, surface: Rgb) -> Rgb {
    let factor = CAPSULE_HOVER_MIX / CAPSULE_REST_MIX;
    let channel = |f: u8, s: u8| {
        (f32::from(s) + (f32::from(f) - f32::from(s)) * factor)
            .round()
            .clamp(0.0, 255.0) as u8
    };
    Rgb(
        channel(fill.0, surface.0),
        channel(fill.1, surface.1),
        channel(fill.2, surface.2),
    )
}

/// Resolves `(fill, icon_ink, label_ink)` for a capsule in `state`.
pub fn capsule_colors(
    tint: Option<Rgb>,
    label_fg: Option<Rgb>,
    state: CapsuleState,
    theme: &EditorTheme,
) -> (Rgb, Rgb, Rgb) {
    let rest_tint = tint.unwrap_or_else(|| mix(theme.background, theme.gutter, CAPSULE_REST_MIX));
    let label = label_fg.unwrap_or(theme.foreground);
    match state {
        CapsuleState::Cursor => (theme.caret, theme.background, theme.background),
        CapsuleState::Selected => (theme.selection, label, label),
        CapsuleState::Hover => (
            capsule_hover_fill(rest_tint, theme.background),
            label,
            label,
        ),
        CapsuleState::Rest => (rest_tint, theme.gutter, label),
    }
}

/// Vertical `(y_offset, height)` of a capsule within one row of `metrics`.
pub fn capsule_vertical_bounds(metrics: &CellMetrics) -> (f64, f64) {
    let height = (metrics.cell_h * CAPSULE_HEIGHT_RATIO).round();
    let y = ((metrics.pitch - height) / 2.0).round();
    (y, height)
}

/// What draws inside the 2-cell icon slot of an inline object capsule.
pub enum CapsuleIcon<'a> {
    /// A symbolic desktop icon (`image-x-generic-symbolic` or `edit-paste-symbolic`).
    Symbolic(&'a gtk::IconPaintable, f64),
    /// A decoded centre-cropped square thumbnail texture clipped to `Radius.sm` (4 px).
    Thumbnail(&'a gdk::Texture),
    /// The hover remove `×` glyph (with a circular backdrop when `armed` under the pointer).
    Remove { armed: bool },
}

/// Draws one inline object capsule (pill, 2-cell icon slot, and caption glyphs) at row origin `(0, row_y)`.
#[allow(clippy::too_many_arguments)]
pub fn draw_capsule(
    snapshot: &gtk::Snapshot,
    capsule: &Capsule,
    state: CapsuleState,
    theme: &EditorTheme,
    metrics: &CellMetrics,
    row_y: f64,
    icon: CapsuleIcon<'_>,
    opacity: f32,
) {
    let pushed_opacity = opacity < 0.999;
    if pushed_opacity {
        snapshot.push_opacity(f64::from(opacity.clamp(0.0, 1.0)));
    }
    let (fill, icon_ink, label_ink) = capsule_colors(capsule.tint, capsule.fg, state, theme);
    let (y_off, height) = capsule_vertical_bounds(metrics);
    rounded_fill(
        snapshot,
        capsule.x,
        row_y + y_off,
        capsule.width,
        height,
        height / 2.0,
        fill,
        1.0,
    );
    let slot_x = capsule.x + metrics.cell_w;
    let slot_w = 2.0 * metrics.cell_w;
    match icon {
        CapsuleIcon::Symbolic(paintable, icon_size) => {
            snapshot.save();
            snapshot.translate(&graphene::Point::new(
                (slot_x + (slot_w - icon_size) / 2.0) as f32,
                (row_y + (metrics.pitch - icon_size) / 2.0) as f32,
            ));
            paintable.snapshot_symbolic(snapshot, icon_size, icon_size, &[rgba(icon_ink)]);
            snapshot.restore();
        }
        CapsuleIcon::Thumbnail(texture) => {
            // Square thumbnail inside the 2-cell icon slot with breathing room before the label, corner Radius.sm (4 px).
            let thumb_size = (height - 3.0).clamp(1.0, (slot_w - 3.0).max(1.0));
            let tx = slot_x + (slot_w - thumb_size) / 2.0;
            let ty = row_y + (metrics.pitch - thumb_size) / 2.0;
            let radius = 4.0_f64.min(thumb_size / 2.0) as f32;
            let corner = graphene::Size::new(radius, radius);
            let bounds = rect(tx, ty, thumb_size, thumb_size);
            let clip = gsk::RoundedRect::new(bounds, corner, corner, corner, corner);
            snapshot.push_rounded_clip(&clip);
            snapshot.append_texture(texture, &bounds);
            snapshot.pop();
        }
        CapsuleIcon::Remove { armed } => {
            let circle_size = (height - 2.0).clamp(8.0, 12.0);
            let cx = slot_x + slot_w / 2.0;
            let cy = row_y + metrics.pitch / 2.0;
            if armed {
                rounded_fill(
                    snapshot,
                    cx - circle_size / 2.0,
                    cy - circle_size / 2.0,
                    circle_size,
                    circle_size,
                    circle_size / 2.0,
                    theme.background,
                    1.0,
                );
            }
            let arm = (circle_size * 0.28).max(2.5) as f32;
            let builder = gsk::PathBuilder::new();
            builder.move_to(cx as f32 - arm, cy as f32 - arm);
            builder.line_to(cx as f32 + arm, cy as f32 + arm);
            builder.move_to(cx as f32 + arm, cy as f32 - arm);
            builder.line_to(cx as f32 - arm, cy as f32 + arm);
            let stroke = gsk::Stroke::new(1.5);
            stroke.set_line_cap(gsk::LineCap::Round);
            snapshot.append_stroke(&builder.to_path(), &stroke, &rgba(icon_ink));
        }
    }

    let baseline = graphene::Point::new(0.0, (row_y + metrics.baseline) as f32);
    for run in &capsule.caption_runs {
        if let Some(node) = gsk::TextNode::new(&run.font, &run.glyphs, &rgba(label_ink), &baseline)
        {
            snapshot.append_node(&node);
        }
    }
    if pushed_opacity {
        snapshot.pop();
    }
}

/// Draws the 2 pt focus-role drop landing caret across a row height.
pub fn draw_drop_caret(snapshot: &gtk::Snapshot, x: f64, y: f64, height: f64, color: Rgb) {
    snapshot.append_color(&rgba(color), &rect(x - 1.0, y, 2.0, height));
}

pub fn rgba(rgb: Rgb) -> gdk::RGBA {
    rgba_alpha(rgb, 1.0)
}

pub fn rgba_alpha(rgb: Rgb, alpha: f32) -> gdk::RGBA {
    gdk::RGBA::new(
        f32::from(rgb.0) / 255.0,
        f32::from(rgb.1) / 255.0,
        f32::from(rgb.2) / 255.0,
        alpha,
    )
}

pub fn rect(x: f64, y: f64, w: f64, h: f64) -> graphene::Rect {
    graphene::Rect::new(x as f32, y as f32, w as f32, h as f32)
}

fn ink(ink: Ink, text: Rgb) -> Rgb {
    match ink {
        Ink::Text => text,
        Ink::Rgb(rgb) => rgb,
    }
}

/// One row's node in `theme`: span backgrounds, glyphs and decorations, with the row's top-left at the origin. `text` is the colour of text no span colours. Inline object capsules are drawn live over rows so cursor, Visual selection and hover states recolour without rebuilding row nodes.
pub fn row_node(
    shaped: &ShapedRow,
    _theme: &EditorTheme,
    metrics: &CellMetrics,
    text: Rgb,
) -> Option<gsk::RenderNode> {
    let snapshot = gtk::Snapshot::new();
    for &(x, w, bg) in &shaped.backgrounds {
        snapshot.append_color(&rgba(bg), &rect(x, 0.0, w, metrics.pitch));
    }
    let baseline = graphene::Point::new(0.0, metrics.baseline as f32);
    for run in &shaped.runs {
        if let Some(node) =
            gsk::TextNode::new(&run.font, &run.glyphs, &rgba(ink(run.ink, text)), &baseline)
        {
            snapshot.append_node(&node);
        }
    }
    for decoration in &shaped.decorations {
        let color = ink(decoration.ink, text);
        match decoration.kind {
            DecorationKind::Underline => snapshot.append_color(
                &rgba(color),
                &rect(
                    decoration.x,
                    metrics.underline_y,
                    decoration.width,
                    metrics.underline_thickness,
                ),
            ),
            DecorationKind::Strike => snapshot.append_color(
                &rgba(color),
                &rect(
                    decoration.x,
                    metrics.strike_y,
                    decoration.width,
                    metrics.strike_thickness,
                ),
            ),
            DecorationKind::Curl => wavy_line(
                &snapshot,
                decoration.x,
                metrics.underline_y + 1.0,
                decoration.width,
                color,
            ),
        }
    }
    snapshot.to_node()
}

/// A filled rounded rectangle.
#[allow(clippy::too_many_arguments)]
pub fn rounded_fill(
    snapshot: &gtk::Snapshot,
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    radius: f64,
    color: Rgb,
    alpha: f32,
) {
    let radius = radius.min(w / 2.0).min(h / 2.0) as f32;
    let corner = graphene::Size::new(radius, radius);
    let shape = gsk::RoundedRect::new(rect(x, y, w, h), corner, corner, corner, corner);
    snapshot.push_rounded_clip(&shape);
    snapshot.append_color(&rgba_alpha(color, alpha), &rect(x, y, w, h));
    snapshot.pop();
}

/// A one-pixel outline just inside a rectangle: the hollow caret.
pub fn outline(snapshot: &gtk::Snapshot, x: f64, y: f64, w: f64, h: f64, color: Rgb) {
    let shape = gsk::RoundedRect::from_rect(rect(x, y, w, h), 0.0);
    let c = rgba(color);
    snapshot.append_border(&shape, &[1.0; 4], &[c, c, c, c]);
}

/// The wavy underline of a diagnostic or a curl-underlined span, from `x` for `width`, with its middle at `y`.
pub fn wavy_line(snapshot: &gtk::Snapshot, x: f64, y: f64, width: f64, color: Rgb) {
    const HALF_PERIOD: f64 = 2.0;
    const AMPLITUDE: f64 = 1.0;
    if width <= 0.0 {
        return;
    }
    let builder = gsk::PathBuilder::new();
    builder.move_to(x as f32, y as f32);
    let mut at = x;
    let mut up = true;
    while at < x + width {
        let next = (at + HALF_PERIOD).min(x + width);
        let peak = if up { y - AMPLITUDE } else { y + AMPLITUDE };
        builder.quad_to(
            ((at + next) / 2.0) as f32,
            peak as f32,
            next as f32,
            y as f32,
        );
        at = next;
        up = !up;
    }
    let stroke = gsk::Stroke::new(1.0);
    snapshot.append_stroke(&builder.to_path(), &stroke, &rgba(color));
}

/// Which drawing of the twist mark a line gets (`TwistVariant`, `macos/Packages/MingaProtocol/Sources/MingaProtocol/DesignTokens.generated.swift`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Twist {
    /// The region's first line: the strands cross. `single` when the region is one line, so the strands end early.
    Head {
        single: bool,
    },
    Body,
    Last,
    /// Minga's text the user kept: one thin strand.
    Kept,
    /// The user's own change: one strand, 15% of the mark's width (`renderGutterTwist`, `CoreTextMetalRenderer+Gutter.swift`).
    You,
}

/// The twist's colours: the light strand, the shade strand, and the code background the head knocks out between them.
#[derive(Clone, Copy, Debug)]
pub struct TwistInk {
    pub strand: Rgb,
    pub shade: Rgb,
    pub background: Rgb,
}

/// The twist's width in points (`markWidth`, 10 points).
pub const TWIST_WIDTH: f64 = 10.0;

/// Draws a twist mark in the box at `x`, `y`, `TWIST_WIDTH` wide and `height` tall. The paths are the design asset's, drawn in its 10 by 26 box scaled to the row, as macOS rasterizes the SVG to the line height.
pub fn twist(snapshot: &gtk::Snapshot, twist: Twist, ink: TwistInk, x: f64, y: f64, height: f64) {
    if let Twist::You = twist {
        let w = (TWIST_WIDTH * 0.15).max(1.0);
        snapshot.append_color(
            &rgba(ink.strand),
            &rect(x + (TWIST_WIDTH - w) / 2.0, y, w, height),
        );
        return;
    }
    snapshot.save();
    snapshot.translate(&graphene::Point::new(x as f32, y as f32));
    snapshot.scale((TWIST_WIDTH / 10.0) as f32, (height / 26.0) as f32);
    let line = |points: &[(f32, f32)]| {
        let builder = gsk::PathBuilder::new();
        builder.move_to(points[0].0, points[0].1);
        for p in &points[1..] {
            builder.line_to(p.0, p.1);
        }
        builder.to_path()
    };
    let stroke = |width: f32, round: bool| {
        let stroke = gsk::Stroke::new(width);
        if round {
            stroke.set_line_cap(gsk::LineCap::Round);
        }
        stroke
    };
    match twist {
        Twist::Head { single } => {
            let end = if single { 21.0 } else { 26.0 };
            let crossing = |from: f32, to: f32| {
                let builder = gsk::PathBuilder::new();
                builder.move_to(from, 5.0);
                builder.cubic_to(from, 11.0, to, 11.0, to, 17.0);
                builder.line_to(to, end);
                builder.to_path()
            };
            snapshot.append_stroke(&crossing(7.0, 3.0), &stroke(2.6, true), &rgba(ink.shade));
            snapshot.append_stroke(
                &crossing(3.0, 7.0),
                &stroke(5.0, true),
                &rgba(ink.background),
            );
            snapshot.append_stroke(&crossing(3.0, 7.0), &stroke(2.6, true), &rgba(ink.strand));
        }
        Twist::Body => {
            snapshot.append_stroke(
                &line(&[(3.0, 0.0), (3.0, 26.0)]),
                &stroke(2.6, false),
                &rgba(ink.shade),
            );
            snapshot.append_stroke(
                &line(&[(7.0, 0.0), (7.0, 26.0)]),
                &stroke(2.6, false),
                &rgba(ink.strand),
            );
        }
        Twist::Last => {
            snapshot.append_stroke(
                &line(&[(3.0, 0.0), (3.0, 19.0)]),
                &stroke(2.6, true),
                &rgba(ink.shade),
            );
            snapshot.append_stroke(
                &line(&[(7.0, 0.0), (7.0, 19.0)]),
                &stroke(2.6, true),
                &rgba(ink.strand),
            );
        }
        Twist::Kept => {
            snapshot.append_stroke(
                &line(&[(5.0, 0.0), (5.0, 26.0)]),
                &stroke(1.5, false),
                &rgba(ink.strand),
            );
        }
        Twist::You => {}
    }
    snapshot.restore();
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::style::bundled_themes;

    #[test]
    fn capsule_hover_fill_matches_frappe_board_step() {
        let surface = Rgb(0x30, 0x34, 0x46);
        let rest = Rgb(0x4E, 0x53, 0x69);
        assert_eq!(capsule_hover_fill(rest, surface), Rgb(0x60, 0x66, 0x7E));
    }

    #[test]
    fn capsule_colors_switch_fill_and_ink_for_rest_hover_selection_and_cursor() {
        let roles = bundled_themes().unwrap().remove(1).roles;
        let theme = EditorTheme::from_roles(&roles);
        let tint = Some(Rgb(0x4E, 0x53, 0x69));
        let fg = Some(Rgb(0xC6, 0xD0, 0xF5));

        assert_eq!(
            capsule_colors(tint, fg, CapsuleState::Rest, &theme),
            (Rgb(0x4E, 0x53, 0x69), theme.gutter, Rgb(0xC6, 0xD0, 0xF5))
        );
        assert_eq!(
            capsule_colors(tint, fg, CapsuleState::Hover, &theme),
            (
                capsule_hover_fill(Rgb(0x4E, 0x53, 0x69), theme.background),
                Rgb(0xC6, 0xD0, 0xF5),
                Rgb(0xC6, 0xD0, 0xF5),
            )
        );
        assert_eq!(
            capsule_colors(tint, fg, CapsuleState::Selected, &theme),
            (
                theme.selection,
                Rgb(0xC6, 0xD0, 0xF5),
                Rgb(0xC6, 0xD0, 0xF5)
            )
        );
        assert_eq!(
            capsule_colors(tint, fg, CapsuleState::Cursor, &theme),
            (theme.caret, theme.background, theme.background)
        );
    }
}
