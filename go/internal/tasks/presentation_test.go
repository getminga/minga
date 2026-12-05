package tasks

import (
	"encoding/binary"
	"testing"

	"github.com/getminga/minga/go/internal/generated"
)

func TestPresentationSeparatesRowDecisionFromStopAndDiff(t *testing.T) {
	row := RowTarget{ID: "task-a", Offer: 71}
	other := RowTarget{ID: "task-b", Offer: 71}
	drawer := generated.GuiTasksDrawerFields{
		Visible: 1, Focused: 1, KeyOffer: 71,
		Rows: []generated.TasksDrawerRow{{ID: row.ID, Flags: Selected, ApprovalOffer: row.Offer}},
	}
	shown := Present(drawer, true)
	if !shown.KeyVisible || !row.Visible(shown) || other.Visible(shown) {
		t.Fatal("a request witness must authorize only its own row and keyboard offer")
	}
	clipped := Present(drawer, false)
	if clipped.KeyOffer != 71 || clipped.KeyVisible || row.Visible(clipped) {
		t.Fatal("a clipped request must retain its reveal identity without authorizing decisions")
	}
	drawer.KeyOffer = 82
	drawer.Prompt = "Stop this task?"
	stop := Present(drawer, true)
	if !stop.KeyVisible || stop.KeyOffer != 82 || row.Visible(stop) {
		t.Fatal("the Stop question must not witness a row's approval")
	}
	drawer.Prompt, drawer.View, drawer.KeyOffer = "", DiffView, 71
	diff := Present(drawer, true)
	if !diff.KeyVisible || row.Visible(diff) {
		t.Fatal("the diff authorizes the displayed keyboard offer, not a hidden list row")
	}
	drawer.Focused = 0
	if got := Present(drawer, true); got.KeyVisible || got.KeyOffer != 0 {
		t.Fatal("an unfocused diff must not authorize keyboard decisions")
	}
}

func TestCapturedRowActionKeepsOfferAfterReplacement(t *testing.T) {
	drawer := generated.GuiTasksDrawerFields{
		Visible: 1, Focused: 1, KeyOffer: 11,
		Rows: []generated.TasksDrawerRow{{ID: "task", Flags: Selected, ApprovalOffer: 11}},
	}
	old := RowTarget{ID: "task", Offer: 11}
	painted := Present(drawer, true)
	drawer.Rows[0].ApprovalOffer, drawer.KeyOffer = 12, 12
	replacement := Present(drawer, true)
	for _, test := range []struct {
		name         string
		presentation Presentation
		flags        byte
	}{
		{"displayed", painted, 2},
		{"replacement", replacement, 0},
	} {
		t.Run(test.name, func(t *testing.T) {
			packet := old.Action("y", test.presentation)
			if packet[2] != test.flags || binary.BigEndian.Uint64(packet[3:11]) != 11 || string(packet[12:16]) != "task" || string(packet[17:]) != "y" {
				t.Fatalf("old row action lost its displayed identity or borrowed a new witness: %x", packet)
			}
		})
	}
}
