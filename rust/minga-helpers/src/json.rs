//! Minimal JSON string escaping for `minga-hook-runner` structured output.

use std::fmt::Write as _;

/// Appends `bytes` as a JSON-quoted string to `out`, replacing invalid UTF-8 sequences.
pub fn push_json_bytes(out: &mut String, bytes: &[u8]) {
    let text = String::from_utf8_lossy(bytes);
    push_json_str(out, &text);
}

/// Appends `text` as a JSON-quoted string to `out`.
pub fn push_json_str(out: &mut String, text: &str) {
    out.push('"');
    for ch in text.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\x08' => out.push_str("\\b"),
            '\x0c' => out.push_str("\\f"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                let _ = write!(out, "\\u{:04x}", c as u32);
            }
            c => out.push(c),
        }
    }
    out.push('"');
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn escapes_quotes_backslashes_and_control_characters() {
        let mut out = String::new();
        push_json_str(&mut out, "hello \"world\"\n\t\\\x01");
        assert_eq!(out, r#""hello \"world\"\n\t\\\u0001""#);
    }

    #[test]
    fn preserves_utf8_and_replaces_invalid_bytes() {
        let mut out = String::new();
        push_json_bytes(&mut out, b"lambda \xce\xbb \xff");
        assert_eq!(out, "\"lambda λ \u{fffd}\"");
    }
}
