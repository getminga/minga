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
    OnboardingCustomFontStatus, OnboardingEditingModel, OnboardingTone, OnboardingTwistKind,
};
use minga_wire::generated::messages::{
    GuiOnboarding, OnboardingAppearanceSection, OnboardingConfigPreviewLine,
    OnboardingEditingModelOption, OnboardingFontOption, OnboardingHeader, OnboardingKeyHint,
    OnboardingKeysSection, OnboardingNav, OnboardingPaletteItem, OnboardingPreviewRow,
    OnboardingStep, OnboardingThemeOption, OnboardingToken,
};
use minga_wire::hand::gui_theme::{GuiTheme, ThemeSlot};
use minga_wire::outbound::{GuiAction, Outbound, SINGLETON_OFFER, SURFACE_ONBOARDING};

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
        .env_remove("GTK_A11Y")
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
    seq: u32,
    roles: &RoleColors,
    onboarding: GuiOnboarding,
) -> Chrome {
    let rf = ReferenceFrame::committed(
        1,
        seq,
        seq.saturating_sub(1),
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

fn find_dropdown(root: &gtk::Widget) -> gtk::DropDown {
    all_widgets(root)
        .into_iter()
        .filter_map(|w| w.downcast::<gtk::DropDown>().ok())
        .next()
        .expect("missing font DropDown")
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
    let sink = {
        let sent_actions = Rc::clone(&sent_actions);
        IntentSink::new(move |msg| {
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

    // 1. Step 1 CUA with zero command glyphs + synchronous route_key_press check.
    let step1 = build_payload(
        0,
        b"",
        sample_appearance(14, 1, 0, b"", OnboardingCustomFontStatus::Empty, b""),
    );
    let chrome = stage_chrome(&mut model, &chrome, 1, &frappe.roles, step1);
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
    let chrome = stage_chrome(&mut model, &chrome, 2, &frappe.roles, step2_off);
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
    let chrome = stage_chrome(&mut model, &chrome, 3, &latte.roles, stale_step2);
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
    let chrome = stage_chrome(&mut model, &chrome, 4, &astro.roles, astro_step2);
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
        5,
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

    // Selecting the first real font from Custom font… must emit surface_action_payload "set_font_family".
    sent_actions.borrow_mut().clear();
    dropdown.set_selected(0);
    flush_events();
    assert!(
        sent_actions
            .borrow()
            .contains(&GuiAction::SurfaceActionPayload {
                surface_id: SURFACE_ONBOARDING,
                offer: SINGLETON_OFFER,
                action_id: b"set_font_family".to_vec(),
                row_id: 0,
                aux_id: 0,
                payload: b"DejaVu Sans Mono".to_vec(),
            }),
        "selecting first available font must emit set_font_family"
    );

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
    let chrome = stage_chrome(
        &mut model,
        &chrome,
        6,
        &frappe.roles,
        build_payload(1, b"", reconciled_first_run),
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
        7,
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
        8,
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
    assert!(
        sent_actions
            .borrow()
            .contains(&GuiAction::SurfaceActionPayload {
                surface_id: SURFACE_ONBOARDING,
                offer: SINGLETON_OFFER,
                action_id: b"set_font_family".to_vec(),
                row_id: 0,
                aux_id: 0,
                payload: Vec::new(),
            }),
        "Custom font… at index 1 must remain selectable from zero-font fallback"
    );

    // 9. Reopened setup with non-ASCII Unicode casing keeps the BEAM-selected canonical option in both dropdown and preview.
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
        9,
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
}
