package ui

import (
	"strings"

	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

const agentPromptCompletionMaxRows = 8

func agentPromptCompletionRows(completion protocol.AgentPromptCompletion, available int) int {
	return min(len(completion.Candidates), min(max(available, 0), agentPromptCompletionMaxRows))
}

// The BEAM sends the entire list and selected index. Only the visible slice is
// a terminal presentation fact; no selection or filtering occurs here.
func (m Model) renderAgentPromptCompletion(completion protocol.AgentPromptCompletion, width, available int) []string {
	rows := agentPromptCompletionRows(completion, available)
	if rows == 0 {
		return nil
	}
	selected := int(completion.Selected)
	first := 0
	if selected < len(completion.Candidates) {
		first = max(selected-rows+1, 0)
	}
	lines := make([]string, 0, rows)
	for index := first; index < first+rows; index++ {
		lines = append(lines, m.renderAgentPromptCandidate(completion.Candidates[index], index == selected, width))
	}
	return lines
}

func (m Model) renderAgentPromptCandidate(candidate protocol.AgentPromptCandidate, selected bool, width int) string {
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
	lead := ""
	if width > 2 {
		lead = base.Render(marker + gap(spaceXS))
	}
	room := width - lipgloss.Width(lead)
	name := ansi.Truncate(sanitizeTerminalText(candidate.Name), room, "…")
	line := lead + base.Bold(selected).Render(name)
	// Keep the identifier readable first. Descriptions use only the remaining
	// cells, with an ellipsis instead of wrapping into the prompt below.
	detail := strings.TrimSpace(sanitizeTerminalText(candidate.Description))
	detailRoom := room - lipgloss.Width(name) - listRowTitleToMeta.cols()
	if detail != "" && detailRoom > 0 {
		line += base.Foreground(muted).Render(gap(listRowTitleToMeta) + ansi.Truncate(detail, detailRoom, "…"))
	}
	return renderPadded(base.Width(width), line, width)
}
