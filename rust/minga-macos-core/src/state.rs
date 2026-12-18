//! Session state: owns the committed `minga_model::Model`, shared `minga_frontend_core::Chrome`,
//! `ApplicationQuit`, the deliveries waiting to be settled, sidecar presentation metadata, monotonic
//! revision counter, effect queue, and packet4 outbound queue.
//!
//! This is the macOS frontend's only frame committer. The reader thread frames the stream with a
//! [`PacketAssembler`] of its own and passes each packet's deliveries here through
//! [`MingaCore::receive`]. The Swift shell settles them in wire order with [`MingaCore::settle_step`]
//! and passes no verdict of its own: the core alone decides whether each frame commits, with the
//! model's validation and `Chrome::stage` as on GTK and the framer's resource limits, queues
//! `frame_applied`, `frame_rejected` or `window_ref_miss`, and queues the frame's effects.

use std::collections::VecDeque;
use std::sync::Arc;

use minga_frontend_core::columns::checked_text;
use minga_frontend_core::{Chrome, Effect, effect_of};

use crate::quit::ApplicationQuit;
use minga_model::connection::Delivery;
use minga_model::{Committed, Conversation, Frame, Model};
use minga_wire::generated::enums::{FrameRejectionDisposition, FrameRejectionReason};
use minga_wire::outbound::{Outbound, WindowRefMiss};

use crate::encode::encode_packet4;
use crate::facts::{FrameFacts, FrameTarget, presentation_target};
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

/// How one frame was settled, in the status the core queued for it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SettledStatus {
    /// No status was sent: the frame was from an older generation, or a decode failure fell outside any transaction.
    Dropped,
    Applied,
    Rejected {
        reason: u8,
        disposition: u8,
    },
    RefMiss {
        window_id: u16,
    },
}

/// One settled frame or failed transaction.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Settlement {
    pub generation: u32,
    pub frame_seq: u32,
    pub base_frame_seq: u32,
    pub last_applied_frame_seq: u32,
    pub status: SettledStatus,
    /// The `input_seq` the frame's `commit_frame` echoed: every input event sent before that `input_barrier` is reflected in the frame. 0 for a failed transaction, whose commit the core could not read.
    pub input_seq: u32,
    /// The `presentation_target` the settled frame sent, whether or not it committed, so the shell can fail an operation waiting on a target that will not be presented. `None` for a failed transaction, whose commands the core could not read.
    pub presentation_target: Option<FrameTarget>,
}

/// What one [`MingaCore::settle_step`] did.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SettleStep {
    /// Nothing is waiting.
    Exhausted,
    /// Commands outside a transaction ran; their effects are queued.
    OutOfBand,
    Settled(Settlement),
}

/// Owning core session held behind `MingaCoreHandle`.
#[derive(Debug, Default)]
pub struct MingaCore {
    /// Frames the stream for the `feed_bytes` test seam only; the app frames on its reader thread.
    assembler: PacketAssembler,
    pending: VecDeque<Pending>,
    model: Model,
    /// The chrome the last published frame left. Each publication replaces it whole, so a snapshot handed to the shell never changes under it.
    chrome: Arc<Chrome>,
    quit: ApplicationQuit,
    sidecar: SidecarState,
    revision: u64,
    outbound: VecDeque<Vec<u8>>,
    effects: VecDeque<Effect>,
    /// What the last published frame changed. Each publication replaces it whole, so a snapshot handed to the shell never changes under it.
    facts: Arc<FrameFacts>,
}

/// A delivery waiting to be settled. The refusal reason the framer decided travels with the delivery it belongs to, so replacing the connection drops both together.
#[derive(Debug)]
struct Pending {
    delivery: Delivery,
    /// The framer abandoned this transaction for growing past the frame resource limits.
    over_budget: bool,
}

/// Turns a `missing_window_reference` rejection the chrome traced to one window into a `window_ref_miss` for that window.
fn window_ref_miss(status: Option<Outbound>, missed_window_ref: Option<u16>) -> Option<Outbound> {
    match (status, missed_window_ref) {
        (Some(Outbound::FrameRejected(rejected)), Some(window_id))
            if rejected.reason == FrameRejectionReason::MissingWindowReference.to_wire() =>
        {
            Some(Outbound::WindowRefMiss(WindowRefMiss {
                generation: rejected.generation,
                frame_seq: rejected.frame_seq,
                last_applied_frame_seq: rejected.last_applied_frame_seq,
                window_id,
            }))
        }
        (status, _) => status,
    }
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

    /// Feeds raw `{:packet, 4}` stream bytes and settles every frame. A test seam: the app frames on its reader thread and settles through [`Self::receive`] and [`Self::settle_step`].
    pub fn feed_bytes(&mut self, bytes: &[u8]) -> FeedSummary {
        self.assembler.push(bytes);
        let mut ok = true;
        let mut frames_committed: u32 = 0;
        let mut frames_rejected: u32 = 0;

        loop {
            match self.assembler.next_packet() {
                Ok(Some(packet)) => {
                    self.receive_packet(packet.deliveries, packet.over_budget);
                    loop {
                        match self.settle_step() {
                            SettleStep::Exhausted => break,
                            SettleStep::OutOfBand => {}
                            SettleStep::Settled(settlement) => match settlement.status {
                                SettledStatus::Applied => {
                                    frames_committed = frames_committed.saturating_add(1);
                                }
                                SettledStatus::Rejected { .. } | SettledStatus::RefMiss { .. } => {
                                    frames_rejected = frames_rejected.saturating_add(1);
                                }
                                SettledStatus::Dropped => {}
                            },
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

    /// Takes one packet's deliveries from the reader thread, to be settled in order by [`Self::settle_step`].
    pub fn receive(&mut self, deliveries: Vec<Delivery>) {
        self.receive_packet(deliveries, Vec::new());
    }

    /// [`Self::receive`] for a packet that also abandoned transactions over the resource limits (`Packet::over_budget`).
    pub fn receive_packet(&mut self, deliveries: Vec<Delivery>, over_budget: Vec<(u32, u32)>) {
        // The framer reports a transaction over the limits in the packet whose bytes pushed it over, together with that transaction's failed delivery.
        self.pending.extend(deliveries.into_iter().map(|delivery| {
            let over_budget = matches!(&delivery, Delivery::Failed(failure)
                if failure.begin.as_ref().is_some_and(|b| over_budget.contains(&(b.generation, b.frame_seq))));
            Pending {
                delivery,
                over_budget,
            }
        }));
    }

    /// Whether deliveries are waiting to be settled.
    pub fn has_pending(&self) -> bool {
        !self.pending.is_empty()
    }

    /// Settles the next waiting delivery. Commands outside a transaction queue their effects; a frame or failed transaction is decided by the model, the staged chrome and the framer's resource limits alone, and its status is queued in the outbound queue and, for a published frame, its effects in the effect queue.
    ///
    /// Swift calls this after each packet until it returns [`SettleStep::Exhausted`], publishing or rejecting after each settlement.
    pub fn settle_step(&mut self) -> SettleStep {
        let Some(Pending {
            delivery,
            over_budget,
        }) = self.pending.pop_front()
        else {
            return SettleStep::Exhausted;
        };
        match &delivery {
            Delivery::Commands(commands) => {
                for command in commands {
                    if matches!(command, minga_wire::Command::ResetProbe(_)) {
                        self.reset_connection();
                    }
                    if let Some(effect) = effect_of(command) {
                        self.apply_effect(effect);
                    }
                }
                SettleStep::OutOfBand
            }
            Delivery::Failed(failure) => {
                let last_applied = self.model.committed().last_applied_frame_seq();
                let begin = failure.begin.as_ref();
                let mut status = self.model.handle(&delivery);
                // A transaction the framer abandoned for size is refused under the resource policy, terminally.
                if over_budget && let Some(Outbound::FrameRejected(rejected)) = &mut status {
                    rejected.reason = FrameRejectionReason::ResourcePolicy.to_wire();
                    rejected.disposition =
                        FrameRejectionDisposition::TerminalFrontendFailure.to_wire();
                }
                let settlement = self.settle(
                    status.as_ref(),
                    begin.map_or((0, 0, 0), |b| (b.generation, b.frame_seq, b.base_frame_seq)),
                    last_applied,
                    0,
                    None,
                );
                SettleStep::Settled(settlement)
            }
            Delivery::Frame(frame) => {
                let (generation, frame_seq, base_frame_seq) = (
                    frame.begin.generation,
                    frame.begin.frame_seq,
                    frame.begin.base_frame_seq,
                );
                let last_applied = self.model.committed().last_applied_frame_seq();
                let chrome: &Chrome = &self.chrome;
                let mut missed_window_ref: Option<u16> = None;
                let (status, kept) = self.model.handle_checked(&delivery, |next, staged| {
                    chrome.stage_recording_miss(next, staged, &mut missed_window_ref)
                });
                // A delta whose retained document the chrome cannot find names its window, so the BEAM recovers that window alone, as GTK does (`DeltaRefMissIsTargeted`).
                let status = window_ref_miss(status, missed_window_ref);
                if let Some(staged) = kept {
                    self.facts = Arc::new(FrameFacts::of(base_frame_seq == 0, &frame.commands));
                    self.chrome = Arc::new(staged.chrome);
                    self.revision = self.revision.saturating_add(1);
                    for effect in staged.effects {
                        self.apply_effect(effect);
                    }
                }
                let settlement = self.settle(
                    status.as_ref(),
                    (generation, frame_seq, base_frame_seq),
                    last_applied,
                    frame.commit.input_seq,
                    presentation_target(&frame.commands),
                );
                SettleStep::Settled(settlement)
            }
        }
    }

    /// Queues `status` and describes it as a settlement.
    fn settle(
        &mut self,
        status: Option<&Outbound>,
        (generation, frame_seq, base_frame_seq): (u32, u32, u32),
        last_applied_frame_seq: u32,
        input_seq: u32,
        presentation_target: Option<FrameTarget>,
    ) -> Settlement {
        let settled = match status {
            Some(Outbound::FrameApplied(_)) => SettledStatus::Applied,
            Some(Outbound::FrameRejected(rejected)) => SettledStatus::Rejected {
                reason: rejected.reason,
                disposition: rejected.disposition,
            },
            Some(Outbound::WindowRefMiss(miss)) => SettledStatus::RefMiss {
                window_id: miss.window_id,
            },
            _ => SettledStatus::Dropped,
        };
        if let Some(message) = status {
            self.push_outbound(message);
        }
        Settlement {
            generation,
            frame_seq,
            base_frame_seq,
            last_applied_frame_seq,
            status: settled,
            input_seq,
            presentation_target,
        }
    }

    /// A new connection replaced the old one: its frames, chrome, waiting deliveries, statuses and effects go, and the next frame must be a keyframe. The quit handshake keeps its own lifecycle (`ApplicationQuit::replace_connection`), and the revision keeps counting.
    pub fn replace_connection(&mut self) {
        self.assembler = PacketAssembler::default();
        self.pending.clear();
        self.model = Model::new();
        self.chrome = Arc::new(Chrome::default());
        self.sidecar = SidecarState::default();
        self.outbound.clear();
        self.effects.clear();
        self.facts = Arc::default();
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

    /// The chrome committed with [`Self::committed`], shared: the shell holds it as the immutable snapshot of the frame it publishes, while later frames replace the session's own.
    pub fn chrome_snapshot(&self) -> Arc<Chrome> {
        Arc::clone(&self.chrome)
    }

    /// What the frame committed as [`Self::committed`] changed, shared: take it at the same settlement as [`Self::chrome_snapshot`] so both describe one frame.
    pub fn facts_snapshot(&self) -> Arc<FrameFacts> {
        Arc::clone(&self.facts)
    }

    /// The agent conversation of [`Self::committed`], cloned in constant time: the clone shares the chat, the transcript messages and the peek token with the committed model, so the shell holds it as the immutable snapshot of the frame it publishes. Take it at the same settlement as [`Self::chrome_snapshot`] so both describe one frame.
    pub fn conversation_snapshot(&self) -> Conversation {
        self.model.committed().conversation().clone()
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
