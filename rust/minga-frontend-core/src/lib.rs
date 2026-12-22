#![forbid(unsafe_code)]
//! Platform-neutral frontend state, chrome staging, authorship, display-column metrics, and quit handshake shared by Linux GTK4 and macOS frontends.

pub mod authorship;
pub mod chrome;
pub mod columns;
pub mod effects;
pub mod gutter;
pub mod keys;
pub mod quit;
pub mod surface;

pub use authorship::{AuthorMark, AuthorRole, AuthoredRegion, Authorship, AuthorshipError};
pub use chrome::{
    Chrome, CompletionChrome, CompletionSelection, DiagnosticsDrawerChrome, Effect, FileTreeChrome,
    GitStatusChrome, Gutter, HoverChrome, ObservatoryChrome, OutputDrawer, PickerChrome,
    QuickfixDrawerChrome, Staged, WindowChrome, effect_of,
};
pub use columns::{Cluster, RowColumns, checked_text, grapheme_width};
pub use gutter::{GutterLayout, LineNumberStyle};
pub use keys::{CommitOwner, mods};
pub use quit::{QuitHandshake, QuitOutcome, QuitPhase};
pub use surface::SurfaceKind;
