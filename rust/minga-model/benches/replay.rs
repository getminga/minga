//! Times `Model::handle` per frame on packets a real Editor sent (#5815): the scroll and typing captures `bench/frame_staging_capture.exs` writes. Scrolling a 50,000-line file should cost about what typing in a 2,000-line file does, because each frame changes a few rows whatever the document's size.
//!
//! Each capture is split into deliveries once, through the same `Connection` reader the apps use, so decoding is not timed. Every round then replays all deliveries in order through a fresh `Model`, and only the frames from the capture's `measure_from_packet` on are timed; the packets before it build the starting state (the keyframe and the warmup inputs).
//!
//! Run with `MINGA_FRAME_CAPTURES=DIR cargo bench --locked -p minga-model --bench replay` from `rust/`, where `DIR` holds `scroll.packets`, `scroll.json`, `typing.packets` and `typing.json` from `MIX_ENV=test mix run bench/frame_staging_capture.exs DIR`. Set `MINGA_BENCH_RUNS` to change the number of rounds (default 20). Without `MINGA_FRAME_CAPTURES` it prints how to run it and exits, so `cargo test --all-targets` passes on a checkout with no captures.

use std::hint::black_box;
use std::io;
use std::path::Path;
use std::time::Instant;

use minga_model::Model;
use minga_model::connection::{Connection, Delivery, Handled, Step};
use minga_wire::outbound::{Outbound, Ready, ReadyBody};

const WARMUP_ROUNDS: usize = 2;

/// Reads the `measure_from_packet` number from a capture's JSON manifest. The manifest is one flat object, so a field search is enough and the bench needs no JSON dependency.
fn measure_from(manifest: &str) -> usize {
    let key = "\"measure_from_packet\":";
    let start = manifest
        .find(key)
        .unwrap_or_else(|| panic!("the manifest has no measure_from_packet"))
        + key.len();
    manifest[start..]
        .trim_start()
        .chars()
        .take_while(char::is_ascii_digit)
        .collect::<String>()
        .parse()
        .expect("measure_from_packet is a number")
}

/// The byte length of the first `packets` length-prefixed packets of `bytes`.
fn prefix_len(bytes: &[u8], packets: usize) -> usize {
    let mut offset = 0;
    for _ in 0..packets {
        let len = u32::from_be_bytes(bytes[offset..offset + 4].try_into().unwrap()) as usize;
        offset += 4 + len;
    }
    offset
}

/// Splits `bytes` into deliveries through the connection's reader, as the apps receive them.
fn deliveries(bytes: Vec<u8>) -> Vec<Delivery> {
    let ready = Ready {
        width: 220,
        height: 60,
        body: ReadyBody::Short,
    };
    let connection =
        Connection::open(io::Cursor::new(bytes), io::sink(), ready, || {}).expect("threads start");
    let mut items = Vec::new();
    loop {
        let mut taken = None;
        match connection.deliver(|item| {
            taken = Some(item);
            Handled::new(None)
        }) {
            Step::Handled => items.push(taken.expect("the handler ran")),
            Step::Idle => std::thread::yield_now(),
            Step::Ended(_) => break,
        }
    }
    connection.finish();
    items
}

/// Nearest-rank percentile of sorted samples.
fn rank(sorted: &[f64], p: f64) -> f64 {
    let at = ((p * sorted.len() as f64).ceil() as usize).clamp(1, sorted.len());
    sorted[at - 1]
}

fn replay(name: &str, dir: &Path, rounds: usize) {
    let bytes = std::fs::read(dir.join(format!("{name}.packets")))
        .unwrap_or_else(|error| panic!("reading {name}.packets: {error}"));
    let manifest = std::fs::read_to_string(dir.join(format!("{name}.json")))
        .unwrap_or_else(|error| panic!("reading {name}.json: {error}"));
    let warmup_bytes = prefix_len(&bytes, measure_from(&manifest));
    let warmup_items = deliveries(bytes[..warmup_bytes].to_vec()).len();
    let items = deliveries(bytes);

    let mut samples = Vec::new();
    let mut applied = 0;
    for round in 0..WARMUP_ROUNDS + rounds {
        let mut model = Model::new();
        for (index, item) in items.iter().enumerate() {
            let measured = index >= warmup_items && matches!(item, Delivery::Frame(_));
            let start = Instant::now();
            let status = model.handle(black_box(item));
            let elapsed = start.elapsed();
            if measured && round >= WARMUP_ROUNDS {
                samples.push(elapsed.as_secs_f64() * 1_000_000.0);
                if matches!(status, Some(Outbound::FrameApplied(_))) {
                    applied += 1;
                }
            }
            drop(black_box(status));
        }
    }
    samples.sort_by(f64::total_cmp);
    println!(
        "{name}: {} frames x {rounds} rounds ({applied} applied): p50 {:.1} us, p95 {:.1} us, max {:.1} us",
        samples.len() / rounds,
        rank(&samples, 0.50),
        rank(&samples, 0.95),
        samples[samples.len() - 1],
    );
}

fn main() {
    let Some(dir) = std::env::var_os("MINGA_FRAME_CAPTURES") else {
        println!(
            "replay: set MINGA_FRAME_CAPTURES to a directory written by `MIX_ENV=test mix run bench/frame_staging_capture.exs DIR`"
        );
        return;
    };
    let rounds: usize = std::env::var("MINGA_BENCH_RUNS")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(20);
    for name in ["scroll", "typing"] {
        replay(name, Path::new(&dir), rounds);
    }
}
