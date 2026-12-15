//! `gui_resident_semantics` (0xA9, framing `len32`).
//!
//! Semantics for a resident row store, in absolute u32 row ranks (docs/GUI_PROTOCOL.md, "Resident Semantics (0xA9)"): a fixed header, the cursorline and selection when their flags are set, the guide configuration, row-rank splices, guide range replacements, then the diagnostic and annotation layers. Each layer is a tagged union chosen by flags: retained, replaced whole (0x08 diagnostics, 0x10 annotations) or replaced by range (0x40 diagnostics, 0x20 annotations). The full and range flags of one layer are mutually exclusive, so both set is refused, as are an unsupported version or mode.
//!
//! This decoder checks the wire only. Whether splices are ordered, guide runs cover their ranges, or revisions and row ids match the retained store is the model's validation, which rejects the whole frame candidate.

use crate::codec::{Cursor, ErrorKind};

/// The only payload version the BEAM writes.
pub const VERSION: u8 = 1;

/// Flags bit 0: the cursor is eligible to show.
pub const CURSOR_ELIGIBLE: u8 = 0x01;
/// Flags bit 1: a cursorline follows the cursor.
pub const CURSORLINE_PRESENT: u8 = 0x02;
/// Flags bit 2: a selection follows the cursorline.
pub const SELECTION_PRESENT: u8 = 0x04;
/// Flags bit 3: diagnostics replace whole.
pub const DIAGNOSTICS_REPLACE: u8 = 0x08;
/// Flags bit 4: annotations replace whole.
pub const ANNOTATIONS_REPLACE: u8 = 0x10;
/// Flags bit 5: annotations replace by row range.
pub const ANNOTATIONS_REPLACE_RANGES: u8 = 0x20;
/// Flags bit 6: diagnostics replace by start-row range.
pub const DIAGNOSTICS_REPLACE_RANGES: u8 = 0x40;

/// One decoded `gui_resident_semantics` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GuiResidentSemantics {
    pub mode: ResidentMode,
    pub window_id: u16,
    pub content_epoch: u32,
    /// Zero for a keyframe.
    pub base_semantic_revision: u32,
    pub result_semantic_revision: u32,
    pub target_row_revision: u32,
    pub row_count: u32,
    pub first_row_id: u64,
    pub last_row_id: u64,
    /// Kept as sent; the optional parts below are present exactly when their bits are.
    pub flags: u8,
    pub cursor_row: u32,
    pub cursor_col: u16,
    pub cursorline: Option<ResidentCursorline>,
    pub selection: Option<ResidentSelection>,
    pub tab_width: u8,
    /// 0xFFFF for no active guide.
    pub active_guide_col: u16,
    pub guide_cols: Vec<u16>,
    pub row_splices: Vec<RowSplice>,
    pub guide_replacements: Vec<GuideReplacement>,
    pub diagnostics: DiagnosticLayer,
    pub annotations: AnnotationLayer,
}

/// `mode`: whether the command replaces every layer or changes a base revision.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum ResidentMode {
    /// 0.
    #[default]
    Keyframe,
    /// 1.
    Delta,
}

impl ResidentMode {
    /// The byte the wire carries.
    pub fn to_wire(self) -> u8 {
        match self {
            ResidentMode::Keyframe => 0,
            ResidentMode::Delta => 1,
        }
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ResidentCursorline {
    pub row: u32,
    /// 0xRRGGBB.
    pub bg: u32,
}

/// A selection's `type`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum SelectionType {
    /// 1.
    #[default]
    Character,
    /// 2.
    Line,
}

impl SelectionType {
    /// The type a wire byte names, or `None` outside the vocabulary.
    pub fn from_wire(byte: u8) -> Option<SelectionType> {
        match byte {
            1 => Some(SelectionType::Character),
            2 => Some(SelectionType::Line),
            _ => None,
        }
    }

    /// The byte the wire carries.
    pub fn to_wire(self) -> u8 {
        match self {
            SelectionType::Character => 1,
            SelectionType::Line => 2,
        }
    }
}

/// A diagnostic's `severity`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Severity {
    /// 0.
    #[default]
    Error,
    /// 1.
    Warning,
    /// 2.
    Info,
    /// 3.
    Hint,
}

impl Severity {
    /// The severity a wire byte names, or `None` outside the vocabulary.
    pub fn from_wire(byte: u8) -> Option<Severity> {
        match byte {
            0 => Some(Severity::Error),
            1 => Some(Severity::Warning),
            2 => Some(Severity::Info),
            3 => Some(Severity::Hint),
            _ => None,
        }
    }

    /// The byte the wire carries.
    pub fn to_wire(self) -> u8 {
        match self {
            Severity::Error => 0,
            Severity::Warning => 1,
            Severity::Info => 2,
            Severity::Hint => 3,
        }
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ResidentSelection {
    pub selection_type: SelectionType,
    pub start_row: u32,
    pub start_col: u16,
    pub end_row: u32,
    pub end_col: u16,
}

/// A splice in immutable-base row coordinates.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct RowSplice {
    pub start_row: u32,
    pub delete_count: u32,
    pub insert_count: u32,
}

/// The guide levels of the half-open rows `[start_row, end_row)`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GuideReplacement {
    pub start_row: u32,
    pub end_row: u32,
    pub runs: Vec<GuideRun>,
}

/// One indent level over the half-open rows `[start_row, end_row)`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct GuideRun {
    pub start_row: u32,
    pub end_row: u32,
    pub level: u16,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ResidentDiagnostic {
    pub start_row: u32,
    pub start_col: u16,
    pub end_row: u32,
    pub end_col: u16,
    pub severity: Severity,
}

/// The diagnostics that start in the half-open rows `[start_row, end_row)`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct DiagnosticReplacement {
    pub start_row: u32,
    pub end_row: u32,
    pub diagnostics: Vec<ResidentDiagnostic>,
}

/// What the command does to the retained diagnostics.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum DiagnosticLayer {
    /// Neither flag: keep them, shifted by the row splices.
    #[default]
    Retain,
    /// Flag 0x08.
    Replace(Vec<ResidentDiagnostic>),
    /// Flag 0x40.
    ReplaceRanges(Vec<DiagnosticReplacement>),
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ResidentAnnotation {
    pub row: u32,
    pub kind: u8,
    pub fg: u32,
    pub bg: u32,
    pub text: Vec<u8>,
}

/// The annotations on the half-open rows `[start_row, end_row)`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct AnnotationReplacement {
    pub start_row: u32,
    pub end_row: u32,
    pub annotations: Vec<ResidentAnnotation>,
}

/// What the command does to the retained annotations.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum AnnotationLayer {
    /// Neither flag: keep them, shifted by the row splices.
    #[default]
    Retain,
    /// Flag 0x10.
    Replace(Vec<ResidentAnnotation>),
    /// Flag 0x20.
    ReplaceRanges(Vec<AnnotationReplacement>),
}

/// Decodes the body of one `gui_resident_semantics` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiResidentSemantics, ErrorKind> {
    let version = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    if version != VERSION {
        cursor.pos -= 1;
        return Err(ErrorKind::UnknownEnumValue);
    }
    let mode = match read_mode(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let window_id = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let content_epoch = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let base_semantic_revision = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let result_semantic_revision = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let target_row_revision = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let row_count = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let first_row_id = match cursor.read_u64() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let last_row_id = match cursor.read_u64() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let flags = match read_flags(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let cursor_row = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let cursor_col = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let cursorline = match read_cursorline(cursor, flags) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let selection = match read_selection(cursor, flags) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let tab_width = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let active_guide_col = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let guide_cols = match decode_guide_cols(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let row_splices = match decode_row_splices(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let guide_replacements = match decode_guide_replacements(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let diagnostics = match read_diagnostic_layer(cursor, flags) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let annotations = match read_annotation_layer(cursor, flags) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(GuiResidentSemantics {
        mode,
        window_id,
        content_epoch,
        base_semantic_revision,
        result_semantic_revision,
        target_row_revision,
        row_count,
        first_row_id,
        last_row_id,
        flags,
        cursor_row,
        cursor_col,
        cursorline,
        selection,
        tab_width,
        active_guide_col,
        guide_cols,
        row_splices,
        guide_replacements,
        diagnostics,
        annotations,
    })
}

// Reads and validates `mode` in its own helper so the two valid variants do not duplicate the rest of `decode` in Aeneas.
fn read_mode(cursor: &mut Cursor<'_>) -> Result<ResidentMode, ErrorKind> {
    match cursor.read_u8() {
        Ok(0) => Ok(ResidentMode::Keyframe),
        Ok(1) => Ok(ResidentMode::Delta),
        Ok(_) => {
            cursor.pos -= 1;
            Err(ErrorKind::UnknownEnumValue)
        }
        Err(e) => Err(e),
    }
}

// Reads and validates `flags` in its own helper so mutually exclusive bit checks do not branch-duplicate `decode` in Aeneas.
fn read_flags(cursor: &mut Cursor<'_>) -> Result<u8, ErrorKind> {
    let flags = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    if (flags & DIAGNOSTICS_REPLACE != 0 && flags & DIAGNOSTICS_REPLACE_RANGES != 0)
        || (flags & ANNOTATIONS_REPLACE != 0 && flags & ANNOTATIONS_REPLACE_RANGES != 0)
    {
        cursor.pos -= 1;
        return Err(ErrorKind::UnknownEnumValue);
    }
    Ok(flags)
}

// The cursorline, when `flags` says the command carries one.
fn read_cursorline(
    cursor: &mut Cursor<'_>,
    flags: u8,
) -> Result<Option<ResidentCursorline>, ErrorKind> {
    if flags & CURSORLINE_PRESENT == 0 {
        return Ok(None);
    }
    match decode_cursorline(cursor) {
        Ok(v) => Ok(Some(v)),
        Err(e) => Err(e),
    }
}

// The selection, when `flags` says the command carries one.
fn read_selection(
    cursor: &mut Cursor<'_>,
    flags: u8,
) -> Result<Option<ResidentSelection>, ErrorKind> {
    if flags & SELECTION_PRESENT == 0 {
        return Ok(None);
    }
    match decode_selection(cursor) {
        Ok(v) => Ok(Some(v)),
        Err(e) => Err(e),
    }
}

// The diagnostics layer `flags` names. `decode` has already refused both replace flags at once.
fn read_diagnostic_layer(cursor: &mut Cursor<'_>, flags: u8) -> Result<DiagnosticLayer, ErrorKind> {
    if flags & DIAGNOSTICS_REPLACE != 0 {
        match decode_diagnostics(cursor) {
            Ok(v) => Ok(DiagnosticLayer::Replace(v)),
            Err(e) => Err(e),
        }
    } else if flags & DIAGNOSTICS_REPLACE_RANGES != 0 {
        match decode_diagnostic_replacements(cursor) {
            Ok(v) => Ok(DiagnosticLayer::ReplaceRanges(v)),
            Err(e) => Err(e),
        }
    } else {
        Ok(DiagnosticLayer::Retain)
    }
}

// The annotations layer `flags` names. `decode` has already refused both replace flags at once.
fn read_annotation_layer(cursor: &mut Cursor<'_>, flags: u8) -> Result<AnnotationLayer, ErrorKind> {
    if flags & ANNOTATIONS_REPLACE != 0 {
        match decode_annotations(cursor) {
            Ok(v) => Ok(AnnotationLayer::Replace(v)),
            Err(e) => Err(e),
        }
    } else if flags & ANNOTATIONS_REPLACE_RANGES != 0 {
        match decode_annotation_replacements(cursor) {
            Ok(v) => Ok(AnnotationLayer::ReplaceRanges(v)),
            Err(e) => Err(e),
        }
    } else {
        Ok(AnnotationLayer::Retain)
    }
}

fn decode_cursorline(cursor: &mut Cursor<'_>) -> Result<ResidentCursorline, ErrorKind> {
    let row = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let bg = match cursor.read_u24() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ResidentCursorline { row, bg })
}

fn decode_selection(cursor: &mut Cursor<'_>) -> Result<ResidentSelection, ErrorKind> {
    let selection_type = match cursor.read_u8() {
        Ok(v) => match SelectionType::from_wire(v) {
            Some(t) => t,
            None => {
                cursor.pos -= 1;
                return Err(ErrorKind::UnknownEnumValue);
            }
        },
        Err(e) => return Err(e),
    };
    let start_row = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let start_col = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let end_row = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let end_col = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ResidentSelection {
        selection_type,
        start_row,
        start_col,
        end_row,
        end_col,
    })
}

fn decode_guide_cols(cursor: &mut Cursor<'_>) -> Result<Vec<u16>, ErrorKind> {
    let count = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    if count > cursor.remaining() / 2 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut cols = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match cursor.read_u16() {
            Ok(v) => cols.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(cols)
}

fn decode_row_splices(cursor: &mut Cursor<'_>) -> Result<Vec<RowSplice>, ErrorKind> {
    let count = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    if count > cursor.remaining() / 12 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut splices = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match read_three_u32(cursor) {
            Ok((start_row, delete_count, insert_count)) => splices.push(RowSplice {
                start_row,
                delete_count,
                insert_count,
            }),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(splices)
}

// Every range header and splice is three u32s.
fn read_three_u32(cursor: &mut Cursor<'_>) -> Result<(u32, u32, u32), ErrorKind> {
    let a = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let b = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let c = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok((a, b, c))
}

fn decode_guide_replacements(cursor: &mut Cursor<'_>) -> Result<Vec<GuideReplacement>, ErrorKind> {
    let count = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    if count > cursor.remaining() / 12 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut replacements = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match decode_guide_replacement(cursor) {
            Ok(v) => replacements.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(replacements)
}

fn decode_guide_replacement(cursor: &mut Cursor<'_>) -> Result<GuideReplacement, ErrorKind> {
    let (start_row, end_row, run_count) = match read_three_u32(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let run_count = run_count as usize;
    if run_count > cursor.remaining() / 10 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut runs = Vec::with_capacity(run_count);
    let mut index = 0;
    while index < run_count {
        match decode_guide_run(cursor) {
            Ok(v) => runs.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(GuideReplacement {
        start_row,
        end_row,
        runs,
    })
}

fn decode_guide_run(cursor: &mut Cursor<'_>) -> Result<GuideRun, ErrorKind> {
    let start_row = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let end_row = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let level = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(GuideRun {
        start_row,
        end_row,
        level,
    })
}

/// A diagnostic is `start_row(4) + start_col(2) + end_row(4) + end_col(2) + severity(1)`.
const DIAGNOSTIC_BYTES: usize = 13;

// `count:u32` then the diagnostics.
fn decode_diagnostics(cursor: &mut Cursor<'_>) -> Result<Vec<ResidentDiagnostic>, ErrorKind> {
    let count = match cursor.read_u32() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    decode_diagnostic_list(cursor, count)
}

fn decode_diagnostic_list(
    cursor: &mut Cursor<'_>,
    count: usize,
) -> Result<Vec<ResidentDiagnostic>, ErrorKind> {
    if count > cursor.remaining() / DIAGNOSTIC_BYTES {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut diagnostics = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match decode_diagnostic(cursor) {
            Ok(v) => diagnostics.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(diagnostics)
}

fn decode_diagnostic(cursor: &mut Cursor<'_>) -> Result<ResidentDiagnostic, ErrorKind> {
    let start_row = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let start_col = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let end_row = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let end_col = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let severity = match cursor.read_u8() {
        Ok(v) => match Severity::from_wire(v) {
            Some(severity) => severity,
            None => {
                cursor.pos -= 1;
                return Err(ErrorKind::UnknownEnumValue);
            }
        },
        Err(e) => return Err(e),
    };
    Ok(ResidentDiagnostic {
        start_row,
        start_col,
        end_row,
        end_col,
        severity,
    })
}

// `replace_count:u16`, then each `start_row:u32, end_row:u32, diagnostic_count:u32` and its diagnostics.
fn decode_diagnostic_replacements(
    cursor: &mut Cursor<'_>,
) -> Result<Vec<DiagnosticReplacement>, ErrorKind> {
    let count = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    if count > cursor.remaining() / 12 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut replacements = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match decode_diagnostic_replacement(cursor) {
            Ok(v) => replacements.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(replacements)
}

fn decode_diagnostic_replacement(
    cursor: &mut Cursor<'_>,
) -> Result<DiagnosticReplacement, ErrorKind> {
    let (start_row, end_row, count) = match read_three_u32(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match decode_diagnostic_list(cursor, count as usize) {
        Ok(diagnostics) => Ok(DiagnosticReplacement {
            start_row,
            end_row,
            diagnostics,
        }),
        Err(e) => Err(e),
    }
}

/// An annotation is at least `row(4) + kind(1) + fg(3) + bg(3) + text_len(2)`.
const MIN_ANNOTATION_BYTES: usize = 13;

// `count:u32` then the annotations.
fn decode_annotations(cursor: &mut Cursor<'_>) -> Result<Vec<ResidentAnnotation>, ErrorKind> {
    let count = match cursor.read_u32() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    decode_annotation_list(cursor, count)
}

fn decode_annotation_list(
    cursor: &mut Cursor<'_>,
    count: usize,
) -> Result<Vec<ResidentAnnotation>, ErrorKind> {
    if count > cursor.remaining() / MIN_ANNOTATION_BYTES {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut annotations = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match decode_annotation(cursor) {
            Ok(v) => annotations.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(annotations)
}

fn decode_annotation(cursor: &mut Cursor<'_>) -> Result<ResidentAnnotation, ErrorKind> {
    let row = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let kind = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let fg = match cursor.read_u24() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let bg = match cursor.read_u24() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let text = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ResidentAnnotation {
        row,
        kind,
        fg,
        bg,
        text,
    })
}

// `replace_count:u16`, then each `start_row:u32, end_row:u32, annotation_count:u32` and its annotations.
fn decode_annotation_replacements(
    cursor: &mut Cursor<'_>,
) -> Result<Vec<AnnotationReplacement>, ErrorKind> {
    let count = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    if count > cursor.remaining() / 12 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut replacements = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match decode_annotation_replacement(cursor) {
            Ok(v) => replacements.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(replacements)
}

fn decode_annotation_replacement(
    cursor: &mut Cursor<'_>,
) -> Result<AnnotationReplacement, ErrorKind> {
    let (start_row, end_row, count) = match read_three_u32(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match decode_annotation_list(cursor, count as usize) {
        Ok(annotations) => Ok(AnnotationReplacement {
            start_row,
            end_row,
            annotations,
        }),
        Err(e) => Err(e),
    }
}

/// The decoded command as the golden fixtures key it: the cursorline, selection and each layer appear only when the flags carry them.
#[cfg(test)]
pub fn golden(value: &GuiResidentSemantics) -> crate::generated::golden::GoldenValue {
    use crate::generated::golden::GoldenValue;
    let int = |v: u64| GoldenValue::Int(v);
    let diagnostic = |d: &ResidentDiagnostic| {
        GoldenValue::Map(vec![
            ("StartRow", int(u64::from(d.start_row))),
            ("StartCol", int(u64::from(d.start_col))),
            ("EndRow", int(u64::from(d.end_row))),
            ("EndCol", int(u64::from(d.end_col))),
            ("Severity", int(u64::from(d.severity.to_wire()))),
        ])
    };
    let annotation = |a: &ResidentAnnotation| {
        GoldenValue::Map(vec![
            ("Row", int(u64::from(a.row))),
            ("Kind", int(u64::from(a.kind))),
            ("FG", int(u64::from(a.fg))),
            ("BG", int(u64::from(a.bg))),
            ("Text", GoldenValue::Bytes(a.text.clone())),
        ])
    };
    let mut fields = vec![
        ("Version", int(u64::from(VERSION))),
        ("Mode", int(u64::from(value.mode.to_wire()))),
        ("WindowID", int(u64::from(value.window_id))),
        ("ContentEpoch", int(u64::from(value.content_epoch))),
        (
            "BaseSemanticRevision",
            int(u64::from(value.base_semantic_revision)),
        ),
        (
            "ResultSemanticRevision",
            int(u64::from(value.result_semantic_revision)),
        ),
        (
            "TargetRowRevision",
            int(u64::from(value.target_row_revision)),
        ),
        ("RowCount", int(u64::from(value.row_count))),
        ("FirstRowID", int(value.first_row_id)),
        ("LastRowID", int(value.last_row_id)),
        ("Flags", int(u64::from(value.flags))),
        ("CursorRow", int(u64::from(value.cursor_row))),
        ("CursorCol", int(u64::from(value.cursor_col))),
    ];
    if let Some(line) = &value.cursorline {
        fields.push(("CursorlineRow", int(u64::from(line.row))));
        fields.push(("CursorlineBG", int(u64::from(line.bg))));
    }
    if let Some(sel) = &value.selection {
        fields.push((
            "SelectionType",
            int(u64::from(sel.selection_type.to_wire())),
        ));
        fields.push(("SelectionStartRow", int(u64::from(sel.start_row))));
        fields.push(("SelectionStartCol", int(u64::from(sel.start_col))));
        fields.push(("SelectionEndRow", int(u64::from(sel.end_row))));
        fields.push(("SelectionEndCol", int(u64::from(sel.end_col))));
    }
    fields.push(("TabWidth", int(u64::from(value.tab_width))));
    fields.push(("ActiveGuideCol", int(u64::from(value.active_guide_col))));
    fields.push((
        "GuideCols",
        GoldenValue::List(
            value
                .guide_cols
                .iter()
                .map(|c| int(u64::from(*c)))
                .collect(),
        ),
    ));
    fields.push((
        "RowSplices",
        GoldenValue::List(
            value
                .row_splices
                .iter()
                .map(|s| {
                    GoldenValue::Map(vec![
                        ("StartRow", int(u64::from(s.start_row))),
                        ("DeleteCount", int(u64::from(s.delete_count))),
                        ("InsertCount", int(u64::from(s.insert_count))),
                    ])
                })
                .collect(),
        ),
    ));
    fields.push((
        "GuideReplacements",
        GoldenValue::List(
            value
                .guide_replacements
                .iter()
                .map(|r| {
                    GoldenValue::Map(vec![
                        ("StartRow", int(u64::from(r.start_row))),
                        ("EndRow", int(u64::from(r.end_row))),
                        (
                            "Runs",
                            GoldenValue::List(
                                r.runs
                                    .iter()
                                    .map(|run| {
                                        GoldenValue::Map(vec![
                                            ("StartRow", int(u64::from(run.start_row))),
                                            ("EndRow", int(u64::from(run.end_row))),
                                            ("Level", int(u64::from(run.level))),
                                        ])
                                    })
                                    .collect(),
                            ),
                        ),
                    ])
                })
                .collect(),
        ),
    ));
    match &value.diagnostics {
        DiagnosticLayer::Retain => {}
        DiagnosticLayer::Replace(list) => fields.push((
            "Diagnostics",
            GoldenValue::List(list.iter().map(diagnostic).collect()),
        )),
        DiagnosticLayer::ReplaceRanges(ranges) => fields.push((
            "DiagnosticReplacements",
            GoldenValue::List(
                ranges
                    .iter()
                    .map(|r| {
                        GoldenValue::Map(vec![
                            ("StartRow", int(u64::from(r.start_row))),
                            ("EndRow", int(u64::from(r.end_row))),
                            (
                                "Diagnostics",
                                GoldenValue::List(r.diagnostics.iter().map(diagnostic).collect()),
                            ),
                        ])
                    })
                    .collect(),
            ),
        )),
    }
    match &value.annotations {
        AnnotationLayer::Retain => {}
        AnnotationLayer::Replace(list) => fields.push((
            "Annotations",
            GoldenValue::List(list.iter().map(annotation).collect()),
        )),
        AnnotationLayer::ReplaceRanges(ranges) => fields.push((
            "AnnotationReplacements",
            GoldenValue::List(
                ranges
                    .iter()
                    .map(|r| {
                        GoldenValue::Map(vec![
                            ("StartRow", int(u64::from(r.start_row))),
                            ("EndRow", int(u64::from(r.end_row))),
                            (
                                "Annotations",
                                GoldenValue::List(r.annotations.iter().map(annotation).collect()),
                            ),
                        ])
                    })
                    .collect(),
            ),
        )),
    }
    GoldenValue::Map(fields)
}

#[cfg(test)]
mod tests {
    use super::*;

    // Version 1, keyframe, then a header with the given flags and nothing else set.
    fn header(flags: u8) -> Vec<u8> {
        let mut bytes = vec![1, 0, 0, 3];
        bytes.extend_from_slice(&[0; 4 * 5 + 8 * 2]);
        bytes.push(flags);
        bytes
    }

    #[test]
    fn both_replacement_flags_of_one_layer_are_refused() {
        for flags in [
            DIAGNOSTICS_REPLACE | DIAGNOSTICS_REPLACE_RANGES,
            ANNOTATIONS_REPLACE | ANNOTATIONS_REPLACE_RANGES,
        ] {
            let bytes = header(flags);
            let mut cursor = Cursor::new(&bytes);
            assert_eq!(decode(&mut cursor), Err(ErrorKind::UnknownEnumValue));
            assert_eq!(cursor.pos, bytes.len() - 1);
        }
    }

    #[test]
    fn an_unsupported_version_or_mode_is_refused() {
        assert_eq!(
            decode(&mut Cursor::new(&[2, 0])),
            Err(ErrorKind::UnknownEnumValue)
        );
        let bytes = [1, 2];
        let mut cursor = Cursor::new(&bytes);
        assert_eq!(decode(&mut cursor), Err(ErrorKind::UnknownEnumValue));
        assert_eq!(cursor.pos, 1);
    }

    // The bytes after the flags when no guides, splices or guide replacements follow: cursor, tab width, active guide and three zero counts.
    const AFTER_FLAGS: [u8; 15] = [0, 0, 0, 0, 0, 0, 4, 0xFF, 0xFF, 0, 0, 0, 0, 0, 0];

    #[test]
    fn a_selection_type_outside_its_vocabulary_is_refused_where_it_is() {
        let mut bytes = header(SELECTION_PRESENT);
        bytes.extend_from_slice(&AFTER_FLAGS[..6]);
        let at = bytes.len();
        bytes.extend_from_slice(&[3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
        bytes.extend_from_slice(&AFTER_FLAGS[6..]);
        let mut cursor = Cursor::new(&bytes);
        assert_eq!(decode(&mut cursor), Err(ErrorKind::UnknownEnumValue));
        assert_eq!(cursor.pos, at);
    }

    #[test]
    fn a_severity_outside_its_vocabulary_is_refused_where_it_is() {
        let mut bytes = header(DIAGNOSTICS_REPLACE);
        bytes.extend_from_slice(&AFTER_FLAGS);
        // One diagnostic whose severity is 4.
        bytes.extend_from_slice(&[0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4]);
        let mut cursor = Cursor::new(&bytes);
        assert_eq!(decode(&mut cursor), Err(ErrorKind::UnknownEnumValue));
        assert_eq!(cursor.pos, bytes.len() - 1);
        // The same payload with severity 3 decodes.
        let last = bytes.len() - 1;
        bytes[last] = 3;
        assert!(decode(&mut Cursor::new(&bytes)).is_ok());
    }

    #[test]
    fn a_diagnostic_count_past_the_payload_is_refused_before_allocating() {
        let mut bytes = header(DIAGNOSTICS_REPLACE);
        // cursor, tab width, active guide, no guide cols, splices or guide replacements.
        bytes.extend_from_slice(&[0, 0, 0, 0, 0, 0, 4, 0xFF, 0xFF, 0, 0, 0, 0, 0, 0]);
        bytes.extend_from_slice(&[0xFF, 0xFF, 0xFF, 0xFF]);
        assert_eq!(
            decode(&mut Cursor::new(&bytes)),
            Err(ErrorKind::CountExceedsWindow)
        );
    }
}
