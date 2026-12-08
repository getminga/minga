package setup

import (
	"encoding/json"
	"errors"
	"net"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"

	"github.com/getminga/minga/go/mcp/internal/bridge"
)

func makeExecutable(t *testing.T, path string) string {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte("#!/bin/sh\nexit 0\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	return path
}

func baseTestDeps(home string, project string) Deps {
	return Deps{
		LookupPath:  func(string) (string, error) { return "", errors.New("not found") },
		UserHomeDir: func() (string, error) { return home, nil },
		Getwd:       func() (string, error) { return project, nil },
		Executable:  func() (string, error) { return "/nonexistent/minga-mcp", nil },
		Getenv:      func(string) string { return "" },
		Stat:        os.Stat,
		RunCmd: func(string, string, ...string) ([]byte, error) {
			return nil, errors.New("unexpected RunCmd")
		},
		GOOS: "linux",
		EUID: uint32(os.Geteuid()),
	}
}

func TestResolveMingaBinaryLayouts(t *testing.T) {
	root := t.TempDir()

	// 1. Bundled Minga.app sibling: Contents/Resources/bin/minga-mcp -> Contents/Resources/bin/minga
	appBinDir := filepath.Join(root, "Minga.app", "Contents", "Resources", "bin")
	appMinga := makeExecutable(t, filepath.Join(appBinDir, "minga"))
	appMCP := makeExecutable(t, filepath.Join(appBinDir, "minga-mcp"))
	deps := baseTestDeps(root, root)
	deps.Executable = func() (string, error) { return appMCP, nil }
	got, err := ResolveMingaBinary("", deps)
	if err != nil {
		t.Fatalf("ResolveMingaBinary(app sibling) error: %v", err)
	}
	if got != appMinga {
		t.Fatalf("expected %q, got %q", appMinga, got)
	}

	// 2. Bundled Minga.app release priv: Contents/Resources/release/lib/minga-0.1.0/priv/minga-mcp -> Contents/Resources/bin/minga
	privMCP := makeExecutable(t, filepath.Join(root, "Minga.app", "Contents", "Resources", "release", "lib", "minga-0.1.0", "priv", "minga-mcp"))
	deps.Executable = func() (string, error) { return privMCP, nil }
	got, err = ResolveMingaBinary("", deps)
	if err != nil {
		t.Fatalf("ResolveMingaBinary(app priv) error: %v", err)
	}
	if got != appMinga {
		t.Fatalf("expected %q, got %q", appMinga, got)
	}

	// 3. Source checkout: priv/minga-mcp -> bin/minga
	checkout := filepath.Join(root, "checkout")
	checkoutMinga := makeExecutable(t, filepath.Join(checkout, "bin", "minga"))
	checkoutMCP := makeExecutable(t, filepath.Join(checkout, "priv", "minga-mcp"))
	deps.Executable = func() (string, error) { return checkoutMCP, nil }
	got, err = ResolveMingaBinary("", deps)
	if err != nil {
		t.Fatalf("ResolveMingaBinary(checkout) error: %v", err)
	}
	if got != checkoutMinga {
		t.Fatalf("expected %q, got %q", checkoutMinga, got)
	}

	// 4. PATH fallback
	pathMinga := makeExecutable(t, filepath.Join(root, "pathbin", "minga"))
	deps.Executable = func() (string, error) { return "/nonexistent/minga-mcp", nil }
	deps.LookupPath = func(file string) (string, error) {
		if file == "minga" {
			return pathMinga, nil
		}
		return "", errors.New("not found")
	}
	got, err = ResolveMingaBinary("", deps)
	if err != nil {
		t.Fatalf("ResolveMingaBinary(PATH) error: %v", err)
	}
	if got != pathMinga {
		t.Fatalf("expected %q, got %q", pathMinga, got)
	}

	// 5. MINGA_BIN env override wins over PATH and Executable
	envMinga := makeExecutable(t, filepath.Join(root, "override", "minga"))
	deps.Getenv = func(k string) string {
		if k == "MINGA_BIN" {
			return envMinga
		}
		return ""
	}
	got, err = ResolveMingaBinary("", deps)
	if err != nil {
		t.Fatalf("ResolveMingaBinary(MINGA_BIN) error: %v", err)
	}
	if got != envMinga {
		t.Fatalf("expected %q, got %q", envMinga, got)
	}

	// 6. Explicit --minga-bin override wins over MINGA_BIN
	cliMinga := makeExecutable(t, filepath.Join(root, "cli", "minga"))
	got, err = ResolveMingaBinary(cliMinga, deps)
	if err != nil {
		t.Fatalf("ResolveMingaBinary(cli override) error: %v", err)
	}
	if got != cliMinga {
		t.Fatalf("expected %q, got %q", cliMinga, got)
	}

	// 7. Missing binary returns clear error
	missingDeps := baseTestDeps(root, root)
	if _, err := ResolveMingaBinary("", missingDeps); err == nil {
		t.Fatal("expected error when no minga binary exists")
	}
}

func TestSetupDryRunMakesZeroFilesystemWrites(t *testing.T) {
	root := t.TempDir()
	home := filepath.Join(root, "home")
	project := filepath.Join(root, "proj")
	if err := os.MkdirAll(home, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(project, 0o755); err != nil {
		t.Fatal(err)
	}
	mingaBin := makeExecutable(t, filepath.Join(root, "bin", "minga"))
	deps := baseTestDeps(home, project)
	deps.LookupPath = func(file string) (string, error) {
		switch file {
		case "claude", "codex", "omp":
			return "/usr/local/bin/" + file, nil
		default:
			return "", errors.New("not found")
		}
	}

	report, err := RunSetup(SetupOptions{
		Apply:    false,
		MingaBin: mingaBin,
	}, deps)
	if err != nil {
		t.Fatalf("RunSetup dry-run error: %v", err)
	}
	if !report.OK || report.Applied {
		t.Fatalf("unexpected report status: ok=%v applied=%v", report.OK, report.Applied)
	}
	if report.MingaBin != mingaBin {
		t.Fatalf("expected minga_bin %q, got %q", mingaBin, report.MingaBin)
	}

	// Verify no files or harness directories were created in home or project.
	for _, p := range []string{
		filepath.Join(home, ".claude.json"),
		filepath.Join(home, ".codex"),
		filepath.Join(home, ".omp"),
		filepath.Join(home, ".cursor"),
		filepath.Join(project, ".mcp.json"),
		filepath.Join(project, ".omp"),
		filepath.Join(project, ".cursor"),
	} {
		if _, statErr := os.Stat(p); !os.IsNotExist(statErr) {
			t.Fatalf("dry-run created unexpected path: %s", p)
		}
	}

	byID := map[string]HarnessReport{}
	for _, h := range report.Harnesses {
		byID[h.ID] = h
	}
	if !byID["claude"].Detected || !byID["codex"].Detected || !byID["omp"].Detected {
		t.Fatalf("expected claude/codex/omp detected, got %+v", byID)
	}
	if byID["pi"].Detected || byID["cursor"].Detected {
		t.Fatalf("unexpected detection for pi/cursor: %+v", byID)
	}
	if !strings.Contains(byID["claude"].Command, mingaBin) {
		t.Fatalf("expected claude command to include %q, got %q", mingaBin, byID["claude"].Command)
	}
	if byID["omp"].Snippet == nil {
		t.Fatal("expected omp snippet in dry-run")
	}
}

func TestAtomicJSONMergeForOmpCursorAndDotMCP(t *testing.T) {
	root := t.TempDir()
	home := filepath.Join(root, "home")
	project := filepath.Join(root, "proj")
	if err := os.MkdirAll(home, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(project, 0o755); err != nil {
		t.Fatal(err)
	}
	mingaBin := makeExecutable(t, filepath.Join(root, "bin", "minga"))
	deps := baseTestDeps(home, project)

	// 1. Fresh omp user config: creates ~/.omp/agent/mcp.json with safe perms.
	report, err := RunSetup(SetupOptions{
		Targets:  []string{"omp"},
		Scope:    "user",
		Apply:    true,
		MingaBin: mingaBin,
	}, deps)
	if err != nil {
		t.Fatalf("omp apply failed: %v", err)
	}
	if !report.OK || len(report.Harnesses) != 1 || report.Harnesses[0].Status != "configured" {
		t.Fatalf("unexpected omp apply report: %+v", report)
	}
	ompPath := filepath.Join(home, ".omp", "agent", "mcp.json")
	info, err := os.Stat(ompPath)
	if err != nil {
		t.Fatalf("expected %s to exist: %v", ompPath, err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("expected 0600 perms on new mcp.json, got %04o", info.Mode().Perm())
	}

	// 2. Existing cursor config with other servers + top-level keys + 0o640 perms.
	cursorPath := filepath.Join(home, ".cursor", "mcp.json")
	if err := os.MkdirAll(filepath.Dir(cursorPath), 0o755); err != nil {
		t.Fatal(err)
	}
	existing := `{"theme":"dark","mcpServers":{"github":{"command":"npx","args":["-y","gh"]}}}`
	if err := os.WriteFile(cursorPath, []byte(existing), 0o640); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(cursorPath, 0o640); err != nil {
		t.Fatal(err)
	}

	report, err = RunSetup(SetupOptions{
		Targets:  []string{"cursor"},
		Scope:    "user",
		Apply:    true,
		MingaBin: mingaBin,
	}, deps)
	if err != nil || !report.OK {
		t.Fatalf("cursor apply failed: err=%v report=%+v", err, report)
	}

	raw, err := os.ReadFile(cursorPath)
	if err != nil {
		t.Fatal(err)
	}
	var parsed map[string]any
	if err := json.Unmarshal(raw, &parsed); err != nil {
		t.Fatal(err)
	}
	if parsed["theme"] != "dark" {
		t.Fatalf("lost unrelated top-level key: %v", parsed)
	}
	servers := parsed["mcpServers"].(map[string]any)
	if _, ok := servers["github"]; !ok {
		t.Fatalf("lost existing github server: %v", servers)
	}
	mingaEntry := servers["minga"].(map[string]any)
	if mingaEntry["command"] != mingaBin {
		t.Fatalf("unexpected minga command: %v", mingaEntry)
	}
	cursorInfo, _ := os.Stat(cursorPath)
	if cursorInfo.Mode().Perm() != 0o640 {
		t.Fatalf("expected preserved 0640 perms, got %04o", cursorInfo.Mode().Perm())
	}

	// 3. Project .mcp.json (`json` target defaults to project scope).
	report, err = RunSetup(SetupOptions{
		Targets:  []string{"json"},
		Apply:    true,
		MingaBin: mingaBin,
	}, deps)
	if err != nil || !report.OK {
		t.Fatalf("json apply failed: err=%v report=%+v", err, report)
	}
	dotMCP := filepath.Join(project, ".mcp.json")
	if !checkJSONRegistered(dotMCP) {
		t.Fatalf("expected %s to contain mcpServers.minga", dotMCP)
	}

	// 4. Malformed JSON is rejected without clobbering.
	malformedContent := "{not valid json"
	if err := os.WriteFile(dotMCP, []byte(malformedContent), 0o600); err != nil {
		t.Fatal(err)
	}
	report, err = RunSetup(SetupOptions{
		Targets:  []string{"json"},
		Apply:    true,
		MingaBin: mingaBin,
	}, deps)
	if err != nil {
		t.Fatalf("unexpected top-level error: %v", err)
	}
	if report.OK || report.Harnesses[0].Status != "failed" || !strings.Contains(report.Harnesses[0].Error, "malformed JSON") {
		t.Fatalf("expected malformed JSON failure, got %+v", report)
	}
	afterRaw, _ := os.ReadFile(dotMCP)
	if string(afterRaw) != malformedContent {
		t.Fatalf("malformed file was clobbered: got %q", string(afterRaw))
	}
}

func TestCLIHarnessesInvocationAndMissingCLIError(t *testing.T) {
	root := t.TempDir()
	home := filepath.Join(root, "home")
	project := filepath.Join(root, "proj")
	_ = os.MkdirAll(home, 0o755)
	_ = os.MkdirAll(project, 0o755)
	mingaBin := makeExecutable(t, filepath.Join(root, "bin", "minga"))

	// 1. Missing CLI returns clear error and does not invoke RunCmd.
	deps := baseTestDeps(home, project)
	report, err := RunSetup(SetupOptions{
		Targets:  []string{"claude", "codex", "pi"},
		Apply:    true,
		MingaBin: mingaBin,
	}, deps)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if report.OK {
		t.Fatal("expected OK=false when CLIs are missing")
	}
	for _, h := range report.Harnesses {
		if h.Status != "failed" || !strings.Contains(h.Error, "not found on PATH") {
			t.Fatalf("expected missing CLI error for %s, got %+v", h.ID, h)
		}
	}

	// 2. When CLIs are on PATH, verify exact commands and working directories.
	type call struct {
		dir  string
		name string
		args []string
	}
	var calls []call
	deps.LookupPath = func(file string) (string, error) {
		return "/mock/bin/" + file, nil
	}
	deps.RunCmd = func(dir string, name string, args ...string) ([]byte, error) {
		calls = append(calls, call{dir: dir, name: name, args: args})
		return []byte("ok"), nil
	}

	report, err = RunSetup(SetupOptions{
		Targets:       []string{"claude", "codex", "pi"},
		Scope:         "user",
		ExplicitScope: true,
		Apply:         true,
		MingaBin:      mingaBin,
	}, deps)
	if err != nil || !report.OK {
		t.Fatalf("expected user CLI apply to succeed, err=%v report=%+v", err, report)
	}

	expectedUser := []call{
		{dir: "", name: "/mock/bin/claude", args: []string{"mcp", "add", "--scope", "user", "minga", "--", mingaBin, "mcp"}},
		{dir: "", name: "/mock/bin/codex", args: []string{"mcp", "add", "minga", "--", mingaBin, "mcp"}},
		{dir: "", name: "/mock/bin/pi", args: []string{"mcp", "add", "--scope", "user", "minga", "--", mingaBin, "mcp"}},
	}
	if !reflect.DeepEqual(calls, expectedUser) {
		t.Fatalf("unexpected user CLI calls:\n got: %+v\nwant: %+v", calls, expectedUser)
	}

	// 3. Project scope passes project dir for claude & pi, rejects explicit codex project scope.
	calls = nil
	report, err = RunSetup(SetupOptions{
		Targets:       []string{"claude", "pi", "codex"},
		Scope:         "project",
		ExplicitScope: true,
		Apply:         true,
		MingaBin:      mingaBin,
	}, deps)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if report.OK {
		t.Fatal("expected OK=false because explicit codex does not support project scope")
	}
	if len(calls) != 2 {
		t.Fatalf("expected 2 CLI calls (claude, pi), got %+v", calls)
	}
	if calls[0].dir != project || !slices.Equal(calls[0].args, []string{"mcp", "add", "--scope", "project", "minga", "--", mingaBin, "mcp"}) {
		t.Fatalf("unexpected project claude call: %+v", calls[0])
	}
	if calls[1].dir != project || !slices.Equal(calls[1].args, []string{"mcp", "add", "--scope", "project", "minga", "--", mingaBin, "mcp"}) {
		t.Fatalf("unexpected project pi call: %+v", calls[1])
	}
}

func TestDoctorInspectsConfigInstancesAndHarnesses(t *testing.T) {
	root := t.TempDir()
	home := filepath.Join(root, "home")
	project := filepath.Join(root, "proj")
	runtimeDir := filepath.Join(root, "rt")
	for _, d := range []string{
		filepath.Join(home, ".config", "minga"),
		filepath.Join(home, ".codex"),
		filepath.Join(home, ".omp", "agent"),
		project,
		runtimeDir,
	} {
		if err := os.MkdirAll(d, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	mingaBin := makeExecutable(t, filepath.Join(root, "bin", "minga"))

	// Config sets :mcp_server to :sessions (with a commented :off line that must be ignored).
	cfgPath := filepath.Join(home, ".config", "minga", "config.exs")
	cfgBody := "# set :mcp_server, :off\nuse Minga.Config\nset :mcp_server, :sessions\n"
	if err := os.WriteFile(cfgPath, []byte(cfgBody), 0o600); err != nil {
		t.Fatal(err)
	}

	// Register in claude (~/.claude.json), codex (~/.codex/config.toml), and omp (~/.omp/agent/mcp.json).
	if err := os.WriteFile(filepath.Join(home, ".claude.json"), []byte(`{"mcpServers":{"minga":{"command":"`+mingaBin+`","args":["mcp"]}}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(home, ".codex", "config.toml"), []byte("[mcp_servers.minga]\ncommand = \""+mingaBin+"\"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(home, ".omp", "agent", "mcp.json"), []byte(`{"mcpServers":{"other":{}}}`), 0o600); err != nil {
		t.Fatal(err)
	}

	// Start a live verified AF_UNIX instance in runtimeDir.
	sockPath := filepath.Join(runtimeDir, "inst-1.sock")
	if len(sockPath) > 95 {
		shortDir, err := os.MkdirTemp("", "mmcp-doc-")
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = os.RemoveAll(shortDir) })
		_ = os.Chmod(shortDir, 0o700)
		sockPath = filepath.Join(shortDir, "inst-1.sock")
	}
	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	_ = os.Chmod(sockPath, 0o600)

	desc := bridge.Descriptor{
		Version:        1,
		CoreInstanceID: "inst-1",
		Socket:         sockPath,
		Token:          "super-secret-token",
		Mode:           "sessions",
		WorkspaceRoot:  &project,
		PID:            os.Getpid(),
		Platform:       "macos",
	}
	descRaw, _ := json.Marshal(desc)
	if err := os.WriteFile(filepath.Join(runtimeDir, "inst-1.json"), descRaw, 0o600); err != nil {
		t.Fatal(err)
	}

	deps := baseTestDeps(home, project)
	deps.LookupPath = func(file string) (string, error) {
		if file == "claude" {
			return "/usr/local/bin/claude", nil
		}
		return "", errors.New("not found")
	}

	doc, err := RunDoctor(DoctorOptions{
		ProjectDir: project,
		RuntimeDir: runtimeDir,
		MingaBin:   mingaBin,
	}, deps)
	if err != nil {
		t.Fatalf("RunDoctor error: %v", err)
	}
	if !doc.OK {
		t.Fatalf("expected doctor OK, got warnings: %v", doc.Warnings)
	}
	if !doc.Config.Enabled || doc.Config.MCPServer != "sessions" || doc.Config.Source != "config.exs" {
		t.Fatalf("unexpected config status: %+v", doc.Config)
	}
	if len(doc.Instances) != 1 || doc.Instances[0].CoreInstanceID != "inst-1" || doc.Instances[0].Mode != "sessions" {
		t.Fatalf("unexpected instances: %+v", doc.Instances)
	}
	docJSON, _ := json.Marshal(doc)
	if strings.Contains(string(docJSON), "super-secret-token") {
		t.Fatalf("doctor leaked token in JSON: %s", string(docJSON))
	}

	byID := map[string]HarnessReport{}
	for _, h := range doc.Harnesses {
		byID[h.ID] = h
	}
	if !byID["claude"].Registered || !byID["codex"].Registered {
		t.Fatalf("expected claude and codex registered, got claude=%+v codex=%+v", byID["claude"], byID["codex"])
	}
	if byID["omp"].Registered || !byID["omp"].Detected {
		t.Fatalf("expected omp detected and unregistered, got %+v", byID["omp"])
	}
}

func TestAntigravitySetupUserAndProjectScopes(t *testing.T) {
	home := t.TempDir()
	project := t.TempDir()

	agyDir := filepath.Join(home, ".gemini", "antigravity")
	if err := os.MkdirAll(agyDir, 0o700); err != nil {
		t.Fatal(err)
	}
	userConfig := filepath.Join(home, ".gemini", "config", "mcp_config.json")
	if err := os.MkdirAll(filepath.Dir(userConfig), 0o700); err != nil {
		t.Fatal(err)
	}
	// Antigravity may create an empty 0-byte mcp_config.json file on disk.
	if err := os.WriteFile(userConfig, []byte{}, 0o600); err != nil {
		t.Fatal(err)
	}

	mingaBin := makeExecutable(t, filepath.Join(home, "bin", "minga"))
	deps := baseTestDeps(home, project)
	dryRun, err := RunSetup(SetupOptions{
		Targets:    []string{"antigravity"},
		Scope:      "user",
		Apply:      false,
		ProjectDir: project,
		MingaBin:   mingaBin,
	}, deps)
	if err != nil {
		t.Fatalf("dryRun error: %v", err)
	}
	if len(dryRun.Harnesses) != 1 || !dryRun.Harnesses[0].Detected || dryRun.Harnesses[0].Registered {
		t.Fatalf("unexpected dryRun harness: %+v", dryRun.Harnesses)
	}
	if dryRun.Harnesses[0].Target != userConfig {
		t.Fatalf("unexpected user target: %s", dryRun.Harnesses[0].Target)
	}

	applied, err := RunSetup(SetupOptions{
		Targets:    []string{"antigravity"},
		Scope:      "user",
		Apply:      true,
		ProjectDir: project,
		MingaBin:   mingaBin,
	}, deps)
	if err != nil {
		t.Fatalf("apply user error: %v", err)
	}
	if !applied.OK || applied.Harnesses[0].Status != "configured" || !applied.Harnesses[0].Registered {
		t.Fatalf("expected antigravity configured, got %+v", applied.Harnesses[0])
	}

	// Project scope targets <project>/.agents/mcp_config.json.
	appliedProj, err := RunSetup(SetupOptions{
		Targets:    []string{"antigravity"},
		Scope:      "project",
		Apply:      true,
		ProjectDir: project,
		MingaBin:   mingaBin,
	}, deps)
	if err != nil {
		t.Fatalf("apply project error: %v", err)
	}
	projConfig := filepath.Join(project, ".agents", "mcp_config.json")
	if appliedProj.Harnesses[0].Target != projConfig || !appliedProj.Harnesses[0].Registered {
		t.Fatalf("unexpected project apply result: %+v", appliedProj.Harnesses[0])
	}
	if !checkJSONRegistered(userConfig) || !checkJSONRegistered(projConfig) {
		t.Fatal("expected minga registered in both user and project Antigravity configs")
	}
}

func TestApplyJSONMergeEmptyAndInvalidFiles(t *testing.T) {
	dir := t.TempDir()
	emptyPath := filepath.Join(dir, "empty.json")
	if err := os.WriteFile(emptyPath, []byte("   \n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := ApplyJSONMerge(emptyPath, "/usr/local/bin/minga", 0o700); err != nil {
		t.Fatalf("expected empty JSON file to merge cleanly, got: %v", err)
	}
	if !checkJSONRegistered(emptyPath) {
		t.Fatal("expected minga registered in previously empty file")
	}

	badPath := filepath.Join(dir, "bad.json")
	if err := os.WriteFile(badPath, []byte("{not json"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := ApplyJSONMerge(badPath, "/usr/local/bin/minga", 0o700); err == nil {
		t.Fatal("expected malformed non-empty JSON file to fail")
	}
}

func TestLookupPathWithFallbackFindsUserToolDirs(t *testing.T) {
	home := t.TempDir()
	localBin := filepath.Join(home, ".local", "bin")
	if err := os.MkdirAll(localBin, 0o755); err != nil {
		t.Fatal(err)
	}
	fakeClaude := filepath.Join(localBin, "claude")
	if err := os.WriteFile(fakeClaude, []byte("#!/bin/sh\nexit 0\n"), 0o755); err != nil {
		t.Fatal(err)
	}

	found, err := lookupPathWithFallback(
		"claude",
		func(string) (string, error) { return "", errors.New("not found") },
		func() (string, error) { return home, nil },
		os.Stat,
	)
	if err != nil {
		t.Fatalf("expected fallback lookup to succeed, got: %v", err)
	}
	if found != fakeClaude {
		t.Fatalf("expected %s, got %s", fakeClaude, found)
	}
}
