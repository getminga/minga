package ui

import (
	"bytes"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"

	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

func noticeModel(width uint16) Model {
	model := New(width, 12, nil)
	model.chrome = map[byte]protocol.ChromePayload{
		generated.OPGuiStatusBar: {Status: protocol.StatusBar{
			Left:    []protocol.StatusSegment{{Name: "mode", Text: " NORMAL ", Attrs: 0x01}, {Name: "filename", Text: " main.ex "}},
			Right:   []protocol.StatusSegment{{Name: "position", Text: " 1:1 "}},
			Message: "No code actions at 3:7",
			MessageActions: []generated.EmptyListAction{
				{ID: "notice_action:1:inline_ask", Key: "SPC a ?", Label: "ask Minga"},
			},
		}},
	}
	model.layout = model.computeLayout()
	model.viewport.SetHeight(model.layout.body.Height)
	model.viewport.SetContent(model.content())
	return model
}

func TestNoticeNamesItsNextStepAfterTheMessage(t *testing.T) {
	model := noticeModel(120)
	view := ansi.Strip(model.View().Content)
	if !strings.Contains(view, "No code actions at 3:7 · SPC a ? ask Minga") {
		t.Fatalf("the echo line should name the next step after the message:\n%s", view)
	}
}

func TestModelineNoticeConnectedLSPRecovery(t *testing.T) {
	for _, example := range []struct{ message, key, label, target string }{
		{"No code actions at 294:22", "SPC a ?", "ask Minga", "notice_action:1:inline_ask"},
		{"No references to normalize_path", "SPC c d", "go to definition", "notice_action:2:goto_definition"},
	} {
		for _, width := range []uint16{80, 120} {
			model := noticeModel(width)
			payload := model.chrome[generated.OPGuiStatusBar]
			payload.Status.Message = example.message
			payload.Status.MessageActions = []generated.EmptyListAction{{ID: example.target, Key: example.key, Label: example.label}}
			model.chrome[generated.OPGuiStatusBar] = payload
			view := model.View()
			text := ansi.Strip(view.Content)
			want := example.message + " · " + example.key
			if width == 120 {
				want += " " + example.label
			}
			if !strings.Contains(text, want) {
				t.Fatalf("%d columns: missing %q:\n%s", width, want, text)
			}
			zone := waitForZone(t, model, zoneIDNoticeAction(0))
			view.OnMouse(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: zone.StartX + 1, Y: zone.StartY}))
			if hit := model.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, protocol.EncodeGUIExecuteCommand(example.target)) {
				t.Fatalf("%d columns: click did not retain %s: %+v", width, example.target, hit)
			}
		}
	}
}

func TestANarrowEchoLineKeepsTheMessageWholeAndTheNextStepsKey(t *testing.T) {
	// At 70 columns the step's word gives way; the message and the key stay.
	view := ansi.Strip(noticeModel(70).View().Content)
	if !strings.Contains(view, "No code actions at 3:7 · SPC a ?") || strings.Contains(view, "ask Minga") {
		t.Fatalf("a narrow echo line keeps the message whole and the step's key:\n%s", view)
	}
	// Wide enough, the step keeps its word too.
	if view := ansi.Strip(noticeModel(120).View().Content); !strings.Contains(view, "No code actions at 3:7 · SPC a ? ask Minga") {
		t.Fatalf("a wide echo line shows the whole step:\n%s", view)
	}
}

func TestNoticeRecoveryIsLeadingAnchoredAndSeparateFromFileIdentity(t *testing.T) {
	for _, width := range []uint16{80, 120} {
		model := noticeModel(width)
		payload := model.chrome[generated.OPGuiStatusBar]
		payload.Status.Left[1].Text = "project_search.ex"
		payload.Status.Right[0].Drop = 3
		payload.Status.Message = "No matches for “limit_lable” in this buffer"
		payload.Status.MessageActions[0] = generated.EmptyListAction{ID: "notice_action:1:search_project", Key: "SPC s p", Label: "search the project"}
		model.chrome[generated.OPGuiStatusBar] = payload
		view := model.View()
		line := ansi.Strip(model.footerLines()[0])
		if !strings.Contains(line, "project_search.ex  No matches") || !strings.Contains(line, " · SPC s p") {
			t.Fatalf("width %d: notice must follow the file with a distinct boundary and retain the key: %q", width, line)
		}
		if width == 120 && !strings.Contains(line, payload.Status.Message+" · SPC s p search the project") {
			t.Fatalf("wide notice lost its exact explanation or label: %q", line)
		}
		zone := waitForZone(t, model, zoneIDNoticeAction(0))
		view.OnMouse(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: zone.StartX, Y: zone.StartY}))
		if hit := model.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, protocol.EncodeGUIExecuteCommand(payload.Status.MessageActions[0].ID)) {
			t.Fatalf("width %d: notice lost the offered action: %+v", width, hit)
		}
	}
}

func TestClickingANoticeNextStepUsesItsPresentedIdentity(t *testing.T) {
	model := noticeModel(120)
	first := model.View()
	zone := waitForZone(t, model, zoneIDNoticeAction(0))
	click := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: zone.StartX + 1, Y: zone.StartY})
	status := model.chrome[generated.OPGuiStatusBar]
	status.Status.MessageActions = []generated.EmptyListAction{{ID: "notice_action:2:inline_ask", Key: "SPC a ?", Label: "ask Minga"}}
	model.chrome[generated.OPGuiStatusBar] = status
	second := model.View()
	if first.Content == second.Content {
		t.Fatal("an identity-only replacement must publish a new mouse handler")
	}
	first.OnMouse(click)
	if hit := model.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, protocol.EncodeGUIExecuteCommand("notice_action:1:inline_ask")) {
		t.Fatalf("the old click must name its own notice: %+v", hit)
	}
	second.OnMouse(click)
	if hit := model.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, protocol.EncodeGUIExecuteCommand("notice_action:2:inline_ask")) {
		t.Fatalf("the new click must name the replacement: %+v", hit)
	}
	status.Status.MessageActions = nil
	model.chrome[generated.OPGuiStatusBar] = status
	model.View()
	first.OnMouse(click)
	if hit := model.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, protocol.EncodeGUIExecuteCommand("notice_action:1:inline_ask")) {
		t.Fatalf("clearing the notice must not retarget an old click: %+v", hit)
	}
}

// At 80 columns, beside the mode and file name, the buffer-search answer keeps its whole message and its step's key; the droppable segments give way first.
func TestAnEightyColumnEchoLineKeepsTheWholeAnswerAndItsKey(t *testing.T) {
	model := New(80, 24, nil)
	model.chrome = map[byte]protocol.ChromePayload{
		generated.OPGuiStatusBar: {Status: protocol.StatusBar{
			Left:    []protocol.StatusSegment{{Name: "mode", Text: "NORMAL", Attrs: 0x01}, {Name: "filename", Text: "storyboard.ex"}},
			Right:   []protocol.StatusSegment{{Name: "filetype", Text: "Elixir", Drop: 2}, {Name: "position", Text: "1:8", Drop: 1}},
			Message: "No matches for “limit_lable” in this buffer",
			MessageActions: []generated.EmptyListAction{
				{ID: "search_project", Key: "SPC s p", Label: "search the project"},
			},
		}},
	}
	model.layout = model.computeLayout()
	model.viewport.SetHeight(model.layout.body.Height)
	model.viewport.SetContent(model.content())

	view := ansi.Strip(model.View().Content)
	if !strings.Contains(view, "No matches for “limit_lable” in this buffer · SPC s p") {
		t.Fatalf("the answer must stay whole with its step's key at 80 columns:\n%s", view)
	}
}

// The longest of the three answers, references without a language server, also keeps its key at 80 columns.
func TestAnEightyColumnEchoLineKeepsTheReferencesAnswerAndItsKey(t *testing.T) {
	model := New(80, 24, nil)
	model.chrome = map[byte]protocol.ChromePayload{
		generated.OPGuiStatusBar: {Status: protocol.StatusBar{
			Left:    []protocol.StatusSegment{{Name: "mode", Text: "NORMAL", Attrs: 0x01}, {Name: "filename", Text: "storyboard.ex"}},
			Right:   []protocol.StatusSegment{{Name: "filetype", Text: "Elixir", Drop: 2}, {Name: "position", Text: "1:1", Drop: 1}},
			Message: "No references to defmodule (no server)",
			MessageActions: []generated.EmptyListAction{
				{ID: "search_project", Key: "SPC s p", Label: "search the project"},
			},
		}},
	}
	model.layout = model.computeLayout()
	model.viewport.SetHeight(model.layout.body.Height)
	model.viewport.SetContent(model.content())

	if view := ansi.Strip(model.View().Content); !strings.Contains(view, "No references to defmodule (no server) · SPC s p") {
		t.Fatalf("the references answer must stay whole with its step's key at 80 columns:\n%s", view)
	}
}

func TestCompactNoticeKeepsOrderedActionsEvenWithLongFilename(t *testing.T) {
	for _, message := range []string{
		"No matches for “limit_lable” in this buffer",
		"No code actions at 294:22 (no language server)",
		"No references to normalize_path (no server)",
		"Restored 1 file from last time",
	} {
		model := noticeModel(80)
		payload := model.chrome[generated.OPGuiStatusBar]
		payload.Status.Left[1].Text = "project_search.ex"
		payload.Status.Message = message
		payload.Status.MessageActions = []generated.EmptyListAction{
			{ID: "notice_action:1:one", Key: "SPC q n", Label: "start fresh"},
			{ID: "notice_action:1:two", Key: "SPC p h", Label: "project home"},
		}
		model.chrome[generated.OPGuiStatusBar] = payload
		view := model.View()
		footer := ansi.Strip(model.footerLines()[0])
		if !strings.Contains(footer, "SPC q n · SPC p h") || lipgloss.Width(footer) != 80 {
			t.Fatalf("at 80 columns both complete keys must stay ordered: %q", footer)
		}
		for i, action := range payload.Status.MessageActions {
			zone := waitForZone(t, model, zoneIDNoticeAction(i))
			view.OnMouse(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: zone.StartX, Y: zone.StartY}))
			if hit := model.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, protocol.EncodeGUIExecuteCommand(action.ID)) {
				t.Fatalf("wrong ordered action %d: %+v", i, hit)
			}
		}
		details := waitForZone(t, model, zoneIDNoticeDetails)
		view.OnMouse(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: details.StartX, Y: details.StartY}))
		if hit := model.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, protocol.EncodeGUIExecuteCommand("notice_details:"+payload.Status.MessageActions[0].ID)) {
			t.Fatalf("the shortened explanation must open the complete notice: %+v", hit)
		}
	}
}

func TestNoticeWithoutHintsKeepsOrderedClickableLabels(t *testing.T) {
	for _, width := range []uint16{80, 120} {
		for _, homeKey := range []string{"", "SPC p h"} {
			model := noticeModel(width)
			payload := model.chrome[generated.OPGuiStatusBar]
			payload.Status.Left[1].Text = "project_search.ex"
			payload.Status.Message = "Restored 1 file from last time"
			payload.Status.MessageActions = []generated.EmptyListAction{
				{ID: "notice_action:1:session_start_fresh", Label: "start fresh"},
				{ID: "notice_action:1:project_home", Key: homeKey, Label: "project home"},
			}
			model.chrome[generated.OPGuiStatusBar] = payload
			view := model.View()
			footer := ansi.Strip(model.footerLines()[0])
			second := "project home"
			if homeKey != "" {
				second = homeKey
			}
			if !strings.Contains(footer, "start fresh · "+second) || strings.Contains(footer, "SPC q n") {
				t.Fatalf("width %d must keep keyless targets and their order: %q", width, footer)
			}
			for i, action := range payload.Status.MessageActions {
				zone := waitForZone(t, model, zoneIDNoticeAction(i))
				view.OnMouse(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: zone.StartX, Y: zone.StartY}))
				if hit := model.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, protocol.EncodeGUIExecuteCommand(action.ID)) {
					t.Fatalf("wrong action at width %d: %+v", width, hit)
				}
			}
		}
	}
}

func TestCompactNoticeKeepsOutcomeAndQualifier(t *testing.T) {
	for _, example := range []struct{ message, start, end string }{
		{"No matches for “a very long missing word” in this buffer", "No matches", "in this buffer"},
		{"No references to a_very_long_symbol (no server)", "No references", "(no server)"},
		{"No code actions at 294:22 (no language server)", "No code actions", "(no language server)"},
	} {
		model := noticeModel(80)
		status := model.chrome[generated.OPGuiStatusBar].Status
		status.Message = example.message
		line := ansi.Strip(model.fitStatusNotice(status, 50))
		if !strings.HasPrefix(line, example.start) || !strings.Contains(line, example.end+" · SPC a ?") || lipgloss.Width(line) > 50 {
			t.Fatalf("compact notice must retain outcome, qualifier and complete key: %q", line)
		}
	}
}

func TestNoticeFallsBackToOneBoundedDetailsTarget(t *testing.T) {
	model := noticeModel(120)
	status := model.chrome[generated.OPGuiStatusBar].Status
	status.MessageActions = append(status.MessageActions, generated.EmptyListAction{ID: "notice_action:1:two", Key: "SPC p h", Label: "project home"})
	for width := range 30 {
		line := ansi.Strip(model.fitStatusNotice(status, width))
		if lipgloss.Width(line) > width {
			t.Fatalf("notice exceeded %d: %q", width, line)
		}
		if width == 16 && !strings.Contains(line, "Actions…") {
			t.Fatalf("overflow must expose a details route: %q", line)
		}
	}
}

func TestCompactNoticeDoesNotConsumePendingKeysOrAddARow(t *testing.T) {
	model := noticeModel(80)
	payload := model.chrome[generated.OPGuiStatusBar]
	payload.Status.Message = "No references to normalize_path (no server)"
	payload.Status.PendingKeys = "SPC c"
	model.chrome[generated.OPGuiStatusBar] = payload
	footer := model.footerLines()
	if len(footer) != 1 || lipgloss.Width(footer[0]) != 80 {
		t.Fatalf("notice changed the footer geometry: %q", footer)
	}
	line := ansi.Strip(footer[0])
	if !strings.Contains(line, "SPC a ?") || !strings.Contains(line, "SPC c") {
		t.Fatalf("notice displaced recovery or pending keys: %q", line)
	}
}

func TestNoticeRecoverySurvivesEssentialOverflowAndResize(t *testing.T) {
	model := noticeModel(240)
	status := richModeline()
	status.Left[2].Text = strings.Repeat("x", 69)
	status.Left[2].Detail = ""
	status.Left[2].HasCompact = false
	status.Message = "No matches for missing in this buffer"
	status.MessageActions = []generated.EmptyListAction{
		{ID: "notice_action:1:search_project", Key: "SPC s p", Label: "search the project"},
		{ID: "notice_action:1:project_home", Label: "project home"},
	}
	model.chrome[generated.OPGuiStatusBar] = protocol.ChromePayload{Status: status}
	for _, width := range []int{240, 80, 20, 80, 240} {
		next, _ := model.Update(tea.WindowSizeMsg{Width: width, Height: 24})
		model = next.(Model)
		view := model.View()
		footer := ansi.Strip(model.footerLines()[0])
		if lipgloss.Width(footer) != width || !strings.Contains(footer, "NORMAL") || !strings.Contains(footer, "◉") || model.footerRows() != 1 {
			t.Fatalf("width %d lost a protected fact or row geometry: %q", width, footer)
		}
		id, target := zoneIDNoticeDetails, "notice_details:"+status.MessageActions[0].ID
		if width == 20 {
			id, target = zoneIDModelineNoticeMore, "inspect_modeline_notice:"+status.MessageActions[0].ID
			if !strings.Contains(footer, "More") || strings.Contains(footer, "Actions…") || model.zones.Get(zoneIDModelineMore) != nil {
				t.Fatalf("tiny row must have one combined control: %q", footer)
			}
		} else if width == 80 {
			if !strings.Contains(footer, "More ›") {
				t.Fatalf("hidden essential facts need ordinary More: %q", footer)
			}
		} else if !strings.Contains(footer, "SPC s p") || !strings.Contains(footer, "project home") {
			t.Fatalf("wide row lost recovery keys and words: %q", footer)
		}
		zone := waitForZone(t, model, id)
		click := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: zone.StartX, Y: zone.StartY})
		if zone.EndX >= width || zone.StartY != 23 || zone.EndY != 23 {
			t.Fatalf("control outside footer: %+v", zone)
		}
		// A replacement committed before the next flush must not retarget the painted control.
		replacement := status
		replacement.MessageActions = []generated.EmptyListAction{{ID: "notice_action:2:inline_ask", Label: "ask Minga"}}
		model.chrome[generated.OPGuiStatusBar] = protocol.ChromePayload{Status: replacement}
		_ = model.View()
		view.OnMouse(click)
		if hit := model.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, protocol.EncodeGUIExecuteCommand(target)) {
			t.Fatalf("width %d lost the painted recovery identity: %+v", width, hit)
		}
		model.chrome[generated.OPGuiStatusBar] = protocol.ChromePayload{Status: status}
	}
}

func TestSeparateMoreAndNoticeDetailsWithEssentialPressure(t *testing.T) {
	model := noticeModel(80)
	status := richModeline()
	status.Left[2].Text = strings.Repeat("x", 47)
	status.Left[2].Detail = ""
	status.Left[2].HasCompact = false
	status.Message = "Restored 1 file from last time"
	status.MessageActions = []generated.EmptyListAction{
		{ID: "notice_action:1:session_start_fresh", Label: "start fresh"},
		{ID: "notice_action:1:project_home", Label: "project home"},
	}
	model.chrome[generated.OPGuiStatusBar] = protocol.ChromePayload{Status: status}
	view := model.View()
	footer := ansi.Strip(model.footerLines()[0])
	if !strings.Contains(footer, "Actions…") || !strings.Contains(footer, "More ›") || !strings.Contains(footer, "◉ 1") || lipgloss.Width(footer) != 80 {
		t.Fatalf("separate whole controls should fit beside the protected chips: %q", footer)
	}
	details := waitForZone(t, model, zoneIDNoticeDetails)
	view.OnMouse(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: details.EndX, Y: details.EndY}))
	if hit := model.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, protocol.EncodeGUIExecuteCommand("notice_details:"+status.MessageActions[0].ID)) {
		t.Fatalf("details lost exact keyless recovery: %+v", hit)
	}
	more := waitForZone(t, model, zoneIDModelineMore)
	view.OnMouse(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: more.StartX, Y: more.StartY}))
	if hit := model.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, protocol.EncodeGUIExecuteCommand("inspect_modeline")) {
		t.Fatalf("ordinary More changed: %+v", hit)
	}
}

func TestNoticeMinimumForcesMoreBeforeAnOtherwiseFittingEssentialFilename(t *testing.T) {
	model := noticeModel(80)
	status := model.chrome[generated.OPGuiStatusBar].Status
	status.Left = []protocol.StatusSegment{{Name: "mode", Text: "NORMAL"}, {Name: "filename", Text: strings.Repeat("x", 69)}}
	status.Right = nil
	model.chrome[generated.OPGuiStatusBar] = protocol.ChromePayload{Status: status}
	footer := ansi.Strip(model.renderStatusSegments(status))
	if !strings.Contains(footer, "More ›") || !strings.Contains(footer, "SPC a ?") {
		t.Fatalf("a fitting filename must yield to the minimum recovery lane: %q", footer)
	}
	status.PendingKeys = strings.Repeat("9", 40)
	next, _ := model.Update(tea.WindowSizeMsg{Width: 20, Height: 24})
	model = next.(Model)
	footer = ansi.Strip(model.renderStatusSegments(status))
	if lipgloss.Width(footer) != 20 || !strings.Contains(footer, "NORMAL") || !strings.Contains(footer, model.modelinePendingText(status)) || !strings.Contains(footer, "More") {
		t.Fatalf("tiny combined overflow displaced pending keys or mode: %q", footer)
	}
}

// A notice that names next steps is an answer: its message reads in the chrome text colour at normal weight, as on macOS, not in the bold warning colour other echo text uses.
func TestANoticeWithNextStepsDrawsItsMessageAsChromeTextNotAWarning(t *testing.T) {
	model := noticeModel(120)
	status := model.chrome[generated.OPGuiStatusBar].Status
	p := model.palette()

	want := lipgloss.NewStyle().Foreground(p.ChromeText()).Background(p.ChromeSurface()).Render(status.Message)
	if got, actions := model.renderStatusMessage(status); got != want || !actions {
		t.Fatalf("the notice message should be chrome text at normal weight:\n got %q\nwant %q", got, want)
	}

	plain := status
	plain.MessageActions = nil
	warning := lipgloss.NewStyle().Bold(true).Foreground(p.Warning()).Background(p.ChromeSurface()).Render(plain.Message)
	if got, actions := model.renderStatusMessage(plain); got != warning || actions {
		t.Fatalf("echo text without next steps keeps its own treatment, got %q", got)
	}
}

func TestAnOperationWithTheSameTextAsANoticeDoesNotDrawItsActions(t *testing.T) {
	model := noticeModel(120)
	operation := testOperation(1, generated.OperationStatusRunning, "Looking for code actions")
	model.feedback.transition(&operation, feedbackTestStart)
	status := model.chrome[generated.OPGuiStatusBar].Status
	status.Message, _, _ = model.feedback.presentation()

	view := ansi.Strip(model.renderStatusSegments(status))
	if !strings.Contains(view, status.Message) || strings.Contains(view, "ask Minga") {
		t.Fatalf("the active operation should show its text without the notice's next step: %q", view)
	}
}
