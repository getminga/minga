package main

import (
	"reflect"
	"runtime"

	"github.com/diamondburned/gotk4/pkg/cairo"
	coreglib "github.com/diamondburned/gotk4/pkg/core/glib"
	"github.com/diamondburned/gotk4/pkg/gdk/v4"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/diamondburned/gotk4/pkg/pango"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

const (
	actMenuSurface = 16
	actMenuCaret   = 0xfffe
	actMenuCenter  = 0xffff
	actMenuFilter  = 0xffff
	actMenuWidth   = 420
)

// The target belongs to the menu that was painted. A bound decision also
// needs a complete request title; a clipped title can still filter or close.
type actMenuTarget struct {
	offer             uint64
	selected          uint16
	bound, visible    bool
	selectedReviewYes bool
}

func (t actMenuTarget) action(id uint16) []byte {
	if t.bound {
		return protocol.EncodeGUIBoundActMenuAction(t.offer, id, t.visible)
	}
	return protocol.EncodeGUIActMenuAction(t.offer, id)
}

func (t actMenuTarget) key(r rune, mods byte, repeated bool) []byte {
	if t.offer == 0 {
		return nil
	}
	if r == 13 && mods == 0 {
		if repeated || t.selected == 0 || t.selectedReviewYes {
			return nil
		}
		// An offer survives selection changes. Return chooses the action
		// ID in the last paint, not the BEAM's possibly newer selection.
		return t.action(t.selected)
	}
	return protocol.EncodeGUIActMenuKey(t.offer, uint32(r), mods, t.visible && !repeated)
}

func (t actMenuTarget) text(text string) []byte {
	if t.offer == 0 || text == "" {
		return nil
	}
	return protocol.EncodeGUIActMenuFilterText(t.offer, text)
}

func (f *frontend) actMenuAcceptsText() bool {
	return f.owner().Surface == actMenuSurface && f.scene.chrome[generated.OPGuiActMenu].ActMenu.Visible != 0
}

func (f *frontend) actMenuPresentation() actMenuTarget {
	menu := f.scene.chrome[generated.OPGuiActMenu].ActMenu
	if f.owner().Surface != actMenuSurface || menu.Visible == 0 {
		return actMenuTarget{}
	}
	if ui := f.chromeView.actMenu; ui != nil && ui.painted.offer == menu.OfferID {
		return ui.painted
	}
	// During a transition, consume menu input without borrowing the next offer.
	return actMenuTarget{bound: menu.BoundKeys != 0}
}

func (f *frontend) actMenuTextTarget() actMenuTarget {
	target := f.actMenuPresentation()
	if !target.bound {
		return actMenuTarget{}
	}
	return target
}

func (f *frontend) actMenuKey(r rune, mods byte, repeated bool) bool {
	target := f.actMenuPresentation()
	if !target.bound && !(r == 13 && mods == 0 && f.actMenuAcceptsText()) {
		return false
	}
	if target.bound && target.offer == 0 && r == 27 && mods == 0 {
		// Closing is not a decision. Escape remains available while the
		// newly committed modal is waiting for its first paint.
		target.offer = f.scene.chrome[generated.OPGuiActMenu].ActMenu.OfferID
	}
	if packet := target.key(r, mods, repeated); packet != nil {
		f.send(packet)
	}
	return true
}

func (f *frontend) actMenuText(text string) bool {
	target := f.actMenuTextTarget()
	if !target.bound {
		return false
	}
	if packet := target.text(text); packet != nil {
		f.send(packet)
	}
	return true
}

// Each native row has its own paint witness. A replacement widget cannot
// inherit a stale witness even when it has the same numeric action ID.
type actMenuRowView struct {
	offer     uint64
	id        uint16
	button    *gtk.Button
	label     *gtk.Label
	painted   bool
	reviewYes bool
}

type actMenuView struct {
	root                        *gtk.Fixed
	scrim                       *gtk.DrawingArea
	panel, body                 *gtk.Box
	title                       *gtk.Label
	filter                      *gtk.Button
	titleScroll, bodyScroll     *gtk.ScrolledWindow
	titleViewport, bodyViewport *gtk.Viewport
	selected                    *gtk.Widget
	rows                        map[uint16]*actMenuRowView
	revealSelection             bool
	model                       generated.GuiActMenuFields
	painted                     actMenuTarget
	clock                       *gdk.FrameClock
	paint                       coreglib.SignalHandle
	width, height               int
}

func (ui *actMenuView) controlAction(id uint16) []byte {
	target := actMenuTarget{offer: ui.model.OfferID, bound: ui.model.BoundKeys != 0}
	target.visible = ui.painted.offer == target.offer && ui.painted.visible
	return target.action(id)
}

func (ui *actMenuView) rowActivatable(row *actMenuRowView, enter bool) bool {
	return (!enter || !row.reviewYes) && row.id != 0 && row.painted && ui.rows[row.id] == row &&
		row.offer == ui.model.OfferID && row.offer == ui.painted.offer
}

// Shared by native mouse and button activation callbacks. Neither a visible
// title nor a visible sibling witnesses a clipped or stale action.
func (ui *actMenuView) rowAction(row *actMenuRowView) []byte {
	if !ui.rowActivatable(row, false) {
		return nil
	}
	return ui.painted.action(row.id)
}

func actMenuScroll(body gtk.Widgetter) (*gtk.ScrolledWindow, *gtk.Viewport) {
	scroll := gtk.NewScrolledWindow()
	scroll.SetPolicy(gtk.PolicyNever, gtk.PolicyAutomatic)
	scroll.SetOverlayScrolling(false)
	viewport := gtk.NewViewport(scroll.HAdjustment(), scroll.VAdjustment())
	viewport.SetScrollToFocus(false)
	viewport.SetChild(body)
	scroll.SetChild(viewport)
	return scroll, viewport
}

func (f *frontend) newActMenu(menu generated.GuiActMenuFields) *actMenuView {
	ui := &actMenuView{
		root: gtk.NewFixed(), scrim: gtk.NewDrawingArea(),
		panel: gtk.NewBox(gtk.OrientationVertical, 0), body: gtk.NewBox(gtk.OrientationVertical, 0),
		title: tasksWrappedLabel(""), model: menu,
	}
	ui.root.SetOverflow(gtk.OverflowHidden)
	ui.scrim.SetDrawFunc(func(_ *gtk.DrawingArea, cr *cairo.Context, _, _ int) {
		cr.SetSourceRGBA(0, 0, 0, 0.24)
		cr.Paint()
	})
	outside := gtk.NewGestureClick()
	outside.SetButton(0)
	outside.ConnectPressed(func(_ int, _, _ float64) {
		f.send(ui.controlAction(0))
	})
	ui.scrim.AddController(outside)
	ui.root.Put(ui.scrim, 0, 0)
	ui.panel.AddCSSClass("minga-popover")
	ui.panel.AddCSSClass("minga-card")
	ui.panel.SetOverflow(gtk.OverflowHidden)
	role := generated.ColorRoleBorder
	if menu.Role == 1 {
		role = generated.ColorRoleMinga
	} else if menu.Role == 2 {
		role = generated.ColorRoleFailure
	}
	edge := gtk.NewDrawingArea()
	edge.SetContentHeight(2)
	edge.SetDrawFunc(func(_ *gtk.DrawingArea, cr *cairo.Context, width, height int) {
		fill(cr, f.fixtureColor(byte(role), 0x777777), 0, 0, float64(width), float64(height))
	})
	ui.panel.Append(edge)
	ui.title.SetFocusable(true)
	ui.title.AddCSSClass("heading")
	ui.title.SetMaxWidthChars(40)
	ui.title.SetMarginStart(chromeInset)
	ui.title.SetMarginEnd(chromeInset)
	ui.titleScroll, ui.titleViewport = actMenuScroll(ui.title)
	ui.panel.Append(ui.titleScroll)
	ui.filter = actionButton("", "Filter actions", func() { f.send(ui.controlAction(actMenuFilter)) })
	ui.filter.SetSizeRequest(-1, listingRowHeight)
	ui.panel.Append(ui.filter)
	ui.bodyScroll, ui.bodyViewport = actMenuScroll(ui.body)
	ui.panel.Append(ui.bodyScroll)
	help := label("↑↓ move · ↵ choose · esc close")
	help.AddCSSClass("muted")
	help.SetMarginStart(chromeInset)
	help.SetSizeRequest(-1, listingRowHeight)
	ui.panel.Append(help)
	ui.root.Put(ui.panel, 0, 0)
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
		ui.painted = actMenuTarget{}
		for _, row := range ui.rows {
			row.painted = false
		}
	})
	ui.update(f, menu)
	return ui
}

func (ui *actMenuView) update(f *frontend, menu generated.GuiActMenuFields) {
	// Retire the native witnesses before removing any existing buttons.
	ui.rows = make(map[uint16]*actMenuRowView, len(menu.Lead)+len(menu.Rows))
	ui.model = menu
	ui.title.SetText(menu.Title)
	ui.updateFilter(f.input.preedit)
	clearTasksBox(ui.body)
	ui.selected = nil
	ui.revealSelection = true
	if len(menu.Lead) != 0 {
		lead := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
		lead.SetHomogeneous(true)
		inset(lead)
		for _, row := range menu.Lead {
			lead.Append(ui.row(f, row, true))
		}
		ui.body.Append(lead)
	}
	section := ""
	for _, row := range menu.Rows {
		if row.Section != "" && row.Section != section {
			heading := label(row.Section)
			heading.AddCSSClass("muted")
			heading.SetMarginStart(chromeInset)
			ui.body.Append(heading)
		}
		section = row.Section
		ui.body.Append(ui.row(f, row, false))
	}
}

func actMenuFilterLabel(query, preedit string) string {
	if query == "" && preedit == "" {
		return "› filter"
	}
	return "› " + query + preedit
}

func (ui *actMenuView) updateFilter(preedit string) {
	ui.filter.SetLabel(actMenuFilterLabel(ui.model.Query, preedit))
	if text, ok := ui.filter.Child().(*gtk.Label); ok {
		text.SetXAlign(0)
		text.SetEllipsize(pango.EllipsizeEnd)
	}
}

// The shared model binds keys only for Tasks approval and Review
// confirmation. The latter's affirmative choice is explicitly "Yes".
func actMenuReviewYes(menu generated.GuiActMenuFields, row generated.ActMenuRow) bool {
	return menu.BoundKeys != 0 && row.Key == "y" && row.Label == "Yes"
}

func (ui *actMenuView) blocksActivation(button *gtk.Button, enter bool) bool {
	native := coreglib.InternObject(button).Native()
	for _, row := range ui.rows {
		if coreglib.InternObject(row.button).Native() == native {
			return !ui.rowActivatable(row, enter)
		}
	}
	return false
}

func (ui *actMenuView) row(f *frontend, row generated.ActMenuRow, lead bool) *gtk.Button {
	// Capture the actual offered action ID. Refiltering may replace the widget;
	// it cannot complete a click against whatever row later takes its position.
	target := &actMenuRowView{
		offer: ui.model.OfferID, id: row.ID, reviewYes: actMenuReviewYes(ui.model, row),
	}
	button := gtk.NewButton()
	button.SetFocusOnClick(false)
	button.SetTooltipText(row.Label)
	button.ConnectClicked(func() {
		if packet := ui.rowAction(target); packet != nil {
			f.send(packet)
		}
	})
	button.SetSensitive(row.ID != 0)
	button.SetHExpand(true)
	button.SetSizeRequest(-1, listingRowHeight)
	labels := gtk.NewBox(gtk.OrientationVertical, 0)
	labels.SetHExpand(true)
	line := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
	key := label(row.Key)
	key.SetWidthChars(2)
	key.SetVAlign(gtk.AlignStart)
	line.Append(key)
	text := tasksWrappedLabel(row.Label)
	text.SetMaxWidthChars(24)
	if lead {
		text.AddCSSClass("heading")
		button.AddCSSClass("minga-choice")
		line.SetMarginTop(chromeGap)
		line.SetMarginBottom(chromeGap)
	}
	labels.Append(text)
	line.Append(labels)
	if row.Hint != "" && !lead {
		hint := label(row.Hint)
		hint.SetEllipsize(pango.EllipsizeNone)
		hint.AddCSSClass("muted")
		hint.SetVAlign(gtk.AlignStart)
		line.Append(hint)
	}
	if row.Detail != "" {
		detail := tasksWrappedLabel(row.Detail)
		detail.SetMaxWidthChars(32)
		detail.AddCSSClass("muted")
		labels.Append(detail)
	}
	if row.Hint != "" && lead {
		hint := tasksWrappedLabel(row.Hint)
		hint.SetXAlign(1)
		hint.AddCSSClass("muted")
		labels.Append(hint)
	}
	button.SetChild(line)
	// GtkButton's label comes from its child by default. Its custom row
	// layout has several descendants, so name the actionable widget itself.
	button.ConnectMap(func() {
		nativeAccessibleName(button, row.Label)
		if description := controlText(row.Detail, row.Hint); description != "" {
			value := coreglib.NewValue(description)
			button.Accessible.UpdateProperty([]gtk.AccessibleProperty{gtk.AccessiblePropertyDescription}, []coreglib.Value{*value})
			runtime.KeepAlive(value)
		}
	})
	target.button, target.label = button, text
	if row.ID != 0 {
		ui.rows[row.ID] = target
	}
	var flag int32
	if row.ID != 0 && row.ID == ui.model.Selected {
		button.AddCSSClass("selected")
		ui.selected = &button.Widget
		flag = 1
	}
	value := coreglib.NewValue(flag)
	button.Accessible.UpdateState([]gtk.AccessibleState{gtk.AccessibleStateSelected}, []coreglib.Value{*value})
	runtime.KeepAlive(value)
	return button
}

func (ui *actMenuView) afterPaint() {
	if !ui.panel.Mapped() {
		return
	}
	witness := tasksWitness{label: ui.title, clip: &ui.titleViewport.Widget}
	ui.painted = actMenuTarget{
		offer: ui.model.OfferID, bound: ui.model.BoundKeys != 0,
		visible: ui.model.Title != "" && witness.visible(ui.panel, ui.width, ui.height),
	}
	for _, row := range ui.rows {
		selection := tasksWitness{label: row.label, clip: &ui.bodyViewport.Widget}
		row.painted = selection.visible(ui.panel, ui.width, ui.height)
		if row.painted && row.id == ui.model.Selected {
			ui.painted.selected = row.id
			ui.painted.selectedReviewYes = row.reviewYes
		}
	}
	if ui.revealSelection && ui.selected != nil {
		if bounds, ok := ui.selected.ComputeBounds(ui.bodyViewport); ok {
			adjustment := ui.bodyScroll.VAdjustment()
			y, rowHeight, page := float64(bounds.Y()), float64(bounds.Height()), adjustment.PageSize()
			if y < 0 || rowHeight > page {
				adjustment.SetValue(adjustment.Value() + y)
			} else if y+rowHeight > page {
				adjustment.SetValue(adjustment.Value() + y + rowHeight - page)
			}
		}
		ui.revealSelection = false
	}
}

func actMenuPosition(windowWidth, bottom, width, height, anchorX, anchorY, pitch int) (x, y int) {
	x, y = centeredModalPosition(windowWidth, bottom, width, height)
	if anchorX >= 0 && anchorY >= 0 {
		x, y = anchorX, anchorY+pitch+chromeGap
		if y+height > bottom-chromeInset {
			y = anchorY - height - chromeGap
		}
	}
	return clamp(x, 0, max(0, windowWidth-width)), clamp(y, 0, max(0, bottom-height))
}

func (f *frontend) actMenuAnchor(menu generated.GuiActMenuFields) (int, int) {
	switch {
	case menu.AnchorRow == actMenuCenter && menu.AnchorColumn == actMenuCenter:
		return -1, -1
	case menu.AnchorRow == actMenuCaret && menu.AnchorColumn == actMenuCaret:
		if p := f.panes[uint16(f.owner().WindowID)]; p != nil {
			shown := p.shown
			w := shown.window
			cursor, col, visible := -1, int(w.CursorCol), w.CursorVisible
			if visible {
				cursor = p.rows.Hidden().IndexOf(p.anchor + int(w.CursorRow))
			}
			if p.semantics != nil {
				c := p.semantics.Cursor
				cursor, col, visible = int(c.Row), int(c.Col), c.Eligible
			}
			if visible {
				for i, row := range shown.rows {
					if row.index == cursor {
						return shown.left + shown.gutter + col*f.cellWidth - shown.horizontal, shown.top + shown.textY + i*f.rowHeight
					}
				}
			}
		}
		return -1, -1
	default:
		return int(menu.AnchorColumn) * f.cellWidth, int(menu.AnchorRow) * f.rowHeight
	}
}

func (f *frontend) showActMenu() {
	menu := f.scene.chrome[generated.OPGuiActMenu].ActMenu
	ui := f.chromeView.actMenu
	if ui != nil && (menu.Visible == 0 || ui.model.OfferID != menu.OfferID || ui.model.BoundKeys != menu.BoundKeys) {
		f.removeModal(ui.root)
		f.chromeView.actMenu, ui = nil, nil
	}
	if menu.Visible == 0 || f.width <= 0 || f.height <= 0 {
		return
	}
	if ui == nil {
		ui = f.newActMenu(menu)
		f.chromeView.actMenu = ui
		f.putModal(ui.root)
	} else {
		if !reflect.DeepEqual(ui.model, menu) {
			ui.update(f, menu)
		}
		// Ordinary chrome may have been republished after the previous menu.
		// Raise the native modal above it, including its outside dismissal hit.
		if last := f.modalLayer.LastChild(); last != nil && coreglib.InternObject(last).Native() != coreglib.InternObject(ui.root).Native() {
			ui.root.InsertAfter(f.modalLayer, last)
		}
	}
	w, h := f.modalSize()
	ui.root.SetSizeRequest(w, h)
	ui.scrim.SetSizeRequest(w, h)
	anchorX, anchorY := f.actMenuAnchor(menu)
	centered := anchorX < 0 || anchorY < 0
	spaceWidth, bottom := f.width, f.height-f.minibufferAreaHeight()
	if centered {
		spaceWidth, bottom = w, h
	}
	width := max(1, min(actMenuWidth, spaceWidth-2*chromeInset))
	budget := max(1, bottom-2*chromeInset)
	_, titleHeight, _, _ := ui.title.Measure(gtk.OrientationVertical, max(1, width-2*chromeInset))
	_, bodyHeight, _, _ := ui.body.Measure(gtk.OrientationVertical, width)
	// Keep some actions visible even when a long title cannot fit. Such a
	// title can be inspected but must never witness a bound decision.
	fixed := 2 + 2*listingRowHeight
	titleHeight = min(max(listingRowHeight, titleHeight), max(1, budget-fixed-listingRowHeight))
	bodyHeight = min(bodyHeight, max(1, budget-fixed-titleHeight))
	height := min(budget, fixed+titleHeight+bodyHeight)
	ui.width, ui.height = width, height
	ui.titleScroll.SetSizeRequest(width, titleHeight)
	ui.bodyScroll.SetSizeRequest(width, bodyHeight)
	ui.panel.SetSizeRequest(width, height)
	if centered {
		// GtkFixed sizes a child to its native requisition. The title,
		// controls and scroll views can require more than our row budget.
		// Center that measured card, not the requested minimum.
		_, width, _, _ = ui.panel.Measure(gtk.OrientationHorizontal, -1)
		_, height, _, _ = ui.panel.Measure(gtk.OrientationVertical, width)
	}
	x, y := actMenuPosition(spaceWidth, max(1, bottom), width, height, anchorX, anchorY, f.rowHeight)
	if !centered {
		x, y = f.editorToWindow(x, y)
	}
	ui.root.Move(ui.panel, float64(x), float64(y))
}
