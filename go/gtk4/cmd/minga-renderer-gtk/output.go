package main

import (
	"fmt"
	"runtime"
	"slices"
	"sort"
	"time"

	coreglib "github.com/diamondburned/gotk4/pkg/core/glib"
	"github.com/diamondburned/gotk4/pkg/glib/v2"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/diamondburned/gotk4/pkg/pango"
	"github.com/getminga/minga/go/internal/drawerfollow"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

const outputHeaderHeight = 2 * listingRowHeight
const outputCompactWidth = 400

type outputTarget struct {
	offer  uint64
	stream uint32
}

type outputState struct {
	generated.GuiOutputDrawerFields
	follow                         drawerfollow.State
	anchor                         uint32
	reveal                         bool
	fit                            int
	reportedAnchor, reportedResume uint32
}

func (d outputState) target() outputTarget { return outputTarget{d.Offer, d.StreamInstance} }

func (d outputState) prepare(update generated.GuiOutputDrawerFields, height int) (outputState, error) {
	if update.Offer == 0 {
		return outputState{}, nil
	}
	previous := d.GuiOutputDrawerFields
	same := d.target() == (outputTarget{update.Offer, update.StreamInstance})
	if !same {
		if update.ReplaceRows == 0 {
			return d, nil
		}
		d = outputState{follow: drawerfollow.New(update.ScrollSequence, update.ResumeGeneration), anchor: update.AnchorID}
	}
	last := uint32(0)
	for _, row := range update.Rows {
		if row.ID <= last || row.Level >= 4 || row.Subsystem >= 8 || row.HasSource > 1 {
			return outputState{}, fmt.Errorf("invalid output row %d", row.ID)
		}
		last = row.ID
	}
	if update.ReplaceRows == 0 {
		rows := d.Rows[d.index(update.FirstRetainedID):]
		if len(rows) > 0 && len(update.Rows) > 0 && rows[len(rows)-1].ID >= update.Rows[0].ID {
			return outputState{}, fmt.Errorf("output rows overlap the retained stream")
		}
		if len(update.Rows) == 0 {
			update.Rows = rows
		} else {
			// The displayed snapshot must remain intact if a later command rejects this frame.
			update.Rows = append(rows[:len(rows):len(rows)], update.Rows...)
		}
	}
	if d.anchor == 0 && update.Follow == 0 {
		if same && previous.Follow != 0 && height > 0 && len(previous.Rows) > 0 {
			d.anchor = previous.Rows[d.start(height)].ID
		} else {
			d.anchor = update.AnchorID
		}
	}
	d.GuiOutputDrawerFields = update
	decision := d.follow.Commit(update)
	if decision.Release {
		d.anchor, d.reveal = 0, false
	} else if update.Follow == 0 && same && decision.Settled && previous.SelectedID != update.SelectedID &&
		previous.ResumeGeneration == update.ResumeGeneration && previous.Query == update.Query &&
		previous.LevelMask == update.LevelMask && previous.SubsystemMask == update.SubsystemMask && d.hasRow(previous.SelectedID) {
		d.reveal = true
	}
	if len(d.Rows) == 0 {
		d.anchor, d.reveal, d.fit = 0, false, 0
		d.reportedAnchor, d.reportedResume = 0, 0
	}
	return d, nil
}

func (d outputState) index(id uint32) int {
	return sort.Search(len(d.Rows), func(i int) bool { return d.Rows[i].ID >= id })
}

func (d outputState) hasRow(id uint32) bool {
	index := d.index(id)
	return index < len(d.Rows) && d.Rows[index].ID == id
}

func (d outputState) start(fit int) int {
	if d.anchor != 0 {
		return min(d.index(d.anchor), max(0, len(d.Rows)-1))
	}
	return max(0, len(d.Rows)-fit)
}

func (f *frontend) outputHeight() int {
	if f.scene.output.Offer == 0 || f.switcherVisible() {
		return 0
	}
	available := f.height - modelineHeight - max(minibufferHeight, f.minibufferAreaHeight())
	minimum := outputHeaderHeight + listingRowHeight
	height := min(max(available*int(f.scene.output.HeightPercent)/100, minimum), available*60/100)
	if height < minimum {
		return 0
	}
	return height
}

func (f *frontend) outputFit() int {
	return max(0, (f.outputHeight()-outputHeaderHeight)/listingRowHeight)
}

func (f *frontend) outputAction(target outputTarget, action protocol.OutputDrawerAction, value uint32) {
	d := &f.scene.output
	if d.target() != target || target.offer == 0 {
		return
	}
	switch action {
	case protocol.OutputScrolledAway, protocol.OutputSelect, protocol.OutputVisit:
		i := d.index(value)
		if i == len(d.Rows) || d.Rows[i].ID != value || action == protocol.OutputVisit && d.Rows[i].HasSource == 0 {
			return
		}
	}
	if action == protocol.OutputScrolledAway {
		stamp, proposal := d.follow.NextHold()
		if f.send(protocol.EncodeOutputViewport(target.offer, target.stream, action, value, stamp)) {
			d.follow, d.anchor, d.reveal = proposal, value, false
			d.reportedAnchor, d.reportedResume = value, d.ResumeGeneration
			f.publishChrome()
		}
		return
	}
	f.send(protocol.EncodeGUIOutputDrawerAction(target.offer, target.stream, action, value, ""))
}

func (f *frontend) observeOutput(target outputTarget, anchor, resume uint32) {
	d := &f.scene.output
	if target != d.target() || d.ResumeGeneration != resume || !d.hasRow(anchor) || d.reportedAnchor == anchor && d.reportedResume == resume {
		return
	}
	if f.send(protocol.EncodeOutputViewport(target.offer, target.stream, protocol.OutputObserveViewport, anchor, resume)) {
		d.reportedAnchor, d.reportedResume = anchor, resume
	}
}

type outputView struct {
	target                      outputTarget
	panel                       *gtk.Box
	title, status, query, empty *gtk.Label
	hold, latest                *gtk.Button
	filters                     *gtk.Box
	filterButtons               [4]*gtk.Button
	list                        *gtk.ListBox
	rows                        map[uint32]*gtk.ListBoxRow
	visible                     []generated.OutputDrawerRow
	selected                    *gtk.ListBoxRow
	resume                      uint32
	observing                   bool
	y, width, height            int
}

func (d *outputState) visible(fit int) []generated.OutputDrawerRow {
	if fit == 0 || len(d.Rows) == 0 {
		return nil
	}
	oldFit := d.fit
	d.fit = fit
	first := d.start(fit)
	held := d.anchor != 0 || d.Follow == 0
	if (held || d.reveal) && d.hasRow(d.SelectedID) {
		selected := d.index(d.SelectedID)
		wasVisible := first <= selected && selected < first+oldFit
		if d.reveal || held && fit < oldFit && wasVisible {
			first = min(max(first, selected-fit+1), selected)
		}
	}
	if held {
		d.anchor = d.Rows[first].ID
	}
	d.reveal = false
	return d.Rows[first:min(first+fit, len(d.Rows))]
}

func (f *frontend) showOutput() {
	d := &f.scene.output
	fit := f.outputFit()
	ui := f.chromeView.output
	if ui != nil && (ui.target != d.target() || fit == 0) {
		f.overlays.Remove(ui.panel)
		f.chromeView.output, ui = nil, nil
	}
	if d.Offer == 0 || fit == 0 {
		return
	}
	y := max(0, f.height-f.nativeFooterHeight())
	if ui == nil {
		ui = f.newOutputView(d.target())
		f.chromeView.output = ui
		f.overlays.Put(ui.panel, 0, float64(y))
	} else if y != ui.y {
		f.overlays.Move(ui.panel, 0, float64(y))
	}
	ui.y = y
	if height := f.outputHeight(); height != ui.height || f.width != ui.width {
		ui.panel.SetSizeRequest(f.width, height)
		if ui.width == 0 || (f.width < outputCompactWidth) != (ui.width < outputCompactWidth) {
			ui.layoutFilters(f.width < outputCompactWidth)
		}
		ui.width, ui.height = f.width, height
	}
	ui.title.SetText(d.Title)
	ui.query.SetText(d.Query)
	ui.query.SetTooltipText(d.Query)
	visible := d.visible(fit)
	following := d.anchor == 0 && d.Follow != 0
	if following {
		ui.status.SetText("Following")
	} else {
		ui.status.SetText("On hold")
	}
	ui.hold.SetVisible(following && len(visible) > 0)
	ui.latest.SetVisible(!following)
	ui.empty.SetVisible(len(visible) == 0)
	ui.updateRows(visible, d.SelectedID, f)
	ui.resume = d.ResumeGeneration
	if len(ui.visible) > 0 && !ui.observing && (d.reportedAnchor != ui.visible[0].ID || d.reportedResume != ui.resume) {
		ui.observing = true
		glib.IdleAdd(func() {
			ui.observing = false
			if f.chromeView.output == ui && ui.panel.Mapped() && len(ui.visible) > 0 {
				f.observeOutput(ui.target, ui.visible[0].ID, ui.resume)
			}
		})
	}
}

func (f *frontend) newOutputView(target outputTarget) *outputView {
	ui := &outputView{
		target: target,
		panel:  gtk.NewBox(gtk.OrientationVertical, 0),
		title:  label(""), status: label(""), query: label(""), empty: label("No matching output"),
		list: gtk.NewListBox(), rows: make(map[uint32]*gtk.ListBoxRow),
	}
	ui.panel.SetOverflow(gtk.OverflowHidden)
	ui.panel.AddCSSClass("minga-popover")
	ui.panel.AddCSSClass("minga-output")
	header := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
	header.SetSizeRequest(-1, listingRowHeight)
	inset(header)
	ui.title.AddCSSClass("heading")
	ui.title.SetHExpand(true)
	ui.title.SetFocusable(true)
	ui.hold = actionButton("Hold", "H", func() {
		if len(ui.visible) != 0 {
			f.outputAction(target, protocol.OutputScrolledAway, ui.visible[0].ID)
		}
	})
	ui.latest = actionButton("Latest", "G", func() { f.outputAction(target, protocol.OutputLatest, 0) })
	header.Append(ui.title)
	header.Append(ui.status)
	header.Append(ui.hold)
	header.Append(ui.latest)
	header.Append(actionButton("Close", "q", func() { f.outputAction(target, protocol.OutputClose, 0) }))
	ui.panel.Append(header)
	ui.filters = gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
	filterRow := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
	filterRow.SetSizeRequest(-1, listingRowHeight)
	inset(filterRow)
	for i, control := range []struct {
		text, hint string
		action     protocol.OutputDrawerAction
	}{
		{"Search", "Filter output by text (/)", protocol.OutputOpenQuery},
		{"Levels", "Filter output by level (l)", protocol.OutputOpenLevels},
		{"Subsystems", "Filter output by subsystem (s)", protocol.OutputOpenSubsystems},
		{"Reset filters", "Reset output filters (r)", protocol.OutputResetFilters},
	} {
		button := actionButton(control.text, control.hint, func() { f.outputAction(target, control.action, 0) })
		ui.filterButtons[i] = button
		ui.filters.Append(button)
	}
	filterRow.Append(ui.filters)
	filterRow.Append(ui.query)
	ui.query.SetHExpand(true)
	ui.panel.Append(filterRow)
	ui.list.SetSelectionMode(gtk.SelectionNone)
	ui.list.AddCSSClass("minga-output-list")
	ui.panel.Append(ui.list)
	ui.panel.Append(ui.empty)
	wheel := gtk.NewEventControllerScroll(gtk.EventControllerScrollVertical | gtk.EventControllerScrollDiscrete)
	wheel.SetPropagationPhase(gtk.PhaseCapture)
	wheel.ConnectScroll(func(_ float64, dy float64) bool {
		if f.chromeView.output != ui || len(ui.visible) == 0 || dy == 0 {
			return true
		}
		d := &f.scene.output
		start, fit := d.index(ui.visible[0].ID), f.outputFit()
		tail := max(0, len(d.Rows)-fit)
		next := clamp(start+int(dy)*3, 0, tail)
		if dy > 0 && next == tail && (d.anchor != 0 || d.Follow == 0) {
			f.outputAction(target, protocol.OutputLatest, 0)
		} else if next != start {
			f.outputAction(target, protocol.OutputScrolledAway, d.Rows[next].ID)
		}
		return true
	})
	ui.panel.AddController(wheel)
	return ui
}

// Keep every filter available on a narrow drawer without changing its row fit.
func (ui *outputView) layoutFilters(compact bool) {
	ui.filters.SetHomogeneous(compact)
	texts := [...]string{"Search", "Levels", "Subsystems", "Reset filters"}
	if compact {
		texts = [...]string{"Find", "Level", "System", "Reset"}
		ui.query.SetMaxWidthChars(8)
	} else {
		ui.query.SetMaxWidthChars(-1)
	}
	for i, button := range ui.filterButtons {
		button.SetLabel(texts[i])
		if l, ok := button.Child().(*gtk.Label); ok {
			l.SetSingleLineMode(true)
			l.SetEllipsize(pango.EllipsizeEnd)
		}
	}
}

func (ui *outputView) updateRows(visible []generated.OutputDrawerRow, selectedID uint32, f *frontend) {
	if !slices.Equal(ui.visible, visible) {
		// Both slices are ordered by stable row ID. Inserting a newly visible row must not interrupt input addressed to an existing one.
		old := 0
		for index, row := range visible {
			for old < len(ui.visible) && ui.visible[old].ID < row.ID {
				ui.removeRow(ui.visible[old].ID)
				old++
			}
			if old < len(ui.visible) && ui.visible[old].ID == row.ID {
				unchanged := ui.visible[old] == row
				old++
				if unchanged {
					continue
				}
				ui.removeRow(row.ID)
			}
			entry := ui.newRow(row, f)
			ui.rows[row.ID] = entry
			ui.list.Insert(entry, index)
		}
		for _, row := range ui.visible[old:] {
			ui.removeRow(row.ID)
		}
		clear(ui.visible)
		ui.visible = append(ui.visible[:0], visible...)
	}
	selected := ui.rows[selectedID]
	if selected == ui.selected {
		return
	}
	if ui.selected != nil {
		setOutputSelected(ui.selected, false)
	}
	if selected != nil {
		setOutputSelected(selected, true)
	}
	ui.selected = selected
}

func (ui *outputView) removeRow(id uint32) {
	row := ui.rows[id]
	if row == ui.selected {
		ui.selected = nil
	}
	ui.list.Remove(row)
	delete(ui.rows, id)
}

func (ui *outputView) newRow(row generated.OutputDrawerRow, f *frontend) *gtk.ListBoxRow {
	levels := [...]string{"Debug", "Info", "Warn", "Error"}
	subsystems := [...]string{"Editor", "LSP", "Parser", "Git", "Render", "Agent", "Zig", "GUI"}
	item := gtk.NewBox(gtk.OrientationHorizontal, 0)
	item.SetSizeRequest(-1, listingRowHeight)
	text := controlText(time.Unix(int64(row.TsSecs), 0).UTC().Format(time.TimeOnly), levels[row.Level], subsystems[row.Subsystem], row.Text)
	pick := actionButton(text, "", func() { f.outputAction(ui.target, protocol.OutputSelect, row.ID) })
	pick.SetHExpand(true)
	if l, ok := pick.Child().(*gtk.Label); ok {
		l.SetXAlign(0)
		l.SetSingleLineMode(true)
		l.SetEllipsize(pango.EllipsizeEnd)
	}
	item.Append(pick)
	if row.HasSource != 0 {
		item.Append(actionButton("Visit", "Enter", func() { f.outputAction(ui.target, protocol.OutputVisit, row.ID) }))
	}
	entry := gtk.NewListBoxRow()
	entry.SetActivatable(false)
	entry.SetFocusable(false)
	entry.SetChild(item)
	return entry
}

func setOutputSelected(row *gtk.ListBoxRow, selected bool) {
	if selected {
		row.AddCSSClass("selected")
	} else {
		row.RemoveCSSClass("selected")
	}
	// GTK collects selected as an optional boolean, using G_TYPE_INT to also represent undefined.
	var flag int32
	if selected {
		flag = 1
	}
	value := coreglib.NewValue(flag)
	row.Accessible.UpdateState([]gtk.AccessibleState{gtk.AccessibleStateSelected}, []coreglib.Value{*value})
	runtime.KeepAlive(value)
}
