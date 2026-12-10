package main

import (
	"bytes"
	"testing"

	"github.com/getminga/minga/go/internal/frame"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

func TestCompletionTransactionFoldsSelectionInWireOrder(t *testing.T) {
	var f frontend
	full := func(gen uint32, selected string) protocol.ChromePayload {
		return protocol.ChromePayload{Opcode: generated.OPGuiCompletion, Complete: protocol.Completion{
			Visible: true, Generation: gen, SelectedID: selected, Documentation: docLines("full"), Matched: 3, Total: 5,
			Items: []protocol.CompletionItem{{ID: "a"}, {ID: "b"}, {ID: "c"}},
		}}
	}
	narrow := func(gen uint32, id, doc string) protocol.ChromePayload {
		return protocol.ChromePayload{Opcode: generated.OPGuiCompletionSelection,
			CompletionSelection: protocol.CompletionSelection{Generation: gen, SelectedID: id, Documentation: docLines(doc)}}
	}
	prepare := func(keyframe bool, payloads ...protocol.ChromePayload) scene {
		t.Helper()
		candidate := frame.Candidate{Keyframe: keyframe}
		for _, payload := range payloads {
			candidate.Commands = append(candidate.Commands, protocol.Command{Kind: protocol.CommandChrome, Chrome: payload})
		}
		next, err := f.prepareScene(&candidate)
		if err != nil {
			t.Fatal(err)
		}
		return next
	}
	check := func(s scene, id, doc string, index int) {
		t.Helper()
		c := s.chrome[generated.OPGuiCompletion].Complete
		if !c.Visible || c.SelectedID != id || completionDocMarkup(c.Documentation) != doc || completionSelected(c) != index || c.Matched != 3 || c.Total != 5 {
			t.Fatalf("completion = %+v, wanted %s / %s / %d", c, id, doc, index)
		}
	}
	f.scene = prepare(true, full(7, "a"))
	check(f.scene, "a", "full", 0)
	candidate := prepare(false, narrow(7, "c", "third"))
	// A candidate not committed (including a rejected frame) is invisible.
	check(f.scene, "a", "full", 0)
	check(candidate, "c", "third", 2)
	rejected := frame.Candidate{Commands: []protocol.Command{
		{Kind: protocol.CommandChrome, Chrome: narrow(7, "b", "rejected")},
		{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
			Opcode: generated.OPGuiDiagnosticsDrawer, DiagnosticsDrawer: generated.GuiDiagnosticsDrawerFields{Offer: 42},
		}},
	}}
	if _, err := f.prepareScene(&rejected); err == nil {
		t.Fatal("candidate with missing drawer base should be rejected")
	}
	check(f.scene, "a", "full", 0)
	f.scene = candidate
	check(prepare(false, narrow(6, "b", "stale"), narrow(7, "missing", "invalid")), "c", "third", 2)
	f.scene = prepare(false, narrow(7, "b", "second"), full(8, "a"))
	check(f.scene, "a", "full", 0)
	f.scene = prepare(false, full(9, "a"), narrow(9, "b", "second"))
	check(f.scene, "b", "second", 1)
	if got := f.scene.chrome[generated.OPGuiCompletion].Complete.Selected; got != 1 {
		t.Fatalf("selection index = %d", got)
	}
	hidden := protocol.ChromePayload{Opcode: generated.OPGuiCompletion}
	for _, result := range []scene{prepare(false, hidden, narrow(9, "a", "late")), prepare(true, narrow(9, "a", "late"))} {
		if result.chrome[generated.OPGuiCompletion].Complete.Visible {
			t.Fatal("hidden or absent keyframe resurrected completion")
		}
	}
}

func TestCompletionActivationFencesReplacedHiddenAndModalOffers(t *testing.T) {
	var packets [][]byte
	f := frontend{send: func(p []byte) bool { packets = append(packets, p); return true }}
	c := protocol.Completion{Visible: true, Generation: 9, SelectedID: "a", Items: []protocol.CompletionItem{{ID: "a"}, {ID: "b"}}}
	f.scene.chrome = map[byte]protocol.ChromePayload{
		generated.OPGuiCompletion: {Complete: c},
		generated.OPGuiFocusOwner: {FocusOwner: generated.GuiFocusOwnerFields{Surface: 9, Generation: 9}},
	}
	old := &completionView{model: c}
	f.chromeView.completion = old
	f.activateCompletion(old, "missing")
	f.activateCompletion(old, "b")
	f.activateCompletion(old, "b")
	// A reused generation or ID is insufficient to reactivate a retired native control.
	newView := &completionView{model: c}
	f.chromeView.completion = newView
	f.activateCompletion(old, "a")
	f.scene.chrome[generated.OPGuiPicker] = protocol.ChromePayload{Picker: protocol.Picker{Visible: true}}
	f.activateCompletion(newView, "a")
	delete(f.scene.chrome, generated.OPGuiPicker)
	c.Visible = false
	f.scene.chrome[generated.OPGuiCompletion] = protocol.ChromePayload{Complete: c}
	f.activateCompletion(newView, "a")
	if want := protocol.EncodeGUISemanticItemActivate(1, 1, 9, []byte("b")); len(packets) != 1 || !bytes.Equal(packets[0], want) {
		t.Fatalf("only the exact offered, nonselected candidate may activate once: %x", packets)
	}
}

func TestCompletionSelectionDoesNotRebindSourceInputMethod(t *testing.T) {
	var packets [][]byte
	f := frontend{send: func(p []byte) bool { packets = append(packets, p); return true }}
	f.scene.Windows = map[uint16]protocol.WindowContent{7: {AccessibilityGeneration: 42}}
	f.scene.chrome = map[byte]protocol.ChromePayload{
		generated.OPGuiFocusOwner: {FocusOwner: generated.GuiFocusOwnerFields{Surface: 9, WindowID: 7, Generation: 12}},
		generated.OPGuiStatusBar:  {Status: protocol.StatusBar{Mode: 1}},
		generated.OPGuiCompletion: {Complete: protocol.Completion{
			Visible: true, Generation: 12, SelectedID: "a", Items: []protocol.CompletionItem{{ID: "a"}, {ID: "b"}},
		}},
	}
	f.input.transition(f.scene.inputTarget())
	binding := f.input.binding
	if !f.acceptsText() || f.input.target.window != 7 || f.input.target.generation != 42 {
		t.Fatal("completion took text ownership away from the source document")
	}
	applyCompletionSelection(f.scene.chrome, protocol.CompletionSelection{Generation: 12, SelectedID: "b"})
	f.input.transition(f.scene.inputTarget())
	f.commitInputText(binding, "λ")
	f.scene.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 7, WindowID: 7, Generation: 13}}
	f.input.transition(f.scene.inputTarget())
	f.commitInputText(binding, "旧")
	if f.completionOwnsPointer() || len(packets) != 1 || !bytes.Equal(packets[0], protocol.EncodePaste("λ")) {
		t.Fatalf("completion selection or prompt crossing changed source IME delivery: %x", packets)
	}
}

func TestCompletionFitTracksCommittedSideAndKeepsSelectedRow(t *testing.T) {
	for _, tc := range []struct {
		name                             string
		rect                             protocol.Rect
		cursor                           uint16
		width, bottom, card              int
		wantX, wantAnchor, wantAvailable int
		above                            bool
	}{
		{"normal", protocol.Rect{Row: 4, Col: 10, Width: 30, Height: 10}, 2, 1200, 700, 340, 100, 80, 620, false},
		{"compact right bottom", protocol.Rect{Row: 8, Col: 35, Width: 20, Height: 8}, 17, 480, 520, 340, 140, 320, 320, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			x, anchor, available, above := completionSpace(tc.rect, tc.cursor, 10, 20, tc.width, tc.bottom, tc.card)
			if x != tc.wantX || anchor != tc.wantAnchor || available != tc.wantAvailable || above != tc.above {
				t.Fatalf("fit %d %d %d %v", x, anchor, available, above)
			}
			for _, budget := range []int{30, 60, available} {
				rows, header, doc := completionFit(10, budget, 30, 20, 200)
				start := minibufferStart(10, 9, rows)
				if rows == 0 || start+rows != 10 || header+doc+rows*30 > budget {
					t.Fatalf("late selection lost from native allocation: budget %d, rows %d, header %d, doc %d, start %d", budget, rows, header, doc, start)
				}
			}
		})
	}
}

func docLines(text string) []protocol.RichLine {
	return []protocol.RichLine{{Segments: []protocol.RichSegment{{Text: text}}}}
}
