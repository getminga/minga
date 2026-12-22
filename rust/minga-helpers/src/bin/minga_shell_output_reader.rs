//! Demand-driven shell-output transport over a private FIFO and packet4 stdio channel.

use std::ffi::CString;
use std::io;
use std::os::fd::{AsRawFd, RawFd};
use std::os::unix::ffi::OsStrExt;
use std::process;

use minga_helpers::frame::{MAX_PAYLOAD, decode_length, encode_header};
use minga_helpers::sys;

const TAG_READY: u8 = 0x01;
const TAG_DATA: u8 = 0x02;
const TAG_EOF: u8 = 0x03;
const TAG_FAILURE: u8 = 0x04;
const TAG_DEMAND: u8 = 0x05;

#[cfg(not(target_os = "macos"))]
const CLOSED_EVENTS: i16 = libc::POLLHUP | libc::POLLERR | libc::POLLNVAL;

#[derive(Debug)]
enum ReaderError {
    ParentClosed,
    OutputClosed,
    Failed(&'static str),
}

impl ReaderError {
    fn from_io(label: &'static str) -> Self {
        Self::Failed(label)
    }
}

struct TempDirGuard {
    path: Option<CString>,
}

impl Drop for TempDirGuard {
    fn drop(&mut self) {
        if let Some(ref path) = self.path {
            let _ = sys::rmdir(path);
        }
    }
}

struct FifoGuard {
    path: Option<CString>,
}

impl Drop for FifoGuard {
    fn drop(&mut self) {
        if let Some(ref path) = self.path {
            let _ = sys::unlink(path);
        }
    }
}

#[derive(Debug, Default, Clone, Copy)]
struct Readiness {
    control: bool,
    fifo: bool,
}

fn main() {
    let _ = sys::set_signal_ignore(libc::SIGPIPE);

    match run() {
        Ok(()) | Err(ReaderError::ParentClosed | ReaderError::OutputClosed) => {}
        Err(ReaderError::Failed(_)) => process::exit(1),
    }
}

fn run() -> Result<(), ReaderError> {
    sys::set_nonblocking(sys::STDIN_FD)
        .map_err(|_| ReaderError::Failed("GetDescriptorFlagsFailed"))?;
    sys::set_nonblocking(sys::STDOUT_FD)
        .map_err(|_| ReaderError::Failed("SetDescriptorFlagsFailed"))?;

    let mut channel = Channel::init()?;
    let res = serve(&mut channel);
    if let Err(ReaderError::Failed(label)) = res
        && !channel.frame_in_progress
    {
        let _ = channel.write_frame(TAG_FAILURE, label.as_bytes());
    }
    res
}

fn serve(channel: &mut Channel) -> Result<(), ReaderError> {
    let tmpdir_cstr = match std::env::var_os("TMPDIR") {
        Some(val) => CString::new(val.as_bytes())
            .map_err(|_| ReaderError::Failed("InvalidTemporaryDirectory"))?,
        None => c"/tmp".to_owned(),
    };
    let root_cstr = sys::realpath(&tmpdir_cstr)
        .map_err(|_| ReaderError::Failed("InvalidTemporaryDirectory"))?;
    let root = root_cstr
        .to_str()
        .map_err(|_| ReaderError::Failed("InvalidTemporaryDirectoryEncoding"))?;

    let template = CString::new(format!("{root}/minga-shell-output-XXXXXX"))
        .map_err(|_| ReaderError::Failed("CreatePrivateDirectoryFailed"))?;
    let directory =
        sys::mkdtemp(template).map_err(|_| ReaderError::Failed("CreatePrivateDirectoryFailed"))?;
    let dir_guard = TempDirGuard {
        path: Some(directory.clone()),
    };
    sys::chmod(&directory, 0o700)
        .map_err(|_| ReaderError::Failed("SetDirectoryPermissionsFailed"))?;

    let dir_str = directory
        .to_str()
        .map_err(|_| ReaderError::Failed("InvalidTemporaryDirectoryEncoding"))?;
    let fifo = CString::new(format!("{dir_str}/output"))
        .map_err(|_| ReaderError::Failed("CreateFifoFailed"))?;
    sys::mkfifo(&fifo, 0o600).map_err(|_| ReaderError::Failed("CreateFifoFailed"))?;
    let fifo_guard = FifoGuard {
        path: Some(fifo.clone()),
    };
    sys::chmod(&fifo, 0o600).map_err(|_| ReaderError::Failed("SetFifoPermissionsFailed"))?;

    let reader = sys::open_path(
        &fifo,
        libc::O_RDONLY | libc::O_NONBLOCK | libc::O_CLOEXEC,
        0,
    )
    .map_err(|_| ReaderError::Failed("OpenFifoReaderFailed"))?;
    let mut dummy = Some(
        sys::open_path(
            &fifo,
            libc::O_WRONLY | libc::O_NONBLOCK | libc::O_CLOEXEC,
            0,
        )
        .map_err(|_| ReaderError::Failed("OpenFifoWriterFailed"))?,
    );

    channel.write_frame(TAG_READY, fifo.as_bytes())?;

    let mut frame_buf: Option<Vec<u8>> = None;
    let mut request = [0u8; 5];
    let mut request_len = 0usize;
    let mut pending = false;

    let result = loop {
        let ready = channel.wait(
            if pending {
                Some(reader.as_raw_fd())
            } else {
                None
            },
            false,
        )?;

        // Control has priority over FIFO availability, including parent death.
        if ready.control {
            match sys::read_fd(sys::STDIN_FD, &mut request[request_len..]) {
                Ok(0) => {
                    if request_len != 0 {
                        break Err(ReaderError::Failed("TruncatedRequest"));
                    }
                    break Err(ReaderError::ParentClosed);
                }
                Ok(n) => {
                    request_len += n;
                    if request_len >= 4 {
                        let len_bytes: [u8; 4] = request[..4]
                            .try_into()
                            .map_err(|_| ReaderError::Failed("InvalidRequestLength"))?;
                        if decode_length(len_bytes) != 1 {
                            break Err(ReaderError::Failed("InvalidRequestLength"));
                        }
                    }
                    if request_len == request.len() {
                        if request[4] != TAG_DEMAND {
                            break Err(ReaderError::Failed("InvalidRequestTag"));
                        }
                        if pending {
                            break Err(ReaderError::Failed("DemandAlreadyPending"));
                        }
                        request_len = 0;
                        pending = true;
                        // Release dummy writer once BEAM's producer has opened the FIFO.
                        dummy = None;
                    }
                    if channel.control_closed {
                        if request_len != 0 {
                            break Err(ReaderError::Failed("TruncatedRequest"));
                        }
                        break Err(ReaderError::ParentClosed);
                    }
                }
                Err(err)
                    if err.kind() == io::ErrorKind::WouldBlock
                        || err.kind() == io::ErrorKind::Interrupted =>
                {
                    continue;
                }
                Err(_) => break Err(ReaderError::Failed("ReadControlFailed")),
            }
        }

        if pending && ready.fifo {
            let buf = frame_buf.get_or_insert_with(|| vec![0u8; 5 + MAX_PAYLOAD]);
            match sys::read_fd(reader.as_raw_fd(), &mut buf[5..]) {
                Ok(0) => {
                    channel.write_frame(TAG_EOF, b"")?;
                    break Ok(());
                }
                Ok(n) => {
                    buf[..5].copy_from_slice(&encode_header(TAG_DATA, n));
                    channel.write_raw_frame(&buf[..5 + n])?;
                    pending = false;
                }
                Err(err)
                    if err.kind() == io::ErrorKind::WouldBlock
                        || err.kind() == io::ErrorKind::Interrupted =>
                {
                    continue;
                }
                Err(_) => break Err(ReaderError::Failed("ReadFifoFailed")),
            }
        }
    };

    drop(dummy);
    drop(reader);
    drop(fifo_guard);
    drop(dir_guard);
    result
}

struct Channel {
    #[cfg(target_os = "macos")]
    queue: sys::darwin::Kqueue,
    control_closed: bool,
    output_closed: bool,
    frame_in_progress: bool,
}

impl Channel {
    fn init() -> Result<Self, ReaderError> {
        #[cfg(target_os = "macos")]
        {
            let queue = sys::darwin::Kqueue::new()
                .map_err(|_| ReaderError::Failed("CreateEventQueueFailed"))?;
            if queue.as_raw_fd() >= libc::FD_SETSIZE as RawFd {
                return Err(ReaderError::Failed("SelectDescriptorOutOfRange"));
            }
            queue
                .register_stdio(sys::STDIN_FD, sys::STDOUT_FD)
                .map_err(|_| ReaderError::Failed("RegisterChannelEventsFailed"))?;
            Ok(Self {
                queue,
                control_closed: false,
                output_closed: false,
                frame_in_progress: false,
            })
        }
        #[cfg(not(target_os = "macos"))]
        {
            Ok(Self {
                control_closed: false,
                output_closed: false,
                frame_in_progress: false,
            })
        }
    }

    fn require_open(&self, blocked_write: bool) -> Result<(), ReaderError> {
        if self.output_closed {
            return Err(ReaderError::OutputClosed);
        }
        if blocked_write && self.control_closed {
            return Err(ReaderError::ParentClosed);
        }
        Ok(())
    }

    fn wait(&mut self, fifo: Option<RawFd>, blocked_write: bool) -> Result<Readiness, ReaderError> {
        self.require_open(blocked_write)?;
        #[cfg(target_os = "macos")]
        {
            self.wait_darwin(fifo, blocked_write)
        }
        #[cfg(not(target_os = "macos"))]
        {
            let mut fds = [
                libc::pollfd {
                    fd: sys::STDIN_FD,
                    events: if blocked_write { 0 } else { libc::POLLIN },
                    revents: 0,
                },
                libc::pollfd {
                    fd: fifo.unwrap_or(-1),
                    events: libc::POLLIN,
                    revents: 0,
                },
                libc::pollfd {
                    fd: sys::STDOUT_FD,
                    events: if blocked_write { libc::POLLOUT } else { 0 },
                    revents: 0,
                },
            ];
            sys::poll(&mut fds, -1).map_err(|_| ReaderError::from_io("PollChannelFailed"))?;
            self.control_closed = self.control_closed || (fds[0].revents & CLOSED_EVENTS != 0);
            self.output_closed = self.output_closed || (fds[2].revents & CLOSED_EVENTS != 0);
            self.require_open(blocked_write)?;
            Ok(Readiness {
                control: fds[0].revents & (libc::POLLIN | CLOSED_EVENTS) != 0,
                fifo: fds[1].revents & (libc::POLLIN | CLOSED_EVENTS) != 0,
            })
        }
    }

    #[cfg(target_os = "macos")]
    fn wait_darwin(
        &mut self,
        fifo: Option<RawFd>,
        blocked_write: bool,
    ) -> Result<Readiness, ReaderError> {
        if blocked_write {
            // Wait for stdout writability or EOF without spinning on queued stdin bytes.
            self.channel_events(None)?;
            self.require_open(true)?;
            return Ok(Readiness::default());
        }

        let triplet = sys::darwin::select_read_triplet(sys::STDIN_FD, self.queue.as_raw_fd(), fifo)
            .map_err(|err| {
                if err.kind() == io::ErrorKind::InvalidInput {
                    ReaderError::Failed("SelectDescriptorOutOfRange")
                } else {
                    ReaderError::Failed("SelectChannelFailed")
                }
            })?;

        if triplet.kqueue_ready {
            let immediate = libc::timespec {
                tv_sec: 0,
                tv_nsec: 0,
            };
            self.channel_events(Some(&immediate))?;
        }
        self.require_open(false)?;
        Ok(Readiness {
            control: self.control_closed || triplet.stdin_ready,
            fifo: fifo.is_some() && triplet.fifo_ready,
        })
    }

    #[cfg(target_os = "macos")]
    fn channel_events(&mut self, timeout: Option<&libc::timespec>) -> Result<(), ReaderError> {
        let mut events = [libc::kevent {
            ident: 0,
            filter: 0,
            flags: 0,
            fflags: 0,
            data: 0,
            udata: std::ptr::null_mut(),
        }; 2];
        let count = self
            .queue
            .poll_events(&mut events, timeout)
            .map_err(|_| ReaderError::Failed("ReadChannelEventsFailed"))?;
        for event in &events[..count] {
            if (event.flags & libc::EV_ERROR) != 0 {
                return Err(ReaderError::Failed("ChannelEventFailed"));
            }
            if (event.flags & libc::EV_EOF) != 0 {
                if event.ident == sys::STDIN_FD.cast_unsigned() as usize {
                    self.control_closed = true;
                }
                if event.ident == sys::STDOUT_FD.cast_unsigned() as usize {
                    self.output_closed = true;
                }
            }
        }
        Ok(())
    }

    fn write_frame(&mut self, tag: u8, bytes: &[u8]) -> Result<(), ReaderError> {
        let header = encode_header(tag, bytes.len());
        if bytes.len() <= 4096 {
            let mut stack_buf = [0u8; 5 + 4096];
            stack_buf[..5].copy_from_slice(&header);
            stack_buf[5..5 + bytes.len()].copy_from_slice(bytes);
            self.write_raw_frame(&stack_buf[..5 + bytes.len()])
        } else {
            self.frame_in_progress = true;
            self.write_all(&header)?;
            self.write_all(bytes)?;
            self.frame_in_progress = false;
            Ok(())
        }
    }

    fn write_raw_frame(&mut self, frame: &[u8]) -> Result<(), ReaderError> {
        self.frame_in_progress = true;
        self.write_all(frame)?;
        self.frame_in_progress = false;
        Ok(())
    }

    fn write_all(&mut self, bytes: &[u8]) -> Result<(), ReaderError> {
        let mut offset = 0usize;
        while offset < bytes.len() {
            match sys::write_fd(sys::STDOUT_FD, &bytes[offset..]) {
                Ok(0) => return Err(ReaderError::OutputClosed),
                Ok(n) => offset += n,
                Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
                Err(err) if err.kind() == io::ErrorKind::BrokenPipe => {
                    return Err(ReaderError::OutputClosed);
                }
                Err(err) if err.kind() == io::ErrorKind::WouldBlock => {
                    let _ = self.wait(None, true)?;
                }
                Err(_) => return Err(ReaderError::from_io("WriteFrameFailed")),
            }
        }
        Ok(())
    }
}
