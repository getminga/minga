//! The reader thread: reads packets, splits them into commands, and assembles each frame transaction whole before it reaches the main loop.

use std::io::{self, Read};

use minga_wire::MAX_PACKET_BYTES;

use super::handoff::Slot;
use super::writer::{Closing, Outbox};
use super::{Assembler, Delivery};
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

#[cfg(test)]
mod tests {
    use minga_wire::Command;
    use minga_wire::generated::enums::{
        FrameRejectionDisposition as Disposition, FrameRejectionReason as Reason,
    };
    use minga_wire::generated::opcodes;
    use minga_wire::outbound::{FrameRejected, Outbound};

    use super::*;
    use crate::Model;
    use crate::connection::test_support::{begin_frame, commit_frame, packet, set_title};
    use crate::connection::{AssemblyFailure, FailureCause, TransactionLimits};
    use crate::pure::theme::REQUIRED_THEME_SLOTS;

    fn keyframe(seq: u32, generation: u32) -> Vec<u8> {
        let mut bytes = begin_frame(seq, 0, generation);
        bytes.extend([opcodes::GUI_THEME, REQUIRED_THEME_SLOTS.len() as u8]);
        for slot in REQUIRED_THEME_SLOTS {
            bytes.extend([slot, 0, 0, 0]);
        }
        bytes.extend(commit_frame(seq, 0));
        bytes
    }

    fn small_stream() -> PacketStream {
        PacketStream {
            assembler: Assembler::new(TransactionLimits {
                commands: 1,
                ..TransactionLimits::DEFAULT
            }),
            ..PacketStream::default()
        }
    }

    #[test]
    fn split_oversized_frames_are_refused_on_the_committed_lineage_and_recover() {
        let mut bytes = packet(&keyframe(10, 2));
        let attempts = [
            (1, 11, 10, None),
            (
                2,
                9,
                10,
                Some((
                    Reason::FrameSequenceNotIncreasing,
                    Disposition::RetryableRecovery,
                )),
            ),
            (
                2,
                11,
                9,
                Some((Reason::BaseSequenceMismatch, Disposition::RetryableRecovery)),
            ),
            (
                3,
                11,
                10,
                Some((Reason::BaseSequenceMismatch, Disposition::RetryableRecovery)),
            ),
            (
                2,
                12,
                10,
                Some((Reason::ResourcePolicy, Disposition::TerminalFrontendFailure)),
            ),
        ];
        for &(generation, seq, base, _) in &attempts {
            let first = [
                begin_frame(seq, base, generation),
                set_title(b"never staged"),
            ]
            .concat();
            bytes.extend(packet(&first));
            let mut second = [
                set_title(b"over the limit"),
                set_title(b"discarded"),
                commit_frame(seq, 0),
            ]
            .concat();
            if seq == 12 {
                second.extend(keyframe(13, 3));
            }
            bytes.extend(packet(&second));
        }

        let mut input = bytes.as_slice();
        let mut stream = small_stream();
        let mut model = Model::new();
        let initial = read_transaction(&mut input, &mut stream).unwrap();
        assert!(
            matches!(model.handle(&initial), Some(Outbound::FrameApplied(ack)) if ack.frame_seq == 10)
        );
        for (generation, frame_seq, _, expected) in attempts {
            let item = read_transaction(&mut input, &mut stream).unwrap();
            assert!(matches!(
                &item,
                Delivery::Failed(AssemblyFailure { begin: Some(b), cause: FailureCause::ResourcePolicy })
                    if (b.generation, b.frame_seq) == (generation, frame_seq)
            ));
            let (status, kept) = model.handle_checked(&item, |_, _| -> Result<(), _> {
                panic!("a failed frame must not stage")
            });
            assert_eq!(kept, None);
            assert_eq!(
                status,
                expected.map(
                    |(reason, disposition)| Outbound::FrameRejected(FrameRejected {
                        generation,
                        frame_seq,
                        last_applied_frame_seq: 10,
                        reason: reason.to_wire(),
                        disposition: disposition.to_wire(),
                    })
                )
            );
            assert_eq!(model.committed().last_applied_frame_seq(), 10);
        }

        let recovery = read_transaction(&mut input, &mut stream).unwrap();
        assert!(
            matches!(model.handle(&recovery), Some(Outbound::FrameApplied(ack)) if ack.frame_seq == 13)
        );
        assert_eq!(model.committed().last_applied_frame_seq(), 13);
        assert_eq!(
            read_transaction(&mut input, &mut stream),
            Err(TransportEnd::InputEnded)
        );
    }

    #[test]
    fn reset_probe_ends_discard_even_before_the_abandoned_commit() {
        let bytes = [
            packet(
                &[
                    begin_frame(7, 0, 1),
                    set_title(b"first"),
                    set_title(b"over the limit"),
                ]
                .concat(),
            ),
            packet(
                &[
                    vec![0x63, 0, 0, 0, 9],
                    set_title(b"after probe"),
                    keyframe(1, 1),
                ]
                .concat(),
            ),
        ]
        .concat();
        let mut input = bytes.as_slice();
        let mut stream = small_stream();
        assert!(matches!(
            read_transaction(&mut input, &mut stream).unwrap(),
            Delivery::Failed(AssemblyFailure {
                cause: FailureCause::ResourcePolicy,
                ..
            })
        ));
        assert!(matches!(
            read_transaction(&mut input, &mut stream).unwrap(),
            Delivery::Commands(commands) if matches!(commands.as_slice(), [Command::ResetProbe(probe)] if probe.epoch == 9)
        ));
        assert!(matches!(
            read_transaction(&mut input, &mut stream).unwrap(),
            Delivery::Commands(commands) if matches!(commands.as_slice(), [Command::SetTitle(title)] if title.title == b"after probe")
        ));
        assert!(matches!(
            read_transaction(&mut input, &mut stream).unwrap(),
            Delivery::Frame(frame) if frame.begin.frame_seq == 1
        ));
    }
}
