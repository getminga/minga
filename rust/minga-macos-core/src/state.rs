//! Session state: owns the committed `minga_model::Model`, shared `minga_frontend_core::Chrome`,
//! `ApplicationQuit`, incremental packet assembler, sidecar presentation metadata, monotonic revision
//! counter, effect queue, and packet4 outbound queue.

use std::collections::VecDeque;

use minga_frontend_core::columns::checked_text;
use minga_frontend_core::{Chrome, Effect, effect_of};

use crate::quit::ApplicationQuit;
use minga_model::connection::Delivery;
use minga_model::{Committed, Frame, Model};
use minga_wire::outbound::Outbound;

use crate::encode::encode_packet4;
use crate::stream::PacketAssembler;

/// Window ID reserved for the agent prompt composer, excluded from active editor-window selection.
const PROMPT_WINDOW_ID: u16 = 65_534;

/// Active primary font configuration from `set_font` (0x50).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FontState {
    pub family: String,
    pub size: u16,
    pub weight: u8,
    pub ligatures: bool,
}

/// Presentation and lifecycle sidecar state updated atomically via `Effect`s.
#[derive(Clone, Debug, Default)]
pub struct SidecarState {
    pub font: Option<FontState>,
    pub window_bg: Option<u32>,
    pub shutdown_requested: bool,
    pub protocol_error: bool,
}

/// Summary returned by [`MingaCore::feed_bytes`].
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct FeedSummary {
    pub ok: bool,
    pub revision: u64,
    pub frames_committed: u32,
    pub frames_rejected: u32,
    pub last_applied_generation: u32,
    pub last_applied_frame_seq: u32,
    pub shutdown_requested: bool,
    pub protocol_error: bool,
}

/// Owning core session held behind `MingaCoreHandle`.
#[derive(Debug, Default)]
pub struct MingaCore {
    assembler: PacketAssembler,
    model: Model,
    chrome: Chrome,
    quit: ApplicationQuit,
    sidecar: SidecarState,
    revision: u64,
    outbound: VecDeque<Vec<u8>>,
    effects: VecDeque<Effect>,
}

impl MingaCore {
    /// Creates an empty session before any frame has been committed.
    pub fn new() -> Self {
        Self::default()
    }

    /// Resets admission identity after `reset_probe`, preserving committed snapshots, chrome, and any active quit handshake until a replacement keyframe publishes.
    pub fn reset_connection(&mut self) {
        self.model.reset_connection();
        self.sidecar.protocol_error = false;
    }

    /// Feeds raw `{:packet, 4}` stream bytes from BEAM stdout.
    pub fn feed_bytes(&mut self, bytes: &[u8]) -> FeedSummary {
        self.assembler.push(bytes);
        let mut ok = true;
        let mut frames_committed: u32 = 0;
        let mut frames_rejected: u32 = 0;

        loop {
            match self.assembler.next_packet_deliveries() {
                Ok(Some(deliveries)) => {
                    for delivery in deliveries {
                        match &delivery {
                            Delivery::Frame(_) => {
                                let (outbound, kept) =
                                    self.model.handle_checked(&delivery, |next, frame| {
                                        self.chrome.stage(next, frame)
                                    });
                                if let Some(staged) = kept {
                                    self.chrome = staged.chrome;
                                    self.revision = self.revision.saturating_add(1);
                                    frames_committed = frames_committed.saturating_add(1);
                                    for effect in staged.effects {
                                        self.apply_effect(effect);
                                    }
                                } else if outbound.is_some() {
                                    frames_rejected = frames_rejected.saturating_add(1);
                                }
                                if let Some(msg) = outbound {
                                    self.push_outbound(&msg);
                                }
                            }
                            Delivery::Failed(_) => {
                                if let Some(msg) = self.model.handle(&delivery) {
                                    frames_rejected = frames_rejected.saturating_add(1);
                                    self.push_outbound(&msg);
                                }
                            }
                            Delivery::Commands(cmds) => {
                                for cmd in cmds {
                                    if matches!(cmd, minga_wire::Command::ResetProbe(_)) {
                                        self.reset_connection();
                                    }
                                    if let Some(effect) = effect_of(cmd) {
                                        self.apply_effect(effect);
                                    }
                                }
                            }
                        }
                    }
                }
                Ok(None) => break,
                Err(_) => {
                    ok = false;
                    break;
                }
            }
        }

        let (last_applied_generation, last_applied_frame_seq) =
            match self.model.committed().identity() {
                Some(id) => (id.generation, id.frame_seq),
                None => (0, 0),
            };

        FeedSummary {
            ok,
            revision: self.revision,
            frames_committed,
            frames_rejected,
            last_applied_generation,
            last_applied_frame_seq,
            shutdown_requested: self.sidecar.shutdown_requested,
            protocol_error: self.sidecar.protocol_error,
        }
    }

    fn apply_effect(&mut self, effect: Effect) {
        match &effect {
            Effect::Font(font) => {
                self.sidecar.font = Some(FontState {
                    family: checked_text(&font.name).into_owned(),
                    size: font.size,
                    weight: font.weight.to_wire(),
                    ligatures: font.ligatures,
                });
            }
            Effect::WindowBackground(rgb) => {
                self.sidecar.window_bg = Some(*rgb);
            }
            Effect::Shutdown => {
                self.sidecar.shutdown_requested = true;
            }
            Effect::ProtocolError(_) => {
                self.sidecar.protocol_error = true;
            }
            _ => {}
        }
        self.effects.push_back(effect);
    }

    fn push_outbound(&mut self, message: &Outbound) {
        if let Some(framed) = encode_packet4(message) {
            self.outbound.push_back(framed);
        }
    }

    /// Pops the next queued `{:packet, 4}` outbound packet, if any.
    pub fn take_outbound(&mut self) -> Option<Vec<u8>> {
        self.outbound.pop_front()
    }

    /// Pops the next queued post-frame or out-of-band [`Effect`], if any.
    pub fn take_effect(&mut self) -> Option<Effect> {
        self.effects.pop_front()
    }

    /// Monotonic committed revision (0 before the first committed frame).
    pub fn revision(&self) -> u64 {
        self.revision
    }

    /// The currently committed model.
    pub fn committed(&self) -> &Committed {
        self.model.committed()
    }

    /// The shared chrome committed atomically with [`Self::committed`].
    pub fn chrome(&self) -> &Chrome {
        &self.chrome
    }

    /// Sidecar presentation state published atomically with the committed model.
    pub fn sidecar(&self) -> &SidecarState {
        &self.sidecar
    }

    /// The application quit handshake. Quit responses reach it when the shell applies their effect, never at feed time, so the shell's lifecycle events and responses are ordered on one thread.
    pub fn quit(&mut self) -> &mut ApplicationQuit {
        &mut self.quit
    }

    /// Resolves the active editor window ID using focus owner, active gutter flag, or geometry fallback.
    pub fn active_window_id(&self) -> Option<u16> {
        let committed = self.model.committed();
        if let Some(owner) = self.chrome.focus()
            && let Ok(window_id) = u16::try_from(owner.window_id)
            && window_id != PROMPT_WINDOW_ID
            && committed.window(window_id).is_some()
        {
            return Some(window_id);
        }
        committed
            .windows()
            .keys()
            .find(|id| {
                **id != PROMPT_WINDOW_ID
                    && self
                        .chrome
                        .window(**id)
                        .and_then(|w| w.gutter.as_deref())
                        .is_some_and(|g| g.window.is_active != 0)
            })
            .copied()
            .or_else(|| {
                committed
                    .windows()
                    .iter()
                    .find(|(id, window)| **id != PROMPT_WINDOW_ID && window.geometry().is_some())
                    .map(|(id, _)| *id)
            })
            .or_else(|| {
                committed
                    .windows()
                    .keys()
                    .find(|id| **id != PROMPT_WINDOW_ID)
                    .copied()
            })
    }
}

/// Ensures [`Frame`] remains linked in downstream diagnostics/tests without unused-import warnings.
#[allow(dead_code)]
fn _frame_type_marker(_frame: &Frame<'_>) {}

#[cfg(test)]
mod tests {
    use super::MingaCore;
    use minga_frontend_core::Effect;
    use minga_wire::codec::{write_string16, write_u16, write_u32};
    use minga_wire::generated::enums::ApplicationQuitOutcome;
    use minga_wire::generated::opcodes;

    fn packet4(body: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(4 + body.len());
        write_u32(&mut out, body.len() as u32);
        out.extend_from_slice(body);
        out
    }

    fn quit_response_packet(request_id: u32, outcome: ApplicationQuitOutcome) -> Vec<u8> {
        let mut payload = Vec::new();
        write_u32(&mut payload, request_id);
        payload.push(outcome.to_wire());
        write_u16(&mut payload, 0);
        write_string16(&mut payload, b"").expect("empty string16 fits");
        write_string16(&mut payload, b"").expect("empty string16 fits");

        let mut cmd = Vec::with_capacity(3 + payload.len());
        cmd.push(opcodes::APPLICATION_QUIT_RESPONSE);
        write_u16(&mut cmd, payload.len() as u16);
        cmd.extend_from_slice(&payload);
        packet4(&cmd)
    }

    #[test]
    fn reset_probe_preserves_pending_quit_handshake_and_request_id() {
        let mut core = MingaCore::new();
        assert_eq!(core.quit().begin(false).send_request, Some(1));
        assert!(core.quit().request_sent(true).pending);
        assert_eq!(core.quit().begin(false).send_request, None);

        let mut probe = vec![opcodes::RESET_PROBE];
        write_u32(&mut probe, 7);
        let summary = core.feed_bytes(&packet4(&probe));
        assert!(summary.ok);

        // A second close still joins the surviving attempt instead of allocating a fresh id.
        assert_eq!(
            core.quit().phase(),
            minga_frontend_core::QuitPhase::Awaiting(1)
        );
        assert_eq!(core.quit().begin(false).send_request, None);

        // An unrelated id stays ignored, while the surviving request_id completes cleanly when applied.
        let stale = core.feed_bytes(&quit_response_packet(
            99,
            ApplicationQuitOutcome::Proceeding,
        ));
        assert!(stale.ok);

        let matched = core.feed_bytes(&quit_response_packet(1, ApplicationQuitOutcome::Proceeding));
        assert!(matched.ok);

        assert!(matches!(
            core.take_effect(),
            Some(Effect::ResetProbe { epoch: 7 })
        ));
        let Some(Effect::QuitResponse(stale_resp)) = core.take_effect() else {
            panic!("expected stale QuitResponse effect");
        };
        assert!(core.quit().receive(&stale_resp).is_none());
        assert_eq!(
            core.quit().phase(),
            minga_frontend_core::QuitPhase::Awaiting(1)
        );

        let Some(Effect::QuitResponse(matched_resp)) = core.take_effect() else {
            panic!("expected matching QuitResponse effect");
        };
        assert_eq!(matched_resp.request_id, 1);
        assert!(core.quit().receive(&matched_resp).is_some());
        assert_eq!(
            core.quit().phase(),
            minga_frontend_core::QuitPhase::Proceeding(1)
        );
    }
}
