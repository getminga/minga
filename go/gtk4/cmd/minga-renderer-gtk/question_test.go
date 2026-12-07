package main

import (
	"bytes"
	"strings"
	"testing"

	"github.com/diamondburned/gotk4/pkg/core/glib"
	"github.com/diamondburned/gotk4/pkg/gdk/v4"
	"github.com/diamondburned/gotk4/pkg/gio/v2"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
	"github.com/rivo/uniseg"
)

func TestQuestionCardTypedCursorUsesGraphemeOffset(t *testing.T) {
	card := protocol.QuestionCard{Focused: true, Editing: true, Typed: "e\u0301👩‍💻<&", Cursor: 2}
	text, cursor := questionTypedMarkup(&card, "字")
	if text != "e\u0301👩‍💻<u>字</u>│&lt;&amp;" || cursor != len("e\u0301👩‍💻字") {
		t.Fatalf("typed markup = %q, caret byte %d", text, cursor)
	}
	card.Focused = false
	if text, _ := questionTypedMarkup(&card, "字"); text != "e\u0301👩‍💻&lt;&amp;" {
		t.Fatalf("parked question retained a caret or IM preedit: %q", text)
	}
}

func TestQuestionCardInputKeepsTextAndHeldKeysOnTheirOffer(t *testing.T) {
	var packets [][]byte
	f := frontend{
		scene: scene{chrome: map[byte]protocol.ChromePayload{
			generated.OPGuiFocusOwner: {FocusOwner: generated.GuiFocusOwnerFields{Surface: 2}},
		}},
		send: func(packet []byte) bool { packets = append(packets, packet); return true },
	}
	commit := func(card protocol.QuestionCard, composer bool) {
		f.scene.chrome[generated.OPGuiAgentChat] = protocol.ChromePayload{AgentChat: protocol.AgentChat{
			Visible: true, Question: &card, InputFocused: composer, PromptVimMode: 1,
		}}
		f.input.transition(f.scene.inputTarget())
	}
	card := protocol.QuestionCard{Offer: 51, Focused: true, Steps: []protocol.QuestionStep{{Header: "Decision"}, {Header: "Next"}}}
	commit(card, false)
	if f.acceptsText() {
		t.Fatal("question option keys would be consumed by the IME")
	}
	card.Editing = true
	commit(card, false)
	if !f.acceptsText() {
		t.Fatal("typed question would not accept IM text")
	}
	binding := f.input.binding
	f.input.acquireKey(17)
	f.commitInputText(binding, "日本")
	card.Step++
	commit(card, false)
	f.commitInputText(binding, "旧")
	if repeated, crossed := f.input.acquireKey(17); !repeated || !crossed {
		t.Fatal("held key could choose or edit a different question step")
	}
	if len(packets) != 1 || !bytes.Equal(packets[0], protocol.EncodePaste("日本")) {
		t.Fatalf("input method events crossed question steps: %x", packets)
	}
	card.Focused = false
	commit(card, true)
	if f.scene.questionFocused() || !f.acceptsText() {
		t.Fatal("parking question did not restore composer input")
	}
}

func TestQuestionCardNativeWrapScrollAndClick(t *testing.T) {
	if !nativeGTKTest(t) {
		return
	}
	app := gtk.NewApplication("dev.mingacode.QuestionCardTest", gio.ApplicationNonUnique)
	completed := false
	app.ConnectActivate(func() {
		window := gtk.NewApplicationWindow(app)
		window.SetDefaultSize(380, 420)
		var sent [][]byte
		f := &frontend{window: window, send: func(packet []byte) bool { sent = append(sent, packet); return true }}
		f.applyChromeTheme()
		ui := newQuestionView()
		f.chromeView.conversation = &conversationView{question: ui}
		window.SetChild(ui.clip)
		longLabel := strings.Repeat("Long option label ", 5)
		longDescription := strings.Repeat("The full description must remain readable at narrow widths. ", 10)
		card := &protocol.QuestionCard{Offer: 81, Focused: true, Step: 0,
			Steps:  []protocol.QuestionStep{{Header: "Scope"}, {Header: "Tests"}},
			Prompt: "How should we proceed?", Options: []protocol.QuestionOption{
				{Label: longLabel, Description: longDescription, Recommended: true},
				{Label: "Another option", Description: longDescription},
				{Label: "Final option", Description: "Keep this whole row in view."},
			}, Highlight: 2, SubmitLabel: "Submit · 0 of 2 answered",
		}
		ui.update(f, card, 0xef9f76)
		ui.clip.SetSizeRequest(380, 420)
		window.Present()
		clock, ok := window.FrameClock().(*gdk.FrameClock)
		if !ok {
			t.Error("question window has no frame clock")
			app.Quit()
			return
		}
		stage := 0
		queued := false
		var oldButton *gtk.Button
		clock.ConnectAfterPaint(func() {
			if queued || completed || ui.reveal || ui.painted != ui.model {
				return
			}
			queued = true
			glib.IdleAdd(func() {
				queued = false
				if stage == 0 {
					selected := ui.rows[2].(*gtk.Button)
					first := ui.rows[0].(*gtk.Button).Child().(*gtk.Box)
					words := first.LastChild().(*gtk.Box)
					name, detail := words.FirstChild().(*gtk.Label), words.LastChild().(*gtk.Label)
					if name.Text() != longLabel+" Recommended" || name.Layout().LineCount() <= 1 || detail.Text() != longDescription || detail.Layout().LineCount() <= 1 {
						t.Error("long question option label/description did not wrap in full")
					}
					adjustment := ui.scroll.VAdjustment()
					bounds, ok := selected.ComputeBounds(ui.body)
					if !ok || adjustment.Value() <= 0 || float64(bounds.Y()) < adjustment.Value()-1 || float64(bounds.Y()+bounds.Height()) > adjustment.Value()+adjustment.PageSize()+1 {
						t.Errorf("highlight not fully visible: top %.1f, page %.1f, row %v", adjustment.Value(), adjustment.PageSize(), bounds)
					}
					if !ui.buttonVisible(selected) {
						window.QueueDraw()
						return
					}
					selected.Emit("clicked")
					want := protocol.EncodeGUIAgentQuestionAction(81, 0, questionChoose, 2)
					if len(sent) != 1 || !bytes.Equal(sent[0], want) {
						t.Errorf("row click sent %x, expected %x", sent, want)
					}
					oldButton = selected
					next := *card
					next.Step, next.Highlight, next.Editing = 1, len(card.Options), true
					next.Typed = strings.Repeat("A typed answer wraps without truncation. ", 24)
					next.Cursor = uniseg.GraphemeClusterCount(next.Typed)
					ui.update(f, &next, 0xef9f76)
					oldButton.Emit("clicked")
					if len(sent) != 1 {
						t.Error("retired row click was sent to a new question step")
					}
					stage++
					window.QueueDraw()
					return
				}
				_, lineHeight := ui.typedLabel.CreatePangoLayout("M").PixelSize()
				field := ui.typedScroll.VAdjustment()
				caret := ui.typedLabel.Layout().IndexToPos(ui.cursorByte)
				_, y := ui.typedLabel.LayoutOffsets()
				caretBottom := float64(y) + float64(caret.Y()+caret.Height())/float64(pangoScale)
				if field.Value() <= 0 || field.PageSize() > float64(6*lineHeight+4) || caretBottom > field.Value()+field.PageSize()+1 {
					t.Errorf("typed field did not scroll its caret within six lines: top %.1f page %.1f caret %.1f", field.Value(), field.PageSize(), caretBottom)
				}
				completed = true
				app.Quit()
			})
		})
		glib.TimeoutSecondsAdd(15, func() {
			if !completed {
				t.Error("timed out waiting for the question card to paint")
				app.Quit()
			}
		})
	})
	if status := app.Run([]string{"question-card-test"}); status != 0 {
		t.Errorf("GTK application exited with status %d", status)
	}
	if !completed {
		t.Error("question card fixture did not complete")
	}
}
