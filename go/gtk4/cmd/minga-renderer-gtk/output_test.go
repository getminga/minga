package main

import (
	"bytes"
	"math"
	"testing"

	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

func TestOutputViewportRemainsOnSecondHoldThroughEarlierReplies(t *testing.T) {
	const fit = 2
	p := generated.GuiOutputDrawerFields{Offer: 71, StreamInstance: 4, Follow: 1, ReplaceRows: 1, ResumeGeneration: 10, ScrollSequence: 7, Rows: []generated.OutputDrawerRow{{ID: 1}, {ID: 2}, {ID: 3}, {ID: 4}, {ID: 5}}}
	drawer, err := (outputState{}).prepare(p, fit)
	if err != nil {
		t.Fatal(err)
	}
	_, drawer.follow = drawer.follow.NextHold()
	_, drawer.follow = drawer.follow.NextHold()
	drawer.anchor = 2
	for _, update := range []struct {
		seq    uint32
		follow uint8
	}{{7, 1}, {8, 0}, {9, 0}, {9, 1}} {
		p.ScrollSequence, p.Follow = update.seq, update.follow
		p.ResumeGeneration = 11
		p.ReplaceRows, p.Rows, p.FirstRetainedID = 0, nil, 2
		drawer, err = drawer.prepare(p, fit)
		if err != nil {
			t.Fatal(err)
		}
		want := uint32(2)
		if update.seq == 9 && update.follow != 0 {
			want = 4
		}
		if got := drawer.Rows[drawer.start(fit)].ID; got != want {
			t.Fatalf("sequence %d, following = %d: first row %d, want %d", update.seq, update.follow, got, want)
		}
	}
}

func TestOutputHoldDoesNotAdvanceOnFailedSendOrChangedOffer(t *testing.T) {
	current := generated.GuiOutputDrawerFields{Offer: 71, StreamInstance: 4, Follow: 1, ReplaceRows: 1, AnchorID: 0, ScrollSequence: math.MaxUint32, Rows: []generated.OutputDrawerRow{{ID: 1}, {ID: 2}, {ID: 3}}}
	drawer, err := (outputState{}).prepare(current, 2)
	if err != nil {
		t.Fatal(err)
	}
	sends := 0
	f := &frontend{scene: scene{output: drawer}, send: func(packet []byte) bool {
		sends++
		want := protocol.EncodeOutputViewport(current.Offer, current.StreamInstance, protocol.OutputScrolledAway, 1, 1)
		if !bytes.Equal(packet, want) {
			t.Fatalf("wrapped hold sent %x, want %x", packet, want)
		}
		return false
	}}
	f.outputAction(drawer.target(), protocol.OutputScrolledAway, 1)
	if f.scene.output.anchor != 0 || sends != 1 {
		t.Fatal("failed send moved the viewport")
	}
	if seq, _ := f.scene.output.follow.NextHold(); seq != 1 {
		t.Fatalf("failed send advanced the sequence to %d", seq)
	}
	current.Offer++
	f.scene.output, err = f.scene.output.prepare(current, 2)
	if err != nil {
		t.Fatal(err)
	}
	f.outputAction(drawer.target(), protocol.OutputScrolledAway, 1)
	if f.scene.output.anchor != 0 || sends != 1 {
		t.Fatal("old offer acted on its replacement")
	}
}

func TestOutputReplacementIgnoresOldHoldRepliesAndControls(t *testing.T) {
	const fit = 2
	initial := generated.GuiOutputDrawerFields{
		Offer: 71, StreamInstance: 4, Follow: 1, ReplaceRows: 1,
		Rows: []generated.OutputDrawerRow{{ID: 1}, {ID: 2}, {ID: 3}, {ID: 4}},
	}
	for _, replacement := range []struct {
		name       string
		target     outputTarget
		closeFirst bool
	}{
		{"new offer", outputTarget{72, 4}, false},
		{"new stream", outputTarget{71, 5}, false},
		{"close and reopen", outputTarget{72, 4}, true},
	} {
		t.Run(replacement.name, func(t *testing.T) {
			drawer, err := (outputState{}).prepare(initial, fit)
			if err != nil {
				t.Fatal(err)
			}
			_, drawer.follow = drawer.follow.NextHold()
			drawer.anchor = 1
			old := drawer.target()
			reply := initial
			reply.ReplaceRows, reply.Rows, reply.ScrollSequence, reply.ResumeGeneration = 0, nil, 1, 1
			sends := 0
			f := &frontend{scene: scene{output: drawer}, send: func([]byte) bool { sends++; return true }}
			apply := func(update generated.GuiOutputDrawerFields) {
				t.Helper()
				f.scene.output, err = f.scene.output.prepare(update, fit)
				if err != nil {
					t.Fatal(err)
				}
			}
			if replacement.closeFirst {
				apply(generated.GuiOutputDrawerFields{})
				apply(reply)
				if f.scene.output.Offer != 0 || len(f.scene.output.Rows) != 0 {
					t.Fatal("late reply resurrected closed output")
				}
				f.outputAction(old, protocol.OutputLatest, 0)
			}
			next := initial
			next.Offer, next.StreamInstance = replacement.target.offer, replacement.target.stream
			next.Follow, next.AnchorID = 0, 2
			apply(next)
			f.outputAction(old, protocol.OutputLatest, 0)
			f.outputAction(old, protocol.OutputScrolledAway, 1)
			apply(reply)
			if got := f.scene.output.visible(fit)[0].ID; got != 2 || sends != 0 || f.scene.output.target() != replacement.target {
				t.Fatalf("old reply or control moved replacement: top %d, sends %d, target %v", got, sends, f.scene.output.target())
			}
			next.Follow, next.AnchorID, next.ResumeGeneration, next.ReplaceRows, next.Rows = 1, 0, 1, 0, nil
			apply(next)
			if got := f.scene.output.visible(fit)[0].ID; got != 3 {
				t.Fatalf("old hold blocked matching resume: top %d, want 3", got)
			}
		})
	}
}

func TestOutputFilterKeepsTheRetainedVisibleAnchor(t *testing.T) {
	const fit = 2
	update := generated.GuiOutputDrawerFields{Offer: 1, StreamInstance: 2, ReplaceRows: 1, AnchorID: 100, Rows: []generated.OutputDrawerRow{{ID: 80}, {ID: 90}}}
	drawer, err := (outputState{}).prepare(update, fit)
	if err != nil {
		t.Fatal(err)
	}
	if got := drawer.visible(fit)[0].ID; got != 90 {
		t.Fatalf("filtered top row = %d, want 90", got)
	}
	update.ReplaceRows, update.FirstRetainedID = 0, 80
	update.Rows = []generated.OutputDrawerRow{{ID: 101}}
	drawer, err = drawer.prepare(update, fit)
	if err != nil {
		t.Fatal(err)
	}
	if got := drawer.visible(fit)[0].ID; got != 90 {
		t.Fatalf("append moved held row to %d, want 90", got)
	}
}

func TestOutputHoldWithoutSpaceCanBeDisplayedAfterResize(t *testing.T) {
	update := generated.GuiOutputDrawerFields{Offer: 10, StreamInstance: 3, ReplaceRows: 1, Follow: 1, Rows: []generated.OutputDrawerRow{{ID: 1}, {ID: 2}}}
	drawer, err := (outputState{}).prepare(update, 0)
	if err != nil {
		t.Fatal(err)
	}
	update.Follow, update.AnchorID = 0, 1
	drawer, err = drawer.prepare(update, 0)
	if err != nil {
		t.Fatal(err)
	}
	if len(drawer.visible(0)) != 0 {
		t.Fatal("zero-height drawer displayed a row")
	}
	if got := drawer.visible(1)[0].ID; got != 1 {
		t.Fatalf("resized held row = %d, want 1", got)
	}
}

func TestOutputResizePreservesOnlyPreviouslyVisibleSelection(t *testing.T) {
	update := generated.GuiOutputDrawerFields{
		Offer: 1, StreamInstance: 2, ReplaceRows: 1, Follow: 1, SelectedID: 89,
		Rows: []generated.OutputDrawerRow{{ID: 5}, {ID: 11}, {ID: 14}, {ID: 20}, {ID: 24}, {ID: 31}, {ID: 89}},
	}
	drawer, err := (outputState{}).prepare(update, 4)
	if err != nil {
		t.Fatal(err)
	}
	drawer.visible(4)
	update.ReplaceRows, update.Follow, update.SelectedID, update.AnchorID, update.Rows = 0, 0, 31, 31, nil
	drawer, err = drawer.prepare(update, 4)
	if err != nil {
		t.Fatal(err)
	}
	if got := drawer.visible(4)[0].ID; got != 20 {
		t.Fatalf("selection within viewport moved top to %d, want 20", got)
	}

	t.Run("visible selection", func(t *testing.T) {
		next := drawer
		rows := next.visible(2)
		if rows[0].ID != 24 || rows[1].ID != 31 {
			t.Fatalf("resize lost visible selection: %v", rows)
		}
	})
	t.Run("offscreen selection", func(t *testing.T) {
		next := drawer
		next.anchor = 11
		next.visible(4)
		rows := next.visible(2)
		if rows[0].ID != 11 || rows[1].ID != 14 {
			t.Fatalf("resize snapped held viewport toward offscreen selection: %v", rows)
		}
	})
	t.Run("temporarily hidden", func(t *testing.T) {
		next := drawer
		next.visible(0)
		rows := next.visible(2)
		if rows[0].ID != 24 || rows[1].ID != 31 {
			t.Fatalf("redisplay lost previously visible selection: %v", rows)
		}
	})
}

func TestOutputEmptyFilterRestoresCommittedAnchorAndObservation(t *testing.T) {
	for _, restoredAnchor := range []uint32{10, 90} {
		update := generated.GuiOutputDrawerFields{
			Offer: 1, StreamInstance: 2, ReplaceRows: 1, SelectedID: 90, AnchorID: 90,
			ResumeGeneration: 7, Rows: []generated.OutputDrawerRow{{ID: 10}, {ID: 80}, {ID: 90}},
		}
		drawer, err := (outputState{}).prepare(update, 2)
		if err != nil {
			t.Fatal(err)
		}
		var sent [][]byte
		f := &frontend{
			scene: scene{output: drawer},
			send:  func(packet []byte) bool { sent = append(sent, packet); return true },
		}
		drawerPtr := &f.scene.output
		target := drawer.target()
		f.observeOutput(target, drawerPtr.visible(2)[0].ID, update.ResumeGeneration)

		empty := update
		empty.Query, empty.SelectedID, empty.AnchorID, empty.Rows = "no matches", 0, 0, nil
		*drawerPtr, err = drawerPtr.prepare(empty, 0)
		if err != nil {
			t.Fatal(err)
		}
		// The filtered store can become empty while the drawer is not mounted.
		update.AnchorID, update.SelectedID = restoredAnchor, restoredAnchor
		*drawerPtr, err = drawerPtr.prepare(update, 0)
		if err != nil {
			t.Fatal(err)
		}
		got := drawerPtr.visible(2)[0].ID
		if got != restoredAnchor {
			t.Fatalf("reset filters restored row %d, want committed anchor %d", got, restoredAnchor)
		}
		f.observeOutput(target, got, update.ResumeGeneration)
		want := protocol.EncodeOutputViewport(target.offer, target.stream, protocol.OutputObserveViewport, got, update.ResumeGeneration)
		if len(sent) != 2 || !bytes.Equal(sent[1], want) {
			t.Fatalf("reset to %d did not report its viewport: %x", restoredAnchor, sent)
		}
	}
}

func TestOutputHeightReservesOnlyRenderableDrawerAndHonorsPreference(t *testing.T) {
	for _, tc := range []struct {
		available int
		percent   uint8
		height    int
		fit       int
	}{
		{138, 60, 0, 0},
		{140, 10, 84, 1},
		{600, 30, 180, 4},
		{600, 60, 360, 10},
	} {
		f := frontend{height: tc.available + modelineHeight + minibufferHeight}
		f.scene.output = outputState{GuiOutputDrawerFields: generated.GuiOutputDrawerFields{Offer: 1, HeightPercent: tc.percent}}
		if height, fit := f.outputHeight(), f.outputFit(); height != tc.height || fit != tc.fit {
			t.Fatalf("available %d at %d%%: height %d, fit %d; want %d, %d", tc.available, tc.percent, height, fit, tc.height, tc.fit)
		}
		if tc.fit == 0 && f.nativeFooterHeight() != modelineHeight {
			t.Fatalf("hidden drawer still reserved footer height %d", f.nativeFooterHeight())
		}
	}
}

func TestOutputFilterActionsUseTheDisplayedOfferAndStream(t *testing.T) {
	update := generated.GuiOutputDrawerFields{Offer: 1, StreamInstance: 2, ReplaceRows: 1}
	drawer, err := (outputState{}).prepare(update, 2)
	if err != nil {
		t.Fatal(err)
	}
	var sent [][]byte
	f := &frontend{
		scene: scene{output: drawer},
		send:  func(packet []byte) bool { sent = append(sent, packet); return true },
	}
	actions := []protocol.OutputDrawerAction{
		protocol.OutputOpenQuery, protocol.OutputOpenLevels, protocol.OutputOpenSubsystems, protocol.OutputResetFilters,
	}
	target := drawer.target()
	for _, action := range actions {
		f.outputAction(target, action, 0)
	}
	if len(sent) != len(actions) {
		t.Fatalf("filter actions sent %x", sent)
	}
	for i, action := range actions {
		want := protocol.EncodeGUIOutputDrawerAction(target.offer, target.stream, action, 0, "")
		if !bytes.Equal(sent[i], want) {
			t.Fatalf("filter action %d sent %x, want %x", action, sent[i], want)
		}
	}
	for _, replacement := range []outputTarget{{target.offer + 1, target.stream}, {target.offer, target.stream + 1}} {
		update.Offer, update.StreamInstance = replacement.offer, replacement.stream
		f.scene.output, err = f.scene.output.prepare(update, 2)
		if err != nil {
			t.Fatal(err)
		}
		for _, action := range actions {
			f.outputAction(target, action, 0)
		}
		if len(sent) != len(actions) {
			t.Fatalf("stale filter actions reached replacement %v: %x", replacement, sent)
		}
	}
}
