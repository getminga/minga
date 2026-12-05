package review

import (
	"testing"

	"github.com/getminga/minga/go/internal/frame"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

func reviewCandidate(keyframe bool, updates ...generated.GuiTaskReviewFields) *frame.Candidate {
	c := &frame.Candidate{Keyframe: keyframe, Snapshot: frame.Snapshot{Windows: map[uint16]protocol.WindowContent{7: {ID: 7}}}}
	for _, update := range updates {
		c.Commands = append(c.Commands, protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{Opcode: generated.OPGuiTaskReview, TaskReview: update}})
	}
	return c
}

func initialReview(t *testing.T) map[uint16]State {
	t.Helper()
	p, err := Prepare(nil, reviewCandidate(true, generated.GuiTaskReviewFields{
		WindowID: 7, Generation: 10, Offer: 20, SelectedLine: 2, ReplaceNodes: 1,
		Nodes: []generated.TaskReviewNode{
			{ID: "file", Kind: generated.TaskReviewNodeKindFile, Line: 1, Flags: protocol.TaskReviewExpandable},
			{ID: "change", ParentID: "file", Kind: generated.TaskReviewNodeKindChange, Line: 2},
			{ID: "empty", Kind: generated.TaskReviewNodeKindEmptyAction, Line: 3},
			{ID: "header", Kind: generated.TaskReviewNodeKindHeader, Line: 0xfffffff0},
		},
	}))
	if err != nil {
		t.Fatal(err)
	}
	return p.Commit()
}

func TestPrepareReviewRejectsInvalidSparseUpdatesWithoutMutation(t *testing.T) {
	for _, tc := range []struct {
		name   string
		modify func(*generated.GuiTaskReviewFields)
	}{
		{"wrong generation", func(w *generated.GuiTaskReviewFields) { w.Generation++ }},
		{"missing window", func(w *generated.GuiTaskReviewFields) { w.WindowID++ }},
		{"unmoved line collision", func(w *generated.GuiTaskReviewFields) { w.Nodes = []generated.TaskReviewNode{{ID: "file", Line: 2}} }},
		{"missing parent", func(w *generated.GuiTaskReviewFields) {
			w.Nodes = []generated.TaskReviewNode{{ID: "file", Line: 1, ParentID: "missing"}}
		}},
		{"moved selection absent", func(w *generated.GuiTaskReviewFields) { w.Nodes = []generated.TaskReviewNode{{ID: "change", Line: 4}} }},
		{"nonexpandable closed group", func(w *generated.GuiTaskReviewFields) { w.ClosedGroups = []generated.TaskReviewFold{{Line: 2}} }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			previous := initialReview(t)
			update := generated.GuiTaskReviewFields{WindowID: 7, Generation: 10, Offer: 21, SelectedLine: 2}
			tc.modify(&update)
			if _, err := Prepare(previous, reviewCandidate(false, update)); err == nil {
				t.Fatal("invalid update admitted")
			}
			got := previous[7]
			if got.Target.Offer != 20 || got.ByLine[1].ID != "file" || got.ByLine[2].ID != "change" || got.ByLine[3].ID != "empty" {
				t.Fatalf("rejected update changed installed document: %+v", got)
			}
		})
	}
}

func TestPrepareReviewSwapsLogicalLinesOnlyAtCommit(t *testing.T) {
	previous := initialReview(t)
	update := generated.GuiTaskReviewFields{WindowID: 7, Generation: 10, Offer: 21, SelectedLine: 1, ClosedGroups: []generated.TaskReviewFold{{Line: 2}}, Nodes: []generated.TaskReviewNode{
		{ID: "change", ParentID: "file", Kind: generated.TaskReviewNodeKindChange, Line: 1},
		{ID: "file", Kind: generated.TaskReviewNodeKindFile, Line: 2, Flags: protocol.TaskReviewExpandable},
		{ID: "empty", Kind: generated.TaskReviewNodeKindSpace, Line: 3},
	}}
	plan, err := Prepare(previous, reviewCandidate(false, update))
	if err != nil {
		t.Fatal(err)
	}
	if previous[7].ByLine[1].ID != "file" || previous[7].EmptyActions != 1 {
		t.Fatal("nodes changed before commit")
	}
	state := plan.Commit()[7]
	if state.Target.Offer != 21 || state.SelectedFile() != "file" || state.ByLine[1].ID != "change" || !state.Closed[2] || state.EmptyActions != 0 || state.Pinned[0xfffffff0].ID != "header" {
		t.Fatalf("wrong resident patch result: %+v", state)
	}
	// The next move must remove the file's current line, not its original line.
	update.Nodes = []generated.TaskReviewNode{{ID: "file", Kind: generated.TaskReviewNodeKindFile, Line: 4, Flags: protocol.TaskReviewExpandable}}
	update.ClosedGroups = []generated.TaskReviewFold{{Line: 4}}
	plan, err = Prepare(map[uint16]State{7: state}, reviewCandidate(false, update))
	if err != nil {
		t.Fatal(err)
	}
	moved := plan.Commit()[7]
	if _, exists := moved.ByLine[2]; exists || moved.ByLine[4].ID != "file" || moved.ByLine[1].ID != "change" {
		t.Fatal("a second move removed the wrong logical line")
	}
}

func TestReviewKeyframeCannotExtendPreviousGenerationAndHideDropsNodes(t *testing.T) {
	previous := initialReview(t)
	update := generated.GuiTaskReviewFields{WindowID: 7, Generation: 10, Offer: 21, SelectedLine: 2}
	if _, err := Prepare(previous, reviewCandidate(true, update)); err == nil {
		t.Fatal("keyframe borrowed nodes from previous frame")
	}
	if _, err := Prepare(previous, reviewCandidate(false, update, update)); err == nil {
		t.Fatal("duplicate mounted update admitted")
	}
	plan, err := Prepare(previous, reviewCandidate(false, generated.GuiTaskReviewFields{SelectedLine: protocol.TaskReviewNoSelection}))
	if err != nil || len(plan.Commit()) != 0 {
		t.Fatalf("hide did not clear document: %v", err)
	}
}
