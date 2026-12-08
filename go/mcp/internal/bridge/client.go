package bridge

import (
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"sync"
	"time"
)

const (
	authTimeout     = 10 * time.Second
	controlTimeout  = 10 * time.Second
	toolCallTimeout = 45 * time.Second
)

// ToolDefinition matches the MCP tool schema returned by MingaEditor.MCP.Connection.
type ToolDefinition struct {
	Name        string          `json:"name"`
	Description string          `json:"description"`
	InputSchema json.RawMessage `json:"inputSchema"`
}

// ToolError represents a closed-set error returned by the BEAM MCP server or socket guard.
type ToolError struct {
	Code    string
	Message string
	Detach  bool
}

func (e *ToolError) Error() string {
	return fmt.Sprintf("%s: %s", e.Code, e.Message)
}

// Client maintains one authenticated, inode-pinned persistent AF_UNIX connection to a Minga instance.
type Client struct {
	mu       sync.Mutex
	instance *DiscoveredInstance
	euid     uint32
	conn     net.Conn
	tools    []ToolDefinition
	nextID   uint64
}

type helloRequest struct {
	Version        int    `json:"version"`
	Type           string `json:"type"`
	CoreInstanceID string `json:"core_instance_id"`
	Token          string `json:"token"`
}

type helloReply struct {
	Version        int              `json:"version"`
	Type           string           `json:"type"`
	OK             bool             `json:"ok"`
	CoreInstanceID string           `json:"core_instance_id"`
	Mode           string           `json:"mode"`
	Platform       string           `json:"platform"`
	WorkspaceRoot  *string          `json:"workspace_root"`
	Tools          []ToolDefinition `json:"tools"`
	Code           string           `json:"code"`
	Message        string           `json:"message"`
}

type controlRequest struct {
	Version int    `json:"version"`
	ID      string `json:"id"`
	Type    string `json:"type"`
}

type toolCallRequest struct {
	Version   int            `json:"version"`
	ID        string         `json:"id"`
	Type      string         `json:"type"`
	Tool      string         `json:"tool"`
	Arguments map[string]any `json:"arguments"`
}

type wireResponse struct {
	Version int              `json:"version"`
	ID      json.RawMessage  `json:"id"`
	Type    string           `json:"type"`
	OK      bool             `json:"ok"`
	Tool    string           `json:"tool"`
	Result  json.RawMessage  `json:"result"`
	Tools   []ToolDefinition `json:"tools"`
	Code    string           `json:"code"`
	Message string           `json:"message"`
}

// Connect verifies the pinned socket inode before and after Dial, authenticates with hello, and returns a persistent Client.
func Connect(inst *DiscoveredInstance, euid uint32) (*Client, error) {
	if inst == nil {
		return nil, errors.New("nil instance")
	}

	inodeBefore, err := ValidateSocket(inst.Desc.Socket, euid)
	if err != nil {
		return nil, err
	}
	if inodeBefore != inst.SocketInode {
		return nil, ErrSocketIdentityChanged
	}

	conn, err := net.DialTimeout("unix", inst.Desc.Socket, 5*time.Second)
	if err != nil {
		return nil, err
	}

	// Re-verify (st_dev, st_ino) and 0o600/euid after Dial before sending the bearer token.
	inodeAfter, err := ValidateSocket(inst.Desc.Socket, euid)
	if err != nil {
		_ = conn.Close()
		return nil, err
	}
	if inodeAfter != inst.SocketInode {
		_ = conn.Close()
		return nil, ErrSocketIdentityChanged
	}

	_ = conn.SetDeadline(time.Now().Add(authTimeout))
	helloPayload, err := json.Marshal(helloRequest{
		Version:        ProtocolVersion,
		Type:           "hello",
		CoreInstanceID: inst.Desc.CoreInstanceID,
		Token:          inst.Desc.Token,
	})
	if err != nil {
		_ = conn.Close()
		return nil, err
	}
	if err := writeFrame(conn, helloPayload); err != nil {
		_ = conn.Close()
		return nil, err
	}

	replyBytes, err := readFrame(conn)
	if err != nil {
		_ = conn.Close()
		return nil, err
	}
	_ = conn.SetDeadline(time.Time{})

	var reply helloReply
	if err := json.Unmarshal(replyBytes, &reply); err != nil {
		_ = conn.Close()
		return nil, fmt.Errorf("invalid hello_ok reply: %w", err)
	}
	if reply.Type == "error" || !reply.OK {
		_ = conn.Close()
		code := reply.Code
		if code == "" {
			code = "authentication_failed"
		}
		msg := reply.Message
		if msg == "" {
			msg = "authentication failed"
		}
		return nil, &ToolError{Code: code, Message: msg, Detach: true}
	}
	if reply.Type != "hello_ok" || reply.Version != ProtocolVersion || reply.CoreInstanceID != inst.Desc.CoreInstanceID {
		_ = conn.Close()
		return nil, errors.New("unexpected hello handshake response")
	}

	return &Client{
		instance: inst,
		euid:     euid,
		conn:     conn,
		tools:    reply.Tools,
	}, nil
}

// Instance returns the connected instance metadata.
func (c *Client) Instance() *DiscoveredInstance {
	return c.instance
}

// CachedTools returns the tools received during hello_ok or the most recent list_tools call.
func (c *Client) CachedTools() []ToolDefinition {
	c.mu.Lock()
	defer c.mu.Unlock()
	out := make([]ToolDefinition, len(c.tools))
	copy(out, c.tools)
	return out
}

// Close closes the underlying AF_UNIX socket.
func (c *Client) Close() error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.conn != nil {
		err := c.conn.Close()
		c.conn = nil
		return err
	}
	return nil
}

func (c *Client) verifyPinnedSocketLocked() error {
	if c.conn == nil {
		return &ToolError{Code: "instance_unavailable", Message: "connection closed", Detach: true}
	}
	inode, err := ValidateSocket(c.instance.Desc.Socket, c.euid)
	if err != nil {
		_ = c.conn.Close()
		c.conn = nil
		code := "instance_unavailable"
		if errors.Is(err, ErrSocketInsecure) {
			code = "socket_security_violation"
		}
		return &ToolError{Code: code, Message: err.Error(), Detach: true}
	}
	if inode != c.instance.SocketInode {
		_ = c.conn.Close()
		c.conn = nil
		return &ToolError{
			Code:    "socket_identity_changed",
			Message: "socket inode changed after attachment; refusing request",
			Detach:  true,
		}
	}
	return nil
}

// Ping verifies the live authenticated BEAM connection.
func (c *Client) Ping() error {
	c.mu.Lock()
	defer c.mu.Unlock()

	if err := c.verifyPinnedSocketLocked(); err != nil {
		return err
	}

	c.nextID++
	reqID := fmt.Sprintf("ping-%d", c.nextID)
	payload, err := json.Marshal(controlRequest{
		Version: ProtocolVersion,
		ID:      reqID,
		Type:    "ping",
	})
	if err != nil {
		return err
	}

	resp, err := c.roundTripLocked(payload, controlTimeout)
	if err != nil {
		return err
	}
	if resp.Type == "error" || !resp.OK {
		return responseToToolError(resp)
	}
	if resp.Type != "pong" {
		return &ToolError{Code: "internal_error", Message: "unexpected ping reply"}
	}
	return nil
}

// ListTools fetches the current tool definitions from the connected BEAM MCP server.
func (c *Client) ListTools() ([]ToolDefinition, error) {
	c.mu.Lock()
	defer c.mu.Unlock()

	if err := c.verifyPinnedSocketLocked(); err != nil {
		return nil, err
	}

	c.nextID++
	reqID := fmt.Sprintf("lt-%d", c.nextID)
	payload, err := json.Marshal(controlRequest{
		Version: ProtocolVersion,
		ID:      reqID,
		Type:    "list_tools",
	})
	if err != nil {
		return nil, err
	}

	resp, err := c.roundTripLocked(payload, controlTimeout)
	if err != nil {
		return nil, err
	}
	if resp.Type == "error" || !resp.OK {
		return nil, responseToToolError(resp)
	}
	if resp.Type != "tools_list" {
		return nil, &ToolError{Code: "internal_error", Message: "unexpected list_tools reply"}
	}
	c.tools = resp.Tools
	out := make([]ToolDefinition, len(resp.Tools))
	copy(out, resp.Tools)
	return out, nil
}

// CallTool invokes one BEAM MCP tool over the pinned authenticated connection.
func (c *Client) CallTool(tool string, arguments map[string]any) (json.RawMessage, error) {
	if arguments == nil {
		arguments = map[string]any{}
	}

	c.mu.Lock()
	defer c.mu.Unlock()

	if err := c.verifyPinnedSocketLocked(); err != nil {
		return nil, err
	}

	c.nextID++
	reqID := fmt.Sprintf("tc-%d", c.nextID)
	payload, err := json.Marshal(toolCallRequest{
		Version:   ProtocolVersion,
		ID:        reqID,
		Type:      "tool_call",
		Tool:      tool,
		Arguments: arguments,
	})
	if err != nil {
		return nil, &ToolError{Code: "invalid_arguments", Message: "failed to encode tool arguments"}
	}
	if len(payload) > MaxFrameBytes {
		return nil, &ToolError{Code: "frame_too_large", Message: "request exceeds 128 KiB frame limit"}
	}

	resp, err := c.roundTripLocked(payload, toolCallTimeout)
	if err != nil {
		return nil, err
	}
	if resp.Type == "error" || !resp.OK {
		return nil, responseToToolError(resp)
	}
	if resp.Type != "tool_result" {
		return nil, &ToolError{Code: "internal_error", Message: "unexpected tool_call reply"}
	}
	if len(resp.Result) == 0 {
		return json.RawMessage(`{}`), nil
	}
	return resp.Result, nil
}

func (c *Client) roundTripLocked(payload []byte, timeout time.Duration) (wireResponse, error) {
	var resp wireResponse
	if err := c.conn.SetDeadline(time.Now().Add(timeout)); err != nil {
		_ = c.conn.Close()
		c.conn = nil
		return resp, &ToolError{Code: "instance_unavailable", Message: err.Error(), Detach: true}
	}
	defer func() {
		if c.conn != nil {
			_ = c.conn.SetDeadline(time.Time{})
		}
	}()

	if err := writeFrame(c.conn, payload); err != nil {
		_ = c.conn.Close()
		c.conn = nil
		return resp, &ToolError{Code: "instance_unavailable", Message: err.Error(), Detach: true}
	}

	replyBytes, err := readFrame(c.conn)
	if err != nil {
		_ = c.conn.Close()
		c.conn = nil
		return resp, &ToolError{Code: "instance_unavailable", Message: err.Error(), Detach: true}
	}

	if err := json.Unmarshal(replyBytes, &resp); err != nil {
		_ = c.conn.Close()
		c.conn = nil
		return resp, &ToolError{Code: "internal_error", Message: "malformed response from Minga", Detach: true}
	}

	if resp.Type == "error" && resp.Code == "server_stopped" {
		_ = c.conn.Close()
		c.conn = nil
	}
	return resp, nil
}

func responseToToolError(resp wireResponse) *ToolError {
	code := resp.Code
	if code == "" {
		code = "internal_error"
	}
	msg := resp.Message
	if msg == "" {
		msg = code
	}
	detach := resp.Type == "error" && (code == "server_stopped" || code == "authentication_failed")
	return &ToolError{Code: code, Message: msg, Detach: detach}
}

func writeFrame(w io.Writer, payload []byte) error {
	if len(payload) == 0 || len(payload) > MaxFrameBytes {
		return fmt.Errorf("frame size %d out of bounds (1..%d)", len(payload), MaxFrameBytes)
	}
	var header [4]byte
	binary.BigEndian.PutUint32(header[:], uint32(len(payload)))
	if err := writeAll(w, header[:]); err != nil {
		return err
	}
	return writeAll(w, payload)
}

func writeAll(w io.Writer, data []byte) error {
	for len(data) > 0 {
		n, err := w.Write(data)
		data = data[n:]
		if err != nil {
			return err
		}
		if n == 0 {
			return io.ErrShortWrite
		}
	}
	return nil
}

func readFrame(r io.Reader) ([]byte, error) {
	var header [4]byte
	if _, err := io.ReadFull(r, header[:]); err != nil {
		return nil, err
	}
	size := binary.BigEndian.Uint32(header[:])
	if size == 0 || size > MaxFrameBytes {
		return nil, fmt.Errorf("invalid wire frame length %d", size)
	}
	buf := make([]byte, size)
	if _, err := io.ReadFull(r, buf); err != nil {
		return nil, err
	}
	return buf, nil
}
