//! The agent surfaces: the conversation and its transcript, the queue, help, the subagent peek and task review.
//!
//! Placeholders only. The macOS redesign of these surfaces (#5430, #5432, #5433, #5434) settles what they become, so nothing here builds toward today's macOS look; each shows its fallback while the BEAM says it is open.

use gtk4 as gtk;

use super::fallback::Placeholder;
use super::{IntentSink, Presented, Surface, SurfaceKind};

/// The surfaces this module owns.
pub const KINDS: [SurfaceKind; 5] = [
    SurfaceKind::AgentChat,
    SurfaceKind::AgentQueue,
    SurfaceKind::AgentHelp,
    SurfaceKind::SubagentPeek,
    SurfaceKind::TaskReview,
];

pub struct AgentSurface {
    placeholder: Placeholder,
}

impl AgentSurface {
    /// One of [`KINDS`].
    pub fn new(kind: SurfaceKind, sink: IntentSink) -> AgentSurface {
        debug_assert!(KINDS.contains(&kind));
        let _ = sink;
        AgentSurface {
            placeholder: Placeholder::new(kind),
        }
    }
}

impl Surface for AgentSurface {
    fn kind(&self) -> SurfaceKind {
        self.placeholder.kind()
    }

    fn widget(&self) -> gtk::Widget {
        self.placeholder.widget()
    }

    fn present(&self, model: Presented<'_>) {
        self.placeholder.present(model);
    }
}
