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
	sharedreview "github.com/getminga/minga/go/internal/review"
	"github.com/rivo/uniseg"
)

type taskReviewHit struct {
	box    uiRect
	target taskReviewTarget
	line   uint32
	field  uint16
	action byte
	bulk   bool
	text   string
}

type taskReviewPane struct {
	box             uiRect
	target          taskReviewTarget
	focusGeneration uint64
	selected        uint32
}

type taskReviewCursor struct {
	window  uint16
	x, y    int
	visible bool
}

type taskReviewPaint struct {
	panes      []taskReviewPane
	hits       []taskReviewHit
	cursor     taskReviewCursor
	more       taskReviewMore
	moreBox    uiRect
	backBox    uiRect
	nextBox    uiRect
	morePage   int
	morePages  int
	moreLayer  *lipgloss.Layer
	moreHits   []taskReviewHit
	diff, jump taskReviewHit
}

func (m Model) addTaskReviewBody(window protocol.WindowContent, review taskReviewState, box uiRect, add func(uiRect, []string)) {
	width, height := box.Width-2, box.Height-2
	x, y := box.X+1, box.Y+1
	screen := uiRect{X: m.layout.body.X + box.X, Y: m.layout.body.Y + box.Y, Width: box.Width, Height: box.Height}
	if p := m.taskReviewPaint; p != nil {
		p.panes = append(p.panes, taskReviewPane{screen, review.Target, window.AccessibilityGeneration, review.Selected})
	}
	start := m.presentationSourceStart(window, height)
	// Paint the exact committed row order and local presentation offset.
	// Stationary header and action nodes have reserved non-body line IDs.
	painted := m.windowVisibleRows(window, start, height)
	lines := make([]string, 0, height)
	selectedFile := review.SelectedFile()
	blank := lipgloss.NewStyle().Background(m.editorBackground()).Render(strings.Repeat(" ", width))
	for offset, row := range painted.rows {
		node, exists := review.ByLine[row.BufferLine]
		if !exists || sharedreview.IsPinned(node) {
			lines = append(lines, blank)
			continue
		}
		line := m.renderTaskReviewNode(window, review, node, row, painted.index(offset), start+offset-m.presentationPayloadStart(window), start+offset, width, m.layout.body.X+x, m.layout.body.Y+y+offset, selectedFile)
		lines = append(lines, line)
	}
	for len(lines) < height {
		lines = append(lines, blank)
	}
	add(uiRect{X: x, Y: y}, lines)
}

func (m Model) reviewFieldStyle(base lipgloss.Style, field generated.TaskReviewField, selected bool) lipgloss.Style {
	p := m.palette()
	switch field.Role {
	case generated.TaskReviewFieldRoleTitle, generated.TaskReviewFieldRoleSection:
		return base.Bold(true)
	case generated.TaskReviewFieldRoleMeta, generated.TaskReviewFieldRoleConnector, generated.TaskReviewFieldRolePosition:
		return base.Foreground(p.Muted())
	case generated.TaskReviewFieldRoleDone, generated.TaskReviewFieldRoleAdded, generated.TaskReviewFieldRoleAddition, generated.TaskReviewFieldRoleKeepKey:
		return base.Foreground(p.GitAdded())
	case generated.TaskReviewFieldRoleRemoved, generated.TaskReviewFieldRoleRemoval, generated.TaskReviewFieldRoleRejectKey:
		return base.Foreground(p.GitDeleted())
	case generated.TaskReviewFieldRoleBlocked:
		return base.Foreground(p.Warning())
	case generated.TaskReviewFieldRoleCurrent:
		if selected {
			return base.Foreground(p.Role(generated.ColorRoleMinga)).Bold(true)
		}
	case generated.TaskReviewFieldRoleKey, generated.TaskReviewFieldRolePrimaryKey, generated.TaskReviewFieldRolePrimaryAction:
		return base.Foreground(p.Accent()).Bold(true)
	case generated.TaskReviewFieldRoleState:
		if state, ok := generated.SpineStateFromWire(field.State); ok {
			return base.Foreground(p.State(state))
		}
	}
	return base
}

// A clipped field keeps only real graphemes in its source-column mapping.
// The ellipsis is presentation chrome, never a hidden logical character.
type reviewFieldSlice struct {
	text          string
	offset        int
	before, after string
}

func reviewFieldClip(text string, room int, suffix bool) reviewFieldSlice {
	if room <= 0 {
		return reviewFieldSlice{}
	}
	width := displayWidth(text)
	if width <= room {
		return reviewFieldSlice{text: text}
	}
	if suffix {
		for gs := uniseg.NewGraphemes(text); gs.Next(); {
			width -= displayWidth(gs.Str())
			if width <= room-1 {
				_, end := gs.Positions()
				return reviewFieldSlice{text: text[end:], offset: end, before: "…"}
			}
		}
		return reviewFieldSlice{offset: len(text), before: "…"}
	}
	end, cells := 0, 0
	for gs := uniseg.NewGraphemes(text); gs.Next(); {
		cells += displayWidth(gs.Str())
		if cells > room-1 {
			break
		}
		_, end = gs.Positions()
	}
	return reviewFieldSlice{text: text[:end], after: "…"}
}

func (m Model) renderTaskReviewNode(window protocol.WindowContent, review taskReviewState, node generated.TaskReviewNode, row protocol.WindowRow, index, content, rank, width, x, y int, selectedFile string) string {
	p := m.palette()
	selected := node.Line == review.Selected
	cursorRank, cursorCol, hasCursor := m.windowCursorRankAndColumn(window)
	selectedEmptyAction := node.Kind == generated.TaskReviewNodeKindEmptyAction && hasCursor && rank == cursorRank
	bg := m.editorBackground()
	if selectedEmptyAction || node.Kind == generated.TaskReviewNodeKindFile && node.ID == selectedFile {
		bg = p.Role(generated.ColorRoleMingaShade)
	} else if node.Kind == generated.TaskReviewNodeKindDiff {
		for _, field := range node.Fields {
			switch field.Role {
			case generated.TaskReviewFieldRoleAdded:
				bg = p.blendSlots(themeEditorBG, themeGitAddedFG, .15)
			case generated.TaskReviewFieldRoleRemoved:
				bg = p.blendSlots(themeEditorBG, themeGitDeletedFG, .15)
			}
		}
	}
	base := lipgloss.NewStyle().Background(bg).Foreground(p.Text())
	var b strings.Builder
	col := 0
	// File totals are pinned at the right, independently of path length.
	trailing, trailingWidth := -1, 0
	for i, field := range node.Fields {
		if field.Role != generated.TaskReviewFieldRoleFile {
			continue
		}
		// All metadata after the path (counts, signed totals, or an
		// outcome) is one trailing run. A compact path gives way to it first.
		for j := i + 1; j < len(node.Fields); j++ {
			next := node.Fields[j]
			if trailing < 0 && next.Role != generated.TaskReviewFieldRolePlain {
				trailing = j
			}
			if trailing >= 0 {
				trailingWidth += displayWidth(next.Text)
			}
		}
		break
	}
	trailingWidth = min(trailingWidth, width/2)
	end := width
	if trailing >= 0 {
		end -= trailingWidth + spaceSM.cols()
	}
	current := ""
	if selected && node.Kind == generated.TaskReviewNodeKindChange && width >= 24 {
		current = "current"
		end -= displayWidth(current) + spaceSM.cols()
	}
	for i, field := range node.Fields {
		limit := end
		if trailing >= 0 && i >= trailing {
			limit = width
			if i == trailing {
				pad := max(width-trailingWidth-col, 0)
				b.WriteString(base.Render(strings.Repeat(" ", pad)))
				col += pad
			}
		}
		if col >= limit {
			continue
		}
		lead := ""
		if field.Role == generated.TaskReviewFieldRoleConnector {
			if node.Kind == generated.TaskReviewNodeKindFile && node.Flags&protocol.TaskReviewExpandable != 0 {
				lead = "▾ "
				if review.Closed[node.Line] {
					lead = "▸ "
				}
			} else if selected && node.Kind == generated.TaskReviewNodeKindChange {
				lead = "› "
			}
		}
		fieldStart := col
		style := m.reviewFieldStyle(base, field, selected)
		if node.Kind == generated.TaskReviewNodeKindOutcome && field.Role == generated.TaskReviewFieldRoleDone {
			style = style.Bold(textCompletion.treatment() == treatmentBold)
		}
		text := sanitizeTerminalText(field.Text)
		clipped := reviewFieldClip(text, max(limit-col-displayWidth(lead), 0), field.Role == generated.TaskReviewFieldRoleFile)
		if clipped.before != "" {
			b.WriteString(style.Render(clipped.before))
			col += displayWidth(clipped.before)
		}
		// The raw row supplies only the original source-column mapping and
		// BEAM-authored highlight spans, never the semantic text or hierarchy.
		sourceCol := displayWidth(row.Text[:min(int(field.FirstByte), len(row.Text))])
		sourceCol += displayWidth(text[:clipped.offset])
		for gs := uniseg.NewGraphemes(clipped.text); gs.Next(); {
			glyph := gs.Str()
			cells := displayWidth(glyph)
			cellStyle := style
			// Preserve the BEAM's baked search/document highlights, but not the
			// old logical Review cursor band (the file/current tree conveys it).
			span := spanAt(row.Spans, uint16(sourceCol))
			if !selectedEmptyAction && span.BG != 0 && span.BG != p.colors[themeEditorBG] && span.BG != p.colors[byte(generated.ColorRoleMingaShade)] {
				cellStyle = cellStyle.Background(lipgloss.Color(fmt.Sprintf("#%06X", span.BG)))
				if span.FG != 0 {
					cellStyle = cellStyle.Foreground(lipgloss.Color(fmt.Sprintf("#%06X", span.FG)))
				}
			}
			cellStyle = m.applyWindowOverlaysAt(cellStyle, window, index, content, sourceCol)
			if hasCursor && rank == cursorRank && sourceCol <= cursorCol && cursorCol < sourceCol+cells && m.taskReviewPaint != nil {
				m.taskReviewPaint.cursor = taskReviewCursor{window.ID, x + col, y, true}
			}
			b.WriteString(renderCell(cellStyle, glyph))
			col += cells
			sourceCol += cells
		}
		if clipped.after != "" {
			b.WriteString(style.Render(clipped.after))
			col += displayWidth(clipped.after)
		}
		if lead != "" && col+displayWidth(lead) <= limit {
			ink := p.Muted()
			if selected || node.ID == selectedFile {
				ink = p.Role(generated.ColorRoleMinga)
			}
			b.WriteString(base.Foreground(ink).Render(lead))
			col += displayWidth(lead)
		}
		m.addTaskReviewHit(review.Target, node.Line, i, field, x+fieldStart, y, col-fieldStart)
	}
	if hasCursor && rank == cursorRank && cursorCol == displayWidth(row.Text) && col < end && m.taskReviewPaint != nil && !m.taskReviewPaint.cursor.visible {
		m.taskReviewPaint.cursor = taskReviewCursor{window.ID, x + col, y, true}
	}
	if current != "" {
		pad := max(width-displayWidth(current)-col, 0)
		b.WriteString(base.Render(strings.Repeat(" ", pad)))
		b.WriteString(base.Foreground(p.Role(generated.ColorRoleMinga)).Render(current))
		col += pad + displayWidth(current)
	}
	b.WriteString(base.Render(strings.Repeat(" ", max(width-col, 0))))
	return b.String()
}

func (m Model) addTaskReviewHit(target taskReviewTarget, line uint32, index int, field generated.TaskReviewField, x, y, width int) {
	if m.taskReviewPaint != nil && width > 0 && field.Action != 0 && m.layout.body.Contains(x, y) && m.layout.body.Contains(x+width-1, y) {
		m.taskReviewPaint.hits = append(m.taskReviewPaint.hits, taskReviewHit{box: uiRect{X: x, Y: y, Width: width, Height: 1}, target: target, line: line, field: uint16(index), action: field.Action, text: field.Text})
	}
}

type reviewBorderPair struct {
	node       generated.TaskReviewNode
	key, label int
	labelText  string
	width      int
	priority   int
}

// This is only a disclosure of the current Review's existing action fields.
// An offer, focus or geometry change discards the disclosure.
type taskReviewMore struct {
	target          taskReviewTarget
	selected        uint32
	box             uiRect
	focusGeneration uint64
	width, height   int
}

func (m Model) taskReviewOwnsKeyboard(target taskReviewTarget) bool {
	component, _ := m.focusedComponent()
	owner, _ := m.committedFocusOwner()
	status, _ := m.statusBar()
	return owner.WindowID == uint32(target.Window) && component == "editor" && status.Mode == 0 &&
		status.PendingKeys == "" && m.protocolError == "" && !m.pickerVisible() && !m.whichKeyVisible() && m.actMenu().Visible == 0
}

func (m *Model) navigateTaskReviewMore(event presentedTaskReviewMore) {
	paint := m.taskReviewPaint
	if event.more.target.Window == 0 || paint == nil || paint.more != event.more ||
		event.expanded != (paint.moreLayer != nil) || event.page != paint.morePage || !m.taskReviewOwnsKeyboard(event.more.target) {
		return
	}
	if event.next {
		if paint.morePages > 1 {
			m.taskReviewPage = (paint.morePage + 1) % paint.morePages
		}
		return
	}
	if event.expanded {
		m.taskReviewExpanded = taskReviewMore{}
	} else {
		m.taskReviewExpanded = event.more
	}
	m.taskReviewPage = 0
}

func (m Model) taskReviewBorderLabels(review taskReviewState, box uiRect, room, inset int) (string, string) {
	base := lipgloss.NewStyle().Background(m.editorBackground()).Foreground(m.palette().Text())
	x, y := m.layout.body.X+box.X+inset, m.layout.body.Y+box.Y
	var header, footer strings.Builder
	var pairs []reviewBorderPair
	hcol := 0
	for _, line := range review.PinnedLines() {
		node := review.Pinned[line]
		// Both pinned action rows are part of the same committed offer.
		for i, field := range node.Fields {
			if node.Kind == generated.TaskReviewNodeKindHeader {
				text := ansi.TruncateWc(sanitizeTerminalText(field.Text), max(room-hcol, 0), "…")
				width := displayWidth(text)
				header.WriteString(m.reviewFieldStyle(base, field, false).Render(text))
				m.addTaskReviewHit(review.Target, node.Line, i, field, x+hcol, y, width)
				hcol += width
				continue
			}
			if field.Action == 0 || i+1 >= len(node.Fields) {
				continue
			}
			switch field.Role {
			case generated.TaskReviewFieldRoleKey, generated.TaskReviewFieldRolePrimaryKey, generated.TaskReviewFieldRoleKeepKey, generated.TaskReviewFieldRoleRejectKey:
			default:
				continue
			}
			// Keep the selected change's labeled decisions together. Bulk,
			// close, and navigation can use the space left on the border.
			priority := 2
			switch field.Text {
			case "y", "n", "=":
				priority = 0
			case "q":
				priority = 1
			}
			label := strings.TrimSpace(sanitizeTerminalText(node.Fields[i+1].Text))
			pairs = append(pairs, reviewBorderPair{node: node, key: i, label: i + 1, labelText: label, width: displayWidth(sanitizeTerminalText(field.Text)) + spaceSM.cols() + displayWidth(label), priority: priority})
		}
	}
	total := max(len(pairs)-1, 0) * spaceSM.cols()
	for _, pair := range pairs {
		total += pair.width
	}
	show := make([]bool, len(pairs))
	moreLabel := ""
	used := 0
	if total > room {
		// Reserve a complete disclosure before fitting any hints. Keep the
		// decision labels intact, including the changing Diff label.
		moreLabel = "? More"
		primaryWidth := 0
		for _, pair := range pairs {
			if pair.priority <= 1 {
				primaryWidth += pair.width + spaceSM.cols()
			}
		}
		if primaryWidth+displayWidth(moreLabel) > room {
			moreLabel = "?…"
		}
		if displayWidth(moreLabel) > room {
			moreLabel = "?"
		}
		used = displayWidth(moreLabel)
	}
	for priority := 0; priority <= 2; priority++ {
		for i := range pairs {
			pair := &pairs[i]
			if pair.priority != priority {
				continue
			}
			gapWidth := 0
			if used != 0 {
				gapWidth = spaceSM.cols()
			}
			if used+gapWidth+pair.width <= room {
				show[i] = true
				used += gapWidth + pair.width
			} else if priority == 1 && used+gapWidth+1 <= room {
				// Keep q visible even when its full label fits only in More.
				pair.labelText = ""
				show[i] = true
				used += gapWidth + 1
			}
		}
	}
	fcol := 0
	fy := y + box.Height - 1
	if paint := m.taskReviewPaint; paint != nil {
		for _, pair := range pairs {
			key := pair.node.Fields[pair.key]
			hit := taskReviewHit{target: review.Target, line: pair.node.Line, field: uint16(pair.key), action: key.Action, text: key.Text}
			switch key.Text {
			case "=":
				paint.diff = hit
			case "↩":
				paint.jump = hit
			}
		}
	}
	for i, pair := range pairs {
		if !show[i] {
			continue
		}
		if fcol != 0 {
			footer.WriteString(gap(spaceSM))
			fcol += spaceSM.cols()
		}
		key := pair.node.Fields[pair.key]
		label := pair.node.Fields[pair.label]
		k := sanitizeTerminalText(key.Text)
		l := ""
		if pair.labelText != "" {
			l = gap(spaceSM) + pair.labelText
		}
		keyStyle, labelStyle := m.reviewActionStyles(base, review, key, label)
		footer.WriteString(keyStyle.Render(k))
		m.addTaskReviewBorderHit(review.Target, pair.node.Line, pair.key, key, x+fcol, fy, displayWidth(k), key.Text == "Y")
		fcol += displayWidth(k)
		footer.WriteString(labelStyle.Render(l))
		m.addTaskReviewBorderHit(review.Target, pair.node.Line, pair.label, label, x+fcol, fy, displayWidth(l), key.Text == "Y")
		fcol += displayWidth(l)
	}
	if moreLabel != "" && room > 0 {
		if fcol != 0 {
			footer.WriteString(gap(spaceSM))
			fcol += spaceSM.cols()
		}
		footer.WriteString(base.Foreground(m.palette().Accent()).Bold(true).Render(moreLabel))
		if paint := m.taskReviewPaint; paint != nil && m.layout.body.Contains(x+fcol, fy) && m.layout.body.Contains(x+fcol+displayWidth(moreLabel)-1, fy) {
			screen := uiRect{X: m.layout.body.X + box.X, Y: y, Width: box.Width, Height: box.Height}
			more := taskReviewMore{review.Target, review.Selected, screen, m.frames.Windows[review.Target.Window].AccessibilityGeneration, m.width, m.height}
			paint.more = more
			paint.moreBox = uiRect{X: x + fcol, Y: fy, Width: displayWidth(moreLabel), Height: 1}
			if m.taskReviewExpanded == more && m.taskReviewOwnsKeyboard(more.target) {
				m.addReviewMore(review, more, pairs)
			}
		}
	}
	return header.String(), footer.String()
}

func (m Model) reviewActionStyles(base lipgloss.Style, review taskReviewState, key, label generated.TaskReviewField) (lipgloss.Style, lipgloss.Style) {
	if key.Action == protocol.TaskReviewSelectedCommand && (review.Target.Offer == 0 || !reviewSelectionVisible(m.taskReviewPaint, review.Target, review.Selected, nil)) {
		muted := base.Foreground(m.palette().Muted())
		return muted, muted
	}
	return m.reviewFieldStyle(base, key, false), m.reviewFieldStyle(base, label, false)
}

// Reveal complete offered fields within the pane, reserving one transient
// navigation row. On small panes the frame gives way before the action text.
func (m Model) addReviewMore(review taskReviewState, more taskReviewMore, pairs []reviewBorderPair) {
	frame := m.popoverFrame()
	inner, minimum := displayWidth("? Back"), displayWidth("? Back")
	for _, pair := range pairs {
		key := sanitizeTerminalText(pair.node.Fields[pair.key].Text)
		label := strings.TrimSpace(sanitizeTerminalText(pair.node.Fields[pair.label].Text))
		kw, lw := displayWidth(key), displayWidth(label)
		inner = max(inner, kw+spaceSM.cols()+lw)
		minimum = max(minimum, max(kw, lw))
	}
	paneWidth := min(more.box.Width, m.layout.body.X+m.layout.body.Width-more.box.X)
	paneHeight := min(more.box.Height-1, m.layout.body.Y+m.layout.body.Height-more.box.Y)
	if paneWidth < minimum+frame.style.GetHorizontalFrameSize() || paneHeight < frame.style.GetVerticalFrameSize()+2 {
		frame = m.popupFrameFor(radiusSM, spaceHairline, spaceHairline)
	}
	width := min(paneWidth, inner+frame.style.GetHorizontalFrameSize())
	available := frame.contentWidth(width)
	capacity := frame.contentHeight(paneHeight) - 1
	if capacity < 1 || available < displayWidth("> ?") {
		return
	}
	base := lipgloss.NewStyle().Background(m.palette().PopupSurface()).Foreground(m.palette().Text())
	var rows []string
	var hits []taskReviewHit
	var starts []int
	starts = append(starts, 0)
	for _, pair := range pairs {
		key, label := pair.node.Fields[pair.key], pair.node.Fields[pair.label]
		k, l := sanitizeTerminalText(key.Text), strings.TrimSpace(sanitizeTerminalText(label.Text))
		kw, lw := displayWidth(k), displayWidth(l)
		keyStyle, labelStyle := m.reviewActionStyles(base, review, key, label)
		addHit := func(field generated.TaskReviewField, index, col, row, cells int) {
			hits = append(hits, taskReviewHit{box: uiRect{X: col, Y: row, Width: cells, Height: 1}, target: review.Target,
				line: pair.node.Line, field: uint16(index), action: field.Action, bulk: key.Text == "Y", text: field.Text})
		}
		if kw+spaceSM.cols()+lw <= available {
			addHit(key, pair.key, 0, len(rows), kw)
			addHit(label, pair.label, kw+spaceSM.cols(), len(rows), lw)
			rows = append(rows, keyStyle.Render(k)+labelStyle.Render(gap(spaceSM)+l))
		} else {
			keyRows := strings.Split(ansi.Hardwrap(k, available, true), "\n")
			labelRows := strings.Split(ansi.Hardwrap(l, available, true), "\n")
			// Keep a pair on one page whenever it fits there.
			if count := len(keyRows) + len(labelRows); count <= capacity && len(rows)-starts[len(starts)-1]+count > capacity {
				starts = append(starts, len(rows))
			}
			for _, part := range keyRows {
				addHit(key, pair.key, 0, len(rows), displayWidth(part))
				rows = append(rows, keyStyle.Render(part))
			}
			for _, part := range labelRows {
				addHit(label, pair.label, 0, len(rows), displayWidth(part))
				rows = append(rows, labelStyle.Render(part))
			}
		}
		for len(rows)-starts[len(starts)-1] >= capacity {
			starts = append(starts, starts[len(starts)-1]+capacity)
		}
	}
	if starts[len(starts)-1] == len(rows) {
		starts = starts[:len(starts)-1]
	}
	p := m.taskReviewPaint
	p.morePages = len(starts)
	p.morePage = min(m.taskReviewPage, p.morePages-1)
	first, end := starts[p.morePage], len(rows)
	if p.morePage+1 < p.morePages {
		end = starts[p.morePage+1]
	}
	pageRows := rows[first:end]
	back, next := "? Back", ""
	if p.morePages > 1 {
		next = "> Next"
		if displayWidth(next)+spaceSM.cols()+displayWidth(back) > available {
			next = ">"
		}
	}
	nav := next
	if next != "" {
		nav += gap(spaceSM)
	}
	if displayWidth(nav)+displayWidth(back) > available {
		back = "?"
	}
	nav += back
	pageRows = append(pageRows, base.Foreground(m.palette().Accent()).Bold(true).Render(nav))
	height := len(pageRows) + frame.style.GetVerticalFrameSize()
	x, y := more.box.X, more.box.Y+paneHeight-height
	contentX := x + frame.style.GetBorderLeftSize() + frame.style.GetPaddingLeft()
	contentY := y + frame.style.GetBorderTopSize() + frame.style.GetPaddingTop()
	for _, hit := range hits {
		if hit.box.Y >= first && hit.box.Y < end {
			hit.box.X += contentX
			hit.box.Y += contentY - first
			p.moreHits = append(p.moreHits, hit)
		}
	}
	navY := contentY + len(pageRows) - 1
	backX := contentX
	if next != "" {
		p.nextBox = uiRect{X: contentX, Y: navY, Width: displayWidth(next), Height: 1}
		backX += displayWidth(next) + spaceSM.cols()
	}
	p.backBox = uiRect{X: backX, Y: navY, Width: displayWidth(back), Height: 1}
	p.moreLayer = lipgloss.NewLayer(frame.render(width, strings.Join(pageRows, "\n"))).X(x).Y(y).Z(2)
}

func (m Model) addTaskReviewBorderHit(target taskReviewTarget, line uint32, index int, field generated.TaskReviewField, x, y, width int, bulk bool) {
	if m.taskReviewPaint == nil {
		return
	}
	before := len(m.taskReviewPaint.hits)
	m.addTaskReviewHit(target, line, index, field, x, y, width)
	if bulk && len(m.taskReviewPaint.hits) > before {
		m.taskReviewPaint.hits[before].bulk = true
	}
}

var taskReviewHitSeed = maphash.MakeSeed()

func reviewLayerCovers(layers []*lipgloss.Layer, x, y int, except ...*lipgloss.Layer) bool {
	for _, layer := range layers {
		if len(except) != 0 && layer == except[0] {
			continue
		}
		if layer.GetZ() > 1 && (uiRect{X: layer.GetX(), Y: layer.GetY(), Width: layer.Width(), Height: layer.Height()}).Contains(x, y) {
			return true
		}
	}
	return false
}

type taskReviewPress struct {
	target            taskReviewTarget
	width, height     int
	more              taskReviewMore
	hit               taskReviewHit
	pane              taskReviewPane
	expanded, focused bool
	page              int
	next              bool
}

func (m Model) currentTaskReviewPress(press taskReviewPress) bool {
	paint := m.taskReviewPaint
	if paint == nil || press.width != m.width || press.height != m.height ||
		m.taskReviews[press.target.Window].Target != press.target ||
		press.focused != m.taskReviewOwnsKeyboard(press.target) || press.expanded != (paint.moreLayer != nil) || press.page != paint.morePage {
		return false
	}
	for _, pane := range paint.panes {
		if pane != press.pane {
			continue
		}
		if press.hit.action == 0 {
			return true
		}
		for _, hits := range [][]taskReviewHit{paint.hits, paint.moreHits} {
			for _, hit := range hits {
				if hit == press.hit {
					return true
				}
			}
		}
	}
	return false
}

func (m Model) presentedTaskReviewHandler(layers []*lipgloss.Layer) (func(tea.MouseClickMsg) ([]byte, taskReviewPress, bool), uint64) {
	paint := m.taskReviewPaint
	if paint == nil || len(paint.panes) == 0 || m.pickerVisible() || m.whichKeyVisible() {
		return nil, 0
	}
	var stamp uint64
	var focused taskReviewTarget
	for _, pane := range paint.panes {
		stamp ^= maphash.Comparable(taskReviewHitSeed, pane)
		if m.taskReviewOwnsKeyboard(pane.target) {
			focused = pane.target
		}
	}
	for _, hit := range paint.hits {
		stamp ^= maphash.Comparable(taskReviewHitSeed, hit)
	}
	for _, hit := range paint.moreHits {
		stamp ^= maphash.Comparable(taskReviewHitSeed, hit)
	}
	stamp ^= maphash.Comparable(taskReviewHitSeed, paint.more)
	stamp ^= maphash.Comparable(taskReviewHitSeed, paint.moreBox)
	stamp ^= maphash.Comparable(taskReviewHitSeed, paint.backBox)
	stamp ^= maphash.Comparable(taskReviewHitSeed, paint.nextBox)
	stamp ^= maphash.Comparable(taskReviewHitSeed, paint.morePage)
	return func(click tea.MouseClickMsg) ([]byte, taskReviewPress, bool) {
		x, y := click.X, click.Y
		if reviewLayerCovers(layers, x, y, paint.moreLayer) {
			return nil, taskReviewPress{}, false
		}
		press := func(pane taskReviewPane, hits []taskReviewHit) ([]byte, taskReviewPress, bool) {
			if click.Button != tea.MouseLeft {
				return nil, taskReviewPress{}, true
			}
			context := taskReviewPress{target: pane.target, width: m.width, height: m.height, pane: pane,
				expanded: paint.moreLayer != nil, focused: focused == pane.target, page: paint.morePage}
			for _, hit := range hits {
				if !hit.box.Contains(x, y) {
					continue
				}
				context.hit = hit
				target := hit.target
				selected := reviewSelectionVisible(paint, target, pane.selected, layers)
				if hit.action == protocol.TaskReviewSelectedCommand && (!selected || target.Offer == 0) || hit.bulk && target.Offer == 0 {
					return nil, context, true
				}
				return protocol.EncodeTaskReviewField(target.Window, target.Generation, target.Offer, hit.line, hit.field), context, true
			}
			if pane.focusGeneration != 0 {
				return protocol.EncodeGUIFocusWindow(pane.target.Window, pane.focusGeneration), context, true
			}
			return nil, context, true
		}
		for _, pane := range paint.panes {
			if pane.target == paint.more.target {
				if click.Button == tea.MouseLeft && (paint.backBox.Contains(x, y) || paint.nextBox.Contains(x, y)) {
					return nil, taskReviewPress{target: pane.target, width: m.width, height: m.height, more: paint.more, pane: pane, expanded: true, focused: true, page: paint.morePage, next: paint.nextBox.Contains(x, y)}, true
				}
				if layer := paint.moreLayer; layer != nil && (uiRect{X: layer.GetX(), Y: layer.GetY(), Width: layer.Width(), Height: layer.Height()}).Contains(x, y) {
					return press(pane, paint.moreHits)
				}
				if click.Button == tea.MouseLeft && paint.moreBox.Contains(x, y) {
					if focused == pane.target {
						return nil, taskReviewPress{target: pane.target, width: m.width, height: m.height, more: paint.more, pane: pane, expanded: paint.moreLayer != nil, focused: true, page: paint.morePage}, true
					}
					return protocol.EncodeGUIFocusWindow(pane.target.Window, pane.focusGeneration), taskReviewPress{target: pane.target, width: m.width, height: m.height, pane: pane}, true
				}
			}
			if pane.box.Contains(x, y) {
				return press(pane, paint.hits)
			}
		}
		return nil, taskReviewPress{}, false
	}, stamp
}

type presentedTaskReviewKey struct {
	target        taskReviewTarget
	kind          byte
	width, height int
	expanded      bool
}

type presentedTaskReviewFieldKey struct {
	hit           taskReviewHit
	width, height int
}

type presentedTaskReviewMore struct {
	more     taskReviewMore
	expanded bool
	page     int
	next     bool
}

// The binding is reused until the exact displayed decision context changes.
type taskReviewKeyPresentation struct {
	current *taskReviewKeyBinding
}

type taskReviewKeyBinding struct {
	target        taskReviewTarget
	single, bulk  bool
	empty         bool
	more          taskReviewMore
	expanded      bool
	page          int
	canPage       bool
	diff, jump    taskReviewHit
	width, height int
	binding       *tea.InputBinding
}

func (b *taskReviewKeyBinding) capture(key tea.KeyPressMsg) tea.Msg {
	cp, mods, ordinary := keyIdentity(key.Key())
	if !ordinary || mods != 0 {
		return key
	}
	if cp == '?' && b.more.target.Window != 0 || cp == 27 && b.expanded || cp == '>' && b.expanded && b.canPage {
		if key.IsRepeat {
			return presentedTaskReviewMore{}
		}
		return presentedTaskReviewMore{more: b.more, expanded: b.expanded, page: b.page, next: cp == '>'}
	}
	if cp == 13 {
		// Empty recovery follows the BEAM's committed caret, not a locally
		// captured row. In particular, navigation and Return can arrive before
		// the next frame; the BEAM resolves both in input order.
		if b.empty && !key.IsRepeat {
			return key
		}
		field := b.jump
		if key.IsRepeat || field.target.Offer == 0 || field.action == protocol.TaskReviewSelectedCommand && !b.single {
			return presentedTaskReviewFieldKey{}
		}
		return presentedTaskReviewFieldKey{field, b.width, b.height}
	}
	// Empty Review has no decision to witness. Forward leader continuations even
	// if the frame showing the pending sequence has not been drawn yet.
	if b.empty && !key.IsRepeat && (cp == 'y' || cp == 'n' || cp == 'Y') {
		return key
	}
	var kind byte
	switch cp {
	case 'y':
		kind = protocol.TaskReviewKeep
	case 'n':
		kind = protocol.TaskReviewReject
	case 'Y':
		kind = protocol.TaskReviewKeepAll
	case '=':
		if b.diff.target.Offer == 0 {
			return presentedTaskReviewKey{}
		}
		kind = protocol.TaskReviewDiff
	default:
		return key
	}
	if key.IsRepeat {
		return presentedTaskReviewKey{}
	}
	if kind == protocol.TaskReviewKeepAll && !b.bulk || kind != protocol.TaskReviewKeepAll && !b.single {
		return presentedTaskReviewKey{}
	}
	return presentedTaskReviewKey{b.target, kind, b.width, b.height, b.expanded}
}

func reviewSelectionVisible(paint *taskReviewPaint, target taskReviewTarget, selected uint32, layers []*lipgloss.Layer) bool {
	if paint == nil {
		return false
	}
	for _, hit := range paint.hits {
		if hit.target == target && hit.line == selected && !reviewLayerCovers(layers, hit.box.X, hit.box.Y, paint.moreLayer) {
			return true
		}
	}
	return false
}

func reviewBulkVisible(paint *taskReviewPaint, target taskReviewTarget, layers []*lipgloss.Layer) bool {
	for _, hits := range [][]taskReviewHit{paint.hits, paint.moreHits} {
		for _, hit := range hits {
			if hit.target == target && hit.bulk && !reviewLayerCovers(layers, hit.box.X, hit.box.Y, paint.moreLayer) {
				return true
			}
		}
	}
	return false
}

func (m Model) taskReviewKeyContext(target taskReviewTarget, width, height int) bool {
	return target.Offer != 0 && m.taskReviewOwnsKeyboard(target) && width == m.width && height == m.height && m.taskReviewPaint != nil
}

func (m Model) currentTaskReviewDecision(key presentedTaskReviewKey) bool {
	if !m.taskReviewKeyContext(key.target, key.width, key.height) || key.expanded != (m.taskReviewPaint.moreLayer != nil) {
		return false
	}
	review := m.taskReviews[key.target.Window]
	if review.Target != key.target {
		// Preserve the exact older offer; the BEAM rejects it rather than
		// retargeting consent to the new selection.
		return true
	}
	if key.kind == protocol.TaskReviewKeepAll {
		return reviewBulkVisible(m.taskReviewPaint, key.target, nil)
	}
	if key.kind == protocol.TaskReviewDiff && m.taskReviewPaint.diff.target != key.target {
		return false
	}
	return reviewSelectionVisible(m.taskReviewPaint, key.target, review.Selected, nil)
}

func (m Model) currentTaskReviewFieldKey(key presentedTaskReviewFieldKey) bool {
	target := key.hit.target
	if !m.taskReviewKeyContext(target, key.width, key.height) {
		return false
	}
	review := m.taskReviews[target.Window]
	paint := m.taskReviewPaint
	return review.Target == target && key.hit == paint.jump &&
		(key.hit.action != protocol.TaskReviewSelectedCommand || reviewSelectionVisible(paint, target, review.Selected, nil))
}

func (m Model) taskReviewKeyboard(layers []*lipgloss.Layer) *tea.InputBinding {
	owner, _ := m.committedFocusOwner()
	review, ok := m.taskReviews[uint16(owner.WindowID)]
	if !ok || !m.taskReviewOwnsKeyboard(review.Target) || m.taskReviewPaint == nil {
		m.taskReviewKeys.current = nil
		return nil
	}
	target := review.Target
	// Keep/Reject require a visible current change. Bulk decisions instead
	// require the exact visible, uncovered Keep All control BEAM supplied.
	paint := m.taskReviewPaint
	single := target.Offer != 0 && reviewSelectionVisible(paint, target, review.Selected, layers)
	bulk := target.Offer != 0 && reviewBulkVisible(paint, target, layers)
	more := paint.more
	if reviewLayerCovers(layers, paint.moreBox.X, paint.moreBox.Y, paint.moreLayer) {
		more = taskReviewMore{}
	}
	next := taskReviewKeyBinding{target: target, single: single, bulk: bulk, empty: review.EmptyActions > 0, more: more, expanded: paint.moreLayer != nil, page: paint.morePage, canPage: paint.morePages > 1, diff: paint.diff, jump: paint.jump, width: m.width, height: m.height}
	if current := m.taskReviewKeys.current; current != nil {
		old := *current
		old.binding = nil
		if old == next {
			return current.binding
		}
	}
	binding := &next
	binding.binding = tea.NewInputBinding(binding.capture, nil)
	m.taskReviewKeys.current = binding
	return binding.binding
}
