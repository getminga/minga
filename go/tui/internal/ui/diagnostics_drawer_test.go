package ui

import (
	"bytes"
	"encoding/binary"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

func TestDiagnosticsDrawerRetainsRowsAndVisitsTheClickedIdentity(t *testing.T) {
	model := New(100, 24, nil)
	apply := func(drawer generated.GuiDiagnosticsDrawerFields) {
		model.applyMutation(protocol.Command{
			Kind: protocol.CommandChrome,
			Chrome: protocol.ChromePayload{
				Opcode: generated.OPGuiDiagnosticsDrawer, DiagnosticsDrawer: drawer,
			},
		})
	}
	offer := generated.GuiDiagnosticsDrawerFields{
		Offer: 32, Title: "Diagnostics", Focused: 1, SelectedID: 40, ReplaceRows: 1,
		Rows: []generated.DiagnosticsDrawerRow{
			{ID: 40, Severity: 1, Message: "Undefined function", Location: "7:5"},
			{ID: 51, Severity: 2, Message: "Unused binding", Location: "9:1"},
		},
	}
	apply(offer)
	selection := offer
	selection.ReplaceRows, selection.Rows, selection.SelectedID = 0, nil, 51
	apply(selection)
	model.surfacePlacements = []generated.SurfacePlacement{{
		SurfaceID: surfaceIDDiagnostics, Rect: generated.Rect{Row: 12, Width: 100, Height: 9}, Z: 175,
	}}
	model.layout = model.computeLayout()
	model.viewport.SetHeight(model.layout.body.Height)
	model.viewport.SetContent(model.content())
	shown := model.View()
	view := ansi.Strip(shown.Content)
	for _, visible := range []string{"Diagnostics", "Undefined function", "Unused binding", "7:5"} {
		if !strings.Contains(view, visible) {
			t.Fatalf("drawer lost %q after selection update:\n%s", visible, view)
		}
	}
	if model.layout.body.Y+model.layout.body.Height > model.layout.drawer.Y {
		t.Fatalf("drawer covers the editor: %+v", model.layout)
	}
	row := tea.MouseClickMsg(tea.Mouse{X: 3, Y: model.layout.drawer.Y + 1, Button: tea.MouseLeft})
	shown.OnMouse(row)
	if hit := model.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, protocol.EncodeGUIDiagnosticsDrawerAction(32, 1, 40)) {
		t.Fatalf("click selected an unrelated row: %+v", hit)
	}
	outside := tea.MouseClickMsg(tea.Mouse{X: 3, Y: model.layout.body.Y, Button: tea.MouseLeft})
	shown.OnMouse(outside)
	if hit := model.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, protocol.EncodeGUIDiagnosticsDrawerAction(32, 0, 0)) {
		t.Fatalf("click-away did not dismiss the offer: %+v", hit)
	}
}

func TestDiagnosticsDrawerClicksTheFlushedRowAndKeepsACompactRemedyReachable(t *testing.T) {
	model := New(80, 24, nil)
	paint := func(drawer generated.GuiDiagnosticsDrawerFields, height uint16) tea.View {
		model.applyMutation(protocol.Command{
			Kind:   protocol.CommandChrome,
			Chrome: protocol.ChromePayload{Opcode: generated.OPGuiDiagnosticsDrawer, DiagnosticsDrawer: drawer},
		})
		model.surfacePlacements = []generated.SurfacePlacement{{
			SurfaceID: surfaceIDDiagnostics, Rect: generated.Rect{Row: 12, Width: 80, Height: height}, Z: 175,
		}}
		model.layout = model.computeLayout()
		return model.View()
	}

	list := generated.GuiDiagnosticsDrawerFields{Offer: 9, Title: "Diagnostics", Focused: 1, SelectedID: 10, ReplaceRows: 1}
	for id := uint64(10); id < 15; id++ {
		list.Rows = append(list.Rows, generated.DiagnosticsDrawerRow{ID: id, Severity: 1, Message: "Same message"})
	}
	before := paint(list, 5)
	firstRow := tea.MouseClickMsg(tea.Mouse{X: 4, Y: model.layout.drawer.Y + 1, Button: tea.MouseLeft})
	selection := list
	selection.ReplaceRows, selection.Rows, selection.SelectedID = 0, nil, 14
	_ = paint(selection, 5)
	before.OnMouse(firstRow)
	if hit := model.presentedClick.take(); !bytes.Equal(hit.packet, protocol.EncodeGUIDiagnosticsDrawerAction(9, 1, 10)) {
		t.Fatalf("an unflushed scroll changed the first visible row: %+v", hit)
	}

	empty := generated.GuiDiagnosticsDrawerFields{
		Offer: 21, Title: "Diagnostics", Focused: 1, ReplaceRows: 1,
		Empty: generated.EmptyList{
			Title: "This file is not checked.", Why: "No language server checks this file.", Selected: 1,
			Actions: []generated.EmptyListAction{
				{ID: "tool_manage", Label: "Install a language server"},
				{ID: "lsp_info", Label: "Show what ran"},
			},
		},
	}
	compact := paint(empty, 5)
	text := ansi.Strip(compact.Content)
	if !strings.Contains(text, "Show what ran") || strings.Contains(text, "Install a language server") {
		t.Fatalf("compact drawer didn't give its last row to the selected remedy:\n%s", text)
	}
	compact.OnMouse(tea.MouseClickMsg(tea.Mouse{X: 4, Y: model.layout.drawer.Y + 3, Button: tea.MouseLeft}))
	if hit := model.presentedClick.take(); !bytes.Equal(hit.packet, protocol.EncodeGUIDiagnosticsDrawerAction(21, 4, 0)) {
		t.Fatalf("visible remedy sent the wrong action: %+v", hit)
	}

	hidden := paint(empty, 4)
	if hidden.OnMouse != nil {
		hidden.OnMouse(firstRow)
	}
	if hit := model.presentedClick.take(); hit.claimed {
		t.Fatalf("an unpainted drawer intercepted an editor click: %+v", hit)
	}
}

func TestDiagnosticsDrawerEmptyReportsKeepBothActionsAndSelection(t *testing.T) {
	for _, size := range []struct{ width, height, drawer uint16 }{{80, 24, 8}, {120, 40, 14}} {
		for _, state := range []struct {
			title, why, id, label, key string
			kind                       byte
		}{
			{"This file is not checked.", "No language server checks this file.", "tool_manage", "Install a language server", "", 3},
			{"This file is not checked.", "Waiting for a diagnostic report for this file.", "lsp_restart", "Restart language server", "r", 2},
			{"No problems reported.", "expert reported no problems in project_search.ex.", "lsp_restart", "Restart language server", "r", 2},
		} {
			model := New(size.width, size.height, nil)
			drawer := generated.GuiDiagnosticsDrawerFields{
				Offer: 99, Title: "Diagnostics", Focused: 1, ReplaceRows: 1,
				Empty: generated.EmptyList{Title: state.title, Why: state.why, Actions: []generated.EmptyListAction{
					{ID: state.id, Label: state.label, Key: state.key},
					{ID: "lsp_info", Label: "Show what ran"},
				}},
			}
			model.surfacePlacements = []generated.SurfacePlacement{{
				SurfaceID: surfaceIDDiagnostics, Rect: generated.Rect{Row: size.height - size.drawer - 2, Width: size.width, Height: size.drawer}, Z: 175,
			}}
			for selected := range drawer.Empty.Actions {
				drawer.Empty.Selected = uint8(selected)
				model.applyMutation(protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
					Opcode: generated.OPGuiDiagnosticsDrawer, DiagnosticsDrawer: drawer,
				}})
				model.layout = model.computeLayout()
				shown := model.View()
				text := ansi.Strip(shown.Content)
				for _, visible := range []string{state.title, state.why, state.label, "Show what ran"} {
					if !strings.Contains(text, visible) {
						t.Fatalf("%dx%d lost %q:\n%s", size.width, size.height, visible, text)
					}
				}
				for index, label := range []string{state.label, "Show what ran"} {
					for y, line := range strings.Split(text, "\n") {
						if !strings.Contains(line, label) {
							continue
						}
						if strings.Contains(line, "▌") != (index == selected) {
							t.Fatalf("wrong structural selection: %q", line)
						}
						kind := state.kind
						if index == 1 {
							kind = 4
						}
						shown.OnMouse(tea.MouseClickMsg(tea.Mouse{X: 4, Y: y, Button: tea.MouseLeft}))
						if hit := model.presentedClick.take(); !bytes.Equal(hit.packet, protocol.EncodeGUIDiagnosticsDrawerAction(99, kind, 0)) {
							t.Fatalf("wrong clicked action %q: %+v", label, hit)
						}
					}
				}
			}
		}
	}
}

func TestDiagnosticsDrawerRejectsARowCountThatCannotFit(t *testing.T) {
	// Header through replace_rows, one u32 count, then one byte fewer than a minimum row.
	data := make([]byte, 28+4+18)
	binary.BigEndian.PutUint32(data[28:32], 1)
	_, _, err := generated.DecodeGuiDiagnosticsDrawerFields(data, 0, len(data))
	if err == nil || !strings.Contains(err.Error(), "rows count exceeds decode window") {
		t.Fatalf("count must be rejected before reserving rows, got %v", err)
	}
}
