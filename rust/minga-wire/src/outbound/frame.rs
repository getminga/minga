//! Frame, quit and presentation status messages: the frontend's answers to what the BEAM sent.

use super::push_flag;
use crate::codec::{TooLarge, write_u16, write_u32, write_u64};

/// `request_keyframe` (0x08): asks for the next frame as a full keyframe, after any invalidation.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RequestKeyframe {
    /// The last `frame_seq` committed cleanly, 0 when there is none.
    pub last_good_frame_seq: u32,
    /// The generation that failed.
    pub failed_generation: u32,
}

impl RequestKeyframe {
    pub(crate) fn encode(&self, out: &mut Vec<u8>) -> Result<(), TooLarge> {
        write_u32(out, self.last_good_frame_seq);
        write_u32(out, self.failed_generation);
        Ok(())
    }
}

/// `frame_applied` (0x0A): the frame's model is published.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FrameApplied {
    pub generation: u32,
    pub frame_seq: u32,
}

impl FrameApplied {
    pub(crate) fn encode(&self, out: &mut Vec<u8>) -> Result<(), TooLarge> {
        write_u32(out, self.generation);
        write_u32(out, self.frame_seq);
        Ok(())
    }
}

/// `frame_rejected` (0x0B). `reason` and `disposition` stay raw bytes, because the BEAM reads a value outside its vocabulary as "unknown".
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FrameRejected {
    pub generation: u32,
    pub frame_seq: u32,
    pub last_applied_frame_seq: u32,
    pub reason: u8,
    pub disposition: u8,
}

impl FrameRejected {
    pub(crate) fn encode(&self, out: &mut Vec<u8>) -> Result<(), TooLarge> {
        write_u32(out, self.generation);
        write_u32(out, self.frame_seq);
        write_u32(out, self.last_applied_frame_seq);
        out.push(self.reason);
        out.push(self.disposition);
        Ok(())
    }
}

/// `window_ref_miss` (0x0C): a window reference named a window the frontend does not hold.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct WindowRefMiss {
    pub generation: u32,
    pub frame_seq: u32,
    pub last_applied_frame_seq: u32,
    pub window_id: u16,
}

impl WindowRefMiss {
    pub(crate) fn encode(&self, out: &mut Vec<u8>) -> Result<(), TooLarge> {
        write_u32(out, self.generation);
        write_u32(out, self.frame_seq);
        write_u32(out, self.last_applied_frame_seq);
        write_u16(out, self.window_id);
        Ok(())
    }
}

/// `application_quit_request` (0x0D): the user asked to quit.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ApplicationQuitRequest {
    pub request_id: u32,
}

impl ApplicationQuitRequest {
    pub(crate) fn encode(&self, out: &mut Vec<u8>) -> Result<(), TooLarge> {
        write_u32(out, self.request_id);
        Ok(())
    }
}

/// What the user chose when asked about quitting.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum QuitDecision {
    Save,
    Discard,
    Cancel,
}

/// `application_quit_decision` (0x0E).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ApplicationQuitDecision {
    pub request_id: u32,
    pub decision: QuitDecision,
}

impl ApplicationQuitDecision {
    pub(crate) fn encode(&self, out: &mut Vec<u8>) -> Result<(), TooLarge> {
        write_u32(out, self.request_id);
        match self.decision {
            QuitDecision::Save => out.push(0),
            QuitDecision::Discard => out.push(1),
            QuitDecision::Cancel => out.push(2),
        }
        Ok(())
    }
}

/// The evidence boundary a native result was observed at.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EvidenceBoundary {
    None,
    MetalDrawableCompleted,
}

impl EvidenceBoundary {
    fn byte(self) -> u8 {
        match self {
            EvidenceBoundary::None => 0,
            EvidenceBoundary::MetalDrawableCompleted => 1,
        }
    }
}

/// How a native operation ended.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NativeOutcome {
    Ready,
    PresentationFailed,
    Hidden,
    Unavailable,
    Superseded,
}

impl NativeOutcome {
    fn byte(self) -> u8 {
        match self {
            NativeOutcome::Ready => 0,
            NativeOutcome::PresentationFailed => 1,
            NativeOutcome::Hidden => 2,
            NativeOutcome::Unavailable => 3,
            NativeOutcome::Superseded => 4,
        }
    }
}

/// `operation_native_result` (0x0F): the native readiness result for one local operation, with the target it tried and the last target that was visible.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct OperationNativeResult {
    pub operation_id: u64,
    pub target_token: u64,
    pub generation: u32,
    pub frame_seq: u32,
    pub window_id: u16,
    pub outcome: NativeOutcome,
    pub focus_ready: bool,
    pub boundary: EvidenceBoundary,
    pub application_revision: u32,
    pub last_token: u64,
    pub last_generation: u32,
    pub last_frame_seq: u32,
    pub last_window_id: u16,
    pub last_focus_ready: bool,
    pub last_application_revision: u32,
}

impl OperationNativeResult {
    pub(crate) fn encode(&self, out: &mut Vec<u8>) -> Result<(), TooLarge> {
        write_u64(out, self.operation_id);
        write_u64(out, self.target_token);
        write_u32(out, self.generation);
        write_u32(out, self.frame_seq);
        write_u16(out, self.window_id);
        out.push(self.outcome.byte());
        push_flag(out, self.focus_ready);
        out.push(self.boundary.byte());
        write_u32(out, self.application_revision);
        write_u64(out, self.last_token);
        write_u32(out, self.last_generation);
        write_u32(out, self.last_frame_seq);
        write_u16(out, self.last_window_id);
        push_flag(out, self.last_focus_ready);
        write_u32(out, self.last_application_revision);
        Ok(())
    }
}

/// `native_presentation_observation` (0x1D): what the frontend observed for a presented target.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NativePresentationObservation {
    pub target_token: u64,
    pub application_revision: u32,
    pub generation: u32,
    pub frame_seq: u32,
    pub window_id: u16,
    pub focus_ready: bool,
}

impl NativePresentationObservation {
    pub(crate) fn encode(&self, out: &mut Vec<u8>) -> Result<(), TooLarge> {
        write_u64(out, self.target_token);
        write_u32(out, self.application_revision);
        write_u32(out, self.generation);
        write_u32(out, self.frame_seq);
        write_u16(out, self.window_id);
        push_flag(out, self.focus_ready);
        Ok(())
    }
}
