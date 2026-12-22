//! Checks parser wire framing, decoder and encoder parity, and the shipped
//! Port's buffer lifecycle. Only bounded, structured commands reach the runtime.

use std::cell::RefCell;
use std::io;
use std::ops::Range;

use minga_parser::port::{ParserRuntime, PortSink};
use minga_parser_core::{
    AncestorChainResult, BudgetExceeded, BudgetSubject, ConcealSpan, ConcealSpans, DocumentSymbol,
    DocumentSymbolsResult, EncodeErrorKind, FoldRange, FoldRanges, GrammarLoaded,
    HighlightLineSpans, HighlightNames, IndentResult, InjectionRange, InjectionRanges,
    LanguageAtResponse, LineSpanRecord, LogLevel, LogMessage, MAX_NODE_TYPE_NAME_BYTES,
    MAX_PACKET_BYTES, MatchItemResult, NodeInfo, NodeInfoPayload, OP_CLOSE_BUFFER, OP_EDIT_BUFFER,
    OP_INDENT_RESULT, OP_PARSE_BUFFER, OP_PARSE_COMPLETE, OP_REQUEST_INDENT, OP_REQUEST_REPARSE,
    OP_SET_LANGUAGE, PacketSpan, ParseComplete, ParserCommand, ParserEvent, Position,
    RequestReparse, SymbolKind, TextRange, TextobjectResult, TextobjectTargetResult, TooLarge,
    decode_command, decode_command_at, decode_command_ref, decode_command_ref_at, decode_packet,
    decode_packet_ref, encode_budget_exceeded_fixed, encode_event, encode_event_into,
    encode_indent_result_fixed, encode_indent_unavailable_fixed, encode_match_item_result_fixed,
    encode_packet, encode_packet_into, encode_parse_complete_fixed, encode_request_reparse_fixed,
    encode_textobject_result_fixed, encode_textobject_target_result_fixed, encoded_event_len,
    next_command, next_packet, split_commands, split_packets,
};

const MAX_FUZZ_STR_BYTES: usize = 256;
const MAX_FUZZ_VEC_LEN: usize = 16;

thread_local! {
    // Keep compiled built-in queries warm. Each input closes all its slots.
    static RUNTIME: RefCell<ParserRuntime> = RefCell::new(ParserRuntime::new());
}

/// Runs the arbitrary wire checks and a bounded Port lifecycle seeded by `data`.
pub fn check_bytes(data: &[u8]) {
    check_stream(data);
    check_packet(data);
    check_packet_framing_roundtrip(data);
    check_offsets(data);
    check_synthetic_events(data);
    RUNTIME.with_borrow_mut(|runtime| check_runtime(runtime, data));
}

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

fn check_packet_framing_roundtrip(payload: &[u8]) {
    let mut into_buf = Vec::new();
    let res_alloc = encode_packet(payload);
    let res_into = encode_packet_into(payload, &mut into_buf);
    match (res_alloc, res_into) {
        (Ok(framed), Ok(())) => {
            assert_eq!(
                framed, into_buf,
                "encode_packet and encode_packet_into diverged"
            );
            assert_eq!(framed.len(), 4 + payload.len());
            assert_eq!(&framed[4..], payload);
            assert_eq!(
                next_packet(&framed, 0),
                Ok(PacketSpan {
                    start: 4,
                    end: framed.len()
                })
            );
            assert_eq!(
                split_packets(&framed),
                Ok(vec![PacketSpan {
                    start: 4,
                    end: framed.len()
                }])
            );
        }
        (Err(e1), Err(e2)) => assert_eq!(e1, e2),
        _ => panic!("encode_packet and encode_packet_into disagreed on Ok vs Err"),
    }
}

fn check_packet(packet: &[u8]) {
    if let Ok(spans) = split_commands(packet) {
        let mut expected_start = 0;
        for span in &spans {
            assert_eq!(
                span.start, expected_start,
                "a command does not start where the previous one ended"
            );
            assert!(
                span.start < span.end && span.end <= packet.len(),
                "a command span is empty or runs past the packet"
            );
            assert_eq!(
                span.opcode, packet[span.start],
                "a command span carries the wrong opcode"
            );
            expected_start = span.end;

            let owned_at = decode_command_at(packet, span.start);
            let ref_at = decode_command_ref_at(packet, span.start);
            assert_at_parity(&owned_at, &ref_at);
            if let Ok((cmd, end)) = owned_at {
                assert_eq!(
                    end, span.end,
                    "decode_command_at ended at a different offset than split_commands"
                );
                assert_eq!(cmd.opcode(), span.opcode);
                assert_eq!(decode_command(&packet[span.start..span.end]), Ok(cmd));
            }
        }
        assert_eq!(
            expected_start,
            packet.len(),
            "split_commands returned Ok without covering the packet"
        );
    }

    let owned_cmd = decode_command(packet);
    let ref_cmd = decode_command_ref(packet);
    match (&owned_cmd, &ref_cmd) {
        (Ok(o), Ok(r)) => {
            assert_eq!(r.opcode(), o.opcode());
            assert_eq!(&r.to_owned(), o);
        }
        (Err(e1), Err(e2)) => assert_eq!(e1, e2),
        _ => panic!("decode_command and decode_command_ref disagreed on Ok vs Err"),
    }

    let owned_pkt = decode_packet(packet);
    let ref_pkt = decode_packet_ref(packet);
    match (&owned_pkt, &ref_pkt) {
        (Ok(cmds), Ok(refs)) => {
            let converted: Vec<ParserCommand> = refs.iter().map(|r| r.to_owned()).collect();
            assert_eq!(&converted, cmds);
        }
        (Err(e1), Err(e2)) => assert_eq!(e1, e2),
        _ => panic!("decode_packet and decode_packet_ref disagreed on Ok vs Err"),
    }
}

fn assert_at_parity(
    owned: &Result<(ParserCommand, usize), minga_parser_core::DecodeError>,
    borrowed: &Result<
        (minga_parser_core::ParserCommandRef<'_>, usize),
        minga_parser_core::DecodeError,
    >,
) {
    match (owned, borrowed) {
        (Ok((cmd, end1)), Ok((cmd_ref, end2))) => {
            assert_eq!(end1, end2);
            assert_eq!(cmd_ref.opcode(), cmd.opcode());
            assert_eq!(&cmd_ref.to_owned(), cmd);
        }
        (Err(e1), Err(e2)) => assert_eq!(e1, e2),
        _ => panic!("decode_command_at and decode_command_ref_at disagreed on Ok vs Err"),
    }
}

fn check_offsets(data: &[u8]) {
    let seed = match data {
        [a, b, ..] => (usize::from(*a) << 8) | usize::from(*b),
        _ => 0,
    };
    for offset in [seed % (data.len() + 2), data.len(), usize::MAX] {
        if let Ok(span) = next_packet(data, offset) {
            assert!(offset < span.start && span.start <= span.end && span.end <= data.len());
        }
        if let Ok(span) = next_command(data, offset) {
            assert!(span.start == offset && offset < span.end && span.end <= data.len());
        }
        let owned = decode_command_at(data, offset);
        let borrowed = decode_command_ref_at(data, offset);
        assert_at_parity(&owned, &borrowed);
        if let Ok((cmd, end)) = owned {
            assert!(offset < end && end <= data.len());
            assert_eq!(decode_command(&data[offset..end]), Ok(cmd));
        }
    }
}

fn check_runtime(runtime: &mut ParserRuntime, data: &[u8]) {
    let mut cur = ByteCursor::new(data);
    let mut packet = Vec::new();
    let ids = [1, 2];
    // Only the built-in grammars and single-line ASCII reach the runtime.
    let languages: [&[u8]; 2] = [b"elixir", b"rust"];
    let mut sources = [runtime_text(&mut cur), runtime_text(&mut cur)];
    for ((buffer_id, language), source) in ids.into_iter().zip(languages).zip(&sources) {
        register_parse(runtime, &mut packet, buffer_id, language, source);
    }

    for version in 2..=2 + u32::from(cur.next_u8() % 4) {
        let slot = usize::from(cur.next_u8() % 2);
        let buffer_id = ids[slot];
        let source = &mut sources[slot];
        let start = usize::from(cur.next_u8()) % (source.len() + 1);
        let end = start + usize::from(cur.next_u8()) % (source.len() - start + 1);
        let text = runtime_text(&mut cur);
        edit_packet(&mut packet, buffer_id, version, start..end, &text);
        let reply = encode_parse_complete_fixed(&ParseComplete { buffer_id, version });
        expect_port_reply(runtime, &packet, Some(&reply));
        source.splice(start..end, text);
        for (id, expected) in ids.into_iter().zip(&sources) {
            assert_eq!(&runtime.buffers[&id].source, expected);
        }
    }

    let closed = usize::from(cur.next_u8() % 2);
    let buffer_id = ids[closed];
    packet.clear();
    push_buffer_command(&mut packet, OP_CLOSE_BUFFER, buffer_id);
    expect_port_reply(runtime, &packet, None);
    assert!(!runtime.buffers.contains_key(&buffer_id));

    // This valid insertion cannot recreate a closed slot. The editor gets a
    // reparse request for the edit and an unavailable reply for the late query.
    edit_packet(&mut packet, buffer_id, 6, 0..0, b"x");
    let reparse = encode_request_reparse_fixed(&RequestReparse { buffer_id });
    expect_port_reply(runtime, &packet, Some(&reparse));
    assert!(!runtime.buffers.contains_key(&buffer_id));

    let request_id = cur.next_u32();
    packet.clear();
    push_buffer_command(&mut packet, OP_REQUEST_INDENT, buffer_id);
    packet.extend_from_slice(&request_id.to_be_bytes());
    packet.extend_from_slice(&0u32.to_be_bytes()); // line
    let reply = encode_indent_unavailable_fixed(request_id);
    expect_port_reply(runtime, &packet, Some(&reply));
    assert!(!runtime.buffers.contains_key(&buffer_id));

    // A fresh registration on the same ID can start at parse version 1 again.
    sources[closed] = runtime_text(&mut cur);
    register_parse(
        runtime,
        &mut packet,
        buffer_id,
        languages[closed],
        &sources[closed],
    );
    // Completion alone does not tell the caller whether the runtime kept the tree.
    let end = sources[closed].len();
    edit_packet(&mut packet, buffer_id, 2, end..end, b"x");
    let reply = encode_parse_complete_fixed(&ParseComplete {
        buffer_id,
        version: 2,
    });
    expect_port_reply(runtime, &packet, Some(&reply));
    sources[closed].push(b'x');
    for (id, expected) in ids.into_iter().zip(&sources) {
        assert_eq!(&runtime.buffers[&id].source, expected);
    }

    // A range past the end of a live buffer also requires a full reparse.
    let past_end = sources[closed].len() + 1;
    edit_packet(&mut packet, buffer_id, 3, past_end..past_end, b"x");
    expect_port_reply(runtime, &packet, Some(&reparse));

    packet.clear();
    for id in ids {
        push_buffer_command(&mut packet, OP_CLOSE_BUFFER, id);
    }
    expect_port_reply(runtime, &packet, None);
    assert!(runtime.buffers.is_empty());
}

fn runtime_text(cur: &mut ByteCursor<'_>) -> Vec<u8> {
    let mut text = cur.next_bytes(32);
    for byte in &mut text {
        *byte = b'a' + *byte % 26;
    }
    text
}

fn register_parse(
    runtime: &mut ParserRuntime,
    packet: &mut Vec<u8>,
    buffer_id: u32,
    language: &[u8],
    source: &[u8],
) {
    let version = 1u32;
    packet.clear();
    push_buffer_command(packet, OP_SET_LANGUAGE, buffer_id);
    packet.extend_from_slice(&(language.len() as u16).to_be_bytes());
    packet.extend_from_slice(language);
    push_buffer_command(packet, OP_PARSE_BUFFER, buffer_id);
    packet.extend_from_slice(&version.to_be_bytes());
    packet.extend_from_slice(&(source.len() as u32).to_be_bytes());
    packet.extend_from_slice(source);

    let reply = encode_parse_complete_fixed(&ParseComplete { buffer_id, version });
    expect_port_reply(runtime, packet, Some(&reply));
}

fn edit_packet(
    packet: &mut Vec<u8>,
    buffer_id: u32,
    version: u32,
    range: Range<usize>,
    text: &[u8],
) {
    let start = range.start as u32;
    let end = range.end as u32;
    let new_end = start + text.len() as u32;
    packet.clear();
    push_buffer_command(packet, OP_EDIT_BUFFER, buffer_id);
    packet.extend_from_slice(&version.to_be_bytes());
    packet.extend_from_slice(&1u16.to_be_bytes()); // one delta
    // Byte offsets equal columns in the single-line ASCII source.
    for n in [
        start,
        end,
        new_end,
        0,
        start,
        0,
        end,
        0,
        new_end,
        text.len() as u32,
    ] {
        packet.extend_from_slice(&n.to_be_bytes());
    }
    packet.extend_from_slice(text);
}

fn push_buffer_command(packet: &mut Vec<u8>, opcode: u8, buffer_id: u32) {
    packet.push(opcode);
    packet.extend_from_slice(&buffer_id.to_be_bytes());
}

struct ExpectedPortReply<'a>(Option<&'a [u8]>);

impl PortSink for ExpectedPortReply<'_> {
    fn write_frame(&mut self, payload: &[u8]) -> io::Result<()> {
        if matches!(
            payload,
            [
                OP_PARSE_COMPLETE | OP_REQUEST_REPARSE | OP_INDENT_RESULT,
                ..
            ]
        ) {
            assert_eq!(self.0.take(), Some(payload));
        }
        Ok(())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

fn expect_port_reply(runtime: &mut ParserRuntime, packet: &[u8], reply: Option<&[u8]>) {
    let mut sink = ExpectedPortReply(reply);
    runtime.run_packet(packet, &mut sink);
    assert_eq!(sink.0, None, "the Port omitted a lifecycle reply");
}

fn check_event_encode(ev: &ParserEvent) {
    let len_res = encoded_event_len(ev);
    let mut into_buf = vec![0xAA, 0xBB];
    let alloc_res = encode_event(ev);
    let into_res = encode_event_into(ev, &mut into_buf);

    match (len_res, alloc_res, into_res) {
        (Ok(expected_len), Ok(encoded), Ok(())) => {
            assert_eq!(encoded.len(), expected_len, "encoded_event_len mismatch");
            assert_eq!(
                &into_buf[2..],
                encoded.as_slice(),
                "encode_event_into mismatch"
            );
            assert!(!encoded.is_empty());
            assert_eq!(encoded[0], ev.opcode());
            assert!(encoded.len() <= MAX_PACKET_BYTES);
            check_packet_framing_roundtrip(&encoded);
            check_fixed_encoder_parity(ev, &encoded);
        }
        (Err(TooLarge), Err(e1), Err(e2)) => {
            assert_eq!(e1.kind, EncodeErrorKind::TooLarge);
            assert_eq!(e2.kind, EncodeErrorKind::TooLarge);
            assert_eq!(e1.opcode, ev.opcode());
            assert_eq!(e2.opcode, ev.opcode());
        }
        (Ok(expected_len), Err(e1), Err(e2)) => {
            assert!(expected_len > MAX_PACKET_BYTES);
            assert_eq!(e1.kind, EncodeErrorKind::PacketTooLarge);
            assert_eq!(e2.kind, EncodeErrorKind::PacketTooLarge);
        }
        _ => panic!("encoded_event_len, encode_event, and encode_event_into disagreed"),
    }
}

fn check_fixed_encoder_parity(ev: &ParserEvent, encoded: &[u8]) {
    match ev {
        ParserEvent::ParseComplete(v) => {
            assert_eq!(encode_parse_complete_fixed(v).as_slice(), encoded)
        }
        ParserEvent::RequestReparse(v) => {
            assert_eq!(encode_request_reparse_fixed(v).as_slice(), encoded)
        }
        ParserEvent::BudgetExceeded(v) => {
            assert_eq!(encode_budget_exceeded_fixed(v).as_slice(), encoded)
        }
        ParserEvent::IndentResult(v) => {
            assert_eq!(encode_indent_result_fixed(v).as_slice(), encoded)
        }
        ParserEvent::MatchItemResult(v) => {
            let (buf, len) = encode_match_item_result_fixed(v);
            assert_eq!(&buf[..len], encoded);
        }
        ParserEvent::TextobjectResult(v) => {
            let (buf, len) = encode_textobject_result_fixed(v);
            assert_eq!(&buf[..len], encoded);
        }
        ParserEvent::TextobjectTargetResult(v) => {
            let (buf, len) = encode_textobject_target_result_fixed(v);
            assert_eq!(&buf[..len], encoded);
        }
        _ => {}
    }
}

struct ByteCursor<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> ByteCursor<'a> {
    fn new(bytes: &'a [u8]) -> Self {
        Self { bytes, pos: 0 }
    }

    fn next_u8(&mut self) -> u8 {
        if self.bytes.is_empty() {
            return 0;
        }
        let b = self.bytes[self.pos % self.bytes.len()];
        self.pos = self.pos.wrapping_add(1);
        b
    }

    fn next_u16(&mut self) -> u16 {
        u16::from_be_bytes([self.next_u8(), self.next_u8()])
    }

    fn next_u32(&mut self) -> u32 {
        u32::from_be_bytes([
            self.next_u8(),
            self.next_u8(),
            self.next_u8(),
            self.next_u8(),
        ])
    }

    fn next_i32(&mut self) -> i32 {
        i32::from_be_bytes([
            self.next_u8(),
            self.next_u8(),
            self.next_u8(),
            self.next_u8(),
        ])
    }

    fn next_bytes(&mut self, max_len: usize) -> Vec<u8> {
        let len = usize::from(self.next_u8()) % (max_len + 1);
        let mut out = Vec::with_capacity(len);
        for _ in 0..len {
            out.push(self.next_u8());
        }
        out
    }

    fn next_count(&mut self) -> usize {
        usize::from(self.next_u8()) % (MAX_FUZZ_VEC_LEN + 1)
    }
}

fn check_synthetic_events(data: &[u8]) {
    let mut cur = ByteCursor::new(data);
    let small_bytes = cur.next_bytes(MAX_FUZZ_STR_BYTES);

    let names = (0..cur.next_count())
        .map(|_| cur.next_bytes(32))
        .collect::<Vec<_>>();
    let inj_ranges = (0..cur.next_count())
        .map(|_| InjectionRange {
            start_byte: cur.next_u32(),
            end_byte: cur.next_u32(),
            language: cur.next_bytes(32),
        })
        .collect::<Vec<_>>();
    let fold_ranges = (0..cur.next_count())
        .map(|_| FoldRange {
            start_line: cur.next_u32(),
            end_line: cur.next_u32(),
        })
        .collect::<Vec<_>>();
    let conceal_spans = (0..cur.next_count())
        .map(|_| ConcealSpan {
            start_byte: cur.next_u32(),
            end_byte: cur.next_u32(),
            replacement: cur.next_bytes(32),
        })
        .collect::<Vec<_>>();
    let symbols = (0..cur.next_count())
        .map(|_| DocumentSymbol {
            kind: match cur.next_u8() % 5 {
                0 => SymbolKind::Function,
                1 => SymbolKind::Module,
                2 => SymbolKind::Method,
                3 => SymbolKind::Interface,
                _ => SymbolKind::Test,
            },
            name: cur.next_bytes(64),
            start_row: cur.next_u32(),
            start_col: cur.next_u32(),
            end_row: cur.next_u32(),
            end_col: cur.next_u32(),
        })
        .collect::<Vec<_>>();
    let lines = (0..cur.next_count())
        .map(|_| {
            (0..cur.next_count())
                .map(|_| LineSpanRecord {
                    start_col: cur.next_u32(),
                    end_col: cur.next_u32(),
                    width: cur.next_u32(),
                    capture_id: cur.next_u16(),
                    pattern_index: cur.next_u16(),
                    layer: cur.next_u16(),
                    flags: cur.next_u8(),
                })
                .collect::<Vec<_>>()
        })
        .collect::<Vec<_>>();

    let type_name_len = usize::from(cur.next_u16()) % (MAX_NODE_TYPE_NAME_BYTES + 16);
    let node_info = if (cur.next_u8() & 1) == 0 {
        None
    } else {
        Some(NodeInfoPayload {
            start_row: cur.next_u32(),
            start_col: cur.next_u32(),
            end_row: cur.next_u32(),
            end_col: cur.next_u32(),
            type_name: vec![b'x'; type_name_len],
        })
    };

    let events = [
        ParserEvent::HighlightNames(HighlightNames {
            buffer_id: cur.next_u32(),
            names,
        }),
        ParserEvent::GrammarLoaded(GrammarLoaded {
            success: (cur.next_u8() & 1) == 0,
            name: small_bytes.clone(),
        }),
        ParserEvent::LanguageAtResponse(LanguageAtResponse {
            request_id: cur.next_u32(),
            name: small_bytes.clone(),
        }),
        ParserEvent::InjectionRanges(InjectionRanges {
            buffer_id: cur.next_u32(),
            ranges: inj_ranges,
        }),
        ParserEvent::FoldRanges(FoldRanges {
            buffer_id: cur.next_u32(),
            version: cur.next_u32(),
            ranges: fold_ranges,
        }),
        ParserEvent::IndentResult(IndentResult {
            request_id: cur.next_u32(),
            line: cur.next_u32(),
            indent_level: cur.next_i32(),
        }),
        ParserEvent::TextobjectResult(TextobjectResult {
            request_id: cur.next_u32(),
            range: if (cur.next_u8() & 1) == 0 {
                None
            } else {
                Some(TextRange {
                    start_row: cur.next_u32(),
                    start_col: cur.next_u32(),
                    end_row: cur.next_u32(),
                    end_col: cur.next_u32(),
                })
            },
        }),
        ParserEvent::TextobjectTargetResult(TextobjectTargetResult {
            request_id: cur.next_u32(),
            position: if (cur.next_u8() & 1) == 0 {
                None
            } else {
                Some(Position {
                    row: cur.next_u32(),
                    col: cur.next_u32(),
                })
            },
        }),
        ParserEvent::ConcealSpans(ConcealSpans {
            buffer_id: cur.next_u32(),
            version: cur.next_u32(),
            spans: conceal_spans,
        }),
        ParserEvent::RequestReparse(RequestReparse {
            buffer_id: cur.next_u32(),
        }),
        ParserEvent::MatchItemResult(MatchItemResult {
            request_id: cur.next_u32(),
            position: if (cur.next_u8() & 1) == 0 {
                None
            } else {
                Some(Position {
                    row: cur.next_u32(),
                    col: cur.next_u32(),
                })
            },
        }),
        ParserEvent::NodeInfo(NodeInfo {
            request_id: cur.next_u32(),
            info: node_info,
        }),
        ParserEvent::DocumentSymbolsResult(DocumentSymbolsResult {
            request_id: cur.next_u32(),
            symbols,
        }),
        ParserEvent::ParseComplete(ParseComplete {
            buffer_id: cur.next_u32(),
            version: cur.next_u32(),
        }),
        ParserEvent::HighlightLineSpans(HighlightLineSpans {
            buffer_id: cur.next_u32(),
            version: cur.next_u32(),
            lines,
        }),
        ParserEvent::BudgetExceeded(BudgetExceeded {
            subject: if (cur.next_u8() & 1) == 0 {
                BudgetSubject::Parse
            } else {
                BudgetSubject::Request
            },
            buffer_id: cur.next_u32(),
            id: cur.next_u32(),
        }),
        ParserEvent::LogMessage(LogMessage {
            level: match cur.next_u8() & 3 {
                0 => LogLevel::Err,
                1 => LogLevel::Warn,
                2 => LogLevel::Info,
                _ => LogLevel::Debug,
            },
            msg: small_bytes,
        }),
        ParserEvent::AncestorChainResult(AncestorChainResult {
            request_id: cur.next_u32(),
            ranges: None,
        }),
        ParserEvent::AncestorChainResult(AncestorChainResult {
            request_id: cur.next_u32(),
            ranges: Some(
                (0..=cur.next_count())
                    .map(|_| TextRange {
                        start_row: cur.next_u32(),
                        start_col: cur.next_u32(),
                        end_row: cur.next_u32(),
                        end_col: cur.next_u32(),
                    })
                    .collect(),
            ),
        }),
    ];

    for ev in &events {
        check_event_encode(ev);
    }
}
