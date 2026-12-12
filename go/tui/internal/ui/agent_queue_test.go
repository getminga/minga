package ui

import (
	"encoding/binary"
	"fmt"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/port"
	"github.com/getminga/minga/go/internal/protocol"
)

func queueTestString16(out []byte, text string) []byte {
	return append(binary.BigEndian.AppendUint16(out, uint16(len(text))), text...)
}

func queueTestString8(out []byte, text string) []byte {
	return append(append(out, byte(len(text))), text...)
}

func queueTestCommand(t *testing.T, q generated.GuiAgentQueueFields) protocol.Command {
	t.Helper()
	body := []byte{q.Visible}
	if q.Visible != 0 {
		body = binary.BigEndian.AppendUint32(append(body, q.Focused), q.WorkspaceID)
		for _, text := range []string{q.RecordID, q.Title, q.Summary, q.RemovedNote} {
			body = queueTestString16(body, text)
		}
		body = append(binary.BigEndian.AppendUint64(body, q.SelectedID), byte(len(q.Hints)))
		for _, hint := range q.Hints {
			body = queueTestString8(append(body, byte(hint.Action)), hint.Key)
			body = queueTestString16(body, hint.Label)
		}
		for _, rows := range [2][]generated.AgentQueueRow{q.Pending, q.Removed} {
			body = append(body, byte(len(rows)))
			for _, row := range rows {
				body = binary.BigEndian.AppendUint64(body, row.ID)
				body = binary.BigEndian.AppendUint64(body, row.Revision)
				body = queueTestString8(append(body, row.Kind), row.Label)
				body = queueTestString16(body, row.Preview)
				body = binary.BigEndian.AppendUint16(body, row.AttachmentCount)
				body = append(binary.BigEndian.AppendUint16(body, row.MoreLines), row.SendNow, byte(len(row.Attachments)))
				for _, attachment := range row.Attachments {
					body = queueTestString16(body, attachment.Label)
				}
			}
		}
		body = queueTestString8(body, q.Empty.Glyph)
		body = queueTestString16(body, q.Empty.Title)
		body = queueTestString16(body, q.Empty.Why)
		body = append(body, q.Empty.Selected, byte(len(q.Empty.Actions)))
		for _, action := range q.Empty.Actions {
			body = queueTestString8(body, action.ID)
			body = queueTestString16(body, action.Key)
			body = queueTestString16(body, action.Label)
		}
	}
	packet := append(binary.BigEndian.AppendUint32([]byte{0xAE}, uint32(len(body))), body...)
	commands := port.DecodePacket(packet, func(_ byte, warning string) { t.Fatal(warning) })
	if len(commands) != 1 {
		t.Fatalf("queue packet decoded into %d commands", len(commands))
	}
	return commands[0]
}

func updateQueueTestModel(model Model, msg tea.Msg) Model {
	updated, _ := model.Update(msg)
	return updated.(Model)
}

func commitQueueTestModel(t *testing.T, model Model, queue generated.GuiAgentQueueFields, commands ...protocol.Command) Model {
	t.Helper()
	seq := model.frames.Sequence() + 1
	frame := []protocol.Command{beginFrame(seq, model.frames.Sequence())}
	if model.frames.Sequence() == 0 {
		frame = append(frame, testThemeCommand())
	}
	frame = append(frame, queueTestCommand(t, queue))
	frame = append(frame, commands...)
	model = updateQueueTestModel(model, port.PacketMsg{Commands: append(frame, commitFrame(seq))})
	if model.frames.Sequence() != seq {
		t.Fatalf("queue frame %d was not committed", seq)
	}
	return model
}

func queueTestFixture() generated.GuiAgentQueueFields {
	return generated.GuiAgentQueueFields{
		Visible: 1, WorkspaceID: 0x11223344, RecordID: "rec-é", Title: "Queued", Summary: "2 queued",
		Pending: []generated.AgentQueueRow{
			{ID: 0x100000001, Revision: 0x200000002, Label: "1", Preview: "First to send", AttachmentCount: 2},
			{ID: 0x100000003, Revision: 0x200000004, Label: "2", Preview: "Second to send", Kind: 1},
		},
		RemovedNote: "Removed, not sent. Up to eight, until you close Minga.",
		Removed:     []generated.AgentQueueRow{{ID: 0x300000003, Revision: 0x400000004, Label: "1", Preview: "Removed draft"}},
	}
}

func queueActionTestHex(action byte, row, revision, removed, removedRevision uint64) string {
	return fmt.Sprintf("0776%02x1122334400067265632dc3a9%016x%016x%016x%016x", action, row, revision, removed, removedRevision)
}

func assertQueueClick(t *testing.T, out chan []byte, model Model, shown tea.View, x, y int, wantPacket string) Model {
	t.Helper()
	drainOutboundPackets(out)
	updated, _ := updateFromPublishedView(model, shown, tea.MouseClickMsg{X: x, Y: y, Button: tea.MouseLeft})
	packets := drainOutboundPackets(out)
	if wantPacket == "" {
		if len(packets) != 0 {
			t.Fatalf("inert queue click at %d,%d emitted %x", x, y, packets)
		}
	} else if len(packets) != 1 || fmt.Sprintf("%x", packets[0]) != wantPacket {
		t.Fatalf("queue click at %d,%d emitted %x, want %s", x, y, packets, wantPacket)
	}
	return updated.(Model)
}

func TestAgentQueueMouseUsesFlushedRowAndHintOffers(t *testing.T) {
	model := residentModel(t, 14)
	out := make(chan []byte, 64)
	model.out = out
	queue := queueTestFixture()
	model = commitQueueTestModel(t, model, queue)
	v := model.queueViewport
	model = assertQueueClick(t, out, model, model.View(), v.box.X, v.box.Y+len(v.header), queueActionTestHex(0, queue.Pending[0].ID, queue.Pending[0].Revision, 0, 0))

	queue.Focused, queue.SelectedID = 1, queue.Pending[1].ID
	queue.Hints = []generated.AgentQueueHint{
		{Action: 1, Key: "dd", Label: "remove"},
		{Action: 2, Key: "p", Label: "after"},
		{Action: 3, Key: "P", Label: "before"},
		{Action: 4, Key: "↩", Label: "edit"},
		{Action: 5, Key: "q", Label: "close"},
	}
	model = commitQueueTestModel(t, model, queue, focusOwnerCommand(0, 15))
	shown := model.View()
	var hits []zoneInfo
	for i := range queue.Hints {
		zone := model.zones.Get(agentQueueHintZone(i))
		if zone == nil {
			t.Fatalf("missing shown hint %d in %q", i, ansi.Strip(shown.Content))
		}
		hits = append(hits, *zone)
	}
	selected, removed := queue.Pending[1], queue.Removed[0]
	queue.Pending[1].Revision++
	queue.Removed[0].Revision++
	model = commitQueueTestModel(t, model, queue)
	newer := model.View() // assembling a newer frame must not retarget the old handler
	if newer.Content == shown.Content || ansi.Strip(newer.Content) != ansi.Strip(shown.Content) {
		t.Fatal("a revision-only change must republish without changing any cells")
	}
	for i, want := range []string{
		queueActionTestHex(1, selected.ID, selected.Revision, 0, 0),
		queueActionTestHex(2, selected.ID, selected.Revision, removed.ID, removed.Revision),
		queueActionTestHex(3, selected.ID, selected.Revision, removed.ID, removed.Revision),
		queueActionTestHex(4, selected.ID, selected.Revision, 0, 0),
		queueActionTestHex(5, 0, 0, 0, 0),
	} {
		model = assertQueueClick(t, out, model, shown, hits[i].StartX, hits[i].StartY, want)
	}
	model = assertQueueClick(t, out, model, newer, hits[1].StartX, hits[1].StartY,
		queueActionTestHex(2, selected.ID, selected.Revision+1, removed.ID, removed.Revision+1))
	v = model.queueViewport
	model = assertQueueClick(t, out, model, shown, v.box.X, v.box.Y+len(v.header)+1, queueActionTestHex(0, selected.ID, selected.Revision, 0, 0))
	assertQueueClick(t, out, model, shown, v.box.X, v.box.Y+v.box.Height-1, "") // removed row
}

func TestAgentQueueNoSelectedHintEmptyAndAtomicHide(t *testing.T) {
	model := residentModel(t, 12)
	out := make(chan []byte, 64)
	model.out = out
	queue := queueTestFixture()
	queue.Focused = 1
	queue.Hints = []generated.AgentQueueHint{{Action: 2, Key: "p", Label: "put back"}, {Action: 5, Key: "q", Label: "close"}}
	model = commitQueueTestModel(t, model, queue, focusOwnerCommand(0, 15))
	shown := model.View()
	hint := model.zones.Get(agentQueueHintZone(0))
	if hint == nil {
		t.Fatal("row-bound hint was not visible")
	}
	model = assertQueueClick(t, out, model, shown, hint.StartX, hint.StartY, "")

	// With nothing waiting, put back names only the removed message.
	waiting := queue.Pending
	queue.Pending, queue.SelectedID, queue.Summary = nil, 0, "Nothing queued"
	model = commitQueueTestModel(t, model, queue)
	shown = model.View()
	hint = model.zones.Get(agentQueueHintZone(0))
	if hint == nil {
		t.Fatal("put back hint was not visible with nothing waiting")
	}
	model = assertQueueClick(t, out, model, shown, hint.StartX, hint.StartY, queueActionTestHex(2, 0, 0, queue.Removed[0].ID, queue.Removed[0].Revision))
	queue.Pending = waiting

	queue.Pending, queue.Removed, queue.RemovedNote = nil, nil, ""
	queue.Summary = "Queue"
	queue.Hints = queue.Hints[1:]
	queue.Empty = generated.EmptyList{
		Title: "Nothing queued.", Why: "Messages you queue while Minga works wait here.",
		Actions: []generated.EmptyListAction{{ID: "queue_return_to_composer", Key: "↩", Label: "Back to the composer"}},
	}
	model = commitQueueTestModel(t, model, queue)
	shown = model.View()
	for _, text := range []string{"Nothing queued.", "Back to the composer"} {
		if !strings.Contains(ansi.Strip(shown.Content), text) {
			t.Fatalf("missing empty-list text %q", text)
		}
	}
	v := model.queueViewport
	model = assertQueueClick(t, out, model, shown, v.box.X, v.box.Y+len(v.header)+v.emptyActions, queueActionTestHex(6, 0, 0, 0, 0))
	hint = model.zones.Get(agentQueueHintZone(0))
	if hint == nil {
		t.Fatal("close hint was not visible")
	}
	model = assertQueueClick(t, out, model, shown, hint.StartX, hint.StartY, queueActionTestHex(5, 0, 0, 0, 0))

	seq := model.frames.Sequence() + 1
	model = updateQueueTestModel(model, port.PacketMsg{Commands: []protocol.Command{
		beginFrame(seq, model.frames.Sequence()), queueTestCommand(t, generated.GuiAgentQueueFields{}), focusOwnerCommand(0, 2),
	}})
	if model.View().Content != shown.Content {
		t.Fatal("uncommitted hide changed the painted view")
	}
	model = updateQueueTestModel(model, port.PacketMsg{Commands: []protocol.Command{commitFrame(seq)}})
	if model.queueViewport.box.Height != 0 || model.queueScroll.first != 0 || strings.Contains(renderedBody(model), "Nothing queued.") {
		t.Fatal("committed hide retained queue state or pixels")
	}
}

func TestAgentQueueNarrowViewportKeepsComposerAndScrollsLocally(t *testing.T) {
	out := make(chan []byte, 64)
	model := New(29, 10, out)
	chat := protocol.AgentChat{Visible: true, Prompt: "Stay here", PromptVisibleRows: 1, DraftAttachmentOffer: 42}
	model = commitPrompt(t, model, chat, decodedPromptCommand(t, promptRows(chat.Prompt), 0, 0, 0, 0, protocol.Selection{}), 900)
	queue := queueTestFixture()
	queue.Pending = make([]generated.AgentQueueRow, 32)
	for i := range queue.Pending {
		queue.Pending[i] = generated.AgentQueueRow{ID: uint64(i + 1), Revision: 2, Label: fmt.Sprint(i + 1), Preview: fmt.Sprintf("Waiting %02d", i+1)}
	}
	queue.Focused, queue.SelectedID, queue.Summary = 1, 30, "32 queued"
	without := model.agentTranscriptPageSize()
	focus, err := protocol.DecodeCommand([]byte{0xAA, 0, 10, 0, 15, 0, 0, 0, 0, 0, 0, 0, 1})
	if err != nil {
		t.Fatal(err)
	}
	status := protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
		Opcode: generated.OPGuiStatusBar, Status: protocol.StatusBar{
			ContentKind: 1, Agent: &protocol.StatusAgent{}, Filename: "*minga-queue*",
			Left: []protocol.StatusSegment{
				{Name: "mode", Text: "NORMAL"},
				{Name: "filename", Text: "*minga-queue*"},
				{Name: "optional", Text: "This optional segment cannot fit", Drop: 1},
			},
		},
	}}
	model = commitQueueTestModel(t, model, queue, focus, status)
	v := model.queueViewport
	p, ok := model.agentPromptPlacement()
	if !ok || p.rows == 0 || v.bodyRows() <= 0 || v.bodyRows() >= len(queue.Pending) || model.agentTranscriptPageSize() >= without {
		t.Fatalf("bad split: composer=%+v queue=%+v without=%d page=%d", p, v, without, model.agentTranscriptPageSize())
	}
	painted := renderedBody(model)
	if !strings.Contains(painted, chat.Prompt) || !strings.Contains(painted, "Waiting 30") || strings.Contains(painted, "Waiting 01") {
		t.Fatalf("wrong small terminal contents: %q", painted)
	}
	if footer := strings.Split(painted, "\n")[model.layout.footer.Y]; !strings.Contains(footer, "NORMAL") || !strings.Contains(footer, "*minga-queue*") || strings.Contains(footer, "optional") {
		t.Fatalf("narrow agent modeline did not keep the required segments: %q", footer)
	}
	start := model.queueScroll.first
	wheel := tea.MouseWheelMsg{Button: tea.MouseWheelDown, X: v.box.X, Y: v.box.Y}
	drainOutboundPackets(out)
	model = updateQueueTestModel(model, wheel)
	if model.queueScroll.first != start+1 || !model.transcript.pinned || len(drainOutboundPackets(out)) != 0 {
		t.Fatal("queue wheel wasn't independent and local")
	}
	model = commitQueueTestModel(t, model, queue)
	if model.queueScroll.first != start+1 {
		t.Fatal("the same selection snapped back after a new commit")
	}
	queue.SelectedID = 4
	model = commitQueueTestModel(t, model, queue)
	if !strings.Contains(renderedBody(model), "Waiting 04") {
		t.Fatal("newly selected row was not revealed")
	}
}

func TestAgentQueueKeysGoToBEAMAndDoNotScrollTranscript(t *testing.T) {
	model := residentModel(t, 40)
	out := make(chan []byte, 64)
	model.out = out
	chat, _ := model.agentChat()
	chat.DraftAttachmentOffer = 31
	queue := queueTestFixture()
	queue.Focused, queue.SelectedID = 1, queue.Pending[1].ID
	model = commitQueueTestModel(t, model, queue, focusOwnerCommand(0, 15), protocol.Command{Kind: protocol.CommandChrome,
		Chrome: protocol.ChromePayload{Opcode: generated.OPGuiAgentChat, AgentChat: chat}})
	drainOutboundPackets(out)
	for _, key := range []tea.Key{{Code: 'j', Text: "j"}, {Code: 'k', Text: "k"}, {Code: tea.KeyUp}, {Code: tea.KeyDown},
		{Code: 'd', Text: "d"}, {Code: 'd', Text: "d"}, {Code: 'p', Text: "p"}, {Code: 'P', Text: "P"}, {Code: tea.KeyEnter}, {Code: 'q', Text: "q"}} {
		model = updateQueueTestModel(model, tea.KeyPressMsg(key))
		packets := drainOutboundPackets(out)
		if len(packets) != 1 || len(packets[0]) != 10 || packets[0][0] != generated.OPKeyPress {
			t.Fatalf("%v didn't send only an ordinary key_press: %x", key, packets)
		}
		if !model.transcript.pinned || model.transcript.anchor != (transcriptAnchor{}) {
			t.Fatalf("%v changed the resident transcript scroll", key)
		}
	}
}

func TestAgentQueueStoryboardPartsMatchPaintedRows(t *testing.T) {
	model := residentModel(t, 12)
	queue := queueTestFixture()
	queue.Hints = []generated.AgentQueueHint{{Action: 5, Key: "q", Label: "close"}}
	model = commitQueueTestModel(t, model, queue)
	view := model.View()
	buffer := uv.NewScreenBuffer(model.width, model.height)
	buffer.Method = ansi.GraphemeWidth
	uv.NewStyledString(view.Content).Draw(buffer, buffer.Bounds())
	parts := storyboardParts(model, newCellGrid(buffer, model.width, model.height))
	for _, name := range []string{"queue.title", "queue.summary", "queue.hintKey", "queue.hintLabel", "queue.rowLabel", "queue.rowPreview", "queue.removedNote"} {
		found := false
		for _, part := range parts {
			found = found || part.Part == name && !part.Missing && part.Frame[2] > 0
		}
		if !found {
			t.Errorf("did not find %s in %+v", name, parts)
		}
	}
}

func TestAgentQueueSelectedRowWrapsItsPreviewBehindAMarker(t *testing.T) {
	model := residentModel(t, 12)
	out := make(chan []byte, 64)
	model.out = out
	queue := queueTestFixture()
	long := "Then run the session tests, fix what fails, and explain each retry in the changelog entry."
	queue.Pending[0].Preview = long
	queue.Pending[0].Attachments = []generated.AgentQueueAttachment{{Label: "lib/retry.ex"}, {Label: "Image"}}
	queue.Focused, queue.SelectedID = 1, queue.Pending[0].ID
	queue.Hints = []generated.AgentQueueHint{{Action: 1, Key: "dd", Label: "remove"}, {Action: 5, Key: "q", Label: "close"}}
	model = commitQueueTestModel(t, model, queue, focusOwnerCommand(0, 15))
	v := model.queueViewport
	if v.selected != 0 || len(v.selectedText) < 2 {
		t.Fatalf("the selected message did not wrap: %+v", v)
	}
	if got := strings.Join(strings.Fields(strings.Join(v.selectedText, " ")), " "); got != long+" + lib/retry.ex, Image" {
		t.Fatalf("selected text %q is not the selected preview and its attachments", got)
	}
	lines := strings.Split(renderedBody(model), "\n")
	top := v.box.Y + len(v.header)
	first := ansi.Cut(lines[top], v.box.X, v.box.X+v.box.Width)
	if !strings.HasPrefix(first, agentQueueSelectedMarker+"1 ") || strings.Contains(first, "…") {
		t.Fatalf("selected row lacks its marker or is cut off: %q", first)
	}
	next := ansi.Cut(lines[top+len(v.selectedText)], v.box.X, v.box.X+v.box.Width)
	if !strings.HasPrefix(next, " 2 Second to send") || strings.Contains(next, agentQueueSelectedMarker) {
		t.Fatalf("the following row is not an ordinary unmarked row: %q", next)
	}

	// Every line of the wrapped message selects that message; the line after it selects the next one.
	shown := model.View()
	selected, second := queue.Pending[0], queue.Pending[1]
	model = assertQueueClick(t, out, model, shown, v.box.X+3, top+len(v.selectedText)-1, queueActionTestHex(0, selected.ID, selected.Revision, 0, 0))
	assertQueueClick(t, out, model, shown, v.box.X+3, top+len(v.selectedText), queueActionTestHex(0, second.ID, second.Revision, 0, 0))

	// Without focus the row is one line again, and nothing is marked.
	queue.Focused = 0
	model = commitQueueTestModel(t, model, queue, focusOwnerCommand(0, 2))
	if model.queueViewport.selected != -1 || strings.Contains(renderedBody(model), agentQueueSelectedMarker+"1") {
		t.Fatal("an unfocused queue still expanded or marked a row")
	}
}

func TestAgentQueueSelectedMessageKeepsItsLinesAndCountsTheRest(t *testing.T) {
	row := generated.AgentQueueRow{Label: "1", Preview: "def retry do\n  :ok\nend", MoreLines: 9}
	lines := agentQueueSelectedText(row, 40)
	want := []string{"def retry do", "  :ok", "end", "9 more lines"}
	if strings.Join(lines, "|") != strings.Join(want, "|") {
		t.Fatalf("selected text %q, want %q", lines, want)
	}
	// A row that is not selected shows its first line and marks that more follows.
	if got := ansi.Strip(renderAgentQueueRow(row, 40, false, residentModel(t, 12).palette())); !strings.Contains(got, "def retry do …") {
		t.Fatalf("an unselected multi-line row reads %q", got)
	}
}

func TestAgentQueueSelectedMessageStaysWithinItsLineBudget(t *testing.T) {
	row := generated.AgentQueueRow{Label: "1", Preview: strings.Repeat("word ", 60)}
	lines := agentQueueSelectedText(row, 24)
	if len(lines) != agentQueueSelectedMaxLines || !strings.HasSuffix(lines[len(lines)-1], "d…") {
		t.Fatalf("a long message was not capped with an ellipsis: %q", lines)
	}
	for _, line := range lines {
		if width := ansi.StringWidth(line); width > 24-4 {
			t.Fatalf("wrapped line %q is %d cells wide", line, width)
		}
	}
}

func TestSentNowMessageReadsAsYoursInsideMingasReply(t *testing.T) {
	model := residentModel(t, 12)
	message := protocol.AgentChatMessage{ID: 3, Kind: agentKindSentNow, Text: "use :rand"}
	rows := model.renderAgentMessage(message, 40)
	if len(rows) < 2 || !strings.Contains(ansi.Strip(rows[0]), "You ↑ sent now") || !strings.Contains(ansi.Strip(rows[1]), "use :rand") {
		t.Fatalf("sent-now message rendered as %q", rows)
	}
	// It stays in Minga's turn box, where Minga read it, so it is not a new turn of yours.
	if role, ok := agentTurnSpeaker(message); !ok || role != generated.ColorRoleMinga {
		t.Fatalf("sent-now message speaks as %v, %v", role, ok)
	}
}

func TestAgentHeaderShowsTheModelPillInPlaceOfModelAndLevel(t *testing.T) {
	model := residentModel(t, 12)
	chat := protocol.AgentChat{ModelName: "Anthropic:Claude Sonnet 5", ThinkingLevel: "low", ModelPill: "Sonnet 5 · Low"}
	header := ansi.Strip(model.renderAgentHeader(chat, 80))
	if !strings.Contains(header, "Sonnet 5 · Low") || strings.Contains(header, "◌ low") {
		t.Fatalf("header reads %q", header)
	}
}

func TestAgentQueueUnfocusedHeaderVisibilityAndSoftSelection(t *testing.T) {
	model := residentModel(t, 14)
	queue := queueTestFixture()
	queue.Focused = 0
	queue.Removed = nil
	queue.RemovedNote = ""
	model = commitQueueTestModel(t, model, queue)
	if len(model.queueViewport.header) != 0 {
		t.Fatalf("unfocused queue without removals should hide header, got %q", model.queueViewport.header)
	}
	if strings.Contains(renderedBody(model), "Queued") {
		t.Fatalf("unfocused queue header text leaked into body: %q", renderedBody(model))
	}

	// Focusing shows the human title, summary, and soft accent wash on the selected row.
	queue.Focused = 1
	queue.SelectedID = queue.Pending[0].ID
	queue.Hints = []generated.AgentQueueHint{{Action: 5, Key: "q", Label: "close"}}
	model = commitQueueTestModel(t, model, queue, focusOwnerCommand(0, 15))
	if len(model.queueViewport.header) == 0 || !strings.Contains(renderedBody(model), "Queued") {
		t.Fatalf("focused queue did not render its header: %q", renderedBody(model))
	}

	p := model.palette()
	rendered := renderAgentQueueSelectedLine(queue.Pending[0], "First to send", 0, 40, true, p)
	// Must not invert to solid text-colored background with SurfaceAlt text.
	buffer := uv.NewScreenBuffer(40, 1)
	buffer.Method = ansi.GraphemeWidth
	uv.NewStyledString(rendered).Draw(buffer, buffer.Bounds())
	if cell := buffer.CellAt(0, 0); cell == nil || cell.Style.Bg != p.AccentWash() || cell.Style.Fg != p.Accent() {
		t.Fatalf("selected marker cell = %+v, want Bg=%v Fg=%v", cell, p.AccentWash(), p.Accent())
	}
	if cell := buffer.CellAt(3, 0); cell == nil || cell.Style.Bg != p.AccentWash() || cell.Style.Fg != p.Text() {
		t.Fatalf("selected text cell = %+v, want Bg=%v Fg=%v", cell, p.AccentWash(), p.Text())
	}
}
