//! Streaming `{:packet, 4}` packet framer and transaction assembler.
//!
//! Mirrors `minga_model::connection::reader` over an incremental byte buffer fed
//! across FFI calls, without spawning reader threads.

use minga_model::connection::{DecodeFailure, Delivery, FailureCause, Frame};
use minga_wire::generated::opcodes;
use minga_wire::hand::begin_frame::BeginFrame;
use minga_wire::{Command, DecodeError, MAX_PACKET_BYTES, decode_command, next_command};

/// Fatal stream framing error.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StreamError {
    /// A `{:packet, 4}` length prefix exceeded `MAX_PACKET_BYTES`.
    PacketTooLarge,
}

/// Incremental `{:packet, 4}` buffer paired with a transaction assembler.
#[derive(Debug, Default)]
pub struct PacketAssembler {
    stream_buf: Vec<u8>,
    read_offset: usize,
    assembler: Assembler,
}

impl PacketAssembler {
    /// Appends raw bytes received from BEAM stdout.
    pub fn push(&mut self, bytes: &[u8]) {
        self.stream_buf.extend_from_slice(bytes);
    }

    /// Consumes the next complete `{:packet, 4}` packet and returns all decoded
    /// `Delivery` items from it, or `Ok(None)` when more bytes are needed.
    pub fn next_packet_deliveries(&mut self) -> Result<Option<Vec<Delivery>>, StreamError> {
        let available = &self.stream_buf[self.read_offset..];
        if available.len() < 4 {
            self.compact();
            return Ok(None);
        }
        let len =
            u32::from_be_bytes([available[0], available[1], available[2], available[3]]) as usize;
        if len > MAX_PACKET_BYTES {
            self.reset_stream();
            return Err(StreamError::PacketTooLarge);
        }
        let Some(total) = len.checked_add(4) else {
            self.reset_stream();
            return Err(StreamError::PacketTooLarge);
        };
        if available.len() < total {
            self.compact();
            return Ok(None);
        }

        let start = self.read_offset + 4;
        let end = self.read_offset + total;
        let mut deliveries = Vec::new();
        {
            let packet = &self.stream_buf[start..end];
            self.assembler.start_packet();
            while let Some(item) = self.assembler.next(packet) {
                deliveries.push(item);
            }
        }
        self.read_offset = end;
        if self.read_offset == self.stream_buf.len() {
            self.stream_buf.clear();
            self.read_offset = 0;
        }
        Ok(Some(deliveries))
    }

    fn compact(&mut self) {
        if self.read_offset > 0 {
            self.stream_buf.drain(..self.read_offset);
            self.read_offset = 0;
        }
    }

    fn reset_stream(&mut self) {
        self.stream_buf.clear();
        self.read_offset = 0;
        self.assembler = Assembler::default();
    }
}

#[derive(Debug, Default)]
struct Assembler {
    pos: usize,
    open: Option<Staged>,
    discarding: bool,
}

#[derive(Debug)]
struct Staged {
    begin: BeginFrame,
    commands: Vec<Command>,
}

impl Assembler {
    fn start_packet(&mut self) {
        self.pos = 0;
    }

    fn next(&mut self, packet: &[u8]) -> Option<Delivery> {
        let mut outside = Vec::new();
        while self.pos < packet.len() {
            if self.discarding {
                self.discard(packet);
                continue;
            }
            let span = match next_command(packet, self.pos) {
                Ok(span) => span,
                Err(error) => return Some(self.fail(packet.len(), error)),
            };
            if span.name().is_none() {
                self.pos = span.end;
                continue;
            }
            let command = match decode_command(packet, span.start) {
                Ok((command, _)) => command,
                Err(error) => return Some(self.fail(packet.len(), error)),
            };
            match command {
                Command::BeginFrame(begin) => {
                    if let Some(open) = self.open.take() {
                        return Some(Delivery::Failed(DecodeFailure {
                            begin: Some(open.begin),
                            cause: FailureCause::Truncated,
                        }));
                    }
                    if !outside.is_empty() {
                        return Some(Delivery::Commands(outside));
                    }
                    self.pos = span.end;
                    self.open = Some(Staged {
                        begin,
                        commands: Vec::new(),
                    });
                }
                Command::ResetProbe(probe) => {
                    self.open = None;
                    self.discarding = false;
                    if !outside.is_empty() {
                        return Some(Delivery::Commands(outside));
                    }
                    self.pos = span.end;
                    outside.push(Command::ResetProbe(probe));
                    return Some(Delivery::Commands(outside));
                }
                Command::CommitFrame(commit) if self.open.is_some() => {
                    self.pos = span.end;
                    let staged = self.open.take()?;
                    return Some(Delivery::Frame(Frame {
                        begin: staged.begin,
                        commands: staged.commands,
                        commit,
                    }));
                }
                command => {
                    self.pos = span.end;
                    match &mut self.open {
                        Some(staged) => staged.commands.push(command),
                        None => outside.push(command),
                    }
                }
            }
        }
        if outside.is_empty() {
            None
        } else {
            Some(Delivery::Commands(outside))
        }
    }

    fn fail(&mut self, packet_len: usize, error: DecodeError) -> Delivery {
        self.pos = packet_len;
        let begin = self.open.take().map(|staged| staged.begin);
        self.discarding = begin.is_some();
        Delivery::Failed(DecodeFailure {
            begin,
            cause: FailureCause::Decode(error),
        })
    }

    fn discard(&mut self, packet: &[u8]) {
        match next_command(packet, self.pos) {
            Ok(span)
                if span.opcode == opcodes::BEGIN_FRAME || span.opcode == opcodes::RESET_PROBE =>
            {
                self.discarding = false
            }
            Ok(span) => {
                self.pos = span.end;
                self.discarding = span.opcode != opcodes::COMMIT_FRAME;
            }
            Err(_) => self.pos = packet.len(),
        }
    }
}
