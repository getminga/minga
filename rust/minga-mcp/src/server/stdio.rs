//! MCP 2026-07-28 over newline-delimited JSON-RPC. The local BEAM socket has its own protocol.

use std::collections::HashMap;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::sync::{Arc, Mutex, mpsc};
use std::thread;

use serde_json::{Map, Value, json};

use super::{DISCOVERY, MAX_STDIO_MESSAGE_BYTES, Server, VERSION};
use crate::client::Cancellation;

const VERSION_KEY: &str = "io.modelcontextprotocol/protocolVersion";
const CAPABILITIES_KEY: &str = "io.modelcontextprotocol/clientCapabilities";

fn protocol_version() -> &'static str {
    include_str!("../../../../lib/mcp/version").trim()
}

struct Request {
    method: String,
    params: Map<String, Value>,
}

struct Job {
    id: Value,
    cancellation: Arc<Cancellation>,
    request: Request,
}

// A cancelled ID can be reused while the original BEAM operation is still settling.
type Pending = Mutex<HashMap<Value, Arc<Cancellation>>>;

// Reserve space for rejections so the reader can still accept cancellation while
// stdout is blocked. A peer that also exhausts this reserve loses the stream.
const MAX_PENDING: usize = 17;
enum Work {
    Run(Job),
    Reject(Value, Value),
}

fn enqueue(send: &mpsc::SyncSender<Work>, work: Work) -> io::Result<()> {
    send.try_send(work).map_err(|err| match err {
        mpsc::TrySendError::Full(_) => io::Error::other("MCP response backlog exhausted"),
        mpsc::TrySendError::Disconnected(_) => io::ErrorKind::BrokenPipe.into(),
    })
}

fn finish(pending: &Pending, id: &Value, cancellation: &Arc<Cancellation>) -> bool {
    let mut active = pending.lock().unwrap();
    if active
        .get(id)
        .is_some_and(|token| Arc::ptr_eq(token, cancellation))
    {
        active.remove(id);
        return true;
    }
    false
}

impl Server {
    /// Serve one stdio stream. Keep reading cancellation notifications while the worker waits on an editor.
    pub fn serve(&self, input: impl Read, out: &mut (dyn Write + Send)) -> io::Result<()> {
        let mut reader = BufReader::new(input);
        let pending = Pending::default();
        let (send, receive) = mpsc::sync_channel(2 * MAX_PENDING);
        thread::scope(|scope| {
            let worker = scope.spawn(|| -> io::Result<()> {
                for work in receive {
                    let job = match work {
                        Work::Reject(id, error) => {
                            write_response(out, id, Err(error))?;
                            continue;
                        }
                        Work::Run(job) => job,
                    };
                    if !pending
                        .lock()
                        .unwrap()
                        .get(&job.id)
                        .is_some_and(|token| Arc::ptr_eq(token, &job.cancellation))
                    {
                        continue;
                    }
                    let result = self.dispatch(job.request, &job.cancellation);
                    if finish(&pending, &job.id, &job.cancellation) {
                        write_response(out, job.id, result)?;
                    }
                }
                Ok(())
            });
            let read = read_requests(&mut reader, &pending, send);
            if read.is_err() {
                for (_, token) in pending.lock().unwrap().drain() {
                    token.cancel();
                }
            }
            worker.join().expect("MCP worker panicked")?;
            read
        })
    }

    fn dispatch(&self, request: Request, cancellation: &Cancellation) -> Result<Value, Value> {
        let Request { method, params } = request;
        let meta = params
            .get("_meta")
            .and_then(Value::as_object)
            .ok_or_else(invalid_params)?;
        let version = meta
            .get(VERSION_KEY)
            .and_then(Value::as_str)
            .ok_or_else(invalid_params)?;
        let supported = protocol_version();
        if version != supported {
            return Err(
                json!({"code": -32022, "message": "Unsupported protocol version",
                "data": {"supported": [supported], "requested": version}}),
            );
        }
        if !meta.get(CAPABILITIES_KEY).is_some_and(Value::is_object)
            || meta
                .get("io.modelcontextprotocol/clientInfo")
                .is_some_and(|info| !info["name"].is_string() || !info["version"].is_string())
        {
            return Err(invalid_params());
        }
        match method.as_str() {
            "server/discover" => Ok(json!({
                "supportedVersions": [supported], "capabilities": {"tools": {}},
                "instructions": DISCOVERY.instructions,
                "ttlMs": 0, "cacheScope": "private"
            })),
            "tools/list" if !params.contains_key("cursor") => self.handle_tools_list(cancellation),
            "tools/call" => self.handle_tools_call(params, cancellation),
            "tools/list" => Err(json!({"code": -32602, "message": "Invalid cursor"})),
            _ => Err(json!({"code": -32601, "message": "Method not found"})),
        }
    }
}

pub(super) fn invalid_params() -> Value {
    json!({"code": -32602, "message": format!("Invalid params. Include MCP {} protocolVersion and clientCapabilities in params._meta.", protocol_version())})
}

fn read_requests(
    reader: &mut impl BufRead,
    pending: &Pending,
    send: mpsc::SyncSender<Work>,
) -> io::Result<()> {
    let mut line = Vec::new();
    loop {
        line.clear();
        let length = reader
            .take(MAX_STDIO_MESSAGE_BYTES as u64 + 1)
            .read_until(b'\n', &mut line)?;
        if length == 0 {
            break;
        }
        let parsed = if length > MAX_STDIO_MESSAGE_BYTES {
            if !line.ends_with(b"\n") {
                reader.skip_until(b'\n')?;
            }
            Err(json!({"code": -32700, "message": "Message too large"}))
        } else {
            serde_json::from_slice::<Value>(&line)
                .map_err(|_| json!({"code": -32700, "message": "Parse error"}))
        };
        let mut msg = match parsed {
            Ok(value) => value,
            Err(error) => {
                enqueue(&send, Work::Reject(Value::Null, error))?;
                continue;
            }
        };
        let has_id = msg.get("id").is_some();
        let id = msg
            .get_mut("id")
            .map(Value::take)
            .filter(|id| id.is_string() || id.is_i64() || id.is_u64())
            .unwrap_or_default();
        let method = msg.get_mut("method").map(Value::take);
        let Some(Value::String(method)) =
            method.filter(|_| msg.get("jsonrpc").is_some_and(|v| v == "2.0"))
        else {
            enqueue(
                &send,
                Work::Reject(id, json!({"code": -32600, "message": "Invalid request"})),
            )?;
            continue;
        };
        if !has_id {
            if method == "notifications/cancelled"
                && let Some(cancelled) = msg.get("params").and_then(|p| p.get("requestId"))
                && let Some(token) = pending.lock().unwrap().remove(cancelled)
            {
                token.cancel();
            }
            continue;
        }
        let mut active = pending.lock().unwrap();
        if id.is_null() || active.contains_key(&id) {
            enqueue(
                &send,
                Work::Reject(
                    id,
                    json!({"code": -32600, "message": "Invalid or duplicate request ID"}),
                ),
            )?;
            continue;
        }
        if active.len() >= MAX_PENDING {
            enqueue(
                &send,
                Work::Reject(
                    id,
                    json!({"code": 1, "message": "Too many pending requests"}),
                ),
            )?;
            continue;
        }
        let params = match msg["params"].take() {
            Value::Object(params) => params,
            _ => Map::new(),
        };
        let cancellation = Arc::new(Cancellation::default());
        active.insert(id.clone(), Arc::clone(&cancellation));
        enqueue(
            &send,
            Work::Run(Job {
                id,
                cancellation,
                request: Request { method, params },
            }),
        )?;
    }
    Ok(())
}

fn write_response(out: &mut dyn Write, id: Value, result: Result<Value, Value>) -> io::Result<()> {
    let mut response = json!({"jsonrpc": "2.0"});
    if !id.is_null() {
        response["id"] = id;
    }
    match result {
        Ok(mut value) => {
            value["resultType"] = json!("complete");
            value["_meta"] = json!({"io.modelcontextprotocol/serverInfo": {"name": "minga-mcp", "version": VERSION}});
            response["result"] = value;
        }
        Err(error) => response["error"] = error,
    }
    let mut encoded = serde_json::to_vec(&response)?;
    encoded.push(b'\n');
    out.write_all(&encoded)?;
    out.flush()
}
