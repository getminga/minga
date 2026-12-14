#![forbid(unsafe_code)]

//! External harness detection, configuration inspection, setup writer, and doctor diagnostics.

use std::collections::HashSet;
use std::env;
use std::fs::{self, DirBuilder, OpenOptions};
use std::io::{self, ErrorKind, Write};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering};

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};

use crate::discovery::{
    Candidate, canonical_path, discover, lexical_clean, resolve_runtime_dir, user_home_dir,
};
use crate::sys;

/// Known harness identifiers in display order.
pub const ALL_HARNESS_IDS: &[&str] = &[
    "claude",
    "codex",
    "antigravity",
    "pi",
    "omp",
    "cursor",
    "json",
];

static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

/// Minimal file metadata needed for path/executable checks.
#[derive(Clone, Copy, Debug)]
pub struct PathStat {
    pub is_dir: bool,
    pub mode: u32,
}

/// Output of running an external harness CLI command.
#[derive(Clone, Debug)]
pub struct CmdOutput {
    pub output: Vec<u8>,
    pub error: Option<String>,
}

/// Path lookup callback (`file -> resolved path`).
pub type LookupFn = Box<dyn Fn(&str) -> Result<String, String>>;
/// String producer callback (`() -> path`).
pub type DirFn = Box<dyn Fn() -> Result<String, String>>;
/// Environment lookup callback (`key -> value`).
pub type GetenvFn = Box<dyn Fn(&str) -> String>;
/// File stat callback (`path -> PathStat`).
pub type StatFn = Box<dyn Fn(&Path) -> io::Result<PathStat>>;
/// Subprocess runner callback (`(dir, name, args) -> CmdOutput`).
pub type RunCmdFn = Box<dyn Fn(&str, &str, &[String]) -> CmdOutput>;

/// Abstracts OS/environment calls for deterministic unit testing.
pub struct Deps {
    pub lookup_path: LookupFn,
    pub user_home_dir: DirFn,
    pub get_wd: DirFn,
    pub executable: DirFn,
    pub getenv: GetenvFn,
    pub stat: StatFn,
    pub run_cmd: RunCmdFn,
    pub goos: String,
    pub euid: u32,
}

impl Default for Deps {
    fn default() -> Self {
        let goos = if cfg!(target_os = "macos") {
            "darwin".to_string()
        } else {
            env::consts::OS.to_string()
        };

        Self {
            lookup_path: Box::new(|file| {
                lookup_path_with_fallback(
                    file,
                    &|name| find_in_path(name, &|k| env::var(k).unwrap_or_default(), &real_stat),
                    &|| {
                        user_home_dir()
                            .map(|p| p.to_string_lossy().into_owned())
                            .ok_or_else(|| "HOME not set".to_string())
                    },
                    &real_stat,
                )
            }),
            user_home_dir: Box::new(|| {
                user_home_dir()
                    .map(|p| p.to_string_lossy().into_owned())
                    .ok_or_else(|| "HOME not set".to_string())
            }),
            get_wd: Box::new(|| {
                env::current_dir()
                    .map(|p| p.to_string_lossy().into_owned())
                    .map_err(|e| e.to_string())
            }),
            executable: Box::new(|| {
                env::current_exe()
                    .map(|p| p.to_string_lossy().into_owned())
                    .map_err(|e| e.to_string())
            }),
            getenv: Box::new(|key| env::var(key).unwrap_or_default()),
            stat: Box::new(real_stat),
            run_cmd: Box::new(|dir, name, args| {
                let mut cmd = Command::new(name);
                cmd.args(args);
                if !dir.is_empty() {
                    cmd.current_dir(dir);
                }
                match cmd.output() {
                    Ok(out) => {
                        let mut combined = out.stdout;
                        combined.extend_from_slice(&out.stderr);
                        let err = if out.status.success() {
                            None
                        } else {
                            Some(format!("exit status {}", out.status))
                        };
                        CmdOutput {
                            output: combined,
                            error: err,
                        }
                    }
                    Err(err) => CmdOutput {
                        output: Vec::new(),
                        error: Some(err.to_string()),
                    },
                }
            }),
            goos,
            euid: sys::current_euid(),
        }
    }
}

pub fn real_stat(path: &Path) -> io::Result<PathStat> {
    let meta = fs::metadata(path)?;
    Ok(PathStat {
        is_dir: meta.is_dir(),
        mode: meta.permissions().mode(),
    })
}

fn find_in_path(
    file: &str,
    getenv: &dyn Fn(&str) -> String,
    stat_fn: &dyn Fn(&Path) -> io::Result<PathStat>,
) -> Result<String, String> {
    if file.is_empty() {
        return Err("not found".to_string());
    }
    if file.contains('/') {
        let p = Path::new(file);
        if is_executable_file(p, stat_fn) {
            return Ok(file.to_string());
        }
        return Err("not found".to_string());
    }
    let path_var = getenv("PATH");
    for dir in env::split_paths(&path_var) {
        if dir.as_os_str().is_empty() {
            continue;
        }
        let candidate = dir.join(file);
        if is_executable_file(&candidate, stat_fn) {
            return Ok(candidate.to_string_lossy().into_owned());
        }
    }
    Err("not found".to_string())
}

/// Configures `minga-mcp setup`.
#[derive(Clone, Debug, Default)]
pub struct SetupOptions {
    pub targets: Vec<String>,
    pub scope: String,
    pub apply: bool,
    pub project_dir: String,
    pub minga_bin: String,
    pub config_path: String,
    pub explicit_scope: bool,
}

/// Configures `minga-mcp doctor`.
#[derive(Clone, Debug, Default)]
pub struct DoctorOptions {
    pub project_dir: String,
    pub runtime_dir: String,
    pub minga_bin: String,
    pub config_path: String,
}

/// Minga's `:mcp_server` configuration state.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConfigStatus {
    pub path: String,
    pub exists: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub additional_paths: Vec<String>,
    pub mcp_server: String,
    pub configured: bool,
    pub enabled: bool,
    pub source: String,
}

/// Detection, target location, registration state, and action result for one harness.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnessReport {
    pub id: String,
    pub name: String,
    pub kind: String,
    pub detected: bool,
    pub cli_available: bool,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub cli_path: String,
    pub scopes: Vec<String>,
    pub selected_scope: String,
    pub target: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub command: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub args: Vec<String>,
    pub registered: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub registered_scopes: Vec<String>,
    pub status: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub snippet: Option<Value>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub error: String,
}

/// Structured result of `minga-mcp setup`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct SetupReport {
    pub ok: bool,
    pub applied: bool,
    pub scope: String,
    pub project_dir: String,
    pub minga_bin: String,
    pub config: ConfigStatus,
    pub harnesses: Vec<HarnessReport>,
}

/// Structured result of `minga-mcp doctor`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct DoctorReport {
    pub ok: bool,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub minga_bin: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub minga_bin_error: String,
    pub config: ConfigStatus,
    pub runtime_dir: String,
    pub instances: Vec<Candidate>,
    pub harnesses: Vec<HarnessReport>,
    pub warnings: Vec<String>,
}

/// Reports whether `id` is a supported setup target.
#[must_use]
pub fn is_known_harness(id: &str) -> bool {
    ALL_HARNESS_IDS.contains(&id)
}

/// Resolves the `minga` CLI executable path across overrides, bundle layout, source checkout, and `PATH`.
pub fn resolve_minga_binary(override_bin: &str, deps: &Deps) -> Result<String, String> {
    if !override_bin.is_empty() {
        let expanded = expand_path(override_bin, deps);
        if is_executable_file(Path::new(&expanded), &*deps.stat) {
            return Ok(expanded);
        }
        return Err(format!(
            "specified --minga-bin is not an executable file: {expanded}"
        ));
    }

    let env_bin = (deps.getenv)("MINGA_BIN");
    let env_bin = env_bin.trim();
    if !env_bin.is_empty() {
        let expanded = expand_path(env_bin, deps);
        if is_executable_file(Path::new(&expanded), &*deps.stat) {
            return Ok(expanded);
        }
        return Err(format!("MINGA_BIN is not an executable file: {expanded}"));
    }

    if let Ok(exe_path) = (deps.executable)()
        && !exe_path.is_empty()
    {
        let mut candidates = executable_relative_minga_candidates(&exe_path);
        if let Ok(resolved) = fs::canonicalize(&exe_path) {
            let resolved_str = resolved.to_string_lossy().into_owned();
            if resolved_str != exe_path {
                candidates.extend(executable_relative_minga_candidates(&resolved_str));
            }
        }
        for candidate in candidates {
            if is_executable_file(&candidate, &*deps.stat) {
                return Ok(lexical_clean(&candidate).to_string_lossy().into_owned());
            }
        }
    }

    if let Ok(path_bin) = (deps.lookup_path)("minga")
        && !path_bin.is_empty()
    {
        return Ok(make_abs(&path_bin, deps));
    }

    if deps.goos == "darwin" {
        let home = (deps.user_home_dir)().unwrap_or_default();
        let mut mac_candidates = Vec::new();
        let app_path = (deps.getenv)("MINGA_APP_PATH");
        let app_path = app_path.trim();
        if !app_path.is_empty() {
            mac_candidates.push(
                PathBuf::from(expand_path(app_path, deps))
                    .join("Contents")
                    .join("Resources")
                    .join("bin")
                    .join("minga"),
            );
        }
        mac_candidates.push(PathBuf::from(
            "/Applications/Minga.app/Contents/Resources/bin/minga",
        ));
        if !home.is_empty() {
            mac_candidates.push(
                PathBuf::from(&home)
                    .join("Applications")
                    .join("Minga.app")
                    .join("Contents")
                    .join("Resources")
                    .join("bin")
                    .join("minga"),
            );
        }
        for candidate in mac_candidates {
            if is_executable_file(&candidate, &*deps.stat) {
                return Ok(lexical_clean(&candidate).to_string_lossy().into_owned());
            }
        }
    }

    Err(
        "could not locate minga executable; pass --minga-bin, set MINGA_BIN, or add minga to PATH"
            .to_string(),
    )
}

fn executable_relative_minga_candidates(exe_path: &str) -> Vec<PathBuf> {
    let clean_exe = lexical_clean(Path::new(exe_path));
    let clean_str = clean_exe.to_string_lossy();
    let Some(exe_dir) = clean_exe.parent() else {
        return Vec::new();
    };
    let mut candidates = Vec::new();

    // 1. Sibling inside Minga.app/Contents/Resources/bin/ or bin directory.
    candidates.push(exe_dir.join("minga"));

    // 2. macOS bundle release priv: .../Contents/Resources/release/lib/minga-*/priv/minga-mcp -> .../Contents/Resources/bin/minga
    let marker = "/Contents/Resources/";
    if let Some(idx) = clean_str.find(marker) {
        let resources_dir = &clean_str[..idx + marker.len() - 1];
        candidates.push(Path::new(resources_dir).join("bin").join("minga"));
    }

    // 3. Source checkout: <root>/priv/minga-mcp -> <root>/bin/minga
    if exe_dir.file_name().and_then(|n| n.to_str()) == Some("priv")
        && let Some(root) = exe_dir.parent()
    {
        candidates.push(root.join("bin").join("minga"));

        // 4. Standalone release: <prefix>/lib/minga/lib/minga-<ver>/priv/minga-mcp -> <prefix>/bin/minga or <release>/launchers/minga
        if let Some(lib_dir) = root.parent()
            && lib_dir.file_name().and_then(|n| n.to_str()) == Some("lib")
            && let Some(release_root) = lib_dir.parent()
        {
            if let Some(prefix) = release_root.parent().and_then(Path::parent) {
                candidates.push(prefix.join("bin").join("minga"));
            }
            candidates.push(release_root.join("launchers").join("minga"));
        }
    }

    candidates
}

fn is_executable_file(path: &Path, stat_fn: &dyn Fn(&Path) -> io::Result<PathStat>) -> bool {
    if path.as_os_str().is_empty() {
        return false;
    }
    match stat_fn(path) {
        Ok(info) => !info.is_dir && (info.mode & 0o111) != 0,
        Err(_) => false,
    }
}

fn expand_path(path: &str, deps: &Deps) -> String {
    let expanded = if path == "~" {
        (deps.user_home_dir)().unwrap_or_else(|_| path.to_string())
    } else if let Some(rest) = path.strip_prefix("~/") {
        match (deps.user_home_dir)() {
            Ok(home) if !home.is_empty() => {
                Path::new(&home).join(rest).to_string_lossy().into_owned()
            }
            _ => path.to_string(),
        }
    } else {
        path.to_string()
    };

    make_abs(&expanded, deps)
}

fn make_abs(path: &str, deps: &Deps) -> String {
    let p = Path::new(path);
    let abs = if p.is_absolute() {
        p.to_path_buf()
    } else if let Ok(wd) = (deps.get_wd)() {
        Path::new(&wd).join(p)
    } else {
        p.to_path_buf()
    };
    lexical_clean(&abs).to_string_lossy().into_owned()
}

/// Inspects harnesses and optionally applies Minga MCP server registration.
pub fn run_setup(opts: &SetupOptions, deps: &Deps) -> Result<SetupReport, String> {
    let minga_bin = resolve_minga_binary(&opts.minga_bin, deps)?;
    let project_dir = resolve_project_dir(&opts.project_dir, deps)?;
    let (scope, targets) = normalize_setup_scope_and_targets(opts)?;

    let home = (deps.user_home_dir)().unwrap_or_default();
    let cfg = inspect_config(&opts.config_path, &project_dir, &home, deps);

    if !opts.apply {
        let reports = targets
            .into_iter()
            .map(|id| {
                let h_scope = effective_harness_scope(&id, &scope, opts.explicit_scope);
                inspect_harness(&id, h_scope, &project_dir, &home, &minga_bin, deps)
            })
            .collect();
        return Ok(SetupReport {
            ok: true,
            applied: false,
            scope,
            project_dir,
            minga_bin,
            config: cfg,
            harnesses: reports,
        });
    }

    let explicit_targets = !opts.targets.is_empty();
    let mut reports = Vec::new();
    let mut all_ok = true;
    let mut applied_any = false;

    for id in targets {
        let h_scope = effective_harness_scope(&id, &scope, opts.explicit_scope);
        let mut rep = inspect_harness(&id, h_scope, &project_dir, &home, &minga_bin, deps);

        if !explicit_targets && !rep.detected {
            continue;
        }

        if !supports_scope(&id, h_scope) {
            if explicit_targets {
                rep.status = "failed".to_string();
                rep.error = format!(
                    "{id} does not support --scope {h_scope} (supported: {})",
                    rep.scopes.join(", ")
                );
                all_ok = false;
                reports.push(rep);
            } else {
                rep.status = "skipped".to_string();
                reports.push(rep);
            }
            continue;
        }

        applied_any = true;
        match apply_harness_registration(&id, h_scope, &project_dir, &home, &minga_bin, &rep, deps)
        {
            Ok(()) => {
                rep.status = "configured".to_string();
                rep.registered = true;
                if !rep.registered_scopes.iter().any(|s| s == h_scope) {
                    rep.registered_scopes.push(h_scope.to_string());
                }
            }
            Err(apply_err) => {
                rep.status = "failed".to_string();
                rep.error = apply_err;
                all_ok = false;
            }
        }
        reports.push(rep);
    }

    if !explicit_targets && !applied_any {
        return Err(
            "no supported harnesses detected; specify a target (claude, codex, pi, omp, cursor, or json)"
                .to_string(),
        );
    }

    Ok(SetupReport {
        ok: all_ok,
        applied: true,
        scope,
        project_dir,
        minga_bin,
        config: cfg,
        harnesses: reports,
    })
}

/// Inspects Minga MCP config, live verified instances, and external harness registrations.
pub fn run_doctor(opts: &DoctorOptions, deps: &Deps) -> Result<DoctorReport, String> {
    let project_dir = resolve_project_dir(&opts.project_dir, deps)?;
    let home = (deps.user_home_dir)().unwrap_or_default();
    let cfg = inspect_config(&opts.config_path, &project_dir, &home, deps);

    let (minga_bin, minga_bin_error) = match resolve_minga_binary(&opts.minga_bin, deps) {
        Ok(bin) => (bin, String::new()),
        Err(err) => (String::new(), err),
    };

    let runtime_dir = resolve_runtime_dir(&opts.runtime_dir, deps.euid);
    let (instances, disc_err) = match discover(Path::new(&runtime_dir), deps.euid) {
        Ok(list) => (
            list.iter()
                .map(|inst| inst.to_candidate())
                .collect::<Vec<_>>(),
            None,
        ),
        Err(err) => (Vec::new(), Some(err)),
    };

    let mut harnesses = Vec::with_capacity(ALL_HARNESS_IDS.len());
    let mut registered_count = 0usize;
    for &id in ALL_HARNESS_IDS {
        let default_scope = if id == "json" { "project" } else { "user" };
        let rep = inspect_harness(id, default_scope, &project_dir, &home, &minga_bin, deps);
        if rep.registered {
            registered_count += 1;
        }
        harnesses.push(rep);
    }

    let mut warnings = Vec::new();
    if let Some(ref err) = disc_err {
        warnings.push(format!(
            "runtime directory check failed ({runtime_dir}): {err}"
        ));
    }
    if !minga_bin_error.is_empty() {
        warnings.push(minga_bin_error.clone());
    }
    if !cfg.enabled {
        warnings.push(format!(
            "Minga :mcp_server is {}; enable it with `set :mcp_server, :read_only` (or `:sessions`) in {} or launch with --mcp-server read_only",
            cfg.mcp_server, cfg.path
        ));
    }
    if instances.is_empty() {
        warnings
            .push("No live Minga instances are currently advertising an MCP socket".to_string());
    }
    if registered_count == 0 {
        warnings.push(
            "Minga is not registered in any detected external harness; run `minga mcp setup --apply`"
                .to_string(),
        );
    }

    Ok(DoctorReport {
        ok: disc_err.is_none(),
        minga_bin,
        minga_bin_error,
        config: cfg,
        runtime_dir,
        instances,
        harnesses,
        warnings,
    })
}

fn resolve_project_dir(explicit: &str, deps: &Deps) -> Result<String, String> {
    if !explicit.is_empty() {
        let abs = expand_path(explicit, deps);
        return Ok(canonical_path(&abs).unwrap_or(abs));
    }
    let pwd =
        (deps.get_wd)().map_err(|err| format!("could not determine working directory: {err}"))?;
    Ok(canonical_path(&pwd).unwrap_or_else(|_| {
        lexical_clean(Path::new(&pwd))
            .to_string_lossy()
            .into_owned()
    }))
}

fn normalize_setup_scope_and_targets(opts: &SetupOptions) -> Result<(String, Vec<String>), String> {
    let targets: Vec<String> = if opts.targets.is_empty() {
        ALL_HARNESS_IDS.iter().map(|s| (*s).to_string()).collect()
    } else {
        let mut seen = HashSet::with_capacity(opts.targets.len());
        let mut deduped = Vec::with_capacity(opts.targets.len());
        for raw in &opts.targets {
            let id = raw.trim().to_ascii_lowercase();
            if !is_known_harness(&id) {
                return Err(format!(
                    "unknown harness {raw:?}; expected one of: {}",
                    ALL_HARNESS_IDS.join(", ")
                ));
            }
            if seen.insert(id.clone()) {
                deduped.push(id);
            }
        }
        deduped
    };

    let mut scope = opts.scope.trim().to_ascii_lowercase();
    if scope.is_empty() {
        if targets.len() == 1 && targets[0] == "json" {
            scope = "project".to_string();
        } else {
            scope = "user".to_string();
        }
    }
    if scope != "user" && scope != "project" {
        return Err(format!(
            "invalid --scope {:?}; expected user or project",
            opts.scope
        ));
    }

    Ok((scope, targets))
}

fn effective_harness_scope<'a>(
    id: &str,
    requested_scope: &'a str,
    explicit_scope: bool,
) -> &'a str {
    if !explicit_scope && id == "json" {
        return "project";
    }
    if !explicit_scope && id == "codex" {
        return "user";
    }
    requested_scope
}

fn supports_scope(id: &str, scope: &str) -> bool {
    match id {
        "codex" => scope == "user",
        "json" => scope == "project",
        _ => scope == "user" || scope == "project",
    }
}

fn inspect_harness(
    id: &str,
    scope: &str,
    project_dir: &str,
    home: &str,
    minga_bin: &str,
    deps: &Deps,
) -> HarnessReport {
    let display_bin = if minga_bin.is_empty() {
        "minga"
    } else {
        minga_bin
    };

    match id {
        "claude" => {
            let cli_path = (deps.lookup_path)("claude").unwrap_or_default();
            let user_path = if home.is_empty() {
                String::new()
            } else {
                join_str(home, &[".claude.json"])
            };
            let project_path = join_str(project_dir, &[".mcp.json"]);
            let detected = !cli_path.is_empty()
                || path_exists(&user_path, &*deps.stat)
                || (!home.is_empty() && path_exists(&join_str(home, &[".claude"]), &*deps.stat));
            let reg_scopes =
                check_registered_scopes(&user_path, &project_path, check_json_registered);
            let target = if scope == "project" {
                project_path
            } else {
                user_path
            };
            let cli_args = vec![
                "mcp".to_string(),
                "add".to_string(),
                "--scope".to_string(),
                scope.to_string(),
                "minga".to_string(),
                "--".to_string(),
                display_bin.to_string(),
                "mcp".to_string(),
            ];
            let mut full_args = vec!["claude".to_string()];
            full_args.extend(cli_args.iter().cloned());
            HarnessReport {
                id: "claude".to_string(),
                name: "Claude Code".to_string(),
                kind: "cli".to_string(),
                detected,
                cli_available: !cli_path.is_empty(),
                cli_path,
                scopes: vec!["user".to_string(), "project".to_string()],
                selected_scope: scope.to_string(),
                target,
                command: format_shell_command("claude", &cli_args),
                args: full_args,
                registered: !reg_scopes.is_empty(),
                registered_scopes: reg_scopes,
                status: "planned".to_string(),
                snippet: None,
                error: String::new(),
            }
        }

        "codex" => {
            let cli_path = (deps.lookup_path)("codex").unwrap_or_default();
            let env_codex = (deps.getenv)("CODEX_HOME");
            let codex_home = if !env_codex.trim().is_empty() {
                env_codex.trim().to_string()
            } else if !home.is_empty() {
                join_str(home, &[".codex"])
            } else {
                String::new()
            };
            let user_path = if codex_home.is_empty() {
                String::new()
            } else {
                join_str(&codex_home, &["config.toml"])
            };
            let detected = !cli_path.is_empty()
                || (!codex_home.is_empty() && path_exists(&codex_home, &*deps.stat));
            let reg_scopes = if !user_path.is_empty() && check_codex_registered(&user_path) {
                vec!["user".to_string()]
            } else {
                Vec::new()
            };
            let cli_args = vec![
                "mcp".to_string(),
                "add".to_string(),
                "minga".to_string(),
                "--".to_string(),
                display_bin.to_string(),
                "mcp".to_string(),
            ];
            let mut full_args = vec!["codex".to_string()];
            full_args.extend(cli_args.iter().cloned());
            HarnessReport {
                id: "codex".to_string(),
                name: "Codex".to_string(),
                kind: "cli".to_string(),
                detected,
                cli_available: !cli_path.is_empty(),
                cli_path,
                scopes: vec!["user".to_string()],
                selected_scope: scope.to_string(),
                target: user_path,
                command: format_shell_command("codex", &cli_args),
                args: full_args,
                registered: !reg_scopes.is_empty(),
                registered_scopes: reg_scopes,
                status: "planned".to_string(),
                snippet: None,
                error: String::new(),
            }
        }

        "pi" => {
            let cli_path = (deps.lookup_path)("pi").unwrap_or_default();
            let env_pi = (deps.getenv)("PI_CODING_AGENT_DIR");
            let pi_dir = if !env_pi.trim().is_empty() {
                env_pi.trim().to_string()
            } else if !home.is_empty() {
                join_str(home, &[".pi", "agent"])
            } else {
                String::new()
            };
            let user_path = if pi_dir.is_empty() {
                String::new()
            } else {
                join_str(&pi_dir, &["mcp.json"])
            };
            let project_pi_path = join_str(project_dir, &[".pi", "mcp.json"]);
            let project_root_path = join_str(project_dir, &[".mcp.json"]);
            let detected = !cli_path.is_empty()
                || (!pi_dir.is_empty() && path_exists(&pi_dir, &*deps.stat))
                || path_exists(&join_str(project_dir, &[".pi"]), &*deps.stat);
            let mut reg_scopes = Vec::new();
            if !user_path.is_empty() && check_json_registered(&user_path) {
                reg_scopes.push("user".to_string());
            }
            if check_json_registered(&project_pi_path) || check_json_registered(&project_root_path)
            {
                reg_scopes.push("project".to_string());
            }
            let target = if scope == "project" {
                project_pi_path
            } else {
                user_path
            };
            let cli_args = vec![
                "mcp".to_string(),
                "add".to_string(),
                "--scope".to_string(),
                scope.to_string(),
                "minga".to_string(),
                "--".to_string(),
                display_bin.to_string(),
                "mcp".to_string(),
            ];
            let mut full_args = vec!["pi".to_string()];
            full_args.extend(cli_args.iter().cloned());
            HarnessReport {
                id: "pi".to_string(),
                name: "pi".to_string(),
                kind: "cli".to_string(),
                detected,
                cli_available: !cli_path.is_empty(),
                cli_path,
                scopes: vec!["user".to_string(), "project".to_string()],
                selected_scope: scope.to_string(),
                target,
                command: format_shell_command("pi", &cli_args),
                args: full_args,
                registered: !reg_scopes.is_empty(),
                registered_scopes: reg_scopes,
                status: "planned".to_string(),
                snippet: None,
                error: String::new(),
            }
        }

        "omp" => {
            let cli_path = (deps.lookup_path)("omp").unwrap_or_default();
            let (user_dir, user_path) = if home.is_empty() {
                (String::new(), String::new())
            } else {
                let ud = join_str(home, &[".omp"]);
                let up = join_str(&ud, &["agent", "mcp.json"]);
                (ud, up)
            };
            let project_path = join_str(project_dir, &[".omp", "mcp.json"]);
            let detected = !cli_path.is_empty()
                || (!user_dir.is_empty() && path_exists(&user_dir, &*deps.stat))
                || path_exists(&join_str(project_dir, &[".omp"]), &*deps.stat);
            let reg_scopes =
                check_registered_scopes(&user_path, &project_path, check_json_registered);
            let target = if scope == "project" {
                project_path
            } else {
                user_path
            };
            HarnessReport {
                id: "omp".to_string(),
                name: "omp".to_string(),
                kind: "json".to_string(),
                detected,
                cli_available: !cli_path.is_empty(),
                cli_path,
                scopes: vec!["user".to_string(), "project".to_string()],
                selected_scope: scope.to_string(),
                target,
                command: String::new(),
                args: Vec::new(),
                registered: !reg_scopes.is_empty(),
                registered_scopes: reg_scopes,
                status: "planned".to_string(),
                snippet: Some(minga_mcp_snippet(display_bin)),
                error: String::new(),
            }
        }

        "antigravity" => {
            let cli_path = (deps.lookup_path)("agy").unwrap_or_default();
            let (user_dir, user_path) = if home.is_empty() {
                (String::new(), String::new())
            } else {
                (
                    join_str(home, &[".gemini", "antigravity"]),
                    join_str(home, &[".gemini", "config", "mcp_config.json"]),
                )
            };
            let project_path = join_str(project_dir, &[".agents", "mcp_config.json"]);
            let app_installed =
                deps.goos == "darwin" && path_exists("/Applications/Antigravity.app", &*deps.stat);
            let detected = !cli_path.is_empty()
                || app_installed
                || (!user_dir.is_empty() && path_exists(&user_dir, &*deps.stat))
                || (!user_path.is_empty() && path_exists(&user_path, &*deps.stat))
                || path_exists(&project_path, &*deps.stat);
            let reg_scopes =
                check_registered_scopes(&user_path, &project_path, check_json_registered);
            let target = if scope == "project" {
                project_path
            } else {
                user_path
            };
            HarnessReport {
                id: "antigravity".to_string(),
                name: "Antigravity".to_string(),
                kind: "json".to_string(),
                detected,
                cli_available: !cli_path.is_empty(),
                cli_path,
                scopes: vec!["user".to_string(), "project".to_string()],
                selected_scope: scope.to_string(),
                target,
                command: String::new(),
                args: Vec::new(),
                registered: !reg_scopes.is_empty(),
                registered_scopes: reg_scopes,
                status: "planned".to_string(),
                snippet: Some(minga_mcp_snippet(display_bin)),
                error: String::new(),
            }
        }

        "cursor" => {
            let cli_path = (deps.lookup_path)("cursor").unwrap_or_default();
            let (user_dir, user_path) = if home.is_empty() {
                (String::new(), String::new())
            } else {
                let ud = join_str(home, &[".cursor"]);
                let up = join_str(&ud, &["mcp.json"]);
                (ud, up)
            };
            let project_path = join_str(project_dir, &[".cursor", "mcp.json"]);
            let app_installed =
                deps.goos == "darwin" && path_exists("/Applications/Cursor.app", &*deps.stat);
            let detected = !cli_path.is_empty()
                || app_installed
                || (!user_dir.is_empty() && path_exists(&user_dir, &*deps.stat))
                || path_exists(&join_str(project_dir, &[".cursor"]), &*deps.stat);
            let reg_scopes =
                check_registered_scopes(&user_path, &project_path, check_json_registered);
            let target = if scope == "project" {
                project_path
            } else {
                user_path
            };
            HarnessReport {
                id: "cursor".to_string(),
                name: "Cursor".to_string(),
                kind: "json".to_string(),
                detected,
                cli_available: !cli_path.is_empty(),
                cli_path,
                scopes: vec!["user".to_string(), "project".to_string()],
                selected_scope: scope.to_string(),
                target,
                command: String::new(),
                args: Vec::new(),
                registered: !reg_scopes.is_empty(),
                registered_scopes: reg_scopes,
                status: "planned".to_string(),
                snippet: Some(minga_mcp_snippet(display_bin)),
                error: String::new(),
            }
        }

        _ => {
            let project_path = join_str(project_dir, &[".mcp.json"]);
            let detected = path_exists(&project_path, &*deps.stat);
            let reg_scopes = if check_json_registered(&project_path) {
                vec!["project".to_string()]
            } else {
                Vec::new()
            };
            HarnessReport {
                id: "json".to_string(),
                name: "Project .mcp.json".to_string(),
                kind: "json".to_string(),
                detected,
                cli_available: false,
                cli_path: String::new(),
                scopes: vec!["project".to_string()],
                selected_scope: scope.to_string(),
                target: project_path,
                command: String::new(),
                args: Vec::new(),
                registered: !reg_scopes.is_empty(),
                registered_scopes: reg_scopes,
                status: "planned".to_string(),
                snippet: Some(minga_mcp_snippet(display_bin)),
                error: String::new(),
            }
        }
    }
}

fn join_str(base: &str, parts: &[&str]) -> String {
    let mut pb = PathBuf::from(base);
    for p in parts {
        pb.push(p);
    }
    pb.to_string_lossy().into_owned()
}

fn check_registered_scopes(
    user_path: &str,
    project_path: &str,
    check_fn: fn(&str) -> bool,
) -> Vec<String> {
    let mut out = Vec::new();
    if !user_path.is_empty() && check_fn(user_path) {
        out.push("user".to_string());
    }
    if !project_path.is_empty() && check_fn(project_path) {
        out.push("project".to_string());
    }
    out
}

fn apply_harness_registration(
    id: &str,
    scope: &str,
    project_dir: &str,
    home: &str,
    minga_bin: &str,
    rep: &HarnessReport,
    deps: &Deps,
) -> Result<(), String> {
    match id {
        "claude" | "codex" | "pi" => {
            let cli_path = (deps.lookup_path)(id)
                .ok()
                .filter(|s| !s.is_empty())
                .ok_or_else(|| format!("{id} CLI not found on PATH"))?;
            let run_dir = if scope == "project" { project_dir } else { "" };
            let cli_args = if rep.args.len() > 1 {
                &rep.args[1..]
            } else {
                &[]
            };
            let res = (deps.run_cmd)(run_dir, &cli_path, cli_args);
            if let Some(run_err) = res.error {
                let trimmed = String::from_utf8_lossy(&res.output).trim().to_string();
                if !trimmed.is_empty() {
                    return Err(format!("{id} failed ({run_err}): {trimmed}"));
                }
                return Err(format!("{id} failed: {run_err}"));
            }
            Ok(())
        }

        "antigravity" | "omp" | "cursor" | "json" => {
            if rep.target.is_empty() {
                return Err(format!("cannot resolve target path for {id}"));
            }
            let mut dir_mode = 0o755;
            if scope == "user" && !home.is_empty() {
                let home_prefix = if home.ends_with('/') {
                    home.to_string()
                } else {
                    format!("{home}/")
                };
                if rep.target.starts_with(&home_prefix) {
                    dir_mode = 0o700;
                }
            }
            apply_json_merge(&rep.target, minga_bin, dir_mode)
        }

        _ => Err(format!("unsupported harness {id:?}")),
    }
}

fn minga_mcp_snippet(minga_bin: &str) -> Value {
    json!({
        "mcpServers": {
            "minga": {
                "command": minga_bin,
                "args": ["mcp"],
            }
        }
    })
}

/// Atomically updates ONLY `mcpServers.minga` in a JSON MCP config file,
/// preserving all unrelated top-level keys and existing servers, and rejecting malformed JSON.
pub fn apply_json_merge(path: &str, minga_bin: &str, dir_mode: u32) -> Result<(), String> {
    let mut target_path = lexical_clean(Path::new(path));
    if let Ok(meta) = fs::symlink_metadata(&target_path)
        && meta.file_type().is_symlink()
        && let Ok(resolved) = fs::canonicalize(&target_path)
    {
        target_path = resolved;
    }

    let target_display = target_path.to_string_lossy().into_owned();
    let mut perm = 0o600u32;
    let mut root: Map<String, Value>;

    match fs::metadata(&target_path) {
        Ok(meta) => {
            if meta.is_dir() {
                return Err(format!("target path is a directory: {target_display}"));
            }
            perm = meta.permissions().mode() & 0o777;
            let raw = fs::read(&target_path)
                .map_err(|err| format!("could not read {target_display}: {err}"))?;
            let is_blank = raw.iter().all(|b| b.is_ascii_whitespace());
            if is_blank {
                root = Map::new();
            } else {
                let parsed: Value = serde_json::from_slice(&raw)
                    .map_err(|err| format!("malformed JSON in {target_display}: {err}"))?;
                match parsed {
                    Value::Object(map) => root = map,
                    _ => {
                        return Err(format!(
                            "malformed JSON in {target_display}: expected a JSON object"
                        ));
                    }
                }
            }
        }
        Err(err) if err.kind() == ErrorKind::NotFound => {
            if let Some(parent) = target_path.parent() {
                DirBuilder::new()
                    .recursive(true)
                    .mode(dir_mode)
                    .create(parent)
                    .map_err(|mk_err| {
                        format!("could not create parent directory for {target_display}: {mk_err}")
                    })?;
            }
            root = Map::new();
        }
        Err(err) => {
            return Err(format!("could not stat {target_display}: {err}"));
        }
    }

    let mut servers = match root.get("mcpServers") {
        None | Some(Value::Null) => Map::new(),
        Some(Value::Object(map)) => map.clone(),
        Some(_) => {
            return Err(format!(
                "malformed JSON in {target_display}: mcpServers must be a JSON object"
            ));
        }
    };

    servers.insert(
        "minga".to_string(),
        json!({
            "command": minga_bin,
            "args": ["mcp"],
        }),
    );
    root.insert("mcpServers".to_string(), Value::Object(servers));

    let mut encoded = serde_json::to_string_pretty(&Value::Object(root))
        .map_err(|err| format!("could not encode JSON for {target_display}: {err}"))?;
    encoded.push('\n');

    let parent_dir = target_path.parent().unwrap_or_else(|| Path::new("."));
    let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp_path = parent_dir.join(format!(".minga-mcp-{}-{seq}.tmp", std::process::id()));

    let write_res = (|| -> io::Result<()> {
        let mut tmp_file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(perm)
            .open(&tmp_path)?;
        fs::set_permissions(&tmp_path, fs::Permissions::from_mode(perm))?;
        tmp_file.write_all(encoded.as_bytes())?;
        tmp_file.sync_all()?;
        drop(tmp_file);
        fs::rename(&tmp_path, &target_path)?;
        Ok(())
    })();

    if let Err(err) = write_res {
        let _ = fs::remove_file(&tmp_path);
        return Err(format!("could not write {target_display}: {err}"));
    }

    Ok(())
}

/// Returns whether `path` is a valid JSON MCP config containing a non-null `mcpServers.minga` entry.
#[must_use]
pub fn check_json_registered(path: &str) -> bool {
    let Ok(raw) = fs::read(path) else {
        return false;
    };
    let Ok(Value::Object(root)) = serde_json::from_slice::<Value>(&raw) else {
        return false;
    };
    let Some(Value::Object(servers)) = root.get("mcpServers") else {
        return false;
    };
    matches!(servers.get("minga"), Some(val) if !val.is_null())
}

fn check_codex_registered(path: &str) -> bool {
    let Ok(raw) = fs::read_to_string(path) else {
        return false;
    };
    raw.lines().any(is_codex_minga_section)
}

fn is_codex_minga_section(line: &str) -> bool {
    let s = line.trim_start();
    let Some(s) = s.strip_prefix('[') else {
        return false;
    };
    let s = s.trim_start();
    let Some(s) = s.strip_prefix("mcp_servers.") else {
        return false;
    };
    let after_key = if let Some(rest) = s.strip_prefix("minga") {
        rest
    } else if let Some(rest) = s.strip_prefix("\"minga\"") {
        rest
    } else if let Some(rest) = s.strip_prefix("'minga'") {
        rest
    } else {
        return false;
    };
    after_key.trim_start().starts_with(']')
}

/// Reads Minga's config files (never booting BEAM) to report `:mcp_server` mode.
#[must_use]
pub fn inspect_config(
    explicit_path: &str,
    project_dir: &str,
    home: &str,
    deps: &Deps,
) -> ConfigStatus {
    let mut files_to_check: Vec<(String, String)> = Vec::new();
    let primary_path: String;

    if !explicit_path.is_empty() {
        primary_path = expand_path(explicit_path, deps);
        let source = Path::new(&primary_path)
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("config.exs")
            .to_string();
        files_to_check.push((primary_path.clone(), source));
    } else {
        let config_dir = resolve_minga_config_dir(home, deps);
        primary_path = join_str(&config_dir, &["config.exs"]);
        files_to_check.push((primary_path.clone(), "config.exs".to_string()));
        if !project_dir.is_empty() {
            files_to_check.push((
                join_str(project_dir, &[".minga.exs"]),
                ".minga.exs".to_string(),
            ));
        }
        files_to_check.push((
            join_str(&config_dir, &["gui_settings.exs"]),
            "gui_settings.exs".to_string(),
        ));
    }

    let mut status = ConfigStatus {
        path: primary_path.clone(),
        exists: path_exists(&primary_path, &*deps.stat),
        additional_paths: Vec::new(),
        mcp_server: "off".to_string(),
        configured: false,
        enabled: false,
        source: "default".to_string(),
    };

    for (idx, (path, source)) in files_to_check.into_iter().enumerate() {
        if idx > 0 && path_exists(&path, &*deps.stat) {
            status.additional_paths.push(path.clone());
        }
        if let Some(mode) = scan_elixir_config_for_mcp_server(&path) {
            status.mcp_server = mode.clone();
            status.configured = true;
            status.enabled = mode != "off";
            status.source = source;
        }
    }

    status
}

fn resolve_minga_config_dir(home: &str, deps: &Deps) -> String {
    let xdg = (deps.getenv)("XDG_CONFIG_HOME");
    let xdg = xdg.trim();
    if !xdg.is_empty() {
        return join_str(&expand_path(xdg, deps), &["minga"]);
    }
    if home.is_empty() {
        return ".config/minga".to_string();
    }
    join_str(home, &[".config", "minga"])
}

fn scan_elixir_config_for_mcp_server(path: &str) -> Option<String> {
    let raw = fs::read_to_string(path).ok()?;
    let mut mode: Option<String> = None;
    for raw_line in raw.lines() {
        let line = match raw_line.find('#') {
            Some(idx) => &raw_line[..idx],
            None => raw_line,
        };
        if let Some(found_mode) = match_elixir_mcp_server(line) {
            mode = Some(found_mode.to_string());
        }
    }
    mode
}

fn match_elixir_mcp_server(line: &str) -> Option<&'static str> {
    let mut s = line.trim_start();
    for prefix in ["Minga.Config.Options.", "Minga.Config.", "Options."] {
        if let Some(rest) = s.strip_prefix(prefix) {
            s = rest;
            break;
        }
    }
    let s = s.strip_prefix("set")?;
    let s = s.trim_start();
    let s = s.strip_prefix('(').unwrap_or(s);
    let s = s.trim_start();
    let s = s.strip_prefix(":mcp_server")?;
    let s = s.trim_start();
    let s = s.strip_prefix(',')?;
    let s = s.trim_start();
    let s = s.strip_prefix(':')?;

    for candidate in ["off", "read_only", "sessions"] {
        if let Some(rest) = s.strip_prefix(candidate) {
            let boundary = rest
                .as_bytes()
                .first()
                .is_none_or(|b| !(b.is_ascii_alphanumeric() || *b == b'_'));
            if boundary {
                return Some(candidate);
            }
        }
    }
    None
}

fn path_exists(path: &str, stat_fn: &dyn Fn(&Path) -> io::Result<PathStat>) -> bool {
    !path.is_empty() && stat_fn(Path::new(path)).is_ok()
}

fn format_shell_command(bin: &str, args: &[String]) -> String {
    let mut parts = Vec::with_capacity(args.len() + 1);
    parts.push(shell_quote(bin));
    for arg in args {
        parts.push(shell_quote(arg));
    }
    parts.join(" ")
}

fn shell_quote(s: &str) -> String {
    if s.is_empty() {
        return "''".to_string();
    }
    if !s.contains([
        ' ', '\t', '\n', '\'', '"', '\\', '$', '`', '!', '*', '?', '(', ')', '[', ']', '{', '}',
        '<', '>', '|', ';', '&',
    ]) {
        return s.to_string();
    }
    let escaped = s.replace('\'', "'\\''");
    format!("'{escaped}'")
}

/// Resolves an executable via `look_path`, falling back to standard Homebrew/Cargo/user bin directories.
pub fn lookup_path_with_fallback(
    file: &str,
    look_path: &dyn Fn(&str) -> Result<String, String>,
    user_home_dir_fn: &dyn Fn() -> Result<String, String>,
    stat_fn: &dyn Fn(&Path) -> io::Result<PathStat>,
) -> Result<String, String> {
    if let Ok(resolved) = look_path(file)
        && !resolved.is_empty()
    {
        return Ok(resolved);
    }

    if file.is_empty() || file.contains('/') {
        return Err("executable file not found in $PATH".to_string());
    }

    let mut candidates = vec![
        PathBuf::from("/opt/homebrew/bin"),
        PathBuf::from("/opt/homebrew/sbin"),
        PathBuf::from("/usr/local/bin"),
    ];

    if let Ok(home) = user_home_dir_fn()
        && !home.is_empty()
    {
        let h = Path::new(&home);
        candidates.extend([
            h.join(".local").join("bin"),
            h.join(".bun").join("bin"),
            h.join(".cargo").join("bin"),
            h.join(".asdf").join("shims"),
            h.join(".mise").join("shims"),
            h.join(".volta").join("bin"),
            h.join(".npm-global").join("bin"),
            h.join(".yarn").join("bin"),
            h.join("bin"),
            h.join("go").join("bin"),
        ]);
    }

    for dir in candidates {
        let candidate = dir.join(file);
        if let Ok(info) = stat_fn(&candidate)
            && !info.is_dir
            && (info.mode & 0o111) != 0
        {
            return Ok(candidate.to_string_lossy().into_owned());
        }
    }

    Err("executable file not found in $PATH".to_string())
}
