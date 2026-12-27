//! In-memory pipes, a stand-in main loop, and wire builders for the connection tests. The blocking pipe and the waker use the same `std` or `loom` primitives as the connection, so the loom tests can block on them.

// The loom tests use only the preloaded input, the output and the waker.
#![cfg_attr(loom, allow(dead_code))]

use std::collections::VecDeque;
use std::io::{self, Read, Write};

use minga_wire::generated::enums::{FrameRejectionDisposition, FrameRejectionReason};
use minga_wire::outbound::{FrameApplied, FrameRejected, Outbound, Ready, ReadyBody};

use std::sync::{Arc as StdArc, Mutex as StdMutex};

use super::sync::{Arc, Condvar, Mutex, lock, wait};
use super::{AssemblyFailure, Connection, Delivery, FailureCause, Handled, Step, TransportEnd};

/// The `ready` every test connection opens with.
pub(crate) fn ready() -> Ready {
    Ready {
        width: 80,
        height: 24,
        body: ReadyBody::Short,
    }
}

pub(crate) fn applied(generation: u32, frame_seq: u32) -> Outbound {
    Outbound::FrameApplied(FrameApplied {
        generation,
        frame_seq,
    })
}

/// The bytes `message` encodes to, behind its length prefix, as the writer thread writes them.
pub(crate) fn encoded(message: &Outbound) -> Vec<u8> {
    let mut body = Vec::new();
    minga_wire::encode_outbound(message, &mut body).unwrap();
    let mut out = (body.len() as u32).to_be_bytes().to_vec();
    out.extend_from_slice(&body);
    out
}

pub(crate) fn begin_frame(frame_seq: u32, base_frame_seq: u32, generation: u32) -> Vec<u8> {
    let mut out = vec![0x10];
    out.extend_from_slice(&frame_seq.to_be_bytes());
    out.extend_from_slice(&base_frame_seq.to_be_bytes());
    out.extend_from_slice(&generation.to_be_bytes());
    out
}

pub(crate) fn commit_frame(frame_seq: u32, input_seq: u32) -> Vec<u8> {
    let mut out = vec![0x11];
    out.extend_from_slice(&frame_seq.to_be_bytes());
    out.extend_from_slice(&input_seq.to_be_bytes());
    out
}

/// A keyframe transaction with nothing between its begin and its commit.
pub(crate) fn empty_frame(generation: u32, frame_seq: u32) -> Vec<u8> {
    let mut out = begin_frame(frame_seq, 0, generation);
    out.extend_from_slice(&commit_frame(frame_seq, 0));
    out
}

pub(crate) fn set_title(title: &[u8]) -> Vec<u8> {
    let mut out = vec![0x16];
    out.extend_from_slice(&(title.len() as u16).to_be_bytes());
    out.extend_from_slice(title);
    out
}

/// One packet: `payload` behind its 4-byte big-endian length.
pub(crate) fn packet(payload: &[u8]) -> Vec<u8> {
    let mut out = (payload.len() as u32).to_be_bytes().to_vec();
    out.extend_from_slice(payload);
    out
}

/// Splits what a connection wrote into its length-prefixed messages.
pub(crate) fn messages(mut bytes: &[u8]) -> Vec<Vec<u8>> {
    let mut out = Vec::new();
    while !bytes.is_empty() {
        let len = u32::from_be_bytes(bytes[..4].try_into().unwrap()) as usize;
        out.push(bytes[4..4 + len].to_vec());
        bytes = &bytes[4 + len..];
    }
    out
}

struct PipeState {
    bytes: VecDeque<u8>,
    writer_closed: bool,
    /// Bytes the read end has handed out so far.
    consumed: usize,
}

struct PipeShared {
    state: Mutex<PipeState>,
    readable: Condvar,
}

/// The write end of an in-memory pipe, standing in for the BEAM. Dropping it is end of file.
pub(crate) struct PipeWriter(Arc<PipeShared>);

/// The read end, standing in for stdin. A read blocks until bytes arrive or the write end is dropped.
pub(crate) struct PipeReader(Arc<PipeShared>);

/// Watches how far the read end has read.
#[derive(Clone)]
pub(crate) struct PipeProbe(Arc<PipeShared>);

pub(crate) fn pipe() -> (PipeWriter, PipeReader, PipeProbe) {
    let shared = Arc::new(PipeShared {
        state: Mutex::new(PipeState {
            bytes: VecDeque::new(),
            writer_closed: false,
            consumed: 0,
        }),
        readable: Condvar::new(),
    });
    (
        PipeWriter(shared.clone()),
        PipeReader(shared.clone()),
        PipeProbe(shared),
    )
}

impl Write for PipeWriter {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        lock(&self.0.state).bytes.extend(buf);
        self.0.readable.notify_all();
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

impl Drop for PipeWriter {
    fn drop(&mut self) {
        lock(&self.0.state).writer_closed = true;
        self.0.readable.notify_all();
    }
}

impl Read for PipeReader {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let mut state = lock(&self.0.state);
        while state.bytes.is_empty() && !state.writer_closed {
            state = wait(&self.0.readable, state);
        }
        let n = buf.len().min(state.bytes.len());
        for (slot, byte) in buf.iter_mut().zip(state.bytes.drain(..n)) {
            *slot = byte;
        }
        state.consumed += n;
        Ok(n)
    }
}

impl PipeProbe {
    pub(crate) fn consumed(&self) -> usize {
        lock(&self.0.state).consumed
    }

    /// How many values share the pipe: the probe, and each end that is still alive.
    #[cfg(not(loom))]
    pub(crate) fn holders(&self) -> usize {
        Arc::strong_count(&self.0)
    }
}

/// Input that already holds every byte and then ends, standing in for a stdin whose writer has written and closed it.
///
/// It is built on `std`'s lock even under loom: it never blocks, so leaving it out of the model keeps the loom runs to the interleavings of the connection's own threads.
pub(crate) struct Preloaded(StdArc<StdMutex<(VecDeque<u8>, usize)>>);

/// Watches how far a `Preloaded` input has been read.
#[derive(Clone)]
pub(crate) struct PreloadedProbe(StdArc<StdMutex<(VecDeque<u8>, usize)>>);

pub(crate) fn closed_pipe(bytes: &[u8]) -> (Preloaded, PreloadedProbe) {
    let shared = StdArc::new(StdMutex::new((bytes.iter().copied().collect(), 0)));
    (Preloaded(shared.clone()), PreloadedProbe(shared))
}

impl Read for Preloaded {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let mut state = self.0.lock().unwrap();
        let n = buf.len().min(state.0.len());
        for (slot, byte) in buf.iter_mut().zip(state.0.drain(..n)) {
            *slot = byte;
        }
        state.1 += n;
        Ok(n)
    }
}

impl PreloadedProbe {
    pub(crate) fn consumed(&self) -> usize {
        self.0.lock().unwrap().1
    }
}

/// Stands in for stdout: keeps every byte the writer thread writes. Like `Preloaded`, it never blocks and stays out of the loom model.
#[derive(Clone, Default)]
pub(crate) struct Output(StdArc<StdMutex<Vec<u8>>>);

impl Output {
    pub(crate) fn bytes(&self) -> Vec<u8> {
        self.0.lock().unwrap().clone()
    }

    /// How many clones are alive, the writer thread's among them while it runs.
    pub(crate) fn holders(&self) -> usize {
        StdArc::strong_count(&self.0)
    }
}

impl Write for Output {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.0.lock().unwrap().extend_from_slice(buf);
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// A stdout the BEAM has closed: every write fails with `BrokenPipe`.
pub(crate) struct ClosedOutput;

impl Write for ClosedOutput {
    fn write(&mut self, _buf: &[u8]) -> io::Result<usize> {
        Err(io::Error::from(io::ErrorKind::BrokenPipe))
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// The wake side of a stand-in main loop: counts wakes the loop has not seen yet.
#[derive(Clone)]
pub(crate) struct Waker(Arc<(Mutex<usize>, Condvar)>);

impl Waker {
    pub(crate) fn new() -> Waker {
        Waker(Arc::new((Mutex::new(0), Condvar::new())))
    }

    /// The callback to pass to `Connection::open`.
    pub(crate) fn callback(&self) -> impl Fn() + Send + 'static {
        let waker = self.clone();
        move || {
            *lock(&waker.0.0) += 1;
            waker.0.1.notify_all();
        }
    }

    /// Blocks until the connection has woken the loop at least once since the last call.
    pub(crate) fn wait(&self) {
        let mut pending = lock(&self.0.0);
        while *pending == 0 {
            pending = wait(&self.0.1, pending);
        }
        *pending = 0;
    }

    pub(crate) fn pending(&self) -> usize {
        *lock(&self.0.0)
    }
}

/// Runs a stand-in main loop on the calling thread: on each wake it calls `deliver` until the slot is idle, with `handle` returning each item's status, and it returns the end the connection reports.
pub(crate) fn run_main_loop(
    connection: &Connection,
    waker: &Waker,
    mut handle: impl FnMut(Delivery) -> Option<Outbound>,
) -> TransportEnd {
    loop {
        waker.wait();
        loop {
            match connection.deliver(|item| Handled::new(handle(item))) {
                Step::Handled => {}
                Step::Idle => break,
                Step::Ended(end) => return end,
            }
        }
    }
}

/// The status a model that accepts every frame would send: `frame_applied` for a frame, the decode rejection for a failure, and nothing for commands outside a transaction.
pub(crate) fn accept_all(item: &Delivery) -> Option<Outbound> {
    match item {
        Delivery::Frame(frame) => Some(applied(frame.begin.generation, frame.begin.frame_seq)),
        Delivery::Failed(failure) => rejection(failure).map(Outbound::FrameRejected),
        Delivery::Commands(_) => None,
    }
}

/// The rejection `accept_all` sends for a failure, as if the model had applied nothing and every generation were current. A failure outside a transaction names no frame and gets none.
fn rejection(failure: &AssemblyFailure) -> Option<FrameRejected> {
    let begin = failure.begin.as_ref()?;
    let (reason, disposition) = match failure.cause {
        FailureCause::Decode(_) => (
            FrameRejectionReason::DecodeFailure,
            FrameRejectionDisposition::RetryableRecovery,
        ),
        FailureCause::Truncated => (
            FrameRejectionReason::Truncation,
            FrameRejectionDisposition::RetryableRecovery,
        ),
        FailureCause::ResourcePolicy => (
            FrameRejectionReason::ResourcePolicy,
            FrameRejectionDisposition::TerminalFrontendFailure,
        ),
    };
    Some(FrameRejected {
        generation: begin.generation,
        frame_seq: begin.frame_seq,
        last_applied_frame_seq: 0,
        reason: reason.to_wire(),
        disposition: disposition.to_wire(),
    })
}
