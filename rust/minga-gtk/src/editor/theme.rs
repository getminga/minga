//! Every colour the editor widget paints that the rows do not carry themselves.
//!
//! Span colours come with the rows, resolved by the BEAM. The rest comes from here: design roles from the same [`RoleColors`] the stylesheet uses, and the editor slots of `gui_theme` (`docs/GUI_PROTOCOL.md`, "Theme Color Slots") when the caller has them. The widget names no colour of its own.

use minga_model::design_tokens::ColorRole;
use minga_wire::hand::gui_theme::GuiTheme;

use crate::style::{Rgb, RoleColors};

/// The `gui_theme` slots the editor reads.
mod slot {
    pub const EDITOR_BG: u8 = 0x01;
    pub const EDITOR_FG: u8 = 0x02;
    pub const GUTTER_FG: u8 = 0x50;
    pub const GUTTER_CURRENT_FG: u8 = 0x51;
    pub const GUTTER_ERROR_FG: u8 = 0x52;
    pub const GUTTER_WARNING_FG: u8 = 0x53;
    pub const GUTTER_INFO_FG: u8 = 0x54;
    pub const GUTTER_HINT_FG: u8 = 0x55;
    pub const GIT_ADDED_FG: u8 = 0x56;
    pub const GIT_MODIFIED_FG: u8 = 0x57;
    pub const GIT_DELETED_FG: u8 = 0x58;
    pub const SELECTION_BG: u8 = 0x5B;
    pub const GUTTER_FOLD_FG: u8 = 0x62;
}

/// The editor's colours for one theme.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct EditorTheme {
    /// The editor background: the `surface` role.
    pub background: Rgb,
    /// Text no span colours: the `text` role.
    pub foreground: Rgb,
    /// Line numbers and indent guides: the `text_muted` role.
    pub gutter: Rgb,
    /// The cursor line's number.
    pub gutter_current: Rgb,
    pub selection: Rgb,
    /// The caret: the `you` role ("your edits, cursor").
    pub caret: Rgb,
    /// Accent / drop landing caret: the `focus` role.
    pub focus: Rgb,
    /// Minga's caret and chip: the `minga` role; the chip's text is the `surface` role.
    pub minga: Rgb,
    /// The shade strand of Minga's twist (`minga_shade`), the kept strand (`minga_kept`) and the human strand's shade in a shared twist (`you_shade`).
    pub minga_shade: Rgb,
    pub minga_kept: Rgb,
    pub you_shade: Rgb,
    pub git_added: Rgb,
    pub git_modified: Rgb,
    pub git_deleted: Rgb,
    pub fold: Rgb,
    /// Diagnostic underlines by severity: error, warning, info, hint.
    pub diagnostics: [Rgb; 4],
}

impl EditorTheme {
    /// The editor's colours from the design roles alone, before a `gui_theme` arrives.
    pub fn from_roles(roles: &RoleColors) -> EditorTheme {
        let surface = roles.get(ColorRole::Surface);
        let focus = roles.get(ColorRole::Focus);
        EditorTheme {
            background: surface,
            foreground: roles.get(ColorRole::Text),
            gutter: roles.get(ColorRole::TextMuted),
            gutter_current: roles.get(ColorRole::Text),
            // The stylesheet's text selection: the focus role at 35% over the surface (`style::css`, `entry text selection`).
            selection: mix(surface, focus, 0.35),
            caret: roles.get(ColorRole::You),
            focus,
            minga: roles.get(ColorRole::Minga),
            minga_shade: roles.get(ColorRole::MingaShade),
            minga_kept: roles.get(ColorRole::MingaKept),
            you_shade: roles.get(ColorRole::YouShade),
            git_added: roles.get(ColorRole::Done),
            git_modified: roles.get(ColorRole::Warning),
            git_deleted: roles.get(ColorRole::Failure),
            fold: roles.get(ColorRole::TextMuted),
            diagnostics: [
                roles.get(ColorRole::Failure),
                roles.get(ColorRole::Warning),
                roles.get(ColorRole::Info),
                roles.get(ColorRole::Info),
            ],
        }
    }

    /// The colours with every editor slot `theme` carries applied over the roles.
    pub fn from_gui_theme(roles: &RoleColors, theme: &GuiTheme) -> EditorTheme {
        let mut out = EditorTheme::from_roles(roles);
        for s in &theme.slots {
            let rgb = Rgb(s.r, s.g, s.b);
            match s.slot_id {
                slot::EDITOR_BG => out.background = rgb,
                slot::EDITOR_FG => out.foreground = rgb,
                slot::GUTTER_FG => out.gutter = rgb,
                slot::GUTTER_CURRENT_FG => out.gutter_current = rgb,
                slot::GUTTER_ERROR_FG => out.diagnostics[0] = rgb,
                slot::GUTTER_WARNING_FG => out.diagnostics[1] = rgb,
                slot::GUTTER_INFO_FG => out.diagnostics[2] = rgb,
                slot::GUTTER_HINT_FG => out.diagnostics[3] = rgb,
                slot::GIT_ADDED_FG => out.git_added = rgb,
                slot::GIT_MODIFIED_FG => out.git_modified = rgb,
                slot::GIT_DELETED_FG => out.git_deleted = rgb,
                slot::SELECTION_BG => out.selection = rgb,
                slot::GUTTER_FOLD_FG => out.fold = rgb,
                _ => {
                    if let Some(role) = ColorRole::from_slot(s.slot_id) {
                        match role {
                            ColorRole::You => out.caret = rgb,
                            ColorRole::Focus => out.focus = rgb,
                            ColorRole::Minga => out.minga = rgb,
                            ColorRole::MingaShade => out.minga_shade = rgb,
                            ColorRole::MingaKept => out.minga_kept = rgb,
                            ColorRole::YouShade => out.you_shade = rgb,
                            _ => {}
                        }
                    }
                }
            }
        }
        out
    }

    pub fn diagnostic(&self, severity: u8) -> Rgb {
        self.diagnostics[usize::from(severity.min(3))]
    }
}

/// `a` moved toward `b` by `amount`.
pub fn mix(a: Rgb, b: Rgb, amount: f32) -> Rgb {
    let channel =
        |x: u8, y: u8| (f32::from(x) + (f32::from(y) - f32::from(x)) * amount).round() as u8;
    Rgb(channel(a.0, b.0), channel(a.1, b.1), channel(a.2, b.2))
}

/// A wire colour (`0xRRGGBB`) as an [`Rgb`].
pub fn rgb24(value: u32) -> Rgb {
    Rgb((value >> 16) as u8, (value >> 8) as u8, value as u8)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::style::bundled_themes;
    use minga_wire::hand::gui_theme::ThemeSlot;

    #[test]
    fn roles_give_every_colour_and_theme_slots_override_them() {
        let roles = bundled_themes().unwrap().remove(1).roles;
        let base = EditorTheme::from_roles(&roles);
        assert_eq!(base.background, roles.get(ColorRole::Surface));
        assert_eq!(base.caret, roles.get(ColorRole::You));
        let theme = GuiTheme {
            slots: vec![
                ThemeSlot {
                    slot_id: 0x5B,
                    r: 1,
                    g: 2,
                    b: 3,
                },
                ThemeSlot {
                    slot_id: 0x70,
                    r: 4,
                    g: 5,
                    b: 6,
                },
            ],
        };
        let themed = EditorTheme::from_gui_theme(&roles, &theme);
        assert_eq!(themed.selection, Rgb(1, 2, 3));
        assert_eq!(themed.caret, Rgb(4, 5, 6));
        assert_eq!(themed.foreground, base.foreground);
    }

    #[test]
    fn wire_colours_and_mixes() {
        assert_eq!(rgb24(0x30_34_46), Rgb(0x30, 0x34, 0x46));
        assert_eq!(mix(Rgb(0, 0, 0), Rgb(200, 100, 0), 0.5), Rgb(100, 50, 0));
    }
}
