use std::cell::{Cell, RefCell};
use std::rc::Rc;

use gtk::prelude::*;
use gtk::{gdk, glib, graphene};

use super::{Actions, Command, Offer, RetainedOutput, Rows, gtk};

#[derive(Clone, Copy)]
enum Destination {
    Top(u32),
    End,
}

#[derive(Default)]
struct Scroll {
    sequence: u32,
    applied_resume: u32,
    reading_anchor: Option<u32>,
    observed: Option<(u32, u32)>,
    target: Option<Destination>,
    reveal_selection: Option<u32>,
    held: bool,
}

impl Scroll {
    fn record_scroll_away(
        &mut self,
        row_id: u32,
        following: bool,
        at_end: bool,
        motion: &NativeMotion,
    ) -> Option<u32> {
        if following && at_end && self.reading_anchor.is_none() {
            return None;
        }
        // The same row after a key or Latest click is a new user intent.
        // Coalesce only repeated measurements that didn't cross that boundary.
        if !motion.after_input.replace(false) && self.reading_anchor == Some(row_id) {
            return None;
        }
        self.reading_anchor = Some(row_id);
        self.sequence = self.sequence.wrapping_add(1).max(1);
        Some(self.sequence)
    }

    fn accept_follow(&mut self, acknowledged: u32, generation: u32, motion: &NativeMotion) {
        if acknowledged != self.sequence {
            return;
        }

        let resumed = generation != self.applied_resume;
        if resumed || self.reading_anchor.is_some() {
            // Input after a key or Latest click is newer than the rejected
            // hold, even if GTK hasn't measured it and sent a sequence yet.
            if !resumed && !motion.after_input.get() {
                motion.stop();
            }
            self.applied_resume = generation;
            self.reading_anchor = None;
            self.target = Some(Destination::End);
        }
    }
}

#[derive(Default)]
pub(super) struct NativeMotion {
    sample: Cell<Option<f64>>,
    after_input: Cell<bool>,
}

impl NativeMotion {
    fn sample(&self, value: f64) {
        if self.sample.get().is_none() {
            self.sample.set(Some(value));
        }
    }

    fn moved(&self, value: f64) -> bool {
        if self
            .sample
            .take()
            .is_some_and(|old| (value - old).abs() >= 0.5)
        {
            self.sample.set(Some(value));
            return true;
        }
        false
    }

    pub(super) fn before_discrete_input(&self) {
        self.sample.set(None);
        self.after_input.set(true);
    }

    fn stop(&self) {
        self.sample.set(None);
        self.after_input.set(false);
    }
}

pub(super) struct Viewport {
    list: gtk::ListView,
    adjustment: gtk::Adjustment,
    rows: super::rows::Realized,
    actions: Rc<Actions>,
    scroll: RefCell<Scroll>,
    needs_measure: Cell<bool>,
    measured_size: Cell<(i32, i32)>,
    set_held: Box<dyn Fn(bool)>,
}

impl Viewport {
    pub(super) fn new(
        scroller: &gtk::ScrolledWindow,
        rows: &Rows,
        actions: &Rc<Actions>,
        set_held: impl Fn(bool) + 'static,
    ) -> Rc<Self> {
        let viewport = Rc::new(Self {
            list: rows.view.clone(),
            adjustment: scroller.vadjustment(),
            rows: Rc::clone(&rows.realized),
            actions: Rc::clone(actions),
            scroll: RefCell::new(Scroll::default()),
            needs_measure: Cell::new(true),
            measured_size: Cell::new((0, 0)),
            set_held: Box::new(set_held),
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
        self.actions.native_motion.stop();
        *self.scroll.borrow_mut() = Scroll::default();
    }

    pub(super) fn present(&self, next: &RetainedOutput, old: Option<&RetainedOutput>) {
        let mut scroll = self.scroll.borrow_mut();
        let shown = &next.presentation;
        let old = old.filter(|old| Offer::from(&old.presentation) == Offer::from(shown));
        let Some(old) = old else {
            let anchor = if shown.follow != 0 {
                None
            } else if shown.anchor_id != 0 {
                Some(shown.anchor_id)
            } else {
                // Opening from a notification selects its row before the
                // frontend has reported a viewport anchor.
                next.row_index(shown.selected_id).map(|_| shown.selected_id)
            };
            self.actions.native_motion.stop();
            *scroll = Scroll {
                sequence: shown.scroll_sequence,
                applied_resume: shown.resume_generation,
                reading_anchor: anchor,
                target: Some(anchor.map_or(Destination::End, Destination::Top)),
                held: shown.follow == 0,
                ..Scroll::default()
            };
            (self.set_held)(scroll.held);
            self.measure_after_layout();
            return;
        };

        let previous = &old.presentation;
        if shown.follow != 0 {
            // An older acknowledgement cannot erase a newer scroll-away.
            scroll.accept_follow(
                shown.scroll_sequence,
                shown.resume_generation,
                &self.actions.native_motion,
            );
        } else if scroll.reading_anchor.is_none() {
            scroll.reading_anchor = self
                .first_visible()
                .or_else(|| (shown.anchor_id != 0).then_some(shown.anchor_id));
        }
        if let Some(anchor) = scroll.reading_anchor
            && (!next.same_row_generation(old) || next.row_index(anchor).is_none())
        {
            // A replacement invalidates GTK's position tracker even if the ID
            // survives. Pruning a held row clamps by identity, never by offset.
            scroll.target = Some(Destination::Top(anchor));
        }
        if shown.follow != 0 || shown.selected_id != previous.selected_id {
            scroll.reveal_selection = None;
        }
        if shown.follow == 0
            && shown.scroll_sequence == scroll.sequence
            && shown.resume_generation == previous.resume_generation
            && shown.selected_id != previous.selected_id
            && shown.level_mask == previous.level_mask
            && shown.subsystem_mask == previous.subsystem_mask
            && shown.query == previous.query
            && next.row_index(previous.selected_id).is_some()
            && next.row_index(shown.selected_id).is_some()
        {
            // This is a committed keyboard/click selection, not a filter or
            // eviction clamping the selection. Reveal it only if offscreen.
            scroll.reveal_selection = Some(shown.selected_id);
        }
        self.update_held(&mut scroll, shown.follow == 0);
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
        let Some(next) = self.actions.current.borrow().clone() else {
            return;
        };
        if size.1 <= 0 || next.rows.is_empty() {
            return;
        }
        let shown = &next.presentation;
        let offer = Offer::from(shown);
        let mut scroll = self.scroll.borrow_mut();
        let first = self.first_visible();
        let value = self.adjustment.value();
        let end =
            (self.adjustment.upper() - self.adjustment.page_size()).max(self.adjustment.lower());
        let at_end = end - value < 1.0;
        let native_moved = self.actions.native_motion.moved(value);
        if native_moved {
            // Native wheel, scrollbar, and kinetic motion may span frames. A
            // quiet frame ends observation of that gesture; layout changes on
            // their own do not start another hold.
            self.measure_after_layout();
            scroll.target = None;
            scroll.reveal_selection = None;
            if let Some(row_id) = first
                && let Some(scroll_seq) = scroll.record_scroll_away(
                    row_id,
                    shown.follow != 0,
                    at_end,
                    &self.actions.native_motion,
                )
            {
                self.actions
                    .send(offer, Command::ScrollAway { row_id, scroll_seq });
            }
        }

        if let Some(selected) = scroll.reveal_selection.take()
            && !self.bounds(selected).is_some_and(|rect| self.visible(rect))
        {
            scroll.reading_anchor = Some(selected);
            scroll.target = Some(Destination::Top(selected));
        }
        self.update_held(&mut scroll, shown.follow == 0);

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
                self.actions.send(
                    offer,
                    Command::ObserveViewport {
                        row_id,
                        resume_generation: shown.resume_generation,
                    },
                );
            }
        }
    }

    fn align_top(&self, id: u32, index: usize, value: f64, end: f64) -> bool {
        if let Some(bounds) = self.bounds(id) {
            let target = (value + f64::from(bounds.y())).clamp(self.adjustment.lower(), end);
            self.move_adjustment(value, target)
        } else {
            // GTK 4.14 can reveal an item by position but can't specify start
            // alignment. Realize the target first, then align its measured top.
            self.list
                .scroll_to(index as u32, gtk::ListScrollFlags::empty(), None);
            true
        }
    }

    fn align_end(&self, next: &RetainedOutput, value: f64, end: f64) -> bool {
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

    fn update_held(&self, scroll: &mut Scroll, held: bool) {
        let held = held || scroll.reading_anchor.is_some();
        if scroll.held != held {
            scroll.held = held;
            (self.set_held)(held);
        }
    }

    fn bounds(&self, id: u32) -> Option<graphene::Rect> {
        let widget = self.rows.borrow().get(&id)?.upgrade()?;
        self.row_bounds(&widget)
    }

    fn row_bounds(&self, widget: &gtk::Widget) -> Option<graphene::Rect> {
        // GTK keeps overscan items bound too. They count only once allocated;
        // of the allocated rows, include even a partially visible first row.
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

    fn first_visible(&self) -> Option<u32> {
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
                .actions
                .native_motion
                .sample(viewport.adjustment.value());
            viewport.measure_after_layout();
        }
        glib::Propagation::Proceed
    });
    widget.add_controller(capture);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn explicit_follow_retires_motion_in_flight_but_not_a_later_scroll() {
        let mut state = Scroll {
            applied_resume: 4,
            sequence: 9,
            ..Scroll::default()
        };

        // Fresh input after the request can arrive before its acknowledgement.
        let motion = NativeMotion::default();
        motion.sample(200.0);
        state.accept_follow(9, 5, &motion);
        assert!(matches!(state.target.take(), Some(Destination::End)));
        assert!(motion.moved(180.0));

        // A subsequent physical scroll still holds across a repeated frame.
        state.reading_anchor = Some(12);
        state.sequence = 10;
        state.accept_follow(9, 5, &motion);
        assert_eq!(state.reading_anchor, Some(12));
        assert!(state.target.is_none());
    }

    #[test]
    fn following_acknowledgement_releases_a_scroll_rejected_by_a_filter() {
        let mut state = Scroll {
            applied_resume: 5,
            sequence: 10,
            reading_anchor: Some(12),
            ..Scroll::default()
        };

        let motion = NativeMotion::default();
        motion.sample(200.0);
        state.accept_follow(10, 5, &motion);

        assert!(!motion.moved(180.0));
        assert!(state.reading_anchor.is_none());
        assert!(matches!(state.target.take(), Some(Destination::End)));
    }

    #[test]
    fn a_key_or_latest_click_retires_the_prior_gesture_before_the_acknowledgement() {
        let motion = NativeMotion::default();
        motion.sample(200.0);
        assert!(motion.moved(180.0));

        // The following key or button sends its intent between wheel motion
        // and the next measurement, before a new frame from the BEAM.
        motion.before_discrete_input();
        assert!(!motion.moved(160.0));
        assert!(!motion.moved(140.0));

        motion.sample(140.0);
        assert!(motion.moved(120.0), "a fresh wheel input can hold again");
    }

    #[test]
    fn a_rejected_hold_does_not_discard_wheel_input_after_a_key() {
        let motion = NativeMotion::default();
        let mut state = Scroll {
            applied_resume: 4,
            sequence: 9,
            reading_anchor: Some(12),
            ..Scroll::default()
        };

        motion.before_discrete_input();
        motion.sample(140.0);

        state.accept_follow(9, 4, &motion);
        assert!(state.reading_anchor.is_none());
        assert!(motion.moved(120.0));
        assert_eq!(state.record_scroll_away(12, true, false, &motion), Some(10));

        state.accept_follow(9, 5, &motion);
        assert_eq!(state.reading_anchor, Some(12));
    }

    #[test]
    fn fresh_movement_within_the_same_row_survives_an_in_flight_resume() {
        let motion = NativeMotion::default();
        let mut state = Scroll {
            applied_resume: 4,
            sequence: 9,
            reading_anchor: Some(12),
            ..Scroll::default()
        };
        assert_eq!(state.record_scroll_away(12, false, false, &motion), None);

        motion.before_discrete_input();
        motion.sample(140.0);
        assert!(motion.moved(120.0));
        assert_eq!(
            state.record_scroll_away(12, false, false, &motion),
            Some(10)
        );

        state.accept_follow(9, 5, &motion);
        assert_eq!(state.reading_anchor, Some(12));
        assert!(state.target.is_none());
        assert_eq!(state.record_scroll_away(12, false, false, &motion), None);
    }
}
