//! `gui_signature_help` (0x82, framing `custom`).
//!
//! The LSP signature help popup (docs/GUI_PROTOCOL.md, 0x82): `visible(u8)`, and when it is 1, `anchor_row(u16) + anchor_col(u16) + active_signature(u8) + active_parameter(u8) + signature_count(u8)` signatures, each `label(string16) + documentation(string16) + parameter_count(u8)` parameters of `label(string16) + documentation(string16)`. `visible` is a tag, so the command decodes to `GuiSignatureHelp::Hidden` or `GuiSignatureHelp::Visible`.
//!
//! Its `command_fields` entry is marked `prefix = true` and describes `visible`, which `generated::decode::decode_gui_signature_help_prefix` reads.

use crate::codec::{Cursor, ErrorKind};
use crate::generated::decode::decode_gui_signature_help_prefix;
use crate::hand::skip;

/// One decoded `gui_signature_help` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum GuiSignatureHelp {
    /// `visible` 0: nothing follows.
    #[default]
    Hidden,
    /// `visible` 1: the popup.
    Visible(SignatureHelp),
}

/// The visible popup, placed above the cursor.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SignatureHelp {
    pub anchor_row: u16,
    pub anchor_col: u16,
    /// The index of the signature shown, among overloads.
    pub active_signature: u8,
    /// The index of the parameter highlighted in the active signature.
    pub active_parameter: u8,
    pub signatures: Vec<Signature>,
}

/// One overload.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Signature {
    pub label: Vec<u8>,
    pub documentation: Vec<u8>,
    pub parameters: Vec<Parameter>,
}

/// One parameter; its label is found in the signature's label to highlight it.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Parameter {
    pub label: Vec<u8>,
    pub documentation: Vec<u8>,
}

/// Decodes the body of one `gui_signature_help` command. `cursor` starts after the opcode and its bytes run to the end of the packet; the decoder leaves `cursor.pos` where the command ends.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiSignatureHelp, ErrorKind> {
    let start = cursor.pos;
    let prefix = match decode_gui_signature_help_prefix(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match prefix.visible {
        0 => return Ok(GuiSignatureHelp::Hidden),
        1 => {}
        _ => {
            cursor.pos = start;
            return Err(ErrorKind::UnknownEnumValue);
        }
    }
    match decode_popup(cursor) {
        Ok(popup) => Ok(GuiSignatureHelp::Visible(popup)),
        Err(e) => Err(e),
    }
}

fn decode_popup(cursor: &mut Cursor<'_>) -> Result<SignatureHelp, ErrorKind> {
    let anchor_row = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let anchor_col = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let active_signature = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let active_parameter = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let signatures = match read_signatures(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(SignatureHelp {
        anchor_row,
        anchor_col,
        active_signature,
        active_parameter,
        signatures,
    })
}

fn read_signatures(cursor: &mut Cursor<'_>) -> Result<Vec<Signature>, ErrorKind> {
    let count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // A signature is at least two string16 lengths(4) + parameter_count(1).
    if count > cursor.remaining() / 5 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut signatures = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match read_signature(cursor) {
            Ok(v) => signatures.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(signatures)
}

fn read_signature(cursor: &mut Cursor<'_>) -> Result<Signature, ErrorKind> {
    let label = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let documentation = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let parameters = match read_parameters(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(Signature {
        label,
        documentation,
        parameters,
    })
}

fn read_parameters(cursor: &mut Cursor<'_>) -> Result<Vec<Parameter>, ErrorKind> {
    let count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // A parameter is at least two string16 lengths.
    if count > cursor.remaining() / 4 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut parameters = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match read_parameter(cursor) {
            Ok(v) => parameters.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(parameters)
}

fn read_parameter(cursor: &mut Cursor<'_>) -> Result<Parameter, ErrorKind> {
    let label = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let documentation = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(Parameter {
        label,
        documentation,
    })
}

/// Moves `cursor` from just after the opcode to the end of one `gui_signature_help` command, so a packet can be split without decoding it.
pub fn size(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    let visible = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    if visible == 0 {
        return Ok(());
    }
    // anchor_row(2) + anchor_col(2) + active_signature(1) + active_parameter(1).
    match cursor.skip(6) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    let count = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let mut index = 0;
    while index < count {
        match skip_signature(cursor) {
            Ok(()) => {}
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(())
}

fn skip_signature(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    match skip_pair(cursor) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    let count = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let mut index = 0;
    while index < count {
        match skip_pair(cursor) {
            Ok(()) => {}
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(())
}

/// Moves past a label and its documentation, two string16s.
fn skip_pair(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    match skip::string16(cursor) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    skip::string16(cursor)
}

/// The decoded command as the golden fixtures key it: `Visible`, then the popup only when visible.
#[cfg(test)]
pub fn golden(value: &GuiSignatureHelp) -> crate::generated::golden::GoldenValue {
    use crate::generated::golden::GoldenValue;
    let popup = match value {
        GuiSignatureHelp::Hidden => {
            return GoldenValue::Map(vec![("Visible", GoldenValue::Int(0))]);
        }
        GuiSignatureHelp::Visible(popup) => popup,
    };
    let parameter = |p: &Parameter| {
        GoldenValue::Map(vec![
            ("Label", GoldenValue::Bytes(p.label.clone())),
            ("Documentation", GoldenValue::Bytes(p.documentation.clone())),
        ])
    };
    let signature = |s: &Signature| {
        GoldenValue::Map(vec![
            ("Label", GoldenValue::Bytes(s.label.clone())),
            ("Documentation", GoldenValue::Bytes(s.documentation.clone())),
            (
                "Parameters",
                GoldenValue::List(s.parameters.iter().map(parameter).collect()),
            ),
        ])
    };
    GoldenValue::Map(vec![
        ("Visible", GoldenValue::Int(1)),
        ("AnchorRow", GoldenValue::Int(u64::from(popup.anchor_row))),
        ("AnchorCol", GoldenValue::Int(u64::from(popup.anchor_col))),
        (
            "ActiveSignature",
            GoldenValue::Int(u64::from(popup.active_signature)),
        ),
        (
            "ActiveParameter",
            GoldenValue::Int(u64::from(popup.active_parameter)),
        ),
        (
            "Signatures",
            GoldenValue::List(popup.signatures.iter().map(signature).collect()),
        ),
    ])
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A visible popup with one signature `f(a)` of one parameter `a`, then the next command's opcode.
    fn one_signature() -> Vec<u8> {
        let mut b = vec![1, 0, 1, 0, 2, 0, 0, 1];
        b.extend_from_slice(&[0, 4, b'f', b'(', b'a', b')', 0, 0, 1]);
        b.extend_from_slice(&[0, 1, b'a', 0, 0]);
        b.push(0x82);
        b
    }

    #[test]
    fn decode_stops_where_size_does() {
        let bytes = one_signature();
        let mut decoded = Cursor::new(&bytes);
        let value = decode(&mut decoded).expect("decodes");
        let mut sized = Cursor::new(&bytes);
        assert_eq!(size(&mut sized), Ok(()));
        assert_eq!(decoded.pos, sized.pos);
        assert_eq!(decoded.pos, bytes.len() - 1);
        assert_eq!(
            value,
            GuiSignatureHelp::Visible(SignatureHelp {
                anchor_row: 1,
                anchor_col: 2,
                active_signature: 0,
                active_parameter: 0,
                signatures: vec![Signature {
                    label: b"f(a)".to_vec(),
                    documentation: Vec::new(),
                    parameters: vec![Parameter {
                        label: b"a".to_vec(),
                        documentation: Vec::new(),
                    }],
                }],
            })
        );
    }

    #[test]
    fn an_unknown_visible_byte_and_a_count_past_the_bytes_left_are_refused() {
        assert_eq!(
            decode(&mut Cursor::new(&[2])),
            Err(ErrorKind::UnknownEnumValue)
        );
        assert_eq!(
            decode(&mut Cursor::new(&[1, 0, 0, 0, 0, 0, 0, 0xFF, 0, 0])),
            Err(ErrorKind::CountExceedsWindow)
        );
    }
}
