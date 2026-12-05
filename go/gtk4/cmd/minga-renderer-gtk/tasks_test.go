package main

import (
	"encoding/binary"
	"testing"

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
	if height != (720-modelineHeight-minibufferHeight)*40/100 || f.nativeFooterHeight() != modelineHeight+height {
		t.Fatalf("Tasks must reserve its native height once; drawer %d, footer %d", height, f.nativeFooterHeight())
	}
	f.scene.chrome[generated.OPGuiPicker] = protocol.ChromePayload{Picker: protocol.Picker{Visible: true, Presentation: protocol.PickerSwitcher}}
	if f.tasksHeight() != 0 || f.nativeFooterHeight() != modelineHeight+f.switcherHeight() {
		t.Fatal("a covering switcher must replace, not stack, the Tasks reservation")
	}
	delete(f.scene.chrome, generated.OPGuiPicker)
	if f.tasksHeight() != height || f.scene.chrome[generated.OPGuiTasksDrawer].TasksDrawer.ViewOffset != 15 {
		t.Fatal("closing the switcher lost the covered drawer")
	}
}
