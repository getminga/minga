#![forbid(unsafe_code)]

//! Runtime directory discovery, descriptor validation, socket inode pinning, and startup selection.

use std::env;
use std::fmt;
use std::fs::{self, OpenOptions};
use std::io::{ErrorKind, Read};
use std::os::unix::fs::{FileTypeExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::os::unix::net::UnixStream;
use std::path::{Component, Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::sys;

/// Maximum allowed size of a BEAM MCP descriptor file (8 KiB).
pub const MAX_DESCRIPTOR_BYTES: usize = 8192;

/// Maximum allowed length of a BEAM AF_UNIX frame (128 KiB).
pub const MAX_FRAME_BYTES: usize = 131_072;

/// BEAM AF_UNIX wire protocol version.
pub const PROTOCOL_VERSION: i64 = 1;

/// Errors returned during runtime directory, descriptor, and socket validation.
#[derive(Debug)]
pub enum DiscoveryError {
    InvalidDescriptor(String),
    InsecureRuntimeDir(String),
    SocketMissing,
    SocketDead,
    SocketInsecure(String),
    SocketIdentityChanged,
    Io(std::io::Error),
}

impl fmt::Display for DiscoveryError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidDescriptor(msg) => write!(f, "invalid descriptor: {msg}"),
            Self::InsecureRuntimeDir(msg) => write!(f, "insecure runtime directory: {msg}"),
            Self::SocketMissing => write!(f, "socket missing"),
            Self::SocketDead => write!(f, "socket refused connection"),
            Self::SocketInsecure(msg) => write!(f, "insecure socket: {msg}"),
            Self::SocketIdentityChanged => write!(f, "socket identity changed"),
            Self::Io(err) => write!(f, "{err}"),
        }
    }
}

impl std::error::Error for DiscoveryError {}

impl From<std::io::Error> for DiscoveryError {
    fn from(err: std::io::Error) -> Self {
        Self::Io(err)
    }
}

/// JSON payload published by `MingaEditor.MCP.Server`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Descriptor {
    pub version: i64,
    pub core_instance_id: String,
    pub socket: String,
    pub token: String,
    pub mode: String,
    #[serde(default)]
    pub workspace_root: Option<String>,
    pub pid: i64,
    pub platform: String,
}

/// Sanitized public view of a live Minga instance (never includes `token`).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Candidate {
    pub core_instance_id: String,
    pub mode: String,
    pub platform: String,
    pub workspace_root: Option<String>,
    pub pid: i64,
    pub descriptor: String,
    pub socket: String,
}

/// Filesystem identity `(st_dev, st_ino)` of an AF_UNIX socket.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SocketInode {
    pub dev: u64,
    pub ino: u64,
}

/// Validated, live Minga MCP endpoint ready for authentication.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DiscoveredInstance {
    pub desc: Descriptor,
    pub descriptor_path: String,
    pub canonical_workspace_root: String,
    pub socket_inode: SocketInode,
}

impl DiscoveredInstance {
    /// Returns a public `Candidate` summary without credentials.
    #[must_use]
    pub fn to_candidate(&self) -> Candidate {
        Candidate {
            core_instance_id: self.desc.core_instance_id.clone(),
            mode: self.desc.mode.clone(),
            platform: self.desc.platform.clone(),
            workspace_root: self.desc.workspace_root.clone(),
            pid: self.desc.pid,
            descriptor: self.descriptor_path.clone(),
            socket: self.desc.socket.clone(),
        }
    }
}

/// Controls startup discovery and target selection.
#[derive(Clone, Debug, Default)]
pub struct SelectOptions {
    pub instance_id: String,
    pub descriptor_path: String,
    pub project_path: String,
    pub runtime_dir: String,
    pub working_dir: String,
}

/// Structured error explaining why startup selection did not resolve to one unique instance.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct SelectionError {
    pub code: String,
    pub message: String,
    pub runtime_dir: String,
    pub candidates: Vec<Candidate>,
}

impl fmt::Display for SelectionError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {}", self.code, self.message)
    }
}

impl std::error::Error for SelectionError {}

/// Resolves the per-user MCP runtime directory matching `MingaEditor.MCP.Server.resolve_runtime_dir/2`.
#[must_use]
pub fn resolve_runtime_dir(explicit_override: &str, euid: u32) -> String {
    resolve_runtime_dir_with_env(explicit_override, euid, &|key| env::var(key).ok())
}

/// Resolves the per-user MCP runtime directory using a custom environment lookup (for deterministic tests).
pub fn resolve_runtime_dir_with_env(
    explicit_override: &str,
    euid: u32,
    getenv: &dyn Fn(&str) -> Option<String>,
) -> String {
    if !explicit_override.is_empty() {
        return clean_abs(explicit_override);
    }
    if let Some(env_dir) = non_empty_env_with(getenv, "MINGA_MCP_RUNTIME_DIR") {
        return clean_abs(&env_dir);
    }
    if let Some(profile) = non_empty_env_with(getenv, "MINGA_DEV_PROFILE") {
        return PathBuf::from(clean_abs(&profile))
            .join("run")
            .join("mcp")
            .to_string_lossy()
            .into_owned();
    }

    if cfg!(target_os = "macos") {
        let base = non_empty_env_with(getenv, "TMPDIR")
            .unwrap_or_else(|| env::temp_dir().to_string_lossy().into_owned());
        let trimmed = base.trim_end_matches('/');
        let base_path = if trimmed.is_empty() { "/" } else { trimmed };
        return PathBuf::from(base_path)
            .join("minga-mcp")
            .to_string_lossy()
            .into_owned();
    }

    if let Some(xdg) = non_empty_env_with(getenv, "XDG_RUNTIME_DIR") {
        return PathBuf::from(&xdg)
            .join("minga")
            .join("mcp")
            .to_string_lossy()
            .into_owned();
    }
    let base = non_empty_env_with(getenv, "TMPDIR")
        .unwrap_or_else(|| env::temp_dir().to_string_lossy().into_owned());
    let trimmed = base.trim_end_matches('/');
    let base_path = if trimmed.is_empty() { "/" } else { trimmed };
    PathBuf::from(base_path)
        .join(format!("minga-mcp-{euid}"))
        .to_string_lossy()
        .into_owned()
}

fn non_empty_env_with(getenv: &dyn Fn(&str) -> Option<String>, key: &str) -> Option<String> {
    getenv(key).filter(|v| !v.is_empty())
}

/// Returns the user's home directory from `$HOME` (matching Unix `os.UserHomeDir`).
#[must_use]
pub fn user_home_dir() -> Option<PathBuf> {
    env::var_os("HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
}

/// Lexically normalizes `.` and `..` components without touching the filesystem.
#[must_use]
pub fn lexical_clean(path: &Path) -> PathBuf {
    let mut is_abs = false;
    let mut parts: Vec<std::ffi::OsString> = Vec::new();

    for comp in path.components() {
        match comp {
            Component::RootDir => {
                is_abs = true;
                parts.clear();
            }
            Component::Prefix(p) => {
                parts.push(p.as_os_str().to_os_string());
            }
            Component::CurDir => {}
            Component::ParentDir => {
                if let Some(last) = parts.last()
                    && last != ".."
                {
                    parts.pop();
                } else if !is_abs {
                    parts.push(std::ffi::OsString::from(".."));
                }
            }
            Component::Normal(seg) => {
                parts.push(seg.to_os_string());
            }
        }
    }

    let mut out = PathBuf::new();
    if is_abs {
        out.push("/");
    }
    for part in parts {
        out.push(part);
    }
    if out.as_os_str().is_empty() {
        out.push(".");
    }
    out
}

/// Expands `~` / `~/...`, resolves relative paths against `cwd`, and lexically cleans the path.
#[must_use]
pub fn clean_abs(path: &str) -> String {
    let home = user_home_dir();
    let cwd = env::current_dir().ok();
    clean_abs_with_base(path, home.as_deref(), cwd.as_deref())
}

/// Pure version of `clean_abs` with explicit home and working directory.
#[must_use]
pub fn clean_abs_with_base(path: &str, home: Option<&Path>, cwd: Option<&Path>) -> String {
    let expanded = if path == "~" {
        home.map_or_else(|| PathBuf::from(path), Path::to_path_buf)
    } else if let Some(rest) = path.strip_prefix("~/") {
        home.map_or_else(|| PathBuf::from(path), |h| h.join(rest))
    } else {
        PathBuf::from(path)
    };

    let abs = if expanded.is_absolute() {
        expanded
    } else if let Some(base) = cwd {
        base.join(&expanded)
    } else {
        expanded
    };

    lexical_clean(&abs).to_string_lossy().into_owned()
}

/// Resolves symlinks and cleans a path to match `Minga.Project.Root.canonical_path/2`.
pub fn canonical_path(path: &str) -> Result<String, String> {
    if path.is_empty() {
        return Err("empty path".to_string());
    }
    fs::canonicalize(path)
        .map(|p| p.to_string_lossy().into_owned())
        .map_err(|e| e.to_string())
}

/// Verifies via `lstat` that `path` is a non-symlink directory owned by `euid` with no group/other permissions.
pub fn validate_private_dir(
    path: &Path,
    euid: u32,
    exact_mode: Option<u32>,
) -> Result<(), DiscoveryError> {
    let meta = fs::symlink_metadata(path)?;
    if !meta.file_type().is_dir() {
        return Err(DiscoveryError::InsecureRuntimeDir(format!(
            "{} is not a directory",
            path.display()
        )));
    }
    if meta.uid() != euid {
        return Err(DiscoveryError::InsecureRuntimeDir(format!(
            "{} owned by uid {}, expected {}",
            path.display(),
            meta.uid(),
            euid
        )));
    }
    let perm = meta.permissions().mode() & 0o777;
    if let Some(expected) = exact_mode {
        if perm != expected {
            return Err(DiscoveryError::InsecureRuntimeDir(format!(
                "{} mode {:04o}, expected {:04o}",
                path.display(),
                perm,
                expected
            )));
        }
    } else if (perm & 0o077) != 0 {
        return Err(DiscoveryError::InsecureRuntimeDir(format!(
            "{} has group/other permissions {:04o}",
            path.display(),
            perm
        )));
    }
    Ok(())
}

/// Opens `desc_path` with `O_NOFOLLOW | O_NONBLOCK`, checks `fstat` (`S_ISREG`, `0o600`, `euid`, `1..=8192` bytes), and parses the descriptor JSON.
pub fn validate_and_read_descriptor(
    desc_path: &Path,
    euid: u32,
    check_base_name: bool,
) -> Result<Descriptor, DiscoveryError> {
    if !desc_path.is_absolute() {
        return Err(DiscoveryError::InvalidDescriptor(
            "descriptor path must be absolute".to_string(),
        ));
    }
    let parent = desc_path.parent().ok_or_else(|| {
        DiscoveryError::InvalidDescriptor("descriptor path has no parent".to_string())
    })?;
    if let Err(err) = validate_private_dir(parent, euid, Some(0o700)) {
        return Err(DiscoveryError::InvalidDescriptor(err.to_string()));
    }

    let mut file = OpenOptions::new()
        .read(true)
        .custom_flags(sys::O_NOFOLLOW | sys::O_NONBLOCK)
        .open(desc_path)
        .map_err(|e| DiscoveryError::InvalidDescriptor(format!("open: {e}")))?;

    let meta = file
        .metadata()
        .map_err(|e| DiscoveryError::InvalidDescriptor(format!("fstat: {e}")))?;

    if !meta.file_type().is_file() {
        return Err(DiscoveryError::InvalidDescriptor(
            "not a regular file".to_string(),
        ));
    }
    let perm = meta.permissions().mode() & 0o777;
    if perm != 0o600 {
        return Err(DiscoveryError::InvalidDescriptor(format!(
            "bad mode {perm:04o}"
        )));
    }
    if meta.uid() != euid {
        return Err(DiscoveryError::InvalidDescriptor(format!(
            "bad owner uid {}",
            meta.uid()
        )));
    }
    if meta.len() == 0 || meta.len() > MAX_DESCRIPTOR_BYTES as u64 {
        return Err(DiscoveryError::InvalidDescriptor(format!(
            "invalid size {}",
            meta.len()
        )));
    }

    let mut buf = vec![0u8; MAX_DESCRIPTOR_BYTES + 1];
    let mut total = 0usize;
    while total < buf.len() {
        match file.read(&mut buf[total..]) {
            Ok(0) => break,
            Ok(n) => total += n,
            Err(e) if e.kind() == ErrorKind::Interrupted => continue,
            Err(_) => break,
        }
    }
    if total == 0 || total > MAX_DESCRIPTOR_BYTES {
        return Err(DiscoveryError::InvalidDescriptor(format!(
            "descriptor read size {total} out of bounds"
        )));
    }

    let desc: Descriptor = serde_json::from_slice(&buf[..total])
        .map_err(|e| DiscoveryError::InvalidDescriptor(format!("json: {e}")))?;
    validate_descriptor_fields(desc_path, &desc, check_base_name)?;
    Ok(desc)
}

fn validate_descriptor_fields(
    desc_path: &Path,
    desc: &Descriptor,
    check_base_name: bool,
) -> Result<(), DiscoveryError> {
    if desc.version != PROTOCOL_VERSION {
        return Err(DiscoveryError::InvalidDescriptor(format!(
            "unsupported version {}",
            desc.version
        )));
    }
    if desc.core_instance_id.is_empty() || desc.core_instance_id.contains(['/', '\\']) {
        return Err(DiscoveryError::InvalidDescriptor(
            "invalid core_instance_id".to_string(),
        ));
    }
    if check_base_name {
        let expected_name = format!("{}.json", desc.core_instance_id);
        let actual_name = desc_path.file_name().and_then(|n| n.to_str());
        if actual_name != Some(expected_name.as_str()) {
            return Err(DiscoveryError::InvalidDescriptor(
                "filename does not match core_instance_id".to_string(),
            ));
        }
    }
    if desc.socket.is_empty() || !Path::new(&desc.socket).is_absolute() {
        return Err(DiscoveryError::InvalidDescriptor(
            "socket path must be absolute".to_string(),
        ));
    }
    if desc.token.is_empty() {
        return Err(DiscoveryError::InvalidDescriptor("empty token".to_string()));
    }
    if desc.mode != "read_only" && desc.mode != "sessions" {
        return Err(DiscoveryError::InvalidDescriptor(format!(
            "unsupported mode {:?}",
            desc.mode
        )));
    }
    if desc.platform.is_empty() {
        return Err(DiscoveryError::InvalidDescriptor(
            "empty platform".to_string(),
        ));
    }
    if desc.pid <= 0 {
        return Err(DiscoveryError::InvalidDescriptor(format!(
            "invalid pid {}",
            desc.pid
        )));
    }
    if let Some(ws) = &desc.workspace_root
        && !ws.is_empty()
        && !Path::new(ws).is_absolute()
    {
        return Err(DiscoveryError::InvalidDescriptor(
            "workspace_root must be absolute".to_string(),
        ));
    }
    Ok(())
}

/// Verifies the socket parent dir and the socket `lstat` (`S_ISSOCK`, `0o600`, `euid`) and returns its `(st_dev, st_ino)`.
pub fn validate_socket(socket_path: &Path, euid: u32) -> Result<SocketInode, DiscoveryError> {
    if !socket_path.is_absolute() {
        return Err(DiscoveryError::SocketInsecure(
            "socket path must be absolute".to_string(),
        ));
    }
    let parent = socket_path
        .parent()
        .ok_or_else(|| DiscoveryError::SocketInsecure("socket path has no parent".to_string()))?;
    if let Err(err) = validate_private_dir(parent, euid, None) {
        return Err(DiscoveryError::SocketInsecure(format!(
            "socket parent: {err}"
        )));
    }

    let meta = match fs::symlink_metadata(socket_path) {
        Ok(m) => m,
        Err(e) if e.kind() == ErrorKind::NotFound => return Err(DiscoveryError::SocketMissing),
        Err(e) => return Err(DiscoveryError::SocketInsecure(format!("lstat: {e}"))),
    };

    if !meta.file_type().is_socket() {
        return Err(DiscoveryError::SocketInsecure(
            "not a unix socket".to_string(),
        ));
    }
    let perm = meta.permissions().mode() & 0o777;
    if perm != 0o600 {
        return Err(DiscoveryError::SocketInsecure(format!(
            "bad socket mode {perm:04o}"
        )));
    }
    if meta.uid() != euid {
        return Err(DiscoveryError::SocketInsecure(format!(
            "bad socket owner uid {}",
            meta.uid()
        )));
    }

    Ok(SocketInode {
        dev: meta.dev(),
        ino: meta.ino(),
    })
}

/// Validates the socket, performs a live AF_UNIX dial, verifies the inode did not change, and closes the probe connection.
pub fn probe_socket(socket_path: &Path, euid: u32) -> Result<SocketInode, DiscoveryError> {
    let inode = validate_socket(socket_path, euid)?;
    match UnixStream::connect(socket_path) {
        Ok(stream) => drop(stream),
        Err(e) if e.kind() == ErrorKind::ConnectionRefused => {
            return Err(DiscoveryError::SocketDead);
        }
        Err(e) if e.kind() == ErrorKind::NotFound => return Err(DiscoveryError::SocketMissing),
        Err(e) => return Err(DiscoveryError::Io(e)),
    }

    let inode_after = validate_socket(socket_path, euid)?;
    if inode_after != inode {
        return Err(DiscoveryError::SocketIdentityChanged);
    }
    Ok(inode)
}

/// Scans `runtime_dir` for live validated Minga MCP instances and cleans up dead descriptors owned by `euid`.
pub fn discover(runtime_dir: &Path, euid: u32) -> Result<Vec<DiscoveredInstance>, DiscoveryError> {
    match fs::symlink_metadata(runtime_dir) {
        Ok(_) => {}
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(Vec::new()),
        Err(e) => return Err(DiscoveryError::Io(e)),
    }

    validate_private_dir(runtime_dir, euid, Some(0o700))?;

    let entries = fs::read_dir(runtime_dir)?;
    let mut instances = Vec::new();

    for entry_res in entries {
        let Ok(entry) = entry_res else {
            continue;
        };
        let file_name = entry.file_name();
        let Some(name) = file_name.to_str() else {
            continue;
        };
        if !name.ends_with(".json") {
            continue;
        }
        let desc_path = runtime_dir.join(name);
        let Ok(desc) = validate_and_read_descriptor(&desc_path, euid, true) else {
            continue;
        };

        let inode = match probe_socket(Path::new(&desc.socket), euid) {
            Ok(inode) => inode,
            Err(DiscoveryError::SocketMissing) => {
                let _ = unlink_dead_descriptor(&desc_path, euid);
                continue;
            }
            Err(DiscoveryError::SocketDead) => {
                let _ = unlink_dead_socket(Path::new(&desc.socket), euid);
                let _ = unlink_dead_descriptor(&desc_path, euid);
                continue;
            }
            Err(_) => continue,
        };

        let canonical_root = canonicalize_workspace_root(desc.workspace_root.as_deref());
        instances.push(DiscoveredInstance {
            desc,
            descriptor_path: desc_path.to_string_lossy().into_owned(),
            canonical_workspace_root: canonical_root,
            socket_inode: inode,
        });
    }

    instances.sort_by(|a, b| a.desc.core_instance_id.cmp(&b.desc.core_instance_id));
    Ok(instances)
}

fn canonicalize_workspace_root(workspace_root: Option<&str>) -> String {
    match workspace_root {
        Some(ws) if !ws.is_empty() => canonical_path(ws)
            .unwrap_or_else(|_| lexical_clean(Path::new(ws)).to_string_lossy().into_owned()),
        _ => String::new(),
    }
}

fn unlink_dead_descriptor(desc_path: &Path, euid: u32) -> Result<(), DiscoveryError> {
    let meta = fs::symlink_metadata(desc_path)?;
    let perm = meta.permissions().mode() & 0o777;
    if !meta.file_type().is_file() || meta.uid() != euid || perm != 0o600 {
        return Err(DiscoveryError::InvalidDescriptor(
            "refusing to unlink non-matching descriptor".to_string(),
        ));
    }
    fs::remove_file(desc_path)?;
    Ok(())
}

fn unlink_dead_socket(socket_path: &Path, euid: u32) -> Result<(), DiscoveryError> {
    validate_socket(socket_path, euid)?;
    fs::remove_file(socket_path)?;
    Ok(())
}

/// Converts a slice of `DiscoveredInstance` into sanitized `Candidate` records.
#[must_use]
pub fn candidates_from(instances: &[DiscoveredInstance]) -> Vec<Candidate> {
    instances
        .iter()
        .map(DiscoveredInstance::to_candidate)
        .collect()
}

/// Discovers instances and selects one according to strict precedence:
/// 1. Explicit `--descriptor` or `--instance`
/// 2. Canonical `--project` or PWD match against `workspace_root` (when unique)
/// 3. Single live instance if only one exists (only when `--project` was not explicitly specified)
pub fn select_startup(
    opts: &SelectOptions,
    euid: u32,
) -> Result<(DiscoveredInstance, Vec<Candidate>), SelectionError> {
    let runtime_dir = resolve_runtime_dir(&opts.runtime_dir, euid);

    if !opts.descriptor_path.is_empty() {
        return select_explicit_descriptor(opts, &runtime_dir, euid);
    }

    let all = discover(Path::new(&runtime_dir), euid).map_err(|err| SelectionError {
        code: "discovery_failed".to_string(),
        message: err.to_string(),
        runtime_dir: runtime_dir.clone(),
        candidates: Vec::new(),
    })?;
    let all_candidates = candidates_from(&all);

    if !opts.instance_id.is_empty() {
        if let Some(inst) = all
            .into_iter()
            .find(|i| i.desc.core_instance_id == opts.instance_id)
        {
            return Ok((inst, all_candidates));
        }
        return Err(SelectionError {
            code: "instance_not_found".to_string(),
            message: format!(
                "no live Minga instance with core_instance_id {:?}",
                opts.instance_id
            ),
            runtime_dir,
            candidates: all_candidates,
        });
    }

    if !opts.project_path.is_empty() {
        let canonical_project =
            canonical_path(&opts.project_path).map_err(|err| SelectionError {
                code: "invalid_project".to_string(),
                message: format!("cannot resolve project path {:?}: {err}", opts.project_path),
                runtime_dir: runtime_dir.clone(),
                candidates: all_candidates.clone(),
            })?;
        let matches = filter_by_workspace(all, &canonical_project);
        if matches.len() == 1 {
            return Ok((matches.into_iter().next().unwrap(), all_candidates));
        }
        if matches.len() > 1 {
            let match_candidates = candidates_from(&matches);
            return Err(SelectionError {
                code: "ambiguous_instance".to_string(),
                message: format!(
                    "multiple Minga instances match project {canonical_project}; pass --instance or --descriptor"
                ),
                runtime_dir,
                candidates: match_candidates,
            });
        }
        let (code, message) = if all_candidates.is_empty() {
            (
                "no_live_instances",
                "no live Minga instances found".to_string(),
            )
        } else {
            (
                "project_not_matched",
                format!("no live Minga instance matches project {canonical_project}"),
            )
        };
        return Err(SelectionError {
            code: code.to_string(),
            message,
            runtime_dir,
            candidates: all_candidates,
        });
    }

    // Precedence 2b: PWD match when --project was not passed.
    if !opts.working_dir.is_empty()
        && let Ok(canonical_pwd) = canonical_path(&opts.working_dir)
    {
        let matches = filter_by_workspace_ref(&all, &canonical_pwd);
        if matches.len() == 1 {
            return Ok((matches[0].clone(), all_candidates));
        }
        if matches.len() > 1 {
            let match_candidates: Vec<Candidate> =
                matches.iter().map(|m| m.to_candidate()).collect();
            return Err(SelectionError {
                code: "ambiguous_instance".to_string(),
                message: format!(
                    "multiple Minga instances match working directory {canonical_pwd}; pass --instance or --descriptor"
                ),
                runtime_dir,
                candidates: match_candidates,
            });
        }
    }

    // Precedence 3: Single live instance overall.
    if all.len() == 1 {
        return Ok((all.into_iter().next().unwrap(), all_candidates));
    }
    if all.is_empty() {
        return Err(SelectionError {
            code: "no_live_instances".to_string(),
            message: "no live Minga instances found".to_string(),
            runtime_dir,
            candidates: Vec::new(),
        });
    }

    Err(SelectionError {
        code: "ambiguous_instance".to_string(),
        message: "multiple Minga instances are running and none matched uniquely; pass --instance, --descriptor, or --project".to_string(),
        runtime_dir,
        candidates: all_candidates,
    })
}

/// Validates and selects an explicit descriptor path.
pub fn select_explicit_descriptor(
    opts: &SelectOptions,
    runtime_dir: &str,
    euid: u32,
) -> Result<(DiscoveredInstance, Vec<Candidate>), SelectionError> {
    let all = discover(Path::new(runtime_dir), euid).unwrap_or_default();
    let all_candidates = candidates_from(&all);

    let desc_path_str = clean_abs(&opts.descriptor_path);
    let desc_path = Path::new(&desc_path_str);
    let desc =
        validate_and_read_descriptor(desc_path, euid, true).map_err(|err| SelectionError {
            code: "invalid_descriptor".to_string(),
            message: err.to_string(),
            runtime_dir: runtime_dir.to_string(),
            candidates: all_candidates.clone(),
        })?;

    if !opts.instance_id.is_empty() && desc.core_instance_id != opts.instance_id {
        return Err(SelectionError {
            code: "instance_mismatch".to_string(),
            message: format!(
                "descriptor core_instance_id {:?} does not match --instance {:?}",
                desc.core_instance_id, opts.instance_id
            ),
            runtime_dir: runtime_dir.to_string(),
            candidates: all_candidates,
        });
    }

    let inode = match probe_socket(Path::new(&desc.socket), euid) {
        Ok(inode) => inode,
        Err(err) => {
            match err {
                DiscoveryError::SocketMissing => {
                    let _ = unlink_dead_descriptor(desc_path, euid);
                }
                DiscoveryError::SocketDead => {
                    let _ = unlink_dead_socket(Path::new(&desc.socket), euid);
                    let _ = unlink_dead_descriptor(desc_path, euid);
                }
                _ => {}
            }
            return Err(SelectionError {
                code: "instance_unavailable".to_string(),
                message: format!("descriptor socket unavailable: {err}"),
                runtime_dir: runtime_dir.to_string(),
                candidates: all_candidates,
            });
        }
    };

    let canonical_root = canonicalize_workspace_root(desc.workspace_root.as_deref());
    let inst = DiscoveredInstance {
        desc,
        descriptor_path: desc_path_str,
        canonical_workspace_root: canonical_root,
        socket_inode: inode,
    };
    Ok((inst, all_candidates))
}

#[must_use]
pub fn filter_by_workspace(
    instances: Vec<DiscoveredInstance>,
    canonical_root: &str,
) -> Vec<DiscoveredInstance> {
    instances
        .into_iter()
        .filter(|inst| {
            !inst.canonical_workspace_root.is_empty()
                && inst.canonical_workspace_root == canonical_root
        })
        .collect()
}

fn filter_by_workspace_ref<'a>(
    instances: &'a [DiscoveredInstance],
    canonical_root: &str,
) -> Vec<&'a DiscoveredInstance> {
    instances
        .iter()
        .filter(|inst| {
            !inst.canonical_workspace_root.is_empty()
                && inst.canonical_workspace_root == canonical_root
        })
        .collect()
}
