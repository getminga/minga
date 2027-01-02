//! Pre-sidebar measurement and allocation share a budget. Child requisitions (including
//! wide labels) must never set the minimum width of the native window.

use super::{Panel, PanelInner, SidebarStructuredListView};
use gtk::prelude::*;
use gtk::subclass::prelude::*;
use gtk::{Allocation, Orientation, glib};
use gtk4 as gtk;
use minga_wire::hand::gui_split_separators::VerticalSeparator;
use std::cell::OnceCell;
use std::rc::Rc;

const CONTENT: i32 = 280;
const COLUMN: i32 = 140;
const SPLIT_DIVIDER: i32 = 1;

// Each end row is inclusive. At an equal event row, remove dividers whose
// last row has passed before counting the dividers starting there.
pub(super) fn simultaneous_vertical_dividers(verticals: &[VerticalSeparator]) -> usize {
    if let [divider] = verticals {
        return usize::from(divider.start_row <= divider.end_row);
    }
    let mut edges = Vec::with_capacity(2 * verticals.len());
    for divider in verticals.iter().filter(|d| d.start_row <= d.end_row) {
        edges.push((u32::from(divider.start_row), 1));
        edges.push((u32::from(divider.end_row) + 1, -1));
    }
    edges.sort_unstable();
    let mut active = 0;
    let mut peak = 0;
    for (_, change) in edges {
        active += change;
        peak = peak.max(active);
    }
    peak as usize
}

fn room(width: i32, vertical_dividers: usize) -> i32 {
    let siblings = i32::try_from(vertical_dividers).unwrap_or(i32::MAX);
    let protected = CONTENT.saturating_add(siblings.saturating_mul(CONTENT + SPLIT_DIVIDER));
    width.saturating_sub(protected).max(0)
}

fn sidebar_slots(width: i32, vertical_dividers: usize) -> u8 {
    (room(width, vertical_dividers) / COLUMN).min(2) as u8
}

// Each width includes the inside divider. Allocate minima before distributing surplus.
fn allocate(room: i32, left: i32, right: i32, right_focused: bool) -> (i32, i32) {
    let (first, second) = if right_focused {
        (right, left)
    } else {
        (left, right)
    };
    let reserve = if second > 0 && room >= 2 * COLUMN {
        COLUMN
    } else {
        0
    };
    let a = if room >= COLUMN {
        first.min(room - reserve)
    } else {
        0
    };
    let b = if room - a >= COLUMN {
        second.min(room - a)
    } else {
        0
    };
    if right_focused { (b, a) } else { (a, b) }
}

struct Children {
    panel: Rc<Panel>,
    tree: gtk::Widget,
    panes: gtk::Widget,
    extension: Option<Rc<Panel>>,
}

impl Children {
    fn width_after_dock(&self, width: i32) -> i32 {
        let dock = match self.extension.as_deref().map(|panel| &panel.inner) {
            Some(PanelInner::ExtensionCards(view)) => view.right_dock_width(),
            _ => 0,
        };
        width.saturating_sub(dock)
    }
}

fn preferred(view: &SidebarStructuredListView) -> i32 {
    if view.root.is_visible() {
        view.user_width.get().unwrap_or(view.default_width.get())
    } else {
        0
    }
}

fn place(widget: &gtk::Widget, x: i32, width: i32, height: i32) {
    // During a round trip the committed set can temporarily exceed the available
    // space. Do not expose the old hit rectangle or let it steal keyboard focus.
    widget.set_child_visible(width > 0);
    if width > 0 && widget.is_visible() {
        widget.size_allocate(&Allocation::new(x, 0, width, height), -1);
    }
}

mod imp {
    use super::*;

    #[derive(Default)]
    pub struct SidebarBody {
        pub(super) children: OnceCell<Children>,
    }

    #[glib::object_subclass]
    impl ObjectSubclass for SidebarBody {
        const NAME: &'static str = "MingaSidebarBody";
        type Type = super::SidebarBody;
        type ParentType = gtk::Widget;
    }

    impl ObjectImpl for SidebarBody {
        fn dispose(&self) {
            while let Some(child) = self.obj().first_child() {
                child.unparent();
            }
        }
    }

    impl WidgetImpl for SidebarBody {
        fn request_mode(&self) -> gtk::SizeRequestMode {
            gtk::SizeRequestMode::ConstantSize
        }

        fn measure(&self, axis: Orientation, size: i32) -> (i32, i32, i32, i32) {
            let Some(children) = self.children.get() else {
                return (0, 0, -1, -1);
            };
            let (_, natural, _, _) = children.panes.measure(axis, size);
            (0, natural, -1, -1)
        }

        fn size_allocate(&self, width: i32, height: i32, _baseline: i32) {
            let Some(children) = self.children.get() else {
                return;
            };
            let PanelInner::Sidebar(left) = &children.panel.inner else {
                return;
            };
            let Some(right) = &left.trailing else { return };
            let tree = children.tree.is_visible() && !left.root.is_visible();
            let ideal = if tree {
                children
                    .tree
                    .measure(Orientation::Horizontal, height)
                    .1
                    .max(COLUMN)
            } else {
                preferred(left)
            };
            let (a, b) = allocate(
                room(
                    children.width_after_dock(width),
                    left.vertical_dividers.get(),
                ),
                ideal,
                preferred(right),
                right.focused.get(),
            );
            place(&children.tree, 0, if tree { a } else { 0 }, height);
            place(left.root.upcast_ref(), 0, if tree { 0 } else { a }, height);
            place(&children.panes, a, width - a - b, height);
            place(right.root.upcast_ref(), width - b, b, height);
            left.finish_committed_focus();
            right.finish_committed_focus();
        }
    }
}

glib::wrapper! {
    pub struct SidebarBody(ObjectSubclass<imp::SidebarBody>)
        @extends gtk::Widget,
        @implements gtk::Accessible, gtk::Buildable, gtk::ConstraintTarget;
}

impl SidebarBody {
    pub fn new(
        panel: Rc<Panel>,
        tree: gtk::Widget,
        panes: gtk::Widget,
        extension: Option<Rc<Panel>>,
    ) -> Self {
        let body: Self = glib::Object::new();
        body.set_hexpand(true);
        body.set_vexpand(true);
        body.set_overflow(gtk::Overflow::Hidden);
        tree.set_parent(&body);
        if let PanelInner::Sidebar(left) = &panel.inner {
            left.root.set_parent(&body);
            panes.set_parent(&body);
            if let Some(right) = &left.trailing {
                right.root.set_parent(&body);
            }
        }
        let _ = body.imp().children.set(Children {
            panel,
            tree,
            panes,
            extension,
        });
        body
    }

    /// Capacity at the outer allocation, before either sidebar consumes room.
    pub fn slots(&self) -> Option<u8> {
        let width = self.width();
        let children = self.imp().children.get()?;
        let PanelInner::Sidebar(left) = &children.panel.inner else {
            return None;
        };
        (width > 0).then(|| {
            sidebar_slots(
                children.width_after_dock(width),
                left.vertical_dividers.get(),
            )
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn drag_preference_survives_transient_unfitted_allocations() {
        let widths = |width| allocate(room(width, 0), 288, 358, true);
        assert_eq!(widths(1200), (288, 358));
        assert_eq!(widths(510), (0, 230));
        assert_eq!(widths(390), (0, 0));
        assert_eq!(widths(1200), (288, 358));
        assert_eq!(allocate(room(561, 0), 288, 288, false), (141, 140));
        assert_eq!(allocate(room(561, 0), 288, 288, true), (140, 141));
        assert_eq!(sidebar_slots(840, 1), 1);
        assert_eq!(sidebar_slots(841, 1), 2);
    }

    #[test]
    fn sidebar_fit_protects_the_widest_row_of_nested_splits() {
        let divider = |col, start_row, end_row| VerticalSeparator {
            col,
            start_row,
            end_row,
        };
        let top = divider(35, 0, 19);
        let bottom = divider(42, 20, 39);
        let two_columns = simultaneous_vertical_dividers(&[bottom, top]);
        assert_eq!(sidebar_slots(800, two_columns), 1);
        assert_eq!(allocate(room(800, two_columns), 288, 288, true), (0, 239));
        assert_eq!(sidebar_slots(680, two_columns), 0);
        assert_eq!(allocate(room(680, two_columns), 288, 288, true), (0, 0));

        // Sharing even one row requires room for both dividers there.
        let across_boundary = divider(70, 0, 20);
        let three_columns = simultaneous_vertical_dividers(&[bottom, across_boundary, top]);
        assert_eq!(sidebar_slots(980, three_columns), 0);
        assert_eq!(sidebar_slots(982, three_columns), 1);
    }
}
