//! What the fuzzer checks about `minga-wire` on arbitrary bytes.
//!
//! A panic anywhere in the wire crate (an index past the end, an arithmetic overflow, an allocation sized from an unchecked length) crashes the fuzzer by itself: the harness is built with debug assertions and overflow checks. On top of that, `check_bytes` asserts what a frontend relies on when a call succeeds, so a decoder that returns a wrong answer without panicking is caught too.
//!
//! Each input is read three ways, so every decoder sees arbitrary bytes whether or not the framing around them is valid:
//! 1. as a stream: `split_packets`, then each packet as in 2;
//! 2. as one packet: `split_commands`, then `decode_command` on each command, and on the first byte even when the packet does not split;
//! 3. as an opcode byte and a body: the harness writes a correct length prefix for a `len16` or `len32` opcode, so the bytes reach the body decoder without the fuzzer having to guess a length.

use minga_wire::generated::opcodes::framing_of;
use minga_wire::{
    Command, CommandSpan, EncodeErrorKind, Framing, MAX_PACKET_BYTES, command_end, decode_command,
    encode_command, next_command, next_packet, split_commands, split_packets,
};

/// Runs every check on one input. Panics when the wire crate breaks a promise.
pub fn check_bytes(data: &[u8]) {
    check_stream(data);
    check_packet(data);
    check_offsets(data);
    if let Some((&opcode, body)) = data.split_first() {
        check_packet(&framed(opcode, body));
    }
}

/// A stream splits into packets that sit inside it, one after another, each behind its 4-byte prefix.
fn check_stream(stream: &[u8]) {
    let Ok(packets) = split_packets(stream) else {
        return;
    };
    let mut expected_start = 4;
    for span in &packets {
        assert_eq!(
            span.start, expected_start,
            "a packet does not start after the previous one"
        );
        assert!(
            span.start <= span.end && span.end <= stream.len(),
            "a packet runs past the stream"
        );
        assert!(
            span.end - span.start <= MAX_PACKET_BYTES,
            "a packet is over the limit"
        );
        expected_start = span.end + 4;
        check_packet(&stream[span.start..span.end]);
    }
    let end = packets.last().map_or(0, |span| span.end);
    assert_eq!(
        end,
        stream.len(),
        "split_packets returned Ok without covering the stream"
    );
}

/// A packet splits into commands that cover it exactly, and each one decodes to where the split said it ends.
fn check_packet(packet: &[u8]) {
    match split_commands(packet) {
        Ok(commands) => {
            let mut expected_start = 0;
            for span in &commands {
                check_span(packet, span, expected_start);
                expected_start = span.end;
                check_command(packet, span.start, Some(span.end));
            }
            assert_eq!(
                expected_start,
                packet.len(),
                "split_commands returned Ok without covering the packet"
            );
        }
        // The first command may still be whole when a later one stops the split.
        Err(_) => check_command(packet, 0, None),
    }
}

fn check_span(packet: &[u8], span: &CommandSpan, expected_start: usize) {
    assert_eq!(
        span.start, expected_start,
        "a command does not start where the previous one ended"
    );
    assert!(
        span.start < span.end,
        "a command is empty, so the split would never finish"
    );
    assert!(span.end <= packet.len(), "a command runs past the packet");
    assert_eq!(
        span.opcode, packet[span.start],
        "a command is named for the wrong opcode"
    );
}

/// Decodes the command at `offset`. A decoded command ends inside the packet and where its framing says, and encoding it gives bytes that decode to the same command.
fn check_command(packet: &[u8], offset: usize, split_end: Option<usize>) {
    let Ok((command, end)) = decode_command(packet, offset) else {
        return;
    };
    assert!(
        offset < end && end <= packet.len(),
        "a decoded command ends outside the packet"
    );
    match (split_end, command_end(packet, offset)) {
        (Some(expected), _) | (None, Ok(expected)) => {
            assert_eq!(
                end,
                expected,
                "{} decoded to a different end than its framing gives",
                command.name()
            );
        }
        (None, Err(_)) => {}
    }
    check_reencode(&command);
}

/// A decoded command that has an encoder encodes, and the bytes decode back to a command that encodes to the same bytes. Bytes are compared, not commands, so a float field holding NaN does not fail the comparison.
fn check_reencode(command: &Command) {
    let mut first = Vec::new();
    match encode_command(command, &mut first) {
        Ok(()) => {}
        Err(e) if e.kind == EncodeErrorKind::NotEncodedYet => return,
        Err(e) => panic!(
            "{} decoded from the wire but does not encode: {e}",
            command.name()
        ),
    }
    let (again, end) = match decode_command(&first, 0) {
        Ok(v) => v,
        Err(e) => panic!(
            "{} does not decode from its own encoding: {e}",
            command.name()
        ),
    };
    assert_eq!(
        end,
        first.len(),
        "{} decoded short of its own encoding",
        command.name()
    );
    let mut second = Vec::new();
    match encode_command(&again, &mut second) {
        Ok(()) => {}
        Err(e) => panic!("{} does not encode a second time: {e}", command.name()),
    }
    assert_eq!(
        first,
        second,
        "{} changed when encoded, decoded and encoded again",
        command.name()
    );
}

/// The offset-taking entry points refuse an offset at or past the end, and work from one in the middle, without panicking. The offset comes from the input's first two bytes so the fuzzer can steer it.
fn check_offsets(data: &[u8]) {
    let seed = match data {
        [a, b, ..] => usize::from(*a) << 8 | usize::from(*b),
        _ => 0,
    };
    for offset in [seed % (data.len() + 2), data.len(), usize::MAX] {
        if let Ok(span) = next_packet(data, offset) {
            assert!(offset < span.start && span.start <= span.end && span.end <= data.len());
        }
        if let Ok(span) = next_command(data, offset) {
            assert!(span.start == offset && offset < span.end && span.end <= data.len());
        }
        if let Ok(end) = command_end(data, offset) {
            assert!(offset < end && end <= data.len());
        }
        check_command(data, offset, None);
    }
}

/// One command made of `opcode` and `body`, with the length prefix its framing needs. Other framings take the body as it is.
fn framed(opcode: u8, body: &[u8]) -> Vec<u8> {
    let mut packet = vec![opcode];
    match framing_of(opcode) {
        Some(Framing::Len16) => {
            let body = &body[..body.len().min(usize::from(u16::MAX))];
            packet.extend_from_slice(&(body.len() as u16).to_be_bytes());
            packet.extend_from_slice(body);
        }
        Some(Framing::Len32) => {
            packet.extend_from_slice(&(body.len() as u32).to_be_bytes());
            packet.extend_from_slice(body);
        }
        _ => packet.extend_from_slice(body),
    }
    packet
}
