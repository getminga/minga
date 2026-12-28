#![forbid(unsafe_code)]

mod common;

use std::collections::HashMap;
use std::fs;
use std::io::{BufReader, Cursor};
use std::os::unix::fs::{PermissionsExt, symlink};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use minga_mcp::client::{Client, ConnectError, ToolDefinition, read_frame, write_frame};
use minga_mcp::discovery::{
    Descriptor, MAX_DESCRIPTOR_BYTES, SelectOptions, canonical_path, discover,
    resolve_runtime_dir_with_env, select_startup, validate_and_read_descriptor,
};
use minga_mcp::server::{FramingMode, Options, Server, read_mcp_message_for_test};
use minga_mcp::sys;
use serde_json::{Map, Value, json};

use common::{TempDir, bind_unix_listener, make_short_socket_path, write_descriptor_file};

struct FakeBeamServer {
    socket_path: PathBuf,
    descriptor_path: PathBuf,
    instance_id: String,
    token: String,
    received_hello: Arc<AtomicUsize>,
    stop_after_one: Arc<AtomicBool>,
    shutdown: Arc<AtomicBool>,
    _sock_guard: Option<TempDir>,
}

impl FakeBeamServer {
    fn start(
        runtime_dir: &Path,
        instance_id: &str,
        mode: &str,
        workspace_root: Option<&str>,
    ) -> Self {
        fs::create_dir_all(runtime_dir).expect("mkdir runtimeDir");
        fs::set_permissions(runtime_dir, fs::Permissions::from_mode(0o700)).expect("chmod rt");

        let (socket_path, sock_guard) = make_short_socket_path(runtime_dir, instance_id);
        let ln = bind_unix_listener(&socket_path);
        ln.set_nonblocking(true).expect("set_nonblocking");

        let token = format!("tok-{instance_id}-secret");
        let descriptor_path = runtime_dir.join(format!("{instance_id}.json"));
        write_descriptor_file(
            &descriptor_path,
            &Descriptor {
                version: 1,
                core_instance_id: instance_id.to_string(),
                socket: socket_path.to_string_lossy().into_owned(),
                token: token.clone(),
                mode: mode.to_string(),
                workspace_root: workspace_root.map(str::to_string),
                pid: i64::from(std::process::id()),
                platform: "headless".to_string(),
            },
            0o600,
        );

        let received_hello = Arc::new(AtomicUsize::new(0));
        let stop_after_one = Arc::new(AtomicBool::new(false));
        let shutdown = Arc::new(AtomicBool::new(false));

        let srv_hello = Arc::clone(&received_hello);
        let srv_stop = Arc::clone(&stop_after_one);
        let srv_shutdown = Arc::clone(&shutdown);
        let id_owned = instance_id.to_string();
        let tok_owned = token.clone();
        let mode_owned = mode.to_string();
        let ws_owned = workspace_root.map(str::to_string);

        thread::spawn(move || {
            while !srv_shutdown.load(Ordering::Relaxed) {
                match ln.accept() {
                    Ok((stream, _)) => {
                        let _ = stream.set_nonblocking(false);
                        let h = Arc::clone(&srv_hello);
                        let st = Arc::clone(&srv_stop);
                        let id = id_owned.clone();
                        let tok = tok_owned.clone();
                        let m = mode_owned.clone();
                        let ws = ws_owned.clone();
                        thread::spawn(move || {
                            serve_beam_conn(stream, &id, &tok, &m, ws.as_deref(), &h, &st);
                        });
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                        thread::sleep(Duration::from_millis(5));
                    }
                    Err(_) => break,
                }
            }
        });

        Self {
            socket_path,
            descriptor_path,
            instance_id: instance_id.to_string(),
            token,
            received_hello,
            stop_after_one,
            shutdown,
            _sock_guard: sock_guard,
        }
    }

    fn hello_count(&self) -> usize {
        self.received_hello.load(Ordering::SeqCst)
    }

    fn stop_accepting(&self) {
        self.shutdown.store(true, Ordering::SeqCst);
    }
}

impl Drop for FakeBeamServer {
    fn drop(&mut self) {
        self.shutdown.store(true, Ordering::SeqCst);
    }
}

fn tools_for_mode(mode: &str, instance_id: &str) -> Vec<ToolDefinition> {
    let mut tools = vec![
        ToolDefinition {
            name: "get_context".to_string(),
            description: "context".to_string(),
            input_schema: json!({"type":"object"}),
        },
        ToolDefinition {
            name: "read_buffer".to_string(),
            description: "read".to_string(),
            input_schema: json!({"type":"object"}),
        },
        ToolDefinition {
            name: "list_diagnostics".to_string(),
            description: "diags".to_string(),
            input_schema: json!({"type":"object"}),
        },
        ToolDefinition {
            name: "get_messages".to_string(),
            description: "msgs".to_string(),
            input_schema: json!({"type":"object"}),
        },
        ToolDefinition {
            name: "open_location".to_string(),
            description: "open".to_string(),
            input_schema: json!({"type":"object"}),
        },
    ];
    if instance_id.starts_with("help-build-") {
        tools.push(ToolDefinition {
            name: "minga_help".to_string(),
            description: "installed Help fixture".to_string(),
            input_schema: json!({"type":"object"}),
        });
    }
    if mode == "sessions" {
        for (name, desc) in [
            ("start_session", "start"),
            ("send_prompt", "prompt"),
            ("read_turn", "turn"),
            ("cancel_turn", "cancel"),
            ("clear_session", "clear"),
            ("close_session", "close"),
            ("list_sessions", "list"),
        ] {
            tools.push(ToolDefinition {
                name: name.to_string(),
                description: desc.to_string(),
                input_schema: json!({"type":"object"}),
            });
        }
    }
    tools
}

fn serve_beam_conn(
    mut stream: UnixStream,
    instance_id: &str,
    token: &str,
    mode: &str,
    workspace_root: Option<&str>,
    received_hello: &AtomicUsize,
    stop_after_one: &AtomicBool,
) {
    let Ok(frame) = read_frame(&mut stream) else {
        return;
    };
    let Ok(Value::Object(hello)) = serde_json::from_slice::<Value>(&frame) else {
        return;
    };
    if hello.get("type").and_then(Value::as_str) != Some("hello") || hello.len() != 4 {
        let reply = serde_json::to_vec(&json!({
            "version": 1,
            "type": "error",
            "ok": false,
            "code": "invalid_request",
            "message": "invalid request"
        }))
        .unwrap();
        let _ = write_frame(&mut stream, &reply);
        return;
    }

    received_hello.fetch_add(1, Ordering::SeqCst);

    if hello.get("core_instance_id").and_then(Value::as_str) != Some(instance_id)
        || hello.get("token").and_then(Value::as_str) != Some(token)
    {
        let reply = serde_json::to_vec(&json!({
            "version": 1,
            "type": "error",
            "ok": false,
            "code": "authentication_failed",
            "message": "authentication failed"
        }))
        .unwrap();
        let _ = write_frame(&mut stream, &reply);
        return;
    }

    let hello_ok = serde_json::to_vec(&json!({
        "version": 1,
        "type": "hello_ok",
        "ok": true,
        "core_instance_id": instance_id,
        "mode": mode,
        "platform": "headless",
        "workspace_root": workspace_root,
        "tools": tools_for_mode(mode, instance_id),
    }))
    .unwrap();
    if write_frame(&mut stream, &hello_ok).is_err() {
        return;
    }

    loop {
        let Ok(req_bytes) = read_frame(&mut stream) else {
            return;
        };
        let Ok(Value::Object(req)) = serde_json::from_slice::<Value>(&req_bytes) else {
            return;
        };
        let req_id = req.get("id").cloned().unwrap_or(Value::Null);
        match req.get("type").and_then(Value::as_str) {
            Some("ping") => {
                let resp = serde_json::to_vec(&json!({
                    "version": 1, "id": req_id, "type": "pong", "ok": true
                }))
                .unwrap();
                let _ = write_frame(&mut stream, &resp);
            }
            Some("list_tools") => {
                let resp = serde_json::to_vec(&json!({
                    "version": 1, "id": req_id, "type": "tools_list", "ok": true, "tools": tools_for_mode(mode, instance_id)
                }))
                .unwrap();
                let _ = write_frame(&mut stream, &resp);
            }
            Some("tool_call") => {
                let tool_name = req.get("tool").and_then(Value::as_str).unwrap_or("");
                let args = req.get("arguments").cloned().unwrap_or_else(|| json!({}));

                if stop_after_one.load(Ordering::SeqCst) {
                    let resp = serde_json::to_vec(&json!({
                        "version": 1, "id": req_id, "type": "error", "ok": false,
                        "code": "server_stopped", "message": "mcp server stopped"
                    }))
                    .unwrap();
                    let _ = write_frame(&mut stream, &resp);
                    return;
                }
                if tool_name == "minga_help" && !instance_id.starts_with("help-build-") {
                    let resp = serde_json::to_vec(&json!({
                        "version": 1, "id": req_id, "type": "tool_result", "ok": false,
                        "tool": tool_name, "code": "unknown_tool", "message": "unknown tool"
                    }))
                    .unwrap();
                    let _ = write_frame(&mut stream, &resp);
                    continue;
                }
                if tool_name == "read_buffer"
                    && args.get("path").and_then(Value::as_str) == Some("missing.ex")
                {
                    let resp = serde_json::to_vec(&json!({
                        "version": 1, "id": req_id, "type": "tool_result", "ok": false,
                        "tool": tool_name, "code": "not_found", "message": "file or buffer not found"
                    }))
                    .unwrap();
                    let _ = write_frame(&mut stream, &resp);
                    continue;
                }
                let result = json!({
                    "instance": instance_id,
                    "tool": tool_name,
                    "args": args,
                });
                let resp = serde_json::to_vec(&json!({
                    "version": 1, "id": req_id, "type": "tool_result", "ok": true,
                    "tool": tool_name, "result": result
                }))
                .unwrap();
                let _ = write_frame(&mut stream, &resp);
            }
            _ => {}
        }
    }
}

#[test]
fn test_resolve_runtime_dir_precedence() {
    let env_map: Mutex<HashMap<&str, &str>> = Mutex::new(HashMap::from([
        ("MINGA_MCP_RUNTIME_DIR", "/tmp/explicit-env-dir"),
        ("MINGA_DEV_PROFILE", "/tmp/dev-profile"),
        ("XDG_RUNTIME_DIR", "/tmp/xdg-runtime"),
    ]));

    let getenv = |k: &str| env_map.lock().unwrap().get(k).map(|s| (*s).to_string());

    assert_eq!(
        resolve_runtime_dir_with_env("/tmp/cli-override", 1000, &getenv),
        "/tmp/cli-override"
    );
    assert_eq!(
        resolve_runtime_dir_with_env("", 1000, &getenv),
        "/tmp/explicit-env-dir"
    );

    env_map.lock().unwrap().insert("MINGA_MCP_RUNTIME_DIR", "");
    assert_eq!(
        resolve_runtime_dir_with_env("", 1000, &getenv),
        "/tmp/dev-profile/run/mcp"
    );
}

#[test]
fn test_descriptor_security_rejections() {
    let euid = sys::current_euid();
    let base = TempDir::new("mmcp-sec");
    let runtime_dir = base.path().join("rt");
    fs::create_dir_all(&runtime_dir).expect("mkdir rt");
    fs::set_permissions(&runtime_dir, fs::Permissions::from_mode(0o700)).expect("chmod rt");

    let base_str = base.path().to_string_lossy().into_owned();
    let srv = FakeBeamServer::start(&runtime_dir, "valid-inst", "read_only", Some(&base_str));

    // 1. Symlink descriptor (O_NOFOLLOW) must be rejected and never connect/send hello.
    let sym_desc = runtime_dir.join("sym-inst.json");
    symlink(&srv.descriptor_path, &sym_desc).expect("symlink");
    assert!(validate_and_read_descriptor(&sym_desc, euid, false).is_err());

    // 2. Bad permissions (0o644) must be rejected.
    let bad_mode_desc = runtime_dir.join("badmode.json");
    write_descriptor_file(
        &bad_mode_desc,
        &Descriptor {
            version: 1,
            core_instance_id: "badmode".to_string(),
            socket: srv.socket_path.to_string_lossy().into_owned(),
            token: srv.token.clone(),
            mode: "read_only".to_string(),
            workspace_root: None,
            pid: i64::from(std::process::id()),
            platform: "headless".to_string(),
        },
        0o644,
    );
    assert!(validate_and_read_descriptor(&bad_mode_desc, euid, true).is_err());

    // 3. Wrong owner (simulated via euid+1) must be rejected.
    assert!(validate_and_read_descriptor(&srv.descriptor_path, euid + 1, true).is_err());

    // 4. Oversized descriptor (> 8192 bytes) must be rejected.
    let big_desc = runtime_dir.join("big.json");
    let big_root = format!("/{}", "a".repeat(MAX_DESCRIPTOR_BYTES + 100));
    write_descriptor_file(
        &big_desc,
        &Descriptor {
            version: 1,
            core_instance_id: "big".to_string(),
            socket: srv.socket_path.to_string_lossy().into_owned(),
            token: srv.token.clone(),
            mode: "read_only".to_string(),
            workspace_root: Some(big_root),
            pid: i64::from(std::process::id()),
            platform: "headless".to_string(),
        },
        0o600,
    );
    assert!(validate_and_read_descriptor(&big_desc, euid, true).is_err());

    // 5. Discover ignores all invalid descriptors and leaves only valid-inst.
    let found = discover(&runtime_dir, euid).expect("discover");
    assert_eq!(found.len(), 1);
    assert_eq!(found[0].desc.core_instance_id, "valid-inst");

    // Invalid descriptors must not have been unlinked by discover.
    assert!(fs::symlink_metadata(&sym_desc).is_ok());
    assert!(fs::symlink_metadata(&bad_mode_desc).is_ok());

    // 6. Bad runtime directory mode (0o755) must fail discover.
    fs::set_permissions(&runtime_dir, fs::Permissions::from_mode(0o755)).expect("chmod 0755");
    assert!(discover(&runtime_dir, euid).is_err());
    let _ = fs::set_permissions(&runtime_dir, fs::Permissions::from_mode(0o700));

    // Confirm none of the rejected descriptors ever triggered a hello frame.
    assert_eq!(srv.hello_count(), 0);
}

#[test]
fn test_stale_descriptor_cleanup() {
    let euid = sys::current_euid();
    let base = TempDir::new("mmcp-stale");
    let runtime_dir = base.path().join("rt");
    fs::create_dir_all(&runtime_dir).expect("mkdir rt");
    fs::set_permissions(&runtime_dir, fs::Permissions::from_mode(0o700)).expect("chmod rt");

    // Dead descriptor with missing socket (ENOENT).
    let missing_sock_desc = runtime_dir.join("dead-missing.json");
    write_descriptor_file(
        &missing_sock_desc,
        &Descriptor {
            version: 1,
            core_instance_id: "dead-missing".to_string(),
            socket: runtime_dir
                .join("dead-missing.sock")
                .to_string_lossy()
                .into_owned(),
            token: "secret".to_string(),
            mode: "read_only".to_string(),
            workspace_root: None,
            pid: 999_999,
            platform: "headless".to_string(),
        },
        0o600,
    );

    // Dead descriptor with ECONNREFUSED socket (Rust UnixListener::drop does NOT unlink the socket path).
    let (dead_sock_path, _sock_guard) = make_short_socket_path(&runtime_dir, "dead-refused");
    {
        let _ln = bind_unix_listener(&dead_sock_path);
    }

    let refused_desc = runtime_dir.join("dead-refused.json");
    write_descriptor_file(
        &refused_desc,
        &Descriptor {
            version: 1,
            core_instance_id: "dead-refused".to_string(),
            socket: dead_sock_path.to_string_lossy().into_owned(),
            token: "secret".to_string(),
            mode: "read_only".to_string(),
            workspace_root: None,
            pid: 999_999,
            platform: "headless".to_string(),
        },
        0o600,
    );

    let found = discover(&runtime_dir, euid).expect("discover");
    assert_eq!(found.len(), 0);
    assert!(fs::symlink_metadata(&missing_sock_desc).is_err());
    assert!(fs::symlink_metadata(&refused_desc).is_err());
    assert!(fs::symlink_metadata(&dead_sock_path).is_err());
}

#[test]
fn test_socket_inode_pinning_and_permission_check() {
    let euid = sys::current_euid();
    let base = TempDir::new("mmcp-pin");
    let runtime_dir = base.path().join("rt");
    let base_str = base.path().to_string_lossy().into_owned();
    let srv = FakeBeamServer::start(&runtime_dir, "pin-inst", "read_only", Some(&base_str));

    let instances = discover(&runtime_dir, euid).expect("discover");
    assert_eq!(instances.len(), 1);
    let inst = instances.into_iter().next().unwrap();

    // 1. Degrade socket permissions before Connect -> rejected before sending hello!
    fs::set_permissions(&srv.socket_path, fs::Permissions::from_mode(0o644)).expect("chmod 0644");
    assert!(Client::connect(inst.clone(), euid).is_err());
    assert_eq!(
        srv.hello_count(),
        0,
        "hello was sent to insecure 0o644 socket"
    );
    fs::set_permissions(&srv.socket_path, fs::Permissions::from_mode(0o600)).expect("chmod 0600");

    // 2. Connect normally and make one successful request.
    let client = Client::connect(inst, euid).expect("connect");
    client
        .call_tool("get_context", &Map::new())
        .expect("first CallTool failed");

    // 3. Replace socket at same path (new inode!) -> next request MUST detect inode change and refuse!
    srv.stop_accepting();
    let _ = fs::remove_file(&srv.socket_path);
    let impostor_ln = bind_unix_listener(&srv.socket_path);
    impostor_ln.set_nonblocking(true).expect("set_nonblocking");

    let impostor_contacted = Arc::new(AtomicBool::new(false));
    let ic = Arc::clone(&impostor_contacted);
    let impostor_stop = Arc::new(AtomicBool::new(false));
    let is = Arc::clone(&impostor_stop);
    thread::spawn(move || {
        while !is.load(Ordering::Relaxed) {
            if let Ok((_conn, _)) = impostor_ln.accept() {
                ic.store(true, Ordering::SeqCst);
                break;
            }
            thread::sleep(Duration::from_millis(5));
        }
    });

    let err = client
        .call_tool("get_context", &Map::new())
        .expect_err("expected CallTool to reject socket inode change");
    assert_eq!(err.code, "socket_identity_changed");

    thread::sleep(Duration::from_millis(30));
    impostor_stop.store(true, Ordering::SeqCst);
    assert!(
        !impostor_contacted.load(Ordering::SeqCst),
        "impostor socket was contacted after inode change!"
    );
    client.close();
}

#[test]
fn test_selection_precedence_and_strict_vs_unattached() {
    let euid = sys::current_euid();
    let base = TempDir::new("mmcp-sel");
    let runtime_dir = base.path().join("rt");
    let proj_a = base.path().join("proj-a");
    let proj_b = base.path().join("proj-b");
    let proj_other = base.path().join("proj-other");
    for p in [&proj_a, &proj_b, &proj_other] {
        fs::create_dir_all(p).expect("mkdir proj");
    }
    let canon_a = canonical_path(&proj_a.to_string_lossy()).unwrap();
    let canon_b = canonical_path(&proj_b.to_string_lossy()).unwrap();

    let sym_proj_a = base.path().join("proj-a-link");
    symlink(&proj_a, &sym_proj_a).expect("symlink proj_a");

    let rt_str = runtime_dir.to_string_lossy().into_owned();

    // 0 instances -> no_live_instances
    let err = select_startup(
        &SelectOptions {
            runtime_dir: rt_str.clone(),
            working_dir: proj_a.to_string_lossy().into_owned(),
            ..SelectOptions::default()
        },
        euid,
    )
    .expect_err("expected no_live_instances");
    assert_eq!(err.code, "no_live_instances");

    // 1 instance at projA
    let srv_a = FakeBeamServer::start(&runtime_dir, "inst-a", "read_only", Some(&canon_a));

    // Single live instance selected even when WorkingDir is projOther (if --project not specified).
    let (inst, _) = select_startup(
        &SelectOptions {
            runtime_dir: rt_str.clone(),
            working_dir: proj_other.to_string_lossy().into_owned(),
            ..SelectOptions::default()
        },
        euid,
    )
    .expect("single live inst-a fallback");
    assert_eq!(inst.desc.core_instance_id, "inst-a");

    // Explicit --project projOther must NOT silently attach to inst-a (projA)!
    let err = select_startup(
        &SelectOptions {
            runtime_dir: rt_str.clone(),
            project_path: proj_other.to_string_lossy().into_owned(),
            ..SelectOptions::default()
        },
        euid,
    )
    .expect_err("expected project_not_matched");
    assert_eq!(err.code, "project_not_matched");

    // Start 2nd instance at projB
    let srv_b = FakeBeamServer::start(&runtime_dir, "inst-b", "sessions", Some(&canon_b));

    // Ambiguous when WorkingDir is projOther.
    let err = select_startup(
        &SelectOptions {
            runtime_dir: rt_str.clone(),
            working_dir: proj_other.to_string_lossy().into_owned(),
            ..SelectOptions::default()
        },
        euid,
    )
    .expect_err("expected ambiguous_instance");
    assert_eq!(err.code, "ambiguous_instance");
    assert_eq!(err.candidates.len(), 2);

    // Canonical --project symlink resolves uniquely to inst-a.
    let (inst, _) = select_startup(
        &SelectOptions {
            runtime_dir: rt_str.clone(),
            project_path: sym_proj_a.to_string_lossy().into_owned(),
            ..SelectOptions::default()
        },
        euid,
    )
    .expect("symlinked project");
    assert_eq!(inst.desc.core_instance_id, "inst-a");

    // PWD resolves uniquely to inst-b.
    let (inst, _) = select_startup(
        &SelectOptions {
            runtime_dir: rt_str.clone(),
            working_dir: proj_b.to_string_lossy().into_owned(),
            ..SelectOptions::default()
        },
        euid,
    )
    .expect("PWD project");
    assert_eq!(inst.desc.core_instance_id, "inst-b");

    // Explicit --instance overrides PWD.
    let (inst, _) = select_startup(
        &SelectOptions {
            runtime_dir: rt_str.clone(),
            instance_id: srv_a.instance_id.clone(),
            working_dir: proj_b.to_string_lossy().into_owned(),
            ..SelectOptions::default()
        },
        euid,
    )
    .expect("--instance overrides PWD");
    assert_eq!(inst.desc.core_instance_id, "inst-a");

    // Explicit --descriptor overrides --project.
    let (inst, _) = select_startup(
        &SelectOptions {
            runtime_dir: rt_str,
            descriptor_path: srv_b.descriptor_path.to_string_lossy().into_owned(),
            project_path: proj_a.to_string_lossy().into_owned(),
            ..SelectOptions::default()
        },
        euid,
    )
    .expect("--descriptor overrides --project");
    assert_eq!(inst.desc.core_instance_id, "inst-b");
}

#[test]
fn test_mcp_stdio_lifecycle_unattached_and_attached() {
    let euid = sys::current_euid();
    let base = TempDir::new("mmcp-stdio");
    let runtime_dir = base.path().join("rt");
    let proj_a = base.path().join("proj-a");
    let proj_b = base.path().join("proj-b");
    fs::create_dir_all(&proj_a).expect("mkdir a");
    fs::create_dir_all(&proj_b).expect("mkdir b");
    let canon_a = canonical_path(&proj_a.to_string_lossy()).unwrap();
    let canon_b = canonical_path(&proj_b.to_string_lossy()).unwrap();

    let _srv_a = FakeBeamServer::start(&runtime_dir, "inst-a", "read_only", Some(&canon_a));
    let srv_b = FakeBeamServer::start(&runtime_dir, "inst-b", "sessions", Some(&canon_b));

    let srv = Server::new(
        Options {
            select: SelectOptions {
                runtime_dir: runtime_dir.to_string_lossy().into_owned(),
                working_dir: base.path().to_string_lossy().into_owned(),
                ..SelectOptions::default()
            },
            strict: false,
        },
        euid,
    );
    srv.init().expect("non-strict Init should not fail");

    let requests = [
        r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#.to_string(),
        r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.to_string(),
        r#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#.to_string(),
        r#"{"jsonrpc":"2.0","id":3,"method":"tools/list"}"#.to_string(),
        r#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"get_context","arguments":{}}}"#.to_string(),
        r#"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"list_instances","arguments":{}}}"#.to_string(),
        format!(
            r#"{{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{{"name":"select_instance","arguments":{{"core_instance_id":{:?}}}}}}}"#,
            srv_b.instance_id
        ),
        r#"{"jsonrpc":"2.0","id":7,"method":"tools/list"}"#.to_string(),
        r#"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"start_session","arguments":{"label":"review"}}}"#.to_string(),
        r#"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"read_buffer","arguments":{"path":"missing.ex"}}}"#.to_string(),
    ]
    .join("\n")
        + "\n";

    let mut out = Vec::new();
    srv.serve(Cursor::new(requests.into_bytes()), &mut out)
        .expect("serve");
    srv.close();

    let out_str = String::from_utf8(out).expect("utf8");
    let lines: Vec<&str> = out_str.lines().filter(|l| !l.trim().is_empty()).collect();
    assert_eq!(lines.len(), 9, "expected 9 replies, got:\n{out_str}");

    let r1: Value = serde_json::from_str(lines[0]).unwrap();
    assert_eq!(r1["result"]["protocolVersion"], "2025-11-25");

    let r3: Value = serde_json::from_str(lines[2]).unwrap();
    assert_eq!(r3["result"]["tools"].as_array().map(Vec::len), Some(2));

    assert!(!lines[3].contains(&srv_b.token) && !lines[3].contains("secret"));
    let r4: Value = serde_json::from_str(lines[3]).unwrap();
    assert_eq!(r4["result"]["isError"], true);
    let err4 = decode_text_payload(&r4["result"]);
    assert_eq!(err4["code"], "instance_not_selected");
    assert_eq!(err4["candidates"].as_array().map(Vec::len), Some(2));

    assert!(!lines[4].contains(&srv_b.token) && !lines[4].contains("secret"));
    let r5: Value = serde_json::from_str(lines[4]).unwrap();
    assert_eq!(
        r5["result"]["structuredContent"]["instances"]
            .as_array()
            .map(Vec::len),
        Some(2)
    );

    let r6: Value = serde_json::from_str(lines[5]).unwrap();
    assert_eq!(r6["result"]["structuredContent"]["attached"], true);
    assert_eq!(
        r6["result"]["structuredContent"]["core_instance_id"],
        "inst-b"
    );

    let r7: Value = serde_json::from_str(lines[6]).unwrap();
    assert_eq!(r7["result"]["tools"].as_array().map(Vec::len), Some(14));

    let r8: Value = serde_json::from_str(lines[7]).unwrap();
    assert_eq!(r8["result"]["structuredContent"]["instance"], "inst-b");
    assert_eq!(r8["result"]["structuredContent"]["tool"], "start_session");

    let r9: Value = serde_json::from_str(lines[8]).unwrap();
    assert_eq!(r9["result"]["isError"], true);
    let err9 = decode_text_payload(&r9["result"]);
    assert_eq!(err9["code"], "not_found");
}

#[test]
fn test_installed_help_follows_only_the_explicitly_selected_instance() {
    let base = TempDir::new("mmcp-help");
    let runtime = base.path().join("rt");
    let _old = FakeBeamServer::start(&runtime, "older-host", "read_only", None);
    let _a = FakeBeamServer::start(&runtime, "help-build-a", "read_only", None);
    let b = FakeBeamServer::start(&runtime, "help-build-b", "sessions", None);

    let server = Server::new(
        Options {
            select: SelectOptions {
                runtime_dir: runtime.to_string_lossy().into_owned(),
                working_dir: base.path().to_string_lossy().into_owned(),
                ..SelectOptions::default()
            },
            strict: false,
        },
        sys::current_euid(),
    );
    server.init().unwrap();

    let call = |id, name, args| json!({"jsonrpc": "2.0", "id": id, "method": "tools/call", "params": {"name": name, "arguments": args}});
    let select = |id, instance| call(id, "select_instance", json!({"core_instance_id": instance}));
    let help = |id| call(id, "minga_help", json!({"query": "Minga.Config.command/3"}));
    let list = |id| json!({"jsonrpc": "2.0", "id": id, "method": "tools/list"});

    let requests = [
        json!({"jsonrpc": "2.0", "id": 1, "method": "initialize",
               "params": {"protocolVersion": "2025-11-25"}}),
        help(2),
        select(3, "older-host"),
        list(4),
        help(5),
        select(6, "help-build-a"),
        list(7),
        help(8),
        select(9, "help-build-b"),
        help(10),
    ];
    let mut output = Vec::new();
    let input = requests
        .iter()
        .map(Value::to_string)
        .collect::<Vec<_>>()
        .join("\n")
        + "\n";
    server.serve(Cursor::new(input), &mut output).unwrap();
    let responses: Vec<Value> = String::from_utf8(output)
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();

    assert_eq!(
        decode_text_payload(&responses[1]["result"])["code"],
        "instance_not_selected"
    );
    assert_eq!(
        decode_text_payload(&responses[4]["result"])["code"],
        "unknown_tool"
    );
    let tool_count = |index: usize| {
        responses[index]["result"]["tools"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|tool| tool["name"] == "minga_help")
            .count()
    };
    assert_eq!(tool_count(3), 0);
    assert_eq!(tool_count(6), 1);
    assert_eq!(
        responses[7]["result"]["structuredContent"]["instance"],
        "help-build-a"
    );
    assert_eq!(
        responses[9]["result"]["structuredContent"]["instance"],
        "help-build-b"
    );

    b.stop_after_one.store(true, Ordering::SeqCst);
    let input = format!("{}\n{}\n", help(11), help(12));
    let mut output = Vec::new();
    server.serve(Cursor::new(input), &mut output).unwrap();
    let response: Vec<Value> = String::from_utf8(output)
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    assert_eq!(
        decode_text_payload(&response[0]["result"])["code"],
        "server_stopped"
    );
    assert_eq!(
        decode_text_payload(&response[1]["result"])["code"],
        "instance_not_selected"
    );
    server.close();
}

#[test]
fn test_content_length_framing_and_server_stopped_detach() {
    let euid = sys::current_euid();
    let base = TempDir::new("mmcp-cl");
    let runtime_dir = base.path().join("rt");
    let base_str = base.path().to_string_lossy().into_owned();
    let srv_fake = FakeBeamServer::start(&runtime_dir, "cl-inst", "read_only", Some(&base_str));
    srv_fake.stop_after_one.store(true, Ordering::SeqCst);

    let srv = Server::new(
        Options {
            select: SelectOptions {
                runtime_dir: runtime_dir.to_string_lossy().into_owned(),
                instance_id: "cl-inst".to_string(),
                ..SelectOptions::default()
            },
            strict: true,
        },
        euid,
    );
    srv.init().expect("init");

    let req1 = r#"{"jsonrpc":"2.0","id":"a","method":"tools/call","params":{"name":"get_context","arguments":{}}}"#;
    let req2 = r#"{"jsonrpc":"2.0","id":"b","method":"tools/call","params":{"name":"get_context","arguments":{}}}"#;
    let input = format!(
        "Content-Length: {}\r\n\r\n{}Content-Length: {}\r\n\r\n{}",
        req1.len(),
        req1,
        req2.len(),
        req2
    );

    let mut out = Vec::new();
    srv.serve(Cursor::new(input.into_bytes()), &mut out)
        .expect("serve");
    srv.close();

    let mut reader = BufReader::new(Cursor::new(out));
    let (body1, mode1) = read_mcp_message_for_test(&mut reader).expect("reply 1");
    assert_eq!(mode1, FramingMode::ContentLength);
    let (body2, mode2) = read_mcp_message_for_test(&mut reader).expect("reply 2");
    assert_eq!(mode2, FramingMode::ContentLength);

    let r1: Value = serde_json::from_slice(&body1).unwrap();
    let err1 = decode_text_payload(&r1["result"]);
    assert_eq!(err1["code"], "server_stopped");

    let r2: Value = serde_json::from_slice(&body2).unwrap();
    let err2 = decode_text_payload(&r2["result"]);
    assert_eq!(err2["code"], "instance_not_selected");
}

#[test]
fn test_connect_rejects_bad_hello_auth() {
    let euid = sys::current_euid();
    let base = TempDir::new("mmcp-badauth");
    let runtime_dir = base.path().join("rt");
    let srv = FakeBeamServer::start(&runtime_dir, "auth-inst", "read_only", None);
    let mut inst = discover(&runtime_dir, euid)
        .expect("discover")
        .into_iter()
        .next()
        .unwrap();
    inst.desc.token = "wrong-token".to_string();

    let err = match Client::connect(inst, euid) {
        Ok(_) => panic!("expected auth failure"),
        Err(err) => err,
    };
    match err {
        ConnectError::Tool(te) => {
            assert_eq!(te.code, "authentication_failed");
            assert!(te.detach);
        }
        other => panic!("unexpected connect error: {other}"),
    }
    assert_eq!(srv.hello_count(), 1);
}

fn decode_text_payload(res: &Value) -> Value {
    let text = res["content"][0]["text"].as_str().expect("text payload");
    serde_json::from_str(text).expect("valid JSON in text")
}
