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

        let mut span = String::from("<span");
        if run.fg != 0 {
            let r = (run.fg >> 16) & 0xFF;
            let g = (run.fg >> 8) & 0xFF;
            let b = run.fg & 0xFF;
            span.push_str(&format!(" foreground=\"#{r:02x}{g:02x}{b:02x}\""));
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
    let (markup, has_links) = styled_line_markup(&line.runs, monospaced);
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
    let vbox = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(metrics::spacing::HAIRLINE as i32)
        .hexpand(true)
        .build();
    for line in lines {
        vbox.append(&render_styled_line(
            line,
            step,
            monospaced,
            allow_horizontal_scroll,
        ));
    }
    vbox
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
                render_styled_lines(lines, TypeStep::Title, false, true).upcast()
            }
            MarkdownContent::Heading { level, lines } => {
                let step = if *level <= 1 {
                    TypeStep::Heading
                } else {
                    TypeStep::Toolbar
                };
                render_styled_lines(lines, step, false, true).upcast()
            }
            MarkdownContent::ListItem { indent, lines, .. } => {
                let item = render_styled_lines(lines, TypeStep::Title, false, true);
                item.set_margin_start(i32::from(*indent) * metrics::spacing::LG as i32);
                item.upcast()
            }
            MarkdownContent::Blockquote { lines } => {
                let quote = render_styled_lines(lines, TypeStep::Title, false, true);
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
}
