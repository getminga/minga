//! The editor surface prototype: one custom widget that draws rows with Pango in `snapshot()`, with each row's render node cached by row id, content hash and scale.
//!
//! Each frame places cached row nodes under a translation for the local scroll offset, then draws the cursor, a selection and diagnostic underlines as separate nodes over the text, so moving them never redraws a row.

use std::cell::RefCell;
use std::collections::HashMap;
use std::sync::Arc;
use std::time::Instant;

use gtk::glib;
use gtk::graphene;
use gtk::gsk;
use gtk::pango;
use gtk::prelude::*;
use gtk::subclass::prelude::*;

use crate::wire::Row;

const BACKGROUND: u32 = 0x30_34_46;
const FOREGROUND: u32 = 0xC6_D0_F5;
const SELECTION: u32 = 0x62_68_80;
const CURSOR: u32 = 0xF2_D5_CF;
const DIAGNOSTIC: u32 = 0xE7_82_84;
const FONT: &str = "Cascadia Mono 13px";
/// Rows kept in the cache beyond those on screen; least recently drawn go first.
const CACHE_CAPACITY: usize = 4_096;

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
struct CacheKey {
    row_id: u64,
    content_hash: u32,
    scale_milli: u32,
}

struct CachedRow {
    node: gsk::RenderNode,
    last_frame: u64,
}

/// What one snapshot cost and how the cache served it.
#[derive(Clone, Copy, Debug, Default)]
pub struct SnapshotSample {
    pub micros: f64,
    pub rows_drawn: u32,
    pub cache_misses: u32,
}

pub struct SurfaceState {
    rows: imbl::Vector<Arc<Row>>,
    offset: f64,
    line_height: f64,
    cell_width: f64,
    font: pango::FontDescription,
    cache: HashMap<CacheKey, CachedRow>,
    frame: u64,
    samples: Vec<SnapshotSample>,
    /// A control run: draw only the background, so the frame cost is GTK's and the compositor's alone.
    blank: bool,
}

impl SurfaceState {
    pub fn new(rows: imbl::Vector<Arc<Row>>) -> Self {
        Self {
            rows,
            offset: 0.0,
            line_height: 0.0,
            cell_width: 0.0,
            font: pango::FontDescription::from_string(FONT),
            cache: HashMap::new(),
            frame: 0,
            samples: Vec::new(),
            blank: std::env::var_os("MINGA_BENCH_BLANK").is_some(),
        }
    }
}

mod imp {
    use super::*;

    #[derive(Default)]
    pub struct EditorSurface {
        pub state: RefCell<Option<SurfaceState>>,
    }

    #[glib::object_subclass]
    impl ObjectSubclass for EditorSurface {
        const NAME: &'static str = "MingaBenchEditorSurface";
        type Type = super::EditorSurface;
        type ParentType = gtk::Widget;
    }

    impl ObjectImpl for EditorSurface {}

    impl WidgetImpl for EditorSurface {
        fn snapshot(&self, snapshot: &gtk::Snapshot) {
            let widget = self.obj();
            let mut state = self.state.borrow_mut();
            if let Some(state) = state.as_mut() {
                draw(&widget, state, snapshot);
            }
        }
    }
}

glib::wrapper! {
    pub struct EditorSurface(ObjectSubclass<imp::EditorSurface>)
        @extends gtk::Widget,
        @implements gtk::Accessible, gtk::Buildable, gtk::ConstraintTarget;
}

impl EditorSurface {
    pub fn new(rows: imbl::Vector<Arc<Row>>) -> Self {
        let surface: Self = glib::Object::new();
        surface.imp().state.replace(Some(SurfaceState::new(rows)));
        surface.set_hexpand(true);
        surface.set_vexpand(true);
        surface
    }

    /// Sets the local scroll offset in logical pixels and asks for a frame.
    pub fn set_offset(&self, offset: f64) {
        if let Some(state) = self.imp().state.borrow_mut().as_mut() {
            let max = (state.rows.len() as f64 * state.line_height - self.height() as f64).max(0.0);
            state.offset = offset.clamp(0.0, max);
        }
        self.queue_draw();
    }

    pub fn line_height(&self) -> f64 {
        self.imp()
            .state
            .borrow()
            .as_ref()
            .map_or(0.0, |state| state.line_height)
    }

    pub fn row_count(&self) -> usize {
        self.imp()
            .state
            .borrow()
            .as_ref()
            .map_or(0, |state| state.rows.len())
    }

    /// Takes the snapshot samples recorded since the last call.
    pub fn take_samples(&self) -> Vec<SnapshotSample> {
        self.imp()
            .state
            .borrow_mut()
            .as_mut()
            .map(|state| std::mem::take(&mut state.samples))
            .unwrap_or_default()
    }

    /// Measures the font once the widget has a Pango context.
    pub fn measure_font(&self) {
        let context = self.pango_context();
        if let Some(state) = self.imp().state.borrow_mut().as_mut() {
            let metrics = context.metrics(Some(&state.font), None);
            state.cell_width = metrics.approximate_char_width() as f64 / pango::SCALE as f64;
            state.line_height =
                ((metrics.ascent() + metrics.descent()) as f64 / pango::SCALE as f64 * 1.2).ceil();
        }
    }
}

fn draw(widget: &EditorSurface, state: &mut SurfaceState, snapshot: &gtk::Snapshot) {
    let started = Instant::now();
    if state.line_height == 0.0 {
        return;
    }
    state.frame += 1;
    let width = widget.width() as f32;
    let height = widget.height() as f64;
    let scale = widget
        .native()
        .and_then(|native| native.surface())
        .map_or(1.0, |surface| surface.scale());
    let scale_milli = (scale * 1000.0).round() as u32;

    snapshot.append_color(
        &rgba(BACKGROUND),
        &graphene::Rect::new(0.0, 0.0, width, height as f32),
    );

    let first = (state.offset / state.line_height).floor() as usize;
    let visible = (height / state.line_height).ceil() as usize + 1;
    let last = if state.blank {
        first
    } else {
        (first + visible).min(state.rows.len())
    };
    let top = first as f64 * state.line_height - state.offset;
    let mut misses = 0;

    snapshot.save();
    snapshot.translate(&graphene::Point::new(0.0, top as f32));
    for (slot, index) in (first..last).enumerate() {
        let row = state.rows[index].clone();
        let key = CacheKey {
            row_id: row.row_id,
            content_hash: row.content_hash,
            scale_milli,
        };
        let frame = state.frame;
        let node = match state.cache.get_mut(&key) {
            Some(cached) => {
                cached.last_frame = frame;
                cached.node.clone()
            }
            None => {
                misses += 1;
                let node = row_node(widget, state, &row);
                state.cache.insert(
                    key,
                    CachedRow {
                        node: node.clone(),
                        last_frame: frame,
                    },
                );
                node
            }
        };
        snapshot.save();
        snapshot.translate(&graphene::Point::new(
            0.0,
            (slot as f64 * state.line_height) as f32,
        ));
        snapshot.append_node(&node);
        snapshot.restore();
    }
    snapshot.restore();

    // Overlays: separate nodes over the text, so they never cause a row to be rebuilt.
    let row_top = |index: usize| (index as f64 * state.line_height - state.offset) as f32;
    let selection_row = first + 3;
    for index in selection_row..(selection_row + 4).min(last) {
        let rect = graphene::Rect::new(
            4.0 * state.cell_width as f32,
            row_top(index),
            30.0 * state.cell_width as f32,
            state.line_height as f32,
        );
        snapshot.append_color(&rgba_alpha(SELECTION, 0.45), &rect);
    }
    let cursor_row = first + visible / 2;
    if cursor_row < last {
        let rect = graphene::Rect::new(
            12.0 * state.cell_width as f32,
            row_top(cursor_row),
            state.cell_width as f32,
            state.line_height as f32,
        );
        snapshot.append_color(&rgba(CURSOR), &rect);
    }
    for index in (first..last).filter(|index| index % 7 == 0) {
        let y = row_top(index) + state.line_height as f32 - 2.0;
        let rect = graphene::Rect::new(
            2.0 * state.cell_width as f32,
            y,
            20.0 * state.cell_width as f32,
            1.0,
        );
        snapshot.append_color(&rgba(DIAGNOSTIC), &rect);
    }

    evict(state);
    state.samples.push(SnapshotSample {
        micros: started.elapsed().as_secs_f64() * 1e6,
        rows_drawn: (last - first) as u32,
        cache_misses: misses,
    });
}

/// Builds one row's node: span backgrounds, then the text as one Pango layout with the spans as attributes.
fn row_node(widget: &EditorSurface, state: &SurfaceState, row: &Row) -> gsk::RenderNode {
    let snapshot = gtk::Snapshot::new();
    let columns = column_byte_offsets(&row.text);
    let attributes = pango::AttrList::new();

    for span in &row.spans {
        if span.bg != 0 {
            let x = span.start_col as f32 * state.cell_width as f32;
            let w = span.end_col.saturating_sub(span.start_col) as f32 * state.cell_width as f32;
            snapshot.append_color(
                &rgba(span.bg),
                &graphene::Rect::new(x, 0.0, w, state.line_height as f32),
            );
        }
        let start = byte_at(&columns, span.start_col);
        let end = byte_at(&columns, span.end_col);
        if start >= end {
            continue;
        }
        let push = |mut attribute: pango::Attribute| {
            attribute.set_start_index(start);
            attribute.set_end_index(end);
            attributes.insert(attribute);
        };
        let (r, g, b) = channels16(span.fg);
        push(pango::AttrColor::new_foreground(r, g, b).into());
        if span.attrs & 0b1 != 0 || span.font_weight >= 6 {
            push(pango::AttrInt::new_weight(pango::Weight::Bold).into());
        }
        if span.attrs & 0b10 != 0 {
            push(pango::AttrInt::new_style(pango::Style::Italic).into());
        }
        if span.attrs & 0b100 != 0 {
            push(pango::AttrInt::new_underline(pango::Underline::Single).into());
        }
        if span.attrs & 0b1000 != 0 {
            push(pango::AttrInt::new_strikethrough(true).into());
        }
        if span.attrs & 0b10000 != 0 {
            push(pango::AttrInt::new_underline(pango::Underline::Error).into());
        }
    }

    let layout = widget.create_pango_layout(Some(&row.text));
    layout.set_font_description(Some(&state.font));
    layout.set_attributes(Some(&attributes));
    let baseline_pad = ((state.line_height - layout.pixel_size().1 as f64) / 2.0).max(0.0) as f32;
    snapshot.translate(&graphene::Point::new(0.0, baseline_pad));
    snapshot.append_layout(&layout, &rgba(FOREGROUND));
    snapshot
        .to_node()
        .unwrap_or_else(|| gsk::ContainerNode::new(&[]).upcast())
}

fn evict(state: &mut SurfaceState) {
    if state.cache.len() <= CACHE_CAPACITY {
        return;
    }
    let mut ages: Vec<u64> = state
        .cache
        .values()
        .map(|cached| cached.last_frame)
        .collect();
    let cut = ages.len() - CACHE_CAPACITY / 2;
    let (_, oldest_kept, _) = ages.select_nth_unstable(cut);
    let oldest_kept = *oldest_kept;
    state
        .cache
        .retain(|_, cached| cached.last_frame >= oldest_kept);
}

/// The byte offset where each display column starts, plus one entry for the end of the text.
fn column_byte_offsets(text: &str) -> Vec<u32> {
    let mut offsets = Vec::with_capacity(text.len() + 1);
    for (byte, character) in text.char_indices() {
        for _ in 0..display_width(character) {
            offsets.push(byte as u32);
        }
    }
    offsets.push(text.len() as u32);
    offsets
}

fn byte_at(offsets: &[u32], column: u16) -> u32 {
    offsets
        .get(column as usize)
        .copied()
        .unwrap_or(*offsets.last().unwrap_or(&0))
}

fn display_width(character: char) -> usize {
    match character as u32 {
        0x1100..=0x115F
        | 0x2E80..=0xA4CF
        | 0xAC00..=0xD7A3
        | 0xF900..=0xFAFF
        | 0xFE30..=0xFE4F
        | 0xFF00..=0xFF60
        | 0xFFE0..=0xFFE6
        | 0x1F300..=0x1FAFF
        | 0x20000..=0x3FFFD => 2,
        _ => 1,
    }
}

fn channels16(rgb: u32) -> (u16, u16, u16) {
    let channel = |shift: u32| ((rgb >> shift) & 0xFF) as u16 * 257;
    (channel(16), channel(8), channel(0))
}

fn rgba(rgb: u32) -> gtk::gdk::RGBA {
    rgba_alpha(rgb, 1.0)
}

fn rgba_alpha(rgb: u32, alpha: f32) -> gtk::gdk::RGBA {
    let channel = |shift: u32| ((rgb >> shift) & 0xFF) as f32 / 255.0;
    gtk::gdk::RGBA::new(channel(16), channel(8), channel(0), alpha)
}
