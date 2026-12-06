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
	assertKey(27, 42, true, false) // Escape may close even an unpainted replacement.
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

func TestActMenuReturnChoosesPaintedActionNotNewerSelection(t *testing.T) {
	approve := generated.ActMenuRow{ID: 21, Key: "y", Label: "Approve once"}
	deny := generated.ActMenuRow{ID: 22, Key: "n", Label: "Deny"}
	menu := generated.GuiActMenuFields{
		Visible: 1, BoundKeys: 1, OfferID: 41,
		Selected: approve.ID, Lead: []generated.ActMenuRow{approve, deny},
	}
	var packets [][]byte
	f := frontend{
		scene: scene{chrome: map[byte]protocol.ChromePayload{
			generated.OPGuiFocusOwner: {FocusOwner: generated.GuiFocusOwnerFields{Surface: actMenuSurface}},
			generated.OPGuiActMenu:    {ActMenu: menu},
		}},
		send: func(p []byte) bool { packets = append(packets, p); return true },
	}
	view := &actMenuView{painted: actMenuTarget{offer: 41, bound: true, visible: true, selected: deny.ID}}
	f.chromeView.actMenu = view
	pressReturn := func(repeated bool, want []byte) {
		t.Helper()
		packets = nil
		if !f.actMenuKey(13, 0, repeated) {
			t.Fatal("Return escaped the menu")
		}
		if want == nil {
			if len(packets) != 0 {
				t.Fatalf("Return sent an unauthorized action: %x", packets)
			}
		} else if len(packets) != 1 || !bytes.Equal(packets[0], want) {
			t.Fatalf("Return sent %x, want %x", packets, want)
		}
	}
	// Up has advanced BEAM's selection, but the previous Deny is still visible.
	pressReturn(false, protocol.EncodeGUIBoundActMenuAction(41, deny.ID, true))
	pressReturn(true, nil)
	view.painted.selected = 0 // No actionable selected label was painted.
	pressReturn(false, nil)
	view.painted.selected = approve.ID
	view.painted.visible = false
	pressReturn(false, protocol.EncodeGUIBoundActMenuAction(41, approve.ID, false))
	view.painted.visible = true
	pressReturn(false, protocol.EncodeGUIBoundActMenuAction(41, approve.ID, true))
	menu.OfferID++
	f.scene.chrome[generated.OPGuiActMenu] = protocol.ChromePayload{ActMenu: menu}
	pressReturn(false, nil) // Never borrow the previous offer.

	menu.BoundKeys = 0
	f.scene.chrome[generated.OPGuiActMenu] = protocol.ChromePayload{ActMenu: menu}
	view.painted = actMenuTarget{offer: menu.OfferID, selected: deny.ID}
	pressReturn(false, protocol.EncodeGUIActMenuAction(menu.OfferID, deny.ID))
}

func TestActMenuReturnNeverConfirmsReviewYes(t *testing.T) {
	menu := generated.GuiActMenuFields{BoundKeys: 1}
	for _, row := range []generated.ActMenuRow{
		{ID: 5, Key: "n", Label: "No"},
		{ID: 8, Key: "y", Label: "Yes"},
		{ID: 11, Key: "y", Label: "Approve once"},
	} {
		target := actMenuTarget{
			offer: 41, bound: true, visible: true, selected: row.ID,
			selectedReviewYes: actMenuReviewYes(menu, row),
		}
		want := protocol.EncodeGUIBoundActMenuAction(41, row.ID, true)
		if row.Label == "Yes" {
			want = nil
		}
		if got := target.key(13, 0, false); !bytes.Equal(got, want) {
			t.Fatalf("Return on %s sent %x, want %x", row.Label, got, want)
		}
		if got := target.key(27, 0, true); !bytes.Equal(got, protocol.EncodeGUIActMenuKey(41, 27, 0, false)) {
			t.Fatalf("Escape failed to cancel held menu input: %x", got)
		}
	}
}

func TestActMenuPreeditPreservesCommittedFilter(t *testing.T) {
	if got := actMenuFilterLabel("ap", "é"); got != "› apé" {
		t.Fatalf("composition was absent from the filter: %q", got)
	}
	if got := actMenuFilterLabel("ap", ""); got != "› ap" {
		t.Fatalf("cancelled composition changed the committed filter: %q", got)
	}
	if got := actMenuFilterLabel("", "界"); got != "› 界" {
		t.Fatalf("the placeholder displaced active composition: %q", got)
	}
}

func TestActMenuNativeActivationRequiresExactPaintedRow(t *testing.T) {
	visible := &actMenuRowView{offer: 12, id: 27, painted: true}
	offscreen := &actMenuRowView{offer: 12, id: 28}
	menu := &actMenuView{
		model:   generated.GuiActMenuFields{OfferID: 12, BoundKeys: 1},
		painted: actMenuTarget{offer: 12, bound: true, visible: true, selected: visible.id},
		rows:    map[uint16]*actMenuRowView{visible.id: visible, offscreen.id: offscreen},
	}
	assertAction := func(row *actMenuRowView, want []byte) {
		t.Helper()
		if got := menu.rowAction(row); !bytes.Equal(got, want) {
			t.Fatalf("native activation of row %d sent %x, want %x", row.id, got, want)
		}
	}
	assertAction(visible, protocol.EncodeGUIBoundActMenuAction(12, visible.id, true))
	assertAction(offscreen, nil) // A visible title and selected sibling cannot witness this choice.
	if menu.rowActivatable(offscreen, true) || menu.rowActivatable(offscreen, false) {
		t.Fatal("an offscreen native button accepted Return or Space")
	}
	offscreen.painted = true
	assertAction(offscreen, protocol.EncodeGUIBoundActMenuAction(12, offscreen.id, true))
	if !menu.rowActivatable(offscreen, true) || !menu.rowActivatable(offscreen, false) {
		t.Fatal("a newly painted native button did not accept activation")
	}
	offscreen.reviewYes = true
	if menu.rowActivatable(offscreen, true) || !menu.rowActivatable(offscreen, false) {
		t.Fatal("Review Yes must reject native Return but allow an explicit Space activation")
	}
	assertAction(offscreen, protocol.EncodeGUIBoundActMenuAction(12, offscreen.id, true))
	offscreen.painted = false // Scrolled out before native activation.
	assertAction(offscreen, nil)

	// A menu update rebuilds the row with the same ID. The old widget's
	// pending clicked callback cannot reuse the replacement's witness.
	replacement := &actMenuRowView{offer: 12, id: visible.id}
	menu.rows[visible.id] = replacement
	assertAction(visible, nil)
	assertAction(replacement, nil)
	replacement.painted = true
	menu.painted.visible = false
	assertAction(replacement, protocol.EncodeGUIBoundActMenuAction(12, replacement.id, false))
	menu.painted = actMenuTarget{offer: 13, bound: true, visible: true}
	assertAction(replacement, nil)

	// Nondecision controls, including closing, remain available.
	for _, id := range []uint16{0, actMenuFilter} {
		if got := menu.controlAction(id); !bytes.Equal(got, protocol.EncodeGUIBoundActMenuAction(12, id, false)) {
			t.Fatalf("control %d failed to address its offer: %x", id, got)
		}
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
