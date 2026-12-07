package main

import (
	"fmt"
	"runtime"
	"slices"
	"strings"

	coreglib "github.com/diamondburned/gotk4/pkg/core/glib"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/diamondburned/gotk4/pkg/pango"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
	"github.com/rivo/uniseg"
)

// A measured variant includes the native button padding, not just its text.
type modelineVariant struct {
	widget gtk.Widgetter
	width  int
}

type modelineItem struct {
	segment          protocol.StatusSegment
	full, short      modelineVariant
	compact, dropped bool
}

func (item modelineItem) variant() modelineVariant {
	if item.compact {
		return item.short
	}
	return item.full
}

func modelineWidth(items []modelineItem) int {
	width, count := 0, 0
	for _, item := range items {
		if item.dropped {
			continue
		}
		width += item.variant().width
		count++
	}
	return width + max(0, count-1)*chromeGap
}

// The TUI fit is internal to its renderer and includes terminal cell spacing
// and hover reservations. Apply the same authored rank contract in native pixels.
// Echo reservation may drop optional facts, but cannot compact essentials.
func fitNativeModeline(items []modelineItem, budget, essentialBudget int) {
	var ranks []byte
	for _, item := range items {
		if rank := item.segment.Drop; rank != 0 && !slices.Contains(ranks, rank) {
			ranks = append(ranks, rank)
		}
	}
	slices.Sort(ranks)
	for _, rank := range ranks {
		if modelineWidth(items) <= budget {
			break
		}
		for i := range items {
			item := &items[i]
			if item.segment.Drop == rank {
				item.compact = item.segment.HasCompact
				item.dropped = !item.compact
			}
		}
	}
	if modelineWidth(items) > essentialBudget {
		for i := range items {
			if items[i].segment.Drop == 0 && items[i].segment.HasCompact {
				items[i].compact = true
			}
		}
	}
}

func modelineProtectedWidth(items []modelineItem) int {
	width, count := 0, 0
	for _, item := range items {
		if item.segment.Name != "mode" && item.segment.Name != "needs_you" {
			break
		}
		if !item.dropped {
			width += item.variant().width
			count++
		}
	}
	return width + max(0, count-1)*chromeGap
}

// Reserve the last notice recovery route, then combine it with More only
// when separate controls would displace the leading protected facts.
func fitModelineRow(items []modelineItem, budget, reserve, noticeMinimum, moreWidth int, pendingShort bool) (available int, overflow, combined bool) {
	essential := max(0, budget-noticeMinimum)
	fitNativeModeline(items, budget-reserve, essential)
	overflow = modelineWidth(items) > essential || pendingShort || noticeMinimum > budget
	if !overflow && slices.ContainsFunc(items, func(item modelineItem) bool {
		return item.dropped && strings.HasPrefix(item.segment.Name, "review_")
	}) {
		candidate := slices.Clone(items)
		fitNativeModeline(candidate, budget-reserve-moreWidth, essential-moreWidth)
		if modelineWidth(candidate) <= essential-moreWidth {
			copy(items, candidate)
			overflow = true
		}
	}
	if overflow {
		combined = noticeMinimum > 0 && essential-moreWidth < modelineProtectedWidth(items)
		if combined {
			essential = budget
		}
		modelinePrefix(items, max(0, essential-moreWidth))
		budget = max(0, budget-moreWidth)
	}
	if combined {
		return 0, overflow, combined
	}
	return max(0, min(reserve, budget-modelineWidth(items))), overflow, combined
}

// Overflow represents the entire suffix with More, never a partially clipped
// native action. Keep the order and compact choices made by fitting.
func modelinePrefix(items []modelineItem, budget int) {
	used, count := 0, 0
	for i := range items {
		item := &items[i]
		if item.dropped {
			continue
		}
		width := item.variant().width
		if count > 0 {
			width += chromeGap
		}
		used += width
		count++
		if used > budget {
			item.dropped = true
		}
	}
}

func modelineText(segment protocol.StatusSegment, compact bool) string {
	words := segment.Text
	if compact {
		words = segment.Compact
	}
	mark := ""
	if state, ok := generated.SpineStateFromWire(segment.State); ok {
		mark = state.Token().Glyph
	} else if segment.Name == "errors" {
		mark = "⊗"
	} else if segment.Name == "warnings" {
		mark = "⚠"
	}
	if mark == "" {
		return words
	}
	if words == "" {
		return mark
	}
	return mark + " " + words
}

func nativeAccessibleName(widget gtk.Widgetter, name string) {
	value := coreglib.NewValue(name)
	gtk.BaseWidget(widget).Accessible.UpdateProperty([]gtk.AccessibleProperty{gtk.AccessiblePropertyLabel}, []coreglib.Value{*value})
	runtime.KeepAlive(value)
}

func modelineLabel(text string) *gtk.Label {
	l := label(text)
	l.SetEllipsize(pango.EllipsizeNone)
	return l
}

func modelineMeasure(parent *gtk.Box, widget gtk.Widgetter) modelineVariant {
	parent.Append(widget)
	_, natural, _, _ := gtk.BaseWidget(widget).Measure(gtk.OrientationHorizontal, -1)
	parent.Remove(widget)
	return modelineVariant{widget, natural}
}

// Measure an actual shortened widget. Notices retain their leading result
// and trailing qualifier; pending keys retain their prefix. Never split a
// grapheme or let GtkFixed allocate the unbounded natural text width.
func fitModelineText(parent *gtk.Box, widget gtk.Widgetter, text string, limit int, setText func(string), middle bool) modelineVariant {
	setText(text)
	full := modelineMeasure(parent, widget)
	if full.width <= limit {
		return full
	}
	setText("…")
	if modelineMeasure(parent, widget).width > limit {
		return modelineVariant{}
	}
	bounds := []int{0}
	g := uniseg.NewGraphemes(text)
	for g.Next() {
		_, end := g.Positions()
		bounds = append(bounds, end)
	}
	count := len(bounds) - 1
	candidate := func(n int) string {
		if !middle {
			return text[:bounds[n]] + "…"
		}
		left := n / 2
		return text[:bounds[left]] + "…" + text[bounds[count-(n-left)]:]
	}
	lo, hi := 0, max(0, count-1)
	for lo < hi {
		mid := lo + (hi-lo+1)/2
		setText(candidate(mid))
		if modelineMeasure(parent, widget).width <= limit {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	setText(candidate(lo))
	return modelineMeasure(parent, widget)
}

func modelineNoticeTarget(status protocol.StatusBar, combined bool) string {
	if len(status.MessageActions) == 0 {
		return ""
	}
	if combined {
		return "inspect_modeline_notice:" + status.MessageActions[0].ID
	}
	return "notice_details:" + status.MessageActions[0].ID
}

func (f *frontend) modelineWidget(segment protocol.StatusSegment, compact bool, activate func()) gtk.Widgetter {
	text := modelineText(segment, compact)
	name := segment.Label
	if name == "" {
		name = modelineText(segment, false)
	}
	hint := controlText(name, segment.Key)
	var l *gtk.Label
	var widget gtk.Widgetter
	if segment.Command != "" {
		button := actionButton(text, hint, activate)
		l = button.Child().(*gtk.Label)
		if segment.Name == "mode" {
			button.AddCSSClass("mode-pill")
			if segment.BG != 0 {
				css := gtk.NewCSSProvider()
				css.LoadFromData(fmt.Sprintf("button { background-color: #%06x; }", segment.BG))
				button.StyleContext().AddProvider(css, 601)
			}
		}
		widget = button
	} else {
		l = modelineLabel(text)
		widget = l
	}
	l.SetSingleLineMode(true)
	l.SetEllipsize(pango.EllipsizeNone)
	var attrs strings.Builder
	if segment.FG != 0 {
		fmt.Fprintf(&attrs, " foreground=\"#%06x\"", segment.FG)
	}
	if segment.BG != 0 && segment.Name != "mode" {
		fmt.Fprintf(&attrs, " background=\"#%06x\"", segment.BG)
	}
	if segment.Attrs&1 != 0 {
		attrs.WriteString(` weight="bold"`)
	}
	if segment.Attrs&2 != 0 {
		attrs.WriteString(` underline="single"`)
	}
	if segment.Attrs&4 != 0 {
		attrs.WriteString(` style="italic"`)
	}
	l.SetMarkup("<span" + attrs.String() + ">" + markup(text) + "</span>")
	gtk.BaseWidget(widget).SetTooltipText(hint)
	return widget
}

// Publish the accessibility name on the mounted widget. Temporary measurement
// parents do not own its accessible context, and GtkButton supplies its own
// default label during rooting.
func appendModelineVariant(parent *gtk.Box, variant modelineVariant, name string) {
	parent.Append(variant.widget)
	if name == "" {
		name = gtk.BaseWidget(variant.widget).TooltipText()
	}
	// GTK names a labeled button through its label child. Give that
	// accessible object the authored explanation as well as the button.
	if button, ok := variant.widget.(*gtk.Button); ok {
		if child := button.Child(); child != nil {
			nativeAccessibleName(child, name)
		}
	}
	nativeAccessibleName(variant.widget, name)
}

func (f *frontend) showModeline(status protocol.StatusBar) {
	bar := gtk.NewBox(gtk.OrientationHorizontal, 0)
	bar.AddCSSClass("minga-modeline")
	row := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
	row.SetHExpand(true)
	inset(row)
	bar.Append(row)
	bar.SetSizeRequest(max(1, f.modelineWidth), modelineHeight)
	bar.SetOverflow(gtk.OverflowHidden)
	f.modelineLayer.Put(bar, 0, 0)
	nativeAccessibleName(bar, "Modeline")
	f.chromeView.modeline = bar
	owner := f.scene.inputTarget()
	// An old widget is never allowed to use a replacement bar's command,
	// including when a resize or focus transition rebuilds identical facts.
	live := func() bool { return f.chromeView.modeline == bar && f.scene.inputTarget() == owner }
	segments := make([]modelineItem, 0, len(status.Left)+len(status.Right))
	for _, cluster := range [][]protocol.StatusSegment{status.Left, status.Right} {
		for _, segment := range cluster {
			activate := func() {
				if live() {
					f.send(protocol.EncodeGUIExecuteCommand(segment.Command))
				}
			}
			item := modelineItem{segment: segment, full: modelineMeasure(row, f.modelineWidget(segment, false, activate))}
			if segment.HasCompact {
				item.short = modelineMeasure(row, f.modelineWidget(segment, true, activate))
			}
			segments = append(segments, item)
		}
	}
	// One expandable middle lane introduces at most two gaps in addition to
	// the gaps between chips. Reserve its boundary instead of clipping chips.
	budget := max(0, f.modelineWidth-2*chromeInset-2*chromeGap)
	pending := modelineVariant{}
	pendingShort := false
	if status.PendingKeys != "" {
		l := modelineLabel(status.PendingKeys)
		l.SetTooltipText(status.PendingKeys)
		color := f.fixtureColor(byte(generated.ColorRoleTextMuted), f.chromeView.modelFG)
		setText := func(text string) {
			l.SetMarkup(fmt.Sprintf(`<span foreground="#%06x" font_family="monospace">%s</span>`, color, markup(text)))
		}
		setText(status.PendingKeys)
		pending = modelineMeasure(row, l)
		if pending.width > budget/3 {
			pendingShort = true
			pending = fitModelineText(row, l, status.PendingKeys, budget/3, setText, false)
		}
		budget = max(0, budget-pending.width-chromeGap)
	}
	commandButton := func(text, hint, command string) *gtk.Button {
		return actionButton(text, hint, func() {
			if live() {
				f.send(protocol.EncodeGUIExecuteCommand(command))
			}
		})
	}
	message := modelineMeasure(row, modelineLabel(status.Message))
	// Match the echo boundary to the native modeline lane: larger than chip spacing.
	echoPadding := 2 * chromeGap
	dotWidth := 0
	var actions, keys []modelineVariant
	var details modelineVariant
	var noticeMessage *gtk.Button
	if status.Message != "" && len(status.MessageActions) > 0 && status.Review == nil {
		dotWidth = modelineMeasure(row, modelineLabel("·")).width
		target := modelineNoticeTarget(status, false)
		details = modelineMeasure(row, commandButton("Actions…", controlText(status.Message, "Inspect notice actions"), target))
		noticeMessage = commandButton(status.Message, status.Message, target)
		message = modelineMeasure(row, noticeMessage)
		for _, action := range status.MessageActions {
			hint := controlText(action.Label, action.Key)
			key := action.Key
			if key == "" {
				key = action.Label
			}
			actions = append(actions, modelineMeasure(row, commandButton(strings.TrimSpace(action.Key+" "+action.Label), hint, action.ID)))
			keys = append(keys, modelineMeasure(row, commandButton(key, hint, action.ID)))
		}
	}
	widthOf := func(variants []modelineVariant) int {
		width := 0
		for _, v := range variants {
			width += v.width + dotWidth + 2*chromeGap
		}
		return width
	}
	reserve := min(message.width+echoPadding, budget*34/100)
	if status.Message == "" {
		reserve = 0
	}
	noticeMinimum := 0
	if details.widget != nil {
		noticeMinimum = details.width + chromeGap
		reserve = max(noticeMinimum, min(message.width+widthOf(actions)+echoPadding, budget*75/100))
	}
	moreTarget := "inspect_modeline"
	moreHint := controlText("Inspect modeline", status.ModelineInspectionKey)
	moreButton := actionButton("More ›", moreHint, func() {
		if live() {
			f.send(protocol.EncodeGUIExecuteCommand(moreTarget))
		}
	})
	more := modelineMeasure(row, moreButton)
	if more.width > budget {
		moreButton.SetLabel("…")
		more = modelineMeasure(row, moreButton)
	}
	available, overflow, combined := fitModelineRow(segments, budget, reserve, noticeMinimum, more.width+chromeGap, pendingShort)
	if details.widget != nil && available < details.width+echoPadding {
		echoPadding = 0 // The existing smallest recovery route takes precedence over wider spacing.
	}
	available = max(0, available-echoPadding)
	if combined {
		moreTarget = modelineNoticeTarget(status, true)
		moreHint = "Inspect modeline and notice"
		moreButton.SetTooltipText(moreHint)
	}
	for _, item := range segments[:len(status.Left)] {
		if !item.dropped {
			appendModelineVariant(row, item.variant(), "")
		}
	}
	center := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
	center.SetHExpand(true)
	if !combined && status.Message != "" && available > 0 && echoPadding > 0 {
		center.SetMarginStart(chromeGap)
		center.SetMarginEnd(chromeGap)
	}
	row.Append(center)
	if combined {
		actions = nil
	} else if noticeMessage != nil {
		// Full answer, then all indivisible keys plus a middle-truncated
		// explanation, then the one whole Details route. The message itself
		// also opens that exact notice.
		if message.width+widthOf(actions) > available {
			actions = keys
		}
		fitted := fitModelineText(row, noticeMessage, status.Message, available-widthOf(actions), noticeMessage.SetLabel, true)
		if fitted.widget == nil {
			actions = []modelineVariant{details}
			fitted = fitModelineText(row, noticeMessage, status.Message, available-details.width-chromeGap, noticeMessage.SetLabel, true)
		}
		if fitted.widget != nil {
			appendModelineVariant(center, fitted, status.Message)
		}
		for i, action := range actions {
			if action.widget != details.widget && (fitted.widget != nil || i > 0) {
				center.Append(modelineLabel("·"))
			}
			appendModelineVariant(center, action, "")
		}
	} else if status.Message != "" && available > 0 {
		l := message.widget.(*gtk.Label)
		l.SetTooltipText(status.Message)
		if fitted := fitModelineText(row, l, status.Message, available, l.SetText, false); fitted.widget != nil {
			appendModelineVariant(center, fitted, status.Message)
		}
	}
	if pending.widget != nil {
		appendModelineVariant(row, pending, "Pending keys: "+status.PendingKeys)
	}
	for _, item := range segments[len(status.Left):] {
		if !item.dropped {
			appendModelineVariant(row, item.variant(), "")
		}
	}
	if overflow {
		appendModelineVariant(row, more, moreHint)
	}
}
