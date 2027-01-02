//! Headless Xvfb GTK4 widget tests for focused CUA `*home*` and `NewProjectModal` keyboard routing (#6131).
//!
//! Drives the production `keys::route_window_capture_key`, `keys::should_forward_key_release_to_ime`, `focus::reconcile_post_present_focus`, `HomeSurface` Capture controller, and `NewProjectModal` Capture controller inside a real `gtk::Window`. Covers real widget focus on both the Home `gtk::TextView` and the `NewProjectModal` `gtk::Entry` internal `gtk::Text` delegate, IM preedit guarding on both surfaces (including clearing on blur/hide), registered editor command chords (`Ctrl+Shift+N`, `Ctrl+P`) reaching the BEAM, text entry and paste, `Return` submit, `Escape` cancel, and focus restoration back to `*home*`.

#[path = "support/xserver.rs"]
mod xserver;

use std::cell::{Cell, RefCell};
use std::process::Command as ProcessCommand;
use std::rc::Rc;
use std::time::{Duration, Instant};

use gtk::glib::translate::IntoGlib;
use gtk::prelude::*;
use gtk::{gdk, glib};
use gtk4 as gtk;
use minga_gtk::overlay::{Notice, ResyncOverlay};
use minga_gtk::shell::chrome::Chrome;
use minga_gtk::shell::composition::Ime;
use minga_gtk::shell::focus::{self, PostPresentFocus};
use minga_gtk::shell::intents::IntentSink;
use minga_gtk::shell::keys::{self, CommitOwner, WindowCaptureContext, WindowKeyPress, mods};
use minga_gtk::style::{RoleColors, Stylesheet, bundled_themes};
use minga_gtk::surface::editor::EditorSurface;
use minga_gtk::surface::new_project_modal::NewProjectModal;
use minga_gtk::surface::onboarding::OnboardingSurface;
use minga_gtk::surface::panels::Panel;
use minga_gtk::surface::picker::Picker;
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
use minga_wire::outbound::{
    GuiAction, KeyPress, Outbound, SINGLETON_OFFER, SURFACE_EMPTY_STATE, SURFACE_NEW_PROJECT_MODAL,
};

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
    home: GuiEmptyState,
    modal: GuiNewProjectModal,
) -> Chrome {
    let rf = ReferenceFrame::committed(
        1,
        seq,
        seq.saturating_sub(1),
        vec![
            theme_cmd(roles),
            Command::GuiEmptyState(home),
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

fn cua_home(composer_focused: u8) -> EmptyStateHome {
    EmptyStateHome {
        version: 3,
        place: 0,
        title: b"minga".to_vec(),
        composer_focused,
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

fn find_key_controller(widget: &impl IsA<gtk::Widget>) -> gtk::EventControllerKey {
    let controllers = widget.observe_controllers();
    for idx in 0..controllers.n_items() {
        if let Some(ctrl) = controllers
            .item(idx)
            .and_then(|o| o.downcast::<gtk::EventControllerKey>().ok())
            && ctrl.propagation_phase() == gtk::PropagationPhase::Capture
        {
            return ctrl;
        }
    }
    panic!("widget has no Capture EventControllerKey");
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

    let editor = EditorSurface::new(sink.clone());
    let panel = Rc::new(Panel::new(SurfaceKind::EmptyState, sink.clone()));
    let picker = Rc::new(Picker::new(sink.clone()));
    let modal = Rc::new(NewProjectModal::new(sink.clone()));
    let onboarding = Rc::new(OnboardingSurface::new(sink.clone()));
    let resync = Rc::new(ResyncOverlay::new(|| {}));
    let notice = Rc::new(Notice::new());

    let overlay = gtk::Overlay::builder()
        .hexpand(true)
        .vexpand(true)
        .css_classes(["minga-surface"])
        .build();
    overlay.set_child(Some(&editor.widget()));
    overlay.add_overlay(&panel.widget());
    overlay.add_overlay(&picker.widget());
    overlay.add_overlay(&modal.widget());
    overlay.add_overlay(&onboarding.widget());
    overlay.add_overlay(&resync.widget());
    overlay.add_overlay(&notice.widget());

    let window = gtk::Window::builder()
        .default_width(1080)
        .default_height(720)
        .decorated(false)
        .child(&overlay)
        .build();

    let model = Rc::new(RefCell::new(Model::new()));
    let chrome = Rc::new(RefCell::new(Chrome::default()));
    let im = gtk::IMContextSimple::new();
    im.set_client_widget(Some(&window));
    let fallback_ime_hits = Rc::new(Cell::new(0u32));
    let ime_hits_log = Rc::clone(&fallback_ime_hits);
    let ime = Ime::connect(
        &im,
        || CommitOwner::Unknown,
        |_| {},
        move |_| {
            ime_hits_log.set(ime_hits_log.get() + 1);
        },
    );

    let capture_ctx = {
        let chrome = Rc::clone(&chrome);
        let picker = Rc::clone(&picker);
        let notice = Rc::clone(&notice);
        let resync = Rc::clone(&resync);
        let onboarding = Rc::clone(&onboarding);
        let modal = Rc::clone(&modal);
        let panel = Rc::clone(&panel);
        move || {
            let picker_owns = chrome.borrow().picker_query_owns_focus() && picker.query_has_focus();
            (
                picker_owns,
                notice.clone(),
                resync.clone(),
                onboarding.clone(),
                modal.clone(),
                panel.clone(),
            )
        }
    };

    let restore_focus = {
        let chrome = Rc::clone(&chrome);
        let picker = Rc::clone(&picker);
        let modal = Rc::clone(&modal);
        let panel = Rc::clone(&panel);
        let editor = Rc::clone(&editor);
        move || {
            focus::restore_primary_focus(
                chrome.borrow().picker_query_owns_focus(),
                &picker,
                &modal,
                Some(panel.as_ref()),
                false,
                || {},
                || {
                    if let Some(view) = editor.active_view() {
                        view.grab_focus();
                    }
                },
            );
        }
    };

    // Drive the exact production Capture-phase routing function from `minga_gtk::shell::keys`.
    let window_keys = gtk::EventControllerKey::new();
    window_keys.set_propagation_phase(gtk::PropagationPhase::Capture);
    {
        let sink = sink.clone();
        let ime = Rc::clone(&ime);
        let capture_ctx = capture_ctx.clone();
        let restore_focus = restore_focus.clone();
        window_keys.connect_key_pressed(move |ctrl, keyval, keycode, state| {
            let (picker_owns, notice, resync, onboarding, modal, panel) = capture_ctx();
            let ctx = WindowCaptureContext {
                halted: false,
                picker_owns_query_input: picker_owns,
                notice: &notice,
                resync: &resync,
                onboarding: &onboarding,
                new_project_modal: &modal,
                home_panel: Some(panel.as_ref()),
            };
            let press = WindowKeyPress {
                controller: ctrl,
                keyval,
                keycode,
                state,
                require_event_for_translate: false,
            };
            if let Some(propagation) = keys::route_window_capture_key(
                &ctx,
                press,
                &restore_focus,
                |codepoint, modifiers| {
                    sink.key(codepoint, modifiers);
                },
            ) {
                return propagation;
            }
            if let Some(event) = ctrl.current_event()
                && ime.key_pressed(&event)
            {
                return glib::Propagation::Stop;
            }
            let unshifted = keys::unshifted_key(ctrl, keycode, false);
            match keys::route(keyval, unshifted, state) {
                keys::KeyRoute::Key {
                    codepoint,
                    modifiers,
                } => {
                    sink.key(codepoint, modifiers);
                }
                keys::KeyRoute::Copy => {
                    sink.action(GuiAction::CmdCopy);
                }
                keys::KeyRoute::Paste => {}
                keys::KeyRoute::Ignore => return glib::Propagation::Proceed,
            }
            glib::Propagation::Stop
        });
    }
    window.add_controller(window_keys.clone());

    let present_frame = |next_chrome: Chrome| {
        let picker_had_focus = picker.query_has_focus();
        let modal_was_open = modal.owns_input() || onboarding.owns_input();
        *chrome.borrow_mut() = next_chrome;
        let (picker_owns_focus, focus_surface) = {
            let model_ref = model.borrow();
            let chrome_ref = chrome.borrow();
            let presented = Presented {
                committed: model_ref.committed(),
                chrome: &chrome_ref,
            };
            editor.present(presented);
            panel.present(presented);
            picker.present(presented);
            modal.present(&chrome_ref);
            onboarding.present(&chrome_ref);
            (
                chrome_ref.picker_query_owns_focus(),
                chrome_ref.focus().map(|f| f.surface),
            )
        };
        focus::reconcile_post_present_focus(
            PostPresentFocus {
                picker_owns_focus,
                picker_had_focus,
                modal_was_open,
                resync_retry_has_focus: resync.retry_has_focus(),
                focus_surface,
                agent_composer_focused: false,
                rail_request: None,
                picker: &picker,
                new_project_modal: &modal,
                onboarding: &onboarding,
                home_panel: Some(panel.as_ref()),
            },
            || {},
            || {
                if let Some(view) = editor.active_view() {
                    view.grab_focus();
                }
            },
        );
    };

    // 1. Present focused CUA Home and verify real GTK focus lands on the TextView composer.
    let home = cua_home(1);
    let next = stage_frame(
        &mut model.borrow_mut(),
        &chrome.borrow(),
        1,
        &frappe.roles,
        GuiEmptyState::Visible(home.clone()),
        GuiNewProjectModal::default(),
    );
    present_frame(next);

    window.present();
    settle(overlay.upcast_ref::<gtk::Widget>());
    flush_events();

    let composer_view = panel
        .home_composer_view()
        .expect("EmptyState panel exposes Home composer TextView");
    let composer_keys = find_key_controller(composer_view);
    assert!(
        composer_view.has_focus(),
        "focused CUA Home must give real GTK focus to composer_view"
    );
    assert!(panel.home_composer_owns_input());

    // Key-release forwarding guard must not forward releases to window-level `Ime` while Home owns input.
    {
        let ctx = WindowCaptureContext {
            halted: false,
            picker_owns_query_input: false,
            notice: &notice,
            resync: &resync,
            onboarding: &onboarding,
            new_project_modal: &modal,
            home_panel: Some(panel.as_ref()),
        };
        assert!(!keys::should_forward_key_release_to_ime(&ctx));
    }

    // 2. Active preedit on Home composer lets Return/Escape/Tab and conflicting chords proceed to GTK IM instead of submitting or blurring.
    sent.borrow_mut().clear();
    let key_a = keycode_for(&display, gdk::Key::a);
    let key_p = keycode_for(&display, gdk::Key::p);
    let key_n = keycode_for(&display, gdk::Key::n);
    let key_u = keycode_for(&display, gdk::Key::u);
    let key_v = keycode_for(&display, gdk::Key::v);

    assert!(
        !emit_key(&window_keys, gdk::Key::a, key_a, gdk::ModifierType::empty()),
        "plain typing must proceed to Home composer TextView"
    );
    assert!(
        !emit_key(
            &window_keys,
            gdk::Key::U,
            key_u,
            gdk::ModifierType::CONTROL_MASK | gdk::ModifierType::SHIFT_MASK,
        ),
        "Ctrl+Shift+U IM trigger must proceed to Home composer TextView"
    );
    assert!(
        !emit_key(
            &window_keys,
            gdk::Key::v,
            key_v,
            gdk::ModifierType::CONTROL_MASK
        ),
        "Ctrl+V must proceed to Home composer TextView"
    );
    assert_eq!(
        fallback_ime_hits.get(),
        0,
        "Home composer keys must not fall through to window-level editor Ime"
    );

    composer_view
        .buffer()
        .insert_interactive_at_cursor("Draft ", true);
    flush_events();
    sent.borrow_mut().clear();

    // Activate IM preedit on the TextView (as Ctrl+Shift+U followed by hex digits does).
    composer_view.emit_preedit_changed("u732b");
    assert!(panel.home_composer_composing());
    assert!(
        !emit_key(
            &window_keys,
            gdk::Key::Return,
            0,
            gdk::ModifierType::empty()
        ),
        "window Capture routing must let Return proceed while Home composer has active preedit"
    );
    assert!(
        !emit_key(
            &composer_keys,
            gdk::Key::Return,
            0,
            gdk::ModifierType::empty()
        ),
        "Home composer Capture controller must let Return commit preedit instead of submitting draft"
    );
    assert!(
        !emit_key(
            &composer_keys,
            gdk::Key::Escape,
            0,
            gdk::ModifierType::empty()
        ),
        "Home composer Capture controller must let Escape cancel preedit instead of blurring"
    );
    assert!(
        !emit_key(&composer_keys, gdk::Key::Tab, 0, gdk::ModifierType::empty()),
        "Home composer Capture controller must let Tab proceed during preedit"
    );
    assert!(
        !emit_key(
            &window_keys,
            gdk::Key::p,
            key_p,
            gdk::ModifierType::CONTROL_MASK
        ),
        "chords during active IM preedit must proceed to IM rather than interrupting composition"
    );
    assert!(
        sent.borrow().is_empty(),
        "no submit, blur, or editor chord may fire while Home composer preedit is active, got {:?}",
        *sent.borrow()
    );

    // End preedit and commit composed character; composing clears and Return now submits.
    composer_view.emit_preedit_changed("");
    assert!(!panel.home_composer_composing());
    composer_view.emit_insert_at_cursor("\u{732B}");
    flush_events();
    assert!(
        sent.borrow().iter().any(|m| matches!(
            m,
            Outbound::GuiAction(GuiAction::SurfaceActionPayload {
                surface_id,
                offer,
                action_id,
                row_id: 0,
                aux_id,
                payload,
            }) if *surface_id == SURFACE_EMPTY_STATE
                && *offer == SINGLETON_OFFER
                && action_id == b"composer_change"
                && *aux_id > 0
                && payload == "Draft \u{732B}".as_bytes()
        )),
        "IM commit in Home composer must emit sequenced composer_change"
    );

    sent.borrow_mut().clear();
    assert!(
        emit_key(
            &composer_keys,
            gdk::Key::Return,
            0,
            gdk::ModifierType::empty()
        ),
        "Return after preedit ends must submit Home composer"
    );
    assert_eq!(
        sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::SurfaceAction {
            surface_id: SURFACE_EMPTY_STATE,
            offer: SINGLETON_OFFER,
            action_id: b"composer_submit".to_vec(),
            row_id: 0,
        })]
    );

    // Verify composing cannot get stuck if Home blurs while preedit was active.
    composer_view.emit_preedit_changed("u732b");
    assert!(panel.home_composer_composing());
    let blurred_frame = stage_frame(
        &mut model.borrow_mut(),
        &chrome.borrow(),
        2,
        &frappe.roles,
        GuiEmptyState::Visible(cua_home(0)),
        GuiNewProjectModal::default(),
    );
    present_frame(blurred_frame);
    flush_events();
    assert!(
        !panel.home_composer_composing(),
        "blurring Home composer must clear composing flag"
    );
    let refocused_frame = stage_frame(
        &mut model.borrow_mut(),
        &chrome.borrow(),
        3,
        &frappe.roles,
        GuiEmptyState::Visible(home.clone()),
        GuiNewProjectModal::default(),
    );
    present_frame(refocused_frame);
    flush_events();
    assert!(composer_view.has_focus());
    assert!(!panel.home_composer_composing());

    // 3. Ctrl+P opens Find a File and Ctrl+Shift+N opens New Project from focused Home composer.
    sent.borrow_mut().clear();
    assert!(emit_key(
        &window_keys,
        gdk::Key::p,
        key_p,
        gdk::ModifierType::CONTROL_MASK
    ));
    assert!(sent.borrow().iter().any(|m| matches!(
        m,
        Outbound::KeyPress(KeyPress {
            codepoint: 'p',
            modifiers,
            ..
        }) if *modifiers == mods::CTRL
    )));

    sent.borrow_mut().clear();
    assert!(emit_key(
        &window_keys,
        gdk::Key::N,
        key_n,
        gdk::ModifierType::CONTROL_MASK | gdk::ModifierType::SHIFT_MASK,
    ));
    assert!(sent.borrow().iter().any(|m| matches!(
        m,
        Outbound::KeyPress(KeyPress {
            codepoint: 'n',
            modifiers,
            ..
        }) if *modifiers == (mods::CTRL | mods::SHIFT)
    )));

    // 4. Open New Project modal; verify real delegate focus, Home update focus stability, typing, paste, Return, and Escape.
    let open_modal = GuiNewProjectModal {
        visible: 1,
        can_submit: 0,
        title: b"New project".to_vec(),
        path_text: Vec::new(),
        submit_label: b"Create project".to_vec(),
        submit_key: "\u{21A9}".as_bytes().to_vec(),
        cancel_label: b"Cancel".to_vec(),
        cancel_key: b"esc".to_vec(),
        generation: 1,
        acknowledged_edit_seq: 0,
        ..GuiNewProjectModal::default()
    };
    let open_frame = stage_frame(
        &mut model.borrow_mut(),
        &chrome.borrow(),
        4,
        &frappe.roles,
        GuiEmptyState::Visible(home.clone()),
        open_modal.clone(),
    );
    present_frame(open_frame);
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
        "opening NewProjectModal must give real GTK focus to the Entry delegate"
    );
    assert!(modal.entry_has_focus());
    assert!(!panel.home_composer_owns_input());

    // An unrelated Home frame update while modal is open must not steal focus from the modal Entry delegate.
    let mut updated_home = home.clone();
    updated_home.model_label = b"Claude Opus 4".to_vec();
    let home_update_frame = stage_frame(
        &mut model.borrow_mut(),
        &chrome.borrow(),
        5,
        &frappe.roles,
        GuiEmptyState::Visible(updated_home),
        open_modal,
    );
    present_frame(home_update_frame);
    flush_events();
    assert!(
        delegate.has_focus() && modal.entry_has_focus(),
        "Home update behind open modal must keep GTK focus on NewProjectModal entry delegate"
    );

    // Production Capture controller lets typing and Ctrl+V proceed to the Entry delegate.
    let modal_keys = find_key_controller(&modal.widget());
    sent.borrow_mut().clear();
    assert!(!emit_key(
        &window_keys,
        gdk::Key::a,
        key_a,
        gdk::ModifierType::empty()
    ));
    assert!(!emit_key(
        &modal_keys,
        gdk::Key::a,
        key_a,
        gdk::ModifierType::empty()
    ));
    assert!(!emit_key(
        &window_keys,
        gdk::Key::v,
        key_v,
        gdk::ModifierType::CONTROL_MASK
    ));
    assert!(!emit_key(
        &modal_keys,
        gdk::Key::v,
        key_v,
        gdk::ModifierType::CONTROL_MASK
    ));
    assert!(sent.borrow().is_empty());

    delegate.emit_insert_at_cursor("~/code/");
    flush_events();
    assert!(sent.borrow().iter().any(|m| matches!(
        m,
        Outbound::GuiAction(GuiAction::SurfaceActionPayload {
            surface_id,
            offer,
            action_id,
            row_id: 0,
            aux_id,
            payload,
        }) if *surface_id == SURFACE_NEW_PROJECT_MODAL
            && *offer == SINGLETON_OFFER
            && action_id == b"change"
            && *aux_id == 1
            && payload == b"~/code/"
    )));

    sent.borrow_mut().clear();
    modal.entry().clipboard().set_text("pulse");
    delegate.emit_paste_clipboard();
    pump_until("Ctrl+V paste updates entry", || {
        modal.entry().text().as_str() == "~/code/pulse"
    });
    assert!(sent.borrow().iter().any(|m| matches!(
        m,
        Outbound::GuiAction(GuiAction::SurfaceActionPayload {
            surface_id,
            offer,
            action_id,
            row_id: 0,
            aux_id,
            payload,
        }) if *surface_id == SURFACE_NEW_PROJECT_MODAL
            && *offer == SINGLETON_OFFER
            && action_id == b"change"
            && *aux_id > 1
            && payload == b"~/code/pulse"
    )));

    sent.borrow_mut().clear();
    modal.entry().clipboard().set_text("-cli\n");
    assert!(emit_key(
        &window_keys,
        gdk::Key::V,
        key_v,
        gdk::ModifierType::CONTROL_MASK | gdk::ModifierType::SHIFT_MASK,
    ));
    pump_until("Ctrl+Shift+V paste appends to entry", || {
        modal.entry().text().as_str() == "~/code/pulse-cli"
    });
    assert!(sent.borrow().iter().any(|m| matches!(
        m,
        Outbound::GuiAction(GuiAction::SurfaceActionPayload {
            surface_id,
            offer,
            action_id,
            row_id: 0,
            aux_id,
            payload,
        }) if *surface_id == SURFACE_NEW_PROJECT_MODAL
            && *offer == SINGLETON_OFFER
            && action_id == b"change"
            && *aux_id > 1
            && payload == b"~/code/pulse-cli"
    )));

    // Preedit inside NewProjectModal lets Return and Escape proceed to IM; clearing preedit restores Return submit & Escape cancel.
    sent.borrow_mut().clear();
    delegate.emit_preedit_changed("e9");
    assert!(!emit_key(
        &window_keys,
        gdk::Key::Return,
        0,
        gdk::ModifierType::empty()
    ));
    assert!(!emit_key(
        &window_keys,
        gdk::Key::Escape,
        0,
        gdk::ModifierType::empty()
    ));
    assert!(sent.borrow().is_empty());
    delegate.emit_preedit_changed("");

    // Return before any BEAM frame echoes can_submit = 1 must still emit submit so the BEAM validates the latest path.
    sent.borrow_mut().clear();
    assert!(emit_key(
        &window_keys,
        gdk::Key::Return,
        0,
        gdk::ModifierType::empty()
    ));
    assert_eq!(
        sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::SurfaceAction {
            surface_id: SURFACE_NEW_PROJECT_MODAL,
            offer: SINGLETON_OFFER,
            action_id: b"submit".to_vec(),
            row_id: 0,
        })]
    );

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
        generation: 1,
        acknowledged_edit_seq: 0,
        ..GuiNewProjectModal::default()
    };
    let valid_frame = stage_frame(
        &mut model.borrow_mut(),
        &chrome.borrow(),
        6,
        &frappe.roles,
        GuiEmptyState::Visible(home.clone()),
        valid_modal,
    );
    present_frame(valid_frame);
    flush_events();
    assert!(modal.entry_has_focus());

    sent.borrow_mut().clear();
    assert!(emit_key(
        &window_keys,
        gdk::Key::Return,
        0,
        gdk::ModifierType::empty()
    ));
    assert_eq!(
        sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::SurfaceAction {
            surface_id: SURFACE_NEW_PROJECT_MODAL,
            offer: SINGLETON_OFFER,
            action_id: b"submit".to_vec(),
            row_id: 0,
        })]
    );

    sent.borrow_mut().clear();
    assert!(emit_key(
        &window_keys,
        gdk::Key::Escape,
        0,
        gdk::ModifierType::empty()
    ));
    assert_eq!(
        sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::SurfaceAction {
            surface_id: SURFACE_NEW_PROJECT_MODAL,
            offer: SINGLETON_OFFER,
            action_id: b"cancel".to_vec(),
            row_id: 0,
        })]
    );

    // 5. Production post-present focus reconciliation restores real GTK focus to the Home composer on modal close.
    let closed_frame = stage_frame(
        &mut model.borrow_mut(),
        &chrome.borrow(),
        7,
        &frappe.roles,
        GuiEmptyState::Visible(home.clone()),
        GuiNewProjectModal::default(),
    );
    present_frame(closed_frame);
    flush_events();
    assert!(!modal.owns_input());
    assert!(!modal.entry_has_focus());
    assert!(
        composer_view.has_focus() && panel.home_composer_owns_input(),
        "production reconcile_post_present_focus must restore real GTK focus to Home composer"
    );

    // 6. Delayed echo reconciliation on Home composer (#6132): generation + acknowledged_edit_seq via PickerQueryReconciler.
    let mut seed_home = home.clone();
    seed_home.composer_text = b"seed".to_vec();
    seed_home.composer_generation = 1;
    seed_home.composer_acknowledged_edit_seq = 0;
    sent.borrow_mut().clear();
    let seed_frame = stage_frame(
        &mut model.borrow_mut(),
        &chrome.borrow(),
        8,
        &frappe.roles,
        GuiEmptyState::Visible(seed_home),
        GuiNewProjectModal::default(),
    );
    present_frame(seed_frame);
    flush_events();
    let buf = composer_view.buffer();
    assert_eq!(
        buf.text(&buf.start_iter(), &buf.end_iter(), false).as_str(),
        "seed"
    );
    assert!(
        sent.borrow().is_empty(),
        "authoritative Home reset must not emit composer_change"
    );

    let mid = buf.iter_at_offset(2);
    buf.place_cursor(&mid);
    buf.insert_interactive_at_cursor("1", true);
    buf.insert_interactive_at_cursor("2", true);
    flush_events();
    assert_eq!(
        buf.text(&buf.start_iter(), &buf.end_iter(), false).as_str(),
        "se12ed"
    );
    assert_eq!(buf.cursor_position(), 4);

    let mut home_echo_1 = home.clone();
    home_echo_1.composer_text = b"se1ed".to_vec();
    home_echo_1.composer_generation = 1;
    home_echo_1.composer_acknowledged_edit_seq = 1;
    let home_echo_1_frame = stage_frame(
        &mut model.borrow_mut(),
        &chrome.borrow(),
        9,
        &frappe.roles,
        GuiEmptyState::Visible(home_echo_1),
        GuiNewProjectModal::default(),
    );
    present_frame(home_echo_1_frame);
    flush_events();
    assert_eq!(
        buf.text(&buf.start_iter(), &buf.end_iter(), false).as_str(),
        "se12ed",
        "stale Home echo must not drop newer local edit"
    );
    assert_eq!(
        buf.cursor_position(),
        4,
        "stale Home echo must not move the caret"
    );

    sent.borrow_mut().clear();
    buf.insert_interactive_at_cursor("3", true);
    flush_events();
    assert!(sent.borrow().iter().any(|m| matches!(
        m,
        Outbound::GuiAction(GuiAction::SurfaceActionPayload {
            surface_id,
            offer,
            action_id,
            row_id: 0,
            aux_id: 3,
            payload,
        }) if *surface_id == SURFACE_EMPTY_STATE
            && *offer == SINGLETON_OFFER
            && action_id == b"composer_change"
            && payload == b"se123ed"
    )));

    let mut home_echo_2 = home.clone();
    home_echo_2.composer_text = b"se12ed".to_vec();
    home_echo_2.composer_generation = 1;
    home_echo_2.composer_acknowledged_edit_seq = 2;
    let home_echo_2_frame = stage_frame(
        &mut model.borrow_mut(),
        &chrome.borrow(),
        10,
        &frappe.roles,
        GuiEmptyState::Visible(home_echo_2),
        GuiNewProjectModal::default(),
    );
    present_frame(home_echo_2_frame);
    flush_events();
    assert_eq!(
        buf.text(&buf.start_iter(), &buf.end_iter(), false).as_str(),
        "se123ed"
    );
    assert_eq!(buf.cursor_position(), 5);

    let mut home_echo_3 = home.clone();
    home_echo_3.composer_text = b"se123ed".to_vec();
    home_echo_3.composer_generation = 1;
    home_echo_3.composer_acknowledged_edit_seq = 3;
    let home_echo_3_frame = stage_frame(
        &mut model.borrow_mut(),
        &chrome.borrow(),
        11,
        &frappe.roles,
        GuiEmptyState::Visible(home_echo_3),
        GuiNewProjectModal::default(),
    );
    present_frame(home_echo_3_frame);
    flush_events();
    assert_eq!(
        buf.text(&buf.start_iter(), &buf.end_iter(), false).as_str(),
        "se123ed"
    );
    assert_eq!(buf.cursor_position(), 5);

    // Even after 70 edits (past the old 64-entry cap), a delayed echo for seq 3 is still discarded.
    for _ in 0..70 {
        buf.insert_interactive_at_cursor("z", true);
    }
    flush_events();
    let expected_home = format!("se123{}ed", "z".repeat(70));
    let mut home_very_stale = home.clone();
    home_very_stale.composer_text = b"se123ed".to_vec();
    home_very_stale.composer_generation = 1;
    home_very_stale.composer_acknowledged_edit_seq = 3;
    let home_very_stale_frame = stage_frame(
        &mut model.borrow_mut(),
        &chrome.borrow(),
        12,
        &frappe.roles,
        GuiEmptyState::Visible(home_very_stale),
        GuiNewProjectModal::default(),
    );
    present_frame(home_very_stale_frame);
    flush_events();
    assert_eq!(
        buf.text(&buf.start_iter(), &buf.end_iter(), false).as_str(),
        expected_home.as_str(),
        "delayed Home echo after >64 edits must still be discarded by acknowledged_edit_seq"
    );

    sent.borrow_mut().clear();
    let mut home_reset = home.clone();
    home_reset.composer_text = Vec::new();
    home_reset.composer_generation = 2;
    home_reset.composer_acknowledged_edit_seq = 0;
    let home_reset_frame = stage_frame(
        &mut model.borrow_mut(),
        &chrome.borrow(),
        13,
        &frappe.roles,
        GuiEmptyState::Visible(home_reset),
        GuiNewProjectModal::default(),
    );
    present_frame(home_reset_frame);
    flush_events();
    assert_eq!(
        buf.text(&buf.start_iter(), &buf.end_iter(), false).as_str(),
        ""
    );
    assert!(
        sent.borrow().is_empty(),
        "authoritative Home clear must not emit composer_change"
    );

    // Shift+Return newline mutates the local buffer so typing immediately after never loses the newline to a delayed echo.
    buf.insert_interactive_at_cursor("a", true);
    assert!(emit_key(
        &composer_keys,
        gdk::Key::Return,
        0,
        gdk::ModifierType::SHIFT_MASK,
    ));
    sent.borrow_mut().clear();
    buf.insert_interactive_at_cursor("b", true);
    flush_events();
    assert_eq!(
        buf.text(&buf.start_iter(), &buf.end_iter(), false).as_str(),
        "a\nb"
    );
    assert_eq!(buf.cursor_position(), 3);
    assert!(sent.borrow().iter().any(|m| matches!(
        m,
        Outbound::GuiAction(GuiAction::SurfaceActionPayload {
            surface_id,
            offer,
            action_id,
            row_id: 0,
            aux_id: 3,
            payload,
        }) if *surface_id == SURFACE_EMPTY_STATE
            && *offer == SINGLETON_OFFER
            && action_id == b"composer_change"
            && payload == b"a\nb"
    )));
    let mut home_nl_echo = home.clone();
    home_nl_echo.composer_text = b"a\n".to_vec();
    home_nl_echo.composer_generation = 2;
    home_nl_echo.composer_acknowledged_edit_seq = 2;
    let home_nl_echo_frame = stage_frame(
        &mut model.borrow_mut(),
        &chrome.borrow(),
        14,
        &frappe.roles,
        GuiEmptyState::Visible(home_nl_echo),
        GuiNewProjectModal::default(),
    );
    present_frame(home_nl_echo_frame);
    flush_events();
    assert_eq!(
        buf.text(&buf.start_iter(), &buf.end_iter(), false).as_str(),
        "a\nb"
    );
    assert_eq!(buf.cursor_position(), 3);

    // 7. Delayed echo reconciliation on New Project path entry (#6132): generation + acknowledged_edit_seq via PickerQueryReconciler.
    let reopen_modal = GuiNewProjectModal {
        visible: 1,
        can_submit: 1,
        title: b"New project".to_vec(),
        path_text: b"seed".to_vec(),
        resolved_path: b"seed".to_vec(),
        submit_label: b"Create project".to_vec(),
        submit_key: "\u{21A9}".as_bytes().to_vec(),
        cancel_label: b"Cancel".to_vec(),
        cancel_key: b"esc".to_vec(),
        generation: 10,
        acknowledged_edit_seq: 0,
        ..GuiNewProjectModal::default()
    };
    sent.borrow_mut().clear();
    let reopen_frame = stage_frame(
        &mut model.borrow_mut(),
        &chrome.borrow(),
        15,
        &frappe.roles,
        GuiEmptyState::Visible(home.clone()),
        reopen_modal.clone(),
    );
    present_frame(reopen_frame);
    flush_events();
    assert_eq!(modal.entry().text().as_str(), "seed");
    assert!(
        sent.borrow().is_empty(),
        "opening NewProjectModal with seed path must not emit change"
    );

    modal.entry().set_position(2);
    delegate.emit_insert_at_cursor("1");
    delegate.emit_insert_at_cursor("2");
    flush_events();
    assert_eq!(modal.entry().text().as_str(), "se12ed");
    assert_eq!(modal.entry().position(), 4);

    let modal_echo_1 = GuiNewProjectModal {
        path_text: b"se1ed".to_vec(),
        resolved_path: b"se1ed".to_vec(),
        generation: 10,
        acknowledged_edit_seq: 1,
        ..reopen_modal.clone()
    };
    let modal_echo_1_frame = stage_frame(
        &mut model.borrow_mut(),
        &chrome.borrow(),
        16,
        &frappe.roles,
        GuiEmptyState::Visible(home.clone()),
        modal_echo_1,
    );
    present_frame(modal_echo_1_frame);
    flush_events();
    assert_eq!(
        modal.entry().text().as_str(),
        "se12ed",
        "stale NewProjectModal echo must not drop newer local edit"
    );
    assert_eq!(
        modal.entry().position(),
        4,
        "stale NewProjectModal echo must not move the caret"
    );

    sent.borrow_mut().clear();
    delegate.emit_insert_at_cursor("3");
    flush_events();
    assert!(sent.borrow().iter().any(|m| matches!(
        m,
        Outbound::GuiAction(GuiAction::SurfaceActionPayload {
            surface_id,
            offer,
            action_id,
            row_id: 0,
            aux_id: 3,
            payload,
        }) if *surface_id == SURFACE_NEW_PROJECT_MODAL
            && *offer == SINGLETON_OFFER
            && action_id == b"change"
            && payload == b"se123ed"
    )));

    let modal_echo_2 = GuiNewProjectModal {
        path_text: b"se12ed".to_vec(),
        resolved_path: b"se12ed".to_vec(),
        generation: 10,
        acknowledged_edit_seq: 2,
        ..reopen_modal.clone()
    };
    let modal_echo_2_frame = stage_frame(
        &mut model.borrow_mut(),
        &chrome.borrow(),
        17,
        &frappe.roles,
        GuiEmptyState::Visible(home.clone()),
        modal_echo_2,
    );
    present_frame(modal_echo_2_frame);
    flush_events();
    assert_eq!(modal.entry().text().as_str(), "se123ed");
    assert_eq!(modal.entry().position(), 5);

    let modal_echo_3 = GuiNewProjectModal {
        path_text: b"se123ed".to_vec(),
        resolved_path: b"se123ed".to_vec(),
        generation: 10,
        acknowledged_edit_seq: 3,
        ..reopen_modal.clone()
    };
    let modal_echo_3_frame = stage_frame(
        &mut model.borrow_mut(),
        &chrome.borrow(),
        18,
        &frappe.roles,
        GuiEmptyState::Visible(home.clone()),
        modal_echo_3,
    );
    present_frame(modal_echo_3_frame);
    flush_events();
    assert_eq!(modal.entry().text().as_str(), "se123ed");
    assert_eq!(modal.entry().position(), 5);

    // Even after 70 edits (past the old 64-entry cap), a delayed echo for seq 3 is still discarded.
    for _ in 0..70 {
        delegate.emit_insert_at_cursor("z");
    }
    flush_events();
    let expected_modal = format!("se123{}ed", "z".repeat(70));
    let modal_very_stale = GuiNewProjectModal {
        path_text: b"se123ed".to_vec(),
        resolved_path: b"se123ed".to_vec(),
        generation: 10,
        acknowledged_edit_seq: 3,
        ..reopen_modal.clone()
    };
    let modal_very_stale_frame = stage_frame(
        &mut model.borrow_mut(),
        &chrome.borrow(),
        19,
        &frappe.roles,
        GuiEmptyState::Visible(home.clone()),
        modal_very_stale,
    );
    present_frame(modal_very_stale_frame);
    flush_events();
    assert_eq!(
        modal.entry().text().as_str(),
        expected_modal.as_str(),
        "delayed NewProjectModal echo after >64 edits must still be discarded by acknowledged_edit_seq"
    );

    sent.borrow_mut().clear();
    let modal_reset = GuiNewProjectModal {
        path_text: b"/srv/app".to_vec(),
        resolved_path: b"/srv/app".to_vec(),
        generation: 11,
        acknowledged_edit_seq: 0,
        ..reopen_modal.clone()
    };
    let modal_reset_frame = stage_frame(
        &mut model.borrow_mut(),
        &chrome.borrow(),
        20,
        &frappe.roles,
        GuiEmptyState::Visible(home.clone()),
        modal_reset,
    );
    present_frame(modal_reset_frame);
    flush_events();
    assert_eq!(modal.entry().text().as_str(), "/srv/app");
    assert!(
        sent.borrow().is_empty(),
        "authoritative NewProjectModal reset must not emit change"
    );

    // Racing local edit before submitting frame arrives must yield to the BEAM's locked submitted path (bumped generation).
    modal.entry().set_position(8);
    delegate.emit_insert_at_cursor("2");
    flush_events();
    assert_eq!(modal.entry().text().as_str(), "/srv/app2");

    let modal_submitting = GuiNewProjectModal {
        submitting: 1,
        can_submit: 0,
        path_text: b"/srv/app".to_vec(),
        resolved_path: b"/srv/app".to_vec(),
        generation: 12,
        acknowledged_edit_seq: 0,
        ..reopen_modal.clone()
    };
    let modal_submitting_frame = stage_frame(
        &mut model.borrow_mut(),
        &chrome.borrow(),
        21,
        &frappe.roles,
        GuiEmptyState::Visible(home.clone()),
        modal_submitting,
    );
    present_frame(modal_submitting_frame);
    flush_events();
    assert_eq!(modal.entry().text().as_str(), "/srv/app");

    // Fast submit failure that skips the submitting frame still adopts the BEAM's failed path via bumped generation.
    let modal_retry = GuiNewProjectModal {
        submitting: 0,
        can_submit: 1,
        path_text: b"/srv/fail".to_vec(),
        resolved_path: b"/srv/fail".to_vec(),
        generation: 13,
        acknowledged_edit_seq: 0,
        ..reopen_modal.clone()
    };
    let modal_retry_frame = stage_frame(
        &mut model.borrow_mut(),
        &chrome.borrow(),
        22,
        &frappe.roles,
        GuiEmptyState::Visible(home.clone()),
        modal_retry,
    );
    present_frame(modal_retry_frame);
    flush_events();
    assert!(modal.entry_has_focus());
    assert!(emit_key(
        &window_keys,
        gdk::Key::Return,
        0,
        gdk::ModifierType::empty()
    ));
    modal.entry().set_position(9);
    delegate.emit_insert_at_cursor("x");
    flush_events();
    assert_eq!(modal.entry().text().as_str(), "/srv/failx");

    let modal_fast_error = GuiNewProjectModal {
        submitting: 0,
        can_submit: 0,
        path_text: b"/srv/fail".to_vec(),
        resolved_path: Vec::new(),
        error: b"Could not create /srv/fail.".to_vec(),
        generation: 14,
        acknowledged_edit_seq: 0,
        ..reopen_modal.clone()
    };
    let modal_fast_error_frame = stage_frame(
        &mut model.borrow_mut(),
        &chrome.borrow(),
        23,
        &frappe.roles,
        GuiEmptyState::Visible(home.clone()),
        modal_fast_error.clone(),
    );
    present_frame(modal_fast_error_frame);
    flush_events();
    assert_eq!(
        modal.entry().text().as_str(),
        "/srv/fail",
        "fast submit failure without a submitting frame must adopt the failed BEAM path"
    );

    // Typing "/", pressing Return before validation arrives, and continuing to type "/srv/app"
    // ignores the delayed validation Error("/") (same generation, older acknowledged_edit_seq)
    // including its error banner and disabled Create button, while a real submit failure
    // (bumped generation) updates the entry, error banner, and Create button immediately.
    let valid_seed_modal = GuiNewProjectModal {
        submitting: 0,
        can_submit: 1,
        path_text: b"/srv/seed".to_vec(),
        resolved_path: b"/srv/seed".to_vec(),
        error: Vec::new(),
        generation: 15,
        acknowledged_edit_seq: 0,
        ..reopen_modal.clone()
    };
    let close_for_slash = stage_frame(
        &mut model.borrow_mut(),
        &chrome.borrow(),
        24,
        &frappe.roles,
        GuiEmptyState::Visible(home.clone()),
        GuiNewProjectModal::default(),
    );
    present_frame(close_for_slash);
    flush_events();
    let reopen_slash = stage_frame(
        &mut model.borrow_mut(),
        &chrome.borrow(),
        25,
        &frappe.roles,
        GuiEmptyState::Visible(home.clone()),
        valid_seed_modal,
    );
    present_frame(reopen_slash);
    flush_events();
    assert!(modal.entry_has_focus());

    let submit_btn = find_widget_with_class(&modal.widget(), "minga-new-project-primary")
        .expect("NewProjectModal exposes primary submit button")
        .downcast::<gtk::Button>()
        .expect("primary submit widget is gtk::Button");
    assert!(
        submit_btn.is_sensitive(),
        "valid seed frame must enable Create button"
    );

    sent.borrow_mut().clear();
    modal.entry().set_text("/");
    modal.entry().set_position(1);
    flush_events();
    let slash_seq = sent
        .borrow()
        .iter()
        .rev()
        .find_map(|m| match m {
            Outbound::GuiAction(GuiAction::SurfaceActionPayload {
                surface_id,
                offer,
                action_id,
                row_id: 0,
                aux_id,
                payload,
            }) if *surface_id == SURFACE_NEW_PROJECT_MODAL
                && *offer == SINGLETON_OFFER
                && action_id == b"change"
                && payload == b"/" =>
            {
                Some(*aux_id as u32)
            }
            _ => None,
        })
        .expect("setting entry to \"/\" emits sequenced change");
    assert!(emit_key(
        &window_keys,
        gdk::Key::Return,
        0,
        gdk::ModifierType::empty()
    ));
    delegate.emit_insert_at_cursor("srv/app");
    flush_events();
    assert_eq!(modal.entry().text().as_str(), "/srv/app");

    let delayed_slash_validation = GuiNewProjectModal {
        submitting: 0,
        can_submit: 0,
        path_text: b"/".to_vec(),
        resolved_path: Vec::new(),
        error: b"Pick a dedicated subfolder instead of /.".to_vec(),
        generation: 15,
        acknowledged_edit_seq: slash_seq,
        ..reopen_modal.clone()
    };
    let delayed_slash_frame = stage_frame(
        &mut model.borrow_mut(),
        &chrome.borrow(),
        26,
        &frappe.roles,
        GuiEmptyState::Visible(home.clone()),
        delayed_slash_validation,
    );
    present_frame(delayed_slash_frame);
    flush_events();
    assert_eq!(
        modal.entry().text().as_str(),
        "/srv/app",
        "delayed validation Error(\"/\") after pressing Return and continuing to type must not clobber /srv/app"
    );
    assert!(
        find_widget_with_class(&modal.widget(), "minga-new-project-error").is_none(),
        "stale validation Error(\"/\") must not apply error CSS class to the dialog card"
    );
    assert!(
        find_widget_with_class(&modal.widget(), "minga-new-project-banner-error").is_none(),
        "stale validation Error(\"/\") must not render the error banner over newer draft"
    );
    assert!(
        submit_btn.is_sensitive(),
        "stale validation Error(\"/\") must not disable the Create button for the newer draft"
    );

    assert!(emit_key(
        &window_keys,
        gdk::Key::Return,
        0,
        gdk::ModifierType::empty()
    ));
    modal.entry().set_position(8);
    delegate.emit_insert_at_cursor("x");
    flush_events();
    assert_eq!(modal.entry().text().as_str(), "/srv/appx");

    let real_submit_error = GuiNewProjectModal {
        submitting: 0,
        can_submit: 0,
        path_text: b"/srv/app".to_vec(),
        resolved_path: Vec::new(),
        error: b"Could not create /srv/app.".to_vec(),
        generation: 16,
        acknowledged_edit_seq: 0,
        ..reopen_modal
    };
    let real_submit_error_frame = stage_frame(
        &mut model.borrow_mut(),
        &chrome.borrow(),
        27,
        &frappe.roles,
        GuiEmptyState::Visible(home),
        real_submit_error,
    );
    present_frame(real_submit_error_frame);
    flush_events();
    assert_eq!(
        modal.entry().text().as_str(),
        "/srv/app",
        "submit failure with bumped generation must adopt the failed BEAM path"
    );
    assert!(
        find_widget_with_class(&modal.widget(), "minga-new-project-error").is_some(),
        "submit failure with bumped generation must apply error CSS class to the dialog card"
    );
    assert!(
        find_widget_with_class(&modal.widget(), "minga-new-project-banner-error").is_some(),
        "submit failure with bumped generation must render the error banner"
    );
    assert!(
        !submit_btn.is_sensitive(),
        "submit failure with bumped generation must disable the Create button"
    );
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
