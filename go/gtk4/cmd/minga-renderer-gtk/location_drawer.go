package main

import (
	"bytes"
	"fmt"
	"slices"
	"sort"

	"github.com/diamondburned/gotk4/pkg/core/glib"
	"github.com/diamondburned/gotk4/pkg/gdk/v4"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/diamondburned/gotk4/pkg/pango"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

const (
	diagnosticsFocusSurface = 17
	quickfixFocusSurface    = 19
	locationCompactWidth    = 560
	locationHeaderHeight    = listingRowHeight
)

// Only a full publication can establish resident rows. A keyframe starts with
// an empty chrome map, so a metadata update cannot borrow a previous base.
func retainLocationRows(chrome map[byte]protocol.ChromePayload, update protocol.ChromePayload) error {
	prior := chrome[update.Opcode]
	switch update.Opcode {
	case generated.OPGuiDiagnosticsDrawer:
		d := &update.DiagnosticsDrawer
		if d.ReplaceRows == 0 {
			if d.Offer != prior.DiagnosticsDrawer.Offer {
				return fmt.Errorf("GTK diagnostics metadata has no matching publication")
			}
			d.Rows = prior.DiagnosticsDrawer.Rows
		}
	case generated.OPGuiQuickfixDrawer:
		d := &update.QuickfixDrawer
		if d.ReplaceRows == 0 {
			if d.Offer != prior.QuickfixDrawer.Offer {
				return fmt.Errorf("GTK quickfix metadata has no matching list")
			}
			d.Rows = prior.QuickfixDrawer.Rows
		}
	}
	chrome[update.Opcode] = update
	return nil
}

// A presentation contains only shared data; row IDs are never recovered from
// display strings. Quickfix row IDs are their one-based index in this list.
type locationDrawer struct {
	opcode            byte
	offer             uint64
	focused           bool
	selected, current uint64
	title             string
	hints             []generated.TasksDrawerHint
	empty             generated.EmptyList
	diagnostics       []generated.DiagnosticsDrawerRow
	quickfix          []generated.QuickfixDrawerRow
}

func (s scene) locationDrawer() locationDrawer {
	if d := s.chrome[generated.OPGuiDiagnosticsDrawer].DiagnosticsDrawer; d.Offer != 0 {
		return locationDrawer{opcode: generated.OPGuiDiagnosticsDrawer, offer: d.Offer, focused: d.Focused != 0,
			selected: d.SelectedID, title: d.Title, hints: d.Hints, empty: d.Empty, diagnostics: d.Rows}
	}
	if d := s.chrome[generated.OPGuiQuickfixDrawer].QuickfixDrawer; d.Offer != 0 {
		return locationDrawer{opcode: generated.OPGuiQuickfixDrawer, offer: d.Offer, focused: d.Focused != 0,
			selected: uint64(d.SelectedID), current: uint64(d.CurrentID), title: d.Title, hints: d.Hints, quickfix: d.Rows}
	}
	return locationDrawer{}
}

func (d locationDrawer) surface() uint8 {
	if d.opcode == generated.OPGuiDiagnosticsDrawer {
		return diagnosticsFocusSurface
	}
	return quickfixFocusSurface
}

func (d locationDrawer) sameRows(other locationDrawer) bool {
	return d.opcode == other.opcode && d.offer == other.offer && slices.Equal(d.diagnostics, other.diagnostics) &&
		slices.Equal(d.quickfix, other.quickfix) && d.empty.Title == other.empty.Title && d.empty.Why == other.empty.Why &&
		d.empty.Glyph == other.empty.Glyph && slices.Equal(d.empty.Actions, other.empty.Actions) && slices.Equal(d.hints, other.hints)
}

func (d locationDrawer) index(id uint64) int {
	if d.opcode == generated.OPGuiQuickfixDrawer {
		if id != 0 && id <= uint64(len(d.quickfix)) {
			return int(id) - 1
		}
		return -1
	}
	i := sort.Search(len(d.diagnostics), func(i int) bool { return d.diagnostics[i].ID >= id })
	if i < len(d.diagnostics) && d.diagnostics[i].ID == id {
		return i
	}
	return -1
}

func (d locationDrawer) packet(kind byte, id uint64) []byte {
	if d.offer == 0 || kind == 1 && d.index(id) < 0 {
		return nil
	}
	if d.opcode == generated.OPGuiDiagnosticsDrawer {
		if !d.focused {
			return nil
		}
		return protocol.EncodeGUIDiagnosticsDrawerAction(d.offer, kind, id)
	}
	return protocol.EncodeGUIQuickfixDrawerAction(d.offer, kind, uint32(id))
}

func diagnosticRemedy(id string) byte {
	switch id {
	case "lsp_restart":
		return 2
	case "tool_manage":
		return 3
	case "lsp_info":
		return 4
	default:
		return 0
	}
}

func (d locationDrawer) selectedPacket() []byte {
	if d.selected != 0 {
		return d.packet(1, d.selected)
	}
	if d.opcode == generated.OPGuiDiagnosticsDrawer && int(d.empty.Selected) < len(d.empty.Actions) {
		if kind := diagnosticRemedy(d.empty.Actions[d.empty.Selected].ID); kind != 0 {
			return d.packet(kind, 0)
		}
	}
	return nil
}

func locationDrawerHeight(available int) int {
	minimum := locationHeaderHeight + 2*listingRowHeight + 1
	height := min(max(available*40/100, minimum), available/2)
	if height < minimum {
		return 0
	}
	return height
}

func (f *frontend) locationDrawerHeight() int {
	if f.switcherVisible() || f.scene.locationDrawer().offer == 0 {
		return 0
	}
	return locationDrawerHeight(f.height - max(minibufferHeight, f.minibufferAreaHeight()))
}

type locationDrawerView struct {
	model                locationDrawer
	panel, header, hints *gtk.Box
	title                *gtk.Label
	scroll               *gtk.ScrolledWindow
	list                 *gtk.ListBox
	rows                 []*gtk.ListBoxRow
	activations          map[uintptr]func()
	markers              []*gtk.Label
	jump                 *gtk.Button
	selectedRow          *gtk.ListBoxRow
	currentID            uint64
	painted              bool
	paintedSelection     locationDrawer
	reveal               bool
	compact              bool
	width, height        int
	clock                *gdk.FrameClock
	paint                glib.SignalHandle
}

func (ui *locationDrawerView) surface() uint8 { return ui.model.surface() }

func (f *frontend) showLocationDrawer() {
	d := f.scene.locationDrawer()
	height := f.locationDrawerHeight()
	compact := f.width < locationCompactWidth
	ui := f.chromeView.locations
	if ui != nil && (height == 0 || !ui.model.sameRows(d) || ui.compact != compact) {
		f.overlays.Remove(ui.panel)
		f.chromeView.locations, ui = nil, nil
	}
	if height == 0 {
		return
	}
	if ui == nil {
		ui = f.newLocationDrawer(d, compact)
		f.chromeView.locations = ui
		f.overlays.Put(ui.panel, 0, float64(max(0, f.height-f.nativeFooterHeight())))
	}
	f.overlays.Move(ui.panel, 0, float64(max(0, f.height-f.nativeFooterHeight())))
	if ui.width != f.width || ui.height != height {
		ui.panel.SetSizeRequest(f.width, height)
		ui.width, ui.height = f.width, height
		ui.reveal = true
		ui.painted = false
	}
	ui.update(f, d)
}

func (f *frontend) newLocationDrawer(d locationDrawer, compact bool) *locationDrawerView {
	ui := &locationDrawerView{model: d, compact: compact, reveal: true, panel: gtk.NewBox(gtk.OrientationVertical, 0),
		header: gtk.NewBox(gtk.OrientationHorizontal, chromeGap), hints: gtk.NewBox(gtk.OrientationHorizontal, chromeGap),
		title: label(d.title), scroll: gtk.NewScrolledWindow(), list: gtk.NewListBox()}
	ui.panel.AddCSSClass("minga-popover")
	ui.panel.AddCSSClass("minga-locations")
	ui.panel.SetFocusable(true)
	ui.panel.SetOverflow(gtk.OverflowHidden)
	ui.header.SetSizeRequest(-1, locationHeaderHeight)
	inset(ui.header)
	if d.opcode == generated.OPGuiQuickfixDrawer && !compact {
		buffer := label("*quickfix*")
		buffer.AddCSSClass("muted")
		ui.header.Append(buffer)
	}
	ui.title.SetHExpand(true)
	ui.title.AddCSSClass("heading")
	ui.header.Append(ui.title)
	for _, hint := range d.hints {
		text := hint.Key + " " + hint.Label
		switch hint.Key {
		case "q":
			close := actionButton(text, "Close "+d.title, func() { ui.send(f, ui.model.packet(0, 0)) })
			nativeAccessibleName(close, "Close "+d.title)
			if l, ok := close.Child().(*gtk.Label); ok {
				nativeAccessibleName(l, "Close "+d.title)
			}
			ui.header.Append(close)
		case "↩":
			ui.replaceJump(f, hint)
		default:
			l := label(text)
			if compact && d.opcode == generated.OPGuiQuickfixDrawer {
				l.SetText(hint.Key)
				l.SetTooltipText(text)
				nativeAccessibleName(l, text)
			}
			l.AddCSSClass("muted")
			ui.hints.Append(l)
		}
	}
	// Keep Close reachable independently of the hint strip at compact widths.
	strip := tasksHeaderScroll(ui.hints)
	strip.SetHExpand(false)
	ui.header.InsertChildAfter(strip, ui.title)
	ui.panel.Append(ui.header)
	ui.scroll.SetPolicy(gtk.PolicyNever, gtk.PolicyAutomatic)
	ui.scroll.SetOverlayScrolling(false)
	ui.scroll.SetVExpand(true)
	ui.list.SetSelectionMode(gtk.SelectionSingle)
	ui.list.SetActivateOnSingleClick(true)
	ui.activations = make(map[uintptr]func())
	ui.list.ConnectRowActivated(func(row *gtk.ListBoxRow) {
		if activate := ui.activations[row.Object.Native()]; activate != nil {
			activate()
		}
	})
	ui.list.AddCSSClass("minga-location-list")
	nativeAccessibleName(ui.list, d.title+" locations")
	ui.scroll.SetChild(ui.list)
	ui.panel.Append(ui.scroll)
	if d.empty.Title != "" {
		for _, text := range []string{controlText(d.empty.Glyph, d.empty.Title), d.empty.Why} {
			l := label(text)
			l.SetSingleLineMode(false)
			l.SetWrap(true)
			l.SetWrapMode(pango.WrapWordChar)
			l.SetEllipsize(pango.EllipsizeNone)
			nativeAccessibleName(l, text)
			l.SetTooltipText(text)
			l.SetMarginStart(chromeInset)
			l.SetSizeRequest(-1, listingRowHeight)
			r := gtk.NewListBoxRow()
			r.SetActivatable(false)
			r.SetFocusable(false)
			r.SetSelectable(false)
			r.SetChild(l)
			ui.list.Append(r)
		}
		for _, action := range d.empty.Actions {
			kind := diagnosticRemedy(action.ID)
			if kind == 0 {
				continue
			}
			ui.appendRow(controlText(action.Key, action.Label), "", "", "", "", func() { ui.send(f, ui.model.packet(kind, 0)) })
		}
	} else if d.opcode == generated.OPGuiDiagnosticsDrawer {
		for _, row := range d.diagnostics {
			severity := [...]string{"", "Error", "Warning", "Info", "Hint"}[row.Severity]
			class := [...]string{"", "error", "warning", "", ""}[row.Severity]
			ui.appendRow(row.Message, row.Location, row.Producer, severity, class, func() { ui.send(f, ui.model.packet(1, row.ID)) })
		}
	} else {
		for i, row := range d.quickfix {
			id := uint64(i + 1)
			ui.appendRow(row.Location, row.Text, "", "", "quickfix", func() { ui.send(f, ui.model.packet(1, id)) })
		}
		if len(d.quickfix) == 0 {
			ui.list.Append(label("The quickfix list is empty"))
		}
	}
	// The list's native selected state mirrors BEAM selection. A pointer
	// press is not a local selection command; row activation visits it.
	ui.list.ConnectRowSelected(func(row *gtk.ListBoxRow) {
		if row == nil && ui.selectedRow != nil || row != nil && (ui.selectedRow == nil || row.Object.Native() != ui.selectedRow.Object.Native()) {
			ui.list.SelectRow(ui.selectedRow)
		}
	})
	ui.panel.ConnectMap(func() {
		if clock, ok := ui.panel.FrameClock().(*gdk.FrameClock); ok {
			ui.clock = clock
			ui.paint = clock.ConnectAfterPaint(func() {
				wasPainted := ui.painted
				ui.afterPaint()
				if !wasPainted && f.chromeView.locations == ui && f.owner().Surface == ui.surface() {
					f.applyFocus()
				}
			})
		}
	})
	ui.panel.ConnectUnmap(func() {
		if ui.clock != nil {
			ui.clock.HandlerDisconnect(ui.paint)
			ui.clock = nil
		}
		ui.painted = false
	})
	ui.update(f, d)
	return ui
}

// Retire the native button when its selected action changes, just as an old
// row widget is retired on publication replacement. A held physical press
// must not acquire a different location on release. A fresh native activation
// (including accessibility) still addresses the currently painted action.
func (ui *locationDrawerView) replaceJump(f *frontend, hint generated.TasksDrawerHint) {
	target := ui.model.selectedPacket()
	text := hint.Key + " " + hint.Label
	var button *gtk.Button
	button = actionButton(text, text, func() {
		if ui.jump == button && bytes.Equal(target, ui.paintedSelection.selectedPacket()) {
			ui.send(f, target)
		}
	})
	name := hint.Label + " selected location"
	if ui.model.empty.Title != "" {
		name = hint.Label + " selected action"
	}
	nativeAccessibleName(button, name)
	if l, ok := button.Child().(*gtk.Label); ok {
		nativeAccessibleName(l, name)
	}
	if ui.jump == nil {
		ui.hints.Append(button)
	} else {
		ui.hints.InsertChildAfter(button, ui.jump)
		ui.hints.Remove(ui.jump)
	}
	ui.jump = button
}

func (ui *locationDrawerView) appendRow(title, meta, source, severity, class string, activate func()) {
	item := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
	mark := label(severity)
	mark.SetEllipsize(pango.EllipsizeNone)
	mark.AddCSSClass("location-mark")
	if class == "quickfix" {
		mark.SetText(" ")
		mark.SetSizeRequest(16, -1)
	}
	if severity != "" || class == "quickfix" {
		item.Append(mark)
	}
	name := controlText(severity, title, meta, source)
	// A native button gives the row an accessible action, as GTK list items
	// expose selection but not activation through AT-SPI.
	button := actionButton(title, name, activate)
	button.SetHExpand(class != "quickfix")
	button.AddCSSClass("location-row-action")
	main := button.Child().(*gtk.Label)
	main.SetXAlign(0)
	main.SetSingleLineMode(true)
	main.SetEllipsize(pango.EllipsizeEnd)
	nativeAccessibleName(main, name)
	nativeAccessibleName(button, name)
	if class == "quickfix" {
		main.SetEllipsize(pango.EllipsizeStart)
		main.SetMaxWidthChars(45)
		main.SetHAlign(gtk.AlignStart)
		main.AddCSSClass("location-path")
	}
	item.Append(button)
	if meta != "" {
		l := label(meta)
		if class == "quickfix" {
			l.SetHExpand(true)
		} else {
			l.SetEllipsize(pango.EllipsizeNone)
		}
		l.AddCSSClass("muted")
		item.Append(l)
	}
	if source != "" {
		l := label(source)
		l.SetMaxWidthChars(14)
		l.AddCSSClass("muted")
		item.Append(l)
	}
	item.SetMarginStart(9)
	item.SetMarginEnd(9)
	entry := gtk.NewListBoxRow()
	entry.SetActivatable(true)
	entry.SetFocusable(false)
	entry.SetSizeRequest(-1, listingRowHeight)
	entry.SetTooltipText(name)
	entry.SetChild(item)
	ui.activations[entry.Object.Native()] = activate
	if class != "" {
		entry.AddCSSClass(class)
	}
	entry.ConnectMap(func() {
		nativeAccessibleName(entry, name)
		nativeAccessibleName(item, name)
	})
	ui.list.Append(entry)
	ui.rows = append(ui.rows, entry)
	ui.markers = append(ui.markers, mark)
}

func (ui *locationDrawerView) update(f *frontend, d locationDrawer) {
	old := ui.model
	ui.model = d
	ui.title.SetText(d.title)
	ui.title.SetTooltipText(d.title)
	if d.focused {
		ui.panel.AddCSSClass("focused")
	} else {
		ui.panel.RemoveCSSClass("focused")
	}
	if ui.jump != nil {
		if old.selected != d.selected || old.empty.Selected != d.empty.Selected ||
			(d.opcode == generated.OPGuiDiagnosticsDrawer && old.focused != d.focused) {
			for _, hint := range d.hints {
				if hint.Key == "↩" {
					ui.replaceJump(f, hint)
					break
				}
			}
		}
		ui.jump.SetSensitive((d.focused || d.opcode == generated.OPGuiQuickfixDrawer) && (d.selected != 0 || len(d.empty.Actions) != 0))
	}
	if old.selected != d.selected || old.empty.Selected != d.empty.Selected || old.focused != d.focused {
		ui.reveal = true
	}
	var selected *gtk.ListBoxRow
	if i := ui.selectedIndex(); i >= 0 && i < len(ui.rows) {
		selected = ui.rows[i]
	}
	if selected != ui.selectedRow {
		ui.selectedRow = selected
		ui.list.SelectRow(selected)
	}
	if d.opcode == generated.OPGuiQuickfixDrawer && ui.currentID != d.current {
		if i := d.index(ui.currentID); i >= 0 {
			ui.markers[i].SetText(" ")
		}
		if i := d.index(d.current); i >= 0 {
			ui.markers[i].SetText("→")
		}
		ui.currentID = d.current
	}
}

func (ui *locationDrawerView) selectedIndex() int {
	if ui.model.empty.Title != "" && len(ui.model.empty.Actions) > 0 {
		return int(ui.model.empty.Selected)
	}
	return ui.model.index(ui.model.selected)
}

func (ui *locationDrawerView) afterPaint() {
	if ui.reveal {
		index := ui.selectedIndex()
		if index >= 0 && index < len(ui.rows) {
			if bounds, ok := ui.rows[index].ComputeBounds(ui.list); ok {
				adj := ui.scroll.VAdjustment()
				if adj.PageSize() <= 0 {
					return
				}
				top, bottom := float64(bounds.Y()), float64(bounds.Y()+bounds.Height())
				adj.SetValue(max(min(adj.Value(), top), bottom-adj.PageSize()))
			}
		}
		ui.reveal = false
	}
	ui.painted, ui.paintedSelection = true, ui.model
}

func (ui *locationDrawerView) send(f *frontend, packet []byte) {
	if f.chromeView.locations != ui || !ui.painted || !ui.panel.Mapped() || len(packet) == 0 {
		return
	}
	if f.scene.minibufferInput() || f.scene.chrome[generated.OPGuiPicker].Picker.Visible || f.scene.chrome[generated.OPGuiWhichKey].Which.Visible {
		return
	}
	if _, _, modal := f.modalFocus(); modal {
		return
	}
	f.send(packet)
}

// Enter addresses the painted selection, not a potentially newer publication
// on the BEAM. All navigation keys still resolve through the shared keymap.
func (f *frontend) locationDrawerKey(r rune, mods byte, repeated bool) bool {
	owner := f.owner().Surface
	if owner != diagnosticsFocusSurface && owner != quickfixFocusSurface || r != 13 || mods != 0 || f.scene.minibufferInput() {
		return false
	}
	if ui := f.chromeView.locations; ui != nil && ui.surface() == owner && !repeated {
		ui.send(f, ui.paintedSelection.selectedPacket())
	}
	return true
}

func (f *frontend) closeLocationDrawerOutside() bool {
	ui := f.chromeView.locations
	if ui == nil || ui.surface() != f.owner().Surface || f.scene.minibufferInput() {
		return false
	}
	ui.send(f, ui.paintedSelection.packet(0, 0))
	return true
}
