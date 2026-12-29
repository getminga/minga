//! Content-addressed in-memory image asset and thumbnail cache for the GTK4 frontend (#5300).
//!
//! Matches macOS `AssetThumbnailCache.swift`: reassembles `asset_put` chunks in memory by `sha256`,
//! decodes off the GTK main thread into a centre-cropped square thumbnail (respecting EXIF
//! orientation and taking frame 0 for animated GIFs) plus a preview fitted within `320 × 240 pt`
//! (never upscaled), discards raw bytes after decoding, and falls back cleanly when a decoder
//! (such as WebP or GIF on a minimal system) is missing or fails.

use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::ops::Range;
use std::rc::{Rc, Weak};
use std::sync::mpsc;

use gtk::gdk_pixbuf::prelude::*;
use gtk::{gdk, gdk_pixbuf, glib};
use gtk4 as gtk;
use minga_wire::generated::messages::{
    AssetPut, AssetRelease, GuiInlineObjectAssets, GuiMessageImages,
};

use crate::editor::columns::checked_text;

/// Maximum preview width in logical points (`AssetImageDecoder.maxPreviewWidth`).
pub const MAX_PREVIEW_WIDTH: i32 = 320;
/// Maximum preview height in logical points (`AssetImageDecoder.maxPreviewHeight`).
pub const MAX_PREVIEW_HEIGHT: i32 = 240;
/// Square thumbnail pixel dimension (`AssetImageDecoder.thumbnailPixels`, 2× for 12 pt slot).
pub const THUMBNAIL_PIXELS: i32 = 24;
/// Maximum size of one `asset_put` binary payload (16 MiB, matching the protocol's bounded asset ceiling).
pub const MAX_ASSET_BYTES: usize = 16 * 1024 * 1024;
/// Maximum aggregate in-flight bytes held across concurrent `asset_put` assemblies before rejecting new transfers.
pub const MAX_PENDING_BYTES: usize = 32 * 1024 * 1024;

/// Content-addressed image metadata bound to one inline object inside a window (`0xC1`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct InlineObjectAssetMetadata {
    pub object_id: u32,
    pub sha256: String,
    pub media_type: String,
    pub byte_size: u32,
    pub filename: String,
}

/// Which message surface a `gui_message_images` (`0xC3`) snapshot belongs to.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
#[repr(u8)]
pub enum MessageImageSurface {
    Transcript = 0,
    Queue = 1,
}

impl MessageImageSurface {
    pub fn from_wire(raw: u8) -> Option<MessageImageSurface> {
        match raw {
            0 => Some(MessageImageSurface::Transcript),
            1 => Some(MessageImageSurface::Queue),
            _ => None,
        }
    }
}

/// One inline image span inside a sent transcript message or queued message (`0xC3`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MessageImageAttachment {
    pub start_byte: u32,
    pub end_byte: u32,
    pub label: String,
    pub filename: String,
    pub media_type: String,
    pub byte_size: u32,
    pub sha256: String,
    pub available: bool,
}

/// Decoded in-memory textures and natural pixel dimensions for one image asset.
#[derive(Clone, Debug)]
pub struct DecodedAssetImage {
    pub thumbnail: gdk::Texture,
    pub preview: gdk::Texture,
    pub pixel_width: u32,
    pub pixel_height: u32,
}

/// Raw RGBA8 pixel buffers produced on the background decoder thread before creating `gdk::Texture`s on the main thread.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DecodedPixels {
    pub thumb_rgba: Vec<u8>,
    pub thumb_w: i32,
    pub thumb_h: i32,
    pub preview_rgba: Vec<u8>,
    pub preview_w: i32,
    pub preview_h: i32,
    pub pixel_width: u32,
    pub pixel_height: u32,
}

impl DecodedPixels {
    /// Wraps the decoded RGBA8 buffers into main-thread `gdk::Texture`s.
    pub fn into_textures(self) -> DecodedAssetImage {
        let thumbnail = gdk::MemoryTexture::new(
            self.thumb_w,
            self.thumb_h,
            gdk::MemoryFormat::R8g8b8a8,
            &glib::Bytes::from_owned(self.thumb_rgba),
            (self.thumb_w as usize) * 4,
        )
        .upcast::<gdk::Texture>();
        let preview = gdk::MemoryTexture::new(
            self.preview_w,
            self.preview_h,
            gdk::MemoryFormat::R8g8b8a8,
            &glib::Bytes::from_owned(self.preview_rgba),
            (self.preview_w as usize) * 4,
        )
        .upcast::<gdk::Texture>();
        DecodedAssetImage {
            thumbnail,
            preview,
            pixel_width: self.pixel_width,
            pixel_height: self.pixel_height,
        }
    }
}

/// Pure off-main-thread decoder using `gdk_pixbuf::PixbufLoader`.
///
/// Applies EXIF orientation, reads frame 0 for animated GIFs, centre-crops a square thumbnail,
/// and downscales the preview to fit within `max_preview_w × max_preview_h` without upscaling.
/// Returns `None` cleanly when the bytes are invalid or the system lacks a decoder (such as WebP).
pub fn decode_image_pixels(
    data: &[u8],
    thumbnail_size: i32,
    max_preview_w: i32,
    max_preview_h: i32,
) -> Option<DecodedPixels> {
    if data.is_empty() {
        return None;
    }
    let loader = gdk_pixbuf::PixbufLoader::new();
    if loader.write(data).is_err() {
        let _ = loader.close();
        return None;
    }
    if loader.close().is_err() {
        return None;
    }
    let raw = loader.pixbuf()?;
    let oriented = raw.apply_embedded_orientation().unwrap_or(raw);
    let width = oriented.width();
    let height = oriented.height();
    if width <= 0 || height <= 0 {
        return None;
    }

    let thumb_size = thumbnail_size.max(1);
    let side = width.min(height);
    let crop_x = (width - side) / 2;
    let crop_y = (height - side) / 2;
    let cropped = oriented.new_subpixbuf(crop_x, crop_y, side, side);
    let thumb_pb = if side == thumb_size {
        cropped
    } else {
        cropped.scale_simple(thumb_size, thumb_size, gdk_pixbuf::InterpType::Bilinear)?
    };

    let scale = (f64::from(max_preview_w.max(1)) / f64::from(width))
        .min(f64::from(max_preview_h.max(1)) / f64::from(height))
        .min(1.0);
    let dst_w = (f64::from(width) * scale).round().max(1.0) as i32;
    let dst_h = (f64::from(height) * scale).round().max(1.0) as i32;
    let preview_pb = if dst_w == width && dst_h == height {
        oriented
    } else {
        oriented.scale_simple(dst_w, dst_h, gdk_pixbuf::InterpType::Bilinear)?
    };

    let thumb_rgba = pixbuf_to_rgba(&thumb_pb)?;
    let preview_rgba = pixbuf_to_rgba(&preview_pb)?;

    Some(DecodedPixels {
        thumb_rgba,
        thumb_w: thumb_pb.width(),
        thumb_h: thumb_pb.height(),
        preview_rgba,
        preview_w: preview_pb.width(),
        preview_h: preview_pb.height(),
        pixel_width: width as u32,
        pixel_height: height as u32,
    })
}

fn pixbuf_to_rgba(pb: &gdk_pixbuf::Pixbuf) -> Option<Vec<u8>> {
    let w = usize::try_from(pb.width()).ok()?;
    let h = usize::try_from(pb.height()).ok()?;
    let stride = usize::try_from(pb.rowstride()).ok()?;
    let channels = usize::try_from(pb.n_channels()).ok()?;
    if w == 0 || h == 0 || pb.bits_per_sample() != 8 || !matches!(channels, 3 | 4) {
        return None;
    }
    let bytes = pb.read_pixel_bytes();
    let src = bytes.as_ref();
    let mut out = Vec::with_capacity(w.checked_mul(h)?.checked_mul(4)?);
    for row in 0..h {
        let row_start = row.checked_mul(stride)?;
        let row_end = row_start.checked_add(w.checked_mul(channels)?)?;
        let slice = src.get(row_start..row_end)?;
        if channels == 4 {
            out.extend_from_slice(slice);
        } else {
            for px in slice.as_chunks::<3>().0 {
                out.extend_from_slice(&[px[0], px[1], px[2], 255]);
            }
        }
    }
    Some(out)
}

#[derive(Clone, Debug)]
struct PendingAssembly {
    total_bytes: usize,
    buffer: Vec<u8>,
    received_ranges: Vec<Range<usize>>,
}

impl PendingAssembly {
    fn new(total_bytes: usize) -> Self {
        Self {
            total_bytes,
            buffer: vec![0u8; total_bytes],
            received_ranges: Vec::new(),
        }
    }

    fn is_complete(&self) -> bool {
        self.total_bytes == 0
            || matches!(
                self.received_ranges.as_slice(),
                [r] if r.start == 0 && r.end == self.total_bytes
            )
    }

    fn insert_range(&mut self, new_range: Range<usize>) {
        if new_range.is_empty() {
            return;
        }
        let mut merged = Vec::with_capacity(self.received_ranges.len() + 1);
        let mut pending = new_range;
        let mut inserted = false;
        for existing in &self.received_ranges {
            if existing.end < pending.start {
                merged.push(existing.clone());
            } else if pending.end < existing.start {
                if !inserted {
                    merged.push(pending.clone());
                    inserted = true;
                }
                merged.push(existing.clone());
            } else {
                pending = existing.start.min(pending.start)..existing.end.max(pending.end);
            }
        }
        if !inserted {
            merged.push(pending);
        }
        self.received_ranges = merged;
    }
}

struct DecodeJob {
    sha256: String,
    generation: u64,
    data: Vec<u8>,
    reply_tx: mpsc::Sender<DecodeCompletion>,
}

struct DecodeCompletion {
    sha256: String,
    generation: u64,
    pixels: Option<DecodedPixels>,
}

type ChangeListener = Rc<dyn Fn(&AssetCache)>;

struct Inner {
    pending: HashMap<String, PendingAssembly>,
    decoded: HashMap<String, DecodedAssetImage>,
    failed: HashSet<String>,
    bindings: HashMap<(u16, u32), InlineObjectAssetMetadata>,
    message_images: HashMap<MessageImageSurface, HashMap<u64, Vec<MessageImageAttachment>>>,
    active_generations: HashMap<String, u64>,
    next_generation: u64,
    worker_tx: Option<mpsc::Sender<DecodeJob>>,
    completion_rx: Option<mpsc::Receiver<DecodeCompletion>>,
    completion_tx: Option<mpsc::Sender<DecodeCompletion>>,
    next_listener_id: u64,
    listeners: Vec<(u64, ChangeListener)>,
}

impl Default for Inner {
    fn default() -> Self {
        Self {
            pending: HashMap::new(),
            decoded: HashMap::new(),
            failed: HashSet::new(),
            bindings: HashMap::new(),
            message_images: HashMap::new(),
            active_generations: HashMap::new(),
            next_generation: 1,
            worker_tx: None,
            completion_rx: None,
            completion_tx: None,
            next_listener_id: 1,
            listeners: Vec::new(),
        }
    }
}

/// Shared handle to the GTK frontend's content-addressed image asset cache.
#[derive(Clone)]
pub struct AssetCache {
    inner: Rc<RefCell<Inner>>,
}

impl Default for AssetCache {
    fn default() -> Self {
        Self::new()
    }
}

impl AssetCache {
    pub fn new() -> AssetCache {
        AssetCache {
            inner: Rc::new(RefCell::new(Inner::default())),
        }
    }

    /// Registers a listener notified when thumbnails decode, assets release, bindings update, or message images change.
    pub fn connect_changed(&self, callback: impl Fn(&AssetCache) + 'static) -> u64 {
        let mut inner = self.inner.borrow_mut();
        let id = inner.next_listener_id;
        inner.next_listener_id += 1;
        inner.listeners.push((id, Rc::new(callback)));
        id
    }

    pub fn disconnect_changed(&self, id: u64) {
        self.inner
            .borrow_mut()
            .listeners
            .retain(|(lid, _)| *lid != id);
    }

    /// True while any asset has incomplete chunks or an in-flight background decode.
    pub fn has_pending_decodes(&self) -> bool {
        let inner = self.inner.borrow();
        !inner.pending.is_empty() || !inner.active_generations.is_empty()
    }

    /// Aggregate bytes currently reserved across in-flight `asset_put` chunk assemblies.
    pub fn pending_bytes(&self) -> usize {
        self.inner
            .borrow()
            .pending
            .values()
            .map(|p| p.total_bytes)
            .sum()
    }

    /// True when decoding `sha256` completed with an error (missing codec or invalid bytes), so fallback is active.
    pub fn decode_failed(&self, sha256: &str) -> bool {
        self.inner.borrow().failed.contains(sha256)
    }

    /// Handles one `asset_put` (`0xBF`) chunk. Once all bytes arrive, dispatches off-main-thread decoding.
    ///
    /// Rejects empty (`total_bytes == 0`), zero-length, out-of-bounds, oversized (`> MAX_ASSET_BYTES`), or aggregate-cap-exceeding (`> MAX_PENDING_BYTES`) transfers before allocating. Chunks may arrive in any order; an existing assembly for `sha256` is reset only if `total_bytes` changes.
    pub fn put_chunk(&self, chunk: &AssetPut) {
        let sha256 = checked_text(&chunk.sha256).into_owned();
        if sha256.is_empty() || chunk.data.is_empty() {
            return;
        }
        let total = chunk.total_bytes as usize;
        if total == 0 || total > MAX_ASSET_BYTES {
            return;
        }
        let start = chunk.offset as usize;
        let end = match start.checked_add(chunk.data.len()) {
            Some(end) if end <= total => end,
            _ => return,
        };

        let completed = {
            let mut inner = self.inner.borrow_mut();
            if inner.decoded.contains_key(&sha256) {
                return;
            }

            let need_new = inner
                .pending
                .get(&sha256)
                .is_none_or(|p| p.total_bytes != total);
            if need_new {
                let existing_bytes = inner.pending.get(&sha256).map_or(0, |p| p.total_bytes);
                let current_pending: usize = inner.pending.values().map(|p| p.total_bytes).sum();
                let next_pending = current_pending
                    .saturating_sub(existing_bytes)
                    .checked_add(total);
                if next_pending.is_none_or(|sum| sum > MAX_PENDING_BYTES) {
                    return;
                }
                inner
                    .pending
                    .insert(sha256.clone(), PendingAssembly::new(total));
            }
            inner.failed.remove(&sha256);

            let assembly = inner.pending.get_mut(&sha256).expect("present");
            assembly.buffer[start..end].copy_from_slice(&chunk.data);
            assembly.insert_range(start..end);

            if !assembly.is_complete() {
                return;
            }

            let finished = inner.pending.remove(&sha256).expect("present").buffer;
            let generation = inner.next_generation;
            inner.next_generation = inner.next_generation.wrapping_add(1).max(1);
            inner.active_generations.insert(sha256.clone(), generation);
            (finished, generation)
        };

        self.dispatch_decode(sha256, completed.1, completed.0);
    }

    /// Synchronously decodes and inserts `data` for `sha256` (used by unit/visual tests).
    /// Returns `true` when decoded, or `false` when decode fell back cleanly.
    pub fn put_bytes_sync(&self, sha256: &str, data: &[u8]) -> bool {
        if sha256.is_empty() {
            return false;
        }
        let decoded = decode_image_pixels(
            data,
            THUMBNAIL_PIXELS,
            MAX_PREVIEW_WIDTH,
            MAX_PREVIEW_HEIGHT,
        )
        .map(DecodedPixels::into_textures);
        let ok = decoded.is_some();
        {
            let mut inner = self.inner.borrow_mut();
            inner.pending.remove(sha256);
            inner.active_generations.remove(sha256);
            match decoded {
                Some(image) => {
                    inner.failed.remove(sha256);
                    inner.decoded.insert(sha256.to_string(), image);
                }
                None => {
                    inner.decoded.remove(sha256);
                    inner.failed.insert(sha256.to_string());
                }
            }
        }
        self.notify();
        ok
    }

    /// Releases cached data and cancels any in-flight chunks or decode for `sha256` (`0xC0`).
    pub fn release(&self, release: &AssetRelease) {
        let sha256 = checked_text(&release.sha256).into_owned();
        if sha256.is_empty() {
            return;
        }
        let changed = {
            let mut inner = self.inner.borrow_mut();
            inner.pending.remove(&sha256);
            inner.active_generations.remove(&sha256);
            let removed_fail = inner.failed.remove(&sha256);
            let removed_decoded = inner.decoded.remove(&sha256).is_some();
            removed_decoded || removed_fail
        };
        if changed {
            self.notify();
        }
    }

    /// Clears all cached assets, bindings, and message image tables (as on reconnect / `ResetProbe`).
    pub fn reset(&self) {
        {
            let mut inner = self.inner.borrow_mut();
            inner.pending.clear();
            inner.decoded.clear();
            inner.failed.clear();
            inner.bindings.clear();
            inner.message_images.clear();
            inner.active_generations.clear();
        }
        self.notify();
    }

    /// Replaces the inline-object asset bindings for `assets.window_id` (`0xC1`).
    pub fn set_bindings(&self, assets: &GuiInlineObjectAssets) {
        {
            let mut inner = self.inner.borrow_mut();
            inner
                .bindings
                .retain(|&(wid, _), _| wid != assets.window_id);
            for entry in &assets.entries {
                inner.bindings.insert(
                    (assets.window_id, entry.object_id),
                    InlineObjectAssetMetadata {
                        object_id: entry.object_id,
                        sha256: checked_text(&entry.sha256).into_owned(),
                        media_type: checked_text(&entry.media_type).into_owned(),
                        byte_size: entry.byte_size,
                        filename: checked_text(&entry.filename).into_owned(),
                    },
                );
            }
        }
        self.notify();
    }

    /// Replaces the inline image attachment table for one surface (`0` transcript, `1` queue; `0xC3`).
    pub fn set_message_images(&self, images: &GuiMessageImages) {
        let Some(surface) = MessageImageSurface::from_wire(images.surface) else {
            return;
        };
        {
            let mut inner = self.inner.borrow_mut();
            let mut table = HashMap::with_capacity(images.entries.len());
            for entry in &images.entries {
                if entry.images.is_empty() {
                    continue;
                }
                let list: Vec<MessageImageAttachment> = entry
                    .images
                    .iter()
                    .map(|img| MessageImageAttachment {
                        start_byte: img.start_byte,
                        end_byte: img.end_byte,
                        label: checked_text(&img.label).into_owned(),
                        filename: checked_text(&img.filename).into_owned(),
                        media_type: checked_text(&img.media_type).into_owned(),
                        byte_size: img.byte_size,
                        sha256: checked_text(&img.sha256).into_owned(),
                        available: img.available != 0,
                    })
                    .collect();
                table.insert(entry.message_id, list);
            }
            inner.message_images.insert(surface, table);
        }
        self.notify();
    }

    pub fn metadata(&self, window_id: u16, object_id: u32) -> Option<InlineObjectAssetMetadata> {
        self.inner
            .borrow()
            .bindings
            .get(&(window_id, object_id))
            .cloned()
    }

    pub fn image(&self, sha256: &str) -> Option<DecodedAssetImage> {
        self.inner.borrow().decoded.get(sha256).cloned()
    }

    pub fn image_for_object(&self, window_id: u16, object_id: u32) -> Option<DecodedAssetImage> {
        let inner = self.inner.borrow();
        let meta = inner.bindings.get(&(window_id, object_id))?;
        inner.decoded.get(&meta.sha256).cloned()
    }

    pub fn message_images(
        &self,
        surface: MessageImageSurface,
        message_id: u64,
    ) -> Vec<MessageImageAttachment> {
        self.inner
            .borrow()
            .message_images
            .get(&surface)
            .and_then(|table| table.get(&message_id))
            .cloned()
            .unwrap_or_default()
    }

    fn ensure_worker(&self) -> (mpsc::Sender<DecodeJob>, mpsc::Sender<DecodeCompletion>) {
        let mut inner = self.inner.borrow_mut();
        if let (Some(tx), Some(reply)) = (&inner.worker_tx, &inner.completion_tx) {
            return (tx.clone(), reply.clone());
        }
        let (job_tx, job_rx) = mpsc::channel::<DecodeJob>();
        let (comp_tx, comp_rx) = mpsc::channel::<DecodeCompletion>();
        inner.worker_tx = Some(job_tx.clone());
        inner.completion_tx = Some(comp_tx.clone());
        inner.completion_rx = Some(comp_rx);

        // Single background decoder thread; exits cleanly once all `AssetCache` handles drop.
        let weak_id = Rc::downgrade(&self.inner);
        let cache_key = Weak::as_ptr(&weak_id) as usize;
        CACHE_REGISTRY.with(|reg| {
            reg.borrow_mut().insert(cache_key, weak_id);
        });

        let _ = std::thread::Builder::new()
            .name("minga-asset-decode".into())
            .spawn(move || {
                while let Ok(job) = job_rx.recv() {
                    let pixels = decode_image_pixels(
                        &job.data,
                        THUMBNAIL_PIXELS,
                        MAX_PREVIEW_WIDTH,
                        MAX_PREVIEW_HEIGHT,
                    );
                    if job
                        .reply_tx
                        .send(DecodeCompletion {
                            sha256: job.sha256,
                            generation: job.generation,
                            pixels,
                        })
                        .is_ok()
                    {
                        glib::MainContext::default().invoke_with_priority(
                            glib::Priority::DEFAULT,
                            move || {
                                drain_completions_for(cache_key);
                            },
                        );
                    }
                }
                glib::MainContext::default().invoke_with_priority(
                    glib::Priority::DEFAULT,
                    move || {
                        CACHE_REGISTRY.with(|reg| {
                            reg.borrow_mut().remove(&cache_key);
                        });
                    },
                );
            });

        (job_tx, comp_tx)
    }

    fn dispatch_decode(&self, sha256: String, generation: u64, data: Vec<u8>) {
        let (worker_tx, reply_tx) = self.ensure_worker();
        if worker_tx
            .send(DecodeJob {
                sha256: sha256.clone(),
                generation,
                data,
                reply_tx,
            })
            .is_err()
        {
            let mut inner = self.inner.borrow_mut();
            inner.active_generations.remove(&sha256);
            inner.failed.insert(sha256);
        }
    }

    fn drain_completions(&self) {
        let mut completed = Vec::new();
        {
            let inner = self.inner.borrow();
            if let Some(rx) = &inner.completion_rx {
                while let Ok(item) = rx.try_recv() {
                    completed.push(item);
                }
            }
        }
        if completed.is_empty() {
            return;
        }
        let mut any_changed = false;
        {
            let mut inner = self.inner.borrow_mut();
            for item in completed {
                if inner.active_generations.get(&item.sha256) != Some(&item.generation) {
                    continue;
                }
                inner.active_generations.remove(&item.sha256);
                match item.pixels {
                    Some(pixels) => {
                        inner.failed.remove(&item.sha256);
                        inner.decoded.insert(item.sha256, pixels.into_textures());
                        any_changed = true;
                    }
                    None => {
                        inner.failed.insert(item.sha256);
                        any_changed = true;
                    }
                }
            }
        }
        if any_changed {
            self.notify();
        }
    }

    fn notify(&self) {
        let snapshot: Vec<(u64, ChangeListener)> = self.inner.borrow().listeners.clone();
        for (id, func) in snapshot {
            let still_registered = self
                .inner
                .borrow()
                .listeners
                .iter()
                .any(|(lid, _)| *lid == id);
            if still_registered {
                func(self);
            }
        }
    }
}

thread_local! {
    static CACHE_REGISTRY: RefCell<HashMap<usize, Weak<RefCell<Inner>>>> =
        RefCell::new(HashMap::new());
}

fn drain_completions_for(cache_key: usize) {
    let inner = CACHE_REGISTRY.with(|reg| reg.borrow().get(&cache_key).and_then(Weak::upgrade));
    if let Some(inner) = inner {
        AssetCache { inner }.drain_completions();
    } else {
        CACHE_REGISTRY.with(|reg| {
            reg.borrow_mut().remove(&cache_key);
        });
    }
}

/// Formats the preview popover detail line: `"1280 × 720 · PNG · 412 KB"` (omitting dimensions when undecoded).
pub fn format_details(
    image: Option<&DecodedAssetImage>,
    media_type: &str,
    byte_size: u32,
) -> String {
    let mut parts = Vec::with_capacity(3);
    if let Some(img) = image {
        parts.push(format!("{} \u{00d7} {}", img.pixel_width, img.pixel_height));
    }
    let format = format_label(media_type);
    if !format.is_empty() {
        parts.push(format);
    }
    parts.push(format_size(byte_size));
    parts.join(" \u{00b7} ")
}

/// Formats a MIME media type as a short uppercase label (`"PNG"`, `"JPEG"`, `"GIF"`, `"WebP"`).
pub fn format_label(media_type: &str) -> String {
    match media_type.to_ascii_lowercase().as_str() {
        "image/png" => "PNG".to_string(),
        "image/jpeg" | "image/jpg" => "JPEG".to_string(),
        "image/gif" => "GIF".to_string(),
        "image/webp" => "WebP".to_string(),
        other => other
            .rsplit('/')
            .next()
            .filter(|s| !s.is_empty())
            .map(str::to_ascii_uppercase)
            .unwrap_or_default(),
    }
}

/// Formats a byte count cleanly (`"820 B"`, `"412 KB"`, `"1.4 MB"`).
pub fn format_size(bytes: u32) -> String {
    if bytes < 1024 {
        return format!("{bytes} B");
    }
    let kb = f64::from(bytes) / 1024.0;
    if kb < 1024.0 {
        return format!("{} KB", kb.round() as u32);
    }
    let mb = kb / 1024.0;
    format!("{mb:.1} MB")
}

/// Strips terminal brackets and icon prefixes (`"󰋩 [Image 1]"` -> `"Image 1"`).
pub fn caption_for_label(label: &str) -> String {
    if let (Some(open), Some(close)) = (label.find('['), label.rfind(']'))
        && open < close
    {
        return label[open + 1..close].to_string();
    }
    label.trim().to_string()
}

/// Returns the filename component of a path or display label.
pub fn display_filename(filename: &str) -> &str {
    std::path::Path::new(filename)
        .file_name()
        .and_then(|n| n.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(filename)
}

/// One segment of a sent or queued message carrying inline images.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum MessageSegment {
    Text(String),
    Image(MessageImageAttachment),
}

/// Splits `text` at the ordered UTF-8 byte spans in `images`, skipping invalid or overlapping spans gracefully.
pub fn split_message_images(text: &str, images: &[MessageImageAttachment]) -> Vec<MessageSegment> {
    if images.is_empty() {
        return if text.is_empty() {
            Vec::new()
        } else {
            vec![MessageSegment::Text(text.to_string())]
        };
    }

    let total_bytes = text.len();
    let mut ordered = images.to_vec();
    ordered.sort_by_key(|img| (img.start_byte, img.end_byte));

    let mut segments = Vec::new();
    let mut cursor = 0usize;

    for img in ordered {
        let start = img.start_byte as usize;
        let end = img.end_byte as usize;
        if start < cursor
            || end <= start
            || end > total_bytes
            || !text.is_char_boundary(cursor)
            || !text.is_char_boundary(start)
            || !text.is_char_boundary(end)
        {
            continue;
        }
        if start > cursor {
            segments.push(MessageSegment::Text(text[cursor..start].to_string()));
        }
        segments.push(MessageSegment::Image(img));
        cursor = end;
    }

    if cursor < total_bytes && text.is_char_boundary(cursor) {
        segments.push(MessageSegment::Text(text[cursor..].to_string()));
    }

    segments
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Valid 2×1 red/blue PNG for pure decode tests without needing a display.
    fn tiny_png() -> Vec<u8> {
        // Minimal valid 2×1 RGB PNG (2 pixels: red, blue).
        let mut out = Vec::new();
        out.extend_from_slice(&[0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A]);
        fn push_chunk(out: &mut Vec<u8>, tag: &[u8; 4], data: &[u8]) {
            out.extend_from_slice(&(data.len() as u32).to_be_bytes());
            out.extend_from_slice(tag);
            out.extend_from_slice(data);
            let mut crc = 0xFFFF_FFFFu32;
            for &b in tag.iter().chain(data.iter()) {
                crc ^= u32::from(b);
                for _ in 0..8 {
                    crc = if crc & 1 != 0 {
                        (crc >> 1) ^ 0xEDB8_8320
                    } else {
                        crc >> 1
                    };
                }
            }
            out.extend_from_slice(&(!crc).to_be_bytes());
        }
        // IHDR: width=2, height=1, bit_depth=8, color_type=2 (RGB), compression=0, filter=0, interlace=0
        let ihdr = [0, 0, 0, 2, 0, 0, 0, 1, 8, 2, 0, 0, 0];
        push_chunk(&mut out, b"IHDR", &ihdr);
        // Raw scanline: filter=0, RGB(255,0,0), RGB(0,0,255) = 7 bytes; stored zlib block (no compression).
        let raw = [0u8, 255, 0, 0, 0, 0, 255];
        let mut zlib = vec![0x78, 0x01, 0x01, 0x07, 0x00, 0xF8, 0xFF];
        zlib.extend_from_slice(&raw);
        let mut s1: u32 = 1;
        let mut s2: u32 = 0;
        for &b in &raw {
            s1 = (s1 + u32::from(b)) % 65521;
            s2 = (s2 + s1) % 65521;
        }
        zlib.extend_from_slice(&((s2 << 16) | s1).to_be_bytes());
        push_chunk(&mut out, b"IDAT", &zlib);
        push_chunk(&mut out, b"IEND", &[]);
        out
    }

    #[test]
    fn decode_image_pixels_produces_square_thumbnail_and_never_upscales_preview() {
        let png = tiny_png();
        let decoded = decode_image_pixels(&png, 24, 320, 240).expect("valid PNG decodes");
        assert_eq!((decoded.pixel_width, decoded.pixel_height), (2, 1));
        assert_eq!((decoded.thumb_w, decoded.thumb_h), (24, 24));
        assert_eq!(decoded.thumb_rgba.len(), 24 * 24 * 4);
        // Never upscaled: 2×1 stays 2×1 in preview.
        assert_eq!((decoded.preview_w, decoded.preview_h), (2, 1));
        assert_eq!(decoded.preview_rgba.len(), 2 * 4);
    }

    #[test]
    fn decode_image_pixels_falls_back_cleanly_on_invalid_or_unsupported_bytes() {
        assert!(decode_image_pixels(b"", 24, 320, 240).is_none());
        assert!(decode_image_pixels(b"RIFF\x00\x00\x00\x00WEBPcorrupt", 24, 320, 240).is_none());
        assert!(decode_image_pixels(b"not an image", 24, 320, 240).is_none());
    }

    #[test]
    fn format_details_and_sizes_match_macos() {
        assert_eq!(format_label("image/png"), "PNG");
        assert_eq!(format_label("image/jpeg"), "JPEG");
        assert_eq!(format_label("image/gif"), "GIF");
        assert_eq!(format_label("image/webp"), "WebP");
        assert_eq!(format_size(512), "512 B");
        assert_eq!(format_size(412 * 1024), "412 KB");
        assert_eq!(format_size(1_572_864), "1.5 MB");
        assert_eq!(
            format_details(None, "image/webp", 412 * 1024),
            "WebP \u{00b7} 412 KB"
        );
        assert_eq!(caption_for_label("󰋩 [Image 1]"), "Image 1");
        assert_eq!(caption_for_label("[Image 2]"), "Image 2");
    }

    #[test]
    fn split_message_images_splits_valid_spans_and_skips_invalid_ones() {
        let text = "Compare [Image 1] with [Image 2]";
        let img1 = MessageImageAttachment {
            start_byte: 8,
            end_byte: 17,
            label: "[Image 1]".into(),
            filename: "a.png".into(),
            media_type: "image/png".into(),
            byte_size: 100,
            sha256: "aaa".into(),
            available: true,
        };
        let img2 = MessageImageAttachment {
            start_byte: 23,
            end_byte: 32,
            label: "[Image 2]".into(),
            filename: "b.png".into(),
            media_type: "image/png".into(),
            byte_size: 200,
            sha256: "bbb".into(),
            available: false,
        };
        let segments = split_message_images(text, &[img2.clone(), img1.clone()]);
        assert_eq!(
            segments,
            vec![
                MessageSegment::Text("Compare ".into()),
                MessageSegment::Image(img1),
                MessageSegment::Text(" with ".into()),
                MessageSegment::Image(img2),
            ]
        );
    }

    #[test]
    fn pending_assembly_merges_out_of_order_and_overlapping_chunks() {
        let mut assembly = PendingAssembly::new(10);
        assembly.insert_range(5..10);
        assert!(!assembly.is_complete());
        assembly.insert_range(0..6);
        assert!(assembly.is_complete());
    }

    #[test]
    fn put_chunk_reassembles_out_of_order_chunks_without_wiping_on_zero_offset() {
        let cache = AssetCache::new();
        let png = tiny_png();
        let split = png.len() / 2;
        let sha = b"out-of-order-sha".to_vec();

        // Deliver tail chunk first (offset > 0).
        cache.put_chunk(&AssetPut {
            sha256: sha.clone(),
            total_bytes: png.len() as u32,
            offset: split as u32,
            media_type: b"image/png".to_vec(),
            data: png[split..].to_vec(),
        });
        assert_eq!(cache.pending_bytes(), png.len());
        assert!(cache.has_pending_decodes());

        // Deliver head chunk second (offset == 0): must merge with tail, not wipe it, and dispatch decode.
        cache.put_chunk(&AssetPut {
            sha256: sha,
            total_bytes: png.len() as u32,
            offset: 0,
            media_type: b"image/png".to_vec(),
            data: png[..split].to_vec(),
        });
        assert_eq!(
            cache.pending_bytes(),
            0,
            "completed out-of-order assembly must leave pending map and start decode"
        );
        assert!(
            cache.has_pending_decodes(),
            "completed assembly must have dispatched active decode generation"
        );
    }

    #[test]
    fn put_chunk_rejects_zero_oversized_and_aggregate_cap_transfers() {
        let cache = AssetCache::new();

        // total_bytes == 0 rejected without allocating or scheduling decode.
        cache.put_chunk(&AssetPut {
            sha256: b"zero".to_vec(),
            total_bytes: 0,
            offset: 0,
            media_type: b"image/png".to_vec(),
            data: Vec::new(),
        });
        assert_eq!(cache.pending_bytes(), 0);
        assert!(!cache.has_pending_decodes());

        // total_bytes > MAX_ASSET_BYTES rejected without allocating (including u32::MAX).
        for bad_total in [(MAX_ASSET_BYTES + 1) as u32, u32::MAX] {
            cache.put_chunk(&AssetPut {
                sha256: b"oversized".to_vec(),
                total_bytes: bad_total,
                offset: 0,
                media_type: b"image/png".to_vec(),
                data: vec![0x89, b'P', b'N', b'G'],
            });
            assert_eq!(cache.pending_bytes(), 0);
            assert!(!cache.has_pending_decodes());
        }

        // Aggregate cap across concurrent in-flight transfers.
        cache.put_chunk(&AssetPut {
            sha256: b"inflight-1".to_vec(),
            total_bytes: MAX_ASSET_BYTES as u32,
            offset: 0,
            media_type: b"image/png".to_vec(),
            data: vec![1, 2, 3],
        });
        cache.put_chunk(&AssetPut {
            sha256: b"inflight-2".to_vec(),
            total_bytes: MAX_ASSET_BYTES as u32,
            offset: 0,
            media_type: b"image/png".to_vec(),
            data: vec![4, 5, 6],
        });
        assert_eq!(cache.pending_bytes(), MAX_PENDING_BYTES);

        // A third concurrent transfer would exceed MAX_PENDING_BYTES and is rejected.
        cache.put_chunk(&AssetPut {
            sha256: b"inflight-3".to_vec(),
            total_bytes: 1024,
            offset: 0,
            media_type: b"image/png".to_vec(),
            data: vec![7, 8],
        });
        assert_eq!(cache.pending_bytes(), MAX_PENDING_BYTES);
    }

    #[test]
    fn self_disconnecting_listener_is_not_readded_and_cache_drops_without_cycle() {
        use std::cell::Cell;

        let cache = AssetCache::new();
        let weak_inner = Rc::downgrade(&cache.inner);
        let calls = Rc::new(Cell::new(0u32));
        let self_id = Rc::new(Cell::new(0u64));

        let calls_cb = Rc::clone(&calls);
        let self_id_cb = Rc::clone(&self_id);
        let id = cache.connect_changed(move |c| {
            calls_cb.set(calls_cb.get() + 1);
            c.disconnect_changed(self_id_cb.get());
        });
        self_id.set(id);

        cache.notify();
        cache.notify();
        assert_eq!(
            calls.get(),
            1,
            "listener that disconnects itself during notify must not be re-added"
        );

        // Register a listener that uses the &AssetCache parameter instead of capturing AssetCache.
        let passive_calls = Rc::new(Cell::new(0u32));
        let passive_cb = Rc::clone(&passive_calls);
        let _ = cache.connect_changed(move |c| {
            let _ = c.pending_bytes();
            passive_cb.set(passive_cb.get() + 1);
        });
        cache.notify();
        assert_eq!(passive_calls.get(), 1);

        drop(cache);
        assert!(
            weak_inner.upgrade().is_none(),
            "AssetCache must drop cleanly with no Rc reference cycle"
        );
    }
}
