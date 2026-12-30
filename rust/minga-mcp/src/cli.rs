#![forbid(unsafe_code)]

//! CLI argument parsing, subcommands (`setup`, `doctor`), and report formatting for `minga-mcp`.

use std::env;
use std::io::{Read, Write};

use serde::Serialize;
use serde_json::json;

use crate::discovery::SelectOptions;
use crate::server::{Options, Server, VERSION};
use crate::setup::{
    Deps, DoctorOptions, DoctorReport, HarnessReport, SetupOptions, SetupReport,
    run_doctor as do_doctor, run_setup as do_setup,
};
use crate::sys;

/// Executes the `minga-mcp` CLI with the given arguments and I/O streams.
pub fn run(
    args: &[String],
    input: impl Read,
    out: &mut (dyn Write + Send),
    err_out: &mut dyn Write,
) -> i32 {
    if let Some(first) = args.first() {
        match first.as_str() {
            "setup" => return run_setup(&args[1..], out, err_out, &Deps::default()),
            "doctor" => return run_doctor(&args[1..], out, err_out, &Deps::default()),
            _ => {}
        }
    }

    let mut instance_id = String::new();
    let mut descriptor_path = String::new();
    let mut project_path = String::new();
    let mut runtime_dir = String::new();
    let mut strict = false;
    let mut show_version = false;
    let mut show_help = false;
    let mut positional: Vec<String> = Vec::new();

    let mut i = 0usize;
    while i < args.len() {
        let arg = &args[i];
        if arg == "--" {
            positional.extend(args[i + 1..].iter().cloned());
            break;
        }
        if !arg.starts_with('-') || arg == "-" {
            positional.extend(args[i..].iter().cloned());
            break;
        }

        let stripped = arg
            .strip_prefix("--")
            .or_else(|| arg.strip_prefix('-'))
            .unwrap_or(arg);
        let (name, inline_val) = match stripped.split_once('=') {
            Some((k, v)) => (k, Some(v)),
            None => (stripped, None),
        };

        match name {
            "instance" | "descriptor" | "project" | "runtime-dir" => {
                let val = if let Some(v) = inline_val {
                    v.to_string()
                } else {
                    if i + 1 >= args.len() {
                        let _ = writeln!(err_out, "flag needs an argument: -{name}");
                        print_usage(err_out);
                        return 2;
                    }
                    i += 1;
                    args[i].clone()
                };
                match name {
                    "instance" => instance_id = val,
                    "descriptor" => descriptor_path = val,
                    "project" => project_path = val,
                    "runtime-dir" => runtime_dir = val,
                    _ => {}
                }
            }
            "strict" => match parse_bool_flag(inline_val) {
                Ok(b) => strict = b,
                Err(msg) => {
                    let _ = writeln!(err_out, "invalid boolean value for -{name}: {msg}");
                    print_usage(err_out);
                    return 2;
                }
            },
            "version" | "v" => match parse_bool_flag(inline_val) {
                Ok(b) => show_version = b,
                Err(msg) => {
                    let _ = writeln!(err_out, "invalid boolean value for -{name}: {msg}");
                    print_usage(err_out);
                    return 2;
                }
            },
            "help" | "h" => match parse_bool_flag(inline_val) {
                Ok(b) => show_help = b,
                Err(msg) => {
                    let _ = writeln!(err_out, "invalid boolean value for -{name}: {msg}");
                    print_usage(err_out);
                    return 2;
                }
            },
            _ => {
                let _ = writeln!(err_out, "flag provided but not defined: -{name}");
                print_usage(err_out);
                return 2;
            }
        }
        i += 1;
    }

    if show_help {
        print_usage(out);
        return 0;
    }
    if show_version {
        let _ = writeln!(out, "minga-mcp {VERSION}");
        return 0;
    }
    if let Some(first_pos) = positional.first() {
        let _ = writeln!(err_out, "minga-mcp: unexpected argument {first_pos:?}");
        print_usage(err_out);
        return 2;
    }

    let pwd = env::current_dir()
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or_default();
    let euid = sys::current_euid();

    let srv = Server::new(
        Options {
            select: SelectOptions {
                instance_id,
                descriptor_path,
                project_path,
                runtime_dir,
                working_dir: pwd,
            },
            strict,
        },
        euid,
    );

    if let Err(sel_err) = srv.init() {
        let payload = json!({
            "ok": false,
            "code": sel_err.code,
            "message": sel_err.message,
            "runtime_dir": sel_err.runtime_dir,
            "candidates": sel_err.candidates,
        });
        if let Ok(encoded) = serde_json::to_string(&payload) {
            let _ = writeln!(err_out, "{encoded}");
        } else {
            let _ = writeln!(err_out, "minga-mcp: {sel_err}");
        }
        return 1;
    }

    sys::install_signal_handlers();

    let result = srv.serve(input, out);
    srv.close();

    if let Err(err) = result {
        let _ = writeln!(err_out, "minga-mcp: stdio error: {err}");
        return 1;
    }
    0
}

fn parse_bool_flag(inline_val: Option<&str>) -> Result<bool, &'static str> {
    match inline_val {
        None => Ok(true),
        Some("1" | "t" | "T" | "true" | "TRUE" | "True") => Ok(true),
        Some("0" | "f" | "F" | "false" | "FALSE" | "False") => Ok(false),
        Some(_) => Err("invalid syntax"),
    }
}

/// Runs the `minga-mcp setup` subcommand.
pub fn run_setup(
    args: &[String],
    out: &mut dyn Write,
    err_out: &mut dyn Write,
    deps: &Deps,
) -> i32 {
    let mut scope = String::new();
    let mut apply = false;
    let mut json_out = false;
    let mut project_dir = String::new();
    let mut minga_bin = String::new();
    let mut config_path = String::new();
    let mut show_help = false;
    let mut targets: Vec<String> = Vec::new();
    let mut explicit_scope = false;

    let mut i = 0usize;
    while i < args.len() {
        let arg = &args[i];
        match arg.as_str() {
            "-h" | "--help" => show_help = true,
            "--apply" => apply = true,
            "--json" => json_out = true,
            "--scope" => {
                if i + 1 >= args.len() {
                    return emit_setup_error(
                        err_out,
                        json_out,
                        "--scope requires a value (user or project)",
                        2,
                    );
                }
                i += 1;
                scope = args[i].clone();
                explicit_scope = true;
            }
            _ if arg.starts_with("--scope=") => {
                scope = arg.strip_prefix("--scope=").unwrap_or("").to_string();
                explicit_scope = true;
            }
            "--project" => {
                if i + 1 >= args.len() {
                    return emit_setup_error(err_out, json_out, "--project requires a path", 2);
                }
                i += 1;
                project_dir = args[i].clone();
            }
            _ if arg.starts_with("--project=") => {
                project_dir = arg.strip_prefix("--project=").unwrap_or("").to_string();
            }
            "--minga-bin" => {
                if i + 1 >= args.len() {
                    return emit_setup_error(err_out, json_out, "--minga-bin requires a path", 2);
                }
                i += 1;
                minga_bin = args[i].clone();
            }
            _ if arg.starts_with("--minga-bin=") => {
                minga_bin = arg.strip_prefix("--minga-bin=").unwrap_or("").to_string();
            }
            "--config" => {
                if i + 1 >= args.len() {
                    return emit_setup_error(err_out, json_out, "--config requires a path", 2);
                }
                i += 1;
                config_path = args[i].clone();
            }
            _ if arg.starts_with("--config=") => {
                config_path = arg.strip_prefix("--config=").unwrap_or("").to_string();
            }
            _ if arg.starts_with('-') => {
                return emit_setup_error(err_out, json_out, &format!("unknown flag {arg:?}"), 2);
            }
            _ => targets.push(arg.clone()),
        }
        i += 1;
    }

    if show_help {
        print_setup_usage(out);
        return 0;
    }

    let explicit_targets = !targets.is_empty();
    let report = match do_setup(
        &SetupOptions {
            targets,
            scope,
            apply,
            project_dir,
            minga_bin,
            config_path,
            explicit_scope,
        },
        deps,
    ) {
        Ok(rep) => rep,
        Err(err) => {
            if json_out {
                let _ = write_json(out, &json!({ "ok": false, "error": err }));
            } else {
                let _ = writeln!(err_out, "minga-mcp setup: {err}");
            }
            return 1;
        }
    };

    if json_out {
        if let Err(err) = write_json(out, &report) {
            let _ = writeln!(err_out, "minga-mcp setup: {err}");
            return 1;
        }
        return i32::from(!report.ok);
    }

    print_setup_report(out, &report, explicit_targets);
    i32::from(!report.ok)
}

fn emit_setup_error(err_out: &mut dyn Write, json_out: bool, msg: &str, code: i32) -> i32 {
    if json_out {
        let _ = write_json(err_out, &json!({ "ok": false, "error": msg }));
    } else {
        let _ = writeln!(err_out, "minga-mcp setup: {msg}");
    }
    code
}

/// Runs the `minga-mcp doctor` subcommand.
pub fn run_doctor(
    args: &[String],
    out: &mut dyn Write,
    err_out: &mut dyn Write,
    deps: &Deps,
) -> i32 {
    let mut json_out = false;
    let mut project_dir = String::new();
    let mut runtime_dir = String::new();
    let mut minga_bin = String::new();
    let mut config_path = String::new();
    let mut show_help = false;
    let mut positional: Vec<String> = Vec::new();

    let mut i = 0usize;
    while i < args.len() {
        let arg = &args[i];
        if arg == "--" {
            positional.extend(args[i + 1..].iter().cloned());
            break;
        }
        if !arg.starts_with('-') || arg == "-" {
            positional.extend(args[i..].iter().cloned());
            break;
        }

        let stripped = arg
            .strip_prefix("--")
            .or_else(|| arg.strip_prefix('-'))
            .unwrap_or(arg);
        let (name, inline_val) = match stripped.split_once('=') {
            Some((k, v)) => (k, Some(v)),
            None => (stripped, None),
        };

        match name {
            "json" => match parse_bool_flag(inline_val) {
                Ok(b) => json_out = b,
                Err(msg) => {
                    let _ = writeln!(err_out, "invalid boolean value for -{name}: {msg}");
                    print_doctor_usage(err_out);
                    return 2;
                }
            },
            "project" | "runtime-dir" | "minga-bin" | "config" => {
                let val = if let Some(v) = inline_val {
                    v.to_string()
                } else {
                    if i + 1 >= args.len() {
                        let _ = writeln!(err_out, "flag needs an argument: -{name}");
                        print_doctor_usage(err_out);
                        return 2;
                    }
                    i += 1;
                    args[i].clone()
                };
                match name {
                    "project" => project_dir = val,
                    "runtime-dir" => runtime_dir = val,
                    "minga-bin" => minga_bin = val,
                    "config" => config_path = val,
                    _ => {}
                }
            }
            "help" | "h" => match parse_bool_flag(inline_val) {
                Ok(b) => show_help = b,
                Err(msg) => {
                    let _ = writeln!(err_out, "invalid boolean value for -{name}: {msg}");
                    print_doctor_usage(err_out);
                    return 2;
                }
            },
            _ => {
                let _ = writeln!(err_out, "flag provided but not defined: -{name}");
                print_doctor_usage(err_out);
                return 2;
            }
        }
        i += 1;
    }

    if show_help {
        print_doctor_usage(out);
        return 0;
    }
    if let Some(first_pos) = positional.first() {
        let _ = writeln!(
            err_out,
            "minga-mcp doctor: unexpected argument {first_pos:?}"
        );
        print_doctor_usage(err_out);
        return 2;
    }

    let report = match do_doctor(
        &DoctorOptions {
            project_dir,
            runtime_dir,
            minga_bin,
            config_path,
        },
        deps,
    ) {
        Ok(rep) => rep,
        Err(err) => {
            if json_out {
                let _ = write_json(out, &json!({ "ok": false, "error": err }));
            } else {
                let _ = writeln!(err_out, "minga-mcp doctor: {err}");
            }
            return 1;
        }
    };

    if json_out {
        if let Err(err) = write_json(out, &report) {
            let _ = writeln!(err_out, "minga-mcp doctor: {err}");
            return 1;
        }
        return i32::from(!report.ok);
    }

    print_doctor_report(out, &report);
    i32::from(!report.ok)
}

fn write_json(w: &mut dyn Write, value: &impl Serialize) -> std::io::Result<()> {
    let encoded = serde_json::to_string_pretty(value)
        .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
    writeln!(w, "{encoded}")
}

fn print_setup_report(w: &mut dyn Write, report: &SetupReport, explicit_targets: bool) {
    if !report.applied {
        let _ = writeln!(
            w,
            "Minga MCP setup (dry-run; pass --apply to write changes)"
        );
    } else {
        let _ = writeln!(w, "Minga MCP setup results");
    }
    let _ = writeln!(w, "  minga binary: {}", report.minga_bin);
    let _ = writeln!(w, "  scope:        {}", report.scope);
    let _ = writeln!(w, "  project dir:  {}\n", report.project_dir);

    let mut any_shown = false;
    for h in &report.harnesses {
        if !report.applied && !explicit_targets && !h.detected {
            continue;
        }
        any_shown = true;
        print_harness_entry(w, h, report.applied);
    }

    if !any_shown {
        let _ = writeln!(
            w,
            "No external harnesses detected automatically. Available targets:\n"
        );
        for h in &report.harnesses {
            print_harness_entry(w, h, report.applied);
        }
    }

    if !report.config.enabled {
        let _ = writeln!(
            w,
            "Note: Minga :mcp_server is currently {} ({}).",
            report.config.mcp_server, report.config.path
        );
        let _ = writeln!(
            w,
            "      Enable it with `set :mcp_server, :read_only` (or `:sessions`) in {},",
            report.config.path
        );
        let _ = writeln!(w, "      or launch Minga with `--mcp-server read_only`.");
    }
}

fn print_harness_entry(w: &mut dyn Write, h: &HarnessReport, applied: bool) {
    let status_tag = if applied {
        match h.status.as_str() {
            "configured" => "configured".to_string(),
            "failed" => "failed".to_string(),
            "skipped" => "skipped".to_string(),
            _ => "not registered".to_string(),
        }
    } else if h.registered {
        format!("registered ({})", h.registered_scopes.join(", "))
    } else if !h.detected {
        "not detected".to_string()
    } else {
        "not registered".to_string()
    };

    let _ = writeln!(w, "- {} ({}) [{}]", h.name, h.id, status_tag);
    if !h.target.is_empty() {
        let _ = writeln!(w, "  target: {}", h.target);
    }
    if !h.command.is_empty() {
        let _ = writeln!(w, "  command: {}", h.command);
    }
    if let Some(ref snippet) = h.snippet
        && let Ok(raw) = serde_json::to_string_pretty(snippet)
    {
        let indented = raw.replace('\n', "\n  ");
        let _ = writeln!(w, "  snippet:\n  {indented}");
    }
    if !h.error.is_empty() {
        let _ = writeln!(w, "  error: {}", h.error);
    }
    let _ = writeln!(w);
}

fn print_doctor_report(w: &mut dyn Write, report: &DoctorReport) {
    let _ = writeln!(w, "Minga MCP Doctor\n");

    if !report.minga_bin.is_empty() {
        let _ = writeln!(w, "[ok] minga binary: {}", report.minga_bin);
    } else {
        let _ = writeln!(w, "[warn] minga binary: {}", report.minga_bin_error);
    }

    let cfg_state = if report.config.enabled {
        "[ok]"
    } else {
        "[warn]"
    };
    let _ = writeln!(
        w,
        "{cfg_state} config :mcp_server = {} (source: {}, path: {})",
        report.config.mcp_server, report.config.source, report.config.path
    );

    let _ = writeln!(w, "\nLive instances ({}):", report.runtime_dir);
    if report.instances.is_empty() {
        let _ = writeln!(w, "  (none)");
    } else {
        for inst in &report.instances {
            let ws = match inst.workspace_root.as_deref() {
                Some(s) if !s.is_empty() => s,
                _ => "(no workspace)",
            };
            let _ = writeln!(
                w,
                "  - {} mode={} platform={} pid={} workspace={} socket={}",
                inst.core_instance_id, inst.mode, inst.platform, inst.pid, ws, inst.socket
            );
        }
    }

    let _ = writeln!(w, "\nExternal harnesses:");
    for h in &report.harnesses {
        let detected_label = if h.detected {
            "detected"
        } else {
            "not detected"
        };
        let reg_label = if h.registered {
            format!("registered ({})", h.registered_scopes.join(", "))
        } else {
            "not registered".to_string()
        };
        let label = format!("{} ({})", h.name, h.id);
        let _ = writeln!(w, "  - {label:<18} {detected_label:<14} {reg_label}");
    }

    if !report.warnings.is_empty() {
        let _ = writeln!(w, "\nNext steps:");
        for warning in &report.warnings {
            let _ = writeln!(w, "  - {warning}");
        }
    }
}

fn print_usage(w: &mut dyn Write) {
    let _ = write!(
        w,
        "\
minga-mcp - stdio MCP bridge and setup tool for Minga

Usage: minga mcp [options]
       minga mcp setup [claude|codex|antigravity|pi|omp|cursor|json ...] [options]
       minga mcp doctor [options]
       minga-mcp [options]

Bridge options:
  --instance <id>       Target a specific core_instance_id
  --descriptor <path>   Target a specific <core_instance_id>.json descriptor file
  --project <path>      Match a running instance by canonical workspace_root
  --runtime-dir <path>  Override the MCP runtime directory
  --strict              Exit nonzero with JSON candidates if target is missing or ambiguous
  -v, --version         Show version
  -h, --help            Show this help message
"
    );
}

fn print_setup_usage(w: &mut dyn Write) {
    let _ = write!(
        w,
        "\
minga-mcp setup - register Minga's MCP server in external harnesses

Usage: minga mcp setup [claude|codex|antigravity|pi|omp|cursor|json ...] [options]

Options:
  --scope <user|project>  Registration scope (default: user; project for json)
  --apply                 Apply changes (default: dry-run)
  --json                  Emit structured JSON output
  --project <path>        Project directory for project-scoped config
  --minga-bin <path>      Override resolved minga executable path
  --config <path>         Override Minga config.exs path
  -h, --help              Show this help message
"
    );
}

fn print_doctor_usage(w: &mut dyn Write) {
    let _ = write!(
        w,
        "\
minga-mcp doctor - inspect Minga MCP config, live instances, and harness registrations

Usage: minga mcp doctor [options]

Options:
  --json                  Emit structured JSON output
  --project <path>        Project directory to inspect
  --runtime-dir <path>    Override the MCP runtime directory
  --minga-bin <path>      Override resolved minga executable path
  --config <path>         Override Minga config.exs path
  -h, --help              Show this help message
"
    );
}
