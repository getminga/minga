package ui

import (
	"bytes"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
	renderframe "github.com/getminga/minga/go/internal/frame"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

const reviewTestGeneration = 99

func reviewField(role generated.TaskReviewFieldRole, text string, action byte) generated.TaskReviewField {
	return generated.TaskReviewField{Role: role, Text: text, Action: action}
}

func reviewNode(id, parent string, line uint32, kind generated.TaskReviewNodeKind, flags byte, fields ...generated.TaskReviewField) generated.TaskReviewNode {
	var start uint32
	for i := range fields {
		fields[i].FirstByte = start
		start += uint32(len(fields[i].Text))
		fields[i].LastByte = start
	}
	return generated.TaskReviewNode{ID: id, ParentID: parent, Line: line, Kind: kind, Flags: flags, Fields: fields}
}

func reviewTestChrome(window uint16, offer uint64, selected uint32, replace bool, nodes ...generated.TaskReviewNode) protocol.Command {
	wire := generated.GuiTaskReviewFields{WindowID: window, Generation: reviewTestGeneration, Offer: offer, SelectedLine: selected, Nodes: nodes}
	if replace {
		wire.ReplaceNodes = 1
	}
	return protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{Opcode: generated.OPGuiTaskReview, TaskReview: wire}}
}

func reviewTestToolbar() []generated.TaskReviewNode {
	return []generated.TaskReviewNode{
		reviewNode("header", "", 0xfffffff0, generated.TaskReviewNodeKindHeader, 0,
			reviewField(generated.TaskReviewFieldRoleTitle, "*minga-review* Review", 0)),
		reviewNode("actions", "", 0xfffffff1, generated.TaskReviewNodeKindActions, 0,
			reviewField(generated.TaskReviewFieldRoleKeepKey, "y", protocol.TaskReviewSelectedCommand), reviewField(generated.TaskReviewFieldRolePrimaryAction, " Keep", protocol.TaskReviewSelectedCommand),
			reviewField(generated.TaskReviewFieldRolePlain, " ", 0),
			reviewField(generated.TaskReviewFieldRoleKey, "q", protocol.TaskReviewCommand), reviewField(generated.TaskReviewFieldRoleAction, " Close", protocol.TaskReviewCommand)),
	}
}

func reviewTreeFixture(t *testing.T, out chan []byte) (Model, protocol.Command) {
	return reviewTreeFixtureSized(t, out, 80, 24, 39, 8)
}

func reviewTreeFixtureSized(t *testing.T, out chan []byte, cols, height, reviewCols, reviewRows uint16) (Model, protocol.Command) {
	t.Helper()
	nodes := []generated.TaskReviewNode{
		reviewNode("task", "", 0, generated.TaskReviewNodeKindTask, 0, reviewField(generated.TaskReviewFieldRoleTitle, "Fix plan limits", 0)),
		reviewNode("pending", "", 1, generated.TaskReviewNodeKindSection, 0, reviewField(generated.TaskReviewFieldRoleSection, "Unreviewed · 2", 0)),
		reviewNode("file-a", "pending", 2, generated.TaskReviewNodeKindFile, 1,
			reviewField(generated.TaskReviewFieldRoleConnector, "├─ ", protocol.TaskReviewDisclose), reviewField(generated.TaskReviewFieldRoleFile, "some/very/long/folder/feature/limits.ex", protocol.TaskReviewSelect), reviewField(generated.TaskReviewFieldRolePlain, " ", 0), reviewField(generated.TaskReviewFieldRoleMeta, "1", 0)),
		reviewNode("change-a", "file-a", 3, generated.TaskReviewNodeKindChange, 0,
			reviewField(generated.TaskReviewFieldRoleConnector, "│ └─ ", protocol.TaskReviewSelect), reviewField(generated.TaskReviewFieldRoleCurrent, "@@ 4 replace", protocol.TaskReviewSelect)),
		reviewNode("diff-a", "change-a", 4, generated.TaskReviewNodeKindDiff, 0,
			reviewField(generated.TaskReviewFieldRoleRemoved, "- ", 0), reviewField(generated.TaskReviewFieldRoleDiffCode, "old limit", 0)),
		reviewNode("file-b", "pending", 5, generated.TaskReviewNodeKindFile, 3,
			reviewField(generated.TaskReviewFieldRoleConnector, "└─ ", protocol.TaskReviewDisclose), reviewField(generated.TaskReviewFieldRoleFile, "lib/new.ex", protocol.TaskReviewSelect), reviewField(generated.TaskReviewFieldRoleAddition, "new · 1", 0)),
		reviewNode("change-b", "file-b", 6, generated.TaskReviewNodeKindChange, 0, reviewField(generated.TaskReviewFieldRoleHunk, "hidden change", protocol.TaskReviewSelect)),
	}
	rows := make([]protocol.WindowRow, 0, len(nodes))
	for _, node := range nodes {
		var text strings.Builder
		for _, field := range node.Fields {
			text.WriteString(field.Text)
		}
		rows = append(rows, protocol.WindowRow{ID: uint64(node.Line + 1), BufferLine: node.Line, ContentHash: node.Line + 10, SourceLines: 1, Kind: protocol.WindowRowNormal, Text: text.String()})
		if node.ID == "file-b" {
			row := &rows[len(rows)-1]
			row.Kind = protocol.WindowRowFoldStart
			row.Spans = foldTail(uint16(displayWidth(row.Text)), "")
			row.Text += " ⋯ "
		}
	}
	window := rankWindow(rows, 0, 0)
	window.CursorVisible, window.CursorRow, window.CursorCol = true, 3, uint16(displayWidth("│ └─ "))
	window.Rows[3].Spans = []protocol.Span{{StartCol: window.CursorCol, EndCol: window.CursorCol + 2, FG: 0xffffff, BG: 0x223344}}
	window.Geometry.TotalRect = protocol.Rect{Width: reviewCols, Height: reviewRows}
	window.Geometry.ContentRect = protocol.Rect{Row: 1, Col: 1, Width: reviewCols - 2, Height: reviewRows - 2}
	window.Geometry.TextRect = window.Geometry.ContentRect
	window.Geometry.ViewportCols, window.Geometry.ViewportRows = reviewCols-2, reviewRows-2
	window.ReviewFrame = generated.PaneReviewFrame{Flags: 3}
	window.AccessibilityGeneration = 57
	window.HiddenRowsSet = true
	window.HiddenRows = []protocol.HiddenRowRange{{StartRow: 6, RowCount: 1}}
	nodes = append(nodes, reviewTestToolbar()...)
	chrome := reviewTestChrome(window.ID, 100, 3, true, nodes...)
	chrome.Chrome.TaskReview.ClosedGroups = []generated.TaskReviewFold{{Line: 5}}
	owner := focusOwnerCommand(0, 0)
	owner.Chrome.FocusOwner.WindowID = uint32(window.ID)
	source := splitLabelWindow(2, reviewCols+1, cols-reviewCols-1, 0, "other", "source original", 2001, 11, 0)
	if height < 24 {
		source.Window.Geometry.TotalRect.Height = height - 1
		source.Window.Geometry.ContentRect.Height = height - 2
		source.Window.Geometry.TextRect = source.Window.Geometry.ContentRect
		source.Window.Geometry.ViewportRows = height - 2
	}
	for line := 1; line <= 4; line++ {
		source.Window.Rows = append(source.Window.Rows, protocol.WindowRow{ID: uint64(2001 + line), BufferLine: uint32(line), SourceLines: 1, Text: "source untouched lower row"})
	}
	lease := protocol.Command{Kind: protocol.CommandTextPresentation, TextPresentation: protocol.TextPresentation{WindowID: 2, PresentationID: 42}}
	model := applyTo(t, New(cols, height, out), beginFrame(1, 0), testThemeCommand(), protocol.Command{Kind: protocol.CommandWindowContent, Window: window}, source, lease, owner, chrome, commitFrame(1))
	if model.lastFrameOutcome != renderframe.Applied {
		t.Fatalf("Review fixture rejected: %v", model.lastFrameOutcome)
	}
	return model, chrome
}

func findTaskReviewHit(t *testing.T, model Model, line uint32, field uint16) taskReviewHit {
	t.Helper()
	for _, hit := range model.taskReviewPaint.hits {
		if hit.line == line && hit.field == field {
			return hit
		}
	}
	t.Fatalf("missing presented Review field %d/%d", line, field)
	return taskReviewHit{}
}

func TestTaskReviewRendersOneTreeAndPinsLabeledActions(t *testing.T) {
	out := make(chan []byte, 64)
	model, _ := reviewTreeFixture(t, out)
	lines := strings.Split(renderedBody(model), "\n")
	if !strings.Contains(lines[0], "*minga-review* Review") || !strings.Contains(lines[7], "y Keep q Close") {
		t.Fatalf("stationary border missing:\n%s", strings.Join(lines[:8], "\n"))
	}
	body := strings.Join(lines[1:7], "\n")
	for _, want := range []string{"Fix plan limits", "Unreviewed · 2", "▾", "limits.ex", "›", "current", "- old limit", "▸", "new · 1", "source original"} {
		if !strings.Contains(body, want) {
			t.Fatalf("missing %q:\n%s", want, body)
		}
	}
	for _, unwanted := range []string{"hidden change", "y Keep", "some/very/long/folder/feature/limits.ex"} {
		if strings.Contains(body, unwanted) {
			t.Fatalf("duplicate, unfolded or unelided %q:\n%s", unwanted, body)
		}
	}
	if !strings.Contains(lines[3], "limits.ex") || !strings.Contains(lines[6], "new · 1") {
		t.Fatalf("path/count split across rows: %q / %q", lines[3], lines[6])
	}
	// The original source span covers the first hunk glyph, not the
	// additional current-change marker in front of it.
	hunk := findTaskReviewHit(t, model, 3, 1)
	canvas := lipgloss.NewCanvas(80, 24).Compose(lipgloss.NewLayer(model.View().Content))
	cell := canvas.CellAt(hunk.box.X, hunk.box.Y)
	if cell == nil || cell.Style.Bg == nil {
		t.Fatal("search span disappeared from the mapped hunk field")
	}
	r, g, b, _ := cell.Style.Bg.RGBA()
	if r>>8 != 0x22 || g>>8 != 0x33 || b>>8 != 0x44 {
		t.Fatalf("search highlight displaced by tree marker: %x/%x/%x", r, g, b)
	}
	want := protocol.EncodeTaskReviewFit(rankWindowID, reviewTestGeneration, 37, 6)
	found := false
	for _, packet := range drainOutboundPackets(out) {
		if bytes.Equal(want, packet) {
			found = true
		}
	}
	if !found {
		t.Fatalf("missing measured fit %x", want)
	}
}

func TestTaskReviewPublishedOfferAndScrolledPointerAreExact(t *testing.T) {
	out := make(chan []byte, 64)
	model, chrome := reviewTreeFixture(t, out)
	oldView := model.View()
	oldKeys := model.taskReviewKeys.current
	if oldKeys == nil {
		t.Fatal("focused Review has no presented key binding")
	}
	oldHit := findTaskReviewHit(t, model, 3, 1)
	if oldView.Cursor == nil || oldView.Cursor.X != oldHit.box.X || oldView.Cursor.Y != oldHit.box.Y {
		t.Fatalf("cursor lost its mapped field after the tree marker: %+v / %+v", oldView.Cursor, oldHit)
	}
	sourceBefore, sourceOK := model.editorTextTargetAt(43, 1, 0)
	if !sourceOK || sourceBefore.windowID != 2 || sourceBefore.presentationID != 42 {
		t.Fatalf("source pointer lost exact identity: %+v", sourceBefore)
	}
	chrome.Chrome.TaskReview.ReplaceNodes = 0
	chrome.Chrome.TaskReview.Nodes = nil
	chrome.Chrome.TaskReview.Offer = 101
	lease := protocol.Command{Kind: protocol.CommandTextPresentation, TextPresentation: protocol.TextPresentation{WindowID: 2, PresentationID: 42}}
	model = applyTo(t, model, beginFrame(2, 1), chrome, lease, commitFrame(2))
	freshView := model.View()
	freshKeys := model.taskReviewKeys.current
	if oldView.Content == freshView.Content {
		t.Fatal("offer-only update did not publish a new snapshot")
	}
	click := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: oldHit.box.X, Y: oldHit.box.Y})
	for _, shown := range []struct {
		view  tea.View
		offer uint64
	}{{oldView, 100}, {freshView, 101}} {
		shown.view.OnMouse(click)
		hit := model.presentedClick.take()
		if !hit.claimed || !bytes.Equal(hit.packet, protocol.EncodeTaskReviewField(rankWindowID, reviewTestGeneration, shown.offer, 3, 1)) {
			t.Fatalf("stale pointer was retargeted: %+v", hit)
		}
	}
	drainOutboundPackets(out)
	for _, key := range []struct {
		binding *taskReviewKeyBinding
		offer   uint64
	}{{oldKeys, 100}, {freshKeys, 101}} {
		model.Update(key.binding.capture(tea.KeyPressMsg(tea.Key{Code: 'y', Text: "y"})))
		packets := drainOutboundPackets(out)
		if len(packets) != 1 || !bytes.Equal(packets[0], protocol.EncodeTaskReviewDecision(rankWindowID, reviewTestGeneration, key.offer, protocol.TaskReviewKeep)) {
			t.Fatalf("decision was retargeted: %x", packets)
		}
	}
	updated, _ := model.Update(tea.MouseWheelMsg(tea.Mouse{Button: tea.MouseWheelDown, X: 2, Y: 3}))
	model = updated.(Model)
	sourceAfter, sourceOK := model.editorTextTargetAt(43, 1, 0)
	if !sourceOK || sourceAfter != sourceBefore || !strings.Contains(renderedBody(model), "source original") || !strings.Contains(strings.Split(renderedBody(model), "\n")[5], "source untouched lower row") {
		t.Fatalf("local Review scroll shifted or covered the source: %+v / %+v", sourceBefore, sourceAfter)
	}
	movedCursor := model.View().Cursor
	if moved := findTaskReviewHit(t, model, 3, 1); movedCursor == nil || movedCursor.X != moved.box.X || movedCursor.Y != moved.box.Y {
		t.Fatalf("local scroll moved the cursor off its semantic field: %+v / %+v", movedCursor, moved)
	}
	// The ordinary row-store rank moves the next visible file into the pane.
	// Pointer geometry must follow the local scroll before the BEAM echo.
	file := findTaskReviewHit(t, model, 5, 0)
	if file.box.Y >= 6 {
		t.Fatalf("local scroll did not move the folded file: %+v", file)
	}
	model.View().OnMouse(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: file.box.X, Y: file.box.Y}))
	hit := model.presentedClick.take()
	if !hit.claimed || !bytes.Equal(hit.packet, protocol.EncodeTaskReviewField(rankWindowID, reviewTestGeneration, 101, 5, 0)) {
		t.Fatalf("local scroll mapped wrong disclosure: %+v", hit)
	}
}

func TestTaskReviewRejectedFrameCannotReplacePresentedNodes(t *testing.T) {
	model, chrome := reviewTreeFixture(t, nil)
	patch := reviewNode("task", "", 0, generated.TaskReviewNodeKindTask, 0, reviewField(generated.TaskReviewFieldRoleTitle, "new title", 0))
	chrome.Chrome.TaskReview.ReplaceNodes = 0
	chrome.Chrome.TaskReview.Nodes = []generated.TaskReviewNode{patch}
	chrome.Chrome.TaskReview.Offer = 111
	staged := applyTo(t, model, beginFrame(2, 1), chrome)
	if strings.Contains(renderedBody(staged), "new title") {
		t.Fatal("staged Review painted before commit")
	}
	rejected := applyTo(t, staged, commitFrame(3))
	if strings.Contains(renderedBody(rejected), "new title") || rejected.taskReviews[rankWindowID].Target.Offer != 100 {
		t.Fatal("rejected Review replaced a committed document")
	}
	// A valid update changes only one node, retaining unrelated file fields.
	model = applyTo(t, rejected, beginFrame(2, 1), chrome, commitFrame(2))
	if !strings.Contains(renderedBody(model), "new title") || !strings.Contains(renderedBody(model), "limits.ex") {
		t.Fatal("resident patch lost unchanged nodes")
	}
}

func TestTaskReviewBulkOfferDoesNotRequireSelectedChange(t *testing.T) {
	out := make(chan []byte, 64)
	model, chrome := reviewTreeFixture(t, out)
	actions := reviewNode("actions", "", 0xfffffff1, generated.TaskReviewNodeKindActions, 0,
		reviewField(generated.TaskReviewFieldRoleKeepKey, "y", protocol.TaskReviewSelectedCommand), reviewField(generated.TaskReviewFieldRolePrimaryAction, " Keep", protocol.TaskReviewSelectedCommand),
		reviewField(generated.TaskReviewFieldRolePlain, " ", 0),
		reviewField(generated.TaskReviewFieldRoleRejectKey, "n", protocol.TaskReviewSelectedCommand), reviewField(generated.TaskReviewFieldRolePrimaryAction, " Reject", protocol.TaskReviewSelectedCommand),
		reviewField(generated.TaskReviewFieldRolePlain, " ", 0),
		reviewField(generated.TaskReviewFieldRoleKey, "Y", protocol.TaskReviewCommand), reviewField(generated.TaskReviewFieldRoleAction, " Keep all", protocol.TaskReviewCommand),
		reviewField(generated.TaskReviewFieldRolePlain, " ", 0),
		reviewField(generated.TaskReviewFieldRoleKey, "q", protocol.TaskReviewCommand), reviewField(generated.TaskReviewFieldRoleAction, " Close", protocol.TaskReviewCommand))
	chrome.Chrome.TaskReview.ReplaceNodes = 0
	chrome.Chrome.TaskReview.Nodes = []generated.TaskReviewNode{actions}
	chrome.Chrome.TaskReview.SelectedLine = protocol.TaskReviewNoSelection
	chrome.Chrome.TaskReview.Offer = 108
	model = applyTo(t, model, beginFrame(2, 1), chrome, commitFrame(2))
	view := model.View()
	bind := model.taskReviewKeys.current
	if bind == nil || !bind.bulk || bind.single {
		t.Fatal("bulk selection and single-change decision offers were conflated")
	}
	drainOutboundPackets(out)
	model.Update(bind.capture(tea.KeyPressMsg(tea.Key{Code: 'y', Text: "y"})))
	if got := drainOutboundPackets(out); len(got) != 0 {
		t.Fatalf("disabled single-change key acted: %x", got)
	}
	model.Update(bind.capture(tea.KeyPressMsg(tea.Key{Code: 'Y', Text: "Y"})))
	if got := drainOutboundPackets(out); len(got) != 1 || !bytes.Equal(got[0], protocol.EncodeTaskReviewDecision(rankWindowID, reviewTestGeneration, 108, protocol.TaskReviewKeepAll)) {
		t.Fatalf("bulk key did not echo the presented set: %x", got)
	}
	keep := findTaskReviewHit(t, model, actions.Line, 0)
	view.OnMouse(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: keep.box.X, Y: keep.box.Y}))
	if hit := model.presentedClick.take(); !hit.claimed || hit.packet != nil {
		t.Fatalf("disabled single-change field performed an action: %+v", hit)
	}
	bulk := findTaskReviewHit(t, model, actions.Line, 6)
	view.OnMouse(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: bulk.box.X, Y: bulk.box.Y}))
	if hit := model.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, protocol.EncodeTaskReviewField(rankWindowID, reviewTestGeneration, 108, actions.Line, 6)) {
		t.Fatalf("bulk click lost the set offer: %+v", hit)
	}
	owner := focusOwnerCommand(0, 0)
	owner.Chrome.FocusOwner.WindowID = 2
	model = applyTo(t, model, beginFrame(3, 2), owner, commitFrame(3))
	if model.View().InputBinding != nil {
		t.Fatal("Review intercepted ordinary source Vim input")
	}
}

func reviewFullToolbar(diff string) []generated.TaskReviewNode {
	return []generated.TaskReviewNode{
		reviewNode("actions", "", 0xfffffff1, generated.TaskReviewNodeKindActions, 0,
			reviewField(generated.TaskReviewFieldRoleKeepKey, "y", protocol.TaskReviewSelectedCommand), reviewField(generated.TaskReviewFieldRolePrimaryAction, " Keep", protocol.TaskReviewSelectedCommand),
			reviewField(generated.TaskReviewFieldRolePlain, " ", 0),
			reviewField(generated.TaskReviewFieldRoleRejectKey, "n", protocol.TaskReviewSelectedCommand), reviewField(generated.TaskReviewFieldRolePrimaryAction, " Reject", protocol.TaskReviewSelectedCommand),
			reviewField(generated.TaskReviewFieldRolePlain, " ", 0),
			reviewField(generated.TaskReviewFieldRoleKey, "=", protocol.TaskReviewSelectedCommand), reviewField(generated.TaskReviewFieldRoleAction, " "+diff, protocol.TaskReviewSelectedCommand),
			reviewField(generated.TaskReviewFieldRolePlain, " ", 0),
			reviewField(generated.TaskReviewFieldRoleKey, "Y", protocol.TaskReviewCommand), reviewField(generated.TaskReviewFieldRoleAction, " Keep all", protocol.TaskReviewCommand),
			reviewField(generated.TaskReviewFieldRolePlain, " ", 0),
			reviewField(generated.TaskReviewFieldRoleKey, "]h", protocol.TaskReviewCommand), reviewField(generated.TaskReviewFieldRoleAction, " Next", protocol.TaskReviewCommand),
			reviewField(generated.TaskReviewFieldRolePlain, " ", 0),
			reviewField(generated.TaskReviewFieldRoleKey, "↩", protocol.TaskReviewSelectedCommand), reviewField(generated.TaskReviewFieldRoleAction, " Go to", protocol.TaskReviewSelectedCommand),
			reviewField(generated.TaskReviewFieldRolePlain, " ", 0),
			reviewField(generated.TaskReviewFieldRoleKey, "q", protocol.TaskReviewCommand), reviewField(generated.TaskReviewFieldRoleAction, " Close", protocol.TaskReviewCommand)),
		reviewNode("secondary", "", 0xfffffff2, generated.TaskReviewNodeKindActions, 0,
			reviewField(generated.TaskReviewFieldRoleKey, "[h", protocol.TaskReviewCommand), reviewField(generated.TaskReviewFieldRoleAction, " Prev", protocol.TaskReviewCommand),
			reviewField(generated.TaskReviewFieldRolePlain, " ", 0),
			reviewField(generated.TaskReviewFieldRoleKey, "Tab", protocol.TaskReviewCommand), reviewField(generated.TaskReviewFieldRoleAction, " Talk", protocol.TaskReviewCommand),
			reviewField(generated.TaskReviewFieldRolePlain, " ", 0),
			reviewField(generated.TaskReviewFieldRoleKey, ":Minga review", protocol.TaskReviewCommand), reviewField(generated.TaskReviewFieldRoleAction, " Quickfix", protocol.TaskReviewCommand)),
	}
}

func reviewKey(t *testing.T, model Model, key tea.Key) Model {
	t.Helper()
	model.View()
	binding := model.taskReviewKeys.current
	if binding == nil {
		t.Fatal("missing Review keyboard binding")
	}
	updated, _ := model.Update(binding.capture(tea.KeyPressMsg(key)))
	return updated.(Model)
}

func TestTaskReviewCompactFooterKeepsDecisionAndDiffLabels(t *testing.T) {
	for _, size := range []struct{ cols, rows, reviewCols uint16 }{{150, 38, 52}, {80, 24, 39}, {60, 24, 29}, {48, 24, 23}} {
		for _, diff := range []string{"Diff", "Hide diff"} {
			model, chrome := reviewTreeFixtureSized(t, nil, size.cols, size.rows, size.reviewCols, size.rows-1)
			chrome.Chrome.TaskReview.ReplaceNodes = 0
			chrome.Chrome.TaskReview.Nodes = reviewFullToolbar(diff)
			model = applyTo(t, model, beginFrame(2, 1), chrome, commitFrame(2))
			footer := strings.Split(renderedBody(model), "\n")[size.rows-2]
			if !strings.Contains(footer, "?") || !strings.Contains(footer, "y Keep n Reject") {
				t.Fatalf("%dx%d lost compact disclosure or decisions: %q", size.cols, size.rows, footer)
			}
			if size.cols >= 80 && (!strings.Contains(footer, "= "+diff) || !strings.Contains(footer, "q")) {
				t.Fatalf("%dx%d compact Review lost labeled decisions or close: %q", size.cols, size.rows, footer)
			}
			model = reviewKey(t, model, tea.Key{Code: '?', Text: "?"})
			view := model.View()
			plain := ansi.Strip(view.Content)
			for _, label := range []string{"y Keep", "n Reject", "= " + diff, "Y Keep all", "]h Next", "↩ Go to", "q Close", "[h Prev", "Tab Talk", ":Minga review", "Quickfix", "? Back"} {
				if !strings.Contains(plain, label) {
					t.Fatalf("%dx%d missing full action %q:\n%s", size.cols, size.rows, label, plain)
				}
			}
			layer := model.taskReviewPaint.moreLayer
			if layer.GetX()+layer.Width() > int(size.reviewCols) {
				t.Fatalf("%dx%d disclosure overlaps source", size.cols, size.rows)
			}
			for _, hit := range model.taskReviewPaint.moreHits {
				view.OnMouse(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: hit.box.X + hit.box.Width - 1, Y: hit.box.Y}))
				click := model.presentedClick.take()
				want := protocol.EncodeTaskReviewField(rankWindowID, reviewTestGeneration, 100, hit.line, hit.field)
				if !click.claimed || !bytes.Equal(click.packet, want) {
					t.Fatalf("visible field %d/%d sent %x, want %x", hit.line, hit.field, click.packet, want)
				}
			}
			model = reviewKey(t, model, tea.Key{Code: tea.KeyEsc})
			if model.taskReviewPaint.moreLayer != nil || model.taskReviews[rankWindowID].Selected != 3 {
				t.Fatal("disclosure changed the selected change or failed to dismiss")
			}
		}
	}
}

func TestTaskReviewDisclosurePagesFitShortestAndNarrowestPanes(t *testing.T) {
	for _, size := range []struct{ cols, rows, reviewCols uint16 }{{80, 10, 39}, {24, 7, 11}, {12, 7, 5}, {12, 4, 5}} {
		out := make(chan []byte, 128)
		model, chrome := reviewTreeFixtureSized(t, out, size.cols, size.rows, size.reviewCols, size.rows-1)
		toolbar := reviewFullToolbar("Hide diff")
		chrome.Chrome.TaskReview.ReplaceNodes = 0
		chrome.Chrome.TaskReview.Nodes = toolbar
		model = applyTo(t, model, beginFrame(2, 1), chrome, commitFrame(2))
		drainOutboundPackets(out)
		model = reviewKey(t, model, tea.Key{Code: '?', Text: "?"})
		seen := map[[2]uint32]bool{}
		for page := 0; ; page++ {
			paint := model.taskReviewPaint
			view := model.View()
			layer := paint.moreLayer
			if layer == nil || paint.morePages < 2 || paint.morePage != page {
				t.Fatalf("%+v page %d not presented", size, page)
			}
			box := paint.more.box
			if layer.GetX() < box.X || layer.GetY() < box.Y ||
				layer.GetX()+layer.Width() > box.X+box.Width ||
				layer.GetY()+layer.Height() > box.Y+box.Height-1 ||
				layer.GetY()+layer.Height() > model.layout.body.Y+model.layout.body.Height {
				t.Fatalf("%+v page %d escaped pane/body: (%d,%d) %dx%d", size, page, layer.GetX(), layer.GetY(), layer.Width(), layer.Height())
			}
			visibleSelection := reviewSelectionVisible(paint, paint.more.target, paint.more.selected, nil)
			for _, hit := range paint.moreHits {
				seen[[2]uint32{hit.line, uint32(hit.field)}] = true
				if !model.layout.body.Contains(hit.box.X+hit.box.Width-1, hit.box.Y) ||
					hit.box.X+hit.box.Width > layer.GetX()+layer.Width() {
					t.Fatalf("%+v invisible hit %+v", size, hit)
				}
				click := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: hit.box.X, Y: hit.box.Y})
				view.OnMouse(click)
				claim := model.presentedClick.take()
				var want []byte
				if hit.action != protocol.TaskReviewSelectedCommand || visibleSelection {
					want = protocol.EncodeTaskReviewField(rankWindowID, reviewTestGeneration, 100, hit.line, hit.field)
				}
				if !claim.claimed || !bytes.Equal(claim.packet, want) {
					t.Fatalf("%+v page %d hit %+v sent %x want %x", size, page, hit, claim.packet, want)
				}
			}
			if page+1 == paint.morePages {
				break
			}
			click := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: paint.nextBox.X, Y: paint.nextBox.Y})
			if page%2 == 0 {
				model = reviewKey(t, model, tea.Key{Code: '>', Text: ">"})
				// A press from the page just replaced cannot skip another page.
				view.OnMouse(click)
			} else {
				view.OnMouse(click)
			}
			updated, _ := model.Update(click)
			model = updated.(Model)
			if len(drainOutboundPackets(out)) != 0 || model.taskReviews[rankWindowID].Selected != 3 {
				t.Fatal("paging dispatched a BEAM action")
			}
		}
		for _, node := range toolbar {
			for i, field := range node.Fields {
				if field.Action != 0 && !seen[[2]uint32{node.Line, uint32(i)}] {
					t.Fatalf("%+v missing offered field %d/%d", size, node.Line, i)
				}
			}
		}
		back := model.taskReviewPaint.backBox
		click := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: back.X, Y: back.Y})
		model.View().OnMouse(click)
		updated, _ := model.Update(click)
		model = updated.(Model)
		if model.taskReviewPaint.moreLayer != nil || len(drainOutboundPackets(out)) != 0 {
			t.Fatal("Back did not dismiss locally")
		}
	}
}

func TestTaskReviewDiffKeyUsesKeyboardOfferNotPointerField(t *testing.T) {
	out := make(chan []byte, 128)
	model, chrome := reviewTreeFixtureSized(t, out, 80, 24, 39, 23)
	chrome.Chrome.TaskReview.ReplaceNodes = 0
	for i, label := range []string{"Diff", "Hide diff"} {
		offer := uint64(100 + i)
		chrome.Chrome.TaskReview.Offer = offer
		chrome.Chrome.TaskReview.Nodes = reviewFullToolbar(label)
		model = applyTo(t, model, beginFrame(uint32(i+2), uint32(i+1)), chrome, commitFrame(uint32(i+2)))
		drainOutboundPackets(out)
		model = reviewKey(t, model, tea.Key{Code: '=', Text: "="})
		if got := drainOutboundPackets(out); len(got) != 1 || !bytes.Equal(got[0], protocol.EncodeTaskReviewDecision(rankWindowID, reviewTestGeneration, offer, protocol.TaskReviewDiff)) {
			t.Fatalf("Diff key used wrong route or offer: %x", got)
		}
	}
}

func TestTaskReviewWideFooterShowsAllActionsWithoutDisclosure(t *testing.T) {
	model, chrome := reviewTreeFixtureSized(t, nil, 150, 38, 110, 37)
	chrome.Chrome.TaskReview.ReplaceNodes = 0
	chrome.Chrome.TaskReview.Nodes = reviewFullToolbar("Diff")
	model = applyTo(t, model, beginFrame(2, 1), chrome, commitFrame(2))
	footer := strings.Split(renderedBody(model), "\n")[36]
	for _, label := range []string{"y Keep", "n Reject", "= Diff", "Y Keep all", "]h Next", "↩ Go to", "q Close", "[h Prev", "Tab Talk", ":Minga review Quickfix"} {
		if !strings.Contains(footer, label) {
			t.Fatalf("wide footer lost %q: %q", label, footer)
		}
	}
	if model.taskReviewPaint.more.target.Window != 0 {
		t.Fatal("wide footer added an unnecessary disclosure")
	}
}

func TestTaskReviewDisclosureInputUsesExactOffer(t *testing.T) {
	out := make(chan []byte, 128)
	model, chrome := reviewTreeFixtureSized(t, out, 80, 24, 39, 23)
	chrome.Chrome.TaskReview.ReplaceNodes = 0
	chrome.Chrome.TaskReview.Nodes = reviewFullToolbar("Diff")
	model = applyTo(t, model, beginFrame(2, 1), chrome, commitFrame(2))
	drainOutboundPackets(out)
	box := model.taskReviewPaint.moreBox
	moreClick := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: box.X, Y: box.Y})
	model.View().OnMouse(moreClick)
	updated, _ := model.Update(moreClick)
	model = updated.(Model)
	if model.taskReviewPaint.moreLayer == nil || len(drainOutboundPackets(out)) != 0 {
		t.Fatal("pointer disclosure changed BEAM state")
	}
	oldView := model.View()
	oldKeys := model.taskReviewKeys.current
	goTo := model.taskReviewPaint.jump
	model = reviewKey(t, model, tea.Key{Code: tea.KeyEnter})
	if packets := drainOutboundPackets(out); len(packets) != 1 || !bytes.Equal(packets[0], protocol.EncodeTaskReviewField(rankWindowID, reviewTestGeneration, 100, goTo.line, goTo.field)) {
		t.Fatalf("Go to key did not name the displayed change: %x", packets)
	}
	var secondaryHit taskReviewHit
	for _, hit := range model.taskReviewPaint.moreHits {
		if hit.line == 0xfffffff2 {
			secondaryHit = hit
			break
		}
	}
	click := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: secondaryHit.box.X, Y: secondaryHit.box.Y})
	model.View().OnMouse(click)
	updated, _ = model.Update(click)
	model = updated.(Model)
	if packets := drainOutboundPackets(out); len(packets) != 1 || !bytes.Equal(packets[0], protocol.EncodeTaskReviewField(rankWindowID, reviewTestGeneration, 100, secondaryHit.line, secondaryHit.field)) {
		t.Fatalf("secondary pointer action lost exact field: %x", packets)
	}
	chrome.Chrome.TaskReview.Offer = 101
	chrome.Chrome.TaskReview.SelectedLine = 6
	chrome.Chrome.TaskReview.Nodes = nil
	model = applyTo(t, model, beginFrame(3, 2), chrome, commitFrame(3))
	drainOutboundPackets(out)
	oldView.OnMouse(click)
	updated, _ = model.Update(click)
	model = updated.(Model)
	model.Update(oldKeys.capture(tea.KeyPressMsg(tea.Key{Code: tea.KeyEnter})))
	if packets := drainOutboundPackets(out); len(packets) != 0 || model.taskReviewPaint.moreLayer != nil {
		t.Fatalf("old offer activated a field or retained the disclosure: %x", packets)
	}
	model = reviewKey(t, model, tea.Key{Code: 'y', Text: "y"})
	if packets := drainOutboundPackets(out); len(packets) != 0 {
		t.Fatalf("hidden selected change activated a decision: %x", packets)
	}
	model = reviewKey(t, model, tea.Key{Code: '?', Text: "?"})
	beforeResize := model.View()
	stale := model.taskReviewKeys.current
	updated, _ = model.Update(tea.WindowSizeMsg{Width: 60, Height: 24})
	model = updated.(Model)
	drainOutboundPackets(out)
	beforeResize.OnMouse(click)
	updated, _ = model.Update(click)
	model = updated.(Model)
	model.Update(stale.capture(tea.KeyPressMsg(tea.Key{Code: 'Y', Text: "Y"})))
	if model.taskReviewPaint.moreLayer != nil || len(drainOutboundPackets(out)) != 0 {
		t.Fatal("resize retained an old pointer or bulk key")
	}
	owner := focusOwnerCommand(0, 0)
	owner.Chrome.FocusOwner.WindowID = 2
	model = applyTo(t, model, beginFrame(4, 3), owner, commitFrame(4))
	drainOutboundPackets(out)
	model.Update(stale.capture(tea.KeyPressMsg(tea.Key{Code: '?', Text: "?"})))
	if model.View().InputBinding != nil || len(drainOutboundPackets(out)) != 0 {
		t.Fatal("stale Review key intercepted source input")
	}
}

func TestTaskReviewEmptyRecoveryReturnFollowsBEAMCursor(t *testing.T) {
	out := make(chan []byte, 128)
	nodes := []generated.TaskReviewNode{
		reviewNode("show", "", 0, generated.TaskReviewNodeKindEmptyAction, 0,
			reviewField(generated.TaskReviewFieldRolePrimaryKey, "SPC a l", protocol.TaskReviewCommand), reviewField(generated.TaskReviewFieldRolePrimaryAction, " Show agents", protocol.TaskReviewCommand)),
		reviewNode("new", "", 1, generated.TaskReviewNodeKindEmptyAction, 0,
			reviewField(generated.TaskReviewFieldRoleKey, "SPC a t", protocol.TaskReviewCommand), reviewField(generated.TaskReviewFieldRoleAction, " New background agent", protocol.TaskReviewCommand)),
	}
	rows := []protocol.WindowRow{
		{ID: 1, BufferLine: 0, ContentHash: 10, SourceLines: 1, Text: "SPC a l Show agents"},
		{ID: 2, BufferLine: 1, ContentHash: 11, SourceLines: 1, Text: "SPC a t New background agent"},
	}
	window := rankWindow(rows, 0, 0)
	window.CursorVisible, window.CursorRow = true, 0
	window.Geometry.TotalRect = protocol.Rect{Width: 80, Height: 10}
	window.Geometry.ContentRect = protocol.Rect{Row: 1, Col: 1, Width: 78, Height: 8}
	window.Geometry.TextRect = window.Geometry.ContentRect
	window.Geometry.ViewportCols, window.Geometry.ViewportRows = 78, 8
	window.AccessibilityGeneration = 57
	window.ReviewFrame = generated.PaneReviewFrame{Flags: 3}
	owner := focusOwnerCommand(0, 0)
	owner.Chrome.FocusOwner.WindowID = uint32(window.ID)
	model := applyTo(t, New(80, 24, out), beginFrame(1, 0), testThemeCommand(),
		protocol.Command{Kind: protocol.CommandWindowContent, Window: window}, owner,
		reviewTestChrome(window.ID, 100, protocol.TaskReviewNoSelection, true, nodes...), commitFrame(1))
	drainOutboundPackets(out)

	// A move and Return may precede the next paint. They must both reach BEAM
	// in order, rather than capturing yesterday's action in the frontend.
	model = reviewKey(t, model, tea.Key{Code: 'j', Text: "j"})
	model = reviewKey(t, model, tea.Key{Code: tea.KeyEnter})
	packets := drainOutboundPackets(out)
	if len(packets) != 2 || !bytes.Equal(packets[0][:6], protocol.EncodeKeyPress('j', 0, 0)[:6]) ||
		!bytes.Equal(packets[1][:6], protocol.EncodeKeyPress(13, 0, 0)[:6]) {
		t.Fatalf("empty recovery did not preserve raw move and Return: %x", packets)
	}
	// The whole leader can arrive before the BEAM commits another frame.
	for _, cp := range []rune{' ', 'a', 'n'} {
		model = reviewKey(t, model, tea.Key{Code: cp, Text: string(cp)})
	}
	packets = drainOutboundPackets(out)
	if len(packets) != 3 || !bytes.Equal(packets[0][:6], protocol.EncodeKeyPress(' ', 0, 0)[:6]) ||
		!bytes.Equal(packets[1][:6], protocol.EncodeKeyPress('a', 0, 0)[:6]) ||
		!bytes.Equal(packets[2][:6], protocol.EncodeKeyPress('n', 0, 0)[:6]) {
		t.Fatalf("empty recovery swallowed a leader continuation: %x", packets)
	}
	window.CursorRow = 1
	model = applyTo(t, model, beginFrame(2, 1), protocol.Command{Kind: protocol.CommandWindowContent, Window: window}, commitFrame(2))
	drainOutboundPackets(out)
	view := model.View()
	show := findTaskReviewHit(t, model, 0, 0)
	newTask := findTaskReviewHit(t, model, 1, 0)
	canvas := lipgloss.NewCanvas(80, 24).Compose(lipgloss.NewLayer(view.Content))
	showCell, newCell := canvas.CellAt(show.box.X, show.box.Y), canvas.CellAt(newTask.box.X, newTask.box.Y)
	if showCell == nil || newCell == nil || showCell.Style.Bg == newCell.Style.Bg {
		t.Fatal("the committed empty recovery selection has no distinct row background")
	}
	click := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: newTask.box.X, Y: newTask.box.Y})
	view.OnMouse(click)
	model.Update(click)
	if packets := drainOutboundPackets(out); len(packets) != 1 || !bytes.Equal(packets[0], protocol.EncodeTaskReviewField(window.ID, reviewTestGeneration, 100, newTask.line, newTask.field)) {
		t.Fatalf("pointer did not send exact authored recovery field: %x", packets)
	}
}

func TestTaskReviewEmptyAndCompletedDrawersStayBesideSource(t *testing.T) {
	for _, test := range []struct {
		message, key, label string
		kind                generated.TaskReviewNodeKind
		role                generated.TaskReviewFieldRole
	}{
		{"No agent edits to review", "q", "Close", generated.TaskReviewNodeKindEmptyAction, generated.TaskReviewFieldRoleTitle},
		{"Passt.", "↩", "Reply to Minga", generated.TaskReviewNodeKindOutcome, generated.TaskReviewFieldRoleDone},
	} {
		t.Run(test.message, func(t *testing.T) {
			source := splitLabelWindow(2, 0, 80, 0, "web/config", "source stays mounted", 2001, 11, 0)
			source.Window.Geometry.TotalRect.Height = 14
			source.Window.Geometry.ContentRect.Height = 13
			source.Window.Geometry.TextRect = source.Window.Geometry.ContentRect
			source.Window.Geometry.ViewportRows = 13
			review := splitLabelWindow(1, 0, 80, 0, "", test.message, 1001, 10, 0)
			review.Window.Geometry.TotalRect = protocol.Rect{Row: 14, Width: 80, Height: 8}
			review.Window.Geometry.ContentRect = protocol.Rect{Row: 15, Col: 1, Width: 78, Height: 6}
			review.Window.Geometry.TextRect = review.Window.Geometry.ContentRect
			review.Window.Geometry.ViewportRows, review.Window.Geometry.ViewportCols = 6, 78
			review.Window.ReviewFrame = generated.PaneReviewFrame{Flags: 3}
			actions := []generated.TaskReviewField{reviewField(generated.TaskReviewFieldRoleKey, test.key, protocol.TaskReviewCommand), reviewField(generated.TaskReviewFieldRoleAction, " "+test.label, protocol.TaskReviewCommand)}
			if test.key != "q" {
				actions = append(actions, reviewField(generated.TaskReviewFieldRolePlain, " ", 0), reviewField(generated.TaskReviewFieldRoleKey, "q", protocol.TaskReviewCommand), reviewField(generated.TaskReviewFieldRoleAction, " Close", protocol.TaskReviewCommand))
			}
			nodes := []generated.TaskReviewNode{
				reviewTestToolbar()[0],
				reviewNode("body", "", 0, test.kind, 0, reviewField(test.role, test.message, 0)),
				reviewNode("actions", "", 0xfffffff1, generated.TaskReviewNodeKindActions, 0, actions...),
			}
			model := applyTo(t, New(80, 24, nil), beginFrame(1, 0), testThemeCommand(), source, review, reviewTestChrome(1, 0, protocol.TaskReviewNoSelection, true, nodes...), commitFrame(1))
			lines := strings.Split(renderedBody(model), "\n")
			if !strings.Contains(lines[1], "source stays mounted") || !strings.Contains(lines[14], "*minga-review* Review") || !strings.Contains(lines[21], test.label) {
				t.Fatalf("drawer replaced source or lost chrome:\n%s", strings.Join(lines, "\n"))
			}
			body := strings.Join(lines[15:21], "\n")
			if strings.Count(body, test.message) != 1 || strings.Contains(body, "~") || strings.Contains(body, test.label) {
				t.Fatalf("drawer repeated the raw buffer or its action legend:\n%s", body)
			}
			if test.kind == generated.TaskReviewNodeKindOutcome {
				canvas := lipgloss.NewCanvas(80, 24).Compose(lipgloss.NewLayer(model.View().Content))
				cell := canvas.CellAt(1, model.layout.body.Y+15)
				if cell == nil || cell.Content != "P" || cell.Style.Attrs&uv.AttrBold == 0 {
					t.Fatalf("completion word is not drawn bold: %+v", cell)
				}
			}
		})
	}
}
