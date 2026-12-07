package main

import (
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

const reviewConfirmationMode = 11

type reviewConfirmationView struct {
	generation    uint32
	panel         *gtk.Box
	question      *gtk.Label
	buttons       map[string]*gtk.Button
	width, height int
}

func (f *frontend) minibufferAreaHeight() int {
	mini := f.scene.chrome[generated.OPGuiMinibuffer].Mini
	if !mini.Visible {
		return 0
	}
	if view := f.chromeView.confirmation; mini.Mode == reviewConfirmationMode && view != nil && view.generation == mini.Generation {
		return view.height
	}
	if newTaskPrompt(mini) {
		return newTaskHeight
	}
	return minibufferHeight
}

func (f *frontend) showReviewConfirmation(mini protocol.Minibuffer) {
	panel := gtk.NewBox(gtk.OrientationVertical, chromeGap)
	panel.AddCSSClass("minga-popover")
	question := tasksWrappedLabel(mini.Prompt + mini.Input)
	question.SetFocusable(true)
	question.SetMarginStart(chromeInset)
	question.SetMarginEnd(chromeInset)
	panel.Append(question)
	choices := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
	choices.SetMarginStart(chromeInset)
	choices.SetMarginEnd(chromeInset)
	buttons := make(map[string]*gtk.Button, len(mini.Items))
	for _, item := range mini.Items {
		button := actionButton(controlText(item.Annotation, item.Label), item.Description, func() { f.activateMiniItem(mini.Generation, item.ID) })
		button.AddCSSClass("minga-choice")
		if text, ok := button.Child().(*gtk.Label); ok && item.Annotation != "" {
			text.SetMarkup("<span font_family=\"monospace\" weight=\"bold\">" + markup(item.Annotation) + "</span>  " + markup(item.Label))
		}
		button.SetSizeRequest(-1, listingRowHeight)
		choices.Append(button)
		buttons[item.ID] = button
	}
	panel.Append(choices)
	_, questionHeight, _, _ := question.Measure(gtk.OrientationVertical, max(1, f.width-2*chromeInset))
	_, choiceHeight, _, _ := choices.Measure(gtk.OrientationVertical, max(1, f.width-2*chromeInset))
	height := min(max(0, f.height), questionHeight+choiceHeight+chromeGap)
	view := &reviewConfirmationView{generation: mini.Generation, panel: panel, question: question, buttons: buttons, width: f.width, height: height}
	f.chromeView.confirmation = view
	if height > 0 {
		f.place(panel, 0, max(0, f.height-height), f.width, height)
	}
	if yes := buttons["Yes"]; yes != nil && questionHeight+choiceHeight+chromeGap > height {
		yes.SetSensitive(false)
	}
}

func (v *reviewConfirmationView) visibility(id string) (question, choice bool) {
	if v == nil || !v.panel.Mapped() {
		return false, false
	}
	question = (tasksWitness{label: v.question, clip: &v.panel.Widget}).visible(v.panel, v.width, v.height)
	button := v.buttons[id]
	if button == nil || !button.Mapped() || !button.Sensitive() {
		return question, false
	}
	bounds, ok := button.ComputeBounds(v.panel)
	choice = ok && tasksFullyVisible(bounds.X(), bounds.Y(), bounds.Width(), bounds.Height(), float32(v.width), float32(v.height))
	return question, choice
}

// Affirmative consent requires the complete question and the actual choice to
// have been displayed for this confirmation. A visible No can always decline.
func reviewConfirmationPacket(mini protocol.Minibuffer, generation uint32, id string, questionVisible, choiceVisible bool) []byte {
	if !mini.Visible || mini.Mode != reviewConfirmationMode || mini.Generation != generation || generation == 0 || !choiceVisible || id == "Yes" && !questionVisible {
		return nil
	}
	for _, item := range mini.Items {
		if item.ID == id {
			return protocol.EncodeGUISemanticItemActivate(4, 1, generation, []byte(id))
		}
	}
	return nil
}

func (f *frontend) reviewConfirmationKey(r rune, mods byte, repeated bool) bool {
	mini := f.scene.chrome[generated.OPGuiMinibuffer].Mini
	if !mini.Visible || mini.Mode != reviewConfirmationMode || f.owner().Surface != 7 || mods & ^protocol.ModShift != 0 {
		return false
	}
	var id string
	switch r {
	case 'y', 'Y':
		id = "Yes"
	case 'n', 'N':
		id = "No"
	default:
		return false
	}
	if !repeated {
		f.activateMiniItem(mini.Generation, id)
	}
	return true
}
