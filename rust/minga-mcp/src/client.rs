#![forbid(unsafe_code)]

//! Persistent, inode-pinned AF_UNIX client for a Minga BEAM MCP server.

use std::fmt;
use std::io::{self, Read, Write};
use std::net::Shutdown;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::sync::Mutex;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

use crate::discovery::{
    DiscoveredInstance, DiscoveryError, MAX_FRAME_BYTES, PROTOCOL_VERSION, validate_socket,
};

const AUTH_TIMEOUT: Duration = Duration::from_secs(10);
const CONTROL_TIMEOUT: Duration = Duration::from_secs(10);
const TOOL_CALL_TIMEOUT: Duration = Duration::from_secs(45);

/// MCP tool schema returned by `MingaEditor.MCP.Connection`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ToolDefinition {
    pub name: String,
    // Only the name is needed for routing. Preserve all editor-owned fields verbatim.
    #[serde(flatten)]
    pub fields: Map<String, Value>,
}

/// Closed-set error returned by the BEAM MCP server or socket guard.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ToolError {
    pub code: String,
    pub message: String,
    pub detach: bool,
}

impl fmt::Display for ToolError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {}", self.code, self.message)
    }
}

impl std::error::Error for ToolError {}

/// Error returned while establishing a connection and authenticating.
#[derive(Debug)]
pub enum ConnectError {
    Discovery(DiscoveryError),
    Tool(ToolError),
    IncompatibleCatalog,
    Io(io::Error),
    Protocol(String),
}

impl fmt::Display for ConnectError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Discovery(e) => write!(f, "{e}"),
            Self::Tool(e) => write!(f, "{e}"),
            Self::IncompatibleCatalog => {
                f.write_str("Incompatible editor catalog. Update and restart this Minga instance.")
            }
            Self::Io(e) => write!(f, "{e}"),
            Self::Protocol(msg) => write!(f, "{msg}"),
        }
    }
}

impl std::error::Error for ConnectError {}

impl From<DiscoveryError> for ConnectError {
    fn from(err: DiscoveryError) -> Self {
        Self::Discovery(err)
    }
}

impl From<io::Error> for ConnectError {
    fn from(err: io::Error) -> Self {
        Self::Io(err)
    }
}

#[derive(Serialize)]
struct HelloRequest<'a> {
    version: i64,
    #[serde(rename = "type")]
    req_type: &'static str,
    core_instance_id: &'a str,
    token: &'a str,
}

#[derive(Deserialize)]
struct HelloReply {
    #[serde(default)]
    version: i64,
    #[serde(rename = "type", default)]
    reply_type: String,
    #[serde(default)]
    ok: bool,
    #[serde(default)]
    core_instance_id: String,
    #[serde(default)]
    tools: Vec<ToolDefinition>,
    #[serde(default)]
    code: String,
    #[serde(default)]
    message: String,
}

#[derive(Serialize)]
struct ControlRequest<'a> {
    version: i64,
    id: &'a str,
    #[serde(rename = "type")]
    req_type: &'a str,
}

#[derive(Serialize)]
struct ToolCallRequest<'a> {
    version: i64,
    id: &'a str,
    #[serde(rename = "type")]
    req_type: &'static str,
    tool: &'a str,
    arguments: &'a Map<String, Value>,
}

#[derive(Deserialize)]
struct WireResponse {
    #[serde(rename = "type", default)]
    reply_type: String,
    #[serde(default)]
    ok: bool,
    #[serde(default)]
    result: Option<Value>,
    #[serde(default)]
    tools: Vec<ToolDefinition>,
    #[serde(default)]
    code: String,
    #[serde(default)]
    message: String,
}

/// Scoped to one stdio request. A separate socket handle can interrupt a blocked
/// read without waiting on the client state lock held by the worker.
#[derive(Default)]
pub(crate) struct Cancellation(Mutex<Active>);

#[derive(Default)]
enum Active {
    #[default]
    Idle,
    Connected(UnixStream),
    Cancelled,
}

impl Cancellation {
    pub(crate) fn cancel(&self) {
        let mut active = self.0.lock().unwrap();
        if let Active::Connected(socket) = &*active {
            let _ = socket.shutdown(Shutdown::Both);
        }
        *active = Active::Cancelled;
    }

    fn watch(&self, stream: &UnixStream) -> io::Result<()> {
        let mut active = self.0.lock().unwrap();
        if matches!(*active, Active::Cancelled) {
            return Err(io::ErrorKind::Interrupted.into());
        }
        *active = Active::Connected(stream.try_clone()?);
        Ok(())
    }

    pub(crate) fn release(&self) {
        let mut active = self.0.lock().unwrap();
        if matches!(*active, Active::Connected(_)) {
            *active = Active::Idle;
        }
    }
}

struct ClientState {
    conn: Option<UnixStream>,
    tools: Vec<ToolDefinition>,
    next_id: u64,
}

/// Persistent, authenticated, inode-pinned AF_UNIX client to one Minga instance.
pub struct Client {
    instance: DiscoveredInstance,
    euid: u32,
    state: Mutex<ClientState>,
}

impl Client {
    /// Verifies the pinned socket inode before and after connecting, authenticates with `bridge_hello`,
    /// and returns a persistent `Client`.
    pub fn connect(inst: DiscoveredInstance, euid: u32) -> Result<Self, ConnectError> {
        Self::connect_for(inst, euid, None)
    }

    pub(crate) fn connect_for(
        inst: DiscoveredInstance,
        euid: u32,
        cancellation: Option<&Cancellation>,
    ) -> Result<Self, ConnectError> {
        let socket_path = Path::new(&inst.desc.socket);
        let inode_before = validate_socket(socket_path, euid)?;
        if inode_before != inst.socket_inode {
            return Err(ConnectError::Discovery(
                DiscoveryError::SocketIdentityChanged,
            ));
        }

        let mut stream = UnixStream::connect(socket_path)?;

        // Re-verify (st_dev, st_ino) and 0o600/euid after connect before sending the bearer token.
        let inode_after = validate_socket(socket_path, euid)?;
        if inode_after != inst.socket_inode {
            return Err(ConnectError::Discovery(
                DiscoveryError::SocketIdentityChanged,
            ));
        }

        if let Some(cancellation) = cancellation {
            cancellation.watch(&stream)?;
        }
        stream.set_read_timeout(Some(AUTH_TIMEOUT))?;
        stream.set_write_timeout(Some(AUTH_TIMEOUT))?;

        let hello_payload = serde_json::to_vec(&HelloRequest {
            version: PROTOCOL_VERSION,
            req_type: "bridge_hello",
            core_instance_id: &inst.desc.core_instance_id,
            token: &inst.desc.token,
        })
        .map_err(|e| ConnectError::Protocol(format!("marshal hello: {e}")))?;

        write_frame(&mut stream, &hello_payload)?;
        let reply_bytes = read_frame(&mut stream)?;

        let _ = stream.set_read_timeout(None);
        let _ = stream.set_write_timeout(None);

        let reply: HelloReply = serde_json::from_slice(&reply_bytes)
            .map_err(|e| ConnectError::Protocol(format!("invalid bridge_hello_ok reply: {e}")))?;

        // A direct socket peer either rejects bridge_hello or supplies an unrouted hello_ok.
        if reply.reply_type == "hello_ok"
            || (reply.reply_type == "error" && reply.code == "invalid_request")
        {
            return Err(ConnectError::IncompatibleCatalog);
        }

        if reply.reply_type == "error" || !reply.ok {
            let code = if reply.code.is_empty() {
                "authentication_failed".to_string()
            } else {
                reply.code
            };
            let message = if reply.message.is_empty() {
                "authentication failed".to_string()
            } else {
                reply.message
            };
            return Err(ConnectError::Tool(ToolError {
                code,
                message,
                detach: true,
            }));
        }

        if reply.reply_type != "bridge_hello_ok"
            || reply.version != PROTOCOL_VERSION
            || reply.core_instance_id != inst.desc.core_instance_id
        {
            return Err(ConnectError::Protocol(
                "unexpected hello handshake response".to_string(),
            ));
        }

        Ok(Self {
            instance: inst,
            euid,
            state: Mutex::new(ClientState {
                conn: Some(stream),
                tools: reply.tools,
                next_id: 0,
            }),
        })
    }

    pub(crate) fn watch(&self, cancellation: &Cancellation) -> io::Result<()> {
        let guard = self.state.lock().expect("client mutex poisoned");
        cancellation.watch(guard.conn.as_ref().ok_or(io::ErrorKind::NotConnected)?)
    }

    /// Returns the connected instance metadata.
    #[must_use]
    pub fn instance(&self) -> &DiscoveredInstance {
        &self.instance
    }

    /// Returns the tools cached during `bridge_hello_ok` or the most recent `list_tools` call.
    #[must_use]
    pub fn cached_tools(&self) -> Vec<ToolDefinition> {
        let guard = self.state.lock().expect("client mutex poisoned");
        guard.tools.clone()
    }

    /// Closes the underlying AF_UNIX socket.
    pub fn close(&self) {
        let mut guard = self.state.lock().expect("client mutex poisoned");
        if let Some(stream) = guard.conn.take() {
            let _ = stream.shutdown(Shutdown::Both);
        }
    }

    fn verify_pinned_socket_locked(&self, state: &mut ClientState) -> Result<(), ToolError> {
        if state.conn.is_none() {
            return Err(ToolError {
                code: "instance_unavailable".to_string(),
                message: "connection closed".to_string(),
                detach: true,
            });
        }
        let socket_path = Path::new(&self.instance.desc.socket);
        let inode = match validate_socket(socket_path, self.euid) {
            Ok(inode) => inode,
            Err(err) => {
                if let Some(s) = state.conn.take() {
                    let _ = s.shutdown(Shutdown::Both);
                }
                let code = match err {
                    DiscoveryError::SocketInsecure(_) => "socket_security_violation",
                    _ => "instance_unavailable",
                };
                return Err(ToolError {
                    code: code.to_string(),
                    message: err.to_string(),
                    detach: true,
                });
            }
        };
        if inode != self.instance.socket_inode {
            if let Some(s) = state.conn.take() {
                let _ = s.shutdown(Shutdown::Both);
            }
            return Err(ToolError {
                code: "socket_identity_changed".to_string(),
                message: "socket inode changed after attachment; refusing request".to_string(),
                detach: true,
            });
        }
        Ok(())
    }

    /// Verifies the live authenticated BEAM connection.
    pub fn ping(&self) -> Result<(), ToolError> {
        let mut guard = self.state.lock().expect("client mutex poisoned");
        self.verify_pinned_socket_locked(&mut guard)?;

        guard.next_id += 1;
        let req_id = format!("ping-{}", guard.next_id);
        let payload = serde_json::to_vec(&ControlRequest {
            version: PROTOCOL_VERSION,
            id: &req_id,
            req_type: "ping",
        })
        .map_err(|e| ToolError {
            code: "internal_error".to_string(),
            message: e.to_string(),
            detach: false,
        })?;

        let resp = round_trip_locked(&mut guard, &payload, CONTROL_TIMEOUT)?;
        if resp.reply_type == "error" || !resp.ok {
            return Err(response_to_tool_error(resp));
        }
        if resp.reply_type != "pong" {
            return Err(ToolError {
                code: "internal_error".to_string(),
                message: "unexpected ping reply".to_string(),
                detach: false,
            });
        }
        Ok(())
    }

    /// Fetches the current tool definitions from the connected BEAM MCP server.
    pub fn list_tools(&self) -> Result<Vec<ToolDefinition>, ToolError> {
        let mut guard = self.state.lock().expect("client mutex poisoned");
        self.verify_pinned_socket_locked(&mut guard)?;

        guard.next_id += 1;
        let req_id = format!("lt-{}", guard.next_id);
        let payload = serde_json::to_vec(&ControlRequest {
            version: PROTOCOL_VERSION,
            id: &req_id,
            req_type: "list_tools",
        })
        .map_err(|e| ToolError {
            code: "internal_error".to_string(),
            message: e.to_string(),
            detach: false,
        })?;

        let resp = round_trip_locked(&mut guard, &payload, CONTROL_TIMEOUT)?;
        if resp.reply_type == "error" || !resp.ok {
            return Err(response_to_tool_error(resp));
        }
        if resp.reply_type != "tools_list" {
            return Err(ToolError {
                code: "internal_error".to_string(),
                message: "unexpected list_tools reply".to_string(),
                detach: false,
            });
        }
        guard.tools.clone_from(&resp.tools);
        Ok(resp.tools)
    }

    /// Invokes one BEAM MCP tool over the pinned authenticated connection.
    pub fn call_tool(
        &self,
        tool: &str,
        arguments: &Map<String, Value>,
    ) -> Result<Value, ToolError> {
        let mut guard = self.state.lock().expect("client mutex poisoned");
        self.verify_pinned_socket_locked(&mut guard)?;

        guard.next_id += 1;
        let req_id = format!("tc-{}", guard.next_id);
        let payload = serde_json::to_vec(&ToolCallRequest {
            version: PROTOCOL_VERSION,
            id: &req_id,
            req_type: "tool_call",
            tool,
            arguments,
        })
        .map_err(|_| ToolError {
            code: "invalid_arguments".to_string(),
            message: "failed to encode tool arguments".to_string(),
            detach: false,
        })?;

        if payload.len() > MAX_FRAME_BYTES {
            return Err(ToolError {
                code: "frame_too_large".to_string(),
                message: "request exceeds 128 KiB frame limit".to_string(),
                detach: false,
            });
        }

        let resp = round_trip_locked(&mut guard, &payload, TOOL_CALL_TIMEOUT)?;
        if resp.reply_type == "error" || !resp.ok {
            return Err(response_to_tool_error(resp));
        }
        if resp.reply_type != "tool_result" {
            return Err(ToolError {
                code: "internal_error".to_string(),
                message: "unexpected tool_call reply".to_string(),
                detach: false,
            });
        }
        Ok(resp.result.unwrap_or_else(|| Value::Object(Map::new())))
    }
}

fn round_trip_locked(
    state: &mut ClientState,
    payload: &[u8],
    timeout: Duration,
) -> Result<WireResponse, ToolError> {
    let Some(stream) = state.conn.as_mut() else {
        return Err(ToolError {
            code: "instance_unavailable".to_string(),
            message: "connection closed".to_string(),
            detach: true,
        });
    };

    if let Err(err) = stream
        .set_read_timeout(Some(timeout))
        .and_then(|()| stream.set_write_timeout(Some(timeout)))
    {
        if let Some(s) = state.conn.take() {
            let _ = s.shutdown(Shutdown::Both);
        }
        return Err(ToolError {
            code: "instance_unavailable".to_string(),
            message: err.to_string(),
            detach: true,
        });
    }

    if let Err(err) = write_frame(stream, payload) {
        if let Some(s) = state.conn.take() {
            let _ = s.shutdown(Shutdown::Both);
        }
        return Err(ToolError {
            code: "instance_unavailable".to_string(),
            message: err.to_string(),
            detach: true,
        });
    }

    let reply_bytes = match read_frame(stream) {
        Ok(bytes) => bytes,
        Err(err) => {
            if let Some(s) = state.conn.take() {
                let _ = s.shutdown(Shutdown::Both);
            }
            return Err(ToolError {
                code: "instance_unavailable".to_string(),
                message: err.to_string(),
                detach: true,
            });
        }
    };

    let _ = stream.set_read_timeout(None);
    let _ = stream.set_write_timeout(None);

    let resp: WireResponse = match serde_json::from_slice(&reply_bytes) {
        Ok(resp) => resp,
        Err(_) => {
            if let Some(s) = state.conn.take() {
                let _ = s.shutdown(Shutdown::Both);
            }
            return Err(ToolError {
                code: "internal_error".to_string(),
                message: "malformed response from Minga".to_string(),
                detach: true,
            });
        }
    };

    if resp.reply_type == "error"
        && resp.code == "server_stopped"
        && let Some(s) = state.conn.take()
    {
        let _ = s.shutdown(Shutdown::Both);
    }

    Ok(resp)
}

fn response_to_tool_error(resp: WireResponse) -> ToolError {
    let code = if resp.code.is_empty() {
        "internal_error".to_string()
    } else {
        resp.code
    };
    let message = if resp.message.is_empty() {
        code.clone()
    } else {
        resp.message
    };
    let detach =
        resp.reply_type == "error" && (code == "server_stopped" || code == "authentication_failed");
    ToolError {
        code,
        message,
        detach,
    }
}

/// Writes one 4-byte big-endian length-prefixed wire frame.
pub fn write_frame(writer: &mut impl Write, payload: &[u8]) -> io::Result<()> {
    if payload.is_empty() || payload.len() > MAX_FRAME_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!(
                "frame size {} out of bounds (1..{MAX_FRAME_BYTES})",
                payload.len()
            ),
        ));
    }
    let len = u32::try_from(payload.len())
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "frame length overflow"))?;
    writer.write_all(&len.to_be_bytes())?;
    writer.write_all(payload)?;
    writer.flush()
}

/// Reads one 4-byte big-endian length-prefixed wire frame.
pub fn read_frame(reader: &mut impl Read) -> io::Result<Vec<u8>> {
    let mut header = [0u8; 4];
    reader.read_exact(&mut header)?;
    let size = u32::from_be_bytes(header) as usize;
    if size == 0 || size > MAX_FRAME_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("invalid wire frame length {size}"),
        ));
    }
    let mut buf = vec![0u8; size];
    reader.read_exact(&mut buf)?;
    Ok(buf)
}
