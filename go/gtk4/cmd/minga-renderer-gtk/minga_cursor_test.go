package main

import (
	"bytes"
	"testing"

	"github.com/diamondburned/gotk4/pkg/cairo"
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
		w.Annotations = []protocol.LineAnnotation{{Row: 0, Kind: 1, Text: "!"}}
		w.AnnotationsSet = true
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
				// The button follows the measured trailing annotation, not just the code.
				row := p.shown.rows[0]
				lineWidth, _ := row.layout.PixelSize()
				annotation := p.view.CreatePangoLayout("!")
				annotation.SetFontDescription(f.font)
				annotationWidth, _ := annotation.PixelSize()
				earliest := p.shown.left + p.shown.gutter + lineWidth + f.cellWidth + annotationWidth + f.cellWidth
				if p.chipPlacement.x < earliest {
					t.Errorf("chip overlaps trailing annotation: x=%d, want >= %d", p.chipPlacement.x, earliest)
				}
				p.chip.Emit("clicked")
				if len(sent) == 0 || !bytes.Equal(sent[len(sent)-1], protocol.EncodeGUIExecuteCommand(w.MingaCursor.Target)) {
					t.Errorf("native chip failed exact activation: %x", sent)
				}
				t.Logf("mapped chip %dx%d, target %s", p.chip.Width(), p.chip.Height(), p.chipTarget)
				gutter := protocol.Gutter{Active: true, CursorLine: 0, CursorDiagnostic: "diagnostic too long to leave room for the chip"}
				p.publish(*w, f.scene.Rows[w.ID], nil, gutter, 0, false)
				stage = 1
			} else if stage == 1 && !p.chip.Mapped() {
				// The label no longer fits, but the caret must still paint.
				surface := cairo.CreateImageSurface(cairo.FormatARGB32, p.view.Width(), p.view.Height())
				p.draw(p.view, cairo.Create(surface), p.view.Width(), p.view.Height())
				surface.Flush()
				row := p.shown.rows[0]
				caret, _ := textCaret(row.layout, row.columns, int(w.MingaCursor.Column), 1, float64(f.cellWidth))
				x := p.shown.gutter + int(caret)
				y := p.shown.textY + f.rowHeight/2
				data := surface.Data()
				offset := y*surface.Stride() + (x+1)*4
				ink := f.fixtureColor(byte(generated.ColorRoleMinga), 0)
				got := uint32(data[offset+2])<<16 | uint32(data[offset+1])<<8 | uint32(data[offset])
				if got != ink {
					t.Errorf("narrow label hid the caret: pixel %#x, want %#x", got, ink)
				}
				clear := *w
				clear.MingaCursor = generated.PaneMingaCursor{}
				p.publish(clear, f.scene.Rows[w.ID], nil, protocol.Gutter{}, 0, false)
				stage = 2
			} else if stage == 2 && p.chipTarget == "" && !p.chip.Mapped() {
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

func TestTwistHoverTooltipIncludesGoalLabelWhenMultiAgent(t *testing.T) {
	head := protocol.AuthoredGutterRegion{Role: protocol.AuthoredGutterPending, Unit: 42, FirstLine: 0, LastLine: 0}
	single := protocol.Gutter{
		AuthorshipUpdate: &protocol.GutterAuthorshipUpdate{
			Kind:     protocol.GutterAuthorshipSnapshot,
			Revision: 11,
			Added:    []protocol.AuthoredGutterRegion{head},
		},
	}
	single.Authorship, _ = single.ResolveAuthorship(protocol.Gutter{})
	painted := presentedPane{token: 11, rowHeight: 20, textY: 20, textEnd: 60, rows: []paintedRow{
		{twist: paintedTwist{cell: foldCell{40, 48}, head: head}},
	}}
	p := pane{gutter: single, shown: painted}
	if got := p.twistHoverTooltipAt(44, 30); got != "Actions for this change · g. at the change" {
		t.Fatalf("single-agent tooltip = %q", got)
	}

	multi := protocol.Gutter{
		AuthorshipUpdate: &protocol.GutterAuthorshipUpdate{
			Kind:      protocol.GutterAuthorshipSnapshot,
			Revision:  12,
			Added:     []protocol.AuthoredGutterRegion{head},
			Labels:    []generated.GutterAuthoredLabel{{Unit: 42, Label: "Fix auth lookup"}},
			LabelsSet: true,
		},
	}
	multi.Authorship, _ = multi.ResolveAuthorship(protocol.Gutter{})
	p.gutter = multi
	if got := p.twistHoverTooltipAt(44, 30); got != "Fix auth lookup · Keep, Reject, Show Diff, Open · g. at the change" {
		t.Fatalf("multi-agent tooltip = %q", got)
	}
}
