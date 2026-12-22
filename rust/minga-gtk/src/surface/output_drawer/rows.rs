use std::borrow::Cow;
use std::cell::{Cell, RefCell};
use std::collections::{BTreeMap, HashMap};
use std::rc::Rc;
use std::sync::Arc;

use gtk::prelude::*;
use gtk::{gio, glib, pango};
use minga_wire::generated::messages::OutputDrawerRow;

use super::{
    Actions, Command, Offer, RetainedOutput, checked_text, connect_button, gtk, metrics, spacing,
};

struct ListRow {
    offer: Offer,
    row: Arc<OutputDrawerRow>,
}

pub(super) type Realized = Rc<RefCell<BTreeMap<u32, glib::WeakRef<gtk::Widget>>>>;

pub(super) struct Rows {
    pub(super) view: gtk::ListView,
    pub(super) realized: Realized,
    store: gio::ListStore,
    selected: Rc<Cell<Option<u32>>>,
}

impl Rows {
    pub(super) fn new(actions: &Rc<Actions>) -> Self {
        let store = gio::ListStore::new::<glib::BoxedAnyObject>();
        // GtkSingleSelection can be mutated directly by AT-SPI, even when
        // individual list items are not selectable. Only BEAM frames select;
        // the native row buttons supply the Select action for pointer and Orca.
        let selection = gtk::NoSelection::new(Some(store.clone()));
        let selected = Rc::new(Cell::new(None));
        let realized = Realized::default();
        let factory = gtk::SignalListItemFactory::new();
        let widgets = Rc::new(RefCell::new(HashMap::new()));
        let initialized = Rc::clone(&widgets);
        let actions = Rc::clone(actions);
        factory.connect_setup(move |_, object| {
            let item = object
                .downcast_ref::<gtk::ListItem>()
                .expect("output list item");
            // User activation is a Select intent, not a local selection change.
            item.set_selectable(false);
            item.set_activatable(false);
            item.set_focusable(false);
            let row = RowWidgets::new(item, &actions);
            item.set_child(Some(&row.root));
            initialized.borrow_mut().insert(item.as_ptr(), row);
        });
        let mounted = Rc::clone(&widgets);
        let bound = Rc::clone(&realized);
        let committed_selection = Rc::clone(&selected);
        factory.connect_bind(move |_, object| {
            let item = object
                .downcast_ref::<gtk::ListItem>()
                .expect("output list item");
            if let (Some(row), Some(widgets)) =
                (list_row(item), mounted.borrow().get(&item.as_ptr()))
            {
                let row = row.borrow::<ListRow>();
                widgets.bind(&row.row);
                let widget: &gtk::Widget = widgets.root.upcast_ref();
                set_selected(widget, committed_selection.get() == Some(row.row.id));
                bound.borrow_mut().insert(row.row.id, widget.downgrade());
            }
        });
        let unbound = Rc::clone(&realized);
        factory.connect_unbind(move |_, object| {
            let item = object
                .downcast_ref::<gtk::ListItem>()
                .expect("output list item");
            if let Some(row) = list_row(item) {
                let id = row.borrow::<ListRow>().row.id;
                let mut unbound = unbound.borrow_mut();
                if unbound.get(&id).and_then(glib::WeakRef::upgrade) == item.child() {
                    unbound.remove(&id);
                }
            }
        });
        factory.connect_teardown(move |_, object| {
            let item = object
                .downcast_ref::<gtk::ListItem>()
                .expect("output list item");
            widgets.borrow_mut().remove(&item.as_ptr());
        });
        let view = gtk::ListView::new(Some(selection), Some(factory));
        view.set_focusable(false);
        view.add_css_class("minga-output-list");
        view.update_property(&[gtk::accessible::Property::Label("Output messages")]);
        Self {
            view,
            realized,
            store,
            selected,
        }
    }

    pub(super) fn clear(&self) {
        self.selected.set(None);
        self.store.remove_all();
    }

    pub(super) fn present(&self, next: &RetainedOutput, old: Option<&RetainedOutput>) {
        let selected =
            (next.presentation.selected_id != 0).then_some(next.presentation.selected_id);
        let old_selected = self.selected.replace(selected);
        if old_selected != selected {
            let realized = self.realized.borrow();
            for (id, selected) in [(old_selected, false), (selected, true)] {
                if let Some(widget) = id
                    .and_then(|id| realized.get(&id))
                    .and_then(glib::WeakRef::upgrade)
                {
                    set_selected(&widget, selected);
                }
            }
        }
        let offer = Offer::from(&next.presentation);
        if let Some(old) = old.filter(|old| next.same_row_generation(old)) {
            // Shared retention guarantees deltas only remove a prefix and append
            // a suffix. Look up the new first ID; never walk the surviving span.
            let removed = next
                .rows
                .front()
                .and_then(|row| old.row_index(row.id))
                .unwrap_or(old.rows.len());
            let retained = old.rows.len() - removed;
            if removed != 0 {
                self.store
                    .splice(0, removed as u32, &[] as &[glib::BoxedAnyObject]);
            }
            if retained != next.rows.len() {
                let additions: Vec<_> = (retained..next.rows.len())
                    .map(|index| boxed_row(offer, &next.rows[index]))
                    .collect();
                self.store.extend_from_slice(&additions);
            }
        } else {
            let replacements: Vec<_> = next.rows.iter().map(|row| boxed_row(offer, row)).collect();
            self.store.splice(0, self.store.n_items(), &replacements);
        }
    }
}

fn set_selected(widget: &gtk::Widget, selected: bool) {
    if selected {
        widget.add_css_class("minga-output-selected");
    } else {
        widget.remove_css_class("minga-output-selected");
    }
    widget.update_state(&[gtk::accessible::State::Selected(Some(selected))]);
}

fn boxed_row(offer: Offer, row: &Arc<OutputDrawerRow>) -> glib::BoxedAnyObject {
    glib::BoxedAnyObject::new(ListRow {
        offer,
        row: Arc::clone(row),
    })
}

fn list_row(item: &gtk::ListItem) -> Option<glib::BoxedAnyObject> {
    item.item()?.downcast().ok()
}

fn row_button(
    item: &gtk::ListItem,
    actions: &Rc<Actions>,
    child: &impl IsA<gtk::Widget>,
    command: impl Fn(u32) -> Command + 'static,
    class: &str,
) -> gtk::Button {
    let button = gtk::Button::builder()
        .child(child)
        .css_classes([class])
        .build();
    let weak = item.downgrade();
    let actions = Rc::clone(actions);
    connect_button(
        &button,
        move || {
            let row = list_row(&weak.upgrade()?)?;
            let row = row.borrow::<ListRow>();
            Some((row.offer, row.row.id))
        },
        move |offer, row_id| actions.send(offer, command(row_id)),
    );
    button
}

struct RowWidgets {
    root: gtk::Box,
    select: gtk::Button,
    severity: gtk::Label,
    message: gtk::Label,
    source: gtk::Label,
    time: gtk::Label,
    visit: gtk::Button,
    trace: gtk::Label,
    trace_button: gtk::Button,
}

impl RowWidgets {
    fn new(item: &gtk::ListItem, actions: &Rc<Actions>) -> Self {
        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .accessible_role(gtk::AccessibleRole::ListItem)
            .css_classes(["minga-output-row"])
            .build();
        let line = gtk::Box::new(gtk::Orientation::Horizontal, spacing::LG as i32);
        line.add_css_class("minga-output-line");
        let summary = gtk::Box::new(gtk::Orientation::Horizontal, spacing::LG as i32);
        let severity = gtk::Label::builder()
            .width_request(metrics::ICON_WIDTH_PX as i32)
            .accessible_role(gtk::AccessibleRole::Presentation)
            .css_classes(["minga-output-severity"])
            .build();
        let message = wrapped_label("minga-output-message");
        let source = gtk::Label::builder()
            .css_classes(["minga-output-source"])
            .valign(gtk::Align::Center)
            .build();
        let time = gtk::Label::builder()
            .css_classes(["minga-output-time"])
            .build();
        summary.append(&severity);
        summary.append(&message);
        summary.append(&source);
        summary.append(&time);
        let select = row_button(
            item,
            actions,
            &summary,
            |row_id| Command::Select { row_id },
            "minga-output-select",
        );
        select.set_hexpand(true);
        line.append(&select);
        let visit = row_button(
            item,
            actions,
            &gtk::Label::new(Some("↗")),
            |row_id| Command::Visit { row_id },
            "minga-output-visit",
        );
        visit.set_valign(gtk::Align::Center);
        visit.set_tooltip_text(Some("Open where this came from (Enter)"));
        visit.update_property(&[gtk::accessible::Property::Label("Open location")]);
        line.append(&visit);
        root.append(&line);

        let trace = wrapped_label("minga-output-trace-text");
        let trace_button = row_button(
            item,
            actions,
            &trace,
            |row_id| Command::Select { row_id },
            "minga-output-trace",
        );
        root.append(&trace_button);
        Self {
            root,
            select,
            severity,
            message,
            source,
            time,
            visit,
            trace,
            trace_button,
        }
    }

    fn bind(&self, row: &OutputDrawerRow) {
        let (level, symbol, tint) = match row.level {
            0 => ("Debug", "⬡", None),
            1 => ("Info", "ⓘ", None),
            2 => ("Warning", "⚠", Some("minga-output-warning")),
            3 => ("Error", "⊗", Some("minga-output-error")),
            _ => ("Unknown severity", "○", None),
        };
        self.root.remove_css_class("minga-output-warning");
        self.root.remove_css_class("minga-output-error");
        if let Some(tint) = tint {
            self.root.add_css_class(tint);
        }
        self.severity.set_label(symbol);
        self.severity.set_tooltip_text(Some(level));
        let source = match row.subsystem {
            0 => "Editor",
            1 => "LSP",
            2 => "Parser",
            3 => "Git",
            4 => "Render",
            5 => "Agent",
            6 => "Zig",
            7 => "GUI",
            _ => "Unknown subsystem",
        };
        let seconds = row.ts_secs;
        let time = format!(
            "{:02}:{:02}:{:02}",
            seconds / 3600,
            seconds / 60 % 60,
            seconds % 60
        );
        // GTK labels and accessibility properties use C strings. Keep the
        // retained bytes unchanged, including text after an embedded NUL.
        let text = checked_text(&row.text);
        let text = if text.contains('\0') {
            Cow::Owned(text.replace('\0', "�"))
        } else {
            text
        };
        let (message, trace) = text.split_once('\n').unwrap_or((&text, ""));
        let message = message.trim_end_matches('\r');
        let trace = trace.trim_matches(['\n', '\r']);
        self.message.set_label(message);
        self.source.set_label(source);
        self.time.set_label(&time);
        self.select
            .update_property(&[gtk::accessible::Property::Label(&format!(
                "{level}, {message}, {source}, {time}"
            ))]);
        self.visit.set_visible(row.has_source != 0);
        self.trace.set_label(trace);
        self.trace_button.set_visible(!trace.trim().is_empty());
        self.trace_button
            .update_property(&[gtk::accessible::Property::Description("Stack trace")]);
    }
}

fn wrapped_label(class: &str) -> gtk::Label {
    gtk::Label::builder()
        .xalign(0.0)
        .hexpand(true)
        .wrap(true)
        .wrap_mode(pango::WrapMode::WordChar)
        .css_classes([class])
        .build()
}
