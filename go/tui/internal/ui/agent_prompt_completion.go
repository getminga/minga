package ui

import (
	"net/url"
	"strings"

	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/internal/protocol"
)

const agentPromptCompletionMaxRows = 8

// zonePrefixAgentPromptCompletion marks one displayed completion row with the
// id the BEAM authored for it, so a click accepts exactly that row.
const zonePrefixAgentPromptCompletion = "agent:prompt-completion:"

// semanticSurfaceAgentPromptCompletion is semantic_item_activate surface 7.
const semanticSurfaceAgentPromptCompletion = 7

func agentPromptCompletionZoneID(id string) string {
	return zonePrefixAgentPromptCompletion + url.QueryEscape(id)
}

func agentPromptCompletionZonePacket(zoneID string) []byte {
	escaped, ok := strings.CutPrefix(zoneID, zonePrefixAgentPromptCompletion)
	if !ok {
		return nil
	}
	id, err := url.QueryUnescape(escaped)
	if err != nil {
		return nil
	}
	return protocol.EncodeGUISemanticItemActivate(semanticSurfaceAgentPromptCompletion, 1, 0, []byte(id))
}

// agentPromptCompletionRows is how many rows the popup paints over the rows
// above the composer: its candidates, then its note, within available.
func agentPromptCompletionRows(completion protocol.AgentPromptCompletion, available int) int {
	available = max(available, 0)
	rows := min(len(completion.Candidates), min(available, agentPromptCompletionMaxRows))
	if completion.Note != "" && rows < available {
		rows++
	}
	return rows
}

// renderAgentPromptCompletion draws the popup. It floats: callers paint these
// lines over the rows directly above the composer and never give it rows of
// its own, so opening, narrowing and closing it moves nothing else. The BEAM
// sends the visible window and the selection within it; nothing is filtered or
// reordered here.
func (m Model) renderAgentPromptCompletion(completion protocol.AgentPromptCompletion, width, available int) []string {
	rows := agentPromptCompletionRows(completion, available)
	if rows == 0 {
		return nil
	}
	selected := int(completion.Selected)
	shown := min(len(completion.Candidates), rows)
	first := 0
	if selected < len(completion.Candidates) {
		first = max(selected-shown+1, 0)
	}
	lines := make([]string, 0, rows)
	for index := first; index < first+shown; index++ {
		candidate := completion.Candidates[index]
		line := m.renderAgentPromptCandidate(candidate, completion.Type == 0, index == selected, width)
		lines = append(lines, m.zones.Mark(agentPromptCompletionZoneID(candidate.ID), line))
	}
	if len(lines) < rows {
		lines = append(lines, m.renderAgentPromptCompletionNote(completion.Note, width))
	}
	return lines
}

// The note ("+N more" or "Type to search files") is drawn exactly as sent, in
// the quiet colour, aligned with the row titles.
func (m Model) renderAgentPromptCompletionNote(note string, width int) string {
	p := m.palette()
	style := lipgloss.NewStyle().Foreground(p.PopupMutedText()).Background(p.PopupSurface()).ColorWhitespace(true)
	lead := ""
	if width > 2 {
		lead = " " + gap(spaceXS)
	}
	text := ansi.Truncate(sanitizeTerminalText(note), max(width-lipgloss.Width(lead), 0), "…")
	return renderPadded(style.Width(width), style.Render(lead+text), width)
}

// A file row leads with the file name and follows with its directory, which
// shortens in the middle so both ends stay readable; the name only shortens
// once the directory has gone. A slash row's description shortens at its end.
// The tag sits right-aligned and drops before the name shortens.
func (m Model) renderAgentPromptCandidate(candidate protocol.AgentPromptCandidate, file, selected bool, width int) string {
	p := m.palette()
	bg, fg := p.PopupSurface(), p.PopupText()
	muted := p.PopupMutedText()
	marker := " "
	if selected {
		bg, fg = p.PopupSelection(), p.PopupSelectionText()
		muted = fg
		marker = "▌"
	}
	base := lipgloss.NewStyle().Foreground(fg).Background(bg).ColorWhitespace(true)
	quiet := base.Foreground(muted)
	lead := ""
	if width > 2 {
		lead = base.Render(marker + gap(spaceXS))
	}
	room := max(width-lipgloss.Width(lead)-listRowTrailingInset.cols(), 0)

	tag := strings.TrimSpace(sanitizeTerminalText(candidate.Tag))
	tagRoom := 0
	if tag != "" {
		tagRoom = lipgloss.Width(tag) + listRowTitleToMeta.cols()
	}
	name := ansi.Truncate(sanitizeTerminalText(candidate.Name), room, "…")
	if lipgloss.Width(name)+tagRoom > room {
		tag, tagRoom = "", 0
	}
	line := lead + base.Bold(selected).Render(name)
	used := lipgloss.Width(name)

	detail := strings.TrimSpace(sanitizeTerminalText(candidate.Description))
	detailRoom := room - used - tagRoom - listRowTitleToMeta.cols()
	if detail != "" && detailRoom > 0 {
		if file {
			detail = truncateMiddle(detail, detailRoom)
		} else {
			detail = ansi.Truncate(detail, detailRoom, "…")
		}
		line += quiet.Render(gap(listRowTitleToMeta) + detail)
		used += listRowTitleToMeta.cols() + lipgloss.Width(detail)
	}
	if tag != "" {
		line += base.Render(strings.Repeat(" ", max(room-used-lipgloss.Width(tag), 0))) + quiet.Render(tag)
	}
	return renderPadded(base.Width(width), line, width)
}

// truncateMiddle shortens text to width cells by replacing its middle with
// "…", keeping its start and its end.
func truncateMiddle(text string, width int) string {
	if ansi.StringWidth(text) <= width {
		return text
	}
	if width <= 1 {
		return ansi.Truncate(text, width, "")
	}
	tail := (width - 1) / 2
	head := width - 1 - tail
	return ansi.Truncate(text, head, "") + "…" + ansi.TruncateLeft(text, ansi.StringWidth(text)-tail, "")
}

// agentPromptCompletionBox is where the popup paints in the presented View, so
// controls it covers (a question card's actions) do not take its clicks.
func (m Model) agentPromptCompletionBox() uiRect {
	chat, ok := m.agentChat()
	body := m.parentAgentBody()
	if !ok || !chat.Visible || body.Width <= 0 || body.Height <= 0 {
		return uiRect{}
	}
	width := max(body.Width-2, 1)
	budget := body.Height - agentPanelHeaderRows(body.Height)
	composer := agentComposerAllocation(chat, width, m.agentComposerBudget(chat, budget))
	above := budget - composer.height - m.queueViewport.box.Height
	rows := agentPromptCompletionRows(chat.Completion, above)
	bottom := m.layout.body.Y + body.Y + body.Height - composer.height - m.queueViewport.box.Height
	return uiRect{X: m.layout.body.X + body.X, Y: bottom - rows, Width: body.Width, Height: rows}
}
