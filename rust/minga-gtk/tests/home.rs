//! Headless Xvfb GTK4 widget tests for `HomeSurface` (#6126).
//!
//! Covers replacing a selection in one GTK edit transaction, as paste does: Home emits one `composer_change` and restores the original draft when the BEAM rejects an oversized edit.

#[path = "support/xserver.rs"]
mod xserver;

use std::cell::RefCell;
use std::process::Command as ProcessCommand;
use std::rc::Rc;
use std::time::{Duration, Instant};

use gtk::prelude::*;
use gtk::{gdk, glib};
use gtk4 as gtk;
use minga_gtk::shell::chrome::Chrome;
use minga_gtk::shell::intents::IntentSink;
use minga_gtk::style::{Stylesheet, bundled_themes};
use minga_gtk::surface::home::{
    HomeSurface, MAX_COMPOSER_BYTES, PLACE_FOLDER, PROVIDER_INSTALLING,
};
use minga_gtk::surface::{Presented, Surface};
use minga_model::{Frame, FrameEnd, Model, Status};
use minga_reference::build::theme;
use minga_reference::frame::{Frame as ReferenceFrame, FrameEnd as ReferenceEnd};
use minga_wire::Command;
use minga_wire::hand::gui_empty_state::{
    EmptyStateHome, EmptyStateItem, EmptyStateSection, GuiEmptyState, ItemKind, SectionId,
};
use minga_wire::outbound::{
    GuiAction, Outbound, SINGLETON_OFFER, SURFACE_EMPTY_STATE, encode_outbound,
};

const CHILD: &str = "MINGA_HOME_TEST_CHILD";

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
    let rf = ReferenceFrame::committed(
        1,
        seq,
        seq.saturating_sub(1),
        vec![
            theme(1),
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
    let _sheet = Stylesheet::install(&display, &themes[0].roles);

    let sent_actions: Rc<RefCell<Vec<GuiAction>>> = Rc::new(RefCell::new(Vec::new()));
    let click_packets = Rc::new(RefCell::new(None::<Vec<Vec<u8>>>));
    let sink = {
        let sent_actions = Rc::clone(&sent_actions);
        let click_packets = Rc::clone(&click_packets);
        IntentSink::new(move |msg| {
            if let Some(packets) = click_packets.borrow_mut().as_mut() {
                let mut bytes = Vec::new();
                encode_outbound(msg, &mut bytes).expect("encode GTK sink message");
                packets.push(bytes);
            }
            if let Outbound::GuiAction(action) = msg {
                sent_actions.borrow_mut().push(action.clone());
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
}
