package main

import (
	"fmt"
	"reflect"
	"slices"
	"strings"

	"github.com/diamondburned/gotk4/pkg/core/glib"
	"github.com/diamondburned/gotk4/pkg/gdk/v4"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

const gitStatusSurface = 3

func activeGitStatus(s scene) (protocol.Sidebar, protocol.GitStatus, bool) {
	item, visible := activeSidebar(s)
	git := s.chrome[generated.OPGuiGitStatus].Git
	return item, git, visible && item.SemanticKind == "git_status" && git.PanelID != 0
}

var gitSectionNames = [...]string{"Staged", "Changes", "Untracked", "Conflicts"}

const (
	gitSectionRow byte = iota
	gitFileRow
	gitCleanRow
)

type gitStatusRow struct {
	kind, section byte
	count         int
	collapsed     bool
	entry         protocol.GitStatusEntry
	action        generated.EmptyListAction
}

// Match the committed cursor rank, including section headers and collapsed
// sections, exactly as the BEAM's GitStatus.TUIState and Go TUI do.
func gitStatusRows(git protocol.GitStatus) []gitStatusRow {
	if git.RepoState != 0 {
		return nil
	}
	if len(git.Entries) == 0 && git.Empty != nil {
		rows := make([]gitStatusRow, 0, len(git.Empty.Actions))
		for _, action := range git.Empty.Actions {
			rows = append(rows, gitStatusRow{kind: gitCleanRow, action: action})
		}
		return rows
	}
	var counts [4]int
	for _, entry := range git.Entries {
		if entry.Section < 4 {
			counts[entry.Section]++
		}
	}
	rows := make([]gitStatusRow, 0, len(git.Entries)+4)
	for _, section := range [...]byte{3, 0, 1, 2} {
		if counts[section] == 0 {
			continue
		}
		collapsed := git.TerminalCollapsed&(1<<section) != 0
		rows = append(rows, gitStatusRow{kind: gitSectionRow, section: section, count: counts[section], collapsed: collapsed})
		if !collapsed {
			for _, entry := range git.Entries {
				if entry.Section == section {
					rows = append(rows, gitStatusRow{kind: gitFileRow, section: section, entry: entry})
				}
			}
		}
	}
	return rows
}

func gitSelectedRank(git protocol.GitStatus) int {
	if len(git.Entries) == 0 && git.Empty != nil {
		return int(git.Empty.Selected)
	}
	return int(git.TerminalCursor)
}

func sameGitRows(a, b protocol.GitStatus) bool {
	if a.PanelID != b.PanelID || a.RepoState != b.RepoState || a.TerminalCollapsed != b.TerminalCollapsed || !slices.Equal(a.Entries, b.Entries) {
		return false
	}
	if a.Empty == nil || b.Empty == nil {
		return a.Empty == b.Empty
	}
	return a.Empty.Title == b.Empty.Title && a.Empty.Why == b.Empty.Why && a.Empty.Glyph == b.Empty.Glyph && reflect.DeepEqual(a.Empty.Actions, b.Empty.Actions)
}

func gitEntryStatus(status byte) (string, string, string) {
	switch generated.GitFileStatus(status) {
	case generated.GitFileStatusModified:
		return "M", "modified", "tree-modified"
	case generated.GitFileStatusAdded:
		return "A", "added", "tree-staged"
	case generated.GitFileStatusDeleted:
		return "D", "deleted", "tree-modified"
	case generated.GitFileStatusRenamed:
		return "R", "renamed", "tree-modified"
	case generated.GitFileStatusCopied:
		return "C", "copied", "tree-staged"
	case generated.GitFileStatusUntracked:
		return "?", "untracked", "tree-untracked"
	case generated.GitFileStatusConflict:
		return "!", "conflict", "tree-modified"
	default:
		return "", "changed", ""
	}
}

type gitStatusRowView struct {
	row     *gtk.ListBoxRow
	model   gitStatusRow
	panelID uint64
	rank    int
}

type gitStatusView struct {
	id                     string
	panel, header, details *gtk.Box
	scroll                 *gtk.ScrolledWindow
	list                   *gtk.ListBox
	model                  protocol.GitStatus
	rows                   []*gitStatusRowView
	selected               *gtk.ListBoxRow
	updating, reveal       bool
	clock                  *gdk.FrameClock
	paint                  glib.SignalHandle
}

func (f *frontend) newGitStatus(id string) *gitStatusView {
	ui := &gitStatusView{id: id, panel: gtk.NewBox(gtk.OrientationVertical, 0), header: gtk.NewBox(gtk.OrientationVertical, 2), details: gtk.NewBox(gtk.OrientationVertical, 2), scroll: gtk.NewScrolledWindow(), list: gtk.NewListBox()}
	ui.panel.SetFocusable(true)
	ui.panel.SetOverflow(gtk.OverflowHidden)
	ui.panel.AddCSSClass("minga-popover")
	ui.panel.AddCSSClass("minga-file-tree")
	ui.header.AddCSSClass("minga-file-tree-header")
	ui.panel.Append(ui.header)
	ui.panel.Append(ui.details)
	ui.scroll.SetPolicy(gtk.PolicyNever, gtk.PolicyAutomatic)
	ui.scroll.SetPropagateNaturalWidth(false)
	ui.scroll.SetPropagateNaturalHeight(false)
	ui.scroll.SetVExpand(true)
	ui.list.AddCSSClass("minga-file-tree-list")
	ui.list.SetSelectionMode(gtk.SelectionSingle)
	ui.list.SetActivateOnSingleClick(true)
	ui.list.ConnectRowActivated(func(native *gtk.ListBoxRow) {
		if i := native.Index(); i >= 0 && i < len(ui.rows) {
			row := ui.rows[i]
			if native.Object.Native() == row.row.Object.Native() {
				ui.activatePrimary(f, row)
			}
		}
	})
	ui.list.ConnectRowSelected(func(row *gtk.ListBoxRow) {
		if !ui.updating && (row == nil && ui.selected != nil || row != nil && (ui.selected == nil || row.Object.Native() != ui.selected.Object.Native())) {
			ui.list.SelectRow(ui.selected)
		}
	})
	ui.scroll.SetChild(ui.list)
	ui.panel.Append(ui.scroll)
	nativeAccessibleName(ui.panel, "Git Status")
	nativeAccessibleName(ui.list, "Git status entries")
	ui.panel.ConnectMap(func() {
		if clock, ok := ui.panel.FrameClock().(*gdk.FrameClock); ok {
			ui.clock, ui.paint = clock, clock.ConnectAfterPaint(ui.afterPaint)
		}
	})
	ui.panel.ConnectUnmap(func() {
		if ui.clock != nil {
			ui.clock.HandlerDisconnect(ui.paint)
			ui.clock = nil
		}
	})
	return ui
}

func (ui *gitStatusView) current(f *frontend, panelID uint64) (protocol.GitStatus, bool) {
	item, git, visible := activeGitStatus(f.scene)
	return git, visible && f.gitSidebar == ui && item.ID == ui.id && git.PanelID == panelID &&
		!f.scene.chrome[generated.OPGuiPicker].Picker.Visible && !f.scene.chrome[generated.OPGuiWhichKey].Which.Visible &&
		!f.completionOwnsPointer() && !f.scene.chrome[generated.OPGuiMinibuffer].Mini.Visible &&
		f.scene.chrome[generated.OPGuiActMenu].ActMenu.Visible == 0
}

func (ui *gitStatusView) liveRow(f *frontend, row *gitStatusRowView) bool {
	if row == nil || row.rank < 0 || row.rank >= len(ui.rows) || ui.rows[row.rank] != row {
		return false
	}
	git, live := ui.current(f, row.panelID)
	return live && git.RepoState == 0 && (row.model.kind == gitFileRow && slices.Contains(git.Entries, row.model.entry) ||
		row.model.kind == gitSectionRow && slices.ContainsFunc(git.Entries, func(entry protocol.GitStatusEntry) bool { return entry.Section == row.model.section }) ||
		row.model.kind == gitCleanRow && git.Empty != nil && slices.ContainsFunc(git.Empty.Actions, func(action generated.EmptyListAction) bool { return action.ID == row.model.action.ID }))
}

func (ui *gitStatusView) activatePrimary(f *frontend, row *gitStatusRowView) {
	if !ui.liveRow(f, row) {
		return
	}
	switch row.model.kind {
	case gitSectionRow:
		f.send(protocol.EncodeGUIExecuteCommand(fmt.Sprintf("git_status_toggle_section:%d:%d", row.panelID, row.model.section)))
	case gitCleanRow:
		f.send(protocol.EncodeGUIExecuteCommand(fmt.Sprintf("git_status_clean_action:%d:%s", row.panelID, row.model.action.ID)))
	case gitFileRow:
		e := row.model.entry
		f.send(protocol.EncodeGUIGitOpenDiff(row.panelID, e.Path, e.Section))
	}
}

func (ui *gitStatusView) fileAction(f *frontend, row *gitStatusRowView, action string) {
	if !ui.liveRow(f, row) || row.model.kind != gitFileRow {
		return
	}
	e := row.model.entry
	var packet []byte
	switch action {
	case "Open file":
		packet = protocol.EncodeGUIGitOpenFile(row.panelID, e.Path, e.Section)
	case "Open diff":
		packet = protocol.EncodeGUIGitOpenDiff(row.panelID, e.Path, e.Section)
	case "Stage":
		packet = protocol.EncodeGUIGitStageFile(row.panelID, e.Path, e.Section)
	case "Unstage":
		packet = protocol.EncodeGUIGitUnstageFile(row.panelID, e.Path, e.Section)
	case "Discard changes":
		// This is a request, not consent. The BEAM owns the exact prompt.
		packet = protocol.EncodeGUIExecuteCommand(fmt.Sprintf("git_status_discard_request:%d:%d:%s", row.panelID, e.Section, e.Path))
	}
	if len(packet) != 0 {
		f.send(packet)
	}
}

func (ui *gitStatusView) update(f *frontend, git protocol.GitStatus) {
	old := ui.model
	if reflect.DeepEqual(old, git) {
		return
	}
	ui.model = git
	ui.updating = true
	defer func() { ui.updating = false }()
	if old.PanelID != git.PanelID || old.Branch != git.Branch || old.Ahead != git.Ahead || old.Behind != git.Behind || old.Syncing != git.Syncing || old.RepoState != git.RepoState || old.Toast != git.Toast || old.StashCount != git.StashCount {
		ui.updateHeader(f, git)
	}
	if !sameGitRows(old, git) {
		ui.selected = nil
		ui.rows = nil // retire old row callbacks before removing widgets
		for child := ui.list.FirstChild(); child != nil; child = ui.list.FirstChild() {
			ui.list.Remove(child)
		}
		for child := ui.details.FirstChild(); child != nil; child = ui.details.FirstChild() {
			ui.details.Remove(child)
		}
		ui.showState(git)
		for rank, model := range gitStatusRows(git) {
			row := ui.newRow(f, git.PanelID, rank, model)
			ui.rows = append(ui.rows, row)
			ui.list.Append(row.row)
		}
	}
	var selected *gtk.ListBoxRow
	if rank := gitSelectedRank(git); rank >= 0 && rank < len(ui.rows) {
		selected = ui.rows[rank].row
	}
	if ui.selected != selected {
		ui.selected = selected
		ui.list.SelectRow(selected)
		ui.reveal = true
		ui.list.QueueDraw()
	}
}

func (ui *gitStatusView) updateHeader(f *frontend, git protocol.GitStatus) {
	for child := ui.header.FirstChild(); child != nil; child = ui.header.FirstChild() {
		ui.header.Remove(child)
	}
	line := gtk.NewBox(gtk.OrientationHorizontal, 2)
	title := label("Git Status")
	title.AddCSSClass("heading")
	title.SetHExpand(true)
	title.SetMarginStart(chromeInset)
	line.Append(title)
	close := actionButton("×", "Close Git Status", func() {
		if _, ok := ui.current(f, git.PanelID); ok {
			f.send(protocol.EncodeGUIExecuteCommand(fmt.Sprintf("git_status_close:%d", git.PanelID)))
		}
	})
	nativeAccessibleName(close, "Close Git Status")
	nativeAccessibleName(close.Child(), "Close Git Status")
	line.Append(close)
	ui.header.Append(line)
	if git.RepoState == 0 {
		parts := []string{git.Branch}
		if git.Syncing {
			parts = append(parts, "Syncing…")
		}
		if git.Ahead > 0 {
			parts = append(parts, fmt.Sprintf("Ahead %d", git.Ahead))
		}
		if git.Behind > 0 {
			parts = append(parts, fmt.Sprintf("Behind %d", git.Behind))
		}
		if git.StashCount > 0 {
			parts = append(parts, fmt.Sprintf("Stashes %d", git.StashCount))
		}
		summary := tasksWrappedLabel(strings.Join(parts, " · "))
		summary.SetMarginStart(chromeInset)
		summary.SetMarginEnd(chromeInset)
		ui.header.Append(summary)
	}
	if git.Toast.Visible {
		message := tasksWrappedLabel(git.Toast.Message)
		message.SetMarginStart(chromeInset)
		message.SetMarginEnd(chromeInset)
		ui.header.Append(message)
		if git.Toast.Action == 1 && git.Toast.ID != 0 {
			button := actionButton("Pull & Retry (r)", "Pull & Retry", func() {
				now, ok := ui.current(f, git.PanelID)
				if ok && now.Toast.Visible && now.Toast.Action == 1 && now.Toast.ID == git.Toast.ID {
					f.send(protocol.EncodeGUIGitPullAndRetry(git.Toast.ID))
				}
			})
			nativeAccessibleName(button, "Pull & Retry")
			nativeAccessibleName(button.Child(), "Pull & Retry")
			ui.header.Append(button)
		}
	}
}

func (ui *gitStatusView) showState(git protocol.GitStatus) {
	add := func(text string, heading bool) {
		l := tasksWrappedLabel(text)
		l.SetMarginStart(chromeInset)
		l.SetMarginEnd(chromeInset)
		if heading {
			l.AddCSSClass("heading")
		} else {
			l.AddCSSClass("muted")
		}
		ui.details.Append(l)
	}
	switch git.RepoState {
	case 1:
		add("Not a Git repository", true)
	case 2:
		add("Loading Git status…", true)
	case 0:
		if len(git.Entries) == 0 && git.Empty != nil {
			title := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
			inset(title)
			if git.Empty.Glyph != "" {
				glyph := label(git.Empty.Glyph)
				glyph.AddCSSClass("git-done")
				glyph.SetVAlign(gtk.AlignStart)
				title.Append(glyph)
			}
			word := tasksWrappedLabel(git.Empty.Title)
			word.AddCSSClass("heading")
			word.SetHExpand(true)
			title.Append(word)
			ui.details.Append(title)
			add(git.Empty.Why, false)
		}
	}
}

func (ui *gitStatusView) newRow(f *frontend, panelID uint64, rank int, model gitStatusRow) *gitStatusRowView {
	row := &gitStatusRowView{row: gtk.NewListBoxRow(), model: model, panelID: panelID, rank: rank}
	row.row.SetFocusable(false)
	if model.kind == gitSectionRow {
		glyph, state := "▾", "expanded"
		if model.collapsed {
			glyph, state = "▸", "collapsed"
		}
		name := fmt.Sprintf("%s (%d)", gitSectionNames[model.section], model.count)
		l := label(controlText(glyph, name))
		l.AddCSSClass("heading")
		l.SetMarginStart(chromeInset)
		button := gtk.NewButton()
		button.SetFocusOnClick(false)
		button.SetChild(l)
		button.ConnectClicked(func() { ui.activatePrimary(f, row) })
		row.row.SetChild(button)
		row.row.SetActivatable(false)
		nativeAccessibleName(row.row, name+", "+state)
		nativeAccessibleName(button, name+", "+state)
		nativeAccessibleName(l, name+", "+state)
		return row
	}
	if model.kind == gitCleanRow {
		button := actionButton(controlText(model.action.Key, model.action.Label), model.action.Label, func() { ui.activatePrimary(f, row) })
		// GtkButton derives its accessible name from its native label. Keep that
		// label while laying out the mnemonic and text at the leading edge.
		text := button.Child().(*gtk.Label)
		text.SetXAlign(0)
		text.SetHAlign(gtk.AlignFill)
		text.SetHExpand(true)
		text.SetMarginStart(chromeInset)
		color := f.fixtureColor(byte(generated.ColorRoleFocus), 0)
		if color != 0 {
			text.SetMarkup(fmt.Sprintf(`<span font_family="monospace" weight="bold" foreground="#%06x">%s</span>  %s`, color, markup(model.action.Key), markup(model.action.Label)))
		} else {
			text.SetMarkup(`<span font_family="monospace" weight="bold">` + markup(model.action.Key) + `</span>  ` + markup(model.action.Label))
		}
		row.row.SetChild(button)
		row.row.SetActivatable(false)
		nativeAccessibleName(row.row, model.action.Label)
		nativeAccessibleName(button, model.action.Label)
		nativeAccessibleName(button.Child(), model.action.Label)
		return row
	}
	e := model.entry
	mark, status, class := gitEntryStatus(e.Status)
	name := fmt.Sprintf("%s · %s · %s", gitSectionNames[e.Section], status, e.Path)
	box := gtk.NewBox(gtk.OrientationHorizontal, 2)
	box.SetMarginStart(4)
	box.SetMarginEnd(4)
	box.SetOverflow(gtk.OverflowHidden)
	button := gtk.NewButton()
	button.SetFocusOnClick(false)
	button.SetHExpand(true)
	content := gtk.NewBox(gtk.OrientationHorizontal, 4)
	glyph := label(mark)
	if class != "" {
		glyph.AddCSSClass(class)
	}
	content.Append(glyph)
	path := label(e.Path)
	path.SetHExpand(true)
	content.Append(path)
	button.SetChild(content)
	button.SetTooltipText(name)
	button.ConnectClicked(func() { ui.activatePrimary(f, row) })
	box.Append(button)
	nativeAccessibleName(button, "Open diff for "+name)
	menu := gtk.NewMenuButton()
	menu.SetIconName("view-more-symbolic")
	menu.SetTooltipText("Actions for " + name)
	popover := gtk.NewPopover()
	choices := gtk.NewBox(gtk.OrientationVertical, 0)
	actions := []string{"Open file", "Open diff"}
	if e.Section == 0 {
		actions = append(actions, "Unstage")
	} else {
		actions = append(actions, "Stage", "Discard changes")
	}
	for _, action := range actions {
		choice := actionButton(action, action+" "+name, func() {
			popover.Popdown()
			ui.fileAction(f, row, action)
		})
		nativeAccessibleName(choice, action+" "+name)
		nativeAccessibleName(choice.Child(), action+" "+name)
		choices.Append(choice)
	}
	popover.SetChild(choices)
	menu.SetPopover(popover)
	nativeAccessibleName(menu, "Actions for "+name)
	box.Append(menu)
	context := gtk.NewGestureClick()
	context.SetButton(3)
	context.ConnectPressed(func(_ int, _, _ float64) {
		if ui.liveRow(f, row) {
			menu.Popup()
		}
	})
	row.row.AddController(context)
	row.row.SetChild(box)
	nativeAccessibleName(row.row, name)
	return row
}

func (ui *gitStatusView) afterPaint() {
	if !ui.reveal {
		return
	}
	if ui.selected != nil {
		if bounds, ok := ui.selected.ComputeBounds(ui.list); ok {
			adj := ui.scroll.VAdjustment()
			if adj.PageSize() <= 0 {
				return
			}
			adj.SetValue(max(min(adj.Value(), float64(bounds.Y())), float64(bounds.Y()+bounds.Height())-adj.PageSize()))
		}
	}
	ui.reveal = false
}
