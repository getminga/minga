package ui

import (
	"fmt"
	"strconv"
	"strings"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

const (
	peekFocused = 1 << iota
	peekEditing
	peekBriefOpen
	peekSending
	peekHasResult
)

const peekZonePrefix = "agent:peek:"

const peekBriefScrollZone = "agent:peek-brief-body"
const peekResultScrollZone = "agent:peek-result-body"

type peekTranscriptFrame struct {
	token string
	store *residentTranscript
	plan  *transcriptPlan
}

// The parent and child may use the same epoch and message IDs. Only the
// committed child token can carry its store forward into the next frame.
func (m *Model) preparePeekTranscript(commands []protocol.Command, keyframe bool) (peekTranscriptFrame, transcriptDropReason) {
	token := m.peekToken
	if keyframe {
		token = ""
	}
	for _, cmd := range commands {
		if cmd.Kind == protocol.CommandChrome && cmd.Chrome.Opcode == generated.OPGuiSubagentPeek {
			token = ""
			if panes := cmd.Chrome.SubagentPeek.Panes; len(panes) != 0 {
				token = panes[0].Token
			}
		}
	}
	frame := peekTranscriptFrame{token: token}
	if token != "" {
		if token == m.peekToken && !keyframe {
			frame.store = m.peekTranscript
		} else {
			frame.store = newResidentTranscript()
		}
	}
	for _, cmd := range commands {
		if cmd.Kind != protocol.CommandChrome || cmd.Chrome.Opcode != generated.OPGuiSubagentPeekTranscript {
			continue
		}
		if frame.store == nil {
			return peekTranscriptFrame{}, transcriptDroppedDesync
		}
		if frame.plan == nil {
			frame.plan = frame.store.prepare()
		}
		if reason := frame.plan.apply(cmd.Chrome.AgentTranscript); reason != transcriptApplied {
			return peekTranscriptFrame{}, reason
		}
	}
	return frame, transcriptApplied
}

func (m *Model) commitPeekTranscript(frame peekTranscriptFrame) {
	if frame.plan != nil {
		frame.plan.commit()
	}
	if frame.store != m.peekTranscript {
		m.peekBriefOffset, m.peekResultOffset = 0, 0
		m.peekRenderer = nil
		if frame.store != nil {
			m.peekRenderer = newAgentTranscriptRenderer()
		}
	}
	m.peekTranscript, m.peekToken = frame.store, frame.token
}

func (m *Model) reconcilePeekMetadata(peek generated.GuiSubagentPeekFields) {
	m.peekHitRevision++
	m.peekSteps = nil
	if len(peek.Steps) == 0 {
		m.peekSelected = ""
		return
	}
	m.peekSteps = make(map[uint32]generated.SubagentPeekStep, len(peek.Steps))
	selected := false
	for _, step := range peek.Steps {
		m.peekSteps[step.EntryID] = step
		selected = selected || step.Token == m.peekSelected
	}
	if !selected {
		m.peekSelected = ""
	}
}

func (m Model) subagentPeek() generated.GuiSubagentPeekFields {
	return m.chrome[generated.OPGuiSubagentPeek].SubagentPeek
}

func (m Model) focusedSubagentPeek() (generated.SubagentPeekPane, bool) {
	if panes := m.subagentPeek().Panes; len(panes) != 0 {
		return panes[0], panes[0].Flags&peekFocused != 0
	}
	return generated.SubagentPeekPane{}, false
}

func peekZone(action protocol.SubagentPeekAction, window uint16, displayed, target string) string {
	return fmt.Sprintf("%s%d:%d:%s:%s", peekZonePrefix, action, window, displayed, target)
}

func peekZonePacket(id string, column uint32, pane generated.SubagentPeekPane) []byte {
	var row uint32
	identity, ok := strings.CutPrefix(id, peekZonePrefix)
	if !ok {
		return nil
	}
	parts := strings.SplitN(identity, ":", 4)
	if len(parts) != 4 {
		return nil
	}
	action, actionErr := strconv.ParseUint(parts[0], 10, 8)
	window, windowErr := strconv.ParseUint(parts[1], 10, 16)
	if actionErr != nil || windowErr != nil {
		return nil
	}
	kind := protocol.SubagentPeekAction(action)
	target := parts[3]
	if kind == protocol.SubagentPeekCompose && target == "focus" {
		if pane.Token != parts[2] {
			return nil
		}
		row, column, target = pane.CursorRow, pane.CursorColumn, ""
	} else if kind == protocol.SubagentPeekCompose {
		line, start, ok := strings.Cut(target, "/")
		n, rowErr := strconv.ParseUint(line, 10, 32)
		offset, offsetErr := strconv.ParseUint(start, 10, 32)
		if !ok || rowErr != nil || offsetErr != nil || pane.Token != parts[2] {
			return nil
		}
		lines := strings.Split(pane.Prompt, "\n")
		if n >= uint64(len(lines)) || offset > uint64(len(lines[n])) {
			return nil
		}
		row, target = uint32(n), ""
		column = uint32(offset) + peekDraftByteAtCell(lines[n][offset:], int(column))
	} else {
		row, column = 0, 0
	}
	return protocol.EncodeGUISubagentPeekAction(kind, uint16(window), parts[2], target, row, column)
}

func peekDraftByteAtCell(text string, target int) uint32 {
	cell, offset := 0, uint32(0)
	for _, grapheme := range splitGraphemes(text) {
		cell += max(displayWidth(grapheme), 1)
		if target < cell {
			return offset
		}
		offset += uint32(len(grapheme))
	}
	return offset
}

func (m Model) presentedSubagentPeekHandler(layers []*lipgloss.Layer) func(tea.MouseClickMsg) {
	if len(m.peekSteps) == 0 || !m.agentChatVisible() || m.pickerVisible() || m.whichKeyVisible() {
		return nil
	}
	zones, claim := m.zones.zones, m.presentedClick
	var pane generated.SubagentPeekPane
	if panes := m.subagentPeek().Panes; len(panes) != 0 {
		pane = panes[0]
	}
	return func(click tea.MouseClickMsg) {
		if !m.layout.body.Contains(click.X, click.Y) {
			return
		}
		for _, layer := range layers {
			if bounds := (uiRect{X: layer.GetX(), Y: layer.GetY(), Width: layer.Width(), Height: layer.Height()}); bounds.Contains(click.X, click.Y) {
				return
			}
		}
		for id, zone := range zones {
			if strings.HasPrefix(id, peekZonePrefix) && zone.InBounds(click) {
				claim.claimed = true
				claim.packet = peekZonePacket(id, uint32(click.X-zone.StartX), pane)
				return
			}
		}
	}
}

func (m *Model) peekParentKey(chat protocol.AgentChat, msg tea.KeyPressMsg) ([]byte, bool) {
	if !chat.Visible || chat.InputFocused || len(m.peekSteps) == 0 || m.zones == nil {
		return nil, false
	}
	key := msg.Key()
	if key.Mod != 0 || (key.Code != tea.KeyTab && key.Code != tea.KeyEnter && key.Code != tea.KeyKpEnter) {
		return nil, false
	}
	parent := m.subagentPeek().ParentWindowID
	firstRow, nextRow, selectedRow := m.height, m.height, -1
	var first, next string
	for _, step := range m.peekSteps {
		id := peekZone(protocol.SubagentPeekStarted, parent, "", step.Token)
		zone := m.zones.Get(id)
		if zone == nil {
			continue
		}
		if step.Token == m.peekSelected {
			if key.Code != tea.KeyTab {
				offer := ""
				if chat.DraftAttachmentOffer != 0 {
					offer = strconv.FormatUint(chat.DraftAttachmentOffer, 10)
				}
				return protocol.EncodeGUISubagentPeekAction(protocol.SubagentPeekStartedKey, parent, offer, step.Token, 0, 0), true
			}
			selectedRow = zone.StartY
		}
		if zone.StartY < firstRow {
			firstRow, first = zone.StartY, step.Token
		}
	}
	if key.Code != tea.KeyTab || first == "" {
		return nil, false
	}
	for _, step := range m.peekSteps {
		zone := m.zones.Get(peekZone(protocol.SubagentPeekStarted, parent, "", step.Token))
		if zone != nil && zone.StartY > selectedRow && zone.StartY < nextRow {
			nextRow, next = zone.StartY, step.Token
		}
	}
	if next == "" {
		next = first
	}
	m.peekSelected = next
	return nil, true
}

func (m Model) peekStepLine(message protocol.AgentChatMessage, width int) (string, bool) {
	step, ok := m.peekSteps[message.ID]
	if !ok || m.zones == nil {
		return "", false
	}
	glyph, colour := m.agentToolStepMark(message)
	p := m.palette()
	lead := " " + glyph + " "
	available := max(width-displayWidth(lead), 0)
	label := sanitizeTerminalText(step.Label)
	report := ""
	if step.Report != "" {
		candidate := " · " + sanitizeTerminalText(step.Report)
		if displayWidth(label)+displayWidth(candidate) <= available {
			report = candidate
		}
	}
	label = m.fitPeekStepLabel(step, available)
	if displayWidth(label)+displayWidth(report) > available {
		report = ""
	}
	base := lipgloss.NewStyle().Background(p.AgentPanel())
	link := base.Foreground(p.AgentText()).Underline(true)
	if step.Token == m.peekSelected {
		link = link.Reverse(true)
	}
	id := peekZone(protocol.SubagentPeekStarted, m.subagentPeek().ParentWindowID, "", step.Token)
	return fitAgentTranscriptRow(base.Foreground(colour).Render(lead)+m.zones.Mark(id, link.Render(label))+base.Foreground(p.AgentText()).Render(report), width, base), true
}

// Give the name the entire label budget before shortening it. If peers still
// collide, show the distinguishing end of the name when possible, otherwise
// distinguish them by the committed step order without changing their tokens.
func (m Model) fitPeekStepLabel(step generated.SubagentPeekStep, width int) string {
	if width <= 0 {
		return ""
	}
	fit := func(value string) string {
		label := sanitizeTerminalText(value)
		if displayWidth(label) > width {
			label = strings.TrimPrefix(label, "Started ")
		}
		return clipWithEllipsis(label, width)
	}
	label := fit(step.Label)
	steps := m.subagentPeek().Steps
	ordinal := 0
	collides := false
	for index, peer := range steps {
		if peer.EntryID == step.EntryID {
			ordinal = index + 1
		} else if fit(peer.Label) == label {
			collides = true
		}
	}
	if !collides {
		return label
	}
	tail := func(value string) string {
		name := strings.TrimPrefix(sanitizeTerminalText(value), "Started ")
		if displayWidth(name) <= width {
			return name
		}
		clusters := splitGraphemes(name)
		cells := displayWidth("…")
		first := len(clusters)
		for first > 0 && cells+displayWidth(clusters[first-1]) <= width {
			first--
			cells += displayWidth(clusters[first])
		}
		return "…" + strings.Join(clusters[first:], "")
	}
	end := tail(step.Label)
	for _, peer := range steps {
		if peer.EntryID != step.EntryID && (fit(peer.Label) == end || tail(peer.Label) == end) {
			prefix := fmt.Sprintf("[%d] ", ordinal)
			if displayWidth(prefix) > width {
				return clipWithEllipsis(strconv.Itoa(ordinal), width)
			}
			return prefix + clipWithEllipsis(strings.TrimPrefix(sanitizeTerminalText(step.Label), "Started "), width-displayWidth(prefix))
		}
	}
	return end
}

func (m Model) parentAgentBody() uiRect {
	for _, placement := range m.surfacePlacements {
		if placement.SurfaceID == surfaceIDConversation {
			return m.peekBodyRect(placement.Rect)
		}
	}
	return uiRect{}
}

func (m Model) peekBodyRect(rect generated.Rect) uiRect {
	col, row := int(rect.Col), int(rect.Row)
	screen := m.layout.body.screenRect(rect)
	return uiRect{X: col, Y: row, Width: screen.Width, Height: screen.Height}
}

func (m Model) renderSubagentPeek(pane generated.SubagentPeekPane, width, height int) []string {
	if width <= 0 || height <= 0 {
		return nil
	}
	p := m.palette()
	base := lipgloss.NewStyle().Background(p.AgentPanel())
	text := base.Foreground(p.AgentText())
	line := func(content string) string { return fitAgentTranscriptRow(content, width, base) }
	control := func(action protocol.SubagentPeekAction, token, label string) string {
		if m.zones == nil {
			return label
		}
		return m.zones.Mark(peekZone(action, pane.WindowID, pane.Token, token), label)
	}
	inspecting := pane.Flags&(peekFocused|peekEditing) == peekFocused
	closeLabel := "×"
	if inspecting {
		closeLabel = "q Close"
	}
	titleGap := gap(spaceXS)
	separator := titleGap + "›" + titleGap
	titleRoom := width - displayWidth(closeLabel) - displayWidth(titleGap)
	title := clipWithEllipsis(sanitizeTerminalText(pane.Title), titleRoom)
	if parentRoom := titleRoom - displayWidth(title) - displayWidth(separator); parentRoom > 1 && pane.Parent != "" {
		title = clipWithEllipsis(sanitizeTerminalText(pane.Parent), parentRoom) + separator + title
	}
	close := control(protocol.SubagentPeekClose, "", text.Render(closeLabel))
	if title != "" {
		close = text.Bold(true).Render(title) + titleGap + close
	}
	lines := []string{line(close)}
	status := ""
	state, ok := generated.SpineStateFromWire(pane.State)
	if ok {
		token := state.Token()
		mark := base.Foreground(p.Role(token.Role)).Render(token.Glyph)
		status = line(mark + text.Render(clipWithEllipsis(" "+token.Word+" · "+pane.Elapsed, width-displayWidth(mark))))
	}
	var siblings strings.Builder
	used := 0
	flushSiblings := func() {
		lines = append(lines, line(siblings.String()))
		siblings.Reset()
		used = 0
	}
	for _, sibling := range pane.Siblings {
		state, ok := generated.SpineStateFromWire(sibling.State)
		if !ok {
			continue
		}
		token := state.Token()
		columns := displayWidth(token.Glyph)
		if used != 0 && used+columns+1 > width {
			flushSiblings()
		}
		glyph := base.Foreground(p.Role(token.Role)).Reverse(pane.Token == sibling.Token).Render(token.Glyph)
		siblings.WriteString(control(protocol.SubagentPeekSibling, sibling.Token, glyph))
		siblings.WriteByte(' ')
		used += columns + 1
	}
	count := fmt.Sprintf("%d of %d", pane.Index, len(pane.Siblings))
	if used != 0 && used+len(count) > width {
		flushSiblings()
	}
	siblings.WriteString(count)
	if inspecting {
		hint := "]] Next" + gap(spaceXL) + "[[ Prev"
		if used+len(count)+spaceXL.cols()+displayWidth(hint) <= width {
			siblings.WriteString(gap(spaceXL) + text.Render(hint))
		} else {
			// Reuse the status row when the sibling strip cannot fit its keys.
			status = ""
			lines = append(lines, line(text.Render(hint)))
		}
	}
	flushSiblings()
	briefLabel := "▸ Brief" + gap(spaceXL) + "za"
	if pane.Flags&peekBriefOpen != 0 {
		briefLabel = "▾ Brief" + gap(spaceXL) + "za"
	}
	lines = append(lines, line(control(protocol.SubagentPeekBrief, "", text.Bold(true).Render(briefLabel))))
	// Reserve the cursor row, action, transcript and a result body row before
	// spending any remaining height on more draft rows or optional chrome.
	// In inspection, keep the action cues ahead of extra draft lines.
	editing := pane.Flags&peekEditing != 0
	sending := pane.Flags&peekSending != 0
	actionRows := 1
	draftReserve := boolInt((editing || pane.Prompt != "") && height > actionRows)
	transcriptReserve := boolInt(height > actionRows+draftReserve)
	resultReserve := boolInt(pane.Flags&peekHasResult != 0 && height > actionRows+draftReserve+transcriptReserve)
	chromeReserve := 0
	if inspecting {
		chromeReserve = min(len(lines), max(height-actionRows-draftReserve-transcriptReserve-resultReserve, 0))
	}
	draft := strings.Split(pane.Prompt, "\n")
	draftCount := min(min(len(draft), 3), max(height-actionRows-transcriptReserve-resultReserve-chromeReserve, 0))
	if !editing && pane.Prompt == "" {
		draftCount = 0
	}
	first := max(min(int(pane.CursorRow)-draftCount+1, len(draft)-draftCount), 0)
	composer := make([]string, 0, draftCount+actionRows)
	composerBase := base.Background(p.AgentCodeSurface())
	composerText := composerBase.Foreground(p.AgentText())
	composerLine := func(content string) string { return fitAgentTranscriptRow(content, width, composerBase) }
	if !editing && !sending {
		label := "Message this subagent"
		key := ""
		if inspecting {
			key = "i "
		}
		if displayWidth(key+label) > width {
			label = "Message subagent"
		}
		if displayWidth(key+label) > width {
			label = "Message child"
		}
		content := composerText.Bold(true).Foreground(p.Accent()).Render(clipWithEllipsis(key+label, width))
		composer = append(composer, control(protocol.SubagentPeekCompose, "focus", composerLine(content)))
	}
	for index, row := range draft[first : first+draftCount] {
		start := 0
		var content string
		switch {
		case editing && first+index == int(pane.CursorRow):
			cursor := min(int(pane.CursorColumn), len(row))
			before, after := row[:cursor], row[cursor:]
			used := displayWidth(before)
			if used >= width {
				for _, grapheme := range splitGraphemes(before) {
					if used < width {
						break
					}
					start += len(grapheme)
					used -= displayWidth(grapheme)
				}
			}
			caret := " "
			if rest := splitGraphemes(after); len(rest) != 0 {
				caret = rest[0]
				after = after[len(caret):]
			}
			content = composerText.Render(before[start:]) + composerText.Reverse(true).Render(caret) + composerText.Render(after)
		default:
			content = composerText.Render(row)
		}
		composer = append(composer, control(protocol.SubagentPeekCompose, fmt.Sprintf("%d/%d", first+index, start), composerLine(content)))
	}
	if pane.Flags&peekSending != 0 {
		composer = append(composer, composerLine(composerText.Render("Sending…")))
	} else if editing {
		send := control(protocol.SubagentPeekSubmit, "", composerText.Foreground(p.Accent()).Bold(true).Render("[Send]"))
		hint := gap(spaceXL) + "Esc · inspect"
		if displayWidth("[Send]")+displayWidth(hint) <= width {
			send += composerText.Render(hint)
		}
		composer = append(composer, composerLine(send))
	}
	chromeBudget := height - len(composer) - transcriptReserve - resultReserve
	// The status and Result heading yield before the existing action rows.
	resultHeading := resultReserve > 0 && chromeBudget > 0 && (!inspecting || chromeBudget > len(lines))
	if status != "" && chromeBudget-boolInt(resultHeading) > len(lines) {
		lines = append(lines[:1], append([]string{status}, lines[1:]...)...)
	}
	chromeBudget -= boolInt(resultHeading)
	lines = takeLines(lines, chromeBudget)
	remaining := chromeBudget - len(lines)
	inspect := remaining > 0
	if inspect {
		remaining--
	}
	showNotice := pane.Notice != "" && remaining > 0
	if showNotice {
		remaining--
	}
	if pane.Flags&peekBriefOpen != 0 {
		count := min(max(height/3-4, 1), remaining)
		if count > 0 {
			brief := m.peekDetail(pane.Brief, peekBriefScrollZone, width, count, m.peekBriefOffset, text, line)
			lines = append(lines, brief...)
			remaining -= len(brief)
		}
	}
	if inspect {
		lines = append(lines, line(control(protocol.SubagentPeekInspect, "", text.Bold(true).Render("So far"))))
	}
	footer := make([]string, 0, remaining+len(composer))
	if resultHeading {
		footer = append(footer, line(text.Bold(true).Render("Result")))
	}
	if resultReserve > 0 {
		footer = append(footer, m.peekDetail(pane.Result, peekResultScrollZone, width, min(peekResultRows(height), resultReserve+remaining), m.peekResultOffset, text, line)...)
	}
	if showNotice {
		footer = append(footer, line(text.Render(clipWithEllipsis(pane.Notice, width))))
	}
	footer = append(footer, composer...)
	budget := height - len(lines) - len(footer)
	if m.peekRenderer != nil {
		// Child rows may contain controls for its own runtime. No parent control
		// markers may escape from the child renderer.
		m.zones = nil
		lines = append(lines, m.peekRenderer.render(m, m.peekTranscript, budget, width)...)
	}
	for len(lines)+len(footer) < height {
		lines = append(lines, line(""))
	}
	return append(lines, footer...)
}

// Leave most of the pane for the transcript and composer, but give a wrapped
// result enough rows to read a short report without scrolling.
func peekResultRows(height int) int {
	return max(height/3, 1)
}

func (m Model) peekDetail(body, zone string, width, count, offset int, style lipgloss.Style, line func(string) string) []string {
	rows := agentWrappedText(body, width)
	from := min(offset, max(len(rows)-count, 0))
	lines := make([]string, 0, min(len(rows), count))
	for _, row := range rows[from:min(from+count, len(rows))] {
		lines = append(lines, line(style.Render(row)))
	}
	if m.zones != nil && len(rows) > count {
		// Mark the whole visible rectangle, not only the last row with this zone ID.
		lines = strings.Split(m.zones.Mark(zone, strings.Join(lines, "\n")), "\n")
	}
	return lines
}

func (m *Model) scrollSubagentPeek(msg tea.MouseMsg, rows int) bool {
	if m.peekTranscript == nil || m.editorTextOccluded(msg.Mouse().X, msg.Mouse().Y) {
		return false
	}
	panes := m.subagentPeek().Panes
	if len(panes) == 0 {
		return false
	}
	box := m.layout.body.screenRect(panes[0].PeekRect)
	mouse := msg.Mouse()
	if !box.Contains(mouse.X, mouse.Y) {
		return false
	}
	if m.zones != nil {
		for _, detail := range [...]struct {
			zone, body string
			offset     *int
		}{
			{peekBriefScrollZone, panes[0].Brief, &m.peekBriefOffset},
			{peekResultScrollZone, panes[0].Result, &m.peekResultOffset},
		} {
			if zone := m.zones.Get(detail.zone); zone.InBounds(msg) {
				// The painted rectangle is the actual detail budget, including
				// any reduction when the draft or header needs more rows.
				count := zone.EndY - zone.StartY + 1
				last := max(len(agentWrappedText(detail.body, box.Width))-count, 0)
				*detail.offset = min(max(min(*detail.offset, last)+rows, 0), last)
				return true
			}
		}
	}
	m.peekTranscript.scrollBy(rows)
	return true
}
