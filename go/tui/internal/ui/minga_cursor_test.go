package ui

import (
	"bytes"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

func TestMingaCursorPaintsAndActivatesTheExactConversation(t *testing.T) {
	out := make(chan []byte, 64)
	window := splitLabelWindow(1, 0, 80, 0, "src", "edited", 1001, 10, protocol.FileIdentityFocused)
	cursor := generated.PaneMingaCursor{RowID: 1001, Column: 6, LabelColumn: 7, Title: "Refine lookup", Target: "open_minga_cursor:1:<0.1.0>:task"}
	window.Window.MingaCursor, window.Window.MingaCursorSet = cursor, true
	model := applyTo(t, New(80, 24, out), beginFrame(1, 0), testThemeCommand(), window, commitFrame(1))
	view := model.View()
	var point tea.Mouse
	for y, line := range strings.Split(ansi.Strip(view.Content), "\n") {
		if x := strings.Index(line, "edited│ Minga "); x >= 0 {
			point = tea.Mouse{X: x + len("edited") + 2, Y: y, Button: tea.MouseLeft}
			break
		}
	}
	if point.X == 0 {
		t.Fatalf("missing trailing chip in %q", ansi.Strip(view.Content))
	}
	drainOutboundPackets(out)
	updated, _ := updateFromPublishedView(model, view, tea.MouseClickMsg(point))
	model = updated.(Model)
	if packets := drainOutboundPackets(out); len(packets) != 1 || !bytes.Equal(packets[0], protocol.EncodeGUIExecuteCommand(cursor.Target)) {
		t.Fatalf("chip press = %x", packets)
	}
	// The caret can be inside code. That must preserve every glyph.
	window.Window.MingaCursor.Column = 2
	row := window.Window.Rows[0]
	painted := ansi.Strip(model.renderRow(window.Window, row, 0, 24, false, 0))
	if !strings.HasPrefix(painted, "edited  Minga ") {
		t.Fatalf("mid-line caret covered code: %q", painted)
	}
	window.Window.ScrollLeft = 4
	if got := ansi.Strip(model.renderRow(window.Window, row, 0, 24, false, 0)); strings.Contains(got, "Minga") {
		t.Fatalf("off-screen edit still has a chip: %q", got)
	}
	clear := protocol.Command{Kind: protocol.CommandWindowDelta, Window: protocol.WindowContent{ID: 1, ContentEpoch: 1, MingaCursorSet: true}}
	model = applyTo(t, model, beginFrame(2, 1), clear, commitFrame(2))
	if strings.Contains(ansi.Strip(model.View().Content), " Minga ") {
		t.Fatal("explicit cursor clear left stale ink")
	}
}
