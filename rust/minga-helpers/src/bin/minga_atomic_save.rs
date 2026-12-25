//! One local atomic-save transaction over private packet4 stdio.

#[path = "minga_atomic_save/file.rs"]
mod file;

use std::ffi::OsString;
use std::io::{self, Read, Write};
use std::process::ExitCode;

use minga_helpers::frame::{MAX_PAYLOAD, decode_length, encode_header};

use file::{Error, LockedStore, Policy, Save, SyncMode, acquire_lock};

fn main() -> ExitCode {
    let mut input = io::stdin().lock();
    let mut output = io::stdout().lock();
    serve(std::env::args_os().skip(1), &mut input, &mut output)
}

fn serve(
    args: impl Iterator<Item = OsString>,
    input: &mut impl Read,
    output: &mut impl Write,
) -> ExitCode {
    match run(args, input, output) {
        Ok(status) => status,
        Err(error) => {
            let _ = reply(output, b'E', error.reason());
            ExitCode::SUCCESS
        }
    }
}

fn run(
    mut args: impl Iterator<Item = OsString>,
    input: &mut impl Read,
    output: &mut impl Write,
) -> Result<ExitCode, Error> {
    let Some(first) = args.next() else {
        return Err(Error::invalid_input());
    };
    if first.as_encoded_bytes() == b"lock" {
        let (Some(lock_path), None) = (args.next(), args.next()) else {
            return Err(Error::invalid_input());
        };
        return run_lock(&lock_path, input, output);
    }
    if first.as_encoded_bytes() == b"locked-store" {
        let (Some(mode), Some(target_path), None) = (args.next(), args.next(), args.next()) else {
            return Err(Error::invalid_input());
        };
        let nonblock = match mode.as_encoded_bytes() {
            b"block" => false,
            b"nonblock" => true,
            _ => return Err(Error::invalid_input()),
        };
        return run_locked_store(nonblock, &target_path, input, output);
    }
    let policy = first;
    let (Some(sync), Some(target), Some(stage), None) =
        (args.next(), args.next(), args.next(), args.next())
    else {
        return Err(Error::invalid_input());
    };
    let policy = match policy.as_encoded_bytes() {
        b"replace" => Policy::Replace,
        b"create" => Policy::Create,
        _ => return Err(Error::invalid_input()),
    };
    let sync = match sync.as_encoded_bytes() {
        b"full" => SyncMode::Full,
        b"data" => SyncMode::Data,
        b"none" => SyncMode::None,
        _ => return Err(Error::invalid_input()),
    };
    let mut save = Save::open(policy, &target, &stage)?;
    reply(output, b'O', b"")?;

    let mut packet = [0; MAX_PAYLOAD + 1];
    loop {
        match read_packet(input, &mut packet)? {
            Some([1, bytes @ ..]) => save.write(bytes)?,
            Some([2]) => break,
            Some([4]) => return reply_aborted(output, save.abort()),
            None => return Ok(ExitCode::SUCCESS),
            _ => return Err(Error::invalid_input()),
        }
    }

    let prepared = save.prepare(sync)?;
    reply(output, b'P', b"")?;
    match read_packet(input, &mut packet)? {
        Some([3]) => {
            let status = prepared.install(&mut packet)?;
            // Once installed, a failed receipt is not a refusal. Do not try
            // to append an error packet to an already broken reply stream.
            if reply(output, status, b"").is_err() {
                return Ok(ExitCode::FAILURE);
            }
        }
        Some([4]) => return reply_aborted(output, prepared.abort()),
        None => (),
        _ => return Err(Error::invalid_input()),
    }
    Ok(ExitCode::SUCCESS)
}

fn run_lock(
    lock_path: &std::ffi::OsStr,
    input: &mut impl Read,
    output: &mut impl Write,
) -> Result<ExitCode, Error> {
    let _lock = acquire_lock(lock_path)?;
    reply(output, b'L', b"")?;

    let mut packet = [0; MAX_PAYLOAD + 1];
    match read_packet(input, &mut packet)? {
        Some([4]) => {
            let _ = reply(output, b'R', b"");
            Ok(ExitCode::SUCCESS)
        }
        None => Ok(ExitCode::SUCCESS),
        _ => Err(Error::invalid_input()),
    }
}

fn run_locked_store(
    nonblock: bool,
    target_path: &std::ffi::OsStr,
    input: &mut impl Read,
    output: &mut impl Write,
) -> Result<ExitCode, Error> {
    let store = LockedStore::open(target_path, nonblock)?;
    let mut packet = [0; MAX_PAYLOAD + 1];
    store.stream_current(output, &mut packet[..MAX_PAYLOAD])?;

    let mut stage: Option<file::LockedStoreWrite<'_>> = None;
    loop {
        match read_packet(input, &mut packet)? {
            Some([4]) | None => {
                if let Some(open_stage) = stage {
                    let _ = open_stage.abort();
                }
                let _ = reply(output, b'A', b"");
                return Ok(ExitCode::SUCCESS);
            }
            Some([1, bytes @ ..]) => {
                let open_stage = match &mut stage {
                    Some(existing) => existing,
                    None => stage.insert(store.begin_write()?),
                };
                open_stage.write(bytes)?;
            }
            Some([2]) => break,
            _ => return Err(Error::invalid_input()),
        }
    }

    let open_stage = match stage {
        Some(existing) => existing,
        None => store.begin_write()?,
    };
    let status = open_stage.commit()?;
    if reply(output, status, b"").is_err() {
        return Ok(ExitCode::FAILURE);
    }
    Ok(ExitCode::SUCCESS)
}

fn reply_aborted(output: &mut impl Write, result: Result<(), Error>) -> Result<ExitCode, Error> {
    result?;
    reply(output, b'A', b"")?;
    Ok(ExitCode::SUCCESS)
}

fn read_packet<'a>(
    input: &mut impl Read,
    buf: &'a mut [u8; MAX_PAYLOAD + 1],
) -> io::Result<Option<&'a [u8]>> {
    let mut header = [0; 4];
    if !read_or_eof(input, &mut header)? {
        return Ok(None);
    }
    let len = decode_length(header) as usize;
    if len == 0 || len > buf.len() {
        return Err(io::ErrorKind::InvalidData.into());
    }
    let bytes = &mut buf[..len];
    Ok(read_or_eof(input, bytes)?.then_some(bytes))
}

fn read_or_eof(input: &mut impl Read, buf: &mut [u8]) -> io::Result<bool> {
    match input.read_exact(buf) {
        Ok(()) => Ok(true),
        Err(error) if error.kind() == io::ErrorKind::UnexpectedEof => Ok(false),
        Err(error) => Err(error),
    }
}

fn reply(output: &mut impl Write, tag: u8, payload: &[u8]) -> io::Result<()> {
    output.write_all(&encode_header(tag, payload.len()))?;
    output.write_all(payload)?;
    output.flush()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;
    use std::fs;
    use std::os::unix::ffi::OsStrExt;

    struct LoseReceipt {
        writes: Vec<Vec<u8>>,
    }

    impl Write for LoseReceipt {
        fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
            self.writes.push(bytes.to_vec());
            if self.writes.len() > 2 {
                Err(io::ErrorKind::BrokenPipe.into())
            } else {
                Ok(bytes.len())
            }
        }

        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    #[test]
    fn losing_the_commit_receipt_does_not_turn_installation_into_refusal() {
        let template = fs::canonicalize(std::env::temp_dir())
            .unwrap()
            .join("minga-atomic-receipt.XXXXXX");
        let root =
            minga_helpers::sys::mkdtemp(CString::new(template.as_os_str().as_bytes()).unwrap())
                .unwrap();
        let root = std::path::Path::new(std::ffi::OsStr::from_bytes(root.as_bytes()));
        let target = root.join("target");
        let stage = ".target.minga-save-9L4x1a2b3c4d5e6f.tmp";
        let args = [
            OsString::from("create"),
            OsString::from("none"),
            target.clone().into_os_string(),
            OsString::from(stage),
        ];
        let mut commands = encode_header(1, 3).to_vec();
        commands.extend(b"new");
        commands.extend(encode_header(2, 0));
        commands.extend(encode_header(3, 0));

        let mut output = LoseReceipt { writes: Vec::new() };
        let status = serve(args.into_iter(), &mut commands.as_slice(), &mut output);
        let bytes = fs::read(&target);
        let stage_error = fs::symlink_metadata(root.join(stage)).err();
        fs::remove_dir_all(root).unwrap();

        assert_eq!(status, ExitCode::FAILURE);
        assert_eq!(bytes.unwrap(), b"new");
        assert_eq!(stage_error.unwrap().kind(), io::ErrorKind::NotFound);
        assert_eq!(
            output.writes,
            b"OPI".map(|tag| encode_header(tag, 0).to_vec())
        );
    }
}
