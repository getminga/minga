//! The reader thread: reads packets, splits them into commands, and assembles each frame transaction whole before it reaches the main loop.

use std::io::{self, Read};

use minga_wire::generated::opcodes;
use minga_wire::hand::begin_frame::BeginFrame;
use minga_wire::{Command, DecodeError, MAX_PACKET_BYTES, decode_command, next_command};

use super::delivery::{DecodeFailure, Delivery, FailureCause, Frame};
use super::handoff::Slot;
use super::writer::{Closing, Outbox};
use super::{TransportEnd, Wake};

/// The reader thread's loop. It owns the slot before every read, puts each item it decodes in the slot, and wakes the main loop. It stops when the slot is closed or the input ends; an end also closes the writer queue after what is already queued, and is reported to the main loop.
pub(crate) fn run<R: Read>(mut input: R, slot: Slot, outbox: Outbox, wake: Wake) {
    let mut stream = PacketStream::default();
    loop {
        if !slot.acquire() {
            return;
        }
        match read_transaction(&mut input, &mut stream) {
            Ok(item) => {
                if !slot.offer(item) {
                    return;
                }
                wake.wake();
            }
            Err(end) => {
                outbox.close(Closing::Drain);
                if slot.end(end) {
                    wake.wake();
                }
                return;
            }
        }
    }
}

/// The packet the reader is working through, in one buffer reused for every packet, and the transaction it has open.
#[derive(Default)]
pub(crate) struct PacketStream {
    packet: Vec<u8>,
    assembler: Assembler,
}

/// Reads until one item is whole: a frame transaction, a packet's run of commands outside a transaction, or a decode failure.
///
/// A transaction may span packets; its commands are staged here until its `commit_frame`. Bytes left in the current packet after an item are decoded on the next call, after the reader has owned the slot again, so a packet that holds two items never makes two decoded items exist at once.
pub(crate) fn read_transaction<R: Read>(
    input: &mut R,
    stream: &mut PacketStream,
) -> Result<Delivery, TransportEnd> {
    loop {
        if let Some(item) = stream.assembler.next(&stream.packet) {
            return Ok(item);
        }
        read_packet(input, &mut stream.packet)?;
        stream.assembler.start_packet();
    }
}

/// Reads one length-prefixed packet into `packet`, replacing what it held.
///
/// A length over `MAX_PACKET_BYTES` ends the connection before anything is allocated for it. The buffer grows only as the payload's bytes arrive, so a length prefix alone cannot make it allocate.
fn read_packet<R: Read>(input: &mut R, packet: &mut Vec<u8>) -> Result<(), TransportEnd> {
    let mut prefix = [0u8; 4];
    if let Err(error) = input.read_exact(&mut prefix) {
        return Err(input_error(error));
    }
    let len = u32::from_be_bytes(prefix);
    if len as usize > MAX_PACKET_BYTES {
        return Err(TransportEnd::PacketTooLarge(len));
    }
    packet.clear();
    match input.take(u64::from(len)).read_to_end(packet) {
        Ok(read) if read == len as usize => Ok(()),
        Ok(_) => Err(TransportEnd::InputEnded),
        Err(error) => Err(input_error(error)),
    }
}

fn input_error(error: io::Error) -> TransportEnd {
    match error.kind() {
        io::ErrorKind::UnexpectedEof => TransportEnd::InputEnded,
        kind => TransportEnd::ReadFailed(kind),
    }
}

/// Splits packets into commands and groups them into items. It owns no bytes: the caller passes the current packet to each call.
#[derive(Default)]
struct Assembler {
    /// Where the next command starts in the current packet.
    pos: usize,
    /// The transaction whose `commit_frame` has not arrived yet.
    open: Option<Staged>,
    /// A transaction failed before its `commit_frame`: its remaining commands are dropped up to that commit, or up to the next `begin_frame`, so they never arrive as commands outside a transaction.
    discarding: bool,
}

struct Staged {
    begin: BeginFrame,
    commands: Vec<Command>,
}

impl Assembler {
    fn start_packet(&mut self) {
        self.pos = 0;
    }

    /// Decodes from the current position until one item is whole, and returns `None` when the packet runs out first.
    ///
    /// Commands outside a transaction collect into one item that ends at the packet's end or before the next `begin_frame`. A `begin_frame` while a transaction is open fails the open one and is read again on the next call. A command that cannot be sized or decoded fails the open transaction (or the run of commands outside one) and drops the rest of the packet; the rest of a failed transaction is then dropped up to its `commit_frame` or the next `begin_frame`, even in later packets. If that commit was in the dropped part of the packet, commands outside a transaction that follow are dropped too until the next frame; the rejection asks the BEAM for a keyframe, which resends the title and background. An unknown opcode the framing can size (0x90 and above) is skipped, as `docs/GUI_PROTOCOL.md` says.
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

    /// Fails the open transaction, or the run of commands outside one, and skips to the end of the packet. A failed transaction's remaining commands are discarded from then on.
    fn fail(&mut self, packet_len: usize, error: DecodeError) -> Delivery {
        self.pos = packet_len;
        let begin = self.open.take().map(|staged| staged.begin);
        self.discarding = begin.is_some();
        Delivery::Failed(DecodeFailure {
            begin,
            cause: FailureCause::Decode(error),
        })
    }

    /// Steps past one command of a failed transaction. A `commit_frame` is consumed and ends the discarding; a `begin_frame` ends it and is read again as the start of the next transaction. A command that cannot be sized drops the rest of the packet.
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
