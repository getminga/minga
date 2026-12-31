#![forbid(unsafe_code)]

mod common;

use std::collections::HashMap;
use std::fs;
use std::io::{self, Cursor, Read, Write};
use std::os::unix::fs::{PermissionsExt, symlink};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use minga_mcp::client::{Client, ConnectError, read_frame, write_frame};
use minga_mcp::discovery::{
    Descriptor, MAX_DESCRIPTOR_BYTES, SelectOptions, canonical_path, discover,
    resolve_runtime_dir_with_env, select_startup, validate_and_read_descriptor,
};
use minga_mcp::server::{Options, Server};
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
                    Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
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

fn tools_for_mode(mode: &str, instance_id: &str) -> Vec<Value> {
    let mut names = vec!["get_context", "read_buffer", "extension.visit"];
    if instance_id.starts_with("help-build-") {
        names.push("minga_help");
    }
    if mode == "sessions" {
        names.push("start_session");
    }
    names
        .into_iter()
        .map(|name| {
            json!({
                "name": name,
                "inputSchema": {"type":"object","required":["core_instance_id"],
                    "properties":{"core_instance_id":{"type":"string"}}},
                "outputSchema": {"type":"object"},
                "annotations": {"readOnlyHint": false},
                "_meta": {"example.com/edition": 7}
            })
        })
        .collect()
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
    if hello.get("type").and_then(Value::as_str) != Some("bridge_hello") || hello.len() != 4 {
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
        "type": "bridge_hello_ok",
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
                if stop_after_one.swap(false, Ordering::SeqCst) {
                    return;
                }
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

fn protocol_version() -> &'static str {
    include_str!("../../../lib/mcp/version").trim()
}

fn request(id: u64, method: &str, mut params: Value) -> Value {
    params["_meta"] = json!({
        "io.modelcontextprotocol/protocolVersion": protocol_version(),
        "io.modelcontextprotocol/clientCapabilities": {}
    });
    json!({"jsonrpc":"2.0", "id":id, "method":method, "params":params})
}

fn call(id: u64, name: &str, args: Value) -> Value {
    request(id, "tools/call", json!({"name":name,"arguments":args}))
}

fn exchange(server: &Server, requests: &[Value]) -> Vec<Value> {
    let mut input = Vec::new();
    for request in requests {
        serde_json::to_writer(&mut input, request).unwrap();
        input.push(b'\n');
    }
    let mut output = Vec::new();
    server.serve(Cursor::new(input), &mut output).unwrap();
    String::from_utf8(output)
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect()
}

#[test]
fn only_modern_requests_are_served_without_a_handshake() {
    let server = Server::new(Options::default(), sys::current_euid());
    let mut old = request(2, "tools/list", json!({}));
    old["params"]["_meta"]["io.modelcontextprotocol/protocolVersion"] = json!("2025-11-25");
    let mut missing = request(4, "tools/list", json!({}));
    missing["params"]["_meta"]["io.modelcontextprotocol/clientCapabilities"] = Value::Null;
    let mut bad_identity = request(8, "tools/list", json!({}));
    bad_identity["params"]["_meta"]["io.modelcontextprotocol/clientInfo"] =
        json!({"name": "incomplete"});
    let replies = exchange(
        &server,
        &[
            json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}),
            json!({"jsonrpc":"2.0","method":"notifications/initialized"}),
            old,
            request(3, "server/discover", json!({})),
            missing,
            json!({"jsonrpc":"2.0","id":"no-meta","method":"tools/call","params":{"name":"list_instances"}}),
            request(6, "ping", json!({})),
            request(7, "tools/call", json!({"arguments":{}})),
            bad_identity,
            request(9, "initialize", json!({})),
        ],
    );
    assert_eq!(replies.len(), 9);
    assert_eq!(replies[0]["error"]["code"], -32602);
    assert_eq!(replies[7]["error"]["code"], -32602);
    assert_eq!(replies[8]["error"]["code"], -32601);
    assert_eq!(replies[1]["error"]["code"], -32022);
    assert_eq!(
        replies[1]["error"]["data"],
        json!({"supported":[protocol_version()],"requested":"2025-11-25"})
    );
    let discovery = &replies[2]["result"];
    assert_eq!(discovery["resultType"], "complete");
    assert_eq!(discovery["supportedVersions"], json!([protocol_version()]));
    assert_eq!(discovery["capabilities"], json!({"tools":{}}));
    assert_eq!(discovery["ttlMs"], 0);
    assert_eq!(discovery["cacheScope"], "private");
    assert_eq!(replies[3]["error"]["code"], -32602);
    assert_eq!(replies[4]["id"], "no-meta");
    assert_eq!(replies[4]["error"]["code"], -32602);
    assert_eq!(replies[5]["error"]["code"], -32601);
    assert_eq!(replies[6]["error"]["code"], -32602);
}

#[test]
fn malformed_envelopes_preserve_readable_ids() {
    let server = Server::new(Options::default(), sys::current_euid());
    let replies = exchange(
        &server,
        &[
            json!({"jsonrpc": "2.0", "method": 1, "id": "trace"}),
            json!({"jsonrpc": "1.0", "method": "tools/list", "id": 7}),
        ],
    );
    assert_eq!(replies[0]["id"], "trace");
    assert_eq!(replies[1]["id"], 7);
    assert!(replies.iter().all(|r| r["error"]["code"] == -32600));
}

fn bridge_at(runtime: &Path) -> Server {
    Server::new(
        Options {
            select: SelectOptions {
                runtime_dir: runtime.to_string_lossy().into_owned(),
                ..SelectOptions::default()
            },
            strict: false,
        },
        sys::current_euid(),
    )
}

#[test]
fn closed_startup_socket_fails_listing_then_reconnects() {
    let base = TempDir::new("mmcp-recover");
    let runtime = base.path().join("rt");
    let backend = FakeBeamServer::start(&runtime, "recover", "sessions", None);
    let server = bridge_at(&runtime);
    server.init().unwrap();
    backend.stop_after_one.store(true, Ordering::SeqCst);
    let replies = exchange(
        &server,
        &[
            request(1, "tools/list", json!({})),
            request(2, "tools/list", json!({})),
        ],
    );
    assert_eq!(replies[0]["error"]["code"], -32603);
    assert!(
        replies[1]["result"]["tools"]
            .as_array()
            .unwrap()
            .iter()
            .any(|t| t["name"] == "start_session")
    );
    fs::set_permissions(&runtime, fs::Permissions::from_mode(0o755)).unwrap();
    let rejected = exchange(&server, &[request(3, "tools/list", json!({}))]);
    assert_eq!(rejected[0]["error"]["code"], -32603);
}

#[test]
fn missing_startup_descriptor_leaves_other_editors_discoverable() {
    let base = TempDir::new("mmcp-missing");
    let runtime = base.path().join("rt");
    let _live = FakeBeamServer::start(&runtime, "live", "sessions", None);
    let external = FakeBeamServer::start(&base.path().join("other"), "external", "read_only", None);
    let server = Server::new(
        Options {
            select: SelectOptions {
                runtime_dir: runtime.to_string_lossy().into_owned(),
                descriptor_path: external.descriptor_path.to_string_lossy().into_owned(),
                ..SelectOptions::default()
            },
            strict: false,
        },
        sys::current_euid(),
    );
    server.init().unwrap();
    assert_eq!(server.attached_instance_id().as_deref(), Some("external"));
    fs::remove_file(&external.descriptor_path).unwrap();
    let replies = exchange(&server, &[request(1, "tools/list", json!({}))]);
    assert_eq!(server.attached_instance_id(), None);
    let tools = replies[0]["result"]["tools"].as_array().unwrap();
    for name in [
        "list_instances",
        "select_instance",
        "call_descriptor_tool",
        "start_session",
    ] {
        assert!(tools.iter().any(|t| t["name"] == name));
    }
}

#[test]
fn external_descriptor_tools_are_callable_without_changing_the_catalog() {
    let base = TempDir::new("mmcp-remote");
    let backend =
        FakeBeamServer::start(&base.path().join("external"), "external", "sessions", None);
    let server = bridge_at(&base.path().join("empty"));
    let replies = exchange(
        &server,
        &[
            request(1, "tools/list", json!({})),
            call(
                2,
                "select_instance",
                json!({"descriptor":backend.descriptor_path}),
            ),
            request(3, "tools/list", json!({})),
            call(
                4,
                "call_descriptor_tool",
                json!({"name":"start_session","arguments":{"descriptor":backend.descriptor_path,
            "core_instance_id":"external","label":"review"}}),
            ),
        ],
    );
    assert_eq!(replies[0]["result"], replies[2]["result"]);
    let catalog = replies[0]["result"]["tools"].as_array().unwrap();
    assert!(catalog.iter().any(|t| t["name"] == "call_descriptor_tool"));
    assert!(!catalog.iter().any(|t| t["name"] == "start_session"));
    let definitions = replies[1]["result"]["structuredContent"]["tool_definitions"]
        .as_array()
        .unwrap();
    assert!(
        definitions
            .iter()
            .any(|t| t["name"] == "start_session" && t["inputSchema"]["type"] == "object")
    );
    assert_eq!(
        replies[3]["result"]["structuredContent"],
        json!({"instance":"external","tool":"start_session","args":{"label":"review"}})
    );
}

#[test]
fn cancellation_interrupts_the_editor_even_when_the_queue_is_full() {
    let base = TempDir::new("mmcp-busy");
    let runtime = base.path().join("rt");
    fs::create_dir_all(&runtime).unwrap();
    fs::set_permissions(&runtime, fs::Permissions::from_mode(0o700)).unwrap();
    let (path, _guard) = make_short_socket_path(&runtime, "busy");
    let listener = bind_unix_listener(&path);
    write_descriptor_file(
        &runtime.join("busy.json"),
        &Descriptor {
            version: 1,
            core_instance_id: "busy".into(),
            socket: path.to_string_lossy().into_owned(),
            token: "test".into(),
            mode: "sessions".into(),
            workspace_root: None,
            pid: i64::from(std::process::id()),
            platform: "headless".into(),
        },
        0o600,
    );
    let server = bridge_at(&runtime);
    let (input, mut writer) = UnixStream::pair().unwrap();
    let worker = thread::spawn(move || {
        let mut output = Vec::new();
        server.serve(input, &mut output).unwrap();
        output
    });
    writeln!(
        writer,
        "{}",
        call(1, "start_session", json!({"core_instance_id":"busy"}))
    )
    .unwrap();
    // Discovery may probe the socket before opening the authenticated connection.
    let mut editor = loop {
        let (mut peer, _) = listener.accept().unwrap();
        if read_frame(&mut peer).is_ok() {
            peer.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
            break peer;
        }
    };
    write_frame(
        &mut editor,
        br#"{"version":1,"type":"bridge_hello_ok","ok":true,"core_instance_id":"busy","tools":[]}"#,
    )
    .unwrap();
    let action: Value = serde_json::from_slice(&read_frame(&mut editor).unwrap()).unwrap();
    assert_eq!(action["tool"], "start_session");
    for id in 2..=18 {
        writeln!(writer, "{}", request(id, "server/discover", json!({}))).unwrap();
    }
    writeln!(
        writer,
        "{}",
        json!({"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}})
    )
    .unwrap();
    drop(writer);
    assert_eq!(editor.read(&mut [0]).unwrap(), 0);
    let output = worker.join().unwrap();
    let replies: Vec<Value> = serde_json::Deserializer::from_slice(&output)
        .into_iter()
        .map(Result::unwrap)
        .collect();
    assert_eq!(replies.len(), 17);
    assert!(replies.iter().all(|reply| reply["id"] != 1));
    assert!(
        replies
            .iter()
            .any(|reply| reply["id"] == 18 && reply["error"]["code"] == 1)
    );
}

#[test]
fn queued_cancellation_prevents_dispatch_and_allows_id_reuse() {
    // Hold the first reply until the reader has seen the entire batch, including cancellation.
    let (release, wait) = std::sync::mpsc::channel();
    struct Output(Vec<u8>, Option<std::sync::mpsc::Receiver<()>>);
    impl Write for Output {
        fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
            if let Some(gate) = self.1.take() {
                gate.recv_timeout(Duration::from_secs(5)).unwrap();
            }
            self.0.write(bytes)
        }
        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }
    struct End(std::sync::mpsc::Sender<()>);
    impl Read for End {
        fn read(&mut self, _: &mut [u8]) -> io::Result<usize> {
            self.0.send(()).unwrap();
            Ok(0)
        }
    }
    let base = TempDir::new("mmcp-cancel");
    let runtime = base.path().join("rt");
    let backend = FakeBeamServer::start(&runtime, "cancel", "sessions", None);
    let server = Server::new(
        Options {
            select: SelectOptions {
                runtime_dir: runtime.to_string_lossy().into_owned(),
                ..SelectOptions::default()
            },
            strict: false,
        },
        sys::current_euid(),
    );
    let mut batch = vec![
        request(1, "server/discover", json!({})),
        call(2, "start_session", json!({"core_instance_id": "cancel"})),
    ];
    batch.extend((3..=19).map(|id| request(id, "server/discover", json!({}))));
    for id in [2, 3] {
        batch.push(
            json!({"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":id}}),
        );
    }
    batch.push(request(2, "server/discover", json!({})));
    let input = batch
        .iter()
        .map(Value::to_string)
        .collect::<Vec<_>>()
        .join("\n")
        + "\n";
    let mut output = Output(Vec::new(), Some(wait));
    server
        .serve(Cursor::new(input).chain(End(release)), &mut output)
        .unwrap();
    let replies: Vec<Value> = serde_json::Deserializer::from_slice(&output.0)
        .into_iter()
        .map(Result::unwrap)
        .collect();
    assert_eq!(backend.hello_count(), 0);
    assert_eq!(replies.len(), 18);
    assert!(
        replies
            .iter()
            .any(|r| r["id"] == 19 && r["error"]["code"] == 1)
    );
    assert_eq!(replies.last().unwrap()["id"], 2);
    assert_eq!(
        replies.last().unwrap()["result"]["supportedVersions"],
        json!([protocol_version()])
    );
}

#[test]
fn editor_defined_tool_round_trips_without_bridge_registration() {
    let base = TempDir::new("mmcp-dynamic");
    let runtime = base.path().join("rt");
    let _backend = FakeBeamServer::start(&runtime, "extension", "read_only", None);
    let server = bridge_at(&runtime);
    let replies = exchange(
        &server,
        &[
            request(1, "tools/list", json!({})),
            call(
                2,
                "extension.visit",
                json!({"core_instance_id":"extension","row":"exact"}),
            ),
        ],
    );
    let offered = tools_for_mode("read_only", "extension")
        .into_iter()
        .find(|tool| tool["name"] == "extension.visit")
        .unwrap();
    assert!(
        replies[0]["result"]["tools"]
            .as_array()
            .unwrap()
            .contains(&offered)
    );
    assert_eq!(
        replies[1]["result"]["structuredContent"],
        json!({"instance":"extension","tool":"extension.visit","args":{"row":"exact"}})
    );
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

    let replies = exchange(
        &srv,
        &[
            request(1, "tools/list", json!({})),
            call(2, "list_instances", json!({})),
            call(3, "select_instance", json!({"core_instance_id":"inst-b"})),
            request(4, "tools/list", json!({})),
            call(5, "get_context", json!({})),
            call(
                6,
                "start_session",
                json!({"core_instance_id":"inst-b","label":"review"}),
            ),
            call(
                7,
                "read_buffer",
                json!({"core_instance_id":"inst-a","path":"missing.ex"}),
            ),
            call(8, "get_context", json!({"core_instance_id":"gone"})),
        ],
    );
    assert_eq!(replies.len(), 8);
    assert!(
        !serde_json::to_string(&replies)
            .unwrap()
            .contains(&srv_b.token)
    );
    for reply in &replies {
        assert_eq!(reply["result"]["resultType"], "complete");
    }
    let catalog = &replies[0]["result"];
    assert_eq!(catalog, &replies[3]["result"]);
    assert_eq!(catalog["cacheScope"], "private");
    assert_eq!(catalog["ttlMs"], 0);
    let tools = catalog["tools"].as_array().unwrap();
    let start = tools
        .iter()
        .find(|tool| tool["name"] == "start_session")
        .unwrap();
    assert_eq!(
        start["inputSchema"]["required"],
        json!(["core_instance_id"])
    );
    assert_eq!(
        replies[1]["result"]["structuredContent"]["instances"]
            .as_array()
            .unwrap()
            .len(),
        2
    );
    assert_eq!(
        replies[2]["result"]["structuredContent"]["core_instance_id"],
        "inst-b"
    );
    let missing = decode_text_payload(&replies[4]["result"]);
    assert_eq!(missing["code"], "instance_not_selected");
    assert_eq!(missing["candidates"].as_array().unwrap().len(), 2);
    assert_eq!(
        replies[5]["result"]["structuredContent"],
        json!({"instance":"inst-b","tool":"start_session","args":{"label":"review"}})
    );
    assert_eq!(replies[6]["result"]["isError"], true);
    assert_eq!(
        decode_text_payload(&replies[6]["result"])["code"],
        "not_found"
    );
    assert_eq!(
        decode_text_payload(&replies[7]["result"])["code"],
        "instance_not_found"
    );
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

    let help = |id, instance: &str| {
        call(
            id,
            "minga_help",
            json!({"core_instance_id":instance,"query":"Minga.Config.command/3"}),
        )
    };
    let replies = exchange(
        &server,
        &[
            help(1, "older-host"),
            help(2, "help-build-a"),
            help(3, "help-build-b"),
            help(4, "help-build-a"),
        ],
    );
    assert_eq!(replies[0]["error"]["code"], -32602);
    assert_eq!(
        replies[1]["result"]["structuredContent"]["instance"],
        "help-build-a"
    );
    assert_eq!(
        replies[2]["result"]["structuredContent"]["instance"],
        "help-build-b"
    );
    assert_eq!(
        replies[3]["result"]["structuredContent"]["instance"],
        "help-build-a"
    );

    b.stop_after_one.store(true, Ordering::SeqCst);
    let replies = exchange(&server, &[help(5, "help-build-b"), help(6, "help-build-a")]);
    assert_eq!(
        decode_text_payload(&replies[0]["result"])["code"],
        "server_stopped"
    );
    assert_eq!(
        replies[1]["result"]["structuredContent"]["instance"],
        "help-build-a"
    );
}

#[test]
fn stopped_startup_instance_is_not_retargeted() {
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

    let replies = exchange(
        &srv,
        &[
            call(1, "get_context", json!({"core_instance_id":"cl-inst"})),
            call(2, "get_context", json!({})),
        ],
    );
    assert_eq!(
        decode_text_payload(&replies[0]["result"])["code"],
        "server_stopped"
    );
    assert_eq!(
        decode_text_payload(&replies[1]["result"])["code"],
        "instance_not_selected"
    );
    assert_eq!(srv.attached_instance_id(), None);
}

#[test]
fn an_incompatible_editor_does_not_hide_other_editors_or_accept_calls() {
    for response in [
        r#"{"version":1,"type":"hello_ok","ok":true,"core_instance_id":"direct","tools":[{"name":"old_only"}]}"#,
        r#"{"version":1,"type":"error","ok":false,"code":"invalid_request"}"#,
    ] {
        let base = TempDir::new("mmcp-direct");
        let runtime = base.path().join("rt");
        let _live = FakeBeamServer::start(&runtime, "live", "sessions", None);
        let srv = FakeBeamServer::start(&runtime, "direct", "read_only", None);
        srv.stop_accepting();
        fs::remove_file(&srv.socket_path).unwrap();
        let listener = bind_unix_listener(&srv.socket_path);
        let peer = thread::spawn(move || {
            let mut connections = listener.incoming().filter_map(|stream| {
                let mut stream = stream.unwrap();
                read_frame(&mut stream).ok().map(|_| stream)
            });
            for _ in 0..2 {
                let mut stream = connections.next().unwrap();
                write_frame(&mut stream, response.as_bytes()).unwrap();
                assert_eq!(stream.read(&mut [0]).unwrap(), 0);
            }
        });

        let replies = exchange(
            &bridge_at(&runtime),
            &[
                request(1, "tools/list", json!({})),
                call(2, "get_context", json!({"core_instance_id": "direct"})),
            ],
        );
        let tools = replies[0]["result"]["tools"].as_array().unwrap();
        assert!(tools.iter().any(|t| t["name"] == "list_instances"));
        assert!(tools.iter().any(|t| t["name"] == "start_session"));
        assert!(!tools.iter().any(|t| t["name"] == "old_only"));
        let error = decode_text_payload(&replies[1]["result"]);
        assert_eq!(error["code"], "connection_failed");
        assert!(error["message"].as_str().unwrap().contains("restart"));
        peer.join().unwrap();
    }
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
