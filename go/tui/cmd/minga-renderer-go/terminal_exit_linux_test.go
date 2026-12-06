//go:build linux

package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"

	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
	"golang.org/x/sys/unix"
)

// The actual renderer must exit even if the peer stops reading stdout but keeps
// its stdin pipe open. Unlike io.Pipe, close cannot interrupt an inherited blocking read.
func TestWriteSideDisconnectRestoresTitleWithStdinOpen(t *testing.T) {
	if raceEnabled {
		t.Skip("Bubble Tea's real PTY cancelreader has a known race; controlled I/O tests cover the race suite")
	}
	if os.Getenv("MINGA_TEST_WRITE_DISCONNECT") == "1" {
		flags, err := unix.FcntlInt(os.Stdin.Fd(), unix.F_GETFL, 0)
		if err != nil || flags&unix.O_NONBLOCK != 0 {
			fmt.Fprintf(os.Stderr, "stdin must be inherited and blocking: flags=%d error=%v\n", flags, err)
			os.Exit(2)
		}
		main()
		os.Exit(0)
	}

	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	master, slave := openTestPTY(t)
	deadline, _ := ctx.Deadline()
	if err := master.SetReadDeadline(deadline); err != nil {
		t.Fatal(err)
	}

	var fds [2]int
	if err := unix.Pipe2(fds[:], unix.O_CLOEXEC); err != nil {
		t.Fatal(err)
	}
	inputReader := os.NewFile(uintptr(fds[0]), "renderer stdin")
	inputWriter := os.NewFile(uintptr(fds[1]), "peer stdin writer")
	defer inputReader.Close()
	defer inputWriter.Close() // Deliberately kept open until after Wait.
	outputReader, outputWriter, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer outputReader.Close()
	defer outputWriter.Close()

	command := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestWriteSideDisconnectRestoresTitleWithStdinOpen$")
	command.Env = append(os.Environ(), "MINGA_TEST_WRITE_DISCONNECT=1", "MINGA_TTY="+slave.Name(), "TERM=foot", "TERM_PROGRAM=", "KITTY_WINDOW_ID=", "TMUX=", "STY=", "SSH_TTY=", "SSH_CONNECTION=", "SSH_CLIENT=")
	command.Stdin, command.Stdout = inputReader, outputWriter
	var stderr bytes.Buffer
	command.Stderr = &stderr
	if err := command.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() {
		if command.ProcessState == nil {
			_ = command.Process.Kill()
			_ = command.Wait()
		}
	}()
	_ = outputWriter.Close()
	for _, opcode := range []byte{generated.OPReady, generated.OPTerminalReport} {
		packet, err := protocol.ReadPacket(outputReader)
		if err != nil || len(packet) == 0 || packet[0] != opcode {
			t.Fatalf("startup packet %x, want opcode %x: %v", packet, opcode, err)
		}
	}
	const title = "Distinctive write-side test"
	packet := append([]byte{generated.OPSetTitle, 0, byte(len(title))}, title...)
	if err := protocol.WritePacket(inputWriter, packet); err != nil {
		t.Fatal(err)
	}
	// Begin another packet without completing its header. After these bytes
	// are consumed, the reader has no way to finish it until the peer writes again.
	if _, err := inputWriter.Write([]byte{0}); err != nil {
		t.Fatal(err)
	}
	var raw bytes.Buffer
	var chunk [4096]byte
	for !bytes.Contains(raw.Bytes(), []byte(ansi.SetWindowTitle(title))) {
		n, err := master.Read(chunk[:])
		raw.Write(chunk[:n])
		if err != nil {
			t.Fatalf("title not painted: %v; output %q", err, raw.Bytes())
		}
	}
	for {
		pending, err := unix.IoctlGetInt(int(inputReader.Fd()), unix.TIOCINQ)
		if err != nil {
			t.Fatal(err)
		}
		if pending == 0 {
			break
		}
		select {
		case <-ctx.Done():
			t.Fatal("renderer did not consume partial packet")
		case <-time.After(time.Millisecond):
		}
	}
	if err := outputReader.Close(); err != nil {
		t.Fatal(err)
	}
	if _, err := master.Write([]byte("a")); err != nil {
		t.Fatal(err)
	}
	// Drain the PTY while waiting for the actual process to exit. Do not close
	// the peer's stdin writer to unblock the renderer.
	drained := make(chan error, 1)
	go func() {
		_, err := io.Copy(&raw, master)
		drained <- err
	}()
	waitErr := command.Wait()
	_ = slave.Close()
	if err := <-drained; err != nil && !errors.Is(err, unix.EIO) {
		t.Fatalf("drain terminal: %v", err)
	}
	if ctx.Err() != nil {
		t.Fatalf("renderer did not exit with stdin still open: %v; output %q", ctx.Err(), raw.Bytes())
	}
	var exitErr *exec.ExitError
	if !errors.As(waitErr, &exitErr) || exitErr.ExitCode() != 1 || !bytes.Contains(stderr.Bytes(), []byte("output transport failed")) || !bytes.Contains(stderr.Bytes(), []byte("broken pipe")) {
		t.Fatalf("renderer exit = %v; stderr %q", waitErr, stderr.String())
	}
	output := raw.Bytes()
	save, restore := []byte("\x1b[22;2t"), []byte("\x1b[23;2t")
	if bytes.Count(output, save) != 1 || bytes.Count(output, restore) != 1 {
		t.Fatalf("title stack not balanced exactly once: %q", output)
	}
	firstTitle := bytes.Index(output, []byte(ansi.SetWindowTitle(title)))
	last := bytes.Index(output, restore)
	if bytes.Index(output, save) >= firstTitle {
		t.Fatalf("title changed before save: %q", output)
	}
	for _, sequence := range []string{ansi.ResetModifyOtherKeys, ansi.PopKittyKeyboard(1), ansi.ResetModeAltScreenSaveCursor, ansi.ResetModeFocusEvent, ansi.SetWindowTitle("")} {
		if index := bytes.LastIndex(output, []byte(sequence)); index <= firstTitle || index >= last {
			t.Fatalf("title restored before cleanup %q: %q", sequence, output)
		}
	}
	if bytes.Contains(output, []byte(generated.VoiceFarewell)) {
		t.Fatal("write-side disconnect printed an orderly farewell")
	}
}

func openTestPTY(t *testing.T) (*os.File, *os.File) {
	t.Helper()
	fd, err := unix.Open("/dev/ptmx", unix.O_RDWR|unix.O_NOCTTY|unix.O_CLOEXEC|unix.O_NONBLOCK, 0)
	if err != nil {
		t.Fatal(err)
	}
	master := os.NewFile(uintptr(fd), "pty master")
	t.Cleanup(func() { _ = master.Close() })
	if err := unix.IoctlSetPointerInt(fd, unix.TIOCSPTLCK, 0); err != nil {
		t.Fatal(err)
	}
	number, err := unix.IoctlGetInt(fd, unix.TIOCGPTN)
	if err != nil {
		t.Fatal(err)
	}
	slave, err := os.OpenFile(filepath.Join("/dev/pts", fmt.Sprint(number)), os.O_RDWR|unix.O_NOCTTY, 0)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = slave.Close() })
	if err := unix.IoctlSetWinsize(int(slave.Fd()), unix.TIOCSWINSZ, &unix.Winsize{Row: 24, Col: 80}); err != nil {
		t.Fatal(err)
	}
	return master, slave
}
