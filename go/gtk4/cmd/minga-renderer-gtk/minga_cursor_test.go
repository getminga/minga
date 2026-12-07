package main

import (
	"bytes"
	"testing"

	"github.com/diamondburned/gotk4/pkg/core/glib"
	"github.com/diamondburned/gotk4/pkg/gio/v2"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

func TestNativeMingaCursorChip(t *testing.T) {
	if !nativeGTKTest(t) {
		return
	}
	app := gtk.NewApplication("dev.mingacode.MingaCursorTest", gio.ApplicationNonUnique)
	completed := false
	app.ConnectActivate(func() {
		var sent [][]byte
		f := newFrontend(app, func(packet []byte) bool { sent = append(sent, packet); return true }, app.Quit)
		f.window.SetTitle("Minga edit chip fixture")
		fixture := paneGeometryWindow()
		w := &fixture.Window
		w.Rows = []protocol.WindowRow{{ID: 42, Kind: protocol.WindowRowNormal, Text: "edited", SourceLines: 1}}
		w.MingaCursor = generated.PaneMingaCursor{RowID: 42, Column: 6, LabelColumn: 7, Title: "Refine lookup", Target: "open_minga_cursor:7:<0.1.0>:task"}
		w.MingaCursorSet = true
		commitPaneCandidate(t, f, 1, 1, 0, fixture)
		p := f.newPane(w.ID)
		f.panes[w.ID] = p
		f.fixed.Put(p.view, 0, 0)
		f.fixed.Put(p.chip, 0, 0)
		f.applyChromeTheme()
		f.window.Present()
		stage := -1
		deadline := glib.TimeoutSecondsAdd(10, func() {
			t.Errorf("timed out waiting for Minga cursor presentation, stage %d; pane %dx%d, cell %dx%d, placement %+v", stage, p.view.Width(), p.view.Height(), f.cellWidth, f.rowHeight, p.chipPlacement)
			app.Quit()
		})
		glib.TimeoutAdd(20, func() bool {
			if stage == -1 && f.cellWidth > 0 && f.rowHeight > 0 {
				p.publish(*w, f.scene.Rows[w.ID], nil, protocol.Gutter{}, 0, true)
				stage = 0
			} else if stage == 0 && p.chip.Mapped() && p.chip.Width() > 0 {
				if p.chip.TooltipText() != w.MingaCursor.Title {
					t.Error("chip lost the task name")
				}
				p.chip.Emit("clicked")
				if len(sent) == 0 || !bytes.Equal(sent[len(sent)-1], protocol.EncodeGUIExecuteCommand(w.MingaCursor.Target)) {
					t.Errorf("native chip failed exact activation: %x", sent)
				}
				t.Logf("mapped chip %dx%d, target %s", p.chip.Width(), p.chip.Height(), p.chipTarget)
				clear := *w
				clear.MingaCursor = generated.PaneMingaCursor{}
				p.publish(clear, f.scene.Rows[w.ID], nil, protocol.Gutter{}, 0, false)
				stage = 1
			} else if stage == 1 && !p.chip.Mapped() {
				completed = true
				glib.SourceRemove(deadline)
				app.Quit()
				return false
			}
			return true
		})
	})
	app.Run(nil)
	if !completed {
		t.Fatal("chip was not displayed then cleared")
	}
}
