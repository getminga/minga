package main

import (
	"bytes"
	"fmt"
	"testing"

	"github.com/diamondburned/gotk4/pkg/core/glib"
	"github.com/diamondburned/gotk4/pkg/gio/v2"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/getminga/minga/go/internal/frame"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

func TestHomeItemTextPreservesIdentityAndAction(t *testing.T) {
	for _, tt := range []struct {
		item protocol.EmptyStateItem
		want string
	}{
		{protocol.EmptyStateItem{JumpKey: "2", Icon: "◆", Label: "root.ex", Detail: "lib/workspace", Meta: "2 h ago"}, "2 · ◆ · root.ex · lib/workspace · 2 h ago"},
		{protocol.EmptyStateItem{Chord: "SPC o p", Label: "File tree"}, "SPC o p · File tree"},
		{protocol.EmptyStateItem{State: "needs_you", Label: "Update notes", Detail: "Needs you"}, "◉ · Update notes · Needs you"},
	} {
		if got := homeItemText(tt.item); got != tt.want {
			t.Fatalf("home row = %q, want %q", got, tt.want)
		}
	}
}

func TestHomeRevealsSelectedRowBelowCompactViewport(t *testing.T) {
	if !nativeGTKTest(t) {
		return
	}
	app := gtk.NewApplication("dev.mingacode.HomeSelectionTest", gio.ApplicationNonUnique)
	completed := false
	app.ConnectActivate(func() {
		window := gtk.NewApplicationWindow(app)
		window.SetDefaultSize(800, 540)
		f := &frontend{overlays: gtk.NewFixed(), width: 800, height: 480}
		window.SetChild(f.overlays)
		items := make([]protocol.EmptyStateItem, 40)
		for i := range items {
			items[i] = protocol.EmptyStateItem{ID: fmt.Sprintf("task-%d", i), Label: fmt.Sprintf("Task %d", i)}
		}
		home := protocol.EmptyState{Visible: true, Title: "Home", FocusedID: items[0].ID, Sections: []protocol.EmptyStateSection{{Title: "Minga agents", Items: items}}}
		f.showHome(home)
		window.Present()
		changed := false
		glib.TimeoutAdd(20, func() bool {
			scroll := f.chromeView.widgets[0].(*gtk.ScrolledWindow)
			adj := scroll.VAdjustment()
			if adj.PageSize() <= 0 || adj.Upper() <= adj.PageSize() {
				return true
			}
			if !changed {
				f.overlays.Remove(scroll)
				f.chromeView.widgets = nil
				home.FocusedID = items[len(items)-1].ID
				f.showHome(home)
				changed = true
				return true
			}
			if adj.Value() <= 0 {
				return true
			}
			if adj.Value()+adj.PageSize() < adj.Upper()-float64(listingRowHeight) {
				t.Errorf("last row remains outside viewport: value=%v page=%v upper=%v", adj.Value(), adj.PageSize(), adj.Upper())
			}
			completed = true
			app.Quit()
			return false
		})
		glib.TimeoutAdd(2000, func() bool { app.Quit(); return false })
	})
	app.Run([]string{"home-selection-test"})
	if !completed {
		t.Fatal("selected row was not revealed after compact Home rebuilt")
	}
}
func TestPickerFullPayloadSupersedesNarrowSelection(t *testing.T) {
	var f frontend
	full := func(selected uint16, revision uint32) protocol.ChromePayload {
		return protocol.ChromePayload{Opcode: generated.OPGuiPicker, Picker: protocol.Picker{
			Visible: true, Generation: 7, ListRevision: revision, Selected: selected,
			Items: []protocol.PickerItem{{ActivationID: 51}, {ActivationID: 97}, {ActivationID: 14}},
		}}
	}
	narrow := func(generation, id uint32) protocol.ChromePayload {
		return protocol.ChromePayload{
			Opcode:          generated.OPGuiPickerSelection,
			PickerSelection: protocol.PickerSelection{Generation: generation, SelectedID: id},
		}
	}
	commit := func(keyframe bool, wantID uint32, chrome ...protocol.ChromePayload) {
		t.Helper()
		candidate := frame.Candidate{Keyframe: keyframe}
		for _, payload := range chrome {
			candidate.Commands = append(candidate.Commands, protocol.Command{Kind: protocol.CommandChrome, Chrome: payload})
		}
		next, err := f.prepareScene(&candidate)
		if err != nil {
			t.Fatal(err)
		}
		f.scene = next
		picker := next.chrome[generated.OPGuiPicker].Picker
		if got := picker.Items[picker.Selected].ActivationID; got != wantID {
			t.Fatalf("visible selection is ID %d, want %d", got, wantID)
		}
	}
	commit(true, 97, full(1, 1))
	commit(false, 14, narrow(7, 14))
	commit(false, 51, full(0, 2))
	commit(false, 51, narrow(6, 14), narrow(7, 99))
	commit(false, 97, narrow(7, 14), full(1, 3))
	commit(false, 14, full(0, 4), narrow(7, 14))
}

func TestNativePickerNextSteps(t *testing.T) {
	if !nativeGTKTest(t) {
		return
	}
	var packets [][]byte
	f := frontend{
		root:       gtk.NewOverlay(),
		modalLayer: gtk.NewFixed(),
		width:      900,
		height:     600,
		send:       func(packet []byte) bool { packets = append(packets, packet); return true },
	}
	f.root.Allocate(f.width, f.height, -1, nil)
	picker := protocol.Picker{
		Visible: true, Generation: 7, ListRevision: 11, Selected: 1,
		Title: "Search project", Query: "missing",
		Empty: &generated.EmptyList{Title: "No results", Why: "Ignored and hidden files were skipped."},
		Items: []protocol.PickerItem{
			{ActivationID: 51, Label: "Search ignored files too", Annotation: "-- -u"},
			{ActivationID: 97, Label: "Search hidden files too", Annotation: "--hidden", Group: "Files", Subgroup: "Hidden"},
			{ActivationID: 14, Label: "Search all files", Annotation: "-- -uu", Group: "Files", Subgroup: "All"},
		},
	}
	f.scene.chrome = map[byte]protocol.ChromePayload{
		generated.OPGuiPicker:     {Picker: picker},
		generated.OPGuiFocusOwner: {FocusOwner: generated.GuiFocusOwnerFields{Surface: pickerFocusSurface, Generation: picker.Generation}},
	}
	f.showPicker(picker)
	list, ok := f.chromeView.pickerRows.FirstChild().(*gtk.ListBox)
	if !ok || !list.HasCSSClass("minga-picker-steps") || list.NextSibling() != nil {
		t.Fatal("next steps and their headings must be in the native list")
	}
	if !nativeAccessibleLabelMatches(list, "Search project choices") {
		t.Fatal("next steps list lost its accessible name")
	}
	for index, name := range []string{"Search ignored files too · -- -u", "Search hidden files too · --hidden", "Search all files · -- -uu"} {
		row := list.RowAtIndex(index)
		if row == nil {
			t.Fatalf("missing row %d", index)
		}
		button, ok := row.Child().(*gtk.Button)
		if !ok || !nativeAccessibleLabelMatches(row, name) || !nativeAccessibleLabelMatches(button, name) {
			t.Fatalf("row %d lost its accessible action name %q", index, name)
		}
		if index == 1 {
			header, ok := row.Header().(*gtk.Box)
			if !ok || header.FirstChild().(*gtk.Label).Text() != "Files" || header.LastChild().(*gtk.Label).Text() != "Hidden" {
				t.Fatal("group and subgroup are not displayed before the associated row")
			}
		}
	}
	if list.RowAtIndex(3) != nil || list.SelectedRow() == nil || list.SelectedRow().Index() != 1 {
		t.Fatal("list membership or selection differs from the committed picker")
	}
	// A click on the unselected first row must activate its identity, not the selected row.
	packets = nil
	first := list.RowAtIndex(0).Child().(*gtk.Button)
	first.Emit("clicked")
	want := protocol.EncodeGUISemanticItemActivate(2, 1, picker.Generation, pickerID(51))
	if len(packets) != 1 || !bytes.Equal(packets[0], want) {
		t.Fatalf("wrong next-step activation: %x", packets)
	}
	picker.ListRevision++
	f.scene.chrome[generated.OPGuiPicker] = protocol.ChromePayload{Picker: picker}
	first.Emit("clicked")
	if len(packets) != 1 {
		t.Fatal("retired next-step row activated a newer offer")
	}
}

func TestPickerExtensionsDiscoveryHintsWrapAndFollowSelection(t *testing.T) {
	if !nativeGTKTest(t) {
		return
	}
	f := frontend{
		root:       gtk.NewOverlay(),
		modalLayer: gtk.NewFixed(),
		height:     540,
		send:       func([]byte) bool { return true },
	}
	picker := protocol.Picker{
		Visible: true, Generation: 7, ListRevision: 11, ListKeys: true,
		Title: "Extensions",
		Empty: &generated.EmptyList{Title: "No extensions installed.", Why: "Extensions add languages, tools and commands."},
		Hints: []generated.KeyHint{{Keys: "j k", Word: "move"}, {Keys: "↩", Word: "run"}, {Keys: "q", Word: "close"}},
		Items: []protocol.PickerItem{
			{ActivationID: 51, Label: "Browse documented extensions", Annotation: "↩"},
			{ActivationID: 97, Label: "Open your config", Annotation: "SPC f p"},
		},
	}
	f.scene.chrome = map[byte]protocol.ChromePayload{}
	var wideDetailHeight, widePanelHeight int
	for index, width := range []int{680, 240} {
		f.width = width
		f.root.Allocate(width, f.height, -1, nil)
		picker.Selected = uint16(index)
		f.scene.chrome[generated.OPGuiPicker] = protocol.ChromePayload{Picker: picker}
		f.showPicker(picker)
		ui := &f.chromeView
		if ui.pickerQuery.Visible() || !ui.pickerHints.Visible() || ui.pickerHints.Text() != "j k move · ↩ run · q close" {
			t.Fatal("list keys must show the authored hints instead of a query")
		}
		if !ui.pickerDetail.Visible() || ui.pickerDetail.Text() != picker.Empty.Title+"\n"+picker.Empty.Why {
			t.Fatal("the full empty-state reason must stay visible")
		}
		list, ok := ui.pickerRows.FirstChild().(*gtk.ListBox)
		if !ok || list.RowAtIndex(2) != nil || list.SelectedRow() == nil || list.SelectedRow().Index() != index {
			t.Fatalf("expected two recovery rows and selection %d", index)
		}
		for rowIndex, name := range []string{"Browse documented extensions · ↩", "Open your config · SPC f p"} {
			row := list.RowAtIndex(rowIndex)
			if row == nil || !nativeAccessibleLabelMatches(row, name) || !nativeAccessibleLabelMatches(row.Child().(*gtk.Button), name) {
				t.Fatalf("missing accessible recovery action %q", name)
			}
		}
		_, detailHeight, _, _ := ui.pickerDetail.Measure(gtk.OrientationVertical, width-2*chromeInset)
		_, panelHeight := ui.pickerPanel.SizeRequest()
		if index == 0 {
			wideDetailHeight, widePanelHeight = detailHeight, panelHeight
		} else if detailHeight <= wideDetailHeight || panelHeight-widePanelHeight != detailHeight-wideDetailHeight {
			t.Fatalf("compact reason must wrap and grow the card only by the extra text height: detail %d→%d, panel %d→%d", wideDetailHeight, detailHeight, widePanelHeight, panelHeight)
		}
	}
}

// The empty project switcher as start.project_switcher.empty sends it: both first actions stay in the native list at
// the wide and compact window sizes, the footer teaches esc, and a click activates the clicked row's identity.
func TestPickerNoProjectsKeepsBothActionsAndTeachesEsc(t *testing.T) {
	if !nativeGTKTest(t) {
		return
	}
	var packets [][]byte
	f := frontend{
		root:       gtk.NewOverlay(),
		modalLayer: gtk.NewFixed(),
		send:       func(packet []byte) bool { packets = append(packets, packet); return true },
	}
	picker := protocol.Picker{
		Visible: true, Generation: 4, ListRevision: 2, ListKeys: true,
		Title: "Switch project",
		Empty: &generated.EmptyList{Title: "No projects yet.", Why: "Minga remembers folders you open."},
		Hints: []generated.KeyHint{{Keys: "j k", Word: "move"}, {Keys: "↩", Word: "run"}, {Keys: "esc", Word: "close"}},
		Items: []protocol.PickerItem{
			{ActivationID: 21, Label: "Add a folder", Annotation: "SPC p a"},
			{ActivationID: 22, Label: "Open a file", Annotation: "SPC f f"},
		},
	}
	f.scene.chrome = map[byte]protocol.ChromePayload{
		generated.OPGuiFocusOwner: {FocusOwner: generated.GuiFocusOwnerFields{Surface: pickerFocusSurface, Generation: picker.Generation}},
	}
	for _, size := range [][2]int{{1200, 800}, {800, 540}, {480, 540}} {
		f.width, f.height = size[0], size[1]
		f.root.Allocate(f.width, f.height, -1, nil)
		f.scene.chrome[generated.OPGuiPicker] = protocol.ChromePayload{Picker: picker}
		f.showPicker(picker)
		ui := &f.chromeView
		if ui.pickerQuery.Visible() || !ui.pickerHints.Visible() || ui.pickerHints.Text() != "j k move · ↩ run · esc close" {
			t.Fatalf("%v: the list must teach its keys and esc instead of a query, got %q", size, ui.pickerHints.Text())
		}
		if !ui.pickerDetail.Visible() || ui.pickerDetail.Text() != "No projects yet.\nMinga remembers folders you open." {
			t.Fatalf("%v: the title and why line must stay visible", size)
		}
		list, ok := ui.pickerRows.FirstChild().(*gtk.ListBox)
		if !ok || list.RowAtIndex(2) != nil || list.SelectedRow() == nil || list.SelectedRow().Index() != 0 {
			t.Fatalf("%v: expected Add a folder selected first of exactly two rows", size)
		}
		for index, name := range []string{"Add a folder · SPC p a", "Open a file · SPC f f"} {
			row := list.RowAtIndex(index)
			if row == nil || !row.Visible() || !nativeAccessibleLabelMatches(row, name) || !nativeAccessibleLabelMatches(row.Child().(*gtk.Button), name) {
				t.Fatalf("%v: missing accessible action %q", size, name)
			}
		}
		packets = nil
		list.RowAtIndex(1).Child().(*gtk.Button).Emit("clicked")
		if want := protocol.EncodeGUISemanticItemActivate(2, 1, picker.Generation, pickerID(22)); len(packets) != 1 || !bytes.Equal(packets[0], want) {
			t.Fatalf("%v: a click on Open a file must activate its own identity, got %x", size, packets)
		}
	}
}

func TestModelineInspectorCommitsDocumentAndExactOffer(t *testing.T) {
	var f frontend
	commit := func(keyframe bool, payloads ...protocol.ChromePayload) scene {
		t.Helper()
		candidate := &frame.Candidate{Keyframe: keyframe}
		for _, payload := range payloads {
			candidate.Commands = append(candidate.Commands, protocol.Command{Kind: protocol.CommandChrome, Chrome: payload})
		}
		next, err := f.prepareScene(candidate)
		if err != nil {
			t.Fatal(err)
		}
		f.scene = next
		return next
	}
	doc := protocol.ChromePayload{Opcode: generated.OPGuiHoverPopup, Hover: protocol.HoverPopup{
		Visible: true, Focused: true, Lines: []protocol.RichLine{{Segments: []protocol.RichSegment{{Text: "Recover parser", LinkID: 9, Style: 14}}}},
	}}
	offer := protocol.ChromePayload{Opcode: generated.OPGuiHoverAction, HoverAction: protocol.HoverAction{Offer: 42}}
	next := commit(true, doc, offer)
	if got := next.chrome[generated.OPGuiHoverPopup].Hover; !got.Visible || got.Lines[0].Segments[0].LinkID != 9 || next.chrome[generated.OPGuiHoverAction].HoverAction.Offer != 42 {
		t.Fatal("committed inspector lost document or exact offer")
	}
	doc.Hover.ScrollOffset = 1
	doc.Hover.Lines = []protocol.RichLine{{Segments: []protocol.RichSegment{{Text: "Recover parser", LinkID: 9, Style: 15}}}}
	next = commit(false, doc)
	if got := next.chrome[generated.OPGuiHoverPopup].Hover; got.ScrollOffset != 1 || got.Lines[0].Segments[0].Style != 15 || next.chrome[generated.OPGuiHoverAction].HoverAction.Offer != 42 {
		t.Fatal("selection delta lost the retained offer")
	}
	next = commit(false, protocol.ChromePayload{Opcode: generated.OPGuiHoverPopup}, protocol.ChromePayload{Opcode: generated.OPGuiHoverAction})
	if next.chrome[generated.OPGuiHoverPopup].Hover.Visible || next.chrome[generated.OPGuiHoverAction].HoverAction.Offer != 0 {
		t.Fatal("dismissal retained an inspector or an offer")
	}
}

func TestPickerWindowKeepsLateSelectionVisibleWithGroupedHeaders(t *testing.T) {
	items := []protocol.PickerItem{
		{Group: "Other"},
		{Group: "Changed", Subgroup: "Task A"},
		{Group: "Changed", Subgroup: "Task A"},
		{Group: "Changed", Subgroup: "Task B"},
		{Group: "Changed", Subgroup: "Task B"},
		{Group: "Recent", Subgroup: "Task B"},
	}
	for _, tc := range []struct {
		name                     string
		selected, budget         int
		wantStart, wantEnd, rows int
		wantHeaders              bool
	}{
		{"selection scrolls past the first group", 4, 4, 3, 5, 4, true},
		{"shorter window repeats both headings", 4, 3, 4, 5, 3, true},
		{"single row keeps the selection instead of headings", 4, 1, 4, 5, 1, false},
		{"subgroup repeats under a different group", 5, 7, 3, 6, 7, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			start, end, rows, headers := pickerWindow(items, tc.selected, tc.budget)
			if start != tc.wantStart || end != tc.wantEnd || rows != tc.rows || headers != tc.wantHeaders {
				t.Fatalf("viewport [%d,%d) is %d slots with headers=%v; want [%d,%d), %d slots with headers=%v",
					start, end, rows, headers, tc.wantStart, tc.wantEnd, tc.rows, tc.wantHeaders)
			}
		})
	}
}

func TestCenteredModalUsesWholeNativeWindow(t *testing.T) {
	for _, tc := range []struct{ w, h, cardW, cardH, x, y int }{
		{1200, 754, 680, 300, 260, 227},
		{480, 574, 480, 300, 0, 137},
		{100, 100, 120, 120, 0, 0},
	} {
		x, y := centeredModalPosition(tc.w, tc.h, tc.cardW, tc.cardH)
		if x != tc.x || y != tc.y {
			t.Fatalf("center (%d,%d), want (%d,%d)", x, y, tc.x, tc.y)
		}
	}
}

func TestPickerBackdropDismissesExactGenerationWithoutGridPlacement(t *testing.T) {
	var packets [][]byte
	f := frontend{send: func(packet []byte) bool {
		packets = append(packets, packet)
		return true
	}}
	f.scene.chrome = map[byte]protocol.ChromePayload{
		// A native docked switcher may have no editor-grid backdrop.
		generated.OPGuiFocusOwner: {FocusOwner: generated.GuiFocusOwnerFields{
			Surface: pickerFocusSurface, Generation: 7, Responder: pickerQueryResponder,
		}},
	}
	for _, presentation := range []protocol.PickerPresentation{protocol.PickerPopup, protocol.PickerSwitcher} {
		f.scene.chrome[generated.OPGuiPicker] = protocol.ChromePayload{Picker: protocol.Picker{
			Visible: true, Generation: 7, Presentation: presentation,
		}}
		f.pressPickerBackdrop(7)
	}
	want := protocol.EncodeGUISemanticItemActivate(2, 3, 7, nil)
	if len(packets) != 2 || !bytes.Equal(packets[0], want) || !bytes.Equal(packets[1], want) {
		t.Fatalf("outside presses must reach the BEAM backdrop for each picker presentation, got %x", packets)
	}
	f.pressPickerBackdrop(0)
	f.pressPickerBackdrop(6)
	picker := f.scene.chrome[generated.OPGuiPicker]
	picker.Picker.Generation++
	f.scene.chrome[generated.OPGuiPicker] = picker
	f.pressPickerBackdrop(7)
	if len(packets) != 2 {
		t.Fatalf("stale or absent picker identity emitted a dismissal: %x", packets[2:])
	}
}

func TestPickerItemActivationUsesPaintedListRevision(t *testing.T) {
	var packets [][]byte
	f := frontend{send: func(packet []byte) bool {
		packets = append(packets, packet)
		return true
	}}
	f.scene.chrome = map[byte]protocol.ChromePayload{
		generated.OPGuiFocusOwner: {FocusOwner: generated.GuiFocusOwnerFields{
			Surface: pickerFocusSurface, Generation: 7,
		}},
		generated.OPGuiPicker: {Picker: protocol.Picker{
			Visible: true, Generation: 7, ListRevision: 3,
			Items: []protocol.PickerItem{{ActivationID: 97}, {ActivationID: 14}},
		}},
	}
	f.activatePickerItem(6, 3, 14)
	f.activatePickerItem(7, 2, 14)
	f.activatePickerItem(7, 3, 97)
	if want := protocol.EncodeGUISemanticItemActivate(2, 1, 7, pickerID(97)); len(packets) != 1 || !bytes.Equal(packets[0], want) {
		t.Fatalf("only the current offered row should activate: got %x", packets)
	}
}

func TestPickerPreviewFitsWithoutSacrificingSelectedResult(t *testing.T) {
	items := make([]protocol.PickerItem, 12)
	for i := range items {
		items[i] = protocol.PickerItem{Group: "Files", Subgroup: "Current project"}
	}
	picker := protocol.Picker{HasPreview: true, Items: items, Selected: 10}
	preview := protocol.PickerPreview{Visible: true, Lines: make([]protocol.PreviewLine, 8)}
	for _, tc := range []struct {
		name           string
		presentation   protocol.PickerPresentation
		width, fit     int
		results, lines int
		split          bool
	}{
		{"wide card", protocol.PickerPopup, 680, 6, 6, 6, true},
		{"narrow card", protocol.PickerPopup, 360, 6, 3, 3, false},
		{"one slot keeps the result", protocol.PickerPopup, 360, 1, 1, 0, false},
		{"switcher ignores preview", protocol.PickerSwitcher, 680, 6, 6, 0, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			picker.Presentation = tc.presentation
			results, lines, split := pickerPreviewFit(picker, preview, tc.width, tc.fit)
			if results != tc.results || lines != tc.lines || split != tc.split {
				t.Fatalf("result budget %d, preview rows %d, split=%v; want %d, %d, %v", results, lines, split, tc.results, tc.lines, tc.split)
			}
			start, end, rows, _ := pickerWindow(items, int(picker.Selected), results)
			if start > int(picker.Selected) || end <= int(picker.Selected) || rows > results {
				t.Fatalf("selected result %d not actionable in [%d,%d) / %d slots", picker.Selected, start, end, rows)
			}
		})
	}
}

func TestPickerPreviewPreservesSourceTextAndStyle(t *testing.T) {
	line := protocol.PreviewLine{Segments: []protocol.PreviewSegment{
		{Text: "  a < b && "},
		{Text: "x", FG: 0x12abcd, Bold: true},
	}}
	want := `<span font_family="monospace">  a &lt; b &amp;&amp; <span foreground="#12abcd"><b>x</b></span></span>`
	if got := pickerPreviewMarkup(line); got != want {
		t.Fatalf("preview text/style = %q; want %q", got, want)
	}
}

func TestSwitcherTemporarilyOccupiesTheNativeDrawerSlot(t *testing.T) {
	f := frontend{height: 700}
	f.scene.chrome = map[byte]protocol.ChromePayload{}
	f.scene.output = outputState{
		GuiOutputDrawerFields: generated.GuiOutputDrawerFields{Offer: 7, HeightPercent: 25},
		anchor:                12,
	}
	original := f.nativeFooterHeight()
	if original <= 0 {
		t.Fatal("open output did not reserve native space")
	}
	f.scene.chrome[generated.OPGuiPicker] = protocol.ChromePayload{
		Picker: protocol.Picker{Visible: true, Presentation: protocol.PickerSwitcher},
	}
	if got := f.nativeFooterHeight(); got != f.switcherHeight() || f.outputHeight() != 0 {
		t.Fatalf("switcher did not cover the output slot: %d", got)
	}
	delete(f.scene.chrome, generated.OPGuiPicker)
	if got := f.nativeFooterHeight(); got != original || f.scene.output.anchor != 12 {
		t.Fatalf("closing switcher did not restore output geometry and reading position: %d", got)
	}
}

func TestMinibufferKeepsSelectedSuggestionVisible(t *testing.T) {
	for _, tc := range []struct{ selected, fit, want int }{
		{0, 3, 0}, {2, 3, 0}, {3, 3, 1}, {9, 3, 7}, {9, 1, 9}, {65535, 3, 0},
	} {
		if got := minibufferStart(10, tc.selected, tc.fit); got != tc.want {
			t.Fatalf("selection %d, fit %d: visible start = %d, want %d", tc.selected, tc.fit, got, tc.want)
		}
	}
}

func TestPickerSwitcherNoMatchKeepsScopeAndSteps(t *testing.T) {
	if !nativeGTKTest(t) {
		return
	}
	root := "/home/me/code/ledger"
	why := "Searched 1,204 files in this project. Ignored files were skipped.\nRoot: " + root
	names := []string{
		"Create lib/ledger/search/chrome_stat_test · new file",
		"Search the project for chrome_stat_test · SPC s p",
		"Search ignored files too · rescan",
	}
	for _, size := range [][2]int{{1200, 800}, {800, 540}} {
		var packets [][]byte
		f := frontend{
			root:       gtk.NewOverlay(),
			modalLayer: gtk.NewFixed(),
			width:      size[0],
			height:     size[1],
			backdrop:   gtk.NewDrawingArea(),
			send:       func(packet []byte) bool { packets = append(packets, packet); return true },
		}
		// The docked drawer is placed from the editor's drawing area.
		f.root.SetChild(f.backdrop)
		f.root.Allocate(f.width, f.height, -1, nil)
		picker := protocol.Picker{
			Visible: true, Generation: 3, ListRevision: 5, Selected: 0,
			Presentation: protocol.PickerSwitcher,
			Title:        "Find file", Query: "chrome_stat_test",
			Empty: &generated.EmptyList{Title: "Nothing matches “chrome_stat_test”.", Why: why},
			Items: []protocol.PickerItem{
				{ActivationID: 21, Label: "Create lib/ledger/search/chrome_stat_test", Annotation: "new file"},
				{ActivationID: 22, Label: "Search the project for chrome_stat_test", Annotation: "SPC s p"},
				{ActivationID: 23, Label: "Search ignored files too", Annotation: "rescan"},
			},
		}
		f.scene.chrome = map[byte]protocol.ChromePayload{
			generated.OPGuiPicker:     {Picker: picker},
			generated.OPGuiFocusOwner: {FocusOwner: generated.GuiFocusOwnerFields{Surface: pickerFocusSurface, Generation: picker.Generation}},
		}
		f.showPicker(picker)
		if detail := f.chromeView.pickerDetail; !detail.IsVisible() || detail.Text() != picker.Empty.Title+"\n"+why {
			t.Fatalf("%v: the drawer must show what was searched and its root, got %q", size, detail.Text())
		}
		list, ok := f.chromeView.pickerRows.FirstChild().(*gtk.ListBox)
		if !ok {
			t.Fatalf("%v: next steps are not a native list", size)
		}
		for index, name := range names {
			row := list.RowAtIndex(index)
			if row == nil || !nativeAccessibleLabelMatches(row, name) {
				t.Fatalf("%v: row %d is missing or lost its accessible name %q", size, index, name)
			}
		}
		if list.RowAtIndex(len(names)) != nil || list.SelectedRow() == nil || list.SelectedRow().Index() != 0 {
			t.Fatalf("%v: Create must be the selected first step of exactly three", size)
		}
		packets = nil
		list.RowAtIndex(2).Child().(*gtk.Button).Emit("clicked")
		want := protocol.EncodeGUISemanticItemActivate(2, 1, picker.Generation, pickerID(23))
		if len(packets) != 1 || !bytes.Equal(packets[0], want) {
			t.Fatalf("%v: clicking the rescan row must activate its own identity: %x", size, packets)
		}
	}
}
