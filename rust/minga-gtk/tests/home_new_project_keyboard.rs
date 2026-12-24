//! Headless Xvfb GTK4 widget tests for focused CUA `*home*` and `NewProjectModal` keyboard routing (#6131).
//!
//! Covers real `gtk::Window` widget focus on both the `*home*` `gtk::TextView` composer and the `NewProjectModal` `gtk::Entry` internal `gtk::Text` delegate, `Ctrl+Shift+N` opening New Project and `Ctrl+P` / registered editor command chords reaching the editor while text entry, editing shortcuts, and input-method composition stay in the text widget, plus focused dialog typing, paste (`Ctrl+V` and `Ctrl+Shift+V`), `Return` submit, `Escape` cancel, and focus restoration back to the `*home*` composer.

#[path = "support/xserver.rs"]
mod xserver;

use std::cell::RefCell;
use std::process::Command as ProcessCommand;
use std::rc::Rc;
use std::time::{Duration, Instant};

use gtk::glib::translate::IntoGlib;
use gtk::prelude::*;
use gtk::{gdk, glib};
use gtk4 as gtk;
use minga_gtk::shell::chrome::Chrome;
use minga_gtk::shell::intents::IntentSink;
use minga_gtk::shell::keys::{self, mods};
use minga_gtk::style::{RoleColors, Stylesheet, bundled_themes};
use minga_gtk::surface::new_project_modal::NewProjectModal;
use minga_gtk::surface::panels::Panel;
use minga_gtk::surface::{Presented, Surface, SurfaceKind};
use minga_model::Model;
use minga_model::connection::{Delivery, Frame as Transaction};
use minga_model::design_tokens::ColorRole;
use minga_reference::build::theme_slots;
use minga_reference::frame::{Frame as ReferenceFrame, FrameEnd as ReferenceEnd};
use minga_wire::Command;
use minga_wire::generated::messages::{GuiNewProjectModal, NewProjectStep};
use minga_wire::hand::gui_empty_state::{
    EmptyStateHome, EmptyStateItem, EmptyStateSection, GuiEmptyState, ItemKind, SectionId,
};
use minga_wire::hand::gui_theme::{GuiTheme, ThemeSlot};
use minga_wire::outbound::{GuiAction, KeyPress, Outbound};

const CHILD: &str = "MINGA_HOME_NEW_PROJECT_KEYBOARD_CHILD";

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
        .env("GTK_IM_MODULE", "gtk-im-context-simple")
        .env_remove("GTK_A11Y")
        .env_remove("WAYLAND_DISPLAY");
    let output = cmd.output().expect("the child runs");
    print!("{}", String::from_utf8_lossy(&output.stdout));
    assert!(
        output.status.success(),
        "home_new_project_keyboard widget test failed:\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
    println!("test home_new_project_keyboard ... ok");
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

fn flush_events() {
    let context = glib::MainContext::default();
    while context.iteration(false) {}
}

fn pump_until(what: &str, pred: impl Fn() -> bool) {
    let context = glib::MainContext::default();
    let deadline = Instant::now() + Duration::from_secs(5);
    while !pred() {
        assert!(Instant::now() < deadline, "timed out waiting for {what}");
        context.iteration(false);
        std::thread::sleep(Duration::from_millis(5));
    }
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

fn stage_frame(
    model: &mut Model,
    chrome: &Chrome,
    seq: u32,
    roles: &RoleColors,
    home: EmptyStateHome,
    modal: GuiNewProjectModal,
) -> Chrome {
    let rf = ReferenceFrame::committed(
        1,
        seq,
        seq.saturating_sub(1),
        vec![
            theme_cmd(roles),
            Command::GuiEmptyState(GuiEmptyState::Visible(home)),
            Command::GuiNewProjectModal(modal),
        ],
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

fn cua_home() -> EmptyStateHome {
    EmptyStateHome {
        version: 3,
        place: 0,
        title: b"minga".to_vec(),
        composer_focused: 1,
        composer_target_label: b"Scratch".to_vec(),
        composer_is_scratch: 1,
        composer_placeholder: b"Ask Minga anything...".to_vec(),
        model_label: b"Claude Sonnet 4".to_vec(),
        thinking_label: b"Medium".to_vec(),
        provider_status: 1,
        sections: vec![EmptyStateSection {
            section_id: SectionId::NextActions,
            title: b"Start".to_vec(),
            empty: Vec::new(),
            active_count: 0,
            items: vec![
                EmptyStateItem {
                    kind: ItemKind::Action,
                    id: b"action-project_new".to_vec(),
                    label: b"New project".to_vec(),
                    chord: "\u{2303}\u{21E7}N".as_bytes().to_vec(),
                    ..EmptyStateItem::default()
                },
                EmptyStateItem {
                    kind: ItemKind::Action,
                    id: b"action-project_find_file".to_vec(),
                    label: b"Find a file".to_vec(),
                    chord: "\u{2303}P".as_bytes().to_vec(),
                    ..EmptyStateItem::default()
                },
            ],
        }],
        ..EmptyStateHome::default()
    }
}

fn emit_key(
    ctrl: &gtk::EventControllerKey,
    keyval: gdk::Key,
    keycode: u32,
    state: gdk::ModifierType,
) -> bool {
    ctrl.emit_by_name("key-pressed", &[&keyval.into_glib(), &keycode, &state])
}

fn keycode_for(display: &gdk::Display, key: gdk::Key) -> u32 {
    display
        .map_keyval(key)
        .and_then(|keys| keys.first().map(|k| k.keycode()))
        .unwrap_or(0)
}

fn child() {
    gtk::init().expect("GTK initializes on private Xvfb");
    if let Some(settings) = gtk::Settings::default() {
        settings.set_gtk_enable_animations(false);
        settings.set_gtk_cursor_blink(false);
    }

    let themes = bundled_themes().expect("bundled themes load");
    let frappe = themes
        .iter()
        .find(|t| t.id == "catppuccin_frappe")
        .expect("catppuccin_frappe");
    let display = gdk::Display::default().expect("default display");
    let _sheet = Stylesheet::install(&display, &frappe.roles);

    let sent = Rc::new(RefCell::new(Vec::<Outbound>::new()));
    let log = Rc::clone(&sent);
    let sink = IntentSink::new(move |msg| {
        log.borrow_mut().push(msg.clone());
        true
    });

    let panel = Rc::new(Panel::new(SurfaceKind::EmptyState, sink.clone()));
    let modal = Rc::new(NewProjectModal::new(sink.clone()));

    let overlay = gtk::Overlay::builder()
        .hexpand(true)
        .vexpand(true)
        .css_classes(["minga-surface"])
        .build();
    overlay.set_child(Some(&panel.widget()));
    overlay.add_overlay(&modal.widget());

    let window = gtk::Window::builder()
        .default_width(1080)
        .default_height(720)
        .decorated(false)
        .child(&overlay)
        .build();

    // Mirrors Shell::install_keys Capture-phase order: NewProjectModal first, then Home composer chord routing.
    let window_keys = gtk::EventControllerKey::new();
    window_keys.set_propagation_phase(gtk::PropagationPhase::Capture);
    {
        let modal = Rc::clone(&modal);
        let panel = Rc::clone(&panel);
        let sink = sink.clone();
        window_keys.connect_key_pressed(move |ctrl, keyval, keycode, state| {
            if let Some(propagation) = modal.route_key_press(keyval, state) {
                return propagation;
            }
            if panel.home_composer_owns_input() {
                let unshifted = ctrl
                    .widget()
                    .and_then(|w| {
                        w.display().translate_key(
                            keycode,
                            gdk::ModifierType::empty(),
                            ctrl.group() as i32,
                        )
                    })
                    .map(|(k, ..)| k);
                if let Some((codepoint, modifiers)) =
                    keys::home_composer_editor_chord(keys::route(keyval, unshifted, state))
                {
                    sink.key(codepoint, modifiers);
                    return glib::Propagation::Stop;
                }
                return glib::Propagation::Proceed;
            }
            glib::Propagation::Proceed
        });
    }
    window.add_controller(window_keys.clone());

    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let home = cua_home();

    // 1. Present focused CUA Home and verify real GTK focus lands on the TextView composer.
    chrome = stage_frame(
        &mut model,
        &chrome,
        1,
        &frappe.roles,
        home.clone(),
        GuiNewProjectModal::default(),
    );
    let present = |m: &Model, c: &Chrome| {
        let modal_was_open = modal.owns_input();
        let presented = Presented {
            committed: m.committed(),
            chrome: c,
        };
        panel.present(presented);
        modal.present(c);
        if modal_was_open && !modal.owns_input() {
            panel.grab_home_composer_focus();
        }
    };
    present(&model, &chrome);

    window.present();
    settle(overlay.upcast_ref::<gtk::Widget>());
    flush_events();

    let composer_view = panel
        .home_composer_view()
        .expect("EmptyState panel exposes Home composer TextView");
    assert!(
        composer_view.has_focus(),
        "focused CUA Home must give real GTK focus to composer_view"
    );
    assert!(
        panel.home_composer_owns_input(),
        "panel.home_composer_owns_input() must be true on focused CUA Home"
    );

    // 2. Plain text entry, IM composition keys, and TextView editing chords stay with the TextView while registered editor command chords reach the BEAM.
    sent.borrow_mut().clear();
    let key_a = keycode_for(&display, gdk::Key::a);
    assert!(
        !emit_key(&window_keys, gdk::Key::a, key_a, gdk::ModifierType::empty()),
        "plain typing must proceed to Home composer TextView"
    );
    let key_u = keycode_for(&display, gdk::Key::u);
    assert!(
        !emit_key(
            &window_keys,
            gdk::Key::U,
            key_u,
            gdk::ModifierType::CONTROL_MASK | gdk::ModifierType::SHIFT_MASK,
        ),
        "Ctrl+Shift+U IM hex composition must proceed to Home composer TextView"
    );
    let key_v = keycode_for(&display, gdk::Key::v);
    assert!(
        !emit_key(
            &window_keys,
            gdk::Key::v,
            key_v,
            gdk::ModifierType::CONTROL_MASK
        ),
        "Ctrl+V must proceed to Home composer TextView"
    );
    assert!(
        !sent
            .borrow()
            .iter()
            .any(|m| matches!(m, Outbound::KeyPress(_))),
        "text entry, IM, and editing chords must not emit Outbound::KeyPress"
    );

    // Real TextBuffer / TextView text entry and IM commit emit EmptyStateComposerChange.
    composer_view
        .buffer()
        .insert_interactive_at_cursor("Draft ", true);
    composer_view.emit_insert_at_cursor("\u{732B}");
    flush_events();
    assert!(
        sent.borrow().iter().any(|m| matches!(
            m,
            Outbound::GuiAction(GuiAction::EmptyStateComposerChange { text })
                if text == "Draft \u{732B}".as_bytes()
        )),
        "typing and IM commit in Home composer must emit EmptyStateComposerChange, got {:?}",
        *sent.borrow()
    );

    // Ctrl+P opens Find a File from focused Home composer.
    sent.borrow_mut().clear();
    let key_p = keycode_for(&display, gdk::Key::p);
    assert!(
        emit_key(
            &window_keys,
            gdk::Key::p,
            key_p,
            gdk::ModifierType::CONTROL_MASK
        ),
        "Ctrl+P must be routed as an editor command chord from focused Home composer"
    );
    assert!(
        sent.borrow().iter().any(|m| matches!(
            m,
            Outbound::KeyPress(KeyPress {
                codepoint: 'p',
                modifiers,
                ..
            }) if *modifiers == mods::CTRL
        )),
        "Ctrl+P must emit KeyPress('p', CTRL), got {:?}",
        *sent.borrow()
    );

    // Ctrl+Shift+N opens New Project from focused Home composer.
    sent.borrow_mut().clear();
    let key_n = keycode_for(&display, gdk::Key::n);
    assert!(
        emit_key(
            &window_keys,
            gdk::Key::N,
            key_n,
            gdk::ModifierType::CONTROL_MASK | gdk::ModifierType::SHIFT_MASK,
        ),
        "Ctrl+Shift+N must be routed as an editor command chord from focused Home composer"
    );
    assert!(
        sent.borrow().iter().any(|m| matches!(
            m,
            Outbound::KeyPress(KeyPress {
                codepoint: 'n',
                modifiers,
                ..
            }) if *modifiers == (mods::CTRL | mods::SHIFT)
        )),
        "Ctrl+Shift+N must emit KeyPress('n', CTRL | SHIFT), got {:?}",
        *sent.borrow()
    );

    // 3. Stage the open New Project dialog; verify real delegate focus and keyboard input.
    let open_modal = GuiNewProjectModal {
        visible: 1,
        can_submit: 0,
        title: b"New project".to_vec(),
        path_text: Vec::new(),
        submit_label: b"Create project".to_vec(),
        submit_key: "\u{21A9}".as_bytes().to_vec(),
        cancel_label: b"Cancel".to_vec(),
        cancel_key: b"esc".to_vec(),
        ..GuiNewProjectModal::default()
    };
    chrome = stage_frame(
        &mut model,
        &chrome,
        2,
        &frappe.roles,
        home.clone(),
        open_modal,
    );
    present(&model, &chrome);
    settle(overlay.upcast_ref::<gtk::Widget>());
    flush_events();

    assert!(modal.owns_input());
    let delegate = modal
        .entry()
        .delegate()
        .expect("gtk::Entry exposes internal gtk::Text delegate")
        .downcast::<gtk::Text>()
        .expect("delegate is gtk::Text");
    assert!(
        delegate.has_focus(),
        "opening NewProjectModal must give real GTK focus to the Entry's internal gtk::Text delegate"
    );
    assert!(
        modal.entry_has_focus(),
        "delegate-aware entry_has_focus() must be true while delegate owns focus"
    );
    assert!(
        !panel.home_composer_owns_input(),
        "Home composer must no longer own input while NewProjectModal is open"
    );

    // Typing and Ctrl+V are NOT swallowed by the modal Capture controller.
    sent.borrow_mut().clear();
    assert!(
        !emit_key(&window_keys, gdk::Key::a, key_a, gdk::ModifierType::empty()),
        "typing inside focused NewProjectModal must proceed to the Entry delegate"
    );
    assert!(
        !emit_key(
            &window_keys,
            gdk::Key::v,
            key_v,
            gdk::ModifierType::CONTROL_MASK
        ),
        "Ctrl+V inside focused NewProjectModal must proceed to the Entry delegate"
    );
    assert!(
        sent.borrow().is_empty(),
        "typing/Ctrl+V navigation check must not emit spurious actions"
    );

    // Typing into the entry and pasting via clipboard emits NewProjectModalChange.
    delegate.emit_insert_at_cursor("~/code/");
    flush_events();
    assert!(
        sent.borrow().iter().any(|m| matches!(
            m,
            Outbound::GuiAction(GuiAction::NewProjectModalChange { path_text })
                if path_text == b"~/code/"
        )),
        "typing in NewProjectModal must emit NewProjectModalChange"
    );

    sent.borrow_mut().clear();
    modal.entry().clipboard().set_text("pulse");
    delegate.emit_paste_clipboard();
    pump_until("Ctrl+V paste updates entry", || {
        modal.entry().text().as_str() == "~/code/pulse"
    });
    assert!(
        sent.borrow().iter().any(|m| matches!(
            m,
            Outbound::GuiAction(GuiAction::NewProjectModalChange { path_text })
                if path_text == b"~/code/pulse"
        )),
        "pasting into NewProjectModal must emit NewProjectModalChange"
    );

    // Ctrl+Shift+V also pastes into the entry (stripping newlines).
    sent.borrow_mut().clear();
    modal.entry().clipboard().set_text("-cli\n");
    assert!(
        emit_key(
            &window_keys,
            gdk::Key::V,
            key_v,
            gdk::ModifierType::CONTROL_MASK | gdk::ModifierType::SHIFT_MASK,
        ),
        "Ctrl+Shift+V inside focused NewProjectModal is handled cleanly"
    );
    pump_until("Ctrl+Shift+V paste appends to entry", || {
        modal.entry().text().as_str() == "~/code/pulse-cli"
    });
    assert!(
        sent.borrow().iter().any(|m| matches!(
            m,
            Outbound::GuiAction(GuiAction::NewProjectModalChange { path_text })
                if path_text == b"~/code/pulse-cli"
        )),
        "Ctrl+Shift+V paste must emit NewProjectModalChange"
    );

    // IME composition lets Return commit the composition rather than submitting early.
    sent.borrow_mut().clear();
    delegate.emit_by_name::<()>("preedit-changed", &[&"e9"]);
    assert!(
        !emit_key(
            &window_keys,
            gdk::Key::Return,
            0,
            gdk::ModifierType::empty()
        ),
        "Return during active IM preedit must proceed to the Entry delegate"
    );
    assert!(
        sent.borrow().is_empty(),
        "Return during IM preedit must not submit or cancel the modal"
    );
    delegate.emit_by_name::<()>("preedit-changed", &[&""]);

    // 4. Valid path staged -> Return submits; Escape cancels.
    let valid_modal = GuiNewProjectModal {
        visible: 1,
        can_submit: 1,
        title: b"New project".to_vec(),
        path_text: b"~/code/pulse-cli".to_vec(),
        resolved_path: b"~/code/pulse-cli".to_vec(),
        status_text: b"Creates ~/code/pulse-cli".to_vec(),
        submit_label: b"Create project".to_vec(),
        submit_key: "\u{21A9}".as_bytes().to_vec(),
        cancel_label: b"Cancel".to_vec(),
        cancel_key: b"esc".to_vec(),
        steps: vec![NewProjectStep {
            label: b"1. mkdir -p".to_vec(),
        }],
        ..GuiNewProjectModal::default()
    };
    chrome = stage_frame(
        &mut model,
        &chrome,
        3,
        &frappe.roles,
        home.clone(),
        valid_modal,
    );
    present(&model, &chrome);
    flush_events();
    assert!(
        modal.entry_has_focus(),
        "entry delegate focus stays intact after valid path echo"
    );

    sent.borrow_mut().clear();
    assert!(
        emit_key(
            &window_keys,
            gdk::Key::Return,
            0,
            gdk::ModifierType::empty()
        ),
        "Return inside focused valid NewProjectModal must submit"
    );
    assert_eq!(
        sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::NewProjectModalSubmit)]
    );

    sent.borrow_mut().clear();
    assert!(
        emit_key(
            &window_keys,
            gdk::Key::Escape,
            0,
            gdk::ModifierType::empty()
        ),
        "Escape inside NewProjectModal must cancel"
    );
    assert_eq!(
        sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::NewProjectModalCancel)]
    );

    // 5. Dismissing the modal restores focus cleanly to the Home composer.
    chrome = stage_frame(
        &mut model,
        &chrome,
        4,
        &frappe.roles,
        home,
        GuiNewProjectModal::default(),
    );
    present(&model, &chrome);
    flush_events();
    assert!(!modal.owns_input());
    assert!(!modal.entry_has_focus());
    assert!(
        composer_view.has_focus() && panel.home_composer_owns_input(),
        "closing NewProjectModal must restore real GTK focus to Home composer"
    );
}
