//! The harness: one small trait, and the functions that drive any implementation of it beside the reference and compare the two after every frame.

use std::fmt;

use crate::frame::{Frame, Status};
use crate::generate::Generator;
use crate::generate_conversation::ConversationGenerator;
use crate::reference::Reference;
use crate::state::{Chat, ChatExtensions, Committed, Conversation, HeldTranscript, Window};

/// What a model of the committed frontend state has to do to be checked.
pub trait FrameModel {
    /// A model as a new process has it: nothing committed, nothing retained.
    fn new() -> Self;

    /// Applies one frame whole or not at all. Returns the status the frontend must send for it, or `None` when it must send nothing.
    fn apply(&mut self, frame: &Frame) -> Option<Status>;

    /// The committed state, in the neutral form.
    fn committed(&self) -> Committed;
}

/// What a model has to add to be checked on the agent conversation as well: the chat chrome, the main transcript and the subagent peek (`README.md`, "The agent conversation").
///
/// It is a separate trait so that a model which does not hold the conversation yet still implements `FrameModel` and passes `frame_model_tests!` unchanged. A model opts in by implementing this and adding `conversation_model_tests!`. Its `apply` is the same `FrameModel::apply`: a frame changes the committed state and the conversation together or changes neither.
pub trait ConversationModel: FrameModel {
    /// The agent conversation the committed frame left, in the neutral form.
    fn conversation(&self) -> Conversation;
}

impl ConversationModel for Reference {
    fn conversation(&self) -> Conversation {
        Reference::conversation(self).clone()
    }
}

/// What a model adds to be checked on the Protocol 107 to 109 chat sections (`0x14` to `0x17`) as well.
///
/// Kept separate from `ConversationModel` so a model that does not store `0x14` to `0x17` yet still passes `conversation_model_tests!`. A model opts in by implementing this trait and adding `conversation_109_model_tests!`.
pub trait ConversationProto109Model: ConversationModel {
    /// The Protocol 107 to 109 chat sections the committed frame left, in the neutral form.
    fn chat_extensions(&self) -> ChatExtensions;
}

impl ConversationProto109Model for Reference {
    fn chat_extensions(&self) -> ChatExtensions {
        Reference::chat_extensions(self).clone()
    }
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
    check_frames_by::<M>(frames, new_model_difference::<M>, check_step::<M>)
}

/// `check_frames`, with the agent conversation compared after every frame as well (`check_conversation_step`).
pub fn check_conversation_frames<M: ConversationModel>(frames: &[Frame]) -> Result<(), Divergence> {
    check_frames_by::<M>(
        frames,
        new_conversation_model_difference::<M>,
        check_conversation_step::<M>,
    )
}

/// `check_conversation_frames`, with the Protocol 107 to 109 chat extensions compared after every frame as well (`check_conversation_109_step`).
pub fn check_conversation_109_frames<M: ConversationProto109Model>(
    frames: &[Frame],
) -> Result<(), Divergence> {
    check_frames_by::<M>(
        frames,
        new_conversation_109_model_difference::<M>,
        check_conversation_109_step::<M>,
    )
}

/// What is wrong with a model that has applied nothing, or `None`.
type NewCheck<M> = fn(&M, &Reference) -> Option<String>;
/// How one frame is applied to both models and compared.
type StepCheck<M> = fn(&mut M, &mut Reference, &Frame) -> Result<Option<Status>, String>;

fn new_model_difference<M: FrameModel>(model: &M, reference: &Reference) -> Option<String> {
    first_difference(reference.committed(), &model.committed())
}

fn new_conversation_model_difference<M: ConversationModel>(
    model: &M,
    reference: &Reference,
) -> Option<String> {
    new_model_difference(model, reference)
        .or_else(|| conversation_difference(reference.conversation(), &model.conversation()))
}

fn new_conversation_109_model_difference<M: ConversationProto109Model>(
    model: &M,
    reference: &Reference,
) -> Option<String> {
    new_conversation_model_difference(model, reference).or_else(|| {
        chat_extensions_difference(reference.chat_extensions(), &model.chat_extensions())
    })
}

fn check_frames_by<M: FrameModel>(
    frames: &[Frame],
    new_check: NewCheck<M>,
    step_check: StepCheck<M>,
) -> Result<(), Divergence> {
    let mut model = M::new();
    let mut reference = Reference::new();
    if let Some(what) = new_check(&model, &reference) {
        return Err(Divergence {
            step: 0,
            what: format!("a new model is not empty: {what}"),
            frames: Vec::new(),
            seed: None,
        });
    }
    for (step, frame) in frames.iter().enumerate() {
        if let Err(what) = step_check(&mut model, &mut reference, frame) {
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

/// `check_step`, and then the same for the agent conversation.
///
/// The model must hold the conversation the reference holds. And whatever the reference says, a frame that was not answered with `frame_applied` must leave the model's conversation exactly as it was: a rejected frame, a reference miss and a dropped frame change no transcript and no chat.
pub fn check_conversation_step<M: ConversationModel>(
    model: &mut M,
    reference: &mut Reference,
    frame: &Frame,
) -> Result<Option<Status>, String> {
    let before = model.conversation();
    let status = check_step(model, reference, frame)?;
    let after = model.conversation();
    let applied = status.as_ref().is_some_and(Status::is_applied);
    if !applied && let Some(what) = conversation_difference(&before, &after) {
        return Err(format!(
            "the frame was not applied ({status:?}) but the conversation changed: {what}"
        ));
    }
    if let Some(what) = conversation_difference(reference.conversation(), &after) {
        return Err(format!("the conversations differ: {what}"));
    }
    Ok(status)
}

/// `check_conversation_step`, and then the same for the Protocol 107 to 109 chat extensions.
pub fn check_conversation_109_step<M: ConversationProto109Model>(
    model: &mut M,
    reference: &mut Reference,
    frame: &Frame,
) -> Result<Option<Status>, String> {
    let before = model.chat_extensions();
    let status = check_conversation_step(model, reference, frame)?;
    let after = model.chat_extensions();
    let applied = status.as_ref().is_some_and(Status::is_applied);
    if !applied && let Some(what) = chat_extensions_difference(&before, &after) {
        return Err(format!(
            "the frame was not applied ({status:?}) but the chat extensions changed: {what}"
        ));
    }
    if let Some(what) = chat_extensions_difference(reference.chat_extensions(), &after) {
        return Err(format!("the chat extensions differ: {what}"));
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

/// The first part in which two conversations differ, described, or `None` when they are equal.
pub fn conversation_difference(expected: &Conversation, actual: &Conversation) -> Option<String> {
    if expected == actual {
        return None;
    }
    if let Some(what) = chat_difference(&expected.chat, &actual.chat) {
        return Some(format!("the chat: {what}"));
    }
    if let Some(what) = transcript_difference(&expected.transcript, &actual.transcript) {
        return Some(format!("the transcript: {what}"));
    }
    match (&expected.peek, &actual.peek) {
        (None, None) => {}
        (Some(expected), Some(actual)) => {
            if expected.token != actual.token {
                return Some(format!(
                    "the peek pane's token is {:?}, expected {:?}",
                    actual.token, expected.token
                ));
            }
            if let Some(what) = transcript_difference(&expected.transcript, &actual.transcript) {
                return Some(format!("the peek transcript: {what}"));
            }
        }
        (None, Some(actual)) => {
            return Some(format!(
                "a peek pane is open (token {:?}), expected none",
                actual.token
            ));
        }
        (Some(expected), None) => {
            return Some(format!(
                "no peek pane is open, expected one with token {:?}",
                expected.token
            ));
        }
    }
    Some("the conversations differ".to_string())
}

fn transcript_difference(expected: &HeldTranscript, actual: &HeldTranscript) -> Option<String> {
    if expected == actual {
        return None;
    }
    if expected.seeded != actual.seeded {
        return Some(format!(
            "seeded is {}, expected {}",
            actual.seeded, expected.seeded
        ));
    }
    if expected.epoch != actual.epoch {
        return Some(format!(
            "epoch is {}, expected {}",
            actual.epoch, expected.epoch
        ));
    }
    if expected.truncated != actual.truncated {
        return Some(format!(
            "truncated is {}, expected {}",
            actual.truncated, expected.truncated
        ));
    }
    let expected_ids: Vec<u32> = expected.messages.iter().map(|m| m.id).collect();
    let actual_ids: Vec<u32> = actual.messages.iter().map(|m| m.id).collect();
    if expected_ids != actual_ids {
        return Some(format!(
            "the message ids are {actual_ids:?}, expected {expected_ids:?}"
        ));
    }
    for (index, (expected, actual)) in expected.messages.iter().zip(&actual.messages).enumerate() {
        if expected != actual {
            return Some(format!(
                "message {index} (id {}) is {:?}, expected {:?}",
                expected.id, actual.body, expected.body
            ));
        }
    }
    Some("the transcripts differ".to_string())
}

fn chat_difference(expected: &Chat, actual: &Chat) -> Option<String> {
    if expected == actual {
        return None;
    }
    macro_rules! field {
        ($name:ident) => {
            if expected.$name != actual.$name {
                return Some(format!(
                    "{} is {:?}, expected {:?}",
                    stringify!($name),
                    actual.$name,
                    expected.$name
                ));
            }
        };
    }
    field!(visible);
    field!(status);
    field!(model);
    field!(thinking_level);
    field!(prompt);
    field!(input_focused);
    field!(completion);
    field!(draft_attachments);
    field!(question);
    field!(stop_target);
    field!(prompt_presentation);
    field!(queue_target);
    field!(lifecycle);
    field!(composer_hints);
    field!(continue_target);
    field!(title);
    field!(context_usage);
    Some("the chats differ".to_string())
}

/// The first field in which two Protocol 107 to 109 chat extension states differ, or `None` when they are equal.
pub fn chat_extensions_difference(
    expected: &ChatExtensions,
    actual: &ChatExtensions,
) -> Option<String> {
    if expected == actual {
        return None;
    }
    if expected.pending_model_change != actual.pending_model_change {
        return Some(format!(
            "pending_model_change is {:?}, expected {:?}",
            actual.pending_model_change, expected.pending_model_change
        ));
    }
    if expected.thinking_options != actual.thinking_options {
        return Some(format!(
            "thinking_options is {:?}, expected {:?}",
            actual.thinking_options, expected.thinking_options
        ));
    }
    if expected.pane_label != actual.pane_label {
        return Some(format!(
            "pane_label is {:?}, expected {:?}",
            actual.pane_label, expected.pane_label
        ));
    }
    if expected.model_pill != actual.model_pill {
        return Some(format!(
            "model_pill is {:?}, expected {:?}",
            actual.model_pill, expected.model_pill
        ));
    }
    Some("the chat extensions differ".to_string())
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
    shrunk_failure(seed, check_frames::<M>(&frames), check_frames::<M>)
}

/// Generates one sequence of frames that carry agent conversation commands from `seed` (`crate::generate_conversation`). The windows, themes and envelopes are the ones `generated_frames` makes for the same seed.
pub fn generated_conversation_frames(seed: u64, count: usize) -> Vec<Frame> {
    let mut generator = ConversationGenerator::new(seed);
    let mut reference = Reference::new();
    let mut frames = Vec::new();
    for _ in 0..count {
        let frame = generator.next_frame(reference.committed(), reference.conversation());
        reference.apply(&frame);
        frames.push(frame);
    }
    frames
}

/// `check_seed` for the agent conversation: the sequence is `generated_conversation_frames`, and the conversation is compared after every frame as well.
///
/// A failure is shrunk further than `check_seed` shrinks one. The main transcript outlives keyframes, so a failure here can need a long run of frames that no frame can be taken out of. After whole frames, single commands are removed for as long as the rest still fails, and the two passes repeat until neither removes anything, so the report holds only the commands the failure needs.
pub fn check_conversation_seed<M: ConversationModel>(
    seed: u64,
    count: usize,
) -> Result<(), Divergence> {
    check_conversation_seed_with(seed, count, check_conversation_frames::<M>)
}

/// `check_conversation_seed`, with the Protocol 107 to 109 chat extensions compared after every frame as well.
pub fn check_conversation_109_seed<M: ConversationProto109Model>(
    seed: u64,
    count: usize,
) -> Result<(), Divergence> {
    check_conversation_seed_with(seed, count, check_conversation_109_frames::<M>)
}

fn check_conversation_seed_with(
    seed: u64,
    count: usize,
    check: fn(&[Frame]) -> Result<(), Divergence>,
) -> Result<(), Divergence> {
    let frames = generated_conversation_frames(seed, count);
    match check(&frames) {
        Ok(()) => Ok(()),
        Err(mut divergence) => {
            loop {
                let size = shrink_size(&divergence);
                divergence = shrink(divergence, check);
                divergence = shrink_commands(divergence, check);
                if shrink_size(&divergence) == size {
                    break;
                }
            }
            divergence.seed = Some(seed);
            Err(divergence)
        }
    }
}

fn shrink_size(divergence: &Divergence) -> usize {
    divergence
        .frames
        .iter()
        .map(|frame| 1 + frame.commands().len())
        .sum()
}

/// Removes single commands from the frames of a failing sequence while it keeps failing. It is as fair as removing frames: the reference is run on the same commands.
fn shrink_commands(
    mut divergence: Divergence,
    check: fn(&[Frame]) -> Result<(), Divergence>,
) -> Divergence {
    let mut frame_index = 0;
    while frame_index < divergence.frames.len() {
        let mut command_index = 0;
        while frame_index < divergence.frames.len()
            && command_index < divergence.frames[frame_index].commands().len()
        {
            let frame = &divergence.frames[frame_index];
            let mut commands = frame.commands().to_vec();
            commands.remove(command_index);
            let Some(lighter) = Frame::new(frame.begin().clone(), commands, frame.end().clone())
            else {
                command_index += 1;
                continue;
            };
            let mut fewer = divergence.frames.clone();
            fewer[frame_index] = lighter;
            match check(&fewer) {
                Err(smaller) => divergence = smaller,
                Ok(()) => command_index += 1,
            }
        }
        frame_index += 1;
    }
    divergence
}

fn shrunk_failure(
    seed: u64,
    result: Result<(), Divergence>,
    check: fn(&[Frame]) -> Result<(), Divergence>,
) -> Result<(), Divergence> {
    match result {
        Ok(()) => Ok(()),
        Err(divergence) => {
            let mut shrunk = shrink(divergence, check);
            shrunk.seed = Some(seed);
            Err(shrunk)
        }
    }
}

/// Removes frames from a failing sequence while it keeps failing. Any sequence of frames is a fair test, because the reference is run on the same frames, so a shorter failing sequence is as much a failure as the one it came from.
fn shrink(mut divergence: Divergence, check: fn(&[Frame]) -> Result<(), Divergence>) -> Divergence {
    let mut index = 0;
    while index < divergence.frames.len() {
        let mut fewer = divergence.frames.clone();
        fewer.remove(index);
        match check(&fewer) {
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

/// `check_generated` for the agent conversation.
pub fn check_generated_conversation<M: ConversationModel>(
    seeds: u64,
    frames: usize,
) -> Result<(), Divergence> {
    for seed in 0..seeds {
        check_conversation_seed::<M>(seed, frames)?;
    }
    Ok(())
}

/// The property test a state crate runs once it holds the agent conversation: `DEFAULT_SEEDS` generated sequences that carry conversation commands, and a panic that prints the shrunk frames when the model diverges.
pub fn assert_conversation_matches_reference<M: ConversationModel>() {
    if let Err(divergence) = check_generated_conversation::<M>(DEFAULT_SEEDS, DEFAULT_FRAMES) {
        panic!("{divergence}");
    }
}

/// `check_generated_conversation`, with the Protocol 107 to 109 chat extensions compared after every frame as well.
pub fn check_generated_conversation_109<M: ConversationProto109Model>(
    seeds: u64,
    frames: usize,
) -> Result<(), Divergence> {
    for seed in 0..seeds {
        check_conversation_109_seed::<M>(seed, frames)?;
    }
    Ok(())
}

/// The property test a state crate runs once it holds Protocol 107 to 109 chat extensions (`0x14` to `0x17`): `DEFAULT_SEEDS` generated sequences compared against `Reference::chat_extensions`.
pub fn assert_conversation_109_matches_reference<M: ConversationProto109Model>() {
    if let Err(divergence) = check_generated_conversation_109::<M>(DEFAULT_SEEDS, DEFAULT_FRAMES) {
        panic!("{divergence}");
    }
}
