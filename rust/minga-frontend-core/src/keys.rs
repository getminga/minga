//! Platform-neutral protocol modifier bits and IME commit ownership targets.

/// The modifier bits of the input protocol (`docs/PROTOCOL.md`, `key_press`).
pub mod mods {
    pub const SHIFT: u8 = 0x01;
    pub const CTRL: u8 = 0x02;
    pub const ALT: u8 = 0x04;
    /// ⌘ on macOS; Super on Linux.
    pub const SUPER: u8 = 0x08;
}

/// Who owns the text an input method commits, from the committed focus owner (`IMEComposition.CommitOwner`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CommitOwner {
    /// A document has keyboard focus: its window and the presentation the user saw, when known.
    Document {
        window_id: Option<u16>,
        presentation_id: Option<u64>,
    },
    /// The subagent peek's inline composer has keyboard focus (`surface == 2`, `focused && editing`).
    SubagentPeek { window_id: u16, token_hash: u64 },
    /// A bound act menu owns keyboard focus (`surface == 16`, `bound_keys != 0`).
    ActMenuBound { offer_id: u64 },
    /// The BEAM has not named a focus owner yet.
    Unknown,
    /// Something other than a document has focus, such as a prompt or modal overlay.
    Other,
}
