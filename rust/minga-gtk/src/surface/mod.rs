//! Surfaces: each part of the window the BEAM describes, one module each.
//!
//! A surface implements [`Surface`]. The shell builds every surface once with an [`IntentSink`], places its widget, and calls [`Surface::present`] on the main loop after each published frame with the committed model by shared reference. A surface keeps nothing it read past the call except what it needs to draw, never writes the model, and sends what the user does through its sink. That is the whole contract; `rust/AGENTS.md` ("Surfaces") says how a surface ticket uses it.
//!
//! Most surfaces are not drawn yet. Each of those shows [`Fallback`]: the design's empty-state anatomy (`docs/design/surfaces.md`, "Empty states and notices with actions"; `docs/design/anatomy.md`, "Empty state") with a title that names the surface and one muted line, shown exactly while the BEAM says the surface is open. Keys keep going to the BEAM, so the surface still works by keyboard. The agent surfaces stay placeholders until the macOS redesign (#5430, #5432, #5433, #5434) settles them.

pub mod act_menu;
pub mod agent;
pub mod agent_approval_card;
pub mod agent_completion;
pub mod agent_composer;
pub mod agent_question_card;
pub mod drawers;
pub mod editor;
pub mod fallback;
pub mod file_tree;
pub mod minibuffer;
pub mod modeline;
pub mod pane_header;
pub mod panels;
pub mod picker;
pub mod popups;
pub mod task_review;
pub mod tasks_drawer;
pub mod which_key;

use gtk4 as gtk;
use minga_model::Committed;
use minga_wire::Command;
use minga_wire::hand::gui_agent_help::GuiAgentHelp;
use minga_wire::hand::gui_edit_timeline::TimelineVisibility;
use minga_wire::hand::gui_empty_state::GuiEmptyState;
use minga_wire::hand::gui_file_tree::TreeState;
use minga_wire::hand::gui_float_popup::GuiFloatPopup;
use minga_wire::hand::gui_hover_popup::GuiHoverPopup;
use minga_wire::hand::gui_minibuffer::GuiMinibuffer;
use minga_wire::hand::gui_signature_help::GuiSignatureHelp;
use minga_wire::hand::gui_which_key::GuiWhichKey;

pub use fallback::Fallback;

pub use crate::shell::chrome::Chrome;
pub use crate::shell::intents::IntentSink;

/// What a surface reads: the published model and the chrome published with it.
#[derive(Clone, Copy)]
pub struct Presented<'a> {
    pub committed: &'a Committed,
    pub chrome: &'a Chrome,
}

/// One surface of the window.
pub trait Surface {
    /// Which surface this is.
    fn kind(&self) -> SurfaceKind;

    /// The surface's root widget. The shell places it once, where [`SurfaceKind::placement`] says, and never reparents it.
    fn widget(&self) -> gtk::Widget;

    /// Shows the published model. Called on the main loop after every published frame and theme change, never while another frame is being applied.
    fn present(&self, model: Presented<'_>);
}

/// Where the shell puts a surface's widget.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Placement {
    /// The editor panes, filling the area between the window's top and the modeline.
    Editor,
    /// A bottom drawer split between the editor panes and the modeline.
    Drawer,
    /// The bar along the bottom of the window.
    Bottom,
    /// Over the editor, anchored as given.
    Over {
        halign: gtk::Align,
        valign: gtk::Align,
    },
    /// Over the entire window (above panes, drawers, and modeline).
    Window,
}

/// Every surface the BEAM can send, in the order their placeholders stack (later is on top).
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum SurfaceKind {
    /// The editor panes: window content, gutters, guides, separators (`surface::editor`).
    Editor,
    /// The modeline and search state (`gui_status_bar`, `gui_search_state`).
    Modeline,
    /// The home screen with no file open (`gui_empty_state`).
    EmptyState,
    /// The file tree (`gui_file_tree`, `gui_file_tree_selection`).
    FileTree,
    /// Any other sidebar the BEAM shows (`gui_sidebars`, `gui_git_status`, `gui_observatory`).
    Sidebar,
    /// Diagnostics (`gui_diagnostics_drawer`).
    DiagnosticsDrawer,
    /// Quickfix (`gui_quickfix_drawer`).
    QuickfixDrawer,
    /// Output (`gui_output_drawer`).
    OutputDrawer,
    /// Tasks (`gui_tasks_drawer`).
    TasksDrawer,
    /// The agent conversation (`gui_agent_chat`, `gui_agent_transcript`).
    AgentChat,
    /// The agent's queued messages (`gui_agent_queue`).
    AgentQueue,
    /// A subagent's peek (`gui_subagent_peek`, `gui_subagent_peek_transcript`).
    SubagentPeek,
    /// The agent's key help (`gui_agent_help`), stacked above chat and subagent peek.
    AgentHelp,
    /// Task review (`gui_task_review`).
    TaskReview,
    /// The edit timeline (`gui_edit_timeline`).
    EditTimeline,
    /// Extension overlays and panels (`gui_extension_overlay`, `gui_extension_panel`).
    Extension,
    /// The settings panel's data (`gui_config_state`); the BEAM opens no panel by sending it.
    Settings,
    /// Notifications (`gui_notifications`).
    Notifications,
    /// Hover (`gui_hover_popup`, `gui_hover_action`).
    Hover,
    /// Signature help (`gui_signature_help`).
    SignatureHelp,
    /// A floating popup (`gui_float_popup`).
    FloatPopup,
    /// Completion (`gui_completion`, `gui_completion_selection`).
    Completion,
    /// The act menu (`gui_act_menu`).
    ActMenu,
    /// The picker (`gui_picker`, `gui_picker_preview`, `gui_picker_selection`).
    Picker,
    /// Which-key (`gui_which_key_panel`, `gui_which_key`).
    WhichKey,
    /// The command line and prompts (`gui_minibuffer`).
    Minibuffer,
}

impl SurfaceKind {
    /// The surface a command belongs to, and whether it opens (`Some(true)`), closes (`Some(false)`) or only updates (`None`) it. `None` for a command that is not a surface's: frame markers, model state and effects.
    pub fn of(command: &Command) -> Option<(SurfaceKind, Option<bool>)> {
        use SurfaceKind as K;
        let open = |v: u8| Some(v != 0);
        let found = match command {
            Command::GuiWindowContent(_)
            | Command::GuiWindowViewportDelta(_)
            | Command::GuiWindowRowsDelta(_)
            | Command::GuiWindowOverlayDelta(_)
            | Command::GuiResidentSemantics(_)
            | Command::GuiSplitSeparators(_)
            | Command::GuiGutterSep(_)
            | Command::GuiCursorline(_)
            | Command::GuiSurfaceLayout(_)
            | Command::SetCursorShape(_) => (K::Editor, None),
            Command::GuiStatusBar(_) | Command::GuiSearchState(_) => (K::Modeline, None),
            Command::GuiEmptyState(state) => (
                K::EmptyState,
                Some(matches!(state, GuiEmptyState::Visible(_))),
            ),
            Command::GuiFileTree(tree) => (K::FileTree, Some(tree.tree_state != TreeState::Hidden)),
            Command::GuiFileTreeSelection(_) => (K::FileTree, None),
            Command::GuiSidebars(sidebars) => (
                K::Sidebar,
                Some(
                    sidebars
                        .sidebars
                        .iter()
                        .any(|s| s.flags & 0x01 != 0 && s.semantic_kind != b"file_tree"),
                ),
            ),
            Command::GuiGitStatus(_) | Command::GuiObservatory(_) => (K::Sidebar, None),
            Command::GuiDiagnosticsDrawer(d) => (K::DiagnosticsDrawer, Some(d.offer != 0)),
            Command::GuiQuickfixDrawer(d) => (K::QuickfixDrawer, Some(d.offer != 0)),
            Command::GuiOutputDrawer(d) => (K::OutputDrawer, Some(d.offer != 0)),
            Command::GuiTasksDrawer(d) => (K::TasksDrawer, open(d.visible)),
            Command::GuiAgentChat(chat) => (K::AgentChat, Some(!chat.sections.is_empty())),
            Command::GuiAgentTranscript(_) => (K::AgentChat, None),
            Command::GuiAgentQueue(q) => (K::AgentQueue, open(q.visible)),
            Command::GuiAgentHelp(help) => {
                (K::AgentHelp, Some(matches!(help, GuiAgentHelp::Visible(_))))
            }
            Command::GuiSubagentPeek(peek) => (
                K::SubagentPeek,
                Some(!peek.panes.is_empty() || !peek.steps.is_empty()),
            ),
            Command::GuiSubagentPeekTranscript(_) => (K::SubagentPeek, None),
            Command::GuiTaskReview(review) => (
                K::TaskReview,
                Some(review.generation != 0 || review.offer != 0),
            ),
            Command::GuiEditTimeline(t) => (
                K::EditTimeline,
                Some(matches!(t.visibility, TimelineVisibility::Visible { .. })),
            ),
            Command::GuiExtensionOverlay(o) => (K::Extension, Some(!o.entries.is_empty())),
            Command::GuiExtensionPanel(p) => (K::Extension, Some(!p.panels.is_empty())),
            Command::GuiConfigState(_) => (K::Settings, None),
            // The first byte is the payload version, not a flag: a notification on the list is what makes the surface open.
            Command::GuiNotifications(n) => (K::Notifications, Some(!n.notifications.is_empty())),
            Command::GuiHoverPopup(h) => (K::Hover, Some(!matches!(h, GuiHoverPopup::Hidden))),
            Command::GuiHoverAction(_) => (K::Hover, None),
            Command::GuiSignatureHelp(s) => (
                K::SignatureHelp,
                Some(!matches!(s, GuiSignatureHelp::Hidden)),
            ),
            Command::GuiFloatPopup(f) => (K::FloatPopup, Some(!matches!(f, GuiFloatPopup::Hidden))),
            Command::GuiCompletion(c) => (K::Completion, open(c.visible)),
            Command::GuiCompletionSelection(_) => (K::Completion, None),
            Command::GuiActMenu(m) => (K::ActMenu, open(m.visible)),
            Command::GuiPicker(p) => (
                K::Picker,
                Some(p.header.as_ref().map_or_else(
                    || {
                        p.query.is_some()
                            || p.items.is_some()
                            || p.empty.is_some()
                            || p.load_status.is_some()
                    },
                    |h| h.visible != 0,
                )),
            ),
            Command::GuiPickerPreview(_) | Command::GuiPickerSelection(_) => (K::Picker, None),
            Command::GuiWhichKey(w) => (K::WhichKey, Some(!matches!(w, GuiWhichKey::Hidden))),
            Command::GuiWhichKeyPanel(w) => (K::WhichKey, Some(w.visible != 0)),
            Command::GuiMinibuffer(m) => (K::Minibuffer, Some(!matches!(m, GuiMinibuffer::Hidden))),
            _ => return None,
        };
        Some(found)
    }

    /// The name a placeholder gives the surface, in sentence case.
    pub fn name(self) -> &'static str {
        use SurfaceKind as K;
        match self {
            K::Editor => "The editor",
            K::Modeline => "The modeline",
            K::EmptyState => "The home screen",
            K::FileTree => "The file tree",
            K::Sidebar => "This sidebar",
            K::DiagnosticsDrawer => "The diagnostics drawer",
            K::QuickfixDrawer => "The quickfix drawer",
            K::OutputDrawer => "The output drawer",
            K::TasksDrawer => "The tasks drawer",
            K::AgentChat => "The agent conversation",
            K::AgentQueue => "The agent's queue",
            K::AgentHelp => "Agent help",
            K::SubagentPeek => "The subagent peek",
            K::TaskReview => "Task review",
            K::EditTimeline => "The edit timeline",
            K::Extension => "This extension's panel",
            K::Settings => "Settings",
            K::Notifications => "Notifications",
            K::Hover => "Hover",
            K::SignatureHelp => "Signature help",
            K::FloatPopup => "This popup",
            K::Completion => "Completion",
            K::ActMenu => "The act menu",
            K::Picker => "The picker",
            K::WhichKey => "Which-key",
            K::Minibuffer => "The command line",
        }
    }

    /// Where the surface's widget goes.
    pub fn placement(self) -> Placement {
        use SurfaceKind as K;
        use gtk::Align as A;
        let over = |halign, valign| Placement::Over { halign, valign };
        match self {
            K::Editor => Placement::Editor,
            K::Modeline => Placement::Bottom,
            K::EmptyState | K::Settings | K::EditTimeline => over(A::Center, A::Center),
            K::Picker | K::WhichKey => over(A::Fill, A::Fill),
            K::FileTree | K::Sidebar => over(A::Start, A::Fill),
            K::AgentChat | K::TaskReview | K::AgentHelp | K::SubagentPeek => over(A::Fill, A::Fill),
            K::AgentQueue | K::Extension => over(A::End, A::Fill),
            K::DiagnosticsDrawer | K::QuickfixDrawer | K::OutputDrawer | K::Minibuffer => {
                over(A::Fill, A::End)
            }
            K::TasksDrawer => Placement::Drawer,
            K::Notifications => over(A::End, A::Start),
            K::Hover | K::SignatureHelp | K::FloatPopup | K::Completion => {
                over(A::Center, A::Start)
            }
            K::ActMenu => Placement::Window,
        }
    }
}

#[cfg(test)]
mod tests {
    use minga_wire::generated::messages::{GuiPicker, GuiWhichKeyPanel};

    use super::*;

    #[test]
    fn a_visible_panel_opens_and_a_hidden_one_closes() {
        assert_eq!(
            SurfaceKind::of(&Command::GuiWhichKey(GuiWhichKey::Visible(
                Default::default()
            ))),
            Some((SurfaceKind::WhichKey, Some(true)))
        );
        assert_eq!(
            SurfaceKind::of(&Command::GuiWhichKeyPanel(GuiWhichKeyPanel {
                visible: 1,
                ..GuiWhichKeyPanel::default()
            })),
            Some((SurfaceKind::WhichKey, Some(true)))
        );
        assert_eq!(
            SurfaceKind::of(&Command::GuiWhichKeyPanel(GuiWhichKeyPanel {
                visible: 0,
                ..GuiWhichKeyPanel::default()
            })),
            Some((SurfaceKind::WhichKey, Some(false)))
        );
        assert_eq!(
            SurfaceKind::of(&Command::GuiMinibuffer(GuiMinibuffer::Hidden)),
            Some((SurfaceKind::Minibuffer, Some(false)))
        );
        assert_eq!(
            SurfaceKind::WhichKey.placement(),
            Placement::Over {
                halign: gtk::Align::Fill,
                valign: gtk::Align::Fill,
            }
        );
    }

    #[test]
    fn a_picker_with_no_sections_is_closed() {
        assert_eq!(
            SurfaceKind::of(&Command::GuiPicker(GuiPicker::default())),
            Some((SurfaceKind::Picker, Some(false)))
        );
    }

    #[test]
    fn every_surface_has_a_name_and_a_place() {
        use SurfaceKind as K;
        for kind in [
            K::Editor,
            K::Modeline,
            K::EmptyState,
            K::FileTree,
            K::Sidebar,
            K::DiagnosticsDrawer,
            K::QuickfixDrawer,
            K::OutputDrawer,
            K::TasksDrawer,
            K::AgentChat,
            K::AgentQueue,
            K::AgentHelp,
            K::SubagentPeek,
            K::TaskReview,
            K::EditTimeline,
            K::Extension,
            K::Settings,
            K::Notifications,
            K::Hover,
            K::SignatureHelp,
            K::FloatPopup,
            K::Completion,
            K::ActMenu,
            K::Picker,
            K::WhichKey,
            K::Minibuffer,
        ] {
            assert!(!kind.name().is_empty());
            let _ = kind.placement();
        }
    }
}
