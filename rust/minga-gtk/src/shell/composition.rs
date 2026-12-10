//! The input method composition lifecycle: whether text the input method commits was composed, and so goes to the document it was composed in, or was typed and goes out as keys (`macos/Sources/Views/Editor/IMEComposition.swift`, `EditorNSView+IME.swift`).
//!
//! The two mistakes are not equally bad. A composed commit taken as typed sends é as a key press, which in insert mode still inserts é. A typed commit taken as composed turns a normal-mode `j` into document text. So the composing flag never outlives its composition: it ends at the next key press, before the input method sees that key, because every commit that was not composed is caused by a key press. Input methods order their signals differently (GTK's simple input method emits an empty preedit, the preedit end and then the commit, all inside one key's filtering; Fcitx5 commits first; Wayland's text-input-v3 commits and then updates the preedit), and every one of those orders lands before the next key press.
//!
//! [`Composition`] is the state machine, with no GTK in it. [`Ime`] connects it to a GTK input method context: it filters keys itself (no `EventControllerKey::set_im_context`), so a key's handling starts at one explicit point, and it suppresses the signals a cancel's `reset` emits.

use std::cell::RefCell;
use std::rc::{Rc, Weak};

use gtk::prelude::*;
use gtk4 as gtk;

use super::keys::{self, Commit, CommitOwner};
use crate::editor::Preedit;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Phase {
    /// No composition: a commit was typed.
    Idle,
    /// A non-empty preedit started a composition, which has not ended.
    Composing,
    /// The preedit ended. A commit before the next key press still belongs to the composition.
    Ended,
}

/// What to do with a commit.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CommitAs {
    /// Typed text: route it by the current focus owner.
    Typed,
    /// Composed text: it goes to the owner the composition started in.
    Composed(CommitOwner),
    /// Send nothing: the text belongs to a composition that was cancelled or whose target is gone.
    Drop,
}

/// Whether the caller must cancel the composition before it continues.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Step {
    Continue,
    /// The composition's target is no longer the focus owner: cancel it, then call again.
    NeedsCancel,
}

/// The composition state, driven by the input method's signals, key presses and the committed focus owner.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Composition {
    phase: Phase,
    /// The focus owner when the composition started.
    target: Option<CommitOwner>,
    preedit: Option<Preedit>,
    /// Set by a cancel and cleared by the next key press: what the input method emits while it is reset is ignored.
    suppressed: bool,
}

impl Default for Composition {
    fn default() -> Composition {
        Composition {
            phase: Phase::Idle,
            target: None,
            preedit: None,
            suppressed: false,
        }
    }
}

impl Composition {
    /// A key press, before the input method sees it. `current` is the focus owner now.
    pub fn key_pressed(&mut self, current: CommitOwner) -> Step {
        if self.phase == Phase::Composing && self.target != Some(current) {
            return Step::NeedsCancel;
        }
        self.suppressed = false;
        if self.phase == Phase::Ended {
            self.phase = Phase::Idle;
            self.target = None;
        }
        // A composition stays under way: a dead key followed by `e` is still composing.
        Step::Continue
    }

    /// The preedit changed to `text`, with the input method's cursor `cursor_chars` characters in.
    pub fn preedit_changed(
        &mut self,
        text: &str,
        cursor_chars: usize,
        current: CommitOwner,
    ) -> Step {
        if self.suppressed {
            return Step::Continue;
        }
        if text.is_empty() {
            // An input method may clear the preedit just before it commits, so the composition lasts.
            self.preedit = None;
            return Step::Continue;
        }
        match self.phase {
            Phase::Idle | Phase::Ended => {
                self.phase = Phase::Composing;
                self.target = Some(current);
            }
            Phase::Composing if self.target != Some(current) => return Step::NeedsCancel,
            Phase::Composing => {}
        }
        let cursor = text
            .char_indices()
            .nth(cursor_chars)
            .map_or(text.len(), |(at, _)| at);
        self.preedit = Some(Preedit {
            text: text.to_string(),
            cursor,
        });
        Step::Continue
    }

    /// The preedit ended. The composition's commit may still come, so it ends rather than going idle.
    pub fn preedit_ended(&mut self) {
        if self.suppressed {
            return;
        }
        self.preedit = None;
        if self.phase == Phase::Composing {
            self.phase = Phase::Ended;
        }
    }

    /// The input method committed text while `current` owns focus.
    pub fn committed(&mut self, current: CommitOwner) -> CommitAs {
        let commit = if self.suppressed {
            CommitAs::Drop
        } else {
            match self.phase {
                Phase::Idle => CommitAs::Typed,
                Phase::Composing | Phase::Ended => match self.target {
                    // macOS's `imeCommitTargetIsCurrent`.
                    Some(target) if target == current => CommitAs::Composed(target),
                    _ => CommitAs::Drop,
                },
            }
        };
        self.phase = Phase::Idle;
        self.target = None;
        self.preedit = None;
        commit
    }

    /// Whether a composition under way must be cancelled because its target is no longer the focus owner. An ended one needs no reset: a late commit is dropped by the target check.
    pub fn target_changed(&self, current: CommitOwner) -> bool {
        self.phase == Phase::Composing && self.target != Some(current)
    }

    /// Cancels the composition. The caller then resets the input method, whose signals are ignored until the next key press, and clears the overlay.
    pub fn cancel(&mut self) {
        self.phase = Phase::Idle;
        self.target = None;
        self.preedit = None;
        self.suppressed = true;
    }

    /// The window lost focus: as a preedit end, because an input method may commit the preedit on focus-out, and that commit lands as composed in its own target.
    pub fn focus_lost(&mut self) {
        self.preedit_ended();
    }

    /// The preedit to draw at the caret.
    pub fn preedit(&self) -> Option<&Preedit> {
        self.preedit.as_ref()
    }
}

/// What to send for `text` committed as `commit`, with `current` the focus owner now.
pub fn route(text: &str, commit: CommitAs, current: CommitOwner) -> Option<Commit> {
    match commit {
        CommitAs::Typed => Some(keys::commit(text, false, current)),
        CommitAs::Composed(owner) => Some(keys::commit(text, true, owner)),
        CommitAs::Drop => None,
    }
}

type OwnerFn = dyn Fn() -> CommitOwner;
type PreeditFn = dyn Fn(Option<Preedit>);
type CommitFn = dyn Fn(Option<Commit>);

/// A GTK input method context driving a [`Composition`]. The shell and the GTK-level test both use it, so the test checks the wiring the app runs.
pub struct Ime {
    im: gtk::IMContext,
    composition: RefCell<Composition>,
    owner: Box<OwnerFn>,
    preedit: Box<PreeditFn>,
    commit: Box<CommitFn>,
}

impl Ime {
    /// Connects `im`'s signals. `owner` reads the committed focus owner, `preedit` draws or clears the preedit, and `commit` receives what to send for each commit (`None` to send nothing).
    pub fn connect(
        im: &impl IsA<gtk::IMContext>,
        owner: impl Fn() -> CommitOwner + 'static,
        preedit: impl Fn(Option<Preedit>) + 'static,
        commit: impl Fn(Option<Commit>) + 'static,
    ) -> Rc<Ime> {
        let ime = Rc::new(Ime {
            im: im.clone().upcast(),
            composition: RefCell::new(Composition::default()),
            owner: Box::new(owner),
            preedit: Box::new(preedit),
            commit: Box::new(commit),
        });
        let weak = Rc::downgrade(&ime);
        ime.im.connect_preedit_changed(move |im| {
            let Some(ime) = weak.upgrade() else { return };
            let (text, _, cursor) = im.preedit_string();
            let current = (ime.owner)();
            let step = ime.composition.borrow_mut().preedit_changed(
                &text,
                usize::try_from(cursor).unwrap_or(0),
                current,
            );
            if step == Step::NeedsCancel {
                ime.cancel();
            }
            ime.show_preedit();
        });
        let weak: Weak<Ime> = Rc::downgrade(&ime);
        ime.im.connect_preedit_end(move |_| {
            let Some(ime) = weak.upgrade() else { return };
            ime.composition.borrow_mut().preedit_ended();
            ime.show_preedit();
        });
        let weak: Weak<Ime> = Rc::downgrade(&ime);
        ime.im.connect_commit(move |_, text| {
            let Some(ime) = weak.upgrade() else { return };
            let current = (ime.owner)();
            let commit = ime.composition.borrow_mut().committed(current);
            ime.show_preedit();
            (ime.commit)(route(text, commit, current));
        });
        ime
    }

    pub fn context(&self) -> &gtk::IMContext {
        &self.im
    }

    /// A key press: starts the key's handling, then lets the input method filter it. `filter` runs the input method on the key; true means the input method took it.
    pub fn key_pressed_with(&self, filter: impl FnOnce(&gtk::IMContext) -> bool) -> bool {
        let current = (self.owner)();
        let step = self.composition.borrow_mut().key_pressed(current);
        if step == Step::NeedsCancel {
            self.cancel();
            // The key is not dropped: after the cancel it starts a new turn.
            let _ = self.composition.borrow_mut().key_pressed(current);
        }
        filter(&self.im)
    }

    /// [`Ime::key_pressed_with`] for the event GTK is delivering.
    pub fn key_pressed(&self, event: &gtk::gdk::Event) -> bool {
        self.key_pressed_with(|im| im.filter_keypress(event))
    }

    /// A key release, which the input method also needs: IBus tracks releases, and the simple input method commits a held Ctrl+Shift hex code on the release. A release never starts a key's handling.
    pub fn key_released(&self, event: &gtk::gdk::Event) -> bool {
        self.im.filter_keypress(event)
    }

    /// Cancels a composition whose target is no longer the focus owner, as macOS does after each applied frame, and keeps the preedit on the active pane.
    pub fn check_target(&self) {
        let changed = self.composition.borrow().target_changed((self.owner)());
        if changed {
            self.cancel();
        }
        self.show_preedit();
    }

    /// The window lost focus: the input method is told first, since it may commit on focus-out.
    pub fn focus_out(&self) {
        self.im.focus_out();
        self.composition.borrow_mut().focus_lost();
        self.show_preedit();
    }

    pub fn focus_in(&self) {
        self.im.focus_in();
    }

    /// Cancels the composition and resets the input method. Suppression is set before the reset, so what the reset emits is ignored.
    pub fn cancel(&self) {
        self.composition.borrow_mut().cancel();
        self.im.reset();
        self.show_preedit();
    }

    fn show_preedit(&self) {
        let preedit = self.composition.borrow().preedit().cloned();
        (self.preedit)(preedit);
    }
}

#[cfg(test)]
mod tests;
