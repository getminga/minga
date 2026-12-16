//! Native Messages and Warnings drawer. The BEAM owns the filters, selection,
//! and keymap; GTK owns only layout, hit targets, and the measured viewport.

mod frame;
mod rows;
mod viewport;

use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::sync::Arc;

use gtk::prelude::*;
use gtk::{gdk, glib, pango};
use gtk4 as gtk;
use minga_frontend_core::chrome::OutputDrawer as RetainedOutput;
use minga_wire::generated::messages::GuiOutputDrawer;
use minga_wire::outbound::{GuiAction, OutputDrawerCommand as Command};

use super::{IntentSink, Presented, Surface, SurfaceKind};
use crate::editor::columns::checked_text;
use crate::style::metrics::{list_drawer as metrics, spacing};

use frame::DrawerFrame;
use rows::Rows;
use viewport::{NativeMotion, Viewport};

const DEFAULT_PERCENT: u8 = 40;
const MIN_PERCENT: u8 = 10;
const MAX_PERCENT: u8 = 60;

#[derive(Clone, Copy, PartialEq, Eq)]
struct Offer {
    offer: u64,
    stream: u32,
}

impl From<&GuiOutputDrawer> for Offer {
    fn from(presentation: &GuiOutputDrawer) -> Self {
        Self {
            offer: presentation.offer,
            stream: presentation.stream_instance,
        }
    }
}

struct Actions {
    sink: IntentSink,
    current: RefCell<Option<Arc<RetainedOutput>>>,
    native_motion: NativeMotion,
}

impl Actions {
    fn offer(&self) -> Option<Offer> {
        Some((&self.current.borrow().as_ref()?.presentation).into())
    }

    fn send(&self, shown: Offer, command: Command) {
        {
            let current = self.current.borrow();
            let Some(drawer) = current.as_ref() else {
                return;
            };
            if Offer::from(&drawer.presentation) != shown {
                return;
            }
            match command {
                Command::FollowLatest => self.native_motion.before_discrete_input(),
                Command::Visit { row_id } => {
                    if !drawer
                        .row_index(row_id)
                        .is_some_and(|index| drawer.rows[index].has_source != 0)
                    {
                        return;
                    }
                }
                Command::Select { row_id }
                | Command::ScrollAway { row_id, .. }
                | Command::ObserveViewport { row_id, .. }
                    if drawer.row_index(row_id).is_none() =>
                {
                    return;
                }
                _ => {}
            }
        }
        self.sink.action(GuiAction::OutputDrawerAction {
            offer: shown.offer,
            stream_instance: shown.stream,
            command,
        });
    }
}

/// Both pointer and assistive activation go through the native button. A
/// pointer press keeps the offer and row it hit even if GTK recycles the row
/// widget (or the drawer is replaced) before the release.
fn connect_button(
    button: &gtk::Button,
    actions: &Rc<Actions>,
    target: impl Fn() -> Option<(Offer, u32)> + 'static,
    command: impl Fn(u32) -> Command + 'static,
) {
    button.set_focus_on_click(false);
    let target = Rc::new(target);
    let pressed = Rc::new(Cell::new(None));
    let capture = gtk::EventControllerLegacy::new();
    capture.set_propagation_phase(gtk::PropagationPhase::Capture);
    let pointer_target = Rc::clone(&target);
    let pointer_press = Rc::clone(&pressed);
    capture.connect_event(move |_, event| {
        match event.event_type() {
            gdk::EventType::ButtonPress | gdk::EventType::TouchBegin => {
                pointer_press.set(Some(pointer_target()));
            }
            gdk::EventType::ButtonRelease
            | gdk::EventType::TouchEnd
            | gdk::EventType::TouchCancel => {
                // GtkButton emits clicked later in this event's propagation.
                let pressed = Rc::clone(&pointer_press);
                let released = pressed.get();
                glib::idle_add_local_once(move || {
                    if pressed.get() == released {
                        pressed.set(None);
                    }
                });
            }
            _ => {}
        }
        glib::Propagation::Proceed
    });
    button.add_controller(capture);
    let actions = Rc::clone(actions);
    button.connect_clicked(move |_| {
        if let Some((offer, row)) = pressed.take().unwrap_or_else(|| target()) {
            actions.send(offer, command(row));
        }
    });
}

struct Pill {
    button: gtk::Button,
    content: gtk::Box,
    icon: gtk::Label,
    words: gtk::Label,
    key: &'static str,
}

impl Pill {
    fn new(icon: &str, key: &'static str, command: Command, actions: &Rc<Actions>) -> Self {
        let box_ = gtk::Box::new(gtk::Orientation::Horizontal, spacing::MD as i32);
        let icon = gtk::Label::new(Some(icon));
        icon.add_css_class("minga-output-pill-icon");
        icon.set_accessible_role(gtk::AccessibleRole::Presentation);
        let words = gtk::Label::builder()
            .ellipsize(pango::EllipsizeMode::End)
            .max_width_chars(22)
            .build();
        let key_label = gtk::Label::new(Some(key));
        key_label.add_css_class("minga-output-key");
        key_label.set_accessible_role(gtk::AccessibleRole::Presentation);
        box_.append(&icon);
        box_.append(&words);
        box_.append(&key_label);
        let button = gtk::Button::builder()
            .child(&box_)
            .valign(gtk::Align::Center)
            .css_classes(["minga-output-pill"])
            .build();
        let current = Rc::clone(actions);
        connect_button(
            &button,
            actions,
            move || Some((current.offer()?, 0)),
            move |_| command.clone(),
        );
        Self {
            button,
            content: box_,
            icon,
            words,
            key,
        }
    }

    fn describe(&self, words: &str, label: &str, help: &str) {
        self.words.set_label(words);
        self.button.update_property(&[
            gtk::accessible::Property::Label(label),
            gtk::accessible::Property::Description(help),
            gtk::accessible::Property::KeyShortcuts(self.key),
        ]);
        self.button
            .set_tooltip_text(Some(&format!("{help} ({})", self.key)));
    }
}

struct Header {
    widget: gtk::Box,
    title: gtk::Label,
    levels: Pill,
    sources: Pill,
    search: Pill,
    reset: Pill,
    latest: Pill,
    close: Pill,
    full_width: Cell<i32>,
    width: Cell<i32>,
}

impl Header {
    fn new(actions: &Rc<Actions>) -> Self {
        let widget = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::HEADER_GAP_PX as i32)
            .css_classes(["minga-output-header"])
            .build();
        let title = gtk::Label::builder()
            .accessible_role(gtk::AccessibleRole::Heading)
            .ellipsize(pango::EllipsizeMode::End)
            .xalign(0.0)
            .css_classes(["minga-output-title"])
            .build();
        let levels = Pill::new("≡", "l", Command::OpenLevels, actions);
        let sources = Pill::new("▤", "s", Command::OpenSubsystems, actions);
        let search = Pill::new("⌕", "/", Command::OpenQuery, actions);
        let reset = Pill::new("↺", "r", Command::ResetFilters, actions);
        let latest = Pill::new("↧", "G", Command::FollowLatest, actions);
        let close = Pill::new("×", "q", Command::Close, actions);
        let spacer = gtk::Box::new(gtk::Orientation::Horizontal, 0);
        spacer.set_hexpand(true);
        widget.append(&title);
        for pill in [&levels, &sources, &search, &reset] {
            widget.append(&pill.button);
        }
        widget.append(&spacer);
        widget.append(&latest.button);
        widget.append(&close.button);
        reset.describe("Reset filters", "Reset filters", "Reset filters");
        Self {
            widget,
            title,
            levels,
            sources,
            search,
            reset,
            latest,
            close,
            full_width: Cell::new(0),
            width: Cell::new(0),
        }
    }

    fn pills(&self) -> [&Pill; 6] {
        [
            &self.levels,
            &self.sources,
            &self.search,
            &self.reset,
            &self.latest,
            &self.close,
        ]
    }

    fn present(&self, drawer: &GuiOutputDrawer, old: Option<&GuiOutputDrawer>) {
        if old.is_none_or(|old| old.title != drawer.title) {
            let title = checked_text(&drawer.title);
            self.title.set_label(&title);
            let close = format!("Close {title}");
            self.close.describe("Close", &close, &close);
        }
        if old.is_none_or(|old| old.level_label != drawer.level_label) {
            let label = checked_text(&drawer.level_label);
            self.levels.describe(
                &label,
                "Levels",
                &format!("Choose which levels to show · {label}"),
            );
        }
        if old.is_none_or(|old| old.subsystem_label != drawer.subsystem_label) {
            let label = checked_text(&drawer.subsystem_label);
            self.sources.describe(
                &label,
                "Sources",
                &format!("Choose which sources to show · {label}"),
            );
        }
        if old.is_none_or(|old| old.query != drawer.query) {
            if drawer.query.is_empty() {
                self.search
                    .describe("Search", "Search messages", "Search messages");
            } else {
                let query = checked_text(&drawer.query);
                self.search.describe(
                    &format!("“{query}”"),
                    "Search messages",
                    &format!("Search messages for {query}"),
                );
            }
        }
        self.reset.button.set_visible(drawer.filters_changed != 0);
    }

    fn set_held(&self, held: bool) {
        let (words, label, icon) = if held {
            ("Latest", "Held. Jump to the latest output", "◇")
        } else {
            ("Following", "Following the latest output", "↧")
        };
        self.latest.icon.set_label(icon);
        self.latest.describe(words, label, label);
        if held {
            self.latest.button.add_css_class("minga-output-held");
        } else {
            self.latest.button.remove_css_class("minga-output-held");
        }
        self.measure_full();
    }

    fn measure_full(&self) {
        self.widget.remove_css_class("minga-output-tight");
        self.widget.set_spacing(metrics::HEADER_GAP_PX as i32);
        for pill in self.pills() {
            pill.words.set_visible(true);
            pill.content.set_spacing(spacing::MD as i32);
        }
        self.full_width
            .set(self.widget.measure(gtk::Orientation::Horizontal, -1).1);
        self.fit(self.width.get());
    }

    fn fit(&self, width: i32) {
        self.width.set(width);
        let compact = width > 0 && width < self.full_width.get();
        self.widget.remove_css_class("minga-output-tight");
        self.widget.set_spacing(metrics::HEADER_GAP_PX as i32);
        for pill in self.pills() {
            pill.words.set_visible(!compact);
            pill.content.set_spacing(spacing::MD as i32);
        }
        // The same controls remain reachable at narrow widths; give back some
        // horizontal padding before allowing the title to ellipsize.
        let tight = compact && self.widget.measure(gtk::Orientation::Horizontal, -1).1 > width;
        if tight {
            self.widget.add_css_class("minga-output-tight");
            self.widget.set_spacing(spacing::XS as i32);
            for pill in self.pills() {
                pill.content.set_spacing(spacing::XS as i32);
            }
        }
    }
}

pub struct OutputDrawer {
    frame: DrawerFrame,
    header: Rc<Header>,
    divider: gtk::Box,
    scroller: gtk::ScrolledWindow,
    empty: gtk::Label,
    rows: Rows,
    actions: Rc<Actions>,
    viewport: Rc<Viewport>,
}

impl OutputDrawer {
    pub fn new(sink: IntentSink) -> Self {
        let actions = Rc::new(Actions {
            sink,
            current: RefCell::new(None),
            native_motion: NativeMotion::default(),
        });
        let header = Rc::new(Header::new(&actions));
        let rows = Rows::new(&actions);
        let scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .overlay_scrolling(false)
            .vexpand(true)
            .hexpand(true)
            .child(&rows.view)
            .build();
        let empty = gtk::Label::builder()
            .label("No matching messages")
            .wrap(true)
            .xalign(0.0)
            .yalign(0.0)
            .vexpand(true)
            .css_classes(["minga-output-empty"])
            .build();

        let column = gtk::Box::new(gtk::Orientation::Vertical, 0);
        column.append(&header.widget);
        column.append(&scroller);
        column.append(&empty);
        let overlay = gtk::Overlay::new();
        overlay.set_child(Some(&column));
        let divider = gtk::Box::builder()
            .accessible_role(gtk::AccessibleRole::Separator)
            .height_request(metrics::DIVIDER_HIT_HEIGHT_PX as i32)
            .valign(gtk::Align::Start)
            .css_classes(["minga-output-divider"])
            .build();
        divider.set_cursor_from_name(Some("ns-resize"));
        divider.set_tooltip_text(Some("Resize output drawer · double-click to reset"));
        divider.update_property(&[
            gtk::accessible::Property::Label("Output drawer height"),
            gtk::accessible::Property::Description("Drag to resize or double-click to reset. Use plus and minus when the drawer has keyboard focus."),
            gtk::accessible::Property::Orientation(gtk::Orientation::Horizontal),
        ]);
        overlay.add_overlay(&divider);

        let frame = DrawerFrame::new(&overlay);
        frame.add_css_class("minga-output-drawer");
        frame.set_visible(false);
        frame.set_hexpand(true);
        frame::wire_resize(&frame, &divider, &actions);
        let weak = Rc::downgrade(&header);
        frame.set_on_width_change(move |width| {
            let weak = weak.clone();
            glib::idle_add_local_once(move || {
                if let Some(header) = weak.upgrade() {
                    header.fit(width);
                }
            });
        });
        let weak = Rc::downgrade(&header);
        let viewport = Viewport::new(&scroller, &rows, &actions, move |held| {
            if let Some(header) = weak.upgrade() {
                header.set_held(held);
            }
        });
        Self {
            frame,
            header,
            divider,
            scroller,
            empty,
            rows,
            actions,
            viewport,
        }
    }

    /// The BEAM interprets keys. While its drawer owns focus, don't publish
    /// motion from an earlier wheel gesture after forwarding the next key.
    pub fn before_key_input(&self) {
        if self
            .actions
            .current
            .borrow()
            .as_ref()
            .is_some_and(|drawer| drawer.presentation.focused != 0)
        {
            self.actions.native_motion.before_discrete_input();
        }
    }

    pub fn set_available_height(&self, height: i32) {
        self.frame.set_available_height(height);
    }

    fn present_drawer(&self, next: Option<&Arc<RetainedOutput>>) {
        let old = self.actions.current.borrow().clone();
        let changed = match (&old, next) {
            (None, None) => false,
            (Some(old), Some(next)) => !Arc::ptr_eq(old, next),
            _ => true,
        };
        if !changed {
            return;
        }
        *self.actions.current.borrow_mut() = next.cloned();
        let Some(next) = next else {
            self.frame.set_visible(false);
            self.frame.set_preview(None);
            self.viewport.clear();
            self.rows.clear();
            return;
        };
        let presentation = &next.presentation;
        let previous = old.as_deref().map(|drawer| &drawer.presentation);
        if previous.is_none_or(|old| Offer::from(old) != Offer::from(presentation)) {
            self.frame.set_preview(None);
        }
        self.frame.set_height_percent(presentation.height_percent);
        if previous.is_none_or(|old| old.height_percent != presentation.height_percent) {
            self.divider
                .update_property(&[gtk::accessible::Property::ValueText(&format!(
                    "{} percent",
                    presentation.height_percent
                ))]);
        }
        if previous.is_none_or(|old| old.title != presentation.title) {
            let title = checked_text(&presentation.title);
            self.frame
                .update_property(&[gtk::accessible::Property::Label(&title)]);
        }
        if presentation.focused != 0 {
            self.frame.add_css_class("minga-output-focused");
        } else {
            self.frame.remove_css_class("minga-output-focused");
        }
        self.header.present(presentation, previous);
        self.viewport.present(next, old.as_deref());
        if previous.is_none_or(|old| {
            old.title != presentation.title
                || old.query != presentation.query
                || old.level_label != presentation.level_label
                || old.subsystem_label != presentation.subsystem_label
                || old.filters_changed != presentation.filters_changed
        }) {
            self.header.measure_full();
        }
        self.rows.present(next, old.as_deref());
        let empty = next.rows.is_empty();
        self.empty.set_visible(empty);
        self.scroller.set_visible(!empty);
        self.frame.set_visible(true);
    }
}

impl Surface for Rc<OutputDrawer> {
    fn kind(&self) -> SurfaceKind {
        SurfaceKind::OutputDrawer
    }

    fn widget(&self) -> gtk::Widget {
        self.frame.clone().upcast()
    }

    fn present(&self, model: Presented<'_>) {
        self.present_drawer(model.chrome.output_drawer());
    }
}
