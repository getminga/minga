package main

import (
	"bytes"
	"testing"

	"github.com/diamondburned/gotk4/pkg/cairo"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

func TestAuthoredGutterUsesCommittedSourceFacts(t *testing.T) {
	head := protocol.AuthoredGutterRegion{Role: protocol.AuthoredGutterPending, Unit: 42, FirstLine: 1, LastLine: 3}
	other := protocol.AuthoredGutterRegion{Role: protocol.AuthoredGutterDeletion, Unit: 43, FirstLine: 5, FirstColumn: 6, LastLine: 5}
	g := protocol.Gutter{AuthorshipUpdate: &protocol.GutterAuthorshipUpdate{Revision: 11, Added: []protocol.AuthoredGutterRegion{
		head, {Role: protocol.AuthoredGutterYou, FirstLine: 2, LastLine: 2},
		{Role: protocol.AuthoredGutterKept, FirstLine: 4, LastLine: 4}, other,
		{Role: protocol.AuthoredGutterYou, FirstLine: 6, LastLine: 6},
	}}}
	a, ok := g.ResolveAuthorship(protocol.Gutter{})
	if !ok {
		t.Fatal("invalid authorship fixture")
	}
	rows := []protocol.WindowRow{{BufferLine: 0}, {BufferLine: 1}, {BufferLine: 2}, {BufferLine: 2, Kind: protocol.WindowRowVirtualLine}, {BufferLine: 3, Kind: protocol.WindowRowFoldStart}, {BufferLine: 4}, {BufferLine: 5}, {BufferLine: 6}, {BufferLine: 7}}
	for i, want := range []struct {
		visible, action, shared bool
		role                    byte
	}{
		{}, {true, true, false, protocol.AuthoredGutterPending}, {true, false, true, protocol.AuthoredGutterPending}, {},
		{true, false, false, protocol.AuthoredGutterPending}, {true, false, false, protocol.AuthoredGutterKept},
		{true, true, false, protocol.AuthoredGutterDeletion}, {true, false, false, protocol.AuthoredGutterYou}, {},
	} {
		got := gutterTwistAt(a, rows, i)
		if got.visible != want.visible || got.actionable() != want.action || got.shared != want.shared || (got.visible && got.region.Role != want.role) {
			t.Fatalf("row %d: %+v, want %+v", i, got, want)
		}
	}
	for _, slice := range [][]protocol.WindowRow{rows[2:], rows[3:], {{BufferLine: 1, Kind: protocol.WindowRowWrapContinuation}}} {
		got := gutterTwistAt(a, slice, 0)
		if !got.actionable() || got.region != head {
			t.Fatalf("sticky head = %+v", got)
		}
	}
	if got := gutterTwistAt(a, []protocol.WindowRow{{Kind: protocol.WindowRowVirtualLine, BufferLine: 5}, {BufferLine: 5}}, 0); got.visible {
		t.Fatalf("virtual row stole a real head: %+v", got)
	}
}

func TestAuthoredGutterFitsWithoutStealingFoldOrSign(t *testing.T) {
	for _, tc := range []struct {
		numbers, signs byte
		fold           foldCell
		fullSign       bool
		width          int
		want           foldCell
	}{
		{3, 3, foldCell{32, 40}, true, 48, foldCell{40, 48}},
		{3, 3, foldCell{32, 40}, true, 43, foldCell{}},
		{0, 3, foldCell{16, 24}, false, 24, foldCell{0, 8}},
		{0, 3, foldCell{16, 24}, true, 24, foldCell{}},
		{0, 3, foldCell{}, true, 24, foldCell{16, 24}},
		{0, 0, foldCell{}, false, 24, foldCell{}},
	} {
		g := protocol.Gutter{LineNumberWidth: tc.numbers, SignColWidth: tc.signs}
		if got := twistCell(g, tc.fold, tc.fullSign, tc.width, 8); got != tc.want {
			t.Fatalf("%+v: cell %+v", tc, got)
		}
	}
}

func TestAuthoredGutterPaintRetainsHeadAndThemeStrands(t *testing.T) {
	const minga, shade, you, kept = 0xf000ff, 0x50b060, 0x1090ff, 0x808080
	colors := map[byte]uint32{byte(generated.ColorRoleMinga): minga, byte(generated.ColorRoleMingaShade): shade, byte(generated.ColorRoleYouShade): you, byte(generated.ColorRoleMingaKept): kept, byte(generated.ColorRoleYou): you}
	f := &frontend{rowHeight: 26, scene: scene{chrome: map[byte]protocol.ChromePayload{generated.OPGuiTheme: {Theme: protocol.Theme{Colors: colors}}}}}
	p := pane{frontend: f}
	head := protocol.AuthoredGutterRegion{Role: protocol.AuthoredGutterPending, Unit: 42, FirstLine: 2, LastLine: 4}
	for _, tc := range []struct {
		twist  gutterTwist
		colors []uint32
		action bool
	}{
		{gutterTwist{head, true, true, false, 2}, []uint32{minga, shade}, true},
		{gutterTwist{head, true, false, true, 3}, []uint32{minga, you}, false},
		{gutterTwist{protocol.AuthoredGutterRegion{Role: protocol.AuthoredGutterKept}, true, false, false, 4}, []uint32{kept}, false},
		{gutterTwist{protocol.AuthoredGutterRegion{Role: protocol.AuthoredGutterYou}, true, false, false, 5}, []uint32{you}, false},
	} {
		s := cairo.CreateImageSurface(cairo.FormatARGB32, 30, 26)
		cr := cairo.Create(s)
		painted := p.paintTwist(cr, tc.twist, foldCell{10, 20}, 0, 0, 0xffffff)
		s.Flush()
		data := s.Data()
		found := map[uint32]bool{}
		for y := range 26 {
			for x := range 30 {
				i := y*s.Stride() + x*4
				alpha := int(data[i+3])
				if alpha != 0 {
					if x < 10 || x >= 20 {
						t.Fatalf("ink escaped cell at %d", x)
					}
				}
				if alpha < 64 {
					continue
				}
				for _, color := range tc.colors {
					match := true
					for c := range 3 {
						want := (int(color>>(8*c)&255)*alpha + 127) / 255
						if delta := int(data[i+c]) - want; delta < -1 || delta > 1 {
							match = false
						}
					}
					if match {
						found[color] = true
					}
				}
			}
		}
		for _, color := range tc.colors {
			if !found[color] {
				t.Fatalf("missing role %06x for %+v", color, tc.twist)
			}
		}
		if (painted.head.Unit != 0) != tc.action {
			t.Fatalf("paint produced wrong action: %+v", painted)
		}
	}
}

func TestAuthoredHeadPressNeverBorrowsReplacement(t *testing.T) {
	head := protocol.AuthoredGutterRegion{Role: protocol.AuthoredGutterPending, Unit: 42, FirstLine: 2, FirstColumn: 4, LastLine: 3}
	var sent [][]byte
	f := &frontend{cellWidth: 8, rowHeight: 20, send: func(packet []byte) bool { sent = append(sent, packet); return true }}
	p := pane{frontend: f, shown: presentedPane{window: protocol.WindowContent{ID: 7}, token: 22, authorshipRevision: 11, cellWidth: 8, rowHeight: 20, left: 16, top: 40, textY: 20, textEnd: 80, gutter: 48, rows: []paintedRow{{twist: paintedTwist{foldCell{40, 48}, head}}, {twist: paintedTwist{cell: foldCell{40, 48}}}}}}
	for _, button := range []byte{0, 2} {
		sent = nil
		p.press(1, button, 0, 45, 25)
		want := protocol.EncodeGUIReviewRibbonAct(7, 11, head, 3, 7)
		if len(sent) != 1 || !bytes.Equal(sent[0], want) || p.drag.token != 0 {
			t.Fatalf("press = %x, drag %+v, want %x", sent, p.drag, want)
		}
	}
	if packet, claimed := p.shown.twistPacket(2, 45, 45); packet != nil || !claimed {
		t.Fatal("passive strand right click became a source action")
	}
	for _, point := range [][2]float64{{39, 25}, {48, 25}, {45, 19}, {45, 65}, {45, 80}} {
		if packet, claimed := p.shown.twistPacket(0, point[0], point[1]); packet != nil || claimed {
			t.Fatalf("outside mark %v claimed", point)
		}
	}
	p.shown.authorshipRevision = 12
	p.shown.rows[0].twist.head.Unit = 99
	p.endDrag() // cancellation/release after a replacement cannot target the new head
	if len(sent) != 1 {
		t.Fatalf("held press emitted a replacement: %x", sent)
	}
}
