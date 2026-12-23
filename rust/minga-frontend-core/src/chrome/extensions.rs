//! The extension chrome a frame leaves: extension overlays (`gui_extension_overlay`, 0x9C) and extension panels (`gui_extension_panel`, 0x9D). Extension runtime messages (`gui_extension_runtime`, 0xA3) are not chrome: each is an [`super::Effect::ExtensionRuntime`] of the frame that carries it, delivered once when the frame is published.
//!
//! Each command replaces every overlay or every panel, so the chrome holds the last one sent, as sent; an empty list closes them all. Both are frame state: a keyframe starts without them, and the BEAM sends both in every keyframe. A panel the BEAM marks not visible is held as sent, and the shell decides not to draw it.
//!
//! Strings are held as the bytes the BEAM sent and are not refused when they are not UTF-8, because an extension's labels and content can carry any bytes. The positions, sizes, block kinds and overlay shapes the protocol does not name are refused by `minga-wire` when it decodes the command.

use minga_wire::generated::messages::GuiExtensionOverlay;
use minga_wire::hand::gui_extension_panel::GuiExtensionPanel;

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

    /// The last extension panel list a frame sent since the last keyframe, visible or not, or `None` when none did.
    pub fn extension_panel(&self) -> Option<&GuiExtensionPanel> {
        self.extension_panel.as_deref()
    }

    /// Whether `self` and `other` hold the very extension panel list one frame sent.
    pub fn same_extension_panel_command(&self, other: &Chrome) -> bool {
        same_arc(
            self.extension_panel.as_ref(),
            other.extension_panel.as_ref(),
        )
    }

    /// Whether the extension surface is open: some overlay, some legacy panel, or some extension-panel popover card is held.
    pub(super) fn extension_open(&self) -> bool {
        self.extension_overlay
            .as_ref()
            .is_some_and(|overlay| !overlay.entries.is_empty())
            || self
                .extension_panel
                .as_ref()
                .is_some_and(|panel| !panel.panels.is_empty())
            || self.has_extension_panel_cards()
    }
}
