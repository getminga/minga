//! The harness: one small trait, and the functions that drive any implementation of it beside the reference and compare the two after every frame.

use std::fmt;

use crate::frame::{Frame, Status};
use crate::generate::Generator;
use crate::reference::Reference;
use crate::state::{Committed, Window};

/// What a model of the committed frontend state has to do to be checked.
pub trait FrameModel {
    /// A model as a new process has it: nothing committed, nothing retained.
    fn new() -> Self;

    /// Applies one frame whole or not at all. Returns the status the frontend must send for it, or `None` when it must send nothing.
    fn apply(&mut self, frame: &Frame) -> Option<Status>;

    /// The committed state, in the neutral form.
    fn committed(&self) -> Committed;
}

impl FrameModel for Reference {
    fn new() -> Reference {
        Reference::new()
    }

    fn apply(&mut self, frame: &Frame) -> Option<Status> {
        Reference::apply(self, frame)
    }

    fn committed(&self) -> Committed {
        Reference::committed(self).clone()
    }
}

/// The first frame at which a model disagreed with the reference, or broke a rule that needs no reference to state.
#[derive(Clone, Debug)]
pub struct Divergence {
    /// The index of the frame in `frames`.
    pub step: usize,
    /// What differed.
    pub what: String,
    /// The frames that lead to the difference, the failing one last.
    pub frames: Vec<Frame>,
    /// The generator seed, when the frames were generated.
    pub seed: Option<u64>,
}

impl fmt::Display for Divergence {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self.seed {
            Some(seed) => writeln!(f, "the model diverged from the reference (seed {seed})")?,
            None => writeln!(f, "the model diverged from the reference")?,
        }
        writeln!(f, "at frame {}: {}", self.step, self.what)?;
        writeln!(f, "frames, the failing one last:")?;
        for (index, frame) in self.frames.iter().enumerate() {
            writeln!(f, "  {index}: {}", frame.describe())?;
        }
        Ok(())
    }
}

/// Applies `frames` to a new model and a new reference, and compares them after every frame.
///
/// After each frame the model must have returned the status the reference returned and hold the committed state the reference holds. It must also keep the rules that need no reference (`check_step_rules`).
pub fn check_frames<M: FrameModel>(frames: &[Frame]) -> Result<(), Divergence> {
    let mut model = M::new();
    let mut reference = Reference::new();
    if let Some(what) = first_difference(reference.committed(), &model.committed()) {
        return Err(Divergence {
            step: 0,
            what: format!("a new model is not empty: {what}"),
            frames: Vec::new(),
            seed: None,
        });
    }
    for (step, frame) in frames.iter().enumerate() {
        if let Err(what) = check_step(&mut model, &mut reference, frame) {
            return Err(Divergence {
                step,
                what,
                frames: frames[..=step].to_vec(),
                seed: None,
            });
        }
    }
    Ok(())
}

/// Applies one frame to both models and compares them. Returns what differed.
pub fn check_step<M: FrameModel>(
    model: &mut M,
    reference: &mut Reference,
    frame: &Frame,
) -> Result<Option<Status>, String> {
    let before = model.committed();
    let expected_status = reference.apply(frame);
    let status = model.apply(frame);
    let after = model.committed();

    check_step_rules(frame, &before, &status, &after)?;
    if status != expected_status {
        return Err(format!(
            "the model answered {status:?}, the reference answers {expected_status:?}"
        ));
    }
    if let Some(what) = first_difference(reference.committed(), &after) {
        return Err(format!("the committed states differ: {what}"));
    }
    Ok(status)
}

/// The rules one step must keep whatever the reference says, checked from the model's own answers.
///
/// - A `frame_applied` names the frame's generation and `frame_seq`, and the committed state is then that frame.
/// - Any other answer, and no answer, leaves the committed state exactly as it was.
/// - A `frame_rejected` or a `window_ref_miss` names the frame's generation and `frame_seq` and the committed `frame_seq` as last applied.
pub fn check_step_rules(
    frame: &Frame,
    before: &Committed,
    status: &Option<Status>,
    after: &Committed,
) -> Result<(), String> {
    if let Some(status) = status
        && (status.generation() != frame.generation() || status.frame_seq() != frame.frame_seq())
    {
        return Err(format!(
            "the status {status:?} is not about the frame it answers (generation {}, frame_seq {})",
            frame.generation(),
            frame.frame_seq()
        ));
    }
    match status {
        Some(Status::Applied(_)) => {
            let published = after.identity.is_some_and(|identity| {
                identity.generation == frame.generation() && identity.frame_seq == frame.frame_seq()
            });
            if !published {
                return Err(format!(
                    "frame_applied was sent but the committed frame is {:?}",
                    after.identity
                ));
            }
        }
        other => {
            if let Some(what) = first_difference(before, after) {
                return Err(format!(
                    "the frame was not applied ({other:?}) but the committed state changed: {what}"
                ));
            }
            if let Some(status) = other
                && status.last_applied_frame_seq() != before.last_applied_frame_seq()
            {
                return Err(format!(
                    "the status {status:?} reports the wrong last applied frame_seq, which is {}",
                    before.last_applied_frame_seq()
                ));
            }
        }
    }
    Ok(())
}

/// The first field in which two committed states differ, described, or `None` when they are equal.
pub fn first_difference(expected: &Committed, actual: &Committed) -> Option<String> {
    if expected == actual {
        return None;
    }
    if expected.identity != actual.identity {
        return Some(format!(
            "identity is {:?}, expected {:?}",
            actual.identity, expected.identity
        ));
    }
    if expected.theme != actual.theme {
        if expected.theme.len() != actual.theme.len() {
            return Some(format!(
                "the theme has {} slots, expected {}",
                actual.theme.len(),
                expected.theme.len()
            ));
        }
        for (expected, actual) in expected.theme.iter().zip(&actual.theme) {
            if expected != actual {
                return Some(format!("theme colour is {actual:?}, expected {expected:?}"));
            }
        }
    }
    if expected.fonts != actual.fonts {
        return Some(format!(
            "fonts are {:?}, expected {:?}",
            actual.fonts, expected.fonts
        ));
    }
    let expected_ids: Vec<u16> = expected.windows.iter().map(|w| w.window_id).collect();
    let actual_ids: Vec<u16> = actual.windows.iter().map(|w| w.window_id).collect();
    if expected_ids != actual_ids {
        return Some(format!(
            "the retained windows are {actual_ids:?}, expected {expected_ids:?}"
        ));
    }
    for (expected, actual) in expected.windows.iter().zip(&actual.windows) {
        if let Some(what) = window_difference(expected, actual) {
            return Some(format!("window {}: {what}", expected.window_id));
        }
    }
    Some("the states differ".to_string())
}

fn window_difference(expected: &Window, actual: &Window) -> Option<String> {
    if expected == actual {
        return None;
    }
    if expected.content_epoch != actual.content_epoch {
        return Some(format!(
            "content_epoch is {}, expected {}",
            actual.content_epoch, expected.content_epoch
        ));
    }
    if expected.mode != actual.mode {
        return Some(format!(
            "store mode is {:?}, expected {:?}",
            actual.mode, expected.mode
        ));
    }
    if expected.rows.len() != actual.rows.len() {
        return Some(format!(
            "it has {} rows, expected {}",
            actual.rows.len(),
            expected.rows.len()
        ));
    }
    for (index, (expected, actual)) in expected.rows.iter().zip(&actual.rows).enumerate() {
        if expected != actual {
            return Some(format!("row {index} is {actual:?}, expected {expected:?}"));
        }
    }
    if expected.hidden_rows != actual.hidden_rows {
        return Some(format!(
            "hidden rows are {:?}, expected {:?}",
            actual.hidden_rows, expected.hidden_rows
        ));
    }
    if expected.cursor != actual.cursor {
        return Some(format!(
            "cursor is {:?}, expected {:?}",
            actual.cursor, expected.cursor
        ));
    }
    if expected.scroll_left != actual.scroll_left {
        return Some(format!(
            "scroll_left is {}, expected {}",
            actual.scroll_left, expected.scroll_left
        ));
    }
    if expected.selection != actual.selection {
        return Some(format!(
            "selection is {:?}, expected {:?}",
            actual.selection, expected.selection
        ));
    }
    if expected.search_matches != actual.search_matches {
        return Some("search matches differ".to_string());
    }
    if expected.diagnostic_ranges != actual.diagnostic_ranges {
        return Some("diagnostic ranges differ".to_string());
    }
    if expected.document_highlights != actual.document_highlights {
        return Some(format!(
            "document highlights are {:?}, expected {:?}",
            actual.document_highlights, expected.document_highlights
        ));
    }
    if expected.annotations != actual.annotations {
        return Some("annotations differ".to_string());
    }
    if expected.geometry != actual.geometry {
        return Some(format!(
            "pane geometry is {:?}, expected {:?}",
            actual.geometry, expected.geometry
        ));
    }
    if expected.cursorline != actual.cursorline {
        return Some(format!(
            "cursorline is {:?}, expected {:?}",
            actual.cursorline, expected.cursorline
        ));
    }
    if expected.scroll_presentation != actual.scroll_presentation {
        return Some(format!(
            "scroll presentation is {:?}, expected {:?}",
            actual.scroll_presentation, expected.scroll_presentation
        ));
    }
    if expected.semantics != actual.semantics {
        return Some(format!(
            "resident semantics are {:?}, expected {:?}",
            actual.semantics, expected.semantics
        ));
    }
    Some("the windows differ".to_string())
}

/// How many seeds `assert_matches_reference` runs.
pub const DEFAULT_SEEDS: u64 = 400;
/// How many frames each generated sequence holds.
pub const DEFAULT_FRAMES: usize = 60;

/// Generates one sequence of frames from `seed`. The generator reads the reference's committed state before each frame, so the sequence is what a BEAM facing a correct frontend could send, with the faults the generator adds.
pub fn generated_frames(seed: u64, count: usize) -> Vec<Frame> {
    let mut generator = Generator::new(seed);
    let mut reference = Reference::new();
    let mut frames = Vec::new();
    for _ in 0..count {
        let frame = generator.next_frame(reference.committed());
        reference.apply(&frame);
        frames.push(frame);
    }
    frames
}

/// Checks a model against the reference on the sequence `seed` generates. A failure is shrunk first: frames are removed one at a time for as long as the rest still fails, so the report holds only frames the failure needs.
pub fn check_seed<M: FrameModel>(seed: u64, count: usize) -> Result<(), Divergence> {
    let frames = generated_frames(seed, count);
    match check_frames::<M>(&frames) {
        Ok(()) => Ok(()),
        Err(divergence) => {
            let mut shrunk = shrink::<M>(divergence);
            shrunk.seed = Some(seed);
            Err(shrunk)
        }
    }
}

/// Removes frames from a failing sequence while it keeps failing. Any sequence of frames is a fair test, because the reference is run on the same frames, so a shorter failing sequence is as much a failure as the one it came from.
fn shrink<M: FrameModel>(mut divergence: Divergence) -> Divergence {
    let mut index = 0;
    while index < divergence.frames.len() {
        let mut fewer = divergence.frames.clone();
        fewer.remove(index);
        match check_frames::<M>(&fewer) {
            Err(smaller) => divergence = smaller,
            Ok(()) => index += 1,
        }
    }
    divergence
}

/// Checks a model against the reference on `seeds` generated sequences of `frames` frames each, and returns the first divergence.
pub fn check_generated<M: FrameModel>(seeds: u64, frames: usize) -> Result<(), Divergence> {
    for seed in 0..seeds {
        check_seed::<M>(seed, frames)?;
    }
    Ok(())
}

/// The property test the state crate runs: `DEFAULT_SEEDS` generated sequences, and a panic that prints the shrunk frames when the model diverges.
pub fn assert_matches_reference<M: FrameModel>() {
    if let Err(divergence) = check_generated::<M>(DEFAULT_SEEDS, DEFAULT_FRAMES) {
        panic!("{divergence}");
    }
}
