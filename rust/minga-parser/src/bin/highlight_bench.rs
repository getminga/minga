//! Tree-sitter highlight and query benchmark reproducing `zig/src/highlight_bench.zig` JSON reports.

use std::env;
use std::fs;
use std::io::{self, BufWriter, Write};
use std::path::Path;
use std::process::ExitCode;
use std::time::Instant;

use minga_parser::highlighter::{HighlightError, Highlighter, InjectionLayers};
use minga_parser::line_spans::encode_highlight_line_spans_into;
use minga_parser::query_loader::{self, QueryType};
use minga_parser::work::{InjectedLanguageWork, QueryWork, WorkQuery};
use minga_parser_core::{
    ConcealSpan as CoreConcealSpan, ConcealSpans, DocumentSymbolsResult, EditDeltaRef, FoldRanges,
    HighlightNames, InjectionRanges, ParserEvent, TextobjectDirection, TextobjectKind,
    TextobjectTargetResult, encode_event_into, encode_textobject_target_result_fixed,
};
use minga_treesitter_sys::Query;

const FRAME_PREFIX: u64 = 4;

#[derive(Clone)]
struct Options {
    fixture: String,
    language: String,
    edits: String,
    iterations: usize,
    warmup: usize,
    only: Vec<String>,
    budget_ms: u32,
}

impl Default for Options {
    fn default() -> Self {
        Self {
            fixture: String::new(),
            language: String::new(),
            edits: String::new(),
            iterations: 20,
            warmup: 3,
            only: Vec::new(),
            budget_ms: 0,
        }
    }
}

impl Options {
    fn wants(&self, name: &str) -> bool {
        self.only.is_empty() || self.only.iter().any(|w| w == name)
    }
}

#[derive(Clone)]
struct DeltaOwned {
    start_byte: u32,
    old_end_byte: u32,
    new_end_byte: u32,
    start_row: u32,
    start_col: u32,
    old_end_row: u32,
    old_end_col: u32,
    new_end_row: u32,
    new_end_col: u32,
    text: Vec<u8>,
}

impl DeltaOwned {
    fn as_ref(&self) -> EditDeltaRef<'_> {
        EditDeltaRef {
            start_byte: self.start_byte,
            old_end_byte: self.old_end_byte,
            new_end_byte: self.new_end_byte,
            start_row: self.start_row,
            start_col: self.start_col,
            old_end_row: self.old_end_row,
            old_end_col: self.old_end_col,
            new_end_row: self.new_end_row,
            new_end_col: self.new_end_col,
            text: &self.text,
        }
    }
}

struct ScriptEdit {
    name: String,
    insert: DeltaOwned,
    revert: DeltaOwned,
}

#[derive(Clone, Copy, Default, PartialEq, Eq)]
struct BytesCount {
    names: u64,
    line_spans: u64,
    conceal: u64,
    injections: u64,
    folds: u64,
    parse_complete: u64,
}

impl BytesCount {
    const fn total(self) -> u64 {
        self.names
            + self.line_spans
            + self.conceal
            + self.injections
            + self.folds
            + self.parse_complete
    }
}

#[derive(Clone, Copy, Default, PartialEq, Eq)]
struct RequestsCount {
    textobject_target: QueryWork,
    target_found: bool,
    document_symbols: QueryWork,
    symbols: u64,
    target_bytes: u64,
    symbols_bytes: u64,
}

#[derive(Clone, Default, PartialEq, Eq)]
struct Counts {
    work: [QueryWork; 6],
    injection_regions: u64,
    injected_parses: u64,
    injected_layers_kept: u64,
    injected_layers: u64,
    injected_layers_with_errors: u64,
    injected_language_regions: [u64; 8],
    injected_language_parses: [u64; 8],
    spans: u64,
    conceal_spans: u64,
    injection_ranges: u64,
    folds: u64,
    bytes: BytesCount,
    requests: RequestsCount,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(usize)]
enum Stage {
    Parse = 0,
    Highlights = 1,
    InjectedParse = 2,
    InjectedQuery = 3,
    EncodeHighlights = 4,
    EncodeLineSpans = 5,
    Folds = 6,
    Total = 7,
    RequestTextobjectTarget = 8,
    RequestDocumentSymbols = 9,
}

impl Stage {
    const ALL: [Self; 10] = [
        Self::Parse,
        Self::Highlights,
        Self::InjectedParse,
        Self::InjectedQuery,
        Self::EncodeHighlights,
        Self::EncodeLineSpans,
        Self::Folds,
        Self::Total,
        Self::RequestTextobjectTarget,
        Self::RequestDocumentSymbols,
    ];

    const fn name(self) -> &'static str {
        match self {
            Self::Parse => "parse",
            Self::Highlights => "highlights",
            Self::InjectedParse => "injected_parse",
            Self::InjectedQuery => "injected_query",
            Self::EncodeHighlights => "encode_highlights",
            Self::EncodeLineSpans => "encode_line_spans",
            Self::Folds => "folds",
            Self::Total => "total",
            Self::RequestTextobjectTarget => "request_textobject_target",
            Self::RequestDocumentSymbols => "request_document_symbols",
        }
    }
}

struct Sample {
    counts: Counts,
    ns: [u64; 10],
    injected_languages: Vec<InjectedLanguageWork>,
}

fn main() -> ExitCode {
    let args: Vec<String> = env::args().skip(1).collect();
    if args.is_empty() {
        return run_synthetic();
    }

    let options = match parse_options(&args) {
        Ok(o) => o,
        Err(msg) => {
            eprintln!("{msg}");
            return ExitCode::from(1);
        }
    };

    let stdout = io::stdout();
    let mut out = BufWriter::new(stdout.lock());
    if let Err(err) = run_fixture(&options, &mut out) {
        eprintln!("highlight-bench error: {err}");
        return ExitCode::from(1);
    }
    let _ = out.flush();
    ExitCode::SUCCESS
}

fn parse_options(args: &[String]) -> Result<Options, String> {
    let mut options = Options::default();
    let mut i = 0usize;
    while i < args.len() {
        let flag = args[i].as_str();
        let value = args
            .get(i + 1)
            .ok_or_else(|| format!("missing value for {flag}"))?;
        i += 2;
        match flag {
            "--fixture" => options.fixture = value.clone(),
            "--language" => options.language = value.clone(),
            "--edits" => options.edits = value.clone(),
            "--iterations" => {
                options.iterations = value
                    .parse()
                    .map_err(|e| format!("bad --iterations: {e}"))?;
            }
            "--warmup" => {
                options.warmup = value.parse().map_err(|e| format!("bad --warmup: {e}"))?;
            }
            "--budget-ms" => {
                options.budget_ms = value.parse().map_err(|e| format!("bad --budget-ms: {e}"))?;
            }
            "--edit" => options.only.push(value.clone()),
            other => return Err(format!("unknown option: {other}")),
        }
    }
    if options.fixture.is_empty() || options.language.is_empty() || options.edits.is_empty() {
        return Err("missing required --fixture, --language, or --edits option".to_owned());
    }
    if options.iterations == 0 {
        return Err("--iterations must be >= 1".to_owned());
    }
    Ok(options)
}

fn run_synthetic() -> ExitCode {
    let mut hl = Highlighter::new();
    if !hl.set_language("elixir") {
        eprintln!("elixir grammar unavailable");
        return ExitCode::from(1);
    }
    let mut source = b"defmodule Bench do\n  def f(x), do: x + 1\nend\n".to_vec();
    let mut injections = InjectionLayers::default();
    let started = Instant::now();
    for _ in 0..100 {
        let _ = hl.parse_full(&source, Some(&mut injections));
        let _ = hl.highlight_with_injections(&source, Some(&mut injections));
        source[0] = b'd';
    }
    let elapsed = started.elapsed().as_micros();
    println!("METRIC total_us={elapsed}");
    ExitCode::SUCCESS
}

fn run_fixture(options: &Options, out: &mut impl Write) -> Result<(), String> {
    let fixture = fs::read(&options.fixture)
        .map_err(|e| format!("failed reading fixture {}: {e}", options.fixture))?;
    let script = fs::read_to_string(&options.edits)
        .map_err(|e| format!("failed reading edits {}: {e}", options.edits))?;
    let edits = load_edits(&script, &fixture)?;

    let line_count = fixture.iter().filter(|&&b| b == b'\n').count();
    let name = Path::new(&options.fixture)
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("fixture");

    if !options.only.is_empty() && options.wants("setup") {
        measure_setup(options, name, out)?;
    }
    if options.wants("cold") {
        measure_cold(options, &fixture, name, line_count, out)?;
    }
    for edit in edits {
        if !options.wants(&edit.name) {
            continue;
        }
        measure_edit(options, &fixture, name, line_count, &edit, out)?;
    }
    Ok(())
}

fn load_edits(script: &str, source: &[u8]) -> Result<Vec<ScriptEdit>, String> {
    let mut edits = Vec::new();
    for line in script.split('\n') {
        if line.is_empty() {
            continue;
        }
        let mut fields = line.splitn(4, '\t');
        let name = fields.next().ok_or("bad edit line: missing name")?;
        let row: u32 = fields
            .next()
            .ok_or("bad edit line: missing row")?
            .parse()
            .map_err(|e| format!("bad row: {e}"))?;
        let col: u32 = fields
            .next()
            .ok_or("bad edit line: missing col")?
            .parse()
            .map_err(|e| format!("bad col: {e}"))?;
        let raw_text = fields.next().ok_or("bad edit line: missing text")?;
        let text = unescape(raw_text);
        edits.push(build_insertion(name, row, col, text, source)?);
    }
    Ok(edits)
}

fn unescape(escaped: &str) -> Vec<u8> {
    let bytes = escaped.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i] == b'\\' && i + 1 < bytes.len() {
            i += 1;
            out.push(match bytes[i] {
                b'n' => b'\n',
                b't' => b'\t',
                other => other,
            });
        } else {
            out.push(bytes[i]);
        }
        i += 1;
    }
    out
}

fn line_start(source: &[u8], row: u32) -> Option<usize> {
    let mut offset = 0usize;
    for _ in 0..row {
        let pos = source[offset..].iter().position(|&b| b == b'\n')?;
        offset += pos + 1;
    }
    Some(offset)
}

fn build_insertion(
    name: &str,
    row: u32,
    col: u32,
    text: Vec<u8>,
    source: &[u8],
) -> Result<ScriptEdit, String> {
    let start = line_start(source, row)
        .ok_or_else(|| format!("edit {name} row {row} outside fixture"))?
        + col as usize;
    if start > source.len() {
        return Err(format!("edit {name} byte offset {start} outside fixture"));
    }

    let mut end_row = row;
    let mut end_col = col;
    for &b in &text {
        if b == b'\n' {
            end_row += 1;
            end_col = 0;
        } else {
            end_col += 1;
        }
    }

    let start_byte = start as u32;
    let end_byte = (start + text.len()) as u32;
    Ok(ScriptEdit {
        name: name.to_owned(),
        insert: DeltaOwned {
            start_byte,
            old_end_byte: start_byte,
            new_end_byte: end_byte,
            start_row: row,
            start_col: col,
            old_end_row: row,
            old_end_col: col,
            new_end_row: end_row,
            new_end_col: end_col,
            text,
        },
        revert: DeltaOwned {
            start_byte,
            old_end_byte: end_byte,
            new_end_byte: start_byte,
            start_row: row,
            start_col: col,
            old_end_row: end_row,
            old_end_col: end_col,
            new_end_row: row,
            new_end_col: col,
            text: Vec::new(),
        },
    })
}

fn apply_delta(source: &mut Vec<u8>, delta: &DeltaOwned) {
    let start = delta.start_byte as usize;
    let old_end = delta.old_end_byte as usize;
    source.splice(start..old_end, delta.text.iter().copied());
}

fn new_highlighter(language: &str) -> Result<Highlighter, String> {
    let mut hl = Highlighter::new();
    if !hl.set_language(language) {
        return Err(format!("language unavailable: {language}"));
    }
    Ok(hl)
}

fn measure_setup(options: &Options, name: &str, out: &mut impl Write) -> Result<(), String> {
    const KINDS: [(&str, QueryType); 6] = [
        ("highlights", QueryType::Highlights),
        ("injections", QueryType::Injections),
        ("folds", QueryType::Folds),
        ("indents", QueryType::Indents),
        ("textobjects", QueryType::Textobjects),
        ("tags", QueryType::Tags),
    ];

    let mut init_us = vec![0.0f64; options.iterations];
    let mut set_language_us = vec![0.0f64; options.iterations];
    let mut kind_us = vec![vec![0.0f64; options.iterations]; KINDS.len()];
    let mut present = [false; KINDS.len()];

    for round in 0..(options.warmup + options.iterations) {
        let t0 = Instant::now();
        let mut hl = Highlighter::new();
        let t1 = Instant::now();
        if !hl.set_language(&options.language) {
            return Err(format!("language unavailable: {}", options.language));
        }
        let t2 = Instant::now();

        if round < options.warmup {
            continue;
        }
        let idx = round - options.warmup;
        init_us[idx] = t1.duration_since(t0).as_secs_f64() * 1_000_000.0;
        set_language_us[idx] = t2.duration_since(t1).as_secs_f64() * 1_000_000.0;

        let lang = hl
            .registered_language(&options.language)
            .ok_or_else(|| format!("language unavailable: {}", options.language))?
            .clone();
        for (k, &(_, qtype)) in KINDS.iter().enumerate() {
            kind_us[k][idx] = 0.0;
            if let Some(src) = query_loader::resolve(&options.language, qtype) {
                present[k] = true;
                let qs = Instant::now();
                let _ = Query::new(&lang, &src);
                kind_us[k][idx] = qs.elapsed().as_secs_f64() * 1_000_000.0;
            }
        }
    }

    write!(
        out,
        "{{\"fixture\":\"{name}\",\"language\":\"{}\",\"edit\":\"setup\",\"iterations\":{},\"time_us\":{{",
        options.language, options.iterations
    )
    .map_err(|e| e.to_string())?;
    write_stat(out, "init", &mut init_us)?;
    out.write_all(b",").map_err(|e| e.to_string())?;
    write_stat(out, "set_language", &mut set_language_us)?;
    for (k, &(label, _)) in KINDS.iter().enumerate() {
        if !present[k] {
            continue;
        }
        out.write_all(b",").map_err(|e| e.to_string())?;
        let key = format!("query_{label}");
        write_stat(out, &key, &mut kind_us[k])?;
    }
    out.write_all(b"}}\n").map_err(|e| e.to_string())?;
    out.flush().map_err(|e| e.to_string())
}

fn write_stat(out: &mut impl Write, label: &str, samples: &mut [f64]) -> Result<(), String> {
    samples.sort_by(|a, b| a.total_cmp(b));
    let min = samples[0];
    let median = samples[samples.len() / 2];
    write!(
        out,
        "\"{label}\":{{\"min\":{min:.1},\"median\":{median:.1}}}"
    )
    .map_err(|e| e.to_string())
}

fn measure_cold(
    options: &Options,
    fixture: &[u8],
    name: &str,
    line_count: usize,
    out: &mut impl Write,
) -> Result<(), String> {
    let mut hl = new_highlighter(&options.language)?;
    let mut injections = InjectionLayers::default();
    let mut samples = Vec::with_capacity(options.iterations);

    for _ in 0..options.warmup {
        let _ = run_parse(&mut hl, fixture, None, &mut injections, options.budget_ms)
            .map_err(|e| format!("{e:?}"))?;
    }
    for _ in 0..options.iterations {
        let started = Instant::now();
        match run_parse(&mut hl, fixture, None, &mut injections, options.budget_ms) {
            Ok(sample) => samples.push(sample),
            Err(HighlightError::BudgetExceeded) => {
                let us = started.elapsed().as_micros();
                writeln!(
                    out,
                    "{{\"fixture\":\"{name}\",\"edit\":\"cold\",\"budget_ms\":{},\"budget_exceeded_after_us\":{us}}}",
                    options.budget_ms
                )
                .map_err(|e| e.to_string())?;
                return out.flush().map_err(|e| e.to_string());
            }
            Err(other) => return Err(format!("cold parse failed: {other:?}")),
        }
    }
    report(
        out,
        options,
        name,
        line_count,
        fixture.len(),
        "cold",
        &samples,
    )
}

fn measure_edit(
    options: &Options,
    fixture: &[u8],
    name: &str,
    line_count: usize,
    edit: &ScriptEdit,
    out: &mut impl Write,
) -> Result<(), String> {
    let mut hl = new_highlighter(&options.language)?;
    let mut injections = InjectionLayers::default();
    let mut source = fixture.to_vec();
    let _ = run_parse(&mut hl, &source, None, &mut injections, options.budget_ms)
        .map_err(|e| format!("initial parse failed: {e:?}"))?;

    let mut samples = Vec::with_capacity(options.iterations);
    for round in 0..(options.warmup + options.iterations) {
        apply_delta(&mut source, &edit.insert);
        let deltas = [edit.insert.as_ref()];
        let sample = run_parse(
            &mut hl,
            &source,
            Some(&deltas),
            &mut injections,
            options.budget_ms,
        )
        .map_err(|e| format!("edit parse failed: {e:?}"))?;
        if round >= options.warmup {
            samples.push(sample);
        }

        apply_delta(&mut source, &edit.revert);
        let revert_deltas = [edit.revert.as_ref()];
        let _ = run_parse(
            &mut hl,
            &source,
            Some(&revert_deltas),
            &mut injections,
            options.budget_ms,
        )
        .map_err(|e| format!("revert parse failed: {e:?}"))?;
    }

    if source != fixture {
        return Err("revert did not restore fixture bytes".to_owned());
    }
    report(
        out,
        options,
        name,
        line_count,
        fixture.len(),
        &edit.name,
        &samples,
    )
}

fn run_parse(
    hl: &mut Highlighter,
    source: &[u8],
    edits: Option<&[EditDeltaRef<'_>]>,
    injections: &mut InjectionLayers,
    budget_ms: u32,
) -> Result<Sample, HighlightError> {
    let mut counts = Counts::default();
    let mut ns = [0u64; 10];
    hl.reset_work();
    hl.budget.start(budget_ms);

    let t_start = Instant::now();
    match edits {
        Some(deltas) => hl.parse_incremental(deltas.iter().copied(), source, Some(injections))?,
        None => hl.parse_full(source, Some(injections))?,
    }
    let t_parsed = Instant::now();

    let result = hl.highlight_with_injections(source, Some(injections))?;
    let t_highlighted = Instant::now();

    counts.spans = result.spans.len() as u64;
    counts.conceal_spans = result.conceal_spans.len() as u64;
    counts.injection_ranges = result.injection_ranges.len() as u64;

    let mut scratch = Vec::with_capacity(4096);
    scratch.clear();
    let _ = encode_event_into(
        &ParserEvent::HighlightNames(HighlightNames {
            buffer_id: 1,
            names: result.capture_names,
        }),
        &mut scratch,
    );
    counts.bytes.names = scratch.len() as u64 + FRAME_PREFIX;

    if !result.conceal_spans.is_empty() {
        scratch.clear();
        let _ = encode_event_into(
            &ParserEvent::ConcealSpans(ConcealSpans {
                buffer_id: 1,
                version: 1,
                spans: result
                    .conceal_spans
                    .into_iter()
                    .map(|s| CoreConcealSpan {
                        start_byte: s.start_byte,
                        end_byte: s.end_byte,
                        replacement: s.replacement,
                    })
                    .collect(),
            }),
            &mut scratch,
        );
        counts.bytes.conceal = scratch.len() as u64 + FRAME_PREFIX;
    }

    if !result.injection_ranges.is_empty() {
        scratch.clear();
        let _ = encode_event_into(
            &ParserEvent::InjectionRanges(InjectionRanges {
                buffer_id: 1,
                ranges: result.injection_ranges,
            }),
            &mut scratch,
        );
        counts.bytes.injections = scratch.len() as u64 + FRAME_PREFIX;
    }
    let t_encoded = Instant::now();

    scratch.clear();
    let _ = encode_highlight_line_spans_into(&mut scratch, 1, 1, source, &result.spans);
    counts.bytes.line_spans = scratch.len() as u64 + FRAME_PREFIX;
    let t_line_encoded = Instant::now();

    if hl.fold_query.is_some()
        && let Some(ranges) = hl.run_fold_query()?
    {
        counts.folds = ranges.len() as u64;
        scratch.clear();
        let _ = encode_event_into(
            &ParserEvent::FoldRanges(FoldRanges {
                buffer_id: 1,
                version: 1,
                ranges,
            }),
            &mut scratch,
        );
        counts.bytes.folds = scratch.len() as u64 + FRAME_PREFIX;
    }
    counts.bytes.parse_complete = 9 + FRAME_PREFIX;
    let t_finished = Instant::now();

    counts.work = hl.work.queries;
    counts.injection_regions = hl.work.injection_regions;
    counts.injected_parses = hl.work.injected_parses;
    counts.injected_layers_kept = hl.work.injected_layers_kept;
    counts.injected_layers = injections.count() as u64;
    counts.injected_layers_with_errors = injections.error_count() as u64;
    for (idx, entry) in hl.work.injected_languages.iter().enumerate().take(8) {
        counts.injected_language_regions[idx] = entry.regions;
        counts.injected_language_parses[idx] = entry.parses;
    }

    ns[Stage::Parse as usize] = t_parsed.duration_since(t_start).as_nanos() as u64;
    ns[Stage::Highlights as usize] = t_highlighted.duration_since(t_parsed).as_nanos() as u64;
    ns[Stage::InjectedParse as usize] = hl.work.injected_parse_ns;
    ns[Stage::InjectedQuery as usize] = hl.work.injected_query_ns;
    ns[Stage::EncodeHighlights as usize] =
        t_encoded.duration_since(t_highlighted).as_nanos() as u64;
    ns[Stage::EncodeLineSpans as usize] =
        t_line_encoded.duration_since(t_encoded).as_nanos() as u64;
    ns[Stage::Folds as usize] = t_finished.duration_since(t_line_encoded).as_nanos() as u64;
    ns[Stage::Total as usize] = t_finished.duration_since(t_start).as_nanos() as u64;

    let mut sample = Sample {
        counts,
        ns,
        injected_languages: hl.work.injected_languages.clone(),
    };
    run_requests(hl, source, budget_ms, &mut sample);
    Ok(sample)
}

fn run_requests(hl: &mut Highlighter, source: &[u8], budget_ms: u32, sample: &mut Sample) {
    let middle_row = (source.iter().filter(|&&b| b == b'\n').count() / 2) as u32;

    hl.reset_work();
    hl.budget.start(budget_ms);
    let t0 = Instant::now();
    let target = hl.find_textobject_target(
        source,
        TextobjectKind::Function,
        TextobjectDirection::Next,
        middle_row,
        0,
        1,
    );
    let (_, target_len) = encode_textobject_target_result_fixed(&TextobjectTargetResult {
        request_id: 1,
        position: target,
    });
    let t1 = Instant::now();
    sample.counts.requests.textobject_target =
        hl.work.queries[WorkQuery::TextobjectPositions as usize];
    sample.counts.requests.target_found = target.is_some();
    sample.counts.requests.target_bytes = target_len as u64 + FRAME_PREFIX;

    hl.reset_work();
    hl.budget.start(budget_ms);
    let symbols = hl.collect_symbols(source);
    let symbol_count = symbols.len() as u64;
    let mut sym_buf = Vec::new();
    let _ = encode_event_into(
        &ParserEvent::DocumentSymbolsResult(DocumentSymbolsResult {
            request_id: 1,
            symbols,
        }),
        &mut sym_buf,
    );
    let t2 = Instant::now();
    sample.counts.requests.document_symbols = hl.work.queries[WorkQuery::Symbols as usize];
    sample.counts.requests.symbols = symbol_count;
    sample.counts.requests.symbols_bytes = sym_buf.len() as u64 + FRAME_PREFIX;

    sample.ns[Stage::RequestTextobjectTarget as usize] = t1.duration_since(t0).as_nanos() as u64;
    sample.ns[Stage::RequestDocumentSymbols as usize] = t2.duration_since(t1).as_nanos() as u64;
    hl.budget.clear();
}

fn report(
    out: &mut impl Write,
    options: &Options,
    name: &str,
    line_count: usize,
    byte_count: usize,
    edit: &str,
    samples: &[Sample],
) -> Result<(), String> {
    let counts = &samples[0].counts;
    let stable = samples[1..].iter().all(|s| &s.counts == counts);

    write!(
        out,
        "{{\"fixture\":\"{name}\",\"language\":\"{}\",\"lines\":{line_count},\"bytes\":{byte_count},\"edit\":\"{edit}\",\"iterations\":{},\"stable\":{stable},\"counts\":{{\"work\":{{",
        options.language,
        samples.len()
    )
    .map_err(|e| e.to_string())?;

    for (i, &q) in WorkQuery::ALL.iter().enumerate() {
        let w = counts.work[q as usize];
        let sep = if i + 1 == WorkQuery::ALL.len() {
            ""
        } else {
            ","
        };
        write!(
            out,
            "\"{}\":{{\"cursors\":{},\"matches\":{},\"captures\":{}}}{sep}",
            q.name(),
            w.cursors,
            w.matches,
            w.captures
        )
        .map_err(|e| e.to_string())?;
    }

    write!(
        out,
        "}},\"injection_regions\":{},\"injected_parses\":{},\"injected_layers_kept\":{},\"injected_layers\":{},\"injected_layers_with_errors\":{},",
        counts.injection_regions,
        counts.injected_parses,
        counts.injected_layers_kept,
        counts.injected_layers,
        counts.injected_layers_with_errors
    )
    .map_err(|e| e.to_string())?;

    write!(
        out,
        "\"spans\":{},\"conceal_spans\":{},\"injection_ranges\":{},\"folds\":{},",
        counts.spans, counts.conceal_spans, counts.injection_ranges, counts.folds
    )
    .map_err(|e| e.to_string())?;

    let b = counts.bytes;
    write!(
        out,
        "\"bytes\":{{\"names\":{},\"line_spans\":{},\"conceal\":{},\"injections\":{},\"folds\":{},\"parse_complete\":{},\"total\":{}}},",
        b.names,
        b.line_spans,
        b.conceal,
        b.injections,
        b.folds,
        b.parse_complete,
        b.total()
    )
    .map_err(|e| e.to_string())?;

    let r = counts.requests;
    write!(
        out,
        "\"requests\":{{\"textobject_target\":{{\"cursors\":{},\"matches\":{},\"captures\":{},\"found\":{},\"bytes\":{}}},",
        r.textobject_target.cursors,
        r.textobject_target.matches,
        r.textobject_target.captures,
        r.target_found,
        r.target_bytes
    )
    .map_err(|e| e.to_string())?;

    write!(
        out,
        "\"document_symbols\":{{\"cursors\":{},\"matches\":{},\"captures\":{},\"symbols\":{},\"bytes\":{}}}}}}},\"time_us\":{{",
        r.document_symbols.cursors,
        r.document_symbols.matches,
        r.document_symbols.captures,
        r.symbols,
        r.symbols_bytes
    )
    .map_err(|e| e.to_string())?;

    let mut values = vec![0u64; samples.len()];
    for (s_idx, &stage) in Stage::ALL.iter().enumerate() {
        for (i, sample) in samples.iter().enumerate() {
            values[i] = sample.ns[stage as usize];
        }
        values.sort_unstable();
        let sep = if s_idx + 1 == Stage::ALL.len() {
            ""
        } else {
            ","
        };
        write!(
            out,
            "\"{}\":{{\"min\":{:.1},\"median\":{:.1}}}{sep}",
            stage.name(),
            values[0] as f64 / 1000.0,
            values[values.len() / 2] as f64 / 1000.0
        )
        .map_err(|e| e.to_string())?;
    }

    out.write_all(b"},\"injected_languages\":[")
        .map_err(|e| e.to_string())?;
    let first = &samples[0];
    let lang_count = first.injected_languages.len().min(8);
    for (l, entry) in first.injected_languages.iter().take(lang_count).enumerate() {
        for (i, sample) in samples.iter().enumerate() {
            values[i] = sample.injected_languages.get(l).map_or(0, |e| e.parse_ns);
        }
        values.sort_unstable();
        let parse_min = values[0];
        let parse_median = values[values.len() / 2];

        for (i, sample) in samples.iter().enumerate() {
            values[i] = sample.injected_languages.get(l).map_or(0, |e| e.query_ns);
        }
        values.sort_unstable();
        let query_min = values[0];
        let query_median = values[values.len() / 2];
        let sep = if l + 1 == lang_count { "" } else { "," };
        write!(
            out,
            "{{\"language\":\"{}\",\"regions\":{},\"parses\":{},\"parse_us\":{{\"min\":{:.1},\"median\":{:.1}}},\"query_us\":{{\"min\":{:.1},\"median\":{:.1}}}}}{sep}",
            entry.language,
            entry.regions,
            first.counts.injected_language_parses[l],
            parse_min as f64 / 1000.0,
            parse_median as f64 / 1000.0,
            query_min as f64 / 1000.0,
            query_median as f64 / 1000.0
        )
        .map_err(|e| e.to_string())?;
    }
    out.write_all(b"]}\n").map_err(|e| e.to_string())?;
    out.flush().map_err(|e| e.to_string())
}
