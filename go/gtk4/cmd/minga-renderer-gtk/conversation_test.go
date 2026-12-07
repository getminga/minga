package main

import (
	"bytes"
	"strings"
	"testing"

	"github.com/getminga/minga/go/internal/frame"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

func transcriptMessage(id uint32, text string) protocol.AgentChatMessage {
	return protocol.AgentChatMessage{ID: id, Kind: 2, Text: text}
}

func prepareTranscript(t *testing.T, state transcriptState, update protocol.AgentTranscript) transcriptState {
	t.Helper()
	next, err := state.prepare(update)
	if err != nil {
		t.Fatal(err)
	}
	return next
}

func TestConversationTranscriptAtomicTrimAndReplacement(t *testing.T) {
	state := prepareTranscript(t, transcriptState{}, protocol.AgentTranscript{Present: true, Epoch: 4, Messages: []protocol.AgentChatMessage{
		transcriptMessage(1, "trim"), transcriptMessage(2, "unchanged"), transcriptMessage(3, "old revision"), transcriptMessage(4, "drop tail"),
	}})
	state.commit()
	unaffected := state.message(1)
	next := prepareTranscript(t, state, protocol.AgentTranscript{Present: true, Mode: 1, Epoch: 4, TrimFront: 1, BaseCount: 2, Truncated: true, Messages: []protocol.AgentChatMessage{
		transcriptMessage(3, "new revision"), transcriptMessage(5, "append"),
	}})
	if next.message(1) != unaffected || next.message(2).Text != "new revision" || next.message(3).ID != 5 || next.message(0) != nil {
		t.Fatal("candidate did not preserve the prefix, replace the ID, and drop the evicted entries")
	}
	// A subsequent invalid command cannot alter the displayed state.
	if _, err := next.prepare(protocol.AgentTranscript{Present: true, Mode: 1, Epoch: 4, BaseCount: 100}); err == nil {
		t.Fatal("accepted a desynced base")
	}
	if state.first() != 0 || state.end() != 4 || state.message(2).Text != "old revision" || state.message(3).ID != 4 || state.data.truncated {
		t.Fatal("candidate mutated the committed conversation before admission")
	}
	next.commit()
	if next.first() != 1 || next.end() != 4 || next.message(1) != unaffected || next.message(3).ID != 5 || !next.data.truncated {
		t.Fatal("publishing the admitted delta lost the retained history")
	}
	if _, ok := next.data.changed[1]; ok {
		t.Fatal("unchanged native message would be invalidated")
	}
}

func TestConversationTranscriptFirstOccurrenceAndMultipleUpdates(t *testing.T) {
	state := prepareTranscript(t, transcriptState{}, protocol.AgentTranscript{Present: true, Epoch: 9, Messages: []protocol.AgentChatMessage{
		transcriptMessage(8, "first"), transcriptMessage(8, "second"), transcriptMessage(0, "anonymous"),
	}})
	next := prepareTranscript(t, state, protocol.AgentTranscript{Present: true, Mode: 1, Epoch: 9, BaseCount: 3, Messages: []protocol.AgentChatMessage{
		transcriptMessage(8, "revised"), transcriptMessage(0, "anonymous"),
	}})
	if next.message(0).Text != "revised" || next.message(1).Text != "second" || next.end() != 4 {
		t.Fatal("ID revision changed the wrong occurrence or conflated anonymous messages")
	}
	next = prepareTranscript(t, next, protocol.AgentTranscript{Present: true, Mode: 1, Epoch: 9, TrimFront: 1, BaseCount: 3, Messages: []protocol.AgentChatMessage{transcriptMessage(8, "revised second")}})
	next.commit()
	if next.message(1).Text != "revised second" || next.message(2).ID != 0 || next.message(3).ID != 0 {
		t.Fatal("later update did not select the next surviving occurrence")
	}
	if _, err := next.prepare(protocol.AgentTranscript{Present: true, Mode: 1, Epoch: 10, BaseCount: 3}); err == nil {
		t.Fatal("cross-conversation delta was admitted")
	}
	fresh := prepareTranscript(t, next, protocol.AgentTranscript{Present: true, Epoch: 10, Messages: []protocol.AgentChatMessage{transcriptMessage(8, "fresh conversation")}})
	fresh.commit()
	if fresh.first() != 0 || fresh.end() != 1 || fresh.message(0).Text != "fresh conversation" {
		t.Fatal("new epoch leaked previous resident history")
	}
}

func TestConversationActionsKeepExactDraftAndTurn(t *testing.T) {
	chat := protocol.AgentChat{Visible: true, Prompt: "draft", PromptPresentation: 17, DraftAttachmentOffer: 91}
	actions := conversationTurnActions(chat, 17)
	if len(actions) != 1 || actions[0].label != "Send" || !bytes.Equal(actions[0].packet, protocol.EncodeGUIAgentComposerSubmit(17, 91)) {
		t.Fatalf("send controls: %#v", actions)
	}
	if stale := conversationTurnActions(chat, 18); len(stale) != 0 {
		t.Fatal("send available against the wrong committed prompt generation")
	}
	chat.Status = 5 // approval wait is still an active turn
	chat.StopTarget = protocol.AgentStopTarget{SessionID: "session", RequestID: "request"}
	chat.QueueTarget = protocol.AgentQueueTarget{AgentStopTarget: chat.StopTarget, Sequence: 12}
	actions = conversationTurnActions(chat, 17)
	if len(actions) != 3 || !bytes.Equal(actions[0].packet, protocol.EncodeGUIAgentStopTurn(chat.StopTarget)) || !bytes.Equal(actions[1].packet, protocol.EncodeGUIAgentComposerQueue(17, 91, false, chat.QueueTarget)) || !bytes.Equal(actions[2].packet, protocol.EncodeGUIAgentComposerQueue(17, 91, true, chat.QueueTarget)) {
		t.Fatalf("active turn controls: %#v", actions)
	}
	if stale := conversationTurnActions(chat, 18); len(stale) != 1 || stale[0].label != "Stop" {
		t.Fatal("stale draft can queue or prevents stopping the exact active turn")
	}
	chat.Question = &protocol.QuestionCard{}
	actions = conversationTurnActions(chat, 17)
	if len(actions) != 4 || actions[0].label != "Stop" || actions[1].label != "Send" || actions[2].label != "Steer" || !bytes.Equal(actions[1].packet, protocol.EncodeGUIAgentComposerQueue(17, 91, false, chat.QueueTarget)) {
		t.Fatalf("question controls: %#v", actions)
	}
	chat.Status = 0
	chat.ContinueTarget = protocol.AgentStopTarget{SessionID: "session", RequestID: "previous"}
	actions = conversationTurnActions(chat, 17)
	if len(actions) != 4 || actions[1].label != "Send" || !bytes.Equal(actions[1].packet, protocol.EncodeGUIAgentComposerQueue(17, 91, false, chat.QueueTarget)) {
		t.Fatalf("stop offer must take precedence over continue: %#v", actions)
	}
	if got := conversationPromptPlaceholder(chat); got != "Ask Minga" {
		t.Fatalf("active placeholder: %q", got)
	}
	chat.Prompt = ""
	if actions = conversationTurnActions(chat, 17); len(actions) != 1 || actions[0].label != "Stop" {
		t.Fatalf("empty draft controls during question: %#v", actions)
	}
	chat.Lifecycle = protocol.AgentChatStarting
	if actions := conversationTurnActions(chat, 17); len(actions) != 0 {
		t.Fatal("starting conversation exposed live turn controls")
	}
	chat.Lifecycle, chat.Status = protocol.AgentChatConversation, 7
	chat.Prompt = "retained draft"
	chat.ContinueTarget = chat.StopTarget
	chat.StopTarget = protocol.AgentStopTarget{}
	actions = conversationTurnActions(chat, 17)
	if len(actions) != 1 || actions[0].label != "Continue" || !bytes.Equal(actions[0].packet, protocol.EncodeGUIAgentContinueTurn(chat.ContinueTarget)) {
		t.Fatalf("stopped controls: %#v", actions)
	}
	if got := conversationPromptPlaceholder(chat); got != "Continue, or tell Minga what to do instead" {
		t.Fatalf("stopped placeholder: %q", got)
	}
}

func TestConversationStyledSpansDoNotInterpretLocalURLs(t *testing.T) {
	lines := []protocol.AgentStyledLine{{
		{Text: "<example>", FG: 0x123456, BG: 0xabcdef, Flags: 0x17, URL: "file:///tmp/secret"},
		{Text: "click", FG: 1, BG: 2, Flags: 8, URL: "https://example.org/?a=1&b=2"},
	}}
	got := conversationStyledMarkup(lines)
	for _, want := range []string{`foreground="#123456"`, `background="#abcdef"`, `weight="bold"`, `style="italic"`, `underline="single"`, `font_family="monospace"`, `&lt;example&gt;`, `href="https://example.org/?a=1&amp;b=2"`} {
		if !strings.Contains(got, want) {
			t.Fatalf("styled span lost %s: %s", want, got)
		}
	}
	if strings.Contains(got, "file:") {
		t.Fatal("local markdown URL became an editor or external action")
	}
	plain := conversationStyledMarkup([]protocol.AgentStyledLine{{{Text: "plain"}}})
	if strings.Contains(plain, "foreground=") || strings.Contains(plain, "background=") {
		t.Fatalf("plain text must inherit native theme colors: %s", plain)
	}
}

func TestConversationApprovalDoesNotRetargetDisplayedDecision(t *testing.T) {
	offered := []protocol.AgentApprovalAction{
		{Key: "y", Decision: generated.AgentApprovalDecisionApprove, Label: "Approve once"},
		{Key: "l", Decision: generated.AgentApprovalDecisionApproveRuleSession, Label: "Trust `gh pr` with network for this session"},
		{Key: "a", Decision: generated.AgentApprovalDecisionApproveRuleProject, Label: "Always for this project"},
		{Key: "n", Decision: generated.AgentApprovalDecisionReject, Label: "Deny"},
	}
	msg := protocol.AgentChatMessage{Kind: 9, Status: 0, ApprovalActions: offered, ApprovalTarget: protocol.AgentApprovalTarget{
		SessionID: "session-old", RequestID: "request-old", ToolCallID: "tool-old",
	}}
	actions := conversationApprovalActions(msg)
	if len(actions) != len(offered) {
		t.Fatalf("approval actions: %#v", actions)
	}
	oldTarget := msg.ApprovalTarget
	msg.ApprovalTarget.RequestID = "request-new"
	for i, action := range offered {
		if actions[i].label != action.Label || actions[i].hint != action.Key {
			t.Fatalf("action %d is not drawn as the BEAM sent it: %#v", i, actions[i])
		}
		if !bytes.Equal(actions[i].packet, protocol.EncodeGUIAgentToolApproval(oldTarget, action.Decision)) {
			t.Fatal("a displayed approval controls a replacement request")
		}
	}
	msg.Status = 1
	if len(conversationApprovalActions(msg)) != 0 {
		t.Fatal("resolved approval still offers decisions")
	}
	msg.Status = 0
	msg.ApprovalTarget.ToolCallID = ""
	if len(conversationApprovalActions(msg)) != 0 {
		t.Fatal("missing tool identity offers an approval")
	}
}

func TestConversationSourceLinkUsesOpaqueOfferNotPath(t *testing.T) {
	msg := protocol.AgentChatMessage{ID: 12, SourceLink: &protocol.AgentTranscriptSourceLink{
		Label: "a&b.ex", Offer: [16]byte{4, 6, 7},
	}}
	mark, packet := conversationSourceMarkup(msg, "Edited the file")
	if !strings.Contains(mark, `<a href="minga://source">a&amp;b.ex</a>`) {
		t.Fatalf("source was not presented as a distinct verified link: %s", mark)
	}
	oldOffer := msg.SourceLink.Offer
	msg.SourceLink.Offer = [16]byte{5}
	if !bytes.Equal(packet, protocol.EncodeGUIAgentOpenTranscriptSource(12, oldOffer)) {
		t.Fatal("displayed source target changed with replacement message")
	}
	msg.SourceLink.Offer = [16]byte{}
	mark, packet = conversationSourceMarkup(msg, "Edited the file")
	if len(packet) != 0 || strings.Contains(mark, "<a ") {
		t.Fatal("an unoffered filename became clickable")
	}
}

func TestConversationPromptUsesRetainedPayloadRelativeAnchor(t *testing.T) {
	rows, _, err := (frame.Rows{}).ResolveRows([]protocol.WindowRow{
		{BufferLine: 3, Kind: protocol.WindowRowWrapContinuation, Text: "first retained row"},
		{BufferLine: 3, Kind: protocol.WindowRowWrapContinuation, Text: "next retained row"},
		{BufferLine: 4, Text: "next line"},
	})
	if err != nil {
		t.Fatal(err)
	}
	window := protocol.WindowContent{ScrollSet: true,
		Scroll:   protocol.ScrollPresentation{AnchorTop: 3, AnchorVisualRowOffset: 0},
		Geometry: protocol.PaneGeometry{ViewportTop: 3, VisualRowOffset: 9}}
	if top := paneAnchorRank(window, rows); top != 0 {
		t.Fatalf("already-sliced wrapped composer starts at %d, want 0", top)
	}
	window.Scroll.AnchorVisualRowOffset = 1
	if top := paneAnchorRank(window, rows); top != 1 {
		t.Fatalf("one remaining retained continuation gives %d, want 1", top)
	}
}

func TestConversationGeometryReservesPromptGapAndTranscriptRow(t *testing.T) {
	body := protocol.Rect{Row: 3, Col: 4, Width: 48, Height: 20}
	prompt := protocol.Rect{Row: 7, Col: 8, Width: 40, Height: 15}
	const rowHeight = 20
	geometry := conversationBounds(int(body.Row)*rowHeight, int(body.Height)*rowHeight, rowHeight, prompt, true)
	if geometry != (conversationGeometry{header: 20, transcript: 20, footerTop: 440, footer: 20}) {
		t.Fatalf("expanded prompt geometry = %+v", geometry)
	}
	fit := conversationPromptFit(body, prompt, 17)
	if fit.Columns != 40 || fit.MaxRows != 15 || fit.Generation != 17 {
		t.Fatalf("expanded prompt fit leaves no transcript or gap: %+v", fit)
	}
	body.Height = 5
	if fit := conversationPromptFit(body, prompt, 17); fit != (protocol.AgentPromptFit{}) {
		t.Fatalf("no physical composer aperture remains: %+v", fit)
	}
}

func TestConversationReadingAnchorTracksOccurrenceAcrossTrimAndReplacement(t *testing.T) {
	state := prepareTranscript(t, transcriptState{}, protocol.AgentTranscript{Present: true, Epoch: 4, Messages: []protocol.AgentChatMessage{
		transcriptMessage(7, "first"), transcriptMessage(7, "second"),
		transcriptMessage(0, "anonymous"), transcriptMessage(8, "last"),
	}})
	second, anonymous := state.entry(1), state.entry(2)
	top := conversationReadingAnchor{slot: second.slot, rank: 1, offset: 14.5}
	visible := []conversationReadingAnchor{top, {slot: anonymous.slot, rank: 2}}
	reconcile := func(next transcriptState, candidates []conversationReadingAnchor) conversationReadingAnchor {
		return reconcileConversationAnchor(candidates, next.end()-next.first(), func(slot *transcriptOccurrence) bool {
			for i := next.first(); i < next.end(); i++ {
				if next.entry(i).slot == slot {
					return true
				}
			}
			return false
		}, func(rank int) *transcriptOccurrence { return next.entry(next.first() + rank).slot })
	}
	next := prepareTranscript(t, state, protocol.AgentTranscript{Present: true, Mode: 1, Epoch: 4, TrimFront: 1, BaseCount: 3,
		Messages: []protocol.AgentChatMessage{transcriptMessage(7, "revised second"), transcriptMessage(9, "append")}})
	next.commit()
	if next.entry(1).slot != second.slot || reconcile(next, visible) != top {
		t.Fatal("trim or revision lost the partially visible second occurrence")
	}
	replacement := prepareTranscript(t, next, protocol.AgentTranscript{Present: true, Epoch: 4, Messages: []protocol.AgentChatMessage{
		transcriptMessage(9, "append"), transcriptMessage(0, "anonymous"),
		transcriptMessage(7, "revised again"), transcriptMessage(8, "last"),
	}})
	if replacement.entry(1) != anonymous || replacement.entry(2).slot != second.slot || reconcile(replacement, visible) != top {
		t.Fatal("same-epoch replacement lost a moved exact row or revised visible occurrence")
	}
	trimmed := prepareTranscript(t, replacement, protocol.AgentTranscript{Present: true, Epoch: 4, Messages: []protocol.AgentChatMessage{
		transcriptMessage(0, "anonymous"), transcriptMessage(8, "last"),
	}})
	if anchor := reconcile(trimmed, visible); anchor.slot != anonymous.slot || anchor.offset != 0 {
		t.Fatalf("eviction did not select the first visible survivor: %+v", anchor)
	}
}

func TestConversationFooterIdentityIncludesTheExactOffer(t *testing.T) {
	chat := protocol.AgentChat{Visible: true, Prompt: "draft", PromptPresentation: 7, Status: 1,
		StopTarget: protocol.AgentStopTarget{SessionID: "session", RequestID: "turn"}}
	old := conversationTurnActions(chat, 7)
	chat.PromptPresentation = 8
	chat.Prompt = "new draft"
	next := conversationTurnActions(chat, 8)
	if len(old) != 1 || !sameConversationAction(old[0], next[0]) {
		t.Fatal("unrelated draft update invalidated the exact Stop control")
	}
	chat.StopTarget.RequestID = "replacement"
	if sameConversationAction(next[0], conversationTurnActions(chat, 8)[0]) {
		t.Fatal("replacement turn reused the old Stop control")
	}
}

func TestConversationHideClearsResidentStoreAtAdmission(t *testing.T) {
	state := prepareTranscript(t, transcriptState{}, protocol.AgentTranscript{Present: true, Epoch: 4,
		Messages: []protocol.AgentChatMessage{transcriptMessage(7, "history")}})
	f := frontend{scene: scene{transcript: state, chrome: map[byte]protocol.ChromePayload{
		generated.OPGuiAgentChat: {AgentChat: protocol.AgentChat{Visible: true}},
	}}}
	next, rejection := f.prepareScene(&frame.Candidate{Commands: []protocol.Command{{
		Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{Opcode: generated.OPGuiAgentChat},
	}}})
	if rejection != nil || next.transcript.data != nil || f.scene.transcript.data != state.data {
		t.Fatalf("hide did not clear only the admitted store: rejection=%v", rejection)
	}
}

func TestNarrowConversationRejectsClippedControlActivation(t *testing.T) {
	// The same button becomes actionable when horizontally scrolled entirely
	// into the narrow footer, not when a sliver of it is displayed.
	if conversationRectFits(74, 0, 48, 20, 100, 20) {
		t.Fatal("partially clipped footer action retained authority")
	}
	if !conversationRectFits(52, 0, 48, 20, 100, 20) {
		t.Fatal("fully revealed footer action lost authority")
	}
	if conversationRectFits(0, -5, 48, 20, 100, 20) {
		t.Fatal("partially clipped transcript approval retained authority")
	}
}
