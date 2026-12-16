//! The quit handshake: the window's close button asks the BEAM, and the BEAM decides (`docs/design/surfaces.md`, "Quitting"; the `Batch2_start_quit_confirm` board; `macos/Sources/ApplicationQuitCoordinator.swift`).
//!
//! The frontend shows no decision of its own. Closing the window sends `application_quit_request`; when something is unsaved the BEAM answers Needs decision and asks in its own quit prompt, in the window. Proceeding is not an exit: the app exits when the BEAM ends its input, as it does after any quit. Cancelled ends the attempt, and Save failed ends it with a notice that names the buffer. A second close while the prompt asks is ignored, because the prompt already asks.

use minga_wire::generated::enums::ApplicationQuitOutcome;
use minga_wire::hand::application_quit_response::ApplicationQuitResponse;

use crate::columns::checked_text;

use QuitPhase as State;

/// Where the active quit attempt stands.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum QuitPhase {
    Idle,
    /// A request is out and the BEAM has not answered.
    Awaiting(u32),
    /// The BEAM's quit prompt is asking.
    Deciding(u32),
    /// The BEAM is quitting; the app exits when its input ends.
    Proceeding(u32),
}

/// One correlated quit attempt at a time.
#[derive(Debug)]
pub struct QuitHandshake {
    state: State,
    next_id: u32,
}

impl Default for QuitHandshake {
    fn default() -> QuitHandshake {
        QuitHandshake {
            state: State::Idle,
            next_id: 1,
        }
    }
}

/// What the shell does with a response.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum QuitOutcome {
    /// Nothing to show: the prompt is asking, the quit is proceeding, the user cancelled, or the response was for another request.
    Quiet,
    /// The quit stopped because a save failed; show this.
    Notice(String),
}

impl QuitHandshake {
    /// The window's close button. Returns the request id to send, or `None` when an attempt is already under way, which the new close joins.
    pub fn begin(&mut self) -> Option<u32> {
        if self.state != State::Idle {
            return None;
        }
        let id = self.next_id;
        self.next_id = self.next_id.checked_add(1).unwrap_or(1);
        self.state = State::Awaiting(id);
        Some(id)
    }

    /// The request could not be queued: the attempt is over.
    pub fn failed(&mut self) {
        self.state = State::Idle;
    }

    /// The active attempt's phase and request.
    pub fn phase(&self) -> QuitPhase {
        self.state
    }

    /// Whether the BEAM said it is quitting.
    pub fn proceeding(&self) -> bool {
        matches!(self.state, State::Proceeding(_))
    }

    /// Applies one `application_quit_response`, returning `Some(outcome)` if it matched the active request or `None` if ignored.
    pub fn receive_transition(
        &mut self,
        response: &ApplicationQuitResponse,
    ) -> Option<QuitOutcome> {
        let current = match self.state {
            State::Awaiting(id) | State::Deciding(id) => id,
            State::Idle | State::Proceeding(_) => return None,
        };
        if response.request_id != current {
            return None;
        }
        let outcome = match response.outcome {
            ApplicationQuitOutcome::NeedsDecision => {
                if self.state == State::Awaiting(current) {
                    self.state = State::Deciding(current);
                }
                QuitOutcome::Quiet
            }
            ApplicationQuitOutcome::Proceeding => {
                self.state = State::Proceeding(current);
                QuitOutcome::Quiet
            }
            ApplicationQuitOutcome::Cancelled => {
                self.state = State::Idle;
                QuitOutcome::Quiet
            }
            ApplicationQuitOutcome::SaveFailed => {
                self.state = State::Idle;
                let subject = if response.buffer_name.is_empty() {
                    "A buffer".to_string()
                } else {
                    checked_text(&response.buffer_name).into_owned()
                };
                let reason = if response.detail.is_empty() {
                    "could not be saved".to_string()
                } else {
                    checked_text(&response.detail).into_owned()
                };
                QuitOutcome::Notice(format!("Quit was cancelled. {subject}: {reason}"))
            }
        };
        Some(outcome)
    }

    /// Applies one `application_quit_response`. A response for another request changes nothing.
    pub fn receive(&mut self, response: &ApplicationQuitResponse) -> QuitOutcome {
        self.receive_transition(response)
            .unwrap_or(QuitOutcome::Quiet)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn response(request_id: u32, outcome: ApplicationQuitOutcome) -> ApplicationQuitResponse {
        ApplicationQuitResponse {
            request_id,
            outcome,
            dirty_count: 1,
            buffer_name: b"notes.md".to_vec(),
            detail: Vec::new(),
        }
    }

    #[test]
    fn a_needs_decision_waits_for_the_beam_and_a_second_close_joins_it() {
        let mut quit = QuitHandshake::default();
        assert_eq!(quit.begin(), Some(1));
        assert_eq!(quit.begin(), None, "the second close joins the first");
        assert_eq!(
            quit.receive(&response(1, ApplicationQuitOutcome::NeedsDecision)),
            QuitOutcome::Quiet
        );
        assert_eq!(quit.begin(), None, "the BEAM's prompt is already asking");
        quit.receive(&response(1, ApplicationQuitOutcome::Proceeding));
        assert!(quit.proceeding());
    }

    #[test]
    fn cancelled_ends_the_attempt_so_the_next_close_asks_again() {
        let mut quit = QuitHandshake::default();
        let first = quit.begin().unwrap();
        quit.receive(&response(first, ApplicationQuitOutcome::Cancelled));
        assert_eq!(quit.begin(), Some(first + 1));
    }

    #[test]
    fn a_failed_save_cancels_with_a_notice_naming_the_buffer() {
        let mut quit = QuitHandshake::default();
        let id = quit.begin().unwrap();
        assert_eq!(
            quit.receive(&response(id, ApplicationQuitOutcome::SaveFailed)),
            QuitOutcome::Notice("Quit was cancelled. notes.md: could not be saved".into())
        );
        assert!(!quit.proceeding());
    }

    #[test]
    fn a_response_for_another_request_changes_nothing() {
        let mut quit = QuitHandshake::default();
        assert_eq!(
            quit.receive_transition(&response(1, ApplicationQuitOutcome::Proceeding)),
            None
        );
        let id = quit.begin().unwrap();
        assert_eq!(
            quit.receive_transition(&response(id + 7, ApplicationQuitOutcome::Proceeding)),
            None
        );
        assert!(!quit.proceeding());
        assert_eq!(quit.begin(), None);
        assert_eq!(
            quit.receive_transition(&response(id, ApplicationQuitOutcome::Proceeding)),
            Some(QuitOutcome::Quiet)
        );
        assert!(quit.proceeding());
    }
}
