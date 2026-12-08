package main

import (
	"bytes"
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/getminga/minga/go/mcp/internal/bridge"
	"github.com/getminga/minga/go/mcp/internal/setup"
)

func TestStrictExitsNonzeroWithStructuredCandidates(t *testing.T) {
	base := t.TempDir()
	runtimeDir := filepath.Join(base, "rt")
	if err := os.MkdirAll(runtimeDir, 0o700); err != nil {
		t.Fatal(err)
	}

	// 1. No live instances under --strict -> exits 1 with JSON on stderr.
	var out, errOut bytes.Buffer
	code := run([]string{"--runtime-dir", runtimeDir, "--strict"}, strings.NewReader(""), &out, &errOut)
	if code != 1 {
		t.Fatalf("expected exit 1 with --strict and 0 instances, got %d (stderr=%s)", code, errOut.String())
	}
	var payload map[string]any
	if err := json.Unmarshal(bytes.TrimSpace(errOut.Bytes()), &payload); err != nil {
		t.Fatalf("expected JSON on stderr, got %q (%v)", errOut.String(), err)
	}
	if payload["ok"] != false || payload["code"] != "no_live_instances" {
		t.Fatalf("unexpected strict stderr payload: %v", payload)
	}

	// 2. Two live instances under --strict -> exits 1 with 2 candidates and no token leaked.
	for _, id := range []string{"cli-a", "cli-b"} {
		sockPath := filepath.Join(runtimeDir, id+".sock")
		if len(sockPath) > 95 {
			shortDir, err := os.MkdirTemp("", "mmcp-cli-")
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { _ = os.RemoveAll(shortDir) })
			_ = os.Chmod(shortDir, 0o700)
			sockPath = filepath.Join(shortDir, id+".sock")
		}
		ln, err := net.Listen("unix", sockPath)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = ln.Close() })
		_ = os.Chmod(sockPath, 0o600)

		desc := bridge.Descriptor{
			Version:        1,
			CoreInstanceID: id,
			Socket:         sockPath,
			Token:          "secret-token-" + id,
			Mode:           "read_only",
			PID:            os.Getpid(),
			Platform:       "headless",
		}
		raw, _ := json.Marshal(desc)
		descPath := filepath.Join(runtimeDir, id+".json")
		if err := os.WriteFile(descPath, raw, 0o600); err != nil {
			t.Fatal(err)
		}
	}

	out.Reset()
	errOut.Reset()
	code = run([]string{"--runtime-dir", runtimeDir, "--strict"}, strings.NewReader(""), &out, &errOut)
	if code != 1 {
		t.Fatalf("expected exit 1 with --strict and 2 ambiguous instances, got %d", code)
	}
	if strings.Contains(errOut.String(), "secret-token") {
		t.Fatalf("token leaked to stderr: %s", errOut.String())
	}
	payload = nil
	if err := json.Unmarshal(bytes.TrimSpace(errOut.Bytes()), &payload); err != nil {
		t.Fatalf("expected JSON on stderr, got %q (%v)", errOut.String(), err)
	}
	if payload["code"] != "ambiguous_instance" || len(payload["candidates"].([]any)) != 2 {
		t.Fatalf("unexpected ambiguous strict payload: %v", payload)
	}
}

func TestHelpVersionAndUnexpectedArgs(t *testing.T) {
	var out, errOut bytes.Buffer
	if code := run([]string{"--help"}, strings.NewReader(""), &out, &errOut); code != 0 {
		t.Fatalf("--help exited %d", code)
	}
	if !strings.Contains(out.String(), "--instance") {
		t.Fatalf("help missing --instance: %s", out.String())
	}

	out.Reset()
	errOut.Reset()
	if code := run([]string{"--version"}, strings.NewReader(""), &out, &errOut); code != 0 {
		t.Fatalf("--version exited %d", code)
	}
	if !strings.Contains(out.String(), "minga-mcp") {
		t.Fatalf("unexpected version output: %s", out.String())
	}

	out.Reset()
	errOut.Reset()
	if code := run([]string{"bogus"}, strings.NewReader(""), &out, &errOut); code != 2 {
		t.Fatalf("unexpected arg exited %d, expected 2", code)
	}
}

func TestSetupAndDoctorCLI(t *testing.T) {
	base := t.TempDir()
	home := filepath.Join(base, "home")
	project := filepath.Join(base, "proj")
	runtimeDir := filepath.Join(base, "rt")
	_ = os.MkdirAll(home, 0o755)
	_ = os.MkdirAll(project, 0o755)
	_ = os.MkdirAll(runtimeDir, 0o700)

	mingaBin := filepath.Join(base, "minga")
	if err := os.WriteFile(mingaBin, []byte("#!/bin/sh\nexit 0\n"), 0o755); err != nil {
		t.Fatal(err)
	}

	deps := setup.Deps{
		LookupPath:  func(string) (string, error) { return "", os.ErrNotExist },
		UserHomeDir: func() (string, error) { return home, nil },
		Getwd:       func() (string, error) { return project, nil },
		Executable:  func() (string, error) { return "/nonexistent/minga-mcp", nil },
		Getenv:      func(string) string { return "" },
		Stat:        os.Stat,
		GOOS:        "linux",
		EUID:        uint32(os.Geteuid()),
	}

	// setup --help and doctor --help
	var out, errOut bytes.Buffer
	if code := runSetup([]string{"--help"}, &out, &errOut, deps); code != 0 || !strings.Contains(out.String(), "--apply") {
		t.Fatalf("setup --help failed: code=%d out=%s err=%s", code, out.String(), errOut.String())
	}

	out.Reset()
	errOut.Reset()
	if code := runDoctor([]string{"--help"}, &out, &errOut, deps); code != 0 || !strings.Contains(out.String(), "--runtime-dir") {
		t.Fatalf("doctor --help failed: code=%d out=%s err=%s", code, out.String(), errOut.String())
	}

	// setup json --apply --json (flags AFTER target positional arg!)
	out.Reset()
	errOut.Reset()
	code := runSetup([]string{"json", "--apply", "--json", "--project", project, "--minga-bin", mingaBin}, &out, &errOut, deps)
	if code != 0 {
		t.Fatalf("setup json --apply --json exited %d: out=%s err=%s", code, out.String(), errOut.String())
	}
	var setupPayload setup.SetupReport
	if err := json.Unmarshal(out.Bytes(), &setupPayload); err != nil {
		t.Fatalf("invalid setup JSON: %v\n%s", err, out.String())
	}
	if !setupPayload.OK || !setupPayload.Applied || len(setupPayload.Harnesses) != 1 || !setupPayload.Harnesses[0].Registered {
		t.Fatalf("unexpected setup payload: %+v", setupPayload)
	}

	// doctor --json sees the newly written .mcp.json and reports config off.
	out.Reset()
	errOut.Reset()
	code = runDoctor([]string{"--json", "--project", project, "--runtime-dir", runtimeDir, "--minga-bin", mingaBin}, &out, &errOut, deps)
	if code != 0 {
		t.Fatalf("doctor --json exited %d: out=%s err=%s", code, out.String(), errOut.String())
	}
	var docPayload setup.DoctorReport
	if err := json.Unmarshal(out.Bytes(), &docPayload); err != nil {
		t.Fatalf("invalid doctor JSON: %v\n%s", err, out.String())
	}
	if !docPayload.OK || docPayload.Config.Enabled || docPayload.Config.MCPServer != "off" {
		t.Fatalf("unexpected doctor config: %+v", docPayload.Config)
	}
	foundJSON := false
	for _, h := range docPayload.Harnesses {
		if h.ID == "json" {
			foundJSON = true
			if !h.Registered {
				t.Fatalf("expected doctor to see json registered, got %+v", h)
			}
		}
	}
	if !foundJSON {
		t.Fatal("doctor missing json harness")
	}

	// Unknown flag returns 2.
	out.Reset()
	errOut.Reset()
	if code := runSetup([]string{"--bogus"}, &out, &errOut, deps); code != 2 {
		t.Fatalf("expected exit 2 for unknown flag, got %d", code)
	}
}
