//! What one frame changed in the editor, read from its commands in wire order: the windows whose content, chrome, rows or render state it changed, the windows it sent whole with `full_refresh`, whether it sent an editor-wide setting, and the line spacing and cursor animation it sent. The shell reuses what a frame left alone and redraws what it changed, so these are facts about the frame, not state the model keeps: each published frame replaces them.

use std::collections::BTreeSet;

use minga_wire::Command;
use minga_wire::hand::presentation_target::PresentationTarget;

/// What one published frame changed. A keyframe replaces every window, so the shell treats every window as changed whatever the sets hold.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct FrameFacts {
    /// The frame was a keyframe (`base_frame_seq` 0).
    pub keyframe: bool,
    /// Windows whose content the frame changed: `gui_window_content`, any of the three window deltas, or `gui_resident_semantics`. Ascending.
    pub content_changed: Vec<u16>,
    /// Windows whose gutter, indent guides or text presentation the frame sent. Ascending.
    pub chrome_changed: Vec<u16>,
    /// Windows whose last `gui_window_content` in the frame set `full_refresh` and that no later delta in the frame changed. Ascending.
    pub full_refresh: Vec<u16>,
    /// Windows whose rows the frame replaced, spliced or changed: a `gui_window_content`, or a viewport or rows delta that carries row entries or splices. An echo that moves only the viewport leaves the rows. Ascending.
    pub rows_changed: Vec<u16>,
    /// Windows whose rows, overlays or viewport the frame changed; a window whose resident semantics alone changed keeps its render state. Ascending.
    pub state_changed: Vec<u16>,
    /// The frame sent an editor-wide command the editor draws: cursor shape, link cursor, presentation target, gutter separator, cursorline, split separators, cursor animation, line spacing or a registered font.
    pub editor_changed: bool,
    /// The frame sent a command that changes how the editor's text lays out: line spacing or a registered font.
    pub text_metrics_changed: bool,
    /// The last `gui_line_spacing` the frame sent, in hundredths.
    pub line_spacing_x100: Option<u16>,
    /// The last `gui_cursor_animation` the frame sent.
    pub cursor_animation: Option<bool>,
}

/// A frame's `presentation_target`, which names only the frame that carries it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct FrameTarget {
    pub token: u64,
    pub window_id: u16,
    pub revision: u32,
    pub focus_required: bool,
}

impl From<&PresentationTarget> for FrameTarget {
    fn from(target: &PresentationTarget) -> FrameTarget {
        FrameTarget {
            token: target.token,
            window_id: target.window_id,
            revision: target.revision,
            focus_required: target.focus_required,
        }
    }
}

/// The last `presentation_target` among `commands`, whether or not the frame they belong to commits.
pub fn presentation_target(commands: &[Command]) -> Option<FrameTarget> {
    commands.iter().rev().find_map(|command| match command {
        Command::PresentationTarget(target) => Some(FrameTarget::from(target)),
        _ => None,
    })
}

impl FrameFacts {
    /// The facts of the frame whose commands, between `begin_frame` and `commit_frame`, are `commands`.
    pub fn of(keyframe: bool, commands: &[Command]) -> FrameFacts {
        let mut sets = Sets::default();
        let mut facts = FrameFacts {
            keyframe,
            ..FrameFacts::default()
        };
        for command in commands {
            match command {
                Command::GuiWindowContent(content) => {
                    if let Some(header) = &content.header {
                        let id = header.window_id;
                        sets.content.insert(id);
                        sets.rows.insert(id);
                        sets.state.insert(id);
                        if header.flags & 0x01 != 0 {
                            sets.full_refresh.insert(id);
                        } else {
                            sets.full_refresh.remove(&id);
                        }
                    }
                }
                Command::GuiWindowOverlayDelta(delta) => sets.delta(delta.window_id, false),
                Command::GuiWindowViewportDelta(delta) => {
                    if let Some(header) = &delta.header {
                        let rows = delta.rows.as_ref().is_some_and(|l| !l.entries.is_empty());
                        sets.delta(header.window_id, rows);
                    }
                }
                Command::GuiWindowRowsDelta(delta) => {
                    if let Some(header) = &delta.header {
                        let rows = delta.rows.as_ref().is_some_and(|l| !l.entries.is_empty())
                            || delta
                                .row_splices
                                .as_ref()
                                .is_some_and(|s| !s.splices.is_empty());
                        sets.delta(header.window_id, rows);
                    }
                }
                Command::GuiResidentSemantics(update) => {
                    sets.content.insert(update.window_id);
                }
                Command::GuiGutter(gutter) => {
                    if let Some(window) = &gutter.window {
                        sets.chrome.insert(window.window_id);
                    }
                }
                Command::GuiIndentGuides(guides) => {
                    sets.chrome.insert(guides.window_id);
                }
                Command::GuiTextPresentation(presentation) => {
                    sets.chrome.insert(presentation.window_id);
                }
                Command::SetCursorShape(_)
                | Command::SetLinkCursor(_)
                | Command::PresentationTarget(_)
                | Command::GuiGutterSep(_)
                | Command::GuiCursorline(_)
                | Command::GuiSplitSeparators(_) => facts.editor_changed = true,
                Command::GuiCursorAnimation(animation) => {
                    facts.editor_changed = true;
                    facts.cursor_animation = Some(animation.enabled);
                }
                Command::GuiLineSpacing(spacing) => {
                    facts.editor_changed = true;
                    facts.text_metrics_changed = true;
                    facts.line_spacing_x100 = Some(spacing.spacing_x100);
                }
                Command::RegisterFont(_) => {
                    facts.editor_changed = true;
                    facts.text_metrics_changed = true;
                }
                _ => {}
            }
        }
        facts.content_changed = sets.content.into_iter().collect();
        facts.chrome_changed = sets.chrome.into_iter().collect();
        facts.full_refresh = sets.full_refresh.into_iter().collect();
        facts.rows_changed = sets.rows.into_iter().collect();
        facts.state_changed = sets.state.into_iter().collect();
        facts
    }

    /// Whether the frame changed any window, or replaced them all.
    pub fn windows_changed(&self) -> bool {
        self.keyframe || !self.content_changed.is_empty() || !self.chrome_changed.is_empty()
    }
}

#[derive(Default)]
struct Sets {
    content: BTreeSet<u16>,
    chrome: BTreeSet<u16>,
    full_refresh: BTreeSet<u16>,
    rows: BTreeSet<u16>,
    state: BTreeSet<u16>,
}

impl Sets {
    /// A delta changes the window's content and render state, and its rows when it carries row entries or splices; the window is no longer the one a `full_refresh` content sent.
    fn delta(&mut self, window_id: u16, rows: bool) {
        self.content.insert(window_id);
        self.state.insert(window_id);
        self.full_refresh.remove(&window_id);
        if rows {
            self.rows.insert(window_id);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{FrameFacts, presentation_target};
    use minga_wire::Command;
    use minga_wire::generated::messages::{
        GuiCursorline, GuiGutter, GuiGutterWindow, GuiWindowContentHeader,
        GuiWindowRowsDeltaHeader, GuiWindowViewportDeltaHeader,
    };
    use minga_wire::hand::gui_cursor_animation::GuiCursorAnimation;
    use minga_wire::hand::gui_indent_guides::GuiIndentGuides;
    use minga_wire::hand::gui_line_spacing::GuiLineSpacing;
    use minga_wire::hand::gui_text_presentation::GuiTextPresentation;
    use minga_wire::hand::gui_window_content::GuiWindowContent;
    use minga_wire::hand::gui_window_overlay_delta::GuiWindowOverlayDelta;
    use minga_wire::hand::gui_window_rows_delta::GuiWindowRowsDelta;
    use minga_wire::hand::gui_window_viewport_delta::GuiWindowViewportDelta;
    use minga_wire::hand::presentation_target::PresentationTarget;
    use minga_wire::hand::register_font::RegisterFont;
    use minga_wire::hand::window_rows::{RowEntry, RowEntryList, RowSplice, RowSplices};

    fn content(window_id: u16, full_refresh: bool) -> Command {
        Command::GuiWindowContent(GuiWindowContent {
            header: Some(GuiWindowContentHeader {
                window_id,
                flags: u8::from(full_refresh),
                ..GuiWindowContentHeader::default()
            }),
            ..GuiWindowContent::default()
        })
    }

    fn viewport(window_id: u16, rows: &[RowEntry]) -> Command {
        Command::GuiWindowViewportDelta(GuiWindowViewportDelta {
            header: Some(GuiWindowViewportDeltaHeader {
                window_id,
                ..GuiWindowViewportDeltaHeader::default()
            }),
            rows: Some(RowEntryList {
                entries: rows.to_vec(),
                ..RowEntryList::default()
            }),
            ..GuiWindowViewportDelta::default()
        })
    }

    fn spliced(window_id: u16, splices: Vec<RowSplice>) -> Command {
        Command::GuiWindowRowsDelta(GuiWindowRowsDelta {
            header: Some(GuiWindowRowsDeltaHeader {
                window_id,
                ..GuiWindowRowsDeltaHeader::default()
            }),
            row_splices: Some(RowSplices {
                splices,
                ..RowSplices::default()
            }),
            ..GuiWindowRowsDelta::default()
        })
    }

    fn overlay(window_id: u16) -> Command {
        Command::GuiWindowOverlayDelta(GuiWindowOverlayDelta {
            window_id,
            ..GuiWindowOverlayDelta::default()
        })
    }

    #[test]
    fn window_commands_sort_each_window_into_what_they_changed() {
        let row = RowEntry::Ref {
            row_id: 1,
            content_hash: 2,
        };
        let commands = vec![
            content(1, true),
            content(2, true),
            // A later delta makes window 2 no longer the window the full refresh sent.
            overlay(2),
            // An echo that moves only the viewport leaves the rows.
            viewport(3, &[]),
            viewport(4, &[row]),
            spliced(5, vec![RowSplice::default()]),
            spliced(6, Vec::new()),
            Command::GuiResidentSemantics(Default::default()),
            Command::GuiGutter(GuiGutter {
                window: Some(GuiGutterWindow {
                    window_id: 8,
                    ..GuiGutterWindow::default()
                }),
                ..GuiGutter::default()
            }),
            Command::GuiIndentGuides(GuiIndentGuides {
                window_id: 9,
                ..Default::default()
            }),
            Command::GuiTextPresentation(GuiTextPresentation {
                window_id: 10,
                presentation_id: 1,
            }),
        ];
        let facts = FrameFacts::of(false, &commands);
        assert_eq!(facts.content_changed, vec![0, 1, 2, 3, 4, 5, 6]);
        assert_eq!(facts.chrome_changed, vec![8, 9, 10]);
        assert_eq!(facts.full_refresh, vec![1]);
        assert_eq!(facts.rows_changed, vec![1, 2, 4, 5]);
        assert_eq!(facts.state_changed, vec![1, 2, 3, 4, 5, 6]);
        assert!(!facts.editor_changed);
        assert!(!facts.text_metrics_changed);
        assert!(facts.windows_changed());
    }

    #[test]
    fn a_later_content_without_full_refresh_clears_it() {
        let facts = FrameFacts::of(false, &[content(1, true), content(1, false)]);
        assert!(facts.full_refresh.is_empty());
        assert_eq!(facts.rows_changed, vec![1]);
    }

    #[test]
    fn editor_wide_commands_and_their_last_values() {
        let facts = FrameFacts::of(
            false,
            &[
                Command::GuiLineSpacing(GuiLineSpacing { spacing_x100: 120 }),
                Command::GuiLineSpacing(GuiLineSpacing { spacing_x100: 150 }),
                Command::GuiCursorAnimation(GuiCursorAnimation { enabled: false }),
            ],
        );
        assert_eq!(facts.line_spacing_x100, Some(150));
        assert_eq!(facts.cursor_animation, Some(false));
        assert!(facts.editor_changed && facts.text_metrics_changed);
        assert!(!facts.windows_changed());

        let cursorline = FrameFacts::of(false, &[Command::GuiCursorline(GuiCursorline::default())]);
        assert!(cursorline.editor_changed && !cursorline.text_metrics_changed);
        let font = FrameFacts::of(
            false,
            &[Command::RegisterFont(RegisterFont {
                font_id: 1,
                name: b"Menlo".to_vec(),
            })],
        );
        assert!(font.editor_changed && font.text_metrics_changed);
        assert_eq!(font.line_spacing_x100, None);

        let keyframe = FrameFacts::of(true, &[]);
        assert!(keyframe.windows_changed() && !keyframe.editor_changed);
    }

    #[test]
    fn the_presentation_target_is_the_last_one_the_frame_sent() {
        let target = |token| {
            Command::PresentationTarget(PresentationTarget {
                token,
                window_id: 1,
                revision: 2,
                focus_required: true,
            })
        };
        assert_eq!(presentation_target(&[content(1, false)]), None);
        let found = presentation_target(&[target(4), content(1, false), target(5)]).unwrap();
        assert_eq!(
            (
                found.token,
                found.window_id,
                found.revision,
                found.focus_required
            ),
            (5, 1, 2, true)
        );
        assert!(FrameFacts::of(false, &[target(4)]).editor_changed);
    }
}
