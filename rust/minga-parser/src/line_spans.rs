//! Direct two-pass encoding of `highlight_line_spans` (`0x41`) from sorted highlight spans.
//!
//! Matches `zig/src/protocol.zig` (`encodeHighlightLineSpans`) byte-for-byte without intermediate
//! `Vec<Vec<LineSpanRecord>>` allocations on the hot path.

use minga_parser_core::{
    LINE_SPAN_CONTINUED_ABOVE, LINE_SPAN_CONTINUES_BELOW, LINE_SPAN_OPEN_END,
    LINE_SPAN_RECORD_SIZE, MAX_PACKET_BYTES, OP_HIGHLIGHT_LINE_SPANS,
};

/// Header size of `highlight_line_spans`: opcode(1) + buffer_id(4) + version(4) + line_count(4).
pub const LINE_SPANS_HEADER_SIZE: usize = 13;

/// Internal highlight span before line-grouping.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Span {
    pub start_byte: u32,
    pub end_byte: u32,
    pub capture_id: u16,
    pub pattern_index: u16,
    pub layer: u16,
}

/// Errors returned when spans cannot be encoded as `highlight_line_spans`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LineSpansError {
    FrameTooLarge,
    UnsortedSpans,
    InvalidSpan,
}

/// Computes the payload byte size for `line_count` lines and `record_count` records.
pub fn line_spans_frame_size(
    line_count: usize,
    record_count: usize,
) -> Result<usize, LineSpansError> {
    if u32::try_from(line_count).is_err() {
        return Err(LineSpansError::FrameTooLarge);
    }
    let count_bytes = line_count
        .checked_mul(4)
        .ok_or(LineSpansError::FrameTooLarge)?;
    let record_bytes = record_count
        .checked_mul(LINE_SPAN_RECORD_SIZE)
        .ok_or(LineSpansError::FrameTooLarge)?;
    let body = count_bytes
        .checked_add(record_bytes)
        .ok_or(LineSpansError::FrameTooLarge)?;
    let total = LINE_SPANS_HEADER_SIZE
        .checked_add(body)
        .ok_or(LineSpansError::FrameTooLarge)?;
    if total > MAX_PACKET_BYTES || u32::try_from(total).is_err() {
        return Err(LineSpansError::FrameTooLarge);
    }
    Ok(total)
}

/// Encodes `spans` grouped by `\n`-delimited lines of `source` into `out` (appending one event payload).
pub fn encode_highlight_line_spans_into(
    out: &mut Vec<u8>,
    buffer_id: u32,
    version: u32,
    source: &[u8],
    spans: &[Span],
) -> Result<(), LineSpansError> {
    let mut previous_start = 0u32;
    for span in spans {
        if span.start_byte < previous_start {
            return Err(LineSpansError::UnsortedSpans);
        }
        if span.end_byte < span.start_byte {
            return Err(LineSpansError::InvalidSpan);
        }
        previous_start = span.start_byte;
    }

    let mut line_starts = Vec::new();
    line_starts.push(0usize);
    for (idx, &byte) in source.iter().enumerate() {
        if byte == b'\n' {
            line_starts.push(idx + 1);
        }
    }
    let line_count = line_starts.len();
    if u32::try_from(line_count).is_err() {
        return Err(LineSpansError::FrameTooLarge);
    }

    let mut active = Vec::with_capacity(spans.len());
    let record_count = run_sweep(spans, &line_starts, &mut active, None)?;
    let total = line_spans_frame_size(line_count, record_count)?;

    let start_offset = out.len();
    out.resize(start_offset + total, 0);
    let frame = &mut out[start_offset..];
    frame[0] = OP_HIGHLIGHT_LINE_SPANS;
    frame[1..5].copy_from_slice(&buffer_id.to_be_bytes());
    frame[5..9].copy_from_slice(&version.to_be_bytes());
    frame[9..13].copy_from_slice(&(line_count as u32).to_be_bytes());

    active.clear();
    let written = run_sweep(spans, &line_starts, &mut active, Some(frame))?;
    debug_assert_eq!(written, record_count);
    Ok(())
}

/// Convenience helper returning a newly allocated `highlight_line_spans` payload.
pub fn encode_highlight_line_spans(
    buffer_id: u32,
    version: u32,
    source: &[u8],
    spans: &[Span],
) -> Result<Vec<u8>, LineSpansError> {
    let mut out = Vec::new();
    encode_highlight_line_spans_into(&mut out, buffer_id, version, source, spans)?;
    Ok(out)
}

fn run_sweep(
    spans: &[Span],
    line_starts: &[usize],
    active: &mut Vec<usize>,
    mut frame: Option<&mut [u8]>,
) -> Result<usize, LineSpansError> {
    let mut next = 0usize;
    let mut records = 0usize;
    let mut off = LINE_SPANS_HEADER_SIZE;

    for (line, &line_start) in line_starts.iter().enumerate() {
        let next_start = line_starts.get(line + 1).copied();
        let count_at = off;
        off += 4;
        let mut line_records = 0u32;

        let mut kept = 0usize;
        for read_idx in 0..active.len() {
            let span_idx = active[read_idx];
            let below = emit_line_span(
                frame.as_deref_mut(),
                &mut off,
                spans[span_idx],
                line_start,
                next_start,
                true,
            )?;
            line_records += 1;
            if below {
                active[kept] = span_idx;
                kept += 1;
            }
        }
        active.truncate(kept);

        while next < spans.len() {
            let span = spans[next];
            if let Some(ns) = next_start
                && (span.start_byte as usize) >= ns
            {
                break;
            }
            if emit_line_span(
                frame.as_deref_mut(),
                &mut off,
                span,
                line_start,
                next_start,
                false,
            )? {
                active.push(next);
            }
            line_records += 1;
            next += 1;
        }

        records += line_records as usize;
        if let Some(buf) = frame.as_deref_mut() {
            buf[count_at..count_at + 4].copy_from_slice(&line_records.to_be_bytes());
        }
    }

    Ok(records)
}

fn emit_line_span(
    frame: Option<&mut [u8]>,
    off: &mut usize,
    span: Span,
    line_start: usize,
    next_start: Option<usize>,
    continued: bool,
) -> Result<bool, LineSpansError> {
    let end_byte = span.end_byte as usize;
    let start_byte = span.start_byte as usize;
    let below = next_start.is_some_and(|start| end_byte > start);
    let start_col: u32 = if continued {
        0
    } else {
        u32::try_from(
            start_byte
                .checked_sub(line_start)
                .ok_or(LineSpansError::InvalidSpan)?,
        )
        .map_err(|_| LineSpansError::FrameTooLarge)?
    };
    let end_col: u32 = if below {
        LINE_SPAN_OPEN_END
    } else {
        let raw = end_byte
            .checked_sub(line_start)
            .ok_or(LineSpansError::InvalidSpan)?;
        u32::try_from(raw).map_err(|_| LineSpansError::FrameTooLarge)?
    };
    if !below && end_col == LINE_SPAN_OPEN_END {
        return Err(LineSpansError::InvalidSpan);
    }

    if let Some(buf) = frame {
        let rec = &mut buf[*off..*off + LINE_SPAN_RECORD_SIZE];
        rec[0..4].copy_from_slice(&start_col.to_be_bytes());
        rec[4..8].copy_from_slice(&end_col.to_be_bytes());
        rec[8..12].copy_from_slice(&(span.end_byte - span.start_byte).to_be_bytes());
        rec[12..14].copy_from_slice(&span.capture_id.to_be_bytes());
        rec[14..16].copy_from_slice(&span.pattern_index.to_be_bytes());
        rec[16..18].copy_from_slice(&span.layer.to_be_bytes());
        let mut flags = 0u8;
        if continued {
            flags |= LINE_SPAN_CONTINUED_ABOVE;
        }
        if below {
            flags |= LINE_SPAN_CONTINUES_BELOW;
        }
        rec[18] = flags;
    }

    *off += LINE_SPAN_RECORD_SIZE;
    Ok(below)
}

#[cfg(test)]
mod tests {
    use minga_parser_core::{
        LINE_SPAN_CONTINUED_ABOVE, LINE_SPAN_CONTINUES_BELOW, LINE_SPAN_OPEN_END, MAX_PACKET_BYTES,
        OP_HIGHLIGHT_LINE_SPANS, ParserEvent, decode_command,
    };

    use super::{
        LINE_SPANS_HEADER_SIZE, LineSpansError, Span, encode_highlight_line_spans,
        line_spans_frame_size,
    };

    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    struct Record {
        start_col: u32,
        end_col: u32,
        width: u32,
        capture_id: u16,
        pattern_index: u16,
        layer: u16,
        flags: u8,
    }

    fn decode_frame(frame: &[u8]) -> (u32, u32, Vec<Vec<Record>>) {
        assert_eq!(frame[0], OP_HIGHLIGHT_LINE_SPANS);
        let buffer_id = u32::from_be_bytes([frame[1], frame[2], frame[3], frame[4]]);
        let version = u32::from_be_bytes([frame[5], frame[6], frame[7], frame[8]]);
        let line_count = u32::from_be_bytes([frame[9], frame[10], frame[11], frame[12]]) as usize;
        let mut off = 13usize;
        let mut lines = Vec::with_capacity(line_count);
        for _ in 0..line_count {
            let count = u32::from_be_bytes(frame[off..off + 4].try_into().unwrap()) as usize;
            off += 4;
            let mut recs = Vec::with_capacity(count);
            for _ in 0..count {
                let b = &frame[off..off + 19];
                recs.push(Record {
                    start_col: u32::from_be_bytes(b[0..4].try_into().unwrap()),
                    end_col: u32::from_be_bytes(b[4..8].try_into().unwrap()),
                    width: u32::from_be_bytes(b[8..12].try_into().unwrap()),
                    capture_id: u16::from_be_bytes(b[12..14].try_into().unwrap()),
                    pattern_index: u16::from_be_bytes(b[14..16].try_into().unwrap()),
                    layer: u16::from_be_bytes(b[16..18].try_into().unwrap()),
                    flags: b[18],
                });
                off += 19;
            }
            lines.push(recs);
        }
        assert_eq!(off, frame.len());
        (buffer_id, version, lines)
    }

    fn span_at(start: u32, end: u32) -> Span {
        Span {
            start_byte: start,
            end_byte: end,
            capture_id: 3,
            pattern_index: 4,
            layer: 0,
        }
    }

    fn rec(start_col: u32, end_col: u32, width: u32, flags: u8) -> Record {
        Record {
            start_col,
            end_col,
            width,
            capture_id: 3,
            pattern_index: 4,
            layer: 0,
            flags,
        }
    }

    #[test]
    fn byte_layout_matches_zig_test() {
        let spans = [
            Span {
                start_byte: 0,
                end_byte: 4,
                capture_id: 7,
                pattern_index: 12,
                layer: 2,
            },
            Span {
                start_byte: 3,
                end_byte: 5,
                capture_id: 1,
                pattern_index: 0,
                layer: 0,
            },
        ];
        let buf = encode_highlight_line_spans(5, 42, b"ab\ncd", &spans).expect("encode");
        let expected: Vec<u8> = [
            vec![OP_HIGHLIGHT_LINE_SPANS],
            vec![0, 0, 0, 5],
            vec![0, 0, 0, 42],
            vec![0, 0, 0, 2],
            vec![0, 0, 0, 1],
            vec![
                0,
                0,
                0,
                0,
                0xFF,
                0xFF,
                0xFF,
                0xFF,
                0,
                0,
                0,
                4,
                0,
                7,
                0,
                12,
                0,
                2,
                LINE_SPAN_CONTINUES_BELOW,
            ],
            vec![0, 0, 0, 2],
            vec![
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                1,
                0,
                0,
                0,
                4,
                0,
                7,
                0,
                12,
                0,
                2,
                LINE_SPAN_CONTINUED_ABOVE,
            ],
            vec![0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0, 2, 0, 1, 0, 0, 0, 0, 0],
        ]
        .concat();
        assert_eq!(buf, expected);
    }

    #[test]
    fn edge_cases_match_oracle() {
        type Case<'a> = (&'a str, &'a [u8], &'a [Span], &'a [&'a [Record]]);
        let both = LINE_SPAN_CONTINUED_ABOVE | LINE_SPAN_CONTINUES_BELOW;
        let cases: &[Case<'_>] = &[
            ("empty source", b"", &[], &[&[]]),
            (
                "zero-width span in empty source",
                b"",
                &[span_at(0, 0)],
                &[&[rec(0, 0, 0, 0)]],
            ),
            (
                "no trailing newline",
                b"ab",
                &[span_at(0, 2)],
                &[&[rec(0, 2, 2, 0)]],
            ),
            (
                "trailing newline",
                b"ab\n",
                &[span_at(0, 2)],
                &[&[rec(0, 2, 2, 0)], &[]],
            ),
            ("only newlines", b"\n\n", &[], &[&[], &[], &[]]),
            (
                "span ending at line end",
                b"ab\ncd",
                &[span_at(0, 2)],
                &[&[rec(0, 2, 2, 0)], &[]],
            ),
            (
                "span ending at next line col 0",
                b"ab\ncd",
                &[span_at(1, 3)],
                &[&[rec(1, 3, 2, 0)], &[]],
            ),
            (
                "three lines",
                b"a\nbb\nccc\nd",
                &[span_at(1, 7)],
                &[
                    &[rec(1, LINE_SPAN_OPEN_END, 6, LINE_SPAN_CONTINUES_BELOW)],
                    &[rec(0, LINE_SPAN_OPEN_END, 6, both)],
                    &[rec(0, 2, 6, LINE_SPAN_CONTINUED_ABOVE)],
                    &[],
                ],
            ),
            (
                "span past end of source stays on last line",
                b"a",
                &[span_at(0, 5)],
                &[&[rec(0, 5, 5, 0)]],
            ),
            (
                "CRLF",
                b"ab\r\ncd\r\n",
                &[span_at(0, 4), span_at(2, 3), span_at(4, 8)],
                &[&[rec(0, 4, 4, 0), rec(2, 3, 1, 0)], &[rec(0, 4, 4, 0)], &[]],
            ),
        ];

        for &(name, src, spans, expected) in cases {
            let bytes = encode_highlight_line_spans(9, 4, src, spans).expect(name);
            let (bid, ver, lines) = decode_frame(&bytes);
            assert_eq!(bid, 9, "{name}");
            assert_eq!(ver, 4, "{name}");
            assert_eq!(lines.len(), expected.len(), "{name}");
            for (line_idx, (exp, act)) in expected.iter().zip(&lines).enumerate() {
                assert_eq!(act.as_slice(), *exp, "{name} line {line_idx}");
            }
        }
    }

    #[test]
    fn rejects_unsorted_and_invalid_spans() {
        let unsorted = [span_at(2, 3), span_at(1, 2)];
        assert_eq!(
            encode_highlight_line_spans(1, 1, b"abcd", &unsorted),
            Err(LineSpansError::UnsortedSpans)
        );
        let backwards = [span_at(3, 1)];
        assert_eq!(
            encode_highlight_line_spans(1, 1, b"abcd", &backwards),
            Err(LineSpansError::InvalidSpan)
        );
    }

    #[test]
    fn frame_size_limits() {
        assert_eq!(line_spans_frame_size(0, 0), Ok(LINE_SPANS_HEADER_SIZE));
        assert_eq!(
            line_spans_frame_size(1, 2),
            Ok(LINE_SPANS_HEADER_SIZE + 4 + 2 * 19)
        );
        assert_eq!(
            line_spans_frame_size(MAX_PACKET_BYTES, 0),
            Err(LineSpansError::FrameTooLarge)
        );
        let _ = (ParserEvent::HighlightLineSpans, decode_command);
    }
}
