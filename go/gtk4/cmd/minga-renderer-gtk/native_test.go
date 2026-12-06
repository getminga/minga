package main

import (
	"fmt"
	"os"
	"os/exec"
	"regexp"
	"runtime"
	"testing"

	"github.com/diamondburned/gotk4/pkg/gtk/v4"
)

// nativeGTKTest runs each native fixture in a fresh test process. GTK initialization is process-global, even after a failed display connection, and GTK calls must stay on the initializing OS thread. Neither state can safely be reused by another Go test goroutine.
func nativeGTKTest(t *testing.T) bool {
	t.Helper()
	const childEnv = "MINGA_NATIVE_GTK_TEST"
	const noDisplay = 77
	if os.Getenv(childEnv) == t.Name() {
		runtime.LockOSThread()
		if !gtk.InitCheck() {
			for _, name := range []string{"DISPLAY", "WAYLAND_DISPLAY", "WAYLAND_SOCKET", "BROADWAY_DISPLAY"} {
				if os.Getenv(name) != "" {
					t.Fatalf("GTK could not initialize the configured display (%s)", name)
				}
			}
			fmt.Fprintln(os.Stderr, "GTK display unavailable")
			os.Exit(noDisplay)
		}
		return true
	}

	cmd := exec.Command(os.Args[0], "-test.run=^"+regexp.QuoteMeta(t.Name())+"$", "-test.v", "-test.count=1", "-test.timeout=60s")
	cmd.Env = append(os.Environ(), childEnv+"="+t.Name())
	output, err := cmd.CombinedOutput()
	if exit, ok := err.(*exec.ExitError); ok && exit.ExitCode() == noDisplay {
		t.Skipf("%s", output)
	}
	if err != nil {
		t.Fatalf("native GTK fixture: %v\n%s", err, output)
	}
	t.Logf("%s", output)
	return false
}
