//! Session state: owns the committed `minga_model::Model`, incremental packet assembler,
//! sidecar presentation metadata, monotonic revision counter, and packet4 outbound queue.

use std::collections::{BTreeSet, VecDeque};

use minga_model::connection::Delivery;
use minga_model::pure::text::checked_text;
use minga_model::{Committed, Frame, Model};
use minga_wire::Command;
use minga_wire::generated::messages::GuiFocusOwner;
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

/// Presentation metadata held beside `minga_model::Committed` and published atomically with each frame.
#[derive(Clone, Debug)]
pub struct SidecarState {
    pub font: Option<FontState>,
    pub line_spacing_x100: u16,
    pub window_bg: Option<u32>,
    pub focus_owner: Option<GuiFocusOwner>,
    pub active_gutter_windows: BTreeSet<u16>,
    pub shutdown_requested: bool,
    pub protocol_error: bool,
}

impl Default for SidecarState {
    fn default() -> Self {
        Self {
            font: None,
            line_spacing_x100: 100,
            window_bg: None,
            focus_owner: None,
            active_gutter_windows: BTreeSet::new(),
            shutdown_requested: false,
            protocol_error: false,
        }
    }
}

impl SidecarState {
    fn stage_frame(&self, next: &Committed, frame: &Frame<'_>) -> Self {
        let mut staged = if frame.is_keyframe() {
            Self {
                font: self.font.clone(),
                line_spacing_x100: self.line_spacing_x100,
                window_bg: self.window_bg,
                focus_owner: None,
                active_gutter_windows: BTreeSet::new(),
                shutdown_requested: self.shutdown_requested,
                protocol_error: self.protocol_error,
            }
        } else {
            self.clone()
        };
        for command in frame.commands {
            staged.apply_command(command);
        }
        staged
            .active_gutter_windows
            .retain(|id| next.window(*id).is_some());
        staged
    }

    fn apply_out_of_band(&mut self, commands: &[Command]) {
        for command in commands {
            self.apply_command(command);
        }
    }

    fn apply_command(&mut self, command: &Command) {
        match command {
            Command::SetFont(font) => {
                self.font = Some(FontState {
                    family: checked_text(&font.name).unwrap_or("").to_string(),
                    size: font.size,
                    weight: font.weight.to_wire(),
                    ligatures: font.ligatures,
                });
            }
            Command::GuiLineSpacing(spacing) => {
                self.line_spacing_x100 = spacing.spacing_x100;
            }
            Command::SetWindowBg(bg) => {
                self.window_bg =
                    Some((u32::from(bg.r) << 16) | (u32::from(bg.g) << 8) | u32::from(bg.b));
            }
            Command::GuiFocusOwner(owner) => {
                self.focus_owner = Some(owner.clone());
            }
            Command::GuiGutter(gutter) => {
                if let Some(window) = &gutter.window {
                    if window.is_active != 0 {
                        self.active_gutter_windows.insert(window.window_id);
                    } else {
                        self.active_gutter_windows.remove(&window.window_id);
                    }
                }
            }
            Command::RendererShutdown(_) => {
                self.shutdown_requested = true;
            }
            Command::ProtocolError(_) => {
                self.protocol_error = true;
            }
            _ => {}
        }
    }
}

/// Summary returned by `MingaCore::feed_bytes`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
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

/// Self-contained core state for the macOS frontend.
#[derive(Debug, Default)]
pub struct MingaCore {
    model: Model,
    assembler: PacketAssembler,
    revision: u64,
    sidecar: SidecarState,
    outbound: VecDeque<Vec<u8>>,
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
                                        Ok(self.sidecar.stage_frame(next, frame))
                                    });
                                if let Some(staged_sidecar) = kept {
                                    self.sidecar = staged_sidecar;
                                    self.revision = self.revision.saturating_add(1);
                                    frames_committed = frames_committed.saturating_add(1);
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
                                self.sidecar.apply_out_of_band(cmds);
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

    fn push_outbound(&mut self, message: &Outbound) {
        if let Some(framed) = encode_packet4(message) {
            self.outbound.push_back(framed);
        }
    }

    /// Pops the next queued `{:packet, 4}` outbound packet, if any.
    pub fn take_outbound(&mut self) -> Option<Vec<u8>> {
        self.outbound.pop_front()
    }

    /// Monotonic committed revision (0 before the first committed frame).
    pub fn revision(&self) -> u64 {
        self.revision
    }

    /// The currently committed model.
    pub fn committed(&self) -> &Committed {
        self.model.committed()
    }

    /// Sidecar presentation state published atomically with the committed model.
    pub fn sidecar(&self) -> &SidecarState {
        &self.sidecar
    }

    /// Resolves the active editor window ID using focus owner, active gutter flag, or geometry fallback.
    pub fn active_window_id(&self) -> Option<u16> {
        let committed = self.model.committed();
        if let Some(owner) = &self.sidecar.focus_owner
            && let Ok(window_id) = u16::try_from(owner.window_id)
            && window_id != PROMPT_WINDOW_ID
            && committed.window(window_id).is_some()
        {
            return Some(window_id);
        }
        committed
            .windows()
            .keys()
            .find(|id| **id != PROMPT_WINDOW_ID && self.sidecar.active_gutter_windows.contains(id))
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
