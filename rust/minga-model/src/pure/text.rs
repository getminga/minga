//! The UTF-8 policy: the one place text from the wire is checked.
//!
//! The wire crate hands every string over as the bytes the BEAM sent (`rust/AGENTS.md`, "Decoding rules"). The model checks each string once, when the frame that carries it is applied, and stores only `str`, so no surface ever sees bytes that were not checked. The rule is the macOS app's (`macos/Packages/MingaProtocol/Sources/MingaProtocol/ProtocolDecoder+Editor.swift`, `text(at:count:)`, lines 1257 to 1267, and `ProtocolDecoder+BinaryHelpers.swift` `decodeUTF8`, lines 27 to 31): one leading byte order mark is dropped, and bytes that are not UTF-8 do not become text. What replaces them is the caller's decision, as it is on macOS: row text, inline-object labels and window annotation text become empty, and a resident annotation rejects its frame.

/// The UTF-8 encoding of U+FEFF.
pub const BYTE_ORDER_MARK: [u8; 3] = [0xEF, 0xBB, 0xBF];

/// `bytes` without one leading byte order mark.
pub fn without_byte_order_mark(bytes: &[u8]) -> &[u8] {
    if bytes.len() >= 3
        && bytes[0] == BYTE_ORDER_MARK[0]
        && bytes[1] == BYTE_ORDER_MARK[1]
        && bytes[2] == BYTE_ORDER_MARK[2]
    {
        return &bytes[3..];
    }
    bytes
}

/// The text `bytes` hold, without one leading byte order mark, or `None` when they are not UTF-8.
pub fn checked_text(bytes: &[u8]) -> Option<&str> {
    match core::str::from_utf8(without_byte_order_mark(bytes)) {
        Ok(text) => Some(text),
        Err(_) => None,
    }
}

/// The text of a row, an inline-object label or a window annotation: the checked text, or empty when the bytes are not UTF-8.
pub fn text_or_empty(bytes: &[u8]) -> &str {
    match checked_text(bytes) {
        Some(text) => text,
        None => "",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn drops_one_leading_byte_order_mark() {
        assert_eq!(checked_text(b"\xEF\xBB\xBFdef"), Some("def"));
        assert_eq!(
            checked_text(b"\xEF\xBB\xBF\xEF\xBB\xBFdef"),
            Some("\u{FEFF}def")
        );
        assert_eq!(checked_text(b"a\xEF\xBB\xBF"), Some("a\u{FEFF}"));
    }

    #[test]
    fn invalid_bytes_are_not_text() {
        assert_eq!(checked_text(b"ok \xFF"), None);
        assert_eq!(checked_text(b"\xC3"), None);
        assert_eq!(text_or_empty(b"ok \xFF"), "");
        assert_eq!(text_or_empty("é ✓".as_bytes()), "é ✓");
    }
}
