package main

import (
	"bytes"
	"testing"

	"github.com/getminga/minga/go/internal/frame"
	"github.com/getminga/minga/go/internal/frame/frametest"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

func TestReviewProjectsCommittedVisibleRanksAndAnchor(t *testing.T) {
	shape := []frametest.ShapeRow{frametest.N(), frametest.F(1), frametest.H(), frametest.N(), frametest.N()}
	window := protocol.WindowContent{
		ID: 7, ContentEpoch: 3, Rows: frametest.ShapeRows(1, shape...), ResidentRows: true,
		GeometrySet: true, Geometry: protocol.PaneGeometry{TotalLines: 5, TotalVisualRows: 5, ViewportRows: 3, ContentRect: protocol.Rect{Width: 30, Height: 3}},
		ScrollSet: true, Scroll: protocol.ScrollPresentation{WindowID: 7, ContentEpoch: 3, LayoutGeneration: 1, AnchorTop: 1, VisibleStartLine: 1, OverscanEndLine: 5},
		HiddenRowsSet: true, HiddenRows: frametest.HiddenRanges(shape),
	}
	nodes := []generated.TaskReviewNode{
		{ID: "header", Kind: generated.TaskReviewNodeKindHeader, Line: 0xfffffff0},
		{ID: "file", Kind: generated.TaskReviewNodeKindFile, Line: 1, Flags: protocol.TaskReviewExpandable},
		{ID: "hidden", Kind: generated.TaskReviewNodeKindChange, Line: 2, ParentID: "file"},
		// Line 3 is intentionally absent: its actual visual row must not be compacted.
		{ID: "next", Kind: generated.TaskReviewNodeKindFile, Line: 4},
	}
	colors := make(map[byte]uint32)
	for slot := range frame.RequiredThemeSlots() {
		colors[slot] = uint32(slot)
	}
	var frames frame.State
	frames.Push(protocol.Command{Kind: protocol.CommandBeginFrame, Generation: 1, FrameSeq: 1})
	frames.Push(protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{Opcode: generated.OPGuiTheme, Theme: protocol.Theme{Colors: colors}}})
	frames.Push(protocol.Command{Kind: protocol.CommandWindowContent, Window: window})
	frames.Push(protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{Opcode: generated.OPGuiTaskReview, TaskReview: generated.GuiTaskReviewFields{
		WindowID: 7, Generation: 99, Offer: 100, SelectedLine: 2, ReplaceNodes: 1, Nodes: nodes, ClosedGroups: []generated.TaskReviewFold{{Line: 1}},
	}}})
	candidate := frames.Push(protocol.Command{Kind: protocol.CommandCommitFrame, FrameSeq: 1}).Candidate
	if candidate == nil {
		t.Fatal("missing frame candidate")
	}
	if result := frames.Prepare(candidate); result.Candidate == nil {
		t.Fatalf("resident frame failed: %+v", result)
	}
	states, err := prepareReviews(nil, candidate)
	if err != nil {
		t.Fatal(err)
	}
	rows := candidate.Snapshot.Rows[7]
	body := reviewBodyRows(states[7], candidate.Snapshot.Windows[7], rows, 3)
	if len(body) != 2 || body[0].node.ID != "file" || body[0].offset != 0 || body[0].index != 1 || body[1].node.ID != "next" || body[1].offset != 2 || body[1].index != 4 {
		t.Fatalf("closed fold or missing semantic row shifted committed viewport: %+v", body)
	}
	if len(reviewBodyRows(states[7], candidate.Snapshot.Windows[7], rows, 2)) != 1 {
		t.Fatal("pane painted a semantic row outside native capacity")
	}
}

func TestReviewPaintBindsExactFieldAndDecisionOffer(t *testing.T) {
	paint := reviewPaint{target: reviewTarget{Window: 7, Generation: 9, Offer: 41}, single: true, bulk: true}
	hit := reviewHit{line: 8, field: 3, action: protocol.TaskReviewSelect}
	want := protocol.EncodeTaskReviewField(7, 9, 41, 8, 3)
	if got := paint.fieldPacket(hit); !bytes.Equal(got, want) {
		t.Fatalf("field intent = %x, want %x", got, want)
	}
	old := paint
	paint.target.Offer++
	if got := old.decision(protocol.TaskReviewReject); !bytes.Equal(got, protocol.EncodeTaskReviewDecision(7, 9, 41, protocol.TaskReviewReject)) {
		t.Fatalf("decision retargeted after replacement: %x", got)
	}
	paint.single = false
	if got := paint.decision(protocol.TaskReviewKeep); got != nil {
		t.Fatalf("offscreen selection allowed decision: %x", got)
	}
	if got := paint.fieldPacket(reviewHit{line: 0xfffffff1, action: protocol.TaskReviewSelectedCommand}); got != nil {
		t.Fatalf("offscreen selection allowed toolbar decision: %x", got)
	}
	if got := paint.fieldPacket(hit); !bytes.Equal(got, protocol.EncodeTaskReviewField(7, 9, 0, 8, 3)) {
		t.Fatalf("selecting visible row retained hidden offer: %x", got)
	}
	if got := paint.decision(protocol.TaskReviewKeepAll); !bytes.Equal(got, protocol.EncodeTaskReviewDecision(7, 9, 42, protocol.TaskReviewKeepAll)) {
		t.Fatalf("visible bulk offer lost: %x", got)
	}
	paint.bulk = false
	if got := paint.decision(protocol.TaskReviewKeepAll); got != nil {
		t.Fatalf("clipped bulk command authorized decision: %x", got)
	}
}

func TestReviewNarrowToolbarKeepsCloseAndSemanticOrder(t *testing.T) {
	primary := generated.TaskReviewNode{Kind: generated.TaskReviewNodeKindActions, Line: 0xfffffff1}
	secondary := generated.TaskReviewNode{Kind: generated.TaskReviewNodeKindActions, Line: 0xfffffff2}
	shortcuts := [][]string{
		{"y", "n", "=", "Y", "]h", "↩", "q"},
		{"[h", "Tab", ":Minga review"},
	}
	var pairs []reviewActionPair
	for i, node := range []*generated.TaskReviewNode{&primary, &secondary} {
		for _, key := range shortcuts[i] {
			node.Fields = append(node.Fields,
				generated.TaskReviewField{Role: generated.TaskReviewFieldRoleKey, Text: key, Action: protocol.TaskReviewCommand},
				generated.TaskReviewField{Role: generated.TaskReviewFieldRoleAction, Text: " label", Action: protocol.TaskReviewCommand})
		}
		for i := 0; i < len(node.Fields); i += 2 {
			pairs = append(pairs, reviewActionPair{node: *node, key: i, label: i + 1, width: 30})
		}
	}
	for _, tc := range []struct {
		room int
		want []int
	}{
		{29, nil},
		{30, []int{6}},
		{65, []int{0, 6}},
		{135, []int{0, 1, 2, 6}},
		{170, []int{0, 1, 2, 3, 6}},
		{345, []int{0, 1, 2, 3, 4, 5, 6, 7, 8, 9}},
	} {
		got := visibleReviewActions(append([]reviewActionPair(nil), pairs...), tc.room, 5)
		if len(got) != len(tc.want) {
			t.Fatalf("room %d: %d visible pairs, want %d", tc.room, len(got), len(tc.want))
		}
		for i, index := range tc.want {
			want := pairs[index]
			pair := got[i]
			if pair.node.Line != want.node.Line || pair.key != want.key || pair.label != want.label {
				t.Fatalf("room %d: pair %d has fields %d:%d/%d, want %d:%d/%d",
					tc.room, i, pair.node.Line, pair.key, pair.label, want.node.Line, want.key, want.label)
			}
		}
	}
}

func TestReviewSelectionHitDoesNotWitnessClippedOrDecorativeChange(t *testing.T) {
	node := generated.TaskReviewNode{Kind: generated.TaskReviewNodeKindChange, Line: 8, Fields: []generated.TaskReviewField{
		{Role: generated.TaskReviewFieldRoleConnector, Text: "  › ", Action: protocol.TaskReviewSelect},
		{Role: generated.TaskReviewFieldRolePosition, Text: "L23:1 ", Action: protocol.TaskReviewSelect},
		{Role: generated.TaskReviewFieldRoleCurrent, Text: "added 3 lines", Action: protocol.TaskReviewSelect},
	}}
	for _, tc := range []struct {
		name                       string
		index, width, height, room int
		selected                   uint32
		decision                   bool
	}{
		{"complete connector", 0, 32, 18, 32, 8, false},
		{"clipped connector", 0, 32, 18, 16, 8, false},
		{"clipped location", 1, 48, 18, 24, 8, false},
		{"clipped description", 2, 80, 18, 32, 8, false},
		{"vertically clipped description", 2, 80, 30, 80, 8, false},
		{"different selection", 1, 48, 18, 48, 9, false},
		{"complete location", 1, 48, 18, 48, 8, true},
		{"complete description", 2, 80, 18, 80, 8, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			paint := reviewPaint{target: reviewTarget{Window: 7, Generation: 9, Offer: 41}, selected: tc.selected}
			paint.recordField(node, tc.index, node.Fields[tc.index].Text, 8, 24, tc.width, tc.height, tc.room, 24, 8, false)
			if len(paint.hits) != 1 {
				t.Fatal("meaningful decision gating removed visible pointer selection")
			}
			hit := paint.hits[0]
			if hit.x != 8 || hit.y != 24 || hit.width != min(tc.width, tc.room) || hit.height != 24 {
				t.Fatalf("pointer region no longer matches visible field: %+v", hit)
			}
			offer := uint64(0)
			if tc.decision {
				offer = 41
			}
			if got, want := paint.fieldPacket(hit), protocol.EncodeTaskReviewField(7, 9, offer, 8, uint16(tc.index)); !bytes.Equal(got, want) {
				t.Fatalf("selection packet = %x, want %x", got, want)
			}
			if got := paint.decision(protocol.TaskReviewKeep); (got != nil) != tc.decision {
				t.Fatalf("Keep decision = %x, witnessed = %t", got, tc.decision)
			}
			if got := paint.fieldPacket(reviewHit{line: 0xfffffff1, action: protocol.TaskReviewSelectedCommand}); (got != nil) != tc.decision {
				t.Fatalf("toolbar decision = %x, witnessed = %t", got, tc.decision)
			}
		})
	}
}

func TestReviewDecisionKeyConsumesRepeatAndUndrawnOffer(t *testing.T) {
	var sent [][]byte
	f := frontend{send: func(packet []byte) bool { sent = append(sent, packet); return true }}
	f.scene.reviews = map[uint16]reviewState{7: {Target: reviewTarget{Window: 7, Generation: 9, Offer: 10}}}
	f.scene.chrome = map[byte]protocol.ChromePayload{generated.OPGuiFocusOwner: {FocusOwner: generated.GuiFocusOwnerFields{WindowID: 2, Surface: 14}}}
	if f.reviewKey('y', 0, false) {
		t.Fatal("Review swallowed a Tasks key")
	}
	f.scene.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{WindowID: 7}}
	if !f.reviewKey('y', 0, true) || len(sent) != 0 {
		t.Fatal("held Tasks key could decide in freshly mounted Review")
	}
	f.scene.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{WindowID: 7}}
	if !f.reviewKey('n', 0, false) || len(sent) != 0 {
		t.Fatal("undrawn offer forwarded unbound decision")
	}
}

func TestReviewEmptyLetsNewTaskLeaderThrough(t *testing.T) {
	var sent [][]byte
	f := frontend{send: func(packet []byte) bool { sent = append(sent, packet); return true }}
	f.scene.reviews = map[uint16]reviewState{7: {Target: reviewTarget{Window: 7, Generation: 9, Offer: 10}, EmptyActions: 2}}
	f.scene.chrome = map[byte]protocol.ChromePayload{generated.OPGuiFocusOwner: {FocusOwner: generated.GuiFocusOwnerFields{WindowID: 7}}}
	if f.reviewKey('n', 0, false) || len(sent) != 0 {
		t.Fatal("empty Review swallowed a global leader continuation")
	}
}

func TestReviewFitExcludesStationaryChromeAndFloorsOnlyOnce(t *testing.T) {
	target := reviewTarget{Window: 7, Generation: 9, Offer: 10}
	if got := measureReview(target, 266, 121, 8, 24, 2); got != (reviewFit{window: 7, generation: 9, cols: 31, rows: 3}) {
		t.Fatalf("fit = %+v", got)
	}
	if got := measureReview(target, 15, 47, 8, 24, 2); got.cols != 0 || got.rows != 0 {
		t.Fatalf("short pane invented body cells: %+v", got)
	}
}

func TestReviewTitleClearsObsoleteSource(t *testing.T) {
	s := scene{Snapshot: frame.Snapshot{Windows: map[uint16]protocol.WindowContent{2: {
		ReviewSource: generated.PaneReviewSource{Ordinal: 1, Total: 2, Path: "/project/lib/usage.ex"},
		FileIdentity: generated.PaneFileIdentity{Basename: "usage.ex", Directory: "lib"},
	}}}}
	state := reviewState{Selected: 2}
	if got := reviewTitle(s, state); got != "usage.ex review · lib" {
		t.Fatalf("title = %q", got)
	}
	state.Selected = protocol.TaskReviewNoSelection
	if got := reviewTitle(s, state); got != "Review" {
		t.Fatalf("unselected title retained source: %q", got)
	}
}

func TestReviewApertureClipsCommittedSplitAgainstCurrentRoot(t *testing.T) {
	rect := protocol.Rect{Col: 30, Row: 4, Width: 40, Height: 12}
	// GTK still allocates the old committed split. The new root only
	// exposes the rightmost 26 pixels and less than one Review row.
	aperture := visibleReviewAperture(rect, 8, 20, 320, 240, 266, 101)
	if aperture != (reviewAperture{26, 21}) {
		t.Fatalf("visible split = %+v", aperture)
	}
	fit := measureReview(reviewTarget{Window: 7, Generation: 9}, aperture.width, aperture.height, 8, 24, 2)
	if fit.rows != 0 {
		t.Fatalf("clipped body admitted %d rows", fit.rows)
	}
	if got := visibleReviewAperture(rect, 8, 20, 320, 240, 240, 80); got != (reviewAperture{}) {
		t.Fatalf("out-of-root split retained an aperture: %+v", got)
	}
	// Actual widget allocation can also be smaller than both committed
	// geometry and root.
	if got := visibleReviewAperture(rect, 8, 20, 130, 49, 800, 800); got != (reviewAperture{130, 49}) {
		t.Fatalf("allocation bounds ignored: %+v", got)
	}
}

func TestReviewDrawReceiptRequiresUncoveredCurrentAperture(t *testing.T) {
	target := reviewTarget{Window: 7, Generation: 9, Offer: 10}
	paint := reviewPaint{target: target, aperture: reviewAperture{320, 240}, single: true, bulk: true}
	if !paint.current(target, paint.aperture, false) || !paint.contains(319, 239) {
		t.Fatal("fully visible offer was not admitted")
	}
	for _, aperture := range []reviewAperture{{319, 240}, {320, 239}, {0, 0}} {
		if paint.current(target, aperture, false) {
			t.Fatalf("old draw authorized decision after root changed to %+v", aperture)
		}
	}
	if paint.contains(320, 239) || paint.contains(319, 240) {
		t.Fatal("pointer outside current draw aperture was admitted")
	}
	for opcode, payload := range map[byte]protocol.ChromePayload{
		generated.OPGuiPicker:     {Picker: protocol.Picker{Visible: true}},
		generated.OPGuiWhichKey:   {Which: protocol.WhichKey{Visible: true}},
		generated.OPGuiActMenu:    {ActMenu: generated.GuiActMenuFields{Visible: 1}},
		generated.OPGuiMinibuffer: {Mini: protocol.Minibuffer{Visible: true}},
		generated.OPGuiEmptyState: {EmptyState: protocol.EmptyState{Visible: true}},
	} {
		chrome := map[byte]protocol.ChromePayload{opcode: payload}
		if paint.current(target, paint.aperture, reviewModalVisible(chrome)) {
			t.Fatalf("transient %x did not invalidate an old offer", opcode)
		}
	}
}
