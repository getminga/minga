package main

import (
	"fmt"
	"reflect"
	"strings"

	coreglib "github.com/diamondburned/gotk4/pkg/core/glib"
	"github.com/diamondburned/gotk4/pkg/gdk/v4"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/diamondburned/gotk4/pkg/pango"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
	"github.com/getminga/minga/go/internal/tasks"
)

const tasksHeaderHeight = 2 * listingRowHeight

func tasksDrawerHeight(available int) int {
	height := min(max(available*40/100, tasksHeaderHeight+listingRowHeight), available/2)
	if height < tasksHeaderHeight+listingRowHeight {
		return 0
	}
	return height
}

func (f *frontend) tasksHeight() int {
	if f.switcherVisible() || f.scene.chrome[generated.OPGuiTasksDrawer].TasksDrawer.Visible == 0 {
		return 0
	}
	return tasksDrawerHeight(f.height - modelineHeight - max(minibufferHeight, f.minibufferAreaHeight()))
}

func (f *frontend) tasksKey(r rune, mods byte, repeated bool) bool {
	if f.owner().Surface != 14 {
		return false
	}
	var presented tasks.Presentation
	if ui := f.chromeView.tasks; ui != nil {
		presented = ui.presented
	}
	f.send(presented.Key(r, mods, repeated))
	return true
}

type tasksWitness struct {
	label *gtk.Label
	clip  *gtk.Widget
}

type tasksView struct {
	panel, header, hints, body *gtk.Box
	title                      *gtk.Label
	scroll, prompt             *gtk.ScrolledWindow
	viewport, promptViewport   *gtk.Viewport
	model                      generated.GuiTasksDrawerFields
	palette                    tasksPalette
	compact                    bool
	width, height              int
	witness                    tasksWitness
	presented                  tasks.Presentation
	reveal                     *gtk.Widget
	clock                      *gdk.FrameClock
	paint                      coreglib.SignalHandle
}

type tasksPalette struct {
	states         [7]uint32
	added, deleted uint32
}

func (f *frontend) tasksColors() tasksPalette {
	fg := f.fixtureColor(themePopupFG, 0xe5e5e5)
	p := tasksPalette{added: f.fixtureColor(themeGitAdded, fg), deleted: f.fixtureColor(themeGitDeleted, fg)}
	for wire := byte(1); wire <= 6; wire++ {
		state, _ := generated.SpineStateFromWire(wire)
		p.states[wire] = f.fixtureColor(byte(state.Token().Role), fg)
	}
	return p
}

func (f *frontend) showTasks() {
	ui := f.chromeView.tasks
	drawer := f.scene.chrome[generated.OPGuiTasksDrawer].TasksDrawer
	height := f.tasksHeight()
	if height == 0 {
		if ui != nil {
			if f.switcherVisible() || drawer.Visible != 0 {
				ui.panel.SetVisible(false)
			} else {
				f.overlays.Remove(ui.panel)
				f.chromeView.tasks = nil
			}
		}
		return
	}
	if ui == nil {
		ui = f.newTasksView()
		f.chromeView.tasks = ui
		f.overlays.Put(ui.panel, 0, float64(max(0, f.height-f.nativeFooterHeight())))
	}
	palette := f.tasksColors()
	compact := f.width < 850
	if !reflect.DeepEqual(drawer, ui.model) || palette != ui.palette || compact != ui.compact {
		ui.update(f, drawer, palette, compact)
	}
	// Unlike window content, this is native chrome; its height is reserved
	// before reporting editor rows, not deducted a second time from the grid.
	f.overlays.Move(ui.panel, 0, float64(max(0, f.height-f.nativeFooterHeight())))
	ui.panel.SetSizeRequest(f.width, height)
	ui.width, ui.height = f.width, height
	if drawer.Prompt != "" {
		ui.prompt.SetSizeRequest(-1, min(3*listingRowHeight, max(listingRowHeight, height/3)))
	}
	ui.panel.SetVisible(true)
}

func (f *frontend) newTasksView() *tasksView {
	ui := &tasksView{
		panel:  gtk.NewBox(gtk.OrientationVertical, 0),
		header: gtk.NewBox(gtk.OrientationHorizontal, chromeGap),
		hints:  gtk.NewBox(gtk.OrientationHorizontal, chromeGap),
		title:  label(""), body: gtk.NewBox(gtk.OrientationVertical, 0),
		scroll: gtk.NewScrolledWindow(), prompt: gtk.NewScrolledWindow(),
	}
	ui.panel.SetOverflow(gtk.OverflowHidden)
	ui.panel.AddCSSClass("minga-popover")
	ui.panel.AddCSSClass("minga-tasks")
	ui.title.AddCSSClass("heading")
	ui.title.SetFocusable(true)
	ui.title.SetHExpand(true)
	for _, header := range []*gtk.Box{ui.header, ui.hints} {
		inset(header)
		header.SetSizeRequest(-1, listingRowHeight)
		ui.panel.Append(header)
	}
	ui.header.Append(ui.title)
	ui.scroll.SetPolicy(gtk.PolicyNever, gtk.PolicyAutomatic)
	ui.scroll.SetOverlayScrolling(false)
	ui.scroll.SetVExpand(true)
	ui.viewport = gtk.NewViewport(ui.scroll.HAdjustment(), ui.scroll.VAdjustment())
	ui.viewport.SetScrollToFocus(false)
	ui.viewport.SetChild(ui.body)
	ui.scroll.SetChild(ui.viewport)
	ui.panel.Append(ui.scroll)
	ui.prompt.SetPolicy(gtk.PolicyNever, gtk.PolicyAutomatic)
	ui.prompt.SetOverlayScrolling(false)
	ui.promptViewport = gtk.NewViewport(ui.prompt.HAdjustment(), ui.prompt.VAdjustment())
	ui.promptViewport.SetScrollToFocus(false)
	ui.prompt.SetChild(ui.promptViewport)
	ui.prompt.SetSizeRequest(-1, listingRowHeight)
	ui.prompt.SetVisible(false)
	ui.panel.Append(ui.prompt)

	// A frame commit may replace a request before GTK paints it. The input
	// handler deliberately retains the last painted offer until after paint.
	ui.panel.ConnectMap(func() {
		if clock, ok := ui.panel.FrameClock().(*gdk.FrameClock); ok {
			ui.clock = clock
			ui.paint = clock.ConnectAfterPaint(ui.afterPaint)
		}
	})
	ui.panel.ConnectUnmap(func() {
		if ui.clock != nil {
			ui.clock.HandlerDisconnect(ui.paint)
			ui.clock = nil
		}
		ui.presented = tasks.Presentation{}
	})
	return ui
}

func clearTasksBox(box *gtk.Box) {
	for child := box.FirstChild(); child != nil; child = box.FirstChild() {
		box.Remove(child)
	}
}

func (ui *tasksView) update(f *frontend, drawer generated.GuiTasksDrawerFields, palette tasksPalette, compact bool) {
	old := ui.model
	reveal := old.Visible == 0 || old.View != drawer.View || old.ViewOffset != drawer.ViewOffset || old.KeyOffer != drawer.KeyOffer || tasks.SelectedID(old) != tasks.SelectedID(drawer)
	if reveal && drawer.View != tasks.ListView {
		ui.scroll.VAdjustment().SetValue(0)
	}
	ui.reveal = nil
	ui.witness = tasksWitness{}
	ui.model, ui.palette, ui.compact = drawer, palette, compact
	ui.title.SetText(controlText(drawer.Name, drawer.Title, drawer.Note))
	for child := ui.title.NextSibling(); child != nil; child = ui.title.NextSibling() {
		ui.header.Remove(child)
	}
	for _, count := range drawer.Counts {
		state, ok := generated.SpineStateFromWire(count.State)
		if !ok {
			continue
		}
		l := ui.colorLabel(fmt.Sprintf("%s %d", state.Token().Glyph, count.Count), palette.states[count.State])
		l.SetTooltipText(fmt.Sprintf("%d %s", count.Count, state.Token().Word))
		ui.header.Append(l)
	}
	clearTasksBox(ui.hints)
	var hints []string
	for _, hint := range drawer.Hints {
		if hint.Key == "q" {
			ui.hints.Append(actionButton(hint.Key+" "+hint.Label, hint.Label, func() {
				f.send(protocol.EncodeGUITasksDrawerAction("", "q", 0, false))
			}))
		} else {
			hints = append(hints, hint.Key+" "+hint.Label)
		}
	}
	keys := label(controlText(hints...))
	keys.SetHExpand(true)
	keys.AddCSSClass("muted")
	ui.hints.Prepend(keys)
	clearTasksBox(ui.body)
	switch {
	case drawer.View != tasks.ListView:
		ui.showDocument(drawer)
	case drawer.HasEmpty != 0:
		ui.showEmpty(f, drawer.Empty)
	default:
		for _, row := range drawer.Rows {
			entry := ui.makeRow(f, row)
			ui.body.Append(entry)
			if reveal && row.Flags&tasks.Selected != 0 {
				ui.reveal = &entry.Widget
			}
		}
	}
	blank := gtk.NewBox(gtk.OrientationVertical, 0)
	focus := gtk.NewGestureClick()
	focus.SetButton(1)
	focus.ConnectReleased(func(_ int, _, _ float64) {
		f.send(protocol.EncodeGUITasksDrawerAction("", "focus", 0, false))
	})
	blank.AddController(focus)
	blank.SetVExpand(true)
	ui.body.Append(blank)
	ui.prompt.SetVisible(drawer.Prompt != "")
	if drawer.Prompt != "" {
		prompt := tasksWrappedLabel(drawer.Prompt)
		prompt.AddCSSClass("heading")
		prompt.SetMarginStart(chromeInset)
		prompt.SetMarginEnd(chromeInset)
		ui.promptViewport.SetChild(prompt)
		ui.witness = tasksWitness{label: prompt, clip: &ui.promptViewport.Widget}
	}
}

func tasksWrappedLabel(text string) *gtk.Label {
	l := gtk.NewLabel(text)
	l.SetXAlign(0)
	l.SetWrap(true)
	l.SetWrapMode(pango.WrapWordChar)
	l.SetHExpand(true)
	return l
}

func (ui *tasksView) colorLabel(text string, color uint32) *gtk.Label {
	l := label("")
	l.SetMarkup(fmt.Sprintf("<span foreground=\"#%06x\">%s</span>", color, markup(text)))
	return l
}

func (ui *tasksView) makeRow(f *frontend, row generated.TasksDrawerRow) *gtk.Box {
	target := tasks.RowTarget{ID: row.ID, Offer: row.ApprovalOffer}
	selected := row.Flags&tasks.Selected != 0
	expanded := tasks.Expanded(row)
	entry := gtk.NewBox(gtk.OrientationVertical, 0)
	inset(entry)
	if selected {
		entry.AddCSSClass("selected")
	}
	line := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
	line.SetSizeRequest(-1, listingRowHeight)
	pick := actionButton("", "Select "+row.Title, func() { f.send(target.Action("select", ui.presented)) })
	pick.SetHExpand(true)
	content := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
	if row.Depth != 0 {
		branch := "├─"
		if row.Flags&tasks.LastChild != 0 {
			branch = "└─"
		}
		content.Append(label(strings.Repeat("  ", int(row.Depth)-1) + branch))
	}
	if state, ok := generated.SpineStateFromWire(row.State); ok {
		content.Append(ui.colorLabel(state.Token().Glyph, ui.palette.states[row.State]))
	}
	title := label(row.Title)
	title.SetHExpand(true)
	title.AddCSSClass("heading")
	content.Append(title)
	if !ui.compact {
		words := label(row.Words)
		words.SetWidthChars(20)
		words.SetHExpand(true)
		content.Append(words)
		content.Append(label(row.Age))
	}
	pick.SetChild(content)
	line.Append(pick)
	action := func(hint generated.TasksDrawerHint) *gtk.Button {
		return actionButton(hint.Key+" "+hint.Label, hint.Label, func() {
			f.send(target.Action(hint.Key, ui.presented))
		})
	}
	if !expanded && !ui.compact {
		for _, hint := range row.Actions {
			line.Append(action(hint))
		}
	}
	entry.Append(line)
	if ui.compact {
		meta := tasksWrappedLabel(controlText(row.Words, row.Age))
		meta.SetMarginStart(chromeInset * 3)
		entry.Append(meta)
	}
	if expanded {
		for i, detail := range row.Detail {
			l := tasksWrappedLabel(detail.Text)
			l.SetMarginStart(chromeInset * 3)
			entry.Append(l)
			if i == 0 && detail.Text != "" && row.ApprovalOffer != 0 {
				ui.witness = tasksWitness{label: l, clip: &ui.viewport.Widget}
			}
		}
	}
	if (expanded || ui.compact) && len(row.Actions) != 0 {
		flow := gtk.NewFlowBox()
		flow.SetSelectionMode(gtk.SelectionNone)
		flow.SetMaxChildrenPerLine(uint(len(row.Actions)))
		flow.SetMarginStart(chromeInset * 3)
		for _, hint := range row.Actions {
			button := action(hint)
			if l, ok := button.Child().(*gtk.Label); ok {
				l.SetWrap(true)
				l.SetWrapMode(pango.WrapWordChar)
			}
			flow.Append(button)
		}
		entry.Append(flow)
	}
	menu := gtk.NewGestureClick()
	menu.SetButton(3)
	menu.ConnectPressed(func(_ int, _, _ float64) {
		f.send(protocol.EncodeGUIActMenuTasksTarget(target.ID, target.Offer))
		menu.SetState(gtk.EventSequenceClaimed)
	})
	entry.AddController(menu)
	return entry
}

func (ui *tasksView) showEmpty(f *frontend, empty generated.EmptyList) {
	for i, text := range []string{strings.TrimSpace(empty.Glyph + " " + empty.Title), empty.Why} {
		l := tasksWrappedLabel(text)
		l.SetMarginStart(chromeInset * 2)
		l.SetMarginEnd(chromeInset * 2)
		if i == 0 {
			l.AddCSSClass("heading")
		} else {
			l.AddCSSClass("muted")
		}
		ui.body.Append(l)
	}
	for i, action := range empty.Actions {
		button := actionButton(action.Key+"   "+action.Label, action.Label, func() {
			f.send(protocol.EncodeGUIExecuteCommand(action.ID))
		})
		if l, ok := button.Child().(*gtk.Label); ok {
			l.SetXAlign(0)
		}
		button.SetMarginStart(chromeInset * 2)
		button.SetMarginEnd(chromeInset * 2)
		if i == int(empty.Selected) {
			button.AddCSSClass("selected")
		}
		ui.body.Append(button)
	}
}

func (ui *tasksView) showDocument(drawer generated.GuiTasksDrawerFields) {
	title := tasksWrappedLabel(drawer.ViewTitle)
	title.AddCSSClass("heading")
	title.SetMarginStart(chromeInset)
	title.SetMarginEnd(chromeInset)
	ui.body.Append(title)
	if drawer.View == tasks.DiffView && drawer.ViewTitle != "" {
		ui.witness = tasksWitness{label: title, clip: &ui.viewport.Widget}
	}
	for _, line := range drawer.ViewLines[min(int(drawer.ViewOffset), len(drawer.ViewLines)):] {
		text := line.Text
		if text == "" {
			text = " "
		}
		l := label(text)
		l.SetMarginStart(chromeInset)
		l.SetMarginEnd(chromeInset)
		color := ""
		if drawer.View == tasks.DiffView {
			switch {
			case strings.HasPrefix(text, "+"):
				color = fmt.Sprintf(" foreground=\"#%06x\"", ui.palette.added)
			case strings.HasPrefix(text, "-"):
				color = fmt.Sprintf(" foreground=\"#%06x\"", ui.palette.deleted)
			case strings.HasPrefix(text, "@@"):
				l.AddCSSClass("muted")
			}
		}
		l.SetMarkup("<span font_family=\"monospace\"" + color + ">" + markup(text) + "</span>")
		ui.body.Append(l)
	}
}

func tasksFullyVisible(x, y, width, height, clipWidth, clipHeight float32) bool {
	return width > 0 && height > 0 && x >= 0 && y >= 0 && x+width <= clipWidth && y+height <= clipHeight
}

func (w tasksWitness) visible(panel *gtk.Box, panelWidth, panelHeight int) bool {
	if w.label == nil || !w.label.Mapped() || !w.clip.Mapped() || w.label.Layout().IsEllipsized() {
		return false
	}
	bounds, ok := w.label.ComputeBounds(w.clip)
	if !ok {
		return false
	}
	// Check text, rather than the label's expanded allocation. Hard wrapping
	// can make the request taller than the viewport, in which case it is not
	// a witness for a decision even if its first line is on the screen.
	x, y := w.label.LayoutOffsets()
	width, height := w.label.Layout().PixelSize()
	if !tasksFullyVisible(bounds.X()+float32(x), bounds.Y()+float32(y), float32(width), float32(height), float32(w.clip.Width()), float32(w.clip.Height())) {
		return false
	}
	bounds, ok = w.label.ComputeBounds(panel)
	return ok && tasksFullyVisible(bounds.X()+float32(x), bounds.Y()+float32(y), float32(width), float32(height), float32(panelWidth), float32(panelHeight))
}

func (ui *tasksView) afterPaint() {
	if !ui.panel.Mapped() {
		return
	}
	ui.presented = tasks.Present(ui.model, ui.witness.visible(ui.panel, ui.width, ui.height))
	if ui.reveal != nil {
		if bounds, ok := ui.reveal.ComputeBounds(ui.viewport); ok {
			adjustment := ui.scroll.VAdjustment()
			y, height := float64(bounds.Y()), float64(bounds.Height())
			page := adjustment.PageSize()
			if y < 0 || height > page {
				adjustment.SetValue(adjustment.Value() + y)
			} else if y+height > page {
				adjustment.SetValue(adjustment.Value() + y + height - page)
			}
		}
		ui.reveal = nil
	}
}
