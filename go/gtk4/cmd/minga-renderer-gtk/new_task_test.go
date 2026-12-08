package main

import (
	"bytes"
	"slices"
	"strings"
	"testing"

	"github.com/diamondburned/gotk4/pkg/gio/v2"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

func newTaskFixture(generation uint32) protocol.Minibuffer {
	return protocol.Minibuffer{Visible: true, Mode: 10, Generation: generation, Prompt: "New background agent › ", Input: "Explain", CursorPos: 7,
		Context: `@project_search.ex selection "nor"`,
		Items: []protocol.MinibufferCandidate{
			{ID: "Start", Label: "Start", Description: "Start agent with the captured context", Annotation: "↩"},
			{ID: "Cancel", Label: "Cancel", Description: "Discard this new background agent", Annotation: "esc"},
			{ID: "Context", Label: "@ Add context", Description: "Add, inspect or remove snapshots"},
		}}
}

func TestNewTaskPromptRecognizesOnlyTheStartOffer(t *testing.T) {
	mini := newTaskFixture(5)
	if !newTaskPrompt(mini) {
		t.Fatal("the New task offer was not recognized")
	}
	mini.Items = []protocol.MinibufferCandidate{{ID: "Submit"}, {ID: "Cancel"}}
	if newTaskPrompt(mini) {
		t.Fatal("a generic text prompt was presented as New task")
	}
}

// newTaskRows returns the panel's goal text, then the context and control texts of its second row.
func newTaskRows(panel *gtk.Box) (string, []string, map[string]*gtk.Button) {
	goalRow := gtk.BaseWidget(panel.FirstChild()).Cast().(*gtk.Box)
	controlRow := gtk.BaseWidget(goalRow.NextSibling()).Cast().(*gtk.Box)
	goal := gtk.BaseWidget(goalRow.FirstChild()).Cast().(*gtk.Label).Text()
	texts, buttons := modelineChildren(controlRow)
	return goal, texts, buttons
}

// This is a controlled semantic fixture, not a BEAM session. It uses the real
// GTK widget measurement, allocation and activation paths under Xvfb.
func TestNativeNewTaskPrompt(t *testing.T) {
	if !nativeGTKTest(t) {
		return
	}
	app := gtk.NewApplication("dev.mingacode.NewTaskTest", gio.ApplicationNonUnique)
	completed := false
	app.ConnectActivate(func() {
		var sent [][]byte
		f := newFrontend(app, func(packet []byte) bool { sent = append(sent, packet); return true }, app.Quit)
		f.window.SetTitle("New task controlled fixture")
		mini := newTaskFixture(71)
		f.scene.chrome = map[byte]protocol.ChromePayload{
			generated.OPGuiMinibuffer: {Mini: mini},
			generated.OPGuiFocusOwner: {FocusOwner: generated.GuiFocusOwnerFields{Surface: 7}},
			generated.OPGuiStatusBar:  {Status: protocol.StatusBar{Left: []protocol.StatusSegment{{Name: "mode", Text: "INSERT"}, {Name: "filename", Text: "New background agent"}}, Right: []protocol.StatusSegment{{Name: "position", Text: "1:8"}}}},
		}
		modelinePresentAt(f, 1200)
		check := func(stage string, width int, next func()) {
			modelineAfterFrame(t, app, f, stage, func() bool {
				return f.width > 0 && f.width <= width && f.chromeView.newTask != nil && f.chromeView.newTask.Mapped()
			}, func() {
				panel := f.chromeView.newTask
				goal, texts, buttons := newTaskRows(panel)
				t.Logf("%s %d px: goal %q, row %q", stage, f.width, goal, texts)
				if !strings.HasPrefix(goal, "New background agent › Explain") {
					t.Errorf("%s: the goal is not the first row: %q", stage, goal)
				}
				want := []string{`@project_search.ex selection "nor"`, "@ Add context", "↩ Start", "esc Cancel"}
				if !slices.Equal(texts, want) {
					t.Errorf("%s: context and controls %q, want %q", stage, texts, want)
				}
				if slices.Contains(texts, "Submit") {
					t.Errorf("%s: repeated the generic Submit label", stage)
				}
				if f.minibufferAreaHeight() != newTaskHeight || panel.Height() != newTaskHeight {
					t.Errorf("%s: footer reserved %d px for a %d px panel", stage, f.minibufferAreaHeight(), panel.Height())
				}
				for _, text := range want[1:] {
					button := buttons[text]
					if button == nil {
						t.Errorf("%s: %q missing", stage, text)
						continue
					}
					if !gtk.TestAccessibleHasProperty(button, gtk.AccessiblePropertyLabel) && button.Label() != text {
						t.Errorf("%s: %q has no accessible name", stage, text)
					}
					bounds, ok := button.ComputeBounds(f.overlays)
					if !ok || bounds.Width() <= 0 || int(bounds.X()+bounds.Width()) > f.width {
						t.Errorf("%s: %q is clipped (%v) in a %d px window", stage, text, ok, f.width)
					}
				}
				for text, id := range map[string]string{"@ Add context": "Context", "↩ Start": "Start", "esc Cancel": "Cancel"} {
					if button := buttons[text]; button != nil {
						button.Emit("clicked")
						if !bytes.Equal(sent[len(sent)-1], protocol.EncodeGUISemanticItemActivate(4, 1, 71, []byte(id))) {
							t.Errorf("%s: %q sent %x", stage, text, sent[len(sent)-1])
						}
					}
				}
				next()
			})
		}
		check("normal", 1200, func() {
			modelinePresentAt(f, 480)
			check("compact", 480, func() {
				completed = true
				app.Quit()
			})
		})
	})
	if status := app.Run(nil); status != 0 {
		t.Fatalf("GTK application exited with %d", status)
	}
	if !completed {
		t.Fatal("New task fixture did not finish")
	}
}
