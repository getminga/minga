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

func TestParallelMingaCursorsShowGoalLabelsTruncateAndActivateExactConversation(t *testing.T) {
	out := make(chan []byte, 64)
	window := splitLabelWindow(1, 0, 80, 0, "src", "alpha(", 1001, 10, protocol.FileIdentityFocused)
	row1 := window.Window.Rows[0]
	row2 := protocol.WindowRow{ID: 1002, BufferLine: 1, Text: "beta("}
	window.Window.Rows = append(window.Window.Rows, row2)
	window.Window.MingaCursor = generated.PaneMingaCursor{
		RowID: 1001, Column: 6, LabelColumn: 7, Label: "Fix auth lookup", Title: "Fix auth lookup in controller", Target: "open_minga_cursor:1:<0.1.0>:auth",
	}
	window.Window.MingaCursorSet = true
	window.Window.MingaCursors = []generated.PaneMingaCursor{
		window.Window.MingaCursor,
		{RowID: 1002, Column: 5, LabelColumn: 6, Label: "Add retry", Title: "Add retry to client", Target: "open_minga_cursor:1:<0.1.0>:retry"},
	}
	window.Window.MingaCursorsSet = true
	model := applyTo(t, New(80, 24, out), beginFrame(1, 0), testThemeCommand(), window, commitFrame(1))
	view := model.View()
	stripped := ansi.Strip(view.Content)
	if !strings.Contains(stripped, " Fix auth lookup ") || !strings.Contains(stripped, " Add retry ") {
		t.Fatalf("expected both goal labels in %q", stripped)
	}
	var secondChip tea.Mouse
	for y, line := range strings.Split(stripped, "\n") {
		if x := strings.Index(line, " Add retry "); x >= 0 {
			secondChip = tea.Mouse{X: x + 2, Y: y, Button: tea.MouseLeft}
			break
		}
	}
	if secondChip.X == 0 {
		t.Fatalf("missing second chip in %q", stripped)
	}
	drainOutboundPackets(out)
	updated, _ := updateFromPublishedView(model, view, tea.MouseClickMsg(secondChip))
	_ = updated.(Model)
	if packets := drainOutboundPackets(out); len(packets) != 1 || !bytes.Equal(packets[0], protocol.EncodeGUIExecuteCommand("open_minga_cursor:1:<0.1.0>:retry")) {
		t.Fatalf("second chip press = %x", packets)
	}

	// Narrow width truncates the goal label cleanly while keeping the pill.
	narrow := ansi.Strip(model.renderRow(window.Window, row1, 0, 18, false, 0))
	if !strings.Contains(narrow, "│ ") || !strings.Contains(narrow, "…") {
		t.Fatalf("expected truncated goal chip in narrow row: %q", narrow)
	}
}

func TestTwistHoverShowsOwningAgentGoalInEchoLane(t *testing.T) {
	out := make(chan []byte, 64)
	win := splitLabelWindow(7, 0, 80, 3, "src", "code", 1001, 10, protocol.FileIdentityFocused)
	win.Window.Rows[0].SourceLines = 1
	win.Window.Rows[0].ContentHash = 1
	win.Window.ResidentRows = true
	win.Window.Geometry.TotalLines = 1
	win.Window.Geometry.TotalVisualRows = 1
	head := protocol.AuthoredGutterRegion{Role: protocol.AuthoredGutterPending, Unit: 42, FirstLine: 0, LastLine: 0}
	gutter := residentGutterCommand(7, 1, 1, false, nil)
	gutter.Chrome.WindowGutter.ContentRow = 1
	gutter.Chrome.WindowGutter.ContentCol = 0
	gutter.Chrome.WindowGutter.ContentHeight = 21
	gutter.Chrome.WindowGutter.ContentWidth = 80
	gutter.Chrome.WindowGutter.Active = true
	gutter.Chrome.WindowGutter.SignColWidth = 2
	gutter.Chrome.WindowGutter.AuthorshipUpdate = &protocol.GutterAuthorshipUpdate{
		Kind:      protocol.GutterAuthorshipSnapshot,
		Revision:  1,
		Added:     []protocol.AuthoredGutterRegion{head},
		Labels:    []generated.GutterAuthoredLabel{{Unit: 42, Label: "Fix auth lookup"}},
		LabelsSet: true,
	}
	status := protocol.Command{
		Kind: protocol.CommandChrome,
		Chrome: protocol.ChromePayload{
			Opcode: generated.OPGuiStatusBar,
			Status: protocol.StatusBar{
				Left: []protocol.StatusSegment{{Name: "mode", Text: "NORMAL"}},
			},
		},
	}
	model := applyTo(t, New(80, 24, out), beginFrame(1, 0), testThemeCommand(), status, win, gutter, commitFrame(1))
	view := model.View()
	var twistPoint tea.Mouse
	for y, line := range strings.Split(ansi.Strip(view.Content), "\n") {
		if byteIdx := strings.Index(line, "code"); byteIdx > 0 {
			twistPoint = tea.Mouse{X: ansi.StringWidth(line[:byteIdx]) - 1, Y: y, Button: tea.MouseNone}
			break
		}
	}
	if twistPoint.X == 0 {
		t.Fatalf("could not locate gutter twist row in %q", ansi.Strip(view.Content))
	}
	updated, _ := updateFromPublishedView(model, view, tea.MouseMotionMsg(twistPoint))
	hovered := updated.(Model)
	footer := ansi.Strip(hovered.View().Content)
	if !strings.Contains(footer, "Fix auth lookup · Keep, Reject, Show Diff, Open") {
		t.Fatalf("expected hovered twist goal in echo lane, got: %q", footer)
	}
	// Moving pointer elsewhere clears the twist hover hint.
	cleared, _ := updateFromPublishedView(hovered, hovered.View(), tea.MouseMotionMsg(tea.Mouse{X: 30, Y: twistPoint.Y, Button: tea.MouseNone}))
	if strings.Contains(ansi.Strip(cleared.(Model).View().Content), "Fix auth lookup · Keep") {
		t.Fatalf("expected twist hover hint to clear when pointer left")
	}
}
