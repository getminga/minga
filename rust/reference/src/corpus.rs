//! Replays the frames of `test/conformance/corpus` through a model beside the reference.
//!
//! The corpus is what the BEAM's real encoders wrote, with the result the BEAM's own oracle expects of a frontend (`test/conformance/corpus/README.md`). It comes in two shapes, and both are replayed:
//!
//! - A packet that is a whole transaction, from `begin_frame` to `commit_frame`. It is applied as it is. Where the step records a `transaction_result`, the status must be that result, rejections and reference misses included; where it records none, the frame must apply.
//! - A packet that is one bare window command (`gui_window_content` and its three deltas), from the transcripts written before frame transactions. It is wrapped in a transaction of its own: a keyframe with a complete theme when nothing is committed yet, and otherwise a delta on the committed frame. A wrapped resident window also gets the `gui_resident_semantics` a transaction would have carried (`wrap`). The frame must apply, unless the step says `store_rejected` or `store_present: false`, in which case it must not.
//!
//! After every step the committed rows, hidden rows, content epochs and frame identity are compared with what the step expects, where it says. Every other step kind, and every command outside a transaction, is skipped: they are input, native events and side channels the reference does not model.

use std::path::PathBuf;

use minga_wire::{Command, decode_command, split_commands};

use crate::build::{hydration, theme};
use crate::frame::{Frame, Item, Status, split_transactions};
use crate::generate::{plain_semantics, semantics_delta, spliced_semantics};
use crate::harness::{ConversationModel, FrameModel, check_conversation_step, check_step};
use crate::reference::{Decision, Pairing, Reference, decide_with};
use crate::state::{Committed, Conversation, StoreMode};

/// Step kinds whose payload is BEAM output.
const BEAM_STEP_KINDS: [&str; 3] = ["frame", "framed", "transcript_frame"];

/// What a replay covered, so a caller can tell an empty corpus from a passing one.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Report {
    pub transcripts: usize,
    /// Whole transactions replayed as the BEAM sent them.
    pub transactions: usize,
    /// Bare window commands replayed in a transaction of their own.
    pub wrapped_commands: usize,
    pub applied: usize,
    pub rejected: usize,
    pub ref_misses: usize,
    /// `gui_agent_chat`, `gui_agent_transcript`, `gui_subagent_peek` and `gui_subagent_peek_transcript` commands inside the whole transactions replayed.
    pub conversation_commands: usize,
}

/// How one frame is applied to the model and the reference and compared: `check_step`, or `check_conversation_step` when the agent conversation is compared too.
type Step<M> = fn(&mut M, &mut Reference, &Frame) -> Result<Option<Status>, String>;

/// The corpus directory, found from this crate's own location in the repository.
pub fn corpus_dir() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../test/conformance/corpus")
}

/// Replays the whole corpus through a model of type `M`, and panics with the transcript and step at the first difference.
pub fn assert_replays<M: FrameModel>() -> Report {
    match replay::<M>() {
        Ok(report) => {
            assert!(
                report.transcripts >= 40 && report.transactions >= 50,
                "expected the conformance corpus, found {report:?}"
            );
            report
        }
        Err(problem) => panic!("{problem}"),
    }
}

/// Replays the whole corpus through a model of type `M`, comparing the agent conversation with the reference's after every frame as well, and panics at the first difference.
///
/// The corpus says nothing about the conversation a frontend must hold, so the reference is the only expectation here. What the replay adds to the generated frames is real bytes: every `gui_agent_chat` and `gui_agent_transcript` the BEAM's encoders wrote for the corpus, through the wire crate's decoders. The corpus holds no `gui_subagent_peek_transcript`.
pub fn assert_replays_conversation<M: ConversationModel>() -> Report {
    match replay_conversation::<M>() {
        Ok(report) => {
            assert!(
                report.transcripts >= 40
                    && report.transactions >= 50
                    && report.conversation_commands >= 10,
                "expected the conformance corpus and its agent conversation commands, found {report:?}"
            );
            report
        }
        Err(problem) => panic!("{problem}"),
    }
}

/// Replays the whole corpus through a model of type `M`, comparing the agent conversation too.
pub fn replay_conversation<M: ConversationModel>() -> Result<Report, String> {
    replay_by::<M>(check_conversation_step::<M>)
}

/// Replays the whole corpus through a model of type `M`.
pub fn replay<M: FrameModel>() -> Result<Report, String> {
    replay_by::<M>(check_step::<M>)
}

fn replay_by<M: FrameModel>(step: Step<M>) -> Result<Report, String> {
    let root = corpus_dir();
    let mut files = Vec::new();
    let families = std::fs::read_dir(&root).map_err(|e| format!("read {}: {e}", root.display()))?;
    for family in families {
        let family = family.map_err(|e| e.to_string())?.path();
        if !family.is_dir() {
            continue;
        }
        for file in std::fs::read_dir(&family).map_err(|e| e.to_string())? {
            let file = file.map_err(|e| e.to_string())?.path();
            if file
                .extension()
                .is_some_and(|extension| extension == "json")
            {
                files.push(file);
            }
        }
    }
    files.sort();

    let mut report = Report::default();
    for file in files {
        let name = file
            .strip_prefix(&root)
            .unwrap_or(&file)
            .display()
            .to_string();
        let text = std::fs::read_to_string(&file).map_err(|e| format!("{name}: {e}"))?;
        let transcript = parse_json(&text).map_err(|e| format!("{name}: {e}"))?;
        replay_transcript::<M>(&name, &transcript, &mut report, step)?;
        report.transcripts += 1;
    }
    Ok(report)
}

fn replay_transcript<M: FrameModel>(
    name: &str,
    transcript: &Json,
    report: &mut Report,
    apply: Step<M>,
) -> Result<(), String> {
    let mut model = M::new();
    let mut reference = Reference::new();
    let steps = transcript
        .get("steps")
        .and_then(Json::as_array)
        .unwrap_or(&[]);
    for (index, step) in steps.iter().enumerate() {
        let kind = step.get("kind").and_then(Json::as_str).unwrap_or("");
        let Some(payload) = step.get("payload_base64").and_then(Json::as_str) else {
            continue;
        };
        if !BEAM_STEP_KINDS.contains(&kind) {
            continue;
        }
        let label = format!("{name} step {index}");
        // A step that starts a new frontend process starts a new model.
        if step.get("reset_frontend").and_then(Json::as_bool) == Some(true) {
            model = M::new();
            reference = Reference::new();
        }
        let bytes = base64_decode(payload).map_err(|e| format!("{label}: {e}"))?;
        let commands = decode_packet(&bytes).map_err(|e| format!("{label}: {e}"))?;
        let expect = step.get("expect");

        let mut window_id = None;
        for item in split_transactions(commands) {
            match item {
                Item::Frame(frame) => {
                    report.conversation_commands += frame
                        .commands()
                        .iter()
                        .filter(|command| is_conversation_command(command))
                        .count();
                    let status = apply(&mut model, &mut reference, &frame)
                        .map_err(|what| format!("{label}: {what}\n  {}", frame.describe()))?;
                    report.transactions += 1;
                    count(report, &status);
                    let recorded = expect.and_then(|expect| expect.get("transaction_result"));
                    check_transaction_result(&status, recorded)
                        .map_err(|what| format!("{label}: {what}\n  {}", frame.describe()))?;
                }
                Item::Outside(command) => {
                    let Some(id) = window_of(&command) else {
                        continue;
                    };
                    window_id = Some(id);
                    let frame = wrap(reference.committed(), *command);
                    let status = apply(&mut model, &mut reference, &frame)
                        .map_err(|what| format!("{label}: {what}\n  {}", frame.describe()))?;
                    report.wrapped_commands += 1;
                    count(report, &status);
                    let refused = expect.is_some_and(|expect| {
                        expect.get("store_rejected").and_then(Json::as_bool) == Some(true)
                            || expect.get("store_present").and_then(Json::as_bool) == Some(false)
                    });
                    let applied = status.as_ref().is_some_and(Status::is_applied);
                    if applied == refused {
                        return Err(format!(
                            "{label}: the corpus expects the command to be {}, the status is {status:?}\n  {}",
                            if refused { "refused" } else { "applied" },
                            frame.describe()
                        ));
                    }
                }
            }
        }
        if let Some(expect) = expect {
            check_expectations(&model.committed(), expect, window_id)
                .map_err(|what| format!("{label}: {what}"))?;
        }
    }
    Ok(())
}

fn is_conversation_command(command: &Command) -> bool {
    matches!(
        command,
        Command::GuiAgentChat(_)
            | Command::GuiAgentTranscript(_)
            | Command::GuiSubagentPeek(_)
            | Command::GuiSubagentPeekTranscript(_)
    )
}

fn count(report: &mut Report, status: &Option<Status>) {
    match status {
        Some(Status::Applied(_)) => report.applied += 1,
        Some(Status::Rejected(_)) => report.rejected += 1,
        Some(Status::RefMiss(_)) => report.ref_misses += 1,
        None => {}
    }
}

/// Decodes every command of one packet.
fn decode_packet(bytes: &[u8]) -> Result<Vec<Command>, String> {
    let spans = split_commands(bytes).map_err(|e| format!("the packet does not split: {e:?}"))?;
    let mut commands = Vec::new();
    for span in spans {
        match decode_command(bytes, span.start) {
            Ok((command, _)) => commands.push(command),
            Err(e) => return Err(format!("a command does not decode: {e:?}")),
        }
    }
    Ok(commands)
}

/// The window a bare window command is for.
fn window_of(command: &Command) -> Option<u16> {
    match command {
        Command::GuiWindowContent(content) => content.header.as_ref().map(|h| h.window_id),
        Command::GuiWindowViewportDelta(delta) => delta.header.as_ref().map(|h| h.window_id),
        Command::GuiWindowRowsDelta(delta) => delta.header.as_ref().map(|h| h.window_id),
        Command::GuiWindowOverlayDelta(delta) => Some(delta.window_id),
        _ => None,
    }
}

/// Puts one bare window command in a transaction the committed state accepts: a keyframe with a complete theme when nothing is committed, and otherwise the next delta on the committed frame.
///
/// A bare command for a wrapped resident window also gets the `gui_resident_semantics` its transaction would have carried, because the pairing of rows and semantics is a rule about transactions and these transcripts have none: a keyframe 0xA9 after a `gui_window_content`, and a delta 0xA9 with the same splices after a spliced `gui_window_rows_delta`. The semantics are plain (`generate::plain_semantics`). A command the reference refuses for another reason is left as it is.
fn wrap(committed: &Committed, command: Command) -> Frame {
    let build = |commands: Vec<Command>| match &committed.identity {
        None => Frame::committed(1, 1, 0, [vec![theme(0)], commands].concat()),
        Some(identity) => Frame::committed(
            identity.generation,
            identity.frame_seq + 1,
            identity.frame_seq,
            commands,
        ),
    };
    let alone = build(vec![command.clone()]);
    let Some(window_id) = window_of(&command) else {
        return alone;
    };
    // The frame holds one window command, so the conversation it is judged against does not matter.
    let Decision::Publish(state, _) = decide_with(
        committed,
        &Conversation::default(),
        &alone,
        Pairing::Skipped,
    ) else {
        return alone;
    };
    let Some(after) = state.window(window_id) else {
        return alone;
    };
    if after.mode != StoreMode::ResidentWrapped {
        return alone;
    }
    let semantics = match &command {
        Command::GuiWindowContent(_) => hydration(window_id, &plain_semantics(after, 1, 1)),
        Command::GuiWindowRowsDelta(delta) => {
            let splices: Vec<(u32, u32, u32)> = match &delta.row_splices {
                Some(list) => list
                    .splices
                    .iter()
                    .map(|splice| (splice.start_index, splice.delete_count, splice.entry_count))
                    .collect(),
                None => Vec::new(),
            };
            let held = committed
                .window(window_id)
                .and_then(|window| window.semantics.clone());
            match held {
                Some(held) if !splices.is_empty() => {
                    let (semantics, inserted) = spliced_semantics(&held, after, &splices, 0);
                    semantics_delta(window_id, held.revision, &semantics, &splices, &inserted)
                }
                _ => return alone,
            }
        }
        _ => return alone,
    };
    build(vec![command, semantics])
}

/// Compares a status with the `transaction_result` a step recorded. A step that recorded none expects the frame to apply.
fn check_transaction_result(
    status: &Option<Status>,
    recorded: Option<&Json>,
) -> Result<(), String> {
    let Some(recorded) = recorded.filter(|recorded| !matches!(recorded, Json::Null)) else {
        return match status {
            Some(Status::Applied(_)) => Ok(()),
            other => Err(format!(
                "the corpus records no rejection for this frame, the status is {other:?}"
            )),
        };
    };
    let field = |key: &str| recorded.get(key).and_then(Json::as_u64);
    let kind = recorded.get("kind").and_then(Json::as_str).unwrap_or("");
    let matches = match (kind, status) {
        ("applied", Some(Status::Applied(applied))) => {
            field("generation") == Some(u64::from(applied.generation))
                && field("frame_seq") == Some(u64::from(applied.frame_seq))
        }
        ("rejected", Some(Status::Rejected(rejected))) => {
            field("generation") == Some(u64::from(rejected.generation))
                && field("frame_seq") == Some(u64::from(rejected.frame_seq))
                && field("last_applied_frame_seq")
                    == Some(u64::from(rejected.last_applied_frame_seq))
                && field("reason") == Some(u64::from(rejected.reason))
                && field("disposition") == Some(u64::from(rejected.disposition))
        }
        ("window_ref_miss", Some(Status::RefMiss(miss))) => {
            field("generation") == Some(u64::from(miss.generation))
                && field("frame_seq") == Some(u64::from(miss.frame_seq))
                && field("last_applied_frame_seq") == Some(u64::from(miss.last_applied_frame_seq))
                && field("window_id") == Some(u64::from(miss.window_id))
        }
        _ => false,
    };
    if matches {
        Ok(())
    } else {
        Err(format!(
            "the corpus records {recorded:?}, the status is {status:?}"
        ))
    }
}

/// Compares the committed state with the parts of a step's `expect` the reference models.
fn check_expectations(
    committed: &Committed,
    expect: &Json,
    window_id: Option<u16>,
) -> Result<(), String> {
    if let Some(last) = expect.get("last_committed") {
        let generation = last.get("generation").and_then(Json::as_u64);
        let frame_seq = last.get("frame_seq").and_then(Json::as_u64);
        let held = committed.identity.map(|identity| {
            (
                u64::from(identity.generation),
                u64::from(identity.frame_seq),
            )
        });
        // A step that expects nothing committed records zeros.
        let wanted = match (generation, frame_seq) {
            (Some(0), Some(0)) | (None, _) | (_, None) => None,
            (Some(generation), Some(frame_seq)) => Some((generation, frame_seq)),
        };
        if held != wanted {
            return Err(format!(
                "last_committed is {held:?}, the corpus expects {wanted:?}"
            ));
        }
    }
    if let Some(Json::Object(epochs)) = expect.get("content_epochs") {
        for (id, epoch) in epochs {
            let id: u16 = id.parse().map_err(|_| format!("window id {id}"))?;
            let held = committed.window(id).map(|w| u64::from(w.content_epoch));
            if held != epoch.as_u64() {
                return Err(format!(
                    "window {id} has content epoch {held:?}, the corpus expects {epoch:?}"
                ));
            }
        }
    }
    if let Some(Json::Object(windows)) = expect.get("window_rows") {
        for (id, rows) in windows {
            let id: u16 = id.parse().map_err(|_| format!("window id {id}"))?;
            check_rows(committed, id, rows)?;
        }
    }
    let Some(window_id) = window_id else {
        return Ok(());
    };
    if let Some(rows) = expect.get("rows")
        && expect.get("store_present").and_then(Json::as_bool) != Some(false)
    {
        check_rows(committed, window_id, rows)?;
    }
    if let Some(ranges) = expect.get("hidden_ranges").and_then(Json::as_array) {
        let wanted: Vec<(u64, u64)> = ranges
            .iter()
            .map(|range| {
                (
                    range.get("start_row").and_then(Json::as_u64).unwrap_or(0),
                    range.get("row_count").and_then(Json::as_u64).unwrap_or(0),
                )
            })
            .collect();
        let held: Vec<(u64, u64)> = committed
            .window(window_id)
            .map(|window| {
                window
                    .hidden_rows
                    .iter()
                    .map(|range| (u64::from(range.start_row), u64::from(range.row_count)))
                    .collect()
            })
            .unwrap_or_default();
        if held != wanted {
            return Err(format!(
                "window {window_id} hides {held:?}, the corpus expects {wanted:?}"
            ));
        }
    }
    Ok(())
}

/// Compares a window's rows with a corpus row list: `row_id` (a decimal string), `content_hash`, `buf_line` and, where recorded, `text`.
fn check_rows(committed: &Committed, window_id: u16, rows: &Json) -> Result<(), String> {
    let Some(wanted) = rows.as_array() else {
        return Ok(());
    };
    let Some(window) = committed.window(window_id) else {
        return Err(format!(
            "window {window_id} is not retained, the corpus expects {} rows",
            wanted.len()
        ));
    };
    if window.rows.len() != wanted.len() {
        return Err(format!(
            "window {window_id} has {} rows, the corpus expects {}",
            window.rows.len(),
            wanted.len()
        ));
    }
    for (index, (row, wanted)) in window.rows.iter().zip(wanted).enumerate() {
        let row_id = wanted
            .get("row_id")
            .and_then(Json::as_str)
            .and_then(|id| id.parse::<u64>().ok());
        let same = row_id == Some(row.row_id)
            && wanted.get("content_hash").and_then(Json::as_u64)
                == Some(u64::from(row.content_hash))
            && wanted.get("buf_line").and_then(Json::as_u64) == Some(u64::from(row.buf_line))
            && wanted
                .get("text")
                .and_then(Json::as_str)
                .is_none_or(|text| text.as_bytes() == row.text.as_slice());
        if !same {
            return Err(format!(
                "window {window_id} row {index} is id {} hash {} line {} text {:?}, the corpus expects {wanted:?}",
                row.row_id,
                row.content_hash,
                row.buf_line,
                String::from_utf8_lossy(&row.text)
            ));
        }
    }
    Ok(())
}

/// A JSON value. The corpus is the only JSON this crate reads, so the reader is small and keeps the crate free of dependencies.
#[derive(Clone, Debug, PartialEq)]
pub enum Json {
    Null,
    Bool(bool),
    Number(f64),
    String(String),
    Array(Vec<Json>),
    Object(Vec<(String, Json)>),
}

impl Json {
    pub fn get(&self, key: &str) -> Option<&Json> {
        match self {
            Json::Object(fields) => fields.iter().find(|(name, _)| name == key).map(|(_, v)| v),
            _ => None,
        }
    }

    pub fn as_str(&self) -> Option<&str> {
        match self {
            Json::String(text) => Some(text),
            _ => None,
        }
    }

    pub fn as_bool(&self) -> Option<bool> {
        match self {
            Json::Bool(value) => Some(*value),
            _ => None,
        }
    }

    pub fn as_u64(&self) -> Option<u64> {
        match self {
            Json::Number(value) if *value >= 0.0 && value.fract() == 0.0 => Some(*value as u64),
            _ => None,
        }
    }

    pub fn as_array(&self) -> Option<&[Json]> {
        match self {
            Json::Array(items) => Some(items),
            _ => None,
        }
    }
}

/// Parses one JSON document.
pub fn parse_json(text: &str) -> Result<Json, String> {
    let mut parser = Parser {
        bytes: text.as_bytes(),
        pos: 0,
    };
    let value = parser.value()?;
    parser.skip_space();
    if parser.pos != parser.bytes.len() {
        return Err(format!(
            "JSON: text after the document at byte {}",
            parser.pos
        ));
    }
    Ok(value)
}

struct Parser<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl Parser<'_> {
    fn skip_space(&mut self) {
        while self.pos < self.bytes.len() && self.bytes[self.pos].is_ascii_whitespace() {
            self.pos += 1;
        }
    }

    fn fail<T>(&self, what: &str) -> Result<T, String> {
        Err(format!("JSON: {what} at byte {}", self.pos))
    }

    fn expect(&mut self, byte: u8) -> Result<(), String> {
        self.skip_space();
        if self.bytes.get(self.pos) == Some(&byte) {
            self.pos += 1;
            Ok(())
        } else {
            self.fail(&format!("expected '{}'", byte as char))
        }
    }

    fn literal(&mut self, word: &str, value: Json) -> Result<Json, String> {
        if self.bytes[self.pos..].starts_with(word.as_bytes()) {
            self.pos += word.len();
            Ok(value)
        } else {
            self.fail("unknown literal")
        }
    }

    fn value(&mut self) -> Result<Json, String> {
        self.skip_space();
        match self.bytes.get(self.pos) {
            Some(b'{') => {
                self.pos += 1;
                let mut fields = Vec::new();
                self.skip_space();
                if self.bytes.get(self.pos) == Some(&b'}') {
                    self.pos += 1;
                    return Ok(Json::Object(fields));
                }
                loop {
                    self.skip_space();
                    let key = self.string()?;
                    self.expect(b':')?;
                    fields.push((key, self.value()?));
                    self.skip_space();
                    match self.bytes.get(self.pos) {
                        Some(b',') => self.pos += 1,
                        Some(b'}') => {
                            self.pos += 1;
                            return Ok(Json::Object(fields));
                        }
                        _ => return self.fail("expected ',' or '}'"),
                    }
                }
            }
            Some(b'[') => {
                self.pos += 1;
                let mut items = Vec::new();
                self.skip_space();
                if self.bytes.get(self.pos) == Some(&b']') {
                    self.pos += 1;
                    return Ok(Json::Array(items));
                }
                loop {
                    items.push(self.value()?);
                    self.skip_space();
                    match self.bytes.get(self.pos) {
                        Some(b',') => self.pos += 1,
                        Some(b']') => {
                            self.pos += 1;
                            return Ok(Json::Array(items));
                        }
                        _ => return self.fail("expected ',' or ']'"),
                    }
                }
            }
            Some(b'"') => Ok(Json::String(self.string()?)),
            Some(b't') => self.literal("true", Json::Bool(true)),
            Some(b'f') => self.literal("false", Json::Bool(false)),
            Some(b'n') => self.literal("null", Json::Null),
            Some(_) => {
                let start = self.pos;
                while self.pos < self.bytes.len()
                    && matches!(
                        self.bytes[self.pos],
                        b'-' | b'+' | b'.' | b'e' | b'E' | b'0'..=b'9'
                    )
                {
                    self.pos += 1;
                }
                let text = std::str::from_utf8(&self.bytes[start..self.pos]).unwrap_or("");
                match text.parse::<f64>() {
                    Ok(number) => Ok(Json::Number(number)),
                    Err(_) => self.fail("not a number"),
                }
            }
            None => self.fail("the document ends early"),
        }
    }

    fn string(&mut self) -> Result<String, String> {
        if self.bytes.get(self.pos) != Some(&b'"') {
            return self.fail("expected a string");
        }
        self.pos += 1;
        let mut out: Vec<u8> = Vec::new();
        loop {
            let Some(&byte) = self.bytes.get(self.pos) else {
                return self.fail("the string does not end");
            };
            self.pos += 1;
            match byte {
                b'"' => break,
                b'\\' => {
                    let Some(&escape) = self.bytes.get(self.pos) else {
                        return self.fail("the escape does not end");
                    };
                    self.pos += 1;
                    match escape {
                        b'"' => out.push(b'"'),
                        b'\\' => out.push(b'\\'),
                        b'/' => out.push(b'/'),
                        b'b' => out.push(0x08),
                        b'f' => out.push(0x0C),
                        b'n' => out.push(b'\n'),
                        b'r' => out.push(b'\r'),
                        b't' => out.push(b'\t'),
                        b'u' => {
                            let mut code = self.hex4()?;
                            // A surrogate pair is two escapes for one character.
                            if (0xD800..0xDC00).contains(&code)
                                && self.bytes[self.pos..].starts_with(b"\\u")
                            {
                                self.pos += 2;
                                let low = self.hex4()?;
                                code =
                                    0x10000 + ((code - 0xD800) << 10) + (low.wrapping_sub(0xDC00));
                            }
                            let character = char::from_u32(code).unwrap_or('\u{FFFD}');
                            out.extend_from_slice(character.encode_utf8(&mut [0; 4]).as_bytes());
                        }
                        _ => return self.fail("unknown escape"),
                    }
                }
                other => out.push(other),
            }
        }
        String::from_utf8(out)
            .map_err(|_| format!("JSON: a string is not UTF-8 at byte {}", self.pos))
    }

    fn hex4(&mut self) -> Result<u32, String> {
        let Some(digits) = self.bytes.get(self.pos..self.pos + 4) else {
            return self.fail("a \\u escape needs four digits");
        };
        let text = std::str::from_utf8(digits).unwrap_or("");
        match u32::from_str_radix(text, 16) {
            Ok(code) => {
                self.pos += 4;
                Ok(code)
            }
            Err(_) => self.fail("a \\u escape needs four hex digits"),
        }
    }
}

/// Decodes standard base64 with `=` padding.
pub fn base64_decode(text: &str) -> Result<Vec<u8>, String> {
    let mut out = Vec::with_capacity(text.len() / 4 * 3);
    let mut buffer: u32 = 0;
    let mut bits = 0;
    for byte in text.bytes() {
        let value = match byte {
            b'A'..=b'Z' => byte - b'A',
            b'a'..=b'z' => byte - b'a' + 26,
            b'0'..=b'9' => byte - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            b'=' | b'\n' | b'\r' => continue,
            other => return Err(format!("base64: byte {other:#04x} is not in the alphabet")),
        };
        buffer = (buffer << 6) | u32::from(value);
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push((buffer >> bits) as u8);
            buffer &= (1 << bits) - 1;
        }
    }
    Ok(out)
}
