package bridge

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/textproto"
	"strconv"
	"strings"
	"sync"
)

const (
	// Version is the minga-mcp binary version.
	Version = "0.1.0"
	// MaxStdioMessageBytes bounds a single incoming MCP JSON-RPC line/payload.
	MaxStdioMessageBytes = 256 * 1024
)

var supportedMCPProtocols = map[string]bool{
	"2025-11-25": true,
	"2025-06-18": true,
	"2025-03-26": true,
	"2024-11-05": true,
}

const defaultMCPProtocol = "2025-11-25"

var knownMingaTools = map[string]bool{
	"get_context":      true,
	"read_buffer":      true,
	"list_diagnostics": true,
	"get_messages":     true,
	"open_location":    true,
	"start_session":    true,
	"send_prompt":      true,
	"read_turn":        true,
	"cancel_turn":      true,
	"clear_session":    true,
	"close_session":    true,
	"list_sessions":    true,
	"read_screen":      true,
	"run_command":      true,
}

// Options configures the minga-mcp bridge server.
type Options struct {
	SelectOptions
	Strict bool
}

// Server serves MCP JSON-RPC over stdio and proxies tool calls to an authenticated Minga BEAM instance.
type Server struct {
	mu      sync.Mutex
	writeMu sync.Mutex
	opts    Options
	euid    uint32
	client  *Client
}

// NewServer creates a Server with the given startup selection options and effective UID.
func NewServer(opts Options, euid uint32) *Server {
	return &Server{
		opts: opts,
		euid: euid,
	}
}

// Init performs startup discovery and optional strict attachment before serving stdio.
func (s *Server) Init() *SelectionError {
	inst, candidates, selErr := SelectStartup(s.opts.SelectOptions, s.euid)
	if selErr != nil {
		if s.opts.Strict {
			return selErr
		}
		return nil
	}

	client, err := Connect(inst, s.euid)
	if err != nil {
		if s.opts.Strict {
			runtimeDir := ResolveRuntimeDir(s.opts.RuntimeDir, s.euid)
			if candidates == nil {
				candidates = []Candidate{}
			}
			return &SelectionError{
				Code:       "connection_failed",
				Message:    err.Error(),
				RuntimeDir: runtimeDir,
				Candidates: candidates,
			}
		}
		return nil
	}

	s.mu.Lock()
	s.client = client
	s.mu.Unlock()
	return nil
}

// Close closes any active backend connection.
func (s *Server) Close() error {
	s.mu.Lock()
	client := s.client
	s.client = nil
	s.mu.Unlock()
	if client != nil {
		return client.Close()
	}
	return nil
}

// AttachedInstanceID returns the currently attached core_instance_id, or empty string if unattached.
func (s *Server) AttachedInstanceID() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.client == nil {
		return ""
	}
	return s.client.Instance().Desc.CoreInstanceID
}

type framingMode int

const (
	framingNewline framingMode = iota
	framingContentLength
)

// Serve processes MCP JSON-RPC requests from in and writes responses to out until EOF.
func (s *Server) Serve(in io.Reader, out io.Writer) error {
	reader := bufio.NewReaderSize(in, 64*1024)
	for {
		payload, mode, err := readMCPMessage(reader)
		if err != nil {
			if errors.Is(err, io.EOF) {
				return nil
			}
			if errors.Is(err, errMessageTooLarge) {
				_ = s.writeJSONRPCError(out, framingNewline, json.RawMessage("null"), -32700, "message_too_large")
				continue
			}
			return err
		}
		if len(bytes.TrimSpace(payload)) == 0 {
			continue
		}
		s.handleRawMessage(out, mode, payload)
	}
}

var errMessageTooLarge = errors.New("message too large")

func readMCPMessage(r *bufio.Reader) ([]byte, framingMode, error) {
	// Skip blank leading lines cleanly in newline mode.
	for {
		peek, err := r.Peek(1)
		if err != nil {
			return nil, framingNewline, err
		}
		if peek[0] == '\r' || peek[0] == '\n' {
			_, _ = r.ReadByte()
			continue
		}
		break
	}

	line, err := readBoundedLine(r, MaxStdioMessageBytes)
	if err != nil {
		return nil, framingNewline, err
	}

	trimmed := bytes.TrimSpace(line)
	if len(trimmed) > 0 && trimmed[0] != '{' && hasContentLengthPrefix(trimmed) {
		payload, clErr := readContentLengthBody(r, trimmed)
		return payload, framingContentLength, clErr
	}

	return trimmed, framingNewline, nil
}

func hasContentLengthPrefix(line []byte) bool {
	if len(line) < len("content-length:") {
		return false
	}
	return strings.EqualFold(string(line[:len("content-length:")]), "content-length:")
}

func readContentLengthBody(r *bufio.Reader, firstHeader []byte) ([]byte, error) {
	tp := textproto.NewReader(r)
	contentLength := -1

	parseHeaderLine := func(line string) error {
		idx := strings.IndexByte(line, ':')
		if idx <= 0 {
			return nil
		}
		name := strings.TrimSpace(line[:idx])
		val := strings.TrimSpace(line[idx+1:])
		if strings.EqualFold(name, "Content-Length") {
			n, err := strconv.Atoi(val)
			if err != nil || n <= 0 || n > MaxStdioMessageBytes {
				return errMessageTooLarge
			}
			contentLength = n
		}
		return nil
	}

	if err := parseHeaderLine(string(firstHeader)); err != nil {
		return nil, err
	}
	for {
		line, err := tp.ReadLine()
		if err != nil {
			return nil, err
		}
		if line == "" {
			break
		}
		if err := parseHeaderLine(line); err != nil {
			return nil, err
		}
	}
	if contentLength <= 0 || contentLength > MaxStdioMessageBytes {
		return nil, errMessageTooLarge
	}
	body := make([]byte, contentLength)
	if _, err := io.ReadFull(r, body); err != nil {
		return nil, err
	}
	return body, nil
}

func readBoundedLine(r *bufio.Reader, maxBytes int) ([]byte, error) {
	var buf []byte
	for {
		frag, err := r.ReadSlice('\n')
		if len(buf)+len(frag) > maxBytes {
			if errors.Is(err, bufio.ErrBufferFull) {
				drainLine(r)
			}
			return nil, errMessageTooLarge
		}
		buf = append(buf, frag...)
		if err == nil {
			return buf, nil
		}
		if errors.Is(err, bufio.ErrBufferFull) {
			continue
		}
		if errors.Is(err, io.EOF) && len(buf) > 0 {
			return buf, nil
		}
		return nil, err
	}
}

func drainLine(r *bufio.Reader) {
	for {
		_, err := r.ReadSlice('\n')
		if err == nil || !errors.Is(err, bufio.ErrBufferFull) {
			return
		}
	}
}

type jsonRPCEnvelope struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id"`
	Method  string          `json:"method"`
	Params  json.RawMessage `json:"params"`
}

func (s *Server) handleRawMessage(out io.Writer, mode framingMode, payload []byte) {
	var rawMap map[string]json.RawMessage
	if err := json.Unmarshal(payload, &rawMap); err != nil {
		_ = s.writeJSONRPCError(out, mode, json.RawMessage("null"), -32700, "parse_error")
		return
	}

	var req jsonRPCEnvelope
	if err := json.Unmarshal(payload, &req); err != nil || req.JSONRPC != "2.0" || req.Method == "" {
		_ = s.writeJSONRPCError(out, mode, json.RawMessage("null"), -32600, "invalid_request")
		return
	}

	// JSON-RPC notifications omit "id" and must not receive a response.
	rawID, hasID := rawMap["id"]
	if !hasID {
		return
	}

	var params map[string]any
	if len(bytes.TrimSpace(req.Params)) > 0 && string(bytes.TrimSpace(req.Params)) != "null" {
		if err := json.Unmarshal(req.Params, &params); err != nil || params == nil {
			_ = s.writeJSONRPCError(out, mode, rawID, -32602, "invalid_params")
			return
		}
	} else {
		params = map[string]any{}
	}

	switch req.Method {
	case "initialize":
		_ = s.writeJSONRPCResult(out, mode, rawID, handleInitialize(params))
	case "ping":
		_ = s.writeJSONRPCResult(out, mode, rawID, map[string]any{})
	case "tools/list":
		_ = s.writeJSONRPCResult(out, mode, rawID, s.handleToolsList())
	case "tools/call":
		res, rpcErr := s.handleToolsCall(params)
		if rpcErr != nil {
			_ = s.writeJSONRPCError(out, mode, rawID, rpcErr.code, rpcErr.message)
		} else {
			_ = s.writeJSONRPCResult(out, mode, rawID, res)
		}
	default:
		_ = s.writeJSONRPCError(out, mode, rawID, -32601, "method_not_found")
	}
}

type rpcErr struct {
	code    int
	message string
}

func handleInitialize(params map[string]any) map[string]any {
	proto := defaultMCPProtocol
	if asked, ok := params["protocolVersion"].(string); ok && supportedMCPProtocols[asked] {
		proto = asked
	}
	return map[string]any{
		"protocolVersion": proto,
		"capabilities": map[string]any{
			"tools": map[string]any{},
		},
		"serverInfo": map[string]any{
			"name":    "minga-mcp",
			"version": Version,
		},
	}
}

func localBridgeToolDefinitions() []ToolDefinition {
	return []ToolDefinition{
		{
			Name:        "list_instances",
			Description: "List live local Minga editor instances available for MCP attachment.",
			InputSchema: json.RawMessage(`{"type":"object","additionalProperties":false,"properties":{}}`),
		},
		{
			Name:        "select_instance",
			Description: "Attach to a specific live Minga instance by core_instance_id, descriptor path, or unique workspace_root project path.",
			InputSchema: json.RawMessage(`{"type":"object","additionalProperties":false,"properties":{"core_instance_id":{"type":"string","minLength":1},"descriptor":{"type":"string","minLength":1},"project":{"type":"string","minLength":1}}}`),
		},
	}
}

func (s *Server) handleToolsList() map[string]any {
	tools := localBridgeToolDefinitions()

	s.mu.Lock()
	client := s.client
	s.mu.Unlock()

	if client != nil {
		remoteTools, err := client.ListTools()
		if err != nil {
			var te *ToolError
			if errors.As(err, &te) && te.Detach {
				s.detachClient(client)
			} else {
				remoteTools = client.CachedTools()
			}
		}
		if len(remoteTools) > 0 {
			tools = append(tools, remoteTools...)
		}
	}

	return map[string]any{"tools": tools}
}

func (s *Server) handleToolsCall(params map[string]any) (map[string]any, *rpcErr) {
	name, ok := params["name"].(string)
	if !ok || name == "" {
		return nil, &rpcErr{code: -32602, message: "invalid_params"}
	}

	args := map[string]any{}
	if rawArgs, exists := params["arguments"]; exists && rawArgs != nil {
		castArgs, ok := rawArgs.(map[string]any)
		if !ok {
			return nil, &rpcErr{code: -32602, message: "invalid_params"}
		}
		args = castArgs
	}

	switch name {
	case "list_instances":
		return s.callListInstances(args), nil
	case "select_instance":
		return s.callSelectInstance(args), nil
	}

	s.mu.Lock()
	client := s.client
	s.mu.Unlock()

	if client == nil {
		if knownMingaTools[name] {
			candidates := s.discoverCandidatesBestEffort()
			return toolErrorResult(map[string]any{
				"code":       "instance_not_selected",
				"message":    "no Minga instance selected; call list_instances or select_instance",
				"candidates": candidates,
			}), nil
		}
		return toolErrorResult(map[string]any{
			"code":    "unknown_tool",
			"message": "unknown tool",
		}), nil
	}

	result, err := client.CallTool(name, args)
	if err != nil {
		var te *ToolError
		if errors.As(err, &te) {
			if te.Detach {
				s.detachClient(client)
			}
			return toolErrorResult(map[string]any{
				"code":    te.Code,
				"message": te.Message,
			}), nil
		}
		return toolErrorResult(map[string]any{
			"code":    "internal_error",
			"message": err.Error(),
		}), nil
	}

	return map[string]any{
		"content": []map[string]any{
			{"type": "text", "text": string(result)},
		},
		"structuredContent": json.RawMessage(result),
	}, nil
}

func (s *Server) callListInstances(args map[string]any) map[string]any {
	if len(args) > 0 {
		return toolErrorResult(map[string]any{
			"code":    "invalid_arguments",
			"message": "list_instances accepts no arguments",
		})
	}
	runtimeDir := ResolveRuntimeDir(s.opts.RuntimeDir, s.euid)
	instances, err := Discover(runtimeDir, s.euid)
	if err != nil {
		return toolErrorResult(map[string]any{
			"code":        "discovery_failed",
			"message":     err.Error(),
			"runtime_dir": runtimeDir,
		})
	}
	candidates := candidatesFrom(instances)
	var attachedID any = nil
	if id := s.AttachedInstanceID(); id != "" {
		attachedID = id
	}
	return toolSuccessResult(map[string]any{
		"attached_core_instance_id": attachedID,
		"runtime_dir":               runtimeDir,
		"instances":                 candidates,
	})
}

func (s *Server) callSelectInstance(args map[string]any) map[string]any {
	for key := range args {
		if key != "core_instance_id" && key != "descriptor" && key != "project" {
			return toolErrorResult(map[string]any{
				"code":    "invalid_arguments",
				"message": fmt.Sprintf("unknown argument %q", key),
			})
		}
	}

	instanceID, err := optionalNonEmptyStringArg(args, "core_instance_id")
	if err != nil {
		return toolErrorResult(map[string]any{"code": "invalid_arguments", "message": err.Error()})
	}
	descriptorPath, err := optionalNonEmptyStringArg(args, "descriptor")
	if err != nil {
		return toolErrorResult(map[string]any{"code": "invalid_arguments", "message": err.Error()})
	}
	projectPath, err := optionalNonEmptyStringArg(args, "project")
	if err != nil {
		return toolErrorResult(map[string]any{"code": "invalid_arguments", "message": err.Error()})
	}

	runtimeDir := ResolveRuntimeDir(s.opts.RuntimeDir, s.euid)
	inst, selErr := selectForTool(runtimeDir, s.euid, instanceID, descriptorPath, projectPath)
	if selErr != nil {
		return toolErrorResult(map[string]any{
			"code":        selErr.Code,
			"message":     selErr.Message,
			"runtime_dir": selErr.RuntimeDir,
			"candidates":  selErr.Candidates,
		})
	}

	newClient, connErr := Connect(inst, s.euid)
	if connErr != nil {
		return toolErrorResult(map[string]any{
			"code":    "connection_failed",
			"message": connErr.Error(),
		})
	}

	s.mu.Lock()
	oldClient := s.client
	s.client = newClient
	s.mu.Unlock()
	if oldClient != nil {
		_ = oldClient.Close()
	}

	toolNames := make([]string, 0, len(newClient.CachedTools())+2)
	toolNames = append(toolNames, "list_instances", "select_instance")
	for _, t := range newClient.CachedTools() {
		toolNames = append(toolNames, t.Name)
	}

	return toolSuccessResult(map[string]any{
		"attached":         true,
		"core_instance_id": inst.Desc.CoreInstanceID,
		"mode":             inst.Desc.Mode,
		"platform":         inst.Desc.Platform,
		"workspace_root":   inst.Desc.WorkspaceRoot,
		"pid":              inst.Desc.PID,
		"tools":            toolNames,
	})
}

func selectForTool(runtimeDir string, euid uint32, instanceID, descriptorPath, projectPath string) (*DiscoveredInstance, *SelectionError) {
	if descriptorPath != "" {
		inst, candidates, selErr := selectExplicitDescriptor(SelectOptions{
			InstanceID:     instanceID,
			DescriptorPath: descriptorPath,
			RuntimeDir:     runtimeDir,
		}, runtimeDir, euid)
		if selErr != nil {
			return nil, selErr
		}
		if projectPath != "" {
			canonicalProject, err := CanonicalPath(projectPath)
			if err != nil || inst.CanonicalWorkspaceRoot != canonicalProject {
				return nil, &SelectionError{
					Code:       "project_mismatch",
					Message:    fmt.Sprintf("descriptor workspace_root does not match project %q", projectPath),
					RuntimeDir: runtimeDir,
					Candidates: candidates,
				}
			}
		}
		return inst, nil
	}

	all, err := Discover(runtimeDir, euid)
	if err != nil {
		return nil, &SelectionError{
			Code:       "discovery_failed",
			Message:    err.Error(),
			RuntimeDir: runtimeDir,
			Candidates: []Candidate{},
		}
	}
	allCandidates := candidatesFrom(all)

	if instanceID != "" {
		for _, inst := range all {
			if inst.Desc.CoreInstanceID == instanceID {
				if projectPath != "" {
					canonicalProject, pErr := CanonicalPath(projectPath)
					if pErr != nil || inst.CanonicalWorkspaceRoot != canonicalProject {
						return nil, &SelectionError{
							Code:       "project_mismatch",
							Message:    fmt.Sprintf("instance %q workspace_root does not match project %q", instanceID, projectPath),
							RuntimeDir: runtimeDir,
							Candidates: allCandidates,
						}
					}
				}
				return inst, nil
			}
		}
		return nil, &SelectionError{
			Code:       "instance_not_found",
			Message:    fmt.Sprintf("no live Minga instance with core_instance_id %q", instanceID),
			RuntimeDir: runtimeDir,
			Candidates: allCandidates,
		}
	}

	if projectPath != "" {
		canonicalProject, err := CanonicalPath(projectPath)
		if err != nil {
			return nil, &SelectionError{
				Code:       "invalid_project",
				Message:    fmt.Sprintf("cannot resolve project path %q: %v", projectPath, err),
				RuntimeDir: runtimeDir,
				Candidates: allCandidates,
			}
		}
		matches := filterByWorkspace(all, canonicalProject)
		if len(matches) == 1 {
			return matches[0], nil
		}
		if len(matches) > 1 {
			return nil, &SelectionError{
				Code:       "ambiguous_instance",
				Message:    fmt.Sprintf("multiple Minga instances match project %s; select by core_instance_id or descriptor", canonicalProject),
				RuntimeDir: runtimeDir,
				Candidates: candidatesFrom(matches),
			}
		}
		return nil, &SelectionError{
			Code:       "project_not_matched",
			Message:    fmt.Sprintf("no live Minga instance matches project %s", canonicalProject),
			RuntimeDir: runtimeDir,
			Candidates: allCandidates,
		}
	}

	if len(all) == 1 {
		return all[0], nil
	}
	if len(all) == 0 {
		return nil, &SelectionError{
			Code:       "no_live_instances",
			Message:    "no live Minga instances found",
			RuntimeDir: runtimeDir,
			Candidates: []Candidate{},
		}
	}
	return nil, &SelectionError{
		Code:       "ambiguous_instance",
		Message:    "multiple Minga instances are running; pass core_instance_id, descriptor, or project",
		RuntimeDir: runtimeDir,
		Candidates: allCandidates,
	}
}

func optionalNonEmptyStringArg(args map[string]any, key string) (string, error) {
	val, exists := args[key]
	if !exists || val == nil {
		return "", nil
	}
	str, ok := val.(string)
	if !ok || str == "" {
		return "", fmt.Errorf("%s must be a non-empty string", key)
	}
	return str, nil
}

func (s *Server) detachClient(target *Client) {
	s.mu.Lock()
	var toClose *Client
	if s.client == target {
		toClose = s.client
		s.client = nil
	}
	s.mu.Unlock()
	if toClose != nil {
		_ = toClose.Close()
	}
}

func (s *Server) discoverCandidatesBestEffort() []Candidate {
	runtimeDir := ResolveRuntimeDir(s.opts.RuntimeDir, s.euid)
	instances, err := Discover(runtimeDir, s.euid)
	if err != nil {
		return []Candidate{}
	}
	return candidatesFrom(instances)
}

func toolSuccessResult(payload map[string]any) map[string]any {
	raw, _ := json.Marshal(payload)
	return map[string]any{
		"content": []map[string]any{
			{"type": "text", "text": string(raw)},
		},
		"structuredContent": json.RawMessage(raw),
	}
}

func toolErrorResult(payload map[string]any) map[string]any {
	raw, _ := json.Marshal(payload)
	return map[string]any{
		"isError": true,
		"content": []map[string]any{
			{"type": "text", "text": string(raw)},
		},
	}
}

func (s *Server) writeJSONRPCResult(out io.Writer, mode framingMode, id json.RawMessage, result any) error {
	payload := map[string]any{
		"jsonrpc": "2.0",
		"id":      id,
		"result":  result,
	}
	return s.writeMCPPayload(out, mode, payload)
}

func (s *Server) writeJSONRPCError(out io.Writer, mode framingMode, id json.RawMessage, code int, message string) error {
	payload := map[string]any{
		"jsonrpc": "2.0",
		"id":      id,
		"error": map[string]any{
			"code":    code,
			"message": message,
		},
	}
	return s.writeMCPPayload(out, mode, payload)
}

func (s *Server) writeMCPPayload(out io.Writer, mode framingMode, payload any) error {
	encoded, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	s.writeMu.Lock()
	defer s.writeMu.Unlock()
	if mode == framingContentLength {
		header := fmt.Sprintf("Content-Length: %d\r\n\r\n", len(encoded))
		if err := writeAll(out, []byte(header)); err != nil {
			return err
		}
		return writeAll(out, encoded)
	}
	return writeAll(out, append(encoded, '\n'))
}
