//! Headless Xvfb GTK4 tests for Sidebar and Edit Timeline StructuredList surfaces.
//!
//! Covers:
//! 1. Leading horizontal sidebar placement reserves space beside the editor without overlapping it.
//! 2. `route_focused_native_key` lets focused native sidebar/timeline controls handle `Tab`, `ISO_Left_Tab`, `Return`, `KP_Enter`, and `space` while leaving editor keys to the BEAM.
//! 3. Extension sidebars render section headers (`0x80`), toolbar controls (`row_id = 0`), and secondary row actions (`row_id > 0`).
//! 4. Edit Timeline draws its active marker from `current_id` even when a metadata-only frame (`replace_rows = 0`) retains muted rows.

#[path = "support/xserver.rs"]
mod xserver;

use std::cell::RefCell;
use std::process::Command as ProcessCommand;
use std::rc::Rc;
use std::time::{Duration, Instant};

use gtk::prelude::*;
use gtk::{gdk, glib};
use gtk4 as gtk;
use minga_gtk::shell::focus::{self, ExtensionFocusStream, LocalExtensionFocus, PostPresentFocus};
use minga_gtk::shell::intents::ExtensionFocusClass;
use minga_gtk::shell::keys::{self, KeyRoute, PhysicalSpaceEvent};
use minga_gtk::style::{Stylesheet, bundled_themes};
use minga_gtk::surface::editor::EditorSurface;
use minga_gtk::surface::file_tree::FileTree;
use minga_gtk::surface::new_project_modal::NewProjectModal;
use minga_gtk::surface::onboarding::OnboardingSurface;
use minga_gtk::surface::panels::{self, CommittedRailFocus, Panel};
use minga_gtk::surface::picker::Picker;
use minga_gtk::surface::{
    Chrome, IntentSink, Placement, Presented, Surface, SurfaceKind, SurfacePlacement,
};
use minga_model::design_tokens::ColorRole;
use minga_model::{Frame, FrameEnd, Model, Status};
use minga_reference::build::theme;
use minga_reference::frame::Frame as ReferenceFrame;
use minga_wire::Command;
use minga_wire::generated::enums::{
    PopoverCardSurface, PopoverExtentKind, PopoverPlacement, StructuredListControlKind,
    StructuredListPlacement, StructuredListStatus, StructuredListSurface, StructuredListTone,
};
use minga_wire::generated::messages::{
    GuiFocusOwner, GuiPicker, GuiPickerHeader, GuiPickerQuery, GuiPopoverCard, GuiStructuredList,
    PopoverAction, StructuredListControl, StructuredListHint, StructuredListRow,
};
use minga_wire::hand::gui_file_tree::{GuiFileTree, TreeState};
use minga_wire::hand::gui_split_separators::{GuiSplitSeparators, VerticalSeparator};
use minga_wire::outbound::{GuiAction, Outbound, SpaceLeaderGesture};

const CHILD: &str = "MINGA_SIDEBARS_STRUCTURED_LIST_TEST_CHILD";
const ROW_ACTIONABLE: u8 = 0x10;
const ROW_EXPANDABLE: u8 = 0x20;
const ROW_EXPANDED: u8 = 0x40;
const ROW_SECTION_HEADER: u8 = 0x80;
const CONTROL_DISABLED: u8 = 0x02;

fn main() {
    if std::env::var_os(CHILD).is_some() {
        gtk::init().expect("private GTK display");
        gtk::Settings::default()
            .expect("GTK settings")
            .set_gtk_enable_animations(false);
        exercise_surfaces();
        exercise_committed_rail_focus();
        exercise_extension_rail_space();
        exercise_right_dock_fit();
        return;
    }
    let server = xserver::XServer::start();
    let output = ProcessCommand::new(std::env::current_exe().expect("test binary"))
        .env(CHILD, "1")
        .env("DISPLAY", &server.display)
        .env("GDK_BACKEND", "x11")
        .env("GSK_RENDERER", "cairo")
        .env("GDK_DISABLE", "gl,vulkan")
        .env("GTK_A11Y", "test")
        .env("G_DEBUG", "fatal-criticals")
        .env_remove("WAYLAND_DISPLAY")
        .output()
        .expect("GTK sidebars structured list test process runs");
    assert!(
        output.status.success(),
        "GTK sidebars structured list test failed:\n{}\n{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    println!("test sidebars_structured_list ... ok");
}

type SentAction = (u8, u64, Vec<u8>, u64);
type SentPayload = (u8, u64, Vec<u8>, u64, u64, Vec<u8>);
type RecordedSink = (
    IntentSink,
    Rc<RefCell<Vec<SentAction>>>,
    Rc<RefCell<Vec<SentPayload>>>,
);

fn recording_sink() -> RecordedSink {
    let sent = Rc::new(RefCell::new(Vec::new()));
    let payloads = Rc::new(RefCell::new(Vec::new()));
    let target = Rc::clone(&sent);
    let payload_target = Rc::clone(&payloads);
    let sink = IntentSink::new(move |message| {
        match message {
            Outbound::GuiAction(GuiAction::SurfaceAction {
                surface_id,
                offer,
                action_id,
                row_id,
            }) => {
                target
                    .borrow_mut()
                    .push((*surface_id, *offer, action_id.clone(), *row_id));
            }
            Outbound::GuiAction(GuiAction::SurfaceActionPayload {
                surface_id,
                offer,
                action_id,
                row_id,
                aux_id,
                payload,
            }) => {
                payload_target.borrow_mut().push((
                    *surface_id,
                    *offer,
                    action_id.clone(),
                    *row_id,
                    *aux_id,
                    payload.clone(),
                ));
            }
            _ => {}
        }
        true
    });
    (sink, sent, payloads)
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

fn header_pixels(window: &gtk::Window, header: &gtk::Widget) -> [[u8; 3]; 4] {
    let width = header.width() as usize;
    let height = header.height() as usize;
    assert_eq!(height, 32, "sidebar header must be 32 logical pixels tall");
    let snapshot = gtk::Snapshot::new();
    gtk::WidgetPaintable::new(Some(header)).snapshot(&snapshot, width as f64, height as f64);
    let node = snapshot.to_node().expect("sidebar header snapshot");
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

fn press_native_keys(window: &gtk::Window, keys: &[&str]) {
    let xid = window
        .surface()
        .and_downcast::<gdk_x11::X11Surface>()
        .expect("X11 test window")
        .xid()
        .to_string();
    let output = ProcessCommand::new("xdotool")
        .args(["windowfocus", "--sync", &xid, "key"])
        .args(keys)
        .output()
        .expect("xdotool sends physical GTK events");
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    settle(window);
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

fn buttons_under(root: &gtk::Widget) -> Vec<gtk::Button> {
    let mut out = Vec::new();
    collect_widgets(root, &mut out);
    out.into_iter()
        .filter_map(|w| w.downcast::<gtk::Button>().ok())
        .filter(|b| b.is_visible())
        .collect()
}

fn has_css_class_under(widget: &gtk::Widget, class_name: &str) -> bool {
    let mut out = Vec::new();
    collect_widgets(widget, &mut out);
    out.iter().any(|w| w.has_css_class(class_name))
}

fn button_has_text(button: &gtk::Button, needle: &str) -> bool {
    if button.label().as_deref() == Some(needle) {
        return true;
    }
    let mut out = Vec::new();
    collect_widgets(button.upcast_ref(), &mut out);
    out.into_iter()
        .filter_map(|w| w.downcast::<gtk::Label>().ok())
        .any(|label| label.text().as_str() == needle)
}

struct Session {
    model: Model,
    chrome: Chrome,
    frame_seq: u32,
}

fn find_entry(root: &gtk::Widget) -> Option<gtk::Entry> {
    if let Ok(entry) = root.clone().downcast::<gtk::Entry>()
        && WidgetExt::is_visible(&entry)
    {
        return Some(entry);
    }
    let mut child = root.first_child();
    while let Some(widget) = child {
        if let Some(found) = find_entry(&widget) {
            return Some(found);
        }
        child = widget.next_sibling();
    }
    None
}

fn find_scrolled_window(root: &gtk::Widget) -> Option<gtk::ScrolledWindow> {
    if let Ok(sw) = root.clone().downcast::<gtk::ScrolledWindow>()
        && sw.is_visible()
    {
        return Some(sw);
    }
    let mut child = root.first_child();
    while let Some(widget) = child {
        if let Some(found) = find_scrolled_window(&widget) {
            return Some(found);
        }
        child = widget.next_sibling();
    }
    None
}

impl Session {
    fn new() -> Self {
        Self {
            model: Model::default(),
            chrome: Chrome::default(),
            frame_seq: 0,
        }
    }

    fn apply(&mut self, list: GuiStructuredList, sidebar: &Panel, timeline: &Panel) {
        self.apply_cmd(Command::GuiStructuredList(list), None, sidebar, timeline);
    }

    fn apply_cmd(
        &mut self,
        command: Command,
        file_tree: Option<&FileTree>,
        sidebar: &Panel,
        timeline: &Panel,
    ) {
        self.apply_cmd_with_echo(command, file_tree, sidebar, timeline, 0);
    }

    fn apply_cmd_with_echo(
        &mut self,
        command: Command,
        file_tree: Option<&FileTree>,
        sidebar: &Panel,
        timeline: &Panel,
        input_seq: u32,
    ) {
        let _ = self.commit(vec![command], input_seq);
        let presented = Presented {
            committed: self.model.committed(),
            chrome: &self.chrome,
        };
        if let Some(ft) = file_tree {
            ft.present(presented);
        }
        sidebar.present(presented);
        timeline.present(presented);
    }

    fn commit(&mut self, mut commands: Vec<Command>, input_seq: u32) -> Option<CommittedRailFocus> {
        if self.frame_seq == 0 {
            commands.insert(0, theme(1));
        }
        let frame = ReferenceFrame::committed(1, self.frame_seq + 1, self.frame_seq, commands);
        let minga_reference::FrameEnd::Commit(end) = frame.end() else {
            unreachable!("committed test frame")
        };
        let end = minga_wire::hand::commit_frame::CommitFrame {
            input_seq,
            ..end.clone()
        };
        let (status, staged) = self.model.apply_staged(
            &Frame {
                begin: frame.begin(),
                commands: frame.commands(),
                end: FrameEnd::Commit(&end),
            },
            |next, frame| self.chrome.stage(next, frame),
        );
        assert!(matches!(status, Some(Status::Applied(_))), "{status:?}");
        self.frame_seq += 1;
        let next = staged.expect("frame committed").chrome;
        let rail_request = CommittedRailFocus::request(&self.chrome, &next);
        self.chrome = next;
        rail_request
    }
}

fn exercise_right_dock_fit() {
    let (sink, _, _) = recording_sink();
    let sidebar = Rc::new(Panel::new(SurfaceKind::Sidebar, sink.clone()));
    let editor_surface = EditorSurface::new(sink.clone());
    let extension = Rc::new(Panel::new(SurfaceKind::Extension, sink));
    let editor = editor_surface.widget();
    let panes = gtk::Overlay::new();
    extension.mount_editor_grid(&panes, &editor);
    extension.mount_on_overlay(&panes);
    let tree = gtk::Box::builder().visible(false).build();
    let body = panels::SidebarBody::new(
        Rc::clone(&sidebar),
        tree.upcast(),
        panes.clone().upcast(),
        Some(Rc::clone(&extension)),
    );
    let window = gtk::Window::builder()
        .decorated(false)
        .default_width(1002)
        .default_height(600)
        .child(&body)
        .build();

    let mut session = Session::new();
    let mut present = |commands| {
        session.commit(commands, 0);
        let presented = Presented {
            committed: session.model.committed(),
            chrome: &session.chrome,
        };
        sidebar.present(presented);
        extension.present(presented);
    };
    let left = GuiStructuredList {
        surface_id: StructuredListSurface::ExtensionSidebar,
        instance_id: 91,
        placement: StructuredListPlacement::Sidebar,
        offer: 501,
        title: b"Left".to_vec(),
        status: StructuredListStatus::Ready,
        replace_rows: 1,
        ..Default::default()
    };
    let right = GuiStructuredList {
        instance_id: 92,
        placement: StructuredListPlacement::SidebarRight,
        offer: 502,
        title: b"Right".to_vec(),
        focused: 1,
        ..left.clone()
    };
    present(vec![
        Command::GuiSplitSeparators(GuiSplitSeparators {
            verticals: vec![VerticalSeparator {
                col: 35,
                start_row: 0,
                end_row: 20,
            }],
            ..Default::default()
        }),
        Command::GuiStructuredList(left.clone()),
        Command::GuiStructuredList(right),
    ]);
    window.present();
    settle(&window);
    let outer_width = body.width();
    extension.set_available_size(outer_width, body.height());
    assert_eq!(body.slots(), Some(2));
    assert!(sidebar.widget().is_child_visible());

    let dock = GuiPopoverCard {
        surface_id: PopoverCardSurface::ExtensionPanel,
        card_id: 42,
        offer: 24,
        placement: PopoverPlacement::DockRight,
        extent_kind: PopoverExtentKind::Percent,
        extent_value: 16,
        title: b"Docked tasks".to_vec(),
        actions: vec![PopoverAction {
            action_id: b"review".to_vec(),
            label: b"Review queued build artifacts".to_vec(),
            ..Default::default()
        }],
        ..Default::default()
    };
    present(vec![Command::GuiPopoverCard(dock.clone())]);
    settle(&window);

    let dock_widget = extension.widget();
    let dock_width = dock_widget.width();
    let right_widget = sidebar.trailing_widget().expect("right rail");
    assert!(dock_widget.is_mapped());
    assert!(dock_width > outer_width * 16 / 100);
    assert_eq!(body.width(), outer_width);
    assert_eq!(body.slots(), Some(1));
    assert!(!sidebar.widget().is_child_visible());
    assert!(right_widget.is_child_visible());
    assert_eq!(
        editor.width(),
        561,
        "two editor panes and one split divider"
    );
    assert_eq!(
        editor.width() + dock_width + right_widget.width(),
        outer_width
    );
    let dock_bounds = dock_widget.compute_bounds(&panes).expect("dock bounds");
    assert_eq!(dock_bounds.x(), editor.width() as f32);

    // Releasing both rails leaves the dock at its original, pre-sidebar extent.
    present(vec![
        Command::GuiStructuredList(GuiStructuredList {
            offer: 0,
            ..left.clone()
        }),
        Command::GuiStructuredList(GuiStructuredList {
            instance_id: 92,
            placement: StructuredListPlacement::SidebarRight,
            offer: 0,
            ..left
        }),
    ]);
    settle(&window);
    assert_eq!(body.slots(), Some(1));
    assert_eq!(dock_widget.width(), dock_width);
    assert_eq!(editor.width() + dock_width, outer_width);
    let docked_cols = editor_surface.grid().expect("docked editor grid").cols;

    present(vec![Command::GuiPopoverCard(GuiPopoverCard {
        offer: 0,
        ..dock
    })]);
    settle(&window);
    assert_eq!(body.width(), outer_width);
    assert_eq!(body.slots(), Some(2));
    assert_eq!(editor.width(), outer_width);
    assert!(editor_surface.grid().expect("undocked editor grid").cols > docked_cols);
    window.close();
}

fn exercise_committed_rail_focus() {
    let (sink, sent, _) = recording_sink();
    let sidebar = Rc::new(Panel::new(SurfaceKind::Sidebar, sink.clone()));
    let picker = Rc::new(Picker::new(sink.clone()));
    let modal = NewProjectModal::new(sink.clone());
    let onboarding = OnboardingSurface::new(sink);
    let editor = gtk::Box::builder().focusable(true).build();
    let file_tree = gtk::Box::builder().visible(false).build();
    let body = panels::SidebarBody::new(
        Rc::clone(&sidebar),
        file_tree.upcast(),
        editor.clone().upcast(),
        None,
    );
    let overlay = gtk::Overlay::builder().child(&body).build();
    overlay.add_overlay(&picker.widget());
    let window = gtk::Window::builder()
        .default_width(1000)
        .default_height(600)
        .decorated(false)
        .child(&overlay)
        .build();
    let keys = gtk::EventControllerKey::new();
    keys.set_propagation_phase(gtk::PropagationPhase::Capture);
    keys.connect_key_pressed({
        let sidebar = Rc::clone(&sidebar);
        let picker = Rc::clone(&picker);
        let editor = editor.clone();
        move |_, keyval, _, state| {
            if picker.query_has_focus() {
                return glib::Propagation::Proceed;
            }
            panels::route_panel_key_press(
                Some(&sidebar),
                None,
                || {
                    editor.grab_focus();
                },
                keyval,
                state,
                true,
            )
            .unwrap_or(glib::Propagation::Stop)
        }
    });
    window.add_controller(keys);

    let mut session = Session::new();
    let mut present = |commands| {
        let picker_had_focus = picker.query_has_focus();
        let request = session.commit(commands, 0);
        let model = Presented {
            committed: session.model.committed(),
            chrome: &session.chrome,
        };
        sidebar.present(model);
        picker.present(model);
        focus::reconcile_post_present_focus(
            PostPresentFocus {
                picker_owns_focus: session.chrome.picker_query_owns_focus(),
                picker_had_focus,
                modal_was_open: false,
                resync_retry_has_focus: false,
                focus_surface: session.chrome.focus().map(|owner| owner.surface),
                agent_composer_focused: false,
                rail_request: request.map(|target| (sidebar.as_ref(), target)),
                picker: &picker,
                new_project_modal: &modal,
                onboarding: &onboarding,
                home_panel: None,
            },
            || {},
            || {
                editor.grab_focus();
            },
        );
    };

    let offer = |instance_id, placement, offer, label: &str| GuiStructuredList {
        surface_id: StructuredListSurface::ExtensionSidebar,
        instance_id,
        placement,
        offer,
        title: label.as_bytes().to_vec(),
        status: StructuredListStatus::Ready,
        selected_id: 1,
        replace_rows: 1,
        rows: (1..=2)
            .map(|id| StructuredListRow {
                id,
                flags: ROW_ACTIONABLE,
                title: format!("{label} {id}").into_bytes(),
                ..Default::default()
            })
            .collect(),
        ..Default::default()
    };
    let left = offer(92, StructuredListPlacement::Sidebar, 501, "Left");
    let right = offer(11, StructuredListPlacement::SidebarRight, 502, "Right");
    let mark = |list: &GuiStructuredList, focused| {
        Command::GuiStructuredList(GuiStructuredList {
            replace_rows: 0,
            rows: Vec::new(),
            focused,
            ..list.clone()
        })
    };
    let visit = |offer, row| (7, offer, b"visit".to_vec(), row);
    present(vec![
        Command::GuiStructuredList(right.clone()),
        Command::GuiStructuredList(left.clone()),
    ]);
    window.present();
    settle(&window);
    assert!(editor.grab_focus());

    present(vec![mark(&left, 1)]);
    press_native_keys(&window, &["Return"]);
    assert_eq!(sent.take(), [visit(501, 1)]);

    present(vec![mark(&right, 1), mark(&left, 0)]);
    press_native_keys(&window, &["Tab", "Return"]);
    assert_eq!(sent.take(), [visit(502, 2)]);

    present(vec![
        mark(&right, 0),
        Command::GuiPicker(GuiPicker {
            header: Some(GuiPickerHeader {
                visible: 1,
                activation_generation: 7,
                list_revision: 1,
                title: b"Switch sidebar".to_vec(),
                ..Default::default()
            }),
            query: Some(GuiPickerQuery {
                generation: 1,
                ..Default::default()
            }),
            ..Default::default()
        }),
        Command::GuiFocusOwner(GuiFocusOwner {
            surface: 8,
            responder: 1,
            generation: 7,
            ..Default::default()
        }),
    ]);
    settle(&window);
    assert!(picker.query_has_focus(), "picker covers both native rails");
    press_native_keys(&window, &["Escape"]);
    present(vec![
        Command::GuiPicker(GuiPicker::default()),
        Command::GuiFocusOwner(GuiFocusOwner::default()),
        mark(&right, 1),
    ]);
    press_native_keys(&window, &["Tab", "Return"]);
    assert_eq!(sent.take(), [visit(502, 2)]);

    // An unchanged committed mark must not overwrite a local navigation stop.
    let left_row = buttons_under(&sidebar.widget())
        .into_iter()
        .find(|button| button_has_text(button, "Left 1"))
        .expect("left row");
    assert!(left_row.grab_focus());
    present(vec![]);
    press_native_keys(&window, &["Return"]);
    assert_eq!(sent.take(), [visit(501, 1)]);

    window.set_default_size(510, 600);
    settle(&window);
    let leading = sidebar.widget();
    assert!(!leading.is_mapped(), "right owns the only fitted column");

    present(vec![
        mark(&left, 1),
        Command::GuiStructuredList(GuiStructuredList {
            offer: 0,
            focused: 0,
            replace_rows: 0,
            rows: Vec::new(),
            ..right.clone()
        }),
    ]);
    assert!(
        !leading.is_mapped(),
        "frame application precedes allocation"
    );
    assert!(sidebar.has_pending_focus());
    settle(&window);
    assert!(leading.is_mapped());
    press_native_keys(&window, &["Tab", "Return"]);
    assert_eq!(sent.take(), [visit(501, 2)]);

    let reopened = GuiStructuredList {
        offer: 503,
        focused: 1,
        ..right
    };
    present(vec![
        Command::GuiStructuredList(reopened.clone()),
        Command::GuiStructuredList(GuiStructuredList {
            offer: 0,
            focused: 0,
            replace_rows: 0,
            rows: Vec::new(),
            ..left
        }),
    ]);
    assert!(sidebar.has_pending_focus());

    present(vec![mark(&reopened, 0)]);
    settle(&window);
    press_native_keys(&window, &["Return"]);
    assert!(
        sent.take().is_empty(),
        "an unmarked offer cannot take focus"
    );
    window.close();
}

fn exercise_extension_rail_space() {
    let messages = Rc::new(RefCell::new(Vec::new()));
    let sink = IntentSink::new({
        let messages = Rc::clone(&messages);
        move |message| {
            messages.borrow_mut().push(message.clone());
            true
        }
    });
    let root: gtk::Widget = gtk::Box::default().upcast();
    let replacement: gtk::Widget = gtk::Box::default().upcast();
    let rail = |offer, root: &gtk::Widget| {
        Some(LocalExtensionFocus {
            class: ExtensionFocusClass::Rail,
            offer,
            root: root.clone(),
        })
    };
    let edge = |offer, verb: &[u8]| {
        Outbound::GuiAction(GuiAction::SurfaceAction {
            surface_id: minga_wire::outbound::SURFACE_EXTENSION_CARD_FOCUS,
            offer,
            action_id: verb.to_vec(),
            row_id: 0,
        })
    };
    let gesture = |phase| Outbound::GuiAction(GuiAction::SpaceLeaderGesture(phase));
    let mut input = ExtensionFocusStream::default();
    const SPACE: u32 = 65;

    // A native filter's original press and repeats remain native, but a repeat
    // cannot start a gesture after the rail gains focus.
    assert!(!input.space_down(&sink, SPACE, true, 0));
    assert!(!input.space_down(&sink, SPACE, true, 0));
    input.observe(rail(10, &root), &sink);
    assert!(input.space_down(&sink, SPACE, true, 0));
    assert!(input.space_up(&sink, SPACE));
    assert_eq!(messages.take(), [edge(10, b"rail_enter")]);

    // GTK's normal printable route drops Shift-only modifiers; a rail must
    // send the actual chord and no gesture or unmodified repeat.
    assert!(input.space_down(&sink, SPACE, true, 1));
    assert!(input.space_down(&sink, SPACE, true, 1));
    assert!(input.space_down(&sink, SPACE, true, 0));
    assert!(input.space_up(&sink, SPACE));
    assert!(matches!(
        messages.take().as_slice(),
        [Outbound::KeyPress(first), Outbound::KeyPress(repeat)]
            if first.codepoint == ' ' && first.modifiers == 1
                && repeat.codepoint == ' ' && repeat.modifiers == 1
    ));

    // A raw prefix is ordered ahead of begin, and modifier changes cannot
    // change which physical release resolves tap.
    input.send_key(&sink, 'g', 0);
    assert!(input.space_down(&sink, SPACE, true, 0));
    assert!(!input.space_up(&sink, SPACE + 1));
    assert!(input.space_up(&sink, SPACE));
    let suffix = messages.take();
    assert!(matches!(&suffix[0], Outbound::KeyPress(key) if key.codepoint == 'g'));
    assert_eq!(
        suffix[1..],
        [
            gesture(SpaceLeaderGesture::Begin),
            gesture(SpaceLeaderGesture::Tap)
        ]
    );

    // The chord consumes its release. A plain key following hardware repeat
    // still travels as a regular key and ends the series; its trailing repeat
    // and release cannot restart a gesture.
    assert!(input.space_down(&sink, SPACE, true, 0));
    input.send_space_chord_key(&sink, 'h', 0);
    assert!(input.space_up(&sink, SPACE));
    assert!(input.space_down(&sink, SPACE, true, 0));
    assert!(input.space_down(&sink, SPACE, true, 1));
    assert!(input.space_down(&sink, SPACE, true, 1));
    input.send_space_chord_key(&sink, 'k', 0);
    assert!(input.space_down(&sink, SPACE, true, 0));
    assert!(input.space_up(&sink, SPACE));
    let repeated = messages.take();
    assert_eq!(
        repeated[..5],
        [
            gesture(SpaceLeaderGesture::Begin),
            gesture(SpaceLeaderGesture::Chord {
                codepoint: 'h',
                modifiers: 0
            }),
            gesture(SpaceLeaderGesture::Begin),
            gesture(SpaceLeaderGesture::RepeatInitial),
            gesture(SpaceLeaderGesture::RepeatNext),
        ]
    );
    assert!(matches!(&repeated[5..], [Outbound::KeyPress(key)] if key.codepoint == 'k'));

    // A new root displaying the same offer needs a leave before its enter.
    // Cancellation precedes both, and the held key cannot be adopted.
    assert!(input.space_down(&sink, SPACE, true, 0));
    input.observe(rail(10, &replacement), &sink);
    assert!(input.space_down(&sink, SPACE, true, 1));
    assert!(input.space_up(&sink, SPACE));
    assert_eq!(
        messages.take(),
        [
            gesture(SpaceLeaderGesture::Begin),
            gesture(SpaceLeaderGesture::Cancel),
            edge(10, b"rail_leave"),
            edge(10, b"rail_enter"),
        ]
    );

    // A connection reset forgets wire authority but not the retired key.
    assert!(input.space_down(&sink, SPACE, true, 0));
    assert!(input.space_down(&sink, SPACE, true, 0));
    input.reset_connection();
    assert!(input.space_down(&sink, SPACE, true, 0));
    assert!(input.space_up(&sink, SPACE));
    assert!(!input.space_down(&sink, SPACE, true, 0));
    assert!(!input.space_up(&sink, SPACE));
    assert_eq!(
        messages.take(),
        [
            gesture(SpaceLeaderGesture::Begin),
            gesture(SpaceLeaderGesture::RepeatInitial),
        ]
    );

    // Exercise real capture ordering: a generic GtkEventControllerKey that
    // stops the Space down also claims its up, even if no release callback
    // is registered. The physical stream must capture the pair first.
    let button = gtk::Button::with_label("Refresh rail");
    let clicked = Rc::new(std::cell::Cell::new(false));
    button.connect_clicked({
        let clicked = Rc::clone(&clicked);
        move |_| clicked.set(true)
    });
    let window = gtk::Window::builder()
        .title("Minga GTK Space capture regression")
        .child(&button)
        .build();
    let input = Rc::new(RefCell::new(input));
    input
        .borrow_mut()
        .observe(rail(11, button.upcast_ref()), &sink);
    let keys = gtk::EventControllerKey::new();
    keys.set_propagation_phase(gtk::PropagationPhase::Capture);
    keys.connect_key_pressed({
        let input = Rc::clone(&input);
        let sink = sink.clone();
        move |_, key, _, state| {
            if !input.borrow().has_local_focus() {
                return glib::Propagation::Proceed;
            }
            if let KeyRoute::Key {
                codepoint,
                modifiers,
            } = keys::route(key, None, state)
            {
                input.borrow_mut().send_key(&sink, codepoint, modifiers);
            }
            glib::Propagation::Stop
        }
    });
    keys::install_window_key_capture(&window, keys, {
        let input = Rc::clone(&input);
        let sink = sink.clone();
        move |event| {
            let mut input = input.borrow_mut();
            match event {
                PhysicalSpaceEvent::Down {
                    keycode,
                    is_space,
                    modifiers,
                } => input.space_down(&sink, keycode, is_space, modifiers),
                PhysicalSpaceEvent::Up { keycode } => input.space_up(&sink, keycode),
            }
        }
    });
    window.present();
    settle(&window);
    assert!(button.grab_focus());
    let press = |keys: &[&str]| press_native_keys(&window, keys);
    press(&["g", "space"]);
    assert_eq!(messages.borrow()[0], edge(11, b"rail_enter"));
    assert!(
        matches!(&messages.borrow()[1], Outbound::KeyPress(key) if key.codepoint == 'g' && key.modifiers == 0)
    );
    assert_eq!(
        &messages.borrow()[2..],
        [
            gesture(SpaceLeaderGesture::Begin),
            gesture(SpaceLeaderGesture::Tap),
        ]
    );
    assert!(
        !clicked.get(),
        "physical Space cannot activate the rail button"
    );
    messages.take();
    press(&["shift+space"]);
    assert!(matches!(
        messages.take().as_slice(),
        [Outbound::KeyPress(key)] if key.codepoint == ' ' && key.modifiers == 1
    ));
    assert!(!clicked.get());

    input.borrow_mut().observe(None, &sink);
    press(&["space"]);
    assert_eq!(messages.take(), [edge(11, b"rail_leave")]);
    assert!(
        clicked.get(),
        "native Space keeps its release and activates outside the rail"
    );
    window.close();
}

fn exercise_surfaces() {
    assert_eq!(SurfaceKind::Sidebar.placement(), Placement::Sidebar);
    assert_eq!(SurfaceKind::FileTree.placement(), Placement::Sidebar);
    assert_eq!(SurfaceKind::EditTimeline.placement(), Placement::Strip);

    let roles = bundled_themes()
        .expect("bundled themes")
        .into_iter()
        .find(|t| t.id == "catppuccin_frappe")
        .expect("default theme")
        .roles;
    let display = gdk::Display::default().expect("display");
    let _sheet = Stylesheet::install(&display, &roles);

    let (sink, sent, payloads) = recording_sink();
    let file_tree = FileTree::new(sink.clone());
    let sidebar = Rc::new(Panel::new(SurfaceKind::Sidebar, sink.clone()));
    let timeline = Rc::new(Panel::new(SurfaceKind::EditTimeline, sink));
    let editor = gtk::Box::builder()
        .hexpand(true)
        .vexpand(true)
        .width_request(200)
        .focusable(true)
        .build();

    let body_box = panels::SidebarBody::new(
        Rc::clone(&sidebar),
        file_tree.widget(),
        editor.clone().upcast(),
        None,
    );

    let split_box = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .hexpand(true)
        .vexpand(true)
        .build();
    split_box.append(&body_box);
    split_box.append(&timeline.widget());

    let window = gtk::Window::builder()
        .default_width(900)
        .default_height(600)
        .child(&split_box)
        .build();

    // Mirror the window Capture-phase key routing from app.rs.
    let keys = gtk::EventControllerKey::new();
    keys.set_propagation_phase(gtk::PropagationPhase::Capture);
    let sb_ref = Rc::clone(&sidebar);
    let tl_ref = Rc::clone(&timeline);
    let ed_ref = editor.clone();
    keys.connect_key_pressed(move |_, keyval, _, state| {
        if sb_ref.text_entry_focused() {
            return glib::Propagation::Proceed;
        }
        if let Some(propagation) = panels::route_panel_key_press(
            Some(sb_ref.as_ref()),
            Some(tl_ref.as_ref()),
            || {
                ed_ref.grab_focus();
            },
            keyval,
            state,
            true,
        ) {
            return propagation;
        }
        glib::Propagation::Stop
    });
    window.add_controller(keys);
    window.present();

    let mut session = Session::new();

    // 1. Extension sidebar with section header, toolbar action, and secondary row action.
    let ext_list = GuiStructuredList {
        surface_id: StructuredListSurface::ExtensionSidebar,
        instance_id: 42,
        placement: StructuredListPlacement::Sidebar,
        offer: 10,
        focused: 1,
        flags: 0,
        status: StructuredListStatus::Ready,
        status_label: Vec::new(),
        height_percent: 0,
        selected_id: 0,
        current_id: 0,
        marked_id: 0,
        anchor_id: 0,
        resume_generation: 0,
        scroll_sequence: 0,
        title: b"Outline".to_vec(),
        subtitle: Vec::new(),
        footer_caption: Vec::new(),
        hints: Vec::new(),
        controls: vec![
            StructuredListControl {
                kind: StructuredListControlKind::Toolbar,
                key: Vec::new(),
                label: b"Refresh".to_vec(),
                value: Vec::new(),
                action_id: b"refresh".to_vec(),
                accessibility_label: b"Refresh outline".to_vec(),
                tone: StructuredListTone::Accent,
                flags: 0,
            },
            StructuredListControl {
                kind: StructuredListControlKind::Toolbar,
                key: Vec::new(),
                label: b"Locked".to_vec(),
                value: Vec::new(),
                action_id: b"locked".to_vec(),
                accessibility_label: b"Locked action".to_vec(),
                tone: StructuredListTone::None,
                flags: CONTROL_DISABLED,
            },
        ],
        banner: Default::default(),
        empty: Default::default(),
        replace_rows: 1,
        first_retained_id: 0,
        rows: vec![
            StructuredListRow {
                id: 1,
                flags: ROW_SECTION_HEADER,
                title: b"Pinned".to_vec(),
                ..Default::default()
            },
            StructuredListRow {
                id: 2,
                flags: ROW_ACTIONABLE,
                title: b"foo/1".to_vec(),
                actions: vec![
                    StructuredListControl {
                        kind: StructuredListControlKind::RowAction,
                        key: Vec::new(),
                        label: b"Pin".to_vec(),
                        value: Vec::new(),
                        action_id: b"pin".to_vec(),
                        accessibility_label: b"Pin item".to_vec(),
                        tone: StructuredListTone::None,
                        flags: 0,
                    },
                    StructuredListControl {
                        kind: StructuredListControlKind::RowAction,
                        key: Vec::new(),
                        label: b"Mute".to_vec(),
                        value: Vec::new(),
                        action_id: b"mute".to_vec(),
                        accessibility_label: b"Mute item".to_vec(),
                        tone: StructuredListTone::None,
                        flags: CONTROL_DISABLED,
                    },
                ],
                ..Default::default()
            },
        ],
    };

    // 2. Edit Timeline with two muted rows, current_id = 1.
    let timeline_initial = GuiStructuredList {
        surface_id: StructuredListSurface::EditTimeline,
        instance_id: 0,
        placement: StructuredListPlacement::Strip,
        offer: 20,
        focused: 0,
        flags: 0,
        status: StructuredListStatus::Ready,
        status_label: Vec::new(),
        height_percent: 0,
        selected_id: 0,
        current_id: 1,
        marked_id: 0,
        anchor_id: 0,
        resume_generation: 0,
        scroll_sequence: 0,
        title: b"Edit Timeline".to_vec(),
        subtitle: Vec::new(),
        footer_caption: Vec::new(),
        hints: Vec::new(),
        controls: vec![StructuredListControl {
            kind: StructuredListControlKind::Toolbar,
            key: Vec::new(),
            label: b"All Changes".to_vec(),
            value: Vec::new(),
            action_id: b"browse_files".to_vec(),
            accessibility_label: b"Search all Agent changed files".to_vec(),
            tone: StructuredListTone::Accent,
            flags: 0,
        }],
        banner: Default::default(),
        empty: Default::default(),
        replace_rows: 1,
        first_retained_id: 0,
        rows: vec![
            StructuredListRow {
                id: 1,
                tone: StructuredListTone::Muted,
                flags: ROW_ACTIONABLE,
                title: b"lib/a.ex".to_vec(),
                subtitle: b"Review".to_vec(),
                ..Default::default()
            },
            StructuredListRow {
                id: 2,
                tone: StructuredListTone::Muted,
                flags: ROW_ACTIONABLE,
                title: b"lib/b.ex".to_vec(),
                subtitle: b"Review".to_vec(),
                ..Default::default()
            },
        ],
    };

    let mut right = GuiStructuredList {
        instance_id: 11,
        placement: StructuredListPlacement::SidebarRight,
        offer: 502,
        focused: 0,
        title: b"Bookmarks".to_vec(),
        ..ext_list.clone()
    };
    session.apply(ext_list.clone(), &sidebar, &timeline);
    session.apply(right.clone(), &sidebar, &timeline);
    let trailing = sidebar.trailing_widget().expect("right column");
    assert_eq!(body_box.measure(gtk::Orientation::Horizontal, -1).0, 0);
    for (width, left_width, right_width) in [
        (1200, 288, 288),
        (510, 230, 0),
        (390, 0, 0),
        (1200, 288, 288),
    ] {
        window.set_default_size(width, 600);
        settle(&window);
        assert_eq!(body_box.width(), width);
        assert_eq!(sidebar.widget().is_mapped(), left_width > 0);
        assert_eq!(trailing.is_mapped(), right_width > 0);
        let bounds = editor.compute_bounds(&body_box).expect("editor allocation");
        assert_eq!(bounds.x(), left_width as f32);
        assert_eq!(bounds.width(), (width - left_width - right_width) as f32);
        if right_width > 0 {
            let edge = trailing
                .compute_bounds(&body_box)
                .expect("right allocation");
            assert_eq!(edge.x(), bounds.x() + bounds.width());
            assert_eq!(edge.width(), right_width as f32);
        }
    }
    let keys = IntentSink::new(|_| true);
    session.apply(
        GuiStructuredList {
            focused: 0,
            ..ext_list.clone()
        },
        &sidebar,
        &timeline,
    );
    right.focused = 1;
    session.apply(right.clone(), &sidebar, &timeline);
    let right_button = buttons_under(&trailing)
        .into_iter()
        .find(|button| button_has_text(button, "Pin"))
        .expect("trailing rail row action");
    assert!(right_button.grab_focus());
    let (offer, root) = sidebar
        .extension_rail_keyboard_focus(&session.chrome)
        .expect("trailing rail receives native keyboard input");
    assert_eq!(offer, right.offer);
    let mut focus = ExtensionFocusStream::default();
    focus.observe(
        Some(LocalExtensionFocus {
            class: ExtensionFocusClass::Rail,
            offer,
            root,
        }),
        &keys,
    );
    focus.send_key(&keys, '\x1b', 0);
    let echo = keys.last_key_seq();
    assert!(!focus.settle_escape(&session.chrome));

    session.apply_cmd_with_echo(
        Command::GuiStructuredList(right.clone()),
        None,
        &sidebar,
        &timeline,
        echo,
    );
    assert!(!focus.settle_escape(&session.chrome));

    right.focused = 0;
    session.apply_cmd_with_echo(
        Command::GuiStructuredList(right.clone()),
        None,
        &sidebar,
        &timeline,
        echo,
    );
    assert!(focus.settle_escape(&session.chrome));
    assert!(editor.grab_focus());

    right.offer = 0;
    right.rows.clear();
    session.apply(right, &sidebar, &timeline);
    session.apply(ext_list, &sidebar, &timeline);
    window.set_default_size(900, 600);
    session.apply(timeline_initial.clone(), &sidebar, &timeline);
    settle(&window);

    // Sidebar reserves horizontal space beside the editor without overlap.
    let sb_bounds = sidebar
        .widget()
        .compute_bounds(&body_box)
        .expect("sidebar bounds");
    let ed_bounds = editor.compute_bounds(&body_box).expect("editor bounds");
    assert!(sb_bounds.width() > 0.0, "sidebar has positive width");
    assert!(ed_bounds.width() > 0.0, "editor has positive width");
    assert!(
        sb_bounds.x() + sb_bounds.width() <= ed_bounds.x() + 0.5,
        "sidebar ({sb_bounds:?}) must not overlap editor ({ed_bounds:?})"
    );

    // Extension sidebar renders toolbar, insensitive section header, and row action.
    let sb_buttons = buttons_under(&sidebar.widget());
    let refresh_btn = sb_buttons
        .iter()
        .find(|b| button_has_text(b, "Refresh"))
        .expect("toolbar button");
    refresh_btn.emit_clicked();
    let pin_btn = sb_buttons
        .iter()
        .find(|b| button_has_text(b, "Pin"))
        .expect("row action button");
    pin_btn.emit_clicked();
    let section_btn = sb_buttons
        .iter()
        .find(|b| b.accessible_role() == gtk::AccessibleRole::Heading)
        .expect("section header row");
    assert!(
        !section_btn.is_sensitive(),
        "section header must be insensitive"
    );

    let locked_btn = sb_buttons
        .iter()
        .find(|b| button_has_text(b, "Locked"))
        .expect("disabled toolbar button");
    assert!(
        !locked_btn.is_sensitive(),
        "disabled toolbar button must be insensitive"
    );
    let mute_btn = sb_buttons
        .iter()
        .find(|b| button_has_text(b, "Mute"))
        .expect("disabled row action button");
    assert!(
        !mute_btn.is_sensitive(),
        "disabled row action button must be insensitive"
    );

    assert!(sent.borrow().contains(&(
        StructuredListSurface::ExtensionSidebar.to_wire(),
        10,
        b"refresh".to_vec(),
        0
    )));
    assert!(sent.borrow().contains(&(
        StructuredListSurface::ExtensionSidebar.to_wire(),
        10,
        b"pin".to_vec(),
        2
    )));
    assert!(
        !sent
            .borrow()
            .iter()
            .any(|(_, _, id, _)| id == b"locked" || id == b"mute")
    );

    // Secondary-click (button 3) on a non-section sidebar row emits act_menu without
    // swallowing primary clicks; secondary-click on a section header emits nothing.
    sent.borrow_mut().clear();
    let row_containers =
        widgets_with_class(&sidebar.widget(), "minga-structured-list-row-container");
    assert_eq!(row_containers.len(), 2, "section header + actionable row");
    for container in &row_containers {
        let gesture = find_secondary_click(container).expect("row has secondary click gesture");
        gesture.emit_by_name::<()>("pressed", &[&1i32, &12.0f64, &12.0f64]);
    }
    let row_visit_btn = sb_buttons
        .iter()
        .find(|b| {
            b.has_css_class("minga-structured-list-row")
                && b.accessible_role() != gtk::AccessibleRole::Heading
        })
        .expect("actionable sidebar row button");
    row_visit_btn.emit_clicked();
    assert_eq!(
        sent.borrow().as_slice(),
        &[
            (7u8, 10, b"act_menu".to_vec(), 2),
            (7u8, 10, b"visit".to_vec(), 2),
        ]
    );

    // Edit Timeline highlights row 1 initially from current_id = 1.
    let tl_buttons_before = buttons_under(&timeline.widget());
    assert_eq!(tl_buttons_before.len(), 3, "toolbar + 2 file pills");
    assert!(has_css_class_under(
        tl_buttons_before[1].upcast_ref(),
        "minga-structured-list-tone-accent"
    ));
    assert!(!has_css_class_under(
        tl_buttons_before[2].upcast_ref(),
        "minga-structured-list-tone-accent"
    ));

    // Metadata-only update (replace_rows = 0) advances current_id to 2 while retaining muted rows.
    let mut timeline_meta = timeline_initial.clone();
    timeline_meta.current_id = 2;
    timeline_meta.replace_rows = 0;
    timeline_meta.rows.clear();
    session.apply(timeline_meta, &sidebar, &timeline);
    flush();
    let tl_buttons_after = buttons_under(&timeline.widget());
    assert_eq!(
        tl_buttons_after.len(),
        3,
        "retained rows keep both file pills"
    );
    assert!(!has_css_class_under(
        tl_buttons_after[1].upcast_ref(),
        "minga-structured-list-tone-accent"
    ));
    assert!(has_css_class_under(
        tl_buttons_after[2].upcast_ref(),
        "minga-structured-list-tone-accent"
    ));

    // End-to-end keyboard path starting from editor focus: F6 -> sidebar -> Tab -> activate -> F6 -> timeline -> Tab -> activate -> reorder/meta keep focus -> Escape.
    sent.borrow_mut().clear();
    assert!(editor.grab_focus());
    flush();
    assert!(!sidebar.focus_inside() && !timeline.focus_inside());
    assert_eq!(
        panels::route_panel_key_press(
            Some(&sidebar),
            Some(&timeline),
            || {
                editor.grab_focus();
            },
            gdk::Key::Tab,
            gdk::ModifierType::empty(),
            true,
        ),
        None,
        "Tab inside the editor stays routed to the BEAM"
    );

    assert_eq!(
        panels::route_panel_key_press(
            Some(&sidebar),
            Some(&timeline),
            || {
                editor.grab_focus();
            },
            gdk::Key::F6,
            gdk::ModifierType::empty(),
            true,
        ),
        Some(glib::Propagation::Stop)
    );
    flush();
    assert!(sidebar.focus_inside(), "F6 enters the visible sidebar");
    assert_eq!(
        sidebar
            .extension_rail_keyboard_focus(&session.chrome)
            .map(|(offer, _)| offer),
        Some(10)
    );
    // Printable keys reach the keymap; native traversal and edit keys keep their route.
    for (keyval, expected) in [
        (gdk::Key::a, None),
        (gdk::Key::x, None),
        (gdk::Key::BackSpace, Some(glib::Propagation::Stop)),
    ] {
        assert_eq!(
            panels::route_panel_key_press(
                Some(&sidebar),
                Some(&timeline),
                || {
                    editor.grab_focus();
                },
                keyval,
                gdk::ModifierType::empty(),
                true,
            ),
            expected,
            "unexpected focused extension rail routing for {keyval:?}"
        );
    }
    for (keyval, mods) in [
        (gdk::Key::w, gdk::ModifierType::CONTROL_MASK),
        (gdk::Key::x, gdk::ModifierType::ALT_MASK),
    ] {
        assert_eq!(
            panels::route_panel_key_press(
                Some(&sidebar),
                Some(&timeline),
                || {
                    editor.grab_focus();
                },
                keyval,
                mods,
                true,
            ),
            None,
            "modified shortcut {keyval:?} should pass through from focused sidebar"
        );
    }
    assert_eq!(
        panels::route_panel_key_press(
            Some(&sidebar),
            Some(&timeline),
            || {
                editor.grab_focus();
            },
            gdk::Key::Tab,
            gdk::ModifierType::empty(),
            true,
        ),
        Some(glib::Propagation::Proceed)
    );
    assert!(window.child_focus(gtk::DirectionType::TabForward));
    flush();
    assert_eq!(
        panels::route_panel_key_press(
            Some(&sidebar),
            Some(&timeline),
            || {
                editor.grab_focus();
            },
            gdk::Key::Return,
            gdk::ModifierType::empty(),
            true,
        ),
        Some(glib::Propagation::Proceed)
    );
    let focused_sb = window
        .root()
        .and_then(|r| r.focus())
        .and_then(|w| w.downcast::<gtk::Button>().ok())
        .expect("focused enabled sidebar button");
    assert!(focused_sb.is_sensitive());
    assert!(!button_has_text(&focused_sb, "Locked"));
    assert!(!button_has_text(&focused_sb, "Mute"));
    assert_ne!(focused_sb.accessible_role(), gtk::AccessibleRole::Heading);
    focused_sb.emit_clicked();
    assert!(sent.borrow().iter().any(|(s, offer, _, _)| {
        *s == StructuredListSurface::ExtensionSidebar.to_wire() && *offer == 10
    }));

    assert_eq!(
        panels::route_panel_key_press(
            Some(&sidebar),
            Some(&timeline),
            || {
                editor.grab_focus();
            },
            gdk::Key::F6,
            gdk::ModifierType::empty(),
            true,
        ),
        Some(glib::Propagation::Stop)
    );
    flush();
    assert!(
        timeline.focus_inside(),
        "second F6 moves into Edit Timeline"
    );
    assert!(window.child_focus(gtk::DirectionType::TabForward));
    flush();
    assert!(tl_buttons_after[1].has_focus());

    // Metadata-only current_id change retains focus on lib/a.ex.
    let mut timeline_meta_keep = timeline_initial.clone();
    timeline_meta_keep.current_id = 1;
    timeline_meta_keep.replace_rows = 0;
    timeline_meta_keep.rows.clear();
    session.apply(timeline_meta_keep, &sidebar, &timeline);
    flush();
    assert!(
        timeline.focus_inside(),
        "metadata-only update keeps timeline focus"
    );
    let tl_after_meta = buttons_under(&timeline.widget());
    assert!(
        tl_after_meta[1].has_focus(),
        "metadata-only update keeps focus on lib/a.ex pill"
    );

    // Inserting lib/new.ex ahead of lib/a.ex with a new offer keeps focus on lib/a.ex and activates its new row_id.
    let mut timeline_reordered = timeline_initial;
    timeline_reordered.offer = 21;
    timeline_reordered.current_id = 2;
    timeline_reordered.replace_rows = 1;
    timeline_reordered.rows = vec![
        StructuredListRow {
            id: 1,
            tone: StructuredListTone::Muted,
            flags: ROW_ACTIONABLE,
            title: b"lib/new.ex".to_vec(),
            subtitle: b"Review".to_vec(),
            ..Default::default()
        },
        StructuredListRow {
            id: 2,
            tone: StructuredListTone::Muted,
            flags: ROW_ACTIONABLE,
            title: b"lib/a.ex".to_vec(),
            subtitle: b"Review".to_vec(),
            ..Default::default()
        },
        StructuredListRow {
            id: 3,
            tone: StructuredListTone::Muted,
            flags: ROW_ACTIONABLE,
            title: b"lib/b.ex".to_vec(),
            subtitle: b"Review".to_vec(),
            ..Default::default()
        },
    ];
    session.apply(timeline_reordered, &sidebar, &timeline);
    flush();
    assert!(timeline.focus_inside(), "row reorder keeps timeline focus");
    let tl_after_reorder = buttons_under(&timeline.widget());
    let a_pill = tl_after_reorder
        .iter()
        .find(|b| button_has_text(b, "lib/a.ex"))
        .expect("rebuilt lib/a.ex pill");
    assert!(
        a_pill.has_focus(),
        "reorder restores focus to lib/a.ex pill"
    );
    a_pill.emit_clicked();
    assert!(sent.borrow().contains(&(
        StructuredListSurface::EditTimeline.to_wire(),
        21,
        b"review_file".to_vec(),
        2
    )));

    // Arrow navigation keys route to focused panels and stay None in the editor.
    for keyval in [
        gdk::Key::Up,
        gdk::Key::Down,
        gdk::Key::Left,
        gdk::Key::Right,
        gdk::Key::Home,
        gdk::Key::End,
        gdk::Key::Page_Up,
        gdk::Key::Page_Down,
    ] {
        assert_eq!(
            panels::route_panel_key_press(
                Some(&sidebar),
                Some(&timeline),
                || {
                    editor.grab_focus();
                },
                keyval,
                gdk::ModifierType::empty(),
                true,
            ),
            Some(glib::Propagation::Proceed),
            "timeline should consume {keyval:?}"
        );
    }
    // Item 3: Unmatched printable/edit keys are swallowed inside a focused Edit Timeline.
    for keyval in [gdk::Key::a, gdk::Key::x, gdk::Key::BackSpace] {
        assert_eq!(
            panels::route_panel_key_press(
                Some(&sidebar),
                Some(&timeline),
                || {
                    editor.grab_focus();
                },
                keyval,
                gdk::ModifierType::empty(),
                true,
            ),
            Some(glib::Propagation::Stop),
            "focused timeline should swallow unmatched key {keyval:?}"
        );
    }

    assert_eq!(
        panels::route_panel_key_press(
            Some(&sidebar),
            Some(&timeline),
            || {
                editor.grab_focus();
            },
            gdk::Key::Escape,
            gdk::ModifierType::empty(),
            true,
        ),
        Some(glib::Propagation::Stop)
    );
    flush();
    assert!(editor.has_focus(), "Escape returns focus to the editor");
    for keyval in [
        gdk::Key::Up,
        gdk::Key::Down,
        gdk::Key::Left,
        gdk::Key::Right,
    ] {
        assert_eq!(
            panels::route_panel_key_press(
                Some(&sidebar),
                Some(&timeline),
                || {
                    editor.grab_focus();
                },
                keyval,
                gdk::ModifierType::empty(),
                true,
            ),
            None,
            "editor should route {keyval:?} to the BEAM"
        );
    }

    // Observatory refresh (new offer, shifted row order) preserves focus on the same PID and emits the new offer and row_id.
    sent.borrow_mut().clear();
    let hide_ext = GuiStructuredList {
        surface_id: StructuredListSurface::ExtensionSidebar,
        instance_id: 42,
        placement: StructuredListPlacement::Sidebar,
        offer: 0,
        ..Default::default()
    };
    session.apply(hide_ext, &sidebar, &timeline);
    let inspect_action = || {
        vec![StructuredListControl {
            kind: StructuredListControlKind::RowAction,
            key: Vec::new(),
            label: b"info.circle".to_vec(),
            value: Vec::new(),
            action_id: b"inspect".to_vec(),
            accessibility_label: b"Inspect process".to_vec(),
            tone: StructuredListTone::None,
            flags: 0,
        }]
    };
    let obs_initial = GuiStructuredList {
        surface_id: StructuredListSurface::Observatory,
        instance_id: 0,
        placement: StructuredListPlacement::Sidebar,
        offer: 100,
        focused: 1,
        flags: 0,
        status: StructuredListStatus::Ready,
        title: b"BEAM Observatory".to_vec(),
        replace_rows: 1,
        rows: vec![
            StructuredListRow {
                id: 1,
                flags: ROW_ACTIONABLE,
                title: b"RootSup".to_vec(),
                subtitle: b"Supervisor #PID<0.10.0>".to_vec(),
                actions: inspect_action(),
                ..Default::default()
            },
            StructuredListRow {
                id: 2,
                flags: ROW_ACTIONABLE,
                title: b"WorkerA".to_vec(),
                subtitle: b"Worker #PID<0.20.0>".to_vec(),
                actions: inspect_action(),
                ..Default::default()
            },
        ],
        ..Default::default()
    };
    session.apply(obs_initial, &sidebar, &timeline);
    flush();
    let obs_buttons = buttons_under(&sidebar.widget());
    let worker_a_inspect = obs_buttons
        .iter()
        .filter(|b| b.tooltip_text().as_deref() == Some("Inspect process"))
        .nth(1)
        .expect("WorkerA inspect button");
    assert!(worker_a_inspect.grab_focus());
    flush();
    assert!(sidebar.focus_inside());

    let obs_refreshed = GuiStructuredList {
        surface_id: StructuredListSurface::Observatory,
        instance_id: 0,
        placement: StructuredListPlacement::Sidebar,
        offer: 101,
        focused: 1,
        flags: 0,
        status: StructuredListStatus::Ready,
        title: b"BEAM Observatory".to_vec(),
        replace_rows: 1,
        rows: vec![
            StructuredListRow {
                id: 1,
                flags: ROW_ACTIONABLE,
                title: b"RootSup".to_vec(),
                subtitle: b"Supervisor #PID<0.10.0>".to_vec(),
                actions: inspect_action(),
                ..Default::default()
            },
            StructuredListRow {
                id: 2,
                flags: ROW_ACTIONABLE,
                title: b"WorkerNew".to_vec(),
                subtitle: b"Worker #PID<0.30.0>".to_vec(),
                actions: inspect_action(),
                ..Default::default()
            },
            StructuredListRow {
                id: 3,
                flags: ROW_ACTIONABLE,
                title: b"WorkerA".to_vec(),
                subtitle: b"Worker #PID<0.20.0>".to_vec(),
                badge: b"2 KB".to_vec(),
                actions: inspect_action(),
                ..Default::default()
            },
        ],
        ..Default::default()
    };
    session.apply(obs_refreshed, &sidebar, &timeline);
    settle(&window);
    assert!(
        sidebar.focus_inside(),
        "Observatory refresh keeps focus inside the sidebar; focus={:?}, has_pending_focus={}",
        window.root().and_then(|r| r.focus()),
        sidebar.has_pending_focus()
    );
    let refocused = window
        .root()
        .and_then(|r| r.focus())
        .and_then(|w| w.downcast::<gtk::Button>().ok())
        .expect("refocused Observatory inspect button");
    refocused.emit_clicked();
    assert!(
        sent.borrow().contains(&(
            StructuredListSurface::Observatory.to_wire(),
            101,
            b"inspect".to_vec(),
            3
        )),
        "expected Observatory inspect on offer 101 row 3; refocused tooltip={:?}, sent={:?}",
        refocused.tooltip_text(),
        sent.borrow()
    );

    // Finding 1: Pressing `q` inside a focused Observatory dispatches its Close hint instead of leaking to the editor.
    sent.borrow_mut().clear();
    let obs_with_hint = GuiStructuredList {
        surface_id: StructuredListSurface::Observatory,
        instance_id: 0,
        placement: StructuredListPlacement::Sidebar,
        offer: 102,
        focused: 1,
        flags: 0,
        status: StructuredListStatus::Ready,
        title: b"BEAM Observatory".to_vec(),
        hints: vec![StructuredListHint {
            key: b"q".to_vec(),
            label: b"Close".to_vec(),
            action_id: b"close".to_vec(),
            accessibility_label: b"Close BEAM Observatory".to_vec(),
        }],
        replace_rows: 1,
        rows: vec![StructuredListRow {
            id: 1,
            flags: ROW_ACTIONABLE,
            title: b"WorkerA".to_vec(),
            subtitle: b"Worker #PID<0.20.0>".to_vec(),
            actions: inspect_action(),
            ..Default::default()
        }],
        ..Default::default()
    };
    session.apply(obs_with_hint, &sidebar, &timeline);
    flush();
    assert!(sidebar.focus_inside());
    assert_eq!(
        panels::route_panel_key_press(
            Some(&sidebar),
            Some(&timeline),
            || {
                editor.grab_focus();
            },
            gdk::Key::q,
            gdk::ModifierType::empty(),
            true,
        ),
        Some(glib::Propagation::Stop),
        "q inside Observatory should dispatch its close hint"
    );
    assert!(sent.borrow().contains(&(
        StructuredListSurface::Observatory.to_wire(),
        102,
        b"close".to_vec(),
        0
    )));

    // Finding 2: Removing/disabling a focused Observatory action clears pending focus, and leaving via Escape prevents later refresh from stealing focus.
    let obs_inspect_btn = buttons_under(&sidebar.widget())
        .into_iter()
        .find(|b| b.tooltip_text().as_deref() == Some("Inspect process"))
        .expect("WorkerA inspect button");
    assert!(obs_inspect_btn.grab_focus());
    flush();
    let disabled_inspect = || {
        vec![StructuredListControl {
            kind: StructuredListControlKind::RowAction,
            key: Vec::new(),
            label: b"info.circle".to_vec(),
            value: Vec::new(),
            action_id: b"inspect".to_vec(),
            accessibility_label: b"Inspect process".to_vec(),
            tone: StructuredListTone::None,
            flags: CONTROL_DISABLED,
        }]
    };
    let obs_disabled = GuiStructuredList {
        surface_id: StructuredListSurface::Observatory,
        instance_id: 0,
        placement: StructuredListPlacement::Sidebar,
        offer: 103,
        focused: 1,
        flags: 0,
        status: StructuredListStatus::Ready,
        title: b"BEAM Observatory".to_vec(),
        replace_rows: 1,
        rows: vec![StructuredListRow {
            id: 1,
            flags: ROW_ACTIONABLE,
            title: b"WorkerA".to_vec(),
            subtitle: b"Worker #PID<0.20.0>".to_vec(),
            actions: disabled_inspect(),
            ..Default::default()
        }],
        ..Default::default()
    };
    let panel_had_focus = sidebar.focus_inside();
    assert!(
        panel_had_focus,
        "inspect button should be focused before obs_disabled"
    );
    session.apply(obs_disabled, &sidebar, &timeline);
    flush();
    assert!(
        !sidebar.has_pending_focus(),
        "disabled row action must not leave pending focus behind"
    );
    assert!(
        !sidebar.focus_inside(),
        "disabled row action must clear stale focus out of the sidebar"
    );
    if panel_had_focus
        && !sidebar.has_pending_focus()
        && window.root().and_then(|r| r.focus()).is_none()
    {
        editor.grab_focus();
    }
    flush();
    assert!(
        editor.has_focus(),
        "editor should regain focus after obs_disabled; focus={:?}",
        window.root().and_then(|r| r.focus())
    );
    assert_eq!(
        panels::route_panel_key_press(
            Some(&sidebar),
            Some(&timeline),
            || {
                editor.grab_focus();
            },
            gdk::Key::Escape,
            gdk::ModifierType::empty(),
            true,
        ),
        None,
        "editor now owns Escape after disabled row action handed focus back"
    );
    sent.borrow_mut().clear();
    if let Some(disabled_btn) = buttons_under(&sidebar.widget())
        .into_iter()
        .find(|b| b.tooltip_text().as_deref() == Some("Inspect process"))
    {
        assert!(!disabled_btn.is_sensitive());
        disabled_btn.emit_clicked();
    }
    assert!(
        !sent.borrow().iter().any(|(_, _, a, _)| a == b"inspect"),
        "disabled inspect button must emit no stale inspect action"
    );
    let obs_reenabled = GuiStructuredList {
        surface_id: StructuredListSurface::Observatory,
        instance_id: 0,
        placement: StructuredListPlacement::Sidebar,
        offer: 104,
        focused: 1,
        flags: 0,
        status: StructuredListStatus::Ready,
        title: b"BEAM Observatory".to_vec(),
        replace_rows: 1,
        rows: vec![StructuredListRow {
            id: 1,
            flags: ROW_ACTIONABLE,
            title: b"WorkerA".to_vec(),
            subtitle: b"Worker #PID<0.20.0>".to_vec(),
            actions: inspect_action(),
            ..Default::default()
        }],
        ..Default::default()
    };
    session.apply(obs_reenabled, &sidebar, &timeline);
    flush();
    assert!(
        editor.has_focus(),
        "re-enabling a row action must not pull focus back from the editor"
    );
    assert!(!sidebar.focus_inside());

    // Finding 3: Extension sidebar offer change clears row focus even when replacement shares the visible title.
    let hide_obs = GuiStructuredList {
        surface_id: StructuredListSurface::Observatory,
        instance_id: 0,
        placement: StructuredListPlacement::Sidebar,
        offer: 0,
        ..Default::default()
    };
    session.apply(hide_obs, &sidebar, &timeline);
    let ext_offer_10 = GuiStructuredList {
        surface_id: StructuredListSurface::ExtensionSidebar,
        instance_id: 99,
        placement: StructuredListPlacement::Sidebar,
        offer: 10,
        focused: 1,
        flags: 0,
        status: StructuredListStatus::Ready,
        title: b"Symbols".to_vec(),
        hints: vec![StructuredListHint {
            key: b"q".to_vec(),
            label: b"close".to_vec(),
            action_id: b"close".to_vec(),
            accessibility_label: b"Close Symbols".to_vec(),
        }],
        replace_rows: 1,
        rows: vec![StructuredListRow {
            id: 1,
            flags: ROW_ACTIONABLE,
            title: b"foo/1".to_vec(),
            ..Default::default()
        }],
        ..Default::default()
    };
    session.apply(ext_offer_10, &sidebar, &timeline);
    settle(&window);
    let foo_button = buttons_under(&sidebar.widget())
        .into_iter()
        .find(|b| {
            b.is_visible()
                && b.is_sensitive()
                && b.tooltip_text().as_deref() != Some("Close Symbols (q)")
        })
        .expect("extension foo/1 row button");
    assert!(foo_button.grab_focus());
    flush();
    assert!(sidebar.focus_inside());
    sent.borrow_mut().clear();
    let ext_offer_11 = GuiStructuredList {
        surface_id: StructuredListSurface::ExtensionSidebar,
        instance_id: 99,
        placement: StructuredListPlacement::Sidebar,
        offer: 11,
        focused: 1,
        flags: 0,
        status: StructuredListStatus::Ready,
        title: b"Symbols".to_vec(),
        hints: vec![StructuredListHint {
            key: b"q".to_vec(),
            label: b"close".to_vec(),
            action_id: b"close".to_vec(),
            accessibility_label: b"Close Symbols".to_vec(),
        }],
        replace_rows: 1,
        rows: vec![StructuredListRow {
            id: 1,
            flags: ROW_ACTIONABLE,
            title: b"foo/1".to_vec(),
            ..Default::default()
        }],
        ..Default::default()
    };
    session.apply(ext_offer_11, &sidebar, &timeline);
    flush();
    assert!(
        !sidebar.has_pending_focus(),
        "extension offer change must not retain pending row focus"
    );
    assert!(
        !sidebar.focus_inside(),
        "replacement extension row and Close hint must not inherit focus"
    );
    assert!(
        !sent.borrow().iter().any(|(_, _, a, _)| a == b"close"),
        "losing row identity must not fall back to Close"
    );

    // Hide ExtensionSidebar(99) so active_leading_sidebar shows Observatory for the following checks.
    let hide_ext_99 = GuiStructuredList {
        surface_id: StructuredListSurface::ExtensionSidebar,
        instance_id: 99,
        placement: StructuredListPlacement::Sidebar,
        offer: 0,
        ..Default::default()
    };
    session.apply(hide_ext_99, &sidebar, &timeline);

    // Stale Close hint button bound to offer 150 must not close offer 151.
    let obs_close_hint = || {
        vec![StructuredListHint {
            key: b"q".to_vec(),
            label: b"close".to_vec(),
            action_id: b"close".to_vec(),
            accessibility_label: b"Close BEAM Observatory".to_vec(),
        }]
    };
    let obs_hint_150 = GuiStructuredList {
        surface_id: StructuredListSurface::Observatory,
        instance_id: 0,
        placement: StructuredListPlacement::Sidebar,
        offer: 150,
        focused: 1,
        flags: 0,
        status: StructuredListStatus::Ready,
        title: b"BEAM Observatory".to_vec(),
        hints: obs_close_hint(),
        replace_rows: 1,
        rows: Vec::new(),
        ..Default::default()
    };
    session.apply(obs_hint_150, &sidebar, &timeline);
    settle(&window);
    let old_close_btn = buttons_under(&sidebar.widget())
        .into_iter()
        .find(|b| b.tooltip_text().as_deref() == Some("Close BEAM Observatory (q)"))
        .expect("offer 150 Close button");
    let obs_hint_151 = GuiStructuredList {
        surface_id: StructuredListSurface::Observatory,
        instance_id: 0,
        placement: StructuredListPlacement::Sidebar,
        offer: 151,
        focused: 1,
        flags: 0,
        status: StructuredListStatus::Ready,
        title: b"BEAM Observatory".to_vec(),
        hints: obs_close_hint(),
        replace_rows: 1,
        rows: Vec::new(),
        ..Default::default()
    };
    session.apply(obs_hint_151, &sidebar, &timeline);
    flush();
    sent.borrow_mut().clear();
    old_close_btn.emit_clicked();
    assert!(
        sent.borrow().is_empty(),
        "stale offer 150 Close button must not send close for offer 151: {:?}",
        sent.borrow()
    );
    let new_close_btn = buttons_under(&sidebar.widget())
        .into_iter()
        .find(|b| b.tooltip_text().as_deref() == Some("Close BEAM Observatory (q)"))
        .expect("offer 151 Close button");
    new_close_btn.emit_clicked();
    assert!(sent.borrow().contains(&(
        StructuredListSurface::Observatory.to_wire(),
        151,
        b"close".to_vec(),
        0
    )));

    // Direct click outside the drawer cancels pending row focus before idle/bind runs.
    let obs_click_a = GuiStructuredList {
        surface_id: StructuredListSurface::Observatory,
        instance_id: 0,
        placement: StructuredListPlacement::Sidebar,
        offer: 200,
        focused: 1,
        flags: 0,
        status: StructuredListStatus::Ready,
        title: b"BEAM Observatory".to_vec(),
        replace_rows: 1,
        rows: vec![StructuredListRow {
            id: 1,
            flags: ROW_ACTIONABLE,
            title: b"WorkerA".to_vec(),
            subtitle: b"Worker #PID<0.20.0>".to_vec(),
            actions: inspect_action(),
            ..Default::default()
        }],
        ..Default::default()
    };
    session.apply(obs_click_a, &sidebar, &timeline);
    settle(&window);
    let click_btn = buttons_under(&sidebar.widget())
        .into_iter()
        .find(|b| b.tooltip_text().as_deref() == Some("Inspect process"))
        .expect("WorkerA inspect button");
    assert!(click_btn.grab_focus());
    flush();
    let obs_click_b = GuiStructuredList {
        surface_id: StructuredListSurface::Observatory,
        instance_id: 0,
        placement: StructuredListPlacement::Sidebar,
        offer: 201,
        focused: 1,
        flags: 0,
        status: StructuredListStatus::Ready,
        title: b"BEAM Observatory".to_vec(),
        replace_rows: 1,
        rows: vec![
            StructuredListRow {
                id: 1,
                flags: ROW_ACTIONABLE,
                title: b"WorkerNew".to_vec(),
                subtitle: b"Worker #PID<0.40.0>".to_vec(),
                actions: inspect_action(),
                ..Default::default()
            },
            StructuredListRow {
                id: 2,
                flags: ROW_ACTIONABLE,
                title: b"WorkerA".to_vec(),
                subtitle: b"Worker #PID<0.20.0>".to_vec(),
                actions: inspect_action(),
                ..Default::default()
            },
        ],
        ..Default::default()
    };
    session.apply(obs_click_b, &sidebar, &timeline);
    assert!(editor.grab_focus());
    flush();
    assert!(
        editor.has_focus(),
        "clicking editor while Observatory bind is pending must keep focus in editor"
    );
    assert!(!sidebar.has_pending_focus());

    // Finding 5: Committed key owner (panel_focus_allowed = false) blocks F6 panel cycling.
    assert!(editor.grab_focus());
    flush();
    assert_eq!(
        panels::route_panel_key_press(
            Some(&sidebar),
            Some(&timeline),
            || {
                editor.grab_focus();
            },
            gdk::Key::F6,
            gdk::ModifierType::empty(),
            false,
        ),
        None,
        "Act menu or committed key owner must block F6 panel cycling"
    );
    flush();
    assert!(editor.has_focus());

    // Item 6: Expand/collapse chevron exposes accessible label text reflecting row title and state.
    let obs_collapsed = GuiStructuredList {
        surface_id: StructuredListSurface::Observatory,
        instance_id: 0,
        placement: StructuredListPlacement::Sidebar,
        offer: 250,
        focused: 1,
        flags: 0,
        status: StructuredListStatus::Ready,
        title: b"BEAM Observatory".to_vec(),
        replace_rows: 1,
        rows: vec![StructuredListRow {
            id: 1,
            flags: ROW_ACTIONABLE | ROW_EXPANDABLE,
            title: b"RootSup".to_vec(),
            subtitle: b"Supervisor #PID<0.10.0>".to_vec(),
            ..Default::default()
        }],
        ..Default::default()
    };
    session.apply(obs_collapsed, &sidebar, &timeline);
    flush();
    let has_expand_label = buttons_under(&sidebar.widget())
        .iter()
        .any(|b| b.tooltip_text().as_deref() == Some("Expand RootSup"));
    assert!(
        has_expand_label,
        "collapsed chevron should expose 'Expand RootSup'"
    );

    let obs_expanded = GuiStructuredList {
        surface_id: StructuredListSurface::Observatory,
        instance_id: 0,
        placement: StructuredListPlacement::Sidebar,
        offer: 251,
        focused: 1,
        flags: 0,
        status: StructuredListStatus::Ready,
        title: b"BEAM Observatory".to_vec(),
        replace_rows: 1,
        rows: vec![StructuredListRow {
            id: 1,
            flags: ROW_ACTIONABLE | ROW_EXPANDABLE | ROW_EXPANDED,
            title: b"RootSup".to_vec(),
            subtitle: b"Supervisor #PID<0.10.0>".to_vec(),
            ..Default::default()
        }],
        ..Default::default()
    };
    session.apply(obs_expanded, &sidebar, &timeline);
    flush();
    let has_collapse_label = buttons_under(&sidebar.widget())
        .iter()
        .any(|b| b.tooltip_text().as_deref() == Some("Collapse RootSup"));
    assert!(
        has_collapse_label,
        "expanded chevron should expose 'Collapse RootSup'"
    );

    // Item 5: Observatory preserves user scroll position across sample refreshes for the same selected PID.
    let make_many_rows = |offer: u64, selected_id: u64| {
        let rows: Vec<StructuredListRow> = (1u64..=40)
            .map(|i| StructuredListRow {
                id: i,
                flags: ROW_ACTIONABLE,
                title: format!("Worker {i}").into_bytes(),
                subtitle: format!("Worker #PID<0.{i}.0>").into_bytes(),
                badge: format!("{offer} KB").into_bytes(),
                ..Default::default()
            })
            .collect();
        GuiStructuredList {
            surface_id: StructuredListSurface::Observatory,
            instance_id: 0,
            placement: StructuredListPlacement::Sidebar,
            offer,
            focused: 1,
            flags: 0,
            selected_id,
            status: StructuredListStatus::Ready,
            title: b"BEAM Observatory".to_vec(),
            replace_rows: 1,
            rows,
            ..Default::default()
        }
    };
    session.apply(make_many_rows(300, 1), &sidebar, &timeline);
    settle(&window);
    let scroller = find_scrolled_window(&sidebar.widget()).expect("Observatory ScrolledWindow");
    let vadj = scroller.vadjustment();
    assert!(
        vadj.upper() > vadj.page_size(),
        "Observatory list must overflow vertically to test scroll preservation"
    );
    let scrolled_to = ((vadj.upper() - vadj.page_size()) * 0.5).max(10.0);
    vadj.set_value(scrolled_to);
    settle(&window);
    let baseline = vadj.value();
    assert!(baseline > 0.0);
    session.apply(make_many_rows(301, 1), &sidebar, &timeline);
    settle(&window);
    session.apply(make_many_rows(302, 1), &sidebar, &timeline);
    settle(&window);
    assert!(
        (vadj.value() - baseline).abs() < 1.0,
        "Observatory refreshes with the same selected PID must preserve scroll (was {baseline}, now {})",
        vadj.value()
    );
    session.apply(make_many_rows(303, 40), &sidebar, &timeline);
    settle(&window);
    assert!(
        vadj.value() > baseline,
        "changing selected_id to row 40 should reveal it (baseline {baseline}, now {})",
        vadj.value()
    );

    // Item 3: Refresh moving a focused unselected Observatory row offscreen scrolls it into view and restores focus.
    let make_inspectable_rows = |offer: u64, moved_pid_id: u64| {
        let rows: Vec<StructuredListRow> = (1u64..=40)
            .map(|i| {
                let pid = if i == moved_pid_id {
                    2
                } else if i == 2 && moved_pid_id != 2 {
                    99
                } else {
                    i
                };
                StructuredListRow {
                    id: i,
                    flags: ROW_ACTIONABLE,
                    title: format!("Worker {pid}").into_bytes(),
                    subtitle: format!("Worker #PID<0.{pid}.0>").into_bytes(),
                    actions: inspect_action(),
                    ..Default::default()
                }
            })
            .collect();
        GuiStructuredList {
            surface_id: StructuredListSurface::Observatory,
            instance_id: 0,
            placement: StructuredListPlacement::Sidebar,
            offer,
            focused: 1,
            flags: 0,
            selected_id: 1,
            status: StructuredListStatus::Ready,
            title: b"BEAM Observatory".to_vec(),
            replace_rows: 1,
            rows,
            ..Default::default()
        }
    };
    session.apply(make_inspectable_rows(350, 2), &sidebar, &timeline);
    vadj.set_value(0.0);
    settle(&window);
    let row2_inspect = buttons_under(&sidebar.widget())
        .into_iter()
        .filter(|b| b.tooltip_text().as_deref() == Some("Inspect process"))
        .nth(1)
        .expect("row 2 inspect button");
    assert!(row2_inspect.grab_focus());
    flush();
    assert!(sidebar.focus_inside());
    sent.borrow_mut().clear();
    session.apply(make_inspectable_rows(351, 38), &sidebar, &timeline);
    settle(&window);
    assert!(
        sidebar.focus_inside(),
        "offscreen surviving Observatory row should scroll into view and keep focus; focus={:?}, pending={}",
        window.root().and_then(|r| r.focus()),
        sidebar.has_pending_focus()
    );
    assert!(
        !sidebar.has_pending_focus(),
        "pending focus should clear once offscreen row is revealed and focused"
    );
    let moved_btn = window
        .root()
        .and_then(|r| r.focus())
        .and_then(|w| w.downcast::<gtk::Button>().ok())
        .expect("refocused offscreen row 38 inspect button");
    moved_btn.emit_clicked();
    assert!(
        sent.borrow().contains(&(
            StructuredListSurface::Observatory.to_wire(),
            351,
            b"inspect".to_vec(),
            38
        )),
        "expected inspect on offer 351 row 38, sent={:?}",
        sent.borrow()
    );

    // Item 4: FileTree and Sidebar share one leading slot; Observatory hides FileTree until closed.
    let hide_obs_final = GuiStructuredList {
        surface_id: StructuredListSurface::Observatory,
        instance_id: 0,
        placement: StructuredListPlacement::Sidebar,
        offer: 0,
        ..Default::default()
    };
    session.apply_cmd(
        Command::GuiStructuredList(hide_obs_final),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );
    let open_tree = Command::GuiFileTree(GuiFileTree {
        tree_flags: 0x01,
        tree_state: TreeState::Empty,
        generation: 1,
        selected_id: Vec::new(),
        root: b"/proj".to_vec(),
        tree_width: 240,
        error_reason: Vec::new(),
        rows: Vec::new(),
        empty_list: None,
        close_hint: None,
    });
    session.apply_cmd(open_tree, Some(&file_tree), &sidebar, &timeline);
    flush();
    assert!(file_tree.widget().is_visible());
    assert!(!sidebar.widget().is_visible());

    session.apply_cmd(
        Command::GuiStructuredList(make_many_rows(400, 1)),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );
    flush();
    assert!(!file_tree.widget().is_visible());
    assert!(sidebar.widget().is_visible());

    session.apply_cmd(
        Command::GuiStructuredList(GuiStructuredList {
            surface_id: StructuredListSurface::Observatory,
            instance_id: 0,
            placement: StructuredListPlacement::Sidebar,
            offer: 0,
            ..Default::default()
        }),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );
    flush();
    assert!(file_tree.widget().is_visible());
    assert!(!sidebar.widget().is_visible());

    // Item 3: Custom extension filter/toolbar controls without icon or key keep visible labels in compact headers.
    session.apply_cmd(
        Command::GuiFileTree(GuiFileTree {
            tree_flags: 0,
            tree_state: TreeState::Hidden,
            generation: 5,
            selected_id: Vec::new(),
            root: b"/proj".to_vec(),
            tree_width: 240,
            error_reason: Vec::new(),
            rows: Vec::new(),
            empty_list: None,
            close_hint: None,
        }),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );
    let custom_ext = GuiStructuredList {
        surface_id: StructuredListSurface::ExtensionSidebar,
        instance_id: 120,
        placement: StructuredListPlacement::Sidebar,
        offer: 500,
        focused: 1,
        flags: 0,
        status: StructuredListStatus::Ready,
        title: b"Custom Symbols Panel".to_vec(),
        controls: vec![
            StructuredListControl {
                kind: StructuredListControlKind::Filter,
                key: Vec::new(),
                label: b"All Symbols".to_vec(),
                value: Vec::new(),
                action_id: b"filter_all".to_vec(),
                accessibility_label: b"All Symbols".to_vec(),
                tone: StructuredListTone::None,
                flags: 0,
            },
            StructuredListControl {
                kind: StructuredListControlKind::Filter,
                key: Vec::new(),
                label: b"Functions".to_vec(),
                value: Vec::new(),
                action_id: b"filter_fn".to_vec(),
                accessibility_label: b"Functions".to_vec(),
                tone: StructuredListTone::None,
                flags: 0,
            },
            StructuredListControl {
                kind: StructuredListControlKind::Filter,
                key: Vec::new(),
                label: b"Types".to_vec(),
                value: Vec::new(),
                action_id: b"filter_types".to_vec(),
                accessibility_label: b"Types".to_vec(),
                tone: StructuredListTone::None,
                flags: 0,
            },
            StructuredListControl {
                kind: StructuredListControlKind::Toolbar,
                key: Vec::new(),
                label: b"Refresh".to_vec(),
                value: Vec::new(),
                action_id: b"custom_refresh".to_vec(),
                accessibility_label: b"Refresh".to_vec(),
                tone: StructuredListTone::None,
                flags: 0,
            },
        ],
        replace_rows: 1,
        rows: Vec::new(),
        ..Default::default()
    };
    session.apply_cmd(
        Command::GuiStructuredList(custom_ext),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );
    settle(&window);
    for expected in ["All Symbols", "Functions", "Types", "Refresh"] {
        let kept_visible = buttons_under(&sidebar.widget()).into_iter().any(|btn| {
            let mut stack = vec![btn.upcast::<gtk::Widget>()];
            while let Some(node) = stack.pop() {
                if let Ok(label) = node.clone().downcast::<gtk::Label>()
                    && label.text() == expected
                    && label.is_visible()
                {
                    return true;
                }
                let mut child = node.first_child();
                while let Some(c) = child {
                    stack.push(c.clone());
                    child = c.next_sibling();
                }
            }
            false
        });
        assert!(
            kept_visible,
            "custom extension control '{expected}' must keep a visible label in compact header"
        );
    }

    session.apply_cmd(
        Command::GuiStructuredList(GuiStructuredList {
            surface_id: StructuredListSurface::ExtensionSidebar,
            instance_id: 120,
            placement: StructuredListPlacement::Sidebar,
            offer: 0,
            ..Default::default()
        }),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );

    // Populated Sessions extension sidebar keeps scope filter labels ("All", "Active 6",
    // "Archived") visible on their own row at both default (288 px) and narrow (200 px) widths.
    let sessions_scope = GuiStructuredList {
        surface_id: StructuredListSurface::ExtensionSidebar,
        instance_id: 726_079_627_764_575_566,
        placement: StructuredListPlacement::Sidebar,
        offer: 501,
        focused: 1,
        flags: 0,
        status: StructuredListStatus::Waiting,
        selected_id: 1,
        title: b"minga".to_vec(),
        subtitle: b"\xc2\xb7 Sessions".to_vec(),
        controls: vec![
            StructuredListControl {
                kind: StructuredListControlKind::Toolbar,
                key: b"/".to_vec(),
                label: b"Filter".to_vec(),
                action_id: b"toggle_filter".to_vec(),
                accessibility_label: b"Filter sessions".to_vec(),
                ..Default::default()
            },
            StructuredListControl {
                kind: StructuredListControlKind::Toolbar,
                key: b"F".to_vec(),
                label: b"All projects".to_vec(),
                action_id: b"toggle_projects".to_vec(),
                accessibility_label: b"All projects".to_vec(),
                ..Default::default()
            },
            StructuredListControl {
                kind: StructuredListControlKind::Toolbar,
                key: b"c".to_vec(),
                label: b"New".to_vec(),
                action_id: b"new_session".to_vec(),
                accessibility_label: b"New session".to_vec(),
                ..Default::default()
            },
            StructuredListControl {
                kind: StructuredListControlKind::Toolbar,
                key: b"q".to_vec(),
                label: b"Close".to_vec(),
                action_id: b"close".to_vec(),
                accessibility_label: b"Close".to_vec(),
                ..Default::default()
            },
            StructuredListControl {
                kind: StructuredListControlKind::Filter,
                label: b"All".to_vec(),
                action_id: b"scope_all".to_vec(),
                accessibility_label: b"All".to_vec(),
                flags: 0x01,
                ..Default::default()
            },
            StructuredListControl {
                kind: StructuredListControlKind::Filter,
                key: b"[".to_vec(),
                label: b"Active".to_vec(),
                value: b"6".to_vec(),
                action_id: b"scope_active".to_vec(),
                accessibility_label: b"Active".to_vec(),
                tone: StructuredListTone::Warning,
                ..Default::default()
            },
            StructuredListControl {
                kind: StructuredListControlKind::Filter,
                key: b"]".to_vec(),
                label: b"Archived".to_vec(),
                action_id: b"scope_archived".to_vec(),
                accessibility_label: b"Archived".to_vec(),
                ..Default::default()
            },
        ],
        replace_rows: 1,
        rows: vec![StructuredListRow {
            id: 1,
            flags: ROW_ACTIONABLE | 0x04 | 0x08,
            tone: StructuredListTone::Warning,
            title: b"Audit storyboard spacing".to_vec(),
            subtitle: b"Needs you".to_vec(),
            badge: b"mix test --only integration test/minga_editor/ui/picker/".to_vec(),
            actions: [
                (
                    "approve_once",
                    "Allow once",
                    "y",
                    StructuredListTone::Success,
                ),
                ("view_diff", "Diff", "=", StructuredListTone::None),
                ("deny_once", "Deny", "n", StructuredListTone::Error),
            ]
            .into_iter()
            .map(|(id, label, key, tone)| StructuredListControl {
                kind: StructuredListControlKind::RowAction,
                action_id: id.as_bytes().to_vec(),
                label: label.as_bytes().to_vec(),
                key: key.as_bytes().to_vec(),
                tone,
                ..Default::default()
            })
            .collect(),
            ..Default::default()
        }],
        ..Default::default()
    };
    session.apply_cmd(
        Command::GuiStructuredList(sessions_scope.clone()),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );
    settle(&window);
    let header = widgets_with_class(&sidebar.widget(), "minga-structured-list-header")
        .into_iter()
        .find(|widget| widget.is_mapped())
        .expect("visible Sessions header");
    let frame = std::iter::successors(header.parent(), gtk::Widget::parent)
        .find(|widget| widget.has_css_class("minga-structured-list-sidebar"))
        .expect("Sessions drawer frame");
    let sidebar_widget = sidebar.widget();
    let minga_gtk::style::Rgb(r, g, b) = roles.get(ColorRole::Minga);
    let minga = [r, g, b];
    let pixels = header_pixels(&window, &header);
    assert_ne!(pixels[0], minga, "no accent at the top of the sidebar");
    assert_ne!(pixels[1], minga, "the underline must be exactly 2 px");
    assert_eq!(pixels[2..], [minga, minga]);

    frame.set_state_flags(gtk::StateFlags::BACKDROP, false);
    settle(&window);
    let resting = header_pixels(&window, &header);
    assert!(
        !resting.contains(&minga),
        "inactive window has no underline"
    );
    frame.unset_state_flags(gtk::StateFlags::BACKDROP);
    settle(&window);
    assert_eq!(header_pixels(&window, &header), pixels);

    assert!(editor.grab_focus());
    session.apply_cmd(
        Command::GuiStructuredList(GuiStructuredList {
            focused: 0,
            ..sessions_scope.clone()
        }),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );
    settle(&window);
    assert_eq!(header_pixels(&window, &header), resting);
    let header_button = buttons_under(&header).into_iter().next().unwrap();
    assert!(header_button.grab_focus());
    settle(&window);
    assert_eq!(
        header_pixels(&window, &header),
        pixels,
        "native control focus"
    );
    assert!(
        sidebar
            .extension_rail_keyboard_focus(&session.chrome)
            .is_none()
    );
    assert!(editor.grab_focus());
    settle(&window);
    assert!(editor.has_focus(), "editor regains keyboard focus");
    assert_eq!(
        header_pixels(&window, &header),
        resting,
        "native focus left Sessions"
    );

    session.apply_cmd(
        Command::GuiStructuredList(sessions_scope),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );
    settle(&window);
    let default_editor_width = editor.width();
    for width in [288, 200, 180] {
        assert_eq!(
            sidebar.drag_sidebar_width(width - sidebar_widget.width()),
            Some(width)
        );
        settle(&window);
        assert_eq!(sidebar_widget.width(), width);
        assert_eq!(editor.width() - default_editor_width, 288 - width);
        let header_buttons = buttons_under(&header);
        assert_eq!(header_buttons.len(), 4);
        let mut controls: Vec<_> = header_buttons
            .into_iter()
            .zip([
                b"toggle_filter".as_slice(),
                b"toggle_projects",
                b"new_session",
                b"close",
            ])
            .map(|(button, action_id)| (button, action_id, 0))
            .collect();
        for (label, action_id) in [
            ("Allow once", b"approve_once".as_slice()),
            ("Diff", b"view_diff"),
            ("Deny", b"deny_once"),
        ] {
            let button = buttons_under(&sidebar_widget)
                .into_iter()
                .find(|button| button_has_text(button, label))
                .expect("visible approval control");
            controls.push((button, action_id, 1));
        }
        sent.borrow_mut().clear();
        for (button, action_id, row_id) in controls {
            let bounds = button
                .compute_bounds(&sidebar_widget)
                .expect("control bounds");
            assert!(button.is_mapped() && button.is_sensitive());
            assert!(
                bounds.x() >= 0.0 && bounds.x() + bounds.width() <= width as f32,
                "control {action_id:?} is clipped at {width}px: {bounds:?}"
            );
            assert!(button.grab_focus(), "keyboard must reach {action_id:?}");
            assert!(button.has_focus());
            let before_activation = sent.borrow().len();
            assert!(button.activate(), "keyboard must activate {action_id:?}");
            let deadline = Instant::now() + Duration::from_secs(2);
            while sent.borrow().len() == before_activation {
                assert!(
                    Instant::now() < deadline,
                    "activation did not send {action_id:?}"
                );
                settle(&window);
            }
            assert_eq!(
                sent.borrow().last(),
                Some(&(7, 501, action_id.to_vec(), row_id))
            );
        }
        for expected in ["All", "Active 6", "Archived"] {
            let label_visible = buttons_under(&sidebar.widget()).into_iter().any(|btn| {
                let mut stack = vec![btn.upcast::<gtk::Widget>()];
                while let Some(node) = stack.pop() {
                    if let Ok(label) = node.clone().downcast::<gtk::Label>()
                        && label.text() == expected
                        && label.is_visible()
                    {
                        return true;
                    }
                    let mut child = node.first_child();
                    while let Some(c) = child {
                        stack.push(c.clone());
                        child = c.next_sibling();
                    }
                }
                false
            });
            assert!(
                label_visible,
                "Sessions scope control '{expected}' must keep visible label at width {width}px"
            );
        }
    }
    sidebar.reset_sidebar_width();

    // Hide Sessions before divider resize and current-vs-selected checks.
    session.apply_cmd(
        Command::GuiStructuredList(GuiStructuredList {
            surface_id: StructuredListSurface::ExtensionSidebar,
            instance_id: 726_079_627_764_575_566,
            placement: StructuredListPlacement::Sidebar,
            offer: 0,
            ..Default::default()
        }),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );

    // Leading-slot sidebar resize divider persists across refreshes and switches, clamps, and resets.
    let divider = sidebar.sidebar_divider().expect("sidebar resize divider");
    let obs_resize = |offer| GuiStructuredList {
        surface_id: StructuredListSurface::Observatory,
        instance_id: 0,
        placement: StructuredListPlacement::Sidebar,
        offer,
        focused: 1,
        flags: 0,
        status: StructuredListStatus::Ready,
        title: b"BEAM Observatory".to_vec(),
        subtitle: b"24.5 MB".to_vec(),
        replace_rows: 1,
        rows: vec![StructuredListRow {
            id: 1,
            flags: ROW_ACTIONABLE,
            title: b"Root".to_vec(),
            subtitle: b"Supervisor #PID<0.1.0>".to_vec(),
            ..Default::default()
        }],
        ..Default::default()
    };
    session.apply_cmd(
        Command::GuiStructuredList(obs_resize(600)),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );
    settle(&window);
    let widget_has_visible_label = |root: &gtk::Widget, needle: &str| {
        let mut stack = vec![root.clone()];
        while let Some(node) = stack.pop() {
            if let Ok(label) = node.clone().downcast::<gtk::Label>()
                && label.text() == needle
                && label.is_visible()
            {
                return true;
            }
            let mut child = node.first_child();
            while let Some(c) = child {
                stack.push(c.clone());
                child = c.next_sibling();
            }
        }
        false
    };
    assert!(
        widget_has_visible_label(&sidebar.widget(), "24.5 MB"),
        "Observatory header subtitle must be visible"
    );
    assert!(
        divider.is_visible(),
        "sidebar resize divider must be visible"
    );
    assert_eq!(sidebar.drag_sidebar_width(-80), Some(336));
    settle(&window);

    session.apply_cmd(
        Command::GuiStructuredList(obs_resize(601)),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );
    settle(&window);
    let sb_width = sidebar.widget().width();
    assert!(
        (sb_width - 336).abs() <= 4,
        "Observatory refresh must preserve user-resized width ~336, got {sb_width}"
    );
    let sb_bounds = sidebar
        .widget()
        .compute_bounds(&body_box)
        .expect("resized sidebar bounds");
    let ed_bounds = editor
        .compute_bounds(&body_box)
        .expect("editor bounds beside resized sidebar");
    assert!(
        ed_bounds.x() >= sb_bounds.x() + sb_bounds.width(),
        "editor must not overlap resized sidebar: editor_x={} sidebar_right={}",
        ed_bounds.x(),
        sb_bounds.x() + sb_bounds.width()
    );

    let ext_resize = |offer| GuiStructuredList {
        surface_id: StructuredListSurface::ExtensionSidebar,
        instance_id: 201,
        placement: StructuredListPlacement::Sidebar,
        offer,
        focused: 1,
        flags: 0,
        status: StructuredListStatus::Ready,
        title: b"Resizable Ext".to_vec(),
        replace_rows: 1,
        rows: vec![StructuredListRow {
            id: 1,
            flags: ROW_ACTIONABLE,
            title: b"Item".to_vec(),
            ..Default::default()
        }],
        ..Default::default()
    };
    session.apply_cmd(
        Command::GuiStructuredList(ext_resize(700)),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );
    settle(&window);
    assert_eq!(sidebar.widget().width(), 336);
    session.apply_cmd(
        Command::GuiStructuredList(ext_resize(701)),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );
    settle(&window);
    assert_eq!(sidebar.widget().width(), 336);
    assert_eq!(sidebar.drag_sidebar_width(-500), Some(180));
    assert_eq!(sidebar.drag_sidebar_width(1000), Some(560));
    sidebar.reset_sidebar_width();
    settle(&window);
    assert_eq!(sidebar.widget().width(), 288);

    // Extension sidebar distinguishes current_id from selected_id visually and via CSS classes.
    session.apply_cmd(
        Command::GuiStructuredList(GuiStructuredList {
            surface_id: StructuredListSurface::ExtensionSidebar,
            instance_id: 201,
            placement: StructuredListPlacement::Sidebar,
            offer: 0,
            ..Default::default()
        }),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );
    session.apply_cmd(
        Command::GuiStructuredList(GuiStructuredList {
            surface_id: StructuredListSurface::ExtensionSidebar,
            instance_id: 202,
            placement: StructuredListPlacement::Sidebar,
            offer: 800,
            focused: 1,
            flags: 0,
            status: StructuredListStatus::Ready,
            selected_id: 1,
            current_id: 2,
            title: b"Outline".to_vec(),
            subtitle: b"Workspace symbols".to_vec(),
            replace_rows: 1,
            rows: vec![
                StructuredListRow {
                    id: 1,
                    flags: ROW_ACTIONABLE,
                    title: b"Alpha".to_vec(),
                    ..Default::default()
                },
                StructuredListRow {
                    id: 2,
                    flags: ROW_ACTIONABLE,
                    title: b"Beta".to_vec(),
                    ..Default::default()
                },
            ],
            ..Default::default()
        }),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );
    settle(&window);
    assert!(
        widget_has_visible_label(&sidebar.widget(), "Workspace symbols"),
        "Extension sidebar header subtitle must be visible"
    );
    let has_label =
        |root: &gtk::Button, needle: &str| widget_has_visible_label(root.upcast_ref(), needle);
    let sb_rows = buttons_under(&sidebar.widget());
    let alpha_btn = sb_rows
        .iter()
        .find(|b| has_label(b, "Alpha"))
        .expect("Alpha row button");
    let beta_btn = sb_rows
        .iter()
        .find(|b| has_label(b, "Beta"))
        .expect("Beta row button");
    assert!(alpha_btn.has_css_class("minga-structured-list-selected"));
    assert!(!alpha_btn.has_css_class("minga-structured-list-current"));
    assert!(beta_btn.has_css_class("minga-structured-list-current"));
    assert!(!beta_btn.has_css_class("minga-structured-list-selected"));
    assert!(
        has_label(beta_btn, "●"),
        "current extension row without icon must show accent dot marker"
    );

    // Inline set_query filter entry owns native typing input and emits SurfaceActionPayload (0x8A),
    // and banner renders above rows with its own click action.
    session.apply_cmd(
        Command::GuiStructuredList(GuiStructuredList {
            surface_id: StructuredListSurface::ExtensionSidebar,
            instance_id: 202,
            placement: StructuredListPlacement::Sidebar,
            offer: 801,
            focused: 1,
            flags: 0,
            status: StructuredListStatus::Ready,
            selected_id: 1,
            current_id: 2,
            title: b"Sessions".to_vec(),
            controls: vec![StructuredListControl {
                kind: StructuredListControlKind::Filter,
                flags: 0x01,
                label: b"Filter...".to_vec(),
                action_id: b"set_query".to_vec(),
                ..Default::default()
            }],
            banner: minga_wire::generated::messages::StructuredListBanner {
                id: 1,
                message: b"Read-only peek".to_vec(),
                action_label: b"Switch project".to_vec(),
                action_id: b"switch_project".to_vec(),
                ..Default::default()
            },
            replace_rows: 1,
            rows: vec![StructuredListRow {
                id: 1,
                flags: ROW_ACTIONABLE | 0x04 | 0x08,
                glyph: minga_wire::generated::enums::StructuredListGlyph::Waiting,
                tone: StructuredListTone::Warning,
                title: b"Refactor picker".to_vec(),
                badge: b"mix test --only integration".to_vec(),
                actions: vec![StructuredListControl {
                    kind: StructuredListControlKind::RowAction,
                    key: b"y".to_vec(),
                    label: b"Allow once".to_vec(),
                    action_id: b"approve_once".to_vec(),
                    tone: StructuredListTone::Success,
                    ..Default::default()
                }],
                ..Default::default()
            }],
            ..Default::default()
        }),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );
    settle(&window);
    assert!(
        widget_has_visible_label(&sidebar.widget(), "Read-only peek"),
        "banner message must render above rows"
    );
    let entry = find_entry(&sidebar.widget()).expect("visible set_query GtkEntry");
    entry.grab_focus();
    settle(&window);
    assert!(
        sidebar.text_entry_focused(),
        "focused set_query GtkEntry must bypass editor key interception"
    );
    assert!(
        sidebar
            .extension_rail_keyboard_focus(&session.chrome)
            .is_none()
    );

    // While the filter entry has focus, normal typing (even a hint key like 'q') and Ctrl+A
    // must proceed to the entry, while Escape and F6 still run panel focus routing.
    let restored = std::cell::Cell::new(false);
    assert_eq!(
        panels::route_panel_key_press(
            Some(&sidebar),
            Some(&timeline),
            || restored.set(true),
            gdk::Key::q,
            gdk::ModifierType::empty(),
            true,
        ),
        Some(glib::Propagation::Proceed),
        "typing 'q' into focused filter entry must proceed to the entry"
    );
    assert!(!restored.get());
    assert_eq!(
        panels::route_panel_key_press(
            Some(&sidebar),
            Some(&timeline),
            || restored.set(true),
            gdk::Key::a,
            gdk::ModifierType::CONTROL_MASK,
            true,
        ),
        Some(glib::Propagation::Proceed),
        "Ctrl+A inside focused filter entry must proceed to the entry"
    );
    assert!(!restored.get());
    sent.borrow_mut().clear();
    entry.set_text("abc");
    settle(&window);
    assert_eq!(
        panels::route_panel_key_press(
            Some(&sidebar),
            Some(&timeline),
            || restored.set(true),
            gdk::Key::Escape,
            gdk::ModifierType::empty(),
            true,
        ),
        Some(glib::Propagation::Stop),
        "Escape inside focused filter entry must stop propagation and restore editor focus"
    );
    assert!(restored.get(), "Escape must invoke restore_editor_focus");
    assert_eq!(
        entry.text().as_str(),
        "",
        "Escape must clear the filter entry text"
    );
    assert!(
        sent.borrow()
            .iter()
            .any(|(surface_id, offer, action_id, row_id)| {
                *surface_id == 7 && *offer == 801 && action_id == b"clear_filter" && *row_id == 0
            }),
        "Escape inside focused filter entry must emit clear_filter, got: {:?}",
        sent.borrow()
    );
    assert!(editor.grab_focus());
    settle(&window);
    assert_eq!(
        panels::route_panel_key_press(
            Some(&sidebar),
            Some(&timeline),
            || restored.set(true),
            gdk::Key::j,
            gdk::ModifierType::empty(),
            true,
        ),
        None,
        "after Escape restores editor focus, 'j' must reach the editor/BEAM"
    );

    // Return inside focused filter entry emits finish_filter, retains text, and restores editor focus.
    restored.set(false);
    session.apply_cmd(
        Command::GuiStructuredList(GuiStructuredList {
            surface_id: StructuredListSurface::ExtensionSidebar,
            instance_id: 202,
            placement: StructuredListPlacement::Sidebar,
            offer: 800,
            focused: 1,
            flags: 0,
            status: StructuredListStatus::Ready,
            selected_id: 1,
            current_id: 2,
            title: b"Sessions".to_vec(),
            controls: vec![StructuredListControl {
                kind: StructuredListControlKind::Filter,
                flags: 0,
                label: b"Filter...".to_vec(),
                value: b"keep".to_vec(),
                action_id: b"set_query".to_vec(),
                ..Default::default()
            }],
            replace_rows: 1,
            rows: vec![],
            ..Default::default()
        }),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );
    settle(&window);
    session.apply_cmd(
        Command::GuiStructuredList(GuiStructuredList {
            surface_id: StructuredListSurface::ExtensionSidebar,
            instance_id: 202,
            placement: StructuredListPlacement::Sidebar,
            offer: 801,
            focused: 1,
            flags: 0,
            status: StructuredListStatus::Ready,
            selected_id: 1,
            current_id: 2,
            title: b"Sessions".to_vec(),
            controls: vec![StructuredListControl {
                kind: StructuredListControlKind::Filter,
                flags: 0x01,
                label: b"Filter...".to_vec(),
                value: b"keep".to_vec(),
                action_id: b"set_query".to_vec(),
                ..Default::default()
            }],
            replace_rows: 1,
            rows: vec![],
            ..Default::default()
        }),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );
    settle(&window);
    assert!(sidebar.text_entry_focused());
    sent.borrow_mut().clear();
    assert_eq!(
        panels::route_panel_key_press(
            Some(&sidebar),
            Some(&timeline),
            || restored.set(true),
            gdk::Key::Return,
            gdk::ModifierType::empty(),
            true,
        ),
        Some(glib::Propagation::Stop),
        "Return inside focused filter entry must stop propagation and restore editor focus"
    );
    assert!(restored.get(), "Return must invoke restore_editor_focus");
    assert_eq!(
        entry.text().as_str(),
        "keep",
        "Return must retain the filter entry text"
    );
    assert!(
        sent.borrow()
            .iter()
            .any(|(surface_id, offer, action_id, row_id)| {
                *surface_id == 7 && *offer == 801 && action_id == b"finish_filter" && *row_id == 0
            }),
        "Return inside focused filter entry must emit finish_filter, got: {:?}",
        sent.borrow()
    );
    assert!(editor.grab_focus());
    settle(&window);
    assert_eq!(
        panels::route_panel_key_press(
            Some(&sidebar),
            Some(&timeline),
            || restored.set(true),
            gdk::Key::j,
            gdk::ModifierType::empty(),
            true,
        ),
        None,
        "after Return restores editor focus, 'j' must reach the editor/BEAM"
    );

    restored.set(false);
    // Re-activate filter editing with CONTROL_ACTIVE so query_active is true before F6 blurs it.
    session.apply_cmd(
        Command::GuiStructuredList(GuiStructuredList {
            surface_id: StructuredListSurface::ExtensionSidebar,
            instance_id: 202,
            placement: StructuredListPlacement::Sidebar,
            offer: 800,
            focused: 1,
            flags: 0,
            status: StructuredListStatus::Ready,
            selected_id: 1,
            current_id: 2,
            title: b"Sessions".to_vec(),
            controls: vec![StructuredListControl {
                kind: StructuredListControlKind::Filter,
                flags: 0,
                label: b"Filter...".to_vec(),
                value: b"".to_vec(),
                action_id: b"set_query".to_vec(),
                ..Default::default()
            }],
            replace_rows: 1,
            rows: vec![],
            ..Default::default()
        }),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );
    settle(&window);
    session.apply_cmd(
        Command::GuiStructuredList(GuiStructuredList {
            surface_id: StructuredListSurface::ExtensionSidebar,
            instance_id: 202,
            placement: StructuredListPlacement::Sidebar,
            offer: 801,
            focused: 1,
            flags: 0,
            status: StructuredListStatus::Ready,
            selected_id: 1,
            current_id: 2,
            title: b"Sessions".to_vec(),
            controls: vec![StructuredListControl {
                kind: StructuredListControlKind::Filter,
                flags: 0x01,
                label: b"Filter...".to_vec(),
                value: b"".to_vec(),
                action_id: b"set_query".to_vec(),
                ..Default::default()
            }],
            replace_rows: 1,
            rows: vec![],
            ..Default::default()
        }),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );
    settle(&window);
    assert!(sidebar.text_entry_focused());
    sent.borrow_mut().clear();
    assert_eq!(
        panels::route_panel_key_press(
            Some(&sidebar),
            Some(&timeline),
            || restored.set(true),
            gdk::Key::F6,
            gdk::ModifierType::empty(),
            true,
        ),
        Some(glib::Propagation::Stop),
        "F6 inside focused filter entry must cycle panel focus"
    );
    settle(&window);
    assert!(
        restored.get() || !sidebar.text_entry_focused(),
        "F6 must move focus away from the filter entry"
    );
    assert_eq!(
        sent.borrow()
            .iter()
            .filter(|(surface_id, offer, action_id, row_id)| {
                *surface_id == 7 && *offer == 801 && action_id == b"finish_filter" && *row_id == 0
            })
            .count(),
        1,
        "blurring an active filter entry via F6 must emit finish_filter once, got: {:?}",
        sent.borrow()
    );

    entry.grab_focus();
    settle(&window);
    assert!(sidebar.text_entry_focused());
    sent.borrow_mut().clear();
    payloads.borrow_mut().clear();
    entry.set_text("picker");
    settle(&window);
    assert!(
        payloads
            .borrow()
            .iter()
            .any(|(surface_id, offer, action_id, row_id, aux_id, payload)| {
                *surface_id == 7
                    && *offer == 801
                    && action_id == b"set_query"
                    && *row_id == 0
                    && *aux_id == 0
                    && payload == b"picker"
            }),
        "typing into the sidebar filter entry must emit SurfaceActionPayload set_query, got: {:?}",
        payloads.borrow()
    );

    // Two edits before the first filtered frame returns: stale echo "a" on offer 802 must
    // preserve the local draft "ab" and resend it against offer 802, then clear once 803 echoes "ab".
    let sessions_with_query = |offer: u64, value: &[u8]| {
        Command::GuiStructuredList(GuiStructuredList {
            surface_id: StructuredListSurface::ExtensionSidebar,
            instance_id: 202,
            placement: StructuredListPlacement::Sidebar,
            offer,
            focused: 1,
            flags: 0,
            status: StructuredListStatus::Ready,
            selected_id: 1,
            current_id: 2,
            title: b"Sessions".to_vec(),
            controls: vec![StructuredListControl {
                kind: StructuredListControlKind::Filter,
                flags: 0x01,
                label: b"Filter...".to_vec(),
                value: value.to_vec(),
                action_id: b"set_query".to_vec(),
                ..Default::default()
            }],
            replace_rows: 1,
            rows: vec![],
            ..Default::default()
        })
    };
    session.apply_cmd(
        sessions_with_query(801, b""),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );
    settle(&window);
    payloads.borrow_mut().clear();
    entry.set_text("a");
    entry.set_text("ab");
    settle(&window);
    assert_eq!(entry.text().as_str(), "ab");
    payloads.borrow_mut().clear();

    session.apply_cmd(
        sessions_with_query(802, b"a"),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );
    settle(&window);
    assert_eq!(
        entry.text().as_str(),
        "ab",
        "stale offer echoing \"a\" must not overwrite local draft \"ab\""
    );
    assert!(
        payloads
            .borrow()
            .iter()
            .any(|(surface_id, offer, action_id, row_id, aux_id, payload)| {
                *surface_id == 7
                    && *offer == 802
                    && action_id == b"set_query"
                    && *row_id == 0
                    && *aux_id == 0
                    && payload == b"ab"
            }),
        "stale offer must resend \"ab\" against offer 802, got: {:?}",
        payloads.borrow()
    );

    payloads.borrow_mut().clear();
    session.apply_cmd(
        sessions_with_query(803, b"ab"),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );
    settle(&window);
    assert_eq!(entry.text().as_str(), "ab");
    assert!(
        payloads.borrow().is_empty(),
        "matching echo on offer 803 must not resend set_query, got: {:?}",
        payloads.borrow()
    );

    // Transitioning set_query from inactive -> CONTROL_ACTIVE while focused auto-focuses the entry.
    let sessions_inactive_filter = Command::GuiStructuredList(GuiStructuredList {
        surface_id: StructuredListSurface::ExtensionSidebar,
        instance_id: 202,
        placement: StructuredListPlacement::Sidebar,
        offer: 804,
        focused: 1,
        flags: 0,
        status: StructuredListStatus::Ready,
        selected_id: 1,
        current_id: 2,
        title: b"Sessions".to_vec(),
        controls: vec![StructuredListControl {
            kind: StructuredListControlKind::Filter,
            flags: 0,
            label: b"Filter...".to_vec(),
            value: b"ab".to_vec(),
            action_id: b"set_query".to_vec(),
            ..Default::default()
        }],
        replace_rows: 1,
        rows: vec![],
        ..Default::default()
    });
    session.apply_cmd(
        sessions_inactive_filter,
        Some(&file_tree),
        &sidebar,
        &timeline,
    );
    settle(&window);
    assert!(timeline.focus_first_control());
    settle(&window);
    assert!(!sidebar.text_entry_focused());

    session.apply_cmd(
        sessions_with_query(805, b"ab"),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );
    settle(&window);
    assert!(
        sidebar.text_entry_focused(),
        "activating set_query on a focused sidebar must auto-focus the native GtkEntry"
    );

    // Rapid typing followed immediately by Return on the same offer emits both set_query and finish_filter.
    sent.borrow_mut().clear();
    payloads.borrow_mut().clear();
    entry.set_text("fast");
    assert_eq!(
        panels::route_panel_key_press(
            Some(&sidebar),
            Some(&timeline),
            || restored.set(true),
            gdk::Key::Return,
            gdk::ModifierType::empty(),
            true,
        ),
        Some(glib::Propagation::Stop)
    );
    assert!(payloads.borrow().iter().any(|(s, o, a, r, aux, p)| {
        *s == 7 && *o == 805 && a == b"set_query" && *r == 0 && *aux == 0 && p == b"fast"
    }));
    assert!(
        sent.borrow()
            .iter()
            .any(|(s, o, a, r)| { *s == 7 && *o == 805 && a == b"finish_filter" && *r == 0 })
    );

    // Rapid typing followed immediately by Escape clears entry text and discards pending draft across stale echo.
    session.apply_cmd(
        sessions_with_query(806, b"fast"),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );
    settle(&window);
    session.apply_cmd(
        Command::GuiStructuredList(GuiStructuredList {
            surface_id: StructuredListSurface::ExtensionSidebar,
            instance_id: 202,
            placement: StructuredListPlacement::Sidebar,
            offer: 807,
            focused: 1,
            flags: 0,
            status: StructuredListStatus::Ready,
            selected_id: 1,
            current_id: 2,
            title: b"Sessions".to_vec(),
            controls: vec![StructuredListControl {
                kind: StructuredListControlKind::Filter,
                flags: 0,
                label: b"Filter...".to_vec(),
                value: b"fast".to_vec(),
                action_id: b"set_query".to_vec(),
                ..Default::default()
            }],
            replace_rows: 1,
            rows: vec![],
            ..Default::default()
        }),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );
    settle(&window);
    session.apply_cmd(
        sessions_with_query(808, b"fast"),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );
    settle(&window);
    sent.borrow_mut().clear();
    payloads.borrow_mut().clear();
    entry.set_text("abort");
    assert_eq!(
        panels::route_panel_key_press(
            Some(&sidebar),
            Some(&timeline),
            || restored.set(true),
            gdk::Key::Escape,
            gdk::ModifierType::empty(),
            true,
        ),
        Some(glib::Propagation::Stop)
    );
    assert_eq!(entry.text().as_str(), "");
    assert!(
        sent.borrow()
            .iter()
            .any(|(s, o, a, r)| { *s == 7 && *o == 808 && a == b"clear_filter" && *r == 0 })
    );
    payloads.borrow_mut().clear();
    session.apply_cmd(
        sessions_with_query(809, b"a"),
        Some(&file_tree),
        &sidebar,
        &timeline,
    );
    settle(&window);
    assert!(
        payloads.borrow().is_empty(),
        "stale echo after Escape must not resend discarded draft, got: {:?}",
        payloads.borrow()
    );
}

fn widgets_with_class(root: &gtk::Widget, class: &str) -> Vec<gtk::Widget> {
    let mut out = Vec::new();
    let mut stack = vec![root.clone()];
    while let Some(widget) = stack.pop() {
        if !widget.is_visible() {
            continue;
        }
        if widget.has_css_class(class) {
            out.push(widget.clone());
        }
        let mut child = widget.last_child();
        while let Some(current) = child {
            stack.push(current.clone());
            child = current.prev_sibling();
        }
    }
    out
}

fn find_secondary_click(widget: &gtk::Widget) -> Option<gtk::GestureClick> {
    let controllers = widget.observe_controllers();
    (0..controllers.n_items())
        .filter_map(|i| controllers.item(i))
        .filter_map(|o| o.downcast::<gtk::GestureClick>().ok())
        .find(|g| g.button() == gdk::BUTTON_SECONDARY)
}
