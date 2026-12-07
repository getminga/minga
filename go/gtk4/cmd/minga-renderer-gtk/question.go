package main

import (
	"fmt"
	"reflect"

	coreglib "github.com/diamondburned/gotk4/pkg/core/glib"
	"github.com/diamondburned/gotk4/pkg/gdk/v4"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
	"github.com/rivo/uniseg"
)

const (
	questionChoose = iota
	questionStep
	questionSubmit
	questionDecline
	questionLater
	questionPreviousRow
	questionNextRow
	questionType
	questionConfirm
)

func (s scene) questionFocused() bool {
	owner := s.chrome[generated.OPGuiFocusOwner].FocusOwner
	chat := s.chrome[generated.OPGuiAgentChat].AgentChat
	return owner.Surface == 2 && owner.Responder == 0 && !chat.InputFocused && chat.Question != nil && chat.Question.Focused
}

// The card is a separate native aperture immediately above the prompt. Only
// its question and answer rows scroll; the header, steps and footer stay put.
// The outer clip can contain even the pinned chrome at extreme split sizes.
type questionView struct {
	clip, scroll, typedScroll   *gtk.ScrolledWindow
	queueClip                   *gtk.ScrolledWindow
	queueLabel                  *gtk.Label
	panel, header, body, footer *gtk.Box
	rows                        []gtk.Widgetter
	typedLabel, title           *gtk.Label
	needsColor                  uint32
	cursorByte                  int
	preedit                     string
	model, painted              *protocol.QuestionCard
	revision                    uint64
	width, heightPixels         int
	reveal                      bool
	clock                       *gdk.FrameClock
	paint                       coreglib.SignalHandle
}

func newQuestionScroll(child gtk.Widgetter, horizontal gtk.PolicyType) *gtk.ScrolledWindow {
	scroll := gtk.NewScrolledWindow()
	scroll.SetPolicy(horizontal, gtk.PolicyAutomatic)
	scroll.SetOverlayScrolling(false)
	scroll.SetPropagateNaturalHeight(true)
	viewport := gtk.NewViewport(scroll.HAdjustment(), scroll.VAdjustment())
	viewport.SetScrollToFocus(false)
	viewport.SetChild(child)
	scroll.SetChild(viewport)
	return scroll
}

func newQuestionView() *questionView {
	ui := &questionView{
		panel:  gtk.NewBox(gtk.OrientationVertical, 4),
		header: gtk.NewBox(gtk.OrientationVertical, 3),
		body:   gtk.NewBox(gtk.OrientationVertical, 3),
		footer: gtk.NewBox(gtk.OrientationVertical, 3),
	}
	ui.panel.AddCSSClass("minga-popover")
	ui.panel.AddCSSClass("minga-question-card")
	inset(ui.panel)
	ui.scroll = newQuestionScroll(ui.body, gtk.PolicyNever)
	ui.scroll.SetVExpand(true)
	ui.panel.Append(ui.header)
	ui.panel.Append(ui.scroll)
	ui.panel.Append(ui.footer)
	ui.clip = newQuestionScroll(ui.panel, gtk.PolicyExternal)
	ui.clip.SetPropagateNaturalHeight(false)
	ui.clip.SetFocusable(true)
	ui.queueLabel = conversationText("")
	ui.queueLabel.AddCSSClass("muted")
	queue := gtk.NewBox(gtk.OrientationVertical, 0)
	queue.AddCSSClass("minga-popover")
	inset(queue)
	queue.Append(ui.queueLabel)
	ui.queueClip = newQuestionScroll(queue, gtk.PolicyExternal)
	ui.queueClip.SetPropagateNaturalHeight(false)
	ui.queueClip.SetVisible(false)
	ui.clip.ConnectMap(func() {
		if clock, ok := ui.clip.FrameClock().(*gdk.FrameClock); ok {
			ui.clock = clock
			ui.paint = clock.ConnectAfterPaint(ui.afterPaint)
		}
	})
	ui.clip.ConnectUnmap(func() {
		if ui.clock != nil {
			ui.clock.HandlerDisconnect(ui.paint)
			ui.clock = nil
		}
		ui.painted = nil
		ui.reveal = true
	})
	return ui
}

func (c *conversationView) updateQuestion(f *frontend, card *protocol.QuestionCard) {
	if card == nil {
		if c.question != nil {
			f.overlays.Remove(c.question.clip)
			f.overlays.Remove(c.question.queueClip)
			c.question = nil
		}
		return
	}
	if c.question == nil {
		c.question = newQuestionView()
		f.overlays.Put(c.question.clip, 0, 0)
		f.overlays.Put(c.question.queueClip, 0, 0)
	}
	c.question.update(f, card, c.colors[3])
	if c.question.queueLabel.Text() != card.QueueNote {
		c.question.queueLabel.SetText(card.QueueNote)
	}
}

func (ui *questionView) height(width, available int) int {
	_, natural, _, _ := ui.panel.Measure(gtk.OrientationVertical, width)
	height := min(available, natural)
	if ui.width != width || ui.heightPixels != height {
		ui.width, ui.heightPixels = width, height
		ui.reveal = true
	}
	return height
}

func questionClear(box *gtk.Box) {
	for child := box.FirstChild(); child != nil; child = box.FirstChild() {
		box.Remove(child)
	}
}

func questionFlow() *gtk.FlowBox {
	flow := gtk.NewFlowBox()
	flow.SetSelectionMode(gtk.SelectionNone)
	flow.SetMinChildrenPerLine(1)
	flow.SetMaxChildrenPerLine(16)
	flow.SetColumnSpacing(3)
	flow.SetRowSpacing(2)
	return flow
}

func (ui *questionView) button(f *frontend, text, hint string, action, index int) *gtk.Button {
	button := gtk.NewButtonWithLabel(text)
	button.SetFocusOnClick(false)
	button.SetTooltipText(hint)
	model := ui.model
	revision := ui.revision
	packet := protocol.EncodeGUIAgentQuestionAction(model.Offer, model.Step, action, index)
	button.ConnectClicked(func() {
		if conversation := f.chromeView.conversation; conversation != nil && conversation.question == ui &&
			ui.revision == revision && ui.painted == ui.model && ui.buttonVisible(button) {
			f.send(packet)
		}
	})
	return button
}

func (ui *questionView) buttonVisible(button *gtk.Button) bool {
	if !button.Mapped() || !button.IsAncestor(ui.clip) {
		return false
	}
	for _, scroll := range []*gtk.ScrolledWindow{ui.clip, ui.scroll, ui.typedScroll} {
		if scroll != nil && button.IsAncestor(scroll) {
			viewport := gtk.BaseWidget(scroll.Child())
			bounds, ok := button.ComputeBounds(viewport)
			if !ok || bounds.X() >= float32(viewport.Width()) || bounds.Y() >= float32(viewport.Height()) ||
				bounds.X()+bounds.Width() <= 0 || bounds.Y()+bounds.Height() <= 0 {
				return false
			}
		}
	}
	return true
}

func (ui *questionView) update(f *frontend, card *protocol.QuestionCard, needsColor uint32) {
	// Preserve the scroll aperture across projection changes. Only reveal the
	// selection again when its geometry or the committed target changes.
	old := ui.model
	if ui.title != nil && ui.needsColor != needsColor {
		ui.title.SetMarkup(conversationColored("◉ Minga asks", needsColor, false))
	}
	ui.needsColor = needsColor
	if reflect.DeepEqual(old, card) {
		return
	}
	if old != nil {
		// Text edits and queued-message changes don't remount the options
		// or reset a reader's scroll position.
		previous := *old
		previous.Typed, previous.Cursor, previous.QueueNote = card.Typed, card.Cursor, card.QueueNote
		if reflect.DeepEqual(&previous, card) {
			ui.model = card
			ui.reveal = ui.reveal || old.Typed != card.Typed || old.Cursor != card.Cursor
			ui.updateTyped(f.input.preedit)
			return
		}
	}
	ui.reveal = ui.reveal || old == nil || old.Offer != card.Offer || old.Step != card.Step ||
		old.Highlight != card.Highlight || old.Focused != card.Focused || old.Editing != card.Editing ||
		old.Typed != card.Typed || old.Cursor != card.Cursor
	if old == nil || old.Offer != card.Offer || old.Step != card.Step {
		ui.scroll.VAdjustment().SetValue(0)
	}
	ui.model = card
	ui.revision++
	questionClear(ui.header)
	questionClear(ui.body)
	questionClear(ui.footer)
	ui.rows = nil
	ui.typedLabel, ui.typedScroll = nil, nil
	ui.preedit = ""

	title := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
	name := conversationText("")
	name.SetMarkup(conversationColored("◉ Minga asks", needsColor, false))
	ui.title = name
	title.Append(name)
	if card.Step < len(card.Steps) {
		header := conversationText("· " + card.Steps[card.Step].Header)
		header.AddCSSClass("muted")
		title.Append(header)
	}
	multiple := len(card.Steps) > 1
	if multiple {
		position := "Submit"
		if card.Step < len(card.Steps) {
			position = fmt.Sprintf("%d of %d", card.Step+1, len(card.Steps))
		}
		status := label(position)
		status.AddCSSClass("muted")
		title.Append(status)
	}
	ui.header.Append(title)
	if multiple {
		steps := questionFlow()
		for i, step := range card.Steps {
			mark := "○"
			if step.Answered {
				mark = "✓"
			}
			button := ui.button(f, "", "Go to question", questionStep, i)
			button.SetChild(conversationText(mark + " " + step.Header))
			if i == card.Step {
				button.AddCSSClass("selected")
			}
			steps.Append(button)
		}
		submitStep := ui.button(f, "Submit", "Go to Submit", questionStep, len(card.Steps))
		if card.Step == len(card.Steps) {
			submitStep.AddCSSClass("selected")
		}
		steps.Append(submitStep)
		ui.header.Append(steps)
	}
	ui.header.Append(gtk.NewSeparator(gtk.OrientationHorizontal))

	if card.Step < len(card.Steps) {
		prompt := conversationText(card.Prompt)
		prompt.AddCSSClass("question-prompt")
		ui.body.Append(prompt)
		for i, option := range card.Options {
			row := ui.optionRow(f, i, option)
			ui.rows = append(ui.rows, row)
			ui.body.Append(row)
		}
		row := ui.typedRow(f)
		ui.rows = append(ui.rows, row)
		ui.body.Append(row)
		ui.updateTyped(f.input.preedit)
	} else {
		ui.body.Append(conversationText(card.SubmitLabel))
	}
	ui.buildFooter(f)
}

func questionNumber(i int) *gtk.Label {
	number := label(fmt.Sprintf("%d", i+1))
	number.SetWidthChars(2)
	number.SetVAlign(gtk.AlignStart)
	number.AddCSSClass("muted")
	return number
}

func (ui *questionView) optionRow(f *frontend, i int, option protocol.QuestionOption) *gtk.Button {
	row := gtk.NewBox(gtk.OrientationHorizontal, 4)
	row.Append(questionNumber(i))
	if ui.model.MultiSelect {
		mark := "☐"
		if option.Checked {
			mark = "☑"
		}
		checkbox := label(mark)
		checkbox.SetVAlign(gtk.AlignStart)
		row.Append(checkbox)
	}
	words := gtk.NewBox(gtk.OrientationVertical, 1)
	words.SetHExpand(true)
	name := conversationText("")
	text := "<b>" + markup(option.Label) + "</b>"
	if option.Recommended {
		text += ` <span size="small" alpha="80%">Recommended</span>`
	}
	name.SetMarkup(text)
	words.Append(name)
	if option.Description != "" {
		description := conversationText(option.Description)
		description.AddCSSClass("muted")
		words.Append(description)
	}
	row.Append(words)
	button := ui.button(f, "", fmt.Sprintf("%d", i+1), questionChoose, i)
	button.SetChild(row)
	button.AddCSSClass("question-option")
	if i == ui.model.Highlight {
		button.AddCSSClass("selected")
	}
	return button
}

func (ui *questionView) typedRow(f *frontend) *gtk.Box {
	i := len(ui.model.Options)
	row := gtk.NewBox(gtk.OrientationHorizontal, 4)
	number := ui.button(f, "", "i · Type an answer", questionType, i)
	number.SetChild(questionNumber(i))
	number.SetVAlign(gtk.AlignStart)
	row.Append(number)
	if ui.model.MultiSelect {
		spacer := label("☐")
		spacer.SetOpacity(0)
		row.Append(spacer)
	}
	ui.typedLabel = conversationText("")
	field := ui.button(f, "", "i · Type an answer", questionType, i)
	field.SetChild(ui.typedLabel)
	field.AddCSSClass("question-typed")
	field.SetVAlign(gtk.AlignStart)
	ui.typedScroll = newQuestionScroll(field, gtk.PolicyNever)
	_, lineHeight := ui.typedLabel.CreatePangoLayout("M").PixelSize()
	ui.typedScroll.SetMaxContentHeight(6*lineHeight + 4)
	ui.typedScroll.SetHExpand(true)
	row.Append(ui.typedScroll)
	if i == ui.model.Highlight {
		row.AddCSSClass("selected")
	}
	return row
}

// The wire cursor counts graphemes, not runes or bytes. Keep the complete
// underlying answer visible without letting GTK edit the committed buffer.
func questionTypedMarkup(card *protocol.QuestionCard, preedit string) (string, int) {
	if !card.Editing || !card.Focused {
		if card.Typed == "" {
			return `<span alpha="60%">Type an answer…</span>`, 0
		}
		return markup(card.Typed), 0
	}
	g := uniseg.NewGraphemes(card.Typed)
	at := 0
	for i := 0; i < card.Cursor && g.Next(); i++ {
		_, at = g.Positions()
	}
	return markup(card.Typed[:at]) + "<u>" + markup(preedit) + "</u>│" + markup(card.Typed[at:]), at + len(preedit)
}

func (ui *questionView) updateTyped(preedit string) {
	if ui.typedLabel == nil {
		return
	}
	text, cursor := questionTypedMarkup(ui.model, preedit)
	ui.cursorByte = cursor
	if ui.preedit != preedit {
		ui.reveal = true
	}
	ui.preedit = preedit
	ui.typedLabel.SetMarkup(text)
}

func (ui *questionView) buildFooter(f *frontend) {
	card := ui.model
	ui.footer.Append(gtk.NewSeparator(gtk.OrientationHorizontal))
	actions := questionFlow()
	add := func(label string, action, index int) {
		actions.Append(ui.button(f, label, label, action, index))
	}
	if card.Step < len(card.Steps) {
		if card.Editing {
			keep := "↩ Keep"
			if len(card.Steps) == 1 {
				keep = "↩ Send"
			}
			add(keep, questionConfirm, 0)
			add("esc Options", questionLater, 0)
		} else {
			if len(card.Options) > 0 {
				verb := "Choose"
				if card.MultiSelect {
					verb = "Tick"
				}
				keys := "1 " + verb
				if len(card.Options) > 1 {
					keys = fmt.Sprintf("1–%d %s", len(card.Options), verb)
				}
				add(keys, questionChoose, card.Highlight)
			}
			if card.MultiSelect {
				add("space Tick", questionChoose, card.Highlight)
				if len(card.Steps) > 1 {
					add("↩ Confirm", questionConfirm, 0)
				}
			} else {
				add("↩ Choose", questionConfirm, 0)
			}
			add("k ↑ Move", questionPreviousRow, 0)
			add("j ↓ Move", questionNextRow, 0)
			add("i Type", questionType, len(card.Options))
		}
	}
	if len(card.Steps) > 1 {
		count := len(card.Steps) + 1 // includes Submit
		add("⇧Tab Previous", questionStep, (card.Step+count-1)%count)
		add("Tab Next", questionStep, (card.Step+1)%count)
	}
	if !card.Editing {
		add("n Don't answer", questionDecline, 0)
		add("esc Later", questionLater, 0)
	}
	if card.SubmitLabel != "" {
		action := questionSubmit
		if len(card.Steps) == 1 {
			action = questionConfirm
		}
		submit := ui.button(f, card.SubmitLabel, "↩", action, 0)
		submit.AddCSSClass("minga-choice")
		actions.Append(submit)
	}
	ui.footer.Append(actions)
}

func (ui *questionView) afterPaint() {
	ui.painted = ui.model
	if !ui.reveal || ui.model == nil || ui.scroll.VAdjustment().PageSize() <= 0 {
		return
	}
	ui.reveal = false
	if ui.model.Editing && ui.model.Focused && ui.typedLabel != nil {
		// Keep the caret's wrapped line in the six-line field, then reveal
		// that field as a whole in the outer question scroller.
		caret := ui.typedLabel.Layout().IndexToPos(ui.cursorByte)
		_, y := ui.typedLabel.LayoutOffsets()
		from := float64(y) + float64(caret.Y())/float64(pangoScale)
		to := from + float64(caret.Height())/float64(pangoScale)
		questionReveal(ui.typedScroll.VAdjustment(), from, to)
	}
	if i := ui.model.Highlight; ui.model.Step < len(ui.model.Steps) && i >= 0 && i < len(ui.rows) {
		if bounds, ok := gtk.BaseWidget(ui.rows[i]).ComputeBounds(ui.body); ok {
			questionReveal(ui.scroll.VAdjustment(), float64(bounds.Y()), float64(bounds.Y()+bounds.Height()))
		}
	}
}

func questionReveal(adjustment *gtk.Adjustment, top, bottom float64) {
	current, page := adjustment.Value(), adjustment.PageSize()
	// If a single row is taller than the aperture, reveal its start; the
	// native scrollbar still allows reading the rest of that row.
	if top < current || bottom-top > page {
		adjustment.SetValue(top)
	} else if bottom > current+page {
		adjustment.SetValue(bottom - page)
	}
}
