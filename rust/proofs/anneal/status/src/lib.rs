//! A pointer-free scalar decision function, the only shape Anneal's alpha verifies today.

/// Whether a frame status answers the frame that is waiting for one: it carries the current
/// recovery generation and the sequence of the frame in flight. A stale, duplicate or
/// wrong-generation status is not current, so it must change nothing (`docs/PROTOCOL.md`,
/// "request_keyframe flow").
pub fn status_is_current(
    generation: u32,
    awaiting_frame_seq: u32,
    status_generation: u32,
    status_frame_seq: u32,
) -> bool {
    status_generation == generation && status_frame_seq == awaiting_frame_seq
}
