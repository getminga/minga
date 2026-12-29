//! Image preview popover (`GtkPopover` + `GtkPicture`) and inline message image capsules
//! for the GTK4 composer, transcript, and queue (#5300).
//!
//! Matches macOS `ImagePreviewPopover.swift` and `ImageAttachmentCapsule.swift`:
//! - Preview fits within `320 × 240 pt` and is never upscaled.
//! - Anchors away from the cursor line so the popover never covers the caret row.
//! - Hover opens after 400 ms, closes after a 150 ms grace period unless the pointer enters
//!   the popover, and closes immediately on any key, scroll, or marker removal.
//! - Keyboard `K` (`gui_inline_object_preview`) opens with focus: `Return` opens, `x` removes,
//!   and `Escape` (or any other key) dismisses.
//! - Sent transcript and queued messages render each inline image as a pill capsule using the
//!   shared [`AssetCache`], with `"(no longer available)"` fallback when the stored copy is missing.

use std::cell::RefCell;
use std::rc::Rc;
use std::time::Duration;

use gtk::prelude::*;
use gtk::{gdk, glib, pango};
use gtk4 as gtk;
use minga_wire::outbound::{GuiAction, SINGLETON_OFFER, SURFACE_MESSAGE_IMAGES};

use crate::assets::{
    AssetCache, DecodedAssetImage, MAX_PREVIEW_HEIGHT, MAX_PREVIEW_WIDTH, MessageImageAttachment,
    MessageImageSurface, MessageSegment, caption_for_label, display_filename, format_details,
    split_message_images,
};
use crate::style::metrics;
use crate::surface::IntentSink;

/// Hover rest delay before opening the preview popover (`400 ms`, matching macOS).
pub const PREVIEW_HOVER_DELAY_MS: u64 = 400;
/// Grace period after pointer leaves capsule or popover before closing (`150 ms`, matching macOS).
pub const PREVIEW_DISMISS_GRACE_MS: u64 = 150;

/// Computes `(anchor_rect, preferred_position)` so the preview popover never covers the cursor row,
/// matching `EditorNSView.inlineObjectPreviewAnchor`.
pub fn preview_anchor(
    marker: gdk::Rectangle,
    caret: Option<gdk::Rectangle>,
) -> (gdk::Rectangle, gtk::PositionType) {
    let Some(caret) = caret else {
        return (marker, gtk::PositionType::Top);
    };
    let min_y = marker.y().min(caret.y());
    let max_y = (marker.y() + marker.height()).max(caret.y() + caret.height());
    let rect = gdk::Rectangle::new(
        marker.x(),
        min_y,
        marker.width().max(1),
        (max_y - min_y).max(1),
    );
    let caret_mid_y = f64::from(caret.y()) + f64::from(caret.height()) * 0.5;
    let position = if caret_mid_y < f64::from(marker.y()) {
        gtk::PositionType::Bottom
    } else {
        gtk::PositionType::Top
    };
    (rect, position)
}

/// Computes `(width, height)` for the preview `GtkPicture`, fitted within `320 × 240` without upscaling.
pub fn preview_picture_size(decoded: &DecodedAssetImage) -> (i32, i32) {
    let w = decoded.preview.width().clamp(1, MAX_PREVIEW_WIDTH);
    let h = decoded.preview.height().clamp(1, MAX_PREVIEW_HEIGHT);
    (w, h)
}

/// Content spec for showing an image preview popover.
#[derive(Clone, Debug)]
pub struct PreviewContent {
    pub object_id: Option<u32>,
    pub sha256: Option<String>,
    pub filename: String,
    pub details: String,
    pub preview: Option<gdk::Texture>,
    pub preview_size: Option<(i32, i32)>,
    pub focused: bool,
    pub has_remove: bool,
}

type ActionCallback = Rc<dyn Fn()>;

#[derive(Default)]
struct PopoverState {
    active_object_id: Option<u32>,
    active_window_id: Option<u16>,
    active_sha256: Option<String>,
    active_message_key: Option<(MessageImageSurface, u64, String)>,
    fallback_label: String,
    fallback_details: String,
    focused: bool,
    popover_hovered: bool,
    capsule_hovered: bool,
    hover_timer: Option<glib::SourceId>,
    on_open: Option<ActionCallback>,
    on_remove: Option<ActionCallback>,
    on_dismiss_focus: Option<ActionCallback>,
}

/// Reusable GTK4 preview popover anchored to an editor capsule or message pill.
pub struct ImagePreviewPopover {
    popover: gtk::Popover,
    picture_wrap: gtk::Box,
    picture: gtk::Picture,
    filename_label: gtk::Label,
    details_label: gtk::Label,
    open_btn: gtk::Button,
    remove_btn: gtk::Button,
    state: Rc<RefCell<PopoverState>>,
    cache_listener: RefCell<Option<(AssetCache, u64)>>,
}

impl ImagePreviewPopover {
    pub fn new(parent: &impl IsA<gtk::Widget>) -> Rc<Self> {
        let content = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::SM as i32)
            .css_classes(["minga-image-preview-content"])
            .build();

        let picture = gtk::Picture::builder()
            .content_fit(gtk::ContentFit::Contain)
            .can_shrink(true)
            .build();
        let picture_wrap = gtk::Box::builder()
            .overflow(gtk::Overflow::Hidden)
            .halign(gtk::Align::Start)
            .visible(false)
            .css_classes(["minga-image-preview-picture"])
            .build();
        picture_wrap.append(&picture);

        let text_col = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::HAIRLINE as i32)
            .build();
        let filename_label = gtk::Label::builder()
            .xalign(0.0)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::Middle)
            .max_width_chars(36)
            .css_classes(["minga-text-body", "minga-semibold"])
            .build();
        let details_label = gtk::Label::builder()
            .xalign(0.0)
            .single_line_mode(true)
            .css_classes(["minga-text-caption", "minga-muted"])
            .build();
        text_col.append(&filename_label);
        text_col.append(&details_label);

        let actions = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .build();

        let open_btn = build_action_button("Open", "\u{21a9}", "Open image");
        let remove_btn = build_action_button("Remove", "x", "Remove image");
        actions.append(&open_btn);
        actions.append(&remove_btn);

        content.append(&picture_wrap);
        content.append(&text_col);
        content.append(&actions);

        let popover = gtk::Popover::builder()
            .child(&content)
            .has_arrow(false)
            .autohide(false)
            .position(gtk::PositionType::Top)
            .css_classes(["minga-image-preview-popover"])
            .build();
        popover.set_parent(parent);

        let state = Rc::new(RefCell::new(PopoverState::default()));
        let this = Rc::new(Self {
            popover,
            picture_wrap,
            picture,
            filename_label,
            details_label,
            open_btn,
            remove_btn,
            state,
            cache_listener: RefCell::new(None),
        });

        // Button clicks
        {
            let weak = Rc::downgrade(&this);
            this.open_btn.connect_clicked(move |_| {
                if let Some(pop) = weak.upgrade() {
                    pop.trigger_open();
                }
            });
        }
        {
            let weak = Rc::downgrade(&this);
            this.remove_btn.connect_clicked(move |_| {
                if let Some(pop) = weak.upgrade() {
                    pop.trigger_remove();
                }
            });
        }

        // Hover tracking on the popover body so moving from capsule into popover keeps it open.
        {
            let motion = gtk::EventControllerMotion::new();
            let weak_enter = Rc::downgrade(&this);
            motion.connect_enter(move |_, _, _| {
                if let Some(pop) = weak_enter.upgrade() {
                    let mut st = pop.state.borrow_mut();
                    st.popover_hovered = true;
                    if let Some(timer) = st.hover_timer.take() {
                        timer.remove();
                    }
                }
            });
            let weak_leave = Rc::downgrade(&this);
            motion.connect_leave(move |_| {
                if let Some(pop) = weak_leave.upgrade() {
                    let should_dismiss = {
                        let mut st = pop.state.borrow_mut();
                        st.popover_hovered = false;
                        !st.focused && !st.capsule_hovered
                    };
                    if should_dismiss {
                        pop.schedule_dismiss();
                    }
                }
            });
            content.add_controller(motion);
        }

        // Keyboard controller when opened with focus (`K`): Return opens, x removes, Escape dismisses.
        {
            let keys = gtk::EventControllerKey::new();
            keys.set_propagation_phase(gtk::PropagationPhase::Capture);
            let weak = Rc::downgrade(&this);
            keys.connect_key_pressed(move |_, keyval, _, mods| {
                let Some(pop) = weak.upgrade() else {
                    return glib::Propagation::Proceed;
                };
                if !pop.is_visible() {
                    return glib::Propagation::Proceed;
                }
                if pop.handle_key(keyval, mods) {
                    glib::Propagation::Stop
                } else {
                    glib::Propagation::Proceed
                }
            });
            this.popover.add_controller(keys);
        }

        // Clean up state when popover closes externally (e.g. parent hidden or autohide).
        {
            let weak = Rc::downgrade(&this);
            this.popover.connect_closed(move |_| {
                if let Some(pop) = weak.upgrade() {
                    let restore = {
                        let mut st = pop.state.borrow_mut();
                        if let Some(timer) = st.hover_timer.take() {
                            timer.remove();
                        }
                        let was_focused = st.focused;
                        st.active_object_id = None;
                        st.active_window_id = None;
                        st.active_sha256 = None;
                        st.active_message_key = None;
                        st.focused = false;
                        st.popover_hovered = false;
                        if was_focused {
                            st.on_dismiss_focus.clone()
                        } else {
                            None
                        }
                    };
                    pop.popover.remove_css_class("minga-image-preview-focused");
                    if let Some(cb) = restore {
                        cb();
                    }
                }
            });
        }

        this
    }

    /// Subscribes to `cache` so an already-open popover updates immediately when decoding finishes.
    pub fn bind_cache(self: &Rc<Self>, cache: AssetCache) {
        let weak = Rc::downgrade(self);
        let id = cache.connect_changed(move |cache| {
            if let Some(pop) = weak.upgrade() {
                pop.refresh_from_cache(cache);
            }
        });
        if let Some((old_cache, old_id)) = self.cache_listener.borrow_mut().replace((cache, id)) {
            old_cache.disconnect_changed(old_id);
        }
    }

    pub fn popover(&self) -> &gtk::Popover {
        &self.popover
    }

    pub fn is_visible(&self) -> bool {
        self.popover.is_visible()
    }

    pub fn is_focused(&self) -> bool {
        self.state.borrow().focused && self.popover.is_visible()
    }

    pub fn active_object_id(&self) -> Option<u32> {
        self.is_visible()
            .then(|| self.state.borrow().active_object_id)
            .flatten()
    }

    pub fn filename_text(&self) -> String {
        self.filename_label.text().to_string()
    }

    pub fn details_text(&self) -> String {
        self.details_label.text().to_string()
    }

    pub fn has_picture(&self) -> bool {
        self.picture_wrap.is_visible()
    }

    pub fn picture_size_request(&self) -> (i32, i32) {
        let (_, nat) = self.picture.preferred_size();
        (nat.width(), nat.height())
    }

    /// Returns whether the focused preview is currently open for this exact message attachment.
    pub fn is_showing_message(
        &self,
        surface: MessageImageSurface,
        message_id: u64,
        sha256: &str,
    ) -> bool {
        if !self.is_visible() {
            return false;
        }
        let st = self.state.borrow();
        st.focused
            && st
                .active_message_key
                .as_ref()
                .is_some_and(|(s, id, sha)| *s == surface && *id == message_id && sha == sha256)
    }

    /// Shows the shared surface popover anchored to `anchor_widget` in the popover parent's coordinates.
    #[allow(clippy::too_many_arguments)]
    pub fn show_for_widget(
        &self,
        anchor_widget: &impl IsA<gtk::Widget>,
        message_key: (MessageImageSurface, u64, String),
        content: PreviewContent,
        fallback_label: String,
        fallback_details: String,
        on_open: ActionCallback,
    ) {
        let Some(parent) = self.popover.parent() else {
            return;
        };
        let rect = anchor_widget
            .compute_bounds(&parent)
            .map(|b| {
                gdk::Rectangle::new(
                    b.x().floor() as i32,
                    b.y().floor() as i32,
                    b.width().ceil().max(1.0) as i32,
                    b.height().ceil().max(1.0) as i32,
                )
            })
            .unwrap_or_else(|| {
                gdk::Rectangle::new(
                    0,
                    0,
                    anchor_widget.width().max(1),
                    anchor_widget.height().max(1),
                )
            });
        let parent_h = parent.height();
        let position = if parent_h > 0 && rect.y() + rect.height() / 2 < parent_h / 2 {
            gtk::PositionType::Bottom
        } else {
            gtk::PositionType::Top
        };
        self.show(
            rect,
            position,
            None,
            content,
            fallback_label,
            fallback_details,
            on_open,
            None,
            None,
        );
        self.state.borrow_mut().active_message_key = Some(message_key);
    }

    /// Shows the popover anchored to `anchor_rect` with `position`.
    #[allow(clippy::too_many_arguments)]
    pub fn show(
        &self,
        anchor_rect: gdk::Rectangle,
        position: gtk::PositionType,
        window_id: Option<u16>,
        content: PreviewContent,
        fallback_label: String,
        fallback_details: String,
        on_open: ActionCallback,
        on_remove: Option<ActionCallback>,
        on_dismiss_focus: Option<ActionCallback>,
    ) {
        // Flipping `autohide` unrealizes a realized popover (which can emit `closed`), so update it before installing the new state.
        self.popover.set_autohide(content.focused);
        {
            let mut st = self.state.borrow_mut();
            if let Some(timer) = st.hover_timer.take() {
                timer.remove();
            }
            st.active_object_id = content.object_id;
            st.active_window_id = window_id;
            st.active_sha256 = content.sha256.clone();
            st.active_message_key = None;
            st.fallback_label = fallback_label;
            st.fallback_details = fallback_details;
            st.focused = content.focused;
            st.on_open = Some(on_open);
            st.on_remove = on_remove;
            st.on_dismiss_focus = on_dismiss_focus;
        }

        self.apply_visuals(
            content.preview.as_ref(),
            content.preview_size,
            &content.filename,
            &content.details,
            content.has_remove,
            content.focused,
        );

        self.popover.set_position(position);
        self.popover.set_pointing_to(Some(&anchor_rect));
        self.popover.popup();
        if content.focused {
            self.open_btn.grab_focus();
        }
    }

    /// Updates capsule hover state for the composer's 400 ms open / 150 ms close schedule.
    pub fn set_capsule_hovered(
        self: &Rc<Self>,
        hovered: bool,
        object_id: Option<u32>,
        open_fn: impl FnOnce() + 'static,
    ) {
        let mut st = self.state.borrow_mut();
        st.capsule_hovered = hovered;
        if let Some(timer) = st.hover_timer.take() {
            timer.remove();
        }
        if hovered {
            if self.is_visible() && object_id.is_some() && st.active_object_id == object_id {
                return;
            }
            let weak = Rc::downgrade(self);
            let mut open_opt = Some(open_fn);
            let timer = glib::timeout_add_local_once(
                Duration::from_millis(PREVIEW_HOVER_DELAY_MS),
                move || {
                    if let Some(pop) = weak.upgrade() {
                        pop.state.borrow_mut().hover_timer = None;
                        if pop.state.borrow().capsule_hovered
                            && let Some(open) = open_opt.take()
                        {
                            open();
                        }
                    }
                },
            );
            st.hover_timer = Some(timer);
        } else if self.is_visible() && !st.focused && !st.popover_hovered {
            drop(st);
            self.schedule_dismiss();
        }
    }

    fn schedule_dismiss(self: &Rc<Self>) {
        let mut st = self.state.borrow_mut();
        if let Some(timer) = st.hover_timer.take() {
            timer.remove();
        }
        let weak = Rc::downgrade(self);
        let timer = glib::timeout_add_local_once(
            Duration::from_millis(PREVIEW_DISMISS_GRACE_MS),
            move || {
                if let Some(pop) = weak.upgrade() {
                    let close = {
                        let mut st = pop.state.borrow_mut();
                        st.hover_timer = None;
                        !st.focused && !st.capsule_hovered && !st.popover_hovered
                    };
                    if close {
                        pop.dismiss();
                    }
                }
            },
        );
        st.hover_timer = Some(timer);
    }

    /// Immediately dismisses the popover and cancels any pending hover timer.
    pub fn dismiss(&self) {
        {
            let mut st = self.state.borrow_mut();
            if let Some(timer) = st.hover_timer.take() {
                timer.remove();
            }
            st.capsule_hovered = false;
            st.popover_hovered = false;
        }
        if self.popover.is_visible() {
            self.popover.popdown();
        }
    }

    /// Handles a key press while the preview popover is visible. Returns `true` if consumed.
    pub fn handle_key(&self, keyval: gdk::Key, mods: gdk::ModifierType) -> bool {
        if !self.is_visible() {
            return false;
        }
        let focused = self.state.borrow().focused;
        if !focused {
            // Any key dismisses an unfocused hover popover without eating the key.
            self.dismiss();
            return false;
        }
        let ctrl_alt_super = mods.intersects(
            gdk::ModifierType::CONTROL_MASK
                | gdk::ModifierType::ALT_MASK
                | gdk::ModifierType::SUPER_MASK
                | gdk::ModifierType::META_MASK,
        );
        if matches!(
            keyval,
            gdk::Key::Tab | gdk::Key::ISO_Left_Tab | gdk::Key::space
        ) {
            return false;
        }
        if matches!(keyval, gdk::Key::Return | gdk::Key::KP_Enter) {
            if self.remove_btn.has_focus() && self.remove_btn.is_visible() {
                self.trigger_remove();
            } else {
                self.trigger_open();
            }
            return true;
        }
        if keyval == gdk::Key::Escape {
            self.dismiss();
            return true;
        }
        if !ctrl_alt_super && keyval == gdk::Key::x && self.remove_btn.is_visible() {
            self.trigger_remove();
            return true;
        }
        // Ignore pure modifier presses; any other key dismisses the popover.
        if matches!(
            keyval,
            gdk::Key::Shift_L
                | gdk::Key::Shift_R
                | gdk::Key::Control_L
                | gdk::Key::Control_R
                | gdk::Key::Alt_L
                | gdk::Key::Alt_R
                | gdk::Key::Super_L
                | gdk::Key::Super_R
        ) {
            return false;
        }
        self.dismiss();
        false
    }

    pub fn trigger_open(&self) {
        let cb = self.state.borrow().on_open.clone();
        self.dismiss();
        if let Some(open) = cb {
            open();
        }
    }

    pub fn trigger_remove(&self) {
        let cb = self.state.borrow().on_remove.clone();
        self.dismiss();
        if let Some(remove) = cb {
            remove();
        }
    }

    fn refresh_from_cache(&self, cache: &AssetCache) {
        if !self.is_visible() {
            return;
        }
        let (window_id, object_id, sha256, fallback_label, fallback_details, has_remove, focused) = {
            let st = self.state.borrow();
            (
                st.active_window_id,
                st.active_object_id,
                st.active_sha256.clone(),
                st.fallback_label.clone(),
                st.fallback_details.clone(),
                st.on_remove.is_some(),
                st.focused,
            )
        };
        if let (Some(wid), Some(oid)) = (window_id, object_id) {
            let meta = cache.metadata(wid, oid);
            let decoded = meta.as_ref().and_then(|m| cache.image(&m.sha256));
            let filename = meta
                .as_ref()
                .map(|m| m.filename.clone())
                .unwrap_or(fallback_label);
            let details = meta
                .as_ref()
                .map(|m| format_details(decoded.as_ref(), &m.media_type, m.byte_size))
                .unwrap_or(fallback_details);
            let size = decoded.as_ref().map(preview_picture_size);
            self.apply_visuals(
                decoded.as_ref().map(|d| &d.preview),
                size,
                &filename,
                &details,
                has_remove,
                focused,
            );
        } else if let Some(sha) = sha256
            && let Some(decoded) = cache.image(&sha)
        {
            let size = Some(preview_picture_size(&decoded));
            let current_name = self.filename_label.text().to_string();
            let current_details = self.details_label.text().to_string();
            self.apply_visuals(
                Some(&decoded.preview),
                size,
                &current_name,
                &current_details,
                has_remove,
                focused,
            );
        }
    }

    fn apply_visuals(
        &self,
        preview: Option<&gdk::Texture>,
        size: Option<(i32, i32)>,
        filename: &str,
        details: &str,
        has_remove: bool,
        focused: bool,
    ) {
        let display = display_filename(filename);
        if let (Some(tex), Some((w, h))) = (preview, size)
            && w > 0
            && h > 0
        {
            self.picture.set_paintable(Some(tex));
            // Let `decoded.preview`'s intrinsic size (`<= 320x240`, never upscaled) drive the natural size while `can_shrink(true)` keeps minimum requisition at 0 so GTK 4.14's `gtk_popover_native_layout` does not auto-popdown when `GDK_ANCHOR_RESIZE` tightens the popup.
            self.picture.set_size_request(-1, -1);
            self.picture
                .update_property(&[gtk::accessible::Property::Label(&format!(
                    "Preview of {display}"
                ))]);
            self.picture_wrap.set_visible(true);
        } else {
            self.picture.set_paintable(None::<&gdk::Paintable>);
            self.picture_wrap.set_visible(false);
        }
        self.filename_label.set_label(display);
        self.details_label.set_label(details);
        self.remove_btn.set_visible(has_remove);
        if focused {
            self.popover.add_css_class("minga-image-preview-focused");
        } else {
            self.popover.remove_css_class("minga-image-preview-focused");
        }
    }
}

impl Drop for ImagePreviewPopover {
    fn drop(&mut self) {
        if let Some((cache, id)) = self.cache_listener.borrow_mut().take() {
            cache.disconnect_changed(id);
        }
        if let Some(timer) = self.state.borrow_mut().hover_timer.take() {
            timer.remove();
        }
        self.popover.unparent();
    }
}

fn build_action_button(label: &str, key_hint: &str, a11y_label: &str) -> gtk::Button {
    let row = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::XS as i32)
        .valign(gtk::Align::Center)
        .build();
    let title = gtk::Label::builder()
        .label(label)
        .single_line_mode(true)
        .css_classes(["minga-text-small", "minga-medium"])
        .build();
    let hint = gtk::Label::builder()
        .label(key_hint)
        .single_line_mode(true)
        .css_classes(["minga-text-small", "minga-muted"])
        .build();
    row.append(&title);
    row.append(&hint);
    let btn = gtk::Button::builder()
        .child(&row)
        .focus_on_click(false)
        .css_classes(["flat", "minga-image-preview-action"])
        .build();
    btn.set_cursor_from_name(Some("pointer"));
    btn.update_property(&[gtk::accessible::Property::Label(a11y_label)]);
    btn
}

/// Builds one interactive inline image pill capsule for a sent transcript message or queued message, sharing the surface's tint, thumbnail cache, and preview popover (`ImageAttachmentCapsule.swift`).
pub fn build_message_image_capsule(
    attachment: &MessageImageAttachment,
    surface: MessageImageSurface,
    message_id: u64,
    cache: &AssetCache,
    popover: &Rc<ImagePreviewPopover>,
    sink: &IntentSink,
) -> gtk::Widget {
    let decoded = attachment
        .available
        .then(|| cache.image(&attachment.sha256))
        .flatten();
    let caption = caption_for_label(&attachment.label);
    let display_label = if attachment.available {
        caption.clone()
    } else {
        format!("{caption} (no longer available)")
    };

    let row = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::XS as i32)
        .valign(gtk::Align::Center)
        .build();

    if let Some(img) = decoded.as_ref() {
        let thumb_wrap = gtk::Box::builder()
            .overflow(gtk::Overflow::Hidden)
            .width_request(12)
            .height_request(12)
            .valign(gtk::Align::Center)
            .css_classes(["minga-message-image-thumb"])
            .build();
        let pic = gtk::Picture::for_paintable(&img.thumbnail);
        pic.set_content_fit(gtk::ContentFit::Cover);
        pic.set_size_request(12, 12);
        thumb_wrap.append(&pic);
        row.append(&thumb_wrap);
    } else {
        let icon_name = if attachment.available {
            "image-x-generic-symbolic"
        } else {
            "dialog-warning-symbolic"
        };
        let icon = gtk::Image::builder()
            .icon_name(icon_name)
            .pixel_size(12)
            .valign(gtk::Align::Center)
            .css_classes(["minga-muted"])
            .build();
        row.append(&icon);
    }

    let lbl = gtk::Label::builder()
        .label(&display_label)
        .single_line_mode(true)
        .css_classes(["minga-text-small", "minga-medium"])
        .build();
    row.append(&lbl);

    let a11y_label = if attachment.available {
        let details = format_details(
            decoded.as_ref(),
            &attachment.media_type,
            attachment.byte_size,
        );
        format!("{caption}, {}, {details}", attachment.filename)
    } else {
        format!("{caption}, no longer available")
    };

    let btn = gtk::Button::builder()
        .child(&row)
        .can_focus(false)
        .focus_on_click(false)
        .sensitive(attachment.available)
        .css_classes(if attachment.available {
            vec!["minga-message-image-capsule"]
        } else {
            vec![
                "minga-message-image-capsule",
                "minga-message-image-capsule-missing",
            ]
        })
        .build();
    btn.update_property(&[gtk::accessible::Property::Label(&a11y_label)]);

    if attachment.available {
        btn.set_cursor_from_name(Some("pointer"));

        let att = attachment.clone();
        let cache_for_open = cache.clone();
        let sink_for_open = sink.clone();
        let btn_weak = btn.downgrade();
        let pop_ref = Rc::clone(popover);
        let open_popover = Rc::new(move |focused: bool| {
            let Some(button) = btn_weak.upgrade() else {
                return;
            };
            let decoded = cache_for_open.image(&att.sha256);
            let details = format_details(decoded.as_ref(), &att.media_type, att.byte_size);
            let preview_size = decoded.as_ref().map(preview_picture_size);
            let sink_inner = sink_for_open.clone();
            let sha_bytes = att.sha256.as_bytes().to_vec();
            let on_open: ActionCallback = Rc::new(move || {
                sink_inner.action(GuiAction::SurfaceActionPayload {
                    surface_id: SURFACE_MESSAGE_IMAGES,
                    offer: SINGLETON_OFFER,
                    action_id: b"open_image".to_vec(),
                    row_id: message_id,
                    aux_id: surface as u64,
                    payload: sha_bytes.clone(),
                });
            });
            pop_ref.show_for_widget(
                &button,
                (surface, message_id, att.sha256.clone()),
                PreviewContent {
                    object_id: None,
                    sha256: Some(att.sha256.clone()),
                    filename: att.filename.clone(),
                    details: details.clone(),
                    preview: decoded.map(|d| d.preview),
                    preview_size,
                    focused,
                    has_remove: false,
                },
                att.filename.clone(),
                details,
                on_open,
            );
        });

        let open_on_click = Rc::clone(&open_popover);
        let pop_click = Rc::clone(popover);
        let sha_for_click = attachment.sha256.clone();
        btn.connect_clicked(move |_| {
            if pop_click.is_showing_message(surface, message_id, &sha_for_click) {
                pop_click.dismiss();
            } else {
                open_on_click(true);
            }
        });

        let motion = gtk::EventControllerMotion::new();
        let pop_enter = Rc::clone(popover);
        let open_on_hover = Rc::clone(&open_popover);
        motion.connect_enter(move |_, _, _| {
            let open = Rc::clone(&open_on_hover);
            pop_enter.set_capsule_hovered(true, None, move || open(false));
        });
        let pop_leave = Rc::clone(popover);
        motion.connect_leave(move |_| {
            pop_leave.set_capsule_hovered(false, None, || {});
        });
        btn.add_controller(motion);
    }

    btn.upcast()
}

/// Splits `text` at the original `images` byte spans first, then flattens each text fragment for single-line rendering so leading blank lines and indentation never shift attachment byte offsets.
pub fn split_single_line_message_images(
    text: &str,
    images: &[MessageImageAttachment],
) -> Vec<MessageSegment> {
    split_message_images(text, images)
        .into_iter()
        .filter_map(|seg| match seg {
            MessageSegment::Text(fragment) => {
                let collapsed = super::queue::single_line_preview(&fragment);
                (!collapsed.is_empty()).then_some(MessageSegment::Text(collapsed))
            }
            MessageSegment::Image(img) => Some(MessageSegment::Image(img)),
        })
        .collect()
}

/// Renders a sent transcript message or queued message carrying inline image attachments (`InlineMessageTextView`).
#[allow(clippy::too_many_arguments)]
pub fn build_inline_message_widget(
    text: &str,
    images: &[MessageImageAttachment],
    surface: MessageImageSurface,
    message_id: u64,
    single_line: bool,
    text_classes: &[&str],
    cache: &AssetCache,
    popover: &Rc<ImagePreviewPopover>,
    sink: &IntentSink,
) -> gtk::Widget {
    if single_line {
        let row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .hexpand(true)
            .valign(gtk::Align::Center)
            .css_classes(["minga-inline-message-row"])
            .build();
        for seg in split_single_line_message_images(text, images) {
            match seg {
                MessageSegment::Text(collapsed) => {
                    let lbl = gtk::Label::builder()
                        .label(&collapsed)
                        .xalign(0.0)
                        .single_line_mode(true)
                        .ellipsize(pango::EllipsizeMode::End)
                        .build();
                    for cls in text_classes {
                        lbl.add_css_class(cls);
                    }
                    row.append(&lbl);
                }
                MessageSegment::Image(img) => {
                    row.append(&build_message_image_capsule(
                        &img, surface, message_id, cache, popover, sink,
                    ));
                }
            }
        }
        return row.upcast();
    }
    let segments = split_message_images(text, images);

    // Multi-line prose with real interactive inline image capsule widgets via `GtkTextView` + `TextChildAnchor`.
    let view = gtk::TextView::builder()
        .editable(false)
        .cursor_visible(false)
        .wrap_mode(gtk::WrapMode::WordChar)
        .hexpand(true)
        .can_focus(false)
        .focusable(false)
        .css_classes(["minga-inline-message-view"])
        .build();
    for cls in text_classes {
        view.add_css_class(cls);
    }
    let buffer = view.buffer();
    let mut iter = buffer.end_iter();
    for seg in segments {
        match seg {
            MessageSegment::Text(fragment) => {
                buffer.insert(&mut iter, &fragment);
            }
            MessageSegment::Image(img) => {
                let anchor = buffer.create_child_anchor(&mut iter);
                let capsule =
                    build_message_image_capsule(&img, surface, message_id, cache, popover, sink);
                view.add_child_at_anchor(&capsule, &anchor);
            }
        }
    }
    view.upcast()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preview_anchor_extends_over_caret_row_and_flips_away_from_cursor_line() {
        let marker = gdk::Rectangle::new(40, 120, 70, 14);
        let caret_above = gdk::Rectangle::new(10, 100, 2, 16);
        let caret_same = gdk::Rectangle::new(10, 118, 2, 16);
        let caret_below = gdk::Rectangle::new(10, 136, 2, 16);

        assert_eq!(
            preview_anchor(marker, None),
            (marker, gtk::PositionType::Top)
        );
        assert_eq!(
            preview_anchor(marker, Some(caret_above)),
            (
                gdk::Rectangle::new(40, 100, 70, 34),
                gtk::PositionType::Bottom
            )
        );
        assert_eq!(
            preview_anchor(marker, Some(caret_same)),
            (gdk::Rectangle::new(40, 118, 70, 16), gtk::PositionType::Top)
        );
        assert_eq!(
            preview_anchor(marker, Some(caret_below)),
            (gdk::Rectangle::new(40, 120, 70, 32), gtk::PositionType::Top)
        );
    }

    #[test]
    fn split_single_line_preserves_image_after_blank_line_and_indentation() {
        let raw = "\n\n    Compare [Image 1]\n  next";
        let start = raw.find("[Image 1]").unwrap() as u32;
        let end = start + "[Image 1]".len() as u32;
        let img = MessageImageAttachment {
            start_byte: start,
            end_byte: end,
            sha256: "abc".into(),
            media_type: "image/png".into(),
            byte_size: 128,
            filename: "shot.png".into(),
            label: "[Image 1]".into(),
            available: true,
        };
        assert_eq!(
            split_single_line_message_images(raw, std::slice::from_ref(&img)),
            vec![
                MessageSegment::Text("Compare".into()),
                MessageSegment::Image(img.clone()),
                MessageSegment::Text("next".into()),
            ]
        );

        let leading_only = "\n    [Image 1]\n  check";
        let s2 = leading_only.find("[Image 1]").unwrap() as u32;
        let img2 = MessageImageAttachment {
            start_byte: s2,
            end_byte: s2 + "[Image 1]".len() as u32,
            ..img
        };
        assert_eq!(
            split_single_line_message_images(leading_only, std::slice::from_ref(&img2)),
            vec![
                MessageSegment::Image(img2),
                MessageSegment::Text("check".into()),
            ]
        );
    }
}
