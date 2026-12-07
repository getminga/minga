package ui

import (
	"bytes"
	"strconv"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
	"github.com/getminga/minga/go/internal/tasks"
)

func tasksDrawerModel(t *testing.T, focused uint8) Model {
	t.Helper()
	model := New(100, 24, nil)
	model.chrome = map[byte]protocol.ChromePayload{
		generated.OPGuiTasksDrawer: {TasksDrawer: generated.GuiTasksDrawerFields{
			Visible: 1, Focused: focused, Name: "*minga-tasks*", Title: "Minga Tasks",
			KeyOffer: 51,
			Counts:   []generated.TasksDrawerCount{{State: 2, Count: 1}, {State: 1, Count: 2}},
			Hints:    []generated.TasksDrawerHint{{Key: "/", Label: "Filter"}, {Key: "esc", Label: "Clear filter"}, {Key: "j/k", Label: "move"}, {Key: "q", Label: "close"}},
			Rows: []generated.TasksDrawerRow{
				{
					ID: "t1", Flags: tasks.Selected, State: 2, Title: "Add tests for the classifier",
					Words: "Needs you · wants to change a file", Age: "2m",
					Detail:        []generated.TasksDrawerLine{{Text: "Create test/usage_limit_test.exs +86"}},
					Actions:       []generated.TasksDrawerHint{{Key: "y", Label: "Approve once"}, {Key: "n", Label: "Deny"}},
					ApprovalOffer: 51,
				},
				{ID: "t2", State: 1, Title: "Show the plan limit", Words: "Running edit_file", Age: "4m"},
				{ID: "t2.s1", Depth: 1, Flags: tasks.LastChild, State: 1, Title: "Fact-check", Words: "Working", Age: "now"},
			},
		}},
	}
	model.surfacePlacements = []generated.SurfacePlacement{{
		SurfaceID: surfaceIDTasksDrawer, Rect: generated.Rect{Row: 12, Col: 0, Width: 100, Height: 9}, Z: 175, HitKind: 8,
	}}
	model.layout = model.computeLayout()
	model.viewport.SetHeight(model.layout.body.Height)
	model.viewport.SetContent(model.content())
	_ = model.View()
	return model
}

func TestTasksDrawerIsARealSplitWithItsHeaderRowsAndHints(t *testing.T) {
	model := tasksDrawerModel(t, 1)
	if model.layout.drawer.Height != 9 || model.layout.body.Y+model.layout.body.Height > model.layout.drawer.Y {
		t.Fatalf("the editor body must end above the drawer: body=%+v drawer=%+v", model.layout.body, model.layout.drawer)
	}
	lines := model.renderTasksDrawer(model.chrome[generated.OPGuiTasksDrawer].TasksDrawer, 100, 9)
	text := ansi.Strip(strings.Join(lines, "\n"))
	for _, want := range []string{"*minga-tasks*", "Minga Tasks", "◉ 1", "◐ 2", "◉", "Add tests for the classifier",
		"Needs you · wants to change a file", "Create test/usage_limit_test.exs +86", "y Approve once", "n Deny",
		"└─", "Fact-check", "j/k move", "q close", "╭", "╰"} {
		if !strings.Contains(text, want) {
			t.Fatalf("drawer is missing %q:\n%s", want, text)
		}
	}
	for _, line := range lines {
		if width := ansi.StringWidth(line); width != 100 {
			t.Fatalf("every drawer line fills the split, got width %d: %q", width, ansi.Strip(line))
		}
	}
}

func TestTasksDrawerClicksUseTheFlushedRowOffer(t *testing.T) {
	model := tasksDrawerModel(t, 1)
	shown := model.View()
	approve := clickAt(waitForZone(t, model, zoneIDTasksDrawerAction("t1", "y")))
	row := clickAt(waitForZone(t, model, zoneIDTasksDrawerRow("t2.s1")))
	close := clickAt(waitForZone(t, model, tasksDrawerCloseZone))
	filter := clickAt(waitForZone(t, model, tasksDrawerFilterZone))
	clear := clickAt(waitForZone(t, model, tasksDrawerClearFilterZone))
	drawer := model.layout.drawer
	empty := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: drawer.X + 2, Y: drawer.Y + drawer.Height - 2})

	replaced := model.chrome[generated.OPGuiTasksDrawer]
	replaced.TasksDrawer.Rows[0].ApprovalOffer = 52
	replaced.TasksDrawer.KeyOffer = 52
	model.chrome[generated.OPGuiTasksDrawer] = replaced
	next := model.View()

	for _, test := range []struct {
		view  tea.View
		click tea.MouseClickMsg
		want  []byte
	}{
		{shown, approve, protocol.EncodeGUITasksDrawerAction("t1", "y", 51, true)},
		{next, approve, protocol.EncodeGUITasksDrawerAction("t1", "y", 52, true)},
		{shown, row, protocol.EncodeGUITasksDrawerAction("t2.s1", "select", 0, false)},
		{shown, close, protocol.EncodeGUITasksDrawerAction("", "q", 0, false)},
		{shown, filter, protocol.EncodeGUITasksDrawerAction("", "/", 0, false)},
		{shown, clear, protocol.EncodeGUITasksDrawerAction("", "esc", 0, false)},
		{shown, empty, protocol.EncodeGUITasksDrawerAction("", "focus", 0, false)},
	} {
		test.view.OnMouse(test.click)
		if got := model.presentedClick.take(); !got.claimed || !bytes.Equal(got.packet, test.want) {
			t.Fatalf("published click at %v sent %x, want %x", test.click.Mouse(), got.packet, test.want)
		}
	}
}

func TestTasksOutputOffersExactRecoveryAtBothWidths(t *testing.T) {
	model := tasksDrawerModel(t, 1)
	model.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 14}}
	drawer := model.chrome[generated.OPGuiTasksDrawer]
	drawer.TasksDrawer.View = 2
	drawer.TasksDrawer.Name, drawer.TasksDrawer.Title = "*minga-output*", "Read only"
	drawer.TasksDrawer.ViewTitle = "◆ Failed · Run tests\nOpen test/first.exs:3"
	drawer.TasksDrawer.ViewLines = []generated.TasksDrawerLine{{Text: "$ shell: mix test"}, {Text: "failure bytes: α  β"}}
	drawer.TasksDrawer.Hints = []generated.TasksDrawerHint{{Key: "r", Label: "Retry"}, {Key: "f", Label: "Ask Minga to fix"}, {Key: "↩", Label: "Open file:line"}, {Key: "j/k", Label: "scroll"}, {Key: "q", Label: "Back"}}
	drawer.TasksDrawer.KeyOffer = 82
	model.chrome[generated.OPGuiTasksDrawer] = drawer
	for _, width := range []int{120, 80} {
		model.width, model.layout.drawer.Width = width, width
		shown := model.View()
		text := ansi.Strip(shown.Content)
		for _, want := range []string{"*minga-output*", "◆ Failed", "Open test/first.exs:3", "$ shell: mix test", "failure bytes: α  β", "r Retry", "f Ask Minga to fix", "↩ Open file:line", "q Back"} {
			if !strings.Contains(text, want) {
				t.Fatalf("%d-column output lost %q:\n%s", width, want, text)
			}
		}
		for _, key := range []string{"r", "f", "↩", "q"} {
			shown.OnMouse(clickAt(waitForZone(t, model, zoneIDTasksOutputAction(key))))
			if got := model.presentedClick.take(); !bytes.Equal(got.packet, protocol.EncodeGUITasksDrawerAction("", key, 82, false)) {
				t.Fatalf("%q pointer did not carry the displayed output offer: %x", key, got.packet)
			}
		}
	}
	// The pinned heading must not hide all reading rows in the compact drawer.
	drawer.TasksDrawer.ViewTitle = "◆ Failed · " + strings.Repeat("long goal ", 100) + "\nOpen " + strings.Repeat("folder/", 100) + "file.ex:3"
	text := ansi.Strip(strings.Join(model.renderTasksDrawer(drawer.TasksDrawer, 80, 9), "\n"))
	if !strings.Contains(text, "$ shell: mix test") {
		t.Fatalf("a long heading displaced the entire retained body:\n%s", text)
	}
}

func TestTasksDrawerKeyKeepsItsPaintedOfferAcrossNewCommits(t *testing.T) {
	packets := make(chan []byte, 16)
	model := tasksDrawerModel(t, 1)
	model.out = packets
	model.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 14}}
	key := tea.KeyPressMsg(tea.Key{Code: 'n', Mod: tea.ModAlt})
	model.View()
	painted := model.tasksKeyboard.current
	if model.View().InputBinding != painted.binding {
		t.Fatal("unchanged paints did not retain the same key binding")
	}
	replaced := model.chrome[generated.OPGuiTasksDrawer]
	replaced.TasksDrawer.KeyOffer = 52
	replaced.TasksDrawer.Rows[0].ApprovalOffer = 52
	model.chrome[generated.OPGuiTasksDrawer] = replaced
	model.View()
	fresh := model.tasksKeyboard.current
	repeated := tea.KeyPressMsg(tea.Key{Code: 'n', Mod: tea.ModAlt, IsRepeat: true})
	replaced.TasksDrawer.KeyOffer = 0
	replaced.TasksDrawer.Rows[0].ApprovalOffer = 0
	model.chrome[generated.OPGuiTasksDrawer] = replaced
	model.View()
	answerless := model.tasksKeyboard.current

	for _, tt := range []struct {
		key       tea.Msg
		committed uint64
		want      uint64
	}{
		{painted.capture(key), 52, 51},
		{fresh.capture(key), 52, 52},
		{fresh.capture(repeated), 52, 0},
		{answerless.capture(key), 52, 0},
	} {
		replaced.TasksDrawer.KeyOffer = tt.committed
		model.chrome[generated.OPGuiTasksDrawer] = replaced
		result, _ := model.Update(tt.key)
		model = result.(Model)
		select {
		case got := <-packets:
			if want := protocol.EncodeGUITasksDrawerKey('n', protocol.ModAlt, tt.want, tt.want != 0); !bytes.Equal(got, want) {
				t.Fatalf("captured key sent %x, want %x", got, want)
			}
		default:
			t.Fatal("captured Tasks key lost its origin")
		}
	}

	// A still-visible drawer does not capture keys while the source owns them.
	model.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 0}}
	if model.View().InputBinding != nil {
		t.Fatal("a visible, unfocused drawer must not bind source keys")
	}
	model.Update(key)
	select {
	case got := <-packets:
		if cp, mods, ok := protocol.KeyPressIdentity(got); !ok || cp != 'n' || mods != protocol.ModAlt {
			t.Fatalf("source key was not preserved as editor input: %x", got)
		}
	default:
		t.Fatal("source key was not sent")
	}
}

func TestClippedTasksRequestCannotPublishApprovalAuthority(t *testing.T) {
	model := tasksDrawerModel(t, 1)
	model.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 14}}
	visible := model.View()
	if model.tasksKeyboard.current == nil || model.tasksKeyboard.current.offer != 51 {
		t.Fatal("a fully shown approval did not carry its offer")
	}
	// Three rows fit the frame and selected row heading, not its target.
	model.layout.drawer.Height = 3
	clipped := model.View()
	if !strings.Contains(clipped.Content, "Add tests for the classifier") || strings.Contains(clipped.Content, "usage_limit_test.exs") {
		t.Fatalf("wanted a visible heading and clipped target:\n%s", ansi.Strip(clipped.Content))
	}
	if clipped.InputBinding == nil || clipped.InputBinding == visible.InputBinding ||
		model.tasksKeyboard.current.offer != 51 || model.tasksKeyboard.current.targetVisible {
		t.Fatal("a clipped request must retain its exact reveal offer without approval authority")
	}
	packets := make(chan []byte, 1)
	model.out = packets
	model.Update(model.tasksKeyboard.current.capture(tea.KeyPressMsg(tea.Key{Code: '=', Text: "="})))
	select {
	case got := <-packets:
		if !bytes.Equal(got, protocol.EncodeGUITasksDrawerKey('=', 0, 51, false)) {
			t.Fatalf("clipped reveal sent %x", got)
		}
	default:
		t.Fatal("clipping swallowed the reveal key")
	}
	click := clickAt(waitForZone(t, model, zoneIDTasksDrawerRow("t1")))
	click.Button = tea.MouseRight
	clipped.OnMouse(click)
	if got := model.presentedClick.take(); !bytes.Equal(got.packet, protocol.EncodeGUIActMenuTasksTarget("t1", 51)) {
		t.Fatalf("clipped right-click lost the presented request offer: %x", got.packet)
	}
}

func TestTasksApprovalLabelsDistinguishLongTargetsAt80By24(t *testing.T) {
	packets := make(chan []byte, 1)
	model := tasksDrawerModel(t, 1)
	model.out = packets
	model.width, model.layout.drawer.Width = 80, 80
	drawer := model.chrome[generated.OPGuiTasksDrawer]
	menu := generated.GuiActMenuFields{
		Visible: 1, BoundKeys: 1, AnchorRow: actMenuCenter, AnchorColumn: actMenuCenter,
		Lead: []generated.ActMenuRow{{ID: 1, Key: "y", Label: "Approve once"}},
	}
	prefix := "Edit apps/" + strings.Repeat("the-common-path/", 7)
	key := tea.KeyPressMsg(tea.Key{Code: 'y', Text: "y"})
	checkKey := func(want []byte) {
		t.Helper()
		model.Update(model.tasksKeyboard.current.capture(key))
		select {
		case got := <-packets:
			if !bytes.Equal(got, want) {
				t.Fatalf("painted key sent %x, want %x", got, want)
			}
		default:
			t.Fatal("painted key was not sent")
		}
	}
	for index, filename := range []string{"api.txt", "web.txt"} {
		title := prefix + filename
		offer := uint64(51 + index)
		drawer.TasksDrawer.Rows[0].Detail[0].Text = title
		drawer.TasksDrawer.Rows[0].ApprovalOffer = offer
		drawer.TasksDrawer.KeyOffer = offer
		drawer.TasksDrawer.View = tasks.ListView
		model.chrome[generated.OPGuiTasksDrawer] = drawer
		delete(model.chrome, generated.OPGuiActMenu)
		model.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 14}}
		shown := model.View()
		if !strings.Contains(ansi.Strip(shown.Content), filename) {
			t.Fatalf("selected request lost its filename in the 80×24 drawer:\n%s", ansi.Strip(shown.Content))
		}
		checkKey(protocol.EncodeGUITasksDrawerKey('y', 0, offer, true))
		shown.OnMouse(clickAt(waitForZone(t, model, zoneIDTasksDrawerAction("t1", "y"))))
		if got := model.presentedClick.take(); !bytes.Equal(got.packet, protocol.EncodeGUITasksDrawerAction("t1", "y", offer, true)) {
			t.Fatalf("drawer click = %x for %s", got.packet, filename)
		}

		drawer.TasksDrawer.View, drawer.TasksDrawer.ViewTitle = tasks.DiffView, title
		model.chrome[generated.OPGuiTasksDrawer] = drawer
		if shown := model.View(); !strings.Contains(ansi.Strip(shown.Content), filename) {
			t.Fatalf("Diff clipped the request filename on 80×24:\n%s", ansi.Strip(shown.Content))
		}
		checkKey(protocol.EncodeGUITasksDrawerKey('y', 0, offer, true))

		menu.OfferID, menu.Title = uint64(61+index), title
		model.chrome[generated.OPGuiActMenu] = protocol.ChromePayload{ActMenu: menu}
		model.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 16}}
		menuView := model.View()
		if !strings.Contains(ansi.Strip(menuView.Content), filename) {
			t.Fatalf("Act menu clipped the request filename on 80×24:\n%s", ansi.Strip(menuView.Content))
		}
		checkKey(protocol.EncodeGUIActMenuKey(menu.OfferID, 'y', 0, true))
		_, painted := model.floatingActMenu()
		if len(painted.rows) != 1 {
			t.Fatal("wrapped title displaced the decision button")
		}
		box := painted.rows[0].box
		click := tea.MouseClickMsg(tea.Mouse{X: box.X, Y: box.Y, Button: tea.MouseLeft})
		menuView.OnMouse(click)
		if got := model.presentedClick.take(); !bytes.Equal(got.packet, protocol.EncodeGUIBoundActMenuAction(menu.OfferID, 1, true)) {
			t.Fatalf("Act menu click = %x for %s", got.packet, filename)
		}
	}

	// A label that cannot fit still emits menu-specific keys without decision authority.
	menu.Title = strings.Repeat("too long to fit/", 160)
	model.chrome[generated.OPGuiActMenu] = protocol.ChromePayload{ActMenu: menu}
	clippedMenu := model.View()
	checkKey(protocol.EncodeGUIActMenuKey(menu.OfferID, 'y', 0, false))
	_, painted := model.floatingActMenu()
	if len(painted.rows) != 1 {
		t.Fatal("clipped menu request hid the existing pointer control")
	}
	box := painted.rows[0].box
	clippedMenu.OnMouse(tea.MouseClickMsg(tea.Mouse{X: box.X, Y: box.Y, Button: tea.MouseLeft}))
	if got := model.presentedClick.take(); !bytes.Equal(got.packet, protocol.EncodeGUIBoundActMenuAction(menu.OfferID, 1, false)) {
		t.Fatalf("clipped menu pointer sent authority: %x", got.packet)
	}
}

func TestTasksComposedTextFiltersOnlyTheCapturedActMenu(t *testing.T) {
	packets := make(chan []byte, 4)
	model := tasksDrawerModel(t, 1)
	model.out = packets
	const text = "y\u0301"
	key := tea.KeyPressMsg(tea.Key{Code: 'y', Text: text})
	model.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 14}}
	model.View()
	drawerKey := model.tasksKeyboard.current.capture(key)
	model.Update(drawerKey)
	if len(packets) != 0 {
		t.Fatal("a composed key must not invoke the drawer's approval shortcut")
	}

	model.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 16}}
	model.chrome[generated.OPGuiActMenu] = protocol.ChromePayload{ActMenu: generated.GuiActMenuFields{Visible: 1, OfferID: 61, BoundKeys: 1}}
	model.View()
	menu := model.tasksKeyboard.current
	menuKey := menu.capture(key)
	menuPaste := menu.capturePaste(tea.PasteMsg{Content: text})
	model.chrome[generated.OPGuiActMenu] = protocol.ChromePayload{ActMenu: generated.GuiActMenuFields{Visible: 1, OfferID: 62, BoundKeys: 1}}
	for _, input := range []tea.Msg{menuKey, menuPaste} {
		model.Update(input)
		select {
		case got := <-packets:
			if want := protocol.EncodeGUIActMenuFilterText(61, text); !bytes.Equal(got, want) {
				t.Fatalf("composed text sent %x, want the original menu's entire text %x", got, want)
			}
		default:
			t.Fatal("composed text was dropped instead of going to the menu filter")
		}
	}
}

func TestHiddenTasksDrawerReservesNothing(t *testing.T) {
	model := New(100, 24, nil)
	model.chrome = map[byte]protocol.ChromePayload{generated.OPGuiTasksDrawer: {}}
	model.layout = model.computeLayout()
	if model.layout.drawer.Height != 0 || model.tasksDrawerLayer() != nil {
		t.Fatal("a hidden drawer takes no rows and paints nothing")
	}
}

func TestTasksDrawerShowsADiffFromItsOffsetAndAsksItsQuestion(t *testing.T) {
	model := New(100, 24, nil)
	drawer := generated.GuiTasksDrawerFields{
		Visible: 1, Focused: 1, Name: "*minga-tasks*", Title: "Minga Tasks",
		View: tasks.DiffView, ViewTitle: "Add tests · Create a_test.exs +2", ViewOffset: 1,
		ViewLines: []generated.TasksDrawerLine{{Text: "@@ -0,0 +1,2 @@"}, {Text: "+ defmodule ATest do"}, {Text: "+ end"}},
		Prompt:    "Stop “Plan limit”? y stop · n keep it running",
	}
	text := ansi.Strip(strings.Join(model.renderTasksDrawer(drawer, 100, 8), "\n"))
	for _, want := range []string{"Add tests · Create a_test.exs +2", "+ defmodule ATest do", "+ end", "Stop “Plan limit”?"} {
		if !strings.Contains(text, want) {
			t.Fatalf("diff view is missing %q:\n%s", want, text)
		}
	}
	if strings.Contains(text, "@@ -0,0") {
		t.Fatalf("the view starts at the BEAM's offset:\n%s", text)
	}
}

func TestTasksDrawerKeepsTheSelectedRowOnScreen(t *testing.T) {
	model := New(100, 24, nil)
	rows := []generated.TasksDrawerRow{}
	for _, title := range []string{"one", "two", "three", "four", "five", "six", "seven"} {
		rows = append(rows, generated.TasksDrawerRow{ID: title, State: 1, Title: title, Words: "Working"})
	}
	rows[6].Flags = tasks.Selected
	drawer := generated.GuiTasksDrawerFields{Visible: 1, Focused: 1, Name: "*minga-tasks*", Title: "Minga Tasks", Rows: rows}
	text := ansi.Strip(strings.Join(model.renderTasksDrawer(drawer, 100, 6), "\n"))
	if !strings.Contains(text, "seven") || strings.Contains(text, " one ") {
		t.Fatalf("the selected last row must be visible in a short drawer:\n%s", text)
	}
}

func TestTasksDrawerLongWordsNeverRunIntoTheActions(t *testing.T) {
	model := New(100, 24, nil)
	row := generated.TasksDrawerRow{
		ID: "t1", State: 5, Title: "Edit lib/another.ex: add the line at the end of the file", Age: "now",
		Words:   "Failed · did not start: no model is set up (SPC a S m picks one) and more words here",
		Actions: []generated.TasksDrawerHint{{Key: "o", Label: "Output"}},
	}
	line := ansi.Strip(model.tasksDrawerRowLines(row, 100, true, tasksDrawerColumnsForRows([]generated.TasksDrawerRow{row}, 100))[0])
	if ansi.StringWidth(line) != 100 || !strings.Contains(line, " o Output") {
		t.Fatalf("the action keeps its gap and the row its width: %q", line)
	}
}

func TestEmptyTasksDrawerSaysWhatHappenedAndItsStepsRunTheirCommands(t *testing.T) {
	model := New(100, 24, nil)
	model.chrome = map[byte]protocol.ChromePayload{
		generated.OPGuiTasksDrawer: {TasksDrawer: generated.GuiTasksDrawerFields{
			Visible: 1, Focused: 1, Name: "*minga-tasks*", Title: "Minga Tasks",
			Hints:    []generated.TasksDrawerHint{{Key: "↩", Label: "run"}, {Key: "q", Label: "close"}},
			HasEmpty: 1,
			Empty: generated.EmptyList{
				Title: "No one's at the table yet.",
				Why:   "Give Minga a task. Each one gets its own conversation, review and place in the modeline.",
				Actions: []generated.EmptyListAction{
					{ID: "agent_new_task", Key: "c", Label: "New task"},
					{ID: "agent_session_history", Key: "SPC a S h", Label: "Resume an earlier session"},
				},
			},
		}},
	}
	model.surfacePlacements = []generated.SurfacePlacement{{
		SurfaceID: surfaceIDTasksDrawer, Rect: generated.Rect{Row: 12, Col: 0, Width: 100, Height: 9}, Z: 175, HitKind: 8,
	}}
	model.layout = model.computeLayout()
	shown := model.View()

	text := ansi.Strip(strings.Join(model.renderTasksDrawer(model.chrome[generated.OPGuiTasksDrawer].TasksDrawer, 100, 9), "\n"))
	for _, want := range []string{"No one's at the table yet.", "Give Minga a task.", "c", "New task", "SPC a S h", "Resume an earlier session"} {
		if !strings.Contains(text, want) {
			t.Fatalf("empty drawer is missing %q:\n%s", want, text)
		}
	}

	step := waitForZone(t, model, zoneIDTasksDrawerEmptyAction(1))
	shown.OnMouse(clickAt(step))
	if hit := model.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, protocol.EncodeGUITasksDrawerAction("", "empty:agent_session_history", 0, false)) {
		t.Fatalf("a next step runs its command, claimed=%v packet=%v", hit.claimed, hit.packet)
	}
}

func TestNarrowTasksDrawerRowsCutWithEllipsisAndKeepTheirGaps(t *testing.T) {
	model := tasksDrawerModel(t, 1)
	row := generated.TasksDrawerRow{
		ID: "t9", State: 3, Title: "Refactor the picker sources so every source owns its own fetch",
		Words: "Waiting · rate limited, retry in 40 s", Age: "now",
		Actions: []generated.TasksDrawerHint{{Key: "r", Label: "Retry now"}},
	}
	line := ansi.Strip(model.tasksDrawerRowLines(row, 60, true, tasksDrawerColumnsForRows([]generated.TasksDrawerRow{row}, 60))[0])
	if !strings.Contains(line, "…") {
		t.Fatalf("a cut title or state reason ends in an ellipsis: %q", line)
	}
	if strings.Contains(line, "sr Retry") || strings.Contains(line, "0r Retry") {
		t.Fatalf("the state words must not run into the action: %q", line)
	}
	if !strings.Contains(line, "  r Retry now") {
		t.Fatalf("a gap separates the state words from the action: %q", line)
	}

	asking := generated.TasksDrawerRow{
		ID: "t1", Flags: tasks.Selected, State: 2, Title: "Add tests",
		Words: "Needs you · wants to change a file", Age: "2m",
		Detail: []generated.TasksDrawerLine{{Text: "Create test/usage_limit_test.exs +86"}},
		Actions: []generated.TasksDrawerHint{
			{Key: "y", Label: "Approve once"}, {Key: "a", Label: "Always for this session"},
			{Key: "t", Label: "This turn"}, {Key: "n", Label: "Deny"}, {Key: "=", Label: "Show diff"},
		},
	}
	lines := model.tasksDrawerRowLines(asking, 50, true, tasksDrawerColumnsForRows([]generated.TasksDrawerRow{asking}, 50))
	answers := make([]string, 0, len(lines))
	for _, line := range lines[2:] {
		answers = append(answers, ansi.Strip(line))
	}
	if len(answers) < 2 {
		t.Fatalf("answers that do not fit wrap onto another line: %q", answers)
	}
	for _, line := range answers {
		if ansi.StringWidth(line) != 50 || !strings.HasSuffix(line, " ") {
			t.Fatalf("every answer line fills the row and keeps its trailing inset: %q", line)
		}
	}
	joined := strings.Join(answers, "\n")
	for _, want := range []string{"y Approve once", "a Always for this session", "t This turn", "n Deny", "= Show diff"} {
		if !strings.Contains(joined, want) {
			t.Fatalf("every answer stays visible and whole, %q is missing: %q", want, answers)
		}
	}
}

func TestNarrowTasksDrawerViewHeadingKeepsItsTrailingInset(t *testing.T) {
	model := New(100, 24, nil)
	drawer := generated.GuiTasksDrawerFields{
		Visible: 1, Focused: 1, Name: "*minga-tasks*", Title: "Minga Tasks", View: tasks.DiffView,
		ViewTitle: "Add tests for the usage-limit classifier · Create test/minga_agent/usage_limit_test.exs +86",
		ViewLines: []generated.TasksDrawerLine{{Text: "+ defmodule ATest do"}},
	}
	lines := model.tasksDrawerViewLines(drawer, 60, 4)
	heading, continuation := ansi.Strip(lines[0]), ansi.Strip(lines[1])
	if ansi.StringWidth(heading) != 60 || !strings.HasSuffix(heading, " ") ||
		!strings.Contains(continuation, "usage_limit_test.exs +86") {
		t.Fatalf("wrapped target lost its trailing inset or filename: %q / %q", heading, continuation)
	}
}

func TestTasksDrawerColumnsAndPresentedActionsAtWideAndCompactWidths(t *testing.T) {
	for _, width := range []int{120, 80} {
		model := tasksDrawerModel(t, 1)
		model.width, model.layout.drawer.Width = width, width
		drawer := model.chrome[generated.OPGuiTasksDrawer]
		rows := drawer.TasksDrawer.Rows
		rows[0].Title = strings.Repeat("Long goal ", 12)
		rows[0].Actions = []generated.TasksDrawerHint{
			{Key: "y", Label: "Approve once"},
			{Key: "a", Label: "Always for this session"},
			{Key: "t", Label: "This turn"},
			{Key: "n", Label: "Deny"},
			{Key: "=", Label: "Show diff"},
			{Key: "↩", Label: "Open conversation"},
		}
		rows[1].Actions = []generated.TasksDrawerHint{{Key: "i", Label: "Inspect"}}
		rows[2].Actions = []generated.TasksDrawerHint{{Key: "r", Label: "Retry now"}}
		model.chrome[generated.OPGuiTasksDrawer] = drawer
		view := model.View()
		text := ansi.Strip(view.Content)
		stateColumn := -1
		actionColumn := -1
		for _, line := range strings.Split(text, "\n") {
			for _, label := range []string{"Needs you · wants to change a file", "Running edit_file", "Working"} {
				if i := strings.Index(line, label); i >= 0 {
					col := ansi.StringWidth(line[:i])
					if stateColumn != -1 && stateColumn != col {
						t.Fatalf("%d columns: %q at %d, wanted %d", width, label, col, stateColumn)
					}
					stateColumn = col
				}
			}
			for _, label := range []string{"i Inspect", "r Retry now"} {
				if i := strings.Index(line, label); i >= 0 {
					col := ansi.StringWidth(line[:i])
					if actionColumn != -1 && actionColumn != col {
						t.Fatalf("%d columns: %q at %d, wanted %d", width, label, col, actionColumn)
					}
					actionColumn = col
				}
			}
		}
		for _, label := range []string{"…", "Needs you · wants to change a file", "Running edit_file", "Working", "i Inspect", "r Retry now"} {
			if !strings.Contains(text, label) {
				t.Fatalf("%d columns: %q missing:\n%s", width, label, text)
			}
		}
		for _, action := range rows[0].Actions {
			if !strings.Contains(text, action.Key+" "+action.Label) {
				t.Fatalf("%d columns: action %q missing:\n%s", width, action.Label, text)
			}
			view.OnMouse(clickAt(waitForZone(t, model, zoneIDTasksDrawerAction(rows[0].ID, action.Key))))
			if got := model.presentedClick.take(); !bytes.Equal(got.packet, protocol.EncodeGUITasksDrawerAction(rows[0].ID, action.Key, 51, true)) {
				t.Fatalf("%d columns: action %q sent %x", width, action.Label, got.packet)
			}
		}
	}
}

func TestTasksDrawerSelectedActivityWrapsAtPathBoundaries(t *testing.T) {
	model := tasksDrawerModel(t, 1)
	model.width, model.layout.drawer.Width = 80, 80
	drawer := model.chrome[generated.OPGuiTasksDrawer]
	const path = "lib/native/usage_limit/provider_retry_and_reset_times/retry_classifier.ex"
	drawer.TasksDrawer.Rows = []generated.TasksDrawerRow{
		{ID: "working", State: 1, Flags: tasks.Selected, Title: "Clarify the retry classifier",
			Words: "Editing " + path + " · step 2 of 3", Age: "now",
			Actions: []generated.TasksDrawerHint{{Key: "i", Label: "Inspect"}, {Key: "↩", Label: "Open"}}},
	}
	model.chrome[generated.OPGuiTasksDrawer] = drawer
	text := ansi.Strip(model.View().Content)
	for _, want := range []string{"retry_classifier.ex", "step 2 of 3", "i Inspect"} {
		if !strings.Contains(text, want) {
			t.Fatalf("the activity split %q:\n%s", want, text)
		}
	}
}

func TestTasksDrawerSelectedRetryIdentityAndCountsStayReadable(t *testing.T) {
	for _, width := range []int{120, 80} {
		model := tasksDrawerModel(t, 1)
		model.width, model.layout.drawer.Width = width, width
		drawer := model.chrome[generated.OPGuiTasksDrawer]
		drawer.TasksDrawer.Counts = []generated.TasksDrawerCount{{State: 3, Count: 1}, {State: 4, Count: 1}}
		const goal = "Refactor the picker sources so every source owns its own fetch"
		drawer.TasksDrawer.Rows = []generated.TasksDrawerRow{
			{ID: "waiting", State: 3, Flags: tasks.Selected, Title: goal,
				Words: "Waiting · retry in 123 s · " + strings.Repeat("provider busy ", 20), Age: "now",
				Actions: []generated.TasksDrawerHint{{Key: "r", Label: "Retry now"}}},
			{ID: "stopped", State: 4, Title: "Rename the queue buffer", Words: "Stopped", Age: "2m",
				Actions: []generated.TasksDrawerHint{{Key: "r", Label: "Continue"}, {Key: "o", Label: "Output"}}},
		}
		model.chrome[generated.OPGuiTasksDrawer] = drawer
		view := model.View()
		text := ansi.Strip(view.Content)
		for _, want := range []string{goal, "1 Waiting", "1 Stopped", "retry in 123 s", "r Retry now", "r Continue"} {
			if !strings.Contains(text, want) {
				t.Fatalf("%d columns: missing %q:\n%s", width, want, text)
			}
		}
		view.OnMouse(clickAt(waitForZone(t, model, zoneIDTasksDrawerAction("waiting", "r"))))
		if got := model.presentedClick.take(); !bytes.Equal(got.packet, protocol.EncodeGUITasksDrawerAction("waiting", "r", 0, false)) {
			t.Fatalf("%d columns: retry hit %x", width, got.packet)
		}
		click := clickAt(waitForZone(t, model, zoneIDTasksDrawerRow("waiting")))
		click.Button = tea.MouseRight
		view.OnMouse(click)
		if got := model.presentedClick.take(); !bytes.Equal(got.packet, protocol.EncodeGUIActMenuTasksTarget("waiting", 0)) {
			t.Fatalf("%d columns: identity inspection hit %x", width, got.packet)
		}
	}
}

func TestFocusedTasksDrawerDimsSourceButKeepsCursorAndSelectedInk(t *testing.T) {
	model := tasksDrawerModel(t, 0)
	model.putWindow(protocol.WindowContent{
		ID: 7, Rows: []protocol.WindowRow{{Text: "editor stays visible"}}, CursorVisible: true, CursorCol: 4,
		GeometrySet: true, Geometry: protocol.PaneGeometry{
			ContentRect: protocol.Rect{Width: 100, Height: 1}, TextRect: protocol.Rect{Width: 100, Height: 1},
		},
	})
	model.viewport.SetContent(model.content())
	source := model.View()
	drawer := model.chrome[generated.OPGuiTasksDrawer]
	drawer.TasksDrawer.Focused = 1
	model.chrome[generated.OPGuiTasksDrawer] = drawer
	focused := model.View()
	drawer.TasksDrawer.Focused = 0
	model.chrome[generated.OPGuiTasksDrawer] = drawer
	restored := model.View()
	before := lipgloss.NewCanvas(100, 24).Compose(lipgloss.NewLayer(source.Content))
	after := lipgloss.NewCanvas(100, 24).Compose(lipgloss.NewLayer(focused.Content))
	back := lipgloss.NewCanvas(100, 24).Compose(lipgloss.NewLayer(restored.Content))
	a, b, c := before.CellAt(0, 0), after.CellAt(0, 0), back.CellAt(0, 0)
	if a.Content != "e" || b.Content != a.Content || c.Content != a.Content || b.Style.Equal(&a.Style) || !c.Style.Equal(&a.Style) {
		t.Fatalf("source cells did not dim and restore: %+v / %+v / %+v", a, b, c)
	}
	if source.Cursor == nil || focused.Cursor == nil || *source.Cursor != *focused.Cursor {
		t.Fatalf("focused Tasks changed the source cursor: %+v / %+v", source.Cursor, focused.Cursor)
	}
	x, y := actMenuCell(t, focused, "Needs you · wants to change a file")
	titleX, _ := actMenuCell(t, focused, "Add tests for the classifier")
	if after.CellAt(x, y).Style.Fg != after.CellAt(titleX, y).Style.Fg ||
		before.CellAt(x, y).Style.Fg != before.CellAt(titleX, y).Style.Fg {
		t.Fatal("selected state words must have the same readable ink as the goal, even when unfocused")
	}
	if after.CellAt(x, y).Style.Bg == before.CellAt(x, y).Style.Bg {
		t.Fatal("the selected fill must distinguish focused and unfocused Tasks")
	}
}

func TestTerminalFocusKeepsTasksAndSourcePresentation(t *testing.T) {
	model := tasksDrawerModel(t, 1)
	model.putWindow(protocol.WindowContent{
		ID: 7, Rows: []protocol.WindowRow{{Text: "editor stays visible"}}, CursorVisible: true, CursorCol: 4,
		GeometrySet: true, Geometry: protocol.PaneGeometry{
			ContentRect: protocol.Rect{Width: 100, Height: 1}, TextRect: protocol.Rect{Width: 100, Height: 1},
		},
	})
	model.viewport.SetContent(model.content())
	before := model.View()
	if before.Cursor == nil {
		t.Fatal("source cursor must remain visible")
	}
	for _, transition := range []struct {
		msg   tea.Msg
		quiet bool
	}{
		{capabilityTimeoutMsg{}, false},
		{tea.BlurMsg{}, true},
		{tea.FocusMsg{}, false},
	} {
		updated, _ := model.Update(transition.msg)
		model = updated.(Model)
		view := model.View()
		if view.Cursor == nil || *view.Cursor != *before.Cursor || ansi.Strip(view.Content) != ansi.Strip(before.Content) {
			t.Fatalf("%T changed the task drawer, source text or caret", transition.msg)
		}
		grid := lipgloss.NewCanvas(100, 24).Compose(lipgloss.NewLayer(view.Content))
		border := grid.CellAt(model.layout.drawer.X, model.layout.drawer.Y)
		want := model.palette().Accent()
		if transition.quiet {
			want = model.palette().PopupBorder()
		}
		if border.Content != "╭" || !sameColor(border.Style.Fg, want) {
			t.Fatalf("%T: drawer corner %v, want %v", transition.msg, border, want)
		}
	}
}

// The approval document (board Batch2_minga_approval_diff): the numbered lines, the whole question at normal and
// compact widths, and answers a pointer gives with the diff's own offer, gated like the key on the painted question.
func TestTasksApprovalDiffNumbersLinesAsksWholeAndAnswersByPointer(t *testing.T) {
	path := "test/minga_agent/a/deeply/nested/directory/that/names/the/exact/usage_limit_test.exs"
	for _, size := range []struct{ width, height int }{{120, 40}, {80, 24}} {
		model := tasksDrawerModel(t, 1)
		model.width, model.height = size.width, size.height
		payload := model.chrome[generated.OPGuiTasksDrawer]
		payload.TasksDrawer = generated.GuiTasksDrawerFields{
			Visible: 1, Focused: 1, Name: "*minga-approval*", Title: "Add tests", KeyOffer: 77,
			Counts:    []generated.TasksDrawerCount{{State: 2, Count: 1}},
			View:      tasks.DiffView,
			ViewTitle: "◉ Needs you · Add tests\nwants to create " + path + " +12\nnew file · 12 lines",
			Hints: []generated.TasksDrawerHint{{Key: "y", Label: "once"}, {Key: "a", Label: "always"}, {Key: "t", Label: "this turn"},
				{Key: "n", Label: "deny"}, {Key: "]h", Label: "next"}, {Key: "esc", Label: "back"}},
			Prompt: "Create " + path + "?",
		}
		for n := 1; n <= 12; n++ {
			payload.TasksDrawer.ViewLines = append(payload.TasksDrawer.ViewLines, generated.TasksDrawerLine{Text: "+line " + strconv.Itoa(n), Number: uint32(n)})
		}
		model.chrome[generated.OPGuiTasksDrawer] = payload
		model.surfacePlacements = []generated.SurfacePlacement{{
			SurfaceID: surfaceIDTasksDrawer, Rect: generated.Rect{Row: uint16(size.height - 12), Col: 0, Width: uint16(size.width), Height: 10}, Z: 175, HitKind: 8,
		}}
		model.layout = model.computeLayout()
		shown := model.View()
		text := ansi.Strip(shown.Content)
		flat := strings.ReplaceAll(text, "\n", "")
		if strings.Contains(text, `\n`) || strings.Contains(text, `"◉`) {
			t.Fatalf("%dx%d the header's lines are lines, not a quoted string:\n%s", size.width, size.height, text)
		}
		for _, want := range []string{"◉ Needs you · Add tests", "new file · 12 lines", " 1 +line 1", " 2 +line 2", "y once", "esc back"} {
			if !strings.Contains(text, want) {
				t.Fatalf("%dx%d approval document is missing %q:\n%s", size.width, size.height, want, text)
			}
		}
		// The question wraps rather than cutting the path, so each part of it is on screen.
		for _, part := range strings.Split(path, "/") {
			if !strings.Contains(flat, part) {
				t.Fatalf("%dx%d question lost %q:\n%s", size.width, size.height, part, text)
			}
		}
		presentation := model.tasksPresentation(payload.TasksDrawer)
		if !presentation.KeyVisible || presentation.KeyOffer != 77 {
			t.Fatalf("%dx%d a whole question witnesses its keys: %+v", size.width, size.height, presentation)
		}
		for key, want := range map[string][]byte{
			"y": protocol.EncodeGUITasksDrawerAction("", "y", 77, true),
			"n": protocol.EncodeGUITasksDrawerAction("", "n", 77, true),
		} {
			shown.OnMouse(clickAt(waitForZone(t, model, zoneIDTasksDiffAnswer(key))))
			if hit := model.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, want) {
				t.Fatalf("%dx%d a click on %s answers the shown offer: %v", size.width, size.height, key, hit.packet)
			}
		}
		shown.OnMouse(clickAt(waitForZone(t, model, tasksDiffBackZone)))
		if hit := model.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, protocol.EncodeGUITasksDrawerAction("", "q", 0, false)) {
			t.Fatalf("%dx%d esc back returns to the list: %v", size.width, size.height, hit.packet)
		}
	}
}

func TestTasksApprovalQuestionTooTallForTheDrawerAuthorizesNoKeys(t *testing.T) {
	model := New(100, 24, nil)
	drawer := generated.GuiTasksDrawerFields{
		Visible: 1, Focused: 1, KeyOffer: 9, View: tasks.DiffView, ViewTitle: "◉ Needs you · Add tests",
		Prompt: "Create " + strings.Repeat("deep/", 60) + "a.exs?",
	}
	model.chrome = map[byte]protocol.ChromePayload{generated.OPGuiTasksDrawer: {TasksDrawer: drawer}}
	_ = model.renderTasksDrawer(drawer, 40, 5)
	if model.zones.Get(tasksStopWitnessZone) != nil {
		t.Fatal("a question cut short by the drawer must not witness a decision")
	}
}

// A diff line wider than the compact drawer wraps under a blank gutter, so every character of the evidence is on screen.
func TestTasksApprovalDiffWrapsLinesWiderThanTheCompactDrawer(t *testing.T) {
	model := New(80, 24, nil)
	long := `+      error = %{status: 429, body: %{"error" => %{"type" => "usage_limit_reached"}}} # END`
	drawer := generated.GuiTasksDrawerFields{
		Visible: 1, Focused: 1, View: tasks.DiffView, KeyOffer: 3, ViewTitle: "◉ Needs you · Add tests",
		ViewLines: []generated.TasksDrawerLine{{Text: long, Number: 8}, {Text: "+    end", Number: 9}},
		Prompt:    "Create a_test.exs?",
	}
	lines := model.tasksDrawerViewLines(drawer, 78, 10)
	var text []string
	for _, line := range lines {
		stripped := ansi.Strip(line)
		if ansi.StringWidth(stripped) != 78 {
			t.Fatalf("every row fills the drawer: %q", stripped)
		}
		text = append(text, stripped)
	}
	if !strings.HasPrefix(text[1], " 8 +") || !strings.HasPrefix(text[2], "   ") || strings.TrimSpace(text[2]) == "" || !strings.HasPrefix(text[3], " 9 +") {
		t.Fatalf("a wrapped line continues under a blank gutter before the next numbered line:\n%s", strings.Join(text, "\n"))
	}
	shown := strings.TrimRight(text[1][len(" 8 "):], " ") + strings.TrimSpace(text[2])
	if shown != long {
		t.Fatalf("every character of the wide line is on screen: %q", shown)
	}
}
