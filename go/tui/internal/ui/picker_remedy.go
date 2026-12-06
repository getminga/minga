package ui

import (
	"fmt"
	"hash/maphash"
	"strings"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	"github.com/getminga/minga/go/internal/protocol"
)

const (
	pickerRemedyPreviousZone = "picker:remedy:previous"
	pickerRemedyNextZone     = "picker:remedy:next"
)

// A reading position belongs to one exact offered item, its text and its wrapping geometry.
// Changing any of these drops the local position, never the BEAM's selection.
type pickerRemedyBasis struct {
	generation, revision, itemID uint32
	text                         string
	width, rows                  int
}

type pickerRemedyScroll struct {
	basis pickerRemedyBasis
	page  int
}

type pickerRemedyPage struct {
	scroll  pickerRemedyScroll
	lines   []string
	pages   int
	compact bool // With one row for detail, paging controls occupy the ordinary help row.
}

// height counts the detail and its paging controls above the ordinary help row.
func (p pickerRemedyPage) height() int {
	if p.pages > 1 && !p.compact {
		return p.scroll.basis.rows + 1
	}
	return p.scroll.basis.rows
}

func (m Model) pickerRemedyPage(picker protocol.Picker, index int, remedy string, maxRows int) pickerRemedyPage {
	if maxRows <= 0 {
		return pickerRemedyPage{}
	}
	room := max(m.width-listRowTrailingInset.cols()*2, 1)
	lines := wrapText(remedy, room)
	rows := min(len(lines), maxRows)
	compact := len(lines) > maxRows && maxRows == 1
	if len(lines) > maxRows && !compact {
		rows-- // Reserve a line for the pager, without changing the item window between pages.
	}
	basis := pickerRemedyBasis{picker.Generation, picker.ListRevision, picker.Items[index].ActivationID, remedy, m.width, rows}
	pages := (len(lines)-1)/rows + 1
	page := 0
	if m.pickerRemedyScroll.basis == basis {
		page = min(m.pickerRemedyScroll.page, pages-1)
	}
	start := page * rows
	return pickerRemedyPage{scroll: pickerRemedyScroll{basis, page}, lines: lines[start:min(start+rows, len(lines))], pages: pages, compact: compact}
}

func (m Model) renderPickerRemedy(remedy pickerRemedyPage) []string {
	if remedy.pages == 0 {
		return nil
	}
	p := m.palette()
	style := lipgloss.NewStyle().Foreground(p.PopupText()).Background(p.PopupChrome()).Width(m.width).ColorWhitespace(true)
	rows := remedy.scroll.basis.rows
	lines := make([]string, 0, rows+1)
	for _, line := range remedy.lines {
		lines = append(lines, renderPadded(style, gap(listRowTrailingInset)+line, m.width))
	}
	for len(lines) < rows {
		lines = append(lines, renderPadded(style, "", m.width))
	}
	if remedy.pages == 1 {
		return lines
	}
	m.zones.picker.remedy = remedy.scroll
	muted := style.UnsetWidth().Foreground(p.PopupMutedText())
	control := muted.Foreground(p.Accent())
	page := remedy.scroll.page
	previous, next := muted.Render("⇧↑ prev"), muted.Render("⇧↓ next")
	if page > 0 {
		previous = m.zones.Mark(pickerRemedyPreviousZone, control.Render("⇧↑ prev"))
	}
	if page+1 < remedy.pages {
		next = m.zones.Mark(pickerRemedyNextZone, control.Render("⇧↓ next"))
	}
	pager := strings.Join([]string{previous, muted.Render(fmt.Sprintf("Details %d/%d", page+1, remedy.pages)), next}, gap(spaceXL))
	return append(lines, renderPadded(style, gap(listRowTrailingInset)+pager, m.width))
}

func (m Model) currentPickerRemedy(picker protocol.Picker) pickerRemedyPage {
	if !picker.Visible || picker.Presentation == protocol.PickerSwitcher {
		return pickerRemedyPage{}
	}
	preview, _ := m.pickerPreview()
	return m.pickerPopupModel().pickerLayout(picker, preview).remedy
}

// The local position is disposable on focus, offer, selection, content or size changes.
func (m *Model) reconcilePickerRemedy() {
	if m.pickerRemedyScroll == (pickerRemedyScroll{}) {
		return
	}
	picker, _ := m.picker()
	component, _ := m.focusedComponent()
	if component != "picker" || m.currentPickerRemedy(picker).scroll.basis != m.pickerRemedyScroll.basis {
		m.pickerRemedyScroll = pickerRemedyScroll{}
	}
}

func (m *Model) movePickerRemedy(remedy pickerRemedyPage, delta int) {
	m.pickerRemedyScroll = remedy.scroll
	m.pickerRemedyScroll.page = min(max(remedy.scroll.page+delta, 0), remedy.pages-1)
}

func (m *Model) presentPickerRemedyKey(msg tea.KeyPressMsg) bool {
	key := msg.Key()
	if key.Mod != tea.ModShift || (key.Code != tea.KeyUp && key.Code != tea.KeyDown) {
		return false
	}
	picker, ok := m.picker()
	if !ok || picker.ModePrefix != "" || m.pickerPendingInputSeq != 0 || m.pickerAwaitingUnsequencedInput {
		return false
	}
	// A user binding belongs to the BEAM, not to the local reading controls.
	cp, mods, _ := keyIdentity(key)
	for _, offered := range picker.Keys {
		if offered.Codepoint == uint32(cp) && offered.Modifiers == mods {
			return false
		}
	}
	remedy := m.currentPickerRemedy(picker)
	if remedy.pages <= 1 {
		return false
	}
	delta := 1
	if key.Code == tea.KeyUp {
		delta = -1
	}
	m.movePickerRemedy(remedy, delta)
	return true
}

type pickerRemedyPress struct {
	scroll pickerRemedyScroll
	delta  int
}

var pickerRemedyHitSeed = maphash.MakeSeed()

// Capture the controls from the published view, not the most recently composed zones.
func (m Model) presentedPickerRemedyHandler(layers []*lipgloss.Layer) (func(tea.MouseClickMsg) (pickerRemedyPress, bool), uint64) {
	scroll := m.zones.picker.remedy
	if scroll.basis.itemID == 0 || !m.pickerVisible() || m.whichKeyVisible() {
		return nil, 0
	}
	previous, next := m.zones.Get(pickerRemedyPreviousZone), m.zones.Get(pickerRemedyNextZone)
	buttons := [2]uiRect{}
	if previous != nil {
		buttons[0] = actMenuZoneRect(previous)
	}
	if next != nil {
		buttons[1] = actMenuZoneRect(next)
	}
	stamp := maphash.Comparable(pickerRemedyHitSeed, scroll) ^ maphash.Comparable(pickerRemedyHitSeed, buttons)
	return func(click tea.MouseClickMsg) (pickerRemedyPress, bool) {
		for _, layer := range layers {
			if layer.GetZ() > pickerLayerZ && (uiRect{X: layer.GetX(), Y: layer.GetY(), Width: layer.Width(), Height: layer.Height()}).Contains(click.X, click.Y) {
				return pickerRemedyPress{}, false
			}
		}
		for i, box := range buttons {
			if box.Contains(click.X, click.Y) {
				return pickerRemedyPress{scroll, i*2 - 1}, true
			}
		}
		return pickerRemedyPress{}, false
	}, stamp
}

func (m *Model) applyPickerRemedyPress(press pickerRemedyPress) {
	picker, _ := m.picker()
	component, _ := m.focusedComponent()
	// The published control names its exact record and page, unlike a keyboard
	// preview. Unsequenced input must not block reading a newly committed record.
	if component != "picker" || !picker.Visible || m.pickerPendingInputSeq != 0 {
		return
	}
	remedy := m.currentPickerRemedy(picker)
	if remedy.pages > 1 && remedy.scroll == press.scroll {
		m.movePickerRemedy(remedy, press.delta)
	}
}
