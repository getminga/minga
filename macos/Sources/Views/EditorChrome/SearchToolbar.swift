/// Native SwiftUI find/replace toolbar for the editor.
///
/// Positioned directly above the editor surface.
/// Design follows VS Code/Zed conventions: a compact horizontal bar with
/// search field, match count, navigation buttons, toggle buttons for
/// search options (case, whole word, regex), and an optional replace row.
///
/// Committed native edits are reconciled with the complete BEAM-owned search session.

import AppKit
import SwiftUI

private enum SearchToolbarMetrics {
    static let rowHeight: CGFloat = 28
    static let fieldHeight: CGFloat = 28
    static let controlSize: CGFloat = 26
    static let toggleWidth: CGFloat = 28
    static let surfaceWash: Double = 0.045
    static let fieldBorderOpacity: Double = 0.22
    static let hoverWash: Double = 0.08
    static let activeToggleWash: Double = 0.16
}

/// Find/replace toolbar view.
public struct SearchToolbar: View {
    @_spi(FocusPolicy) public static func isReplaceFieldResponder(_ responder: NSResponder?) -> Bool {
        if responder is SearchReplaceNSTextField { return true }
        return (responder as? NSTextView)?.delegate is SearchReplaceNSTextField
    }

    public enum Action: Equatable, Sendable {
        case focus(replaceMode: Bool)
        case query(sessionID: UInt32, editSequence: UInt32, query: String, flags: UInt8)
        case next
        case previous
        case replace(String)
        case replaceAll(String)
        case dismiss
    }

    public init(searchState: SearchState, suspended: Bool = false, sendAction: ViewActionHandler<Action>?) {
        self.searchState = searchState
        self.suspended = suspended
        self.sendAction = sendAction
    }
    public let searchState: SearchState
    public let suspended: Bool
    @Environment(\.themeColors) private var theme
    @Environment(\.editorFocusPolicy) private var focusPolicy

    public let sendAction: ViewActionHandler<Action>?

    @State private var replaceText: String = ""

    private var isSuspended: Bool {
        suspended || focusPolicy?.focusOwnerState.decodedOwner?.ownsPrompt == true
    }

    /// Formatted match count string, e.g. "3 of 12" or "No results".
    private var matchCountText: String {
        guard !searchState.query.isEmpty else { return "" }

        switch searchState.status {
        case .loading:
            return "Searching…"
        case .rebuilding:
            return "Updating…"
        case .failed:
            return "Search failed"
        case .ready:
            return searchState.matchCount > 0
                ? "\(searchState.currentIndex) of \(searchState.matchCount)"
                : "No results"
        }
    }

    public var body: some View {
        VStack(spacing: Spacing.sm) {
            searchRow
            if searchState.replaceMode {
                replaceRow
            }
        }
        .padding(.horizontal, Spacing.xl)
        .padding(.vertical, Spacing.sm)
        .background(theme.editorFg.opacity(SearchToolbarMetrics.surfaceWash))
        .background(theme.editorBg)
        .disabled(isSuspended)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Find and Replace")
    }

    // MARK: - Search Row

    @ViewBuilder
    private var searchRow: some View {
        HStack(spacing: Spacing.sm) {
            // Replace mode toggle (chevron)
            toolbarButton(
                icon: searchState.replaceMode ? "chevron.down" : "chevron.right",
                label: searchState.replaceMode ? "Hide Replace" : "Show Replace",
                weight: .semibold
            ) {
                sendAction?(.focus(replaceMode: !searchState.replaceMode))
            }

            // Search text field with match count badge
            HStack(spacing: Spacing.sm) {
                SearchQueryField(
                    searchState: searchState,
                    style: InlineEditFieldStyle(
                        textColor: theme.editorFg,
                        selectionBackgroundColor: theme.accent.opacity(0.35),
                        selectionForegroundColor: theme.editorFg,
                        insertionPointColor: theme.accent
                    ),
                    sendAction: searchFieldAction
                )
                .frame(maxWidth: .infinity, alignment: .leading)

                if !matchCountText.isEmpty {
                    Text(matchCountText)
                        .font(Typography.font(.body))
                        .monospacedDigit()
                        .foregroundStyle(
                            searchState.status != .failed
                                ? theme.chromeMutedFg
                                : theme.gutterErrorFg
                        )
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .padding(.horizontal, Spacing.md)
            .frame(height: SearchToolbarMetrics.fieldHeight)
            .background(
                RoundedRectangle(cornerRadius: Radius.md)
                    .fill(theme.editorBg)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Radius.md)
                    .stroke(theme.popupBorder.opacity(SearchToolbarMetrics.fieldBorderOpacity), lineWidth: Spacing.pixel)
            )

            // Previous match
            toolbarButton(icon: "chevron.up", label: "Previous Match") {
                sendAction?(.previous)
            }

            // Next match
            toolbarButton(icon: "chevron.down", label: "Next Match") {
                sendAction?(.next)
            }

            // Case sensitive toggle
            toggleButton(label: "Aa", accessibilityLabel: "Match Case", isActive: searchState.caseSensitive) {
                sendEdit(searchState.toggle(.caseSensitive))
            }

            // Whole word toggle
            toggleButton(label: "ab", accessibilityLabel: "Match Whole Word", isActive: searchState.wholeWord) {
                sendEdit(searchState.toggle(.wholeWord))
            }

            // Regex toggle
            toggleButton(label: ".*", accessibilityLabel: "Use Regular Expression", isActive: searchState.regex) {
                sendEdit(searchState.toggle(.regex))
            }

            Spacer(minLength: 0)

            // Close button
            toolbarButton(icon: "xmark", label: "Close Search") {
                sendAction?(.dismiss)
            }
        }
        .frame(height: SearchToolbarMetrics.rowHeight)
    }

    // MARK: - Replace Row

    @ViewBuilder
    private var replaceRow: some View {
        HStack(spacing: Spacing.sm) {
            // Spacer to align with search field (matches the chevron toggle width)
            Color.clear
                .frame(width: SearchToolbarMetrics.controlSize, height: SearchToolbarMetrics.controlSize)

            // Replace text field
            SearchReplaceField(
                text: $replaceText,
                style: InlineEditFieldStyle(
                    textColor: theme.editorFg,
                    selectionBackgroundColor: theme.accent.opacity(0.35),
                    selectionForegroundColor: theme.editorFg,
                    insertionPointColor: theme.accent
                ),
                onSubmit: { sendAction?(.replace(replaceText)) },
                onDismiss: { sendAction?(.dismiss) }
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Spacing.md)
            .frame(height: SearchToolbarMetrics.fieldHeight)
            .background(
                RoundedRectangle(cornerRadius: Radius.md)
                    .fill(theme.editorBg)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Radius.md)
                    .stroke(theme.popupBorder.opacity(SearchToolbarMetrics.fieldBorderOpacity), lineWidth: Spacing.pixel)
            )

            // Replace
            toolbarButton(icon: "arrow.left.arrow.right", label: "Replace") {
                sendAction?(.replace(replaceText))
            }

            // Replace All
            toolbarButton(icon: "arrow.left.arrow.right.circle", label: "Replace All") {
                sendAction?(.replaceAll(replaceText))
            }

            Spacer(minLength: 0)
        }
        .frame(height: SearchToolbarMetrics.rowHeight)
    }

    // MARK: - Buttons

    @ViewBuilder
    private func toolbarButton(icon: String, label: String, weight: Font.Weight = .regular, action: @escaping () -> Void) -> some View {
        SearchToolbarIconButton(icon: icon, label: label, weight: weight, theme: theme, action: action)
    }

    @ViewBuilder
    private func toggleButton(label: String, accessibilityLabel: String, isActive: Bool, action: @escaping () -> Void) -> some View {
        SearchToolbarToggleButton(label: label, accessibilityLabel: accessibilityLabel, isActive: isActive, theme: theme, action: action)
    }

    // MARK: - Helpers

    private func sendEdit(_ edit: SearchEdit?) {
        guard let edit else { return }
        sendAction?(.query(sessionID: edit.sessionID, editSequence: edit.sequence, query: edit.query, flags: edit.flags))
    }

    private var searchFieldAction: ViewActionHandler<SearchQueryField.Action>? {
        guard let sendAction else { return nil }
        return { action in
            switch action {
            case .query(let sessionID, let editSequence, let query, let flags): sendAction(.query(sessionID: sessionID, editSequence: editSequence, query: query, flags: flags))
            case .previous: sendAction(.previous)
            case .next: sendAction(.next)
            case .dismiss: sendAction(.dismiss)
            }
        }
    }
}

private struct SearchToolbarIconButton: View {
    let icon: String
    let label: String
    let weight: Font.Weight
    let theme: ThemeColors
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(Typography.font(.body, weight: weight))
                .foregroundStyle(theme.chromeSecondaryFg)
                .frame(width: SearchToolbarMetrics.controlSize, height: SearchToolbarMetrics.controlSize)
                .background(
                    RoundedRectangle(cornerRadius: Radius.md)
                        .fill(theme.editorFg.opacity(isHovered ? SearchToolbarMetrics.hoverWash : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .pointingHandCursor()
        .accessibilityLabel(label)
    }
}

private struct SearchToolbarToggleButton: View {
    let label: String
    let accessibilityLabel: String
    let isActive: Bool
    let theme: ThemeColors
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(Typography.font(.body, weight: isActive ? .semibold : .regular, design: .monospaced))
                .foregroundStyle(isActive ? theme.accent : theme.chromeMutedFg)
                .frame(width: SearchToolbarMetrics.toggleWidth, height: SearchToolbarMetrics.controlSize)
                .background(
                    RoundedRectangle(cornerRadius: Radius.md)
                        .fill(
                            isActive
                                ? theme.accent.opacity(SearchToolbarMetrics.activeToggleWash)
                                : (isHovered ? theme.editorFg.opacity(SearchToolbarMetrics.hoverWash) : Color.clear)
                        )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .pointingHandCursor()
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}
