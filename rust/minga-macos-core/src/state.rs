//! Session state: owns the committed `minga_model::Model`, shared `minga_frontend_core::Chrome`,
//! `QuitHandshake`, incremental packet assembler, sidecar presentation metadata, monotonic revision
//! counter, effect queue, and packet4 outbound queue.

use std::collections::VecDeque;

use minga_frontend_core::columns::checked_text;
use minga_frontend_core::{Chrome, Effect, QuitHandshake, effect_of};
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
    quit: QuitHandshake,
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
            Effect::QuitResponse(resp) if self.quit.receive_transition(resp).is_none() => {
                return;
            }
            Effect::QuitResponse(_) => {}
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

    /// Starts a quit request, returning the correlation ID or `None` if one is already active.
    pub fn quit_begin(&mut self) -> Option<u32> {
        self.quit.begin()
    }

    /// Marks the active quit request failed before sending so future close requests can try again.
    pub fn quit_failed(&mut self) {
        self.quit.failed();
    }

    /// Whether the BEAM confirmed that quitting is proceeding.
    pub fn quit_proceeding(&self) -> bool {
        self.quit.proceeding()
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
