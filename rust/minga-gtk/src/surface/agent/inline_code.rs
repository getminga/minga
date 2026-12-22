//! Parses inline `` `code` `` spans inside plain user prompts, sent-now cards, and queue previews into styled monospaced Pango runs (`AgentInlineCode.swift`).

use gtk::pango;
use gtk4 as gtk;
use minga_model::design_tokens::ColorRole;

use crate::style::RoleColors;

/// Scale factor for inline code spans (`ConversationMetrics.inlineCodeScale`: 13 / 14).
const INLINE_CODE_SCALE: f64 = 13.0 / 14.0;

/// Parses single-line `` `backtick` `` runs in `text`, returning the stripped display string and UTF-8 byte ranges for each code span.
pub fn parse_inline_code(text: &str) -> (String, Vec<(usize, usize)>) {
    let mut display = String::with_capacity(text.len());
    let mut spans = Vec::new();
    let bytes = text.as_bytes();
    let mut i = 0usize;
    let mut plain_start = 0usize;

    while i < bytes.len() {
        if bytes[i] != b'`' {
            i += 1;
            continue;
        }
        let after_open = i + 1;
        if let Some(close) = find_closing_backtick(bytes, after_open) {
            if plain_start < i {
                display.push_str(&text[plain_start..i]);
            }
            let span_start = display.len();
            display.push_str(&text[after_open..close]);
            let span_end = display.len();
            spans.push((span_start, span_end));
            i = close + 1;
            plain_start = i;
        } else {
            i = after_open;
        }
    }

    if plain_start < text.len() {
        display.push_str(&text[plain_start..]);
    }

    (display, spans)
}

fn find_closing_backtick(bytes: &[u8], start: usize) -> Option<usize> {
    for (idx, &b) in bytes.iter().enumerate().skip(start) {
        if b == b'\n' || b == b'\r' {
            return None;
        }
        if b == b'`' {
            return (idx > start).then_some(idx);
        }
    }
    None
}

/// Applies `text` to `label`, styling any single-line `` `backtick` `` spans in monospace `ColorRole::Done` on `@minga_surface_bar`.
pub fn apply_inline_code(label: &gtk::Label, text: &str, roles: &RoleColors) {
    let (display, spans) = parse_inline_code(text);
    label.set_text(&display);
    if spans.is_empty() {
        label.set_attributes(None);
        return;
    }

    let fg = roles.get(ColorRole::Done);
    let bg = roles.get(ColorRole::SurfaceBar);
    let attrs = pango::AttrList::new();
    for (start, end) in spans {
        let Ok(s) = u32::try_from(start) else {
            continue;
        };
        let Ok(e) = u32::try_from(end) else {
            continue;
        };
        let mut fam = pango::AttrString::new_family("monospace");
        fam.set_start_index(s);
        fam.set_end_index(e);
        attrs.insert(fam);

        let mut scale = pango::AttrFloat::new_scale(INLINE_CODE_SCALE);
        scale.set_start_index(s);
        scale.set_end_index(e);
        attrs.insert(scale);

        let mut fg_attr = pango::AttrColor::new_foreground(
            u16::from(fg.0) * 257,
            u16::from(fg.1) * 257,
            u16::from(fg.2) * 257,
        );
        fg_attr.set_start_index(s);
        fg_attr.set_end_index(e);
        attrs.insert(fg_attr);

        let mut bg_attr = pango::AttrColor::new_background(
            u16::from(bg.0) * 257,
            u16::from(bg.1) * 257,
            u16::from(bg.2) * 257,
        );
        bg_attr.set_start_index(s);
        bg_attr.set_end_index(e);
        attrs.insert(bg_attr);
    }
    label.set_attributes(Some(&attrs));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_inline_code_extracts_single_and_multiple_spans() {
        let (disp, spans) = parse_inline_code("Check `foo.ex` and `bar/baz` now");
        assert_eq!(disp, "Check foo.ex and bar/baz now");
        assert_eq!(spans, vec![(6, 12), (17, 24)]);
    }

    #[test]
    fn parse_inline_code_keeps_unmatched_empty_or_multiline_backticks_literal() {
        let (u_disp, u_spans) = parse_inline_code("Just `open");
        assert_eq!(u_disp, "Just `open");
        assert!(u_spans.is_empty());

        let (e_disp, e_spans) = parse_inline_code("Empty `` here");
        assert_eq!(e_disp, "Empty `` here");
        assert!(e_spans.is_empty());

        let (m_disp, m_spans) = parse_inline_code("First `line\nsecond` end");
        assert_eq!(m_disp, "First `line\nsecond` end");
        assert!(m_spans.is_empty());
    }
}
