package main

import (
	"fmt"
	"math"
	"slices"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/diamondburned/gotk4/pkg/cairo"
	"github.com/diamondburned/gotk4/pkg/core/glib"
	"github.com/diamondburned/gotk4/pkg/gdk/v4"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/diamondburned/gotk4/pkg/pango"
	"github.com/getminga/minga/go/internal/frame"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
	"github.com/rivo/uniseg"
)

const themeGutterFoldFG = 0x62

type mingaChipButton struct {
	button *gtk.Button
	label  *gtk.Label
	target string
}

type pane struct {
	frontend           *frontend
	view               *gtk.DrawingArea
	chip               *gtk.Button
	chipLabel          *gtk.Label
	chipTarget         string
	chipPlacement      mingaChipPlacement
	chipPlacements     []mingaChipPlacement
	extraChips         []mingaChipButton
	window             protocol.WindowContent
	rows               frame.Rows
	semantics          *frame.ResidentSemantics
	gutter             protocol.Gutter
	token              uint64
	activeToken        uint64
	shown              presentedPane
	drag               textHit
	dragButton         byte
	pointerX, pointerY float64
	twistHover         bool
	twistTooltip       string
	twistHoverPending  bool
	top, anchor        int
	predicting         bool
	wheelX, wheelY     float64
}

type presentedPane struct {
	window                                        protocol.WindowContent
	token                                         uint64
	left, top, gutter, textY, textEnd, horizontal int
	topRank                                       int
	rowHeight                                     int
	cellWidth                                     int
	authorshipRevision                            uint64
	rows                                          []paintedRow
}

type mingaChipPlacement struct {
	target, label, title string
	x, y, width, height  int
}

type paintedRow struct {
	row     protocol.WindowRow
	index   int
	layout  *pango.Layout
	columns columnOffsets
	fold    foldCell
	twist   paintedTwist
}

// foldCell is the pane-local horizontal hit interval for a fold control.
// An empty interval means the painted row has no fold control.
type foldCell struct {
	left, right int
}

type textHit struct {
	token  uint64
	index  uint32
	id     uint64
	offset uint32
}

func (f *frontend) newPane(id uint16) *pane {
	p := &pane{frontend: f, view: newAccessibleEditor()}
	p.view.SetFocusable(true)
	p.view.SetOverflow(gtk.OverflowHidden)
	p.view.SetDrawFunc(p.draw)
	p.chip, p.chipLabel = p.newChipButton(func() string { return p.chipTarget })
	motion := gtk.NewEventControllerMotion()
	click := gtk.NewGestureClick()
	click.SetButton(0)
	click.ConnectPressed(func(count int, x, y float64) {
		p.press(byte(min(count, 255)), byte(click.CurrentButton()-1), wireModifiers(click.CurrentEventState()), x, y)
	})
	click.ConnectReleased(func(_ int, x, y float64) {
		if p.drag.token != 0 {
			p.sendHit(p.drag, p.dragButton, wireModifiers(click.CurrentEventState()), protocol.MouseRelease, 1, 0, 0, x, y)
			p.drag = textHit{}
			f.collectPresentations()
		}
	})
	click.ConnectCancel(func(*gdk.EventSequence) { p.endDrag() })
	p.view.AddController(click)
	motion.ConnectMotion(func(x, y float64) {
		p.pointerX, p.pointerY = x, y
		mods := wireModifiers(motion.CurrentEventState())
		hover := p.twistHoverAt(x, y)
		tooltip := ""
		if hover {
			tooltip = p.twistHoverTooltipAt(x, y)
		}
		p.setTwistHoverState(hover, tooltip)
		if p.drag.token != 0 {
			sx, sy := int8(0), int8(0)
			if y < float64(p.shown.textY) {
				sy = -1
			} else if y >= float64(p.shown.textEnd) {
				sy = 1
			}
			if x < float64(p.shown.gutter) {
				sx = -1
			} else if x >= float64(p.view.Width()) {
				sx = 1
			}
			if hit, ok := p.shown.hit(max(x, float64(p.shown.gutter)), y, f.rowHeight); ok {
				p.drag = hit
			}
			p.sendHit(p.drag, p.dragButton, mods, protocol.MouseDrag, 1, sx, sy, x, y)
			f.collectPresentations()
		} else if hit, ok := p.shown.hit(x, y, f.rowHeight); ok && y >= float64(p.shown.textY) && y < float64(p.shown.textEnd) {
			p.sendHit(hit, 3, mods, protocol.MouseMotion, 1, 0, 0, x, y)
		}
	})
	motion.ConnectLeave(func() { p.setTwistHover(false) })
	p.view.AddController(motion)
	wheel := gtk.NewEventControllerScroll(gtk.EventControllerScrollBothAxes)
	wheel.ConnectScroll(func(dx, dy float64) bool {
		if p.shown.window.ID != id {
			return false
		}
		p.setTwistHover(false)
		// GTK wheel deltas are detents; trackpads report logical pixels.
		if wheel.Unit() == gdk.ScrollUnitSurface {
			dx /= float64(f.cellWidth)
			dy /= float64(f.rowHeight)
		} else {
			dy *= 3
		}
		p.wheelX += dx
		p.wheelY += dy
		x := int(math.Trunc(p.wheelX))
		y := int(math.Trunc(p.wheelY))
		p.wheelX -= float64(x)
		p.wheelY -= float64(y)
		if id == protocol.AgentPromptWindowID {
			if y != 0 && p.shown.token != 0 {
				f.send(protocol.EncodeGUIAgentPromptScroll(protocol.AgentPromptScroll{
					WindowID: id, Generation: p.shown.token, DeltaRows: int32(clamp(y, -2147483648, 2147483647)),
				}))
			}
			// Prompt scrolling is authoritative; never predict or pan its draft.
			return true
		}
		if x != 0 && p.shown.window.Scroll.CanPanHorizontally {
			f.send(protocol.EncodeHorizontalPan(id, int16(clamp(x, -32767, 32767)), f.input.nextSequence()))
		}
		if y != 0 {
			direction := byte(0)
			if y < 0 {
				direction, y = 1, -y
			}
			y = min(y, 32767)
			if f.send(protocol.EncodeScrollBatch(id, int16(y), direction)) && p.rows.Complete() && p.drag.token == 0 && p.token == p.shown.token {
				if direction == 1 {
					y = -y
				}
				p.top = clamp(p.top+y, 0, p.rows.LastTextLineRank())
				p.predicting = true
				p.invalidateTwistHover()
				p.view.QueueDraw()
			}
		}
		return true
	})
	p.view.AddController(wheel)
	return p
}

func (p *pane) publish(window protocol.WindowContent, rows frame.Rows, semantics *frame.ResidentSemantics, gutter protocol.Gutter, token uint64, reset bool) {
	f := p.frontend
	anchor := paneAnchorRank(window, rows)
	previous, next := p.window.Scroll, window.Scroll
	basisChanged := reset || !window.ScrollSet || !p.window.ScrollSet || rows.Mode() != p.rows.Mode() ||
		previous.LayoutGeneration != next.LayoutGeneration || previous.ContentEpoch != next.ContentEpoch || previous.ScrollSeq != next.ScrollSeq
	if !p.predicting || basisChanged || p.drag.token != 0 || !window.WrappedResidentRows && anchor != p.anchor {
		p.top, p.predicting = anchor, false
	}
	p.anchor = anchor
	if p.twistHoverBasisChanged(window, rows, gutter, reset) {
		p.invalidateTwistHover()
	}
	p.window, p.rows, p.semantics, p.gutter, p.token = window, rows, semantics, gutter, token
	x, y, w, h := gridBounds(window.Geometry.TotalRect, f.cellWidth, f.rowHeight)
	p.view.SetSizeRequest(max(1, w), max(1, h))
	f.fixed.Move(p.view, float64(x), float64(y))
	p.view.QueueDraw()
}

func paneAnchorRank(window protocol.WindowContent, rows frame.Rows) int {
	index, ok := rows.AnchorRank(window.Scroll)
	if !ok || !rows.Complete() {
		// Windowed payloads may begin inside an already-sliced wrapped
		// source line. Scroll encodes the remaining payload-relative offset,
		// while Geometry describes the original logical viewport.
		if window.ScrollSet {
			index = rows.LowerBoundBufferLine(window.Scroll.AnchorTop) + int(window.Scroll.AnchorVisualRowOffset)
		} else {
			index = rows.LowerBoundBufferLine(window.Geometry.ViewportTop) + int(window.Geometry.VisualRowOffset)
		}
	}
	return rows.Hidden().RankAtOrAfter(index)
}

func (p *pane) draw(view *gtk.DrawingArea, cr *cairo.Context, width, height int) {
	f, w, g := p.frontend, p.window, p.window.Geometry
	cw, rh := float64(f.cellWidth), float64(f.rowHeight)
	left, top := int(g.TotalRect.Col)*f.cellWidth, int(g.TotalRect.Row)*f.rowHeight
	textX, textY, textWidth, textHeight := gridBounds(g.TextRect, f.cellWidth, f.rowHeight)
	textX, textY = textX-left, textY-top
	textWidth, textHeight = min(textWidth, width-textX), min(textHeight, height-textY)
	bg := f.fixtureColor(themeEditorBG, f.scene.background)
	fg := f.fixtureColor(themeEditorFG, 0xe5e5e5)
	fill(cr, bg, 0, 0, float64(width), float64(height))
	if w.ReviewFrame.Flags&1 != 0 {
		edge := f.fixtureColor(byte(generated.ColorRoleBorder), fg)
		if w.ReviewFrame.Flags&2 != 0 {
			edge = f.fixtureColor(byte(generated.ColorRoleFocus), fg)
		}
		fill(cr, edge, 0, 0, float64(width), 1)
		fill(cr, edge, 0, float64(max(0, height-1)), float64(width), 1)
		fill(cr, edge, 0, 0, 1, float64(height))
		fill(cr, edge, float64(max(0, width-1)), 0, 1, float64(height))
		p.drawPaneLabel(cr, w, fg, cw, 1, width-2*f.cellWidth)
	} else if w.FileIdentity.Flags&protocol.FileIdentityLabelVisible != 0 {
		fill(cr, f.fixtureColor(themeModelineBG, bg), 0, 0, float64(width), rh)
		p.drawPaneLabel(cr, w, f.fixtureColor(themeModelineFG, fg), cw, 0, width-f.cellWidth)
	}
	shown := presentedPane{window: w, token: p.token, left: left, top: top, topRank: p.top, gutter: textX, textY: textY, textEnd: textY + max(0, textHeight), horizontal: int(w.ScrollLeft) * f.cellWidth, rowHeight: f.rowHeight, cellWidth: f.cellWidth}
	if p.gutter.Authorship != nil {
		shown.authorshipRevision = p.gutter.Authorship.Revision
	}
	rows, indices := p.rows.VisibleRows(p.top, max(0, textHeight/f.rowHeight))
	shown.rows = make([]paintedRow, 0, len(rows))
	cursor, cursorCol, showCursor := -1, int(w.CursorCol), w.CursorVisible
	if w.CursorVisible {
		cursor = p.rows.Hidden().IndexOf(p.anchor + int(w.CursorRow))
	}
	if p.semantics != nil {
		c := p.semantics.Cursor
		cursor, cursorCol, showCursor = int(c.Row), int(c.Col), c.Eligible
	}
	hasAccessibilityCursor := w.AccessibilityCursorSet && w.AccessibilityCursorUTF16 != math.MaxUint32
	var text strings.Builder
	var chips []mingaChipPlacement
	activeCursors := w.ActiveMingaCursors()
	caret, selectedStart, selectedEnd, textChars := 0, -1, -1, 0
	for i, row := range rows {
		index := indices[i]
		y := float64(textY) + float64(i)*rh
		if i != 0 {
			text.WriteByte('\n')
			textChars++
		}
		text.WriteString(row.Text)
		layout, columns := p.rowLayout(row, i)
		cursorline := w.Cursorline.Visible && p.anchor+int(w.Cursorline.Row) == p.top+i
		cursorlineBG := w.Cursorline.BG
		if p.semantics != nil {
			line := p.semantics.Cursorline
			cursorline, cursorlineBG = line.Present && int(line.Row) == index, line.BG
		}
		if cursorline {
			fill(cr, cursorlineBG, 0, y, float64(width), rh)
		}
		rowBG := bg
		if cursorline {
			rowBG = cursorlineBG
		}
		fold, twist := p.drawGutter(cr, row, gutterTwistAt(p.gutter.Authorship, rows, i), min(textX, width), y, cursorline, rowBG, fg)
		cr.Save()
		cr.Rectangle(float64(textX), float64(textY), float64(textWidth), float64(textHeight))
		cr.Clip()
		x := float64(textX - shown.horizontal)
		for _, span := range row.Spans {
			if span.BG != 0 {
				fillTextRange(cr, layout, columns, span.BG, int(span.StartCol), int(span.EndCol), x, y, cw, rh)
			}
		}
		if start, end, ok := p.selectionAt(index, p.top+i, int(g.ViewportCols)+int(w.ScrollLeft)); ok {
			fillTextRange(cr, layout, columns, f.fixtureColor(themeSelectionBG, bg), start, end, x, y, cw, rh)
		}
		if start, end, ok := p.accessibleSelectionAt(row.Text, columns, index, p.top+i); ok {
			if selectedStart < 0 {
				selectedStart = textChars + start
			}
			selectedEnd = textChars + end
		}
		if hasAccessibilityCursor && p.anchor+int(w.AccessibilityCursorRow) == p.top+i {
			caret = textChars + characterOffset(row.Text, w.AccessibilityCursorUTF16)
		}
		for _, match := range w.SearchMatches {
			if p.anchor+int(match.Row) == p.top+i {
				fillTextRange(cr, layout, columns, f.fixtureColor(0x5a, bg), int(match.StartCol), int(match.EndCol), x, y, cw, rh)
			}
		}
		// The layout used for drawing is retained in the displayed hit map.
		var cursorX, cursorWidth float64
		if showCursor && cursor == index {
			cursorX, cursorWidth = textCaret(layout, columns, cursorCol, w.CursorShape, cw)
			cursorX += x
			if !hasAccessibilityCursor {
				caret = textChars + utf8.RuneCountInString(row.Text[:columns.byteAt(cursorCol)])
			}
			if w.CursorShape == 0 {
				fill(cr, f.fixtureColor(themeSelectionBG, fg), cursorX, y, cursorWidth, rh)
			}
		}
		setSource(cr, fg)
		cr.MoveTo(x, y)
		showLayout(cr, layout)
		if w.ID == protocol.AgentPromptWindowID && i == 0 && row.Text == "" {
			chat := f.scene.chrome[generated.OPGuiAgentChat].AgentChat
			if chat.Prompt == "" && f.input.preedit == "" {
				p.showLabel(cr, conversationPromptPlaceholder(chat), f.fixtureColor(byte(generated.ColorRoleTextMuted), fg), x, y, textWidth)
			}
		}
		if showCursor && cursor == index {
			switch w.CursorShape {
			case 1:
				fill(cr, fg, cursorX, y, 2, rh)
			case 2:
				fill(cr, fg, cursorX, y+rh-2, cursorWidth, 2)
			}
			if f.input.widget == p.view && (f.owner().WindowID == uint32(w.ID) ||
				w.ID == protocol.AgentPromptWindowID && f.conversationFocus() == p.view) {
				area := gdk.NewRectangle(int(cursorX), int(y), int(cursorWidth), int(rh))
				f.input.im.SetCursorLocation(&area)
				if preedit := f.input.preedit; preedit != "" && f.input.owner == f.owner() {
					p.showLabel(cr, preedit, fg, cursorX, y, width-int(cursorX))
				}
			}
		}
		right := float64(textX + textWidth)
		labelEnd := p.drawTrailingAnnotations(cr, row, index, p.top+i, layout, x, y, cw, rh, right, fg)
		nextChipX := labelEnd + cw
		for _, cursor := range activeCursors {
			if cursor.Target == "" || cursor.RowID != row.ID {
				continue
			}
			caretX, _ := textCaret(layout, columns, int(cursor.Column), 1, cw)
			caretX += x
			labelX := max(x+float64(cursor.LabelColumn)*cw, nextChipX)
			if caretX >= float64(textX) && caretX < right {
				ink := f.fixtureColor(byte(generated.ColorRoleMinga), fg)
				fill(cr, ink, caretX, y+1, min(2, right-caretX), rh-2)
				label := cursor.Label
				if label == "" {
					label = "Minga"
				}
				minChipWidth := 7 * f.cellWidth
				desiredWidth := minChipWidth
				if label != "Minga" {
					chipLayout := p.view.CreatePangoLayout(label)
					chipLayout.SetFontDescription(f.font)
					chipLayout.SetSingleParagraphMode(true)
					measuredW, _ := chipLayout.PixelSize()
					desiredWidth = max(minChipWidth, measuredW+14)
				}
				avail := int(right - labelX)
				if avail >= minChipWidth {
					chipWidth := min(desiredWidth, avail)
					chips = append(chips, mingaChipPlacement{cursor.Target, label, cursor.Title, left + int(labelX), top + int(y), chipWidth, f.rowHeight})
					nextChipX = labelX + float64(chipWidth) + cw
				}
			}
		}
		cr.Restore()
		textChars += utf8.RuneCountInString(row.Text)
		shown.rows = append(shown.rows, paintedRow{row: row, index: index, layout: layout, columns: columns, fold: fold, twist: twist})
	}
	p.shown = shown
	p.presentMingaChips(chips)
	p.twistHoverPending = false
	if p.token != 0 && len(rows) != 0 && p.activeToken != p.token {
		// Activate before any input can name the newly displayed token.
		if f.send(protocol.EncodeTextPresentationState(w.ID, p.token, protocol.TextPresentationActive)) {
			p.activeToken = p.token
		}
	}
	name := w.AccessibilityLabel
	if name == "" {
		name = paneLabel(w)
	}
	updateAccessibleEditor(view, name, text.String(), caret, selectedStart, selectedEnd)
	f.collectPresentations()
}

// Draw trailing text in presentation order and return the end of the occupied space.
func (p *pane) drawTrailingAnnotations(cr *cairo.Context, row protocol.WindowRow, index, rank int, layout *pango.Layout, x, y, cw, rh, right float64, fg uint32) float64 {
	end := x
	measured := false
	measureLineEnd := func() {
		if !measured {
			lineWidth, _ := layout.PixelSize()
			end += float64(lineWidth)
			measured = true
		}
	}
	gutter := p.gutter
	if gutter.Active && gutter.CursorDiagnostic != "" && row.BufferLine == uint32(p.rows.ShownLine(int(gutter.CursorLine))) &&
		(row.Kind == protocol.WindowRowNormal || row.Kind == protocol.WindowRowFoldStart || row.Kind == protocol.WindowRowWrapContinuation) {
		next, ok := p.rows.Get(p.rows.Hidden().IndexOf(rank + 1))
		if !ok || next.Kind != protocol.WindowRowWrapContinuation || next.BufferLine != row.BufferLine {
			measureLineEnd()
			end = p.drawTrailingText(cr, gutter.CursorDiagnostic, end+2*cw, y, rh, right, fg, 0)
		}
	}
	draw := func(kind byte, ink, bg uint32, text string) {
		if kind == 2 || text == "" {
			return
		}
		measureLineEnd()
		if ink == 0 {
			ink = fg
		}
		end = p.drawTrailingText(cr, text, end+cw, y, rh, right, ink, bg)
	}
	if p.semantics != nil {
		for _, annotation := range p.semantics.RowAnnotations(uint32(index)) {
			draw(annotation.Kind, annotation.FG, annotation.BG, annotation.Text)
		}
	} else {
		for _, annotation := range p.window.Annotations {
			if int(annotation.Row) == rank-p.anchor {
				draw(annotation.Kind, annotation.FG, annotation.BG, annotation.Text)
			}
		}
	}
	for _, cursor := range p.window.ActiveMingaCursors() {
		if cursor.Target != "" && cursor.RowID == row.ID {
			measureLineEnd()
			break
		}
	}
	return end
}

func (p *pane) drawTrailingText(cr *cairo.Context, text string, x, y, rh, right float64, fg, bg uint32) float64 {
	if x >= right {
		return x
	}
	layout := p.view.CreatePangoLayout(text)
	layout.SetFontDescription(p.frontend.font)
	layout.SetSingleParagraphMode(true)
	width, _ := layout.PixelSize()
	if bg != 0 {
		fill(cr, bg, x, y, float64(width), rh)
	}
	setSource(cr, fg)
	cr.MoveTo(x, y)
	showLayout(cr, layout)
	return x + float64(width)
}

func (p *pane) newChipButton(target func() string) (*gtk.Button, *gtk.Label) {
	button := gtk.NewButton()
	label := gtk.NewLabel("Minga")
	label.SetEllipsize(pango.EllipsizeEnd)
	button.SetChild(label)
	button.AddCSSClass("minga-cursor-chip")
	button.SetFocusOnClick(false)
	button.SetVisible(false)
	button.ConnectClicked(func() {
		if t := target(); t != "" {
			p.frontend.send(protocol.EncodeGUIExecuteCommand(t))
		}
	})
	return button, label
}

// Publish native buttons for active chips after GTK finishes painting the pane.
// Each click retains the target belonging to the displayed button.
func (p *pane) presentMingaChips(placements []mingaChipPlacement) {
	if slices.Equal(p.chipPlacements, placements) {
		return
	}
	p.chipPlacements = slices.Clone(placements)
	var first mingaChipPlacement
	if len(placements) > 0 {
		first = placements[0]
	}
	p.chipPlacement = first
	snapshot := slices.Clone(placements)
	glib.IdleAdd(func() {
		f := p.frontend
		if !slices.Equal(p.chipPlacements, snapshot) || f.panes[p.window.ID] != p {
			return
		}
		applyChip := func(btn *gtk.Button, lbl *gtk.Label, target *string, placement mingaChipPlacement) {
			*target = placement.target
			btn.SetVisible(placement.target != "")
			if placement.target != "" {
				text := placement.label
				if text == "" {
					text = "Minga"
				}
				lbl.SetText(text)
				btn.SetSizeRequest(placement.width, placement.height)
				f.fixed.Move(btn, float64(placement.x), float64(placement.y))
				nativeAccessibleName(btn, "Minga editing: "+placement.title)
				btn.SetTooltipText(placement.title)
			}
		}
		applyChip(p.chip, p.chipLabel, &p.chipTarget, first)
		extraCount := max(len(snapshot)-1, 0)
		for len(p.extraChips) < extraCount {
			idx := len(p.extraChips)
			btn, lbl := p.newChipButton(func() string {
				if idx < len(p.extraChips) {
					return p.extraChips[idx].target
				}
				return ""
			})
			f.fixed.Put(btn, 0, 0)
			p.extraChips = append(p.extraChips, mingaChipButton{button: btn, label: lbl})
		}
		for i := range p.extraChips {
			var placement mingaChipPlacement
			if i+1 < len(snapshot) {
				placement = snapshot[i+1]
			}
			applyChip(p.extraChips[i].button, p.extraChips[i].label, &p.extraChips[i].target, placement)
		}
	})
}

func (p *pane) selectionAt(index, rank, rowEnd int) (start, end int, ok bool) {
	selection := p.window.Selection
	s, e, sc, ec, kind := p.anchor+int(selection.StartRow), p.anchor+int(selection.EndRow), int(selection.StartCol), int(selection.EndCol), selection.Type
	if r := p.semantics; r != nil {
		if !r.Selection.Present {
			return 0, 0, false
		}
		s, e, sc, ec, kind = int(r.Selection.StartRow), int(r.Selection.EndRow), int(r.Selection.StartCol), int(r.Selection.EndCol), r.Selection.Type
		rank = index
	}
	if kind == 0 || rank < s || rank > e {
		return 0, 0, false
	}
	end = rowEnd
	switch kind {
	case 1:
		if rank == s {
			start = sc
		}
		if rank == e {
			end = ec
		}
	case 3:
		start, end = sc, ec
	}
	return start, max(start, end), true
}

// The accessible text exposes complete composed rows, even when the viewport clips their right edge.
// Resident endpoints are absolute store rows and display columns; windowed accessibility ranges are row-local UTF-16.
func (p *pane) accessibleSelectionAt(text string, columns columnOffsets, index, rank int) (start, end int, ok bool) {
	if p.semantics != nil {
		first, last, selected := p.selectionAt(index, rank, len(columns)-1)
		if !selected {
			return 0, 0, false
		}
		return utf8.RuneCountInString(text[:columns.byteAt(first)]), utf8.RuneCountInString(text[:columns.byteAt(last)]), true
	}
	for _, selection := range p.window.AccessibilityRanges {
		if p.anchor+int(selection.Row) == rank {
			if !ok {
				start = characterOffset(text, selection.StartUtf16)
			}
			end = characterOffset(text, selection.EndUtf16)
			ok = true
		}
	}
	return start, end, ok
}

func (p *pane) drawGutter(cr *cairo.Context, row protocol.WindowRow, twist gutterTwist, textX int, y float64, cursorline bool, bg, fg uint32) (foldCell, paintedTwist) {
	g, f := p.gutter, p.frontend
	if textX <= 0 {
		return foldCell{}, paintedTwist{}
	}
	lineColor := f.fixtureColor(themeGutterFG, fg)
	if cursorline {
		lineColor = f.fixtureColor(themeGutterCurrent, fg)
	}
	reviewMark := g.ReviewMarks[row.ID]
	numberCells := max(int(g.LineNumberWidth)-1, 0)
	if row.Kind == protocol.WindowRowVirtualLine && reviewMark == protocol.GutterReviewRemoved && numberCells > 0 && g.LineNumberStyle != 3 {
		x := float64((numberCells - 1) * f.cellWidth)
		p.showLabel(cr, "−", f.fixtureColor(themeGitDeleted, lineColor), x, y, textX-int(x))
	}
	if !sourceGutterRow(row) || row.Kind == protocol.WindowRowWrapContinuation {
		return foldCell{}, p.paintTwist(cr, twist, twistCell(g, foldCell{}, false, textX, f.cellWidth), y, bg, fg)
	}
	if reviewMark == protocol.GutterReviewAdded {
		lineColor = f.fixtureColor(themeGitAdded, lineColor)
	}
	if numberCells > 0 && g.LineNumberStyle != 3 {
		label := gutterNumber(g.LineNumberStyle, row.BufferLine, g.CursorLine)
		x := max(numberCells-len(label), 0) * f.cellWidth
		p.showLabel(cr, label, lineColor, float64(x), y, min(textX-x, numberCells*f.cellWidth-x))
	}
	var entry protocol.GutterEntry
	if g.Resident != nil {
		entry, _ = g.EntryAt(int(row.BufferLine))
	} else {
		for _, candidate := range g.Entries {
			if candidate.BufferLine == row.BufferLine {
				entry = candidate
				break
			}
		}
	}
	mark, color := entry.SignText, entry.SignFG
	switch entry.SignType {
	case 1:
		mark, color = "+", f.fixtureColor(themeGitAdded, lineColor)
	case 2:
		mark, color = "~", f.fixtureColor(themeGitModified, lineColor)
	case 3, 9:
		mark, color = "−", f.fixtureColor(themeGitDeleted, lineColor)
	}
	fold, glyph := gutterFoldCell(g, row, entry, textX, f.cellWidth)
	mark, sign, cell := gutterSignPaint(g, fold, mark, twist.visible, textX, f.cellWidth)
	if mark != "" {
		if color == 0 {
			color = lineColor
		}
		p.showLabel(cr, mark, color, float64(sign.left), y, sign.right-sign.left)
	}
	if glyph != "" {
		p.showLabel(cr, glyph, f.fixtureColor(themeGutterFoldFG, lineColor), float64(fold.left), y, fold.right-fold.left)
	}
	return fold, p.paintTwist(cr, twist, cell, y, bg, fg)
}

// Measure and paint the same ink. Trailing sign padding is not a glyph and
// must not cause Pango to ellipsize a sign into its own reserved cell.
func gutterSignPaint(g protocol.Gutter, fold foldCell, mark string, authored bool, textX, cw int) (string, foldCell, foldCell) {
	mark = strings.TrimRight(mark, " ")
	markCells := uniseg.StringWidth(mark)
	var cell foldCell
	if authored {
		cell = twistCell(g, fold, markCells >= 2, textX, cw)
	}
	x := max(int(g.LineNumberWidth)-1, 0) * cw
	width := min(int(g.SignColWidth), 2) * cw
	if cell.right != 0 && cell.left == 0 {
		x += cw
		width -= cw
	}
	if width == 2*cw && markCells == 1 {
		x += cw
		width -= cw
	}
	return mark, foldCell{x, x + min(width, textX-x)}, cell
}

func (p *pane) paintTwist(cr *cairo.Context, twist gutterTwist, cell foldCell, y float64, bg, fg uint32) paintedTwist {
	if !twist.visible || cell.right == 0 {
		return paintedTwist{}
	}
	p.drawTwist(cr, twist, cell, y, bg, fg)
	painted := paintedTwist{cell: cell}
	if twist.actionable() {
		painted.head = twist.region
	}
	return painted
}

func (p *pane) twistHoverBasisChanged(window protocol.WindowContent, rows frame.Rows, gutter protocol.Gutter, reset bool) bool {
	return reset || p.top != p.shown.topRank ||
		window.Geometry.TotalRect != p.window.Geometry.TotalRect || window.Geometry.TextRect != p.window.Geometry.TextRect ||
		!rows.SameRows(p.rows) || rows.Hidden().Digest() != p.rows.Hidden().Digest() ||
		gutter.Authorship != p.gutter.Authorship || gutter.LineNumberWidth != p.gutter.LineNumberWidth || gutter.SignColWidth != p.gutter.SignColWidth ||
		gutter.LineNumberWidth == 0 && (gutter.Resident != p.gutter.Resident || !slices.Equal(gutter.Entries, p.gutter.Entries))
}

func (p *pane) invalidateTwistHover() {
	p.twistHoverPending = true
	p.setTwistHover(false)
}

func (p *pane) twistHoverAt(x, y float64) bool {
	// A motion between publication and paint must not resurrect the old hint.
	return !p.twistHoverPending && p.drag.token == 0 && p.shown.twistAt(x, y).head.Unit != 0
}

func (p *pane) twistHoverTooltipAt(x, y float64) string {
	twist := p.shown.twistAt(x, y)
	if twist.head.Unit == 0 {
		return ""
	}
	if label := p.gutter.Authorship.UnitLabel(twist.head.Unit); label != "" {
		return label + " · Keep, Reject, Show Diff, Open · g. at the change"
	}
	return "Actions for this change · g. at the change"
}

func (p *pane) setTwistHover(hover bool) {
	tooltip := ""
	if hover {
		tooltip = "Actions for this change · g. at the change"
	}
	p.setTwistHoverState(hover, tooltip)
}

func (p *pane) setTwistHoverState(hover bool, tooltip string) {
	if hover == p.twistHover && tooltip == p.twistTooltip {
		return
	}
	p.twistHover = hover
	p.twistTooltip = tooltip
	if hover {
		p.view.SetCursorFromName("pointer")
		p.view.SetTooltipText(tooltip)
	} else {
		p.view.SetCursorFromName("default")
		p.view.SetTooltipText("")
	}
}

// Keep the chevron in its own cell, beside the sign column. An open fold
// keeps its target even when its cursor-dependent mark is not visible.
func gutterFoldCell(g protocol.Gutter, row protocol.WindowRow, entry protocol.GutterEntry, textX, cellWidth int) (foldCell, string) {
	if g.SignColWidth < 3 || row.Kind != protocol.WindowRowNormal && row.Kind != protocol.WindowRowFoldStart {
		return foldCell{}, ""
	}
	x := (max(int(g.LineNumberWidth)-1, 0) + int(g.SignColWidth) - 1) * cellWidth
	if x+cellWidth > textX {
		return foldCell{}, ""
	}
	cell := foldCell{left: x, right: x + cellWidth}
	switch {
	case entry.DisplayType == 1 || row.Kind == protocol.WindowRowFoldStart:
		return cell, "▸"
	case entry.DisplayType == 4:
		if row.BufferLine == g.CursorLine {
			return cell, "▾"
		}
		return cell, ""
	default:
		return foldCell{}, ""
	}
}

func gutterNumber(style byte, bufferLine, cursorLine uint32) string {
	if style == 2 || style == 0 && bufferLine != cursorLine {
		return strconv.FormatUint(uint64(max(bufferLine, cursorLine)-min(bufferLine, cursorLine)), 10)
	}
	return strconv.FormatUint(uint64(bufferLine)+1, 10)
}

func (p *pane) showLabel(cr *cairo.Context, text string, color uint32, x, y float64, width int) {
	if width <= 0 {
		return
	}
	l := p.view.CreatePangoLayout(text)
	l.SetFontDescription(p.frontend.font)
	l.SetSingleParagraphMode(true)
	l.SetWidth(width * pangoScale)
	l.SetEllipsize(pango.EllipsizeEnd)
	setSource(cr, color)
	cr.MoveTo(x, y)
	showLayout(cr, l)
}

func (p *pane) drawPaneLabel(cr *cairo.Context, w protocol.WindowContent, fg uint32, x, y float64, width int) {
	if w.ReviewSource.Ordinal == 0 {
		p.showLabel(cr, paneLabel(w), fg, x, y, width)
		return
	}
	f := p.frontend
	position := fmt.Sprintf("change %d of %d", w.ReviewSource.Ordinal, w.ReviewSource.Total)
	if len(position)*f.cellWidth > width/2 {
		position = fmt.Sprintf("%d/%d", w.ReviewSource.Ordinal, w.ReviewSource.Total)
	}
	positionWidth := min(max(0, width), len(position)*f.cellWidth)
	nameWidth := max(0, width-positionWidth-f.cellWidth)
	p.showLabel(cr, controlText(w.FileIdentity.Basename, w.FileIdentity.Directory), fg, x, y, nameWidth)
	p.showLabel(cr, position, f.fixtureColor(byte(generated.ColorRoleMinga), fg), x+float64(width-positionWidth), y, positionWidth)
}

func paneLabel(w protocol.WindowContent) string {
	file := w.FileIdentity
	if file.Basename == "" {
		return "[no file]"
	}
	if w.ReviewSource.Ordinal != 0 {
		return controlText(file.Basename, fmt.Sprintf("change %d of %d", w.ReviewSource.Ordinal, w.ReviewSource.Total), file.Directory)
	}
	if file.Qualifier != "" {
		return file.Qualifier + "/" + file.Basename
	}
	return file.Basename
}

func (p *pane) press(count, button, mods byte, x, y float64) {
	f, shown := p.frontend, p.shown
	if button == 0 && f.closeLocationDrawerOutside() {
		return
	}
	if shown.token == 0 || y < 0 {
		return
	}
	if y < float64(shown.textY) && shown.window.FileIdentity.Flags&protocol.FileIdentityLabelVisible != 0 {
		f.send(protocol.EncodeGUIFocusWindow(shown.window.ID, shown.window.AccessibilityGeneration))
		return
	}
	if y >= float64(shown.textEnd) {
		return
	}
	// The painted head owns the press, not the subsequent release. No
	// drag or deferred activation can borrow a later head at this point.
	if packet, claimed := shown.twistPacket(button, x, y); claimed {
		if packet != nil {
			f.send(packet)
		}
		return
	}
	if packet := shown.foldPacket(button, x, y); packet != nil {
		f.send(packet)
		return
	}
	const middleButton = 1 // GTK button 2, normalized to the wire's zero-based buttons.
	if button == middleButton {
		f.primaryPaste(shown.window.ID, shown.window.AccessibilityGeneration)
		return
	}
	x = max(x, float64(shown.gutter))
	if hit, ok := shown.hit(x, y, f.rowHeight); ok {
		const leftButton = 0
		if p.sendHit(hit, button, mods, protocol.MousePress, count, 0, 0, x, y) && button == leftButton {
			p.drag, p.dragButton = hit, button
		}
	}
}

func (p *pane) endDrag() {
	if p.drag.token != 0 {
		p.sendHit(p.drag, p.dragButton, 0, protocol.MouseRelease, 1, 0, 0, p.pointerX, p.pointerY)
		p.drag = textHit{}
	}
}

func (p *pane) sendHit(hit textHit, button, mods, event, clicks byte, sx, sy int8, x, y float64) bool {
	f, shown := p.frontend, p.shown
	row := uint16(clamp((shown.top+int(y))/f.rowHeight, 0, 65535))
	col := uint16(clamp((shown.left+int(x))/f.cellWidth, 0, 65535))
	return f.send(protocol.EncodeEditorTextEvent(shown.window.ID, hit.token, hit.index, hit.id, hit.offset, button, mods, event, clicks, sx, sy, row, col, protocol.NoTerminalCaretRow))
}

func (p presentedPane) foldPacket(button byte, x, y float64) []byte {
	if p.window.AccessibilityGeneration == 0 || p.rowHeight <= 0 || y < float64(p.textY) || y >= float64(p.textEnd) {
		return nil
	}
	index := int((y - float64(p.textY)) / float64(p.rowHeight))
	if index >= len(p.rows) {
		return nil
	}
	row := p.rows[index]
	if x < float64(row.fold.left) || x >= float64(row.fold.right) {
		return nil
	}
	if button == 2 { // GTK secondary button, normalized to the wire's zero-based buttons.
		return protocol.EncodeGUIActMenuFoldTarget(p.window.ID, p.window.AccessibilityGeneration, row.row.BufferLine)
	}
	return protocol.EncodeGUIFoldToggleAtLine(p.window.ID, p.window.AccessibilityGeneration, row.row.BufferLine)
}

func (p presentedPane) hit(x, y float64, rowHeight int) (textHit, bool) {
	if len(p.rows) == 0 || p.token == 0 || x < float64(p.gutter) {
		return textHit{}, false
	}
	index := clamp(int(math.Floor((y-float64(p.textY))/float64(rowHeight))), 0, len(p.rows)-1)
	row := p.rows[index]
	position := int(math.Round((x - float64(p.gutter) + float64(p.horizontal)) * float64(pangoScale)))
	start, trailing, _ := row.layout.XYToIndex(position, pangoScale)
	if position < 0 {
		start, trailing = 0, 0
	}
	start = clamp(start, 0, len(row.row.Text))
	offset := utf16Length(row.row.Text[:start])
	for range trailing {
		if start >= len(row.row.Text) {
			break
		}
		r, n := utf8.DecodeRuneInString(row.row.Text[start:])
		start += n
		offset++
		if r > 0xffff {
			offset++
		}
	}
	return textHit{p.token, uint32(row.index), row.row.ID, offset}, true
}

func utf16Length(s string) (n uint32) {
	for _, r := range s {
		n++
		if r > 0xffff {
			n++
		}
	}
	return n
}

func characterOffset(s string, units uint32) (n int) {
	for _, r := range s {
		width := uint32(1)
		if r > 0xffff {
			width = 2
		}
		if units < width {
			break
		}
		units -= width
		n++
	}
	return n
}

func (p *pane) rowLayout(row protocol.WindowRow, i int) (*pango.Layout, columnOffsets) {
	if previous := i + p.top - p.shown.topRank; previous >= 0 && previous < len(p.shown.rows) {
		old := p.shown.rows[previous]
		if row.ID == old.row.ID && row.ContentHash == old.row.ContentHash && row.ID != 0 {
			return old.layout, old.columns
		}
	}
	columns := textColumns(row.Text)
	layout := p.view.CreatePangoLayout(row.Text)
	layout.SetFontDescription(p.frontend.font)
	layout.SetSingleParagraphMode(true)
	styleRow(layout, columns, row)
	return layout, columns
}

type columnOffsets []int

func textColumns(s string) columnOffsets {
	columns := make(columnOffsets, 0, len(s)+1)
	g := uniseg.NewGraphemes(s)
	for g.Next() {
		start, _ := g.Positions()
		for range g.Width() {
			columns = append(columns, start)
		}
	}
	return append(columns, len(s))
}

func (o columnOffsets) byteAt(column int) int { return o[clamp(column, 0, len(o)-1)] }

func textCaret(layout *pango.Layout, columns columnOffsets, col int, shape byte, cellWidth float64) (x, width float64) {
	index := columns.byteAt(col)
	if shape == 1 {
		strong, _ := layout.CursorPos(index)
		return float64(strong.X()) / float64(pangoScale), 2
	}
	r := layout.IndexToPos(index)
	left := min(r.X(), r.X()+r.Width())
	advance := math.Abs(float64(r.Width())) / float64(pangoScale)
	if advance == 0 {
		advance = cellWidth
	}
	return float64(left)/float64(pangoScale) + float64(max(0, col-len(columns)+1))*cellWidth, advance
}

func fillTextRange(cr *cairo.Context, layout *pango.Layout, columns columnOffsets, color uint32, start, end int, x, y, cellWidth, height float64) {
	if end <= start {
		return
	}
	first, last := columns.byteAt(start), columns.byteAt(end)
	if last > first {
		setSource(cr, color)
		fillLayoutRange(cr, layout, first, last, x, y, height)
	}
	eol := len(columns) - 1
	if end > eol {
		cursor, _ := textCaret(layout, columns, eol, 0, cellWidth)
		fill(cr, color, x+cursor+float64(max(start, eol)-eol)*cellWidth, y, float64(end-max(start, eol))*cellWidth, height)
	}
}

func styleRow(layout *pango.Layout, columns columnOffsets, row protocol.WindowRow) {
	if len(row.Spans) == 0 {
		return
	}
	attrs := pango.NewAttrList()
	for _, span := range row.Spans {
		start, end := uint(columns.byteAt(int(span.StartCol))), uint(columns.byteAt(int(span.EndCol)))
		if start >= end {
			continue
		}
		add := func(a *pango.Attribute) { a.SetStartIndex(start); a.SetEndIndex(end); attrs.Insert(a) }
		if span.FG != 0 {
			add(pango.NewAttrForeground(rgb(span.FG)))
		}
		if span.Attrs&1 != 0 {
			add(pango.NewAttrWeight(pango.WeightBold))
		}
		if span.Attrs&2 != 0 {
			add(pango.NewAttrStyle(pango.StyleItalic))
		}
		if span.Attrs&4 != 0 {
			add(pango.NewAttrUnderline(pango.UnderlineSingle))
		}
		if span.Attrs&8 != 0 {
			add(pango.NewAttrStrikethrough(true))
		}
		if span.Attrs&16 != 0 {
			add(pango.NewAttrUnderline(pango.UnderlineError))
		}
	}
	layout.SetAttributes(attrs)
}

func setSource(cr *cairo.Context, color uint32) {
	cr.SetSourceRGB(float64(color>>16&255)/255, float64(color>>8&255)/255, float64(color&255)/255)
}

func clamp(n, lo, hi int) int { return min(max(n, lo), hi) }
