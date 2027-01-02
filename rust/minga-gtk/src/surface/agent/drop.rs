//! Drag-and-drop handling and local drag feedback for the GTK4 agent conversation (#5300).
//!
//! Matches macOS `ConversationDropState.swift` and `ConversationDropOverlay.swift`:
//! - Outlines ONLY the conversation (never editor panes beside or behind it) using GTK's
//!   `:drop(active)` CSS state and theme classes (`@minga_focus` / `@minga_failure`).
//! - Shows the caption pill at the composer's top edge ("Drop to attach shot.png",
//!   "Drop to attach 2 images", "Attach 2 · skip 1", or error "Can't attach notes.txt · PNG, JPEG, GIF or WebP only").
//! - Accepts both local file lists (`gdk::FileList` / `text/uri-list` -> `drop_files`) and raw
//!   image data without a backing file (`image/png`, `image/webp`, `image/gif`, `image/jpeg`,
//!   `gdk::Texture` -> `drop_image_data`, capped at 25 MB).
//! - Flashes the outline once in the error colour when `gui_drop_result` reports `Refused`
//!   (instant solid 300 ms flash when `gtk-enable-animations` is false) and announces the result
//!   via GTK accessibility.

use std::cell::RefCell;
use std::collections::HashSet;
use std::path::Path;
use std::rc::Rc;
use std::time::Duration;

use gtk::prelude::*;
use gtk::{gdk, gio, glib};
use gtk4 as gtk;
use minga_wire::hand::gui_drop_result::{DropOutcome, GuiDropResult};
use minga_wire::outbound::MAX_DROP_IMAGE_BYTES;

use crate::style::{self, metrics};

/// Supported image file extensions (case-insensitive), matching macOS `DroppedFileCandidate.imageExtensions`.
pub const IMAGE_EXTENSIONS: [&str; 5] = ["png", "jpg", "jpeg", "gif", "webp"];

/// Image extensions Minga recognizes but refuses rather than treating as text (matches `MingaAgent.ImageInput`).
pub const UNSUPPORTED_IMAGE_EXTENSIONS: [&str; 8] =
    ["bmp", "heic", "heif", "svg", "tif", "tiff", "avif", "ico"];

/// Known non-text binary extensions refused in drag previews; the BEAM still validates bytes on release.
pub const BINARY_EXTENSIONS: [&str; 39] = [
    "bin", "pdf", "zip", "tar", "gz", "tgz", "xz", "bz2", "7z", "rar", "dmg", "pkg", "iso", "exe",
    "dll", "so", "dylib", "o", "a", "wasm", "mp3", "mp4", "m4a", "mov", "avi", "mkv", "wav",
    "flac", "ogg", "woff", "woff2", "ttf", "otf", "eot", "db", "sqlite", "sqlite3", "class", "pyc",
];

/// Supported raw image MIME types in preference order (lossless / native formats first).
pub const RAW_IMAGE_MIMES: [&str; 4] = ["image/png", "image/webp", "image/gif", "image/jpeg"];

/// What kind of attachment candidate a dragged file represents by name alone.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CandidateKind {
    Image,
    Text,
    Unsupported,
}

/// One dragged item as the drop preview judges it before release.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DroppedCandidate {
    pub name: Option<String>,
    pub kind: CandidateKind,
}

impl DroppedCandidate {
    pub fn from_path(path: &Path) -> Self {
        let name = path
            .file_name()
            .and_then(|n| n.to_str())
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let kind = match path.extension().and_then(|e| e.to_str()) {
            Some(ext) if is_image_extension(ext) => CandidateKind::Image,
            Some(ext) if is_unsupported_image_extension(ext) || is_binary_extension(ext) => {
                CandidateKind::Unsupported
            }
            _ => CandidateKind::Text,
        };
        Self { name, kind }
    }

    pub fn from_path_images_only(path: &Path) -> Self {
        let name = path
            .file_name()
            .and_then(|n| n.to_str())
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let kind = if path
            .extension()
            .and_then(|e| e.to_str())
            .is_some_and(is_image_extension)
        {
            CandidateKind::Image
        } else {
            CandidateKind::Unsupported
        };
        Self { name, kind }
    }

    pub fn unsupported(name: Option<String>) -> Self {
        Self {
            name: name.filter(|s| !s.is_empty()),
            kind: CandidateKind::Unsupported,
        }
    }

    pub fn raw_image(suggested_name: Option<String>) -> Self {
        Self {
            name: suggested_name.filter(|s| !s.is_empty()),
            kind: CandidateKind::Image,
        }
    }

    pub fn is_image(&self) -> bool {
        self.kind == CandidateKind::Image
    }

    pub fn is_text(&self) -> bool {
        self.kind == CandidateKind::Text
    }
}

/// Whether `ext` is one of the image file extensions the composer attaches.
pub fn is_image_extension(ext: &str) -> bool {
    let lower = ext.to_ascii_lowercase();
    IMAGE_EXTENSIONS.contains(&lower.as_str())
}

/// Whether `ext` is a recognized image format Minga refuses to attach or treat as text.
pub fn is_unsupported_image_extension(ext: &str) -> bool {
    let lower = ext.to_ascii_lowercase();
    UNSUPPORTED_IMAGE_EXTENSIONS.contains(&lower.as_str())
}

/// Whether `ext` is a known non-text binary extension refused during drag previews.
pub fn is_binary_extension(ext: &str) -> bool {
    let lower = ext.to_ascii_lowercase();
    BINARY_EXTENSIONS.contains(&lower.as_str()) || lower == "beam"
}

/// Whether `mime` is a raw image MIME type accepted by `drop_image_data`.
pub fn is_image_mime(mime: &str) -> bool {
    let lower = mime.to_ascii_lowercase();
    RAW_IMAGE_MIMES.contains(&lower.as_str())
}

/// Extracts a clean filename from a `http://` / `https://` / `file://` URI, if present.
pub fn suggested_name_from_uri(uri: &str) -> Option<String> {
    let trimmed = uri.trim();
    if trimmed.is_empty() {
        return None;
    }
    let without_query = trimmed.split(['?', '#']).next().unwrap_or(trimmed);
    let last = without_query.rsplit('/').next().unwrap_or("");
    let clean = last.trim();
    if clean.is_empty() || clean == "." || clean == ".." {
        return None;
    }
    Some(clean.to_string())
}

/// Formats a byte count in megabytes for size-cap refusal announcements (`"7.2 MB"`).
pub fn format_megabytes(bytes: usize) -> String {
    format!("{:.1} MB", bytes as f64 / (1024.0 * 1024.0))
}

/// Outcome of judging dragged items over the conversation before release.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DropVerdict {
    /// Every item attaches.
    Attach,
    /// Some items attach and the rest are skipped.
    Mixed,
    /// Nothing attaches; releasing does nothing.
    Refused,
}

/// Kind of supported items in a drop preview, used to pick the caption icon.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DropContentKind {
    Images,
    Text,
    Mixed,
    None,
}

/// Preview state rendered on the conversation drag overlay (`ConversationDropPreview` on macOS).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ConversationDropPreview {
    pub verdict: DropVerdict,
    pub content_kind: DropContentKind,
    pub caption: String,
    pub reason: String,
}

impl ConversationDropPreview {
    pub fn from_candidates(candidates: &[DroppedCandidate]) -> Self {
        let images: Vec<&DroppedCandidate> = candidates.iter().filter(|c| c.is_image()).collect();
        let texts: Vec<&DroppedCandidate> = candidates.iter().filter(|c| c.is_text()).collect();
        let supported_count = images.len().saturating_add(texts.len());
        let skipped = candidates.len().saturating_sub(supported_count);
        if supported_count == 0 {
            let subject = if candidates.len() == 1 {
                candidates[0]
                    .name
                    .clone()
                    .unwrap_or_else(|| "this file".to_string())
            } else {
                format!("{} files", candidates.len())
            };
            Self {
                verdict: DropVerdict::Refused,
                content_kind: DropContentKind::None,
                caption: format!("Can't attach {subject}"),
                reason: "\u{00b7} Images or UTF-8 text files only".to_string(),
            }
        } else {
            let content_kind = match (images.is_empty(), texts.is_empty()) {
                (false, true) => DropContentKind::Images,
                (true, false) => DropContentKind::Text,
                _ => DropContentKind::Mixed,
            };
            if skipped > 0 {
                Self {
                    verdict: DropVerdict::Mixed,
                    content_kind,
                    caption: format!("Attach {supported_count}"),
                    reason: format!("\u{00b7} skip {skipped}"),
                }
            } else if images.len() == 1 && texts.is_empty() {
                let name = images[0]
                    .name
                    .clone()
                    .unwrap_or_else(|| "1 image".to_string());
                Self {
                    verdict: DropVerdict::Attach,
                    content_kind: DropContentKind::Images,
                    caption: format!("Drop to attach {name}"),
                    reason: String::new(),
                }
            } else if texts.is_empty() {
                Self {
                    verdict: DropVerdict::Attach,
                    content_kind: DropContentKind::Images,
                    caption: format!("Drop to attach {} images", images.len()),
                    reason: String::new(),
                }
            } else if texts.len() == 1 && images.is_empty() {
                let name = texts[0]
                    .name
                    .clone()
                    .unwrap_or_else(|| "1 file".to_string());
                Self {
                    verdict: DropVerdict::Attach,
                    content_kind: DropContentKind::Text,
                    caption: format!("Drop to attach {name}"),
                    reason: "\u{00b7} Text snapshot".to_string(),
                }
            } else if images.is_empty() {
                Self {
                    verdict: DropVerdict::Attach,
                    content_kind: DropContentKind::Text,
                    caption: format!("Drop to attach {} text snapshots", texts.len()),
                    reason: String::new(),
                }
            } else {
                let img_word = if images.len() == 1 { "image" } else { "images" };
                let txt_word = if texts.len() == 1 {
                    "text snapshot"
                } else {
                    "text snapshots"
                };
                Self {
                    verdict: DropVerdict::Attach,
                    content_kind: DropContentKind::Mixed,
                    caption: format!("Drop to attach {supported_count} files"),
                    reason: format!(
                        "\u{00b7} {} {img_word}, {} {txt_word}",
                        images.len(),
                        texts.len()
                    ),
                }
            }
        }
    }

    pub fn from_paths<P: AsRef<Path>>(paths: &[P]) -> Self {
        let candidates: Vec<DroppedCandidate> = paths
            .iter()
            .map(|p| DroppedCandidate::from_path(p.as_ref()))
            .collect();
        Self::from_candidates(&candidates)
    }

    /// Image-only preview used by the Home composer, which accepts only images.
    pub fn images_only_from_paths<P: AsRef<Path>>(paths: &[P]) -> Self {
        let candidates: Vec<DroppedCandidate> = paths
            .iter()
            .map(|p| DroppedCandidate::from_path_images_only(p.as_ref()))
            .collect();
        let images = candidates.iter().filter(|c| c.is_image()).count();
        let skipped = candidates.len().saturating_sub(images);
        if images == 0 {
            let subject = if candidates.len() == 1 {
                candidates[0]
                    .name
                    .clone()
                    .unwrap_or_else(|| "this file".to_string())
            } else {
                format!("{} files", candidates.len())
            };
            Self {
                verdict: DropVerdict::Refused,
                content_kind: DropContentKind::None,
                caption: format!("Can't attach {subject}"),
                reason: "\u{00b7} PNG, JPEG, GIF or WebP only".to_string(),
            }
        } else if skipped > 0 {
            Self {
                verdict: DropVerdict::Mixed,
                content_kind: DropContentKind::Images,
                caption: format!("Attach {images}"),
                reason: format!("\u{00b7} skip {skipped}"),
            }
        } else if images == 1 {
            let name = candidates[0]
                .name
                .clone()
                .unwrap_or_else(|| "1 image".to_string());
            Self {
                verdict: DropVerdict::Attach,
                content_kind: DropContentKind::Images,
                caption: format!("Drop to attach {name}"),
                reason: String::new(),
            }
        } else {
            Self {
                verdict: DropVerdict::Attach,
                content_kind: DropContentKind::Images,
                caption: format!("Drop to attach {images} images"),
                reason: String::new(),
            }
        }
    }

    pub fn raw_image(suggested_name: Option<String>) -> Self {
        Self::from_candidates(&[DroppedCandidate::raw_image(suggested_name)])
    }

    pub fn attaches_anything(&self) -> bool {
        self.verdict != DropVerdict::Refused
    }
}

/// Visual drag feedback overlay mounted ONLY inside `AgentChatSurface`:
/// - `outline_box`: 2 px inset border over the conversation body (never editor panes).
/// - `caption_pill`: floating capsule at the composer's top edge.
pub struct ConversationDropOverlay {
    outline_box: gtk::Box,
    caption_pill: gtk::Box,
    caption_icon: gtk::Image,
    caption_label: gtk::Label,
    reason_label: gtk::Label,
    state: Rc<RefCell<OverlayState>>,
}

#[derive(Default)]
struct OverlayState {
    preview: Option<ConversationDropPreview>,
    flash_timer: Option<glib::SourceId>,
    flashing: bool,
    acceptable_drops: HashSet<u32>,
    next_drop_id: u32,
}

impl ConversationDropOverlay {
    pub fn new() -> Self {
        let outline_box = gtk::Box::builder()
            .hexpand(true)
            .vexpand(true)
            .halign(gtk::Align::Fill)
            .valign(gtk::Align::Fill)
            .can_target(false)
            .focusable(false)
            .visible(false)
            .accessible_role(gtk::AccessibleRole::Presentation)
            .css_classes(["minga-drop-outline"])
            .build();

        let caption_pill = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .halign(gtk::Align::Center)
            .valign(gtk::Align::End)
            .margin_bottom(metrics::spacing::SM as i32)
            .can_target(false)
            .focusable(false)
            .visible(false)
            .accessible_role(gtk::AccessibleRole::Presentation)
            .css_classes(["minga-drop-caption"])
            .build();

        let caption_icon = gtk::Image::builder()
            .icon_name("image-x-generic-symbolic")
            .pixel_size(12)
            .valign(gtk::Align::Center)
            .css_classes(["minga-muted"])
            .build();
        let caption_label = gtk::Label::builder()
            .single_line_mode(true)
            .css_classes(["minga-text-body"])
            .build();
        let reason_label = gtk::Label::builder()
            .single_line_mode(true)
            .visible(false)
            .css_classes(["minga-text-body", "minga-muted"])
            .build();
        caption_pill.append(&caption_icon);
        caption_pill.append(&caption_label);
        caption_pill.append(&reason_label);

        Self {
            outline_box,
            caption_pill,
            caption_icon,
            caption_label,
            reason_label,
            state: Rc::new(RefCell::new(OverlayState::default())),
        }
    }

    /// Overlay box spanning the entire conversation split (mount on `AgentChatSurface`'s outer overlay).
    pub fn outline_widget(&self) -> &gtk::Box {
        &self.outline_box
    }

    /// Caption pill positioned directly above the composer's top edge (mount on `upper_overlay`).
    pub fn caption_widget(&self) -> &gtk::Box {
        &self.caption_pill
    }

    /// Allocates the next nonzero `drop_id` and records whether the preview considered it acceptable.
    pub fn next_drop_id(&self, acceptable: bool) -> u32 {
        self.next_drop_id_with_mask(0, acceptable)
    }

    /// Allocates the next nonzero `drop_id` OR'd with `mask` (disjoint drop namespaces) and records acceptability.
    pub fn next_drop_id_with_mask(&self, mask: u32, acceptable: bool) -> u32 {
        let mut state = self.state.borrow_mut();
        state.next_drop_id = (state.next_drop_id.wrapping_add(1) & 0x3FFF_FFFF).max(1);
        let id = mask | state.next_drop_id;
        if acceptable {
            state.acceptable_drops.insert(id);
        }
        id
    }

    /// Current drag preview, if any.
    pub fn preview(&self) -> Option<ConversationDropPreview> {
        self.state.borrow().preview.clone()
    }

    /// Whether the error refusal flash is currently visible.
    pub fn is_flashing(&self) -> bool {
        self.state.borrow().flashing
    }

    /// Shows or updates the drag preview outline and caption.
    pub fn show(&self, preview: ConversationDropPreview) {
        {
            let mut state = self.state.borrow_mut();
            if let Some(timer) = state.flash_timer.take() {
                timer.remove();
            }
            state.flashing = false;
            if state.preview.as_ref() == Some(&preview) {
                return;
            }
            state.preview = Some(preview.clone());
        }
        self.outline_box.remove_css_class("minga-drop-flash");
        if preview.attaches_anything() {
            self.outline_box
                .remove_css_class("minga-drop-outline-error");
            self.caption_pill
                .remove_css_class("minga-drop-caption-error");
            let icon_name = match preview.content_kind {
                DropContentKind::Images | DropContentKind::None => "image-x-generic-symbolic",
                DropContentKind::Text => "text-x-generic-symbolic",
                DropContentKind::Mixed => "mail-attachment-symbolic",
            };
            self.caption_icon.set_icon_name(Some(icon_name));
            self.caption_icon.set_visible(true);
        } else {
            self.outline_box.add_css_class("minga-drop-outline-error");
            self.caption_pill.add_css_class("minga-drop-caption-error");
            self.caption_icon.set_visible(false);
        }
        self.caption_label.set_label(&preview.caption);
        if preview.reason.is_empty() {
            self.reason_label.set_label("");
            self.reason_label.set_visible(false);
        } else {
            self.reason_label.set_label(&preview.reason);
            self.reason_label.set_visible(true);
        }
        self.outline_box.set_visible(true);
        self.caption_pill.set_visible(true);
    }

    /// Clears the active drag preview outline and caption.
    pub fn clear(&self) {
        let had = self.state.borrow_mut().preview.take().is_some();
        if had {
            self.caption_pill.set_visible(false);
            if !self.state.borrow().flashing {
                self.outline_box.set_visible(false);
                self.outline_box
                    .remove_css_class("minga-drop-outline-error");
            }
        }
    }

    /// Flashes the conversation outline once in the error colour (`ConversationDropOverlay.runRefusalFlash`).
    /// When `gtk-enable-animations` is false (Reduce Motion), shows a steady outline with no CSS animation for 300 ms.
    pub fn flash_refusal(&self) {
        {
            let mut state = self.state.borrow_mut();
            if let Some(timer) = state.flash_timer.take() {
                timer.remove();
            }
            state.flashing = true;
        }
        self.outline_box.add_css_class("minga-drop-outline-error");
        let reduced = style::reduce_motion();
        if reduced {
            self.outline_box.remove_css_class("minga-drop-flash");
        } else {
            self.outline_box.remove_css_class("minga-drop-flash");
            self.outline_box.add_css_class("minga-drop-flash");
        }
        self.outline_box.set_visible(true);

        let duration = if reduced {
            Duration::from_millis(300)
        } else {
            Duration::from_millis(360)
        };
        let outline_weak = self.outline_box.downgrade();
        let state_ref = Rc::clone(&self.state);
        let timer = glib::timeout_add_local_once(duration, move || {
            let mut st = state_ref.borrow_mut();
            st.flash_timer = None;
            st.flashing = false;
            let keep_preview = st.preview.is_some();
            drop(st);
            if let Some(outline) = outline_weak.upgrade() {
                outline.remove_css_class("minga-drop-flash");
                if !keep_preview {
                    outline.remove_css_class("minga-drop-outline-error");
                    outline.set_visible(false);
                }
            }
        });
        self.state.borrow_mut().flash_timer = Some(timer);
    }

    /// Handles `Effect::DropResult`: flashes on unexpected refusal and announces the BEAM's sentence via Orca.
    pub fn handle_drop_result(
        &self,
        announce_widget: &(impl IsA<gtk::Widget> + IsA<gtk::Accessible>),
        result: &GuiDropResult,
    ) {
        let was_acceptable = self
            .state
            .borrow_mut()
            .acceptable_drops
            .remove(&result.drop_id);
        if was_acceptable && result.outcome == DropOutcome::Refused {
            self.flash_refusal();
        }
        let text = crate::editor::columns::checked_text(&result.announcement);
        if !text.is_empty() {
            announce_widget.announce(text.as_ref(), gtk::AccessibleAnnouncementPriority::High);
        }
    }

    /// Clears pending drop state on reconnect.
    pub fn reset(&self) {
        self.clear();
        let mut state = self.state.borrow_mut();
        if let Some(timer) = state.flash_timer.take() {
            timer.remove();
        }
        state.flashing = false;
        state.acceptable_drops.clear();
        self.outline_box.remove_css_class("minga-drop-flash");
        self.outline_box
            .remove_css_class("minga-drop-outline-error");
        self.outline_box.set_visible(false);
    }
}

impl Default for ConversationDropOverlay {
    fn default() -> Self {
        Self::new()
    }
}

/// Builds the `gdk::ContentFormats` accepted by the conversation drop target:
/// `gdk::FileList`, `text/uri-list`, raw PNG/WebP/GIF/JPEG MIME types, and `gdk::Texture`.
pub fn conversation_drop_formats() -> gdk::ContentFormats {
    let mut builder = gdk::ContentFormatsBuilder::new()
        .add_type(gdk::FileList::static_type())
        .add_mime_type("text/uri-list");
    for mime in RAW_IMAGE_MIMES {
        builder = builder.add_mime_type(mime);
    }
    builder = builder.add_type(gdk::Texture::static_type());
    builder.build()
}

/// Picks the best raw image MIME type offered by `formats`, in preference order.
pub fn preferred_raw_image_mime(formats: &gdk::ContentFormats) -> Option<&'static str> {
    RAW_IMAGE_MIMES
        .iter()
        .copied()
        .find(|mime| formats.contain_mime_type(mime))
}

/// Whether `formats` offers a `gdk::Texture` (for clipboards without a compressed image MIME type).
pub fn offers_texture(formats: &gdk::ContentFormats) -> bool {
    formats.contains_type(gdk::Texture::static_type())
}

/// Whether the committed agent chat and chrome state admit a composer clipboard paste.
/// Mirrors `FocusOwner.buffer_edit_target/1 == :composer` on the BEAM, including blocking while Agent Help or Subagent Peek owns input.
pub fn is_composer_paste_target(
    chrome: &crate::shell::chrome::Chrome,
    chat: &minga_model::conversation::Chat,
) -> bool {
    if chrome.is_open(crate::surface::SurfaceKind::AgentHelp) {
        return false;
    }
    let peek_focused = chrome
        .subagent_peek()
        .is_some_and(|p| p.panes.first().is_some_and(|pane| pane.flags & 0x01 != 0));
    if peek_focused {
        return false;
    }
    let focus_is_agent = chrome.focus().is_some_and(|f| f.surface == 2);
    focus_is_agent && chat.visible && chat.input_focused
}

/// Tracks whether the focused composer is in CUA mode from its BEAM-authored `composer_hints`, matching macOS `AgentChatState.lastFocusedComposerIsVim`.
pub fn composer_is_cua_from_hints(chat: &minga_model::conversation::Chat, previous: bool) -> bool {
    if !chat.visible {
        return false;
    }
    if chat.completion.is_none() && !chat.composer_hints.is_empty() {
        return !chat.composer_hints.iter().any(|h| {
            (h.keys == b"esc" && h.action == b"normal") || (h.keys == b"i" && h.action == b"insert")
        });
    }
    previous
}

/// Acquires clipboard text first; when empty and `can_paste_image()` holds, reads a raw image MIME or `gdk::Texture` asynchronously without blocking the GTK main loop.
pub fn acquire_clipboard_paste(
    clipboard: &gdk::Clipboard,
    on_text: impl FnOnce(&str) + 'static,
    can_paste_image: impl Fn() -> bool + 'static,
    on_image: impl FnOnce(&str, &[u8]) + 'static,
    on_refused: impl FnOnce(&str) + 'static,
) {
    let clipboard_for_img = clipboard.clone();
    clipboard.read_text_async(None::<&gio::Cancellable>, move |text| {
        if let Ok(Some(text)) = text
            && !text.is_empty()
        {
            on_text(&text);
            return;
        }
        if !can_paste_image() {
            return;
        }
        let formats = clipboard_for_img.formats();
        if let Some(mime) = preferred_raw_image_mime(&formats) {
            clipboard_for_img.read_async(
                &[mime],
                glib::Priority::DEFAULT,
                None::<&gio::Cancellable>,
                move |res| {
                    if let Ok((stream, resolved_mime)) = res {
                        let media_type = resolved_mime.to_string();
                        read_stream_capped(stream, move |bytes_res| {
                            if !can_paste_image() {
                                return;
                            }
                            if let Ok(bytes) = bytes_res {
                                on_image(&media_type, &bytes);
                            }
                        });
                    }
                },
            );
        } else if offers_texture(&formats) {
            clipboard_for_img.read_texture_async(None::<&gio::Cancellable>, move |res| {
                if !can_paste_image() {
                    return;
                }
                if let Ok(Some(texture)) = res {
                    if let Err(msg) = validate_texture_dimensions(texture.width(), texture.height())
                    {
                        on_refused(&msg);
                        return;
                    }
                    let bytes = texture.save_to_png_bytes();
                    on_image("image/png", bytes.as_ref());
                }
            });
        }
    });
}

/// Preflight guard for clipboard `gdk::Texture` dimensions before PNG encoding (matches the 16384 px / 67M px limits).
pub fn validate_texture_dimensions(width: i32, height: i32) -> Result<(), String> {
    const MAX_DIM: i64 = 16_384;
    const MAX_PIXELS: i64 = 67_108_864;
    if width <= 0 || height <= 0 {
        return Err("Not attached: clipboard image is empty".to_string());
    }
    let w = i64::from(width);
    let h = i64::from(height);
    if w > MAX_DIM || h > MAX_DIM {
        return Err(format!(
            "Not attached: image (image dimensions ({w}x{h}) exceed the {MAX_DIM}px limit)"
        ));
    }
    if w * h > MAX_PIXELS {
        return Err(format!(
            "Not attached: image (image decoded working memory ({w}x{h}) exceeds the 300 MiB safety limit)"
        ));
    }
    Ok(())
}

/// Reads up to `MAX_DROP_IMAGE_BYTES + 1` bytes asynchronously from `stream` without blocking the GTK main loop.
pub fn read_stream_capped(
    stream: gio::InputStream,
    on_done: impl FnOnce(Result<Vec<u8>, glib::Error>) + 'static,
) {
    let cap = MAX_DROP_IMAGE_BYTES + 1;
    let buf = Rc::new(RefCell::new(Vec::<u8>::new()));
    let cb = Rc::new(RefCell::new(Some(on_done)));
    read_next_chunk(stream, cap, buf, cb);
}

fn read_next_chunk<F: FnOnce(Result<Vec<u8>, glib::Error>) + 'static>(
    stream: gio::InputStream,
    cap: usize,
    buf: Rc<RefCell<Vec<u8>>>,
    cb: Rc<RefCell<Option<F>>>,
) {
    let remaining = cap.saturating_sub(buf.borrow().len());
    if remaining == 0 {
        if let Some(done) = cb.borrow_mut().take() {
            done(Ok(std::mem::take(&mut *buf.borrow_mut())));
        }
        return;
    }
    let chunk_size = remaining.min(64 * 1024);
    let stream_next = stream.clone();
    stream.read_bytes_async(
        chunk_size,
        glib::Priority::DEFAULT,
        None::<&gio::Cancellable>,
        move |res| match res {
            Ok(bytes) => {
                if bytes.is_empty() {
                    if let Some(done) = cb.borrow_mut().take() {
                        done(Ok(std::mem::take(&mut *buf.borrow_mut())));
                    }
                    return;
                }
                buf.borrow_mut().extend_from_slice(bytes.as_ref());
                if buf.borrow().len() >= cap {
                    if let Some(done) = cb.borrow_mut().take() {
                        done(Ok(std::mem::take(&mut *buf.borrow_mut())));
                    }
                } else {
                    read_next_chunk(stream_next, cap, buf, cb);
                }
            }
            Err(err) => {
                if let Some(done) = cb.borrow_mut().take() {
                    done(Err(err));
                }
            }
        },
    );
}

/// Checks whether `raw` fits within the 25 MB raw image drop limit, returning a user-facing refusal sentence if not.
pub fn validate_raw_image_bytes(data: &[u8], suggested_name: &str) -> Result<(), String> {
    if data.is_empty() {
        return Err("Not attached: dropped image data is empty".to_string());
    }
    if data.len() > MAX_DROP_IMAGE_BYTES {
        let name = if suggested_name.is_empty() {
            "image"
        } else {
            suggested_name
        };
        return Err(format!(
            "Not attached: {name} is {}, the limit is 25 MB",
            format_megabytes(data.len())
        ));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preview_captions_match_macos_for_single_multi_mixed_refused_and_raw() {
        let single = ConversationDropPreview::from_paths(&["/tmp/shot.PNG"]);
        assert_eq!(single.verdict, DropVerdict::Attach);
        assert_eq!(single.caption, "Drop to attach shot.PNG");
        assert!(single.reason.is_empty());

        let multi = ConversationDropPreview::from_paths(&["/tmp/a.png", "/tmp/b.webp"]);
        assert_eq!(multi.verdict, DropVerdict::Attach);
        assert_eq!(multi.caption, "Drop to attach 2 images");

        let mixed_supported =
            ConversationDropPreview::from_paths(&["/tmp/a.png", "/tmp/notes.txt"]);
        assert_eq!(mixed_supported.verdict, DropVerdict::Attach);
        assert_eq!(mixed_supported.content_kind, DropContentKind::Mixed);
        assert_eq!(mixed_supported.caption, "Drop to attach 2 files");
        assert_eq!(mixed_supported.reason, "\u{00b7} 1 image, 1 text snapshot");

        let single_text = ConversationDropPreview::from_paths(&["/tmp/notes.txt"]);
        assert_eq!(single_text.verdict, DropVerdict::Attach);
        assert_eq!(single_text.content_kind, DropContentKind::Text);
        assert_eq!(single_text.caption, "Drop to attach notes.txt");
        assert_eq!(single_text.reason, "\u{00b7} Text snapshot");

        let mixed =
            ConversationDropPreview::from_paths(&["/tmp/a.png", "/tmp/b.jpg", "/tmp/notes.bmp"]);
        assert_eq!(mixed.verdict, DropVerdict::Mixed);
        assert_eq!(mixed.caption, "Attach 2");
        assert_eq!(mixed.reason, "\u{00b7} skip 1");

        let refused_one = ConversationDropPreview::from_paths(&["/tmp/notes.bmp"]);
        assert_eq!(refused_one.verdict, DropVerdict::Refused);
        assert!(!refused_one.attaches_anything());
        assert_eq!(refused_one.caption, "Can't attach notes.bmp");
        assert_eq!(
            refused_one.reason,
            "\u{00b7} Images or UTF-8 text files only"
        );

        let refused_many = ConversationDropPreview::from_paths(&["/tmp/a.bmp", "/tmp/b.pdf"]);
        assert_eq!(refused_many.caption, "Can't attach 2 files");

        let home_refused = ConversationDropPreview::images_only_from_paths(&["/tmp/notes.txt"]);
        assert_eq!(home_refused.verdict, DropVerdict::Refused);
        assert_eq!(home_refused.reason, "\u{00b7} PNG, JPEG, GIF or WebP only");

        let raw_unnamed = ConversationDropPreview::raw_image(None);
        assert_eq!(raw_unnamed.verdict, DropVerdict::Attach);
        assert_eq!(raw_unnamed.caption, "Drop to attach 1 image");

        let raw_named = ConversationDropPreview::raw_image(Some("chart.png".into()));
        assert_eq!(raw_named.caption, "Drop to attach chart.png");
    }

    #[test]
    fn suggested_name_extracts_clean_filename_from_web_or_file_uri() {
        assert_eq!(
            suggested_name_from_uri("https://example.com/img/cat.png?v=2#top"),
            Some("cat.png".into())
        );
        assert_eq!(suggested_name_from_uri("https://example.com/"), None);
        assert_eq!(suggested_name_from_uri("   "), None);
    }

    #[test]
    fn raw_image_size_validation_enforces_twenty_five_megabyte_cap() {
        assert!(validate_raw_image_bytes(&[1, 2, 3], "a.png").is_ok());
        let six_mb = vec![0x89u8; 6 * 1024 * 1024];
        assert!(validate_raw_image_bytes(&six_mb, "retina.png").is_ok());
        assert!(validate_raw_image_bytes(&[], "a.png").is_err());
        let oversized = vec![0u8; MAX_DROP_IMAGE_BYTES + 1];
        let err = validate_raw_image_bytes(&oversized, "huge.png").unwrap_err();
        assert!(err.contains("huge.png") && err.contains("25 MB"));
    }

    #[test]
    fn texture_dimension_preflight_enforces_empty_dim_and_pixel_limits() {
        assert!(validate_texture_dimensions(64, 32).is_ok());
        assert!(validate_texture_dimensions(16_384, 4_096).is_ok());
        assert!(validate_texture_dimensions(0, 32).is_err());
        let wide = validate_texture_dimensions(17_000, 64).unwrap_err();
        assert!(wide.contains("16384px limit"));
        let huge = validate_texture_dimensions(10_000, 10_000).unwrap_err();
        assert!(huge.contains("300 MiB safety limit"));
    }

    #[test]
    fn composer_is_cua_from_hints_tracks_cua_and_vim_across_completion_popups() {
        use minga_model::conversation::Chat;
        use minga_wire::generated::messages::ComposerHint;
        use minga_wire::hand::gui_agent_chat::{CompletionList, CompletionTrigger};

        let hint = |keys: &[u8], action: &[u8]| ComposerHint {
            keys: keys.to_vec(),
            action: action.to_vec(),
        };

        let mut chat = Chat {
            visible: true,
            composer_hints: vec![
                hint("↩".as_bytes(), b"send"),
                hint("⌥↩".as_bytes(), b"new line"),
            ],
            ..Chat::default()
        };
        assert!(composer_is_cua_from_hints(&chat, false));

        // Completion popup replaces hints with esc/close; previous CUA/Vim state is retained.
        chat.completion = Some(CompletionList {
            kind: CompletionTrigger::Slash,
            selected: 0,
            anchor_line: 0,
            anchor_col: 0,
            candidates: Vec::new(),
            note: Vec::new(),
        });
        chat.composer_hints = vec![hint(b"esc", b"close")];
        assert!(composer_is_cua_from_hints(&chat, true));
        assert!(!composer_is_cua_from_hints(&chat, false));

        // Vim hints flip back to false.
        chat.completion = None;
        chat.composer_hints = vec![hint("↩".as_bytes(), b"send"), hint(b"esc", b"normal")];
        assert!(!composer_is_cua_from_hints(&chat, true));

        // Hidden chat resets to false.
        chat.visible = false;
        assert!(!composer_is_cua_from_hints(&chat, true));
    }
}
