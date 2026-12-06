package main

import (
	"fmt"
	"reflect"
	"strconv"
	"strings"

	"github.com/diamondburned/gotk4/pkg/core/glib"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/diamondburned/gotk4/pkg/pango"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

const hoverFocusSurface = 12

// Render the BEAM's rich document and opaque offer links. The GTK scroll
// adjustment is presentation only; selection, keyboard actions and dismissal
// continue to be routed to the focused BEAM hover document.
func hoverMarkup(line protocol.RichLine, offer uint64) string {
	var out strings.Builder
	for _, segment := range line.Segments {
		text := markup(segment.Text)
		switch segment.Style {
		case 1, 7, 8, 9:
			text = "<b>" + text + "</b>"
		case 2:
			text = "<i>" + text + "</i>"
		case 3:
			text = "<b><i>" + text + "</i></b>"
		case 13:
			text = fmt.Sprintf(`<span foreground="#%06x">%s</span>`, segment.FG, text)
			if segment.Flags&1 != 0 {
				text = "<b>" + text + "</b>"
			}
			if segment.Flags&2 != 0 {
				text = "<i>" + text + "</i>"
			}
			if segment.Flags&4 != 0 {
				text = "<u>" + text + "</u>"
			}
		case 15:
			text = "<b>" + text + "</b>"
		}
		if offer != 0 && segment.LinkID >= 2 {
			text = fmt.Sprintf(`<a href="%d">%s</a>`, segment.LinkID, text)
		}
		out.WriteString(text)
	}
	return out.String()
}

func (f *frontend) showHover() {
	hover := f.scene.chrome[generated.OPGuiHoverPopup].Hover
	if !hover.Visible {
		return
	}
	action := f.scene.chrome[generated.OPGuiHoverAction].HoverAction
	view := gtk.NewScrolledWindow()
	view.AddCSSClass("minga-popover")
	view.AddCSSClass("minga-card")
	view.SetPolicy(gtk.PolicyNever, gtk.PolicyAutomatic)
	body := gtk.NewBox(gtk.OrientationVertical, 4)
	body.SetMarginTop(chromeInset)
	body.SetMarginBottom(chromeInset)
	inset(body)
	body.SetFocusable(true)
	view.SetChild(body)
	f.chromeView.hover, f.chromeView.hoverFocus = view, body
	live := func() bool {
		return f.chromeView.hover == view && action.Offer != 0 &&
			f.scene.chrome[generated.OPGuiHoverAction].HoverAction == action &&
			reflect.DeepEqual(f.scene.chrome[generated.OPGuiHoverPopup].Hover, hover)
	}
	activate := func(id uint16) {
		if live() {
			f.send(protocol.EncodeGUIHoverOpenAction(action.Offer, id))
		}
	}
	var lines []gtk.Widgetter
	for _, line := range hover.Lines {
		var widget gtk.Widgetter
		var l *gtk.Label
		// A whole authored link row is an indivisible native action. GtkLabel
		// hyperlinks only hit their text runs and are not exposed as separate
		// AT-SPI action objects. A wrapped button gives the entire row the
		// same exact offer/action without interpreting its words.
		if action.Offer != 0 && len(line.Segments) == 1 && line.Segments[0].LinkID >= 2 {
			segment := line.Segments[0]
			button := actionButton(segment.Text, "", func() { activate(segment.LinkID) })
			l = button.Child().(*gtk.Label)
			color := f.fixtureColor(byte(generated.ColorRoleFocus), f.chromeView.popupFG)
			l.SetMarkup(fmt.Sprintf(`<span foreground="#%06x"><u>%s</u></span>`, color, hoverMarkup(line, 0)))
			if segment.Style == 15 {
				button.AddCSSClass("selected")
			}
			widget = button
		} else {
			l = modelineLabel("")
			l.SetMarkup(hoverMarkup(line, action.Offer))
			l.ConnectActivateLink(func(uri string) bool {
				id, err := strconv.ParseUint(uri, 10, 16)
				if err == nil && id >= 2 {
					activate(uint16(id))
				}
				return true
			})
			widget = l
		}
		l.SetXAlign(0)
		l.SetSingleLineMode(false)
		l.SetEllipsize(pango.EllipsizeNone)
		l.SetWrap(true)
		l.SetWrapMode(pango.WrapWordChar)
		lines = append(lines, widget)
		body.Append(widget)
	}
	if action.Offer != 0 && action.OpenLabel != "" {
		body.Append(actionButton(controlText(action.OpenLabel, action.OpenKey), action.OpenKey, func() {
			if live() {
				f.send(protocol.EncodeGUIHoverOpenAction(action.Offer, 0))
			}
		}))
	}
	if action.Offer != 0 && action.Actions {
		body.Append(actionButton("Actions · g.", "Actions · g.", func() {
			if live() {
				f.send(protocol.EncodeGUIHoverOpenAction(action.Offer, 1))
			}
		}))
	}
	width := min(560, max(1, f.width-2*chromeInset))
	// Measure wrapped labels at the actual document width. GTK's scrolling
	// viewport bounds the full document without truncating any fact.
	inner := max(1, width-4*chromeInset)
	_, height, _, _ := body.Measure(gtk.OrientationVertical, inner)
	height = min(max(1, height), max(1, (f.height-f.nativeFooterHeight())/2))
	x := min(int(hover.AnchorCol)*f.cellWidth, max(0, f.width-width))
	bottom := max(0, f.height-f.nativeFooterHeight())
	y := (int(hover.AnchorRow) + 1) * f.rowHeight
	if y+height > bottom {
		y = max(0, int(hover.AnchorRow)*f.rowHeight-height)
	}
	adjustment := view.VAdjustment()
	applied := false
	restore := func() {
		glib.IdleAdd(func() {
			if applied || f.chromeView.hover != view || len(lines) == 0 || adjustment.PageSize() <= 0 {
				return
			}
			// The BEAM's row offset indexes document lines, not pixels. Wait
			// for the scroll viewport and wrapped labels to be allocated.
			row := min(int(hover.ScrollOffset), len(lines)-1)
			label := gtk.BaseWidget(lines[row])
			_, offset, ok := label.TranslateCoordinates(body, 0, 0)
			if ok && label.Height() > 0 && (row == 0 || offset > 0) {
				applied = true
				adjustment.SetValue(offset)
			}
		})
	}
	view.ConnectMap(restore)
	adjustment.ConnectChanged(restore)
	f.place(view, x, y, width, height)
}
