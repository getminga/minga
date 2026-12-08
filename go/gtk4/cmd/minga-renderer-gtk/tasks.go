package main

import (
	"fmt"
	"reflect"
	"runtime"
	"strconv"
	"strings"

	"github.com/diamondburned/gotk4/pkg/cairo"
	coreglib "github.com/diamondburned/gotk4/pkg/core/glib"
	"github.com/diamondburned/gotk4/pkg/gdk/v4"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/diamondburned/gotk4/pkg/pango"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
	"github.com/getminga/minga/go/internal/tasks"
)

const (
	tasksHeaderHeight  = 2 * listingRowHeight
	tasksSelectionEdge = 3
)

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
	return tasksDrawerHeight(f.height - max(minibufferHeight, f.minibufferAreaHeight()))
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
	panel, headerBand, header, hints, hintRow, hintClose, body *gtk.Box
	title                                                      *gtk.Label
	headerScroll, hintScroll, scroll, prompt                   *gtk.ScrolledWindow
	viewport, promptViewport                                   *gtk.Viewport
	model                                                      generated.GuiTasksDrawerFields
	palette                                                    tasksPalette
	compact                                                    bool
	width, height                                              int
	witness                                                    tasksWitness
	presented                                                  tasks.Presentation
	reveal                                                     *gtk.Widget
	clock                                                      *gdk.FrameClock
	paint                                                      coreglib.SignalHandle
}

type tasksPalette struct {
	states                          [7]uint32
	needsYou, added, deleted, muted uint32
}

func (f *frontend) tasksColors() tasksPalette {
	fg := f.fixtureColor(themePopupFG, 0xe5e5e5)
	p := tasksPalette{
		added: f.fixtureColor(themeGitAdded, fg), deleted: f.fixtureColor(themeGitDeleted, fg),
		muted:    f.fixtureColor(byte(generated.ColorRoleTextMuted), fg),
		needsYou: f.fixtureColor(byte(generated.StateNeedsYou.Token().Role), fg),
	}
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
	// Shared, bounded metadata columns leave room for a wrapped goal at 800px. Stack only when the title column would become too narrow.
	compact := f.width < 640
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
	ui.layoutHeader()
}

func (f *frontend) newTasksView() *tasksView {
	ui := &tasksView{
		panel:      gtk.NewBox(gtk.OrientationVertical, 0),
		headerBand: gtk.NewBox(gtk.OrientationVertical, 0),
		header:     gtk.NewBox(gtk.OrientationHorizontal, chromeGap),
		hintRow:    gtk.NewBox(gtk.OrientationHorizontal, chromeGap),
		hints:      gtk.NewBox(gtk.OrientationHorizontal, chromeGap),
		hintClose:  gtk.NewBox(gtk.OrientationHorizontal, chromeGap),
		title:      label(""), body: gtk.NewBox(gtk.OrientationVertical, 0),
		scroll: gtk.NewScrolledWindow(), prompt: gtk.NewScrolledWindow(),
	}
	ui.panel.SetOverflow(gtk.OverflowHidden)
	ui.panel.AddCSSClass("minga-popover")
	ui.panel.AddCSSClass("minga-tasks")
	ui.title.AddCSSClass("heading")
	ui.title.SetFocusable(true)
	inset(ui.headerBand)
	ui.header.Append(ui.title)
	ui.headerScroll = tasksHeaderScroll(ui.header)
	ui.headerScroll.SetHExpand(true)
	ui.hintScroll = tasksHeaderScroll(ui.hints)
	ui.hintScroll.SetHExpand(true)
	// The close/back button stays outside the scrollable group so it cannot
	// be displaced by other hints when text is enlarged or the window shrinks.
	ui.hintRow.Append(ui.hintScroll)
	ui.hintRow.Append(ui.hintClose)
	ui.hintRow.SetSizeRequest(-1, listingRowHeight)
	ui.hintRow.SetHExpand(false)
	ui.headerBand.Append(ui.headerScroll)
	ui.headerBand.Append(ui.hintRow)
	ui.panel.Append(ui.headerBand)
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

func tasksHeaderScroll(content *gtk.Box) *gtk.ScrolledWindow {
	scroll := gtk.NewScrolledWindow()
	scroll.SetPolicy(gtk.PolicyExternal, gtk.PolicyNever)
	scroll.SetPropagateNaturalWidth(true)
	scroll.SetMinContentWidth(0)
	scroll.SetSizeRequest(-1, listingRowHeight)
	viewport := gtk.NewViewport(scroll.HAdjustment(), scroll.VAdjustment())
	viewport.SetScrollToFocus(false)
	viewport.SetChild(content)
	scroll.SetChild(viewport)
	return scroll
}

func tasksHeaderOrientation(width, titleWidth, hintsWidth int) gtk.Orientation {
	if hintsWidth == 0 || titleWidth+hintsWidth+chromeGap <= width-2*chromeInset {
		return gtk.OrientationHorizontal
	}
	return gtk.OrientationVertical
}

// A fixed pixel breakpoint cannot account for count changes or UI text
// scaling. Measure the native groups, not their current clipped allocations.
func (ui *tasksView) layoutHeader() bool {
	_, titleWidth, _, _ := ui.headerScroll.Measure(gtk.OrientationHorizontal, -1)
	_, hintWidth, _, _ := ui.hintRow.Measure(gtk.OrientationHorizontal, -1)
	orientation := tasksHeaderOrientation(ui.width, titleWidth, hintWidth)
	if ui.headerBand.Orientable.Orientation() == orientation {
		return false
	}
	ui.headerBand.Orientable.SetOrientation(orientation)
	if orientation == gtk.OrientationHorizontal {
		ui.headerBand.SetSpacing(chromeGap)
	} else {
		ui.headerBand.SetSpacing(0)
	}
	return true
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
		l := label("")
		l.SetEllipsize(pango.EllipsizeNone)
		name := fmt.Sprintf("%d %s", count.Count, state.Token().Word)
		visible := fmt.Sprintf("%d", count.Count)
		if state == generated.StateWaiting || state == generated.StateStopped {
			visible = name
		}
		l.SetMarkup(fmt.Sprintf("<span foreground=\"#%06x\">%s</span> %s", palette.states[count.State], markup(state.Token().Glyph), markup(visible)))
		l.SetTooltipText(name)
		nativeAccessibleName(l, name)
		ui.header.Append(l)
	}
	clearTasksBox(ui.hints)
	clearTasksBox(ui.hintClose)
	for _, hint := range drawer.Hints {
		if hint.Key == "j/k" {
			// The direction, not the pair of keys, is the hit target.
			group := gtk.NewBox(gtk.OrientationHorizontal, 0)
			ui.appendHint(f, group, drawer, "j", "j", "Next")
			ui.appendHint(f, group, drawer, "k", "k", "Previous")
			l := label(hint.Label)
			l.AddCSSClass("muted")
			group.Append(l)
			ui.hints.Append(group)
			continue
		}
		if hint.Key == "q" || hint.Key == "esc" {
			ui.appendHint(f, ui.hintClose, drawer, hint.Key, hint.Key+" "+hint.Label, hint.Label)
			continue
		}
		ui.appendHint(f, ui.hints, drawer, hint.Key, hint.Key+" "+hint.Label, hint.Label)
	}
	ui.hintScroll.SetVisible(ui.hints.FirstChild() != nil)
	ui.hintClose.SetVisible(ui.hintClose.FirstChild() != nil)
	ui.hintRow.SetVisible(len(drawer.Hints) != 0)
	clearTasksBox(ui.body)
	switch {
	case drawer.View != tasks.ListView:
		ui.showDocument(drawer)
	case drawer.HasEmpty != 0:
		ui.showEmpty(f, drawer.Empty, old.HasEmpty != 0 && old.Empty.Selected != drawer.Empty.Selected)
	default:
		columns := tasksRowColumns{
			words:   gtk.NewSizeGroup(gtk.SizeGroupHorizontal),
			age:     gtk.NewSizeGroup(gtk.SizeGroupHorizontal),
			actions: gtk.NewSizeGroup(gtk.SizeGroupHorizontal),
		}
		for _, row := range drawer.Rows {
			entry := ui.makeRow(f, row, columns)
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
		// The question takes the needs-you colour role, as on the board and the other frontends.
		prompt.SetMarkup(fmt.Sprintf("<span foreground=\"#%06x\">%s</span>", palette.needsYou, markup(drawer.Prompt)))
		prompt.SetMarginStart(chromeInset)
		prompt.SetMarginEnd(chromeInset)
		ui.promptViewport.SetChild(prompt)
		ui.witness = tasksWitness{label: prompt, clip: &ui.promptViewport.Widget}
	}
}

// Only use the routes the BEAM provides for a displayed hint. In particular,
// a row click names the selected row from this frame, while a diff decision
// must use the key route and the visibility of this exact painted offer.
func tasksHintAction(drawer generated.GuiTasksDrawerFields, key string) func(tasks.Presentation) []byte {
	if drawer.View != tasks.ListView && drawer.View != tasks.DiffView {
		for _, hint := range drawer.Hints {
			if hint.Key == "j/k" && (key == "j" || key == "k") {
				offer := drawer.KeyOffer
				return func(p tasks.Presentation) []byte {
					if offer == 0 || p.OutputOffer != offer {
						return nil
					}
					return p.Key(rune(key[0]), 0, false)
				}
			}
			if hint.Key == "q" && key == "q" {
				return func(tasks.Presentation) []byte {
					return protocol.EncodeGUITasksDrawerAction("", key, drawer.KeyOffer, false)
				}
			}
			if hint.Key == key && (key == "r" || key == "f" || key == "↩") {
				offer := drawer.KeyOffer
				return func(p tasks.Presentation) []byte {
					if offer == 0 || p.OutputOffer != offer {
						return nil
					}
					return protocol.EncodeGUITasksDrawerAction("", key, offer, false)
				}
			}
		}
		return nil
	}
	for _, hint := range drawer.Hints {
		if hint.Key != key || !tasks.FilterHint(hint) {
			continue
		}
		if drawer.View != tasks.ListView || drawer.Prompt != "" {
			return nil
		}
		return func(tasks.Presentation) []byte {
			return protocol.EncodeGUITasksDrawerAction("", key, 0, false)
		}
	}
	if key == "q" || key == "esc" {
		// The remaining q and esc hints are back/close controls.
		return func(tasks.Presentation) []byte {
			return protocol.EncodeGUITasksDrawerAction("", "q", 0, false)
		}
	}
	// A Stop question takes only its own answers; a diff's question is the one its answers answer.
	if drawer.Prompt != "" && drawer.View != tasks.DiffView {
		return nil
	}
	switch key {
	case "j", "k":
		// Movement (and scrolling) has no direct click action.
	case "y", "a", "t", "n":
		if drawer.View != tasks.DiffView || drawer.KeyOffer == 0 {
			return nil
		}
	case "c", "x", "↩":
		if drawer.View != tasks.ListView {
			return nil
		}
		if key == "c" {
			return func(tasks.Presentation) []byte {
				return protocol.EncodeGUITasksDrawerAction("", "c", 0, false)
			}
		}
		if key == "↩" && drawer.HasEmpty != 0 && int(drawer.Empty.Selected) < len(drawer.Empty.Actions) {
			id := drawer.Empty.Actions[drawer.Empty.Selected].ID
			return func(tasks.Presentation) []byte { return protocol.EncodeGUITasksDrawerAction("", "empty:"+id, 0, false) }
		}
		for _, row := range drawer.Rows {
			if row.Flags&tasks.Selected != 0 {
				target := tasks.RowTarget{ID: row.ID, Offer: row.ApprovalOffer}
				return func(p tasks.Presentation) []byte { return target.Action(key, p) }
			}
		}
		return nil
	default:
		// Multi-key jump prefixes and the output view's retry have no
		// exact click target in the model.
		return nil
	}
	r := rune(key[0])
	offer := drawer.KeyOffer
	return func(p tasks.Presentation) []byte {
		if p.KeyOffer != offer {
			return nil
		}
		return p.Key(r, 0, false)
	}
}

func (ui *tasksView) appendHint(f *frontend, group *gtk.Box, drawer generated.GuiTasksDrawerFields, key, text, tooltip string) {
	action := tasksHintAction(drawer, key)
	if action == nil {
		l := label(text)
		l.AddCSSClass("muted")
		group.Append(l)
		return
	}
	button := tasksActionButton(text, tooltip, func() {
		if packet := action(ui.presented); packet != nil {
			f.send(packet)
		}
	})
	if l, ok := button.Child().(*gtk.Label); ok && key != "q" && key != "esc" {
		l.SetEllipsize(pango.EllipsizeEnd)
	}
	group.Append(button)
}

func tasksActionButton(text, hint string, action func()) *gtk.Button {
	button := actionButton(text, hint, action)
	button.SetSizeRequest(24, 24)
	return button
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

// Native size groups align metadata and controls across all rows without letting a long activity consume the goal column.
type tasksRowColumns struct {
	words, age, actions *gtk.SizeGroup
}

func (ui *tasksView) makeRow(f *frontend, row generated.TasksDrawerRow, columns tasksRowColumns) *gtk.Box {
	target := tasks.RowTarget{ID: row.ID, Offer: row.ApprovalOffer}
	selected := row.Flags&tasks.Selected != 0
	expanded := tasks.Expanded(row)
	frame := gtk.NewBox(gtk.OrientationHorizontal, 0)
	inset(frame)
	entry := gtk.NewBox(gtk.OrientationVertical, 0)
	entry.SetHExpand(true)
	state, validState := generated.SpineStateFromWire(row.State)
	if selected {
		frame.AddCSSClass("selected")
	}
	if selected && validState {
		edge := gtk.NewDrawingArea()
		edge.SetContentWidth(tasksSelectionEdge)
		color := ui.palette.states[row.State]
		edge.SetDrawFunc(func(_ *gtk.DrawingArea, cr *cairo.Context, width, height int) {
			fill(cr, color, 0, 0, float64(width), float64(height))
		})
		frame.Append(edge)
	} else {
		entry.SetMarginStart(tasksSelectionEdge)
	}
	frame.Append(entry)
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
	if validState {
		content.Append(ui.colorLabel(state.Token().Glyph, ui.palette.states[row.State]))
	}
	title := label(row.Title)
	if selected {
		title = tasksWrappedLabel(row.Title)
	}
	title.SetHExpand(true)
	title.AddCSSClass("heading")
	title.SetTooltipText(row.Title)
	content.Append(title)
	if !ui.compact {
		words := label(row.Words)
		if selected || (validState && state == generated.StateWaiting) {
			words = tasksWrappedLabel(row.Words)
		}
		words.SetWidthChars(28)
		words.SetMaxWidthChars(28)
		words.SetHExpand(false)
		columns.words.AddWidget(words)
		content.Append(words)
		age := label(row.Age)
		age.SetEllipsize(pango.EllipsizeNone)
		age.SetXAlign(1)
		columns.age.AddWidget(age)
		content.Append(age)
	}
	pick.SetChild(content)
	title.SetMnemonicWidget(pick)
	name := controlText(row.Title, row.Words, row.Age)
	if validState {
		name = controlText(row.Title, state.Token().Word, row.Words, row.Age)
	}
	pick.ConnectMap(func() { nativeAccessibleName(pick, name) })
	tasksAccessibleSelection(pick, selected)
	line.Append(pick)
	action := func(hint generated.TasksDrawerHint) *gtk.Button {
		button := tasksActionButton("", hint.Label, func() {
			f.send(target.Action(hint.Key, ui.presented))
		})
		if l, ok := button.Child().(*gtk.Label); ok {
			l.SetMarkup("<span font_family=\"monospace\" weight=\"semibold\">" + markup(hint.Key) + "</span> " + markup(hint.Label))
		}
		button.ConnectMap(func() { nativeAccessibleName(button, hint.Key+" "+hint.Label) })
		return button
	}
	if !ui.compact {
		group := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
		if !expanded {
			for _, hint := range row.Actions {
				group.Append(action(hint))
			}
		}
		columns.actions.AddWidget(group)
		line.Append(group)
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
		flow.SetHAlign(gtk.AlignStart)
		flow.SetMinChildrenPerLine(1)
		flow.SetColumnSpacing(chromeGap)
		flow.SetRowSpacing(2)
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
	frame.AddController(menu)
	return frame
}

func tasksAccessibleSelection(button *gtk.Button, selected bool) {
	var flag int32
	if selected {
		flag = 1
	}
	value := coreglib.NewValue(flag)
	button.Accessible.UpdateState([]gtk.AccessibleState{gtk.AccessibleStateSelected}, []coreglib.Value{*value})
	runtime.KeepAlive(value)
}

func (ui *tasksView) showEmpty(f *frontend, empty generated.EmptyList, reveal bool) {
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
	actions := gtk.NewBox(gtk.OrientationVertical, 2)
	actions.SetHAlign(gtk.AlignStart)
	actions.SetMarginTop(chromeGap)
	actions.SetMarginStart(chromeInset * 2)
	actions.SetMarginEnd(chromeInset * 2)
	keys := gtk.NewSizeGroup(gtk.SizeGroupHorizontal)
	for i, action := range empty.Actions {
		// Keys share the natural width of the widest key, not padding in a
		// proportional label. Keep the complete row as the click target.
		button := tasksActionButton("", action.Label, func() {
			f.send(protocol.EncodeGUITasksDrawerAction("", "empty:"+action.ID, 0, false))
		})
		content := gtk.NewBox(gtk.OrientationHorizontal, chromeInset)
		key := label("")
		key.SetEllipsize(pango.EllipsizeNone)
		key.SetMarkup("<span font_family=\"monospace\">" + markup(action.Key) + "</span>")
		keys.AddWidget(key)
		content.Append(key)
		actionLabel := tasksWrappedLabel(action.Label)
		actionLabel.SetMnemonicWidget(button)
		content.Append(actionLabel)
		button.SetChild(content)
		button.ConnectMap(func() { nativeAccessibleName(button, action.Label) })
		tasksAccessibleSelection(button, i == int(empty.Selected))
		if i == int(empty.Selected) {
			button.AddCSSClass("selected")
			if reveal {
				ui.reveal = &button.Widget
			}
		}
		actions.Append(button)
	}
	ui.body.Append(actions)
}

func (ui *tasksView) showDocument(drawer generated.GuiTasksDrawerFields) {
	if drawer.View != tasks.DiffView {
		summary, location, _ := strings.Cut(drawer.ViewTitle, "\n")
		title := tasksWrappedLabel(summary)
		title.AddCSSClass("heading")
		if len(drawer.Counts) == 1 {
			title.SetMarkup(fmt.Sprintf("<span foreground=\"#%06x\">%s</span>", ui.palette.states[drawer.Counts[0].State], markup(summary)))
		}
		title.SetMarginStart(chromeInset)
		title.SetMarginEnd(chromeInset)
		ui.body.Append(title)
		target := tasksWrappedLabel(location)
		target.SetMarginStart(chromeInset)
		target.SetMarginEnd(chromeInset)
		ui.body.Append(target)
	} else {
		// The approval header: its first line (the state and task) in the state's colour, then the operation on the
		// exact path and the change's scope.
		for index, part := range strings.Split(drawer.ViewTitle, "\n") {
			title := tasksWrappedLabel(part)
			if index == 0 {
				title.AddCSSClass("heading")
				if len(drawer.Counts) == 1 {
					title.SetMarkup(fmt.Sprintf("<span foreground=\"#%06x\">%s</span>", ui.palette.states[drawer.Counts[0].State], markup(part)))
				}
			}
			title.SetSelectable(index > 0)
			title.SetMarginStart(chromeInset)
			title.SetMarginEnd(chromeInset)
			ui.body.Append(title)
			if drawer.ViewTitle != "" && drawer.Prompt == "" {
				ui.witness = tasksWitness{label: title, clip: &ui.viewport.Widget}
			}
		}
	}
	// A diff's file line numbers sit in a muted column wide enough for the largest.
	numberWidth := 0
	for _, line := range drawer.ViewLines {
		if line.Number != 0 {
			numberWidth = max(numberWidth, len(strconv.FormatUint(uint64(line.Number), 10)))
		}
	}
	for _, line := range drawer.ViewLines[min(int(drawer.ViewOffset), len(drawer.ViewLines)):] {
		text := line.Text
		if text == "" {
			text = " "
		}
		l := tasksWrappedLabel(text)
		if drawer.View == tasks.DiffView {
			// A changed line is code, so it breaks at any character and never hides its tail behind an ellipsis.
			l.SetWrapMode(pango.WrapChar)
		} else {
			l.SetSelectable(true)
		}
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
		if line.Number != 0 {
			nativeAccessibleName(l, fmt.Sprintf("line %d %s", line.Number, text))
		}
		if numberWidth == 0 {
			l.SetMarginStart(chromeInset)
			l.SetMarginEnd(chromeInset)
			ui.body.Append(l)
			continue
		}
		// The number sits in its own column, so a wrapped line continues under a blank gutter.
		number := ""
		if line.Number != 0 {
			number = strconv.FormatUint(uint64(line.Number), 10)
		}
		gutter := label("")
		gutter.SetEllipsize(pango.EllipsizeNone)
		gutter.SetVAlign(gtk.AlignStart)
		gutter.SetMarkup(fmt.Sprintf("<span font_family=\"monospace\" foreground=\"#%06x\">%s </span>", ui.palette.muted, markup(fmt.Sprintf("%*s", numberWidth, number))))
		row := gtk.NewBox(gtk.OrientationHorizontal, 0)
		row.SetMarginStart(chromeInset)
		row.SetMarginEnd(chromeInset)
		row.Append(gutter)
		row.Append(l)
		ui.body.Append(row)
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
	// A GTK settings/font change can happen without a new semantic frame.
	// Keep the just-painted witness until the new layout has itself painted.
	if ui.layoutHeader() {
		return
	}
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
