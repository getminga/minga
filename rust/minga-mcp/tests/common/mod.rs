#![forbid(unsafe_code)]
#![allow(dead_code)]

use std::env;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::UnixListener;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use minga_mcp::discovery::Descriptor;
use minga_mcp::setup::{Deps, PathStat, real_stat};

static DIR_SEQ: AtomicU64 = AtomicU64::new(0);

pub struct TempDir {
    path: PathBuf,
}

impl TempDir {
    pub fn new(prefix: &str) -> Self {
        let base = env::temp_dir();
        Self::in_dir(&base, prefix)
    }

    pub fn in_tmp(prefix: &str) -> Self {
        Self::in_dir(Path::new("/tmp"), prefix)
    }

    fn in_dir(base: &Path, prefix: &str) -> Self {
        let seq = DIR_SEQ.fetch_add(1, Ordering::Relaxed);
        let path = base.join(format!("{prefix}-{}-{seq}", std::process::id()));
        fs::create_dir_all(&path).expect("create temp dir");
        Self { path }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

pub fn make_short_socket_path(runtime_dir: &Path, name: &str) -> (PathBuf, Option<TempDir>) {
    let candidate = runtime_dir.join(format!("{name}.sock"));
    if candidate.to_string_lossy().len() <= 95 {
        return (candidate, None);
    }
    let short = TempDir::in_tmp("mmcp-s");
    fs::set_permissions(short.path(), fs::Permissions::from_mode(0o700)).expect("chmod short dir");
    let sock = short.path().join(format!("{name}.sock"));
    (sock, Some(short))
}

pub fn write_descriptor_file(path: &Path, desc: &Descriptor, mode: u32) {
    let raw = serde_json::to_vec(desc).expect("marshal descriptor");
    fs::write(path, raw).expect("write descriptor");
    fs::set_permissions(path, fs::Permissions::from_mode(mode)).expect("chmod descriptor");
}

pub fn make_executable(path: &Path) -> String {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).expect("mkdir parent");
    }
    fs::write(path, b"#!/bin/sh\nexit 0\n").expect("write executable");
    fs::set_permissions(path, fs::Permissions::from_mode(0o755)).expect("chmod executable");
    path.to_string_lossy().into_owned()
}

pub fn bind_unix_listener(path: &Path) -> UnixListener {
    let ln = UnixListener::bind(path).expect("bind unix socket");
    fs::set_permissions(path, fs::Permissions::from_mode(0o600)).expect("chmod socket");
    ln
}

pub fn base_test_deps(home: &Path, project: &Path) -> Deps {
    let home_str = home.to_string_lossy().into_owned();
    let project_str = project.to_string_lossy().into_owned();
    Deps {
        lookup_path: Box::new(|_| Err("not found".to_string())),
        user_home_dir: Box::new(move || Ok(home_str.clone())),
        get_wd: Box::new(move || Ok(project_str.clone())),
        executable: Box::new(|| Ok("/nonexistent/minga-mcp".to_string())),
        getenv: Box::new(|_| String::new()),
        stat: Box::new(|p| -> std::io::Result<PathStat> { real_stat(p) }),
        run_cmd: Box::new(|_, _, _| minga_mcp::setup::CmdOutput {
            output: Vec::new(),
            error: Some("unexpected RunCmd".to_string()),
        }),
        goos: "linux".to_string(),
        euid: minga_mcp::sys::current_euid(),
    }
}
