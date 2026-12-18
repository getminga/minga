//! Session state: owns the committed `minga_model::Model`, shared `minga_frontend_core::Chrome`,
//! `ApplicationQuit`, the deliveries waiting to be settled, sidecar presentation metadata, monotonic
//! revision counter, effect queue, and packet4 outbound queue.
//!
//! This is the macOS frontend's only frame committer. The reader thread frames the stream with a
//! [`PacketAssembler`] of its own and passes each packet's deliveries here through
//! [`MingaCore::receive`]. The Swift shell stages the same packet with its content-only check and
//! settles each frame with [`MingaCore::settle_step`], passing that check's verdict; the core decides
//! whether the frame commits, queues `frame_applied`, `frame_rejected` or `window_ref_miss`, and queues
//! the frame's effects. Swift's verdict plays the part `Chrome::stage` plays for GTK: a refusal rejects
//! a frame the model would publish, and it never decides a frame's identity.

use std::collections::VecDeque;
use std::sync::Arc;

use minga_frontend_core::columns::checked_text;
use minga_frontend_core::{Chrome, Effect, effect_of};

use crate::quit::ApplicationQuit;
use minga_model::connection::{Delivery, FailureCause};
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

/// What the Swift shell's staging check says about the frame the next settlement is for.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SwiftInput {
    /// Swift staged the frame with this `frame_seq`; `None` means its content check passed, `Some` is the reason it refused.
    Staged {
        generation: u32,
        frame_seq: u32,
        refusal: Option<FrameRejectionReason>,
    },
    /// Swift staged no frame for what is left of the packet, for this reason (its decoder failed, or it ran out of frames).
    Unstaged(FrameRejectionReason),
    /// No Swift check runs: the core settles alone. The `feed_bytes` test seam uses this.
    CoreOnly,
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
    /// The settlement is for the frame [`SwiftInput::Staged`] named, so Swift publishes or discards its staged transaction by it.
    pub paired: bool,
    /// The core's own content verdict, when it reached one: `Some(None)` accepted, `Some(Some(reason))` refused. `None` when the frame was decided by its identity (generation, sequence, base, truncation), which only the core checks.
    pub core_verdict: Option<Option<FrameRejectionReason>>,
    /// Swift's verdict for the frame, when Swift had one.
    pub swift_verdict: Option<Option<FrameRejectionReason>>,
    /// Swift refused, other than under its resource policy, a frame whose content the core accepted. The frame was rejected.
    pub disagreement: bool,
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
    /// The next waiting frame is newer than the one Swift staged, so the core has no frame for Swift's: it abandoned that transaction earlier. Nothing was consumed; the newer frame waits for its own commit.
    Unmatched,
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

/// Whether a rejection reason is about the frame's identity, which only the core decides, rather than its content.
fn is_identity_reason(reason: FrameRejectionReason) -> bool {
    matches!(
        reason,
        FrameRejectionReason::Truncation
            | FrameRejectionReason::CommitSequenceMismatch
            | FrameRejectionReason::FrameSequenceNotIncreasing
            | FrameRejectionReason::BaseSequenceMismatch
    )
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

/// Whether the two sides read the frame's bytes differently. The core alone judges a frame's content, so a content refusal only the core makes is never a disagreement. A decode failure on either side, on a frame the other side read, is one: Swift could not read bytes the core accepted, or Swift staged a frame whose bytes the core could not read. The two sides count resource weight differently, so either may reach the limit first, and a resource refusal is never one.
fn disagree(core: Option<FrameRejectionReason>, swift: Option<FrameRejectionReason>) -> bool {
    matches!(
        (core, swift),
        (None, Some(reason)) if reason != FrameRejectionReason::ResourcePolicy
    ) || matches!(
        (core, swift),
        (Some(FrameRejectionReason::DecodeFailure), None)
    )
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

    /// Feeds raw `{:packet, 4}` stream bytes and settles every frame with no Swift check. A test seam: the app frames on its reader thread and settles through [`Self::receive`] and [`Self::settle_step`].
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
                        match self.settle_step(SwiftInput::CoreOnly) {
                            // Only a staged Swift input can leave a frame unmatched.
                            SettleStep::Exhausted | SettleStep::Unmatched => break,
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

    /// Settles the next waiting delivery. Commands outside a transaction queue their effects; a frame or failed transaction is decided by the model and the staged chrome, with `swift` as the extra check for the frame Swift staged, and its status is queued in the outbound queue and, for a published frame, its effects in the effect queue.
    ///
    /// Swift calls this at each `commit_frame` it stages, with [`SwiftInput::Staged`], until a settlement comes back `paired`, and again at the end of the packet with [`SwiftInput::Unstaged`] until it returns [`SettleStep::Exhausted`]. A frame Swift did not stage is settled with the `Unstaged` reason, or `DecodeFailure` while Swift is still looking for its own frame.
    pub fn settle_step(&mut self, swift: SwiftInput) -> SettleStep {
        if let SwiftInput::Staged {
            generation,
            frame_seq,
            ..
        } = swift
        {
            // A truncated transaction is always settled first: Swift drops its builder at the `begin_frame` that truncates it, so it can never be the frame Swift staged, whatever its identity.
            let next = match self.pending.front().map(|p| &p.delivery) {
                Some(Delivery::Frame(frame)) => Some(&frame.begin),
                Some(Delivery::Failed(failure)) if failure.cause != FailureCause::Truncated => {
                    failure.begin.as_ref()
                }
                _ => None,
            };
            // Wire identities only move forward within a connection epoch, so a newer frame means Swift's is behind it and will never come.
            if next
                .is_some_and(|begin| (begin.generation, begin.frame_seq) > (generation, frame_seq))
            {
                return SettleStep::Unmatched;
            }
        }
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
                let identity = begin.map(|b| (b.generation, b.frame_seq));
                let mut status = self.model.handle(&delivery);
                // A transaction the framer abandoned for size is refused under the resource policy, terminally, as Swift's staging refused it before the core assembled frames.
                if over_budget && let Some(Outbound::FrameRejected(rejected)) = &mut status {
                    rejected.reason = FrameRejectionReason::ResourcePolicy.to_wire();
                    rejected.disposition =
                        FrameRejectionDisposition::TerminalFrontendFailure.to_wire();
                }
                let decode = matches!(failure.cause, FailureCause::Decode(_));
                let paired = decode
                    && matches!(swift, SwiftInput::Staged { generation, frame_seq, .. } if identity == Some((generation, frame_seq)));
                let (core_verdict, swift_verdict, disagreement) = match swift {
                    SwiftInput::Staged { refusal, .. } if paired => {
                        let core = Some(if over_budget {
                            FrameRejectionReason::ResourcePolicy
                        } else {
                            FrameRejectionReason::DecodeFailure
                        });
                        (Some(core), Some(refusal), disagree(core, refusal))
                    }
                    _ => (None, None, false),
                };
                let settlement = self.settle(
                    status.as_ref(),
                    begin.map_or((0, 0, 0), |b| (b.generation, b.frame_seq, b.base_frame_seq)),
                    last_applied,
                    paired,
                    (core_verdict, swift_verdict, disagreement),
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
                let paired = matches!(swift, SwiftInput::Staged { generation: staged_generation, frame_seq: staged_seq, .. } if (staged_generation, staged_seq) == (generation, frame_seq));
                let swift_verdict = match swift {
                    SwiftInput::Staged { refusal, .. } if paired => Some(refusal),
                    SwiftInput::Staged { .. } => Some(Some(FrameRejectionReason::DecodeFailure)),
                    SwiftInput::Unstaged(reason) => Some(Some(reason)),
                    SwiftInput::CoreOnly => None,
                };
                let last_applied = self.model.committed().last_applied_frame_seq();
                let mut checked: Option<Option<FrameRejectionReason>> = None;
                let chrome: &Chrome = &self.chrome;
                let mut missed_window_ref: Option<u16> = None;
                let (status, kept) = self.model.handle_checked(&delivery, |next, staged| {
                    let staged = chrome.stage_recording_miss(next, staged, &mut missed_window_ref);
                    let core = staged.as_ref().err().copied();
                    checked = Some(core);
                    match (staged, swift_verdict) {
                        (Err(reason), _) => Err(reason),
                        // A reference miss only Swift sees is a validator disagreement, never a window-reference rejection: a delta rejected for a window reference would claim the targeted recovery the core did not ask for (`DeltaRefMissIsTargeted` in specs/frame-protocol).
                        (Ok(_), Some(Some(FrameRejectionReason::MissingWindowReference))) => {
                            Err(FrameRejectionReason::DecodeFailure)
                        }
                        (Ok(_), Some(Some(reason))) => Err(reason),
                        (Ok(staged), _) => Ok(staged),
                    }
                });
                // A delta whose retained document the chrome cannot find names its window, so the BEAM recovers that window alone, as GTK does (`DeltaRefMissIsTargeted`).
                let status = window_ref_miss(status, missed_window_ref);
                // The check runs only when the model would publish. Otherwise a content rejection from the model is the core's verdict, and an identity rejection or a dropped frame is no content verdict at all.
                let core_verdict = checked.or_else(|| match &status {
                    Some(Outbound::FrameRejected(rejected)) => {
                        FrameRejectionReason::from_wire(rejected.reason)
                            .filter(|reason| !is_identity_reason(*reason))
                            .map(Some)
                    }
                    Some(Outbound::WindowRefMiss(_)) => {
                        Some(Some(FrameRejectionReason::MissingWindowReference))
                    }
                    _ => None,
                });
                let disagreement = match (core_verdict, swift_verdict) {
                    (Some(core), Some(swift)) => disagree(core, swift),
                    _ => false,
                };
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
                    paired,
                    (core_verdict, swift_verdict, disagreement),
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
        paired: bool,
        (core_verdict, swift_verdict, disagreement): (
            Option<Option<FrameRejectionReason>>,
            Option<Option<FrameRejectionReason>>,
            bool,
        ),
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
            paired,
            core_verdict,
            swift_verdict,
            disagreement,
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
    use super::{MingaCore, disagree};
    use minga_frontend_core::Effect;
    use minga_wire::codec::{write_string16, write_u16, write_u32};
    use minga_wire::generated::enums::ApplicationQuitOutcome;
    use minga_wire::generated::enums::FrameRejectionReason;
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
    fn a_decode_failure_on_either_side_is_a_disagreement_and_a_content_refusal_is_not() {
        use FrameRejectionReason::{DecodeFailure, InvalidRetainedRows, ResourcePolicy};
        // Swift could not read bytes the core accepted.
        assert!(disagree(None, Some(DecodeFailure)));
        // The core could not read bytes Swift decoded and staged.
        assert!(disagree(Some(DecodeFailure), None));
        // The core alone judges content.
        assert!(!disagree(Some(InvalidRetainedRows), None));
        assert!(!disagree(Some(DecodeFailure), Some(DecodeFailure)));
        // Either side may reach the resource limit first.
        assert!(!disagree(None, Some(ResourcePolicy)));
        assert!(!disagree(Some(ResourcePolicy), None));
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
