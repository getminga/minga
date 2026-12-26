//! Packet-local decoding with one delivery per call and bounded retention across packets.

use minga_wire::generated::opcodes;
use minga_wire::hand::begin_frame::BeginFrame;
use minga_wire::{Command, DecodeError, decode_command, next_command};

use crate::limits::{checked_budget_add, command_staged_bytes};

use super::delivery::{AssemblyFailure, Delivery, FailureCause, Frame};
use super::weight::{StructuralWeight, TransactionLimits};

/// Assembles transactions across packet boundaries. The caller owns the packet bytes and decides when to request the next delivery.
#[derive(Debug)]
pub struct Assembler {
    pos: usize,
    open: Option<Staged>,
    discarding: bool,
    limits: TransactionLimits,
}

#[derive(Debug)]
struct Staged {
    begin: BeginFrame,
    commands: Vec<Command>,
    staged_bytes: usize,
    wire_bytes: usize,
    structural: StructuralWeight,
}

impl Default for Assembler {
    fn default() -> Self {
        Self::new(TransactionLimits::DEFAULT)
    }
}

impl Assembler {
    pub fn new(limits: TransactionLimits) -> Self {
        Self {
            pos: 0,
            open: None,
            discarding: false,
            limits,
        }
    }

    /// Drops all assembly state without changing the configured limits.
    pub fn reset(&mut self) {
        *self = Self::new(self.limits);
    }

    /// Starts a new packet after `next` exhausted the previous one. An open frame or discard still spans the boundary.
    pub fn start_packet(&mut self) {
        self.pos = 0;
    }

    pub fn open_transaction(&self) -> Option<&BeginFrame> {
        self.open.as_ref().map(|open| &open.begin)
    }

    /// Decodes up to one whole frame, run of controls, reset probe, or failure. `None` means this packet is exhausted; otherwise the caller passes the same packet again when it is ready for another delivery.
    pub fn next(&mut self, packet: &[u8]) -> Option<Delivery> {
        let mut outside = Vec::new();
        while self.pos < packet.len() {
            let span = match next_command(packet, self.pos) {
                Ok(span) => span,
                Err(_) if self.discarding => {
                    self.pos = packet.len();
                    return None;
                }
                Err(error) => return Some(self.decode_failed(packet.len(), error)),
            };
            let boundary = is_boundary(span.opcode);
            // A control run ends before the next transaction or probe; do not decode that delivery yet.
            if !outside.is_empty() && boundary {
                break;
            }
            if self.discarding {
                self.discarding = !boundary && span.opcode != opcodes::COMMIT_FRAME;
                if !boundary {
                    self.pos = span.end;
                    continue;
                }
            }

            let wire_bytes = span.end - span.start;
            // Charge the encoded size, including skipped unknown commands and commit, before decoding any payload.
            if !boundary && let Some(open) = &mut self.open {
                match checked_budget_add(open.wire_bytes, wire_bytes, self.limits.wire_bytes) {
                    Ok(bytes) => open.wire_bytes = bytes,
                    Err(_) => {
                        self.pos = span.end;
                        return Some(self.refuse(span.opcode));
                    }
                }
            }
            if span.name().is_none() {
                self.pos = span.end;
                continue;
            }
            if span.opcode == opcodes::BEGIN_FRAME
                && let Some(open) = self.open.take()
            {
                // A begin is fixed width; the sizing check was enough to find the next delivery.
                return Some(failed(Some(open.begin), FailureCause::Truncated));
            }
            let command = match decode_command(packet, span.start) {
                Ok((command, _)) => command,
                Err(error) => return Some(self.decode_failed(packet.len(), error)),
            };
            self.pos = span.end;
            match command {
                Command::BeginFrame(begin) => {
                    if wire_bytes > self.limits.wire_bytes {
                        self.discarding = true;
                        return Some(failed(Some(begin), FailureCause::ResourcePolicy));
                    }
                    self.open = Some(Staged {
                        begin,
                        commands: Vec::new(),
                        staged_bytes: 0,
                        wire_bytes,
                        structural: StructuralWeight::default(),
                    });
                }
                Command::ResetProbe(probe) => {
                    self.open = None;
                    return Some(Delivery::Commands(vec![Command::ResetProbe(probe)]));
                }
                Command::CommitFrame(commit) if self.open.is_some() => {
                    let open = self.open.take()?;
                    return Some(Delivery::Frame(Frame {
                        begin: open.begin,
                        commands: open.commands,
                        commit,
                    }));
                }
                command => {
                    if let Some(open) = &mut self.open {
                        if !open.retain(command, self.limits) {
                            return Some(self.refuse(span.opcode));
                        }
                    } else {
                        outside.push(command);
                    }
                }
            }
        }
        (!outside.is_empty()).then_some(Delivery::Commands(outside))
    }

    fn decode_failed(&mut self, packet_len: usize, error: DecodeError) -> Delivery {
        self.pos = packet_len;
        let begin = self.open.take().map(|open| open.begin);
        self.discarding = begin.is_some();
        failed(begin, FailureCause::Decode(error))
    }

    fn refuse(&mut self, opcode: u8) -> Delivery {
        self.discarding = opcode != opcodes::COMMIT_FRAME;
        failed(
            self.open.take().map(|open| open.begin),
            FailureCause::ResourcePolicy,
        )
    }
}

impl Staged {
    fn retain(&mut self, command: Command, limits: TransactionLimits) -> bool {
        if self.commands.len() >= limits.commands {
            return false;
        }
        let Ok(bytes) = checked_budget_add(
            self.staged_bytes,
            command_staged_bytes(&command),
            limits.staged_bytes,
        ) else {
            return false;
        };
        let Some(structural) = self
            .structural
            .checked_add(StructuralWeight::of(&command), limits.structural)
        else {
            return false;
        };
        self.staged_bytes = bytes;
        self.structural = structural;
        self.commands.push(command);
        true
    }
}

fn is_boundary(opcode: u8) -> bool {
    matches!(opcode, opcodes::BEGIN_FRAME | opcodes::RESET_PROBE)
}

fn failed(begin: Option<BeginFrame>, cause: FailureCause) -> Delivery {
    Delivery::Failed(AssemblyFailure { begin, cause })
}
