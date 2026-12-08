package main

import (
	"bytes"
	"testing"

	"github.com/diamondburned/gotk4/pkg/core/glib"
	"github.com/diamondburned/gotk4/pkg/gdk/v4"
	"github.com/diamondburned/gotk4/pkg/gio/v2"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/getminga/minga/go/gtk4/internal/gtktest"
	"github.com/getminga/minga/go/internal/frame"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

func TestLocationDrawerRetainsExactPublicationAndRejectsMissingBase(t *testing.T) {
	diagnostics := protocol.ChromePayload{Opcode: generated.OPGuiDiagnosticsDrawer, DiagnosticsDrawer: generated.GuiDiagnosticsDrawerFields{
		Offer: 32, ReplaceRows: 1, Focused: 1, SelectedID: 80, Rows: []generated.DiagnosticsDrawerRow{{ID: 80, Severity: 1, Location: "3:5"}, {ID: 102, Severity: 2, Location: "8:2"}},
	}}
	quickfix := protocol.ChromePayload{Opcode: generated.OPGuiQuickfixDrawer, QuickfixDrawer: generated.GuiQuickfixDrawerFields{
		Offer: 43, ReplaceRows: 1, Focused: 1, SelectedID: 1, Rows: []generated.QuickfixDrawerRow{{Location: "a.ex:7", Text: "match"}, {Location: "a.ex:7", Text: "match"}},
	}}
	for name, full := range map[string]protocol.ChromePayload{"diagnostics": diagnostics, "quickfix": quickfix} {
		t.Run(name, func(t *testing.T) {
			f := frontend{}
			command := func(p protocol.ChromePayload) protocol.Command {
				return protocol.Command{Kind: protocol.CommandChrome, Chrome: p}
			}
			next, err := f.prepareScene(&frame.Candidate{Keyframe: true, Commands: []protocol.Command{command(full)}})
			if err != nil {
				t.Fatal(err)
			}
			f.scene = next
			old := next.locationDrawer()
			meta := full
			meta.DiagnosticsDrawer.ReplaceRows, meta.DiagnosticsDrawer.Rows, meta.DiagnosticsDrawer.SelectedID = 0, nil, 102
			meta.QuickfixDrawer.ReplaceRows, meta.QuickfixDrawer.Rows, meta.QuickfixDrawer.SelectedID = 0, nil, 2
			next, err = f.prepareScene(&frame.Candidate{Commands: []protocol.Command{command(meta)}})
			if err != nil {
				t.Fatal(err)
			}
			updated := next.locationDrawer()
			if !old.sameRows(updated) || updated.index(updated.selected) != 1 || old.index(old.selected) != 0 {
				t.Fatalf("metadata did not retain ordered rows and independent selection: %+v", updated)
			}
			if _, err := f.prepareScene(&frame.Candidate{Keyframe: true, Commands: []protocol.Command{command(meta)}}); err == nil {
				t.Fatal("keyframe borrowed resident rows from retired base")
			}
			meta.DiagnosticsDrawer.Offer++
			meta.QuickfixDrawer.Offer++
			if _, err := f.prepareScene(&frame.Candidate{Commands: []protocol.Command{command(meta)}}); err == nil {
				t.Fatal("metadata accepted mismatched offer")
			}
			if f.scene.locationDrawer().selected != old.selected {
				t.Fatal("rejection affected committed selection")
			}
		})
	}
}

func TestLocationDrawerPacketsUseExactOfferedIdentity(t *testing.T) {
	d := locationDrawer{opcode: generated.OPGuiDiagnosticsDrawer, offer: 900, focused: true, selected: 4294967412,
		diagnostics: []generated.DiagnosticsDrawerRow{{ID: 5}, {ID: 4294967412}}}
	if got := d.selectedPacket(); !bytes.Equal(got, protocol.EncodeGUIDiagnosticsDrawerAction(900, 1, 4294967412)) {
		t.Fatalf("selected = %x", got)
	}
	if got := d.packet(1, 2); got != nil {
		t.Fatalf("index was mistaken for diagnostic identity: %x", got)
	}
	d.focused = false
	if got := d.packet(0, 0); got != nil {
		t.Fatalf("unfocused diagnostics action: %x", got)
	}
	d.focused, d.selected = true, 0
	d.empty = generated.EmptyList{Selected: 1, Actions: []generated.EmptyListAction{{ID: "tool_manage"}, {ID: "lsp_info"}}}
	if got := d.selectedPacket(); !bytes.Equal(got, protocol.EncodeGUIDiagnosticsDrawerAction(900, 4, 0)) {
		t.Fatalf("remedy = %x", got)
	}
	q := locationDrawer{opcode: generated.OPGuiQuickfixDrawer, offer: 78, selected: 2, quickfix: []generated.QuickfixDrawerRow{{Location: "same:4"}, {Location: "same:4"}}}
	if got := q.selectedPacket(); !bytes.Equal(got, protocol.EncodeGUIQuickfixDrawerAction(78, 1, 2)) {
		t.Fatalf("unfocused selected result = %x", got)
	}
	if got := q.packet(1, 3); got != nil {
		t.Fatalf("out of range result = %x", got)
	}
	if got := q.packet(0, 0); !bytes.Equal(got, protocol.EncodeGUIQuickfixDrawerAction(78, 0, 0)) {
		t.Fatalf("close = %x", got)
	}
}

func TestLocationDrawerHeightAndFocusRetireOnSwitch(t *testing.T) {
	f := frontend{height: 600, width: 480}
	f.scene.chrome = map[byte]protocol.ChromePayload{}
	base := f.nativeFooterHeight()
	f.scene.chrome[generated.OPGuiDiagnosticsDrawer] = protocol.ChromePayload{DiagnosticsDrawer: generated.GuiDiagnosticsDrawerFields{Offer: 41, Focused: 1}}
	f.scene.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: diagnosticsFocusSurface}}
	first := f.scene.inputTarget()
	want := locationDrawerHeight(f.height - max(minibufferHeight, f.minibufferAreaHeight()))
	if first.offer != 41 || f.nativeFooterHeight() != base+want || want <= 2*listingRowHeight {
		t.Fatalf("diagnostics footer=%d, focus=%+v", f.nativeFooterHeight(), first)
	}
	f.scene.chrome[generated.OPGuiDiagnosticsDrawer] = protocol.ChromePayload{DiagnosticsDrawer: generated.GuiDiagnosticsDrawerFields{Offer: 42, Focused: 1}}
	if f.scene.inputTarget() == first {
		t.Fatal("new publication retained held key identity")
	}
	delete(f.scene.chrome, generated.OPGuiDiagnosticsDrawer)
	f.scene.chrome[generated.OPGuiQuickfixDrawer] = protocol.ChromePayload{QuickfixDrawer: generated.GuiQuickfixDrawerFields{Offer: 42}}
	f.scene.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: quickfixFocusSurface}}
	if f.scene.inputTarget().offer != 42 || f.nativeFooterHeight() != base+want {
		t.Fatal("switch reserved a second drawer or lost exact focus")
	}
	delete(f.scene.chrome, generated.OPGuiQuickfixDrawer)
	if f.nativeFooterHeight() != base {
		t.Fatal("closing drawer did not return its rows")
	}
	if locationDrawerHeight(80) != 0 {
		t.Fatal("unfittable drawer reserved unusable space")
	}
}

func TestLocationDrawerYieldsToSharedMinibufferInput(t *testing.T) {
	for _, surface := range []uint8{diagnosticsFocusSurface, quickfixFocusSurface} {
		f := frontend{scene: scene{chrome: map[byte]protocol.ChromePayload{
			generated.OPGuiFocusOwner: {FocusOwner: generated.GuiFocusOwnerFields{Surface: surface}},
		}}}
		drawerTarget := f.scene.inputTarget()
		if f.acceptsText() || !f.locationDrawerKey(13, 0, false) {
			t.Fatal("drawer Enter should visit and not accept editor text")
		}
		f.scene.chrome[generated.OPGuiMinibuffer] = protocol.ChromePayload{Mini: protocol.Minibuffer{Visible: true, CursorPos: 0}}
		if !f.acceptsText() || f.locationDrawerKey(13, 0, false) || f.scene.inputTarget() == drawerTarget {
			t.Fatal("active shared prompt did not own input and retire the drawer key target")
		}
		f.scene.chrome[generated.OPGuiMinibuffer] = protocol.ChromePayload{Mini: protocol.Minibuffer{Visible: true, CursorPos: 0xffff}}
		if f.acceptsText() || !f.locationDrawerKey(13, 0, false) || f.scene.inputTarget() != drawerTarget {
			t.Fatal("non-interactive notice stole drawer Enter")
		}
	}
}

func TestLocationDrawerRetiresHeldHeaderActionOnSelectionChange(t *testing.T) {
	if !nativeGTKTest(t) {
		return
	}
	app := gtk.NewApplication("dev.mingacode.LocationHeaderTest", gio.ApplicationNonUnique)
	completed := false
	app.ConnectActivate(func() {
		window := gtk.NewApplicationWindow(app)
		window.SetDefaultSize(680, 500)
		box := gtk.NewBox(gtk.OrientationVertical, 0)
		window.SetChild(box)
		type fixture struct {
			name string
			f    *frontend
			ui   *locationDrawerView
			sent *[][]byte
			next uint64
			want []byte
			held *gtk.Button
		}
		var fixtures []fixture
		for _, d := range []locationDrawer{
			{opcode: generated.OPGuiDiagnosticsDrawer, offer: 41, focused: true, selected: 80,
				title: "Diagnostics", hints: []generated.TasksDrawerHint{{Key: "↩", Label: "open"}},
				diagnostics: []generated.DiagnosticsDrawerRow{{ID: 80, Severity: 1}, {ID: 102, Severity: 2}}},
			{opcode: generated.OPGuiQuickfixDrawer, offer: 42, focused: true, selected: 1,
				title: "Quickfix", hints: []generated.TasksDrawerHint{{Key: "↩", Label: "jump"}},
				quickfix: []generated.QuickfixDrawerRow{{Location: "a:1"}, {Location: "b:2"}}},
		} {
			var sent [][]byte
			f := &frontend{send: func(packet []byte) bool { sent = append(sent, packet); return true }}
			ui := f.newLocationDrawer(d, false)
			f.chromeView.locations = ui
			ui.panel.SetSizeRequest(680, 200)
			box.Append(ui.panel)
			next := uint64(2)
			want := protocol.EncodeGUIQuickfixDrawerAction(42, 1, 2)
			if d.opcode == generated.OPGuiDiagnosticsDrawer {
				next = 102
				want = protocol.EncodeGUIDiagnosticsDrawerAction(41, 1, 102)
			}
			fixtures = append(fixtures, fixture{name: d.title, f: f, ui: ui, sent: &sent, next: next, want: want})
		}
		window.Present()
		clock, ok := window.FrameClock().(*gdk.FrameClock)
		if !ok {
			t.Error("presented window has no frame clock")
			app.Quit()
			return
		}
		// Wait for the product's after-paint handlers to commit both selections.
		// Change the selection between frames, then wait for real presentation again.
		changed, queued := false, false
		clock.ConnectAfterPaint(func() {
			if queued || completed {
				return
			}
			for _, tc := range fixtures {
				if !tc.ui.painted || !tc.ui.panel.Mapped() || tc.ui.paintedSelection.selected != tc.ui.model.selected {
					return
				}
			}
			queued = true
			glib.IdleAdd(func() {
				queued = false
				if !changed {
					for i := range fixtures {
						tc := &fixtures[i]
						ui := tc.ui
						tc.held = ui.jump
						next := ui.model
						next.selected = tc.next
						ui.update(tc.f, next)
						// Until the new target is painted, even its fresh button cannot activate the old presented selection.
						ui.jump.Emit("clicked")
					}
					changed = true
					window.QueueDraw()
					return
				}
				for _, tc := range fixtures {
					ui := tc.ui
					// Simulate release/click delivery to the retired native control after keyboard selection and presentation.
					tc.held.Emit("clicked")
					if len(*tc.sent) != 0 {
						t.Errorf("%s: unpainted or retired header sent %x", tc.name, *tc.sent)
						continue
					}
					ui.jump.Emit("clicked")
					if len(*tc.sent) != 1 || !bytes.Equal((*tc.sent)[0], tc.want) {
						t.Errorf("%s: fresh native activation = %x, want %x", tc.name, *tc.sent, tc.want)
					}
					t.Logf("%s: presented selection %d, retired and fresh header checked", tc.name, tc.next)
				}
				completed = true
				app.Quit()
			})
		})
		glib.TimeoutSecondsAdd(15, func() {
			t.Error("timed out waiting for both location drawer presentations")
			app.Quit()
		})
	})
	if status := app.Run([]string{"location-header-test"}); status != 0 {
		t.Errorf("GTK application exited with status %d", status)
	}
	if !completed {
		t.Error("location header fixture did not complete")
	}
}

func TestLocationDrawerEmptySelectedActionAccessibleName(t *testing.T) {
	if !nativeGTKTest(t) {
		return
	}
	app := gtk.NewApplication("dev.mingacode.LocationEmptyAccessibleTest", gio.ApplicationNonUnique)
	completed := false
	app.ConnectActivate(func() {
		window := gtk.NewApplicationWindow(app)
		window.SetDefaultSize(680, 500)
		f := &frontend{}
		d := locationDrawer{
			opcode: generated.OPGuiDiagnosticsDrawer, offer: 41, focused: true,
			title: "Diagnostics", hints: []generated.TasksDrawerHint{{Key: "↩", Label: "open"}},
			empty: generated.EmptyList{
				Title: "This file is not checked.", Why: "No language server checks this file.",
				Actions: []generated.EmptyListAction{
					{ID: "tool_manage", Label: "Install a language server"},
					{ID: "lsp_info", Label: "Show what ran"},
				},
			},
		}
		ui := f.newLocationDrawer(d, false)
		f.chromeView.locations = ui
		window.SetChild(ui.panel)
		window.Present()
		check := func(index int, name string) {
			gtktest.AssertAccessibleLabel(t, ui.jump, "open selected action")
			gtktest.AssertAccessibleLabel(t, ui.jump.Child(), "open selected action")
			gtktest.AssertAccessibleLabel(t, ui.rows[index], name)
			if !ui.rows[index].IsSelected() || ui.rows[1-index].IsSelected() {
				t.Errorf("native selection did not follow %q", name)
			}
		}
		check(0, "Install a language server")
		d.empty.Selected = 1
		ui.update(f, d)
		check(1, "Show what ran")
		completed = true
		app.Quit()
	})
	if status := app.Run([]string{"location-empty-accessible-test"}); status != 0 || !completed {
		t.Fatalf("GTK accessible fixture exited with status %d, completed=%t", status, completed)
	}
}
