package main

import (
	"bytes"
	"testing"

	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/getminga/minga/go/internal/frame"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

func gitStatusFixture() protocol.GitStatus {
	return protocol.GitStatus{PanelID: 0x1_0000_002a, CommitTargetID: 91, Branch: "topic", Entries: []protocol.GitStatusEntry{
		{Path: "lib/sharedλ.ex", Section: 1, Status: 1},
		{Path: "lib/sharedλ.ex", Section: 0, Status: 1},
		{Path: "new.txt", Section: 2, Status: 6},
		{Path: "conflict.txt", Section: 3, Status: 7},
	}, TerminalCursor: 3}
}

func TestGitStatusCommittedRowsAndHost(t *testing.T) {
	git := gitStatusFixture()
	rows := gitStatusRows(git)
	if len(rows) != 8 || rows[0].section != 3 || rows[2].section != 0 || rows[4].section != 1 || rows[6].section != 2 || rows[3].entry.Path != rows[5].entry.Path || rows[3].entry.Section == rows[5].entry.Section {
		t.Fatalf("wrong committed rank/section identities: %+v", rows)
	}
	git.TerminalCollapsed = 1
	rows = gitStatusRows(git)
	if len(rows) != 7 || !rows[2].collapsed || rows[3].section != 1 || rows[4].entry.Section != 1 {
		t.Fatalf("collapsed rows do not match BEAM ranks: %+v", rows)
	}
	var f frontend
	sidebars := treeSidebar()
	sidebars.Sidebars.ActiveID = "git"
	candidate := &frame.Candidate{Keyframe: true, Commands: []protocol.Command{
		{Kind: protocol.CommandChrome, Chrome: sidebars},
		{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{Opcode: generated.OPGuiGitStatus, Git: git}},
		{Kind: protocol.CommandChrome, Chrome: treePayload(7, "opaque:a")},
	}}
	next, err := f.prepareScene(candidate)
	if err != nil {
		t.Fatal(err)
	}
	if item, got, ok := activeGitStatus(next); !ok || item.ID != "git" || got.PanelID != git.PanelID {
		t.Fatalf("Git payload not retained: %+v %+v %t", item, got, ok)
	}
	if _, _, ok := activeFileTree(next); ok {
		t.Fatal("two active sidebar children")
	}
	f.scene = next
	next, err = f.prepareScene(&frame.Candidate{Keyframe: true, Commands: []protocol.Command{{Kind: protocol.CommandChrome, Chrome: sidebars}}})
	if err != nil {
		t.Fatal(err)
	}
	if _, _, ok := activeGitStatus(next); ok {
		t.Fatal("reset retained old Git snapshot")
	}
	if _, _, ok := activeGitStatus(f.scene); !ok {
		t.Fatal("preparing reset changed committed scene")
	}
}

func TestGitStatusCleanSelectionComesFromAuthoredActions(t *testing.T) {
	git := protocol.GitStatus{PanelID: 9, TerminalCursor: 99, Empty: &generated.EmptyList{Title: "Nothing to commit", Selected: 1, Actions: []generated.EmptyListAction{{ID: "pull", Label: "Pull"}, {ID: "fetch", Label: "Fetch"}}}}
	rows := gitStatusRows(git)
	if len(rows) != 2 || rows[gitSelectedRank(git)].action.ID != "fetch" {
		t.Fatalf("wrong authored clean selection: %+v", rows)
	}
	git.RepoState = 2
	if rows := gitStatusRows(git); len(rows) != 0 {
		t.Fatalf("loading rendered stale actions: %+v", rows)
	}
}

func TestNativeGitStatusPresenter(t *testing.T) {
	if !nativeGTKTest(t) {
		return
	}
	var packets [][]byte
	f := frontend{send: func(packet []byte) bool { packets = append(packets, packet); return true }}
	git := gitStatusFixture()
	git.Ahead, git.Behind, git.StashCount, git.Syncing = 2, 1, 3, true
	sidebars := treeSidebar()
	sidebars.Sidebars.ActiveID = "git"
	f.scene.chrome = map[byte]protocol.ChromePayload{
		generated.OPGuiSidebars:   sidebars,
		generated.OPGuiGitStatus:  {Git: git},
		generated.OPGuiFocusOwner: {FocusOwner: generated.GuiFocusOwnerFields{Surface: gitStatusSurface}},
	}
	ui := f.newGitStatus("git")
	f.gitSidebar = ui
	ui.update(&f, git)
	if text := ui.header.LastChild().(*gtk.Label).Text(); text != "topic · Syncing… · Ahead 2 · Behind 1 · Stashes 3" {
		t.Fatalf("native header dropped committed repository facts: %q", text)
	}
	staged, changed := ui.rows[3], ui.rows[5]
	if ui.selected != staged.row || ui.list.SelectedRow().Index() != 3 {
		t.Fatal("native selection did not follow committed rank")
	}
	// Native button activation captures the nonselected working-tree row.
	changed.row.Child().(*gtk.Box).FirstChild().(*gtk.Button).Emit("clicked")
	want := protocol.EncodeGUIGitOpenDiff(git.PanelID, changed.model.entry.Path, 1)
	if len(packets) != 1 || !bytes.Equal(packets[0], want) {
		t.Fatalf("wrong native primary packet: %x", packets)
	}
	ui.fileAction(&f, staged, "Unstage")
	ui.fileAction(&f, changed, "Stage")
	ui.fileAction(&f, changed, "Discard changes")
	if len(packets) != 4 || !bytes.Equal(packets[1], protocol.EncodeGUIGitUnstageFile(git.PanelID, staged.model.entry.Path, 0)) || !bytes.Equal(packets[2], protocol.EncodeGUIGitStageFile(git.PanelID, changed.model.entry.Path, 1)) || !bytes.Equal(packets[3], protocol.EncodeGUIExecuteCommand("git_status_discard_request:4294967338:1:lib/sharedλ.ex")) {
		t.Fatalf("actions did not name exact rows or sent immediate discard: %x", packets)
	}
	git.TerminalCursor = 5
	f.scene.chrome[generated.OPGuiGitStatus] = protocol.ChromePayload{Git: git}
	ui.update(&f, git)
	if ui.selected != changed.row || ui.rows[3] != staged {
		t.Fatal("selection-only update replaced live row widgets")
	}
	f.scene.chrome[generated.OPGuiMinibuffer] = protocol.ChromePayload{Mini: protocol.Minibuffer{Visible: true, Mode: reviewConfirmationMode}}
	ui.fileAction(&f, changed, "Stage")
	delete(f.scene.chrome, generated.OPGuiMinibuffer)
	git.PanelID++ // identical visible rows, new authority
	f.scene.chrome[generated.OPGuiGitStatus] = protocol.ChromePayload{Git: git}
	ui.update(&f, git)
	ui.fileAction(&f, changed, "Discard changes")
	changed.row.Child().(*gtk.Box).FirstChild().(*gtk.Button).Emit("clicked")
	if len(packets) != 4 || ui.rows[5] == changed {
		t.Fatalf("modal or retired native control activated replacement: %x", packets)
	}
	ui.fileAction(&f, ui.rows[5], "Open file")
	if len(packets) != 5 || !bytes.Equal(packets[4], protocol.EncodeGUIGitOpenFile(git.PanelID, changed.model.entry.Path, 1)) {
		t.Fatalf("replacement exact open: %x", packets)
	}
	// A clean action is authored and panel-scoped, not a local Git command.
	git.Entries = nil
	git.PanelID++
	git.Empty = &generated.EmptyList{Title: "Nothing to commit", Actions: []generated.EmptyListAction{{ID: "git_status_fetch", Label: "Fetch updates"}}}
	f.scene.chrome[generated.OPGuiGitStatus] = protocol.ChromePayload{Git: git}
	ui.update(&f, git)
	ui.rows[0].row.Child().(*gtk.Button).Emit("clicked")
	if len(packets) != 6 || !bytes.Equal(packets[5], protocol.EncodeGUIExecuteCommand("git_status_clean_action:4294967340:git_status_fetch")) {
		t.Fatalf("clean action not scoped: %x", packets)
	}
	git.RepoState = 2
	f.scene.chrome[generated.OPGuiGitStatus] = protocol.ChromePayload{Git: git}
	ui.update(&f, git)
	if len(ui.rows) != 0 || ui.details.FirstChild().(*gtk.Label).Text() != "Loading Git status…" {
		t.Fatal("loading did not retire previous clean actions")
	}
	git.RepoState = 1
	f.scene.chrome[generated.OPGuiGitStatus] = protocol.ChromePayload{Git: git}
	ui.update(&f, git)
	if len(ui.rows) != 0 || ui.details.FirstChild().(*gtk.Label).Text() != "Not a Git repository" {
		t.Fatal("not-repository state retained loading or stale rows")
	}
	git.RepoState = 0
	git.Toast = protocol.GitToast{Visible: true, Action: 1, ID: 61, Message: "Remote rejected"}
	f.scene.chrome[generated.OPGuiGitStatus] = protocol.ChromePayload{Git: git}
	ui.update(&f, git)
	oldRetry := ui.header.LastChild().(*gtk.Button)
	oldRetry.Emit("clicked")
	if len(packets) != 7 || !bytes.Equal(packets[6], protocol.EncodeGUIGitPullAndRetry(61)) {
		t.Fatalf("retry did not name the offered toast: %x", packets)
	}
	git.Toast.ID++
	f.scene.chrome[generated.OPGuiGitStatus] = protocol.ChromePayload{Git: git}
	ui.update(&f, git)
	oldRetry.Emit("clicked")
	ui.header.LastChild().(*gtk.Button).Emit("clicked")
	if len(packets) != 8 || !bytes.Equal(packets[7], protocol.EncodeGUIGitPullAndRetry(62)) {
		t.Fatalf("retired retry could activate replacement: %x", packets)
	}
}

func TestCleanGitNativeInspectionUsesCommittedActions(t *testing.T) {
	if !nativeGTKTest(t) {
		return
	}
	var packets [][]byte
	f := frontend{send: func(packet []byte) bool { packets = append(packets, packet); return true }}
	sidebars := treeSidebar()
	sidebars.Sidebars.ActiveID = "git"
	git := protocol.GitStatus{PanelID: 42, Branch: "main", Empty: &generated.EmptyList{
		Glyph: "●", Title: "Nothing to commit on main.", Why: "Up to date with its upstream.",
		Selected: 1,
		Actions: []generated.EmptyListAction{
			{ID: "git_log", Key: "L", Label: "Show log"},
			{ID: "git_blame_line", Key: "B", Label: "Blame line"},
		},
	}}
	f.scene.chrome = map[byte]protocol.ChromePayload{
		generated.OPGuiSidebars:  sidebars,
		generated.OPGuiGitStatus: {Git: git},
	}
	ui := f.newGitStatus("git")
	f.gitSidebar = ui
	ui.update(&f, git)
	if ui.selected != ui.rows[1].row || ui.details.LastChild().(*gtk.Label).Text() != git.Empty.Why {
		t.Fatal("native clean status lost authored reason or selection")
	}
	log := ui.rows[0]
	log.row.Child().(*gtk.Button).Emit("clicked")
	git.PanelID++
	f.scene.chrome[generated.OPGuiGitStatus] = protocol.ChromePayload{Git: git}
	ui.update(&f, git)
	log.row.Child().(*gtk.Button).Emit("clicked")
	ui.rows[1].row.Child().(*gtk.Button).Emit("clicked")
	if len(packets) != 2 || !bytes.Equal(packets[0], protocol.EncodeGUIExecuteCommand("git_status_clean_action:42:git_log")) || !bytes.Equal(packets[1], protocol.EncodeGUIExecuteCommand("git_status_clean_action:43:git_blame_line")) {
		t.Fatalf("clean history actions lost exact panel identity: %x", packets)
	}
}

func TestNativeGitStatusSectionHeaderClick(t *testing.T) {
	if !nativeGTKTest(t) {
		return
	}
	var packets [][]byte
	git := gitStatusFixture()
	sidebars := treeSidebar()
	sidebars.Sidebars.ActiveID = "git"
	f := frontend{
		send: func(packet []byte) bool { packets = append(packets, packet); return true },
		scene: scene{chrome: map[byte]protocol.ChromePayload{
			generated.OPGuiSidebars:   sidebars,
			generated.OPGuiGitStatus:  {Git: git},
			generated.OPGuiFocusOwner: {FocusOwner: generated.GuiFocusOwnerFields{Surface: gitStatusSurface}},
		}},
	}
	ui := f.newGitStatus("git")
	f.gitSidebar = ui
	ui.update(&f, git)
	header := ui.rows[4].row.Child().(*gtk.Button)
	want := protocol.EncodeGUIExecuteCommand("git_status_toggle_section:4294967338:1")
	header.Emit("clicked")
	if len(packets) != 1 || !bytes.Equal(packets[0], want) || len(ui.rows) != 8 || ui.model.TerminalCollapsed != 0 {
		t.Fatalf("header click did not request exact BEAM toggle without local collapse: %x", packets)
	}
	f.scene.chrome[generated.OPGuiMinibuffer] = protocol.ChromePayload{Mini: protocol.Minibuffer{Visible: true, Mode: reviewConfirmationMode}}
	header.Emit("clicked")
	delete(f.scene.chrome, generated.OPGuiMinibuffer)
	git.TerminalCollapsed, git.TerminalCursor = 2, 4
	f.scene.chrome[generated.OPGuiGitStatus] = protocol.ChromePayload{Git: git}
	ui.update(&f, git)
	header.Emit("clicked")
	current := ui.rows[4].row.Child().(*gtk.Button)
	if len(packets) != 1 || len(ui.rows) != 7 || ui.selected != ui.rows[4].row {
		t.Fatalf("modal or retired header toggled, or committed collapse was not rendered: %x", packets)
	}
	current.Emit("clicked")
	if len(packets) != 2 || !bytes.Equal(packets[1], want) || len(ui.rows) != 7 {
		t.Fatalf("collapsed header did not request exact expansion: %x", packets)
	}
	f.gitSidebar = nil
	current.Emit("clicked")
	f.gitSidebar = ui
	git.PanelID++
	f.scene.chrome[generated.OPGuiGitStatus] = protocol.ChromePayload{Git: git}
	current.Emit("clicked")
	if len(packets) != 2 {
		t.Fatalf("retired view or stale panel toggled a replacement: %x", packets)
	}
}
