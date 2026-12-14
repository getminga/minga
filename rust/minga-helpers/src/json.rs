//! Minimal JSON string escaping for `minga-hook-runner` structured output.

use std::fmt::Write as _;

/// Appends `bytes` as a JSON-quoted string to `out`, replacing invalid UTF-8 sequences.
pub fn push_json_bytes(out: &mut String, bytes: &[u8]) {
    out.reserve(bytes.len() + 2);
    match std::str::from_utf8(bytes) {
        Ok(text) => push_json_str(out, text),
        Err(_) => {
            let text = String::from_utf8_lossy(bytes);
            push_json_str(out, &text);
        }
    }
}

/// Appends `text` as a JSON-quoted string to `out`.
pub fn push_json_str(out: &mut String, text: &str) {
    out.push('"');
    let bytes = text.as_bytes();
    let mut chunk_start = 0usize;
    for (i, &b) in bytes.iter().enumerate() {
        let escaped = match b {
            b'"' => "\\\"",
            b'\\' => "\\\\",
            b'\x08' => "\\b",
            b'\x0c' => "\\f",
            b'\n' => "\\n",
            b'\r' => "\\r",
            b'\t' => "\\t",
            0x00..=0x1f => {
                out.push_str(&text[chunk_start..i]);
                let _ = write!(out, "\\u{:04x}", u32::from(b));
                chunk_start = i + 1;
                continue;
            }
            _ => continue,
        };
        out.push_str(&text[chunk_start..i]);
        out.push_str(escaped);
        chunk_start = i + 1;
    }
    out.push_str(&text[chunk_start..]);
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
