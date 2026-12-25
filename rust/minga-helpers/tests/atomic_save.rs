use std::ffi::CString;
use std::fs::{self, Permissions};
use std::io::{Read, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{MetadataExt, PermissionsExt, chown, symlink};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};

use minga_helpers::frame::{MAX_PAYLOAD, decode_length, encode_header};
use minga_helpers::sys;

fn stage_name(target: &Path) -> String {
    let basename = target.file_name().unwrap().to_str().unwrap();
    format!(".{basename}.minga-save-9L4x1a2b3c4d5e6f.tmp")
}

fn stage_path(target: &Path) -> PathBuf {
    target.with_file_name(stage_name(target))
}

struct Scratch(PathBuf);

impl Scratch {
    fn new() -> Self {
        let template = fs::canonicalize(std::env::temp_dir())
            .unwrap()
            .join("minga-atomic-save.XXXXXX");
        let template = CString::new(template.as_os_str().as_bytes()).unwrap();
        let path = sys::mkdtemp(template).unwrap();
        Self(PathBuf::from(std::ffi::OsStr::from_bytes(path.as_bytes())))
    }

    fn path(&self, name: &str) -> PathBuf {
        self.0.join(name)
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        fs::remove_dir_all(&self.0).unwrap();
    }
}

struct Helper {
    child: Child,
    input: ChildStdin,
    output: ChildStdout,
}

impl Helper {
    fn spawn(policy: &str, sync: &str, target: &Path, restrictive_umask: bool) -> Self {
        Self::spawn_with_stage(policy, sync, target, &stage_name(target), restrictive_umask)
    }

    fn spawn_with_stage(
        policy: &str,
        sync: &str,
        target: &Path,
        stage: &str,
        restrictive_umask: bool,
    ) -> Self {
        let executable = env!("CARGO_BIN_EXE_minga-atomic-save");
        let mut command = if restrictive_umask {
            // Set the child's mask, not the test runner's process-wide mask.
            let mut shell = Command::new("/bin/sh");
            shell.args([
                "-c",
                "umask 0777; exec \"$@\"",
                "atomic-save-test",
                executable,
            ]);
            shell
        } else {
            Command::new(executable)
        };
        let mut child = command
            .args([policy, sync])
            .arg(target)
            .arg(stage)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let input = child.stdin.take().unwrap();
        let output = child.stdout.take().unwrap();
        Self {
            child,
            input,
            output,
        }
    }
    fn send(&mut self, tag: u8, contents: &[u8]) {
        self.input
            .write_all(&encode_header(tag, contents.len()))
            .unwrap();
        self.input.write_all(contents).unwrap();
    }

    fn reply(&mut self) -> Vec<u8> {
        let mut header = [0; 4];
        self.output.read_exact(&mut header).unwrap();
        let mut bytes = vec![0; decode_length(header) as usize];
        self.output.read_exact(&mut bytes).unwrap();
        bytes
    }

    fn expect(&mut self, expected: &[u8]) {
        assert_eq!(self.reply(), expected);
    }

    fn prepare(&mut self, contents: &[u8]) {
        self.send(1, contents);
        self.send(2, b"");
        self.expect(b"P");
    }

    fn finish(mut self) {
        drop(self.input);
        let mut remaining = Vec::new();
        self.output.read_to_end(&mut remaining).unwrap();
        assert!(remaining.is_empty());
        assert!(self.child.wait().unwrap().success());
    }
}

fn assert_missing(path: &Path) {
    assert_eq!(
        fs::symlink_metadata(path).unwrap_err().kind(),
        std::io::ErrorKind::NotFound
    );
}

fn mode(path: &Path) -> u32 {
    fs::metadata(path).unwrap().mode() & 0o7777
}

#[cfg(target_os = "macos")]
fn darwin_add_acl(path: &Path, spec: &str) -> bool {
    let chmod = Command::new("/bin/chmod")
        .env("LC_ALL", "C")
        .args(["+a", spec])
        .arg(path)
        .output()
        .unwrap();
    if !chmod.status.success() {
        let error = String::from_utf8_lossy(&chmod.stderr);
        assert!(error.contains("Operation not supported"), "{error}");
        eprintln!("fixture filesystem does not support Darwin ACLs");
        return false;
    }
    true
}

#[cfg(target_os = "macos")]
#[test]
fn replacement_refuses_a_destination_with_a_real_darwin_deny_acl() {
    let dir = Scratch::new();
    let target = dir.path("target");
    fs::write(&target, b"old").unwrap();
    fs::set_permissions(&target, Permissions::from_mode(0o644)).unwrap();
    if !darwin_add_acl(&target, "group:everyone deny read") {
        return;
    }
    let original = fs::metadata(&target).unwrap();
    let mut helper = Helper::spawn("replace", "none", &target, false);
    helper.expect(b"Eunsupported_acl");
    helper.finish();
    assert_missing(&stage_path(&target));
    assert_eq!(fs::metadata(&target).unwrap().ino(), original.ino());
    let acl = Command::new("/bin/ls")
        .arg("-le")
        .arg(&target)
        .output()
        .unwrap();
    assert!(acl.status.success());
    assert!(String::from_utf8_lossy(&acl.stdout).contains("everyone deny read"));
    assert!(
        Command::new("/bin/chmod")
            .arg("-N")
            .arg(&target)
            .status()
            .unwrap()
            .success()
    );
    assert_eq!(fs::read(&target).unwrap(), b"old");
}

#[cfg(target_os = "macos")]
#[test]
fn refuses_a_staging_parent_with_inheritable_darwin_acl_grants() {
    use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};

    fn has_inherited_grant(path: &Path) -> bool {
        let listing = Command::new("/bin/ls")
            .args(["-lde"])
            .arg(path)
            .output()
            .unwrap();
        assert!(listing.status.success());
        String::from_utf8_lossy(&listing.stdout)
            .lines()
            .any(|line| line.contains("everyone inherited allow"))
    }

    let dir = Scratch::new();
    let target = dir.path("target");
    fs::write(&target, b"old").unwrap();
    fs::set_permissions(&target, Permissions::from_mode(0o666)).unwrap();
    if !darwin_add_acl(
        &dir.0,
        "group:everyone allow list,search,add_file,file_inherit,directory_inherit",
    ) {
        return;
    }

    // Prove this real ACL extends to both a 0700 directory and its 0600 data.
    let control = dir.path("control");
    fs::DirBuilder::new().mode(0o700).create(&control).unwrap();
    let control_file = control.join("data");
    fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&control_file)
        .unwrap();
    assert!(has_inherited_grant(&control));
    assert!(has_inherited_grant(&control_file));

    let mut helper = Helper::spawn("replace", "none", &target, false);
    helper.expect(b"Eunsafe_staging");
    helper.finish();
    assert_eq!(fs::read(&target).unwrap(), b"old");
    assert_missing(&stage_path(&target));
}

#[cfg(target_os = "linux")]
#[allow(unsafe_code)]
mod linux_acl {
    use super::*;
    use std::ffi::CStr;
    use std::io;
    use std::os::fd::AsRawFd;
    use std::ptr;

    const ACCESS: &CStr = c"system.posix_acl_access";

    fn set_acl(path: &Path, key: &CStr) -> bool {
        let file = fs::File::open(path).unwrap();
        // Linux's little-endian POSIX ACL xattr: owner rwx, no owning-group
        // permissions, group-class mask r--, other r--. The distinct mask
        // makes this ACL non-equivalent to the resulting mode bits.
        let mut bytes = 2u32.to_le_bytes().to_vec();
        for (tag, permissions) in [(1u16, 7u16), (4, 0), (16, 4), (32, 4)] {
            bytes.extend(tag.to_le_bytes());
            bytes.extend(permissions.to_le_bytes());
            bytes.extend(u32::MAX.to_le_bytes());
        }
        // SAFETY: key is NUL-terminated, file is live, and bytes is readable.
        if unsafe {
            libc::fsetxattr(
                file.as_raw_fd(),
                key.as_ptr(),
                bytes.as_ptr().cast(),
                bytes.len(),
                0,
            )
        } == 0
        {
            return true;
        }
        let error = io::Error::last_os_error();
        assert_eq!(error.raw_os_error(), Some(libc::ENOTSUP), "{error}");
        eprintln!("fixture filesystem does not support Linux POSIX ACLs");
        false
    }

    fn has_acl(path: &Path) -> bool {
        let file = fs::File::open(path).unwrap();
        // SAFETY: file is live and null/zero queries only the attribute size.
        let size =
            unsafe { libc::fgetxattr(file.as_raw_fd(), ACCESS.as_ptr(), ptr::null_mut(), 0) };
        if size >= 0 {
            return true;
        }
        let error = io::Error::last_os_error();
        assert_eq!(error.raw_os_error(), Some(libc::ENODATA), "{error}");
        false
    }

    #[test]
    fn replacement_refuses_a_different_selinux_label_when_relabelling_is_permitted() {
        const LABEL: &CStr = c"security.selinux";

        fn read_label(file: &fs::File) -> Option<Vec<u8>> {
            let mut bytes = vec![0; 4096];
            // SAFETY: the descriptor is live, LABEL is NUL-terminated and
            // bytes is writable for its full length.
            let len = unsafe {
                libc::fgetxattr(
                    file.as_raw_fd(),
                    LABEL.as_ptr(),
                    bytes.as_mut_ptr().cast(),
                    bytes.len(),
                )
            };
            if len < 0 {
                let error = io::Error::last_os_error();
                assert!(
                    matches!(error.raw_os_error(), Some(libc::ENODATA | libc::ENOTSUP)),
                    "{error}"
                );
                return None;
            }
            bytes.truncate(len as usize);
            Some(bytes)
        }

        let dir = Scratch::new();
        let target = dir.path("target");
        fs::write(&target, b"old").unwrap();
        let original = fs::File::open(&target).unwrap();
        let Some(original_label) = read_label(&original) else {
            eprintln!("fixture filesystem has no SELinux label");
            return;
        };
        let Some(different) = ["/bin/sh", "/dev/null"]
            .iter()
            .filter_map(|path| fs::File::open(path).ok().and_then(|file| read_label(&file)))
            .find(|label| *label != original_label)
        else {
            eprintln!("no alternate SELinux label is available");
            return;
        };

        let mut helper = Helper::spawn("replace", "none", &target, false);
        helper.expect(b"O");
        helper.prepare(b"new");
        let data = fs::File::open(stage_path(&target).join("data")).unwrap();
        // SAFETY: data is live, LABEL is NUL-terminated, and different is readable.
        let result = unsafe {
            libc::fsetxattr(
                data.as_raw_fd(),
                LABEL.as_ptr(),
                different.as_ptr().cast(),
                different.len(),
                0,
            )
        };
        if result < 0 {
            let error = io::Error::last_os_error();
            assert!(
                matches!(
                    error.raw_os_error(),
                    Some(libc::EACCES | libc::EPERM | libc::EINVAL | libc::ENOTSUP)
                ),
                "{error}"
            );
            helper.send(4, b"");
            helper.expect(b"A");
            helper.finish();
            eprintln!("SELinux policy does not allow relabelling this fixture");
            return;
        }
        assert_eq!(read_label(&data), Some(different));
        helper.send(3, b"");
        helper.expect(b"Eunsupported_acl");
        helper.finish();
        assert_eq!(fs::read(&target).unwrap(), b"old");
        assert_eq!(read_label(&original), Some(original_label));
        assert_missing(&stage_path(&target));
    }

    #[test]
    fn replacement_refuses_a_destination_with_posix_access_acl() {
        let dir = Scratch::new();
        let target = dir.path("target");
        fs::write(&target, b"old").unwrap();
        if !set_acl(&target, ACCESS) {
            return;
        }
        assert!(has_acl(&target));
        let mut helper = Helper::spawn("replace", "none", &target, false);
        helper.expect(b"Eunsupported_acl");
        helper.finish();
        assert_eq!(fs::read(&target).unwrap(), b"old");
        assert!(has_acl(&target));
        assert_missing(&stage_path(&target));
    }

    #[test]
    fn refuses_a_staging_parent_with_a_posix_default_acl() {
        let dir = Scratch::new();
        let target = dir.path("target");
        fs::write(&target, b"old").unwrap();
        fs::set_permissions(&target, Permissions::from_mode(0o664)).unwrap();
        if !set_acl(&dir.0, c"system.posix_acl_default") {
            return;
        }
        let control = dir.path("control");
        fs::write(&control, b"").unwrap();
        assert!(has_acl(&control));

        let mut helper = Helper::spawn("replace", "none", &target, false);
        helper.expect(b"Eunsafe_staging");
        helper.finish();
        assert_eq!(fs::read(&target).unwrap(), b"old");
        assert!(!has_acl(&target));
        assert_missing(&stage_path(&target));
    }
}

#[test]
fn replace_installs_streamed_bytes_with_descriptor_metadata() {
    let dir = Scratch::new();
    let target = dir.path("target");
    let stage = stage_path(&target);
    let data = stage.join("data");
    fs::write(&target, b"old").unwrap();
    let owner = fs::metadata(&target).unwrap();
    if owner.uid() == 0 {
        chown(&target, Some(65534), Some(65534)).unwrap();
    } else {
        // Exercise a real fchown when this account belongs to another group.
        let groups = Command::new("id").arg("-G").output().unwrap();
        assert!(groups.status.success());
        let groups = std::str::from_utf8(&groups.stdout).unwrap();
        if let Some(gid) = groups
            .split_whitespace()
            .map(|gid| gid.parse::<u32>().unwrap())
            .find(|&gid| gid != owner.gid())
        {
            chown(&target, None, Some(gid)).unwrap();
        }
    }
    fs::set_permissions(&target, Permissions::from_mode(0o664)).unwrap();
    let original = fs::metadata(&target).unwrap();

    let mut helper = Helper::spawn("replace", "full", &target, true);
    helper.expect(b"O");
    assert_eq!(mode(&stage), 0o700);
    assert_eq!(mode(&data), 0o600);
    let stage_metadata = fs::metadata(&data).unwrap();
    let mut contents = vec![0xE9; MAX_PAYLOAD];
    helper.send(1, &contents);
    helper.prepare(b"tail");
    contents.extend(b"tail");
    assert_eq!(mode(&stage), 0o700);
    let prepared = fs::metadata(&data).unwrap();
    assert_eq!(
        (prepared.uid(), prepared.gid(), prepared.mode()),
        (original.uid(), original.gid(), original.mode())
    );
    assert_eq!(fs::read(&target).unwrap(), b"old");

    helper.send(3, b"");
    helper.expect(b"I");
    helper.finish();
    let installed = fs::metadata(&target).unwrap();
    assert_eq!(installed.ino(), stage_metadata.ino());
    assert_eq!(
        (installed.uid(), installed.gid(), installed.mode()),
        (original.uid(), original.gid(), original.mode())
    );
    assert_eq!(fs::read(&target).unwrap(), contents);
    assert_missing(&stage);
}

#[test]
fn replace_preserves_a_write_only_target_without_opening_it_for_reading() {
    let dir = Scratch::new();
    let target = dir.path("target");
    fs::write(&target, b"old").unwrap();
    fs::set_permissions(&target, Permissions::from_mode(0o200)).unwrap();

    let mut helper = Helper::spawn("replace", "none", &target, false);
    helper.expect(b"O");
    helper.prepare(b"new");
    helper.send(3, b"");
    helper.expect(b"I");
    helper.finish();
    assert_eq!(mode(&target), 0o200);
    fs::set_permissions(&target, Permissions::from_mode(0o600)).unwrap();
    assert_eq!(fs::read(&target).unwrap(), b"new");
}

#[test]
fn writable_parent_is_refused_before_staging_or_creating_a_missing_tail() {
    let dir = Scratch::new();
    for (name, mode) in [("group-write", 0o775), ("world-write", 0o777)] {
        let parent = dir.path(name);
        fs::create_dir(&parent).unwrap();
        fs::set_permissions(&parent, Permissions::from_mode(mode)).unwrap();
        let direct = parent.join("direct");
        let tail = parent.join("missing");

        for target in [&direct, &tail.join("target")] {
            let mut helper = Helper::spawn("create", "none", target, false);
            helper.expect(b"Eunsafe_staging");
            helper.finish();
            assert_missing(&stage_path(target));
        }
        assert_missing(&direct);
        assert_missing(&tail);
    }
}

#[test]
fn existing_shared_ancestor_does_not_disqualify_a_protected_parent() {
    let dir = Scratch::new();
    let shared = dir.path("shared");
    fs::create_dir(&shared).unwrap();
    fs::set_permissions(&shared, Permissions::from_mode(0o777)).unwrap();
    let parent = shared.join("protected");
    fs::create_dir(&parent).unwrap();
    fs::set_permissions(&parent, Permissions::from_mode(0o750)).unwrap();
    let target = parent.join("nested/target");

    let mut helper = Helper::spawn("create", "none", &target, false);
    helper.expect(b"O");
    helper.prepare(b"new");
    helper.send(3, b"");
    helper.expect(b"I");
    helper.finish();
    assert_eq!(fs::read(&target).unwrap(), b"new");
    assert_missing(&stage_path(&target));
}

#[test]
fn absent_targets_get_a_private_file_only_on_commit() {
    for policy in ["create", "replace"] {
        let dir = Scratch::new();
        let target = dir.path("one/two/target");
        let stage = stage_path(&target);
        let mut helper = Helper::spawn(policy, "data", &target, false);
        helper.expect(b"O");
        assert_missing(&target);
        helper.prepare(b"new");
        assert_missing(&target);
        assert_eq!(mode(&stage), 0o700);
        assert_eq!(mode(&stage.join("data")), 0o600);
        helper.send(3, b"");
        helper.expect(b"I");
        helper.finish();
        let installed = fs::metadata(&target).unwrap();
        assert_eq!((installed.mode() & 0o7777, installed.nlink()), (0o600, 1));
        assert_eq!(fs::read(&target).unwrap(), b"new");
        assert_missing(&stage);
    }
}

#[test]
fn open_does_not_take_over_an_existing_stage() {
    let dir = Scratch::new();
    let target = dir.path("target");
    let stage = stage_path(&target);
    fs::write(&stage, b"existing stage").unwrap();
    fs::set_permissions(&stage, Permissions::from_mode(0o644)).unwrap();
    let mut helper = Helper::spawn("create", "none", &target, false);
    helper.expect(b"Eeexist");
    helper.finish();
    assert_eq!(fs::read(&stage).unwrap(), b"existing stage");
    assert_eq!(mode(&stage), 0o644);
    assert_missing(&target);
}

#[test]
fn open_refuses_a_staging_directory_that_aliases_the_target_before_mkdir() {
    let dir = Scratch::new();
    let name = "case-probe";
    fs::create_dir(dir.path(name)).unwrap();
    let target_basename = if dir.path("CASE-PROBE").exists() {
        "CASE-PROBE"
    } else {
        name
    };
    let parent = dir.path("missing");
    let target = parent.join(target_basename);
    let mut helper = Helper::spawn_with_stage("create", "none", &target, name, false);
    helper.expect(b"Ewrite_target_changed");
    helper.finish();
    assert_missing(&parent);
}

#[test]
fn absent_targets_are_not_overwritten_if_they_appear_after_prepare() {
    for (policy, reason) in [
        ("create", &b"Eeexist"[..]),
        ("replace", &b"Ewrite_target_changed"[..]),
    ] {
        let dir = Scratch::new();
        let target = dir.path("target");
        let mut helper = Helper::spawn(policy, "none", &target, false);
        helper.expect(b"O");
        helper.prepare(b"proposed");
        fs::write(&target, b"external").unwrap();
        helper.send(3, b"");
        helper.expect(reason);
        helper.finish();
        assert_eq!(fs::read(&target).unwrap(), b"external");
        assert_missing(&stage_path(&target));
    }
}

#[test]
fn installed_link_reports_cleanup_failure_without_removing_foreign_entries() {
    let dir = Scratch::new();
    let target = dir.path("target");
    let stage = stage_path(&target);
    let foreign = stage.join("foreign");
    let mut helper = Helper::spawn("create", "none", &target, false);
    helper.expect(b"O");
    helper.prepare(b"new");
    fs::write(&foreign, b"not owned by the transaction").unwrap();
    helper.send(3, b"");
    helper.expect(b"W");
    helper.finish();
    assert_eq!(fs::read(&target).unwrap(), b"new");
    assert_eq!(fs::read(&foreign).unwrap(), b"not owned by the transaction");
    assert_missing(&stage.join("data"));
}

#[test]
fn an_install_syscall_error_reports_an_unconfirmed_outcome() {
    let dir = Scratch::new();
    if fs::metadata(&dir.0).unwrap().uid() == 0 {
        return; // Root can install even after the owner-write bit is removed.
    }
    let parent = dir.path("parent");
    fs::create_dir(&parent).unwrap();
    let target = parent.join("target");
    fs::write(&target, b"old").unwrap();
    let mut helper = Helper::spawn("replace", "none", &target, false);
    helper.expect(b"O");
    helper.prepare(b"new");

    fs::set_permissions(&parent, Permissions::from_mode(0o500)).unwrap();
    helper.send(3, b"");
    let reply = helper.reply();
    fs::set_permissions(&parent, Permissions::from_mode(0o700)).unwrap();
    assert_eq!(reply, b"U");
    helper.finish();
    assert_eq!(fs::read(&target).unwrap(), b"old");
}

#[test]
fn abort_and_eof_remove_only_the_owned_stage_without_installing() {
    let dir = Scratch::new();
    let target = dir.path("target");
    let stage = stage_path(&target);
    fs::write(&target, b"old").unwrap();

    let mut helper = Helper::spawn("replace", "none", &target, false);
    helper.expect(b"O");
    helper.send(1, b"partial");
    helper.send(4, b"");
    helper.expect(b"A");
    helper.finish();
    assert_missing(&stage);

    let mut helper = Helper::spawn("replace", "none", &target, false);
    helper.expect(b"O");
    helper.prepare(b"prepared");
    helper.finish();
    assert_missing(&stage);
    assert_eq!(fs::read(&target).unwrap(), b"old");
}

#[test]
fn commit_refuses_same_inode_and_same_length_staged_bytes_changed_after_prepare() {
    let dir = Scratch::new();
    let target = dir.path("target");
    fs::write(&target, b"original").unwrap();
    let stage = stage_path(&target);
    let data = stage.join("data");
    let mut helper = Helper::spawn("replace", "none", &target, false);
    helper.expect(b"O");
    helper.prepare(b"wanted");
    assert_eq!(fs::read(&data).unwrap(), b"wanted");

    let baseline = fs::metadata(&data).unwrap();
    let mut external = fs::OpenOptions::new().write(true).open(&data).unwrap();
    external.write_all(b"forged").unwrap();
    assert_eq!(fs::read(&data).unwrap(), b"forged");
    let edited = external.metadata().unwrap();
    assert_eq!(
        (edited.ino(), edited.len()),
        (baseline.ino(), baseline.len())
    );

    helper.send(3, b"");
    helper.expect(b"Ewrite_target_changed");
    helper.finish();
    assert_eq!(fs::read(&target).unwrap(), b"original");
    assert_missing(&stage);
}

#[test]
fn prepare_refuses_substituted_data_without_applying_final_metadata() {
    let dir = Scratch::new();
    let target = dir.path("target");
    let stage = stage_path(&target).join("data");
    let owned = dir.path("moved-data");
    let victim = dir.path("victim");
    fs::write(&target, b"old").unwrap();
    fs::set_permissions(&target, Permissions::from_mode(0o751)).unwrap();
    fs::write(&victim, b"external").unwrap();
    fs::set_permissions(&victim, Permissions::from_mode(0o640)).unwrap();

    let mut helper = Helper::spawn("replace", "none", &target, false);
    helper.expect(b"O");
    fs::rename(&stage, &owned).unwrap();
    symlink(&victim, &stage).unwrap();
    helper.send(1, b"proposed");
    helper.send(2, b"");
    helper.expect(b"Ewrite_target_changed");
    helper.finish();
    assert_eq!(mode(&owned), 0o600);
    assert_eq!(mode(&victim), 0o640);
    assert_eq!(fs::read_link(&stage).unwrap(), victim);
    assert_eq!(fs::read(&victim).unwrap(), b"external");
    assert_eq!(fs::read(&target).unwrap(), b"old");
}

#[test]
fn abort_refuses_to_unlink_a_substituted_entry() {
    let dir = Scratch::new();
    let target = dir.path("target");
    let stage = stage_path(&target).join("data");
    let mut helper = Helper::spawn("create", "none", &target, false);
    helper.expect(b"O");
    helper.prepare(b"proposed");
    fs::remove_file(&stage).unwrap();
    fs::write(&stage, b"external").unwrap();
    helper.send(4, b"");
    helper.expect(b"Ewrite_target_changed");
    helper.finish();
    assert_eq!(fs::read(&stage).unwrap(), b"external");
    assert_missing(&target);
}

#[test]
fn commit_refuses_a_substituted_staging_directory() {
    let dir = Scratch::new();
    let target = dir.path("target");
    let stage = stage_path(&target);
    let moved = dir.path("moved-stage");
    let mut helper = Helper::spawn("create", "none", &target, false);
    helper.expect(b"O");
    helper.prepare(b"proposed");
    fs::rename(&stage, &moved).unwrap();
    fs::create_dir(&stage).unwrap();
    fs::write(stage.join("data"), b"external").unwrap();

    helper.send(3, b"");
    helper.expect(b"Ewrite_target_changed");
    helper.finish();
    assert_eq!(fs::read(stage.join("data")).unwrap(), b"external");
    assert_missing(&moved.join("data"));
    assert_missing(&target);
}

#[test]
fn commit_refuses_to_publish_from_a_stage_that_lost_private_permissions() {
    let dir = Scratch::new();
    let target = dir.path("target");
    let stage = stage_path(&target);
    fs::write(&target, b"old").unwrap();
    fs::set_permissions(&target, Permissions::from_mode(0o644)).unwrap();
    let mut helper = Helper::spawn("replace", "none", &target, false);
    helper.expect(b"O");
    helper.prepare(b"proposed");
    fs::set_permissions(&stage, Permissions::from_mode(0o755)).unwrap();

    helper.send(3, b"");
    helper.expect(b"Ewrite_target_changed");
    helper.finish();
    assert_eq!(fs::read(&target).unwrap(), b"old");
    assert_missing(&stage);
}

#[test]
fn commit_refuses_a_replaced_parent_and_cleans_in_the_pinned_parent() {
    let dir = Scratch::new();
    let parent = dir.path("parent");
    let moved = dir.path("moved-parent");
    let target = parent.join("target");
    fs::create_dir(&parent).unwrap();
    fs::write(&target, b"old").unwrap();
    let mut helper = Helper::spawn("replace", "none", &target, false);
    helper.expect(b"O");
    helper.prepare(b"proposed");

    fs::rename(&parent, &moved).unwrap();
    fs::create_dir(&parent).unwrap();
    fs::write(&target, b"external target").unwrap();
    fs::write(stage_path(&target), b"external stage").unwrap();
    helper.send(3, b"");
    helper.expect(b"Ewrite_target_changed");
    helper.finish();
    assert_eq!(fs::read(&target).unwrap(), b"external target");
    assert_eq!(fs::read(stage_path(&target)).unwrap(), b"external stage");
    assert_eq!(fs::read(moved.join("target")).unwrap(), b"old");
    assert_missing(&moved.join(stage_name(&target)));
}

#[test]
fn open_refuses_to_create_a_tail_through_a_symlink() {
    let dir = Scratch::new();
    let real = dir.path("real");
    fs::create_dir(&real).unwrap();
    symlink(&real, dir.path("redirected")).unwrap();

    let target = dir.path("redirected/missing/target");
    let mut helper = Helper::spawn("create", "none", &target, false);
    helper.expect(b"Ewrite_target_changed");
    helper.finish();
    assert_missing(&real.join("missing"));
}

#[test]
fn replace_refuses_a_same_length_in_place_edit_after_prepare() {
    use std::time::{Duration, UNIX_EPOCH};

    let dir = Scratch::new();
    let target = dir.path("target");
    fs::write(&target, b"old").unwrap();
    let mut external = fs::OpenOptions::new().write(true).open(&target).unwrap();
    external
        .set_modified(UNIX_EPOCH + Duration::from_secs(86_400))
        .unwrap();
    let mut helper = Helper::spawn("replace", "none", &target, false);
    helper.expect(b"O");
    assert_eq!(fs::read(&target).unwrap(), b"old");
    helper.prepare(b"proposed");
    assert_eq!(fs::read(&target).unwrap(), b"old");

    external.write_all(b"new").unwrap();
    helper.send(3, b"");
    helper.expect(b"Ewrite_target_changed");
    helper.finish();
    assert_eq!(fs::read(&target).unwrap(), b"new");
    assert_missing(&stage_path(&target));
}

#[test]
fn replace_refuses_a_concurrent_target_with_identical_contents() {
    let dir = Scratch::new();
    let target = dir.path("target");
    fs::write(&target, b"same bytes").unwrap();
    let mut helper = Helper::spawn("replace", "none", &target, false);
    helper.expect(b"O");
    helper.prepare(b"proposed");

    fs::remove_file(&target).unwrap();
    fs::write(&target, b"same bytes").unwrap();
    helper.send(3, b"");
    helper.expect(b"Ewrite_target_changed");
    helper.finish();
    assert_eq!(fs::read(&target).unwrap(), b"same bytes");
    assert_missing(&stage_path(&target));
}

fn recv_lock_reply(output: &mut ChildStdout) -> (u8, Vec<u8>) {
    let mut header = [0; 4];
    output.read_exact(&mut header).unwrap();
    let len = decode_length(header) as usize;
    let mut body = vec![0; len];
    output.read_exact(&mut body).unwrap();
    (body[0], body[1..].to_vec())
}

fn spawn_lock(lock_path: &Path) -> Child {
    Command::new(env!("CARGO_BIN_EXE_minga-atomic-save"))
        .arg("lock")
        .arg(lock_path)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap()
}

#[test]
fn lock_acquires_serializes_rejects_symlinks_and_releases_on_eof() {
    let scratch = Scratch::new();
    let lock_path = scratch.path("credentials.json.lock");

    let mut first = spawn_lock(&lock_path);
    let first_in = first.stdin.take().unwrap();
    let mut first_out = first.stdout.take().unwrap();
    assert_eq!(recv_lock_reply(&mut first_out), (b'L', vec![]));

    let (tx, rx) = std::sync::mpsc::channel();
    let second_path = lock_path.clone();
    let waiter = std::thread::spawn(move || {
        let mut second = spawn_lock(&second_path);
        let mut second_in = second.stdin.take().unwrap();
        let mut second_out = second.stdout.take().unwrap();
        let got = recv_lock_reply(&mut second_out);
        tx.send(got).unwrap();
        second_in.write_all(&encode_header(4, 0)).unwrap();
        second_in.flush().unwrap();
        assert_eq!(recv_lock_reply(&mut second_out), (b'R', vec![]));
        assert!(second.wait().unwrap().success());
    });

    assert!(
        rx.recv_timeout(std::time::Duration::from_millis(120))
            .is_err(),
        "second lock holder must block while first holds flock"
    );

    // Dropping stdin (EOF / abrupt caller death) releases the OS lock without unlinking.
    drop(first_in);
    assert!(first.wait().unwrap().success());
    assert!(lock_path.exists());
    assert_eq!(
        rx.recv_timeout(std::time::Duration::from_secs(5)).unwrap(),
        (b'L', vec![])
    );
    waiter.join().unwrap();

    // Symlink lock paths are rejected via O_NOFOLLOW.
    let target = scratch.path("real.lock");
    fs::write(&target, b"").unwrap();
    let link = scratch.path("link.lock");
    symlink(&target, &link).unwrap();
    let mut sym = spawn_lock(&link);
    let mut sym_out = sym.stdout.take().unwrap();
    assert_eq!(recv_lock_reply(&mut sym_out), (b'E', b"eloop".to_vec()));
    assert!(sym.wait().unwrap().success());
}

fn spawn_locked_store(mode: &str, target: &Path) -> Child {
    Command::new(env!("CARGO_BIN_EXE_minga-atomic-save"))
        .args(["locked-store", mode])
        .arg(target)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap()
}

fn read_store_stream(output: &mut ChildStdout) -> Option<Vec<u8>> {
    let mut acc = Vec::new();
    loop {
        let (tag, payload) = recv_lock_reply(output);
        match tag {
            b'M' => return None,
            1 => acc.extend_from_slice(&payload),
            2 => return Some(acc),
            other => panic!("unexpected locked-store tag: {other:?}"),
        }
    }
}

#[test]
fn locked_store_reads_publishes_and_serializes_with_nonblock_and_lock() {
    let scratch = Scratch::new();
    let target = scratch.path("credentials.json");

    // Missing file returns M and publishes new private bytes.
    let mut first = spawn_locked_store("block", &target);
    let mut first_in = first.stdin.take().unwrap();
    let mut first_out = first.stdout.take().unwrap();
    assert_eq!(read_store_stream(&mut first_out), None);
    first_in.write_all(&encode_header(1, 5)).unwrap();
    first_in.write_all(b"hello").unwrap();
    first_in.write_all(&encode_header(2, 0)).unwrap();
    first_in.flush().unwrap();
    assert_eq!(recv_lock_reply(&mut first_out), (b'I', vec![]));
    assert!(first.wait().unwrap().success());
    assert_eq!(fs::read(&target).unwrap(), b"hello");
    assert_eq!(
        fs::metadata(&target).unwrap().permissions().mode() & 0o777,
        0o600
    );

    // While `lock` holds credentials.json.lock, `locked-store nonblock` returns ebusy.
    let lock_path = scratch.path("credentials.json.lock");
    let mut lock_proc = spawn_lock(&lock_path);
    let mut lock_in = lock_proc.stdin.take().unwrap();
    let mut lock_out = lock_proc.stdout.take().unwrap();
    assert_eq!(recv_lock_reply(&mut lock_out), (b'L', vec![]));

    let mut busy = spawn_locked_store("nonblock", &target);
    let mut busy_out = busy.stdout.take().unwrap();
    assert_eq!(recv_lock_reply(&mut busy_out), (b'E', b"ebusy".to_vec()));
    assert!(busy.wait().unwrap().success());

    lock_in.write_all(&encode_header(4, 0)).unwrap();
    lock_in.flush().unwrap();
    assert_eq!(recv_lock_reply(&mut lock_out), (b'R', vec![]));
    assert!(lock_proc.wait().unwrap().success());

    // Parent symlink swap after open still reads and publishes into the pinned directory.
    let dir_a = scratch.path("dir_a");
    let dir_b = scratch.path("dir_b");
    fs::create_dir(&dir_a).unwrap();
    fs::create_dir(&dir_b).unwrap();
    fs::write(dir_a.join("oauth.json"), b"from-a").unwrap();
    fs::write(dir_b.join("oauth.json"), b"from-b").unwrap();
    let link = scratch.path("active");
    symlink(&dir_a, &link).unwrap();
    let via_link = link.join("oauth.json");

    let mut pinned = spawn_locked_store("block", &via_link);
    let mut pinned_in = pinned.stdin.take().unwrap();
    let mut pinned_out = pinned.stdout.take().unwrap();
    assert_eq!(read_store_stream(&mut pinned_out), Some(b"from-a".to_vec()));

    fs::remove_file(&link).unwrap();
    symlink(&dir_b, &link).unwrap();

    pinned_in.write_all(&encode_header(1, 9)).unwrap();
    pinned_in.write_all(b"updated-a").unwrap();
    pinned_in.write_all(&encode_header(2, 0)).unwrap();
    pinned_in.flush().unwrap();
    assert_eq!(recv_lock_reply(&mut pinned_out), (b'I', vec![]));
    assert!(pinned.wait().unwrap().success());
    assert_eq!(fs::read(dir_a.join("oauth.json")).unwrap(), b"updated-a");
    assert_eq!(fs::read(dir_b.join("oauth.json")).unwrap(), b"from-b");
}

#[cfg(target_os = "macos")]
#[test]
fn locked_store_refuses_staging_parent_with_inheritable_darwin_acl_grants() {
    let dir = Scratch::new();
    let target = dir.path("credentials.json");
    fs::write(&target, b"old").unwrap();
    if !darwin_add_acl(
        &dir.0,
        "group:everyone allow list,search,add_file,file_inherit,directory_inherit",
    ) {
        return;
    }

    let mut proc = spawn_locked_store("block", &target);
    let mut input = proc.stdin.take().unwrap();
    let mut output = proc.stdout.take().unwrap();
    assert_eq!(read_store_stream(&mut output), Some(b"old".to_vec()));
    input.write_all(&encode_header(1, 3)).unwrap();
    input.write_all(b"new").unwrap();
    input.write_all(&encode_header(2, 0)).unwrap();
    input.flush().unwrap();
    assert_eq!(
        recv_lock_reply(&mut output),
        (b'E', b"unsafe_staging".to_vec())
    );
    assert!(proc.wait().unwrap().success());
    assert_eq!(fs::read(&target).unwrap(), b"old");
}
