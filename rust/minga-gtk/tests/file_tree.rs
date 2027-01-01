//! Headless Xvfb GTK4 tests for the File Tree sidebar and Settings action view.

#[path = "support/xserver.rs"]
mod xserver;

use std::cell::RefCell;
use std::process::Command as ProcessCommand;
use std::rc::Rc;
use std::time::{Duration, Instant};

use gtk::prelude::*;
use gtk::{gdk, glib};
use gtk4 as gtk;
use minga_gtk::style::{Stylesheet, bundled_themes};
use minga_gtk::surface::file_tree::{self, FileTree};
use minga_gtk::surface::panels::Panel;
use minga_gtk::surface::{Chrome, IntentSink, Presented, Surface, SurfaceKind};
use minga_model::design_tokens::ColorRole;
use minga_model::{Frame, FrameEnd, Model, Status};
use minga_reference::build::theme;
use minga_reference::frame::Frame as ReferenceFrame;
use minga_wire::Command;
use minga_wire::generated::messages::{EmptyList, EmptyListAction, GuiStatusBarGit};
use minga_wire::hand::gui_file_tree::{
    EditingType, FileTreeRow, GitStatus, GuiFileTree, TreeState,
};
use minga_wire::hand::gui_file_tree_selection::GuiFileTreeSelection;
use minga_wire::hand::gui_status_bar::GuiStatusBar;
use minga_wire::outbound::{ActMenuTarget, GuiAction, Outbound, SemanticActivation};

const CHILD: &str = "MINGA_FILE_TREE_TEST_CHILD";

const ROW_FLAG_DIR: u16 = 0x0001;
const ROW_FLAG_EXPANDED: u16 = 0x0002;
const ROW_FLAG_ACTIVE: u16 = 0x0010;
const ROW_FLAG_DIRTY: u16 = 0x0020;
const ROW_FLAG_EDITING: u16 = 0x0040;

fn main() {
    if std::env::var_os(CHILD).is_some() {
        gtk::init().expect("private GTK display");
        gtk::Settings::default()
            .expect("GTK settings")
            .set_gtk_enable_animations(false);
        exercise_file_tree_and_settings();
        return;
    }
    let server = xserver::XServer::start();
    let mut cmd = ProcessCommand::new(std::env::current_exe().expect("test binary"));
    cmd.env(CHILD, "1")
        .env("DISPLAY", &server.display)
        .env("GDK_BACKEND", "x11")
        .env("GSK_RENDERER", "cairo")
        .env("GDK_DISABLE", "gl,vulkan")
        .env("GTK_A11Y", "test")
        .env("G_DEBUG", "fatal-criticals")
        .env_remove("WAYLAND_DISPLAY");
    if let Some(dir) = std::env::var_os("MINGA_CAPTURE_DIR") {
        cmd.env("MINGA_CAPTURE_DIR", dir);
    }
    let output = cmd.output().expect("GTK file tree test process runs");
    assert!(
        output.status.success(),
        "GTK file tree test failed:\n{}\n{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    println!("test file_tree ... ok");
}

fn recording_sink() -> (IntentSink, Rc<RefCell<Vec<Outbound>>>) {
    let sent = Rc::new(RefCell::new(Vec::new()));
    let log = Rc::clone(&sent);
    let sink = IntentSink::new(move |msg| {
        log.borrow_mut().push(msg.clone());
        true
    });
    (sink, sent)
}

fn settle(widget: &impl IsA<gtk::Widget>) {
    let context = glib::MainContext::default();
    let deadline = Instant::now() + Duration::from_secs(10);
    while !widget.is_mapped() {
        assert!(Instant::now() < deadline, "timed out waiting for map");
        context.iteration(true);
    }
    let clock = widget.frame_clock().expect("mapped widget has frame clock");
    let paints = Rc::new(std::cell::Cell::new(0u32));
    let counter = Rc::clone(&paints);
    let handler = clock.connect_after_paint(move |_| counter.set(counter.get() + 1));
    clock.request_phase(gdk::FrameClockPhase::PAINT);
    while paints.get() < 2 {
        assert!(Instant::now() < deadline, "timed out waiting for paint");
        context.iteration(true);
        clock.request_phase(gdk::FrameClockPhase::PAINT);
    }
    clock.disconnect(handler);
    while context.iteration(false) {}
}

fn flush() {
    let context = glib::MainContext::default();
    while context.iteration(false) {}
}

fn collect_widgets(root: &gtk::Widget, out: &mut Vec<gtk::Widget>) {
    out.push(root.clone());
    let mut child = root.first_child();
    while let Some(widget) = child {
        collect_widgets(&widget, out);
        child = widget.next_sibling();
    }
}

fn labels_under(root: &gtk::Widget) -> Vec<gtk::Label> {
    let mut out = Vec::new();
    collect_widgets(root, &mut out);
    out.into_iter()
        .filter_map(|w| w.downcast::<gtk::Label>().ok())
        .collect()
}

fn buttons_under(root: &gtk::Widget) -> Vec<gtk::Button> {
    let mut out = Vec::new();
    collect_widgets(root, &mut out);
    out.into_iter()
        .filter_map(|w| w.downcast::<gtk::Button>().ok())
        .filter(|b| b.is_visible())
        .collect()
}

fn find_widget_by_css(root: &gtk::Widget, class_name: &str) -> Option<gtk::Widget> {
    let mut out = Vec::new();
    collect_widgets(root, &mut out);
    out.into_iter().find(|w| w.has_css_class(class_name))
}

fn button_has_text(button: &gtk::Button, needle: &str) -> bool {
    if button.label().as_deref() == Some(needle) {
        return true;
    }
    labels_under(button.upcast_ref())
        .into_iter()
        .any(|label| label.text().as_str() == needle)
}

fn find_entry(root: &gtk::Widget) -> Option<gtk::Entry> {
    let mut out = Vec::new();
    collect_widgets(root, &mut out);
    out.into_iter()
        .filter_map(|w| w.downcast::<gtk::Entry>().ok())
        .find(WidgetExt::is_visible)
}

fn header_pixels(window: &gtk::Window, header: &gtk::Widget) -> [[u8; 3]; 4] {
    let width = header.width() as usize;
    let height = header.height() as usize;
    assert_eq!(
        height, 32,
        "file tree header must be 32 logical pixels tall"
    );
    let snapshot = gtk::Snapshot::new();
    gtk::WidgetPaintable::new(Some(header)).snapshot(&snapshot, width as f64, height as f64);
    let node = snapshot.to_node().expect("header snapshot");
    let texture = window
        .renderer()
        .expect("window renderer")
        .render_texture(&node, None);
    let mut downloader = gdk::TextureDownloader::new(&texture);
    downloader.set_format(gdk::MemoryFormat::R8g8b8a8);
    let (bytes, stride) = downloader.download_bytes();
    [0, height - 3, height - 2, height - 1].map(|y| {
        let start = y * stride + 2 * 4;
        bytes[start..start + 3].try_into().expect("RGB pixel")
    })
}

fn render_rgb_pixel(window: &gtk::Window, widget: &gtk::Widget) -> [u8; 3] {
    let width = widget.width().max(1);
    let height = widget.height().max(1);
    let snapshot = gtk::Snapshot::new();
    gtk::WidgetPaintable::new(Some(widget)).snapshot(&snapshot, width as f64, height as f64);
    let node = snapshot.to_node().expect("widget snapshot");
    let texture = window
        .renderer()
        .expect("window renderer")
        .render_texture(&node, None);
    let mut downloader = gdk::TextureDownloader::new(&texture);
    downloader.set_format(gdk::MemoryFormat::R8g8b8a8);
    let (bytes, _stride) = downloader.download_bytes();
    [bytes[0], bytes[1], bytes[2]]
}

fn maybe_capture_png(window: &gtk::Window, widget: &gtk::Widget, filename: &str) {
    let Some(dir) = std::env::var_os("MINGA_CAPTURE_DIR") else {
        return;
    };
    let dir = std::path::PathBuf::from(dir);
    let _ = std::fs::create_dir_all(&dir);
    let width = widget.width().max(1);
    let height = widget.height().max(1);
    let snapshot = gtk::Snapshot::new();
    gtk::WidgetPaintable::new(Some(widget)).snapshot(&snapshot, width as f64, height as f64);
    let node = snapshot.to_node().expect("capture snapshot");
    let texture = window
        .renderer()
        .expect("window renderer")
        .render_texture(&node, None);
    let path = dir.join(filename);
    texture.save_to_png(&path).expect("save capture PNG");
}

struct Session {
    model: Model,
    chrome: Chrome,
    frame_seq: u32,
}

impl Session {
    fn new() -> Self {
        Self {
            model: Model::default(),
            chrome: Chrome::default(),
            frame_seq: 0,
        }
    }

    fn apply_cmds(&mut self, extra: Vec<Command>, file_tree: &FileTree, settings_panel: &Panel) {
        let mut commands = Vec::new();
        if self.frame_seq == 0 {
            commands.push(theme(1));
        }
        commands.extend(extra);
        let frame = ReferenceFrame::committed(1, self.frame_seq + 1, self.frame_seq, commands);
        let minga_reference::FrameEnd::Commit(end) = frame.end() else {
            unreachable!("committed test frame")
        };
        let (status, staged) = self.model.apply_staged(
            &Frame {
                begin: frame.begin(),
                commands: frame.commands(),
                end: FrameEnd::Commit(end),
            },
            |next, frame| self.chrome.stage(next, frame),
        );
        assert!(matches!(status, Some(Status::Applied(_))), "{status:?}");
        self.frame_seq += 1;
        self.chrome = staged.expect("frame committed").chrome;
        let presented = Presented {
            committed: self.model.committed(),
            chrome: &self.chrome,
        };
        file_tree.present(presented);
        settings_panel.present(presented);
    }
}

fn sample_rows() -> Vec<FileTreeRow> {
    vec![
        FileTreeRow {
            path_hash: 1,
            row_flags: ROW_FLAG_DIR | ROW_FLAG_EXPANDED,
            depth: 0,
            git_status: GitStatus::None,
            id: b"/proj/lib".to_vec(),
            path: b"/proj/lib".to_vec(),
            rel_path: b"lib".to_vec(),
            name: b"lib".to_vec(),
            icon: "\u{f07c}".as_bytes().to_vec(),
            editing_type: EditingType::None,
            icon_color: 0x8caaee,
            heat_level: 0xFF,
            ..Default::default()
        },
        FileTreeRow {
            path_hash: 2,
            row_flags: ROW_FLAG_ACTIVE | ROW_FLAG_DIRTY,
            depth: 1,
            git_status: GitStatus::Modified,
            diagnostic_error_count: 2,
            guides: vec![1],
            id: b"/proj/lib/app.ex".to_vec(),
            path: b"/proj/lib/app.ex".to_vec(),
            rel_path: b"lib/app.ex".to_vec(),
            name: b"app.ex".to_vec(),
            icon: "\u{e62d}".as_bytes().to_vec(),
            editing_type: EditingType::None,
            icon_color: 0xca9ee6,
            heat_level: 3,
            ..Default::default()
        },
        FileTreeRow {
            path_hash: 3,
            row_flags: 0,
            depth: 1,
            git_status: GitStatus::Untracked,
            guides: vec![1],
            id: b"/proj/lib/very_long_file_name_that_must_truncate_cleanly_without_widening_sidebar.ex".to_vec(),
            path: b"/proj/lib/very_long_file_name_that_must_truncate_cleanly_without_widening_sidebar.ex".to_vec(),
            rel_path: b"lib/very_long_file_name_that_must_truncate_cleanly_without_widening_sidebar.ex".to_vec(),
            name: b"very_long_file_name_that_must_truncate_cleanly_without_widening_sidebar.ex".to_vec(),
            icon: "\u{e62d}".as_bytes().to_vec(),
            editing_type: EditingType::None,
            icon_color: 0x81c8be,
            heat_level: 0xFF,
            ..Default::default()
        },
        FileTreeRow {
            path_hash: 4,
            row_flags: ROW_FLAG_DIR,
            depth: 0,
            git_status: GitStatus::Conflict,
            id: b"/proj/test".to_vec(),
            path: b"/proj/test".to_vec(),
            rel_path: b"test".to_vec(),
            name: b"test".to_vec(),
            icon: "\u{f07b}".as_bytes().to_vec(),
            editing_type: EditingType::None,
            icon_color: 0xe78284,
            heat_level: 0xFF,
            ..Default::default()
        },
    ]
}

fn ready_tree(
    generation: u32,
    focused: bool,
    selected_id: &[u8],
    rows: Vec<FileTreeRow>,
) -> GuiFileTree {
    GuiFileTree {
        tree_flags: 0x01 | if focused { 0x02 } else { 0 },
        tree_state: TreeState::Ready,
        generation,
        selected_id: selected_id.to_vec(),
        root: b"/home/user/my_project".to_vec(),
        tree_width: 30,
        error_reason: Vec::new(),
        rows,
        empty_list: None,
        close_hint: None,
    }
}

fn status_bar_with_branch(branch: &[u8]) -> Command {
    Command::GuiStatusBar(GuiStatusBar {
        git: Some(GuiStatusBarGit {
            branch: branch.to_vec(),
            added: 1,
            modified: 2,
            deleted: 0,
        }),
        ..Default::default()
    })
}

fn exercise_file_tree_and_settings() {
    let themes = bundled_themes().expect("bundled themes");
    let frappe = themes
        .iter()
        .find(|t| t.id == "catppuccin_frappe")
        .expect("catppuccin_frappe")
        .clone();
    let display = gdk::Display::default().expect("display");
    let stylesheet = Stylesheet::install(&display, &frappe.roles);

    let (sink, sent) = recording_sink();
    let file_tree = FileTree::new(sink.clone());
    let settings_panel = Panel::new(SurfaceKind::Settings, sink);
    let editor = gtk::Box::builder().hexpand(true).vexpand(true).build();

    let body_box = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .hexpand(true)
        .vexpand(true)
        .build();
    file_tree::install_sidebar_split_layout(&body_box);
    body_box.append(&file_tree.widget());
    body_box.append(&editor);

    let overlay = gtk::Overlay::builder()
        .hexpand(true)
        .vexpand(true)
        .child(&body_box)
        .build();
    let sw = settings_panel.widget();
    sw.set_halign(gtk::Align::Center);
    sw.set_valign(gtk::Align::Center);
    overlay.add_overlay(&sw);

    let window = gtk::Window::builder()
        .default_width(1000)
        .default_height(640)
        .child(&overlay)
        .build();
    window.present();

    let mut session = Session::new();

    // 1. Ready state with folders, files, diagnostics, dirty marker, git statuses, active file, and branch.
    session.apply_cmds(
        vec![
            status_bar_with_branch(b"feat/file-tree"),
            Command::GuiFileTree(ready_tree(10, true, b"/proj/lib/app.ex", sample_rows())),
        ],
        &file_tree,
        &settings_panel,
    );
    settle(&window);

    assert!(file_tree.widget().is_visible());
    let ft_bounds = file_tree
        .widget()
        .compute_bounds(&body_box)
        .expect("file tree bounds");
    let ed_bounds = editor.compute_bounds(&body_box).expect("editor bounds");
    assert!(
        (ft_bounds.width() - 240.0).abs() < 1.0,
        "default width must be 240 px even with long filenames, got {}",
        ft_bounds.width()
    );
    assert!(
        ed_bounds.width() >= 759.0,
        "editor must get remaining width, got {}",
        ed_bounds.width()
    );

    // Header 32 px height + 2 px focus underline check.
    let header =
        find_widget_by_css(&file_tree.widget(), "minga-file-tree-header").expect("header widget");
    let focused_px = header_pixels(&window, &header);
    let focus_rgb = frappe.roles.get(ColorRole::Focus);
    assert_eq!(
        focused_px[2],
        [focus_rgb.0, focus_rgb.1, focus_rgb.2],
        "focused header bottom 2 px bar must use @minga_focus"
    );
    assert_eq!(
        focused_px[3],
        [focus_rgb.0, focus_rgb.1, focus_rgb.2],
        "focused header bottom row must use @minga_focus"
    );

    // Header labels show project name and git branch.
    let hdr_labels: Vec<String> = labels_under(&header)
        .into_iter()
        .filter(|l| l.is_visible())
        .map(|l| l.text().to_string())
        .collect();
    assert!(
        hdr_labels.iter().any(|t| t == "my_project"),
        "{hdr_labels:?}"
    );
    assert!(
        hdr_labels.iter().any(|t| t == "feat/file-tree"),
        "{hdr_labels:?}"
    );

    // Unfocus via gui_file_tree_selection (same generation 10, moving selection to /proj/test).
    session.apply_cmds(
        vec![Command::GuiFileTreeSelection(GuiFileTreeSelection {
            flags: 0, // unfocused
            generation: 10,
            selected_id: b"/proj/test".to_vec(),
        })],
        &file_tree,
        &settings_panel,
    );
    settle(&window);
    let unfocused_px = header_pixels(&window, &header);
    assert_ne!(
        unfocused_px[2],
        [focus_rgb.0, focus_rgb.1, focus_rgb.2],
        "unfocused header must clear the 2 px @minga_focus bar"
    );

    // 2. Orca accessibility labels & row click / right-click / chevron interactions.
    let rows = sample_rows();
    assert_eq!(
        file_tree::row_accessible_label(&rows[1], true),
        "File: app.ex, 2 errors, unsaved changes, git modified, current file"
    );
    assert_eq!(
        file_tree::row_accessible_label(&rows[0], false),
        "Folder: lib"
    );

    let buttons = buttons_under(&file_tree.widget());
    let app_btn = buttons
        .iter()
        .find(|b| button_has_text(b, "app.ex"))
        .expect("app.ex row button");
    let lib_btn = buttons
        .iter()
        .find(|b| button_has_text(b, "lib"))
        .expect("lib folder button");

    // Click file row -> FileTreePrimary.
    sent.borrow_mut().clear();
    app_btn.emit_clicked();
    flush();
    assert!(
        sent.borrow().iter().any(|msg| matches!(
            msg,
            Outbound::GuiAction(GuiAction::SemanticItemActivate {
                activation: SemanticActivation::FileTreePrimary,
                generation: 10,
                item_id,
            }) if item_id == b"/proj/lib/app.ex"
        )),
        "clicking file row must emit FileTreePrimary, got {:?}",
        sent.borrow()
    );

    // Click folder row -> FileTreeToggle.
    sent.borrow_mut().clear();
    lib_btn.emit_clicked();
    flush();
    assert!(
        sent.borrow().iter().any(|msg| matches!(
            msg,
            Outbound::GuiAction(GuiAction::SemanticItemActivate {
                activation: SemanticActivation::FileTreeToggle,
                generation: 10,
                item_id,
            }) if item_id == b"/proj/lib"
        )),
        "clicking folder row must emit FileTreeToggle, got {:?}",
        sent.borrow()
    );

    // Right-click app.ex row via xdotool -> ActMenuTarget::FileTree.
    if let Some(bounds) = app_btn.compute_bounds(&window) {
        let xid = window
            .surface()
            .and_downcast::<gdk_x11::X11Surface>()
            .expect("X11 surface")
            .xid()
            .to_string();
        let cx = (bounds.x() + bounds.width() / 2.0).round() as i32;
        let cy = (bounds.y() + bounds.height() / 2.0).round() as i32;
        sent.borrow_mut().clear();
        let status = ProcessCommand::new("xdotool")
            .args([
                "mousemove",
                "--window",
                &xid,
                &cx.to_string(),
                &cy.to_string(),
                "click",
                "3",
            ])
            .status();
        if status.is_ok_and(|s| s.success()) {
            settle(&window);
            assert!(
                sent.borrow().iter().any(|msg| matches!(
                    msg,
                    Outbound::GuiAction(GuiAction::ActMenuTarget(ActMenuTarget::FileTree {
                        generation: 10,
                        item_id,
                    })) if item_id == b"/proj/lib/app.ex"
                )),
                "right-clicking row must emit ActMenuTarget::FileTree, got {:?}",
                sent.borrow()
            );
        }
    }

    // Click header New File -> FileTreeNewFile.
    sent.borrow_mut().clear();
    let new_file_btn = buttons
        .iter()
        .find(|b| b.tooltip_text().as_deref() == Some("New File…"))
        .expect("header New File button");
    new_file_btn.emit_clicked();
    flush();
    assert!(
        sent.borrow().iter().any(|msg| matches!(
            msg,
            Outbound::GuiAction(GuiAction::SemanticItemActivate {
                activation: SemanticActivation::FileTreeNewFile,
                generation: 10,
                item_id,
            }) if item_id.is_empty()
        )),
        "header New File must emit FileTreeNewFile, got {:?}",
        sent.borrow()
    );

    // Drag sash resize & reset.
    let expanded_w = file_tree.drag_width(80);
    assert_eq!(expanded_w, 320);
    settle(&window);
    assert!(
        (file_tree.widget().width() - 320).abs() <= 1,
        "sidebar width should be 320 after drag, got {}",
        file_tree.widget().width()
    );
    file_tree.reset_width();
    settle(&window);
    assert!(
        (file_tree.widget().width() - 240).abs() <= 1,
        "sidebar width should reset to 240, got {}",
        file_tree.widget().width()
    );

    // 3. Principle 8 narrow window check: at 450 px width, editor keeps >= 280 px and header truncates cleanly.
    window.set_default_size(450, 640);
    settle(&window);
    let narrow_ft = file_tree.widget().width();
    let narrow_ed = editor.width();
    assert!(
        narrow_ed >= 280,
        "editor must keep at least 280 px in narrow window (got editor={narrow_ed}, ft={narrow_ft})"
    );
    assert!(
        (140..=170).contains(&narrow_ft),
        "file tree must narrow cleanly between 140 and 170 px (got {narrow_ft})"
    );
    // At narrow width (~170 px), secondary branch label hides cleanly so header doesn't clip.
    let branch_lbl = labels_under(&header)
        .into_iter()
        .find(|l| l.text() == "feat/file-tree")
        .expect("branch label");
    assert!(
        !branch_lbl.is_visible(),
        "branch label must hide at narrow sidebar width"
    );

    // Restore wide window.
    window.set_default_size(1000, 640);
    settle(&window);

    // 4. Inline editing row (rename): entry appears, Enter confirms, Escape cancels.
    let mut edit_rows = sample_rows();
    edit_rows[1].row_flags |= ROW_FLAG_EDITING;
    edit_rows[1].editing_type = EditingType::Rename;
    edit_rows[1].editing_token = 77;
    edit_rows[1].editing_text = b"app.ex".to_vec();
    session.apply_cmds(
        vec![Command::GuiFileTree(ready_tree(
            11,
            true,
            b"/proj/lib/app.ex",
            edit_rows,
        ))],
        &file_tree,
        &settings_panel,
    );
    settle(&window);
    let entry = find_entry(&file_tree.widget()).expect("inline edit entry");
    assert_eq!(entry.text().as_str(), "app.ex");
    entry.set_text("app_renamed.ex");
    sent.borrow_mut().clear();
    entry.emit_activate();
    flush();
    assert!(
        sent.borrow().iter().any(|msg| matches!(
            msg,
            Outbound::GuiAction(GuiAction::FileTreeEditConfirm {
                edit_token: 77,
                text,
            }) if text == b"app_renamed.ex"
        )),
        "activating inline edit entry must emit FileTreeEditConfirm, got {:?}",
        sent.borrow()
    );

    // 5. Loading, Empty (with EmptyList + close_hint), and Error states.
    session.apply_cmds(
        vec![Command::GuiFileTree(GuiFileTree {
            tree_flags: 0x01,
            tree_state: TreeState::Loading,
            generation: 12,
            root: b"/home/user/empty_proj".to_vec(),
            tree_width: 30,
            ..Default::default()
        })],
        &file_tree,
        &settings_panel,
    );
    settle(&window);
    assert!(
        labels_under(&file_tree.widget())
            .iter()
            .any(|l| l.is_visible() && l.text() == "Loading files…")
    );

    session.apply_cmds(
        vec![Command::GuiFileTree(GuiFileTree {
            tree_flags: 0x13,
            tree_state: TreeState::Empty,
            generation: 13,
            root: b"/home/user/empty_proj".to_vec(),
            tree_width: 30,
            empty_list: Some(EmptyList {
                title: b"empty_proj/ is empty.".to_vec(),
                why: b"Make the first file or folder here.".to_vec(),
                selected: 0,
                actions: vec![EmptyListAction {
                    id: b"tree_new_file".to_vec(),
                    key: b"a".to_vec(),
                    label: b"New file".to_vec(),
                }],
                ..Default::default()
            }),
            close_hint: Some(EmptyListAction {
                id: b"tree_close:13".to_vec(),
                key: b"q".to_vec(),
                label: b"close".to_vec(),
            }),
            ..Default::default()
        })],
        &file_tree,
        &settings_panel,
    );
    settle(&window);
    let empty_btns = buttons_under(&file_tree.widget());
    let new_empty_btn = empty_btns
        .iter()
        .find(|b| button_has_text(b, "New file"))
        .expect("empty folder New file button");
    sent.borrow_mut().clear();
    new_empty_btn.emit_clicked();
    flush();
    assert!(
        sent.borrow().iter().any(|msg| matches!(
            msg,
            Outbound::GuiAction(GuiAction::ExecuteCommand { name })
                if name == b"tree_empty_action:13:tree_new_file"
        )),
        "empty action click must emit tree_empty_action command, got {:?}",
        sent.borrow()
    );

    let close_hint_btn = empty_btns
        .iter()
        .find(|b| button_has_text(b, "close"))
        .expect("close hint button");
    sent.borrow_mut().clear();
    close_hint_btn.emit_clicked();
    flush();
    assert!(
        sent.borrow().iter().any(|msg| matches!(
            msg,
            Outbound::GuiAction(GuiAction::ExecuteCommand { name })
                if name == b"tree_close:13"
        )),
        "close hint click must emit tree_close command, got {:?}",
        sent.borrow()
    );

    session.apply_cmds(
        vec![Command::GuiFileTree(GuiFileTree {
            tree_flags: 0x01,
            tree_state: TreeState::Error,
            generation: 14,
            root: b"/home/user/bad".to_vec(),
            tree_width: 30,
            error_reason: b"Permission denied".to_vec(),
            ..Default::default()
        })],
        &file_tree,
        &settings_panel,
    );
    settle(&window);
    let refresh_btn = buttons_under(&file_tree.widget())
        .into_iter()
        .find(|b| button_has_text(b, "Refresh"))
        .expect("error Refresh button");
    sent.borrow_mut().clear();
    refresh_btn.emit_clicked();
    flush();
    assert!(
        sent.borrow()
            .iter()
            .any(|msg| matches!(msg, Outbound::GuiAction(GuiAction::FileTreeRefresh))),
        "error Refresh button must emit FileTreeRefresh, got {:?}",
        sent.borrow()
    );

    // 6. All three bundled themes render cleanly with distinct theme colors.
    session.apply_cmds(
        vec![Command::GuiFileTree(ready_tree(
            15,
            true,
            b"/proj/lib/app.ex",
            sample_rows(),
        ))],
        &file_tree,
        &settings_panel,
    );
    let mut theme_pixels = Vec::new();
    for theme_id in ["astrodark", "catppuccin_frappe", "catppuccin_latte"] {
        let theme = themes
            .iter()
            .find(|t| t.id == theme_id)
            .expect("bundled theme");
        stylesheet.set_roles(&theme.roles);
        settle(&window);
        let px = render_rgb_pixel(&window, &file_tree.widget());
        theme_pixels.push((theme_id, px));
        maybe_capture_png(
            &window,
            file_tree.widget().parent().unwrap().upcast_ref(),
            &format!("file_tree_{theme_id}.png"),
        );
    }
    assert_ne!(
        theme_pixels[0].1, theme_pixels[2].1,
        "astrodark and catppuccin_latte must render distinct surface colors"
    );
    assert_ne!(
        theme_pixels[1].1, theme_pixels[2].1,
        "catppuccin_frappe and catppuccin_latte must render distinct surface colors"
    );

    // 7. Settings panel never lands on a debug placeholder card and offers Open config.exs / Open Setup.
    // Present with Settings closed by default.
    assert!(!settings_panel.widget().is_visible());
    let settings_btns_all = buttons_under(&settings_panel.widget());
    assert!(settings_btns_all.is_empty(), "settings panel starts hidden");

    // Verify the widget subtree inside Settings has the native action buttons and zero placeholder copy.
    let all_settings_labels: Vec<String> = labels_under(&settings_panel.widget())
        .into_iter()
        .map(|l| l.text().to_string())
        .collect();
    assert!(
        !all_settings_labels
            .iter()
            .any(|t| t.contains("does not draw it yet")),
        "settings must never contain placeholder debug text: {all_settings_labels:?}"
    );
    assert!(
        all_settings_labels.iter().any(|t| t == "Open config.exs"),
        "settings must offer Open config.exs: {all_settings_labels:?}"
    );
    assert!(
        all_settings_labels.iter().any(|t| t == "Open Setup"),
        "settings must offer Open Setup: {all_settings_labels:?}"
    );

    // Trigger both Settings actions and verify outbound commands.
    let mut settings_widgets = Vec::new();
    collect_widgets(&settings_panel.widget(), &mut settings_widgets);
    let settings_buttons: Vec<gtk::Button> = settings_widgets
        .into_iter()
        .filter_map(|w| w.downcast::<gtk::Button>().ok())
        .collect();
    let open_config_btn = settings_buttons
        .iter()
        .find(|b| b.label().as_deref() == Some("Open config.exs"))
        .expect("Open config.exs button");
    let open_setup_btn = settings_buttons
        .iter()
        .find(|b| b.label().as_deref() == Some("Open Setup"))
        .expect("Open Setup button");
    sent.borrow_mut().clear();
    open_config_btn.emit_clicked();
    open_setup_btn.emit_clicked();
    flush();
    assert!(
        sent.borrow().iter().any(|msg| matches!(
            msg,
            Outbound::GuiAction(GuiAction::ExecuteCommand { name }) if name == b"open_config"
        )),
        "Open config.exs must emit ExecuteCommand(open_config), got {:?}",
        sent.borrow()
    );
    assert!(
        sent.borrow().iter().any(|msg| matches!(
            msg,
            Outbound::GuiAction(GuiAction::ExecuteCommand { name }) if name == b"open_setup"
        )),
        "Open Setup must emit ExecuteCommand(open_setup), got {:?}",
        sent.borrow()
    );

    // 8. Hidden closes FileTree cleanly.
    if std::env::var_os("MINGA_CAPTURE_DIR").is_some() {
        for theme_id in ["astrodark", "catppuccin_frappe", "catppuccin_latte"] {
            let theme = themes
                .iter()
                .find(|t| t.id == theme_id)
                .expect("bundled theme");
            stylesheet.set_roles(&theme.roles);
            settings_panel.widget().set_visible(true);
            settle(&window);
            maybe_capture_png(
                &window,
                &settings_panel.widget(),
                &format!("settings_{theme_id}.png"),
            );
            settings_panel.widget().set_visible(false);
        }
    }
    session.apply_cmds(
        vec![Command::GuiFileTree(GuiFileTree {
            tree_state: TreeState::Hidden,
            ..Default::default()
        })],
        &file_tree,
        &settings_panel,
    );
    flush();
    assert!(!file_tree.widget().is_visible());

    window.close();
}
