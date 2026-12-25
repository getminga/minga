//! The file tree (`gui_file_tree`, `gui_file_tree_selection`). Not drawn yet: it shows its fallback while `tree_state` is not hidden, and its keys still go to the BEAM.

use gtk4 as gtk;

use super::fallback::Placeholder;
use super::{IntentSink, Presented, Surface, SurfaceKind};

pub struct FileTree {
    placeholder: Placeholder,
}

impl FileTree {
    pub fn new(sink: IntentSink) -> FileTree {
        let _ = sink;
        FileTree {
            placeholder: Placeholder::new(SurfaceKind::FileTree),
        }
    }
}

impl Surface for FileTree {
    fn kind(&self) -> SurfaceKind {
        SurfaceKind::FileTree
    }

    fn widget(&self) -> gtk::Widget {
        self.placeholder.widget()
    }

    fn present(&self, model: Presented<'_>) {
        let sidebar_open =
            model.chrome.is_open(SurfaceKind::Sidebar) || model.chrome.sidebar_open();
        self.placeholder
            .set_open(model.chrome.is_open(SurfaceKind::FileTree) && !sidebar_open);
    }
}
