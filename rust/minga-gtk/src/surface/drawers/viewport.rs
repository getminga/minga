use std::cell::{Cell, RefCell};
use std::collections::BTreeMap;
use std::rc::Rc;

use gtk::prelude::*;
use gtk::{gdk, glib, graphene};
use minga_frontend_core::StructuredListChrome;
use minga_wire::generated::messages::GuiStructuredList;

use super::{Actions, FLAG_FOLLOW, gtk};

pub(super) type RealizedWidgets = Rc<RefCell<BTreeMap<u64, glib::WeakRef<gtk::Widget>>>>;

#[derive(Clone, Copy)]
enum Destination {
    Top(u64),
    End,
}

#[derive(Default)]
struct Scroll {
    sequence: u32,
    applied_resume: u32,
    reading_anchor: Option<u64>,
    laid_out_first: Option<u64>,
    observed: Option<(u64, u32)>,
    motion: NativeMotion,
    target: Option<Destination>,
    reveal_selection: Option<u64>,
    held: bool,
}

impl Scroll {
    fn hold_after_motion(
        &mut self,
        row_id: Option<u64>,
        following: bool,
        at_end: bool,
    ) -> Option<(u64, u32)> {
        self.target = None;
        self.reveal_selection = None;
        let row_id = row_id?;
        if following && at_end && self.reading_anchor.is_none() {
            return None;
        }
        if !std::mem::take(&mut self.motion.after_input) && self.reading_anchor == Some(row_id) {
            return None;
        }
        self.reading_anchor = Some(row_id);
        self.sequence = self.sequence.wrapping_add(1).max(1);
        Some((row_id, self.sequence))
    }

    fn before_discrete_input(
        &mut self,
        value: f64,
        following: bool,
        at_end: bool,
        retained: impl FnOnce(u64) -> bool,
    ) -> Option<(u64, u32)> {
        let hold = if self.motion.moved(value) {
            let last_visible = self.laid_out_first.filter(|&id| retained(id));
            self.hold_after_motion(last_visible, following, at_end)
        } else {
            None
        };
        self.motion.sample = None;
        self.motion.after_input = true;
        if hold.is_some() {
            self.observed = None;
        }
        hold
    }

    fn present_selection(&mut self, next: &StructuredListChrome, previous: &GuiStructuredList) {
        let shown = &next.drawer;
        let following = shown.flags & FLAG_FOLLOW != 0;
        let new_scroll_ack = shown.scroll_sequence != previous.scroll_sequence;
        if following || new_scroll_ack || shown.selected_id != previous.selected_id {
            self.reveal_selection = None;
        }
        if !following
            && !new_scroll_ack
            && shown.scroll_sequence == self.sequence
            && shown.resume_generation == previous.resume_generation
            && shown.selected_id != previous.selected_id
            && next.row_index(previous.selected_id).is_some()
            && next.row_index(shown.selected_id).is_some()
        {
            self.reveal_selection = Some(shown.selected_id);
        }
    }

    fn accept_follow(&mut self, acknowledged: u32, generation: u32) {
        if acknowledged != self.sequence {
            return;
        }
        let resumed = generation != self.applied_resume;
        if resumed || self.reading_anchor.is_some() {
            if !resumed && !self.motion.after_input {
                self.motion = NativeMotion::default();
            }
            self.applied_resume = generation;
            self.reading_anchor = None;
            self.target = Some(Destination::End);
        }
    }
}

#[derive(Default)]
struct NativeMotion {
    sample: Option<f64>,
    after_input: bool,
}

impl NativeMotion {
    fn sample(&mut self, value: f64) {
        self.sample.get_or_insert(value);
    }

    fn moved(&mut self, value: f64) -> bool {
        if self
            .sample
            .take()
            .is_some_and(|old| (value - old).abs() >= 0.5)
        {
            self.sample = Some(value);
            return true;
        }
        false
    }
}

pub(super) struct Viewport {
    list: gtk::ListView,
    adjustment: gtk::Adjustment,
    rows: RealizedWidgets,
    actions: Rc<Actions>,
    current: Rc<RefCell<Option<std::sync::Arc<StructuredListChrome>>>>,
    scroll: RefCell<Scroll>,
    needs_measure: Cell<bool>,
    measured_size: Cell<(i32, i32)>,
}

impl Viewport {
    pub(super) fn new(
        scroller: &gtk::ScrolledWindow,
        list: &gtk::ListView,
        rows: RealizedWidgets,
        actions: &Rc<Actions>,
        current: Rc<RefCell<Option<std::sync::Arc<StructuredListChrome>>>>,
    ) -> Rc<Self> {
        let viewport = Rc::new(Self {
            list: list.clone(),
            adjustment: scroller.vadjustment(),
            rows,
            actions: Rc::clone(actions),
            current,
            scroll: RefCell::new(Scroll::default()),
            needs_measure: Cell::new(true),
            measured_size: Cell::new((0, 0)),
        });
        viewport.connect_layout();
        let weak = Rc::downgrade(&viewport);
        viewport.adjustment.connect_changed(move |_| {
            if let Some(viewport) = weak.upgrade() {
                viewport.needs_measure.set(true);
            }
        });
        let weak = Rc::downgrade(&viewport);
        viewport.adjustment.connect_value_changed(move |_| {
            if let Some(viewport) = weak.upgrade() {
                viewport.needs_measure.set(true);
            }
        });
        watch_pointer(scroller, &viewport, |event| {
            matches!(
                event.event_type(),
                gdk::EventType::Scroll | gdk::EventType::TouchUpdate
            )
        });
        watch_pointer(&scroller.vscrollbar(), &viewport, |event| {
            event.event_type() == gdk::EventType::ButtonPress
                || (event.event_type() == gdk::EventType::MotionNotify
                    && event.modifier_state().intersects(
                        gdk::ModifierType::BUTTON1_MASK | gdk::ModifierType::BUTTON2_MASK,
                    ))
        });
        viewport
    }

    pub(super) fn clear(&self) {
        *self.scroll.borrow_mut() = Scroll::default();
    }

    pub(super) fn before_key_input(&self) {
        if let Some(next) = self.current.borrow().as_deref()
            && next.drawer.focused != 0
        {
            self.before_discrete_input(next);
        }
    }

    pub(super) fn before_follow_latest(&self, offer: u64) {
        if let Some(next) = self.current.borrow().as_deref()
            && next.drawer.offer == offer
        {
            self.before_discrete_input(next);
        }
    }

    fn before_discrete_input(&self, next: &StructuredListChrome) {
        let shown = &next.drawer;
        let following = shown.flags & FLAG_FOLLOW != 0;
        let value = self.adjustment.value();
        let mut scroll = self.scroll.borrow_mut();
        if let Some((row_id, seq)) =
            scroll.before_discrete_input(value, following, self.end() - value < 1.0, |id| {
                next.row_index(id).is_some()
            })
        {
            self.actions.send_payload_for_offer(
                shown.offer,
                b"scroll_away".to_vec(),
                row_id,
                u64::from(seq),
                Vec::new(),
            );
            scroll.held = scroll.held || !following || scroll.reading_anchor.is_some();
        }
    }

    pub(super) fn present(&self, next: &StructuredListChrome, old: Option<&StructuredListChrome>) {
        let mut scroll = self.scroll.borrow_mut();
        let shown = &next.drawer;
        let following = shown.flags & FLAG_FOLLOW != 0;
        let old = old.filter(|old| old.drawer.offer == shown.offer);
        let Some(old) = old else {
            let anchor = if following {
                None
            } else if shown.anchor_id != 0 {
                Some(shown.anchor_id)
            } else {
                next.row_index(shown.selected_id).map(|_| shown.selected_id)
            };
            *scroll = Scroll {
                sequence: shown.scroll_sequence,
                applied_resume: shown.resume_generation,
                reading_anchor: anchor,
                target: Some(anchor.map_or(Destination::End, Destination::Top)),
                held: !following,
                ..Scroll::default()
            };
            self.measure_after_layout();
            return;
        };

        let previous = &old.drawer;
        if following {
            scroll.accept_follow(shown.scroll_sequence, shown.resume_generation);
        } else if scroll.reading_anchor.is_none() {
            scroll.reading_anchor = self
                .first_visible()
                .or_else(|| (shown.anchor_id != 0).then_some(shown.anchor_id));
        }
        if let Some(anchor) = scroll.reading_anchor
            && (!next.same_row_generation(old) || next.row_index(anchor).is_none())
        {
            scroll.target = Some(Destination::Top(anchor));
        }
        scroll.present_selection(next, previous);
        scroll.held = !following || scroll.reading_anchor.is_some();
        self.measure_after_layout();
    }

    fn measure_after_layout(&self) {
        self.needs_measure.set(true);
        self.list.queue_draw();
    }

    fn connect_layout(self: &Rc<Self>) {
        let weak = Rc::downgrade(self);
        let handler = Rc::new(RefCell::new(
            None::<(gdk::FrameClock, glib::SignalHandlerId)>,
        ));
        let connected = Rc::clone(&handler);
        self.list.connect_map(move |list| {
            if let Some(clock) = list.frame_clock() {
                let weak = weak.clone();
                let id = clock.connect_after_paint(move |_| {
                    if let Some(viewport) = weak.upgrade() {
                        viewport.after_layout();
                    }
                });
                *connected.borrow_mut() = Some((clock, id));
            }
        });
        self.list.connect_unmap(move |_| {
            if let Some((clock, handler)) = handler.borrow_mut().take() {
                clock.disconnect(handler);
            }
        });
    }

    fn after_layout(&self) {
        let size = (self.list.width(), self.list.height());
        let size_changed = self.measured_size.replace(size) != size;
        if !self.needs_measure.replace(false) && !size_changed {
            return;
        }
        let Some(next) = self.current.borrow().clone() else {
            return;
        };
        let mut scroll = self.scroll.borrow_mut();
        if size.1 <= 0 || next.rows.is_empty() {
            scroll.laid_out_first = None;
            return;
        }
        let shown = &next.drawer;
        let following = shown.flags & FLAG_FOLLOW != 0;
        let first = self.first_visible();
        scroll.laid_out_first = first;
        let value = self.adjustment.value();
        let end = self.end();
        let at_end = end - value < 1.0;
        let native_moved = scroll.motion.moved(value);
        if native_moved {
            self.measure_after_layout();
            if let Some((row_id, seq)) = scroll.hold_after_motion(first, following, at_end) {
                self.actions.send_payload_for_offer(
                    shown.offer,
                    b"scroll_away".to_vec(),
                    row_id,
                    u64::from(seq),
                    Vec::new(),
                );
            }
        }

        if let Some(selected) = scroll.reveal_selection.take()
            && !self.bounds(selected).is_some_and(|rect| self.visible(rect))
        {
            scroll.reading_anchor = Some(selected);
            scroll.target = Some(Destination::Top(selected));
        }
        scroll.held = !following || scroll.reading_anchor.is_some();

        if scroll.target.is_none() && !scroll.held && !native_moved && !at_end {
            scroll.target = Some(Destination::End);
        }
        if let Some(target) = scroll.target.take() {
            let moving = match target {
                Destination::Top(id) => next.clamped_index(id).is_some_and(|index| {
                    let clamped = next.rows[index].id;
                    self.align_top(clamped, index, value, end)
                }),
                Destination::End => self.align_end(&next, value, end),
            };
            if moving {
                scroll.target = Some(target);
                self.needs_measure.set(true);
                return;
            }
        }

        if !native_moved && let Some(row_id) = first {
            if scroll.held {
                scroll.reading_anchor = Some(row_id);
            }
            let report = (row_id, shown.resume_generation);
            if scroll.observed != Some(report) {
                scroll.observed = Some(report);
                self.actions.send_payload_for_offer(
                    shown.offer,
                    b"observe_viewport".to_vec(),
                    row_id,
                    u64::from(shown.resume_generation),
                    Vec::new(),
                );
            }
        }
    }

    fn end(&self) -> f64 {
        (self.adjustment.upper() - self.adjustment.page_size()).max(self.adjustment.lower())
    }

    fn align_top(&self, id: u64, index: usize, value: f64, end: f64) -> bool {
        if let Some(bounds) = self.bounds(id) {
            let target = (value + f64::from(bounds.y())).clamp(self.adjustment.lower(), end);
            self.move_adjustment(value, target)
        } else {
            self.list
                .scroll_to(index as u32, gtk::ListScrollFlags::empty(), None);
            true
        }
    }

    fn align_end(&self, next: &StructuredListChrome, value: f64, end: f64) -> bool {
        let index = next.rows.len() - 1;
        if self.bounds(next.rows[index].id).is_none() {
            self.list
                .scroll_to(index as u32, gtk::ListScrollFlags::empty(), None);
            true
        } else {
            self.move_adjustment(value, end)
        }
    }

    fn move_adjustment(&self, value: f64, target: f64) -> bool {
        if (value - target).abs() < 1.0 {
            return false;
        }
        self.adjustment.set_value(target);
        true
    }

    fn bounds(&self, id: u64) -> Option<graphene::Rect> {
        let widget = self.rows.borrow().get(&id)?.upgrade()?;
        self.row_bounds(&widget)
    }

    fn row_bounds(&self, widget: &gtk::Widget) -> Option<graphene::Rect> {
        let row = widget.parent()?;
        row.is_mapped()
            .then(|| row.compute_bounds(&self.list))
            .flatten()
    }

    fn visible(&self, bounds: graphene::Rect) -> bool {
        bounds.height() > 0.0
            && bounds.y() < self.list.height() as f32
            && bounds.y() + bounds.height() > 0.0
    }

    fn first_visible(&self) -> Option<u64> {
        self.rows.borrow().iter().find_map(|(&id, row)| {
            let bounds = self.row_bounds(&row.upgrade()?)?;
            self.visible(bounds).then_some(id)
        })
    }
}

fn watch_pointer(
    widget: &impl IsA<gtk::Widget>,
    viewport: &Rc<Viewport>,
    is_scroll_input: impl Fn(&gdk::Event) -> bool + 'static,
) {
    let weak = Rc::downgrade(viewport);
    let capture = gtk::EventControllerLegacy::new();
    capture.set_propagation_phase(gtk::PropagationPhase::Capture);
    capture.connect_event(move |_, event| {
        if is_scroll_input(event)
            && let Some(viewport) = weak.upgrade()
        {
            viewport
                .scroll
                .borrow_mut()
                .motion
                .sample(viewport.adjustment.value());
            viewport.measure_after_layout();
        }
        glib::Propagation::Proceed
    });
    widget.add_controller(capture);
}
