package main

import (
	"bytes"
	"testing"

	"github.com/diamondburned/gotk4/pkg/cairo"
	"github.com/diamondburned/gotk4/pkg/pango"
	"github.com/diamondburned/gotk4/pkg/pangocairo"
	"github.com/getminga/minga/go/internal/frame"
	"github.com/getminga/minga/go/internal/frame/frametest"
	"github.com/getminga/minga/go/internal/protocol"
)

func TestPresentedPointerUsesScrolledRowAndComposedBoundary(t *testing.T) {
	const text = "A🦊e\u0301中"
	canvas := cairo.CreateImageSurface(cairo.FormatARGB32, 200, 30)
	ctx := cairo.Create(canvas)
	layout := pango.NewLayout(pangocairo.CreateContext(ctx))
	layout.SetText(text)
	width, _ := layout.PixelSize()
	shown := presentedPane{
		token: 37, gutter: 40, textY: 20, horizontal: 14,
		rows: []paintedRow{{index: 605, row: protocol.WindowRow{ID: 996, Text: text}, layout: layout}},
	}
	hit, ok := shown.hit(float64(shown.gutter-shown.horizontal+width+4), 26, 20)
	if !ok || hit != (textHit{37, 605, 996, 6}) {
		t.Fatalf("hit after composed text = %+v; ok=%v", hit, ok)
	}
	if _, ok := shown.hit(float64(shown.gutter-1), 26, 20); ok {
		t.Fatal("a text hit must not claim the gutter")
	}
	if count := characterOffset(text, 3); count != 2 {
		t.Fatalf("UTF-16 offset after astral character maps to character %d, want 2", count)
	}
}

func TestTextCaretUsesVisualOrderInBidirectionalText(t *testing.T) {
	const text = "A אב B"
	surface := cairo.CreateImageSurface(cairo.FormatARGB32, 160, 30)
	cr := cairo.Create(surface)
	layout := pango.NewLayout(pangocairo.CreateContext(cr))
	layout.SetText(text)
	columns := textColumns(text)
	first, width := textCaret(layout, columns, 2, 0, 8)
	second, _ := textCaret(layout, columns, 3, 0, 8)
	if first <= second || width <= 0 {
		t.Fatalf("two right-to-left letters have x = %f, %f and width %f", first, second, width)
	}
}

func TestGutterLineNumberModes(t *testing.T) {
	for _, tc := range []struct {
		style byte
		line  uint32
		want  string
	}{
		{0, 19, "20"}, {0, 21, "2"}, {1, 21, "22"}, {2, 19, "0"}, {2, 17, "2"},
	} {
		if got := gutterNumber(tc.style, tc.line, 19); got != tc.want {
			t.Fatalf("mode %d, zero-based line %d: %s, want %s", tc.style, tc.line, got, tc.want)
		}
	}
}

func TestStationaryTwistHoverRetiresWhenFoldProjectionChanges(t *testing.T) {
	command := paneGeometryWindow()
	window := &command.Window
	window.ResidentRows = true
	window.Rows = frametest.ShapeRows(1, frametest.N(), frametest.N(), frametest.N(), frametest.N(), frametest.N())
	window.Geometry.TotalLines, window.Geometry.TotalVisualRows = 5, 5
	var f frontend
	commitPaneCandidate(t, &f, 1, 1, 0, command)
	open := f.scene.Rows[window.ID]
	closed, err := open.WithWireHiddenRows(protocol.WindowContent{
		HiddenRowsSet: true, HiddenRows: []protocol.HiddenRowRange{{StartRow: 1, RowCount: 2}},
	})
	if err != nil {
		t.Fatal(err)
	}
	head := protocol.AuthoredGutterRegion{Role: protocol.AuthoredGutterPending, Unit: 42, FirstLine: 2, LastLine: 2}
	g := protocol.Gutter{AuthorshipUpdate: &protocol.GutterAuthorshipUpdate{Revision: 11, Added: []protocol.AuthoredGutterRegion{head}}, LineNumberWidth: 3, SignColWidth: 3}
	g.Authorship, _ = g.ResolveAuthorship(protocol.Gutter{})
	painted := presentedPane{token: 11, rowHeight: 20, textY: 20, textEnd: 120, rows: make([]paintedRow, 5)}
	painted.rows[2].twist = paintedTwist{cell: foldCell{40, 48}, head: head}
	p := pane{window: *window, rows: open, gutter: g, shown: painted}
	const x, y = 44, 70
	if !p.twistHoverAt(x, y) || p.twistHoverBasisChanged(*window, open, g, false) {
		t.Fatal("unchanged publication lost its painted head")
	}
	if !open.SameRows(closed) || closed.Hidden().IndexOf(2) == open.Hidden().IndexOf(2) {
		t.Fatal("fixture must change the visible row under the pointer without replacing the row tree")
	}
	if !p.twistHoverBasisChanged(*window, closed, g, false) {
		t.Fatal("fold publication retained the stale hover basis")
	}
	p.invalidateTwistHover()
	if p.twistHoverAt(x, y) {
		t.Fatal("motion before the new fold paint rearmed a stale head")
	}
}

func TestPaddedGutterSignUsesTheSameInkForFitAndPaint(t *testing.T) {
	canvas := cairo.CreateImageSurface(cairo.FormatARGB32, 200, 30)
	cr := cairo.Create(canvas)
	layout := pango.NewLayout(pangocairo.CreateContext(cr))
	layout.SetFontDescription(pango.FontDescriptionFromString("Monospace 12"))
	layout.SetText("M")
	cw, _ := layout.PixelSize()
	for _, tc := range []struct {
		name        string
		numbers     byte
		mark, want  string
		authored    bool
		sign, twist foldCell // in grid cells
	}{
		{"numbered annotation", 3, "A ", "A", true, foldCell{3, 4}, foldCell{5, 6}},
		{"ordinary annotation", 3, "A ", "A", false, foldCell{3, 4}, foldCell{}},
		{"hidden numbers", 0, "A ", "A", true, foldCell{1, 2}, foldCell{0, 1}},
		{"wide annotation keeps both cells", 0, "界 ", "界", true, foldCell{0, 2}, foldCell{}},
		{"leading space is not trailing padding", 0, " A ", " A", true, foldCell{0, 2}, foldCell{}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			g := protocol.Gutter{LineNumberWidth: tc.numbers, SignColWidth: 3}
			foldX := (max(int(tc.numbers)-1, 0) + 2) * cw
			label, sign, twist := gutterSignPaint(g, foldCell{foldX, foldX + cw}, tc.mark, tc.authored, (int(tc.numbers)+3)*cw, cw)
			pixels := func(cell foldCell) foldCell { return foldCell{cell.left * cw, cell.right * cw} }
			if label != tc.want || sign != pixels(tc.sign) || twist != pixels(tc.twist) {
				t.Fatalf("paint = %q, %+v, %+v; want %q, %+v, %+v in cells", label, sign, twist, tc.want, tc.sign, tc.twist)
			}
			if tc.want == "A" {
				layout.SetText(label)
				layout.SetWidth((sign.right - sign.left) * pangoScale)
				layout.SetEllipsize(pango.EllipsizeEnd)
				if layout.IsEllipsized() {
					t.Fatalf("one-cell annotation %q was ellipsized in its reserved cell", label)
				}
			}
		})
	}
}

func TestGutterFoldCell(t *testing.T) {
	const cellWidth = 8
	g := protocol.Gutter{LineNumberWidth: 4, SignColWidth: 3, CursorLine: 12}
	for _, tc := range []struct {
		name      string
		kind      byte
		line      uint32
		display   byte
		signWidth byte
		textX     int
		want      foldCell
		glyph     string
	}{
		{"closed beside sign", protocol.WindowRowFoldStart, 8, 1, 3, 56, foldCell{40, 48}, "▸"},
		{"open at cursor", protocol.WindowRowNormal, 12, 4, 3, 56, foldCell{40, 48}, "▾"},
		{"open away from cursor", protocol.WindowRowNormal, 8, 4, 3, 56, foldCell{40, 48}, ""},
		{"ordinary row", protocol.WindowRowNormal, 8, 0, 3, 56, foldCell{}, ""},
		{"continuation", protocol.WindowRowWrapContinuation, 8, 4, 3, 56, foldCell{}, ""},
		{"virtual row", protocol.WindowRowVirtualLine, 8, 4, 3, 56, foldCell{}, ""},
		{"block row", protocol.WindowRowBlockDecoration, 8, 4, 3, 56, foldCell{}, ""},
		{"no fold column", protocol.WindowRowFoldStart, 8, 1, 2, 48, foldCell{}, ""},
		{"clipped fold column", protocol.WindowRowFoldStart, 8, 1, 3, 44, foldCell{}, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			g.SignColWidth = tc.signWidth
			row := protocol.WindowRow{Kind: tc.kind, BufferLine: tc.line}
			entry := protocol.GutterEntry{BufferLine: tc.line, DisplayType: tc.display, SignType: 1}
			cell, glyph := gutterFoldCell(g, row, entry, tc.textX, cellWidth)
			if cell != tc.want || glyph != tc.glyph {
				t.Fatalf("fold cell = %+v, %q; want %+v, %q", cell, glyph, tc.want, tc.glyph)
			}
		})
	}
}

func TestPaneFoldPressUsesPaintedGenerationAndLine(t *testing.T) {
	const (
		windowID   = 7
		generation = 41
		token      = 37
		cellWidth  = 8
		rowHeight  = 20
	)
	canvas := cairo.CreateImageSurface(cairo.FormatARGB32, 200, 30)
	cr := cairo.Create(canvas)
	layout := pango.NewLayout(pangocairo.CreateContext(cr))
	layout.SetText("folded")
	width, _ := layout.PixelSize()
	row := protocol.WindowRow{ID: 996, Kind: protocol.WindowRowFoldStart, BufferLine: 42, Text: "folded"}
	gutter := protocol.Gutter{LineNumberWidth: 4, SignColWidth: 3}
	fold, _ := gutterFoldCell(gutter, row, protocol.GutterEntry{BufferLine: 42, DisplayType: 1, SignType: 1}, 56, cellWidth)
	var sent [][]byte
	f := &frontend{cellWidth: cellWidth, rowHeight: 40, send: func(packet []byte) bool {
		sent = append(sent, packet)
		return true
	}}
	p := pane{
		frontend: f,
		// The next commit has different geometry, generation and fold source.
		window: protocol.WindowContent{ID: windowID, AccessibilityGeneration: 82},
		gutter: protocol.Gutter{LineNumberWidth: 5, SignColWidth: 3, Entries: []protocol.GutterEntry{{BufferLine: 99, DisplayType: 1}}},
		token:  65,
		shown: presentedPane{
			window: protocol.WindowContent{ID: windowID, AccessibilityGeneration: generation},
			token:  token, gutter: 56, textY: 20, textEnd: 60, rowHeight: rowHeight,
			rows: []paintedRow{
				{row: protocol.WindowRow{ID: 995, BufferLine: 41, Text: "folded"}, layout: layout},
				{row: row, index: 605, layout: layout, fold: fold},
			},
		},
	}
	for _, tc := range []struct {
		button byte
		x      float64
		want   []byte
	}{
		{0, 40, protocol.EncodeGUIFoldToggleAtLine(windowID, generation, 42)},
		{2, 47, protocol.EncodeGUIActMenuFoldTarget(windowID, generation, 42)},
	} {
		sent = nil
		p.press(1, tc.button, 0, tc.x, 45)
		if len(sent) != 1 || !bytes.Equal(sent[0], tc.want) || p.drag.token != 0 {
			t.Fatalf("fold press sent %x, drag %+v; want %x and no drag", sent, p.drag, tc.want)
		}
	}
	if got := p.shown.foldPacket(0, 41, 25); got != nil {
		t.Fatalf("ordinary row claimed fold press: %x", got)
	}
	if got := p.shown.foldPacket(0, 41, 60); got != nil {
		t.Fatalf("below painted rows claimed fold press: %x", got)
	}

	// Neither the sign cell beside the chevron nor the text itself is a
	// fold control. They keep the existing text-press and drag behavior.
	f.rowHeight = rowHeight
	for _, tc := range []struct {
		x      float64
		offset uint32
		col    uint16
	}{
		{39, 0, 7},
		{48, 0, 7},
		{56, 0, 7},
		{float64(56 + width + 4), 6, uint16((56 + width + 4) / cellWidth)},
	} {
		sent = nil
		p.press(1, 0, 0, tc.x, 45)
		want := protocol.EncodeEditorTextEvent(windowID, token, 605, 996, tc.offset, 0, 0, protocol.MousePress, 1, 0, 0, 2, tc.col, protocol.NoTerminalCaretRow)
		if len(sent) != 1 || !bytes.Equal(sent[0], want) || p.drag != (textHit{token, 605, 996, tc.offset}) {
			t.Fatalf("text press at %f sent %x, drag %+v; want %x", tc.x, sent, p.drag, want)
		}
		p.drag = textHit{}
	}
}

func TestSelectionPaintStopsAtExclusiveEndColumn(t *testing.T) {
	for _, kind := range []byte{1, 3} {
		const text = "abc"
		surface := cairo.CreateImageSurface(cairo.FormatARGB32, 160, 30)
		cr := cairo.Create(surface)
		layout := pango.NewLayout(pangocairo.CreateContext(cr))
		layout.SetText(text)
		columns := textColumns(text)
		p := pane{window: protocol.WindowContent{Selection: protocol.Selection{Type: kind, EndCol: 1}}}
		start, end, ok := p.selectionAt(0, 0, len(columns)-1)
		if !ok {
			t.Fatalf("selection type %d was not painted", kind)
		}
		fillTextRange(cr, layout, columns, 0xffffff, start, end, 0, 0, 8, 20)
		surface.Flush()
		for col, want := range []bool{true, false} {
			x, width := textCaret(layout, columns, col, 0, 8)
			i := 5*surface.Stride() + 4*int(x+width/2)
			data := surface.Data()
			painted := data[i] != 0 || data[i+1] != 0 || data[i+2] != 0 || data[i+3] != 0
			if painted != want {
				t.Fatalf("selection type %d painted column %d: %t, want %t", kind, col, painted, want)
			}
		}
	}
}

func TestResidentSelectionAccessibilityUsesCommittedSourceRange(t *testing.T) {
	p := pane{
		window: protocol.WindowContent{Geometry: protocol.PaneGeometry{ViewportCols: 3}},
		semantics: &frame.ResidentSemantics{
			Selection: protocol.ResidentSelection{Present: true, Type: 1, StartRow: 10, StartCol: 1, EndRow: 12, EndCol: 3},
		},
	}
	for _, tc := range []struct {
		index, rank int
		text        string
		want        string
		selected    bool
	}{
		{9, 1, "previous", "", false},
		{10, 2, "a界e\u0301z", "界e\u0301z", true},
		{11, 3, "a long row beyond the viewport", "a long row beyond the viewport", true},
		{12, 4, "a界z", "a界", true},
		{13, 5, "next", "", false},
	} {
		start, end, ok := p.accessibleSelectionAt(tc.text, textColumns(tc.text), tc.index, tc.rank)
		if ok != tc.selected || string([]rune(tc.text)[start:end]) != tc.want {
			t.Fatalf("row %d range %d:%d, selected %t; want %q, %t", tc.index, start, end, ok, tc.want, tc.selected)
		}
	}
	p.semantics.Selection = protocol.ResidentSelection{Present: true, Type: 2, StartRow: 10, EndRow: 10}
	text := "whole line beyond viewport"
	start, end, ok := p.accessibleSelectionAt(text, textColumns(text), 10, 2)
	if !ok || string([]rune(text)[start:end]) != text {
		t.Fatalf("linewise selection = %d:%d, %t", start, end, ok)
	}
	p.semantics.Selection.Present = false
	if _, _, ok := p.accessibleSelectionAt(text, textColumns(text), 10, 2); ok {
		t.Fatal("cleared resident selection remains accessible")
	}
}

func TestNativePanePublishesResidentSelectionToAccessibleText(t *testing.T) {
	if !nativeGTKTest(t) {
		return
	}
	command := paneGeometryWindow()
	window := &command.Window
	window.ResidentRows = true
	window.AccessibilityLabel = "*file-list* [RO]"
	window.Rows = frametest.ShapeRows(1, frametest.PlainShape(4)...)
	paths := []string{"lib/first.ex", "lib/猫.ex", "lib/retry_two.ex", "lib/last.ex"}
	for i, path := range paths {
		window.Rows[i].Text = path
	}
	window.Geometry.TotalLines, window.Geometry.TotalVisualRows = 4, 4
	f := frontend{cellWidth: 8, rowHeight: 20, font: pango.FontDescriptionFromString("Monospace 12")}
	commitPaneCandidate(t, &f, 1, 1, 0, command)
	p := pane{
		frontend: &f, view: newAccessibleEditor(),
		window: f.scene.Windows[window.ID], rows: f.scene.Rows[window.ID],
		semantics: &frame.ResidentSemantics{Selection: protocol.ResidentSelection{
			Present: true, Type: 2, StartRow: 1, EndRow: 2,
		}},
	}
	surface := cairo.CreateImageSurface(cairo.FormatARGB32, 160, 240)
	cr := cairo.Create(surface)
	p.draw(p.view, cr, 160, 240)
	text, first, last := accessibleEditorContents(p.view)
	want := "lib/first.ex\nlib/猫.ex\nlib/retry_two.ex\nlib/last.ex"
	if text != want || first != len("lib/first.ex\n") || last != first+len([]rune("lib/猫.ex\nlib/retry_two.ex")) {
		t.Fatalf("accessible text %q, selection %d:%d", text, first, last)
	}
	p.semantics.Selection.Present = false
	p.draw(p.view, cr, 160, 240)
	text, first, last = accessibleEditorContents(p.view)
	if text != want || first != -1 || last != -1 {
		t.Fatalf("cleared accessible selection: %q, %d:%d", text, first, last)
	}
}
