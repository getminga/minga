//! The extension chrome a frame leaves: extension overlays (`gui_extension_overlay`, 0x9C). Extension panels arrive as popover cards (`gui_popover_card`). Extension runtime messages (`gui_extension_runtime`, 0xA3) are not chrome: each is an [`super::Effect::ExtensionRuntime`] of the frame that carries it, delivered once when the frame is published.
//!
//! Each overlay command replaces every overlay, so the chrome holds the last one sent, as sent; an empty list closes them all. Overlays are frame state: a keyframe starts without them, and the BEAM sends them in every keyframe.
//!
//! Strings are held as the bytes the BEAM sent and are not refused when they are not UTF-8, because an extension's labels and content can carry any bytes. The positions, sizes, block kinds and overlay shapes the protocol does not name are refused by `minga-wire` when it decodes the command.

use minga_wire::generated::messages::GuiExtensionOverlay;

use super::{Chrome, same_arc};

impl Chrome {
    /// The last extension overlay list a frame sent since the last keyframe, or `None` when none did.
    pub fn extension_overlay(&self) -> Option<&GuiExtensionOverlay> {
        self.extension_overlay.as_deref()
    }

    /// Whether `self` and `other` hold the very extension overlay list one frame sent.
    pub fn same_extension_overlay_command(&self, other: &Chrome) -> bool {
        same_arc(
            self.extension_overlay.as_ref(),
            other.extension_overlay.as_ref(),
        )
    }

    /// Whether the extension surface is open: some overlay or some extension-panel popover card is held.
    pub(super) fn extension_open(&self) -> bool {
        self.extension_overlay
            .as_ref()
            .is_some_and(|overlay| !overlay.entries.is_empty())
            || self.has_extension_panel_cards()
    }
}
