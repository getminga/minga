//! Desktop background notifications for "Minga needs you" (`docs/design/linux.md`, "Minga needs you, in the background"; `docs/design/surfaces.md`, "Notifications and background"; `macos/Sources/DesktopAgentNotifications.swift`).
//!
//! Only needs-you alerts post a desktop notification, never stealing focus. The notification says `"Minga needs you"` and `"An agent is waiting for your answer."` with no project, task, tool, or path details, and zero action buttons on Linux. Clicking the notification presents the GTK window and sends `AgentNotificationOpen { identity }` so the BEAM opens Tasks on that alert. Withdrawing or closing the connection withdraws active notifications.

use std::collections::HashSet;

use gtk::prelude::*;
use gtk::{gio, glib};
use gtk4 as gtk;
use minga_wire::hand::agent_desktop_notification::{AgentDesktopNotification, NotificationKind};

/// Prefix of every GTK notification ID posted by this handler.
const IDENTIFIER_PREFIX: &str = "agent-needs-you-";

/// Title shown on every needs-you desktop notification.
pub const NOTIFICATION_TITLE: &str = "Minga needs you";

/// Privacy-safe body shown on every needs-you desktop notification.
pub const NOTIFICATION_BODY: &str = "An agent is waiting for your answer.";

/// Application action name invoked when a notification is clicked.
pub const OPEN_ALERT_ACTION: &str = "open-agent-alert";

/// Builds the stable notification ID for an alert's 16-byte identity.
pub fn notification_id(identity: [u8; 16]) -> String {
    let mut out = String::with_capacity(IDENTIFIER_PREFIX.len() + 32);
    out.push_str(IDENTIFIER_PREFIX);
    for byte in identity {
        use std::fmt::Write;
        let _ = write!(out, "{byte:02x}");
    }
    out
}

/// Extracts the 16-byte alert identity from a notification ID posted by [`notification_id`].
pub fn alert_from_id(identifier: &str) -> Option<[u8; 16]> {
    let hex = identifier.strip_prefix(IDENTIFIER_PREFIX)?;
    if hex.len() != 32 || !hex.is_ascii() {
        return None;
    }
    let mut identity = [0u8; 16];
    for (index, slot) in identity.iter_mut().enumerate() {
        let pos = index * 2;
        *slot = u8::from_str_radix(&hex[pos..pos + 2], 16).ok()?;
    }
    Some(identity)
}

/// Builds a `gio::Notification` with the privacy-safe copy, zero action buttons, and a default click action targeting `app.open-agent-alert`.
pub fn build_notification(identity: [u8; 16]) -> gio::Notification {
    let notification = gio::Notification::new(NOTIFICATION_TITLE);
    notification.set_body(Some(NOTIFICATION_BODY));
    let id = notification_id(identity);
    let detailed = format!("app.{OPEN_ALERT_ACTION}");
    notification.set_default_action_and_target_value(&detailed, Some(&id.to_variant()));
    notification
}

/// Tracks posted needs-you alerts and delivers or withdraws them through `gtk::Application`.
#[derive(Debug, Default)]
pub struct DesktopNotifications {
    active_alerts: HashSet<[u8; 16]>,
    needs_you_count: u16,
}

impl DesktopNotifications {
    pub fn new() -> DesktopNotifications {
        DesktopNotifications::default()
    }

    pub fn needs_you_count(&self) -> u16 {
        self.needs_you_count
    }

    pub fn set_needs_you_count(&mut self, count: u16) {
        self.needs_you_count = count;
    }

    pub fn active_count(&self) -> usize {
        self.active_alerts.len()
    }

    pub fn is_active_alert(&self, identity: &[u8; 16]) -> bool {
        self.active_alerts.contains(identity)
    }

    /// Processes an `agent_desktop_notification` command from the BEAM.
    ///
    /// When `app` is `Some`, dispatches `send_notification` or `withdraw_notification` to GIO. Tests can pass `None` to verify state transitions without a running `GtkApplication`.
    pub fn receive(&mut self, command: &AgentDesktopNotification, app: Option<&gtk::Application>) {
        match command.kind {
            NotificationKind::NeedsYou => {
                if self.active_alerts.insert(command.identity)
                    && let Some(app) = app
                {
                    let id = notification_id(command.identity);
                    let notification = build_notification(command.identity);
                    app.send_notification(Some(&id), &notification);
                }
            }
            NotificationKind::Withdrawn => {
                self.active_alerts.remove(&command.identity);
                if let Some(app) = app {
                    let id = notification_id(command.identity);
                    app.withdraw_notification(&id);
                }
            }
            NotificationKind::Bell
            | NotificationKind::Desktop
            | NotificationKind::BellAndDesktop => {
                // Terminal-only notification modes are ignored in the native GUI frontend.
            }
        }
    }

    /// Withdraws every active notification and resets counts when the BEAM connection ends.
    pub fn retire_connection(&mut self, app: Option<&gtk::Application>) {
        self.needs_you_count = 0;
        if let Some(app) = app {
            for identity in &self.active_alerts {
                app.withdraw_notification(&notification_id(*identity));
            }
        }
        self.active_alerts.clear();
    }

    /// Registers `app.open-agent-alert` on `app` so clicking a desktop notification raises Minga and emits `AgentNotificationOpen`.
    pub fn install_action(app: &gtk::Application, on_open: impl Fn(Option<[u8; 16]>) + 'static) {
        let action = gio::SimpleAction::new(OPEN_ALERT_ACTION, Some(glib::VariantTy::STRING));
        action.connect_activate(move |_, param| {
            let identity = param.and_then(|v| v.str()).and_then(alert_from_id);
            on_open(identity);
        });
        app.add_action(&action);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SAMPLE_ID: [u8; 16] = [
        0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0xfe, 0xdc, 0xba, 0x98, 0x76, 0x54, 0x32,
        0x10,
    ];

    #[test]
    fn notification_id_round_trips_identity() {
        let id = notification_id(SAMPLE_ID);
        assert_eq!(id, "agent-needs-you-0123456789abcdeffedcba9876543210");
        assert_eq!(alert_from_id(&id), Some(SAMPLE_ID));
        assert_eq!(alert_from_id("other-id"), None);
        assert_eq!(alert_from_id("agent-needs-you-short"), None);
        assert_eq!(
            alert_from_id("agent-needs-you-zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz"),
            None
        );
    }

    #[test]
    fn receive_tracks_needs_you_and_withdrawal() {
        let mut notifications = DesktopNotifications::new();
        let show = AgentDesktopNotification {
            kind: NotificationKind::NeedsYou,
            identity: SAMPLE_ID,
        };
        notifications.receive(&show, None);
        assert_eq!(notifications.active_count(), 1);
        assert!(notifications.is_active_alert(&SAMPLE_ID));

        // Duplicate NeedsYou for the same identity stays deduplicated.
        notifications.receive(&show, None);
        assert_eq!(notifications.active_count(), 1);

        let withdraw = AgentDesktopNotification {
            kind: NotificationKind::Withdrawn,
            identity: SAMPLE_ID,
        };
        notifications.receive(&withdraw, None);
        assert_eq!(notifications.active_count(), 0);
        assert!(!notifications.is_active_alert(&SAMPLE_ID));
    }

    #[test]
    fn retire_connection_clears_active_alerts_and_count() {
        let mut notifications = DesktopNotifications::new();
        notifications.set_needs_you_count(2);
        notifications.receive(
            &AgentDesktopNotification {
                kind: NotificationKind::NeedsYou,
                identity: SAMPLE_ID,
            },
            None,
        );
        assert_eq!(notifications.active_count(), 1);
        assert_eq!(notifications.needs_you_count(), 2);

        notifications.retire_connection(None);
        assert_eq!(notifications.active_count(), 0);
        assert_eq!(notifications.needs_you_count(), 0);
    }

    #[test]
    fn build_notification_uses_privacy_safe_copy_and_action_name() {
        assert_eq!(NOTIFICATION_TITLE, "Minga needs you");
        assert_eq!(NOTIFICATION_BODY, "An agent is waiting for your answer.");
        assert_eq!(OPEN_ALERT_ACTION, "open-agent-alert");
        let _notification = build_notification(SAMPLE_ID);
    }
}
