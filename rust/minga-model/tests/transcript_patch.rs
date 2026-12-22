//! A streaming patch to a long transcript shares every message it keeps with the transcript before it, so what applying it costs does not grow with the transcript's length.
//!
//! The patch is what the BEAM sends while the agent streams: an append that keeps every message but the last and sends the last again. The test applies it to transcripts of 100 and of 10,000 messages and checks three things: the kept messages are the same allocations as before, the bytes one patch allocates are about the same at both lengths, and the median time to apply one patch is about the same at both lengths. A transcript that copied its messages would allocate and take at least 100 times as much at 10,000 messages.
//!
//! The bytes are counted with a counting global allocator, so this is the only test in this binary: another test running beside it would move the count.

use std::alloc::System;
use std::sync::Arc;
use std::time::{Duration, Instant};

use minga_model::{Frame, FrameEnd, Model, Status};
use minga_reference::build::theme;
use minga_reference::frame::{Frame as ReferenceFrame, FrameEnd as ReferenceEnd};
use minga_reference::generate_conversation::{append, full_replace, transcript_command, user};
use minga_wire::hand::agent_conversation::TranscriptMessage;
use stats_alloc::{INSTRUMENTED_SYSTEM, Region, StatsAlloc};

#[global_allocator]
static GLOBAL: &StatsAlloc<System> = &INSTRUMENTED_SYSTEM;

const EPOCH: u32 = 7;
const SHORT: u32 = 100;
const LONG: u32 = 10_000;
const RUNS: usize = 400;

fn apply(model: &mut Model, frame: &ReferenceFrame) -> Option<Status> {
    let ReferenceEnd::Commit(commit) = frame.end() else {
        panic!("a committed frame");
    };
    model.apply(&Frame {
        begin: frame.begin(),
        commands: frame.commands(),
        end: FrameEnd::Commit(commit),
    })
}

fn message(id: u32) -> TranscriptMessage {
    user(
        id,
        &format!("message {id}: the agent explains what it changed and why"),
    )
}

/// A model whose committed transcript holds `count` messages, at frame 1.
fn model_with(count: u32) -> Model {
    let mut model = Model::new();
    let keyframe = ReferenceFrame::committed(
        1,
        1,
        0,
        vec![
            theme(1),
            transcript_command(full_replace(
                EPOCH,
                false,
                (0..count).map(message).collect(),
            )),
        ],
    );
    assert!(matches!(
        apply(&mut model, &keyframe),
        Some(Status::Applied(_))
    ));
    model
}

/// The streaming patch at `frame_seq` for a transcript of `count` messages: keep all but the last and send the last again, longer.
fn patch(frame_seq: u32, count: u32) -> ReferenceFrame {
    let last = count - 1;
    let text = format!("message {last}: still streaming, part {frame_seq}");
    ReferenceFrame::committed(
        1,
        frame_seq,
        frame_seq - 1,
        vec![transcript_command(append(
            EPOCH,
            false,
            0,
            last,
            vec![user(last, &text)],
        ))],
    )
}

/// The bytes one patch allocates, and the median time of `RUNS` patches, on a transcript of `count` messages.
fn measure(count: u32) -> (usize, Duration) {
    let mut model = model_with(count);
    let mut frame_seq = 1;

    let before = model.committed().clone();
    frame_seq += 1;
    let frame = patch(frame_seq, count);
    let region = Region::new(GLOBAL);
    let status = apply(&mut model, &frame);
    let bytes = region.change().bytes_allocated;
    assert!(matches!(status, Some(Status::Applied(_))));

    let held = before.conversation().transcript().messages();
    let now = model.committed().conversation().transcript().messages();
    assert_eq!(now.len(), count as usize);
    for index in 0..count as usize - 1 {
        assert!(
            Arc::ptr_eq(&held[index], &now[index]),
            "message {index} of {count} was copied"
        );
    }
    assert!(!Arc::ptr_eq(
        &held[count as usize - 1],
        &now[count as usize - 1]
    ));
    drop(before);

    let mut times = Vec::with_capacity(RUNS);
    for _ in 0..RUNS {
        frame_seq += 1;
        let frame = patch(frame_seq, count);
        let started = Instant::now();
        let status = apply(&mut model, &frame);
        times.push(started.elapsed());
        assert!(matches!(status, Some(Status::Applied(_))));
    }
    times.sort();
    (bytes, times[RUNS / 2])
}

#[test]
fn a_one_message_patch_costs_the_same_on_a_long_transcript() {
    // Warm the allocator and the code paths before anything is measured.
    measure(SHORT);
    let (short_bytes, short_time) = measure(SHORT);
    let (long_bytes, long_time) = measure(LONG);
    eprintln!(
        "one-message patch: {SHORT} messages {short_bytes} bytes {short_time:?}; {LONG} messages {long_bytes} bytes {long_time:?}"
    );

    // Copying the 9,999 kept messages would allocate at least their `Arc` pointers, 80 KB. Joining the added message on as a second tree (`Seq::join`) allocated 44 KB here against 7 KB on 100 messages, and fails this too.
    assert!(
        long_bytes <= short_bytes + 4 * 1024,
        "a patch allocates {short_bytes} bytes on {SHORT} messages and {long_bytes} on {LONG}"
    );
    // A cost that grew with the length would be about 100 times as slow at 10,000 messages. The bound leaves room for the deeper tree (one more level of 64-wide nodes per 64 times the length) and for a noisy machine.
    assert!(
        long_time <= short_time * 4 + Duration::from_micros(20),
        "a patch takes {short_time:?} on {SHORT} messages and {long_time:?} on {LONG}"
    );
}
