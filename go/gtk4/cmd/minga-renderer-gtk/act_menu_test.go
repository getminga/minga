package main

import (
	"bytes"
	"testing"

	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

func TestActMenuBoundKeysKeepPaintedOfferAndSuppressHeldDecisions(t *testing.T) {
	var packets [][]byte
	f := frontend{
		scene: scene{chrome: make(map[byte]protocol.ChromePayload)},
		send:  func(p []byte) bool { packets = append(packets, p); return true },
	}
	owner := func(surface uint8) {
		f.scene.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: surface}}
	}
	commit := func(offer uint64, bound uint8) {
		f.scene.chrome[generated.OPGuiActMenu] = protocol.ChromePayload{ActMenu: generated.GuiActMenuFields{Visible: 1, OfferID: offer, BoundKeys: bound}}
	}
	assertKey := func(r rune, offer uint64, repeated, visible bool) {
		t.Helper()
		packets = nil
		if !f.actMenuKey(r, 0, repeated) || len(packets) != 1 || !bytes.Equal(packets[0], protocol.EncodeGUIActMenuKey(offer, uint32(r), 0, visible)) {
			t.Fatalf("menu did not consume %q with offer %d, visible %v: %x", r, offer, visible, packets)
		}
	}
	owner(actMenuSurface)
	commit(41, 1)
	f.chromeView.actMenu = &actMenuView{painted: actMenuTarget{offer: 41, bound: true, visible: true}}
	assertKey('y', 41, true, false)
	assertKey('y', 41, false, true)

	oldText := f.actMenuTextTarget() // Clipboard text acquired against offer 41.
	commit(42, 1)
	packets = nil
	if !f.actMenuKey('n', 0, false) || !f.actMenuText("deny") || len(packets) != 0 {
		t.Fatal("an unpainted replacement acquired keyboard or filter authority")
	}
	f.chromeView.actMenu = &actMenuView{painted: actMenuTarget{offer: 42, bound: true, visible: false}}
	assertKey('n', 42, false, false) // Clipped title still forwards keys, but not approval.
	packets = nil
	if !f.actMenuText("é x") || len(packets) != 1 || !bytes.Equal(packets[0], protocol.EncodeGUIActMenuFilterText(42, "é x")) {
		t.Fatalf("composed text was not a filter action on the displayed menu: %x", packets)
	}
	if got := oldText.text("earlier paste"); !bytes.Equal(got, protocol.EncodeGUIActMenuFilterText(41, "earlier paste")) {
		t.Fatalf("captured clipboard offer was retargeted: %x", got)
	}
	commit(43, 0)
	packets = nil
	if f.actMenuKey(27, 0, false) || f.actMenuText("text") || len(packets) != 0 {
		t.Fatal("unbound menu input must pass through to ordinary BEAM routing")
	}
}

func TestActMenuPointerChoiceKeepsOriginalOfferAndVisibility(t *testing.T) {
	menu := &actMenuView{
		model:   generated.GuiActMenuFields{OfferID: 12, BoundKeys: 1},
		painted: actMenuTarget{offer: 12, bound: true, visible: true},
	}
	if got := menu.action(27); !bytes.Equal(got, protocol.EncodeGUIBoundActMenuAction(12, 27, true)) {
		t.Fatalf("displayed button sent %x", got)
	}
	// The old widget cannot borrow authority from a separately painted offer.
	menu.painted = actMenuTarget{offer: 13, bound: true, visible: true}
	if got := menu.action(27); !bytes.Equal(got, protocol.EncodeGUIBoundActMenuAction(12, 27, false)) {
		t.Fatalf("old button borrowed the replacement's visibility: %x", got)
	}
	if got := menu.action(actMenuFilter); !bytes.Equal(got, protocol.EncodeGUIBoundActMenuAction(12, 0xffff, false)) {
		t.Fatalf("filter did not name the displayed offer: %x", got)
	}
}

func TestActMenuPositionFitsBesideAnchorAndAboveFooter(t *testing.T) {
	if x, y := actMenuPosition(1000, 600, 420, 200, 800, 520, 18); x != 580 || y != 314 {
		t.Fatalf("menu near bottom right should fit above its anchor, got (%d, %d)", x, y)
	}
	if x, y := actMenuPosition(1000, 600, 420, 200, -1, -1, 18); x != 290 || y != 200 {
		t.Fatalf("centered menu placed at (%d, %d)", x, y)
	}
}
