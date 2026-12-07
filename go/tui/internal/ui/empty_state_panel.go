package ui

import (
	"image/color"
	"regexp"
	"strings"

	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

// Project home wire section ids and item kinds (#4056), mirrored from the
// BEAM encoder (Minga.Frontend.Adapter.GUI.EmptyStateEncoder).
const (
	emptyStateSectionRecent   byte = 1
	emptyStateSectionProjects byte = 4
	emptyStateSectionTasks    byte = 5
	emptyStateSectionNext     byte = 6

	emptyStateKindRecentFile byte = 1
	emptyStateKindAction     byte = 2
	emptyStateKindProject    byte = 4
	emptyStateKindTask       byte = 5
)

// Home uses the empty-state anatomy's inset and key column. Its extra detail
// follows the shared list-row rhythm.
const (
	homeInset        = emptyStateInset
	homeKeyToLabel   = emptyStateKeyColumnGap
	homeLabelToMuted = spaceXL
)

// focusableEmptyStateItems returns the home rows that take focus and clicks,
// in display order: every row is activatable.
func focusableEmptyStateItems(state protocol.EmptyState) []protocol.EmptyStateItem {
	items := make([]protocol.EmptyStateItem, 0, 16)
	for _, section := range state.Sections {
		items = append(items, section.Items...)
	}
	return items
}

func emptyStateFocusedIndex(items []protocol.EmptyStateItem, focusedID string) int {
	for i, item := range items {
		if item.ID == focusedID {
			return i
		}
	}
	return -1
}

// effectiveEmptyFocus resolves the focused item id, preferring the locally
// echoed focus so j/k feel instant, and falling back to the BEAM-authoritative
// focused_id from the last frame.
func (m Model) effectiveEmptyFocus(state protocol.EmptyState) string {
	if m.localPresentation.previewEmptyStateIndex != nil {
		items := focusableEmptyStateItems(state)
		idx := *m.localPresentation.previewEmptyStateIndex
		if idx >= 0 && idx < len(items) {
			return items[idx].ID
		}
	}
	return state.FocusedID
}

// renderEmptyState draws the project home, *home* (#4056): the header that
// says where you are, then recent files or projects, Minga's tasks and the
// next actions. It returns exactly bodyHeight editor-column lines; rows below
// the bottom are clipped, so the header and first rows always fit first.
func (m Model) renderEmptyState(state protocol.EmptyState) []string {
	width := m.layout.body.Width
	height := max(m.bodyHeight(), 1)
	focusID := m.effectiveEmptyFocus(state)
	p := m.palette()

	lines := make([]string, 0, height)
	for i := 0; i < homeInset.rows() && height > 8; i++ {
		lines = append(lines, m.homeBlank(width))
	}

	header := lipgloss.NewStyle().Foreground(p.Text()).Background(m.editorBackground()).Bold(true).Render(state.Title)
	if state.Path != "" {
		header += gap(spaceLG) + lipgloss.NewStyle().Foreground(p.Muted()).Background(m.editorBackground()).Render(state.Path)
	}
	for _, line := range wrapHomeStyles(header, max(width-homeInset.cols()-spaceLG.cols(), 1)) {
		lines = append(lines, padExactWith(m.emptyBg().Render(gap(homeInset))+line, width, m.emptyBg()))
	}
	focusedStart, focusedEnd := 0, 0
	for _, line := range []string{state.Status, state.Note} {
		if line != "" {
			lines = append(lines, m.homeText(line, p.Muted(), false, width))
		}
	}

	for _, section := range state.Sections {
		lines = append(lines, m.homeBlank(width))
		// Section labels sit below the title in the hierarchy: muted, not the title's colour.
		lines = append(lines, m.homeText(section.Title, p.Muted(), true, width))
		if len(section.Items) == 0 && section.Empty != "" {
			lines = append(lines, m.homeText(section.Empty, p.Muted(), false, width))
			continue
		}
		keyWidth := homeKeyWidth(section)
		for _, item := range section.Items {
			focused := item.ID == focusID
			if focused {
				focusedStart = len(lines)
			}
			lines = append(lines, strings.Split(m.homeRow(item, keyWidth, width, focused), "\n")...)
			if focused {
				focusedEnd = len(lines)
			}
		}
	}

	blank := m.homeBlank(width)
	for len(lines) < height {
		lines = append(lines, blank)
	}
	// Keep the selected row in view when the project has more rows than fit.
	start := 0
	if focusedEnd > height {
		start = min(focusedEnd-height, focusedStart)
	}
	return takeLines(lines[start:], height)
}

// homeKeyWidth is the fixed key column of a section: the widest number or
// chord, so labels line up the way the empty-state anatomy asks.
func homeKeyWidth(section protocol.EmptyStateSection) int {
	widest := 0
	for _, item := range section.Items {
		widest = max(widest, lipgloss.Width(homeKey(item)))
	}
	return widest
}

// homeKey is what a row's key column shows: the number key, the chord, or a
// task's state glyph.
func homeKey(item protocol.EmptyStateItem) string {
	switch {
	case item.JumpKey != "":
		return item.JumpKey
	case item.Chord != "":
		return item.Chord
	case item.Kind == emptyStateKindTask:
		if state, ok := homeState(item.State); ok {
			return state.Token().Glyph
		}
		return "○"
	default:
		return ""
	}
}

// homeState maps a design-token state name from the wire to its token.
func homeState(name string) (generated.SpineState, bool) {
	for _, state := range generated.SpineStates {
		if state.Token().ID == name {
			return state, true
		}
	}
	return generated.StateWorking, false
}

// homeRow draws one row: the key column in the accent colour (a task's glyph
// in its state colour), the label, then muted detail and meta. The focused row
// has a full-width selection background and a leading edge in the row colour.
func (m Model) homeRow(item protocol.EmptyStateItem, keyWidth int, width int, focused bool) string {
	p := m.palette()
	var rowBg color.Color = m.editorBackground()
	text := p.Text()
	muted := p.Muted()
	if focused {
		rowBg = p.Selection()
		text = p.SelectionText()
		muted = p.SelectionText()
	}
	base := lipgloss.NewStyle().Foreground(text).Background(rowBg)

	keyColor := p.Accent()
	stateColor := muted
	if item.Kind == emptyStateKindTask {
		if state, ok := homeState(item.State); ok {
			keyColor = p.State(state)
			stateColor = p.State(state)
		}
	}

	key := homeKey(item)
	keyCell := lipgloss.NewStyle().Foreground(keyColor).Background(rowBg).Bold(true).Render(key)
	keyPad := base.Render(strings.Repeat(" ", max(keyWidth-lipgloss.Width(key), 0)))
	edge := base.Render(" ")
	if focused {
		edge = base.Foreground(keyColor).Render("▌")
	}
	prefix := edge + base.Render(strings.Repeat(" ", max(homeInset.cols()-lipgloss.Width(edge), 0))) + keyCell + keyPad + base.Render(gap(homeKeyToLabel))
	if item.Kind == emptyStateKindRecentFile && strings.TrimSpace(item.Icon) != "" {
		prefix += m.emptyIcon(item, rowBg, text, focused) + base.Render(" ")
	}
	row := base.Bold(focused).Render(item.Label)

	if item.Detail != "" {
		detailColor := muted
		if item.Kind == emptyStateKindTask {
			detailColor = stateColor
		}
		row += base.Render(gap(homeLabelToMuted)) + lipgloss.NewStyle().Foreground(detailColor).Background(rowBg).Render(item.Detail)
	}
	if item.Meta != "" {
		row += base.Render(gap(homeLabelToMuted)) + lipgloss.NewStyle().Foreground(muted).Background(rowBg).Render(item.Meta)
	}

	// Wrap rather than discard a destination's distinguishing path or state.
	// The entire marked row (including continuations) activates the same ID.
	labelColumn := lipgloss.Width(prefix)
	wrapped := wrapHomeStyles(row, max(width-labelColumn-spaceLG.cols(), 1))
	for i, line := range wrapped {
		if i == 0 {
			line = prefix + line
		} else {
			line = base.Render(strings.Repeat(" ", labelColumn)) + line
		}
		wrapped[i] = padExactWith(line, width, base)
	}
	return m.zones.Mark(zoneIDEmptyStateItem(item.ID), strings.Join(wrapped, "\n"))
}

var homeSGR = regexp.MustCompile(`\x1b\[[0-9;:]*m`)

// Wrap inserts newlines inside Lip Gloss style runs. Close each line and
// reopen the active run on the next before adding independent styled padding.
func wrapHomeStyles(text string, width int) []string {
	lines := strings.Split(ansi.Wrap(text, width, "/"), "\n")
	active := ""
	for i, line := range lines {
		lines[i] = active + line
		for _, sgr := range homeSGR.FindAllString(line, -1) {
			switch sgr {
			case "\x1b[m", "\x1b[0m":
				active = ""
			default:
				active += sgr
			}
		}
		if active != "" {
			lines[i] += ansi.ResetStyle
		}
	}
	return lines
}

// homeText draws one header or section line at the inset.
func (m Model) homeText(text string, fg color.Color, bold bool, width int) string {
	bg := m.emptyBg()
	style := lipgloss.NewStyle().Foreground(fg).Background(m.editorBackground()).Bold(bold)
	return padExactWith(bg.Render(gap(homeInset))+style.Render(text), width, bg)
}

func (m Model) homeBlank(width int) string {
	return m.emptyBg().Render(strings.Repeat(" ", width))
}

func (m Model) emptyBg() lipgloss.Style {
	return lipgloss.NewStyle().Background(m.editorBackground())
}

// padExactWith pads (or truncates) a styled fragment to exactly width, filling
// with the given background style.
func padExactWith(fragment string, width int, bg lipgloss.Style) string {
	vis := lipgloss.Width(fragment)
	if vis == width {
		return fragment
	}
	if vis > width {
		return lipgloss.NewStyle().Inline(true).MaxWidth(width).Render(fragment)
	}
	return fragment + bg.Render(strings.Repeat(" ", width-vis))
}

// emptyIcon renders a file row's devicon glyph in its wire colour, in a fixed
// two-cell slot so the label column never shifts with glyph widths.
// emptyIcon draws a file's icon in its file-type colour, or in the row's text
// colour on the focused row.
func (m Model) emptyIcon(item protocol.EmptyStateItem, rowBg color.Color, textColor color.Color, focused bool) string {
	style := lipgloss.NewStyle().Background(rowBg).Width(wideGlyphCols).MaxWidth(wideGlyphCols)
	if item.IconColor != 0 && !focused {
		style = style.Foreground(lipgloss.Color(iconColorHex(item.IconColor)))
	} else {
		style = style.Foreground(textColor)
	}
	return style.Render(strings.TrimSpace(item.Icon))
}
