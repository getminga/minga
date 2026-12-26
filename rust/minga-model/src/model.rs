//! The committed model and the one value that holds it.
//!
//! `Committed` is an immutable value: every field is private and read through `&self`, and its stores are `imbl` structures and `Arc` slices, so cloning it is cheap and a clone shares everything. `Model` holds the one committed value and replaces it whole when a frame passes (`Model::publish`); nothing else writes it.

use std::sync::Arc;

use imbl::OrdMap;

use crate::connection::{Delivery, FailureCause};
use crate::conversation::Conversation;
use crate::frame::{
    Decision, Fault, Frame, FrameEnd, Status, missing_reference, resource_refusal, status, validate,
};
use crate::pure::text::checked_text;
use crate::window::Window;
use minga_wire::generated::enums::FrameRejectionReason;
use minga_wire::hand::register_font::RegisterFont;
use minga_wire::outbound::Outbound;

pub use crate::pure::admission::Identity;

/// One theme slot and its colour.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ThemeColor {
    pub slot: u8,
    /// 0xRRGGBB.
    pub rgb: u32,
}

/// The last `gui_theme` applied: one colour per slot it carried, in ascending slot order.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Theme {
    colors: Arc<[ThemeColor]>,
    complete: bool,
}

impl Default for Theme {
    fn default() -> Theme {
        Theme {
            colors: Arc::from([]),
            complete: false,
        }
    }
}

impl Theme {
    pub(crate) fn new(colors: Arc<[ThemeColor]>, complete: bool) -> Theme {
        Theme { colors, complete }
    }

    /// Every slot and its colour, in ascending slot order. Empty before the first theme.
    pub fn colors(&self) -> &[ThemeColor] {
        &self.colors
    }

    /// The colour of `slot`, as 0xRRGGBB.
    pub fn color(&self, slot: u8) -> Option<u32> {
        self.colors
            .binary_search_by_key(&slot, |color| color.slot)
            .ok()
            .map(|index| self.colors[index].rgb)
    }

    /// Whether every required slot is present. A committed theme always is.
    pub(crate) fn is_complete(&self) -> bool {
        self.complete
    }
}

/// One registered font.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Font {
    pub id: u8,
    /// The family name, checked as UTF-8; empty when the bytes sent were not, which means the primary font.
    pub family: Box<str>,
}

impl Font {
    /// The font a `register_font` registers: its family is the name checked as UTF-8, or empty when the bytes are not UTF-8, which a surface reads as "use the primary font".
    pub fn registered(font: &RegisterFont) -> Font {
        Font {
            id: font.font_id,
            family: checked_text(&font.name).unwrap_or("").into(),
        }
    }
}

/// Everything a frame can change and a later frame can depend on. `Committed::default()` is a new process's: no frame, no theme, no fonts, no windows, and `Conversation::default()`.
#[derive(Clone, Debug, Default)]
pub struct Committed {
    pub(crate) identity: Option<Identity>,
    pub(crate) theme: Theme,
    pub(crate) fonts: OrdMap<u8, Font>,
    pub(crate) windows: OrdMap<u16, Window>,
    /// Behind an `Arc` so that cloning `Committed` for a frame costs the same whatever the conversation holds, and a frame with no conversation command keeps the same one.
    pub(crate) conversation: Arc<Conversation>,
}

impl Committed {
    /// The frame this model was published from, or `None` before the first.
    pub fn identity(&self) -> Option<Identity> {
        self.identity
    }

    /// The `frame_seq` a status reports as last applied: the committed frame's, or 0.
    pub fn last_applied_frame_seq(&self) -> u32 {
        match &self.identity {
            Some(identity) => identity.frame_seq,
            None => 0,
        }
    }

    pub fn theme(&self) -> &Theme {
        &self.theme
    }

    /// The registered fonts by id. Font 0 is the primary font and is listed only when a `register_font` names it.
    pub fn fonts(&self) -> &OrdMap<u8, Font> {
        &self.fonts
    }

    /// The retained windows by id.
    pub fn windows(&self) -> &OrdMap<u16, Window> {
        &self.windows
    }

    pub fn window(&self, window_id: u16) -> Option<&Window> {
        self.windows.get(&window_id)
    }

    /// The agent conversation: the chat chrome, the main transcript and the subagent peek. A frame changes it together with everything else here, or not at all.
    pub fn conversation(&self) -> &Conversation {
        &self.conversation
    }
}

/// The frontend's committed state, applied one frame at a time, whole or not at all.
#[derive(Clone, Debug, Default)]
pub struct Model {
    committed: Committed,
}

impl Model {
    /// A model with nothing committed and nothing retained, as a new process has.
    pub fn new() -> Model {
        Model::default()
    }

    /// The committed model. Surfaces read it by shared reference; a clone is cheap and never changes.
    pub fn committed(&self) -> &Committed {
        &self.committed
    }

    /// Resets the committed admission identity after a connection-reset handshake (`reset_probe`) while keeping committed content visible until the replacement keyframe publishes.
    pub fn reset_connection(&mut self) {
        self.committed.identity = None;
    }

    /// Applies one frame whole or not at all and returns the status to send for it, or `None` for a frame from an older generation. The committed model changes only in `publish`, and `frame_applied` comes only from a published frame.
    pub fn apply(&mut self, incoming: &Frame<'_>) -> Option<Status> {
        self.apply_checked(incoming, |_, _| Ok(())).0
    }

    /// Applies one frame as `apply` does, with one more check that runs only when every check of `validate` has passed: `check` sees the model the frame would leave and the frame itself, and returns what the caller keeps beside the model, or the reason the frame is rejected.
    ///
    /// It is for state a frontend holds beside the model and must accept or refuse with the same frame, such as a gutter's retained authorship (`docs/GUI_PROTOCOL.md`, 0x7B: "Invalid references reject the frame without replacing its text, signs, or authorship"). A refusal rejects the frame with `check`'s reason and publishes nothing; the second value is `Some` exactly when the frame was published.
    pub fn apply_checked<T>(
        &mut self,
        incoming: &Frame<'_>,
        check: impl FnOnce(&Committed, &Frame<'_>) -> Result<T, FrameRejectionReason>,
    ) -> (Option<Status>, Option<T>) {
        let last_applied = self.committed.last_applied_frame_seq();
        let (decision, checked, kept) = match validate(&self.committed, incoming) {
            Decision::Publish(next) => match check(&next, incoming) {
                Ok(kept) => (Decision::Publish(next), Ok(()), Some(kept)),
                Err(reason) => (Decision::Publish(next), Err(reason), None),
            },
            other => (other, Ok(()), None),
        };
        let answer = self.publish(incoming, last_applied, decision, checked);
        (answer, kept)
    }

    /// Publishes the model and companion frontend state together. Unlike a plain rejection, a typed retained-reference miss names the window for delta recovery.
    pub fn apply_staged<T>(
        &mut self,
        incoming: &Frame<'_>,
        stage: impl FnOnce(&Committed, &Frame<'_>) -> Result<T, Fault>,
    ) -> (Option<Status>, Option<T>) {
        let last_applied = self.committed.last_applied_frame_seq();
        let (decision, checked, kept) = match validate(&self.committed, incoming) {
            Decision::Publish(next) => match stage(&next, incoming) {
                Ok(kept) => (Decision::Publish(next), Ok(()), Some(kept)),
                Err(Fault::Reject(reason)) => (Decision::Publish(next), Err(reason), None),
                Err(Fault::MissingReference { window_id }) => (
                    missing_reference(incoming.is_keyframe(), window_id),
                    Ok(()),
                    None,
                ),
            },
            other => (other, Ok(()), None),
        };
        (
            self.publish(incoming, last_applied, decision, checked),
            kept,
        )
    }

    #[cfg(test)]
    pub(crate) fn apply_with_limits(
        &mut self,
        incoming: &Frame<'_>,
        limits: crate::limits::FrameLimits,
    ) -> Option<Status> {
        let last_applied = self.committed.last_applied_frame_seq();
        let decision = crate::frame::validate_with_limits(&self.committed, incoming, limits);
        self.publish(incoming, last_applied, decision, Ok(()))
    }

    /// Settles a frame once `validate` has decided it and the caller's check has run: it decides what the frame publishes and the status to send, and it is the one place the committed model changes. It takes plain values and no closure, so everything `apply_checked` does after the check is this one function. `last_applied_frame_seq` is the committed model's before the frame, and `checked` is the check's outcome: `Err(reason)` when it refused, and `Ok(())` when it passed or did not run, as for every decision but `Decision::Publish`.
    ///
    /// - `Decision::Publish` with `Ok(())` installs the frame's model in one assignment and returns `frame_applied`.
    /// - `Decision::Publish` with `Err(reason)` installs nothing and returns a rejection with `reason`.
    /// - Any other decision installs nothing and returns what `status` gives for it, whatever `checked` says, because the check never sees a frame `validate` refused.
    ///
    /// The status is computed before the model is installed. The previous model is dropped here, or lives on in any clone a reader still holds.
    fn publish(
        &mut self,
        incoming: &Frame<'_>,
        last_applied_frame_seq: u32,
        decision: Decision,
        checked: Result<(), FrameRejectionReason>,
    ) -> Option<Status> {
        let settled = match checked {
            Ok(()) => decision,
            Err(reason) => match decision {
                Decision::Publish(_) => Decision::Reject(reason),
                other => other,
            },
        };
        let answer = status(incoming, last_applied_frame_seq, &settled);
        if let Decision::Publish(next) = settled {
            self.committed = next;
        }
        answer
    }

    /// Handles one item from the connection (`crate::connection::Delivery`) and returns the message to queue for it. A failed transaction is answered on the committed base, including no answer when its generation is older. Commands outside a transaction change nothing the model holds.
    ///
    /// A frontend with no state beside the model can use `connection.deliver(|item| Handled::new(model.handle(&item)))`. The GTK app calls `handle_checked` instead, with `Chrome::stage` as the check (`rust/minga-gtk/src/app.rs`), so its chrome publishes with the model or not at all.
    pub fn handle(&mut self, delivery: &Delivery) -> Option<Outbound> {
        self.handle_checked(delivery, |_, _| Ok(())).0
    }

    /// Handles one item as `handle` does, running `check` as `apply_staged` does for a frame that would publish. The second value is `Some` exactly when a frame was published; failed transactions and commands outside a transaction never run `check`.
    pub fn handle_checked<T>(
        &mut self,
        delivery: &Delivery,
        check: impl FnOnce(&Committed, &Frame<'_>) -> Result<T, Fault>,
    ) -> (Option<Outbound>, Option<T>) {
        let (status, kept) = match delivery {
            Delivery::Frame(frame) => self.apply_staged(
                &Frame {
                    begin: &frame.begin,
                    commands: &frame.commands,
                    end: FrameEnd::Commit(&frame.commit),
                },
                check,
            ),
            Delivery::Failed(failure) => {
                let Some(begin) = failure.begin.as_ref() else {
                    return (None, None);
                };
                let frame = Frame {
                    begin,
                    commands: &[],
                    end: match failure.cause {
                        FailureCause::Decode(_) => FrameEnd::DecodeFailure,
                        FailureCause::Truncated | FailureCause::ResourcePolicy => {
                            FrameEnd::Truncated
                        }
                    },
                };
                let status = match failure.cause {
                    FailureCause::ResourcePolicy => resource_refusal(&self.committed, &frame),
                    _ => self.apply(&frame),
                };
                (status, None)
            }
            Delivery::Commands(_) => (None, None),
        };
        (status.map(Status::into_outbound), kept)
    }
}
