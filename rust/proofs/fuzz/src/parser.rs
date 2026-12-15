//! What the fuzzer checks about `minga-parser-core` on arbitrary bytes.
//!
//! A panic anywhere in `minga-parser-core` crashes the fuzzer because the harness is built with debug assertions and overflow checks. On top of that, `check_bytes` asserts stream and packet framing invariants, parity between owned and zero-copy decoders, exact consistency across event length prediction, allocation-based event encoding, and fixed stack encoders, plus bounded memory and panic-freedom in `ParserState` lifecycle transitions.

use minga_parser_core::{
    BudgetExceeded, BudgetSubject, ConcealSpan, ConcealSpans, DocumentSymbol,
    DocumentSymbolsResult, EncodeErrorKind, FoldRange, FoldRanges, GrammarLoaded,
    HighlightLineSpans, HighlightNames, IndentResult, InjectionRange, InjectionRanges,
    LanguageAtResponse, LineSpanRecord, LogLevel, LogMessage, MAX_NODE_TYPE_NAME_BYTES,
    MAX_PACKET_BYTES, MatchItemResult, NodeInfo, NodeInfoPayload, PacketSpan, ParseComplete,
    ParserCommand, ParserEvent, ParserState, Position, RequestReparse, SymbolKind, TextRange,
    TextobjectResult, TextobjectTargetResult, TooLarge, decode_command, decode_command_at,
    decode_command_ref, decode_command_ref_at, decode_packet, decode_packet_ref,
    encode_budget_exceeded_fixed, encode_event, encode_event_into, encode_indent_result_fixed,
    encode_match_item_result_fixed, encode_packet, encode_packet_into, encode_parse_complete_fixed,
    encode_request_reparse_fixed, encode_textobject_result_fixed,
    encode_textobject_target_result_fixed, encoded_event_len, next_command, next_packet,
    split_commands, split_packets, validate_edit_deltas,
};

const MAX_FUZZ_STR_BYTES: usize = 256;
const MAX_FUZZ_VEC_LEN: usize = 16;

/// Runs every framing, decoding, encoding, and state-machine check on `data`.
pub fn check_bytes(data: &[u8]) {
    let mut state = bounded_state(data);
    check_stream(data, &mut state);
    check_packet(data, &mut state);
    check_packet_framing_roundtrip(data);
    check_offsets(data);
    check_synthetic_events(data);
}

fn bounded_state(data: &[u8]) -> ParserState {
    let mut state = ParserState::with_bounds(16, 8);
    let _ = state.register_language(b"elixir");
    let _ = state.register_language(b"rust");
    let custom_len = data.first().map_or(0, |b| usize::from(*b) % 32);
    if custom_len > 0 && data.len() >= custom_len {
        let _ = state.register_language(&data[..custom_len]);
    }
    state.begin_frame();
    state
}

fn check_stream(stream: &[u8], state: &mut ParserState) {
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
        state.begin_frame();
        check_packet(&stream[span.start..span.end], state);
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

fn check_packet(packet: &[u8], state: &mut ParserState) {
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
            for (idx, cmd) in cmds.iter().enumerate() {
                drive_state(state, cmd, idx as u64, packet.len());
            }
        }
        (Err(e1), Err(e2)) => assert_eq!(e1, e2),
        _ => panic!("decode_packet and decode_packet_ref disagreed on Ok vs Err"),
    }

    if let Ok(cmd) = &owned_cmd {
        drive_state(state, cmd, 100, packet.len());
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

fn drive_state(state: &mut ParserState, cmd: &ParserCommand, work_micros: u64, seed_len: usize) {
    if let ParserCommand::EditBuffer(edit) = cmd {
        let _ = validate_edit_deltas(0, &edit.edits);
        let _ = validate_edit_deltas(usize::MAX, &edit.edits);
        let _ = validate_edit_deltas(seed_len, &edit.edits);
    }

    let outcome = state.apply_command_with_cost(cmd, work_micros);
    for effect in &outcome.effects {
        match effect {
            minga_parser_core::Effect::EmitEvent(ev) => check_event_encode(ev),
            minga_parser_core::Effect::LoadGrammar { name, .. } => {
                let load_outcome = state.complete_grammar_load(name, (name.len() & 1) == 0);
                for ev_eff in &load_outcome.effects {
                    if let minga_parser_core::Effect::EmitEvent(ev) = ev_eff {
                        check_event_encode(ev);
                    }
                }
            }
            minga_parser_core::Effect::RunFullParse {
                buffer_id,
                generation,
                version,
                ..
            }
            | minga_parser_core::Effect::RunIncrementalParse {
                buffer_id,
                generation,
                version,
                ..
            } => {
                let _ = state.is_completion_fresh(*buffer_id, *generation, *version);
                if let Some(fence) = state.capture_fence(*buffer_id) {
                    let _ = state.check_response_fence(fence);
                }
            }
            minga_parser_core::Effect::ExecuteRequest {
                buffer_id,
                generation,
                version,
                ..
            } => {
                let _ = state.is_completion_fresh(*buffer_id, *generation, *version);
                if let Some(fence) = state.capture_fence(*buffer_id) {
                    let _ = state.check_response_fence(fence);
                }
            }
            _ => {}
        }
    }

    let _ = state.budget();
    let _ = state.buffer(0);
    let _ = state.language(b"elixir");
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
    ];

    for ev in &events {
        check_event_encode(ev);
    }
}
