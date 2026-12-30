//! `Servus.` onboarding wizard overlay (`gui_onboarding`, `0xBE`; `Chrome_Onboarding_Core.dc.html`; `docs/design/anatomy.md`).
//!
//! Mounted directly on the shell's root `gtk::Overlay` above panes, drawers, and modeline so it owns the full window while visible. Renders the pinned three-zone shell (header + step bar, scrollable `7:5` body collapsing below `840 px`, pinned footer) for Slice 1's two registered steps (`keys` and `appearance`), ready for Slices 2 through 4 to plug in Steps 3, 4, and 5.
//!
//! Uses Linux `⌃` CUA chords from the BEAM with zero macOS command glyphs, omits the macOS font zoom hint when `font_zoom_hint` is empty, discovers filtered Pango/Fontconfig monospace families (`set_available_fonts`), keeps editable font-size typing local until `↩` or blur (`set_font_size`), renders `retry.ex` with the bundled `Symbols Nerd Font Mono` face and explicit ligature-off CSS, and emits `surface_action` (`0x89`) / `surface_action_payload` (`0x8A`) actions with `SURFACE_ONBOARDING = 194` and `SINGLETON_OFFER = 1` with zero local config file writing.

use std::cell::{Cell, RefCell};
use std::f64::consts::TAU;
use std::rc::Rc;
use std::time::Duration;

use gtk::pango::prelude::FontFamilyExt;
use gtk::prelude::*;
use gtk::{cairo, gdk, glib, pango};
use gtk4 as gtk;
use minga_model::design_tokens::ColorRole;
use minga_wire::generated::enums::{
    OnboardingAiCliStatus, OnboardingAppleIntelligenceStatus, OnboardingApplyOutcome,
    OnboardingApprovalMode, OnboardingCustomFontStatus, OnboardingEditingModel,
    OnboardingExtensionSource, OnboardingFinishPhase, OnboardingFinishTaskStatus,
    OnboardingGatewayVerifyStatus, OnboardingMcpHarnessResult, OnboardingMcpMode,
    OnboardingOauthStatus, OnboardingTone, OnboardingTwistKind,
};
use minga_wire::generated::messages::{
    GuiOnboarding, OnboardingAiPlugin, OnboardingAiSection, OnboardingApiKeyProvider,
    OnboardingAppearanceSection, OnboardingAppleIntelligence, OnboardingConfigPreviewLine,
    OnboardingEditingModelOption, OnboardingExtensionOption, OnboardingExtrasSection,
    OnboardingFinishResult, OnboardingFinishTask, OnboardingFontOption, OnboardingGateway,
    OnboardingGatewayModel, OnboardingHeader, OnboardingIntegrationsSection, OnboardingKeyHint,
    OnboardingKeysSection, OnboardingMcpHarness, OnboardingNav, OnboardingOauthState,
    OnboardingRemoteHost, OnboardingSavedApiKey, OnboardingStep,
};
use minga_wire::outbound::{
    GuiAction, OnboardingGatewayUpdate, SINGLETON_OFFER, SURFACE_ONBOARDING,
};

use super::home::{ShortcutSegment, build_orbit_mark, shortcut_segments};
use super::which_key::is_light_rgb;
use crate::shell::chrome::Chrome;
use crate::shell::intents::IntentSink;
use crate::style::roles::{RoleColors, bundled_themes};
use crate::style::{metrics, motion};

/// Bundled Nerd Font face registered at startup by `crate::symbols_font::register_font`.
pub const SYMBOLS_NERD_FONT_FAMILY: &str = "Symbols Nerd Font Mono";

/// Minimum allowed onboarding font size in points.
pub const MIN_FONT_SIZE: u8 = metrics::onboarding::MIN_FONT_SIZE;

/// Maximum allowed onboarding font size in points.
pub const MAX_FONT_SIZE: u8 = metrics::onboarding::MAX_FONT_SIZE;

/// Label shown at the end of the font picker dropdown to enter custom-font mode.
pub const CUSTOM_FONT_LABEL: &str = "Custom font…";

/// Instrument Serif italic family registered at startup by `crate::wordmark::register_font`.
const WORDMARK_FAMILY: &str = "Instrument Serif";

/// Nerd Font Elixir file glyph rendered with `Symbols Nerd Font Mono`.
const ELIXIR_ICON_GLYPH: &str = "\u{e62d}";

/// Nerd Font generic icon glyph rendered inside the bundled font note.
const NERD_FONT_NOTE_GLYPH: &str = "\u{f031}";

/// Synthetic aliases excluded from discovered monospace font choices.
const SYNTHETIC_ALIASES: &[&str] = &[
    "monospace",
    "fixed",
    "mono",
    "sans-serif",
    "serif",
    "ui-monospace",
    "system-ui",
];

/// Symbol-only or emoji families excluded from discovered coding font choices.
const SYMBOL_FONT_EXCLUSIONS: &[&str] = &[
    "symbols nerd font mono",
    "symbols nerd font",
    "noto color emoji",
    "noto emoji",
    "twitter color emoji",
    "apple color emoji",
    "symbola",
    "font awesome",
    "weather icons",
    "codicon",
];

/// Layout mode for the onboarding two-column body.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OnboardingLayoutMode {
    TwoColumn,
    Stacked,
}

/// Returns true when the pane width is narrower than `840 px` and collapses to a single column.
pub fn is_collapsed(pane_width: i32) -> bool {
    pane_width > 0 && pane_width < metrics::onboarding::COLLAPSE_WIDTH_PX as i32
}

/// Returns the layout mode for `pane_width`.
pub fn layout_mode_for_width(pane_width: i32) -> OnboardingLayoutMode {
    if is_collapsed(pane_width) {
        OnboardingLayoutMode::Stacked
    } else {
        OnboardingLayoutMode::TwoColumn
    }
}

/// Returns the opacity ladder value (`1.0` current, `0.76` completed, `0.36` future) for a step card.
pub fn step_opacity(step_index: usize, active_index: usize, completed: bool) -> f64 {
    if step_index == active_index {
        metrics::onboarding::STEP_OPACITY_CURRENT
    } else if completed {
        metrics::onboarding::STEP_OPACITY_COMPLETED
    } else {
        metrics::onboarding::STEP_OPACITY_FUTURE
    }
}

/// Returns the resting opacity (`1.0` selected, `0.72` unselected) for a Step 1 choice card.
pub fn choice_opacity(selected: bool) -> f64 {
    if selected {
        1.0
    } else {
        metrics::onboarding::CHOICE_OPACITY_UNSELECTED
    }
}

/// Returns true when the family name is a synthetic alias or symbol-only font that should not appear in the editor font dropdown.
pub fn is_excluded_font_family(name: &str) -> bool {
    let lower = name.trim().to_ascii_lowercase();
    if lower.is_empty() {
        return true;
    }
    if SYNTHETIC_ALIASES.contains(&lower.as_str()) {
        return true;
    }
    if SYMBOL_FONT_EXCLUSIONS.contains(&lower.as_str()) {
        return true;
    }
    lower.starts_with("symbols nerd font")
}

/// Filters `(family_name, is_monospace)` pairs from Pango/Fontconfig, keeping real monospace coding fonts, deduplicated case-insensitively and sorted case-insensitively.
pub fn filter_monospace_families<'a>(
    families: impl IntoIterator<Item = (&'a str, bool)>,
) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    let mut seen: Vec<String> = Vec::new();
    for (raw_name, is_mono) in families {
        if !is_mono {
            continue;
        }
        let trimmed = raw_name.trim();
        if is_excluded_font_family(trimmed) {
            continue;
        }
        let lower = trimmed.to_ascii_lowercase();
        if !seen.contains(&lower) {
            seen.push(lower);
            out.push(trimmed.to_owned());
        }
    }
    out.sort_by_key(|a| a.to_ascii_lowercase());
    out
}

/// Encodes discovered font family names as newline-delimited UTF-8 for `0xA2`.
pub fn encode_available_fonts(families: &[String]) -> Vec<u8> {
    families.join("\n").into_bytes()
}

/// Clamps a signed font size into the valid `6..=72` point range.
pub fn clamp_font_size(size: i32) -> u8 {
    size.clamp(i32::from(MIN_FONT_SIZE), i32::from(MAX_FONT_SIZE)) as u8
}

/// Parses user-typed integer text from the editable font-size field and clamps it to `6..=72`.
pub fn parse_font_size_input(text: &str) -> Option<u8> {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return None;
    }
    let parsed = trimmed.parse::<i32>().ok()?;
    Some(clamp_font_size(parsed))
}

/// Returns true only when the BEAM supplied a non-empty font zoom hint (macOS sets it; Linux omits it).
pub fn should_show_zoom_hint(hint: &[u8]) -> bool {
    !hint.is_empty()
}

/// Returns the effective font family used to render live previews on Step 2.
pub fn effective_preview_font_family(appearance: &OnboardingAppearanceSection) -> String {
    if appearance.custom_font_selected != 0 {
        let custom = decode_utf8(&appearance.custom_font_text);
        let trimmed = custom.trim();
        if appearance.custom_font_status == OnboardingCustomFontStatus::Found && !trimmed.is_empty()
        {
            return trimmed.to_owned();
        }
        return "monospace".to_owned();
    }

    if let Some(selected_opt) = appearance.font_options.iter().find(|opt| opt.selected != 0) {
        let selected_name = decode_utf8(&selected_opt.name);
        let selected_trimmed = selected_name.trim();
        if !selected_trimmed.is_empty() {
            return selected_trimmed.to_owned();
        }
    }

    let family = decode_utf8(&appearance.font_family);
    let trimmed = family.trim();
    if trimmed.is_empty() {
        return "monospace".to_owned();
    }
    if appearance.font_options.is_empty() {
        return trimmed.to_owned();
    }
    let lower = trimmed.to_lowercase();
    appearance
        .font_options
        .iter()
        .find(|opt| decode_utf8(&opt.name).trim().to_lowercase() == lower)
        .map(|opt| decode_utf8(&opt.name).trim().to_owned())
        .unwrap_or_else(|| "monospace".to_owned())
}

/// Builds the Pango font-family fallback list pairing the active coding font with bundled `Symbols Nerd Font Mono`.
pub fn code_font_family_list(effective_family: &str) -> String {
    let trimmed = effective_family.trim();
    if trimmed.is_empty() || trimmed.eq_ignore_ascii_case("monospace") {
        format!("{SYMBOLS_NERD_FONT_FAMILY}, monospace")
    } else {
        format!("{trimmed}, {SYMBOLS_NERD_FONT_FAMILY}, monospace")
    }
}

/// Returns the CSS class that explicitly enables or disables OpenType ligatures.
pub fn ligature_css_class(enabled: bool) -> &'static str {
    if enabled {
        "minga-onboarding-ligatures-on"
    } else {
        "minga-onboarding-ligatures-off"
    }
}

/// Builds the dropdown labels (`font_options` plus trailing `Custom font…`), active index, and whether custom mode is selected.
pub fn font_dropdown_items(appearance: &OnboardingAppearanceSection) -> (Vec<String>, u32, bool) {
    let mut labels: Vec<String> = appearance
        .font_options
        .iter()
        .map(format_font_option_label)
        .collect();
    let custom_index = labels.len() as u32;
    labels.push(CUSTOM_FONT_LABEL.to_owned());
    if appearance.custom_font_selected != 0 {
        return (labels, custom_index, true);
    }
    let family = decode_utf8(&appearance.font_family);
    let trimmed = family.trim();
    let selected_index = appearance
        .font_options
        .iter()
        .position(|opt| opt.selected != 0)
        .or_else(|| {
            if trimmed.is_empty() {
                None
            } else {
                let lower = trimmed.to_lowercase();
                appearance
                    .font_options
                    .iter()
                    .position(|opt| decode_utf8(&opt.name).trim().to_lowercase() == lower)
            }
        })
        .map(|idx| idx as u32)
        .unwrap_or(custom_index);
    let custom_mode = !appearance.font_options.is_empty() && selected_index == custom_index;
    (labels, selected_index, custom_mode)
}

fn format_font_option_label(opt: &OnboardingFontOption) -> String {
    let name = decode_utf8(&opt.name);
    if opt.bundled != 0 && opt.installed == 0 {
        format!("{name} (Bundled)")
    } else {
        name
    }
}

/// Maps every `OnboardingTone` variant to a stylesheet role class.
pub fn tone_css_class(tone: OnboardingTone) -> &'static str {
    match tone {
        OnboardingTone::None => "minga-onboarding-tone-none",
        OnboardingTone::Accent => "minga-onboarding-tone-accent",
        OnboardingTone::Muted => "minga-onboarding-tone-muted",
        OnboardingTone::Error => "minga-onboarding-tone-error",
        OnboardingTone::Warning => "minga-onboarding-tone-warning",
        OnboardingTone::Info => "minga-onboarding-tone-info",
        OnboardingTone::Hint => "minga-onboarding-tone-hint",
        OnboardingTone::Done => "minga-onboarding-tone-done",
        OnboardingTone::Minga => "minga-onboarding-tone-minga",
        OnboardingTone::SyntaxKeyword => "minga-onboarding-tone-keyword",
        OnboardingTone::SyntaxFunction => "minga-onboarding-tone-function",
        OnboardingTone::SyntaxType => "minga-onboarding-tone-type",
        OnboardingTone::SyntaxString => "minga-onboarding-tone-string",
        OnboardingTone::SyntaxNumber => "minga-onboarding-tone-number",
        OnboardingTone::SyntaxComment => "minga-onboarding-tone-comment",
        OnboardingTone::SyntaxOperator => "minga-onboarding-tone-operator",
        OnboardingTone::SyntaxConstant => "minga-onboarding-tone-constant",
        OnboardingTone::SyntaxVariable => "minga-onboarding-tone-variable",
        OnboardingTone::SyntaxPunctuation => "minga-onboarding-tone-punctuation",
        OnboardingTone::SyntaxAttribute => "minga-onboarding-tone-attribute",
        OnboardingTone::SyntaxModule => "minga-onboarding-tone-module",
    }
}

/// Returns true when animations should play (`gtk-enable-animations` is on).
pub fn animations_enabled() -> bool {
    !motion::reduce_motion()
}

/// Builds an orbit indicator mark that becomes a static ring when `gtk-enable-animations` is false (reusable by Slices 2 through 4).
pub fn build_orbit_indicator(size: i32) -> gtk::DrawingArea {
    build_orbit_mark(size, "minga-onboarding-twist-color")
}

fn onboarding_surface_action(action_id: &[u8], row_id: u64) -> GuiAction {
    GuiAction::SurfaceAction {
        surface_id: SURFACE_ONBOARDING,
        offer: SINGLETON_OFFER,
        action_id: action_id.to_vec(),
        row_id,
    }
}

fn onboarding_surface_action_payload(action_id: &[u8], payload: Vec<u8>) -> GuiAction {
    GuiAction::SurfaceActionPayload {
        surface_id: SURFACE_ONBOARDING,
        offer: SINGLETON_OFFER,
        action_id: action_id.to_vec(),
        row_id: 0,
        aux_id: 0,
        payload,
    }
}

/// Chooses `skip` for first-run skip labels or `cancel` for `:setup` cancel labels.
pub fn dismiss_action(skip_label: &[u8]) -> GuiAction {
    let label = decode_utf8(skip_label);
    if label.to_ascii_lowercase().starts_with("skip") {
        skip_action()
    } else {
        cancel_action()
    }
}

/// Jump directly to a registered step.
pub fn select_step_action(step_id: impl Into<Vec<u8>>) -> GuiAction {
    onboarding_surface_action_payload(b"select_step", step_id.into())
}

/// Advance to the next step.
pub fn next_action() -> GuiAction {
    onboarding_surface_action(b"next", 0)
}

/// Return to the previous step.
pub fn back_action() -> GuiAction {
    onboarding_surface_action(b"back", 0)
}

/// Finish onboarding and persist config.
pub fn finish_action() -> GuiAction {
    onboarding_surface_action(b"finish", 0)
}

/// Skip first-run onboarding with defaults.
pub fn skip_action() -> GuiAction {
    onboarding_surface_action(b"skip", 0)
}

/// Cancel `:setup` and roll back preview changes.
pub fn cancel_action() -> GuiAction {
    onboarding_surface_action(b"cancel", 0)
}

/// Select editing model (`0` = Vim, `1` = CUA).
pub fn set_editing_model_action(model: OnboardingEditingModel) -> GuiAction {
    onboarding_surface_action(b"set_editing_model", u64::from(model.to_wire()))
}

/// Select a theme by atom id string.
pub fn set_theme_action(theme_id: impl Into<Vec<u8>>) -> GuiAction {
    onboarding_surface_action_payload(b"set_theme", theme_id.into())
}

/// Select a font family (or empty slice to enter `Custom font…` mode).
pub fn set_font_family_action(font_family: impl Into<Vec<u8>>) -> GuiAction {
    set_font_family_action_seq(font_family, 0)
}

/// Select a font family (or empty slice to enter `Custom font…` mode) with a correlation sequence.
pub fn set_font_family_action_seq(font_family: impl Into<Vec<u8>>, seq: u32) -> GuiAction {
    GuiAction::SurfaceActionPayload {
        surface_id: SURFACE_ONBOARDING,
        offer: SINGLETON_OFFER,
        action_id: b"set_font_family".to_vec(),
        row_id: 0,
        aux_id: u64::from(seq),
        payload: font_family.into(),
    }
}

/// Report custom font entry focus change.
pub fn custom_font_focus_action(focused: bool) -> GuiAction {
    onboarding_surface_action(b"custom_font_focus", u64::from(focused))
}

/// Report custom font entry text change.
pub fn custom_font_change_action(text: impl Into<Vec<u8>>) -> GuiAction {
    onboarding_surface_action_payload(b"custom_font_change", text.into())
}

/// Commit a clamped font size (`6..=72`).
pub fn set_font_size_action(font_size: i32) -> GuiAction {
    onboarding_surface_action(b"set_font_size", u64::from(clamp_font_size(font_size)))
}

/// Toggle OpenType ligatures.
pub fn set_font_ligatures_action(enabled: bool) -> GuiAction {
    onboarding_surface_action(b"set_font_ligatures", u64::from(enabled))
}

/// Copy the generated `config.exs` preview.
pub fn copy_config_preview_action() -> GuiAction {
    onboarding_surface_action(b"copy_config_preview", 0)
}

/// Send newline-delimited discovered monospace families.
pub fn set_available_fonts_action(families: &[String]) -> GuiAction {
    onboarding_surface_action_payload(b"set_available_fonts", encode_available_fonts(families))
}

/// Set the desired selection of the offered AI plugin by its catalog ID.
pub fn toggle_ai_plugin_action(plugin_id: impl Into<Vec<u8>>, selected: bool) -> GuiAction {
    GuiAction::SurfaceActionPayload {
        surface_id: SURFACE_ONBOARDING,
        offer: SINGLETON_OFFER,
        action_id: b"set_ai_plugin_selected".to_vec(),
        row_id: u64::from(selected),
        aux_id: 0,
        payload: plugin_id.into(),
    }
}

/// Set or clear the offered Apple Intelligence default.
pub fn set_apple_intelligence_action(selected: bool) -> GuiAction {
    onboarding_surface_action(b"set_apple_intelligence", u64::from(selected))
}

/// Outbound `0xA5`: start or retry a fresh ChatGPT OAuth browser sign-in flow.
pub fn oauth_start_action() -> GuiAction {
    GuiAction::OnboardingOauthStart
}

/// Outbound `0xA6`: cancel an in-flight waiting ChatGPT OAuth attempt.
pub fn oauth_cancel_action() -> GuiAction {
    GuiAction::OnboardingOauthCancel
}

/// Outbound `0xA7`: sign out of ChatGPT OAuth and revoke `oauth.json`.
pub fn oauth_sign_out_action() -> GuiAction {
    GuiAction::OnboardingOauthSignOut
}

/// Outbound `0xA8`: immediately store a Direct API key (write-only).
pub fn api_key_save_action(
    provider_id: impl Into<Vec<u8>>,
    api_key: impl Into<Vec<u8>>,
) -> GuiAction {
    GuiAction::OnboardingApiKeySave {
        provider_id: provider_id.into(),
        api_key: api_key.into(),
    }
}

/// Outbound `0xA9`: revoke a saved Direct API key from `credentials.json`.
pub fn api_key_delete_action(provider_id: impl Into<Vec<u8>>) -> GuiAction {
    GuiAction::OnboardingApiKeyDelete {
        provider_id: provider_id.into(),
    }
}

/// Expand or collapse the company gateway card without writing a credential.
pub fn gateway_toggle_action(expanded: bool) -> GuiAction {
    onboarding_surface_action(b"set_gateway_expanded", u64::from(expanded))
}

/// Outbound `0xAB` (kind 0): set the draft gateway name.
pub fn gateway_set_name_action(name: impl Into<Vec<u8>>) -> GuiAction {
    GuiAction::OnboardingGatewayUpdate(OnboardingGatewayUpdate::SetName { name: name.into() })
}

/// Outbound `0xAB` (kind 1): set the draft gateway HTTPS base URL.
pub fn gateway_set_base_url_action(base_url: impl Into<Vec<u8>>) -> GuiAction {
    GuiAction::OnboardingGatewayUpdate(OnboardingGatewayUpdate::SetBaseUrl {
        base_url: base_url.into(),
    })
}

/// Outbound `0xAB` (kind 2): set or explicitly clear the write-only draft gateway bearer token.
pub fn gateway_set_token_action(token: impl Into<Vec<u8>>) -> GuiAction {
    GuiAction::OnboardingGatewayUpdate(OnboardingGatewayUpdate::SetToken {
        token: token.into(),
    })
}

/// Outbound `0xAB` (kind 3): toggle selection of a discovered gateway model.
pub fn gateway_toggle_model_action(model_id: impl Into<Vec<u8>>, selected: bool) -> GuiAction {
    GuiAction::OnboardingGatewayUpdate(OnboardingGatewayUpdate::ToggleModel {
        model_id: model_id.into(),
        selected,
    })
}

/// Outbound `0xAB` (kind 4): add or update a manual gateway model entry.
pub fn gateway_upsert_manual_model_action(
    model_id: impl Into<Vec<u8>>,
    tools: bool,
    context_window: u32,
    max_output: u32,
) -> GuiAction {
    GuiAction::OnboardingGatewayUpdate(OnboardingGatewayUpdate::UpsertManualModel {
        model_id: model_id.into(),
        tools,
        context_window,
        max_output,
    })
}

/// Outbound `0xAB` (kind 5): remove a manual gateway model entry.
pub fn gateway_remove_manual_model_action(model_id: impl Into<Vec<u8>>) -> GuiAction {
    GuiAction::OnboardingGatewayUpdate(OnboardingGatewayUpdate::RemoveManualModel {
        model_id: model_id.into(),
    })
}

/// Outbound `0xAC`: verify the current new-gateway draft against `/models`.
pub fn gateway_verify_action() -> GuiAction {
    GuiAction::OnboardingGatewayVerify
}

/// Outbound `0xAD`: discard the unsaved new-gateway draft.
pub fn gateway_discard_draft_action() -> GuiAction {
    GuiAction::OnboardingGatewayDiscardDraft
}

/// Outbound `0xAE`: report focus or blur on a Step 3 text/password field.
pub fn ai_input_focus_action(focused: bool) -> GuiAction {
    GuiAction::OnboardingAiInputFocus { focused }
}

/// Retry a failed Finish (re-running only Apply when config was already saved).
pub fn retry_failed_action() -> GuiAction {
    onboarding_surface_action(b"retry_failed", 0)
}

/// Close onboarding to Home once Finish permits it.
pub fn open_home_action() -> GuiAction {
    onboarding_surface_action(b"open_home", 0)
}

/// Outbound `surface_action`: set local MCP server mode (`0` = Off, `1` = Read-only, `2` = Sessions).
pub fn set_mcp_server_action(mode: OnboardingMcpMode) -> GuiAction {
    onboarding_surface_action(b"set_mcp_server", u64::from(mode.to_wire()))
}

/// Outbound `surface_action_payload`: toggle auto-registration for a selectable MCP harness ID.
pub fn toggle_mcp_harness_action(harness_id: impl Into<Vec<u8>>) -> GuiAction {
    onboarding_surface_action_payload(b"toggle_mcp_harness", harness_id.into())
}

/// Outbound `surface_action`: report focus or blur on the Step 4 SSH host entry.
pub fn remote_host_focus_action(focused: bool) -> GuiAction {
    onboarding_surface_action(b"remote_host_focus", u64::from(focused))
}

/// Outbound `surface_action_payload`: report draft text changes in the Step 4 SSH host entry.
pub fn remote_host_change_action(text: impl Into<Vec<u8>>) -> GuiAction {
    onboarding_surface_action_payload(b"remote_host_change", text.into())
}

/// Outbound `surface_action`: add the validated SSH host draft as a distinct remote server chip.
pub fn remote_host_add_action() -> GuiAction {
    onboarding_surface_action(b"remote_host_add", 0)
}

/// Outbound `surface_action_payload`: remove a remote server chip by its exact endpoint ID.
pub fn remote_host_remove_action(host_id: impl Into<Vec<u8>>) -> GuiAction {
    onboarding_surface_action_payload(b"remote_host_remove", host_id.into())
}

/// Outbound `surface_action`: toggle installing the `minga` CLI symlink (`0` or `1`).
pub fn set_install_cli_action(enabled: bool) -> GuiAction {
    onboarding_surface_action(b"set_install_cli", u64::from(enabled))
}

/// Outbound `surface_action`: set agent tool approval mode (`0` = Autonomous, `1` = Ask before writes, `2` = preserved).
pub fn set_agent_approval_action(mode: OnboardingApprovalMode) -> GuiAction {
    onboarding_surface_action(b"set_agent_approval", u64::from(mode.to_wire()))
}

/// Outbound `surface_action`: toggle OS sandbox for agent shell commands (`0` or `1`).
pub fn set_sandbox_enabled_action(enabled: bool) -> GuiAction {
    onboarding_surface_action(b"set_sandbox_enabled", u64::from(enabled))
}

/// Outbound `surface_action`: set preferred extension source (`0` = Hex, `1` = Git).
pub fn set_extension_source_action(source: OnboardingExtensionSource) -> GuiAction {
    onboarding_surface_action(b"set_extension_source", u64::from(source.to_wire()))
}

/// Outbound `surface_action_payload`: toggle an optional editor extension by wire ID.
pub fn toggle_extension_action(extension_id: impl Into<Vec<u8>>) -> GuiAction {
    onboarding_surface_action_payload(b"toggle_extension", extension_id.into())
}

/// Returns true when Step 5 left-column edits must stay locked (Finish running or config already saved).
pub fn is_extras_editing_locked(finish: &OnboardingFinishResult) -> bool {
    finish.phase == OnboardingFinishPhase::Running
        || finish.apply_outcome != OnboardingApplyOutcome::Pending
}

/// Returns the segmented-control label for an agent approval mode.
pub fn approval_mode_label(mode: OnboardingApprovalMode) -> &'static str {
    match mode {
        OnboardingApprovalMode::None => "Autonomous",
        OnboardingApprovalMode::Destructive => "Ask before writes",
        OnboardingApprovalMode::AllPreserved => "Preserved",
    }
}

/// Returns the compact switcher label for an optional extension source.
pub fn extension_source_label(source: OnboardingExtensionSource) -> &'static str {
    match source {
        OnboardingExtensionSource::Hex => "Hex",
        OnboardingExtensionSource::Git => "Git",
    }
}

/// Returns the uppercase heading and stylesheet class for the Step 5 `ON FINISH` checklist.
pub fn finish_checklist_heading(finish: &OnboardingFinishResult) -> (&'static str, &'static str) {
    match finish.phase {
        OnboardingFinishPhase::Running => (
            "ON FINISH · RUNNING SETUP…",
            "minga-onboarding-extras-checklist-header",
        ),
        OnboardingFinishPhase::Failed => (
            "ON FINISH · SETUP FINISHED WITH AN ERROR",
            "minga-onboarding-extras-checklist-header-failed",
        ),
        OnboardingFinishPhase::Completed => (
            "ON FINISH · SETUP COMPLETE",
            "minga-onboarding-extras-checklist-header-done",
        ),
        OnboardingFinishPhase::Idle => ("ON FINISH", "minga-onboarding-extras-checklist-header"),
    }
}

/// Counts checklist tasks currently in the `Failed` status.
pub fn failed_task_count(tasks: &[OnboardingFinishTask]) -> usize {
    tasks
        .iter()
        .filter(|t| t.status == OnboardingFinishTaskStatus::Failed)
        .count()
}

/// Builds the left-hand footer status text and CSS class for Step 5 once Finish starts.
pub fn footer_status_summary(
    finish: &OnboardingFinishResult,
    tasks: &[OnboardingFinishTask],
) -> Option<(String, &'static str)> {
    match finish.phase {
        OnboardingFinishPhase::Idle => None,
        OnboardingFinishPhase::Running => Some((
            "Applying setup…".to_owned(),
            "minga-onboarding-extras-footer-running",
        )),
        OnboardingFinishPhase::Failed => {
            let count = failed_task_count(tasks);
            let label = match count {
                1 => "1 step failed".to_owned(),
                n if n > 1 => format!("{n} steps failed"),
                _ => {
                    let s = decode_utf8(&finish.status_text);
                    if s.is_empty() {
                        "Setup failed".to_owned()
                    } else {
                        s
                    }
                }
            };
            Some((label, "minga-onboarding-extras-footer-failed"))
        }
        OnboardingFinishPhase::Completed => {
            let status = strip_backticks(&decode_utf8(&finish.status_text));
            let label = if status.is_empty() {
                "✓ Setup saved".to_owned()
            } else if status.starts_with('✓') {
                status
            } else {
                format!("✓ {status}")
            };
            Some((label, "minga-onboarding-extras-footer-done"))
        }
    }
}

/// Removes raw Markdown backticks from prose strings displayed in GTK labels and tooltips.
pub fn strip_backticks(text: &str) -> String {
    text.replace('`', "")
}

/// Returns true when at least one optional extension confirms compatible Hex support.
pub fn any_extension_supports_hex(extensions: &[OnboardingExtensionOption]) -> bool {
    extensions.iter().any(|ext| ext.supports_hex != 0)
}

/// Returns the visually selected source for the `Install via [Hex | Git]` switcher, falling back to `Git` when no listed extension confirms Hex support.
pub fn effective_extension_source(extras: &OnboardingExtrasSection) -> OnboardingExtensionSource {
    if extras.extension_source == OnboardingExtensionSource::Hex
        && !extras.extensions.is_empty()
        && !any_extension_supports_hex(&extras.extensions)
    {
        OnboardingExtensionSource::Git
    } else {
        extras.extension_source
    }
}

/// Returns the human-readable status word exposed to screen readers for an `ON FINISH` task row.
pub fn finish_task_status_word(status: OnboardingFinishTaskStatus) -> &'static str {
    match status {
        OnboardingFinishTaskStatus::Pending => "Pending",
        OnboardingFinishTaskStatus::Running => "Running",
        OnboardingFinishTaskStatus::Done => "Done",
        OnboardingFinishTaskStatus::Background => "Background",
        OnboardingFinishTaskStatus::SavedForNextLaunch => "Saved for next launch",
        OnboardingFinishTaskStatus::Blocked => "Blocked",
        OnboardingFinishTaskStatus::Failed => "Failed",
    }
}

/// Builds the accessible label for an `ON FINISH` checklist row so screen readers announce status changes alongside the task name.
pub fn finish_task_accessible_label(task: &OnboardingFinishTask) -> String {
    let label = strip_backticks(&decode_utf8(&task.label));
    let status_word = finish_task_status_word(task.status);
    let detail = strip_backticks(&decode_utf8(&task.detail));
    if matches!(
        task.status,
        OnboardingFinishTaskStatus::Failed | OnboardingFinishTaskStatus::Blocked
    ) && !detail.is_empty()
    {
        format!("{label}, {status_word}: {detail}")
    } else {
        format!("{label}, {status_word}")
    }
}

/// Returns the outbound action for an unfocused `Return` or `KP_Enter` key press.
/// On Step 5 partial failure, follows the footer's displayed Home button when Home is permitted so explicit activation of `Retry failed` stays distinct.
pub fn unfocused_return_action(onboarding: &GuiOnboarding) -> GuiAction {
    let step_id = active_step_id(onboarding);
    let finish = &onboarding.finish;
    if step_id == "extras"
        && finish.phase == OnboardingFinishPhase::Failed
        && finish_home_label(finish).is_some()
    {
        return open_home_action();
    }
    primary_action(onboarding)
}

/// Returns true when `finish.recovery_text` should render alongside checklist rows.
/// Always shown on `Completed` (e.g. `after.exs` effective safety override notes); on `Failed`, suppressed only when it exactly equals a failed task's inline detail.
pub fn should_show_recovery_text(
    finish: &OnboardingFinishResult,
    tasks: &[OnboardingFinishTask],
) -> bool {
    let recovery = strip_backticks(&decode_utf8(&finish.recovery_text));
    if recovery.is_empty() {
        return false;
    }
    match finish.phase {
        OnboardingFinishPhase::Completed => true,
        OnboardingFinishPhase::Failed => !tasks.iter().any(|t| {
            t.status == OnboardingFinishTaskStatus::Failed
                && strip_backticks(&decode_utf8(&t.detail)) == recovery
        }),
        _ => false,
    }
}

/// Returns true when Step 5 must display BEAM's restart summary banner.
pub fn extras_restart_required(
    finish: &OnboardingFinishResult,
    tasks: &[OnboardingFinishTask],
) -> bool {
    finish.apply_outcome == OnboardingApplyOutcome::SavedForNextLaunch
        || tasks
            .iter()
            .any(|t| t.status == OnboardingFinishTaskStatus::SavedForNextLaunch)
}

/// Default Seatbelt/bwrap tooltip copy used only if BEAM sends an empty tooltip string.
const DEFAULT_SANDBOX_TOOLTIP: &str = "OS sandboxing confines agent shell commands using Seatbelt (sandbox-exec) on macOS or Bubblewrap (bwrap) on Linux.";

/// Returns true when the `+ Add server` button should be enabled.
pub fn is_add_remote_enabled(
    integrations: &OnboardingIntegrationsSection,
    finish_running: bool,
) -> bool {
    !finish_running && integrations.can_add_remote != 0
}

/// Returns true when Step 4 MCP mode and harness edits must stay locked (Finish running or config already saved).
pub fn is_mcp_editing_locked(finish: &OnboardingFinishResult) -> bool {
    finish.phase == OnboardingFinishPhase::Running
        || finish.apply_outcome != OnboardingApplyOutcome::Pending
}

/// Returns the segmented-control label for a local MCP server mode.
pub fn mcp_mode_label(mode: OnboardingMcpMode) -> &'static str {
    match mode {
        OnboardingMcpMode::Off => "Off",
        OnboardingMcpMode::ReadOnly => "Read-only",
        OnboardingMcpMode::Sessions => "Sessions",
    }
}

/// Builds the single quiet footnote line shown beneath the inline harness row when one or more CLI-backed harnesses are unavailable.
pub fn unavailable_harnesses_footnote(harnesses: &[OnboardingMcpHarness]) -> Option<String> {
    let unavailable: Vec<&OnboardingMcpHarness> =
        harnesses.iter().filter(|h| h.selectable == 0).collect();
    if unavailable.is_empty() {
        return None;
    }
    if unavailable.len() == 1 {
        let hint = decode_utf8(&unavailable[0].install_hint).replace('`', "");
        if hint.is_empty() {
            return Some(format!(
                "Install {} on PATH to enable auto-register.",
                decode_utf8(&unavailable[0].label)
            ));
        }
        return Some(hint);
    }
    let names: Vec<String> = unavailable
        .iter()
        .map(|h| {
            let hint = decode_utf8(&h.install_hint).replace('`', "");
            if let Some(open) = hint.find('(')
                && let Some(close_rel) = hint[open + 1..].find(" on PATH)")
            {
                return hint[open + 1..open + 1 + close_rel].to_owned();
            }
            decode_utf8(&h.label)
        })
        .collect();
    let joined = match names.as_slice() {
        [first, second] => format!("{first} or {second}"),
        _ => {
            let last = names.last().map(String::as_str).unwrap_or_default();
            format!("{}, or {last}", names[..names.len() - 1].join(", "))
        }
    };
    Some(format!("Install {joined} on PATH to enable auto-register."))
}

/// Builds the ordered outbound actions for clicking `Verify /models`: sends `set_token` immediately before `verify` only when the user entered a new non-empty local token.
pub fn gateway_verify_actions(local_token: &str) -> Vec<GuiAction> {
    if local_token.is_empty() {
        vec![gateway_verify_action()]
    } else {
        vec![
            gateway_set_token_action(local_token.as_bytes().to_vec()),
            gateway_verify_action(),
        ]
    }
}

/// Returns true when the Apple Intelligence row should be displayed (always false on Linux GTK4).
pub fn should_show_apple_intelligence(apple: &OnboardingAppleIntelligence) -> bool {
    apple.visible != 0
}

/// Returns true when the `Save key` button should be enabled.
pub fn is_save_key_enabled(api_key_text: &str, finish_running: bool) -> bool {
    !finish_running && !api_key_text.trim().is_empty()
}

/// Returns true when the `Verify /models` button should be enabled and submission should proceed.
pub fn is_gateway_verify_enabled(
    gateway: &OnboardingGateway,
    local_token: &str,
    finish_running: bool,
) -> bool {
    !finish_running
        && gateway.verify_status != OnboardingGatewayVerifyStatus::Verifying
        && gateway.can_verify != 0
        && (!local_token.trim().is_empty() || gateway.has_token != 0)
}

/// Returns the target scroll offset for the first active Twist line inside `lines`, if any.
pub fn active_twist_scroll_offset(
    lines: &[OnboardingConfigPreviewLine],
    line_height: f64,
    viewport_height: f64,
) -> Option<f64> {
    let idx = lines
        .iter()
        .position(|l| l.is_active_step != 0 || l.twist_kind != OnboardingTwistKind::None)?;
    let top = (idx as f64) * line_height;
    let margin = (viewport_height * 0.2).max(0.0);
    Some((top - margin).max(0.0))
}

/// Returns the outbound action for the primary footer button or `Return` key.
pub fn primary_action(onboarding: &GuiOnboarding) -> GuiAction {
    let finish = &onboarding.finish;
    if finish.phase != OnboardingFinishPhase::Idle {
        if finish.phase == OnboardingFinishPhase::Failed && finish.can_retry != 0 {
            return retry_failed_action();
        }
        if finish.can_open_home != 0 || finish.can_continue_to_home != 0 {
            return open_home_action();
        }
    }
    if is_final_step(onboarding) {
        finish_action()
    } else {
        next_action()
    }
}

/// Returns the Home button label for a `FinishResult`, or `None` when Home is not allowed yet.
pub fn finish_home_label(finish: &OnboardingFinishResult) -> Option<&'static str> {
    if finish.can_open_home != 0 {
        Some("Open Home")
    } else if finish.can_continue_to_home != 0 {
        Some("Continue to Home")
    } else {
        None
    }
}

fn decode_utf8(bytes: &[u8]) -> String {
    String::from_utf8_lossy(bytes).into_owned()
}

fn clear_box(container: &gtk::Box) {
    while let Some(child) = container.first_child() {
        container.remove(&child);
    }
}

fn clear_flowbox(container: &gtk::FlowBox) {
    while let Some(child) = container.first_child() {
        container.remove(&child);
    }
}

fn is_final_step(onboarding: &GuiOnboarding) -> bool {
    !onboarding.steps.is_empty() && usize::from(onboarding.step_index) + 1 >= onboarding.steps.len()
}

fn active_step_id(onboarding: &GuiOnboarding) -> String {
    onboarding
        .steps
        .get(usize::from(onboarding.step_index))
        .map(|s| decode_utf8(&s.id))
        .unwrap_or_default()
}

fn config_preview_plain_text(lines: &[OnboardingConfigPreviewLine]) -> String {
    let mut out = String::new();
    for (idx, line) in lines.iter().enumerate() {
        if idx > 0 {
            out.push('\n');
        }
        for token in &line.tokens {
            out.push_str(&decode_utf8(&token.text));
        }
    }
    out
}

fn build_serif_label(text: &str, px: u32, css_class: &str) -> gtk::Label {
    let label = gtk::Label::builder()
        .label(text)
        .single_line_mode(true)
        .css_classes([css_class])
        .build();
    let mut font = pango::FontDescription::new();
    font.set_family(&format!("{WORDMARK_FAMILY},serif"));
    font.set_style(pango::Style::Italic);
    font.set_absolute_size(f64::from(px) * f64::from(pango::SCALE));
    let attrs = pango::AttrList::new();
    attrs.insert(pango::AttrFontDesc::new(&font));
    label.set_attributes(Some(&attrs));
    label
}

fn apply_code_font(label: &gtk::Label, family_list: &str, font_size_pt: u8) {
    let mut font = pango::FontDescription::new();
    font.set_family(family_list);
    font.set_absolute_size(f64::from(font_size_pt) * f64::from(pango::SCALE));
    let attrs = pango::AttrList::new();
    attrs.insert(pango::AttrFontDesc::new(&font));
    label.set_attributes(Some(&attrs));
}

fn build_shortcut_box(chord: &str, role_class: &str) -> gtk::Box {
    let container = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(0)
        .valign(gtk::Align::Center)
        .build();
    for seg in shortcut_segments(chord) {
        match seg {
            ShortcutSegment::ModifierGlyphs(glyphs) => {
                let cluster = gtk::Box::builder()
                    .orientation(gtk::Orientation::Horizontal)
                    .spacing(metrics::onboarding::MODIFIER_GAP_PX as i32)
                    .valign(gtk::Align::Center)
                    .build();
                for ch in glyphs {
                    let lbl = gtk::Label::builder()
                        .label(ch.to_string())
                        .single_line_mode(true)
                        .css_classes([role_class, "minga-onboarding-mod-glyph"])
                        .build();
                    cluster.append(&lbl);
                }
                container.append(&cluster);
            }
            ShortcutSegment::Mono(text) => {
                let lbl = gtk::Label::builder()
                    .label(&text)
                    .single_line_mode(true)
                    .css_classes(["minga-onboarding-key"])
                    .build();
                if role_class != "minga-onboarding-key" {
                    lbl.add_css_class(role_class);
                }
                container.append(&lbl);
            }
        }
    }
    container
}

fn build_step_check_icon() -> gtk::DrawingArea {
    let size = metrics::onboarding::STEP_BADGE_SIZE_PX as i32;
    let area = gtk::DrawingArea::builder()
        .content_width(size)
        .content_height(size)
        .halign(gtk::Align::Center)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .css_classes(["minga-onboarding-done-color"])
        .build();
    area.set_draw_func(|widget, cr, w, h| {
        let c = widget.color();
        cr.set_source_rgba(
            f64::from(c.red()),
            f64::from(c.green()),
            f64::from(c.blue()),
            f64::from(c.alpha()),
        );
        cr.set_line_width(1.7);
        cr.set_line_cap(cairo::LineCap::Round);
        cr.set_line_join(cairo::LineJoin::Round);
        let fw = f64::from(w);
        let fh = f64::from(h);
        cr.move_to(fw * 0.28, fh * 0.52);
        cr.line_to(fw * 0.44, fh * 0.68);
        cr.line_to(fw * 0.74, fh * 0.34);
        let _ = cr.stroke();
    });
    area
}

fn build_twist_gutter(kind: OnboardingTwistKind) -> gtk::DrawingArea {
    let width = metrics::onboarding::TWIST_GUTTER_WIDTH_PX as i32;
    let area = gtk::DrawingArea::builder()
        .content_width(width)
        .content_height(18)
        .valign(gtk::Align::Fill)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .css_classes(["minga-onboarding-twist-color"])
        .build();
    area.set_draw_func(move |widget, cr, w, h| {
        if kind == OnboardingTwistKind::None {
            return;
        }
        let c = widget.color();
        let (r, g, b, a) = (
            f64::from(c.red()),
            f64::from(c.green()),
            f64::from(c.blue()),
            f64::from(c.alpha()),
        );
        let cx = f64::from(w) / 2.0;
        let fh = f64::from(h);
        let y_top = match kind {
            OnboardingTwistKind::Head | OnboardingTwistKind::Single => 3.0,
            _ => 0.0,
        };
        let y_bot = match kind {
            OnboardingTwistKind::Last | OnboardingTwistKind::Single => (fh - 3.0).max(y_top),
            _ => fh,
        };
        cr.set_line_width(2.0);
        cr.set_line_cap(cairo::LineCap::Round);
        // Shade strand
        cr.set_source_rgba(r, g, b, a * 0.32);
        cr.move_to(cx + 1.5, y_top);
        cr.line_to(cx + 1.5, y_bot);
        let _ = cr.stroke();
        // Primary strand
        cr.set_source_rgba(r, g, b, a);
        cr.move_to(cx - 1.5, y_top);
        cr.line_to(cx - 1.5, y_bot);
        let _ = cr.stroke();
    });
    area
}

fn theme_swatch_roles(theme_id: &str) -> RoleColors {
    bundled_themes()
        .ok()
        .and_then(|list| list.into_iter().find(|t| t.id == theme_id))
        .map(|t| t.roles)
        .unwrap_or_default()
}

fn build_theme_swatch(theme_id: &str) -> gtk::DrawingArea {
    let roles = theme_swatch_roles(theme_id);
    let area = gtk::DrawingArea::builder()
        .hexpand(true)
        .content_height(metrics::onboarding::SWATCH_HEIGHT_PX as i32)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .css_classes(["minga-onboarding-swatch-frame"])
        .build();
    area.set_draw_func(move |_, cr, w, h| {
        let fw = f64::from(w);
        let fh = f64::from(h);
        let surface = roles.get(ColorRole::Surface);
        let bar = roles.get(ColorRole::SurfaceBar);
        let border = roles.get(ColorRole::Border);
        let minga = roles.get(ColorRole::Minga);
        let focus = roles.get(ColorRole::Focus);
        let done = roles.get(ColorRole::Done);
        let text = roles.get(ColorRole::Text);

        let set_rgb = |rgb: crate::style::roles::Rgb| {
            cr.set_source_rgb(
                f64::from(rgb.0) / 255.0,
                f64::from(rgb.1) / 255.0,
                f64::from(rgb.2) / 255.0,
            );
        };

        // Editor canvas background
        set_rgb(surface);
        cr.rectangle(0.0, 0.0, fw, fh);
        let _ = cr.fill();

        // Top mini bar strip
        let bar_h = 10.0;
        set_rgb(bar);
        cr.rectangle(0.0, 0.0, fw, bar_h);
        let _ = cr.fill();

        // Left sidebar strip
        let side_w = (fw * 0.22).max(12.0);
        set_rgb(bar);
        cr.rectangle(0.0, bar_h, side_w, fh - bar_h);
        let _ = cr.fill();

        // Subtle divider hairline
        cr.set_source_rgba(
            f64::from(border.0) / 255.0,
            f64::from(border.1) / 255.0,
            f64::from(border.2) / 255.0,
            0.35,
        );
        cr.set_line_width(1.0);
        cr.move_to(side_w, bar_h);
        cr.line_to(side_w, fh);
        let _ = cr.stroke();

        // Mini code bars using semantic role colors from bundled_theme_roles.tsv
        let x0 = side_w + 8.0;
        set_rgb(minga);
        cr.rectangle(x0, 17.0, (fw - x0 - 10.0).max(8.0) * 0.35, 3.0);
        let _ = cr.fill();

        set_rgb(focus);
        cr.rectangle(x0, 24.0, (fw - x0 - 10.0).max(8.0) * 0.62, 3.0);
        let _ = cr.fill();

        set_rgb(done);
        cr.rectangle(x0, 31.0, (fw - x0 - 10.0).max(8.0) * 0.48, 3.0);
        let _ = cr.fill();

        set_rgb(text);
        cr.rectangle(4.0, 18.0, (side_w - 8.0).max(4.0), 2.5);
        let _ = cr.fill();
    });
    area
}

fn build_code_lines_box(
    lines: &[OnboardingConfigPreviewLine],
    family_list: &str,
    font_size_pt: u8,
    ligatures_enabled: bool,
    dim_inactive: bool,
) -> gtk::Box {
    let box_el = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(2)
        .build();
    let lig_class = ligature_css_class(ligatures_enabled);
    let has_twist = lines
        .iter()
        .any(|l| l.twist_kind != OnboardingTwistKind::None);
    for line in lines {
        let row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();
        if dim_inactive && line.is_active_step != 0 {
            row.add_css_class("minga-onboarding-code-row-active");
        } else if dim_inactive && line.is_active_step == 0 {
            row.add_css_class("minga-onboarding-code-row-inactive");
        }
        if has_twist {
            row.append(&build_twist_gutter(line.twist_kind));
        }
        let num = gtk::Label::builder()
            .label(line.line_number.to_string())
            .xalign(1.0)
            .single_line_mode(true)
            .css_classes(["minga-onboarding-line-num"])
            .build();
        if dim_inactive && line.is_active_step != 0 {
            num.add_css_class("minga-onboarding-line-num-active");
        }
        row.append(&num);

        let tokens_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(0)
            .hexpand(true)
            .build();
        for tok in &line.tokens {
            let lbl = gtk::Label::builder()
                .label(decode_utf8(&tok.text))
                .xalign(0.0)
                .single_line_mode(true)
                .css_classes([tone_css_class(tok.tone), lig_class])
                .build();
            apply_code_font(&lbl, family_list, font_size_pt);
            tokens_box.append(&lbl);
        }
        row.append(&tokens_box);
        box_el.append(&row);
    }
    box_el
}

/// Window-level `Servus.` onboarding wizard overlay.
pub struct OnboardingSurface {
    inner: Rc<OnboardingInner>,
}

struct StepCardWidgets {
    id: Vec<u8>,
    button: gtk::Button,
    badge: gtk::Box,
    number_label: gtk::Label,
    check_icon: gtk::DrawingArea,
    label: gtk::Label,
    subtitle: gtk::Label,
}

struct EditingModelCardWidgets {
    id: OnboardingEditingModel,
    button: gtk::Button,
    radio: gtk::Box,
    radio_dot: gtk::Box,
    title_label: gtk::Label,
    pill_label: gtk::Label,
    desc_label: gtk::Label,
    hints_row: gtk::Box,
    last_hints: Vec<OnboardingKeyHint>,
    last_selected: Option<bool>,
}

struct ThemeCardWidgets {
    id: Vec<u8>,
    button: gtk::Button,
    title_label: gtk::Label,
    desc_label: gtk::Label,
}

struct SampleCardWidgets {
    code_body: gtk::Box,
    specimen_label: gtk::Label,
    lig_pill: gtk::Label,
}

struct ConfigCardWidgets {
    path_label: gtk::Label,
    copy_plain_text: Rc<RefCell<String>>,
    code_body: gtk::Box,
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum PendingFontSelection {
    Named(String),
    Custom,
}

fn font_selection_seq_acknowledged(frame_seq: u32, req_seq: u32) -> bool {
    frame_seq != 0 && frame_seq.wrapping_sub(req_seq) < 0x8000_0000
}

struct OnboardingInner {
    sink: IntentSink,
    root: gtk::Overlay,
    // Top pinned zone
    error_banner: gtk::Box,
    error_label: gtk::Label,
    finish_banner: gtk::Box,
    finish_status_label: gtk::Label,
    finish_detail_label: gtk::Label,
    finish_restart_label: gtk::Label,
    finish_retry_btn: gtk::Button,
    finish_home_btn: gtk::Button,
    header_subtitle: gtk::Label,
    skip_btn: gtk::Button,
    skip_box: gtk::Box,
    step_bar: gtk::Box,
    step_cards: RefCell<Vec<StepCardWidgets>>,
    // Middle scrollable zone
    keys_grid: gtk::Grid,
    keys_left: gtk::Box,
    keys_choices_box: gtk::Box,
    editing_model_cards: RefCell<Vec<EditingModelCardWidgets>>,
    keys_right: gtk::Box,
    appearance_grid: gtk::Grid,
    appearance_left: gtk::Box,
    appearance_right: gtk::Box,
    fallback_step_box: gtk::Box,
    // Persistent Appearance controls (never recreated across frames so focus/IME stay intact)
    theme_row: gtk::Box,
    theme_cards: RefCell<Vec<ThemeCardWidgets>>,
    font_subtitle_box: gtk::Box,
    ligatures_btn: gtk::Button,
    font_dropdown: gtk::DropDown,
    font_size_minus: gtk::Button,
    font_size_entry: gtk::Entry,
    font_size_plus: gtk::Button,
    custom_font_row: gtk::Box,
    custom_font_entry: gtk::Entry,
    custom_font_status_label: gtk::Label,
    sample_card: SampleCardWidgets,
    config_card_host: gtk::Box,
    config_card: ConfigCardWidgets,
    // Step 3: AI and models persistent controls
    ai_grid: gtk::Grid,
    ai_left: gtk::Box,
    ai_right: gtk::Box,
    ai_plugins_box: gtk::Box,
    ai_apple_host: gtk::Box,
    ai_oauth_host: gtk::Box,
    ai_oauth_button: RefCell<Option<gtk::Button>>,
    ai_api_keys_summary_label: gtk::Label,
    ai_api_key_provider_dropdown: gtk::DropDown,
    ai_api_key_password_entry: gtk::PasswordEntry,
    ai_api_key_save_btn: gtk::Button,
    ai_saved_keys_box: gtk::Box,
    ai_credentials_note_label: gtk::Label,
    ai_gateway_card: gtk::Box,
    ai_gateway_toggle_btn: gtk::Button,
    ai_gateway_checkbox_host: gtk::Box,
    ai_gateway_existing_notice: gtk::Label,
    ai_gateway_body: gtk::Box,
    ai_gateway_name_entry: gtk::Entry,
    ai_gateway_url_entry: gtk::Entry,
    ai_gateway_token_entry: gtk::PasswordEntry,
    ai_gateway_clear_token_btn: gtk::Button,
    ai_gateway_validation_label: gtk::Label,
    ai_gateway_verify_btn: gtk::Button,
    ai_gateway_verify_box: gtk::Box,
    ai_gateway_discard_btn: gtk::Button,
    ai_gateway_status_host: gtk::Box,
    ai_gateway_models_host: gtk::Box,
    ai_gateway_manual_id_entry: gtk::Entry,
    ai_gateway_manual_ctx_entry: gtk::Entry,
    ai_gateway_manual_out_entry: gtk::Entry,
    ai_gateway_manual_tools_btn: gtk::Button,
    ai_gateway_manual_tools_host: gtk::Box,
    ai_gateway_manual_add_btn: gtk::Button,
    ai_gateway_manual_list_host: gtk::Box,
    ai_config_scroller: gtk::ScrolledWindow,
    ai_config_card_host: gtk::Box,
    ai_config_footnote_label: gtk::Label,
    // Step 4: Integrations persistent controls
    integrations_grid: gtk::Grid,
    integrations_left: gtk::Box,
    integrations_right: gtk::Box,
    integrations_mcp_mode_btns: [gtk::Button; 3],
    integrations_mcp_summary_label: gtk::Label,
    integrations_harnesses_flow: gtk::FlowBox,
    integrations_harnesses_footnote_label: gtk::Label,
    integrations_harnesses_results_box: gtk::Box,
    integrations_remote_card: gtk::Box,
    integrations_remote_entry: gtk::Entry,
    integrations_remote_add_btn: gtk::Button,
    integrations_remote_error_label: gtk::Label,
    integrations_remote_chips_box: gtk::FlowBox,
    integrations_config_scroller: gtk::ScrolledWindow,
    integrations_config_card_host: gtk::Box,
    // Step 5: Extras persistent controls and ON FINISH checklist
    extras_grid: gtk::Grid,
    extras_left: gtk::Box,
    extras_right: gtk::Box,
    extras_top_cards_grid: gtk::Grid,
    extras_cli_card: gtk::Box,
    extras_cli_toggle_btn: gtk::Button,
    extras_cli_checkbox_host: gtk::Box,
    extras_cli_installed_badge: gtk::Label,
    extras_cli_status_label: gtk::Label,
    extras_safety_card: gtk::Box,
    extras_sandbox_toggle_btn: gtk::Button,
    extras_sandbox_checkbox_host: gtk::Box,
    extras_sandbox_info_icon: gtk::DrawingArea,
    extras_approval_btns: [gtk::Button; 2],
    extras_approval_preserved_label: gtk::Label,
    extras_sandbox_status_label: gtk::Label,
    extras_source_btns: [gtk::Button; 2],
    extras_extensions_list: gtk::Box,
    extras_ext_source_note_label: gtk::Label,
    extras_config_scroller: gtk::ScrolledWindow,
    extras_config_card_host: gtk::Box,
    extras_checklist_box: gtk::Box,
    extras_checklist_heading_label: gtk::Label,
    extras_checklist_ready_label: gtk::Label,
    extras_checklist_rows_box: gtk::Box,
    extras_restart_banner: gtk::Box,
    extras_restart_label: gtk::Label,
    // Bottom pinned zone
    extras_footer_status_box: gtk::Box,
    footer_hints: gtk::Box,
    back_btn: gtk::Button,
    back_box: gtk::Box,
    footer_retry_btn: gtk::Button,
    next_btn: gtk::Button,
    next_box: gtk::Box,
    // State guards
    pane_width: Cell<i32>,
    collapsed: Cell<bool>,
    applying_focus: Cell<bool>,
    pending_custom_font_focus: Cell<bool>,
    next_font_selection_seq: Cell<u32>,
    pending_font_selection: RefCell<Option<(u32, PendingFontSelection)>>,
    popup_session_active: Cell<bool>,
    popup_epoch: Cell<u64>,
    custom_activated_in_popup: Cell<bool>,
    applying_custom_text: Cell<bool>,
    applying_font_size: Cell<bool>,
    applying_fonts: Cell<bool>,
    applying_ai_text: Cell<bool>,
    applying_ai_providers: Cell<bool>,
    applying_integrations_text: Cell<bool>,
    next_btn_is_home: Cell<bool>,
    copy_feedback_gen: Cell<u64>,
    copy_feedback_active: Cell<bool>,
    copy_buttons: RefCell<Vec<glib::WeakRef<gtk::Button>>>,
    ai_manual_tools: Cell<bool>,
    last_ai_provider_ids: RefCell<Vec<String>>,
    last_ai_provider_labels: RefCell<Vec<String>>,
    last_ai_twist_key: RefCell<String>,
    last_integrations_twist_key: RefCell<String>,
    last_extras_twist_key: RefCell<String>,
    last_remote_host_ids: RefCell<Vec<Vec<u8>>>,
    last_gateway_url: RefCell<String>,
    ai_plugin_buttons: RefCell<Vec<(Vec<u8>, gtk::Button)>>,
    ai_gateway_model_buttons: RefCell<Vec<(Vec<u8>, gtk::Button)>>,
    integrations_harness_buttons: RefCell<Vec<(Vec<u8>, gtk::Button)>>,
    integrations_remote_remove_buttons: RefCell<Vec<(Vec<u8>, gtk::Button)>>,
    extras_extension_buttons: RefCell<Vec<(Vec<u8>, gtk::Button)>>,
    last_font_labels: RefCell<Vec<String>>,
    last_font_values: RefCell<Vec<String>>,
    last_font_size: Cell<u8>,
    last_ligatures: Cell<bool>,
    discovered_fonts: RefCell<Option<Vec<String>>>,
    last_payload: RefCell<Option<GuiOnboarding>>,
}

impl OnboardingSurface {
    /// Builds the onboarding wizard overlay once.
    pub fn new(sink: IntentSink) -> OnboardingSurface {
        let root = gtk::Overlay::builder()
            .hexpand(true)
            .vexpand(true)
            .halign(gtk::Align::Fill)
            .valign(gtk::Align::Fill)
            .focusable(true)
            .accessible_role(gtk::AccessibleRole::Dialog)
            .css_classes(["minga-onboarding-root"])
            .visible(false)
            .build();
        root.update_property(&[
            gtk::accessible::Property::Label("Servus. Minga setup"),
            gtk::accessible::Property::Modal(true),
        ]);

        let shell_col = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .hexpand(true)
            .vexpand(true)
            .build();

        // ── Zone 1: Pinned Header & Step Bar ───────────────────────────────
        let header_outer = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .hexpand(true)
            .css_classes(["minga-onboarding-header"])
            .build();
        let header_inner = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::LG as i32)
            .halign(gtk::Align::Fill)
            .hexpand(true)
            .build();

        let error_banner = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .css_classes(["minga-onboarding-error-banner"])
            .visible(false)
            .build();
        let error_label = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .hexpand(true)
            .build();
        error_banner.append(&error_label);
        header_inner.append(&error_banner);

        let finish_banner = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::MD as i32)
            .css_classes(["minga-onboarding-card"])
            .visible(false)
            .build();
        let finish_status_label = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .hexpand(true)
            .css_classes(["minga-onboarding-card-title"])
            .build();
        let finish_detail_label = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .hexpand(true)
            .visible(false)
            .build();
        let finish_restart_label = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .hexpand(true)
            .css_classes(["minga-onboarding-card-meta"])
            .visible(false)
            .build();
        let finish_actions = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .build();
        let finish_retry_btn = gtk::Button::builder()
            .label("Retry failed")
            .css_classes(["minga-onboarding-btn-secondary"])
            .visible(false)
            .build();
        let finish_home_btn = gtk::Button::builder()
            .label("Open Home")
            .css_classes(["minga-onboarding-btn-primary"])
            .visible(false)
            .build();
        finish_actions.append(&finish_retry_btn);
        finish_actions.append(&finish_home_btn);
        finish_banner.append(&finish_status_label);
        finish_banner.append(&finish_detail_label);
        finish_banner.append(&finish_restart_label);
        finish_banner.append(&finish_actions);
        header_inner.append(&finish_banner);

        let title_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::LG as i32)
            .valign(gtk::Align::End)
            .build();
        let wordmark = build_serif_label(
            "minga",
            metrics::onboarding::WORDMARK_SIZE_PX,
            "minga-onboarding-wordmark",
        );
        let greeting = build_serif_label(
            "Servus.",
            metrics::onboarding::GREETING_SIZE_PX,
            "minga-onboarding-greeting",
        );
        let header_subtitle = gtk::Label::builder()
            .xalign(0.0)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .hexpand(true)
            .css_classes(["minga-onboarding-subtitle"])
            .build();
        let spacer = gtk::Box::builder().hexpand(true).build();
        let skip_btn = gtk::Button::builder()
            .css_classes(["minga-onboarding-skip-btn"])
            .valign(gtk::Align::Center)
            .build();
        let skip_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();
        skip_btn.set_child(Some(&skip_box));

        title_row.append(&wordmark);
        title_row.append(&greeting);
        title_row.append(&header_subtitle);
        title_row.append(&spacer);
        title_row.append(&skip_btn);
        header_inner.append(&title_row);

        let step_bar = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .homogeneous(true)
            .hexpand(true)
            .accessible_role(gtk::AccessibleRole::TabList)
            .build();
        step_bar.update_property(&[gtk::accessible::Property::Label("Setup steps")]);
        header_inner.append(&step_bar);
        header_outer.append(&header_inner);

        // ── Zone 2: Scrollable Body ────────────────────────────────────────
        let scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .propagate_natural_width(false)
            .vexpand(true)
            .hexpand(true)
            .build();
        let body_outer = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .hexpand(true)
            .css_classes(["minga-onboarding-body-pad"])
            .build();
        let body_inner = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .halign(gtk::Align::Fill)
            .hexpand(true)
            .spacing(metrics::spacing::LG as i32)
            .build();

        // Step 1: Keys 12-column grid (7:5 wide with margin gap, 12-col stacked below 840 px), matching `home.rs`.
        let keys_grid = gtk::Grid::builder()
            .column_homogeneous(true)
            .column_spacing(0)
            .row_spacing(metrics::onboarding::COLUMN_GAP_PX as i32)
            .valign(gtk::Align::Start)
            .hexpand(true)
            .visible(false)
            .build();
        let keys_left = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(14)
            .hexpand(true)
            .build();
        let keys_head = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(2)
            .build();
        keys_head.append(
            &gtk::Label::builder()
                .label("How do you like to edit?")
                .xalign(0.0)
                .wrap(true)
                .css_classes(["minga-onboarding-heading"])
                .build(),
        );
        keys_head.append(
            &gtk::Label::builder()
                .label("Minga is keyboard-first either way. Every action also has a click, and every click teaches its key.")
                .xalign(0.0)
                .wrap(true)
                .css_classes(["minga-onboarding-lead"])
                .build(),
        );
        keys_left.append(&keys_head);
        let keys_choices_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(10)
            .accessible_role(gtk::AccessibleRole::RadioGroup)
            .build();
        keys_choices_box.update_property(&[gtk::accessible::Property::Label("Editing model")]);
        keys_left.append(&keys_choices_box);
        let keys_right = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::LG as i32)
            .hexpand(true)
            .build();
        place_two_columns(&keys_grid, &keys_left, &keys_right, false, false);

        // Step 2: Appearance 12-column grid (persistent interactive controls inside `appearance_left`)
        let appearance_grid = gtk::Grid::builder()
            .column_homogeneous(true)
            .column_spacing(0)
            .row_spacing(metrics::onboarding::COLUMN_GAP_PX as i32)
            .valign(gtk::Align::Start)
            .hexpand(true)
            .visible(false)
            .build();
        let appearance_left = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(14)
            .hexpand(true)
            .build();
        let appearance_right = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::LG as i32)
            .hexpand(true)
            .build();

        let app_heading = gtk::Label::builder()
            .label("Choose your theme and editor font")
            .xalign(0.0)
            .wrap(true)
            .css_classes(["minga-onboarding-heading"])
            .build();
        let app_lead = gtk::Label::builder()
            .label("Every color maps to a semantic role, and font choices pull from monospace families installed on your machine.")
            .xalign(0.0)
            .wrap(true)
            .css_classes(["minga-onboarding-lead"])
            .build();
        let app_head_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(2)
            .build();
        app_head_box.append(&app_heading);
        app_head_box.append(&app_lead);
        appearance_left.append(&app_head_box);

        let theme_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(10)
            .homogeneous(true)
            .hexpand(true)
            .accessible_role(gtk::AccessibleRole::RadioGroup)
            .build();
        theme_row.update_property(&[gtk::accessible::Property::Label("Theme")]);
        appearance_left.append(&theme_row);

        // Persistent Editor font card
        let font_card = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .css_classes(["minga-onboarding-card"])
            .build();
        let font_card_hdr = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .css_classes(["minga-onboarding-card-header"])
            .build();
        let font_title_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(1)
            .hexpand(true)
            .build();
        let font_card_title = gtk::Label::builder()
            .label("Editor font")
            .xalign(0.0)
            .single_line_mode(true)
            .css_classes(["minga-onboarding-card-title"])
            .build();
        let font_subtitle_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .build();
        font_title_box.append(&font_card_title);
        font_title_box.append(&font_subtitle_box);

        let ligatures_btn = gtk::Button::builder()
            .label("Ligatures")
            .accessible_role(gtk::AccessibleRole::ToggleButton)
            .css_classes(["minga-onboarding-compact-toggle"])
            .valign(gtk::Align::Center)
            .build();
        ligatures_btn.update_property(&[gtk::accessible::Property::Label("Font ligatures")]);

        font_card_hdr.append(&font_title_box);
        font_card_hdr.append(&ligatures_btn);
        font_card.append(&font_card_hdr);

        let font_card_body = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(10)
            .css_classes(["minga-onboarding-card-body"])
            .build();
        let font_controls_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(10)
            .valign(gtk::Align::Center)
            .build();
        let font_dropdown = gtk::DropDown::from_strings(&[CUSTOM_FONT_LABEL]);
        font_dropdown.set_hexpand(true);
        font_dropdown.add_css_class("minga-onboarding-font-dropdown");
        font_dropdown.update_property(&[gtk::accessible::Property::Label("Editor font family")]);

        let stepper = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(0)
            .valign(gtk::Align::Center)
            .css_classes(["minga-onboarding-stepper"])
            .build();
        let font_size_minus = gtk::Button::builder()
            .label("−")
            .css_classes(["minga-onboarding-stepper-btn"])
            .build();
        font_size_minus.update_property(&[gtk::accessible::Property::Label("Decrease font size")]);
        let font_size_entry = gtk::Entry::builder()
            .xalign(0.5)
            .width_chars(metrics::onboarding::STEPPER_VALUE_WIDTH_CHARS)
            .max_length(3)
            .input_purpose(gtk::InputPurpose::Digits)
            .css_classes(["minga-onboarding-stepper-entry"])
            .build();
        font_size_entry.update_property(&[gtk::accessible::Property::Label("Font size in points")]);
        let font_size_unit = gtk::Label::builder()
            .label("pt")
            .single_line_mode(true)
            .css_classes(["minga-onboarding-stepper-unit"])
            .build();
        let font_size_plus = gtk::Button::builder()
            .label("+")
            .css_classes(["minga-onboarding-stepper-btn"])
            .build();
        font_size_plus.update_property(&[gtk::accessible::Property::Label("Increase font size")]);
        stepper.append(&font_size_minus);
        stepper.append(&font_size_entry);
        stepper.append(&font_size_unit);
        stepper.append(&font_size_plus);

        font_controls_row.append(&font_dropdown);
        font_controls_row.append(&stepper);
        font_card_body.append(&font_controls_row);

        let custom_font_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::SM as i32)
            .visible(false)
            .build();
        let custom_font_entry = gtk::Entry::builder()
            .placeholder_text("Enter installed font family name")
            .css_classes(["minga-onboarding-custom-entry"])
            .build();
        custom_font_entry
            .update_property(&[gtk::accessible::Property::Label("Custom font family name")]);
        let custom_font_status_label = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .css_classes(["minga-onboarding-custom-status"])
            .visible(false)
            .build();
        custom_font_row.append(&custom_font_entry);
        custom_font_row.append(&custom_font_status_label);
        font_card_body.append(&custom_font_row);
        font_card.append(&font_card_body);
        appearance_left.append(&font_card);

        let sample_card_host = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(10)
            .build();
        let sample_card = build_sample_card_widgets(&sample_card_host);
        let config_card_host = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .visible(false)
            .build();
        let config_card_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .css_classes(["minga-onboarding-card"])
            .build();
        let config_hdr = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .css_classes(["minga-onboarding-card-header"])
            .build();
        let config_path_label = gtk::Label::builder()
            .label("config.exs")
            .xalign(0.0)
            .hexpand(true)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes(["minga-onboarding-card-meta", "minga-onboarding-mono"])
            .build();
        let config_copy_btn = gtk::Button::builder()
            .label("Copy")
            .css_classes(["minga-onboarding-copy-btn"])
            .build();
        config_copy_btn
            .update_property(&[gtk::accessible::Property::Label("Copy config.exs preview")]);
        config_hdr.append(&config_path_label);
        config_hdr.append(&config_copy_btn);
        config_card_box.append(&config_hdr);
        let config_code_body = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .css_classes(["minga-onboarding-config-body"])
            .build();
        config_card_box.append(&horizontal_code_scroller(&config_code_body));
        config_card_host.append(&config_card_box);
        let config_card = ConfigCardWidgets {
            path_label: config_path_label,
            copy_plain_text: Rc::new(RefCell::new(String::new())),
            code_body: config_code_body,
        };
        appearance_right.append(&sample_card_host);
        appearance_right.append(&config_card_host);

        place_two_columns_with_ratio(
            &appearance_grid,
            &appearance_left,
            &appearance_right,
            metrics::onboarding::APPEARANCE_COLUMN_LEFT_FR,
            metrics::onboarding::COLUMN_RIGHT_FR,
            false,
            false,
        );

        // Step 3: AI and models 12-column grid (7:5 wide, stacked below 840 px)
        let ai_grid = gtk::Grid::builder()
            .column_homogeneous(true)
            .column_spacing(0)
            .row_spacing(metrics::onboarding::COLUMN_GAP_PX as i32)
            .valign(gtk::Align::Start)
            .hexpand(true)
            .visible(false)
            .build();
        let ai_left = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::LG as i32)
            .hexpand(true)
            .build();
        let ai_right = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .hexpand(true)
            .build();

        let ai_head_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(2)
            .build();
        ai_head_box.append(
            &gtk::Label::builder()
                .label("Connect your AI models")
                .xalign(0.0)
                .wrap(true)
                .css_classes(["minga-onboarding-heading"])
                .build(),
        );
        ai_head_box.append(
            &gtk::Label::builder()
                .label("Pick any mix of your existing subscriptions, a company proxy, or direct credentials. You can skip and connect later from Home.")
                .xalign(0.0)
                .wrap(true)
                .css_classes(["minga-onboarding-lead"])
                .build(),
        );
        ai_left.append(&ai_head_box);

        ai_left.append(
            &gtk::Label::builder()
                .label("SUBSCRIPTIONS VIA OFFICIAL PLUGINS")
                .xalign(0.0)
                .css_classes(["minga-onboarding-ai-section-label"])
                .build(),
        );
        let ai_plugins_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(10)
            .homogeneous(true)
            .hexpand(true)
            .build();
        ai_left.append(&ai_plugins_box);

        ai_left.append(
            &gtk::Label::builder()
                .label("BUILT-IN AND ON-DEVICE PROVIDERS")
                .xalign(0.0)
                .css_classes(["minga-onboarding-ai-section-label"])
                .build(),
        );
        let ai_apple_host = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .visible(false)
            .build();
        ai_left.append(&ai_apple_host);

        let ai_oauth_host = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .build();
        ai_left.append(&ai_oauth_host);

        // Persistent Direct API keys card
        let api_keys_card = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::MD as i32)
            .css_classes(["minga-onboarding-ai-card"])
            .build();
        let api_keys_hdr = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();
        let api_keys_title_col = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(1)
            .hexpand(true)
            .build();
        api_keys_title_col.append(
            &gtk::Label::builder()
                .label("Direct API keys")
                .xalign(0.0)
                .single_line_mode(true)
                .css_classes(["minga-onboarding-ai-title"])
                .build(),
        );
        let ai_api_keys_summary_label = gtk::Label::builder()
            .label("No keys saved yet")
            .xalign(0.0)
            .wrap(true)
            .css_classes(["minga-onboarding-ai-meta"])
            .build();
        api_keys_title_col.append(&ai_api_keys_summary_label);
        api_keys_hdr.append(&api_keys_title_col);
        api_keys_card.append(&api_keys_hdr);

        let api_key_form = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();
        let ai_api_key_provider_dropdown = gtk::DropDown::from_strings(&["Anthropic"]);
        ai_api_key_provider_dropdown.add_css_class("minga-onboarding-ai-dropdown");
        ai_api_key_provider_dropdown
            .update_property(&[gtk::accessible::Property::Label("API key provider")]);
        let ai_api_key_password_entry = gtk::PasswordEntry::builder()
            .placeholder_text("Anthropic API key")
            .show_peek_icon(true)
            .hexpand(true)
            .css_classes(["minga-onboarding-ai-password"])
            .build();
        ai_api_key_password_entry
            .update_property(&[gtk::accessible::Property::Label("API key secret")]);
        let ai_api_key_save_btn = gtk::Button::builder()
            .label("Save key")
            .sensitive(false)
            .css_classes(["minga-onboarding-ai-action"])
            .build();
        ai_api_key_save_btn.update_property(&[gtk::accessible::Property::Label("Save API key")]);
        api_key_form.append(&ai_api_key_provider_dropdown);
        api_key_form.append(&ai_api_key_password_entry);
        api_key_form.append(&ai_api_key_save_btn);
        api_keys_card.append(&api_key_form);

        let ai_saved_keys_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .visible(false)
            .build();
        api_keys_card.append(&ai_saved_keys_box);

        let ai_credentials_note_label = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .css_classes(["minga-onboarding-ai-meta"])
            .visible(false)
            .build();
        api_keys_card.append(&ai_credentials_note_label);
        ai_left.append(&api_keys_card);

        // Persistent Add a company gateway card (starts collapsed)
        let ai_gateway_card = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::MD as i32)
            .css_classes(["minga-onboarding-ai-card"])
            .build();
        let ai_gateway_toggle_btn = gtk::Button::builder()
            .css_classes(["minga-onboarding-ai-gateway-toggle"])
            .build();
        ai_gateway_toggle_btn
            .update_property(&[gtk::accessible::Property::Label("Add a company gateway")]);
        let gw_toggle_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();
        let ai_gateway_checkbox_host = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .valign(gtk::Align::Center)
            .build();
        ai_gateway_checkbox_host.append(&build_checkbox_box(false));
        gw_toggle_row.append(&ai_gateway_checkbox_host);
        gw_toggle_row.append(
            &gtk::Label::builder()
                .label("Add a company gateway")
                .xalign(0.0)
                .hexpand(true)
                .single_line_mode(true)
                .css_classes(["minga-onboarding-ai-title"])
                .build(),
        );
        ai_gateway_toggle_btn.set_child(Some(&gw_toggle_row));
        ai_gateway_card.append(&ai_gateway_toggle_btn);

        let ai_gateway_existing_notice = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .css_classes(["minga-onboarding-ai-notice"])
            .visible(false)
            .build();
        ai_gateway_card.append(&ai_gateway_existing_notice);

        let ai_gateway_body = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::MD as i32)
            .visible(false)
            .build();
        let gw_fields_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .build();
        let ai_gateway_name_entry = gtk::Entry::builder()
            .placeholder_text("work")
            .width_chars(10)
            .css_classes(["minga-onboarding-ai-entry"])
            .build();
        ai_gateway_name_entry.update_property(&[gtk::accessible::Property::Label("Gateway name")]);
        let ai_gateway_url_entry = gtk::Entry::builder()
            .placeholder_text("https://llm-proxy.company.internal/v1")
            .hexpand(true)
            .css_classes(["minga-onboarding-ai-entry"])
            .build();
        ai_gateway_url_entry
            .update_property(&[gtk::accessible::Property::Label("Gateway HTTPS base URL")]);
        gw_fields_row.append(&ai_gateway_name_entry);
        gw_fields_row.append(&ai_gateway_url_entry);
        ai_gateway_body.append(&gw_fields_row);

        let gw_token_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();
        let ai_gateway_token_entry = gtk::PasswordEntry::builder()
            .placeholder_text("Bearer token")
            .show_peek_icon(true)
            .hexpand(true)
            .css_classes(["minga-onboarding-ai-password"])
            .build();
        ai_gateway_token_entry
            .update_property(&[gtk::accessible::Property::Label("Gateway bearer token")]);
        let ai_gateway_clear_token_btn = gtk::Button::builder()
            .label("Clear token")
            .css_classes(["minga-onboarding-ai-action"])
            .visible(false)
            .build();
        gw_token_row.append(&ai_gateway_token_entry);
        gw_token_row.append(&ai_gateway_clear_token_btn);
        ai_gateway_body.append(&gw_token_row);

        let ai_gateway_validation_label = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .css_classes(["minga-onboarding-ai-inline-error"])
            .visible(false)
            .build();
        ai_gateway_body.append(&ai_gateway_validation_label);

        let gw_actions_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();
        gw_actions_row.append(
            &gtk::Label::builder()
                .label("New gateway draft: bearer token saved in credentials.json")
                .xalign(0.0)
                .wrap(true)
                .hexpand(true)
                .css_classes(["minga-onboarding-ai-meta"])
                .build(),
        );
        let ai_gateway_discard_btn = gtk::Button::builder()
            .label("Discard draft")
            .css_classes(["minga-onboarding-ai-action"])
            .visible(false)
            .build();
        let ai_gateway_verify_btn = gtk::Button::builder()
            .css_classes(["minga-onboarding-ai-action"])
            .sensitive(false)
            .build();
        let ai_gateway_verify_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .valign(gtk::Align::Center)
            .build();
        ai_gateway_verify_box.append(
            &gtk::Label::builder()
                .label("Verify /models")
                .single_line_mode(true)
                .build(),
        );
        ai_gateway_verify_btn.set_child(Some(&ai_gateway_verify_box));
        ai_gateway_verify_btn
            .update_property(&[gtk::accessible::Property::Label("Verify gateway models")]);
        gw_actions_row.append(&ai_gateway_discard_btn);
        gw_actions_row.append(&ai_gateway_verify_btn);
        ai_gateway_body.append(&gw_actions_row);

        let ai_gateway_status_host = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::SM as i32)
            .visible(false)
            .build();
        ai_gateway_body.append(&ai_gateway_status_host);

        let ai_gateway_models_host = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::SM as i32)
            .visible(false)
            .build();
        ai_gateway_body.append(&ai_gateway_models_host);

        // Manual model settings entry row
        let manual_section = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::SM as i32)
            .build();
        manual_section.append(
            &gtk::Label::builder()
                .label("Manual model settings")
                .xalign(0.0)
                .css_classes(["minga-onboarding-ai-meta"])
                .build(),
        );
        let manual_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .valign(gtk::Align::Center)
            .build();
        let ai_gateway_manual_id_entry = gtk::Entry::builder()
            .placeholder_text("model-id")
            .hexpand(true)
            .css_classes(["minga-onboarding-ai-entry"])
            .build();
        ai_gateway_manual_id_entry
            .update_property(&[gtk::accessible::Property::Label("Manual model id")]);
        let ai_gateway_manual_ctx_entry = gtk::Entry::builder()
            .placeholder_text("ctx")
            .width_chars(7)
            .input_purpose(gtk::InputPurpose::Digits)
            .css_classes(["minga-onboarding-ai-entry"])
            .build();
        ai_gateway_manual_ctx_entry
            .update_property(&[gtk::accessible::Property::Label("Context window")]);
        let ai_gateway_manual_out_entry = gtk::Entry::builder()
            .placeholder_text("max out")
            .width_chars(7)
            .input_purpose(gtk::InputPurpose::Digits)
            .css_classes(["minga-onboarding-ai-entry"])
            .build();
        ai_gateway_manual_out_entry
            .update_property(&[gtk::accessible::Property::Label("Max output tokens")]);
        let ai_gateway_manual_tools_btn = gtk::Button::builder()
            .css_classes(["minga-onboarding-ai-gateway-toggle"])
            .build();
        ai_gateway_manual_tools_btn
            .update_property(&[gtk::accessible::Property::Label("Model supports tools")]);
        let tools_btn_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .valign(gtk::Align::Center)
            .build();
        let ai_gateway_manual_tools_host = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .valign(gtk::Align::Center)
            .build();
        ai_gateway_manual_tools_host.append(&build_checkbox_box(true));
        tools_btn_row.append(&ai_gateway_manual_tools_host);
        tools_btn_row.append(
            &gtk::Label::builder()
                .label("tools")
                .single_line_mode(true)
                .css_classes(["minga-onboarding-ai-meta"])
                .build(),
        );
        ai_gateway_manual_tools_btn.set_child(Some(&tools_btn_row));
        let ai_gateway_manual_add_btn = gtk::Button::builder()
            .label("Add model")
            .css_classes(["minga-onboarding-ai-action"])
            .build();
        manual_row.append(&ai_gateway_manual_id_entry);
        manual_row.append(&ai_gateway_manual_ctx_entry);
        manual_row.append(&ai_gateway_manual_out_entry);
        manual_row.append(&ai_gateway_manual_tools_btn);
        manual_row.append(&ai_gateway_manual_add_btn);
        manual_section.append(&manual_row);

        let ai_gateway_manual_list_host = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::XS as i32)
            .visible(false)
            .build();
        manual_section.append(&ai_gateway_manual_list_host);
        ai_gateway_body.append(&manual_section);

        ai_gateway_card.append(&ai_gateway_body);
        ai_left.append(&ai_gateway_card);

        // Right column: scrollable config.exs Twist preview + truthful unboxed footnote
        let ai_config_scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .propagate_natural_height(true)
            .propagate_natural_width(false)
            .max_content_height(460)
            .hexpand(true)
            .build();
        let ai_config_card_host = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .build();
        ai_config_scroller.set_child(Some(&ai_config_card_host));
        let ai_config_footnote_label = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .css_classes(["minga-onboarding-config-footnote"])
            .visible(false)
            .build();
        ai_right.append(&ai_config_scroller);
        ai_right.append(&ai_config_footnote_label);

        place_two_columns(&ai_grid, &ai_left, &ai_right, false, false);

        // Step 4: Integrations 12-column grid (7:5 wide, stacked below 840 px)
        let integrations_grid = gtk::Grid::builder()
            .column_homogeneous(true)
            .column_spacing(0)
            .row_spacing(metrics::onboarding::COLUMN_GAP_PX as i32)
            .valign(gtk::Align::Start)
            .hexpand(true)
            .visible(false)
            .build();
        let integrations_left = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(14)
            .hexpand(true)
            .build();
        let integrations_right = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .hexpand(true)
            .build();

        let int_head_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(2)
            .build();
        int_head_box.append(
            &gtk::Label::builder()
                .label("Connect external tools and remote compute")
                .xalign(0.0)
                .wrap(true)
                .css_classes(["minga-onboarding-heading"])
                .build(),
        );
        int_head_box.append(
            &gtk::Label::builder()
                .label("Optional. Pair external AI harnesses with your running editor, or install Minga on remote servers over SSH.")
                .xalign(0.0)
                .wrap(true)
                .css_classes(["minga-onboarding-lead"])
                .build(),
        );
        integrations_left.append(&int_head_box);

        // Local MCP server card
        let mcp_card = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::LG as i32)
            .css_classes(["minga-onboarding-ai-card"])
            .build();
        let mcp_top = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(10)
            .build();
        let mcp_title_col = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(2)
            .hexpand(true)
            .build();
        let mcp_title_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();
        mcp_title_row.append(
            &gtk::Label::builder()
                .label("Local MCP server")
                .xalign(0.0)
                .single_line_mode(true)
                .css_classes(["minga-onboarding-ai-title"])
                .build(),
        );
        mcp_title_row.append(
            &gtk::Label::builder()
                .label(":mcp_server")
                .single_line_mode(true)
                .css_classes(["minga-onboarding-ai-tag"])
                .build(),
        );
        mcp_title_col.append(&mcp_title_row);
        let integrations_mcp_summary_label = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .css_classes(["minga-onboarding-ai-meta"])
            .build();
        mcp_title_col.append(&integrations_mcp_summary_label);
        mcp_top.append(&mcp_title_col);

        let mcp_seg_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(0)
            .halign(gtk::Align::Start)
            .valign(gtk::Align::Center)
            .overflow(gtk::Overflow::Hidden)
            .accessible_role(gtk::AccessibleRole::RadioGroup)
            .css_classes(["minga-onboarding-integrations-segmented"])
            .build();
        mcp_seg_box.update_property(&[gtk::accessible::Property::Label("Local MCP server mode")]);
        let build_mcp_seg = |mode: OnboardingMcpMode, pos: i32| {
            let lbl = mcp_mode_label(mode);
            let btn = gtk::Button::builder()
                .label(lbl)
                .accessible_role(gtk::AccessibleRole::Radio)
                .css_classes(["minga-onboarding-integrations-seg-btn"])
                .build();
            btn.update_property(&[gtk::accessible::Property::Label(lbl)]);
            btn.update_relation(&[
                gtk::accessible::Relation::PosInSet(pos),
                gtk::accessible::Relation::SetSize(3),
            ]);
            btn
        };
        let integrations_mcp_mode_btns = [
            build_mcp_seg(OnboardingMcpMode::Off, 1),
            build_mcp_seg(OnboardingMcpMode::ReadOnly, 2),
            build_mcp_seg(OnboardingMcpMode::Sessions, 3),
        ];
        for btn in &integrations_mcp_mode_btns {
            mcp_seg_box.append(btn);
        }
        mcp_top.append(&mcp_seg_box);
        mcp_card.append(&mcp_top);

        let harnesses_section = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::SM as i32)
            .build();
        let integrations_harnesses_flow = gtk::FlowBox::builder()
            .selection_mode(gtk::SelectionMode::None)
            .homogeneous(false)
            .column_spacing(metrics::spacing::MD)
            .row_spacing(metrics::spacing::XS)
            .halign(gtk::Align::Start)
            .max_children_per_line(8)
            .build();
        let integrations_harnesses_footnote_label = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .css_classes(["minga-onboarding-integrations-harness-footnote"])
            .visible(false)
            .build();
        let integrations_harnesses_results_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::XS as i32)
            .visible(false)
            .build();
        harnesses_section.append(&integrations_harnesses_flow);
        harnesses_section.append(&integrations_harnesses_footnote_label);
        harnesses_section.append(&integrations_harnesses_results_box);
        mcp_card.append(&harnesses_section);
        integrations_left.append(&mcp_card);

        // Remote headless servers card
        let integrations_remote_card = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(10)
            .css_classes(["minga-onboarding-ai-card"])
            .build();
        let remote_hdr = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(2)
            .build();
        let remote_title_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();
        remote_title_row.append(
            &gtk::Label::builder()
                .label("Remote headless servers")
                .xalign(0.0)
                .single_line_mode(true)
                .css_classes(["minga-onboarding-ai-title"])
                .build(),
        );
        remote_title_row.append(
            &gtk::Label::builder()
                .label("minga remote setup")
                .single_line_mode(true)
                .css_classes(["minga-onboarding-ai-tag"])
                .build(),
        );
        remote_hdr.append(&remote_title_row);
        remote_hdr.append(
            &gtk::Label::builder()
                .label("Install Minga's headless daemon over SSH so agents keep running after you disconnect.")
                .xalign(0.0)
                .wrap(true)
                .css_classes(["minga-onboarding-ai-meta"])
                .build(),
        );
        integrations_remote_card.append(&remote_hdr);

        let remote_input_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();
        let integrations_remote_entry = gtk::Entry::builder()
            .placeholder_text("user@devbox or user@host:2222")
            .width_chars(8)
            .hexpand(true)
            .css_classes(["minga-onboarding-ai-entry"])
            .build();
        integrations_remote_entry
            .update_property(&[gtk::accessible::Property::Label("SSH remote server target")]);
        let integrations_remote_add_btn = gtk::Button::builder()
            .label("+ Add server")
            .sensitive(false)
            .css_classes(["minga-onboarding-integrations-add-btn"])
            .build();
        integrations_remote_add_btn
            .update_property(&[gtk::accessible::Property::Label("Add remote server")]);
        remote_input_row.append(&integrations_remote_entry);
        remote_input_row.append(&integrations_remote_add_btn);
        integrations_remote_card.append(&remote_input_row);

        let integrations_remote_error_label = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .css_classes(["minga-onboarding-ai-inline-error"])
            .visible(false)
            .build();
        integrations_remote_card.append(&integrations_remote_error_label);

        let integrations_remote_chips_box = gtk::FlowBox::builder()
            .selection_mode(gtk::SelectionMode::None)
            .homogeneous(false)
            .column_spacing(metrics::spacing::SM)
            .row_spacing(metrics::spacing::SM)
            .halign(gtk::Align::Start)
            .max_children_per_line(6)
            .visible(false)
            .build();
        integrations_remote_card.append(&integrations_remote_chips_box);
        integrations_left.append(&integrations_remote_card);

        // Right column: scrollable config.exs Twist preview highlighting :mcp_server
        let integrations_config_scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .propagate_natural_height(true)
            .propagate_natural_width(false)
            .max_content_height(460)
            .hexpand(true)
            .build();
        let integrations_config_card_host = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .build();
        integrations_config_scroller.set_child(Some(&integrations_config_card_host));
        integrations_right.append(&integrations_config_scroller);

        place_two_columns(
            &integrations_grid,
            &integrations_left,
            &integrations_right,
            false,
            false,
        );

        // Step 5: Extras 12-column grid (7:5 wide, stacked below 840 px)
        let extras_grid = gtk::Grid::builder()
            .column_homogeneous(true)
            .column_spacing(0)
            .row_spacing(metrics::onboarding::COLUMN_GAP_PX as i32)
            .valign(gtk::Align::Start)
            .hexpand(true)
            .visible(false)
            .build();
        let extras_left = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::LG as i32)
            .hexpand(true)
            .build();
        let extras_right = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .hexpand(true)
            .build();

        let extras_head_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(2)
            .build();
        extras_head_box.append(
            &gtk::Label::builder()
                .label("Final touches and safety defaults")
                .xalign(0.0)
                .wrap(true)
                .css_classes(["minga-onboarding-heading"])
                .build(),
        );
        extras_head_box.append(
            &gtk::Label::builder()
                .label("Review your shell command, agent safety posture, and optional editor extensions before launching Home.")
                .xalign(0.0)
                .wrap(true)
                .css_classes(["minga-onboarding-lead"])
                .build(),
        );
        extras_left.append(&extras_head_box);

        // Two side-by-side compact top cards (stack vertically below 840 px)
        let extras_top_cards_grid = gtk::Grid::builder()
            .column_homogeneous(true)
            .column_spacing(0)
            .row_spacing(10)
            .hexpand(true)
            .build();

        // Top Card 1: Install minga CLI
        let extras_cli_card = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::MD as i32)
            .hexpand(true)
            .css_classes(["minga-onboarding-extras-top-card"])
            .build();
        let cli_hdr = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();
        cli_hdr.append(
            &gtk::Label::builder()
                .label("Install minga CLI")
                .xalign(0.0)
                .hexpand(true)
                .wrap(true)
                .css_classes(["minga-onboarding-ai-title"])
                .build(),
        );
        let extras_cli_toggle_btn = gtk::Button::builder()
            .accessible_role(gtk::AccessibleRole::Checkbox)
            .valign(gtk::Align::Center)
            .css_classes(["minga-onboarding-extras-check-btn"])
            .build();
        extras_cli_toggle_btn
            .update_property(&[gtk::accessible::Property::Label("Install minga CLI")]);
        let extras_cli_checkbox_host = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .valign(gtk::Align::Center)
            .build();
        extras_cli_checkbox_host.append(&build_checkbox_box(false));
        extras_cli_toggle_btn.set_child(Some(&extras_cli_checkbox_host));
        let extras_cli_installed_badge = gtk::Label::builder()
            .label("Installed")
            .single_line_mode(true)
            .valign(gtk::Align::Center)
            .css_classes([
                "minga-onboarding-extras-badge",
                "minga-onboarding-extras-badge-done",
            ])
            .visible(false)
            .build();
        cli_hdr.append(&extras_cli_toggle_btn);
        cli_hdr.append(&extras_cli_installed_badge);
        extras_cli_card.append(&cli_hdr);
        extras_cli_card.append(
            &gtk::Label::builder()
                .label("Symlinks minga into PATH for <tt>minga .</tt> and <tt>minga mcp</tt>.")
                .use_markup(true)
                .xalign(0.0)
                .wrap(true)
                .css_classes(["minga-onboarding-ai-meta"])
                .build(),
        );
        let extras_cli_status_label = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .css_classes(["minga-onboarding-ai-meta"])
            .visible(false)
            .build();
        extras_cli_card.append(&extras_cli_status_label);

        // Top Card 2: Agent safety
        let extras_safety_card = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::MD as i32)
            .hexpand(true)
            .css_classes(["minga-onboarding-extras-top-card"])
            .build();
        let safety_hdr = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .valign(gtk::Align::Center)
            .build();
        safety_hdr.append(
            &gtk::Label::builder()
                .label("Agent safety")
                .xalign(0.0)
                .hexpand(true)
                .single_line_mode(true)
                .ellipsize(pango::EllipsizeMode::End)
                .css_classes(["minga-onboarding-ai-title"])
                .build(),
        );
        let extras_sandbox_toggle_btn = gtk::Button::builder()
            .accessible_role(gtk::AccessibleRole::Checkbox)
            .valign(gtk::Align::Center)
            .css_classes(["minga-onboarding-extras-check-btn"])
            .build();
        extras_sandbox_toggle_btn
            .update_property(&[gtk::accessible::Property::Label("OS Sandbox")]);
        let sandbox_btn_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .valign(gtk::Align::Center)
            .build();
        let extras_sandbox_checkbox_host = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .valign(gtk::Align::Center)
            .build();
        extras_sandbox_checkbox_host.append(&build_checkbox_box(false));
        sandbox_btn_row.append(&extras_sandbox_checkbox_host);
        sandbox_btn_row.append(
            &gtk::Label::builder()
                .label("OS Sandbox")
                .single_line_mode(true)
                .ellipsize(pango::EllipsizeMode::End)
                .css_classes(["minga-onboarding-ai-meta"])
                .build(),
        );
        extras_sandbox_toggle_btn.set_child(Some(&sandbox_btn_row));
        let extras_sandbox_info_icon = build_info_icon(13, DEFAULT_SANDBOX_TOOLTIP);
        safety_hdr.append(&extras_sandbox_toggle_btn);
        safety_hdr.append(&extras_sandbox_info_icon);
        extras_safety_card.append(&safety_hdr);

        let approval_seg_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(0)
            .homogeneous(true)
            .hexpand(true)
            .overflow(gtk::Overflow::Hidden)
            .accessible_role(gtk::AccessibleRole::RadioGroup)
            .css_classes(["minga-onboarding-extras-approval-seg"])
            .build();
        approval_seg_box
            .update_property(&[gtk::accessible::Property::Label("Agent approval policy")]);
        let build_approval_btn = |mode: OnboardingApprovalMode, pos: i32| {
            let lbl = approval_mode_label(mode);
            let lbl_widget = gtk::Label::builder()
                .label(lbl)
                .xalign(0.5)
                .single_line_mode(true)
                .ellipsize(pango::EllipsizeMode::End)
                .build();
            let btn = gtk::Button::builder()
                .child(&lbl_widget)
                .hexpand(true)
                .accessible_role(gtk::AccessibleRole::Radio)
                .css_classes(["minga-onboarding-extras-approval-btn"])
                .build();
            btn.update_property(&[gtk::accessible::Property::Label(lbl)]);
            btn.update_relation(&[
                gtk::accessible::Relation::PosInSet(pos),
                gtk::accessible::Relation::SetSize(2),
            ]);
            btn
        };
        let extras_approval_btns = [
            build_approval_btn(OnboardingApprovalMode::None, 1),
            build_approval_btn(OnboardingApprovalMode::Destructive, 2),
        ];
        for btn in &extras_approval_btns {
            approval_seg_box.append(btn);
        }
        extras_safety_card.append(&approval_seg_box);

        let extras_approval_preserved_label = gtk::Label::builder()
            .label("Preserving your existing approval policy (:all) until you choose one above.")
            .xalign(0.0)
            .wrap(true)
            .css_classes(["minga-onboarding-ai-meta"])
            .visible(false)
            .build();
        extras_safety_card.append(&extras_approval_preserved_label);

        let extras_sandbox_status_label = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .css_classes(["minga-onboarding-extras-sandbox-unavailable"])
            .visible(false)
            .build();
        extras_safety_card.append(&extras_sandbox_status_label);

        place_extras_top_cards(
            &extras_top_cards_grid,
            &extras_cli_card,
            &extras_safety_card,
            false,
            false,
        );
        extras_left.append(&extras_top_cards_grid);

        // Optional editor extensions card
        let extras_ext_card = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(10)
            .css_classes(["minga-onboarding-extras-ext-card"])
            .build();
        let ext_hdr = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();
        ext_hdr.append(
            &gtk::Label::builder()
                .label("Optional editor extensions")
                .xalign(0.0)
                .hexpand(true)
                .wrap(true)
                .css_classes(["minga-onboarding-ai-title"])
                .build(),
        );
        let source_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();
        source_row.append(
            &gtk::Label::builder()
                .label("Install via")
                .single_line_mode(true)
                .ellipsize(pango::EllipsizeMode::End)
                .css_classes(["minga-onboarding-ai-meta"])
                .build(),
        );
        let source_seg_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(0)
            .valign(gtk::Align::Center)
            .overflow(gtk::Overflow::Hidden)
            .accessible_role(gtk::AccessibleRole::RadioGroup)
            .css_classes(["minga-onboarding-extras-source-seg"])
            .build();
        source_seg_box.update_property(&[gtk::accessible::Property::Label("Extension source")]);
        let build_source_btn = |source: OnboardingExtensionSource, pos: i32| {
            let lbl = extension_source_label(source);
            let btn = gtk::Button::builder()
                .label(lbl)
                .accessible_role(gtk::AccessibleRole::Radio)
                .css_classes(["minga-onboarding-extras-source-btn"])
                .build();
            btn.update_property(&[gtk::accessible::Property::Label(lbl)]);
            btn.update_relation(&[
                gtk::accessible::Relation::PosInSet(pos),
                gtk::accessible::Relation::SetSize(2),
            ]);
            btn
        };
        let extras_source_btns = [
            build_source_btn(OnboardingExtensionSource::Hex, 1),
            build_source_btn(OnboardingExtensionSource::Git, 2),
        ];
        for btn in &extras_source_btns {
            source_seg_box.append(btn);
        }
        source_row.append(&source_seg_box);
        ext_hdr.append(&source_row);
        extras_ext_card.append(&ext_hdr);

        let extras_extensions_list = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::SM as i32)
            .build();
        extras_ext_card.append(&extras_extensions_list);

        let extras_ext_source_note_label = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .css_classes(["minga-onboarding-ai-meta"])
            .visible(false)
            .build();
        extras_ext_card.append(&extras_ext_source_note_label);
        extras_left.append(&extras_ext_card);

        // Right column: config.exs Twist preview (hugging short content) + borderless ON FINISH checklist
        let extras_config_scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .propagate_natural_height(true)
            .propagate_natural_width(false)
            .max_content_height(380)
            .hexpand(true)
            .build();
        let extras_config_card_host = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .build();
        extras_config_scroller.set_child(Some(&extras_config_card_host));
        extras_right.append(&extras_config_scroller);

        let extras_checklist_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::SM as i32)
            .css_classes(["minga-onboarding-extras-checklist"])
            .visible(false)
            .build();
        let checklist_hdr = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();
        let extras_checklist_heading_label = gtk::Label::builder()
            .label("ON FINISH")
            .xalign(0.0)
            .hexpand(true)
            .wrap(true)
            .css_classes(["minga-onboarding-extras-checklist-header"])
            .build();
        let extras_checklist_ready_label = gtk::Label::builder()
            .label("Ready for Home")
            .single_line_mode(true)
            .css_classes(["minga-onboarding-ai-meta"])
            .visible(false)
            .build();
        checklist_hdr.append(&extras_checklist_heading_label);
        checklist_hdr.append(&extras_checklist_ready_label);
        extras_checklist_box.append(&checklist_hdr);

        let extras_checklist_rows_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::SM as i32)
            .accessible_role(gtk::AccessibleRole::List)
            .build();
        extras_checklist_rows_box
            .update_property(&[gtk::accessible::Property::Label("On finish tasks")]);
        extras_checklist_box.append(&extras_checklist_rows_box);

        let extras_restart_banner = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .css_classes(["minga-onboarding-extras-restart-banner"])
            .visible(false)
            .build();
        let extras_restart_label = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .hexpand(true)
            .build();
        extras_restart_banner.append(&extras_restart_label);
        extras_checklist_box.append(&extras_restart_banner);
        extras_right.append(&extras_checklist_box);

        place_two_columns(&extras_grid, &extras_left, &extras_right, false, false);

        let fallback_step_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::MD as i32)
            .visible(false)
            .build();

        body_inner.append(&keys_grid);
        body_inner.append(&appearance_grid);
        body_inner.append(&ai_grid);
        body_inner.append(&integrations_grid);
        body_inner.append(&extras_grid);
        body_inner.append(&fallback_step_box);
        body_outer.append(&body_inner);
        scroller.set_child(Some(&body_outer));

        // ── Zone 3: Pinned Footer ──────────────────────────────────────────
        let footer_outer = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .hexpand(true)
            .css_classes(["minga-onboarding-footer"])
            .build();
        let footer_inner = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::LG as i32)
            .halign(gtk::Align::Fill)
            .hexpand(true)
            .valign(gtk::Align::Center)
            .build();
        let footer_hints = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(14)
            .valign(gtk::Align::Center)
            .build();
        let extras_footer_status_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .valign(gtk::Align::Center)
            .visible(false)
            .build();
        let footer_spacer = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .hexpand(true)
            .build();
        let footer_btns = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();
        let back_btn = gtk::Button::builder()
            .css_classes(["minga-onboarding-btn-secondary"])
            .visible(false)
            .build();
        let back_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();
        back_btn.set_child(Some(&back_box));
        let footer_retry_btn = gtk::Button::builder()
            .label("Retry failed")
            .css_classes(["minga-onboarding-btn-secondary"])
            .visible(false)
            .build();
        let next_btn = gtk::Button::builder()
            .css_classes(["minga-onboarding-btn-primary"])
            .build();
        let next_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();
        next_btn.set_child(Some(&next_box));
        footer_btns.append(&footer_retry_btn);
        footer_btns.append(&next_btn);
        footer_inner.append(&back_btn);
        footer_inner.append(&extras_footer_status_box);
        footer_inner.append(&footer_hints);
        footer_inner.append(&footer_spacer);
        footer_inner.append(&footer_btns);
        footer_outer.append(&footer_inner);

        shell_col.append(&header_outer);
        shell_col.append(&scroller);
        shell_col.append(&footer_outer);
        root.set_child(Some(&shell_col));

        // Non-targeting sizer tracks actual pane width to enforce `1080 px` cap and `< 840 px` collapse.
        let sizer = gtk::DrawingArea::builder()
            .hexpand(true)
            .vexpand(true)
            .can_target(false)
            .focusable(false)
            .accessible_role(gtk::AccessibleRole::Presentation)
            .build();
        root.add_overlay(&sizer);

        let inner = Rc::new(OnboardingInner {
            sink,
            root,
            error_banner,
            error_label,
            finish_banner,
            finish_status_label,
            finish_detail_label,
            finish_restart_label,
            finish_retry_btn,
            finish_home_btn,
            header_subtitle,
            skip_btn,
            skip_box,
            step_bar,
            step_cards: RefCell::new(Vec::new()),
            keys_grid,
            keys_left,
            keys_choices_box,
            editing_model_cards: RefCell::new(Vec::new()),
            keys_right,
            appearance_grid,
            appearance_left,
            appearance_right,
            fallback_step_box,
            theme_row,
            theme_cards: RefCell::new(Vec::new()),
            font_subtitle_box,
            ligatures_btn,
            font_dropdown,
            font_size_minus,
            font_size_entry,
            font_size_plus,
            custom_font_row,
            custom_font_entry,
            custom_font_status_label,
            sample_card,
            config_card_host,
            config_card,
            ai_grid,
            ai_left,
            ai_right,
            ai_plugins_box,
            ai_apple_host,
            ai_oauth_host,
            ai_oauth_button: RefCell::new(None),
            ai_api_keys_summary_label,
            ai_api_key_provider_dropdown,
            ai_api_key_password_entry,
            ai_api_key_save_btn,
            ai_saved_keys_box,
            ai_credentials_note_label,
            ai_gateway_card,
            ai_gateway_toggle_btn,
            ai_gateway_checkbox_host,
            ai_gateway_existing_notice,
            ai_gateway_body,
            ai_gateway_name_entry,
            ai_gateway_url_entry,
            ai_gateway_token_entry,
            ai_gateway_clear_token_btn,
            ai_gateway_validation_label,
            ai_gateway_verify_btn,
            ai_gateway_verify_box,
            ai_gateway_discard_btn,
            ai_gateway_status_host,
            ai_gateway_models_host,
            ai_gateway_manual_id_entry,
            ai_gateway_manual_ctx_entry,
            ai_gateway_manual_out_entry,
            ai_gateway_manual_tools_btn,
            ai_gateway_manual_tools_host,
            ai_gateway_manual_add_btn,
            ai_gateway_manual_list_host,
            ai_config_scroller,
            ai_config_card_host,
            ai_config_footnote_label,
            integrations_grid,
            integrations_left,
            integrations_right,
            integrations_mcp_mode_btns,
            integrations_mcp_summary_label,
            integrations_harnesses_flow,
            integrations_harnesses_footnote_label,
            integrations_harnesses_results_box,
            integrations_remote_card,
            integrations_remote_entry,
            integrations_remote_add_btn,
            integrations_remote_error_label,
            integrations_remote_chips_box,
            integrations_config_scroller,
            integrations_config_card_host,
            extras_grid,
            extras_left,
            extras_right,
            extras_top_cards_grid,
            extras_cli_card,
            extras_cli_toggle_btn,
            extras_cli_checkbox_host,
            extras_cli_installed_badge,
            extras_cli_status_label,
            extras_safety_card,
            extras_sandbox_toggle_btn,
            extras_sandbox_checkbox_host,
            extras_sandbox_info_icon,
            extras_approval_btns,
            extras_approval_preserved_label,
            extras_sandbox_status_label,
            extras_source_btns,
            extras_extensions_list,
            extras_ext_source_note_label,
            extras_config_scroller,
            extras_config_card_host,
            extras_checklist_box,
            extras_checklist_heading_label,
            extras_checklist_ready_label,
            extras_checklist_rows_box,
            extras_restart_banner,
            extras_restart_label,
            extras_footer_status_box,
            footer_hints,
            back_btn,
            back_box,
            footer_retry_btn,
            next_btn,
            next_box,
            pane_width: Cell::new(0),
            collapsed: Cell::new(false),
            applying_focus: Cell::new(false),
            pending_custom_font_focus: Cell::new(false),
            next_font_selection_seq: Cell::new(0),
            pending_font_selection: RefCell::new(None),
            popup_session_active: Cell::new(false),
            popup_epoch: Cell::new(0),
            custom_activated_in_popup: Cell::new(false),
            applying_custom_text: Cell::new(false),
            applying_font_size: Cell::new(false),
            applying_fonts: Cell::new(false),
            applying_ai_text: Cell::new(false),
            applying_ai_providers: Cell::new(false),
            applying_integrations_text: Cell::new(false),
            next_btn_is_home: Cell::new(false),
            copy_feedback_gen: Cell::new(0),
            copy_feedback_active: Cell::new(false),
            copy_buttons: RefCell::new(Vec::new()),
            ai_manual_tools: Cell::new(true),
            last_ai_provider_ids: RefCell::new(Vec::new()),
            last_ai_provider_labels: RefCell::new(Vec::new()),
            last_ai_twist_key: RefCell::new(String::new()),
            last_integrations_twist_key: RefCell::new(String::new()),
            last_extras_twist_key: RefCell::new(String::new()),
            last_remote_host_ids: RefCell::new(Vec::new()),
            last_gateway_url: RefCell::new(String::new()),
            ai_plugin_buttons: RefCell::new(Vec::new()),
            ai_gateway_model_buttons: RefCell::new(Vec::new()),
            integrations_harness_buttons: RefCell::new(Vec::new()),
            integrations_remote_remove_buttons: RefCell::new(Vec::new()),
            extras_extension_buttons: RefCell::new(Vec::new()),
            last_font_labels: RefCell::new(Vec::new()),
            last_font_values: RefCell::new(Vec::new()),
            last_font_size: Cell::new(13),
            last_ligatures: Cell::new(true),
            discovered_fonts: RefCell::new(None),
            last_payload: RefCell::new(None),
        });

        inner
            .copy_buttons
            .borrow_mut()
            .push(config_copy_btn.downgrade());
        {
            let plain = Rc::clone(&inner.config_card.copy_plain_text);
            let weak = Rc::downgrade(&inner);
            config_copy_btn.connect_clicked(move |btn| {
                let text = plain.borrow().clone();
                btn.clipboard().set_text(&text);
                if let Some(inner) = weak.upgrade() {
                    inner.sink.action(copy_config_preview_action());
                    inner.trigger_copy_feedback();
                }
            });
        }
        inner.connect_signals(&header_inner, &body_inner, &footer_inner, &sizer);
        OnboardingSurface { inner }
    }

    /// Root overlay widget mounted at window level above panes, drawers, and modeline.
    pub fn widget(&self) -> gtk::Widget {
        self.inner.root.clone().upcast()
    }

    /// Returns true while the onboarding wizard is visible and owns keyboard input.
    pub fn owns_input(&self) -> bool {
        self.inner.root.is_visible()
    }

    /// Returns true while onboarding is visible and GTK focus currently sits inside the wizard or an open dropdown popover owned by it.
    pub fn focus_inside(&self) -> bool {
        self.inner.focus_inside()
    }

    /// Handles a window-level key press while onboarding is open so no keys leak behind it.
    /// Returns `None` when hidden.
    pub fn route_key_press(
        &self,
        keyval: gdk::Key,
        state: gdk::ModifierType,
    ) -> Option<glib::Propagation> {
        self.inner.route_key_press(keyval, state)
    }

    /// Updates onboarding visibility and content from the latest published `Chrome`.
    pub fn present(&self, chrome: &Chrome) {
        let is_light = chrome
            .theme()
            .color(ColorRole::Surface.slot())
            .is_some_and(is_light_rgb);
        if is_light {
            self.inner.root.add_css_class("minga-light-theme");
        } else {
            self.inner.root.remove_css_class("minga-light-theme");
        }

        let Some(onboarding) = chrome.onboarding() else {
            self.inner.hide();
            return;
        };
        if onboarding.visible == 0 {
            self.inner.hide();
            return;
        }
        let was_visible = self.inner.root.is_visible();
        if !was_visible {
            self.inner.root.set_visible(true);
            self.inner.send_discovered_fonts();
        }
        let changed = self.inner.last_payload.borrow().as_ref() != Some(onboarding);
        if changed {
            self.inner.render(onboarding);
            *self.inner.last_payload.borrow_mut() = Some(onboarding.clone());
        }
        if !was_visible && onboarding.appearance.custom_font_focused == 0 && !self.focus_inside() {
            self.inner.applying_focus.set(true);
            self.inner.root.grab_focus();
            self.inner.applying_focus.set(false);
        }
    }
}

fn toggle_css_class(widget: &impl IsA<gtk::Widget>, class: &str, active: bool) {
    if active {
        widget.add_css_class(class);
    } else {
        widget.remove_css_class(class);
    }
}

fn set_label_if_changed(label: &gtk::Label, text: &str) {
    if label.label().as_str() != text {
        label.set_label(text);
    }
}

fn update_accessible_label_and_description(button: &gtk::Button, label: &str, desc: &str) {
    button.update_property(&[gtk::accessible::Property::Label(label)]);
    if desc.is_empty() {
        button.reset_property(gtk::AccessibleProperty::Description);
    } else {
        button.update_property(&[gtk::accessible::Property::Description(desc)]);
    }
}

/// Maps a boolean selection/pressed flag to GTK4's accessible tristate.
pub fn accessible_tristate(active: bool) -> gtk::AccessibleTristate {
    if active {
        gtk::AccessibleTristate::True
    } else {
        gtk::AccessibleTristate::False
    }
}

fn reconcile_cards<T, K: PartialEq>(
    container: &gtk::Box,
    cards: &mut Vec<T>,
    desired_keys: Vec<K>,
    key_of: impl Fn(&T) -> &K,
    widget_of: impl Fn(&T) -> &gtk::Button,
    mut build: impl FnMut(&K) -> T,
) {
    if cards.len() == desired_keys.len()
        && cards.iter().zip(&desired_keys).all(|(c, k)| key_of(c) == k)
    {
        return;
    }

    let mut existing = std::mem::take(cards);
    let mut kept = Vec::with_capacity(desired_keys.len());
    for key in &desired_keys {
        if let Some(pos) = existing.iter().position(|c| key_of(c) == key) {
            kept.push(existing.swap_remove(pos));
        } else {
            let card = build(key);
            container.append(widget_of(&card));
            kept.push(card);
        }
    }
    for obsolete in existing {
        container.remove(widget_of(&obsolete));
    }

    let mut prev: Option<gtk::Widget> = None;
    for card in &kept {
        let btn_widget: gtk::Widget = widget_of(card).clone().upcast();
        container.reorder_child_after(&btn_widget, prev.as_ref());
        prev = Some(btn_widget);
    }
    *cards = kept;
}

fn find_descendant_of_type<W: IsA<gtk::Widget>>(root: &impl IsA<gtk::Widget>) -> Option<W> {
    let mut child = root.first_child();
    while let Some(widget) = child {
        let next = widget.next_sibling();
        if widget.is::<W>() {
            return widget.downcast::<W>().ok();
        }
        if let Some(found) = find_descendant_of_type::<W>(&widget) {
            return Some(found);
        }
        child = next;
    }
    None
}

fn entry_has_focus(entry: &gtk::Entry) -> bool {
    entry.has_focus() || entry.delegate().is_some_and(|d| d.has_focus())
}

fn password_entry_has_focus(entry: &gtk::PasswordEntry) -> bool {
    entry.has_focus() || entry.delegate().is_some_and(|d| d.has_focus())
}

fn set_entry_text_preserving_end(entry: &gtk::Entry, text: &str) {
    EditableExt::set_text(entry, text);
    EditableExt::set_position(entry, text.chars().count() as i32);
}

fn build_checkbox_box(checked: bool) -> gtk::Box {
    let size = metrics::onboarding::AI_CHECKBOX_SIZE_PX as i32;
    let bx = gtk::Box::builder()
        .halign(gtk::Align::Center)
        .valign(gtk::Align::Center)
        .width_request(size)
        .height_request(size)
        .css_classes(["minga-onboarding-ai-checkbox"])
        .build();
    if checked {
        bx.add_css_class("minga-onboarding-ai-checkbox-checked");
        let area = gtk::DrawingArea::builder()
            .content_width(size)
            .content_height(size)
            .halign(gtk::Align::Center)
            .valign(gtk::Align::Center)
            .accessible_role(gtk::AccessibleRole::Presentation)
            .build();
        area.set_draw_func(|widget, cr, w, h| {
            let c = widget.color();
            cr.set_source_rgba(
                f64::from(c.red()),
                f64::from(c.green()),
                f64::from(c.blue()),
                f64::from(c.alpha()),
            );
            cr.set_line_width(1.8);
            cr.set_line_cap(cairo::LineCap::Round);
            cr.set_line_join(cairo::LineJoin::Round);
            let fw = f64::from(w);
            let fh = f64::from(h);
            cr.move_to(fw * 0.22, fh * 0.52);
            cr.line_to(fw * 0.42, fh * 0.72);
            cr.line_to(fw * 0.79, fh * 0.30);
            let _ = cr.stroke();
        });
        bx.append(&area);
    }
    bx
}

fn format_token_count(count: u32) -> String {
    if count >= 1_000_000 && count.is_multiple_of(1_000_000) {
        format!("{}M", count / 1_000_000)
    } else if count >= 1_000 && count.is_multiple_of(1_000) {
        format!("{}k", count / 1_000)
    } else {
        count.to_string()
    }
}

fn place_two_columns(
    grid: &gtk::Grid,
    left: &gtk::Box,
    right: &gtk::Box,
    collapsed: bool,
    reattach: bool,
) {
    place_two_columns_with_ratio(
        grid,
        left,
        right,
        metrics::onboarding::COLUMN_LEFT_FR,
        metrics::onboarding::COLUMN_RIGHT_FR,
        collapsed,
        reattach,
    );
}

fn place_two_columns_with_ratio(
    grid: &gtk::Grid,
    left: &gtk::Box,
    right: &gtk::Box,
    left_fr: i32,
    right_fr: i32,
    collapsed: bool,
    reattach: bool,
) {
    if reattach {
        grid.remove(left);
        grid.remove(right);
    }
    let total_fr = left_fr + right_fr;
    if collapsed {
        left.set_margin_end(0);
        right.set_margin_start(0);
        grid.attach(left, 0, 0, total_fr, 1);
        grid.attach(right, 0, 1, total_fr, 1);
    } else {
        let half_gap_l = (metrics::onboarding::COLUMN_GAP_PX / 2) as i32;
        let half_gap_r = (metrics::onboarding::COLUMN_GAP_PX as i32) - half_gap_l;
        left.set_margin_end(half_gap_l);
        right.set_margin_start(half_gap_r);
        grid.attach(left, 0, 0, left_fr, 1);
        grid.attach(right, left_fr, 0, right_fr, 1);
    }
}

fn place_extras_top_cards(
    grid: &gtk::Grid,
    cli_card: &gtk::Box,
    safety_card: &gtk::Box,
    collapsed: bool,
    reattach: bool,
) {
    if reattach {
        grid.remove(cli_card);
        grid.remove(safety_card);
    }
    if collapsed {
        cli_card.set_margin_end(0);
        safety_card.set_margin_start(0);
        grid.attach(cli_card, 0, 0, 2, 1);
        grid.attach(safety_card, 0, 1, 2, 1);
    } else {
        cli_card.set_margin_end(5);
        safety_card.set_margin_start(5);
        grid.attach(cli_card, 0, 0, 1, 1);
        grid.attach(safety_card, 1, 0, 1, 1);
    }
}

fn build_info_icon(size: i32, tooltip: &str) -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_width(size)
        .content_height(size)
        .halign(gtk::Align::Center)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Img)
        .css_classes(["minga-onboarding-extras-info-icon"])
        .build();
    area.set_tooltip_text(Some(tooltip));
    area.update_property(&[
        gtk::accessible::Property::Label("OS Sandbox details"),
        gtk::accessible::Property::Description(tooltip),
    ]);
    area.set_draw_func(|widget, cr, w, h| {
        let c = widget.color();
        cr.set_source_rgba(
            f64::from(c.red()),
            f64::from(c.green()),
            f64::from(c.blue()),
            f64::from(c.alpha()),
        );
        let cx = f64::from(w) / 2.0;
        let cy = f64::from(h) / 2.0;
        let r = cx.min(cy) - 1.0;
        cr.set_line_width(1.1);
        cr.arc(cx, cy, r, 0.0, TAU);
        let _ = cr.stroke();
        cr.arc(cx, cy - r * 0.42, 0.85, 0.0, TAU);
        let _ = cr.fill();
        cr.set_line_cap(cairo::LineCap::Round);
        cr.move_to(cx, cy - r * 0.06);
        cr.line_to(cx, cy + r * 0.48);
        let _ = cr.stroke();
    });
    area
}

fn build_extras_task_circle_x(size: i32, css_class: &str) -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_width(size)
        .content_height(size)
        .halign(gtk::Align::Center)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .css_classes([css_class])
        .build();
    area.set_draw_func(|widget, cr, w, h| {
        let c = widget.color();
        cr.set_source_rgba(
            f64::from(c.red()),
            f64::from(c.green()),
            f64::from(c.blue()),
            f64::from(c.alpha()),
        );
        let cx = f64::from(w) / 2.0;
        let cy = f64::from(h) / 2.0;
        let r = cx.min(cy) - 1.0;
        cr.set_line_width(1.3);
        cr.set_line_cap(cairo::LineCap::Round);
        cr.arc(cx, cy, r, 0.0, TAU);
        let _ = cr.stroke();
        let d = r * 0.42;
        cr.move_to(cx - d, cy - d);
        cr.line_to(cx + d, cy + d);
        cr.move_to(cx + d, cy - d);
        cr.line_to(cx - d, cy + d);
        let _ = cr.stroke();
    });
    area
}

fn build_extras_task_icon(status: OnboardingFinishTaskStatus) -> gtk::Widget {
    let size = 12;
    match status {
        OnboardingFinishTaskStatus::Pending => {
            let area = gtk::DrawingArea::builder()
                .content_width(size)
                .content_height(size)
                .halign(gtk::Align::Center)
                .valign(gtk::Align::Center)
                .accessible_role(gtk::AccessibleRole::Presentation)
                .css_classes(["minga-onboarding-extras-icon-pending"])
                .build();
            area.set_draw_func(|widget, cr, w, h| {
                let c = widget.color();
                cr.set_source_rgba(
                    f64::from(c.red()),
                    f64::from(c.green()),
                    f64::from(c.blue()),
                    f64::from(c.alpha()),
                );
                let cx = f64::from(w) / 2.0;
                let cy = f64::from(h) / 2.0;
                let r = cx.min(cy) - 1.2;
                cr.set_line_width(1.35);
                cr.arc(cx, cy, r, 0.0, TAU);
                let _ = cr.stroke();
            });
            area.upcast()
        }
        OnboardingFinishTaskStatus::Running | OnboardingFinishTaskStatus::Background => {
            build_orbit_indicator(size).upcast()
        }
        OnboardingFinishTaskStatus::Done => {
            build_extras_check_icon(size, "minga-onboarding-extras-icon-done").upcast()
        }
        OnboardingFinishTaskStatus::SavedForNextLaunch => {
            build_extras_check_icon(size, "minga-onboarding-extras-icon-warning").upcast()
        }
        OnboardingFinishTaskStatus::Blocked => {
            let area = gtk::DrawingArea::builder()
                .content_width(size)
                .content_height(size)
                .halign(gtk::Align::Center)
                .valign(gtk::Align::Center)
                .accessible_role(gtk::AccessibleRole::Presentation)
                .css_classes(["minga-onboarding-extras-icon-blocked"])
                .build();
            area.set_draw_func(|widget, cr, w, h| {
                let c = widget.color();
                cr.set_source_rgba(
                    f64::from(c.red()),
                    f64::from(c.green()),
                    f64::from(c.blue()),
                    f64::from(c.alpha()),
                );
                let cx = f64::from(w) / 2.0;
                let cy = f64::from(h) / 2.0;
                let r = cx.min(cy) - 1.2;
                cr.set_line_width(1.3);
                cr.set_line_cap(cairo::LineCap::Round);
                cr.arc(cx, cy, r, 0.0, TAU);
                let _ = cr.stroke();
                cr.move_to(cx - r * 0.45, cy);
                cr.line_to(cx + r * 0.45, cy);
                let _ = cr.stroke();
            });
            area.upcast()
        }
        OnboardingFinishTaskStatus::Failed => {
            build_extras_task_circle_x(size, "minga-onboarding-extras-icon-failed").upcast()
        }
    }
}

fn build_extras_check_icon(size: i32, css_class: &str) -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_width(size)
        .content_height(size)
        .halign(gtk::Align::Center)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .css_classes([css_class])
        .build();
    area.set_draw_func(|widget, cr, w, h| {
        let c = widget.color();
        cr.set_source_rgba(
            f64::from(c.red()),
            f64::from(c.green()),
            f64::from(c.blue()),
            f64::from(c.alpha()),
        );
        cr.set_line_width(1.65);
        cr.set_line_cap(cairo::LineCap::Round);
        cr.set_line_join(cairo::LineJoin::Round);
        let fw = f64::from(w);
        let fh = f64::from(h);
        cr.move_to(fw * 0.16, fh * 0.54);
        cr.line_to(fw * 0.40, fh * 0.78);
        cr.line_to(fw * 0.84, fh * 0.24);
        let _ = cr.stroke();
    });
    area
}

fn horizontal_code_scroller(child: &gtk::Box) -> gtk::ScrolledWindow {
    let scroller = gtk::ScrolledWindow::builder()
        .hscrollbar_policy(gtk::PolicyType::Automatic)
        .vscrollbar_policy(gtk::PolicyType::Never)
        .propagate_natural_height(true)
        .propagate_natural_width(false)
        .hexpand(true)
        .build();
    scroller.set_child(Some(child));
    scroller
}

fn build_sample_card_widgets(host: &gtk::Box) -> SampleCardWidgets {
    let card = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .css_classes(["minga-onboarding-card"])
        .build();
    let hdr = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::MD as i32)
        .valign(gtk::Align::Center)
        .css_classes(["minga-onboarding-card-header"])
        .build();
    hdr.append(
        &gtk::Label::builder()
            .label(ELIXIR_ICON_GLYPH)
            .single_line_mode(true)
            .css_classes(["minga-onboarding-nerd-glyph"])
            .build(),
    );
    hdr.append(
        &gtk::Label::builder()
            .label("retry.ex")
            .single_line_mode(true)
            .css_classes(["minga-onboarding-card-title"])
            .build(),
    );
    hdr.append(
        &gtk::Label::builder()
            .label("lib/minga_agent")
            .xalign(0.0)
            .hexpand(true)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes(["minga-onboarding-card-meta"])
            .build(),
    );
    hdr.append(
        &gtk::Label::builder()
            .label("Minga's edit 1 of 2")
            .single_line_mode(true)
            .css_classes(["minga-onboarding-code-badge"])
            .build(),
    );
    card.append(&hdr);

    let code_body = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .css_classes(["minga-onboarding-code-body"])
        .build();
    let code_scroller = horizontal_code_scroller(&code_body);
    code_scroller.update_property(&[gtk::accessible::Property::Label("Sample code preview")]);
    card.append(&code_scroller);

    let lig_strip = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(10)
        .valign(gtk::Align::Center)
        .css_classes(["minga-onboarding-ligature-strip"])
        .build();
    lig_strip.append(
        &gtk::Label::builder()
            .label("Ligatures")
            .single_line_mode(true)
            .css_classes(["minga-onboarding-card-meta"])
            .build(),
    );
    let specimen_label = gtk::Label::builder()
        .xalign(0.0)
        .hexpand(true)
        .single_line_mode(true)
        .ellipsize(pango::EllipsizeMode::End)
        .build();
    lig_strip.append(&specimen_label);
    let lig_pill = gtk::Label::builder()
        .single_line_mode(true)
        .css_classes(["minga-onboarding-pill"])
        .build();
    lig_strip.append(&lig_pill);
    card.append(&lig_strip);

    let footer = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::MD as i32)
        .valign(gtk::Align::Center)
        .css_classes(["minga-onboarding-sample-footer"])
        .build();
    footer.append(
        &gtk::Label::builder()
            .label("The twist marks lines Minga wrote.")
            .xalign(0.0)
            .hexpand(true)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes(["minga-onboarding-card-meta"])
            .build(),
    );
    for (label, key, cls) in [
        ("Keep", "y", "minga-onboarding-sample-action-keep"),
        ("Reject", "n", "minga-onboarding-sample-action-reject"),
    ] {
        let chip = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .valign(gtk::Align::Center)
            .can_target(false)
            .focusable(false)
            .accessible_role(gtk::AccessibleRole::Presentation)
            .css_classes(["minga-onboarding-sample-action", cls])
            .build();
        chip.append(
            &gtk::Label::builder()
                .label(label)
                .single_line_mode(true)
                .build(),
        );
        chip.append(
            &gtk::Label::builder()
                .label(key)
                .single_line_mode(true)
                .css_classes(["minga-onboarding-key"])
                .build(),
        );
        footer.append(&chip);
    }
    card.append(&footer);
    host.append(&card);

    let nerd_note = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::SM as i32)
        .valign(gtk::Align::Center)
        .build();
    nerd_note.append(
        &gtk::Label::builder()
            .label(NERD_FONT_NOTE_GLYPH)
            .single_line_mode(true)
            .css_classes(["minga-onboarding-nerd-glyph"])
            .build(),
    );
    nerd_note.append(
        &gtk::Label::builder()
            .label("Minga bundles Symbols Nerd Font Mono for file and git icons, so any coding font works without patching.")
            .xalign(0.0)
            .wrap(true)
            .hexpand(true)
            .css_classes(["minga-onboarding-nerd-note"])
            .build(),
    );
    host.append(&nerd_note);

    SampleCardWidgets {
        code_body,
        specimen_label,
        lig_pill,
    }
}

impl OnboardingInner {
    fn clear_local_secrets(&self) {
        self.applying_ai_text.set(true);
        EditableExt::set_text(&self.ai_api_key_password_entry, "");
        EditableExt::set_text(&self.ai_gateway_token_entry, "");
        EditableExt::set_text(&self.ai_gateway_manual_id_entry, "");
        EditableExt::set_text(&self.ai_gateway_manual_ctx_entry, "");
        EditableExt::set_text(&self.ai_gateway_manual_out_entry, "");
        self.applying_ai_text.set(false);
        self.last_gateway_url.borrow_mut().clear();
        self.ai_api_key_save_btn.set_sensitive(false);
        self.ai_gateway_verify_btn.set_sensitive(false);
        self.ai_gateway_discard_btn.set_visible(false);
    }

    fn hide(&self) {
        self.pending_custom_font_focus.set(false);
        *self.pending_font_selection.borrow_mut() = None;
        self.popup_session_active.set(false);
        self.custom_activated_in_popup.set(false);
        if self.root.is_visible() {
            let had_focus = self.focus_inside();
            self.applying_focus.set(true);
            if had_focus && let Some(root) = self.root.root() {
                root.set_focus(None::<&gtk::Widget>);
            }
            self.root.set_visible(false);
            self.applying_focus.set(false);
        }
        self.clear_local_secrets();
        self.applying_integrations_text.set(true);
        set_entry_text_preserving_end(&self.integrations_remote_entry, "");
        self.applying_integrations_text.set(false);
        self.integrations_harness_buttons.borrow_mut().clear();
        self.integrations_remote_remove_buttons.borrow_mut().clear();
        self.extras_extension_buttons.borrow_mut().clear();
        self.last_integrations_twist_key.borrow_mut().clear();
        self.last_extras_twist_key.borrow_mut().clear();
        self.last_remote_host_ids.borrow_mut().clear();
        self.next_btn_is_home.set(false);
        self.ai_oauth_button.borrow_mut().take();
        self.ai_plugin_buttons.borrow_mut().clear();
        self.ai_gateway_model_buttons.borrow_mut().clear();
        self.custom_font_row.set_visible(false);
        if !self.custom_font_entry.text().is_empty() {
            self.applying_custom_text.set(true);
            set_entry_text_preserving_end(&self.custom_font_entry, "");
            self.applying_custom_text.set(false);
        }
        self.custom_font_status_label.set_label("");
        self.custom_font_status_label.set_visible(false);
        self.last_payload.borrow_mut().take();
    }

    fn dropdown_is_open(dropdown: &gtk::DropDown) -> bool {
        let mut child = dropdown.first_child();
        while let Some(widget) = child {
            if widget.is::<gtk::Popover>() && widget.is_visible() {
                return true;
            }
            child = widget.next_sibling();
        }
        false
    }

    fn dropdown_popover_open(&self) -> bool {
        if Self::dropdown_is_open(&self.font_dropdown)
            || Self::dropdown_is_open(&self.ai_api_key_provider_dropdown)
        {
            return true;
        }
        self.root.root().and_then(|r| r.focus()).is_some_and(|w| {
            w.is::<gtk::Popover>()
                || w.is::<gtk::ListView>()
                || w.is::<gtk::ListBase>()
                || w.ancestor(gtk::Popover::static_type()).is_some()
                || w.ancestor(gtk::ListView::static_type()).is_some()
                || w.ancestor(gtk::ListBase::static_type()).is_some()
        })
    }

    fn any_ai_editable_has_focus(&self) -> bool {
        password_entry_has_focus(&self.ai_api_key_password_entry)
            || entry_has_focus(&self.ai_gateway_name_entry)
            || entry_has_focus(&self.ai_gateway_url_entry)
            || password_entry_has_focus(&self.ai_gateway_token_entry)
            || entry_has_focus(&self.ai_gateway_manual_id_entry)
            || entry_has_focus(&self.ai_gateway_manual_ctx_entry)
            || entry_has_focus(&self.ai_gateway_manual_out_entry)
    }

    fn any_editable_has_focus(&self) -> bool {
        if entry_has_focus(&self.custom_font_entry)
            || entry_has_focus(&self.font_size_entry)
            || entry_has_focus(&self.integrations_remote_entry)
            || self.any_ai_editable_has_focus()
        {
            return true;
        }
        self.root.root().and_then(|r| r.focus()).is_some_and(|w| {
            w.is::<gtk::Editable>()
                || w.is::<gtk::Entry>()
                || w.is::<gtk::PasswordEntry>()
                || w.is::<gtk::Text>()
                || w.ancestor(gtk::Entry::static_type()).is_some()
                || w.ancestor(gtk::PasswordEntry::static_type()).is_some()
        })
    }

    fn focus_inside(&self) -> bool {
        if !self.root.is_visible() {
            return false;
        }
        if self.dropdown_popover_open() {
            return true;
        }
        let root_widget: gtk::Widget = self.root.clone().upcast();
        self.root
            .root()
            .and_then(|r| r.focus())
            .is_some_and(|w| w == root_widget || w.is_ancestor(&self.root))
    }

    fn allocate_font_selection_seq(&self) -> u32 {
        let next = self.next_font_selection_seq.get().wrapping_add(1);
        let seq = if next == 0 { 1 } else { next };
        self.next_font_selection_seq.set(seq);
        seq
    }

    fn focus_custom_font_entry(&self) {
        self.pending_custom_font_focus.set(false);
        if self.root.is_visible()
            && self.appearance_grid.is_visible()
            && self.custom_font_row.is_visible()
        {
            self.custom_font_entry.grab_focus();
        }
    }

    fn seed_custom_font_from_payload(&self, appearance: &OnboardingAppearanceSection) {
        let text = decode_utf8(&appearance.custom_font_text);
        if self.custom_font_entry.text().as_str() != text {
            self.applying_custom_text.set(true);
            set_entry_text_preserving_end(&self.custom_font_entry, &text);
            self.applying_custom_text.set(false);
        }
        let status_text = decode_utf8(&appearance.custom_font_status_text);
        if status_text.is_empty() {
            self.custom_font_status_label.set_label("");
            self.custom_font_status_label.set_visible(false);
        } else {
            self.custom_font_status_label.set_label(&status_text);
            self.custom_font_status_label.set_visible(true);
        }
    }

    fn activate_custom_font_option(self: &Rc<Self>) {
        let seq = self.allocate_font_selection_seq();
        *self.pending_font_selection.borrow_mut() = Some((seq, PendingFontSelection::Custom));
        if !self.custom_font_row.is_visible() {
            let appearance = self
                .last_payload
                .borrow()
                .as_ref()
                .map(|p| p.appearance.clone());
            if let Some(appearance) = appearance {
                self.seed_custom_font_from_payload(&appearance);
            }
        }
        self.custom_font_row.set_visible(true);
        self.pending_custom_font_focus.set(true);
        self.sink
            .action(set_font_family_action_seq(Vec::new(), seq));
        if !self.dropdown_popover_open() {
            self.focus_custom_font_entry();
        } else {
            let weak_idle = Rc::downgrade(self);
            glib::idle_add_local_once(move || {
                if let Some(inner) = weak_idle.upgrade()
                    && inner.pending_custom_font_focus.get()
                    && !inner.dropdown_popover_open()
                {
                    inner.focus_custom_font_entry();
                }
            });
        }
    }

    fn release_entry_focus(&self) {
        let custom_focused = entry_has_focus(&self.custom_font_entry);
        let size_focused = entry_has_focus(&self.font_size_entry);
        let ai_focused = self.any_ai_editable_has_focus();
        let any_focused =
            custom_focused || size_focused || ai_focused || self.any_editable_has_focus();
        if !any_focused {
            return;
        }
        self.applying_focus.set(true);
        if self.root.is_visible()
            && self.appearance_grid.is_visible()
            && (custom_focused || size_focused)
        {
            if custom_focused && self.font_dropdown.is_visible() {
                self.font_dropdown.grab_focus();
            } else if size_focused && self.font_size_plus.is_sensitive() {
                self.font_size_plus.grab_focus();
            } else if size_focused && self.font_size_minus.is_sensitive() {
                self.font_size_minus.grab_focus();
            } else if self.font_dropdown.is_visible() {
                self.font_dropdown.grab_focus();
            } else {
                self.root.grab_focus();
            }
        } else if self.root.is_visible() {
            self.root.grab_focus();
        } else if let Some(root) = self.root.root() {
            root.set_focus(None::<&gtk::Widget>);
        }
        self.applying_focus.set(false);
    }

    fn send_discovered_fonts(&self) {
        let families = {
            let mut cached = self.discovered_fonts.borrow_mut();
            if let Some(existing) = cached.as_ref() {
                existing.clone()
            } else {
                let raw: Vec<(String, bool)> = self
                    .root
                    .pango_context()
                    .list_families()
                    .into_iter()
                    .map(|f| (f.name().to_string(), f.is_monospace()))
                    .collect();
                let filtered = filter_monospace_families(raw.iter().map(|(n, m)| (n.as_str(), *m)));
                *cached = Some(filtered.clone());
                filtered
            }
        };
        self.sink.action(set_available_fonts_action(&families));
    }

    fn connect_signals(
        self: &Rc<Self>,
        header_inner: &gtk::Box,
        body_inner: &gtk::Box,
        footer_inner: &gtk::Box,
        sizer: &gtk::DrawingArea,
    ) {
        // Track pane width for 1080 px max width, 7:5 column split, and < 840 px collapse.
        let weak = Rc::downgrade(self);
        let h_in = header_inner.clone();
        let b_in = body_inner.clone();
        let f_in = footer_inner.clone();
        sizer.connect_resize(move |_, width, _| {
            if let Some(inner) = weak.upgrade()
                && width > 0
            {
                inner.apply_width(width, &h_in, &b_in, &f_in);
            }
        });

        // Bubble-phase key handling on root so entries, buttons, and open dropdown popovers handle their own keys first, while unhandled keys never leak behind the wizard.
        let key_ctrl = gtk::EventControllerKey::new();
        key_ctrl.set_propagation_phase(gtk::PropagationPhase::Bubble);
        let weak = Rc::downgrade(self);
        key_ctrl.connect_key_pressed(move |_, keyval, _, state| {
            let Some(inner) = weak.upgrade() else {
                return glib::Propagation::Proceed;
            };
            inner
                .route_key_press(keyval, state)
                .unwrap_or(glib::Propagation::Proceed)
        });
        self.root.add_controller(key_ctrl);

        // Skip / Cancel button
        let weak = Rc::downgrade(self);
        self.skip_btn.connect_clicked(move |_| {
            if let Some(inner) = weak.upgrade()
                && let Some(payload) = inner.last_payload.borrow().as_ref()
            {
                inner.sink.action(dismiss_action(&payload.nav.skip_label));
            }
        });

        // Finish recovery buttons
        let weak = Rc::downgrade(self);
        self.finish_retry_btn.connect_clicked(move |_| {
            if let Some(inner) = weak.upgrade() {
                inner.sink.action(retry_failed_action());
            }
        });
        let weak = Rc::downgrade(self);
        self.finish_home_btn.connect_clicked(move |_| {
            if let Some(inner) = weak.upgrade() {
                inner.sink.action(open_home_action());
            }
        });

        // Back button
        let weak = Rc::downgrade(self);
        self.back_btn.connect_clicked(move |_| {
            if let Some(inner) = weak.upgrade() {
                inner.sink.action(back_action());
            }
        });

        // Next / Finish button (or post-save Retry / Open Home)
        let weak = Rc::downgrade(self);
        self.footer_retry_btn.connect_clicked(move |_| {
            if let Some(inner) = weak.upgrade() {
                inner.sink.action(retry_failed_action());
            }
        });
        let weak = Rc::downgrade(self);
        self.next_btn.connect_clicked(move |_| {
            if let Some(inner) = weak.upgrade() {
                let action = if inner.next_btn_is_home.get() {
                    Some(open_home_action())
                } else {
                    inner.last_payload.borrow().as_ref().map(primary_action)
                };
                if let Some(action) = action {
                    inner.sink.action(action);
                }
            }
        });

        // Ligatures toggle
        let weak = Rc::downgrade(self);
        self.ligatures_btn.connect_clicked(move |_| {
            if let Some(inner) = weak.upgrade() {
                inner
                    .sink
                    .action(set_font_ligatures_action(!inner.last_ligatures.get()));
            }
        });

        // Font dropdown selection + explicit popup row activation routed through one action path
        if let Some(popover) = find_descendant_of_type::<gtk::Popover>(&self.font_dropdown) {
            let weak = Rc::downgrade(self);
            popover.connect_visible_notify(move |p| {
                if p.is_visible()
                    && let Some(inner) = weak.upgrade()
                {
                    inner
                        .popup_epoch
                        .set(inner.popup_epoch.get().wrapping_add(1));
                    inner.popup_session_active.set(true);
                    inner.custom_activated_in_popup.set(false);
                }
            });
            let weak = Rc::downgrade(self);
            popover.connect_closed(move |_| {
                if let Some(inner) = weak.upgrade() {
                    if inner.pending_custom_font_focus.get() {
                        inner.focus_custom_font_entry();
                    }
                    let epoch = inner.popup_epoch.get();
                    let weak_idle = Rc::downgrade(&inner);
                    glib::idle_add_local_once(move || {
                        if let Some(inner) = weak_idle.upgrade()
                            && inner.popup_epoch.get() == epoch
                        {
                            inner.popup_session_active.set(false);
                            inner.custom_activated_in_popup.set(false);
                        }
                    });
                }
            });
            if let Some(list_view) = find_descendant_of_type::<gtk::ListView>(&popover) {
                let weak = Rc::downgrade(self);
                list_view.connect_activate(move |lv, pos| {
                    let Some(inner) = weak.upgrade() else {
                        return;
                    };
                    if inner.applying_fonts.get() {
                        return;
                    }
                    if inner.custom_activated_in_popup.replace(false) {
                        return;
                    }
                    let selected_pos = lv
                        .model()
                        .and_then(|m| m.downcast::<gtk::SingleSelection>().ok())
                        .map_or(pos, |s| s.selected());
                    let is_custom =
                        (selected_pos as usize) >= inner.last_font_values.borrow().len();
                    if is_custom {
                        inner.activate_custom_font_option();
                    }
                });
            }
        }
        let weak = Rc::downgrade(self);
        self.font_dropdown.connect_selected_notify(move |dd| {
            let Some(inner) = weak.upgrade() else {
                return;
            };
            if inner.applying_fonts.get() {
                return;
            }
            let idx = dd.selected() as usize;
            let selected_name = {
                let values = inner.last_font_values.borrow();
                values.get(idx).cloned()
            };
            if let Some(name) = selected_name {
                inner.pending_custom_font_focus.set(false);
                let seq = inner.allocate_font_selection_seq();
                *inner.pending_font_selection.borrow_mut() =
                    Some((seq, PendingFontSelection::Named(name.clone())));
                inner.custom_activated_in_popup.set(false);
                inner
                    .sink
                    .action(set_font_family_action_seq(name.as_bytes().to_vec(), seq));
            } else {
                if inner.popup_session_active.get() {
                    inner.custom_activated_in_popup.set(true);
                }
                inner.activate_custom_font_option();
            }
        });

        // Font size stepper minus / plus
        let weak = Rc::downgrade(self);
        self.font_size_minus.connect_clicked(move |_| {
            if let Some(inner) = weak.upgrade() {
                let next = i32::from(inner.last_font_size.get()) - 1;
                inner.sink.action(set_font_size_action(next));
            }
        });
        let weak = Rc::downgrade(self);
        self.font_size_plus.connect_clicked(move |_| {
            if let Some(inner) = weak.upgrade() {
                let next = i32::from(inner.last_font_size.get()) + 1;
                inner.sink.action(set_font_size_action(next));
            }
        });

        // Font size editable entry: typing stays local; Return or blur commits clamped `0x9F`.
        let weak = Rc::downgrade(self);
        self.font_size_entry.connect_activate(move |_| {
            if let Some(inner) = weak.upgrade() {
                inner.commit_font_size_entry();
                inner.release_entry_focus();
            }
        });
        let size_focus = gtk::EventControllerFocus::new();
        let weak = Rc::downgrade(self);
        size_focus.connect_leave(move |_| {
            if let Some(inner) = weak.upgrade()
                && !inner.applying_focus.get()
                && !inner.applying_font_size.get()
            {
                inner.commit_font_size_entry();
            }
        });
        self.font_size_entry.add_controller(size_focus);

        // Custom font entry: live edits -> 0x9E, Return blurs/commits, focus/blur -> 0x9D.
        let weak = Rc::downgrade(self);
        self.custom_font_entry.connect_changed(move |entry| {
            let Some(inner) = weak.upgrade() else {
                return;
            };
            if inner.applying_custom_text.get() {
                return;
            }
            inner
                .sink
                .action(custom_font_change_action(entry.text().as_bytes().to_vec()));
        });
        let weak = Rc::downgrade(self);
        self.custom_font_entry.connect_activate(move |_| {
            if let Some(inner) = weak.upgrade() {
                inner.sink.action(custom_font_focus_action(false));
                inner.release_entry_focus();
            }
        });
        let custom_focus = gtk::EventControllerFocus::new();
        let weak = Rc::downgrade(self);
        custom_focus.connect_enter(move |_| {
            if let Some(inner) = weak.upgrade() {
                inner.pending_custom_font_focus.set(false);
                if !inner.applying_focus.get() {
                    inner.sink.action(custom_font_focus_action(true));
                }
            }
        });
        let weak = Rc::downgrade(self);
        custom_focus.connect_leave(move |_| {
            if let Some(inner) = weak.upgrade()
                && !inner.applying_focus.get()
            {
                inner.sink.action(custom_font_focus_action(false));
            }
        });
        self.custom_font_entry.add_controller(custom_focus);

        self.connect_ai_signals();
        self.connect_integrations_signals();
        self.connect_extras_signals();
    }

    fn connect_extras_signals(self: &Rc<Self>) {
        // Install minga CLI checkbox toggle
        let weak = Rc::downgrade(self);
        self.extras_cli_toggle_btn.connect_clicked(move |_| {
            let Some(inner) = weak.upgrade() else {
                return;
            };
            let next = inner.last_payload.borrow().as_ref().and_then(|p| {
                if is_extras_editing_locked(&p.finish) || p.extras.cli_already_installed != 0 {
                    None
                } else {
                    Some(p.extras.install_cli == 0)
                }
            });
            if let Some(enabled) = next {
                inner.sink.action(set_install_cli_action(enabled));
            }
        });

        // OS Sandbox checkbox toggle
        let weak = Rc::downgrade(self);
        self.extras_sandbox_toggle_btn.connect_clicked(move |_| {
            let Some(inner) = weak.upgrade() else {
                return;
            };
            let next = inner.last_payload.borrow().as_ref().and_then(|p| {
                if is_extras_editing_locked(&p.finish) {
                    None
                } else {
                    Some(p.extras.sandbox_enabled == 0)
                }
            });
            if let Some(enabled) = next {
                inner.sink.action(set_sandbox_enabled_action(enabled));
            }
        });

        // Agent approval mode segmented switcher (Autonomous | Ask before writes)
        let approval_modes = [
            OnboardingApprovalMode::None,
            OnboardingApprovalMode::Destructive,
        ];
        for (btn, mode) in self.extras_approval_btns.iter().zip(approval_modes) {
            let weak = Rc::downgrade(self);
            btn.connect_clicked(move |_| {
                let Some(inner) = weak.upgrade() else {
                    return;
                };
                let unlocked = inner
                    .last_payload
                    .borrow()
                    .as_ref()
                    .is_some_and(|p| !is_extras_editing_locked(&p.finish));
                if unlocked {
                    inner.sink.action(set_agent_approval_action(mode));
                }
            });
        }

        // Extension source compact header switcher (Hex | Git)
        let sources = [
            OnboardingExtensionSource::Hex,
            OnboardingExtensionSource::Git,
        ];
        for (btn, source) in self.extras_source_btns.iter().zip(sources) {
            let weak = Rc::downgrade(self);
            btn.connect_clicked(move |_| {
                let Some(inner) = weak.upgrade() else {
                    return;
                };
                let allowed = inner.last_payload.borrow().as_ref().is_some_and(|p| {
                    let hex_ok = p.extras.extensions.is_empty()
                        || any_extension_supports_hex(&p.extras.extensions);
                    !is_extras_editing_locked(&p.finish)
                        && (source != OnboardingExtensionSource::Hex || hex_ok)
                });
                if allowed {
                    inner.sink.action(set_extension_source_action(source));
                }
            });
        }
    }

    fn connect_integrations_signals(self: &Rc<Self>) {
        let modes = [
            OnboardingMcpMode::Off,
            OnboardingMcpMode::ReadOnly,
            OnboardingMcpMode::Sessions,
        ];
        for (btn, mode) in self.integrations_mcp_mode_btns.iter().zip(modes) {
            let weak = Rc::downgrade(self);
            btn.connect_clicked(move |_| {
                if let Some(inner) = weak.upgrade() {
                    inner.sink.action(set_mcp_server_action(mode));
                }
            });
        }

        let focus_ctrl = gtk::EventControllerFocus::new();
        let weak = Rc::downgrade(self);
        focus_ctrl.connect_enter(move |_| {
            if let Some(inner) = weak.upgrade()
                && !inner.applying_focus.get()
            {
                inner.sink.action(remote_host_focus_action(true));
            }
        });
        let weak = Rc::downgrade(self);
        focus_ctrl.connect_leave(move |_| {
            if let Some(inner) = weak.upgrade()
                && !inner.applying_focus.get()
            {
                inner.sink.action(remote_host_focus_action(false));
            }
        });
        self.integrations_remote_entry.add_controller(focus_ctrl);

        let weak = Rc::downgrade(self);
        self.integrations_remote_entry
            .connect_changed(move |entry| {
                let Some(inner) = weak.upgrade() else {
                    return;
                };
                if inner.applying_integrations_text.get() {
                    return;
                }
                inner
                    .sink
                    .action(remote_host_change_action(entry.text().as_bytes().to_vec()));
            });

        let weak = Rc::downgrade(self);
        self.integrations_remote_entry.connect_activate(move |_| {
            if let Some(inner) = weak.upgrade() {
                inner.submit_remote_host_add();
            }
        });

        let weak = Rc::downgrade(self);
        self.integrations_remote_add_btn.connect_clicked(move |_| {
            if let Some(inner) = weak.upgrade() {
                inner.submit_remote_host_add();
            }
        });
    }

    fn submit_remote_host_add(&self) {
        let can_add = self.last_payload.borrow().as_ref().is_some_and(|p| {
            is_add_remote_enabled(
                &p.integrations,
                p.finish.phase == OnboardingFinishPhase::Running,
            )
        });
        if can_add {
            self.sink.action(remote_host_add_action());
        }
    }

    fn connect_ai_signals(self: &Rc<Self>) {
        // Attach focus/blur notifications reporting `0xAE` for every Step 3 editable widget.
        let attach_ai_focus = |widget: &gtk::Widget, this: &Rc<Self>| {
            let focus_ctrl = gtk::EventControllerFocus::new();
            let weak = Rc::downgrade(this);
            focus_ctrl.connect_enter(move |_| {
                if let Some(inner) = weak.upgrade()
                    && !inner.applying_focus.get()
                {
                    inner.sink.action(ai_input_focus_action(true));
                }
            });
            let weak = Rc::downgrade(this);
            focus_ctrl.connect_leave(move |_| {
                if let Some(inner) = weak.upgrade()
                    && !inner.applying_focus.get()
                {
                    inner.sink.action(ai_input_focus_action(false));
                }
            });
            widget.add_controller(focus_ctrl);
        };

        attach_ai_focus(self.ai_api_key_password_entry.upcast_ref(), self);
        attach_ai_focus(self.ai_gateway_name_entry.upcast_ref(), self);
        attach_ai_focus(self.ai_gateway_url_entry.upcast_ref(), self);
        attach_ai_focus(self.ai_gateway_token_entry.upcast_ref(), self);
        attach_ai_focus(self.ai_gateway_manual_id_entry.upcast_ref(), self);
        attach_ai_focus(self.ai_gateway_manual_ctx_entry.upcast_ref(), self);
        attach_ai_focus(self.ai_gateway_manual_out_entry.upcast_ref(), self);

        // API key provider dropdown updates placeholder text.
        let weak = Rc::downgrade(self);
        self.ai_api_key_provider_dropdown
            .connect_selected_notify(move |dd| {
                let Some(inner) = weak.upgrade() else {
                    return;
                };
                if inner.applying_ai_providers.get() {
                    return;
                }
                let idx = dd.selected() as usize;
                let placeholder = inner.last_payload.borrow().as_ref().and_then(|p| {
                    p.ai.api_key_providers
                        .get(idx)
                        .map(|prov| decode_utf8(&prov.placeholder))
                });
                if let Some(ph) = placeholder {
                    inner
                        .ai_api_key_password_entry
                        .set_placeholder_text(Some(&ph));
                }
            });

        // API key PasswordEntry: raw secret stays local until Save key (never sent on keystroke/blur).
        let weak = Rc::downgrade(self);
        self.ai_api_key_password_entry
            .connect_changed(move |entry| {
                if let Some(inner) = weak.upgrade() {
                    let running = inner
                        .last_payload
                        .borrow()
                        .as_ref()
                        .is_some_and(|p| p.finish.phase == OnboardingFinishPhase::Running);
                    let enabled = is_save_key_enabled(entry.text().as_str(), running);
                    inner.ai_api_key_save_btn.set_sensitive(enabled);
                }
            });
        let weak = Rc::downgrade(self);
        self.ai_api_key_password_entry.connect_activate(move |_| {
            if let Some(inner) = weak.upgrade() {
                inner.submit_api_key();
            }
        });
        let weak = Rc::downgrade(self);
        self.ai_api_key_save_btn.connect_clicked(move |_| {
            if let Some(inner) = weak.upgrade() {
                inner.submit_api_key();
            }
        });

        // Gateway expand/collapse toggle (`0xAA`).
        let weak = Rc::downgrade(self);
        self.ai_gateway_toggle_btn.connect_clicked(move |_| {
            if let Some(inner) = weak.upgrade() {
                let expanded = inner
                    .last_payload
                    .borrow()
                    .as_ref()
                    .is_some_and(|p| p.ai.gateway.expanded != 0);
                inner.sink.action(gateway_toggle_action(!expanded));
            }
        });

        // Gateway name & base URL draft entries (`0xAB` kinds 0 & 1).
        let weak = Rc::downgrade(self);
        self.ai_gateway_name_entry.connect_changed(move |entry| {
            let Some(inner) = weak.upgrade() else {
                return;
            };
            if inner.applying_ai_text.get() {
                return;
            }
            inner
                .sink
                .action(gateway_set_name_action(entry.text().as_bytes().to_vec()));
        });
        let weak = Rc::downgrade(self);
        self.ai_gateway_url_entry.connect_changed(move |entry| {
            let Some(inner) = weak.upgrade() else {
                return;
            };
            if inner.applying_ai_text.get() {
                return;
            }
            let new_url = entry.text().to_string();
            let url_changed = {
                let mut prev = inner.last_gateway_url.borrow_mut();
                if *prev != new_url {
                    *prev = new_url.clone();
                    true
                } else {
                    false
                }
            };
            if url_changed && !inner.ai_gateway_token_entry.text().is_empty() {
                EditableExt::set_text(&inner.ai_gateway_token_entry, "");
            }
            inner
                .sink
                .action(gateway_set_base_url_action(new_url.into_bytes()));
        });

        // Gateway token PasswordEntry stays purely local until Verify /models (never sent per keystroke or blur).
        let weak = Rc::downgrade(self);
        self.ai_gateway_token_entry.connect_changed(move |entry| {
            if let Some(inner) = weak.upgrade() {
                let token_text = entry.text();
                let (show_discard, verify_enabled) = inner
                    .last_payload
                    .borrow()
                    .as_ref()
                    .map(|p| {
                        let running = p.finish.phase == OnboardingFinishPhase::Running;
                        let show_discard = !token_text.is_empty() || p.ai.gateway.has_draft != 0;
                        let verify_enabled =
                            is_gateway_verify_enabled(&p.ai.gateway, token_text.as_str(), running);
                        (show_discard, verify_enabled)
                    })
                    .unwrap_or((!token_text.is_empty(), false));
                inner.ai_gateway_discard_btn.set_visible(show_discard);
                inner.ai_gateway_verify_btn.set_sensitive(verify_enabled);
            }
        });
        let weak = Rc::downgrade(self);
        self.ai_gateway_token_entry.connect_activate(move |_| {
            if let Some(inner) = weak.upgrade() {
                inner.submit_gateway_verify();
            }
        });

        // Explicit clear-token button sends `set_token("")`.
        let weak = Rc::downgrade(self);
        self.ai_gateway_clear_token_btn.connect_clicked(move |_| {
            if let Some(inner) = weak.upgrade() {
                EditableExt::set_text(&inner.ai_gateway_token_entry, "");
                inner.sink.action(gateway_set_token_action(Vec::new()));
            }
        });

        // Verify /models button (`set_token` immediately before `verify` only when local token is non-empty).
        let weak = Rc::downgrade(self);
        self.ai_gateway_verify_btn.connect_clicked(move |_| {
            if let Some(inner) = weak.upgrade() {
                inner.submit_gateway_verify();
            }
        });

        // Discard unsaved draft button (`0xAD`).
        let weak = Rc::downgrade(self);
        self.ai_gateway_discard_btn.connect_clicked(move |_| {
            if let Some(inner) = weak.upgrade() {
                EditableExt::set_text(&inner.ai_gateway_token_entry, "");
                inner.applying_ai_text.set(true);
                EditableExt::set_text(&inner.ai_gateway_manual_id_entry, "");
                EditableExt::set_text(&inner.ai_gateway_manual_ctx_entry, "");
                EditableExt::set_text(&inner.ai_gateway_manual_out_entry, "");
                inner.applying_ai_text.set(false);
                inner.sink.action(gateway_discard_draft_action());
            }
        });

        // Manual model tools checkbox toggle.
        let weak = Rc::downgrade(self);
        self.ai_gateway_manual_tools_btn.connect_clicked(move |_| {
            if let Some(inner) = weak.upgrade() {
                let next = !inner.ai_manual_tools.get();
                inner.ai_manual_tools.set(next);
                clear_box(&inner.ai_gateway_manual_tools_host);
                inner
                    .ai_gateway_manual_tools_host
                    .append(&build_checkbox_box(next));
            }
        });

        // Manual model add/upsert button (`0xAB` kind 4).
        let weak = Rc::downgrade(self);
        self.ai_gateway_manual_add_btn.connect_clicked(move |_| {
            if let Some(inner) = weak.upgrade() {
                inner.submit_manual_model();
            }
        });
    }

    fn submit_api_key(&self) {
        let running = self
            .last_payload
            .borrow()
            .as_ref()
            .is_some_and(|p| p.finish.phase == OnboardingFinishPhase::Running);
        let key_text = self.ai_api_key_password_entry.text();
        if !is_save_key_enabled(key_text.as_str(), running) {
            return;
        }
        let idx = self.ai_api_key_provider_dropdown.selected() as usize;
        let provider_id = self
            .last_ai_provider_ids
            .borrow()
            .get(idx)
            .cloned()
            .unwrap_or_else(|| "anthropic".to_owned());
        let secret_bytes = key_text.as_bytes().to_vec();
        EditableExt::set_text(&self.ai_api_key_password_entry, "");
        self.ai_api_key_save_btn.set_sensitive(false);
        self.sink
            .action(api_key_save_action(provider_id.into_bytes(), secret_bytes));
    }

    fn submit_gateway_verify(&self) {
        let local_token = self.ai_gateway_token_entry.text();
        let can_run = self.last_payload.borrow().as_ref().is_some_and(|p| {
            is_gateway_verify_enabled(
                &p.ai.gateway,
                local_token.as_str(),
                p.finish.phase == OnboardingFinishPhase::Running,
            )
        });
        if !can_run {
            return;
        }
        let actions = gateway_verify_actions(local_token.as_str());
        if !local_token.is_empty() {
            EditableExt::set_text(&self.ai_gateway_token_entry, "");
        }
        for action in actions {
            self.sink.action(action);
        }
    }

    fn submit_manual_model(&self) {
        let id = self.ai_gateway_manual_id_entry.text();
        let trimmed = id.trim();
        if trimmed.is_empty() {
            return;
        }
        let ctx: u32 = self
            .ai_gateway_manual_ctx_entry
            .text()
            .trim()
            .parse()
            .unwrap_or(0);
        let max_out: u32 = self
            .ai_gateway_manual_out_entry
            .text()
            .trim()
            .parse()
            .unwrap_or(0);
        let tools = self.ai_manual_tools.get();
        self.applying_ai_text.set(true);
        EditableExt::set_text(&self.ai_gateway_manual_id_entry, "");
        EditableExt::set_text(&self.ai_gateway_manual_ctx_entry, "");
        EditableExt::set_text(&self.ai_gateway_manual_out_entry, "");
        self.applying_ai_text.set(false);
        self.sink.action(gateway_upsert_manual_model_action(
            trimmed.as_bytes().to_vec(),
            tools,
            ctx,
            max_out,
        ));
    }

    fn commit_font_size_entry(&self) {
        let text = self.font_size_entry.text();
        if let Some(clamped) = parse_font_size_input(text.as_str()) {
            self.applying_font_size.set(true);
            set_entry_text_preserving_end(&self.font_size_entry, &clamped.to_string());
            self.applying_font_size.set(false);
            if clamped != self.last_font_size.get() {
                self.sink.action(set_font_size_action(i32::from(clamped)));
            }
        } else {
            self.applying_font_size.set(true);
            set_entry_text_preserving_end(
                &self.font_size_entry,
                &self.last_font_size.get().to_string(),
            );
            self.applying_font_size.set(false);
        }
    }

    fn apply_width(
        &self,
        width: i32,
        header_inner: &gtk::Box,
        body_inner: &gtk::Box,
        footer_inner: &gtk::Box,
    ) {
        self.pane_width.set(width);
        let pad = 2 * metrics::spacing::XXL as i32;
        let max_w = metrics::onboarding::MAX_WIDTH_PX as i32;
        let side = ((width - pad - max_w).max(0)) / 2;
        for inner in [header_inner, body_inner, footer_inner] {
            if inner.margin_start() != side {
                inner.set_margin_start(side);
            }
            if inner.margin_end() != side {
                inner.set_margin_end(side);
            }
        }

        let collapsed = is_collapsed(width);
        let prev = self.collapsed.replace(collapsed);
        let show_sub = !collapsed && !self.header_subtitle.label().is_empty();
        if self.header_subtitle.is_visible() != show_sub {
            self.header_subtitle.set_visible(show_sub);
        }

        if prev != collapsed {
            place_two_columns(
                &self.keys_grid,
                &self.keys_left,
                &self.keys_right,
                collapsed,
                true,
            );
            place_two_columns_with_ratio(
                &self.appearance_grid,
                &self.appearance_left,
                &self.appearance_right,
                metrics::onboarding::APPEARANCE_COLUMN_LEFT_FR,
                metrics::onboarding::COLUMN_RIGHT_FR,
                collapsed,
                true,
            );
            place_two_columns(
                &self.ai_grid,
                &self.ai_left,
                &self.ai_right,
                collapsed,
                true,
            );
            place_two_columns(
                &self.integrations_grid,
                &self.integrations_left,
                &self.integrations_right,
                collapsed,
                true,
            );
            place_extras_top_cards(
                &self.extras_top_cards_grid,
                &self.extras_cli_card,
                &self.extras_safety_card,
                collapsed,
                true,
            );
            place_two_columns(
                &self.extras_grid,
                &self.extras_left,
                &self.extras_right,
                collapsed,
                true,
            );
        }
    }

    fn route_key_press(
        &self,
        keyval: gdk::Key,
        state: gdk::ModifierType,
    ) -> Option<glib::Propagation> {
        if !self.root.is_visible() {
            return None;
        }
        // Let GTK handle navigation, Return selection, and Escape dismissal inside an open font dropdown popover.
        if self.dropdown_popover_open() {
            return Some(glib::Propagation::Proceed);
        }
        // Strict text-input focus isolation for Custom font… entry.
        if entry_has_focus(&self.custom_font_entry) {
            if keyval == gdk::Key::Escape || matches!(keyval, gdk::Key::Return | gdk::Key::KP_Enter)
            {
                self.sink.action(custom_font_focus_action(false));
                self.release_entry_focus();
                return Some(glib::Propagation::Stop);
            }
            return Some(glib::Propagation::Proceed);
        }
        // Strict text-input focus isolation for editable font-size entry.
        if entry_has_focus(&self.font_size_entry) {
            if keyval == gdk::Key::Escape {
                self.applying_font_size.set(true);
                set_entry_text_preserving_end(
                    &self.font_size_entry,
                    &self.last_font_size.get().to_string(),
                );
                self.applying_font_size.set(false);
                self.release_entry_focus();
                return Some(glib::Propagation::Stop);
            }
            if matches!(keyval, gdk::Key::Return | gdk::Key::KP_Enter) {
                self.commit_font_size_entry();
                self.release_entry_focus();
                return Some(glib::Propagation::Stop);
            }
            return Some(glib::Propagation::Proceed);
        }

        // Strict text-input focus isolation for any Step 3 editable (Entry or PasswordEntry).
        if self.any_ai_editable_has_focus() {
            if keyval == gdk::Key::Escape {
                self.sink.action(ai_input_focus_action(false));
                self.release_entry_focus();
                return Some(glib::Propagation::Stop);
            }
            return Some(glib::Propagation::Proceed);
        }

        // Strict text-input focus isolation for Step 4 SSH target Entry.
        if entry_has_focus(&self.integrations_remote_entry) {
            if keyval == gdk::Key::Escape {
                self.sink.action(remote_host_focus_action(false));
                self.release_entry_focus();
                return Some(glib::Propagation::Stop);
            }
            return Some(glib::Propagation::Proceed);
        }

        // Snapshot payload fields and drop the RefCell borrow before invoking `sink.action`.
        let snapshot = self.last_payload.borrow().as_ref().map(|p| {
            (
                p.finish.phase == OnboardingFinishPhase::Running,
                p.nav.skip_label.clone(),
                unfocused_return_action(p),
                p.nav.can_back != 0,
                active_step_id(p),
                p.keys.editing_model,
            )
        });
        let Some((finish_running, skip_label, primary_act, can_back, step_id, editing_model)) =
            snapshot
        else {
            return Some(glib::Propagation::Stop);
        };
        if finish_running {
            return Some(glib::Propagation::Stop);
        }

        // Preserve keyboard Tab traversal across buttons and Orca navigation when idle/finished.
        if matches!(keyval, gdk::Key::Tab | gdk::Key::ISO_Left_Tab) {
            return Some(glib::Propagation::Proceed);
        }

        // Fallback editable guard so no wizard shortcut fires while any GtkEditable holds focus.
        if self.any_editable_has_focus() {
            return Some(glib::Propagation::Proceed);
        }

        let is_ctrl_g = matches!(keyval, gdk::Key::g | gdk::Key::G)
            && state.contains(gdk::ModifierType::CONTROL_MASK)
            && !state.intersects(gdk::ModifierType::ALT_MASK | gdk::ModifierType::SUPER_MASK);

        if keyval == gdk::Key::Escape || is_ctrl_g {
            self.sink.action(dismiss_action(&skip_label));
            return Some(glib::Propagation::Stop);
        }

        let control_focused = self.root.root().and_then(|r| r.focus()).is_some_and(|w| {
            w.is::<gtk::Button>()
                || w.is::<gtk::DropDown>()
                || w.ancestor(gtk::DropDown::static_type()).is_some()
        });
        if control_focused && keyval == gdk::Key::space {
            return Some(glib::Propagation::Proceed);
        }
        if matches!(keyval, gdk::Key::Return | gdk::Key::KP_Enter) {
            if control_focused {
                return Some(glib::Propagation::Proceed);
            }
            self.sink.action(primary_act);
            return Some(glib::Propagation::Stop);
        }
        if keyval == gdk::Key::BackSpace {
            if can_back {
                self.sink.action(back_action());
            }
            return Some(glib::Propagation::Stop);
        }

        // Step 1 Vim / arrow navigation toggles between editing models.
        let no_mods = !state.intersects(
            gdk::ModifierType::CONTROL_MASK
                | gdk::ModifierType::ALT_MASK
                | gdk::ModifierType::SUPER_MASK,
        );
        if no_mods && step_id == "keys" {
            if keyval == gdk::Key::j || keyval == gdk::Key::Down {
                let next_model = match editing_model {
                    OnboardingEditingModel::Vim => OnboardingEditingModel::Cua,
                    OnboardingEditingModel::Cua => OnboardingEditingModel::Vim,
                };
                self.sink.action(set_editing_model_action(next_model));
                return Some(glib::Propagation::Stop);
            }
            if keyval == gdk::Key::k || keyval == gdk::Key::Up {
                let prev_model = match editing_model {
                    OnboardingEditingModel::Cua => OnboardingEditingModel::Vim,
                    OnboardingEditingModel::Vim => OnboardingEditingModel::Cua,
                };
                self.sink.action(set_editing_model_action(prev_model));
                return Some(glib::Propagation::Stop);
            }
        }

        // Swallow every remaining key so nothing leaks behind the wizard.
        Some(glib::Propagation::Stop)
    }

    fn render(self: &Rc<Self>, onboarding: &GuiOnboarding) {
        let is_initial_render = self.last_payload.borrow().is_none();
        let step_id = active_step_id(onboarding);
        let running = onboarding.finish.phase == OnboardingFinishPhase::Running;

        self.render_header(
            &onboarding.header,
            &onboarding.nav,
            &onboarding.finish,
            &step_id,
        );
        self.render_step_bar(
            &onboarding.steps,
            usize::from(onboarding.step_index),
            running,
        );

        if step_id != "appearance" {
            self.pending_custom_font_focus.set(false);
            *self.pending_font_selection.borrow_mut() = None;
            if entry_has_focus(&self.custom_font_entry) || entry_has_focus(&self.font_size_entry) {
                self.applying_focus.set(true);
                self.root.grab_focus();
                self.applying_focus.set(false);
            }
        }
        if step_id != "integrations" && entry_has_focus(&self.integrations_remote_entry) {
            self.release_entry_focus();
        }
        self.keys_grid.set_visible(step_id == "keys");
        self.appearance_grid.set_visible(step_id == "appearance");
        self.ai_grid.set_visible(step_id == "ai");
        self.integrations_grid
            .set_visible(step_id == "integrations");
        self.extras_grid.set_visible(step_id == "extras");
        self.fallback_step_box.set_visible(
            step_id != "keys"
                && step_id != "appearance"
                && step_id != "ai"
                && step_id != "integrations"
                && step_id != "extras",
        );

        match step_id.as_str() {
            "keys" => {
                self.render_keys_step(&onboarding.keys);
            }
            "appearance" => {
                if self.any_ai_editable_has_focus() {
                    self.release_entry_focus();
                }
                self.render_appearance_step(
                    &onboarding.appearance,
                    onboarding.font_selection_seq,
                    &onboarding.header,
                    &onboarding.config_preview_lines,
                    is_initial_render,
                );
            }
            "ai" => {
                if entry_has_focus(&self.custom_font_entry)
                    || entry_has_focus(&self.font_size_entry)
                {
                    self.release_entry_focus();
                }
                self.render_ai_step(onboarding);
            }
            "integrations" => {
                if entry_has_focus(&self.custom_font_entry)
                    || entry_has_focus(&self.font_size_entry)
                    || self.any_ai_editable_has_focus()
                {
                    self.release_entry_focus();
                }
                self.render_integrations_step(onboarding);
            }
            "extras" => {
                if entry_has_focus(&self.custom_font_entry)
                    || entry_has_focus(&self.font_size_entry)
                    || self.any_ai_editable_has_focus()
                    || entry_has_focus(&self.integrations_remote_entry)
                {
                    self.release_entry_focus();
                }
                self.render_extras_step(onboarding);
            }
            _ => {
                clear_box(&self.fallback_step_box);
                let step_label = onboarding
                    .steps
                    .get(usize::from(onboarding.step_index))
                    .map(|s| decode_utf8(&s.label))
                    .unwrap_or_else(|| step_id.clone());
                self.fallback_step_box.append(
                    &gtk::Label::builder()
                        .label(step_label)
                        .xalign(0.0)
                        .css_classes(["minga-onboarding-heading"])
                        .build(),
                );
                self.fallback_step_box.append(
                    &gtk::Label::builder()
                        .label("This setup step is not rendered on Linux yet.")
                        .xalign(0.0)
                        .css_classes(["minga-onboarding-lead"])
                        .build(),
                );
            }
        }

        self.render_footer(
            &step_id,
            &onboarding.nav,
            &onboarding.finish,
            &onboarding.extras.finish_tasks,
        );
    }

    fn render_header(
        &self,
        header: &OnboardingHeader,
        nav: &OnboardingNav,
        finish: &OnboardingFinishResult,
        step_id: &str,
    ) {
        let save_error = decode_utf8(&header.save_error);
        let running = finish.phase == OnboardingFinishPhase::Running;

        if finish.phase != OnboardingFinishPhase::Idle && step_id != "extras" {
            self.error_banner.set_visible(false);
            if finish.phase == OnboardingFinishPhase::Failed {
                self.finish_banner
                    .add_css_class("minga-onboarding-error-banner");
            } else {
                self.finish_banner
                    .remove_css_class("minga-onboarding-error-banner");
            }
            let status_text = {
                let s = decode_utf8(&finish.status_text);
                if s.is_empty() && running {
                    "Saving setup…".to_owned()
                } else {
                    s
                }
            };
            self.finish_status_label.set_label(&status_text);

            let detail_text = {
                let s = decode_utf8(&finish.recovery_text);
                if s.is_empty() && finish.phase == OnboardingFinishPhase::Failed {
                    save_error.clone()
                } else {
                    s
                }
            };
            self.finish_detail_label.set_label(&detail_text);
            self.finish_detail_label
                .set_visible(!detail_text.is_empty());

            let restart_text = decode_utf8(&finish.restart_summary);
            self.finish_restart_label.set_label(&restart_text);
            self.finish_restart_label
                .set_visible(!restart_text.is_empty());

            self.finish_retry_btn.set_visible(finish.can_retry != 0);
            if let Some(home_label) = finish_home_label(finish) {
                self.finish_home_btn.set_label(home_label);
                self.finish_home_btn.set_visible(true);
            } else {
                self.finish_home_btn.set_visible(false);
            }
            self.finish_banner.set_visible(true);
        } else {
            self.finish_banner.set_visible(false);
            if save_error.is_empty() {
                self.error_banner.set_visible(false);
            } else {
                self.error_label.set_label(&save_error);
                self.error_banner.set_visible(true);
            }
        }

        self.skip_btn.set_sensitive(!running);

        let subtitle = decode_utf8(&header.header_subtitle);
        self.header_subtitle.set_label(&subtitle);
        self.header_subtitle
            .set_visible(!self.collapsed.get() && !subtitle.is_empty());

        clear_box(&self.skip_box);
        let skip_label = {
            let s = decode_utf8(&nav.skip_label);
            if s.is_empty() {
                "Skip with defaults".to_owned()
            } else {
                s
            }
        };
        let skip_key = decode_utf8(&nav.skip_key);
        self.skip_btn
            .update_property(&[gtk::accessible::Property::Label(&skip_label)]);
        self.skip_box.append(
            &gtk::Label::builder()
                .label(&skip_label)
                .single_line_mode(true)
                .build(),
        );
        if !skip_key.is_empty() {
            self.skip_box.append(
                &gtk::Label::builder()
                    .label(&skip_key)
                    .single_line_mode(true)
                    .css_classes(["minga-onboarding-skip-key"])
                    .build(),
            );
        }
    }

    fn build_step_card(self: &Rc<Self>, step_id: &[u8]) -> StepCardWidgets {
        let button = gtk::Button::builder()
            .accessible_role(gtk::AccessibleRole::Tab)
            .css_classes(["minga-onboarding-step-card"])
            .build();
        let row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(10)
            .valign(gtk::Align::Center)
            .build();
        let badge = gtk::Box::builder()
            .halign(gtk::Align::Center)
            .valign(gtk::Align::Center)
            .width_request(metrics::onboarding::STEP_BADGE_SIZE_PX as i32)
            .height_request(metrics::onboarding::STEP_BADGE_SIZE_PX as i32)
            .css_classes(["minga-onboarding-step-badge"])
            .build();
        let number_label = gtk::Label::builder()
            .halign(gtk::Align::Center)
            .valign(gtk::Align::Center)
            .build();
        let check_icon = build_step_check_icon();
        check_icon.set_visible(false);
        badge.append(&number_label);
        badge.append(&check_icon);

        let text_col = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(1)
            .hexpand(true)
            .build();
        let label = gtk::Label::builder()
            .xalign(0.0)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes(["minga-onboarding-step-label"])
            .build();
        let subtitle = gtk::Label::builder()
            .xalign(0.0)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes(["minga-onboarding-step-subtitle"])
            .build();
        text_col.append(&label);
        text_col.append(&subtitle);
        row.append(&badge);
        row.append(&text_col);
        button.set_child(Some(&row));

        let id_bytes = step_id.to_vec();
        let weak = Rc::downgrade(self);
        button.connect_clicked(move |_| {
            if let Some(inner) = weak.upgrade() {
                let running = inner
                    .last_payload
                    .borrow()
                    .as_ref()
                    .is_some_and(|p| p.finish.phase == OnboardingFinishPhase::Running);
                if !running {
                    inner.sink.action(select_step_action(id_bytes.clone()));
                }
            }
        });

        StepCardWidgets {
            id: step_id.to_vec(),
            button,
            badge,
            number_label,
            check_icon,
            label,
            subtitle,
        }
    }

    fn render_step_bar(
        self: &Rc<Self>,
        steps: &[OnboardingStep],
        active_index: usize,
        finish_running: bool,
    ) {
        let mut cards = self.step_cards.borrow_mut();
        let desired_ids: Vec<Vec<u8>> = steps.iter().map(|s| s.id.clone()).collect();
        reconcile_cards(
            &self.step_bar,
            &mut cards,
            desired_ids,
            |c| &c.id,
            |c| &c.button,
            |id| self.build_step_card(id),
        );

        let total = steps.len() as i32;
        for (idx, (card, step)) in cards.iter().zip(steps.iter()).enumerate() {
            card.button.set_sensitive(!finish_running);
            let is_current = idx == active_index;
            let is_completed = step.completed != 0 && !is_current;
            toggle_css_class(&card.button, "minga-onboarding-step-current", is_current);
            toggle_css_class(
                &card.button,
                "minga-onboarding-step-completed",
                is_completed,
            );
            toggle_css_class(
                &card.button,
                "minga-onboarding-step-future",
                !is_current && !is_completed,
            );
            toggle_css_class(
                &card.badge,
                "minga-onboarding-step-badge-current",
                is_current,
            );
            toggle_css_class(
                &card.badge,
                "minga-onboarding-step-badge-done",
                is_completed,
            );
            set_label_if_changed(&card.number_label, &(idx + 1).to_string());
            card.number_label.set_visible(!is_completed);
            card.check_icon.set_visible(is_completed);

            let label = decode_utf8(&step.label);
            let sub = decode_utf8(&step.subtitle);
            set_label_if_changed(&card.label, &label);
            set_label_if_changed(&card.subtitle, &sub);

            let a11y_label = if sub.is_empty() {
                label
            } else {
                format!("{label}, {sub}")
            };
            let a11y_desc = if is_completed { "completed" } else { "" };
            update_accessible_label_and_description(&card.button, &a11y_label, a11y_desc);
            card.button
                .update_state(&[gtk::accessible::State::Selected(Some(is_current))]);
            card.button.update_relation(&[
                gtk::accessible::Relation::PosInSet((idx + 1) as i32),
                gtk::accessible::Relation::SetSize(total),
            ]);
        }
    }

    fn render_keys_step(self: &Rc<Self>, keys: &OnboardingKeysSection) {
        {
            let mut cards = self.editing_model_cards.borrow_mut();
            let desired_ids: Vec<OnboardingEditingModel> =
                keys.options.iter().map(|o| o.id).collect();
            reconcile_cards(
                &self.keys_choices_box,
                &mut cards,
                desired_ids,
                |c| &c.id,
                |c| &c.button,
                |model| self.build_editing_model_card(*model),
            );
            let total = keys.options.len() as i32;
            for (idx, (card, opt)) in cards.iter_mut().zip(keys.options.iter()).enumerate() {
                Self::update_editing_model_card(card, opt, idx, total);
            }
        }

        clear_box(&self.keys_right);

        // Right column: Live workflow preview card
        let preview_card = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .css_classes(["minga-onboarding-card"])
            .build();
        let hdr = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .css_classes(["minga-onboarding-card-header"])
            .build();
        hdr.append(
            &gtk::Label::builder()
                .label(decode_utf8(&keys.preview_title))
                .xalign(0.0)
                .hexpand(true)
                .single_line_mode(true)
                .css_classes(["minga-onboarding-card-title"])
                .build(),
        );
        let badge_text = decode_utf8(&keys.preview_badge);
        if !badge_text.is_empty() {
            hdr.append(
                &gtk::Label::builder()
                    .label(&badge_text)
                    .single_line_mode(true)
                    .css_classes(["minga-onboarding-mode-badge"])
                    .build(),
            );
        }
        preview_card.append(&hdr);

        let body = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::MD as i32)
            .css_classes(["minga-onboarding-card-body"])
            .build();
        for row_data in &keys.preview_rows {
            let row = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(10)
                .valign(gtk::Align::Center)
                .css_classes(["minga-onboarding-preview-row"])
                .build();
            row.append(
                &gtk::Label::builder()
                    .label(decode_utf8(&row_data.description))
                    .xalign(0.0)
                    .wrap(true)
                    .hexpand(true)
                    .build(),
            );
            let key_text = decode_utf8(&row_data.key);
            if !key_text.is_empty() {
                row.append(&build_shortcut_box(
                    &key_text,
                    "minga-onboarding-key-accent",
                ));
            }
            body.append(&row);
        }

        // Inner palette / docked which-key sub-card
        let palette = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::MD as i32)
            .css_classes(["minga-onboarding-palette-box"])
            .build();
        let pal_hdr = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .build();
        pal_hdr.append(
            &gtk::Label::builder()
                .label(format_palette_title(&decode_utf8(&keys.palette_title)))
                .xalign(0.0)
                .hexpand(true)
                .single_line_mode(true)
                .css_classes(["minga-onboarding-palette-title"])
                .build(),
        );
        let crumb = decode_utf8(&keys.palette_crumb);
        if !crumb.is_empty() {
            pal_hdr.append(
                &gtk::Label::builder()
                    .label(&crumb)
                    .single_line_mode(true)
                    .css_classes(["minga-onboarding-palette-crumb"])
                    .build(),
            );
        }
        palette.append(&pal_hdr);

        let grid = gtk::Grid::builder()
            .column_spacing(metrics::spacing::SM as i32)
            .row_spacing(metrics::spacing::SM as i32)
            .column_homogeneous(true)
            .build();
        for (idx, item) in keys.palette_items.iter().enumerate() {
            let cell = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::SM as i32)
                .valign(gtk::Align::Center)
                .css_classes(["minga-onboarding-palette-item"])
                .build();
            let lbl = gtk::Label::builder()
                .label(decode_utf8(&item.label))
                .xalign(0.0)
                .hexpand(true)
                .single_line_mode(true)
                .ellipsize(pango::EllipsizeMode::End)
                .build();
            if item.muted != 0 {
                lbl.add_css_class("minga-onboarding-palette-item-muted");
            }
            cell.append(&lbl);
            let key_text = decode_utf8(&item.key);
            if !key_text.is_empty() {
                cell.append(&build_shortcut_box(
                    &key_text,
                    "minga-onboarding-key-accent",
                ));
            }
            grid.attach(&cell, (idx % 2) as i32, (idx / 2) as i32, 1, 1);
        }
        palette.append(&grid);
        body.append(&palette);
        preview_card.append(&body);
        self.keys_right.append(&preview_card);
    }

    fn build_editing_model_card(
        self: &Rc<Self>,
        model: OnboardingEditingModel,
    ) -> EditingModelCardWidgets {
        let button = gtk::Button::builder()
            .accessible_role(gtk::AccessibleRole::Radio)
            .css_classes(["minga-onboarding-choice-card"])
            .build();
        let col = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(10)
            .build();
        let top = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();
        let radio = gtk::Box::builder()
            .halign(gtk::Align::Center)
            .valign(gtk::Align::Center)
            .width_request(metrics::onboarding::RADIO_SIZE_PX as i32)
            .height_request(metrics::onboarding::RADIO_SIZE_PX as i32)
            .css_classes(["minga-onboarding-radio"])
            .build();
        let radio_dot = gtk::Box::builder()
            .halign(gtk::Align::Center)
            .valign(gtk::Align::Center)
            .width_request(metrics::onboarding::RADIO_DOT_SIZE_PX as i32)
            .height_request(metrics::onboarding::RADIO_DOT_SIZE_PX as i32)
            .css_classes(["minga-onboarding-radio-dot"])
            .visible(false)
            .build();
        radio.append(&radio_dot);
        top.append(&radio);

        let title_label = gtk::Label::builder()
            .xalign(0.0)
            .hexpand(true)
            .single_line_mode(true)
            .css_classes(["minga-onboarding-choice-title"])
            .build();
        top.append(&title_label);

        let pill_label = gtk::Label::builder()
            .single_line_mode(true)
            .css_classes(["minga-onboarding-pill"])
            .visible(false)
            .build();
        top.append(&pill_label);
        col.append(&top);

        let desc_label = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .css_classes(["minga-onboarding-choice-desc"])
            .build();
        col.append(&desc_label);

        let hints_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(14)
            .build();
        col.append(&hints_row);
        button.set_child(Some(&col));

        let weak = Rc::downgrade(self);
        button.connect_clicked(move |_| {
            if let Some(inner) = weak.upgrade() {
                inner.sink.action(set_editing_model_action(model));
            }
        });

        EditingModelCardWidgets {
            id: model,
            button,
            radio,
            radio_dot,
            title_label,
            pill_label,
            desc_label,
            hints_row,
            last_hints: Vec::new(),
            last_selected: None,
        }
    }

    fn update_editing_model_card(
        card: &mut EditingModelCardWidgets,
        opt: &OnboardingEditingModelOption,
        idx: usize,
        total: i32,
    ) {
        let selected = opt.selected != 0;
        toggle_css_class(&card.button, "minga-onboarding-choice-selected", selected);
        toggle_css_class(
            &card.button,
            "minga-onboarding-choice-unselected",
            !selected,
        );
        toggle_css_class(&card.radio, "minga-onboarding-radio-selected", selected);
        card.radio_dot.set_visible(selected);

        let title = decode_utf8(&opt.title);
        let badge = decode_utf8(&opt.badge);
        let desc = decode_utf8(&opt.description);
        set_label_if_changed(&card.title_label, &title);
        if badge.is_empty() {
            card.pill_label.set_visible(false);
        } else {
            set_label_if_changed(&card.pill_label, &badge);
            card.pill_label.set_visible(true);
            toggle_css_class(&card.pill_label, "minga-onboarding-pill-accent", selected);
        }
        set_label_if_changed(&card.desc_label, &desc);

        if card.last_selected != Some(selected) || card.last_hints != opt.hints {
            clear_box(&card.hints_row);
            for hint in &opt.hints {
                let pair = gtk::Box::builder()
                    .orientation(gtk::Orientation::Horizontal)
                    .spacing(metrics::spacing::SM as i32)
                    .valign(gtk::Align::Center)
                    .build();
                let key_text = decode_utf8(&hint.key);
                if !key_text.is_empty() {
                    let role_cls = if selected || hint.tone == OnboardingTone::Accent {
                        "minga-onboarding-key-accent"
                    } else {
                        "minga-onboarding-key"
                    };
                    pair.append(&build_shortcut_box(&key_text, role_cls));
                }
                pair.append(
                    &gtk::Label::builder()
                        .label(decode_utf8(&hint.label))
                        .single_line_mode(true)
                        .css_classes(["minga-onboarding-hint-label"])
                        .build(),
                );
                card.hints_row.append(&pair);
            }
            card.last_hints = opt.hints.clone();
            card.last_selected = Some(selected);
        }

        let a11y_label = if badge.is_empty() {
            title
        } else {
            format!("{title}, {badge}")
        };
        update_accessible_label_and_description(&card.button, &a11y_label, &desc);
        card.button
            .update_state(&[gtk::accessible::State::Checked(accessible_tristate(
                selected,
            ))]);
        card.button.update_relation(&[
            gtk::accessible::Relation::PosInSet((idx + 1) as i32),
            gtk::accessible::Relation::SetSize(total),
        ]);
    }

    fn render_appearance_step(
        self: &Rc<Self>,
        appearance: &OnboardingAppearanceSection,
        font_selection_seq: u32,
        header: &OnboardingHeader,
        config_lines: &[OnboardingConfigPreviewLine],
        is_initial_render: bool,
    ) {
        // Theme cards (reconciled in place by option ID so focus survives updates)
        {
            let mut cards = self.theme_cards.borrow_mut();
            let desired_ids: Vec<Vec<u8>> = appearance
                .theme_options
                .iter()
                .map(|o| o.id.clone())
                .collect();
            reconcile_cards(
                &self.theme_row,
                &mut cards,
                desired_ids,
                |c| &c.id,
                |c| &c.button,
                |id| self.build_theme_card(id),
            );
            let total = appearance.theme_options.len() as i32;
            for (idx, (card, opt)) in cards
                .iter()
                .zip(appearance.theme_options.iter())
                .enumerate()
            {
                let selected = opt.selected != 0;
                toggle_css_class(&card.button, "minga-onboarding-theme-selected", selected);
                let label = decode_utf8(&opt.label);
                let desc = decode_utf8(&opt.description);
                set_label_if_changed(&card.title_label, &label);
                set_label_if_changed(&card.desc_label, &desc);
                update_accessible_label_and_description(&card.button, &label, &desc);
                card.button
                    .update_state(&[gtk::accessible::State::Checked(accessible_tristate(
                        selected,
                    ))]);
                card.button.update_relation(&[
                    gtk::accessible::Relation::PosInSet((idx + 1) as i32),
                    gtk::accessible::Relation::SetSize(total),
                ]);
            }
        }

        // Editor font subtitle: omit zoom hint separator and label entirely when empty on Linux.
        clear_box(&self.font_subtitle_box);
        self.font_subtitle_box.append(
            &gtk::Label::builder()
                .label("Detected monospace fonts")
                .single_line_mode(true)
                .css_classes(["minga-onboarding-card-meta"])
                .build(),
        );
        if should_show_zoom_hint(&appearance.font_zoom_hint) {
            self.font_subtitle_box.append(
                &gtk::Label::builder()
                    .label(format!("· {}", decode_utf8(&appearance.font_zoom_hint)))
                    .single_line_mode(true)
                    .css_classes(["minga-onboarding-card-meta"])
                    .build(),
            );
        }

        // Ligatures compact toggle
        let lig_enabled = appearance.font_ligatures != 0;
        self.last_ligatures.set(lig_enabled);
        toggle_css_class(
            &self.ligatures_btn,
            "minga-onboarding-toggle-active",
            lig_enabled,
        );
        self.ligatures_btn
            .update_state(&[gtk::accessible::State::Pressed(accessible_tristate(
                lig_enabled,
            ))]);

        // Font dropdown (only replace StringList model when labels actually change)
        let (labels, beam_selected_index, beam_custom_selected) = font_dropdown_items(appearance);
        let values: Vec<String> = appearance
            .font_options
            .iter()
            .map(|o| decode_utf8(&o.name))
            .collect();
        let custom_index = labels.len().saturating_sub(1) as u32;
        let (selected_index, custom_selected) = {
            let mut pending = self.pending_font_selection.borrow_mut();
            if pending.as_ref().is_some_and(|(req_seq, _)| {
                font_selection_seq_acknowledged(font_selection_seq, *req_seq)
            }) {
                *pending = None;
            }
            match pending.as_ref().map(|(_, req)| req) {
                Some(PendingFontSelection::Custom) => (custom_index, true),
                Some(PendingFontSelection::Named(target)) => {
                    let target_lower = target.trim().to_lowercase();
                    if let Some(target_idx) = values
                        .iter()
                        .position(|v| v.trim().to_lowercase() == target_lower)
                    {
                        (target_idx as u32, false)
                    } else {
                        *pending = None;
                        (beam_selected_index, beam_custom_selected)
                    }
                }
                None => (beam_selected_index, beam_custom_selected),
            }
        };
        self.applying_fonts.set(true);
        if *self.last_font_labels.borrow() != labels {
            let refs: Vec<&str> = labels.iter().map(String::as_str).collect();
            let model = gtk::StringList::new(&refs);
            self.font_dropdown.set_model(Some(&model));
            *self.last_font_labels.borrow_mut() = labels;
        }
        *self.last_font_values.borrow_mut() = values;
        if self.font_dropdown.selected() != selected_index {
            self.font_dropdown.set_selected(selected_index);
        }
        self.applying_fonts.set(false);

        // Editable 6..72 font-size stepper
        let size = clamp_font_size(i32::from(appearance.font_size));
        self.last_font_size.set(size);
        self.font_size_minus.set_sensitive(size > MIN_FONT_SIZE);
        self.font_size_plus.set_sensitive(size < MAX_FONT_SIZE);
        if !entry_has_focus(&self.font_size_entry) {
            let expected = size.to_string();
            if self.font_size_entry.text().as_str() != expected {
                self.applying_font_size.set(true);
                set_entry_text_preserving_end(&self.font_size_entry, &expected);
                self.applying_font_size.set(false);
            }
        }

        // Custom font… fallback input + status + focus sync guard
        let custom_focused = entry_has_focus(&self.custom_font_entry);
        self.custom_font_row.set_visible(custom_selected);
        if custom_selected {
            let text = decode_utf8(&appearance.custom_font_text);
            // Do not overwrite active typing with stale BEAM echoes; sync only when unfocused.
            if !custom_focused && self.custom_font_entry.text().as_str() != text {
                self.applying_custom_text.set(true);
                set_entry_text_preserving_end(&self.custom_font_entry, &text);
                self.applying_custom_text.set(false);
            }
            let status_text = decode_utf8(&appearance.custom_font_status_text);
            if status_text.is_empty() {
                self.custom_font_status_label.set_visible(false);
            } else {
                self.custom_font_status_label.set_label(&status_text);
                self.custom_font_status_label.set_visible(true);
            }
            // Apply initial BEAM focus only when the surface opens with custom_font_focused set;
            // once open, GTK owns focus within custom_font_entry for the lifetime of the local interaction.
            if is_initial_render && appearance.custom_font_focused != 0 && !custom_focused {
                self.applying_focus.set(true);
                self.custom_font_entry.grab_focus();
                self.applying_focus.set(false);
            }
        } else {
            self.pending_custom_font_focus.set(false);
            if custom_focused {
                self.release_entry_focus();
            }
        }

        // Right column: live retry.ex sample preview card (persistent widgets so ScrolledWindow focus survives updates)
        let effective_family = effective_preview_font_family(appearance);
        let family_list = code_font_family_list(&effective_family);
        self.update_sample_code_card(appearance, &family_list, size, lig_enabled);

        // Right column: config.exs preview pane (persistent header/copy button)
        if config_lines.len() <= 1 {
            self.config_card_host.set_visible(false);
        } else {
            self.config_card_host.set_visible(true);
            self.update_config_preview_card(header, config_lines, &family_list, size, lig_enabled);
        }
    }

    fn build_theme_card(self: &Rc<Self>, theme_id_bytes: &[u8]) -> ThemeCardWidgets {
        let theme_id = decode_utf8(theme_id_bytes);
        let button = gtk::Button::builder()
            .accessible_role(gtk::AccessibleRole::Radio)
            .css_classes(["minga-onboarding-theme-card"])
            .build();
        let col = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::MD as i32)
            .build();
        col.append(&build_theme_swatch(&theme_id));
        let title_label = gtk::Label::builder()
            .xalign(0.0)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes(["minga-onboarding-theme-title"])
            .build();
        col.append(&title_label);
        let desc_label = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .css_classes(["minga-onboarding-theme-desc"])
            .build();
        col.append(&desc_label);
        button.set_child(Some(&col));

        let id_bytes = theme_id_bytes.to_vec();
        let weak = Rc::downgrade(self);
        button.connect_clicked(move |_| {
            if let Some(inner) = weak.upgrade() {
                inner.sink.action(set_theme_action(id_bytes.clone()));
            }
        });

        ThemeCardWidgets {
            id: theme_id_bytes.to_vec(),
            button,
            title_label,
            desc_label,
        }
    }

    fn update_sample_code_card(
        &self,
        appearance: &OnboardingAppearanceSection,
        family_list: &str,
        font_size_pt: u8,
        ligatures_enabled: bool,
    ) {
        clear_box(&self.sample_card.code_body);
        self.sample_card.code_body.append(&build_code_lines_box(
            &appearance.sample_lines,
            family_list,
            font_size_pt,
            ligatures_enabled,
            false,
        ));
        let specimen_text = {
            let s = decode_utf8(&appearance.ligature_sample);
            if s.is_empty() {
                "|> -> != <= >= =>".to_owned()
            } else {
                s
            }
        };
        set_label_if_changed(&self.sample_card.specimen_label, &specimen_text);
        toggle_css_class(
            &self.sample_card.specimen_label,
            "minga-onboarding-ligatures-on",
            ligatures_enabled,
        );
        toggle_css_class(
            &self.sample_card.specimen_label,
            "minga-onboarding-ligatures-off",
            !ligatures_enabled,
        );
        apply_code_font(&self.sample_card.specimen_label, family_list, font_size_pt);
        set_label_if_changed(
            &self.sample_card.lig_pill,
            if ligatures_enabled { "On" } else { "Off" },
        );
        toggle_css_class(
            &self.sample_card.lig_pill,
            "minga-onboarding-pill-done",
            ligatures_enabled,
        );
    }

    fn render_ai_step(self: &Rc<Self>, onboarding: &GuiOnboarding) {
        let ai: &OnboardingAiSection = &onboarding.ai;
        let running = onboarding.finish.phase == OnboardingFinishPhase::Running;

        // 1. Official plugins (`Claude Code`, `Antigravity`), preserving keyboard focus across frame updates.
        let focused_plugin_id = self
            .ai_plugin_buttons
            .borrow()
            .iter()
            .find(|(_, btn)| btn.has_focus() || btn.is_focus())
            .map(|(id, _)| id.clone());
        self.ai_plugin_buttons.borrow_mut().clear();
        clear_box(&self.ai_plugins_box);
        let mut focus_plugin_btn: Option<gtk::Button> = None;
        for plugin in &ai.plugins {
            let (card, toggle_btn) = self.build_ai_plugin_card(plugin, running);
            self.ai_plugin_buttons
                .borrow_mut()
                .push((plugin.id.clone(), toggle_btn.clone()));
            if focused_plugin_id.as_deref() == Some(plugin.id.as_slice()) {
                focus_plugin_btn = Some(toggle_btn);
            }
            self.ai_plugins_box.append(&card);
        }
        if let Some(btn) = focus_plugin_btn {
            self.applying_focus.set(true);
            btn.grab_focus();
            self.applying_focus.set(false);
        }

        // 2. Apple Intelligence (completely omitted when `visible == 0`, always false on Linux)
        clear_box(&self.ai_apple_host);
        if should_show_apple_intelligence(&ai.apple_intelligence) {
            self.ai_apple_host
                .append(&self.build_ai_apple_row(&ai.apple_intelligence, running));
            self.ai_apple_host.set_visible(true);
        } else {
            self.ai_apple_host.set_visible(false);
        }

        // 3. ChatGPT OAuth (preserving keyboard focus across Sign in -> Cancel -> Retry sign-in -> Sign out)
        let oauth_had_focus = self
            .ai_oauth_button
            .borrow()
            .as_ref()
            .is_some_and(|btn| btn.has_focus() || btn.is_focus());
        clear_box(&self.ai_oauth_host);
        let (oauth_card, oauth_btn) = self.build_ai_oauth_row(&ai.oauth, running);
        *self.ai_oauth_button.borrow_mut() = Some(oauth_btn.clone());
        self.ai_oauth_host.append(&oauth_card);
        if oauth_had_focus {
            self.applying_focus.set(true);
            oauth_btn.grab_focus();
            self.applying_focus.set(false);
        }

        // 4. Direct API keys (persistent provider dropdown + PasswordEntry + Save key)
        self.render_ai_api_keys(
            &ai.api_key_providers,
            &ai.saved_api_keys,
            &ai.credentials_note,
            running,
        );

        // 5. Add a company gateway (persistent form, starts collapsed)
        self.render_ai_gateway(&ai.gateway, running);

        // 6. Right column: config.exs Twist preview with auto-scroll + truthful unboxed footnote
        let effective_family = effective_preview_font_family(&onboarding.appearance);
        let family_list = code_font_family_list(&effective_family);
        let size = clamp_font_size(i32::from(onboarding.appearance.font_size));
        let lig_enabled = onboarding.appearance.font_ligatures != 0;

        clear_box(&self.ai_config_card_host);
        if !onboarding.config_preview_lines.is_empty() {
            self.ai_config_card_host
                .append(&self.build_config_preview_card(
                    &onboarding.header,
                    &onboarding.config_preview_lines,
                    &family_list,
                    size,
                    lig_enabled,
                ));
            let twist_key = onboarding
                .config_preview_lines
                .iter()
                .enumerate()
                .filter(|(_, l)| l.is_active_step != 0 || l.twist_kind != OnboardingTwistKind::None)
                .map(|(i, l)| format!("{i}:{}", l.line_number))
                .collect::<Vec<_>>()
                .join(",");
            if !twist_key.is_empty() && *self.last_ai_twist_key.borrow() != twist_key {
                *self.last_ai_twist_key.borrow_mut() = twist_key;
                let lines = onboarding.config_preview_lines.clone();
                let scroller = self.ai_config_scroller.clone();
                glib::idle_add_local_once(move || {
                    let vadj = scroller.vadjustment();
                    let line_h = f64::from(size) + 8.0;
                    if let Some(target) =
                        active_twist_scroll_offset(&lines, line_h, vadj.page_size())
                    {
                        let max_val = (vadj.upper() - vadj.page_size()).max(0.0);
                        vadj.set_value(target.clamp(0.0, max_val));
                    }
                });
            }
        }

        let footnote = decode_utf8(&ai.config_preview_footnote);
        self.ai_config_footnote_label.set_label(&footnote);
        self.ai_config_footnote_label
            .set_visible(!footnote.is_empty());
    }

    fn render_integrations_step(self: &Rc<Self>, onboarding: &GuiOnboarding) {
        let integrations: &OnboardingIntegrationsSection = &onboarding.integrations;
        let running = onboarding.finish.phase == OnboardingFinishPhase::Running;
        let mcp_locked = is_mcp_editing_locked(&onboarding.finish);

        // 1. Local MCP server segmented control (`Off | Read-only | Sessions`) + BEAM summary.
        let modes = [
            OnboardingMcpMode::Off,
            OnboardingMcpMode::ReadOnly,
            OnboardingMcpMode::Sessions,
        ];
        for (btn, mode) in self.integrations_mcp_mode_btns.iter().zip(modes) {
            let active = integrations.mcp_mode == mode;
            btn.set_sensitive(!mcp_locked);
            toggle_css_class(btn, "minga-onboarding-integrations-seg-active", active);
            btn.update_state(&[gtk::accessible::State::Checked(accessible_tristate(active))]);
        }
        let summary = decode_utf8(&integrations.mcp_summary);
        set_label_if_changed(&self.integrations_mcp_summary_label, &summary);
        self.integrations_mcp_summary_label
            .set_visible(!summary.is_empty());

        // 2. Compact inline wrap row (`Auto-register (N detected):` + borderless harnesses),
        //    single quiet footnote below when unavailable, and Finish results list only when present.
        let detected_count = integrations
            .harnesses
            .iter()
            .filter(|h| h.detected != 0)
            .count();

        let focused_harness_id = self
            .integrations_harness_buttons
            .borrow()
            .iter()
            .find(|(_, btn)| btn.has_focus() || btn.is_focus())
            .map(|(id, _)| id.clone());
        self.integrations_harness_buttons.borrow_mut().clear();
        clear_flowbox(&self.integrations_harnesses_flow);

        let title_label = gtk::Label::builder()
            .label(format!("Auto-register ({detected_count} detected):"))
            .xalign(0.0)
            .valign(gtk::Align::Center)
            .single_line_mode(true)
            .css_classes(["minga-onboarding-ai-meta"])
            .build();
        let title_child = gtk::FlowBoxChild::builder()
            .focusable(false)
            .child(&title_label)
            .build();
        self.integrations_harnesses_flow.insert(&title_child, -1);

        let mut focus_harness_btn: Option<gtk::Button> = None;
        for harness in &integrations.harnesses {
            let (flow_child, opt_btn) = self.build_integrations_harness_row(harness, mcp_locked);
            if let Some(btn) = opt_btn {
                if focused_harness_id.as_deref() == Some(harness.id.as_slice()) {
                    focus_harness_btn = Some(btn.clone());
                }
                self.integrations_harness_buttons
                    .borrow_mut()
                    .push((harness.id.clone(), btn));
            }
            self.integrations_harnesses_flow.insert(&flow_child, -1);
        }
        if let Some(btn) = focus_harness_btn {
            self.applying_focus.set(true);
            btn.grab_focus();
            self.applying_focus.set(false);
        }

        if let Some(footnote) = unavailable_harnesses_footnote(&integrations.harnesses) {
            set_label_if_changed(&self.integrations_harnesses_footnote_label, &footnote);
            self.integrations_harnesses_footnote_label.set_visible(true);
        } else {
            set_label_if_changed(&self.integrations_harnesses_footnote_label, "");
            self.integrations_harnesses_footnote_label
                .set_visible(false);
        }

        clear_box(&self.integrations_harnesses_results_box);
        let mut has_results = false;
        for harness in &integrations.harnesses {
            if harness.result != OnboardingMcpHarnessResult::None {
                has_results = true;
                self.integrations_harnesses_results_box
                    .append(&build_integrations_harness_result_row(harness));
            }
        }
        self.integrations_harnesses_results_box
            .set_visible(has_results);

        // 3. Remote headless servers card: SSH entry, + Add server, inline error, distinct host chips.
        let remote_error = decode_utf8(&integrations.remote_error);
        let has_error = !remote_error.is_empty();
        toggle_css_class(
            &self.integrations_remote_card,
            "minga-onboarding-ai-card-error",
            has_error,
        );
        toggle_css_class(
            &self.integrations_remote_entry,
            "minga-onboarding-integrations-entry-error",
            has_error,
        );
        set_label_if_changed(&self.integrations_remote_error_label, &remote_error);
        self.integrations_remote_error_label.set_visible(has_error);

        let new_host_ids: Vec<Vec<u8>> = integrations
            .remote_hosts
            .iter()
            .map(|h| h.id.clone())
            .collect();
        let host_added = new_host_ids.len() > self.last_remote_host_ids.borrow().len();
        let draft = decode_utf8(&integrations.remote_draft);
        if (!entry_has_focus(&self.integrations_remote_entry) || (host_added && draft.is_empty()))
            && self.integrations_remote_entry.text().as_str() != draft
        {
            self.applying_integrations_text.set(true);
            set_entry_text_preserving_end(&self.integrations_remote_entry, &draft);
            self.applying_integrations_text.set(false);
        }
        *self.last_remote_host_ids.borrow_mut() = new_host_ids;

        self.integrations_remote_entry.set_sensitive(!running);
        self.integrations_remote_add_btn
            .set_sensitive(is_add_remote_enabled(integrations, running));

        let focused_remove_id = self
            .integrations_remote_remove_buttons
            .borrow()
            .iter()
            .find(|(_, btn)| btn.has_focus() || btn.is_focus())
            .map(|(id, _)| id.clone());
        self.integrations_remote_remove_buttons.borrow_mut().clear();
        clear_flowbox(&self.integrations_remote_chips_box);
        let mut focus_remove_btn: Option<gtk::Button> = None;
        for host in &integrations.remote_hosts {
            let (flow_child, remove_btn) = self.build_integrations_remote_chip(host, running);
            if focused_remove_id.as_deref() == Some(host.id.as_slice()) {
                focus_remove_btn = Some(remove_btn.clone());
            }
            self.integrations_remote_remove_buttons
                .borrow_mut()
                .push((host.id.clone(), remove_btn));
            self.integrations_remote_chips_box.insert(&flow_child, -1);
        }
        self.integrations_remote_chips_box
            .set_visible(!integrations.remote_hosts.is_empty());
        if let Some(btn) = focus_remove_btn {
            self.applying_focus.set(true);
            btn.grab_focus();
            self.applying_focus.set(false);
        }

        // 4. Right column: config.exs Twist preview highlighting :mcp_server with auto-scroll.
        let effective_family = effective_preview_font_family(&onboarding.appearance);
        let family_list = code_font_family_list(&effective_family);
        let size = clamp_font_size(i32::from(onboarding.appearance.font_size));
        let lig_enabled = onboarding.appearance.font_ligatures != 0;

        clear_box(&self.integrations_config_card_host);
        if !onboarding.config_preview_lines.is_empty() {
            self.integrations_config_card_host
                .append(&self.build_config_preview_card(
                    &onboarding.header,
                    &onboarding.config_preview_lines,
                    &family_list,
                    size,
                    lig_enabled,
                ));
            let twist_lines = onboarding
                .config_preview_lines
                .iter()
                .enumerate()
                .filter(|(_, l)| l.is_active_step != 0 || l.twist_kind != OnboardingTwistKind::None)
                .map(|(i, l)| format!("{i}:{}", l.line_number))
                .collect::<Vec<_>>()
                .join(",");
            let twist_key = format!(
                "integrations:{}:{twist_lines}",
                integrations.mcp_mode.to_wire()
            );
            if !twist_lines.is_empty() && *self.last_integrations_twist_key.borrow() != twist_key {
                *self.last_integrations_twist_key.borrow_mut() = twist_key;
                let lines = onboarding.config_preview_lines.clone();
                let scroller = self.integrations_config_scroller.clone();
                glib::idle_add_local_once(move || {
                    let vadj = scroller.vadjustment();
                    let line_h = f64::from(size) + 8.0;
                    if let Some(target) =
                        active_twist_scroll_offset(&lines, line_h, vadj.page_size())
                    {
                        let max_val = (vadj.upper() - vadj.page_size()).max(0.0);
                        vadj.set_value(target.clamp(0.0, max_val));
                    }
                });
            }
        }
    }

    fn render_extras_step(self: &Rc<Self>, onboarding: &GuiOnboarding) {
        let extras: &OnboardingExtrasSection = &onboarding.extras;
        let finish = &onboarding.finish;
        let running = finish.phase == OnboardingFinishPhase::Running;
        let locked = is_extras_editing_locked(finish);

        toggle_css_class(&self.extras_left, "minga-onboarding-extras-locked", running);

        // 1. Install minga CLI card
        let cli_installed = extras.cli_already_installed != 0;
        let cli_checked = extras.install_cli != 0;
        self.extras_cli_toggle_btn.set_visible(!cli_installed);
        self.extras_cli_toggle_btn
            .set_sensitive(!locked && !cli_installed);
        self.extras_cli_installed_badge.set_visible(cli_installed);
        clear_box(&self.extras_cli_checkbox_host);
        self.extras_cli_checkbox_host
            .append(&build_checkbox_box(cli_checked));
        self.extras_cli_toggle_btn
            .update_state(&[gtk::accessible::State::Checked(accessible_tristate(
                cli_checked,
            ))]);

        let cli_note = strip_backticks(&decode_utf8(&extras.cli_status_note));
        if cli_note.is_empty() {
            set_label_if_changed(&self.extras_cli_status_label, "");
            self.extras_cli_status_label.set_visible(false);
        } else {
            set_label_if_changed(&self.extras_cli_status_label, &cli_note);
            toggle_css_class(
                &self.extras_cli_status_label,
                "minga-onboarding-ai-status-done",
                cli_installed,
            );
            toggle_css_class(
                &self.extras_cli_status_label,
                "minga-onboarding-ai-meta",
                !cli_installed,
            );
            self.extras_cli_status_label.set_visible(true);
        }

        // 2. Agent safety card (Autonomous first, Ask before writes second; neither selected on AllPreserved)
        let sandbox_checked = extras.sandbox_enabled != 0;
        self.extras_sandbox_toggle_btn.set_sensitive(!locked);
        clear_box(&self.extras_sandbox_checkbox_host);
        self.extras_sandbox_checkbox_host
            .append(&build_checkbox_box(sandbox_checked));
        self.extras_sandbox_toggle_btn
            .update_state(&[gtk::accessible::State::Checked(accessible_tristate(
                sandbox_checked,
            ))]);

        let tooltip = {
            let s = strip_backticks(&decode_utf8(&extras.sandbox_tooltip));
            if s.is_empty() {
                DEFAULT_SANDBOX_TOOLTIP.to_owned()
            } else {
                s
            }
        };
        self.extras_sandbox_info_icon
            .set_tooltip_text(Some(&tooltip));
        self.extras_sandbox_info_icon.update_property(&[
            gtk::accessible::Property::Label("OS Sandbox details"),
            gtk::accessible::Property::Description(&tooltip),
        ]);

        let approval_modes = [
            OnboardingApprovalMode::None,
            OnboardingApprovalMode::Destructive,
        ];
        for (btn, mode) in self.extras_approval_btns.iter().zip(approval_modes) {
            let active = extras.approval_mode == mode;
            btn.set_sensitive(!locked);
            toggle_css_class(btn, "minga-onboarding-extras-seg-active", active);
            btn.update_state(&[gtk::accessible::State::Checked(accessible_tristate(active))]);
        }
        self.extras_approval_preserved_label
            .set_visible(extras.approval_mode == OnboardingApprovalMode::AllPreserved);

        let sandbox_note = strip_backticks(&decode_utf8(&extras.sandbox_status_note));
        if extras.sandbox_available == 0 && !sandbox_note.is_empty() {
            set_label_if_changed(&self.extras_sandbox_status_label, &sandbox_note);
            self.extras_sandbox_status_label.set_visible(true);
        } else {
            set_label_if_changed(&self.extras_sandbox_status_label, "");
            self.extras_sandbox_status_label.set_visible(false);
        }

        // 3. Optional editor extensions card (compact 24 px Hex | Git switcher + borderless rows)
        let all_non_hex =
            !extras.extensions.is_empty() && !any_extension_supports_hex(&extras.extensions);
        let hex_supported = !all_non_hex;
        let effective_source = effective_extension_source(extras);
        let sources = [
            OnboardingExtensionSource::Hex,
            OnboardingExtensionSource::Git,
        ];
        for (btn, source) in self.extras_source_btns.iter().zip(sources) {
            let is_hex = source == OnboardingExtensionSource::Hex;
            let active = effective_source == source && (!is_hex || hex_supported);
            btn.set_sensitive(!locked && (!is_hex || hex_supported));
            toggle_css_class(btn, "minga-onboarding-extras-seg-active", active);
            btn.update_state(&[gtk::accessible::State::Checked(accessible_tristate(active))]);
        }

        let focused_ext_id = self
            .extras_extension_buttons
            .borrow()
            .iter()
            .find(|(_, btn)| btn.has_focus() || btn.is_focus())
            .map(|(id, _)| id.clone());
        self.extras_extension_buttons.borrow_mut().clear();
        clear_box(&self.extras_extensions_list);

        let mut focus_ext_btn: Option<gtk::Button> = None;
        let show_git_only_hint = effective_source == OnboardingExtensionSource::Hex || all_non_hex;
        let mut shared_note: Option<String> = None;

        for ext in &extras.extensions {
            let btn = self.build_extras_extension_row(
                ext,
                locked,
                show_git_only_hint && ext.supports_hex == 0,
            );
            if focused_ext_id.as_deref() == Some(ext.id.as_slice()) {
                focus_ext_btn = Some(btn.clone());
            }
            if shared_note.is_none() && ext.supports_hex == 0 {
                let note = strip_backticks(&decode_utf8(&ext.supported_sources_note));
                if !note.is_empty() {
                    shared_note = Some(note);
                }
            }
            self.extras_extension_buttons
                .borrow_mut()
                .push((ext.id.clone(), btn.clone()));
            self.extras_extensions_list.append(&btn);
        }
        if let Some(btn) = focus_ext_btn {
            self.applying_focus.set(true);
            btn.grab_focus();
            self.applying_focus.set(false);
        }

        if all_non_hex && let Some(note) = shared_note {
            set_label_if_changed(&self.extras_ext_source_note_label, &note);
            self.extras_ext_source_note_label.set_visible(true);
        } else {
            set_label_if_changed(&self.extras_ext_source_note_label, "");
            self.extras_ext_source_note_label.set_visible(false);
        }

        // 4. Right column: config.exs Twist preview (hugging short content)
        let effective_family = effective_preview_font_family(&onboarding.appearance);
        let family_list = code_font_family_list(&effective_family);
        let size = clamp_font_size(i32::from(onboarding.appearance.font_size));
        let lig_enabled = onboarding.appearance.font_ligatures != 0;

        clear_box(&self.extras_config_card_host);
        if onboarding.config_preview_lines.is_empty() {
            self.extras_config_scroller.set_visible(false);
        } else {
            self.extras_config_scroller.set_visible(true);
            self.extras_config_card_host
                .append(&self.build_config_preview_card(
                    &onboarding.header,
                    &onboarding.config_preview_lines,
                    &family_list,
                    size,
                    lig_enabled,
                ));
            let twist_lines = onboarding
                .config_preview_lines
                .iter()
                .enumerate()
                .filter(|(_, l)| l.is_active_step != 0 || l.twist_kind != OnboardingTwistKind::None)
                .map(|(i, l)| format!("{i}:{}", l.line_number))
                .collect::<Vec<_>>()
                .join(",");
            let twist_key = format!("extras:{twist_lines}");
            if !twist_lines.is_empty() && *self.last_extras_twist_key.borrow() != twist_key {
                *self.last_extras_twist_key.borrow_mut() = twist_key;
                let lines = onboarding.config_preview_lines.clone();
                let scroller = self.extras_config_scroller.clone();
                glib::idle_add_local_once(move || {
                    let vadj = scroller.vadjustment();
                    let line_h = f64::from(size) + 8.0;
                    if let Some(target) =
                        active_twist_scroll_offset(&lines, line_h, vadj.page_size())
                    {
                        let max_val = (vadj.upper() - vadj.page_size()).max(0.0);
                        vadj.set_value(target.clamp(0.0, max_val));
                    }
                });
            }
        }

        // 5. Right column: compact borderless ON FINISH checklist + restart summary banner
        self.render_extras_checklist(finish, &extras.finish_tasks);
    }

    fn build_extras_extension_row(
        self: &Rc<Self>,
        ext: &OnboardingExtensionOption,
        locked: bool,
        show_git_only_tag: bool,
    ) -> gtk::Button {
        let selected = ext.selected != 0;
        let label_text = decode_utf8(&ext.label);
        let note = strip_backticks(&decode_utf8(&ext.supported_sources_note));

        let btn = gtk::Button::builder()
            .accessible_role(gtk::AccessibleRole::Checkbox)
            .sensitive(!locked)
            .halign(gtk::Align::Fill)
            .hexpand(true)
            .css_classes(["minga-onboarding-extras-check-btn"])
            .build();
        if selected {
            btn.add_css_class("minga-onboarding-extras-check-selected");
        }
        let desc = if show_git_only_tag && !note.is_empty() {
            note.as_str()
        } else if ext.recommended != 0 {
            "Recommended"
        } else {
            ""
        };
        update_accessible_label_and_description(&btn, &label_text, desc);
        btn.update_state(&[gtk::accessible::State::Checked(accessible_tristate(
            selected,
        ))]);
        if !note.is_empty() && ext.supports_hex == 0 {
            btn.set_tooltip_text(Some(&note));
        }

        let row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(10)
            .valign(gtk::Align::Center)
            .build();
        row.append(&build_checkbox_box(selected));
        row.append(
            &gtk::Label::builder()
                .label(&label_text)
                .xalign(0.0)
                .single_line_mode(true)
                .ellipsize(pango::EllipsizeMode::End)
                .build(),
        );
        if ext.recommended != 0 {
            row.append(
                &gtk::Label::builder()
                    .label("Recommended")
                    .single_line_mode(true)
                    .css_classes(["minga-onboarding-extras-badge"])
                    .build(),
            );
        }
        if show_git_only_tag {
            row.append(
                &gtk::Label::builder()
                    .label("Git only")
                    .single_line_mode(true)
                    .css_classes(["minga-onboarding-extras-badge"])
                    .build(),
            );
        }
        btn.set_child(Some(&row));

        let ext_id = ext.id.clone();
        let weak = Rc::downgrade(self);
        btn.connect_clicked(move |_| {
            let Some(inner) = weak.upgrade() else {
                return;
            };
            let unlocked = inner
                .last_payload
                .borrow()
                .as_ref()
                .is_some_and(|p| !is_extras_editing_locked(&p.finish));
            if unlocked {
                inner.sink.action(toggle_extension_action(ext_id.clone()));
            }
        });
        btn
    }

    fn render_extras_checklist(
        &self,
        finish: &OnboardingFinishResult,
        tasks: &[OnboardingFinishTask],
    ) {
        let show = !tasks.is_empty() || finish.phase != OnboardingFinishPhase::Idle;
        self.extras_checklist_box.set_visible(show);
        if !show {
            return;
        }

        let (heading_text, heading_class) = finish_checklist_heading(finish);
        set_label_if_changed(&self.extras_checklist_heading_label, heading_text);
        self.extras_checklist_heading_label
            .remove_css_class("minga-onboarding-extras-checklist-header");
        self.extras_checklist_heading_label
            .remove_css_class("minga-onboarding-extras-checklist-header-failed");
        self.extras_checklist_heading_label
            .remove_css_class("minga-onboarding-extras-checklist-header-done");
        self.extras_checklist_heading_label
            .add_css_class(heading_class);

        let ready_for_home =
            finish.phase == OnboardingFinishPhase::Completed && finish.can_open_home != 0;
        self.extras_checklist_ready_label
            .set_visible(ready_for_home);

        clear_box(&self.extras_checklist_rows_box);
        for task in tasks {
            let a11y_label = finish_task_accessible_label(task);
            let wrapper = gtk::Box::builder()
                .orientation(gtk::Orientation::Vertical)
                .spacing(2)
                .accessible_role(gtk::AccessibleRole::ListItem)
                .build();
            wrapper.update_property(&[gtk::accessible::Property::Label(&a11y_label)]);
            let row = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::MD as i32)
                .valign(gtk::Align::Center)
                .build();
            row.append(&build_extras_task_icon(task.status));

            let label_class = match task.status {
                OnboardingFinishTaskStatus::Done
                | OnboardingFinishTaskStatus::SavedForNextLaunch => {
                    "minga-onboarding-extras-task-label"
                }
                OnboardingFinishTaskStatus::Failed => "minga-onboarding-extras-task-label-failed",
                _ => "minga-onboarding-extras-task-label-muted",
            };
            row.append(
                &gtk::Label::builder()
                    .label(strip_backticks(&decode_utf8(&task.label)))
                    .xalign(0.0)
                    .wrap(true)
                    .hexpand(true)
                    .css_classes([label_class])
                    .build(),
            );

            match task.status {
                OnboardingFinishTaskStatus::Running => {
                    row.append(
                        &gtk::Label::builder()
                            .label("running")
                            .single_line_mode(true)
                            .css_classes(["minga-onboarding-extras-task-meta"])
                            .build(),
                    );
                }
                OnboardingFinishTaskStatus::Background => {
                    row.append(
                        &gtk::Label::builder()
                            .label("background")
                            .single_line_mode(true)
                            .css_classes(["minga-onboarding-extras-badge"])
                            .build(),
                    );
                }
                OnboardingFinishTaskStatus::SavedForNextLaunch => {
                    row.append(
                        &gtk::Label::builder()
                            .label("Saved for next launch")
                            .single_line_mode(true)
                            .css_classes([
                                "minga-onboarding-extras-badge",
                                "minga-onboarding-extras-badge-warning",
                            ])
                            .build(),
                    );
                }
                OnboardingFinishTaskStatus::Blocked => {
                    row.append(
                        &gtk::Label::builder()
                            .label("blocked")
                            .single_line_mode(true)
                            .css_classes([
                                "minga-onboarding-extras-badge",
                                "minga-onboarding-extras-badge-blocked",
                            ])
                            .build(),
                    );
                }
                _ => {}
            }
            wrapper.append(&row);

            let detail = strip_backticks(&decode_utf8(&task.detail));
            if task.status == OnboardingFinishTaskStatus::Failed && !detail.is_empty() {
                wrapper.append(
                    &gtk::Label::builder()
                        .label(&detail)
                        .xalign(0.0)
                        .wrap(true)
                        .css_classes(["minga-onboarding-extras-task-error"])
                        .build(),
                );
            } else if task.status == OnboardingFinishTaskStatus::Blocked && !detail.is_empty() {
                wrapper.append(
                    &gtk::Label::builder()
                        .label(&detail)
                        .xalign(0.0)
                        .wrap(true)
                        .css_classes(["minga-onboarding-extras-task-detail"])
                        .build(),
                );
            }

            self.extras_checklist_rows_box.append(&wrapper);
        }

        // Show recovery_text on Completed (e.g. after.exs override note) and on Failed unless it
        // exactly matches a failed task row's inline detail.
        if should_show_recovery_text(finish, tasks) {
            let recovery = strip_backticks(&decode_utf8(&finish.recovery_text));
            if finish.phase == OnboardingFinishPhase::Completed {
                let note_box = gtk::Box::builder()
                    .orientation(gtk::Orientation::Horizontal)
                    .spacing(metrics::spacing::SM as i32)
                    .css_classes(["minga-onboarding-extras-restart-banner"])
                    .build();
                note_box.append(
                    &gtk::Label::builder()
                        .label(&recovery)
                        .xalign(0.0)
                        .wrap(true)
                        .hexpand(true)
                        .build(),
                );
                self.extras_checklist_rows_box.append(&note_box);
            } else {
                self.extras_checklist_rows_box.append(
                    &gtk::Label::builder()
                        .label(&recovery)
                        .xalign(0.0)
                        .wrap(true)
                        .css_classes(["minga-onboarding-extras-task-error"])
                        .build(),
                );
            }
        }

        let restart_summary = strip_backticks(&decode_utf8(&finish.restart_summary));
        let show_restart = !restart_summary.is_empty() && extras_restart_required(finish, tasks);
        set_label_if_changed(&self.extras_restart_label, &restart_summary);
        self.extras_restart_banner.set_visible(show_restart);
    }

    fn build_integrations_harness_row(
        self: &Rc<Self>,
        harness: &OnboardingMcpHarness,
        locked: bool,
    ) -> (gtk::FlowBoxChild, Option<gtk::Button>) {
        let label_text = decode_utf8(&harness.label);
        let detected = harness.detected != 0;
        let selectable = harness.selectable != 0;
        let selected = harness.selected != 0;

        if selectable {
            let btn = gtk::Button::builder()
                .accessible_role(gtk::AccessibleRole::Checkbox)
                .sensitive(!locked)
                .valign(gtk::Align::Center)
                .css_classes(["minga-onboarding-integrations-harness-btn"])
                .build();
            if selected {
                btn.add_css_class("minga-onboarding-integrations-harness-selected");
            }
            let desc = if detected { "detected" } else { "not detected" };
            update_accessible_label_and_description(&btn, &label_text, desc);
            btn.update_state(&[gtk::accessible::State::Checked(accessible_tristate(
                selected,
            ))]);

            let row = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::SM as i32)
                .valign(gtk::Align::Center)
                .build();
            row.append(&build_checkbox_box(selected));
            if detected {
                row.append(
                    &gtk::Box::builder()
                        .valign(gtk::Align::Center)
                        .css_classes(["minga-onboarding-ai-chip-dot"])
                        .build(),
                );
            }
            row.append(
                &gtk::Label::builder()
                    .label(&label_text)
                    .xalign(0.0)
                    .single_line_mode(true)
                    .build(),
            );
            btn.set_child(Some(&row));

            let harness_id = harness.id.clone();
            let weak = Rc::downgrade(self);
            btn.connect_clicked(move |_| {
                if let Some(inner) = weak.upgrade() {
                    inner
                        .sink
                        .action(toggle_mcp_harness_action(harness_id.clone()));
                }
            });
            let flow_child = gtk::FlowBoxChild::builder()
                .focusable(false)
                .child(&btn)
                .build();
            (flow_child, Some(btn))
        } else {
            let plain_hint = decode_utf8(&harness.install_hint).replace('`', "");
            let item = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::SM as i32)
                .valign(gtk::Align::Center)
                .css_classes(["minga-onboarding-integrations-harness-unavailable"])
                .build();
            item.append(
                &gtk::Box::builder()
                    .valign(gtk::Align::Center)
                    .css_classes(["minga-onboarding-integrations-ring"])
                    .build(),
            );
            item.append(
                &gtk::Label::builder()
                    .label(&label_text)
                    .xalign(0.0)
                    .single_line_mode(true)
                    .build(),
            );
            if !plain_hint.is_empty() {
                item.set_tooltip_text(Some(&plain_hint));
            }
            let flow_child = gtk::FlowBoxChild::builder()
                .focusable(false)
                .child(&item)
                .build();
            (flow_child, None)
        }
    }

    fn build_integrations_remote_chip(
        self: &Rc<Self>,
        host: &OnboardingRemoteHost,
        running: bool,
    ) -> (gtk::FlowBoxChild, gtk::Button) {
        let chip = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .valign(gtk::Align::Center)
            .css_classes(["minga-onboarding-ai-chip"])
            .build();
        chip.append(
            &gtk::Box::builder()
                .valign(gtk::Align::Center)
                .css_classes(["minga-onboarding-ai-chip-dot"])
                .build(),
        );
        let display = {
            let s = decode_utf8(&host.display);
            if s.is_empty() {
                decode_utf8(&host.id)
            } else {
                s
            }
        };
        chip.append(
            &gtk::Label::builder()
                .label(&display)
                .single_line_mode(true)
                .build(),
        );
        let remove_btn = gtk::Button::builder()
            .label("×")
            .sensitive(!running)
            .valign(gtk::Align::Center)
            .css_classes(["minga-onboarding-ai-chip-remove"])
            .build();
        remove_btn.update_property(&[gtk::accessible::Property::Label(&format!(
            "Remove remote server {display}"
        ))]);
        let host_id = host.id.clone();
        let weak = Rc::downgrade(self);
        remove_btn.connect_clicked(move |_| {
            if let Some(inner) = weak.upgrade() {
                inner
                    .sink
                    .action(remote_host_remove_action(host_id.clone()));
            }
        });
        chip.append(&remove_btn);
        let flow_child = gtk::FlowBoxChild::builder()
            .focusable(false)
            .child(&chip)
            .build();
        (flow_child, remove_btn)
    }

    fn build_ai_plugin_card(
        self: &Rc<Self>,
        plugin: &OnboardingAiPlugin,
        running: bool,
    ) -> (gtk::Box, gtk::Button) {
        let selected = plugin.selected != 0;
        let card = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::SM as i32)
            .css_classes(["minga-onboarding-ai-card"])
            .build();
        if selected {
            card.add_css_class("minga-onboarding-ai-card-active");
        }

        let top = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();
        top.append(
            &gtk::Label::builder()
                .label(decode_utf8(&plugin.name))
                .xalign(0.0)
                .hexpand(true)
                .single_line_mode(true)
                .ellipsize(pango::EllipsizeMode::End)
                .css_classes(["minga-onboarding-ai-title"])
                .build(),
        );

        let toggle_label = if selected { "Added" } else { "+ Add" };
        let toggle_btn = gtk::Button::builder()
            .label(toggle_label)
            .sensitive(!running)
            .valign(gtk::Align::Center)
            .css_classes(["minga-onboarding-ai-action"])
            .build();
        if selected {
            toggle_btn.add_css_class("minga-onboarding-ai-action-added");
        }
        let plugin_id = plugin.id.clone();
        let next_selected = !selected;
        let weak = Rc::downgrade(self);
        toggle_btn.connect_clicked(move |_| {
            if let Some(inner) = weak.upgrade() {
                inner
                    .sink
                    .action(toggle_ai_plugin_action(plugin_id.clone(), next_selected));
            }
        });
        top.append(&toggle_btn);
        card.append(&top);

        // CLI detection status row
        let status_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .valign(gtk::Align::Center)
            .build();
        match plugin.cli_status {
            OnboardingAiCliStatus::Detected => {
                let text = decode_utf8(&plugin.cli_status_text);
                status_row.append(
                    &gtk::Label::builder()
                        .label(format!("● {text}"))
                        .xalign(0.0)
                        .wrap(true)
                        .hexpand(true)
                        .css_classes(["minga-onboarding-ai-status-done", "minga-onboarding-mono"])
                        .build(),
                );
            }
            OnboardingAiCliStatus::Missing => {
                let guidance = decode_utf8(&plugin.install_guidance);
                let text = if guidance.is_empty() {
                    decode_utf8(&plugin.cli_status_text)
                } else {
                    guidance
                };
                status_row.append(
                    &gtk::Label::builder()
                        .label(format!("○ {text}"))
                        .xalign(0.0)
                        .wrap(true)
                        .hexpand(true)
                        .css_classes(["minga-onboarding-ai-meta"])
                        .build(),
                );
            }
            OnboardingAiCliStatus::Unknown => {
                status_row.append(&build_orbit_indicator(11));
                let text = decode_utf8(&plugin.cli_status_text);
                status_row.append(
                    &gtk::Label::builder()
                        .label(&text)
                        .xalign(0.0)
                        .wrap(true)
                        .hexpand(true)
                        .css_classes(["minga-onboarding-ai-meta", "minga-onboarding-mono"])
                        .build(),
                );
            }
        }
        card.append(&status_row);

        let restart_hint = decode_utf8(&plugin.restart_hint);
        if !restart_hint.is_empty() {
            card.append(
                &gtk::Label::builder()
                    .label(&restart_hint)
                    .halign(gtk::Align::Start)
                    .single_line_mode(true)
                    .css_classes(["minga-onboarding-ai-tag", "minga-onboarding-ai-tag-warning"])
                    .build(),
            );
        }

        (card, toggle_btn)
    }

    fn build_ai_apple_row(
        self: &Rc<Self>,
        apple: &OnboardingAppleIntelligence,
        running: bool,
    ) -> gtk::Box {
        let card = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .css_classes(["minga-onboarding-ai-card"])
            .build();
        let col = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(1)
            .hexpand(true)
            .build();
        let label = {
            let s = decode_utf8(&apple.label);
            if s.is_empty() || s == "Use Apple Intelligence as default" {
                "Apple Intelligence (On Device)".to_owned()
            } else {
                s
            }
        };
        col.append(
            &gtk::Label::builder()
                .label(&label)
                .xalign(0.0)
                .single_line_mode(true)
                .css_classes(["minga-onboarding-ai-title"])
                .build(),
        );
        let subtitle = match apple.status {
            OnboardingAppleIntelligenceStatus::Checking => "Checking availability…".to_owned(),
            OnboardingAppleIntelligenceStatus::Available => {
                let src = decode_utf8(&apple.source_label);
                if src.is_empty() {
                    "Available on this device".to_owned()
                } else {
                    src
                }
            }
            OnboardingAppleIntelligenceStatus::Unavailable => {
                let reason = decode_utf8(&apple.reason);
                if reason.is_empty() {
                    "Unavailable".to_owned()
                } else {
                    reason
                }
            }
        };
        col.append(
            &gtk::Label::builder()
                .label(&subtitle)
                .xalign(0.0)
                .wrap(true)
                .css_classes(["minga-onboarding-ai-meta"])
                .build(),
        );
        card.append(&col);

        if apple.can_toggle != 0 {
            let selected = apple.selected != 0;
            let btn = gtk::Button::builder()
                .label(if selected { "Selected" } else { "Use default" })
                .sensitive(!running)
                .css_classes(["minga-onboarding-ai-action"])
                .build();
            if selected {
                btn.add_css_class("minga-onboarding-ai-action-added");
            }
            let weak = Rc::downgrade(self);
            btn.connect_clicked(move |_| {
                if let Some(inner) = weak.upgrade() {
                    inner.sink.action(set_apple_intelligence_action(!selected));
                }
            });
            card.append(&btn);
        } else {
            card.append(
                &gtk::Label::builder()
                    .label("Unavailable")
                    .css_classes(["minga-onboarding-ai-meta"])
                    .build(),
            );
        }
        card
    }

    fn build_ai_oauth_row(
        self: &Rc<Self>,
        oauth: &OnboardingOauthState,
        running: bool,
    ) -> (gtk::Box, gtk::Button) {
        let card = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::MD as i32)
            .css_classes(["minga-onboarding-ai-card"])
            .build();
        match oauth.status {
            OnboardingOauthStatus::Waiting => card.add_css_class("minga-onboarding-ai-card-active"),
            OnboardingOauthStatus::SignedIn => {
                card.add_css_class("minga-onboarding-ai-card-verified")
            }
            OnboardingOauthStatus::Failed => card.add_css_class("minga-onboarding-ai-card-error"),
            OnboardingOauthStatus::Idle => {}
        }

        let top = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();
        let text_col = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(2)
            .hexpand(true)
            .build();
        text_col.append(
            &gtk::Label::builder()
                .label("ChatGPT OAuth")
                .xalign(0.0)
                .single_line_mode(true)
                .css_classes(["minga-onboarding-ai-title"])
                .build(),
        );

        let status_line = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .valign(gtk::Align::Center)
            .build();
        let status_text = decode_utf8(&oauth.status_label);
        match oauth.status {
            OnboardingOauthStatus::Idle => {
                let lbl = if status_text.is_empty() {
                    "Not connected".to_owned()
                } else {
                    status_text
                };
                status_line.append(
                    &gtk::Label::builder()
                        .label(&lbl)
                        .xalign(0.0)
                        .wrap(true)
                        .css_classes(["minga-onboarding-ai-meta"])
                        .build(),
                );
            }
            OnboardingOauthStatus::Waiting => {
                let lbl = if status_text.is_empty() {
                    "Waiting for browser sign-in…".to_owned()
                } else {
                    status_text
                };
                status_line.append(&build_orbit_indicator(11));
                status_line.append(
                    &gtk::Label::builder()
                        .label(&lbl)
                        .xalign(0.0)
                        .wrap(true)
                        .css_classes(["minga-onboarding-ai-meta"])
                        .build(),
                );
            }
            OnboardingOauthStatus::SignedIn => {
                let lbl = if status_text.is_empty() {
                    "Signed in".to_owned()
                } else {
                    status_text
                };
                status_line.append(
                    &gtk::Label::builder()
                        .label(format!("✓ {lbl}"))
                        .xalign(0.0)
                        .wrap(true)
                        .css_classes(["minga-onboarding-ai-status-done"])
                        .build(),
                );
            }
            OnboardingOauthStatus::Failed => {
                let lbl = if status_text.is_empty() {
                    "Sign-in failed".to_owned()
                } else {
                    status_text
                };
                status_line.append(
                    &gtk::Label::builder()
                        .label(&lbl)
                        .xalign(0.0)
                        .wrap(true)
                        .css_classes(["minga-onboarding-ai-status-error"])
                        .build(),
                );
            }
        }
        text_col.append(&status_line);
        top.append(&text_col);

        let raw_action_label = decode_utf8(&oauth.action_label);
        let action_label = if raw_action_label.is_empty() {
            match oauth.status {
                OnboardingOauthStatus::Idle => "Sign in".to_owned(),
                OnboardingOauthStatus::Waiting => "Cancel".to_owned(),
                OnboardingOauthStatus::SignedIn => "Sign out".to_owned(),
                OnboardingOauthStatus::Failed => "Retry sign-in".to_owned(),
            }
        } else {
            raw_action_label
        };
        let action_btn = gtk::Button::builder()
            .label(&action_label)
            .sensitive(!running)
            .valign(gtk::Align::Center)
            .css_classes(["minga-onboarding-ai-action"])
            .build();
        let action = match oauth.status {
            OnboardingOauthStatus::Idle | OnboardingOauthStatus::Failed => oauth_start_action(),
            OnboardingOauthStatus::Waiting => oauth_cancel_action(),
            OnboardingOauthStatus::SignedIn => oauth_sign_out_action(),
        };
        let weak = Rc::downgrade(self);
        action_btn.connect_clicked(move |_| {
            if let Some(inner) = weak.upgrade() {
                inner.sink.action(action.clone());
            }
        });
        top.append(&action_btn);
        card.append(&top);

        if oauth.status == OnboardingOauthStatus::Failed {
            let err_text = {
                let s = decode_utf8(&oauth.error);
                if s.is_empty() {
                    "Browser sign-in timed out or was cancelled. Try again to open your browser."
                        .to_owned()
                } else {
                    s
                }
            };
            let banner = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::SM as i32)
                .css_classes(["minga-onboarding-ai-inline-error"])
                .build();
            banner.append(
                &gtk::Label::builder()
                    .label(&err_text)
                    .xalign(0.0)
                    .wrap(true)
                    .hexpand(true)
                    .build(),
            );
            card.append(&banner);
        }

        (card, action_btn)
    }

    fn render_ai_api_keys(
        self: &Rc<Self>,
        providers: &[OnboardingApiKeyProvider],
        saved_keys: &[OnboardingSavedApiKey],
        credentials_note: &[u8],
        running: bool,
    ) {
        if saved_keys.is_empty() {
            self.ai_api_keys_summary_label
                .set_label("No keys saved yet");
            self.ai_api_keys_summary_label
                .remove_css_class("minga-onboarding-ai-status-done");
            self.ai_api_keys_summary_label
                .add_css_class("minga-onboarding-ai-meta");
        } else {
            let names: Vec<String> = saved_keys
                .iter()
                .map(|k| decode_utf8(&k.provider_label))
                .collect();
            self.ai_api_keys_summary_label
                .set_label(&format!("● {} saved", names.join(", ")));
            self.ai_api_keys_summary_label
                .remove_css_class("minga-onboarding-ai-meta");
            self.ai_api_keys_summary_label
                .add_css_class("minga-onboarding-ai-status-done");
        }

        let ids: Vec<String> = providers.iter().map(|p| decode_utf8(&p.id)).collect();
        let labels: Vec<String> = providers.iter().map(|p| decode_utf8(&p.label)).collect();
        if !labels.is_empty() && *self.last_ai_provider_labels.borrow() != labels {
            let current_id = self
                .last_ai_provider_ids
                .borrow()
                .get(self.ai_api_key_provider_dropdown.selected() as usize)
                .cloned();
            let refs: Vec<&str> = labels.iter().map(String::as_str).collect();
            let model = gtk::StringList::new(&refs);
            self.applying_ai_providers.set(true);
            self.ai_api_key_provider_dropdown.set_model(Some(&model));
            let next_idx = current_id
                .and_then(|cid| ids.iter().position(|id| id == &cid))
                .unwrap_or(0) as u32;
            self.ai_api_key_provider_dropdown.set_selected(next_idx);
            self.applying_ai_providers.set(false);
            *self.last_ai_provider_ids.borrow_mut() = ids;
            *self.last_ai_provider_labels.borrow_mut() = labels;
        }
        let selected_idx = self.ai_api_key_provider_dropdown.selected() as usize;
        if let Some(prov) = providers.get(selected_idx) {
            self.ai_api_key_password_entry
                .set_placeholder_text(Some(&decode_utf8(&prov.placeholder)));
        }
        self.ai_api_key_provider_dropdown.set_sensitive(!running);
        self.ai_api_key_password_entry.set_sensitive(!running);
        self.ai_api_key_save_btn.set_sensitive(is_save_key_enabled(
            self.ai_api_key_password_entry.text().as_str(),
            running,
        ));

        clear_box(&self.ai_saved_keys_box);
        for saved in saved_keys {
            self.ai_saved_keys_box
                .append(&self.build_saved_api_key_chip(saved, running));
        }
        self.ai_saved_keys_box.set_visible(!saved_keys.is_empty());

        let note = decode_utf8(credentials_note);
        self.ai_credentials_note_label.set_label(&note);
        self.ai_credentials_note_label.set_visible(!note.is_empty());
    }

    fn build_saved_api_key_chip(
        self: &Rc<Self>,
        saved: &OnboardingSavedApiKey,
        running: bool,
    ) -> gtk::Box {
        let chip = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .valign(gtk::Align::Center)
            .css_classes(["minga-onboarding-ai-chip"])
            .build();
        chip.append(
            &gtk::Box::builder()
                .valign(gtk::Align::Center)
                .css_classes(["minga-onboarding-ai-chip-dot"])
                .build(),
        );
        let provider_label = decode_utf8(&saved.provider_label);
        let masked = decode_utf8(&saved.masked_value);
        chip.append(
            &gtk::Label::builder()
                .label(format!("{provider_label} · {masked}"))
                .single_line_mode(true)
                .build(),
        );
        let remove_btn = gtk::Button::builder()
            .label("×")
            .sensitive(!running)
            .valign(gtk::Align::Center)
            .css_classes(["minga-onboarding-ai-chip-remove"])
            .build();
        remove_btn.update_property(&[gtk::accessible::Property::Label(&format!(
            "Remove {provider_label} API key"
        ))]);
        let provider_id = saved.provider_id.clone();
        let weak = Rc::downgrade(self);
        remove_btn.connect_clicked(move |_| {
            if let Some(inner) = weak.upgrade() {
                inner
                    .sink
                    .action(api_key_delete_action(provider_id.clone()));
            }
        });
        chip.append(&remove_btn);
        chip
    }

    fn render_ai_gateway(self: &Rc<Self>, gw: &OnboardingGateway, running: bool) {
        let expanded = gw.expanded != 0;
        clear_box(&self.ai_gateway_checkbox_host);
        self.ai_gateway_checkbox_host
            .append(&build_checkbox_box(expanded));
        self.ai_gateway_toggle_btn.set_sensitive(!running);

        self.ai_gateway_card
            .remove_css_class("minga-onboarding-ai-card-active");
        self.ai_gateway_card
            .remove_css_class("minga-onboarding-ai-card-verified");
        self.ai_gateway_card
            .remove_css_class("minga-onboarding-ai-card-error");
        if expanded {
            match gw.verify_status {
                OnboardingGatewayVerifyStatus::Verified => self
                    .ai_gateway_card
                    .add_css_class("minga-onboarding-ai-card-verified"),
                OnboardingGatewayVerifyStatus::Failed => self
                    .ai_gateway_card
                    .add_css_class("minga-onboarding-ai-card-error"),
                _ => self
                    .ai_gateway_card
                    .add_css_class("minga-onboarding-ai-card-active"),
            }
        }

        let existing_guidance = decode_utf8(&gw.existing_guidance);
        self.ai_gateway_existing_notice
            .set_label(&existing_guidance);
        self.ai_gateway_existing_notice
            .set_visible(gw.has_existing != 0 && !existing_guidance.is_empty());

        self.ai_gateway_body.set_visible(expanded);
        if !expanded {
            return;
        }

        // Keep focused inputs untouched by stale BEAM echoes.
        let name = decode_utf8(&gw.name);
        if !entry_has_focus(&self.ai_gateway_name_entry)
            && self.ai_gateway_name_entry.text().as_str() != name
        {
            self.applying_ai_text.set(true);
            set_entry_text_preserving_end(&self.ai_gateway_name_entry, &name);
            self.applying_ai_text.set(false);
        }
        let base_url = decode_utf8(&gw.base_url);
        let url_changed = {
            let mut prev = self.last_gateway_url.borrow_mut();
            if *prev != base_url {
                *prev = base_url.clone();
                true
            } else {
                false
            }
        };
        if url_changed && !self.ai_gateway_token_entry.text().is_empty() {
            EditableExt::set_text(&self.ai_gateway_token_entry, "");
        }
        if !entry_has_focus(&self.ai_gateway_url_entry)
            && self.ai_gateway_url_entry.text().as_str() != base_url
        {
            self.applying_ai_text.set(true);
            set_entry_text_preserving_end(&self.ai_gateway_url_entry, &base_url);
            self.applying_ai_text.set(false);
        }
        let token_placeholder = if gw.has_token != 0 {
            "Token entered (leave blank to keep)"
        } else {
            "Bearer token"
        };
        self.ai_gateway_token_entry
            .set_placeholder_text(Some(token_placeholder));
        self.ai_gateway_clear_token_btn
            .set_visible(gw.has_token != 0);
        self.ai_gateway_clear_token_btn.set_sensitive(!running);

        self.ai_gateway_name_entry.set_sensitive(!running);
        self.ai_gateway_url_entry.set_sensitive(!running);
        self.ai_gateway_token_entry.set_sensitive(!running);
        self.ai_gateway_manual_id_entry.set_sensitive(!running);
        self.ai_gateway_manual_ctx_entry.set_sensitive(!running);
        self.ai_gateway_manual_out_entry.set_sensitive(!running);
        self.ai_gateway_manual_tools_btn.set_sensitive(!running);
        self.ai_gateway_manual_add_btn.set_sensitive(!running);

        let val_err = decode_utf8(&gw.validation_error);
        self.ai_gateway_validation_label.set_label(&val_err);
        self.ai_gateway_validation_label
            .set_visible(!val_err.is_empty());

        let has_local_token = !self.ai_gateway_token_entry.text().is_empty();
        self.ai_gateway_discard_btn
            .set_visible(gw.has_draft != 0 || has_local_token);
        self.ai_gateway_discard_btn.set_sensitive(!running);

        // Verify /models button state (single helper shared with token connect_changed and submit_gateway_verify)
        let local_token = self.ai_gateway_token_entry.text();
        self.ai_gateway_verify_btn
            .set_sensitive(is_gateway_verify_enabled(gw, local_token.as_str(), running));
        self.ai_gateway_verify_btn
            .remove_css_class("minga-onboarding-ai-action-verified");
        clear_box(&self.ai_gateway_verify_box);
        match gw.verify_status {
            OnboardingGatewayVerifyStatus::Idle => {
                self.ai_gateway_verify_box.append(
                    &gtk::Label::builder()
                        .label("Verify /models")
                        .single_line_mode(true)
                        .build(),
                );
            }
            OnboardingGatewayVerifyStatus::Verifying => {
                self.ai_gateway_verify_box
                    .append(&build_orbit_indicator(11));
                self.ai_gateway_verify_box.append(
                    &gtk::Label::builder()
                        .label("Verifying /models…")
                        .single_line_mode(true)
                        .build(),
                );
            }
            OnboardingGatewayVerifyStatus::Verified => {
                self.ai_gateway_verify_btn
                    .add_css_class("minga-onboarding-ai-action-verified");
                let count = gw.discovered_models.len();
                self.ai_gateway_verify_box.append(
                    &gtk::Label::builder()
                        .label(format!("✓ {count} models"))
                        .single_line_mode(true)
                        .build(),
                );
            }
            OnboardingGatewayVerifyStatus::Failed => {
                self.ai_gateway_verify_box.append(
                    &gtk::Label::builder()
                        .label("Retry verify")
                        .single_line_mode(true)
                        .build(),
                );
            }
        }

        // Verification progress / error detail banner
        clear_box(&self.ai_gateway_status_host);
        match gw.verify_status {
            OnboardingGatewayVerifyStatus::Verifying => {
                let target = if base_url.is_empty() {
                    "GET /models".to_owned()
                } else {
                    format!("GET {}/models", base_url.trim_end_matches('/'))
                };
                self.ai_gateway_status_host.append(
                    &gtk::Label::builder()
                        .label(&target)
                        .xalign(0.0)
                        .wrap(true)
                        .css_classes(["minga-onboarding-ai-meta", "minga-onboarding-mono"])
                        .build(),
                );
                self.ai_gateway_status_host.set_visible(true);
            }
            OnboardingGatewayVerifyStatus::Failed => {
                let err_text = {
                    let s = decode_utf8(&gw.verify_error);
                    if s.is_empty() {
                        "Model gateways require https:// and a reachable /models endpoint."
                            .to_owned()
                    } else {
                        s
                    }
                };
                let banner = gtk::Box::builder()
                    .orientation(gtk::Orientation::Horizontal)
                    .spacing(metrics::spacing::SM as i32)
                    .css_classes(["minga-onboarding-ai-inline-error"])
                    .build();
                banner.append(
                    &gtk::Label::builder()
                        .label(&err_text)
                        .xalign(0.0)
                        .wrap(true)
                        .hexpand(true)
                        .build(),
                );
                self.ai_gateway_status_host.append(&banner);
                self.ai_gateway_status_host.set_visible(true);
            }
            _ => {
                self.ai_gateway_status_host.set_visible(false);
            }
        }

        // Discovered models (preserving keyboard focus across frame updates)
        let focused_model_id = self
            .ai_gateway_model_buttons
            .borrow()
            .iter()
            .find(|(_, btn)| btn.has_focus() || btn.is_focus())
            .map(|(id, _)| id.clone());
        self.ai_gateway_model_buttons.borrow_mut().clear();
        clear_box(&self.ai_gateway_models_host);
        if !gw.discovered_models.is_empty() {
            self.ai_gateway_models_host.append(
                &gtk::Label::builder()
                    .label("Discovered models")
                    .xalign(0.0)
                    .css_classes(["minga-onboarding-ai-meta"])
                    .build(),
            );
            let mut focus_model_btn: Option<gtk::Button> = None;
            for model in &gw.discovered_models {
                let btn = self.build_gateway_model_row(model, running);
                self.ai_gateway_model_buttons
                    .borrow_mut()
                    .push((model.id.clone(), btn.clone()));
                if focused_model_id.as_deref() == Some(model.id.as_slice()) {
                    focus_model_btn = Some(btn.clone());
                }
                self.ai_gateway_models_host.append(&btn);
            }
            self.ai_gateway_models_host.set_visible(true);
            if let Some(btn) = focus_model_btn {
                self.applying_focus.set(true);
                btn.grab_focus();
                self.applying_focus.set(false);
            }
        } else {
            self.ai_gateway_models_host.set_visible(false);
        }

        // Manual models list
        clear_box(&self.ai_gateway_manual_list_host);
        if !gw.manual_models.is_empty() {
            for model in &gw.manual_models {
                self.ai_gateway_manual_list_host
                    .append(&self.build_gateway_manual_model_row(model, running));
            }
            self.ai_gateway_manual_list_host.set_visible(true);
        } else {
            self.ai_gateway_manual_list_host.set_visible(false);
        }
    }

    fn build_gateway_model_row(
        self: &Rc<Self>,
        model: &OnboardingGatewayModel,
        running: bool,
    ) -> gtk::Button {
        let selected = model.selected != 0;
        let btn = gtk::Button::builder()
            .sensitive(!running)
            .css_classes(["minga-onboarding-ai-model-row"])
            .build();
        if selected {
            btn.add_css_class("minga-onboarding-ai-model-selected");
        }
        let row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();
        row.append(&build_checkbox_box(selected));
        row.append(
            &gtk::Label::builder()
                .label(decode_utf8(&model.id))
                .xalign(0.0)
                .hexpand(true)
                .single_line_mode(true)
                .ellipsize(pango::EllipsizeMode::End)
                .css_classes(["minga-onboarding-mono"])
                .build(),
        );
        if model.tools != 0 {
            row.append(
                &gtk::Label::builder()
                    .label("tools")
                    .css_classes(["minga-onboarding-ai-tag"])
                    .build(),
            );
        }
        if model.context_window > 0 {
            row.append(
                &gtk::Label::builder()
                    .label(format!(
                        "{} / {}",
                        format_token_count(model.context_window),
                        format_token_count(model.max_output)
                    ))
                    .css_classes(["minga-onboarding-ai-meta", "minga-onboarding-mono"])
                    .build(),
            );
        }
        btn.set_child(Some(&row));

        let model_id = model.id.clone();
        let next_selected = !selected;
        let weak = Rc::downgrade(self);
        btn.connect_clicked(move |_| {
            if let Some(inner) = weak.upgrade() {
                inner
                    .sink
                    .action(gateway_toggle_model_action(model_id.clone(), next_selected));
            }
        });
        btn
    }

    fn build_gateway_manual_model_row(
        self: &Rc<Self>,
        model: &OnboardingGatewayModel,
        running: bool,
    ) -> gtk::Box {
        let row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .valign(gtk::Align::Center)
            .css_classes(["minga-onboarding-ai-chip"])
            .build();
        let id = decode_utf8(&model.id);
        let tools_label = if model.tools != 0 {
            "tools"
        } else {
            "no tools"
        };
        row.append(
            &gtk::Label::builder()
                .label(format!(
                    "{id} · ctx {} · out {} · {tools_label}",
                    format_token_count(model.context_window),
                    format_token_count(model.max_output)
                ))
                .xalign(0.0)
                .hexpand(true)
                .single_line_mode(true)
                .ellipsize(pango::EllipsizeMode::End)
                .build(),
        );
        let remove_btn = gtk::Button::builder()
            .label("×")
            .sensitive(!running)
            .css_classes(["minga-onboarding-ai-chip-remove"])
            .build();
        let model_id = model.id.clone();
        let weak = Rc::downgrade(self);
        remove_btn.connect_clicked(move |_| {
            if let Some(inner) = weak.upgrade() {
                inner
                    .sink
                    .action(gateway_remove_manual_model_action(model_id.clone()));
            }
        });
        row.append(&remove_btn);
        row
    }

    fn build_config_preview_card(
        self: &Rc<Self>,
        header: &OnboardingHeader,
        lines: &[OnboardingConfigPreviewLine],
        family_list: &str,
        font_size_pt: u8,
        ligatures_enabled: bool,
    ) -> gtk::Box {
        let card = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .css_classes(["minga-onboarding-card"])
            .build();
        let hdr = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .css_classes(["minga-onboarding-card-header"])
            .build();
        let path_text = {
            let s = decode_utf8(&header.config_path_display);
            if s.is_empty() {
                "config.exs".to_owned()
            } else {
                s
            }
        };
        hdr.append(
            &gtk::Label::builder()
                .label(&path_text)
                .xalign(0.0)
                .hexpand(true)
                .single_line_mode(true)
                .ellipsize(pango::EllipsizeMode::End)
                .css_classes(["minga-onboarding-card-meta", "minga-onboarding-mono"])
                .build(),
        );
        let copied_now = self.copy_feedback_active.get();
        let copy_btn = gtk::Button::builder()
            .label(if copied_now { "Copied ✓" } else { "Copy" })
            .css_classes(["minga-onboarding-copy-btn"])
            .build();
        if copied_now {
            copy_btn.add_css_class("minga-onboarding-copy-copied");
        }
        copy_btn.update_property(&[gtk::accessible::Property::Label("Copy config.exs preview")]);
        {
            let mut buttons = self.copy_buttons.borrow_mut();
            buttons.retain(|w| w.upgrade().is_some());
            buttons.push(copy_btn.downgrade());
        }
        let plain = config_preview_plain_text(lines);
        let weak = Rc::downgrade(self);
        copy_btn.connect_clicked(move |btn| {
            btn.clipboard().set_text(&plain);
            if let Some(inner) = weak.upgrade() {
                inner.sink.action(copy_config_preview_action());
                inner.trigger_copy_feedback();
            }
        });
        hdr.append(&copy_btn);
        card.append(&hdr);

        let body = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .css_classes(["minga-onboarding-config-body"])
            .build();
        body.append(&build_code_lines_box(
            lines,
            family_list,
            font_size_pt,
            ligatures_enabled,
            true,
        ));
        card.append(&horizontal_code_scroller(&body));
        card
    }

    fn update_config_preview_card(
        &self,
        header: &OnboardingHeader,
        lines: &[OnboardingConfigPreviewLine],
        family_list: &str,
        font_size_pt: u8,
        ligatures_enabled: bool,
    ) {
        let path_text = {
            let s = decode_utf8(&header.config_path_display);
            if s.is_empty() {
                "config.exs".to_owned()
            } else {
                s
            }
        };
        set_label_if_changed(&self.config_card.path_label, &path_text);
        *self.config_card.copy_plain_text.borrow_mut() = config_preview_plain_text(lines);
        clear_box(&self.config_card.code_body);
        self.config_card.code_body.append(&build_code_lines_box(
            lines,
            family_list,
            font_size_pt,
            ligatures_enabled,
            true,
        ));
    }

    fn trigger_copy_feedback(self: &Rc<Self>) {
        let next_gen = self.copy_feedback_gen.get().wrapping_add(1);
        self.copy_feedback_gen.set(next_gen);
        self.copy_feedback_active.set(true);
        self.apply_copy_button_state(true);

        let weak = Rc::downgrade(self);
        glib::timeout_add_local_once(
            Duration::from_millis(metrics::onboarding::COPY_FEEDBACK_MS),
            move || {
                if let Some(inner) = weak.upgrade()
                    && inner.copy_feedback_gen.get() == next_gen
                {
                    inner.copy_feedback_active.set(false);
                    inner.apply_copy_button_state(false);
                }
            },
        );
    }

    fn apply_copy_button_state(&self, copied: bool) {
        let mut buttons = self.copy_buttons.borrow_mut();
        buttons.retain(|weak_btn| {
            let Some(btn) = weak_btn.upgrade() else {
                return false;
            };
            if copied {
                btn.set_label("Copied ✓");
                btn.add_css_class("minga-onboarding-copy-copied");
            } else {
                btn.set_label("Copy");
                btn.remove_css_class("minga-onboarding-copy-copied");
            }
            true
        });
    }

    fn render_footer(
        &self,
        step_id: &str,
        nav: &OnboardingNav,
        finish: &OnboardingFinishResult,
        tasks: &[OnboardingFinishTask],
    ) {
        let running = finish.phase == OnboardingFinishPhase::Running;
        if step_id == "extras" && finish.phase != OnboardingFinishPhase::Idle {
            self.back_btn.set_visible(false);
            self.footer_hints.set_visible(false);
            clear_box(&self.extras_footer_status_box);
            if let Some((status_text, status_class)) = footer_status_summary(finish, tasks) {
                if finish.phase == OnboardingFinishPhase::Failed {
                    self.extras_footer_status_box
                        .append(&build_extras_task_circle_x(
                            12,
                            "minga-onboarding-extras-icon-failed",
                        ));
                }
                self.extras_footer_status_box.append(
                    &gtk::Label::builder()
                        .label(&status_text)
                        .single_line_mode(true)
                        .css_classes([status_class])
                        .build(),
                );
                self.extras_footer_status_box.set_visible(true);
            } else {
                self.extras_footer_status_box.set_visible(false);
            }

            match finish.phase {
                OnboardingFinishPhase::Running => {
                    self.footer_retry_btn.set_visible(false);
                    self.next_btn_is_home.set(false);
                    clear_box(&self.next_box);
                    self.next_btn
                        .update_property(&[gtk::accessible::Property::Label("Setting up…")]);
                    self.next_box.append(
                        &gtk::Label::builder()
                            .label("Setting up…")
                            .single_line_mode(true)
                            .build(),
                    );
                    self.next_btn.set_sensitive(false);
                    self.next_btn.set_visible(true);
                }
                OnboardingFinishPhase::Failed => {
                    let show_retry = finish.can_retry != 0;
                    self.footer_retry_btn.set_visible(show_retry);
                    self.footer_retry_btn.set_sensitive(show_retry);
                    if let Some(home_label) = finish_home_label(finish) {
                        self.next_btn_is_home.set(true);
                        clear_box(&self.next_box);
                        self.next_btn
                            .update_property(&[gtk::accessible::Property::Label(home_label)]);
                        self.next_box.append(
                            &gtk::Label::builder()
                                .label(home_label)
                                .single_line_mode(true)
                                .build(),
                        );
                        self.next_box
                            .append(&build_shortcut_box("↩", "minga-onboarding-footer-key"));
                        self.next_btn.set_sensitive(true);
                        self.next_btn.set_visible(true);
                    } else {
                        self.next_btn_is_home.set(false);
                        self.next_btn.set_visible(false);
                    }
                }
                OnboardingFinishPhase::Completed => {
                    self.footer_retry_btn.set_visible(false);
                    if let Some(home_label) = finish_home_label(finish) {
                        self.next_btn_is_home.set(true);
                        clear_box(&self.next_box);
                        self.next_btn
                            .update_property(&[gtk::accessible::Property::Label(home_label)]);
                        self.next_box.append(
                            &gtk::Label::builder()
                                .label(home_label)
                                .single_line_mode(true)
                                .build(),
                        );
                        self.next_box
                            .append(&build_shortcut_box("↩", "minga-onboarding-footer-key"));
                        self.next_btn.set_sensitive(true);
                        self.next_btn.set_visible(true);
                    } else {
                        self.next_btn_is_home.set(false);
                        self.next_btn.set_visible(false);
                    }
                }
                OnboardingFinishPhase::Idle => {}
            }
            return;
        }

        self.extras_footer_status_box.set_visible(false);
        self.footer_retry_btn.set_visible(false);
        self.next_btn_is_home.set(false);
        self.next_btn.set_visible(true);
        self.back_btn.set_sensitive(!running);
        self.next_btn.set_sensitive(!running && nav.can_next != 0);
        clear_box(&self.footer_hints);
        let move_key = decode_utf8(&nav.footer_move_key);
        let move_label = decode_utf8(&nav.footer_move_label);
        if !move_key.is_empty() || !move_label.is_empty() {
            let pair = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::XS as i32)
                .valign(gtk::Align::Center)
                .build();
            pair.append(&build_shortcut_box(
                &move_key,
                "minga-onboarding-footer-key",
            ));
            pair.append(
                &gtk::Label::builder()
                    .label(&move_label)
                    .single_line_mode(true)
                    .css_classes(["minga-onboarding-footer-hint"])
                    .build(),
            );
            self.footer_hints.append(&pair);
        }
        let next_hint_key = decode_utf8(&nav.footer_next_key);
        let next_hint_label = decode_utf8(&nav.footer_next_label);
        if !next_hint_key.is_empty() || !next_hint_label.is_empty() {
            let pair = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::XS as i32)
                .valign(gtk::Align::Center)
                .build();
            pair.append(&build_shortcut_box(
                &next_hint_key,
                "minga-onboarding-footer-key",
            ));
            pair.append(
                &gtk::Label::builder()
                    .label(&next_hint_label)
                    .single_line_mode(true)
                    .css_classes(["minga-onboarding-footer-hint"])
                    .build(),
            );
            self.footer_hints.append(&pair);
        }

        let show_back = nav.can_back != 0;
        self.footer_hints.set_visible(!show_back);
        self.back_btn.set_visible(show_back);
        if show_back {
            clear_box(&self.back_box);
            let label = {
                let s = decode_utf8(&nav.back_label);
                if s.is_empty() { "Back".to_owned() } else { s }
            };
            self.back_btn
                .update_property(&[gtk::accessible::Property::Label(&label)]);
            self.back_box.append(
                &gtk::Label::builder()
                    .label(&label)
                    .single_line_mode(true)
                    .build(),
            );
            let key = decode_utf8(&nav.back_key);
            if !key.is_empty() {
                self.back_box
                    .append(&build_shortcut_box(&key, "minga-onboarding-footer-key"));
            }
        }

        clear_box(&self.next_box);
        let next_label = {
            let s = decode_utf8(&nav.next_label);
            if s.is_empty() { "Next".to_owned() } else { s }
        };
        self.next_btn
            .update_property(&[gtk::accessible::Property::Label(&next_label)]);
        self.next_box.append(
            &gtk::Label::builder()
                .label(&next_label)
                .single_line_mode(true)
                .build(),
        );
        let next_key = decode_utf8(&nav.next_key);
        if !next_key.is_empty() {
            self.next_box.append(&build_shortcut_box(
                &next_key,
                "minga-onboarding-footer-key",
            ));
        }
    }
}

fn build_integrations_harness_result_row(harness: &OnboardingMcpHarness) -> gtk::Box {
    let (prefix, class) = match harness.result {
        OnboardingMcpHarnessResult::Configured => ("Configured", "minga-onboarding-ai-status-done"),
        OnboardingMcpHarnessResult::Failed => ("Failed", "minga-onboarding-ai-status-error"),
        _ => ("Skipped", "minga-onboarding-ai-meta"),
    };
    let row = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::SM as i32)
        .valign(gtk::Align::Start)
        .build();
    row.append(
        &gtk::Label::builder()
            .label(decode_utf8(&harness.label))
            .xalign(0.0)
            .single_line_mode(true)
            .css_classes(["minga-onboarding-ai-meta"])
            .build(),
    );
    row.append(
        &gtk::Label::builder()
            .label(prefix)
            .xalign(0.0)
            .single_line_mode(true)
            .css_classes([class])
            .build(),
    );
    let detail = decode_utf8(&harness.result_detail);
    if !detail.is_empty() {
        row.append(
            &gtk::Label::builder()
                .label(&detail)
                .xalign(0.0)
                .wrap(true)
                .hexpand(true)
                .css_classes([class])
                .build(),
        );
    }
    row
}

fn format_palette_title(title: &str) -> String {
    if let Some(idx) = title.strip_suffix(')').and_then(|s| s.rfind(" (")) {
        let (heading, suffix) = title.split_at(idx);
        return format!("{}{}", heading.to_ascii_uppercase(), suffix);
    }
    title.to_ascii_uppercase()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn collapse_breakpoint_matches_840px() {
        assert!(!is_collapsed(0));
        assert!(is_collapsed(760));
        assert!(is_collapsed(839));
        assert!(!is_collapsed(840));
        assert!(!is_collapsed(1160));
        assert_eq!(layout_mode_for_width(760), OnboardingLayoutMode::Stacked);
        assert_eq!(layout_mode_for_width(1080), OnboardingLayoutMode::TwoColumn);
    }

    #[test]
    fn step_and_choice_opacity_ladders_match_anatomy() {
        assert_eq!(step_opacity(0, 0, false), 1.0);
        assert_eq!(step_opacity(0, 0, true), 1.0);
        assert_eq!(step_opacity(0, 1, true), 0.76);
        assert_eq!(step_opacity(1, 0, false), 0.36);
        assert_eq!(choice_opacity(true), 1.0);
        assert_eq!(choice_opacity(false), 0.72);
    }

    #[test]
    fn monospace_filter_removes_aliases_symbols_and_dupes_sorted() {
        let raw = [
            ("Monospace", true),
            ("Fixed", true),
            ("Symbols Nerd Font Mono", true),
            ("Symbols Nerd Font", true),
            ("Noto Color Emoji", true),
            ("Inter", false),
            ("JetBrains Mono", true),
            ("jetbrains mono", true),
            ("Fira Code", true),
            ("  Hack  ", true),
            ("", true),
        ];
        let filtered = filter_monospace_families(raw);
        assert_eq!(filtered, vec!["Fira Code", "Hack", "JetBrains Mono"]);
        assert_eq!(
            encode_available_fonts(&filtered),
            b"Fira Code\nHack\nJetBrains Mono".to_vec()
        );
    }

    #[test]
    fn font_size_clamp_and_parse_enforce_6_to_72() {
        assert_eq!(clamp_font_size(1), 6);
        assert_eq!(clamp_font_size(6), 6);
        assert_eq!(clamp_font_size(14), 14);
        assert_eq!(clamp_font_size(72), 72);
        assert_eq!(clamp_font_size(120), 72);
        assert_eq!(parse_font_size_input("  18 "), Some(18));
        assert_eq!(parse_font_size_input("2"), Some(6));
        assert_eq!(parse_font_size_input("99"), Some(72));
        assert_eq!(parse_font_size_input(""), None);
        assert_eq!(parse_font_size_input("abc"), None);
    }

    #[test]
    fn zoom_hint_is_omitted_when_empty_on_linux() {
        assert!(!should_show_zoom_hint(b""));
        assert!(should_show_zoom_hint(b"zoom live anytime"));
    }

    #[test]
    fn effective_font_and_ligature_class_handle_custom_fallback() {
        let mut appearance = OnboardingAppearanceSection {
            font_family: b"JetBrains Mono".to_vec(),
            custom_font_selected: 0,
            custom_font_text: b"Input Mono".to_vec(),
            custom_font_status: OnboardingCustomFontStatus::NotFound,
            ..Default::default()
        };
        assert_eq!(effective_preview_font_family(&appearance), "JetBrains Mono");
        assert_eq!(
            code_font_family_list("JetBrains Mono"),
            "JetBrains Mono, Symbols Nerd Font Mono, monospace"
        );
        appearance.custom_font_selected = 1;
        assert_eq!(effective_preview_font_family(&appearance), "monospace");
        assert_eq!(
            code_font_family_list("monospace"),
            "Symbols Nerd Font Mono, monospace"
        );
        appearance.custom_font_status = OnboardingCustomFontStatus::Found;
        assert_eq!(effective_preview_font_family(&appearance), "Input Mono");
        assert_eq!(ligature_css_class(true), "minga-onboarding-ligatures-on");
        assert_eq!(ligature_css_class(false), "minga-onboarding-ligatures-off");
    }

    #[test]
    fn font_dropdown_appends_custom_option_and_tracks_selection() {
        let mut appearance = OnboardingAppearanceSection {
            font_options: vec![
                OnboardingFontOption {
                    name: b"JetBrains Mono".to_vec(),
                    bundled: 1,
                    installed: 0,
                    selected: 0,
                },
                OnboardingFontOption {
                    name: b"Fira Code".to_vec(),
                    bundled: 0,
                    installed: 1,
                    selected: 1,
                },
            ],
            ..Default::default()
        };
        let (labels, idx, custom) = font_dropdown_items(&appearance);
        assert_eq!(
            labels,
            vec!["JetBrains Mono (Bundled)", "Fira Code", CUSTOM_FONT_LABEL]
        );
        assert_eq!(idx, 1);
        assert!(!custom);

        appearance.custom_font_selected = 1;
        let (_, custom_idx, is_custom) = font_dropdown_items(&appearance);
        assert_eq!(custom_idx, 2);
        assert!(is_custom);
    }

    #[test]
    fn font_dropdown_and_preview_fall_back_when_configured_default_is_not_installed() {
        let appearance = OnboardingAppearanceSection {
            font_family: b"Menlo".to_vec(),
            font_options: vec![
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
            ],
            custom_font_selected: 0,
            ..Default::default()
        };
        let (labels, idx, custom) = font_dropdown_items(&appearance);
        assert_eq!(
            labels,
            vec!["DejaVu Sans Mono", "Fira Code", CUSTOM_FONT_LABEL]
        );
        assert_eq!(idx, 2);
        assert!(custom);
        assert_eq!(effective_preview_font_family(&appearance), "monospace");

        let empty_inventory = OnboardingAppearanceSection {
            font_family: b"Menlo".to_vec(),
            font_options: Vec::new(),
            custom_font_selected: 0,
            ..Default::default()
        };
        let (empty_labels, empty_idx, empty_custom) = font_dropdown_items(&empty_inventory);
        assert_eq!(empty_labels, vec![CUSTOM_FONT_LABEL]);
        assert_eq!(empty_idx, 0);
        assert!(!empty_custom);
        assert_eq!(effective_preview_font_family(&empty_inventory), "Menlo");

        let zero_font_reconciled = OnboardingAppearanceSection {
            font_family: b"monospace".to_vec(),
            font_options: vec![OnboardingFontOption {
                name: b"monospace".to_vec(),
                bundled: 0,
                installed: 0,
                selected: 1,
            }],
            custom_font_selected: 0,
            ..Default::default()
        };
        let (zero_labels, zero_idx, zero_custom) = font_dropdown_items(&zero_font_reconciled);
        assert_eq!(zero_labels, vec!["monospace", CUSTOM_FONT_LABEL]);
        assert_eq!(zero_idx, 0);
        assert!(!zero_custom);
        assert_eq!(
            effective_preview_font_family(&zero_font_reconciled),
            "monospace"
        );

        let matching_by_name = OnboardingAppearanceSection {
            font_family: b"fira code".to_vec(),
            font_options: vec![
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
            ],
            custom_font_selected: 0,
            ..Default::default()
        };
        let (_, matched_idx, matched_custom) = font_dropdown_items(&matching_by_name);
        assert_eq!(matched_idx, 1);
        assert!(!matched_custom);
        assert_eq!(
            effective_preview_font_family(&matching_by_name),
            "Fira Code"
        );

        let non_ascii_reopened = OnboardingAppearanceSection {
            font_family: "büro mono".as_bytes().to_vec(),
            font_options: vec![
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
            ],
            custom_font_selected: 0,
            ..Default::default()
        };
        let (_, non_ascii_idx, non_ascii_custom) = font_dropdown_items(&non_ascii_reopened);
        assert_eq!(non_ascii_idx, 0);
        assert!(!non_ascii_custom);
        assert_eq!(
            effective_preview_font_family(&non_ascii_reopened),
            "Büro Mono"
        );

        let non_ascii_by_name = OnboardingAppearanceSection {
            font_family: "BÜRO MONO".as_bytes().to_vec(),
            font_options: vec![OnboardingFontOption {
                name: "Büro Mono".as_bytes().to_vec(),
                bundled: 0,
                installed: 1,
                selected: 0,
            }],
            custom_font_selected: 0,
            ..Default::default()
        };
        let (_, non_ascii_name_idx, non_ascii_name_custom) =
            font_dropdown_items(&non_ascii_by_name);
        assert_eq!(non_ascii_name_idx, 0);
        assert!(!non_ascii_name_custom);
        assert_eq!(
            effective_preview_font_family(&non_ascii_by_name),
            "Büro Mono"
        );
    }

    #[test]
    fn outbound_action_builders_match_wire_variants() {
        let unit = |action_id: &[u8], row_id: u64| GuiAction::SurfaceAction {
            surface_id: SURFACE_ONBOARDING,
            offer: SINGLETON_OFFER,
            action_id: action_id.to_vec(),
            row_id,
        };
        let payload = |action_id: &[u8], bytes: &[u8]| GuiAction::SurfaceActionPayload {
            surface_id: SURFACE_ONBOARDING,
            offer: SINGLETON_OFFER,
            action_id: action_id.to_vec(),
            row_id: 0,
            aux_id: 0,
            payload: bytes.to_vec(),
        };
        assert_eq!(
            select_step_action("appearance"),
            payload(b"select_step", b"appearance")
        );
        assert_eq!(next_action(), unit(b"next", 0));
        assert_eq!(back_action(), unit(b"back", 0));
        assert_eq!(finish_action(), unit(b"finish", 0));
        assert_eq!(skip_action(), unit(b"skip", 0));
        assert_eq!(cancel_action(), unit(b"cancel", 0));
        assert_eq!(dismiss_action(b"Skip with defaults"), unit(b"skip", 0));
        assert_eq!(dismiss_action(b"Cancel"), unit(b"cancel", 0));
        assert_eq!(
            set_editing_model_action(OnboardingEditingModel::Vim),
            unit(b"set_editing_model", 0)
        );
        assert_eq!(
            set_editing_model_action(OnboardingEditingModel::Cua),
            unit(b"set_editing_model", 1)
        );
        assert_eq!(
            set_theme_action("catppuccin_latte"),
            payload(b"set_theme", b"catppuccin_latte")
        );
        assert_eq!(
            set_font_family_action("Fira Code"),
            payload(b"set_font_family", b"Fira Code")
        );
        assert_eq!(
            set_font_family_action_seq("Fira Code", 7),
            GuiAction::SurfaceActionPayload {
                surface_id: SURFACE_ONBOARDING,
                offer: SINGLETON_OFFER,
                action_id: b"set_font_family".to_vec(),
                row_id: 0,
                aux_id: 7,
                payload: b"Fira Code".to_vec(),
            }
        );
        assert_eq!(
            custom_font_focus_action(true),
            unit(b"custom_font_focus", 1)
        );
        assert_eq!(
            custom_font_change_action("Input"),
            payload(b"custom_font_change", b"Input")
        );
        assert_eq!(set_font_size_action(200), unit(b"set_font_size", 72));
        assert_eq!(
            set_font_ligatures_action(false),
            unit(b"set_font_ligatures", 0)
        );
        assert_eq!(
            copy_config_preview_action(),
            unit(b"copy_config_preview", 0)
        );
        assert_eq!(
            set_available_fonts_action(&["Fira Code".to_owned(), "Hack".to_owned()]),
            payload(b"set_available_fonts", b"Fira Code\nHack")
        );
    }

    #[test]
    fn accessible_tristate_maps_selection_booleans() {
        assert_eq!(accessible_tristate(true), gtk::AccessibleTristate::True);
        assert_eq!(accessible_tristate(false), gtk::AccessibleTristate::False);
    }

    #[test]
    fn font_selection_seq_acknowledged_handles_zero_ordering_and_wrap() {
        assert!(!font_selection_seq_acknowledged(0, 1));
        assert!(!font_selection_seq_acknowledged(1, 2));
        assert!(font_selection_seq_acknowledged(2, 2));
        assert!(font_selection_seq_acknowledged(5, 2));
        assert!(!font_selection_seq_acknowledged(u32::MAX, 1));
        assert!(font_selection_seq_acknowledged(1, u32::MAX));
    }

    #[test]
    fn source_contains_zero_command_glyphs() {
        let src = include_str!("onboarding.rs");
        assert!(
            !src.contains('\u{2318}'),
            "Linux onboarding.rs must never contain the macOS command glyph"
        );
    }

    #[test]
    fn format_palette_title_preserves_shortcut_case() {
        assert_eq!(format_palette_title("Command palette"), "COMMAND PALETTE");
        assert_eq!(
            format_palette_title("Command palette (x)"),
            "COMMAND PALETTE (x)"
        );
        assert_eq!(
            format_palette_title("Command palette (\u{2303}\u{21e7}P)"),
            "COMMAND PALETTE (\u{2303}\u{21e7}P)"
        );
        assert_eq!(
            format_palette_title("Docked which-key (C-S-k)"),
            "DOCKED WHICH-KEY (C-S-k)"
        );
    }

    #[test]
    fn finish_recovery_actions_and_home_labels() {
        let mut finish = OnboardingFinishResult::default();
        assert_eq!(finish_home_label(&finish), None);

        finish.can_continue_to_home = 1;
        assert_eq!(finish_home_label(&finish), Some("Continue to Home"));

        finish.can_open_home = 1;
        assert_eq!(finish_home_label(&finish), Some("Open Home"));

        let mut payload = GuiOnboarding::default();
        payload.steps.push(OnboardingStep {
            id: b"appearance".to_vec(),
            ..OnboardingStep::default()
        });
        assert_eq!(
            primary_action(&payload),
            GuiAction::SurfaceAction {
                surface_id: SURFACE_ONBOARDING,
                offer: SINGLETON_OFFER,
                action_id: b"finish".to_vec(),
                row_id: 0,
            }
        );

        payload.finish.phase = OnboardingFinishPhase::Failed;
        payload.finish.can_retry = 1;
        assert_eq!(primary_action(&payload), retry_failed_action());

        payload.finish.phase = OnboardingFinishPhase::Completed;
        payload.finish.can_retry = 0;
        payload.finish.can_open_home = 1;
        assert_eq!(primary_action(&payload), open_home_action());
    }

    #[test]
    fn step3_outbound_actions_and_guards() {
        assert_eq!(
            toggle_ai_plugin_action("claude_bridge", true),
            GuiAction::SurfaceActionPayload {
                surface_id: SURFACE_ONBOARDING,
                offer: SINGLETON_OFFER,
                action_id: b"set_ai_plugin_selected".to_vec(),
                row_id: 1,
                aux_id: 0,
                payload: b"claude_bridge".to_vec(),
            }
        );
        assert_eq!(oauth_start_action(), GuiAction::OnboardingOauthStart);
        assert_eq!(oauth_cancel_action(), GuiAction::OnboardingOauthCancel);
        assert_eq!(oauth_sign_out_action(), GuiAction::OnboardingOauthSignOut);
        assert_eq!(
            api_key_save_action("anthropic", "sk-test"),
            GuiAction::OnboardingApiKeySave {
                provider_id: b"anthropic".to_vec(),
                api_key: b"sk-test".to_vec(),
            }
        );
        assert_eq!(
            api_key_delete_action("anthropic"),
            GuiAction::OnboardingApiKeyDelete {
                provider_id: b"anthropic".to_vec(),
            }
        );
        assert_eq!(
            gateway_toggle_action(true),
            GuiAction::SurfaceAction {
                surface_id: SURFACE_ONBOARDING,
                offer: SINGLETON_OFFER,
                action_id: b"set_gateway_expanded".to_vec(),
                row_id: 1,
            }
        );
        assert_eq!(
            gateway_discard_draft_action(),
            GuiAction::OnboardingGatewayDiscardDraft
        );
        assert_eq!(
            ai_input_focus_action(true),
            GuiAction::OnboardingAiInputFocus { focused: true }
        );

        // Local token empty -> Verify alone (never sends set_token("") on retry).
        assert_eq!(gateway_verify_actions(""), vec![gateway_verify_action()]);
        // Local token non-empty -> SetToken immediately before Verify.
        assert_eq!(
            gateway_verify_actions("tok-123"),
            vec![gateway_set_token_action("tok-123"), gateway_verify_action()]
        );

        let apple_hidden = OnboardingAppleIntelligence {
            visible: 0,
            ..Default::default()
        };
        assert!(!should_show_apple_intelligence(&apple_hidden));
        let apple_shown = OnboardingAppleIntelligence {
            visible: 1,
            ..Default::default()
        };
        assert!(should_show_apple_intelligence(&apple_shown));

        assert!(!is_save_key_enabled("", false));
        assert!(!is_save_key_enabled("   ", false));
        assert!(is_save_key_enabled("sk-ant-1", false));
        assert!(!is_save_key_enabled("sk-ant-1", true));

        let mut gw = OnboardingGateway {
            can_verify: 1,
            has_token: 0,
            verify_status: OnboardingGatewayVerifyStatus::Idle,
            ..Default::default()
        };
        assert!(!is_gateway_verify_enabled(&gw, "", false));
        assert!(!is_gateway_verify_enabled(&gw, "   ", false));
        assert!(is_gateway_verify_enabled(&gw, "tok-123", false));
        assert!(!is_gateway_verify_enabled(&gw, "tok-123", true));
        gw.has_token = 1;
        assert!(is_gateway_verify_enabled(&gw, "", false));
        assert!(!is_gateway_verify_enabled(&gw, "", true));
        gw.verify_status = OnboardingGatewayVerifyStatus::Verifying;
        assert!(!is_gateway_verify_enabled(&gw, "tok-123", false));

        assert_eq!(format_token_count(200_000), "200k");
        assert_eq!(format_token_count(1_000_000), "1M");
        assert_eq!(format_token_count(8_192), "8192");

        let lines = vec![
            OnboardingConfigPreviewLine {
                line_number: 1,
                is_active_step: 0,
                twist_kind: OnboardingTwistKind::None,
                tokens: Vec::new(),
            },
            OnboardingConfigPreviewLine {
                line_number: 2,
                is_active_step: 0,
                twist_kind: OnboardingTwistKind::None,
                tokens: Vec::new(),
            },
            OnboardingConfigPreviewLine {
                line_number: 3,
                is_active_step: 1,
                twist_kind: OnboardingTwistKind::Head,
                tokens: Vec::new(),
            },
        ];
        assert_eq!(active_twist_scroll_offset(&lines, 20.0, 100.0), Some(20.0));
        assert_eq!(active_twist_scroll_offset(&[], 20.0, 100.0), None);
    }

    #[test]
    fn step4_outbound_actions_and_helpers() {
        assert_eq!(
            set_mcp_server_action(OnboardingMcpMode::Off),
            GuiAction::SurfaceAction {
                surface_id: SURFACE_ONBOARDING,
                offer: SINGLETON_OFFER,
                action_id: b"set_mcp_server".to_vec(),
                row_id: 0,
            }
        );
        assert_eq!(
            set_mcp_server_action(OnboardingMcpMode::ReadOnly),
            GuiAction::SurfaceAction {
                surface_id: SURFACE_ONBOARDING,
                offer: SINGLETON_OFFER,
                action_id: b"set_mcp_server".to_vec(),
                row_id: 1,
            }
        );
        assert_eq!(
            set_mcp_server_action(OnboardingMcpMode::Sessions),
            GuiAction::SurfaceAction {
                surface_id: SURFACE_ONBOARDING,
                offer: SINGLETON_OFFER,
                action_id: b"set_mcp_server".to_vec(),
                row_id: 2,
            }
        );
        assert_eq!(
            toggle_mcp_harness_action("cursor"),
            GuiAction::SurfaceActionPayload {
                surface_id: SURFACE_ONBOARDING,
                offer: SINGLETON_OFFER,
                action_id: b"toggle_mcp_harness".to_vec(),
                row_id: 0,
                aux_id: 0,
                payload: b"cursor".to_vec(),
            }
        );
        assert_eq!(
            remote_host_focus_action(true),
            GuiAction::SurfaceAction {
                surface_id: SURFACE_ONBOARDING,
                offer: SINGLETON_OFFER,
                action_id: b"remote_host_focus".to_vec(),
                row_id: 1,
            }
        );
        assert_eq!(
            remote_host_change_action("dev@box:2222"),
            GuiAction::SurfaceActionPayload {
                surface_id: SURFACE_ONBOARDING,
                offer: SINGLETON_OFFER,
                action_id: b"remote_host_change".to_vec(),
                row_id: 0,
                aux_id: 0,
                payload: b"dev@box:2222".to_vec(),
            }
        );
        assert_eq!(
            remote_host_add_action(),
            GuiAction::SurfaceAction {
                surface_id: SURFACE_ONBOARDING,
                offer: SINGLETON_OFFER,
                action_id: b"remote_host_add".to_vec(),
                row_id: 0,
            }
        );
        assert_eq!(
            remote_host_remove_action("dev@box:22"),
            GuiAction::SurfaceActionPayload {
                surface_id: SURFACE_ONBOARDING,
                offer: SINGLETON_OFFER,
                action_id: b"remote_host_remove".to_vec(),
                row_id: 0,
                aux_id: 0,
                payload: b"dev@box:22".to_vec(),
            }
        );

        assert_eq!(mcp_mode_label(OnboardingMcpMode::Off), "Off");
        assert_eq!(mcp_mode_label(OnboardingMcpMode::ReadOnly), "Read-only");
        assert_eq!(mcp_mode_label(OnboardingMcpMode::Sessions), "Sessions");

        let mut int = OnboardingIntegrationsSection {
            can_add_remote: 0,
            ..Default::default()
        };
        assert!(!is_add_remote_enabled(&int, false));
        int.can_add_remote = 1;
        assert!(is_add_remote_enabled(&int, false));
        assert!(!is_add_remote_enabled(&int, true));

        let mut finish = OnboardingFinishResult::default();
        assert!(!is_mcp_editing_locked(&finish));
        finish.phase = OnboardingFinishPhase::Failed;
        finish.apply_outcome = OnboardingApplyOutcome::Pending;
        assert!(!is_mcp_editing_locked(&finish));
        finish.phase = OnboardingFinishPhase::Running;
        assert!(is_mcp_editing_locked(&finish));
        finish.phase = OnboardingFinishPhase::Failed;
        finish.apply_outcome = OnboardingApplyOutcome::PartiallyApplied;
        assert!(is_mcp_editing_locked(&finish));
        finish.phase = OnboardingFinishPhase::Completed;
        finish.apply_outcome = OnboardingApplyOutcome::SavedForNextLaunch;
        assert!(is_mcp_editing_locked(&finish));

        assert_eq!(unavailable_harnesses_footnote(&[]), None);
        let one_unavail = vec![OnboardingMcpHarness {
            id: b"codex".to_vec(),
            label: b"Codex".to_vec(),
            selectable: 0,
            install_hint: b"Install the Codex CLI (codex on PATH) to enable automatic MCP setup."
                .to_vec(),
            ..Default::default()
        }];
        assert_eq!(
            unavailable_harnesses_footnote(&one_unavail).as_deref(),
            Some("Install the Codex CLI (codex on PATH) to enable automatic MCP setup.")
        );
        let two_unavail = vec![
            OnboardingMcpHarness {
                id: b"claude".to_vec(),
                label: b"Claude Code".to_vec(),
                selectable: 0,
                install_hint:
                    b"Install the Claude Code CLI (claude on PATH) to enable automatic MCP setup."
                        .to_vec(),
                ..Default::default()
            },
            OnboardingMcpHarness {
                id: b"codex".to_vec(),
                label: b"Codex".to_vec(),
                selectable: 0,
                install_hint:
                    b"Install the Codex CLI (codex on PATH) to enable automatic MCP setup.".to_vec(),
                ..Default::default()
            },
        ];
        assert_eq!(
            unavailable_harnesses_footnote(&two_unavail).as_deref(),
            Some("Install claude or codex on PATH to enable auto-register.")
        );
    }

    #[test]
    fn step5_outbound_actions_and_helpers() {
        assert_eq!(
            set_install_cli_action(true),
            GuiAction::SurfaceAction {
                surface_id: SURFACE_ONBOARDING,
                offer: SINGLETON_OFFER,
                action_id: b"set_install_cli".to_vec(),
                row_id: 1,
            }
        );
        assert_eq!(
            set_install_cli_action(false),
            GuiAction::SurfaceAction {
                surface_id: SURFACE_ONBOARDING,
                offer: SINGLETON_OFFER,
                action_id: b"set_install_cli".to_vec(),
                row_id: 0,
            }
        );
        assert_eq!(
            set_agent_approval_action(OnboardingApprovalMode::None),
            GuiAction::SurfaceAction {
                surface_id: SURFACE_ONBOARDING,
                offer: SINGLETON_OFFER,
                action_id: b"set_agent_approval".to_vec(),
                row_id: 0,
            }
        );
        assert_eq!(
            set_agent_approval_action(OnboardingApprovalMode::Destructive),
            GuiAction::SurfaceAction {
                surface_id: SURFACE_ONBOARDING,
                offer: SINGLETON_OFFER,
                action_id: b"set_agent_approval".to_vec(),
                row_id: 1,
            }
        );
        assert_eq!(
            set_sandbox_enabled_action(true),
            GuiAction::SurfaceAction {
                surface_id: SURFACE_ONBOARDING,
                offer: SINGLETON_OFFER,
                action_id: b"set_sandbox_enabled".to_vec(),
                row_id: 1,
            }
        );
        assert_eq!(
            set_extension_source_action(OnboardingExtensionSource::Hex),
            GuiAction::SurfaceAction {
                surface_id: SURFACE_ONBOARDING,
                offer: SINGLETON_OFFER,
                action_id: b"set_extension_source".to_vec(),
                row_id: 0,
            }
        );
        assert_eq!(
            set_extension_source_action(OnboardingExtensionSource::Git),
            GuiAction::SurfaceAction {
                surface_id: SURFACE_ONBOARDING,
                offer: SINGLETON_OFFER,
                action_id: b"set_extension_source".to_vec(),
                row_id: 1,
            }
        );
        assert_eq!(
            toggle_extension_action("git_extended"),
            GuiAction::SurfaceActionPayload {
                surface_id: SURFACE_ONBOARDING,
                offer: SINGLETON_OFFER,
                action_id: b"toggle_extension".to_vec(),
                row_id: 0,
                aux_id: 0,
                payload: b"git_extended".to_vec(),
            }
        );

        assert_eq!(
            approval_mode_label(OnboardingApprovalMode::None),
            "Autonomous"
        );
        assert_eq!(
            approval_mode_label(OnboardingApprovalMode::Destructive),
            "Ask before writes"
        );
        assert_eq!(
            extension_source_label(OnboardingExtensionSource::Hex),
            "Hex"
        );
        assert_eq!(
            extension_source_label(OnboardingExtensionSource::Git),
            "Git"
        );
        assert_eq!(
            strip_backticks("Use `bwrap` on Linux"),
            "Use bwrap on Linux"
        );

        let mut finish = OnboardingFinishResult::default();
        assert!(!is_extras_editing_locked(&finish));
        assert_eq!(footer_status_summary(&finish, &[]), None);
        assert_eq!(finish_checklist_heading(&finish).0, "ON FINISH");

        finish.phase = OnboardingFinishPhase::Running;
        assert!(is_extras_editing_locked(&finish));
        assert_eq!(
            finish_checklist_heading(&finish).0,
            "ON FINISH · RUNNING SETUP…"
        );
        assert_eq!(
            footer_status_summary(&finish, &[]).map(|(s, _)| s),
            Some("Applying setup…".to_owned())
        );

        finish.phase = OnboardingFinishPhase::Failed;
        finish.apply_outcome = OnboardingApplyOutcome::PartiallyApplied;
        assert!(is_extras_editing_locked(&finish));
        let one_fail = vec![OnboardingFinishTask {
            id: b"cli_launcher".to_vec(),
            label: b"Link minga CLI into PATH".to_vec(),
            status: OnboardingFinishTaskStatus::Failed,
            detail: b"Permission denied".to_vec(),
        }];
        assert_eq!(failed_task_count(&one_fail), 1);
        assert_eq!(
            footer_status_summary(&finish, &one_fail).map(|(s, _)| s),
            Some("1 step failed".to_owned())
        );
        let two_fail = vec![
            one_fail[0].clone(),
            OnboardingFinishTask {
                id: b"mcp_harnesses".to_vec(),
                label: b"Register MCP harnesses".to_vec(),
                status: OnboardingFinishTaskStatus::Failed,
                detail: b"Read-only config".to_vec(),
            },
        ];
        assert_eq!(
            footer_status_summary(&finish, &two_fail).map(|(s, _)| s),
            Some("2 steps failed".to_owned())
        );

        finish.phase = OnboardingFinishPhase::Completed;
        finish.apply_outcome = OnboardingApplyOutcome::SavedForNextLaunch;
        assert!(is_extras_editing_locked(&finish));
        assert_eq!(
            finish_checklist_heading(&finish).0,
            "ON FINISH · SETUP COMPLETE"
        );
        assert_eq!(
            footer_status_summary(&finish, &[]).map(|(s, _)| s),
            Some("✓ Setup saved".to_owned())
        );
        assert!(extras_restart_required(&finish, &[]));

        let no_hex = vec![OnboardingExtensionOption {
            id: b"git_extended".to_vec(),
            label: b"GitExtended".to_vec(),
            recommended: 1,
            selected: 1,
            supports_hex: 0,
            supported_sources_note: b"Git only".to_vec(),
        }];
        assert!(!any_extension_supports_hex(&no_hex));
        let mut extras_no_hex = OnboardingExtrasSection {
            extension_source: OnboardingExtensionSource::Hex,
            extensions: no_hex.clone(),
            ..Default::default()
        };
        assert_eq!(
            effective_extension_source(&extras_no_hex),
            OnboardingExtensionSource::Git
        );
        let with_hex = vec![OnboardingExtensionOption {
            supports_hex: 1,
            ..no_hex[0].clone()
        }];
        assert!(any_extension_supports_hex(&with_hex));
        extras_no_hex.extensions = with_hex;
        assert_eq!(
            effective_extension_source(&extras_no_hex),
            OnboardingExtensionSource::Hex
        );

        let mut rec_finish = OnboardingFinishResult {
            phase: OnboardingFinishPhase::Failed,
            recovery_text: b"Permission denied. Retry failed or continue to Home.".to_vec(),
            ..Default::default()
        };
        let exact_task = vec![OnboardingFinishTask {
            id: b"cli_launcher".to_vec(),
            label: b"Install minga CLI".to_vec(),
            status: OnboardingFinishTaskStatus::Failed,
            detail: b"Permission denied".to_vec(),
        }];
        // Substring match must NOT suppress distinct recovery guidance.
        assert!(should_show_recovery_text(&rec_finish, &exact_task));
        rec_finish.recovery_text = b"Permission denied".to_vec();
        // Exact equality suppresses duplicate line.
        assert!(!should_show_recovery_text(&rec_finish, &exact_task));

        // Completed override notes always render.
        let completed_override = OnboardingFinishResult {
            phase: OnboardingFinishPhase::Completed,
            status_text: b"Setup saved (config override active)".to_vec(),
            recovery_text: b"Effective agent_tool_approval is :all from config.".to_vec(),
            ..Default::default()
        };
        assert_eq!(
            footer_status_summary(&completed_override, &[]).map(|(s, _)| s),
            Some("✓ Setup saved (config override active)".to_owned())
        );
        assert!(should_show_recovery_text(&completed_override, &[]));

        // Unfocused Return on Step 5 partial failure follows Home when permitted.
        let mut partial_payload = GuiOnboarding {
            step_index: 0,
            steps: vec![OnboardingStep {
                id: b"extras".to_vec(),
                ..Default::default()
            }],
            finish: OnboardingFinishResult {
                phase: OnboardingFinishPhase::Failed,
                can_retry: 1,
                can_continue_to_home: 1,
                ..Default::default()
            },
            ..Default::default()
        };
        assert_eq!(
            unfocused_return_action(&partial_payload),
            open_home_action()
        );
        partial_payload.finish.can_continue_to_home = 0;
        assert_eq!(
            unfocused_return_action(&partial_payload),
            retry_failed_action()
        );

        // Task status words distinguish Pending, Done, and Failed for screen readers.
        let pending_task = OnboardingFinishTask {
            id: b"save_config".to_vec(),
            label: b"Save config.exs".to_vec(),
            status: OnboardingFinishTaskStatus::Pending,
            detail: Vec::new(),
        };
        let done_task = OnboardingFinishTask {
            status: OnboardingFinishTaskStatus::Done,
            ..pending_task.clone()
        };
        let failed_task = OnboardingFinishTask {
            status: OnboardingFinishTaskStatus::Failed,
            detail: b"Disk full".to_vec(),
            ..pending_task.clone()
        };
        assert_eq!(
            finish_task_accessible_label(&pending_task),
            "Save config.exs, Pending"
        );
        assert_eq!(
            finish_task_accessible_label(&done_task),
            "Save config.exs, Done"
        );
        assert_eq!(
            finish_task_accessible_label(&failed_task),
            "Save config.exs, Failed: Disk full"
        );
        assert_ne!(
            finish_task_accessible_label(&pending_task),
            finish_task_accessible_label(&done_task)
        );
    }
}
