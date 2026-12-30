#![forbid(unsafe_code)]

//! Stateless MCP tools backed by authenticated Minga instances.

mod stdio;

use std::collections::BTreeMap;
use std::path::Path;
use std::sync::{Arc, Mutex};

use serde_json::{Map, Value, json};

use crate::client::{Cancellation, Client, ConnectError, ToolDefinition};
use crate::discovery::{
    Candidate, DiscoveredInstance, SelectOptions, SelectionError, candidates_from, canonical_path,
    discover, filter_by_workspace, resolve_runtime_dir, select_explicit_descriptor, select_startup,
};

/// `minga-mcp` binary version.
pub const VERSION: &str = "0.1.0";

/// Bounds a single incoming MCP JSON-RPC line.
pub const MAX_STDIO_MESSAGE_BYTES: usize = 256 * 1024;

// Discovery must work before an editor is running. Embed the editor's bootstrap catalog.
#[derive(serde::Deserialize)]
struct Discovery {
    #[serde(rename = "protocolVersion")]
    protocol_version: String,
    instructions: String,
    tools: Vec<ToolDefinition>,
}

static DISCOVERY: std::sync::LazyLock<Discovery> = std::sync::LazyLock::new(|| {
    serde_json::from_str(include_str!("../../../lib/mcp/bridge.json"))
        .expect("Minga MCP discovery catalog")
});

/// Configures the `minga-mcp` bridge server.
#[derive(Clone, Debug, Default)]
pub struct Options {
    pub select: SelectOptions,
    pub strict: bool,
}

/// Serves MCP JSON-RPC over stdio and proxies tool calls to an authenticated Minga BEAM instance.
pub struct Server {
    opts: Options,
    euid: u32,
    client: Mutex<Option<Arc<Client>>>,
}

impl Server {
    /// Creates a `Server` with the given startup selection options and effective UID.
    #[must_use]
    pub fn new(opts: Options, euid: u32) -> Self {
        Self {
            opts,
            euid,
            client: Mutex::new(None),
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

    fn startup_client(&self) -> Option<Arc<Client>> {
        self.client
            .lock()
            .expect("server client mutex poisoned")
            .clone()
    }

    // Catalog membership depends on the live editors, never on the last call.
    // Only the explicitly named editor receives a tool invocation.
    fn handle_tools_list(&self, cancellation: &Cancellation) -> Result<Value, Value> {
        let runtime_dir = resolve_runtime_dir(&self.opts.select.runtime_dir, self.euid);
        let mut definitions = BTreeMap::new();
        let startup = self.startup_client();
        let mut instances = discover(Path::new(&runtime_dir), self.euid).map_err(catalog_error)?;
        if !self.opts.select.descriptor_path.is_empty() {
            match select_explicit_descriptor(&self.opts.select, &runtime_dir, self.euid) {
                Ok((instance, _)) => {
                    if !instances
                        .iter()
                        .any(|i| i.desc.core_instance_id == instance.desc.core_instance_id)
                    {
                        instances.push(instance);
                    }
                }
                Err(err)
                    if err.code == "instance_unavailable"
                        || matches!(
                            Path::new(&self.opts.select.descriptor_path).try_exists(),
                            Ok(false)
                        ) =>
                {
                    if let Some(client) = &startup {
                        self.detach_client(client);
                    }
                }
                Err(err) => return Err(catalog_error(err)),
            }
        }
        for instance in instances {
            let tools = if let Some(client) = &startup
                && client.instance().desc.core_instance_id == instance.desc.core_instance_id
            {
                client.watch(cancellation).map_err(catalog_error)?;
                let result = client.list_tools();
                cancellation.release();
                result.map_err(|err| {
                    if err.detach {
                        self.detach_client(client);
                    }
                    catalog_error(err)
                })?
            } else {
                let result = Client::connect_for(instance, self.euid, Some(cancellation));
                cancellation.release();
                match result {
                    Ok(client) => client.cached_tools(),
                    Err(ConnectError::IncompatibleCatalog) => continue,
                    Err(err) => return Err(catalog_error(err)),
                }
            };
            for tool in tools {
                definitions.entry(tool.name.clone()).or_insert(tool);
            }
        }
        let tools: Vec<_> = DISCOVERY.tools.iter().chain(definitions.values()).collect();
        Ok(json!({"tools": tools, "ttlMs": 0, "cacheScope": "private"}))
    }

    fn handle_tools_call(
        &self,
        mut params: Map<String, Value>,
        cancellation: &Cancellation,
    ) -> Result<Value, Value> {
        let args = match params.remove("arguments") {
            None => Map::new(),
            Some(Value::Object(args)) => args,
            _ => return Err(stdio::invalid_params()),
        };
        match params.get("name").and_then(Value::as_str) {
            Some("list_instances") => Ok(self.call_list_instances(&args)),
            Some("select_instance") => Ok(self.call_select_instance(&args, cancellation)),
            Some("call_descriptor_tool") => self.call_descriptor_tool(args, cancellation),
            Some(name) => self.call_editor(name, args, cancellation),
            None => Err(stdio::invalid_params()),
        }
    }

    // An explicit descriptor cannot change tools/list for the next request.
    // The fixed bridge entry exposes those tools even to clients with a frozen catalog.
    fn call_descriptor_tool(
        &self,
        mut args: Map<String, Value>,
        cancellation: &Cancellation,
    ) -> Result<Value, Value> {
        let (Some(Value::String(name)), Some(Value::Object(input))) =
            (args.remove("name"), args.remove("arguments"))
        else {
            return Err(stdio::invalid_params());
        };
        if !args.is_empty() || name.is_empty() || !input.contains_key("descriptor") {
            return Err(stdio::invalid_params());
        }
        self.call_editor(&name, input, cancellation)
    }

    fn call_editor(
        &self,
        name: &str,
        mut args: Map<String, Value>,
        cancellation: &Cancellation,
    ) -> Result<Value, Value> {
        let Some(Value::String(id)) = args.remove("core_instance_id").filter(|v| v != "") else {
            return Ok(tool_error_result(&json!({
                "code": "instance_not_selected",
                "message": "Pass core_instance_id from list_instances or select_instance",
                "candidates": self.discover_candidates_best_effort(),
            })));
        };
        let descriptor = match args.remove("descriptor") {
            None => String::new(),
            Some(Value::String(path)) if !path.is_empty() => path,
            _ => {
                return Ok(tool_error_result(
                    &json!({"code": "invalid_arguments", "message": "descriptor must be a non-empty path"}),
                ));
            }
        };
        let client = match self.startup_client() {
            Some(client)
                if descriptor.is_empty() && client.instance().desc.core_instance_id == id =>
            {
                client.watch(cancellation).map_err(catalog_error)?;
                client
            }
            _ => {
                let runtime_dir = resolve_runtime_dir(&self.opts.select.runtime_dir, self.euid);
                let inst = match select_for_tool(&runtime_dir, self.euid, &id, &descriptor, "") {
                    Ok(inst) => inst,
                    Err(err) => return Ok(selection_error(err)),
                };
                match Client::connect_for(inst, self.euid, Some(cancellation)) {
                    Ok(client) => Arc::new(client),
                    Err(err) => {
                        return Ok(tool_error_result(
                            &json!({"code": "connection_failed", "message": err.to_string()}),
                        ));
                    }
                }
            }
        };
        let result = client.call_tool(name, &args);
        cancellation.release();
        match result {
            Ok(result) => Ok(tool_success_result(&result)),
            Err(err) if err.code == "unknown_tool" => {
                Err(json!({"code": -32602, "message": "Unknown tool on this instance"}))
            }
            Err(err) => {
                if err.detach {
                    self.detach_client(&client);
                }
                Ok(tool_error_result(
                    &json!({"code": err.code, "message": err.message}),
                ))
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
        tool_success_result(&json!({
            "startup_core_instance_id": self.attached_instance_id(),
            "runtime_dir": runtime_dir,
            "instances": candidates,
        }))
    }

    fn call_select_instance(
        &self,
        args: &Map<String, Value>,
        cancellation: &Cancellation,
    ) -> Value {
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
            Err(err) => return selection_error(err),
        };

        let client = match Client::connect_for(inst, self.euid, Some(cancellation)) {
            Ok(c) => c,
            Err(err) => {
                return tool_error_result(&json!({
                    "code": "connection_failed",
                    "message": err.to_string(),
                }));
            }
        };

        let inst = client.instance();
        let tools = client.cached_tools();
        let mut selection = json!({
            "core_instance_id": inst.desc.core_instance_id,
            "mode": inst.desc.mode,
            "platform": inst.desc.platform,
            "workspace_root": inst.desc.workspace_root,
            "pid": inst.desc.pid,
            "tools": tools.iter().map(|tool| &tool.name).collect::<Vec<_>>(),
        });
        if !descriptor_path.is_empty() {
            selection["tool_definitions"] = json!(tools);
        }
        tool_success_result(&selection)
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
}

fn catalog_error(err: impl std::fmt::Display) -> Value {
    json!({"code": -32603, "message": format!("Cannot load Minga tool catalog: {err}")})
}

fn selection_error(err: SelectionError) -> Value {
    tool_error_result(&json!({
        "code": err.code, "message": err.message,
        "runtime_dir": err.runtime_dir, "candidates": err.candidates,
    }))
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
        None => Ok(String::new()),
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
