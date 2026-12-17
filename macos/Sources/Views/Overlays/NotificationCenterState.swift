/// Observable state for BEAM-owned editor notifications.

import Foundation
import SwiftUI
import MingaProtocol

/// Native view model for one notification action.
public struct EditorNotificationAction: Identifiable, Equatable {
    public init(id: String, label: String, key: String = "") {
        self.id = id
        self.label = label
        self.key = key
    }
    public let id: String
    public let label: String
    /// The leader sequence that runs the action, shown muted beside its label; empty when none does.
    public let key: String

    /// The action id that opens Messages on the notification's entry; a click on the card sends it too.
    public static let messagesID = "messages"
}

/// Native view model for one editor notification.
public struct EditorNotification: Identifiable, Equatable {
    public init(id: String, level: NotificationLevel, dismissable: Bool, createdAt: Date, updatedAt: Date, title: String, body: String, source: String, actions: [EditorNotificationAction], repeatCount: Int = 1, chipActions: Bool = false) {
        self.id = id
        self.level = level
        self.dismissable = dismissable
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.title = title
        self.body = body
        self.source = source
        self.actions = actions
        self.repeatCount = repeatCount
        self.chipActions = chipActions
    }
    public let id: String
    public let level: NotificationLevel
    public let dismissable: Bool
    public let createdAt: Date
    public let updatedAt: Date
    public let title: String
    public let body: String
    public let source: String
    public let actions: [EditorNotificationAction]
    /// How often the same failure was reported while this card showed; shown as "×3" after the title.
    public let repeatCount: Int
    /// The card draws its actions as button chips with their short keys and has no Messages button; a click on it still opens Messages.
    public let chipActions: Bool

    public var levelName: String { level.name }

    /// Whether a click on the card opens Messages on its entry: a card with a Messages action, or a chip card, whose Messages action the BEAM keeps off the wire.
    public var opensMessages: Bool { chipActions || actions.contains { $0.id == EditorNotificationAction.messagesID } }
}

/// Stores the current notification stack sent by the BEAM.
@Observable
public final class NotificationCenterState {
    public init(notifications: [EditorNotification] = []) {
        self.notifications = notifications
    }
    public var notifications: [EditorNotification] = []

    /// Applies a full notification snapshot from the protocol decoder.
    public func update(rawNotifications: [Wire.EditorNotification]) {
        notifications = rawNotifications.map { raw in
            EditorNotification(
                id: raw.id,
                level: raw.level,
                dismissable: raw.dismissable,
                createdAt: Date(timeIntervalSince1970: TimeInterval(raw.createdAt)),
                updatedAt: Date(timeIntervalSince1970: TimeInterval(raw.updatedAt)),
                title: raw.title,
                body: raw.body,
                source: raw.source,
                actions: raw.actions.map { EditorNotificationAction(id: $0.id, label: $0.label, key: $0.key) },
                repeatCount: Int(raw.repeatCount),
                chipActions: raw.chipActions
            )
        }
    }
}
