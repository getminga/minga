package ui

import (
	"bytes"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

// imagePromptModel commits a two-row composer whose first row draws image 7 over columns 4..15 and an unknown kind over 16..19.
func imagePromptModel(t *testing.T, out chan []byte) (Model, []protocol.WindowRow, func(col, row int) (int, int)) {
	t.Helper()
	model := New(80, 20, out)
	rows := promptRows("see [Image 7] abc", "second line")
	rows[0].InlineObjects = []generated.InlineObject{
		{StartCol: 4, EndCol: 13, Kind: protocol.InlineObjectKindImage, ObjectID: 7, Label: "[Image 7]", AccessibilityLabel: "Image 7"},
		{StartCol: 14, EndCol: 17, Kind: 0xEE, ObjectID: 9, Label: "abc"},
	}
	chat := protocol.AgentChat{Visible: true, Prompt: "see", PromptVisibleRows: 2, InputFocused: true}
	model = commitPrompt(t, model, chat, decodedPromptCommand(t, rows, 0, 0, 0, 0, protocol.Selection{}), 814)
	p, _ := model.agentPromptPlacement()
	cell := func(col, row int) (int, int) {
		return model.layout.body.X + p.col + col, model.layout.body.Y + p.row + row
	}
	return model, rows, cell
}

func TestComposerImageHitTestUsesTheRowsInlineObjectColumns(t *testing.T) {
	model, _, cell := imagePromptModel(t, nil)
	for _, tc := range []struct {
		col, row int
		object   uint32
		ok       bool
	}{
		{3, 0, 0, false},  // the text before the label
		{4, 0, 7, true},   // the label's first cell
		{12, 0, 7, true},  // its last cell
		{13, 0, 0, false}, // end_col is exclusive
		{15, 0, 0, false}, // an unknown kind is only text
		{5, 1, 0, false},  // another row
	} {
		x, y := cell(tc.col, tc.row)
		object, ok := model.agentPromptObjectAt(x, y)
		if object != tc.object || ok != tc.ok {
			t.Fatalf("cell (%d,%d) = %d %v, want %d %v", tc.col, tc.row, object, ok, tc.object, tc.ok)
		}
	}
}

func TestComposerImageLeftClickOpensAndRightClickShowsTheActMenu(t *testing.T) {
	model, _, cell := imagePromptModel(t, nil)
	x, y := cell(6, 0)

	pressed, packet, handled := model.handleEditorTextMouse(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: x, Y: y}))
	if !handled || packet != nil || pressed.textDrag == nil || pressed.textDrag.object != 7 {
		t.Fatalf("left press on the image: handled=%v packet=%x drag=%+v", handled, packet, pressed.textDrag)
	}
	released, packet, handled := pressed.handleEditorTextMouse(tea.MouseReleaseMsg(tea.Mouse{Button: tea.MouseLeft, X: x + 1, Y: y}))
	open := []byte{generated.OPGuiAction, generated.GUIActionInlineObjectAction, 0, 0, 0, 7, 0}
	if !handled || released.textDrag != nil || !bytes.Equal(packet, open) {
		t.Fatalf("release over the image sent %x, want open %x", packet, open)
	}

	_, packet, handled = model.handleEditorTextMouse(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseRight, X: x, Y: y}))
	actMenu := []byte{generated.OPGuiAction, generated.GUIActionInlineObjectAction, 0, 0, 0, 7, 2}
	if !handled || !bytes.Equal(packet, actMenu) {
		t.Fatalf("right press on the image sent %x, want act menu %x", packet, actMenu)
	}

	tx, ty := cell(1, 0)
	_, packet, handled = model.handleEditorTextMouse(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: tx, Y: ty}))
	if !handled || len(packet) == 0 || packet[0] != generated.OPEditorTextEvent {
		t.Fatalf("press on plain composer text sent %x, want an editor_text_event", packet)
	}
}

func TestComposerImageDragMovesItToTheReleasedTextPosition(t *testing.T) {
	model, rows, cell := imagePromptModel(t, nil)
	x, y := cell(6, 0)
	model, _, _ = model.handleEditorTextMouse(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: x, Y: y}))
	model, packet, handled := model.handleEditorTextMouse(tea.MouseMotionMsg(tea.Mouse{Button: tea.MouseLeft, X: x, Y: y + 1}))
	if !handled || packet != nil || model.textDrag == nil {
		t.Fatalf("drag motion sent %x or dropped the object", packet)
	}

	lx, ly := cell(3, 1)
	model, packet, handled = model.handleEditorTextMouse(tea.MouseReleaseMsg(tea.Mouse{Button: tea.MouseLeft, X: lx, Y: ly}))
	want := protocol.EncodeGUIInlineObjectMove(7, protocol.AgentPromptWindowID, 814, 1, rows[1].ID, 3)
	if !handled || model.textDrag != nil || !bytes.Equal(packet, want) {
		t.Fatalf("release on text sent %x, want move %x", packet, want)
	}
	wantBytes := []byte{generated.OPGuiAction, generated.GUIActionInlineObjectAction, 0, 0, 0, 7, 3, 0xFF, 0xFE, 0, 0, 0, 0, 0, 0, 0x03, 0x2E, 0, 0, 0, 1}
	wantBytes = append(wantBytes, 0, 0, 0, 0, 0, 0, 0, byte(rows[1].ID), 0, 0, 0, 3)
	if !bytes.Equal(packet, wantBytes) {
		t.Fatalf("move bytes = %x, want %x", packet, wantBytes)
	}

	model, _, _ = model.handleEditorTextMouse(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: x, Y: y}))
	model, packet, handled = model.handleEditorTextMouse(tea.MouseReleaseMsg(tea.Mouse{Button: tea.MouseLeft, X: 0, Y: 0}))
	if !handled || packet != nil || model.textDrag != nil {
		t.Fatalf("release outside the composer sent %x, want nothing", packet)
	}
}

func TestComposerImageClickTravelsThroughTheModelUpdate(t *testing.T) {
	out := make(chan []byte, 64)
	model, _, cell := imagePromptModel(t, out)
	_ = model.View()
	drainOutboundPackets(out)
	x, y := cell(8, 0)
	updated, _ := model.Update(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseRight, X: x, Y: y}))
	model = updated.(Model)
	assertPacketCount(t, drainOutboundPackets(out), protocol.EncodeGUIInlineObjectAction(7, protocol.InlineObjectActMenu), 1)

	updated, _ = model.Update(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: x, Y: y}))
	updated.(Model).Update(tea.MouseReleaseMsg(tea.Mouse{Button: tea.MouseLeft, X: x, Y: y}))
	assertPacketCount(t, drainOutboundPackets(out), protocol.EncodeGUIInlineObjectAction(7, protocol.InlineObjectOpen), 1)
}
