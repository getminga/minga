use crate::codec::{DecodeError, EncodeErrorKind, ErrorKind};
use crate::decode::{decode_command, decode_command_ref, decode_packet, decode_packet_ref};
use crate::encode::{
    encode_budget_exceeded_fixed, encode_event, encode_event_into, encode_indent_result_fixed,
    encode_match_item_result_fixed, encode_parse_complete_fixed, encode_request_reparse_fixed,
    encode_textobject_result_fixed, encode_textobject_target_result_fixed, encoded_event_len,
};
use crate::framing::{
    MAX_PACKET_BYTES, encode_packet, encode_packet_into, next_packet, split_commands, split_packets,
};
use crate::state::validate_edit_deltas;
use crate::test_support::{Json, base64_decode, parse_json};
use crate::types::{
    AncestorChainResult, BARRIER_BUFFER_ID, BudgetExceeded, BudgetSubject, CloseBuffer,
    ConcealSpan, ConcealSpans, DocumentSymbol, DocumentSymbolsResult, EditDelta, FoldRange,
    FoldRanges, GrammarLoaded, HighlightLineSpans, HighlightNames, IndentResult, InjectionRange,
    InjectionRanges, LanguageAtResponse, LineSpanRecord, LogLevel, LogMessage,
    MAX_NODE_TYPE_NAME_BYTES, MatchItemResult, NodeInfo, NodeInfoPayload, OP_CLOSE_BUFFER,
    OP_EDIT_BUFFER, OP_FOLD_RANGES, OP_LOAD_GRAMMAR, OP_PARSE_BUFFER, OP_PREPARE_LANGUAGE,
    OP_QUERY_LANGUAGE_AT, OP_REQUEST_ANCESTOR_CHAIN, OP_REQUEST_DOCUMENT_SYMBOLS,
    OP_REQUEST_INDENT, OP_REQUEST_MATCH_ITEM, OP_REQUEST_STRUCTURAL_NAV, OP_REQUEST_TEXTOBJECT,
    OP_REQUEST_TEXTOBJECT_TARGET, OP_SET_BUDGET, OP_SET_FOLD_QUERY, OP_SET_HIGHLIGHT_QUERY,
    OP_SET_INDENT_QUERY, OP_SET_INJECTION_QUERY, OP_SET_LANGUAGE, OP_SET_TAGS_QUERY,
    OP_SET_TEXTOBJECT_QUERY, ParseBuffer, ParseComplete, ParserCommand, ParserCommandRef,
    ParserEvent, Position, QueryLanguageAt, RequestReparse, SetBudget, SetLanguage, SymbolKind,
    TextRange, TextobjectResult, TextobjectTargetResult,
};

const BEAM_TO_PARSER_JSON: &str =
    include_str!("../../../test/fixtures/protocol_golden/beam_to_parser.json");
const PARSER_TO_BEAM_JSON: &str =
    include_str!("../../../test/fixtures/protocol_golden/parser_to_beam.json");
const PARSER_ANCESTOR_CHAIN_JSON: &str =
    include_str!("../../../test/fixtures/protocol_golden/parser_ancestor_chain.json");

impl Json {
    fn as_i64(&self) -> Option<i64> {
        match self {
            Json::Number(text) => text.parse().ok(),
            _ => None,
        }
    }

    fn req_u32(&self, key: &str) -> u32 {
        let v = self
            .get(key)
            .and_then(Json::as_u64)
            .unwrap_or_else(|| panic!("missing u32 field {key} in {self:?}"));
        u32::try_from(v).unwrap_or_else(|_| panic!("out-of-range u32 {key}={v}"))
    }

    fn req_u16(&self, key: &str) -> u16 {
        let v = self
            .get(key)
            .and_then(Json::as_u64)
            .unwrap_or_else(|| panic!("missing u16 field {key} in {self:?}"));
        u16::try_from(v).unwrap_or_else(|_| panic!("out-of-range u16 {key}={v}"))
    }

    fn req_u8(&self, key: &str) -> u8 {
        let v = self
            .get(key)
            .and_then(Json::as_u64)
            .unwrap_or_else(|| panic!("missing u8 field {key} in {self:?}"));
        u8::try_from(v).unwrap_or_else(|_| panic!("out-of-range u8 {key}={v}"))
    }

    fn req_i32(&self, key: &str) -> i32 {
        let v = self
            .get(key)
            .and_then(Json::as_i64)
            .unwrap_or_else(|| panic!("missing i32 field {key} in {self:?}"));
        i32::try_from(v).unwrap_or_else(|_| panic!("out-of-range i32 {key}={v}"))
    }

    fn req_bytes(&self, key: &str) -> Vec<u8> {
        self.get(key)
            .and_then(Json::as_str)
            .unwrap_or_else(|| panic!("missing string field {key} in {self:?}"))
            .as_bytes()
            .to_vec()
    }
}

// ── Golden fixture assertions (all 75 beam_to_parser + all 52 parser_to_beam) ──

fn expected_command_matches(cmd: &ParserCommand, expected: &Json) {
    match cmd {
        ParserCommand::SetLanguage(c) => {
            assert_eq!(c.buffer_id, expected.req_u32("BufferID"));
            assert_eq!(c.name, expected.req_bytes("Name"));
        }
        ParserCommand::ParseBuffer(c) => {
            assert_eq!(c.buffer_id, expected.req_u32("BufferID"));
            assert_eq!(c.version, expected.req_u32("Version"));
            assert_eq!(c.source, expected.req_bytes("Source"));
        }
        ParserCommand::SetHighlightQuery(c) => {
            assert_eq!(c.buffer_id, expected.req_u32("BufferID"));
            assert_eq!(c.query, expected.req_bytes("Query"));
        }
        ParserCommand::LoadGrammar(c) => {
            assert_eq!(c.name, expected.req_bytes("Name"));
            assert_eq!(c.path, expected.req_bytes("Path"));
        }
        ParserCommand::SetInjectionQuery(c) => {
            assert_eq!(c.buffer_id, expected.req_u32("BufferID"));
            assert_eq!(c.query, expected.req_bytes("Query"));
        }
        ParserCommand::QueryLanguageAt(c) => {
            assert_eq!(c.buffer_id, expected.req_u32("BufferID"));
            assert_eq!(c.request_id, expected.req_u32("RequestID"));
            assert_eq!(c.byte_offset, expected.req_u32("ByteOffset"));
        }
        ParserCommand::EditBuffer(c) => {
            assert_eq!(c.buffer_id, expected.req_u32("BufferID"));
            assert_eq!(c.version, expected.req_u32("Version"));
            let want_edits = expected.get("Edits").and_then(Json::as_array).unwrap();
            assert_eq!(c.edits.len(), want_edits.len());
            for (got, want) in c.edits.iter().zip(want_edits) {
                assert_eq!(got.start_byte, want.req_u32("StartByte"));
                assert_eq!(got.old_end_byte, want.req_u32("OldEndByte"));
                assert_eq!(got.new_end_byte, want.req_u32("NewEndByte"));
                assert_eq!(got.start_row, want.req_u32("StartRow"));
                assert_eq!(got.start_col, want.req_u32("StartCol"));
                assert_eq!(got.old_end_row, want.req_u32("OldEndRow"));
                assert_eq!(got.old_end_col, want.req_u32("OldEndCol"));
                assert_eq!(got.new_end_row, want.req_u32("NewEndRow"));
                assert_eq!(got.new_end_col, want.req_u32("NewEndCol"));
                assert_eq!(got.text, want.req_bytes("Text"));
            }
        }
        ParserCommand::SetFoldQuery(c) => {
            assert_eq!(c.buffer_id, expected.req_u32("BufferID"));
            assert_eq!(c.query, expected.req_bytes("Query"));
        }
        ParserCommand::SetIndentQuery(c) => {
            assert_eq!(c.buffer_id, expected.req_u32("BufferID"));
            assert_eq!(c.query, expected.req_bytes("Query"));
        }
        ParserCommand::RequestIndent(c) => {
            assert_eq!(c.buffer_id, expected.req_u32("BufferID"));
            assert_eq!(c.request_id, expected.req_u32("RequestID"));
            assert_eq!(c.line, expected.req_u32("Line"));
        }
        ParserCommand::SetTextobjectQuery(c) => {
            assert_eq!(c.buffer_id, expected.req_u32("BufferID"));
            assert_eq!(c.query, expected.req_bytes("Query"));
        }
        ParserCommand::RequestTextobject(c) => {
            assert_eq!(c.buffer_id, expected.req_u32("BufferID"));
            assert_eq!(c.request_id, expected.req_u32("RequestID"));
            assert_eq!(c.row, expected.req_u32("Row"));
            assert_eq!(c.col, expected.req_u32("Col"));
            assert_eq!(c.capture_name, expected.req_bytes("CaptureName"));
        }
        ParserCommand::CloseBuffer(c) => {
            assert_eq!(c.buffer_id, expected.req_u32("BufferID"));
        }
        ParserCommand::RequestMatchItem(c) => {
            assert_eq!(c.buffer_id, expected.req_u32("BufferID"));
            assert_eq!(c.request_id, expected.req_u32("RequestID"));
            assert_eq!(c.row, expected.req_u32("Row"));
            assert_eq!(c.col, expected.req_u32("Col"));
        }
        ParserCommand::RequestStructuralNav(c) => {
            assert_eq!(c.buffer_id, expected.req_u32("BufferID"));
            assert_eq!(c.request_id, expected.req_u32("RequestID"));
            assert_eq!(c.row, expected.req_u32("Row"));
            assert_eq!(c.col, expected.req_u32("Col"));
            assert_eq!(c.action.to_wire(), expected.req_u8("Action"));
        }
        ParserCommand::SetTagsQuery(c) => {
            assert_eq!(c.buffer_id, expected.req_u32("BufferID"));
            assert_eq!(c.query, expected.req_bytes("Query"));
        }
        ParserCommand::RequestTextobjectTarget(c) => {
            assert_eq!(c.buffer_id, expected.req_u32("BufferID"));
            assert_eq!(c.request_id, expected.req_u32("RequestID"));
            assert_eq!(c.row, expected.req_u32("Row"));
            assert_eq!(c.col, expected.req_u32("Col"));
            assert_eq!(c.kind.to_wire(), expected.req_u8("Kind"));
            assert_eq!(c.direction.to_wire(), expected.req_u8("Direction"));
            assert_eq!(c.count, expected.req_u16("Count"));
        }
        ParserCommand::RequestDocumentSymbols(c) => {
            assert_eq!(c.buffer_id, expected.req_u32("BufferID"));
            assert_eq!(c.request_id, expected.req_u32("RequestID"));
        }
        ParserCommand::SetBudget(c) => {
            assert_eq!(c.milliseconds, expected.req_u32("Milliseconds"));
        }
        ParserCommand::PrepareLanguage(c) => {
            assert_eq!(c.name, expected.req_bytes("Name"));
        }
        ParserCommand::RequestAncestorChain(c) => {
            assert_eq!(c.buffer_id, expected.req_u32("buffer_id"));
            assert_eq!(c.request_id, expected.req_u32("request_id"));
            assert_eq!(c.row, expected.req_u32("row"));
            assert_eq!(c.col, expected.req_u32("col"));
        }
    }
}

fn event_from_fixture(message: &str, expected: &Json) -> ParserEvent {
    match message {
        "highlight_names" => ParserEvent::HighlightNames(HighlightNames {
            buffer_id: expected.req_u32("BufferID"),
            names: expected
                .get("Names")
                .and_then(Json::as_array)
                .unwrap()
                .iter()
                .map(|j| j.as_str().unwrap().as_bytes().to_vec())
                .collect(),
        }),
        "grammar_loaded" => ParserEvent::GrammarLoaded(GrammarLoaded {
            success: expected.req_u8("Success") == 1,
            name: expected.req_bytes("Name"),
        }),
        "language_at_response" => ParserEvent::LanguageAtResponse(LanguageAtResponse {
            request_id: expected.req_u32("RequestID"),
            name: expected.req_bytes("Name"),
        }),
        "injection_ranges" => ParserEvent::InjectionRanges(InjectionRanges {
            buffer_id: expected.req_u32("BufferID"),
            ranges: expected
                .get("Ranges")
                .and_then(Json::as_array)
                .unwrap()
                .iter()
                .map(|r| InjectionRange {
                    start_byte: r.req_u32("StartByte"),
                    end_byte: r.req_u32("EndByte"),
                    language: r.req_bytes("Language"),
                })
                .collect(),
        }),
        "fold_ranges" => ParserEvent::FoldRanges(FoldRanges {
            buffer_id: expected.req_u32("BufferID"),
            version: expected.req_u32("Version"),
            ranges: expected
                .get("Ranges")
                .and_then(Json::as_array)
                .unwrap()
                .iter()
                .map(|r| FoldRange {
                    start_line: r.req_u32("StartLine"),
                    end_line: r.req_u32("EndLine"),
                })
                .collect(),
        }),
        "indent_result" => ParserEvent::IndentResult(IndentResult {
            request_id: expected.req_u32("RequestID"),
            line: expected.req_u32("Line"),
            indent_level: expected.req_i32("IndentLevel"),
        }),
        "textobject_result" => {
            let found = expected.req_u8("Found");
            let range = if found == 1 {
                Some(TextRange {
                    start_row: expected.req_u32("StartRow"),
                    start_col: expected.req_u32("StartCol"),
                    end_row: expected.req_u32("EndRow"),
                    end_col: expected.req_u32("EndCol"),
                })
            } else {
                None
            };
            ParserEvent::TextobjectResult(TextobjectResult {
                request_id: expected.req_u32("RequestID"),
                range,
            })
        }
        "textobject_target_result" => {
            let found = expected.req_u8("Found");
            let position = if found == 1 {
                Some(Position {
                    row: expected.req_u32("Row"),
                    col: expected.req_u32("Col"),
                })
            } else {
                None
            };
            ParserEvent::TextobjectTargetResult(TextobjectTargetResult {
                request_id: expected.req_u32("RequestID"),
                position,
            })
        }
        "conceal_spans" => ParserEvent::ConcealSpans(ConcealSpans {
            buffer_id: expected.req_u32("BufferID"),
            version: expected.req_u32("Version"),
            spans: expected
                .get("Spans")
                .and_then(Json::as_array)
                .unwrap()
                .iter()
                .map(|s| ConcealSpan {
                    start_byte: s.req_u32("StartByte"),
                    end_byte: s.req_u32("EndByte"),
                    replacement: s.req_bytes("Replacement"),
                })
                .collect(),
        }),
        "request_reparse" => ParserEvent::RequestReparse(RequestReparse {
            buffer_id: expected.req_u32("BufferID"),
        }),
        "match_item_result" => {
            let found = expected.req_u8("Found");
            let position = if found == 1 {
                Some(Position {
                    row: expected.req_u32("Row"),
                    col: expected.req_u32("Col"),
                })
            } else {
                None
            };
            ParserEvent::MatchItemResult(MatchItemResult {
                request_id: expected.req_u32("RequestID"),
                position,
            })
        }
        "node_info" => {
            let found = expected.req_u8("Found");
            let info = if found == 1 {
                Some(NodeInfoPayload {
                    start_row: expected.req_u32("StartRow"),
                    start_col: expected.req_u32("StartCol"),
                    end_row: expected.req_u32("EndRow"),
                    end_col: expected.req_u32("EndCol"),
                    type_name: expected.req_bytes("TypeName"),
                })
            } else {
                None
            };
            ParserEvent::NodeInfo(NodeInfo {
                request_id: expected.req_u32("RequestID"),
                info,
            })
        }
        "document_symbols_result" => ParserEvent::DocumentSymbolsResult(DocumentSymbolsResult {
            request_id: expected.req_u32("RequestID"),
            symbols: expected
                .get("Symbols")
                .and_then(Json::as_array)
                .unwrap()
                .iter()
                .map(|s| DocumentSymbol {
                    kind: SymbolKind::from_wire(s.req_u8("Kind")).unwrap(),
                    name: s.req_bytes("Name"),
                    start_row: s.req_u32("StartRow"),
                    start_col: s.req_u32("StartCol"),
                    end_row: s.req_u32("EndRow"),
                    end_col: s.req_u32("EndCol"),
                })
                .collect(),
        }),
        "parse_complete" => ParserEvent::ParseComplete(ParseComplete {
            buffer_id: expected.req_u32("BufferID"),
            version: expected.req_u32("Version"),
        }),
        "highlight_line_spans" => ParserEvent::HighlightLineSpans(HighlightLineSpans {
            buffer_id: expected.req_u32("BufferID"),
            version: expected.req_u32("Version"),
            lines: expected
                .get("Lines")
                .and_then(Json::as_array)
                .unwrap()
                .iter()
                .map(|line| {
                    line.as_array()
                        .unwrap()
                        .iter()
                        .map(|r| LineSpanRecord {
                            start_col: r.req_u32("StartCol"),
                            end_col: r.req_u32("EndCol"),
                            width: r.req_u32("Width"),
                            capture_id: r.req_u16("CaptureID"),
                            pattern_index: r.req_u16("PatternIndex"),
                            layer: r.req_u16("Layer"),
                            flags: r.req_u8("Flags"),
                        })
                        .collect()
                })
                .collect(),
        }),
        "budget_exceeded" => ParserEvent::BudgetExceeded(BudgetExceeded {
            subject: BudgetSubject::from_wire(expected.req_u8("Subject")).unwrap(),
            buffer_id: expected.req_u32("BufferID"),
            id: expected.req_u32("ID"),
        }),
        "log_message" => ParserEvent::LogMessage(LogMessage {
            level: LogLevel::from_wire(expected.req_u8("Level")).unwrap(),
            msg: expected.req_bytes("Msg"),
        }),
        other => panic!("unexpected parser_to_beam message {other}"),
    }
}

fn retired_structural_nav_fixture(opcode: u8, expected: &Json) -> bool {
    opcode == OP_REQUEST_STRUCTURAL_NAV && expected.req_u8("Action") >= 16
}

#[test]
fn decodes_ancestor_chain_request_fixtures() {
    let root = parse_json(PARSER_ANCESTOR_CHAIN_JSON).unwrap();
    let fixtures = root
        .get("request_ancestor_chain")
        .unwrap()
        .as_array()
        .unwrap();
    for fixture in fixtures {
        let name = fixture.get("name").and_then(Json::as_str).unwrap();
        let payload =
            base64_decode(fixture.get("payload").and_then(Json::as_str).unwrap()).unwrap();
        let expected = fixture.get("expected").unwrap();

        if expected.get("invalid") == Some(&Json::Bool(true)) {
            let err = decode_command(&payload).expect_err(name);
            assert_eq!(err.opcode, Some(OP_REQUEST_ANCESTOR_CHAIN), "{name}");
            assert_eq!(err.kind, ErrorKind::UnexpectedEnd, "{name}");
            assert_eq!(decode_command_ref(&payload), Err(err), "{name}");
            assert!(split_commands(&payload).is_err(), "{name}");
            continue;
        }

        let spans = split_commands(&payload).expect(name);
        assert_eq!(spans.len(), 1, "{name}");
        assert_eq!(spans[0].opcode, 0x47, "{name}");
        assert_eq!(spans[0].end, payload.len(), "{name}");
        let cmd = decode_command(&payload).expect(name);
        let ParserCommand::RequestAncestorChain(req) = cmd else {
            panic!("{name}: expected ancestor chain command, got {cmd:?}");
        };
        expected_command_matches(&cmd, expected);
        assert_eq!(
            decode_command_ref(&payload),
            Ok(ParserCommandRef::RequestAncestorChain(req)),
            "{name}"
        );
    }
}

#[test]
fn encodes_ancestor_chain_result_fixtures() {
    let root = parse_json(PARSER_ANCESTOR_CHAIN_JSON).unwrap();
    let fixtures = root
        .get("ancestor_chain_result")
        .unwrap()
        .as_array()
        .unwrap();
    let mut out = Vec::new();
    for fixture in fixtures {
        let name = fixture.get("name").and_then(Json::as_str).unwrap();
        let expected = fixture.get("expected").unwrap();
        // Malformed results are decoder fixtures for the BEAM, not encoder inputs.
        if expected.get("invalid") == Some(&Json::Bool(true)) {
            continue;
        }
        let payload =
            base64_decode(fixture.get("payload").and_then(Json::as_str).unwrap()).unwrap();
        let ranges = match expected.get("ranges").unwrap() {
            Json::Null => None,
            Json::Array(records) => Some(
                records
                    .iter()
                    .map(|record| {
                        let fields = record.as_array().unwrap();
                        let [start_row, start_col, end_row, end_col] = fields else {
                            panic!("{name}: expected four coordinates");
                        };
                        let u32_field =
                            |field: &Json| u32::try_from(field.as_u64().unwrap()).unwrap();
                        TextRange {
                            start_row: u32_field(start_row),
                            start_col: u32_field(start_col),
                            end_row: u32_field(end_row),
                            end_col: u32_field(end_col),
                        }
                    })
                    .collect(),
            ),
            _ => panic!("{name}: expected a range list or null"),
        };
        let event = ParserEvent::AncestorChainResult(AncestorChainResult {
            request_id: expected.req_u32("request_id"),
            ranges,
        });
        assert_eq!(encoded_event_len(&event), Ok(payload.len()), "{name}");
        assert_eq!(encode_event(&event).expect(name), payload, "{name}");
        out.clear();
        encode_event_into(&event, &mut out).expect(name);
        assert_eq!(out, payload, "{name}");
    }
}

#[test]
fn checks_all_75_beam_to_parser_golden_fixtures() {
    let root = parse_json(BEAM_TO_PARSER_JSON).unwrap();
    let fixtures = root.as_array().unwrap();
    assert_eq!(fixtures.len(), 75);

    let mut seen_opcodes = Vec::new();
    for fixture in fixtures {
        let name = fixture.get("name").and_then(Json::as_str).unwrap();
        let opcode = fixture.req_u8("opcode");
        let payload = base64_decode(fixture.get("payload").and_then(Json::as_str).unwrap())
            .unwrap_or_else(|e| panic!("{name}: bad base64: {e}"));
        let expected = fixture.get("expected").unwrap();

        let spans = split_commands(&payload)
            .unwrap_or_else(|e| panic!("{name}: split_commands failed: {e:?}"));
        assert_eq!(spans.len(), 1, "{name}: expected 1 command span");
        assert_eq!(spans[0].opcode, opcode, "{name}: span opcode mismatch");
        assert_eq!(spans[0].end, payload.len(), "{name}: span end mismatch");

        if retired_structural_nav_fixture(opcode, expected) {
            let err = DecodeError {
                opcode: Some(opcode),
                offset: 17,
                kind: ErrorKind::UnknownEnumValue,
            };
            assert_eq!(decode_command(&payload), Err(err), "{name}");
            assert_eq!(decode_command_ref(&payload), Err(err), "{name}");
            continue;
        }

        let cmd = decode_command(&payload)
            .unwrap_or_else(|e| panic!("{name}: decode_command failed: {e:?}"));
        assert_eq!(cmd.opcode(), opcode, "{name}: decoded opcode mismatch");
        expected_command_matches(&cmd, expected);

        let cmd_ref = decode_command_ref(&payload)
            .unwrap_or_else(|e| panic!("{name}: decode_command_ref failed: {e:?}"));
        assert_eq!(cmd_ref.opcode(), opcode, "{name}: ref opcode mismatch");
        if let (ParserCommandRef::EditBuffer(ref_eb), ParserCommand::EditBuffer(owned_eb)) =
            (cmd_ref, &cmd)
        {
            assert_eq!(ref_eb.edits.len(), owned_eb.edits.len());
            assert_eq!(ref_eb.edits.is_empty(), owned_eb.edits.is_empty());
            let mut iter = ref_eb.edits.iter();
            assert_eq!(iter.len(), owned_eb.edits.len());
            for want in &owned_eb.edits {
                let got = iter.next().expect("missing EditDeltaRef element");
                assert_eq!(&got.to_owned(), want, "{name}: EditDeltaIter mismatch");
            }
            assert!(iter.next().is_none(), "{name}: extra EditDeltaIter item");
        }
        assert_eq!(
            cmd_ref.to_owned(),
            cmd,
            "{name}: ref decoder disagreed with owned decoder"
        );
        let pkt_ref = decode_packet_ref(&payload)
            .unwrap_or_else(|e| panic!("{name}: decode_packet_ref failed: {e:?}"));
        assert_eq!(pkt_ref.len(), 1);
        assert_eq!(pkt_ref[0].to_owned(), cmd);

        if !seen_opcodes.contains(&opcode) {
            seen_opcodes.push(opcode);
        }
    }

    let all_command_opcodes = [
        OP_SET_LANGUAGE,
        OP_PARSE_BUFFER,
        OP_SET_HIGHLIGHT_QUERY,
        OP_LOAD_GRAMMAR,
        OP_SET_INJECTION_QUERY,
        OP_QUERY_LANGUAGE_AT,
        OP_EDIT_BUFFER,
        OP_SET_FOLD_QUERY,
        OP_SET_INDENT_QUERY,
        OP_REQUEST_INDENT,
        OP_SET_TEXTOBJECT_QUERY,
        OP_REQUEST_TEXTOBJECT,
        OP_CLOSE_BUFFER,
        OP_REQUEST_MATCH_ITEM,
        OP_REQUEST_STRUCTURAL_NAV,
        OP_SET_TAGS_QUERY,
        OP_REQUEST_TEXTOBJECT_TARGET,
        OP_REQUEST_DOCUMENT_SYMBOLS,
        OP_SET_BUDGET,
        OP_PREPARE_LANGUAGE,
    ];
    for op in all_command_opcodes {
        assert!(
            seen_opcodes.contains(&op),
            "missing beam_to_parser fixture coverage for opcode 0x{op:02X}"
        );
    }
}

#[test]
fn encodes_all_52_parser_to_beam_golden_fixtures() {
    let root = parse_json(PARSER_TO_BEAM_JSON).unwrap();
    let fixtures = root.as_array().unwrap();
    assert_eq!(fixtures.len(), 52);

    let mut seen_opcodes = Vec::new();
    let mut reused_buf = Vec::new();
    for fixture in fixtures {
        let name = fixture.get("name").and_then(Json::as_str).unwrap();
        let message = fixture.get("message").and_then(Json::as_str).unwrap();
        let opcode = fixture.req_u8("opcode");
        let want_bytes = base64_decode(fixture.get("payload").and_then(Json::as_str).unwrap())
            .unwrap_or_else(|e| panic!("{name}: bad base64: {e}"));
        let expected = fixture.get("expected").unwrap();

        let event = event_from_fixture(message, expected);
        assert_eq!(event.opcode(), opcode, "{name}: opcode mismatch");

        let got_bytes =
            encode_event(&event).unwrap_or_else(|e| panic!("{name}: encode_event failed: {e:?}"));
        assert_eq!(
            got_bytes, want_bytes,
            "{name}: encoded bytes do not match golden fixture"
        );

        reused_buf.clear();
        encode_event_into(&event, &mut reused_buf)
            .unwrap_or_else(|e| panic!("{name}: encode_event_into failed: {e:?}"));
        assert_eq!(
            reused_buf, want_bytes,
            "{name}: encode_event_into bytes do not match golden fixture"
        );

        match &event {
            ParserEvent::ParseComplete(ev) => {
                assert_eq!(&encode_parse_complete_fixed(ev)[..], want_bytes.as_slice());
            }
            ParserEvent::RequestReparse(ev) => {
                assert_eq!(&encode_request_reparse_fixed(ev)[..], want_bytes.as_slice());
            }
            ParserEvent::BudgetExceeded(ev) => {
                assert_eq!(&encode_budget_exceeded_fixed(ev)[..], want_bytes.as_slice());
            }
            ParserEvent::IndentResult(ev) => {
                assert_eq!(&encode_indent_result_fixed(ev)[..], want_bytes.as_slice());
            }
            ParserEvent::MatchItemResult(ev) => {
                let (buf, len) = encode_match_item_result_fixed(ev);
                assert_eq!(&buf[..len], want_bytes.as_slice());
            }
            ParserEvent::TextobjectResult(ev) => {
                let (buf, len) = encode_textobject_result_fixed(ev);
                assert_eq!(&buf[..len], want_bytes.as_slice());
            }
            ParserEvent::TextobjectTargetResult(ev) => {
                let (buf, len) = encode_textobject_target_result_fixed(ev);
                assert_eq!(&buf[..len], want_bytes.as_slice());
            }
            _ => {}
        }

        if !seen_opcodes.contains(&opcode) {
            seen_opcodes.push(opcode);
        }
    }

    assert_eq!(seen_opcodes.len(), 17);
}

// ── Adversarial decoding, framing, and encoding bounds tests ──

#[test]
fn rejects_every_truncated_prefix_and_trailing_byte_across_all_golden_commands() {
    let root = parse_json(BEAM_TO_PARSER_JSON).unwrap();
    let fixtures = root.as_array().unwrap();

    for fixture in fixtures {
        let name = fixture.get("name").and_then(Json::as_str).unwrap();
        let payload =
            base64_decode(fixture.get("payload").and_then(Json::as_str).unwrap()).unwrap();

        assert_eq!(split_commands(&[]), Ok(Vec::new()));

        for cut in 0..payload.len() {
            let err = decode_command(&payload[..cut]).unwrap_err();
            let err_ref = decode_command_ref(&payload[..cut]).unwrap_err();
            assert_eq!(err_ref, err, "{name} ref error mismatch at {cut}");
            assert!(
                matches!(
                    err.kind,
                    ErrorKind::UnexpectedEnd | ErrorKind::CountExceedsWindow
                ),
                "{name} cut at {cut} returned {err:?}"
            );
            if cut > 0 {
                assert!(
                    split_commands(&payload[..cut]).is_err(),
                    "{name} cut at {cut} should fail split_commands"
                );
            }
        }

        let mut extended = payload.clone();
        extended.push(0xAA);
        let err = decode_command(&extended).unwrap_err();
        let err_ref = decode_command_ref(&extended).unwrap_err();
        assert_eq!(err_ref, err, "{name} ref trailing byte mismatch");
        let expected =
            if retired_structural_nav_fixture(payload[0], fixture.get("expected").unwrap()) {
                DecodeError {
                    opcode: Some(OP_REQUEST_STRUCTURAL_NAV),
                    offset: 17,
                    kind: ErrorKind::UnknownEnumValue,
                }
            } else {
                DecodeError {
                    opcode: Some(payload[0]),
                    offset: payload.len(),
                    kind: ErrorKind::TrailingBytes,
                }
            };
        assert_eq!(err, expected, "{name} trailing byte");
    }
}

#[test]
fn rejects_unknown_opcodes_and_closed_enum_variants() {
    assert_eq!(
        decode_command(&[]),
        Err(DecodeError {
            opcode: None,
            offset: 0,
            kind: ErrorKind::UnexpectedEnd,
        })
    );
    for op in [0x00u8, 0x10, 0x1F, 0x27, 0x30, 0xFF] {
        assert_eq!(
            decode_command(&[op]),
            Err(DecodeError {
                opcode: Some(op),
                offset: 0,
                kind: ErrorKind::UnknownOpcode,
            })
        );
    }

    // request_structural_nav: only the four movement actions are valid.
    for bad_action in 4u8..=u8::MAX {
        let mut buf = vec![OP_REQUEST_STRUCTURAL_NAV];
        buf.extend_from_slice(&[0, 0, 0, 1]); // buffer_id
        buf.extend_from_slice(&[0, 0, 0, 2]); // request_id
        buf.extend_from_slice(&[0, 0, 0, 3]); // row
        buf.extend_from_slice(&[0, 0, 0, 4]); // col
        buf.push(bad_action);
        let error = DecodeError {
            opcode: Some(OP_REQUEST_STRUCTURAL_NAV),
            offset: 17,
            kind: ErrorKind::UnknownEnumValue,
        };
        assert_eq!(decode_command(&buf), Err(error));
        assert_eq!(decode_command_ref(&buf), Err(error));
    }

    // request_textobject_target: kind >= 6 or direction >= 2 are invalid.
    let mut bad_kind = vec![OP_REQUEST_TEXTOBJECT_TARGET];
    bad_kind.extend_from_slice(&[0; 16]); // buffer_id, request_id, row, col
    bad_kind.push(6); // unknown kind
    bad_kind.push(0); // next
    bad_kind.extend_from_slice(&[0, 1]); // count
    assert_eq!(
        decode_command(&bad_kind),
        Err(DecodeError {
            opcode: Some(OP_REQUEST_TEXTOBJECT_TARGET),
            offset: 17,
            kind: ErrorKind::UnknownEnumValue,
        })
    );

    let mut bad_dir = vec![OP_REQUEST_TEXTOBJECT_TARGET];
    bad_dir.extend_from_slice(&[0; 16]);
    bad_dir.push(0); // function
    bad_dir.push(2); // unknown direction
    bad_dir.extend_from_slice(&[0, 1]);
    assert_eq!(
        decode_command(&bad_dir),
        Err(DecodeError {
            opcode: Some(OP_REQUEST_TEXTOBJECT_TARGET),
            offset: 18,
            kind: ErrorKind::UnknownEnumValue,
        })
    );
}

#[test]
fn rejects_oversized_counts_and_lengths_before_allocation() {
    // edit_buffer with edit_count = u16::MAX (65535) and only 2 bytes remaining.
    let mut payload = vec![OP_EDIT_BUFFER];
    payload.extend_from_slice(&[0, 0, 0, 1]); // buffer_id
    payload.extend_from_slice(&[0, 0, 0, 2]); // version
    payload.extend_from_slice(&u16::MAX.to_be_bytes()); // edit_count
    payload.extend_from_slice(&[0, 0]);
    assert_eq!(
        decode_command(&payload),
        Err(DecodeError {
            opcode: Some(OP_EDIT_BUFFER),
            offset: 11,
            kind: ErrorKind::CountExceedsWindow,
        })
    );
    assert_eq!(
        split_commands(&payload),
        Err(DecodeError {
            opcode: Some(OP_EDIT_BUFFER),
            offset: 11,
            kind: ErrorKind::CountExceedsWindow,
        })
    );

    // parse_buffer with source_len = u32::MAX and 1 trailing byte.
    let mut parse_payload = vec![OP_PARSE_BUFFER];
    parse_payload.extend_from_slice(&[0, 0, 0, 1]); // buffer_id
    parse_payload.extend_from_slice(&[0, 0, 0, 1]); // version
    parse_payload.extend_from_slice(&u32::MAX.to_be_bytes()); // source_len
    parse_payload.push(b'x');
    assert_eq!(
        decode_command(&parse_payload),
        Err(DecodeError {
            opcode: Some(OP_PARSE_BUFFER),
            offset: 13,
            kind: ErrorKind::UnexpectedEnd,
        })
    );

    // set_language with name_len = u16::MAX and empty name.
    let mut lang_payload = vec![OP_SET_LANGUAGE];
    lang_payload.extend_from_slice(&[0, 0, 0, 1]);
    lang_payload.extend_from_slice(&u16::MAX.to_be_bytes());
    assert_eq!(
        decode_command(&lang_payload),
        Err(DecodeError {
            opcode: Some(OP_SET_LANGUAGE),
            offset: 7,
            kind: ErrorKind::UnexpectedEnd,
        })
    );
}

#[test]
fn packet4_framing_bounds_and_batch_decoding() {
    // Length prefix exceeding MAX_PACKET_BYTES is rejected before reading body.
    let mut oversized = ((MAX_PACKET_BYTES + 1) as u32).to_be_bytes().to_vec();
    oversized.push(OP_CLOSE_BUFFER);
    assert_eq!(
        next_packet(&oversized, 0),
        Err(DecodeError {
            opcode: Some(OP_CLOSE_BUFFER),
            offset: 0,
            kind: ErrorKind::PacketTooLarge,
        })
    );

    // Exactly MAX_PACKET_BYTES fails with UnexpectedEnd when stream is shorter.
    let at_limit = (MAX_PACKET_BYTES as u32).to_be_bytes().to_vec();
    assert_eq!(
        next_packet(&at_limit, 0),
        Err(DecodeError {
            opcode: None,
            offset: 4,
            kind: ErrorKind::UnexpectedEnd,
        })
    );

    // Build a batched packet: set_budget(50) + set_language(1, "elixir") + parse_buffer(1, 1, "ok") + barrier.
    let mut batch = Vec::new();
    batch.push(OP_SET_BUDGET);
    batch.extend_from_slice(&50u32.to_be_bytes());
    batch.push(OP_SET_LANGUAGE);
    batch.extend_from_slice(&1u32.to_be_bytes());
    batch.extend_from_slice(&6u16.to_be_bytes());
    batch.extend_from_slice(b"elixir");
    batch.push(OP_PARSE_BUFFER);
    batch.extend_from_slice(&1u32.to_be_bytes());
    batch.extend_from_slice(&1u32.to_be_bytes());
    batch.extend_from_slice(&2u32.to_be_bytes());
    batch.extend_from_slice(b"ok");
    batch.push(OP_QUERY_LANGUAGE_AT);
    batch.extend_from_slice(&BARRIER_BUFFER_ID.to_be_bytes());
    batch.extend_from_slice(&99u32.to_be_bytes());
    batch.extend_from_slice(&0u32.to_be_bytes());

    let packet1 = encode_packet(&batch).unwrap();
    let packet2 = encode_packet(&[OP_CLOSE_BUFFER, 0, 0, 0, 1]).unwrap();
    let mut stream = Vec::new();
    stream.extend_from_slice(&packet1);
    stream.extend_from_slice(&packet2);

    let pkt_spans = split_packets(&stream).unwrap();
    assert_eq!(pkt_spans.len(), 2);

    let cmds = decode_packet(&stream[pkt_spans[0].start..pkt_spans[0].end]).unwrap();
    assert_eq!(
        cmds,
        vec![
            ParserCommand::SetBudget(SetBudget { milliseconds: 50 }),
            ParserCommand::SetLanguage(SetLanguage {
                buffer_id: 1,
                name: b"elixir".to_vec(),
            }),
            ParserCommand::ParseBuffer(ParseBuffer {
                buffer_id: 1,
                version: 1,
                source: b"ok".to_vec(),
            }),
            ParserCommand::QueryLanguageAt(QueryLanguageAt {
                buffer_id: BARRIER_BUFFER_ID,
                request_id: 99,
                byte_offset: 0,
            }),
        ]
    );
    let cmds2 = decode_packet(&stream[pkt_spans[1].start..pkt_spans[1].end]).unwrap();
    assert_eq!(
        cmds2,
        vec![ParserCommand::CloseBuffer(CloseBuffer { buffer_id: 1 })]
    );
}

#[test]
fn encode_rejects_oversized_node_type_name() {
    let too_long = NodeInfo {
        request_id: 1,
        info: Some(NodeInfoPayload {
            start_row: 0,
            start_col: 0,
            end_row: 0,
            end_col: 1,
            type_name: vec![b'a'; MAX_NODE_TYPE_NAME_BYTES + 1],
        }),
    };
    let err = encode_event(&ParserEvent::NodeInfo(too_long)).unwrap_err();
    assert_eq!(err.kind, EncodeErrorKind::TooLarge);
}

#[test]
fn validate_edit_deltas_rejects_resulting_length_overflow() {
    assert_eq!(
        validate_edit_deltas(
            usize::MAX,
            &[EditDelta {
                start_byte: 0,
                old_end_byte: 0,
                new_end_byte: 1,
                start_row: 0,
                start_col: 0,
                old_end_row: 0,
                old_end_col: 0,
                new_end_row: 0,
                new_end_col: 1,
                text: vec![b'a'],
            }]
        ),
        None
    );
}

#[test]
fn encode_fold_ranges_matches_exact_bytes_across_batch_boundaries() {
    for count in [0usize, 1, 63, 64, 65, 128, 500] {
        let ranges: Vec<FoldRange> = (0..count)
            .map(|i| FoldRange {
                start_line: (i as u32) * 3 + 1,
                end_line: (i as u32) * 3 + 10,
            })
            .collect();
        let ev = ParserEvent::FoldRanges(FoldRanges {
            buffer_id: 0x1122_3344,
            version: 0x5566_7788,
            ranges: ranges.clone(),
        });

        let expected_len = 13 + count * 8;
        assert_eq!(encoded_event_len(&ev), Ok(expected_len));

        let encoded = encode_event(&ev).expect("encode_event should succeed");
        assert_eq!(encoded.len(), expected_len);

        let mut into = vec![0xAA, 0xBB];
        encode_event_into(&ev, &mut into).expect("encode_event_into should succeed");
        assert_eq!(&into[2..], encoded.as_slice());

        assert_eq!(encoded[0], OP_FOLD_RANGES);
        assert_eq!(&encoded[1..5], &0x1122_3344u32.to_be_bytes());
        assert_eq!(&encoded[5..9], &0x5566_7788u32.to_be_bytes());
        assert_eq!(&encoded[9..13], &(count as u32).to_be_bytes());
        for (i, range) in ranges.iter().enumerate() {
            let offset = 13 + i * 8;
            assert_eq!(
                &encoded[offset..offset + 4],
                &range.start_line.to_be_bytes()
            );
            assert_eq!(
                &encoded[offset + 4..offset + 8],
                &range.end_line.to_be_bytes()
            );
        }
    }
}

#[test]
fn encode_packet_and_encode_packet_into_handle_empty_and_non_empty_payloads() {
    let empty = encode_packet(&[]).expect("empty payload should frame");
    assert_eq!(empty, vec![0, 0, 0, 0]);

    let mut into = vec![0xFF];
    encode_packet_into(&[], &mut into).expect("empty payload into should frame");
    assert_eq!(into, vec![0xFF, 0, 0, 0, 0]);

    let payload = [0x3F, 0x01, 0x02, 0x03];
    let framed = encode_packet(&payload).expect("non-empty payload should frame");
    assert_eq!(framed, vec![0, 0, 0, 4, 0x3F, 0x01, 0x02, 0x03]);

    let mut into_non_empty = Vec::new();
    encode_packet_into(&payload, &mut into_non_empty).expect("non-empty payload into should frame");
    assert_eq!(into_non_empty, framed);
}
