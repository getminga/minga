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
pub mod home;
pub mod minibuffer;
pub mod modeline;
pub mod new_project_modal;
pub mod notification_layout;
pub mod notifications;
pub mod onboarding;
pub mod pane_header;
pub mod panels;
pub mod picker;
pub mod popover_card;
pub mod popups;
pub mod task_review;
pub mod tasks_drawer;
pub mod which_key;

use gtk4 as gtk;
use minga_model::Committed;
use minga_wire::generated::enums::StructuredListSurface;

pub use fallback::Fallback;
pub use minga_frontend_core::surface::SurfaceKind;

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

    /// The surface's root widget. The shell places it once, where [`SurfacePlacement::placement`] says, and never reparents it.
    fn widget(&self) -> gtk::Widget;

    /// Shows the published model. Called on the main loop after every published frame and theme change, never while another frame is being applied.
    fn present(&self, model: Presented<'_>);
}

/// Which surface currently owns the shared leading sidebar slot beside the editor.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LeadingSidebarSlot {
    FileTree,
    ExtensionSidebar(u64),
    Observatory,
    LegacyGitStatus,
}

/// Resolves the single visible leading sidebar using the shared priority order:
/// focused extension sidebar, focused Observatory, focused FileTree, focused legacy Git Status,
/// then first visible extension sidebar, Observatory, legacy Git Status, or FileTree.
pub fn active_leading_sidebar(chrome: &Chrome) -> Option<LeadingSidebarSlot> {
    if let Some(ext) = chrome
        .structured_lists_for(StructuredListSurface::ExtensionSidebar)
        .find(|list| list.visible() && list.drawer.focused != 0)
    {
        return Some(LeadingSidebarSlot::ExtensionSidebar(ext.drawer.instance_id));
    }
    if chrome
        .structured_list(StructuredListSurface::Observatory)
        .is_some_and(|list| list.visible() && list.drawer.focused != 0)
    {
        return Some(LeadingSidebarSlot::Observatory);
    }
    let file_tree_open = chrome.is_open(SurfaceKind::FileTree);
    let file_tree_focused = file_tree_open
        && (chrome.file_tree().is_some_and(|tree| tree.focused)
            || chrome.focus().is_some_and(|f| f.surface == 1));
    if file_tree_focused {
        return Some(LeadingSidebarSlot::FileTree);
    }
    let legacy_git_open = chrome.git_status().is_some_and(|status| status.visible());
    if legacy_git_open && chrome.focus().is_some_and(|f| f.surface == 3) {
        return Some(LeadingSidebarSlot::LegacyGitStatus);
    }
    if let Some(ext) = chrome
        .structured_lists_for(StructuredListSurface::ExtensionSidebar)
        .find(|list| list.visible())
    {
        return Some(LeadingSidebarSlot::ExtensionSidebar(ext.drawer.instance_id));
    }
    if chrome
        .structured_list(StructuredListSurface::Observatory)
        .is_some_and(|list| list.visible())
    {
        return Some(LeadingSidebarSlot::Observatory);
    }
    if legacy_git_open {
        return Some(LeadingSidebarSlot::LegacyGitStatus);
    }
    if file_tree_open {
        return Some(LeadingSidebarSlot::FileTree);
    }
    None
}

/// Where the shell puts a surface's widget.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Placement {
    /// The editor panes, filling the area between the window's top and the modeline.
    Editor,
    /// A leading sidebar placed beside the editor panes.
    Sidebar,
    /// A bottom drawer split between the editor panes and the modeline.
    Drawer,
    /// A compact horizontal strip placed above bottom drawers.
    Strip,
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

/// GTK layout placement for a platform-neutral [`SurfaceKind`].
pub trait SurfacePlacement {
    fn placement(self) -> Placement;
}

impl SurfacePlacement for SurfaceKind {
    /// Where the surface's widget goes.
    fn placement(self) -> Placement {
        use SurfaceKind as K;
        use gtk::Align as A;
        let over = |halign, valign| Placement::Over { halign, valign };
        match self {
            K::Editor => Placement::Editor,
            K::Modeline => Placement::Bottom,
            K::EmptyState => over(A::Fill, A::Fill),
            K::Settings => over(A::Center, A::Center),
            K::EditTimeline => Placement::Strip,
            K::Picker | K::WhichKey => over(A::Fill, A::Fill),
            K::FileTree => Placement::Sidebar,
            K::Sidebar => Placement::Sidebar,
            K::AgentChat | K::TaskReview | K::AgentHelp | K::SubagentPeek => over(A::Fill, A::Fill),
            K::AgentQueue => over(A::End, A::Fill),
            // `ExtensionPanelCardsView` mounts its bottom, right, floating, and fallback boxes separately via `mount_on_overlay`.
            K::Extension => over(A::End, A::Fill),
            K::Minibuffer => over(A::Fill, A::End),
            K::DiagnosticsDrawer
            | K::QuickfixDrawer
            | K::TasksDrawer
            | K::OutputDrawer
            | K::InstallOutputDrawer => Placement::Drawer,
            // Notifications supply a clamped rectangle to the overlay itself.
            K::Notifications => over(A::Fill, A::Fill),
            K::Hover | K::SignatureHelp | K::FloatPopup | K::Completion => {
                over(A::Center, A::Start)
            }
            K::ActMenu => Placement::Window,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn which_key_fills_the_overlay() {
        assert_eq!(
            SurfaceKind::WhichKey.placement(),
            Placement::Over {
                halign: gtk::Align::Fill,
                valign: gtk::Align::Fill,
            }
        );
    }

    #[test]
    fn bottom_drawers_end_the_pane_the_notification_stack_sits_in() {
        // The stack is an overlay on the editor pane, which a split drawer ends, so an error card stands above an open
        // install output drawer and never covers its footer.
        for kind in [
            SurfaceKind::DiagnosticsDrawer,
            SurfaceKind::QuickfixDrawer,
            SurfaceKind::InstallOutputDrawer,
            SurfaceKind::OutputDrawer,
            SurfaceKind::TasksDrawer,
        ] {
            assert_eq!(kind.placement(), Placement::Drawer, "{}", kind.name());
        }
    }

    #[test]
    fn sidebar_reserves_leading_layout_space() {
        assert_eq!(SurfaceKind::Sidebar.placement(), Placement::Sidebar);
        assert_eq!(SurfaceKind::EditTimeline.placement(), Placement::Strip);
    }

    #[test]
    fn every_surface_has_a_place() {
        for kind in SurfaceKind::ALL {
            assert!(!kind.name().is_empty());
            let _ = kind.placement();
        }
    }
}
