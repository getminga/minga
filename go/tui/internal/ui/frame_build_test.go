package ui

import (
	"bytes"
	"fmt"
	"testing"
	"time"

	tea "charm.land/bubbletea/v2"
	"github.com/getminga/minga/go/internal/port"
	"github.com/getminga/minga/go/internal/protocol"
)

const testFrameInterval = 16 * time.Millisecond

// pacedStoryModel is the storyboard model with builds paced the way the renderer paces them, on a clock the test moves.
func pacedStoryModel(t *testing.T, out chan []byte) (Model, *time.Time) {
	t.Helper()
	now := time.Date(2026, 12, 8, 0, 0, 0, 0, time.UTC)
	model := storyModel(t, storyWindow(storyFileLines(t), 0, storyStartTop, 0, 5), out).WithFrameInterval(testFrameInterval)
	model.build.clock = func() time.Time { return now }
	return model, &now
}

// unpacedStoryView is the frame the TUI paints after ticks wheel steps when every message builds.
func unpacedStoryView(t *testing.T, ticks int) string {
	t.Helper()
	out := make(chan []byte, 256)
	model, _ := storyWheel(t, storyModel(t, storyWindow(storyFileLines(t), 0, storyStartTop, 0, 5), out), out, ticks)
	return model.View().Content
}

func wheelDown(model Model) tea.MouseWheelMsg {
	return tea.MouseWheelMsg(tea.Mouse{Button: tea.MouseWheelDown, X: 10, Y: model.layout.body.Y + 3})
}

func update(model Model, msg tea.Msg) (Model, tea.Cmd) {
	updated, cmd := model.Update(msg)
	return updated.(Model), cmd
}

// A burst inside one frame interval builds once at its first tick and once at the end, applies every tick, and ends on
// the same frame as building after every tick.
func TestPacedWheelBurstBuildsOncePerFrameAndEndsWhereEveryTickPut(t *testing.T) {
	out := make(chan []byte, 256)
	model, _ := pacedStoryModel(t, out)
	built := model.build.count

	var sent [][]byte
	scheduled := 0
	for range storyHalfPage {
		var cmd tea.Cmd
		model, cmd = update(model, wheelDown(model))
		if cmd != nil {
			scheduled++
		}
		sent = append(sent, drainOutboundPackets(out)...)
	}
	if len(sent) != storyHalfPage {
		t.Fatalf("the burst sent %d intents for %d ticks", len(sent), storyHalfPage)
	}
	for _, packet := range sent {
		if !bytes.Equal(packet, protocol.EncodeScrollBatch(storyWindowID, 1, 0)) {
			t.Fatalf("a wheel tick sent %x, want a one-line scroll_batch", packet)
		}
	}
	if got := model.build.count - built; got != 1 {
		t.Fatalf("the burst built %d frames inside one interval, want only the first tick's", got)
	}
	if scheduled != 1 {
		t.Fatalf("the burst scheduled %d build ticks, want one", scheduled)
	}
	if storyTop(model) != storyStartTop+storyHalfPage {
		t.Fatalf("the model shows line %d, want every tick applied at %d", storyTop(model), storyStartTop+storyHalfPage)
	}
	if model.View().Content != unpacedStoryView(t, 1) {
		t.Fatal("during the burst the TUI must present the frame it built at the first tick")
	}

	model, _ = update(model, frameBuildTickMsg{})
	if got := model.build.count - built; got != 2 {
		t.Fatalf("the end of the burst built %d frames in all, want 2", got)
	}
	if model.View().Content != unpacedStoryView(t, storyHalfPage) {
		t.Fatal("the frame built at the end of the burst differs from building after every tick")
	}
	if model, _ = update(model, frameBuildTickMsg{}); model.build.count-built != 2 {
		t.Fatal("a tick with nothing stale must not build")
	}
}

// After a quiet interval the first tick builds and presents at once: a single step is not delayed.
func TestPacedWheelTickAfterQuietIntervalPresentsAtOnce(t *testing.T) {
	out := make(chan []byte, 256)
	model, now := pacedStoryModel(t, out)
	model, _ = update(model, wheelDown(model))
	model, _ = update(model, wheelDown(model))
	*now = now.Add(testFrameInterval)
	model, _ = update(model, wheelDown(model))
	if model.build.stale {
		t.Fatal("a tick after a quiet interval left its frame stale")
	}
	if model.View().Content != unpacedStoryView(t, 3) {
		t.Fatal("a tick after a quiet interval did not present every tick so far")
	}
}

// A press the painted frame did not claim cannot be resolved while the model has scrolled past the painted rows, so
// it is dropped; once the frame catches up the same press reaches the BEAM.
func TestPressWhileWheelIsAheadOfThePaintedFrameIsDropped(t *testing.T) {
	out := make(chan []byte, 256)
	model, _ := pacedStoryModel(t, out)
	model, _ = update(model, wheelDown(model))
	model, _ = update(model, wheelDown(model))
	drainOutboundPackets(out)
	press := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: 20, Y: model.layout.body.Y + 5})
	release := tea.MouseReleaseMsg(tea.Mouse{Button: tea.MouseLeft, X: 20, Y: model.layout.body.Y + 5})

	ahead, _ := update(model, press)
	if packets := drainOutboundPackets(out); len(packets) != 0 {
		t.Fatalf("a press over rows the model scrolled past reached the BEAM: %x", packets)
	}
	if ahead.build.stale || ahead.build.wheelAhead {
		t.Fatal("a press must build the pending frame before it is handled")
	}
	ahead, _ = update(ahead, release)
	drainOutboundPackets(out)

	settled, _ := update(model, frameBuildTickMsg{})
	if settled, _ = update(settled, press); len(drainOutboundPackets(out)) == 0 {
		t.Fatal("a press on the presented frame did not reach the BEAM")
	}
}

// A key in the middle of a burst builds the pending frame before it is handled, so it acts on the state the build
// settles, and then builds again for whatever it changed.
func TestKeyDuringPacedBurstBuildsBeforeItIsHandled(t *testing.T) {
	out := make(chan []byte, 256)
	model, _ := pacedStoryModel(t, out)
	for range 3 {
		model, _ = update(model, wheelDown(model))
	}
	built := model.build.count
	model, _ = update(model, tea.KeyPressMsg{Code: 'j', Text: "j"})
	if got := model.build.count - built; got != 2 {
		t.Fatalf("a key during a burst built %d frames, want the pending one and its own", got)
	}
	if model.build.stale {
		t.Fatal("a key left its frame stale")
	}
}

// A clipboard write goes out with the message that carried it, even when that message builds no frame.
func TestClipboardWriteLeavesWithoutAFrameBuild(t *testing.T) {
	out := make(chan []byte, 256)
	model, _ := pacedStoryModel(t, out)
	model, _ = update(model, wheelDown(model))
	built := model.build.count
	model, cmd := update(model, port.PacketMsg{Commands: []protocol.Command{{Kind: protocol.CommandClipboardWrite, ClipboardText: "copied"}}})
	if model.build.count != built {
		t.Fatal("the clipboard packet was meant to arrive inside the frame interval and build nothing")
	}
	if !runsClipboardWrite(cmd, "copied") {
		t.Fatal("the clipboard write did not leave as a command")
	}
	if _, cmd = update(model, wheelDown(model)); runsClipboardWrite(cmd, "copied") {
		t.Fatal("the clipboard write went out twice")
	}
}

// runsClipboardWrite runs cmd and any batch it returns, giving each command 50 ms, and reports whether one sets the
// clipboard. A longer timer is skipped; the 16 ms build tick finishes and is told apart by its message type.
func runsClipboardWrite(cmd tea.Cmd, text string) bool {
	if cmd == nil {
		return false
	}
	done := make(chan tea.Msg, 1)
	go func() { done <- cmd() }()
	var msg tea.Msg
	select {
	case msg = <-done:
	case <-time.After(50 * time.Millisecond):
		return false // A timer, such as the build tick.
	}
	if batch, ok := msg.(tea.BatchMsg); ok {
		for _, inner := range batch {
			if runsClipboardWrite(inner, text) {
				return true
			}
		}
		return false
	}
	return fmt.Sprintf("%T", msg) == "tea.setClipboardMsg" && fmt.Sprint(msg) == text
}

// Steps queued for one frame settle as they would one at a time when the transcript is pinned to the newest message,
// where a step down does nothing.
func TestPinnedTranscriptStepsQueuedForOneFrameSettleAsSingleSteps(t *testing.T) {
	for _, test := range []struct {
		name  string
		steps []int
		want  int
	}{
		{name: "down at the bottom then up", steps: []int{1, 1, 1, -1, -1, -1}, want: -3},
		{name: "up then back down", steps: []int{-2, 2}, want: 0},
		{name: "up, past the bottom, then up", steps: []int{-1, 3, -1}, want: -1},
	} {
		t.Run(test.name, func(t *testing.T) {
			transcript := newResidentTranscript()
			transcript.pinned = true
			for _, step := range test.steps {
				transcript.scrollBy(step)
			}
			if got := transcript.discardPendingScroll(); got != test.want {
				t.Fatalf("queued steps %v settle to %d rows, want %d", test.steps, got, test.want)
			}
		})
	}
}
