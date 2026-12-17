//! Show output: one extension's installer output in the split below the editor (`docs/design/surfaces.md`, "Install output"; `docs/GUI_PROTOCOL.md`, `gui_install_output_drawer`). The BEAM owns the lines, the failing line, the cursor and the keys; GTK draws them and sends what a click asks for, echoing the run it shows.

use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::sync::Arc;

use gtk::prelude::*;
use gtk::{glib, pango};
use gtk4 as gtk;
use minga_frontend_core::chrome::InstallOutputDrawer as Retained;
use minga_model::design_tokens::SpineState;
use minga_wire::generated::messages::{GuiInstallOutputDrawer, InstallOutputLine, TasksDrawerHint};
use minga_wire::outbound::{GuiAction, InstallOutputDrawerCommand as Command};

use super::agent_approval_card::state_mark_role_class;
use super::{IntentSink, Presented, Surface, SurfaceKind};
use crate::editor::columns::checked_text;
use crate::style::metrics::list_drawer as metrics;

/// What a click sends: the command for the run it was drawn from, which the BEAM drops if a newer run replaced it.
struct Actions {
    sink: IntentSink,
    offer: Cell<u64>,
}

impl Actions {
    fn send(&self, command: Command) {
        let offer = self.offer.get();
        if offer != 0 {
            self.sink
                .action(GuiAction::InstallOutputDrawerAction { offer, command });
        }
    }
}

/// One drawn line and the committed line it shows.
struct Line {
    line: Arc<InstallOutputLine>,
    button: gtk::Button,
    label: gtk::Label,
}

/// One footer hint pill, a button that sends its key's action.
struct Hint {
    button: gtk::Button,
    key: gtk::Label,
    label: gtk::Label,
}

pub struct InstallOutputDrawer {
    root: gtk::Box,
    title: gtk::Label,
    mark: gtk::Label,
    state: gtk::Label,
    scroller: gtk::ScrolledWindow,
    list: gtk::Box,
    footer: gtk::Label,
    retry: Hint,
    close: Hint,
    lines: RefCell<Vec<Line>>,
    current: RefCell<Option<Arc<Retained>>>,
    actions: Rc<Actions>,
    available: Cell<i32>,
}

impl InstallOutputDrawer {
    pub fn new(sink: IntentSink) -> Self {
        let actions = Rc::new(Actions {
            sink,
            offer: Cell::new(0),
        });
        let title = gtk::Label::builder()
            .accessible_role(gtk::AccessibleRole::Heading)
            .ellipsize(pango::EllipsizeMode::End)
            .xalign(0.0)
            .css_classes(["minga-install-output-title"])
            .build();
        let mark = gtk::Label::builder()
            .css_classes(["minga-install-output-mark"])
            .build();
        mark.set_accessible_role(gtk::AccessibleRole::Presentation);
        let state = gtk::Label::builder()
            .css_classes(["minga-install-output-state"])
            .build();
        let header = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::HEADER_GAP_PX as i32)
            .css_classes(["minga-install-output-header"])
            .build();
        header.append(&title);
        header.append(&mark);
        header.append(&state);

        let list = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .css_classes(["minga-install-output-list"])
            .build();
        let scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .vexpand(true)
            .hexpand(true)
            .child(&list)
            .build();

        let footer = gtk::Label::builder()
            .xalign(0.0)
            .hexpand(true)
            .css_classes(["minga-install-output-footer"])
            .build();
        let retry = Hint::new("Retry the install", &actions, Command::Retry);
        let close = Hint::new("Close install output", &actions, Command::Close);
        let footer_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::HEADER_GAP_PX as i32)
            .css_classes(["minga-install-output-hints"])
            .build();
        footer_row.append(&footer);
        footer_row.append(&retry.button);
        footer_row.append(&close.button);

        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .hexpand(true)
            .visible(false)
            .css_classes(["minga-install-output-drawer"])
            .build();
        root.append(&header);
        root.append(&scroller);
        root.append(&footer_row);

        Self {
            root,
            title,
            mark,
            state,
            scroller,
            list,
            footer,
            retry,
            close,
            lines: RefCell::new(Vec::new()),
            current: RefCell::new(None),
            actions,
            available: Cell::new(0),
        }
    }

    /// The height of the editor column, which the drawer takes its default share of.
    pub fn set_available_height(&self, height: i32) {
        self.available.set(height);
        self.apply_height();
    }

    fn apply_height(&self) {
        let share = (f64::from(self.available.get()) * metrics::DEFAULT_SHARE) as i32;
        self.root
            .set_height_request(share.max(metrics::MINIMUM_HEIGHT_PX as i32));
    }

    fn present_drawer(&self, next: Option<&Arc<Retained>>) {
        let old = self.current.borrow().clone();
        let changed = match (&old, next) {
            (None, None) => false,
            (Some(old), Some(next)) => !Arc::ptr_eq(old, next),
            _ => true,
        };
        if !changed {
            return;
        }
        *self.current.borrow_mut() = next.cloned();
        let Some(next) = next else {
            self.actions.offer.set(0);
            self.root.set_visible(false);
            self.clear_lines();
            return;
        };
        let drawer = &next.presentation;
        let new_run = old
            .as_deref()
            .is_none_or(|old| old.presentation.offer != drawer.offer);
        self.actions.offer.set(drawer.offer);
        if new_run {
            self.clear_lines();
        }
        self.present_header(drawer);
        self.present_lines(next);
        self.present_marks(drawer);
        if drawer.focused != 0 {
            self.root.add_css_class("minga-install-output-focused");
        } else {
            self.root.remove_css_class("minga-install-output-focused");
        }
        self.apply_height();
        self.root.set_visible(true);
        self.reveal(drawer);
    }

    fn present_header(&self, drawer: &GuiInstallOutputDrawer) {
        let title = checked_text(&drawer.title);
        self.title.set_label(&title);
        self.root
            .update_property(&[gtk::accessible::Property::Label(&format!(
                "{title} install output"
            ))]);
        let state = SpineState::from_wire(drawer.state);
        self.mark.set_visible(state.is_some());
        self.state.set_visible(state.is_some());
        for class in self.mark.css_classes() {
            if class.starts_with("minga-role-") {
                self.mark.remove_css_class(&class);
            }
        }
        let failed = state_mark_role_class(SpineState::Failed);
        self.state.remove_css_class(&failed);
        if let Some(state) = state {
            self.mark.set_label(state.token().glyph);
            self.mark.add_css_class(&state_mark_role_class(state));
            if state == SpineState::Failed {
                self.state.add_css_class(&failed);
            }
        }
        self.state.set_label(&checked_text(&drawer.state_label));
        self.footer.set_label(&checked_text(&drawer.footer));
        self.retry.present(hint(drawer, b"r"));
        self.close.present(hint(drawer, b"q"));
    }

    /// Keeps every drawn line whose committed line is unchanged, redraws the ones that changed and appends the rest.
    fn present_lines(&self, next: &Retained) {
        let mut lines = self.lines.borrow_mut();
        while lines.len() > next.lines.len() {
            if let Some(line) = lines.pop() {
                self.list.remove(&line.button);
            }
        }
        for (index, committed) in next.lines.iter().enumerate() {
            match lines.get_mut(index) {
                Some(line) if Arc::ptr_eq(&line.line, committed) => {}
                Some(line) => {
                    line.label.set_label(&line_text(committed));
                    line.line = Arc::clone(committed);
                }
                None => {
                    let line = Line::new(committed, &self.actions);
                    self.list.append(&line.button);
                    lines.push(line);
                }
            }
        }
    }

    fn present_marks(&self, drawer: &GuiInstallOutputDrawer) {
        for line in self.lines.borrow().iter() {
            let id = line.line.id;
            let failing = id == drawer.failing_id;
            let cursor = drawer.focused != 0 && id == drawer.cursor_id && !failing;
            toggle_class(&line.button, "minga-install-output-failing", failing);
            toggle_class(&line.button, "minga-install-output-cursor", cursor);
        }
    }

    /// Follows the newest line while the install runs, or brings the cursor line into view.
    fn reveal(&self, drawer: &GuiInstallOutputDrawer) {
        let target = if drawer.follow != 0 {
            None
        } else {
            let lines = self.lines.borrow();
            lines
                .iter()
                .find(|line| line.line.id == drawer.cursor_id)
                .map(|line| line.button.clone())
        };
        let scroller = self.scroller.clone();
        let list = self.list.clone();
        let follow = drawer.follow != 0;
        glib::idle_add_local_once(move || {
            let adjustment = scroller.vadjustment();
            if follow {
                adjustment.set_value(adjustment.upper() - adjustment.page_size());
            } else if let Some(row) = target
                && let Some(bounds) = row.compute_bounds(&list)
            {
                let top = f64::from(bounds.y());
                let bottom = top + f64::from(bounds.height());
                let page = adjustment.page_size();
                if top < adjustment.value() || bottom > adjustment.value() + page {
                    adjustment.set_value((top - page / 2.0).max(0.0));
                }
            }
        });
    }

    fn clear_lines(&self) {
        for line in self.lines.borrow_mut().drain(..) {
            self.list.remove(&line.button);
        }
    }
}

impl Line {
    fn new(committed: &Arc<InstallOutputLine>, actions: &Rc<Actions>) -> Self {
        let label = gtk::Label::builder()
            .label(line_text(committed))
            .xalign(0.0)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes(["minga-install-output-text"])
            .build();
        let button = gtk::Button::builder()
            .child(&label)
            .hexpand(true)
            .focus_on_click(false)
            .css_classes(["minga-install-output-line"])
            .build();
        let id = committed.id;
        let actions = Rc::clone(actions);
        button.connect_clicked(move |_| actions.send(Command::Select { line: id }));
        Self {
            line: Arc::clone(committed),
            button,
            label,
        }
    }
}

impl Hint {
    fn new(description: &str, actions: &Rc<Actions>, command: Command) -> Self {
        let key = gtk::Label::builder()
            .css_classes(["minga-install-output-key"])
            .build();
        key.set_accessible_role(gtk::AccessibleRole::Presentation);
        let label = gtk::Label::new(None);
        let content = gtk::Box::new(gtk::Orientation::Horizontal, metrics::CHIP_SIDE_PX as i32);
        content.append(&key);
        content.append(&label);
        let button = gtk::Button::builder()
            .child(&content)
            .valign(gtk::Align::Center)
            .focus_on_click(false)
            .visible(false)
            .tooltip_text(description)
            .css_classes(["minga-install-output-pill"])
            .build();
        button.update_property(&[gtk::accessible::Property::Label(description)]);
        let actions = Rc::clone(actions);
        button.connect_clicked(move |_| actions.send(command.clone()));
        Self { button, key, label }
    }

    fn present(&self, hint: Option<&TasksDrawerHint>) {
        self.button.set_visible(hint.is_some());
        if let Some(hint) = hint {
            let key = checked_text(&hint.key);
            self.key.set_label(&key);
            self.label.set_label(&checked_text(&hint.label));
            self.button
                .update_property(&[gtk::accessible::Property::KeyShortcuts(&key)]);
        }
    }
}

/// The footer hint the BEAM sent for this key, if it offers it.
fn hint<'a>(drawer: &'a GuiInstallOutputDrawer, key: &[u8]) -> Option<&'a TasksDrawerHint> {
    drawer.hints.iter().find(|hint| hint.key == key)
}

fn line_text(line: &InstallOutputLine) -> String {
    let text = checked_text(&line.text);
    if text.is_empty() {
        " ".to_string()
    } else {
        text.into_owned()
    }
}

fn toggle_class(widget: &impl IsA<gtk::Widget>, class: &str, on: bool) {
    if on {
        widget.add_css_class(class);
    } else {
        widget.remove_css_class(class);
    }
}

impl Surface for Rc<InstallOutputDrawer> {
    fn kind(&self) -> SurfaceKind {
        SurfaceKind::InstallOutputDrawer
    }

    fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    fn present(&self, model: Presented<'_>) {
        self.present_drawer(model.chrome.install_output_drawer());
    }
}
