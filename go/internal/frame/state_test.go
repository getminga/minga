package frame_test

import (
	"bytes"
	"testing"

	"github.com/getminga/minga/go/internal/frame"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

func TestPreparedSceneCanBeRejectedBeforeClientPublication(t *testing.T) {
	var state frame.State
	theme := protocol.Theme{Colors: map[byte]uint32{}}
	for slot := range frame.RequiredThemeSlots() {
		theme.Colors[slot] = uint32(slot)
	}
	prepare := func(gen, seq, base uint32, text string, signWidth byte) *frame.Candidate {
		t.Helper()
		state.Push(protocol.Command{Kind: protocol.CommandBeginFrame, Generation: gen, FrameSeq: seq, BaseFrameSeq: base})
		if base == 0 {
			state.Push(protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{Opcode: generated.OPGuiTheme, Theme: theme}})
		}
		state.Push(protocol.Command{Kind: protocol.CommandWindowContent, Window: protocol.WindowContent{
			ID: 1, Rows: []protocol.WindowRow{{ID: uint64(seq), Text: text}},
		}})
		state.Push(protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
			Opcode: generated.OPGuiGutter, WindowGutter: protocol.Gutter{WindowID: 1, SignColWidth: signWidth},
		}})
		result := state.Push(protocol.Command{Kind: protocol.CommandCommitFrame, FrameSeq: seq})
		if result.Candidate == nil {
			t.Fatalf("frame envelope rejected: %+v", result)
		}
		prepared := state.Prepare(result.Candidate)
		if prepared.Candidate == nil || prepared.Status != nil {
			t.Fatalf("preparation must return a candidate without an acknowledgement: %+v", prepared)
		}
		return prepared.Candidate
	}
	assertScene := func(scene frame.Snapshot, text string, signWidth byte, id uint64) {
		t.Helper()
		rows, indices := scene.Rows[1].VisibleRows(0, 1)
		if len(rows) != 1 || rows[0].Text != text || rows[0].ID != id || indices[0] != 0 || scene.Gutters[1].SignColWidth != signWidth {
			t.Fatalf("unexpected rows, indices, or gutter: %+v %v %+v", rows, indices, scene.Gutters[1])
		}
	}
	baseline := prepare(1, 1, 0, "last good", 1)
	state.Commit(baseline)
	candidate := prepare(1, 2, 1, "invalid chrome", 2)
	assertScene(candidate.Snapshot, "invalid chrome", 2, 2)
	assertScene(state.Current(), "last good", 1, 1)
	result := state.Reject(candidate, frame.Rejection{Reason: protocol.RejectDecodeFailure, Description: "invalid client chrome"})
	want := protocol.EncodeFrameRejected(1, 2, 1, protocol.RejectDecodeFailure, protocol.DispositionRetryable)
	if !bytes.Equal(result.Status, want) {
		t.Fatalf("rejected status = %x, want %x", result.Status, want)
	}
	assertScene(state.Current(), "last good", 1, 1)

	replacement := prepare(2, 3, 0, "recovered", 3)
	if ack := state.Commit(replacement); !bytes.Equal(ack, protocol.EncodeFrameApplied(2, 3)) {
		t.Fatalf("replacement ack = %x", ack)
	}
	assertScene(state.Current(), "recovered", 3, 3)
	assertScene(baseline.Snapshot, "last good", 1, 1)
}

func TestLocalEditorRecoveryRequiresMatchingCommittedReplacement(t *testing.T) {
	var state frame.State
	theme := protocol.Theme{Colors: map[byte]uint32{}}
	for slot := range frame.RequiredThemeSlots() {
		theme.Colors[slot] = uint32(slot)
	}
	prepare := func(gen, seq uint32) *frame.Candidate {
		t.Helper()
		state.Push(protocol.Command{Kind: protocol.CommandBeginFrame, Generation: gen, FrameSeq: seq})
		state.Push(protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{Opcode: generated.OPGuiTheme, Theme: theme}})
		return state.Prepare(state.Push(protocol.Command{Kind: protocol.CommandCommitFrame, FrameSeq: seq}).Candidate).Candidate
	}
	control := func(token uint64, waiting bool, gen, seq uint32) {
		state.Push(protocol.Command{Kind: protocol.CommandLocalEditorRecovery, LocalRecovery: protocol.LocalEditorRecovery{
			Token: token, Waiting: waiting, Generation: gen, Sequence: seq,
		}})
	}
	state.Commit(prepare(1, 1))
	control(10, true, 0, 0)
	if !state.WaitingForEditor() || state.Sequence() != 1 {
		t.Fatal("waiting changed the committed scene")
	}
	candidate := prepare(2, 2)
	control(10, false, 2, 2)
	if !state.WaitingForEditor() {
		t.Fatal("resume before commit")
	}
	state.Reject(candidate, frame.Rejection{Reason: protocol.RejectDecodeFailure})
	control(11, true, 0, 0)
	state.Commit(prepare(3, 3))
	control(10, false, 3, 3)
	control(11, false, 2, 2)
	if !state.WaitingForEditor() {
		t.Fatal("stale token or frame resumed")
	}
	control(11, false, 3, 3)
	if state.WaitingForEditor() {
		t.Fatal("exact replacement resume did not restore input")
	}
	control(10, true, 0, 0)
	if state.WaitingForEditor() {
		t.Fatal("obsolete waiting control")
	}
}

func TestLocalRecoveryCanFenceBeforeAnyFrameCommits(t *testing.T) {
	var state frame.State
	wait := protocol.Command{Kind: protocol.CommandLocalEditorRecovery, LocalRecovery: protocol.LocalEditorRecovery{Token: 1, Waiting: true}}
	if result := state.Push(wait); !result.Immediate || !state.WaitingForEditor() {
		t.Fatal("waiting must fence even if the offered first frame was rejected")
	}
	theme := protocol.Theme{Colors: map[byte]uint32{}}
	for slot := range frame.RequiredThemeSlots() {
		theme.Colors[slot] = uint32(slot)
	}
	state.Push(protocol.Command{Kind: protocol.CommandBeginFrame, Generation: 2, FrameSeq: 2})
	state.Push(protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{Opcode: generated.OPGuiTheme, Theme: theme}})
	candidate := state.Prepare(state.Push(protocol.Command{Kind: protocol.CommandCommitFrame, FrameSeq: 2}).Candidate).Candidate
	state.Commit(candidate)
	if !state.WaitingForEditor() {
		t.Fatal("commit alone opened input")
	}
	state.Push(protocol.Command{Kind: protocol.CommandLocalEditorRecovery, LocalRecovery: protocol.LocalEditorRecovery{Token: 1, Generation: 2, Sequence: 2}})
	if state.WaitingForEditor() {
		t.Fatal("matching replacement resume did not open input")
	}
}
