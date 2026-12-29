//! Open and read one bounded regular file on a private packet4 connection.

use std::ffi::{CString, OsStr};
use std::fs::{File, OpenOptions};
use std::io::{self, Read, Write};
use std::os::fd::AsFd;
use std::os::unix::{ffi::OsStrExt, fs::OpenOptionsExt};
use std::path::Path;
use std::process::ExitCode;

use minga_helpers::{frame::encode_header, sys};

fn main() -> ExitCode {
    if sys::arm_process_deadline(3).is_err() {
        return ExitCode::FAILURE;
    }
    match read_request(&mut io::stdin().lock(), &mut io::stdout().lock()) {
        Ok(()) => ExitCode::SUCCESS,
        Err(_) => ExitCode::FAILURE,
    }
}

fn read_request(input: &mut impl Read, output: &mut impl Write) -> io::Result<()> {
    let mut header = [0; 4];
    input.read_exact(&mut header)?;
    let length = u32::from_be_bytes(header);
    input.read_exact(&mut header)?;
    let limit = u64::from(u32::from_be_bytes(header));
    if !(5..=u16::MAX.into()).contains(&length) {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    let mut path = vec![0; length as usize - 4];
    input.read_exact(&mut path)?;
    let path = Path::new(OsStr::from_bytes(&path));
    let (mut file, meta) =
        match open_drop_file(path).and_then(|file| file.metadata().map(|meta| (file, meta))) {
            Ok(opened) => opened,
            Err(err) if err.kind() == io::ErrorKind::NotFound => return reply(output, b'N', b""),
            Err(err) if err.raw_os_error() == Some(libc::ELOOP) => {
                return reply(output, b'T', b"symbolic link");
            }
            Err(err) => return reply(output, b'E', err.kind().to_string().as_bytes()),
        };
    if !meta.is_file() {
        let kind = if meta.is_dir() {
            b"directory".as_slice()
        } else {
            b"special"
        };
        return reply(output, b'T', kind);
    }
    let size = meta.len();
    if size > limit {
        return reply(output, b'L', &size.to_be_bytes());
    }
    let mut bytes = vec![0; size as usize];
    match file.read_exact(&mut bytes) {
        Ok(()) => (),
        Err(err) if err.kind() == io::ErrorKind::UnexpectedEof => return reply(output, b'C', b""),
        Err(err) => return reply(output, b'E', err.kind().to_string().as_bytes()),
    }
    match file.read(&mut [0]) {
        Ok(0) => reply(output, b'R', &bytes),
        Ok(_) => reply(output, b'C', b""),
        Err(err) => reply(output, b'E', err.kind().to_string().as_bytes()),
    }
}

fn open_drop_file(path: &Path) -> io::Result<File> {
    let parent = path.parent().ok_or(io::ErrorKind::InvalidInput)?;
    let name = path.file_name().ok_or(io::ErrorKind::InvalidInput)?;
    let name = CString::new(name.as_bytes())?;
    let directory = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
        .open(parent)?;
    sys::open_drop_file(directory.as_fd(), &name).map(File::from)
}

fn reply(output: &mut impl Write, tag: u8, bytes: &[u8]) -> io::Result<()> {
    output.write_all(&encode_header(tag, bytes.len()))?;
    output.write_all(bytes)?;
    output.flush()
}
