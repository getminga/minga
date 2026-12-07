package main

import (
	"bytes"
	"encoding/binary"
	"testing"

	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
	"github.com/getminga/minga/go/internal/tasks"
)

func TestTasksHeldKeyCannotAcquireReplacementOffer(t *testing.T) {
	var packet []byte
	f := frontend{
		scene: scene{chrome: make(map[byte]protocol.ChromePayload)},
		send:  func(p []byte) bool { packet = p; return true },
	}
	drawer := generated.GuiTasksDrawerFields{
		Visible: 1, Focused: 1, KeyOffer: 81,
		Rows: []generated.TasksDrawerRow{{ID: "task", Flags: tasks.Selected, ApprovalOffer: 81}},
	}
	f.chromeView.tasks = &tasksView{presented: tasks.Present(drawer, true)}
	setOwner := func(surface uint8) {
		f.scene.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: surface}}
	}
	assertKey := func(r rune, mods byte, repeated bool, offer uint64, visible bool) {
		t.Helper()
		if !f.tasksKey(r, mods, repeated) {
			t.Fatal("Tasks did not consume its focused key")
		}
		flags := byte(1)
		if visible {
			flags |= 2
		}
		if len(packet) != 16 || packet[2] != flags || binary.BigEndian.Uint64(packet[3:11]) != offer || binary.BigEndian.Uint32(packet[11:15]) != uint32(r) || packet[15] != mods {
			t.Fatalf("key = %x; want %q modifiers %d offer %d visibility %v", packet, r, mods, offer, visible)
		}
	}
	// A letter that started in the editor must remain a repeat when focus moves.
	if f.tasksKey('y', 0, false) || packet != nil {
		t.Fatal("Tasks consumed a key owned by the editor")
	}
	setOwner(14)
	assertKey('y', 0, true, 0, false)
	assertKey('y', 0, false, 81, true)

	// A new commit is not a new paint. The next physical press must still
	// carry the offer the user saw, not the replacement in the scene.
	drawer.KeyOffer, drawer.Rows[0].ApprovalOffer = 82, 82
	f.scene.chrome[generated.OPGuiTasksDrawer] = protocol.ChromePayload{TasksDrawer: drawer}
	assertKey('y', 0, false, 81, true)
	f.chromeView.tasks.presented = tasks.Present(drawer, true)
	assertKey('Y', protocol.ModShift, true, 0, false)
	assertKey('y', 0, false, 82, true)
}

func TestTasksRequestVisibilityRequiresEntireText(t *testing.T) {
	for _, test := range []struct {
		name       string
		x, y, w, h float32
		visible    bool
	}{
		{"fully visible", 8, 10, 92, 74, true},
		{"bottom clipped", 8, 11, 92, 74, false},
		{"right clipped", 9, 10, 92, 74, false},
		{"scrolled above", 8, -1, 92, 74, false},
		{"unallocated", 0, 0, 0, 0, false},
	} {
		t.Run(test.name, func(t *testing.T) {
			if got := tasksFullyVisible(test.x, test.y, test.w, test.h, 100, 84); got != test.visible {
				t.Fatalf("full request visibility = %v, want %v", got, test.visible)
			}
		})
	}
}

func TestTasksDrawerReservesNativeGridExceptWhileCovered(t *testing.T) {
	f := frontend{
		height: 720,
		scene: scene{chrome: map[byte]protocol.ChromePayload{
			generated.OPGuiTasksDrawer: {TasksDrawer: generated.GuiTasksDrawerFields{Visible: 1, View: tasks.DiffView, ViewOffset: 15}},
		}},
	}
	height := f.tasksHeight()
	if height != (720-minibufferHeight)*40/100 || f.nativeFooterHeight() != height {
		t.Fatalf("Tasks must reserve its native height once; drawer %d, footer %d", height, f.nativeFooterHeight())
	}
	f.scene.chrome[generated.OPGuiPicker] = protocol.ChromePayload{Picker: protocol.Picker{Visible: true, Presentation: protocol.PickerSwitcher}}
	if f.tasksHeight() != 0 || f.nativeFooterHeight() != f.switcherHeight() {
		t.Fatal("a covering switcher must replace, not stack, the Tasks reservation")
	}
	delete(f.scene.chrome, generated.OPGuiPicker)
	if f.tasksHeight() != height || f.scene.chrome[generated.OPGuiTasksDrawer].TasksDrawer.ViewOffset != 15 {
		t.Fatal("closing the switcher lost the covered drawer")
	}
}

func TestTasksHeaderFitsMeasuredGroups(t *testing.T) {
	const title, hints = 240, 340
	exact := title + hints + chromeGap + 2*chromeInset
	for _, test := range []struct {
		name                string
		width, title, hints int
		want                gtk.Orientation
	}{
		{"both groups fit", exact, title, hints, gtk.OrientationHorizontal},
		{"one pixel too narrow", exact - 1, title, hints, gtk.OrientationVertical},
		{"same viewport with enlarged text", exact, 320, 400, gtk.OrientationVertical},
		{"no focused hints", 190, title, 0, gtk.OrientationHorizontal},
	} {
		t.Run(test.name, func(t *testing.T) {
			if got := tasksHeaderOrientation(test.width, test.title, test.hints); got != test.want {
				t.Fatalf("header orientation = %v, want %v", got, test.want)
			}
		})
	}
}

func TestTasksHeaderTargetsDisplayedSelection(t *testing.T) {
	drawer := generated.GuiTasksDrawerFields{
		Visible: 1, Focused: 1, KeyOffer: 81,
		Rows: []generated.TasksDrawerRow{
			{ID: "other", ApprovalOffer: 25},
			{ID: "shown", Flags: tasks.Selected, ApprovalOffer: 81},
		},
	}
	// A replacement frame must not redirect a clicked Stop or Open to its
	// newly selected row. Nor can a click borrow that row's approval witness.
	replacement := generated.GuiTasksDrawerFields{
		Visible: 1, Focused: 1, KeyOffer: 25,
		Rows: []generated.TasksDrawerRow{{ID: "other", Flags: tasks.Selected, ApprovalOffer: 25}},
	}
	painted := tasks.Present(drawer, true)
	next := tasks.Present(replacement, true)
	for _, key := range []string{"x", "↩"} {
		action := tasksHintAction(drawer, key)
		if action == nil {
			t.Fatalf("%q has no header action", key)
		}
		if got := action(painted); !bytes.Equal(got, protocol.EncodeGUITasksDrawerAction("shown", key, 81, true)) {
			t.Fatalf("%q = %x; want displayed row and witness", key, got)
		}
		if got := action(next); !bytes.Equal(got, protocol.EncodeGUITasksDrawerAction("shown", key, 81, false)) {
			t.Fatalf("%q = %x; want original row, not replacement witness", key, got)
		}
	}
	for _, key := range []string{"j", "k"} {
		action := tasksHintAction(drawer, key)
		if action == nil {
			t.Fatalf("%q has no separate navigation action", key)
		}
		if got := action(painted); !bytes.Equal(got, protocol.EncodeGUITasksDrawerKey(uint32(key[0]), 0, 81, true)) {
			t.Fatalf("%q = %x; want directional Tasks key", key, got)
		}
	}
	action := tasksHintAction(drawer, "c")
	if action == nil || !bytes.Equal(action(painted), protocol.EncodeGUITasksDrawerAction("", "c", 0, false)) {
		t.Fatal("New task must use the drawer's direct action")
	}
}

func TestTasksOutputRecoveryNamesThePaintedOffer(t *testing.T) {
	drawer := generated.GuiTasksDrawerFields{
		Visible: 1, Focused: 1, View: 2, KeyOffer: 81,
		Hints: []generated.TasksDrawerHint{{Key: "r", Label: "Retry"}, {Key: "f", Label: "Ask Minga to fix"}, {Key: "↩", Label: "Open file:line"}, {Key: "q", Label: "Back"}},
	}
	painted := tasks.Present(drawer, false)
	for _, key := range []string{"r", "f", "↩"} {
		action := tasksHintAction(drawer, key)
		want := protocol.EncodeGUITasksDrawerAction("", key, 81, false)
		if action == nil || !bytes.Equal(action(painted), want) {
			t.Fatalf("%q lost the offered output action", key)
		}
		if got := action(tasks.Presentation{OutputOffer: 82}); got != nil {
			t.Fatalf("%q acquired a replacement output: %x", key, got)
		}
		drawer.Focused = 0
		if got := action(tasks.Present(drawer, false)); !bytes.Equal(got, want) {
			t.Fatalf("%q lost its pointer action when the drawer was unfocused: %x", key, got)
		}
		drawer.Focused = 1
	}
	back := tasksHintAction(drawer, "q")
	for _, presentation := range []tasks.Presentation{painted, {OutputOffer: 82}, {}} {
		if back == nil || !bytes.Equal(back(presentation), protocol.EncodeGUITasksDrawerAction("", "q", 81, false)) {
			t.Fatal("Back must work even without the painted offer")
		}
	}
	drawer.Hints = []generated.TasksDrawerHint{{Key: "q", Label: "Back"}}
	if tasksHintAction(drawer, "↩") != nil || tasksHintAction(drawer, "r") != nil || tasksHintAction(drawer, "f") != nil {
		t.Fatal("an unavailable action became a pointer target")
	}
}

func TestTasksFilterHintsUseDrawerActionsNotApprovalOrClose(t *testing.T) {
	drawer := generated.GuiTasksDrawerFields{
		Visible: 1, Focused: 1, KeyOffer: 81,
		Rows: []generated.TasksDrawerRow{{ID: "task", Flags: tasks.Selected, ApprovalOffer: 81}},
		Hints: []generated.TasksDrawerHint{
			{Key: "/", Label: "Filter"},
			{Key: "esc", Label: "Clear filter"},
			{Key: "q", Label: "close"},
		},
	}
	painted := tasks.Present(drawer, true)
	for _, key := range []string{"/", "esc", "q"} {
		action := tasksHintAction(drawer, key)
		if action == nil || !bytes.Equal(action(painted), protocol.EncodeGUITasksDrawerAction("", key, 0, false)) {
			t.Fatalf("%q must send its drawer action without borrowing the approval offer", key)
		}
	}
	drawer.Prompt = "Stop this task?"
	for _, key := range []string{"/", "esc"} {
		if tasksHintAction(drawer, key) != nil {
			t.Fatalf("pending Stop cannot offer filter action %q", key)
		}
	}
	drawer.Prompt = ""
	drawer.View = tasks.DiffView
	drawer.Hints = []generated.TasksDrawerHint{{Key: "esc", Label: "back"}}
	back := tasksHintAction(drawer, "esc")
	if back == nil || !bytes.Equal(back(painted), protocol.EncodeGUITasksDrawerAction("", "q", 0, false)) {
		t.Fatal("diff Escape must retain its ordinary back action")
	}
}

func TestTasksHeaderEmptyRunCapturesExactCommand(t *testing.T) {
	drawer := generated.GuiTasksDrawerFields{
		Visible: 1, Focused: 1, HasEmpty: 1,
		Empty: generated.EmptyList{
			Selected: 1,
			Actions:  []generated.EmptyListAction{{ID: "agent_new_task"}, {ID: "agent_session_history"}},
		},
	}
	run := tasksHintAction(drawer, "↩")
	drawer.Empty.Selected = 0
	next := tasks.Present(drawer, false)
	if run == nil || !bytes.Equal(run(next), protocol.EncodeGUITasksDrawerAction("", "empty:agent_session_history", 0, false)) {
		t.Fatal("Run must execute the empty-state command the user clicked, not the new selection")
	}
	if tasksHintAction(drawer, "x") != nil {
		t.Fatal("An empty drawer has no Stop target")
	}
}

func TestTasksDiffHeaderRequiresExactPaintedOffer(t *testing.T) {
	// The diff asks its own question; its answers stay pointer targets for that exact offer.
	drawer := generated.GuiTasksDrawerFields{Visible: 1, Focused: 1, View: tasks.DiffView, KeyOffer: 81, Prompt: "Create lib/a.ex?"}
	for _, key := range []string{"y", "a", "t", "n"} {
		action := tasksHintAction(drawer, key)
		if action == nil {
			t.Fatalf("diff hint %q is not actionable", key)
		}
		for _, visible := range []bool{false, true} {
			if got := action(tasks.Present(drawer, visible)); !bytes.Equal(got, protocol.EncodeGUITasksDrawerKey(uint32(key[0]), 0, 81, visible)) {
				t.Fatalf("diff hint %q = %x; want offer 81 and visibility %v", key, got, visible)
			}
		}
		replacement := drawer
		replacement.KeyOffer = 82
		if got := action(tasks.Present(replacement, true)); got != nil {
			t.Fatalf("diff hint %q borrowed a replacement offer: %x", key, got)
		}
	}
	drawer.View = tasks.ListView
	drawer.Prompt = "Stop this task? y stop · n keep it running"
	for _, key := range []string{"j", "k", "c", "x", "↩"} {
		if tasksHintAction(drawer, key) != nil {
			t.Fatalf("pending Stop prompt cannot offer %q", key)
		}
	}
}
