package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/colorprofile"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/port"
	"github.com/getminga/minga/go/internal/protocol"
	"github.com/getminga/minga/go/tui/internal/terminal"
	"github.com/getminga/minga/go/tui/internal/ui"
)

func main() {
	log.SetOutput(os.Stderr)
	if err := run(); err != nil {
		log.Printf("[GO_TUI/error] %v", err)
		os.Exit(1)
	}
}

func run() error {
	// A disconnected BEAM can close stdout while an input event is being sent.
	// Let that write return EPIPE so runSession can stop Bubble Tea and restore the terminal.
	signal.Ignore(syscall.SIGPIPE)

	tty, err := terminal.OpenTTY()
	if err != nil {
		return err
	}
	defer tty.Close()

	width, height := terminal.Size(tty)

	done := make(chan struct{})
	out := make(chan []byte, 128)

	filter := ui.NewInputFilter()
	// What the user forced is read once and taken out of the environment, so nothing this process starts inherits it.
	overrides := os.Getenv(terminal.OverridesVariable)
	_ = os.Unsetenv(terminal.OverridesVariable)
	model, problems := ui.NewWithTransport(width, height, out, done).WithTerminalOverrides(overrides)
	if len(problems) > 0 {
		log.Printf("[GO_TUI/warn] %s: ignored entries: %s", terminal.OverridesVariable, strings.Join(problems, "; "))
	}
	// Build at most one frame per terminal frame, so a burst of input costs what the terminal can paint rather than one
	// frame per message (#5377).
	model = model.WithTerminalEnvironment(os.Getenv).WithFrameInterval(time.Second / 60)
	if err := protocol.WritePacket(os.Stdout, model.ReadyPacket()); err != nil {
		return err
	}
	if err := protocol.WritePacket(os.Stdout, model.TerminalReportPacket()); err != nil {
		return err
	}
	ctx, stop := context.WithCancel(context.Background())
	defer stop()
	options := []tea.ProgramOption{
		tea.WithContext(ctx),
		tea.WithInput(terminal.NewKeyInput(tty)),
		tea.WithOutput(filter.TrackOutput(tty)),
		tea.WithFilter(filter.Filter),
		tea.WithPresentedInput(),
	}
	if profile, forced := model.ForcedColorProfile(colorprofile.Detect(tty, os.Environ())); forced {
		options = append(options, tea.WithColorProfile(profile))
	}
	program := tea.NewProgram(model, options...)
	stopHangup := quitOnHangup(program)
	defer stopHangup()
	return runTerminalSession(tty, model, func() error {
		return runSession(program, os.Stdin, os.Stdout, out, done, stop)
	})
}

// runTerminalSession saves the title once, outside Bubble Tea's frame lifecycle.
// Restore only after Run has finished clearing its own title and resetting terminal modes.
func runTerminalSession(tty io.Writer, model ui.Model, session func() error) error {
	if model.ManagesTerminalTitle() {
		if _, err := io.WriteString(tty, "\x1b[22;2t"); err != nil {
			return err
		}
	}
	err := session()
	if model.ManagesTerminalTitle() {
		_, restoreErr := io.WriteString(tty, "\x1b[23;2t")
		err = errors.Join(err, restoreErr)
	}
	if err == nil {
		sayFarewell(tty, model)
	}
	return err
}

// sayFarewell prints "Ciao." after Bubble Tea has restored the terminal, so it stays in the scrollback.
// Only a quit the BEAM ended in order says it; a hangup or a lost connection does not.
func sayFarewell(tty io.Writer, model ui.Model) {
	if model.FarewellRequested() {
		_, _ = fmt.Fprint(tty, generated.VoiceFarewell+"\r\n")
	}
}

// quitOnHangup quits the program gracefully on SIGHUP so Bubble Tea restores
// the terminal. Bubble Tea handles SIGINT and SIGTERM itself; without this,
// SIGHUP's default action kills the process with the terminal still in the
// alternate screen. A SIGHUP that was ignored at startup (nohup) stays ignored.
func quitOnHangup(program *tea.Program) (stop func()) {
	if signal.Ignored(syscall.SIGHUP) {
		return func() {}
	}
	hangup := make(chan os.Signal, 1)
	stopped := make(chan struct{})
	signal.Notify(hangup, syscall.SIGHUP)
	go func() {
		select {
		case <-hangup:
			program.Quit()
		case <-stopped:
		}
	}()
	return func() {
		signal.Stop(hangup)
		close(stopped)
	}
}

type programResult struct {
	err error
}

type workerResult struct {
	name string
	err  error
}

func runSession(program *tea.Program, reader io.ReadCloser, writer io.Writer, out chan []byte, done chan struct{}, stop func()) error {
	ended := make(chan workerResult, 3)
	programDone := make(chan programResult, 1)
	go func() {
		_, err := program.Run()
		programDone <- programResult{err: err}
		ended <- workerResult{name: "ui", err: err}
	}()

	go func() {
		err := port.ReadPackets(reader,
			func(packet port.PacketMsg) { program.Send(packet) },
			func(log port.LogMsg) { program.Send(log) },
		)
		ended <- workerResult{name: "input", err: err}
	}()
	writerDone := make(chan error, 1)
	go func() {
		err := writePackets(writer, out)
		writerDone <- err
		close(writerDone)
		ended <- workerResult{name: "output", err: err}
	}()

	first := <-ended
	close(done)

	if first.name != "ui" {
		stop()
		<-programDone
	}

	close(out)
	_ = reader.Close()
	if closer, ok := writer.(io.Closer); ok {
		_ = closer.Close()
	}
	// The input worker may still be blocked reading inherited stdin after either
	// a UI quit or an output failure. Closing a blocking pipe does not interrupt
	// that read, and the BEAM may hold its write end open until this process exits.
	// Never join the reader here: this is the process's only session, and process
	// exit releases the worker. Wait for Bubble Tea and the writer, not the peer,
	// so the caller can restore the title before exiting.
	if first.name != "output" {
		<-writerDone
	}

	if first.err == nil {
		return nil
	}
	if first.name == "ui" {
		return first.err
	}
	return fmt.Errorf("%s transport failed: %w", first.name, first.err)
}

func writePackets(writer io.Writer, packets <-chan []byte) error {
	for packet := range packets {
		if err := protocol.WritePacket(writer, packet); err != nil {
			return err
		}
	}
	return nil
}
