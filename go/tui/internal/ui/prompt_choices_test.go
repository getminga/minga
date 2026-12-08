package ui

import (
	"bytes"
	"fmt"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

func promptChoiceFixture(generation uint32) protocol.Minibuffer {
	return protocol.Minibuffer{
		Visible: true, Mode: 10, Generation: generation,
		Prompt: "Private input: ", Input: "••••••", CursorPos: 6,
		Items: []protocol.MinibufferCandidate{
			{ID: "Submit", Label: "Submit", Annotation: "Enter"},
			{ID: "Cancel", Label: "Cancel", Annotation: "Escape"},
		},
	}
}

func renderPromptChoiceFixture(model *Model, mini protocol.Minibuffer) string {
	model.chrome[generated.OPGuiMinibuffer] = protocol.ChromePayload{Mini: mini}
	model.layout = model.computeLayout()
	model.viewport.SetHeight(model.layout.body.Height)
	model.viewport.SetContent(model.content())
	return ansi.Strip(model.View().Content)
}

func TestPromptChoicesUseAuthoredMinibufferRowAtNarrowWidths(t *testing.T) {
	for _, width := range []int{2, 3, 8, 16, 17, 18, 24, 60, 80} {
		t.Run(fmt.Sprint(width), func(t *testing.T) {
			model := New(uint16(width), 12, nil)
			mini := promptChoiceFixture(71)
			if width == 60 {
				mini.Prompt = "Rename workspace: "
				mini.Input = strings.Repeat("❤️", 20)
				mini.CursorPos = 40
			}
			rendered := renderPromptChoiceFixture(&model, mini)
			if model.layout.footer.Height != 2 {
				t.Fatal("prompt choices changed the BEAM-authored footer allocation")
			}
			if width >= 17 && width < 80 && (!strings.Contains(rendered, "[Submit]") || !strings.Contains(rendered, "[Cancel]")) {
				t.Fatal("prompt actions are not explicitly labeled")
			}
			if width == 80 && (!strings.Contains(rendered, "••••••") || !strings.Contains(rendered, "[Submit Enter] [Cancel Escape]")) {
				t.Fatal("wider prompt did not retain its masked input and both action shortcuts")
			}
			for _, item := range mini.Items {
				zone := waitForZone(t, model, zoneIDPromptChoice(mini.Generation, item.ID))
				if zone.StartY != model.layout.footer.Y+1 || zone.EndY != zone.StartY || zone.StartX < 0 || zone.EndX >= width || zone.EndX < zone.StartX {
					t.Fatalf("choice hit region escaped the single minibuffer row: %+v", zone)
				}
				for _, x := range []int{zone.StartX, zone.EndX} {
					click := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: x, Y: zone.StartY})
					packet, ok := model.semanticMousePacket(click)
					want := protocol.EncodeGUISemanticItemActivate(4, 1, mini.Generation, []byte(item.ID))
					if !ok || !bytes.Equal(packet, want) {
						t.Fatalf("choice failed to echo its exact offered identity: %x, want %x", packet, want)
					}
				}
			}
			if packet, ok := model.promptChoiceMousePacket(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: width, Y: model.layout.footer.Y + 1})); ok || packet != nil {
				t.Fatal("offscreen click activated a prompt choice")
			}
			if packet, ok := model.promptChoiceMousePacket(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: 0, Y: model.layout.footer.Y})); ok || packet != nil {
				t.Fatal("status row activated a prompt choice")
			}
		})
	}
}

func TestNewTaskPromptKeepsContextGoalAndExactStartReachable(t *testing.T) {
	// 39 and 33 columns are exactly filled by the keys with and without key names; 45 and 32 sit beside them.
	for _, width := range []uint16{32, 33, 39, 40, 45, 80, 120} {
		model := New(width, 24, nil)
		model.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 7}}
		mini := protocol.Minibuffer{Visible: true, Mode: 10, Generation: 71, Prompt: "New background agent › ", Input: "Explain", CursorPos: 7, Context: `@a.ex selection "UNSAVED"`, Items: []protocol.MinibufferCandidate{
			{ID: "Start", Label: "Start", Annotation: "↩"},
			{ID: "Cancel", Label: "Cancel", Annotation: "esc"},
			{ID: "Context", Label: "@ Add context"},
		}}
		rendered := renderPromptChoiceFixture(&model, mini)
		if model.layout.footer.Height != 5 {
			t.Fatalf("%d columns: New task must reserve its bordered goal, chips and keys plus the modeline", width)
		}
		lines := strings.Split(rendered, "\n")
		if len(lines) != 24 {
			t.Fatalf("%d columns: a line wrapped, %d lines:\n%s", width, len(lines), rendered)
		}
		for i, line := range lines {
			if w := ansi.StringWidth(line); w > int(width) {
				t.Fatalf("%d columns: line %d is %d cells: %q", width, i, w, line)
			}
		}
		y := model.layout.footer.Y
		// The question and goal come first, then the attached chips, then the keys in the bottom border.
		if !strings.Contains(lines[y], "New background agent") || !strings.Contains(lines[y+1], "› Explain") ||
			!strings.Contains(lines[y+2], `@a.ex selection "UNSAVED"`) {
			t.Fatalf("%d columns: goal and chips are out of order:\n%s", width, strings.Join(lines[y:], "\n"))
		}
		keys := lines[y+3]
		want := []string{"@ Add context", "Start", "Cancel"}
		if width < 33 {
			want = []string{"@ Add", "Start", "Cancel"} // The controls share the cells; each stays clickable below.
		}
		for _, text := range want {
			if !strings.Contains(keys, text) {
				t.Fatalf("%d columns: the key border hid %q: %q", width, text, keys)
			}
		}
		if width >= 39 && !strings.Contains(keys, "@ Add context  ↩ Start  esc Cancel") {
			t.Fatalf("%d columns: keys lost the board's order or key names: %q", width, keys)
		}
		if strings.Contains(rendered, "Submit") {
			t.Fatal("New task repeated the generic Submit label")
		}
		presented, _ := model.presentedPromptReviewHandler()
		if presented == nil {
			t.Fatal("displayed New task controls have no exact activation")
		}
		for _, item := range mini.Items {
			zone := waitForZone(t, model, zoneIDPromptChoice(mini.Generation, item.ID))
			if zone.StartY != y+3 || zone.EndY != zone.StartY {
				t.Fatalf("%s escaped the key border: %+v", item.ID, zone)
			}
			click := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: zone.StartX, Y: zone.StartY})
			packet, ok := presented(click)
			if !ok || !bytes.Equal(packet, protocol.EncodeGUISemanticItemActivate(4, 1, 71, []byte(item.ID))) {
				t.Fatalf("clicking %s sent %x", item.ID, packet)
			}
		}
		start, _ := model.presentedPromptReviewHandler()
		mini.Generation++
		renderPromptChoiceFixture(&model, mini)
		packet, ok := start(promptReviewReturn())
		if !ok || !bytes.Equal(packet, protocol.EncodeGUISemanticItemActivate(4, 1, 71, []byte("Start"))) {
			t.Fatal("Return did not preserve the displayed offer")
		}
	}
}

func TestNewTaskGoalOwnsTheOnlyCaret(t *testing.T) {
	model := New(80, 24, nil)
	mini := protocol.Minibuffer{Visible: true, Mode: 10, Generation: 72, Prompt: "New background agent › ", Input: "fix", CursorPos: 3, Context: "No context attached", Items: []protocol.MinibufferCandidate{
		{ID: "Start", Label: "Start", Annotation: "↩"},
		{ID: "Cancel", Label: "Cancel", Annotation: "esc"},
		{ID: "Context", Label: "@ Add context"},
	}}
	model.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 7}}
	renderPromptChoiceFixture(&model, mini)
	if !model.newTaskOwnsCaret() {
		t.Fatal("the focused New task goal must own the caret")
	}
	if cursor := model.View().Cursor; cursor != nil {
		t.Fatalf("the covered source kept a terminal caret beside the goal: %+v", cursor)
	}
	model.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 0}}
	if model.newTaskOwnsCaret() {
		t.Fatal("an unfocused New task cannot claim the caret")
	}
}

func TestNewTaskShortGridKeepsOneRowPrompt(t *testing.T) {
	model := New(80, 5, nil)
	model.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 7}}
	mini := protocol.Minibuffer{Visible: true, Mode: 10, Generation: 73, Prompt: "New background agent › ", Input: "fix", CursorPos: 3, Items: []protocol.MinibufferCandidate{
		{ID: "Start", Label: "Start", Annotation: "↩"},
		{ID: "Cancel", Label: "Cancel", Annotation: "esc"},
		{ID: "Context", Label: "@ Add context"},
	}}
	rendered := renderPromptChoiceFixture(&model, mini)
	if model.layout.footer.Height != 2 || !strings.Contains(rendered, "New background agent › fix") || !strings.Contains(rendered, "[Start") {
		t.Fatalf("a 5-row grid must keep the one-row New task prompt:\n%s", rendered)
	}
}

func TestReviewPromptFrameFitsTheScopeAndExactChoices(t *testing.T) {
	model := New(80, 24, nil)
	model.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 7}}
	mini := protocol.Minibuffer{Visible: true, Mode: reviewConfirmationMode, Generation: 71, CursorPos: 0xFFFF,
		Prompt: "Reject all 3 changes in 2 files from “Update project…”? Your edits stay.",
		Items: []protocol.MinibufferCandidate{
			{ID: "Yes", Label: "Yes", Annotation: "y"},
			{ID: "No", Label: "No", Annotation: "n / Esc"},
		},
	}
	shown := renderPromptChoiceFixture(&model, mini)
	if model.layout.footer.Height != 4 || !strings.Contains(shown, mini.Prompt) ||
		!strings.Contains(shown, "╭") || !strings.Contains(shown, "y Yes n / Esc No") {
		t.Fatalf("framed Review prompt lost the question or its keys: %q", shown)
	}
	for _, item := range mini.Items {
		zone := waitForZone(t, model, zoneIDPromptChoice(mini.Generation, item.ID))
		if zone.StartY != model.layout.footer.Y+2 || zone.EndY != zone.StartY {
			t.Fatalf("Review choice escaped the bottom border: %+v", zone)
		}
		click := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: zone.StartX, Y: zone.StartY})
		presented, _ := model.presentedPromptReviewHandler()
		packet, ok := presented(click)
		want := protocol.EncodeGUISemanticItemActivate(4, 1, mini.Generation, []byte(item.ID))
		if !ok || !bytes.Equal(packet, want) {
			t.Fatalf("Review choice sent %x, want %x", packet, want)
		}
	}
}

func TestReviewConfirmationShowsWholeKeepAllConsequenceAt80x24(t *testing.T) {
	model := New(80, 24, nil)
	model.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 7}}
	mini := protocol.Minibuffer{Visible: true, Mode: reviewConfirmationMode, Generation: 73, CursorPos: 0xFFFF,
		Prompt: "Keep all 3 changes in 2 files? Kept changes stay marked until your next commit.",
		Items: []protocol.MinibufferCandidate{
			{ID: "Yes", Label: "Yes", Annotation: "y"},
			{ID: "No", Label: "No", Annotation: "n / Esc"},
		},
	}
	shown := renderPromptChoiceFixture(&model, mini)
	lines := strings.Split(shown, "\n")
	if len(lines) != 24 || model.layout.footer.Height != 4 ||
		!strings.Contains(lines[20], "Keep all 3 changes in 2 files?") ||
		!strings.Contains(lines[21], "Kept changes stay marked until your next commit.") ||
		!strings.Contains(lines[22], "y Yes n / Esc No") {
		t.Fatalf("80×24 confirmation lost scope, consequence or choices:\n%s", shown)
	}
	presented, _ := model.presentedPromptReviewHandler()
	for _, item := range mini.Items {
		zone := waitForZone(t, model, zoneIDPromptChoice(mini.Generation, item.ID))
		click := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: zone.EndX, Y: zone.StartY})
		packet, ok := presented(click)
		want := protocol.EncodeGUISemanticItemActivate(4, 1, mini.Generation, []byte(item.ID))
		if !ok || !bytes.Equal(packet, want) {
			t.Fatalf("visible %s choice sent %x, want %x", item.ID, packet, want)
		}
	}
	if model.reviewConfirmationInput() == nil ||
		model.reviewConfirm.keys.capture(tea.KeyPressMsg{Code: 'y', Text: "y"}) != (presentedReviewChoice{73, "Yes"}) ||
		model.reviewConfirm.keys.capture(tea.KeyPressMsg{Code: 'n', Text: "n"}) != (presentedReviewChoice{73, "No"}) {
		t.Fatal("fully displayed question cannot be answered with its keys")
	}
}

func TestReviewConfirmationWrapsLongTaskTitleAboveChoices(t *testing.T) {
	for _, width := range []uint16{80, 120} {
		model := New(width, 24, nil)
		model.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 7}}
		mini := protocol.Minibuffer{Visible: true, Mode: reviewConfirmationMode, Generation: 74, CursorPos: 0xFFFF,
			Prompt: "Reject all 3 changes in 2 files from “Clarify the plan limit message and explain the reset time…”? Your edits stay.",
			Input:  " Task: “Clarify the plan limit message and explain the reset time when the workspace reaches the usage threshold without retrying the request or hiding the underlying reason”.",
			Items:  []protocol.MinibufferCandidate{{ID: "Yes", Label: "Yes", Annotation: "y"}, {ID: "No", Label: "No", Annotation: "n / Esc"}},
		}
		shown := renderPromptChoiceFixture(&model, mini)
		lines, complete := model.reviewQuestionLines(mini)
		if !complete || strings.Join(strings.Fields(strings.Join(lines, " ")), " ") != strings.Join(strings.Fields(mini.Prompt+mini.Input), " ") {
			t.Fatalf("%d columns cannot show the whole question", width)
		}
		last := -1
		for _, line := range lines {
			at := strings.Index(shown, line)
			if at <= last {
				t.Fatalf("question line %q missing or out of order:\n%s", line, shown)
			}
			last = at
		}
		if strings.Index(shown, "y Yes") <= last || model.reviewConfirm.keys.capture(tea.KeyPressMsg{Code: 'y', Text: "y"}) != (presentedReviewChoice{74, "Yes"}) {
			t.Fatalf("complete question did not precede its active controls:\n%s", shown)
		}
	}
}

func TestReviewConfirmationCarriesOnlyTheQuestionAcquiredBeforeInput(t *testing.T) {
	model := New(80, 24, nil)
	model.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 7}}
	mini := protocol.Minibuffer{Visible: true, Mode: reviewConfirmationMode, Generation: 71, CursorPos: 0xFFFF,
		Prompt: "Reject 3 changes from one task?",
		Items:  []protocol.MinibufferCandidate{{ID: "Yes", Label: "Yes", Annotation: "y"}, {ID: "No", Label: "No", Annotation: "n"}},
	}
	renderPromptChoiceFixture(&model, mini)
	zone := waitForZone(t, model, zoneIDPromptChoice(71, "Yes"))
	oldMouse, _ := model.presentedPromptReviewHandler()
	click := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: zone.StartX, Y: zone.StartY})
	if model.reviewConfirmationInput() == nil {
		t.Fatal("the fully displayed question has no input binding")
	}
	oldKeys := model.reviewConfirm.keys
	yes := tea.KeyPressMsg{Code: 'y', Text: "y"}
	repeat := yes
	repeat.IsRepeat = true

	mini.Generation++
	// A question taller than the entire viewport still must not authorize Yes.
	mini.Prompt = strings.Repeat("Unseen ", 400)
	if shown := renderPromptChoiceFixture(&model, mini); strings.Contains(shown, "y Yes") {
		t.Fatalf("clipped question still shows Yes: %q", shown)
	}
	model.reviewConfirmationInput()
	if got := model.reviewConfirm.keys.capture(yes); got != nil {
		t.Fatalf("clipped question authorized a write: %#v", got)
	}
	if got := oldKeys.capture(yes); got != (presentedReviewChoice{71, "Yes"}) {
		t.Fatalf("previously acquired key was rebound: %#v", got)
	}
	if got := oldKeys.capture(repeat); got != nil {
		t.Fatalf("held key became an answer: %#v", got)
	}
	want := protocol.EncodeGUISemanticItemActivate(4, 1, 71, []byte("Yes"))
	if got, ok := oldMouse(click); !ok || !bytes.Equal(got, want) {
		t.Fatalf("previously acquired pointer action was rebound: %x", got)
	}
}

func TestPromptChoicesFitUnequalLabels(t *testing.T) {
	for _, width := range []int{10, 80} {
		t.Run(fmt.Sprint(width), func(t *testing.T) {
			model := New(uint16(width), 12, nil)
			mini := protocol.Minibuffer{
				Visible: true, Mode: 10, Generation: 71, CursorPos: 0xFFFF,
				Prompt: "Reject 3 changes from task plan-limit? Your edits stay.",
				Items: []protocol.MinibufferCandidate{
					{ID: "confirm", Label: "Yes", Annotation: "y"},
					{ID: "cancel", Label: "No", Annotation: "n / Esc"},
				},
			}
			rendered := renderPromptChoiceFixture(&model, mini)
			if width == 10 && !strings.Contains(rendered, "[Yes] [No]") {
				t.Fatalf("confirmation hid a choice despite having room: %q", rendered)
			}
			if width == 80 && (!strings.Contains(rendered, mini.Prompt) || !strings.Contains(rendered, "[Yes y] [No n / Esc]")) {
				t.Fatalf("confirmation omitted the full question or the choice shortcuts: %q", rendered)
			}
			for _, item := range mini.Items {
				zone := waitForZone(t, model, zoneIDPromptChoice(mini.Generation, item.ID))
				click := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: zone.EndX, Y: zone.StartY})
				packet, ok := model.semanticMousePacket(click)
				want := protocol.EncodeGUISemanticItemActivate(4, 1, mini.Generation, []byte(item.ID))
				if !ok || !bytes.Equal(packet, want) {
					t.Fatalf("last visible cell did not activate %q: %x", item.Label, packet)
				}
			}
		})
	}
}

func TestFolderReviewShowsPathEndsAndAcceptsOnlyTheFlushedChoice(t *testing.T) {
	for _, width := range []int{20, 35, 40, 76} {
		t.Run(fmt.Sprint(width), func(t *testing.T) {
			out := make(chan []byte, 16)
			model := New(uint16(width), 12, out)
			filter := NewInputFilter()
			unreviewed := model.View()
			mini := promptChoiceFixture(102)
			mini.Prompt = "Confirm working folder: "
			mini.Input = `"/leading/` + strings.Repeat("long-directory-name/", 18) + `folder"`
			mini.CursorPos = uint16(len(mini.Input))
			mini.Items[0].ID, mini.Items[0].Label = "Confirm", "Confirm"
			enter := tea.KeyPressMsg{Code: tea.KeyEnter}
			if got := renderPromptChoiceFixture(&model, mini); !strings.Contains(got, `folder"`) {
				t.Fatalf("the path suffix is hidden: %q", got)
			}
			reviewed := model.View()
			updateFromPublishedView(model, unreviewed, filter.Filter(model, enter))
			if packets := drainOutboundPackets(out); len(packets) != 0 {
				t.Fatalf("unflushed Confirm accepted Return: %x", packets)
			}
			repeated := enter
			repeated.IsRepeat = true
			if filtered := filter.Filter(model, repeated); filtered != nil {
				t.Fatal("a held Enter was allowed to accept folder review")
			}
			previous := mini.Generation
			mini.Generation++
			mini.CursorPos = 0
			if got := renderPromptChoiceFixture(&model, mini); !strings.Contains(got, `"/leading/`) {
				t.Fatalf("moving to the start did not expose the prefix: %q", got)
			}
			updateFromPublishedView(model, reviewed, filter.Filter(model, enter))
			packets := drainOutboundPackets(out)
			if width == 20 {
				if len(packets) != 0 || strings.Contains(ansi.Strip(reviewed.Content), "[Confirm]") {
					t.Fatalf("a review without room for its path accepted Return: %x", packets)
				}
				return
			}
			want := protocol.EncodeGUISemanticItemActivate(4, 1, previous, []byte("Confirm"))
			if len(packets) != 1 || !bytes.Equal(packets[0], want) {
				t.Fatalf("Return sent %x, want the exact flushed offer %x", packets, want)
			}
		})
	}
}

func TestPromptChoiceZonesCannotRetargetIdenticalReplacementBeforeRedraw(t *testing.T) {
	model := New(80, 12, nil)
	original := promptChoiceFixture(71)
	renderPromptChoiceFixture(&model, original)
	zone := waitForZone(t, model, zoneIDPromptChoice(original.Generation, "Submit"))
	click := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: zone.StartX, Y: zone.StartY})

	replacement := promptChoiceFixture(72)
	model.chrome[generated.OPGuiMinibuffer] = protocol.ChromePayload{Mini: replacement}
	if packet, ok := model.semanticMousePacket(click); ok || packet != nil {
		t.Fatal("retained old geometry activated an identical replacement before redraw")
	}
	renderPromptChoiceFixture(&model, replacement)
	packet, ok := model.semanticMousePacket(click)
	want := protocol.EncodeGUISemanticItemActivate(4, 1, 72, []byte("Submit"))
	if !ok || !bytes.Equal(packet, want) {
		t.Fatal("newly displayed prompt did not activate its own exact generation")
	}
}

func TestPromptChoiceRetainedZonesRejectClosedUnofferedAndNonPromptTargets(t *testing.T) {
	for _, kind := range []string{"closed", "unoffered", "command", "zero generation"} {
		t.Run(kind, func(t *testing.T) {
			model := New(80, 12, nil)
			mini := promptChoiceFixture(71)
			renderPromptChoiceFixture(&model, mini)
			zone := waitForZone(t, model, zoneIDPromptChoice(71, "Cancel"))
			click := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: zone.StartX, Y: zone.StartY})
			switch kind {
			case "closed":
				mini.Visible = false
			case "unoffered":
				mini.Items = mini.Items[:1]
			case "command":
				mini.Mode = 0
			case "zero generation":
				mini.Generation = 0
			}
			model.chrome[generated.OPGuiMinibuffer] = protocol.ChromePayload{Mini: mini}
			if packet, ok := model.semanticMousePacket(click); ok || packet != nil {
				t.Fatalf("retained choice activated %s target", kind)
			}
		})
	}
}
