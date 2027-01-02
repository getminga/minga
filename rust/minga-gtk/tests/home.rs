//! Headless Xvfb GTK4 widget tests for `HomeSurface` (#6126).
//!
//! Covers replacing a selection in one GTK edit transaction, as paste does: Home emits one `composer_change` and restores the original draft when the BEAM rejects an oversized edit.

#[path = "support/xserver.rs"]
mod xserver;

use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::future::Future;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::process::Command as ProcessCommand;
use std::rc::Rc;
use std::task::{Context, Poll, Waker};
use std::time::{Duration, Instant};

use gtk::gdk::subclass::prelude::ContentProviderImpl;
use gtk::glib::subclass::prelude::*;
use gtk::prelude::*;
use gtk::{gdk, gio, glib, graphene};
use gtk4 as gtk;
use minga_gtk::shell::chrome::Chrome;
use minga_gtk::shell::intents::IntentSink;
use minga_gtk::style::{RoleColors, Stylesheet, bundled_themes};
use minga_gtk::surface::agent::drop::DropVerdict;
use minga_gtk::surface::home::{
    HOME_DROP_ID_MASK, HomeSurface, MAX_COMPOSER_BYTES, PLACE_FOLDER, PROVIDER_INSTALLING,
};
use minga_gtk::surface::{Presented, Surface};
use minga_model::design_tokens::ColorRole;
use minga_model::{Frame, FrameEnd, Model, Status};
use minga_reference::build::{theme, theme_slots};
use minga_reference::frame::{Frame as ReferenceFrame, FrameEnd as ReferenceEnd};
use minga_wire::Command;
use minga_wire::hand::gui_drop_result::{DropOutcome, GuiDropResult};
use minga_wire::hand::gui_empty_state::{
    EmptyStateHome, EmptyStateItem, EmptyStateSection, GuiEmptyState, HomeComposerImage, ItemKind,
    SectionId,
};
use minga_wire::hand::gui_theme::{GuiTheme, ThemeSlot};
use minga_wire::outbound::{
    DropTarget, GuiAction, MAX_DROP_IMAGE_BYTES, Outbound, SINGLETON_OFFER, SURFACE_EMPTY_STATE,
    encode_outbound,
};

const CHILD: &str = "MINGA_HOME_TEST_CHILD";
const CAPTURE_ENV: &str = "MINGA_CAPTURE_DIR";

#[derive(Default)]
struct GateState {
    released: Cell<bool>,
    waker: RefCell<Option<Waker>>,
}

impl GateState {
    fn release(&self) {
        self.released.set(true);
        if let Some(w) = self.waker.borrow_mut().take() {
            w.wake();
        }
    }
}

struct WaitForGate(Rc<GateState>);

impl Future for WaitForGate {
    type Output = ();
    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<()> {
        if self.0.released.get() {
            Poll::Ready(())
        } else {
            *self.0.waker.borrow_mut() = Some(cx.waker().clone());
            Poll::Pending
        }
    }
}

mod delayed_png_provider {
    use super::*;

    #[derive(Default)]
    pub struct DelayedPngProvider {
        pub(super) gate: RefCell<Option<Rc<GateState>>>,
    }

    #[glib::object_subclass]
    impl ObjectSubclass for DelayedPngProvider {
        const NAME: &'static str = "MingaTestDelayedPngProvider";
        type Type = super::DelayedPngProvider;
        type ParentType = gdk::ContentProvider;
    }

    impl ObjectImpl for DelayedPngProvider {}

    impl ContentProviderImpl for DelayedPngProvider {
        fn formats(&self) -> gdk::ContentFormats {
            gdk::ContentFormatsBuilder::new()
                .add_mime_type("image/png")
                .build()
        }

        fn write_mime_type_future(
            &self,
            _mime_type: &str,
            stream: &gio::OutputStream,
            io_priority: glib::Priority,
        ) -> Pin<Box<dyn Future<Output = Result<(), glib::Error>> + 'static>> {
            let gate = self
                .gate
                .borrow()
                .clone()
                .expect("DelayedPngProvider gate initialized");
            let stream = stream.clone();
            Box::pin(async move {
                WaitForGate(gate).await;
                let bytes = glib::Bytes::from_static(b"\x89PNG\r\n\x1a\nheld-png");
                stream.write_bytes_future(&bytes, io_priority).await?;
                stream.close_future(io_priority).await?;
                Ok(())
            })
        }
    }
}

glib::wrapper! {
    pub struct DelayedPngProvider(ObjectSubclass<delayed_png_provider::DelayedPngProvider>)
        @extends gdk::ContentProvider;
}

impl DelayedPngProvider {
    fn new(gate: Rc<GateState>) -> Self {
        let obj: Self = glib::Object::new();
        *obj.imp().gate.borrow_mut() = Some(gate);
        obj
    }
}

fn main() {
    if std::env::var_os(CHILD).is_some() {
        child();
        return;
    }
    let server = xserver::XServer::start();
    let mut cmd = ProcessCommand::new(std::env::current_exe().expect("the test binary"));
    cmd.env(CHILD, "1")
        .env("DISPLAY", &server.display)
        .env("GDK_BACKEND", "x11")
        .env("GSK_RENDERER", "cairo")
        .env("GDK_DISABLE", "gl,vulkan")
        .env("LIBGL_ALWAYS_SOFTWARE", "1")
        .env("GSETTINGS_BACKEND", "memory")
        .env("GTK_THEME", "Adwaita")
        .env("GTK_A11Y", "none")
        .env_remove("WAYLAND_DISPLAY");
    if let Some(dir) = std::env::var_os(CAPTURE_ENV) {
        cmd.env(CAPTURE_ENV, dir);
    }
    let output = cmd.output().expect("the child runs");
    print!("{}", String::from_utf8_lossy(&output.stdout));
    assert!(
        output.status.success(),
        "home widget test failed:\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
    println!("test home ... ok");
}

fn find_descendant<T: IsA<gtk::Widget>>(root: &gtk::Widget) -> Option<T> {
    find_descendant_matching(root, &|_| true)
}

fn collect_descendants_matching<T: IsA<gtk::Widget>>(
    root: &gtk::Widget,
    pred: &impl Fn(&T) -> bool,
    out: &mut Vec<T>,
) {
    if let Ok(typed) = root.clone().downcast::<T>()
        && pred(&typed)
    {
        out.push(typed);
    }
    let mut child = root.first_child();
    while let Some(c) = child {
        collect_descendants_matching::<T>(&c, pred, out);
        child = c.next_sibling();
    }
}

fn find_descendant_matching<T: IsA<gtk::Widget>>(
    root: &gtk::Widget,
    pred: &impl Fn(&T) -> bool,
) -> Option<T> {
    if let Ok(typed) = root.clone().downcast::<T>()
        && pred(&typed)
    {
        return Some(typed);
    }
    let mut child = root.first_child();
    while let Some(c) = child {
        if let Some(found) = find_descendant_matching::<T>(&c, pred) {
            return Some(found);
        }
        child = c.next_sibling();
    }
    None
}

fn stage_home(model: &mut Model, chrome: &Chrome, seq: u32, home: EmptyStateHome) -> Chrome {
    stage_home_with_theme(model, chrome, seq, home, theme(1))
}

fn gui_theme_from_roles(roles: &RoleColors) -> Command {
    let by_slot: HashMap<u8, (u8, u8, u8)> = ColorRole::ALL
        .iter()
        .map(|&role| {
            let rgb = roles.get(role);
            (role.slot(), (rgb.0, rgb.1, rgb.2))
        })
        .collect();
    let slots: Vec<ThemeSlot> = theme_slots(1)
        .into_iter()
        .map(|mut slot| {
            if let Some(&(r, g, b)) = by_slot.get(&slot.slot_id) {
                slot.r = r;
                slot.g = g;
                slot.b = b;
            }
            slot
        })
        .collect();
    Command::GuiTheme(GuiTheme { slots })
}

fn stage_home_with_theme(
    model: &mut Model,
    chrome: &Chrome,
    seq: u32,
    home: EmptyStateHome,
    theme_cmd: Command,
) -> Chrome {
    let rf = ReferenceFrame::committed(
        1,
        seq,
        seq.saturating_sub(1),
        vec![
            theme_cmd,
            Command::GuiEmptyState(GuiEmptyState::Visible(home)),
        ],
    );
    let ReferenceEnd::Commit(end) = rf.end() else {
        unreachable!("committed frame")
    };
    let (status, staged) = model.apply_staged(
        &Frame {
            begin: rf.begin(),
            commands: rf.commands(),
            end: FrameEnd::Commit(end),
        },
        |next, frame| chrome.stage(next, frame),
    );
    assert!(matches!(status, Some(Status::Applied(_))), "{status:?}");
    staged.expect("frame applied").chrome
}

fn settle_and_render_png(window: &gtk::Window, content: &gtk::Widget, w: i32, h: i32) -> Vec<u8> {
    let context = glib::MainContext::default();
    let deadline = Instant::now() + Duration::from_secs(10);
    while !window.is_mapped() {
        assert!(Instant::now() < deadline, "timed out waiting for map");
        context.iteration(true);
    }
    let clock = window.frame_clock().expect("mapped window has frame clock");
    let paints = Rc::new(Cell::new(0u32));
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

    let renderer = window
        .native()
        .and_then(|n| n.renderer())
        .expect("window has renderer");
    let snapshot = gtk::Snapshot::new();
    gtk::WidgetPaintable::new(Some(content)).snapshot(&snapshot, f64::from(w), f64::from(h));
    let node = snapshot.to_node().expect("snapshot has node");
    let bounds = graphene::Rect::new(0.0, 0.0, w as f32, h as f32);
    renderer
        .render_texture(node, Some(&bounds))
        .save_to_png_bytes()
        .to_vec()
}

fn maybe_save_png(capture_dir: Option<&Path>, filename: &str, bytes: &[u8]) {
    if let Some(dir) = capture_dir {
        std::fs::create_dir_all(dir).expect("create capture dir");
        std::fs::write(dir.join(filename), bytes).expect("write capture png");
    }
}

fn pump_until(label: &str, pred: impl Fn() -> bool) {
    let context = glib::MainContext::default();
    let wake = glib::timeout_add_local(Duration::from_millis(25), || glib::ControlFlow::Continue);
    let deadline = Instant::now() + Duration::from_secs(5);
    while !pred() {
        if Instant::now() >= deadline {
            wake.remove();
            panic!("timed out waiting for {label}");
        }
        context.iteration(true);
    }
    wake.remove();
    while context.iteration(false) {}
}

fn click_checked_button(
    root: &gtk::Widget,
    class: &str,
    label: &str,
    packets: &RefCell<Option<Vec<Vec<u8>>>>,
    expected: &[u8],
) {
    let button = find_descendant_matching::<gtk::Button>(root, &|button| {
        button.is_mapped()
            && button.has_css_class(class)
            && find_descendant_matching::<gtk::Label>(button.upcast_ref(), &|text| {
                text.label() == label
            })
            .is_some()
    })
    .unwrap_or_else(|| panic!("missing shown {label} button"));
    assert!(button.is_sensitive(), "{label} must accept clicks");
    packets.replace(Some(Vec::new()));
    button.emit_clicked();
    while glib::MainContext::default().iteration(false) {}
    assert_eq!(
        packets.take().expect("captured click packets"),
        [expected],
        "{label} must send one checked packet"
    );
}

fn replace_selection(buffer: &gtk::TextBuffer, start: i32, end: i32, replacement: &str) {
    buffer.select_range(&buffer.iter_at_offset(start), &buffer.iter_at_offset(end));
    buffer.begin_user_action();
    assert!(buffer.delete_selection(true, true));
    buffer.insert_at_cursor(replacement);
    buffer.end_user_action();
}

fn home_payload(composer_text: &[u8]) -> EmptyStateHome {
    EmptyStateHome {
        version: 3,
        place: 1,
        title: b"minga".to_vec(),
        path: b"~/code/minga".to_vec(),
        composer_focused: 1,
        composer_text: composer_text.to_vec(),
        composer_target_label: b"minga".to_vec(),
        provider_status: 1,
        ..EmptyStateHome::default()
    }
}

fn child() {
    gtk::init().expect("GTK initializes on private Xvfb");
    if let Some(settings) = gtk::Settings::default() {
        settings.set_gtk_enable_animations(false);
    }

    let themes = bundled_themes().expect("bundled themes load");
    let display = gdk::Display::default().expect("default display");
    let sheet = Stylesheet::install(&display, &themes[0].roles);

    let sent_actions: Rc<RefCell<Vec<GuiAction>>> = Rc::new(RefCell::new(Vec::new()));
    let sent_logs: Rc<RefCell<Vec<(u8, String)>>> = Rc::new(RefCell::new(Vec::new()));
    let click_packets = Rc::new(RefCell::new(None::<Vec<Vec<u8>>>));
    let sink = {
        let sent_actions = Rc::clone(&sent_actions);
        let sent_logs = Rc::clone(&sent_logs);
        let click_packets = Rc::clone(&click_packets);
        IntentSink::new(move |msg| {
            if let Some(packets) = click_packets.borrow_mut().as_mut() {
                let mut bytes = Vec::new();
                encode_outbound(msg, &mut bytes).expect("encode GTK sink message");
                packets.push(bytes);
            }
            match msg {
                Outbound::GuiAction(action) => sent_actions.borrow_mut().push(action.clone()),
                Outbound::LogMessage(log) => {
                    sent_logs.borrow_mut().push((
                        log.level,
                        String::from_utf8_lossy(&log.message).into_owned(),
                    ));
                }
                _ => {}
            }
            true
        })
    };

    let surface = HomeSurface::new(sink);
    let root = surface.widget();
    let window = gtk::Window::builder()
        .default_width(1160)
        .default_height(820)
        .child(&root)
        .build();
    window.present();

    let mut model = Model::default();
    let chrome = Chrome::default();
    let initial = home_payload(b"alpha beta gamma");
    let chrome = stage_home(&mut model, &chrome, 1, initial);
    surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });

    let composer_view: gtk::TextView =
        find_descendant(&root).expect("HomeSurface contains composer TextView");
    let buf = composer_view.buffer();
    assert_eq!(
        buf.text(&buf.start_iter(), &buf.end_iter(), false).as_str(),
        "alpha beta gamma"
    );
    sent_actions.borrow_mut().clear();

    // Exercise the same grouped edit as a replacement paste without asynchronous clipboard delivery.
    replace_selection(&buf, 6, 10, "delta");

    assert_eq!(
        sent_actions.borrow().as_slice(),
        &[GuiAction::SurfaceActionPayload {
            surface_id: SURFACE_EMPTY_STATE,
            offer: SINGLETON_OFFER,
            action_id: b"composer_change".to_vec(),
            row_id: 0,
            aux_id: 1,
            payload: b"alpha delta gamma".to_vec(),
        }]
    );
    sent_actions.borrow_mut().clear();

    // BEAM commits the valid replacement draft.
    let committed_draft = home_payload(b"alpha delta gamma");
    let chrome = stage_home(&mut model, &chrome, 2, committed_draft.clone());
    surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    assert_eq!(
        buf.text(&buf.start_iter(), &buf.end_iter(), false).as_str(),
        "alpha delta gamma"
    );
    sent_actions.borrow_mut().clear();

    // The oversized replacement also emits one change, never the intermediate deletion.
    let oversized = "x".repeat(MAX_COMPOSER_BYTES + 1_024);
    replace_selection(&buf, 6, 11, &oversized);

    let actions = sent_actions.borrow();
    assert_eq!(
        actions.len(),
        1,
        "replacement must emit exactly one change, not the intermediate deletion: {actions:?}"
    );
    let GuiAction::SurfaceActionPayload {
        surface_id: SURFACE_EMPTY_STATE,
        offer: SINGLETON_OFFER,
        action_id,
        row_id: 0,
        aux_id: 0,
        payload: text,
    } = &actions[0]
    else {
        panic!(
            "expected surface_action_payload composer_change, got {:?}",
            actions[0]
        );
    };
    assert_eq!(action_id.as_slice(), b"composer_change");
    assert_eq!(
        text.strip_prefix(b"alpha ")
            .and_then(|middle| middle.strip_suffix(b" gamma")),
        Some(oversized.as_bytes())
    );
    drop(actions);

    // BEAM rejects the oversized change, keeps "alpha delta gamma", and re-presents the committed frame.
    let chrome = stage_home(&mut model, &chrome, 3, committed_draft);
    surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    assert_eq!(
        buf.text(&buf.start_iter(), &buf.end_iter(), false).as_str(),
        "alpha delta gamma"
    );

    // 3. Focusing All sessions in list mode applies the active footer CSS class and clears it when composer regains focus.
    let footer_id = b"action-agent_session_history".to_vec();
    let mut footer_focused_home = home_payload(b"");
    footer_focused_home.composer_focused = 0;
    footer_focused_home.focused_id = footer_id.clone();
    footer_focused_home.sections = vec![EmptyStateSection {
        section_id: SectionId::RecentChats,
        title: b"Recent chats".to_vec(),
        empty: b"No conversations in this folder yet.".to_vec(),
        active_count: 0,
        items: vec![EmptyStateItem {
            kind: ItemKind::Action,
            id: footer_id,
            label: b"All sessions".to_vec(),
            chord: b"Ctrl+'".to_vec(),
            ..EmptyStateItem::default()
        }],
    }];
    let chrome = stage_home(&mut model, &chrome, 4, footer_focused_home.clone());
    surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    let footer_btn = find_descendant_matching::<gtk::Button>(&root, &|b| {
        b.has_css_class("minga-home-footer-btn")
    })
    .expect("HomeSurface contains All sessions footer button");
    assert!(
        footer_btn.has_css_class("minga-home-footer-btn-focused"),
        "All sessions footer must carry focused class when focused_id matches in list mode"
    );

    footer_focused_home.composer_focused = 1;
    let chrome = stage_home(&mut model, &chrome, 5, footer_focused_home);
    surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    let footer_btn_after = find_descendant_matching::<gtk::Button>(&root, &|b| {
        b.has_css_class("minga-home-footer-btn")
    })
    .expect("HomeSurface contains All sessions footer button");
    assert!(
        !footer_btn_after.has_css_class("minga-home-footer-btn-focused"),
        "All sessions footer must clear focused class when composer holds focus"
    );

    // 4. In a narrow 430x440 Home window, navigating from top to All sessions reveals the footer inside the viewport.
    let narrow_sink = IntentSink::new(|_| true);
    let narrow_surface = HomeSurface::new(narrow_sink);
    let narrow_root = narrow_surface.widget();
    let narrow_window = gtk::Window::builder()
        .default_width(430)
        .default_height(440)
        .child(&narrow_root)
        .build();
    narrow_window.present();

    let mut narrow_model = Model::default();
    let narrow_chrome = Chrome::default();
    let mut narrow_home = home_payload(b"");
    narrow_home.composer_focused = 1;
    narrow_home.focused_id.clear();
    narrow_home.sections = vec![
        EmptyStateSection {
            section_id: SectionId::NextActions,
            title: b"Next".to_vec(),
            empty: Vec::new(),
            active_count: 0,
            items: vec![
                EmptyStateItem {
                    kind: ItemKind::Action,
                    id: b"action-project_find_file".to_vec(),
                    label: b"Find a file".to_vec(),
                    chord: b"Ctrl+P".to_vec(),
                    ..EmptyStateItem::default()
                },
                EmptyStateItem {
                    kind: ItemKind::Action,
                    id: b"action-toggle_file_tree".to_vec(),
                    label: b"File tree".to_vec(),
                    chord: b"Ctrl+B".to_vec(),
                    ..EmptyStateItem::default()
                },
            ],
        },
        EmptyStateSection {
            section_id: SectionId::RecentFiles,
            title: b"Recent files".to_vec(),
            empty: Vec::new(),
            active_count: 0,
            items: vec![
                EmptyStateItem {
                    kind: ItemKind::RecentFile,
                    id: b"recent-1".to_vec(),
                    label: b"a.ex".to_vec(),
                    detail: b"lib".to_vec(),
                    jump_key: b"1".to_vec(),
                    ..EmptyStateItem::default()
                },
                EmptyStateItem {
                    kind: ItemKind::RecentFile,
                    id: b"recent-2".to_vec(),
                    label: b"b.ex".to_vec(),
                    detail: b"lib".to_vec(),
                    jump_key: b"2".to_vec(),
                    ..EmptyStateItem::default()
                },
            ],
        },
        EmptyStateSection {
            section_id: SectionId::RecentChats,
            title: b"Recent chats".to_vec(),
            empty: Vec::new(),
            active_count: 0,
            items: vec![
                EmptyStateItem {
                    kind: ItemKind::RecentChat,
                    id: b"task-1".to_vec(),
                    label: b"First chat".to_vec(),
                    detail: b"Done".to_vec(),
                    jump_key: b"3".to_vec(),
                    group: 2,
                    ..EmptyStateItem::default()
                },
                EmptyStateItem {
                    kind: ItemKind::Action,
                    id: b"action-agent_session_history".to_vec(),
                    label: b"All sessions".to_vec(),
                    chord: b"Ctrl+'".to_vec(),
                    ..EmptyStateItem::default()
                },
            ],
        },
    ];

    let narrow_chrome = stage_home(&mut narrow_model, &narrow_chrome, 1, narrow_home.clone());
    narrow_surface.present(Presented {
        committed: narrow_model.committed(),
        chrome: &narrow_chrome,
    });
    narrow_surface.set_pane_width(430);

    let outer_scroller =
        find_descendant::<gtk::ScrolledWindow>(&narrow_root).expect("outer Scroller exists");
    pump_until("narrow window initial allocation", || {
        let adj = outer_scroller.vadjustment();
        adj.page_size() > 0.0 && adj.upper() > adj.page_size()
    });

    let initial_footer = find_descendant_matching::<gtk::Button>(&narrow_root, &|b| {
        b.has_css_class("minga-home-footer-btn")
    })
    .expect("footer button exists");
    let initial_bounds = initial_footer
        .compute_bounds(&narrow_root)
        .expect("initial footer bounds");
    assert!(
        f64::from(initial_bounds.y() + initial_bounds.height()) > 440.0,
        "footer must start below the 440px viewport: {initial_bounds:?}"
    );

    // Blur composer and step down onto All sessions.
    narrow_home.composer_focused = 0;
    let mut seq = 2;
    let mut cur_chrome = narrow_chrome;
    for id in [
        b"recent-1".as_slice(),
        b"recent-2".as_slice(),
        b"task-1".as_slice(),
        b"action-project_find_file".as_slice(),
        b"action-toggle_file_tree".as_slice(),
        b"action-agent_session_history".as_slice(),
    ] {
        narrow_home.focused_id = id.to_vec();
        cur_chrome = stage_home(&mut narrow_model, &cur_chrome, seq, narrow_home.clone());
        narrow_surface.present(Presented {
            committed: narrow_model.committed(),
            chrome: &cur_chrome,
        });
        seq += 1;
    }

    pump_until("narrow footer scrolled into view", || {
        let adj = outer_scroller.vadjustment();
        if adj.value() <= 0.0 {
            return false;
        }
        let Some(btn) = find_descendant_matching::<gtk::Button>(&narrow_root, &|b| {
            b.has_css_class("minga-home-footer-btn")
        }) else {
            return false;
        };
        btn.compute_bounds(&narrow_root).is_some_and(|bounds| {
            bounds.y() >= -0.5 && f64::from(bounds.y() + bounds.height()) <= 440.5
        })
    });

    let revealed_footer = find_descendant_matching::<gtk::Button>(&narrow_root, &|b| {
        b.has_css_class("minga-home-footer-btn")
    })
    .expect("footer button exists after focus");
    assert!(revealed_footer.has_css_class("minga-home-footer-btn-focused"));
    let revealed_bounds = revealed_footer
        .compute_bounds(&narrow_root)
        .expect("revealed footer bounds");
    assert!(revealed_bounds.y() >= -0.5);
    assert!(f64::from(revealed_bounds.y() + revealed_bounds.height()) <= 440.5);

    // Focus-only frame moving to an already-visible row while scrolled down must leave scroll offset unchanged.
    let footer_scroll_y = outer_scroller.vadjustment().value();
    assert!(footer_scroll_y > 0.0);
    narrow_home.focused_id = b"task-1".to_vec();
    cur_chrome = stage_home(&mut narrow_model, &cur_chrome, seq, narrow_home.clone());
    narrow_surface.present(Presented {
        committed: narrow_model.committed(),
        chrome: &cur_chrome,
    });
    let ctx = glib::MainContext::default();
    let deadline = Instant::now() + Duration::from_millis(200);
    while Instant::now() < deadline {
        while ctx.iteration(false) {}
    }
    assert!(
        (outer_scroller.vadjustment().value() - footer_scroll_y).abs() < 1.0,
        "focusing an already-visible row must keep scroll offset {footer_scroll_y}, got {}",
        outer_scroller.vadjustment().value()
    );

    // 5. Short outer window (1160x320) where chats_card (420px) is taller than the outer viewport:
    // focusing Chat 1 keeps Chat 1 visible inside [0, 320] rather than aligning chats_card bottom,
    // and focus-only transitions across 20 chats scroll chats_scroll monotonically downward and keep each selected row visible.
    let short_sink = IntentSink::new(|_| true);
    let short_surface = HomeSurface::new(short_sink);
    let short_root = short_surface.widget();
    let short_window = gtk::Window::builder()
        .default_width(1160)
        .default_height(320)
        .child(&short_root)
        .build();
    short_window.present();

    let mut short_model = Model::default();
    let short_chrome = Chrome::default();
    let many_items: Vec<EmptyStateItem> = (1..=20)
        .map(|i| EmptyStateItem {
            kind: ItemKind::RecentChat,
            id: format!("task-{i}").into_bytes(),
            label: format!("Chat {i}").into_bytes(),
            detail: b"Done".to_vec(),
            group: 2,
            ..EmptyStateItem::default()
        })
        .chain(std::iter::once(EmptyStateItem {
            kind: ItemKind::Action,
            id: b"action-agent_session_history".to_vec(),
            label: b"All sessions".to_vec(),
            chord: b"Ctrl+'".to_vec(),
            ..EmptyStateItem::default()
        }))
        .collect();
    let mut long_chats_home = home_payload(b"");
    long_chats_home.composer_focused = 0;
    long_chats_home.focused_id = b"task-1".to_vec();
    long_chats_home.sections = vec![EmptyStateSection {
        section_id: SectionId::RecentChats,
        title: b"Recent chats".to_vec(),
        empty: Vec::new(),
        active_count: 0,
        items: many_items,
    }];
    let short_chrome = stage_home(&mut short_model, &short_chrome, 1, long_chats_home.clone());
    short_surface.present(Presented {
        committed: short_model.committed(),
        chrome: &short_chrome,
    });
    short_surface.set_pane_width(1160);

    let short_outer_scroller =
        find_descendant::<gtk::ScrolledWindow>(&short_root).expect("short outer Scroller exists");
    let chats_card = find_descendant_matching::<gtk::Box>(&short_root, &|b| {
        b.has_css_class("minga-home-chats-card")
    })
    .expect("chats card exists");
    let chats_scroller = find_descendant::<gtk::ScrolledWindow>(&chats_card.upcast())
        .expect("chats card has inner ScrolledWindow");
    pump_until("short window long chats allocation", || {
        let outer_adj = short_outer_scroller.vadjustment();
        let inner_adj = chats_scroller.vadjustment();
        outer_adj.page_size() > 0.0
            && outer_adj.upper() > outer_adj.page_size()
            && inner_adj.page_size() > 0.0
            && inner_adj.upper() > inner_adj.page_size()
    });
    assert_eq!(chats_scroller.vadjustment().value(), 0.0);
    pump_until("Chat 1 visible in short outer viewport", || {
        find_descendant_matching::<gtk::Button>(&short_root, &|b| {
            b.has_css_class("minga-home-row-focused")
        })
        .and_then(|b| b.compute_bounds(&short_root))
        .is_some_and(|bounds| {
            bounds.y() >= -0.5 && f64::from(bounds.y() + bounds.height()) <= 320.5
        })
    });

    // Focus-only frame leaving chats_scroller upper and page_size unchanged: step to Chat 10.
    long_chats_home.focused_id = b"task-10".to_vec();
    let short_chrome = stage_home(&mut short_model, &short_chrome, 2, long_chats_home.clone());
    short_surface.present(Presented {
        committed: short_model.committed(),
        chrome: &short_chrome,
    });
    pump_until("Chat 10 scrolled into view", || {
        chats_scroller.vadjustment().value() > 0.0
            && find_descendant_matching::<gtk::Button>(&short_root, &|b| {
                b.has_css_class("minga-home-row-focused")
            })
            .and_then(|b| b.compute_bounds(&short_root))
            .is_some_and(|bounds| {
                bounds.y() >= -0.5 && f64::from(bounds.y() + bounds.height()) <= 320.5
            })
    });
    let mid_scroll_y = chats_scroller.vadjustment().value();

    // Focus-only frame to Chat 20 continues scrolling monotonically downward and keeps Chat 20 inside [0, 320].
    long_chats_home.focused_id = b"task-20".to_vec();
    let short_chrome = stage_home(&mut short_model, &short_chrome, 3, long_chats_home.clone());
    short_surface.present(Presented {
        committed: short_model.committed(),
        chrome: &short_chrome,
    });
    pump_until("Chat 20 scrolled into view", || {
        chats_scroller.vadjustment().value() > mid_scroll_y
            && find_descendant_matching::<gtk::Button>(&short_root, &|b| {
                b.has_css_class("minga-home-row-focused")
            })
            .and_then(|b| b.compute_bounds(&short_root))
            .is_some_and(|bounds| {
                bounds.y() >= -0.5 && f64::from(bounds.y() + bounds.height()) <= 320.5
            })
    });
    let end_scroll_y = chats_scroller.vadjustment().value();
    assert!(end_scroll_y > mid_scroll_y);

    // Content-height change (prepending extra chats) combined with shrinking the viewport to 1160x240
    // while Chat 20 remains focused triggers both inner and outer scrolls cleanly in frame order.
    let mut prepended_items: Vec<EmptyStateItem> = (1..=5)
        .map(|i| EmptyStateItem {
            kind: ItemKind::RecentChat,
            id: format!("task-new-{i}").into_bytes(),
            label: format!("New chat {i}").into_bytes(),
            detail: b"Done".to_vec(),
            group: 2,
            ..EmptyStateItem::default()
        })
        .collect();
    prepended_items.extend(long_chats_home.sections[0].items.clone());
    long_chats_home.sections[0].items = prepended_items;
    let short_chrome = stage_home(&mut short_model, &short_chrome, 4, long_chats_home);
    short_surface.present(Presented {
        committed: short_model.committed(),
        chrome: &short_chrome,
    });
    short_window.set_default_size(1160, 240);
    pump_until(
        "Chat 20 revealed after content-height change and resize",
        || {
            short_outer_scroller.vadjustment().page_size() <= 245.0
                && chats_scroller.vadjustment().value() > end_scroll_y
                && find_descendant_matching::<gtk::Button>(&short_root, &|b| {
                    b.has_css_class("minga-home-row-focused")
                })
                .and_then(|b| b.compute_bounds(&short_root))
                .is_some_and(|bounds| {
                    bounds.y() >= -0.5 && f64::from(bounds.y() + bounds.height()) <= 240.5
                })
        },
    );

    // 6. Clicking the Home provider control during :installing (checking models or background install)
    // emits surface_action pick_model so GTK users can open the model picker just like on macOS.
    sent_actions.borrow_mut().clear();
    let mut installing_home = home_payload(b"Checking draft");
    installing_home.provider_status = PROVIDER_INSTALLING;
    installing_home.installing_label = b"Checking models\xE2\x80\xA6".to_vec();
    let chrome = stage_home(&mut model, &chrome, 6, installing_home);
    surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });

    let installing_btn = find_descendant_matching::<gtk::Button>(&root, &|b| {
        b.has_css_class("minga-home-installing")
    })
    .expect("HomeSurface renders :installing provider control as a clickable Button");
    assert!(installing_btn.has_css_class("minga-home-provider-btn"));
    installing_btn.emit_clicked();
    pump_until("pick_model action from :installing button", || {
        !sent_actions.borrow().is_empty()
    });
    assert_eq!(
        sent_actions.borrow().as_slice(),
        &[GuiAction::SurfaceAction {
            surface_id: 192,
            offer: 1,
            action_id: b"pick_model".to_vec(),
            row_id: 0,
        }]
    );

    // 7. Actionable Home rows (project, file, chat) each expose a separately accessible
    // "Show actions" button for Orca/AT-SPI that emits surface_action_payload (192, "act_menu", item_id),
    // while quick-action buttons and All sessions do not.
    sent_actions.borrow_mut().clear();
    let mut outside_act_home = home_payload(b"");
    outside_act_home.place = 0;
    outside_act_home.composer_focused = 0;
    outside_act_home.focused_id = b"project-1".to_vec();
    outside_act_home.sections = vec![
        EmptyStateSection {
            section_id: SectionId::NextActions,
            title: b"Next".to_vec(),
            empty: Vec::new(),
            active_count: 0,
            items: vec![EmptyStateItem {
                kind: ItemKind::Action,
                id: b"action-project_new".to_vec(),
                label: b"New project".to_vec(),
                ..EmptyStateItem::default()
            }],
        },
        EmptyStateSection {
            section_id: SectionId::RecentProjects,
            title: b"Recent projects".to_vec(),
            empty: Vec::new(),
            active_count: 0,
            items: vec![EmptyStateItem {
                kind: ItemKind::Project,
                id: b"project-1".to_vec(),
                label: b"minga".to_vec(),
                detail: b"~/code/minga".to_vec(),
                ..EmptyStateItem::default()
            }],
        },
        EmptyStateSection {
            section_id: SectionId::RecentChats,
            title: b"Recent chats".to_vec(),
            empty: Vec::new(),
            active_count: 1,
            items: vec![
                EmptyStateItem {
                    kind: ItemKind::RecentChat,
                    id: b"task-7b0d6c47".to_vec(),
                    label: b"Fix parser".to_vec(),
                    group: 1,
                    ..EmptyStateItem::default()
                },
                EmptyStateItem {
                    kind: ItemKind::Action,
                    id: b"action-agent_session_history".to_vec(),
                    label: b"All sessions".to_vec(),
                    ..EmptyStateItem::default()
                },
            ],
        },
    ];
    let chrome = stage_home(&mut model, &chrome, 7, outside_act_home);
    surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });

    let mut action_btns = Vec::new();
    collect_descendants_matching::<gtk::Button>(
        &root,
        &|b| b.has_css_class("minga-home-row-actions-btn"),
        &mut action_btns,
    );
    assert_eq!(
        action_btns.len(),
        2,
        "only the project and chat rows expose Show actions (not New project or All sessions)"
    );
    for btn in &action_btns {
        assert_eq!(btn.tooltip_text().as_deref(), Some("Show actions"));
        btn.emit_clicked();
    }
    pump_until("act_menu actions from Show actions buttons", || {
        sent_actions.borrow().len() == 2
    });
    assert_eq!(
        sent_actions.borrow().as_slice(),
        &[
            GuiAction::SurfaceActionPayload {
                surface_id: SURFACE_EMPTY_STATE,
                offer: SINGLETON_OFFER,
                action_id: b"act_menu".to_vec(),
                row_id: 0,
                aux_id: 0,
                payload: b"project-1".to_vec(),
            },
            GuiAction::SurfaceActionPayload {
                surface_id: SURFACE_EMPTY_STATE,
                offer: SINGLETON_OFFER,
                action_id: b"act_menu".to_vec(),
                row_id: 0,
                aux_id: 0,
                payload: b"task-7b0d6c47".to_vec(),
            },
        ]
    );
    // Checked gui_action.surface_action_payload.home_activate_all_sessions and home_activate_chat.
    click_checked_button(
        &root,
        "minga-home-footer-btn",
        "All sessions",
        &click_packets,
        b"\x07\x8a\xc0\0\0\0\0\0\0\0\x01\x0dactivate_item\
          \0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\x1caction-agent_session_history",
    );
    click_checked_button(
        &root,
        "minga-home-row",
        "Fix parser",
        &click_packets,
        b"\x07\x8a\xc0\0\0\0\0\0\0\0\x01\x0dactivate_item\
          \0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\x0dtask-7b0d6c47",
    );

    // Recent file rows on Project Home also expose "Show actions" and keep primary click intact.
    sent_actions.borrow_mut().clear();
    let mut file_act_home = home_payload(b"");
    file_act_home.place = 1;
    file_act_home.composer_focused = 0;
    file_act_home.focused_id = b"recent-1".to_vec();
    file_act_home.sections = vec![EmptyStateSection {
        section_id: SectionId::RecentFiles,
        title: b"Recent files".to_vec(),
        empty: Vec::new(),
        active_count: 0,
        items: vec![EmptyStateItem {
            kind: ItemKind::RecentFile,
            id: b"recent-1".to_vec(),
            label: b"a.ex".to_vec(),
            detail: b"lib".to_vec(),
            ..EmptyStateItem::default()
        }],
    }];
    let chrome = stage_home(&mut model, &chrome, 8, file_act_home);
    surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });

    let file_show_actions = find_descendant_matching::<gtk::Button>(&root, &|b| {
        b.has_css_class("minga-home-row-actions-btn")
    })
    .expect("recent-1 exposes Show actions button");
    file_show_actions.emit_clicked();
    let file_primary_btn =
        find_descendant_matching::<gtk::Button>(&root, &|b| b.has_css_class("minga-home-row"))
            .expect("recent-1 primary row button remains clickable");
    file_primary_btn.emit_clicked();
    pump_until("file Show actions and primary click", || {
        sent_actions.borrow().len() == 2
    });
    assert_eq!(
        sent_actions.borrow().as_slice(),
        &[
            GuiAction::SurfaceActionPayload {
                surface_id: SURFACE_EMPTY_STATE,
                offer: SINGLETON_OFFER,
                action_id: b"act_menu".to_vec(),
                row_id: 0,
                aux_id: 0,
                payload: b"recent-1".to_vec(),
            },
            GuiAction::EmptyStateActivate {
                item_id: b"recent-1".to_vec(),
            },
        ]
    );

    let mut folder_home = home_payload(b"");
    folder_home.place = PLACE_FOLDER;
    folder_home.composer_focused = 0;
    folder_home.sections = vec![EmptyStateSection {
        section_id: SectionId::NextActions,
        title: b"Next".to_vec(),
        empty: Vec::new(),
        active_count: 0,
        items: vec![
            EmptyStateItem {
                kind: ItemKind::Action,
                id: b"action-project_find_file".to_vec(),
                label: b"Find a file".to_vec(),
                ..EmptyStateItem::default()
            },
            EmptyStateItem {
                kind: ItemKind::Action,
                id: b"action-project_add".to_vec(),
                label: b"Add as project".to_vec(),
                ..EmptyStateItem::default()
            },
        ],
    }];
    let chrome = stage_home(&mut model, &chrome, 9, folder_home);
    surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });

    // Checked gui_action.surface_action_payload.home_activate_quick_action and home_activate_add_project.
    click_checked_button(
        &root,
        "minga-home-action",
        "Find a file",
        &click_packets,
        b"\x07\x8a\xc0\0\0\0\0\0\0\0\x01\x0dactivate_item\
          \0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\x18action-project_find_file",
    );
    click_checked_button(
        &root,
        "minga-home-action",
        "Add as project",
        &click_packets,
        b"\x07\x8a\xc0\0\0\0\0\0\0\0\x01\x0dactivate_item\
          \0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\x12action-project_add",
    );

    // 8. Home composer image chips, removal action, drop dispatch, and refusal feedback (#6761).
    sent_actions.borrow_mut().clear();
    sent_logs.borrow_mut().clear();
    let mut img_home = home_payload(b"");
    img_home.composer_image_offer = 42;
    img_home.composer_images = vec![
        HomeComposerImage {
            id: 101,
            name: b"shot.png".to_vec(),
        },
        HomeComposerImage {
            id: 102,
            name: b"diagram.webp".to_vec(),
        },
    ];
    let chrome = stage_home(&mut model, &chrome, 10, img_home);
    surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });

    let mut chips = Vec::new();
    collect_descendants_matching::<gtk::Box>(
        &root,
        &|b| b.has_css_class("minga-home-attachment-chip"),
        &mut chips,
    );
    assert_eq!(chips.len(), 2, "expected 2 Home attachment chips");
    let chip_names: Vec<String> = chips
        .iter()
        .map(|chip| {
            find_descendant_matching::<gtk::Label>(chip.upcast_ref(), &|l| {
                l.has_css_class("minga-home-attachment-name")
            })
            .expect("chip name label")
            .label()
            .to_string()
        })
        .collect();
    assert_eq!(chip_names, vec!["shot.png", "diagram.webp"]);

    let send_btn =
        find_descendant_matching::<gtk::Button>(&root, &|b| b.has_css_class("minga-home-send"))
            .expect("Home composer Send button");
    assert!(
        send_btn.is_sensitive(),
        "Send must be enabled when images are attached even with an empty text draft"
    );

    // Clicking a chip's remove button emits composer_remove_image with the exact image id.
    let remove_diagram =
        find_descendant_matching::<gtk::Button>(&chips[1].clone().upcast(), &|b| {
            b.has_css_class("minga-home-attachment-remove")
        })
        .expect("diagram.webp remove button");
    assert_eq!(
        remove_diagram.tooltip_text().as_deref(),
        Some("Remove diagram.webp")
    );
    remove_diagram.emit_clicked();
    pump_until("composer_remove_image action", || {
        !sent_actions.borrow().is_empty()
    });
    assert_eq!(
        sent_actions.borrow().as_slice(),
        &[GuiAction::SurfaceAction {
            surface_id: SURFACE_EMPTY_STATE,
            offer: SINGLETON_OFFER,
            action_id: b"composer_remove_image".to_vec(),
            row_id: 102,
        }]
    );

    // Drag preview highlights and DropFiles / DropImageData bind to composer_image_offer.
    sent_actions.borrow_mut().clear();
    let preview = surface
        .preview_drop_paths(&[Path::new("/tmp/a.png")])
        .expect("visible Home with nonzero offer shows preview");
    assert_eq!(preview.verdict, DropVerdict::Attach);
    assert_eq!(preview.caption, "Drop to attach a.png");
    assert!(surface.drop_overlay().outline_widget().is_visible());
    assert!(
        !surface
            .drop_overlay()
            .outline_widget()
            .has_css_class("minga-drop-outline-error")
    );

    assert!(surface.commit_drop_paths(&[Path::new("/tmp/a.png")]));
    assert!(surface.commit_drop_raw_image(
        "image/png",
        "clip.png",
        "Firefox",
        b"\x89PNG\r\n\x1a\nhello",
    ));
    assert_eq!(sent_actions.borrow().len(), 2);
    match &sent_actions.borrow()[0] {
        GuiAction::DropFiles {
            drop_id,
            target,
            paths,
        } => {
            assert_ne!(*drop_id & HOME_DROP_ID_MASK, 0);
            assert_eq!(*target, DropTarget::Home(42));
            assert_eq!(paths, &[b"/tmp/a.png".to_vec()]);
        }
        other => panic!("expected DropFiles, got {other:?}"),
    }
    match &sent_actions.borrow()[1] {
        GuiAction::DropImageData {
            drop_id,
            target,
            media_type,
            suggested_name,
            source_label,
            data,
        } => {
            assert_ne!(*drop_id & HOME_DROP_ID_MASK, 0);
            assert_eq!(*target, DropTarget::Home(42));
            assert_eq!(media_type, b"image/png");
            assert_eq!(suggested_name, b"clip.png");
            assert_eq!(source_label, b"Firefox");
            assert_eq!(data, b"\x89PNG\r\n\x1a\nhello");
        }
        other => panic!("expected DropImageData, got {other:?}"),
    }

    // Refused and oversized drops display refusal feedback, flash, log to *Messages*, and preserve typed text.
    sent_actions.borrow_mut().clear();
    sent_logs.borrow_mut().clear();
    let mut typed_home = home_payload(b"Keep my typed prompt!");
    typed_home.composer_image_offer = 77;
    let chrome = stage_home(&mut model, &chrome, 11, typed_home);
    surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    assert_eq!(
        buf.text(&buf.start_iter(), &buf.end_iter(), false).as_str(),
        "Keep my typed prompt!"
    );

    let refused_preview = surface
        .preview_drop_paths(&[Path::new("/tmp/notes.txt")])
        .expect("refused preview visible");
    assert_eq!(refused_preview.verdict, DropVerdict::Refused);
    assert_eq!(refused_preview.caption, "Can't attach notes.txt");
    assert!(
        surface
            .drop_overlay()
            .outline_widget()
            .has_css_class("minga-drop-outline-error")
    );

    assert!(!surface.commit_drop_paths(&[Path::new("/tmp/notes.txt")]));
    assert!(sent_actions.borrow().is_empty());
    assert!(surface.drop_overlay().is_flashing());
    assert!(
        surface
            .drop_refusal_message()
            .is_some_and(|m| m.contains("notes.txt"))
    );
    assert!(
        sent_logs
            .borrow()
            .iter()
            .any(|(lvl, msg)| *lvl == 1 && msg.contains("notes.txt"))
    );
    assert_eq!(
        buf.text(&buf.start_iter(), &buf.end_iter(), false).as_str(),
        "Keep my typed prompt!"
    );

    sent_logs.borrow_mut().clear();
    let oversized = vec![0x42u8; MAX_DROP_IMAGE_BYTES + 1];
    assert!(!surface.commit_drop_raw_image("image/png", "huge.png", "", &oversized));
    assert!(sent_actions.borrow().is_empty());
    assert!(surface.drop_overlay().is_flashing());
    assert!(
        surface
            .drop_refusal_message()
            .is_some_and(|m| m.contains("huge.png") && m.contains("25 MB"))
    );
    assert!(
        sent_logs
            .borrow()
            .iter()
            .any(|(lvl, msg)| *lvl == 1 && msg.contains("huge.png") && msg.contains("25 MB"))
    );
    assert_eq!(
        buf.text(&buf.start_iter(), &buf.end_iter(), false).as_str(),
        "Keep my typed prompt!"
    );

    // BEAM DropResult Refused updates refusal feedback without touching the prompt text.
    surface.handle_drop_result(&GuiDropResult {
        drop_id: HOME_DROP_ID_MASK | 1,
        outcome: DropOutcome::Refused,
        announcement: b"Home can attach up to 4 images.".to_vec(),
    });
    assert_eq!(
        surface.drop_refusal_message().as_deref(),
        Some("Home can attach up to 4 images.")
    );
    assert_eq!(
        buf.text(&buf.start_iter(), &buf.end_iter(), false).as_str(),
        "Keep my typed prompt!"
    );

    // Native X11 DragSource drag + release over Home composer after preview flags an unsupported file.
    {
        surface.clear_drop_feedback();
        sent_actions.borrow_mut().clear();
        sent_logs.borrow_mut().clear();

        let temp_dir = std::env::temp_dir().join(format!("minga-home-dnd-{}", std::process::id()));
        let _ = std::fs::create_dir_all(&temp_dir);
        let notes_path = temp_dir.join("notes.txt");
        std::fs::write(&notes_path, b"not an image").expect("write unsupported fixture");

        let source_handle = gtk::Label::new(Some("drag"));
        source_handle.set_size_request(60, 60);
        let source_win = gtk::Window::builder()
            .decorated(false)
            .default_width(60)
            .default_height(60)
            .child(&source_handle)
            .build();
        source_win.present();

        let pump = |ms: u64| {
            let done = Rc::new(Cell::new(false));
            let flag = Rc::clone(&done);
            glib::timeout_add_local_once(Duration::from_millis(ms), move || {
                flag.set(true);
            });
            while !done.get() {
                glib::MainContext::default().iteration(true);
            }
        };
        let xdotool = |args: &[&str]| {
            let output = ProcessCommand::new("xdotool")
                .args(args)
                .output()
                .expect("xdotool must be installed for Home DND tests");
            assert!(
                output.status.success(),
                "xdotool {args:?} failed: {}",
                String::from_utf8_lossy(&output.stderr)
            );
        };

        let _ = settle_and_render_png(&window, &root, 1160, 820);
        pump(120);
        let dest_xid = window
            .surface()
            .and_downcast::<gdk_x11::X11Surface>()
            .expect("dest X11 surface in Xvfb")
            .xid()
            .to_string();
        let src_xid = source_win
            .surface()
            .and_downcast::<gdk_x11::X11Surface>()
            .expect("source X11 surface in Xvfb")
            .xid()
            .to_string();
        xdotool(&["windowmove", &src_xid, "0", "0"]);
        xdotool(&["windowraise", &dest_xid]);
        xdotool(&["windowraise", &src_xid]);
        xdotool(&["windowfocus", "--sync", &src_xid]);
        pump(80);

        let file_list = gdk::FileList::from_array(&[gio::File::for_path(&notes_path)]);
        let uri_bytes = glib::Bytes::from_owned(format!("file://{}\r\n", notes_path.display()));
        let content = gdk::ContentProvider::new_union(&[
            gdk::ContentProvider::for_value(&file_list.to_value()),
            gdk::ContentProvider::for_bytes("text/uri-list", &uri_bytes),
        ]);
        let active_gdk_drag: Rc<RefCell<Option<gdk::Drag>>> = Rc::new(RefCell::new(None));
        let click_drag_ctrl = gtk::GestureClick::new();
        let active_gdk_drag_cb = Rc::clone(&active_gdk_drag);
        let src_win_weak = source_win.downgrade();
        click_drag_ctrl.connect_pressed(move |gesture, _, _, _| {
            let Some(win) = src_win_weak.upgrade() else {
                return;
            };
            let Some(gdk_surface) = win.surface() else {
                return;
            };
            let Some(device) = gesture.current_event().and_then(|e| e.device()) else {
                return;
            };
            let drag = gdk::Drag::begin(
                &gdk_surface,
                &device,
                &content,
                gdk::DragAction::COPY,
                0.0,
                0.0,
            );
            *active_gdk_drag_cb.borrow_mut() = drag;
        });
        source_handle.add_controller(click_drag_ctrl);

        let composer_bounds = composer_view
            .compute_bounds(&window)
            .expect("compute composer bounds inside window");
        let cx_num = (composer_bounds.x() + composer_bounds.width() / 2.0).round() as i32;
        let cy_num = (composer_bounds.y() + composer_bounds.height() / 2.0).round() as i32;
        let cx = cx_num.to_string();
        let cy = cy_num.to_string();
        let cx2 = (cx_num + 2).to_string();
        let cy2 = (cy_num + 2).to_string();

        xdotool(&["mousemove", "--window", &src_xid, "30", "30"]);
        pump(40);
        xdotool(&["mousedown", "1"]);
        pump(80);
        assert!(
            active_gdk_drag.borrow().is_some(),
            "expected gdk::Drag::begin to succeed on Xvfb"
        );
        xdotool(&["mousemove", &cx, &cy]);
        pump(80);
        xdotool(&["mousemove", &cx2, &cy2]);
        pump(160);

        let deadline = Instant::now() + Duration::from_secs(2);
        while Instant::now() < deadline && !surface.drop_overlay().outline_widget().is_visible() {
            pump(25);
        }
        assert!(
            surface.drop_overlay().outline_widget().is_visible(),
            "expected drop preview outline to appear on drag hover over Home composer"
        );
        assert!(
            surface
                .drop_overlay()
                .outline_widget()
                .has_css_class("minga-drop-outline-error"),
            "expected refused preview style while hovering unsupported file"
        );

        xdotool(&["mouseup", "1"]);
        let release_deadline = Instant::now() + Duration::from_secs(2);
        while Instant::now() < release_deadline && surface.drop_refusal_message().is_none() {
            pump(25);
        }

        let promise_actions = sent_actions.borrow();
        let [
            GuiAction::SurfaceActionPayload {
                surface_id: SURFACE_EMPTY_STATE,
                offer: SINGLETON_OFFER,
                action_id: promise_id,
                row_id: reserved_drop_id,
                aux_id: 77,
                payload: promise_payload,
            },
            GuiAction::SurfaceActionPayload {
                surface_id: SURFACE_EMPTY_STATE,
                offer: SINGLETON_OFFER,
                action_id: cancel_id,
                row_id: canceled_drop_id,
                aux_id: 77,
                payload: cancel_payload,
            },
        ] = promise_actions.as_slice()
        else {
            panic!("expected promise + cancel actions for refused drop, got: {promise_actions:?}");
        };
        assert_eq!(promise_id, b"composer_image_promise");
        assert_eq!(cancel_id, b"composer_image_cancel");
        assert!(promise_payload.is_empty());
        assert!(cancel_payload.is_empty());
        assert_eq!(reserved_drop_id, canceled_drop_id);
        assert_ne!(*reserved_drop_id & u64::from(HOME_DROP_ID_MASK), 0);
        drop(promise_actions);

        assert!(
            surface
                .drop_refusal_message()
                .is_some_and(|m| m.contains("notes.txt")),
            "expected refusal banner after native drop release, got: {:?}",
            surface.drop_refusal_message()
        );
        assert!(
            sent_logs
                .borrow()
                .iter()
                .any(|(lvl, msg)| *lvl == 1 && msg.contains("notes.txt")),
            "expected *Messages* warning after native drop release, got: {:?}",
            sent_logs.borrow()
        );
        assert_eq!(
            buf.text(&buf.start_iter(), &buf.end_iter(), false).as_str(),
            "Keep my typed prompt!"
        );

        source_win.close();
        surface.clear_drop_feedback();
        let _ = std::fs::remove_dir_all(&temp_dir);
    }

    // Native X11 held async image drop: `composer_image_promise` fires on drop release while bytes are held, then `DropImageData` resolves with the same `drop_id`.
    {
        surface.clear_drop_feedback();
        sent_actions.borrow_mut().clear();
        sent_logs.borrow_mut().clear();

        let mut held_home = home_payload(b"Hold send for my screenshot!");
        held_home.composer_image_offer = 88;
        let held_chrome = stage_home(&mut model, &chrome, 12, held_home);
        surface.present(Presented {
            committed: model.committed(),
            chrome: &held_chrome,
        });

        let gate = Rc::new(GateState::default());
        let delayed = DelayedPngProvider::new(Rc::clone(&gate));
        let content: gdk::ContentProvider = delayed.upcast();

        let source_handle = gtk::Label::new(Some("drag-png"));
        source_handle.set_size_request(60, 60);
        let source_win = gtk::Window::builder()
            .decorated(false)
            .default_width(60)
            .default_height(60)
            .child(&source_handle)
            .build();
        source_win.present();

        let pump = |ms: u64| {
            let done = Rc::new(Cell::new(false));
            let flag = Rc::clone(&done);
            glib::timeout_add_local_once(Duration::from_millis(ms), move || {
                flag.set(true);
            });
            while !done.get() {
                glib::MainContext::default().iteration(true);
            }
        };
        let xdotool = |args: &[&str]| {
            let output = ProcessCommand::new("xdotool")
                .args(args)
                .output()
                .expect("xdotool must be installed for Home DND tests");
            assert!(
                output.status.success(),
                "xdotool {args:?} failed: {}",
                String::from_utf8_lossy(&output.stderr)
            );
        };

        let _ = settle_and_render_png(&window, &root, 1160, 820);
        pump(100);
        let dest_xid = window
            .surface()
            .and_downcast::<gdk_x11::X11Surface>()
            .expect("dest X11 surface in Xvfb")
            .xid()
            .to_string();
        let src_xid = source_win
            .surface()
            .and_downcast::<gdk_x11::X11Surface>()
            .expect("source X11 surface in Xvfb")
            .xid()
            .to_string();
        xdotool(&["windowmove", &src_xid, "0", "0"]);
        xdotool(&["windowraise", &dest_xid]);
        xdotool(&["windowraise", &src_xid]);
        xdotool(&["windowfocus", "--sync", &src_xid]);
        pump(80);

        let active_gdk_drag: Rc<RefCell<Option<gdk::Drag>>> = Rc::new(RefCell::new(None));
        let click_drag_ctrl = gtk::GestureClick::new();
        let active_gdk_drag_cb = Rc::clone(&active_gdk_drag);
        let src_win_weak = source_win.downgrade();
        click_drag_ctrl.connect_pressed(move |gesture, _, _, _| {
            let Some(win) = src_win_weak.upgrade() else {
                return;
            };
            let Some(gdk_surface) = win.surface() else {
                return;
            };
            let Some(device) = gesture.current_event().and_then(|e| e.device()) else {
                return;
            };
            let drag = gdk::Drag::begin(
                &gdk_surface,
                &device,
                &content,
                gdk::DragAction::COPY,
                0.0,
                0.0,
            );
            *active_gdk_drag_cb.borrow_mut() = drag;
        });
        source_handle.add_controller(click_drag_ctrl);

        let composer_bounds = composer_view
            .compute_bounds(&window)
            .expect("compute composer bounds inside window");
        let cx_num = (composer_bounds.x() + composer_bounds.width() / 2.0).round() as i32;
        let cy_num = (composer_bounds.y() + composer_bounds.height() / 2.0).round() as i32;
        let cx = cx_num.to_string();
        let cy = cy_num.to_string();
        let cx2 = (cx_num + 2).to_string();
        let cy2 = (cy_num + 2).to_string();

        xdotool(&["mousemove", "--window", &src_xid, "30", "30"]);
        pump(40);
        xdotool(&["mousedown", "1"]);
        pump(80);
        assert!(active_gdk_drag.borrow().is_some());
        xdotool(&["mousemove", &cx, &cy]);
        pump(80);
        xdotool(&["mousemove", &cx2, &cy2]);
        pump(120);

        xdotool(&["mouseup", "1"]);
        let promise_deadline = Instant::now() + Duration::from_secs(2);
        while Instant::now() < promise_deadline && sent_actions.borrow().is_empty() {
            pump(25);
        }

        // While PNG bytes are held, the promise is emitted immediately and no DropImageData exists yet.
        let held_drop_id = {
            let actions = sent_actions.borrow();
            assert_eq!(
                actions.len(),
                1,
                "expected only composer_image_promise while bytes are held, got: {actions:?}"
            );
            let GuiAction::SurfaceActionPayload {
                surface_id: SURFACE_EMPTY_STATE,
                offer: SINGLETON_OFFER,
                action_id,
                row_id,
                aux_id: 88,
                payload,
            } = &actions[0]
            else {
                panic!("expected composer_image_promise, got: {actions:?}");
            };
            assert_eq!(action_id, b"composer_image_promise");
            assert!(payload.is_empty());
            assert_ne!(*row_id & u64::from(HOME_DROP_ID_MASK), 0);
            *row_id as u32
        };

        // Release the held bytes and verify DropImageData arrives with the exact same drop_id.
        gate.release();
        let resolve_deadline = Instant::now() + Duration::from_secs(2);
        while Instant::now() < resolve_deadline && sent_actions.borrow().len() < 2 {
            pump(25);
        }
        let actions = sent_actions.borrow();
        assert_eq!(
            actions.len(),
            2,
            "expected promise + DropImageData: {actions:?}"
        );
        match &actions[1] {
            GuiAction::DropImageData {
                drop_id,
                target: DropTarget::Home(88),
                media_type,
                data,
                ..
            } => {
                assert_eq!(*drop_id, held_drop_id);
                assert_eq!(media_type, b"image/png");
                assert_eq!(data, b"\x89PNG\r\n\x1a\nheld-png");
            }
            other => panic!("expected DropImageData with drop_id {held_drop_id}, got: {other:?}"),
        }

        source_win.close();
        surface.clear_drop_feedback();
    }

    // 9. Theme renders across astrodark, catppuccin_frappe, and catppuccin_latte (saved when MINGA_CAPTURE_DIR is set).
    let capture_dir = std::env::var_os(CAPTURE_ENV).map(PathBuf::from);
    if capture_dir.is_some() {
        let mut visual_home = home_payload(b"Explain these screenshots.");
        visual_home.composer_image_offer = 99;
        visual_home.composer_images = vec![
            HomeComposerImage {
                id: 201,
                name: b"shot.png".to_vec(),
            },
            HomeComposerImage {
                id: 202,
                name: b"architecture-diagram.webp".to_vec(),
            },
        ];
        let mut cur_chrome = chrome;
        for (seq, bundled) in (12u32..).zip(themes.iter()) {
            sheet.set_roles(&bundled.roles);
            cur_chrome = stage_home_with_theme(
                &mut model,
                &cur_chrome,
                seq,
                visual_home.clone(),
                gui_theme_from_roles(&bundled.roles),
            );
            surface.present(Presented {
                committed: model.committed(),
                chrome: &cur_chrome,
            });
            surface.clear_drop_feedback();
            surface.handle_drop_result(&GuiDropResult {
                drop_id: HOME_DROP_ID_MASK | 99,
                outcome: DropOutcome::Refused,
                announcement: b"Home can attach up to 4 images.".to_vec(),
            });
            let _ = surface.preview_drop_paths(&[Path::new("/tmp/preview.png")]);
            let png = settle_and_render_png(&window, &root, 1160, 820);
            maybe_save_png(
                capture_dir.as_deref(),
                &format!("home-attachments-{}.png", bundled.id),
                &png,
            );
            surface.clear_drop_feedback();
        }
    }
}
