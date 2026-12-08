package bridge

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

type fakeBEAMServer struct {
	t              *testing.T
	listener       net.Listener
	socketPath     string
	descriptorPath string
	instanceID     string
	token          string
	mode           string
	workspaceRoot  *string
	platform       string

	mu            sync.Mutex
	receivedHello int
	lastToolCall  string
	lastToolArgs  map[string]any
	stopAfterOne  bool
}

func startFakeBEAM(t *testing.T, runtimeDir string, instanceID string, mode string, workspaceRoot *string) *fakeBEAMServer {
	t.Helper()
	if err := os.MkdirAll(runtimeDir, 0o700); err != nil {
		t.Fatalf("mkdir runtimeDir: %v", err)
	}
	_ = os.Chmod(runtimeDir, 0o700)

	// Keep socket path short enough for sun_path on all platforms.
	socketDir := runtimeDir
	socketPath := filepath.Join(socketDir, instanceID+".sock")
	if len(socketPath) > 95 {
		shortDir, err := os.MkdirTemp("", "mmcp-sock-")
		if err != nil {
			t.Fatalf("mkdirtemp sock: %v", err)
		}
		t.Cleanup(func() { _ = os.RemoveAll(shortDir) })
		_ = os.Chmod(shortDir, 0o700)
		socketPath = filepath.Join(shortDir, instanceID+".sock")
	}

	ln, err := net.Listen("unix", socketPath)
	if err != nil {
		t.Fatalf("listen unix %s: %v", socketPath, err)
	}
	if err := os.Chmod(socketPath, 0o600); err != nil {
		t.Fatalf("chmod socket: %v", err)
	}

	token := "tok-" + instanceID + "-secret"
	descPath := filepath.Join(runtimeDir, instanceID+".json")
	writeDescriptorFile(t, descPath, Descriptor{
		Version:        1,
		CoreInstanceID: instanceID,
		Socket:         socketPath,
		Token:          token,
		Mode:           mode,
		WorkspaceRoot:  workspaceRoot,
		PID:            os.Getpid(),
		Platform:       "headless",
	}, 0o600)

	srv := &fakeBEAMServer{
		t:              t,
		listener:       ln,
		socketPath:     socketPath,
		descriptorPath: descPath,
		instanceID:     instanceID,
		token:          token,
		mode:           mode,
		workspaceRoot:  workspaceRoot,
		platform:       "headless",
	}

	go srv.acceptLoop()
	t.Cleanup(func() { _ = ln.Close() })
	return srv
}

func writeDescriptorFile(t *testing.T, path string, desc Descriptor, mode os.FileMode) {
	t.Helper()
	raw, err := json.Marshal(desc)
	if err != nil {
		t.Fatalf("marshal descriptor: %v", err)
	}
	if err := os.WriteFile(path, raw, mode); err != nil {
		t.Fatalf("write descriptor %s: %v", path, err)
	}
	if err := os.Chmod(path, mode); err != nil {
		t.Fatalf("chmod descriptor %s: %v", path, err)
	}
}

func (f *fakeBEAMServer) toolsForMode() []ToolDefinition {
	ro := []ToolDefinition{
		{Name: "get_context", Description: "context", InputSchema: json.RawMessage(`{"type":"object"}`)},
		{Name: "read_buffer", Description: "read", InputSchema: json.RawMessage(`{"type":"object"}`)},
		{Name: "list_diagnostics", Description: "diags", InputSchema: json.RawMessage(`{"type":"object"}`)},
		{Name: "get_messages", Description: "msgs", InputSchema: json.RawMessage(`{"type":"object"}`)},
		{Name: "open_location", Description: "open", InputSchema: json.RawMessage(`{"type":"object"}`)},
	}
	if f.mode != "sessions" {
		return ro
	}
	return append(ro,
		ToolDefinition{Name: "start_session", Description: "start", InputSchema: json.RawMessage(`{"type":"object"}`)},
		ToolDefinition{Name: "send_prompt", Description: "prompt", InputSchema: json.RawMessage(`{"type":"object"}`)},
		ToolDefinition{Name: "read_turn", Description: "turn", InputSchema: json.RawMessage(`{"type":"object"}`)},
		ToolDefinition{Name: "cancel_turn", Description: "cancel", InputSchema: json.RawMessage(`{"type":"object"}`)},
		ToolDefinition{Name: "clear_session", Description: "clear", InputSchema: json.RawMessage(`{"type":"object"}`)},
		ToolDefinition{Name: "close_session", Description: "close", InputSchema: json.RawMessage(`{"type":"object"}`)},
		ToolDefinition{Name: "list_sessions", Description: "list", InputSchema: json.RawMessage(`{"type":"object"}`)},
	)
}

func (f *fakeBEAMServer) acceptLoop() {
	for {
		conn, err := f.listener.Accept()
		if err != nil {
			return
		}
		go f.serveConn(conn)
	}
}

func (f *fakeBEAMServer) serveConn(conn net.Conn) {
	defer conn.Close()
	frame, err := readFrame(conn)
	if err != nil {
		return
	}
	var hello map[string]any
	if err := json.Unmarshal(frame, &hello); err != nil {
		return
	}
	if hello["type"] != "hello" || len(hello) != 4 {
		reply, _ := json.Marshal(map[string]any{"version": 1, "type": "error", "ok": false, "code": "invalid_request", "message": "invalid request"})
		_ = writeFrame(conn, reply)
		return
	}
	f.mu.Lock()
	f.receivedHello++
	f.mu.Unlock()

	if hello["core_instance_id"] != f.instanceID || hello["token"] != f.token {
		reply, _ := json.Marshal(map[string]any{"version": 1, "type": "error", "ok": false, "code": "authentication_failed", "message": "authentication failed"})
		_ = writeFrame(conn, reply)
		return
	}

	helloOK, _ := json.Marshal(map[string]any{
		"version":          1,
		"type":             "hello_ok",
		"ok":               true,
		"core_instance_id": f.instanceID,
		"mode":             f.mode,
		"platform":         f.platform,
		"workspace_root":   f.workspaceRoot,
		"tools":            f.toolsForMode(),
	})
	if err := writeFrame(conn, helloOK); err != nil {
		return
	}

	for {
		reqBytes, err := readFrame(conn)
		if err != nil {
			return
		}
		var req map[string]any
		if err := json.Unmarshal(reqBytes, &req); err != nil {
			return
		}
		switch req["type"] {
		case "ping":
			resp, _ := json.Marshal(map[string]any{"version": 1, "id": req["id"], "type": "pong", "ok": true})
			_ = writeFrame(conn, resp)
		case "list_tools":
			resp, _ := json.Marshal(map[string]any{"version": 1, "id": req["id"], "type": "tools_list", "ok": true, "tools": f.toolsForMode()})
			_ = writeFrame(conn, resp)
		case "tool_call":
			toolName, _ := req["tool"].(string)
			args, _ := req["arguments"].(map[string]any)
			f.mu.Lock()
			f.lastToolCall = toolName
			f.lastToolArgs = args
			stopAfter := f.stopAfterOne
			f.mu.Unlock()

			if stopAfter {
				resp, _ := json.Marshal(map[string]any{"version": 1, "id": req["id"], "type": "error", "ok": false, "code": "server_stopped", "message": "mcp server stopped"})
				_ = writeFrame(conn, resp)
				return
			}
			if toolName == "read_buffer" && args["path"] == "missing.ex" {
				resp, _ := json.Marshal(map[string]any{"version": 1, "id": req["id"], "type": "tool_result", "ok": false, "tool": toolName, "code": "not_found", "message": "file or buffer not found"})
				_ = writeFrame(conn, resp)
				continue
			}
			result := map[string]any{
				"instance": f.instanceID,
				"tool":     toolName,
				"args":     args,
			}
			resp, _ := json.Marshal(map[string]any{"version": 1, "id": req["id"], "type": "tool_result", "ok": true, "tool": toolName, "result": result})
			_ = writeFrame(conn, resp)
		}
	}
}

func (f *fakeBEAMServer) helloCount() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.receivedHello
}

func strPtr(s string) *string { return &s }

func TestResolveRuntimeDirPrecedence(t *testing.T) {
	t.Setenv("MINGA_MCP_RUNTIME_DIR", "/tmp/explicit-env-dir")
	t.Setenv("MINGA_DEV_PROFILE", "/tmp/dev-profile")
	t.Setenv("XDG_RUNTIME_DIR", "/tmp/xdg-runtime")

	if got := ResolveRuntimeDir("/tmp/cli-override", 1000); got != "/tmp/cli-override" {
		t.Fatalf("expected CLI override, got %q", got)
	}
	if got := ResolveRuntimeDir("", 1000); got != "/tmp/explicit-env-dir" {
		t.Fatalf("expected MINGA_MCP_RUNTIME_DIR, got %q", got)
	}

	t.Setenv("MINGA_MCP_RUNTIME_DIR", "")
	if got := ResolveRuntimeDir("", 1000); got != "/tmp/dev-profile/run/mcp" {
		t.Fatalf("expected MINGA_DEV_PROFILE/run/mcp, got %q", got)
	}
}

func TestDescriptorSecurityRejections(t *testing.T) {
	euid := uint32(os.Geteuid())
	base := t.TempDir()
	runtimeDir := filepath.Join(base, "rt")
	if err := os.MkdirAll(runtimeDir, 0o700); err != nil {
		t.Fatal(err)
	}

	srv := startFakeBEAM(t, runtimeDir, "valid-inst", "read_only", strPtr(base))

	// 1. Symlink descriptor (O_NOFOLLOW) must be rejected and never connect/send hello.
	symDesc := filepath.Join(runtimeDir, "sym-inst.json")
	if err := os.Symlink(srv.descriptorPath, symDesc); err != nil {
		t.Fatal(err)
	}
	if _, err := ValidateAndReadDescriptor(symDesc, euid, false); err == nil {
		t.Fatal("expected symlink descriptor to be rejected")
	}

	// 2. Bad permissions (0o644) must be rejected.
	badModeDesc := filepath.Join(runtimeDir, "badmode.json")
	writeDescriptorFile(t, badModeDesc, Descriptor{
		Version:        1,
		CoreInstanceID: "badmode",
		Socket:         srv.socketPath,
		Token:          srv.token,
		Mode:           "read_only",
		PID:            os.Getpid(),
		Platform:       "headless",
	}, 0o644)
	if _, err := ValidateAndReadDescriptor(badModeDesc, euid, true); err == nil {
		t.Fatal("expected 0o644 descriptor to be rejected")
	}

	// 3. Wrong owner (simulated via euid+1) must be rejected.
	if _, err := ValidateAndReadDescriptor(srv.descriptorPath, euid+1, true); err == nil {
		t.Fatal("expected mismatched owner descriptor to be rejected")
	}

	// 4. Oversized descriptor (> 8192 bytes) must be rejected.
	bigDesc := filepath.Join(runtimeDir, "big.json")
	bigRoot := "/" + strings.Repeat("a", MaxDescriptorBytes+100)
	writeDescriptorFile(t, bigDesc, Descriptor{
		Version:        1,
		CoreInstanceID: "big",
		Socket:         srv.socketPath,
		Token:          srv.token,
		Mode:           "read_only",
		WorkspaceRoot:  &bigRoot,
		PID:            os.Getpid(),
		Platform:       "headless",
	}, 0o600)
	if _, err := ValidateAndReadDescriptor(bigDesc, euid, true); err == nil {
		t.Fatal("expected >8192 byte descriptor to be rejected")
	}

	// 5. Discover ignores all invalid descriptors and leaves only valid-inst.
	found, err := Discover(runtimeDir, euid)
	if err != nil {
		t.Fatalf("Discover failed: %v", err)
	}
	if len(found) != 1 || found[0].Desc.CoreInstanceID != "valid-inst" {
		t.Fatalf("expected only valid-inst, got %+v", found)
	}

	// Invalid descriptors must not have been unlinked by Discover (only dead valid ones are unlinked).
	if _, err := os.Lstat(symDesc); err != nil {
		t.Fatalf("Discover must not unlink symlinks: %v", err)
	}
	if _, err := os.Lstat(badModeDesc); err != nil {
		t.Fatalf("Discover must not unlink bad-mode descriptors: %v", err)
	}

	// 6. Bad runtime directory mode (0o755) must fail Discover.
	if err := os.Chmod(runtimeDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if _, err := Discover(runtimeDir, euid); err == nil {
		t.Fatal("expected Discover to reject 0o755 runtime directory")
	}
	_ = os.Chmod(runtimeDir, 0o700)

	// Confirm none of the rejected descriptors ever triggered a hello frame.
	if srv.helloCount() != 0 {
		t.Fatalf("expected 0 hello frames during discovery, got %d", srv.helloCount())
	}
}

func TestStaleDescriptorCleanup(t *testing.T) {
	euid := uint32(os.Geteuid())
	base := t.TempDir()
	runtimeDir := filepath.Join(base, "rt")
	if err := os.MkdirAll(runtimeDir, 0o700); err != nil {
		t.Fatal(err)
	}

	// Dead descriptor with missing socket (ENOENT).
	missingSockDesc := filepath.Join(runtimeDir, "dead-missing.json")
	writeDescriptorFile(t, missingSockDesc, Descriptor{
		Version:        1,
		CoreInstanceID: "dead-missing",
		Socket:         filepath.Join(runtimeDir, "dead-missing.sock"),
		Token:          "secret",
		Mode:           "read_only",
		PID:            999999,
		Platform:       "headless",
	}, 0o600)

	// Dead descriptor with ECONNREFUSED socket.
	deadSockPath := filepath.Join(runtimeDir, "dead-refused.sock")
	if len(deadSockPath) > 95 {
		shortDir, err := os.MkdirTemp("", "mmcp-dead-")
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = os.RemoveAll(shortDir) })
		_ = os.Chmod(shortDir, 0o700)
		deadSockPath = filepath.Join(shortDir, "dead-refused.sock")
	}
	ln, err := net.Listen("unix", deadSockPath)
	if err != nil {
		t.Fatal(err)
	}
	_ = os.Chmod(deadSockPath, 0o600)
	// Close the underlying fd via syscall or recreate dead socket? On Go net.UnixListener.Close() unlinks the socket!
	// Use unix.Bind directly to create an unattached ECONNREFUSED socket file without Go's auto-unlink!
	_ = ln.Close()
	fd, err := unix.Socket(unix.AF_UNIX, unix.SOCK_STREAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	if err := unix.Bind(fd, &unix.SockaddrUnix{Name: deadSockPath}); err != nil {
		_ = unix.Close(fd)
		t.Fatal(err)
	}
	_ = os.Chmod(deadSockPath, 0o600)
	_ = unix.Close(fd) // closed without listen => ECONNREFUSED while socket file remains on disk

	refusedDesc := filepath.Join(runtimeDir, "dead-refused.json")
	writeDescriptorFile(t, refusedDesc, Descriptor{
		Version:        1,
		CoreInstanceID: "dead-refused",
		Socket:         deadSockPath,
		Token:          "secret",
		Mode:           "read_only",
		PID:            999999,
		Platform:       "headless",
	}, 0o600)

	found, err := Discover(runtimeDir, euid)
	if err != nil {
		t.Fatalf("Discover failed: %v", err)
	}
	if len(found) != 0 {
		t.Fatalf("expected 0 live instances, got %d", len(found))
	}
	if _, err := os.Lstat(missingSockDesc); !os.IsNotExist(err) {
		t.Fatalf("expected dead-missing descriptor to be unlinked, stat err=%v", err)
	}
	if _, err := os.Lstat(refusedDesc); !os.IsNotExist(err) {
		t.Fatalf("expected dead-refused descriptor to be unlinked, stat err=%v", err)
	}
	if _, err := os.Lstat(deadSockPath); !os.IsNotExist(err) {
		t.Fatalf("expected dead-refused socket to be unlinked, stat err=%v", err)
	}
}

func TestSocketInodePinningAndPermissionCheck(t *testing.T) {
	euid := uint32(os.Geteuid())
	base := t.TempDir()
	runtimeDir := filepath.Join(base, "rt")
	srv := startFakeBEAM(t, runtimeDir, "pin-inst", "read_only", strPtr(base))

	instances, err := Discover(runtimeDir, euid)
	if err != nil || len(instances) != 1 {
		t.Fatalf("Discover failed: %v, len=%d", err, len(instances))
	}
	inst := instances[0]

	// 1. Degrade socket permissions before Connect -> rejected before sending hello!
	if err := os.Chmod(srv.socketPath, 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := Connect(inst, euid); err == nil {
		t.Fatal("expected Connect to reject 0o644 socket")
	}
	if srv.helloCount() != 0 {
		t.Fatalf("hello was sent to insecure 0o644 socket!")
	}
	_ = os.Chmod(srv.socketPath, 0o600)

	// 2. Connect normally and make one successful request.
	client, err := Connect(inst, euid)
	if err != nil {
		t.Fatalf("Connect failed: %v", err)
	}
	defer client.Close()

	if _, err := client.CallTool("get_context", map[string]any{}); err != nil {
		t.Fatalf("first CallTool failed: %v", err)
	}

	// 3. Replace socket at same path (new inode!) -> next request MUST detect inode change and refuse!
	_ = srv.listener.Close()
	_ = os.Remove(srv.socketPath)
	impostorLn, err := net.Listen("unix", srv.socketPath)
	if err != nil {
		t.Fatal(err)
	}
	defer impostorLn.Close()
	_ = os.Chmod(srv.socketPath, 0o600)

	impostorContacted := make(chan struct{}, 1)
	go func() {
		conn, err := impostorLn.Accept()
		if err == nil {
			impostorContacted <- struct{}{}
			_ = conn.Close()
		}
	}()

	_, err = client.CallTool("get_context", map[string]any{})
	if err == nil {
		t.Fatal("expected CallTool to reject socket inode change")
	}
	te, ok := err.(*ToolError)
	if !ok || te.Code != "socket_identity_changed" {
		t.Fatalf("expected socket_identity_changed ToolError, got %v", err)
	}

	select {
	case <-impostorContacted:
		t.Fatal("impostor socket was contacted after inode change!")
	case <-time.After(30 * time.Millisecond):
	}
}

func TestSelectionPrecedenceAndStrictVsUnattached(t *testing.T) {
	euid := uint32(os.Geteuid())
	base := t.TempDir()
	runtimeDir := filepath.Join(base, "rt")
	projA := filepath.Join(base, "proj-a")
	projB := filepath.Join(base, "proj-b")
	projOther := filepath.Join(base, "proj-other")
	for _, p := range []string{projA, projB, projOther} {
		if err := os.MkdirAll(p, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	canonA, _ := CanonicalPath(projA)
	canonB, _ := CanonicalPath(projB)

	// Symlink alias to projA to prove canonical matching.
	symProjA := filepath.Join(base, "proj-a-link")
	if err := os.Symlink(projA, symProjA); err != nil {
		t.Fatal(err)
	}

	// With 0 instances: unattached mode without strict, error with strict.
	if _, _, selErr := SelectStartup(SelectOptions{RuntimeDir: runtimeDir, WorkingDir: projA}, euid); selErr == nil || selErr.Code != "no_live_instances" {
		t.Fatalf("expected no_live_instances, got %+v", selErr)
	}

	// Start 1 instance at projA.
	srvA := startFakeBEAM(t, runtimeDir, "inst-a", "read_only", strPtr(canonA))

	// Single live instance selected even when WorkingDir is projOther (if --project not specified).
	inst, _, selErr := SelectStartup(SelectOptions{RuntimeDir: runtimeDir, WorkingDir: projOther}, euid)
	if selErr != nil || inst.Desc.CoreInstanceID != "inst-a" {
		t.Fatalf("expected single live inst-a fallback, got inst=%+v err=%+v", inst, selErr)
	}

	// Explicit --project projOther must NOT silently attach to inst-a (projA)!
	if _, _, selErr := SelectStartup(SelectOptions{RuntimeDir: runtimeDir, ProjectPath: projOther}, euid); selErr == nil || selErr.Code != "project_not_matched" {
		t.Fatalf("expected project_not_matched when explicit --project differs, got %+v", selErr)
	}

	// Start 2nd instance at projB.
	srvB := startFakeBEAM(t, runtimeDir, "inst-b", "sessions", strPtr(canonB))

	// Ambiguous when WorkingDir is projOther.
	_, cands, selErr := SelectStartup(SelectOptions{RuntimeDir: runtimeDir, WorkingDir: projOther}, euid)
	if selErr == nil || selErr.Code != "ambiguous_instance" || len(cands) != 2 {
		t.Fatalf("expected ambiguous_instance with 2 candidates, got cands=%d err=%+v", len(cands), selErr)
	}

	// Canonical --project symlink resolves uniquely to inst-a.
	inst, _, selErr = SelectStartup(SelectOptions{RuntimeDir: runtimeDir, ProjectPath: symProjA}, euid)
	if selErr != nil || inst.Desc.CoreInstanceID != "inst-a" {
		t.Fatalf("expected symlinked --project to resolve inst-a, got %+v err=%+v", inst, selErr)
	}

	// PWD resolves uniquely to inst-b.
	inst, _, selErr = SelectStartup(SelectOptions{RuntimeDir: runtimeDir, WorkingDir: projB}, euid)
	if selErr != nil || inst.Desc.CoreInstanceID != "inst-b" {
		t.Fatalf("expected PWD to resolve inst-b, got %+v err=%+v", inst, selErr)
	}

	// Explicit --instance overrides PWD.
	inst, _, selErr = SelectStartup(SelectOptions{RuntimeDir: runtimeDir, InstanceID: srvA.instanceID, WorkingDir: projB}, euid)
	if selErr != nil || inst.Desc.CoreInstanceID != "inst-a" {
		t.Fatalf("expected --instance to override PWD, got %+v err=%+v", inst, selErr)
	}

	// Explicit --descriptor overrides --project.
	inst, _, selErr = SelectStartup(SelectOptions{RuntimeDir: runtimeDir, DescriptorPath: srvB.descriptorPath, ProjectPath: projA}, euid)
	if selErr != nil || inst.Desc.CoreInstanceID != "inst-b" {
		t.Fatalf("expected --descriptor to override --project, got %+v err=%+v", inst, selErr)
	}
}

func TestMCPStdioLifecycleUnattachedAndAttached(t *testing.T) {
	euid := uint32(os.Geteuid())
	base := t.TempDir()
	runtimeDir := filepath.Join(base, "rt")
	projA := filepath.Join(base, "proj-a")
	projB := filepath.Join(base, "proj-b")
	_ = os.MkdirAll(projA, 0o755)
	_ = os.MkdirAll(projB, 0o755)
	canonA, _ := CanonicalPath(projA)
	canonB, _ := CanonicalPath(projB)

	_ = startFakeBEAM(t, runtimeDir, "inst-a", "read_only", strPtr(canonA))
	srvB := startFakeBEAM(t, runtimeDir, "inst-b", "sessions", strPtr(canonB))

	// Ambiguous startup without --strict -> unattached mode.
	srv := NewServer(Options{
		SelectOptions: SelectOptions{RuntimeDir: runtimeDir, WorkingDir: base},
	}, euid)
	if selErr := srv.Init(); selErr != nil {
		t.Fatalf("non-strict Init returned error: %v", selErr)
	}
	defer srv.Close()

	var requests bytes.Buffer
	requests.WriteString(`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}` + "\n")
	requests.WriteString(`{"jsonrpc":"2.0","method":"notifications/initialized"}` + "\n")
	requests.WriteString(`{"jsonrpc":"2.0","id":2,"method":"ping"}` + "\n")
	requests.WriteString(`{"jsonrpc":"2.0","id":3,"method":"tools/list"}` + "\n")
	requests.WriteString(`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"get_context","arguments":{}}}` + "\n")
	requests.WriteString(`{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"list_instances","arguments":{}}}` + "\n")
	requests.WriteString(fmt.Sprintf(`{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"select_instance","arguments":{"core_instance_id":%q}}}`+"\n", srvB.instanceID))
	requests.WriteString(`{"jsonrpc":"2.0","id":7,"method":"tools/list"}` + "\n")
	requests.WriteString(`{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"start_session","arguments":{"label":"review"}}}` + "\n")
	requests.WriteString(`{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"read_buffer","arguments":{"path":"missing.ex"}}}` + "\n")

	var out bytes.Buffer
	if err := srv.Serve(&requests, &out); err != nil {
		t.Fatalf("Serve failed: %v", err)
	}

	lines := splitNonEmptyLines(t, &out)
	// Notification id-less message #2 produces no reply, so 9 replies total.
	if len(lines) != 9 {
		t.Fatalf("expected 9 JSON-RPC replies, got %d:\n%s", len(lines), out.String())
	}

	// Reply 1: initialize
	r1 := decodeRPC(t, lines[0])
	if r1["result"].(map[string]any)["protocolVersion"] != "2025-11-25" {
		t.Fatalf("unexpected initialize reply: %v", r1)
	}

	// Reply 3: unattached tools/list => only list_instances, select_instance
	r3 := decodeRPC(t, lines[2])
	tools3 := r3["result"].(map[string]any)["tools"].([]any)
	if len(tools3) != 2 {
		t.Fatalf("expected 2 tools when unattached, got %d", len(tools3))
	}

	// Reply 4: get_context rejected with instance_not_selected + candidates (and NO token)
	if strings.Contains(lines[3], srvB.token) || strings.Contains(lines[3], "secret") {
		t.Fatalf("bearer token leaked in error response: %s", lines[3])
	}
	r4 := decodeRPC(t, lines[3])
	res4 := r4["result"].(map[string]any)
	if res4["isError"] != true {
		t.Fatalf("expected isError:true for unattached get_context, got %v", res4)
	}
	errPayload4 := decodeTextPayload(t, res4)
	if errPayload4["code"] != "instance_not_selected" {
		t.Fatalf("expected instance_not_selected, got %v", errPayload4)
	}
	if len(errPayload4["candidates"].([]any)) != 2 {
		t.Fatalf("expected 2 candidates, got %v", errPayload4["candidates"])
	}

	// Reply 5: list_instances (no token!)
	if strings.Contains(lines[4], srvB.token) || strings.Contains(lines[4], "secret") {
		t.Fatalf("bearer token leaked in list_instances: %s", lines[4])
	}
	r5 := decodeRPC(t, lines[4])
	sc5 := r5["result"].(map[string]any)["structuredContent"].(map[string]any)
	if len(sc5["instances"].([]any)) != 2 {
		t.Fatalf("expected 2 instances in list_instances, got %v", sc5)
	}

	// Reply 6: select_instance inst-b
	r6 := decodeRPC(t, lines[5])
	sc6 := r6["result"].(map[string]any)["structuredContent"].(map[string]any)
	if sc6["attached"] != true || sc6["core_instance_id"] != "inst-b" {
		t.Fatalf("unexpected select_instance reply: %v", sc6)
	}

	// Reply 7: attached tools/list (2 local + 12 sessions = 14)
	r7 := decodeRPC(t, lines[6])
	tools7 := r7["result"].(map[string]any)["tools"].([]any)
	if len(tools7) != 14 {
		t.Fatalf("expected 14 tools when attached in sessions mode, got %d", len(tools7))
	}

	// Reply 8: start_session succeeds via AF_UNIX
	r8 := decodeRPC(t, lines[7])
	sc8 := r8["result"].(map[string]any)["structuredContent"].(map[string]any)
	if sc8["instance"] != "inst-b" || sc8["tool"] != "start_session" {
		t.Fatalf("unexpected start_session reply: %v", sc8)
	}

	// Reply 9: BEAM tool error propagates cleanly
	r9 := decodeRPC(t, lines[8])
	res9 := r9["result"].(map[string]any)
	if res9["isError"] != true {
		t.Fatalf("expected isError:true for not_found, got %v", res9)
	}
	errPayload9 := decodeTextPayload(t, res9)
	if errPayload9["code"] != "not_found" {
		t.Fatalf("expected not_found error, got %v", errPayload9)
	}
}

func TestContentLengthFramingAndServerStoppedDetach(t *testing.T) {
	euid := uint32(os.Geteuid())
	base := t.TempDir()
	runtimeDir := filepath.Join(base, "rt")
	srvFake := startFakeBEAM(t, runtimeDir, "cl-inst", "read_only", strPtr(base))
	srvFake.mu.Lock()
	srvFake.stopAfterOne = true
	srvFake.mu.Unlock()

	srv := NewServer(Options{
		SelectOptions: SelectOptions{RuntimeDir: runtimeDir, InstanceID: "cl-inst"},
		Strict:        true,
	}, euid)
	if selErr := srv.Init(); selErr != nil {
		t.Fatalf("Init failed: %v", selErr)
	}
	defer srv.Close()

	req1 := `{"jsonrpc":"2.0","id":"a","method":"tools/call","params":{"name":"get_context","arguments":{}}}`
	req2 := `{"jsonrpc":"2.0","id":"b","method":"tools/call","params":{"name":"get_context","arguments":{}}}`

	var in bytes.Buffer
	fmt.Fprintf(&in, "Content-Length: %d\r\n\r\n%s", len(req1), req1)
	fmt.Fprintf(&in, "Content-Length: %d\r\n\r\n%s", len(req2), req2)

	var out bytes.Buffer
	if err := srv.Serve(&in, &out); err != nil {
		t.Fatalf("Serve failed: %v", err)
	}

	// Read two Content-Length framed replies.
	reader := bufio.NewReader(&out)
	body1, mode1, err := readMCPMessage(reader)
	if err != nil || mode1 != framingContentLength {
		t.Fatalf("expected Content-Length reply 1, err=%v mode=%v", err, mode1)
	}
	body2, mode2, err := readMCPMessage(reader)
	if err != nil || mode2 != framingContentLength {
		t.Fatalf("expected Content-Length reply 2, err=%v mode=%v", err, mode2)
	}

	r1 := decodeRPC(t, string(body1))
	err1 := decodeTextPayload(t, r1["result"].(map[string]any))
	if err1["code"] != "server_stopped" {
		t.Fatalf("expected server_stopped on first call, got %v", err1)
	}

	// After server_stopped detached, second call must report instance_not_selected.
	r2 := decodeRPC(t, string(body2))
	err2 := decodeTextPayload(t, r2["result"].(map[string]any))
	if err2["code"] != "instance_not_selected" {
		t.Fatalf("expected instance_not_selected after detach, got %v", err2)
	}
}

func splitNonEmptyLines(t *testing.T, buf *bytes.Buffer) []string {
	t.Helper()
	var lines []string
	for _, line := range strings.Split(buf.String(), "\n") {
		if strings.TrimSpace(line) != "" {
			lines = append(lines, line)
		}
	}
	return lines
}

func decodeRPC(t *testing.T, line string) map[string]any {
	t.Helper()
	var m map[string]any
	if err := json.Unmarshal([]byte(line), &m); err != nil {
		t.Fatalf("unmarshal %q: %v", line, err)
	}
	return m
}

func decodeTextPayload(t *testing.T, res map[string]any) map[string]any {
	t.Helper()
	content := res["content"].([]any)
	text := content[0].(map[string]any)["text"].(string)
	var m map[string]any
	if err := json.Unmarshal([]byte(text), &m); err != nil {
		t.Fatalf("unmarshal text %q: %v", text, err)
	}
	return m
}
