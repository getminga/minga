//! Every GUI surface the BEAM can open, update, or close, derived purely from wire commands.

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

/// Every surface the BEAM can send, in the order their placeholders stack (later is on top).
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
#[repr(u8)]
pub enum SurfaceKind {
    /// The editor panes: window content, gutters, guides, separators (`surface::editor`).
    Editor = 0,
    /// The modeline and search state (`gui_status_bar`, `gui_search_state`).
    Modeline = 1,
    /// The home screen with no file open (`gui_empty_state`).
    EmptyState = 2,
    /// The file tree (`gui_file_tree`, `gui_file_tree_selection`).
    FileTree = 3,
    /// Any other sidebar the BEAM shows (`gui_sidebars`, `gui_git_status`, `gui_observatory`).
    Sidebar = 4,
    /// Diagnostics (`gui_structured_list`).
    DiagnosticsDrawer = 5,
    /// Quickfix (`gui_structured_list`).
    QuickfixDrawer = 6,
    /// Output (`gui_output_drawer`).
    OutputDrawer = 7,
    /// Tasks (`gui_tasks_drawer`).
    TasksDrawer = 8,
    /// The agent conversation (`gui_agent_chat`, `gui_agent_transcript`).
    AgentChat = 9,
    /// The agent's queued messages (`gui_agent_queue`).
    AgentQueue = 10,
    /// A subagent's peek (`gui_subagent_peek`, `gui_subagent_peek_transcript`).
    SubagentPeek = 11,
    /// The agent's key help (`gui_agent_help`), stacked above chat and subagent peek.
    AgentHelp = 12,
    /// Task review (`gui_task_review`).
    TaskReview = 13,
    /// The edit timeline (`gui_edit_timeline`).
    EditTimeline = 14,
    /// Extension overlays and panels (`gui_extension_overlay`, `gui_extension_panel`).
    Extension = 15,
    /// The settings panel's data (`gui_config_state`); the BEAM opens no panel by sending it.
    Settings = 16,
    /// Notifications (`gui_notifications`).
    Notifications = 17,
    /// Hover (`gui_hover_popup`, `gui_hover_action`).
    Hover = 18,
    /// Signature help (`gui_signature_help`).
    SignatureHelp = 19,
    /// A floating popup (`gui_float_popup`).
    FloatPopup = 20,
    /// Completion (`gui_completion`, `gui_completion_selection`).
    Completion = 21,
    /// The act menu (`gui_act_menu`).
    ActMenu = 22,
    /// The picker (`gui_picker`, `gui_picker_preview`, `gui_picker_selection`).
    Picker = 23,
    /// Which-key (`gui_which_key_panel`, `gui_which_key`).
    WhichKey = 24,
    /// The command line and prompts (`gui_minibuffer`).
    Minibuffer = 25,
    /// Show output for one extension's install (`gui_install_output_drawer`). It came after the
    /// bit positions were fixed, so it takes the next free one and stacks last.
    InstallOutputDrawer = 26,
}

impl SurfaceKind {
    /// Every surface in stacking order.
    pub const ALL: [SurfaceKind; 27] = [
        Self::Editor,
        Self::Modeline,
        Self::EmptyState,
        Self::FileTree,
        Self::Sidebar,
        Self::DiagnosticsDrawer,
        Self::QuickfixDrawer,
        Self::OutputDrawer,
        Self::TasksDrawer,
        Self::AgentChat,
        Self::AgentQueue,
        Self::SubagentPeek,
        Self::AgentHelp,
        Self::TaskReview,
        Self::EditTimeline,
        Self::Extension,
        Self::Settings,
        Self::Notifications,
        Self::Hover,
        Self::SignatureHelp,
        Self::FloatPopup,
        Self::Completion,
        Self::ActMenu,
        Self::Picker,
        Self::WhichKey,
        Self::Minibuffer,
        Self::InstallOutputDrawer,
    ];

    /// Single-bit flag representing this surface in a `u32` open-surfaces bitmask.
    pub const fn bit(self) -> u32 {
        1u32 << (self as u8)
    }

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
            Command::GuiStructuredList(d) => {
                let kind = match d.surface_id {
                    minga_wire::generated::enums::StructuredListSurface::Diagnostics => {
                        K::DiagnosticsDrawer
                    }
                    minga_wire::generated::enums::StructuredListSurface::Quickfix => {
                        K::QuickfixDrawer
                    }
                    #[allow(unreachable_patterns)]
                    _ => return None,
                };
                (kind, Some(d.offer != 0))
            }
            Command::GuiPopoverCard(c) => match c.surface_id {
                minga_wire::generated::enums::PopoverCardSurface::Hover => {
                    (K::Hover, Some(c.offer != 0))
                }
                minga_wire::generated::enums::PopoverCardSurface::SignatureHelp => {
                    (K::SignatureHelp, Some(c.offer != 0))
                }
                minga_wire::generated::enums::PopoverCardSurface::FloatPopup => {
                    (K::FloatPopup, Some(c.offer != 0))
                }
                minga_wire::generated::enums::PopoverCardSurface::ExtensionPanel => {
                    (K::Extension, None)
                }
            },
            Command::GuiInstallOutputDrawer(d) => (K::InstallOutputDrawer, Some(d.offer != 0)),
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
            K::InstallOutputDrawer => "The install output drawer",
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
    }

    #[test]
    fn a_picker_with_no_sections_is_closed() {
        assert_eq!(
            SurfaceKind::of(&Command::GuiPicker(GuiPicker::default())),
            Some((SurfaceKind::Picker, Some(false)))
        );
    }

    #[test]
    fn every_surface_has_a_name_and_unique_bit() {
        let mut combined = 0u32;
        for (idx, kind) in SurfaceKind::ALL.iter().enumerate() {
            assert!(!kind.name().is_empty());
            assert_eq!(*kind as usize, idx);
            let bit = kind.bit();
            assert_eq!(combined & bit, 0);
            combined |= bit;
        }
        assert_eq!(combined.count_ones(), SurfaceKind::ALL.len() as u32);
    }
}
