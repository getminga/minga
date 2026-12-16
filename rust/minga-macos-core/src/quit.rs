//! The macOS application quit handshake: the shared [`QuitHandshake`] plus the host lifecycle around it (startup, core exit, transport closure, connection replacement, and whether the host application is still waiting for an answer).
//!
//! Every transition happens here. The Swift shell reports what happened (Quit was chosen, the request was written, the core exited, the transport closed) and carries out the returned [`QuitDirectives`] with AppKit; it keeps no quit state of its own.
//!
//! The host waits (AppKit's `terminateLater`) while the core answers. If the core exits before the quit completes, the quit goes ahead, because the unsaved text lived in the core and nothing is left to protect. When something is at stake the core answers Needs decision and asks in its own quit prompt; the host is released (`reply_to_host = Some(false)`) so its window can draw that prompt, and if the core then quits, the directives ask the host to quit the application itself.

use minga_frontend_core::{QuitHandshake, QuitOutcome, QuitPhase};
use minga_wire::generated::enums::ApplicationQuitOutcome;
use minga_wire::hand::application_quit_response::ApplicationQuitResponse;

const CONTACT_FAILED: &str = "Minga could not contact the editor core. Quit was cancelled.";
const CONNECTION_CHANGED: &str =
    "The editor core connection changed before quit completed. Quit was cancelled.";
const CORE_RESTARTED: &str = "The editor core restarted before quit completed. Quit was cancelled.";
const CONNECTION_CLOSED: &str =
    "The editor core connection closed before quit completed. Quit was cancelled.";

/// What the end of the core's life means for a pending quit.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CoreExitDisposition {
    NoPendingQuit = 0,
    ApprovedTermination = 1,
    CancelledTermination = 2,
    /// The core exited with a request out and the transport still open: drain the final response before deciding.
    AwaitingConfirmation = 3,
}

/// What the host does after one quit transition, in this order: send the request, answer the waiting host or quit the application, present the failure, restore focus.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct QuitDirectives {
    /// Write `application_quit_request` with this id, then report the result with [`ApplicationQuit::request_sent`].
    pub send_request: Option<u32>,
    /// Answer the host's pending termination: `true` terminates, `false` cancels or releases it.
    pub reply_to_host: Option<bool>,
    /// The host is no longer waiting, and the quit was approved: quit the application.
    pub quit_application: bool,
    pub failure: Option<String>,
    pub restore_focus: bool,
    /// Whether the host should wait for this attempt (`terminateLater`) rather than cancel it. Meaningful for [`ApplicationQuit::begin`].
    pub pending: bool,
    pub disposition: Option<CoreExitDisposition>,
}

/// One correlated application quit attempt at a time, across the core's lifecycle.
#[derive(Debug, Default)]
pub struct ApplicationQuit {
    handshake: QuitHandshake,
    /// Quit was chosen before the first frame; the request waits for startup so recovery can still cancel it locally.
    awaiting_startup: bool,
    core_exited: bool,
    transport_closed: bool,
    /// True from a pending `begin` until the host gets its reply.
    host_waiting: bool,
    /// The request in flight came from `begin`, so the host starts waiting only once it is written.
    host_waits_on_send: bool,
}

impl ApplicationQuit {
    /// Quit was chosen. A repeated Quit joins the attempt the host is waiting on; once the core's prompt released the host, it is cancelled at once, because the prompt already asks.
    pub fn begin(&mut self, waiting_for_first_frame: bool) -> QuitDirectives {
        if self.awaiting_startup || self.handshake.phase() != QuitPhase::Idle {
            return QuitDirectives {
                pending: self.host_waiting,
                ..QuitDirectives::default()
            };
        }
        if waiting_for_first_frame {
            self.awaiting_startup = true;
            self.host_waiting = true;
            return QuitDirectives {
                pending: true,
                ..QuitDirectives::default()
            };
        }
        self.host_waits_on_send = true;
        QuitDirectives {
            send_request: self.handshake.begin(),
            pending: true,
            ..QuitDirectives::default()
        }
    }

    /// The first frame arrived: a Quit deferred during startup now asks the core.
    pub fn startup_did_finish(&mut self) -> QuitDirectives {
        if !self.awaiting_startup {
            return QuitDirectives::default();
        }
        self.awaiting_startup = false;
        self.host_waits_on_send = false;
        QuitDirectives {
            send_request: self.handshake.begin(),
            ..QuitDirectives::default()
        }
    }

    /// Reports whether the request from `send_request` was written. A failed write ends the attempt.
    pub fn request_sent(&mut self, delivered: bool) -> QuitDirectives {
        let waits_on_send = std::mem::take(&mut self.host_waits_on_send);
        if delivered {
            if waits_on_send {
                self.host_waiting = true;
            }
            return QuitDirectives {
                pending: true,
                ..QuitDirectives::default()
            };
        }
        self.handshake.failed();
        let mut directives = QuitDirectives::default();
        if waits_on_send {
            self.host_waiting = false;
        } else {
            self.finish(false, &mut directives);
        }
        directives.failure = Some(CONTACT_FAILED.to_string());
        directives.restore_focus = true;
        directives
    }

    /// Applies one `application_quit_response`. A response for another request changes nothing and returns `None`.
    pub fn receive(&mut self, response: &ApplicationQuitResponse) -> Option<QuitDirectives> {
        let deciding = matches!(self.handshake.phase(), QuitPhase::Deciding(_));
        let outcome = self.handshake.receive_transition(response)?;
        let mut directives = QuitDirectives::default();
        match response.outcome {
            ApplicationQuitOutcome::NeedsDecision if self.core_exited => {
                // The core is already gone, and the unsaved text it asked about went with it.
                self.handshake.failed();
                self.finish(true, &mut directives);
                directives.disposition = Some(CoreExitDisposition::ApprovedTermination);
                return Some(directives);
            }
            ApplicationQuitOutcome::NeedsDecision if deciding => return None,
            ApplicationQuitOutcome::NeedsDecision => self.release_host(&mut directives),
            ApplicationQuitOutcome::Proceeding if self.core_exited => {
                let exit = self.core_did_exit();
                return Some(exit);
            }
            ApplicationQuitOutcome::Proceeding => {}
            ApplicationQuitOutcome::Cancelled | ApplicationQuitOutcome::SaveFailed => {
                self.finish(false, &mut directives);
                if let QuitOutcome::Notice(notice) = outcome {
                    directives.failure = Some(notice);
                }
                directives.restore_focus = true;
            }
        }
        if self.core_exited && self.is_idle() {
            directives.disposition = Some(CoreExitDisposition::CancelledTermination);
        }
        Some(directives)
    }

    /// The core process ended. Completes an approved quit, or lets the quit go ahead when the core left before answering.
    pub fn core_did_exit(&mut self) -> QuitDirectives {
        self.core_exited = true;
        let mut directives = QuitDirectives::default();
        let disposition = if self.awaiting_startup {
            self.cancel_deferred(&mut directives);
            CoreExitDisposition::CancelledTermination
        } else {
            match self.handshake.phase() {
                QuitPhase::Proceeding(_) | QuitPhase::Deciding(_) => {
                    self.handshake.failed();
                    self.finish(true, &mut directives);
                    CoreExitDisposition::ApprovedTermination
                }
                // Process exit and reader delivery use independent queues; drain the final response first.
                QuitPhase::Awaiting(_) if !self.transport_closed => {
                    CoreExitDisposition::AwaitingConfirmation
                }
                QuitPhase::Awaiting(_) => {
                    self.handshake.failed();
                    self.finish(true, &mut directives);
                    CoreExitDisposition::ApprovedTermination
                }
                QuitPhase::Idle => CoreExitDisposition::NoPendingQuit,
            }
        };
        directives.disposition = Some(disposition);
        directives
    }

    /// A new core connection replaced the old one: no response from the old transport may complete a quit.
    pub fn replace_connection(&mut self) -> QuitDirectives {
        let mut directives = QuitDirectives::default();
        if self.awaiting_startup {
            self.cancel_deferred(&mut directives);
        } else {
            match self.handshake.phase() {
                QuitPhase::Awaiting(_) | QuitPhase::Deciding(_) => {
                    self.cancel(Some(CONNECTION_CHANGED), &mut directives);
                }
                QuitPhase::Proceeding(_) => self.cancel(Some(CORE_RESTARTED), &mut directives),
                QuitPhase::Idle => {}
            }
        }
        self.core_exited = false;
        self.transport_closed = false;
        directives
    }

    /// The reader saw the transport close. Only together with core exit does this settle a quit.
    pub fn transport_did_disconnect(&mut self) -> QuitDirectives {
        self.transport_closed = true;
        if self.core_exited {
            self.core_did_exit()
        } else {
            QuitDirectives::default()
        }
    }

    /// A broken transport did not produce a confirmed quit within its recovery window.
    pub fn transport_recovery_did_expire(&mut self) -> QuitDirectives {
        let mut directives = QuitDirectives::default();
        if self.awaiting_startup {
            self.cancel_deferred(&mut directives);
        } else if !self.is_idle() {
            self.cancel(Some(CONNECTION_CLOSED), &mut directives);
        }
        directives
    }

    /// Startup failed: release the host without leaving a request on the BEAM.
    pub fn startup_did_fail(&mut self) -> QuitDirectives {
        let mut directives = QuitDirectives::default();
        if self.awaiting_startup {
            self.cancel_deferred(&mut directives);
        }
        directives
    }

    /// The active phase, for diagnostics and tests.
    pub fn phase(&self) -> QuitPhase {
        self.handshake.phase()
    }

    /// Whether a Quit chosen before the first frame waits for startup.
    pub fn awaiting_startup(&self) -> bool {
        self.awaiting_startup
    }

    fn is_idle(&self) -> bool {
        !self.awaiting_startup && self.handshake.phase() == QuitPhase::Idle
    }

    fn cancel_deferred(&mut self, directives: &mut QuitDirectives) {
        self.awaiting_startup = false;
        self.finish(false, directives);
        directives.restore_focus = true;
    }

    fn cancel(&mut self, message: Option<&str>, directives: &mut QuitDirectives) {
        self.handshake.failed();
        self.finish(false, directives);
        directives.failure = message.map(str::to_string);
        directives.restore_focus = true;
    }

    /// Lets the host's run loop return to normal while the core's quit prompt shows.
    fn release_host(&mut self, directives: &mut QuitDirectives) {
        if std::mem::take(&mut self.host_waiting) {
            directives.reply_to_host = Some(false);
        }
    }

    /// Ends the attempt: the waiting host gets its reply; once released, an approved quit quits the application.
    fn finish(&mut self, approved: bool, directives: &mut QuitDirectives) {
        if std::mem::take(&mut self.host_waiting) {
            directives.reply_to_host = Some(approved);
        } else if approved {
            directives.quit_application = true;
        }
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

    fn started(quit: &mut ApplicationQuit) -> u32 {
        let begin = quit.begin(false);
        let id = begin.send_request.expect("begin asks the core");
        assert!(quit.request_sent(true).pending);
        id
    }

    #[test]
    fn proceeding_then_core_exit_terminates_the_waiting_host() {
        let mut quit = ApplicationQuit::default();
        let id = started(&mut quit);
        assert!(
            quit.begin(false).pending,
            "a repeated Quit joins the waiting attempt"
        );
        let proceed = quit
            .receive(&response(id, ApplicationQuitOutcome::Proceeding))
            .unwrap();
        assert_eq!(proceed, QuitDirectives::default());
        let exit = quit.core_did_exit();
        assert_eq!(exit.reply_to_host, Some(true));
        assert_eq!(
            exit.disposition,
            Some(CoreExitDisposition::ApprovedTermination)
        );
    }

    #[test]
    fn needs_decision_releases_the_host_and_a_later_quit_quits_the_application() {
        let mut quit = ApplicationQuit::default();
        let id = started(&mut quit);
        let ask = quit
            .receive(&response(id, ApplicationQuitOutcome::NeedsDecision))
            .unwrap();
        assert_eq!(ask.reply_to_host, Some(false));
        assert!(!quit.begin(false).pending, "the prompt already asks");
        quit.receive(&response(id, ApplicationQuitOutcome::Proceeding));
        let exit = quit.core_did_exit();
        assert!(exit.quit_application);
        assert_eq!(exit.reply_to_host, None);
    }

    #[test]
    fn save_failed_cancels_with_the_shared_notice() {
        let mut quit = ApplicationQuit::default();
        let id = started(&mut quit);
        let failed = quit
            .receive(&response(id, ApplicationQuitOutcome::SaveFailed))
            .unwrap();
        assert_eq!(failed.reply_to_host, Some(false));
        assert_eq!(
            failed.failure.as_deref(),
            Some("Quit was cancelled. notes.md: could not be saved")
        );
        assert!(failed.restore_focus);
        assert_eq!(quit.begin(false).send_request, Some(id + 1));
    }

    #[test]
    fn a_stale_response_changes_nothing() {
        let mut quit = ApplicationQuit::default();
        let id = started(&mut quit);
        assert_eq!(
            quit.receive(&response(id + 1, ApplicationQuitOutcome::Proceeding)),
            None
        );
        assert_eq!(quit.phase(), QuitPhase::Awaiting(id));
    }

    #[test]
    fn a_failed_write_from_begin_cancels_without_replying() {
        let mut quit = ApplicationQuit::default();
        quit.begin(false);
        let failed = quit.request_sent(false);
        assert_eq!(failed.reply_to_host, None);
        assert_eq!(failed.failure.as_deref(), Some(CONTACT_FAILED));
        assert!(!failed.pending);
        assert_eq!(quit.phase(), QuitPhase::Idle);
    }

    #[test]
    fn startup_defers_the_request_and_a_failed_write_releases_the_host() {
        let mut quit = ApplicationQuit::default();
        let begin = quit.begin(true);
        assert!(begin.pending && begin.send_request.is_none());
        let id = quit.startup_did_finish().send_request.unwrap();
        assert_eq!(quit.phase(), QuitPhase::Awaiting(id));
        let failed = quit.request_sent(false);
        assert_eq!(failed.reply_to_host, Some(false));
    }

    #[test]
    fn startup_failure_cancels_the_deferred_quit() {
        let mut quit = ApplicationQuit::default();
        quit.begin(true);
        let failed = quit.startup_did_fail();
        assert_eq!(failed.reply_to_host, Some(false));
        assert!(failed.restore_focus);
        assert!(!quit.awaiting_startup());
    }

    #[test]
    fn core_exit_before_the_answer_waits_for_the_transport_then_quits() {
        let mut quit = ApplicationQuit::default();
        started(&mut quit);
        assert_eq!(
            quit.core_did_exit().disposition,
            Some(CoreExitDisposition::AwaitingConfirmation)
        );
        let closed = quit.transport_did_disconnect();
        assert_eq!(closed.reply_to_host, Some(true));
        assert_eq!(
            closed.disposition,
            Some(CoreExitDisposition::ApprovedTermination)
        );
    }

    #[test]
    fn replacing_the_connection_cancels_a_proceeding_quit() {
        let mut quit = ApplicationQuit::default();
        let id = started(&mut quit);
        quit.receive(&response(id, ApplicationQuitOutcome::Proceeding));
        let replaced = quit.replace_connection();
        assert_eq!(replaced.reply_to_host, Some(false));
        assert_eq!(replaced.failure.as_deref(), Some(CORE_RESTARTED));
        assert_eq!(quit.phase(), QuitPhase::Idle);
    }

    #[test]
    fn recovery_expiry_cancels_with_the_closed_connection_message() {
        let mut quit = ApplicationQuit::default();
        started(&mut quit);
        let expired = quit.transport_recovery_did_expire();
        assert_eq!(expired.failure.as_deref(), Some(CONNECTION_CLOSED));
        assert_eq!(expired.reply_to_host, Some(false));
    }
}
