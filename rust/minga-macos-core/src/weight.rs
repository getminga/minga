//! The resource ceilings an open transaction may grow to while the macOS framer retains it.
//!
//! The framer is the only place a frame accumulates across packets, so it is where the core refuses a transaction too large to hold: these structural ceilings (the ones Swift's retired staging used), plus the frame byte limit the frontend advertises and the BEAM checks before it sends a frame. A refusal here is the core's only resource refusal.

use minga_wire::Command;
use minga_wire::hand::window_rows::{RowEntry, RowRef, WindowSections};

/// The frame byte limit macOS advertises in its capabilities (`RESOURCE_MAX_FRAME_BYTES`). The BEAM refuses to send a frame whose encoded commands, from `begin_frame` through `commit_frame`, exceed it.
pub const MAX_FRAME_BYTES: u32 = 64 * 1024 * 1024;

/// The structural dimensions a transaction is charged for window rows and overlays.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct StructuralWeight {
    pub rows: usize,
    pub spans: usize,
    pub overlays: usize,
    pub splice_entries: usize,
    pub locator_entries: usize,
}

impl StructuralWeight {
    /// The production ceilings for these dimensions.
    pub const STAGING: StructuralWeight = StructuralWeight {
        rows: 1_048_576,
        spans: 4_194_304,
        overlays: 2_097_152,
        splice_entries: 131_072,
        locator_entries: 1_048_576,
    };

    /// What `command` charges these dimensions.
    pub fn of(command: &Command) -> StructuralWeight {
        let mut weight = StructuralWeight::default();
        match command {
            Command::GuiWindowContent(content) => {
                if let Some(list) = &content.rows {
                    weight.rows = list.rows.len();
                    weight.locator_entries = list.rows.len();
                    weight.spans = list.rows.iter().map(span_count).sum();
                }
                weight.overlays = section_overlays(&content.sections);
            }
            Command::GuiWindowViewportDelta(delta) => {
                if let Some(list) = &delta.rows {
                    weight.locator_entries = list.entries.len();
                    weight.add_entries(&list.entries);
                }
                weight.overlays = section_overlays(&delta.sections);
            }
            Command::GuiWindowRowsDelta(delta) => {
                if let Some(list) = &delta.rows {
                    weight.locator_entries = list.entries.len();
                    weight.add_entries(&list.entries);
                }
                if let Some(splices) = &delta.row_splices {
                    weight.splice_entries = splices.splices.len();
                    weight.locator_entries = splices
                        .splices
                        .iter()
                        .map(|splice| splice.entry_count as usize)
                        .fold(weight.locator_entries, usize::saturating_add);
                    weight.add_entries(&splices.entries);
                }
                weight.overlays = section_overlays(&delta.sections);
            }
            Command::GuiWindowOverlayDelta(delta) => {
                weight.overlays = delta.hover_source.as_ref().map_or(0, Vec::len);
            }
            _ => {}
        }
        weight
    }

    /// Adds `other` if every dimension stays at or below `limit`'s.
    pub fn checked_add(
        self,
        other: StructuralWeight,
        limit: StructuralWeight,
    ) -> Option<StructuralWeight> {
        let add = |a: usize, b: usize, max: usize| a.checked_add(b).filter(|sum| *sum <= max);
        Some(StructuralWeight {
            rows: add(self.rows, other.rows, limit.rows)?,
            spans: add(self.spans, other.spans, limit.spans)?,
            overlays: add(self.overlays, other.overlays, limit.overlays)?,
            splice_entries: add(
                self.splice_entries,
                other.splice_entries,
                limit.splice_entries,
            )?,
            locator_entries: add(
                self.locator_entries,
                other.locator_entries,
                limit.locator_entries,
            )?,
        })
    }

    /// A full row in a delta or splice is one row and its spans; a reference to a row the frontend holds is neither.
    fn add_entries(&mut self, entries: &[RowEntry]) {
        for entry in entries {
            if let RowEntry::Full(row) = entry {
                self.rows = self.rows.saturating_add(1);
                self.spans = self.spans.saturating_add(span_count(row));
            }
        }
    }
}

fn span_count(row: &RowRef) -> usize {
    row.span_count as usize
}

/// Search matches, diagnostics, document highlights, line annotations and accessibility selection ranges.
fn section_overlays(sections: &WindowSections) -> usize {
    [
        sections.search_matches.as_ref().map_or(0, Vec::len),
        sections.diagnostic_ranges.as_ref().map_or(0, Vec::len),
        sections.document_highlights.as_ref().map_or(0, Vec::len),
        sections.annotations.as_ref().map_or(0, Vec::len),
        sections
            .accessibility
            .as_ref()
            .map_or(0, |a| a.selection_ranges.len()),
    ]
    .into_iter()
    .fold(0, usize::saturating_add)
}

/// Everything an open transaction may grow to while the framer retains it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TransactionLimits {
    /// Commands retained, as `FrameResourcePolicy.default.staging.commands`.
    pub commands: usize,
    /// Owned text bytes retained, counted by `minga_model::limits::command_staged_bytes`.
    pub staged_bytes: usize,
    /// Encoded bytes from `begin_frame` through the latest command, against the advertised frame byte limit.
    pub wire_bytes: usize,
    pub structural: StructuralWeight,
}

impl TransactionLimits {
    pub const DEFAULT: TransactionLimits = TransactionLimits {
        commands: minga_model::limits::MAX_FRAME_COMMANDS,
        staged_bytes: minga_model::limits::MAX_STAGING_BYTES,
        wire_bytes: MAX_FRAME_BYTES as usize,
        structural: StructuralWeight::STAGING,
    };
}
