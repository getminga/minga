package ui

import (
	"hash/maphash"
	"strconv"
	"strings"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	"github.com/getminga/minga/go/internal/protocol"
)

// agentComposerPlacement is the one physical transform used for drawing, pointer input, fit observations and the terminal insertion cursor.
type agentComposerPlacement struct {
	row, col, width, rows                       int
	maxRows, height, border, prefix, innerWidth int
	controlsRow                                 int
	controls                                    agentComposerControlLayout
	compactHintRow                              bool
}

func agentPanelHeaderRows(limit int) int {
	if limit <= 2 {
		return 0
	}
	return 1
}

func agentComposerAllocation(chat protocol.AgentChat, width, budget int) agentComposerPlacement {
	p := agentComposerPlacement{}
	if chat.Lifecycle != protocol.AgentChatConversation {
		if chat.PromptVisibleRows == 0 {
			return p
		}
		budget--
	}
	if budget <= 0 {
		return p
	}
	if budget >= 4 && width >= 4 {
		p.border = 1
	}
	p.innerWidth = max(width-2*p.border, 1)
	p.controls = layoutAgentComposerControls(chat, p.innerWidth, 1)
	// When labels need more room, spend the frame's border rows rather than
	// permanently taking another row from the transcript.
	if p.controls.compact {
		p.border = 0
		p.innerWidth = max(width, 1)
		// With only three rows, keep a draft and both action rows. Otherwise
		// leave at least one row for the transcript.
		maxControls := max(min(budget-2, 3), 1)
		if budget == 3 {
			maxControls = 2
		}
		p.controls = layoutAgentComposerControls(chat, p.innerWidth, maxControls)
		// A second controls row can use one border row; use the other
		// for remaining whole hints at the same total height.
		if budget >= 4 && p.controls.rows < 3 {
			hints := agentComposerKeyHints(chat)
			for row := range p.controls.rows {
				used := 0
				for _, part := range p.controls.parts {
					if part.label != "" && part.row == row {
						used = max(used, part.col+lipgloss.Width(part.label))
					}
				}
				_, hints = fitAgentComposerHints(strings.Repeat(" ", used), hints, p.innerWidth)
			}
			line, _ := fitAgentComposerHints("", hints, p.innerWidth)
			p.compactHintRow = line != ""
		}
	}
	if p.innerWidth >= 24 {
		p.prefix = lipgloss.Width(" ❯ " + agentPromptModeName(chat.PromptVimMode) + gap(spaceXL))
	} else if p.innerWidth >= 4 {
		p.prefix = 1
	}
	padding := 0
	if p.innerWidth-p.prefix >= 2 {
		padding = 1
	}
	p.width = max(p.innerWidth-p.prefix-padding, 1)
	p.maxRows = max(budget-2*p.border-p.controls.rows, 0)
	if p.compactHintRow {
		p.maxRows = max(p.maxRows-1, 0)
	}
	p.rows = min(max(int(chat.PromptVisibleRows), 1), p.maxRows)
	p.height = p.rows + 2*p.border + p.controls.rows
	if p.compactHintRow {
		p.height++
	}
	p.row, p.col = p.border, p.border+p.prefix
	p.controlsRow = p.border + p.rows
	return p
}

func (m Model) agentPromptPlacement() (agentComposerPlacement, bool) {
	chat, ok := m.agentChat()
	body := m.parentAgentBody()
	if !ok || !chat.Visible || body.Height <= 0 || body.Width <= 0 {
		return agentComposerPlacement{}, false
	}
	limit := body.Height
	width := max(body.Width-2, 1)
	p := agentComposerAllocation(chat, width, m.agentComposerBudget(chat, limit-agentPanelHeaderRows(limit)))
	if p.height == 0 {
		return p, false
	}
	// The main column bottom-aligns its complete composer after allocating the transcript.
	// The outer chat body contributes a one-cell left inset.
	p.row += body.Y + limit - p.height
	p.controlsRow += body.Y + limit - p.height
	p.col += body.X
	if body.Width > 1 {
		p.col++
	}
	return p, true
}

func (m Model) renderAgentComposerWithLimit(chat protocol.AgentChat, width, budget int) []string {
	placement := agentComposerAllocation(chat, width, budget)
	if placement.height == 0 {
		return nil
	}
	p := m.palette()
	// Everything inside the frame is the editor background, the colour the terminal shows behind the prompt's text.
	// Only the border changes with the mode.
	bg := m.editorBackground()
	border := lipgloss.NewStyle().Foreground(p.AgentInputBorder()).Background(bg)
	base := lipgloss.NewStyle().Background(bg).Width(max(width, 1))
	lines := make([]string, 0, placement.height)
	if placement.border != 0 {
		title := " " + agentComposerTitle(chat) + " "
		rounded := lipgloss.RoundedBorder()
		title = fit(title, max(width-lipgloss.Width(rounded.TopLeft+rounded.TopRight), 0))
		lines = append(lines, base.Render(border.Render(rounded.TopLeft+title+strings.Repeat(rounded.Top, max(width-lipgloss.Width(rounded.TopLeft+title+rounded.TopRight), 0))+rounded.TopRight)))
	}
	window, committed := m.frames.Windows[protocol.AgentPromptWindowID]
	start := m.presentationSourceStart(window, placement.rows)
	var painted presentedRows
	if committed {
		painted = m.windowVisibleRows(window, start, placement.rows)
	}
	for index := range placement.rows {
		prefix := strings.Repeat(" ", placement.prefix)
		if index == 0 && placement.prefix > 1 {
			prefix = lipgloss.NewStyle().Bold(true).Foreground(p.Accent()).Background(bg).Render(" ❯ " + agentPromptModeName(chat.PromptVimMode) + gap(spaceXL))
		}
		text := ""
		if committed {
			if row, ok := painted.row(index); ok {
				text = m.renderRowAt(window, row, painted.index(index), index, placement.width, false, 0, nil, "")
				if index == 0 && row.Text == "" && chat.Prompt == "" {
					text = lipgloss.NewStyle().Foreground(p.AgentInputPlaceholder()).Background(bg).Italic(true).Render(agentComposerPlaceholder(chat, placement.width))
				}
			}
		}
		inner := lipgloss.NewStyle().Background(bg).Width(placement.innerWidth).Render(fitStyled(prefix+text, placement.innerWidth))
		if placement.border != 0 {
			inner = border.Render("│") + inner + border.Render("│")
		}
		lines = append(lines, base.Render(fitStyled(inner, width)))
	}
	hints := agentComposerKeyHints(chat)
	for index := range placement.controls.rows {
		var label string
		for _, part := range placement.controls.parts {
			if part.label == "" || part.row != index {
				continue
			}
			gapWidth := part.col - lipgloss.Width(label)
			if gapWidth == lipgloss.Width(" · ") {
				label += " · "
			} else {
				label += strings.Repeat(" ", gapWidth)
			}
			text := part.label
			if !part.enabled {
				text = lipgloss.NewStyle().Foreground(p.Muted()).Background(bg).Render(text)
			}
			label += text
		}
		label, hints = fitAgentComposerHints(label, hints, placement.innerWidth)
		inner := lipgloss.NewStyle().Foreground(p.Accent()).Background(bg).Width(placement.innerWidth).Render(label)
		if placement.border != 0 {
			inner = border.Render("│") + inner + border.Render("│")
		}
		lines = append(lines, base.Render(inner))
	}
	if placement.compactHintRow {
		hintLine, _ := fitAgentComposerHints("", hints, placement.innerWidth)
		lines = append(lines, base.Render(lipgloss.NewStyle().Foreground(p.Accent()).Background(bg).Render(hintLine)))
	}
	if placement.border != 0 {
		// The bottom edge is already reserved. Use it for complete remaining
		// hints, not an extra hint row; Help in the header teaches the rest.
		hintLine, _ := fitAgentComposerHints("", hints, placement.innerWidth)
		lines = append(lines, base.Render(border.Render("╰"+hintLine+strings.Repeat("─", max(placement.innerWidth-lipgloss.Width(hintLine), 0))+"╯")))
	}
	return lines
}

// agentComposerKeyHints returns the composer's key hints, most important first; each is shown while it fits.
// The BEAM authors the hints for the composer's mode and the turn's state, so the TUI and the GUI say the same
// keys. During a failed start the remedy's key comes first.
func agentComposerKeyHints(chat protocol.AgentChat) []string {
	hints := make([]string, 0, len(chat.ComposerHints)+1)
	if chat.Lifecycle == protocol.AgentChatFailed && chat.LifecycleRemedy.Kind != protocol.AgentStartRemedyNone {
		hints = append(hints, " · "+chat.LifecycleRemedy.KeyHint+" "+strings.ToLower(chat.LifecycleRemedy.Label))
	}
	for _, hint := range chat.ComposerHints {
		hints = append(hints, " · "+hint.Keys+" "+hint.Action)
	}
	return hints
}

func agentComposerPlaceholder(chat protocol.AgentChat, width int) string {
	if agentCanContinueTurn(chat) {
		for _, text := range []string{"Continue, or tell Minga what to do instead", "Draft a follow-up", "Draft"} {
			if lipgloss.Width(text) <= width {
				return text
			}
		}
		return ""
	}
	for _, text := range []string{"Ask Minga to edit, explain, search, or run tools", "Ask Minga", "Ask"} {
		if lipgloss.Width(text) <= width {
			return text
		}
	}
	return ""
}

func fitAgentComposerHints(label string, hints []string, width int) (string, []string) {
	for len(hints) > 0 {
		hint := hints[0]
		if label == "" {
			hint = strings.TrimPrefix(hint, " · ")
		}
		if lipgloss.Width(label)+lipgloss.Width(hint) > width {
			break
		}
		label += hint
		hints = hints[1:]
	}
	return label, hints
}

type agentComposerControlKind int

const (
	agentControlSend agentComposerControlKind = iota
	agentControlSteer
	agentControlQueue
	agentControlStop
	agentControlHelp
	agentControlAttachments
)

type agentComposerControlPart struct {
	agentTurnControl
	kind     agentComposerControlKind
	row, col int
}

type agentComposerControlLayout struct {
	parts   [6]agentComposerControlPart
	rows    int
	compact bool
}

// Try complete labels first, including in split panes. If even wrapping
// cannot fit them, keep as many offered actions as fit alongside Help.
// Each label is an indivisible hit target.
func layoutAgentComposerControls(chat protocol.AgentChat, width, maxRows int) agentComposerControlLayout {
	var controls [6]agentTurnControl
	turns := agentTurnControls(chat)
	copy(controls[:], turns[:])
	separator := " · "
	if width < agentSpacedTurnLabelsWidth {
		separator = gap(spaceXS)
	}
	pack := func(controls [6]agentTurnControl, separator string) (agentComposerControlLayout, int, bool) {
		layout := agentComposerControlLayout{rows: 1}
		col := 0
		for i, control := range controls {
			size := lipgloss.Width(control.label)
			if size == 0 {
				continue
			}
			if size > width {
				return layout, col, false
			}
			start := col
			if col != 0 {
				start += lipgloss.Width(separator)
			}
			if start+size > width {
				layout.rows++
				start = 0
			}
			if layout.rows > maxRows {
				return layout, col, false
			}
			layout.parts[i] = agentComposerControlPart{control, agentComposerControlKind(i), layout.rows - 1, start}
			col = start + size
		}
		return layout, col, true
	}
	layout, used, ok := pack(controls, separator)
	if !ok {
		if controls[agentControlQueue].label != "" {
			controls[agentControlQueue].label = "Queue"
		}
		layout, used, ok = pack(controls, gap(spaceXS))
		layout.compact = true
	}
	if !ok {
		// Help is the existing keyboard reference, not a second action
		// dispatcher. Never leave an unexplained symbol or an unreachable
		// operation when the whole strip cannot fit.
		help := "Help"
		if width < len(help) {
			help = "?"
		}
		controls[agentControlHelp] = agentTurnControl{help, true}
		for i := range turns {
			if !controls[i].enabled {
				controls[i].label = ""
			}
		}
		layout, used, ok = pack(controls, gap(spaceXS))
		// Keep the primary Send/Continue or Stop control when possible.
		// The disclosed keys cover even the smallest pane.
		for _, kind := range []agentComposerControlKind{agentControlQueue, agentControlSteer, agentControlStop, agentControlSend} {
			if ok {
				break
			}
			controls[kind].label = ""
			layout, used, ok = pack(controls, gap(spaceXS))
		}
		layout.compact = true
	}
	// Do not crowd out a nonempty attachment offer to fit turn labels.
	// The border can make room for a second controls row.
	auxWidth := 0
	if chat.DraftAttachmentCount != 0 {
		auxWidth += lipgloss.Width(" · " + shortAgentAttachmentLabel(chat.DraftAttachmentCount))
	}
	if width-used < auxWidth {
		if layout.rows < maxRows {
			layout.rows++
			used = 0
		} else {
			layout.compact = true
		}
	}
	appendPart := func(kind agentComposerControlKind, label string) {
		if label != "" {
			start := used
			if used != 0 {
				start += lipgloss.Width(" · ")
			}
			layout.parts[kind] = agentComposerControlPart{agentTurnControl{label, true}, kind, layout.rows - 1, start}
			used = start + lipgloss.Width(label)
		}
	}
	appendPart(agentControlAttachments, agentComposerAttachmentLabel(width, used, chat.DraftAttachmentCount))
	return layout
}

func agentComposerAttachmentLabel(width, actionWidth int, count byte) string {
	full := "Attachments"
	if count > 0 {
		full += " (" + strconv.Itoa(int(count)) + ")"
	}
	available := width - actionWidth
	if actionWidth != 0 {
		available -= lipgloss.Width(" · ")
	}
	if available >= len(full) {
		return full
	}
	short := shortAgentAttachmentLabel(count)
	if available >= len(short) {
		return short
	}
	return ""
}

func shortAgentAttachmentLabel(count byte) string {
	if count == 0 {
		return "A"
	}
	return "+" + strconv.Itoa(int(count))
}

const agentSpacedTurnLabelsWidth = 48

type agentTurnControl struct {
	label   string
	enabled bool
}

func agentComposerHasActiveTurn(chat protocol.AgentChat) bool {
	return chat.Status != 7 && (agentHasActiveTurn(chat.Status) || chat.StopTarget.SessionID != "")
}

func agentCanContinueTurn(chat protocol.AgentChat) bool {
	return !agentComposerHasActiveTurn(chat) && chat.ContinueTarget.SessionID != "" && chat.Lifecycle == protocol.AgentChatConversation
}

func agentTurnControls(chat protocol.AgentChat) [4]agentTurnControl {
	active := agentComposerHasActiveTurn(chat)
	draft := chat.PromptPresentation != 0 && chat.Prompt != ""
	queue := active && draft && chat.QueueTarget.Sequence != 0
	if agentCanContinueTurn(chat) {
		return [4]agentTurnControl{{"Continue", true}}
	}
	// Keep the working controls in place; after Stop, do not advertise a
	// second action that could stop (or steer) the already stopped turn.
	sendable := draft && !active && chat.Lifecycle == protocol.AgentChatConversation
	if chat.Status == 7 {
		return [4]agentTurnControl{{"Send", sendable}}
	}
	return [4]agentTurnControl{
		{"Send", sendable || (chat.Question != nil && queue)},
		{"Steer", queue},
		{"Queue Next", queue},
		{"Stop", active && chat.StopTarget.SessionID != ""},
	}
}

func (m *Model) reportAgentPromptFit() {
	p, ok := m.agentPromptPlacement()
	generation := m.textPresentations[protocol.AgentPromptWindowID]
	if !ok || p.maxRows <= 0 || generation == 0 {
		m.agent.lastPromptFit = protocol.AgentPromptFit{}
		return
	}
	if _, ok := m.frames.Windows[protocol.AgentPromptWindowID]; !ok {
		return
	}
	fit := protocol.AgentPromptFit{WindowID: protocol.AgentPromptWindowID, Generation: generation, Columns: uint16(min(p.width, 65535)), MaxRows: uint16(min(p.maxRows, 65535))}
	if fit != m.agent.lastPromptFit && m.send(protocol.EncodeGUIAgentPromptFit(fit)) {
		m.agent.lastPromptFit = fit
	}
}

func (m Model) agentPromptCursor() *tea.Cursor {
	p, ok := m.agentPromptPlacement()
	window, exists := m.frames.Windows[protocol.AgentPromptWindowID]
	if !ok || !exists || !window.CursorVisible || int(window.CursorRow) >= p.rows || int(window.CursorCol) > p.width {
		return nil
	}
	x := m.layout.body.X + p.col + int(window.CursorCol)
	y := m.layout.body.Y + p.row + int(window.CursorRow)
	if x >= int(m.width) || y >= int(m.height) {
		return nil
	}
	cursor := tea.NewCursor(x, y)
	switch window.CursorShape {
	case 1:
		cursor.Shape = tea.CursorBar
	case 2:
		cursor.Shape = tea.CursorUnderline
	default:
		cursor.Shape = tea.CursorBlock
	}
	return cursor
}

func (m *Model) sendAgentPromptScroll(msg tea.MouseMsg, delta int) bool {
	p, ok := m.agentPromptPlacement()
	mouse := msg.Mouse()
	x, y := m.layout.body.Translate(mouse.X, mouse.Y)
	if !ok || x < p.col || x >= p.col+p.width || y < p.row || y >= p.row+p.rows {
		return false
	}
	generation := m.textPresentations[protocol.AgentPromptWindowID]
	if generation != 0 && delta != 0 && (mouse.Button == tea.MouseWheelDown || mouse.Button == tea.MouseWheelUp) {
		m.send(protocol.EncodeGUIAgentPromptScroll(protocol.AgentPromptScroll{WindowID: protocol.AgentPromptWindowID, Generation: generation, DeltaRows: int32(clampInt(delta, -2147483648, 2147483647))}))
	}
	// No horizontal scrolling or frontend-local draft/caret mutation.
	return true
}

var composerHitSeed = maphash.MakeSeed()

func (m Model) presentedComposerHandler() (func(tea.MouseClickMsg), uint64) {
	chat, _ := m.agentChat()
	p, ok := m.agentPromptPlacement()
	if !ok {
		return nil, 0
	}
	start, y := m.layout.body.X+p.col-p.prefix, m.layout.body.Y+p.controlsRow
	// Capture the actual cells and semantic offers from this View. A later
	// resize or replacement turn must never reinterpret these coordinates.
	type hit struct {
		box    uiRect
		packet []byte
	}
	var hits []hit
	var stamp maphash.Hash
	stamp.SetSeed(composerHitSeed)
	for _, part := range p.controls.parts {
		if !part.enabled {
			continue
		}
		var packet []byte
		switch part.kind {
		case agentControlSend:
			if agentCanContinueTurn(chat) {
				packet = protocol.EncodeGUIAgentContinueTurn(chat.ContinueTarget)
			} else if chat.Question != nil {
				packet = protocol.EncodeGUIAgentComposerQueue(chat.PromptPresentation, chat.DraftAttachmentOffer, false, chat.QueueTarget)
			} else {
				packet = protocol.EncodeGUIAgentComposerSubmit(chat.PromptPresentation, chat.DraftAttachmentOffer)
			}
		case agentControlSteer, agentControlQueue:
			packet = protocol.EncodeGUIAgentComposerQueue(chat.PromptPresentation, chat.DraftAttachmentOffer, part.kind == agentControlQueue, chat.QueueTarget)
		case agentControlStop:
			packet = protocol.EncodeGUIAgentStopTurn(chat.StopTarget)
		case agentControlHelp:
			packet = protocol.EncodeGUIExecuteCommand("agent_toggle_help")
		case agentControlAttachments:
			packet = protocol.EncodeGUIExecuteCommand("agent_draft_attachments")
		}
		box := uiRect{X: start + part.col, Y: y + part.row, Width: lipgloss.Width(part.label), Height: 1}
		hits = append(hits, hit{box, packet})
		// Bubble Tea compares View content, not callbacks. The exact packet
		// and its displayed cells must participate in publication identity.
		maphash.WriteComparable(&stamp, box)
		maphash.WriteComparable(&stamp, len(packet))
		stamp.Write(packet)
	}
	var visible []uiRect
	for row := range p.height - p.border - p.rows {
		ry := y + row
		first := -1
		for cell := 0; cell <= p.innerWidth; cell++ {
			x := start + cell
			if cell < p.innerWidth && m.layout.body.Contains(x, ry) && !m.editorTextOccluded(x, ry) {
				if first < 0 {
					first = x
				}
			} else if first >= 0 {
				box := uiRect{X: first, Y: ry, Width: x - first, Height: 1}
				visible = append(visible, box)
				maphash.WriteComparable(&stamp, box)
				first = -1
			}
		}
	}
	if len(visible) == 0 {
		return nil, 0
	}
	claim := m.presentedClick
	return func(click tea.MouseClickMsg) {
		for _, cell := range visible {
			if !cell.Contains(click.X, click.Y) {
				continue
			}
			claim.claimed = true
			for _, hit := range hits {
				if hit.box.Contains(click.X, click.Y) {
					claim.packet = hit.packet
					break
				}
			}
			return
		}
	}, stamp.Sum64()
}

func (m Model) agentComposerControlPacket(msg tea.MouseMsg) ([]byte, bool) {
	p, ok := m.agentPromptPlacement()
	mouse := msg.Mouse()
	x, y := m.layout.body.Translate(mouse.X, mouse.Y)
	start := p.col - p.prefix
	// Only the last flushed View can activate composer controls.
	return nil, ok && y >= p.controlsRow && y < p.controlsRow+p.height-p.border-p.rows && x >= start && x < start+p.innerWidth
}

func (m Model) agentPromptTextTargetAt(screenX, screenY int, captured bool) (editorTextTarget, bool) {
	target, _, _, ok := m.agentPromptCellAt(screenX, screenY, captured)
	return target, ok
}

// agentPromptCellAt resolves a screen cell to the composer text target, the committed row under it and its display column.
func (m Model) agentPromptCellAt(screenX, screenY int, captured bool) (editorTextTarget, protocol.WindowRow, int, bool) {
	p, ok := m.agentPromptPlacement()
	window, exists := m.frames.Windows[protocol.AgentPromptWindowID]
	generation := m.textPresentations[protocol.AgentPromptWindowID]
	if !ok || !exists || generation == 0 || p.rows <= 0 {
		return editorTextTarget{}, protocol.WindowRow{}, 0, false
	}
	x, y := m.layout.body.Translate(screenX, screenY)
	if !captured && (x < p.col || x >= p.col+p.width || y < p.row || y >= p.row+p.rows) {
		return editorTextTarget{}, protocol.WindowRow{}, 0, false
	}
	localRow := clampInt(y-p.row, 0, p.rows-1)
	row, source, exists := m.windowVisibleRow(window, m.presentationSourceStart(window, p.rows)+localRow)
	if !exists || row.ID == 0 {
		return editorTextTarget{}, protocol.WindowRow{}, 0, false
	}
	column := clampInt(x-p.col, 0, p.width-1)
	return editorTextTarget{
		windowID: protocol.AgentPromptWindowID, presentationID: generation,
		rowIndex: uint32(source), rowID: row.ID,
		utf16Offset: uint32(composedUTF16OffsetAtCell(row.Text, 0, column)),
		scrollY:     edgeDirection(y, p.row, p.row+p.rows),
	}, row, column, true
}

// agentPromptObjectAt returns the image object the composer drew under a screen cell. The terminal draws only the object's
// label text, but the BEAM names the label's columns, so a click on them acts on the object rather than placing the caret.
func (m Model) agentPromptObjectAt(screenX, screenY int) (uint32, bool) {
	_, row, column, ok := m.agentPromptCellAt(screenX, screenY, false)
	if !ok {
		return 0, false
	}
	for _, object := range row.InlineObjects {
		if object.Kind == protocol.InlineObjectKindImage && column >= int(object.StartCol) && column < int(object.EndCol) {
			return object.ObjectID, true
		}
	}
	return 0, false
}
