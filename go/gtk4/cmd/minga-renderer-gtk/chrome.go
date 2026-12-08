package main

import (
	"fmt"
	"reflect"
	"strings"

	"github.com/diamondburned/gotk4/pkg/core/glib"
	"github.com/diamondburned/gotk4/pkg/gdk/v4"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/diamondburned/gotk4/pkg/pango"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

const (
	chromeInset          = 8
	chromeGap            = 6
	modelineHeight       = 28
	minibufferHeight     = 34
	newTaskHeight        = 2 * minibufferHeight
	listingRowHeight     = 28
	maxPickerRows        = 14
	pickerSurfaceID      = 14
	pickerFocusSurface   = 8
	pickerQueryResponder = 1
)

type focusable interface {
	gtk.Widgetter
	GrabFocus() bool
}

type chromeView struct {
	widgets                            []gtk.Widgetter
	pickerRoot                         *gtk.Fixed
	pickerBackdrop                     *gtk.DrawingArea
	pickerBody, pickerPreview          *gtk.Box
	pickerPanel, pickerRows            *gtk.Box
	pickerHeading, pickerQuery         *gtk.Label
	pickerDetail, pickerHints          *gtk.Label
	pickerGeneration                   uint32
	output                             *outputView
	tasks                              *tasksView
	locations                          *locationDrawerView
	conversation                       *conversationView
	confirmation                       *reviewConfirmationView
	actMenu                            *actMenuView
	completion                         *completionView
	preedit                            *gtk.Label
	newTask                            *gtk.Box
	modeline                           *gtk.Box
	modelineOwner                      inputTarget
	hover                              *gtk.Box
	hoverScroll                        *gtk.ScrolledWindow
	hoverFocus                         *gtk.Box
	whichKey                           *gtk.Box
	whichKeyFooter                     int
	fit                                protocol.PickerFit
	previous                           map[byte]protocol.ChromePayload
	lastWidth, lastHeight              int
	modelineWidth                      int
	css                                *gtk.CSSProvider
	locationColors                     [3]uint32
	questionColor                      uint32
	treeColors                         [13]uint32
	modelBG, modelFG, popupBG, popupFG uint32
	cursorColors                       [2]uint32
}

func (f *frontend) nativeFooterHeight() int {
	return f.minibufferAreaHeight() + f.outputHeight() + f.tasksHeight() + f.locationDrawerHeight() + f.switcherHeight()
}

func (f *frontend) switcherVisible() bool {
	picker := f.scene.chrome[generated.OPGuiPicker].Picker
	return picker.Visible && picker.Presentation == protocol.PickerSwitcher
}

func (f *frontend) switcherHeight() int {
	if !f.switcherVisible() {
		return 0
	}
	return max(0, (f.height-max(minibufferHeight, f.minibufferAreaHeight()))/2)
}
func (f *frontend) publishChrome() {
	ui := &f.chromeView
	f.applyChromeTheme()
	f.showConversation()
	if ui.lastWidth == f.width && ui.lastHeight == f.height && ui.modelineWidth == f.modelineWidth && ui.modelineOwner == f.scene.inputTarget() && reflect.DeepEqual(ui.previous, f.scene.chrome) {
		f.showOutput()
		f.showTasks()
		f.showLocationDrawer()
		f.showCompletion()
		f.raisePicker()
		f.showActMenu()
		return
	}
	mini := f.scene.chrome[generated.OPGuiMinibuffer].Mini
	keepConfirmation := ui.confirmation != nil && ui.lastWidth == f.width && ui.lastHeight == f.height &&
		reflect.DeepEqual(ui.previous[generated.OPGuiMinibuffer].Mini, mini)
	keepHover := ui.hover != nil && ui.lastWidth == f.width && ui.lastHeight == f.height &&
		reflect.DeepEqual(ui.previous[generated.OPGuiHoverPopup].Hover, f.scene.chrome[generated.OPGuiHoverPopup].Hover) &&
		ui.previous[generated.OPGuiHoverAction].HoverAction == f.scene.chrome[generated.OPGuiHoverAction].HoverAction
	keepWhichKey := ui.whichKey != nil && ui.lastWidth == f.width && ui.lastHeight == f.height &&
		ui.whichKeyFooter == f.nativeFooterHeight() &&
		reflect.DeepEqual(ui.previous[generated.OPGuiWhichKey].Which, f.scene.chrome[generated.OPGuiWhichKey].Which)
	keepModeline := ui.modeline != nil && ui.modelineWidth == f.modelineWidth &&
		ui.modelineOwner == f.scene.inputTarget() &&
		reflect.DeepEqual(ui.previous[generated.OPGuiStatusBar].Status, f.scene.chrome[generated.OPGuiStatusBar].Status) &&
		reflect.DeepEqual(ui.previous[generated.OPGuiTheme].Theme, f.scene.chrome[generated.OPGuiTheme].Theme)
	ui.lastWidth, ui.lastHeight = f.width, f.height
	ui.modelineWidth = f.modelineWidth
	ui.previous = f.scene.chrome
	kept := ui.widgets[:0]
	for _, widget := range ui.widgets {
		if keepConfirmation && widget == ui.confirmation.panel {
			kept = append(kept, widget)
			continue
		}
		if keepHover && widget == ui.hover {
			kept = append(kept, widget)
			continue
		}
		if keepWhichKey && widget == ui.whichKey {
			kept = append(kept, widget)
			continue
		}
		f.overlays.Remove(widget)
	}
	ui.widgets = kept
	ui.preedit = nil
	ui.newTask = nil
	if !keepModeline {
		if ui.modeline != nil {
			f.modelineLayer.Remove(ui.modeline)
		}
		ui.modeline = nil
	}
	ui.modelineOwner = f.scene.inputTarget()
	if !keepHover {
		ui.hover, ui.hoverFocus, ui.hoverScroll = nil, nil, nil
	}
	if !keepConfirmation {
		ui.confirmation = nil
	}
	if !keepWhichKey {
		ui.whichKey = nil
	}
	if home := f.scene.chrome[generated.OPGuiEmptyState].EmptyState; home.Visible {
		f.showHome(home)
	}
	if status, ok := f.scene.chrome[generated.OPGuiStatusBar]; ok && !keepModeline {
		f.showModeline(status.Status)
	}
	if mini.Visible && !keepConfirmation {
		f.showMinibuffer(mini)
	}
	f.showOutput()
	f.showTasks()
	f.showLocationDrawer()
	if which := f.scene.chrome[generated.OPGuiWhichKey].Which; which.Visible && !keepWhichKey {
		f.showWhichKey(which)
	} else if keepWhichKey {
		ui.whichKey.InsertBefore(f.overlays, nil)
	}
	if picker := f.scene.chrome[generated.OPGuiPicker].Picker; picker.Visible {
		f.showPicker(picker)
	} else {
		if ui.pickerRoot != nil {
			f.removeModal(ui.pickerRoot)
			ui.pickerRoot, ui.pickerBackdrop = nil, nil
			ui.pickerPanel, ui.pickerBody, ui.pickerRows, ui.pickerPreview = nil, nil, nil, nil
			ui.pickerHeading, ui.pickerQuery, ui.pickerDetail, ui.pickerHints = nil, nil, nil, nil
		}
		ui.fit = protocol.PickerFit{}
	}
	f.showActMenu()
	if !keepHover {
		f.showHover()
	}
	f.showCompletion()
}

func (f *frontend) applyChromeTheme() {
	ui := &f.chromeView
	bg, fg := f.fixtureColor(themeModelineBG, 0x242424), f.fixtureColor(themeModelineFG, 0xe5e5e5)
	popBG, popFG := f.fixtureColor(themePopupBG, bg), f.fixtureColor(themePopupFG, fg)
	locations := [3]uint32{f.fixtureColor(byte(generated.ColorRoleFocus), fg), f.fixtureColor(byte(generated.ColorRoleFailure), fg), f.fixtureColor(byte(generated.ColorRoleWarning), fg)}
	question := f.fixtureColor(byte(generated.ColorRoleNeedsYou), fg)
	cursorColors := [2]uint32{f.fixtureColor(byte(generated.ColorRoleMinga), fg), f.fixtureColor(themeEditorBG, bg)}
	var treeColors [13]uint32
	for i := range treeColors {
		fallback := popFG
		if i == 0 || i == 2 || i == 5 {
			fallback = popBG
		}
		treeColors[i] = f.fixtureColor(byte(i+3), fallback)
	}
	if ui.css == nil {
		ui.css = gtk.NewCSSProvider()
		gtk.StyleContextAddProviderForDisplay(f.window.Widget.Display(), ui.css, 600)
	} else if ui.modelBG == bg && ui.modelFG == fg && ui.popupBG == popBG && ui.popupFG == popFG && ui.locationColors == locations && ui.treeColors == treeColors && ui.questionColor == question && ui.cursorColors == cursorColors {
		return
	}
	ui.modelBG, ui.modelFG, ui.popupBG, ui.popupFG = bg, fg, popBG, popFG
	ui.locationColors = locations
	ui.questionColor = question
	ui.treeColors = treeColors
	ui.cursorColors = cursorColors
	ui.css.LoadFromData(fmt.Sprintf(`.minga-modeline { background-color: #%06x; color: #%06x; box-shadow: inset 0 1px alpha(currentColor, 0.15); }
.minga-popover { background-color: #%06x; color: #%06x; }
.minga-card { border-radius: 8px; box-shadow: inset 0 0 0 1px alpha(currentColor, 0.18); }
.minga-card.minga-hover-focused { box-shadow: inset 0 0 0 2px #%06x; }
.minga-conversation-bar { box-shadow: inset 0 -1px alpha(currentColor, 0.15); }
.minga-modeline button, .minga-popover button { background: transparent; border: none; box-shadow: none; color: inherit; min-height: 0; min-width: 0; padding: 0 6px; border-radius: 6px; }
.minga-modeline button:hover, .minga-popover button:hover { background-color: alpha(currentColor, 0.10); }
.minga-modeline button:active, .minga-popover button:active, .minga-popover .selected { background-color: alpha(currentColor, 0.19); }
.minga-popover button.minga-choice { box-shadow: inset 0 0 0 1px alpha(currentColor, 0.23); padding: 0 10px; }
.minga-modeline button:focus-visible, .minga-popover button:focus-visible { box-shadow: inset 0 0 0 2px alpha(currentColor, 0.65); }
.minga-popover button.minga-hover-action { color: #%06x; }
.minga-popover button:disabled { opacity: 0.45; }
.minga-modeline .mode-pill { font-weight: bold; background-color: alpha(currentColor, 0.13); }
.minga-popover .heading { font-weight: bold; }
.minga-popover .muted { opacity: 0.72; }
.minga-popover .picker-status { background-color: alpha(currentColor, 0.12); border-radius: 4px; padding: 0 5px; }
.minga-popover .picker-preview { box-shadow: inset 0 0 0 1px alpha(currentColor, 0.15); }
.minga-picker-steps { background: transparent; color: inherit; }
.minga-picker-steps row { padding: 0; color: inherit; border-left: 3px solid transparent; }
.minga-picker-steps row:selected { color: inherit; background-color: alpha(currentColor, 0.19); border-left-color: #%06x; }
.minga-output button { min-height: 0; padding-top: 2px; padding-bottom: 2px; }
.minga-output-list { background: transparent; color: inherit; }
.minga-output-list row { padding: 0; }
.minga-output-list row.selected { color: inherit; }
.minga-question-card { border-radius: 8px; box-shadow: inset 0 0 0 1px #%06x; padding: 8px; }
.minga-question-card .question-prompt { font-size: 110%%; }
.minga-question-card button.question-option { padding: 3px 6px; }
.minga-question-card button.question-typed { border: 1px solid alpha(currentColor, 0.23); padding: 2px 4px; }
.minga-question-card box.selected { border-radius: 6px; }
.minga-locations { border-top: 1px solid alpha(currentColor, 0.35); }
.minga-locations.focused { border-top-color: #%06x; }
.minga-location-list { background: transparent; color: inherit; }
.minga-location-list row { padding: 0; color: inherit; border-left: 3px solid transparent; }
.minga-location-list row:selected { color: inherit; background-color: alpha(currentColor, 0.19); border-left-color: #%06x; }
.minga-location-list row:selected.error { border-left-color: #%06x; }
.minga-location-list row:selected.warning { border-left-color: #%06x; }
.minga-location-list row.error .location-mark { color: #%06x; }
.minga-location-list row.warning .location-mark { color: #%06x; }
.minga-location-list .location-path, .minga-location-list row.quickfix .location-mark { color: #%06x; }
.minga-location-list row:hover { background-color: alpha(currentColor, 0.10); }
.minga-location-list button.location-row-action { padding: 0; }
.minga-file-tree { background: #%06x; color: #%06x; }
.minga-file-tree-list { background: transparent; color: inherit; }
.minga-file-tree-list row { padding: 0; color: inherit; }
.minga-file-tree-list row:selected { background: #%06x; color: #%06x; }
.minga-file-tree-list .directory { color: #%06x; }
.minga-file-tree-list .active-file { color: #%06x; font-weight: bold; }
.minga-file-tree-list row:selected button, .minga-file-tree-list row:selected .directory { color: inherit; }
.minga-file-tree-header { background: #%06x; color: #%06x; border-bottom: 1px solid #%06x; }
.minga-file-tree-list .tree-modified { color: #%06x; }
.minga-file-tree-list .tree-staged, .minga-file-tree .git-done { color: #%06x; }
.minga-file-tree-list .tree-untracked { color: #%06x; }
.minga-file-tree-list .tree-guides { color: #%06x; font-family: monospace; }
.minga-file-tree-list button { padding: 2px 4px; border-radius: 4px; }
.minga-file-tree-list entry { min-height: 0; padding: 2px 4px; }
button.minga-cursor-chip { background: #%06x; color: #%06x; min-height: 0; min-width: 0; border: none; box-shadow: none; border-radius: 4px; padding: 0 6px; font-size: 11px; }`, bg, fg, popBG, popFG, locations[0], locations[0], locations[0], question,
		locations[0], locations[0], locations[1], locations[2], locations[1], locations[2], locations[0],
		treeColors[0], treeColors[1], treeColors[2], treeColors[11], treeColors[3], treeColors[4],
		treeColors[5], treeColors[6], treeColors[7], treeColors[8], treeColors[9], treeColors[10], treeColors[12], cursorColors[0], cursorColors[1]))
}

type sizedWidget interface {
	gtk.Widgetter
	SetSizeRequest(width, height int)
	SetOverflow(gtk.Overflow)
}

func (f *frontend) place(widget sizedWidget, x, y, width, height int) {
	widget.SetSizeRequest(max(width, 1), max(height, 1))
	widget.SetOverflow(gtk.OverflowHidden)
	f.overlays.Put(widget, float64(x), float64(y))
	f.chromeView.widgets = append(f.chromeView.widgets, widget)
}

func label(text string) *gtk.Label {
	l := gtk.NewLabel(text)
	l.SetXAlign(0)
	l.SetSingleLineMode(true)
	l.SetEllipsize(pango.EllipsizeEnd)
	return l
}

func actionButton(text, hint string, action func()) *gtk.Button {
	button := gtk.NewButtonWithLabel(text)
	button.SetFocusOnClick(false)
	if hint != "" {
		button.SetTooltipText(hint)
	}
	button.ConnectClicked(action)
	return button
}

func controlText(parts ...string) string {
	var text strings.Builder
	for _, part := range parts {
		if part == "" {
			continue
		}
		if text.Len() != 0 {
			text.WriteString(" · ")
		}
		text.WriteString(part)
	}
	return text.String()
}

func inset(box *gtk.Box) {
	box.SetMarginStart(chromeInset)
	box.SetMarginEnd(chromeInset)
}

func (f *frontend) showMinibuffer(mini protocol.Minibuffer) {
	if mini.Mode == reviewConfirmationMode {
		f.showReviewConfirmation(mini)
		return
	}
	if newTaskPrompt(mini) {
		f.showNewTask(mini)
		return
	}
	bar := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
	bar.AddCSSClass("minga-popover")
	f.appendMiniInput(bar, mini)
	if mini.Context != "" {
		bar.Append(label(mini.Context))
	}
	y := max(0, f.height-minibufferHeight)
	f.place(bar, 0, y, f.width, minibufferHeight)
	if len(mini.Items) == 0 {
		return
	}
	if mini.Mode >= 5 && mini.CursorPos == 0xffff {
		for _, item := range mini.Items {
			bar.Append(actionButton(item.Label, item.Annotation, func() { f.activateMiniItem(mini.Generation, item.ID) }))
		}
		return
	}
	list := gtk.NewBox(gtk.OrientationVertical, 0)
	list.AddCSSClass("minga-popover")
	fit := min(len(mini.Items), max(1, y/(3*listingRowHeight)))
	start := minibufferStart(len(mini.Items), int(mini.SelectedIndex), fit)
	for offset, item := range mini.Items[start : start+fit] {
		button := actionButton(controlText(item.Label, item.Description), item.Annotation, func() { f.activateMiniItem(mini.Generation, item.ID) })
		button.SetSizeRequest(-1, listingRowHeight)
		if start+offset == int(mini.SelectedIndex) {
			button.AddCSSClass("selected")
		}
		list.Append(button)
	}
	f.place(list, 0, max(0, y-fit*listingRowHeight), min(520, f.width), fit*listingRowHeight)
}

// appendMiniInput draws the committed question and input with its one caret, then the live preedit.
func (f *frontend) appendMiniInput(bar *gtk.Box, mini protocol.Minibuffer) *gtk.Label {
	text := label(mini.Prompt + mini.Input)
	if mini.CursorPos != 0xffff {
		runes := []rune(mini.Input)
		cursor := min(int(mini.CursorPos), len(runes))
		text.SetMarkup(markup(mini.Prompt+string(runes[:cursor])) + "<u>│</u>" + markup(string(runes[cursor:])))
	}
	text.SetHExpand(true)
	text.SetMarginStart(chromeInset)
	bar.Append(text)
	if f.owner().Responder != pickerQueryResponder {
		f.chromeView.preedit = label(f.input.preedit)
		bar.Append(f.chromeView.preedit)
	}
	return text
}

// newTaskPrompt recognizes the New task offer by its exact first action.
func newTaskPrompt(mini protocol.Minibuffer) bool {
	return mini.Visible && mini.Mode == 10 && len(mini.Items) > 0 && mini.Items[0].ID == "Start"
}

// newTaskControlOrder is the board's reading order for the New task controls.
var newTaskControlOrder = []string{"Context", "Start", "Cancel"}

// showNewTask puts the goal first, then the attached context and its controls on the row below.
func (f *frontend) showNewTask(mini protocol.Minibuffer) {
	panel := gtk.NewBox(gtk.OrientationVertical, 0)
	panel.AddCSSClass("minga-popover")
	goal := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
	goal.SetSizeRequest(-1, minibufferHeight)
	goal.SetMarginEnd(chromeInset)
	field := f.appendMiniInput(goal, mini)
	nativeAccessibleName(field, mini.Prompt+mini.Input)
	panel.Append(goal)
	controls := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
	controls.SetSizeRequest(-1, minibufferHeight)
	inset(controls)
	context := label(mini.Context)
	context.SetHExpand(true)
	context.AddCSSClass("muted")
	context.SetTooltipText(mini.Context)
	nativeAccessibleName(context, "Attached context: "+mini.Context)
	controls.Append(context)
	for _, id := range newTaskControlOrder {
		for _, item := range mini.Items {
			if item.ID != id {
				continue
			}
			// Key first, as the board writes it: "↩ Start", "esc Cancel".
			button := actionButton(strings.TrimSpace(item.Annotation+" "+item.Label), item.Description, func() { f.activateMiniItem(mini.Generation, item.ID) })
			button.AddCSSClass("minga-choice")
			controls.Append(button)
		}
	}
	panel.Append(controls)
	f.chromeView.newTask = panel
	f.place(panel, 0, max(0, f.height-newTaskHeight), f.width, newTaskHeight)
}

func minibufferStart(count, selected, fit int) int {
	if fit <= 0 || selected < 0 || selected >= count {
		return 0
	}
	return min(max(0, selected-fit+1), max(0, count-fit))
}

func (f *frontend) activateMiniItem(generation uint32, id string) {
	current := f.scene.chrome[generated.OPGuiMinibuffer].Mini
	if current.Visible && current.Generation == generation {
		if current.Mode == reviewConfirmationMode {
			view := f.chromeView.confirmation
			if view == nil || view.generation != generation {
				return
			}
			question, choice := view.visibility(id)
			if packet := reviewConfirmationPacket(current, generation, id, question, choice); packet != nil {
				f.send(packet)
			}
			return
		}
		f.send(protocol.EncodeGUISemanticItemActivate(4, 1, generation, []byte(id)))
	}
}

func (f *frontend) showWhichKey(which protocol.WhichKey) {
	body := gtk.NewBox(gtk.OrientationVertical, chromeGap)
	f.chromeView.whichKey = body
	f.chromeView.whichKeyFooter = f.nativeFooterHeight()
	body.AddCSSClass("minga-popover")
	body.AddCSSClass("minga-card")
	live := func() bool {
		return f.chromeView.whichKey == body &&
			reflect.DeepEqual(f.scene.chrome[generated.OPGuiWhichKey].Which, which)
	}
	crumbs := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
	for i, crumb := range which.Breadcrumb {
		if i > 0 {
			crumbs.Append(label("›"))
		}
		text := strings.TrimSpace(crumb.Key + " " + crumb.Label)
		if crumb.Path == which.Path {
			crumbs.Append(label(text))
			continue
		}
		crumbs.Append(actionButton(text, "Back to "+text, func() {
			if live() {
				f.send(protocol.EncodeGUIWhichKeyBack(crumb.Path))
			}
		}))
	}
	if which.Count != "" {
		crumbs.Append(label(which.Count))
	}
	body.Append(crumbs)

	// Keep the breadcrumb and the closing keys fixed above/below a bounded
	// native scroll area. Every committed entry belongs to a column, even
	// when the next section needs a further band.
	scroll := gtk.NewScrolledWindow()
	scroll.SetPolicy(gtk.PolicyNever, gtk.PolicyAutomatic)
	scroll.SetOverlayScrolling(false)
	scroll.SetVExpand(true)
	content := gtk.NewBox(gtk.OrientationVertical, chromeGap)
	scroll.SetChild(content)
	body.Append(scroll)
	columnsFitting := max(1, min(f.width/250, 4))
	var band *gtk.Box
	var buttons []*gtk.Button
	columnCount, bandRows, totalRows := 0, 0, 0
	for _, section := range whichKeySections(which.Entries) {
		keyWidth := 0
		for _, entry := range section {
			width, _ := body.CreatePangoLayout(entry.Key).PixelSize()
			keyWidth = max(keyWidth, width)
		}
		tabs := pango.NewTabArray(1, true)
		tabs.SetTab(0, pango.TabLeft, keyWidth+chromeGap)
		for start := 0; start < len(section); start += 12 {
			chunk := section[start:min(start+12, len(section))]
			if columnCount%columnsFitting == 0 {
				totalRows += bandRows
				bandRows = 0
				band = gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
				band.SetHomogeneous(true)
				content.Append(band)
			}
			columnCount++
			column := gtk.NewBox(gtk.OrientationVertical, 0)
			column.SetHExpand(true)
			band.Append(column)
			rows := len(chunk)
			if chunk[0].Section != "" {
				heading := label(chunk[0].Section)
				heading.AddCSSClass("heading")
				column.Append(heading)
				rows++
			}
			bandRows = max(bandRows, rows)
			for _, entry := range chunk {
				text := strings.TrimSpace(entry.Key + " " + entry.Label + " " + entry.Count)
				button := actionButton(text, text, func() {
					if live() {
						f.send(protocol.EncodeGUIWhichKeyPress(which.Path, entry.Codepoint, entry.Modifiers))
					}
				})
				// A native labeled button exposes one accessible action. Tab
				// stops keep its keys in a fixed column without replacing
				// the label child (which GTK uses for accessibility).
				words := button.Child().(*gtk.Label)
				words.SetText(entry.Key + "\t" + strings.TrimSpace(entry.Label+" "+entry.Count))
				words.SetTabs(tabs)
				words.SetXAlign(0)
				words.SetWrap(true)
				words.SetWrapMode(pango.WrapWordChar)
				words.SetHExpand(true)
				button.SetSizeRequest(-1, listingRowHeight)
				column.Append(button)
				buttons = append(buttons, button)
			}
		}
	}
	totalRows += bandRows
	hints := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
	hints.SetHAlign(gtk.AlignEnd)
	for _, hint := range which.Hints {
		hints.Append(label(hint.Key + " " + hint.Label))
	}
	body.Append(hints)
	height := min((totalRows+2)*listingRowHeight+2*chromeGap, max(3*listingRowHeight, (f.height-f.nativeFooterHeight())*2/3))
	f.place(body, 0, max(0, f.height-f.nativeFooterHeight()-height), f.width, height)
	// GTK establishes its default accessible names when the children are
	// rooted. Publish the authored row names on the mounted buttons.
	for _, button := range buttons {
		nativeAccessibleName(button.Child(), button.TooltipText())
		nativeAccessibleName(button, button.TooltipText())
	}
}

// Section order comes from the committed offer, not a frontend key table.
func whichKeySections(entries []generated.WhichKeyEntry) [][]generated.WhichKeyEntry {
	var sections [][]generated.WhichKeyEntry
	for start := 0; start < len(entries); {
		end := start + 1
		for end < len(entries) && entries[end].Section == entries[start].Section {
			end++
		}
		sections = append(sections, entries[start:end])
		start = end
	}
	return sections
}

// Fold narrow updates into the current full payload in wire order. A later full
// payload installs its own Selected index, even for the same activation generation.
func applyPickerSelection(chrome map[byte]protocol.ChromePayload, selection protocol.PickerSelection) {
	payload := chrome[generated.OPGuiPicker]
	picker := &payload.Picker
	if !picker.Visible || picker.Generation != selection.Generation || selection.SelectedID == 0 {
		return
	}
	for index, item := range picker.Items {
		if item.ActivationID == selection.SelectedID {
			picker.Selected = uint16(index)
			chrome[generated.OPGuiPicker] = payload
			return
		}
	}
}

func (f *frontend) mountPicker() {
	ui := &f.chromeView
	ui.pickerRoot = gtk.NewFixed()
	ui.pickerRoot.SetOverflow(gtk.OverflowHidden)
	ui.pickerBackdrop = gtk.NewDrawingArea()
	// This transparent layer is still a pointer target, including over the
	// native footer. Only the panel above it can activate a result.
	outside := gtk.NewGestureClick()
	root := ui.pickerRoot
	outside.SetButton(1)
	outside.ConnectPressed(func(_ int, _, _ float64) {
		if ui.pickerRoot == root {
			f.pressPickerBackdrop(ui.pickerGeneration)
		}
	})
	ui.pickerBackdrop.AddController(outside)
	ui.pickerRoot.Put(ui.pickerBackdrop, 0, 0)
	ui.pickerPanel = gtk.NewBox(gtk.OrientationVertical, 0)
	ui.pickerPanel.AddCSSClass("minga-popover")
	ui.pickerPanel.AddCSSClass("minga-card")
	ui.pickerPanel.SetOverflow(gtk.OverflowHidden)
	ui.pickerHeading, ui.pickerQuery, ui.pickerDetail = label(""), label(""), label("")
	ui.pickerHeading.AddCSSClass("heading")
	// Query and IM preedit are presentation only. Edits go to the BEAM.
	ui.pickerQuery.SetFocusable(true)
	ui.pickerQuery.SetEllipsize(pango.EllipsizeStart)
	ui.pickerDetail.SetSingleLineMode(false)
	ui.pickerDetail.SetWrap(true)
	ui.pickerDetail.SetWrapMode(pango.WrapWordChar)
	ui.pickerDetail.SetEllipsize(pango.EllipsizeNone)
	ui.pickerDetail.SetMaxWidthChars(72)
	for _, line := range []*gtk.Label{ui.pickerHeading, ui.pickerQuery, ui.pickerDetail} {
		line.SetMarginStart(chromeInset)
		line.SetMarginEnd(chromeInset)
		ui.pickerPanel.Append(line)
	}
	ui.pickerBody = gtk.NewBox(gtk.OrientationHorizontal, 0)
	ui.pickerRows = gtk.NewBox(gtk.OrientationVertical, 0)
	ui.pickerRows.SetHExpand(true)
	ui.pickerPreview = gtk.NewBox(gtk.OrientationVertical, 0)
	ui.pickerPreview.AddCSSClass("picker-preview")
	ui.pickerPreview.SetOverflow(gtk.OverflowHidden)
	ui.pickerBody.Append(ui.pickerRows)
	ui.pickerBody.Append(ui.pickerPreview)
	ui.pickerPanel.Append(ui.pickerBody)
	ui.pickerHints = label("")
	ui.pickerHints.AddCSSClass("muted")
	ui.pickerHints.SetXAlign(1)
	ui.pickerHints.SetMarginStart(chromeInset)
	ui.pickerHints.SetMarginEnd(chromeInset)
	ui.pickerPanel.Append(ui.pickerHints)
	wheel := gtk.NewEventControllerScroll(gtk.EventControllerScrollBothAxes | gtk.EventControllerScrollDiscrete)
	wheel.ConnectScroll(func(_, dy float64) bool {
		f.scrollPicker(int(dy), wireModifiers(wheel.CurrentEventState()))
		return true
	})
	ui.pickerRoot.AddController(wheel)
	ui.pickerRoot.Put(ui.pickerPanel, 0, 0)
	f.putModal(ui.pickerRoot)
}

func (f *frontend) raisePicker() {
	if root := f.chromeView.pickerRoot; root != nil {
		if last := f.modalLayer.LastChild(); last != nil && glib.InternObject(last).Native() != glib.InternObject(root).Native() {
			root.InsertAfter(f.modalLayer, last)
		}
	}
}

func (f *frontend) pickerOwnsPointer() bool {
	owner := f.owner()
	picker := f.scene.chrome[generated.OPGuiPicker].Picker
	return picker.Visible && owner.Surface == pickerFocusSurface && owner.Generation == picker.Generation
}

// Completion's native card may not cover exactly the same cells as its wire
// rectangle. An outside hit must address the committed backdrop, never a row.
func pickerBackdropPoint(backdrop, picker protocol.Rect) (row, col int16, ok bool) {
	if backdrop.Width == 0 || backdrop.Height == 0 {
		return 0, 0, false
	}
	top, left := int(backdrop.Row), int(backdrop.Col)
	bottom, right := min(top+int(backdrop.Height)-1, 32767), min(left+int(backdrop.Width)-1, 32767)
	for _, r := range [...]int{top, bottom} {
		for _, c := range [...]int{left, right} {
			if r > bottom || c > right {
				continue
			}
			if r < int(picker.Row) || r >= int(picker.Row)+int(picker.Height) ||
				c < int(picker.Col) || c >= int(picker.Col)+int(picker.Width) {
				return int16(r), int16(c), true
			}
		}
	}
	return 0, 0, false
}

func (f *frontend) pressPickerBackdrop(generation uint32) {
	if generation != 0 && f.pickerOwnsPointer() && generation == f.scene.chrome[generated.OPGuiPicker].Picker.Generation {
		// A docked switcher need not have a wire backdrop rectangle. The
		// visible window scrim already proves this was an outside press.
		f.send(protocol.EncodeGUISemanticItemActivate(2, 3, generation, nil))
	}
}

func (f *frontend) scrollPicker(steps int, mods byte) {
	rect, placed := f.placement(pickerSurfaceID)
	if !placed || !f.pickerOwnsPointer() {
		return
	}
	// Both the wire picker rectangle and its backdrop route wheel presses to the picker.
	button := byte(0x41)
	if steps < 0 {
		button, steps = 0x40, -steps
	}
	for range steps {
		if !f.send(protocol.EncodeMouseEvent(int16(rect.Row), int16(rect.Col), button, mods, protocol.MousePress, 1)) {
			break
		}
	}
}

func (f *frontend) updatePickerQuery() {
	if query := f.chromeView.pickerQuery; query != nil {
		picker := f.scene.chrome[generated.OPGuiPicker].Picker
		text := picker.ModePrefix + picker.Query
		if owner := f.owner(); owner.Responder == pickerQueryResponder && f.input.owner == owner {
			text += f.input.preedit
		}
		query.SetLabel(text)
	}
}

func (f *frontend) showPicker(picker protocol.Picker) {
	ui := &f.chromeView
	if ui.pickerPanel == nil {
		f.mountPicker()
	}
	ui.pickerGeneration = picker.Generation
	// Keep the query and its IM context mounted while raising the entire
	// modal (not just its card) above newly published underlying controls.
	f.raisePicker()
	w, h := f.modalSize()
	ui.pickerRoot.SetSizeRequest(w, h)
	ui.pickerBackdrop.SetSizeRequest(w, h)
	// The switcher is a docked drawer, not a floating card.
	if picker.Presentation == protocol.PickerSwitcher {
		ui.pickerPanel.RemoveCSSClass("minga-card")
	} else {
		ui.pickerPanel.AddCSSClass("minga-card")
	}
	ui.pickerHeading.SetLabel(picker.Title)
	ui.pickerHeading.SetVisible(true)
	f.updatePickerQuery()
	ui.pickerQuery.SetVisible(!picker.ListKeys)
	detail := picker.LoadError
	if picker.Empty != nil {
		detail = picker.Empty.Title
		if picker.Empty.Why != "" {
			detail += "\n" + picker.Empty.Why
		}
	}
	ui.pickerDetail.SetLabel(detail)
	ui.pickerDetail.SetVisible(detail != "")
	var hints []string
	if picker.ListKeys || picker.Empty != nil {
		for _, hint := range picker.Hints {
			hints = append(hints, hint.Keys+" "+hint.Word)
		}
	}
	ui.pickerHints.SetLabel(controlText(hints...))
	ui.pickerHints.SetVisible(len(hints) != 0)
	width := min(680, w)
	if picker.Presentation == protocol.PickerSwitcher {
		width = f.width
	}
	contentWidth := max(width-2*chromeInset, 1)
	_, headingHeight, _, _ := ui.pickerHeading.Measure(gtk.OrientationVertical, contentWidth)
	_, queryHeight, _, _ := ui.pickerQuery.Measure(gtk.OrientationVertical, contentWidth)
	_, detailHeight, _, _ := ui.pickerDetail.Measure(gtk.OrientationVertical, contentWidth)
	_, hintsHeight, _, _ := ui.pickerHints.Measure(gtk.OrientationVertical, contentWidth)
	rowHeight := max(listingRowHeight, headingHeight, queryHeight)
	topHeight := headingHeight + queryHeight + detailHeight + hintsHeight
	bottom := max(0, f.height-f.nativeFooterHeight())
	available := h
	if picker.Presentation == protocol.PickerSwitcher {
		available = f.switcherHeight()
	}
	// On short windows make room for a result before optional header lines.
	if len(picker.Items) != 0 && available < topHeight+rowHeight {
		ui.pickerDetail.SetVisible(false)
		topHeight -= detailHeight
		if available < topHeight+rowHeight {
			ui.pickerHeading.SetVisible(false)
			topHeight -= headingHeight
		}
	}
	budget := min(maxPickerRows, max(0, available-topHeight)/rowHeight)
	preview := f.scene.chrome[generated.OPGuiPickerPreview].Preview
	budget, previewRows, split := pickerPreviewFit(picker, preview, width, budget)
	selected := min(int(picker.Selected), len(picker.Items)-1)
	start, end, rows, headers := pickerWindow(picker.Items, selected, budget)
	generation, revision := picker.Generation, picker.ListRevision
	for child := ui.pickerRows.FirstChild(); child != nil; child = ui.pickerRows.FirstChild() {
		ui.pickerRows.Remove(child)
	}
	var steps *gtk.ListBox
	if picker.Empty != nil {
		steps = gtk.NewListBox()
		steps.AddCSSClass("minga-picker-steps")
		steps.SetSelectionMode(gtk.SelectionSingle)
		steps.SetFocusOnClick(false)
		nativeAccessibleName(steps, picker.Title+" choices")
		ui.pickerRows.Append(steps)
	}
	for index := start; index < end; index++ {
		item := picker.Items[index]
		id := item.ActivationID
		var header *gtk.Box
		if headers {
			group, subgroup := pickerHeaders(picker.Items, index, start)
			parent := ui.pickerRows
			if steps != nil && (group != "" || subgroup != "") {
				header = gtk.NewBox(gtk.OrientationVertical, 0)
				parent = header
			}
			appendPickerHeader(parent, group, "heading", rowHeight, chromeInset)
			appendPickerHeader(parent, subgroup, "muted", rowHeight, chromeInset*2)
		}
		button := gtk.NewButton()
		button.SetChild(f.pickerItemLabels(item, picker.Empty != nil))
		button.SetFocusOnClick(false)
		button.SetTooltipText(item.Annotation)
		button.ConnectClicked(func() { f.activatePickerItem(generation, revision, id) })
		button.SetSizeRequest(-1, rowHeight)
		if steps != nil {
			name := controlText(item.Label, item.Description, item.Annotation)
			nativeAccessibleName(button, name)
			entry := gtk.NewListBoxRow()
			entry.SetActivatable(false)
			entry.SetFocusable(false)
			entry.SetFocusOnClick(false)
			entry.SetChild(button)
			nativeAccessibleName(entry, name)
			steps.Append(entry)
			if header != nil {
				entry.SetHeader(header)
			}
			if index == selected {
				steps.SelectRow(entry)
			}
			continue
		}
		if index == selected {
			button.AddCSSClass("selected")
		}
		ui.pickerRows.Append(button)
	}
	f.showPickerPreview(preview, previewRows, split, width, rowHeight)
	bodyRows := rows + previewRows
	if split {
		bodyRows = max(rows, previewRows)
	}
	height := topHeight + bodyRows*rowHeight
	x, y := centeredModalPosition(w, h, width, height)
	if picker.Presentation == protocol.PickerSwitcher {
		width, height = f.width, available
		x, y = f.editorToWindow(0, bottom)
	}
	ui.pickerPanel.SetSizeRequest(max(width, 1), max(height, 1))
	ui.pickerRoot.Move(ui.pickerPanel, float64(x), float64(y))
	fit := protocol.PickerFit{Generation: generation, Rows: uint16(end - start)}
	if fit.Rows != 0 && fit.Generation != 0 && fit != ui.fit && f.send(protocol.EncodeGUIPickerFit(fit)) {
		ui.fit = fit
	}
}

func (f *frontend) activatePickerItem(generation, revision, id uint32) {
	now := f.scene.chrome[generated.OPGuiPicker].Picker
	if f.pickerOwnsPointer() && now.Generation == generation && now.ListRevision == revision {
		f.send(protocol.EncodeGUISemanticItemActivate(2, 1, generation, pickerID(id)))
	}
}

func (f *frontend) pickerItemLabels(item protocol.PickerItem, nextStep bool) *gtk.Box {
	row := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
	name := label(item.Label)
	if item.Active {
		name.SetLabel("✓ " + item.Label)
	}
	name.SetMaxWidthChars(24)
	name.SetHExpand(item.Description == "")
	row.Append(name)
	if item.Description != "" {
		desc := label(item.Description)
		desc.AddCSSClass("muted")
		desc.SetMaxWidthChars(36)
		desc.SetHExpand(true)
		if !item.HasStatus() {
			// A file's parent directory at the end matters more than its prefix.
			desc.SetEllipsize(pango.EllipsizeStart)
		}
		row.Append(desc)
	}
	if item.Annotation != "" {
		annotation := label(item.Annotation)
		annotation.SetXAlign(1)
		annotation.SetMaxWidthChars(16)
		if nextStep {
			annotation.SetEllipsize(pango.EllipsizeNone)
		}
		annotation.AddCSSClass("muted")
		row.Append(annotation)
	}
	if item.HasStatus() {
		chip := label(item.Status)
		chip.AddCSSClass("picker-status")
		// The wire bounds this text. Give its complete value priority over
		// the ellipsizable name, description and annotation.
		chip.SetEllipsize(pango.EllipsizeNone)
		chip.SetMarkup(fmt.Sprintf("<span foreground=\"#%06x\">%s</span>", f.pickerStatusColor(item.StatusTone), markup(item.Status)))
		row.Append(chip)
	}
	return row
}

func (f *frontend) pickerStatusColor(tone generated.PickerStatusTone) uint32 {
	role := generated.ColorRoleTextMuted
	switch tone {
	case generated.PickerStatusToneReady:
		role = generated.ColorRoleDone
	case generated.PickerStatusToneWarn:
		role = generated.ColorRoleWarning
	case generated.PickerStatusToneError:
		role = generated.ColorRoleFailure
	case generated.PickerStatusToneChecking:
		role = generated.ColorRoleWaiting
	}
	return f.fixtureColor(byte(role), f.chromeView.popupFG)
}

// Preview and section headings take presentation slots, not result indexes.
// Only wide cards can show both columns without squeezing the status chip.
// On a narrow card use spare vertical slots while retaining selected results.
func pickerPreviewFit(picker protocol.Picker, preview protocol.PickerPreview, width, budget int) (results, lines int, split bool) {
	if picker.Presentation == protocol.PickerSwitcher || !picker.HasPreview || !preview.Visible || len(preview.Lines) == 0 || budget == 0 {
		return budget, 0, false
	}
	if width >= 560 {
		return budget, min(len(preview.Lines), budget), true
	}
	lines = min(len(preview.Lines), budget/2)
	return budget - lines, lines, false
}

func (f *frontend) showPickerPreview(preview protocol.PickerPreview, lines int, split bool, width, pitch int) {
	ui := &f.chromeView
	for child := ui.pickerPreview.FirstChild(); child != nil; child = ui.pickerPreview.FirstChild() {
		ui.pickerPreview.Remove(child)
	}
	ui.pickerPreview.SetVisible(lines != 0)
	ui.pickerRows.SetSizeRequest(-1, -1)
	ui.pickerPreview.SetSizeRequest(-1, -1)
	ui.pickerBody.SetOrientation(gtk.OrientationVertical)
	if split {
		ui.pickerBody.SetOrientation(gtk.OrientationHorizontal)
		ui.pickerPreview.SetSizeRequest(width/2, -1)
		ui.pickerRows.SetSizeRequest(width-width/2, -1)
	}
	for _, line := range preview.Lines[:lines] {
		text := label("")
		text.SetMarkup(pickerPreviewMarkup(line))
		text.SetMarginStart(chromeInset)
		text.SetMarginEnd(chromeInset)
		text.SetSizeRequest(-1, pitch)
		ui.pickerPreview.Append(text)
	}
}

func pickerPreviewMarkup(line protocol.PreviewLine) string {
	var text strings.Builder
	text.WriteString("<span font_family=\"monospace\">")
	for _, segment := range line.Segments {
		if segment.FG != 0 {
			fmt.Fprintf(&text, "<span foreground=\"#%06x\">", segment.FG)
		}
		if segment.Bold {
			text.WriteString("<b>")
		}
		text.WriteString(markup(segment.Text))
		if segment.Bold {
			text.WriteString("</b>")
		}
		if segment.FG != 0 {
			text.WriteString("</span>")
		}
	}
	text.WriteString("</span>")
	return text.String()
}

func appendPickerHeader(parent *gtk.Box, text, class string, height, inset int) {
	if text == "" {
		return
	}
	line := label(text)
	line.AddCSSClass(class)
	line.SetMarginStart(inset)
	line.SetSizeRequest(-1, height)
	parent.Append(line)
}

func pickerHeaders(items []protocol.PickerItem, index, start int) (group, subgroup string) {
	item := items[index]
	if index == start || item.Group != items[index-1].Group {
		return item.Group, item.Subgroup
	}
	if item.Subgroup != items[index-1].Subgroup {
		return "", item.Subgroup
	}
	return "", ""
}

// Count presentation slots, not model indexes. Headers are display-only and
// repeat when the first visible result begins partway through a group.
func pickerWindow(items []protocol.PickerItem, selected, budget int) (start, end, rows int, headers bool) {
	if len(items) == 0 || budget == 0 {
		return 0, 0, 0, false
	}
	headerRows := func(index, start int) (n int) {
		group, subgroup := pickerHeaders(items, index, start)
		if group != "" {
			n++
		}
		if subgroup != "" {
			n++
		}
		return n
	}
	start, end = selected, selected+1
	rows = 1 + headerRows(selected, selected)
	if rows > budget {
		// The selected item is more important than its headings.
		return max(0, end-budget), end, min(end, budget), false
	}
	for start > 0 {
		// Going back one result replaces the current first result's headings.
		need := 1 + headerRows(start-1, start-1) + headerRows(start, start-1) - headerRows(start, start)
		if rows+need > budget {
			break
		}
		start--
		rows += need
	}
	for end < len(items) {
		need := 1 + headerRows(end, start)
		if rows+need > budget {
			break
		}
		end++
		rows += need
	}
	return start, end, rows, true
}

func (f *frontend) showHome(home protocol.EmptyState) {
	panel := gtk.NewBox(gtk.OrientationVertical, chromeGap)
	panel.AddCSSClass("minga-popover")
	inset(panel)
	title := label(controlText(home.Title, home.Path))
	title.AddCSSClass("heading")
	title.SetTooltipText(home.Path)
	panel.Append(title)
	for _, text := range []string{home.Status, home.Note} {
		if text != "" {
			line := label(text)
			line.SetTooltipText(text)
			panel.Append(line)
		}
	}
	var selectedRow *gtk.ListBoxRow
	for _, section := range home.Sections {
		heading := label(section.Title)
		heading.AddCSSClass("muted")
		panel.Append(heading)
		if len(section.Items) == 0 && section.Empty != "" {
			panel.Append(label(section.Empty))
			continue
		}
		list := gtk.NewListBox()
		list.AddCSSClass("minga-output-list")
		list.SetFocusable(false)
		list.SetSelectionMode(gtk.SelectionSingle)
		var selected *gtk.ListBoxRow
		for _, item := range section.Items {
			text := homeItemText(item)
			button := actionButton(text, text, func() {
				if f.scene.chrome[generated.OPGuiEmptyState].EmptyState.Visible {
					f.send(protocol.EncodeGUIEmptyStateActivate(item.ID))
				}
			})
			button.SetFocusable(false)
			button.SetHExpand(true)
			if rowLabel, ok := button.Child().(*gtk.Label); ok {
				rowLabel.SetXAlign(0)
				rowLabel.SetSingleLineMode(true)
				rowLabel.SetEllipsize(pango.EllipsizeEnd)
			}
			row := gtk.NewListBoxRow()
			row.SetFocusable(false)
			row.SetSelectable(item.ID == home.FocusedID)
			row.SetActivatable(false)
			row.SetChild(button)
			row.SetSizeRequest(-1, listingRowHeight)
			nativeAccessibleName(row, text)
			list.Append(row)
			if item.ID == home.FocusedID {
				selected = row
				row.AddCSSClass("selected")
			}
		}
		if selected != nil {
			list.SelectRow(selected)
			selectedRow = selected
		}
		panel.Append(list)
	}
	scroll := gtk.NewScrolledWindow()
	scroll.SetPolicy(gtk.PolicyNever, gtk.PolicyAutomatic)
	scroll.SetChild(panel)
	f.place(scroll, 0, 0, f.width, f.height-f.nativeFooterHeight())
	if selectedRow != nil {
		// The adjustment and row bounds only become meaningful after allocation.
		scroll.AddTickCallback(func(_ gtk.Widgetter, _ gdk.FrameClocker) bool {
			adj := scroll.VAdjustment()
			bounds, ok := selectedRow.ComputeBounds(panel)
			if !ok || adj.PageSize() <= 0 || bounds.Height() <= 0 {
				return true
			}
			top, bottom := float64(bounds.Y()), float64(bounds.Y()+bounds.Height())
			adj.SetValue(max(min(adj.Value(), top), bottom-adj.PageSize()))
			return false
		})
	}
}

func homeItemText(item protocol.EmptyStateItem) string {
	key := controlText(item.JumpKey, item.Chord)
	for _, state := range generated.SpineStates {
		if state.Token().ID == item.State {
			key = state.Token().Glyph
			break
		}
	}
	return controlText(key, strings.TrimSpace(item.Icon), item.Label, item.Detail, item.Meta)
}

func (f *frontend) placement(id uint16) (protocol.Rect, bool) {
	for _, item := range f.scene.chrome[generated.OPGuiSurfaceLayout].Placements {
		if item.SurfaceID == id {
			return item.Rect, true
		}
	}
	return protocol.Rect{}, false
}
