//! The stylesheet text.
//!
//! GTK widgets come styled by the desktop's theme, so the sheet starts with `* { all: unset; }`, which removes every property the theme set, and then gives each widget the chrome its design needs. Colours are never written here. Every one is a CSS named colour, `@minga_<role id>`, defined from a [`RoleColors`] at the top of the sheet, so recolouring is loading the sheet again with another map.
//!
//! The sheet is loaded at application priority, above the theme's, so a property the sheet sets always wins. Widgets are styled by their GTK node name; a surface adds its own layout under a `minga-` style class and never sets a value the metrics or roles already name.

use minga_model::design_tokens::ColorRole;

use super::metrics::{self, TypeStep, conversation, home, onboarding, radius, spacing};
use super::roles::RoleColors;

/// The name of a role's CSS named colour, without the `@`: `minga_surface`.
pub fn colour_name(role: ColorRole) -> String {
    format!("minga_{}", role.id())
}

/// The `@define-color` lines for a role map.
pub fn define_colours(roles: &RoleColors) -> String {
    ColorRole::ALL
        .iter()
        .map(|role| {
            format!(
                "@define-color {} {};\n",
                colour_name(*role),
                roles.get(*role).to_hex()
            )
        })
        .collect()
}

/// The whole sheet for a role map: the colour definitions, then the rules.
pub fn stylesheet(roles: &RoleColors) -> String {
    let mut sheet = define_colours(roles);
    sheet.push_str(&rules());
    sheet
}

/// The rules, which name colours only as `@minga_*`.
pub fn rules() -> String {
    let mut css = String::new();
    css.push_str("/* Shared chrome metrics come from docs/design_tokens.toml. */\n");
    css.push_str(&reset_and_base());
    css.push_str(&type_steps());
    css.push_str(&controls());
    css.push_str(&lists());
    css.push_str(&scrollbars());
    css.push_str(&popovers());
    css.push_str(&window_frame());
    css.push_str(&modeline());
    css.push_str(&shell());
    css.push_str(&notifications());
    css.push_str(&which_key());
    css.push_str(&minibuffer());
    css.push_str(&picker());
    css.push_str(&agent_conversation());
    css.push_str(&agent_composer());
    css.push_str(&agent_approvals_questions());
    css.push_str(&agent_wave4c());
    css.push_str(&tasks_drawer());
    css.push_str(&structured_list_drawer());
    css.push_str(&task_review());
    css.push_str(&pane_header());
    css.push_str(&act_menu());
    css.push_str(&popover_card());
    css.push_str(&home());
    css.push_str(&new_project_modal());
    css.push_str(&onboarding());
    css.push_str(&file_tree());
    css
}

fn reset_and_base() -> String {
    let body = TypeStep::Body.px();
    format!(
        "
* {{ all: unset; }}

window {{
  background-color: @minga_surface;
  color: @minga_text;
  font-size: {body}px;
}}

/* The window's own background, for a root widget that is not drawn under a `window` node. */
.minga-surface {{ background-color: @minga_surface; color: @minga_text; font-size: {body}px; }}

label {{ color: inherit; }}
label:disabled {{ color: alpha(@minga_text, 0.42); }}
.minga-muted {{ color: @minga_text_muted; }}
.minga-bold {{ font-weight: 700; }}
.monospace {{ font-family: monospace; }}
image {{ -gtk-icon-size: 16px; }}
box, grid, overlay, scrolledwindow, viewport {{ background-color: transparent; }}
/* GTK marks every ancestor of the focus widget focus-visible too, so only the widget that has focus draws the ring. */
*:focus:focus-visible {{ outline: 2px solid @minga_focus; outline-offset: -2px; }}
"
    )
}

fn notifications() -> String {
    let (lg, md, xs, hairline) = (spacing::LG, spacing::MD, spacing::XS, spacing::HAIRLINE);
    let (card_radius, button_radius) = (radius::LG, radius::MD);
    // The error card's button chips are 24 pt tall (docs/design/anatomy.md, "Error card").
    let chip_height = 24;
    format!(
        "
.minga-notification {{
  padding: {lg}px;
  color: @minga_text;
  background: @minga_surface_raised;
  border: 1px solid alpha(currentColor, 0.58);
  border-radius: {card_radius}px;
}}
@keyframes minga-notification-fade {{
  from {{ opacity: 0; }}
  to {{ opacity: 1; }}
}}
.minga-notification-enter {{ animation: minga-notification-fade 160ms ease-out; }}
.minga-notification:hover.minga-notification-opens-messages {{
  background: mix(@minga_surface_raised, @minga_text, 0.06);
}}
.minga-notification:backdrop {{ border-color: alpha(currentColor, 0.35); }}
.minga-notification-error {{ color: @minga_failure; }}
.minga-notification-warning {{ color: @minga_warning; }}
.minga-notification-success {{ color: @minga_done; }}
.minga-notification-progress {{ color: @minga_focus; }}
.minga-notification-info {{ color: @minga_text_muted; }}
.minga-notification-content {{ color: @minga_text; }}
.minga-notification-title {{ font-weight: 600; }}
.minga-notification-close {{ padding: {hairline}px {xs}px; color: @minga_text_muted; }}
button.minga-notification-action {{
  padding: {hairline}px {md}px;
  border-radius: {button_radius}px;
  color: @minga_focus;
  background: alpha(@minga_focus, 0.14);
}}
button.minga-notification-action:hover {{ background: alpha(@minga_focus, 0.24); }}
.minga-notification-reason {{ color: @minga_text_muted; }}
separator.minga-notification-rule {{ margin: 0 -{lg}px; background: @minga_border; min-height: 1px; }}
button.minga-notification-chip {{
  min-height: {chip_height}px;
  padding: 0 {md}px;
  border-radius: {button_radius}px;
  background: alpha(@minga_focus, 0.14);
}}
button.minga-notification-chip:hover {{ background: alpha(@minga_focus, 0.24); }}
.minga-notification-chip-label {{ color: @minga_focus; font-weight: 500; }}
.minga-notification-key {{ color: @minga_text_muted; font-weight: 600; }}
button.minga-notification-more {{
  padding: {xs}px {md}px;
  border: 1px solid @minga_border;
  border-radius: {button_radius}px;
  background: @minga_surface_raised;
}}
button.minga-notification-more:hover {{ background: mix(@minga_surface_raised, @minga_text, 0.08); }}
"
    )
}

fn type_steps() -> String {
    TypeStep::ALL
        .iter()
        .map(|step| {
            format!(
                ".minga-text-{} {{ font-size: {}px; }}\n",
                step.name(),
                step.px()
            )
        })
        .collect()
}

fn controls() -> String {
    let pitch = metrics::ROW_PITCH;
    let (sm, md, lg) = (radius::SM, spacing::MD, spacing::LG);
    let pad_v = spacing::HAIRLINE;
    format!(
        "
button {{
  min-height: {pitch}px;
  padding: {pad_v}px {lg}px;
  border-radius: {sm}px;
  background-color: alpha(@minga_text, 0.08);
  color: @minga_text;
}}
button:hover {{ background-color: alpha(@minga_text, 0.14); }}
button:active {{ background-color: alpha(@minga_text, 0.22); }}
button:disabled {{ color: alpha(@minga_text, 0.42); background-color: alpha(@minga_text, 0.04); }}
button.flat {{ background-color: transparent; }}
button.flat:hover {{ background-color: alpha(@minga_text, 0.10); }}

entry {{
  min-height: {pitch}px;
  padding: 0 {md}px;
  border-radius: {sm}px;
  border: 1px solid alpha(@minga_border, 0.5);
  background-color: @minga_surface_raised;
  color: @minga_text;
  caret-color: @minga_focus;
}}
entry:focus-within {{ border-color: @minga_focus; }}
entry:disabled {{ color: alpha(@minga_text, 0.42); }}
entry text {{ color: inherit; min-height: {pitch}px; }}
entry text placeholder {{ color: @minga_text_muted; }}
entry text selection, label selection {{ background-color: alpha(@minga_focus, 0.35); color: @minga_text; }}

separator {{ background-color: alpha(@minga_border, 0.5); min-width: 1px; min-height: 1px; }}
"
    )
}

fn lists() -> String {
    let pitch = metrics::ROW_PITCH;
    let (sm, lg) = (radius::SM, spacing::LG);
    format!(
        "
list, listview {{ background-color: transparent; color: @minga_text; }}
row {{
  min-height: {pitch}px;
  padding: 0 {lg}px;
  border-radius: {sm}px;
  color: @minga_text;
}}
row:hover {{ background-color: alpha(@minga_text, 0.06); }}
row:selected {{ background-color: alpha(@minga_focus, 0.28); color: @minga_text; }}
row:disabled {{ color: alpha(@minga_text, 0.42); }}
"
    )
}

fn scrollbars() -> String {
    let track = spacing::MD + spacing::HAIRLINE;
    let thumb = spacing::SM;
    let gap = spacing::HAIRLINE;
    let long = spacing::SECTION;
    let round = radius::SM;
    format!(
        "
scrollbar {{ background-color: transparent; }}
scrollbar trough {{ background-color: transparent; }}
scrollbar.vertical {{ min-width: {track}px; }}
scrollbar.horizontal {{ min-height: {track}px; }}
scrollbar slider {{
  background-color: alpha(@minga_text_muted, 0.45);
  border-radius: {round}px;
}}
scrollbar.vertical slider {{ min-width: {thumb}px; min-height: {long}px; margin: 0 {gap}px; }}
scrollbar.horizontal slider {{ min-height: {thumb}px; min-width: {long}px; margin: {gap}px 0; }}
scrollbar slider:hover {{ background-color: alpha(@minga_text_muted, 0.7); }}
scrollbar slider:active {{ background-color: alpha(@minga_text_muted, 0.85); }}
"
    )
}

fn popovers() -> String {
    let (lg, sm) = (radius::LG, spacing::SM);
    format!(
        "
popover > contents {{
  background-color: @minga_surface_raised;
  color: @minga_text;
  border: 1px solid alpha(@minga_border, 0.5);
  border-radius: {lg}px;
  padding: {sm}px;
}}
popover > arrow {{ background-color: transparent; min-width: 0; min-height: 0; }}
"
    )
}

/// The window frame's look when the window is focused and when it is not (`Linux_FocusLost`). GTK sets the backdrop state on a window that lost focus and passes it to every widget inside, so each rule here is the resting form of a focused one. Nothing moves or closes, and the sheet never draws a focus border of its own: the frame belongs to the desktop.
fn window_frame() -> String {
    let (xl, md) = (radius::XL, spacing::MD);
    let hairline = spacing::HAIRLINE;
    let tight = spacing::XS + spacing::HAIRLINE + spacing::PIXEL;
    let close = spacing::PANEL;
    let bar = spacing::SECTION + spacing::SM;
    let mark = TypeStep::Toolbar.px();
    let line = spacing::XL + spacing::HAIRLINE;
    format!(
        "
.minga-frame {{
  background-color: @minga_surface;
  border: 1px solid @minga_surface_bar;
  border-radius: {xl}px;
}}

/* A window GTK decorates itself (the header bar case, GNOME) draws the drop shadow `Linux_WindowFrame` shows. GTK's resize edges, which it keeps around a decorated window with or without a shadow, sit inside it. KWin and Sway draw the frame themselves, GTK gives that window no `csd` class, and the rule does not apply. The shadow is the surface bar shaded nearly to black, so it reads as a shadow on light themes too. */
window.csd {{
  margin: 0;
  border-radius: {xl}px;
  box-shadow: 0 10px 30px alpha(shade(@minga_surface_bar, 0.2), 0.45);
}}
window.csd:backdrop {{ box-shadow: 0 10px 30px alpha(shade(@minga_surface_bar, 0.2), 0.3); }}
window.csd.maximized, window.csd.fullscreen, window.csd.tiled, window.csd.tiled-top, window.csd.tiled-bottom, window.csd.tiled-left, window.csd.tiled-right {{ box-shadow: none; border-radius: 0; }}

.minga-headerbar {{
  min-height: {bar}px;
  padding: 0 {tight}px;
  background-color: @minga_surface_bar;
  border-bottom: 1px solid alpha(@minga_text, 0.06);
}}
.minga-headerbar:backdrop {{ background-color: @minga_surface; }}
.minga-wordmark {{ font-style: italic; font-size: {mark}px; color: @minga_text_muted; margin-left: {md}px; }}
.minga-title {{ font-weight: 700; color: @minga_text; }}
.minga-title:backdrop {{ font-weight: 400; color: @minga_text_muted; }}
.minga-subtitle {{ color: @minga_text_muted; }}
.minga-subtitle:backdrop {{ color: alpha(@minga_text_muted, 0.8); }}
.minga-window-close, .minga-headerbar windowcontrols button {{
  min-width: {close}px;
  min-height: {close}px;
  padding: 0;
  border-radius: {close}px;
  background-color: alpha(@minga_text, 0.10);
  color: @minga_text;
}}
.minga-headerbar windowcontrols {{ border-spacing: {md_gap}px; }}
.minga-headerbar windowcontrols button {{ margin: {control_margin}px 0; padding: 0 {pixel}px; }}
.minga-headerbar windowcontrols image {{ -gtk-icon-size: 12px; }}
.minga-window-close:backdrop, .minga-headerbar windowcontrols button:backdrop {{ background-color: alpha(@minga_text, 0.05); color: @minga_text_muted; }}

.minga-content {{ background-color: transparent; padding-top: {hairline}px; }}
.minga-content:backdrop {{ opacity: 0.78; }}
.minga-line {{ min-height: {line}px; }}
.minga-gutter {{ color: @minga_text_muted; }}
.minga-cursor {{ min-width: {cursor_w}px; min-height: {cursor_h}px; border: 1px solid @minga_you; background-color: @minga_you; }}
.minga-cursor:backdrop {{ background-color: transparent; }}
",
        control_margin = (spacing::SECTION + spacing::SM - spacing::PANEL) / 2,
        md_gap = spacing::SM,
        pixel = spacing::PIXEL,
        cursor_w = spacing::MD - 2 * spacing::PIXEL,
        cursor_h = spacing::XL - 2 * spacing::PIXEL,
    )
}

fn modeline() -> String {
    let height = spacing::SECTION;
    let side = spacing::XL;
    let hairline = spacing::HAIRLINE;
    let xs = spacing::XS;
    let sm = spacing::SM;
    let md = spacing::MD;
    let lg = spacing::LG;
    let radius_sm = radius::SM;
    let radius_md = radius::MD;
    let radius_lg = radius::LG;
    let pitch = metrics::ROW_PITCH;
    let small = TypeStep::Small.px();
    let body = TypeStep::Body.px();
    let emphasis = TypeStep::Emphasis.px();
    let title = TypeStep::Title.px();
    let mut css = format!(
        "
.minga-semibold {{ font-weight: 600; }}
.minga-medium {{ font-weight: 500; }}
.minga-underline {{ text-decoration: underline; }}
.minga-italic {{ font-style: italic; }}

.minga-modeline {{
  min-height: {height}px;
  padding: 0 {side}px;
  background-color: @minga_surface_bar;
  color: @minga_text_muted;
}}
.minga-modeline:backdrop {{
  background-color: @minga_surface_bar;
  color: @minga_text_muted;
}}

.minga-modeline button.minga-modeline-btn {{
  min-height: {height}px;
  padding: 0;
  border-radius: {radius_sm}px;
  background-color: transparent;
  color: inherit;
}}
.minga-modeline button.minga-modeline-btn:hover {{ background-color: alpha(@minga_text, 0.08); }}
.minga-modeline button.minga-modeline-btn:active {{ background-color: alpha(@minga_text, 0.14); }}
.minga-modeline button.minga-modeline-btn:disabled {{ background-color: transparent; color: alpha(@minga_text, 0.42); }}

.minga-modeline button.minga-modeline-mcp-icon-btn {{
  min-width: 24px;
  min-height: {height}px;
  padding: 0;
  border: none;
  border-radius: {radius_sm}px;
  background-color: transparent;
}}
.minga-modeline button.minga-modeline-mcp-icon-btn:hover {{ background-color: alpha(@minga_text, 0.08); }}
.minga-modeline button.minga-modeline-mcp-icon-btn:active {{ background-color: alpha(@minga_text, 0.14); }}

popover.minga-mcp-popover > contents {{
  padding: 0;
  background-color: @minga_surface;
  border: 1px solid alpha(@minga_border, 0.45);
  border-radius: {radius_lg}px;
  color: @minga_text;
}}
popover.minga-mcp-popover > arrow {{
  background-color: @minga_surface_bar;
  border-color: alpha(@minga_border, 0.45);
}}
.minga-mcp-popover-card {{
  background-color: @minga_surface;
  border-radius: {radius_lg}px;
  min-width: 280px;
}}
.minga-mcp-popover-header {{
  min-height: 36px;
  padding: 0 {lg}px;
  background-color: @minga_surface_bar;
  border-bottom: 1px solid alpha(@minga_border, 0.30);
}}
.minga-mcp-popover-title {{
  font-size: {title}px;
  font-weight: 600;
  color: @minga_text;
}}
.minga-mcp-popover-badge {{
  min-height: 20px;
  padding: 0 {md}px;
  border-radius: 10px;
  font-size: {small}px;
  font-weight: 600;
}}
.minga-mcp-popover-badge.minga-role-done {{
  background-color: alpha(@minga_done, 0.14);
  color: @minga_done;
}}
.minga-mcp-popover-badge.minga-role-warning {{
  background-color: alpha(@minga_warning, 0.14);
  color: @minga_warning;
}}
.minga-mcp-popover-body {{
  padding: {md}px {lg}px;
  background-color: @minga_surface;
  font-size: {body}px;
}}
.minga-mcp-popover-warning {{
  color: @minga_warning;
  font-weight: 500;
}}
.minga-mcp-popover-kv-key {{
  color: @minga_text_muted;
}}
.minga-mcp-popover-kv-val {{
  color: @minga_text;
}}
.minga-mcp-popover-footer {{
  min-height: 36px;
  padding: 0 {lg}px;
  background-color: @minga_surface_bar;
  border-top: 1px solid alpha(@minga_border, 0.30);
}}
.minga-mcp-popover-action {{
  min-height: 24px;
  padding: 0 {md}px;
  border-radius: {radius_md}px;
  border: 1px solid alpha(@minga_border, 0.50);
  background-color: alpha(@minga_text, 0.06);
  color: @minga_text;
  font-size: {body}px;
}}
.minga-mcp-popover-action:hover {{ background-color: alpha(@minga_text, 0.12); }}
.minga-mcp-popover-action:active {{ background-color: alpha(@minga_text, 0.18); }}
.minga-mcp-popover-action-key {{
  font-family: monospace;
  font-size: {small}px;
  color: @minga_text_muted;
}}

.minga-modeline button.minga-mode-pill-btn:hover,
.minga-modeline button.minga-mode-pill-btn:active {{
  background-color: transparent;
}}
.minga-modeline button.minga-mode-pill-btn:hover .minga-mode-pill {{ opacity: 0.9; }}
.minga-modeline button.minga-mode-pill-btn:active .minga-mode-pill {{ opacity: 0.8; }}

label.minga-mode-pill {{
  font-size: {body}px;
  font-weight: 600;
  padding: {hairline}px {sm}px;
  border-radius: {radius_sm}px;
  background-color: @minga_focus;
  color: @minga_surface_bar;
}}
.minga-mode-pill-label {{
  font-size: {body}px;
  font-weight: 600;
  padding: {hairline}px {sm}px;
}}
.minga-mode-pill:backdrop {{ opacity: 0.78; }}

.minga-modeline-primary {{ font-size: {emphasis}px; font-weight: 600; }}
.minga-modeline-body {{ font-size: {body}px; }}
.minga-modeline-fg {{ color: @minga_text; }}
.minga-modeline:backdrop .minga-modeline-fg {{ color: @minga_text_muted; }}
.minga-modeline-echo {{ color: alpha(@minga_text, 0.9); }}
.minga-modeline:backdrop .minga-modeline-echo {{ color: @minga_text_muted; }}
.minga-modeline-action-key {{ font-size: {body}px; font-weight: 500; font-family: monospace; color: @minga_focus; }}
.minga-modeline-pending {{ font-size: {body}px; font-family: monospace; color: @minga_text_muted; }}
.minga-recording-dot {{
  min-width: {sm}px;
  min-height: {sm}px;
  border-radius: {dot_radius}px;
  background-color: @minga_you;
}}
.minga-modeline-unsaved-dot {{
  min-width: 5px;
  min-height: 5px;
  background-color: transparent;
}}

.minga-modeline button.minga-review-btn {{
  min-height: {pitch}px;
  min-width: {pitch}px;
  padding: 0 {sm}px;
  border-radius: {radius_sm}px;
  background-color: transparent;
  color: @minga_text;
  font-size: {body}px;
}}
.minga-modeline button.minga-review-btn.minga-review-compact {{ padding: 0 {xs}px; }}
.minga-modeline button.minga-review-btn.minga-review-icon {{ padding: 0; }}
.minga-modeline button.minga-review-btn:hover {{ background-color: alpha(@minga_text, 0.08); }}
.minga-modeline button.minga-review-btn:active {{ background-color: alpha(@minga_text, 0.14); }}
.minga-modeline button.minga-review-btn:disabled {{ background-color: transparent; color: @minga_text; opacity: 0.4; }}
.minga-modeline button.minga-review-btn:disabled label {{ color: inherit; }}
.minga-modeline:backdrop button.minga-review-btn {{ color: @minga_text_muted; }}
",
        dot_radius = sm / 2,
    );
    for role in ColorRole::ALL {
        let id = role.id();
        css.push_str(&format!(".minga-role-{id} {{ color: @minga_{id}; }}\n"));
    }
    css
}

/// The shell's own chrome: a surface's fallback card (the empty-state anatomy of `docs/design/anatomy.md`), the protocol error, and the notice. The editor draws its caret as its focus, so it has no focus ring.
fn shell() -> String {
    let (panel, xs, sm, lg, md) = (
        spacing::PANEL,
        spacing::XS,
        spacing::SM,
        spacing::LG,
        spacing::MD,
    );
    let (radius_lg, radius_md) = (radius::LG, radius::MD);
    let emphasis = TypeStep::Emphasis.px();
    let body = TypeStep::Body.px();
    let small = TypeStep::Small.px();
    format!(
        "
.minga-editor-area {{ background-color: @minga_surface; }}
minga-editor:focus:focus-visible {{ outline: none; }}
minga-editor.minga-editor-drop-active {{
  outline: 2px solid @minga_focus;
  outline-offset: -2px;
}}
.minga-fallback {{
  margin: {lg}px;
  padding: {panel}px {lg}px {panel}px {panel}px;
  border-radius: {radius_lg}px;
  border: 1px solid alpha(@minga_border, 0.5);
  background-color: @minga_surface_raised;
  color: @minga_text;
}}
.minga-fallback-title {{ font-size: {emphasis}px; font-weight: 600; color: @minga_text; }}
.minga-fallback-why {{ font-size: {body}px; color: @minga_text_muted; margin-top: {xs}px; }}
.minga-fallback-bar {{ padding: 0 {md}px; }}
.minga-fallback-bar .minga-fallback-why {{ margin-top: 0; }}
.minga-error-scrim {{ background-color: alpha(@minga_surface, 0.92); }}
.minga-error-title {{ font-size: {emphasis}px; font-weight: 600; color: @minga_failure; }}
.minga-notice {{
  margin: {lg}px;
  padding: {xs}px {md}px;
  border-radius: {radius_md}px;
  background-color: @minga_surface_raised;
  border: 1px solid alpha(@minga_border, 0.5);
  color: @minga_text;
}}
.minga-resync-badge {{
  margin: {lg}px;
  padding: {xs}px {md}px;
  border-radius: {radius_md}px;
  background-color: alpha(@minga_surface_raised, 0.94);
  border: 1px solid alpha(@minga_border, 0.6);
  color: @minga_text;
}}
.minga-resync-label {{ font-size: {small}px; color: @minga_text; }}
.minga-resync-retry {{
  padding: {xs}px {sm}px;
  border-radius: {radius_md}px;
  background-color: alpha(@minga_border, 0.25);
  color: @minga_text;
}}
.minga-resync-retry:focus-visible,
.minga-resync-retry:focus {{
  outline: 2px solid @minga_focus;
  outline-offset: 1px;
  background-color: alpha(@minga_focus, 0.28);
}}
"
    )
}

fn which_key() -> String {
    let pitch = metrics::ROW_PITCH;
    let header_h = spacing::SECTION + spacing::MD;
    let row_h = pitch + spacing::HAIRLINE;
    let row_pad_h = spacing::MD + spacing::HAIRLINE;
    let pill_pad_h = spacing::LG - spacing::PIXEL;
    let (xs, sm, md, lg, xl) = (
        spacing::XS,
        spacing::SM,
        spacing::MD,
        spacing::LG,
        spacing::XL,
    );
    let (radius_md, radius_lg) = (radius::MD, radius::LG);
    format!(
        "
.minga-which-key {{
  background-color: @minga_surface_raised;
  color: @minga_text;
  border-top: 1px solid alpha(@minga_border, 0.65);
  border-radius: {radius_lg}px {radius_lg}px 0 0;
  padding: 0;
  box-shadow: 0 -{xs}px 14px alpha(shade(@minga_surface_bar, 0.2), 0.30);
  opacity: 0;
  transition: opacity 120ms ease-out;
}}
.minga-which-key.minga-wk-open {{ opacity: 1; }}
.minga-which-key.minga-wk-instant {{ transition: none; }}
.minga-which-key:backdrop {{
  background-color: @minga_surface;
  border-top-color: alpha(@minga_border, 0.35);
}}
.minga-wk-header {{
  min-height: {header_h}px;
  padding: 0 {xl}px;
  background-color: @minga_surface_bar;
  border-bottom: 1px solid alpha(@minga_border, 0.40);
}}
.minga-which-key.minga-wk-light .minga-wk-header {{
  background-color: alpha(@minga_surface, 0.55);
}}
.minga-which-key:backdrop .minga-wk-header {{
  background-color: @minga_surface_bar;
  border-bottom-color: alpha(@minga_border, 0.25);
}}
button.minga-wk-crumb, .minga-wk-crumb {{
  min-height: {pitch}px;
  padding: 0 {md}px;
  border-radius: {radius_md}px;
  background-color: alpha(@minga_text, 0.09);
  border: 1px solid alpha(@minga_text, 0.16);
}}
.minga-which-key.minga-wk-light button.minga-wk-crumb,
.minga-which-key.minga-wk-light .minga-wk-crumb {{
  background-color: alpha(@minga_surface, 0.80);
  border-color: alpha(@minga_border, 0.45);
}}
.minga-wk-crumb.minga-wk-crumb-active,
.minga-which-key.minga-wk-light .minga-wk-crumb.minga-wk-crumb-active {{
  background-color: alpha(@minga_focus, 0.12);
  border-color: alpha(@minga_focus, 0.28);
}}
button.minga-wk-crumb:hover,
.minga-which-key.minga-wk-light button.minga-wk-crumb:hover {{
  background-color: alpha(@minga_focus, 0.14);
  border-color: alpha(@minga_focus, 0.28);
}}
button.minga-wk-crumb:backdrop, .minga-wk-crumb:backdrop,
.minga-which-key.minga-wk-light button.minga-wk-crumb:backdrop,
.minga-which-key.minga-wk-light .minga-wk-crumb:backdrop,
.minga-wk-crumb.minga-wk-crumb-active:backdrop {{
  background-color: alpha(@minga_text, 0.05);
  border-color: alpha(@minga_border, 0.25);
}}
.minga-wk-crumb-key {{ color: @minga_focus; font-weight: 600; }}
.minga-wk-crumb-key:backdrop {{ color: @minga_text_muted; }}
.minga-wk-crumb-label {{ font-weight: 600; color: @minga_text; }}
.minga-wk-crumb-label:backdrop {{ color: @minga_text_muted; }}
button.minga-wk-hint {{
  min-height: {pitch}px;
  padding: 0 {pill_pad_h}px;
  border-radius: {radius_md}px;
  background-color: alpha(@minga_text, 0.09);
  border: 1px solid alpha(@minga_text, 0.16);
}}
.minga-which-key.minga-wk-light button.minga-wk-hint {{
  background-color: alpha(@minga_surface, 0.80);
  border-color: alpha(@minga_border, 0.45);
}}
button.minga-wk-hint:hover,
.minga-which-key.minga-wk-light button.minga-wk-hint:hover {{
  background-color: alpha(@minga_focus, 0.14);
  border-color: alpha(@minga_focus, 0.28);
}}
button.minga-wk-hint:backdrop,
.minga-which-key.minga-wk-light button.minga-wk-hint:backdrop {{
  background-color: alpha(@minga_text, 0.05);
  border-color: alpha(@minga_border, 0.25);
}}
.minga-wk-hint-key {{ color: @minga_focus; font-weight: 600; }}
.minga-wk-hint-key:backdrop {{ color: @minga_text_muted; }}
.minga-wk-body {{ padding: {lg}px {xl}px {xl}px {xl}px; }}
minga-which-key-flow {{ color: alpha(@minga_border, 0.20); }}
minga-which-key-flow:backdrop {{ color: alpha(@minga_border, 0.12); }}
.minga-wk-group-name {{ font-weight: 600; color: @minga_text_muted; margin: 0 0 {sm}px 0; }}
.minga-wk-list {{ background-color: transparent; }}
.minga-wk-list row.minga-wk-row {{
  min-height: {row_h}px;
  padding: 0 {row_pad_h}px;
  margin-bottom: {sm}px;
  border-radius: {radius_lg}px;
  background-color: alpha(@minga_text, 0.055);
  border: 1px solid alpha(@minga_text, 0.10);
}}
.minga-wk-list row.minga-wk-row:last-child {{ margin-bottom: 0; }}
.minga-which-key.minga-wk-light .minga-wk-list row.minga-wk-row {{
  background-color: alpha(@minga_surface, 0.55);
  border-color: alpha(@minga_text, 0.10);
}}
.minga-wk-list row.minga-wk-row:hover {{ background-color: alpha(@minga_focus, 0.14); }}
.minga-which-key.minga-wk-light .minga-wk-list row.minga-wk-row:hover {{
  background-color: alpha(@minga_focus, 0.10);
}}
.minga-wk-list row.minga-wk-row:backdrop,
.minga-which-key.minga-wk-light .minga-wk-list row.minga-wk-row:backdrop {{
  background-color: alpha(@minga_text, 0.03);
  border-color: alpha(@minga_text, 0.06);
}}
.minga-wk-list row.minga-wk-row:hover:backdrop {{ background-color: alpha(@minga_text, 0.08); }}
.minga-wk-key {{ color: @minga_focus; font-weight: 600; }}
.minga-wk-key:backdrop {{ color: @minga_text_muted; }}
.minga-wk-label {{ color: @minga_text; }}
.minga-wk-label:backdrop {{ color: @minga_text_muted; }}
.minga-wk-icon-group {{ color: @minga_group; }}
.minga-wk-icon-group:backdrop {{ color: alpha(@minga_group, 0.78); }}
.minga-wk-chevron {{ color: @minga_group; }}
.minga-wk-chevron:backdrop {{ color: alpha(@minga_group, 0.78); }}
.minga-wk-platform-key {{ color: @minga_text_muted; font-weight: 500; }}
.minga-wk-platform-key:backdrop {{ color: alpha(@minga_text_muted, 0.78); }}
.minga-tone-needs-you {{ color: @minga_needs_you; }}
.minga-tone-needs-you:backdrop {{ color: alpha(@minga_needs_you, 0.78); }}
.minga-tone-failure {{ color: @minga_failure; }}
.minga-tone-failure:backdrop {{ color: alpha(@minga_failure, 0.78); }}
"
    )
}

fn minibuffer() -> String {
    let pitch = metrics::ROW_PITCH;
    let bar_h = spacing::SECTION;
    let row_h = spacing::PANEL + spacing::XS;
    let (pixel, hairline, xs, sm, md, lg) = (
        spacing::PIXEL,
        spacing::HAIRLINE,
        spacing::XS,
        spacing::SM,
        spacing::MD,
        spacing::LG,
    );
    let radius_sm = radius::SM;
    format!(
        "
.minga-minibuffer {{
  background-color: @minga_surface_raised;
  color: @minga_text;
  border-top: 1px solid alpha(@minga_border, 0.45);
}}
.minga-minibuffer:backdrop {{
  background-color: @minga_surface;
  border-top-color: alpha(@minga_border, 0.25);
}}
.minga-mb-bar {{ min-height: {bar_h}px; padding: 0 {lg}px; }}
.minga-mb-bar.minga-mb-divided {{ border-top: 1px solid alpha(@minga_border, 0.35); }}
.minga-minibuffer:backdrop .minga-mb-bar.minga-mb-divided {{ border-top-color: alpha(@minga_border, 0.25); }}
.minga-mb-prompt {{ font-weight: 600; color: @minga_focus; }}
.minga-mb-prompt-text {{ font-weight: 600; color: @minga_text; }}
.minga-mb-prompt:backdrop, .minga-mb-prompt-text:backdrop {{ color: @minga_text_muted; }}
minga-minibuffer-input {{ color: @minga_text; min-height: {bar_h}px; }}
minga-minibuffer-input:backdrop {{ color: @minga_text_muted; }}
.minga-mb-context {{ color: @minga_text_muted; }}
.minga-mb-error {{ color: @minga_failure; }}
.minga-mb-badge {{
  padding: {hairline}px {sm}px;
  border-radius: {radius_sm}px;
  background-color: alpha(@minga_text, 0.10);
  color: alpha(@minga_text, 0.80);
}}
.minga-mb-badge:backdrop {{ color: @minga_text_muted; }}
.minga-mb-count {{ color: @minga_text_muted; padding: {hairline}px {lg}px; }}
.minga-mb-candidates {{ background-color: transparent; }}
.minga-mb-candidates row {{
  min-height: {row_h}px;
  margin: 0 {xs}px;
  padding: 0 {md}px;
  border-radius: {radius_sm}px;
}}
.minga-mb-candidates row:hover {{ background-color: alpha(@minga_text, 0.06); }}
.minga-mb-candidates row:selected {{ background-color: alpha(@minga_focus, 0.28); color: @minga_text; }}
.minga-minibuffer:backdrop .minga-mb-candidates row {{ color: @minga_text_muted; }}
.minga-minibuffer:backdrop .minga-mb-candidates row:hover {{ background-color: alpha(@minga_text, 0.04); }}
.minga-minibuffer:backdrop .minga-mb-candidates row:selected {{ background-color: alpha(@minga_text, 0.12); color: @minga_text_muted; }}
.minga-mb-desc {{ color: @minga_text_muted; }}
.minga-mb-candidates row:selected .minga-mb-desc {{ color: alpha(@minga_text, 0.75); }}
.minga-minibuffer:backdrop .minga-mb-candidates row:selected .minga-mb-desc {{ color: alpha(@minga_text_muted, 0.75); }}
.minga-mb-annotation {{
  padding: {pixel}px {xs}px;
  border-radius: {radius_sm}px;
  background-color: alpha(@minga_text, 0.06);
  color: @minga_text_muted;
}}
.minga-mb-candidates row:selected .minga-mb-annotation {{
  color: alpha(@minga_text, 0.65);
  background-color: alpha(@minga_text, 0.08);
}}
.minga-minibuffer:backdrop .minga-mb-candidates row:selected .minga-mb-annotation {{
  color: alpha(@minga_text_muted, 0.65);
  background-color: alpha(@minga_text, 0.06);
}}
.minga-mb-review {{ padding: {sm}px {lg}px; }}
.minga-mb-new-task-controls {{ min-height: {row_h}px; padding: 0 {lg}px; }}
.minga-mb-action {{ min-height: {pitch}px; padding: {hairline}px {md}px; border-radius: {radius_sm}px; }}
"
    )
}

/// The agent composer capsule, unified quiet control row, model hover card, and completion popup (`docs/design/surfaces.md`, "Conversation and composer"; `AgentPromptView.swift`; `AgentPromptCompletionPopup.swift`).
pub fn agent_composer() -> String {
    let pitch = metrics::ROW_PITCH;
    let (pixel, hairline, xs, sm, md, lg) = (
        spacing::PIXEL,
        spacing::HAIRLINE,
        spacing::XS,
        spacing::SM,
        spacing::MD,
        spacing::LG,
    );
    let (radius_sm, radius_md, radius_lg, radius_xl) =
        (radius::SM, radius::MD, radius::LG, radius::XL);
    let pad5 = xs + pixel;
    let pad10 = md + hairline;
    let pad14 = lg + hairline;
    let row_pad3 = xs - pixel;
    let ctrl_h = pitch - hairline;
    let action_sz = pitch;
    let action_r = action_sz / 2;
    let comp_row_h = pitch + xs;
    let prose_size = conversation::PROSE_FONT_SIZE_PX;
    let raised_card = "mix(@minga_surface_raised, shade(@minga_surface, 1.35), 0.85)";
    format!(
        "
.minga-composer {{ padding: {xs}px 0 {sm}px 0; }}
.minga-composer-capsule {{
  background-color: @minga_surface_bar;
  border: 1px solid alpha(@minga_text, 0.11);
  border-radius: {radius_xl}px;
}}
.minga-composer-capsule.minga-composer-focused,
.minga-composer-capsule.minga-composer-insert {{ border-color: alpha(@minga_focus, 0.52); }}
.minga-composer-capsule:backdrop,
.minga-composer-capsule.minga-composer-focused:backdrop,
.minga-composer-capsule.minga-composer-insert:backdrop {{ border-color: alpha(@minga_border, 0.25); }}
.minga-composer-editor-wrap {{ margin: {pad10}px {pad14}px {xs}px {pad14}px; }}
.minga-composer-placeholder {{ font-size: {prose_size}; color: alpha(@minga_text_muted, 0.78); }}
.minga-composer-controls {{ padding: {pad5}px {lg}px; }}

button.minga-composer-attach {{
  min-width: {ctrl_h}px;
  min-height: {ctrl_h}px;
  padding: 0;
  border-radius: {radius_md}px;
  background-color: transparent;
  color: @minga_text_muted;
}}
button.minga-composer-attach:hover {{ background-color: alpha(@minga_text, 0.08); color: @minga_text; }}
button.minga-composer-attach:active {{ background-color: alpha(@minga_text, 0.14); }}
button.minga-composer-attach.minga-composer-attach-active {{
  padding: 0 {sm}px;
  border-radius: {radius_md}px;
  background-color: alpha(@minga_focus, 0.14);
  color: @minga_focus;
}}
button.minga-composer-attach.minga-composer-attach-active:hover {{
  background-color: alpha(@minga_focus, 0.22);
}}
button.minga-composer-attach:backdrop {{ color: @minga_text_muted; }}

button.minga-model-pill {{
  min-height: {ctrl_h}px;
  padding: 0 {md}px;
  border-radius: {radius_md}px;
  background-color: transparent;
  color: mix(@minga_text, @minga_text_muted, 0.45);
}}
button.minga-model-pill:hover {{ background-color: alpha(@minga_text, 0.08); }}
button.minga-model-pill:active {{ background-color: alpha(@minga_text, 0.14); }}
button.minga-model-pill:focus-visible {{
  outline: none;
  box-shadow: inset 0 0 0 {hairline}px @minga_focus;
}}
button.minga-model-pill:backdrop {{ color: @minga_text_muted; }}
.minga-model-pill-icon {{ color: @minga_text_muted; }}
.minga-model-pill-chevron {{ color: alpha(@minga_text_muted, 0.80); }}

button.minga-context-pressure {{
  min-height: {ctrl_h}px;
  padding: 0 {sm}px;
  border-radius: {radius_sm}px;
  background-color: alpha(@minga_warning, 0.10);
  border: {pixel}px solid alpha(@minga_warning, 0.45);
  color: @minga_warning;
}}
button.minga-context-pressure:hover {{
  background-color: alpha(@minga_warning, 0.20);
}}
button.minga-context-pressure:active {{
  background-color: alpha(@minga_warning, 0.28);
}}
button.minga-context-pressure:focus-visible {{
  outline: none;
  box-shadow: inset 0 0 0 {hairline}px @minga_focus;
}}
button.minga-context-pressure:backdrop {{
  background-color: alpha(@minga_warning, 0.06);
  border-color: alpha(@minga_warning, 0.28);
  color: alpha(@minga_warning, 0.82);
}}

popover.minga-model-hover-card > contents {{
  min-width: 340px;
  background-color: {raised_card};
  color: @minga_text;
  border: 1px solid alpha(@minga_border, 0.65);
  border-radius: {radius_lg}px;
  padding: {md}px;
  box-shadow: 0 {xs}px {lg}px alpha(shade(@minga_surface_bar, 0.2), 0.35);
}}
.minga-model-hover-row {{ padding: {row_pad3}px {md}px; }}
.minga-model-hover-label {{ color: @minga_text_muted; }}
.minga-model-hover-value {{ color: @minga_text; }}
.minga-model-hover-divider {{ background-color: alpha(@minga_border, 0.45); margin-top: {sm}px; }}
.minga-model-hover-footer {{ padding: {md}px {md}px {pixel}px {md}px; }}
button.minga-model-hover-action {{
  min-height: 0;
  padding: 0 {xs}px;
  border-radius: {radius_sm}px;
  background-color: transparent;
  color: @minga_text;
}}
button.minga-model-hover-action:hover {{ background-color: alpha(@minga_text, 0.08); }}
button.minga-model-hover-action:focus-visible {{
  outline: none;
  box-shadow: inset 0 0 0 {pixel}px @minga_focus;
}}

menubutton.minga-composer-overflow > button {{
  min-width: {ctrl_h}px;
  min-height: {ctrl_h}px;
  padding: 0;
  border-radius: {radius_md}px;
  background-color: transparent;
  color: @minga_text_muted;
}}
menubutton.minga-composer-overflow > button:hover {{ background-color: alpha(@minga_text, 0.08); color: @minga_text; }}
menubutton.minga-composer-overflow > button:active {{ background-color: alpha(@minga_text, 0.14); }}

.minga-composer-menu {{ min-width: 180px; }}
.minga-composer-menu-heading {{ color: @minga_text_muted; padding: {xs}px {md}px {hairline}px {md}px; }}
.minga-composer-menu separator {{ margin: {xs}px 0; }}
button.minga-composer-menu-item {{
  min-height: {pitch}px;
  padding: 0 {md}px;
  border-radius: {radius_sm}px;
  background-color: transparent;
  color: @minga_text;
}}
button.minga-composer-menu-item:hover {{ background-color: alpha(@minga_focus, 0.16); }}
button.minga-composer-menu-item:active {{ background-color: alpha(@minga_focus, 0.24); }}
.minga-composer-menu-check {{ color: @minga_focus; }}

button.minga-composer-action {{
  min-width: {action_sz}px;
  min-height: {action_sz}px;
  padding: 0;
  border-radius: {action_r}px;
}}
button.minga-composer-primary {{ background-color: @minga_focus; color: @minga_surface; }}
button.minga-composer-primary:hover {{ opacity: 0.90; }}
button.minga-composer-primary:active {{ opacity: 0.80; }}
button.minga-composer-primary:disabled {{ background-color: alpha(@minga_text, 0.06); color: @minga_text_muted; border: none; }}
button.minga-composer-primary:disabled label,
button.minga-composer-primary:disabled image {{ color: @minga_text_muted; }}
button.minga-composer-primary:not(:disabled):backdrop {{ background-color: alpha(@minga_text_muted, 0.45); color: @minga_surface; }}

button.minga-composer-stop {{ background-color: alpha(@minga_failure, 0.14); color: @minga_failure; }}
button.minga-composer-stop:hover {{ background-color: alpha(@minga_failure, 0.18); }}
button.minga-composer-stop:active {{ background-color: alpha(@minga_failure, 0.26); }}
button.minga-composer-stop:disabled {{ background-color: alpha(@minga_text, 0.05); color: @minga_text_muted; }}
button.minga-composer-stop:disabled label,
button.minga-composer-stop:disabled image {{ color: @minga_text_muted; }}
button.minga-composer-stop:not(:disabled):backdrop {{ color: alpha(@minga_failure, 0.78); }}
button.minga-composer-stop.minga-composer-stopping {{ padding: 0 {sm}px; }}

.minga-composer-note {{ color: alpha(@minga_text, 0.78); }}
.minga-composer-note:backdrop {{ color: @minga_text_muted; }}
.minga-composer-hints {{ padding: 0 {hairline}px; }}
.minga-composer-hint-key {{ color: @minga_text; }}
.minga-composer-hint-action {{ color: @minga_text_muted; }}
.minga-composer-hints .minga-composer-hint-key {{ color: @minga_text_muted; }}
.minga-composer-hints .minga-composer-hint-action {{ color: alpha(@minga_text_muted, 0.75); }}
.minga-composer-hints:backdrop .minga-composer-hint-key {{ color: alpha(@minga_text_muted, 0.75); }}
.minga-composer-drop-hint {{ color: alpha(@minga_text_muted, 0.70); }}

.minga-draft-snapshots {{
  padding: 0 {lg}px {xs}px {lg}px;
}}
.minga-draft-snapshots flowboxchild {{
  padding: 0;
  margin: 0;
  background-color: transparent;
}}
.minga-draft-snapshot-chip {{
  background-color: {raised_card};
  border: 1px solid alpha(@minga_text, 0.14);
  border-radius: {radius_sm}px;
  padding: {hairline}px {xs}px {hairline}px {sm}px;
}}
.minga-draft-snapshot-kind {{ color: @minga_text_muted; }}
.minga-draft-snapshot-name {{ color: @minga_text; }}
button.minga-draft-snapshot-remove {{
  min-width: 16px;
  min-height: 16px;
  padding: 0;
  border-radius: {radius_sm}px;
  color: @minga_text_muted;
}}
button.minga-draft-snapshot-remove:hover {{
  background-color: alpha(@minga_text, 0.10);
  color: @minga_text;
}}

.minga-completion-popup {{
  background-color: {raised_card};
  color: @minga_text;
  border: 1px solid alpha(@minga_border, 0.65);
  border-radius: {radius_lg}px;
  padding: {xs}px 0;
  box-shadow: 0 {xs}px {lg}px alpha(shade(@minga_surface_bar, 0.2), 0.35);
}}
.minga-completion-popup:backdrop {{
  background-color: @minga_surface;
  border-color: alpha(@minga_border, 0.5);
}}
.minga-completion-group {{ color: @minga_text_muted; padding: {md}px {lg}px {xs}px {lg}px; }}
.minga-completion-group.minga-completion-group-first {{ padding-top: {xs}px; }}
button.minga-completion-row {{
  min-height: {comp_row_h}px;
  padding: 0 {lg}px;
  border-radius: 0;
  background-color: transparent;
  color: @minga_text;
}}
button.minga-completion-row:hover {{ background-color: alpha(@minga_text, 0.06); }}
button.minga-completion-row.minga-completion-selected {{ background-color: alpha(@minga_focus, 0.16); }}
button.minga-completion-row.minga-completion-selected:hover {{ background-color: alpha(@minga_focus, 0.22); }}
.minga-completion-popup:backdrop button.minga-completion-row {{ color: @minga_text_muted; }}
.minga-completion-popup:backdrop button.minga-completion-row.minga-completion-selected {{ background-color: alpha(@minga_text, 0.10); }}
.minga-completion-detail {{ color: @minga_text_muted; }}
button.minga-completion-row.minga-completion-selected .minga-completion-detail {{ color: alpha(@minga_text, 0.85); }}
.minga-completion-popup:backdrop button.minga-completion-row.minga-completion-selected .minga-completion-detail {{ color: @minga_text_muted; }}
.minga-completion-tag {{ color: @minga_text_muted; }}
.minga-completion-note {{ min-height: {comp_row_h}px; padding: 0 {lg}px; color: @minga_text_muted; }}

/* Conversation drag-and-drop overlay, image preview popover, and inline message image capsules. */
.minga-agent-chat-overlay:drop(active) > .minga-agent-chat {{
  box-shadow: inset 0 0 0 2px alpha(@minga_focus, 0.35);
}}
.minga-drop-outline {{
  margin: {hairline}px;
  border: 2px solid @minga_focus;
  border-radius: {radius_lg}px;
  background-color: alpha(@minga_focus, 0.06);
}}
.minga-drop-outline.minga-drop-outline-error {{
  border-color: @minga_failure;
  background-color: alpha(@minga_failure, 0.06);
}}
@keyframes minga-drop-refusal-flash {{
  0% {{ opacity: 0.0; }}
  11% {{ opacity: 1.0; }}
  56% {{ opacity: 1.0; }}
  100% {{ opacity: 0.0; }}
}}
.minga-drop-outline.minga-drop-flash {{
  animation: minga-drop-refusal-flash 360ms ease-out forwards;
}}
.minga-drop-caption {{
  padding: {xs}px {md}px;
  border-radius: 999px;
  background-color: @minga_surface_raised;
  border: 1px solid @minga_focus;
  color: @minga_text;
}}
.minga-drop-caption.minga-drop-caption-error {{
  border-color: @minga_failure;
}}

popover.minga-image-preview-popover > contents {{
  background-color: @minga_surface_raised;
  color: @minga_text;
  border: 1px solid @minga_border;
  border-radius: {radius_lg}px;
  padding: {md}px {lg}px;
  box-shadow: none;
}}
popover.minga-image-preview-popover.minga-image-preview-focused > contents {{
  border-color: @minga_focus;
}}
.minga-image-preview-picture {{
  border-radius: {radius_sm}px;
}}
button.minga-image-preview-action {{
  min-height: 22px;
  padding: {hairline}px {sm}px;
  border-radius: {radius_sm}px;
  background-color: transparent;
  color: @minga_text;
}}
button.minga-image-preview-action:hover {{
  background-color: alpha(@minga_focus, 0.14);
}}
button.minga-image-preview-action:focus {{
  outline: 2px solid @minga_focus;
  outline-offset: -2px;
}}

button.minga-message-image-capsule {{
  min-height: 18px;
  padding: 0 {sm}px;
  border-radius: 999px;
  background-color: mix(@minga_surface, @minga_text_muted, 0.28);
  color: @minga_text;
}}
button.minga-message-image-capsule:hover {{
  background-color: mix(@minga_surface, @minga_text_muted, 0.44);
}}
button.minga-message-image-capsule.minga-message-image-capsule-missing {{
  background-color: alpha(@minga_border, 0.40);
  color: @minga_text_muted;
}}
.minga-message-image-thumb {{
  border-radius: {radius_sm}px;
}}
textview.minga-inline-message-view,
textview.minga-inline-message-view text {{
  background-color: transparent;
  color: @minga_text;
}}
"
    )
}

fn agent_approvals_questions() -> String {
    let pitch = metrics::ROW_PITCH;
    let (pixel, hairline, xs, sm, md, lg, xl) = (
        spacing::PIXEL,
        spacing::HAIRLINE,
        spacing::XS,
        spacing::SM,
        spacing::MD,
        spacing::LG,
        spacing::XL,
    );
    let (radius_sm, radius_md, radius_lg) = (radius::SM, radius::MD, radius::LG);
    let edge = pixel * 3;
    let pad3 = xs - pixel;
    let pad10 = md + hairline;
    let pad14 = lg + hairline;
    let pill_h = 26;
    let pill_r = radius_md;
    let question_pill_r = radius_md;
    let small = TypeStep::Small.px();
    let body = TypeStep::Body.px();
    let emphasis = TypeStep::Emphasis.px();
    let prose_size = conversation::PROSE_FONT_SIZE_PX;
    let question_opt_size = conversation::QUESTION_OPTION_FONT_SIZE_PX;
    let approval_edge = conversation::APPROVAL_EDGE_WIDTH_PX;
    let approval_tint = conversation::APPROVAL_FOCUSED_TINT_OPACITY;
    let approval_border = conversation::APPROVAL_BORDER_OPACITY;
    let user_fill = conversation::USER_CARD_FILL_OPACITY;
    let user_fill_light = conversation::USER_CARD_FILL_OPACITY_LIGHT;
    let user_border_light = conversation::USER_CARD_BORDER_OPACITY_LIGHT;
    format!(
        "
.minga-approval-card {{
  background-color: alpha(@minga_needs_you, {approval_tint});
  color: @minga_text;
  border: 1px solid alpha(@minga_needs_you, 0.55);
  border-left: {approval_edge} solid @minga_needs_you;
  border-radius: {radius_lg}px;
  padding: {lg}px {pad14}px;
}}
.minga-agent-chat.minga-light-theme .minga-approval-card,
.minga-subagent-peek.minga-light-theme .minga-approval-card {{
  background-color: alpha(@minga_needs_you, {approval_tint});
}}
.minga-approval-card.minga-approval-unfocused {{
  background-color: alpha(@minga_needs_you, {approval_tint});
  border: 1px solid alpha(@minga_needs_you, {approval_border});
  border-left: {approval_edge} solid @minga_needs_you;
}}
.minga-agent-chat.minga-light-theme .minga-approval-card.minga-approval-unfocused,
.minga-subagent-peek.minga-light-theme .minga-approval-card.minga-approval-unfocused {{
  background-color: alpha(@minga_needs_you, {approval_tint});
  border-color: alpha(@minga_needs_you, {approval_border});
  border-left: {approval_edge} solid @minga_needs_you;
}}
.minga-approval-card:backdrop,
.minga-approval-card.minga-approval-unfocused:backdrop {{
  background-color: alpha(@minga_surface_raised, {user_fill});
  border-color: alpha(@minga_border, 0.40);
  border-left-color: alpha(@minga_border, 0.40);
}}
.minga-agent-chat.minga-light-theme .minga-approval-card:backdrop,
.minga-agent-chat.minga-light-theme .minga-approval-card.minga-approval-unfocused:backdrop,
.minga-subagent-peek.minga-light-theme .minga-approval-card:backdrop,
.minga-subagent-peek.minga-light-theme .minga-approval-card.minga-approval-unfocused:backdrop {{
  background-color: alpha(@minga_surface_raised, {user_fill_light});
  border-color: alpha(@minga_border, {user_border_light});
  border-left-color: alpha(@minga_border, {user_border_light});
}}
.minga-approval-summary {{
  font-size: {emphasis}px;
  font-weight: 600;
  color: @minga_text;
}}
.minga-approval-card:backdrop .minga-approval-summary {{ color: @minga_text_muted; }}
.minga-approval-edit-filename {{
  font-size: {body}px;
  font-family: monospace;
  color: @minga_text_muted;
}}
.minga-approval-card:backdrop .minga-approval-edit-filename {{ color: alpha(@minga_text_muted, 0.78); }}
.minga-approval-preview {{
  background-color: @minga_surface_bar;
  border-radius: {radius_md}px;
  padding: {xs}px 0;
}}
.minga-approval-diff-line {{
  font-size: {body}px;
  line-height: 22px;
  padding: {pad3}px {pad10}px;
}}
.minga-diff-added {{
  color: @minga_done;
  background-color: alpha(@minga_done, 0.14);
}}
.minga-diff-removed {{
  color: @minga_failure;
  background-color: alpha(@minga_failure, 0.14);
}}
.minga-diff-context {{
  color: alpha(@minga_text, 0.85);
}}
.minga-approval-card:backdrop .minga-diff-context {{ color: @minga_text_muted; }}
.minga-approval-access {{
  font-size: {body}px;
  color: @minga_text;
}}
.minga-approval-card:backdrop .minga-approval-access {{ color: @minga_text_muted; }}
button.minga-approval-btn {{
  min-height: {pill_h}px;
  padding: 0 {pad10}px;
  border-radius: {pill_r}px;
  background-image: none;
  box-shadow: none;
  border: 1px solid alpha(@minga_text, 0.14);
  background-color: alpha(@minga_text, 0.06);
  color: alpha(@minga_text, 0.78);
  font-size: {body}px;
  font-weight: 500;
}}
button.minga-approval-btn:hover {{ background-color: alpha(@minga_text, 0.12); }}
button.minga-approval-btn:active {{ background-color: alpha(@minga_text, 0.18); }}
button.minga-approval-btn:disabled {{
  background-color: alpha(@minga_text, 0.04);
  border-color: alpha(@minga_border, 0.30);
  color: alpha(@minga_text, 0.55);
  opacity: 1;
}}
button.minga-approval-btn:disabled label {{ color: inherit; }}
button.minga-approval-btn.minga-approval-btn-primary {{
  background-color: alpha(@minga_done, 0.18);
  border-color: alpha(@minga_done, 0.38);
  color: @minga_done;
  font-weight: 500;
}}
button.minga-approval-btn.minga-approval-btn-primary:hover {{
  background-color: alpha(@minga_done, 0.25);
}}
button.minga-approval-btn.minga-approval-btn-primary:disabled {{
  background-color: alpha(@minga_done, 0.10);
  border-color: alpha(@minga_done, 0.22);
  color: alpha(@minga_done, 0.65);
  opacity: 1;
}}
button.minga-approval-btn.minga-approval-btn-deny {{
  background-color: alpha(@minga_failure, 0.08);
  border-color: alpha(@minga_failure, 0.24);
  color: @minga_failure;
}}
button.minga-approval-btn.minga-approval-btn-deny:hover {{
  background-color: alpha(@minga_failure, 0.16);
}}
button.minga-approval-btn.minga-approval-btn-deny:disabled {{
  background-color: alpha(@minga_failure, 0.05);
  border-color: alpha(@minga_failure, 0.18);
  color: alpha(@minga_failure, 0.60);
  opacity: 1;
}}
.minga-approval-pill-key {{
  font-size: {small}px;
  color: alpha(@minga_text, 0.56);
}}
.minga-approval-pill-key-primary {{
  font-size: {small}px;
  color: alpha(@minga_done, 0.75);
}}
.minga-approval-card:backdrop button.minga-approval-btn {{
  color: @minga_text_muted;
  background-color: alpha(@minga_text, 0.06);
  border-color: alpha(@minga_border, 0.40);
}}
.minga-approval-card:backdrop button.minga-approval-btn.minga-approval-btn-primary {{
  background-color: alpha(@minga_focus, 0.45);
  border-color: alpha(@minga_focus, 0.45);
  color: @minga_text;
}}
.minga-approval-hint-key {{
  font-size: {small}px;
  font-weight: 600;
  color: @minga_text;
}}
.minga-approval-hint-action {{
  font-size: {body}px;
  color: @minga_text_muted;
}}

.minga-question-card {{
  background-color: @minga_surface_bar;
  color: @minga_text;
  border: 1px solid alpha(@minga_needs_you, 0.45);
  border-radius: {radius_lg}px;
  padding: {lg}px;
}}
.minga-question-card.minga-question-unfocused {{
  border-color: alpha(@minga_border, 0.55);
}}
.minga-question-card:backdrop {{
  border-color: alpha(@minga_border, 0.55);
}}
.minga-question-asks {{
  font-size: {body}px;
  font-weight: 600;
  color: @minga_needs_you;
}}
.minga-question-card:backdrop .minga-question-asks {{
  color: alpha(@minga_needs_you, 0.78);
}}
.minga-question-header-meta {{
  font-size: {body}px;
  color: @minga_text_muted;
}}
.minga-question-step-counter {{
  font-size: {body}px;
  color: @minga_text_muted;
}}
button.minga-question-step {{
  min-height: {pitch}px;
  padding: 0 {sm}px;
  border-radius: {question_pill_r}px;
  background-image: none;
  box-shadow: none;
  background-color: alpha(@minga_text, 0.05);
  border: 1px solid alpha(@minga_border, 0.40);
  color: @minga_text_muted;
  font-size: {body}px;
  font-weight: 400;
}}
button.minga-question-step:hover {{ background-color: alpha(@minga_text, 0.10); }}
button.minga-question-step.minga-question-step-active {{
  background-color: alpha(@minga_focus, 0.22);
  border-color: alpha(@minga_focus, 0.55);
  color: @minga_text;
}}
.minga-question-unfocused button.minga-question-step.minga-question-step-active {{
  background-color: alpha(@minga_focus, 0.12);
  border-color: alpha(@minga_focus, 0.35);
}}
.minga-question-step-check-done {{ color: @minga_done; }}
.minga-question-step-check-pending {{ color: @minga_text_muted; }}
.minga-question-prompt {{
  font-size: {prose_size};
  font-weight: 400;
  color: @minga_text;
}}
.minga-question-card:backdrop .minga-question-prompt {{ color: alpha(@minga_text, 0.82); }}
button.minga-question-row {{
  min-height: 0;
  padding: 0;
  border-radius: {radius_sm}px;
  background-color: transparent;
  color: @minga_text;
}}
.minga-question-row-inner {{
  padding: {xs}px {sm}px;
}}
button.minga-question-row:hover {{ background-color: alpha(@minga_text, 0.05); }}
button.minga-question-row.minga-question-row-selected {{
  background-color: alpha(@minga_focus, 0.24);
}}
.minga-question-unfocused button.minga-question-row.minga-question-row-selected {{
  background-color: alpha(@minga_focus, 0.10);
}}
.minga-question-card:backdrop button.minga-question-row.minga-question-row-selected {{
  background-color: alpha(@minga_focus, 0.12);
}}
.minga-question-accent-bar {{
  min-width: {edge}px;
  border-radius: 0;
  background-color: @minga_focus;
}}
.minga-question-num {{
  font-size: {body}px;
  font-weight: 600;
  color: @minga_minga;
}}
.minga-question-row-selected .minga-question-num {{ color: @minga_focus; }}
.minga-question-unfocused .minga-question-row-selected .minga-question-num {{ color: @minga_minga; }}
.minga-question-label {{
  font-size: {question_opt_size};
  font-weight: 600;
  color: @minga_text;
}}
.minga-question-card:backdrop .minga-question-label {{ color: alpha(@minga_text, 0.82); }}
.minga-question-desc {{
  font-size: {body}px;
  color: @minga_text_muted;
}}
.minga-question-recommended {{
  font-size: {small}px;
  font-weight: 500;
  color: @minga_done;
}}
.minga-question-answer-box {{
  background-color: transparent;
  border: 1px solid transparent;
  border-radius: {radius_md}px;
  padding: {xs}px {sm}px;
}}
.minga-question-answer-box.minga-question-editing {{
  background-color: @minga_surface;
  border-color: @minga_focus;
}}
minga-question-answer {{
  color: @minga_text;
  font-size: {emphasis}px;
}}
.minga-question-card:backdrop minga-question-answer {{
  color: @minga_text_muted;
}}
.minga-question-footer {{
  border-top: 1px solid alpha(@minga_text, 0.08);
  padding-top: {sm}px;
  margin-top: {xs}px;
}}
button.minga-question-hint {{
  min-height: 0;
  padding: {hairline}px 0;
  border-radius: {radius_sm}px;
  background-color: transparent;
}}
button.minga-question-hint:hover {{ background-color: alpha(@minga_text, 0.08); }}
.minga-question-hint-key {{
  font-size: {small}px;
  font-weight: 500;
  color: alpha(@minga_text, 0.78);
}}
.minga-question-hint-label {{
  font-size: {small}px;
  color: @minga_text_muted;
}}
button.minga-question-submit {{
  min-height: 0;
  padding: {pixel}px {md}px;
  border-radius: {question_pill_r}px;
  background-image: none;
  box-shadow: none;
  background-color: alpha(@minga_focus, 0.18);
  border: 1px solid alpha(@minga_focus, 0.45);
  color: @minga_focus;
  font-size: {small}px;
  font-weight: 600;
}}
button.minga-question-submit:hover {{
  background-color: alpha(@minga_focus, 0.26);
}}
.minga-question-card:backdrop button.minga-question-submit {{
  color: @minga_text_muted;
  background-color: alpha(@minga_text, 0.08);
  border-color: alpha(@minga_border, 0.50);
}}
.minga-question-fade-top {{
  background: linear-gradient(to bottom, @minga_surface_bar, transparent);
  min-height: {xl}px;
}}
.minga-question-fade-bottom {{
  background: linear-gradient(to top, @minga_surface_bar, transparent);
  min-height: {xl}px;
}}
"
    )
}

fn agent_conversation() -> String {
    let pitch = metrics::ROW_PITCH;
    let (pixel, hairline, xs, sm, md, lg, xl) = (
        spacing::PIXEL,
        spacing::HAIRLINE,
        spacing::XS,
        spacing::SM,
        spacing::MD,
        spacing::LG,
        spacing::XL,
    );
    let (radius_sm, radius_md, radius_lg) = (radius::SM, radius::MD, radius::LG);
    let (rail_rule_w, rail_hdr_v, rail_body_top, rail_body_bot, rail_row_min, sticky_v, sticky_h) = (
        conversation::RAIL_RULE_WIDTH_PX,
        conversation::RAIL_HEADER_PADDING_V_PX,
        conversation::RAIL_BODY_PADDING_TOP_PX,
        conversation::RAIL_BODY_PADDING_BOTTOM_PX,
        conversation::RAIL_ROW_MIN_HEIGHT_PX,
        conversation::STICKY_BAR_PADDING_V_PX,
        conversation::STICKY_BAR_PADDING_H_PX,
    );
    let turn_h_pad = xl;
    let turn_top_pad = lg;
    let turn_bot_pad = lg;
    let off5 = xs + pixel;
    let pad10 = md + hairline;
    let pad11 = lg - pixel;
    let tool_h = pitch + hairline;
    let pill_h = pitch + xs;
    let detail_ml = xl + sm;
    let caption = TypeStep::Caption.px();
    let small = TypeStep::Small.px();
    let body = TypeStep::Body.px();
    let emphasis = TypeStep::Emphasis.px();
    let prose_size = conversation::PROSE_FONT_SIZE_PX;
    let prose_lh = conversation::PROSE_LINE_HEIGHT_PX;
    let prose_op = conversation::PROSE_OPACITY;
    let marker_op = conversation::LIST_MARKER_OPACITY;
    let user_fill = conversation::USER_CARD_FILL_OPACITY;
    let user_fill_light = conversation::USER_CARD_FILL_OPACITY_LIGHT;
    let user_border = conversation::USER_CARD_BORDER_OPACITY;
    let user_border_light = conversation::USER_CARD_BORDER_OPACITY_LIGHT;
    let card_radius = conversation::CARD_RADIUS_PX;
    let divider_rule_op = conversation::DIVIDER_RULE_OPACITY;
    let hover_pill_op = conversation::HOVER_META_PILL_OPACITY;
    let hover_border_op = conversation::HOVER_META_BORDER_OPACITY;
    let focus_bar_w = conversation::FOCUS_BAR_WIDTH_PX;
    let focus_wash_op = conversation::FOCUS_WASH_OPACITY;
    let focus_rail_wash_op = conversation::FOCUS_RAIL_WASH_OPACITY;
    let focus_border_op = conversation::FOCUS_BORDER_OPACITY;
    let raised_card = "mix(@minga_surface_raised, shade(@minga_surface, 1.35), 0.85)";
    format!(
        "
.minga-agent-chat {{ background-color: @minga_surface; color: @minga_text; }}
.minga-agent-split-pane {{ border-left: 1px solid alpha(@minga_border, 0.45); }}

.minga-agent-pane-label {{
  min-height: {pitch}px;
  padding: 0 {xl}px;
  background-color: @minga_surface;
}}
.minga-agent-pane-label.minga-agent-pane-label-focused {{
  background-color: @minga_surface;
  background-image: linear-gradient(alpha(@minga_focus, 0.13), alpha(@minga_focus, 0.13));
}}
.minga-agent-pane-label.minga-agent-pane-label-unfocused {{
  background-color: @minga_surface_bar;
  background-image: none;
}}
.minga-agent-pane-label:backdrop {{
  background-color: @minga_surface_bar;
  background-image: none;
  color: @minga_text_muted;
}}
.minga-agent-pane-minga {{ font-size: {emphasis}px; font-weight: 400; color: @minga_text_muted; }}
.minga-agent-pane-label-focused .minga-agent-pane-minga {{ font-weight: 600; color: @minga_text; }}
.minga-agent-pane-label:backdrop .minga-agent-pane-minga {{ font-weight: 400; color: @minga_text_muted; }}
.minga-agent-pane-title {{ font-size: {emphasis}px; color: @minga_text_muted; }}

.minga-agent-lifecycle {{
  margin: {md}px 0 0 0;
  padding: {lg}px;
  border-radius: {radius_lg}px;
  background-color: {raised_card};
  border: 1px solid alpha(@minga_border, 0.55);
}}
.minga-agent-lifecycle-headline {{ font-size: {emphasis}px; font-weight: 600; color: @minga_text; }}
.minga-agent-lifecycle-reason {{ font-size: {body}px; color: @minga_text_muted; }}
.minga-agent-lifecycle-note {{ font-size: {small}px; color: @minga_text_muted; }}
.minga-agent-chat button.minga-agent-remedy-btn {{
  min-height: {pill_h}px;
  padding: 0 {pad11}px;
  border-radius: {radius_md}px;
  background-image: none;
  box-shadow: none;
  border: 1px solid alpha(@minga_focus, 0.45);
  background-color: alpha(@minga_focus, 0.22);
  color: @minga_focus;
  font-size: {body}px;
  font-weight: 600;
}}
.minga-agent-chat button.minga-agent-remedy-btn:hover {{ background-color: alpha(@minga_focus, 0.32); }}
.minga-agent-chat button.minga-agent-remedy-btn:disabled {{ background-color: alpha(@minga_text, 0.08); border-color: alpha(@minga_border, 0.30); color: @minga_text_muted; }}
.minga-agent-chat button.minga-agent-remedy-btn:backdrop {{ background-color: alpha(@minga_text, 0.08); border-color: alpha(@minga_border, 0.30); color: @minga_text_muted; }}
.minga-agent-remedy-hint {{ font-size: {small}px; font-family: monospace; color: @minga_text_muted; }}
.minga-agent-chat .minga-disconnected .minga-agent-lifecycle-reason,
.minga-agent-chat .minga-disconnected .minga-agent-remedy-hint {{ color: @minga_text; }}
.minga-agent-chat .minga-disconnected button.minga-agent-remedy-btn:not(:disabled) {{
  background-color: alpha(@minga_focus, 0.08);
  color: @minga_text;
}}
.minga-agent-chat .minga-disconnected button.minga-agent-remedy-btn:not(:disabled):hover {{
  background-color: alpha(@minga_focus, 0.14);
}}
.minga-agent-chat button.minga-agent-error-recovery-btn {{
  min-height: {pill_h}px;
  padding: 0 {md}px;
  border-radius: {radius_md}px;
  background-image: none;
  box-shadow: none;
  border: 1px solid alpha(@minga_failure, 0.35);
  background-color: alpha(@minga_failure, 0.12);
  color: @minga_failure;
  font-size: {small}px;
  font-weight: 500;
}}
.minga-agent-chat button.minga-agent-error-recovery-btn:hover {{
  background-color: alpha(@minga_failure, 0.20);
}}
.minga-agent-chat button.minga-agent-error-recovery-btn:focus-visible {{
  border-color: @minga_focus;
  background-color: alpha(@minga_failure, 0.22);
  color: @minga_text;
}}
.minga-agent-chat button.minga-agent-error-recovery-btn:disabled {{
  background-color: alpha(@minga_text, 0.06);
  border-color: alpha(@minga_border, 0.25);
  color: @minga_text_muted;
}}

.minga-agent-transcript-list {{ padding: {lg}px 0 {xl}px 0; }}
.minga-agent-turn-you {{
  padding: {turn_top_pad}px {turn_h_pad}px {turn_bot_pad}px {turn_h_pad}px;
  border-radius: {card_radius}px;
  background-color: alpha(@minga_surface_raised, {user_fill});
  border: 1px solid alpha(@minga_border, {user_border});
}}
.minga-agent-chat.minga-light-theme .minga-agent-turn-you,
.minga-subagent-peek.minga-light-theme .minga-agent-turn-you {{
  background-color: alpha(@minga_surface_raised, {user_fill_light});
  border-color: alpha(@minga_border, {user_border_light});
}}
.minga-agent-turn-you:backdrop {{
  border-color: alpha(@minga_border, 0.32);
}}
.minga-agent-chat.minga-light-theme .minga-agent-turn-you:backdrop,
.minga-subagent-peek.minga-light-theme .minga-agent-turn-you:backdrop {{
  border-color: alpha(@minga_border, 0.32);
}}
.minga-agent-turn-minga {{
  padding: 0;
  background-color: transparent;
  border: none;
}}
.minga-agent-user-text {{ font-size: {prose_size}; line-height: {prose_lh}; color: @minga_text; }}
.minga-agent-prose {{ font-size: {prose_size}; line-height: {prose_lh}; color: alpha(@minga_text, {prose_op}); }}
.minga-agent-prose-line {{ font-size: {prose_size}; line-height: {prose_lh}; color: @minga_text; }}
.minga-agent-list-marker {{ font-size: {prose_size}; line-height: {prose_lh}; color: alpha(@minga_text, {marker_op}); }}
.minga-agent-chat:backdrop .minga-agent-prose-line,
.minga-subagent-peek:backdrop .minga-agent-prose-line {{ color: alpha(@minga_text, 0.82); }}
.minga-agent-sent-now {{
  margin: {xs}px 0;
  padding: {sm}px {md}px;
  border-radius: {radius_md}px;
  background-color: alpha(@minga_surface_raised, {user_fill});
  border: 1px solid alpha(@minga_border, {user_border});
}}
.minga-agent-chat.minga-light-theme .minga-agent-sent-now,
.minga-subagent-peek.minga-light-theme .minga-agent-sent-now {{
  background-color: alpha(@minga_surface_raised, {user_fill_light});
  border-color: alpha(@minga_border, {user_border_light});
}}
.minga-agent-sent-now-you {{ font-size: {small}px; font-weight: 600; color: alpha(@minga_text, 0.78); }}
.minga-agent-sent-now-badge {{ font-size: {small}px; color: @minga_warning; }}
.minga-agent-chat button.minga-agent-earlier-btn {{
  min-height: {pitch}px;
  padding: {xs}px {md}px;
  border-radius: {radius_md}px;
  background-image: none;
  box-shadow: none;
  background-color: {raised_card};
  border: 1px solid alpha(@minga_border, 0.50);
  color: @minga_text_muted;
  font-size: {small}px;
  font-weight: 500;
}}
.minga-agent-chat button.minga-agent-earlier-btn:disabled {{ opacity: 0.5; }}

.minga-agent-md-blockquote {{ padding-left: {md}px; border-left: {hairline}px solid alpha(@minga_border, 0.35); }}
.minga-agent-md-rule {{ min-height: 1px; background-color: alpha(@minga_border, 0.35); margin: {xs}px 0; }}
.minga-agent-md-table-scroll {{
  border-radius: {radius_lg}px;
  border: 1px solid alpha(@minga_text, 0.12);
  background-color: @minga_surface_bar;
}}
.minga-agent-md-table {{
  background-color: transparent;
}}
.minga-agent-md-table-cell {{
  padding: {sm}px {lg}px;
  border-right: 1px solid alpha(@minga_text, 0.08);
  border-bottom: 1px solid alpha(@minga_text, 0.08);
}}
.minga-agent-md-table-header-cell {{
  background-color: alpha(@minga_text, 0.05);
  border-bottom: 1px solid alpha(@minga_text, 0.16);
  font-weight: 600;
}}
.minga-agent-md-table-cell-alt {{
  background-color: alpha(@minga_text, 0.025);
}}
.minga-agent-md-table-cell-last {{
  border-right: none;
}}
.minga-agent-md-table-row-last {{
  border-bottom: none;
}}
.minga-agent-code-card {{
  padding: {pad10}px {lg}px;
  border-radius: {radius_lg}px;
  background-color: @minga_surface_bar;
  border: 1px solid alpha(@minga_text, 0.09);
}}
.minga-agent-code-header {{ font-size: {caption}px; font-family: monospace; color: @minga_text_muted; }}
.minga-agent-code-meta {{ font-size: {caption}px; font-family: monospace; color: alpha(@minga_text_muted, 0.72); }}
.minga-agent-code-body {{ line-height: 1.2; }}
.minga-agent-chat button.minga-agent-code-action-btn {{
  min-height: 0;
  min-width: 0;
  margin: 0;
  padding: 0 {xs}px;
  border-radius: {radius_sm}px;
  background-image: none;
  box-shadow: none;
  background-color: alpha(@minga_text, 0.03);
  border: 1px solid alpha(@minga_text, 0.14);
  color: alpha(@minga_text, 0.72);
  font-size: {caption}px;
  font-family: monospace;
  line-height: 1.1;
}}
.minga-agent-chat button.minga-agent-code-action-btn:hover {{
  background-color: alpha(@minga_text, 0.08);
  color: @minga_text;
}}
.minga-agent-chat button.minga-agent-code-action-btn:disabled {{
  background-color: transparent;
  border-color: alpha(@minga_text, 0.08);
  color: alpha(@minga_text, 0.32);
}}
.minga-agent-chat button.minga-agent-code-action-btn.minga-agent-code-action-confirmed {{
  color: @minga_done;
  border-color: alpha(@minga_done, 0.38);
  background-color: alpha(@minga_done, 0.08);
}}

.minga-agent-chat button.minga-agent-thinking-btn {{
  min-height: {pitch}px;
  padding: 0;
  border-radius: {radius_sm}px;
  background-image: none;
  border: none;
  box-shadow: none;
  background-color: transparent;
  color: @minga_text_muted;
  font-size: {emphasis}px;
  font-weight: 500;
}}
.minga-agent-chat button.minga-agent-thinking-btn.minga-agent-thinking-live {{ color: @minga_minga; }}
.minga-agent-chat button.minga-agent-thinking-btn:hover {{ background-color: alpha(@minga_text, 0.06); }}
.minga-agent-chat button.minga-agent-thinking-btn:disabled {{ background-color: transparent; background-image: none; border: none; box-shadow: none; color: @minga_text_muted; opacity: 1; }}
.minga-agent-thinking-body {{
  margin-left: {off5}px;
  padding-left: {xl}px;
  border-left: {hairline}px solid alpha(@minga_border, 0.40);
  font-size: {emphasis}px;
  line-height: 20px;
  color: @minga_text_muted;
}}

.minga-agent-chat button.minga-agent-tool-row-btn {{
  min-height: {tool_h}px;
  padding: 0;
  border-radius: {radius_sm}px;
  background-image: none;
  border: none;
  box-shadow: none;
  background-color: transparent;
  color: @minga_text;
}}
.minga-agent-chat button.minga-agent-tool-row-btn:hover {{ background-color: alpha(@minga_text, 0.06); }}
.minga-agent-chat button.minga-agent-tool-row-btn:disabled {{ background-color: transparent; background-image: none; border: none; box-shadow: none; color: @minga_text; opacity: 1; }}
.minga-agent-tool-sentence {{ font-size: {emphasis}px; color: @minga_text; }}
.minga-agent-tool-sentence.minga-agent-tool-failed {{ color: @minga_failure; }}
.minga-agent-tool-duration {{ font-size: {body}px; font-family: monospace; font-feature-settings: \"tnum\" 1; color: @minga_text_muted; }}
.minga-agent-tool-elapsed {{ font-feature-settings: \"tnum\" 1; }}
.minga-agent-diff-added {{
  font-size: {body}px;
  font-family: monospace;
  font-feature-settings: \"tnum\" 1;
  color: @minga_done;
}}
.minga-agent-diff-added-pill {{
  padding: 1px {xs}px;
  border-radius: {radius_sm}px;
  background-color: alpha(@minga_done, 0.14);
}}
.minga-agent-diff-removed {{
  font-size: {body}px;
  font-family: monospace;
  font-feature-settings: \"tnum\" 1;
  color: @minga_failure;
}}
.minga-agent-rail .minga-agent-diff-added,
.minga-agent-rail .minga-agent-diff-removed {{ font-size: {small}px; }}
.minga-agent-chat .minga-agent-diff-counts:backdrop .minga-agent-diff-added {{ color: alpha(@minga_done, 0.78); }}
.minga-agent-chat .minga-agent-diff-counts:backdrop .minga-agent-diff-removed {{ color: alpha(@minga_failure, 0.78); }}
.minga-agent-chat button.minga-agent-tool-chevron-btn,
.minga-agent-chat button.minga-agent-tool-icon-btn {{
  min-height: {tool_h}px;
  min-width: {pitch}px;
  padding: 0 {xs}px;
  border-radius: {radius_sm}px;
  background-image: none;
  border: none;
  box-shadow: none;
  background-color: transparent;
  color: @minga_text_muted;
}}
.minga-agent-chat button.minga-agent-tool-chevron-btn:hover,
.minga-agent-chat button.minga-agent-tool-icon-btn:hover {{ background-color: alpha(@minga_text, 0.08); color: @minga_text; }}
.minga-agent-chat button.minga-agent-tool-chevron-btn:disabled,
.minga-agent-chat button.minga-agent-tool-icon-btn:disabled {{ background-color: transparent; background-image: none; border: none; box-shadow: none; opacity: 0.45; }}
.minga-agent-chat button.minga-agent-source-link {{
  min-height: {tool_h}px;
  padding: 0 {xs}px;
  border-radius: {radius_sm}px;
  background-image: none;
  border: none;
  box-shadow: none;
  background-color: transparent;
  color: @minga_focus;
  font-size: {emphasis}px;
  text-decoration: underline;
}}
.minga-agent-chat button.minga-agent-source-link:hover {{ background-color: alpha(@minga_focus, 0.12); }}
.minga-agent-chat button.minga-agent-source-link:disabled {{ background-color: transparent; background-image: none; border: none; box-shadow: none; color: @minga_focus; opacity: 0.65; }}
.minga-agent-chat button.minga-agent-source-link:backdrop {{ color: @minga_text_muted; }}
.minga-agent-chat button.minga-agent-recovery-btn {{
  min-height: {pitch}px;
  padding: 0 {xs}px;
  border-radius: {radius_sm}px;
  background-image: none;
  border: none;
  box-shadow: none;
  background-color: transparent;
  color: @minga_focus;
  font-size: {small}px;
  font-weight: 500;
}}
.minga-agent-chat button.minga-agent-recovery-btn:hover {{ background-color: alpha(@minga_focus, 0.12); }}
.minga-agent-chat button.minga-agent-recovery-btn:disabled {{ background-color: transparent; background-image: none; border: none; box-shadow: none; color: @minga_text_muted; opacity: 0.65; }}
.minga-agent-tool-detail {{
  margin-left: {detail_ml}px;
  padding: {md}px {pad10}px;
  border-radius: {radius_md}px;
  background-color: @minga_surface_bar;
}}
.minga-agent-tool-detail.minga-agent-tool-detail-failed {{
  background-color: alpha(@minga_failure, 0.07);
  border: 1px solid alpha(@minga_failure, 0.25);
}}
.minga-agent-tool-verb {{ font-weight: 500; }}
.minga-agent-tool-target {{ color: @minga_text_muted; }}
.minga-agent-tool-preview {{ font-size: {body}px; line-height: 18px; font-family: monospace; color: @minga_text_muted; }}
.minga-agent-tool-preview-add {{ font-size: {body}px; line-height: 18px; font-family: monospace; color: @minga_done; }}
.minga-agent-tool-preview-del {{ font-size: {body}px; line-height: 18px; font-family: monospace; color: @minga_failure; }}
.minga-agent-tool-result {{ font-size: {body}px; line-height: 18px; font-family: monospace; color: @minga_text_muted; }}

.minga-agent-rail {{
  background-color: transparent;
}}
.minga-agent-rail-header {{
  padding: {rail_hdr_v}px 0;
}}
button.minga-agent-rail-toggle-btn {{
  min-height: 0;
  padding: 0;
  border-radius: {radius_sm}px;
  background-image: none;
  border: none;
  box-shadow: none;
  background-color: transparent;
  color: @minga_text;
}}
button.minga-agent-rail-toggle-btn:hover {{ background-color: alpha(@minga_text, 0.05); }}
button.minga-agent-rail-toggle-btn:disabled {{ background-color: transparent; background-image: none; border: none; box-shadow: none; opacity: 1; }}
.minga-agent-rail-title-idle {{ color: alpha(@minga_text, 0.80); }}
.minga-agent-rail-title-done-folded {{ color: alpha(@minga_text, 0.50); font-size: {small}px; font-weight: 400; }}
.minga-agent-rail-body {{
  margin-left: {off5}px;
  padding: {rail_body_top}px 0 {rail_body_bot}px {xl}px;
  border-left: {rail_rule_w} solid alpha(@minga_text, 0.14);
}}
.minga-agent-rail-body.minga-agent-rail-body-working {{
  border-left-color: alpha(@minga_minga, 0.35);
}}
.minga-agent-rail-body.minga-agent-rail-body-failed {{
  border-left-color: alpha(@minga_failure, 0.32);
}}
.minga-agent-chat .minga-agent-rail button.minga-agent-tool-row-btn,
.minga-agent-chat .minga-agent-rail button.minga-agent-tool-chevron-btn,
.minga-agent-chat .minga-agent-rail button.minga-agent-tool-icon-btn,
.minga-agent-chat .minga-agent-rail button.minga-agent-source-link {{ min-height: {rail_row_min}px; }}
.minga-agent-rail .minga-agent-tool-sentence,
.minga-agent-chat .minga-agent-rail button.minga-agent-source-link {{ font-size: {body}px; }}
.minga-agent-rail .minga-agent-tool-target,
.minga-agent-rail .minga-agent-tool-duration {{ font-size: {small}px; }}
.minga-agent-rail .minga-agent-thinking-body {{
  font-size: {body}px;
  line-height: 18px;
}}
.minga-agent-rail-done-mark {{ color: alpha(@minga_done, 0.65); }}
.minga-agent-rail-thought-inline {{
  color: @minga_text_muted;
  font-style: italic;
}}
.minga-agent-rail-row-working {{
  background-color: alpha(@minga_focus, 0.07);
  border-radius: {radius_sm}px;
  padding: 2px {xs}px;
}}
.minga-agent-step-working {{ color: @minga_focus; }}
.minga-agent-step-failed {{ color: @minga_failure; }}
.minga-agent-step-idle {{ color: alpha(@minga_text, 0.82); }}
.minga-agent-rail .minga-agent-step-idle {{ color: @minga_text; }}
.minga-agent-tool-target.minga-agent-command-pill,
.minga-agent-command-pill,
.minga-agent-rail .minga-agent-command-pill,
.minga-agent-rail .minga-agent-tool-target.minga-agent-command-pill {{
  font-family: monospace;
  color: @minga_done;
  background-color: @minga_surface_bar;
  border: 1px solid alpha(@minga_text, 0.08);
  border-radius: {radius_sm}px;
  padding: {pixel}px {off5}px;
}}

.minga-agent-milestone-row {{ padding: {xs}px 0; }}
.minga-agent-milestone-rule {{
  min-height: 1px;
  background-color: alpha(@minga_text, {divider_rule_op});
}}
.minga-agent-time-divider {{ padding: {sm}px 0; }}
.minga-agent-time-divider-label {{
  font-size: {caption}px;
  color: @minga_text_muted;
}}
.minga-agent-time-divider:backdrop .minga-agent-time-divider-label {{
  color: alpha(@minga_text_muted, 0.78);
}}

.minga-agent-sticky-wrap {{ background-color: @minga_surface; }}
.minga-agent-sticky-border {{
  min-height: 1px;
  background-color: alpha(@minga_border, 0.45);
}}
button.minga-agent-sticky-bar {{
  min-height: 0;
  margin: {sm}px 0;
  padding: {sticky_v}px {sticky_h}px;
  border-radius: {radius_lg}px;
  background-image: none;
  box-shadow: none;
  background-color: alpha(@minga_surface_raised, 0.95);
  border: 1px solid alpha(@minga_border, {user_border});
  color: @minga_text;
}}
button.minga-agent-sticky-bar:hover {{
  background-color: @minga_surface_raised;
  border-color: @minga_border;
}}
.minga-agent-sticky-preview {{ color: alpha(@minga_text, 0.78); }}
.minga-agent-sticky-jump {{
  color: @minga_text_muted;
  font-size: {small}px;
  font-weight: 500;
}}

.minga-agent-approval-fallback {{
  margin-top: {xs}px;
  padding: {md}px {lg}px;
  border-radius: {radius_lg}px;
  border: 1px solid @minga_needs_you;
  background-color: alpha(@minga_needs_you, 0.10);
}}
.minga-agent-chat button.minga-agent-approval-primary {{
  min-height: {pill_h}px;
  padding: 0 {pad11}px;
  border-radius: {radius_md}px;
  background-image: none;
  border: none;
  box-shadow: none;
  background-color: @minga_focus;
  color: @minga_surface_bar;
  font-size: {body}px;
  font-weight: 600;
}}
.minga-agent-chat button.minga-agent-approval-primary:disabled {{ background-image: none; box-shadow: none; background-color: alpha(@minga_focus, 0.35); color: @minga_text; opacity: 1; }}
.minga-agent-chat button.minga-agent-approval-action {{
  min-height: {pill_h}px;
  padding: 0 {pad11}px;
  border-radius: {radius_md}px;
  background-image: none;
  border: 1px solid alpha(@minga_border, 0.55);
  box-shadow: none;
  background-color: {raised_card};
  color: @minga_text;
  font-size: {body}px;
}}
.minga-agent-chat button.minga-agent-approval-action:disabled {{ background-image: none; box-shadow: none; background-color: alpha({raised_card}, 0.65); color: alpha(@minga_text, 0.65); opacity: 1; }}

.minga-agent-system {{
  padding: 0 {xs}px;
  font-size: {small}px;
  color: @minga_text_muted;
}}
.minga-agent-system-error {{
  padding: {md}px {lg}px;
  border-radius: {radius_md}px;
  background-color: alpha(@minga_failure, 0.075);
  border: 1px solid alpha(@minga_failure, 0.28);
  font-size: {small}px;
  color: @minga_failure;
}}
.minga-agent-hover-meta {{
  margin-right: {xs}px;
  margin-bottom: {xs}px;
  padding: {hairline}px {sm}px;
  border-radius: 999px;
  background-color: alpha(@minga_surface, {hover_pill_op});
  border: 1px solid alpha(@minga_border, {hover_border_op});
  font-size: {caption}px;
  color: @minga_text_muted;
}}
.minga-agent-hover-meta:backdrop {{
  color: alpha(@minga_text_muted, 0.78);
  border-color: alpha(@minga_border, 0.24);
}}
.minga-agent-reply-footer {{
  margin-top: {xs}px;
  padding: {xs}px {md}px;
  border-radius: {radius_md}px;
  background-color: alpha(@minga_surface_bar, 0.55);
  border: 1px solid alpha(@minga_border, 0.35);
  font-size: {small}px;
  color: @minga_text_muted;
}}
.minga-agent-reply-footer-waiting {{
  color: @minga_needs_you;
}}
.minga-agent-reply-footer:backdrop {{
  border-color: alpha(@minga_border, 0.24);
  color: alpha(@minga_text_muted, 0.78);
}}
.minga-agent-reply-footer-duration {{
  font-size: {small}px;
  font-family: monospace;
  font-feature-settings: \"tnum\" 1;
  color: @minga_text_muted;
}}
.minga-agent-reply-footer-sep {{
  color: alpha(@minga_text_muted, 0.72);
}}
.minga-agent-chat button.minga-agent-reply-review-btn {{
  min-height: 0;
  min-width: 0;
  padding: 0;
  border-radius: {radius_sm}px;
  background-image: none;
  border: none;
  box-shadow: none;
  background-color: transparent;
  color: @minga_text_muted;
  font-size: {small}px;
}}
.minga-agent-chat button.minga-agent-reply-review-btn:hover {{
  color: @minga_text;
}}
.minga-agent-chat button.minga-agent-reply-review-btn:disabled {{
  opacity: 0.55;
}}
.minga-agent-reply-review-key {{
  font-size: {small}px;
  font-family: monospace;
  color: @minga_minga;
}}
.minga-agent-reply-review-btn:backdrop .minga-agent-reply-review-key {{
  color: alpha(@minga_minga, 0.78);
}}
.minga-agent-turn-you.minga-agent-item-focused {{
  background-color: alpha(@minga_focus, {focus_wash_op});
  border-color: alpha(@minga_focus, {focus_border_op});
}}
.minga-agent-chat.minga-light-theme .minga-agent-turn-you.minga-agent-item-focused,
.minga-subagent-peek.minga-light-theme .minga-agent-turn-you.minga-agent-item-focused {{
  background-color: alpha(@minga_focus, {focus_wash_op});
  border-color: alpha(@minga_focus, {focus_border_op});
}}
.minga-agent-rail.minga-agent-item-focused {{
  padding: {sm}px {pad10}px;
  border-left: {focus_bar_w} solid @minga_focus;
  background-color: alpha(@minga_focus, {focus_rail_wash_op});
  border-radius: {radius_md}px;
}}
.minga-agent-reply-focused {{
  padding: {md}px {lg}px;
  border-left: {focus_bar_w} solid @minga_focus;
  background-color: alpha(@minga_focus, {focus_wash_op});
  border-radius: {radius_md}px;
}}
.minga-agent-code-card.minga-agent-item-focused {{
  border-color: alpha(@minga_focus, {focus_border_op});
  border-left: {focus_bar_w} solid @minga_focus;
  background-color: alpha(@minga_focus, {focus_wash_op});
}}
.minga-agent-focus-meta {{
  margin-top: {sm}px;
  padding-top: {sm}px;
  border-top: 1px solid alpha(@minga_focus, 0.16);
  font-size: {caption}px;
  font-family: monospace;
  color: @minga_text_muted;
}}
.minga-agent-focus-meta-actions flowboxchild {{
  min-height: 0;
  min-width: 0;
  padding: 0;
  margin: 0;
  border: none;
  background-color: transparent;
}}
.minga-agent-focus-meta-sep {{
  font-size: {caption}px;
  font-family: monospace;
  color: alpha(@minga_focus, 0.55);
}}
.minga-agent-focus-meta-text {{
  font-size: {caption}px;
  font-family: monospace;
  color: @minga_text_muted;
}}
.minga-agent-chat button.minga-agent-focus-meta-btn {{
  min-height: 0;
  min-width: 0;
  margin: 0;
  padding: 0 {hairline}px;
  border-radius: {radius_sm}px;
  background-image: none;
  background-color: transparent;
  border: none;
  box-shadow: none;
  font-size: {caption}px;
  font-family: monospace;
  line-height: 1.1;
  color: @minga_focus;
}}
.minga-agent-chat button.minga-agent-focus-meta-btn:hover {{
  background-color: alpha(@minga_focus, 0.10);
}}
.minga-agent-chat button.minga-agent-focus-meta-btn:disabled {{
  color: alpha(@minga_focus, 0.42);
}}
.minga-agent-rail-focus-hint {{
  font-size: {caption}px;
  font-family: monospace;
  color: @minga_text_muted;
}}

.minga-agent-chat button.minga-agent-follow-pill {{
  min-height: {pitch}px;
  margin-bottom: {md}px;
  padding: {sm}px {lg}px;
  border-radius: {radius_md}px;
  background-image: none;
  box-shadow: none;
  background-color: alpha({raised_card}, 0.96);
  border: 1px solid alpha(@minga_border, 0.55);
  color: @minga_text;
  font-size: {small}px;
  font-weight: 500;
  opacity: 0;
  transition: opacity 200ms ease-out;
}}
.minga-agent-chat button.minga-agent-follow-pill.minga-agent-follow-visible {{ opacity: 1; }}
.minga-agent-chat button.minga-agent-follow-pill.minga-agent-follow-instant {{ transition: none; }}
.minga-agent-chat button.minga-agent-follow-pill:hover {{ background-color: {raised_card}; border-color: @minga_focus; }}
.minga-agent-chat button.minga-agent-follow-pill:backdrop {{ color: @minga_text_muted; border-color: alpha(@minga_border, 0.30); }}
"
    )
}

fn agent_wave4c() -> String {
    let pitch = metrics::ROW_PITCH;
    let (hairline, xs, sm, md, lg, xl) = (
        spacing::HAIRLINE,
        spacing::XS,
        spacing::SM,
        spacing::MD,
        spacing::LG,
        spacing::XL,
    );
    let (radius_sm, radius_md, radius_lg, radius_xl) =
        (radius::SM, radius::MD, radius::LG, radius::XL);
    let body = TypeStep::Body.px();
    let card_radius = md + hairline;
    let pad11 = lg - spacing::PIXEL;
    let pad14 = lg + hairline;
    let pill_h = pitch + xs;
    let pill_r = pill_h / 2;
    let circle_r = pitch / 2;
    let raised_card = "mix(@minga_surface_raised, shade(@minga_surface, 1.35), 0.85)";
    format!(
        "
.minga-agent-transcript-embedded {{ padding: {xs}px {xl}px {md}px {xl}px; }}
button.minga-agent-started-btn {{
  min-height: 22px;
  padding: 0 {xs}px;
  border-radius: {radius_sm}px;
  background-image: none;
  border: none;
  box-shadow: none;
  background-color: transparent;
  color: @minga_text;
}}
button.minga-agent-started-btn:hover {{ background-color: alpha(@minga_focus, 0.10); }}

.minga-agent-queue-capsule-inner {{ padding: {sm}px {pad14}px; }}
.minga-agent-queue-card-inner {{ padding: {md}px {pad14}px; }}
.minga-agent-queue-removed-inner {{ padding: {sm}px {pad14}px; }}
.minga-agent-queue-empty-inner {{ padding: {lg}px {pad14}px; }}

button.minga-agent-queue-strip-btn {{
  min-height: {pitch}px;
  padding: 0;
  border-radius: {radius_sm}px;
  background-image: none;
  border: none;
  box-shadow: none;
  background-color: transparent;
  color: @minga_text;
}}
button.minga-agent-queue-strip-btn:hover {{ background-color: transparent; }}
.minga-agent-queue-preview {{ color: @minga_text; }}
.minga-agent-queue-preview-secondary {{ color: alpha(@minga_text, 0.78); }}
.minga-agent-queue:backdrop .minga-agent-queue-preview,
.minga-agent-queue:backdrop .minga-agent-queue-preview-secondary {{ color: alpha(@minga_text, 0.80); }}
.minga-agent-queue-code-preview {{
  padding: {xs}px {md}px;
  border-radius: {radius_sm}px;
  background-color: alpha(@minga_surface_bar, 0.60);
  color: @minga_text;
}}
.minga-agent-queue-pill {{
  padding: {hairline}px {sm}px;
  border-radius: {radius_xl}px;
  background-color: alpha(@minga_text, 0.08);
}}
.minga-agent-queue-pill-more {{
  padding: {hairline}px {md}px;
  border-radius: {radius_xl}px;
  background-color: alpha(@minga_text, 0.08);
  color: @minga_text_muted;
  font-weight: 500;
}}
.minga-agent-queue-attachment-chip {{
  padding: {hairline}px {md}px;
  border-radius: {radius_xl}px;
  background-color: alpha(@minga_text, 0.08);
  color: @minga_text;
}}
.minga-text-ink {{ color: @minga_text; }}
.minga-agent-queue-accent-ink {{ color: @minga_focus; }}
.minga-agent-queue-circle-ink {{ color: @minga_text_muted; }}
button.minga-agent-queue-circle-btn {{
  min-width: {pitch}px;
  min-height: {pitch}px;
  padding: 0;
  border-radius: {circle_r}px;
  background-image: none;
  border: none;
  box-shadow: none;
  background-color: transparent;
}}
button.minga-agent-queue-circle-btn:hover {{ background-color: alpha(@minga_text, 0.08); }}
button.minga-agent-queue-circle-btn:hover .minga-agent-queue-circle-ink {{ color: @minga_text; }}
button.minga-agent-queue-circle-btn.minga-agent-queue-circle-primary {{
  background-color: alpha(@minga_focus, 0.16);
}}
button.minga-agent-queue-circle-btn.minga-agent-queue-circle-primary:hover {{
  background-color: alpha(@minga_focus, 0.26);
}}
button.minga-agent-queue-send-pill {{
  min-height: {pitch}px;
  padding: 0 {md}px;
  border-radius: {radius_md}px;
  background-image: none;
  border: none;
  box-shadow: none;
  background-color: alpha(@minga_focus, 0.16);
}}
button.minga-agent-queue-send-pill:hover {{ background-color: alpha(@minga_focus, 0.26); }}
button.minga-agent-queue-hint-btn {{
  min-height: 0;
  padding: 0;
  border-radius: {radius_sm}px;
  background-image: none;
  border: none;
  box-shadow: none;
  background-color: transparent;
}}
.minga-agent-queue-hint-key {{ color: @minga_focus; }}
.minga-agent-queue-hint-label {{ color: @minga_text_muted; }}
button.minga-agent-queue-hint-btn:hover .minga-agent-queue-hint-label {{ color: @minga_text; }}
button.minga-agent-queue-hint-btn:disabled {{ opacity: 0.45; }}
.minga-agent-queue-removed-note {{ color: alpha(@minga_text, 0.78); }}
.minga-agent-queue-removed-text {{ text-decoration-line: line-through; }}
button.minga-agent-queue-empty-action {{
  min-height: {pitch}px;
  margin: 0 -{sm}px;
  padding: 0 {sm}px;
  border-radius: {radius_sm}px;
  background-image: none;
  border: none;
  box-shadow: none;
  background-color: transparent;
  color: @minga_text;
}}
button.minga-agent-queue-empty-action:hover {{ background-color: alpha(@minga_focus, 0.08); }}
button.minga-agent-queue-empty-action.minga-agent-queue-empty-action-selected {{
  background-color: alpha(@minga_focus, 0.12);
}}
.minga-agent-queue:backdrop .minga-agent-queue-accent-ink,
.minga-agent-queue:backdrop .minga-agent-queue-hint-key {{ color: alpha(@minga_focus, 0.72); }}

.minga-agent-help-card {{
  background-color: {raised_card};
  border: 1px solid alpha(@minga_border, 0.38);
  border-radius: {card_radius}px;
  color: @minga_text;
}}
.minga-agent-help-card:backdrop {{
  border-color: alpha(@minga_border, 0.20);
  color: alpha(@minga_text, 0.80);
}}
button.minga-agent-help-close-btn {{
  min-width: {pitch}px;
  min-height: {pitch}px;
  padding: 0;
  border-radius: {radius_sm}px;
  background-image: none;
  border: none;
  box-shadow: none;
  background-color: transparent;
}}
button.minga-agent-help-close-btn:hover {{ background-color: alpha(@minga_text, 0.08); }}
.minga-agent-help-close-ink {{ color: @minga_text_muted; }}
.minga-agent-help-group-title {{ color: @minga_focus; }}
.minga-agent-help-card:backdrop .minga-agent-help-group-title {{ color: alpha(@minga_focus, 0.72); }}
.minga-agent-help-key {{ color: @minga_focus; }}
.minga-agent-help-desc {{ color: @minga_text; }}
.minga-agent-help-card:backdrop .minga-agent-help-key {{ color: alpha(@minga_focus, 0.72); }}
.minga-agent-help-card:backdrop .minga-agent-help-desc {{ color: alpha(@minga_text, 0.80); }}

.minga-subagent-peek {{
  padding: 0 0 {lg}px;
  background-color: @minga_surface;
  color: @minga_text;
  border-left: 1px solid alpha(@minga_border, 0.45);
}}
.minga-subagent-header {{
  padding: {md}px {xl}px;
  background-color: {raised_card};
}}
.minga-subagent-peek.minga-subagent-peek-focused {{
  border-left: 1px solid alpha(@minga_focus, 0.55);
}}
.minga-subagent-peek:backdrop {{
  border-left-color: alpha(@minga_border, 0.30);
  color: alpha(@minga_text, 0.82);
}}
button.minga-subagent-close-btn {{
  min-height: {pill_h}px;
  min-width: {pill_h}px;
  padding: 0;
  border-radius: {pill_r}px;
  background-image: none;
  border: none;
  box-shadow: none;
  background-color: alpha(@minga_text, 0.08);
  color: @minga_text;
}}
button.minga-subagent-close-btn.minga-subagent-close-pill {{
  min-width: 0;
  padding: 0 {pad11}px;
  border-radius: {radius_md}px;
}}
button.minga-subagent-close-btn:hover {{
  background-color: alpha(@minga_text, 0.14);
  color: @minga_text;
}}
button.minga-subagent-sibling-btn {{
  min-height: {pill_h}px;
  min-width: {pill_h}px;
  padding: 0;
  border-radius: {radius_md}px;
  background-image: none;
  border: none;
  box-shadow: none;
  background-color: transparent;
}}
button.minga-subagent-sibling-btn:hover {{
  background-color: alpha(@minga_surface_bar, 0.65);
}}
button.minga-subagent-sibling-btn.minga-subagent-sibling-active {{
  background-color: @minga_surface_bar;
  border: 1px solid alpha(@minga_focus, 0.50);
}}
.minga-subagent-peek:backdrop button.minga-subagent-sibling-btn.minga-subagent-sibling-active {{
  background-color: alpha(@minga_surface_bar, 0.65);
  border-color: alpha(@minga_focus, 0.28);
}}
button.minga-subagent-section-btn {{
  min-height: {pill_h}px;
  padding: {hairline}px {xs}px;
  border-radius: {radius_sm}px;
  background-image: none;
  border: none;
  box-shadow: none;
  background-color: transparent;
  color: @minga_text;
}}
button.minga-subagent-section-btn:hover {{ background-color: alpha(@minga_text, 0.06); }}
button.minga-subagent-brief-btn {{ background-color: {raised_card}; }}
.minga-subagent-secondary {{ color: alpha(@minga_text, 0.86); }}
.minga-subagent-result-card {{
  border-radius: {radius_lg}px;
  background-color: {raised_card};
  border: 1px solid alpha(@minga_border, 0.65);
}}
.minga-subagent-composer {{
  padding: {md}px;
  border-radius: {radius_lg}px;
  background-color: @minga_surface_bar;
  border: 1px solid alpha(@minga_border, 0.45);
}}
.minga-subagent-composer.minga-subagent-composer-editing {{
  border-color: @minga_focus;
}}
.minga-subagent-peek:backdrop .minga-subagent-composer.minga-subagent-composer-editing {{
  border-color: alpha(@minga_focus, 0.55);
}}
button.minga-subagent-compose-btn {{
  min-height: {pill_h}px;
  padding: 0;
  border-radius: {radius_sm}px;
  background-image: none;
  border: none;
  box-shadow: none;
  background-color: transparent;
  color: @minga_text;
}}
.minga-subagent-accent-ink {{ color: @minga_focus; }}
.minga-subagent-draft-area {{ color: @minga_text; }}
button.minga-subagent-send-btn {{
  min-height: {pill_h}px;
  padding: 0 {pad11}px;
  border-radius: {radius_md}px;
  background-image: none;
  border: none;
  box-shadow: none;
  background-color: @minga_focus;
  color: @minga_surface;
  font-size: {body}px;
  font-weight: 500;
}}
button.minga-subagent-send-btn:hover {{ opacity: 0.90; }}
button.minga-subagent-send-btn:disabled {{
  background-color: alpha(@minga_text, 0.08);
  color: @minga_text_muted;
  opacity: 1;
}}
button.minga-subagent-send-btn:disabled label {{ color: inherit; }}
"
    )
}

fn pane_header() -> String {
    let height = metrics::pane_header::HEIGHT_PX;
    let rail_pad = metrics::pane_header::RAIL_PADDING_H_PX;
    let icon_sz = metrics::pane_header::ICON_SIZE_PX;
    let icon_gap = metrics::pane_header::ICON_TO_TITLE_GAP_PX;
    let crumb_gap = metrics::pane_header::BREADCRUMB_GAP_PX;
    let meta_gap = metrics::pane_header::SECONDARY_TO_META_GAP_PX;
    let hairline = metrics::pane_header::HAIRLINE_HEIGHT_PX;
    let focus_h = metrics::pane_header::FOCUS_UNDERLINE_HEIGHT_PX;
    let focused_tint = metrics::pane_header::FOCUSED_SURFACE_BAR_TINT_OPACITY;
    let unfocused_review_op = metrics::pane_header::UNFOCUSED_REVIEW_OPACITY;
    let hairline_op = metrics::pane_header::UNFOCUSED_HAIRLINE_OPACITY;
    let chevron_op = metrics::pane_header::BREADCRUMB_CHEVRON_OPACITY;
    let body = TypeStep::Body.px();
    let emphasis = TypeStep::Emphasis.px();
    let caption = TypeStep::Caption.px();
    format!(
        "
.minga-pane-header {{
  min-height: {height}px;
  background-color: @minga_surface_bar;
  color: @minga_text_muted;
}}
.minga-pane-header.minga-pane-header-focused {{
  background-color: mix(@minga_surface, @minga_surface_bar, {focused_tint});
  color: @minga_text;
}}
.minga-pane-header.minga-pane-header-unfocused {{
  background-color: @minga_surface_bar;
  color: @minga_text_muted;
}}
.minga-pane-header:backdrop {{
  background-color: @minga_surface_bar;
  color: @minga_text_muted;
}}
.minga-pane-header-rail {{
  min-height: {height}px;
  padding: 0 {rail_pad}px;
}}
.minga-pane-header-underline {{
  min-height: {hairline}px;
  background-color: alpha(@minga_border, {hairline_op});
}}
.minga-pane-header-focused.minga-pane-header-file .minga-pane-header-underline {{
  min-height: {focus_h}px;
  background-color: @minga_focus;
}}
.minga-pane-header-focused.minga-pane-header-agent .minga-pane-header-underline {{
  min-height: {focus_h}px;
  background-color: @minga_minga;
}}
.minga-pane-header-focused:backdrop .minga-pane-header-underline {{
  min-height: {hairline}px;
  background-color: alpha(@minga_border, {hairline_op});
}}
.minga-pane-header-breadcrumbs {{
  margin-right: {crumb_gap}px;
  color: @minga_text_muted;
}}
.minga-pane-header-folder-icon {{ color: @minga_text_muted; }}
.minga-pane-header-crumb {{ font-size: {body}px; color: @minga_text_muted; }}
.minga-pane-header-chevron {{ color: alpha(@minga_text_muted, {chevron_op}); }}
.minga-pane-header-icon-glyph {{
  font-size: {icon_sz}px;
  margin-right: {icon_gap}px;
  color: @minga_text_muted;
}}
.minga-pane-header-icon, .minga-pane-header-mark {{
  margin-right: {icon_gap}px;
  color: @minga_text_muted;
}}
.minga-pane-header-focused .minga-pane-header-agent-icon {{ color: @minga_minga; }}
.minga-pane-header-focused:backdrop .minga-pane-header-agent-icon {{ color: @minga_text_muted; }}
.minga-pane-header-primary {{
  font-size: {emphasis}px;
  font-weight: 400;
  color: @minga_text_muted;
}}
.minga-pane-header-focused .minga-pane-header-primary {{
  font-weight: 600;
  color: @minga_text;
}}
.minga-pane-header-focused:backdrop .minga-pane-header-primary {{
  font-weight: 400;
  color: @minga_text_muted;
}}
.minga-pane-header-dot {{
  margin-left: {icon_gap}px;
  color: @minga_text_muted;
}}
.minga-pane-header-focused .minga-pane-header-dot {{ color: @minga_warning; }}
.minga-pane-header-focused:backdrop .minga-pane-header-dot {{ color: @minga_text_muted; }}
.minga-pane-header-review {{
  font-size: {caption}px;
  font-weight: 500;
  margin-left: {meta_gap}px;
  color: alpha(@minga_minga, {unfocused_review_op});
}}
.minga-pane-header-focused .minga-pane-header-review {{ color: @minga_minga; }}
.minga-pane-header-focused:backdrop .minga-pane-header-review {{
  color: alpha(@minga_minga, {unfocused_review_op});
}}
.minga-pane-header-elapsed {{
  font-size: {body}px;
  font-family: monospace;
  font-feature-settings: \"tnum\" 1;
  margin-left: {meta_gap}px;
  color: @minga_text_muted;
}}
"
    )
}

fn task_review() -> String {
    let ph = (
        metrics::pane_header::HEIGHT_PX,
        metrics::pane_header::HAIRLINE_HEIGHT_PX,
        metrics::pane_header::FOCUS_UNDERLINE_HEIGHT_PX,
        metrics::pane_header::FOCUSED_SURFACE_BAR_TINT_OPACITY,
        metrics::pane_header::UNFOCUSED_REVIEW_OPACITY,
        metrics::pane_header::UNFOCUSED_HAIRLINE_OPACITY,
    );
    let tr = (
        metrics::task_review::ROW_PITCH_PX,
        metrics::task_review::HEADER_PADDING_H_PX,
        metrics::task_review::CARD_OUTER_MARGIN_H_PX,
        metrics::task_review::CARD_OUTER_MARGIN_TOP_PX,
        metrics::task_review::CARD_PADDING_H_PX,
        metrics::task_review::CARD_PADDING_V_PX,
        metrics::task_review::CARD_RADIUS_PX,
        metrics::task_review::PILL_HEIGHT_PX,
        metrics::task_review::PILL_PADDING_H_PX,
        metrics::task_review::PILL_GAP_PX,
        metrics::task_review::OVERFLOW_BUTTON_SIZE_PX,
        metrics::task_review::HUNK_LEADING_PX,
        metrics::task_review::DIFF_CONTAINER_RADIUS_PX,
        metrics::task_review::DIFF_LINE_HEIGHT_PX,
        metrics::task_review::PILL_BAR_MARGIN_BOTTOM_PX,
    );
    let (pixel, hairline, xs, sm, md, lg) = (
        spacing::PIXEL,
        spacing::HAIRLINE,
        spacing::XS,
        spacing::SM,
        spacing::MD,
        spacing::LG,
    );
    let radius_sm = radius::SM;
    let row_pad_lead = tr.1 - md;
    let row_pad_change = tr.11 - md;
    let caption = TypeStep::Caption.px();
    let small = TypeStep::Small.px();
    let completion = TypeStep::Completion.px();
    format!(
        "
.minga-task-review {{
  background-color: @minga_surface;
  color: @minga_text;
}}
.minga-task-review.minga-review-split-right {{
  border-right: {pixel}px solid alpha(@minga_border, 0.55);
}}
.minga-task-review.minga-review-split-left {{
  border-left: {pixel}px solid alpha(@minga_border, 0.55);
}}
.minga-task-review:backdrop {{
  background-color: @minga_surface;
  color: @minga_text_muted;
}}
.minga-review-header {{
  background-color: transparent;
}}
.minga-review-header-rail {{
  min-height: {rail_h}px;
  background-color: @minga_surface_bar;
}}
.minga-review-focused .minga-review-header-rail {{
  background-color: mix(@minga_surface, @minga_surface_bar, {focused_tint});
}}
.minga-task-review:backdrop .minga-review-header-rail {{
  background-color: @minga_surface;
}}
.minga-review-header-rail-content {{
  min-height: {rail_h}px;
  padding: 0 {rail_pad_h}px;
}}
.minga-review-rail-underline {{
  min-height: {hairline_h}px;
  background-color: alpha(@minga_border, {hairline_op});
}}
.minga-review-focused .minga-review-rail-underline {{
  min-height: {focus_h}px;
  background-color: @minga_minga;
}}
.minga-review-focused:backdrop .minga-review-rail-underline {{
  background-color: alpha(@minga_border, 0.45);
}}
.minga-review-header-icon {{
  color: @minga_text_muted;
}}
.minga-review-focused .minga-review-header-icon {{
  color: @minga_minga;
}}
.minga-review-focused:backdrop .minga-review-header-icon {{
  color: alpha(@minga_minga, 0.72);
}}
.minga-review-header-title {{
  color: alpha(@minga_text, {unfocused_title_op});
}}
.minga-review-focused .minga-review-header-title {{
  color: @minga_text;
}}
.minga-task-review:backdrop .minga-review-header-title {{
  color: @minga_text_muted;
}}
menubutton.minga-review-overflow > button {{
  min-width: {overflow_sz}px;
  min-height: {overflow_sz}px;
  padding: 0;
  border-radius: {radius_sm}px;
  background-color: transparent;
  background-image: none;
  box-shadow: none;
  color: @minga_text_muted;
}}
menubutton.minga-review-overflow > button:hover {{
  background-color: alpha(@minga_text, 0.08);
  color: @minga_text;
}}
.minga-review-overflow-menu {{ min-width: 196px; }}
button.minga-review-overflow-item {{
  min-height: {row_pitch}px;
  padding: 0 {md}px;
  border-radius: {radius_sm}px;
  background-color: transparent;
  background-image: none;
  box-shadow: none;
  color: @minga_text;
}}
button.minga-review-overflow-item:hover {{ background-color: alpha(@minga_focus, 0.16); }}
button.minga-review-overflow-item:disabled {{ opacity: 0.42; }}
button.minga-review-overflow-item.minga-review-overflow-destructive {{
  color: @minga_failure;
}}
separator.minga-review-overflow-sep {{
  min-height: {pixel}px;
  background-color: alpha(@minga_border, 0.35);
  margin: {xs}px 0;
}}
button.minga-review-close-pill {{
  min-width: 0;
  min-height: {overflow_sz}px;
  padding: 0 {pill_pad_h}px;
  border-radius: {pill_r}px;
  background-color: alpha(@minga_surface, 0.85);
  background-image: none;
  box-shadow: none;
  border: {pixel}px solid alpha(@minga_border, 0.45);
  color: @minga_text_muted;
}}
button.minga-review-close-pill:hover {{
  background-color: alpha(@minga_text, 0.08);
  color: @minga_text;
}}
button.minga-review-close-pill:active {{
  background-color: alpha(@minga_text, 0.14);
}}
.minga-review-key-glyph {{
  color: @minga_text_muted;
  font-size: {small}px;
  font-weight: 600;
}}
button.minga-review-decision-pill.minga-review-pill-keep .minga-review-key-glyph {{
  color: alpha(@minga_done, 0.75);
}}
button.minga-review-decision-pill.minga-review-pill-diff-active .minga-review-key-glyph {{
  color: alpha(@minga_minga, 0.75);
}}
.minga-task-review:backdrop .minga-review-key-glyph {{
  color: alpha(@minga_text_muted, 0.72);
}}
.minga-review-summary-card {{
  margin: {card_top}px {card_outer_h}px 0 {card_outer_h}px;
  padding: {card_pad_v}px {card_pad_h}px;
  border-radius: {card_r}px;
  background-color: alpha(@minga_surface_bar, 0.85);
  border: {pixel}px solid alpha(@minga_border, 0.40);
}}
.minga-task-review:backdrop .minga-review-summary-card {{
  background-color: alpha(@minga_surface_bar, 0.65);
  border-color: alpha(@minga_border, 0.28);
}}
.minga-review-pill-bar {{
  margin: {pill_gap}px {card_outer_h}px {pill_bottom}px {card_outer_h}px;
}}
button.minga-review-decision-pill {{
  min-width: 0;
  min-height: {pill_h}px;
  padding: 0 {pill_pad_h}px;
  border-radius: {pill_r}px;
  background-color: @minga_surface;
  background-image: none;
  box-shadow: none;
  border: {pixel}px solid alpha(@minga_border, 0.45);
  color: @minga_text;
}}
button.minga-review-decision-pill:hover {{
  background-color: alpha(@minga_text, 0.08);
}}
button.minga-review-decision-pill:active {{
  background-color: alpha(@minga_text, 0.14);
}}
button.minga-review-decision-pill.minga-review-pill-keep {{
  background-color: alpha(@minga_done, 0.14);
  border-color: alpha(@minga_done, 0.35);
  color: @minga_done;
}}
button.minga-review-decision-pill.minga-review-pill-keep:hover {{
  background-color: alpha(@minga_done, 0.22);
}}
button.minga-review-decision-pill.minga-review-pill-diff-active {{
  background-color: alpha(@minga_minga, 0.16);
  border-color: alpha(@minga_minga, 0.45);
  color: @minga_minga;
}}
button.minga-review-decision-pill.minga-review-pill-diff-active:hover {{
  background-color: alpha(@minga_minga, 0.24);
}}
button.minga-review-decision-pill:disabled {{
  opacity: 0.55;
}}
button.minga-review-decision-pill:disabled label {{
  color: inherit;
}}
.minga-review-pinned-divider {{
  min-height: {hairline_h}px;
  background-color: alpha(@minga_border, {hairline_op});
}}
.minga-review-body {{
  padding: {xs}px 0;
}}
.minga-review-body.minga-review-body-empty {{
  padding: {lg}px 0;
}}
.minga-review-space-divider {{
  min-height: {hairline_h}px;
  margin: {sm}px {rail_pad_h}px;
  background-color: alpha(@minga_border, {hairline_op});
}}
.minga-review-hint {{
  margin: {card_top}px {rail_pad_h}px 0 {rail_pad_h}px;
  color: @minga_text_muted;
  font-size: {small}px;
}}
.minga-review-diff-box {{
  margin: {hairline}px {card_outer_h}px;
  border-radius: {pill_r}px;
  background-color: @minga_surface_bar;
  border: {pixel}px solid alpha(@minga_border, {hairline_op});
}}
.minga-review-diff-inner {{
  padding: {hairline}px 0 {sm}px 0;
}}
.minga-review-diff-line {{
  min-height: {diff_line_h}px;
  padding: 0 {md}px;
  color: @minga_text;
}}
.minga-review-diff-added {{
  background-color: alpha(@minga_done, 0.11);
}}
.minga-review-diff-removed {{
  background-color: alpha(@minga_failure, 0.11);
}}
.minga-review-diff-hunk {{
  background-color: alpha(@minga_minga, 0.06);
}}
.minga-task-review:backdrop .minga-review-diff-added {{
  background-color: alpha(@minga_done, 0.05);
}}
.minga-task-review:backdrop .minga-review-diff-removed {{
  background-color: alpha(@minga_failure, 0.05);
}}
.minga-review-row {{
  min-height: {row_pitch}px;
  margin-left: {md}px;
  margin-right: {md}px;
  padding-left: {row_pad_lead}px;
  padding-right: {row_pad_lead}px;
}}
.minga-review-row.minga-review-row-change {{
  padding-left: {row_pad_change}px;
}}
.minga-review-row-selected {{
  background-color: alpha(@minga_focus, 0.14);
  border-radius: {radius_sm}px;
}}
.minga-review-unfocused .minga-review-row-selected {{
  background-color: alpha(@minga_text, 0.08);
}}
.minga-task-review:backdrop .minga-review-row-selected {{
  background-color: alpha(@minga_focus, 0.08);
}}
button.minga-review-stop-pill {{
  min-height: 20px;
  padding: 2px {sm}px;
  border-radius: {radius_sm}px;
  background-color: alpha(@minga_surface, 0.85);
  border: {pixel}px solid alpha(@minga_border, 0.45);
  background-image: none;
  box-shadow: none;
}}
button.minga-review-stop-pill:hover {{
  background-color: alpha(@minga_text, 0.08);
}}
.minga-review-tour-hunk-sep {{
  min-height: {hairline_h}px;
  background-color: alpha(@minga_border, {hairline_op});
}}
button.minga-review-tour-hunk {{
  min-height: 26px;
  padding: 0 {md}px;
  border-radius: 0;
  background-color: alpha(@minga_surface, 0.45);
  background-image: none;
  box-shadow: none;
}}
button.minga-review-tour-hunk:hover {{
  background-color: alpha(@minga_text, 0.08);
}}
button.minga-review-tour-hunk.minga-review-tour-hunk-selected {{
  background-color: alpha(@minga_focus, 0.14);
}}
.minga-review-unfocused button.minga-review-tour-hunk.minga-review-tour-hunk-selected {{
  background-color: alpha(@minga_text, 0.08);
}}
.minga-review-tour-hunk-title-selected {{
  color: @minga_focus;
}}
.minga-review-hunk-dot-muted {{
  border-radius: 9999px;
  background-color: alpha(@minga_text_muted, 0.45);
}}
button.minga-review-row-btn {{
  min-height: {row_pitch}px;
  min-width: 0;
  padding: 0;
  border-radius: {radius_sm}px;
  background-color: transparent;
  background-image: none;
  box-shadow: none;
}}
button.minga-review-row-btn:hover {{ background-color: alpha(@minga_text, 0.06); }}
button.minga-review-row-btn:disabled {{ background-color: transparent; opacity: 0.42; }}
.minga-review-fg {{ color: @minga_text; }}
.minga-task-review:backdrop .minga-review-fg {{ color: @minga_text_muted; }}
.minga-review-completion {{
  font-family: serif;
  font-style: italic;
  font-size: {completion}px;
  color: @minga_done;
}}
.minga-task-review:backdrop .minga-review-completion {{ color: alpha(@minga_done, 0.72); }}
.minga-review-title {{ font-weight: 600; color: @minga_text; }}
.minga-task-review:backdrop .minga-review-title {{ color: @minga_text_muted; }}
.minga-review-section {{ font-weight: 600; color: @minga_text_muted; }}
.minga-review-file-badge {{
  font-size: {caption}px;
  font-weight: 600;
  padding: {pixel}px {xs}px;
  border-radius: {radius_sm}px;
  color: @minga_done;
  background-color: alpha(@minga_done, 0.14);
}}
.minga-review-pending-dot {{ color: @minga_minga; }}
.minga-review-key, .minga-review-marker {{ font-weight: 600; color: @minga_minga; }}
.minga-review-keep-key {{ font-weight: 600; color: @minga_done; }}
.minga-review-reject-key {{ font-weight: 600; color: @minga_failure; }}
.minga-review-blocked {{ font-weight: 600; color: @minga_needs_you; }}
.minga-review-current-badge {{ color: @minga_minga; }}
.minga-task-review:backdrop .minga-review-key,
.minga-task-review:backdrop .minga-review-marker,
.minga-task-review:backdrop .minga-review-pending-dot,
.minga-task-review:backdrop .minga-review-current-badge {{ color: alpha(@minga_minga, 0.72); }}
.minga-task-review:backdrop .minga-review-keep-key {{ color: alpha(@minga_done, 0.72); }}
.minga-task-review:backdrop .minga-review-reject-key {{ color: alpha(@minga_failure, 0.72); }}
.minga-task-review:backdrop .minga-review-blocked {{ color: alpha(@minga_needs_you, 0.72); }}
.minga-review-instant {{ transition: none; }}
",
        rail_h = ph.0,
        hairline_h = ph.1,
        focus_h = ph.2,
        focused_tint = ph.3,
        unfocused_title_op = ph.4,
        hairline_op = ph.5,
        row_pitch = tr.0,
        rail_pad_h = tr.1,
        card_outer_h = tr.2,
        card_top = tr.3,
        card_pad_h = tr.4,
        card_pad_v = tr.5,
        card_r = tr.6,
        pill_h = tr.7,
        pill_pad_h = tr.8,
        pill_gap = tr.9,
        overflow_sz = tr.10,
        pill_r = tr.12,
        diff_line_h = tr.13,
        pill_bottom = tr.14,
    )
}

fn tasks_drawer() -> String {
    let ld = (
        metrics::list_drawer::HEADER_HEIGHT_PX,
        metrics::list_drawer::SIDE_INSET_PX,
        metrics::list_drawer::PILL_HEIGHT_PX,
        metrics::list_drawer::PILL_SIDE_PX,
        metrics::list_drawer::ROW_HEIGHT_PX,
        metrics::list_drawer::SELECTION_EDGE_WIDTH_PX,
        metrics::list_drawer::MONO_LINE_HEIGHT_PX,
        metrics::list_drawer::DIVIDER_HIT_HEIGHT_PX,
        metrics::list_drawer::FILL_ROW,
        metrics::list_drawer::FILL_HEADER,
        metrics::list_drawer::FILL_CHIP,
        metrics::list_drawer::FILL_TINT,
    );
    let (
        header_h,
        side,
        pill_h,
        pill_side,
        row_h,
        edge,
        mono_line_h,
        divider_hit,
        fill_row,
        fill_header,
        fill_chip,
        fill_tint,
    ) = ld;
    let (pixel, xs, sm, lg, xxl, panel) = (
        spacing::PIXEL,
        spacing::XS,
        spacing::SM,
        spacing::LG,
        spacing::XXL,
        spacing::PANEL,
    );
    let (radius_sm, radius_md) = (radius::SM, radius::MD);
    let pitch = metrics::ROW_PITCH;
    let inner_lead = side.saturating_sub(edge);
    let small = TypeStep::Small.px();
    let body = TypeStep::Body.px();
    let emphasis = TypeStep::Emphasis.px();
    format!(
        "
.minga-tasks-editor-dimming {{
  background-color: alpha(@minga_surface, 0.30);
}}

.minga-tasks-drawer {{
  background-color: @minga_surface_raised;
  color: @minga_text;
}}
.minga-tasks-drawer.minga-tasks-focused {{
  background-color: @minga_surface_raised;
}}
.minga-tasks-drawer:backdrop,
.minga-tasks-drawer.minga-tasks-focused:backdrop {{
  background-color: @minga_surface;
  color: @minga_text_muted;
}}
.minga-tasks-column {{
  border-top: {pixel}px solid alpha(@minga_border, 0.55);
}}
.minga-tasks-focused .minga-tasks-column {{
  border-top-color: alpha(@minga_focus, 0.65);
}}
.minga-tasks-drawer:backdrop .minga-tasks-column,
.minga-tasks-drawer.minga-tasks-focused:backdrop .minga-tasks-column {{
  border-top-color: alpha(@minga_border, 0.35);
}}

.minga-tasks-divider-hit {{
  min-height: {divider_hit}px;
  background-color: transparent;
}}

.minga-tasks-header {{
  min-height: {header_h}px;
  padding: 0 {side}px;
  background-color: alpha(@minga_text, {fill_header});
}}
.minga-tasks-header.minga-tasks-header-compact {{
  padding-top: {xs}px;
  padding-bottom: {xs}px;
}}
.minga-tasks-header-hints-flow flowboxchild {{
  padding: 0;
  margin: 0;
  min-height: 0;
}}
.minga-tasks-drawer:backdrop .minga-tasks-header {{
  background-color: alpha(@minga_text, 0.025);
}}
.minga-tasks-name {{ font-size: {body}px; color: @minga_text_muted; }}
.minga-tasks-title {{ font-size: {emphasis}px; font-weight: 600; color: @minga_text; }}
.minga-tasks-drawer:backdrop .minga-tasks-title {{ color: @minga_text_muted; }}
.minga-tasks-note {{ font-size: {body}px; color: @minga_text_muted; }}
.minga-tasks-drawer:backdrop .minga-tasks-note {{ color: @minga_text_muted; }}
.minga-tasks-count-num {{ font-size: {body}px; font-weight: 600; color: @minga_text; }}
.minga-tasks-drawer:backdrop .minga-tasks-count-num {{ color: @minga_text_muted; }}

.minga-tasks-hint-pill,
button.minga-tasks-hint-btn.minga-tasks-hint-pill {{
  min-height: {pill_h}px;
  padding: 0 {pill_side}px;
  border-radius: {radius_md}px;
  background-color: alpha(@minga_text, {fill_chip});
  background-image: none;
  box-shadow: none;
}}
button.minga-tasks-hint-btn.minga-tasks-hint-pill:hover {{ background-color: alpha(@minga_text, 0.14); }}
button.minga-tasks-hint-btn.minga-tasks-hint-pill:active {{ background-color: alpha(@minga_text, 0.20); }}
.minga-tasks-drawer:backdrop .minga-tasks-hint-pill,
.minga-tasks-drawer:backdrop button.minga-tasks-hint-btn.minga-tasks-hint-pill {{
  background-color: alpha(@minga_text, 0.045);
}}
.minga-tasks-hint-key {{ font-size: {small}px; font-weight: 600; color: @minga_focus; }}
.minga-tasks-hint-key-filter {{ font-size: {small}px; font-weight: 600; color: @minga_focus; }}
.minga-tasks-hint-label {{ font-size: {body}px; color: @minga_text; }}
.minga-tasks-hint-label-filter {{ font-size: {body}px; color: @minga_text; }}
.minga-tasks-drawer:backdrop .minga-tasks-hint-key,
.minga-tasks-drawer:backdrop .minga-tasks-hint-key-filter,
.minga-tasks-drawer:backdrop .minga-tasks-hint-label,
.minga-tasks-drawer:backdrop .minga-tasks-hint-label-filter {{ color: @minga_text_muted; }}

.minga-tasks-body {{ padding: {sm}px 0; }}
.minga-tasks-list {{ background-color: transparent; }}

.minga-tasks-row-wrap {{
  min-height: {row_h}px;
  margin: 0;
  border-radius: 0;
  background-color: alpha(@minga_text, {fill_row});
}}
.minga-tasks-row-wrap.minga-tasks-row-needs-you {{
  background-color: alpha(@minga_needs_you, {fill_tint});
}}
.minga-tasks-row-wrap.minga-tasks-row-failed {{
  background-color: alpha(@minga_failure, {fill_tint});
}}
.minga-tasks-row-wrap:hover {{
  background-image: linear-gradient(alpha(@minga_text, 0.05), alpha(@minga_text, 0.05));
}}
.minga-tasks-row-wrap.minga-tasks-row-selected {{
  background-image: linear-gradient(alpha(@minga_focus, 0.16), alpha(@minga_focus, 0.16));
}}
.minga-tasks-row-wrap.minga-tasks-row-selected:hover {{
  background-image: linear-gradient(alpha(@minga_focus, 0.20), alpha(@minga_focus, 0.20));
}}
.minga-tasks-row-wrap.minga-tasks-row-unfocused {{
  background-image: linear-gradient(alpha(@minga_focus, 0.08), alpha(@minga_focus, 0.08));
}}
.minga-tasks-row-wrap.minga-tasks-row-unfocused:hover {{
  background-image: linear-gradient(alpha(@minga_focus, 0.12), alpha(@minga_focus, 0.12));
}}
.minga-tasks-drawer:backdrop .minga-tasks-row-wrap.minga-tasks-row-selected,
.minga-tasks-drawer:backdrop .minga-tasks-row-wrap.minga-tasks-row-unfocused {{
  background-image: none;
  background-color: alpha(@minga_text, 0.08);
}}

.minga-tasks-edge {{
  min-width: {edge}px;
  border-radius: 0;
}}
.minga-tasks-edge-minga {{ background-color: @minga_minga; }}
.minga-tasks-edge-needs_you {{ background-color: @minga_needs_you; }}
.minga-tasks-edge-waiting {{ background-color: @minga_waiting; }}
.minga-tasks-edge-failure {{ background-color: @minga_failure; }}
.minga-tasks-edge-done {{ background-color: @minga_done; }}
.minga-tasks-edge-muted {{ background-color: @minga_text_muted; }}
.minga-tasks-drawer:backdrop .minga-tasks-edge {{ opacity: 0.78; }}

.minga-tasks-row-inner {{ padding: {xs}px {side}px {xs}px {inner_lead}px; }}
.minga-tasks-row-main {{ min-height: 0; }}
.minga-tasks-branch {{ font-size: {body}px; color: @minga_text_muted; }}
.minga-tasks-row-title {{ font-size: {emphasis}px; font-weight: 600; color: @minga_text; }}
.minga-tasks-drawer:backdrop .minga-tasks-row-title {{ color: @minga_text_muted; }}
.minga-tasks-row-words {{ font-size: {body}px; }}
.minga-tasks-row-age {{ font-size: {body}px; font-feature-settings: \"tnum\"; color: @minga_text_muted; }}
.minga-tasks-readable {{ color: @minga_text; }}
.minga-tasks-row-selected .minga-tasks-row-words,
.minga-tasks-row-unfocused .minga-tasks-row-words,
.minga-tasks-row-selected .minga-tasks-row-age,
.minga-tasks-row-unfocused .minga-tasks-row-age {{ color: @minga_text; }}
.minga-tasks-drawer:backdrop .minga-tasks-row-selected .minga-tasks-row-words,
.minga-tasks-drawer:backdrop .minga-tasks-row-unfocused .minga-tasks-row-words,
.minga-tasks-drawer:backdrop .minga-tasks-row-selected .minga-tasks-row-age,
.minga-tasks-drawer:backdrop .minga-tasks-row-unfocused .minga-tasks-row-age,
.minga-tasks-drawer:backdrop .minga-tasks-readable {{ color: @minga_text_muted; }}

.minga-tasks-detail {{ font-size: {body}px; line-height: {mono_line_h}px; color: @minga_text; }}
.minga-tasks-drawer:backdrop .minga-tasks-detail {{ color: @minga_text_muted; }}

button.minga-tasks-action-btn {{
  min-height: {pill_h}px;
  padding: 0;
  border-radius: {radius_md}px;
  background-color: transparent;
  background-image: none;
  box-shadow: none;
}}
button.minga-tasks-action-btn:hover {{ background-color: alpha(@minga_text, 0.08); }}
button.minga-tasks-action-btn:active {{ background-color: alpha(@minga_text, 0.14); }}
button.minga-tasks-action-btn.minga-tasks-action-pill {{
  min-height: {pill_h}px;
  padding: 0 {pill_side}px;
  border-radius: {radius_md}px;
  background-color: alpha(@minga_text, {fill_chip});
}}
button.minga-tasks-action-btn.minga-tasks-action-pill:hover {{ background-color: alpha(@minga_text, 0.14); }}
button.minga-tasks-action-btn.minga-tasks-action-pill:active {{ background-color: alpha(@minga_text, 0.20); }}
.minga-tasks-action-key {{ font-size: {small}px; font-weight: 600; }}
.minga-tasks-action-key-focus {{ font-size: {small}px; font-weight: 600; color: @minga_focus; }}
.minga-tasks-action-key-failure {{ font-size: {small}px; font-weight: 600; color: @minga_failure; }}
.minga-tasks-action-key.minga-tasks-readable {{ color: @minga_text; }}
.minga-tasks-action-label {{ font-size: {body}px; color: @minga_text_muted; }}
.minga-tasks-row-selected .minga-tasks-action-label,
.minga-tasks-row-unfocused .minga-tasks-action-label {{ color: @minga_text; }}
.minga-tasks-action-pill .minga-tasks-action-label {{ color: @minga_text; }}
.minga-tasks-drawer:backdrop .minga-tasks-action-key,
.minga-tasks-drawer:backdrop .minga-tasks-action-key-focus,
.minga-tasks-drawer:backdrop .minga-tasks-action-key-failure,
.minga-tasks-drawer:backdrop .minga-tasks-action-key.minga-tasks-readable,
.minga-tasks-drawer:backdrop .minga-tasks-action-label {{ color: @minga_text_muted; }}

.minga-tasks-empty {{ padding: {panel}px {side}px {lg}px {panel}px; }}
.minga-tasks-empty-title {{ font-size: {emphasis}px; font-weight: 600; color: @minga_text; }}
.minga-tasks-empty-why {{ font-size: {body}px; color: @minga_text_muted; margin-top: {xs}px; }}
.minga-tasks-empty-actions {{ margin-top: {xxl}px; }}
button.minga-tasks-empty-btn {{
  min-height: {pitch}px;
  margin: 0 -{sm}px;
  padding: 0 {sm}px;
  border-radius: {radius_sm}px;
  background-color: transparent;
  background-image: none;
  box-shadow: none;
  color: @minga_text;
}}
button.minga-tasks-empty-btn:hover {{ background-color: alpha(@minga_focus, 0.08); }}
button.minga-tasks-empty-btn.minga-tasks-empty-selected {{ background-color: alpha(@minga_focus, 0.12); }}
button.minga-tasks-empty-btn.minga-tasks-empty-unfocused {{ background-color: alpha(@minga_focus, 0.06); }}
.minga-tasks-drawer:backdrop button.minga-tasks-empty-btn.minga-tasks-empty-selected,
.minga-tasks-drawer:backdrop button.minga-tasks-empty-btn.minga-tasks-empty-unfocused {{
  background-color: alpha(@minga_text, 0.08);
}}
.minga-tasks-empty-key {{ font-size: {body}px; font-weight: 500; color: @minga_focus; }}
.minga-tasks-empty-selected .minga-tasks-empty-key,
.minga-tasks-empty-unfocused .minga-tasks-empty-key {{ color: @minga_text; }}
.minga-tasks-empty-label {{ font-size: {emphasis}px; color: @minga_text; }}
.minga-tasks-drawer:backdrop .minga-tasks-empty-title,
.minga-tasks-drawer:backdrop .minga-tasks-empty-key,
.minga-tasks-drawer:backdrop .minga-tasks-empty-label {{ color: @minga_text_muted; }}

.minga-tasks-view {{ padding: {sm}px {side}px; }}
.minga-tasks-view-title {{ font-size: {body}px; color: @minga_text; }}
.minga-tasks-view-title-lead {{ font-size: {emphasis}px; font-weight: 600; }}
.minga-tasks-view-line {{ font-size: {body}px; line-height: {mono_line_h}px; color: @minga_text; }}
.minga-tasks-line-num {{ font-size: {body}px; line-height: {mono_line_h}px; color: @minga_text_muted; }}
.minga-tasks-diff-add-row {{ background-color: alpha(@minga_done, 0.10); border-radius: {radius_sm}px; padding: 0 {xs}px; }}
.minga-tasks-diff-del-row {{ background-color: alpha(@minga_failure, 0.10); border-radius: {radius_sm}px; padding: 0 {xs}px; }}
.minga-tasks-diff-add {{ font-size: {body}px; line-height: {mono_line_h}px; color: @minga_done; }}
.minga-tasks-diff-del {{ font-size: {body}px; line-height: {mono_line_h}px; color: @minga_failure; }}
.minga-tasks-diff-hunk {{ font-size: {body}px; line-height: {mono_line_h}px; color: @minga_text_muted; }}
.minga-tasks-drawer:backdrop .minga-tasks-view-title,
.minga-tasks-drawer:backdrop .minga-tasks-view-line {{ color: @minga_text_muted; }}

.minga-tasks-prompt {{
  min-height: {row_h}px;
  padding: {sm}px {side}px;
  border-top: {pixel}px solid alpha(@minga_needs_you, 0.45);
  font-size: {emphasis}px;
  font-weight: 600;
  color: @minga_needs_you;
}}
.minga-tasks-drawer:backdrop .minga-tasks-prompt {{
  color: @minga_text_muted;
  border-top-color: alpha(@minga_border, 0.35);
}}
"
    )
}

/// Shared structured list drawers and sidebars (`gui_structured_list`, 0xBB).
fn structured_list_drawer() -> String {
    use metrics::{list_drawer as drawer, pane_header};
    let sidebar_header_height = pane_header::HEIGHT_PX;
    let sidebar_header_tint = pane_header::FOCUSED_SURFACE_BAR_TINT_OPACITY;
    let sidebar_header_focus = pane_header::FOCUS_UNDERLINE_HEIGHT_PX;
    let (pixel, hairline, xs, sm, lg, xl) = (
        spacing::PIXEL,
        spacing::HAIRLINE,
        spacing::XS,
        spacing::SM,
        spacing::LG,
        spacing::XL,
    );
    let radius_md = radius::MD;
    let (small, body, emphasis, title) = (
        TypeStep::Small.px(),
        TypeStep::Body.px(),
        TypeStep::Emphasis.px(),
        TypeStep::Title.px(),
    );
    format!(
        "
minga-structured-list-drawer {{ background-color: @minga_surface; box-shadow: inset 0 {pixel}px @minga_border; }}
.minga-structured-list-focused:not(.minga-structured-list-sidebar) {{ box-shadow: inset 0 {pixel}px @minga_focus; }}
.minga-structured-list-divider {{ box-shadow: inset 0 {pixel}px @minga_border; }}
.minga-structured-list-focused .minga-structured-list-divider {{ box-shadow: inset 0 {pixel}px @minga_focus; }}
.minga-structured-list-focused:backdrop .minga-structured-list-divider {{ box-shadow: inset 0 {pixel}px @minga_border; }}
.minga-structured-list-header {{
  min-height: {header_height}px;
  padding: 0 {xl}px;
  background-color: alpha(@minga_text, {header_fill});
}}
.minga-structured-list-tight {{ padding: 0 {sm}px; }}
.minga-structured-list-tight button.minga-structured-list-pill {{ padding: 0 {hairline}px; }}
.minga-structured-list-title {{ font-size: {body}px; font-weight: 600; color: @minga_text; }}
.minga-structured-list-subtitle {{ font-size: {body}px; color: @minga_text_muted; }}
.minga-structured-list-status-label {{ font-size: {body}px; color: @minga_text_muted; }}
.minga-structured-list-body {{ padding: {sm}px 0; }}
.minga-structured-list-output-empty {{ padding: {sm}px {xl}px; color: @minga_text_muted; font-size: {body}px; }}
.minga-structured-list-view {{ padding: {sm}px 0; border-spacing: 0 {row_gap}px; }}
.minga-structured-list-view > row,
.minga-structured-list-view > row:hover {{
  padding: 0;
  min-height: 0;
  border-radius: 0;
  background-color: transparent;
}}
.minga-structured-list-pill, button.minga-structured-list-pill {{
  min-height: {pill_height}px;
  padding: 0 {pill_side}px;
  border-radius: {pill_radius}px;
  font-size: {body}px;
  color: @minga_text;
  background-color: alpha(@minga_text, {chip_fill});
}}
button.minga-structured-list-pill:hover {{ background-color: alpha(@minga_text, 0.14); }}
button.minga-structured-list-pill:active {{ background-color: alpha(@minga_text, 0.22); }}
.minga-structured-list-pill-icon {{ color: @minga_text_muted; }}
.minga-structured-list-pill-active {{
  background-color: alpha(@minga_focus, 0.12);
  color: @minga_focus;
  border: 1px solid alpha(@minga_focus, 0.40);
}}
.minga-structured-list-pill-active .minga-structured-list-pill-icon {{ color: @minga_focus; }}
button.minga-structured-list-row-action {{
  min-height: 20px;
  padding: 0 {md}px;
  margin-right: {sm}px;
  border-radius: {pill_radius}px;
  font-size: {small}px;
  color: @minga_text;
  background-color: @minga_surface;
  border: 1px solid alpha(@minga_border, 0.28);
}}
.minga-structured-list-key {{ font-family: monospace; font-size: {small}px; font-weight: 600; color: @minga_focus; }}
.minga-structured-list-row-container {{ background-color: alpha(@minga_text, {row_fill}); }}
.minga-structured-list-row-container.minga-structured-list-top-hairline {{
  box-shadow: inset 0 {pixel}px alpha(@minga_border, 0.14);
}}
.minga-structured-list-row-container.minga-structured-list-tinted.minga-structured-list-tone-error {{
  background-color: alpha(@minga_failure, {tint_fill});
}}
.minga-structured-list-row-container.minga-structured-list-tinted.minga-structured-list-tone-warning {{
  background-color: alpha(@minga_warning, {tint_fill});
}}
.minga-structured-list-row-container.minga-structured-list-tinted.minga-structured-list-tone-accent {{
  background-color: alpha(@minga_minga, {tint_fill});
}}
.minga-structured-list-row-container.minga-structured-list-selected {{
  background-color: alpha(@minga_surface_raised, {selected_fill});
  box-shadow: inset {edge}px 0 @minga_focus;
}}
.minga-structured-list-row-container.minga-structured-list-current {{
  box-shadow: inset {edge}px 0 @minga_focus;
}}
button.minga-structured-list-row.minga-structured-list-current .minga-structured-list-row-title {{
  color: @minga_focus;
  font-weight: 600;
}}
.minga-structured-list-row-container.minga-structured-list-failing {{
  background-color: alpha(@minga_failure, {tint_fill});
  box-shadow: inset {edge}px 0 @minga_failure;
}}
.minga-structured-list-row-container.minga-structured-list-edge.minga-structured-list-tone-error:not(.minga-structured-list-selected) {{
  box-shadow: inset {edge}px 0 @minga_failure;
}}
.minga-structured-list-row-container.minga-structured-list-edge.minga-structured-list-tone-warning:not(.minga-structured-list-selected) {{
  box-shadow: inset {edge}px 0 @minga_warning;
}}
.minga-structured-list-row-container.minga-structured-list-edge.minga-structured-list-tone-accent:not(.minga-structured-list-selected) {{
  box-shadow: inset {edge}px 0 @minga_minga;
}}
button.minga-structured-list-row {{
  min-height: {row_height}px;
  padding: {sm}px {xl}px;
  border-radius: 0;
  background-color: transparent;
}}
button.minga-structured-list-mono-row {{
  min-height: {mono_pitch}px;
  padding: 0 {xl}px;
}}
button.minga-structured-list-visit {{
  min-width: {pill_height}px;
  padding: {hairline}px 0;
  background-color: transparent;
}}
button.minga-structured-list-visit:hover {{ background-color: alpha(@minga_text, 0.05); }}
button.minga-structured-list-trace {{
  margin: 0 {xl}px {trace_bottom}px {trace_left}px;
  padding: {md}px {lg}px;
  border-radius: {md_radius}px;
  background-color: alpha(@minga_surface, 0.60);
}}
button.minga-structured-list-trace:hover {{ background-color: @minga_surface; }}
.minga-structured-list-trace-text {{
  font-family: monospace;
  font-size: {body}px;
  line-height: {mono_pitch}px;
  color: alpha(@minga_text, 0.85);
}}
.minga-structured-list-mono {{ font-family: monospace; font-size: {body}px; }}
.minga-structured-list-icon {{ min-width: {icon_width}px; font-size: {title}px; font-weight: 600; }}
.minga-structured-list-icon.minga-structured-list-tone-error {{ color: @minga_failure; }}
.minga-structured-list-icon.minga-structured-list-tone-warning {{ color: @minga_warning; }}
.minga-structured-list-icon.minga-structured-list-tone-accent {{ color: @minga_focus; }}
.minga-structured-list-icon.minga-structured-list-tone-success {{ color: @minga_done; }}
.minga-structured-list-icon.minga-structured-list-tone-info {{ color: @minga_text_muted; }}
.minga-structured-list-icon.minga-structured-list-tone-muted {{ color: @minga_text_muted; }}
.minga-structured-list-arrow {{ min-width: {icon_width}px; font-size: {emphasis}px; font-weight: 600; color: @minga_focus; }}
.minga-structured-list-row-title {{ font-size: {emphasis}px; color: @minga_text; }}
.minga-structured-list-row-title.minga-structured-list-accent {{ color: @minga_focus; }}
.minga-structured-list-row-subtitle {{ font-size: {body}px; color: @minga_text_muted; }}
.minga-structured-list-badge {{
  font-size: {small}px;
  color: @minga_text_muted;
  padding: {hairline}px {chip_side}px;
  border-radius: {sm_radius}px;
  background-color: alpha(@minga_text, {chip_fill});
}}
.minga-structured-list-meta {{ font-size: {body}px; font-feature-settings: 'tnum'; color: @minga_text_muted; }}
.minga-structured-list-grouped .minga-structured-list-row-title {{ min-width: 195px; }}
.minga-structured-list-grouped button.minga-structured-list-row {{ min-height: 28px; padding: 0 {xl}px; }}
.minga-structured-list-grouped .minga-structured-list-meta.minga-structured-list-tone-warning {{ color: @minga_warning; }}
.minga-structured-list-grouped .minga-structured-list-meta.minga-structured-list-tone-error {{ color: @minga_failure; }}
.minga-structured-list-grouped .minga-structured-list-meta.minga-structured-list-tone-success {{ color: @minga_done; }}
.minga-structured-list-section-header .minga-structured-list-row-title {{
  font-size: {small}px;
  font-weight: 600;
  color: @minga_text_muted;
  text-transform: uppercase;
  letter-spacing: 0.8px;
}}
.minga-structured-list-progress-track {{
  min-width: 64px;
  min-height: 3px;
  border-radius: 2px;
  background-color: alpha(@minga_border, 0.28);
}}
.minga-structured-list-progress-thumb {{
  min-width: 24px;
  min-height: 3px;
  border-radius: 2px;
  background-color: @minga_waiting;
}}
.minga-structured-list-footer {{
  min-height: {footer_height}px;
  padding: 0 {xl}px;
  box-shadow: inset 0 {pixel}px alpha(@minga_text_muted, 0.2);
}}
.minga-structured-list-footer-caption {{ font-size: {body}px; color: @minga_text_muted; }}
button.minga-structured-list-footer-pill {{
  min-height: {pill_height}px;
  padding: 0 {pill_side}px;
  border-radius: {pill_radius}px;
  font-size: {body}px;
  color: @minga_text_muted;
  background-color: transparent;
}}
button.minga-structured-list-footer-pill:hover {{ background-color: alpha(@minga_text, {chip_fill}); }}
button.minga-structured-list-footer-action {{
  background-color: alpha(@minga_text, 0.06);
  border: {pixel}px solid alpha(@minga_border, 0.28);
  color: @minga_text;
}}
button.minga-structured-list-footer-action:hover {{ background-color: alpha(@minga_text, 0.10); }}
button.minga-structured-list-footer-action:disabled {{
  opacity: 0.45;
  background-color: alpha(@minga_text, 0.03);
}}
.minga-structured-list-empty {{ padding: {lg}px {xl}px; }}
.minga-structured-list-empty-title {{ font-size: {emphasis}px; font-weight: 600; color: @minga_text; }}
.minga-structured-list-empty-why {{ font-size: {body}px; color: @minga_text_muted; }}
.minga-structured-list-setup button.minga-structured-list-row {{
  min-height: {pill_height}px;
  margin-top: {setup_gap}px;
  padding: 0 {md}px;
  color: @minga_text;
}}
.minga-structured-list-setup button.minga-structured-list-row.minga-structured-list-selected,
.minga-file-tree-empty button.minga-structured-list-row.minga-structured-list-selected {{
  background-color: alpha(@minga_focus, 0.12);
  box-shadow: inset {edge}px 0 @minga_focus;
}}
.minga-structured-list-setup .minga-structured-list-key {{ min-width: {xl}px; color: @minga_text; }}
.minga-structured-list-sidebar {{
    background-color: @minga_surface_bar;
    box-shadow: inset -{pixel}px 0 @minga_border;
}}
.minga-structured-list-sidebar .minga-structured-list-header {{
    min-height: {sidebar_header_height}px;
    padding: 0 {sm}px 0 {lg}px;
    background-color: @minga_surface_bar;
    box-shadow: inset 0 -{pixel}px alpha(@minga_border, 0.35);
}}
.minga-structured-list-sidebar.minga-structured-list-focused:not(:backdrop) .minga-structured-list-header,
.minga-structured-list-sidebar.minga-structured-list-native-focus:not(:backdrop) .minga-structured-list-header {{
    background-color: mix(@minga_surface, @minga_surface_bar, {sidebar_header_tint});
    box-shadow: inset 0 -{sidebar_header_focus}px @minga_focus;
}}
.minga-structured-list-extension-sidebar.minga-structured-list-focused:not(:backdrop) .minga-structured-list-header,
.minga-structured-list-extension-sidebar.minga-structured-list-native-focus:not(:backdrop) .minga-structured-list-header {{
    box-shadow: inset 0 -{sidebar_header_focus}px @minga_minga;
}}
.minga-structured-list-header button.minga-structured-list-header-icon {{
    min-width: 24px;
    min-height: 28px;
    padding: 0;
    border: none;
    border-radius: {sm_radius}px;
    background-color: transparent;
    color: @minga_text_muted;
}}
.minga-structured-list-header button.minga-structured-list-header-icon:hover {{
    background-color: alpha(@minga_text, 0.08);
    color: @minga_text;
}}
.minga-structured-list-header button.minga-structured-list-header-icon.minga-structured-list-pill-active {{
    color: @minga_focus;
}}
.minga-structured-list-header-icon image,
.minga-structured-list-header-project {{ -gtk-icon-size: {body}px; }}
.minga-structured-list-header-project {{ color: @minga_focus; }}
.minga-sidebar-divider {{ background-color: transparent; }}
.minga-sidebar-divider:hover {{ box-shadow: inset -{pixel}px 0 @minga_focus; }}
.minga-structured-list-strip {{
    background-color: @minga_surface;
    box-shadow: inset 0 {pixel}px @minga_border;
    padding: 0 {sm}px;
}}
button.minga-structured-list-strip-pill {{
    background-color: alpha(@minga_text, {chip_fill});
    border-radius: {sm_radius}px;
    padding: {hairline}px {md}px;
    min-height: 20px;
}}
button.minga-structured-list-strip-pill:hover {{ background-color: alpha(@minga_text, 0.14); }}
.minga-structured-list-section-header {{ opacity: 0.72; font-weight: 600; }}
button.minga-structured-list-chevron {{
    min-width: 18px;
    min-height: 18px;
    padding: 0;
    background: transparent;
    color: @minga_text_muted;
}}
button.minga-structured-list-row-action {{
    min-width: 22px;
    min-height: 24px;
    padding: 0 {xs}px;
    border-radius: {sm_radius}px;
    background: transparent;
    color: @minga_text_muted;
}}
button.minga-structured-list-row-action:hover {{ background-color: alpha(@minga_text, 0.08); color: @minga_text; }}
.minga-structured-list-extension-tabs {{
    padding: 0 {lg}px;
    box-shadow: inset 0 -{pixel}px alpha(@minga_border, 0.35);
}}
.minga-structured-list-extension-tabs button.minga-structured-list-pill {{
    min-height: 28px;
    padding: 0 {xs}px;
    border: none;
    border-radius: 0;
    color: @minga_text_muted;
    background-color: transparent;
}}
.minga-structured-list-extension-tabs button.minga-structured-list-pill:hover {{
    background-color: alpha(@minga_text, 0.08);
}}
.minga-structured-list-extension-tabs button.minga-structured-list-pill-active {{
    color: @minga_text;
    font-weight: 600;
    box-shadow: inset 0 -{hairline}px alpha(@minga_text, 0.65);
}}
.minga-structured-list-extension-row {{
    margin: 0 {xs}px;
    border-radius: {radius_md}px;
}}
.minga-structured-list-extension-row button.minga-structured-list-row {{
    padding: {sm}px {md}px;
    border-radius: {radius_md}px;
}}
.minga-structured-list-extension-row .minga-structured-list-row-subtitle,
.minga-structured-list-extension-row .minga-structured-list-meta {{
    font-size: {small}px;
}}
.minga-structured-list-extension-row.minga-structured-list-tinted.minga-structured-list-tone-warning {{
    background-color: alpha(@minga_needs_you, {tint_fill});
    box-shadow: inset {edge}px 0 @minga_needs_you;
}}
.minga-structured-list-extension-row.minga-structured-list-tinted.minga-structured-list-tone-warning.minga-structured-list-selected {{
    box-shadow: inset {edge}px 0 @minga_needs_you, inset 0 0 0 {pixel}px alpha(@minga_focus, 0.65);
}}
.minga-structured-list-extension-actions {{
    padding: {hairline}px {md}px {sm}px {lg}px;
}}
.minga-structured-list-extension-actions button.minga-structured-list-row-action {{
    min-height: 22px;
    margin: 0;
    padding: 0 {md}px;
    font-size: {body}px;
    border-radius: {radius_md}px;
    background: alpha(@minga_text, 0.06);
    border: {pixel}px solid alpha(@minga_border, 0.28);
    color: @minga_text;
}}
.minga-structured-list-extension-actions button.minga-structured-list-row-action.minga-structured-list-tone-success {{
    background: alpha(@minga_done, 0.16);
    border-color: alpha(@minga_done, 0.36);
    color: @minga_done;
}}
.minga-structured-list-extension-actions button.minga-structured-list-row-action.minga-structured-list-tone-error {{
    background: alpha(@minga_failure, 0.08);
    border-color: alpha(@minga_failure, 0.28);
    color: @minga_failure;
}}
.minga-structured-list-extension-actions button.minga-structured-list-row-action:hover {{
    background-color: alpha(@minga_text, 0.12);
}}
.minga-structured-list-extension-actions button.minga-structured-list-row-action.minga-structured-list-tone-success:hover {{
    background-color: alpha(@minga_done, 0.24);
}}
.minga-structured-list-extension-actions button.minga-structured-list-row-action.minga-structured-list-tone-error:hover {{
    background-color: alpha(@minga_failure, 0.16);
}}
.minga-structured-list-inline-key {{ font-family: monospace; font-size: {small}px; font-weight: 600; color: @minga_text_muted; }}
.minga-structured-list-inline-hint,
.minga-structured-list-inline-hint .minga-structured-list-key,
.minga-structured-list-keyed .minga-structured-list-row-subtitle,
.minga-structured-list-keyed .minga-structured-list-meta,
.minga-structured-list-keyed .minga-structured-list-inline-key {{ color: @minga_text; }}
.minga-structured-list-keyed button.minga-structured-list-row-action:not(:disabled) {{
  color: @minga_text;
  background-color: alpha(@minga_focus, 0.08);
  border-color: alpha(@minga_focus, 0.36);
  font-size: {body}px;
  padding: 0 {md}px;
}}
.minga-structured-list-keyed button.minga-structured-list-row-action:not(:disabled):hover {{
  background-color: alpha(@minga_focus, 0.14);
}}
.minga-structured-list-codebox {{
    margin-top: {xs}px;
    background-color: shade(@minga_surface_bar, 0.96);
    border-radius: {radius_md}px;
    padding: {sm}px {md}px;
    font-family: monospace;
    font-size: {small}px;
    color: @minga_text;
}}
.minga-structured-list-query {{
    margin: {sm}px {lg}px {xs}px {lg}px;
    padding: 0 {md}px;
    min-height: 28px;
    border-radius: {radius_md}px;
    background-color: shade(@minga_surface_bar, 0.94);
    border: {pixel}px solid alpha(@minga_border, 0.35);
}}
.minga-structured-list-query.minga-structured-list-query-focused {{
    border-color: @minga_focus;
}}
.minga-structured-list-query-entry {{
    background: transparent;
    border: none;
    box-shadow: none;
    font-size: {body}px;
    color: @minga_text;
}}
button.minga-structured-list-banner {{
    margin: {sm}px {md}px 0 {md}px;
    padding: {sm}px {md}px;
    border-radius: {radius_md}px;
    background-color: alpha(@minga_needs_you, 0.09);
    border: {pixel}px solid alpha(@minga_needs_you, 0.32);
    font-size: {small}px;
    color: @minga_text;
}}
.minga-structured-list-banner-action {{ color: @minga_needs_you; font-weight: 600; }}
button.minga-agent-peek-footer {{
    margin: {sm}px 0 {lg}px;
    padding: {md}px {lg}px;
    background-color: @minga_surface_bar;
    border-color: alpha(@minga_border, 0.35);
    font-size: {body}px;
}}
button.minga-agent-peek-footer .minga-structured-list-banner-action {{ color: @minga_focus; }}
button.minga-agent-peek-footer:hover {{ background-color: @minga_surface_raised; }}
.minga-structured-list-sparkline.minga-structured-list-tone-success {{ color: @minga_done; }}
.minga-structured-list-sparkline.minga-structured-list-tone-warning {{ color: @minga_warning; }}
.minga-structured-list-sparkline.minga-structured-list-tone-error {{ color: @minga_failure; }}
.minga-structured-list-tone-success {{ color: @minga_done; }}
.minga-structured-list-tone-accent {{ color: @minga_focus; }}
.minga-structured-list-tone-muted {{ color: @minga_text_muted; }}
",
        header_height = drawer::HEADER_HEIGHT_PX,
        header_fill = drawer::FILL_HEADER,
        footer_height = drawer::ROW_HEIGHT_PX,
        row_gap = drawer::ROW_GAP_PX,
        row_height = drawer::ROW_HEIGHT_PX.saturating_sub(2 * sm),
        row_fill = drawer::FILL_ROW,
        selected_fill = drawer::FILL_SELECTED,
        tint_fill = drawer::FILL_TINT,
        edge = drawer::SELECTION_EDGE_WIDTH_PX,
        icon_width = drawer::ICON_WIDTH_PX,
        pill_height = drawer::PILL_HEIGHT_PX,
        setup_gap = spacing::XXL - drawer::ROW_GAP_PX,
        pill_side = drawer::PILL_SIDE_PX,
        pill_radius = radius::MD,
        sm_radius = radius::SM,
        md_radius = radius::MD,
        md = spacing::MD,
        trace_bottom = spacing::MD + hairline,
        trace_left = xl + drawer::ICON_WIDTH_PX + lg,
        mono_pitch = drawer::MONO_LINE_HEIGHT_PX,
        chip_side = drawer::CHIP_SIDE_PX,
        chip_fill = drawer::FILL_CHIP,
    )
}

/// Act menu overlay (`ActMenuOverlay.swift`, `ActMenu_DirectionA.dc.html`, `Mouse_ActMenu.dc.html`).
fn act_menu() -> String {
    let pixel = spacing::PIXEL;
    let hairline = spacing::HAIRLINE;
    let xs = spacing::XS;
    let sm = spacing::SM;
    let md = spacing::MD;
    let lg = spacing::LG;
    let (radius_md, radius_lg) = (radius::MD, radius::LG);
    let small = TypeStep::Small.px();
    let body = TypeStep::Body.px();
    let emphasis = TypeStep::Emphasis.px();
    let title = TypeStep::Title.px();
    let edge_w = metrics::act_menu::EDGE_WIDTH_PX;
    let decision_min_h = metrics::act_menu::DECISION_MIN_HEIGHT_PX;
    let decision_content_min_h = decision_min_h.saturating_sub(2 * md);
    let row_min_h = metrics::act_menu::ROW_MIN_HEIGHT_PX;
    format!(
        "
.minga-act-scrim {{ background-color: transparent; }}

.minga-act-panel {{
  background-color: @minga_surface_raised;
  color: @minga_text;
  border: {pixel}px solid alpha(@minga_border, 0.50);
  border-radius: {radius_lg}px;
  box-shadow: 0 {xs}px {lg}px alpha(shade(@minga_surface_bar, 0.2), 0.35);
}}
.minga-act-panel:backdrop {{
  background-color: @minga_surface;
  color: @minga_text_muted;
  border-color: alpha(@minga_border, 0.35);
  box-shadow: 0 {hairline}px {sm}px alpha(shade(@minga_surface_bar, 0.2), 0.18);
}}

.minga-act-edge {{ min-width: {edge_w}px; }}
.minga-act-role-neutral .minga-act-edge {{ background-color: transparent; }}
.minga-act-role-minga .minga-act-edge {{ background-color: @minga_minga; }}
.minga-act-role-failure .minga-act-edge {{ background-color: @minga_failure; }}
.minga-act-panel:backdrop .minga-act-edge {{ opacity: 0.65; }}

.minga-act-header {{ padding: {lg}px; }}
.minga-act-title {{ font-size: {title}px; font-weight: 600; color: @minga_text; }}
.minga-act-panel:backdrop .minga-act-title {{ color: @minga_text_muted; }}

button.minga-act-filter {{
  min-height: 0;
  padding: {pixel}px {xs}px;
  border-radius: {radius_md}px;
  background-color: transparent;
  color: alpha(@minga_text, 0.72);
  font-size: {small}px;
  font-weight: 500;
}}
button.minga-act-filter.minga-act-filter-active {{ color: @minga_text; }}
button.minga-act-filter:hover {{ background-color: alpha(@minga_text, 0.08); color: @minga_text; }}
button.minga-act-filter:active {{ background-color: alpha(@minga_text, 0.14); }}
.minga-act-panel:backdrop button.minga-act-filter {{ color: @minga_text_muted; }}

.minga-act-rule {{
  background-color: alpha(@minga_border, 0.45);
  min-height: {pixel}px;
  min-width: {pixel}px;
}}
.minga-act-panel:backdrop .minga-act-rule {{ background-color: alpha(@minga_border, 0.28); }}

.minga-act-decision-bar {{ padding: {md}px {lg}px; }}

button.minga-act-decision {{
  min-height: {decision_content_min_h}px;
  padding: {md}px {lg}px;
  border-radius: {radius_md}px;
  background-color: alpha(@minga_text, 0.03);
  border: {pixel}px solid alpha(@minga_border, 0.50);
  color: @minga_text;
}}
button.minga-act-decision.minga-act-decision-compact {{
  min-height: {row_min_h}px;
  padding: {sm}px {lg}px;
}}
button.minga-act-decision:hover {{ background-color: alpha(@minga_text, 0.07); }}
button.minga-act-decision:active {{ background-color: alpha(@minga_text, 0.12); }}

.minga-act-role-neutral button.minga-act-decision.minga-act-selected {{
  background-color: alpha(@minga_border, 0.08);
  border-color: alpha(@minga_border, 0.65);
}}
.minga-act-role-minga button.minga-act-decision.minga-act-selected {{
  background-color: alpha(@minga_minga, 0.08);
  border-color: alpha(@minga_minga, 0.65);
}}
.minga-act-role-failure button.minga-act-decision.minga-act-selected {{
  background-color: alpha(@minga_failure, 0.08);
  border-color: alpha(@minga_failure, 0.65);
}}
.minga-act-panel:backdrop button.minga-act-decision.minga-act-selected {{
  background-color: alpha(@minga_text, 0.08);
  border-color: alpha(@minga_border, 0.45);
}}

.minga-act-section-wrap {{ padding: {sm}px {lg}px {xs}px {lg}px; }}
.minga-act-section {{ font-size: {small}px; font-weight: 600; color: @minga_text; }}
.minga-act-panel:backdrop .minga-act-section {{ color: @minga_text_muted; }}

.minga-act-list {{ padding-bottom: {xs}px; }}

button.minga-act-row {{
  min-height: {row_min_h}px;
  padding: {sm}px {lg}px;
  border-radius: 0;
  background-color: transparent;
  color: @minga_text;
}}
button.minga-act-row:hover {{ background-color: alpha(@minga_text, 0.06); }}
button.minga-act-row:active {{ background-color: alpha(@minga_text, 0.12); }}

.minga-act-role-neutral button.minga-act-row.minga-act-selected {{ background-color: alpha(@minga_border, 0.08); }}
.minga-act-role-minga button.minga-act-row.minga-act-selected {{ background-color: alpha(@minga_minga, 0.08); }}
.minga-act-role-failure button.minga-act-row.minga-act-selected {{ background-color: alpha(@minga_failure, 0.08); }}
.minga-act-panel:backdrop button.minga-act-row.minga-act-selected {{ background-color: alpha(@minga_text, 0.08); }}

button.minga-act-decision:disabled,
button.minga-act-row:disabled {{
  opacity: 0.42;
  background-color: transparent;
}}
button.minga-act-decision:disabled label,
button.minga-act-row:disabled label {{ color: inherit; }}

.minga-act-key {{ font-size: {small}px; font-weight: 600; color: @minga_text; }}
.minga-act-decision-label {{ font-size: {emphasis}px; font-weight: 600; color: @minga_text; }}
.minga-act-row-label {{ font-size: {emphasis}px; font-weight: 500; color: @minga_text; }}
.minga-act-detail {{ font-size: {body}px; color: @minga_text; }}
.minga-act-shortcut {{ font-size: {small}px; font-weight: 600; color: @minga_text; }}
.minga-act-panel:backdrop .minga-act-key,
.minga-act-panel:backdrop .minga-act-decision-label,
.minga-act-panel:backdrop .minga-act-row-label,
.minga-act-panel:backdrop .minga-act-detail,
.minga-act-panel:backdrop .minga-act-shortcut {{ color: @minga_text_muted; }}

.minga-act-empty {{ padding: {lg}px; font-size: {body}px; color: @minga_text_muted; }}
"
    )
}

fn picker() -> String {
    let (hairline, xs, sm, md, lg, xl, xxl, panel) = (
        spacing::HAIRLINE,
        spacing::XS,
        spacing::SM,
        spacing::MD,
        spacing::LG,
        spacing::XL,
        spacing::XXL,
        spacing::PANEL,
    );
    let (radius_accent, radius_sm, radius_md) = (radius::ACCENT, radius::SM, radius::MD);
    let row_h = metrics::ROW_PITCH + xs;
    let stacked_h = row_h + xxl;
    let stacked_content_h = stacked_h.saturating_sub(2 * xs);
    let drawer_header_h = metrics::list_drawer::HEADER_HEIGHT_PX;
    let drawer_row_h = metrics::list_drawer::ROW_HEIGHT_PX;
    let pill_h = metrics::list_drawer::PILL_HEIGHT_PX;
    let pill_side = metrics::list_drawer::PILL_SIDE_PX;
    let edge_w = metrics::list_drawer::SELECTION_EDGE_WIDTH_PX;
    let emphasis = TypeStep::Emphasis.px();
    let body = TypeStep::Body.px();
    let small = TypeStep::Small.px();
    format!(
        "
.minga-picker-surface {{
  opacity: 0;
  transition: opacity 100ms ease-in-out;
}}
.minga-picker-surface.minga-picker-open {{ opacity: 1; }}
.minga-picker-surface.minga-picker-instant {{ transition: none; }}

.minga-picker-popup {{
  background-color: @minga_surface;
  color: @minga_text;
  border: 1px solid alpha(@minga_border, 0.55);
  border-radius: {radius_md}px;
  box-shadow: 0 6px 14px alpha(shade(@minga_surface_bar, 0.2), 0.48);
}}
.minga-picker-popup.minga-picker-empty-panel {{ box-shadow: none; }}
.minga-picker-popup:backdrop {{
  background-color: @minga_surface;
  border-color: alpha(@minga_border, 0.25);
}}

.minga-picker-switcher {{
  background-color: @minga_surface_raised;
  color: @minga_text;
  border-top: 1px solid @minga_border;
}}
.minga-picker-switcher:backdrop {{
  background-color: @minga_surface;
  border-top-color: alpha(@minga_border, 0.45);
}}
.minga-picker-switcher-header {{
  min-height: {drawer_header_h}px;
  padding: 0 {xl}px;
  background-color: alpha(@minga_text, 0.045);
}}
.minga-picker-switcher-title {{
  font-size: {emphasis}px;
  font-weight: 600;
  color: @minga_focus;
}}
.minga-picker-switcher:backdrop .minga-picker-switcher-title {{ color: @minga_text_muted; }}
.minga-picker-switcher-count {{ font-size: {body}px; color: @minga_text_muted; }}

.minga-picker-hint-pill {{
  min-height: {pill_h}px;
  padding: 0 {pill_side}px;
  border-radius: {radius_md}px;
  background-color: alpha(@minga_text, 0.08);
  color: @minga_text;
}}
.minga-picker-switcher:backdrop .minga-picker-hint-pill {{
  background-color: alpha(@minga_text, 0.05);
  color: @minga_text_muted;
}}
.minga-picker-hint-key {{
  color: @minga_focus;
  font-size: {small}px;
  font-weight: 600;
}}
.minga-picker-hint-label {{ font-size: {body}px; color: @minga_text; }}
.minga-picker-switcher:backdrop .minga-picker-hint-label {{ color: @minga_text_muted; }}

.minga-picker-search-bar {{
  min-height: 34px;
  padding: 0 {lg}px;
  background-color: @minga_surface_bar;
}}
.minga-picker-header-sep {{
  background-color: alpha(@minga_border, 0.28);
  min-width: 1px;
  min-height: 14px;
}}
.minga-picker-footer {{
  min-height: 26px;
  padding: 0 {lg}px;
  background-color: @minga_surface_bar;
  border-top: 1px solid alpha(@minga_border, 0.28);
}}
.minga-picker-footer-key {{
  font-size: {small}px;
  font-weight: 500;
  color: @minga_focus;
}}
.minga-picker-footer-word {{
  font-size: {small}px;
  color: @minga_text_muted;
}}
.minga-picker-search-icon {{ color: alpha(@minga_text, 0.4); }}
.minga-picker-surface:backdrop .minga-picker-search-icon {{ color: alpha(@minga_text_muted, 0.5); }}

entry.minga-picker-query {{
  min-height: 22px;
  padding: 0;
  border: none;
  border-radius: 0;
  background-color: transparent;
  color: @minga_text;
  caret-color: @minga_focus;
  font-family: monospace;
  font-size: {emphasis}px;
}}
entry.minga-picker-query:focus-within {{
  border-color: transparent;
  outline: none;
}}
entry.minga-picker-query:backdrop {{ color: @minga_text_muted; }}
entry.minga-picker-query text {{ color: inherit; min-height: 22px; }}
entry.minga-picker-query text placeholder {{ color: @minga_text_muted; }}
entry.minga-picker-query text selection {{
  background-color: alpha(@minga_focus, 0.35);
  color: @minga_text;
}}

.minga-picker-list-title {{
  min-height: 22px;
  font-size: {body}px;
  font-weight: 600;
  color: @minga_text_muted;
}}
.minga-picker-surface:backdrop .minga-picker-list-title {{ color: @minga_text_muted; }}

.minga-picker-mode-prefix {{
  padding: {hairline}px {sm}px;
  border-radius: {radius_sm}px;
  background-color: alpha(@minga_focus, 0.14);
  color: @minga_focus;
  font-size: {body}px;
}}
.minga-picker-surface:backdrop .minga-picker-mode-prefix {{
  background-color: alpha(@minga_text, 0.08);
  color: @minga_text_muted;
}}
.minga-picker-count {{ font-size: {body}px; color: @minga_text_muted; }}
.minga-picker-hints {{ font-size: {body}px; color: @minga_text_muted; }}
.minga-picker-divider {{ background-color: alpha(@minga_border, 0.3); min-height: 1px; }}

.minga-picker-popup .minga-picker-list {{ padding: {xs}px 0; }}
.minga-picker-switcher .minga-picker-list-wrap {{ padding-top: {sm}px; }}
.minga-picker-list {{ background-color: transparent; }}

.minga-picker-list row.minga-picker-section {{
  min-height: 24px;
  padding: 8px {lg}px 4px {lg}px;
  border-radius: 0;
  background-color: transparent;
  color: @minga_text_muted;
  font-size: {small}px;
  font-weight: 600;
  letter-spacing: 0.8px;
}}
.minga-picker-section-rule {{
  background-color: alpha(@minga_border, 0.28);
  min-height: 1px;
}}
.minga-picker-switcher .minga-picker-list row.minga-picker-section {{
  min-height: 28px;
  padding: {sm}px {xl}px {xs}px {xl}px;
  letter-spacing: normal;
}}
.minga-picker-list row.minga-picker-subgroup {{
  min-height: {row_h}px;
  padding: {xs}px {lg}px {xs}px {panel}px;
  border-radius: 0;
  background-color: transparent;
  color: @minga_text_muted;
  font-size: {small}px;
  font-weight: 400;
}}
.minga-picker-switcher .minga-picker-list row.minga-picker-subgroup {{
  padding: {xs}px {xl}px {xs}px {xl}px;
}}
.minga-picker-list row.minga-picker-section:hover,
.minga-picker-list row.minga-picker-subgroup:hover,
.minga-picker-list row.minga-picker-group-notice:hover {{
  background-color: transparent;
}}
.minga-picker-list row.minga-picker-group-notice {{
  min-height: 28px;
  padding: {xs}px {lg}px;
  border-radius: 0;
  background-color: transparent;
}}
.minga-picker-list row.minga-picker-row.minga-picker-row-disabled {{
  opacity: 0.62;
}}

.minga-picker-list row.minga-picker-row {{
  min-height: 25px;
  margin: 0;
  padding: 0 {lg}px 0 0;
  border-radius: 0;
  color: @minga_text;
}}
.minga-picker-list row.minga-picker-row.minga-picker-row-stacked {{
  min-height: {stacked_content_h}px;
  padding: {xs}px {md}px;
}}
.minga-picker-list row.minga-picker-row.minga-picker-row-columns.minga-picker-row-stacked {{
  padding: {xs}px {lg}px {xs}px 0;
}}
.minga-picker-list row.minga-picker-row:hover {{ background-color: alpha(@minga_text, 0.04); }}
.minga-picker-list row.minga-picker-row.minga-picker-row-selected {{
  background-color: alpha(@minga_focus, 0.12);
  color: @minga_text;
}}
.minga-picker-list row.minga-picker-row.minga-picker-row-next-step.minga-picker-row-selected {{
  background-color: alpha(@minga_focus, 0.16);
  color: @minga_text;
}}

.minga-picker-switcher .minga-picker-list row.minga-picker-row {{
  min-height: {drawer_row_h}px;
  margin: 0 0 {hairline}px 0;
  padding: 0 {xl}px 0 0;
  border-radius: 0;
  background-color: alpha(@minga_text, 0.035);
}}
.minga-picker-switcher .minga-picker-list row.minga-picker-row:hover {{
  background-color: alpha(@minga_text, 0.07);
}}
.minga-picker-switcher .minga-picker-list row.minga-picker-row.minga-picker-row-selected {{
  background-color: alpha(@minga_focus, 0.25);
  color: @minga_text;
}}
.minga-picker-surface:backdrop .minga-picker-list row.minga-picker-row {{
  color: @minga_text_muted;
}}
.minga-picker-surface:backdrop .minga-picker-list row.minga-picker-row:hover {{
  background-color: alpha(@minga_text, 0.04);
}}
.minga-picker-surface:backdrop .minga-picker-list row.minga-picker-row.minga-picker-row-selected {{
  background-color: alpha(@minga_text, 0.12);
  color: @minga_text_muted;
}}

.minga-picker-edge {{
  min-width: {edge_w}px;
  background-color: transparent;
}}
.minga-picker-edge.minga-picker-edge-active {{
  background-color: @minga_focus;
  border-radius: {radius_accent}px;
}}
.minga-picker-surface:backdrop .minga-picker-edge.minga-picker-edge-active {{
  background-color: @minga_text_muted;
}}

.minga-picker-active-dot {{ color: @minga_focus; }}
.minga-picker-surface:backdrop .minga-picker-active-dot {{ color: @minga_text_muted; }}

.minga-picker-desc {{ color: @minga_text_muted; }}
.minga-picker-value-rail {{
  color: @minga_info;
  font-feature-settings: \"tnum\";
}}
.minga-picker-tabular-rail {{
  font-feature-settings: \"tnum\";
}}
.minga-picker-list row.minga-picker-row.minga-picker-row-selected .minga-picker-desc {{
  color: alpha(@minga_text, 0.80);
}}
.minga-picker-surface:backdrop .minga-picker-list row.minga-picker-row.minga-picker-row-selected .minga-picker-desc {{
  color: alpha(@minga_text_muted, 0.78);
}}

.minga-picker-annotation {{
  padding: {hairline}px {sm}px;
  border-radius: {radius_sm}px;
  background-color: alpha(@minga_text, 0.08);
  color: @minga_text_muted;
}}
.minga-picker-annotation.minga-picker-annotation-inline {{
  padding: 0;
  border-radius: 0;
  background-color: transparent;
  color: @minga_focus;
  font-weight: 500;
}}
.minga-picker-annotation.minga-picker-annotation-step {{
  background-color: transparent;
  color: @minga_text;
}}
.minga-picker-list row.minga-picker-row.minga-picker-row-selected .minga-picker-annotation {{
  background-color: alpha(@minga_text, 0.10);
  color: alpha(@minga_text, 0.78);
}}
.minga-picker-surface:backdrop .minga-picker-list row.minga-picker-row .minga-picker-annotation {{
  color: @minga_text_muted;
}}

.minga-picker-chip {{
  padding: {hairline}px {sm}px;
  border-radius: 999px;
  font-size: {body}px;
  font-feature-settings: \"tnum\";
}}
.minga-picker-chip.minga-picker-tone-ready {{
  color: @minga_done;
  background-color: alpha(@minga_done, 0.12);
}}
.minga-picker-chip.minga-picker-tone-warn {{
  color: @minga_warning;
  background-color: alpha(@minga_warning, 0.12);
}}
.minga-picker-chip.minga-picker-tone-error {{
  color: @minga_failure;
  background-color: alpha(@minga_failure, 0.12);
}}
.minga-picker-chip.minga-picker-tone-checking,
.minga-picker-chip.minga-picker-tone-neutral {{
  color: @minga_text_muted;
  background-color: alpha(@minga_text_muted, 0.12);
}}
.minga-picker-surface:backdrop .minga-picker-chip {{ opacity: 0.78; }}

.minga-picker-status-box {{ min-height: 48px; padding: {md}px {lg}px; }}
.minga-picker-status-loading {{ font-size: {emphasis}px; color: alpha(@minga_text, 0.8); }}
.minga-picker-status-error {{ font-size: {emphasis}px; color: @minga_failure; }}
.minga-picker-status-empty {{ font-size: {emphasis}px; color: @minga_text_muted; }}

.minga-picker-empty-header {{ padding: {panel}px {lg}px {xxl}px {lg}px; }}
.minga-picker-switcher .minga-picker-empty-header {{ padding: {panel}px {xl}px {xxl}px {xl}px; }}
.minga-picker-empty-title {{ font-size: {emphasis}px; font-weight: 600; color: @minga_text; }}
.minga-picker-empty-why {{ font-size: {body}px; color: @minga_text_muted; }}
.minga-picker-surface:backdrop .minga-picker-empty-title {{ color: @minga_text_muted; }}

.minga-picker-preview {{ background-color: @minga_surface; padding: {md}px; }}
.minga-picker-preview-line {{ font-size: {small}px; color: @minga_text; }}
.minga-picker-surface:backdrop .minga-picker-preview-line {{ color: @minga_text_muted; }}
"
    )
}

fn popover_card() -> String {
    let (lg, md, sm, xs, hairline) = (
        spacing::LG,
        spacing::MD,
        spacing::SM,
        spacing::XS,
        spacing::HAIRLINE,
    );
    let (card_radius, btn_radius) = (radius::LG, radius::SM);
    format!(
        "
.minga-popover-card {{
  padding: {md}px {lg}px;
  color: @minga_text;
  background-color: @minga_surface_raised;
  border: 1px solid alpha(@minga_border, 0.55);
  border-radius: {card_radius}px;
  box-shadow: 0 4px 14px alpha(@minga_surface, 0.55);
}}
.minga-popover-card.minga-popover-no-shadow {{
  box-shadow: none;
}}
.minga-popover-card.minga-popover-focused {{
  border: 2px solid alpha(@minga_focus, 0.8);
}}
.minga-popover-header {{
  padding-bottom: {xs}px;
}}
.minga-popover-title {{
  font-weight: 600;
  color: @minga_text;
}}
.minga-popover-subtitle {{
  color: @minga_text_muted;
}}
.minga-popover-badge {{
  color: @minga_text_muted;
  padding: {hairline}px {xs}px;
  border-radius: {btn_radius}px;
  background-color: alpha(@minga_border, 0.25);
}}
.minga-popover-code-header {{
  color: @minga_text_muted;
  padding-top: {xs}px;
}}
.minga-popover-code {{
  padding: {xs}px {md}px;
  border-radius: {btn_radius}px;
  background-color: alpha(@minga_surface, 0.65);
}}
.minga-popover-blockquote {{
  border-left: 3px solid @minga_border;
  padding-left: {md}px;
  color: @minga_text_muted;
}}
.minga-popover-rule {{
  min-height: 1px;
  background-color: alpha(@minga_border, 0.45);
  margin: {xs}px 0;
}}
.minga-popover-table-header {{
  font-weight: 600;
  border-bottom: 1px solid alpha(@minga_border, 0.45);
  padding: {xs}px 0;
}}
.minga-popover-table-row {{
  padding: {hairline}px 0;
}}
.minga-popover-block-selected {{
  background-color: alpha(@minga_focus, 0.16);
  border-radius: {btn_radius}px;
}}
.minga-popover-progress trough {{
  min-height: 6px;
  border-radius: {btn_radius}px;
  background: alpha(@minga_border, 0.35);
  border: none;
  box-shadow: none;
}}
.minga-popover-progress progress {{
  min-width: 0;
  min-height: 6px;
  border-radius: {btn_radius}px;
  background: @minga_focus;
  border: none;
  box-shadow: none;
}}
.minga-popover-footer {{
  padding-top: {sm}px;
}}
button.minga-popover-action {{
  padding: {hairline}px {xs}px;
  border-radius: {btn_radius}px;
  color: @minga_focus;
}}
button.minga-popover-action:not(:disabled):hover {{
  background-color: alpha(@minga_focus, 0.14);
}}
button.minga-popover-action:disabled {{
  background-color: transparent;
  color: @minga_text_muted;
}}
button.minga-popover-action:disabled label {{
  color: inherit;
}}
.minga-popover-action-key {{
  color: @minga_text_muted;
}}
button.minga-popover-link {{
  color: @minga_focus;
  text-decoration: underline;
}}
button.minga-popover-link.minga-popover-link-selected {{
  background-color: alpha(@minga_focus, 0.22);
  border-radius: {btn_radius}px;
  font-weight: 600;
}}
.minga-italic {{ font-style: italic; }}
.minga-underline {{ text-decoration: underline; }}
.minga-tone-none {{ color: @minga_text; }}
.minga-tone-accent {{ color: @minga_focus; }}
.minga-tone-muted {{ color: @minga_text_muted; }}
.minga-tone-error {{ color: @minga_failure; }}
.minga-tone-warning {{ color: @minga_warning; }}
.minga-tone-info {{ color: @minga_info; }}
.minga-tone-hint {{ color: @minga_info; }}
.minga-tone-done {{ color: @minga_done; }}
.minga-tone-minga {{ color: @minga_minga; }}
.minga-tone-syntax-keyword {{ color: @minga_minga; }}
.minga-tone-syntax-function {{ color: @minga_info; }}
.minga-tone-syntax-type {{ color: @minga_warning; }}
.minga-tone-syntax-string {{ color: @minga_done; }}
.minga-tone-syntax-number {{ color: @minga_needs_you; }}
.minga-tone-syntax-comment {{ color: @minga_text_muted; }}
.minga-tone-syntax-operator {{ color: @minga_text; }}
.minga-tone-syntax-constant {{ color: @minga_needs_you; }}
.minga-tone-syntax-variable {{ color: @minga_text; }}
.minga-tone-syntax-punctuation {{ color: @minga_text_muted; }}
.minga-tone-syntax-attribute {{ color: @minga_waiting; }}
.minga-tone-syntax-module {{ color: @minga_group; }}
"
    )
}

/// Home Hub (`*home*`, `Chrome_Home.dc.html`, `docs/design/anatomy.md`).
/// Uses shipping theme role variables only: plain `surface` card body with `border` hairline, `surface_bar` headers/footers/composer, `text_muted` secondary and shortcut copy, and zero literal colours.
fn home() -> String {
    let card_r = home::CARD_RADIUS_PX;
    let row_r = home::ROW_RADIUS_PX;
    let btn_r = radius::MD;
    let tag_r = radius::SM;
    let badge_h = home::BADGE_HEIGHT_PX;
    let hdr_h = home::CARD_HEADER_HEIGHT_PX;
    let ftr_h = home::CARD_FOOTER_HEIGHT_PX;
    let row_well = home::ROW_WELL_SIZE_PX;
    let hero_well = home::HERO_WELL_SIZE_PX;
    let bar_w = home::LEADING_BAR_WIDTH_PX;
    let send_sz = home::COMPOSER_SEND_SIZE_PX;
    let target_h = home::COMPOSER_TARGET_HEIGHT_PX;
    let act_h = home::ACTION_HEIGHT_PX;
    let pad_t = home::COMPOSER_PAD_TOP_PX;
    let pad_r = home::COMPOSER_PAD_RIGHT_PX;
    let pad_b = home::COMPOSER_PAD_BOTTOM_PX;
    let pad_l = home::COMPOSER_PAD_LEFT_PX;
    let ctrl_t = home::COMPOSER_CONTROLS_PAD_TOP_PX;
    let ctrl_h = home::COMPOSER_CONTROLS_PAD_H_PX;
    let ctrl_b = home::COMPOSER_CONTROLS_PAD_BOTTOM_PX;
    let jump_w = home::JUMP_KEY_MIN_WIDTH_PX;
    let outer_t = home::OUTER_PAD_TOP_PX;
    let outer_h = home::OUTER_PAD_H_PX;
    let outer_b = home::OUTER_PAD_BOTTOM_PX;
    let sm = spacing::SM;
    let md = spacing::MD;
    let lg = spacing::LG;
    let xl = spacing::XL;
    let xs = spacing::XS;
    let hairline = spacing::HAIRLINE;
    let small = TypeStep::Small.px();
    let body = TypeStep::Body.px();
    let emphasis = TypeStep::Emphasis.px();
    let title = TypeStep::Title.px();
    let illustration = TypeStep::Illustration.px();
    let wordmark = home::WORDMARK_SIZE_PX;
    let chats_min_h = home::CHATS_MIN_HEIGHT_PX;
    let line_h = home::COMPOSER_LINE_HEIGHT_PX;
    format!(
        "
.minga-home-surface {{
  background-color: @minga_surface;
  color: @minga_text;
}}
.minga-home-content {{
  padding: {outer_t}px {outer_h}px {outer_b}px {outer_h}px;
}}
.minga-home-wordmark {{
  font-style: italic;
  font-size: {wordmark}px;
  color: @minga_text;
}}
.minga-home-hero-well {{
  min-width: {hero_well}px;
  min-height: {hero_well}px;
  border-radius: {btn_r}px;
  background-color: alpha(@minga_text, 0.055);
  border: 1px solid alpha(@minga_border, 0.28);
  color: @minga_text_muted;
}}
.minga-home-project-title {{
  font-size: {illustration}px;
  font-weight: 700;
  color: @minga_text;
}}
.minga-home-path {{
  font-family: monospace;
  font-size: {body}px;
  color: @minga_text_muted;
}}
.minga-home-outside-path {{
  font-family: monospace;
  font-size: {emphasis}px;
  color: @minga_text_muted;
}}
.minga-home-folder-note {{
  font-size: {body}px;
  color: @minga_text_muted;
}}
.minga-home-header-meta {{
  font-size: {small}px;
  color: @minga_text_muted;
}}

/* Option A + Style 3 composer card */
.minga-home-composer {{
  border-radius: {card_r}px;
  background-color: @minga_surface_bar;
  border: 1px solid alpha(@minga_border, 0.50);
}}
.minga-home-composer.minga-home-composer-focused {{
  border-color: alpha(@minga_focus, 0.80);
  box-shadow: 0 0 0 {bar_w}px alpha(@minga_focus, 0.14);
}}
.minga-home-composer.minga-home-composer-focused:backdrop {{
  border-color: alpha(@minga_border, 0.50);
  box-shadow: none;
}}
.minga-home-composer-input-wrap {{
  padding: {pad_t}px {pad_r}px {pad_b}px {pad_l}px;
}}
textview.minga-home-composer-view,
textview.minga-home-composer-view text {{
  background-color: transparent;
  color: @minga_text;
  caret-color: @minga_focus;
  font-size: {title}px;
  line-height: {line_h}px;
}}
textview.minga-home-composer-view:backdrop text {{
  caret-color: @minga_text_muted;
}}
.minga-home-composer-placeholder {{
  font-size: {title}px;
  color: @minga_text_muted;
}}
.minga-home-placeholder-caret-gap {{
  margin-left: {xs}px;
}}
.minga-home-composer-hint-key {{
  font-family: monospace;
  font-size: {small}px;
  font-weight: 600;
  color: @minga_text_muted;
}}
.minga-home-composer-hint-text {{
  font-size: {small}px;
  color: @minga_text_muted;
}}
.minga-home-composer-controls {{
  padding: {ctrl_t}px {ctrl_h}px {ctrl_b}px {ctrl_h}px;
}}
.minga-home-composer-drop-overlay:drop(active) > .minga-home-composer {{
  border-color: @minga_focus;
  box-shadow: 0 0 0 {bar_w}px alpha(@minga_focus, 0.25);
}}
.minga-drop-outline.minga-home-drop-outline {{
  margin: 0;
  border-radius: {card_r}px;
}}
flowbox.minga-home-attachments {{
  padding: 0 {ctrl_h}px {sm}px {ctrl_h}px;
  background-color: transparent;
}}
flowbox.minga-home-attachments flowboxchild {{
  padding: 0;
  background-color: transparent;
}}
.minga-home-attachment-chip {{
  min-height: {target_h}px;
  padding-left: {sm}px;
  padding-right: {hairline}px;
  border-radius: {btn_r}px;
  background-color: @minga_surface;
  border: 1px solid @minga_border;
  color: @minga_text;
  font-size: {body}px;
}}
.minga-home-attachment-icon {{
  color: @minga_text_muted;
}}
.minga-home-attachment-name {{
  font-size: {body}px;
  color: @minga_text;
}}
button.minga-home-attachment-remove {{
  min-width: {send_sz}px;
  min-height: {send_sz}px;
  padding: 0;
  border-radius: 999px;
  background-color: transparent;
  color: @minga_text_muted;
}}
button.minga-home-attachment-remove:hover {{
  background-color: alpha(@minga_text, 0.08);
  color: @minga_text;
}}
.minga-home-drop-refusal {{
  padding: {xs}px {md}px;
  border-radius: {btn_r}px;
  background-color: alpha(@minga_failure, 0.12);
  border: 1px solid alpha(@minga_failure, 0.45);
  color: @minga_failure;
  font-size: {small}px;
}}
.minga-home-target-tag {{
  min-height: {target_h}px;
  padding: 0 {md}px;
  border-radius: {tag_r}px;
  font-size: {body}px;
  font-weight: 500;
  color: @minga_text;
  background-color: alpha(@minga_focus, 0.10);
  border: 1px solid alpha(@minga_focus, 0.32);
}}
.minga-home-target-tag.minga-home-target-scratch {{
  background-color: transparent;
  border: 1px dashed alpha(@minga_border, 0.60);
  color: @minga_text;
}}
menubutton.minga-chat-folder-badge {{
  padding: 0;
}}
.minga-chat-folder-badge > button {{
  min-height: {target_h}px;
  padding: 0 {md}px;
  border-radius: {tag_r}px;
  background-color: transparent;
  border: none;
  color: @minga_focus;
  font-size: {body}px;
  font-weight: 500;
}}
popover.minga-chat-folder-popover-card > contents {{
  min-width: 0;
}}
.minga-chat-folder-badge.minga-home-target-scratch > button {{
  color: @minga_text;
}}
.minga-chat-folder-badge.minga-chat-folder-warning {{
  background-color: alpha(@minga_warning, 0.10);
  border: 1px solid alpha(@minga_warning, 0.45);
}}
.minga-chat-folder-badge.minga-chat-folder-warning > button {{
  color: @minga_warning;
}}
.minga-chat-folder-badge.minga-chat-folder-muted {{
  background-color: transparent;
  border: 1px solid alpha(@minga_border, 0.55);
}}
.minga-chat-folder-badge.minga-chat-folder-muted > button {{
  color: @minga_text_muted;
}}
.minga-chat-folder-badge > button:hover {{
  background-color: alpha(@minga_text, 0.06);
}}
.minga-chat-folder-remote-alert {{
  color: @minga_warning;
}}
.minga-chat-folder-heading {{
  font-weight: 600;
}}
menubutton.minga-composer-changes-btn {{
  padding: 0;
}}
.minga-composer-changes-btn > button {{
  min-height: {target_h}px;
  padding: 0 {md}px;
  border-radius: {btn_r}px;
  background-color: transparent;
  border: 1px solid alpha(@minga_border, 0.34);
  color: @minga_text;
  font-size: {body}px;
  font-weight: 500;
}}
.minga-composer-changes-btn > button:hover {{
  background-color: alpha(@minga_text, 0.08);
}}
popover.minga-chat-changes-popover-card > contents {{
  min-width: 360px;
  padding: 0;
}}
.minga-composer-changes-popover-header {{
  padding: 12px 12px 8px 12px;
}}
.minga-composer-changes-search {{
  margin: 0 12px 10px 12px;
  min-height: 28px;
  border-radius: 6px;
  background-color: @minga_surface_bar;
  border: 1px solid alpha(@minga_border, 0.42);
}}
.minga-composer-changes-list {{
  padding: 6px;
}}
button.minga-composer-changes-row {{
  min-height: 28px;
  padding: 5px 8px;
  border-radius: 4px;
  background-color: transparent;
  background-image: none;
  box-shadow: none;
}}
button.minga-composer-changes-row:hover {{
  background-color: alpha(@minga_text, 0.08);
}}
button.minga-composer-changes-row.minga-composer-changes-row-current {{
  background-color: alpha(@minga_focus, 0.14);
}}
.minga-composer-changes-pill {{
  padding: 2px 6px;
  border-radius: 9999px;
  font-size: 10px;
  font-weight: 600;
}}
.minga-composer-changes-pill-accent {{
  color: @minga_focus;
  background-color: alpha(@minga_focus, 0.12);
}}
.minga-composer-changes-pill-success {{
  color: @minga_done;
  background-color: alpha(@minga_done, 0.12);
}}
.minga-composer-changes-pill-error {{
  color: @minga_failure;
  background-color: alpha(@minga_failure, 0.12);
}}
.minga-composer-changes-pill-warning {{
  color: @minga_warning;
  background-color: alpha(@minga_warning, 0.12);
}}
.minga-composer-changes-pill-muted {{
  color: @minga_text_muted;
  background-color: alpha(@minga_text_muted, 0.12);
}}
.minga-composer-changes-footer {{
  padding: 6px 10px;
  background-color: @minga_surface_bar;
}}
button.minga-home-provider-btn {{
  min-height: {target_h}px;
  padding: 0 {md}px;
  border-radius: {btn_r}px;
  background-color: transparent;
  color: @minga_text_muted;
  font-size: {body}px;
  font-weight: 500;
}}
button.minga-home-provider-btn:hover {{
  background-color: alpha(@minga_text, 0.08);
  color: @minga_text;
}}
button.minga-home-provider-btn.minga-home-connect-provider {{
  background-color: alpha(@minga_text, 0.055);
  border: 1px solid alpha(@minga_border, 0.34);
  color: @minga_text;
}}
button.minga-home-provider-btn.minga-home-connect-provider:hover {{
  background-color: alpha(@minga_text, 0.10);
  border-color: alpha(@minga_border, 0.52);
}}
.minga-home-provider-dot {{
  min-width: {sm}px;
  min-height: {sm}px;
  border-radius: 999px;
  background-color: @minga_done;
}}
.minga-home-provider-dot.minga-home-provider-dot-muted {{
  background-color: @minga_text_muted;
}}
.minga-home-installing {{
  min-height: {target_h}px;
  padding: 0 {md}px;
  font-size: {body}px;
  color: @minga_text_muted;
}}
button.minga-home-send {{
  min-width: {send_sz}px;
  min-height: {send_sz}px;
  padding: 0;
  border-radius: 999px;
  background-color: @minga_focus;
  color: @minga_surface_bar;
}}
button.minga-home-send:hover:not(:disabled) {{
  opacity: 0.90;
}}
button.minga-home-send:disabled {{
  background-color: alpha(@minga_text, 0.10);
  color: @minga_text_muted;
}}
button.minga-home-send:not(:disabled):backdrop {{
  background-color: alpha(@minga_border, 0.45);
  color: @minga_text_muted;
}}
.minga-home-legend {{
  padding: 0 {xs}px;
  font-size: {small}px;
  color: @minga_text_muted;
}}
.minga-home-legend-key {{
  font-family: monospace;
  font-size: {small}px;
  font-weight: 600;
  color: @minga_text;
}}
.minga-home-legend-key-mod {{
  font-size: {small}px;
  font-weight: 600;
  color: @minga_text;
}}

/* Quick action strip (Radius.md 6px buttons, plain inline shortcuts with 8px gap, no keycap boxes) */
flowbox.minga-home-actions {{
  background-color: transparent;
}}
flowbox.minga-home-actions flowboxchild {{
  padding: 0;
  background-color: transparent;
}}
button.minga-home-action,
button.minga-home-review-btn {{
  min-height: {act_h}px;
  padding: 0 10px;
  border-radius: {btn_r}px;
  font-size: {body}px;
  font-weight: 500;
  background-color: @minga_surface;
  border: 1px solid alpha(@minga_border, 0.34);
  color: @minga_text;
}}
button.minga-home-action:hover,
button.minga-home-review-btn:hover {{
  background-color: alpha(@minga_text, 0.06);
  border-color: alpha(@minga_border, 0.52);
}}
button.minga-home-action.minga-home-action-primary,
button.minga-home-review-btn.minga-home-review-prominent {{
  background-color: alpha(@minga_focus, 0.14);
  border: 1px solid alpha(@minga_focus, 0.42);
  color: @minga_text;
}}
button.minga-home-action.minga-home-action-primary:hover,
button.minga-home-review-btn.minga-home-review-prominent:hover {{
  background-color: alpha(@minga_focus, 0.22);
}}
button.minga-home-action.minga-home-action-primary:backdrop,
button.minga-home-review-btn.minga-home-review-prominent:backdrop {{
  background-color: alpha(@minga_border, 0.12);
  border-color: alpha(@minga_border, 0.35);
}}
.minga-home-action-plus {{
  color: @minga_focus;
  font-weight: 600;
}}
.minga-home-shortcut {{
  font-family: monospace;
  font-size: {small}px;
  font-weight: 600;
  color: @minga_text_muted;
}}
.minga-home-shortcut-mod {{
  font-size: {small}px;
  font-weight: 500;
  color: @minga_text_muted;
}}
.minga-home-action-primary .minga-home-shortcut,
.minga-home-action-primary .minga-home-shortcut-mod,
.minga-home-review-prominent .minga-home-shortcut,
.minga-home-review-prominent .minga-home-shortcut-mod {{
  color: @minga_focus;
}}
.minga-home-action-primary:backdrop .minga-home-shortcut,
.minga-home-action-primary:backdrop .minga-home-shortcut-mod,
.minga-home-review-prominent:backdrop .minga-home-shortcut,
.minga-home-review-prominent:backdrop .minga-home-shortcut-mod {{
  color: @minga_text_muted;
}}

/* Cards: plain surface body with border hairline, surface_bar header and footer */
.minga-home-card {{
  border-radius: {card_r}px;
  background-color: @minga_surface;
  border: 1px solid alpha(@minga_border, 0.42);
}}
.minga-home-chats-card {{
  min-height: {chats_min_h}px;
}}
.minga-home-chats-card.minga-home-chats-stacked {{
  min-height: 0;
}}
.minga-home-card-header {{
  min-height: {hdr_h}px;
  padding: 0 {xl}px;
  background-color: @minga_surface_bar;
  border-bottom: 1px solid alpha(@minga_border, 0.28);
  border-radius: {card_r}px {card_r}px 0 0;
}}
.minga-home-card-title {{
  font-size: {body}px;
  font-weight: 600;
  color: @minga_text;
}}
.minga-home-card-body {{
  padding: {sm}px;
  background-color: @minga_surface;
}}
.minga-home-card-footer {{
  min-height: {ftr_h}px;
  padding: 0 {md}px;
  background-color: @minga_surface_bar;
  border-top: 1px solid alpha(@minga_border, 0.28);
  border-radius: 0 0 {card_r}px {card_r}px;
}}
button.minga-home-footer-btn {{
  min-height: {target_h}px;
  padding: 0 {md}px;
  border-radius: {btn_r}px;
  background-color: transparent;
  border: 1px solid transparent;
  color: @minga_text_muted;
  font-size: {body}px;
  font-weight: 500;
}}
button.minga-home-footer-btn:hover {{
  background-color: alpha(@minga_text, 0.08);
  color: @minga_text;
}}
button.minga-home-footer-btn.minga-home-footer-btn-focused {{
  background-color: alpha(@minga_focus, 0.14);
  border-color: alpha(@minga_focus, 0.42);
  box-shadow: inset {bar_w}px 0 0 @minga_focus;
  color: @minga_text;
}}
button.minga-home-footer-btn.minga-home-footer-btn-focused:backdrop {{
  background-color: alpha(@minga_border, 0.10);
  border-color: alpha(@minga_border, 0.35);
  box-shadow: inset {bar_w}px 0 0 alpha(@minga_border, 0.55);
  color: @minga_text;
}}
.minga-home-footer-btn-focused .minga-home-shortcut,
.minga-home-footer-btn-focused .minga-home-shortcut-mod {{
  color: @minga_focus;
}}
.minga-home-footer-btn-focused:backdrop .minga-home-shortcut,
.minga-home-footer-btn-focused:backdrop .minga-home-shortcut-mod {{
  color: @minga_text_muted;
}}
.minga-home-empty {{
  padding: {lg}px 10px;
  font-size: {body}px;
  color: @minga_text_muted;
}}
.minga-home-subgroup {{
  padding: {xs}px {md}px {hairline}px {md}px;
  font-size: {small}px;
  font-weight: 600;
  letter-spacing: 0.06em;
  color: @minga_text_muted;
}}
.minga-home-subgroup-spaced {{
  padding-top: 10px;
}}

/* Passive capsule badges */
.minga-home-count-pill {{
  min-height: {badge_h}px;
  padding: 0 {md}px;
  border-radius: 999px;
  font-size: {small}px;
  background-color: alpha(@minga_text, 0.08);
  color: @minga_text_muted;
}}
.minga-home-badge {{
  min-height: {badge_h}px;
  padding: 0 {md}px;
  border-radius: 999px;
  font-size: {small}px;
  font-weight: 500;
}}
.minga-home-badge-needs-you {{
  background-color: alpha(@minga_needs_you, 0.16);
  color: @minga_needs_you;
}}
.minga-home-badge-working {{
  background-color: alpha(@minga_minga, 0.16);
  color: @minga_minga;
}}
.minga-home-badge-done {{
  background-color: alpha(@minga_done, 0.16);
  color: @minga_done;
}}
.minga-home-badge-warning {{
  background-color: alpha(@minga_warning, 0.16);
  color: @minga_warning;
}}
.minga-home-badge-failure {{
  background-color: alpha(@minga_failure, 0.16);
  color: @minga_failure;
}}

/* Non-clickable Radius.sm technical tags */
.minga-home-tag {{
  min-height: {badge_h}px;
  padding: 0 {sm}px;
  border-radius: {tag_r}px;
  font-family: monospace;
  font-size: {small}px;
  background-color: alpha(@minga_text, 0.06);
  border: 1px solid alpha(@minga_border, 0.25);
  color: @minga_text_muted;
}}
.minga-home-tag-scratch {{
  background-color: transparent;
  border: 1px dashed alpha(@minga_border, 0.60);
  color: @minga_text_muted;
}}

/* Interactive rows: 3px leading bar (focus overrides unfocused needs_you) */
button.minga-home-row {{
  padding: {md}px 10px;
  border-radius: {row_r}px;
  background-color: transparent;
  border: 1px solid transparent;
  color: @minga_text;
}}
button.minga-home-row:hover {{
  background-color: alpha(@minga_text, 0.06);
}}
button.minga-home-row.minga-home-row-needs-you {{
  background-color: alpha(@minga_needs_you, 0.09);
  border-color: alpha(@minga_needs_you, 0.36);
  box-shadow: inset {bar_w}px 0 0 @minga_needs_you;
}}
button.minga-home-row.minga-home-row-focused {{
  background-color: alpha(@minga_focus, 0.14);
  border-color: alpha(@minga_focus, 0.42);
  box-shadow: inset {bar_w}px 0 0 @minga_focus;
}}
button.minga-home-row.minga-home-row-focused:backdrop {{
  background-color: alpha(@minga_border, 0.10);
  border-color: alpha(@minga_border, 0.35);
  box-shadow: inset {bar_w}px 0 0 alpha(@minga_border, 0.55);
}}
button.minga-home-row.minga-home-row-needs-you:backdrop {{
  border-color: alpha(@minga_needs_you, 0.24);
}}
button.minga-home-row-actions-btn {{
  opacity: 0;
  min-width: 1px;
  min-height: 1px;
  padding: 0;
  margin: 0;
  border: none;
  background-color: transparent;
  color: @minga_text_muted;
}}
button.minga-home-row-actions-btn:focus-visible {{
  opacity: 1;
  min-width: 20px;
  min-height: 20px;
  padding: 0 4px;
  border-radius: {btn_r}px;
  background-color: alpha(@minga_focus, 0.14);
  border: 1px solid alpha(@minga_focus, 0.50);
  color: @minga_focus;
}}
.minga-home-row-well {{
  min-width: {row_well}px;
  min-height: {row_well}px;
  border-radius: {btn_r}px;
  background-color: alpha(@minga_text, 0.055);
  border: 1px solid alpha(@minga_border, 0.28);
  color: @minga_text_muted;
}}
.minga-home-row-title {{
  font-size: {emphasis}px;
  font-weight: 600;
  color: @minga_text;
}}
.minga-home-chat-title {{
  font-size: {emphasis}px;
  font-weight: 500;
  color: @minga_text;
}}
.minga-home-row-meta {{
  font-size: {small}px;
  color: @minga_text_muted;
}}
.minga-home-row-path {{
  font-family: monospace;
  font-size: {small}px;
  color: @minga_text_muted;
}}
.minga-home-chat-snippet {{
  font-size: {body}px;
  color: @minga_text_muted;
}}
.minga-home-chat-snippet-needs-you {{
  color: @minga_needs_you;
}}
.minga-home-jump-key {{
  min-width: {jump_w}px;
  font-family: monospace;
  font-size: {small}px;
  font-weight: 600;
  color: @minga_text_muted;
}}
.minga-home-row-focused .minga-home-jump-key {{
  color: @minga_focus;
}}
.minga-home-row-focused:backdrop .minga-home-jump-key {{
  color: @minga_text_muted;
}}
.minga-home-surface.minga-light-theme .minga-home-card {{
  border-color: alpha(@minga_border, 0.50);
}}
.minga-home-surface.minga-light-theme .minga-home-row-well,
.minga-home-surface.minga-light-theme .minga-home-hero-well {{
  background-color: alpha(@minga_text, 0.045);
}}
"
    )
}

/// Window-level `New project` modal dialog (`Chrome_Home_Dialog.dc.html`, `docs/design/anatomy.md`).
fn new_project_modal() -> String {
    let dialog_r = home::DIALOG_RADIUS_PX;
    let hdr_h = home::DIALOG_HEADER_HEIGHT_PX;
    let body_pad = home::DIALOG_BODY_PADDING_PX;
    let btn_h = home::DIALOG_BUTTON_HEIGHT_PX;
    let btn_r = radius::MD;
    let row_r = home::ROW_RADIUS_PX;
    let tag_r = radius::SM;
    let small = TypeStep::Small.px();
    let body = TypeStep::Body.px();
    let emphasis = TypeStep::Emphasis.px();
    let md = spacing::MD;
    let lg = spacing::LG;
    let xl = spacing::XL;
    let sm = spacing::SM;
    let xs = spacing::XS;
    let hairline = spacing::HAIRLINE;
    format!(
        "
.minga-new-project-scrim {{
  background-color: alpha(@minga_surface_bar, 0.58);
}}
.minga-new-project-card {{
  border-radius: {dialog_r}px;
  background-color: @minga_surface;
  border: 1px solid alpha(@minga_focus, 0.65);
}}
.minga-new-project-card.minga-new-project-error {{
  border-color: alpha(@minga_failure, 0.65);
}}
.minga-new-project-card.minga-new-project-submitting {{
  border-color: alpha(@minga_border, 0.50);
}}
.minga-new-project-card:backdrop {{
  border-color: alpha(@minga_border, 0.50);
}}
.minga-new-project-header {{
  min-height: {hdr_h}px;
  padding: 0 {xl}px;
  background-color: @minga_surface_bar;
  border-bottom: 1px solid alpha(@minga_border, 0.35);
  border-radius: {dialog_r}px {dialog_r}px 0 0;
}}
.minga-new-project-title {{
  font-size: {emphasis}px;
  font-weight: 600;
  color: @minga_text;
}}
entry.minga-new-project-entry {{
  min-height: {btn_h}px;
  padding: 0 {xs}px;
  border: none;
  border-radius: 0;
  background-color: transparent;
  font-family: monospace;
  font-size: {emphasis}px;
  color: @minga_text;
  caret-color: @minga_focus;
}}
entry.minga-new-project-entry:focus-within {{
  outline: none;
  border: none;
}}
entry.minga-new-project-entry:disabled {{
  color: @minga_text_muted;
}}
.minga-new-project-body {{
  padding: {body_pad}px;
  background-color: @minga_surface;
  border-radius: 0 0 {dialog_r}px {dialog_r}px;
}}
.minga-new-project-preview-box {{
  padding: {md}px 10px;
  border-radius: {row_r}px;
  background-color: @minga_surface_bar;
  border: 1px solid alpha(@minga_border, 0.28);
}}
.minga-new-project-preview {{
  font-size: {body}px;
  color: @minga_text;
}}
.minga-new-project-step {{
  padding: 3px 7px;
  border-radius: {tag_r}px;
  background-color: alpha(@minga_text, 0.06);
  font-size: {small}px;
  color: @minga_text_muted;
}}
.minga-new-project-banner {{
  padding: {md}px 10px;
  border-radius: {row_r}px;
  font-size: {body}px;
}}
.minga-new-project-banner-existing {{
  background-color: alpha(@minga_info, 0.12);
  border: 1px solid alpha(@minga_info, 0.35);
  color: @minga_info;
}}
.minga-new-project-banner-submitting {{
  background-color: @minga_surface_bar;
  border: 1px solid alpha(@minga_border, 0.30);
  color: @minga_text_muted;
}}
.minga-new-project-banner-error {{
  background-color: alpha(@minga_failure, 0.12);
  border: 1px solid alpha(@minga_failure, 0.40);
  color: @minga_failure;
}}
.minga-new-project-hint {{
  font-size: {small}px;
  color: @minga_text_muted;
}}
.minga-new-project-footer {{
  padding-top: {lg}px;
  border-top: 1px solid alpha(@minga_border, 0.25);
}}
button.minga-new-project-btn {{
  min-height: {btn_h}px;
  padding: 0 10px;
  border-radius: {btn_r}px;
  font-size: {body}px;
  font-weight: 500;
  background-color: transparent;
  color: @minga_text_muted;
}}
button.minga-new-project-btn:hover {{
  background-color: alpha(@minga_text, 0.08);
  color: @minga_text;
}}
button.minga-new-project-primary {{
  min-height: {btn_h}px;
  padding: 0 {lg}px;
  border-radius: {btn_r}px;
  font-size: {body}px;
  font-weight: 600;
  background-color: @minga_focus;
  color: @minga_surface_bar;
}}
button.minga-new-project-primary:hover:not(:disabled) {{
  opacity: 0.90;
}}
button.minga-new-project-primary:disabled {{
  background-color: @minga_surface_bar;
  color: @minga_text_muted;
  border: 1px solid alpha(@minga_border, 0.28);
}}
button.minga-new-project-primary:not(:disabled):backdrop {{
  background-color: alpha(@minga_border, 0.45);
  color: @minga_text_muted;
}}
.minga-new-project-key {{
  font-family: monospace;
  font-size: {small}px;
  font-weight: 600;
  color: @minga_text_muted;
}}
.minga-new-project-cancel-key {{
  font-family: monospace;
  font-size: {small}px;
  font-weight: 400;
  color: @minga_text_muted;
}}
.minga-new-project-primary .minga-new-project-key {{
  color: alpha(@minga_surface_bar, 0.78);
}}
.minga-new-project-primary:disabled .minga-new-project-key,
.minga-new-project-primary:backdrop .minga-new-project-key {{
  color: @minga_text_muted;
}}
.minga-new-project-scrim.minga-light-theme .minga-new-project-card {{
  border-color: alpha(@minga_focus, 0.65);
}}
.minga-new-project-scrim.minga-light-theme .minga-new-project-card.minga-new-project-error {{
  border-color: alpha(@minga_failure, 0.65);
}}
.minga-new-project-scrim.minga-light-theme .minga-new-project-card:backdrop {{
  border-color: alpha(@minga_border, 0.50);
}}
.minga-new-project-dot-done {{
  min-width: {sm}px;
  min-height: {sm}px;
  border-radius: 999px;
  background-color: @minga_done;
  margin-top: {hairline}px;
}}
"
    )
}

/// `Servus.` three-zone Keys and Appearance onboarding wizard (`Chrome_Onboarding_Core.dc.html`, `docs/design/anatomy.md`).
fn onboarding() -> String {
    let card_r = onboarding::CARD_RADIUS_PX;
    let inner_r = onboarding::INNER_CARD_RADIUS_PX;
    let btn_r = onboarding::BUTTON_RADIUS_PX;
    let tag_r = onboarding::TAG_RADIUS_PX;
    let hdr_h = onboarding::HEADER_HEIGHT_PX;
    let ftr_h = onboarding::FOOTER_HEIGHT_PX;
    let seg_h = onboarding::SEGMENTED_HEIGHT_PX;
    let seg_cmp_h = onboarding::SEGMENTED_COMPACT_HEIGHT_PX;
    let btn_pri_h = onboarding::BUTTON_PRIMARY_HEIGHT_PX;
    let btn_sec_h = onboarding::BUTTON_SECONDARY_HEIGHT_PX;
    let btn_cmp_h = onboarding::BUTTON_COMPACT_HEIGHT_PX;
    let step_badge = onboarding::STEP_BADGE_SIZE_PX;
    let radio_size = onboarding::RADIO_SIZE_PX;
    let radio_dot = onboarding::RADIO_DOT_SIZE_PX;
    let ai_well = onboarding::AI_ICON_WELL_SIZE_PX;
    let ai_check = onboarding::AI_CHECKBOX_SIZE_PX;
    let step_done_op = onboarding::STEP_OPACITY_COMPLETED;
    let step_future_op = onboarding::STEP_OPACITY_FUTURE;
    let choice_unsel_op = onboarding::CHOICE_OPACITY_UNSELECTED;
    let caption = TypeStep::Caption.px();
    let small = TypeStep::Small.px();
    let body = TypeStep::Body.px();
    let emphasis = TypeStep::Emphasis.px();
    let title = TypeStep::Title.px();
    let heading = TypeStep::Heading.px();
    let xs = spacing::XS;
    let sm = spacing::SM;
    let md = spacing::MD;
    let lg = spacing::LG;
    let xl = spacing::XL;
    let xxl = spacing::XXL;
    let hairline = spacing::HAIRLINE;
    format!(
        "
.minga-onboarding-root {{
  background-color: @minga_surface;
  color: @minga_text;
  font-size: {body}px;
}}
.minga-onboarding-error-banner {{
  padding: {md}px {lg}px;
  border-radius: {inner_r}px;
  background-color: alpha(@minga_failure, 0.12);
  border: 1px solid alpha(@minga_failure, 0.55);
  color: @minga_failure;
  font-size: {body}px;
}}
.minga-onboarding-header {{
  padding: {xl}px {xxl}px {lg}px {xxl}px;
  background-color: @minga_surface;
}}
.minga-onboarding-wordmark {{
  color: @minga_minga;
  font-style: italic;
}}
.minga-onboarding-greeting {{
  color: @minga_text;
  font-style: italic;
}}
.minga-onboarding-subtitle {{
  font-size: {body}px;
  color: @minga_text_muted;
}}
.minga-onboarding-mono {{
  font-family: monospace;
}}
button.minga-onboarding-skip-btn {{
  min-height: {btn_sec_h}px;
  padding: 0 10px;
  border-radius: {btn_r}px;
  background-color: transparent;
  color: @minga_text_muted;
  font-size: {body}px;
  font-weight: 500;
}}
button.minga-onboarding-skip-btn:hover {{
  background-color: alpha(@minga_text, 0.08);
  color: @minga_text;
}}
.minga-onboarding-skip-key {{
  font-family: monospace;
  font-size: {small}px;
  font-weight: 600;
  color: @minga_text_muted;
}}
button.minga-onboarding-step-card {{
  padding: {md}px {lg}px;
  border-radius: {card_r}px;
  background-color: @minga_surface;
  border: 1px solid alpha(@minga_border, 0.30);
  color: @minga_text;
}}
button.minga-onboarding-step-card:hover {{
  background-color: alpha(@minga_text, 0.05);
}}
button.minga-onboarding-step-card.minga-onboarding-step-current {{
  border-color: alpha(@minga_focus, 0.78);
  opacity: 1.0;
}}
button.minga-onboarding-step-card.minga-onboarding-step-current:backdrop {{
  border-color: alpha(@minga_border, 0.55);
}}
button.minga-onboarding-step-card.minga-onboarding-step-completed {{
  border-color: alpha(@minga_done, 0.48);
  opacity: {step_done_op};
}}
button.minga-onboarding-step-card.minga-onboarding-step-completed:hover {{
  opacity: 1.0;
}}
button.minga-onboarding-step-card.minga-onboarding-step-future {{
  border-color: alpha(@minga_border, 0.30);
  opacity: {step_future_op};
}}
button.minga-onboarding-step-card.minga-onboarding-step-future:hover {{
  opacity: 0.72;
}}
.minga-onboarding-step-badge {{
  min-width: {step_badge}px;
  min-height: {step_badge}px;
  border-radius: 999px;
  background-color: @minga_surface_bar;
  color: @minga_text_muted;
  font-size: {small}px;
  font-weight: 600;
}}
.minga-onboarding-step-badge.minga-onboarding-step-badge-current {{
  background-color: @minga_focus;
  color: @minga_surface_bar;
}}
.minga-onboarding-step-badge.minga-onboarding-step-badge-current:backdrop {{
  background-color: alpha(@minga_border, 0.48);
  color: @minga_text_muted;
}}
.minga-onboarding-step-badge.minga-onboarding-step-badge-done {{
  background-color: alpha(@minga_done, 0.22);
  color: @minga_done;
}}
.minga-onboarding-step-label {{
  font-size: {body}px;
  font-weight: 600;
  color: @minga_text;
}}
.minga-onboarding-step-future .minga-onboarding-step-label {{
  color: @minga_text_muted;
}}
.minga-onboarding-step-subtitle {{
  font-size: {small}px;
  color: @minga_text_muted;
}}
.minga-onboarding-body-pad {{
  padding: {xs}px {xxl}px {xxl}px {xxl}px;
}}
.minga-onboarding-heading {{
  font-size: {heading}px;
  font-weight: 600;
  color: @minga_text;
}}
.minga-onboarding-lead {{
  font-size: {body}px;
  color: @minga_text_muted;
}}
button.minga-onboarding-choice-card {{
  padding: 14px;
  border-radius: {card_r}px;
  background-color: @minga_surface;
  border: 1px solid alpha(@minga_border, 0.36);
  color: @minga_text;
}}
button.minga-onboarding-choice-card.minga-onboarding-choice-selected {{
  background-color: alpha(@minga_focus, 0.11);
  border-color: alpha(@minga_focus, 0.78);
  opacity: 1.0;
}}
button.minga-onboarding-choice-card.minga-onboarding-choice-selected:backdrop {{
  background-color: alpha(@minga_border, 0.10);
  border-color: alpha(@minga_border, 0.55);
}}
button.minga-onboarding-choice-card.minga-onboarding-choice-unselected {{
  opacity: {choice_unsel_op};
}}
button.minga-onboarding-choice-card.minga-onboarding-choice-unselected:hover {{
  opacity: 1.0;
  border-color: alpha(@minga_border, 0.65);
  background-color: alpha(@minga_text, 0.04);
}}
.minga-onboarding-radio {{
  min-width: {radio_size}px;
  min-height: {radio_size}px;
  border-radius: 999px;
  border: 1px solid @minga_border;
  background-color: transparent;
}}
.minga-onboarding-radio.minga-onboarding-radio-selected {{
  border-color: @minga_focus;
}}
.minga-onboarding-radio-dot {{
  min-width: {radio_dot}px;
  min-height: {radio_dot}px;
  border-radius: 999px;
  background-color: @minga_focus;
}}
.minga-onboarding-choice-title {{
  font-size: {title}px;
  font-weight: 600;
  color: @minga_text;
}}
.minga-onboarding-choice-desc {{
  font-size: {body}px;
  color: @minga_text_muted;
}}
.minga-onboarding-pill {{
  min-height: 20px;
  padding: 0 {md}px;
  border-radius: 999px;
  background-color: alpha(@minga_text, 0.06);
  color: @minga_text_muted;
  font-size: {small}px;
  font-weight: 500;
}}
.minga-onboarding-pill.minga-onboarding-pill-accent {{
  background-color: alpha(@minga_focus, 0.16);
  color: @minga_focus;
}}
.minga-onboarding-pill.minga-onboarding-pill-done {{
  background-color: alpha(@minga_done, 0.16);
  color: @minga_done;
}}
.minga-onboarding-key {{
  font-family: monospace;
  font-size: {small}px;
  font-weight: 600;
  color: @minga_text;
}}
.minga-onboarding-key-accent {{
  color: @minga_focus;
}}
.minga-onboarding-mod-glyph {{
  font-size: {small}px;
  font-weight: 500;
}}
.minga-onboarding-hint-label {{
  font-size: {small}px;
  color: @minga_text_muted;
}}
.minga-onboarding-card {{
  border-radius: {card_r}px;
  background-color: @minga_surface;
  border: 1px solid alpha(@minga_border, 0.42);
}}
.minga-onboarding-card-header {{
  min-height: {hdr_h}px;
  padding: 0 {xl}px;
  background-color: @minga_surface_bar;
  border-bottom: 1px solid alpha(@minga_border, 0.28);
  border-radius: {card_r}px {card_r}px 0 0;
}}
.minga-onboarding-card-title {{
  font-size: {body}px;
  font-weight: 600;
  color: @minga_text;
}}
.minga-onboarding-card-meta {{
  font-size: {small}px;
  color: @minga_text_muted;
}}
.minga-onboarding-card-body {{
  padding: 14px;
}}
.minga-onboarding-mode-badge {{
  padding: {hairline}px {sm}px;
  border-radius: {tag_r}px;
  background-color: alpha(@minga_focus, 0.18);
  color: @minga_focus;
  font-size: {caption}px;
  font-weight: 700;
  letter-spacing: 0.04em;
}}
.minga-onboarding-code-badge {{
  padding: {hairline}px {sm}px;
  border-radius: {tag_r}px;
  background-color: alpha(@minga_minga, 0.16);
  color: @minga_minga;
  font-size: {caption}px;
  font-weight: 700;
  letter-spacing: 0.04em;
}}
.minga-onboarding-preview-row {{
  padding: {md}px {lg}px;
  border-radius: {inner_r}px;
  background-color: @minga_surface_bar;
  border: 1px solid alpha(@minga_border, 0.14);
  font-size: {body}px;
  color: @minga_text;
}}
.minga-onboarding-palette-box {{
  margin-top: {xs}px;
  padding: {lg}px;
  border-radius: {inner_r}px;
  background-color: @minga_surface_bar;
  border: 1px solid alpha(@minga_border, 0.18);
}}
.minga-onboarding-palette-title {{
  font-size: {small}px;
  font-weight: 700;
  color: @minga_text_muted;
  letter-spacing: 0.05em;
}}
.minga-onboarding-palette-crumb {{
  font-size: {small}px;
  color: @minga_group;
}}
.minga-onboarding-palette-item {{
  padding: {sm}px 10px;
  border-radius: {btn_r}px;
  background-color: @minga_surface;
  border: 1px solid alpha(@minga_border, 0.14);
  font-size: {body}px;
  color: @minga_text;
}}
.minga-onboarding-palette-item-muted {{
  color: @minga_group;
}}
button.minga-onboarding-theme-card {{
  padding: 10px;
  border-radius: {card_r}px;
  background-color: @minga_surface;
  border: 1px solid alpha(@minga_border, 0.36);
  color: @minga_text;
}}
button.minga-onboarding-theme-card:hover {{
  border-color: alpha(@minga_border, 0.68);
  background-color: alpha(@minga_text, 0.04);
}}
button.minga-onboarding-theme-card.minga-onboarding-theme-selected {{
  border-color: alpha(@minga_focus, 0.78);
  background-color: alpha(@minga_focus, 0.09);
}}
button.minga-onboarding-theme-card.minga-onboarding-theme-selected:backdrop {{
  border-color: alpha(@minga_border, 0.55);
  background-color: alpha(@minga_border, 0.08);
}}
.minga-onboarding-theme-title {{
  font-size: {body}px;
  font-weight: 600;
  color: @minga_text;
}}
.minga-onboarding-theme-desc {{
  font-size: {small}px;
  color: @minga_text_muted;
}}
.minga-onboarding-swatch-frame {{
  border-radius: {tag_r}px;
  border: 1px solid alpha(@minga_border, 0.35);
}}
button.minga-onboarding-font-dropdown,
dropdown.minga-onboarding-font-dropdown > button {{
  min-height: {btn_sec_h}px;
  padding: 0 10px;
  border-radius: {btn_r}px;
  background-color: @minga_surface_raised;
  border: 1px solid alpha(@minga_border, 0.45);
  color: @minga_text;
  font-size: {body}px;
}}
dropdown.minga-onboarding-font-dropdown > button:hover {{
  border-color: alpha(@minga_focus, 0.65);
}}
entry.minga-onboarding-custom-entry {{
  min-height: {btn_sec_h}px;
  padding: 0 10px;
  border-radius: {btn_r}px;
  background-color: @minga_surface_raised;
  border: 1px solid alpha(@minga_border, 0.45);
  color: @minga_text;
  caret-color: @minga_focus;
  font-family: monospace;
  font-size: {body}px;
}}
entry.minga-onboarding-custom-entry:focus-within {{
  border-color: @minga_focus;
}}
.minga-onboarding-custom-status {{
  font-size: {small}px;
  color: @minga_text_muted;
}}
.minga-onboarding-stepper {{
  border-radius: {btn_r}px;
  border: 1px solid alpha(@minga_border, 0.45);
  background-color: @minga_surface_raised;
}}
button.minga-onboarding-stepper-btn {{
  min-width: {btn_sec_h}px;
  min-height: {btn_sec_h}px;
  padding: 0;
  border-radius: 0;
  background-color: transparent;
  color: @minga_text;
  font-size: {emphasis}px;
  font-weight: 500;
}}
button.minga-onboarding-stepper-btn:hover {{
  background-color: alpha(@minga_text, 0.10);
}}
button.minga-onboarding-stepper-btn:disabled {{
  color: alpha(@minga_text_muted, 0.45);
  background-color: transparent;
}}
entry.minga-onboarding-stepper-entry {{
  min-height: {btn_sec_h}px;
  padding: 0 {xs}px;
  border: none;
  border-left: 1px solid alpha(@minga_border, 0.30);
  border-right: 1px solid alpha(@minga_border, 0.30);
  border-radius: 0;
  background-color: @minga_surface;
  color: @minga_text;
  caret-color: @minga_focus;
  font-family: monospace;
  font-size: {body}px;
}}
entry.minga-onboarding-stepper-entry:focus-within {{
  outline: none;
  border-left-color: alpha(@minga_focus, 0.65);
  border-right-color: alpha(@minga_focus, 0.65);
}}
.minga-onboarding-stepper-unit {{
  padding: 0 {xs}px 0 0;
  font-size: {small}px;
  color: @minga_text_muted;
  background-color: @minga_surface;
}}
button.minga-onboarding-compact-toggle {{
  min-height: {seg_cmp_h}px;
  padding: 0 10px;
  border-radius: {btn_r}px;
  background-color: alpha(@minga_text, 0.06);
  border: 1px solid alpha(@minga_border, 0.35);
  color: @minga_text_muted;
  font-size: {small}px;
  font-weight: 500;
}}
button.minga-onboarding-compact-toggle:hover {{
  background-color: alpha(@minga_text, 0.11);
  color: @minga_text;
}}
button.minga-onboarding-compact-toggle.minga-onboarding-toggle-active {{
  background-color: alpha(@minga_focus, 0.16);
  border-color: alpha(@minga_focus, 0.55);
  color: @minga_focus;
}}
button.minga-onboarding-copy-btn {{
  min-height: {btn_cmp_h}px;
  padding: 0 {md}px;
  border-radius: {btn_r}px;
  background-color: transparent;
  border: 1px solid alpha(@minga_border, 0.35);
  color: @minga_text_muted;
  font-size: {small}px;
  font-weight: 500;
}}
button.minga-onboarding-copy-btn:hover {{
  background-color: alpha(@minga_text, 0.08);
  color: @minga_text;
}}
button.minga-onboarding-copy-btn.minga-onboarding-copy-copied {{
  background-color: alpha(@minga_done, 0.14);
  border-color: alpha(@minga_done, 0.45);
  color: @minga_done;
}}
.minga-onboarding-config-footnote {{
  margin-top: {md}px;
  padding: 0 {xs}px;
  font-size: {small}px;
  color: @minga_text_muted;
}}
.minga-onboarding-code-body {{
  padding: 10px 14px;
  background-color: @minga_surface;
}}
.minga-onboarding-config-body {{
  padding: 10px 14px;
  background-color: @minga_surface_bar;
  border-radius: 0 0 {card_r}px {card_r}px;
}}
.minga-onboarding-code-row-active {{
  background-color: alpha(@minga_minga, 0.12);
  border-radius: {tag_r}px;
}}
.minga-onboarding-code-row-inactive {{
  opacity: 0.58;
}}
.minga-onboarding-line-num-active {{
  color: @minga_minga;
}}
.minga-onboarding-line-num {{
  font-family: monospace;
  font-size: {small}px;
  color: @minga_text_muted;
  min-width: 22px;
}}
.minga-onboarding-ligatures-on {{
  font-feature-settings: \"liga\" 1, \"calt\" 1, \"dlig\" 1;
}}
.minga-onboarding-ligatures-off {{
  font-feature-settings: \"liga\" 0, \"calt\" 0, \"dlig\" 0;
}}
.minga-onboarding-ligature-strip {{
  padding: {md}px {xl}px;
  background-color: @minga_surface_bar;
  border-top: 1px solid alpha(@minga_border, 0.25);
  border-bottom: 1px solid alpha(@minga_border, 0.25);
}}
.minga-onboarding-sample-footer {{
  padding: {md}px {xl}px;
  background-color: @minga_surface;
  border-radius: 0 0 {card_r}px {card_r}px;
}}
.minga-onboarding-sample-action {{
  min-height: {btn_cmp_h}px;
  padding: 0 {md}px;
  border-radius: {btn_r}px;
  background-color: alpha(@minga_text, 0.06);
  border: 1px solid alpha(@minga_border, 0.30);
  color: @minga_text_muted;
  font-size: {small}px;
  font-weight: 500;
}}
.minga-onboarding-sample-action-keep {{
  background-color: alpha(@minga_done, 0.14);
  border-color: alpha(@minga_done, 0.36);
  color: @minga_done;
}}
.minga-onboarding-sample-action-reject {{
  background-color: alpha(@minga_failure, 0.12);
  border-color: alpha(@minga_failure, 0.34);
  color: @minga_failure;
}}
.minga-onboarding-nerd-note {{
  font-size: {small}px;
  color: @minga_text_muted;
}}
.minga-onboarding-nerd-glyph {{
  font-family: \"Symbols Nerd Font Mono\", monospace;
  font-size: {emphasis}px;
  color: @minga_info;
}}
.minga-onboarding-twist-color {{
  color: @minga_minga;
}}
.minga-onboarding-done-color {{
  color: @minga_done;
}}
.minga-onboarding-tone-none {{ color: @minga_text; }}
.minga-onboarding-tone-accent {{ color: @minga_focus; }}
.minga-onboarding-tone-muted {{ color: @minga_text_muted; }}
.minga-onboarding-tone-error {{ color: @minga_failure; }}
.minga-onboarding-tone-warning {{ color: @minga_warning; }}
.minga-onboarding-tone-info {{ color: @minga_info; }}
.minga-onboarding-tone-hint {{ color: @minga_info; }}
.minga-onboarding-tone-done {{ color: @minga_done; }}
.minga-onboarding-tone-minga {{ color: @minga_minga; }}
.minga-onboarding-tone-keyword {{ color: @minga_minga; }}
.minga-onboarding-tone-function {{ color: @minga_focus; }}
.minga-onboarding-tone-type {{ color: @minga_warning; }}
.minga-onboarding-tone-string {{ color: @minga_done; }}
.minga-onboarding-tone-number {{ color: @minga_needs_you; }}
.minga-onboarding-tone-comment {{ color: @minga_text_muted; }}
.minga-onboarding-tone-operator {{ color: @minga_info; }}
.minga-onboarding-tone-constant {{ color: @minga_needs_you; }}
.minga-onboarding-tone-variable {{ color: @minga_text; }}
.minga-onboarding-tone-punctuation {{ color: @minga_text_muted; }}
.minga-onboarding-tone-attribute {{ color: @minga_group; }}
.minga-onboarding-tone-module {{ color: @minga_warning; }}
.minga-onboarding-footer {{
  min-height: {ftr_h}px;
  padding: {lg}px {xxl}px;
  background-color: @minga_surface;
  border-top: 1px solid alpha(@minga_border, 0.28);
}}
.minga-onboarding-footer-hint {{
  font-size: {small}px;
  color: @minga_text_muted;
}}
.minga-onboarding-footer-key {{
  font-family: monospace;
  font-size: {small}px;
  font-weight: 600;
  color: @minga_text;
}}
button.minga-onboarding-btn-secondary {{
  min-height: {btn_sec_h}px;
  padding: 0 {lg}px;
  border-radius: {btn_r}px;
  background-color: @minga_surface_raised;
  border: 1px solid alpha(@minga_border, 0.42);
  color: @minga_text;
  font-size: {body}px;
  font-weight: 500;
}}
button.minga-onboarding-btn-secondary:hover {{
  background-color: alpha(@minga_text, 0.10);
}}
button.minga-onboarding-btn-primary {{
  min-height: {btn_pri_h}px;
  padding: 0 14px;
  border-radius: {btn_r}px;
  background-color: @minga_focus;
  color: @minga_surface_bar;
  font-size: {body}px;
  font-weight: 600;
}}
button.minga-onboarding-btn-primary:hover {{
  background-color: mix(@minga_focus, @minga_text, 0.14);
}}
button.minga-onboarding-btn-primary:backdrop {{
  background-color: alpha(@minga_border, 0.45);
  color: @minga_text_muted;
}}
button.minga-onboarding-btn-primary .minga-onboarding-footer-key {{
  color: alpha(@minga_surface_bar, 0.78);
}}
button.minga-onboarding-btn-primary:backdrop .minga-onboarding-footer-key {{
  color: @minga_text_muted;
}}
.minga-onboarding-root.minga-light-theme .minga-onboarding-card {{
  border-color: alpha(@minga_border, 0.55);
}}
.minga-onboarding-root.minga-light-theme .minga-onboarding-card-header {{
  border-bottom-color: alpha(@minga_border, 0.40);
}}
.minga-onboarding-root.minga-light-theme button.minga-onboarding-choice-card.minga-onboarding-choice-selected {{
  background-color: alpha(@minga_focus, 0.10);
  border-color: @minga_focus;
}}
.minga-onboarding-root.minga-light-theme button.minga-onboarding-theme-card.minga-onboarding-theme-selected {{
  background-color: alpha(@minga_focus, 0.10);
  border-color: @minga_focus;
}}
.minga-onboarding-root.minga-light-theme .minga-onboarding-footer {{
  border-top-color: alpha(@minga_border, 0.40);
}}
.minga-onboarding-ai-section-label {{
  font-size: {small}px;
  font-weight: 600;
  letter-spacing: 0.06em;
  color: @minga_text_muted;
}}
.minga-onboarding-ai-card {{
  padding: {lg}px 14px;
  border-radius: {card_r}px;
  background-color: @minga_surface;
  border: 1px solid alpha(@minga_border, 0.36);
  color: @minga_text;
}}
.minga-onboarding-ai-card.minga-onboarding-ai-card-active {{
  border-color: alpha(@minga_focus, 0.60);
}}
.minga-onboarding-ai-card.minga-onboarding-ai-card-active:backdrop {{
  border-color: alpha(@minga_border, 0.55);
}}
.minga-onboarding-ai-card.minga-onboarding-ai-card-error {{
  border-color: alpha(@minga_failure, 0.55);
}}
.minga-onboarding-ai-card.minga-onboarding-ai-card-error:backdrop {{
  border-color: alpha(@minga_border, 0.55);
}}
.minga-onboarding-ai-card.minga-onboarding-ai-card-verified {{
  border-color: alpha(@minga_done, 0.48);
}}
.minga-onboarding-ai-card.minga-onboarding-ai-card-verified:backdrop {{
  border-color: alpha(@minga_border, 0.55);
}}
.minga-onboarding-ai-icon-well {{
  min-width: {ai_well}px;
  min-height: {ai_well}px;
  border-radius: {btn_r}px;
  background-color: @minga_surface_bar;
  border: 1px solid alpha(@minga_border, 0.35);
  color: @minga_text_muted;
}}
.minga-onboarding-ai-title {{
  font-size: {emphasis}px;
  font-weight: 600;
  color: @minga_text;
}}
.minga-onboarding-ai-meta {{
  font-size: {small}px;
  color: @minga_text_muted;
}}
.minga-onboarding-ai-status-done {{
  font-size: {small}px;
  color: @minga_done;
}}
.minga-onboarding-ai-status-warning {{
  font-size: {small}px;
  color: @minga_warning;
}}
.minga-onboarding-ai-status-error {{
  font-size: {small}px;
  color: @minga_failure;
}}
.minga-onboarding-ai-tag {{
  padding: {hairline}px {sm}px;
  border-radius: {tag_r}px;
  background-color: @minga_surface_bar;
  border: 1px solid alpha(@minga_border, 0.30);
  color: @minga_text_muted;
  font-family: monospace;
  font-size: {caption}px;
}}
.minga-onboarding-ai-tag-warning {{
  background-color: alpha(@minga_warning, 0.14);
  border-color: alpha(@minga_warning, 0.38);
  color: @minga_warning;
}}
button.minga-onboarding-ai-action {{
  min-height: {btn_cmp_h}px;
  padding: 0 10px;
  border-radius: {btn_r}px;
  background-color: @minga_surface_bar;
  border: 1px solid alpha(@minga_border, 0.34);
  color: @minga_text;
  font-size: {body}px;
  font-weight: 500;
}}
button.minga-onboarding-ai-action:hover {{
  background-color: alpha(@minga_text, 0.10);
  border-color: alpha(@minga_border, 0.55);
}}
button.minga-onboarding-ai-action:disabled {{
  opacity: 0.5;
  color: @minga_text_muted;
  background-color: @minga_surface_bar;
}}
button.minga-onboarding-ai-action.minga-onboarding-ai-action-added {{
  background-color: alpha(@minga_focus, 0.14);
  border-color: alpha(@minga_focus, 0.45);
  color: @minga_focus;
}}
button.minga-onboarding-ai-action.minga-onboarding-ai-action-added:backdrop {{
  background-color: alpha(@minga_border, 0.12);
  border-color: alpha(@minga_border, 0.40);
  color: @minga_text_muted;
}}
button.minga-onboarding-ai-action.minga-onboarding-ai-action-verified {{
  background-color: alpha(@minga_done, 0.16);
  border-color: alpha(@minga_done, 0.40);
  color: @minga_done;
}}
button.minga-onboarding-ai-action.minga-onboarding-ai-action-verified:backdrop {{
  background-color: alpha(@minga_border, 0.12);
  border-color: alpha(@minga_border, 0.40);
  color: @minga_text_muted;
}}
.minga-onboarding-ai-chip {{
  min-height: {btn_cmp_h}px;
  padding: 0 {md}px;
  border-radius: {btn_r}px;
  background-color: @minga_surface_bar;
  border: 1px solid alpha(@minga_border, 0.36);
  color: @minga_text;
  font-family: monospace;
  font-size: {small}px;
}}
.minga-onboarding-ai-chip-dot {{
  min-width: {sm}px;
  min-height: {sm}px;
  border-radius: 999px;
  background-color: @minga_done;
}}
button.minga-onboarding-ai-chip-remove {{
  min-width: 18px;
  min-height: 18px;
  padding: 0;
  border-radius: {tag_r}px;
  background-color: transparent;
  color: @minga_text_muted;
  font-size: {body}px;
}}
button.minga-onboarding-ai-chip-remove:hover {{
  background-color: alpha(@minga_failure, 0.16);
  color: @minga_failure;
}}
dropdown.minga-onboarding-ai-dropdown > button {{
  min-height: {btn_sec_h}px;
  padding: 0 10px;
  border-radius: {btn_r}px;
  background-color: @minga_surface_raised;
  border: 1px solid alpha(@minga_border, 0.45);
  color: @minga_text;
  font-size: {body}px;
}}
dropdown.minga-onboarding-ai-dropdown > button:hover {{
  border-color: alpha(@minga_focus, 0.65);
}}
entry.minga-onboarding-ai-entry,
passwordentry.minga-onboarding-ai-password {{
  min-height: {btn_sec_h}px;
  padding: 0 10px;
  border-radius: {btn_r}px;
  background-color: @minga_surface_raised;
  border: 1px solid alpha(@minga_border, 0.45);
  color: @minga_text;
  caret-color: @minga_focus;
  font-family: monospace;
  font-size: {body}px;
}}
entry.minga-onboarding-ai-entry:focus-within,
passwordentry.minga-onboarding-ai-password:focus-within {{
  border-color: @minga_focus;
}}
entry.minga-onboarding-ai-entry:disabled,
passwordentry.minga-onboarding-ai-password:disabled {{
  color: @minga_text_muted;
  opacity: 0.6;
}}
passwordentry.minga-onboarding-ai-password text {{
  color: inherit;
  min-height: {btn_sec_h}px;
}}
passwordentry.minga-onboarding-ai-password text placeholder {{
  color: @minga_text_muted;
}}
passwordentry.minga-onboarding-ai-password image {{
  color: @minga_text_muted;
  margin-left: {xs}px;
}}
button.minga-onboarding-ai-gateway-toggle {{
  min-height: {btn_sec_h}px;
  padding: 0;
  border-radius: {btn_r}px;
  background-color: transparent;
  color: @minga_text;
}}
button.minga-onboarding-ai-gateway-toggle:hover {{
  background-color: alpha(@minga_text, 0.04);
}}
.minga-onboarding-ai-checkbox {{
  min-width: {ai_check}px;
  min-height: {ai_check}px;
  border-radius: {tag_r}px;
  background-color: @minga_surface_bar;
  border: 1px solid alpha(@minga_border, 0.50);
  color: @minga_surface_bar;
}}
.minga-onboarding-ai-checkbox.minga-onboarding-ai-checkbox-checked {{
  background-color: @minga_focus;
  border-color: @minga_focus;
}}
.minga-onboarding-ai-checkbox.minga-onboarding-ai-checkbox-checked:backdrop {{
  background-color: alpha(@minga_border, 0.55);
  border-color: alpha(@minga_border, 0.55);
}}
button.minga-onboarding-ai-model-row {{
  padding: {sm}px 10px;
  border-radius: {btn_r}px;
  background-color: @minga_surface_bar;
  border: 1px solid alpha(@minga_border, 0.25);
  color: @minga_text;
}}
button.minga-onboarding-ai-model-row:hover {{
  border-color: alpha(@minga_border, 0.55);
}}
button.minga-onboarding-ai-model-row.minga-onboarding-ai-model-selected {{
  border-color: alpha(@minga_focus, 0.55);
  background-color: alpha(@minga_focus, 0.08);
}}
.minga-onboarding-ai-inline-error {{
  padding: {sm}px 10px;
  border-radius: {inner_r}px;
  background-color: alpha(@minga_failure, 0.12);
  border: 1px solid alpha(@minga_failure, 0.45);
  color: @minga_failure;
  font-size: {small}px;
}}
.minga-onboarding-ai-notice {{
  padding: {sm}px 10px;
  border-radius: {btn_r}px;
  background-color: @minga_surface_bar;
  border: 1px solid alpha(@minga_border, 0.30);
  color: @minga_text_muted;
  font-size: {small}px;
}}
.minga-onboarding-root.minga-light-theme .minga-onboarding-ai-card {{
  border-color: alpha(@minga_border, 0.55);
}}
.minga-onboarding-root.minga-light-theme .minga-onboarding-ai-card.minga-onboarding-ai-card-active {{
  border-color: @minga_focus;
}}
.minga-onboarding-root.minga-light-theme .minga-onboarding-ai-card.minga-onboarding-ai-card-verified {{
  border-color: @minga_done;
}}
.minga-onboarding-root.minga-light-theme .minga-onboarding-ai-card.minga-onboarding-ai-card-error {{
  border-color: @minga_failure;
}}
.minga-onboarding-integrations-segmented {{
  min-height: {seg_h}px;
  border-radius: {btn_r}px;
  background-color: @minga_surface_bar;
  border: 1px solid alpha(@minga_border, 0.36);
}}
button.minga-onboarding-integrations-seg-btn {{
  min-height: {seg_h}px;
  padding: 0 10px;
  border: none;
  border-radius: 0;
  background-color: transparent;
  color: @minga_text_muted;
  font-size: {body}px;
  font-weight: 500;
}}
button.minga-onboarding-integrations-seg-btn:hover {{
  background-color: alpha(@minga_text, 0.08);
  color: @minga_text;
}}
button.minga-onboarding-integrations-seg-btn.minga-onboarding-integrations-seg-active {{
  background-color: @minga_focus;
  color: @minga_surface_bar;
  font-weight: 600;
}}
button.minga-onboarding-integrations-seg-btn.minga-onboarding-integrations-seg-active:backdrop {{
  background-color: alpha(@minga_border, 0.45);
  color: @minga_text_muted;
}}
button.minga-onboarding-integrations-seg-btn:disabled {{
  opacity: 0.5;
}}
button.minga-onboarding-integrations-seg-btn + button.minga-onboarding-integrations-seg-btn {{
  border-left: 1px solid alpha(@minga_border, 0.28);
}}
button.minga-onboarding-integrations-harness-btn {{
  min-height: {btn_cmp_h}px;
  padding: 0 {hairline}px;
  border: none;
  border-radius: {tag_r}px;
  background-color: transparent;
  color: @minga_text_muted;
  font-size: {body}px;
}}
button.minga-onboarding-integrations-harness-btn:hover {{
  background-color: alpha(@minga_text, 0.06);
  color: @minga_text;
}}
button.minga-onboarding-integrations-harness-btn.minga-onboarding-integrations-harness-selected {{
  color: @minga_text;
  font-weight: 500;
}}
button.minga-onboarding-integrations-harness-btn.minga-onboarding-integrations-harness-selected:backdrop {{
  color: @minga_text_muted;
}}
button.minga-onboarding-integrations-harness-btn:disabled {{
  opacity: 0.55;
}}
.minga-onboarding-integrations-harness-unavailable {{
  min-height: {btn_cmp_h}px;
  padding: 0 {hairline}px;
  background-color: transparent;
  color: @minga_text_muted;
  font-size: {body}px;
}}
.minga-onboarding-integrations-ring {{
  min-width: {sm}px;
  min-height: {sm}px;
  border-radius: 999px;
  border: 1px solid alpha(@minga_border, 0.72);
  background-color: transparent;
}}
.minga-onboarding-integrations-harness-footnote {{
  font-size: {small}px;
  color: @minga_text_muted;
}}
entry.minga-onboarding-integrations-entry-error {{
  border-color: alpha(@minga_failure, 0.72);
}}
entry.minga-onboarding-integrations-entry-error:focus-within {{
  border-color: @minga_failure;
}}
entry.minga-onboarding-integrations-entry-error:backdrop {{
  border-color: alpha(@minga_border, 0.55);
}}
button.minga-onboarding-integrations-add-btn {{
  min-height: {btn_sec_h}px;
  padding: 0 10px;
  border-radius: {btn_r}px;
  background-color: @minga_surface_bar;
  border: 1px solid alpha(@minga_border, 0.34);
  color: @minga_text;
  font-size: {body}px;
  font-weight: 500;
}}
button.minga-onboarding-integrations-add-btn:hover {{
  background-color: alpha(@minga_text, 0.10);
  border-color: alpha(@minga_border, 0.55);
}}
button.minga-onboarding-integrations-add-btn:disabled {{
  opacity: 0.55;
  color: @minga_text_muted;
  background-color: @minga_surface_bar;
}}
.minga-onboarding-root.minga-light-theme .minga-onboarding-integrations-segmented {{
  border-color: alpha(@minga_border, 0.55);
}}
.minga-onboarding-root.minga-light-theme entry.minga-onboarding-integrations-entry-error {{
  border-color: @minga_failure;
}}
.minga-onboarding-extras-locked {{
  opacity: 0.55;
}}
.minga-onboarding-extras-top-card {{
  padding: {lg}px;
  border-radius: {card_r}px;
  background-color: @minga_surface;
  border: 1px solid alpha(@minga_border, 0.42);
  color: @minga_text;
}}
.minga-onboarding-root.minga-light-theme .minga-onboarding-extras-top-card {{
  border-color: alpha(@minga_border, 0.55);
}}
.minga-onboarding-extras-ext-card {{
  padding: {lg}px 14px;
  border-radius: {card_r}px;
  background-color: @minga_surface;
  border: 1px solid alpha(@minga_border, 0.42);
  color: @minga_text;
}}
.minga-onboarding-root.minga-light-theme .minga-onboarding-extras-ext-card {{
  border-color: alpha(@minga_border, 0.55);
}}
button.minga-onboarding-extras-check-btn {{
  min-height: {btn_cmp_h}px;
  padding: 0;
  border: none;
  border-radius: {tag_r}px;
  background-color: transparent;
  color: @minga_text_muted;
  font-size: {body}px;
}}
button.minga-onboarding-extras-check-btn:hover {{
  background-color: alpha(@minga_text, 0.05);
  color: @minga_text;
}}
button.minga-onboarding-extras-check-btn.minga-onboarding-extras-check-selected {{
  color: @minga_text;
  font-weight: 500;
}}
button.minga-onboarding-extras-check-btn.minga-onboarding-extras-check-selected:backdrop {{
  color: @minga_text_muted;
}}
button.minga-onboarding-extras-check-btn:disabled {{
  opacity: 0.55;
}}
.minga-onboarding-extras-info-icon {{
  color: @minga_text_muted;
}}
.minga-onboarding-extras-info-icon:hover {{
  color: @minga_text;
}}
.minga-onboarding-extras-info-icon:backdrop {{
  color: alpha(@minga_text_muted, 0.72);
}}
.minga-onboarding-extras-approval-seg {{
  min-height: {seg_h}px;
  border-radius: {btn_r}px;
  background-color: @minga_surface_bar;
  border: 1px solid alpha(@minga_border, 0.36);
}}
.minga-onboarding-root.minga-light-theme .minga-onboarding-extras-approval-seg {{
  border-color: alpha(@minga_border, 0.55);
}}
button.minga-onboarding-extras-approval-btn {{
  min-height: {seg_h}px;
  padding: 0 10px;
  border: none;
  border-radius: 0;
  background-color: transparent;
  color: @minga_text_muted;
  font-size: {body}px;
  font-weight: 500;
}}
button.minga-onboarding-extras-approval-btn:hover {{
  background-color: alpha(@minga_text, 0.08);
  color: @minga_text;
}}
button.minga-onboarding-extras-approval-btn.minga-onboarding-extras-seg-active {{
  background-color: @minga_focus;
  color: @minga_surface_bar;
  font-weight: 600;
}}
button.minga-onboarding-extras-approval-btn.minga-onboarding-extras-seg-active:backdrop {{
  background-color: alpha(@minga_border, 0.45);
  color: @minga_text_muted;
}}
button.minga-onboarding-extras-approval-btn:disabled {{
  opacity: 0.55;
}}
button.minga-onboarding-extras-approval-btn + button.minga-onboarding-extras-approval-btn {{
  border-left: 1px solid alpha(@minga_border, 0.28);
}}
.minga-onboarding-extras-source-seg {{
  min-height: {seg_cmp_h}px;
  border-radius: {btn_r}px;
  background-color: @minga_surface_bar;
  border: 1px solid alpha(@minga_border, 0.36);
}}
.minga-onboarding-root.minga-light-theme .minga-onboarding-extras-source-seg {{
  border-color: alpha(@minga_border, 0.55);
}}
button.minga-onboarding-extras-source-btn {{
  min-height: {seg_cmp_h}px;
  padding: 0 {md}px;
  border: none;
  border-radius: 0;
  background-color: transparent;
  color: @minga_text_muted;
  font-size: {small}px;
  font-weight: 500;
}}
button.minga-onboarding-extras-source-btn:hover {{
  background-color: alpha(@minga_text, 0.08);
  color: @minga_text;
}}
button.minga-onboarding-extras-source-btn.minga-onboarding-extras-seg-active {{
  background-color: @minga_focus;
  color: @minga_surface_bar;
  font-weight: 600;
}}
button.minga-onboarding-extras-source-btn.minga-onboarding-extras-seg-active:backdrop {{
  background-color: alpha(@minga_border, 0.45);
  color: @minga_text_muted;
}}
button.minga-onboarding-extras-source-btn:disabled {{
  opacity: 0.55;
}}
button.minga-onboarding-extras-source-btn + button.minga-onboarding-extras-source-btn {{
  border-left: 1px solid alpha(@minga_border, 0.28);
}}
.minga-onboarding-extras-badge {{
  min-height: 20px;
  padding: 0 {sm}px;
  border-radius: {tag_r}px;
  background-color: alpha(@minga_text, 0.06);
  color: @minga_text_muted;
  font-size: {caption}px;
  font-weight: 500;
}}
.minga-onboarding-extras-badge-done {{
  background-color: alpha(@minga_done, 0.14);
  color: @minga_done;
}}
.minga-onboarding-extras-badge-done:backdrop {{
  background-color: alpha(@minga_border, 0.16);
  color: @minga_text_muted;
}}
.minga-onboarding-extras-badge-warning {{
  background-color: alpha(@minga_warning, 0.14);
  color: @minga_warning;
}}
.minga-onboarding-extras-badge-warning:backdrop {{
  background-color: alpha(@minga_border, 0.16);
  color: @minga_text_muted;
}}
.minga-onboarding-extras-badge-blocked {{
  background-color: alpha(@minga_border, 0.18);
  color: @minga_text_muted;
}}
.minga-onboarding-extras-sandbox-unavailable {{
  padding: {sm}px {md}px;
  border-radius: {btn_r}px;
  background-color: alpha(@minga_warning, 0.12);
  border: 1px solid alpha(@minga_warning, 0.42);
  color: @minga_warning;
  font-size: {small}px;
}}
.minga-onboarding-extras-sandbox-unavailable:backdrop {{
  border-color: alpha(@minga_border, 0.45);
  background-color: alpha(@minga_border, 0.12);
  color: @minga_text_muted;
}}
.minga-onboarding-extras-restart-banner {{
  padding: {sm}px 10px;
  border-radius: {btn_r}px;
  background-color: alpha(@minga_warning, 0.12);
  border: 1px solid alpha(@minga_warning, 0.42);
  color: @minga_warning;
  font-size: {small}px;
}}
.minga-onboarding-extras-restart-banner:backdrop {{
  border-color: alpha(@minga_border, 0.45);
  background-color: alpha(@minga_border, 0.12);
  color: @minga_text_muted;
}}
.minga-onboarding-extras-checklist {{
  margin-top: 10px;
  padding: 0 {xs}px;
}}
.minga-onboarding-extras-checklist-header {{
  font-size: {small}px;
  font-weight: 600;
  letter-spacing: 0.06em;
  color: @minga_text_muted;
}}
.minga-onboarding-extras-checklist-header-failed {{
  font-size: {small}px;
  font-weight: 600;
  letter-spacing: 0.06em;
  color: @minga_failure;
}}
.minga-onboarding-extras-checklist-header-failed:backdrop {{
  color: @minga_text_muted;
}}
.minga-onboarding-extras-checklist-header-done {{
  font-size: {small}px;
  font-weight: 600;
  letter-spacing: 0.06em;
  color: @minga_done;
}}
.minga-onboarding-extras-checklist-header-done:backdrop {{
  color: @minga_text_muted;
}}
.minga-onboarding-extras-task-label {{
  font-size: {small}px;
  color: @minga_text;
}}
.minga-onboarding-extras-task-label-muted {{
  font-size: {small}px;
  color: @minga_text_muted;
}}
.minga-onboarding-extras-task-label-failed {{
  font-size: {small}px;
  color: @minga_failure;
}}
.minga-onboarding-extras-task-label-failed:backdrop {{
  color: @minga_text_muted;
}}
.minga-onboarding-extras-task-error {{
  padding-left: 20px;
  font-size: {small}px;
  color: @minga_failure;
}}
.minga-onboarding-extras-task-error:backdrop {{
  color: @minga_text_muted;
}}
.minga-onboarding-extras-task-detail {{
  padding-left: 20px;
  font-size: {small}px;
  color: @minga_text_muted;
}}
.minga-onboarding-extras-task-meta {{
  font-size: {caption}px;
  color: @minga_text_muted;
}}
.minga-onboarding-extras-icon-pending {{
  color: @minga_border;
}}
.minga-onboarding-extras-icon-blocked {{
  color: alpha(@minga_border, 0.72);
}}
.minga-onboarding-extras-icon-done {{
  color: @minga_done;
}}
.minga-onboarding-extras-icon-done:backdrop {{
  color: @minga_text_muted;
}}
.minga-onboarding-extras-icon-warning {{
  color: @minga_warning;
}}
.minga-onboarding-extras-icon-warning:backdrop {{
  color: @minga_text_muted;
}}
.minga-onboarding-extras-icon-failed {{
  color: @minga_failure;
}}
.minga-onboarding-extras-icon-failed:backdrop {{
  color: @minga_text_muted;
}}
.minga-onboarding-extras-footer-running {{
  font-size: {body}px;
  color: @minga_text_muted;
}}
.minga-onboarding-extras-footer-failed {{
  font-size: {body}px;
  font-weight: 500;
  color: @minga_failure;
}}
.minga-onboarding-extras-footer-failed:backdrop {{
  color: @minga_text_muted;
}}
.minga-onboarding-extras-footer-done {{
  font-size: {body}px;
  font-weight: 500;
  color: @minga_done;
}}
.minga-onboarding-extras-footer-done:backdrop {{
  color: @minga_text_muted;
}}
"
    )
}

fn file_tree() -> String {
    let (pixel, xs, sm, lg, xl) = (
        spacing::PIXEL,
        spacing::XS,
        spacing::SM,
        spacing::LG,
        spacing::XL,
    );
    let (sm_r, md_r) = (radius::SM, radius::MD);
    let (caption, small, body, emphasis) = (
        TypeStep::Caption.px(),
        TypeStep::Small.px(),
        TypeStep::Body.px(),
        TypeStep::Emphasis.px(),
    );
    let header_h = metrics::pane_header::HEIGHT_PX;
    let header_tint = metrics::pane_header::FOCUSED_SURFACE_BAR_TINT_OPACITY;
    let header_focus = metrics::pane_header::FOCUS_UNDERLINE_HEIGHT_PX;
    let row_h = 26;
    format!(
        "
.minga-file-tree-sidebar {{
  background-color: @minga_surface_bar;
  box-shadow: inset -{pixel}px 0 alpha(@minga_border, 0.45);
}}
.minga-file-tree-header {{
  min-height: {header_h}px;
  padding: 0 {sm}px 0 {lg}px;
  background-color: @minga_surface_bar;
  box-shadow: inset 0 -{pixel}px alpha(@minga_border, 0.35);
}}
.minga-file-tree-sidebar.minga-file-tree-focused:not(:backdrop) .minga-file-tree-header,
.minga-file-tree-sidebar.minga-file-tree-native-focus:not(:backdrop) .minga-file-tree-header {{
  background-color: mix(@minga_surface, @minga_surface_bar, {header_tint});
  box-shadow: inset 0 -{header_focus}px @minga_focus;
}}
.minga-file-tree-nerd-icon {{
  font-family: \"Symbols Nerd Font Mono\", monospace;
  font-size: {body}px;
}}
.minga-file-tree-header-icon-glyph {{ color: @minga_focus; }}
.minga-file-tree-header-title {{
  font-size: {body}px;
  font-weight: 600;
  color: @minga_text;
}}
.minga-file-tree-header-branch-icon {{ color: alpha(@minga_text_muted, 0.72); }}
.minga-file-tree-header-branch {{
  font-size: {body}px;
  color: alpha(@minga_text, 0.56);
}}
.minga-file-tree-header-btn,
menubutton.minga-file-tree-header-more > button {{
  min-width: 24px;
  min-height: 28px;
  padding: 0;
  border: none;
  border-radius: {sm_r}px;
  background-color: transparent;
  color: alpha(@minga_text_muted, 0.78);
}}
.minga-file-tree-header-btn:hover,
menubutton.minga-file-tree-header-more > button:hover {{
  background-color: alpha(@minga_text, 0.08);
  color: @minga_text;
}}
.minga-file-tree-close-label {{
  font-size: {small}px;
  color: @minga_text_muted;
}}
.minga-file-tree-list {{
  background-color: transparent;
  padding-top: 2px;
}}
.minga-file-tree-row-container {{
  min-height: {row_h}px;
  color: alpha(@minga_border, 0.85);
}}
.minga-file-tree-row-container:hover .minga-file-tree-row-bg:not(.minga-file-tree-selected):not(.minga-file-tree-editing) {{
  background-color: alpha(@minga_text, 0.06);
}}
.minga-file-tree-row-bg {{
  min-height: {row_h}px;
  border-radius: {sm_r}px;
  margin-left: {xs}px;
  margin-right: {xs}px;
}}
.minga-file-tree-row-bg.minga-file-tree-selected {{
  background-color: alpha(@minga_focus, 0.12);
}}
.minga-file-tree-row-bg.minga-file-tree-selected.minga-file-tree-focused {{
  background-color: alpha(@minga_focus, 0.24);
}}
.minga-file-tree-sidebar:backdrop .minga-file-tree-row-bg.minga-file-tree-selected.minga-file-tree-focused {{
  background-color: alpha(@minga_focus, 0.12);
}}
.minga-file-tree-row-bg.minga-file-tree-editing {{
  background-color: alpha(@minga_focus, 0.24);
}}
.minga-file-tree-row-bg.minga-file-tree-heat-0 {{ background-color: alpha(@minga_info, 0.16); }}
.minga-file-tree-row-bg.minga-file-tree-heat-1 {{ background-color: alpha(@minga_info, 0.09); }}
.minga-file-tree-row-bg.minga-file-tree-heat-3 {{ background-color: alpha(@minga_warning, 0.09); }}
.minga-file-tree-row-bg.minga-file-tree-heat-4 {{ background-color: alpha(@minga_warning, 0.16); }}
.minga-file-tree-row-bg.minga-file-tree-active {{
  color: @minga_focus;
}}
.minga-file-tree-row-container drawingarea.minga-file-tree-active {{
  color: @minga_focus;
}}
button.minga-file-tree-chevron {{
  min-width: 14px;
  min-height: {row_h}px;
  padding: 0;
  border: none;
  background-color: transparent;
  font-size: {caption}px;
  font-weight: 600;
  color: alpha(@minga_text, 0.50);
}}
button.minga-file-tree-chevron:hover {{
  color: @minga_text;
}}
button.minga-file-tree-chevron-animated > label {{
  transition: transform 150ms ease-in-out;
}}
button.minga-file-tree-chevron-expanded > label {{
  transform: rotate(90deg);
}}
button.minga-file-tree-row {{
  min-height: {row_h}px;
  padding: 0 {sm}px 0 0;
  border: none;
  background-color: transparent;
}}
.minga-file-tree-icon {{
  font-family: \"Symbols Nerd Font Mono\", monospace;
  font-size: {emphasis}px;
  color: @minga_text_muted;
}}
.minga-file-tree-name {{
  font-size: {emphasis}px;
  color: @minga_text;
}}
.minga-file-tree-dir .minga-file-tree-name {{
  color: @minga_text;
  font-weight: 500;
}}
.minga-file-tree-active .minga-file-tree-name {{
  color: @minga_focus;
  font-weight: 600;
}}
.minga-file-tree-selected .minga-file-tree-name,
.minga-file-tree-selected .minga-file-tree-icon {{
  color: @minga_text;
}}
entry.minga-file-tree-edit-entry {{
  min-height: 20px;
  padding: 0 {xs}px;
  border-radius: {sm_r}px;
  background-color: @minga_surface;
  border: {pixel}px solid @minga_focus;
  color: @minga_text;
  caret-color: @minga_focus;
  font-size: {emphasis}px;
}}
entry.minga-file-tree-edit-entry text selection {{
  background-color: alpha(@minga_focus, 0.35);
  color: @minga_text;
}}
.minga-file-tree-diag {{
  font-size: {body}px;
  font-weight: 700;
}}
.minga-file-tree-diag-error {{ color: @minga_failure; }}
.minga-file-tree-diag-warning {{ color: @minga_warning; }}
.minga-file-tree-diag-info {{ color: @minga_info; }}
.minga-file-tree-diag-hint {{ color: @minga_text_muted; font-weight: 500; }}
.minga-file-tree-dirty {{
  font-size: {small}px;
  font-weight: 700;
  color: @minga_warning;
}}
.minga-file-tree-git-dot {{
  min-width: 7px;
  min-height: 7px;
  border-radius: 999px;
}}
.minga-file-tree-git-dot-conflict {{
  min-width: 8px;
  min-height: 8px;
}}
.minga-file-tree-git-modified {{ background-color: @minga_warning; }}
.minga-file-tree-git-staged {{ background-color: @minga_done; }}
.minga-file-tree-git-untracked {{ background-color: @minga_info; }}
.minga-file-tree-git-conflict {{ background-color: @minga_failure; }}
.minga-file-tree-git-renamed {{ background-color: @minga_done; }}
.minga-file-tree-git-deleted {{ background-color: @minga_failure; }}
.minga-file-tree-state {{
  padding: {xl}px;
}}
.minga-file-tree-state-title {{
  font-size: {emphasis}px;
  font-weight: 600;
  color: @minga_text;
}}
.minga-file-tree-state-subtitle {{
  font-size: {body}px;
  color: @minga_text_muted;
}}
button.minga-file-tree-state-btn {{
  min-height: 28px;
  padding: 0 {lg}px;
  border-radius: {md_r}px;
  background-color: @minga_focus;
  color: @minga_surface;
  font-size: {body}px;
  font-weight: 600;
}}
button.minga-file-tree-state-btn:hover {{
  opacity: 0.90;
}}
.minga-file-tree-empty {{
  padding: {lg}px;
}}
.minga-file-tree-empty button.minga-structured-list-row {{
  min-height: {row_h}px;
  padding: 0 {sm}px;
  border-radius: {sm_r}px;
}}
"
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::style::roles::{Rgb, bundled_themes};

    fn any_roles() -> RoleColors {
        RoleColors::from_fn(|_| Rgb(1, 2, 3))
    }

    #[test]
    fn every_role_is_a_named_colour() {
        let defs = define_colours(&any_roles());
        for role in ColorRole::ALL {
            assert!(defs.contains(&format!("@define-color minga_{} #010203;", role.id())));
        }
    }

    #[test]
    fn the_rules_hold_no_colour_literal() {
        let rules = rules();
        assert!(!rules.contains('#'), "a hex colour in the rules");
        assert!(!rules.contains("rgb"), "an rgb() colour in the rules");
        assert!(!rules.contains("hsl"), "an hsl() colour in the rules");
    }

    #[test]
    fn the_rules_name_only_defined_colours() {
        let rules = rules();
        let defined: Vec<String> = ColorRole::ALL.iter().map(|r| colour_name(*r)).collect();
        for word in rules.split('@').skip(1) {
            // A keyframe at-rule declares an animation, not a named colour.
            if word.starts_with("keyframes ") {
                continue;
            }
            let name: String = word
                .chars()
                .take_while(|c| c.is_ascii_alphanumeric() || *c == '_')
                .collect();
            assert!(defined.contains(&name), "@{name} is not a role");
        }
    }

    #[test]
    fn a_new_role_map_changes_only_the_definitions() {
        let themes = bundled_themes().expect("fixture parses");
        let (a, b) = (stylesheet(&themes[0].roles), stylesheet(&themes[2].roles));
        assert_ne!(a, b);
        assert_eq!(
            a.split_once("/* Values").map(|s| s.1),
            b.split_once("/* Values").map(|s| s.1)
        );
    }

    #[test]
    fn the_built_in_window_controls_get_the_close_look_focused_and_unfocused() {
        let rules = rules();
        for selector in [
            ".minga-headerbar windowcontrols button {",
            ".minga-headerbar windowcontrols button:backdrop {",
            ".minga-frame {",
            "window.csd {",
            "window.csd:backdrop {",
            ".minga-wordmark {",
            ".minga-title {",
            ".minga-content {",
        ] {
            assert!(rules.contains(selector), "no rule for `{selector}`");
        }
    }

    #[test]
    fn disabled_review_button_dims_once_with_opacity_only() {
        let rules = rules();
        let selector = ".minga-modeline button.minga-review-btn:disabled {";
        let (_, after) = rules
            .split_once(selector)
            .expect("disabled review button rule should exist");
        let body = after
            .split_once('}')
            .map(|(body, _)| body)
            .expect("disabled review button rule should close");
        assert!(
            body.contains("color: @minga_text;") && body.contains("opacity: 0.4;"),
            "expected full text colour with single 0.4 opacity, got: {body}"
        );
        assert!(
            !body.contains("alpha("),
            "disabled review button should not combine alpha() with opacity: {body}"
        );
        assert!(
            rules.contains(
                ".minga-modeline button.minga-review-btn:disabled label { color: inherit; }"
            ),
            "child labels inside disabled review buttons must inherit colour instead of applying label:disabled alpha"
        );
    }

    #[test]
    fn which_key_docked_tray_and_row_pills_match_v41_tokens() {
        let rules = rules();
        for selector in [
            ".minga-which-key {",
            ".minga-wk-header {",
            "button.minga-wk-crumb, .minga-wk-crumb {",
            ".minga-wk-crumb.minga-wk-crumb-active,",
            "button.minga-wk-hint {",
            ".minga-wk-list row.minga-wk-row {",
            "minga-which-key-flow {",
        ] {
            assert!(rules.contains(selector), "missing CSS rule `{selector}`");
        }
        let (_, after) = rules
            .split_once(".minga-which-key {")
            .expect("which-key rule exists");
        let body = after
            .split_once('}')
            .map(|(body, _)| body)
            .expect("which-key rule closes");
        assert!(
            body.contains("border-radius: 8px 8px 0 0;") && body.contains("padding: 0;"),
            "docked tray must round only top corners and have zero outer padding: {body}"
        );
    }

    #[test]
    fn minibuffer_bar_divides_only_when_candidates_are_shown_and_dims_in_backdrop() {
        let rules = rules();
        let (_, bar_after) = rules
            .split_once(".minga-mb-bar {")
            .expect("mb bar rule exists");
        let bar_body = bar_after
            .split_once('}')
            .map(|(body, _)| body)
            .expect("mb bar rule closes");
        assert!(
            !bar_body.contains("border-top"),
            "single-row bar must not stack a second border-top onto .minga-minibuffer: {bar_body}"
        );
        assert!(rules.contains(".minga-mb-bar.minga-mb-divided {"));
        assert!(rules.contains(".minga-mb-candidates row:selected .minga-mb-desc {"));
        assert!(rules.contains(".minga-mb-candidates row:selected .minga-mb-annotation {"));
        assert!(rules.contains(".minga-minibuffer:backdrop .minga-mb-candidates row {"));
    }

    #[test]
    fn approval_and_question_card_rules_define_states_and_recommended_pill() {
        let rules = rules();
        for selector in [
            ".minga-approval-card {",
            ".minga-diff-added {",
            ".minga-diff-removed {",
            "button.minga-approval-btn.minga-approval-btn-primary {",
            ".minga-question-card {",
            ".minga-question-card.minga-question-unfocused {",
            ".minga-question-asks {",
            ".minga-question-recommended {",
            "button.minga-question-submit {",
        ] {
            assert!(rules.contains(selector), "missing CSS rule `{selector}`");
        }
        assert!(
            !rules.contains(".minga-approval-resolved") && !rules.contains(".minga-approval-badge"),
            "approval card must not define frontend status badge or resolved card rules"
        );
        // Recommended pill must never use accent, needs-you, or mode-pill colours.
        let (_, rec_after) = rules
            .split_once(".minga-question-recommended {")
            .expect("recommended rule exists");
        let rec_body = rec_after
            .split_once('}')
            .map(|(b, _)| b)
            .expect("recommended rule closes");
        assert!(
            !rec_body.contains("@minga_focus") && !rec_body.contains("@minga_needs_you"),
            "recommended pill must be neutral: {rec_body}"
        );
        // Submit pill shares the hint buttons' vertical height (1px padding + 1px border = 2px per side) and small font step.
        let (_, submit_after) = rules
            .split_once("button.minga-question-submit {")
            .expect("submit rule exists");
        let submit_body = submit_after
            .split_once('}')
            .map(|(b, _)| b)
            .expect("submit rule closes");
        assert!(
            submit_body.contains("min-height: 0;")
                && submit_body.contains(&format!(
                    "padding: {}px {}px;",
                    spacing::PIXEL,
                    spacing::MD
                ))
                && submit_body.contains(&format!("font-size: {}px;", TypeStep::Small.px()))
                && submit_body.contains("font-weight: 600;"),
            "submit pill must match hint height and small font step while keeping semibold weight: {submit_body}"
        );
    }

    #[test]
    fn light_theme_conversation_cards_and_approval_hints_have_dedicated_rules() {
        let rules = rules();
        for selector in [
            ".minga-agent-chat.minga-light-theme .minga-agent-turn-you,",
            ".minga-subagent-peek.minga-light-theme .minga-agent-turn-you {",
            ".minga-agent-chat.minga-light-theme .minga-agent-turn-you:backdrop,",
            ".minga-subagent-peek.minga-light-theme .minga-agent-turn-you:backdrop {",
            ".minga-agent-chat.minga-light-theme .minga-agent-sent-now,",
            ".minga-subagent-peek.minga-light-theme .minga-agent-sent-now {",
            ".minga-agent-chat.minga-light-theme .minga-approval-card,",
            ".minga-subagent-peek.minga-light-theme .minga-approval-card {",
            ".minga-agent-chat.minga-light-theme .minga-approval-card.minga-approval-unfocused,",
            ".minga-subagent-peek.minga-light-theme .minga-approval-card.minga-approval-unfocused {",
            ".minga-agent-chat.minga-light-theme .minga-approval-card:backdrop,",
            ".minga-subagent-peek.minga-light-theme .minga-approval-card:backdrop,",
            ".minga-approval-hint-key {",
        ] {
            assert!(rules.contains(selector), "missing CSS rule `{selector}`");
        }
        assert!(
            !rules.contains(".minga-approval-hint-keycap"),
            "approval key hint must render plain inline glyphs without boxed keycap rules"
        );
        let (_, light_turn_after) = rules
            .split_once(".minga-subagent-peek.minga-light-theme .minga-agent-turn-you {")
            .expect("light user card rule exists");
        let light_turn_body = light_turn_after
            .split_once('}')
            .map(|(b, _)| b)
            .expect("light user card rule closes");
        assert!(light_turn_body.contains(&conversation::USER_CARD_FILL_OPACITY_LIGHT.to_string()));
        assert!(
            light_turn_body.contains(&conversation::USER_CARD_BORDER_OPACITY_LIGHT.to_string())
        );
    }

    #[test]
    fn tasks_drawer_rules_cover_states_selection_and_backdrop() {
        let rules = rules();
        for selector in [
            ".minga-tasks-editor-dimming {",
            ".minga-tasks-drawer {",
            ".minga-tasks-drawer.minga-tasks-focused {",
            ".minga-tasks-drawer:backdrop,",
            ".minga-tasks-row-wrap.minga-tasks-row-selected {",
            ".minga-tasks-row-wrap.minga-tasks-row-unfocused {",
            ".minga-tasks-edge-needs_you {",
            ".minga-tasks-prompt {",
        ] {
            assert!(rules.contains(selector), "missing CSS rule `{selector}`");
        }
    }

    #[test]
    fn task_review_direction_a_rules_cover_rail_card_pills_and_diff_box() {
        let rules = rules();
        for selector in [
            ".minga-review-header-rail {",
            ".minga-review-focused .minga-review-header-rail {",
            ".minga-review-rail-underline {",
            "button.minga-review-close-pill {",
            ".minga-review-key-glyph {",
            ".minga-review-summary-card {",
            ".minga-review-pill-bar {",
            "button.minga-review-decision-pill {",
            "button.minga-review-decision-pill.minga-review-pill-keep {",
            "button.minga-review-decision-pill.minga-review-pill-diff-active {",
            ".minga-review-pinned-divider {",
            ".minga-review-diff-box {",
            ".minga-review-diff-line {",
            ".minga-review-diff-hunk {",
            ".minga-review-file-badge {",
        ] {
            assert!(rules.contains(selector), "missing CSS rule `{selector}`");
        }
    }

    #[test]
    fn agent_activity_rail_sticky_and_milestone_rules_present() {
        let rules = rules();
        for selector in [
            ".minga-agent-rail {",
            ".minga-agent-rail-header {",
            "button.minga-agent-rail-toggle-btn {",
            ".minga-agent-rail-body {",
            ".minga-agent-rail-body.minga-agent-rail-body-working {",
            ".minga-agent-rail-body.minga-agent-rail-body-failed {",
            ".minga-agent-chat .minga-agent-rail button.minga-agent-tool-row-btn,",
            ".minga-agent-chat .minga-agent-rail button.minga-agent-tool-chevron-btn,",
            ".minga-agent-chat .minga-agent-rail button.minga-agent-tool-icon-btn,",
            ".minga-agent-chat .minga-agent-rail button.minga-agent-source-link { min-height:",
            ".minga-agent-chat .minga-agent-rail button.minga-agent-source-link { font-size:",
            ".minga-agent-rail-row-working {",
            ".minga-agent-step-working {",
            ".minga-agent-step-failed {",
            ".minga-agent-step-idle {",
            ".minga-agent-tool-detail.minga-agent-tool-detail-failed {",
            ".minga-agent-milestone-row {",
            ".minga-agent-milestone-rule {",
            ".minga-agent-system-error {",
            ".minga-agent-sticky-wrap {",
            "button.minga-agent-sticky-bar {",
            ".minga-agent-queue-preview-secondary {",
        ] {
            assert!(rules.contains(selector), "missing CSS rule `{selector}`");
        }
    }

    #[test]
    fn pane_header_rules_cover_jump_bar_focus_breadcrumbs_and_review() {
        let rules = rules();
        for selector in [
            ".minga-pane-header {",
            ".minga-pane-header.minga-pane-header-focused {",
            ".minga-pane-header.minga-pane-header-unfocused {",
            ".minga-pane-header:backdrop {",
            ".minga-pane-header-rail {",
            ".minga-pane-header-underline {",
            ".minga-pane-header-focused.minga-pane-header-file .minga-pane-header-underline {",
            ".minga-pane-header-focused.minga-pane-header-agent .minga-pane-header-underline {",
            ".minga-pane-header-breadcrumbs {",
            ".minga-pane-header-primary {",
            ".minga-pane-header-dot {",
            ".minga-pane-header-review {",
        ] {
            assert!(rules.contains(selector), "missing CSS rule `{selector}`");
        }
    }

    #[test]
    fn act_menu_rules_cover_roles_selection_disabled_and_backdrop() {
        let rules = rules();
        for selector in [
            ".minga-act-scrim {",
            ".minga-act-panel {",
            ".minga-act-panel:backdrop {",
            ".minga-act-role-neutral .minga-act-edge {",
            ".minga-act-role-minga .minga-act-edge {",
            ".minga-act-role-failure .minga-act-edge {",
            "button.minga-act-filter {",
            "button.minga-act-decision {",
            "button.minga-act-decision.minga-act-decision-compact {",
            "button.minga-act-row {",
            "button.minga-structured-list-footer-action {",
            "button.minga-act-decision:disabled,",
            "button.minga-act-decision:disabled label,",
            ".minga-act-role-minga button.minga-act-decision.minga-act-selected {",
            ".minga-act-role-minga button.minga-act-row.minga-act-selected {",
            ".minga-act-empty {",
        ] {
            assert!(rules.contains(selector), "missing CSS rule `{selector}`");
        }
    }

    #[test]
    fn composer_primary_backdrop_does_not_override_disabled_ghost_style() {
        let rules = rules();
        assert!(rules.contains("button.minga-composer-primary:disabled {"));
        assert!(rules.contains("button.minga-composer-primary:not(:disabled):backdrop {"));
        assert!(!rules.contains("button.minga-composer-primary:backdrop {"));
    }

    #[test]
    fn picker_rules_cover_popup_switcher_tones_and_backdrop_without_literal_colours() {
        let rules = rules();
        for selector in [
            ".minga-picker-surface {",
            ".minga-picker-surface.minga-picker-open {",
            ".minga-picker-surface.minga-picker-instant {",
            ".minga-picker-popup {",
            ".minga-picker-popup.minga-picker-empty-panel {",
            ".minga-picker-switcher {",
            ".minga-picker-switcher-header {",
            "entry.minga-picker-query {",
            ".minga-picker-list row.minga-picker-section {",
            ".minga-picker-list row.minga-picker-row {",
            ".minga-picker-list row.minga-picker-row.minga-picker-row-selected {",
            ".minga-picker-chip.minga-picker-tone-ready {",
            ".minga-picker-chip.minga-picker-tone-warn {",
            ".minga-picker-chip.minga-picker-tone-error {",
            ".minga-picker-chip.minga-picker-tone-checking,",
            ".minga-picker-surface:backdrop .minga-picker-list row.minga-picker-row.minga-picker-row-selected {",
        ] {
            assert!(rules.contains(selector), "missing CSS rule `{selector}`");
        }
        assert!(!rules.contains('#'));
        assert!(!rules.contains("rgb("));
        assert!(!rules.contains("rgba("));
        assert!(!rules.contains("hsl("));
    }

    #[test]
    fn home_and_new_project_modal_rules_follow_token_and_shape_guardrails() {
        let rules = rules();
        for selector in [
            ".minga-home-surface {",
            ".minga-home-composer {",
            ".minga-home-composer.minga-home-composer-focused {",
            ".minga-home-composer.minga-home-composer-focused:backdrop {",
            ".minga-home-composer-drop-overlay:drop(active) > .minga-home-composer {",
            ".minga-drop-outline.minga-home-drop-outline {",
            "flowbox.minga-home-attachments {",
            ".minga-home-attachment-chip {",
            "button.minga-home-attachment-remove {",
            ".minga-home-drop-refusal {",
            ".minga-home-target-tag.minga-home-target-scratch {",
            "button.minga-home-provider-btn.minga-home-connect-provider {",
            "button.minga-home-send {",
            "button.minga-home-send:disabled {",
            "button.minga-home-action,",
            "button.minga-home-action.minga-home-action-primary,",
            ".minga-home-card {",
            ".minga-home-chats-card {",
            ".minga-home-card-header {",
            ".minga-home-card-footer {",
            "button.minga-home-footer-btn {",
            "button.minga-home-footer-btn.minga-home-footer-btn-focused {",
            "button.minga-home-footer-btn.minga-home-footer-btn-focused:backdrop {",
            ".minga-home-badge-needs-you {",
            ".minga-home-badge-working {",
            ".minga-home-badge-done {",
            ".minga-home-tag {",
            "button.minga-home-row.minga-home-row-needs-you {",
            "button.minga-home-row.minga-home-row-focused {",
            "button.minga-home-row.minga-home-row-focused:backdrop {",
            ".minga-home-surface.minga-light-theme .minga-home-card {",
            ".minga-new-project-scrim {",
            ".minga-new-project-card {",
            ".minga-new-project-card.minga-new-project-error {",
            ".minga-new-project-card.minga-new-project-submitting {",
            ".minga-new-project-header {",
            ".minga-new-project-body {",
            ".minga-new-project-banner-existing {",
            ".minga-new-project-banner-submitting {",
            ".minga-new-project-banner-error {",
            "button.minga-new-project-btn {",
            "button.minga-new-project-primary {",
            "button.minga-new-project-primary:disabled {",
            "button.minga-new-project-primary:not(:disabled):backdrop {",
            ".minga-new-project-scrim.minga-light-theme .minga-new-project-card {",
        ] {
            assert!(rules.contains(selector), "missing CSS rule `{selector}`");
        }
        // Plain surface card body with border hairline (no tint formula).
        let (_, card_after) = rules
            .split_once(".minga-home-card {")
            .expect("home card rule exists");
        let card_body = card_after
            .split_once('}')
            .map(|(b, _)| b)
            .expect("home card rule closes");
        assert!(
            card_body.contains("background-color: @minga_surface;"),
            "home card body must be plain @minga_surface: {card_body}"
        );
        // Zero keycap box styling on Home or dialog shortcuts.
        for key_sel in [
            ".minga-home-shortcut {",
            ".minga-home-legend-key {",
            ".minga-new-project-key {",
        ] {
            let (_, after) = rules.split_once(key_sel).expect("key rule exists");
            let body = after
                .split_once('}')
                .map(|(b, _)| b)
                .expect("key rule closes");
            assert!(
                !body.contains("background") && !body.contains("border"),
                "shortcut rule `{key_sel}` must not draw a keycap box: {body}"
            );
        }
        // Radius.md (6px) on clickable rectangular buttons.
        assert!(rules.contains(&format!("border-radius: {}px;", radius::MD)));
        // Leading 3px focus bar overrides unfocused needs_you bar (appears later in stylesheet).
        let needs_pos = rules
            .find("button.minga-home-row.minga-home-row-needs-you {")
            .expect("needs_you row rule");
        let focus_pos = rules
            .find("button.minga-home-row.minga-home-row-focused {")
            .expect("focused row rule");
        assert!(focus_pos > needs_pos);
        // Zero literal colours across the entire stylesheet.
        assert!(!rules.contains('#'));
        assert!(!rules.contains("rgb("));
        assert!(!rules.contains("rgba("));
        assert!(!rules.contains("hsl("));
    }

    #[test]
    fn onboarding_rules_follow_token_and_shape_guardrails() {
        let rules = rules();
        for selector in [
            ".minga-onboarding-root {",
            ".minga-onboarding-error-banner {",
            ".minga-onboarding-header {",
            ".minga-onboarding-wordmark {",
            ".minga-onboarding-greeting {",
            "button.minga-onboarding-skip-btn {",
            "button.minga-onboarding-step-card {",
            "button.minga-onboarding-step-card.minga-onboarding-step-current {",
            "button.minga-onboarding-step-card.minga-onboarding-step-completed {",
            "button.minga-onboarding-step-card.minga-onboarding-step-future {",
            ".minga-onboarding-step-badge {",
            "button.minga-onboarding-choice-card {",
            "button.minga-onboarding-choice-card.minga-onboarding-choice-selected {",
            "button.minga-onboarding-choice-card.minga-onboarding-choice-unselected {",
            "button.minga-onboarding-choice-card.minga-onboarding-choice-unselected:hover {",
            ".minga-onboarding-card {",
            ".minga-onboarding-card-header {",
            "button.minga-onboarding-theme-card {",
            "button.minga-onboarding-theme-card.minga-onboarding-theme-selected {",
            ".minga-onboarding-stepper {",
            "button.minga-onboarding-stepper-btn {",
            "entry.minga-onboarding-stepper-entry {",
            "button.minga-onboarding-compact-toggle {",
            ".minga-onboarding-ligatures-off {",
            ".minga-onboarding-ligatures-on {",
            ".minga-onboarding-footer {",
            "button.minga-onboarding-btn-secondary {",
            "button.minga-onboarding-btn-primary {",
            "button.minga-onboarding-btn-primary:backdrop {",
            ".minga-onboarding-root.minga-light-theme .minga-onboarding-card {",
        ] {
            assert!(rules.contains(selector), "missing CSS rule `{selector}`");
        }
        // Plain surface card body with border hairline.
        let (_, card_after) = rules
            .split_once(".minga-onboarding-card {")
            .expect("onboarding card rule exists");
        let card_body = card_after
            .split_once('}')
            .map(|(b, _)| b)
            .expect("onboarding card rule closes");
        assert!(
            card_body.contains("background-color: @minga_surface;"),
            "onboarding card body must be plain @minga_surface: {card_body}"
        );
        // Explicit ligatures-off font-feature-settings.
        let (_, lig_after) = rules
            .split_once(".minga-onboarding-ligatures-off {")
            .expect("ligatures-off rule exists");
        let lig_body = lig_after
            .split_once('}')
            .map(|(b, _)| b)
            .expect("ligatures-off rule closes");
        assert!(
            lig_body.contains("font-feature-settings: \"liga\" 0, \"calt\" 0, \"dlig\" 0;"),
            "ligatures-off must explicitly disable liga, calt, dlig: {lig_body}"
        );
        // Zero keycap box styling on onboarding shortcuts.
        for key_sel in [
            ".minga-onboarding-key {",
            ".minga-onboarding-footer-key {",
            ".minga-onboarding-skip-key {",
        ] {
            let (_, after) = rules.split_once(key_sel).expect("key rule exists");
            let body = after
                .split_once('}')
                .map(|(b, _)| b)
                .expect("key rule closes");
            assert!(
                !body.contains("background") && !body.contains("border"),
                "shortcut rule `{key_sel}` must not draw a keycap box: {body}"
            );
        }
        // Zero literal colours across the entire stylesheet.
        assert!(!rules.contains('#'));
        assert!(!rules.contains("rgb("));
        assert!(!rules.contains("rgba("));
        assert!(!rules.contains("hsl("));
    }

    #[test]
    fn onboarding_integrations_rules_use_tokens_radii_and_backdrop() {
        let rules = rules();
        for selector in [
            ".minga-onboarding-integrations-segmented {",
            "button.minga-onboarding-integrations-seg-btn {",
            "button.minga-onboarding-integrations-seg-btn.minga-onboarding-integrations-seg-active {",
            "button.minga-onboarding-integrations-seg-btn.minga-onboarding-integrations-seg-active:backdrop {",
            "button.minga-onboarding-integrations-harness-btn {",
            "button.minga-onboarding-integrations-harness-btn.minga-onboarding-integrations-harness-selected {",
            "button.minga-onboarding-integrations-harness-btn.minga-onboarding-integrations-harness-selected:backdrop {",
            ".minga-onboarding-integrations-harness-unavailable {",
            ".minga-onboarding-integrations-ring {",
            ".minga-onboarding-integrations-harness-footnote {",
            "entry.minga-onboarding-integrations-entry-error {",
            "entry.minga-onboarding-integrations-entry-error:backdrop {",
            "button.minga-onboarding-integrations-add-btn {",
            ".minga-onboarding-root.minga-light-theme .minga-onboarding-integrations-segmented {",
        ] {
            assert!(rules.contains(selector), "missing CSS rule `{selector}`");
        }
        let (_, h_after) = rules
            .split_once("button.minga-onboarding-integrations-harness-btn {")
            .expect("inline harness rule exists");
        let h_body = h_after
            .split_once('}')
            .map(|(b, _)| b)
            .expect("inline harness rule closes");
        assert!(
            h_body.contains("border: none;") && h_body.contains("background-color: transparent;"),
            "inline harness items must have zero outer border or box background: {h_body}"
        );
        let (_, seg_after) = rules
            .split_once(".minga-onboarding-integrations-segmented {")
            .expect("segmented rule exists");
        let seg_body = seg_after
            .split_once('}')
            .map(|(b, _)| b)
            .expect("segmented rule closes");
        assert!(
            seg_body.contains("min-height: 28px;") && seg_body.contains("border-radius: 6px;"),
            "MCP segmented control must be 28px high with Radius.md (6px): {seg_body}"
        );
    }

    #[test]
    fn onboarding_extras_rules_use_tokens_radii_and_backdrop() {
        let rules = rules();
        for selector in [
            ".minga-onboarding-extras-locked {",
            ".minga-onboarding-extras-top-card {",
            ".minga-onboarding-extras-ext-card {",
            "button.minga-onboarding-extras-check-btn {",
            "button.minga-onboarding-extras-check-btn.minga-onboarding-extras-check-selected:backdrop {",
            ".minga-onboarding-extras-info-icon {",
            ".minga-onboarding-extras-approval-seg {",
            "button.minga-onboarding-extras-approval-btn.minga-onboarding-extras-seg-active:backdrop {",
            ".minga-onboarding-extras-source-seg {",
            "button.minga-onboarding-extras-source-btn.minga-onboarding-extras-seg-active:backdrop {",
            ".minga-onboarding-extras-badge {",
            ".minga-onboarding-extras-badge-warning:backdrop {",
            ".minga-onboarding-extras-sandbox-unavailable:backdrop {",
            ".minga-onboarding-extras-restart-banner:backdrop {",
            ".minga-onboarding-extras-checklist {",
            ".minga-onboarding-extras-checklist-header-failed:backdrop {",
            ".minga-onboarding-extras-checklist-header-done:backdrop {",
            ".minga-onboarding-extras-task-error:backdrop {",
            ".minga-onboarding-extras-icon-failed:backdrop {",
            ".minga-onboarding-extras-footer-failed:backdrop {",
            ".minga-onboarding-extras-footer-done:backdrop {",
            ".minga-onboarding-root.minga-light-theme .minga-onboarding-extras-top-card {",
            ".minga-onboarding-root.minga-light-theme .minga-onboarding-extras-source-seg {",
        ] {
            assert!(rules.contains(selector), "missing CSS rule `{selector}`");
        }
        let (_, src_after) = rules
            .split_once(".minga-onboarding-extras-source-seg {")
            .expect("source switcher rule exists");
        let src_body = src_after
            .split_once('}')
            .map(|(b, _)| b)
            .expect("source switcher rule closes");
        assert!(
            src_body.contains("min-height: 24px;") && src_body.contains("border-radius: 6px;"),
            "Install via Hex | Git switcher must be 24px high with Radius.md (6px): {src_body}"
        );
        let (_, chk_after) = rules
            .split_once("button.minga-onboarding-extras-check-btn {")
            .expect("inline extension checkbox rule exists");
        let chk_body = chk_after
            .split_once('}')
            .map(|(b, _)| b)
            .expect("inline extension checkbox rule closes");
        assert!(
            chk_body.contains("border: none;")
                && chk_body.contains("background-color: transparent;"),
            "extension rows must be borderless inline buttons: {chk_body}"
        );
        let (_, badge_after) = rules
            .split_once(".minga-onboarding-extras-badge {")
            .expect("extras badge rule exists");
        let badge_body = badge_after
            .split_once('}')
            .map(|(b, _)| b)
            .expect("extras badge rule closes");
        assert!(
            badge_body.contains("border-radius: 4px;"),
            "extras badges must use Radius.sm (4px): {badge_body}"
        );
    }
}
