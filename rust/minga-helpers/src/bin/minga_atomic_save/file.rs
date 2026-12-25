//! The helper owns all filesystem mutations and the descriptors that authorize them.

use std::ffi::{CStr, CString, OsStr};
use std::fs::File;
use std::io::{self, Read, Write};
use std::os::fd::{AsFd, BorrowedFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;

use minga_helpers::{frame::MAX_PAYLOAD, sys};
use sha2::{Digest, Sha256};

const DATA: &CStr = c"data";
const STAGE_MODE: libc::mode_t = 0o600;
const PRIVATE_DIRECTORY_MODE: libc::mode_t = 0o700;
const PERMISSIONS: libc::mode_t = 0o7777;
const NOFOLLOW: libc::c_int = libc::O_NOFOLLOW | libc::O_CLOEXEC;
const DIRECTORY_FLAGS: libc::c_int = SEARCH | libc::O_DIRECTORY | NOFOLLOW;
const DATA_IDENTITY_FLAGS: libc::c_int = libc::O_RDONLY | libc::O_NONBLOCK | NOFOLLOW;

// Opening for search does not require permission to list an ancestor's entries.
#[cfg(target_os = "linux")]
const SEARCH: libc::c_int = libc::O_PATH;
#[cfg(target_os = "macos")]
const SEARCH: libc::c_int = libc::O_SEARCH;

// The target is a metadata pin, not a reader: a write-only file is replaceable.
#[cfg(target_os = "linux")]
const TARGET_IDENTITY_FLAGS: libc::c_int = libc::O_PATH | NOFOLLOW;
#[cfg(target_os = "macos")]
const TARGET_IDENTITY_FLAGS: libc::c_int = libc::O_EVTONLY | libc::O_NONBLOCK | NOFOLLOW;

#[derive(Clone, Copy)]
pub(super) enum Policy {
    Replace,
    Create,
}

pub(super) enum SyncMode {
    Full,
    Data,
    None,
}

pub(super) enum Error {
    Changed,
    Busy,
    UnsupportedAcl,
    UnsafeStaging,
    Io(io::Error),
}

impl Error {
    pub(super) fn invalid_input() -> Self {
        io::Error::from(io::ErrorKind::InvalidInput).into()
    }

    pub(super) fn reason(&self) -> &'static [u8] {
        match self {
            Self::Changed => b"write_target_changed",
            Self::Busy => b"ebusy",
            Self::UnsupportedAcl => b"unsupported_acl",
            Self::UnsafeStaging => b"unsafe_staging",
            Self::Io(error) => match error.raw_os_error() {
                Some(libc::EEXIST) => b"eexist",
                Some(libc::EACCES) => b"eacces",
                Some(libc::EPERM) => b"eperm",
                Some(libc::ENOENT) => b"enoent",
                Some(libc::ENOSPC) => b"enospc",
                Some(libc::ELOOP) => b"eloop",
                _ => b"io",
            },
        }
    }
}

impl From<io::Error> for Error {
    fn from(error: io::Error) -> Self {
        Self::Io(error)
    }
}

pub(super) fn acquire_lock(path: &OsStr) -> Result<OwnedFd, Error> {
    let bytes = path.as_bytes();
    if !bytes.starts_with(b"/") || bytes.len() == 1 {
        return Err(Error::invalid_input());
    }
    let c_path = CString::new(bytes).map_err(|_| Error::invalid_input())?;
    let fd = posix::open_lock(&c_path)?;
    posix::flock_ex(fd.as_fd())?;
    Ok(fd)
}

pub(super) struct LockedStore {
    parent: OwnedFd,
    target_name: CString,
    _lock_fd: OwnedFd,
}

pub(super) struct LockedStoreWrite<'a> {
    store: &'a LockedStore,
    stage: Stage,
    writer: File,
}

impl LockedStore {
    pub(super) fn open(target_path: &OsStr, nonblock: bool) -> Result<Self, Error> {
        let bytes = target_path.as_bytes();
        if !bytes.starts_with(b"/") || bytes.len() == 1 {
            return Err(Error::invalid_input());
        }
        let Some(slash) = bytes.iter().rposition(|&b| b == b'/') else {
            return Err(Error::invalid_input());
        };
        let parent_bytes = if slash == 0 { b"/" } else { &bytes[..slash] };
        let base_bytes = &bytes[slash + 1..];
        let target_name = component(base_bytes)?;
        let parent_c = CString::new(parent_bytes).map_err(|_| Error::invalid_input())?;
        let mut lock_bytes = base_bytes.to_vec();
        lock_bytes.extend_from_slice(b".lock");
        let lock_name = CString::new(lock_bytes).map_err(|_| Error::invalid_input())?;

        // Open parent directory once; every subsequent lock, read, stage, and renameat uses this fd.
        let parent = posix::open_dir(&parent_c)?;
        let lock_fd = posix::open_at(
            parent.as_fd(),
            &lock_name,
            libc::O_CREAT | libc::O_RDWR | libc::O_CLOEXEC | libc::O_NOFOLLOW,
            STAGE_MODE,
        )?;
        if nonblock {
            posix::flock_nb(lock_fd.as_fd())?;
        } else {
            posix::flock_ex(lock_fd.as_fd())?;
        }
        Ok(Self {
            parent,
            target_name,
            _lock_fd: lock_fd,
        })
    }

    pub(super) fn stream_current(
        &self,
        output: &mut impl Write,
        buf: &mut [u8],
    ) -> Result<(), Error> {
        let fd = match posix::open_at(
            self.parent.as_fd(),
            &self.target_name,
            libc::O_RDONLY | NOFOLLOW,
            0,
        ) {
            Ok(fd) => fd,
            Err(error) if error.kind() == io::ErrorKind::NotFound => {
                output.write_all(&minga_helpers::frame::encode_header(b'M', 0))?;
                output.flush()?;
                return Ok(());
            }
            Err(error) => return Err(error.into()),
        };
        let mut file = File::from(fd);
        loop {
            let n = file.read(buf)?;
            if n == 0 {
                break;
            }
            output.write_all(&minga_helpers::frame::encode_header(1, n))?;
            output.write_all(&buf[..n])?;
        }
        output.write_all(&minga_helpers::frame::encode_header(2, 0))?;
        output.flush()?;
        Ok(())
    }

    pub(super) fn begin_write(&self) -> Result<LockedStoreWrite<'_>, Error> {
        let stage_name = generate_stage_name(self.target_name.as_bytes());
        let parent_dup = self.parent.try_clone()?;
        let mut stage = Stage::create(parent_dup, stage_name)?;
        let writer = stage.open_data()?;
        Ok(LockedStoreWrite {
            store: self,
            stage,
            writer,
        })
    }
}

impl LockedStoreWrite<'_> {
    pub(super) fn write(&mut self, bytes: &[u8]) -> io::Result<()> {
        self.writer.write_all(bytes)
    }

    pub(super) fn commit(self) -> Result<u8, Error> {
        self.stage.verify()?;
        let writer_fd = self.writer.as_fd();
        if acl_result(posix::has_access_acl(writer_fd))? {
            return Err(Error::UnsupportedAcl);
        }
        let actual = FileMetadata::from(&posix::stat(writer_fd)?);
        if actual.uid != posix::euid() || actual.mode != STAGE_MODE {
            return Err(Error::Changed);
        }
        self.writer.sync_all()?;
        posix::close(self.writer)?;
        self.stage.verify()?;
        let source = self.stage.dir.as_fd();
        let destination = self.store.parent.as_fd();
        posix::rename(source, DATA, destination, &self.store.target_name)?;
        let mut stage = self.stage;
        stage.file = None;
        Ok(if stage.finish().is_ok() { b'I' } else { b'W' })
    }

    pub(super) fn abort(self) -> Result<(), Error> {
        self.stage.finish()
    }
}

fn generate_stage_name(target: &[u8]) -> CString {
    let mut hasher = Sha256::new();
    hasher.update(target);
    hasher.update(std::process::id().to_le_bytes());
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    hasher.update(nanos.to_le_bytes());
    let digest = hasher.finalize();
    let mut out = Vec::with_capacity(target.len() + 30);
    out.push(b'.');
    out.extend_from_slice(target);
    out.extend_from_slice(b".minga-save-");
    for byte in &digest[..8] {
        const HEX: &[u8; 16] = b"0123456789abcdef";
        out.push(HEX[(byte >> 4) as usize]);
        out.push(HEX[(byte & 0xf) as usize]);
    }
    out.extend_from_slice(b".tmp");
    CString::new(out).expect("stage name contains no NUL bytes")
}

pub(super) struct Save {
    transaction: Transaction,
    writer: File,
    hasher: Sha256,
    bytes_written: u64,
}

pub(super) struct PreparedSave {
    transaction: Transaction,
    digest: [u8; 32],
    bytes_written: u64,
}

struct Transaction {
    policy: Policy,
    parent_path: Vec<CString>,
    target_name: CString,
    previous: Option<Target>,
    stage: Stage,
}

impl Save {
    pub(super) fn open(policy: Policy, target: &OsStr, stage: &OsStr) -> Result<Self, Error> {
        let mut parent_path = target
            .as_bytes()
            .strip_prefix(b"/")
            .ok_or_else(Error::invalid_input)?
            .split(|&byte| byte == b'/')
            .map(component)
            .collect::<Result<Vec<_>, _>>()?;
        let target_name = parent_path.pop().ok_or_else(Error::invalid_input)?;
        let stage_name = component(stage.as_bytes())?;
        if !valid_stage_name(&target_name, &stage_name) {
            return Err(Error::Changed);
        }

        let parent = walk_parent(&parent_path, true)?;
        let previous = observe_target(parent.as_fd(), &target_name, policy)?;
        let mut transaction = Transaction {
            policy,
            parent_path,
            target_name,
            previous,
            stage: Stage::create(parent, stage_name)?,
        };
        // Distinct byte strings may resolve to the same directory entry. The
        // staging name can at most expose an empty private directory; refuse
        // the collision before creating data or acknowledging the open.
        if transaction.previous.is_none() {
            transaction.verify_target()?;
        }
        let writer = transaction.stage.open_data()?;
        transaction.verify_access_labels()?;
        Ok(Self {
            transaction,
            writer,
            hasher: Sha256::new(),
            bytes_written: 0,
        })
    }

    pub(super) fn write(&mut self, bytes: &[u8]) -> io::Result<()> {
        self.writer.write_all(bytes)?;
        self.hasher.update(bytes);
        self.bytes_written += bytes.len() as u64;
        Ok(())
    }

    pub(super) fn prepare(self, sync: SyncMode) -> Result<PreparedSave, Error> {
        self.transaction.stage.verify()?;
        let writer = self.writer.as_fd();
        if acl_result(posix::has_access_acl(writer))? {
            return Err(Error::UnsupportedAcl);
        }
        if let Some(previous) = &self.transaction.previous {
            // The verified private directory still protects the data after
            // copying the target's permissions.
            previous.revision.metadata.apply(writer)?;
        }
        self.transaction.verify_stage_access()?;
        match sync {
            SyncMode::Full => self.writer.sync_all()?,
            SyncMode::Data => self.writer.sync_data()?,
            SyncMode::None => (),
        }
        // The identity handle was opened separately, not duplicated. This is
        // the final close of the open file description used to write the data.
        posix::close(self.writer)?;
        Ok(PreparedSave {
            transaction: self.transaction,
            digest: self.hasher.finalize().into(),
            bytes_written: self.bytes_written,
        })
    }

    pub(super) fn abort(self) -> Result<(), Error> {
        self.transaction.stage.finish()
    }
}

impl PreparedSave {
    pub(super) fn install(self, scratch: &mut [u8; MAX_PAYLOAD + 1]) -> Result<u8, Error> {
        // Hash the pinned stage before the final target gate. A slow read
        // must not widen the window after we revalidate the destination.
        let scanned = self.verify_digest(scratch)?;
        let mut transaction = self.transaction;
        let stage = &transaction.stage;
        verify_parent(stage.parent.as_fd(), &transaction.parent_path)?;
        transaction.verify_access_labels()?;
        transaction.verify_stage_access()?;
        if stage.verify()? != scanned {
            return Err(Error::Changed);
        }
        transaction.verify_target()?;

        // POSIX has no portable inode-conditional renameat/linkat/unlinkat.
        // Someone able to replace entries can still act between these checks
        // and the syscall. Pinning both directories prevents redirection
        // through changed ancestors and confines that race to the checked names.
        let source = stage.dir.as_fd();
        let destination = stage.parent.as_fd();
        // Refusals above this boundary are definitely non-mutating. After a
        // syscall, even a seemingly clean errno (e.g. EEXIST on a retried NFS
        // link) can reflect a successful first call whose receipt was lost.
        let replace = transaction.previous.is_some();
        let installed = if replace {
            posix::rename(source, DATA, destination, &transaction.target_name)
        } else {
            // Even a replace request must not clobber a newly appeared target.
            posix::link(source, DATA, destination, &transaction.target_name)
        };
        if installed.is_err() {
            return Ok(b'U');
        }
        if replace {
            // rename consumed the source name; only the directory needs cleanup.
            transaction.stage.file = None;
        }
        Ok(if transaction.stage.finish().is_ok() {
            b'I'
        } else {
            b'W'
        })
    }

    fn verify_digest(&self, scratch: &mut [u8; MAX_PAYLOAD + 1]) -> Result<FileRevision, Error> {
        let mut data = self.transaction.stage.data();
        let before = FileRevision::from(&posix::stat(data.as_fd())?);
        if u64::try_from(before.size) != Ok(self.bytes_written) {
            return Err(Error::Changed);
        }

        let mut hasher = Sha256::new();
        let mut remaining = self.bytes_written;
        while remaining > 0 {
            let count = remaining.min(scratch.len() as u64) as usize;
            let chunk = &mut scratch[..count];
            data.read_exact(chunk).map_err(|error| {
                if error.kind() == io::ErrorKind::UnexpectedEof {
                    Error::Changed
                } else {
                    error.into()
                }
            })?;
            hasher.update(&*chunk);
            remaining -= count as u64;
        }
        let digest: [u8; 32] = hasher.finalize().into();
        if digest != self.digest {
            return Err(Error::Changed);
        }
        Ok(before)
    }

    pub(super) fn abort(self) -> Result<(), Error> {
        self.transaction.stage.finish()
    }
}

impl Transaction {
    fn verify_access_labels(&self) -> Result<(), Error> {
        #[cfg(target_os = "linux")]
        if let Some(target) = &self.previous
            && !matches!(
                posix::selinux_labels_match(target.fd.as_fd(), self.stage.data().as_fd()),
                Ok(true)
            )
        {
            return Err(Error::UnsupportedAcl);
        }
        Ok(())
    }

    fn verify_stage_access(&self) -> Result<(), Error> {
        let fd = self.stage.data().as_fd();
        let actual = FileMetadata::from(&posix::stat(fd)?);
        let metadata_matches = match &self.previous {
            Some(previous) => actual == previous.revision.metadata,
            None => actual.uid == posix::euid() && actual.mode == STAGE_MODE,
        };
        if !metadata_matches {
            return Err(Error::Changed);
        }
        if acl_result(posix::has_access_acl(fd))? {
            return Err(Error::UnsupportedAcl);
        }
        Ok(())
    }

    fn verify_target(&self) -> Result<(), Error> {
        let parent = self.stage.parent.as_fd();
        if let Some(original) = &self.previous {
            let fd = original.fd.as_fd();
            check_target_acl(fd)?;
            let live = posix::stat(fd)?;
            let entry = posix::stat_at(parent, &self.target_name)?.ok_or(Error::Changed)?;
            return if same_inode(&entry, &live) && FileRevision::from(&entry) == original.revision {
                Ok(())
            } else {
                Err(Error::Changed)
            };
        }
        match posix::stat_at(parent, &self.target_name)? {
            None => Ok(()),
            Some(entry)
                if matches!(self.policy, Policy::Create)
                    && !same_inode(&entry, &posix::stat(self.stage.dir.as_fd())?) =>
            {
                Err(io::Error::from_raw_os_error(libc::EEXIST).into())
            }
            Some(_) => Err(Error::Changed),
        }
    }
}

struct Stage {
    parent: OwnedFd,
    name: CString,
    dir: OwnedFd,
    file: Option<File>,
    cleanup_pending: bool,
}

impl Stage {
    fn create(parent: OwnedFd, name: CString) -> Result<Self, Error> {
        verify_staging_parent(parent.as_fd())?;
        posix::mkdir_private(parent.as_fd(), &name)?;
        // mkdirat cannot return an fd. The pinned, owner-only parent prevents
        // another UID from substituting a child during bootstrap. Same-UID
        // processes are trusted here. Do not adopt an unverified child.
        let entry = posix::stat_at(parent.as_fd(), &name)?.ok_or(Error::Changed)?;
        let dir = posix::open_at(
            parent.as_fd(),
            &name,
            libc::O_RDONLY | libc::O_DIRECTORY | NOFOLLOW,
            0,
        )
        .map_err(path_error)?;
        let live = posix::stat(dir.as_fd())?;
        if !same_inode(&entry, &live) || !is_private_directory(&live) {
            return Err(Error::Changed);
        }
        verify_staging_parent(parent.as_fd())?;
        verify_no_directory_acl(dir.as_fd())?;
        Ok(Self {
            parent,
            name,
            dir,
            file: None,
            cleanup_pending: true,
        })
    }

    fn open_data(&mut self) -> Result<File, Error> {
        let dir = self.dir.as_fd();
        let writer = File::from(posix::open_at(
            dir,
            DATA,
            libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL | NOFOLLOW,
            STAGE_MODE,
        )?);
        let identity = || -> Result<File, Error> {
            // The directory was verified ACL-free. If the file nonetheless
            // has an ACL, do not widen its mode or accept any bytes.
            if acl_result(posix::has_access_acl(writer.as_fd()))? {
                return Err(Error::UnsupportedAcl);
            }
            // Restore the exact private mode if umask removed permissions.
            posix::chmod(writer.as_fd(), STAGE_MODE)?;
            let identity = posix::open_at(dir, DATA, DATA_IDENTITY_FLAGS, 0).map_err(path_error)?;
            if !same_inode(
                &posix::stat(writer.as_fd())?,
                &posix::stat(identity.as_fd())?,
            ) {
                return Err(Error::Changed);
            }
            Ok(File::from(identity))
        };
        match identity() {
            Ok(identity) => {
                self.file = Some(identity);
                Ok(writer)
            }
            Err(error) => {
                // Keep the original inode pinned for cleanup even if a second
                // open failed or found a different entry.
                self.file = Some(writer);
                Err(error)
            }
        }
    }

    fn data(&self) -> &File {
        self.file.as_ref().expect("prepared save has stage data")
    }

    fn verify_directory(&self) -> Result<(), Error> {
        let dir = posix::stat(self.dir.as_fd())?;
        if !is_private_directory(&dir) || !entry_matches(self.parent.as_fd(), &self.name, &dir)? {
            return Err(Error::Changed);
        }
        verify_staging_parent(self.parent.as_fd())?;
        verify_no_directory_acl(self.dir.as_fd())
    }

    fn verify(&self) -> Result<FileRevision, Error> {
        self.verify_directory()?;
        let data = posix::stat(self.data().as_fd())?;
        if entry_matches(self.dir.as_fd(), DATA, &data)? {
            Ok(FileRevision::from(&data))
        } else {
            Err(Error::Changed)
        }
    }

    fn finish(mut self) -> Result<(), Error> {
        self.cleanup_pending = false;
        self.remove()
    }

    fn remove(&self) -> Result<(), Error> {
        if let Some(file) = &self.file {
            remove_entry(self.dir.as_fd(), DATA, file.as_fd(), 0)?;
        }
        remove_entry(
            self.parent.as_fd(),
            &self.name,
            self.dir.as_fd(),
            libc::AT_REMOVEDIR,
        )
    }
}

impl Drop for Stage {
    fn drop(&mut self) {
        if self.cleanup_pending {
            let _ = self.remove();
        }
    }
}

fn verify_staging_parent(fd: BorrowedFd<'_>) -> Result<(), Error> {
    let parent = posix::stat(fd)?;
    if parent.st_uid != posix::euid() || parent.st_mode & 0o022 != 0 {
        return Err(Error::UnsafeStaging);
    }
    verify_no_directory_acl(fd)
}

fn verify_no_directory_acl(fd: BorrowedFd<'_>) -> Result<(), Error> {
    if !matches!(posix::has_directory_acl(fd), Ok(false)) {
        return Err(Error::UnsafeStaging);
    }
    Ok(())
}

fn is_private_directory(stat: &libc::stat) -> bool {
    stat.st_uid == posix::euid() && stat.st_mode & 0o777 == PRIVATE_DIRECTORY_MODE
}

fn entry_matches(parent: BorrowedFd<'_>, name: &CStr, live: &libc::stat) -> Result<bool, Error> {
    match posix::stat_at(parent, name)? {
        Some(entry) if !same_inode(live, &entry) => Err(Error::Changed),
        Some(_) => Ok(true),
        None => Ok(false),
    }
}

fn remove_entry(
    parent: BorrowedFd<'_>,
    name: &CStr,
    fd: BorrowedFd<'_>,
    flags: libc::c_int,
) -> Result<(), Error> {
    if entry_matches(parent, name, &posix::stat(fd)?)? {
        match posix::unlink(parent, name, flags) {
            Err(error) if error.kind() == io::ErrorKind::NotFound => (),
            result => result?,
        }
    }
    Ok(())
}

struct Target {
    fd: OwnedFd,
    revision: FileRevision,
}

#[derive(PartialEq, Eq)]
struct FileRevision {
    metadata: FileMetadata,
    size: libc::off_t,
    mtime: (libc::time_t, libc::c_long),
    ctime: (libc::time_t, libc::c_long),
}

impl From<&libc::stat> for FileRevision {
    fn from(stat: &libc::stat) -> Self {
        Self {
            metadata: FileMetadata::from(stat),
            size: stat.st_size,
            mtime: (stat.st_mtime, stat.st_mtime_nsec),
            ctime: (stat.st_ctime, stat.st_ctime_nsec),
        }
    }
}

#[derive(PartialEq, Eq)]
struct FileMetadata {
    uid: libc::uid_t,
    gid: libc::gid_t,
    mode: libc::mode_t,
}

impl FileMetadata {
    fn from(stat: &libc::stat) -> Self {
        Self {
            uid: stat.st_uid,
            gid: stat.st_gid,
            mode: stat.st_mode & PERMISSIONS,
        }
    }

    fn apply(&self, fd: BorrowedFd<'_>) -> io::Result<()> {
        let existing = Self::from(&posix::stat(fd)?);
        if existing == *self {
            return Ok(());
        }
        if (existing.uid, existing.gid) != (self.uid, self.gid) {
            posix::chown(fd, self.uid, self.gid)?;
        }
        // Set the mode after chown, which can clear special mode bits.
        posix::chmod(fd, self.mode)?;
        Ok(())
    }
}

fn observe_target(
    parent: BorrowedFd<'_>,
    name: &CStr,
    policy: Policy,
) -> Result<Option<Target>, Error> {
    let Some(entry) = posix::stat_at(parent, name)? else {
        return Ok(None);
    };
    if matches!(policy, Policy::Create) {
        return Err(io::Error::from_raw_os_error(libc::EEXIST).into());
    }
    if entry.st_mode & libc::S_IFMT != libc::S_IFREG {
        return Err(Error::Changed);
    }
    let fd = posix::open_at(parent, name, TARGET_IDENTITY_FLAGS, 0);
    #[cfg(target_os = "macos")]
    let fd = fd.or_else(|error| {
        // Without Apple's private event-only I/O policy, O_EVTONLY still
        // checks the access mode. A write-only file can be pinned without
        // reading or truncating it. If neither access is granted, fail closed.
        if error.raw_os_error() == Some(libc::EACCES) {
            posix::open_at(parent, name, TARGET_IDENTITY_FLAGS | libc::O_WRONLY, 0)
        } else {
            Err(error)
        }
    });
    let fd = fd.map_err(path_error)?;
    let live = posix::stat(fd.as_fd())?;
    if live.st_mode & libc::S_IFMT != libc::S_IFREG || !same_inode(&entry, &live) {
        return Err(Error::Changed);
    }
    check_target_acl(fd.as_fd())?;
    Ok(Some(Target {
        fd,
        revision: FileRevision::from(&live),
    }))
}

fn check_target_acl(fd: BorrowedFd<'_>) -> Result<(), Error> {
    // Mode bits alone cannot reproduce an ACL-bearing target's restrictions.
    // Refuse replacement rather than publish a less restrictive inode.
    if acl_result(posix::has_target_acl(fd))? {
        return Err(Error::UnsupportedAcl);
    }
    Ok(())
}

fn acl_result<T>(result: io::Result<T>) -> Result<T, Error> {
    result.map_err(|error| {
        if error.kind() == io::ErrorKind::Unsupported
            || error
                .raw_os_error()
                .is_some_and(|code| code == libc::ENOTSUP || code == libc::EOPNOTSUPP)
        {
            Error::UnsupportedAcl
        } else {
            error.into()
        }
    })
}

fn valid_stage_name(target: &CStr, stage: &CStr) -> bool {
    // Match the caller's .<target>.minga-save-<base64url of 12 bytes>.tmp
    // contract before mkdir. The target's full basename plus nonignorable ASCII
    // cannot alias the target through case folding or Unicode normalization.
    stage
        .to_bytes()
        .strip_prefix(b".")
        .and_then(|name| name.strip_prefix(target.to_bytes()))
        .and_then(|name| name.strip_prefix(b".minga-save-"))
        .and_then(|name| name.strip_suffix(b".tmp"))
        .is_some_and(|suffix| {
            suffix.len() == 16
                && suffix
                    .iter()
                    .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_'))
        })
}

fn component(bytes: &[u8]) -> Result<CString, Error> {
    if matches!(bytes, b"" | b"." | b"..") || bytes.contains(&b'/') {
        return Err(Error::invalid_input());
    }
    CString::new(bytes).map_err(|_| Error::invalid_input())
}

fn walk_parent(path: &[CString], create_missing: bool) -> Result<OwnedFd, Error> {
    let mut parent = sys::open_path(c"/", DIRECTORY_FLAGS, 0)?;
    for (index, name) in path.iter().enumerate() {
        parent = match posix::open_at(parent.as_fd(), name, DIRECTORY_FLAGS, 0) {
            Err(error) if create_missing && error.kind() == io::ErrorKind::NotFound => {
                // The caller authorized this canonical missing tail, not this name
                // in a directory since moved away from its canonical location.
                verify_parent(parent.as_fd(), &path[..index])?;
                verify_staging_parent(parent.as_fd())?;
                match posix::mkdir(parent.as_fd(), name, 0o755) {
                    Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {
                        return Err(Error::Changed);
                    }
                    result => result?,
                }
                posix::open_at(parent.as_fd(), name, DIRECTORY_FLAGS, 0).map_err(path_error)?
            }
            result => result.map_err(path_error)?,
        };
    }
    Ok(parent)
}

fn verify_parent(pinned: BorrowedFd<'_>, path: &[CString]) -> Result<(), Error> {
    let current = walk_parent(path, false)?;
    if same_inode(&posix::stat(pinned)?, &posix::stat(current.as_fd())?) {
        Ok(())
    } else {
        Err(Error::Changed)
    }
}

fn path_error(error: io::Error) -> Error {
    match error.raw_os_error() {
        Some(libc::ELOOP | libc::ENOTDIR | libc::ENOENT) => Error::Changed,
        _ => error.into(),
    }
}

fn same_inode(left: &libc::stat, right: &libc::stat) -> bool {
    left.st_dev == right.st_dev && left.st_ino == right.st_ino
}

#[allow(unsafe_code)]
mod posix {
    use super::*;
    use std::mem::MaybeUninit;
    use std::os::fd::{AsRawFd, FromRawFd, IntoRawFd};

    pub(super) fn open_at(
        parent: BorrowedFd<'_>,
        name: &CStr,
        flags: libc::c_int,
        mode: libc::mode_t,
    ) -> io::Result<OwnedFd> {
        // SAFETY: name is NUL-terminated, parent is live, and mode is promoted for varargs.
        let fd = unsafe {
            libc::openat(
                parent.as_raw_fd(),
                name.as_ptr(),
                flags,
                libc::c_uint::from(mode),
            )
        };
        status(fd)?;
        // SAFETY: openat returned a newly owned descriptor.
        Ok(unsafe { OwnedFd::from_raw_fd(fd) })
    }

    pub(super) fn stat(fd: BorrowedFd<'_>) -> io::Result<libc::stat> {
        let mut stat = MaybeUninit::uninit();
        // SAFETY: stat points to writable storage and fd is live.
        status(unsafe { libc::fstat(fd.as_raw_fd(), stat.as_mut_ptr()) })?;
        // SAFETY: successful fstat initialized stat.
        Ok(unsafe { stat.assume_init() })
    }

    pub(super) fn stat_at(parent: BorrowedFd<'_>, name: &CStr) -> io::Result<Option<libc::stat>> {
        let mut stat = MaybeUninit::uninit();
        // SAFETY: stat is writable, name is NUL-terminated, and parent is live.
        let result = unsafe {
            libc::fstatat(
                parent.as_raw_fd(),
                name.as_ptr(),
                stat.as_mut_ptr(),
                libc::AT_SYMLINK_NOFOLLOW,
            )
        };
        match status(result) {
            // SAFETY: successful fstatat initialized stat.
            Ok(()) => Ok(Some(unsafe { stat.assume_init() })),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(error) => Err(error),
        }
    }

    pub(super) fn mkdir(parent: BorrowedFd<'_>, name: &CStr, mode: libc::mode_t) -> io::Result<()> {
        // SAFETY: name is NUL-terminated and parent is live.
        status(unsafe { libc::mkdirat(parent.as_raw_fd(), name.as_ptr(), mode) })
    }

    pub(super) fn mkdir_private(parent: BorrowedFd<'_>, name: &CStr) -> io::Result<()> {
        // SAFETY: This standalone process is single-threaded. Set the creation
        // mask only around mkdir so even an inherited 0777 yields mode 0700.
        let previous = unsafe { libc::umask(0o077) };
        let result = mkdir(parent, name, PRIVATE_DIRECTORY_MODE);
        // SAFETY: Restore the mask saved immediately above.
        unsafe { libc::umask(previous) };
        result
    }

    pub(super) fn euid() -> libc::uid_t {
        // SAFETY: geteuid takes no arguments and has no preconditions.
        unsafe { libc::geteuid() }
    }

    #[cfg(target_os = "macos")]
    pub(super) use darwin_acl::{
        has_access_acl, has_access_acl as has_directory_acl, has_access_acl as has_target_acl,
    };

    #[cfg(target_os = "linux")]
    const ACCESS_ACL: &CStr = c"system.posix_acl_access";

    #[cfg(target_os = "linux")]
    pub(super) fn has_target_acl(fd: BorrowedFd<'_>) -> io::Result<bool> {
        has_procfd_acl(fd, ACCESS_ACL)
    }

    #[cfg(target_os = "linux")]
    pub(super) fn has_directory_acl(fd: BorrowedFd<'_>) -> io::Result<bool> {
        Ok(has_procfd_acl(fd, ACCESS_ACL)? || has_procfd_acl(fd, c"system.posix_acl_default")?)
    }

    #[cfg(target_os = "linux")]
    fn has_procfd_acl(fd: BorrowedFd<'_>, name: &CStr) -> io::Result<bool> {
        // fgetxattr rejects O_PATH; this kernel magic link addresses the
        // inode held by fd, even if the destination name is exchanged.
        let result = with_procfd(fd, |path| {
            // SAFETY: both names are NUL-terminated; null/zero queries only size.
            acl_presence(unsafe {
                libc::getxattr(path.as_ptr(), name.as_ptr(), std::ptr::null_mut(), 0)
            })
        });
        match result {
            // This is a live descriptor, not a lookup of the destination name.
            // A missing procfd path means we cannot inspect its ACL model.
            Err(error) if error.kind() == io::ErrorKind::NotFound => {
                Err(io::ErrorKind::Unsupported.into())
            }
            result => result,
        }
    }

    #[cfg(target_os = "linux")]
    pub(super) fn has_access_acl(fd: BorrowedFd<'_>) -> io::Result<bool> {
        // SAFETY: the descriptor is live, the attribute name is NUL-terminated,
        // and null/zero queries only size.
        acl_presence(unsafe {
            libc::fgetxattr(fd.as_raw_fd(), ACCESS_ACL.as_ptr(), std::ptr::null_mut(), 0)
        })
    }

    #[cfg(target_os = "linux")]
    fn acl_presence(size: libc::ssize_t) -> io::Result<bool> {
        if size >= 0 {
            return Ok(true);
        }
        let error = io::Error::last_os_error();
        // ENOTSUP doesn't establish that the filesystem has no ACL; for
        // example a network filesystem can use a different ACL model.
        match error.raw_os_error() {
            Some(libc::ENODATA) => Ok(false),
            _ => Err(error),
        }
    }

    #[cfg(target_os = "linux")]
    pub(super) fn selinux_labels_match(
        target: BorrowedFd<'_>,
        stage: BorrowedFd<'_>,
    ) -> io::Result<bool> {
        const LABEL: &CStr = c"security.selinux";
        let target = with_procfd(target, |path| {
            read_label(|value, len| {
                // SAFETY: names are NUL-terminated and the buffer is writable
                // for len bytes, or null when querying size.
                unsafe { libc::getxattr(path.as_ptr(), LABEL.as_ptr(), value, len) }
            })
        })?;
        let stage = read_label(|value, len| {
            // SAFETY: stage is live, the name is NUL-terminated, and the
            // buffer is writable for len bytes, or null when querying size.
            unsafe { libc::fgetxattr(stage.as_raw_fd(), LABEL.as_ptr(), value, len) }
        })?;
        Ok(target == stage)
    }

    #[cfg(target_os = "linux")]
    fn with_procfd<T>(fd: BorrowedFd<'_>, f: impl FnOnce(&CStr) -> T) -> T {
        let path = format!("/proc/self/fd/{}\0", fd.as_raw_fd());
        f(CStr::from_bytes_with_nul(path.as_bytes()).expect("numeric fd path"))
    }

    #[cfg(target_os = "linux")]
    fn read_label(
        mut read: impl FnMut(*mut libc::c_void, usize) -> libc::ssize_t,
    ) -> io::Result<Option<Vec<u8>>> {
        let len = read(std::ptr::null_mut(), 0);
        if len < 0 {
            let error = io::Error::last_os_error();
            return if error.raw_os_error() == Some(libc::ENODATA) {
                Ok(None)
            } else {
                Err(error)
            };
        }
        if len == 0 {
            return Err(io::ErrorKind::InvalidData.into());
        }
        let mut label = vec![0; len as usize];
        let read_len = read(label.as_mut_ptr().cast(), label.len());
        if read_len < 0 {
            return Err(io::Error::last_os_error());
        }
        // Refuse a label that changed size between queries.
        if read_len != len {
            return Err(io::ErrorKind::InvalidData.into());
        }
        Ok(Some(label))
    }

    #[cfg(target_os = "macos")]
    mod darwin_acl {
        use super::{AsRawFd, BorrowedFd, io, status};
        use std::ptr::{self, NonNull};

        // Darwin's acl_get_fd reads ACL_TYPE_EXTENDED and is not bound by libc.
        const ACL_FIRST_ENTRY: libc::c_int = 0;

        unsafe extern "C" {
            fn acl_get_fd(fd: libc::c_int) -> *mut libc::c_void;
            fn acl_get_entry(
                acl: *mut libc::c_void,
                entry_id: libc::c_int,
                entry: *mut *mut libc::c_void,
            ) -> libc::c_int;
            fn acl_free(acl: *mut libc::c_void) -> libc::c_int;
        }

        struct Acl(NonNull<libc::c_void>);

        impl Drop for Acl {
            fn drop(&mut self) {
                // SAFETY: the pointer owns the allocation returned by the ACL API.
                unsafe { acl_free(self.0.as_ptr()) };
            }
        }

        pub(in super::super) fn has_access_acl(fd: BorrowedFd<'_>) -> io::Result<bool> {
            // SAFETY: fd is live; acl_get_fd either allocates an ACL or returns null.
            let Some(acl) = NonNull::new(unsafe { acl_get_fd(fd.as_raw_fd()) }).map(Acl) else {
                let error = io::Error::last_os_error();
                return match error.raw_os_error() {
                    // Darwin uses ENOENT for the absent filesec ACL property.
                    Some(libc::ENOENT | libc::ENOATTR) => Ok(false),
                    _ => Err(error),
                };
            };
            let mut entry = ptr::null_mut();
            // SAFETY: the ACL is live and entry points to writable pointer storage.
            match status(unsafe { acl_get_entry(acl.0.as_ptr(), ACL_FIRST_ENTRY, &mut entry) }) {
                Ok(()) => Ok(true),
                // With a valid ACL and ACL_FIRST_ENTRY, EINVAL means no first entry.
                Err(error) if error.raw_os_error() == Some(libc::EINVAL) => Ok(false),
                Err(error) => Err(error),
            }
        }
    }

    pub(super) fn rename(
        from: BorrowedFd<'_>,
        source: &CStr,
        to: BorrowedFd<'_>,
        dest: &CStr,
    ) -> io::Result<()> {
        // SAFETY: both names are NUL-terminated and both descriptors are live.
        status(unsafe {
            libc::renameat(
                from.as_raw_fd(),
                source.as_ptr(),
                to.as_raw_fd(),
                dest.as_ptr(),
            )
        })
    }

    pub(super) fn link(
        from: BorrowedFd<'_>,
        source: &CStr,
        to: BorrowedFd<'_>,
        dest: &CStr,
    ) -> io::Result<()> {
        // SAFETY: both names are NUL-terminated and both descriptors are live.
        status(unsafe {
            libc::linkat(
                from.as_raw_fd(),
                source.as_ptr(),
                to.as_raw_fd(),
                dest.as_ptr(),
                0,
            )
        })
    }

    pub(super) fn unlink(
        parent: BorrowedFd<'_>,
        name: &CStr,
        flags: libc::c_int,
    ) -> io::Result<()> {
        // SAFETY: name is NUL-terminated and parent is live.
        status(unsafe { libc::unlinkat(parent.as_raw_fd(), name.as_ptr(), flags) })
    }

    pub(super) fn chmod(fd: BorrowedFd<'_>, mode: libc::mode_t) -> io::Result<()> {
        // SAFETY: fd is live.
        status(unsafe { libc::fchmod(fd.as_raw_fd(), mode) })
    }

    pub(super) fn chown(fd: BorrowedFd<'_>, uid: libc::uid_t, gid: libc::gid_t) -> io::Result<()> {
        // SAFETY: fd is live.
        status(unsafe { libc::fchown(fd.as_raw_fd(), uid, gid) })
    }

    pub(super) fn open_dir(path: &CStr) -> io::Result<OwnedFd> {
        let flags = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC;
        // SAFETY: path is NUL-terminated.
        let fd = unsafe { libc::open(path.as_ptr(), flags) };
        if fd < 0 {
            Err(io::Error::last_os_error())
        } else {
            // SAFETY: open returned a new owned file descriptor.
            Ok(unsafe { OwnedFd::from_raw_fd(fd) })
        }
    }

    pub(super) fn flock_nb(fd: BorrowedFd<'_>) -> Result<(), Error> {
        loop {
            // SAFETY: fd is live for the duration of the call.
            match status(unsafe { libc::flock(fd.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) }) {
                Ok(()) => return Ok(()),
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                    return Err(Error::Busy);
                }
                Err(error) => return Err(error.into()),
            }
        }
    }

    pub(super) fn open_lock(path: &CStr) -> io::Result<OwnedFd> {
        let flags = libc::O_CREAT | libc::O_RDWR | libc::O_CLOEXEC | libc::O_NOFOLLOW;
        // SAFETY: path is NUL-terminated; O_CREAT accepts a mode_t argument.
        let fd = unsafe { libc::open(path.as_ptr(), flags, STAGE_MODE as libc::c_uint) };
        if fd < 0 {
            Err(io::Error::last_os_error())
        } else {
            // SAFETY: open returned a new owned file descriptor.
            Ok(unsafe { OwnedFd::from_raw_fd(fd) })
        }
    }

    pub(super) fn flock_ex(fd: BorrowedFd<'_>) -> io::Result<()> {
        loop {
            // SAFETY: fd is live for the duration of the call.
            match status(unsafe { libc::flock(fd.as_raw_fd(), libc::LOCK_EX) }) {
                Ok(()) => return Ok(()),
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(error) => return Err(error),
            }
        }
    }

    pub(super) fn close(file: File) -> io::Result<()> {
        // SAFETY: ownership was transferred from File. Never retry close on error.
        status(unsafe { libc::close(file.into_raw_fd()) })
    }

    fn status(code: libc::c_int) -> io::Result<()> {
        if code < 0 {
            Err(io::Error::last_os_error())
        } else {
            Ok(())
        }
    }
}
