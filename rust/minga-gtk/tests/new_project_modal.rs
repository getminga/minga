//! Headless Xvfb GTK4 widget tests for `NewProjectModal` centering and narrow layout accessibility (#6134).
//!
//! Renders `NewProjectModal` inside real `gtk::Window` instances across the path preview, existing-repo, submitting, and error states at an unchanged viewport size, verifying optical centering tracks each state's measured card height and that narrow and short viewports keep the entire dialog accessible.

#[path = "support/xserver.rs"]
mod xserver;

use std::cell::Cell;
use std::process::Command as ProcessCommand;
use std::rc::Rc;
use std::time::{Duration, Instant};

use gtk::prelude::*;
use gtk::{gdk, glib};
use gtk4 as gtk;
use minga_gtk::shell::chrome::Chrome;
use minga_gtk::shell::intents::IntentSink;
use minga_gtk::style::{RoleColors, Stylesheet, bundled_themes};
use minga_gtk::surface::new_project_modal::NewProjectModal;
use minga_model::Model;
use minga_model::connection::{Delivery, Frame as Transaction};
use minga_model::design_tokens::ColorRole;
use minga_reference::build::theme_slots;
use minga_reference::frame::{Frame as ReferenceFrame, FrameEnd as ReferenceEnd};
use minga_wire::Command;
use minga_wire::generated::messages::{GuiNewProjectModal, NewProjectStep};
use minga_wire::hand::gui_theme::{GuiTheme, ThemeSlot};
use minga_wire::outbound::Outbound;

const CHILD: &str = "MINGA_NEW_PROJECT_MODAL_CHILD";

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
        "new_project_modal widget test failed:\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
    println!("test new_project_modal ... ok");
}

fn settle(widget: &impl IsA<gtk::Widget>) {
    let context = glib::MainContext::default();
    let deadline = Instant::now() + Duration::from_secs(10);
    while !widget.is_mapped() {
        assert!(Instant::now() < deadline, "timed out waiting for map");
        context.iteration(true);
    }
    let clock = widget.frame_clock().expect("mapped widget has frame clock");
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
}

fn delivery_from_reference(rf: &ReferenceFrame) -> Delivery {
    let ReferenceEnd::Commit(commit) = rf.end() else {
        panic!("expected committed frame");
    };
    Delivery::Frame(Transaction {
        begin: rf.begin().clone(),
        commands: rf.commands().to_vec(),
        commit: commit.clone(),
    })
}

fn theme_cmd(roles: &RoleColors) -> Command {
    let mut slots = theme_slots(1);
    for role in ColorRole::ALL {
        let rgb = roles.get(role);
        if let Some(existing) = slots.iter_mut().find(|s| s.slot_id == role.slot()) {
            existing.r = rgb.0;
            existing.g = rgb.1;
            existing.b = rgb.2;
        } else {
            slots.push(ThemeSlot {
                slot_id: role.slot(),
                r: rgb.0,
                g: rgb.1,
                b: rgb.2,
            });
        }
    }
    Command::GuiTheme(GuiTheme { slots })
}

fn stage_modal(
    model: &mut Model,
    chrome: &Chrome,
    seq: u32,
    roles: &RoleColors,
    modal: GuiNewProjectModal,
) -> Chrome {
    let rf = ReferenceFrame::committed(
        1,
        seq,
        seq.saturating_sub(1),
        vec![theme_cmd(roles), Command::GuiNewProjectModal(modal)],
    );
    let (status, staged) = model.handle_checked(&delivery_from_reference(&rf), |next, frame| {
        chrome.stage(next, frame)
    });
    assert!(
        matches!(status, Some(Outbound::FrameApplied(_))),
        "unexpected frame status: {status:?}"
    );
    staged.expect("staged frame").chrome
}

fn find_widget_with_class(root: &gtk::Widget, class: &str) -> Option<gtk::Widget> {
    if root.has_css_class(class) {
        return Some(root.clone());
    }
    let mut child = root.first_child();
    while let Some(current) = child {
        if let Some(found) = find_widget_with_class(&current, class) {
            return Some(found);
        }
        child = current.next_sibling();
    }
    None
}

fn find_descendant<T: IsA<gtk::Widget>>(root: &gtk::Widget) -> Option<T> {
    if let Ok(typed) = root.clone().downcast::<T>() {
        return Some(typed);
    }
    let mut child = root.first_child();
    while let Some(current) = child {
        if let Some(found) = find_descendant::<T>(&current) {
            return Some(found);
        }
        child = current.next_sibling();
    }
    None
}

fn base_modal() -> GuiNewProjectModal {
    GuiNewProjectModal {
        visible: 1,
        can_submit: 1,
        title: b"New project".to_vec(),
        path_text: b"~/code/pulse-cli".to_vec(),
        resolved_path: b"~/code/pulse-cli".to_vec(),
        submit_label: b"Create project".to_vec(),
        submit_key: "\u{21A9}".as_bytes().to_vec(),
        cancel_label: b"Cancel".to_vec(),
        cancel_key: b"esc".to_vec(),
        steps: vec![
            NewProjectStep {
                label: b"1. mkdir -p".to_vec(),
            },
            NewProjectStep {
                label: b"2. git init".to_vec(),
            },
            NewProjectStep {
                label: b"3. Register and open Home".to_vec(),
            },
        ],
        generation: 1,
        acknowledged_edit_seq: 0,
        ..GuiNewProjectModal::default()
    }
}

fn build_harness(
    width: i32,
    height: i32,
) -> (gtk::Window, gtk::Overlay, NewProjectModal, Model, Chrome) {
    let sink = IntentSink::new(|_| true);
    let modal = NewProjectModal::new(sink);
    let overlay = gtk::Overlay::builder()
        .hexpand(true)
        .vexpand(true)
        .css_classes(["minga-surface"])
        .build();
    let backdrop = gtk::Box::builder().hexpand(true).vexpand(true).build();
    overlay.set_child(Some(&backdrop));
    overlay.add_overlay(&modal.widget());

    let window = gtk::Window::builder()
        .default_width(width)
        .default_height(height)
        .decorated(false)
        .child(&overlay)
        .build();
    window.present();
    settle(&window);
    (window, overlay, modal, Model::new(), Chrome::default())
}

fn child() {
    gtk::init().expect("GTK initializes on private Xvfb");
    if let Some(settings) = gtk::Settings::default() {
        settings.set_gtk_enable_animations(false);
    }

    let themes = bundled_themes().expect("bundled themes load");
    let frappe = themes
        .iter()
        .find(|t| t.id == "catppuccin_frappe")
        .expect("catppuccin_frappe");
    let display = gdk::Display::default().expect("default display");
    let _sheet = Stylesheet::install(&display, &frappe.roles);

    // 1. At an unchanged 1080x720 viewport, all four states center optically using their actual measured card heights.
    let (win, overlay, modal, mut model, mut chrome) = build_harness(1080, 720);

    let preview_modal = base_modal();
    let existing_modal = GuiNewProjectModal {
        is_existing_git: 1,
        status_text: b"Existing git repository found at ~/code/pulse-cli.".to_vec(),
        create_hint: b"Will register this folder and open Project Home without re-running git init. Additional guidance wraps cleanly across multiple lines to make this state taller than the single-line submitting banner.".to_vec(),
        generation: 2,
        ..base_modal()
    };
    let submitting_modal = GuiNewProjectModal {
        submitting: 1,
        can_submit: 0,
        status_text: b"Creating repository...".to_vec(),
        generation: 3,
        ..base_modal()
    };
    let error_modal = GuiNewProjectModal {
        can_submit: 0,
        resolved_path: Vec::new(),
        error: b"Could not create /srv/unwritable/very/long/project/path because permission was denied while creating the target directory.".to_vec(),
        generation: 4,
        ..base_modal()
    };

    let states = [
        ("preview", preview_modal.clone()),
        ("existing", existing_modal.clone()),
        ("submitting", submitting_modal),
        ("error", error_modal),
        ("preview_again", preview_modal),
    ];

    let mut measured = Vec::new();
    for (seq, (name, payload)) in (1u32..).zip(states) {
        let is_submitting = payload.submitting != 0;
        chrome = stage_modal(&mut model, &chrome, seq, &frappe.roles, payload);
        modal.present(&chrome);
        settle(&win);

        if !is_submitting {
            assert!(
                modal.entry_has_focus(),
                "{name}: path entry must hold GTK focus when not submitting"
            );
        }

        assert_eq!(
            overlay.width(),
            1080,
            "{name}: viewport width must stay unchanged"
        );
        assert_eq!(
            overlay.height(),
            720,
            "{name}: viewport height must stay unchanged"
        );

        let card =
            find_widget_with_class(&modal.widget(), "minga-new-project-card").expect("card widget");
        let bounds = card.compute_bounds(&overlay).expect("card bounds");
        let (_, nat_h, _, _) = card.measure(gtk::Orientation::Vertical, 560);
        assert!(
            (f64::from(bounds.width()) - 560.0).abs() <= 1.0,
            "{name}: expected 560px card width, got {}",
            bounds.width()
        );
        assert!(
            (f64::from(bounds.height()) - f64::from(nat_h)).abs() <= 1.0,
            "{name}: rendered card height {} must match measured height {nat_h}",
            bounds.height()
        );
        let expected_y = ((720.0 * 0.35) - (f64::from(nat_h) / 2.0)).max(42.0);
        assert!(
            (f64::from(bounds.y()) - expected_y).abs() <= 1.5,
            "{name}: expected optical y ~{expected_y} for height {nat_h}, got {}",
            bounds.y()
        );
        assert!(
            (f64::from(bounds.x()) - 260.0).abs() <= 1.0,
            "{name}: expected centered x=260, got {}",
            bounds.x()
        );
        measured.push((name, bounds.y(), bounds.height()));
    }

    let (_, preview_y, preview_h) = measured[0];
    let (_, existing_y, existing_h) = measured[1];
    let (_, submitting_y, submitting_h) = measured[2];
    let (_, error_y, error_h) = measured[3];
    let (_, preview_again_y, preview_again_h) = measured[4];

    assert!(
        existing_h > submitting_h + 10.0,
        "existing ({existing_h}) must be noticeably taller than submitting ({submitting_h})"
    );
    assert!(
        preview_h > submitting_h + 5.0,
        "preview ({preview_h}) must be taller than submitting ({submitting_h})"
    );
    assert!(
        error_h > submitting_h + 2.0,
        "error ({error_h}) must be taller than submitting ({submitting_h})"
    );
    assert!(
        existing_y < submitting_y - 5.0,
        "taller existing card (y={existing_y}) must sit higher than shorter submitting card (y={submitting_y}) to remain optically centered"
    );
    assert!(
        preview_y < submitting_y - 2.0,
        "taller preview card (y={preview_y}) must sit higher than submitting card (y={submitting_y})"
    );
    assert!(
        error_y < submitting_y - 1.0,
        "taller error card (y={error_y}) must sit higher than submitting card (y={submitting_y})"
    );
    assert!(
        (preview_y - preview_again_y).abs() <= 1.0 && (preview_h - preview_again_h).abs() <= 1.0,
        "returning to preview must restore identical position ({preview_y} vs {preview_again_y}) and height ({preview_h} vs {preview_again_h})"
    );
    win.close();

    // 2. Narrow viewport (360x520): wraps unspaced paths and step pills cleanly and stays inside the viewport.
    let (narrow_win, narrow_overlay, narrow_modal, mut narrow_model, mut narrow_chrome) =
        build_harness(360, 520);
    let long_narrow = GuiNewProjectModal {
        path_text: b"~/code/very/long/unbroken/project/directory/name".to_vec(),
        resolved_path: b"~/code/very/long/unbroken/project/directory/name".to_vec(),
        ..base_modal()
    };
    narrow_chrome = stage_modal(
        &mut narrow_model,
        &narrow_chrome,
        1,
        &frappe.roles,
        long_narrow,
    );
    narrow_modal.present(&narrow_chrome);
    settle(&narrow_win);

    let narrow_card = find_widget_with_class(&narrow_modal.widget(), "minga-new-project-card")
        .expect("narrow card");
    let narrow_scroll =
        find_descendant::<gtk::ScrolledWindow>(&narrow_modal.widget()).expect("narrow scroll");
    let narrow_scroll_bounds = narrow_scroll
        .compute_bounds(&narrow_overlay)
        .expect("narrow scroll bounds");
    let narrow_card_bounds = narrow_card
        .compute_bounds(&narrow_overlay)
        .expect("narrow card bounds");
    assert!(
        narrow_scroll_bounds.x() >= 19.0
            && narrow_scroll_bounds.x() + narrow_scroll_bounds.width() <= 341.0,
        "narrow scroll must stay inset inside 360px width: {narrow_scroll_bounds:?}"
    );
    assert!(
        narrow_card_bounds.width() <= 321.0,
        "narrow card must wrap within 320px instead of overflowing: {narrow_card_bounds:?}"
    );
    for class in [
        "minga-new-project-entry",
        "minga-new-project-btn",
        "minga-new-project-primary",
    ] {
        let widget = find_widget_with_class(&narrow_modal.widget(), class)
            .unwrap_or_else(|| panic!("missing {class}"));
        let b = widget
            .compute_bounds(&narrow_overlay)
            .expect("control bounds");
        assert!(
            b.x() >= 0.0
                && b.y() >= 0.0
                && b.x() + b.width() <= 360.5
                && b.y() + b.height() <= 520.5,
            "{class} must stay visible inside 360x520 narrow viewport: {b:?}"
        );
    }
    narrow_win.close();

    // 3. Very short and narrow viewport (260x170): clamps inside viewport and scrolls so header and footer remain accessible.
    let (short_win, short_overlay, short_modal, mut short_model, mut short_chrome) =
        build_harness(260, 170);
    short_chrome = stage_modal(
        &mut short_model,
        &short_chrome,
        1,
        &frappe.roles,
        existing_modal,
    );
    short_modal.present(&short_chrome);
    settle(&short_win);

    let short_scroll =
        find_descendant::<gtk::ScrolledWindow>(&short_modal.widget()).expect("short scroll");
    let short_scroll_bounds = short_scroll
        .compute_bounds(&short_overlay)
        .expect("short scroll bounds");
    assert!(
        short_scroll_bounds.x() >= 0.0
            && short_scroll_bounds.y() >= 0.0
            && short_scroll_bounds.x() + short_scroll_bounds.width() <= 260.5
            && short_scroll_bounds.y() + short_scroll_bounds.height() <= 170.5,
        "clamped dialog container must fit inside 260x170 viewport: {short_scroll_bounds:?}"
    );
    let vadj = short_scroll.vadjustment();
    assert!(
        vadj.upper() > vadj.page_size(),
        "short viewport must make oversized dialog vertically scrollable (upper={}, page_size={})",
        vadj.upper(),
        vadj.page_size()
    );
    vadj.set_value(vadj.upper() - vadj.page_size());
    let hadj = short_scroll.hadjustment();
    if hadj.upper() > hadj.page_size() {
        hadj.set_value(hadj.upper() - hadj.page_size());
    }
    settle(&short_win);

    let submit_btn = find_widget_with_class(&short_modal.widget(), "minga-new-project-primary")
        .expect("submit button");
    let submit_bounds = submit_btn
        .compute_bounds(&short_overlay)
        .expect("submit bounds after scroll");
    assert!(
        submit_bounds.x() >= -0.5
            && submit_bounds.x() + submit_bounds.width() <= 260.5
            && submit_bounds.y() >= -0.5
            && submit_bounds.y() + submit_bounds.height() <= 170.5,
        "scrolling short dialog must bring primary footer button into 260x170 viewport: {submit_bounds:?}"
    );
    short_win.close();
}
