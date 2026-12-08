package ui

import (
	"bytes"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/port"
	"github.com/getminga/minga/go/internal/protocol"
)

func returningUserEmptyState() protocol.EmptyState {
	return protocol.EmptyState{
		Visible:   true,
		Title:     "minga",
		Path:      "~/code/minga",
		Status:    "main · 11 changed",
		FocusedID: "recent-1",
		Sections: []protocol.EmptyStateSection{
			{
				ID:    emptyStateSectionRecent,
				Title: "Recent in this project",
				Empty: "Nothing opened here yet.",
				Items: []protocol.EmptyStateItem{
					{Kind: emptyStateKindRecentFile, ID: "recent-1", Label: "startup.ex", Detail: "lib/minga_editor", JumpKey: "1", Icon: "\ue62d", IconColor: 0x61AFEF},
					{Kind: emptyStateKindRecentFile, ID: "recent-2", Label: "render_content.go", Detail: "go/tui/internal/ui", JumpKey: "2", Icon: "\ue627", IconColor: 0x519ABA},
				},
			},
			{
				ID:    emptyStateSectionTasks,
				Title: "Minga agents",
				Items: []protocol.EmptyStateItem{
					{Kind: emptyStateKindTask, ID: "task-3", Label: "Add tests for the usage-limit classifier", Detail: "Needs you", State: "needs_you"},
				},
			},
			{
				ID:    emptyStateSectionNext,
				Title: "Next",
				Items: []protocol.EmptyStateItem{
					{Kind: emptyStateKindAction, ID: "action-project_find_file", Label: "Find a file", Chord: "SPC SPC"},
					{Kind: emptyStateKindAction, ID: "action-toggle_file_tree", Label: "File tree", Chord: "SPC o p"},
				},
			},
		},
	}
}

func modelWithEmptyState(width, height uint16, state protocol.EmptyState) Model {
	model := New(width, height, nil)
	model.chrome[generated.OPGuiEmptyState] = protocol.ChromePayload{Opcode: generated.OPGuiEmptyState, EmptyState: state}
	model.layout = model.computeLayout()
	model.viewport.SetWidth(model.layout.body.Width)
	model.viewport.SetHeight(model.layout.body.Height)
	model.viewport.SetContent(model.content())
	return model
}

func TestRenderEmptyStateShowsProjectHome(t *testing.T) {
	model := modelWithEmptyState(80, 30, returningUserEmptyState())
	view := ansi.Strip(model.content())

	for _, want := range []string{
		"minga", "~/code/minga", "main · 11 changed",
		"Recent in this project", "startup.ex", "lib/minga_editor",
		"Minga agents", "◉", "Add tests for the usage-limit classifier", "Needs you",
		"Next", "SPC SPC", "Find a file", "SPC o p", "File tree",
	} {
		if !strings.Contains(view, want) {
			t.Fatalf("home view missing %q:\n%s", want, view)
		}
	}
}

func TestRenderEmptyStateLinesUpTheKeyColumn(t *testing.T) {
	model := modelWithEmptyState(80, 30, returningUserEmptyState())
	view := ansi.Strip(model.content())

	find := func(label string) int {
		for _, line := range strings.Split(view, "\n") {
			if i := strings.Index(line, label); i >= 0 {
				return i
			}
		}
		t.Fatalf("missing %q:\n%s", label, view)
		return -1
	}
	if find("Find a file") != find("File tree") {
		t.Fatalf("action labels should share one column:\n%s", view)
	}
}

func TestRenderEmptyStateShowsTheEmptyLine(t *testing.T) {
	state := returningUserEmptyState()
	state.Sections[0].Items = nil
	model := modelWithEmptyState(80, 30, state)
	if view := ansi.Strip(model.content()); !strings.Contains(view, "Nothing opened here yet.") {
		t.Fatalf("an empty section should say so:\n%s", view)
	}
}

func TestRenderEmptyStateNeverExceedsBodyHeight(t *testing.T) {
	for _, height := range []uint16{6, 12, 30} {
		model := modelWithEmptyState(80, height, returningUserEmptyState())
		lines := model.renderEmptyState(returningUserEmptyState())
		if len(lines) != model.bodyHeight() {
			t.Fatalf("height %d: home rendered %d lines, want bodyHeight %d", height, len(lines), model.bodyHeight())
		}
	}
}

func TestRenderEmptyStateFitsNarrowWidth(t *testing.T) {
	model := modelWithEmptyState(30, 30, returningUserEmptyState())
	for _, line := range model.renderEmptyState(returningUserEmptyState()) {
		if w := ansi.StringWidth(line); w != 30 {
			t.Fatalf("every line should be exactly 30 cells, got %d: %q", w, ansi.Strip(line))
		}
	}
}

func TestRenderEmptyStateCompactKeepsFullSelectedDestination(t *testing.T) {
	state := returningUserEmptyState()
	state.Sections[0].Items[0].Detail = "lib/" + strings.Repeat("directory/", 9) + "distinct-parent"
	state.Sections[0].Items[0].Meta = "2 h ago"
	state.FocusedID = "recent-1"
	for _, width := range []uint16{80, 120} {
		model := modelWithEmptyState(width, 24, state)
		view := ansi.Strip(model.content())
		for _, want := range []string{"startup.ex", "distinct-parent", "2 h ago", "SPC SPC", "File tree"} {
			if !strings.Contains(view, want) {
				t.Fatalf("width %d lost %q:\n%s", width, want, view)
			}
		}
	}

	// The selection begins at column zero and wrapped details align to the label,
	// not to the key or the panel inset.
	model := modelWithEmptyState(80, 24, state)
	lines := strings.Split(ansi.Strip(model.content()), "\n")
	for i, line := range lines {
		if idx := strings.Index(line, "startup.ex"); idx >= 0 {
			if !strings.HasPrefix(line, "▌") {
				t.Fatalf("selected row lacks leading edge: %q", line)
			}
			labelColumn := ansi.StringWidth(line[:idx])
			if got := len(lines[i+1]) - len(strings.TrimLeft(lines[i+1], " ")); got != labelColumn {
				t.Fatalf("continuation starts at %d, want label column %d: %q", got, labelColumn, lines[i+1])
			}
			return
		}
	}
	t.Fatal("selected recent file not rendered")
}

func TestRenderEmptyStateWrappedRowKeepsColors(t *testing.T) {
	model := modelWithEmptyState(80, 24, returningUserEmptyState())
	item := returningUserEmptyState().Sections[0].Items[0]
	item.Detail = strings.Repeat("directory/", 9) + "distinct-parent"
	for _, focused := range []bool{true, false} {
		row := model.homeRow(item, 1, 80, focused)
		lines := strings.Split(row, "\n")
		canvas := lipgloss.NewCanvas(80, len(lines))
		uv.NewStyledString(row).Draw(canvas, canvas.Bounds())
		bg, fg := model.editorBackground(), model.palette().Muted()
		if focused {
			bg, fg = model.palette().Selection(), model.palette().SelectionText()
		}
		found := false
		for y, line := range lines {
			plain := ansi.Strip(line)
			if pos := strings.Index(plain, "distinct-parent"); pos >= 0 {
				if y == 0 {
					t.Fatal("fixture did not wrap")
				}
				found = true
				for x := range 80 {
					cell := canvas.CellAt(x, y)
					if cell == nil || hexColor(cell.Style.Bg, "") != hexColor(bg, "") {
						t.Fatalf("focused=%v continuation column %d lost row background", focused, x)
					}
				}
				cell := canvas.CellAt(ansi.StringWidth(plain[:pos]), y)
				if hexColor(cell.Style.Fg, "") != hexColor(fg, "") {
					t.Fatalf("focused=%v continuation lost detail foreground", focused)
				}
			}
		}
		if !found {
			t.Fatal("wrapped detail missing")
		}
	}
}

func TestEmptyStateMouseActivatesLateFocusedRowAtCompactHeight(t *testing.T) {
	state := returningUserEmptyState()
	state.FocusedID = "action-toggle_file_tree"
	model := modelWithEmptyState(80, 8, state)
	_ = model.View()
	zone := waitForZone(t, model, zoneIDEmptyStateItem(state.FocusedID))
	packet, ok := model.semanticMousePacket(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: zone.StartX + 1, Y: zone.StartY}))
	if !ok || !bytes.Equal(packet, protocol.EncodeGUIEmptyStateActivate(state.FocusedID)) {
		t.Fatalf("focused row must be visible and clickable, ok=%v packet=%v", ok, packet)
	}
}

func TestEmptyStateLocalFocusEchoOnJ(t *testing.T) {
	out := make(chan []byte, 4)
	model := New(80, 30, out)
	model.chrome[generated.OPGuiEmptyState] = protocol.ChromePayload{Opcode: generated.OPGuiEmptyState, EmptyState: returningUserEmptyState()}
	model.applyMutation(focusOwnerCommand(0, 13))

	updated, _ := model.Update(tea.KeyPressMsg(tea.Key{Code: 'j', Text: "j"}))
	model = updated.(Model)

	if model.localPresentation.previewEmptyStateIndex == nil || *model.localPresentation.previewEmptyStateIndex != 1 {
		t.Fatalf("j should locally advance focus to index 1, got %v", model.localPresentation.previewEmptyStateIndex)
	}
	// Focus movement stays authoritative on the BEAM: the key must still forward.
	packets := drainOutboundPackets(out)
	if len(packets) == 0 {
		t.Fatalf("j should still forward the key packet to the BEAM")
	}
}

func TestEmptyStateLocalFocusEchoClearsOnFrame(t *testing.T) {
	model := New(80, 30, nil)
	model.chrome[generated.OPGuiEmptyState] = protocol.ChromePayload{Opcode: generated.OPGuiEmptyState, EmptyState: returningUserEmptyState()}
	idx := 1
	model.localPresentation.previewEmptyStateIndex = &idx

	next := returningUserEmptyState()
	next.FocusedID = "recent-2"
	updated, _ := model.Update(port.PacketMsg{Commands: frame(protocol.Command{
		Kind:   protocol.CommandChrome,
		Chrome: protocol.ChromePayload{Opcode: generated.OPGuiEmptyState, EmptyState: next},
	})})
	model = updated.(Model)

	if model.localPresentation.previewEmptyStateIndex != nil {
		t.Fatalf("a fresh empty_state frame should clear the local focus echo (focused_id wins)")
	}
}

func TestEmptyStateMouseClickActivatesRow(t *testing.T) {
	model := modelWithEmptyState(80, 30, returningUserEmptyState())
	_ = model.View() // scan zone markers into the zone manager

	zone := waitForZone(t, model, zoneIDEmptyStateItem("recent-1"))
	packet, ok := model.semanticMousePacket(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: zone.StartX + 1, Y: zone.StartY}))
	if !ok || !bytes.Equal(packet, protocol.EncodeGUIEmptyStateActivate("recent-1")) {
		t.Fatalf("recent row click should route empty_state_activate, ok=%v packet=%v", ok, packet)
	}
}
