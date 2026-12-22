//! Streaming `{:packet, 4}` packet framer and transaction assembler.
//!
//! Mirrors `minga_model::connection::reader` over an incremental byte buffer fed
//! across FFI calls, without spawning reader threads. The macOS reader thread is
//! the only thing that frames the BEAM's stream.

use crate::weight::{StructuralWeight, TransactionLimits};
use minga_model::connection::{DecodeFailure, Delivery, FailureCause, Frame};
use minga_model::limits::{checked_budget_add, command_staged_bytes};
use minga_wire::codec::ErrorKind;
use minga_wire::generated::opcodes;
use minga_wire::hand::begin_frame::BeginFrame;
use minga_wire::{Command, DecodeError, MAX_PACKET_BYTES, decode_command, next_command};

/// Fatal stream framing error.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StreamError {
    /// A `{:packet, 4}` length prefix exceeded the framer's limit, carrying the length it named. The stream cannot be followed past it.
    PacketTooLarge(u32),
}

/// One complete `{:packet, 4}` packet: where its payload sits in the framer's buffer, and the deliveries the payload decoded to.
#[derive(Debug)]
pub struct Packet {
    /// The payload's byte range in the buffer [`PacketAssembler::payload`] reads, valid until the next [`PacketAssembler::push`].
    pub payload: std::ops::Range<usize>,
    pub deliveries: Vec<Delivery>,
    /// The `(generation, frame_seq)` of each transaction this packet abandoned for growing past the frame resource limits; its `Delivery::Failed` is answered as a terminal `resource_policy` rejection.
    pub over_budget: Vec<(u32, u32)>,
}

/// Incremental `{:packet, 4}` buffer paired with a transaction assembler.
///
/// The macOS reader thread owns one per connection (`minga_framer_*` in `ffi`): it pushes the bytes it reads, and each complete packet comes back as its payload range and its decoded [`Delivery`] items, which the main thread hands to [`crate::MingaCore::receive`].
#[derive(Debug)]
pub struct PacketAssembler {
    stream_buf: Vec<u8>,
    read_offset: usize,
    max_packet_bytes: usize,
    assembler: Assembler,
}

impl Default for PacketAssembler {
    fn default() -> Self {
        Self::new(MAX_PACKET_BYTES)
    }
}

impl PacketAssembler {
    /// A framer that refuses any packet whose length prefix is over `max_packet_bytes`, which is capped at `MAX_PACKET_BYTES`.
    pub fn new(max_packet_bytes: usize) -> Self {
        Self {
            stream_buf: Vec::new(),
            read_offset: 0,
            max_packet_bytes: max_packet_bytes.min(MAX_PACKET_BYTES),
            assembler: Assembler::default(),
        }
    }

    /// A framer whose open transactions may grow only to `limits`; production uses [`TransactionLimits::DEFAULT`].
    pub fn with_limits(max_packet_bytes: usize, limits: TransactionLimits) -> Self {
        let mut framer = Self::new(max_packet_bytes);
        framer.assembler.limits = limits;
        framer
    }

    /// Appends raw bytes received from BEAM stdout. Payload ranges returned before this call stop being valid.
    pub fn push(&mut self, bytes: &[u8]) {
        if self.read_offset > 0 {
            self.stream_buf.drain(..self.read_offset);
            self.read_offset = 0;
        }
        self.stream_buf.extend_from_slice(bytes);
    }

    /// The bytes of a payload range returned by [`Self::next_packet`].
    pub fn payload(&self, range: std::ops::Range<usize>) -> &[u8] {
        &self.stream_buf[range]
    }

    /// Consumes the next complete packet and decodes it, or returns `Ok(None)` when more bytes are needed. After a `PacketTooLarge` error the framer holds nothing and its transaction state is reset.
    pub fn next_packet(&mut self) -> Result<Option<Packet>, StreamError> {
        let available = &self.stream_buf[self.read_offset..];
        if available.len() < 4 {
            return Ok(None);
        }
        let declared = u32::from_be_bytes([available[0], available[1], available[2], available[3]]);
        let len = declared as usize;
        if len > self.max_packet_bytes {
            self.reset_stream();
            return Err(StreamError::PacketTooLarge(declared));
        }
        let Some(total) = len.checked_add(4) else {
            self.reset_stream();
            return Err(StreamError::PacketTooLarge(declared));
        };
        if available.len() < total {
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
        Ok(Some(Packet {
            payload: start..end,
            deliveries,
            over_budget: std::mem::take(&mut self.assembler.over_budget),
        }))
    }

    /// The `(generation, frame_seq)` of the transaction the framer holds open, waiting for its `commit_frame`, or `None` between frames. A replay that ends with one open has a frame that never settled.
    pub fn open_transaction(&self) -> Option<(u32, u32)> {
        self.assembler
            .open
            .as_ref()
            .map(|open| (open.begin.generation, open.begin.frame_seq))
    }

    /// Consumes the next complete `{:packet, 4}` packet and returns all decoded `Delivery` items from it, or `Ok(None)` when more bytes are needed.
    pub fn next_packet_deliveries(&mut self) -> Result<Option<Vec<Delivery>>, StreamError> {
        Ok(self.next_packet()?.map(|packet| packet.deliveries))
    }

    fn reset_stream(&mut self) {
        self.stream_buf.clear();
        self.read_offset = 0;
        self.assembler = Assembler::default();
    }
}

#[derive(Debug)]
struct Assembler {
    pos: usize,
    open: Option<Staged>,
    discarding: bool,
    /// The ceilings an open transaction may grow to (`crate::weight`), so a transaction over them is never retained.
    limits: TransactionLimits,
    over_budget: Vec<(u32, u32)>,
}

impl Default for Assembler {
    fn default() -> Self {
        Self {
            pos: 0,
            open: None,
            discarding: false,
            limits: TransactionLimits::DEFAULT,
            over_budget: Vec::new(),
        }
    }
}

#[derive(Debug)]
struct Staged {
    begin: BeginFrame,
    commands: Vec<Command>,
    staged_bytes: usize,
    /// Encoded bytes from `begin_frame` through the last command read, including commands the framer skips.
    wire_bytes: usize,
    structural: StructuralWeight,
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
            // The frame byte limit is charged before the command is decoded, so an oversized transaction never allocates its next command.
            if span.opcode != opcodes::BEGIN_FRAME
                && span.opcode != opcodes::RESET_PROBE
                && let Some(staged) = &mut self.open
            {
                match checked_budget_add(
                    staged.wire_bytes,
                    span.end - span.start,
                    self.limits.wire_bytes,
                ) {
                    Ok(bytes) => staged.wire_bytes = bytes,
                    Err(_) => return Some(self.over_budget(span.opcode, span.start)),
                }
            }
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
                        staged_bytes: 0,
                        wire_bytes: span.end - span.start,
                        structural: StructuralWeight::default(),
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
                        Some(staged) => {
                            let within =
                                checked_budget_add(staged.commands.len(), 1, self.limits.commands)
                                    .ok()
                                    .and_then(|_| {
                                        checked_budget_add(
                                            staged.staged_bytes,
                                            command_staged_bytes(&command),
                                            self.limits.staged_bytes,
                                        )
                                        .ok()
                                    })
                                    .zip(staged.structural.checked_add(
                                        StructuralWeight::of(&command),
                                        self.limits.structural,
                                    ));
                            match within {
                                Some((bytes, structural)) => {
                                    staged.staged_bytes = bytes;
                                    staged.structural = structural;
                                    staged.commands.push(command);
                                }
                                None => {
                                    if !outside.is_empty() {
                                        // Unreachable while a transaction is open; kept so wire order can never be broken.
                                        return Some(Delivery::Commands(outside));
                                    }
                                    return Some(self.over_budget(span.opcode, span.start));
                                }
                            }
                        }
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

    /// Abandons the open transaction that grew past the limits, dropping what it retained, and skips the rest of it as a failed transaction is skipped.
    fn over_budget(&mut self, opcode: u8, offset: usize) -> Delivery {
        let begin = self.open.take().map(|staged| staged.begin);
        self.discarding = true;
        if let Some(begin) = &begin {
            self.over_budget.push((begin.generation, begin.frame_seq));
        }
        Delivery::Failed(DecodeFailure {
            begin,
            cause: FailureCause::Decode(DecodeError {
                opcode: Some(opcode),
                offset,
                kind: ErrorKind::PacketTooLarge,
            }),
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
