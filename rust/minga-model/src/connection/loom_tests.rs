//! The three Rust-client bugs in `specs/frame-protocol/bugs/`, checked against the real connection under every interleaving of its reader thread, its writer thread and the main loop. Each test asserts the invariant its configuration names. Run them with `RUSTFLAGS="--cfg loom" cargo test --locked -p minga-model connection`.

use loom::model::Builder;
use minga_wire::outbound::Outbound;

use super::test_support::*;
use super::*;

/// Runs `test` under loom with a preemption bound of two, which reaches each bug's interleaving (a reader that reads ahead or drops a frame fails the first two tests at once) and keeps the reconnect test, with five threads, near a minute and a half. `LOOM_MAX_PREEMPTIONS` overrides the bound.
fn model(test: impl Fn() + Sync + Send + 'static) {
    let mut builder = Builder::new();
    if builder.preemption_bound.is_none() {
        builder.preemption_bound = Some(2);
    }
    builder.check(test);
}

fn frames(seqs: &[u32]) -> Vec<u8> {
    seqs.iter()
        .flat_map(|&seq| packet(&empty_frame(1, seq)))
        .collect()
}

fn frame_seq(item: &Delivery) -> u32 {
    match item {
        Delivery::Frame(frame) => frame.begin.frame_seq,
        other => panic!("expected a frame, got {other:?}"),
    }
}

fn bodies(statuses: &[Outbound]) -> Vec<Vec<u8>> {
    statuses.iter().map(|m| encoded(m)[4..].to_vec()).collect()
}

/// `bugs/rust-full-slot-drops-newest.cfg`, invariant `SlotKeepsNewest`: the newest frame the reader has read is held by the reader or waits in the slot until the main loop takes it. A full slot never costs a frame, so every frame the BEAM wrote reaches the main loop, in order, and gets its status.
#[test]
fn rust_full_slot_drops_newest() {
    model(|| {
        let (input, _) = closed_pipe(&frames(&[1, 2]));
        let output = Output::default();
        let waker = Waker::new();
        let connection =
            Connection::open(input, output.clone(), ready(), waker.callback()).unwrap();
        let mut taken = Vec::new();
        let end = run_main_loop(&connection, &waker, |item| {
            taken.push(frame_seq(&item));
            accept_all(&item)
        });
        assert_eq!(end, TransportEnd::InputEnded);
        assert_eq!(taken, vec![1, 2], "a frame was dropped or replaced");
        connection.finish();
        assert_eq!(
            messages(&output.bytes()),
            bodies(&[Outbound::Ready(ready()), applied(1, 1), applied(1, 2),])
        );
    });
}

/// `bugs/rust-reader-reads-ahead.cfg`, invariant `ReaderWaitsForAdmission`: the reader holds a decoded frame only while it owns the slot, so it never reads the next packet while the main loop's handler for the previous one runs. Inside each handler, the reader has consumed exactly the packets delivered so far.
#[test]
fn rust_reader_reads_ahead() {
    model(|| {
        let packet_len = packet(&empty_frame(1, 1)).len();
        let (input, probe) = closed_pipe(&frames(&[1, 2]));
        let waker = Waker::new();
        let connection =
            Connection::open(input, Output::default(), ready(), waker.callback()).unwrap();
        let mut delivered = 0;
        run_main_loop(&connection, &waker, |item| {
            delivered += 1;
            assert_eq!(
                probe.consumed(),
                delivered * packet_len,
                "the reader read ahead of the main loop"
            );
            accept_all(&item)
        });
        assert_eq!(delivered, 2);
        connection.finish();
    });
}

/// `bugs/rust-reconnect-shares-old-connection.cfg`, invariant `AppliedMeansPublished`: every `frame_applied` a connection carries names a frame its own main loop published. The old connection is dropped with its second frame possibly in its slot and its status for the first possibly still queued, and the new one starts at the same generation and frame_seq; nothing of the old one reaches the new one's main loop or its stdout.
#[test]
fn rust_reconnect_shares_old_connection() {
    model(|| {
        let (old_input, _) = closed_pipe(&frames(&[1, 2]));
        let old_waker = Waker::new();
        let old =
            Connection::open(old_input, Output::default(), ready(), old_waker.callback()).unwrap();
        old_waker.wait();
        let step = old.deliver(|item| Handled::new(accept_all(&item)));
        assert_eq!(step, Step::Handled);
        drop(old);

        let (input, _) = closed_pipe(&frames(&[1]));
        let output = Output::default();
        let waker = Waker::new();
        let connection =
            Connection::open(input, output.clone(), ready(), waker.callback()).unwrap();
        let mut published = Vec::new();
        let end = run_main_loop(&connection, &waker, |item| {
            published.push(frame_seq(&item));
            accept_all(&item)
        });
        assert_eq!(end, TransportEnd::InputEnded);
        connection.finish();

        assert_eq!(
            published,
            vec![1],
            "the old connection delivered into the new one"
        );
        let written = messages(&output.bytes());
        assert_eq!(written[0], bodies(&[Outbound::Ready(ready())])[0]);
        for status in &written[1..] {
            assert!(
                published
                    .iter()
                    .any(|&seq| bodies(&[applied(1, seq)])[0] == *status),
                "frame_applied for a frame this connection never published"
            );
        }
        assert_eq!(written.len(), 2);
    });
}
