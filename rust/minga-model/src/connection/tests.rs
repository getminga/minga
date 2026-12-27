//! The connection on real threads, fed through in-memory pipes with packets from `test/conformance/corpus` and hand-built ones.

use std::io::{self, Write};
use std::path::PathBuf;
use std::thread;
use std::time::{Duration, Instant};

use minga_wire::generated::enums::{FrameRejectionDisposition, FrameRejectionReason};
use minga_wire::outbound::{FrameRejected, InputBarrier, Outbound};
use minga_wire::{Command, ErrorKind, MAX_PACKET_BYTES, split_commands};

use super::test_support::*;
use super::*;

/// The decoded corpus: every packet the BEAM wrote, in transcript order.
fn corpus_packets() -> Vec<Vec<u8>> {
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../test/conformance/corpus");
    let mut files = Vec::new();
    for family in std::fs::read_dir(&root).unwrap() {
        let family = family.unwrap().path();
        if family.is_dir() {
            for file in std::fs::read_dir(&family).unwrap() {
                let file = file.unwrap().path();
                if file.extension().is_some_and(|ext| ext == "json") {
                    files.push(file);
                }
            }
        }
    }
    files.sort();
    let mut packets = Vec::new();
    for file in files {
        let transcript = json::parse(&std::fs::read_to_string(&file).unwrap());
        for step in transcript
            .get("steps")
            .map(json::Value::array)
            .unwrap_or(&[])
        {
            let kind = step.get("kind").map(json::Value::str).unwrap_or("");
            // `question_action` and the other step kinds carry frontend input, not BEAM output.
            if ["frame", "framed", "transcript_frame"].contains(&kind)
                && let Some(payload) = step.get("payload_base64")
            {
                packets.push(base64(payload.str()));
            }
            for command in step
                .get("after_commands_base64")
                .map(json::Value::array)
                .unwrap_or(&[])
            {
                packets.push(base64(command.str()));
            }
        }
    }
    assert!(packets.len() > 100, "the corpus should hold many packets");
    packets
}

fn is_transaction(payload: &[u8]) -> bool {
    payload.first() == Some(&0x10) && payload.len() >= 9 && payload[payload.len() - 9] == 0x11
}

fn stream(packets: &[Vec<u8>]) -> Vec<u8> {
    packets.iter().flat_map(|p| packet(p)).collect()
}

fn rejected(frame_seq: u32, reason: FrameRejectionReason) -> Outbound {
    Outbound::FrameRejected(FrameRejected {
        generation: 1,
        frame_seq,
        last_applied_frame_seq: 0,
        reason: reason.to_wire(),
        disposition: FrameRejectionDisposition::RetryableRecovery.to_wire(),
    })
}

/// Opens a connection on a closed pipe holding `bytes`, runs the main loop until the input ends, and returns every item and what the connection wrote.
fn run_closed(bytes: &[u8]) -> (Vec<Delivery>, Vec<Vec<u8>>) {
    let (input, _) = closed_pipe(bytes);
    let output = Output::default();
    let waker = Waker::new();
    let connection = Connection::open(input, output.clone(), ready(), waker.callback()).unwrap();
    let mut items = Vec::new();
    let end = run_main_loop(&connection, &waker, |item| {
        let status = accept_all(&item);
        items.push(item);
        status
    });
    assert_eq!(end, TransportEnd::InputEnded);
    connection.finish();
    (items, messages(&output.bytes()))
}

fn bodies(statuses: &[Outbound]) -> Vec<Vec<u8>> {
    statuses.iter().map(|m| encoded(m)[4..].to_vec()).collect()
}

#[test]
fn corpus_frames_reach_the_main_loop_whole_and_in_order() {
    let packets = corpus_packets();
    let (items, written) = run_closed(&stream(&packets));

    assert_eq!(items.len(), packets.len(), "one item per corpus packet");
    let mut statuses = vec![Outbound::Ready(ready())];
    for (payload, item) in packets.iter().zip(&items) {
        let commands = split_commands(payload).unwrap();
        match item {
            Delivery::Frame(frame) => {
                assert!(is_transaction(payload));
                assert_eq!(frame.commands.len(), commands.len() - 2);
                assert_eq!(frame.commit.frame_seq, frame.begin.frame_seq);
                statuses.push(applied(frame.begin.generation, frame.begin.frame_seq));
            }
            Delivery::Commands(decoded) => {
                assert!(!is_transaction(payload));
                assert_eq!(decoded.len(), commands.len());
            }
            Delivery::Failed(failure) => panic!("corpus packet failed to decode: {failure:?}"),
        }
    }
    assert_eq!(written, bodies(&statuses));
}

#[test]
fn a_decode_error_rejects_that_frame_and_the_connection_continues() {
    let mut broken = begin_frame(1, 0, 1);
    // A title that claims more bytes than the packet has, so the command cannot be sized.
    broken.extend_from_slice(&[0x16, 0x00, 0x40, b'x']);
    broken.extend_from_slice(&commit_frame(1, 0));
    // A run of commands outside a transaction with one that cannot be sized: no frame to reject.
    let mut stray = set_title(b"ok");
    stray.extend_from_slice(&[0x16, 0x00, 0x40]);
    let (items, written) = run_closed(&stream(&[stray, broken, empty_frame(1, 2)]));

    assert_eq!(items.len(), 3);
    assert!(matches!(&items[0], Delivery::Failed(f) if f.begin.is_none()));
    let Delivery::Failed(failure) = &items[1] else {
        panic!("expected a failure, got {:?}", items[1]);
    };
    assert_eq!(failure.begin.as_ref().map(|b| b.frame_seq), Some(1));
    assert!(matches!(
        failure.cause,
        FailureCause::Decode(e) if e.kind == ErrorKind::UnexpectedEnd && e.opcode == Some(0x16)
    ));
    assert!(matches!(&items[2], Delivery::Frame(f) if f.begin.frame_seq == 2));
    assert_eq!(
        written,
        bodies(&[
            Outbound::Ready(ready()),
            rejected(1, FrameRejectionReason::DecodeFailure),
            applied(1, 2),
        ])
    );
}

#[test]
fn the_rest_of_a_failed_transaction_never_arrives_as_loose_commands() {
    // Frame 1 spans three packets and fails early, in the first.
    let mut first = begin_frame(1, 0, 1);
    first.extend_from_slice(&[0x16, 0x00, 0x40, b'x']);
    let middle = set_title(b"tail of frame 1");
    let mut last = set_title(b"more of frame 1");
    last.extend_from_slice(&commit_frame(1, 0));
    last.extend_from_slice(&set_title(b"after"));
    // Frame 3 fails, and frame 4 begins before frame 3's commit arrives.
    let mut third = begin_frame(3, 0, 1);
    third.extend_from_slice(&[0x16, 0x00, 0x40]);
    let mut fourth = set_title(b"tail of frame 3");
    fourth.extend_from_slice(&empty_frame(1, 4));
    let (items, written) = run_closed(&stream(&[
        first,
        middle,
        last,
        empty_frame(1, 2),
        third,
        fourth,
    ]));

    assert_eq!(items.len(), 5, "{items:?}");
    assert!(
        matches!(&items[0], Delivery::Failed(f) if f.begin.as_ref().map(|b| b.frame_seq) == Some(1))
    );
    assert!(
        matches!(&items[1], Delivery::Commands(c) if matches!(c.as_slice(), [Command::SetTitle(t)] if t.title == b"after"))
    );
    assert!(matches!(&items[2], Delivery::Frame(f) if f.begin.frame_seq == 2));
    assert!(
        matches!(&items[3], Delivery::Failed(f) if f.begin.as_ref().map(|b| b.frame_seq) == Some(3))
    );
    assert!(matches!(&items[4], Delivery::Frame(f) if f.begin.frame_seq == 4));
    assert_eq!(
        written,
        bodies(&[
            Outbound::Ready(ready()),
            rejected(1, FrameRejectionReason::DecodeFailure),
            applied(1, 2),
            rejected(3, FrameRejectionReason::DecodeFailure),
            applied(1, 4),
        ])
    );
}

#[test]
fn a_begin_while_a_frame_is_open_rejects_the_open_frame_as_truncated() {
    let mut payload = begin_frame(1, 0, 1);
    payload.extend_from_slice(&empty_frame(1, 2));
    let (items, written) = run_closed(&stream(&[payload]));

    assert!(matches!(
        &items[0],
        Delivery::Failed(AssemblyFailure { begin: Some(b), cause: FailureCause::Truncated }) if b.frame_seq == 1
    ));
    assert!(matches!(&items[1], Delivery::Frame(f) if f.begin.frame_seq == 2));
    assert_eq!(
        written,
        bodies(&[
            Outbound::Ready(ready()),
            rejected(1, FrameRejectionReason::Truncation),
            applied(1, 2),
        ])
    );
}

#[test]
fn a_frame_split_across_packets_arrives_whole() {
    let mut first = begin_frame(4, 0, 1);
    first.extend_from_slice(&set_title(b"inside"));
    let mut second = set_title(b"also inside");
    second.extend_from_slice(&commit_frame(4, 9));
    let (items, _) = run_closed(&stream(&[first, second]));

    assert_eq!(items.len(), 1);
    let Delivery::Frame(frame) = &items[0] else {
        panic!("expected a frame, got {:?}", items[0]);
    };
    assert_eq!(frame.commands.len(), 2);
    assert_eq!(frame.commit.input_seq, 9);
}

#[test]
fn commands_outside_a_transaction_cross_in_wire_order() {
    let mut payload = set_title(b"before");
    payload.extend_from_slice(&empty_frame(1, 1));
    payload.extend_from_slice(&set_title(b"after"));
    // An unknown opcode the framing can size is skipped.
    payload.extend_from_slice(&[0xEE, 0x00, 0x01, 0xFF]);
    let (items, _) = run_closed(&stream(&[payload]));

    let title = |item: &Delivery| match item {
        Delivery::Commands(commands) => match commands.as_slice() {
            [Command::SetTitle(t)] => t.title.clone(),
            other => panic!("expected one title, got {other:?}"),
        },
        other => panic!("expected commands, got {other:?}"),
    };
    assert_eq!(items.len(), 3);
    assert_eq!(title(&items[0]), b"before");
    assert!(matches!(&items[1], Delivery::Frame(f) if f.begin.frame_seq == 1));
    assert_eq!(title(&items[2]), b"after");
}

#[test]
fn the_reader_reads_the_next_packet_only_after_the_handler_returns() {
    let packets: Vec<Vec<u8>> = corpus_packets()
        .into_iter()
        .filter(|p| is_transaction(p))
        .take(4)
        .collect();
    let (input, probe) = closed_pipe(&stream(&packets));
    let waker = Waker::new();
    let connection = Connection::open(input, Output::default(), ready(), waker.callback()).unwrap();
    let mut read_through = 0;
    let mut index = 0;
    run_main_loop(&connection, &waker, |item| {
        read_through += 4 + packets[index].len();
        index += 1;
        // Give the reader every chance to read ahead; it must not.
        thread::sleep(Duration::from_millis(20));
        assert_eq!(probe.consumed(), read_through);
        accept_all(&item)
    });
    assert_eq!(index, packets.len());
    connection.finish();
}

#[test]
fn ready_is_first_and_messages_go_out_in_the_order_they_were_queued() {
    let (mut beam, input, _) = pipe();
    let output = Output::default();
    let waker = Waker::new();
    let connection = Connection::open(input, output.clone(), ready(), waker.callback()).unwrap();
    let barrier = |n| Outbound::InputBarrier(InputBarrier { input_seq: n });
    connection.send(&barrier(1)).unwrap();
    beam.write_all(&packet(&empty_frame(1, 1))).unwrap();
    waker.wait();
    let step = connection.deliver(|item| {
        let status = accept_all(&item);
        // The status is queued after the handler returns and before the effects run.
        Handled::with_effects(status, || connection.send(&barrier(2)).unwrap())
    });
    assert_eq!(step, Step::Handled);
    connection.send(&barrier(3)).unwrap();
    drop(beam);
    connection.finish();

    assert_eq!(
        messages(&output.bytes()),
        bodies(&[
            Outbound::Ready(ready()),
            barrier(1),
            applied(1, 1),
            barrier(2),
            barrier(3),
        ])
    );
}

#[test]
fn a_message_the_wire_cannot_hold_is_refused_and_nothing_is_queued() {
    let (beam, input, _) = pipe();
    let output = Output::default();
    let connection = Connection::open(input, output.clone(), ready(), || {}).unwrap();
    let paste = Outbound::PasteEvent(minga_wire::outbound::PasteEvent {
        text: vec![b'p'; 0x1_0000],
    });
    assert!(matches!(
        connection.send(&paste),
        Err(SendError::TooLarge(_))
    ));
    drop(beam);
    connection.finish();
    assert_eq!(
        messages(&output.bytes()),
        bodies(&[Outbound::Ready(ready())])
    );
}

#[test]
fn a_nested_main_loop_never_applies_a_second_item_from_the_same_packet() {
    let payload = [empty_frame(1, 1), empty_frame(1, 2)].concat();
    let bytes = packet(&payload);
    let (input, _) = closed_pipe(&bytes);
    let waker = Waker::new();
    let connection = Connection::open(input, Output::default(), ready(), waker.callback()).unwrap();
    waker.wait();
    let mut nested = Vec::new();
    let step = connection.deliver(|item| {
        // A nested main loop runs while this frame is applied.
        nested.push(connection.deliver(|_| Handled::new(None)));
        Handled::new(accept_all(&item))
    });
    assert_eq!(step, Step::Handled);
    assert_eq!(nested, vec![Step::Idle]);
    let mut seqs = Vec::new();
    run_main_loop(&connection, &waker, |item| {
        if let Delivery::Frame(f) = &item {
            seqs.push(f.begin.frame_seq);
        }
        accept_all(&item)
    });
    assert_eq!(seqs, vec![2]);
    connection.finish();
}

#[test]
fn end_of_input_is_reported_once() {
    let (input, _) = closed_pipe(&packet(&empty_frame(1, 1)));
    let waker = Waker::new();
    let connection = Connection::open(input, Output::default(), ready(), waker.callback()).unwrap();
    assert_eq!(
        run_main_loop(&connection, &waker, |item| accept_all(&item)),
        TransportEnd::InputEnded
    );
    assert_eq!(connection.deliver(|_| Handled::new(None)), Step::Idle);
    assert_eq!(
        connection.send(&applied(1, 2)),
        Err(SendError::Closed),
        "the writer queue closes with the input"
    );
    connection.finish();
}

#[test]
fn input_that_ends_inside_a_packet_ends_the_connection() {
    let mut bytes = packet(&empty_frame(1, 1));
    bytes.truncate(bytes.len() - 3);
    let (items, written) = run_closed(&bytes);
    assert!(items.is_empty());
    assert_eq!(written, bodies(&[Outbound::Ready(ready())]));
}

#[test]
fn a_write_to_a_closed_stdout_ends_the_connection_without_a_panic() {
    let (beam, input, _) = pipe();
    let waker = Waker::new();
    let connection = Connection::open(input, ClosedOutput, ready(), waker.callback()).unwrap();
    assert_eq!(
        run_main_loop(&connection, &waker, |item| accept_all(&item)),
        TransportEnd::WriteFailed(io::ErrorKind::BrokenPipe)
    );
    assert_eq!(connection.deliver(|_| Handled::new(None)), Step::Idle);
    assert_eq!(connection.send(&applied(1, 1)), Err(SendError::Closed));
    // The reader stops once its blocked read returns.
    drop(beam);
    connection.finish();
}

#[test]
fn a_length_over_the_packet_limit_ends_the_connection() {
    let (beam, input, _) = pipe();
    let mut beam = beam;
    beam.write_all(&(MAX_PACKET_BYTES as u32 + 1).to_be_bytes())
        .unwrap();
    let waker = Waker::new();
    let connection = Connection::open(input, Output::default(), ready(), waker.callback()).unwrap();
    assert_eq!(
        run_main_loop(&connection, &waker, |item| {
            panic!("an oversized prefix cannot identify a frame to reject: {item:?}")
        }),
        TransportEnd::PacketTooLarge(MAX_PACKET_BYTES as u32 + 1)
    );
    drop(beam);
    connection.finish();
}

#[test]
fn reset_probe_clears_abandoned_transaction_and_delivers_probe() {
    let mut abandoned_then_probe = Vec::new();
    abandoned_then_probe.extend_from_slice(&begin_frame(7, 0, 1));
    abandoned_then_probe.extend_from_slice(&[0x63, 0, 0, 0, 9]);
    let (items, _) = run_closed(&packet(&abandoned_then_probe));
    assert_eq!(items.len(), 1);
    match &items[0] {
        Delivery::Commands(cmds) => assert_eq!(
            cmds.as_slice(),
            &[Command::ResetProbe(
                minga_wire::generated::messages::ResetProbe { epoch: 9 }
            )]
        ),
        other => panic!("expected ResetProbe command delivery, got {other:?}"),
    }
}

#[test]
fn dropping_the_connection_stops_both_threads_and_hands_nothing_on() {
    let (mut beam, input, probe) = pipe();
    let output = Output::default();
    let waker = Waker::new();
    let connection = Connection::open(input, output.clone(), ready(), waker.callback()).unwrap();
    beam.write_all(&packet(&empty_frame(1, 1))).unwrap();
    waker.wait();
    // Frame 1 waits in the slot; the reader is blocked until it is handled.
    drop(connection);
    beam.write_all(&packet(&empty_frame(1, 2))).unwrap();
    drop(beam);

    // Both threads have stopped once nothing but the test holds their ends of the pipes.
    let deadline = Instant::now() + Duration::from_secs(10);
    while (probe.holders() > 1 || output.holders() > 1) && Instant::now() < deadline {
        thread::sleep(Duration::from_millis(1));
    }
    assert_eq!(probe.holders(), 1, "the reader thread still holds stdin");
    assert_eq!(output.holders(), 1, "the writer thread still holds stdout");
    assert_eq!(probe.consumed(), packet(&empty_frame(1, 1)).len());
    assert_eq!(
        waker.pending(),
        0,
        "nothing woke the main loop after the drop"
    );
}

#[test]
fn an_end_after_the_drop_wakes_nothing() {
    let (mut beam, input, probe) = pipe();
    let waker = Waker::new();
    let connection = Connection::open(input, Output::default(), ready(), waker.callback()).unwrap();
    // Half a length prefix: the reader is blocked in its read, not parked behind a full slot.
    beam.write_all(&[0, 0]).unwrap();
    let deadline = Instant::now() + Duration::from_secs(10);
    while probe.consumed() < 2 && Instant::now() < deadline {
        thread::sleep(Duration::from_millis(1));
    }
    assert_eq!(probe.consumed(), 2);
    drop(connection);
    // Stdin ends after the drop.
    drop(beam);

    while probe.holders() > 1 && Instant::now() < deadline {
        thread::sleep(Duration::from_millis(1));
    }
    assert_eq!(probe.holders(), 1, "the reader thread did not stop");
    assert_eq!(
        waker.pending(),
        0,
        "a dropped connection woke the main loop"
    );
}

#[test]
fn finish_after_a_failed_write_does_not_wait_for_a_reader_on_an_open_stdin() {
    let (beam, input, _) = pipe();
    let waker = Waker::new();
    let connection = Connection::open(input, ClosedOutput, ready(), waker.callback()).unwrap();
    assert_eq!(
        run_main_loop(&connection, &waker, |item| accept_all(&item)),
        TransportEnd::WriteFailed(io::ErrorKind::BrokenPipe)
    );
    let (done, finished) = std::sync::mpsc::channel();
    thread::spawn(move || {
        connection.finish();
        done.send(()).unwrap();
    });
    // The BEAM's end of stdin stays open throughout.
    assert!(
        finished.recv_timeout(Duration::from_secs(10)).is_ok(),
        "finish waited for a reader blocked on an open stdin"
    );
    drop(beam);
}

/// #4666 (`specs/frame-protocol/bugs/4666-slow-reader-ends-connection.cfg`): a frontend that only falls behind reading must keep its connection. The main loop stalls on one frame while the BEAM keeps writing, and later the BEAM goes quiet; both stalls last far longer than the frontend manager's 50 ms unwritable budget, and the connection has no timeout of its own to trip.
#[test]
fn slow_reader_keeps_connection() {
    const STALL: Duration = Duration::from_millis(300);
    let frames: Vec<Vec<u8>> = corpus_packets()
        .into_iter()
        .filter(|p| is_transaction(p))
        .take(4)
        .collect();
    let (mut beam, input, _) = pipe();
    let output = Output::default();
    let waker = Waker::new();
    let connection = Connection::open(input, output.clone(), ready(), waker.callback()).unwrap();

    let sender = {
        let frames = frames.clone();
        thread::spawn(move || {
            for frame in &frames[..3] {
                beam.write_all(&packet(frame)).unwrap();
            }
            // The BEAM's output waits: the reader sits on an empty pipe.
            thread::sleep(STALL);
            beam.write_all(&packet(&frames[3])).unwrap();
            beam
        })
    };

    let mut handled = Vec::new();
    let mut expected = vec![Outbound::Ready(ready())];
    while handled.len() < frames.len() {
        waker.wait();
        loop {
            let step = connection.deliver(|item| {
                let Delivery::Frame(frame) = &item else {
                    panic!("expected a frame, got {item:?}");
                };
                if handled.is_empty() {
                    // The main loop falls behind on the first frame.
                    thread::sleep(STALL);
                }
                handled.push(frame.begin.frame_seq);
                Handled::new(accept_all(&item))
            });
            match step {
                Step::Handled => {}
                Step::Idle => break,
                Step::Ended(end) => panic!("the connection ended: {end:?}"),
            }
        }
    }
    let beam = sender.join().unwrap();
    for frame in &frames {
        let Command::BeginFrame(begin) = minga_wire::decode_command(frame, 0).unwrap().0 else {
            unreachable!("filtered to transactions");
        };
        expected.push(applied(begin.generation, begin.frame_seq));
    }
    drop(beam);
    assert_eq!(
        run_main_loop(&connection, &waker, |item| accept_all(&item)),
        TransportEnd::InputEnded
    );
    connection.finish();
    assert_eq!(handled.len(), 4);
    assert_eq!(messages(&output.bytes()), bodies(&expected));
}

fn base64(text: &str) -> Vec<u8> {
    let value = |c: u8| match c {
        b'A'..=b'Z' => c - b'A',
        b'a'..=b'z' => c - b'a' + 26,
        b'0'..=b'9' => c - b'0' + 52,
        b'+' => 62,
        b'/' => 63,
        _ => panic!("not base64: {c}"),
    };
    let mut out = Vec::new();
    let digits: Vec<u8> = text.bytes().filter(|&c| c != b'=').map(value).collect();
    for chunk in digits.chunks(4) {
        let bits = chunk
            .iter()
            .enumerate()
            .fold(0u32, |acc, (i, &d)| acc | u32::from(d) << (18 - 6 * i));
        let bytes = bits.to_be_bytes();
        out.extend_from_slice(&bytes[1..chunk.len()]);
    }
    out
}

/// Just enough JSON to walk a corpus transcript.
mod json {
    pub(super) enum Value {
        Null,
        Bool,
        Number,
        Str(String),
        Array(Vec<Value>),
        Object(Vec<(String, Value)>),
    }

    impl Value {
        pub(super) fn get(&self, key: &str) -> Option<&Value> {
            match self {
                Value::Object(fields) => fields.iter().find(|(k, _)| k == key).map(|(_, v)| v),
                _ => None,
            }
        }

        pub(super) fn array(&self) -> &[Value] {
            match self {
                Value::Array(items) => items,
                _ => &[],
            }
        }

        pub(super) fn str(&self) -> &str {
            match self {
                Value::Str(s) => s,
                _ => "",
            }
        }
    }

    pub(super) fn parse(text: &str) -> Value {
        let mut parser = Parser {
            bytes: text.as_bytes(),
            pos: 0,
        };
        parser.value()
    }

    struct Parser<'a> {
        bytes: &'a [u8],
        pos: usize,
    }

    impl Parser<'_> {
        fn skip_space(&mut self) {
            while self.bytes[self.pos].is_ascii_whitespace() {
                self.pos += 1;
            }
        }

        fn eat(&mut self, byte: u8) -> bool {
            self.skip_space();
            if self.bytes[self.pos] == byte {
                self.pos += 1;
                true
            } else {
                false
            }
        }

        fn value(&mut self) -> Value {
            self.skip_space();
            match self.bytes[self.pos] {
                b'{' => {
                    self.pos += 1;
                    let mut fields = Vec::new();
                    if !self.eat(b'}') {
                        loop {
                            self.skip_space();
                            let key = self.string();
                            assert!(self.eat(b':'));
                            fields.push((key, self.value()));
                            if self.eat(b'}') {
                                break;
                            }
                            assert!(self.eat(b','));
                        }
                    }
                    Value::Object(fields)
                }
                b'[' => {
                    self.pos += 1;
                    let mut items = Vec::new();
                    if !self.eat(b']') {
                        loop {
                            items.push(self.value());
                            if self.eat(b']') {
                                break;
                            }
                            assert!(self.eat(b','));
                        }
                    }
                    Value::Array(items)
                }
                b'"' => Value::Str(self.string()),
                b't' => self.word("true", Value::Bool),
                b'f' => self.word("false", Value::Bool),
                b'n' => self.word("null", Value::Null),
                _ => {
                    while self.pos < self.bytes.len()
                        && matches!(
                            self.bytes[self.pos],
                            b'-' | b'+' | b'.' | b'e' | b'E' | b'0'..=b'9'
                        )
                    {
                        self.pos += 1;
                    }
                    Value::Number
                }
            }
        }

        fn word(&mut self, word: &str, value: Value) -> Value {
            assert!(self.bytes[self.pos..].starts_with(word.as_bytes()));
            self.pos += word.len();
            value
        }

        /// Reads a string. Escapes other than `\uXXXX` keep their character; the corpus fields this test reads are base64 and plain words.
        fn string(&mut self) -> String {
            assert_eq!(self.bytes[self.pos], b'"');
            self.pos += 1;
            let mut out = Vec::new();
            loop {
                match self.bytes[self.pos] {
                    b'"' => {
                        self.pos += 1;
                        return String::from_utf8(out).unwrap();
                    }
                    b'\\' => {
                        let escaped = self.bytes[self.pos + 1];
                        self.pos += 2;
                        if escaped == b'u' {
                            self.pos += 4;
                            out.push(b'?');
                        } else {
                            out.push(escaped);
                        }
                    }
                    byte => {
                        out.push(byte);
                        self.pos += 1;
                    }
                }
            }
        }
    }
}
