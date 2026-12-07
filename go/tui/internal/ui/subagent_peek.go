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
	// Budget the essential body rows before fitting any optional sibling chrome.
	editing := pane.Flags&peekEditing != 0
	sending := pane.Flags&peekSending != 0
	frameRows := 0
	if height >= 20 && width >= 3 {
		frameRows = 2
	}
	actionRows := 1 + frameRows
	draftReserve := boolInt((editing || pane.Prompt != "") && height > actionRows)
	transcriptReserve := boolInt(height > actionRows+draftReserve)
	resultReserve := boolInt(pane.Flags&peekHasResult != 0 && height > actionRows+draftReserve+transcriptReserve)
	headerRoom := max(height-actionRows-draftReserve-transcriptReserve-resultReserve, 0)
	closeLabel := "×"
	if inspecting {
		closeLabel = "q Close"
	}
	titleGap := gap(spaceXS)
	// Preserve the short breadcrumb when it fits. When it doesn't, use the
	// available header rows for complete identity rather than cutting both names.
	separator := titleGap + "›" + titleGap
	titleRoom := width - displayWidth(closeLabel) - displayWidth(titleGap)
	childTitle := clipWithEllipsis(sanitizeTerminalText(pane.Title), titleRoom)
	title := childTitle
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
	glyphs := make([]string, 0, len(pane.Siblings))
	selected := 0
	for _, sibling := range pane.Siblings {
		state, ok := generated.SpineStateFromWire(sibling.State)
		if !ok {
			continue
		}
		token := state.Token()
		if pane.Token == sibling.Token {
			selected = len(glyphs)
		}
		glyph := base.Foreground(p.Role(token.Role)).Reverse(pane.Token == sibling.Token).Render(token.Glyph)
		glyphs = append(glyphs, control(protocol.SubagentPeekSibling, sibling.Token, glyph))
	}
	count := fmt.Sprintf("%d of %d", pane.Index, len(pane.Siblings))
	siblingRows := peekSiblingRows(glyphs, gap(spaceXS), count, width)
	var navigation []string
	if inspecting {
		next, prev := "]] Next", "[[ Prev"
		hint := next + gap(spaceXL) + prev
		if displayWidth(hint) > width {
			hint = next + gap(spaceXS) + prev
		}
		canInline := func(rows []string) bool {
			return len(rows)+2 <= headerRoom && displayWidth(rows[len(rows)-1])+spaceXL.cols()+displayWidth(hint) <= width
		}
		if !canInline(siblingRows) && len(siblingRows)+3 > headerRoom {
			packed := peekSiblingRows(glyphs, "", count, width)
			if canInline(packed) {
				siblingRows = packed
			}
		}
		if canInline(siblingRows) {
			siblingRows[len(siblingRows)-1] += gap(spaceXL) + text.Render(hint)
		} else {
			if displayWidth(hint) <= width {
				navigation = []string{line(text.Render(hint))}
			} else {
				navigation = []string{line(text.Render(next)), line(text.Render(prev))}
			}
			siblingRoom := max(headerRoom-2-len(navigation), 0)
			if len(siblingRows) > siblingRoom {
				// The actions must fit even when the sibling strip wraps. Pack its
				// single-cell state marks first, keeping the selected child in view
				// if not even the packed strip can fit. The keys still reach every sibling.
				siblingRows = nil
				if siblingRoom > 0 {
					capacity := max(width*siblingRoom-displayWidth(count)-spaceXS.cols(), 0)
					if capacity < len(glyphs) {
						count = fmt.Sprintf("%d/%d", pane.Index, len(pane.Siblings))
						capacity = max(width*siblingRoom-displayWidth(count)-spaceXS.cols(), 0)
					}
					start := min(max(selected-capacity/2, 0), max(len(glyphs)-capacity, 0))
					siblingRows = peekSiblingRows(glyphs[start:min(start+capacity, len(glyphs))], "", count, width)
				}
			}
		}
	}
	briefLabel := "▸ Brief"
	if pane.Flags&peekBriefOpen != 0 {
		briefLabel = "▾ Brief"
	}
	if inspecting {
		briefLabel += gap(spaceXL) + "za"
	}
	brief := control(protocol.SubagentPeekBrief, "", text.Bold(true).Render(briefLabel))
	if inspecting && headerRoom == len(navigation)+1 && displayWidth(briefLabel)+spaceXS.cols()+displayWidth(closeLabel) <= width {
		// At this height even the title must yield. Keep both exact actions
		// together rather than clipping either of their key/label pairs.
		lines = append(navigation, line(brief+gap(spaceXS)+control(protocol.SubagentPeekClose, "", text.Render(closeLabel))))
	} else {
		lines = append(lines, navigation...)
		for _, row := range siblingRows {
			lines = append(lines, line(row))
		}
		lines = append(lines, line(brief))
	}
	// In inspection, keep the action cues ahead of extra draft lines.
	chromeReserve := 0
	if inspecting {
		chromeReserve = min(len(lines), headerRoom)
	}
	draft := strings.Split(pane.Prompt, "\n")
	draftCount := min(min(len(draft), 3), max(height-actionRows-transcriptReserve-resultReserve-chromeReserve, 0))
	if !editing && pane.Prompt == "" {
		draftCount = 0
	}
	composerWidth := width
	if width > 1 {
		composerWidth--
	}
	if frameRows != 0 {
		composerWidth--
	}
	keyOnBorder := ""
	first := max(min(int(pane.CursorRow)-draftCount+1, len(draft)-draftCount), 0)
	composer := make([]string, 0, draftCount+actionRows)
	composerBase := base.Background(p.AgentCodeSurface())
	composerText := composerBase.Foreground(p.AgentText())
	border := composerBase.Foreground(p.AgentCodeBorder())
	if editing {
		border = border.Foreground(p.FocusBorder(p.AgentCodeBorder()))
	}
	composerLine := func(content string) string {
		return fitAgentTranscriptRow(content, composerWidth, composerBase)
	}
	if !editing && !sending {
		label := "Message this subagent"
		key := ""
		if inspecting {
			key = "i "
		}
		if frameRows != 0 && displayWidth(label) <= composerWidth && displayWidth(key+label) > composerWidth {
			keyOnBorder, key = strings.TrimSpace(key), ""
		}
		if displayWidth(key+label) > composerWidth {
			label = "Message subagent"
		}
		if displayWidth(key+label) > composerWidth {
			label = "Message child"
		}
		if displayWidth(key+label) > composerWidth {
			label = "Message"
		}
		content := composerText.Bold(true).Foreground(p.Accent()).Render(clipWithEllipsis(key+label, composerWidth))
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
			if used >= composerWidth {
				for _, grapheme := range splitGraphemes(before) {
					if used < composerWidth {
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
		if displayWidth("[Send]")+displayWidth(hint) <= composerWidth {
			send += composerText.Render(hint)
		}
		composer = append(composer, composerLine(send))
	}
	if width > composerWidth {
		for i := range composer {
			// The control zones start inside the border, so pointer columns
			// still address bytes in the child draft, not decoration cells.
			composer[i] = border.Render("│") + composer[i]
			if frameRows != 0 {
				composer[i] += border.Render("│")
			}
		}
	}
	if frameRows != 0 {
		top := strings.Repeat("─", composerWidth)
		if keyOnBorder != "" {
			label := " " + keyOnBorder + " "
			top = label + strings.Repeat("─", composerWidth-displayWidth(label))
		}
		composer = append([]string{border.Render("╭" + top + "╮")}, composer...)
		composer = append(composer, border.Render("╰"+strings.Repeat("─", composerWidth)+"╯"))
	}
	chromeBudget := height - len(composer) - transcriptReserve - resultReserve
	identityRows := 1
	// Keep existing compact action budgets, but spend surplus rows on the
	// complete child name first, then the parent breadcrumb. The Brief holds
	// the exact title even when an extremely long name cannot fit here.
	if extra := chromeBudget - len(lines) - boolInt(status != "") - resultReserve - 1; extra > 0 && len(lines) > 0 {
		fullTitle := sanitizeTerminalText(pane.Title)
		fullParent := sanitizeTerminalText(pane.Parent)
		if displayWidth(fullTitle)+displayWidth(closeLabel)+displayWidth(titleGap) > width {
			titleRows := agentWrappedText(fullTitle, width)
			identity := make([]string, 0, len(titleRows)+1)
			for _, row := range titleRows {
				identity = append(identity, text.Bold(true).Render(row))
			}
			last := len(identity) - 1
			close := control(protocol.SubagentPeekClose, "", text.Render(closeLabel))
			if displayWidth(identity[last])+displayWidth(titleGap)+displayWidth(closeLabel) <= width {
				identity[last] += titleGap + close
			} else {
				identity = append(identity, close)
			}
			if len(identity)-1 <= extra {
				for i := range identity {
					identity[i] = line(identity[i])
				}
				lines = append(identity, lines[1:]...)
				identityRows = len(identity)
				extra -= len(identity) - 1
			}
		}
		if fullParent != "" && displayWidth(fullParent+separator+fullTitle)+displayWidth(closeLabel)+displayWidth(titleGap) > width {
			parentRows := agentWrappedText(fullParent, width)
			last := len(parentRows) - 1
			if displayWidth(parentRows[last]+" ›") <= width {
				parentRows[last] += " ›"
			}
			if len(parentRows) <= extra {
				identity := make([]string, 0, len(parentRows))
				for _, row := range parentRows {
					identity = append(identity, line(base.Foreground(p.Muted()).Render(row)))
				}
				// The child-only first line avoids showing the parent twice.
				if identityRows == 1 {
					lines[0] = line(text.Bold(true).Render(childTitle) + titleGap + control(protocol.SubagentPeekClose, "", text.Render(closeLabel)))
				}
				lines = append(identity, lines...)
				identityRows += len(identity)
			}
		}
	}
	// The status and Result heading yield before the existing action rows.
	resultHeading := resultReserve > 0 && chromeBudget > 0 && (!inspecting || chromeBudget > len(lines))
	if status != "" && chromeBudget-boolInt(resultHeading) > len(lines) {
		lines = append(lines[:identityRows], append([]string{status}, lines[identityRows:]...)...)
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
			brief := m.peekDetail(agentWrappedText(pane.Brief, width), peekBriefScrollZone, count, m.peekBriefOffset, text, line)
			lines = append(lines, brief...)
			remaining -= len(brief)
		}
	}
	if inspect {
		lines = append(lines, line(control(protocol.SubagentPeekInspect, "", text.Bold(true).Render("So far"))))
	}
	footer := make([]string, 0, remaining+len(composer))
	if resultReserve > 0 {
		rows := agentWrappedText(pane.Result, width)
		count := min(peekResultRows(height), resultReserve+remaining)
		if resultHeading {
			heading := text.Bold(true).Render("Result")
			hint := gap(spaceXL) + "PgUp/PgDn"
			if inspecting && m.peekTranscript != nil && len(rows) > count && displayWidth(heading+hint) <= width {
				heading += base.Foreground(p.Muted()).Render(hint)
			}
			footer = append(footer, line(heading))
		}
		resultStyle := text.Background(p.blendSlots(themeAgentPanelBG, byte(generated.ColorRoleDone), .12))
		resultLine := func(content string) string { return fitAgentTranscriptRow(content, width, resultStyle) }
		footer = append(footer, m.peekDetail(rows, peekResultScrollZone, count, m.peekResultOffset, resultStyle, resultLine)...)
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

// Fit whole clickable marks, then the sibling count, without clipping a mark.
func peekSiblingRows(glyphs []string, spacing, count string, width int) []string {
	var rows []string
	var row strings.Builder
	used := 0
	spacingColumns := displayWidth(spacing)
	flush := func() {
		rows = append(rows, row.String())
		row.Reset()
		used = 0
	}
	for _, glyph := range glyphs {
		columns := displayWidth(glyph)
		if used != 0 && used+spacingColumns+columns > width {
			flush()
		}
		if used != 0 {
			row.WriteString(spacing)
			used += spacingColumns
		}
		row.WriteString(glyph)
		used += columns
	}
	countGap := gap(spaceXS)
	if used != 0 && used+displayWidth(countGap)+displayWidth(count) > width {
		flush()
	}
	if used != 0 {
		row.WriteString(countGap)
	}
	row.WriteString(count)
	flush()
	return rows
}

// Leave most of the pane for the transcript and composer, but give a wrapped
// result enough rows to read a short report without scrolling.
func peekResultRows(height int) int {
	return max(height/3, 1)
}

func (m Model) peekDetail(rows []string, zone string, count, offset int, style lipgloss.Style, line func(string) string) []string {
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

// Page keys read the result when the painted result has overflow. Ordinary
// transcript navigation (j/k, C-u/C-d) remains available.
func (m *Model) scrollPeekResultKey(pane generated.SubagentPeekPane, msg tea.KeyPressMsg) bool {
	if m.zones == nil || msg.Mod != 0 {
		return false
	}
	zone := m.zones.Get(peekResultScrollZone)
	if zone == nil {
		return false
	}
	count := zone.EndY - zone.StartY + 1
	rows := count
	switch msg.Code {
	case tea.KeyPgUp:
		rows = -rows
	case tea.KeyPgDown:
	default:
		return false
	}
	m.scrollPeekDetail(pane.Result, m.peekBodyRect(pane.PeekRect).Width, count, rows, &m.peekResultOffset)
	return true
}

func (m *Model) scrollPeekDetail(body string, width, count, rows int, offset *int) {
	last := max(len(agentWrappedText(body, width))-count, 0)
	*offset = min(max(min(*offset, last)+rows, 0), last)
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
				m.scrollPeekDetail(detail.body, box.Width, count, rows, detail.offset)
				return true
			}
		}
	}
	m.peekTranscript.scrollBy(rows)
	return true
}
