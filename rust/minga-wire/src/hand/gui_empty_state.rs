//! `gui_empty_state` (0xA5, framing `len16`).
//!
//! The project home (docs/GUI_PROTOCOL.md, 0xA5). `version` is a tag: 0 is hidden and ends the payload, 2 is the deprecated project-home transition format, and 3 is Home Hub v3. Version 1 was the retired launchpad, so it and any other version are refused, and the command decodes to `GuiEmptyState::Hidden` or `GuiEmptyState::Visible`.

use crate::codec::{Cursor, ErrorKind};

/// One decoded `gui_empty_state` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
#[allow(clippy::large_enum_variant)]
pub enum GuiEmptyState {
    /// Version 0: nothing follows.
    #[default]
    Hidden,
    /// Version 2 or 3: the home the window shows.
    Visible(EmptyStateHome),
}

/// The payload of a visible `gui_empty_state` (version 2 or 3).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct EmptyStateHome {
    /// Wire payload version: `2` (deprecated transition format) or `3` (Home Hub v3).
    pub version: u8,
    /// 0 = outside, 1 = project, 2 = folder (always 0 in v2).
    pub place: u8,
    /// The project or folder name, "Minga" outside a project.
    pub title: Vec<u8>,
    /// The home-relative root, empty outside a project.
    pub path: Vec<u8>,
    /// Icon glyph/name for the hero well (v3).
    pub project_icon: Vec<u8>,
    /// Branch name; empty when not a git repo (v3).
    pub git_branch: Vec<u8>,
    /// Changed file count; 0 when clean or non-git (v3).
    pub git_changed_count: u32,
    /// Relative commit age such as "2 h ago" (v3).
    pub last_commit_age: Vec<u8>,
    /// Plain-folder note (v3).
    pub folder_note: Vec<u8>,
    /// Total active needs-you count for Home summary (v3).
    pub needs_you_count: u16,
    /// Total active working count for Home summary (v3).
    pub working_count: u16,
    /// "Review 1 file", "Review N files", or empty (v3).
    pub review_label: Vec<u8>,
    /// Live-keymap shortcut for `:task_review`, or empty (v3).
    pub review_shortcut: Vec<u8>,
    /// The branch and change count, or why there is no project.
    pub status: Vec<u8>,
    /// An optional muted second line.
    pub note: Vec<u8>,
    /// The focused item's id, empty for no focus.
    pub focused_id: Vec<u8>,
    /// Whether the Home composer owns focus (nonzero = true, v3).
    pub composer_focused: u8,
    /// Current draft prompt text (v3).
    pub composer_text: Vec<u8>,
    /// Monotonic generation bumped on deliberate BEAM composer resets or mutations (v132, optional trailing).
    pub composer_generation: u32,
    /// Last acknowledged client composer edit sequence for `composer_generation` (v132, optional trailing).
    pub composer_acknowledged_edit_seq: u32,
    /// Offer for file drops onto the Home composer. Zero when not offered.
    pub composer_image_offer: u64,
    /// Captured Home images in drop order.
    pub composer_images: Vec<HomeComposerImage>,
    /// "Scratch" or project/folder name (v3).
    pub composer_target_label: Vec<u8>,
    /// Whether the composer targets Scratch (nonzero = true, v3).
    pub composer_is_scratch: u8,
    /// Prompt placeholder copy (v3).
    pub composer_placeholder: Vec<u8>,
    /// Focus hint such as "i" in Vim while unfocused (v3).
    pub composer_focus_hint: Vec<u8>,
    /// Active model label (v3).
    pub model_label: Vec<u8>,
    /// Thinking level label (v3).
    pub thinking_label: Vec<u8>,
    /// 0 = none, 1 = connected, 2 = installing (v3).
    pub provider_status: u8,
    /// "Installing N extensions…" or "Installing…" (v3).
    pub installing_label: Vec<u8>,
    pub sections: Vec<EmptyStateSection>,
}

/// One captured image in the Home composer.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HomeComposerImage {
    pub id: u64,
    pub name: Vec<u8>,
}

/// One section of the home.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct EmptyStateSection {
    pub section_id: SectionId,
    pub title: Vec<u8>,
    /// The muted line shown when the section has no rows.
    pub empty: Vec<u8>,
    /// Active item count (v3, e.g. for "Recent chats · 2 active").
    pub active_count: u16,
    pub items: Vec<EmptyStateItem>,
}

/// A section's `section_id`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum SectionId {
    /// 1.
    #[default]
    RecentFiles,
    /// 4.
    RecentProjects,
    /// 5: Minga's tasks.
    Tasks,
    /// 6.
    NextActions,
    /// 7: Recent chats (v3).
    RecentChats,
}

impl SectionId {
    /// The value a wire byte names, or `None` outside the vocabulary.
    pub fn from_wire(byte: u8) -> Option<SectionId> {
        match byte {
            1 => Some(SectionId::RecentFiles),
            4 => Some(SectionId::RecentProjects),
            5 => Some(SectionId::Tasks),
            6 => Some(SectionId::NextActions),
            7 => Some(SectionId::RecentChats),
            _ => None,
        }
    }

    /// The byte the wire carries.
    pub fn to_wire(self) -> u8 {
        match self {
            SectionId::RecentFiles => 1,
            SectionId::RecentProjects => 4,
            SectionId::Tasks => 5,
            SectionId::NextActions => 6,
            SectionId::RecentChats => 7,
        }
    }
}

/// An item's `kind`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum ItemKind {
    /// 1.
    #[default]
    RecentFile,
    /// 2.
    Action,
    /// 4.
    Project,
    /// 5.
    Task,
    /// 6: Recent chat (v3).
    RecentChat,
}

impl ItemKind {
    /// The value a wire byte names, or `None` outside the vocabulary.
    pub fn from_wire(byte: u8) -> Option<ItemKind> {
        match byte {
            1 => Some(ItemKind::RecentFile),
            2 => Some(ItemKind::Action),
            4 => Some(ItemKind::Project),
            5 => Some(ItemKind::Task),
            6 => Some(ItemKind::RecentChat),
            _ => None,
        }
    }

    /// The byte the wire carries.
    pub fn to_wire(self) -> u8 {
        match self {
            ItemKind::RecentFile => 1,
            ItemKind::Action => 2,
            ItemKind::Project => 4,
            ItemKind::Task => 5,
            ItemKind::RecentChat => 6,
        }
    }
}

/// One row of a section.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct EmptyStateItem {
    pub kind: ItemKind,
    pub id: Vec<u8>,
    pub label: Vec<u8>,
    pub detail: Vec<u8>,
    pub meta: Vec<u8>,
    /// The number key that opens the row, empty for none.
    pub jump_key: Vec<u8>,
    /// The leader sequence an action runs.
    pub chord: Vec<u8>,
    pub icon: Vec<u8>,
    /// 0xRRGGBB, 0 for the theme default.
    pub icon_color: u32,
    /// Semantic icon kind (v3, `0..12`).
    pub icon_kind: u8,
    /// The design-token state name of a task row in v2, empty otherwise.
    pub state: Vec<u8>,
    /// Numeric live state in v3 (`0 = none, 1 = needs_you, 2 = working, 3 = done`).
    pub state_code: u8,
    /// Subgroup in v3 (`0 = none, 1 = active, 2 = earlier`).
    pub group: u8,
    /// Bit flags in v3 (`0x01` unsaved_recovery, `0x02` pinned, `0x04` minga_edit, `0x08` is_scratch).
    pub flags: u8,
    pub needs_you_count: u16,
    pub working_count: u16,
    pub branch: Vec<u8>,
    pub changed_count: u32,
    pub open_files_count: u16,
    pub git_status: Vec<u8>,
    pub line_hint: Vec<u8>,
    pub dir_path: Vec<u8>,
    pub filename: Vec<u8>,
    pub error_count: u16,
    pub recency_label: Vec<u8>,
    pub target_label: Vec<u8>,
    pub snippet: Vec<u8>,
}

/// Decodes the body of one `gui_empty_state` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiEmptyState, ErrorKind> {
    let version = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match version {
        0 => Ok(GuiEmptyState::Hidden),
        2 => match decode_home_v2(cursor) {
            Ok(home) => Ok(GuiEmptyState::Visible(home)),
            Err(e) => Err(e),
        },
        3 => match decode_home_v3(cursor) {
            Ok(home) => Ok(GuiEmptyState::Visible(home)),
            Err(e) => Err(e),
        },
        _ => {
            cursor.pos -= 1;
            Err(ErrorKind::UnknownEnumValue)
        }
    }
}

fn decode_home_v2(cursor: &mut Cursor<'_>) -> Result<EmptyStateHome, ErrorKind> {
    let title = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let path = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let status = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let note = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let focused_id = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // A v2 section is at least section_id(1) + title_len(1) + empty_len(2) + item_count(1).
    if count > cursor.remaining() / 5 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut sections = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match decode_section_v2(cursor) {
            Ok(v) => sections.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(EmptyStateHome {
        version: 2,
        title,
        path,
        status,
        note,
        focused_id,
        sections,
        ..EmptyStateHome::default()
    })
}

fn decode_section_v2(cursor: &mut Cursor<'_>) -> Result<EmptyStateSection, ErrorKind> {
    let section_id = match cursor.read_u8() {
        Ok(v) => match SectionId::from_wire(v) {
            Some(value) => value,
            None => {
                cursor.pos -= 1;
                return Err(ErrorKind::UnknownEnumValue);
            }
        },
        Err(e) => return Err(e),
    };
    let title = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let empty = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // A v2 item is at least kind(1), five string8 lengths, three string16 lengths and icon_color(4): 16 bytes.
    if count > cursor.remaining() / 16 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut items = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match decode_item_v2(cursor) {
            Ok(v) => items.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(EmptyStateSection {
        section_id,
        title,
        empty,
        active_count: 0,
        items,
    })
}

fn decode_item_v2(cursor: &mut Cursor<'_>) -> Result<EmptyStateItem, ErrorKind> {
    let kind = match cursor.read_u8() {
        Ok(v) => match ItemKind::from_wire(v) {
            Some(value) => value,
            None => {
                cursor.pos -= 1;
                return Err(ErrorKind::UnknownEnumValue);
            }
        },
        Err(e) => return Err(e),
    };
    let id = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let label = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let detail = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let meta = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let jump_key = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let chord = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let icon = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let icon_color = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let state = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(EmptyStateItem {
        kind,
        id,
        label,
        detail,
        meta,
        jump_key,
        chord,
        icon,
        icon_color,
        state,
        ..EmptyStateItem::default()
    })
}

fn decode_home_v3(cursor: &mut Cursor<'_>) -> Result<EmptyStateHome, ErrorKind> {
    let header = match decode_home_v3_header(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let composer = match decode_home_v3_composer(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let provider = match decode_home_v3_provider(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // A v3 section is at least section_id(1) + title_len(1) + empty_len(2) + active_count(2) + item_count(1) = 7 bytes.
    if count > cursor.remaining() / 7 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let sections = match decode_sections_v3(cursor, count) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let (composer_generation, composer_acknowledged_edit_seq) =
        match decode_home_v3_reconciliation(cursor) {
            Ok(v) => v,
            Err(e) => return Err(e),
        };
    let (composer_image_offer, composer_images) = match decode_home_image_section(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(EmptyStateHome {
        version: 3,
        place: header.0,
        title: header.1,
        path: header.2,
        project_icon: header.3,
        git_branch: header.4,
        git_changed_count: header.5,
        last_commit_age: header.6,
        folder_note: header.7,
        needs_you_count: header.8,
        working_count: header.9,
        review_label: header.10,
        review_shortcut: header.11,
        status: header.12,
        note: header.13,
        focused_id: header.14,
        composer_focused: composer.0,
        composer_text: composer.1,
        composer_generation,
        composer_acknowledged_edit_seq,
        composer_image_offer,
        composer_images,
        composer_target_label: composer.2,
        composer_is_scratch: composer.3,
        composer_placeholder: composer.4,
        composer_focus_hint: composer.5,
        model_label: provider.0,
        thinking_label: provider.1,
        provider_status: provider.2,
        installing_label: provider.3,
        sections,
    })
}

fn decode_sections_v3(
    cursor: &mut Cursor<'_>,
    count: usize,
) -> Result<Vec<EmptyStateSection>, ErrorKind> {
    let mut sections = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match decode_section_v3(cursor) {
            Ok(v) => sections.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(sections)
}

fn decode_home_v3_reconciliation(cursor: &mut Cursor<'_>) -> Result<(u32, u32), ErrorKind> {
    if cursor.remaining() == 0 {
        return Ok((0, 0));
    }
    let generation = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let acknowledged = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok((generation, acknowledged))
}

type HomeImageSection = (u64, Vec<HomeComposerImage>);

fn decode_home_image_section(cursor: &mut Cursor<'_>) -> Result<HomeImageSection, ErrorKind> {
    if cursor.remaining() == 0 {
        return Ok((0, Vec::new()));
    }
    let offer = match cursor.read_u64() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // Each entry needs an ID and a string length.
    if count > cursor.remaining() / 9 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut images = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match read_home_image(cursor) {
            Ok(image) => images.push(image),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok((offer, images))
}

fn read_home_image(cursor: &mut Cursor<'_>) -> Result<HomeComposerImage, ErrorKind> {
    let id = match cursor.read_u64() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let name = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(HomeComposerImage { id, name })
}

#[allow(clippy::type_complexity)]
fn decode_home_v3_header(
    cursor: &mut Cursor<'_>,
) -> Result<
    (
        u8,
        Vec<u8>,
        Vec<u8>,
        Vec<u8>,
        Vec<u8>,
        u32,
        Vec<u8>,
        Vec<u8>,
        u16,
        u16,
        Vec<u8>,
        Vec<u8>,
        Vec<u8>,
        Vec<u8>,
        Vec<u8>,
    ),
    ErrorKind,
> {
    let place = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let title = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let path = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let project_icon = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let git_branch = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let git_changed_count = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let last_commit_age = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let folder_note = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let needs_you_count = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let working_count = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let review_label = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let review_shortcut = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let status = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let note = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let focused_id = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok((
        place,
        title,
        path,
        project_icon,
        git_branch,
        git_changed_count,
        last_commit_age,
        folder_note,
        needs_you_count,
        working_count,
        review_label,
        review_shortcut,
        status,
        note,
        focused_id,
    ))
}

type HomeV3Composer = (u8, Vec<u8>, Vec<u8>, u8, Vec<u8>, Vec<u8>);
type HomeV3Provider = (Vec<u8>, Vec<u8>, u8, Vec<u8>);

fn decode_home_v3_composer(cursor: &mut Cursor<'_>) -> Result<HomeV3Composer, ErrorKind> {
    let composer_focused = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let composer_text = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let composer_target_label = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let composer_is_scratch = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let composer_placeholder = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let composer_focus_hint = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok((
        composer_focused,
        composer_text,
        composer_target_label,
        composer_is_scratch,
        composer_placeholder,
        composer_focus_hint,
    ))
}

fn decode_home_v3_provider(cursor: &mut Cursor<'_>) -> Result<HomeV3Provider, ErrorKind> {
    let model_label = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let thinking_label = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let provider_status = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let installing_label = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok((
        model_label,
        thinking_label,
        provider_status,
        installing_label,
    ))
}

fn decode_section_v3(cursor: &mut Cursor<'_>) -> Result<EmptyStateSection, ErrorKind> {
    let section_id = match cursor.read_u8() {
        Ok(v) => match SectionId::from_wire(v) {
            Some(value) => value,
            None => {
                cursor.pos -= 1;
                return Err(ErrorKind::UnknownEnumValue);
            }
        },
        Err(e) => return Err(e),
    };
    let title = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let empty = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let active_count = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // A v3 item has fixed header/footer fields totaling 42 bytes minimum.
    if count > cursor.remaining() / 42 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut items = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match decode_item_v3(cursor) {
            Ok(v) => items.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(EmptyStateSection {
        section_id,
        title,
        empty,
        active_count,
        items,
    })
}

fn decode_item_v3(cursor: &mut Cursor<'_>) -> Result<EmptyStateItem, ErrorKind> {
    let base = match decode_item_v3_base(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let meta = match decode_item_v3_meta(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(EmptyStateItem {
        kind: base.0,
        id: base.1,
        label: base.2,
        detail: base.3,
        meta: base.4,
        jump_key: base.5,
        chord: base.6,
        icon: base.7,
        icon_color: base.8,
        icon_kind: meta.0,
        state: Vec::new(),
        state_code: meta.1,
        group: meta.2,
        flags: meta.3,
        needs_you_count: meta.4,
        working_count: meta.5,
        branch: meta.6,
        changed_count: meta.7,
        open_files_count: meta.8,
        git_status: meta.9,
        line_hint: meta.10,
        dir_path: meta.11,
        filename: meta.12,
        error_count: meta.13,
        recency_label: meta.14,
        target_label: meta.15,
        snippet: meta.16,
    })
}

#[allow(clippy::type_complexity)]
fn decode_item_v3_base(
    cursor: &mut Cursor<'_>,
) -> Result<
    (
        ItemKind,
        Vec<u8>,
        Vec<u8>,
        Vec<u8>,
        Vec<u8>,
        Vec<u8>,
        Vec<u8>,
        Vec<u8>,
        u32,
    ),
    ErrorKind,
> {
    let kind = match cursor.read_u8() {
        Ok(v) => match ItemKind::from_wire(v) {
            Some(value) => value,
            None => {
                cursor.pos -= 1;
                return Err(ErrorKind::UnknownEnumValue);
            }
        },
        Err(e) => return Err(e),
    };
    let id = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let label = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let detail = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let meta = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let jump_key = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let chord = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let icon = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let icon_color = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok((
        kind, id, label, detail, meta, jump_key, chord, icon, icon_color,
    ))
}

#[allow(clippy::type_complexity)]
fn decode_item_v3_meta(
    cursor: &mut Cursor<'_>,
) -> Result<
    (
        u8,
        u8,
        u8,
        u8,
        u16,
        u16,
        Vec<u8>,
        u32,
        u16,
        Vec<u8>,
        Vec<u8>,
        Vec<u8>,
        Vec<u8>,
        u16,
        Vec<u8>,
        Vec<u8>,
        Vec<u8>,
    ),
    ErrorKind,
> {
    let icon_kind = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let state_code = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let group = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let flags = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let needs_you_count = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let working_count = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let branch = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let changed_count = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let open_files_count = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let git_status = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let line_hint = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let dir_path = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let filename = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let error_count = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let recency_label = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let target_label = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let snippet = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok((
        icon_kind,
        state_code,
        group,
        flags,
        needs_you_count,
        working_count,
        branch,
        changed_count,
        open_files_count,
        git_status,
        line_hint,
        dir_path,
        filename,
        error_count,
        recency_label,
        target_label,
        snippet,
    ))
}

/// The decoded command as the golden fixtures key it: `Version`, then the home's fields only when visible.
#[cfg(test)]
pub fn golden(value: &GuiEmptyState) -> crate::generated::golden::GoldenValue {
    use crate::generated::golden::GoldenValue;
    let home = match value {
        GuiEmptyState::Hidden => return GoldenValue::Map(vec![("Version", GoldenValue::Int(0))]),
        GuiEmptyState::Visible(home) => home,
    };
    let bytes = |b: &Vec<u8>| GoldenValue::Bytes(b.clone());
    if home.version == 3 {
        let item = |i: &EmptyStateItem| {
            GoldenValue::Map(vec![
                ("Kind", GoldenValue::Int(u64::from(i.kind.to_wire()))),
                ("ID", bytes(&i.id)),
                ("Label", bytes(&i.label)),
                ("Detail", bytes(&i.detail)),
                ("Meta", bytes(&i.meta)),
                ("JumpKey", bytes(&i.jump_key)),
                ("Chord", bytes(&i.chord)),
                ("Icon", bytes(&i.icon)),
                ("IconColor", GoldenValue::Int(u64::from(i.icon_color))),
                ("IconKind", GoldenValue::Int(u64::from(i.icon_kind))),
                ("State", GoldenValue::Int(u64::from(i.state_code))),
                ("Group", GoldenValue::Int(u64::from(i.group))),
                ("Flags", GoldenValue::Int(u64::from(i.flags))),
                (
                    "NeedsYouCount",
                    GoldenValue::Int(u64::from(i.needs_you_count)),
                ),
                ("WorkingCount", GoldenValue::Int(u64::from(i.working_count))),
                ("Branch", bytes(&i.branch)),
                ("ChangedCount", GoldenValue::Int(u64::from(i.changed_count))),
                (
                    "OpenFilesCount",
                    GoldenValue::Int(u64::from(i.open_files_count)),
                ),
                ("GitStatus", bytes(&i.git_status)),
                ("LineHint", bytes(&i.line_hint)),
                ("DirPath", bytes(&i.dir_path)),
                ("Filename", bytes(&i.filename)),
                ("ErrorCount", GoldenValue::Int(u64::from(i.error_count))),
                ("RecencyLabel", bytes(&i.recency_label)),
                ("TargetLabel", bytes(&i.target_label)),
                ("Snippet", bytes(&i.snippet)),
            ])
        };
        let section = |s: &EmptyStateSection| {
            GoldenValue::Map(vec![
                (
                    "SectionID",
                    GoldenValue::Int(u64::from(s.section_id.to_wire())),
                ),
                ("Title", bytes(&s.title)),
                ("Empty", bytes(&s.empty)),
                ("ActiveCount", GoldenValue::Int(u64::from(s.active_count))),
                (
                    "Items",
                    GoldenValue::List(s.items.iter().map(item).collect()),
                ),
            ])
        };
        return GoldenValue::Map(vec![
            ("Version", GoldenValue::Int(3)),
            ("Place", GoldenValue::Int(u64::from(home.place))),
            ("Title", bytes(&home.title)),
            ("Path", bytes(&home.path)),
            ("ProjectIcon", bytes(&home.project_icon)),
            ("GitBranch", bytes(&home.git_branch)),
            (
                "GitChangedCount",
                GoldenValue::Int(u64::from(home.git_changed_count)),
            ),
            ("LastCommitAge", bytes(&home.last_commit_age)),
            ("FolderNote", bytes(&home.folder_note)),
            (
                "NeedsYouCount",
                GoldenValue::Int(u64::from(home.needs_you_count)),
            ),
            (
                "WorkingCount",
                GoldenValue::Int(u64::from(home.working_count)),
            ),
            ("ReviewLabel", bytes(&home.review_label)),
            ("ReviewShortcut", bytes(&home.review_shortcut)),
            ("Status", bytes(&home.status)),
            ("Note", bytes(&home.note)),
            ("FocusedID", bytes(&home.focused_id)),
            (
                "ComposerFocused",
                GoldenValue::Int(u64::from(home.composer_focused)),
            ),
            ("ComposerText", bytes(&home.composer_text)),
            ("ComposerTargetLabel", bytes(&home.composer_target_label)),
            (
                "ComposerIsScratch",
                GoldenValue::Int(u64::from(home.composer_is_scratch)),
            ),
            ("ComposerPlaceholder", bytes(&home.composer_placeholder)),
            ("ComposerFocusHint", bytes(&home.composer_focus_hint)),
            ("ModelLabel", bytes(&home.model_label)),
            ("ThinkingLabel", bytes(&home.thinking_label)),
            (
                "ProviderStatus",
                GoldenValue::Int(u64::from(home.provider_status)),
            ),
            ("InstallingLabel", bytes(&home.installing_label)),
            (
                "Sections",
                GoldenValue::List(home.sections.iter().map(section).collect()),
            ),
        ]);
    }
    let item = |i: &EmptyStateItem| {
        GoldenValue::Map(vec![
            ("Kind", GoldenValue::Int(u64::from(i.kind.to_wire()))),
            ("ID", bytes(&i.id)),
            ("Label", bytes(&i.label)),
            ("Detail", bytes(&i.detail)),
            ("Meta", bytes(&i.meta)),
            ("JumpKey", bytes(&i.jump_key)),
            ("Chord", bytes(&i.chord)),
            ("Icon", bytes(&i.icon)),
            ("IconColor", GoldenValue::Int(u64::from(i.icon_color))),
            ("State", bytes(&i.state)),
        ])
    };
    let section = |s: &EmptyStateSection| {
        GoldenValue::Map(vec![
            (
                "SectionID",
                GoldenValue::Int(u64::from(s.section_id.to_wire())),
            ),
            ("Title", bytes(&s.title)),
            ("Empty", bytes(&s.empty)),
            (
                "Items",
                GoldenValue::List(s.items.iter().map(item).collect()),
            ),
        ])
    };
    GoldenValue::Map(vec![
        ("Version", GoldenValue::Int(2)),
        ("Title", bytes(&home.title)),
        ("Path", bytes(&home.path)),
        ("Status", bytes(&home.status)),
        ("Note", bytes(&home.note)),
        ("FocusedID", bytes(&home.focused_id)),
        (
            "Sections",
            GoldenValue::List(home.sections.iter().map(section).collect()),
        ),
    ])
}

#[cfg(test)]
mod tests {
    use super::*;

    // Visible v2, empty header strings, no focus, one section (id 1, empty title and line) holding one item of kind 1 whose strings are empty.
    fn one_item() -> Vec<u8> {
        let mut bytes = vec![2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 0, 0, 0, 1, 1];
        bytes.extend_from_slice(&[0; 15]);
        bytes
    }

    #[test]
    fn section_ids_and_item_kinds_outside_their_vocabularies_are_refused_where_they_are() {
        assert!(decode(&mut Cursor::new(&one_item())).is_ok());
        // Section id 2 and item kind 3, which no section or item has.
        for (at, byte) in [(11, 2), (16, 3)] {
            let mut bytes = one_item();
            bytes[at] = byte;
            let mut cursor = Cursor::new(&bytes);
            assert_eq!(decode(&mut cursor), Err(ErrorKind::UnknownEnumValue));
            assert_eq!(cursor.pos, at);
        }
    }

    #[test]
    fn the_retired_launchpad_version_is_refused() {
        let bytes = [1];
        let mut cursor = Cursor::new(&bytes);
        assert_eq!(decode(&mut cursor), Err(ErrorKind::UnknownEnumValue));
        assert_eq!(cursor.pos, 0);
    }

    #[test]
    fn decodes_v3_with_composer_focused_and_non_empty_text() {
        let mut bytes = vec![3, 1]; // version 3, place project
        bytes.extend_from_slice(&[0, 5]);
        bytes.extend_from_slice(b"minga"); // title
        bytes.extend_from_slice(&[0, 0]); // path
        bytes.push(0); // project_icon
        bytes.extend_from_slice(&[0, 0]); // git_branch
        bytes.extend_from_slice(&0u32.to_be_bytes()); // git_changed_count
        bytes.push(0); // last_commit_age
        bytes.extend_from_slice(&[0, 0]); // folder_note
        bytes.extend_from_slice(&0u16.to_be_bytes()); // needs_you_count
        bytes.extend_from_slice(&0u16.to_be_bytes()); // working_count
        bytes.extend_from_slice(&[0, 0]); // review_label
        bytes.push(0); // review_shortcut
        bytes.extend_from_slice(&[0, 0]); // status
        bytes.extend_from_slice(&[0, 0]); // note
        bytes.push(0); // focused_id
        bytes.push(1); // composer_focused = 1
        let draft = b"Refactor parser";
        bytes.extend_from_slice(&(draft.len() as u16).to_be_bytes());
        bytes.extend_from_slice(draft); // composer_text
        bytes.push(0); // composer_target_label
        bytes.push(0); // composer_is_scratch
        bytes.extend_from_slice(&[0, 0]); // composer_placeholder
        bytes.push(0); // composer_focus_hint
        bytes.extend_from_slice(&[0, 0]); // model_label
        bytes.push(0); // thinking_label
        bytes.push(1); // provider_status
        bytes.extend_from_slice(&[0, 0]); // installing_label
        bytes.push(0); // section_count

        let mut cursor = Cursor::new(&bytes);
        let decoded = decode(&mut cursor).expect("v3 decodes");
        assert!(cursor.is_at_end());
        match decoded {
            GuiEmptyState::Visible(home) => {
                assert_eq!(home.version, 3);
                assert_eq!(home.composer_focused, 1);
                assert_eq!(home.composer_text, b"Refactor parser");
                assert_eq!(home.composer_generation, 0);
                assert_eq!(home.composer_acknowledged_edit_seq, 0);
            }
            GuiEmptyState::Hidden => panic!("expected visible"),
        }

        // Optional trailing reconciliation fields (v132).
        let mut with_seq = bytes.clone();
        with_seq.extend_from_slice(&7u32.to_be_bytes());
        with_seq.extend_from_slice(&42u32.to_be_bytes());
        let mut cursor = Cursor::new(&with_seq);
        let decoded = decode(&mut cursor).expect("v3 with edit_seq decodes");
        assert!(cursor.is_at_end());
        match decoded {
            GuiEmptyState::Visible(home) => {
                assert_eq!(home.composer_generation, 7);
                assert_eq!(home.composer_acknowledged_edit_seq, 42);
            }
            GuiEmptyState::Hidden => panic!("expected visible"),
        }

        // Truncated trailing bytes fail with UnexpectedEnd.
        let mut truncated = bytes;
        truncated.extend_from_slice(&[0, 0, 0]);
        let mut cursor = Cursor::new(&truncated);
        assert_eq!(decode(&mut cursor), Err(ErrorKind::UnexpectedEnd));
    }

    fn push_str8(out: &mut Vec<u8>, bytes: &[u8]) {
        out.push(bytes.len() as u8);
        out.extend_from_slice(bytes);
    }

    fn push_str16(out: &mut Vec<u8>, bytes: &[u8]) {
        out.extend_from_slice(&(bytes.len() as u16).to_be_bytes());
        out.extend_from_slice(bytes);
    }

    fn push_v3_item(
        out: &mut Vec<u8>,
        kind: u8,
        id: &[u8],
        label: &[u8],
        detail: &[u8],
        snippet: &[u8],
        icon_kind: u8,
    ) {
        out.push(kind);
        push_str8(out, id);
        push_str16(out, label);
        push_str16(out, detail);
        push_str16(out, b"now"); // meta
        push_str8(out, b""); // jump_key
        push_str8(out, b""); // chord
        push_str8(out, b""); // icon
        out.extend_from_slice(&0u32.to_be_bytes()); // icon_color
        out.push(icon_kind);
        out.push(0); // state_code
        out.push(2); // group: earlier
        out.push(0); // flags
        out.extend_from_slice(&0u16.to_be_bytes()); // needs_you_count
        out.extend_from_slice(&0u16.to_be_bytes()); // working_count
        push_str8(out, b""); // branch
        out.extend_from_slice(&0u32.to_be_bytes()); // changed_count
        out.extend_from_slice(&0u16.to_be_bytes()); // open_files_count
        push_str8(out, b""); // git_status
        push_str8(out, b""); // line_hint
        push_str16(out, detail); // dir_path
        push_str16(out, label); // filename
        out.extend_from_slice(&0u16.to_be_bytes()); // error_count
        push_str8(out, b"now"); // recency_label
        push_str8(out, b"minga"); // target_label
        push_str16(out, snippet); // snippet
    }

    #[test]
    fn decodes_largest_supported_v3_snapshot_within_65535_bytes() {
        let mut bytes = vec![3, 1]; // version 3, place project
        push_str16(&mut bytes, b"minga");
        push_str16(&mut bytes, b"~/code/minga");
        push_str8(&mut bytes, b"minga");
        push_str16(&mut bytes, b"main");
        bytes.extend_from_slice(&3u32.to_be_bytes());
        push_str8(&mut bytes, b"2 h ago");
        push_str16(&mut bytes, b"");
        bytes.extend_from_slice(&1u16.to_be_bytes());
        bytes.extend_from_slice(&1u16.to_be_bytes());
        push_str16(&mut bytes, b"Review 1 file");
        push_str8(&mut bytes, b"SPC a r");
        push_str16(&mut bytes, b"main");
        push_str16(&mut bytes, b"");
        push_str8(&mut bytes, b"recent-1");
        bytes.push(1); // composer_focused
        let draft = vec![b'a'; 32_768];
        push_str16(&mut bytes, &draft);
        push_str8(&mut bytes, b"minga");
        bytes.push(0); // composer_is_scratch
        push_str16(&mut bytes, b"Ask Minga anything");
        push_str8(&mut bytes, b"");
        push_str16(&mut bytes, b"Sonnet 5");
        push_str8(&mut bytes, b"Low");
        bytes.push(1); // provider_status = connected
        push_str16(&mut bytes, b"");
        bytes.push(3); // 3 sections: Next, Recent files, Recent chats

        // Next (4 items)
        bytes.push(6);
        push_str8(&mut bytes, b"Next");
        push_str16(&mut bytes, b"");
        bytes.extend_from_slice(&0u16.to_be_bytes());
        bytes.push(4);
        for i in 1..=4 {
            push_v3_item(
                &mut bytes,
                2,
                format!("action-{i}").as_bytes(),
                b"Action",
                b"",
                b"",
                5,
            );
        }

        // Recent files (9 items)
        bytes.push(1);
        push_str8(&mut bytes, b"Recent files");
        push_str16(&mut bytes, b"None.");
        bytes.extend_from_slice(&0u16.to_be_bytes());
        bytes.push(9);
        for i in 1..=9 {
            push_v3_item(
                &mut bytes,
                1,
                format!("recent-{i}").as_bytes(),
                format!("file_{i}.ex").as_bytes(),
                b"lib/minga",
                b"",
                1,
            );
        }

        // Recent chats (50 chats + All sessions = 51 items)
        bytes.push(7);
        push_str8(&mut bytes, b"Recent chats");
        push_str16(&mut bytes, b"No conversations yet.");
        bytes.extend_from_slice(&1u16.to_be_bytes());
        bytes.push(51);
        for i in 1..=50 {
            push_v3_item(
                &mut bytes,
                6,
                format!("task-session-{i}").as_bytes(),
                format!("Chat {i}").as_bytes(),
                b"Done",
                b"Completed task",
                4,
            );
        }
        push_v3_item(
            &mut bytes,
            2,
            b"action-agent_session_history",
            b"All sessions",
            b"",
            b"",
            11,
        );

        assert!(bytes.len() <= u16::MAX as usize);
        let mut cursor = Cursor::new(&bytes);
        let decoded = decode(&mut cursor).expect("largest supported v3 snapshot decodes");
        assert!(cursor.is_at_end());
        match decoded {
            GuiEmptyState::Visible(home) => {
                assert_eq!(home.composer_text.len(), 32_768);
                assert_eq!(home.sections.len(), 3);
                assert_eq!(home.sections[1].items.len(), 9);
                assert_eq!(home.sections[2].items.len(), 51);
                assert_eq!(
                    home.sections[2].items.last().map(|i| i.id.as_slice()),
                    Some(b"action-agent_session_history".as_slice())
                );
            }
            GuiEmptyState::Hidden => panic!("expected visible"),
        }
    }
}
