//! `gui_config_state` (0x97, framing `len16`).
//!
//! The schema does not describe the body of this opcode, so its decoder is hand-written. The layout is in docs/GUI_PROTOCOL.md, "Settings State (0x97)".

use crate::codec::{Cursor, ErrorKind};
#[cfg(test)]
use crate::generated::golden::GoldenValue;

/// The value of one option, by the type tag that precedes it (`0x01` to `0x05`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum OptionValue {
    /// Type tag `0x01`, a boolean sent as 0 or 1.
    Bool(bool),
    /// Type tag `0x02`, a signed 32-bit integer.
    Integer(i32),
    /// Type tag `0x03`, a string, as sent.
    String(Vec<u8>),
    /// Type tag `0x04`, an atom sent as a string, as sent.
    Atom(Vec<u8>),
    /// Type tag `0x05`, a float64 held as its IEEE 754 bits (`f64::from_bits` reads it).
    Float(u64),
}

/// One configuration option.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ConfigOption {
    /// The option's name, as sent.
    pub name: Vec<u8>,
    pub value: OptionValue,
}

/// One theme swatch for the settings window.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ThemePreview {
    /// The name shown to the user, as sent.
    pub display_name: Vec<u8>,
    /// The theme's atom name, as sent.
    pub atom: Vec<u8>,
    /// The editor background as 0xRRGGBB.
    pub editor_bg: u32,
    /// The editor foreground as 0xRRGGBB.
    pub editor_fg: u32,
    /// The accent colour as 0xRRGGBB.
    pub accent: u32,
}

/// One key binding listed in the settings window.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ConfigKeybinding {
    /// The mode the binding is in, as sent.
    pub mode: Vec<u8>,
    /// The key sequence, as sent.
    pub key: Vec<u8>,
    /// The command it runs, as sent.
    pub command: Vec<u8>,
    /// What the command does, as sent.
    pub description: Vec<u8>,
}

/// One decoded `gui_config_state` command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GuiConfigState {
    pub options: Vec<ConfigOption>,
    pub theme_previews: Vec<ThemePreview>,
    pub keybindings: Vec<ConfigKeybinding>,
}

/// The fewest bytes one option takes: an empty name, the type tag and a one-byte boolean.
const MIN_OPTION_BYTES: usize = 3;
/// The fewest bytes one theme preview takes: two empty names and three colours.
const MIN_PREVIEW_BYTES: usize = 11;
/// The fewest bytes one keybinding takes: an empty mode and three empty strings.
const MIN_KEYBINDING_BYTES: usize = 7;

fn decode_value(cursor: &mut Cursor<'_>) -> Result<OptionValue, ErrorKind> {
    let tag = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match tag {
        1 => match cursor.read_u8() {
            Ok(0) => Ok(OptionValue::Bool(false)),
            Ok(1) => Ok(OptionValue::Bool(true)),
            Ok(_) => Err(ErrorKind::UnknownEnumValue),
            Err(e) => Err(e),
        },
        2 => match cursor.read_u32() {
            Ok(v) => Ok(OptionValue::Integer(v as i32)),
            Err(e) => Err(e),
        },
        3 => match cursor.read_string16() {
            Ok(v) => Ok(OptionValue::String(v)),
            Err(e) => Err(e),
        },
        4 => match cursor.read_string16() {
            Ok(v) => Ok(OptionValue::Atom(v)),
            Err(e) => Err(e),
        },
        5 => match cursor.read_u64() {
            Ok(v) => Ok(OptionValue::Float(v)),
            Err(e) => Err(e),
        },
        _ => Err(ErrorKind::UnknownEnumValue),
    }
}

/// Decodes the body of one `gui_config_state` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiConfigState, ErrorKind> {
    let options = match read_options(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let theme_previews = match read_theme_previews(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let keybindings = match read_keybindings(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(GuiConfigState {
        options,
        theme_previews,
        keybindings,
    })
}

fn read_options(cursor: &mut Cursor<'_>) -> Result<Vec<ConfigOption>, ErrorKind> {
    let option_count = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    if option_count * MIN_OPTION_BYTES > cursor.remaining() {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut options: Vec<ConfigOption> = Vec::new();
    let mut index = 0;
    while index < option_count {
        match decode_option(cursor) {
            Ok(v) => options.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(options)
}

fn decode_option(cursor: &mut Cursor<'_>) -> Result<ConfigOption, ErrorKind> {
    let name = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let value = match decode_value(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ConfigOption { name, value })
}

fn read_theme_previews(cursor: &mut Cursor<'_>) -> Result<Vec<ThemePreview>, ErrorKind> {
    let preview_count = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    if preview_count * MIN_PREVIEW_BYTES > cursor.remaining() {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut theme_previews: Vec<ThemePreview> = Vec::new();
    let mut index = 0;
    while index < preview_count {
        match decode_theme_preview(cursor) {
            Ok(v) => theme_previews.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(theme_previews)
}

fn decode_theme_preview(cursor: &mut Cursor<'_>) -> Result<ThemePreview, ErrorKind> {
    let display_name = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let atom = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let editor_bg = match cursor.read_u24() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let editor_fg = match cursor.read_u24() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let accent = match cursor.read_u24() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ThemePreview {
        display_name,
        atom,
        editor_bg,
        editor_fg,
        accent,
    })
}

fn read_keybindings(cursor: &mut Cursor<'_>) -> Result<Vec<ConfigKeybinding>, ErrorKind> {
    let keybinding_count = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    if keybinding_count * MIN_KEYBINDING_BYTES > cursor.remaining() {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut keybindings: Vec<ConfigKeybinding> = Vec::new();
    let mut index = 0;
    while index < keybinding_count {
        match decode_keybinding(cursor) {
            Ok(v) => keybindings.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(keybindings)
}

fn decode_keybinding(cursor: &mut Cursor<'_>) -> Result<ConfigKeybinding, ErrorKind> {
    let mode = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let key = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let command = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let description = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ConfigKeybinding {
        mode,
        key,
        command,
        description,
    })
}

#[cfg(test)]
fn golden_option(option: &ConfigOption) -> GoldenValue {
    let (tag, value) = match &option.value {
        OptionValue::Bool(v) => (1, GoldenValue::Int(u64::from(*v))),
        OptionValue::Integer(v) => (2, GoldenValue::Int(i64::from(*v) as u64)),
        OptionValue::String(v) => (3, GoldenValue::Bytes(v.clone())),
        OptionValue::Atom(v) => (4, GoldenValue::Bytes(v.clone())),
        OptionValue::Float(bits) => (5, GoldenValue::Int(*bits)),
    };
    GoldenValue::Map(vec![
        ("Name", GoldenValue::Bytes(option.name.clone())),
        ("TypeTag", GoldenValue::Int(tag)),
        ("Value", value),
    ])
}

#[cfg(test)]
impl GuiConfigState {
    /// The value a golden fixture expects for this command, keyed as `test/support/protocol_golden/wire.ex` writes it.
    pub(crate) fn golden(&self) -> GoldenValue {
        let mut options = Vec::new();
        let mut index = 0;
        while index < self.options.len() {
            options.push(golden_option(&self.options[index]));
            index += 1;
        }
        let mut previews = Vec::new();
        let mut index = 0;
        while index < self.theme_previews.len() {
            let preview = &self.theme_previews[index];
            previews.push(GoldenValue::Map(vec![
                (
                    "DisplayName",
                    GoldenValue::Bytes(preview.display_name.clone()),
                ),
                ("Atom", GoldenValue::Bytes(preview.atom.clone())),
                ("EditorBG", GoldenValue::Int(u64::from(preview.editor_bg))),
                ("EditorFG", GoldenValue::Int(u64::from(preview.editor_fg))),
                ("Accent", GoldenValue::Int(u64::from(preview.accent))),
            ]));
            index += 1;
        }
        let mut keybindings = Vec::new();
        let mut index = 0;
        while index < self.keybindings.len() {
            let binding = &self.keybindings[index];
            keybindings.push(GoldenValue::Map(vec![
                ("Mode", GoldenValue::Bytes(binding.mode.clone())),
                ("Key", GoldenValue::Bytes(binding.key.clone())),
                ("Command", GoldenValue::Bytes(binding.command.clone())),
                (
                    "Description",
                    GoldenValue::Bytes(binding.description.clone()),
                ),
            ]));
            index += 1;
        }
        GoldenValue::Map(vec![
            ("Options", GoldenValue::List(options)),
            ("ThemePreviews", GoldenValue::List(previews)),
            ("Keybindings", GoldenValue::List(keybindings)),
        ])
    }
}
