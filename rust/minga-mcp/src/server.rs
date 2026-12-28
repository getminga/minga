#![forbid(unsafe_code)]

//! MCP JSON-RPC stdio server supporting newline and Content-Length framing.

use std::io::{self, BufRead, BufReader, Read, Write};
use std::path::Path;
use std::sync::{Arc, Mutex};

use serde::Deserialize;
use serde_json::{Map, Value, json};

use crate::client::{Client, ToolDefinition};
use crate::discovery::{
    Candidate, DiscoveredInstance, SelectOptions, SelectionError, candidates_from, canonical_path,
    discover, filter_by_workspace, resolve_runtime_dir, select_explicit_descriptor, select_startup,
};

/// `minga-mcp` binary version.
pub const VERSION: &str = "0.1.0";

/// Bounds a single incoming MCP JSON-RPC line or Content-Length payload.
pub const MAX_STDIO_MESSAGE_BYTES: usize = 256 * 1024;

const DEFAULT_MCP_PROTOCOL: &str = "2025-11-25";

const SUPPORTED_MCP_PROTOCOLS: &[&str] = &["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];

const KNOWN_MINGA_TOOLS: &[&str] = &[
    "minga_help",
    "get_context",
    "read_buffer",
    "list_diagnostics",
    "get_messages",
    "open_location",
    "start_session",
    "send_prompt",
    "read_turn",
    "cancel_turn",
    "clear_session",
    "close_session",
    "list_sessions",
    "read_screen",
    "run_command",
];

/// Configures the `minga-mcp` bridge server.
#[derive(Clone, Debug, Default)]
pub struct Options {
    pub select: SelectOptions,
    pub strict: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FramingMode {
    Newline,
    ContentLength,
}

#[derive(Debug)]
enum ReadMessageError {
    Eof,
    MessageTooLarge,
    Io(io::Error),
}

impl From<io::Error> for ReadMessageError {
    fn from(err: io::Error) -> Self {
        Self::Io(err)
    }
}

#[derive(Deserialize)]
struct JsonRpcEnvelope {
    #[serde(default)]
    jsonrpc: String,
    #[serde(default)]
    method: String,
    #[serde(default)]
    params: Option<Value>,
}

struct RpcErr {
    code: i64,
    message: &'static str,
}

/// Serves MCP JSON-RPC over stdio and proxies tool calls to an authenticated Minga BEAM instance.
pub struct Server {
    opts: Options,
    euid: u32,
    client: Mutex<Option<Arc<Client>>>,
    write_mu: Mutex<()>,
}

impl Server {
    /// Creates a `Server` with the given startup selection options and effective UID.
    #[must_use]
    pub fn new(opts: Options, euid: u32) -> Self {
        Self {
            opts,
            euid,
            client: Mutex::new(None),
            write_mu: Mutex::new(()),
        }
    }

    /// Performs startup discovery and optional strict attachment before serving stdio.
    pub fn init(&self) -> Result<(), SelectionError> {
        let (inst, candidates) = match select_startup(&self.opts.select, self.euid) {
            Ok(pair) => pair,
            Err(sel_err) => {
                if self.opts.strict {
                    return Err(sel_err);
                }
                return Ok(());
            }
        };

        let client = match Client::connect(inst, self.euid) {
            Ok(client) => client,
            Err(err) => {
                if self.opts.strict {
                    let runtime_dir = resolve_runtime_dir(&self.opts.select.runtime_dir, self.euid);
                    return Err(SelectionError {
                        code: "connection_failed".to_string(),
                        message: err.to_string(),
                        runtime_dir,
                        candidates,
                    });
                }
                return Ok(());
            }
        };

        let mut guard = self.client.lock().expect("server client mutex poisoned");
        *guard = Some(Arc::new(client));
        Ok(())
    }

    /// Closes any active backend connection.
    pub fn close(&self) {
        let client = {
            let mut guard = self.client.lock().expect("server client mutex poisoned");
            guard.take()
        };
        if let Some(c) = client {
            c.close();
        }
    }

    /// Returns the currently attached `core_instance_id`, or `None` if unattached.
    #[must_use]
    pub fn attached_instance_id(&self) -> Option<String> {
        let guard = self.client.lock().expect("server client mutex poisoned");
        guard
            .as_ref()
            .map(|c| c.instance().desc.core_instance_id.clone())
    }

    /// Processes MCP JSON-RPC requests from `input` and writes responses to `out` until EOF.
    pub fn serve(&self, input: impl Read, out: &mut dyn Write) -> io::Result<()> {
        let mut reader = BufReader::with_capacity(64 * 1024, input);
        self.serve_buffered(&mut reader, out)
    }

    /// Processes MCP JSON-RPC requests from a buffered reader and writes responses to `out` until EOF.
    pub fn serve_buffered(&self, reader: &mut impl BufRead, out: &mut dyn Write) -> io::Result<()> {
        loop {
            let (payload, mode) = match read_mcp_message(reader) {
                Ok(pair) => pair,
                Err(ReadMessageError::Eof) => return Ok(()),
                Err(ReadMessageError::MessageTooLarge) => {
                    let _ = self.write_jsonrpc_error(
                        out,
                        FramingMode::Newline,
                        &Value::Null,
                        -32700,
                        "message_too_large",
                    );
                    continue;
                }
                Err(ReadMessageError::Io(err)) => return Err(err),
            };

            if trim_ascii_whitespace(&payload).is_empty() {
                continue;
            }
            self.handle_raw_message(out, mode, &payload);
        }
    }

    fn handle_raw_message(&self, out: &mut dyn Write, mode: FramingMode, payload: &[u8]) {
        let Ok(Value::Object(raw_map)) = serde_json::from_slice::<Value>(payload) else {
            // Check whether it was valid JSON (non-object) vs invalid JSON.
            let is_valid_json = serde_json::from_slice::<Value>(payload).is_ok();
            if is_valid_json {
                let _ =
                    self.write_jsonrpc_error(out, mode, &Value::Null, -32600, "invalid_request");
            } else {
                let _ = self.write_jsonrpc_error(out, mode, &Value::Null, -32700, "parse_error");
            }
            return;
        };

        let Ok(req) = serde_json::from_slice::<JsonRpcEnvelope>(payload) else {
            let _ = self.write_jsonrpc_error(out, mode, &Value::Null, -32600, "invalid_request");
            return;
        };
        if req.jsonrpc != "2.0" || req.method.is_empty() {
            let _ = self.write_jsonrpc_error(out, mode, &Value::Null, -32600, "invalid_request");
            return;
        }

        // JSON-RPC notifications omit "id" and must not receive a response.
        let Some(raw_id) = raw_map.get("id") else {
            return;
        };

        let params: Map<String, Value> = match req.params {
            None | Some(Value::Null) => Map::new(),
            Some(Value::Object(map)) => map,
            Some(_) => {
                let _ = self.write_jsonrpc_error(out, mode, raw_id, -32602, "invalid_params");
                return;
            }
        };

        match req.method.as_str() {
            "initialize" => {
                let _ = self.write_jsonrpc_result(out, mode, raw_id, &handle_initialize(&params));
            }
            "ping" => {
                let _ = self.write_jsonrpc_result(out, mode, raw_id, &json!({}));
            }
            "tools/list" => {
                let _ = self.write_jsonrpc_result(out, mode, raw_id, &self.handle_tools_list());
            }
            "tools/call" => match self.handle_tools_call(&params) {
                Ok(res) => {
                    let _ = self.write_jsonrpc_result(out, mode, raw_id, &res);
                }
                Err(rpc_err) => {
                    let _ =
                        self.write_jsonrpc_error(out, mode, raw_id, rpc_err.code, rpc_err.message);
                }
            },
            _ => {
                let _ = self.write_jsonrpc_error(out, mode, raw_id, -32601, "method_not_found");
            }
        }
    }

    fn handle_tools_list(&self) -> Value {
        let mut tools = local_bridge_tool_definitions();
        let client = {
            let guard = self.client.lock().expect("server client mutex poisoned");
            guard.clone()
        };

        if let Some(client) = client {
            let remote_tools = match client.list_tools() {
                Ok(list) => list,
                Err(err) => {
                    if err.detach {
                        self.detach_client(&client);
                        Vec::new()
                    } else {
                        client.cached_tools()
                    }
                }
            };
            tools.extend(remote_tools);
        }

        json!({ "tools": tools })
    }

    fn handle_tools_call(&self, params: &Map<String, Value>) -> Result<Value, RpcErr> {
        let Some(name) = params.get("name").and_then(Value::as_str) else {
            return Err(RpcErr {
                code: -32602,
                message: "invalid_params",
            });
        };
        if name.is_empty() {
            return Err(RpcErr {
                code: -32602,
                message: "invalid_params",
            });
        }

        let args: Map<String, Value> = match params.get("arguments") {
            None | Some(Value::Null) => Map::new(),
            Some(Value::Object(map)) => map.clone(),
            Some(_) => {
                return Err(RpcErr {
                    code: -32602,
                    message: "invalid_params",
                });
            }
        };

        match name {
            "list_instances" => return Ok(self.call_list_instances(&args)),
            "select_instance" => return Ok(self.call_select_instance(&args)),
            _ => {}
        }

        let client = {
            let guard = self.client.lock().expect("server client mutex poisoned");
            guard.clone()
        };

        let Some(client) = client else {
            if KNOWN_MINGA_TOOLS.contains(&name) {
                let candidates = self.discover_candidates_best_effort();
                return Ok(tool_error_result(&json!({
                    "code": "instance_not_selected",
                    "message": "no Minga instance selected; call list_instances or select_instance",
                    "candidates": candidates,
                })));
            }
            return Ok(tool_error_result(&json!({
                "code": "unknown_tool",
                "message": "unknown tool",
            })));
        };

        match client.call_tool(name, &args) {
            Ok(result) => {
                let text = serde_json::to_string(&result).unwrap_or_else(|_| "{}".to_string());
                Ok(json!({
                    "content": [
                        { "type": "text", "text": text }
                    ],
                    "structuredContent": result,
                }))
            }
            Err(err) => {
                if err.detach {
                    self.detach_client(&client);
                }
                Ok(tool_error_result(&json!({
                    "code": err.code,
                    "message": err.message,
                })))
            }
        }
    }

    fn call_list_instances(&self, args: &Map<String, Value>) -> Value {
        if !args.is_empty() {
            return tool_error_result(&json!({
                "code": "invalid_arguments",
                "message": "list_instances accepts no arguments",
            }));
        }
        let runtime_dir = resolve_runtime_dir(&self.opts.select.runtime_dir, self.euid);
        let instances = match discover(Path::new(&runtime_dir), self.euid) {
            Ok(list) => list,
            Err(err) => {
                return tool_error_result(&json!({
                    "code": "discovery_failed",
                    "message": err.to_string(),
                    "runtime_dir": runtime_dir,
                }));
            }
        };
        let candidates = candidates_from(&instances);
        let attached_id = self.attached_instance_id();
        tool_success_result(&json!({
            "attached_core_instance_id": attached_id,
            "runtime_dir": runtime_dir,
            "instances": candidates,
        }))
    }

    fn call_select_instance(&self, args: &Map<String, Value>) -> Value {
        for key in args.keys() {
            if key != "core_instance_id" && key != "descriptor" && key != "project" {
                return tool_error_result(&json!({
                    "code": "invalid_arguments",
                    "message": format!("unknown argument {key:?}"),
                }));
            }
        }

        let instance_id = match optional_non_empty_string_arg(args, "core_instance_id") {
            Ok(v) => v,
            Err(msg) => {
                return tool_error_result(&json!({ "code": "invalid_arguments", "message": msg }));
            }
        };
        let descriptor_path = match optional_non_empty_string_arg(args, "descriptor") {
            Ok(v) => v,
            Err(msg) => {
                return tool_error_result(&json!({ "code": "invalid_arguments", "message": msg }));
            }
        };
        let project_path = match optional_non_empty_string_arg(args, "project") {
            Ok(v) => v,
            Err(msg) => {
                return tool_error_result(&json!({ "code": "invalid_arguments", "message": msg }));
            }
        };

        let runtime_dir = resolve_runtime_dir(&self.opts.select.runtime_dir, self.euid);
        let inst = match select_for_tool(
            &runtime_dir,
            self.euid,
            &instance_id,
            &descriptor_path,
            &project_path,
        ) {
            Ok(inst) => inst,
            Err(sel_err) => {
                return tool_error_result(&json!({
                    "code": sel_err.code,
                    "message": sel_err.message,
                    "runtime_dir": sel_err.runtime_dir,
                    "candidates": sel_err.candidates,
                }));
            }
        };

        let new_client = match Client::connect(inst.clone(), self.euid) {
            Ok(c) => Arc::new(c),
            Err(err) => {
                return tool_error_result(&json!({
                    "code": "connection_failed",
                    "message": err.to_string(),
                }));
            }
        };

        let mut tool_names = Vec::with_capacity(new_client.cached_tools().len() + 2);
        tool_names.push("list_instances".to_string());
        tool_names.push("select_instance".to_string());
        for t in new_client.cached_tools() {
            tool_names.push(t.name);
        }

        let old_client = {
            let mut guard = self.client.lock().expect("server client mutex poisoned");
            guard.replace(new_client)
        };
        if let Some(old) = old_client {
            old.close();
        }

        tool_success_result(&json!({
            "attached": true,
            "core_instance_id": inst.desc.core_instance_id,
            "mode": inst.desc.mode,
            "platform": inst.desc.platform,
            "workspace_root": inst.desc.workspace_root,
            "pid": inst.desc.pid,
            "tools": tool_names,
        }))
    }

    fn detach_client(&self, target: &Arc<Client>) {
        let to_close = {
            let mut guard = self.client.lock().expect("server client mutex poisoned");
            if guard.as_ref().is_some_and(|c| Arc::ptr_eq(c, target)) {
                guard.take()
            } else {
                None
            }
        };
        if let Some(c) = to_close {
            c.close();
        }
    }

    fn discover_candidates_best_effort(&self) -> Vec<Candidate> {
        let runtime_dir = resolve_runtime_dir(&self.opts.select.runtime_dir, self.euid);
        match discover(Path::new(&runtime_dir), self.euid) {
            Ok(instances) => candidates_from(&instances),
            Err(_) => Vec::new(),
        }
    }

    fn write_jsonrpc_result(
        &self,
        out: &mut dyn Write,
        mode: FramingMode,
        id: &Value,
        result: &Value,
    ) -> io::Result<()> {
        let payload = json!({
            "jsonrpc": "2.0",
            "id": id,
            "result": result,
        });
        self.write_mcp_payload(out, mode, &payload)
    }

    fn write_jsonrpc_error(
        &self,
        out: &mut dyn Write,
        mode: FramingMode,
        id: &Value,
        code: i64,
        message: &str,
    ) -> io::Result<()> {
        let payload = json!({
            "jsonrpc": "2.0",
            "id": id,
            "error": {
                "code": code,
                "message": message,
            },
        });
        self.write_mcp_payload(out, mode, &payload)
    }

    fn write_mcp_payload(
        &self,
        out: &mut dyn Write,
        mode: FramingMode,
        payload: &Value,
    ) -> io::Result<()> {
        let encoded = serde_json::to_vec(payload)
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
        let _guard = self.write_mu.lock().expect("server write mutex poisoned");
        match mode {
            FramingMode::ContentLength => {
                let header = format!("Content-Length: {}\r\n\r\n", encoded.len());
                out.write_all(header.as_bytes())?;
                out.write_all(&encoded)?;
            }
            FramingMode::Newline => {
                out.write_all(&encoded)?;
                out.write_all(b"\n")?;
            }
        }
        out.flush()
    }
}

fn handle_initialize(params: &Map<String, Value>) -> Value {
    let proto = params
        .get("protocolVersion")
        .and_then(Value::as_str)
        .filter(|asked| SUPPORTED_MCP_PROTOCOLS.contains(asked))
        .unwrap_or(DEFAULT_MCP_PROTOCOL);

    json!({
        "protocolVersion": proto,
        "capabilities": {
            "tools": {},
        },
        "serverInfo": {
            "name": "minga-mcp",
            "version": VERSION,
        },
    })
}

fn local_bridge_tool_definitions() -> Vec<ToolDefinition> {
    vec![
        ToolDefinition {
            name: "list_instances".to_string(),
            description: "List live local Minga editor instances available for MCP attachment."
                .to_string(),
            input_schema: json!({
                "type": "object",
                "additionalProperties": false,
                "properties": {}
            }),
        },
        ToolDefinition {
            name: "select_instance".to_string(),
            description: "Attach to a specific live Minga instance by core_instance_id, descriptor path, or unique workspace_root project path.".to_string(),
            input_schema: json!({
                "type": "object",
                "additionalProperties": false,
                "properties": {
                    "core_instance_id": { "type": "string", "minLength": 1 },
                    "descriptor": { "type": "string", "minLength": 1 },
                    "project": { "type": "string", "minLength": 1 }
                }
            }),
        },
    ]
}

fn select_for_tool(
    runtime_dir: &str,
    euid: u32,
    instance_id: &str,
    descriptor_path: &str,
    project_path: &str,
) -> Result<DiscoveredInstance, SelectionError> {
    if !descriptor_path.is_empty() {
        let (inst, candidates) = select_explicit_descriptor(
            &SelectOptions {
                instance_id: instance_id.to_string(),
                descriptor_path: descriptor_path.to_string(),
                runtime_dir: runtime_dir.to_string(),
                ..SelectOptions::default()
            },
            runtime_dir,
            euid,
        )?;
        if !project_path.is_empty() {
            let matches_project = canonical_path(project_path)
                .is_ok_and(|canon| inst.canonical_workspace_root == canon);
            if !matches_project {
                return Err(SelectionError {
                    code: "project_mismatch".to_string(),
                    message: format!(
                        "descriptor workspace_root does not match project {project_path:?}"
                    ),
                    runtime_dir: runtime_dir.to_string(),
                    candidates,
                });
            }
        }
        return Ok(inst);
    }

    let all = discover(Path::new(runtime_dir), euid).map_err(|err| SelectionError {
        code: "discovery_failed".to_string(),
        message: err.to_string(),
        runtime_dir: runtime_dir.to_string(),
        candidates: Vec::new(),
    })?;
    let all_candidates = candidates_from(&all);

    if !instance_id.is_empty() {
        if let Some(inst) = all
            .into_iter()
            .find(|i| i.desc.core_instance_id == instance_id)
        {
            if !project_path.is_empty() {
                let matches_project = canonical_path(project_path)
                    .is_ok_and(|canon| inst.canonical_workspace_root == canon);
                if !matches_project {
                    return Err(SelectionError {
                        code: "project_mismatch".to_string(),
                        message: format!(
                            "instance {instance_id:?} workspace_root does not match project {project_path:?}"
                        ),
                        runtime_dir: runtime_dir.to_string(),
                        candidates: all_candidates,
                    });
                }
            }
            return Ok(inst);
        }
        return Err(SelectionError {
            code: "instance_not_found".to_string(),
            message: format!("no live Minga instance with core_instance_id {instance_id:?}"),
            runtime_dir: runtime_dir.to_string(),
            candidates: all_candidates,
        });
    }

    if !project_path.is_empty() {
        let canonical_project = canonical_path(project_path).map_err(|err| SelectionError {
            code: "invalid_project".to_string(),
            message: format!("cannot resolve project path {project_path:?}: {err}"),
            runtime_dir: runtime_dir.to_string(),
            candidates: all_candidates.clone(),
        })?;
        let matches = filter_by_workspace(all, &canonical_project);
        if matches.len() == 1 {
            return Ok(matches.into_iter().next().unwrap());
        }
        if matches.len() > 1 {
            let match_candidates = candidates_from(&matches);
            return Err(SelectionError {
                code: "ambiguous_instance".to_string(),
                message: format!(
                    "multiple Minga instances match project {canonical_project}; select by core_instance_id or descriptor"
                ),
                runtime_dir: runtime_dir.to_string(),
                candidates: match_candidates,
            });
        }
        return Err(SelectionError {
            code: "project_not_matched".to_string(),
            message: format!("no live Minga instance matches project {canonical_project}"),
            runtime_dir: runtime_dir.to_string(),
            candidates: all_candidates,
        });
    }

    if all.len() == 1 {
        return Ok(all.into_iter().next().unwrap());
    }
    if all.is_empty() {
        return Err(SelectionError {
            code: "no_live_instances".to_string(),
            message: "no live Minga instances found".to_string(),
            runtime_dir: runtime_dir.to_string(),
            candidates: Vec::new(),
        });
    }
    Err(SelectionError {
        code: "ambiguous_instance".to_string(),
        message:
            "multiple Minga instances are running; pass core_instance_id, descriptor, or project"
                .to_string(),
        runtime_dir: runtime_dir.to_string(),
        candidates: all_candidates,
    })
}

fn optional_non_empty_string_arg(args: &Map<String, Value>, key: &str) -> Result<String, String> {
    match args.get(key) {
        None | Some(Value::Null) => Ok(String::new()),
        Some(Value::String(s)) if !s.is_empty() => Ok(s.clone()),
        Some(_) => Err(format!("{key} must be a non-empty string")),
    }
}

fn tool_success_result(payload: &Value) -> Value {
    let raw = serde_json::to_string(payload).unwrap_or_else(|_| "{}".to_string());
    json!({
        "content": [
            { "type": "text", "text": raw }
        ],
        "structuredContent": payload,
    })
}

fn tool_error_result(payload: &Value) -> Value {
    let raw = serde_json::to_string(payload).unwrap_or_else(|_| "{}".to_string());
    json!({
        "isError": true,
        "content": [
            { "type": "text", "text": raw }
        ],
    })
}

/// Reads one MCP stdio message (either newline-delimited JSON or Content-Length framed).
pub fn read_mcp_message_for_test(
    reader: &mut impl BufRead,
) -> Result<(Vec<u8>, FramingMode), io::Error> {
    match read_mcp_message(reader) {
        Ok(pair) => Ok(pair),
        Err(ReadMessageError::Eof) => Err(io::Error::new(io::ErrorKind::UnexpectedEof, "eof")),
        Err(ReadMessageError::MessageTooLarge) => Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "message too large",
        )),
        Err(ReadMessageError::Io(e)) => Err(e),
    }
}

fn read_mcp_message(reader: &mut impl BufRead) -> Result<(Vec<u8>, FramingMode), ReadMessageError> {
    // Skip blank leading lines cleanly in newline mode.
    loop {
        let buf = reader.fill_buf()?;
        if buf.is_empty() {
            return Err(ReadMessageError::Eof);
        }
        if buf[0] == b'\r' || buf[0] == b'\n' {
            reader.consume(1);
            continue;
        }
        break;
    }

    let line = read_bounded_line(reader, MAX_STDIO_MESSAGE_BYTES)?;
    let trimmed = trim_ascii_whitespace(&line).to_vec();
    if !trimmed.is_empty() && trimmed[0] != b'{' && has_content_length_prefix(&trimmed) {
        let payload = read_content_length_body(reader, &trimmed)?;
        return Ok((payload, FramingMode::ContentLength));
    }

    Ok((trimmed, FramingMode::Newline))
}

fn has_content_length_prefix(line: &[u8]) -> bool {
    const PREFIX: &[u8] = b"content-length:";
    line.len() >= PREFIX.len() && line[..PREFIX.len()].eq_ignore_ascii_case(PREFIX)
}

fn read_content_length_body(
    reader: &mut impl BufRead,
    first_header: &[u8],
) -> Result<Vec<u8>, ReadMessageError> {
    let mut content_length: Option<usize> = None;

    let parse_header_line =
        |line_bytes: &[u8], out_len: &mut Option<usize>| -> Result<(), ReadMessageError> {
            let Ok(line) = std::str::from_utf8(line_bytes) else {
                return Ok(());
            };
            let Some(idx) = line.find(':') else {
                return Ok(());
            };
            let name = line[..idx].trim();
            let val = line[idx + 1..].trim();
            if name.eq_ignore_ascii_case("Content-Length") {
                let Ok(n) = val.parse::<usize>() else {
                    return Err(ReadMessageError::MessageTooLarge);
                };
                if n == 0 || n > MAX_STDIO_MESSAGE_BYTES {
                    return Err(ReadMessageError::MessageTooLarge);
                }
                *out_len = Some(n);
            }
            Ok(())
        };

    parse_header_line(first_header, &mut content_length)?;

    loop {
        let line = read_bounded_line(reader, 16 * 1024)?;
        let stripped = line.strip_suffix(b"\n").unwrap_or(&line);
        let stripped = stripped.strip_suffix(b"\r").unwrap_or(stripped);
        if stripped.is_empty() {
            break;
        }
        parse_header_line(stripped, &mut content_length)?;
    }

    let Some(len) = content_length else {
        return Err(ReadMessageError::MessageTooLarge);
    };
    if len == 0 || len > MAX_STDIO_MESSAGE_BYTES {
        return Err(ReadMessageError::MessageTooLarge);
    }

    let mut body = vec![0u8; len];
    reader.read_exact(&mut body).map_err(|e| {
        if e.kind() == io::ErrorKind::UnexpectedEof {
            ReadMessageError::Eof
        } else {
            ReadMessageError::Io(e)
        }
    })?;
    Ok(body)
}

fn read_bounded_line(
    reader: &mut impl BufRead,
    max_bytes: usize,
) -> Result<Vec<u8>, ReadMessageError> {
    let mut buf = Vec::new();
    loop {
        let avail = reader.fill_buf()?;
        if avail.is_empty() {
            if buf.is_empty() {
                return Err(ReadMessageError::Eof);
            }
            return Ok(buf);
        }

        if let Some(nl_pos) = avail.iter().position(|&b| b == b'\n') {
            let chunk = &avail[..=nl_pos];
            if buf.len() + chunk.len() > max_bytes {
                reader.consume(nl_pos + 1);
                return Err(ReadMessageError::MessageTooLarge);
            }
            buf.extend_from_slice(chunk);
            reader.consume(nl_pos + 1);
            return Ok(buf);
        }

        let len = avail.len();
        if buf.len() + len > max_bytes {
            reader.consume(len);
            drain_line(reader)?;
            return Err(ReadMessageError::MessageTooLarge);
        }
        buf.extend_from_slice(avail);
        reader.consume(len);
    }
}

fn drain_line(reader: &mut impl BufRead) -> io::Result<()> {
    loop {
        let avail = reader.fill_buf()?;
        if avail.is_empty() {
            return Ok(());
        }
        if let Some(nl_pos) = avail.iter().position(|&b| b == b'\n') {
            reader.consume(nl_pos + 1);
            return Ok(());
        }
        let len = avail.len();
        reader.consume(len);
    }
}

fn trim_ascii_whitespace(bytes: &[u8]) -> &[u8] {
    let start = bytes
        .iter()
        .position(|b| !b.is_ascii_whitespace())
        .unwrap_or(bytes.len());
    let end = bytes
        .iter()
        .rposition(|b| !b.is_ascii_whitespace())
        .map_or(start, |idx| idx + 1);
    &bytes[start..end]
}
