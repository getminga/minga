//! Settling a packet ahead of time on a fork (the reader thread) and installing it into the session (the main thread) must leave the session exactly where settling it the ordinary way would, and must refuse a step settled on any other state.

use minga_frontend_core::Effect;
use minga_model::connection::Delivery;

use crate::state::{MingaCore, PreparedPacket, SettleStep, SettledStatus};
use crate::stream::PacketAssembler;
use crate::tests::{
    begin_frame, commit_frame, full_theme_cmd, gui_window_content_cmd, packet4, set_title_cmd,
};

fn keyframe(frame_seq: u32) -> Vec<u8> {
    let mut frame = begin_frame(frame_seq, 0, 1);
    frame.extend(full_theme_cmd());
    frame.extend(gui_window_content_cmd(1, 0, 0, &[(1, 0, b"hello")]));
    frame.extend(commit_frame(frame_seq, 0));
    frame
}

fn delta(frame_seq: u32, base: u32, text: &[u8]) -> Vec<u8> {
    let mut frame = begin_frame(frame_seq, base, 1);
    frame.extend(gui_window_content_cmd(1, 0, 1, &[(2, 0, text)]));
    frame.extend(commit_frame(frame_seq, 7));
    frame
}

fn deliveries(payload: &[u8]) -> (Vec<Delivery>, Vec<(u32, u32)>) {
    let mut framer = PacketAssembler::default();
    framer.push(&packet4(payload));
    let packet = framer
        .next_packet()
        .expect("frames")
        .expect("a whole packet");
    (packet.deliveries, packet.over_budget)
}

/// What one settlement produced, comparable across the two paths.
#[derive(Debug, PartialEq)]
struct Outcome {
    step: SettleStep,
    statuses: Vec<Vec<u8>>,
    effects: Vec<Effect>,
}

/// Settles `payload` the ordinary way: received, then stepped until exhausted.
fn settle_ordinarily(core: &mut MingaCore, payload: &[u8]) -> Vec<Outcome> {
    let (deliveries, over_budget) = deliveries(payload);
    core.receive_packet(deliveries, over_budget);
    let mut outcomes = Vec::new();
    loop {
        let step = core.settle_step();
        if step == SettleStep::Exhausted {
            return outcomes;
        }
        outcomes.push(Outcome {
            step,
            statuses: std::iter::from_fn(|| core.take_outbound()).collect(),
            effects: std::iter::from_fn(|| core.take_effect()).collect(),
        });
    }
}

/// Prepares `payload` on a fork of `core` and installs every step, as the main thread does on the fast path.
fn prepare_and_install(core: &mut MingaCore, payload: &[u8]) -> (PreparedPacket, Vec<Outcome>) {
    let (deliveries, over_budget) = deliveries(payload);
    let mut packet = core.fork().prepare(deliveries, over_budget);
    let mut outcomes = Vec::new();
    for index in 0..packet.steps().len() {
        assert!(
            core.install(&packet.steps()[index]),
            "step {index} installs"
        );
        let step = packet.step_mut(index).expect("step");
        outcomes.push(Outcome {
            step: step.step(),
            statuses: std::iter::from_fn(|| step.take_outbound()).collect(),
            effects: std::iter::from_fn(|| step.take_effect()).collect(),
        });
    }
    (packet, outcomes)
}

fn packet_of(frames: &[Vec<u8>]) -> Vec<u8> {
    frames.concat()
}

#[test]
fn installing_a_prepared_packet_leaves_the_session_as_settling_it_would() {
    let packets = [
        packet_of(&[set_title_cmd(b"before"), keyframe(1)]),
        packet_of(&[delta(2, 1, b"world"), set_title_cmd(b"after")]),
        // A frame on a base the core does not hold is rejected; the session's state stays.
        delta(4, 3, b"stale"),
        delta(5, 2, b"again"),
    ];
    let mut ordinary = MingaCore::new();
    let mut prepared = MingaCore::new();
    for payload in &packets {
        let expected = settle_ordinarily(&mut ordinary, payload);
        let (_, outcomes) = prepare_and_install(&mut prepared, payload);
        assert_eq!(outcomes, expected);
        assert_eq!(prepared.revision(), ordinary.revision());
        assert_eq!(
            prepared.committed().identity(),
            ordinary.committed().identity()
        );
        assert_eq!(prepared.sidecar().window_bg, ordinary.sidecar().window_bg);
        assert_eq!(
            prepared.facts_snapshot().as_ref(),
            ordinary.facts_snapshot().as_ref()
        );
    }
    assert_eq!(prepared.revision(), 3);
    assert!(matches!(
        settle_ordinarily(&mut prepared, &delta(6, 5, b"next"))[0].step,
        SettleStep::Settled(s) if s.status == SettledStatus::Applied
    ));
}

#[test]
fn preparing_on_a_fork_commits_nothing_in_the_session() {
    let mut core = MingaCore::new();
    settle_ordinarily(&mut core, &keyframe(1));
    let token = core.token();
    let (deliveries, over_budget) = deliveries(&delta(2, 1, b"world"));
    let packet = core.fork().prepare(deliveries, over_budget);
    assert_eq!(packet.steps().len(), 1);
    assert_eq!(packet.steps()[0].base(), token);
    assert_eq!(core.token(), token);
    assert_eq!(core.revision(), 1);
    assert_eq!(core.committed().last_applied_frame_seq(), 1);
    assert_eq!(core.take_outbound(), None);
    assert_eq!(packet.result().revision(), 2);
}

#[test]
fn a_step_settled_on_another_state_is_refused_and_settles_the_ordinary_way() {
    let mut core = MingaCore::new();
    settle_ordinarily(&mut core, &keyframe(1));
    let (deliveries, over_budget) = deliveries(&packet_of(&[
        delta(2, 1, b"world"),
        set_title_cmd(b"after"),
    ]));
    let mut packet = core.fork().prepare(deliveries, over_budget);

    // The session moved on after the fork: commands out of band settle on it.
    settle_ordinarily(&mut core, &set_title_cmd(b"moved on"));
    let token = core.token();
    assert!(!core.install(&packet.steps()[0]));
    assert_eq!(core.token(), token, "a refused install changes nothing");

    // The ordinary path settles what the packet holds from the refused step on, once.
    core.receive_prepared(&mut packet, 0);
    core.receive_prepared(&mut packet, 0);
    let mut steps = Vec::new();
    loop {
        match core.settle_step() {
            SettleStep::Exhausted => break,
            step => steps.push(step),
        }
    }
    assert_eq!(steps.len(), 2);
    assert!(
        matches!(steps[0], SettleStep::Settled(s) if s.status == SettledStatus::Applied && s.frame_seq == 2)
    );
    assert_eq!(steps[1], SettleStep::OutOfBand);
}

#[test]
fn a_step_is_refused_while_a_delivery_waits_and_after_a_replaced_connection() {
    let mut core = MingaCore::new();
    settle_ordinarily(&mut core, &keyframe(1));
    let (deliveries_a, over_a) = deliveries(&delta(2, 1, b"world"));
    let packet = core.fork().prepare(deliveries_a, over_a);

    let (waiting, over_waiting) = deliveries(&set_title_cmd(b"waiting"));
    core.receive_packet(waiting, over_waiting);
    assert!(!core.install(&packet.steps()[0]));
    while core.settle_step() != SettleStep::Exhausted {}

    let (deliveries_b, over_b) = deliveries(&delta(2, 1, b"world"));
    let packet = core.fork().prepare(deliveries_b, over_b);
    core.replace_connection();
    assert!(!core.install(&packet.steps()[0]));
    assert_eq!(core.committed().identity(), None);
}

#[test]
fn a_prepared_step_installs_once() {
    let mut core = MingaCore::new();
    let (deliveries, over_budget) = deliveries(&keyframe(1));
    let packet = core.fork().prepare(deliveries, over_budget);
    assert!(core.install(&packet.steps()[0]));
    assert!(
        !core.install(&packet.steps()[0]),
        "the session's state is no longer the step's base"
    );
}
