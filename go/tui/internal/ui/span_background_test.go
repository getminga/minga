package ui

import (
	"strings"
	"testing"

	"charm.land/lipgloss/v2"
	xansi "github.com/charmbracelet/x/ansi"

	"github.com/getminga/minga/go/internal/generated"

	"github.com/getminga/minga/go/internal/protocol"
)

func TestSpanBackgroundTintsCellsPastRowText(t *testing.T) {
	model := New(12, 3, nil)
	const tint = 0x2C3A2C
	code := protocol.Span{StartCol: 0, EndCol: 4, FG: 0x98BE65, BG: tint}
	fill := protocol.Span{StartCol: 4, EndCol: 10, BG: tint}

	tinted := model.renderRow(protocol.WindowContent{}, protocol.WindowRow{Text: "+ ab", Spans: []protocol.Span{code, fill}}, 0, 10, false, 0)
	untinted := model.renderRow(protocol.WindowContent{}, protocol.WindowRow{Text: "+ ab", Spans: []protocol.Span{code}}, 0, 10, false, 0)

	if xansi.Strip(tinted) != xansi.Strip(untinted) || xansi.StringWidth(tinted) != 10 {
		t.Fatalf("tint must not change row text or width: %q vs %q", xansi.Strip(tinted), xansi.Strip(untinted))
	}
	if tinted == untinted {
		t.Fatal("a background span past the row text must paint its cells")
	}
	if strings.Count(xansi.Strip(tinted), " ") != 7 {
		t.Fatalf("row should keep one text space and six tinted blanks: %q", xansi.Strip(tinted))
	}
}

func TestForegroundOnlySpanPastRowTextLeavesCellsUnpainted(t *testing.T) {
	model := New(12, 3, nil)
	row := protocol.WindowRow{Text: "ab", Spans: []protocol.Span{{StartCol: 0, EndCol: 10, FG: 0x98BE65}}}
	plain := protocol.WindowRow{Text: "ab", Spans: []protocol.Span{{StartCol: 0, EndCol: 2, FG: 0x98BE65}}}

	if model.renderRow(protocol.WindowContent{}, row, 0, 10, false, 0) != model.renderRow(protocol.WindowContent{}, plain, 0, 10, false, 0) {
		t.Fatal("only a span background extends past the row text")
	}
}

// The BEAM sends bg 0 for a span with no background of its own (a syntax token on the editor surface) and a non-zero
// bg only for a deliberate fill such as a search match or review tint. The cursorline band shows under the first and
// yields to the second.
func TestCursorlineBandShowsUnderSpansWithoutTheirOwnBackground(t *testing.T) {
	model := New(12, 3, nil)
	const band = 0x414559
	const fill = 0xE5C890
	bandSGR := "48;2;65;69;89"
	fillSGR := "48;2;229;200;144"
	for _, tc := range []struct {
		name     string
		span     protocol.Span
		cursor   bool
		wantBand bool
		wantFill bool
	}{
		{"syntax token on the cursorline takes the band", protocol.Span{StartCol: 0, EndCol: 4, FG: 0xCA9EE6}, true, true, false},
		{"deliberate background wins over the band", protocol.Span{StartCol: 0, EndCol: 4, FG: 0x232634, BG: fill}, true, false, true},
		{"syntax token off the cursorline has no band", protocol.Span{StartCol: 0, EndCol: 4, FG: 0xCA9EE6}, false, false, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			row := model.renderRow(protocol.WindowContent{}, protocol.WindowRow{Text: "defm", Spans: []protocol.Span{tc.span}}, 0, 10, tc.cursor, band)
			// The SGR sequence written immediately before the first token cell.
			at := strings.Index(row, "md")
			token := row[strings.LastIndex(row[:at], "\x1b["):at]
			if got := strings.Contains(token, bandSGR); got != tc.wantBand {
				t.Fatalf("token cells band = %v, want %v: %q", got, tc.wantBand, row)
			}
			if got := strings.Contains(token, fillSGR); got != tc.wantFill {
				t.Fatalf("token cells fill = %v, want %v: %q", got, tc.wantFill, row)
			}
		})
	}
}

// The cursorline is a band across the whole text area, as in Neovim, so the cells past the row's text take it too.
func TestCursorlineBandFillsTheRowPastItsText(t *testing.T) {
	model := New(12, 3, nil)
	const width = 10
	const band = 0x414559
	row := protocol.WindowRow{Text: "defm", Spans: []protocol.Span{{StartCol: 0, EndCol: 4, FG: 0xCA9EE6}}}

	assertBandCells(t, model.renderRow(protocol.WindowContent{}, row, 0, width, true, band), width, band, 0, width)

	// A Minga cursor past the text keeps the band in the gaps before its caret and before its chip.
	const wide = 24
	row.ID = 7
	cursor := generated.PaneMingaCursor{RowID: 7, Column: 6, LabelColumn: 9, Target: "open_minga_cursor:1:<0.1.0>:task"}
	window := protocol.WindowContent{MingaCursor: cursor, MingaCursorSet: true}
	rendered := model.renderRow(window, row, 0, wide, true, band)
	assertBandCells(t, rendered, wide, band, 4, 6)
	assertBandCells(t, rendered, wide, band, 7, 9)

	// An annotation without its own background sits on the band; one with a deliberate background keeps it.
	const tag = 0x8CAAEE
	annotated := protocol.WindowContent{Annotations: []protocol.LineAnnotation{{Row: 0, Text: "hint"}, {Row: 0, Text: "tag", BG: tag}}}
	rendered = model.renderRow(annotated, protocol.WindowRow{Text: "defm"}, 0, wide, true, band)
	assertBandCells(t, rendered, wide, band, 4, 9)
	assertBandCells(t, rendered, wide, tag, 9, 13)
	assertBandCells(t, rendered, wide, band, 13, wide)
}

func assertBandCells(t *testing.T, rendered string, width int, band uint32, from int, to int) {
	t.Helper()
	if got := xansi.StringWidth(rendered); got != width {
		t.Fatalf("row width = %d, want %d", got, width)
	}
	cells := lipgloss.NewCanvas(width, 1).Compose(lipgloss.NewLayer(rendered))
	for col := from; col < to; col++ {
		cell := cells.CellAt(col, 0)
		if cell == nil || cell.Style.Bg == nil {
			t.Fatalf("cell %d has no background, want the cursorline band: %q", col, rendered)
		}
		r, g, b, _ := cell.Style.Bg.RGBA()
		if got := uint32(r>>8)<<16 | uint32(g>>8)<<8 | uint32(b>>8); got != band {
			t.Fatalf("cell %d background = #%06X, want the cursorline band #%06X: %q", col, got, band, rendered)
		}
	}
}
