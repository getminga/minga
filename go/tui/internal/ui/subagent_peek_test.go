package ui

import (
	"bytes"
	"fmt"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/port"
	"github.com/getminga/minga/go/internal/protocol"
)

func peekChromeForTest(index uint16, flags byte) protocol.Command {
	siblings := []generated.SubagentPeekSibling{{Token: "child-a", Title: "Audit"}, {Token: "child-b", Title: "Review"}}
	for i := range siblings {
		siblings[i].State = 1
	}
	metadata := generated.GuiSubagentPeekFields{
		ParentWindowID: 16,
		Steps:          []generated.SubagentPeekStep{{EntryID: 3, Token: "child-a", Label: "Started Audit", Report: "1 of 2 reports in"}, {EntryID: 4, Token: "child-b", Label: "Started Review"}},
	}
	if index != 0 {
		selected := siblings[index-1]
		metadata.Panes = []generated.SubagentPeekPane{{
			WindowID: 17, Token: selected.Token, Title: selected.Title, State: selected.State, Index: index, Siblings: siblings, Flags: flags,
			Parent: "Fact check", Brief: "Look for the missing citations", Result: "The first citations checked out", Prompt: "One\n界é!",
			ParentRect: generated.Rect{Width: 39, Height: 25}, PeekRect: generated.Rect{Col: 40, Width: 40, Height: 25},
		}}
	}
	return protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{Opcode: generated.OPGuiSubagentPeek, SubagentPeek: metadata}}
}

func peekTranscriptForTest(frame protocol.AgentTranscript) protocol.Command {
	command := transcriptCommand(frame)
	command.Chrome.Opcode = generated.OPGuiSubagentPeekTranscript
	return command
}

func TestSubagentPeekSwitchDoesNotReuseAnotherChildEpoch(t *testing.T) {
	m := residentModel(t, 0)
	m.applyCommands([]protocol.Command{beginFrame(1, 0), testThemeCommand(),
		transcriptCommand(replaceFrame(7, msg(3, "parent original"))),
		peekChromeForTest(1, peekFocused), peekTranscriptForTest(replaceFrame(7, msg(3, "child A original"))), commitFrame(1)})
	m.applyCommands([]protocol.Command{beginFrame(2, 1),
		transcriptCommand(appendFrame(7, 0, 1, msg(4, "parent must not commit"))),
		peekChromeForTest(2, peekFocused), peekTranscriptForTest(appendFrame(7, 0, 1, msg(4, "child B cannot append to A"))), commitFrame(2)})
	if m.frames.Sequence() != 1 || m.peekToken != "child-a" || m.peekTranscript.len() != 1 || m.transcript.len() != 1 {
		t.Fatal("invalid child update mutated a committed pane or the parent")
	}
	m.applyCommands([]protocol.Command{beginFrame(3, 1), peekChromeForTest(2, peekFocused), commitFrame(3)})
	if m.frames.Sequence() != 3 || m.peekTranscript.len() != 0 || m.subagentPeek().Panes[0].Token != "child-b" {
		t.Fatal("waiting for sibling B shows sibling A or rejects the new pane")
	}
	m.applyCommands([]protocol.Command{beginFrame(4, 3), peekTranscriptForTest(replaceFrame(7, msg(3, "child B reply"))), commitFrame(4)})
	if m.peekTranscript.entry(0).message.Text != "child B reply" || m.transcript.entry(0).message.Text != "parent original" {
		t.Fatal("child B reply changed the parent or did not reach its own transcript")
	}
	m.applyCommands([]protocol.Command{beginFrame(5, 4), peekChromeForTest(0, 0), commitFrame(5)})
	if m.peekTranscript != nil || m.transcript.entry(0).message.Text != "parent original" {
		t.Fatal("closing the peek did not retire only the child")
	}
}

func TestSubagentPeekParentEnterAndPointerAddressDisplayedInvocation(t *testing.T) {
	m := residentModel(t, 0)
	parent := []protocol.AgentChatMessage{{ID: 3, Kind: agentKindTool, Name: "subagent", Collapsed: true}, {ID: 4, Kind: agentKindTool, Name: "subagent", Collapsed: true}}
	updated, _ := m.Update(port.PacketMsg{Commands: []protocol.Command{beginFrame(1, 0), testThemeCommand(),
		transcriptCommand(replaceFrame(7, parent...)), peekChromeForTest(0, 0), commitFrame(1)}})
	m = updated.(Model)
	screen := ansi.Strip(m.View().Content)
	for _, label := range []string{"Started Audit", "Started Review", "1 of 2 reports in"} {
		if !strings.Contains(screen, label) {
			t.Fatalf("parent does not show %q: %q", label, screen)
		}
	}
	chat, _ := m.agentChat()
	for range 2 {
		if _, handled := m.peekParentKey(chat, tea.KeyPressMsg{Code: tea.KeyTab}); !handled {
			t.Fatal("Tab did not select a displayed Started row")
		}
	}
	chat.DraftAttachmentOffer = 7
	want := protocol.EncodeGUISubagentPeekAction(protocol.SubagentPeekStartedKey, 16, "7", "child-b", 0, 0)
	if packet, handled := m.peekParentKey(chat, tea.KeyPressMsg{Code: tea.KeyEnter}); !handled || !bytes.Equal(packet, want) {
		t.Fatalf("Return did not open the selected child: %x", packet)
	}

	updated, _ = m.Update(port.PacketMsg{Commands: []protocol.Command{beginFrame(2, 1), peekChromeForTest(2, peekFocused|peekEditing|peekHasResult),
		conversationPlacementCommand(m, uiRect{X: m.layout.body.X, Y: m.layout.body.Y, Width: 39, Height: 25}),
		peekTranscriptForTest(replaceFrame(7, protocol.AgentChatMessage{ID: 3, Kind: agentKindAssistant, Text: "Independent child activity"})), commitFrame(2)}})
	m = updated.(Model)
	shown := m.View()
	screen = ansi.Strip(shown.Content)
	for _, label := range []string{"Started Audit", "Fact check › Review", "Independent child activity", "The first citations checked out"} {
		if !strings.Contains(screen, label) {
			t.Fatalf("split does not show %q: %q", label, screen)
		}
	}
	id := peekZone(protocol.SubagentPeekCompose, 17, "child-b", "1/0")
	zone := m.zones.Get(id)
	if zone == nil {
		t.Fatal("multiline child draft did not expose its second row")
	}
	click := tea.MouseClickMsg{X: zone.StartX + 2, Y: zone.StartY, Button: tea.MouseLeft}
	want = protocol.EncodeGUISubagentPeekAction(protocol.SubagentPeekCompose, 17, "child-b", "", 1, 3)
	shown.OnMouse(click)
	if hit := m.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, want) {
		t.Fatalf("click did not address the child, draft row and UTF-8 column of é: %x want %x", hit.packet, want)
	}
}

func TestSubagentPeekComposeRejectsCoordinatesOutsideItsDraft(t *testing.T) {
	pane := generated.SubagentPeekPane{Token: "child-b", Prompt: "界"}
	for _, target := range []string{"1/0", "0/4", "4294967295/0", "0/4294967295"} {
		id := peekZone(protocol.SubagentPeekCompose, 17, pane.Token, target)
		if packet := peekZonePacket(id, 0, pane); packet != nil {
			t.Errorf("compose target %q outside the displayed draft produced %x", target, packet)
		}
	}
}

func TestSubagentPeekParentFitCannotClaimChildCells(t *testing.T) {
	out := make(chan []byte, 64)
	m := New(80, 24, out)
	chat := protocol.AgentChat{Visible: true, Prompt: "parent draft", PromptVisibleRows: 1}
	m = commitPrompt(t, m, chat, decodedPromptCommand(t, promptRows("parent draft"), 0, 0, 0, 0, protocol.Selection{}), 823)
	before, _ := m.agentPromptPlacement()
	updated, _ := m.Update(port.PacketMsg{Commands: []protocol.Command{
		beginFrame(2, 1), peekChromeForTest(1, peekFocused),
		conversationPlacementCommand(m, uiRect{X: m.layout.body.X, Y: m.layout.body.Y, Width: 39, Height: 24}),
		{Kind: protocol.CommandTextPresentation, TextPresentation: protocol.TextPresentation{WindowID: protocol.AgentPromptWindowID, PresentationID: 823}},
		commitFrame(2),
	}})
	m = updated.(Model)
	after, ok := m.agentPromptPlacement()
	if !ok || after.width >= before.width {
		t.Fatalf("the parent draft still fits as if it owned the full window: %d vs %d", after.width, before.width)
	}
	y := m.layout.body.Y + after.row
	left := m.layout.body.X + after.col
	if _, hit := m.agentPromptTextTargetAt(left, y, false); !hit {
		t.Fatal("the rendered parent composer lost its own pointer target")
	}
	if _, hit := m.agentPromptTextTargetAt(m.layout.body.X+45, y, false); hit {
		t.Fatal("a child cell still targets the parent's draft")
	}
}

func TestSubagentPeekNarrowHeaderAndSiblingStripKeepChildIdentity(t *testing.T) {
	m := residentModel(t, 0)
	peek := peekChromeForTest(1, peekFocused)
	pane := &peek.Chrome.SubagentPeek.Panes[0]
	pane.Title = "Terminal Audit"
	pane.Parent = "An unnecessarily long description of the parent conversation"
	pane.ParentRect = generated.Rect{Width: 40, Height: 25}
	pane.PeekRect = generated.Rect{Col: 41, Width: 39, Height: 25}
	pane.Siblings = make([]generated.SubagentPeekSibling, 16)
	for i := range pane.Siblings {
		pane.Siblings[i] = generated.SubagentPeekSibling{Token: fmt.Sprintf("child-%d", i+1), State: 1}
	}
	pane.Token = pane.Siblings[0].Token
	updated, _ := m.Update(port.PacketMsg{Commands: []protocol.Command{
		beginFrame(1, 0), testThemeCommand(), peek,
		conversationPlacementCommand(m, uiRect{X: m.layout.body.X, Y: m.layout.body.Y, Width: 40, Height: 25}), commitFrame(1),
	}})
	m = updated.(Model)
	shown := m.View()
	if !strings.Contains(ansi.Strip(shown.Content), "Terminal Audit q Close") {
		t.Fatal("the narrow header lost the selected child name or its close control")
	}
	last := m.zones.Get(peekZone(protocol.SubagentPeekSibling, 17, "child-1", "child-16"))
	if last == nil || !strings.Contains(ansi.Strip(shown.Content), "1 of 16") {
		t.Fatal("the narrow sibling strip lost its last child or progress count")
	}
	shown.OnMouse(tea.MouseClickMsg{X: last.StartX, Y: last.StartY, Button: tea.MouseLeft})
	want := protocol.EncodeGUISubagentPeekAction(protocol.SubagentPeekSibling, 17, "child-1", "child-16", 0, 0)
	if hit := m.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, want) {
		t.Fatalf("the last visible glyph did not select its child: %x", hit.packet)
	}
}

func TestSubagentPeekCompactResultAndMessageAction(t *testing.T) {
	m := residentModel(t, 0)
	peek := peekChromeForTest(1, peekFocused|peekHasResult)
	pane := &peek.Chrome.SubagentPeek.Panes[0]
	pane.Prompt = ""
	pane.Result = "First result sentence with several words. Another result sentence with more detail. An extra paragraph that makes scrolling necessary at both widths. The final evidence remains reachable."
	pane.ParentRect = generated.Rect{Width: 24, Height: 20}
	pane.PeekRect = generated.Rect{Col: 25, Width: 20, Height: 20}
	peek.Chrome.SubagentPeek.Steps[0].Label = "Started Editorial and Jargon Roaster"
	parent := protocol.AgentChatMessage{ID: 3, Kind: agentKindTool, Collapsed: true}
	child := protocol.AgentChatMessage{ID: 1, Kind: agentKindUser, Text: "Review the whole site and keep every word of this child goal."}
	updated, _ := m.Update(port.PacketMsg{Commands: []protocol.Command{
		beginFrame(1, 0), testThemeCommand(), peek,
		conversationPlacementCommand(m, uiRect{X: m.layout.body.X, Y: m.layout.body.Y, Width: 24, Height: 20}),
		transcriptCommand(replaceFrame(1, parent)), peekTranscriptForTest(replaceFrame(1, child)), commitFrame(1),
	}})
	m = updated.(Model)
	shown := m.View()
	screen := ansi.Strip(shown.Content)
	for _, label := range []string{"Editorial and Jar…", "i Message subagent", "]] Next", "[[ Prev", "Brief", "za", "q Close", "child goal."} {
		if !strings.Contains(screen, label) {
			t.Fatalf("compact split lost %q:\n%s", label, screen)
		}
	}
	link := m.zones.Get(peekZone(protocol.SubagentPeekStarted, 16, "", "child-a"))
	if link == nil {
		t.Fatal("shortened Started link has no target")
	}
	shown.OnMouse(tea.MouseClickMsg{X: link.StartX, Y: link.StartY, Button: tea.MouseLeft})
	want := protocol.EncodeGUISubagentPeekAction(protocol.SubagentPeekStarted, 16, "", "child-a", 0, 0)
	if hit := m.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, want) {
		t.Fatalf("shortened link lost exact child identity: %x", hit.packet)
	}
	result := m.zones.Get(peekResultScrollZone)
	if result == nil || result.StartY == result.EndY {
		t.Fatal("result does not expose a scrollable rectangle")
	}
	wheel := tea.MouseWheelMsg{X: result.StartX + 1, Y: result.StartY, Button: tea.MouseWheelDown}
	for range 8 {
		updated, _ = m.Update(wheel)
		m = updated.(Model)
		shown = m.View()
	}
	screen = ansi.Strip(shown.Content)
	if !strings.Contains(screen, "reachable.") || !strings.Contains(screen, "Message subagent") {
		t.Fatalf("scrolling the result lost its end or message action:\n%s", screen)
	}
	compose := m.zones.Get(peekZone(protocol.SubagentPeekCompose, 17, "child-a", "focus"))
	if compose == nil {
		t.Fatal("compact message action has no click target")
	}
	shown.OnMouse(tea.MouseClickMsg{X: compose.StartX, Y: compose.StartY, Button: tea.MouseLeft})
	want = protocol.EncodeGUISubagentPeekAction(protocol.SubagentPeekCompose, 17, "child-a", "", 0, 0)
	if hit := m.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, want) {
		t.Fatalf("compact message action lost exact child identity: %x", hit.packet)
	}

	// A wider committed pane has fewer result rows. Scrolling up must start
	// from the displayed (clamped) offset, not the old narrow layout's end.
	resized := peek
	resized.Chrome.SubagentPeek.Panes = []generated.SubagentPeekPane{*pane}
	resized.Chrome.SubagentPeek.Panes[0].PeekRect.Width = 24
	updated, _ = m.Update(tea.WindowSizeMsg{Width: 84, Height: 30})
	m = updated.(Model)
	updated, _ = m.Update(port.PacketMsg{Commands: []protocol.Command{beginFrame(2, 1), resized, commitFrame(2)}})
	m = updated.(Model)
	shown = m.View()
	if !strings.Contains(ansi.Strip(shown.Content), "Message this subagent") {
		t.Fatal("resize did not restore the full message action")
	}
	result = m.zones.Get(peekResultScrollZone)
	if result == nil {
		t.Fatal("resized result lost its scroll region")
	}
	before := ansi.Strip(shown.Content)
	wheel = tea.MouseWheelMsg{X: result.StartX + 1, Y: result.StartY, Button: tea.MouseWheelUp}
	for i := range 8 {
		updated, _ = m.Update(wheel)
		m = updated.(Model)
		shown = m.View()
		if i == 0 && ansi.Strip(shown.Content) == before {
			t.Fatal("first scroll after widening did not move from the displayed end")
		}
	}
	if screen := ansi.Strip(shown.Content); !strings.Contains(screen, "First result sentence") {
		t.Fatalf("scrolling after resize did not reveal the start of the result:\n%s", screen)
	}
}

func TestSubagentPeekInspectionActionsKeepExactTargetsInShortAndNormalPanes(t *testing.T) {
	for _, size := range []struct{ width, height, siblings uint16 }{{70, 30, 2}, {39, 20, 2}, {39, 7, 8}, {20, 20, 8}, {20, 8, 2}, {20, 8, 8}, {20, 8, 16}, {20, 6, 2}, {14, 12, 8}} {
		t.Run(fmt.Sprintf("%dx%d/%d siblings", size.width, size.height, size.siblings), func(t *testing.T) {
			m := residentModel(t, 0)
			updated, _ := m.Update(tea.WindowSizeMsg{Width: 150, Height: 38})
			m = updated.(Model)
			peek := peekChromeForTest(2, peekFocused|peekHasResult)
			pane := &peek.Chrome.SubagentPeek.Panes[0]
			pane.ParentRect = generated.Rect{Width: 24, Height: size.height}
			pane.PeekRect = generated.Rect{Col: 25, Width: size.width, Height: size.height}
			pane.CursorRow, pane.CursorColumn = 1, 3
			pane.Elapsed = "7s"
			for i := uint16(2); i < size.siblings; i++ {
				pane.Siblings = append(pane.Siblings, generated.SubagentPeekSibling{Token: fmt.Sprintf("child-%d", i+1), State: 1})
			}
			// A densely packed strip may omit some marks. It must retain the
			// selected sibling at either end of the committed order.
			if size.siblings == 16 {
				pane.Index = size.siblings
				pane.Title = "Final child"
				pane.Token = pane.Siblings[len(pane.Siblings)-1].Token
			}
			updated, _ = m.Update(port.PacketMsg{Commands: []protocol.Command{
				beginFrame(1, 0), testThemeCommand(), peek,
				conversationPlacementCommand(m, uiRect{X: m.layout.body.X, Y: m.layout.body.Y, Width: 24, Height: int(size.height)}),
				peekTranscriptForTest(replaceFrame(7, protocol.AgentChatMessage{ID: 3, Kind: agentKindAssistant, Text: "CHILD ACTIVITY"})), commitFrame(1),
			}})
			m = updated.(Model)
			shown := m.View()
			screen := ansi.Strip(shown.Content)
			message := "i Message this subagent"
			if size.width == 20 {
				message = "i Message subagent"
			} else if size.width == 14 {
				message = "i Message"
			}
			result, activity := "The first citations", "CHILD ACTIVITY"
			if size.width == 14 {
				result, activity = "The first", "ACTIVITY"
			}
			for _, label := range []string{"q Close", "]] Next", "[[ Prev", "Brief", "za", message, "界é!", activity, result} {
				if !strings.Contains(screen, label) {
					t.Fatalf("inspection lost %q:\n%s", label, screen)
				}
			}
			if size.height >= 20 && !strings.Contains(screen, "Working · 7s") {
				t.Fatalf("roomy inspection lost the inspected child's state and elapsed time:\n%s", screen)
			}
			// For eight siblings there is room for every mark, even with only
			// four chrome rows. The full count and every exact target survive.
			if size.siblings == 8 {
				if !strings.Contains(screen, "2 of 8") {
					t.Fatalf("inspection lost the sibling count:\n%s", screen)
				}
				for _, sibling := range pane.Siblings {
					zone := m.zones.Get(peekZone(protocol.SubagentPeekSibling, 17, pane.Token, sibling.Token))
					if zone == nil {
						t.Fatalf("missing exact sibling mark %s:\n%s", sibling.Token, screen)
					}
					shown.OnMouse(tea.MouseClickMsg{X: zone.StartX, Y: zone.StartY, Button: tea.MouseLeft})
					want := protocol.EncodeGUISubagentPeekAction(protocol.SubagentPeekSibling, 17, pane.Token, sibling.Token, 0, 0)
					if hit := m.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, want) {
						t.Fatalf("sibling %s sent %x, want %x", sibling.Token, hit.packet, want)
					}
				}
			}
			target := "child-a"
			if size.siblings == 16 {
				target = "child-15"
				if !strings.Contains(screen, "16/16") || m.zones.Get(peekZone(protocol.SubagentPeekSibling, 17, pane.Token, pane.Token)) == nil {
					t.Fatalf("packed overflow lost its selected sibling or count:\n%s", screen)
				}
			}
			for _, action := range []struct {
				kind         protocol.SubagentPeekAction
				zone, target string
				row, column  uint32
			}{
				{protocol.SubagentPeekSibling, target, target, 0, 0},
				{protocol.SubagentPeekBrief, "", "", 0, 0},
				{protocol.SubagentPeekCompose, "focus", "", 1, 3},
				{protocol.SubagentPeekClose, "", "", 0, 0},
			} {
				if size.height == 6 && action.kind == protocol.SubagentPeekSibling {
					// With only two header rows the sibling keys still fit, not the strip.
					continue
				}
				zone := m.zones.Get(peekZone(action.kind, 17, pane.Token, action.zone))
				if zone == nil {
					t.Fatalf("missing exact action %v", action.kind)
				}
				shown.OnMouse(tea.MouseClickMsg{X: zone.StartX, Y: zone.StartY, Button: tea.MouseLeft})
				want := protocol.EncodeGUISubagentPeekAction(action.kind, 17, pane.Token, action.target, action.row, action.column)
				if hit := m.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, want) {
					t.Fatalf("action %v sent %x, want %x", action.kind, hit.packet, want)
				}
			}
		})
	}
}

func TestSubagentPeekConstrainedHeightKeepsDraftSendAndScrollableContent(t *testing.T) {
	for height := 4; height <= 16; height++ {
		t.Run(fmt.Sprint(height), func(t *testing.T) {
			testSubagentPeekConstrainedHeight(t, height)
		})
	}
}

func testSubagentPeekConstrainedHeight(t *testing.T, height int) {
	t.Helper()
	m := residentModel(t, 0)
	peek := peekChromeForTest(1, peekFocused|peekHasResult|peekEditing|peekBriefOpen)
	pane := &peek.Chrome.SubagentPeek.Panes[0]
	pane.ParentRect = generated.Rect{Width: 24, Height: uint16(max(height, 15))}
	pane.PeekRect = generated.Rect{Col: 25, Width: 20, Height: uint16(height)}
	pane.Prompt = "draft one\ndraft two\ndraft three"
	pane.CursorRow, pane.CursorColumn = 2, 6
	pane.Brief = "Brief head and more text to scroll to BRIEF_TAIL"
	pane.Result = "RESULT_HEAD " + strings.Repeat("more result text ", 12) + "RESULT_TAIL"
	pane.Notice = "Notice"
	parent := protocol.AgentChatMessage{ID: 3, Kind: agentKindTool, Collapsed: true}
	child := protocol.AgentChatMessage{ID: 1, Kind: agentKindAssistant, Text: "CHILD_HEAD " + strings.Repeat("more child text ", 8) + "CHILD_TAIL"}
	updated, _ := m.Update(port.PacketMsg{Commands: []protocol.Command{
		beginFrame(1, 0), testThemeCommand(), peek,
		conversationPlacementCommand(m, uiRect{X: m.layout.body.X, Y: m.layout.body.Y, Width: 24, Height: max(height, 15)}),
		transcriptCommand(replaceFrame(1, parent)), peekTranscriptForTest(replaceFrame(1, child)), commitFrame(1),
	}})
	m = updated.(Model)
	shown := m.View()
	screen := ansi.Strip(shown.Content)
	labels := []string{"draft three", "[Send]", "CHILD_TAIL", "RESULT_HEAD"}
	if height >= 6 {
		labels = append(labels, "draft one", "draft two")
	}
	if height >= 7 {
		labels = append(labels, "Result")
	}
	for _, label := range labels {
		if !strings.Contains(screen, label) {
			t.Fatalf("%d-row pane lost %q:\n%s", height, label, screen)
		}
	}
	wheelUntil := func(zoneID, want string, button tea.MouseButton) {
		t.Helper()
		zone := m.zones.Get(zoneID)
		if zone == nil {
			t.Fatalf("missing scroll region %s", zoneID)
		}
		wheel := tea.MouseWheelMsg{X: zone.StartX + 1, Y: zone.StartY, Button: button}
		for range 60 {
			updated, _ = m.Update(wheel)
			m = updated.(Model)
			shown = m.View()
			if strings.Contains(ansi.Strip(shown.Content), want) {
				return
			}
		}
		t.Fatalf("scrolling %s could not reach %q:\n%s", zoneID, want, ansi.Strip(shown.Content))
	}
	wheelUntil(peekResultScrollZone, "RESULT_TAIL", tea.MouseWheelDown)
	if height >= 15 {
		wheelUntil(peekBriefScrollZone, "BRIEF_TAIL", tea.MouseWheelDown)
	}

	// Wheel over the actual one-row transcript, not over either detail.
	for y, row := range strings.Split(ansi.Strip(shown.Content), "\n") {
		if !strings.Contains(row, "CHILD_TAIL") {
			continue
		}
		wheel := tea.MouseWheelMsg{X: m.layout.body.X + int(pane.PeekRect.Col) + 1, Y: y, Button: tea.MouseWheelUp}
		for range 60 {
			updated, _ = m.Update(wheel)
			m = updated.(Model)
			shown = m.View()
			if strings.Contains(ansi.Strip(shown.Content), "CHILD_HEAD") {
				break
			}
		}
		break
	}
	if !strings.Contains(ansi.Strip(shown.Content), "CHILD_HEAD") {
		t.Fatalf("constrained transcript cannot scroll to its first words:\n%s", ansi.Strip(shown.Content))
	}
	for _, target := range []struct {
		id   string
		want []byte
	}{
		{peekZone(protocol.SubagentPeekCompose, 17, "child-a", "2/0"), protocol.EncodeGUISubagentPeekAction(protocol.SubagentPeekCompose, 17, "child-a", "", 2, 0)},
		{peekZone(protocol.SubagentPeekSubmit, 17, "child-a", ""), protocol.EncodeGUISubagentPeekAction(protocol.SubagentPeekSubmit, 17, "child-a", "", 0, 0)},
	} {
		zone := m.zones.Get(target.id)
		if zone == nil || zone.StartY >= int(pane.PeekRect.Height) {
			t.Fatalf("missing or clipped composer action %s", target.id)
		}
		shown.OnMouse(tea.MouseClickMsg{X: zone.StartX, Y: zone.StartY, Button: tea.MouseLeft})
		if hit := m.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, target.want) {
			t.Fatalf("constrained compose/submit lost exact target: %x want %x", hit.packet, target.want)
		}
	}
}

func TestSubagentPeekTinyStartedLinksDistinguishAndActivateEachChild(t *testing.T) {
	m := residentModel(t, 0)
	parent := []protocol.AgentChatMessage{{ID: 3, Kind: agentKindTool, Collapsed: true}, {ID: 4, Kind: agentKindTool, Collapsed: true}}
	updated, _ := m.Update(port.PacketMsg{Commands: []protocol.Command{
		beginFrame(1, 0), testThemeCommand(), peekChromeForTest(0, 0),
		conversationPlacementCommand(m, uiRect{X: m.layout.body.X, Y: m.layout.body.Y, Width: 14, Height: 25}),
		transcriptCommand(replaceFrame(1, parent...)), commitFrame(1),
	}})
	m = updated.(Model)
	shown := m.View()
	screen := ansi.Strip(shown.Content)
	for _, child := range []struct{ name, token string }{{"Audit", "child-a"}, {"Review", "child-b"}} {
		zone := m.zones.Get(peekZone(protocol.SubagentPeekStarted, 16, "", child.token))
		if zone == nil || !strings.Contains(strings.Split(screen, "\n")[zone.StartY], child.name) {
			t.Fatalf("12-column transcript cannot distinguish %s:\n%s", child.name, screen)
		}
		shown.OnMouse(tea.MouseClickMsg{X: zone.StartX, Y: zone.StartY, Button: tea.MouseLeft})
		want := protocol.EncodeGUISubagentPeekAction(protocol.SubagentPeekStarted, 16, "", child.token, 0, 0)
		if hit := m.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, want) {
			t.Fatalf("compact link %s lost exact target: %x want %x", child.name, hit.packet, want)
		}
	}
}

func TestSubagentPeekSharedPrefixLinksKeepMeaningfulNamesAndExactTargets(t *testing.T) {
	for _, fixture := range []struct {
		names, distinctions [2]string
	}{
		{[2]string{"Audit sources", "Audit links and targets"}, [2]string{"sourc", "links"}},
		{[2]string{"Audit very long sources", "Audit very long links"}, [2]string{"sourc", "links"}},
		{[2]string{"Audit very long sources with common ending", "Audit very long links with common ending"}, [2]string{"[1]", "[2]"}},
	} {
		names := fixture.names
		t.Run(names[0]+" vs "+names[1], func(t *testing.T) {
			m := residentModel(t, 0)
			peek := peekChromeForTest(0, 0)
			peek.Chrome.SubagentPeek.Steps[0].Label = "Started " + names[0]
			peek.Chrome.SubagentPeek.Steps[1].Label = "Started " + names[1]
			parent := []protocol.AgentChatMessage{{ID: 3, Kind: agentKindTool, Collapsed: true}, {ID: 4, Kind: agentKindTool, Collapsed: true}}
			updated, _ := m.Update(port.PacketMsg{Commands: []protocol.Command{
				beginFrame(1, 0), testThemeCommand(), peek,
				// 18 columns: the turn edge, then the 17 the steps draw in.
				conversationPlacementCommand(m, uiRect{X: m.layout.body.X, Y: m.layout.body.Y, Width: 18, Height: 25}),
				transcriptCommand(replaceFrame(1, parent...)), commitFrame(1),
			}})
			m = updated.(Model)
			shown := m.View()
			screen := strings.Split(ansi.Strip(shown.Content), "\n")
			for _, child := range []struct{ distinction, token string }{{fixture.distinctions[0], "child-a"}, {fixture.distinctions[1], "child-b"}} {
				zone := m.zones.Get(peekZone(protocol.SubagentPeekStarted, 16, "", child.token))
				if zone == nil || !strings.Contains(screen[zone.StartY], child.distinction) || strings.Contains(screen[zone.StartY], "Started") {
					t.Fatalf("12 available label cells lost %s:\n%s", child.distinction, strings.Join(screen, "\n"))
				}
				shown.OnMouse(tea.MouseClickMsg{X: zone.StartX, Y: zone.StartY, Button: tea.MouseLeft})
				want := protocol.EncodeGUISubagentPeekAction(protocol.SubagentPeekStarted, 16, "", child.token, 0, 0)
				if hit := m.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, want) {
					t.Fatalf("shared-prefix link %s lost exact target: %x want %x", child.distinction, hit.packet, want)
				}
			}
		})
	}
}

func TestSubagentPeekFullIdentityAndRetainedOutputAtStoryboardWidths(t *testing.T) {
	for _, size := range []struct {
		screen, height, parent, child int
		clipped                       bool
	}{{80, 24, 20, 20, false}, {120, 40, 40, 40, false}, {80, 24, 20, 20, true}, {120, 40, 40, 40, true}} {
		t.Run(fmt.Sprintf("%dx%d/clipped=%v", size.screen, size.height, size.clipped), func(t *testing.T) {
			m := residentModel(t, 0)
			updated, _ := m.Update(tea.WindowSizeMsg{Width: size.screen, Height: size.height})
			m = updated.(Model)
			peek := peekChromeForTest(1, peekFocused|peekHasResult)
			pane := &peek.Chrome.SubagentPeek.Panes[0]
			pane.Parent = "Review the marketing site for unfair claims"
			pane.Title = "Editorial and Jargon Roaster"
			pane.Prompt = ""
			pane.Elapsed = "3m"
			pane.Result = "RESULT_HEAD " + strings.Repeat("Report detail. ", 40) + "RESULT_TAIL"
			pane.ParentRect = generated.Rect{Width: uint16(size.parent), Height: uint16(size.height - 3)}
			pane.PeekRect = generated.Rect{Col: uint16(size.parent + 1), Width: uint16(size.child), Height: pane.ParentRect.Height}
			if size.clipped {
				// A resize can clip the old committed rectangle before the next frame.
				pane.PeekRect.Col = uint16(size.screen - size.child)
				pane.PeekRect.Width += 20
			}
			parent := sourceToolMessageForTest()
			child := protocol.AgentChatMessage{ID: 1, Kind: agentKindUser, Text: "Child activity"}
			updated, _ = m.Update(port.PacketMsg{Commands: []protocol.Command{
				beginFrame(1, 0), testThemeCommand(), peek,
				conversationPlacementCommand(m, uiRect{X: m.layout.body.X, Y: m.layout.body.Y, Width: size.parent, Height: size.height - 3}),
				transcriptCommand(replaceFrame(1, parent)), peekTranscriptForTest(replaceFrame(1, child)), commitFrame(1),
			}})
			m = updated.(Model)
			shown := m.View()
			screen := ansi.Strip(shown.Content)
			for _, label := range append(agentWrappedText(pane.Parent, size.child), agentWrappedText(pane.Title, size.child)...) {
				if !strings.Contains(screen, label) {
					t.Fatalf("selected identity lost %q:\n%s", label, screen)
				}
			}
			for _, label := range []string{"Working · 3m", "1 of 2", "Result", "PgUp/PgDn", "RESULT_HEAD", "╭─", "│i Message", "╰─"} {
				if !strings.Contains(screen, label) {
					t.Fatalf("peek lost %q:\n%s", label, screen)
				}
			}
			if strings.Contains(screen, "Ctrl+Alt+O") {
				t.Fatal("unfocused parent advertised a shortcut that the child intercepts")
			}
			output := "[Read retained output]"
			if size.parent == 20 {
				output = "[Read output]"
			}
			shown.OnMouse(folderRecoveryClickForTest(t, screen, output))
			if hit := m.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, protocol.EncodeGUIAgentReadRetainedOutput(parent.ID, parent.RetainedOutputOffer)) {
				t.Fatalf("parent retained-output control lost its offer: %x", hit.packet)
			}
			for range 20 {
				updated, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyPgDown})
				m = updated.(Model)
				shown = m.View()
			}
			if !strings.Contains(ansi.Strip(shown.Content), "RESULT_TAIL") {
				t.Fatalf("PageDown cannot read the end of the result:\n%s", ansi.Strip(shown.Content))
			}
		})
	}
}

func TestSubagentPeekRetainedShortcutFollowsCommittedFocus(t *testing.T) {
	m := residentModel(t, 0)
	updated, _ := m.Update(tea.WindowSizeMsg{Width: 150, Height: 38})
	m = updated.(Model)
	peek := peekChromeForTest(1, 0)
	pane := &peek.Chrome.SubagentPeek.Panes[0]
	pane.ParentRect = generated.Rect{Width: 70, Height: 30}
	pane.PeekRect = generated.Rect{Col: 71, Width: 50, Height: 30}
	parentFocus := focusOwnerCommand(0, 2)
	parentFocus.Chrome.FocusOwner.WindowID = 16
	updated, _ = m.Update(port.PacketMsg{Commands: []protocol.Command{
		beginFrame(1, 0), testThemeCommand(), peek, parentFocus,
		conversationPlacementCommand(m, uiRect{X: m.layout.body.X, Y: m.layout.body.Y, Width: 70, Height: 30}),
		transcriptCommand(replaceFrame(1, sourceToolMessageForTest())), commitFrame(1),
	}})
	m = updated.(Model)
	hasHint := func(m Model) bool { return strings.Contains(ansi.Strip(m.View().Content), "Ctrl+Alt+O reads latest") }
	if !hasHint(m) {
		t.Fatal("focused parent did not teach its retained-output shortcut")
	}
	childFocus := focusOwnerCommand(0, 2)
	childFocus.Chrome.FocusOwner.WindowID = 17
	pane.Flags = peekFocused
	updated, _ = m.Update(port.PacketMsg{Commands: []protocol.Command{beginFrame(2, 1), peek, childFocus, commitFrame(2)}})
	m = updated.(Model)
	if hasHint(m) {
		t.Fatal("cached parent transcript still teaches a key owned by the child")
	}
	pane.Flags = 0
	updated, _ = m.Update(port.PacketMsg{Commands: []protocol.Command{beginFrame(3, 2), peek, parentFocus, commitFrame(3)}})
	m = updated.(Model)
	if !hasHint(m) {
		t.Fatal("restoring parent focus did not restore the correct shortcut")
	}
	// The hint and actual shortcut must both disappear when another surface
	// owns the keyboard, even without an open peek.
	noPeek := peekChromeForTest(0, 0)
	sourceFocus := focusOwnerCommand(0, 0)
	updated, _ = m.Update(port.PacketMsg{Commands: []protocol.Command{beginFrame(4, 3), noPeek, sourceFocus, commitFrame(4)}})
	m = updated.(Model)
	if hasHint(m) {
		t.Fatal("source focus advertised an agent shortcut")
	}
	out := make(chan []byte, 64)
	m.out = out
	key := tea.KeyPressMsg{Code: 'o', Mod: tea.ModCtrl | tea.ModAlt}
	want := protocol.EncodeGUIAgentReadRetainedOutput(sourceToolMessageForTest().ID, sourceToolMessageForTest().RetainedOutputOffer)
	updated, _ = m.Update(key)
	m = updated.(Model)
	assertPacketCount(t, drainOutboundPackets(out), want, 0)

	updated, _ = m.Update(port.PacketMsg{Commands: []protocol.Command{beginFrame(5, 4), parentFocus, commitFrame(5)}})
	m = updated.(Model)
	if !hasHint(m) {
		t.Fatal("parent focus without peek did not teach its shortcut")
	}
	drainOutboundPackets(out)
	_, _ = m.Update(key)
	assertPacketCount(t, drainOutboundPackets(out), want, 1)
}

func TestSubagentPeekParentAppearsOnceWhenLongChildCannotFit(t *testing.T) {
	m := residentModel(t, 0)
	pane := peekChromeForTest(1, peekFocused).Chrome.SubagentPeek.Panes[0]
	pane.Parent = "Parent identity"
	pane.Title = strings.Repeat("Detailed child title ", 40)
	pane.Prompt = ""
	screen := ansi.Strip(strings.Join(m.renderSubagentPeek(pane, 20, 14), "\n"))
	if strings.Count(screen, pane.Parent) != 1 || !strings.Contains(screen, "q Close") {
		t.Fatalf("narrow identity lost or duplicated its parent or close action:\n%s", screen)
	}
}
