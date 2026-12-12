package ui

import (
	"slices"
	"strconv"
	"strings"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

const queueReturnToComposer = "queue_return_to_composer"

// The selected message shows its lines as typed, wrapped, so it can be recognised before it is sent, removed or put
// back. A message that wraps past this ends in an ellipsis; the BEAM already counts the lines it left out.
const agentQueueSelectedMaxLines = 6

// agentQueueSelectedMarker leads the selected message's first line, so the selection survives without colour.
const agentQueueSelectedMarker = "›"

// The BEAM owns the selected row. These are only local presentation facts.
type agentQueueScroll struct {
	first       int
	reveal      bool
	dirty       bool
	hitRevision uint64
}

type agentQueueViewport struct {
	box          uiRect
	maxRows      int
	header       []string
	note         []string
	empty        []string
	emptyActions int // first action's index in empty
	items        int
	pending      int
	selected     int      // pending index of the expanded selected row, or -1
	selectedText []string // the selected message and its attachments, one entry per line
}

func (v agentQueueViewport) bodyRows() int {
	return v.box.Height - len(v.header)
}

type agentQueueLineKind uint8

const (
	agentQueueLinePending agentQueueLineKind = iota
	agentQueueLineNote
	agentQueueLineRemoved
	agentQueueLineEmpty
)

// agentQueueLine names what one body line shows: the item's index in its list, and which of its lines this is.
type agentQueueLine struct {
	kind  agentQueueLineKind
	index int
	part  int
}

// extra is how many lines the expanded selected row adds beyond its first.
func (v agentQueueViewport) extra() int {
	if v.selected < 0 {
		return 0
	}
	return max(len(v.selectedText)-1, 0)
}

// selectedLines is the body line range of the selected row, or -1, -1.
func (v agentQueueViewport) selectedLines() (int, int) {
	if v.selected < 0 {
		return -1, -1
	}
	return v.selected, v.selected + v.extra()
}

func (v agentQueueViewport) line(index int) agentQueueLine {
	if len(v.empty) != 0 {
		return agentQueueLine{kind: agentQueueLineEmpty, index: index}
	}
	first, last := v.selectedLines()
	switch {
	case first >= 0 && index >= first && index <= last:
		return agentQueueLine{kind: agentQueueLinePending, index: v.selected, part: index - first}
	case first >= 0 && index > last && index < v.pending+v.extra():
		return agentQueueLine{kind: agentQueueLinePending, index: index - v.extra()}
	case index < v.pending+v.extra():
		return agentQueueLine{kind: agentQueueLinePending, index: index}
	}
	index -= v.pending + v.extra()
	if index < len(v.note) {
		return agentQueueLine{kind: agentQueueLineNote, index: index}
	}
	return agentQueueLine{kind: agentQueueLineRemoved, index: index - len(v.note)}
}

func (m Model) agentQueue() generated.GuiAgentQueueFields {
	return m.chrome[generated.OPGuiAgentQueue].AgentQueue
}

func agentQueueSelected(queue generated.GuiAgentQueueFields) int {
	if queue.SelectedID == 0 {
		return -1
	}
	return slices.IndexFunc(queue.Pending, func(row generated.AgentQueueRow) bool { return row.ID == queue.SelectedID })
}

func (m *Model) reconcileAgentQueue(next generated.GuiAgentQueueFields) {
	old := m.agentQueue()
	if next.Visible == 0 || old.Visible == 0 || old.WorkspaceID != next.WorkspaceID || old.RecordID != next.RecordID {
		m.queueScroll.first = 0
		m.queueScroll.reveal = next.Visible != 0
	} else if old.SelectedID != next.SelectedID || (old.Focused == 0 && next.Focused != 0) || agentQueueSelected(old) != agentQueueSelected(next) {
		m.queueScroll.reveal = true
	}
	if old.Visible != next.Visible || old.Focused != next.Focused || old.WorkspaceID != next.WorkspaceID ||
		old.RecordID != next.RecordID || old.SelectedID != next.SelectedID || old.Title != next.Title ||
		old.Summary != next.Summary || old.RemovedNote != next.RemovedNote || old.Empty.Title != next.Empty.Title ||
		old.Empty.Why != next.Empty.Why || old.Empty.Glyph != next.Empty.Glyph || old.Empty.Selected != next.Empty.Selected ||
		!slices.EqualFunc(old.Pending, next.Pending, agentQueueRowEqual) ||
		!slices.EqualFunc(old.Removed, next.Removed, agentQueueRowEqual) ||
		!slices.Equal(old.Hints, next.Hints) || !slices.Equal(old.Empty.Actions, next.Empty.Actions) {
		m.queueScroll.dirty = true
		m.queueScroll.hitRevision++
	}
}

// agentQueueRowEqual compares two rows field by field; a row carries its attachment labels, so it is not comparable.
func agentQueueRowEqual(a, b generated.AgentQueueRow) bool {
	return a.ID == b.ID && a.Revision == b.Revision && a.Kind == b.Kind && a.Label == b.Label &&
		a.Preview == b.Preview && a.AttachmentCount == b.AttachmentCount && a.MoreLines == b.MoreLines &&
		a.SendNow == b.SendNow && slices.Equal(a.Attachments, b.Attachments)
}

// In a short conversation the editor still gets at least a draft row and its
// controls. A tall draft can't consume the queue's last usable slot either.
func (m Model) agentComposerBudget(chat protocol.AgentChat, budget int) int {
	if chat.Lifecycle != protocol.AgentChatConversation {
		return budget
	}
	reserve := 0
	if m.agentQueue().Visible != 0 {
		reserve += 2
	}
	if chat.Question != nil {
		reserve += questionMinRows
	}
	return min(budget, max(budget-reserve, 2))
}

func (m *Model) refreshAgentQueueViewport() {
	queue := m.agentQueue()
	chat, ok := m.agentChat()
	body := m.parentAgentBody()
	limit := body.Height
	if queue.Visible == 0 || !ok || !chat.Visible || chat.Lifecycle != protocol.AgentChatConversation || limit == 0 {
		m.queueViewport = agentQueueViewport{}
		return
	}
	width := max(body.Width-2, 1)
	budget := limit - agentPanelHeaderRows(limit)
	composer := agentComposerAllocation(chat, width, m.agentComposerBudget(chat, budget))
	available := min(budget-composer.height, max(budget/2, 2))
	if chat.Question != nil {
		// A focused queue must remain usable even when the pane is so short
		// that both surfaces cannot retain their usual minimum.
		minimum := 0
		if queue.Focused != 0 {
			minimum = 2
		}
		available = min(available, max(budget-composer.height-questionMinRows, minimum))
	}
	if available <= 0 {
		m.queueViewport = agentQueueViewport{}
		return
	}
	oldBox, oldRows := m.queueViewport.box, m.queueViewport.bodyRows()
	if m.queueScroll.dirty || oldBox.Width != width || available != m.queueViewport.maxRows {
		m.queueViewport = m.layoutAgentQueue(queue, width, available)
		m.queueScroll.dirty = false
	}
	v := &m.queueViewport
	v.box.X = m.layout.body.X + body.X
	if body.Width > 1 {
		v.box.X++ // The conversation body has one cell of inset.
	}
	v.box.Y = m.layout.body.Y + body.Y + limit - composer.height - v.box.Height

	rows := v.bodyRows()
	first := m.queueScroll.first
	if rows > 0 && (m.queueScroll.reveal || oldRows != rows) {
		if top, bottom := v.selectedLines(); top >= 0 {
			first = clampInt(first, min(bottom-rows+1, top), top)
		} else if index := agentQueueSelected(queue); index >= 0 {
			first = clampInt(first, index-rows+1, index)
		}
		m.queueScroll.reveal = false
	}
	first = clampInt(first, 0, max(v.items-rows, 0))
	if first != m.queueScroll.first || oldBox != v.box {
		m.queueScroll.hitRevision++
	}
	m.queueScroll.first = first
}

func (m Model) layoutAgentQueue(queue generated.GuiAgentQueueFields, width, available int) agentQueueViewport {
	v := agentQueueViewport{box: uiRect{Width: width}, maxRows: available, pending: len(queue.Pending), selected: -1}
	if queue.RemovedNote != "" {
		room := max(width-2*agentQueueInset.cols(), 1)
		v.note = wrapText(sanitizeTerminalText(queue.RemovedNote), room)
	}
	if index := agentQueueSelected(queue); index >= 0 && queue.Focused != 0 {
		v.selected = index
		v.selectedText = agentQueueSelectedText(queue.Pending[index], width)
	}
	v.items = len(queue.Pending) + v.extra() + len(v.note) + len(queue.Removed)
	if v.items == 0 && strings.TrimSpace(queue.Empty.Title) != "" {
		p := m.palette()
		colors := emptyListColors{
			surface: p.SurfaceAlt(), text: p.Text(), muted: p.Muted(), accent: p.Accent(),
			selection: p.AccentWash(), selectionText: p.Text(),
		}
		header := emptyListHeader(queue.Empty, width, colors, p)
		if len(header)+len(queue.Empty.Actions) >= available {
			header = header[emptyStateInset.rows():]
		}
		v.emptyActions = len(header)
		v.empty = append(header, emptyListActions(queue.Empty, width, colors)...)
		v.items = len(v.empty)
	}

	showsHeader := queue.Focused != 0 || len(queue.Removed) > 0 || v.empty != nil || len(queue.Pending) == 0
	if showsHeader {
		maxHeader := available
		if v.items > 0 {
			maxHeader = max(available-1, 1)
		}
		v.header = m.agentQueueHeader(queue, width, maxHeader)
	}
	v.box.Height = min(len(v.header)+v.items, available)
	return v
}

func agentQueueHintZone(index int) string {
	return "agent:queue:hint:" + strconv.Itoa(index)
}

func (m Model) agentQueueHeader(queue generated.GuiAgentQueueFields, width, maxRows int) []string {
	p := m.palette()
	base := lipgloss.NewStyle().Background(p.SurfaceAlt()).ColorWhitespace(true)
	title := textEmphasis.style(p).Inherit(base).Foreground(p.Text())
	summary := textBody.style(p).Inherit(base).Foreground(p.Muted())
	label := textSmall.style(p).Inherit(base).Foreground(p.Text())
	key := label.Bold(true).Foreground(p.Accent())
	inset := gap(agentQueueInset)
	if width <= lipgloss.Width(inset) {
		inset = ""
	}
	text := title.Render(sanitizeTerminalText(queue.Title))
	if queue.Summary != "" {
		text += base.Render(gap(agentQueueTitleToSummary)) + summary.Render(sanitizeTerminalText(queue.Summary))
	}
	rows := make([]string, 0, min(maxRows, 1+len(queue.Hints)))
	line := base.Render(inset) + text
	for i, hint := range queue.Hints {
		keys, words := sanitizeTerminalText(hint.Key), sanitizeTerminalText(hint.Label)
		if keys == "" || words == "" {
			continue
		}
		hintWidth := lipgloss.Width(keys) + agentQueueHintGap.cols() + lipgloss.Width(words)
		sep := gap(agentQueueHeaderGap)
		if lipgloss.Width(line)+len(sep)+hintWidth > width {
			if len(rows)+1 >= maxRows {
				break
			}
			rows = append(rows, base.Render(fitStyled(line, width)))
			line, sep = base.Render(inset), ""
		}
		room := width - lipgloss.Width(line) - len(sep) - lipgloss.Width(keys) - agentQueueHintGap.cols()
		if room <= 0 {
			continue
		}
		value := key.Render(keys) + base.Render(gap(agentQueueHintGap)) + label.Render(ansi.Truncate(words, room, "…"))
		line += base.Render(sep) + m.zones.Mark(agentQueueHintZone(i), value)
	}
	return append(rows, base.Render(fitStyled(line, width)))
}

func (m Model) appendAgentQueue(lines []string) []string {
	v := m.queueViewport
	if v.box.Height == 0 {
		return lines
	}
	lines = append(lines, v.header...)
	queue := m.agentQueue()
	p := m.palette()
	base := lipgloss.NewStyle().Background(p.SurfaceAlt()).ColorWhitespace(true)
	note := textBody.style(p).Inherit(base).Foreground(p.Muted())
	component, _ := m.focusedComponent()
	for index := m.queueScroll.first; index < m.queueScroll.first+v.bodyRows(); index++ {
		line := v.line(index)
		switch line.kind {
		case agentQueueLineEmpty:
			lines = append(lines, fitStyled(v.empty[index], v.box.Width))
		case agentQueueLinePending:
			row := queue.Pending[line.index]
			if line.index == v.selected {
				highlighted := queue.Focused != 0 && component == "agent_queue"
				lines = append(lines, renderAgentQueueSelectedLine(row, v.selectedText[line.part], line.part, v.box.Width, highlighted, p))
				continue
			}
			lines = append(lines, renderAgentQueueRow(row, v.box.Width, false, p))
		case agentQueueLineNote:
			text := gap(agentQueueInset) + v.note[line.index]
			lines = append(lines, note.Render(fitStyled(text, v.box.Width)))
		default:
			lines = append(lines, renderAgentQueueRow(queue.Removed[line.index], v.box.Width, true, p))
		}
	}
	return lines
}

// agentQueueRowLead is the inset, label and gap before a row's text, as plain cells.
func agentQueueRowLead(row generated.AgentQueueRow, width int) (inset, lead int) {
	inset = agentQueueInset.cols()
	if width <= inset {
		inset = 0
	}
	return inset, inset + lipgloss.Width(sanitizeTerminalText(row.Label)) + agentQueueHintGap.cols()
}

// agentQueueAttachments lists a message's attachments by name, so they read as part of the message.
func agentQueueAttachments(row generated.AgentQueueRow) string {
	if len(row.Attachments) == 0 {
		return ""
	}
	names := make([]string, 0, len(row.Attachments))
	for _, attachment := range row.Attachments {
		names = append(names, sanitizeTerminalText(attachment.Label))
	}
	return "+ " + strings.Join(names, ", ")
}

// agentQueueMoreLines says how many lines the preview leaves out.
func agentQueueMoreLines(count uint16) string {
	switch count {
	case 0:
		return ""
	case 1:
		return "1 more line"
	default:
		return strconv.Itoa(int(count)) + " more lines"
	}
}

// agentQueuePreviewLines splits a preview at its own line breaks, each line cleaned for the terminal.
func agentQueuePreviewLines(preview string) []string {
	lines := strings.Split(preview, "\n")
	for i, line := range lines {
		lines[i] = sanitizeTerminalText(line)
	}
	return lines
}

// agentQueueSelectedText wraps the selected message's own lines under the row's text column, then says how many lines
// are left out and names its attachments.
func agentQueueSelectedText(row generated.AgentQueueRow, width int) []string {
	inset, lead := agentQueueRowLead(row, width)
	room := max(width-lead-inset, 1)
	var lines []string
	for _, line := range agentQueuePreviewLines(row.Preview) {
		if strings.TrimSpace(line) == "" {
			lines = append(lines, "")
			continue
		}
		lines = append(lines, wrapText(line, room)...)
	}
	if len(lines) > agentQueueSelectedMaxLines {
		lines = lines[:agentQueueSelectedMaxLines]
		last := strings.TrimRight(lines[len(lines)-1], " ")
		if ansi.StringWidth(last) < room {
			last += "…"
		} else {
			last = ansi.Truncate(last, room, "…")
		}
		lines[len(lines)-1] = last
	}
	if more := agentQueueMoreLines(row.MoreLines); more != "" {
		lines = append(lines, more)
	}
	if attachments := agentQueueAttachments(row); attachments != "" {
		lines = append(lines, wrapText(attachments, room)...)
	}
	return lines
}

// renderAgentQueueSelectedLine draws one line of the selected message across the whole row, with the accent marker on its first line.
func renderAgentQueueSelectedLine(row generated.AgentQueueRow, text string, part, width int, highlighted bool, p palette) string {
	base := lipgloss.NewStyle().Background(p.SurfaceAlt()).ColorWhitespace(true)
	if highlighted {
		base = base.Background(p.AccentWash())
	}
	body := textBody.style(p).Inherit(base).Foreground(p.Text())
	ordinal := textBody.style(p).Inherit(base).Foreground(p.Muted())
	inset, lead := agentQueueRowLead(row, width)
	var prefix string
	if part == 0 {
		marker := ""
		if markerWidth := lipgloss.Width(agentQueueSelectedMarker); inset >= markerWidth {
			markerStyle := textBody.style(p).Inherit(base).Foreground(p.Muted())
			if highlighted {
				markerStyle = markerStyle.Foreground(p.Accent()).Bold(true)
			}
			marker = markerStyle.Render(agentQueueSelectedMarker) + base.Render(strings.Repeat(" ", inset-markerWidth))
		}
		prefix = marker + ordinal.Render(sanitizeTerminalText(row.Label)) + base.Render(gap(agentQueueHintGap))
	} else {
		prefix = base.Render(strings.Repeat(" ", lead))
	}
	return base.Render(fitStyled(prefix+body.Render(text), width))
}

func renderAgentQueueRow(row generated.AgentQueueRow, width int, removed bool, p palette) string {
	base := lipgloss.NewStyle().Background(p.SurfaceAlt()).ColorWhitespace(true)
	ordinal := textBody.style(p).Inherit(base).Foreground(p.Muted())
	ink := p.Text()
	if removed {
		ink = p.Muted()
	}
	text := textBody.style(p).Inherit(base).Foreground(ink).Strikethrough(removed)
	inset := gap(agentQueueInset)
	if width <= lipgloss.Width(inset) {
		inset = ""
	}
	lead := base.Render(inset) + ordinal.Render(sanitizeTerminalText(row.Label)) + base.Render(gap(agentQueueHintGap))
	room := max(width-lipgloss.Width(lead)-len(inset), 0)
	// A row that is not selected shows its first line; the rest of the message is counted after it.
	lines := agentQueuePreviewLines(row.Preview)
	first := lines[0]
	if len(lines) > 1 || row.MoreLines > 0 {
		first += " …"
	}
	attachment := ""
	if row.AttachmentCount > 0 {
		count := gap(agentQueueHeaderGap) + "+" + strconv.Itoa(int(row.AttachmentCount))
		if lipgloss.Width(count) < room {
			room -= lipgloss.Width(count)
			attachment = ordinal.Render(count)
		}
	}
	return base.Render(fitStyled(lead+text.Render(ansi.Truncate(first, room, "…"))+attachment, width))
}

func (m *Model) scrollAgentQueue(mouse tea.Mouse, delta int) bool {
	v := m.queueViewport
	if !v.box.Contains(mouse.X, mouse.Y) || m.floatingOverlayContains(mouse.X, mouse.Y) {
		return false
	}
	if v.bodyRows() > 0 {
		first := clampInt(m.queueScroll.first+delta, 0, max(v.items-v.bodyRows(), 0))
		if first != m.queueScroll.first {
			m.queueScroll.first = first
			m.queueScroll.hitRevision++
		}
	}
	return true
}

func agentQueueRowRef(row generated.AgentQueueRow) protocol.AgentQueueRowRef {
	return protocol.AgentQueueRowRef{ID: row.ID, Revision: row.Revision}
}

func (m Model) presentedAgentQueueHandler(layers []*lipgloss.Layer) func(tea.MouseClickMsg) {
	v := m.queueViewport
	if v.box.Height == 0 || m.pickerVisible() || m.whichKeyVisible() {
		return nil
	}
	queue, first, claim := m.agentQueue(), m.queueScroll.first, m.presentedClick
	hintZones := make([]*zoneInfo, len(queue.Hints))
	for i := range hintZones {
		hintZones[i] = m.zones.Get(agentQueueHintZone(i))
	}
	var selected, removed protocol.AgentQueueRowRef
	if index := agentQueueSelected(queue); index >= 0 {
		selected = agentQueueRowRef(queue.Pending[index])
	}
	if len(queue.Removed) > 0 {
		removed = agentQueueRowRef(queue.Removed[0])
	}
	encode := func(action generated.AgentQueueAction, row, removed protocol.AgentQueueRowRef) []byte {
		return protocol.EncodeGUIAgentQueueAction(action, queue.WorkspaceID, queue.RecordID, row, removed)
	}
	return func(click tea.MouseClickMsg) {
		if !v.box.Contains(click.X, click.Y) {
			return
		}
		for _, layer := range layers {
			bounds := uiRect{X: layer.GetX(), Y: layer.GetY(), Width: layer.Width(), Height: layer.Height()}
			if bounds.Contains(click.X, click.Y) {
				return
			}
		}
		claim.claimed = true
		for i, zone := range hintZones {
			if !zone.InBounds(click) {
				continue
			}
			action := queue.Hints[i].Action
			switch action {
			case generated.AgentQueueActionPasteBefore, generated.AgentQueueActionPasteAfter:
				// The row pair is absent only when nothing is waiting; otherwise put back needs the selected row.
				if selected != (protocol.AgentQueueRowRef{}) || len(queue.Pending) == 0 {
					claim.packet = encode(action, selected, removed)
				}
			case generated.AgentQueueActionSelect, generated.AgentQueueActionRemove, generated.AgentQueueActionEdit,
				generated.AgentQueueActionSendNow:
				claim.packet = encode(action, selected, protocol.AgentQueueRowRef{})
			case generated.AgentQueueActionClose:
				claim.packet = encode(action, protocol.AgentQueueRowRef{}, protocol.AgentQueueRowRef{})
			}
			return
		}
		if offset := click.Y - v.box.Y - len(v.header); offset >= 0 {
			index := first + offset
			line := v.line(index)
			if line.kind == agentQueueLinePending && line.index < len(queue.Pending) {
				claim.packet = encode(generated.AgentQueueActionSelect, agentQueueRowRef(queue.Pending[line.index]), protocol.AgentQueueRowRef{})
			} else if i := index - v.emptyActions; line.kind == agentQueueLineEmpty && i >= 0 && i < len(queue.Empty.Actions) && queue.Empty.Actions[i].ID == queueReturnToComposer {
				claim.packet = encode(generated.AgentQueueActionComposer, protocol.AgentQueueRowRef{}, protocol.AgentQueueRowRef{})
			}
		}
	}
}
