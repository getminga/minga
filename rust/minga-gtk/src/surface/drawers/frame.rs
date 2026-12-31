use std::cell::{Cell, RefCell};
use std::rc::Rc;

use gtk::prelude::*;
use gtk::subclass::prelude::*;

use super::{Actions, DEFAULT_PERCENT, MAX_PERCENT, MIN_PERCENT, glib, gtk};

const MIN_HEIGHT: i32 = 100;
type WidthCallback = Box<dyn Fn(i32)>;

mod imp {
    use super::*;

    pub struct DrawerFrame {
        pub(super) available: Cell<i32>,
        pub(super) percent: Cell<u8>,
        pub(super) resizable: Cell<bool>,
        pub(super) sidebar_mode: Cell<bool>,
        pub(super) preview: Cell<Option<i32>>,
        pub(super) width: Cell<i32>,
        pub(super) on_width_change: RefCell<Option<WidthCallback>>,
    }

    impl Default for DrawerFrame {
        fn default() -> Self {
            Self {
                available: Cell::new(0),
                percent: Cell::new(DEFAULT_PERCENT),
                resizable: Cell::new(false),
                sidebar_mode: Cell::new(false),
                preview: Cell::new(None),
                width: Cell::new(0),
                on_width_change: RefCell::new(None),
            }
        }
    }

    #[glib::object_subclass]
    impl ObjectSubclass for DrawerFrame {
        const NAME: &'static str = "MingaStructuredListDrawerFrame";
        type Type = super::DrawerFrame;
        type ParentType = gtk::Widget;

        fn class_init(class: &mut Self::Class) {
            class.set_css_name("minga-structured-list-drawer");
            class.set_accessible_role(gtk::AccessibleRole::Region);
        }
    }

    impl ObjectImpl for DrawerFrame {
        fn dispose(&self) {
            if let Some(child) = self.obj().first_child() {
                child.unparent();
            }
        }
    }

    impl WidgetImpl for DrawerFrame {
        fn measure(&self, orientation: gtk::Orientation, for_size: i32) -> (i32, i32, i32, i32) {
            let Some(child) = self.obj().first_child() else {
                return (0, 0, -1, -1);
            };
            if orientation == gtk::Orientation::Horizontal {
                // The leading slot reserves its own width. Rows must fit the sash, not push it out.
                let natural = if self.sidebar_mode.get() {
                    0
                } else {
                    child.measure(orientation, for_size).1
                };
                return (0, natural, -1, -1);
            }
            if self.sidebar_mode.get() {
                return (0, child.measure(orientation, for_size).1, -1, -1);
            }
            let available = self.available.get();
            if available <= 0 {
                return (0, MIN_HEIGHT, -1, -1);
            }
            let desired = if self.resizable.get() {
                self.preview
                    .get()
                    .unwrap_or_else(|| portion(available, self.percent.get()))
            } else {
                portion(available, DEFAULT_PERCENT)
            };
            let target = clamp_height(desired, available);
            (MIN_HEIGHT.min(target), target, -1, -1)
        }

        fn size_allocate(&self, width: i32, height: i32, _baseline: i32) {
            if let Some(child) = self.obj().first_child() {
                let (minimum, _, _, _) = child.measure(gtk::Orientation::Horizontal, -1);
                let _ = child.measure(gtk::Orientation::Vertical, width.max(minimum));
                child.size_allocate(&gtk::Allocation::new(0, 0, width, height), -1);
            }
            if width > 0
                && self.width.replace(width) != width
                && let Some(callback) = self.on_width_change.borrow().as_ref()
            {
                callback(width);
            }
        }
    }
}

glib::wrapper! {
    pub struct DrawerFrame(ObjectSubclass<imp::DrawerFrame>)
        @extends gtk::Widget,
        @implements gtk::Accessible, gtk::Buildable, gtk::ConstraintTarget;
}

impl DrawerFrame {
    pub(super) fn new(child: &impl IsA<gtk::Widget>) -> Self {
        let frame: Self = glib::Object::new();
        child.set_parent(&frame);
        frame
    }

    pub(super) fn set_available_height(&self, height: i32) {
        let height = height.max(0);
        if self.imp().available.replace(height) != height {
            self.queue_resize();
        }
    }

    pub(super) fn set_resizable(&self, resizable: bool) {
        if self.imp().resizable.replace(resizable) != resizable {
            self.queue_resize();
        }
    }

    pub(super) fn set_sidebar_mode(&self, enabled: bool) {
        if self.imp().sidebar_mode.replace(enabled) != enabled {
            self.queue_resize();
        }
    }

    pub(super) fn set_height_percent(&self, percent: u8) {
        let percent = percent.clamp(MIN_PERCENT, MAX_PERCENT);
        if self.imp().percent.replace(percent) != percent {
            self.queue_resize();
        }
    }

    pub(super) fn set_preview(&self, pixels: Option<i32>) {
        if self.imp().preview.replace(pixels) != pixels {
            self.queue_resize();
        }
    }

    pub(super) fn set_on_width_change(&self, callback: impl Fn(i32) + 'static) {
        *self.imp().on_width_change.borrow_mut() = Some(Box::new(callback));
    }
}

fn portion(available: i32, percent: u8) -> i32 {
    (f64::from(available) * f64::from(percent) / 100.0).round() as i32
}

fn clamp_height(height: i32, available: i32) -> i32 {
    height.max(MIN_HEIGHT).min(portion(available, MAX_PERCENT))
}

#[derive(Clone, Copy)]
struct DragStart {
    offer: u64,
    surface_y: Option<f64>,
    pixels: i32,
}

impl DragStart {
    fn translation(self, gesture: &gtk::GestureDrag, dy: f64) -> f64 {
        self.surface_y
            .zip(
                gesture
                    .current_event()
                    .and_then(|event| event.position())
                    .map(|(_, y)| y),
            )
            .map_or(dy, |(start, current)| current - start)
    }
}

pub(super) fn wire_resize(frame: &DrawerFrame, divider: &gtk::Box, actions: &Rc<Actions>) {
    let drag = gtk::GestureDrag::builder().button(1).build();
    let start = Rc::new(Cell::new(None::<DragStart>));
    let weak = frame.downgrade();
    let capture = Rc::clone(&start);
    let current = Rc::clone(actions);
    drag.connect_drag_begin(move |gesture, _, _| {
        let offer = current.offer.get();
        if offer == 0 || !current.resizable.get() {
            capture.set(None);
            return;
        }
        capture.set(weak.upgrade().map(|frame| {
            DragStart {
                offer,
                surface_y: gesture
                    .current_event()
                    .and_then(|event| event.position())
                    .map(|(_, y)| y),
                pixels: frame.height(),
            }
        }));
    });
    let weak = frame.downgrade();
    let capture = Rc::clone(&start);
    let current = Rc::clone(actions);
    drag.connect_drag_update(move |gesture, _, dy| {
        if let Some((frame, start)) = weak.upgrade().zip(capture.get())
            && current.offer.get() == start.offer
        {
            let pixels = (f64::from(start.pixels) - start.translation(gesture, dy)).round() as i32;
            let min = portion(frame.imp().available.get(), MIN_PERCENT);
            frame.set_preview(Some(pixels.max(min)));
        }
    });
    let weak = frame.downgrade();
    let capture = Rc::clone(&start);
    let current = Rc::clone(actions);
    drag.connect_drag_end(move |gesture, _, dy| {
        let Some((frame, start)) = weak.upgrade().zip(capture.take()) else {
            return;
        };
        frame.set_preview(None);
        let available = frame.imp().available.get();
        let dy = start.translation(gesture, dy);
        if available > 0 && dy.abs() >= 1.0 {
            let share = (f64::from(start.pixels) - dy) / f64::from(available);
            let height_percent =
                u64::from(((share * 100.0).round() as u8).clamp(MIN_PERCENT, MAX_PERCENT));
            current.send_for_offer(start.offer, b"resize".to_vec(), height_percent);
        }
    });
    let weak = frame.downgrade();
    drag.connect_cancel(move |_, _| {
        start.set(None);
        if let Some(frame) = weak.upgrade() {
            frame.set_preview(None);
        }
    });
    divider.add_controller(drag);

    let double_click = gtk::GestureClick::builder().button(1).build();
    let pending = Rc::new(Cell::new(None::<u64>));
    let capture = Rc::clone(&pending);
    let current = Rc::clone(actions);
    double_click.connect_pressed(move |_, n, _, _| {
        if n == 2 && current.resizable.get() && current.offer.get() != 0 {
            capture.set(Some(current.offer.get()));
        } else {
            capture.set(None);
        }
    });
    let current = Rc::clone(actions);
    double_click.connect_released(move |_, n, _, _| {
        if n == 2
            && let Some(offer) = pending.take()
        {
            current.send_for_offer(offer, b"resize".to_vec(), u64::from(DEFAULT_PERCENT));
        }
    });
    divider.add_controller(double_click);
}
