package main

import (
	"fmt"
	"path/filepath"
	"reflect"
	"slices"
	"strings"

	"github.com/diamondburned/gotk4/pkg/core/glib"
	"github.com/diamondburned/gotk4/pkg/gdk/v4"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/diamondburned/gotk4/pkg/pango"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

const (
	fileTreeSurface         = 1 // gui_focus_owner
	fileTreeEditSurface     = 5 // inline_edit with the admitted file-tree token
	fileTreeSemanticSurface = 3 // semantic_item_activate
	fileTreeLoading         = 1
	fileTreeEmpty           = 2
	fileTreeReady           = 3
	fileTreeError           = 4
)

// Narrow selection updates are staged in wire order. The row slice belongs to
// the previous committed scene until a candidate is published.
func applyFileTreeSelection(chrome map[byte]protocol.ChromePayload, selection protocol.FileTreeSelection) {
	payload, ok := chrome[generated.OPGuiFileTree]
	if !ok || payload.Tree.Generation != selection.Generation || !payload.Tree.Visible {
		return
	}
	tree := &payload.Tree
	if selection.SelectedID != "" && !slices.ContainsFunc(tree.Rows, func(row protocol.FileTreeRow) bool { return row.ID == selection.SelectedID }) {
		return
	}
	tree.Focused, tree.Selected = selection.Focused, selection.SelectedID
	tree.Flags &^= 2
	if selection.Focused {
		tree.Flags |= 2
	}
	tree.Rows = slices.Clone(tree.Rows)
	for i := range tree.Rows {
		row := &tree.Rows[i]
		row.Selected = row.ID == tree.Selected
		row.Focused = row.Selected && tree.Focused
		row.Flags &^= 12
		if row.Selected {
			row.Flags |= 4
		}
		if row.Focused {
			row.Flags |= 8
		}
	}
	chrome[generated.OPGuiFileTree] = payload
}

// The selected sidebar metadata, not the presence of retained tree rows,
// decides what the native leading slot contains.
func activeSidebar(s scene) (protocol.Sidebar, bool) {
	sidebars := s.chrome[generated.OPGuiSidebars].Sidebars
	if sidebars.Visible && sidebars.ActiveID != "" {
		for _, item := range sidebars.Items {
			if item.ID == sidebars.ActiveID && item.Visible {
				return item, true
			}
		}
	}
	return protocol.Sidebar{}, false
}

func activeFileTree(s scene) (protocol.Sidebar, protocol.FileTree, bool) {
	item, visible := activeSidebar(s)
	tree := s.chrome[generated.OPGuiFileTree].Tree
	return item, tree, visible && item.SemanticKind == "file_tree" && tree.Visible
}

type fileTreeEditIdentity struct {
	id    string
	token uint32
	kind  byte
}

func treeEdit(row protocol.FileTreeRow) fileTreeEditIdentity {
	if row.Editing && row.EditingToken != 0 && row.EditingType <= 2 {
		return fileTreeEditIdentity{row.ID, row.EditingToken, row.EditingType}
	}
	return fileTreeEditIdentity{}
}

func currentTreeEdit(tree protocol.FileTree) fileTreeEditIdentity {
	if tree.Visible && tree.Status == fileTreeReady {
		for _, row := range tree.Rows {
			if edit := treeEdit(row); edit.token != 0 {
				return edit
			}
		}
	}
	return fileTreeEditIdentity{}
}

type fileTreeEntry struct {
	identity fileTreeEditIdentity
	widget   *gtk.Entry
	authored string
	pending  bool
}

type fileTreeRowView struct {
	row        *gtk.ListBoxRow
	model      protocol.FileTreeRow
	generation uint32
	edit       *fileTreeEntry
}

type fileTreeView struct {
	id               string
	panel, header    *gtk.Box
	title            *gtk.Label
	scroll           *gtk.ScrolledWindow
	list             *gtk.ListBox
	model            protocol.FileTree
	rows             map[string]*fileTreeRowView
	emptyRows        []*gtk.ListBoxRow
	selected         *gtk.ListBoxRow
	entry            *fileTreeEntry
	updating, reveal bool
	clock            *gdk.FrameClock
	paint            glib.SignalHandle
}

func (f *frontend) publishSidebar(keyframe bool) {
	treeItem, tree, treeVisible := activeFileTree(f.scene)
	gitItem, git, gitVisible := activeGitStatus(f.scene)
	hadSidebar := f.sidebar != nil || f.gitSidebar != nil
	if f.sidebar != nil && (!treeVisible || f.sidebar.id != treeItem.ID) {
		f.sidebar = nil // retire callbacks before unmounting native widgets
		f.split.SetStartChild(nil)
	}
	if f.gitSidebar != nil && (!gitVisible || f.gitSidebar.id != gitItem.ID || keyframe) {
		f.gitSidebar = nil
		f.split.SetStartChild(nil)
	}
	switch {
	case treeVisible:
		if f.sidebar == nil {
			ui := f.newFileTree(treeItem.ID)
			f.split.SetStartChild(ui.panel)
			f.sidebar = ui
			f.mountSidebar(treeItem, hadSidebar)
		}
		f.sidebar.update(f, tree)
	case gitVisible:
		if f.gitSidebar == nil {
			ui := f.newGitStatus(gitItem.ID)
			f.split.SetStartChild(ui.panel)
			f.gitSidebar = ui
			f.mountSidebar(gitItem, hadSidebar)
		}
		f.gitSidebar.update(f, git)
	}
}

func (f *frontend) mountSidebar(item protocol.Sidebar, replacing bool) {
	preferred := max(240, int(item.PreferredWidth)*max(1, f.cellWidth))
	if replacing {
		preferred = max(preferred, f.sidebarPreferred)
	}
	f.sidebarPreferred = clamp(preferred, 180, 560)
	f.resizeSidebar()
}

// available excludes the native divider. Keep a readable editor wherever
// possible, then yield only as far as the compact sidebar and one source cell.
func sidebarWidth(preferred, available, cellWidth int) int {
	upper := max(1, min(560, max(140, available-280), available-max(1, cellWidth)))
	return clamp(preferred, min(180, upper), upper)
}

func (f *frontend) sidebarSpace() int {
	// The internal divider is a native Paned child, not a grid column.
	start, end := glib.InternObject(f.split.StartChild()).Native(), glib.InternObject(f.split.EndChild()).Native()
	for child := f.split.FirstChild(); child != nil; child = gtk.BaseWidget(child).NextSibling() {
		if native := glib.InternObject(child).Native(); native != start && native != end {
			width, _, _, _ := gtk.BaseWidget(child).Measure(gtk.OrientationHorizontal, -1)
			return max(1, f.root.Width()-width)
		}
	}
	return max(1, f.root.Width())
}

func (f *frontend) resizeSidebar() {
	if (f.sidebar == nil && f.gitSidebar == nil) || f.sizingSidebar {
		return
	}
	f.sidebarAvailable = f.sidebarSpace()
	f.sidebarPresented = sidebarWidth(f.sidebarPreferred, f.sidebarAvailable, f.cellWidth)
	if f.split.Position() != f.sidebarPresented {
		f.sizingSidebar = true
		f.split.SetPosition(f.sidebarPresented)
		f.sizingSidebar = false
	}
}

func (f *frontend) sidebarPositionChanged() {
	if (f.sidebar == nil && f.gitSidebar == nil) || f.sizingSidebar {
		return
	}
	if available := f.sidebarSpace(); available == f.sidebarAvailable {
		position := sidebarWidth(f.split.Position(), available, f.cellWidth)
		if position != f.sidebarPresented {
			f.sidebarPreferred = clamp(position, 180, 560)
		}
	}
	f.resizeSidebar()
}

func (f *frontend) newFileTree(id string) *fileTreeView {
	ui := &fileTreeView{id: id, panel: gtk.NewBox(gtk.OrientationVertical, 0), header: gtk.NewBox(gtk.OrientationHorizontal, 2),
		list: gtk.NewListBox(), scroll: gtk.NewScrolledWindow(), rows: make(map[string]*fileTreeRowView), title: label("")}
	ui.panel.SetFocusable(true)
	ui.panel.SetOverflow(gtk.OverflowHidden)
	ui.panel.AddCSSClass("minga-popover")
	ui.panel.AddCSSClass("minga-file-tree")
	ui.header.AddCSSClass("minga-file-tree-header")
	ui.title.AddCSSClass("heading")
	ui.title.SetHExpand(true)
	ui.title.SetMarginStart(chromeInset)
	ui.header.Append(ui.title)
	ui.panel.Append(ui.header)
	ui.scroll.SetPolicy(gtk.PolicyNever, gtk.PolicyAutomatic)
	ui.scroll.SetPropagateNaturalWidth(false)
	ui.scroll.SetPropagateNaturalHeight(false)
	ui.scroll.SetVExpand(true)
	ui.list.AddCSSClass("minga-file-tree-list")
	ui.list.SetSelectionMode(gtk.SelectionSingle)
	ui.list.SetActivateOnSingleClick(true)
	ui.list.ConnectRowActivated(func(native *gtk.ListBoxRow) {
		if ui.model.Status == fileTreeEmpty && ui.model.Empty != nil {
			for i, row := range ui.emptyRows {
				if row.Object.Native() == native.Object.Native() {
					ui.activateEmpty(f, row, ui.model.Generation, ui.model.Empty.Actions[i].ID)
					return
				}
			}
			return
		}
		index := native.Index()
		if index < 0 || index >= len(ui.model.Rows) {
			return
		}
		row := ui.rows[ui.model.Rows[index].ID]
		if row != nil && native.Object.Native() == row.row.Object.Native() {
			ui.activateRow(f, row, 1)
		}
	})
	ui.list.ConnectRowSelected(func(row *gtk.ListBoxRow) {
		if !ui.updating && (row == nil && ui.selected != nil || row != nil && (ui.selected == nil || row.Object.Native() != ui.selected.Object.Native())) {
			ui.list.SelectRow(ui.selected)
		}
	})
	ui.scroll.SetChild(ui.list)
	ui.panel.Append(ui.scroll)
	nativeAccessibleName(ui.panel, "File tree")
	nativeAccessibleName(ui.list, "Project files")
	ui.panel.ConnectMap(func() {
		if clock, ok := ui.panel.FrameClock().(*gdk.FrameClock); ok {
			ui.clock = clock
			ui.paint = clock.ConnectAfterPaint(ui.afterPaint)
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

func (ui *fileTreeView) current(f *frontend) (protocol.FileTree, bool) {
	item, tree, visible := activeFileTree(f.scene)
	return tree, visible && f.sidebar == ui && item.ID == ui.id &&
		!f.scene.chrome[generated.OPGuiPicker].Picker.Visible && !f.scene.chrome[generated.OPGuiWhichKey].Which.Visible &&
		!f.completionOwnsPointer() && !f.scene.minibufferInput() &&
		!(f.scene.chrome[generated.OPGuiMinibuffer].Mini.Visible && f.scene.chrome[generated.OPGuiMinibuffer].Mini.Mode == reviewConfirmationMode) &&
		f.scene.chrome[generated.OPGuiActMenu].ActMenu.Visible == 0
}

func (ui *fileTreeView) activateRow(f *frontend, row *fileTreeRowView, intent byte) {
	tree, live := ui.current(f)
	if !live || tree.Generation != row.generation || ui.rows[row.model.ID] != row || row.model.Editing || currentTreeEdit(tree).token != 0 {
		return
	}
	if intent == 0 {
		f.send(protocol.EncodeGUIActMenuFileTreeTarget(uint64(row.generation), row.model.ID))
	} else {
		f.send(protocol.EncodeGUISemanticItemActivate(fileTreeSemanticSurface, intent, row.generation, []byte(row.model.ID)))
	}
}

func (ui *fileTreeView) updateHeader(f *frontend, tree protocol.FileTree) {
	name := filepath.Base(tree.Root)
	if tree.Root == "" {
		name = "Files"
	}
	ui.title.SetText(name)
	ui.title.SetTooltipText(tree.Root)
	for child := ui.title.NextSibling(); child != nil; child = ui.title.NextSibling() {
		ui.header.Remove(child)
	}
	generation := tree.Generation
	live := func() bool {
		now, ok := ui.current(f)
		return ok && now.Generation == generation && currentTreeEdit(now).token == 0
	}
	if tree.Status != fileTreeLoading {
		menu := gtk.NewMenuButton()
		menu.SetIconName("view-more-symbolic")
		menu.SetTooltipText("File tree actions")
		popover := gtk.NewPopover()
		choices := gtk.NewBox(gtk.OrientationVertical, 0)
		if tree.Status == fileTreeReady || tree.Status == fileTreeEmpty {
			for _, action := range []struct {
				name   string
				intent byte
			}{{"New file", 7}, {"New folder", 8}} {
				choices.Append(actionButton(action.name, action.name, func() {
					popover.Popdown()
					if live() {
						f.send(protocol.EncodeGUISemanticItemActivate(fileTreeSemanticSurface, action.intent, generation, nil))
					}
				}))
			}
		}
		for _, action := range []struct{ name, command string }{{"Refresh", "tree_refresh"}, {"Collapse all", "tree_collapse_all"}} {
			choices.Append(actionButton(action.name, action.name, func() {
				popover.Popdown()
				if live() {
					f.send(protocol.EncodeGUIExecuteCommand(action.command))
				}
			}))
		}
		popover.SetChild(choices)
		menu.SetPopover(popover)
		ui.header.Append(menu)
		nativeAccessibleName(menu, "File tree actions")
	}
	closeText, command := "×", fmt.Sprintf("tree_close:%d", generation)
	if hint := tree.CloseHint; hint != nil {
		closeText, command = strings.TrimSpace(hint.Key+" "+hint.Label), hint.ID
	}
	close := actionButton(closeText, "Close file tree", func() {
		if now, ok := ui.current(f); ok && now.Generation == generation &&
			reflect.DeepEqual(now.CloseHint, tree.CloseHint) {
			f.send(protocol.EncodeGUIExecuteCommand(command))
		}
	})
	ui.header.Append(close)
	nativeAccessibleName(close.Child(), "Close file tree")
	nativeAccessibleName(close, "Close file tree")
}

func sameFileTreeRow(a, b protocol.FileTreeRow) bool {
	a.Selected, a.Focused, b.Selected, b.Focused = false, false, false, false
	a.Flags &^= 12
	b.Flags &^= 12
	return reflect.DeepEqual(a, b)
}

func sameFileTreeRows(a, b protocol.FileTree) bool {
	if a.Status != b.Status || a.Generation != b.Generation || len(a.Rows) != len(b.Rows) {
		return false
	}
	for i := range a.Rows {
		if !sameFileTreeRow(a.Rows[i], b.Rows[i]) {
			return false
		}
	}
	return true
}

func (ui *fileTreeView) update(f *frontend, tree protocol.FileTree) {
	// The row may arrive before the BEAM actually grants inline focus.
	// Never let such an entry take GTK focus while document keys still belong
	// to the editor. The owner and token have to agree, on every publication.
	defer func() {
		if ui.entry != nil {
			ui.entry.widget.SetSensitive(ui.editCurrent(f, ui.entry))
		}
	}()
	if reflect.DeepEqual(ui.model, tree) {
		return
	}
	old := ui.model
	ui.model = tree
	ui.updating = true
	defer func() { ui.updating = false }()
	if old.Generation != tree.Generation || old.Status != tree.Status || old.Root != tree.Root || !reflect.DeepEqual(old.CloseHint, tree.CloseHint) || ui.title.Text() == "" {
		ui.updateHeader(f, tree)
	}
	if tree.Focused {
		ui.panel.AddCSSClass("focused")
	} else {
		ui.panel.RemoveCSSClass("focused")
	}
	if tree.Status == fileTreeReady {
		if !sameFileTreeRows(old, tree) {
			ui.updateRows(f, tree)
		}
	} else if old.Status != tree.Status || old.Generation != tree.Generation || old.Error != tree.Error || !sameEmptyTree(old, tree) {
		ui.clearRows()
		ui.showState(f, tree)
	}
	selected := (*gtk.ListBoxRow)(nil)
	if row := ui.rows[tree.Selected]; row != nil {
		selected = row.row
	}
	if tree.Status == fileTreeEmpty && tree.Empty != nil && int(tree.Empty.Selected) < len(ui.emptyRows) {
		selected = ui.emptyRows[tree.Empty.Selected]
	}
	if selected != ui.selected {
		ui.selected = selected
		ui.list.SelectRow(selected)
		ui.reveal = true
	}
	if old.Focused != tree.Focused {
		ui.reveal = true
	}
	if ui.reveal {
		ui.list.QueueDraw()
	}
}

func sameEmptyTree(a, b protocol.FileTree) bool {
	if a.Empty == nil || b.Empty == nil {
		return a.Empty == b.Empty
	}
	x, y := *a.Empty, *b.Empty
	x.Selected, y.Selected = 0, 0
	return reflect.DeepEqual(x, y)
}

func (ui *fileTreeView) clearRows() {
	ui.selected = nil
	ui.entry = nil
	clear(ui.rows)
	ui.emptyRows = nil
	for child := ui.list.FirstChild(); child != nil; child = ui.list.FirstChild() {
		ui.list.Remove(child)
	}
}

func (ui *fileTreeView) showState(f *frontend, tree protocol.FileTree) {
	addLabel := func(text string) {
		if text == "" {
			return
		}
		l := label(text)
		l.SetSingleLineMode(false)
		l.SetEllipsize(pango.EllipsizeNone)
		l.SetWrap(true)
		l.SetWrapMode(pango.WrapWordChar)
		l.SetMarginStart(chromeInset)
		l.SetMarginEnd(chromeInset)
		row := gtk.NewListBoxRow()
		row.SetSelectable(false)
		row.SetActivatable(false)
		row.SetFocusable(false)
		row.SetChild(l)
		ui.list.Append(row)
	}
	switch tree.Status {
	case fileTreeLoading:
		addLabel("Loading files…")
	case fileTreeError:
		addLabel(tree.Error)
	case fileTreeEmpty:
		if tree.Empty == nil {
			return
		}
		addLabel(controlText(tree.Empty.Glyph, tree.Empty.Title))
		addLabel(tree.Empty.Why)
		for _, action := range tree.Empty.Actions {
			row := gtk.NewListBoxRow()
			button := actionButton(controlText(action.Key, action.Label), action.Label, func() {
				ui.activateEmpty(f, row, tree.Generation, action.ID)
			})
			row.SetChild(button)
			ui.list.Append(row)
			ui.emptyRows = append(ui.emptyRows, row)
			nativeAccessibleName(row, action.Label)
			nativeAccessibleName(button, action.Label)
		}
	}
}

func (ui *fileTreeView) activateEmpty(f *frontend, row *gtk.ListBoxRow, generation uint32, actionID string) {
	tree, live := ui.current(f)
	if live && tree.Generation == generation && tree.Status == fileTreeEmpty && tree.Empty != nil &&
		slices.Contains(ui.emptyRows, row) && slices.ContainsFunc(tree.Empty.Actions, func(a generated.EmptyListAction) bool { return a.ID == actionID }) {
		f.send(protocol.EncodeGUIExecuteCommand(fmt.Sprintf("tree_empty_action:%d:%s", generation, actionID)))
	}
}

func (ui *fileTreeView) updateRows(f *frontend, tree protocol.FileTree) {
	if ui.model.Status == fileTreeReady && len(ui.emptyRows) != 0 {
		ui.clearRows()
	}
	// Loading and error rows are not stored in the identity map.
	if len(ui.rows) == 0 {
		for child := ui.list.FirstChild(); child != nil; child = ui.list.FirstChild() {
			ui.list.Remove(child)
		}
	}
	wanted := make(map[string]*fileTreeRowView, len(tree.Rows))
	for _, model := range tree.Rows {
		row := ui.rows[model.ID]
		edit := treeEdit(model)
		if row != nil && row.edit != nil && row.edit.identity == edit {
			// A new authoritative presentation for this same edit is the
			// result of accepting its previous confirmation. Text may be
			// identical on failure, so content equality is not an ack.
			if row.generation != tree.Generation {
				row.edit.pending = false
			}
			if row.edit.authored != model.EditingText {
				row.edit.authored = model.EditingText
				row.edit.widget.SetText(model.EditingText)
			}
			row.generation, row.model = tree.Generation, model
		} else if row == nil || row.generation != tree.Generation || !sameFileTreeRow(row.model, model) {
			row = ui.newRow(f, tree.Generation, model)
		}
		wanted[model.ID] = row
	}
	ui.entry = nil
	for id, row := range ui.rows {
		if wanted[id] != row {
			ui.list.Remove(row.row)
		}
	}
	for index, model := range tree.Rows {
		row := wanted[model.ID]
		if row.row.Parent() == nil {
			ui.list.Insert(row.row, index)
		} else if row.row.Index() != index {
			ui.list.Remove(row.row)
			ui.list.Insert(row.row, index)
		}
		if row.edit != nil {
			ui.entry = row.edit
		}
	}
	if ui.entry != nil {
		ui.reveal = true
	}
	ui.rows = wanted
}

func (ui *fileTreeView) newRow(f *frontend, generation uint32, model protocol.FileTreeRow) *fileTreeRowView {
	row := &fileTreeRowView{row: gtk.NewListBoxRow(), model: model, generation: generation}
	box := gtk.NewBox(gtk.OrientationHorizontal, 2)
	box.SetMarginStart(4)
	box.SetMarginEnd(4)
	box.SetOverflow(gtk.OverflowHidden)
	row.row.SetChild(box)
	row.row.SetActivatable(!model.Editing)
	row.row.SetFocusable(false)
	if model.Depth != 0 {
		var guides strings.Builder
		for i := range int(model.Depth) {
			if i < len(model.Guides) && model.Guides[i] != 0 {
				guides.WriteString("│ ")
			} else {
				guides.WriteString("  ")
			}
		}
		indent := label(guides.String())
		indent.AddCSSClass("tree-guides")
		box.Append(indent)
	}
	if identity := treeEdit(model); identity.token != 0 {
		entry := gtk.NewEntry()
		entry.SetWidthChars(1)
		entry.SetMaxWidthChars(1)
		entry.SetHExpand(true)
		entry.SetText(model.EditingText)
		entry.SetPlaceholderText([]string{"New file", "New folder", "Rename"}[identity.kind])
		row.edit = &fileTreeEntry{identity: identity, widget: entry, authored: model.EditingText}
		box.Append(entry)
		entry.ConnectActivate(func() { ui.finishEdit(f, row.edit, false) })
		keys := gtk.NewEventControllerKey()
		// GtkText handles its own IM context first. Only an unhandled Escape
		// reaches this bubbling controller; Return uses GtkEntry::activate.
		keys.SetPropagationPhase(gtk.PhaseBubble)
		keys.ConnectKeyPressed(func(key, _ uint, _ gdk.ModifierType) bool {
			if key == gdk.KEY_Escape {
				ui.finishEdit(f, row.edit, true)
				return true
			}
			return false
		})
		entry.AddController(keys)
		nativeAccessibleName(entry, []string{"New file name", "New folder name", "Rename file or folder"}[identity.kind])
		return row
	}
	if model.Directory {
		glyph, action := "▸", "Expand "
		if model.Expanded {
			glyph, action = "▾", "Collapse "
		}
		toggle := actionButton(glyph, action+model.Name, func() { ui.activateRow(f, row, 2) })
		box.Append(toggle)
		nativeAccessibleName(toggle.Child(), action+model.Name)
		nativeAccessibleName(toggle, action+model.Name)
	} else {
		spacer := label(" ")
		spacer.SetSizeRequest(16, -1)
		box.Append(spacer)
	}
	text := model.Name
	if model.Dirty {
		text += " •"
	}
	if model.Active {
		row.row.AddCSSClass("active-file")
	}
	if model.Diagnostics[0] > 0 || model.Diagnostics[1] > 0 {
		text += fmt.Sprintf("  %dE %dW", model.Diagnostics[0], model.Diagnostics[1])
	}
	button := gtk.NewButton()
	button.SetFocusOnClick(false)
	button.SetHExpand(true)
	content := gtk.NewBox(gtk.OrientationHorizontal, 4)
	if model.Icon != "" {
		icon := label(model.Icon)
		icon.SetMarkup(fmt.Sprintf(`<span foreground="#%06x">%s</span>`, model.IconColor, markup(model.Icon)))
		content.Append(icon)
	}
	name := label(text)
	name.SetHExpand(true)
	content.Append(name)
	if model.Directory {
		name.AddCSSClass("directory")
	}
	if model.GitStatus != 0 {
		mark := label([...]string{"", "M", "S", "?", "!", "R", "D"}[min(int(model.GitStatus), 6)])
		if model.GitStatus <= 3 {
			mark.AddCSSClass([...]string{"", "tree-modified", "tree-staged", "tree-untracked"}[model.GitStatus])
		}
		content.Append(mark)
	}
	button.SetChild(content)
	button.SetTooltipText(model.Path)
	button.ConnectClicked(func() { ui.activateRow(f, row, 1) })
	box.Append(button)
	context := gtk.NewGestureClick()
	context.SetButton(3)
	context.ConnectPressed(func(_ int, _, _ float64) { ui.activateRow(f, row, 0) })
	row.row.AddController(context)
	hint := model.Name
	if model.Directory {
		hint += ", directory"
	}
	if model.Active {
		hint += ", active"
	}
	if model.Dirty {
		hint += ", modified"
	}
	nativeAccessibleName(row.row, hint)
	nativeAccessibleName(button, hint)
	return row
}

func (ui *fileTreeView) afterPaint() {
	if !ui.reveal {
		return
	}
	row := ui.selected
	if ui.entry != nil {
		if edit := ui.rows[ui.entry.identity.id]; edit != nil {
			row = edit.row
		}
	}
	if row != nil {
		if bounds, ok := row.ComputeBounds(ui.list); ok {
			adj := ui.scroll.VAdjustment()
			if adj.PageSize() <= 0 {
				return
			}
			adj.SetValue(max(min(adj.Value(), float64(bounds.Y())), float64(bounds.Y()+bounds.Height())-adj.PageSize()))
		}
	}
	ui.reveal = false
}

func (ui *fileTreeView) editCurrent(f *frontend, entry *fileTreeEntry) bool {
	if entry == nil || ui.entry != entry {
		return false
	}
	tree, live := ui.current(f)
	return live && ownsTreeEdit(f.scene, entry.identity) && currentTreeEdit(tree) == entry.identity
}

func ownsTreeEdit(s scene, edit fileTreeEditIdentity) bool {
	owner := s.chrome[generated.OPGuiFocusOwner].FocusOwner
	return edit.token != 0 && owner.Surface == fileTreeEditSurface && owner.Responder == 3 && owner.Generation == edit.token
}

func (ui *fileTreeView) finishEdit(f *frontend, entry *fileTreeEntry, cancel bool) {
	if !ui.editCurrent(f, entry) || entry.pending {
		return
	}
	packet := protocol.EncodeGUIFileTreeEditCancel()
	if !cancel {
		packet = protocol.EncodeGUIFileTreeEditConfirm(entry.identity.token, entry.widget.Text())
	}
	if len(packet) != 0 && f.send(packet) {
		entry.pending = true
	}
}

// Native entry owns all text, clipboard and IM commits. The global controller
// does not dispatch any corresponding key/paste packet to the BEAM.
func (f *frontend) nativeTreeEntry() bool {
	ui := f.sidebar
	if ui == nil || !ui.editCurrent(f, ui.entry) {
		return false
	}
	focused := f.window.Focus()
	return focused != nil && (focused == ui.entry.widget || gtk.BaseWidget(focused).IsAncestor(ui.entry.widget))
}

func (f *frontend) focusFileTree() {
	ui := f.sidebar
	if ui.editCurrent(f, ui.entry) {
		i := &f.input
		if i.im != nil {
			i.detach()
		}
		i.root = ui.panel
		if !f.nativeTreeEntry() {
			ui.entry.widget.GrabFocus()
		}
		return
	}
	f.focusInput(ui.panel, ui.panel)
}
