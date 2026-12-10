package main

import (
	"fmt"
	"reflect"
	"strings"

	"github.com/diamondburned/gotk4/pkg/core/glib"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/diamondburned/gotk4/pkg/pango"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

const (
	completionFocusSurface = 9 // gui_focus_owner surface, distinct from placement IDs
	completionBackdropID   = 15
	completionSurfaceID    = 16
)

// Selection-only updates are part of the candidate transaction. Never edit
// the retained item slice, and never let a stale update change the visible ID.
func applyCompletionSelection(chrome map[byte]protocol.ChromePayload, selection protocol.CompletionSelection) {
	payload := chrome[generated.OPGuiCompletion]
	c := &payload.Complete
	if !c.Visible || c.Generation != selection.Generation || selection.SelectedID == "" {
		return
	}
	for index, item := range c.Items {
		if item.ID == selection.SelectedID {
			c.Selected, c.SelectedID, c.Documentation = uint16(index), item.ID, selection.Documentation
			chrome[generated.OPGuiCompletion] = payload
			return
		}
	}
}

// Identity comes from the wire, never from the row's current ordinal.
func completionSelected(c protocol.Completion) int {
	for i, item := range c.Items {
		if item.ID != "" && item.ID == c.SelectedID {
			return i
		}
	}
	return -1
}

type completionView struct {
	root                      *gtk.Fixed
	panel                     *gtk.Box
	model                     protocol.Completion
	placement, backdrop       protocol.Rect
	width, height, bottom     int
	windowWidth, windowHeight int
	activated                 bool
}

func (f *frontend) completionOwnsPointer() bool {
	owner := f.owner()
	c := f.scene.chrome[generated.OPGuiCompletion].Complete
	return c.Visible && owner.Surface == completionFocusSurface && owner.Generation == c.Generation &&
		!f.scene.chrome[generated.OPGuiPicker].Picker.Visible && !f.scene.minibufferInput() &&
		f.scene.chrome[generated.OPGuiActMenu].ActMenu.Visible == 0
}

func (f *frontend) completionButton(button *gtk.Button) bool {
	view := f.chromeView.completion
	return view != nil && f.completionOwnsPointer() && button.IsAncestor(view.panel)
}

func (f *frontend) activateCompletion(view *completionView, id string) {
	if f.chromeView.completion != view || view.activated || !f.completionOwnsPointer() {
		return
	}
	current := f.scene.chrome[generated.OPGuiCompletion].Complete
	if view.model.Generation != current.Generation || !reflect.DeepEqual(view.model.Items, current.Items) {
		return
	}
	for _, item := range view.model.Items {
		if id != "" && item.ID == id {
			view.activated = f.send(protocol.EncodeGUISemanticItemActivate(1, 1, view.model.Generation, []byte(id)))
			return
		}
	}
}

func (f *frontend) showCompletion() {
	ui := &f.chromeView
	c := f.scene.chrome[generated.OPGuiCompletion].Complete
	placed, ok := f.placement(completionSurfaceID)
	backdrop, hasBackdrop := f.placement(completionBackdropID)
	bottom := max(0, f.height-f.nativeFooterHeight())
	w, h := f.modalSize()
	visible := f.completionOwnsPointer() && ok && hasBackdrop && completionSelected(c) >= 0 && bottom > 0 && f.width > 0
	if view := ui.completion; view != nil {
		if visible && view.width == f.width && view.height == f.height && view.bottom == bottom &&
			view.windowWidth == w && view.windowHeight == h &&
			view.placement == placed && view.backdrop == backdrop && reflect.DeepEqual(view.model, c) {
			if last := f.modalLayer.LastChild(); last != nil && glib.InternObject(last).Native() != glib.InternObject(view.root).Native() {
				view.root.InsertAfter(f.modalLayer, last)
			}
			return
		}
		ui.completion = nil
		f.removeModal(view.root)
	}
	if !visible {
		return
	}
	view := &completionView{model: c, placement: placed, backdrop: backdrop, width: f.width, height: f.height, bottom: bottom, windowWidth: w, windowHeight: h}
	view.root = gtk.NewFixed()
	view.root.SetSizeRequest(w, h)
	view.root.SetOverflow(gtk.OverflowHidden)
	outside := gtk.NewDrawingArea()
	outside.SetSizeRequest(w, h)
	click := gtk.NewGestureClick()
	click.SetButton(0)
	click.ConnectPressed(func(count int, _, _ float64) {
		if ui.completion != view || !f.completionOwnsPointer() {
			return
		}
		if row, col, ok := pickerBackdropPoint(view.backdrop, view.placement); ok {
			f.send(protocol.EncodeMouseEvent(row, col, byte(click.CurrentButton()-1), wireModifiers(click.CurrentEventState()), protocol.MousePress, byte(min(count, 255))))
		}
	})
	outside.AddController(click)
	view.root.Put(outside, 0, 0)
	wheel := gtk.NewEventControllerScroll(gtk.EventControllerScrollVertical | gtk.EventControllerScrollDiscrete)
	wheel.ConnectScroll(func(_, dy float64) bool {
		if ui.completion == view && f.completionOwnsPointer() && dy != 0 {
			button := byte(0x41)
			if dy < 0 {
				button = 0x40
			}
			f.send(protocol.EncodeMouseEvent(int16(placed.Row), int16(placed.Col), button, wireModifiers(wheel.CurrentEventState()), protocol.MousePress, 1))
		}
		return true
	})
	view.root.AddController(wheel)

	panel := gtk.NewBox(gtk.OrientationVertical, 0)
	view.panel = panel
	panel.AddCSSClass("minga-popover")
	panel.AddCSSClass("minga-card")
	panel.SetOverflow(gtk.OverflowHidden)
	width := min(f.width, max(340, int(placed.Width)*f.cellWidth))
	// Keep the committed side of the caret and use native measured heights
	// within that side. The native footer is already reserved by reportGrid.
	x, anchor, available, above := completionSpace(placed, c.Row, f.cellWidth, f.rowHeight, f.width, bottom, width)
	count := fmt.Sprintf("Completion · %d of %d", c.Matched, c.Total)
	if c.Incomplete {
		count += " · More available"
	}
	heading := label(count)
	heading.AddCSSClass("heading")
	heading.SetMarginStart(chromeInset)
	_, headerHeight, _, _ := heading.Measure(gtk.OrientationVertical, width)

	list := gtk.NewListBox()
	list.SetSelectionMode(gtk.SelectionSingle)
	list.SetFocusOnClick(false)
	list.AddCSSClass("minga-output-list")
	nativeAccessibleName(list, "Completion choices")
	panel.Append(list)
	rows := make([]*gtk.ListBoxRow, 0, len(c.Items))
	pitch := 1
	selected := completionSelected(c)
	for _, item := range c.Items {
		kind := completionKindName(item.Kind)
		name := controlText(item.Label, kind, item.Detail)
		button := gtk.NewButton()
		button.SetFocusOnClick(false)
		button.SetTooltipText(name)
		nativeAccessibleName(button, name)
		line := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
		badge := label(kind)
		badge.AddCSSClass("muted")
		line.Append(badge)
		text := label(item.Label)
		text.SetHExpand(true)
		line.Append(text)
		if item.Detail != "" {
			detail := label(item.Detail)
			detail.AddCSSClass("muted")
			detail.SetMaxWidthChars(22)
			line.Append(detail)
		}
		button.SetChild(line)
		button.ConnectClicked(func() { f.activateCompletion(view, item.ID) })
		row := gtk.NewListBoxRow()
		row.SetActivatable(false)
		row.SetFocusable(false)
		row.SetFocusOnClick(false)
		row.SetChild(button)
		nativeAccessibleName(row, name)
		list.Append(row)
		_, measured, _, _ := row.Measure(gtk.OrientationVertical, width)
		pitch = max(pitch, measured)
		rows = append(rows, row)
	}

	doc := completionDocMarkup(c.Documentation)
	documentation := gtk.NewLabel("")
	documentation.SetMarkup(doc)
	documentation.SetXAlign(0)
	documentation.SetWrap(true)
	documentation.SetWrapMode(pango.WrapWordChar)
	documentation.SetMarginStart(chromeInset)
	documentation.SetMarginEnd(chromeInset)
	_, docHeight, _, _ := documentation.Measure(gtk.OrientationVertical, width)
	if doc == "" {
		docHeight = 0
	}
	if available < pitch && bottom >= pitch {
		// A temporary resize may leave the committed anchor outside the
		// native content area before the BEAM supplies new placement.
		anchor, available, above = bottom, bottom, true
	}
	fit, headingHeight, docsHeight := completionFit(len(rows), available, pitch, headerHeight, docHeight)
	if fit == 0 {
		return
	}
	if headingHeight != 0 {
		panel.Prepend(heading)
	}
	start := minibufferStart(len(rows), selected, fit)
	for i, row := range rows {
		if i < start || i >= start+fit {
			list.Remove(row)
		} else {
			row.SetSizeRequest(-1, pitch)
			// GTK exposes its native selected row through AT-SPI. Only
			// the committed row is selectable; the other buttons still
			// activate their exact item without changing local selection.
			row.SetSelectable(i == selected)
			if i == selected {
				row.AddCSSClass("selected")
			}
		}
	}
	selectedRow := rows[selected]
	list.SelectRow(selectedRow)
	list.ConnectRowSelected(func(row *gtk.ListBoxRow) {
		if row == nil || row.Object.Native() != selectedRow.Object.Native() {
			list.SelectRow(selectedRow)
		}
	})
	if docsHeight != 0 {
		scroll := gtk.NewScrolledWindow()
		scroll.SetPolicy(gtk.PolicyNever, gtk.PolicyAutomatic)
		scroll.SetMinContentHeight(docsHeight)
		scroll.SetSizeRequest(-1, docsHeight)
		scroll.SetChild(documentation)
		nativeAccessibleName(scroll, "Completion documentation")
		panel.Append(scroll)
	}
	height := headingHeight + fit*pitch + docsHeight
	y := anchor
	if above {
		y -= height
	}
	panel.SetSizeRequest(width, height)
	x, y = f.editorToWindow(x, y)
	view.root.Put(panel, float64(x), float64(y))
	ui.completion = view
	f.putModal(view.root)
}

// Use the committed placement for horizontal and vertical anchoring, clamping
// only for native allocation and the reserved footer. A placement above the
// source cursor grows upward from its committed bottom edge.
func completionSpace(rect protocol.Rect, cursorRow uint16, cw, rh, width, bottom, cardWidth int) (x, anchor, available int, above bool) {
	x = clamp(int(rect.Col)*cw, 0, max(0, width-cardWidth))
	above = rect.Row < cursorRow
	if above {
		anchor = min((int(rect.Row)+int(rect.Height))*rh, bottom)
		return x, anchor, anchor, true
	}
	anchor = min(int(rect.Row)*rh, bottom)
	return x, anchor, bottom - anchor, false
}

// Retain at least one actionable native row before allocating optional chrome
// or documentation. The list window follows only the committed selected ID.
func completionFit(count, available, pitch, header, docs int) (rows, heading, documentation int) {
	if count == 0 || available < pitch {
		return 0, 0, 0
	}
	if available >= header+pitch {
		heading = header
	}
	remaining := available - heading
	if docs > 0 && remaining >= 2*pitch {
		documentation = min(docs, 160, max(pitch, remaining/3))
	}
	rows = min(count, (remaining-documentation)/pitch)
	return rows, heading, documentation
}

func completionKindName(kind byte) string {
	switch generated.CompletionKind(kind) {
	case generated.CompletionKindFunction:
		return "Function"
	case generated.CompletionKindMethod:
		return "Method"
	case generated.CompletionKindVariable:
		return "Variable"
	case generated.CompletionKindField:
		return "Field"
	case generated.CompletionKindModule:
		return "Module"
	case generated.CompletionKindKeyword:
		return "Keyword"
	case generated.CompletionKindSnippet:
		return "Snippet"
	case generated.CompletionKindConstant:
		return "Constant"
	case generated.CompletionKindStruct:
		return "Struct"
	case generated.CompletionKindEnum:
		return "Enum"
	default:
		return "Text"
	}
}

// completionDocMarkup draws the BEAM's styled documentation lines the way hover does.
func completionDocMarkup(lines []protocol.RichLine) string {
	out := make([]string, 0, len(lines))
	for _, line := range lines {
		if line.LineType == 6 {
			out = append(out, "───")
			continue
		}
		out = append(out, hoverMarkup(line, 0))
	}
	return strings.TrimSpace(strings.Join(out, "\n"))
}
