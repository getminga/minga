//! The shell chrome a frame leaves around the editor: notifications (`gui_notifications`, 0x99), the edit timeline (`gui_edit_timeline`, 0x9B), the empty state (`gui_empty_state`, 0xA5), config state (`gui_config_state`, 0x97), the menu bar (`gui_menu_bar`, 0xAD), and the committed theme (`gui_theme`, 0x74).
//!
//! Each command replaces the whole surface, so the chrome holds the last one sent, as sent. Notifications, the edit timeline and the empty state are frame state: a keyframe starts without them, and the BEAM sends each of them in every keyframe. Config state and the menu bar are settings, which the BEAM sends only when they change, so like the cursor animation and line spacing they are kept until a frame sends them again. The theme is not decoded here: the chrome shares the very theme `minga_model::Committed::theme` holds, which the model keeps across frames and requires in every keyframe.
//!
//! A refused frame is answered with a keyframe that carries the same content, which the core would refuse again, so the editor would stop updating. The frames refused here are a notification list whose payload version the protocol does not name, and an identifier the BEAM makes from atoms or counters that is not UTF-8: the project home's focused id and item ids, a config option name and theme preview atom, and a menu bar item's path, command and platform key. The shell sends each of these back to the BEAM or keys a view by it, so one that is not UTF-8 is malformed.
//!
//! Everything else is held as sent even when it is not UTF-8. Some of it is an identity the shell sends back: a notification id, which can embed an LSP root path or a failure title, a notification action id and an edit timeline entry id, which the BEAM's golden fixtures (`gui_notifications.multibyte_and_invalid_utf8`, `gui_edit_timeline.multibyte_and_invalid_utf8`) send as bytes that are not UTF-8, an edit timeline file path, and a config option's atom value. The rest is display text, which the shell shows with each invalid byte as U+FFFD.

use std::sync::{Arc, OnceLock};

use minga_model::model::Theme;
use minga_wire::generated::enums::FrameRejectionReason;
use minga_wire::generated::messages::{
    GuiNewProjectModal, GuiNotifications, GuiOnboarding, NotificationCard,
};
use minga_wire::hand::gui_config_state::GuiConfigState;
use minga_wire::hand::gui_edit_timeline::GuiEditTimeline;
use minga_wire::hand::gui_empty_state::GuiEmptyState;
use minga_wire::hand::gui_menu_bar::GuiMenuBar;

use super::{Chrome, is_utf8, same_arc};

/// The only `gui_notifications` payload version the protocol names (`docs/GUI_PROTOCOL.md`, 0x99), and so the version of every list the chrome holds.
pub const NOTIFICATIONS_VERSION: u8 = 2;

/// The frame verdict for a check: refused as malformed unless `accepted`.
fn verdict(accepted: bool) -> Result<(), FrameRejectionReason> {
    if accepted {
        Ok(())
    } else {
        Err(FrameRejectionReason::DecodeFailure)
    }
}

/// Refuses a notification list the protocol does not name: a payload version other than 2. A notification's `id` and each action's `id` are held as sent even when they are not UTF-8: the BEAM builds some notification ids from text it does not make, such as an LSP root path or a failure title, and its golden `gui_notifications.multibyte_and_invalid_utf8` sends an action id that is not UTF-8. The `title`, `body`, `source` and each action's `label` and `key` are display text.
pub(super) fn check_notifications(
    notifications: &GuiNotifications,
) -> Result<(), FrameRejectionReason> {
    verdict(notifications.version == NOTIFICATIONS_VERSION)
}

/// Refuses a visible project home whose `focused_id` or any item `id` is not UTF-8: the BEAM makes each (`recent-1`, `action-…`, `task-` and a conversation id), the shell keys its rows by them, and an activation sends one back. The header, section and item text is display text, held as sent.
pub(super) fn check_empty_state(state: &GuiEmptyState) -> Result<(), FrameRejectionReason> {
    verdict(match state {
        GuiEmptyState::Hidden => true,
        GuiEmptyState::Visible(home) => {
            is_utf8(&home.focused_id)
                && home
                    .sections
                    .iter()
                    .flat_map(|section| &section.items)
                    .all(|item| is_utf8(&item.id))
        }
    })
}

/// Refuses config state with an option `name` or a theme preview `atom` that is not UTF-8: the BEAM makes each from an atom, the shell keys the settings by the name, and it sends either back to change a setting. An option's value is a config value, held as sent even when it is not UTF-8. A preview's `display_name` and each keybinding's `mode`, `key`, `command` and `description` are display text.
pub(super) fn check_config_state(state: &GuiConfigState) -> Result<(), FrameRejectionReason> {
    verdict(
        state.options.iter().all(|option| is_utf8(&option.name))
            && state
                .theme_previews
                .iter()
                .all(|preview| is_utf8(&preview.atom)),
    )
}

/// Refuses a menu bar with an item whose `path`, `command` or `platform_key` is not UTF-8: the BEAM makes the path from the keys it formats, the command from its atom and the platform key from a fixed table, the shell builds the menu tree from the paths, and a click sends the command back. An item's `label` and `section` are display text, held as sent.
pub(super) fn check_menu_bar(bar: &GuiMenuBar) -> Result<(), FrameRejectionReason> {
    verdict(
        bar.items.iter().all(|item| {
            is_utf8(&item.path) && is_utf8(&item.command) && is_utf8(&item.platform_key)
        }),
    )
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

    /// The last window-level New project modal a frame sent since the last keyframe, hidden or not, or `None` when none did.
    pub fn new_project_modal(&self) -> Option<&GuiNewProjectModal> {
        self.new_project_modal.as_deref()
    }

    /// Whether `self` and `other` hold the very New project modal one frame sent.
    pub fn same_new_project_modal_command(&self, other: &Chrome) -> bool {
        same_arc(
            self.new_project_modal.as_ref(),
            other.new_project_modal.as_ref(),
        )
    }

    /// The last `Servus.` onboarding wizard a frame sent since the last keyframe, hidden or not, or `None` when none did.
    pub fn onboarding(&self) -> Option<&GuiOnboarding> {
        self.onboarding.as_deref()
    }

    /// Whether `self` and `other` hold the very onboarding command one frame sent.
    pub fn same_onboarding_command(&self, other: &Chrome) -> bool {
        same_arc(self.onboarding.as_ref(), other.onboarding.as_ref())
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
