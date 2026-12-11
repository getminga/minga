package ui

import (
	"hash/maphash"
	"image/color"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
	"github.com/rivo/uniseg"
)

var outputLevelNames = [protocol.OutputLevelCount]string{"DEBUG", "INFO ", "WARN ", "ERROR"}
var outputSubsystemNames = [protocol.OutputSubsystemCount]string{"editor", "lsp", "parser", "git", "render", "agent", "zig", "gui"}

const outputDrawerLayerZ = 2

type outputDrawerHit struct {
	box    uiRect
	intent outputDrawerIntent
}

type outputDrawerPress struct {
	target outputDrawerTarget
	intent outputDrawerIntent
}

type outputDrawerPresentation struct {
	box    uiRect
	target outputDrawerTarget
	hits   []outputDrawerHit
	layer  *lipgloss.Layer
}

func (p *outputDrawerPresentation) hit(x, y, width int, intent outputDrawerIntent) {
	p.hits = append(p.hits, outputDrawerHit{uiRect{p.box.X + x, p.box.Y + y, width, 1}, intent})
}

func (m Model) outputDrawerControlRows() int {
	body := m.layout.drawer.Height - 2
	if body < 2 {
		return 0
	}
	if body >= 3 && m.output.Query != "" {
		return 2
	}
	return 1
}

func (m Model) outputDrawerRowHeight() int {
	return max(m.layout.drawer.Height-2-m.outputDrawerControlRows(), 0)
}

func (m Model) presentOutputDrawer() outputDrawerPresentation {
	d, box := m.output, m.layout.drawer
	if d.Offer == 0 || box.Width < 3 || box.Height == 0 {
		return outputDrawerPresentation{}
	}
	view := outputDrawerPresentation{box: box, target: d.target()}
	p := m.palette()
	focused := m.outputDrawerFocused()
	frame := m.tasksDrawerFrame(focused)
	edge := lipgloss.RoundedBorder()
	width, bodyHeight := frame.contentWidth(box.Width), frame.contentHeight(box.Height)
	text := frame.surface.Foreground(p.Text())
	button := text.Bold(true)
	inset := gap(drawerHeaderInset)
	state := "On hold"
	other := outputControl{"G Latest", outputDrawerIntent{action: protocol.OutputLatest}}
	if d.Follow != 0 && d.anchor == 0 {
		state = "Following"
		if len(d.Rows) > 0 && m.outputDrawerRowHeight() > 0 {
			other = outputControl{"H Hold", outputDrawerIntent{action: protocol.OutputScrolledAway, value: d.Rows[d.start(m.outputDrawerRowHeight())].ID}}
		} else {
			other = outputControl{}
		}
	}
	close := outputControl{"q Close", outputDrawerIntent{action: protocol.OutputClose}}
	if width < displayWidth(close.label)+drawerHeaderInset.cols() {
		close.label = "Close"
	}
	var header string
	if displayWidth(close.label) <= width {
		start := width - displayWidth(close.label)
		view.hit(1+start, 0, displayWidth(close.label), close.intent)
		left := drawerTitleText.style(p).Background(p.Surface()).Render(inset + sanitizeTerminalText(d.Title))
		left += text.Render(gap(drawerTitleToCounts) + state)
		header = padTo(clipText(left, max(start-drawerHeaderInset.cols(), 0)), start, frame.surface) + button.Render(close.label)
	} else {
		header = text.Render(clipText(sanitizeTerminalText(d.Title), width))
	}
	top := diagnosticsEdge(frame, edge.TopLeft, edge.Top, edge.TopRight, header, width)
	lines := []string{top}
	if box.Height == 1 {
		view.layer = lipgloss.NewLayer(top).X(box.X).Y(box.Y).Z(outputDrawerLayerZ)
		return view
	}

	body := make([]string, 0, bodyHeight)
	controls := m.outputDrawerControlRows()
	var controlsFit bool
	if controls > 0 {
		var line string
		line, controlsFit = view.controls(button, width, 1, outputFilterControls(d.GuiOutputDrawerFields, other)...)
		body = append(body, line)
		if controls == 2 {
			body = append(body, text.Render(clipWithEllipsis(inset+"Search:"+gap(promptLabelToQuery)+sanitizeTerminalText(d.Query), width)))
		}
	}
	height := m.outputDrawerRowHeight()
	if len(d.Rows) == 0 && height > 0 {
		body = append(body, text.Render(clipText(inset+"No matching messages", width)))
	}
	first := d.start(height)
	for index := first; index < min(first+height, len(d.Rows)); index++ {
		row := d.Rows[index]
		body = append(body, view.row(p, row, outputRowFill(p, row.Level, index), d.SelectedID == row.ID, focused, 1+len(body), width))
	}
	var footer string
	if !controlsFit && other.label != "" {
		footer, _ = view.controls(button, width, box.Height-1, other)
	}
	if focused && len(d.Rows) > 0 {
		hint := "j/k Move"
		if selected, ok := d.row(d.SelectedID); ok && selected.HasSource != 0 {
			hint += gap(drawerHintToHint) + "Enter Visit"
		}
		footer += text.Render(gap(drawerHintToHint) + hint)
	}
	for len(body) < bodyHeight {
		body = append(body, "")
	}
	lines = append(lines, frame.renderSides(box.Width, body)...)
	lines = append(lines, diagnosticsEdge(frame, edge.BottomLeft, edge.Bottom, edge.BottomRight, footer, width))
	view.layer = lipgloss.NewLayer(strings.Join(lines, "\n")).X(box.X).Y(box.Y).Z(outputDrawerLayerZ)
	return view
}

type outputControl struct {
	label  string
	intent outputDrawerIntent
}

// The filters read in the BEAM's words, each after its real key, and Reset
// filters is offered only once a filter differs from the preset's defaults.
func outputFilterControls(d generated.GuiOutputDrawerFields, other outputControl) []outputControl {
	levels, sources := sanitizeTerminalText(d.LevelLabel), sanitizeTerminalText(d.SubsystemLabel)
	if levels == "" {
		levels = "Levels"
	}
	if sources == "" {
		sources = "Sources"
	}
	controls := []outputControl{
		{"l " + levels, outputDrawerIntent{action: protocol.OutputOpenLevels}},
		{"s " + sources, outputDrawerIntent{action: protocol.OutputOpenSubsystems}},
		{"/ Search", outputDrawerIntent{action: protocol.OutputOpenQuery}},
	}
	if d.FiltersChanged != 0 {
		controls = append(controls, outputControl{"r Reset filters", outputDrawerIntent{action: protocol.OutputResetFilters}})
	}
	return append(controls, other)
}

func (p *outputDrawerPresentation) controls(style lipgloss.Style, width, y int, controls ...outputControl) (string, bool) {
	var line strings.Builder
	x := drawerBodyInset.cols()
	for _, control := range controls {
		if control.label == "" {
			continue
		}
		cells := displayWidth(control.label)
		if x+cells > width {
			return line.String(), false
		}
		if line.Len() == 0 {
			line.WriteString(style.Render(gap(drawerBodyInset)))
		} else {
			line.WriteString(style.Render(gap(drawerHintToHint)))
		}
		key, action, _ := strings.Cut(control.label, " ")
		line.WriteString(style.Bold(true).Render(key))
		line.WriteString(style.Bold(false).Render(" " + action))
		p.hit(1+x, y, cells, control.intent)
		x += cells + drawerHintToHint.cols()
	}
	return line.String(), true
}

// A row reads severity, message, then its source and time dimmed at the
// right. Alternate rows share a faint fill so neighbours stay apart, and a
// warning or error row is tinted and marked at its leading edge.
func (v *outputDrawerPresentation) row(p palette, row generated.OutputDrawerRow, fill color.Color, selected, focused bool, y, width int) string {
	background := fill
	if selected {
		background = p.SurfaceAlt()
		if focused {
			background = p.AccentWash()
		}
	}
	style := lipgloss.NewStyle().Background(background).Foreground(p.Text())
	dim := style.Foreground(p.Muted())
	mark := style.Render(gap(listRowGlyphToTitle))
	if selected || row.Level >= 2 {
		mark = style.Foreground(outputLevelColor(p, row.Level)).Render("▌")
	}
	levelStyle := style.Bold(true)
	if row.Level >= 2 {
		levelStyle = levelStyle.Foreground(outputLevelColor(p, row.Level))
	}
	lead := mark + style.Render(gap(listRowGlyphToTitle)) + levelStyle.Render(outputLevelNames[row.Level]) +
		style.Render(gap(listRowGlyphToTitle))
	meta := outputSubsystemNames[row.Subsystem]
	if row.TsSecs != 0 && width >= 72 {
		meta += gap(listRowGlyphToTitle) + time.Unix(int64(row.TsSecs), 0).UTC().Format("15:04:05")
	}
	visit := "Visit"
	trailing := listRowTrailingInset.cols()
	source := row.HasSource != 0
	room := width - displayWidth(lead) - trailing
	if source && room > displayWidth(visit)+listRowTitleToMeta.cols() {
		room -= displayWidth(visit) + listRowTitleToMeta.cols()
	} else {
		source = false
	}
	metaWidth := displayWidth(meta)
	if room < metaWidth+listRowTitleToMeta.cols()+1 {
		metaWidth = 0
	}
	messageWidth := room
	if metaWidth > 0 {
		messageWidth -= metaWidth + listRowTitleToMeta.cols()
	}
	line := clipText(lead, width)
	if messageWidth > 0 {
		line += style.Render(fitOutputText(row.Text, messageWidth))
	}
	v.hit(1, y, width, outputDrawerIntent{action: protocol.OutputSelect, value: row.ID})
	right := width - trailing
	if source {
		right -= displayWidth(visit) + listRowTitleToMeta.cols()
	}
	if metaWidth > 0 {
		line = padTo(line, right-metaWidth, style) + dim.Render(meta)
	}
	if source {
		x := width - displayWidth(visit) - trailing
		line = padTo(line, x, style) + style.Bold(true).Underline(true).Render(visit)
		v.hit(1+x, y, displayWidth(visit), outputDrawerIntent{action: protocol.OutputVisit, value: row.ID})
	}
	return padTo(line, width, style)
}

// outputRowFill separates neighbouring rows with a faint alternate fill and
// tints warnings and errors, all on the drawer's own surface.
func outputRowFill(p palette, level byte, index int) color.Color {
	switch {
	case level == 2:
		return p.blendSlots(themePopupBG, themeWarningFG, 0.12)
	case level >= 3:
		return p.blendSlots(themePopupBG, themeDiagnosticError, 0.12)
	case index%2 == 1:
		return p.blendSlots(themePopupBG, themeEditorFG, 0.05)
	default:
		return p.PopupSurface()
	}
}

// Log rows are already plain text. Read only enough graphemes to establish
// the clipped prefix instead of measuring the full retained message.
func fitOutputText(text string, width int) string {
	if width <= 0 {
		return ""
	}
	cells, prefix := 0, 0
	for g := uniseg.NewGraphemes(text); g.Next(); {
		cells += g.Width()
		if cells > width {
			if next, _ := utf8.DecodeRuneInString(text[prefix:]); !unicode.IsSpace(next) {
				if gap := strings.LastIndexFunc(text[:prefix], unicode.IsSpace); gap > 0 {
					prefix = gap
				}
			}
			return strings.TrimRightFunc(text[:prefix], unicode.IsSpace) + "…"
		}
		if cells < width {
			_, prefix = g.Positions()
		}
	}
	return text
}

func outputLevelColor(p palette, level byte) color.Color {
	switch level {
	case 0:
		return p.Muted()
	case 1:
		return p.Info()
	case 2:
		return p.Warning()
	default:
		return p.Error()
	}
}

func (v outputDrawerPresentation) press(click tea.MouseClickMsg, layers []*lipgloss.Layer) (outputDrawerPress, bool) {
	if !v.box.Contains(click.X, click.Y) || v.layer == nil {
		return outputDrawerPress{}, false
	}
	for _, layer := range layers {
		box := uiRect{layer.GetX(), layer.GetY(), layer.Width(), layer.Height()}
		if layer.GetZ() > outputDrawerLayerZ && box.Contains(click.X, click.Y) {
			return outputDrawerPress{}, false
		}
	}
	// A row's explicit Visit action wins over its wider selection hit.
	for i := len(v.hits) - 1; i >= 0; i-- {
		if hit := v.hits[i]; hit.box.Contains(click.X, click.Y) {
			return outputDrawerPress{v.target, hit.intent}, true
		}
	}
	return outputDrawerPress{}, true
}

func (v outputDrawerPresentation) stamp() uint64 {
	if v.layer == nil {
		return 0
	}
	stamp := maphash.Comparable(actMenuHitSeed, v.target) ^ maphash.Comparable(actMenuHitSeed, v.box)
	for _, hit := range v.hits {
		stamp ^= maphash.Comparable(actMenuHitSeed, hit)
	}
	return stamp
}
