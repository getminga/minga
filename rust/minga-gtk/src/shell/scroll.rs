//! Per-pane vertical scroll presentation state and BEAM reconciliation (`Scroll.tla`).
//!
//! Mirrors macOS's `PendingVerticalScroll` + `CommandDispatcher` edit-history rebasing
//! without requiring any GTK display server, so the whole state machine is unit-testable.

use std::collections::VecDeque;

use minga_model::pure::rows::StoreMode;
use minga_model::window::SourceLineShift;
use minga_wire::generated::messages::GuiWindowContentScrollPresentation;
use minga_wire::outbound::{ScrollBatch, ScrollDirection};

use super::source::ModelSource;

/// Scroll presentation flag bit 0: BEAM demands an immediate presentation reset.
const SCROLL_RESET_REQUIRED: u8 = 0x01;
/// Scroll presentation flag bit 1: wrapping is enabled on the pane.
const SCROLL_WRAPPED: u8 = 0x02;
const MAX_EDIT_HISTORY: usize = 64;

/// A pending unacknowledged vertical scroll target tracked in BEAM source coordinates.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PendingVerticalScroll {
    pub seq: u32,
    pub anchor_line: u32,
    pub anchor_offset: u16,
    pub buffer_sequence: u64,
    pub authoritative_scroll_seq: u64,
    pub fold_generation: u32,
    pub content_epoch: u32,
    pub last_committed_anchor_top: u32,
    /// Unacknowledged `(seq, delta_rows)` batches emitted in windowed fallback mode (`target == None`).
    pub windowed_fallback_batches: Vec<(u32, i32)>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct EditRecord {
    from_seq: u64,
    to_seq: u64,
    shifts: Vec<SourceLineShift>,
    shifts_known: bool,
}

/// Result of reconciling a pane against a newly committed frame.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ReconcileOutcome {
    pub reset_remainder: bool,
    pub scroll_ack: u32,
    pub horizontal_pan_ack: u32,
}

/// Vertical scroll tracker and edit-splice rebaser for a single editor pane.
#[derive(Clone, Debug, Default)]
pub struct VerticalScrollState {
    pending: Option<PendingVerticalScroll>,
    edit_history: VecDeque<EditRecord>,
}

impl VerticalScrollState {
    pub fn pending(&self) -> Option<&PendingVerticalScroll> {
        self.pending.as_ref()
    }

    pub fn clear(&mut self) {
        self.pending = None;
    }

    fn is_same_anchor_key(
        prev: &GuiWindowContentScrollPresentation,
        next: &GuiWindowContentScrollPresentation,
    ) -> bool {
        prev.content_epoch == next.content_epoch
            && prev.layout_generation == next.layout_generation
            && prev.anchor_top == next.anchor_top
            && prev.anchor_left == next.anchor_left
            && prev.anchor_visual_row_offset == next.anchor_visual_row_offset
    }

    /// True when the committed presentation demands discarding local scroll prediction.
    ///
    /// Matches `Scroll.tla` (`JumpWins`): non-authoritative `layout_generation` changes,
    /// `content_epoch` changes, and wrapped `row_splices` preserve local presentation.
    pub fn should_reset(
        previous: Option<&GuiWindowContentScrollPresentation>,
        next: Option<&GuiWindowContentScrollPresentation>,
    ) -> bool {
        let Some(next) = next else {
            return previous.is_some();
        };
        let Some(prev) = previous else {
            return false;
        };
        let prev_wrapped = (prev.flags & SCROLL_WRAPPED) != 0;
        let next_wrapped = (next.flags & SCROLL_WRAPPED) != 0;
        if prev_wrapped != next_wrapped {
            return true;
        }
        if (next.flags & SCROLL_RESET_REQUIRED) != 0 {
            return true;
        }
        if next.authoritative_scroll_seq > prev.authoritative_scroll_seq {
            return true;
        }
        if next.scroll_seq > prev.scroll_seq {
            return true;
        }
        if next.scroll_seq < prev.scroll_seq {
            return !Self::is_same_anchor_key(prev, next);
        }
        false
    }

    /// Records buffer transitions when `buffer_sequence` advances on a non-reset frame.
    pub fn record_transition(
        &mut self,
        prev_scroll: Option<&GuiWindowContentScrollPresentation>,
        next_scroll: Option<&GuiWindowContentScrollPresentation>,
        shifts: &[SourceLineShift],
        shifts_known: bool,
    ) {
        let (Some(prev), Some(next)) = (prev_scroll, next_scroll) else {
            return;
        };
        if next.buffer_sequence == prev.buffer_sequence {
            return;
        }
        if next.buffer_sequence < prev.buffer_sequence {
            self.edit_history.clear();
            return;
        }
        if self
            .edit_history
            .back()
            .is_some_and(|last| last.to_seq != prev.buffer_sequence)
        {
            self.edit_history.clear();
        }
        self.edit_history.push_back(EditRecord {
            from_seq: prev.buffer_sequence,
            to_seq: next.buffer_sequence,
            shifts: shifts.to_vec(),
            shifts_known,
        });
        while self.edit_history.len() > MAX_EDIT_HISTORY {
            self.edit_history.pop_front();
        }
    }

    fn rebase_line(&self, line: u32, from_seq: u64, to_seq: u64, max_fallback_line: u32) -> u32 {
        if from_seq == to_seq {
            return line;
        }
        let Some(start_idx) = self
            .edit_history
            .iter()
            .position(|record| record.from_seq == from_seq)
        else {
            return line.min(max_fallback_line);
        };
        if self
            .edit_history
            .back()
            .is_none_or(|last| last.to_seq != to_seq)
        {
            return line.min(max_fallback_line);
        }
        let mut current_line = line;
        let mut expected_from = from_seq;
        for record in self.edit_history.iter().skip(start_idx) {
            if record.from_seq != expected_from || !record.shifts_known {
                return line.min(max_fallback_line);
            }
            for shift in &record.shifts {
                current_line = shift.shifted_line(current_line, shift.new_last_text_line);
            }
            expected_from = record.to_seq;
        }
        if expected_from != to_seq {
            return line.min(max_fallback_line);
        }
        current_line
    }

    /// Builds an anchored (or unanchored windowed-overscan) `ScrollBatch` and updates `pending`.
    pub fn prepare_intent(
        &mut self,
        source: &ModelSource,
        seq: u32,
        delta_rows: i16,
    ) -> ScrollBatch {
        let window_id = source.window_id();
        let scroll = source.window().scroll_presentation();
        if self
            .pending
            .as_ref()
            .is_some_and(|pending| !Self::pending_matches(pending, source))
        {
            self.pending = None;
        }
        let committed_rank = source.committed_rank() as isize;
        let existing_lines = self.pending_line_offset(source);
        let shown_rank = committed_rank + existing_lines;
        let requested = isize::from(delta_rows);

        let target = if source.window().mode() != StoreMode::Windowed {
            let max_rank = source.resident_max_top().map_or(shown_rank.max(0), |m| {
                m.max(shown_rank.max(0) as usize) as isize
            });
            let next_rank = (shown_rank + requested).clamp(0, max_rank);
            source.scroll_target(next_rank)
        } else {
            source.scroll_target(shown_rank + requested)
        };

        let direction = if delta_rows > 0 {
            ScrollDirection::Down
        } else {
            ScrollDirection::Up
        };
        let batch = ScrollBatch {
            window_id,
            flags: u8::from(target.is_some()),
            delta_rows,
            direction,
            seq,
            anchor_line: target.map_or(0, |t| t.0),
            anchor_offset: target.map_or(0, |t| t.1),
            buffer_sequence: scroll.map_or(0, |s| s.buffer_sequence),
            authoritative_scroll_seq: scroll.map_or(0, |s| s.authoritative_scroll_seq),
            fold_generation: scroll.map_or(0, |s| s.fold_generation),
            content_epoch: scroll
                .map_or_else(|| source.window().content_epoch(), |s| s.content_epoch),
        };

        if let Some((line, offset)) = target {
            self.pending = Some(PendingVerticalScroll {
                seq,
                anchor_line: line,
                anchor_offset: offset,
                buffer_sequence: batch.buffer_sequence,
                authoritative_scroll_seq: batch.authoritative_scroll_seq,
                fold_generation: batch.fold_generation,
                content_epoch: batch.content_epoch,
                last_committed_anchor_top: scroll.map_or(0, |s| s.anchor_top),
                windowed_fallback_batches: Vec::new(),
            });
        } else {
            let anchor_top = scroll.map_or(0, |s| s.anchor_top);
            let mut batches = match &self.pending {
                Some(prev) if !prev.windowed_fallback_batches.is_empty() => {
                    prev.windowed_fallback_batches.clone()
                }
                Some(prev) if existing_lines != 0 => {
                    let clamped = i32::try_from(existing_lines).unwrap_or(if existing_lines < 0 {
                        i32::MIN
                    } else {
                        i32::MAX
                    });
                    vec![(prev.seq, clamped)]
                }
                _ => Vec::new(),
            };
            batches.push((seq, i32::from(delta_rows)));
            let total_fallback: i64 = batches.iter().map(|(_, delta)| i64::from(*delta)).sum();
            let line = i64::from(anchor_top) + total_fallback;
            self.pending = Some(PendingVerticalScroll {
                seq,
                anchor_line: u32::try_from(line.max(0)).unwrap_or(u32::MAX),
                anchor_offset: 0,
                buffer_sequence: batch.buffer_sequence,
                authoritative_scroll_seq: batch.authoritative_scroll_seq,
                fold_generation: batch.fold_generation,
                content_epoch: batch.content_epoch,
                last_committed_anchor_top: anchor_top,
                windowed_fallback_batches: batches,
            });
        }

        batch
    }

    fn pending_matches(pending: &PendingVerticalScroll, source: &ModelSource) -> bool {
        let Some(scroll) = source.window().scroll_presentation() else {
            return false;
        };
        if scroll.authoritative_scroll_seq != pending.authoritative_scroll_seq {
            return false;
        }
        if scroll.content_epoch != pending.content_epoch
            && (scroll.flags & SCROLL_RESET_REQUIRED) != 0
        {
            return false;
        }
        true
    }

    /// Reconciles pending target against a newly committed frame, returning acks and whether remainder should reset.
    pub fn reconcile(
        &mut self,
        source: &ModelSource,
        prev_scroll: Option<&GuiWindowContentScrollPresentation>,
    ) -> ReconcileOutcome {
        let next_scroll = source.window().scroll_presentation();
        let mut outcome = ReconcileOutcome {
            reset_remainder: false,
            scroll_ack: next_scroll.map_or(0, |s| s.scroll_ack),
            horizontal_pan_ack: next_scroll.map_or(0, |s| s.horizontal_pan_ack),
        };

        if Self::should_reset(prev_scroll, next_scroll) {
            self.pending = None;
            self.edit_history.clear();
            outcome.reset_remainder = true;
            return outcome;
        }

        self.record_transition(
            prev_scroll,
            next_scroll,
            source.window().source_line_shifts(),
            source.window().source_line_shifts_known(),
        );

        let Some(scroll) = next_scroll else {
            self.pending = None;
            outcome.reset_remainder = true;
            return outcome;
        };

        let Some(mut pending) = self.pending.take() else {
            return outcome;
        };

        if !Self::pending_matches(&pending, source) {
            outcome.reset_remainder = true;
            return outcome;
        }

        if scroll.scroll_ack >= pending.seq {
            return outcome;
        }

        if scroll.buffer_sequence != pending.buffer_sequence {
            let max_line = if source.window().mode() == StoreMode::Windowed {
                source.last_text_source_line()
            } else {
                source
                    .resident_max_top()
                    .and_then(|rank| source.scroll_target(rank as isize))
                    .map_or_else(|| source.last_text_source_line(), |(line, _)| line)
            };
            pending.anchor_line = self.rebase_line(
                pending.anchor_line,
                pending.buffer_sequence,
                scroll.buffer_sequence,
                max_line,
            );
            pending.buffer_sequence = scroll.buffer_sequence;
        }
        pending.last_committed_anchor_top = scroll.anchor_top;

        if source.window().mode() != StoreMode::Windowed {
            // A reflow can temporarily hide a continuation. Keep the requested offset until acknowledgement.
            if source
                .window()
                .resident_clamped_rank(pending.anchor_line, pending.anchor_offset)
                .is_none()
            {
                outcome.reset_remainder = true;
                return outcome;
            }
        } else if !pending.windowed_fallback_batches.is_empty() {
            pending
                .windowed_fallback_batches
                .retain(|(batch_seq, _)| *batch_seq > scroll.scroll_ack);
        }

        self.pending = Some(pending);
        outcome
    }

    /// Pending whole-row offset relative to `source.committed_rank()`.
    pub fn pending_line_offset(&self, source: &ModelSource) -> isize {
        let Some(pending) = &self.pending else {
            return 0;
        };
        if !Self::pending_matches(pending, source) {
            return 0;
        }
        let committed = source.committed_rank() as isize;
        if source.window().mode() != StoreMode::Windowed {
            let Some(rank) = source
                .window()
                .resident_clamped_rank(pending.anchor_line, pending.anchor_offset)
            else {
                return 0;
            };
            let max_top = source
                .resident_max_top()
                .map_or(rank, |m| m.max(committed.max(0) as usize));
            return (rank.min(max_top) as isize) - committed;
        }
        if !pending.windowed_fallback_batches.is_empty() {
            return pending
                .windowed_fallback_batches
                .iter()
                .map(|(_, delta)| *delta as isize)
                .sum();
        }
        if let Some(rank) = source.windowed_line_rank(pending.anchor_line, pending.anchor_offset) {
            return (rank as isize) - committed;
        }
        let Some(scroll) = source.window().scroll_presentation() else {
            return 0;
        };
        (pending.anchor_line as isize) - (scroll.anchor_top as isize)
    }

    /// Bounded local pixel offset relative to `source.committed_rank()`, and whether clamping hit an edge.
    pub fn local_offset_px(
        &self,
        source: &ModelSource,
        subline_remainder_rows: f64,
        pitch: f64,
    ) -> (f64, bool) {
        if pitch <= 0.0 || source.presented_row_count() == 0 {
            return (0.0, false);
        }
        let pending_lines = self.pending_line_offset(source);
        let raw_px = (pending_lines as f64 + subline_remainder_rows) * pitch;
        let committed = source.committed_rank() as isize;
        let min_px = -(committed as f64) * pitch;
        let max_px = if source.window().mode() != StoreMode::Windowed {
            let max_top = source
                .resident_max_top()
                .unwrap_or(committed.max(0) as usize);
            ((max_top as isize) - committed) as f64 * pitch
        } else {
            let after = source
                .presented_row_count()
                .saturating_sub(committed.max(0) as usize)
                .saturating_sub(1) as isize;
            (after as f64) * pitch
        };
        let clamped = raw_px.clamp(min_px.min(max_px), max_px.max(min_px));
        let hit_edge = (clamped - raw_px).abs() > 1e-6;
        (clamped, hit_edge)
    }
}

#[cfg(test)]
mod tests;
