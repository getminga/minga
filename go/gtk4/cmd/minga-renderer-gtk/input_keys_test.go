package main

import (
	"bytes"
	"testing"

	"github.com/diamondburned/gotk4/pkg/gdk/v4"
	"github.com/getminga/minga/go/internal/frame"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

// Keymap rows as gdk_display_map_keycode reports them for one hardware key in
// a two-layout keymap: group 0 then group 1, each at level 0 (plain) and 1 (Shift).
func twoLayouts(us0, us1, other0, other1 uint) []keymapEntry {
	return []keymapEntry{
		{group: 0, level: 0, keyval: us0}, {group: 0, level: 1, keyval: us1},
		{group: 1, level: 0, keyval: other0}, {group: 1, level: 1, keyval: other1},
	}
}

func TestChordsMatchThePhysicalKeyNotTheShiftedKeysym(t *testing.T) {
	period := twoLayouts(gdk.KEY_period, gdk.KEY_greater, gdk.KEY_period, gdk.KEY_colon) // us,de
	yz := twoLayouts(gdk.KEY_y, gdk.KEY_Y, gdk.KEY_z, gdk.KEY_Z)                         // us,de
	cyrillicC := twoLayouts(gdk.KEY_c, gdk.KEY_C, gdk.KEY_Cyrillic_es, gdk.KEY_Cyrillic_ES)
	greekA := twoLayouts(gdk.KEY_a, gdk.KEY_A, gdk.KEY_Greek_alpha, gdk.KEY_Greek_ALPHA)
	ctrlShift := protocol.ModCtrl | protocol.ModShift
	for _, tc := range []struct {
		name     string
		keyval   uint
		mods     byte
		entries  []keymapEntry
		wantRune rune
		wantMods byte
	}{
		{"US ⌃⇧. is not ⌃>", gdk.KEY_greater, ctrlShift, period, '.', ctrlShift},
		{"German ⌃⇧. is not ⌃:", gdk.KEY_colon, ctrlShift, period, '.', ctrlShift},
		{"German ⌃Z follows the German layout's letter", gdk.KEY_z, protocol.ModCtrl, yz, 'z', protocol.ModCtrl},
		{"Cyrillic ⌃С is ⌃C", gdk.KEY_Cyrillic_es, protocol.ModCtrl, cyrillicC, 'c', protocol.ModCtrl},
		{"Cyrillic ⌃⇧С is ⌃⇧C", gdk.KEY_Cyrillic_ES, ctrlShift, cyrillicC, 'c', ctrlShift},
		{"Greek ⌥α is ⌥A", gdk.KEY_Greek_alpha, protocol.ModAlt, greekA, 'a', protocol.ModAlt},
		{"Caps Lock does not uppercase a chord", gdk.KEY_C, protocol.ModCtrl, cyrillicC, 'c', protocol.ModCtrl},
		{"no Latin layout keeps the old lowercase fallback", gdk.KEY_Cyrillic_ES, ctrlShift,
			[]keymapEntry{{0, 0, gdk.KEY_Cyrillic_es}, {0, 1, gdk.KEY_Cyrillic_ES}}, 'с', ctrlShift},
		{"unknown key keeps the old lowercase fallback", gdk.KEY_greater, ctrlShift, nil, '>', ctrlShift},
		{"German ⌃AltGr+9 stays ⌃]", gdk.KEY_bracketright, protocol.ModCtrl,
			[]keymapEntry{{0, 0, gdk.KEY_9}, {0, 1, gdk.KEY_parenright}, {0, 2, gdk.KEY_bracketright}}, ']', protocol.ModCtrl},
		{"keypad keys keep their Num Lock level", gdk.KEY_KP_1, protocol.ModCtrl,
			[]keymapEntry{{0, 0, gdk.KEY_KP_End}, {0, 1, gdk.KEY_KP_1}}, '1', protocol.ModCtrl},
	} {
		t.Run(tc.name, func(t *testing.T) {
			r, mods := keyCode(chordKeyval(tc.keyval, tc.entries), tc.mods)
			if r != tc.wantRune || mods != tc.wantMods {
				t.Fatalf("got %q mods %#x, want %q mods %#x", r, mods, tc.wantRune, tc.wantMods)
			}
		})
	}
	for _, special := range []uint{gdk.KEY_Return, gdk.KEY_Escape, gdk.KEY_ISO_Left_Tab, gdk.KEY_Left} {
		entries := []keymapEntry{{0, 0, special}, {1, 0, special}}
		if got := chordKeyval(special, entries); got != special {
			t.Fatalf("special key %#x became %#x", special, got)
		}
	}
}

func TestPlainTypingStillUsesTheShiftedKeysym(t *testing.T) {
	if r, mods := keyCode(gdk.KEY_greater, protocol.ModShift); r != '>' || mods != 0 {
		t.Fatalf("plain ⇧. = %q mods %#x, want '>' with Shift consumed", r, mods)
	}
	if r, mods := keyCode(gdk.KEY_Cyrillic_es, 0); r != 'с' || mods != 0 {
		t.Fatalf("plain Cyrillic typing = %q mods %#x", r, mods)
	}
}

func TestMetaIsNotSuper(t *testing.T) {
	if got := wireModifiers(gdk.AltMask | gdk.MetaMask); got != protocol.ModAlt {
		t.Fatalf("X11 Alt with Meta = %#x, want Alt only", got)
	}
	if got := wireModifiers(gdk.MetaMask); got != 0 {
		t.Fatalf("Meta alone = %#x, want no modifier", got)
	}
	if got := wireModifiers(gdk.SuperMask); got != protocol.ModSuper {
		t.Fatalf("Super = %#x, want Super", got)
	}
}

func TestClipboardChordsAreCtrlShiftCAndV(t *testing.T) {
	ctrlShift := protocol.ModCtrl | protocol.ModShift
	for _, tc := range []struct {
		key  uint
		mods byte
		want clipboardAction
	}{
		{gdk.KEY_c, ctrlShift, clipboardChordCopy},
		{gdk.KEY_C, ctrlShift, clipboardChordCopy},
		{gdk.KEY_v, ctrlShift, clipboardChordPaste},
		{gdk.KEY_c, protocol.ModCtrl, clipboardChordNone},
		{gdk.KEY_v, protocol.ModCtrl, clipboardChordNone},
		{gdk.KEY_c, ctrlShift | protocol.ModAlt, clipboardChordNone},
	} {
		if got := clipboardChord(tc.key, tc.mods); got != tc.want {
			t.Fatalf("clipboardChord(%#x, %#x) = %d, want %d", tc.key, tc.mods, got, tc.want)
		}
	}
	// A Cyrillic layout's ⌃⇧С is the physical C key, so it copies too.
	entries := twoLayouts(gdk.KEY_c, gdk.KEY_C, gdk.KEY_Cyrillic_es, gdk.KEY_Cyrillic_ES)
	if got := clipboardChord(chordKeyval(gdk.KEY_Cyrillic_ES, entries), ctrlShift); got != clipboardChordCopy {
		t.Fatalf("Cyrillic ⌃⇧С = %d, want copy", got)
	}
}

func TestCopyAsksTheBEAMForItsModeAwareCopy(t *testing.T) {
	var packets [][]byte
	f := frontend{
		scene: scene{chrome: map[byte]protocol.ChromePayload{
			generated.OPGuiFocusOwner: {FocusOwner: generated.GuiFocusOwnerFields{WindowID: 1}},
		}},
		send: func(packet []byte) bool { packets = append(packets, packet); return true },
	}
	f.clipboardCopy()
	if len(packets) != 1 || !bytes.Equal(packets[0], protocol.EncodeGUICmdCopy()) {
		t.Fatalf("copy sent %x, want cmd_copy", packets)
	}
	f.scene.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: actMenuSurface}}
	f.clipboardCopy()
	if len(packets) != 1 {
		t.Fatalf("an act menu has nothing to copy: %x", packets)
	}
}

func TestMiddleClickPastesPrimaryIntoTheClickedPane(t *testing.T) {
	var packets [][]byte
	f := frontend{
		scene: scene{
			Snapshot: frame.Snapshot{Windows: map[uint16]protocol.WindowContent{
				1: {ID: 1, AccessibilityGeneration: 10},
				2: {ID: 2, AccessibilityGeneration: 20},
			}},
			chrome: map[byte]protocol.ChromePayload{
				generated.OPGuiFocusOwner: {FocusOwner: generated.GuiFocusOwnerFields{WindowID: 1}},
			},
		},
		send: func(packet []byte) bool { packets = append(packets, packet); return true },
	}
	f.input.transition(f.scene.inputTarget())
	epoch := f.input.epoch
	f.receivePrimaryText(epoch, 1, 10, "focused")
	f.receivePrimaryText(epoch, 2, 20, "other")
	f.receivePrimaryText(epoch, 1, 10, "")
	want := [][]byte{
		protocol.EncodePaste("focused"),
		protocol.EncodeGUIFocusWindow(2, 20), protocol.EncodePaste("other"),
	}
	if len(packets) != len(want) {
		t.Fatalf("primary paste sent %x, want %x", packets, want)
	}
	for n := range want {
		if !bytes.Equal(packets[n], want[n]) {
			t.Fatalf("packet %d = %x, want %x", n, packets[n], want[n])
		}
	}
	f.input.invalidate() // Focus moved before the primary selection arrived.
	f.receivePrimaryText(epoch, 1, 10, "late")
	if len(packets) != len(want) {
		t.Fatalf("stale primary paste sent text: %x", packets[len(want):])
	}
}

func TestWindowFrameFollowsTheDesktop(t *testing.T) {
	for desktop, want := range map[string]bool{
		"KDE": true, "kde": true, "ubuntu:GNOME": false, "GNOME": false, "Hyprland": false, "": false, "X-Generic:KDE": true,
	} {
		if got := serverSideFrame(desktop); got != want {
			t.Fatalf("serverSideFrame(%q) = %v, want %v", desktop, got, want)
		}
	}
	allEdges := gdk.ToplevelStateTiled | tiledEdges
	leftHalf := allEdges &^ gdk.ToplevelStateRightTiled
	for _, tc := range []struct {
		desktop string
		state   gdk.ToplevelState
		want    bool
	}{
		{"Hyprland", 0, false},
		{"Hyprland", leftHalf, false},
		{"Hyprland", gdk.ToplevelStateTiled, false},
		{"X-Generic:hyprland", 0, false},
		{"sway", 0, false},
		{"i3", 0, false},
		{"river", 0, false},
		{"niri", 0, false},
		{"", leftHalf, false},
		{"", gdk.ToplevelStateTiled, false},
		{"", 0, true},
		{"Hyprland", allEdges, false},
		{"sway", allEdges, false},
		{"Hyprland", allEdges | gdk.ToplevelStateMaximized, false},
		{"ubuntu:GNOME", allEdges | gdk.ToplevelStateMaximized, true},
		{"GNOME", allEdges, true},
		{"GNOME", leftHalf, true},
	} {
		if got := headerBarShown(tc.desktop, tc.state); got != tc.want {
			t.Fatalf("headerBarShown(%q, %v) = %v, want %v", tc.desktop, tc.state, got, tc.want)
		}
	}
}
