//! Headless Xvfb GTK4 widget tests for `OnboardingSurface` (#6097).
//!
//! Covers Step 1 CUA with zero macOS command glyphs, synchronous outbound action dispatch (no RefCell panic), Step 2 `Custom font…` `not_found` fallback note, `minga-onboarding-ligatures-off` / `-on` CSS classes on `retry.ex` and the ligature specimen strip, inline `save_error` banner, omitted `font_zoom_hint` when empty on Linux, editable font-size stepper `−`/`+` sensitivity at `6` and `72`, stale BEAM echo protection while `custom_font_entry` holds focus, `< 840 px` stacked collapse, and light/dark theme class switching.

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
use minga_gtk::style::{RoleColors, Stylesheet, bundled_themes};
use minga_gtk::surface::onboarding::OnboardingSurface;
use minga_model::Model;
use minga_model::connection::{Delivery, Frame as Transaction};
use minga_model::design_tokens::ColorRole;
use minga_reference::build::theme_slots;
use minga_reference::frame::{Frame as ReferenceFrame, FrameEnd as ReferenceEnd};
use minga_wire::Command;
use minga_wire::generated::enums::{
    OnboardingAiCliStatus, OnboardingApplyOutcome, OnboardingApprovalMode,
    OnboardingCustomFontStatus, OnboardingEditingModel, OnboardingExtensionSource,
    OnboardingFinishPhase, OnboardingFinishTaskStatus, OnboardingGatewayVerifyStatus,
    OnboardingMcpHarnessResult, OnboardingMcpMode, OnboardingOauthStatus, OnboardingTone,
    OnboardingTwistKind,
};
use minga_wire::generated::messages::{
    GuiOnboarding, OnboardingAiPlugin, OnboardingAiSection, OnboardingApiKeyProvider,
    OnboardingAppearanceSection, OnboardingAppleIntelligence, OnboardingConfigPreviewLine,
    OnboardingEditingModelOption, OnboardingExtensionOption, OnboardingExtrasSection,
    OnboardingFinishResult, OnboardingFinishTask, OnboardingFontOption, OnboardingGateway,
    OnboardingGatewayModel, OnboardingHeader, OnboardingIntegrationsSection, OnboardingKeyHint,
    OnboardingKeysSection, OnboardingMcpHarness, OnboardingNav, OnboardingOauthState,
    OnboardingPaletteItem, OnboardingPreviewRow, OnboardingRemoteHost, OnboardingSavedApiKey,
    OnboardingStep, OnboardingThemeOption, OnboardingToken,
};
use minga_wire::hand::gui_theme::{GuiTheme, ThemeSlot};
use minga_wire::outbound::{
    GuiAction, OnboardingGatewayUpdate, Outbound, SINGLETON_OFFER, SURFACE_ONBOARDING,
    encode_outbound,
};

const CHILD: &str = "MINGA_ONBOARDING_TEST_CHILD";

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
        .env("GTK_A11Y", "test")
        .env_remove("WAYLAND_DISPLAY");
    let output = cmd.output().expect("the child runs");
    print!("{}", String::from_utf8_lossy(&output.stdout));
    assert!(
        output.status.success(),
        "onboarding widget test failed:\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
    println!("test onboarding ... ok");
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

fn stage_chrome(
    model: &mut Model,
    chrome: &Chrome,
    seq: &mut u32,
    roles: &RoleColors,
    onboarding: GuiOnboarding,
) -> Chrome {
    *seq += 1;
    let current = *seq;
    let rf = ReferenceFrame::committed(
        1,
        current,
        current.saturating_sub(1),
        vec![theme_cmd(roles), Command::GuiOnboarding(onboarding)],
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

fn collect_widgets(root: &gtk::Widget, out: &mut Vec<gtk::Widget>) {
    out.push(root.clone());
    let mut child = root.first_child();
    while let Some(widget) = child {
        collect_widgets(&widget, out);
        child = widget.next_sibling();
    }
}

fn all_widgets(root: &gtk::Widget) -> Vec<gtk::Widget> {
    let mut out = Vec::new();
    collect_widgets(root, &mut out);
    out
}

fn visible_labels(root: &gtk::Widget) -> Vec<gtk::Label> {
    all_widgets(root)
        .into_iter()
        .filter_map(|w| w.downcast::<gtk::Label>().ok())
        .filter(|l| l.is_visible())
        .collect()
}

fn find_button_by_label(root: &gtk::Widget, needle: &str) -> gtk::Button {
    all_widgets(root)
        .into_iter()
        .filter_map(|w| w.downcast::<gtk::Button>().ok())
        .find(|btn| btn.label().is_some_and(|l| l.as_str() == needle))
        .unwrap_or_else(|| panic!("missing button with label `{needle}`"))
}

fn find_entry_by_class(root: &gtk::Widget, class: &str) -> gtk::Entry {
    all_widgets(root)
        .into_iter()
        .filter_map(|w| w.downcast::<gtk::Entry>().ok())
        .find(|e| e.has_css_class(class))
        .unwrap_or_else(|| panic!("missing entry with class `{class}`"))
}

fn find_password_entry_by_placeholder(root: &gtk::Widget, needle: &str) -> gtk::PasswordEntry {
    all_widgets(root)
        .into_iter()
        .filter_map(|w| w.downcast::<gtk::PasswordEntry>().ok())
        .find(|e| {
            e.placeholder_text()
                .is_some_and(|p| p.as_str().contains(needle))
        })
        .unwrap_or_else(|| panic!("missing PasswordEntry with placeholder containing `{needle}`"))
}

fn find_entry_by_placeholder(root: &gtk::Widget, needle: &str) -> gtk::Entry {
    all_widgets(root)
        .into_iter()
        .filter_map(|w| w.downcast::<gtk::Entry>().ok())
        .find(|e| {
            e.placeholder_text()
                .is_some_and(|p| p.as_str().contains(needle))
        })
        .unwrap_or_else(|| panic!("missing Entry with placeholder containing `{needle}`"))
}

#[allow(clippy::field_reassign_with_default)]
fn build_step3_payload(ai: OnboardingAiSection, finish: OnboardingFinishResult) -> GuiOnboarding {
    let mut payload = GuiOnboarding::default();
    payload.visible = 1;
    payload.step_index = 2;
    payload.steps = vec![
        OnboardingStep {
            id: b"keys".to_vec(),
            label: b"Keys".to_vec(),
            subtitle: b"Vim".to_vec(),
            completed: 1,
        },
        OnboardingStep {
            id: b"appearance".to_vec(),
            label: b"Appearance".to_vec(),
            subtitle: b"Frappe".to_vec(),
            completed: 1,
        },
        OnboardingStep {
            id: b"ai".to_vec(),
            label: b"AI and models".to_vec(),
            subtitle: b"Optional".to_vec(),
            completed: 0,
        },
    ];
    payload.header = OnboardingHeader {
        header_subtitle: b"Set up once, edit anytime in ~/.config/minga/config.exs.".to_vec(),
        config_path_display: b"~/.config/minga/config.exs".to_vec(),
        save_error: Vec::new(),
        status_label: b"3 of 3".to_vec(),
    };
    payload.appearance = sample_appearance(13, 1, 0, b"", OnboardingCustomFontStatus::Empty, b"");
    payload.config_preview_lines = vec![
        OnboardingConfigPreviewLine {
            line_number: 1,
            is_active_step: 0,
            twist_kind: OnboardingTwistKind::None,
            tokens: vec![OnboardingToken {
                text: b"use Minga.Config".to_vec(),
                tone: OnboardingTone::SyntaxKeyword,
            }],
        },
        OnboardingConfigPreviewLine {
            line_number: 2,
            is_active_step: 1,
            twist_kind: OnboardingTwistKind::Head,
            tokens: vec![OnboardingToken {
                text: b"extension :claude_bridge, hex: \"minga_claude_bridge\"".to_vec(),
                tone: OnboardingTone::SyntaxString,
            }],
        },
        OnboardingConfigPreviewLine {
            line_number: 3,
            is_active_step: 1,
            twist_kind: OnboardingTwistKind::Last,
            tokens: vec![OnboardingToken {
                text: b"model_gateway :work, base_url: \"https://llm.example/v1\"".to_vec(),
                tone: OnboardingTone::SyntaxFunction,
            }],
        },
    ];
    payload.nav = OnboardingNav {
        can_back: 1,
        can_next: 1,
        next_label: b"Finish".to_vec(),
        next_key: "\u{21a9}".as_bytes().to_vec(),
        back_label: b"Back".to_vec(),
        back_key: "\u{232b}".as_bytes().to_vec(),
        skip_label: b"Skip with defaults".to_vec(),
        skip_key: b"esc".to_vec(),
        footer_move_key: b"j/k".to_vec(),
        footer_move_label: b"move".to_vec(),
        footer_next_key: "\u{21a9}".as_bytes().to_vec(),
        footer_next_label: b"finish".to_vec(),
    };
    payload.ai = ai;
    payload.finish = finish;
    payload
}

fn sample_ai_section() -> OnboardingAiSection {
    OnboardingAiSection {
        plugins: vec![
            OnboardingAiPlugin {
                id: b"claude_bridge".to_vec(),
                name: b"Claude Code".to_vec(),
                description: b"Use your Claude subscription".to_vec(),
                cli_name: b"claude".to_vec(),
                cli_status: OnboardingAiCliStatus::Detected,
                cli_status_text: b"claude detected".to_vec(),
                install_guidance: Vec::new(),
                selected: 1,
                restart_hint: b"Saved for next launch".to_vec(),
            },
            OnboardingAiPlugin {
                id: b"minga_antigravity".to_vec(),
                name: b"Antigravity".to_vec(),
                description: b"Use your Antigravity account".to_vec(),
                cli_name: b"agy".to_vec(),
                cli_status: OnboardingAiCliStatus::Missing,
                cli_status_text: b"agy not found".to_vec(),
                install_guidance: b"Install agy and sign in once".to_vec(),
                selected: 0,
                restart_hint: Vec::new(),
            },
        ],
        apple_intelligence: OnboardingAppleIntelligence {
            visible: 0,
            ..Default::default()
        },
        oauth: OnboardingOauthState {
            status: OnboardingOauthStatus::Waiting,
            error: Vec::new(),
            status_label: b"Waiting for browser sign-in\xe2\x80\xa6".to_vec(),
            action_label: b"Cancel".to_vec(),
        },
        api_key_providers: vec![
            OnboardingApiKeyProvider {
                id: b"anthropic".to_vec(),
                label: b"Anthropic".to_vec(),
                placeholder: b"Anthropic API key".to_vec(),
            },
            OnboardingApiKeyProvider {
                id: b"openai".to_vec(),
                label: b"OpenAI".to_vec(),
                placeholder: b"OpenAI API key".to_vec(),
            },
        ],
        saved_api_keys: vec![OnboardingSavedApiKey {
            provider_id: b"anthropic".to_vec(),
            provider_label: b"Anthropic".to_vec(),
            masked_value: b"sk-a\xe2\x80\xa2\xe2\x80\xa2\xe2\x80\xa2\xe2\x80\xa24f2a".to_vec(),
        }],
        gateway: OnboardingGateway {
            expanded: 0,
            has_existing: 1,
            existing_guidance: b"Edit or remove existing gateways in config.exs. Rotate tokens or reconnect in /model.".to_vec(),
            name: Vec::new(),
            base_url: Vec::new(),
            has_token: 0,
            verify_status: OnboardingGatewayVerifyStatus::Idle,
            verify_error: Vec::new(),
            validation_error: Vec::new(),
            discovered_models: Vec::new(),
            manual_models: Vec::new(),
            can_verify: 0,
            has_draft: 0,
        },
        credentials_note: b"Saved API keys and completed OAuth sign-ins survive Cancel.".to_vec(),
        config_preview_footnote: b"API keys and gateway tokens live in credentials.json. OAuth lives in oauth.json. Immediate saves survive Cancel.".to_vec(),
    }
}

fn find_dropdown(root: &gtk::Widget) -> gtk::DropDown {
    all_widgets(root)
        .into_iter()
        .filter_map(|w| w.downcast::<gtk::DropDown>().ok())
        .next()
        .expect("missing font DropDown")
}

fn find_buttons_by_class(root: &gtk::Widget, class: &str) -> Vec<gtk::Button> {
    all_widgets(root)
        .into_iter()
        .filter_map(|w| w.downcast::<gtk::Button>().ok())
        .filter(|b| b.has_css_class(class))
        .collect()
}

fn widget_tree_visible(widget: &gtk::Widget) -> bool {
    let mut cur = Some(widget.clone());
    while let Some(w) = cur {
        if !w.is_visible() {
            return false;
        }
        cur = w.parent();
    }
    true
}

fn find_visible_button_by_class_and_text(
    root: &gtk::Widget,
    class: &str,
    needle: &str,
) -> gtk::Button {
    find_buttons_by_class(root, class)
        .into_iter()
        .find(|btn| widget_tree_visible(btn.upcast_ref()) && button_has_text(btn, needle))
        .unwrap_or_else(|| panic!("missing visible button `.{class}` with text `{needle}`"))
}

fn button_has_text(btn: &gtk::Button, needle: &str) -> bool {
    all_widgets(btn.upcast_ref())
        .into_iter()
        .filter_map(|w| w.downcast::<gtk::Label>().ok())
        .any(|l| l.text().as_str() == needle)
}

fn find_box_by_role(root: &gtk::Widget, role: gtk::AccessibleRole) -> gtk::Box {
    all_widgets(root)
        .into_iter()
        .filter_map(|w| w.downcast::<gtk::Box>().ok())
        .find(|b| b.accessible_role() == role)
        .unwrap_or_else(|| panic!("missing gtk::Box with accessible role {role:?}"))
}

fn window_focus_inside(window: &gtk::Window, target: &impl IsA<gtk::Widget>) -> bool {
    RootExt::focus(window).is_some_and(|w| {
        let target_w: &gtk::Widget = target.upcast_ref();
        w == *target_w || w.is_ancestor(target)
    })
}

fn wait_until(label: &str, mut predicate: impl FnMut() -> bool) {
    let context = glib::MainContext::default();
    let deadline = Instant::now() + Duration::from_secs(2);
    let wake = glib::timeout_add_local(Duration::from_millis(10), || glib::ControlFlow::Continue);
    while !predicate() {
        assert!(Instant::now() < deadline, "timed out waiting for {label}");
        context.iteration(true);
    }
    wake.remove();
    while context.iteration(false) {}
}

fn wait_for_action(sent_actions: &Rc<RefCell<Vec<GuiAction>>>, expected: &GuiAction) {
    wait_until("outbound GuiAction", || {
        sent_actions.borrow().contains(expected)
    });
}

fn click_checked_button(
    button: &gtk::Button,
    packets: &RefCell<Option<Vec<Vec<u8>>>>,
    expected: &[u8],
) {
    assert!(button.is_mapped() && button.is_sensitive());
    packets.replace(Some(Vec::new()));
    button.emit_clicked();
    flush_events();
    assert_eq!(
        packets.take().expect("captured click packets"),
        [expected],
        "the clicked onboarding control must send one checked packet"
    );
}

fn surface_action(action_id: &[u8], row_id: u64) -> GuiAction {
    GuiAction::SurfaceAction {
        surface_id: SURFACE_ONBOARDING,
        offer: SINGLETON_OFFER,
        action_id: action_id.to_vec(),
        row_id,
    }
}

fn surface_payload(action_id: &[u8], aux_id: u64, payload: &[u8]) -> GuiAction {
    GuiAction::SurfaceActionPayload {
        surface_id: SURFACE_ONBOARDING,
        offer: SINGLETON_OFFER,
        action_id: action_id.to_vec(),
        row_id: 0,
        aux_id,
        payload: payload.to_vec(),
    }
}

fn font_selection_seqs(
    sent_actions: &Rc<RefCell<Vec<GuiAction>>>,
    expected_family: &[u8],
) -> Vec<u32> {
    sent_actions
        .borrow()
        .iter()
        .filter_map(|action| match action {
            GuiAction::SurfaceActionPayload {
                surface_id,
                offer,
                action_id,
                row_id,
                aux_id,
                payload,
            } if *surface_id == SURFACE_ONBOARDING
                && *offer == SINGLETON_OFFER
                && action_id == b"set_font_family"
                && *row_id == 0
                && payload == expected_family =>
            {
                assert!(
                    *aux_id > 0,
                    "set_font_family must carry a positive aux_id sequence"
                );
                Some(*aux_id as u32)
            }
            _ => None,
        })
        .collect()
}

fn last_font_selection_seq(
    sent_actions: &Rc<RefCell<Vec<GuiAction>>>,
    expected_family: &[u8],
) -> u32 {
    *font_selection_seqs(sent_actions, expected_family)
        .last()
        .unwrap_or_else(|| {
            panic!(
                "missing set_font_family action for {:?} in {:?}",
                String::from_utf8_lossy(expected_family),
                sent_actions.borrow()
            )
        })
}

fn activate_dropdown_row(dropdown: &gtk::DropDown, row_idx: u32) {
    let popover = all_widgets(dropdown.upcast_ref())
        .into_iter()
        .filter_map(|w| w.downcast::<gtk::Popover>().ok())
        .next()
        .expect("DropDown owns a Popover");
    dropdown.emit_activate();
    wait_until("DropDown popover to open", || popover.is_visible());

    let list_view = all_widgets(popover.upcast_ref())
        .into_iter()
        .filter_map(|w| w.downcast::<gtk::ListView>().ok())
        .next()
        .expect("DropDown Popover contains a ListView");
    let selection = list_view
        .model()
        .expect("ListView has selection model")
        .downcast::<gtk::SingleSelection>()
        .expect("DropDown ListView model is SingleSelection");
    selection.set_selected(row_idx);
    list_view.emit_by_name::<()>("activate", &[&row_idx]);
    wait_until("DropDown popover to close", || !popover.is_visible());
}

fn dropdown_labels(dropdown: &gtk::DropDown) -> Vec<String> {
    let list = dropdown
        .model()
        .expect("dropdown has model")
        .downcast::<gtk::StringList>()
        .expect("dropdown model is StringList");
    let mut labels = Vec::new();
    let mut idx = 0u32;
    while let Some(item) = list.string(idx) {
        labels.push(item.to_string());
        idx += 1;
    }
    labels
}

fn selected_dropdown_label(dropdown: &gtk::DropDown) -> String {
    dropdown
        .selected_item()
        .expect("dropdown has selected item")
        .downcast::<gtk::StringObject>()
        .expect("selected item is StringObject")
        .string()
        .to_string()
}

fn base_steps(keys_completed: u8) -> Vec<OnboardingStep> {
    vec![
        OnboardingStep {
            id: b"keys".to_vec(),
            label: b"Keys".to_vec(),
            subtitle: b"CUA".to_vec(),
            completed: keys_completed,
        },
        OnboardingStep {
            id: b"appearance".to_vec(),
            label: b"Appearance".to_vec(),
            subtitle: b"Frappe".to_vec(),
            completed: 0,
        },
    ]
}

fn sample_cua_keys() -> OnboardingKeysSection {
    OnboardingKeysSection {
        editing_model: OnboardingEditingModel::Cua,
        options: vec![
            OnboardingEditingModelOption {
                id: OnboardingEditingModel::Vim,
                title: b"Vim and Doom leader".to_vec(),
                badge: b"Recommended".to_vec(),
                description: b"Modal editing with SPC leader.".to_vec(),
                selected: 0,
                hints: vec![OnboardingKeyHint {
                    key: b"SPC".to_vec(),
                    label: b"leader".to_vec(),
                    tone: OnboardingTone::None,
                }],
            },
            OnboardingEditingModelOption {
                id: OnboardingEditingModel::Cua,
                title: b"CUA (standard desktop)".to_vec(),
                badge: b"No modes".to_vec(),
                description: b"Native Linux shortcuts.".to_vec(),
                selected: 1,
                hints: vec![
                    OnboardingKeyHint {
                        key: "\u{2303}P".as_bytes().to_vec(),
                        label: b"files".to_vec(),
                        tone: OnboardingTone::Accent,
                    },
                    OnboardingKeyHint {
                        key: "\u{2303}\u{21e7}P".as_bytes().to_vec(),
                        label: b"palette".to_vec(),
                        tone: OnboardingTone::Accent,
                    },
                ],
            },
        ],
        preview_title: b"Live workflow preview".to_vec(),
        preview_badge: b"CUA".to_vec(),
        preview_rows: vec![OnboardingPreviewRow {
            description: b"Find a file".to_vec(),
            key: "\u{2303}P".as_bytes().to_vec(),
        }],
        palette_title: b"Command palette".to_vec(),
        palette_crumb: b"Agent actions".to_vec(),
        palette_items: vec![OnboardingPaletteItem {
            label: b"New project".to_vec(),
            key: "\u{2303}\u{21e7}N".as_bytes().to_vec(),
            muted: 0,
        }],
    }
}

fn sample_appearance(
    font_size: u8,
    ligatures: u8,
    custom_selected: u8,
    custom_text: &[u8],
    custom_status: OnboardingCustomFontStatus,
    status_text: &[u8],
) -> OnboardingAppearanceSection {
    OnboardingAppearanceSection {
        theme: b"catppuccin_frappe".to_vec(),
        theme_options: vec![
            OnboardingThemeOption {
                id: b"catppuccin_frappe".to_vec(),
                label: b"Catppuccin Frappe".to_vec(),
                description: b"Default dark".to_vec(),
                selected: 1,
            },
            OnboardingThemeOption {
                id: b"catppuccin_latte".to_vec(),
                label: b"Catppuccin Latte".to_vec(),
                description: b"Light daylight".to_vec(),
                selected: 0,
            },
            OnboardingThemeOption {
                id: b"astrodark".to_vec(),
                label: b"AstroDark".to_vec(),
                description: b"Deep charcoal".to_vec(),
                selected: 0,
            },
        ],
        font_family: b"JetBrains Mono".to_vec(),
        font_options: vec![OnboardingFontOption {
            name: b"JetBrains Mono".to_vec(),
            bundled: 1,
            installed: 0,
            selected: if custom_selected == 0 { 1 } else { 0 },
        }],
        custom_font_selected: custom_selected,
        custom_font_text: custom_text.to_vec(),
        custom_font_focused: 0,
        custom_font_status: custom_status,
        custom_font_status_text: status_text.to_vec(),
        font_size,
        font_ligatures: ligatures,
        font_zoom_hint: Vec::new(),
        ligature_sample: b"|> -> != <= >= =>".to_vec(),
        sample_lines: vec![OnboardingConfigPreviewLine {
            line_number: 42,
            is_active_step: 1,
            twist_kind: OnboardingTwistKind::Single,
            tokens: vec![OnboardingToken {
                text: b"headers |> retry_after_ms()".to_vec(),
                tone: OnboardingTone::SyntaxOperator,
            }],
        }],
    }
}

// Assign fields onto `Default::default()` so additive `GuiOnboarding` schema PRs compile without updating this fixture.
#[allow(clippy::field_reassign_with_default)]
fn build_payload(
    step_index: u8,
    save_error: &[u8],
    appearance: OnboardingAppearanceSection,
) -> GuiOnboarding {
    let mut payload = GuiOnboarding::default();
    payload.visible = 1;
    payload.step_index = step_index;
    payload.steps = base_steps(if step_index > 0 { 1 } else { 0 });
    payload.header = OnboardingHeader {
        header_subtitle: b"Set up once, edit anytime in ~/.config/minga/config.exs.".to_vec(),
        config_path_display: b"~/.config/minga/config.exs".to_vec(),
        save_error: save_error.to_vec(),
        status_label: if step_index == 0 {
            b"1 of 2".to_vec()
        } else {
            b"2 of 2".to_vec()
        },
    };
    payload.keys = sample_cua_keys();
    payload.appearance = appearance;
    payload.config_preview_lines = vec![OnboardingConfigPreviewLine {
        line_number: 1,
        is_active_step: 1,
        twist_kind: OnboardingTwistKind::None,
        tokens: vec![OnboardingToken {
            text: b"use Minga.Config".to_vec(),
            tone: OnboardingTone::SyntaxKeyword,
        }],
    }];
    payload.nav = OnboardingNav {
        can_back: if step_index > 0 { 1 } else { 0 },
        can_next: 1,
        next_label: if step_index == 0 {
            b"Next: Appearance".to_vec()
        } else {
            b"Finish".to_vec()
        },
        next_key: "\u{21a9}".as_bytes().to_vec(),
        back_label: b"Back".to_vec(),
        back_key: "\u{232b}".as_bytes().to_vec(),
        skip_label: b"Skip with defaults".to_vec(),
        skip_key: b"esc".to_vec(),
        footer_move_key: b"\xe2\x86\x91\xe2\x86\x93".to_vec(),
        footer_move_label: b"move".to_vec(),
        footer_next_key: "\u{21a9}".as_bytes().to_vec(),
        footer_next_label: if step_index == 0 {
            b"next".to_vec()
        } else {
            b"finish".to_vec()
        },
    };
    payload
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
    let latte = themes
        .iter()
        .find(|t| t.id == "catppuccin_latte")
        .expect("catppuccin_latte");
    let astro = themes
        .iter()
        .find(|t| t.id == "astrodark")
        .expect("astrodark");

    let display = gdk::Display::default().expect("default display");
    let _sheet = Stylesheet::install(&display, &frappe.roles);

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

    let surface = OnboardingSurface::new(sink);
    let root = surface.widget();
    let window = gtk::Window::builder()
        .default_width(1160)
        .default_height(820)
        .child(&root)
        .build();
    window.present();

    let mut model = Model::new();
    let chrome = Chrome::default();
    let mut frame_seq = 0u32;

    // 1. Step 1 CUA with zero command glyphs + synchronous route_key_press check.
    let step1 = build_payload(
        0,
        b"",
        sample_appearance(14, 1, 0, b"", OnboardingCustomFontStatus::Empty, b""),
    );
    let chrome = stage_chrome(&mut model, &chrome, &mut frame_seq, &frappe.roles, step1);
    surface.present(&chrome);
    settle(&window);

    assert!(surface.owns_input());
    assert!(!root.has_css_class("minga-light-theme"));
    let labels = visible_labels(&root);
    assert!(
        labels
            .iter()
            .all(|l| !l.label().as_str().contains('\u{2318}')),
        "Linux Step 1 CUA must render zero command glyphs"
    );
    assert!(
        labels
            .iter()
            .any(|l| l.label().as_str().contains('\u{2303}')),
        "Linux Step 1 CUA must render Ctrl glyph chords"
    );
    // Synchronous sink dispatch inside route_key_press must not panic on RefCell borrow.
    sent_actions.borrow_mut().clear();
    let prop = surface.route_key_press(gdk::Key::j, gdk::ModifierType::empty());
    assert_eq!(prop, Some(glib::Propagation::Stop));
    assert!(
        sent_actions.borrow().contains(&GuiAction::SurfaceAction {
            surface_id: SURFACE_ONBOARDING,
            offer: SINGLETON_OFFER,
            action_id: b"set_editing_model".to_vec(),
            row_id: 0,
        }),
        "pressing j in CUA Step 1 emits Vim editing model"
    );

    // 2. Step 2: Custom font not_found fallback, ligatures-off CSS, inline save_error, omitted zoom hint, stepper bounds.
    let err_msg = b"Could not write ~/.config/minga/config.exs: permission denied";
    let not_found_msg = b"Font not found on this machine; previewing fallback";
    let step2_off = build_payload(
        1,
        err_msg,
        sample_appearance(
            6,
            0,
            1,
            b"Input Mono",
            OnboardingCustomFontStatus::NotFound,
            not_found_msg,
        ),
    );
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        step2_off,
    );
    surface.present(&chrome);
    settle(&window);

    let step2_labels = visible_labels(&root);
    assert!(
        step2_labels
            .iter()
            .any(|l| l.label().as_str().contains("permission denied")),
        "save_error banner must display inline failure text"
    );
    assert!(
        step2_labels.iter().any(|l| l
            .label()
            .as_str()
            .contains("Font not found on this machine")),
        "custom font not_found status must be shown"
    );
    assert!(
        step2_labels
            .iter()
            .all(|l| !l.label().as_str().contains("zoom live")),
        "macOS font zoom hint must be omitted when empty on Linux"
    );
    let lig_off_labels: Vec<_> = step2_labels
        .iter()
        .filter(|l| l.has_css_class("minga-onboarding-ligatures-off"))
        .collect();
    assert!(
        lig_off_labels.len() >= 2,
        "ligatures-off class must apply to both retry.ex code and specimen strip"
    );

    let minus_btn = find_button_by_label(&root, "−");
    let plus_btn = find_button_by_label(&root, "+");
    assert!(!minus_btn.is_sensitive(), "− must be disabled at 6 pt");
    assert!(plus_btn.is_sensitive(), "+ must be enabled at 6 pt");

    // 3. Fast typing guard: focused custom_font_entry must not be overwritten by a stale BEAM echo.
    let custom_entry = find_entry_by_class(&root, "minga-onboarding-custom-entry");
    custom_entry.grab_focus();
    flush_events();
    assert!(
        custom_entry.has_focus() || custom_entry.delegate().is_some_and(|d| d.has_focus()),
        "custom_font_entry should hold focus"
    );
    EditableExt::set_text(&custom_entry, "JetBr");
    let mut stale_step2 = build_payload(
        1,
        b"",
        sample_appearance(
            72,
            1,
            1,
            b"Jet",
            OnboardingCustomFontStatus::NotFound,
            not_found_msg,
        ),
    );
    stale_step2.appearance.custom_font_focused = 1;
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &latte.roles,
        stale_step2,
    );
    surface.present(&chrome);
    settle(&window);

    assert_eq!(
        custom_entry.text().as_str(),
        "JetBr",
        "stale BEAM echo must not overwrite focused custom_font_entry"
    );
    assert!(
        root.has_css_class("minga-light-theme"),
        "Latte theme must apply minga-light-theme"
    );
    assert!(minus_btn.is_sensitive(), "− must be enabled at 72 pt");
    assert!(!plus_btn.is_sensitive(), "+ must be disabled at 72 pt");
    let lig_on_labels: Vec<_> = visible_labels(&root)
        .iter()
        .filter(|l| l.has_css_class("minga-onboarding-ligatures-on"))
        .cloned()
        .collect();
    assert!(
        lig_on_labels.len() >= 2,
        "ligatures-on class must apply when font_ligatures == 1"
    );

    // 4. Blur sync releases GTK focus; AstroDark clears light-theme class; narrow < 840 px collapses subtitle.
    let astro_step2 = build_payload(
        1,
        b"",
        sample_appearance(14, 1, 0, b"", OnboardingCustomFontStatus::Empty, b""),
    );
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &astro.roles,
        astro_step2,
    );
    surface.present(&chrome);
    flush_events();
    assert!(
        !custom_entry.has_focus() && !custom_entry.delegate().is_some_and(|d| d.has_focus()),
        "blur sync must release focus from custom_font_entry"
    );
    assert!(!root.has_css_class("minga-light-theme"));

    window.set_default_size(760, 820);
    settle(&window);
    let narrow_subtitle = all_widgets(&root)
        .into_iter()
        .filter_map(|w| w.downcast::<gtk::Label>().ok())
        .find(|l| l.has_css_class("minga-onboarding-subtitle"))
        .expect("subtitle label exists");
    assert!(
        !narrow_subtitle.is_visible(),
        "header subtitle must hide below 840 px (actual root width = {})",
        root.width()
    );

    window.set_default_size(1160, 820);
    settle(&window);
    assert!(
        narrow_subtitle.is_visible(),
        "header subtitle must show again at >= 840 px"
    );

    // Verify dropdown exists and validate font selection reconciliation scenarios (#6138).
    let dropdown = find_dropdown(&root);

    // 5. Snapshot whose installed fonts do not include the configured default ("Menlo") must not silently select index 0.
    let mut missing_default =
        sample_appearance(13, 1, 0, b"", OnboardingCustomFontStatus::Empty, b"");
    missing_default.font_family = b"Menlo".to_vec();
    missing_default.font_options = vec![
        OnboardingFontOption {
            name: b"DejaVu Sans Mono".to_vec(),
            bundled: 0,
            installed: 1,
            selected: 0,
        },
        OnboardingFontOption {
            name: b"Fira Code".to_vec(),
            bundled: 0,
            installed: 1,
            selected: 0,
        },
    ];
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_payload(1, b"", missing_default),
    );
    surface.present(&chrome);
    flush_events();

    assert_eq!(
        dropdown.selected(),
        2,
        "missing configured default must select Custom font… instead of index 0"
    );
    assert_eq!(selected_dropdown_label(&dropdown), "Custom font…");
    assert!(WidgetExt::is_visible(&custom_entry));

    // Selecting the first real font from Custom font… must emit surface_action_payload "set_font_family" with a monotonic sequence.
    sent_actions.borrow_mut().clear();
    dropdown.set_selected(0);
    flush_events();
    let seq_dejavu = last_font_selection_seq(&sent_actions, b"DejaVu Sans Mono");

    // 6. Reconciled first-run Linux snapshot selects the available font and marks no unbundled font as Bundled.
    let mut reconciled_first_run =
        sample_appearance(13, 1, 0, b"", OnboardingCustomFontStatus::Empty, b"");
    reconciled_first_run.font_family = b"DejaVu Sans Mono".to_vec();
    reconciled_first_run.font_options = vec![
        OnboardingFontOption {
            name: b"DejaVu Sans Mono".to_vec(),
            bundled: 0,
            installed: 1,
            selected: 1,
        },
        OnboardingFontOption {
            name: b"JetBrains Mono".to_vec(),
            bundled: 0,
            installed: 1,
            selected: 0,
        },
    ];
    let mut reconciled_payload = build_payload(1, b"", reconciled_first_run);
    reconciled_payload.font_selection_seq = seq_dejavu;
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        reconciled_payload,
    );
    surface.present(&chrome);
    flush_events();

    assert_eq!(dropdown.selected(), 0);
    assert_eq!(selected_dropdown_label(&dropdown), "DejaVu Sans Mono");
    let labels = dropdown_labels(&dropdown);
    assert_eq!(
        labels,
        vec!["DejaVu Sans Mono", "JetBrains Mono", "Custom font…"]
    );
    assert!(
        labels.iter().all(|l| !l.contains("(Bundled)")),
        "non-bundled fonts must never carry (Bundled)"
    );
    assert!(!WidgetExt::is_visible(&custom_entry));

    // 7. Reopened custom unavailable font shows Custom font…, the typed name, and the fallback status.
    let mut reopened_custom = sample_appearance(
        13,
        1,
        1,
        b"My Missing Mono",
        OnboardingCustomFontStatus::NotFound,
        not_found_msg,
    );
    reopened_custom.font_family = b"My Missing Mono".to_vec();
    reopened_custom.font_options = vec![
        OnboardingFontOption {
            name: b"DejaVu Sans Mono".to_vec(),
            bundled: 0,
            installed: 1,
            selected: 0,
        },
        OnboardingFontOption {
            name: b"Fira Code".to_vec(),
            bundled: 0,
            installed: 1,
            selected: 0,
        },
    ];
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_payload(1, b"", reopened_custom),
    );
    surface.present(&chrome);
    flush_events();

    assert_eq!(dropdown.selected(), 2);
    assert_eq!(selected_dropdown_label(&dropdown), "Custom font…");
    assert!(WidgetExt::is_visible(&custom_entry));
    assert_eq!(custom_entry.text().as_str(), "My Missing Mono");
    assert!(
        visible_labels(&root).iter().any(|l| l
            .label()
            .as_str()
            .contains("Font not found on this machine")),
        "reopened custom unavailable font must display fallback status"
    );

    // 8. Zero-font reconciled payload shows "monospace" selected at index 0 while "Custom font…" stays selectable at index 1.
    let mut zero_font_fallback =
        sample_appearance(13, 1, 0, b"", OnboardingCustomFontStatus::Empty, b"");
    zero_font_fallback.font_family = b"monospace".to_vec();
    zero_font_fallback.font_options = vec![OnboardingFontOption {
        name: b"monospace".to_vec(),
        bundled: 0,
        installed: 0,
        selected: 1,
    }];
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_payload(1, b"", zero_font_fallback),
    );
    surface.present(&chrome);
    flush_events();

    assert_eq!(dropdown.selected(), 0);
    assert_eq!(selected_dropdown_label(&dropdown), "monospace");
    assert_eq!(
        dropdown_labels(&dropdown),
        vec!["monospace", "Custom font…"]
    );
    assert!(!WidgetExt::is_visible(&custom_entry));

    sent_actions.borrow_mut().clear();
    dropdown.set_selected(1);
    flush_events();
    let _seq_zero_custom = last_font_selection_seq(&sent_actions, b"");

    // 9. Reopened setup with non-ASCII Unicode casing keeps the BEAM-selected canonical option in both dropdown and preview.
    let mut reopen_hide = build_payload(
        1,
        b"",
        sample_appearance(13, 1, 0, b"", OnboardingCustomFontStatus::Empty, b""),
    );
    reopen_hide.visible = 0;
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        reopen_hide,
    );
    surface.present(&chrome);
    flush_events();

    let mut non_ascii_reopen =
        sample_appearance(13, 1, 0, b"", OnboardingCustomFontStatus::Empty, b"");
    non_ascii_reopen.font_family = "büro mono".as_bytes().to_vec();
    non_ascii_reopen.font_options = vec![
        OnboardingFontOption {
            name: "Büro Mono".as_bytes().to_vec(),
            bundled: 0,
            installed: 1,
            selected: 1,
        },
        OnboardingFontOption {
            name: b"Fira Code".to_vec(),
            bundled: 0,
            installed: 1,
            selected: 0,
        },
    ];
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_payload(1, b"", non_ascii_reopen.clone()),
    );
    surface.present(&chrome);
    flush_events();

    assert_eq!(dropdown.selected(), 0);
    assert_eq!(selected_dropdown_label(&dropdown), "Büro Mono");
    assert!(!WidgetExt::is_visible(&custom_entry));
    assert_eq!(
        minga_gtk::surface::onboarding::effective_preview_font_family(&non_ascii_reopen),
        "Büro Mono"
    );

    // 10. AC 1 & AC 2: Editing model cards stay stable across BEAM updates, preserve keyboard focus, and expose native Radio/Checked state.
    let step1_cua = build_payload(
        0,
        b"",
        sample_appearance(13, 1, 0, b"", OnboardingCustomFontStatus::Empty, b""),
    );
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        step1_cua,
    );
    surface.present(&chrome);
    settle(&window);

    let radio_groups: Vec<gtk::Box> = all_widgets(&root)
        .into_iter()
        .filter_map(|w| w.downcast::<gtk::Box>().ok())
        .filter(|b| b.accessible_role() == gtk::AccessibleRole::RadioGroup)
        .collect();
    assert!(
        radio_groups.iter().any(|b| b.is_visible()),
        "editing model group must expose RadioGroup role"
    );

    let choice_btns = find_buttons_by_class(&root, "minga-onboarding-choice-card");
    assert_eq!(choice_btns.len(), 2);
    for btn in &choice_btns {
        assert_eq!(btn.accessible_role(), gtk::AccessibleRole::Radio);
        assert_eq!(
            btn.at_context().accessible_role(),
            gtk::AccessibleRole::Radio
        );
        assert!(gtk::test_accessible_has_state(
            btn,
            gtk::AccessibleState::Checked
        ));
        assert!(gtk::test_accessible_has_property(
            btn,
            gtk::AccessibleProperty::Label
        ));
        assert!(gtk::test_accessible_has_property(
            btn,
            gtk::AccessibleProperty::Description
        ));
        assert!(gtk::test_accessible_has_relation(
            btn,
            gtk::AccessibleRelation::PosInSet
        ));
        assert!(gtk::test_accessible_has_relation(
            btn,
            gtk::AccessibleRelation::SetSize
        ));
    }

    let vim_btn = choice_btns
        .iter()
        .find(|b| button_has_text(b, "Vim and Doom leader"))
        .expect("Vim choice card")
        .clone();
    let cua_btn = choice_btns
        .iter()
        .find(|b| button_has_text(b, "CUA (standard desktop)"))
        .expect("CUA choice card")
        .clone();
    assert!(!vim_btn.has_css_class("minga-onboarding-choice-selected"));
    assert!(cua_btn.has_css_class("minga-onboarding-choice-selected"));

    vim_btn.grab_focus();
    flush_events();
    assert!(window_focus_inside(&window, &vim_btn));
    assert_eq!(
        surface.route_key_press(gdk::Key::space, gdk::ModifierType::empty()),
        Some(glib::Propagation::Proceed),
        "Space on focused editing model card must propagate to button activation"
    );

    sent_actions.borrow_mut().clear();
    assert!(vim_btn.activate());
    wait_for_action(&sent_actions, &surface_action(b"set_editing_model", 0));

    let mut step1_vim = build_payload(
        0,
        b"",
        sample_appearance(13, 1, 0, b"", OnboardingCustomFontStatus::Empty, b""),
    );
    step1_vim.keys.editing_model = OnboardingEditingModel::Vim;
    step1_vim.keys.options[0].selected = 1;
    step1_vim.keys.options[1].selected = 0;
    step1_vim.keys.preview_badge = b"Vim".to_vec();
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        step1_vim,
    );
    surface.present(&chrome);
    settle(&window);

    assert!(
        window_focus_inside(&window, &vim_btn),
        "activating Vim card must keep focus on the same button across the next editor update"
    );
    assert!(vim_btn.has_css_class("minga-onboarding-choice-selected"));
    assert!(!cua_btn.has_css_class("minga-onboarding-choice-selected"));

    // 11. AC 1: Activating a step button keeps focus on that step button across the step transition update.
    let step_bar = find_box_by_role(&root, gtk::AccessibleRole::TabList);
    assert_eq!(
        step_bar.at_context().accessible_role(),
        gtk::AccessibleRole::TabList
    );
    let step_btns = find_buttons_by_class(&root, "minga-onboarding-step-card");
    assert_eq!(step_btns.len(), 2);
    for btn in &step_btns {
        assert_eq!(btn.accessible_role(), gtk::AccessibleRole::Tab);
        assert!(gtk::test_accessible_has_state(
            btn,
            gtk::AccessibleState::Selected
        ));
        assert!(gtk::test_accessible_has_property(
            btn,
            gtk::AccessibleProperty::Label
        ));
        assert!(gtk::test_accessible_has_relation(
            btn,
            gtk::AccessibleRelation::PosInSet
        ));
        assert!(gtk::test_accessible_has_relation(
            btn,
            gtk::AccessibleRelation::SetSize
        ));
    }

    let appearance_step_btn = step_btns
        .iter()
        .find(|b| button_has_text(b, "Appearance"))
        .expect("Appearance step card")
        .clone();
    appearance_step_btn.grab_focus();
    flush_events();
    assert!(window_focus_inside(&window, &appearance_step_btn));

    sent_actions.borrow_mut().clear();
    assert!(appearance_step_btn.activate());
    wait_for_action(
        &sent_actions,
        &surface_payload(b"select_step", 0, b"appearance"),
    );

    let step2_frappe = build_payload(
        1,
        b"",
        sample_appearance(13, 1, 0, b"", OnboardingCustomFontStatus::Empty, b""),
    );
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        step2_frappe,
    );
    surface.present(&chrome);
    settle(&window);

    assert!(
        window_focus_inside(&window, &appearance_step_btn),
        "activating Appearance step must keep focus on the step button across the update"
    );
    assert!(appearance_step_btn.has_css_class("minga-onboarding-step-current"));

    // 12. AC 1 & AC 2: Theme cards stay stable by ID, preserve focus across updates, and expose Radio/Checked state.
    let theme_btns = find_buttons_by_class(&root, "minga-onboarding-theme-card");
    assert_eq!(theme_btns.len(), 3);
    for btn in &theme_btns {
        assert_eq!(btn.accessible_role(), gtk::AccessibleRole::Radio);
        assert_eq!(
            btn.at_context().accessible_role(),
            gtk::AccessibleRole::Radio
        );
        assert!(gtk::test_accessible_has_state(
            btn,
            gtk::AccessibleState::Checked
        ));
        assert!(gtk::test_accessible_has_property(
            btn,
            gtk::AccessibleProperty::Label
        ));
        assert!(gtk::test_accessible_has_property(
            btn,
            gtk::AccessibleProperty::Description
        ));
        assert!(gtk::test_accessible_has_relation(
            btn,
            gtk::AccessibleRelation::PosInSet
        ));
        assert!(gtk::test_accessible_has_relation(
            btn,
            gtk::AccessibleRelation::SetSize
        ));
    }

    let frappe_btn = theme_btns
        .iter()
        .find(|b| button_has_text(b, "Catppuccin Frappe"))
        .expect("Catppuccin Frappe theme card")
        .clone();
    let latte_btn = theme_btns
        .iter()
        .find(|b| button_has_text(b, "Catppuccin Latte"))
        .expect("Catppuccin Latte theme card")
        .clone();
    assert!(frappe_btn.has_css_class("minga-onboarding-theme-selected"));
    assert!(!latte_btn.has_css_class("minga-onboarding-theme-selected"));

    latte_btn.grab_focus();
    flush_events();
    assert!(window_focus_inside(&window, &latte_btn));

    sent_actions.borrow_mut().clear();
    assert!(latte_btn.activate());
    wait_for_action(
        &sent_actions,
        &surface_payload(b"set_theme", 0, b"catppuccin_latte"),
    );

    let mut latte_appearance =
        sample_appearance(13, 1, 0, b"", OnboardingCustomFontStatus::Empty, b"");
    latte_appearance.theme = b"catppuccin_latte".to_vec();
    latte_appearance.theme_options[0].selected = 0;
    latte_appearance.theme_options[1].selected = 1;
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &latte.roles,
        build_payload(1, b"", latte_appearance),
    );
    surface.present(&chrome);
    settle(&window);

    assert!(
        window_focus_inside(&window, &latte_btn),
        "activating Latte theme card must keep focus on the same button across the editor update"
    );
    assert!(latte_btn.has_css_class("minga-onboarding-theme-selected"));
    assert!(!frappe_btn.has_css_class("minga-onboarding-theme-selected"));
    assert!(root.has_css_class("minga-light-theme"));

    // 13. AC 3: Real DropDown interaction choosing Custom font… focuses the entry immediately, correlates replies via font_selection_seq across out-of-order, coalesced, and blur frames, and leaving returns to a usable tab position.
    let mut multi_font_latte =
        sample_appearance(13, 1, 0, b"", OnboardingCustomFontStatus::Empty, b"");
    multi_font_latte.theme = b"catppuccin_latte".to_vec();
    multi_font_latte.theme_options[0].selected = 0;
    multi_font_latte.theme_options[1].selected = 1;
    multi_font_latte.font_options = vec![
        OnboardingFontOption {
            name: b"JetBrains Mono".to_vec(),
            bundled: 0,
            installed: 1,
            selected: 1,
        },
        OnboardingFontOption {
            name: b"Fira Code".to_vec(),
            bundled: 0,
            installed: 1,
            selected: 0,
        },
    ];
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &latte.roles,
        build_payload(1, b"", multi_font_latte),
    );
    surface.present(&chrome);
    flush_events();

    dropdown.grab_focus();
    flush_events();
    assert!(window_focus_inside(&window, &dropdown));

    // Select an installed font ("Fira Code"), then select Custom font… before the installed-font frame arrives.
    sent_actions.borrow_mut().clear();
    activate_dropdown_row(&dropdown, 1);
    let seq_fira = last_font_selection_seq(&sent_actions, b"Fira Code");

    sent_actions.borrow_mut().clear();
    let custom_idx = dropdown_labels(&dropdown)
        .iter()
        .position(|l| l == "Custom font…")
        .expect("Custom font… item in dropdown") as u32;
    activate_dropdown_row(&dropdown, custom_idx);

    assert!(
        WidgetExt::is_visible(&custom_entry),
        "choosing Custom font… reveals custom_font_entry"
    );
    assert!(
        window_focus_inside(&window, &custom_entry),
        "choosing Custom font… from the dropdown must move focus to custom_font_entry immediately"
    );
    let custom_seqs = font_selection_seqs(&sent_actions, b"");
    assert_eq!(
        custom_seqs.len(),
        1,
        "initial Custom font… popup selection must emit set_font_family([]) exactly once"
    );
    let seq_custom = custom_seqs[0];
    assert!(seq_custom > seq_fira);
    assert!(
        sent_actions
            .borrow()
            .contains(&surface_action(b"custom_font_focus", 1))
    );

    // Delayed installed-font frame ("Fira Code", seq_fira) arriving after Custom font… was focused must not hide custom_entry or drop focus.
    sent_actions.borrow_mut().clear();
    let mut delayed_installed_font =
        sample_appearance(15, 1, 0, b"", OnboardingCustomFontStatus::Empty, b"");
    delayed_installed_font.theme = b"catppuccin_latte".to_vec();
    delayed_installed_font.theme_options[0].selected = 0;
    delayed_installed_font.theme_options[1].selected = 1;
    delayed_installed_font.font_family = b"Fira Code".to_vec();
    delayed_installed_font.font_options = vec![
        OnboardingFontOption {
            name: b"JetBrains Mono".to_vec(),
            bundled: 0,
            installed: 1,
            selected: 0,
        },
        OnboardingFontOption {
            name: b"Fira Code".to_vec(),
            bundled: 0,
            installed: 1,
            selected: 1,
        },
    ];
    let mut delayed_payload = build_payload(1, b"", delayed_installed_font);
    delayed_payload.font_selection_seq = seq_fira;
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &latte.roles,
        delayed_payload,
    );
    surface.present(&chrome);
    flush_events();
    assert!(
        WidgetExt::is_visible(&custom_entry),
        "delayed installed-font frame in flight must not hide custom_font_entry"
    );
    assert!(
        window_focus_inside(&window, &custom_entry),
        "delayed installed-font frame in flight must not drop focus from custom_font_entry"
    );
    assert_eq!(dropdown.selected(), custom_idx);
    assert!(
        !sent_actions
            .borrow()
            .contains(&surface_action(b"custom_font_focus", 0)),
        "delayed installed-font frame must not trigger a blur action"
    );

    // Font-discovery update arriving with an expanded non-Custom list while Custom is pending (still seq_fira) must keep Custom selected and custom_entry focused.
    let mut discovery_update =
        sample_appearance(15, 1, 0, b"", OnboardingCustomFontStatus::Empty, b"");
    discovery_update.theme = b"catppuccin_latte".to_vec();
    discovery_update.theme_options[0].selected = 0;
    discovery_update.theme_options[1].selected = 1;
    discovery_update.font_family = b"Fira Code".to_vec();
    discovery_update.font_options = vec![
        OnboardingFontOption {
            name: b"JetBrains Mono".to_vec(),
            bundled: 0,
            installed: 1,
            selected: 0,
        },
        OnboardingFontOption {
            name: b"Fira Code".to_vec(),
            bundled: 0,
            installed: 1,
            selected: 1,
        },
        OnboardingFontOption {
            name: b"Source Code Pro".to_vec(),
            bundled: 0,
            installed: 1,
            selected: 0,
        },
    ];
    let mut discovery_payload = build_payload(1, b"", discovery_update);
    discovery_payload.font_selection_seq = seq_fira;
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &latte.roles,
        discovery_payload,
    );
    surface.present(&chrome);
    flush_events();
    assert!(
        WidgetExt::is_visible(&custom_entry),
        "font-discovery frame while Custom is pending must not hide custom_font_entry"
    );
    assert!(
        window_focus_inside(&window, &custom_entry),
        "font-discovery frame while Custom is pending must not drop focus from custom_font_entry"
    );
    assert_eq!(dropdown.selected(), 3);
    assert!(
        !sent_actions
            .borrow()
            .contains(&surface_action(b"custom_font_focus", 0)),
        "font-discovery frame must not trigger a blur action"
    );

    // BEAM reply acknowledging seq_custom arrives with custom_font_selected=1, custom_font_focused=0: clears pending state and keeps focus.
    let mut beam_custom_echo = build_payload(
        1,
        b"",
        sample_appearance(13, 1, 1, b"", OnboardingCustomFontStatus::Empty, b""),
    );
    beam_custom_echo.font_selection_seq = seq_custom;
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &latte.roles,
        beam_custom_echo,
    );
    surface.present(&chrome);
    flush_events();
    assert!(
        window_focus_inside(&window, &custom_entry),
        "initial BEAM custom_font_selected echo must not drop focus from custom_font_entry"
    );

    // Repeated Custom selection: Custom -> named font ("Fira Code") -> Custom before any reply renders, with all three frames arriving in order.
    let mut repeat_base = sample_appearance(13, 1, 0, b"", OnboardingCustomFontStatus::Empty, b"");
    repeat_base.theme = b"catppuccin_latte".to_vec();
    repeat_base.theme_options[0].selected = 0;
    repeat_base.theme_options[1].selected = 1;
    repeat_base.font_options = vec![
        OnboardingFontOption {
            name: b"JetBrains Mono".to_vec(),
            bundled: 0,
            installed: 1,
            selected: 1,
        },
        OnboardingFontOption {
            name: b"Fira Code".to_vec(),
            bundled: 0,
            installed: 1,
            selected: 0,
        },
    ];
    let mut repeat_init = build_payload(1, b"", repeat_base.clone());
    repeat_init.font_selection_seq = seq_custom;
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &latte.roles,
        repeat_init,
    );
    surface.present(&chrome);
    flush_events();
    assert!(!WidgetExt::is_visible(&custom_entry));

    sent_actions.borrow_mut().clear();
    activate_dropdown_row(&dropdown, 2);
    let seq_r1 = last_font_selection_seq(&sent_actions, b"");
    activate_dropdown_row(&dropdown, 1);
    let seq_r2 = last_font_selection_seq(&sent_actions, b"Fira Code");
    activate_dropdown_row(&dropdown, 2);
    let seq_r3 = last_font_selection_seq(&sent_actions, b"");
    assert!(WidgetExt::is_visible(&custom_entry));
    assert!(window_focus_inside(&window, &custom_entry));

    sent_actions.borrow_mut().clear();
    // Frame 1 (seq_r1 < seq_r3): first Custom acknowledgment must not clear pending seq_r3 or allow Frame 2 to hide custom_entry.
    let mut repeat_frame1_custom = repeat_base.clone();
    repeat_frame1_custom.custom_font_selected = 1;
    repeat_frame1_custom.font_options[0].selected = 0;
    let mut repeat_p1 = build_payload(1, b"", repeat_frame1_custom);
    repeat_p1.font_selection_seq = seq_r1;
    let chrome = stage_chrome(&mut model, &chrome, &mut frame_seq, &latte.roles, repeat_p1);
    surface.present(&chrome);
    flush_events();
    assert!(WidgetExt::is_visible(&custom_entry));
    assert!(window_focus_inside(&window, &custom_entry));
    assert_eq!(dropdown.selected(), 2);

    // Frame 2 (seq_r2 < seq_r3): named-font ("Fira Code") acknowledgment must keep Custom selected and custom_entry visible and focused.
    let mut repeat_frame2_named = repeat_base.clone();
    repeat_frame2_named.font_family = b"Fira Code".to_vec();
    repeat_frame2_named.font_options[0].selected = 0;
    repeat_frame2_named.font_options[1].selected = 1;
    let mut repeat_p2 = build_payload(1, b"", repeat_frame2_named);
    repeat_p2.font_selection_seq = seq_r2;
    let chrome = stage_chrome(&mut model, &chrome, &mut frame_seq, &latte.roles, repeat_p2);
    surface.present(&chrome);
    flush_events();
    assert!(
        WidgetExt::is_visible(&custom_entry),
        "intervening named-font frame before final Custom reply must not hide custom_font_entry"
    );
    assert!(
        window_focus_inside(&window, &custom_entry),
        "intervening named-font frame before final Custom reply must not drop focus from custom_font_entry"
    );
    assert_eq!(dropdown.selected(), 2);
    assert!(
        !sent_actions
            .borrow()
            .contains(&surface_action(b"custom_font_focus", 0)),
        "intervening named-font frame must not emit a blur action"
    );

    // Frame 3 (seq_r3): final Custom acknowledgment clears pending state and keeps custom_entry visible and focused.
    let mut repeat_frame3_custom = repeat_base.clone();
    repeat_frame3_custom.font_family = b"Fira Code".to_vec();
    repeat_frame3_custom.custom_font_selected = 1;
    repeat_frame3_custom.font_options[0].selected = 0;
    let mut repeat_p3 = build_payload(1, b"", repeat_frame3_custom);
    repeat_p3.font_selection_seq = seq_r3;
    let chrome = stage_chrome(&mut model, &chrome, &mut frame_seq, &latte.roles, repeat_p3);
    surface.present(&chrome);
    flush_events();
    assert!(WidgetExt::is_visible(&custom_entry));
    assert!(window_focus_inside(&window, &custom_entry));
    assert_eq!(dropdown.selected(), 2);

    // Coalesced BEAM frames: choose Fira Code then Custom before a frame renders, and receive ONLY the coalesced Custom frame (seq_coal2).
    // Pending state must clear without wedging a subsequent Fira Code selection.
    sent_actions.borrow_mut().clear();
    activate_dropdown_row(&dropdown, 1);
    let seq_coal1 = last_font_selection_seq(&sent_actions, b"Fira Code");
    activate_dropdown_row(&dropdown, 2);
    let seq_coal2 = last_font_selection_seq(&sent_actions, b"");
    assert!(seq_coal2 > seq_coal1);

    let mut coalesced_custom = repeat_base.clone();
    coalesced_custom.custom_font_selected = 1;
    coalesced_custom.font_options[0].selected = 0;
    let mut coalesced_payload = build_payload(1, b"", coalesced_custom);
    coalesced_payload.font_selection_seq = seq_coal2;
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &latte.roles,
        coalesced_payload,
    );
    surface.present(&chrome);
    flush_events();
    assert!(WidgetExt::is_visible(&custom_entry));
    assert!(window_focus_inside(&window, &custom_entry));

    // Selecting Fira Code next works cleanly and a subsequent non-Custom frame without the new seq still keeps Fira Code selected locally.
    sent_actions.borrow_mut().clear();
    activate_dropdown_row(&dropdown, 1);
    let seq_after_coal = last_font_selection_seq(&sent_actions, b"Fira Code");
    assert_eq!(dropdown.selected(), 1);
    let mut post_coal_reply = repeat_base.clone();
    post_coal_reply.font_family = b"Fira Code".to_vec();
    post_coal_reply.font_options[0].selected = 0;
    post_coal_reply.font_options[1].selected = 1;
    let mut post_coal_payload = build_payload(1, b"", post_coal_reply);
    post_coal_payload.font_selection_seq = seq_after_coal;
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &latte.roles,
        post_coal_payload,
    );
    surface.present(&chrome);
    flush_events();
    assert_eq!(dropdown.selected(), 1);

    // Unrelated Custom blur frame before [Fira Code, Custom]: return to Custom (seq_c_base), Tab out, then select Fira Code and Custom before the blur frame arrives.
    sent_actions.borrow_mut().clear();
    activate_dropdown_row(&dropdown, 2);
    let seq_c_base = last_font_selection_seq(&sent_actions, b"");
    let mut custom_settled = repeat_base.clone();
    custom_settled.custom_font_selected = 1;
    custom_settled.custom_font_focused = 1;
    custom_settled.font_options[0].selected = 0;
    let mut custom_settled_payload = build_payload(1, b"", custom_settled);
    custom_settled_payload.font_selection_seq = seq_c_base;
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &latte.roles,
        custom_settled_payload,
    );
    surface.present(&chrome);
    flush_events();
    assert!(window_focus_inside(&window, &custom_entry));

    sent_actions.borrow_mut().clear();
    assert_eq!(
        surface.route_key_press(gdk::Key::Tab, gdk::ModifierType::empty()),
        Some(glib::Propagation::Proceed)
    );
    assert!(window.child_focus(gtk::DirectionType::TabForward));
    flush_events();
    assert!(
        sent_actions
            .borrow()
            .contains(&surface_action(b"custom_font_focus", 0)),
        "TabForward out of custom_entry must emit blur before selection changes"
    );

    sent_actions.borrow_mut().clear();
    activate_dropdown_row(&dropdown, 1);
    let seq_b1 = last_font_selection_seq(&sent_actions, b"Fira Code");
    activate_dropdown_row(&dropdown, 2);
    let seq_b2 = last_font_selection_seq(&sent_actions, b"");
    assert!(WidgetExt::is_visible(&custom_entry));
    assert!(window_focus_inside(&window, &custom_entry));

    sent_actions.borrow_mut().clear();
    // Unrelated blur frame (still showing Custom at seq_c_base < seq_b2): must NOT clear pending seq_b2.
    let mut earlier_blur_frame = repeat_base.clone();
    earlier_blur_frame.custom_font_selected = 1;
    earlier_blur_frame.custom_font_focused = 0;
    earlier_blur_frame.font_options[0].selected = 0;
    let mut earlier_blur_payload = build_payload(1, b"", earlier_blur_frame);
    earlier_blur_payload.font_selection_seq = seq_c_base;
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &latte.roles,
        earlier_blur_payload,
    );
    surface.present(&chrome);
    flush_events();
    assert!(WidgetExt::is_visible(&custom_entry));
    assert!(window_focus_inside(&window, &custom_entry));
    assert_eq!(dropdown.selected(), 2);

    // Delayed Fira Code reply (seq_b1 < seq_b2) arrives next: must keep Custom visible and focused.
    let mut delayed_named_reply = repeat_base.clone();
    delayed_named_reply.font_family = b"Fira Code".to_vec();
    delayed_named_reply.font_options[0].selected = 0;
    delayed_named_reply.font_options[1].selected = 1;
    let mut delayed_named_payload = build_payload(1, b"", delayed_named_reply);
    delayed_named_payload.font_selection_seq = seq_b1;
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &latte.roles,
        delayed_named_payload,
    );
    surface.present(&chrome);
    flush_events();
    assert!(
        WidgetExt::is_visible(&custom_entry),
        "named-font reply after unrelated Custom blur frame must keep custom_entry visible"
    );
    assert!(
        window_focus_inside(&window, &custom_entry),
        "named-font reply after unrelated Custom blur frame must keep custom_entry focused"
    );
    assert_eq!(dropdown.selected(), 2);
    assert!(
        !sent_actions
            .borrow()
            .contains(&surface_action(b"custom_font_focus", 0)),
        "named-font reply must not emit a blur action"
    );

    // Final Custom reply (seq_b2) arrives and clears pending state cleanly.
    let mut final_custom_reply = repeat_base;
    final_custom_reply.font_family = b"Fira Code".to_vec();
    final_custom_reply.custom_font_selected = 1;
    final_custom_reply.font_options[0].selected = 0;
    let mut final_custom_payload = build_payload(1, b"", final_custom_reply);
    final_custom_payload.font_selection_seq = seq_b2;
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &latte.roles,
        final_custom_payload,
    );
    surface.present(&chrome);
    flush_events();
    assert!(WidgetExt::is_visible(&custom_entry));
    assert!(window_focus_inside(&window, &custom_entry));
    assert_eq!(dropdown.selected(), 2);

    // Leaving via Escape returns focus to font_dropdown (a usable tab position).
    sent_actions.borrow_mut().clear();
    let esc_prop = surface.route_key_press(gdk::Key::Escape, gdk::ModifierType::empty());
    assert_eq!(esc_prop, Some(glib::Propagation::Stop));
    flush_events();
    assert!(
        sent_actions
            .borrow()
            .contains(&surface_action(b"custom_font_focus", 0))
    );
    assert!(!window_focus_inside(&window, &custom_entry));
    assert!(surface.focus_inside());
    assert!(
        window_focus_inside(&window, &dropdown),
        "leaving custom_font_entry via Escape must return focus to font_dropdown"
    );

    // Re-activating the already-selected Custom font… row in the popup must still focus custom_font_entry and emit set_font_family([]) once.
    sent_actions.borrow_mut().clear();
    let custom_idx = dropdown_labels(&dropdown)
        .iter()
        .position(|l| l == "Custom font…")
        .expect("Custom font… item in dropdown") as u32;
    activate_dropdown_row(&dropdown, custom_idx);
    assert!(
        window_focus_inside(&window, &custom_entry),
        "re-activating already-selected Custom font… row must move focus back into custom_font_entry"
    );
    assert_eq!(
        font_selection_seqs(&sent_actions, b"").len(),
        1,
        "re-selecting already-selected Custom font… must emit set_font_family([]) exactly once"
    );
    let seq_reselect = last_font_selection_seq(&sent_actions, b"");
    assert!(
        sent_actions
            .borrow()
            .contains(&surface_action(b"custom_font_focus", 1))
    );

    // Leave via Escape again and verify TabForward traversal from font_dropdown.
    assert_eq!(
        surface.route_key_press(gdk::Key::Escape, gdk::ModifierType::empty()),
        Some(glib::Propagation::Stop)
    );
    flush_events();
    assert!(window_focus_inside(&window, &dropdown));
    assert!(window.child_focus(gtk::DirectionType::TabForward));
    flush_events();
    assert!(
        window_focus_inside(&window, &minus_btn),
        "TabForward after leaving custom_font_entry must reach the next control (font size −)"
    );

    // Leaving via Return (activate) also returns focus to font_dropdown and preserves Tab traversal.
    custom_entry.grab_focus();
    flush_events();
    assert!(window_focus_inside(&window, &custom_entry));
    sent_actions.borrow_mut().clear();
    custom_entry.emit_activate();
    flush_events();
    assert!(
        sent_actions
            .borrow()
            .contains(&surface_action(b"custom_font_focus", 0))
    );
    assert!(!window_focus_inside(&window, &custom_entry));
    assert!(surface.focus_inside());
    assert!(
        window_focus_inside(&window, &dropdown),
        "leaving custom_font_entry via Return must return focus to font_dropdown"
    );
    assert!(window.child_focus(gtk::DirectionType::TabForward));
    flush_events();
    assert!(window_focus_inside(&window, &minus_btn));

    // Leaving via Tab directly from custom_font_entry moves to the actual next Tab target (sample preview ScrolledWindow or Copy), and retained widgets + focus survive subsequent frames.
    custom_entry.grab_focus();
    flush_events();
    assert_eq!(
        surface.route_key_press(gdk::Key::Tab, gdk::ModifierType::empty()),
        Some(glib::Propagation::Proceed)
    );
    assert!(window.child_focus(gtk::DirectionType::TabForward));
    flush_events();
    let sample_scroller = all_widgets(&root)
        .into_iter()
        .filter_map(|w| w.downcast::<gtk::ScrolledWindow>().ok())
        .find(|s| {
            all_widgets(s.upcast_ref())
                .iter()
                .any(|w| w.has_css_class("minga-onboarding-code-body"))
        })
        .expect("sample preview ScrolledWindow");
    let copy_btn = find_button_by_label(&root, "Copy");
    let next_tab_target = RootExt::focus(&window).expect("TabForward moved focus");
    assert!(!window_focus_inside(&window, &custom_entry));
    assert!(surface.focus_inside());
    assert!(
        window_focus_inside(&window, &sample_scroller) || window_focus_inside(&window, &copy_btn),
        "TabForward from custom_font_entry must advance to the sample preview scroller or Copy button, got {next_tab_target:?}"
    );

    let mut selection_only_frame = build_payload(
        1,
        b"",
        sample_appearance(14, 1, 1, b"", OnboardingCustomFontStatus::Empty, b""),
    );
    selection_only_frame.font_selection_seq = seq_reselect;
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &latte.roles,
        selection_only_frame,
    );
    surface.present(&chrome);
    flush_events();
    assert_eq!(
        RootExt::focus(&window).as_ref(),
        Some(&next_tab_target),
        "selection-only custom_font_focused=0 frame after Tab must keep focus on the exact next Tab target"
    );

    let mut late_focus_echo = build_payload(
        1,
        b"",
        sample_appearance(13, 1, 1, b"", OnboardingCustomFontStatus::Empty, b""),
    );
    late_focus_echo.font_selection_seq = seq_reselect;
    late_focus_echo.appearance.custom_font_focused = 1;
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &latte.roles,
        late_focus_echo,
    );
    surface.present(&chrome);
    flush_events();
    assert_eq!(
        RootExt::focus(&window).as_ref(),
        Some(&next_tab_target),
        "late custom_font_focused=1 echo after selection-only frame must not pull focus back into custom_font_entry"
    );

    let mut late_blur_echo = build_payload(
        1,
        b"",
        sample_appearance(13, 1, 1, b"", OnboardingCustomFontStatus::Empty, b""),
    );
    late_blur_echo.font_selection_seq = seq_reselect;
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &latte.roles,
        late_blur_echo,
    );
    surface.present(&chrome);
    flush_events();
    assert_eq!(
        RootExt::focus(&window).as_ref(),
        Some(&next_tab_target),
        "following custom_font_focused=0 echo after Tab must keep focus on the exact next Tab target"
    );

    // One-line Step 2 preview hides the config card, so Tab skips the hidden Copy button.
    if next_tab_target != copy_btn.clone().upcast::<gtk::Widget>() {
        assert!(window.child_focus(gtk::DirectionType::TabForward));
        flush_events();
        assert!(
            !window_focus_inside(&window, &copy_btn),
            "TabForward must skip the hidden Copy button when Step 2 has a single preview line"
        );
    }

    // With multiple preview lines, the config card is shown and TabForward reaches Copy.
    let mut multiline_preview = build_payload(
        1,
        b"",
        sample_appearance(13, 1, 1, b"", OnboardingCustomFontStatus::Empty, b""),
    );
    multiline_preview.font_selection_seq = seq_reselect;
    multiline_preview
        .config_preview_lines
        .push(OnboardingConfigPreviewLine {
            line_number: 2,
            is_active_step: 1,
            twist_kind: OnboardingTwistKind::None,
            tokens: vec![OnboardingToken {
                text: b"set :theme, :catppuccin_latte".to_vec(),
                tone: OnboardingTone::SyntaxFunction,
            }],
        });
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &latte.roles,
        multiline_preview,
    );
    surface.present(&chrome);
    flush_events();
    let copy_btn = find_button_by_label(&root, "Copy");
    let sample_scroller = all_widgets(&root)
        .into_iter()
        .filter_map(|w| w.downcast::<gtk::ScrolledWindow>().ok())
        .find(|s| {
            all_widgets(s.upcast_ref())
                .iter()
                .any(|w| w.has_css_class("minga-onboarding-code-body"))
        })
        .expect("sample preview ScrolledWindow");
    custom_entry.grab_focus();
    flush_events();
    assert!(window.child_focus(gtk::DirectionType::TabForward));
    flush_events();
    if !window_focus_inside(&window, &copy_btn) {
        assert!(
            window_focus_inside(&window, &sample_scroller),
            "TabForward from custom_font_entry must reach the sample preview scroller or Copy button"
        );
        assert!(window.child_focus(gtk::DirectionType::TabForward));
        flush_events();
        assert!(
            window_focus_inside(&window, &copy_btn),
            "continuing TabForward from the sample preview scroller must reach the Copy button"
        );
    }

    // Focus -> blur (TabForward) -> refocus custom_font_entry before replies arrive: older true/false replies must not undo the newest refocus.
    custom_entry.grab_focus();
    flush_events();
    assert!(window_focus_inside(&window, &custom_entry));
    assert!(window.child_focus(gtk::DirectionType::TabForward));
    flush_events();
    assert!(!window_focus_inside(&window, &custom_entry));
    custom_entry.grab_focus();
    flush_events();
    assert!(window_focus_inside(&window, &custom_entry));

    for (seq_offset, (size_pt, focused_byte)) in [(14, 0u8), (13, 1u8), (13, 0u8), (13, 1u8)]
        .into_iter()
        .enumerate()
    {
        let mut replay = build_payload(
            1,
            b"",
            sample_appearance(size_pt, 1, 1, b"", OnboardingCustomFontStatus::Empty, b""),
        );
        replay.appearance.custom_font_focused = focused_byte;
        let chrome = stage_chrome(&mut model, &chrome, &mut frame_seq, &latte.roles, replay);
        surface.present(&chrome);
        flush_events();
        assert!(
            window_focus_inside(&window, &custom_entry),
            "older focus/blur echoes at step {seq_offset} must not drop focus after refocusing custom_font_entry"
        );
    }

    // Activating the sole Custom font… row when no font options were discovered must reveal and focus custom_font_entry.
    let mut no_fonts_appearance =
        sample_appearance(13, 1, 0, b"", OnboardingCustomFontStatus::Empty, b"");
    no_fonts_appearance.font_family = b"Menlo".to_vec();
    no_fonts_appearance.font_options = Vec::new();
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &latte.roles,
        build_payload(1, b"", no_fonts_appearance),
    );
    surface.present(&chrome);
    flush_events();
    assert_eq!(dropdown_labels(&dropdown), vec!["Custom font…"]);
    assert!(!WidgetExt::is_visible(&custom_entry));

    sent_actions.borrow_mut().clear();
    activate_dropdown_row(&dropdown, 0);
    assert!(
        WidgetExt::is_visible(&custom_entry),
        "activating sole Custom font… row must reveal custom_font_entry"
    );
    assert!(
        window_focus_inside(&window, &custom_entry),
        "activating sole Custom font… row must focus custom_font_entry"
    );
    assert_eq!(
        font_selection_seqs(&sent_actions, b"").len(),
        1,
        "activating sole Custom font… row must emit set_font_family([]) exactly once"
    );
    assert!(
        sent_actions
            .borrow()
            .contains(&surface_action(b"custom_font_focus", 1))
    );

    // 14. Regression: hiding onboarding while font_size_entry holds uncommitted text must not emit set_font_size or custom_font_focus.
    let size_entry = find_entry_by_class(&root, "minga-onboarding-stepper-entry");
    size_entry.grab_focus();
    flush_events();
    assert!(window_focus_inside(&window, &size_entry));
    EditableExt::set_text(&size_entry, "99");
    flush_events();

    sent_actions.borrow_mut().clear();
    let mut hidden_payload = build_payload(
        1,
        b"",
        sample_appearance(13, 1, 0, b"", OnboardingCustomFontStatus::Empty, b""),
    );
    hidden_payload.visible = 0;
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &latte.roles,
        hidden_payload,
    );
    surface.present(&chrome);
    flush_events();

    assert!(!surface.owns_input());
    assert!(!surface.focus_inside());
    assert!(
        sent_actions.borrow().iter().all(|a| !matches!(
            a,
            GuiAction::SurfaceAction { action_id, .. }
                if action_id == b"set_font_size" || action_id == b"custom_font_focus"
        )),
        "hiding onboarding must not commit uncommitted font size or emit focus-leave actions: {:?}",
        sent_actions.borrow()
    );

    // 15. Regression: cancelling a custom font draft and reopening on a named font must not reveal the old draft text when choosing Custom font….
    let reopen_custom = build_payload(
        1,
        b"",
        sample_appearance(13, 1, 1, b"", OnboardingCustomFontStatus::Empty, b""),
    );
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &latte.roles,
        reopen_custom,
    );
    surface.present(&chrome);
    flush_events();
    custom_entry.grab_focus();
    flush_events();
    assert!(window_focus_inside(&window, &custom_entry));
    EditableExt::set_text(&custom_entry, "Old Cancelled Font");
    flush_events();
    assert_eq!(custom_entry.text().as_str(), "Old Cancelled Font");

    let mut cancel_hide = build_payload(
        1,
        b"",
        sample_appearance(
            13,
            1,
            1,
            b"Old Cancelled Font",
            OnboardingCustomFontStatus::Empty,
            b"",
        ),
    );
    cancel_hide.visible = 0;
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &latte.roles,
        cancel_hide,
    );
    surface.present(&chrome);
    flush_events();
    assert!(!surface.owns_input());

    let named_reopen = build_payload(
        1,
        b"",
        sample_appearance(13, 1, 0, b"", OnboardingCustomFontStatus::Empty, b""),
    );
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &latte.roles,
        named_reopen,
    );
    surface.present(&chrome);
    flush_events();
    assert!(!WidgetExt::is_visible(&custom_entry));
    assert_eq!(dropdown.selected(), 0);

    sent_actions.borrow_mut().clear();
    let custom_idx = dropdown_labels(&dropdown)
        .iter()
        .position(|l| l == "Custom font…")
        .expect("Custom font… item in dropdown") as u32;
    activate_dropdown_row(&dropdown, custom_idx);
    let seq_reopen_custom = last_font_selection_seq(&sent_actions, b"");
    assert!(WidgetExt::is_visible(&custom_entry));
    assert!(window_focus_inside(&window, &custom_entry));
    assert_eq!(
        custom_entry.text().as_str(),
        "",
        "reopening on a named font and choosing Custom must seed empty text instead of the cancelled draft"
    );

    let mut fresh_custom_reply = build_payload(
        1,
        b"",
        sample_appearance(13, 1, 1, b"", OnboardingCustomFontStatus::Empty, b""),
    );
    fresh_custom_reply.font_selection_seq = seq_reopen_custom;
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &latte.roles,
        fresh_custom_reply,
    );
    surface.present(&chrome);
    flush_events();
    assert_eq!(custom_entry.text().as_str(), "");
    assert!(window_focus_inside(&window, &custom_entry));

    // 10. Step 3 AI and models: Apple Intelligence omitted, plugins/restart hint, OAuth waiting,
    //     Save key disabled while empty, gateway collapsed with existing guidance, truthful footnote.
    let ai_waiting = sample_ai_section();
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_step3_payload(ai_waiting, OnboardingFinishResult::default()),
    );
    surface.present(&chrome);
    settle(&window);

    let ai_labels = visible_labels(&root);
    assert!(
        ai_labels
            .iter()
            .all(|l| !l.label().as_str().contains("Apple Intelligence")),
        "Apple Intelligence row must be completely omitted on Linux GTK4"
    );
    assert!(
        ai_labels
            .iter()
            .any(|l| l.label().as_str().contains("claude detected")),
        "detected CLI badge must render"
    );
    assert!(
        ai_labels
            .iter()
            .any(|l| l.label().as_str().contains("Saved for next launch")),
        "ADR-0003 next-launch restart hint must render for changed plugins"
    );
    assert!(
        ai_labels
            .iter()
            .any(|l| l.label().as_str().contains("Waiting for browser sign-in")),
        "OAuth waiting status must render"
    );
    assert!(
        ai_labels
            .iter()
            .any(|l| l.label().as_str().contains("credentials.json")
                && l.label().as_str().contains("oauth.json")),
        "config preview footnote must name both credentials.json and oauth.json"
    );
    assert!(
        ai_labels
            .iter()
            .any(|l| l.label().as_str().contains("config.exs")
                && l.label().as_str().contains("/model")),
        "existing gateway guidance must point to config.exs and /model even while collapsed"
    );

    let save_key_btn = find_button_by_label(&root, "Save key");
    assert!(
        !save_key_btn.is_sensitive(),
        "Save key must be disabled while PasswordEntry is empty"
    );
    let api_pw = find_password_entry_by_placeholder(&root, "API key");
    EditableExt::set_text(&api_pw, "sk-ant-demo-secret");
    flush_events();
    assert!(
        save_key_btn.is_sensitive(),
        "Save key must enable when PasswordEntry has text"
    );

    // Focus isolation on PasswordEntry: shortcuts pass through; Esc blurs without cancelling.
    api_pw.grab_focus();
    flush_events();
    sent_actions.borrow_mut().clear();
    assert_eq!(
        surface.route_key_press(gdk::Key::j, gdk::ModifierType::empty()),
        Some(glib::Propagation::Proceed)
    );
    assert_eq!(
        surface.route_key_press(gdk::Key::BackSpace, gdk::ModifierType::empty()),
        Some(glib::Propagation::Proceed)
    );
    assert_eq!(
        surface.route_key_press(gdk::Key::g, gdk::ModifierType::CONTROL_MASK),
        Some(glib::Propagation::Proceed)
    );
    assert!(
        sent_actions.borrow().is_empty(),
        "wizard shortcuts must not fire while PasswordEntry holds focus"
    );
    assert_eq!(
        surface.route_key_press(gdk::Key::Escape, gdk::ModifierType::empty()),
        Some(glib::Propagation::Stop)
    );
    assert!(
        sent_actions
            .borrow()
            .contains(&GuiAction::OnboardingAiInputFocus { focused: false }),
        "Esc inside PasswordEntry emits blur focus intent without cancelling wizard"
    );
    assert!(
        !sent_actions.borrow().iter().any(|a| matches!(
            a,
            GuiAction::SurfaceAction { action_id, .. } if action_id == b"skip" || action_id == b"cancel"
        )),
        "first Esc inside PasswordEntry must not dismiss onboarding"
    );

    // Submitting Save key sends write-only action and clears local PasswordEntry.
    sent_actions.borrow_mut().clear();
    save_key_btn.emit_clicked();
    flush_events();
    assert!(
        sent_actions
            .borrow()
            .contains(&GuiAction::OnboardingApiKeySave {
                provider_id: b"anthropic".to_vec(),
                api_key: b"sk-ant-demo-secret".to_vec(),
            }),
        "Save key must emit write-only OnboardingApiKeySave"
    );
    assert!(
        api_pw.text().is_empty(),
        "PasswordEntry must clear immediately after Save key"
    );
    assert!(!save_key_btn.is_sensitive());

    // Tab and Shift+Tab always proceed for keyboard traversal.
    assert_eq!(
        surface.route_key_press(gdk::Key::Tab, gdk::ModifierType::empty()),
        Some(glib::Propagation::Proceed)
    );
    assert_eq!(
        surface.route_key_press(gdk::Key::ISO_Left_Tab, gdk::ModifierType::SHIFT_MASK),
        Some(glib::Propagation::Proceed)
    );

    let gateway_disclosure = find_visible_button_by_class_and_text(
        &root,
        "minga-onboarding-ai-gateway-toggle",
        "Add a company gateway",
    );
    // Checked gui_action.surface_action.onboarding_gateway_expand.
    click_checked_button(
        &gateway_disclosure,
        &click_packets,
        b"\x07\x89\xc2\0\0\0\0\0\0\0\x01\x14set_gateway_expanded\0\0\0\0\0\0\0\x01",
    );

    // OAuth action button preserves keyboard focus across Sign in -> Waiting (Cancel) -> Failed (Retry sign-in).
    let mut ai_oauth_idle = sample_ai_section();
    ai_oauth_idle.oauth = OnboardingOauthState {
        status: OnboardingOauthStatus::Idle,
        error: Vec::new(),
        status_label: b"Not connected".to_vec(),
        action_label: b"Sign in".to_vec(),
    };
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_step3_payload(ai_oauth_idle.clone(), OnboardingFinishResult::default()),
    );
    surface.present(&chrome);
    settle(&window);
    let sign_in_btn = find_button_by_label(&root, "Sign in");
    sign_in_btn.grab_focus();
    flush_events();
    assert!(window_focus_inside(&window, &sign_in_btn));
    sent_actions.borrow_mut().clear();
    assert!(sign_in_btn.activate());
    wait_for_action(&sent_actions, &GuiAction::OnboardingOauthStart);

    let mut ai_oauth_waiting = ai_oauth_idle.clone();
    ai_oauth_waiting.oauth = OnboardingOauthState {
        status: OnboardingOauthStatus::Waiting,
        error: Vec::new(),
        status_label: b"Waiting for browser sign-in\xe2\x80\xa6".to_vec(),
        action_label: b"Cancel".to_vec(),
    };
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_step3_payload(ai_oauth_waiting, OnboardingFinishResult::default()),
    );
    surface.present(&chrome);
    flush_events();
    let cancel_oauth_btn = find_button_by_label(&root, "Cancel");
    assert!(
        window_focus_inside(&window, &cancel_oauth_btn),
        "activating Sign in must keep focus on Cancel in Waiting state"
    );

    let mut ai_oauth_failed = ai_oauth_idle;
    ai_oauth_failed.oauth = OnboardingOauthState {
        status: OnboardingOauthStatus::Failed,
        error: b"Browser sign-in timed out. Try again.".to_vec(),
        status_label: b"Sign-in failed".to_vec(),
        action_label: b"Retry sign-in".to_vec(),
    };
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_step3_payload(ai_oauth_failed, OnboardingFinishResult::default()),
    );
    surface.present(&chrome);
    flush_events();
    let retry_oauth_focus_btn = find_button_by_label(&root, "Retry sign-in");
    assert!(
        window_focus_inside(&window, &retry_oauth_focus_btn),
        "transitioning Waiting -> Failed must keep focus on Retry sign-in"
    );

    // 11. OAuth failed banner + Retry sign-in; Gateway verifying & failed + local token submission.
    let mut ai_failed = sample_ai_section();
    ai_failed.oauth = OnboardingOauthState {
        status: OnboardingOauthStatus::Failed,
        error: b"Browser sign-in timed out. Try again.".to_vec(),
        status_label: b"Sign-in failed".to_vec(),
        action_label: b"Retry sign-in".to_vec(),
    };
    ai_failed.gateway.expanded = 1;
    ai_failed.gateway.name = b"acme".to_vec();
    ai_failed.gateway.base_url = b"https://llm.acme.internal/v1".to_vec();
    ai_failed.gateway.verify_status = OnboardingGatewayVerifyStatus::Verifying;
    ai_failed.gateway.can_verify = 0;

    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_step3_payload(ai_failed.clone(), OnboardingFinishResult::default()),
    );
    surface.present(&chrome);
    settle(&window);

    let verifying_labels = visible_labels(&root);
    assert!(
        verifying_labels
            .iter()
            .any(|l| l.label().as_str().contains("Browser sign-in timed out")),
        "OAuth failure banner must render inline"
    );
    assert!(
        verifying_labels.iter().any(|l| l
            .label()
            .as_str()
            .contains("GET https://llm.acme.internal/v1/models")),
        "gateway verifying progress URL must render"
    );

    let retry_oauth_btn = find_button_by_label(&root, "Retry sign-in");
    sent_actions.borrow_mut().clear();
    retry_oauth_btn.emit_clicked();
    assert!(
        sent_actions
            .borrow()
            .contains(&GuiAction::OnboardingOauthStart),
        "Retry sign-in must start a fresh OAuth attempt"
    );

    // Focus isolation on gateway Entry.
    let gw_name_entry = find_entry_by_placeholder(&root, "work");
    gw_name_entry.grab_focus();
    flush_events();
    assert_eq!(
        surface.route_key_press(gdk::Key::j, gdk::ModifierType::empty()),
        Some(glib::Propagation::Proceed)
    );
    surface.route_key_press(gdk::Key::Escape, gdk::ModifierType::empty());

    // Gateway failed + Retry verify submits local bearer token immediately before Verify.
    ai_failed.gateway.verify_status = OnboardingGatewayVerifyStatus::Failed;
    ai_failed.gateway.verify_error = b"HTTPS required for bearer token.".to_vec();
    ai_failed.gateway.can_verify = 1;
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_step3_payload(ai_failed.clone(), OnboardingFinishResult::default()),
    );
    surface.present(&chrome);
    settle(&window);

    assert!(
        visible_labels(&root)
            .iter()
            .any(|l| l.label().as_str().contains("HTTPS required")),
        "gateway failure error banner must render"
    );
    let gw_token_pw = find_password_entry_by_placeholder(&root, "Bearer token");
    let retry_verify_btn = all_widgets(&root)
        .into_iter()
        .filter_map(|w| w.downcast::<gtk::Button>().ok())
        .find(|btn| {
            btn.child().is_some_and(|c| {
                visible_labels(&c)
                    .iter()
                    .any(|l| l.label().as_str() == "Retry verify")
            })
        })
        .expect("Retry verify button exists");
    // Verify button starts disabled with empty token + has_token == 0, enables on paste, and submits cleanly.
    assert!(
        !retry_verify_btn.is_sensitive(),
        "Verify must stay disabled when local token is empty and has_token == 0"
    );
    EditableExt::set_text(&gw_token_pw, "draft-bearer-tok");
    flush_events();
    assert!(
        retry_verify_btn.is_sensitive(),
        "Verify must enable immediately when a local token is entered"
    );

    sent_actions.borrow_mut().clear();
    retry_verify_btn.emit_clicked();
    assert_eq!(
        *sent_actions.borrow(),
        vec![
            GuiAction::OnboardingGatewayUpdate(OnboardingGatewayUpdate::SetToken {
                token: b"draft-bearer-tok".to_vec(),
            }),
            GuiAction::OnboardingGatewayVerify,
        ],
        "local gateway token must be sent immediately before verify"
    );
    assert!(gw_token_pw.text().is_empty());

    // Editing gateway URL clears any staged local bearer token.
    EditableExt::set_text(&gw_token_pw, "stale-url-token");
    flush_events();
    let gw_url_entry = find_entry_by_placeholder(&root, "https://");
    EditableExt::set_text(&gw_url_entry, "https://other.acme.internal/v1");
    flush_events();
    assert!(
        gw_token_pw.text().is_empty(),
        "changing gateway URL must clear staged local bearer token"
    );

    // 12. Gateway verified state shows discovered model toggle & manual model settings,
    //     and preserves keyboard focus across plugin and model toggle frame updates.
    let mut ai_verified = ai_failed.clone();
    ai_verified.gateway.base_url = b"https://other.acme.internal/v1".to_vec();
    ai_verified.gateway.verify_status = OnboardingGatewayVerifyStatus::Verified;
    ai_verified.gateway.verify_error = Vec::new();
    ai_verified.gateway.discovered_models = vec![OnboardingGatewayModel {
        id: b"llama-3.3-70b".to_vec(),
        selected: 1,
        tools: 1,
        context_window: 131_072,
        max_output: 16_384,
    }];
    ai_verified.gateway.manual_models = vec![OnboardingGatewayModel {
        id: b"custom-coder".to_vec(),
        selected: 1,
        tools: 0,
        context_window: 64_000,
        max_output: 8_192,
    }];
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_step3_payload(ai_verified.clone(), OnboardingFinishResult::default()),
    );
    surface.present(&chrome);
    settle(&window);
    let verified_labels = visible_labels(&root);
    assert!(
        verified_labels
            .iter()
            .any(|l| l.label().as_str().contains("llama-3.3-70b")),
        "discovered gateway model must render"
    );
    assert!(
        verified_labels
            .iter()
            .any(|l| l.label().as_str().contains("custom-coder")),
        "manual gateway model must render"
    );

    // The expanded card emits the checked onboarding_gateway_collapse, not an update or Verify.
    click_checked_button(
        &gateway_disclosure,
        &click_packets,
        b"\x07\x89\xc2\0\0\0\0\0\0\0\x01\x14set_gateway_expanded\0\0\0\0\0\0\0\0",
    );

    // A native activation emits the deselection before the committed update that preserves focus.
    let claude_btn = find_button_by_label(&root, "Added");
    claude_btn.grab_focus();
    flush_events();
    assert_eq!(
        surface.route_key_press(gdk::Key::space, gdk::ModifierType::empty()),
        Some(glib::Propagation::Proceed)
    );
    // Checked gui_action.surface_action_payload.onboarding_ai_plugin_deselect.
    click_checked_button(
        &claude_btn,
        &click_packets,
        b"\x07\x8a\xc2\0\0\0\0\0\0\0\x01\x16set_ai_plugin_selected\
          \0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\x0dclaude_bridge",
    );
    let mut ai_plugin_toggled = ai_verified.clone();
    ai_plugin_toggled.plugins[0].selected = 0;
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_step3_payload(ai_plugin_toggled, OnboardingFinishResult::default()),
    );
    surface.present(&chrome);
    flush_events();
    let claude_btn_after = find_button_by_label(&root, "+ Add");
    assert!(
        claude_btn_after.has_focus() || claude_btn_after.is_focus(),
        "focus must remain on plugin toggle button after BEAM confirms update"
    );
    // Checked gui_action.surface_action_payload.onboarding_ai_plugin_select.
    click_checked_button(
        &claude_btn_after,
        &click_packets,
        b"\x07\x8a\xc2\0\0\0\0\0\0\0\x01\x16set_ai_plugin_selected\
          \0\0\0\0\0\0\0\x01\0\0\0\0\0\0\0\0\0\x0dclaude_bridge",
    );
    assert_eq!(
        surface.route_key_press(gdk::Key::Tab, gdk::ModifierType::empty()),
        Some(glib::Propagation::Proceed)
    );

    // Focus preservation on discovered-model toggle (Space -> BEAM confirms frame update -> focus stays -> Tab proceeds).
    let find_model_btn = || {
        all_widgets(&root)
            .into_iter()
            .filter_map(|w| w.downcast::<gtk::Button>().ok())
            .find(|btn| {
                btn.has_css_class("minga-onboarding-ai-model-row")
                    && btn.child().is_some_and(|c| {
                        visible_labels(&c)
                            .iter()
                            .any(|l| l.label().as_str() == "llama-3.3-70b")
                    })
            })
            .expect("llama-3.3-70b model button exists")
    };
    let model_btn = find_model_btn();
    model_btn.grab_focus();
    flush_events();
    assert_eq!(
        surface.route_key_press(gdk::Key::space, gdk::ModifierType::empty()),
        Some(glib::Propagation::Proceed)
    );
    let mut ai_model_toggled = ai_verified;
    ai_model_toggled.gateway.discovered_models[0].selected = 0;
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_step3_payload(ai_model_toggled, OnboardingFinishResult::default()),
    );
    surface.present(&chrome);
    flush_events();
    let model_btn_after = find_model_btn();
    assert!(
        model_btn_after.has_focus() || model_btn_after.is_focus(),
        "focus must remain on discovered-model toggle button after BEAM confirms update"
    );
    assert_eq!(
        surface.route_key_press(gdk::Key::Tab, gdk::ModifierType::empty()),
        Some(glib::Propagation::Proceed)
    );

    // 13. Copy button swaps to `Copied ✓` in `done` green class and reverts after 1.5 s.
    let copy_btn = find_button_by_label(&root, "Copy");
    copy_btn.emit_clicked();
    flush_events();
    assert_eq!(copy_btn.label().as_deref(), Some("Copied \u{2713}"));
    assert!(copy_btn.has_css_class("minga-onboarding-copy-copied"));
    let revert_deadline = Instant::now() + Duration::from_secs(3);
    let context = glib::MainContext::default();
    while copy_btn.label().as_deref() == Some("Copied \u{2713}") {
        assert!(
            Instant::now() < revert_deadline,
            "Copy button must revert from Copied ✓ after 1.5 s"
        );
        context.iteration(true);
    }
    assert_eq!(copy_btn.label().as_deref(), Some("Copy"));
    assert!(!copy_btn.has_css_class("minga-onboarding-copy-copied"));

    // 14. Three-step Finish states: restart pending (saved_for_next_launch) and failed save.
    let finish_restart = OnboardingFinishResult {
        phase: OnboardingFinishPhase::Completed,
        apply_outcome: OnboardingApplyOutcome::SavedForNextLaunch,
        status_text: b"Setup saved for next launch".to_vec(),
        restart_summary: b"Restart Minga to load Claude Code.".to_vec(),
        can_open_home: 1,
        ..OnboardingFinishResult::default()
    };
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_step3_payload(ai_failed.clone(), finish_restart),
    );
    surface.present(&chrome);
    settle(&window);
    assert!(
        visible_labels(&root).iter().any(|l| l
            .label()
            .as_str()
            .contains("Restart Minga to load Claude Code")),
        "saved_for_next_launch restart summary must render"
    );

    let finish_failed = OnboardingFinishResult {
        phase: OnboardingFinishPhase::Failed,
        apply_outcome: OnboardingApplyOutcome::Pending,
        status_text: b"Could not save setup".to_vec(),
        recovery_text: b"Permission denied writing config.exs".to_vec(),
        can_retry: 1,
        can_open_home: 0,
        can_continue_to_home: 0,
        ..OnboardingFinishResult::default()
    };
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_step3_payload(ai_failed.clone(), finish_failed),
    );
    surface.present(&chrome);
    settle(&window);
    let failed_labels = visible_labels(&root);
    assert!(
        failed_labels.iter().any(|l| l
            .label()
            .as_str()
            .contains("Permission denied writing config.exs")),
        "failed Finish recovery text must render"
    );
    let retry_btn = find_button_by_label(&root, "Retry failed");
    assert!(retry_btn.is_visible());
    sent_actions.borrow_mut().clear();
    retry_btn.emit_clicked();
    assert!(
        sent_actions
            .borrow()
            .contains(&surface_action(b"retry_failed", 0)),
        "Retry failed button emits the checked onboarding action"
    );
    assert!(
        !find_button_by_label(&root, "Open Home").is_visible(),
        "Open Home must remain hidden when save failed"
    );

    // 15. Closing/hiding onboarding clears both unsubmitted password entries before reopen.
    EditableExt::set_text(&api_pw, "unsubmitted-api-key");
    EditableExt::set_text(&gw_token_pw, "unsubmitted-gw-token");
    flush_events();
    let hidden_payload = GuiOnboarding {
        visible: 0,
        ..GuiOnboarding::default()
    };
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        hidden_payload,
    );
    surface.present(&chrome);
    flush_events();
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_step3_payload(ai_failed, OnboardingFinishResult::default()),
    );
    surface.present(&chrome);
    flush_events();
    assert!(
        api_pw.text().is_empty(),
        "closing and reopening onboarding must clear unsubmitted API key"
    );
    assert!(
        gw_token_pw.text().is_empty(),
        "closing and reopening onboarding must clear unsubmitted gateway bearer token"
    );

    // 16. Step 4 Integrations: 4-step shell, segmented MCP mode control, 0-detected file-backed vs
    //     CLI-backed harness rows, detected dot, SSH entry focus isolation, invalid/duplicate errors,
    //     distinct port-aware chips, live config.exs Twist preview, < 840 px collapse, Tab/Shift+Tab,
    //     and Finish restart-pending + partial harness failure states.
    window.set_default_size(1160, 820);
    let zero_detected_harnesses = vec![
        OnboardingMcpHarness {
            id: b"claude".to_vec(),
            label: b"Claude Code".to_vec(),
            detected: 0,
            selectable: 0,
            selected: 0,
            install_hint:
                b"Install the Claude Code CLI (claude on PATH) to enable automatic MCP setup."
                    .to_vec(),
            result: OnboardingMcpHarnessResult::None,
            result_detail: Vec::new(),
        },
        OnboardingMcpHarness {
            id: b"antigravity".to_vec(),
            label: b"Antigravity".to_vec(),
            detected: 0,
            selectable: 1,
            selected: 0,
            install_hint: Vec::new(),
            result: OnboardingMcpHarnessResult::None,
            result_detail: Vec::new(),
        },
        OnboardingMcpHarness {
            id: b"codex".to_vec(),
            label: b"Codex".to_vec(),
            detected: 0,
            selectable: 0,
            selected: 0,
            install_hint: b"Install the Codex CLI (codex on PATH) to enable automatic MCP setup."
                .to_vec(),
            result: OnboardingMcpHarnessResult::None,
            result_detail: Vec::new(),
        },
        OnboardingMcpHarness {
            id: b"cursor".to_vec(),
            label: b"Cursor".to_vec(),
            detected: 0,
            selectable: 1,
            selected: 0,
            install_hint: Vec::new(),
            result: OnboardingMcpHarnessResult::None,
            result_detail: Vec::new(),
        },
    ];
    let int_zero = OnboardingIntegrationsSection {
        mcp_mode: OnboardingMcpMode::ReadOnly,
        mcp_summary:
            b"Agents can inspect open buffers, diagnostics, and project files in read-only mode."
                .to_vec(),
        harnesses: zero_detected_harnesses,
        remote_hosts: Vec::new(),
        remote_draft: Vec::new(),
        can_add_remote: 0,
        remote_error: Vec::new(),
    };
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_step4_payload(int_zero.clone(), OnboardingFinishResult::default()),
    );
    surface.present(&chrome);
    settle(&window);

    let int_labels = visible_labels(&root);
    assert!(
        int_labels
            .iter()
            .any(|l| l.label().as_str() == ":mcp_server"),
        "Step 4 must display :mcp_server tag"
    );
    assert!(
        int_labels
            .iter()
            .any(|l| l.label().as_str() == "minga remote setup"),
        "Step 4 must display minga remote setup tag"
    );
    assert!(
        int_labels
            .iter()
            .any(|l| l.label().as_str() == "Auto-register (0 detected):"),
        "0-detected harness count label must render"
    );
    assert!(
        int_labels
            .iter()
            .any(|l| l.label().as_str().contains("read-only mode")),
        "BEAM plain-English MCP summary must render"
    );
    assert!(
        int_labels
            .iter()
            .any(|l| l.label().as_str()
                == "Install claude or codex on PATH to enable auto-register."),
        "compact single footnote must render beneath inline harness row without backticks"
    );
    assert_eq!(
        find_buttons_by_class(&root, "minga-onboarding-integrations-harness-btn").len(),
        2,
        "only file-backed undetected harnesses (Antigravity, Cursor) may be selectable"
    );
    let unavailable_rows: Vec<gtk::Widget> = all_widgets(&root)
        .into_iter()
        .filter(|w| w.has_css_class("minga-onboarding-integrations-harness-unavailable"))
        .collect();
    assert_eq!(
        unavailable_rows.len(),
        2,
        "CLI-backed undetected harnesses must render as non-selectable inline items"
    );
    assert!(
        unavailable_rows.iter().all(|w| {
            w.tooltip_text()
                .is_some_and(|t| t.as_str().contains("on PATH") && !t.as_str().contains('`'))
        }),
        "unavailable inline items must expose plain-text install hint tooltips without backticks"
    );
    let harness_btns = find_buttons_by_class(&root, "minga-onboarding-integrations-harness-btn");
    for btn in &harness_btns {
        assert_eq!(btn.accessible_role(), gtk::AccessibleRole::Checkbox);
        let dots = all_widgets(btn.upcast_ref())
            .into_iter()
            .filter(|w| w.has_css_class("minga-onboarding-ai-chip-dot"))
            .count();
        assert_eq!(
            dots, 0,
            "undetected file-backed harness rows must not display a done dot"
        );
    }

    // Live config.exs Twist preview highlights Step 4 :mcp_server lines.
    assert!(
        all_widgets(&root)
            .iter()
            .any(|w| { w.is_visible() && w.has_css_class("minga-onboarding-code-row-active") }),
        "Step 4 config.exs preview must highlight :mcp_server lines"
    );
    assert!(
        all_widgets(&root)
            .iter()
            .any(|w| { w.is_visible() && w.has_css_class("minga-onboarding-line-num-active") }),
        "Step 4 config.exs preview must mark active Twist line numbers"
    );

    // Segmented control: Off | Read-only | Sessions emits set_mcp_server (0/1/2) and preserves focus.
    let seg_off = find_button_by_label(&root, "Off");
    let seg_ro = find_button_by_label(&root, "Read-only");
    let seg_sessions = find_button_by_label(&root, "Sessions");
    assert!(seg_ro.has_css_class("minga-onboarding-integrations-seg-active"));
    assert!(!seg_off.has_css_class("minga-onboarding-integrations-seg-active"));
    assert!(!seg_sessions.has_css_class("minga-onboarding-integrations-seg-active"));
    seg_sessions.grab_focus();
    flush_events();
    sent_actions.borrow_mut().clear();
    assert!(seg_sessions.activate());
    wait_for_action(&sent_actions, &surface_action(b"set_mcp_server", 2));

    let mut int_sessions = int_zero.clone();
    int_sessions.mcp_mode = OnboardingMcpMode::Sessions;
    int_sessions.mcp_summary =
        b"Agents can read open buffers and manage editor sessions over local MCP.".to_vec();
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_step4_payload(int_sessions, OnboardingFinishResult::default()),
    );
    surface.present(&chrome);
    flush_events();
    assert!(seg_sessions.has_css_class("minga-onboarding-integrations-seg-active"));
    assert!(window_focus_inside(&window, &seg_sessions));

    // Toggle file-backed undetected harness and verify detected dot when BEAM marks harnesses detected.
    let cursor_btn = find_buttons_by_class(&root, "minga-onboarding-integrations-harness-btn")
        .into_iter()
        .find(|b| button_has_text(b, "Cursor"))
        .expect("Cursor harness button");
    sent_actions.borrow_mut().clear();
    assert!(cursor_btn.activate());
    wait_for_action(
        &sent_actions,
        &surface_payload(b"toggle_mcp_harness", 0, b"cursor"),
    );

    let mut int_detected = int_zero.clone();
    int_detected.harnesses[0].detected = 1;
    int_detected.harnesses[0].selectable = 1;
    int_detected.harnesses[0].install_hint = Vec::new();
    int_detected.harnesses[3].detected = 1;
    int_detected.harnesses[3].selected = 1;
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_step4_payload(int_detected, OnboardingFinishResult::default()),
    );
    surface.present(&chrome);
    flush_events();
    assert!(
        visible_labels(&root)
            .iter()
            .any(|l| l.label().as_str() == "Auto-register (2 detected):"),
        "detected count must update from BEAM payload"
    );
    let cursor_btn_detected =
        find_buttons_by_class(&root, "minga-onboarding-integrations-harness-btn")
            .into_iter()
            .find(|b| button_has_text(b, "Cursor"))
            .expect("Cursor harness button after detect");
    assert!(cursor_btn_detected.has_css_class("minga-onboarding-integrations-harness-selected"));
    let detected_dots = all_widgets(cursor_btn_detected.upcast_ref())
        .into_iter()
        .filter(|w| w.has_css_class("minga-onboarding-ai-chip-dot"))
        .count();
    assert_eq!(detected_dots, 1, "detected harness row must show done dot");

    // Remote headless servers: SSH entry focus isolation, disabled + Add server, invalid/duplicate errors.
    let add_server_btn = find_button_by_label(&root, "+ Add server");
    assert!(
        !add_server_btn.is_sensitive(),
        "+ Add server must stay disabled when can_add_remote is 0"
    );
    let ssh_entry = find_entry_by_placeholder(&root, "user@devbox");
    ssh_entry.grab_focus();
    flush_events();
    sent_actions.borrow_mut().clear();
    assert_eq!(
        surface.route_key_press(gdk::Key::j, gdk::ModifierType::empty()),
        Some(glib::Propagation::Proceed)
    );
    assert_eq!(
        surface.route_key_press(gdk::Key::k, gdk::ModifierType::empty()),
        Some(glib::Propagation::Proceed)
    );
    assert_eq!(
        surface.route_key_press(gdk::Key::BackSpace, gdk::ModifierType::empty()),
        Some(glib::Propagation::Proceed)
    );
    assert_eq!(
        surface.route_key_press(gdk::Key::g, gdk::ModifierType::CONTROL_MASK),
        Some(glib::Propagation::Proceed)
    );
    assert!(
        sent_actions.borrow().is_empty(),
        "wizard shortcuts must bypass focused SSH host entry"
    );
    assert_eq!(
        surface.route_key_press(gdk::Key::Escape, gdk::ModifierType::empty()),
        Some(glib::Propagation::Stop)
    );
    assert!(
        sent_actions
            .borrow()
            .contains(&surface_action(b"remote_host_focus", 0)),
        "Esc inside SSH entry blurs without cancelling onboarding"
    );
    assert!(
        !sent_actions.borrow().iter().any(|a| matches!(
            a,
            GuiAction::SurfaceAction { action_id, .. } if action_id == b"skip" || action_id == b"cancel"
        )),
        "Esc inside SSH entry must not dismiss onboarding"
    );

    // Invalid SSH target error rendering.
    let mut int_invalid = int_zero.clone();
    int_invalid.remote_draft = b"not a valid host!!".to_vec();
    int_invalid.can_add_remote = 0;
    int_invalid.remote_error =
        b"Enter a valid SSH target like user@devbox or user@host.tailnet.".to_vec();
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_step4_payload(int_invalid, OnboardingFinishResult::default()),
    );
    surface.present(&chrome);
    flush_events();
    assert!(ssh_entry.has_css_class("minga-onboarding-integrations-entry-error"));
    assert!(!add_server_btn.is_sensitive());
    assert!(
        visible_labels(&root)
            .iter()
            .any(|l| l.label().as_str().contains("Enter a valid SSH target")),
        "invalid SSH inline error must render"
    );

    // Duplicate SSH target error rendering + distinct port-aware chips (`dev@box`, `dev@box:22`, `dev@box:2222`).
    let distinct_hosts = vec![
        OnboardingRemoteHost {
            id: b"dev@box".to_vec(),
            display: b"dev@box".to_vec(),
            host: b"box".to_vec(),
            user: b"dev".to_vec(),
            has_port: 0,
            port: 0,
        },
        OnboardingRemoteHost {
            id: b"dev@box:22".to_vec(),
            display: b"dev@box:22".to_vec(),
            host: b"box".to_vec(),
            user: b"dev".to_vec(),
            has_port: 1,
            port: 22,
        },
        OnboardingRemoteHost {
            id: b"dev@box:2222".to_vec(),
            display: b"dev@box:2222".to_vec(),
            host: b"box".to_vec(),
            user: b"dev".to_vec(),
            has_port: 1,
            port: 2222,
        },
    ];
    let mut int_hosts = int_zero.clone();
    int_hosts.remote_hosts = distinct_hosts.clone();
    int_hosts.remote_draft = b"dev@box:22".to_vec();
    int_hosts.can_add_remote = 0;
    int_hosts.remote_error = b"Server dev@box:22 is already added.".to_vec();
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_step4_payload(int_hosts, OnboardingFinishResult::default()),
    );
    surface.present(&chrome);
    flush_events();
    let chip_labels = visible_labels(&root);
    for expected_id in ["dev@box", "dev@box:22", "dev@box:2222"] {
        assert!(
            chip_labels
                .iter()
                .any(|l| l.label().as_str() == expected_id),
            "chip `{expected_id}` must render distinctly"
        );
    }
    assert!(
        chip_labels
            .iter()
            .any(|l| l.label().as_str().contains("already added")),
        "duplicate SSH error must render inline"
    );

    // Valid draft enables + Add server and clicking emits remote_host_add; removing dev@box:22 sends exact ID.
    let mut int_valid = int_zero.clone();
    int_valid.remote_hosts = distinct_hosts;
    int_valid.remote_draft = b"ops@stage:2200".to_vec();
    int_valid.can_add_remote = 1;
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_step4_payload(int_valid.clone(), OnboardingFinishResult::default()),
    );
    surface.present(&chrome);
    flush_events();
    assert!(add_server_btn.is_sensitive());
    sent_actions.borrow_mut().clear();
    add_server_btn.emit_clicked();
    wait_for_action(&sent_actions, &surface_action(b"remote_host_add", 0));

    let int_grid = all_widgets(&root)
        .into_iter()
        .filter_map(|w| w.downcast::<gtk::Grid>().ok())
        .find(|g| {
            g.is_visible()
                && all_widgets(g.upcast_ref())
                    .iter()
                    .any(|w| w.has_css_class("minga-onboarding-integrations-segmented"))
        })
        .expect("visible Step 4 grid");

    let remove_btns: Vec<gtk::Button> =
        find_buttons_by_class(int_grid.upcast_ref(), "minga-onboarding-ai-chip-remove")
            .into_iter()
            .filter(|b| b.is_visible())
            .collect();
    assert_eq!(remove_btns.len(), 3);
    sent_actions.borrow_mut().clear();
    remove_btns[1].emit_clicked();
    wait_for_action(
        &sent_actions,
        &surface_payload(b"remote_host_remove", 0, b"dev@box:22"),
    );

    // Tab and Shift+Tab keyboard traversal across Step 4 controls.
    assert_eq!(
        surface.route_key_press(gdk::Key::Tab, gdk::ModifierType::empty()),
        Some(glib::Propagation::Proceed)
    );
    assert_eq!(
        surface.route_key_press(gdk::Key::ISO_Left_Tab, gdk::ModifierType::SHIFT_MASK),
        Some(glib::Propagation::Proceed)
    );
    seg_off.grab_focus();
    flush_events();
    assert!(window.child_focus(gtk::DirectionType::TabForward));
    flush_events();
    assert!(window_focus_inside(&window, &seg_ro));
    assert!(window.child_focus(gtk::DirectionType::TabBackward));
    flush_events();
    assert!(window_focus_inside(&window, &seg_off));

    // < 840 px collapses Step 4 7:5 grid to stacked single column.
    let int_left_w = int_grid.child_at(0, 0).expect("Step 4 left column");
    let int_right_w = int_grid.child_at(7, 0).expect("Step 4 right column");
    assert_eq!(
        int_grid.query_child(&int_left_w),
        (0, 0, 7, 1),
        "wide Step 4 left column (actual root width = {})",
        root.width()
    );
    assert_eq!(
        int_grid.query_child(&int_right_w),
        (7, 0, 5, 1),
        "wide Step 4 right column (actual root width = {})",
        root.width()
    );
    window.set_default_size(760, 820);
    settle(&window);
    assert_eq!(
        int_grid.query_child(&int_left_w),
        (0, 0, 12, 1),
        "collapsed Step 4 left column (actual root width = {})",
        root.width()
    );
    assert_eq!(
        int_grid.query_child(&int_right_w),
        (0, 1, 12, 1),
        "collapsed Step 4 right column (actual root width = {})",
        root.width()
    );
    window.set_default_size(1160, 820);
    settle(&window);

    // Pre-Save failure keeps MCP mode and harness edits editable.
    let finish_pre_save_failed = OnboardingFinishResult {
        phase: OnboardingFinishPhase::Failed,
        apply_outcome: OnboardingApplyOutcome::Pending,
        status_text: b"Save failed".to_vec(),
        recovery_text: b"Disk full".to_vec(),
        restart_summary: Vec::new(),
        can_retry: 1,
        can_open_home: 0,
        can_continue_to_home: 0,
    };
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_step4_payload(int_valid.clone(), finish_pre_save_failed),
    );
    surface.present(&chrome);
    flush_events();
    assert!(seg_off.is_sensitive());
    assert!(seg_ro.is_sensitive());
    assert!(seg_sessions.is_sensitive());
    for btn in find_buttons_by_class(
        int_grid.upcast_ref(),
        "minga-onboarding-integrations-harness-btn",
    ) {
        assert!(btn.is_sensitive());
    }

    // Step 4 controls become insensitive while Finish is running.
    let finish_running = OnboardingFinishResult {
        phase: OnboardingFinishPhase::Running,
        apply_outcome: OnboardingApplyOutcome::Pending,
        status_text: b"Saving setup...".to_vec(),
        ..OnboardingFinishResult::default()
    };
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_step4_payload(int_valid, finish_running),
    );
    surface.present(&chrome);
    flush_events();
    assert!(!seg_off.is_sensitive());
    assert!(!seg_ro.is_sensitive());
    assert!(!seg_sessions.is_sensitive());
    assert!(!ssh_entry.is_sensitive());
    assert!(!add_server_btn.is_sensitive());
    for btn in find_buttons_by_class(
        int_grid.upcast_ref(),
        "minga-onboarding-integrations-harness-btn",
    ) {
        assert!(!btn.is_sensitive());
    }
    for btn in find_buttons_by_class(int_grid.upcast_ref(), "minga-onboarding-ai-chip-remove") {
        assert!(!btn.is_sensitive());
    }

    // 4-step Finish with restart-pending mode and partial harness failure.
    let mut int_partial = int_zero;
    int_partial.harnesses[1].detected = 1;
    int_partial.harnesses[1].selected = 1;
    int_partial.harnesses[1].result = OnboardingMcpHarnessResult::Configured;
    int_partial.harnesses[1].result_detail = b"Updated ~/.gemini/antigravity/mcp.json".to_vec();
    int_partial.harnesses[3].detected = 1;
    int_partial.harnesses[3].selected = 1;
    int_partial.harnesses[3].result = OnboardingMcpHarnessResult::Failed;
    int_partial.harnesses[3].result_detail =
        b"Permission denied writing ~/.cursor/mcp.json".to_vec();
    let finish_partial = OnboardingFinishResult {
        phase: OnboardingFinishPhase::Failed,
        apply_outcome: OnboardingApplyOutcome::SavedForNextLaunch,
        status_text: b"Setup saved; 1 MCP harness failed".to_vec(),
        recovery_text: b"Fix permissions and retry failed harnesses.".to_vec(),
        restart_summary: b"MCP server remains off until restart; saved setting is read-only."
            .to_vec(),
        can_retry: 1,
        can_open_home: 0,
        can_continue_to_home: 1,
    };
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_step4_payload(int_partial, finish_partial),
    );
    surface.present(&chrome);
    settle(&window);

    let partial_labels = visible_labels(&root);
    assert!(
        partial_labels.iter().any(|l| l
            .label()
            .as_str()
            .contains("Setup saved; 1 MCP harness failed")),
        "overall Finish status text must render on 4-step shell"
    );
    assert!(
        partial_labels
            .iter()
            .any(|l| l.label().as_str().contains("remains off until restart")),
        "effective vs restart-pending summary must render"
    );
    assert!(
        partial_labels.iter().any(|l| l
            .label()
            .as_str()
            .contains("Updated ~/.gemini/antigravity/mcp.json")),
        "configured harness detail must render"
    );
    assert!(
        partial_labels.iter().any(|l| l
            .label()
            .as_str()
            .contains("Permission denied writing ~/.cursor/mcp.json")),
        "failed harness detail must render"
    );
    let retry_step4_btn = find_button_by_label(&root, "Retry failed");
    // Checked gui_action.surface_action.onboarding_retry_failed, offered off Extras.
    click_checked_button(
        &retry_step4_btn,
        &click_packets,
        b"\x07\x89\xc2\0\0\0\0\0\0\0\x01\x0cretry_failed\0\0\0\0\0\0\0\0",
    );

    let continue_home_btn = find_button_by_label(&root, "Continue to Home");
    assert!(continue_home_btn.is_visible());
    assert!(retry_step4_btn.is_sensitive());
    assert!(continue_home_btn.is_sensitive());
    // Post-Save outcome (SavedForNextLaunch) locks MCP mode and harness edits while keeping actions enabled.
    assert!(!seg_off.is_sensitive());
    assert!(!seg_ro.is_sensitive());
    assert!(!seg_sessions.is_sensitive());
    for btn in find_buttons_by_class(
        int_grid.upcast_ref(),
        "minga-onboarding-integrations-harness-btn",
    ) {
        assert!(!btn.is_sensitive());
    }
    // Checked gui_action.surface_action.onboarding_open_home, also used for Continue to Home.
    click_checked_button(
        &continue_home_btn,
        &click_packets,
        b"\x07\x89\xc2\0\0\0\0\0\0\0\x01\x09open_home\0\0\0\0\0\0\0\0",
    );

    // ── Step 5: Extras & live ON FINISH checklist (#6180) ──────────────────
    let base_extensions = vec![
        OnboardingExtensionOption {
            id: b"git_extended".to_vec(),
            label: b"GitExtended".to_vec(),
            recommended: 1,
            selected: 1,
            supports_hex: 0,
            supported_sources_note: b"Git only until a compatible Hex release is confirmed."
                .to_vec(),
        },
        OnboardingExtensionOption {
            id: b"org_mode".to_vec(),
            label: b"Org Mode".to_vec(),
            recommended: 0,
            selected: 0,
            supports_hex: 0,
            supported_sources_note: b"Git only until a compatible Hex release is confirmed."
                .to_vec(),
        },
        OnboardingExtensionOption {
            id: b"knowledge_graph".to_vec(),
            label: b"Knowledge Graph".to_vec(),
            recommended: 0,
            selected: 0,
            supports_hex: 0,
            supported_sources_note: b"Git only until a compatible Hex release is confirmed."
                .to_vec(),
        },
    ];

    // Initial Step 5 frame: preserved `:all` approval, missing `bubblewrap`, package-managed CLI,
    // Hex selected with unconfirmed Hex support, and pre-Finish pending checklist rows.
    let idle_pending_tasks = vec![
        OnboardingFinishTask {
            id: b"save_config".to_vec(),
            label: b"Save config.exs".to_vec(),
            status: OnboardingFinishTaskStatus::Pending,
            detail: Vec::new(),
        },
        OnboardingFinishTask {
            id: b"apply_config".to_vec(),
            label: b"Apply settings".to_vec(),
            status: OnboardingFinishTaskStatus::Pending,
            detail: Vec::new(),
        },
    ];
    let extras_initial = OnboardingExtrasSection {
        install_cli: 0,
        cli_already_installed: 1,
        cli_status_note: b"Already installed at /usr/bin/minga (package-managed).".to_vec(),
        approval_mode: OnboardingApprovalMode::AllPreserved,
        sandbox_enabled: 1,
        sandbox_available: 0,
        sandbox_status_note:
            b"Sandbox unavailable (bubblewrap/bwrap not found). Commands will run unconfined with a warning."
                .to_vec(),
        sandbox_tooltip:
            b"OS sandboxing confines agent shell commands using Seatbelt (sandbox-exec) on macOS or Bubblewrap (bwrap) on Linux."
                .to_vec(),
        extension_source: OnboardingExtensionSource::Hex,
        extensions: base_extensions.clone(),
        finish_tasks: idle_pending_tasks.clone(),
    };
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_step5_payload(extras_initial.clone(), OnboardingFinishResult::default()),
    );
    surface.present(&chrome);
    settle(&window);

    // Pre-Finish idle pending checklist rows render visibly with accessible ListItem labels.
    let idle_labels = visible_labels(&root);
    assert!(
        idle_labels
            .iter()
            .any(|l| l.label().as_str() == "ON FINISH"),
        "idle ON FINISH heading must render when pending tasks are present"
    );
    assert!(
        idle_labels
            .iter()
            .any(|l| l.label().as_str() == "Save config.exs"),
        "idle pending Save config.exs row must render before Finish starts"
    );
    let task_list_items: Vec<gtk::Box> = all_widgets(&root)
        .into_iter()
        .filter_map(|w| w.downcast::<gtk::Box>().ok())
        .filter(|b| {
            widget_tree_visible(b.upcast_ref())
                && b.accessible_role() == gtk::AccessibleRole::ListItem
        })
        .collect();
    assert_eq!(task_list_items.len(), 2);
    for item in &task_list_items {
        assert!(gtk::test_accessible_has_property(
            item,
            gtk::AccessibleProperty::Label
        ));
    }
    let a11y_pending =
        minga_gtk::surface::onboarding::finish_task_accessible_label(&idle_pending_tasks[0]);
    let a11y_done =
        minga_gtk::surface::onboarding::finish_task_accessible_label(&OnboardingFinishTask {
            status: OnboardingFinishTaskStatus::Done,
            ..idle_pending_tasks[0].clone()
        });
    let a11y_failed =
        minga_gtk::surface::onboarding::finish_task_accessible_label(&OnboardingFinishTask {
            status: OnboardingFinishTaskStatus::Failed,
            detail: b"Disk full".to_vec(),
            ..idle_pending_tasks[0].clone()
        });
    assert!(a11y_pending.contains("Pending"));
    assert!(a11y_done.contains("Done"));
    assert!(a11y_failed.contains("Failed") && a11y_failed.contains("Disk full"));
    assert_ne!(a11y_pending, a11y_done);
    assert_ne!(a11y_done, a11y_failed);

    // Zero raw backticks in visible Step 5 labels.
    let step5_labels = visible_labels(&root);
    for lbl in &step5_labels {
        assert!(
            !lbl.label().as_str().contains('`'),
            "Step 5 label must not contain raw backticks: {}",
            lbl.label()
        );
    }

    // 5-step shell renders `5 of 5` and package-managed CLI hides toggle button without overwrite offer.
    let step_bar = find_box_by_role(&root, gtk::AccessibleRole::TabList);
    assert_eq!(
        find_buttons_by_class(step_bar.upcast_ref(), "minga-onboarding-step-card").len(),
        5
    );
    let cli_btns: Vec<gtk::Button> =
        find_buttons_by_class(&root, "minga-onboarding-extras-check-btn")
            .into_iter()
            .filter(|b| b.is_visible() && b.accessible_role() == gtk::AccessibleRole::Checkbox)
            .collect();
    assert!(
        step5_labels
            .iter()
            .any(|l| l.label().as_str().contains("/usr/bin/minga")),
        "already-installed package CLI status must render"
    );
    assert!(
        step5_labels
            .iter()
            .any(|l| l.label().as_str() == "Installed"),
        "already-installed CLI badge must render"
    );
    assert_eq!(
        cli_btns.len(),
        4,
        "already-installed CLI must hide its overwrite checkbox (only OS Sandbox + 3 extensions remain)"
    );

    // Preserved `:all` approval selects NEITHER button and shows quiet preserved note.
    let approval_btns = find_buttons_by_class(&root, "minga-onboarding-extras-approval-btn");
    assert_eq!(approval_btns.len(), 2);
    assert!(button_has_text(&approval_btns[0], "Autonomous"));
    assert!(button_has_text(&approval_btns[1], "Ask before writes"));
    assert!(!approval_btns[0].has_css_class("minga-onboarding-extras-seg-active"));
    assert!(!approval_btns[1].has_css_class("minga-onboarding-extras-seg-active"));
    assert!(
        step5_labels.iter().any(|l| l
            .label()
            .as_str()
            .contains("Preserving your existing approval policy")),
        "preserved :all approval note must render"
    );

    // Unavailable bubblewrap sandbox notice + 13 px hairline info icon tooltip.
    assert!(
        step5_labels
            .iter()
            .any(|l| l.label().as_str().contains("bubblewrap/bwrap not found")),
        "missing bubblewrap notice must render when sandbox_available == 0"
    );
    let info_icon = all_widgets(&root)
        .into_iter()
        .find(|w| w.is_visible() && w.has_css_class("minga-onboarding-extras-info-icon"))
        .expect("13 px OS Sandbox info icon");
    assert!(
        info_icon
            .tooltip_text()
            .is_some_and(|t| t.as_str().contains("Seatbelt") && t.as_str().contains("bwrap")),
        "OS Sandbox info icon tooltip must explain Seatbelt and bwrap"
    );

    // Extension rows are borderless buttons listing GitExtended (Recommended), Org Mode, Knowledge Graph,
    // and compact Hex | Git switcher reflects unconfirmed Hex support.
    assert!(
        step5_labels
            .iter()
            .any(|l| l.label().as_str() == "GitExtended"),
        "GitExtended row must render"
    );
    assert!(
        step5_labels
            .iter()
            .any(|l| l.label().as_str() == "Recommended"),
        "Recommended badge must render on GitExtended"
    );
    assert!(
        step5_labels
            .iter()
            .any(|l| l.label().as_str() == "Org Mode"),
        "Org Mode row must render"
    );
    assert!(
        step5_labels
            .iter()
            .any(|l| l.label().as_str() == "Knowledge Graph"),
        "Knowledge Graph row must render"
    );
    assert!(
        step5_labels.iter().any(|l| l
            .label()
            .as_str()
            .contains("Git only until a compatible Hex release")),
        "Hex source note must reflect unconfirmed Hex support"
    );

    let source_btns = find_buttons_by_class(&root, "minga-onboarding-extras-source-btn");
    assert_eq!(source_btns.len(), 2);
    // All 3 Step 5 catalog entries have supports_hex == 0, so Hex must never render selected/enabled
    // even when BEAM defaults extension_source to :hex.
    assert!(!source_btns[0].is_sensitive());
    assert!(!source_btns[0].has_css_class("minga-onboarding-extras-seg-active"));
    assert!(source_btns[1].is_sensitive());
    assert!(source_btns[1].has_css_class("minga-onboarding-extras-seg-active"));

    // Click interactions emit Step 5 surface_action 194 commands.
    sent_actions.borrow_mut().clear();
    approval_btns[1].emit_clicked();
    wait_for_action(&sent_actions, &surface_action(b"set_agent_approval", 1));

    sent_actions.borrow_mut().clear();
    source_btns[1].emit_clicked();
    wait_for_action(&sent_actions, &surface_action(b"set_extension_source", 1));

    let ext_btn = find_buttons_by_class(&root, "minga-onboarding-extras-check-btn")
        .into_iter()
        .find(|b| b.is_visible() && button_has_text(b, "GitExtended"))
        .expect("GitExtended inline checkbox button");
    sent_actions.borrow_mut().clear();
    ext_btn.emit_clicked();
    wait_for_action(
        &sent_actions,
        &surface_payload(b"toggle_extension", 0, b"git_extended"),
    );

    // Tab and Shift+Tab keyboard traversal across Step 5 controls.
    assert_eq!(
        surface.route_key_press(gdk::Key::Tab, gdk::ModifierType::empty()),
        Some(glib::Propagation::Proceed)
    );
    assert_eq!(
        surface.route_key_press(gdk::Key::ISO_Left_Tab, gdk::ModifierType::SHIFT_MASK),
        Some(glib::Propagation::Proceed)
    );
    approval_btns[0].grab_focus();
    flush_events();
    assert!(window.child_focus(gtk::DirectionType::TabForward));
    flush_events();
    assert!(window_focus_inside(&window, &approval_btns[1]));
    assert!(window.child_focus(gtk::DirectionType::TabBackward));
    flush_events();
    assert!(window_focus_inside(&window, &approval_btns[0]));

    // < 840 px collapses BOTH Step 5 outer 7:5 grid AND top side-by-side cards grid.
    let extras_grid = all_widgets(&root)
        .into_iter()
        .filter_map(|w| w.downcast::<gtk::Grid>().ok())
        .find(|g| {
            g.is_visible()
                && g.child_at(0, 0).is_some()
                && g.child_at(7, 0).is_some()
                && all_widgets(g.upcast_ref())
                    .iter()
                    .any(|w| w.has_css_class("minga-onboarding-extras-ext-card"))
        })
        .expect("visible Step 5 outer grid");
    let top_cards_grid = all_widgets(extras_grid.upcast_ref())
        .into_iter()
        .filter_map(|w| w.downcast::<gtk::Grid>().ok())
        .find(|g| g != &extras_grid)
        .expect("Step 5 side-by-side top cards grid");
    let extras_left_w = extras_grid.child_at(0, 0).expect("Step 5 left column");
    let extras_right_w = extras_grid.child_at(7, 0).expect("Step 5 right column");
    let cli_card_w = top_cards_grid.child_at(0, 0).expect("Install CLI card");
    let safety_card_w = top_cards_grid.child_at(1, 0).expect("Agent safety card");
    assert_eq!(extras_grid.query_child(&extras_left_w), (0, 0, 7, 1));
    assert_eq!(extras_grid.query_child(&extras_right_w), (7, 0, 5, 1));
    assert_eq!(top_cards_grid.query_child(&cli_card_w), (0, 0, 1, 1));
    assert_eq!(top_cards_grid.query_child(&safety_card_w), (1, 0, 1, 1));

    window.set_default_size(760, 820);
    settle(&window);
    assert_eq!(
        extras_grid.query_child(&extras_left_w),
        (0, 0, 12, 1),
        "collapsed Step 5 left column (actual root width = {})",
        root.width()
    );
    assert_eq!(
        extras_grid.query_child(&extras_right_w),
        (0, 1, 12, 1),
        "collapsed Step 5 right column (actual root width = {})",
        root.width()
    );
    assert_eq!(top_cards_grid.query_child(&cli_card_w), (0, 0, 2, 1));
    assert_eq!(top_cards_grid.query_child(&safety_card_w), (0, 1, 2, 1));
    window.set_default_size(1160, 820);
    settle(&window);

    // Editable CLI checkbox emits set_install_cli(1) when not already installed.
    let mut extras_installable = extras_initial.clone();
    extras_installable.cli_already_installed = 0;
    extras_installable.install_cli = 0;
    extras_installable.cli_status_note = b"Ready to symlink ~/.local/bin/minga.".to_vec();
    extras_installable.approval_mode = OnboardingApprovalMode::None;
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_step5_payload(
            extras_installable.clone(),
            OnboardingFinishResult::default(),
        ),
    );
    surface.present(&chrome);
    flush_events();
    assert!(approval_btns[0].has_css_class("minga-onboarding-extras-seg-active"));
    assert!(!approval_btns[1].has_css_class("minga-onboarding-extras-seg-active"));
    let installable_btns: Vec<gtk::Button> =
        find_buttons_by_class(&root, "minga-onboarding-extras-check-btn")
            .into_iter()
            .filter(|b| b.is_visible() && b.accessible_role() == gtk::AccessibleRole::Checkbox)
            .collect();
    assert_eq!(
        installable_btns.len(),
        5,
        "editable CLI checkbox must appear alongside OS Sandbox + 3 extensions"
    );
    sent_actions.borrow_mut().clear();
    installable_btns[0].emit_clicked();
    wait_for_action(&sent_actions, &surface_action(b"set_install_cli", 1));

    // Mid-flight Finish lock (`Running`): all 7 task icons safe under gtk-enable-animations == false,
    // left column dimmed & locked, stepper tabs / Back / Skip / Esc locked, Applying setup… / Setting up… shown.
    let mut extras_running = extras_installable.clone();
    extras_running.finish_tasks = vec![
        OnboardingFinishTask {
            id: b"save_config".to_vec(),
            label: b"Write config.exs and credentials.json".to_vec(),
            status: OnboardingFinishTaskStatus::Done,
            detail: Vec::new(),
        },
        OnboardingFinishTask {
            id: b"mcp_harnesses".to_vec(),
            label: b"Register MCP (:read_only)".to_vec(),
            status: OnboardingFinishTaskStatus::Running,
            detail: Vec::new(),
        },
        OnboardingFinishTask {
            id: b"cli_launcher".to_vec(),
            label: b"Link minga CLI into PATH".to_vec(),
            status: OnboardingFinishTaskStatus::Pending,
            detail: Vec::new(),
        },
        OnboardingFinishTask {
            id: b"extensions".to_vec(),
            label: b"Install 1 extension in background".to_vec(),
            status: OnboardingFinishTaskStatus::Background,
            detail: Vec::new(),
        },
        OnboardingFinishTask {
            id: b"apply_config".to_vec(),
            label: b"Apply settings".to_vec(),
            status: OnboardingFinishTaskStatus::SavedForNextLaunch,
            detail: Vec::new(),
        },
        OnboardingFinishTask {
            id: b"ssh_bootstrap".to_vec(),
            label: b"Bootstrap remote hosts".to_vec(),
            status: OnboardingFinishTaskStatus::Blocked,
            detail: b"Waiting for Apply settings".to_vec(),
        },
    ];
    let finish_step5_running = OnboardingFinishResult {
        phase: OnboardingFinishPhase::Running,
        apply_outcome: OnboardingApplyOutcome::Pending,
        status_text: b"Saving setup...".to_vec(),
        ..OnboardingFinishResult::default()
    };
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_step5_payload(extras_running, finish_step5_running),
    );
    surface.present(&chrome);
    settle(&window);

    let running_labels = visible_labels(&root);
    assert!(
        running_labels
            .iter()
            .any(|l| l.label().as_str() == "Applying setup…"),
        "footer must show Applying setup… while Finish is running"
    );
    assert!(
        running_labels
            .iter()
            .any(|l| l.label().as_str() == "Setting up…"),
        "primary button must show Setting up… while Finish is running"
    );
    assert!(
        running_labels
            .iter()
            .any(|l| l.label().as_str() == "background"),
        "background badge must render"
    );
    assert!(
        running_labels
            .iter()
            .any(|l| l.label().as_str() == "Saved for next launch"),
        "Saved for next launch badge must render"
    );
    assert!(
        running_labels
            .iter()
            .any(|l| l.label().as_str() == "blocked"),
        "blocked badge must render"
    );
    assert!(extras_left_w.has_css_class("minga-onboarding-extras-locked"));
    for btn in &approval_btns {
        assert!(!btn.is_sensitive());
    }
    for btn in &source_btns {
        assert!(!btn.is_sensitive());
    }
    for btn in find_buttons_by_class(step_bar.upcast_ref(), "minga-onboarding-step-card") {
        assert!(!btn.is_sensitive(), "stepper tabs must lock while running");
    }
    let skip_btn = find_visible_button_by_class_and_text(
        &root,
        "minga-onboarding-skip-btn",
        "Skip with defaults",
    );
    assert!(!skip_btn.is_sensitive(), "Skip must lock while running");
    sent_actions.borrow_mut().clear();
    assert_eq!(
        surface.route_key_press(gdk::Key::Escape, gdk::ModifierType::empty()),
        Some(glib::Propagation::Stop)
    );
    assert_eq!(
        surface.route_key_press(gdk::Key::Tab, gdk::ModifierType::empty()),
        Some(glib::Propagation::Stop)
    );
    assert_eq!(
        surface.route_key_press(gdk::Key::ISO_Left_Tab, gdk::ModifierType::SHIFT_MASK),
        Some(glib::Propagation::Stop)
    );
    assert_eq!(
        surface.route_key_press(gdk::Key::space, gdk::ModifierType::empty()),
        Some(glib::Propagation::Stop)
    );
    assert_eq!(
        surface.route_key_press(gdk::Key::Return, gdk::ModifierType::empty()),
        Some(glib::Propagation::Stop)
    );
    assert_eq!(
        surface.route_key_press(gdk::Key::KP_Enter, gdk::ModifierType::empty()),
        Some(glib::Propagation::Stop)
    );
    assert_eq!(
        surface.route_key_press(gdk::Key::Left, gdk::ModifierType::empty()),
        Some(glib::Propagation::Stop)
    );
    assert_eq!(
        surface.route_key_press(gdk::Key::Right, gdk::ModifierType::empty()),
        Some(glib::Propagation::Stop)
    );
    flush_events();
    assert!(
        sent_actions.borrow().is_empty(),
        "Esc, Tab, Shift+Tab, Space, Return, KP_Enter, Left, and Right must be locked while Finish is running"
    );

    // Failed state with `can_continue_to_home == 0` MUST hide `Continue to Home`.
    let mut extras_failed = extras_installable.clone();
    extras_failed.finish_tasks = vec![
        OnboardingFinishTask {
            id: b"save_config".to_vec(),
            label: b"Write config.exs and credentials.json".to_vec(),
            status: OnboardingFinishTaskStatus::Done,
            detail: Vec::new(),
        },
        OnboardingFinishTask {
            id: b"cli_launcher".to_vec(),
            label: b"Link minga CLI into PATH".to_vec(),
            status: OnboardingFinishTaskStatus::Failed,
            detail: b"Permission denied writing /usr/local/bin/minga".to_vec(),
        },
    ];
    let finish_failed_no_home = OnboardingFinishResult {
        phase: OnboardingFinishPhase::Failed,
        apply_outcome: OnboardingApplyOutcome::PartiallyApplied,
        status_text: b"CLI link failed".to_vec(),
        recovery_text: b"Retry failed after granting write access.".to_vec(),
        restart_summary: Vec::new(),
        can_retry: 1,
        can_open_home: 0,
        can_continue_to_home: 0,
    };
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_step5_payload(extras_failed.clone(), finish_failed_no_home),
    );
    surface.present(&chrome);
    settle(&window);
    let failed_labels = visible_labels(&root);
    assert!(
        failed_labels
            .iter()
            .any(|l| l.label().as_str() == "1 step failed"),
        "failed footer must show 1 step failed"
    );
    assert!(
        failed_labels.iter().any(|l| l
            .label()
            .as_str()
            .contains("Permission denied writing /usr/local/bin/minga")),
        "inline failure detail must render"
    );
    assert!(
        failed_labels
            .iter()
            .any(|l| l.label().as_str() == "Retry failed after granting write access."),
        "distinct recovery_text must render even when a failed task row is present"
    );
    assert!(
        !failed_labels
            .iter()
            .any(|l| l.label().as_str().contains("Continue to Home")),
        "Continue to Home must be hidden when can_continue_to_home == 0"
    );
    let retry_step5_btn = find_visible_button_by_class_and_text(
        &root,
        "minga-onboarding-btn-secondary",
        "Retry failed",
    );
    assert!(widget_tree_visible(retry_step5_btn.upcast_ref()));
    sent_actions.borrow_mut().clear();
    retry_step5_btn.emit_clicked();
    wait_for_action(&sent_actions, &surface_action(b"retry_failed", 0));

    // Failed state with `can_continue_to_home == 1` shows BOTH `Retry failed` and `Continue to Home`.
    let finish_failed_with_home = OnboardingFinishResult {
        phase: OnboardingFinishPhase::Failed,
        apply_outcome: OnboardingApplyOutcome::PartiallyApplied,
        status_text: b"CLI link failed".to_vec(),
        recovery_text: b"Retry failed or continue to Home.".to_vec(),
        restart_summary: Vec::new(),
        can_retry: 1,
        can_open_home: 0,
        can_continue_to_home: 1,
    };
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_step5_payload(extras_failed, finish_failed_with_home),
    );
    surface.present(&chrome);
    settle(&window);
    let retry_partial_btn = find_visible_button_by_class_and_text(
        &root,
        "minga-onboarding-btn-secondary",
        "Retry failed",
    );
    // Unfocused Return / KP_Enter follows the footer Home action on partial failure.
    root.grab_focus();
    flush_events();
    sent_actions.borrow_mut().clear();
    assert_eq!(
        surface.route_key_press(gdk::Key::Return, gdk::ModifierType::empty()),
        Some(glib::Propagation::Stop)
    );
    wait_for_action(&sent_actions, &surface_action(b"open_home", 0));
    sent_actions.borrow_mut().clear();
    assert_eq!(
        surface.route_key_press(gdk::Key::KP_Enter, gdk::ModifierType::empty()),
        Some(glib::Propagation::Stop)
    );
    wait_for_action(&sent_actions, &surface_action(b"open_home", 0));

    // A focused Retry failed button still activates Retry instead.
    retry_partial_btn.grab_focus();
    flush_events();
    assert_eq!(
        surface.route_key_press(gdk::Key::Return, gdk::ModifierType::empty()),
        Some(glib::Propagation::Proceed)
    );
    sent_actions.borrow_mut().clear();
    assert!(retry_partial_btn.activate());
    wait_for_action(&sent_actions, &surface_action(b"retry_failed", 0));

    let continue_step5_btn = find_visible_button_by_class_and_text(
        &root,
        "minga-onboarding-btn-primary",
        "Continue to Home",
    );
    assert!(widget_tree_visible(continue_step5_btn.upcast_ref()));
    // Post-Save outcome keeps left-column controls locked while footer buttons remain sensitive.
    for btn in &approval_btns {
        assert!(!btn.is_sensitive());
    }
    sent_actions.borrow_mut().clear();
    continue_step5_btn.emit_clicked();
    wait_for_action(&sent_actions, &surface_action(b"open_home", 0));

    // Completed state with `restart_required` (`SavedForNextLaunch`) shows BEAM status text,
    // `restart_summary` banner, and `Open Home`.
    let mut extras_done = extras_installable.clone();
    extras_done.finish_tasks = vec![
        OnboardingFinishTask {
            id: b"save_config".to_vec(),
            label: b"Write config.exs and credentials.json".to_vec(),
            status: OnboardingFinishTaskStatus::Done,
            detail: Vec::new(),
        },
        OnboardingFinishTask {
            id: b"extensions".to_vec(),
            label: b"Save extensions".to_vec(),
            status: OnboardingFinishTaskStatus::SavedForNextLaunch,
            detail: Vec::new(),
        },
    ];
    let finish_completed = OnboardingFinishResult {
        phase: OnboardingFinishPhase::Completed,
        apply_outcome: OnboardingApplyOutcome::SavedForNextLaunch,
        status_text: b"Saved for next launch".to_vec(),
        recovery_text: Vec::new(),
        restart_summary: b"Restart Minga to activate GitExtended before opening a repo.".to_vec(),
        can_retry: 0,
        can_open_home: 1,
        can_continue_to_home: 0,
    };
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_step5_payload(extras_done, finish_completed),
    );
    surface.present(&chrome);
    settle(&window);
    let done_labels = visible_labels(&root);
    assert!(
        done_labels
            .iter()
            .any(|l| l.label().as_str() == "✓ Saved for next launch"),
        "completed footer must show BEAM status text when non-empty"
    );
    assert!(
        done_labels.iter().any(|l| l
            .label()
            .as_str()
            .contains("Restart Minga to activate GitExtended")),
        "completed restart summary banner must render when restart is required"
    );
    let open_home_btn =
        find_visible_button_by_class_and_text(&root, "minga-onboarding-btn-primary", "Open Home");
    assert!(widget_tree_visible(open_home_btn.upcast_ref()));
    sent_actions.borrow_mut().clear();
    open_home_btn.emit_clicked();
    wait_for_action(&sent_actions, &surface_action(b"open_home", 0));

    // Completed state with `after.exs` config override renders BOTH status_text and recovery_text.
    let mut extras_override = extras_installable;
    extras_override.finish_tasks = vec![
        OnboardingFinishTask {
            id: b"save_config".to_vec(),
            label: b"Save config.exs".to_vec(),
            status: OnboardingFinishTaskStatus::Done,
            detail: Vec::new(),
        },
        OnboardingFinishTask {
            id: b"apply_config".to_vec(),
            label: b"Apply settings".to_vec(),
            status: OnboardingFinishTaskStatus::Done,
            detail: Vec::new(),
        },
    ];
    let finish_override = OnboardingFinishResult {
        phase: OnboardingFinishPhase::Completed,
        apply_outcome: OnboardingApplyOutcome::Applied,
        status_text: b"Setup saved (config override active)".to_vec(),
        recovery_text:
            b"Effective agent_tool_approval is :all from config (overriding requested :none)."
                .to_vec(),
        restart_summary: Vec::new(),
        can_retry: 0,
        can_open_home: 1,
        can_continue_to_home: 0,
    };
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        &mut frame_seq,
        &frappe.roles,
        build_step5_payload(extras_override, finish_override),
    );
    surface.present(&chrome);
    settle(&window);
    let override_labels = visible_labels(&root);
    assert!(
        override_labels
            .iter()
            .any(|l| l.label().as_str() == "✓ Setup saved (config override active)"),
        "completed override status_text must render in footer"
    );
    assert!(
        override_labels.iter().any(|l| l
            .label()
            .as_str()
            .contains("Effective agent_tool_approval is :all from config")),
        "completed override recovery_text must render visibly"
    );
}

#[allow(clippy::field_reassign_with_default)]
fn build_step5_payload(
    extras: OnboardingExtrasSection,
    finish: OnboardingFinishResult,
) -> GuiOnboarding {
    let mut payload = GuiOnboarding::default();
    payload.visible = 1;
    payload.step_index = 4;
    payload.steps = vec![
        OnboardingStep {
            id: b"keys".to_vec(),
            label: b"Keys".to_vec(),
            subtitle: b"Vim".to_vec(),
            completed: 1,
        },
        OnboardingStep {
            id: b"appearance".to_vec(),
            label: b"Appearance".to_vec(),
            subtitle: b"Frappe".to_vec(),
            completed: 1,
        },
        OnboardingStep {
            id: b"ai".to_vec(),
            label: b"AI and models".to_vec(),
            subtitle: b"Optional".to_vec(),
            completed: 1,
        },
        OnboardingStep {
            id: b"integrations".to_vec(),
            label: b"Integrations".to_vec(),
            subtitle: b"MCP RO".to_vec(),
            completed: 1,
        },
        OnboardingStep {
            id: b"extras".to_vec(),
            label: b"Extras".to_vec(),
            subtitle: b"CLI".to_vec(),
            completed: 0,
        },
    ];
    payload.header = OnboardingHeader {
        header_subtitle: b"Set up once, edit anytime in ~/.config/minga/config.exs.".to_vec(),
        config_path_display: b"~/.config/minga/config.exs".to_vec(),
        save_error: Vec::new(),
        status_label: b"5 of 5".to_vec(),
    };
    payload.appearance = sample_appearance(13, 1, 0, b"", OnboardingCustomFontStatus::Empty, b"");
    payload.config_preview_lines = vec![
        OnboardingConfigPreviewLine {
            line_number: 1,
            is_active_step: 0,
            twist_kind: OnboardingTwistKind::None,
            tokens: vec![OnboardingToken {
                text: b"use Minga.Config".to_vec(),
                tone: OnboardingTone::SyntaxKeyword,
            }],
        },
        OnboardingConfigPreviewLine {
            line_number: 2,
            is_active_step: 1,
            twist_kind: OnboardingTwistKind::Head,
            tokens: vec![OnboardingToken {
                text: b"# Agent safety".to_vec(),
                tone: OnboardingTone::SyntaxComment,
            }],
        },
        OnboardingConfigPreviewLine {
            line_number: 3,
            is_active_step: 1,
            twist_kind: OnboardingTwistKind::Last,
            tokens: vec![OnboardingToken {
                text: b"set :agent_sandbox_enabled, true".to_vec(),
                tone: OnboardingTone::SyntaxFunction,
            }],
        },
    ];
    payload.nav = OnboardingNav {
        can_back: 1,
        can_next: 1,
        next_label: b"Finish".to_vec(),
        next_key: "\u{21a9}".as_bytes().to_vec(),
        back_label: b"Back".to_vec(),
        back_key: "\u{232b}".as_bytes().to_vec(),
        skip_label: b"Skip with defaults".to_vec(),
        skip_key: b"esc".to_vec(),
        footer_move_key: b"j/k".to_vec(),
        footer_move_label: b"move".to_vec(),
        footer_next_key: "\u{21a9}".as_bytes().to_vec(),
        footer_next_label: b"finish".to_vec(),
    };
    payload.extras = extras;
    payload.finish = finish;
    payload
}

#[allow(clippy::field_reassign_with_default)]
fn build_step4_payload(
    integrations: OnboardingIntegrationsSection,
    finish: OnboardingFinishResult,
) -> GuiOnboarding {
    let mut payload = GuiOnboarding::default();
    payload.visible = 1;
    payload.step_index = 3;
    payload.steps = vec![
        OnboardingStep {
            id: b"keys".to_vec(),
            label: b"Keys".to_vec(),
            subtitle: b"Vim".to_vec(),
            completed: 1,
        },
        OnboardingStep {
            id: b"appearance".to_vec(),
            label: b"Appearance".to_vec(),
            subtitle: b"Frappe".to_vec(),
            completed: 1,
        },
        OnboardingStep {
            id: b"ai".to_vec(),
            label: b"AI and models".to_vec(),
            subtitle: b"Optional".to_vec(),
            completed: 1,
        },
        OnboardingStep {
            id: b"integrations".to_vec(),
            label: b"Integrations".to_vec(),
            subtitle: b"Optional".to_vec(),
            completed: 0,
        },
    ];
    payload.header = OnboardingHeader {
        header_subtitle: b"Set up once, edit anytime in ~/.config/minga/config.exs.".to_vec(),
        config_path_display: b"~/.config/minga/config.exs".to_vec(),
        save_error: Vec::new(),
        status_label: b"4 of 4".to_vec(),
    };
    payload.appearance = sample_appearance(13, 1, 0, b"", OnboardingCustomFontStatus::Empty, b"");
    payload.config_preview_lines = vec![
        OnboardingConfigPreviewLine {
            line_number: 1,
            is_active_step: 0,
            twist_kind: OnboardingTwistKind::None,
            tokens: vec![OnboardingToken {
                text: b"use Minga.Config".to_vec(),
                tone: OnboardingTone::SyntaxKeyword,
            }],
        },
        OnboardingConfigPreviewLine {
            line_number: 2,
            is_active_step: 1,
            twist_kind: OnboardingTwistKind::Head,
            tokens: vec![OnboardingToken {
                text: b"# Local MCP server for external harnesses".to_vec(),
                tone: OnboardingTone::SyntaxComment,
            }],
        },
        OnboardingConfigPreviewLine {
            line_number: 3,
            is_active_step: 1,
            twist_kind: OnboardingTwistKind::Last,
            tokens: vec![OnboardingToken {
                text: b"set :mcp_server, :read_only".to_vec(),
                tone: OnboardingTone::SyntaxFunction,
            }],
        },
    ];
    payload.nav = OnboardingNav {
        can_back: 1,
        can_next: 1,
        next_label: b"Finish".to_vec(),
        next_key: "\u{21a9}".as_bytes().to_vec(),
        back_label: b"Back".to_vec(),
        back_key: "\u{232b}".as_bytes().to_vec(),
        skip_label: b"Skip with defaults".to_vec(),
        skip_key: b"esc".to_vec(),
        footer_move_key: b"j/k".to_vec(),
        footer_move_label: b"move".to_vec(),
        footer_next_key: "\u{21a9}".as_bytes().to_vec(),
        footer_next_label: b"finish".to_vec(),
    };
    payload.integrations = integrations;
    payload.finish = finish;
    payload
}
