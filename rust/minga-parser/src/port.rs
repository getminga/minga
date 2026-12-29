//! Port binary runtime, packet framing loop, per-buffer state, and command dispatch.

use std::collections::HashMap;
use std::io::{self, BufWriter, Read, Write};
use std::path::Path;

use minga_parser_core::{
    AncestorChainResult, BARRIER_BUFFER_ID, BudgetExceeded, BudgetSubject,
    ConcealSpan as CoreConcealSpan, ConcealSpans, DocumentSymbolsResult, EditBufferRef,
    EditDeltaRef, FoldRanges, GrammarLoaded, HighlightNames, IndentResult, InjectionRanges,
    LanguageAtResponse, LogLevel, LogMessage, MAX_PACKET_BYTES, MatchItemResult, NodeInfo,
    OP_REQUEST_ANCESTOR_CHAIN, OP_REQUEST_INDENT, ParseBufferRef, ParseComplete, ParserCommandRef,
    ParserEvent, RequestAncestorChain, RequestIndent, RequestReparse, TextobjectResult,
    TextobjectTargetResult, decode_command_ref_at, encode_budget_exceeded_fixed, encode_event_into,
    encode_indent_result_fixed, encode_indent_unavailable_fixed, encode_match_item_result_fixed,
    encode_packet_into, encode_parse_complete_fixed, encode_request_reparse_fixed,
    encode_textobject_result_fixed, encode_textobject_target_result_fixed, next_command,
};
use minga_treesitter_sys::Tree;

use crate::highlighter::{HighlightError, Highlighter, InjectionLayers};
use crate::line_spans::encode_highlight_line_spans_into;

/// Error returned when an edit delta does not match the buffer's current byte length.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct StaleEdit;

/// Errors returned by the Port stdin/stdout loop.
#[derive(Debug)]
pub enum PortError {
    FrameTooLarge { len: u32 },
    Io(io::Error),
}

impl From<io::Error> for PortError {
    fn from(err: io::Error) -> Self {
        Self::Io(err)
    }
}

/// Sink for 4-byte length-prefixed Packet4 frames sent from `minga-parser` to the BEAM.
pub trait PortSink {
    /// Writes one length-prefixed packet containing `payload`.
    fn write_frame(&mut self, payload: &[u8]) -> io::Result<()>;

    /// Flushes buffered outbound frames.
    fn flush(&mut self) -> io::Result<()>;
}

/// Standard buffered writer sink wrapping `Write` (e.g., `StdoutLock` or test buffer).
pub struct StreamSink<W: Write> {
    writer: BufWriter<W>,
}

impl<W: Write> StreamSink<W> {
    /// Wraps `inner` in a buffered Packet4 sink.
    pub fn new(inner: W) -> Self {
        Self {
            writer: BufWriter::with_capacity(4096, inner),
        }
    }
}

impl<W: Write> PortSink for StreamSink<W> {
    fn write_frame(&mut self, payload: &[u8]) -> io::Result<()> {
        let len = u32::try_from(payload.len())
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "outbound frame too large"))?;
        self.writer.write_all(&len.to_be_bytes())?;
        self.writer.write_all(payload)?;
        Ok(())
    }

    fn flush(&mut self) -> io::Result<()> {
        self.writer.flush()
    }
}

/// In-memory Port sink that records each written payload separately (useful in tests).
#[cfg(test)]
#[derive(Default)]
pub(crate) struct RecordingSink {
    pub frames: Vec<Vec<u8>>,
}

#[cfg(test)]
impl PortSink for RecordingSink {
    fn write_frame(&mut self, payload: &[u8]) -> io::Result<()> {
        self.frames.push(payload.to_vec());
        Ok(())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// Per-buffer state kept across commands for a single `buffer_id`.
#[derive(Default)]
pub struct BufferState {
    pub source: Vec<u8>,
    pub language_name: Option<String>,
    pub tree: Option<Tree>,
    pub injection_ranges: Vec<minga_parser_core::InjectionRange>,
    pub injection_ranges_reported: bool,
    pub injections: InjectionLayers,
}

impl BufferState {
    fn set_source(&mut self, content: &[u8]) {
        self.source.clear();
        self.source.extend_from_slice(content);
    }

    /// Applies edit deltas to `self.source` in order, validating byte ranges first.
    ///
    /// Returns `Err(StaleEdit)` when any delta falls out of bounds so the caller can discard trees and request a full reparse.
    pub fn apply_edits<'a, I>(&mut self, edits: I) -> Result<(), StaleEdit>
    where
        I: IntoIterator<Item = EditDeltaRef<'a>>,
    {
        for edit in edits {
            let start = usize::try_from(edit.start_byte).map_err(|_| StaleEdit)?;
            let old_end = usize::try_from(edit.old_end_byte).map_err(|_| StaleEdit)?;
            if old_end < start || start > self.source.len() || old_end > self.source.len() {
                return Err(StaleEdit);
            }
            splice_bytes(&mut self.source, start, old_end, edit.text);
        }
        Ok(())
    }

    fn set_language(&mut self, hl: &mut Highlighter, name: &str) -> bool {
        let changed = self.language_name.as_deref() != Some(name);
        if !hl.set_language(name) {
            return false;
        }
        self.language_name = Some(name.to_owned());
        if changed {
            self.discard_injections();
        }
        if let (Some(tree), Some(active_lang)) = (&self.tree, &hl.current_language)
            && tree.language().as_raw() != active_lang.as_raw()
        {
            self.discard_trees();
        }
        true
    }

    fn discard_injections(&mut self) {
        self.injection_ranges.clear();
        self.injections.discard();
    }

    fn discard_trees(&mut self) {
        self.tree = None;
        self.discard_injections();
    }
}

fn splice_bytes(buf: &mut Vec<u8>, start: usize, old_end: usize, replacement: &[u8]) {
    let old_len = old_end - start;
    let new_len = replacement.len();
    if new_len == old_len {
        buf[start..old_end].copy_from_slice(replacement);
        return;
    }
    let tail_len = buf.len() - old_end;
    if new_len > old_len {
        let growth = new_len - old_len;
        let orig_len = buf.len();
        buf.resize(orig_len + growth, 0);
        buf.copy_within(old_end..orig_len, old_end + growth);
    } else {
        let shrink = old_len - new_len;
        let orig_len = buf.len();
        buf.copy_within(old_end..orig_len, old_end - shrink);
        buf.truncate(orig_len - shrink);
    }
    let _ = tail_len;
    buf[start..start + new_len].copy_from_slice(replacement);
}

/// Stateful Port command dispatcher owning the `Highlighter` and per-buffer table.
pub struct ParserRuntime {
    pub hl: Highlighter,
    pub buffers: HashMap<u32, BufferState>,
    scratch: Vec<u8>,
    aux_scratch: Vec<u8>,
}

impl Default for ParserRuntime {
    fn default() -> Self {
        Self::new()
    }
}

impl ParserRuntime {
    /// Creates a new Port runtime with all built-in grammars loaded.
    #[must_use]
    pub fn new() -> Self {
        Self {
            hl: Highlighter::new(),
            buffers: HashMap::new(),
            scratch: Vec::with_capacity(4096),
            aux_scratch: Vec::with_capacity(1024),
        }
    }

    /// Reads 4-byte length-prefixed frames from `reader` and dispatches commands to `sink` until EOF or fatal error.
    pub fn run_stream<R: Read, S: PortSink>(
        &mut self,
        mut reader: R,
        sink: &mut S,
    ) -> Result<(), PortError> {
        let mut len_buf = [0u8; 4];
        let mut packet_buf: Vec<u8> = Vec::new();

        loop {
            if !read_exact_or_eof(&mut reader, &mut len_buf)? {
                return Ok(());
            }
            let msg_len = u32::from_be_bytes(len_buf);
            if msg_len == 0 {
                continue;
            }
            if msg_len as usize > MAX_PACKET_BYTES {
                self.emit_log(
                    sink,
                    LogLevel::Err,
                    format!(
                        "inbound parser frame exceeds {MAX_PACKET_BYTES} byte limit (FrameTooLarge): {msg_len}"
                    ),
                );
                return Err(PortError::FrameTooLarge { len: msg_len });
            }

            packet_buf.resize(msg_len as usize, 0);
            if !read_exact_or_eof(&mut reader, &mut packet_buf)? {
                return Ok(());
            }

            self.run_packet(&packet_buf, sink);
        }
    }

    /// Dispatches all packed commands inside a single Port frame, resetting any prior budget at frame start.
    pub fn run_packet<S: PortSink>(&mut self, packet: &[u8], sink: &mut S) {
        self.hl.budget.clear();

        let mut offset = 0usize;
        while offset < packet.len() {
            match decode_command_ref_at(packet, offset) {
                Ok((cmd, next_offset)) => {
                    offset = next_offset;
                    self.dispatch_command(&cmd, sink);
                }
                Err(err) => {
                    self.emit_log(
                        sink,
                        LogLevel::Err,
                        format!("parser command decode failed: {err:?}"),
                    );
                    // Correlate only from a complete request ID at the failed command's offset.
                    if let [opcode, _, _, _, _, a, b, c, d, ..] = packet[offset..] {
                        let request_id = u32::from_be_bytes([a, b, c, d]);
                        match opcode {
                            OP_REQUEST_INDENT => send_indent_unavailable(sink, request_id),
                            OP_REQUEST_ANCESTOR_CHAIN => self.send_event(
                                sink,
                                &ParserEvent::AncestorChainResult(AncestorChainResult {
                                    request_id,
                                    ranges: None,
                                }),
                            ),
                            _ => {}
                        }
                    }
                    match next_command(packet, offset) {
                        Ok(span) if span.end > offset => {
                            offset = span.end;
                        }
                        _ => break,
                    }
                }
            }
        }
    }

    fn dispatch_command<S: PortSink>(&mut self, cmd: &ParserCommandRef<'_>, sink: &mut S) {
        match cmd {
            ParserCommandRef::SetLanguage(sl) => {
                let Ok(name) = std::str::from_utf8(sl.name) else {
                    return;
                };
                if !self.hl.has_language(name) {
                    return;
                }
                let bs = self.buffers.entry(sl.buffer_id).or_default();
                let _ = bs.set_language(&mut self.hl, name);
            }
            ParserCommandRef::ParseBuffer(pb) => self.handle_parse_buffer(*pb, sink),
            ParserCommandRef::SetBudget(sb) => self.hl.budget.start(sb.milliseconds),
            ParserCommandRef::PrepareLanguage(pl) => {
                if let Ok(name) = std::str::from_utf8(pl.name) {
                    let _ = self.hl.prepare_language(name);
                }
            }
            ParserCommandRef::EditBuffer(eb) => self.handle_edit_buffer(eb, sink),
            ParserCommandRef::SetHighlightQuery(shq) => {
                self.handle_set_query(shq.buffer_id, shq.query, sink, |hl, src| {
                    hl.set_highlight_query(src)
                });
            }
            ParserCommandRef::SetInjectionQuery(siq) => {
                self.handle_set_query(siq.buffer_id, siq.query, sink, |hl, src| {
                    hl.set_injection_query(src)
                });
            }
            ParserCommandRef::SetFoldQuery(sfq) => {
                self.handle_set_query(sfq.buffer_id, sfq.query, sink, |hl, src| {
                    hl.set_fold_query(src)
                });
            }
            ParserCommandRef::SetIndentQuery(siq) => {
                self.handle_set_query(siq.buffer_id, siq.query, sink, |hl, src| {
                    hl.set_indent_query(src)
                });
            }
            ParserCommandRef::SetTextobjectQuery(stq) => {
                self.handle_set_query(stq.buffer_id, stq.query, sink, |hl, src| {
                    hl.set_textobject_query(src)
                });
            }
            ParserCommandRef::SetTagsQuery(stq) => {
                self.handle_set_query(stq.buffer_id, stq.query, sink, |hl, src| {
                    hl.set_tags_query(src)
                });
            }
            ParserCommandRef::RequestIndent(req) => self.handle_request_indent(*req, sink),
            ParserCommandRef::RequestTextobject(req) => {
                let Ok(cap_name) = std::str::from_utf8(req.capture_name) else {
                    let (frame, len) = encode_textobject_result_fixed(&TextobjectResult {
                        request_id: req.request_id,
                        range: None,
                    });
                    let _ = write_and_flush(sink, &frame[..len]);
                    return;
                };
                let Some(bs) = self.buffers.get_mut(&req.buffer_id) else {
                    let (frame, len) = encode_textobject_result_fixed(&TextobjectResult {
                        request_id: req.request_id,
                        range: None,
                    });
                    let _ = write_and_flush(sink, &frame[..len]);
                    return;
                };
                if !activate_tree(&mut self.hl, bs) {
                    let (frame, len) = encode_textobject_result_fixed(&TextobjectResult {
                        request_id: req.request_id,
                        range: None,
                    });
                    let _ = write_and_flush(sink, &frame[..len]);
                    return;
                }
                let range = self
                    .hl
                    .find_textobject(&bs.source, req.row, req.col, cap_name);
                save_tree_to_buffer(&mut self.hl, bs);
                if self.hl.budget.is_exceeded() {
                    self.send_budget_exceeded(
                        sink,
                        BudgetSubject::Request,
                        req.buffer_id,
                        req.request_id,
                    );
                    return;
                }
                let (frame, len) = encode_textobject_result_fixed(&TextobjectResult {
                    request_id: req.request_id,
                    range,
                });
                let _ = write_and_flush(sink, &frame[..len]);
            }
            ParserCommandRef::RequestTextobjectTarget(req) => {
                let Some(bs) = self.buffers.get_mut(&req.buffer_id) else {
                    let (frame, len) =
                        encode_textobject_target_result_fixed(&TextobjectTargetResult {
                            request_id: req.request_id,
                            position: None,
                        });
                    let _ = write_and_flush(sink, &frame[..len]);
                    return;
                };
                if !activate_tree(&mut self.hl, bs) {
                    let (frame, len) =
                        encode_textobject_target_result_fixed(&TextobjectTargetResult {
                            request_id: req.request_id,
                            position: None,
                        });
                    let _ = write_and_flush(sink, &frame[..len]);
                    return;
                }
                let position = self.hl.find_textobject_target(
                    &bs.source,
                    req.kind,
                    req.direction,
                    req.row,
                    req.col,
                    req.count,
                );
                save_tree_to_buffer(&mut self.hl, bs);
                if self.hl.budget.is_exceeded() {
                    self.send_budget_exceeded(
                        sink,
                        BudgetSubject::Request,
                        req.buffer_id,
                        req.request_id,
                    );
                    return;
                }
                let (frame, len) = encode_textobject_target_result_fixed(&TextobjectTargetResult {
                    request_id: req.request_id,
                    position,
                });
                let _ = write_and_flush(sink, &frame[..len]);
            }
            ParserCommandRef::RequestDocumentSymbols(req) => {
                let Some(bs) = self.buffers.get_mut(&req.buffer_id) else {
                    self.send_event(
                        sink,
                        &ParserEvent::DocumentSymbolsResult(DocumentSymbolsResult {
                            request_id: req.request_id,
                            symbols: Vec::new(),
                        }),
                    );
                    return;
                };
                if !activate_tree(&mut self.hl, bs) {
                    self.send_event(
                        sink,
                        &ParserEvent::DocumentSymbolsResult(DocumentSymbolsResult {
                            request_id: req.request_id,
                            symbols: Vec::new(),
                        }),
                    );
                    return;
                }
                let symbols = self.hl.collect_symbols(&bs.source);
                save_tree_to_buffer(&mut self.hl, bs);
                if self.hl.budget.is_exceeded() {
                    self.send_budget_exceeded(
                        sink,
                        BudgetSubject::Request,
                        req.buffer_id,
                        req.request_id,
                    );
                    return;
                }
                self.send_document_symbols_or_empty(sink, req.request_id, symbols);
            }
            ParserCommandRef::RequestMatchItem(req) => {
                let position = self.buffers.get_mut(&req.buffer_id).and_then(|bs| {
                    if !activate_tree(&mut self.hl, bs) {
                        return None;
                    }
                    let res = self.hl.find_matching_item(&bs.source, req.row, req.col);
                    save_tree_to_buffer(&mut self.hl, bs);
                    res
                });
                let (frame, len) = encode_match_item_result_fixed(&MatchItemResult {
                    request_id: req.request_id,
                    position,
                });
                let _ = write_and_flush(sink, &frame[..len]);
            }
            ParserCommandRef::RequestStructuralNav(req) => {
                let info = self.buffers.get_mut(&req.buffer_id).and_then(|bs| {
                    if !activate_tree(&mut self.hl, bs) {
                        return None;
                    }
                    let res = self.hl.structural_nav(req.row, req.col, req.action);
                    save_tree_to_buffer(&mut self.hl, bs);
                    res
                });
                self.send_event(
                    sink,
                    &ParserEvent::NodeInfo(NodeInfo {
                        request_id: req.request_id,
                        info,
                    }),
                );
            }
            ParserCommandRef::RequestAncestorChain(req) => self.handle_ancestor_chain(*req, sink),
            ParserCommandRef::LoadGrammar(lg) => {
                let loaded = (|| -> Result<(), ()> {
                    let name = std::str::from_utf8(lg.name).map_err(|_| ())?;
                    let path = std::str::from_utf8(lg.path).map_err(|_| ())?;
                    self.hl.load_grammar(name, Path::new(path)).map_err(|_| ())
                })();
                self.send_event(
                    sink,
                    &ParserEvent::GrammarLoaded(GrammarLoaded {
                        success: loaded.is_ok(),
                        name: lg.name.to_vec(),
                    }),
                );
            }
            ParserCommandRef::QueryLanguageAt(q) => {
                let lang_name = if q.buffer_id == BARRIER_BUFFER_ID {
                    None
                } else {
                    self.buffers.get_mut(&q.buffer_id).and_then(|bs| {
                        if !activate_tree(&mut self.hl, bs) {
                            return None;
                        }
                        let lang = self
                            .hl
                            .language_at(&bs.injection_ranges, q.byte_offset)
                            .map(<[u8]>::to_vec);
                        save_tree_to_buffer(&mut self.hl, bs);
                        lang
                    })
                };
                self.send_event(
                    sink,
                    &ParserEvent::LanguageAtResponse(LanguageAtResponse {
                        request_id: q.request_id,
                        name: lang_name.unwrap_or_default(),
                    }),
                );
            }
            ParserCommandRef::CloseBuffer(cb) => {
                self.buffers.remove(&cb.buffer_id);
            }
        }
    }

    fn handle_ancestor_chain<S: PortSink>(&mut self, req: RequestAncestorChain, sink: &mut S) {
        let ranges = if let Some(bs) = self.buffers.get_mut(&req.buffer_id)
            && activate_tree(&mut self.hl, bs)
        {
            let ranges = self.hl.ancestor_chain(req.row, req.col);
            save_tree_to_buffer(&mut self.hl, bs);
            if self.hl.budget.is_exceeded() {
                self.send_budget_exceeded(
                    sink,
                    BudgetSubject::Request,
                    req.buffer_id,
                    req.request_id,
                );
                return;
            }
            ranges
        } else {
            None
        };
        self.send_event(
            sink,
            &ParserEvent::AncestorChainResult(AncestorChainResult {
                request_id: req.request_id,
                ranges,
            }),
        );
    }

    fn handle_request_indent<S: PortSink>(&mut self, req: RequestIndent, sink: &mut S) {
        let Some(bs) = self.buffers.get_mut(&req.buffer_id) else {
            send_indent_unavailable(sink, req.request_id);
            return;
        };
        if !activate_tree(&mut self.hl, bs) {
            send_indent_unavailable(sink, req.request_id);
            return;
        }
        let level = self.hl.compute_indent(req.line);
        save_tree_to_buffer(&mut self.hl, bs);

        if self.hl.budget.is_exceeded() {
            self.send_budget_exceeded(sink, BudgetSubject::Request, req.buffer_id, req.request_id);
        } else if let Some(indent_level) = level {
            let frame = encode_indent_result_fixed(&IndentResult {
                request_id: req.request_id,
                line: req.line,
                indent_level,
            });
            let _ = write_and_flush(sink, &frame);
        } else {
            send_indent_unavailable(sink, req.request_id);
        }
    }

    fn handle_set_query<F, S: PortSink>(
        &mut self,
        buffer_id: u32,
        query_bytes: &[u8],
        sink: &mut S,
        setter: F,
    ) where
        F: FnOnce(&mut Highlighter, &str) -> Result<(), HighlightError>,
    {
        let Ok(source) = std::str::from_utf8(query_bytes) else {
            self.emit_log(
                sink,
                LogLevel::Warn,
                format!("set_query: invalid UTF-8 query for buffer {buffer_id}"),
            );
            return;
        };
        if let Some(bs) = self.buffers.get_mut(&buffer_id) {
            if !activate_buffer(&mut self.hl, bs) {
                return;
            }
            let res = setter(&mut self.hl, source);
            save_tree_to_buffer(&mut self.hl, bs);
            if let Err(err) = res {
                self.emit_log(
                    sink,
                    LogLevel::Warn,
                    format!("set_query: query compilation failed for buffer {buffer_id}: {err:?}"),
                );
            }
        } else if let Err(err) = setter(&mut self.hl, source) {
            self.emit_log(
                sink,
                LogLevel::Warn,
                format!("set_query: query compilation failed for buffer {buffer_id}: {err:?}"),
            );
        }
    }

    fn handle_parse_buffer<S: PortSink>(&mut self, pb: ParseBufferRef<'_>, sink: &mut S) {
        let bs = self.buffers.entry(pb.buffer_id).or_default();

        if !activate_buffer(&mut self.hl, bs) {
            bs.discard_trees();
            if bs.language_name.is_none() {
                self.buffers.remove(&pb.buffer_id);
            }
            self.emit_log(
                sink,
                LogLevel::Err,
                format!(
                    "parse_buffer: activation failed for buffer {}",
                    pb.buffer_id
                ),
            );
            return;
        }

        bs.set_source(pb.source);
        if let Err(err) = self.hl.parse_full(&bs.source, Some(&mut bs.injections)) {
            if err == HighlightError::BudgetExceeded {
                self.stop_parse(pb.buffer_id, pb.version, sink);
                return;
            }
            self.emit_log(
                sink,
                LogLevel::Err,
                format!(
                    "parse_buffer: parse failed for buffer {}: {err:?}",
                    pb.buffer_id
                ),
            );
            self.discard_parse(pb.buffer_id);
            return;
        }

        self.send_parse_results(pb.buffer_id, pb.version, sink);
        if let Some(bs) = self.buffers.get_mut(&pb.buffer_id) {
            save_tree_to_buffer(&mut self.hl, bs);
        }
    }

    fn handle_edit_buffer<S: PortSink>(&mut self, eb: &EditBufferRef<'_>, sink: &mut S) {
        let Some(bs) = self.buffers.get_mut(&eb.buffer_id) else {
            self.request_reparse(sink, eb.buffer_id);
            return;
        };

        // FIFO and parse completion give the worker the base identity. An edit
        // cannot establish that base, even if all its byte ranges happen to fit.
        if !activate_tree(&mut self.hl, bs) || bs.apply_edits(eb.edits.iter()).is_err() {
            bs.source.clear();
            self.discard_parse(eb.buffer_id);
            self.request_reparse(sink, eb.buffer_id);
            return;
        }

        if let Err(err) =
            self.hl
                .parse_incremental(eb.edits.iter(), &bs.source, Some(&mut bs.injections))
        {
            if err == HighlightError::BudgetExceeded {
                self.stop_parse(eb.buffer_id, eb.version, sink);
                return;
            }
            self.emit_log(
                sink,
                LogLevel::Err,
                format!(
                    "edit_buffer: parse failed for buffer {}: {err:?}",
                    eb.buffer_id
                ),
            );
            self.discard_parse(eb.buffer_id);
            return;
        }

        self.send_parse_results(eb.buffer_id, eb.version, sink);
        if let Some(bs) = self.buffers.get_mut(&eb.buffer_id) {
            save_tree_to_buffer(&mut self.hl, bs);
        }
    }

    fn send_parse_results<S: PortSink>(&mut self, buffer_id: u32, version: u32, sink: &mut S) {
        if self
            .send_highlight_completion(buffer_id, version, sink)
            .is_err()
        {
            self.stop_parse(buffer_id, version, sink);
            return;
        }

        if self.hl.fold_query.is_some() {
            match self.hl.run_fold_query() {
                Err(HighlightError::BudgetExceeded) => {
                    self.stop_parse(buffer_id, version, sink);
                    return;
                }
                Ok(Some(ranges)) => {
                    self.send_event(
                        sink,
                        &ParserEvent::FoldRanges(FoldRanges {
                            buffer_id,
                            version,
                            ranges,
                        }),
                    );
                }
                Ok(None) | Err(_) => {}
            }
        }

        self.send_parse_complete(sink, buffer_id, version);
    }

    fn send_highlight_completion<S: PortSink>(
        &mut self,
        buffer_id: u32,
        version: u32,
        sink: &mut S,
    ) -> Result<(), ()> {
        if !self.hl.has_highlight_query() {
            self.send_empty_highlight(buffer_id, version, sink);
            return Ok(());
        }

        let hl_res = {
            let Some(bs) = self.buffers.get_mut(&buffer_id) else {
                return Ok(());
            };
            self.hl
                .highlight_with_injections(&bs.source, Some(&mut bs.injections))
        };

        let result = match hl_res {
            Ok(r) => r,
            Err(HighlightError::BudgetExceeded) => return Err(()),
            Err(err) => {
                self.emit_log(
                    sink,
                    LogLevel::Err,
                    format!("highlight generation failed for buffer {buffer_id}: {err:?}"),
                );
                self.send_empty_highlight(buffer_id, version, sink);
                return Ok(());
            }
        };

        let (encode_ok, source_copy) = {
            let Some(bs) = self.buffers.get_mut(&buffer_id) else {
                return Ok(());
            };
            bs.injection_ranges = result.injection_ranges;

            self.scratch.clear();
            let res = encode_highlight_line_spans_into(
                &mut self.scratch,
                buffer_id,
                version,
                &bs.source,
                &result.spans,
            );
            let source_copy = if res.is_err() {
                Some(bs.source.clone())
            } else {
                None
            };
            (res, source_copy)
        };

        if let Err(err) = encode_ok {
            self.emit_log(
                sink,
                LogLevel::Err,
                format!("highlight results failed for buffer {buffer_id}: {err:?}"),
            );
            self.send_empty_line_spans(&source_copy.unwrap_or_default(), buffer_id, version, sink);
        } else {
            let names_event = ParserEvent::HighlightNames(HighlightNames {
                buffer_id,
                names: result.capture_names,
            });
            self.aux_scratch.clear();
            if encode_event_into(&names_event, &mut self.aux_scratch).is_ok() {
                let _ = sink.write_frame(&self.aux_scratch);
            }
            let _ = sink.write_frame(&self.scratch);

            if !result.conceal_spans.is_empty() {
                let conceal_event = ParserEvent::ConcealSpans(ConcealSpans {
                    buffer_id,
                    version,
                    spans: result
                        .conceal_spans
                        .into_iter()
                        .map(|s| CoreConcealSpan {
                            start_byte: s.start_byte,
                            end_byte: s.end_byte,
                            replacement: s.replacement,
                        })
                        .collect(),
                });
                self.aux_scratch.clear();
                if encode_event_into(&conceal_event, &mut self.aux_scratch).is_ok() {
                    let _ = sink.write_frame(&self.aux_scratch);
                }
            }
            let _ = sink.flush();
        }

        self.send_injection_ranges(buffer_id, sink);
        Ok(())
    }

    fn send_empty_highlight<S: PortSink>(&mut self, buffer_id: u32, version: u32, sink: &mut S) {
        let source_copy = if let Some(bs) = self.buffers.get_mut(&buffer_id) {
            bs.discard_injections();
            bs.source.clone()
        } else {
            Vec::new()
        };
        self.send_empty_line_spans(&source_copy, buffer_id, version, sink);
        self.send_injection_ranges(buffer_id, sink);
    }

    fn send_empty_line_spans<S: PortSink>(
        &mut self,
        source: &[u8],
        buffer_id: u32,
        version: u32,
        sink: &mut S,
    ) {
        self.scratch.clear();
        if encode_highlight_line_spans_into(&mut self.scratch, buffer_id, version, source, &[])
            .is_ok()
        {
            let _ = write_and_flush(sink, &self.scratch);
        }
    }

    fn send_injection_ranges<S: PortSink>(&mut self, buffer_id: u32, sink: &mut S) {
        let (ranges, reported) = match self.buffers.get(&buffer_id) {
            Some(bs) => (bs.injection_ranges.clone(), bs.injection_ranges_reported),
            None => return,
        };
        if ranges.is_empty() && !reported {
            return;
        }
        let non_empty = !ranges.is_empty();
        self.scratch.clear();
        let event = ParserEvent::InjectionRanges(InjectionRanges { buffer_id, ranges });
        match encode_event_into(&event, &mut self.scratch) {
            Ok(()) => {
                if write_and_flush(sink, &self.scratch).is_ok()
                    && let Some(bs) = self.buffers.get_mut(&buffer_id)
                {
                    bs.injection_ranges_reported = non_empty;
                }
            }
            Err(_) => {
                let count = self
                    .buffers
                    .get(&buffer_id)
                    .map_or(0, |bs| bs.injection_ranges.len());
                self.emit_log(
                    sink,
                    LogLevel::Err,
                    format!("injection ranges of buffer {buffer_id} do not fit one frame: {count} ranges"),
                );
                if let Some(bs) = self.buffers.get_mut(&buffer_id) {
                    bs.injection_ranges.clear();
                }
                self.send_injection_ranges(buffer_id, sink);
            }
        }
    }

    fn request_reparse<S: PortSink>(&mut self, sink: &mut S, buffer_id: u32) {
        self.emit_log(
            sink,
            LogLevel::Warn,
            format!("edit_buffer: no usable base or stale deltas for buffer {buffer_id}, requesting full reparse"),
        );
        let frame = encode_request_reparse_fixed(&RequestReparse { buffer_id });
        let _ = write_and_flush(sink, &frame);
    }

    fn discard_parse(&mut self, buffer_id: u32) {
        self.hl.tree = None;
        if let Some(bs) = self.buffers.get_mut(&buffer_id) {
            bs.discard_trees();
        }
    }

    fn stop_parse<S: PortSink>(&mut self, buffer_id: u32, version: u32, sink: &mut S) {
        self.discard_parse(buffer_id);
        self.send_budget_exceeded(sink, BudgetSubject::Parse, buffer_id, version);
    }

    fn send_budget_exceeded<S: PortSink>(
        &mut self,
        sink: &mut S,
        subject: BudgetSubject,
        buffer_id: u32,
        id: u32,
    ) {
        let frame = encode_budget_exceeded_fixed(&BudgetExceeded {
            subject,
            buffer_id,
            id,
        });
        let _ = write_and_flush(sink, &frame);
    }

    fn send_parse_complete<S: PortSink>(&mut self, sink: &mut S, buffer_id: u32, version: u32) {
        let frame = encode_parse_complete_fixed(&ParseComplete { buffer_id, version });
        let _ = write_and_flush(sink, &frame);
    }

    fn send_document_symbols_or_empty<S: PortSink>(
        &mut self,
        sink: &mut S,
        request_id: u32,
        symbols: Vec<minga_parser_core::DocumentSymbol>,
    ) {
        self.scratch.clear();
        let event = ParserEvent::DocumentSymbolsResult(DocumentSymbolsResult {
            request_id,
            symbols,
        });
        if encode_event_into(&event, &mut self.scratch).is_ok() {
            let _ = write_and_flush(sink, &self.scratch);
            return;
        }
        let empty = ParserEvent::DocumentSymbolsResult(DocumentSymbolsResult {
            request_id,
            symbols: Vec::new(),
        });
        self.scratch.clear();
        if encode_event_into(&empty, &mut self.scratch).is_ok() {
            let _ = write_and_flush(sink, &self.scratch);
        }
    }

    fn send_event<S: PortSink>(&mut self, sink: &mut S, event: &ParserEvent) {
        self.scratch.clear();
        if encode_event_into(event, &mut self.scratch).is_ok() {
            let _ = write_and_flush(sink, &self.scratch);
        }
    }

    fn emit_log<S: PortSink>(&mut self, sink: &mut S, level: LogLevel, msg: String) {
        let mut msg_bytes = msg.into_bytes();
        if msg_bytes.len() > 4096 {
            msg_bytes.truncate(4096);
        }
        self.scratch.clear();
        let event = ParserEvent::LogMessage(LogMessage {
            level,
            msg: msg_bytes,
        });
        if encode_event_into(&event, &mut self.scratch).is_ok() {
            let _ = write_and_flush(sink, &self.scratch);
        }
    }
}

/// Encodes a Packet4 panic log frame and writes it to stdout best-effort.
pub fn emit_panic_log_to_stdout(msg: &str) {
    let mut bytes = msg.as_bytes();
    if bytes.len() > 4096 {
        bytes = &bytes[..4096];
    }
    let event = ParserEvent::LogMessage(LogMessage {
        level: LogLevel::Err,
        msg: bytes.to_vec(),
    });
    let mut payload = Vec::new();
    if encode_event_into(&event, &mut payload).is_err() {
        return;
    }
    let mut framed = Vec::new();
    if encode_packet_into(&payload, &mut framed).is_err() {
        return;
    }
    let mut stdout = io::stdout();
    let _ = stdout.write_all(&framed);
    let _ = stdout.flush();
}

fn activate_tree(hl: &mut Highlighter, bs: &mut BufferState) -> bool {
    bs.tree.is_some() && activate_buffer(hl, bs)
}

fn activate_buffer(hl: &mut Highlighter, bs: &mut BufferState) -> bool {
    let Some(ref lang_name) = bs.language_name else {
        return false;
    };
    let lang_changed = hl.current_language_name.as_deref() != Some(lang_name.as_str());
    if lang_changed {
        if !hl.set_language(lang_name) {
            return false;
        }
    } else if hl.current_language.is_none() {
        return false;
    }
    hl.tree = bs.tree.take();
    hl.current_language.is_some()
}

fn save_tree_to_buffer(hl: &mut Highlighter, bs: &mut BufferState) {
    bs.tree = hl.tree.take();
}

fn send_indent_unavailable<S: PortSink>(sink: &mut S, request_id: u32) {
    let _ = write_and_flush(sink, &encode_indent_unavailable_fixed(request_id));
}

fn write_and_flush<S: PortSink>(sink: &mut S, payload: &[u8]) -> io::Result<()> {
    sink.write_frame(payload)?;
    sink.flush()
}

fn read_exact_or_eof<R: Read>(reader: &mut R, mut buf: &mut [u8]) -> io::Result<bool> {
    while !buf.is_empty() {
        match reader.read(buf) {
            Ok(0) => return Ok(false),
            Ok(n) => {
                buf = &mut buf[n..];
            }
            Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(err) => return Err(err),
        }
    }
    Ok(true)
}

#[cfg(test)]
#[path = "../../minga-parser-core/src/test_support.rs"]
mod test_support;

#[cfg(test)]
mod tests {
    mod incremental;

    use std::io::Cursor;

    use minga_parser_core::{
        BARRIER_BUFFER_ID, BudgetSubject, EditBuffer, EditDelta, LoadGrammar, MAX_PACKET_BYTES,
        OP_EDIT_BUFFER, OP_PARSE_BUFFER, OP_SET_LANGUAGE, ParseBuffer, ParserCommand,
        QueryLanguageAt, RequestDocumentSymbols, RequestIndent, RequestMatchItem,
        RequestStructuralNav, RequestTextobject, RequestTextobjectTarget, SetBudget,
        SetHighlightQuery, SetIndentQuery, SetLanguage, StructuralNavAction, TextobjectDirection,
        TextobjectKind, encode_packet_into, types::MAX_NODE_TYPE_NAME_BYTES,
    };

    use super::test_support::{Json, base64_decode, parse_json};
    use super::*;
    use crate::query_loader::{self, QueryType};

    const BEAM_TO_PARSER_JSON: &str =
        include_str!("../../../test/fixtures/protocol_golden/beam_to_parser.json");
    const PARSER_TO_BEAM_JSON: &str =
        include_str!("../../../test/fixtures/protocol_golden/parser_to_beam.json");

    fn fixture_payload(fixture: &Json) -> Vec<u8> {
        base64_decode(fixture.get("payload").and_then(Json::as_str).unwrap()).unwrap()
    }

    fn named_payload(fixtures: &Json, name: &str) -> Vec<u8> {
        let fixture = fixtures
            .as_array()
            .unwrap()
            .iter()
            .find(|fixture| fixture.get("name").and_then(Json::as_str) == Some(name))
            .unwrap_or_else(|| panic!("missing parser fixture {name}"));
        fixture_payload(fixture)
    }

    fn encode_command_bytes(cmd: &ParserCommand) -> Vec<u8> {
        let mut out = Vec::new();
        match cmd {
            ParserCommand::SetLanguage(c) => {
                out.push(OP_SET_LANGUAGE);
                out.extend_from_slice(&c.buffer_id.to_be_bytes());
                out.extend_from_slice(&(c.name.len() as u16).to_be_bytes());
                out.extend_from_slice(&c.name);
            }
            ParserCommand::ParseBuffer(c) => {
                out.push(OP_PARSE_BUFFER);
                out.extend_from_slice(&c.buffer_id.to_be_bytes());
                out.extend_from_slice(&c.version.to_be_bytes());
                out.extend_from_slice(&(c.source.len() as u32).to_be_bytes());
                out.extend_from_slice(&c.source);
            }
            ParserCommand::SetHighlightQuery(c) => {
                out.push(minga_parser_core::OP_SET_HIGHLIGHT_QUERY);
                out.extend_from_slice(&c.buffer_id.to_be_bytes());
                out.extend_from_slice(&(c.query.len() as u32).to_be_bytes());
                out.extend_from_slice(&c.query);
            }
            ParserCommand::SetIndentQuery(c) => {
                out.push(minga_parser_core::OP_SET_INDENT_QUERY);
                out.extend_from_slice(&c.buffer_id.to_be_bytes());
                out.extend_from_slice(&(c.query.len() as u32).to_be_bytes());
                out.extend_from_slice(&c.query);
            }
            ParserCommand::LoadGrammar(c) => {
                out.push(minga_parser_core::OP_LOAD_GRAMMAR);
                out.extend_from_slice(&(c.name.len() as u16).to_be_bytes());
                out.extend_from_slice(&c.name);
                out.extend_from_slice(&(c.path.len() as u16).to_be_bytes());
                out.extend_from_slice(&c.path);
            }
            ParserCommand::QueryLanguageAt(c) => {
                out.push(minga_parser_core::OP_QUERY_LANGUAGE_AT);
                out.extend_from_slice(&c.buffer_id.to_be_bytes());
                out.extend_from_slice(&c.request_id.to_be_bytes());
                out.extend_from_slice(&c.byte_offset.to_be_bytes());
            }
            ParserCommand::EditBuffer(c) => {
                out.push(OP_EDIT_BUFFER);
                out.extend_from_slice(&c.buffer_id.to_be_bytes());
                out.extend_from_slice(&c.version.to_be_bytes());
                out.extend_from_slice(&(c.edits.len() as u16).to_be_bytes());
                for d in &c.edits {
                    out.extend_from_slice(&d.start_byte.to_be_bytes());
                    out.extend_from_slice(&d.old_end_byte.to_be_bytes());
                    out.extend_from_slice(&d.new_end_byte.to_be_bytes());
                    out.extend_from_slice(&d.start_row.to_be_bytes());
                    out.extend_from_slice(&d.start_col.to_be_bytes());
                    out.extend_from_slice(&d.old_end_row.to_be_bytes());
                    out.extend_from_slice(&d.old_end_col.to_be_bytes());
                    out.extend_from_slice(&d.new_end_row.to_be_bytes());
                    out.extend_from_slice(&d.new_end_col.to_be_bytes());
                    out.extend_from_slice(&(d.text.len() as u32).to_be_bytes());
                    out.extend_from_slice(&d.text);
                }
            }
            ParserCommand::RequestIndent(c) => {
                out.push(OP_REQUEST_INDENT);
                out.extend_from_slice(&c.buffer_id.to_be_bytes());
                out.extend_from_slice(&c.request_id.to_be_bytes());
                out.extend_from_slice(&c.line.to_be_bytes());
            }
            ParserCommand::RequestTextobject(c) => {
                out.push(minga_parser_core::OP_REQUEST_TEXTOBJECT);
                out.extend_from_slice(&c.buffer_id.to_be_bytes());
                out.extend_from_slice(&c.request_id.to_be_bytes());
                out.extend_from_slice(&c.row.to_be_bytes());
                out.extend_from_slice(&c.col.to_be_bytes());
                out.extend_from_slice(&(c.capture_name.len() as u16).to_be_bytes());
                out.extend_from_slice(&c.capture_name);
            }
            ParserCommand::CloseBuffer(c) => {
                out.push(minga_parser_core::OP_CLOSE_BUFFER);
                out.extend_from_slice(&c.buffer_id.to_be_bytes());
            }
            ParserCommand::RequestMatchItem(c) => {
                out.push(minga_parser_core::OP_REQUEST_MATCH_ITEM);
                out.extend_from_slice(&c.buffer_id.to_be_bytes());
                out.extend_from_slice(&c.request_id.to_be_bytes());
                out.extend_from_slice(&c.row.to_be_bytes());
                out.extend_from_slice(&c.col.to_be_bytes());
            }
            ParserCommand::RequestAncestorChain(c) => {
                out.push(OP_REQUEST_ANCESTOR_CHAIN);
                out.extend_from_slice(&c.buffer_id.to_be_bytes());
                out.extend_from_slice(&c.request_id.to_be_bytes());
                out.extend_from_slice(&c.row.to_be_bytes());
                out.extend_from_slice(&c.col.to_be_bytes());
            }
            ParserCommand::RequestStructuralNav(c) => {
                out.push(minga_parser_core::OP_REQUEST_STRUCTURAL_NAV);
                out.extend_from_slice(&c.buffer_id.to_be_bytes());
                out.extend_from_slice(&c.request_id.to_be_bytes());
                out.extend_from_slice(&c.row.to_be_bytes());
                out.extend_from_slice(&c.col.to_be_bytes());
                out.push(c.action.to_wire());
            }
            ParserCommand::RequestTextobjectTarget(c) => {
                out.push(minga_parser_core::OP_REQUEST_TEXTOBJECT_TARGET);
                out.extend_from_slice(&c.buffer_id.to_be_bytes());
                out.extend_from_slice(&c.request_id.to_be_bytes());
                out.extend_from_slice(&c.row.to_be_bytes());
                out.extend_from_slice(&c.col.to_be_bytes());
                out.push(c.kind.to_wire());
                out.push(c.direction.to_wire());
                out.extend_from_slice(&c.count.to_be_bytes());
            }
            ParserCommand::RequestDocumentSymbols(c) => {
                out.push(minga_parser_core::OP_REQUEST_DOCUMENT_SYMBOLS);
                out.extend_from_slice(&c.buffer_id.to_be_bytes());
                out.extend_from_slice(&c.request_id.to_be_bytes());
            }
            ParserCommand::SetBudget(c) => {
                out.push(minga_parser_core::OP_SET_BUDGET);
                out.extend_from_slice(&c.milliseconds.to_be_bytes());
            }
            other => panic!("unsupported helper cmd in test: {other:?}"),
        }
        out
    }

    fn run_cmds(rt: &mut ParserRuntime, cmds: &[ParserCommand]) -> Vec<Vec<u8>> {
        let mut payload = Vec::new();
        for c in cmds {
            payload.extend_from_slice(&encode_command_bytes(c));
        }
        let mut sink = RecordingSink::default();
        rt.run_packet(&payload, &mut sink);
        sink.frames
    }

    #[test]
    fn all_49_builtin_languages_and_embedded_queries_are_valid() {
        let mut rt = ParserRuntime::new();
        assert_eq!(minga_treesitter_sys::BUILTIN_LANGUAGES.len(), 49);

        for &name in minga_treesitter_sys::BUILTIN_LANGUAGES {
            assert!(
                rt.hl.has_language(name),
                "built-in language {name} missing from Highlighter"
            );
            assert!(
                rt.hl.set_language(name),
                "Highlighter::set_language failed for {name}"
            );
            if query_loader::resolve(name, QueryType::Highlights).is_some() {
                assert!(
                    rt.hl.has_highlight_query(),
                    "highlight query failed to compile for {name}"
                );
            }
            let lang = rt.hl.registered_language(name).unwrap().clone();
            for qtype in [
                QueryType::Injections,
                QueryType::Folds,
                QueryType::Indents,
                QueryType::Textobjects,
                QueryType::Tags,
            ] {
                if let Some(src) = query_loader::resolve(name, qtype) {
                    assert!(
                        minga_treesitter_sys::Query::new(&lang, &src).is_ok(),
                        "embedded query {} failed to compile for {name}",
                        qtype.filename()
                    );
                }
            }
        }
    }

    #[test]
    fn port_parse_buffer_highlight_names_spans_and_complete() {
        let mut rt = ParserRuntime::new();
        let frames = run_cmds(
            &mut rt,
            &[
                ParserCommand::SetLanguage(SetLanguage {
                    buffer_id: 1,
                    name: b"elixir".to_vec(),
                }),
                ParserCommand::ParseBuffer(ParseBuffer {
                    buffer_id: 1,
                    version: 1,
                    source: b"defmodule Foo do\n  def bar, do: :ok\nend\n".to_vec(),
                }),
            ],
        );

        assert!(frames.len() >= 3);
        assert_eq!(frames[0][0], minga_parser_core::OP_HIGHLIGHT_NAMES);
        assert_eq!(frames[1][0], minga_parser_core::OP_HIGHLIGHT_LINE_SPANS);
        assert_eq!(
            frames.last().unwrap()[0],
            minga_parser_core::OP_PARSE_COMPLETE
        );
    }

    #[test]
    fn port_multi_buffer_isolation_keeps_trees_and_injection_ranges_separate() {
        let mut rt = ParserRuntime::new();
        let md_src = b"# Heading\n```elixir\ndef foo, do: 1\n```\n";
        let ex_src = b"def bar, do: 2\n";

        let _ = run_cmds(
            &mut rt,
            &[
                ParserCommand::SetLanguage(SetLanguage {
                    buffer_id: 10,
                    name: b"markdown".to_vec(),
                }),
                ParserCommand::ParseBuffer(ParseBuffer {
                    buffer_id: 10,
                    version: 1,
                    source: md_src.to_vec(),
                }),
                ParserCommand::SetLanguage(SetLanguage {
                    buffer_id: 20,
                    name: b"elixir".to_vec(),
                }),
                ParserCommand::ParseBuffer(ParseBuffer {
                    buffer_id: 20,
                    version: 1,
                    source: ex_src.to_vec(),
                }),
            ],
        );

        let frames_q10 = run_cmds(
            &mut rt,
            &[ParserCommand::QueryLanguageAt(QueryLanguageAt {
                buffer_id: 10,
                request_id: 1,
                byte_offset: 22,
            })],
        );
        assert_eq!(frames_q10.len(), 1);
        assert_eq!(frames_q10[0][0], minga_parser_core::OP_LANGUAGE_AT_RESPONSE);
        let name_len_10 = u16::from_be_bytes([frames_q10[0][5], frames_q10[0][6]]) as usize;
        assert_eq!(&frames_q10[0][7..7 + name_len_10], b"elixir");

        let frames_q20 = run_cmds(
            &mut rt,
            &[ParserCommand::QueryLanguageAt(QueryLanguageAt {
                buffer_id: 20,
                request_id: 2,
                byte_offset: 5,
            })],
        );
        let name_len_20 = u16::from_be_bytes([frames_q20[0][5], frames_q20[0][6]]) as usize;
        assert_eq!(&frames_q20[0][7..7 + name_len_20], b"elixir");

        let frames_q10_heading = run_cmds(
            &mut rt,
            &[ParserCommand::QueryLanguageAt(QueryLanguageAt {
                buffer_id: 10,
                request_id: 3,
                byte_offset: 0,
            })],
        );
        let name_len_h =
            u16::from_be_bytes([frames_q10_heading[0][5], frames_q10_heading[0][6]]) as usize;
        assert_eq!(&frames_q10_heading[0][7..7 + name_len_h], b"markdown");

        let frames_q10_inline = run_cmds(
            &mut rt,
            &[ParserCommand::QueryLanguageAt(QueryLanguageAt {
                buffer_id: 10,
                request_id: 4,
                byte_offset: 2,
            })],
        );
        let name_len_i =
            u16::from_be_bytes([frames_q10_inline[0][5], frames_q10_inline[0][6]]) as usize;
        assert_eq!(&frames_q10_inline[0][7..7 + name_len_i], b"markdown_inline");
        let layer_langs = rt.buffers.get(&10).unwrap().injections.layer_languages();
        assert!(layer_langs.contains(&"elixir"), "got {layer_langs:?}");
        assert!(
            layer_langs.contains(&"markdown_inline"),
            "got {layer_langs:?}"
        );
        assert_eq!(crate::highlighter::canonical_lang_name("ex"), "elixir");
    }

    #[test]
    fn port_barrier_and_missing_buffer_language_at_return_empty() {
        let mut rt = ParserRuntime::new();
        let frames = run_cmds(
            &mut rt,
            &[
                ParserCommand::QueryLanguageAt(QueryLanguageAt {
                    buffer_id: BARRIER_BUFFER_ID,
                    request_id: 99,
                    byte_offset: 0,
                }),
                ParserCommand::QueryLanguageAt(QueryLanguageAt {
                    buffer_id: 777,
                    request_id: 100,
                    byte_offset: 0,
                }),
            ],
        );
        assert_eq!(frames.len(), 2);
        assert_eq!(
            frames[0],
            &[
                minga_parser_core::OP_LANGUAGE_AT_RESPONSE,
                0,
                0,
                0,
                99,
                0,
                0
            ]
        );
        assert_eq!(
            frames[1],
            &[
                minga_parser_core::OP_LANGUAGE_AT_RESPONSE,
                0,
                0,
                0,
                100,
                0,
                0
            ]
        );
    }

    #[test]
    fn port_unknown_and_repeated_language_preparation_is_silent() {
        let commands = parse_json(BEAM_TO_PARSER_JSON).unwrap();
        let events = parse_json(PARSER_TO_BEAM_JSON).unwrap();
        let prepare_elixir = named_payload(&commands, "prepare_language.typical");
        let mut rt = ParserRuntime::new();
        let mut sink = RecordingSink::default();
        rt.run_packet(&prepare_elixir, &mut sink);

        let mut packet = named_payload(&commands, "prepare_language.multibyte");
        packet.extend_from_slice(&prepare_elixir);
        packet.extend_from_slice(&encode_command_bytes(&ParserCommand::QueryLanguageAt(
            QueryLanguageAt {
                buffer_id: BARRIER_BUFFER_ID,
                request_id: 1,
                byte_offset: 0,
            },
        )));
        rt.run_packet(&packet, &mut sink);
        assert_eq!(
            sink.frames,
            [named_payload(&events, "language_at_response.empty")]
        );
    }

    #[test]
    fn port_buffer_lifecycle_matches_golden_frames() {
        let commands = parse_json(BEAM_TO_PARSER_JSON).unwrap();
        let events = parse_json(PARSER_TO_BEAM_JSON).unwrap();
        let insert = named_payload(&commands, "edit_buffer.single_insert_utf8");
        let delete = named_payload(&commands, "edit_buffer.single_delete");

        let mut rt = ParserRuntime::new();
        let register_and_parse = |rt: &mut ParserRuntime, source: &[u8]| {
            run_cmds(
                rt,
                &[
                    ParserCommand::SetLanguage(SetLanguage {
                        buffer_id: 7,
                        name: b"elixir".to_vec(),
                    }),
                    ParserCommand::ParseBuffer(ParseBuffer {
                        buffer_id: 7,
                        version: 3,
                        source: source.to_vec(),
                    }),
                ],
            )
        };
        let complete = named_payload(&events, "parse_complete.typical");
        let initial = register_and_parse(&mut rt, b"# a # 123456789\n");
        assert_eq!(initial.last(), Some(&complete));

        let mut edit_sink = RecordingSink::default();
        rt.run_packet(&insert, &mut edit_sink);
        assert_eq!(
            edit_sink.frames.last().map(Vec::as_slice),
            Some(&[minga_parser_core::OP_PARSE_COMPLETE, 0, 0, 0, 7, 0, 0, 0, 2][..])
        );
        edit_sink.frames.clear();
        rt.run_packet(&delete, &mut edit_sink);
        assert_eq!(edit_sink.frames.last(), Some(&complete));
        assert_eq!(rt.buffers[&7].source, "# a λ\n# 189\n".as_bytes());

        // Late work in the same packet must not see or recreate the released tree.
        let mut packet = named_payload(&commands, "close_buffer.typical");
        packet.extend_from_slice(&insert);
        packet.extend_from_slice(&encode_command_bytes(&ParserCommand::QueryLanguageAt(
            QueryLanguageAt {
                buffer_id: 7,
                request_id: 1,
                byte_offset: 0,
            },
        )));
        let mut late = RecordingSink::default();
        rt.run_packet(&packet, &mut late);
        let [log, reparse, lang] = late.frames.as_slice() else {
            panic!("unexpected late-work frames: {:?}", late.frames);
        };
        assert_eq!(log[0], minga_parser_core::OP_LOG_MESSAGE);
        assert_eq!(*reparse, named_payload(&events, "request_reparse.typical"));
        assert_eq!(*lang, named_payload(&events, "language_at_response.empty"));
        assert!(!rt.buffers.contains_key(&7));

        let reopened = register_and_parse(&mut rt, b"# fresh\n");
        assert_eq!(reopened.last(), Some(&complete));
    }

    #[test]
    fn port_stale_edit_sends_request_reparse_and_valid_edit_updates_source() {
        let mut rt = ParserRuntime::new();
        let _ = run_cmds(
            &mut rt,
            &[
                ParserCommand::SetLanguage(SetLanguage {
                    buffer_id: 1,
                    name: b"elixir".to_vec(),
                }),
                ParserCommand::ParseBuffer(ParseBuffer {
                    buffer_id: 1,
                    version: 1,
                    source: b"x = 1\n".to_vec(),
                }),
            ],
        );

        let replace_number = |version| {
            ParserCommand::EditBuffer(EditBuffer {
                buffer_id: 1,
                version,
                edits: vec![EditDelta {
                    start_byte: 4,
                    old_end_byte: 5,
                    new_end_byte: 6,
                    start_row: 0,
                    start_col: 4,
                    old_end_row: 0,
                    old_end_col: 5,
                    new_end_row: 0,
                    new_end_col: 6,
                    text: b"42".to_vec(),
                }],
            })
        };
        let frames_ok = run_cmds(&mut rt, &[replace_number(2)]);
        assert_eq!(
            frames_ok.last().unwrap()[0],
            minga_parser_core::OP_PARSE_COMPLETE
        );
        assert_eq!(rt.buffers.get(&1).unwrap().source, b"x = 42\n");

        let frames_stale = run_cmds(
            &mut rt,
            &[ParserCommand::EditBuffer(EditBuffer {
                buffer_id: 1,
                version: 3,
                edits: vec![EditDelta {
                    start_byte: 99,
                    old_end_byte: 100,
                    new_end_byte: 101,
                    start_row: 0,
                    start_col: 99,
                    old_end_row: 0,
                    old_end_col: 100,
                    new_end_row: 0,
                    new_end_col: 101,
                    text: b"z".to_vec(),
                }],
            })],
        );
        let reparse = encode_request_reparse_fixed(&RequestReparse { buffer_id: 1 });
        let [log, reply] = frames_stale.as_slice() else {
            panic!("unexpected stale-edit frames: {frames_stale:?}");
        };
        assert_eq!(log[0], minga_parser_core::OP_LOG_MESSAGE);
        assert_eq!(reply.as_slice(), reparse);
        assert!(rt.buffers[&1].source.is_empty());
        assert!(rt.buffers[&1].tree.is_none());

        // Losing the base does not remove the slot's registration. A query must
        // still answer, and even an edit with no deltas cannot establish a base.
        let unavailable = run_cmds(
            &mut rt,
            &[
                ParserCommand::RequestIndent(RequestIndent {
                    buffer_id: 1,
                    request_id: 17,
                    line: 0,
                }),
                ParserCommand::EditBuffer(EditBuffer {
                    buffer_id: 1,
                    version: 4,
                    edits: Vec::new(),
                }),
            ],
        );
        let [indent, log, reply] = unavailable.as_slice() else {
            panic!("unexpected frames without a parse base: {unavailable:?}");
        };
        assert_eq!(indent.as_slice(), encode_indent_unavailable_fixed(17));
        assert_eq!(log[0], minga_parser_core::OP_LOG_MESSAGE);
        assert_eq!(reply.as_slice(), reparse);

        let restored = run_cmds(
            &mut rt,
            &[
                ParserCommand::ParseBuffer(ParseBuffer {
                    buffer_id: 1,
                    version: 5,
                    source: b"y = 7\n".to_vec(),
                }),
                replace_number(6),
            ],
        );
        let completions: Vec<_> = restored
            .iter()
            .map(Vec::as_slice)
            .filter(|frame| frame[0] == minga_parser_core::OP_PARSE_COMPLETE)
            .collect();
        assert_eq!(
            completions,
            [5, 6].map(|version| encode_parse_complete_fixed(&ParseComplete {
                buffer_id: 1,
                version,
            }))
        );
        assert_eq!(rt.buffers[&1].source, b"y = 42\n");
    }

    #[test]
    fn port_unavailable_parse_does_not_establish_an_incremental_base() {
        let mut rt = ParserRuntime::new();
        let unavailable = run_cmds(
            &mut rt,
            &[ParserCommand::ParseBuffer(ParseBuffer {
                buffer_id: 4242,
                version: 1,
                source: b"defmodule Unusable do\nend\n".to_vec(),
            })],
        );
        assert!(
            unavailable
                .iter()
                .all(|frame| frame[0] != minga_parser_core::OP_PARSE_COMPLETE)
        );

        let language = ParserCommand::SetLanguage(SetLanguage {
            buffer_id: 4242,
            name: b"elixir".to_vec(),
        });
        let edit = |version| {
            ParserCommand::EditBuffer(EditBuffer {
                buffer_id: 4242,
                version,
                edits: vec![EditDelta {
                    start_byte: 0,
                    old_end_byte: 0,
                    new_end_byte: 1,
                    start_row: 0,
                    start_col: 0,
                    old_end_row: 0,
                    old_end_col: 0,
                    new_end_row: 0,
                    new_end_col: 1,
                    text: b"#".to_vec(),
                }],
            })
        };

        let rejected = run_cmds(&mut rt, &[language, edit(2)]);
        assert_eq!(
            rejected.last().unwrap(),
            &encode_request_reparse_fixed(&RequestReparse { buffer_id: 4242 })
        );

        let repaired = run_cmds(
            &mut rt,
            &[
                ParserCommand::ParseBuffer(ParseBuffer {
                    buffer_id: 4242,
                    version: 3,
                    source: b"x = 1\n".to_vec(),
                }),
                edit(4),
            ],
        );
        let completions: Vec<_> = repaired
            .iter()
            .filter(|frame| frame[0] == minga_parser_core::OP_PARSE_COMPLETE)
            .map(Vec::as_slice)
            .collect();
        assert_eq!(
            completions,
            [
                &encode_parse_complete_fixed(&ParseComplete {
                    buffer_id: 4242,
                    version: 3
                }),
                &encode_parse_complete_fixed(&ParseComplete {
                    buffer_id: 4242,
                    version: 4
                }),
            ]
        );
        assert_eq!(rt.buffers[&4242].source, b"#x = 1\n");
    }

    #[test]
    fn port_edit_on_unknown_buffer_requests_reparse_without_leaking_slot() {
        let mut rt = ParserRuntime::new();
        let frames = run_cmds(
            &mut rt,
            &[ParserCommand::EditBuffer(EditBuffer {
                buffer_id: 4242,
                version: 1,
                edits: vec![EditDelta {
                    start_byte: 0,
                    old_end_byte: 0,
                    new_end_byte: 1,
                    start_row: 0,
                    start_col: 0,
                    old_end_row: 0,
                    old_end_col: 0,
                    new_end_row: 0,
                    new_end_col: 1,
                    text: b"x".to_vec(),
                }],
            })],
        );
        assert_eq!(frames.len(), 2);
        assert_eq!(frames[0][0], minga_parser_core::OP_LOG_MESSAGE);
        let msg = std::str::from_utf8(&frames[0][4..]).unwrap();
        assert!(
            msg.contains("no usable base or stale deltas for buffer 4242"),
            "got {msg}"
        );
        assert_eq!(frames[1][0], minga_parser_core::OP_REQUEST_REPARSE);
        assert!(!rt.buffers.contains_key(&4242));
    }

    #[test]
    fn port_parse_without_language_emits_no_highlight_or_parse_complete() {
        let mut rt = ParserRuntime::new();
        let frames = run_cmds(
            &mut rt,
            &[ParserCommand::ParseBuffer(ParseBuffer {
                buffer_id: 99,
                version: 1,
                source: b"defmodule A do\nend\n".to_vec(),
            })],
        );
        assert_eq!(frames.len(), 1);
        assert_eq!(frames[0][0], minga_parser_core::OP_LOG_MESSAGE);
        assert!(
            !frames
                .iter()
                .any(|f| f[0] == minga_parser_core::OP_HIGHLIGHT_LINE_SPANS)
        );
        assert!(
            !frames
                .iter()
                .any(|f| f[0] == minga_parser_core::OP_PARSE_COMPLETE)
        );
        assert!(!rt.buffers.contains_key(&99));
    }

    #[test]
    fn port_unknown_language_does_not_leak_empty_buffer_slot() {
        let mut rt = ParserRuntime::new();
        let frames = run_cmds(
            &mut rt,
            &[ParserCommand::SetLanguage(SetLanguage {
                buffer_id: 77,
                name: b"klingon".to_vec(),
            })],
        );
        assert!(frames.is_empty());
        assert!(!rt.buffers.contains_key(&77));
    }

    #[test]
    fn port_correlated_indent_unavailable_matches_golden_frames() {
        let fixtures = parse_json(include_str!(
            "../../../test/fixtures/protocol_golden/parser_indent_unavailable.json"
        ))
        .unwrap();
        let mut rt = ParserRuntime::new();
        run_cmds(
            &mut rt,
            &[ParserCommand::SetLanguage(SetLanguage {
                buffer_id: 1,
                name: b"elixir".to_vec(),
            })],
        );

        for fixture in fixtures.as_array().unwrap() {
            let name = fixture.get("name").and_then(Json::as_str).unwrap();
            let request_id = fixture
                .get("expected")
                .and_then(|expected| expected.get("RequestID"))
                .and_then(Json::as_u64)
                .and_then(|id| u32::try_from(id).ok())
                .unwrap();
            let payload = fixture_payload(fixture);

            // Both an unregistered buffer and a registered buffer without a tree reply.
            for buffer_id in [500, 1] {
                let frames = run_cmds(
                    &mut rt,
                    &[ParserCommand::RequestIndent(RequestIndent {
                        buffer_id,
                        request_id,
                        line: 0,
                    })],
                );
                assert_eq!(frames.len(), 1, "{name}: buffer {buffer_id}");
                assert_eq!(frames[0], payload, "{name}: buffer {buffer_id}");
            }
        }
    }

    fn parse_ancestor_fixture(rt: &mut ParserRuntime, language: &[u8], source: Vec<u8>) {
        let frames = run_cmds(
            rt,
            &[
                ParserCommand::SetLanguage(SetLanguage {
                    buffer_id: 1,
                    name: language.to_vec(),
                }),
                ParserCommand::ParseBuffer(ParseBuffer {
                    buffer_id: 1,
                    version: 1,
                    source,
                }),
            ],
        );
        assert_eq!(
            frames.last().unwrap()[0],
            minga_parser_core::OP_PARSE_COMPLETE
        );
    }

    fn ancestor_request(buffer_id: u32, request_id: u32, row: u32, col: u32) -> ParserCommand {
        ParserCommand::RequestAncestorChain(RequestAncestorChain {
            buffer_id,
            request_id,
            row,
            col,
        })
    }

    fn assert_ancestor_chain(frame: &[u8], request_id: u32, expected: &[[u32; 4]]) {
        assert_eq!(frame.len(), 9 + 16 * expected.len());
        assert_eq!(frame[0], 0x48);
        assert_eq!(frame[1..5], request_id.to_be_bytes());
        assert_eq!(
            frame[5..9],
            u32::try_from(expected.len()).unwrap().to_be_bytes()
        );
        for (record, range) in frame[9..].as_chunks::<16>().0.iter().zip(expected) {
            for (field, coordinate) in record.as_chunks::<4>().0.iter().zip(range) {
                assert_eq!(*field, coordinate.to_be_bytes());
            }
        }
    }

    #[test]
    fn port_ancestor_chain_emits_every_named_range_beyond_64_levels() {
        let mut rt = ParserRuntime::new();
        let depth = 96u32;
        let n = depth as usize;
        let source = format!("{}0{}", "[".repeat(n), "]".repeat(n)).into_bytes();
        parse_ancestor_fixture(&mut rt, b"json", source);

        // Run a real Packet4 input through the stream entry point.
        let payload = encode_command_bytes(&ancestor_request(1, 42, 0, depth));
        let mut stream = Vec::new();
        encode_packet_into(&payload, &mut stream).unwrap();
        let mut sink = RecordingSink::default();
        rt.run_stream(Cursor::new(stream), &mut sink).unwrap();

        let expected: Vec<_> = (0..=depth)
            .rev()
            .map(|start| [0, start, 0, 2 * depth + 1 - start])
            .collect();
        assert_eq!(sink.frames.len(), 1);
        assert_ancestor_chain(&sink.frames[0], 42, &expected);
    }

    #[test]
    fn port_ancestor_chain_orders_multiline_byte_ranges_and_keeps_equal_ranges() {
        let mut rt = ParserRuntime::new();
        parse_ancestor_fixture(
            &mut rt,
            b"javascript",
            "[\n  {\"é\": [\n    123\n  ]}\n]\n".as_bytes().to_vec(),
        );
        let frames = run_cmds(&mut rt, &[ancestor_request(1, 43, 2, 5)]);

        assert_eq!(frames.len(), 1);
        assert_ancestor_chain(
            &frames[0],
            43,
            &[
                [2, 4, 2, 7], // number
                [1, 9, 3, 3], // inner array; the key contains a two-byte character
                [1, 3, 3, 3], // pair
                [1, 2, 3, 4], // object
                [0, 0, 4, 1], // outer array
                [0, 0, 4, 1], // expression statement, not the program root
            ],
        );
    }

    #[test]
    fn port_ancestor_chain_distinguishes_root_only_from_missing_tree_and_buffer() {
        let mut rt = ParserRuntime::new();
        parse_ancestor_fixture(&mut rt, b"json", Vec::new());
        run_cmds(
            &mut rt,
            &[ParserCommand::SetLanguage(SetLanguage {
                buffer_id: 2,
                name: b"json".to_vec(),
            })],
        );

        let root = run_cmds(&mut rt, &[ancestor_request(1, 44, 0, 0)]);
        assert_eq!(root.len(), 1);
        assert_ancestor_chain(&root[0], 44, &[]);
        let no_tree = run_cmds(&mut rt, &[ancestor_request(2, 45, 0, 0)]);
        assert_eq!(no_tree, [[0x48, 0, 0, 0, 45]]);
        let no_buffer = run_cmds(&mut rt, &[ancestor_request(3, 46, 0, 0)]);
        assert_eq!(no_buffer, [[0x48, 0, 0, 0, 46]]);
    }

    #[test]
    fn port_ancestor_chain_budget_emits_no_prefix_and_preserves_tree_for_next_packet() {
        let mut rt = ParserRuntime::new();
        parse_ancestor_fixture(&mut rt, b"json", b"[[0]]".to_vec());

        let mut sink = RecordingSink::default();
        let request = encode_command_bytes(&ancestor_request(1, 47, 0, 2));
        let (command, _) = decode_command_ref_at(&request, 0).unwrap();
        // Stop after one range has been collected, without relying on wall time.
        rt.hl.budget.set_checks_left(2);
        rt.dispatch_command(&command, &mut sink);
        assert_eq!(sink.frames, [[0x45, 1, 0, 0, 0, 1, 0, 0, 0, 47]]);

        let frames = run_cmds(&mut rt, &[ancestor_request(1, 48, 0, 2)]);
        assert_eq!(frames.len(), 1);
        assert_ancestor_chain(&frames[0], 48, &[[0, 2, 0, 3], [0, 1, 0, 4], [0, 0, 0, 5]]);
        let barrier = run_cmds(
            &mut rt,
            &[ParserCommand::QueryLanguageAt(QueryLanguageAt {
                buffer_id: BARRIER_BUFFER_ID,
                request_id: 49,
                byte_offset: 0,
            })],
        );
        assert_eq!(barrier, [[0x33, 0, 0, 0, 49, 0, 0]]);
    }

    #[test]
    fn port_truncated_ancestor_chain_cannot_borrow_id_bytes_from_next_packet() {
        let mut rt = ParserRuntime::new();
        let request = encode_command_bytes(&ancestor_request(1, 0x0102_0304, 5, 6));
        let budget = encode_command_bytes(&ParserCommand::SetBudget(SetBudget {
            milliseconds: 1_000,
        }));
        let barrier = encode_command_bytes(&ParserCommand::QueryLanguageAt(QueryLanguageAt {
            buffer_id: BARRIER_BUFFER_ID,
            request_id: 50,
            byte_offset: 0,
        }));

        for length in 1..request.len() {
            let mut packet = budget.clone();
            packet.extend_from_slice(&request[..length]);
            let mut stream = Vec::new();
            encode_packet_into(&packet, &mut stream).unwrap();
            encode_packet_into(&barrier, &mut stream).unwrap();
            let mut sink = RecordingSink::default();
            rt.run_stream(Cursor::new(stream), &mut sink).unwrap();

            let (log, replies) = sink.frames.split_first().expect("malformed request log");
            assert_eq!(log[0], minga_parser_core::OP_LOG_MESSAGE);
            let (barrier, request_replies) = replies.split_last().expect("separate barrier reply");
            assert_eq!(*barrier, [0x33, 0, 0, 0, 50, 0, 0]);
            if length >= 9 {
                assert_eq!(
                    request_replies,
                    [[0x48, 1, 2, 3, 4]],
                    "{length} request bytes"
                );
            } else {
                assert!(request_replies.is_empty(), "{length} request bytes");
            }
        }
    }

    #[test]
    fn port_mid_batch_bad_enum_skips_command_and_processes_trailing_barrier() {
        let mut rt = ParserRuntime::new();
        let mut sink = RecordingSink::default();
        let mut packet = Vec::new();
        // Invalid RequestStructuralNav (action = 9, fixed 18 bytes).
        packet.push(minga_parser_core::OP_REQUEST_STRUCTURAL_NAV);
        packet.extend_from_slice(&1u32.to_be_bytes());
        packet.extend_from_slice(&8u32.to_be_bytes());
        packet.extend_from_slice(&0u32.to_be_bytes());
        packet.extend_from_slice(&0u32.to_be_bytes());
        packet.push(9u8);
        // Trailing barrier QueryLanguageAt(BARRIER_BUFFER_ID, req = 99, offset = 0).
        packet.push(minga_parser_core::OP_QUERY_LANGUAGE_AT);
        packet.extend_from_slice(&BARRIER_BUFFER_ID.to_be_bytes());
        packet.extend_from_slice(&99u32.to_be_bytes());
        packet.extend_from_slice(&0u32.to_be_bytes());

        rt.run_packet(&packet, &mut sink);
        assert_eq!(sink.frames.len(), 2);
        assert_eq!(sink.frames[0][0], minga_parser_core::OP_LOG_MESSAGE);
        assert_eq!(
            sink.frames[1][0],
            minga_parser_core::OP_LANGUAGE_AT_RESPONSE
        );
        assert_eq!(&sink.frames[1][1..5], &99u32.to_be_bytes());
    }

    #[test]
    fn port_set_tags_query_replaces_cached_tags_query() {
        let mut rt = ParserRuntime::new();
        let src = b"defmodule Demo do\n  def run, do: :ok\nend\n";
        let _ = run_cmds(
            &mut rt,
            &[
                ParserCommand::SetLanguage(SetLanguage {
                    buffer_id: 1,
                    name: b"elixir".to_vec(),
                }),
                ParserCommand::ParseBuffer(ParseBuffer {
                    buffer_id: 1,
                    version: 1,
                    source: src.to_vec(),
                }),
            ],
        );

        let _ = activate_buffer(&mut rt.hl, rt.buffers.get_mut(&1).unwrap());
        rt.hl.ensure_tags_query();
        assert!(
            rt.hl
                .set_tags_query("(call target: (identifier) @name) @definition.function")
                .is_ok()
        );
        let first_syms = rt.hl.collect_symbols(src);
        assert!(
            first_syms
                .iter()
                .any(|s| s.name == b"defmodule" || s.name == b"def"),
            "expected call symbol before replacement, got {first_syms:?}"
        );

        assert!(
            rt.hl
                .set_tags_query("(alias) @name @definition.module")
                .is_ok()
        );
        let second_syms = rt.hl.collect_symbols(src);
        assert_eq!(second_syms.len(), 1);
        assert_eq!(second_syms[0].name, b"Demo");
        save_tree_to_buffer(&mut rt.hl, rt.buffers.get_mut(&1).unwrap());
    }

    #[test]
    fn port_budget_exceeded_matches_goldens_and_isolates_stopped_parse() {
        let events = parse_json(PARSER_TO_BEAM_JSON).unwrap();
        let mut source = String::from("defmodule A do\n");
        for i in 0..80 {
            source.push_str(&format!("  def f{i}(x), do: x + {i}\n"));
        }
        source.push_str("end\n");

        let mut rt = ParserRuntime::new();
        for buffer_id in [7, 8] {
            run_cmds(
                &mut rt,
                &[
                    ParserCommand::SetLanguage(SetLanguage {
                        buffer_id,
                        name: b"elixir".to_vec(),
                    }),
                    ParserCommand::ParseBuffer(ParseBuffer {
                        buffer_id,
                        version: 1,
                        source: source.as_bytes().to_vec(),
                    }),
                ],
            );
        }

        // Use the production budget checks, but stop by check count rather than wall time.
        rt.hl.budget.set_checks_left(0);
        let mut sink = RecordingSink::default();
        rt.dispatch_command(
            &ParserCommandRef::RequestDocumentSymbols(RequestDocumentSymbols {
                buffer_id: 7,
                request_id: 42,
            }),
            &mut sink,
        );
        // Match-item can still traverse the preserved tree with the exhausted budget.
        rt.dispatch_command(
            &ParserCommandRef::RequestMatchItem(RequestMatchItem {
                buffer_id: 7,
                request_id: 43,
                row: 1,
                col: 8,
            }),
            &mut sink,
        );
        let (matched, matched_len) = encode_match_item_result_fixed(&MatchItemResult {
            request_id: 43,
            position: Some(minga_parser_core::Position { row: 1, col: 10 }),
        });
        let [exceeded, reply] = sink.frames.as_slice() else {
            panic!(
                "unexpected budget-exhausted request frames: {:?}",
                sink.frames
            );
        };
        assert_eq!(*exceeded, named_payload(&events, "budget_exceeded.request"));
        assert_eq!(reply.as_slice(), &matched[..matched_len]);
        assert!(rt.buffers[&7].tree.is_some());

        rt.hl.budget.set_checks_left(0);
        sink.frames.clear();
        rt.dispatch_command(
            &ParserCommandRef::ParseBuffer(ParseBufferRef {
                buffer_id: 7,
                version: 3,
                source: source.as_bytes(),
            }),
            &mut sink,
        );
        // A barrier in the still-exhausted frame must answer without a budget check.
        rt.dispatch_command(
            &ParserCommandRef::QueryLanguageAt(QueryLanguageAt {
                buffer_id: BARRIER_BUFFER_ID,
                request_id: 1,
                byte_offset: 0,
            }),
            &mut sink,
        );
        assert_eq!(
            sink.frames,
            [
                named_payload(&events, "budget_exceeded.parse"),
                named_payload(&events, "language_at_response.empty"),
            ]
        );
        assert!(rt.buffers[&7].tree.is_none());

        // The next packet still sees an unusable tree, but the same registration
        // can complete a full reparse with the same version and a fresh budget.
        let recovered = run_cmds(
            &mut rt,
            &[
                ParserCommand::RequestIndent(RequestIndent {
                    buffer_id: 7,
                    request_id: 44,
                    line: 0,
                }),
                ParserCommand::ParseBuffer(ParseBuffer {
                    buffer_id: 7,
                    version: 3,
                    source: source.into_bytes(),
                }),
            ],
        );
        assert_eq!(
            recovered.first().map(Vec::as_slice),
            Some(&encode_indent_unavailable_fixed(44)[..])
        );
        assert_eq!(
            recovered.last(),
            Some(&named_payload(&events, "parse_complete.typical"))
        );

        // Stopping and reparsing buffer 7 did not discard buffer 8's tree.
        let next = run_cmds(&mut rt, &[ancestor_request(8, 45, 1, 6)]);
        let [reply] = next.as_slice() else {
            panic!("unexpected frames after budget stop: {next:?}");
        };
        assert_eq!(reply[0], minga_parser_core::OP_ANCESTOR_CHAIN_RESULT);
        assert_eq!(reply[1..5], 45u32.to_be_bytes());
        assert!(reply.len() > 9, "the other buffer lost its tree");
    }

    #[test]
    fn port_stream_handles_oversized_frame_and_clean_eof() {
        let mut rt = ParserRuntime::new();
        let mut sink = RecordingSink::default();
        let clean = Cursor::new(Vec::<u8>::new());
        assert!(rt.run_stream(clean, &mut sink).is_ok());

        let too_big = ((MAX_PACKET_BYTES as u32) + 1).to_be_bytes();
        let err = rt.run_stream(Cursor::new(too_big), &mut sink).unwrap_err();
        assert!(matches!(err, PortError::FrameTooLarge { .. }));
        assert_eq!(sink.frames[0][0], minga_parser_core::OP_LOG_MESSAGE);
        let log_msg = std::str::from_utf8(&sink.frames[0][4..]).unwrap();
        assert!(log_msg.contains("exceeds"));
        assert!(log_msg.contains("FrameTooLarge"));
    }

    #[test]
    fn port_requests_symbols_textobjects_indent_match_nav_and_load_grammar() {
        let mut rt = ParserRuntime::new();
        let src = b"defmodule Demo do\n  def greet(name) do\n    \"hello\"\n  end\nend\n";
        let frames = run_cmds(
            &mut rt,
            &[
                ParserCommand::SetLanguage(SetLanguage {
                    buffer_id: 1,
                    name: b"elixir".to_vec(),
                }),
                ParserCommand::ParseBuffer(ParseBuffer {
                    buffer_id: 1,
                    version: 1,
                    source: src.to_vec(),
                }),
                ParserCommand::RequestDocumentSymbols(RequestDocumentSymbols {
                    buffer_id: 1,
                    request_id: 1,
                }),
                ParserCommand::RequestTextobjectTarget(RequestTextobjectTarget {
                    buffer_id: 1,
                    request_id: 2,
                    row: 0,
                    col: 0,
                    kind: TextobjectKind::Function,
                    direction: TextobjectDirection::Next,
                    count: 1,
                }),
                ParserCommand::RequestTextobject(RequestTextobject {
                    buffer_id: 1,
                    request_id: 3,
                    row: 2,
                    col: 4,
                    capture_name: b"function.inside".to_vec(),
                }),
                ParserCommand::RequestIndent(RequestIndent {
                    buffer_id: 1,
                    request_id: 4,
                    line: 2,
                }),
                ParserCommand::RequestMatchItem(RequestMatchItem {
                    buffer_id: 1,
                    request_id: 5,
                    row: 1,
                    col: 18,
                }),
                ParserCommand::RequestStructuralNav(RequestStructuralNav {
                    buffer_id: 1,
                    request_id: 6,
                    row: 2,
                    col: 5,
                    action: StructuralNavAction::Parent,
                }),
                ParserCommand::LoadGrammar(LoadGrammar {
                    name: b"missing_lang".to_vec(),
                    path: b"/nonexistent/missing.so".to_vec(),
                }),
                ParserCommand::SetHighlightQuery(SetHighlightQuery {
                    buffer_id: 1,
                    query: b"(identifier) @variable".to_vec(),
                }),
            ],
        );

        assert!(
            frames
                .iter()
                .any(|f| f[0] == minga_parser_core::OP_DOCUMENT_SYMBOLS_RESULT)
        );
        assert!(
            frames
                .iter()
                .any(|f| f[0] == minga_parser_core::OP_TEXTOBJECT_TARGET_RESULT)
        );
        assert!(
            frames
                .iter()
                .any(|f| f[0] == minga_parser_core::OP_TEXTOBJECT_RESULT)
        );
        assert!(
            frames
                .iter()
                .any(|f| f[0] == minga_parser_core::OP_INDENT_RESULT)
        );
        assert!(
            frames
                .iter()
                .any(|f| f[0] == minga_parser_core::OP_MATCH_ITEM_RESULT)
        );
        let nav_frame = frames
            .iter()
            .find(|f| f[0] == minga_parser_core::OP_NODE_INFO)
            .unwrap();
        assert!(nav_frame.len() <= 24 + MAX_NODE_TYPE_NAME_BYTES);
        let lg_frame = frames
            .iter()
            .find(|f| f[0] == minga_parser_core::OP_GRAMMAR_LOADED)
            .unwrap();
        assert_eq!(lg_frame[1], 0);
    }

    #[test]
    fn port_indent_distinguishes_unavailable_signed_results_and_budget() {
        let mut rt = ParserRuntime::new();
        let indent = |buffer_id, request_id, line| RequestIndent {
            buffer_id,
            request_id,
            line,
        };
        let request = |buffer_id, request_id, line| {
            ParserCommand::RequestIndent(indent(buffer_id, request_id, line))
        };

        let absent = run_cmds(&mut rt, &[request(1, 77, 0)]);
        assert_eq!(absent, [encode_indent_unavailable_fixed(77)]);

        let language = ParserCommand::SetLanguage(SetLanguage {
            buffer_id: 1,
            name: b"elixir".to_vec(),
        });
        let invalid = run_cmds(&mut rt, &[language, request(1, 78, 0)]);
        assert_eq!(invalid, [encode_indent_unavailable_fixed(78)]);

        let signed = run_cmds(
            &mut rt,
            &[
                ParserCommand::SetIndentQuery(SetIndentQuery {
                    buffer_id: 1,
                    query: b"(identifier) @outdent".to_vec(),
                }),
                ParserCommand::ParseBuffer(ParseBuffer {
                    buffer_id: 1,
                    version: 1,
                    source: b"name\n".to_vec(),
                }),
                request(1, 79, 0),
                request(1, 80, 1),
            ],
        );
        assert_eq!(
            &signed[signed.len() - 2..],
            &[
                encode_indent_result_fixed(&IndentResult {
                    request_id: 79,
                    line: 0,
                    indent_level: -1,
                }),
                encode_indent_result_fixed(&IndentResult {
                    request_id: 80,
                    line: 1,
                    indent_level: 0,
                }),
            ]
        );

        // Drive the query cursor past its 1,000-work callback interval on one line.
        let matches = format!("[{}name]\n", "name, ".repeat(1024));
        run_cmds(
            &mut rt,
            &[ParserCommand::ParseBuffer(ParseBuffer {
                buffer_id: 1,
                version: 2,
                source: matches.into_bytes(),
            })],
        );

        rt.hl.budget.set_checks_left(0);
        let mut sink = RecordingSink::default();
        rt.dispatch_command(
            &ParserCommandRef::RequestIndent(indent(1, 81, 0)),
            &mut sink,
        );
        assert_eq!(
            rt.hl.budget.stopped_in(),
            Some(crate::budget::BudgetStage::Indent)
        );
        assert_eq!(
            sink.frames,
            [encode_budget_exceeded_fixed(&BudgetExceeded {
                subject: BudgetSubject::Request,
                buffer_id: 1,
                id: 81,
            })]
        );

        let no_indent_capture = run_cmds(
            &mut rt,
            &[
                ParserCommand::SetLanguage(SetLanguage {
                    buffer_id: 2,
                    name: b"json".to_vec(),
                }),
                ParserCommand::SetIndentQuery(SetIndentQuery {
                    buffer_id: 2,
                    query: b"(number) @variable".to_vec(),
                }),
                ParserCommand::ParseBuffer(ParseBuffer {
                    buffer_id: 2,
                    version: 2,
                    source: b"1".to_vec(),
                }),
                request(2, 82, 0),
            ],
        );
        assert_eq!(
            no_indent_capture[no_indent_capture.len() - 2][0],
            minga_parser_core::OP_PARSE_COMPLETE
        );
        assert_eq!(
            no_indent_capture.last().map(Vec::as_slice),
            Some(&encode_indent_unavailable_fixed(82)[..])
        );
    }

    #[test]
    fn port_truncated_indent_replies_only_with_a_complete_id() {
        let mut rt = ParserRuntime::new();
        let request_id = 0x0102_0304;
        let request = encode_command_bytes(&ParserCommand::RequestIndent(RequestIndent {
            buffer_id: 1,
            request_id,
            line: 2,
        }));
        let earlier =
            encode_command_bytes(&ParserCommand::SetBudget(SetBudget { milliseconds: 0 }));

        for length in 1..request.len() {
            let mut packet = earlier.clone();
            packet.extend_from_slice(&request[..length]);
            let mut sink = RecordingSink::default();
            rt.run_packet(&packet, &mut sink);

            let results: Vec<_> = sink
                .frames
                .iter()
                .filter(|frame| frame[0] != minga_parser_core::OP_LOG_MESSAGE)
                .map(Vec::as_slice)
                .collect();
            if length >= 9 {
                assert_eq!(results, [&encode_indent_unavailable_fixed(request_id)]);
            } else {
                assert!(
                    results.is_empty(),
                    "invented a reply with only {length} bytes"
                );
            }
        }
    }

    #[test]
    fn port_packet_stays_alive_after_unknown_opcode() {
        let mut rt = ParserRuntime::new();
        let mut sink = RecordingSink::default();
        rt.run_packet(&[0xFE, 0x00], &mut sink);
        assert_eq!(sink.frames.len(), 1);
        assert_eq!(sink.frames[0][0], minga_parser_core::OP_LOG_MESSAGE);
        let msg = std::str::from_utf8(&sink.frames[0][4..]).unwrap();
        assert!(msg.contains("decode failed"));

        // Runtime still processes valid packets afterwards.
        let ok = run_cmds(
            &mut rt,
            &[ParserCommand::SetLanguage(SetLanguage {
                buffer_id: 1,
                name: b"elixir".to_vec(),
            })],
        );
        assert!(ok.is_empty());
        assert_eq!(
            rt.buffers.get(&1).unwrap().language_name.as_deref(),
            Some("elixir")
        );
    }

    #[test]
    fn encode_packet_into_roundtrips_with_port() {
        let mut packet = Vec::new();
        encode_packet_into(b"hello", &mut packet).unwrap();
        assert_eq!(&packet[..4], &5u32.to_be_bytes());
        assert_eq!(&packet[4..], b"hello");
    }

    #[test]
    fn set_highlight_query_with_unexpanded_inherits_keeps_cached_resolved_query() {
        let mut rt = ParserRuntime::new();
        let raw_js = std::fs::read("../../priv/queries/javascript/highlights.scm").unwrap();
        let frames = run_cmds(
            &mut rt,
            &[
                ParserCommand::SetLanguage(SetLanguage {
                    buffer_id: 1,
                    name: b"javascript".to_vec(),
                }),
                ParserCommand::SetHighlightQuery(SetHighlightQuery {
                    buffer_id: 1,
                    query: raw_js,
                }),
                ParserCommand::ParseBuffer(ParseBuffer {
                    buffer_id: 1,
                    version: 1,
                    source: b"const answer = 42;\n".to_vec(),
                }),
            ],
        );

        let line_spans = frames
            .iter()
            .find(|f| f[0] == minga_parser_core::OP_HIGHLIGHT_LINE_SPANS)
            .expect("highlight_line_spans frame");
        // Header is 13 bytes + two u32 line counts (8 bytes); resolved query must emit non-empty span records.
        assert!(
            line_spans.len() > 21,
            "expected highlight spans, got len {}",
            line_spans.len()
        );
    }
}
