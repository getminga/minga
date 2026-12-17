/// Bottom-right notification stack rendered with native SwiftUI chrome (docs/design/anatomy.md, "Error card").

import SwiftUI
import MingaProtocol

/// Renders editor notifications owned by the BEAM: the newest three cards, with older ones counted in a "+N more" pill above them.
public struct NotificationCenterView: View {
    public enum Action: Equatable, Sendable {
        case dismiss(id: String)
        case invoke(id: String, actionID: String)
        /// The "+N more" pill: opens Messages, where every error is recorded.
        case openMessages
    }

    /// The most cards the stack shows at once.
    static let visibleLimit = 3

    public init(state: NotificationCenterState, sendAction: ViewActionHandler<Action>?, bottomInset: CGFloat) {
        self.state = state
        self.sendAction = sendAction
        self.bottomInset = bottomInset
    }
    public let state: NotificationCenterState
    @Environment(\.themeColors) private var theme

    public let sendAction: ViewActionHandler<Action>?
    public let bottomInset: CGFloat

    public var body: some View {
        let shown = Array(state.notifications.suffix(Self.visibleLimit))
        let hidden = state.notifications.count - shown.count
        VStack(alignment: .trailing, spacing: Spacing.md) {
            if hidden > 0 {
                MoreNotificationsPill(hidden: hidden, sendAction: sendAction)
            }
            ForEach(shown) { notification in
                NotificationCard(notification: notification, sendAction: sendAction)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        .padding(.trailing, Spacing.xl)
        .padding(.bottom, bottomInset)
        .allowsHitTesting(!state.notifications.isEmpty)
        .animation(.easeOut(duration: 0.16), value: state.notifications)
    }
}

/// "+N more · SPC b m", a caption pill above the stack that opens Messages.
private struct MoreNotificationsPill: View {
    let hidden: Int
    let sendAction: ViewActionHandler<NotificationCenterView.Action>?
    @Environment(\.themeColors) private var theme

    var body: some View {
        Button {
            sendAction?(.openMessages)
        } label: {
            HStack(spacing: Spacing.xs) {
                Text("+\(hidden) more")
                    .font(Typography.font(.caption, weight: .medium))
                    .foregroundStyle(theme.popupFg)
                Text("SPC b m")
                    .font(Typography.monospacedSmall)
                    .foregroundStyle(theme.popupMutedFg)
            }
            .padding(.horizontal, Spacing.md)
            .padding(.vertical, Spacing.xs)
            .background(theme.popupBg, in: Capsule())
            .overlay { Capsule().strokeBorder(theme.popupBorder, lineWidth: 1) }
        }
        .buttonStyle(.plain)
        .help("Open Messages")
    }
}

private struct NotificationCard: View {
    let notification: EditorNotification
    @Environment(\.themeColors) private var theme
    let sendAction: ViewActionHandler<NotificationCenterView.Action>?
    @State private var hovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            HStack(alignment: .top, spacing: Spacing.md) {
                severityIcon
                    .frame(width: 14, height: 14)
                    .padding(.top, Spacing.hairline)

                VStack(alignment: .leading, spacing: Spacing.hairline) {
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.sm) {
                        Text(notification.title)
                            .font(Typography.font(.emphasis, weight: .semibold))
                            .foregroundStyle(theme.popupFg)
                            .lineLimit(2)

                        if notification.repeatCount > 1 {
                            Text("×\(notification.repeatCount)")
                                .font(Typography.monospacedSmall)
                                .foregroundStyle(theme.popupSecondaryFg)
                        }

                        Spacer(minLength: 8)

                        if notification.dismissable {
                            Button {
                                sendAction?(.dismiss(id: notification.id))
                            } label: {
                                Image(systemName: "xmark")
                                    .font(Typography.font(.caption, weight: .bold))
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(theme.popupMutedFg)
                            .help("Dismiss notification")
                        }
                    }

                    if notification.chipActions {
                        bodyText
                    } else {
                        metadataRow
                    }
                }
            }

            if !notification.chipActions {
                bodyText
            }

            if notification.chipActions && !notification.actions.isEmpty {
                chipActionRow
            } else if !notification.actions.isEmpty {
                TasksActionFlow(horizontalSpacing: Spacing.sm, verticalSpacing: Spacing.sm) {
                    ForEach(notification.actions) { action in
                        Button {
                            sendAction?(.invoke(id: notification.id, actionID: action.id))
                        } label: {
                            HStack(spacing: Spacing.xs) {
                                Text(action.label)
                                    .font(Typography.font(.small, weight: .medium))
                                    .foregroundStyle(theme.accent)
                                if !action.key.isEmpty {
                                    Text(action.key)
                                        .font(Typography.monospacedSmall)
                                        .foregroundStyle(theme.popupMutedFg)
                                }
                            }
                            .padding(.horizontal, Spacing.md)
                            .padding(.vertical, Spacing.xs)
                            .background(theme.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: Radius.sm))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(Spacing.lg)
        .frame(width: 360, alignment: .leading)
        .background(cardBackground, in: RoundedRectangle(cornerRadius: Radius.lg))
        .overlay {
            RoundedRectangle(cornerRadius: Radius.lg)
                .strokeBorder(notificationBorderColor, lineWidth: 1)
        }
        .overlay(alignment: .topLeading) {
            if hovered && notification.opensMessages {
                openHint
                    .fixedSize()
                    .alignmentGuide(.leading) { $0.width + Spacing.md }
                    .alignmentGuide(.top) { _ in -Spacing.xl }
                    .allowsHitTesting(false)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: Radius.lg))
        .onTapGesture {
            guard notification.opensMessages else { return }
            sendAction?(.invoke(id: notification.id, actionID: EditorNotificationAction.messagesID))
        }
        .onHover { hovered = $0 }
        .shadow(color: .black.opacity(0.32), radius: 16, x: 0, y: 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(notification.title). \(notification.body)")
    }

    @ViewBuilder
    private var bodyText: some View {
        if !notification.body.isEmpty {
            Text(notification.body)
                .font(Typography.font(.body))
                .foregroundStyle(theme.popupSecondaryFg)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// A chip card's footer: below a hairline, each action as a button chip with its key in a keycap, right-aligned (docs/design/anatomy.md, "Error card").
    private var chipActionRow: some View {
        VStack(spacing: Spacing.md) {
            Rectangle()
                .fill(theme.popupBorder)
                .frame(height: 1)
                .padding(.horizontal, -Spacing.lg)
            HStack(spacing: Spacing.sm) {
                Spacer(minLength: 0)
                ForEach(notification.actions) { action in
                    Button {
                        sendAction?(.invoke(id: notification.id, actionID: action.id))
                    } label: {
                        HStack(spacing: Spacing.xs) {
                            Text(action.label)
                                .font(Typography.font(.small, weight: .medium))
                                .foregroundStyle(theme.accent)
                            if !action.key.isEmpty {
                                Text(action.key)
                                    .font(Typography.monospacedSmall)
                                    .foregroundStyle(theme.popupMutedFg)
                                    .padding(.horizontal, Spacing.xs)
                                    .background(theme.popupBg.opacity(0.6), in: RoundedRectangle(cornerRadius: Radius.sm))
                            }
                        }
                        .padding(.horizontal, Spacing.sm)
                        .padding(.vertical, Spacing.xs)
                        .background(theme.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: Radius.sm))
                    }
                    .buttonStyle(.plain)
                    .help(action.key.isEmpty ? action.label : "\(action.label) · \(action.key)")
                }
            }
        }
    }

    /// The key that opens Messages, taken from the card's Messages action.
    private var messagesKey: String {
        notification.actions.first { $0.id == EditorNotificationAction.messagesID }?.key ?? ""
    }

    private var openHint: some View {
        HStack(spacing: Spacing.xs) {
            Text("Open in Messages")
                .font(Typography.font(.caption))
                .foregroundStyle(theme.popupFg)
            if !messagesKey.isEmpty {
                Text(messagesKey)
                    .font(Typography.monospacedSmall)
                    .foregroundStyle(theme.popupMutedFg)
            }
        }
        .padding(.horizontal, Spacing.md)
        .padding(.vertical, Spacing.xs)
        .background(theme.popupBg, in: RoundedRectangle(cornerRadius: Radius.sm))
        .overlay { RoundedRectangle(cornerRadius: Radius.sm).strokeBorder(theme.popupBorder, lineWidth: 1) }
    }

    /// Hovering a card that opens Messages lightens it one step.
    private var cardBackground: Color {
        hovered && notification.opensMessages ? theme.popupSelBg : theme.popupBg
    }

    @ViewBuilder
    private var severityIcon: some View {
        switch notification.level {
        case .progress:
            ProgressView()
                .controlSize(.small)
                .tint(severityColor)
        case .error:
            StateMark(state: .failed)
        default:
            Image(systemName: iconName)
                .font(Typography.font(.emphasis, weight: .bold))
                .foregroundStyle(severityColor)
        }
    }

    private var metadataRow: some View {
        HStack(spacing: Spacing.xs) {
            if !notification.source.isEmpty {
                Text(notification.source)
                    .font(Typography.font(.caption))
                    .foregroundStyle(theme.popupMutedFg)
                Text("·")
                    .font(Typography.font(.caption))
                    .foregroundStyle(theme.popupDisabledFg)
            }

            Text(notification.updatedAt, style: .relative)
                .font(Typography.font(.caption))
                .foregroundStyle(theme.popupDisabledFg)
        }
    }

    private var notificationBorderColor: Color {
        severityColor.opacity(0.58)
    }

    private var severityColor: Color {
        switch notification.level {
        case .warning: return theme.gutterWarningFg
        case .error: return theme.stateColor(.failed)
        case .success: return theme.gitAddedFg
        case .progress: return theme.accent
        case .info, .unknown(_): return theme.gutterInfoFg
        }
    }

    private var iconName: String {
        switch notification.level {
        case .warning: return "exclamationmark.triangle.fill"
        case .success: return "checkmark.circle.fill"
        case .error, .info, .progress, .unknown(_): return "info.circle.fill"
        }
    }
}

#Preview("Notification") {
    let theme = PreviewFixtures.theme()
    let state = NotificationCenterState()
    let now = UInt64(Date().timeIntervalSince1970)
    state.update(rawNotifications: [
        Wire.EditorNotification(
            id: "notif-1",
            level: .info,
            flags: 0x01,
            createdAt: now,
            updatedAt: now,
            autoDismissMs: nil,
            title: "Extension loaded",
            body: "org-mode v0.3.0 activated for .org files",
            source: "Extensions",
            actions: [
                Wire.NotificationAction(id: "configure", label: "Configure"),
            ]
        ),
    ])
    return NotificationCenterView(state: state, sendAction: { _ in }, bottomInset: Spacing.section + Spacing.md)
        .frame(width: 800, height: 600)
        .background(theme.editorBg)
        .environment(theme)
}

#Preview("Notification Stack") {
    let theme = PreviewFixtures.theme()
    let state = NotificationCenterState()
    let now = UInt64(Date().timeIntervalSince1970)
    state.update(rawNotifications: [
        Wire.EditorNotification(
            id: "notif-error",
            level: .error,
            flags: 0x01,
            createdAt: now - 120,
            updatedAt: now - 120,
            autoDismissMs: nil,
            title: "elixir-ls failed",
            body: "erl not found in PATH. Editing continues; elixir-ls is not checking minga.",
            source: "Language server",
            actions: [
                Wire.NotificationAction(id: "restart", label: "Restart", key: "SPC c l r"),
                Wire.NotificationAction(id: "details", label: "Details", key: "SPC c l i"),
                Wire.NotificationAction(id: "messages", label: "Messages", key: "SPC b m"),
            ],
            repeatCount: 3
        ),
        Wire.EditorNotification(
            id: "notif-warning",
            level: .warning,
            flags: 0x01,
            createdAt: now - 60,
            updatedAt: now - 60,
            autoDismissMs: nil,
            title: "Deprecation warning",
            body: "Minga.Buffer.read/1 is deprecated.",
            source: "Compiler",
            actions: []
        ),
        Wire.EditorNotification(
            id: "notif-success",
            level: .success,
            flags: 0x01,
            createdAt: now,
            updatedAt: now,
            autoDismissMs: 5000,
            title: "Tests passed",
            body: "42 tests, 0 failures",
            source: "ExUnit",
            actions: []
        ),
    ])
    return NotificationCenterView(state: state, sendAction: { _ in }, bottomInset: Spacing.section + Spacing.md)
        .frame(width: 800, height: 600)
        .background(theme.editorBg)
        .environment(theme)
}
