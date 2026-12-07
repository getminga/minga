package main

import (
	"fmt"
	"html"
	"reflect"
	"runtime"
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
			text = fmt.Sprintf(`<a href="%d" title="%s">%s</a>`, segment.LinkID, html.EscapeString(segment.Text), text)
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
	panel := gtk.NewBox(gtk.OrientationVertical, 4)
	panel.AddCSSClass("minga-popover")
	panel.AddCSSClass("minga-card")
	if hover.Focused {
		panel.AddCSSClass("minga-hover-focused")
	}
	card := gtk.NewBox(gtk.OrientationVertical, 4)
	card.SetMarginTop(chromeInset)
	card.SetMarginBottom(chromeInset)
	inset(card)
	card.SetVExpand(true)
	panel.Append(card)
	view := gtk.NewScrolledWindow()
	view.SetPolicy(gtk.PolicyNever, gtk.PolicyAutomatic)
	view.SetOverlayScrolling(false)
	view.SetVExpand(true)
	body := gtk.NewBox(gtk.OrientationVertical, 4)
	body.SetFocusable(true)
	view.SetChild(body)
	var guidance *gtk.Label
	if action.CloseDocument {
		hint := "Focused · j/k scroll"
		if action.DocumentLinks {
			hint += " · Tab/↩ link"
		}
		guidance = modelineLabel(hint)
		guidance.AddCSSClass("muted")
		card.Append(guidance)
	}
	card.Append(view)
	f.chromeView.hover, f.chromeView.hoverFocus, f.chromeView.hoverScroll = panel, body, view
	live := func() bool {
		return f.chromeView.hover == panel && action.Offer != 0 &&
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
		if line.LineType == 6 {
			separator := gtk.NewSeparator(gtk.OrientationHorizontal)
			body.Append(separator)
			lines = append(lines, separator)
			continue
		}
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
		for _, segment := range line.Segments {
			if segment.Style == 15 {
				accessible := gtk.BaseWidget(widget).Accessible
				value := glib.NewValue(int32(1))
				accessible.UpdateState([]gtk.AccessibleState{gtk.AccessibleStateSelected}, []glib.Value{*value})
				description := glib.NewValue("Selected link: " + segment.Text)
				accessible.UpdateProperty([]gtk.AccessibleProperty{gtk.AccessiblePropertyDescription}, []glib.Value{*description})
				runtime.KeepAlive(value)
				runtime.KeepAlive(description)
				break
			}
		}
		body.Append(widget)
	}
	footer := gtk.NewBox(gtk.OrientationHorizontal, 4)
	footer.SetHAlign(gtk.AlignEnd)
	addAction := func(id uint16, label, key string) {
		button := actionButton(controlText(label, key), key, func() { activate(id) })
		button.AddCSSClass("minga-hover-action")
		footer.Append(button)
	}
	if action.Offer != 0 {
		if action.OpenLabel != "" {
			addAction(0, action.OpenLabel, action.OpenKey)
		}
		if action.FocusDocument {
			addAction(protocol.HoverActionFocus, "Focus", "K")
		}
		if action.CopyDocument {
			addAction(protocol.HoverActionCopy, "Copy", "y")
		}
		if action.CloseDocument {
			addAction(protocol.HoverActionClose, "Close", "q/Esc")
		}
		if action.Actions {
			addAction(1, "Actions", action.ActionsKey)
		}
	}
	_, naturalWidth, _, _ := body.Measure(gtk.OrientationHorizontal, -1)
	_, footerWidth, _, _ := footer.Measure(gtk.OrientationHorizontal, -1)
	hintWidth := 0
	if guidance != nil {
		_, hintWidth, _, _ = guidance.Measure(gtk.OrientationHorizontal, -1)
	}
	width := min(480, max(naturalWidth, footerWidth, hintWidth)+2*chromeInset+12, max(1, f.width-2*chromeInset))
	// The document scrolls independently of its persistent guidance and actions.
	inner := max(1, width-2*chromeInset-12)
	_, height, _, _ := body.Measure(gtk.OrientationVertical, inner)
	height += 2 * chromeInset
	if guidance != nil {
		_, hintHeight, _, _ := guidance.Measure(gtk.OrientationVertical, inner)
		height += hintHeight + 4
	}
	if footer.FirstChild() != nil {
		card.Append(footer)
		_, footerHeight, _, _ := footer.Measure(gtk.OrientationVertical, max(inner, footerWidth))
		height += footerHeight + 4
	}
	height = min(max(1, height), 320, max(1, (f.height-f.nativeFooterHeight())/2))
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
			if applied || f.chromeView.hover != panel || len(lines) == 0 || adjustment.PageSize() <= 0 {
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
	f.place(panel, x, y, width, height)
}
