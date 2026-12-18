//! The shell chrome a frame leaves around the editor: notifications (`gui_notifications`, 0x99), the edit timeline (`gui_edit_timeline`, 0x9B), the empty state (`gui_empty_state`, 0xA5), config state (`gui_config_state`, 0x97), the menu bar (`gui_menu_bar`, 0xAD), and the committed theme (`gui_theme`, 0x74).
//!
//! Each command replaces the whole surface, so the chrome holds the last one sent, as sent. Notifications, the edit timeline and the empty state are frame state: a keyframe starts without them, and the BEAM sends each of them in every keyframe. Config state and the menu bar are settings, which the BEAM sends only when they change, so like the cursor animation and line spacing they are kept until a frame sends them again. The theme is not decoded here: the chrome shares the very theme `minga_model::Committed::theme` holds, which the model keeps across frames and requires in every keyframe.
//!
//! Strings are held as the bytes the BEAM sent and are not refused when they are not UTF-8: a notification body or a project file name can carry any bytes, and refusing the frame would only ask for a keyframe that carries them again.

use std::sync::{Arc, OnceLock};

use minga_model::model::Theme;
use minga_wire::generated::enums::FrameRejectionReason;
use minga_wire::generated::messages::{GuiNotifications, NotificationCard};
use minga_wire::hand::gui_config_state::GuiConfigState;
use minga_wire::hand::gui_edit_timeline::GuiEditTimeline;
use minga_wire::hand::gui_empty_state::GuiEmptyState;
use minga_wire::hand::gui_menu_bar::GuiMenuBar;

use super::{Chrome, same_arc};

/// The only `gui_notifications` payload version the protocol names (`docs/GUI_PROTOCOL.md`, 0x99), and so the version of every list the chrome holds.
pub const NOTIFICATIONS_VERSION: u8 = 2;

/// Refuses a notification list the protocol does not name: a payload version other than 2, which Swift's retired decoder refused.
pub(super) fn check_notifications(
    notifications: &GuiNotifications,
) -> Result<(), FrameRejectionReason> {
    if notifications.version == NOTIFICATIONS_VERSION {
        Ok(())
    } else {
        Err(FrameRejectionReason::DecodeFailure)
    }
}

impl Chrome {
    /// The in-app notifications the BEAM committed, oldest first, empty when no frame since the last keyframe sent any. Deltas without notifications keep the same snapshot.
    pub fn notifications(&self) -> &Arc<[NotificationCard]> {
        static NONE: OnceLock<Arc<[NotificationCard]>> = OnceLock::new();
        self.notifications
            .as_ref()
            .unwrap_or_else(|| NONE.get_or_init(|| Arc::from([])))
    }

    /// The cards of the last notification list a frame sent since the last keyframe, oldest first, or `None` when none did.
    pub fn notification_list(&self) -> Option<&[NotificationCard]> {
        self.notifications.as_deref()
    }

    /// Whether `self` and `other` hold the very notification list one frame sent.
    pub fn same_notifications_command(&self, other: &Chrome) -> bool {
        same_arc(self.notifications.as_ref(), other.notifications.as_ref())
    }

    /// The last edit timeline a frame sent since the last keyframe, hidden or not, or `None` when none did.
    pub fn edit_timeline(&self) -> Option<&GuiEditTimeline> {
        self.edit_timeline.as_deref()
    }

    /// Whether `self` and `other` hold the very edit timeline one frame sent.
    pub fn same_edit_timeline_command(&self, other: &Chrome) -> bool {
        same_arc(self.edit_timeline.as_ref(), other.edit_timeline.as_ref())
    }

    /// The last empty state a frame sent since the last keyframe, hidden or not, or `None` when none did.
    pub fn empty_state(&self) -> Option<&GuiEmptyState> {
        self.empty_state.as_deref()
    }

    /// Whether `self` and `other` hold the very empty state one frame sent.
    pub fn same_empty_state_command(&self, other: &Chrome) -> bool {
        same_arc(self.empty_state.as_ref(), other.empty_state.as_ref())
    }

    /// The last config state any frame sent, kept across keyframes, or `None` before the first.
    pub fn config_state(&self) -> Option<&GuiConfigState> {
        self.config_state.as_deref()
    }

    /// Whether `self` and `other` hold the very config state one frame sent.
    pub fn same_config_state_command(&self, other: &Chrome) -> bool {
        same_arc(self.config_state.as_ref(), other.config_state.as_ref())
    }

    /// The last menu bar any frame sent, kept across keyframes, or `None` before the first.
    pub fn menu_bar(&self) -> Option<&GuiMenuBar> {
        self.menu_bar.as_deref()
    }

    /// Whether `self` and `other` hold the very menu bar one frame sent.
    pub fn same_menu_bar_command(&self, other: &Chrome) -> bool {
        same_arc(self.menu_bar.as_ref(), other.menu_bar.as_ref())
    }

    /// The theme of the committed model this chrome was staged with: one colour per slot, in ascending slot order; empty before the first frame.
    pub fn theme(&self) -> &Theme {
        &self.theme
    }

    /// Whether `self` and `other` hold the very theme one `gui_theme` set: a frame that sends a theme again, even unchanged, sets a new one. Two chromes before any theme hold the same.
    pub fn same_theme(&self, other: &Chrome) -> bool {
        let (current, previous) = (self.theme.colors(), other.theme.colors());
        (current.is_empty() && previous.is_empty()) || std::ptr::eq(current, previous)
    }
}

/// The command `value` as the chrome holds it: shared, so a later frame that does not send it again keeps the very same one.
pub(super) fn held<T: Clone>(value: &T) -> Option<Arc<T>> {
    Some(Arc::new(value.clone()))
}
