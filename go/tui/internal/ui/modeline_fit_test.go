package ui

import (
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"

	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

// boardModeline is the "editing while Minga works" modeline as the BEAM sends it: the design's order, with drop ranks filetype 2, position 3, git 4, Minga 5 (compact) and warnings 6.
func boardModeline() protocol.StatusBar {
	working := byte(1)
	return protocol.StatusBar{
		Left: []protocol.StatusSegment{
			{Name: "mode", Text: "NORMAL"},
			{Name: "needs_you", Text: "Needs you", State: 2, Label: "1 task needs you", Key: "SPC a a", Command: "agent_tasks", HasCompact: true, Compact: "1"},
			{Name: "filename", Text: "chrome_state.ex ●", Command: "buffer_list"},
			{Name: "change", Text: "change 1/2"},
			{Name: "git", Text: "main +11", Drop: 4},
			{Name: "minga", Text: "Minga working 2/3", Drop: 5, HasCompact: true, Compact: "2/3", State: working},
			{Name: "errors", Text: "1"},
			{Name: "warnings", Text: "2", Drop: 6},
		},
		Right: []protocol.StatusSegment{
			{Name: "filetype", Text: "Elixir", Drop: 2},
			{Name: "position", Text: "240:31", Drop: 3},
		},
	}
}

func TestModelineDropsSegmentsInTheBEAMsOrderAsTheTerminalNarrows(t *testing.T) {
	cases := []struct {
		width   int
		present []string
		absent  []string
	}{
		{150, []string{"NORMAL", "◉ Needs you", "chrome_state.ex ●", "change 1/2", "main +11", "◐ Minga working 2/3", "E 1", "W 2", "Elixir", "240:31"}, nil},
		{90, []string{"main +11", "◐ Minga working 2/3", "W 2"}, []string{"Elixir", "240:31"}},
		{80, []string{"◐ Minga working 2/3", "W 2"}, []string{"main +11", "Elixir", "240:31"}},
		{70, []string{"◐ 2/3", "W 2"}, []string{"Minga working", "main +11"}},
		{60, []string{"NORMAL", "◉ 1", "chrome_state.ex ●", "change 1/2", "◐ 2/3", "E 1"}, []string{"W 2", "More ›"}},
	}
	for _, tc := range cases {
		model := New(uint16(tc.width), 24, nil)
		footer := ansi.Strip(model.renderStatusSegments(boardModeline()))
		for _, want := range tc.present {
			if !strings.Contains(footer, want) {
				t.Errorf("width %d: missing %q in %q", tc.width, want, footer)
			}
		}
		for _, gone := range tc.absent {
			if strings.Contains(footer, gone) {
				t.Errorf("width %d: %q should have given way in %q", tc.width, gone, footer)
			}
		}
		if got := ansi.StringWidth(footer); got > tc.width {
			t.Errorf("width %d: modeline is %d cells wide: %q", tc.width, got, footer)
		}
	}
}

func richModeline() protocol.StatusBar {
	status := boardModeline()
	status.Left[2].Text = "project_search_timeout_and_retry_policy.ex  search ●"
	status.Left[2].Compact = "project…icy.ex  search ●"
	status.Left[2].HasCompact = true
	status.Left[2].Label = "project_search_timeout_and_retry_policy.ex  search, unsaved"
	status.Left[2].Key = "SPC ,"
	status.Left = append(status.Left, protocol.StatusSegment{Name: "problem", Text: "config: defaults", Command: "open_config", Label: "Config did not load, using defaults"})
	return status
}

func TestRichModelineFitsEssentialFactsAndExactTargets(t *testing.T) {
	status := richModeline()
	model := New(80, 24, nil)
	model.chrome[generated.OPGuiStatusBar] = protocol.ChromePayload{Status: status}
	model.layout = model.computeLayout()
	view := model.View()
	footer := ansi.Strip(model.footerLines()[0])
	for _, fact := range []string{"NORMAL", "◉ 1", "project…icy.ex  search ●", "change 1/2", "◐ 2/3", "E 1", "config: defaults"} {
		if !strings.Contains(footer, fact) {
			t.Fatalf("essential fact %q missing: %q", fact, footer)
		}
	}
	if ansi.StringWidth(footer) != 80 || strings.Contains(footer, "More ›") {
		t.Fatalf("the compact forms should fit in 80 columns: %q", footer)
	}
	zone := waitForZone(t, model, zoneIDModelineSegment(2))
	click := tea.MouseClickMsg(tea.Mouse{X: zone.StartX, Y: zone.StartY, Button: tea.MouseLeft})
	view.OnMouse(click)
	if hit := model.presentedClick.take(); !hit.claimed || string(hit.packet) != string(protocol.EncodeGUIExecuteCommand("buffer_list")) {
		t.Fatalf("compacted filename lost its command: %+v", hit)
	}
	updated, _ := updateFromPublishedView(model, view, tea.MouseMotionMsg(tea.Mouse{X: zone.StartX, Y: zone.StartY}))
	hovered := updated.(Model)
	if got := ansi.Strip(hovered.View().Content); strings.Contains(got, "project_search_timeout_and_retry_policy.ex") {
		t.Fatalf("an unfit hover must not paint a separate overlay")
	}
}

func TestModelineOverflowOpensSharedInspectionAndRestoresFullRowOnResize(t *testing.T) {
	status := richModeline()
	model := New(32, 24, nil)
	model.chrome[generated.OPGuiStatusBar] = protocol.ChromePayload{Status: status}
	model.layout = model.computeLayout()
	view := model.View()
	footer := ansi.Strip(model.footerLines()[0])
	if ansi.StringWidth(footer) != 32 || !strings.Contains(footer, "More ›") || !strings.Contains(footer, "NORMAL") {
		t.Fatalf("overflow control must remain visible beside whole chips: %q", footer)
	}
	zone := waitForZone(t, model, zoneIDModelineMore)
	view.OnMouse(tea.MouseClickMsg(tea.Mouse{X: zone.StartX, Y: zone.StartY, Button: tea.MouseLeft}))
	if hit := model.presentedClick.take(); !hit.claimed || string(hit.packet) != string(protocol.EncodeGUIExecuteCommand("inspect_modeline")) {
		t.Fatalf("More must open the same BEAM command as the keyboard, got %+v", hit)
	}
	next, _ := model.Update(tea.WindowSizeMsg{Width: 150, Height: 38})
	footer = ansi.Strip(next.(Model).footerLines()[0])
	if strings.Contains(footer, "More ›") || !strings.Contains(footer, status.Left[2].Text) || !strings.Contains(footer, "config: defaults") {
		t.Fatalf("widening should restore the full modeline: %q", footer)
	}
}

func TestTaskReviewSourceActionsFitOrExposeInspection(t *testing.T) {
	status := boardModeline()
	status.ModelineInspectionKey = "SPC h m"
	const keep = "in_file_review_at:keep:1:<0.42.0>:2:3:4"
	status.Left = append(status.Left,
		protocol.StatusSegment{Name: "review_keep", Text: "SPC a y Keep", Key: "SPC a y", Command: keep, Drop: 7},
		protocol.StatusSegment{Name: "review_reject", Text: "SPC a d Reject", Key: "SPC a d", Command: "in_file_review_at:reject:1:<0.42.0>:2:3:4", Drop: 7},
		protocol.StatusSegment{Name: "review_next", Text: "]h Next", Key: "]h", Command: "next_minga_change_at:1:<0.42.0>:2:3:4", Drop: 7},
		protocol.StatusSegment{Name: "review_diff", Text: "g. Show Diff…", Key: "g.", Command: "in_file_review_at:act:1:<0.42.0>:2:3:4", Drop: 7},
	)
	status.Left[2].Text = "retry.ex"
	model := New(120, 40, nil)
	model.chrome[generated.OPGuiStatusBar] = protocol.ChromePayload{Status: status}
	model.layout = model.computeLayout()
	view := model.View()
	for _, label := range []string{"change 1/2", "SPC a y Keep", "SPC a d Reject", "]h Next", "g. Show Diff…"} {
		if !strings.Contains(ansi.Strip(model.footerLines()[0]), label) {
			t.Fatalf("wide source footer omitted %q: %s", label, ansi.Strip(model.footerLines()[0]))
		}
	}
	zone := waitForZone(t, model, zoneIDModelineSegment(8))
	view.OnMouse(tea.MouseClickMsg(tea.Mouse{X: zone.StartX, Y: zone.StartY, Button: tea.MouseLeft}))
	if hit := model.presentedClick.take(); !hit.claimed || string(hit.packet) != string(protocol.EncodeGUIExecuteCommand(keep)) {
		t.Fatalf("Keep lost its painted target: %+v", hit)
	}
	next, _ := model.Update(tea.WindowSizeMsg{Width: 80, Height: 24})
	compact := next.(Model)
	view = compact.View()
	if footer := ansi.Strip(compact.footerLines()[0]); !strings.Contains(footer, "change 1/2") || !strings.Contains(footer, "More ›") {
		t.Fatalf("compact source omitted its position or action inspection: %q", footer)
	}
	zone = waitForZone(t, compact, zoneIDModelineMore)
	view.OnMouse(tea.MouseClickMsg(tea.Mouse{X: zone.StartX, Y: zone.StartY, Button: tea.MouseLeft}))
	if hit := compact.presentedClick.take(); !hit.claimed || string(hit.packet) != string(protocol.EncodeGUIExecuteCommand("inspect_modeline")) {
		t.Fatalf("compact source inspection lost its command: %+v", hit)
	}
	rich := richModeline()
	rich.Left = append(rich.Left, status.Left[8:]...)
	compact.chrome[generated.OPGuiStatusBar] = protocol.ChromePayload{Status: rich}
	if footer := ansi.Strip(compact.footerLines()[0]); !strings.Contains(footer, "config: defaults") || !strings.Contains(footer, "E 1") {
		t.Fatalf("source actions displaced protected editing facts: %q", footer)
	}
}

func TestModelineMoreTeachesTheActiveInspectionKey(t *testing.T) {
	status := richModeline()
	status.ModelineInspectionKey = "SPC h m"
	model := New(32, 24, nil)
	model.chrome[generated.OPGuiStatusBar] = protocol.ChromePayload{Status: status}
	model.layout = model.computeLayout()
	shown := model.View()
	zone := waitForZone(t, model, zoneIDModelineMore)
	updated, _ := updateFromPublishedView(model, shown, tea.MouseMotionMsg(tea.Mouse{X: zone.StartX, Y: zone.StartY}))
	hovered := updated.(Model)
	if footer := ansi.Strip(hovered.footerLines()[0]); !strings.Contains(footer, status.ModelineInspectionKey) {
		t.Fatalf("More should teach the active inspection key when the echo lane fits it: %q", footer)
	}
	status.ModelineInspectionKey = ""
	hovered.chrome[generated.OPGuiStatusBar] = protocol.ChromePayload{Status: status}
	if footer := ansi.Strip(hovered.footerLines()[0]); strings.Contains(footer, "SPC h m") {
		t.Fatalf("More must not advertise an inactive leader key: %q", footer)
	}
}

func TestModelineMoreDoesNotClaimACoveredCell(t *testing.T) {
	model := New(32, 10, nil)
	model.chrome[generated.OPGuiStatusBar] = protocol.ChromePayload{Status: richModeline()}
	model.layout = model.computeLayout()
	_ = model.View()
	zone := waitForZone(t, model, zoneIDModelineMore)
	model.chrome[generated.OPGuiHoverPopup] = protocol.ChromePayload{Hover: protocol.HoverPopup{
		Visible: true, Focused: true, Lines: []protocol.RichLine{{Segments: []protocol.RichSegment{{Text: "Modeline"}}}},
	}}
	model.surfacePlacements = []generated.SurfacePlacement{{
		SurfaceID: surfaceIDHoverPopup, Z: 290,
		Rect: generated.Rect{Row: uint16(zone.StartY - model.layout.grid.Y), Width: 32, Height: 1},
	}}
	click := tea.MouseClickMsg(tea.Mouse{X: zone.StartX, Y: zone.StartY, Button: tea.MouseLeft})
	if packet, handled := model.semanticMousePacket(click); handled || packet != nil {
		t.Fatalf("a covered More cell belongs to the placed hover, not the modeline: %v", packet)
	}
	covered := model.View()
	covered.OnMouse(click)
	if hit := model.presentedClick.take(); string(hit.packet) == string(protocol.EncodeGUIExecuteCommand("inspect_modeline")) {
		t.Fatal("the painted hover must not activate covered More")
	}
}

func TestModelineMinimumWidthStillShowsTheOverflowControlWithPendingKeys(t *testing.T) {
	model := New(modelineMinimumWidth, 24, nil)
	status := richModeline()
	status.PendingKeys = strings.Repeat("9", 40)
	footer := ansi.Strip(model.renderStatusSegments(status))
	if ansi.StringWidth(footer) != modelineMinimumWidth || !strings.Contains(footer, "More") || !strings.Contains(footer, "NORMAL") {
		t.Fatalf("pending keys must not clip the continuation affordance: %q", footer)
	}
}

func TestModelineSegmentsSitOneGapApartInsideTheInsets(t *testing.T) {
	model := New(60, 24, nil)
	status := protocol.StatusBar{
		Left:  []protocol.StatusSegment{{Name: "mode", Text: "NORMAL"}, {Name: "filename", Text: "a.ex"}},
		Right: []protocol.StatusSegment{{Name: "filetype", Text: "Elixir", Drop: 2}, {Name: "position", Text: "1:1", Drop: 3}},
	}
	footer := ansi.Strip(model.renderStatusSegments(status))
	pill := gap(modelinePillPaddingH) + "NORMAL" + gap(modelinePillPaddingH)
	if !strings.HasPrefix(footer, gap(modelineInset)+pill+gap(modelineSegmentGap)+"a.ex") {
		t.Fatalf("left cluster should start at the inset, one gap after the pill: %q", footer)
	}
	if !strings.HasSuffix(footer, "Elixir"+gap(modelineSegmentGap)+"1:1"+gap(modelineInset)) {
		t.Fatalf("right cluster should end at the trailing inset: %q", footer)
	}
	if strings.Contains(footer, "│") {
		t.Fatalf("segments are separated by a gap, not a rule: %q", footer)
	}
}

func TestModelineStateGlyphComesFromTheStateToken(t *testing.T) {
	model := New(80, 24, nil)
	for _, state := range generated.SpineStates {
		token := state.Token()
		wire := byte(0)
		for candidate := byte(1); candidate < 16; candidate++ {
			if got, ok := generated.SpineStateFromWire(candidate); ok && got == state {
				wire = candidate
			}
		}
		rendered := ansi.Strip(model.renderModelineSegment(protocol.StatusSegment{Name: "minga", Text: "Minga", State: wire}, false))
		if rendered != token.Glyph+gap(modelineGlyphToWords)+"Minga" {
			t.Errorf("%s: rendered %q", token.ID, rendered)
		}
	}
}

func TestModelineHoverEchoesMeaningAndKey(t *testing.T) {
	model := New(150, 24, nil)
	model.chrome[generated.OPGuiStatusBar] = protocol.ChromePayload{Status: boardModeline()}
	model.layout = model.computeLayout()
	view := model.View()

	zone := waitForZone(t, model, zoneIDModelineSegment(1))
	hover := tea.MouseMotionMsg(tea.Mouse{X: zone.StartX + 1, Y: zone.StartY})
	updated, _ := updateFromPublishedView(model, view, hover)
	model = updated.(Model)
	if footer := ansi.Strip(model.footerLines()[0]); !strings.Contains(footer, "1 task needs you · SPC a a") {
		t.Fatalf("the echo line should show the hover text: %q", footer)
	}

	view = model.View()
	view.OnMouse(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: zone.StartX + 1, Y: zone.StartY}))
	if hit := model.presentedClick.take(); !hit.claimed || string(hit.packet) != string(protocol.EncodeGUIExecuteCommand("agent_tasks")) {
		t.Fatalf("clicking needs-you should run its key's command, hit=%+v", hit)
	}

	// The hover text is read from the current segments: once needs-you is gone, so is its echo.
	resolved := boardModeline()
	resolved.Left = append(resolved.Left[:1:1], resolved.Left[2:]...)
	model.chrome[generated.OPGuiStatusBar] = protocol.ChromePayload{Status: resolved}
	if footer := ansi.Strip(model.footerLines()[0]); strings.Contains(footer, "needs you · SPC a a") {
		t.Fatalf("a stale hover outlived its segment: %q", footer)
	}

	updated, _ = model.Update(tea.MouseMotionMsg(tea.Mouse{X: 0, Y: 0}))
	if updated.(Model).modelineHover.valid {
		t.Fatal("hover away from the modeline should clear the hover")
	}
}

func TestNarrowModelineMakesRoomWithoutMovingTheHoveredSegment(t *testing.T) {
	status := protocol.StatusBar{
		Left: []protocol.StatusSegment{
			{Name: "mode", Text: "NORMAL"},
			{Name: "needs_you", Text: "Needs you", State: 2, Label: "1 task needs you", Key: "SPC a a", Command: "agent_tasks"},
			{Name: "filename", Text: "storyboard.ex ●"},
			{Name: "git", Text: "main +11", Drop: 4},
			{Name: "minga", Text: "Minga here", Drop: 5, HasCompact: true, State: 1},
		},
		Right: []protocol.StatusSegment{
			{Name: "filetype", Text: "Elixir", Label: "Select file type", Key: "SPC f t", Drop: 2},
			{Name: "position", Text: "1:1"},
		},
	}
	for _, tc := range []struct {
		index int
		label string
		cue   string
	}{
		{1, "◉ Needs you", "1 task needs you · SPC a a"},
		{5, "Elixir", "Select file type · SPC f t"},
	} {
		t.Run(tc.label, func(t *testing.T) {
			model := New(80, 24, nil)
			model.chrome[generated.OPGuiStatusBar] = protocol.ChromePayload{Status: status}
			model.layout = model.computeLayout()
			view := model.View()
			zone := waitForZone(t, model, zoneIDModelineSegment(tc.index))
			x, y := zone.StartX, zone.StartY
			before := ansi.Strip(model.footerLines()[0])
			updated, _ := updateFromPublishedView(model, view, tea.MouseMotionMsg(tea.Mouse{X: x, Y: y}))
			model = updated.(Model)
			after := ansi.Strip(model.footerLines()[0])
			start := strings.Index(after, tc.label)
			if start < 0 || ansi.StringWidth(after[:start]) != x || !strings.Contains(after, tc.cue) {
				t.Fatalf("missing cue or moved target at column %d:\nbefore %q\nafter  %q", x, before, after)
			}
			if !strings.Contains(after, "  "+tc.cue+"  ") && !strings.HasSuffix(strings.TrimRight(after, " "), "  "+tc.cue) {
				t.Fatalf("hover explanation merged into adjacent modeline facts: %q", after)
			}
			updated, _ = model.Update(tea.MouseMotionMsg(tea.Mouse{X: 0, Y: 0}))
			if cleared := ansi.Strip(updated.(Model).footerLines()[0]); cleared != before {
				t.Fatalf("leaving the modeline should restore its original layout:\nbefore %q\nafter  %q", before, cleared)
			}
		})
	}
}

func TestModelineCompactHoverOffersInspectionKeyWhenFullCueCannotFit(t *testing.T) {
	status := boardModeline()
	status.Left[2].Text = "project_search.ex ●"
	status.Left[5].Text = "Minga here 2/3"
	status.Left = status.Left[:6]
	status.ModelineInspectionKey = "SPC h m"
	model := New(80, 24, nil)
	model.chrome[generated.OPGuiStatusBar] = protocol.ChromePayload{Status: status}
	model.layout = model.computeLayout()
	view := model.View()
	zone := waitForZone(t, model, zoneIDModelineSegment(1))
	before := ansi.Strip(model.footerLines()[0])
	updated, _ := updateFromPublishedView(model, view, tea.MouseMotionMsg(tea.Mouse{X: zone.StartX + 1, Y: zone.StartY}))
	hovered := updated.(Model)
	after := ansi.Strip(hovered.footerLines()[0])
	for _, fact := range []string{"NORMAL", "Needs you", "project_search.ex", "change 1/2", "2/3", "SPC h m"} {
		if !strings.Contains(after, fact) {
			t.Fatalf("missing %q in the compact hover: %q", fact, after)
		}
	}
	hovered.View().OnMouse(tea.MouseClickMsg(tea.Mouse{X: zone.StartX + 1, Y: zone.StartY, Button: tea.MouseLeft}))
	if hit := hovered.presentedClick.take(); !hit.claimed || string(hit.packet) != string(protocol.EncodeGUIExecuteCommand("agent_tasks")) {
		t.Fatalf("compact hover changed its exact target: %+v", hit)
	}
	updated, _ = hovered.Update(tea.MouseMotionMsg(tea.Mouse{X: 0, Y: 0}))
	if cleared := ansi.Strip(updated.(Model).footerLines()[0]); cleared != before {
		t.Fatalf("leaving the modeline did not restore the row: %q", cleared)
	}
}

func TestModelineHoverCompactsFactsOnlyWhenThePointerStillFits(t *testing.T) {
	status := boardModeline()
	status.Left[2].Text = "project_search.ex ●"
	status.Left[2].HasCompact = true
	status.Left[2].Compact = "project…rch.ex ●"
	status.Left[5].Text = "Minga here 2/3"
	status.Left = status.Left[:6]
	status.ModelineInspectionKey = "SPC h m"
	for _, tc := range []struct {
		name   string
		offset int
		want   []string
		absent string
	}{
		{"compact target", 1, []string{"◉ 1", "project…rch.ex ●", "change 1/2", "◐ 2/3", "  1 task needs you · SPC a a"}, "SPC h m"},
		{"pointer outside compact target", 5, []string{"◉ Needs you", "project_search.ex ●", "change 1/2", "◐ 2/3", "SPC h m"}, "1 task needs you"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			model := New(80, 24, nil)
			model.chrome[generated.OPGuiStatusBar] = protocol.ChromePayload{Status: status}
			model.layout = model.computeLayout()
			view := model.View()
			before := ansi.Strip(model.footerLines()[0])
			zone := waitForZone(t, model, zoneIDModelineSegment(1))
			point := tea.Mouse{X: zone.StartX + tc.offset, Y: zone.StartY}
			updated, _ := updateFromPublishedView(model, view, tea.MouseMotionMsg(point))
			dwell := updated.(Model)
			footer := ansi.Strip(dwell.footerLines()[0])
			for _, fact := range tc.want {
				if !strings.Contains(footer, fact) {
					t.Fatalf("missing %q in %q", fact, footer)
				}
			}
			if strings.Contains(footer, tc.absent) {
				t.Fatalf("unexpected %q in %q", tc.absent, footer)
			}
			point.Button = tea.MouseLeft
			dwell.View().OnMouse(tea.MouseClickMsg(point))
			if hit := dwell.presentedClick.take(); !hit.claimed || string(hit.packet) != string(protocol.EncodeGUIExecuteCommand("agent_tasks")) {
				t.Fatalf("hover changed its click target: %+v", hit)
			}
			updated, _ = dwell.Update(tea.KeyPressMsg(tea.Key{Code: tea.KeyEsc}))
			cleared := updated.(Model)
			if after := ansi.Strip(cleared.footerLines()[0]); cleared.modelineHover.valid || after != before {
				t.Fatalf("Escape did not restore the resting modeline:\nbefore %q\nafter  %q", before, after)
			}
		})
	}
}

func TestNarrowModelineKeepsOptionalSegmentsWhenTheFullCueCannotFit(t *testing.T) {
	model := New(70, 24, nil)
	model.chrome[generated.OPGuiStatusBar] = protocol.ChromePayload{Status: boardModeline()}
	model.layout = model.computeLayout()
	view := model.View()
	zone := waitForZone(t, model, zoneIDModelineSegment(1))
	before := ansi.Strip(model.footerLines()[0])
	if !strings.Contains(before, "W 2") {
		t.Fatalf("the fixture must have optional content that would be hidden by an unsuccessful squeeze: %q", before)
	}
	updated, _ := updateFromPublishedView(model, view, tea.MouseMotionMsg(tea.Mouse{X: zone.StartX, Y: zone.StartY}))
	if after := ansi.Strip(updated.(Model).footerLines()[0]); after != before {
		t.Fatalf("hovering should not hide optional content when the full cue cannot fit:\nbefore %q\nafter  %q", before, after)
	}
}

// A long notice reserves at most a third of the row, as on macOS, so optional segments are not all dropped for it.
func TestModelineNoticeReservesAtMostAThird(t *testing.T) {
	model := New(150, 24, nil)
	status := boardModeline()
	status.Message = strings.Repeat("a long notice ", 20)
	footer := ansi.Strip(model.renderStatusSegments(status))
	for _, kept := range []string{"main +11", "◐ Minga working 2/3", "W 2"} {
		if !strings.Contains(footer, kept) {
			t.Fatalf("a long notice displaced %q: %q", kept, footer)
		}
	}
	if !strings.Contains(footer, "a long notice") {
		t.Fatalf("the notice should still show, cut to its room: %q", footer)
	}
}

func TestNoticeReservationDoesNotShortenEssentialLabelsThatFitTheRow(t *testing.T) {
	model := New(80, 24, nil)
	status := boardModeline()
	status.Left[2].HasCompact = true
	status.Left[2].Compact = "chrome…ex ●"
	status.Message = strings.Repeat("a long notice ", 20)
	footer := ansi.Strip(model.renderStatusSegments(status))
	for _, fact := range []string{"◉ Needs you", "chrome_state.ex ●", "◐ 2/3", "E 1"} {
		if !strings.Contains(footer, fact) {
			t.Fatalf("a notice's reservation shortened an essential label %q: %q", fact, footer)
		}
	}
}

// Which-key and the picker paint above any BEAM-placed footer band, whose layer z is its placement z (at most 301) plus 2 (#4157).
func TestModalLayersPaintAboveFooterBands(t *testing.T) {
	const highestBandLayerZ = 301 + 2
	// Each layer's shadow sits at its z minus 1, so that must still clear the layer below.
	if pickerLayerZ-1 <= highestBandLayerZ || whichKeyLayerZ <= pickerLayerZ || actMenuLayerZ <= whichKeyLayerZ {
		t.Fatalf("the picker (%d), which-key (%d) and act menu (%d) must paint above footer bands (%d) and in that order", pickerLayerZ, whichKeyLayerZ, actMenuLayerZ, highestBandLayerZ)
	}
}
