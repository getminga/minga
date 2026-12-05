package main

import (
	"bytes"
	"strings"
	"testing"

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
	if len(actions) != 3 || !bytes.Equal(actions[0].packet, protocol.EncodeGUIAgentComposerQueue(17, 91, false, chat.QueueTarget)) || !bytes.Equal(actions[1].packet, protocol.EncodeGUIAgentComposerQueue(17, 91, true, chat.QueueTarget)) || !bytes.Equal(actions[2].packet, protocol.EncodeGUIAgentStopTurn(chat.StopTarget)) {
		t.Fatalf("active turn controls: %#v", actions)
	}
	if stale := conversationTurnActions(chat, 18); len(stale) != 1 || stale[0].label != "Stop" {
		t.Fatal("stale draft can queue or prevents stopping the exact active turn")
	}
	chat.Lifecycle = protocol.AgentChatStarting
	if actions := conversationTurnActions(chat, 17); len(actions) != 0 {
		t.Fatal("starting conversation exposed live turn controls")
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
	msg := protocol.AgentChatMessage{Kind: 9, Status: 0, ApprovalTarget: protocol.AgentApprovalTarget{
		SessionID: "session-old", RequestID: "request-old", ToolCallID: "tool-old",
	}}
	actions := conversationApprovalActions(msg)
	if len(actions) != 4 {
		t.Fatalf("approval actions: %#v", actions)
	}
	oldTarget := msg.ApprovalTarget
	msg.ApprovalTarget.RequestID = "request-new"
	for i, decision := range []generated.AgentApprovalDecision{
		generated.AgentApprovalDecisionApprove, generated.AgentApprovalDecisionReject,
		generated.AgentApprovalDecisionApproveSession, generated.AgentApprovalDecisionApproveTurn,
	} {
		if !bytes.Equal(actions[i].packet, protocol.EncodeGUIAgentToolApproval(oldTarget, decision)) {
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
