package ui

import (
	"fmt"
	"hash/maphash"
	"strings"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
	"github.com/rivo/uniseg"
)

// These are semantic intents, scoped by the offer and step that were painted.
const (
	questionChoose = iota
	questionStep
	questionSubmit
	questionDecline
	questionLater
	questionPrev
	questionNext
	questionType
	questionConfirm
)

const questionTypedMaxRows = 6
const questionMinRows = 8

func questionCompletionBudget(chat protocol.AgentChat, available int) int {
	if chat.Question != nil {
		return max(available-questionMinRows, 0)
	}
	return available
}

func (m Model) questionQueueNote(q *protocol.QuestionCard, width, available int) []string {
	if q == nil || q.QueueNote == "" || available <= 1 {
		return nil
	}
	lines := agentWrappedText(sanitizeTerminalText(q.QueueNote), width)
	lines = takeLines(lines, available-1)
	style := lipgloss.NewStyle().Foreground(m.palette().Muted()).Background(m.palette().AgentPanel())
	for i := range lines {
		lines[i] = style.Render(lines[i])
	}
	return lines
}

type questionHit struct {
	box           uiRect
	action, index int
}

type questionRow struct {
	text string
	hits []questionHit
}

type questionLayout struct {
	rows                []questionRow
	first, shown, total int
}

// Only a disposable reading offset belongs to the terminal. A change to the
// BEAM's selected row or typed answer reveals that row again.
type questionScroll struct {
	card                 *protocol.QuestionCard
	width, height, first int
}

func (s questionScroll) matches(q *protocol.QuestionCard, width, height int) bool {
	return s.card != nil && s.card.Offer == q.Offer && s.card.Step == q.Step &&
		s.card.Highlight == q.Highlight && s.card.Editing == q.Editing &&
		s.card.Focused == q.Focused && s.card.Typed == q.Typed && s.card.Cursor == q.Cursor &&
		s.width == width && s.height == height
}

// One layout supplies both paint and the immutable hit cells. The composer
// and queue have already been allocated; only the transcript yields to this card.
func (m Model) layoutQuestion(q *protocol.QuestionCard, width, height int) questionLayout {
	if q == nil || height <= 0 || width < 3 {
		return questionLayout{}
	}
	p := m.palette()
	bg := p.AgentPanel()
	border := lipgloss.NewStyle().Foreground(p.State(generated.StateNeedsYou)).Background(bg)
	base := lipgloss.NewStyle().Foreground(p.AgentText()).Background(bg).ColorWhitespace(true)
	quiet := base.Foreground(p.Muted())
	inner := width - 2 // the two border cells
	inset := min(spaceXS.cols(), max((inner-1)/2, 0))
	room := inner - 2*inset
	pad := strings.Repeat(" ", inset)
	bodyLine := func(text string, style lipgloss.Style) string {
		return style.Render(pad) + fitAgentTranscriptRow(style.Render(text), room, style) + style.Render(pad)
	}
	borderLine := func(left, content, right string) string {
		return border.Render(left) + fitAgentTranscriptRow(content, inner, base) + border.Render(right)
	}
	borderRule := func(left, content, right string) string {
		content = ansi.TruncateWc(content, inner, "")
		return border.Render(left) + content + border.Render(strings.Repeat("─", max(inner-displayWidth(content), 0))+right)
	}
	// A row that contains a control records exactly the cells it paints.
	controlRows := func(items []questionControl) []questionRow {
		var rows []questionRow
		line := questionRow{}
		col := 0
		for _, item := range items {
			for _, part := range agentWrappedText(item.label, room) {
				cells := min(displayWidth(part), room)
				if col > 0 && col+spaceXL.cols()+cells > room {
					rows = append(rows, line)
					line, col = questionRow{}, 0
				}
				if col != 0 {
					line.text += gap(spaceXL)
					col += spaceXL.cols()
				}
				line.text += fitAgentTranscriptRow(item.style.Render(part), cells, item.style)
				if cells > 0 {
					line.hits = append(line.hits, questionHit{uiRect{X: 1 + inset + col, Width: cells, Height: 1}, item.action, item.index})
				}
				col += cells
			}
		}
		if col > 0 {
			rows = append(rows, line)
		}
		return rows
	}

	var top []questionRow
	title := "◉ Minga asks"
	if q.Step < len(q.Steps) {
		title += " · " + sanitizeTerminalText(q.Steps[q.Step].Header)
	} else if len(q.Steps) > 1 {
		title += " · Submit"
	}
	if len(q.Steps) > 1 {
		position := fmt.Sprintf("%d of %d", min(q.Step+1, len(q.Steps)), len(q.Steps))
		if room > displayWidth(position)+spaceXL.cols() {
			title = ansi.TruncateWc(title, room-displayWidth(position)-spaceXL.cols(), "")
			title += strings.Repeat(" ", max(room-displayWidth(title)-displayWidth(position), 0)) + position
		}
	}
	top = append(top, questionRow{text: borderRule("╭", border.Render(pad+ansi.TruncateWc(title, room, "")+pad), "╮")})
	if len(q.Steps) > 1 {
		var items []questionControl
		for index, step := range q.Steps {
			mark := "○"
			if step.Answered {
				mark = "✓"
			}
			style := quiet
			if index == q.Step {
				style = base.Background(p.Selection())
			}
			items = append(items, questionControl{mark + gap(spaceXS) + sanitizeTerminalText(step.Header), style, questionStep, index})
		}
		style := quiet
		if q.Step == len(q.Steps) {
			style = base.Background(p.Selection())
		}
		items = append(items, questionControl{"Submit", style, questionStep, len(q.Steps)})
		for _, row := range controlRows(items) {
			row.text = borderLine("│", bodyLine(row.text, base), "│")
			top = append(top, row)
		}
	}

	var body []questionRow
	selectedStart, selectedEnd, caretRow := 0, 0, -1
	appendBody := func(content string, style lipgloss.Style, index int) {
		row := questionRow{text: bodyLine(content, style)}
		if index >= 0 {
			row.hits = []questionHit{{uiRect{X: 1, Width: inner, Height: 1}, questionChoose, index}}
		}
		body = append(body, row)
	}
	if q.Step < len(q.Steps) || len(q.Steps) == 0 {
		for _, line := range agentWrappedText(sanitizeTerminalText(q.Prompt), room) {
			appendBody(line, base, -1)
		}
		leadWidth := displayWidth("▌ 1") + spaceXS.cols()
		if q.MultiSelect {
			leadWidth += displayWidth("[ ]") + spaceXS.cols()
		}
		leadWidth = min(leadWidth, max(room-1, 0))
		labelWidth := max(room-leadWidth, 1)
		for index, opt := range q.Options {
			start := len(body)
			selected := q.Highlight == index
			style := base
			if selected {
				style = style.Background(p.Selection())
			}
			mark := " "
			if selected {
				mark = "▌"
			}
			lead := mark + gap(spaceXS) + fmt.Sprint(index+1) + gap(spaceXS)
			if q.MultiSelect {
				check := "[ ]"
				if opt.Checked {
					check = "[x]"
				}
				lead += check + gap(spaceXS)
			}
			for i, label := range questionLabelLines(opt.Label, opt.Recommended, labelWidth, style.Bold(true), style.Foreground(p.Muted())) {
				prefix := strings.Repeat(" ", leadWidth)
				if i == 0 {
					prefix = fit(lead, leadWidth)
				}
				appendBody(prefix+label, style, index)
			}
			if opt.Description != "" {
				for _, line := range agentWrappedText(sanitizeTerminalText(opt.Description), labelWidth) {
					appendBody(strings.Repeat(" ", leadWidth)+style.Foreground(p.Muted()).Render(line), style, index)
				}
			}
			if selected {
				selectedStart, selectedEnd = start, len(body)
			}
		}
		index := len(q.Options)
		start := len(body)
		selected := q.Highlight == index
		style := base
		if selected {
			style = style.Background(p.Selection())
		}
		mark := " "
		if selected {
			mark = "▌"
		}
		lead := mark + gap(spaceXS) + fmt.Sprint(index+1) + gap(spaceXS)
		field := style.Background(p.SurfaceAlt())
		lines, caret := questionTypedLines(q, labelWidth, field)
		for i, line := range lines {
			prefix := strings.Repeat(" ", leadWidth)
			if i == 0 {
				prefix = fit(lead, leadWidth)
			}
			appendBody(prefix+line, style, index)
		}
		if selected {
			selectedStart, selectedEnd = start, len(body)
			if caret >= 0 {
				caretRow = start + caret
			}
		}
	}

	// Submit and the keys are pinned, rather than scrolled alongside the options.
	var footer []questionRow
	if q.SubmitLabel != "" {
		label := q.SubmitLabel
		if len(q.Steps) > 1 && q.Step == len(q.Steps) {
			label = "↩ " + label
		}
		action := questionSubmit
		if len(q.Steps) <= 1 {
			action = questionConfirm
		}
		for _, row := range controlRows([]questionControl{{label, base.Reverse(q.Step == len(q.Steps) || len(q.Steps) <= 1), action, 0}}) {
			// Place Submit at the right margin.
			shift := max(room-displayWidth(row.text), 0)
			for i := range row.hits {
				row.hits[i].box.X += shift
			}
			row.text = borderLine("│", bodyLine(strings.Repeat(" ", shift)+row.text, base), "│")
			footer = append(footer, row)
		}
	}
	if q.Focused {
		var hints []questionControl
		add := func(label string, action, index int) {
			hints = append(hints, questionControl{label, quiet, action, index})
		}
		if q.Editing {
			label := "↩ keep"
			if len(q.Steps) <= 1 {
				label = "↩ send"
			}
			add(label, questionConfirm, 0)
			add("esc options", questionLater, 0)
		} else if q.Step < len(q.Steps) || len(q.Steps) == 0 {
			if len(q.Options) > 0 {
				label := "choose"
				if q.MultiSelect {
					label = "tick"
				}
				add(fmt.Sprintf("1–%d %s", len(q.Options), label), questionChoose, q.Highlight)
			}
			add("j move ↓", questionNext, 0)
			add("k move ↑", questionPrev, 0)
			if q.MultiSelect {
				add("space tick", questionChoose, q.Highlight)
				add("↩ confirm", questionConfirm, 0)
			} else {
				add("↩ choose", questionConfirm, 0)
			}
			add("i type", questionType, 0)
			add("n Don't answer", questionDecline, 0)
			add("esc later", questionLater, 0)
		} else {
			add("↩ submit", questionSubmit, 0)
			add("n Don't answer", questionDecline, 0)
			add("esc later", questionLater, 0)
		}
		if len(q.Steps) > 1 {
			add("Tab →", questionStep, (q.Step+1)%(len(q.Steps)+1))
			add("⇧Tab ←", questionStep, (q.Step+len(q.Steps))%(len(q.Steps)+1))
		}
		for _, row := range controlRows(hints) {
			row.text = borderLine("│", bodyLine(row.text, base), "│")
			footer = append(footer, row)
		}
	}
	// At tiny heights keep the header and as much pinned action chrome as
	// fits, but retain one content row whenever the card has any content.
	maxPinned := max(height-1-boolInt(len(body) > 0), 0)
	if len(top)+len(footer) > maxPinned {
		top = top[:min(len(top), max(maxPinned-1, 1))]
		footer = footer[:min(len(footer), max(maxPinned-len(top), 0))]
	}
	if height == 1 {
		return questionLayout{rows: top[:1]}
	}
	available := max(height-len(top)-len(footer)-1, 0)
	shown := min(available, len(body))
	first := clampInt(selectedEnd-shown, 0, max(len(body)-shown, 0))
	if selectedEnd-selectedStart > shown {
		first = selectedStart
		if caretRow >= first+shown {
			first = caretRow - shown + 1
		}
	}
	if m.questionScroll.matches(q, width, height) {
		first = clampInt(m.questionScroll.first, 0, max(len(body)-shown, 0))
	}
	rows := append([]questionRow(nil), top...)
	for i := range shown {
		row := body[first+i]
		right := "│"
		if shown < len(body) {
			thumbStart := first * shown / len(body)
			thumbEnd := max((first+shown)*shown/len(body), thumbStart+1)
			if i >= thumbStart && i < thumbEnd {
				right = "┃"
			}
			if i == 0 && first > 0 {
				right = "↑"
			}
		}
		row.text = borderLine("│", row.text, right)
		rows = append(rows, row)
	}
	rows = append(rows, footer...)
	bottom := ""
	if rest := len(body) - first - shown; rest > 0 {
		bottom = ansi.TruncateWc(fmt.Sprintf("↓ %d more", rest), inner, "")
	}
	rows = append(rows, questionRow{text: borderRule("╰", border.Render(bottom), "╯")})
	return questionLayout{rows: rows, first: first, shown: shown, total: len(body)}
}

type questionControl struct {
	label         string
	style         lipgloss.Style
	action, index int
}

// Reserve room for the last word and its recommendation together instead of
// wrapping a separately measured tag onto an orphaned line.
func questionLabelLines(label string, recommended bool, width int, bold, muted lipgloss.Style) []string {
	label = sanitizeTerminalText(label)
	lines := agentWrappedText(label, width)
	if !recommended {
		for i := range lines {
			lines[i] = bold.Render(lines[i])
		}
		return lines
	}
	const tag = "recommended"
	if width <= displayWidth(tag)+spaceXS.cols() {
		for i := range lines {
			lines[i] = bold.Render(lines[i])
		}
		for _, line := range agentWrappedText(tag, width) {
			lines = append(lines, muted.Render(line))
		}
		return lines
	}
	last := lines[len(lines)-1]
	if displayWidth(last+gap(spaceXS)+tag) <= width {
		lines = lines[:len(lines)-1]
	} else {
		// Move enough of the tail to a separate row to fit with the tag.
		words := strings.Fields(last)
		if len(words) > 1 {
			lines[len(lines)-1] = strings.Join(words[:len(words)-1], " ")
			last = words[len(words)-1]
		} else {
			lines = lines[:len(lines)-1]
		}
		if displayWidth(last+gap(spaceXS)+tag) > width {
			parts := agentWrappedText(last, width-displayWidth(tag)-spaceXS.cols())
			lines = append(lines, parts[:len(parts)-1]...)
			last = parts[len(parts)-1]
		}
	}
	for i := range lines {
		lines[i] = bold.Render(lines[i])
	}
	return append(lines, bold.Render(last)+gap(spaceXS)+muted.Render(tag))
}

// The cursor's offset counts graphemes, not bytes or columns. Retain whitespace
// and explicit newlines in the answer, and scroll its field independently.
func questionTypedLines(q *protocol.QuestionCard, width int, style lipgloss.Style) ([]string, int) {
	if q.Typed == "" && !q.Editing {
		return []string{fitAgentTranscriptRow(style.Render("Type your answer…"), width, style)}, -1
	}
	lines, caret := wrapQuestionTypedLines(q, width, style)
	if len(lines) <= questionTypedMaxRows {
		return lines, caret
	}
	if width > 1 {
		// Reserve a column for the thumb only when the field scrolls.
		lines, caret = wrapQuestionTypedLines(q, width-1, style)
	}
	total := len(lines)
	start := clampInt(caret-questionTypedMaxRows+1, 0, total-questionTypedMaxRows)
	lines = lines[start : start+questionTypedMaxRows]
	if width > 1 {
		thumbStart := start * questionTypedMaxRows / total
		thumbEnd := max((start+questionTypedMaxRows)*questionTypedMaxRows/total, thumbStart+1)
		for i := range lines {
			mark := " "
			if i >= thumbStart && i < thumbEnd {
				mark = "┃"
			}
			lines[i] += style.Faint(true).Render(mark)
		}
	}
	if caret >= 0 {
		caret -= start
	}
	return lines, caret
}

func wrapQuestionTypedLines(q *protocol.QuestionCard, width int, style lipgloss.Style) ([]string, int) {
	var lines []string
	line := ""
	col, index, caret := 0, 0, -1
	flush := func() {
		lines = append(lines, fitAgentTranscriptRow(style.Render(line), width, style))
		line, col = "", 0
	}
	for g := uniseg.NewGraphemes(q.Typed); g.Next(); index++ {
		cluster := g.Str()
		if cluster == "\n" {
			if q.Editing && index == q.Cursor {
				if col >= width {
					flush()
				}
				line += style.Reverse(true).Render(" ")
				caret = len(lines)
			}
			flush()
			continue
		}
		cluster = sanitizeTerminalText(cluster)
		cells := displayWidth(cluster)
		if col > 0 && col+cells > width {
			flush()
		}
		if q.Editing && index == q.Cursor {
			line += style.Reverse(true).Render(cluster)
			caret = len(lines)
		} else {
			line += cluster
		}
		col += cells
	}
	if q.Editing && q.Cursor >= index {
		if col >= width {
			flush()
		}
		line += style.Reverse(true).Render(" ")
		caret = len(lines)
	}
	flush()
	return lines, caret
}

func (m Model) questionPlacement() (*protocol.QuestionCard, uiRect, questionLayout, int) {
	chat, ok := m.agentChat()
	body := m.parentAgentBody()
	if !ok || !chat.Visible || chat.Lifecycle != protocol.AgentChatConversation || chat.Question == nil || body.Width <= 0 || body.Height <= 0 {
		return nil, uiRect{}, questionLayout{}, 0
	}
	width := max(body.Width-2, 1)
	budget := body.Height - agentPanelHeaderRows(body.Height)
	composer := agentComposerAllocation(chat, width, m.agentComposerBudget(chat, budget))
	available := budget - composer.height - m.queueViewport.box.Height
	note := m.questionQueueNote(chat.Question, width, available)
	available -= len(note)
	completion := agentPromptCompletionRows(chat.Completion, questionCompletionBudget(chat, available))
	available -= completion
	layout := m.layoutQuestion(chat.Question, width, available)
	box := uiRect{X: m.layout.body.X + body.X + boolInt(body.Width > 1), Y: m.layout.body.Y + body.Y + body.Height - composer.height - m.queueViewport.box.Height - completion - len(note) - len(layout.rows), Width: width, Height: len(layout.rows)}
	return chat.Question, box, layout, available
}

func (m *Model) scrollQuestion(mouse tea.Mouse, delta int) bool {
	q, box, layout, available := m.questionPlacement()
	if q == nil || !box.Contains(mouse.X, mouse.Y) || m.editorTextOccluded(mouse.X, mouse.Y) {
		return false
	}
	m.questionScroll = questionScroll{q, box.Width, available, clampInt(layout.first+delta, 0, max(layout.total-layout.shown, 0))}
	return true
}

func (m Model) presentedQuestionHandler() (func(tea.MouseClickMsg), uint64) {
	q, box, layout, _ := m.questionPlacement()
	if q == nil || box.Height == 0 {
		return nil, 0
	}
	// Freeze the offer, step and measured cell ranges with this View.
	var stamp maphash.Hash
	stamp.SetSeed(composerHitSeed)
	type hit struct {
		box    uiRect
		packet []byte
	}
	var hits []hit
	var visible []uiRect
	for i, row := range layout.rows {
		y := box.Y + i
		for _, target := range row.hits {
			rect := target.box
			rect.X += box.X
			rect.Y = y
			packet := protocol.EncodeGUIAgentQuestionAction(q.Offer, q.Step, target.action, target.index)
			hits = append(hits, hit{rect, packet})
			maphash.WriteComparable(&stamp, rect)
			stamp.Write(packet)
		}
		// Coalesce uncovered cells; the closure needs only spans clipped by
		// higher layers, not an allocation for every painted terminal cell.
		first := -1
		for col := range box.Width + 1 {
			x := box.X + col
			if col < box.Width && m.layout.body.Contains(x, y) && !m.editorTextOccluded(x, y) {
				if first < 0 {
					first = x
				}
			} else if first >= 0 {
				cell := uiRect{X: first, Y: y, Width: x - first, Height: 1}
				visible = append(visible, cell)
				maphash.WriteComparable(&stamp, cell)
				first = -1
			}
		}
	}
	claim := m.presentedClick
	return func(click tea.MouseClickMsg) {
		for _, cell := range visible {
			if !cell.Contains(click.X, click.Y) {
				continue
			}
			claim.claimed = true
			for _, target := range hits {
				if target.box.Contains(click.X, click.Y) {
					claim.packet = target.packet
					break
				}
			}
			return
		}
	}, stamp.Sum64()
}
