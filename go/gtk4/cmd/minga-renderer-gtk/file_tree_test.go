package main

import (
	"bytes"
	"slices"
	"testing"

	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/getminga/minga/go/internal/frame"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

func treePayload(generation uint32, selected string) protocol.ChromePayload {
	return protocol.ChromePayload{Opcode: generated.OPGuiFileTree, Tree: protocol.FileTree{
		Visible: true, Status: fileTreeReady, Generation: generation, Selected: selected,
		Rows: []protocol.FileTreeRow{{ID: "opaque:a", Selected: selected == "opaque:a"}, {ID: "opaque:b", Selected: selected == "opaque:b"}},
	}}
}

func treeSidebar() protocol.ChromePayload {
	return protocol.ChromePayload{Opcode: generated.OPGuiSidebars, Sidebars: protocol.Sidebars{
		Visible: true, ActiveID: "project", Items: []protocol.Sidebar{{ID: "project", SemanticKind: "file_tree", Visible: true}, {ID: "git", SemanticKind: "git_status", Visible: true}},
	}}
}

func TestNativeSidebarSizingBounds(t *testing.T) {
	for _, tc := range []struct{ preference, available, cell, want int }{
		{300, 1199, 10, 300},
		{900, 1199, 10, 560},
		{10, 1199, 10, 180},
		{560, 479, 10, 199},
		{180, 419, 10, 140},
		{560, 149, 10, 139},
		{560, 20, 10, 10},
	} {
		if got := sidebarWidth(tc.preference, tc.available, tc.cell); got != tc.want {
			t.Fatalf("sidebarWidth(%d,%d,%d) = %d, want %d", tc.preference, tc.available, tc.cell, got, tc.want)
		}
	}
}

func TestFileTreeTransactionSelectionAndHost(t *testing.T) {
	var f frontend
	narrow := func(gen uint32, id string) protocol.ChromePayload {
		return protocol.ChromePayload{Opcode: generated.OPGuiFileTreeSelection, FileTreeSelection: protocol.FileTreeSelection{Generation: gen, SelectedID: id, Focused: true}}
	}
	prepare := func(keyframe bool, payloads ...protocol.ChromePayload) scene {
		t.Helper()
		candidate := frame.Candidate{Keyframe: keyframe}
		for _, p := range payloads {
			candidate.Commands = append(candidate.Commands, protocol.Command{Kind: protocol.CommandChrome, Chrome: p})
		}
		next, err := f.prepareScene(&candidate)
		if err != nil {
			t.Fatal(err)
		}
		return next
	}
	check := func(s scene, id string, focused bool) {
		t.Helper()
		_, tree, ok := activeFileTree(s)
		if !ok || tree.Selected != id || tree.Focused != focused {
			t.Fatalf("active tree = %+v, visible=%v", tree, ok)
		}
		for _, row := range tree.Rows {
			if row.Selected != (row.ID == id) {
				t.Fatalf("selection differs from committed ID: %+v", row)
			}
		}
	}
	f.scene = prepare(true, treeSidebar(), treePayload(7, "opaque:a"))
	check(f.scene, "opaque:a", false)
	next := prepare(false, narrow(7, "opaque:b"))
	check(next, "opaque:b", true)
	check(f.scene, "opaque:a", false)
	rejected := frame.Candidate{Commands: []protocol.Command{
		{Kind: protocol.CommandChrome, Chrome: narrow(7, "opaque:b")},
		{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{Opcode: generated.OPGuiDiagnosticsDrawer, DiagnosticsDrawer: generated.GuiDiagnosticsDrawerFields{Offer: 23}}},
	}}
	if _, err := f.prepareScene(&rejected); err == nil {
		t.Fatal("invalid drawer candidate accepted")
	}
	check(f.scene, "opaque:a", false)
	check(prepare(false, narrow(6, "opaque:b"), narrow(7, "missing")), "opaque:a", false)
	check(prepare(false, narrow(7, "opaque:b"), treePayload(7, "opaque:a")), "opaque:a", false)
	check(prepare(false, treePayload(8, "opaque:a"), narrow(8, "opaque:b")), "opaque:b", true)
	other := treeSidebar()
	other.Sidebars.ActiveID = "git"
	for _, s := range []scene{prepare(false, other), prepare(true, treePayload(7, "opaque:a")), prepare(false, protocol.ChromePayload{Opcode: generated.OPGuiFileTree}, narrow(7, "opaque:b"))} {
		if _, _, ok := activeFileTree(s); ok {
			t.Fatal("inactive, hidden or unregistered tree occupies the sidebar")
		}
	}
}

func TestFileTreeRowIntentAndInlineTokenFences(t *testing.T) {
	var packets [][]byte
	f := frontend{send: func(p []byte) bool { packets = append(packets, p); return true }}
	f.scene.chrome = map[byte]protocol.ChromePayload{
		generated.OPGuiFileTree: treePayload(7, "opaque:a"), generated.OPGuiSidebars: treeSidebar(),
		generated.OPGuiFocusOwner: {FocusOwner: generated.GuiFocusOwnerFields{Surface: fileTreeSurface}},
	}
	row := &fileTreeRowView{generation: 7, model: protocol.FileTreeRow{ID: "opaque:b"}}
	ui := &fileTreeView{id: "project", rows: map[string]*fileTreeRowView{"opaque:b": row}}
	f.sidebar = ui
	ui.activateRow(&f, row, 1)
	ui.activateRow(&f, row, 2)
	ui.activateRow(&f, row, 0)
	f.scene.chrome[generated.OPGuiPicker] = protocol.ChromePayload{Picker: protocol.Picker{Visible: true}}
	ui.activateRow(&f, row, 1)
	delete(f.scene.chrome, generated.OPGuiPicker)
	f.scene.chrome[generated.OPGuiFileTree] = treePayload(8, "opaque:a")
	ui.activateRow(&f, row, 1)
	f.scene.chrome[generated.OPGuiFileTree] = treePayload(7, "opaque:a")
	ui.rows["opaque:b"] = &fileTreeRowView{generation: 7, model: row.model}
	ui.activateRow(&f, row, 1)
	want := [][]byte{
		protocol.EncodeGUISemanticItemActivate(3, 1, 7, []byte("opaque:b")),
		protocol.EncodeGUISemanticItemActivate(3, 2, 7, []byte("opaque:b")),
		protocol.EncodeGUIActMenuFileTreeTarget(7, "opaque:b"),
	}
	if len(packets) != len(want) {
		t.Fatalf("unexpected packets: %x", packets)
	}
	for i := range want {
		if !bytes.Equal(packets[i], want[i]) {
			t.Fatalf("action %d = %x, want %x", i, packets[i], want[i])
		}
	}
	payload := treePayload(7, "opaque:a")
	payload.Tree.Rows[1].Editing = true
	payload.Tree.Rows[1].EditingType = 2
	payload.Tree.Rows[1].EditingToken = 45
	f.scene.chrome[generated.OPGuiFileTree] = payload
	f.scene.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: fileTreeEditSurface, Responder: 3, Generation: 45}}
	first := f.scene.inputTarget()
	entry := &fileTreeEntry{identity: treeEdit(payload.Tree.Rows[1])}
	ui.entry = entry
	ui.finishEdit(&f, entry, true)
	ui.finishEdit(&f, entry, true)
	payload.Tree.Rows[1].EditingToken = 46
	f.scene.chrome[generated.OPGuiFileTree] = payload
	f.scene.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: fileTreeEditSurface, Responder: 3, Generation: 46}}
	ui.finishEdit(&f, entry, true)
	if f.scene.inputTarget() == first {
		t.Fatal("replacement inline token retained held key / paste ownership")
	}
	if len(packets) != len(want)+1 || !bytes.Equal(packets[len(want)], protocol.EncodeGUIFileTreeEditCancel()) {
		t.Fatalf("cancel was not fenced: %x", packets)
	}
}

// Exercise the actual GTK entry's committed text and activate signal in an
// isolated native test process, not physical IM composition.
func TestNativeFileTreeEntryCommitOwner(t *testing.T) {
	if !nativeGTKTest(t) {
		return
	}
	var packets [][]byte
	f := frontend{send: func(p []byte) bool { packets = append(packets, p); return true }}
	p := treePayload(7, "opaque:a")
	p.Tree.Rows[1].Editing, p.Tree.Rows[1].EditingType, p.Tree.Rows[1].EditingToken = true, 2, 0x12345678
	p.Tree.Rows[1].EditingText = "old"
	f.scene.chrome = map[byte]protocol.ChromePayload{
		generated.OPGuiFileTree: p, generated.OPGuiSidebars: treeSidebar(),
		generated.OPGuiFocusOwner: {FocusOwner: generated.GuiFocusOwnerFields{Surface: fileTreeEditSurface, Responder: 3, Generation: 0x12345678}},
	}
	ui := f.newFileTree("project")
	f.sidebar = ui
	ui.update(&f, p.Tree)
	entry := ui.entry
	if !entry.widget.Sensitive() {
		t.Fatal("admitted native entry is insensitive")
	}
	f.scene.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 0}}
	ui.update(&f, p.Tree)
	entry.widget.Object.Emit("activate")
	if entry.widget.Sensitive() || len(packets) != 0 {
		t.Fatal("an inline row without its committed focus token could take document input")
	}
	f.scene.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: fileTreeEditSurface, Responder: 3, Generation: 0x12345678}}
	ui.update(&f, p.Tree)
	if !entry.widget.Sensitive() {
		t.Fatal("the same entry did not recover on its exact committed owner")
	}
	entry.widget.Buffer().InsertText(3, "λ", 1)
	if len(packets) != 0 {
		t.Fatalf("native committed text escaped to BEAM: %x", packets)
	}
	applyFileTreeSelection(f.scene.chrome, protocol.FileTreeSelection{Generation: 7, SelectedID: "opaque:b", Focused: true})
	ui.update(&f, f.scene.chrome[generated.OPGuiFileTree].Tree)
	if ui.entry != entry || entry.widget.Text() != "oldλ" {
		t.Fatal("selection publication replaced the native edit or its draft")
	}
	entry.widget.Object.Emit("activate")
	entry.widget.Object.Emit("activate")
	if len(packets) != 1 || !bytes.Equal(packets[0], protocol.EncodeGUIFileTreeEditConfirm(0x12345678, "oldλ")) {
		t.Fatalf("entry activation = %x", packets)
	}
	// A selection-only or unrelated publication cannot unlock an in-flight attempt.
	ui.update(&f, p.Tree)
	entry.widget.Object.Emit("activate")
	if len(packets) != 1 {
		t.Fatal("duplicate confirmation before authoritative result")
	}
	// A failed attempt is re-presented under the same token. The second result
	// has identical text, but a new authoritative generation.
	p.Tree.Generation++
	p.Tree.Rows = slices.Clone(p.Tree.Rows)
	p.Tree.Rows[1].EditingText = "oldλ"
	f.scene.chrome[generated.OPGuiFileTree] = p
	ui.update(&f, p.Tree)
	entry.widget.Object.Emit("activate")
	if ui.entry != entry || len(packets) != 2 {
		t.Fatal("first failed attempt did not reopen the entry")
	}
	p.Tree.Generation++
	f.scene.chrome[generated.OPGuiFileTree] = p
	ui.update(&f, p.Tree)
	entry.widget.Object.Emit("activate")
	if ui.entry != entry || len(packets) != 3 || !bytes.Equal(packets[1], packets[2]) {
		t.Fatal("identical failed attempt did not reopen for retry")
	}
	p.Tree.Generation++
	f.scene.chrome[generated.OPGuiFileTree] = p
	ui.update(&f, p.Tree)
	ui.finishEdit(&f, entry, true)
	if len(packets) != 4 || !bytes.Equal(packets[3], protocol.EncodeGUIFileTreeEditCancel()) {
		t.Fatal("identical failed attempt did not reopen for cancellation")
	}
	p.Tree.Rows = slices.Clone(p.Tree.Rows)
	p.Tree.Rows[1].EditingText = "old"
	p.Tree.Rows[1].EditingToken++
	f.scene.chrome[generated.OPGuiFileTree] = p
	f.scene.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: fileTreeEditSurface, Responder: 3, Generation: p.Tree.Rows[1].EditingToken}}
	ui.update(&f, p.Tree)
	entry.widget.Object.Emit("activate")
	ui.finishEdit(&f, entry, true)
	if len(packets) != 4 || ui.entry == entry || ui.entry.widget.Text() != "old" {
		t.Fatalf("retired native entry could affect replacement: %x", packets)
	}
	ui.finishEdit(&f, ui.entry, true)
	if len(packets) != 5 || !bytes.Equal(packets[4], protocol.EncodeGUIFileTreeEditCancel()) {
		t.Fatalf("replacement cancel = %x", packets)
	}
	empty := protocol.FileTree{Visible: true, Status: fileTreeEmpty, Generation: 8,
		CloseHint: &generated.EmptyListAction{ID: "tree_close:8", Key: "x", Label: "leave"}, Empty: &generated.EmptyList{
			Title: "folder is empty", Why: "Make the first file", Actions: []generated.EmptyListAction{{ID: "tree_new_file", Label: "New file", Key: "a"}},
		}}
	f.scene.chrome[generated.OPGuiFileTree] = protocol.ChromePayload{Tree: empty}
	f.scene.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: fileTreeSurface}}
	ui.update(&f, empty)
	action := ui.emptyRows[0].Child().(*gtk.Button)
	action.Emit("clicked")
	if len(packets) != 6 || !bytes.Equal(packets[5], protocol.EncodeGUIExecuteCommand("tree_empty_action:8:tree_new_file")) {
		t.Fatalf("authored empty action did not dispatch: %x", packets)
	}
	close, ok := ui.header.LastChild().(*gtk.Button)
	if !ok || close.Label() != "x leave" {
		t.Fatal("empty tree must display the authored exit in its native close button")
	}
	close.Emit("clicked")
	if len(packets) != 7 || !bytes.Equal(packets[6], protocol.EncodeGUIExecuteCommand("tree_close:8")) {
		t.Fatalf("header close did not use the presented generation: %x", packets)
	}
	loading := protocol.FileTree{Visible: true, Status: fileTreeLoading, Generation: 9}
	f.scene.chrome[generated.OPGuiFileTree] = protocol.ChromePayload{Tree: loading}
	ui.update(&f, loading)
	action.Emit("clicked")
	close.Emit("clicked")
	if len(packets) != 7 || ui.list.FirstChild() == nil || ui.list.FirstChild().(*gtk.ListBoxRow).Child().(*gtk.Label).Text() != "Loading files…" {
		t.Fatal("loading retained stale empty action or failed to present state")
	}
	failure := protocol.FileTree{Visible: true, Status: fileTreeError, Generation: 9, Error: "Folder unavailable"}
	f.scene.chrome[generated.OPGuiFileTree] = protocol.ChromePayload{Tree: failure}
	ui.update(&f, failure)
	if ui.list.FirstChild().(*gtk.ListBoxRow).Child().(*gtk.Label).Text() != failure.Error {
		t.Fatal("file tree discarded authored error state")
	}
}
