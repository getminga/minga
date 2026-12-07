package ui

import (
	"image/color"
	"reflect"
	"strconv"
	"strings"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

// The which-key panel (docs/design/surfaces.md, docs/design/anatomy.md "Which-key panel"): one full-width panel
// anchored on the modeline, with the breadcrumb in its top border and its own keys in the bottom border. The BEAM
// sends the entries in display order, grouped into named sections; the panel decides how many columns each section
// takes so it fits the window, and fills each column top to bottom.

// whichKeyKindGroup is the entry kind the BEAM sends for a group (docs/GUI_PROTOCOL.md, gui_which_key).
const whichKeyKindGroup byte = 1

// whichKeyBandGapRows is the blank row between wrapped bands (xxl: one row in the TUI).
const whichKeyBandGapRows = 1

// whichKeyMinLabelCols is the minimum space reserved for the label.
const whichKeyMinLabelCols = 1

func (m Model) whichKeyVisible() bool {
	which, ok := m.whichKey()
	return ok && which.Visible && len(which.Entries) > 0
}

// floatingWhichKeyLayer places the panel directly above the modeline, full width. It casts no shadow: the shadow
// would paint over the modeline it sits on.
func (m Model) floatingWhichKeyLayer() *lipgloss.Layer {
	if !m.whichKeyVisible() {
		if m.zones != nil {
			m.zones.whichKeyPage = whichKeyPageState{}
		}
		return nil
	}
	which, _ := m.whichKey()
	if m.zones != nil && m.zones.whichKeyPage.path != which.Path {
		m.zones.whichKeyPage = whichKeyPageState{}
	}
	popup := m.renderFloatingWhichKey(which)
	if popup == "" {
		return nil
	}
	bounds := m.whichKeyPlacement(lipgloss.Width(popup), lipgloss.Height(popup))
	if m.zones != nil {
		m.zones.whichKey = m.whichKeyHits(which).offset(bounds.X, bounds.Y)
	}
	return lipgloss.NewLayer(popup).X(bounds.X).Y(bounds.Y).Z(whichKeyLayerZ)
}

func (m Model) whichKeyPlacement(width, height int) uiRect {
	return uiRect{X: whichKeyMarginCols, Y: max(m.height-m.footerRows()-height, 0), Width: width, Height: height}
}

// whichKeyPointerZones are the panel's hit targets in screen cells, set while the panel is composited: every row and
// every breadcrumb crumb is clickable (docs/design/surfaces.md, Mouse). A click names the panel's path, so the BEAM
// ignores one aimed at a panel that has since changed.
type whichKeyPointerZones struct {
	box     uiRect
	path    string
	offer   protocol.WhichKey
	pager   uiRect
	page    int
	pages   int
	entries []whichKeyEntryZone
	crumbs  []whichKeyCrumbZone
}

// Paging is local presentation of one committed offer. Command keys still go
// directly to the BEAM on any page.
type whichKeyPageState struct {
	path  string
	index int
}

type whichKeyEntryZone struct {
	rect  uiRect
	entry generated.WhichKeyEntry
}

type whichKeyCrumbZone struct {
	rect uiRect
	path string
}

func (z whichKeyPointerZones) offset(x, y int) whichKeyPointerZones {
	move := func(r uiRect) uiRect { return uiRect{X: r.X + x, Y: r.Y + y, Width: r.Width, Height: r.Height} }
	z.box = move(z.box)
	z.pager = move(z.pager)
	for i := range z.entries {
		z.entries[i].rect = move(z.entries[i].rect)
	}
	for i := range z.crumbs {
		z.crumbs[i].rect = move(z.crumbs[i].rect)
	}
	return z
}

// whichKeyMousePacket answers a click inside the panel: a row presses its key, a crumb goes back up to it, and any
// other cell of the panel is swallowed so the click never reaches the editor underneath.
func (m Model) whichKeyMousePacket(msg tea.MouseMsg) ([]byte, bool) {
	if m.zones == nil || !m.whichKeyVisible() {
		return nil, false
	}
	zones := m.zones.whichKey
	mouse := msg.Mouse()
	if !zones.box.Contains(mouse.X, mouse.Y) {
		return nil, false
	}
	current, _ := m.whichKey()
	if !reflect.DeepEqual(zones.offer, current) {
		return nil, true
	}
	if zones.pages > 1 && zones.pager.Contains(mouse.X, mouse.Y) {
		page := zones.page
		if mouse.X < zones.pager.X+zones.pager.Width/2 {
			page--
		} else {
			page++
		}
		m.zones.whichKeyPage = whichKeyPageState{path: current.Path, index: min(max(page, 0), zones.pages-1)}
		return nil, true
	}
	for _, zone := range zones.entries {
		if zone.rect.Contains(mouse.X, mouse.Y) {
			return protocol.EncodeGUIWhichKeyPress(zones.path, zone.entry.Codepoint, zone.entry.Modifiers), true
		}
	}
	for _, zone := range zones.crumbs {
		if zone.rect.Contains(mouse.X, mouse.Y) && zone.path != zones.path {
			return protocol.EncodeGUIWhichKeyBack(zone.path), true
		}
	}
	return nil, true
}

// Tab walks presentation pages only for an overflowing leader offer, and
// never replaces a key that the offer already teaches.
func whichKeyPageKeyAvailable(which protocol.WhichKey, mods byte) bool {
	if which.Path != "SPC" && !strings.HasPrefix(which.Path, "SPC ") {
		return false
	}
	for _, entry := range which.Entries {
		if entry.Codepoint == 9 && entry.Modifiers == mods {
			return false
		}
	}
	return true
}

func (m Model) presentWhichKeyPageKey(msg tea.KeyPressMsg) bool {
	if m.zones == nil || !m.whichKeyVisible() {
		return false
	}
	key := tea.Key(msg)
	if key.Code != tea.KeyTab || (key.Mod != 0 && key.Mod != tea.ModShift) {
		return false
	}
	which, _ := m.whichKey()
	zones := m.zones.whichKey
	if zones.pages < 2 || !reflect.DeepEqual(zones.offer, which) || !whichKeyPageKeyAvailable(which, keyModifiers(key)) {
		return false
	}
	delta := 1
	if key.Mod == tea.ModShift {
		delta = -1
	}
	m.zones.whichKeyPage = whichKeyPageState{path: which.Path, index: min(max(zones.page+delta, 0), zones.pages-1)}
	return true
}

// whichKeyColumn is one drawn column: a section, or part of one when the section is split to fit.
type whichKeyColumn struct {
	title    string
	entries  []generated.WhichKeyEntry
	keyWidth int
	width    int // the entry width after the key column: the longest label with its count
}

func (c whichKeyColumn) outerWidth() int {
	return c.keyWidth + whichKeyKeyToLabel.cols() + c.width
}

// whichKeySections splits the entries into runs that share a section name.
func whichKeySections(entries []generated.WhichKeyEntry) [][]generated.WhichKeyEntry {
	var sections [][]generated.WhichKeyEntry
	for i, entry := range entries {
		if i == 0 || entry.Section != entries[i-1].Section {
			sections = append(sections, nil)
		}
		sections[len(sections)-1] = append(sections[len(sections)-1], entry)
	}
	return sections
}

// whichKeyEntryWidth is the label plus, when present, its count after the md gap.
func whichKeyEntryWidth(entry generated.WhichKeyEntry) int {
	width := displayWidth(entry.Label)
	if entry.Count != "" {
		width += whichKeyLabelToCount.cols() + displayWidth(entry.Count)
	}
	return width
}

// whichKeyColumnsFor splits every section into columns of at most rows entries, filled top to bottom.
func whichKeyColumnsFor(sections [][]generated.WhichKeyEntry, rows int) []whichKeyColumn {
	var columns []whichKeyColumn
	for _, section := range sections {
		for start := 0; start < len(section); start += rows {
			chunk := section[start:min(start+rows, len(section))]
			column := whichKeyColumn{entries: chunk}
			if start == 0 {
				column.title = section[0].Section
			}
			// A section that continues in further columns keeps one key column (anatomy.md rule 2).
			for _, entry := range section {
				column.keyWidth = max(column.keyWidth, displayWidth(entry.Key))
			}
			for _, entry := range chunk {
				column.width = max(column.width, whichKeyEntryWidth(entry))
			}
			column.width = max(column.width, displayWidth(column.title)-column.keyWidth-whichKeyKeyToLabel.cols())
			columns = append(columns, column)
		}
	}
	return columns
}

func whichKeyTotalWidth(columns []whichKeyColumn) int {
	total := 0
	for i, column := range columns {
		if i > 0 {
			total += whichKeyColumnGap.cols()
		}
		total += column.outerWidth()
	}
	return total
}

// whichKeyLayout packs all the semantic columns in bands. Wide columns wrap
// their labels rather than losing entries or counts.
func whichKeyLayout(entries []generated.WhichKeyEntry, width, height, headingRows int) [][]whichKeyColumn {
	rows := max(height-headingRows, 1)
	var columns []whichKeyColumn
	for _, column := range whichKeyColumnsFor(whichKeySections(entries), rows) {
		column.width = min(column.width, max(width-column.keyWidth-whichKeyKeyToLabel.cols(), whichKeyMinLabelCols))
		start, used := 0, 0
		for i, entry := range column.entries {
			h := column.entryHeight(entry)
			if used > 0 && used+h > rows {
				chunk := column
				chunk.entries = column.entries[start:i]
				columns = append(columns, chunk)
				start, used = i, 0
			}
			used += h
		}
		column.entries = column.entries[start:]
		columns = append(columns, column)
	}
	return whichKeyBands(columns, width)
}

// whichKeyBands packs columns left to right, starting a new band when the next column does not fit.
func whichKeyBands(columns []whichKeyColumn, width int) [][]whichKeyColumn {
	var bands [][]whichKeyColumn
	for _, column := range columns {
		last := len(bands) - 1
		if last >= 0 && whichKeyTotalWidth(bands[last])+whichKeyColumnGap.cols()+column.outerWidth() <= width {
			bands[last] = append(bands[last], column)
			continue
		}
		if column.title == "" && len(column.entries) > 0 {
			column.title = column.entries[0].Section
		}
		bands = append(bands, []whichKeyColumn{column})
	}
	return bands
}

func whichKeyBandsHeight(bands [][]whichKeyColumn, headingRows int) int {
	height := 0
	for i, band := range bands {
		if i > 0 {
			height += whichKeyBandGapRows
		}
		height += headingRows + whichKeyBandRows(band)
	}
	return height
}

func (c whichKeyColumn) entryHeight(entry generated.WhichKeyEntry) int {
	text := entry.Label
	if entry.Count != "" {
		text += gap(whichKeyLabelToCount) + entry.Count
	}
	if displayWidth(text) <= c.width {
		return 1
	}
	return 1 + strings.Count(ansi.Wrap(text, c.width, ""), "\n")
}

func whichKeyBandRows(band []whichKeyColumn) int {
	rows := 0
	for _, column := range band {
		height := 0
		for _, entry := range column.entries {
			height += column.entryHeight(entry)
		}
		rows = max(rows, height)
	}
	return rows
}

// Partition complete bands without dropping any column. The pager shares the
// bottom border with the normal hints, so it does not consume an editor row.
func whichKeyPages(bands [][]whichKeyColumn, height, headingRows int) [][][]whichKeyColumn {
	var pages [][][]whichKeyColumn
	start, used := 0, 0
	for i, band := range bands {
		h := whichKeyBandRows(band) + headingRows
		if used > 0 && used+whichKeyBandGapRows+h > height {
			pages = append(pages, bands[start:i])
			start, used = i, 0
		}
		if used > 0 {
			used += whichKeyBandGapRows
		}
		used += h
	}
	return append(pages, bands[start:])
}

// whichKeyGeometry is the panel's layout, shared by drawing and hit testing so a click lands on the row it shows.
type whichKeyGeometry struct {
	outer, inner, inset, headingRows int
	bands                            [][]whichKeyColumn
	page, pages                      int
}

func (m Model) whichKeyGeometry(which protocol.WhichKey) whichKeyGeometry {
	outer := max(m.width-2*whichKeyMarginCols, 4)
	inset := whichKeyInsetH.cols()
	inner := max(outer-2-2*inset, 1)
	headingRows := 0
	for _, entry := range which.Entries {
		if entry.Section != "" {
			headingRows = 1
			break
		}
	}
	height := max(m.height-m.footerRows()-2, 1)
	pages := whichKeyPages(whichKeyLayout(which.Entries, inner, height, headingRows), height, headingRows)
	page := 0
	if m.zones != nil && m.zones.whichKeyPage.path == which.Path {
		page = min(m.zones.whichKeyPage.index, len(pages)-1)
	}
	return whichKeyGeometry{outer: outer, inner: inner, inset: inset, headingRows: headingRows, bands: pages[page], page: page, pages: len(pages)}
}

// whichKeyHits are the panel's hit targets relative to its top-left corner.
func (m Model) whichKeyHits(which protocol.WhichKey) whichKeyPointerZones {
	g := m.whichKeyGeometry(which)
	zones := whichKeyPointerZones{path: which.Path, offer: which, page: g.page, pages: g.pages}
	y := 1
	for band, columns := range g.bands {
		if band > 0 {
			y += whichKeyBandGapRows
		}
		y += g.headingRows
		x := 1 + g.inset
		for _, column := range columns {
			row := y
			for _, entry := range column.entries {
				h := column.entryHeight(entry)
				zones.entries = append(zones.entries, whichKeyEntryZone{rect: uiRect{X: x, Y: row, Width: column.outerWidth(), Height: h}, entry: entry})
				row += h
			}
			x += column.outerWidth() + whichKeyColumnGap.cols()
		}
		y += whichKeyBandRows(columns)
	}
	zones.box = uiRect{Width: g.outer, Height: y + 1}
	if g.pages > 1 {
		zones.pager = uiRect{X: 2, Y: y, Width: displayWidth(whichKeyPager(g.page, g.pages)), Height: 1}
	}
	// The crumbs sit in the top border after "╭ ", at the panel's leading edge, joined by " › ".
	x := 2
	for i, crumb := range which.Breadcrumb {
		if i > 0 {
			x += 3
		}
		width := displayWidth(crumb.Key)
		if crumb.Label != "" {
			width += 1 + displayWidth(crumb.Label)
		}
		zones.crumbs = append(zones.crumbs, whichKeyCrumbZone{rect: uiRect{X: x, Y: 0, Width: min(width, max(g.outer-1-x, 0)), Height: 1}, path: crumb.Path})
		x += width
	}
	return zones
}

func (m Model) renderFloatingWhichKey(which protocol.WhichKey) string {
	if len(which.Entries) == 0 || m.width < 4 {
		return ""
	}
	p := m.palette()
	surface := lipgloss.NewStyle().Background(p.PopupSurface())
	g := m.whichKeyGeometry(which)
	outer, inner, inset, bands := g.outer, g.inner, g.inset, g.bands
	titled := g.headingRows > 0

	var body []string
	for band, columns := range bands {
		if band > 0 {
			// Wrapped bands are blocks: one blank row (xxl) sets the next band's group names apart from the entries above.
			body = append(body, m.whichKeyRow(nil, inner))
		}
		if titled {
			cells := make([]string, len(columns))
			for i, column := range columns {
				cells[i] = whichKeyGroupText.style(p).Foreground(p.Role(generated.ColorRoleTextMuted)).Background(p.PopupSurface()).Render(fit(ansi.TruncateWc(column.title, column.outerWidth(), "…"), column.outerWidth()))
			}
			body = append(body, m.whichKeyRow(cells, inner))
		}
		lines := make([][]string, len(columns))
		for i, column := range columns {
			for _, entry := range column.entries {
				lines[i] = append(lines[i], strings.Split(m.renderWhichKeyEntry(entry, column), "\n")...)
			}
		}
		for row := range whichKeyBandRows(columns) {
			cells := make([]string, len(columns))
			for i, column := range columns {
				if row < len(lines[i]) {
					cells[i] = lines[i][row]
				} else {
					cells[i] = surface.Render(strings.Repeat(" ", column.outerWidth()))
				}
			}
			body = append(body, m.whichKeyRow(cells, inner))
		}
	}

	border := lipgloss.NewStyle().Foreground(p.PopupBorder()).Background(p.PopupSurface())
	shape, ok := whichKeyCorner.border()
	if !ok {
		// Keep the breadcrumb and hint rows even when the corner treatment draws no rule.
		shape = lipgloss.HiddenBorder()
	}
	left, right := border.Render(shape.Left), border.Render(shape.Right)
	pad := surface.Render(strings.Repeat(" ", inset))
	lines := make([]string, 0, len(body)+2)
	lines = append(lines, m.whichKeyTopBorder(which, outer, shape))
	for _, line := range body {
		lines = append(lines, left+pad+line+pad+right)
	}
	lines = append(lines, m.whichKeyBottomBorder(which, outer, shape, g.page, g.pages))
	return strings.Join(lines, "\n")
}

// whichKeyRow joins one row of column cells with the panel column gap and pads it to the content width.
func (m Model) whichKeyRow(cells []string, width int) string {
	surface := lipgloss.NewStyle().Background(m.palette().PopupSurface())
	row := strings.Join(cells, surface.Render(gap(whichKeyColumnGap)))
	if fill := width - lipgloss.Width(row); fill > 0 {
		row += surface.Render(strings.Repeat(" ", fill))
	}
	return row
}

// renderWhichKeyEntry draws `key  Label count`: the key in the accent colour in the column's fixed key column, the
// label in the group colour role for a group (its trailing › comes from the BEAM) and plain text for a command, and
// the live count in the secondary colour after it. Captions use the secondary colour, not faint text, which is too
// light on the popup surface to read.
func (m Model) renderWhichKeyEntry(entry generated.WhichKeyEntry, column whichKeyColumn) string {
	p := m.palette()
	surface := lipgloss.NewStyle().Background(p.PopupSurface())
	key := textSmall.style(p).Foreground(p.slotOr(byte(generated.ColorRoleFocus), themeAccent)).Background(p.PopupSurface()).Render(entry.Key)
	key += surface.Render(strings.Repeat(" ", max(column.keyWidth-displayWidth(entry.Key), 0)+whichKeyKeyToLabel.cols()))

	labelStyle := whichKeyLabelText.style(p).Foreground(p.PopupText()).Background(p.PopupSurface())
	if entry.Kind == whichKeyKindGroup {
		labelStyle = labelStyle.Foreground(p.Role(generated.ColorRoleGroup))
	}
	countStyle := textCaption.style(p).Foreground(whichKeyCountColor(p, entry.CountTone)).Background(p.PopupSurface())

	text := labelStyle.Render(entry.Label)
	if entry.Count != "" {
		text += surface.Render(gap(whichKeyLabelToCount)) + countStyle.Render(entry.Count)
	}
	if displayWidth(text) > column.width {
		text = ansi.Wrap(text, column.width, "")
	}
	lines := strings.Split(text, "\n")
	for i, line := range lines {
		prefix := key
		if i > 0 {
			prefix = surface.Render(strings.Repeat(" ", column.keyWidth+whichKeyKeyToLabel.cols()))
		}
		lines[i] = prefix + line + surface.Render(strings.Repeat(" ", max(column.width-displayWidth(line), 0)))
	}
	return strings.Join(lines, "\n")
}

// whichKeyTopBorder draws the breadcrumb in the panel's top border: `╭ SPC › a Minga · 1 needs you ─────╮`. The
// breadcrumb starts in column 2, the panel's leading edge, where section names and keys start (anatomy rule 1).
func (m Model) whichKeyTopBorder(which protocol.WhichKey, width int, shape lipgloss.Border) string {
	p := m.palette()
	border := lipgloss.NewStyle().Foreground(p.PopupBorder()).Background(p.PopupSurface())
	keyStyle := textSmall.style(p).Foreground(p.slotOr(byte(generated.ColorRoleFocus), themeAccent)).Background(p.PopupSurface())
	labelStyle := whichKeyLabelText.style(p).Foreground(p.PopupText()).Background(p.PopupSurface())
	faint := textCaption.style(p).Foreground(p.Role(generated.ColorRoleTextMuted)).Background(p.PopupSurface())
	surface := lipgloss.NewStyle().Background(p.PopupSurface())

	var crumbs strings.Builder
	for i, crumb := range which.Breadcrumb {
		if i > 0 {
			crumbs.WriteString(faint.Render(" › "))
		}
		crumbs.WriteString(keyStyle.Render(crumb.Key))
		if crumb.Label != "" {
			style := labelStyle
			if i == len(which.Breadcrumb)-1 {
				// The open group's name is the panel's title.
				style = style.Bold(true)
			}
			crumbs.WriteString(surface.Render(" ") + style.Render(crumb.Label))
		}
	}
	if which.Count != "" {
		count := textCaption.style(p).Foreground(whichKeyCountColor(p, which.CountTone)).Background(p.PopupSurface())
		crumbs.WriteString(surface.Render(" ") + count.Render(which.Count))
	}
	title := surface.Render(" ") + crumbs.String() + surface.Render(" ")
	room := max(width-3, 0)
	if lipgloss.Width(title) > room {
		title = ansi.Truncate(title, room, "…")
	}
	fill := max(width-2-lipgloss.Width(title), 0)
	return border.Render(shape.TopLeft) + title + border.Render(strings.Repeat(shape.Top, fill)+shape.TopRight)
}

// whichKeyBottomBorder draws the panel's own keys right-aligned in the bottom border: `╰──── ⌫ back  esc close ─╯`.
func (m Model) whichKeyBottomBorder(which protocol.WhichKey, width int, shape lipgloss.Border, page, pages int) string {
	p := m.palette()
	border := lipgloss.NewStyle().Foreground(p.PopupBorder()).Background(p.PopupSurface())
	keyStyle := textSmall.style(p).Foreground(p.slotOr(byte(generated.ColorRoleFocus), themeAccent)).Background(p.PopupSurface())
	muted := textCaption.style(p).Foreground(p.Role(generated.ColorRoleTextMuted)).Background(p.PopupSurface())
	surface := lipgloss.NewStyle().Background(p.PopupSurface())

	hints := make([]string, 0, len(which.Hints))
	for _, hint := range which.Hints {
		hints = append(hints, keyStyle.Render(hint.Key)+surface.Render(gap(spaceXS))+muted.Render(hint.Label))
	}
	text := ""
	if len(hints) > 0 {
		text = surface.Render(" ") + strings.Join(hints, surface.Render(gap(spaceXL))) + surface.Render(" ")
	}
	leading := ""
	if pages > 1 {
		leading = surface.Render(" ") + keyStyle.Render(whichKeyPager(page, pages)) + surface.Render(" ")
		var keys []string
		if whichKeyPageKeyAvailable(which, 0) {
			keys = append(keys, "Tab next")
		}
		if whichKeyPageKeyAvailable(which, protocol.ModShift) {
			keys = append(keys, "S-Tab prev")
		}
		if len(keys) > 0 {
			help := surface.Render(" ") + muted.Render(strings.Join(keys, gap(spaceXL))) + surface.Render(" ")
			if lipgloss.Width(leading)+lipgloss.Width(help)+lipgloss.Width(text) <= width-4 {
				leading += help
			}
		}
	}
	if lipgloss.Width(text)+lipgloss.Width(leading) > max(width-4, 0) {
		text = ""
	}
	fill := max(width-3-lipgloss.Width(text)-lipgloss.Width(leading), 0)
	return border.Render(shape.BottomLeft) + leading + border.Render(strings.Repeat(shape.Bottom, fill)) + text + border.Render(shape.Bottom+shape.BottomRight)
}

func whichKeyPager(page, pages int) string {
	return "‹ " + strconv.Itoa(page+1) + "/" + strconv.Itoa(pages) + " ›"
}

// whichKeyCountColor is the colour role a count's tone names: the needs-you and failure state roles, as the modeline
// draws the same facts, or the secondary colour for a plain count.
func whichKeyCountColor(p palette, tone uint8) color.Color {
	switch tone {
	case protocol.WhichKeyCountNeedsYou:
		return p.Role(generated.ColorRoleNeedsYou)
	case protocol.WhichKeyCountError:
		return p.Role(generated.ColorRoleFailure)
	default:
		return p.Role(generated.ColorRoleTextMuted)
	}
}
