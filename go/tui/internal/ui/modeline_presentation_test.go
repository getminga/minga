package ui

import (
	"bytes"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

func TestModelinePresentationRejectsReplacedFacts(t *testing.T) {
	out := make(chan []byte, 64)
	model := New(150, 24, out)
	mode := protocol.StatusSegment{Name: "mode", Text: "NORMAL", Label: "Normal mode · Commands", Key: "SPC", Command: "which_key_open"}
	attention := protocol.StatusSegment{Name: "needs_you", Text: "Needs you", Label: "1 agent needs you", Key: "SPC a l", State: 2, Command: "agent_tasks"}
	file := protocol.StatusSegment{Name: "filename", Text: "a.ex", Label: "a.ex", Key: "SPC ,", Command: "buffer_list"}
	working := protocol.StatusSegment{Name: "minga", Text: "Minga working", Label: "Minga is working", Command: "toggle_agent_split", State: 1}
	done := working
	done.Text, done.Label, done.State = "Minga done", "Minga is done", 3
	commit := func(segments ...protocol.StatusSegment) tea.View {
		model.applyMutation(protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
			Opcode: generated.OPGuiStatusBar, Status: protocol.StatusBar{Left: segments},
		}})
		model = applyTo(t, model)
		return model.View()
	}
	hoverAt := func(view tea.View, point tea.Mouse) tea.View {
		updated, _ := updateFromPublishedView(model, view, tea.MouseMotionMsg(point))
		model = updated.(Model)
		return model.View()
	}
	assertClick := func(view tea.View, point tea.Mouse, command string) {
		t.Helper()
		drainOutboundPackets(out)
		point.Button = tea.MouseLeft
		updated, _ := updateFromPublishedView(model, view, tea.MouseClickMsg(point))
		model = updated.(Model)
		packets := drainOutboundPackets(out)
		if command == "" {
			if len(packets) != 0 {
				t.Fatalf("stale press sent %x", packets)
			}
		} else if len(packets) != 1 || !bytes.Equal(packets[0], protocol.EncodeGUIExecuteCommand(command)) {
			t.Fatalf("press sent %x, want %s", packets, command)
		}
	}
	shown := commit(mode, attention, file, working)
	zone := waitForZone(t, model, zoneIDModelineSegment(1))
	point := tea.Mouse{X: zone.StartX, Y: zone.StartY}
	shown = hoverAt(shown, point)
	if !strings.Contains(ansi.Strip(shown.Content), "1 agent needs you · SPC a l") {
		t.Fatal("attention hover missing")
	}
	pending := commit(mode, file, working)
	if strings.Contains(ansi.Strip(pending.Content), "1 agent needs you") || strings.Contains(ansi.Strip(pending.Content), "a.ex · SPC ,") {
		t.Fatal("stationary hover survived removal or retargeted the filename")
	}
	assertClick(shown, point, "")
	pending = hoverAt(pending, point)
	if !strings.Contains(ansi.Strip(pending.Content), "a.ex · SPC ,") {
		t.Fatal("fresh motion over the filename did not name it")
	}
	assertClick(pending, point, "buffer_list")
	// Insertion shifts the filename away from the same cells.
	inserted := commit(mode, attention, file, working)
	assertClick(pending, point, "")
	if strings.Contains(ansi.Strip(inserted.Content), "a.ex · SPC ,") {
		t.Fatal("stationary filename hover retargeted on attention insertion")
	}
	workingZone := waitForZone(t, model, zoneIDModelineSegment(3))
	workingPoint := tea.Mouse{X: workingZone.StartX, Y: workingZone.StartY}
	inserted = hoverAt(inserted, workingPoint)
	if !strings.Contains(ansi.Strip(inserted.Content), "Minga is working") {
		t.Fatal("working hover missing")
	}
	completed := commit(mode, attention, file, done)
	if strings.Contains(ansi.Strip(completed.Content), "Minga is working") {
		t.Fatal("working hover survived task completion")
	}
	completed = hoverAt(completed, workingPoint)
	if !strings.Contains(ansi.Strip(completed.Content), "Minga is done") {
		t.Fatal("fresh motion did not name completed task")
	}
	updated, _ := model.Update(tea.WindowSizeMsg{Width: 80, Height: 20})
	model = updated.(Model)
	if strings.Contains(ansi.Strip(model.View().Content), "Minga is done") {
		t.Fatal("hover survived resize")
	}
	assertClick(completed, workingPoint, "")
}

func TestModelineSameCellsPublishDifferentCommandAndLabel(t *testing.T) {
	out := make(chan []byte, 64)
	model := New(100, 24, out)
	segment := protocol.StatusSegment{Name: "custom", Text: "Action", Label: "First action", Command: "first", Key: "SPC a"}
	commit := func() tea.View {
		model.applyMutation(protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
			Opcode: generated.OPGuiStatusBar, Status: protocol.StatusBar{Left: []protocol.StatusSegment{segment}},
		}})
		model = applyTo(t, model)
		return model.View()
	}
	shown := commit()
	zone := waitForZone(t, model, zoneIDModelineSegment(0))
	point := tea.Mouse{X: zone.StartX, Y: zone.StartY}
	segment.Command, segment.Label, segment.Key = "second", "Second action", "SPC b"
	next := commit()
	if ansi.Strip(shown.Content) != ansi.Strip(next.Content) || shown.Content == next.Content {
		t.Fatal("same cells with changed command must republish")
	}
	updated, _ := updateFromPublishedView(model, shown, tea.MouseMotionMsg(point))
	model = updated.(Model)
	if strings.Contains(ansi.Strip(model.View().Content), "action · SPC") {
		t.Fatal("motion on stale publication taught an action")
	}
	updated, _ = updateFromPublishedView(model, next, tea.MouseMotionMsg(point))
	model = updated.(Model)
	if !strings.Contains(ansi.Strip(model.View().Content), "Second action · SPC b") {
		t.Fatal("motion on new publication did not teach exact new command")
	}
	drainOutboundPackets(out)
	point.Button = tea.MouseLeft
	updated, _ = updateFromPublishedView(model, shown, tea.MouseClickMsg(point))
	model = updated.(Model)
	if packets := drainOutboundPackets(out); len(packets) != 0 {
		t.Fatalf("stale hit ran a replacement command: %x", packets)
	}
	updateFromPublishedView(model, next, tea.MouseClickMsg(point))
	if packets := drainOutboundPackets(out); len(packets) != 1 || !bytes.Equal(packets[0], protocol.EncodeGUIExecuteCommand("second")) {
		t.Fatalf("new hit sent %x", packets)
	}
}

func TestModelineTaskTargetRemainsExactBesideNoticeAndPendingKeys(t *testing.T) {
	for _, width := range []uint16{80, 120} {
		out := make(chan []byte, 64)
		model := New(width, 24, out)
		status := protocol.StatusBar{
			Left: []protocol.StatusSegment{
				{Name: "mode", Text: "NORMAL", Command: "which_key_open"},
				{Name: "needs_you", Text: "Needs you 2", Label: "2 agents need you", State: 2, HasCompact: true, Compact: "2", Command: "agent_tasks"},
				{Name: "filename", Text: "ledger.txt", Command: "buffer_list"},
				{Name: "minga", Text: "Minga working 1/2", Label: "Minga is working, Agent: First goal, step 1 of 2", Key: "SPC a v", State: 1, Drop: 5, HasCompact: true, Compact: "1/2", Command: "toggle_agent_conversation:first"},
			},
			Message:        "No matches for ledger in this buffer",
			MessageActions: []generated.EmptyListAction{{ID: "notice_action:1:search_project", Label: "search the project", Key: "SPC s p"}},
			PendingKeys:    "SPC a",
		}
		commit := func() tea.View {
			model.applyMutation(protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
				Opcode: generated.OPGuiStatusBar, Status: status,
			}})
			model = applyTo(t, model)
			return model.View()
		}
		first := commit()
		zone := waitForZone(t, model, zoneIDModelineSegment(3))
		point := tea.Mouse{X: zone.StartX, Y: zone.StartY, Button: tea.MouseLeft}
		if footer := ansi.Strip(model.footerLines()[0]); !strings.Contains(footer, "1/2") || !strings.Contains(footer, "SPC a") {
			t.Fatalf("%d: task progress or pending keys missing: %q", width, footer)
		}
		// A decoded status frame owns a new segment slice; committed views must not share mutable fixture data.
		status.Left = append([]protocol.StatusSegment(nil), status.Left...)
		status.Left[3].Command = "toggle_agent_conversation:second"
		status.Left[3].Label = "Minga is working, Task: Second goal, step 1 of 2"
		second := commit()
		drainOutboundPackets(out)
		updated, _ := updateFromPublishedView(model, first, tea.MouseClickMsg(point))
		model = updated.(Model)
		if packets := drainOutboundPackets(out); len(packets) != 0 {
			t.Fatalf("%d: stale task hit retargeted: %x", width, packets)
		}
		updateFromPublishedView(model, second, tea.MouseClickMsg(point))
		if packets := drainOutboundPackets(out); len(packets) != 1 || !bytes.Equal(packets[0], protocol.EncodeGUIExecuteCommand("toggle_agent_conversation:second")) {
			t.Fatalf("%d: fresh task hit lost exact identity: %x", width, packets)
		}
	}
}

func TestModelineWhichKeyLeavesExposedChipsInteractive(t *testing.T) {
	for _, size := range [][2]uint16{{80, 24}, {140, 40}} {
		out := make(chan []byte, 64)
		model := New(size[0], size[1], out)
		model.chrome[generated.OPGuiStatusBar] = protocol.ChromePayload{Status: protocol.StatusBar{
			Left: []protocol.StatusSegment{
				{Name: "mode", Text: "NORMAL", Label: "Normal mode · Commands", Command: "which_key_open"},
				{Name: "filename", Text: "a.ex", Label: "Open a.ex", Key: "SPC ,", Command: "buffer_list"},
			},
			PendingKeys: "SPC a",
		}}
		model.chrome[generated.OPGuiWhichKey] = protocol.ChromePayload{Which: whichKeyFixture()}
		model = applyTo(t, model)
		for index, tc := range []struct{ cue, command string }{
			{"Normal mode · Commands", "which_key_open"},
			{"Open a.ex · SPC ,", "buffer_list"},
		} {
			view := model.View()
			zone := waitForZone(t, model, zoneIDModelineSegment(index))
			point := tea.Mouse{X: zone.StartX, Y: zone.StartY}
			if model.zones.whichKey.box.Contains(point.X, point.Y) {
				t.Fatalf("%v: fixture chip is covered", size)
			}
			updated, _ := updateFromPublishedView(model, view, tea.MouseMotionMsg(point))
			model = updated.(Model)
			hovered := model.View()
			footer := strings.Split(ansi.Strip(hovered.Content), "\n")[model.layout.footer.Y]
			if !strings.Contains(footer, tc.cue) || !strings.Contains(footer, "SPC a") {
				t.Fatalf("%v: exposed chip lost its explanation or pending keys: %q", size, footer)
			}
			drainOutboundPackets(out)
			point.Button = tea.MouseLeft
			updated, _ = updateFromPublishedView(model, hovered, tea.MouseClickMsg(point))
			model = updated.(Model)
			if packets := drainOutboundPackets(out); len(packets) != 1 || !bytes.Equal(packets[0], protocol.EncodeGUIExecuteCommand(tc.command)) {
				t.Fatalf("%v: exposed %s sent %x", size, tc.command, packets)
			}
		}
	}
}

func TestModelineWhichKeyCoveredCellsCannotActivateOrTeachChip(t *testing.T) {
	out := make(chan []byte, 64)
	model := New(80, 2, out)
	model.chrome[generated.OPGuiStatusBar] = protocol.ChromePayload{Status: protocol.StatusBar{Left: []protocol.StatusSegment{
		{Name: "mode", Text: "NORMAL", Label: "Normal mode · Commands", Command: "which_key_open"},
		{Name: "filename", Text: "a.ex", Label: "Open a.ex", Key: "SPC ,", Command: "buffer_list"},
	}}}
	model = applyTo(t, model)
	view := model.View()
	zone := waitForZone(t, model, zoneIDModelineSegment(1))
	point := tea.Mouse{X: zone.StartX, Y: zone.StartY}
	updated, _ := updateFromPublishedView(model, view, tea.MouseMotionMsg(point))
	model = updated.(Model)
	if !strings.Contains(ansi.Strip(model.View().Content), "Open a.ex · SPC ,") {
		t.Fatal("fixture must show the initial filename explanation")
	}
	model.chrome[generated.OPGuiWhichKey] = protocol.ChromePayload{Which: whichKeyFixture()}
	model = applyTo(t, model)
	covered := model.View()
	if !model.zones.whichKey.box.Contains(point.X, point.Y) {
		t.Fatal("fixture must actually cover the filename")
	}
	if strings.Contains(ansi.Strip(model.footerLines()[0]), "Open a.ex · SPC ,") {
		t.Fatal("a stationary pointer taught a now-covered chip")
	}
	updated, _ = updateFromPublishedView(model, covered, tea.MouseMotionMsg(point))
	model = updated.(Model)
	if strings.Contains(ansi.Strip(model.footerLines()[0]), "Open a.ex · SPC ,") {
		t.Fatal("motion over the panel taught a covered chip")
	}
	drainOutboundPackets(out)
	point.Button = tea.MouseLeft
	updateFromPublishedView(model, model.View(), tea.MouseClickMsg(point))
	for _, packet := range drainOutboundPackets(out) {
		if bytes.Equal(packet, protocol.EncodeGUIExecuteCommand("buffer_list")) {
			t.Fatal("covered chip activated through which-key")
		}
	}
}

func TestModelinePickerKeepsItsBackdropButModePillOpensCommands(t *testing.T) {
	out := make(chan []byte, 64)
	model := New(120, 40, out)
	model.chrome[generated.OPGuiStatusBar] = protocol.ChromePayload{Status: protocol.StatusBar{Left: []protocol.StatusSegment{
		{Name: "mode", Text: "NORMAL", Label: "Normal mode · Commands", Command: "which_key_open"},
		{Name: "filename", Text: "a.ex", Label: "Open a.ex", Key: "SPC ,", Command: "buffer_list"},
	}}}
	model.chrome[generated.OPGuiPicker] = pickerChrome(10, 0)
	model = applyTo(t, model)
	for index, tc := range []struct{ command, cue string }{
		{"which_key_open", "Normal mode · Commands"},
		{"buffer_list", "Open a.ex · SPC ,"},
	} {
		view := model.View()
		zone := waitForZone(t, model, zoneIDModelineSegment(index))
		point := tea.Mouse{X: zone.StartX, Y: zone.StartY, Button: tea.MouseLeft}
		if model.zones.picker.box.Contains(point.X, point.Y) {
			t.Fatal("fixture chip is covered by picker")
		}
		point.Button = tea.MouseNone
		updated, _ := updateFromPublishedView(model, view, tea.MouseMotionMsg(point))
		model = updated.(Model)
		view = model.View()
		if shown := strings.Contains(ansi.Strip(view.Content), tc.cue); shown != (index == 0) {
			t.Fatalf("picker hover for %s: cue visible=%v", tc.command, shown)
		}
		point.Button = tea.MouseLeft
		drainOutboundPackets(out)
		updateFromPublishedView(model, view, tea.MouseClickMsg(point))
		packets := drainOutboundPackets(out)
		if index == 0 {
			if len(packets) != 1 || !bytes.Equal(packets[0], protocol.EncodeGUIExecuteCommand(tc.command)) {
				t.Fatalf("mode pill lost its picker-specific entry: %x", packets)
			}
		} else {
			for _, packet := range packets {
				if bytes.Equal(packet, protocol.EncodeGUIExecuteCommand(tc.command)) {
					t.Fatal("picker backdrop activated ordinary modeline chip")
				}
			}
		}
	}
}

func TestModelinePickerCoveredModePillCannotTeachOrOpenCommands(t *testing.T) {
	out := make(chan []byte, 64)
	model := New(60, 2, out)
	const cue = "Normal mode · Commands"
	model.chrome[generated.OPGuiStatusBar] = protocol.ChromePayload{Status: protocol.StatusBar{Left: []protocol.StatusSegment{
		{Name: "mode", Text: "NORMAL", Label: cue, Command: "which_key_open"},
		{Name: "filename", Text: "a.ex", Command: "buffer_list"},
	}}}
	model = applyTo(t, model)
	view := model.View()
	zone := waitForZone(t, model, zoneIDModelineSegment(0))
	point := tea.Mouse{X: (zone.StartX + zone.EndX) / 2, Y: zone.StartY}
	updated, _ := updateFromPublishedView(model, view, tea.MouseMotionMsg(point))
	model = updated.(Model)
	if !strings.Contains(ansi.Strip(model.View().Content), cue) {
		t.Fatal("fixture must show the exposed mode explanation")
	}

	// A picker can cover the previously exposed pointer without another motion.
	model.chrome[generated.OPGuiPicker] = pickerChrome(10, 0)
	model = applyTo(t, model)
	covered := model.View()
	if !model.zones.picker.box.Contains(point.X, point.Y) {
		t.Fatal("fixture must actually cover the mode pill")
	}
	if strings.Contains(ansi.Strip(covered.Content), cue) {
		t.Fatal("stationary pointer taught a now-covered mode pill")
	}
	updated, _ = updateFromPublishedView(model, covered, tea.MouseMotionMsg(point))
	model = updated.(Model)
	if strings.Contains(ansi.Strip(model.View().Content), cue) {
		t.Fatal("motion over the picker taught a covered mode pill")
	}
	drainOutboundPackets(out)
	point.Button = tea.MouseLeft
	updateFromPublishedView(model, model.View(), tea.MouseClickMsg(point))
	for _, packet := range drainOutboundPackets(out) {
		if bytes.Equal(packet, protocol.EncodeGUIExecuteCommand("which_key_open")) {
			t.Fatal("covered mode pill activated through the picker")
		}
	}
}

func TestModelineMorePublishesItsExactInspectionKey(t *testing.T) {
	out := make(chan []byte, 64)
	model := New(32, 24, out)
	status := richModeline()
	status.ModelineInspectionKey = "SPC h m"
	commit := func() tea.View {
		model.applyMutation(protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
			Opcode: generated.OPGuiStatusBar, Status: status,
		}})
		model = applyTo(t, model)
		return model.View()
	}
	first := commit()
	zone := waitForZone(t, model, zoneIDModelineMore)
	point := tea.Mouse{X: zone.StartX, Y: zone.StartY}
	status.ModelineInspectionKey = "SPC h i"
	second := commit()
	if ansi.Strip(first.Content) != ansi.Strip(second.Content) || first.Content == second.Content {
		t.Fatal("changing only More's hint must republish the same cells")
	}
	updated, _ := updateFromPublishedView(model, first, tea.MouseMotionMsg(point))
	model = updated.(Model)
	if footer := ansi.Strip(model.footerLines()[0]); strings.Contains(footer, "SPC h m") || strings.Contains(footer, "SPC h i") {
		t.Fatalf("stale More motion taught an inspection hint: %q", footer)
	}
	updated, _ = updateFromPublishedView(model, second, tea.MouseMotionMsg(point))
	model = updated.(Model)
	if footer := ansi.Strip(model.footerLines()[0]); !strings.Contains(footer, "SPC h i") {
		t.Fatalf("fresh More motion did not teach the new binding: %q", footer)
	}
	point.Button = tea.MouseLeft
	drainOutboundPackets(out)
	updated, _ = updateFromPublishedView(model, first, tea.MouseClickMsg(point))
	model = updated.(Model)
	if packets := drainOutboundPackets(out); len(packets) != 0 {
		t.Fatalf("stale More press activated: %x", packets)
	}
	updateFromPublishedView(model, second, tea.MouseClickMsg(point))
	if packets := drainOutboundPackets(out); len(packets) != 1 || !bytes.Equal(packets[0], protocol.EncodeGUIExecuteCommand("inspect_modeline")) {
		t.Fatalf("fresh More press sent %x", packets)
	}
}

func TestModelineCombinedAndOrdinaryMoreNeverRetargetTheSameCells(t *testing.T) {
	out := make(chan []byte, 64)
	model := New(20, 24, out)
	status := richModeline()
	status.Left[2].Text = strings.Repeat("x", 69)
	status.Left[2].Detail = ""
	status.Left[2].HasCompact = false
	commit := func() tea.View {
		model.applyMutation(protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
			Opcode: generated.OPGuiStatusBar, Status: status,
		}})
		model = applyTo(t, model)
		return model.View()
	}
	ordinary := commit()
	zone := waitForZone(t, model, zoneIDModelineMore)
	point := tea.Mouse{X: zone.StartX, Y: zone.StartY, Button: tea.MouseLeft}
	status.Message = "No matches for missing in this buffer"
	status.MessageActions = []generated.EmptyListAction{{ID: "notice_action:1:search_project", Key: "SPC s p", Label: "search the project"}}
	combined := commit()
	combinedZone := waitForZone(t, model, zoneIDModelineNoticeMore)
	if !combinedZone.InBounds(tea.MouseClickMsg(point)) || model.zones.Get(zoneIDModelineMore) != nil {
		t.Fatal("the fixture must replace ordinary More with combined More in the same cells")
	}
	drainOutboundPackets(out)
	updated, _ := updateFromPublishedView(model, ordinary, tea.MouseClickMsg(point))
	model = updated.(Model)
	if packets := drainOutboundPackets(out); len(packets) != 0 {
		t.Fatalf("stale ordinary More activated the replaced occupant: %x", packets)
	}
	updated, _ = updateFromPublishedView(model, combined, tea.MouseClickMsg(point))
	model = updated.(Model)
	want := protocol.EncodeGUIExecuteCommand("inspect_modeline_notice:" + status.MessageActions[0].ID)
	if packets := drainOutboundPackets(out); len(packets) != 1 || !bytes.Equal(packets[0], want) {
		t.Fatalf("combined More did not send its typed notice ID: %x", packets)
	}
	status.Message, status.MessageActions = "", nil
	restored := commit()
	// The existing notice contract sends the original typed target so the
	// BEAM can reject an expired notice instead of opening the new occupant.
	combined.OnMouse(tea.MouseClickMsg(point))
	if hit := model.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, want) {
		t.Fatalf("old combined offer lost its exact ID: %+v", hit)
	}
	restored.OnMouse(tea.MouseClickMsg(point))
	if hit := model.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, protocol.EncodeGUIExecuteCommand("inspect_modeline")) {
		t.Fatalf("restored ordinary More lost its own action: %+v", hit)
	}
	if packet, handled := model.semanticMousePacket(tea.MouseClickMsg(point)); !handled || packet != nil {
		t.Fatal("raw fallback must consume More without activating it")
	}
}
