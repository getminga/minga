package ui

import (
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

func testQuestion() *protocol.QuestionCard {
	return &protocol.QuestionCard{
		Offer: 257, Focused: true, Step: 0,
		Steps:  []protocol.QuestionStep{{Header: "Where"}, {Header: "When"}},
		Prompt: "Which location should I use?", MultiSelect: true,
		Options: []protocol.QuestionOption{
			{Label: "The main directory", Description: "Keep everything alongside the other modules.", Recommended: true, Checked: true},
			{Label: "The secondary directory", Description: "Keep independently managed content separate."},
		}, SubmitLabel: "Submit · 1 of 2 answered",
	}
}

func questionModel(t *testing.T, q *protocol.QuestionCard, width, height uint16, out chan []byte) Model {
	t.Helper()
	model := New(width, height, out)
	chat := protocol.AgentChat{Visible: true, Status: 2, Prompt: "unsent draft", PromptVisibleRows: 1, Question: q, DraftAttachmentCount: 2}
	model = commitPrompt(t, model, chat, decodedPromptCommand(t, promptRows("unsent draft"), 0, 0, 0, 0, protocol.Selection{}), 818)
	model.applyMutation(focusOwnerCommand(0, 2))
	return model
}

func TestQuestionPaintedOptionContinuationAndStepClicksUseDisplayedOffer(t *testing.T) {
	out := make(chan []byte, 64)
	q := testQuestion()
	model := questionModel(t, q, 52, 32, out)
	oldView := model.View()
	lines := strings.Split(ansi.Strip(oldView.Content), "\n")
	find := func(fragment string) tea.MouseClickMsg {
		t.Helper()
		for y, line := range lines {
			if i := strings.Index(line, fragment); i >= 0 {
				return tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: displayWidth(line[:i]), Y: y})
			}
		}
		t.Fatalf("%q missing from painted question:\n%s", fragment, ansi.Strip(oldView.Content))
		return tea.MouseClickMsg{}
	}
	continuation := find("modules.")
	step := find("When")
	// A new committed offer may arrive before the old View is flushed away.
	// Neither press is allowed to borrow the replacement's identity.
	next := *q
	next.Offer = 258
	chat, _ := model.agentChat()
	chat.Question = &next
	model = commitPrompt(t, model, chat, decodedPromptCommand(t, promptRows("unsent draft"), 0, 0, 0, 0, protocol.Selection{}), 818)
	drainOutboundPackets(out)
	updated, _ := updateFromPublishedView(model, oldView, continuation)
	model = updated.(Model)
	assertPacketCount(t, drainOutboundPackets(out), protocol.EncodeGUIAgentQuestionAction(257, 0, questionChoose, 0), 1)
	_, _ = updateFromPublishedView(model, oldView, step)
	assertPacketCount(t, drainOutboundPackets(out), protocol.EncodeGUIAgentQuestionAction(257, 0, questionStep, 1), 1)
}

func TestQuestionComposerSendAndSteerQueueExactDraft(t *testing.T) {
	out := make(chan []byte, 64)
	model := questionModel(t, testQuestion(), 100, 32, out)
	chat, _ := model.agentChat()
	chat.StopTarget = composerTestStopTarget()
	chat.QueueTarget = protocol.AgentQueueTarget{AgentStopTarget: chat.StopTarget, Sequence: 3}
	model = commitPrompt(t, model, chat, decodedPromptCommand(t, promptRows(chat.Prompt), 0, 0, 0, 0, protocol.Selection{}), 818)
	for _, label := range []string{"Send", "Steer"} {
		x, y := renderedComposerControl(t, model, label)
		drainOutboundPackets(out)
		_, _ = updateFromPublishedView(model, model.View(), tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: x, Y: y}))
		assertPacketCount(t, drainOutboundPackets(out), protocol.EncodeGUIAgentComposerQueue(818, chat.DraftAttachmentOffer, false, chat.QueueTarget), 1)
	}
	chat.Prompt = ""
	controls := agentTurnControls(chat)
	if controls[0].enabled || controls[1].enabled {
		t.Fatal("empty draft offered Send or Steer during question")
	}
}

func TestQuestionLongCardKeepsHighlightFooterAndDraftWhileTranscriptYields(t *testing.T) {
	q := testQuestion()
	q.Options[0].Description = strings.Repeat("Long explanation with many words. ", 35)
	q.Options[1].Description = "The final selectable option description."
	q.Highlight = 1
	q.QueueNote = "Queued until you answer Minga’s question"
	model := questionModel(t, q, 80, 24, nil)
	model.transcript.apply(protocol.AgentTranscript{Present: true, Mode: 0, Epoch: 1, Messages: []protocol.AgentChatMessage{{ID: 1, Kind: agentKindAssistant, Text: "The transcript must yield"}}})
	shown := ansi.Strip(model.View().Content)
	for _, text := range []string{"Minga asks", "Where", "When", "▌ 2", "The final selectable option description.", "Submit · 1 of 2 answered", "esc later", q.QueueNote, "unsent draft"} {
		if !strings.Contains(shown, text) {
			t.Fatalf("%q lost when the question overflowed:\n%s", text, shown)
		}
	}
	if strings.Contains(shown, "The transcript must yield") {
		t.Fatalf("transcript kept space needed by the card:\n%s", shown)
	}
}

func TestQuestionKeysGoToBEAMWithoutTranscriptScrolling(t *testing.T) {
	out := make(chan []byte, 64)
	model := questionModel(t, testQuestion(), 80, 24, out)
	model.transcript.apply(protocol.AgentTranscript{Present: true, Mode: 0, Epoch: 1, Messages: []protocol.AgentChatMessage{{ID: 1, Kind: agentKindAssistant, Text: strings.Repeat("read this message ", 400)}}})
	drainOutboundPackets(out)
	updated, _ := model.Update(tea.KeyPressMsg(tea.Key{Code: 'k', Text: "k"}))
	model = updated.(Model)
	if !model.transcript.pinned || model.transcript.pendingScroll != 0 {
		t.Fatal("question navigation scrolled the transcript away from the bottom")
	}
	packets := drainOutboundPackets(out)
	for _, packet := range packets {
		if len(packet) > 0 && packet[0] == generated.OPKeyPress && codepoint(packet) == 'k' {
			return
		}
	}
	t.Fatalf("question navigation never reached the BEAM: %v", packets)
}

func TestQuestionTypedFieldKeepsGraphemeCaretWithinSixRows(t *testing.T) {
	q := testQuestion()
	q.Editing = true
	q.Typed = strings.Repeat("a\n", 7) + "界e\u0301end"
	q.Cursor = 15 // after the wide CJK grapheme, before e + combining acute
	model := New(80, 24, nil)
	p := model.palette()
	lines, caret := questionTypedLines(q, 12, textBody.style(p))
	if len(lines) != questionTypedMaxRows || caret != questionTypedMaxRows-1 || !strings.Contains(ansi.Strip(lines[caret]), "界e\u0301end") {
		t.Fatalf("typed field lost its caret's text: caret %d, rows %q", caret, lines)
	}
}
