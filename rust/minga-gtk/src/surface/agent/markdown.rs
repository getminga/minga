//! Markdown block and styled-run rendering (`AgentStyledLine.swift`, `AgentChatView.assistantMarkdownBlock`).

use gtk::prelude::*;
use gtk::{gio, glib};
use gtk4 as gtk;
use minga_wire::hand::agent_conversation::{
    MarkdownBlock, MarkdownContent, RUN_FLAG_LINK, StyledLine, StyledRun,
};

use crate::editor::columns::checked_text;
use crate::style::metrics::{self, TypeStep};

const RUN_FLAG_BOLD: u8 = 0x01;
const RUN_FLAG_ITALIC: u8 = 0x02;
const RUN_FLAG_UNDERLINE: u8 = 0x04;
const RUN_FLAG_CODE: u8 = 0x10;
const BLOCK_FLAG_COMPLETE: u8 = 0x01;

/// Validates whether a styled-run link URL is an external web/mailto URL safe to open.
/// Local URLs (`file://`, relative paths, bare filenames) are intentionally non-actionable
/// in Markdown prose (`docs/design/surfaces.md`, `AgentStyledLine.swift:83-95`).
pub fn safe_link_url(raw: &str) -> Option<&str> {
    let trimmed = raw.trim();
    let (scheme, rest) = trimmed.split_once(':')?;
    if scheme.eq_ignore_ascii_case("http") || scheme.eq_ignore_ascii_case("https") {
        let after_slashes = rest.strip_prefix("//")?;
        let authority = after_slashes.split(['/', '?', '#']).next()?;
        let host = authority.rsplit('@').next().unwrap_or(authority);
        if host.is_empty() {
            return None;
        }
        Some(trimmed)
    } else if scheme.eq_ignore_ascii_case("mailto") {
        if rest.is_empty() {
            return None;
        }
        Some(trimmed)
    } else {
        None
    }
}

/// Builds Pango markup for one `StyledLine`.
pub fn styled_line_markup(runs: &[StyledRun], monospaced: bool) -> (String, bool) {
    styled_line_markup_with_softening(runs, monospaced, false)
}

/// Builds Pango markup for one `StyledLine`, optionally softening regular prose runs to 85% alpha
/// so bold spans, headings, links, and inline code remain at 100% brightness.
pub fn styled_line_markup_with_softening(
    runs: &[StyledRun],
    monospaced: bool,
    soften_prose: bool,
) -> (String, bool) {
    let mut markup = String::new();
    let mut has_links = false;
    for run in runs {
        let text = checked_text(&run.text);
        if text.is_empty() {
            continue;
        }
        let escaped_text = glib::markup_escape_text(text.as_ref());
        let is_bold = run.flags & RUN_FLAG_BOLD != 0;
        let is_italic = run.flags & RUN_FLAG_ITALIC != 0;
        let is_underline = run.flags & RUN_FLAG_UNDERLINE != 0;
        let is_code = monospaced || (run.flags & RUN_FLAG_CODE != 0);

        let link = if run.flags & RUN_FLAG_LINK != 0 {
            run.url
                .as_deref()
                .and_then(|bytes| std::str::from_utf8(bytes).ok())
                .and_then(safe_link_url)
        } else {
            None
        };

        let should_soften = soften_prose && !monospaced && !is_bold && !is_code && link.is_none();

        let mut span = String::from("<span");
        if run.fg != 0 {
            let r = (run.fg >> 16) & 0xFF;
            let g = (run.fg >> 8) & 0xFF;
            let b = run.fg & 0xFF;
            span.push_str(&format!(" foreground=\"#{r:02x}{g:02x}{b:02x}\""));
        }
        if should_soften {
            let alpha_pct = (metrics::conversation::PROSE_OPACITY * 100.0).round() as u32;
            span.push_str(&format!(" fgalpha=\"{alpha_pct}%\""));
        }
        if run.bg != 0 {
            let r = (run.bg >> 16) & 0xFF;
            let g = (run.bg >> 8) & 0xFF;
            let b = run.bg & 0xFF;
            span.push_str(&format!(" background=\"#{r:02x}{g:02x}{b:02x}\""));
        }
        if is_bold {
            span.push_str(" weight=\"bold\"");
        }
        if is_italic {
            span.push_str(" style=\"italic\"");
        }
        if is_underline {
            span.push_str(" underline=\"single\"");
        }
        if is_code {
            span.push_str(" font_family=\"monospace\"");
        }
        span.push('>');
        span.push_str(&escaped_text);
        span.push_str("</span>");

        if let Some(url) = link {
            has_links = true;
            let escaped_url = glib::markup_escape_text(url);
            markup.push_str(&format!("<a href=\"{escaped_url}\">{span}</a>"));
        } else {
            markup.push_str(&span);
        }
    }
    (markup, has_links)
}

fn should_scroll_horizontally(runs: &[StyledRun]) -> bool {
    let mut any_non_empty = false;
    for run in runs {
        if !run.text.is_empty() {
            any_non_empty = true;
            if run.flags & RUN_FLAG_CODE == 0 {
                return false;
            }
        }
    }
    any_non_empty
}

/// Renders one `StyledLine` into a GTK widget (`AgentStyledLine`).
pub fn render_styled_line(
    line: &StyledLine,
    step: TypeStep,
    monospaced: bool,
    allow_horizontal_scroll: bool,
) -> gtk::Widget {
    render_styled_line_with_softening(line, step, monospaced, allow_horizontal_scroll, false)
}

fn render_styled_line_with_softening(
    line: &StyledLine,
    step: TypeStep,
    monospaced: bool,
    allow_horizontal_scroll: bool,
    soften_prose: bool,
) -> gtk::Widget {
    let step_class = format!("minga-text-{}", step.name());
    let empty = line.runs.is_empty() || line.runs.iter().all(|r| r.text.is_empty());
    if empty {
        let mut classes = vec![step_class.as_str()];
        if monospaced {
            classes.push("monospace");
        } else if step == TypeStep::Title {
            classes.push("minga-agent-prose-line");
        }
        return gtk::Label::builder()
            .label(" ")
            .xalign(0.0)
            .css_classes(classes)
            .build()
            .upcast();
    }

    let hscroll = allow_horizontal_scroll && should_scroll_horizontally(&line.runs);
    let (markup, has_links) =
        styled_line_markup_with_softening(&line.runs, monospaced, soften_prose);
    let mut classes = vec![step_class.as_str()];
    if monospaced {
        classes.push("monospace");
    } else if step == TypeStep::Title {
        classes.push("minga-agent-prose-line");
    }

    let label = gtk::Label::builder()
        .xalign(0.0)
        .selectable(true)
        .wrap(!hscroll)
        .wrap_mode(gtk::pango::WrapMode::WordChar)
        .css_classes(classes)
        .build();
    label.set_markup(&markup);

    if has_links {
        label.connect_activate_link(|lbl, uri| {
            if let Some(safe) = safe_link_url(uri) {
                let window = lbl.root().and_then(|r| r.downcast::<gtk::Window>().ok());
                gtk::UriLauncher::new(safe).launch(
                    window.as_ref(),
                    None::<&gio::Cancellable>,
                    |_| {},
                );
            }
            glib::Propagation::Stop
        });
    }

    if hscroll {
        let scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Automatic)
            .vscrollbar_policy(gtk::PolicyType::Never)
            .propagate_natural_height(true)
            .child(&label)
            .build();
        scroller.upcast()
    } else {
        label.upcast()
    }
}

/// Renders a vertical stack of `StyledLine`s (`AgentChatView.markdownLines`).
pub fn render_styled_lines(
    lines: &[StyledLine],
    step: TypeStep,
    monospaced: bool,
    allow_horizontal_scroll: bool,
) -> gtk::Box {
    render_styled_lines_with_softening(lines, step, monospaced, allow_horizontal_scroll, false)
}

/// Renders a vertical stack of `StyledLine`s, optionally softening non-bold prose runs.
pub fn render_styled_lines_with_softening(
    lines: &[StyledLine],
    step: TypeStep,
    monospaced: bool,
    allow_horizontal_scroll: bool,
    soften_prose: bool,
) -> gtk::Box {
    let vbox = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(metrics::spacing::HAIRLINE as i32)
        .hexpand(true)
        .build();
    for line in lines {
        vbox.append(&render_styled_line_with_softening(
            line,
            step,
            monospaced,
            allow_horizontal_scroll,
            soften_prose,
        ));
    }
    vbox
}

/// Strips leading indentation spaces and list marker prefix emitted by `markdown_highlight.ex`.
pub fn extract_list_marker(line: &StyledLine, fallback: &str) -> (String, StyledLine) {
    let Some(first) = line.runs.first() else {
        return (fallback.to_string(), line.clone());
    };
    let text = checked_text(&first.text);
    let trimmed = text.trim_start_matches(' ');
    let (marker, rest) = if let Some(after) = trimmed.strip_prefix("\u{2022} ") {
        ("\u{2022}".to_string(), after)
    } else if let Some(after) = trimmed.strip_prefix("- ") {
        ("\u{2022}".to_string(), after)
    } else if let Some(after) = trimmed.strip_prefix("* ") {
        ("\u{2022}".to_string(), after)
    } else if let Some((digits, after)) = trimmed.split_once(". ")
        && !digits.is_empty()
        && digits.bytes().all(|b| b.is_ascii_digit())
    {
        (format!("{digits}."), after)
    } else {
        return (fallback.to_string(), line.clone());
    };

    let mut runs = line.runs.clone();
    if rest.is_empty() {
        runs.remove(0);
    } else {
        runs[0].text = rest.as_bytes().to_vec();
    }
    (marker, StyledLine { runs })
}

/// Renders BEAM-authored semantic `MarkdownBlock`s (`AgentChatView.assistantMarkdownBlock`).
pub fn render_markdown_blocks(blocks: &[MarkdownBlock]) -> gtk::Box {
    let vbox = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(metrics::spacing::MD as i32)
        .hexpand(true)
        .build();

    for block in blocks {
        let widget: gtk::Widget = match &block.content {
            MarkdownContent::Paragraph { lines } => {
                render_styled_lines_with_softening(lines, TypeStep::Title, false, true, true)
                    .upcast()
            }
            MarkdownContent::Heading { level, lines } => {
                let step = if *level <= 1 {
                    TypeStep::Heading
                } else {
                    TypeStep::Toolbar
                };
                render_styled_lines(lines, step, false, true).upcast()
            }
            MarkdownContent::ListItem {
                indent,
                ordered,
                ordinal,
                lines,
            } => {
                let fallback = if *ordered {
                    format!("{ordinal}.")
                } else {
                    "\u{2022}".to_string()
                };
                let (marker, body_lines) = if let Some(first) = lines.first() {
                    let (m, stripped) = extract_list_marker(first, &fallback);
                    let mut rest = Vec::with_capacity(lines.len());
                    rest.push(stripped);
                    rest.extend(lines.iter().skip(1).cloned());
                    (m, rest)
                } else {
                    (fallback, Vec::new())
                };
                let row = gtk::Box::builder()
                    .orientation(gtk::Orientation::Horizontal)
                    .spacing(0)
                    .hexpand(true)
                    .margin_start(
                        i32::from(*indent) * metrics::conversation::LIST_INDENT_STEP_PX as i32,
                    )
                    .build();
                let marker_lbl = gtk::Label::builder()
                    .label(&marker)
                    .xalign(0.0)
                    .yalign(0.0)
                    .valign(gtk::Align::Start)
                    .width_request(metrics::conversation::LIST_INDENT_STEP_PX as i32)
                    .margin_end(if *ordered {
                        metrics::spacing::XS as i32
                    } else {
                        0
                    })
                    .css_classes(["minga-agent-list-marker"])
                    .build();
                row.append(&marker_lbl);
                let body = render_styled_lines_with_softening(
                    &body_lines,
                    TypeStep::Title,
                    false,
                    true,
                    true,
                );
                row.append(&body);
                row.upcast()
            }
            MarkdownContent::Blockquote { lines } => {
                let quote =
                    render_styled_lines_with_softening(lines, TypeStep::Title, false, true, true);
                quote.add_css_class("minga-agent-md-blockquote");
                quote.upcast()
            }
            MarkdownContent::Rule => gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .hexpand(true)
                .css_classes(["minga-agent-md-rule"])
                .build()
                .upcast(),
            MarkdownContent::Spacer { height } => {
                let px = i32::from((*height).max(1)) * 6;
                gtk::Box::builder()
                    .orientation(gtk::Orientation::Vertical)
                    .height_request(px)
                    .build()
                    .upcast()
            }
            MarkdownContent::CodeBlock {
                language,
                label,
                target_path,
                lines,
                ..
            } => render_code_card(
                language,
                label,
                target_path,
                block.flags & BLOCK_FLAG_COMPLETE != 0,
                lines,
            )
            .upcast(),
        };
        vbox.append(&widget);
    }

    vbox
}

fn render_code_card(
    language: &[u8],
    label: &[u8],
    target_path: &[u8],
    is_complete: bool,
    lines: &[StyledLine],
) -> gtk::Box {
    let card = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(metrics::spacing::SM as i32)
        .hexpand(true)
        .css_classes(["minga-agent-code-card"])
        .build();

    let header = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::SM as i32)
        .build();

    let label_str = checked_text(label);
    let lang_str = checked_text(language);
    let title_str = if !label_str.is_empty() {
        label_str.as_ref()
    } else if !lang_str.is_empty() {
        lang_str.as_ref()
    } else {
        "Code"
    };

    let title_lbl = gtk::Label::builder()
        .label(title_str)
        .xalign(0.0)
        .css_classes(["minga-agent-code-header", "minga-medium"])
        .build();
    header.append(&title_lbl);

    let path_str = checked_text(target_path);
    if !path_str.is_empty() {
        let path_lbl = gtk::Label::builder()
            .label(path_str.as_ref())
            .xalign(0.0)
            .ellipsize(gtk::pango::EllipsizeMode::Middle)
            .css_classes(["minga-agent-code-meta"])
            .build();
        header.append(&path_lbl);
    }

    if !is_complete {
        let streaming_lbl = gtk::Label::builder()
            .label("streaming")
            .xalign(0.0)
            .css_classes(["minga-agent-code-meta"])
            .build();
        header.append(&streaming_lbl);
    }

    card.append(&header);

    let code_lines = render_styled_lines(lines, TypeStep::Body, true, false);
    code_lines.set_margin_top(metrics::spacing::HAIRLINE as i32);
    code_lines.set_margin_bottom(metrics::spacing::HAIRLINE as i32);

    let scroller = gtk::ScrolledWindow::builder()
        .hscrollbar_policy(gtk::PolicyType::Automatic)
        .vscrollbar_policy(gtk::PolicyType::Never)
        .propagate_natural_height(true)
        .hexpand(true)
        .child(&code_lines)
        .build();
    card.append(&scroller);

    let accessible = format!(
        "Code block, {title_str}, {} lines, {}",
        lines.len(),
        if is_complete { "complete" } else { "streaming" }
    );
    card.update_property(&[gtk::accessible::Property::Label(&accessible)]);
    card
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn safe_link_url_accepts_external_web_and_mailto_only() {
        assert_eq!(
            safe_link_url("https://example.com/docs"),
            Some("https://example.com/docs")
        );
        assert_eq!(
            safe_link_url("http://localhost:4000/api"),
            Some("http://localhost:4000/api")
        );
        assert_eq!(
            safe_link_url("mailto:dev@example.com"),
            Some("mailto:dev@example.com")
        );

        assert_eq!(safe_link_url("file:///etc/passwd"), None);
        assert_eq!(safe_link_url("/Users/me/code/retry.ex"), None);
        assert_eq!(safe_link_url("lib/minga/retry.ex"), None);
        assert_eq!(safe_link_url("https://"), None);
        assert_eq!(safe_link_url("mailto:"), None);
        assert_eq!(safe_link_url("javascript:alert(1)"), None);
    }

    #[test]
    fn local_url_run_produces_no_anchor_markup() {
        let runs = vec![StyledRun {
            text: b"retry.ex".to_vec(),
            fg: 0x8CAAEE,
            bg: 0,
            flags: RUN_FLAG_UNDERLINE | RUN_FLAG_LINK,
            url: Some(b"file:///home/user/retry.ex".to_vec()),
        }];
        let (markup, has_links) = styled_line_markup(&runs, false);
        assert!(!has_links);
        assert!(!markup.contains("<a "));
        assert!(markup.contains("underline=\"single\""));
        assert!(markup.contains("retry.ex"));
    }

    #[test]
    fn https_url_run_produces_anchor_markup() {
        let runs = vec![StyledRun {
            text: b"docs".to_vec(),
            fg: 0x8CAAEE,
            bg: 0,
            flags: RUN_FLAG_UNDERLINE | RUN_FLAG_LINK,
            url: Some(b"https://example.com/guide?a=1&b=2".to_vec()),
        }];
        let (markup, has_links) = styled_line_markup(&runs, false);
        assert!(has_links);
        assert!(markup.contains("<a href=\"https://example.com/guide?a=1&amp;b=2\">"));
    }

    #[test]
    fn extract_list_marker_strips_indent_and_prefix() {
        let bullet = StyledLine {
            runs: vec![StyledRun {
                text: b"  \xe2\x80\xa2 Doubles each attempt".to_vec(),
                fg: 0,
                bg: 0,
                flags: 0,
                url: None,
            }],
        };
        let (marker, rest) = extract_list_marker(&bullet, "\u{2022}");
        assert_eq!(marker, "\u{2022}");
        assert_eq!(rest.runs[0].text, b"Doubles each attempt");

        let ordered = StyledLine {
            runs: vec![StyledRun {
                text: b"12. Cap at 30 s".to_vec(),
                fg: 0,
                bg: 0,
                flags: 0,
                url: None,
            }],
        };
        let (marker, rest) = extract_list_marker(&ordered, "12.");
        assert_eq!(marker, "12.");
        assert_eq!(rest.runs[0].text, b"Cap at 30 s");
    }

    #[test]
    fn styled_line_markup_softens_prose_without_dimming_bold_or_code() {
        let runs = vec![
            StyledRun {
                text: b"plain ".to_vec(),
                fg: 0,
                bg: 0,
                flags: 0,
                url: None,
            },
            StyledRun {
                text: b"bold".to_vec(),
                fg: 0,
                bg: 0,
                flags: RUN_FLAG_BOLD,
                url: None,
            },
            StyledRun {
                text: b"code".to_vec(),
                fg: 0,
                bg: 0,
                flags: RUN_FLAG_CODE,
                url: None,
            },
        ];
        let (markup, _) = styled_line_markup_with_softening(&runs, false, true);
        assert!(markup.contains("<span fgalpha=\"85%\">plain </span>"));
        assert!(markup.contains("<span weight=\"bold\">bold</span>"));
        assert!(markup.contains("<span font_family=\"monospace\">code</span>"));
        gtk::pango::parse_markup(&markup, '\0').expect("valid Pango markup");
    }
}
