#![forbid(unsafe_code)]

mod common;

use std::fs;
use std::io::Cursor;
use std::os::unix::fs::PermissionsExt;

use minga_mcp::cli::{run, run_doctor, run_setup};
use minga_mcp::discovery::Descriptor;
use minga_mcp::setup::{DoctorReport, SetupReport};
use serde_json::Value;

use common::{
    TempDir, base_test_deps, bind_unix_listener, make_executable, make_short_socket_path,
    write_descriptor_file,
};

#[test]
fn test_strict_exits_nonzero_with_structured_candidates() {
    let base = TempDir::new("mmcp-cli");
    let runtime_dir = base.path().join("rt");
    fs::create_dir_all(&runtime_dir).expect("mkdir runtime");
    fs::set_permissions(&runtime_dir, fs::Permissions::from_mode(0o700)).expect("chmod runtime");

    // 1. No live instances under --strict -> exits 1 with JSON on stderr.
    let mut out = Vec::new();
    let mut err_out = Vec::new();
    let args = vec![
        "--runtime-dir".to_string(),
        runtime_dir.to_string_lossy().into_owned(),
        "--strict".to_string(),
    ];
    let code = run(&args, Cursor::new(Vec::<u8>::new()), &mut out, &mut err_out);
    assert_eq!(
        code,
        1,
        "expected exit 1 with --strict and 0 instances, got {code} (stderr={})",
        String::from_utf8_lossy(&err_out)
    );
    let payload: Value = serde_json::from_slice(&err_out).expect("expected JSON on stderr");
    assert_eq!(payload["ok"], false);
    assert_eq!(payload["code"], "no_live_instances");

    // 2. Two live instances under --strict -> exits 1 with 2 candidates and no token leaked.
    let mut _guards = Vec::new();
    let mut _listeners = Vec::new();
    for id in ["cli-a", "cli-b"] {
        let (sock_path, guard) = make_short_socket_path(&runtime_dir, id);
        if let Some(g) = guard {
            _guards.push(g);
        }
        let ln = bind_unix_listener(&sock_path);
        _listeners.push(ln);

        let desc = Descriptor {
            version: 1,
            core_instance_id: id.to_string(),
            socket: sock_path.to_string_lossy().into_owned(),
            token: format!("secret-token-{id}"),
            mode: "read_only".to_string(),
            workspace_root: None,
            pid: i64::from(std::process::id()),
            platform: "headless".to_string(),
        };
        let desc_path = runtime_dir.join(format!("{id}.json"));
        write_descriptor_file(&desc_path, &desc, 0o600);
    }

    out.clear();
    err_out.clear();
    let code = run(&args, Cursor::new(Vec::<u8>::new()), &mut out, &mut err_out);
    assert_eq!(
        code, 1,
        "expected exit 1 with --strict and 2 ambiguous instances"
    );
    let err_str = String::from_utf8_lossy(&err_out);
    assert!(
        !err_str.contains("secret-token"),
        "token leaked to stderr: {err_str}"
    );
    let payload: Value = serde_json::from_slice(&err_out).expect("expected JSON on stderr");
    assert_eq!(payload["code"], "ambiguous_instance");
    assert_eq!(payload["candidates"].as_array().map(Vec::len), Some(2));
}

#[test]
fn test_help_version_and_unexpected_args() {
    let mut out = Vec::new();
    let mut err_out = Vec::new();
    let code = run(
        &["--help".to_string()],
        Cursor::new(Vec::<u8>::new()),
        &mut out,
        &mut err_out,
    );
    assert_eq!(code, 0);
    let out_str = String::from_utf8_lossy(&out);
    assert!(
        out_str.contains("--instance"),
        "help missing --instance: {out_str}"
    );

    out.clear();
    err_out.clear();
    let code = run(
        &["--version".to_string()],
        Cursor::new(Vec::<u8>::new()),
        &mut out,
        &mut err_out,
    );
    assert_eq!(code, 0);
    let out_str = String::from_utf8_lossy(&out);
    assert!(
        out_str.contains("minga-mcp"),
        "unexpected version output: {out_str}"
    );

    out.clear();
    err_out.clear();
    let code = run(
        &["bogus".to_string()],
        Cursor::new(Vec::<u8>::new()),
        &mut out,
        &mut err_out,
    );
    assert_eq!(code, 2, "unexpected arg exited {code}, expected 2");
}

#[test]
fn test_setup_and_doctor_cli() {
    let base = TempDir::new("mmcp-cli-setup");
    let home = base.path().join("home");
    let project = base.path().join("proj");
    let runtime_dir = base.path().join("rt");
    fs::create_dir_all(&home).expect("mkdir home");
    fs::create_dir_all(&project).expect("mkdir proj");
    fs::create_dir_all(&runtime_dir).expect("mkdir rt");
    fs::set_permissions(&runtime_dir, fs::Permissions::from_mode(0o700)).expect("chmod rt");

    let minga_bin = make_executable(&base.path().join("minga"));
    let deps = base_test_deps(&home, &project);

    // setup --help and doctor --help
    let mut out = Vec::new();
    let mut err_out = Vec::new();
    let code = run_setup(&["--help".to_string()], &mut out, &mut err_out, &deps);
    assert_eq!(code, 0);
    assert!(String::from_utf8_lossy(&out).contains("--apply"));

    out.clear();
    err_out.clear();
    let code = run_doctor(&["--help".to_string()], &mut out, &mut err_out, &deps);
    assert_eq!(code, 0);
    assert!(String::from_utf8_lossy(&out).contains("--runtime-dir"));

    // setup json --apply --json (flags AFTER target positional arg!)
    out.clear();
    err_out.clear();
    let project_str = project.to_string_lossy().into_owned();
    let code = run_setup(
        &[
            "json".to_string(),
            "--apply".to_string(),
            "--json".to_string(),
            "--project".to_string(),
            project_str.clone(),
            "--minga-bin".to_string(),
            minga_bin.clone(),
        ],
        &mut out,
        &mut err_out,
        &deps,
    );
    assert_eq!(
        code,
        0,
        "setup json --apply --json exited {code}: out={} err={}",
        String::from_utf8_lossy(&out),
        String::from_utf8_lossy(&err_out)
    );
    let setup_payload: SetupReport = serde_json::from_slice(&out).expect("valid setup JSON");
    assert!(setup_payload.ok);
    assert!(setup_payload.applied);
    assert_eq!(setup_payload.harnesses.len(), 1);
    assert!(setup_payload.harnesses[0].registered);

    // doctor --json sees the newly written .mcp.json and reports config off.
    out.clear();
    err_out.clear();
    let code = run_doctor(
        &[
            "--json".to_string(),
            "--project".to_string(),
            project_str,
            "--runtime-dir".to_string(),
            runtime_dir.to_string_lossy().into_owned(),
            "--minga-bin".to_string(),
            minga_bin,
        ],
        &mut out,
        &mut err_out,
        &deps,
    );
    assert_eq!(code, 0);
    let doc_payload: DoctorReport = serde_json::from_slice(&out).expect("valid doctor JSON");
    assert!(doc_payload.ok);
    assert!(!doc_payload.config.enabled);
    assert_eq!(doc_payload.config.mcp_server, "off");

    let json_harness = doc_payload
        .harnesses
        .iter()
        .find(|h| h.id == "json")
        .expect("doctor missing json harness");
    assert!(json_harness.registered);

    // Unknown flag returns 2.
    out.clear();
    err_out.clear();
    let code = run_setup(&["--bogus".to_string()], &mut out, &mut err_out, &deps);
    assert_eq!(code, 2);
}
