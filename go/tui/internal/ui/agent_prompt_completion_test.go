package ui

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

func decodedPromptCompletion(t *testing.T, kind, selected byte, candidatePrefix string) protocol.AgentPromptCompletion {
	t.Helper()
	appendString := func(data []byte, text string) []byte {
		return append(binary.BigEndian.AppendUint16(data, uint16(len(text))), text...)
	}
	section := []byte{1, kind, selected, 0, 0, 0, 0, 15}
	for i := range 15 {
		section = appendString(section, fmt.Sprintf("%s-%02d", candidatePrefix, i))
		description := ""
		if kind == 1 {
			description = "OpenAI with a long description\nmore details"
		}
		section = appendString(section, description)
		section = appendString(section, fmt.Sprintf("id-%02d", i))
		section = appendString(section, "")
		section = appendString(section, "") // group
		section = append(section, 0)        // no matches
	}
	section = appendString(section, "")
	packet := binary.BigEndian.AppendUint16([]byte{generated.OPGuiAgentChat, 1, 0x07}, uint16(len(section)))
	cmd, err := protocol.DecodeCommand(append(packet, section...))
	if err != nil {
		t.Fatal(err)
	}
	return cmd.Chrome.AgentChat.Completion
}

func TestAgentPromptCompletionRendersCommittedSelectionAboveComposer(t *testing.T) {
	for _, tc := range []struct {
		name, prompt, prefix string
		kind                 byte
		width, height        uint16
		queue                bool
	}{
		{"model candidates", "/model ", "gpt-5-mini", 1, 80, 24, false},
		{"narrow model candidates", "/model ", "gpt-5-mini", 1, 30, 10, false},
		{"file mentions", "@file", "file", 0, 30, 10, false},
		{"model candidates with queue", "/model ", "gpt-5-mini", 1, 80, 24, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			out := make(chan []byte, 64)
			model := New(tc.width, tc.height, out)
			chat := protocol.AgentChat{Visible: true, Prompt: tc.prompt, PromptVisibleRows: 1, PromptVimMode: 1, InputFocused: true}
			prompt := decodedPromptCommand(t, promptRows(tc.prompt), 0, uint16(len(tc.prompt)), 0, 0, protocol.Selection{})
			model = commitPrompt(t, model, chat, prompt, 800)
			if tc.queue {
				model = commitQueueTestModel(t, model, queueTestFixture())
				model = commitPrompt(t, model, chat, prompt, 800)
			}
			queueBox := model.queueViewport.box
			pageSize := model.agentTranscriptPageSize()
			before, _ := model.agentPromptPlacement()
			beforeView := model.View()
			beforeFit := model.agent.lastPromptFit
			drainOutboundPackets(out)

			for _, selected := range []byte{11, 2} {
				chat.Completion = decodedPromptCompletion(t, tc.kind, selected, tc.prefix)
				model = commitPrompt(t, model, chat, prompt, 800)
				placement, _ := model.agentPromptPlacement()
				view := model.View()
				if placement != before || model.agent.lastPromptFit != beforeFit || view.Cursor == nil || beforeView.Cursor == nil || *view.Cursor != *beforeView.Cursor {
					t.Fatalf("completion changed composer fit, geometry or cursor: %+v -> %+v, %v -> %v", before, placement, beforeView.Cursor, view.Cursor)
				}
				lines := strings.Split(ansi.Strip(view.Content), "\n")
				oldLines := strings.Split(ansi.Strip(beforeView.Content), "\n")
				composerTop := model.layout.body.Y + placement.row - placement.border
				controls := model.layout.body.Y + placement.controlsRow
				menuBottom := composerTop - queueBox.Height
				if model.queueViewport.box != queueBox {
					t.Fatalf("completion changed queue geometry: %+v -> %+v", queueBox, model.queueViewport.box)
				}
				if model.agentTranscriptPageSize() != pageSize {
					t.Fatalf("completion changed the transcript page: %d -> %d", pageSize, model.agentTranscriptPageSize())
				}
				for row := menuBottom; row <= controls+placement.border; row++ {
					if lines[row] != oldLines[row] {
						t.Fatalf("completion changed composer row %d: %q -> %q", row, oldLines[row], lines[row])
					}
				}
				count := 0
				selectedRow := -1
				selectedName := fmt.Sprintf("%s-%02d", tc.prefix, selected)
				for row, line := range lines {
					if !strings.Contains(line, tc.prefix+"-") {
						continue
					}
					count++
					if row >= menuBottom || ansi.StringWidth(line) > int(tc.width) {
						t.Fatalf("candidate escaped its viewport: row %d %q", row, line)
					}
					if strings.Contains(line, selectedName) {
						selectedRow = row
						if !strings.Contains(line, "▌") || (tc.kind == 1 && !strings.Contains(line, "OpenAI")) {
							t.Fatalf("selected candidate label, mark or description missing: %q", line)
						}
						if tc.kind == 1 && tc.width == 30 && !strings.Contains(line, "…") {
							t.Fatalf("narrow description was not shortened: %q", line)
						}
					} else if strings.Contains(line, "▌") {
						t.Fatalf("unselected candidate has selection mark: %q", line)
					}
				}
				wantRows := min(8, menuBottom-model.layout.body.Y-agentPanelHeaderRows(model.bodyHeight()))
				if count != wantRows || selectedRow < menuBottom-count || selectedRow >= menuBottom || !strings.Contains(lines[menuBottom-1], tc.prefix+"-") {
					t.Fatalf("menu not bounded above composer and queue: count=%d want=%d selected=%d bottom=%d", count, wantRows, selectedRow, menuBottom)
				}
				canvas := lipgloss.NewCanvas(model.width, model.height)
				canvas.Compose(lipgloss.NewLayer(view.Content))
				marker := canvas.CellAt(model.layout.body.X+1, selectedRow)
				if marker == nil || marker.Content != "▌" || !sameColor(marker.Style.Bg, model.palette().PopupSelection()) {
					t.Fatalf("selected row lacks selection background: %+v", marker)
				}
			}
			chat.Completion = protocol.AgentPromptCompletion{}
			model = commitPrompt(t, model, chat, prompt, 800)
			if strings.Contains(ansi.Strip(model.View().Content), tc.prefix+"-") {
				t.Fatal("dismissed completion left candidate text on screen")
			}
		})
	}
}

func mentionCompletionFixture() protocol.AgentPromptCompletion {
	return protocol.AgentPromptCompletion{
		Visible: true,
		Candidates: []protocol.AgentPromptCandidate{
			{Name: "AgentPromptView.swift", Description: "macos/Sources/Views/Agent/Composer/Popups", ID: "macos/Sources/Views/Agent/Composer/Popups/AgentPromptView.swift", Tag: "open"},
			{Name: "agent/", Description: "lib/minga", ID: "lib/minga/agent/"},
		},
		Note: "+12 more",
	}
}

func TestAgentPromptMentionRowLeadsWithTheNameAndShortensTheDirectoryInTheMiddle(t *testing.T) {
	model := New(48, 12, make(chan []byte, 8))
	line := ansi.Strip(model.renderAgentPromptCandidate(mentionCompletionFixture().Candidates[0], true, false, 48))
	name := strings.Index(line, "AgentPromptView.swift")
	if name < 0 || name > 3 {
		t.Fatalf("file name does not lead the row: %q", line)
	}
	if !strings.Contains(line, "macos/") || !strings.Contains(line, "…") || !strings.Contains(line, "Popups") {
		t.Fatalf("directory was not shortened in the middle: %q", line)
	}
	if !strings.HasSuffix(strings.TrimRight(line, " "), "open") || ansi.StringWidth(line) != 48 {
		t.Fatalf("tag is not right-aligned within the row: %q", line)
	}

	narrow := ansi.Strip(model.renderAgentPromptCandidate(mentionCompletionFixture().Candidates[0], true, false, 26))
	if !strings.Contains(narrow, "AgentPromptView.swift") || strings.Contains(narrow, "open") {
		t.Fatalf("a narrow row must drop the directory and tag before the name: %q", narrow)
	}
}

func TestAgentPromptCompletionFloatsOverTheTranscriptAndAcceptsClicks(t *testing.T) {
	out := make(chan []byte, 64)
	model := New(60, 24, out)
	chat := protocol.AgentChat{Visible: true, Prompt: "@", PromptVisibleRows: 1, PromptVimMode: 1, InputFocused: true}
	prompt := decodedPromptCommand(t, promptRows("@"), 0, 1, 0, 0, protocol.Selection{})
	model = commitPrompt(t, model, chat, prompt, 800)
	closed := strings.Split(ansi.Strip(model.View().Content), "\n")

	chat.Completion = mentionCompletionFixture()
	model = commitPrompt(t, model, chat, prompt, 800)
	shown := model.View()
	open := strings.Split(ansi.Strip(shown.Content), "\n")
	if len(open) != len(closed) {
		t.Fatalf("completion changed the frame height: %d -> %d", len(closed), len(open))
	}
	box := model.agentPromptCompletionBox()
	if box.Height != 3 || !strings.Contains(open[box.Y+box.Height-1], "+12 more") {
		t.Fatalf("popup is not two rows and its note above the composer: %+v\n%s", box, strings.Join(open, "\n"))
	}
	for row := range open {
		if (row < box.Y || row >= box.Y+box.Height) && open[row] != closed[row] {
			t.Fatalf("completion moved row %d outside its own rows: %q -> %q", row, closed[row], open[row])
		}
	}

	drainOutboundPackets(out)
	zone := model.zones.Get(agentPromptCompletionZoneID("lib/minga/agent/"))
	if zone == nil {
		t.Fatal("completion row has no click zone")
	}
	updated, _ := updateFromPublishedView(model, shown, tea.MouseClickMsg{X: zone.StartX + 1, Y: zone.StartY, Button: tea.MouseLeft})
	_ = updated
	want := protocol.EncodeGUISemanticItemActivate(7, 1, 0, []byte("lib/minga/agent/"))
	packets := drainOutboundPackets(out)
	found := false
	for _, packet := range packets {
		if bytes.Equal(packet, want) {
			found = true
		}
	}
	if !found {
		t.Fatalf("click did not accept the row: %x", packets)
	}
}

func groupedCommandFixture(selected byte) protocol.AgentPromptCompletion {
	return protocol.AgentPromptCompletion{
		Visible: true, Type: 1, Selected: selected,
		Candidates: []protocol.AgentPromptCandidate{
			{Name: "clear", Description: "Start a fresh session", ID: "clear", Group: "Conversation", Matches: []uint16{0}},
			{Name: "compact", Description: "Summarise older history", ID: "compact", Group: "Conversation", Matches: []uint16{0}},
			{Name: "model", Description: "Change model and provider", ID: "model", Group: "Agent"},
			{Name: "skills", Description: "List available skills", ID: "skills", Group: "Project"},
		},
	}
}

func TestAgentPromptCompletionDrawsAHeadingAboveEachGroup(t *testing.T) {
	model := New(60, 24, make(chan []byte, 8))
	lines := model.renderAgentPromptCompletion(groupedCommandFixture(0), 60, 20)
	var text []string
	for _, line := range lines {
		text = append(text, strings.TrimSpace(ansi.Strip(line)))
	}
	if len(lines) != 7 || agentPromptCompletionRows(groupedCommandFixture(0), 20) != 7 {
		t.Fatalf("want 3 headings and 4 rows, got %q", text)
	}
	if !strings.HasPrefix(text[0], "Conversation") || !strings.HasPrefix(text[3], "Agent") || !strings.HasPrefix(text[5], "Project") {
		t.Fatalf("headings are not above their groups: %q", text)
	}
	// A heading is not a row, so it carries no click zone.
	if strings.Contains(lines[0], zonePrefixAgentPromptCompletion) {
		t.Fatalf("heading is clickable: %q", lines[0])
	}
}

func TestAgentPromptCompletionKeepsTheSelectionAndItsHeadingInATightSpace(t *testing.T) {
	model := New(60, 24, make(chan []byte, 8))
	completion := groupedCommandFixture(3)
	lines := model.renderAgentPromptCompletion(completion, 60, 3)
	var text []string
	for _, line := range lines {
		text = append(text, strings.TrimSpace(ansi.Strip(line)))
	}
	// "Agent", model, "Project", skills needs four rows, so the window gives up the row above.
	if len(lines) != 2 || agentPromptCompletionRows(completion, 3) != 2 {
		t.Fatalf("popup overflowed three rows: %q", text)
	}
	if !strings.HasPrefix(text[len(text)-2], "Project") || !strings.Contains(text[len(text)-1], "skills") {
		t.Fatalf("selected row or its heading is not in view: %q", text)
	}
}

func TestAgentPromptCandidateStylesTheMatchedLetters(t *testing.T) {
	model := New(48, 12, make(chan []byte, 8))
	plain := protocol.AgentPromptCandidate{Name: "retry.ex", Description: "lib", ID: "lib/retry.ex"}
	matched := plain
	matched.Matches = []uint16{0, 1, 2}
	without := model.renderAgentPromptCandidate(plain, true, false, 48)
	with := model.renderAgentPromptCandidate(matched, true, false, 48)
	if ansi.Strip(with) != ansi.Strip(without) {
		t.Fatalf("highlighting changed the text: %q", ansi.Strip(with))
	}
	if with == without {
		t.Fatal("matched letters are drawn like the rest of the name")
	}
}
