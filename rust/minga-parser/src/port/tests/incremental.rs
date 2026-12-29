use minga_parser_core::OP_LOG_MESSAGE;
use minga_treesitter_sys::{Node, Parser, Point};

use super::*;

const BUFFER_ID: u32 = 1;
const SEEDS: u64 = 16;
const STEPS: u32 = 64;

fn parse_base(rt: &mut ParserRuntime, grammar: &str, source: &str) -> Parser {
    let frames = run_cmds(
        rt,
        &[
            ParserCommand::SetLanguage(SetLanguage {
                buffer_id: BUFFER_ID,
                name: grammar.as_bytes().to_vec(),
            }),
            ParserCommand::ParseBuffer(ParseBuffer {
                buffer_id: BUFFER_ID,
                version: 1,
                source: source.as_bytes().to_vec(),
            }),
        ],
    );
    assert_eq!(frames.last().unwrap().as_slice(), completion(1));

    let mut fresh = Parser::new();
    fresh
        .set_language(rt.hl.registered_language(grammar).unwrap())
        .unwrap();
    fresh
}

fn completion(version: u32) -> [u8; 9] {
    encode_parse_complete_fixed(&ParseComplete {
        buffer_id: BUFFER_ID,
        version,
    })
}

fn edit_buffer(version: u32, edits: Vec<EditDelta>) -> ParserCommand {
    ParserCommand::EditBuffer(EditBuffer {
        buffer_id: BUFFER_ID,
        version,
        edits,
    })
}

// Derive all coordinates from the model's text, not from parser nodes or the Port's buffer.
fn point_at(source: &str, byte: usize) -> Point {
    let prefix = &source[..byte];
    Point::new(
        prefix.bytes().filter(|&b| b == b'\n').count() as u32,
        prefix.rsplit('\n').next().unwrap().len() as u32,
    )
}

fn apply_model_edit(source: &mut String, start: usize, old_end: usize, text: &str) -> EditDelta {
    let start_point = point_at(source, start);
    let old_end_point = point_at(source, old_end);
    source.replace_range(start..old_end, text);
    let new_end = start + text.len();
    let new_end_point = point_at(source, new_end);
    EditDelta {
        start_byte: start as u32,
        old_end_byte: old_end as u32,
        new_end_byte: new_end as u32,
        start_row: start_point.row,
        start_col: start_point.column,
        old_end_row: old_end_point.row,
        old_end_col: old_end_point.column,
        new_end_row: new_end_point.row,
        new_end_col: new_end_point.column,
        text: text.as_bytes().to_vec(),
    }
}

// Fixed xorshift64 streams make failures replayable without a random crate or environment seed.
struct Random(u64);

impl Random {
    fn index(&mut self, upper: usize) -> usize {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 % upper as u64) as usize
    }
}

fn random_edit(random: &mut Random, source: &mut String) -> EditDelta {
    const INSERTIONS: &[&str] = &[
        "a",
        "42",
        "{}",
        ",",
        "\"λ界🙂\"",
        "e\u{301}",
        "\n",
        "\r\n",
        "\n  \"中\": 0,\n",
        "\t",
        "# café\n",
        "// 🦀\n",
    ];

    let operation = if source.is_empty() {
        0
    } else {
        random.index(3)
    };
    let last_start = if operation == 0 {
        source.len()
    } else {
        source.len() - 1
    };
    let start = source.floor_char_boundary(match random.index(8) {
        0 => 0,
        1 => last_start,
        _ => random.index(last_start + 1),
    });
    let old_end = if operation == 0 {
        start
    } else {
        source.ceil_char_boundary(start + 1 + random.index((source.len() - start).min(12)))
    };
    let text = if operation == 1 {
        ""
    } else {
        INSERTIONS[random.index(INSERTIONS.len())]
    };
    apply_model_edit(source, start, old_end, text)
}

fn assert_same_tree(actual: Node<'_>, expected: Node<'_>, context: (&str, u64, u32)) {
    // Include every child, not just named nodes (an S-expression omits anonymous tokens).
    // Tree identity and change flags describe reuse history and are not part of the shape.
    let shape = |node: Node<'_>| {
        (
            node.symbol(),
            node.grammar_symbol(),
            node.is_named(),
            node.is_missing(),
            node.is_extra(),
            node.is_error(),
            node.has_error(),
            node.child_count(),
        )
    };
    assert_eq!(
        shape(actual),
        shape(expected),
        "{context:?}: {actual:?} vs {expected:?}"
    );
    assert_eq!(
        actual.range(),
        expected.range(),
        "{context:?}: {expected:?}"
    );
    for i in 0..expected.child_count() {
        assert_eq!(
            actual.field_name_for_child(i),
            expected.field_name_for_child(i),
            "{context:?}: field for child {i} of {expected:?}",
        );
        assert_same_tree(
            actual.child(i).unwrap(),
            expected.child(i).unwrap(),
            context,
        );
    }
}

fn assert_matches_fresh(
    rt: &ParserRuntime,
    fresh: &mut Parser,
    source: &str,
    context: (&str, u64, u32),
) {
    let buffer = &rt.buffers[&BUFFER_ID];
    assert_eq!(buffer.source, source.as_bytes(), "{context:?}");
    let actual = buffer
        .tree
        .as_ref()
        .expect("parse must retain a usable tree");
    let expected = fresh.parse(source.as_bytes(), None).unwrap();
    assert_same_tree(actual.root_node(), expected.root_node(), context);
}

#[test]
fn port_incremental_edits_match_fresh_trees() {
    for (grammar, initial) in [
        (
            "json",
            "{\n  \"λ\": [1, true, {\"café\": \"🙂\"}],\n  \"end\": null\n}\n",
        ),
        (
            "rust",
            "fn main() {\n    // λ\n    let café = [\"界\", \"🙂\"];\n    println!(\"{café:?}\");\n}\n",
        ),
        (
            "elixir",
            "defmodule Demo do\n  # café\n  def value, do: %{message: \"λ界🙂\", values: [1, 2]}\nend\n",
        ),
    ] {
        let mut rt = ParserRuntime::new();
        for seed in 1..=SEEDS {
            let mut random = Random(seed);
            let mut source = if seed == 1 {
                String::new()
            } else {
                initial.into()
            };
            let mut fresh = parse_base(&mut rt, grammar, &source);
            for version in 2..STEPS + 2 {
                // Later deltas in a batch are expressed in the text left by preceding ones.
                let size = if version % 4 == 0 { 3 } else { 1 };
                let edits = (0..size)
                    .map(|_| random_edit(&mut random, &mut source))
                    .collect();
                let frames = run_cmds(&mut rt, &[edit_buffer(version, edits)]);
                let context = (grammar, seed, version);
                assert_eq!(
                    frames.last().unwrap().as_slice(),
                    completion(version),
                    "{context:?}"
                );
                assert_matches_fresh(&rt, &mut fresh, &source, context);
            }
        }
    }
}

#[test]
fn port_incremental_truncated_batches_leave_the_base_usable() {
    let mut rt = ParserRuntime::new();
    let initial = "{\"λ\": 42}\n";
    let mut fresh = parse_base(&mut rt, "json", initial);
    let mut source = initial.to_owned();
    let first = apply_model_edit(&mut source, 0, 0, "\n");
    let number = source.find("42").unwrap();
    let second = apply_model_edit(&mut source, number, number + 2, "[\n  \"界🙂\"\n]");
    let payload = encode_command_bytes(&edit_buffer(2, vec![first, second]));

    // Every nonempty truncated prefix must be rejected before even the first delta applies.
    for end in 1..payload.len() {
        let mut sink = RecordingSink::default();
        rt.run_packet(&payload[..end], &mut sink);
        assert_eq!(sink.frames.len(), 1, "truncated at byte {end}");
        assert_eq!(sink.frames[0][0], OP_LOG_MESSAGE, "truncated at byte {end}");
        assert_matches_fresh(&rt, &mut fresh, initial, ("truncation byte", end as u64, 2));
    }

    let mut sink = RecordingSink::default();
    rt.run_packet(&payload, &mut sink);
    assert_eq!(sink.frames.last().unwrap().as_slice(), completion(2));
    assert_matches_fresh(&rt, &mut fresh, &source, ("json", 0, 2));
}

#[test]
fn port_incremental_reversed_range_discards_a_partially_patched_base() {
    let mut rt = ParserRuntime::new();
    let mut source = "{\"λ\": 42}\n".to_owned();
    parse_base(&mut rt, "json", &source);
    let first = apply_model_edit(&mut source, 0, 0, "\n");
    let number = source.find("42").unwrap();
    let mut reversed = apply_model_edit(&mut source, number, number + 2, "0");
    std::mem::swap(&mut reversed.start_byte, &mut reversed.old_end_byte);
    std::mem::swap(&mut reversed.start_col, &mut reversed.old_end_col);
    let frames = run_cmds(&mut rt, &[edit_buffer(2, vec![first, reversed])]);

    let [log, reply] = frames.as_slice() else {
        panic!("unexpected frames for a reversed edit range: {frames:?}");
    };
    assert_eq!(log[0], OP_LOG_MESSAGE);
    assert_eq!(
        reply.as_slice(),
        encode_request_reparse_fixed(&RequestReparse {
            buffer_id: BUFFER_ID
        })
    );
    let buffer = &rt.buffers[&BUFFER_ID];
    assert!(buffer.source.is_empty());
    assert!(buffer.tree.is_none());
}
