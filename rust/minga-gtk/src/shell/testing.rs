//! What the shell's tests share: a model with one window committed through the real frame path.

use minga_model::{FrameEnd, Model, Status};
use minga_reference::build::theme;
use minga_reference::frame::Frame as ReferenceFrame;
use minga_reference::generate::full_window;
use minga_reference::state::Window as NeutralWindow;

use super::chrome::WindowChrome;
use super::source::ModelSource;

/// A model holding `window`, committed by a keyframe.
pub fn committed(window: &NeutralWindow) -> Model {
    let frame = ReferenceFrame::committed(1, 1, 0, vec![theme(1), full_window(window)]);
    let minga_reference::FrameEnd::Commit(commit) = frame.end() else {
        panic!("not committed: {:?}", frame.end());
    };
    let mut model = Model::new();
    let status = model.apply(&minga_model::Frame {
        begin: frame.begin(),
        commands: frame.commands(),
        end: FrameEnd::Commit(commit),
    });
    assert!(matches!(status, Some(Status::Applied(_))), "{status:?}");
    model
}

/// The source the shell builds for `window` once it is committed, with `presentation_id` as its last text presentation.
pub fn source(window: &NeutralWindow, presentation_id: Option<u64>) -> ModelSource {
    let model = committed(window);
    let chrome = WindowChrome {
        presentation_id,
        ..WindowChrome::default()
    };
    ModelSource::new(
        model.committed().window(window.window_id).unwrap(),
        Some(&chrome),
    )
}
