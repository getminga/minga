package ui

import (
	"strings"

	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
	"github.com/rivo/uniseg"
)

// agentProseRail is the lead before assistant prose and code: the transcript inset, then the prose indent. The calm transcript draws no rail glyph; the lead keeps the column the text starts in.
var agentProseRail = gap(agentTranscriptInset) + " " + gap(spaceXS)
var agentProseRailWidth = ansi.StringWidth(agentProseRail)

// agentToolRail leads an expanded tool step's preview and output lines: the transcript inset and one column, with no rail glyph, so the detail sits under the step's sentence.
var agentToolRail = gap(agentTranscriptInset) + " "

// agentTranscriptTextWidth is the columns left for text after lead on a transcript row width columns wide. The transcript inset stays clear at the right edge as well as the left, and the budget never drops under eight columns.
func agentTranscriptTextWidth(width int, lead string) int {
	return max(width-lipgloss.Width(lead)-agentTranscriptInset.cols(), 8)
}

const agentProseTabWidth = 4

// Width-dependent presentation layout. Plain rows share one wrapped string;
// styled rows retain source offsets rather than copies of the styled runs.
type agentProseLayout struct {
	plain  []string
	styled map[int][]agentProseRow
}

type agentProsePosition struct{ run, offset int }

type agentProseRow struct {
	line       int
	start, end agentProsePosition
}

func layoutAgentProse(lines []protocol.AgentStyledLine, width int) []agentProseRow {
	var rows []agentProseRow
	for lineIndex, line := range lines {
		if agentStyledLineIsAllCode(line) {
			if rows != nil {
				rows = append(rows, agentProseRow{line: lineIndex})
			}
			continue
		}
		var start agentProsePosition
		cells := 0
		var wordStart agentProsePosition
		wordColumn := 0
		space := false
		wrapped := false
		for runIndex, run := range line {
			state := -1
			for text := run.Text; text != ""; {
				cluster, rest, clusterWidth, next := uniseg.FirstGraphemeClusterInString(text, state)
				switch {
				case cluster == "\t":
					clusterWidth = agentProseTabWidth
				case len(cluster) > 1:
					// Match terminals without grapheme clustering.
					clusterWidth = displayWidth(cluster)
				}
				position := agentProsePosition{runIndex, len(run.Text) - len(text)}
				whitespace := cluster == " " || cluster == "\t"
				if space && !whitespace {
					wordStart, wordColumn = position, cells
				}
				if cells > 0 && cells+clusterWidth > width {
					if rows == nil {
						rows = make([]agentProseRow, lineIndex, lineIndex+2)
						for index := range rows {
							rows[index].line = index
						}
					}
					boundary := position
					if wordColumn > 0 && cells-wordColumn+clusterWidth <= width {
						boundary = wordStart
						cells -= wordColumn
					} else {
						cells = 0
					}
					rows = append(rows, agentProseRow{lineIndex, start, boundary})
					start, wordColumn, wrapped = boundary, 0, true
				}
				cells += clusterWidth
				space = whitespace
				text, state = rest, next
			}
		}
		if wrapped {
			rows = append(rows, agentProseRow{lineIndex, start, agentProsePosition{run: len(line)}})
		} else if rows != nil {
			rows = append(rows, agentProseRow{line: lineIndex})
		}
	}
	return rows
}

// Preserve at least four content cells when the pane has them. Decoration
// yields before text does, and measurement and rendering use the same lead.
func agentProseLeadWidth(width, preferred int) int {
	return min(preferred, max(width-4, 0))
}

func agentProseBodyWidth(width int) int {
	return max(width-agentProseLeadWidth(width, agentProseRailWidth), 1)
}

func agentPlainProseFit(kind byte, width int) (string, int) {
	preferred := agentProseRailWidth
	if kind == agentKindUser {
		preferred = agentTranscriptBodyIndent.cols()
	}
	leadWidth := agentProseLeadWidth(width, preferred)
	remaining := width - leadWidth
	rightInset := min(agentTranscriptInset.cols(), max(remaining-4, 0))
	return strings.Repeat(" ", leadWidth), max(remaining-rightInset, 1)
}

func agentPlainProseRows(message protocol.AgentChatMessage, width int) []string {
	_, bodyWidth := agentPlainProseFit(message.Kind, width)
	return agentWrappedText(message.Text, bodyWidth)
}

// Match the terminal's cell widths (including terminals without grapheme clustering).
func agentWrappedText(text string, width int) []string {
	if !strings.ContainsAny(text, "\n\t") && displayWidth(text) <= width {
		return []string{text}
	}
	text = strings.ReplaceAll(text, "\t", strings.Repeat(" ", agentProseTabWidth))
	return strings.Split(ansi.WrapWc(text, width, ""), "\n")
}

// Fit and pad with the same cell accounting used to wrap and compose the transcript.
func fitAgentTranscriptRow(value string, width int, pad lipgloss.Style) string {
	if displayWidth(value) > width {
		value = ansi.TruncateWc(value, width, "")
	}
	if remaining := width - displayWidth(value); remaining > 0 {
		value += pad.Render(strings.Repeat(" ", remaining))
	}
	return value
}

func (m Model) renderAgentPlainProseRows(kind byte, rows []string, width, start, count int) []string {
	p := m.palette()
	base := lipgloss.NewStyle().Background(p.AgentPanel())
	out := make([]string, 0, count)
	if start == 0 {
		if kind == agentKindUser {
			header := base.Bold(true).Foreground(p.Role(generated.ColorRoleYou)).Render(gap(agentTranscriptInset) + "You")
			out = append(out, base.Width(width).Render(fitStyled(header, width)))
		} else {
			out = append(out, m.renderAgentAssistantHeader(width))
		}
	}
	lead, _ := agentPlainProseFit(kind, width)
	body := base.Foreground(p.AgentText())
	for _, row := range rows[max(start-1, 0):min(start+count-1, len(rows))] {
		out = append(out, fitAgentTranscriptRow(body.Render(lead+row), width, base))
	}
	return out
}

func (m Model) renderAgentProseRows(lines []protocol.AgentStyledLine, wrapped []agentProseRow, width, start, count int) []string {
	p := m.palette()
	surface := p.AgentPanel()
	rail := lipgloss.NewStyle().Foreground(p.AgentAssistantBorder()).Background(surface).Render(strings.Repeat(" ", agentProseLeadWidth(width, agentProseRailWidth)))
	pad := lipgloss.NewStyle().Background(surface)
	bodyRows := len(lines)
	if wrapped != nil {
		bodyRows = len(wrapped)
	}
	out := make([]string, 0, count)
	for index := start; index < min(start+count, bodyRows); index++ {
		row := agentProseRow{line: index}
		if wrapped != nil {
			row = wrapped[index]
		}
		line := lines[row.line]
		if agentStyledLineIsAllCode(line) {
			body := m.renderAgentStyledLine(line, agentProseBodyWidth(width))
			out = append(out, lipgloss.NewStyle().Background(surface).Width(width).Render(fitStyled(rail+body, width)))
			continue
		}
		var body strings.Builder
		if row.start == row.end {
			row.end = agentProsePosition{run: len(line)}
		}
		for ri := row.start.run; ri < len(line) && ri <= row.end.run; ri++ {
			run := line[ri]
			from, to := 0, len(run.Text)
			if ri == row.start.run {
				from = row.start.offset
			}
			if ri == row.end.run {
				to = row.end.offset
			}
			if from < to {
				body.WriteString(agentStyledRunStyle(run, surface).TabWidth(agentProseTabWidth).Render(run.Text[from:to]))
			}
		}
		out = append(out, fitAgentTranscriptRow(rail+body.String(), width, pad))
	}
	return out
}
