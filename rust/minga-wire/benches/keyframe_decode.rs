//! Times decoding a 50,000-line `gui_window_content` (0x80) keyframe, the comparison #5398 made for row decoding (3.75 ms at p95 for the trial's borrowed decode, 15.67 ms for the macOS app).
//!
//! The document is the generated 50,000-line Elixir file `bench/frame_staging_capture.exs` writes, the one the macOS receipt and the trial's `synthetic_50000` keyframes used. The bench builds two keyframes from it: `plain`, with no highlight spans (the trial's 3.9 MB macOS comparison), and `highlighted`, with about as many spans per row as the trial's tree-sitter capture (560,000 spans). Each is decoded through `decode_command`, framing included, and the decoded value is dropped outside the timed region, as the trial timed it.
//!
//! Run with `cargo bench --locked -p minga-wire --bench keyframe_decode` from `rust/`. Set `MINGA_BENCH_RUNS` to change the number of timed decodes (default 300).

use std::hint::black_box;
use std::time::Instant;

use minga_wire::codec::{write_string32, write_u16, write_u32, write_u64};
use minga_wire::decode_command;

const LINES: usize = 50_000;
const WARMUP: usize = 10;

/// Line `index` (1-based) of the generated document, as `bench/frame_staging_capture.exs` writes it.
fn line(index: usize) -> String {
    match index % 5 {
        0 => format!("  def function_{index}(value), do: value + {index}"),
        1 => format!("  # comment line {index} alpha beta gamma delta"),
        2 => format!("  @spec function_{}(integer()) :: integer()", index + 3),
        3 => format!("  defp helper_{index}(%{{key: key}}), do: {{:ok, key, \"text {index}\"}}"),
        _ => String::new(),
    }
}

/// A full 0x80 command: header and rows, framing included. With `highlighted`, each non-empty row gets one span per two display columns up to 14, about the trial's 11.2 spans per row over the whole document.
fn keyframe(highlighted: bool) -> (Vec<u8>, usize) {
    let mut rows = Vec::new();
    write_u32(&mut rows, LINES as u32);
    let mut spans = 0;
    for index in 1..=LINES {
        let text = line(index);
        rows.push(0);
        write_u64(&mut rows, index as u64);
        write_u32(&mut rows, (index - 1) as u32);
        write_u32(&mut rows, (index as u32).wrapping_mul(2_654_435_761));
        write_u32(&mut rows, 1);
        write_string32(&mut rows, text.as_bytes()).unwrap();
        let count = if highlighted {
            (text.len() / 2).min(14)
        } else {
            0
        };
        write_u16(&mut rows, count as u16);
        for span in 0..count {
            write_u16(&mut rows, (span * 2) as u16);
            write_u16(&mut rows, (span * 2 + 2) as u16);
            rows.extend_from_slice(&[0xC6, 0x78, 0xDD, 0, 0, 0, (span % 2) as u8, 0, 0]);
        }
        spans += count;
        write_u16(&mut rows, 0);
    }
    let mut body = vec![2];
    body.push(0x01);
    write_u32(&mut body, 14);
    write_u16(&mut body, 1);
    body.push(0x05);
    write_u16(&mut body, 0);
    write_u16(&mut body, 0);
    body.push(0);
    write_u16(&mut body, 0);
    write_u32(&mut body, 1);
    body.push(0x02);
    write_u32(&mut body, rows.len() as u32);
    body.extend_from_slice(&rows);
    let mut command = vec![0x80];
    write_u32(&mut command, body.len() as u32);
    command.extend_from_slice(&body);
    (command, spans)
}

/// Nearest-rank percentile of sorted samples, in milliseconds.
fn rank(sorted: &[f64], p: f64) -> f64 {
    let at = ((p * sorted.len() as f64).ceil() as usize).clamp(1, sorted.len());
    sorted[at - 1]
}

fn main() {
    let runs: usize = std::env::var("MINGA_BENCH_RUNS")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(300);
    for (label, highlighted) in [("plain", false), ("highlighted", true)] {
        let (command, spans) = keyframe(highlighted);
        let (_, end) = decode_command(&command, 0).expect("the keyframe decodes");
        assert_eq!(end, command.len());
        let mut samples = Vec::with_capacity(runs);
        for run in 0..WARMUP + runs {
            let start = Instant::now();
            let decoded = decode_command(black_box(&command), 0);
            let elapsed = start.elapsed();
            drop(black_box(decoded));
            if run >= WARMUP {
                samples.push(elapsed.as_secs_f64() * 1000.0);
            }
        }
        samples.sort_by(f64::total_cmp);
        println!(
            "{label}: {LINES} rows, {spans} spans, {} bytes, {runs} runs: min {:.3} ms, p50 {:.3} ms, p95 {:.3} ms, p99 {:.3} ms (trial p95 3.75 ms)",
            command.len(),
            samples[0],
            rank(&samples, 0.50),
            rank(&samples, 0.95),
            rank(&samples, 0.99),
        );
    }
}
