//! The colour of every role, for one theme.
//!
//! A theme gives each role in `minga_model::design_tokens::ColorRole` one colour. The BEAM resolves them and sends them in `gui_theme`; the app shell ticket turns that message into a `RoleColors` and hands it to the stylesheet. Until then the bundled themes in `fixtures/bundled_theme_roles.tsv` stand in, so the sample can show every one.

use minga_model::design_tokens::ColorRole;

/// An opaque colour.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Rgb(pub u8, pub u8, pub u8);

impl Rgb {
    /// Parses `#RRGGBB`.
    pub fn parse_hex(text: &str) -> Option<Rgb> {
        let digits = text.strip_prefix('#')?;
        if digits.len() != 6 || !digits.is_ascii() {
            return None;
        }
        let byte = |i: usize| u8::from_str_radix(&digits[i..i + 2], 16).ok();
        Some(Rgb(byte(0)?, byte(2)?, byte(4)?))
    }

    /// Writes `#rrggbb`, which GTK CSS reads.
    pub fn to_hex(self) -> String {
        format!("#{:02x}{:02x}{:02x}", self.0, self.1, self.2)
    }
}

/// A colour for every role. Every role always has one, so the stylesheet never names a colour that is not defined.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RoleColors {
    colors: [Rgb; ColorRole::ALL.len()],
}

/// A role map that lacks a role.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MissingRole(pub ColorRole);

impl RoleColors {
    /// Builds a map by asking `colour_of` for each role.
    pub fn from_fn(mut colour_of: impl FnMut(ColorRole) -> Rgb) -> RoleColors {
        RoleColors {
            colors: ColorRole::ALL.map(&mut colour_of),
        }
    }

    /// Builds a map from role and colour pairs; a role given twice keeps its last colour, and a role never given is an error.
    pub fn from_pairs(
        pairs: impl IntoIterator<Item = (ColorRole, Rgb)>,
    ) -> Result<RoleColors, MissingRole> {
        let mut found: [Option<Rgb>; ColorRole::ALL.len()] = [None; ColorRole::ALL.len()];
        for (role, rgb) in pairs {
            found[role as usize] = Some(rgb);
        }
        for role in ColorRole::ALL {
            if found[role as usize].is_none() {
                return Err(MissingRole(role));
            }
        }
        Ok(RoleColors::from_fn(|role| {
            found[role as usize].unwrap_or(Rgb(0, 0, 0))
        }))
    }

    /// The colour of a role.
    pub fn get(&self, role: ColorRole) -> Rgb {
        self.colors[role as usize]
    }
}

impl Default for RoleColors {
    /// Catppuccin Frappe role colours before any `gui_theme` arrives, falling back to a dark slate palette.
    fn default() -> RoleColors {
        bundled_themes()
            .ok()
            .and_then(|t| t.into_iter().find(|t| t.id == "catppuccin_frappe"))
            .map(|t| t.roles)
            .unwrap_or_else(|| {
                RoleColors::from_fn(|role| match role {
                    ColorRole::Surface => Rgb(0x30, 0x34, 0x46),
                    ColorRole::SurfaceBar => Rgb(0x29, 0x2C, 0x3C),
                    ColorRole::SurfaceRaised => Rgb(0x41, 0x45, 0x59),
                    ColorRole::Text => Rgb(0xC6, 0xD0, 0xF5),
                    ColorRole::TextMuted => Rgb(0x94, 0x9C, 0xBB),
                    ColorRole::Border => Rgb(0x83, 0x8B, 0xA7),
                    ColorRole::Focus | ColorRole::You => Rgb(0x8C, 0xAA, 0xEE),
                    ColorRole::Minga => Rgb(0xCA, 0x9E, 0xE6),
                    _ => Rgb(0x80, 0x80, 0x80),
                })
            })
    }
}

/// A bundled theme and its role colours.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BundledTheme {
    pub id: String,
    pub roles: RoleColors,
}

const FIXTURE: &str = include_str!("../../fixtures/bundled_theme_roles.tsv");

/// Every bundled theme, in the order the BEAM lists them.
///
/// The fixture is written by `test/minga_editor/ui/theme/bundled_role_colors_fixture_test.exs`, which fails when a theme changes and the file does not.
pub fn bundled_themes() -> Result<Vec<BundledTheme>, String> {
    parse_themes(FIXTURE)
}

fn parse_themes(text: &str) -> Result<Vec<BundledTheme>, String> {
    let mut themes: Vec<(String, Vec<(ColorRole, Rgb)>)> = Vec::new();
    for line in text
        .lines()
        .filter(|l| !l.is_empty() && !l.starts_with('#'))
    {
        let mut columns = line.split('\t');
        let (Some(theme), Some(role), Some(hex), None) = (
            columns.next(),
            columns.next(),
            columns.next(),
            columns.next(),
        ) else {
            return Err(format!("expected three columns: {line:?}"));
        };
        let role = ColorRole::ALL
            .into_iter()
            .find(|r| r.id() == role)
            .ok_or_else(|| format!("unknown role {role:?}"))?;
        let rgb = Rgb::parse_hex(hex).ok_or_else(|| format!("bad colour {hex:?}"))?;
        match themes.last_mut() {
            Some((id, pairs)) if id == theme => pairs.push((role, rgb)),
            _ => themes.push((theme.to_owned(), vec![(role, rgb)])),
        }
    }
    themes
        .into_iter()
        .map(|(id, pairs)| match RoleColors::from_pairs(pairs) {
            Ok(roles) => Ok(BundledTheme { id, roles }),
            Err(MissingRole(role)) => Err(format!("theme {id} has no {}", role.id())),
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hex_round_trips() {
        assert_eq!(Rgb::parse_hex("#303446"), Some(Rgb(0x30, 0x34, 0x46)));
        assert_eq!(Rgb(0x30, 0x34, 0x46).to_hex(), "#303446");
        assert_eq!(Rgb::parse_hex("303446"), None);
        assert_eq!(Rgb::parse_hex("#30344"), None);
        assert_eq!(Rgb::parse_hex("#30344g"), None);
    }

    #[test]
    fn a_missing_role_is_named() {
        let pairs = ColorRole::ALL.iter().skip(1).map(|r| (*r, Rgb(1, 2, 3)));
        assert_eq!(
            RoleColors::from_pairs(pairs),
            Err(MissingRole(ColorRole::You))
        );
    }

    #[test]
    fn every_bundled_theme_colours_every_role() {
        let themes = bundled_themes().expect("fixture parses");
        let ids: Vec<&str> = themes.iter().map(|t| t.id.as_str()).collect();
        assert_eq!(ids, ["astrodark", "catppuccin_frappe", "catppuccin_latte"]);
        let frappe = &themes[1].roles;
        assert_eq!(frappe.get(ColorRole::Surface), Rgb(0x30, 0x34, 0x46));
        assert_eq!(frappe.get(ColorRole::Minga), Rgb(0xCA, 0x9E, 0xE6));
    }
}
