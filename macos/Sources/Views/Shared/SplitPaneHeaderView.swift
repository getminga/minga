import MingaProtocol
import SwiftUI

/// Flat 32 pt Xcode-style Jump Bar shared by file and session split panes (#5571, ADR-0009).
///
/// Unfocused panes rest on `surfaceBar` with a 1 pt bottom hairline divider. Focused panes step up
/// to a slightly brighter intermediate dark shade between `surfaceBar` and `surface` (`editorBg`),
/// anchored by a crisp 2 pt bottom focus underline (`accent` for file panes, `minga` for session panes).
public struct SplitPaneHeaderView: View {
    public enum Kind: Sendable {
        case file(GUIFileIdentity, icon: GUIFileIcon?, reviewSource: GUIReviewSource?)
        case agent(status: AgentStatus, title: String, startedAtUnixMs: UInt64? = nil)
    }

    public let kind: Kind
    public let focused: Bool
    public let accessibilityID: String
    public let onFocus: (() -> Void)?
    public let onSwitch: (() -> Void)?

    @Environment(\.themeColors) private var theme

    public init(
        kind: Kind,
        focused: Bool,
        accessibilityID: String = "split-pane-header",
        onFocus: (() -> Void)? = nil,
        onSwitch: (() -> Void)? = nil
    ) {
        self.kind = kind
        self.focused = focused
        self.accessibilityID = accessibilityID
        self.onFocus = onFocus
        self.onSwitch = onSwitch
    }

    public var body: some View {
        if case let .agent(_, _, startedAtUnixMs?) = kind {
            let startedAt = Date(timeIntervalSince1970: Double(startedAtUnixMs) / 1_000)
            TimelineView(.periodic(from: startedAt, by: Self.secondsPerMinute)) { context in
                header(elapsed: Self.sessionElapsedLabel(startedAt: startedAt, now: context.date))
            }
        } else {
            header(elapsed: nil)
        }
    }

    private func header(elapsed: String?) -> some View {
        ZStack(alignment: .leading) {
            railBackground
                .allowsHitTesting(false)

            headerContent(elapsed: elapsed)
                .padding(.horizontal, PaneHeaderMetrics.railPaddingH)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .frame(height: PaneHeaderMetrics.height)
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
        .contentShape(Rectangle())
        .onTapGesture {
            if focused {
                onSwitch?()
            } else {
                onFocus?()
            }
        }
        .modifier(OptionalHelpModifier(text: focused && onSwitch != nil ? switchTooltip : nil))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(accessibilityValue(elapsed: elapsed))
        .accessibilityHint(focused && onSwitch != nil ? switchTooltip : "")
        .accessibilityAddTraits(focused ? .isSelected : [])
        .accessibilityIdentifier(accessibilityID)
        .anatomyPart("pane.header")
        .background {
            if case .agent = kind {
                Color.clear
                    .anatomyPart("conversation.header")
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder
    private var railBackground: some View {
        ZStack(alignment: .bottom) {
            ZStack {
                if focused {
                    theme.roleColor(.surface)
                    theme.roleColor(.surfaceBar).opacity(PaneHeaderMetrics.focusedSurfaceBarTintOpacity)
                } else {
                    theme.roleColor(.surfaceBar)
                }
            }

            Rectangle()
                .fill(theme.roleColor(.border).opacity(PaneHeaderMetrics.unfocusedHairlineOpacity))
                .frame(height: PaneHeaderMetrics.hairlineHeight)
                .accessibilityIdentifier("pane.header.hairline")

            if focused {
                Rectangle()
                    .fill(focusAccentColor)
                    .frame(height: PaneHeaderMetrics.focusUnderlineHeight)
                    .accessibilityIdentifier("pane.header.focus-underline")
            }
        }
    }

    private var focusAccentColor: Color {
        switch kind {
        case .file:
            return theme.accent
        case .agent:
            return theme.roleColor(.minga)
        }
    }

    @ViewBuilder
    private func headerContent(elapsed: String?) -> some View {
        switch kind {
        case let .file(identity, icon, reviewSource):
            fileContent(identity: identity, icon: icon, reviewSource: reviewSource)
        case let .agent(status, title, _):
            agentContent(status: status, title: title, elapsed: elapsed)
        }
    }

    // MARK: - File Breadcrumbs

    @ViewBuilder
    private func fileContent(
        identity: GUIFileIdentity,
        icon: GUIFileIcon?,
        reviewSource: GUIReviewSource?
    ) -> some View {
        let folders = Self.fileFolderSegments(for: identity)
        HStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                if !folders.isEmpty {
                    breadcrumbRow(folders: folders, identity: identity, icon: icon, truncateLeaf: false)
                }
                if folders.count >= 3 {
                    compressedMiddleBreadcrumbRow(first: folders.first!, last: folders.last!, identity: identity, icon: icon)
                }
                if folders.count >= 2 {
                    tightBreadcrumbRow(lastFolder: folders.last!, identity: identity, icon: icon)
                }
                fileLeafView(identity: identity, icon: icon, truncate: true, tagIcon: true)
            }
            Spacer(minLength: 0)
            if let reviewSource {
                reviewSourceView(reviewSource)
                    .padding(.leading, PaneHeaderMetrics.secondaryToMetaGap)
                    .anatomyPart("pane.header.meta")
            }
        }
    }

    @ViewBuilder
    private func breadcrumbRow(
        folders: [String],
        identity: GUIFileIdentity,
        icon: GUIFileIcon?,
        truncateLeaf: Bool
    ) -> some View {
        HStack(spacing: PaneHeaderMetrics.breadcrumbGap) {
            folderIconView
                .anatomyPart("pane.header.icon")
            ForEach(Array(folders.enumerated()), id: \.offset) { index, segment in
                if index > 0 {
                    breadcrumbChevron
                }
                breadcrumbSegmentText(segment)
            }
            breadcrumbChevron
            fileLeafView(identity: identity, icon: icon, truncate: truncateLeaf, tagIcon: false)
        }
    }

    @ViewBuilder
    private func compressedMiddleBreadcrumbRow(
        first: String,
        last: String,
        identity: GUIFileIdentity,
        icon: GUIFileIcon?
    ) -> some View {
        HStack(spacing: PaneHeaderMetrics.breadcrumbGap) {
            folderIconView
                .anatomyPart("pane.header.icon")
            breadcrumbSegmentText(first)
            breadcrumbChevron
            breadcrumbSegmentText("…")
            breadcrumbChevron
            breadcrumbSegmentText(last)
            breadcrumbChevron
            fileLeafView(identity: identity, icon: icon, truncate: false, tagIcon: false)
        }
    }

    @ViewBuilder
    private func tightBreadcrumbRow(
        lastFolder: String,
        identity: GUIFileIdentity,
        icon: GUIFileIcon?
    ) -> some View {
        HStack(spacing: PaneHeaderMetrics.breadcrumbGap) {
            breadcrumbSegmentText("…")
            breadcrumbChevron
            folderIconView
                .anatomyPart("pane.header.icon")
            breadcrumbSegmentText(lastFolder)
            breadcrumbChevron
            fileLeafView(identity: identity, icon: icon, truncate: false, tagIcon: false)
        }
    }

    @ViewBuilder
    private func fileLeafView(
        identity: GUIFileIdentity,
        icon: GUIFileIcon?,
        truncate: Bool,
        tagIcon: Bool
    ) -> some View {
        HStack(spacing: PaneHeaderMetrics.iconToTitleGap) {
            if tagIcon {
                fileIconView(icon: icon)
                    .anatomyPart("pane.header.icon")
            } else {
                fileIconView(icon: icon)
            }
            leafTitleText(identity.basename, truncate: truncate, truncationMode: .middle)
                .anatomyPart("pane.header.title", text: identity.basename, font: .emphasis)
            if identity.isModified {
                Circle()
                    .fill(focused ? theme.roleColor(.warning) : theme.roleColor(.textMuted))
                    .frame(width: PaneHeaderMetrics.modifiedDotSize, height: PaneHeaderMetrics.modifiedDotSize)
            }
        }
    }

    private var folderIconView: some View {
        Image(systemName: "folder")
            .font(.system(size: PaneHeaderMetrics.breadcrumbIconSize, weight: .regular))
            .foregroundStyle(theme.roleColor(.textMuted))
            .frame(width: PaneHeaderMetrics.iconSize, height: PaneHeaderMetrics.iconSize)
    }

    private var breadcrumbChevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: PaneHeaderMetrics.breadcrumbChevronSize, weight: .semibold))
            .foregroundStyle(theme.roleColor(.textMuted).opacity(PaneHeaderMetrics.breadcrumbChevronOpacity))
    }

    private func breadcrumbSegmentText(_ segment: String) -> some View {
        Text(segment)
            .font(.system(size: PaneHeaderMetrics.breadcrumbIconSize, weight: .regular))
            .foregroundStyle(theme.roleColor(.textMuted))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
    }

    private func leafTitleText(
        _ title: String,
        truncate: Bool,
        truncationMode: Text.TruncationMode
    ) -> some View {
        Text(title)
            .font(.system(size: Typography.Step.emphasis.rawValue, weight: focused ? .semibold : .regular))
            .foregroundStyle(focused ? theme.roleColor(.text) : theme.roleColor(.textMuted))
            .lineLimit(1)
            .truncationMode(truncationMode)
            .fixedSize(horizontal: !truncate, vertical: false)
    }

    @ViewBuilder
    private func fileIconView(icon: GUIFileIcon?) -> some View {
        if let icon, !icon.icon.isEmpty {
            let tint = focused && icon.color != 0
                ? theme.rgbColor(icon.color)
                : theme.roleColor(.textMuted)
            Text(icon.icon)
                .font(.custom("Symbols Nerd Font Mono", size: PaneHeaderMetrics.iconSize))
                .foregroundStyle(tint)
                .frame(width: PaneHeaderMetrics.iconSize, height: PaneHeaderMetrics.iconSize)
        } else {
            Image(systemName: "doc.text")
                .font(.system(size: PaneHeaderMetrics.iconSize, weight: .regular))
                .foregroundStyle(theme.roleColor(.textMuted))
                .frame(width: PaneHeaderMetrics.iconSize, height: PaneHeaderMetrics.iconSize)
        }
    }

    @ViewBuilder
    private func reviewSourceView(_ reviewSource: GUIReviewSource) -> some View {
        let tint = focused
            ? theme.roleColor(.minga)
            : theme.roleColor(.minga).opacity(PaneHeaderMetrics.unfocusedReviewOpacity)
        ViewThatFits(in: .horizontal) {
            Text("change \(reviewSource.ordinal) of \(reviewSource.total)")
                .font(.system(size: PaneHeaderMetrics.breadcrumbIconSize, weight: .medium))
                .foregroundStyle(tint)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Text("\(reviewSource.ordinal)/\(reviewSource.total)")
                .font(.system(size: PaneHeaderMetrics.breadcrumbIconSize, weight: .medium))
                .foregroundStyle(tint)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    // MARK: - Session Header

    @ViewBuilder
    private func agentContent(status: AgentStatus, title: String, elapsed: String?) -> some View {
        let spineState = status.spineState
        HStack(spacing: PaneHeaderMetrics.iconToTitleGap) {
            Group {
                if let spineState {
                    StateMark(state: spineState)
                        .frame(width: PaneHeaderMetrics.iconSize, height: PaneHeaderMetrics.iconSize)
                } else {
                    Image(systemName: "cpu")
                        .font(.system(size: PaneHeaderMetrics.iconSize, weight: .regular))
                        .foregroundStyle(focused ? theme.roleColor(.minga) : theme.roleColor(.textMuted))
                        .frame(width: PaneHeaderMetrics.iconSize, height: PaneHeaderMetrics.iconSize)
                }
            }
            .anatomyPart("pane.header.icon")

            if title.isEmpty {
                leafTitleText("New agent", truncate: true, truncationMode: .tail)
                    .anatomyPart("pane.header.title", text: "New agent", font: .emphasis)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: PaneHeaderMetrics.breadcrumbGap) {
                        breadcrumbSegmentText("Session")
                        breadcrumbChevron
                        leafTitleText(title, truncate: false, truncationMode: .tail)
                            .anatomyPart("pane.header.title", text: title, font: .emphasis)
                    }
                    leafTitleText(title, truncate: true, truncationMode: .tail)
                        .anatomyPart("pane.header.title", text: title, font: .emphasis)
                }
            }

            Spacer(minLength: 0)
            if let elapsed {
                Text(elapsed)
                    .font(Typography.font(.body, design: .monospaced))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .lineLimit(1)
                    .fixedSize()
                    .anatomyPart("conversation.sessionElapsed", text: elapsed, font: .body, monospaced: true)
            }
        }
    }

    private static let secondsPerMinute: TimeInterval = 60

    static func sessionElapsedLabel(startedAt: Date, now: Date) -> String {
        let minutes = Int(max(0, now.timeIntervalSince(startedAt)) / secondsPerMinute)
        return "\(minutes) min"
    }

    private func accessibilityValue(elapsed: String?) -> String {
        if let elapsed {
            return focused ? "Active pane, \(elapsed) elapsed" : "\(elapsed) elapsed"
        }
        return focused ? "Active pane" : ""
    }

    private var accessibilityLabel: String {
        switch kind {
        case let .file(identity, _, reviewSource):
            var parts = [identity.basename]
            if !identity.displayDirectory.isEmpty {
                parts.append(identity.displayDirectory)
            } else if !identity.qualifier.isEmpty {
                parts.append(identity.qualifier)
            }
            if identity.isModified {
                parts.append("unsaved changes")
            }
            if let reviewSource {
                parts.append("change \(reviewSource.ordinal) of \(reviewSource.total)")
            }
            return parts.joined(separator: ", ")
        case let .agent(_, title, _):
            return title.isEmpty ? "New agent" : "Session, \(title)"
        }
    }

    private var switchTooltip: String {
        switch kind {
        case .file:
            return "Switch file · SPC ,"
        case .agent:
            return "Sessions · SPC a l"
        }
    }

    /// Splits a file's display directory into breadcrumb folder segments, falling back to `qualifier`.
    nonisolated public static func fileFolderSegments(for identity: GUIFileIdentity) -> [String] {
        let dirSegments = identity.displayDirectory
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        if !dirSegments.isEmpty {
            return dirSegments
        }
        let qualifier = identity.qualifier.trimmingCharacters(in: .whitespacesAndNewlines)
        return qualifier.isEmpty ? [] : [qualifier]
    }
}

private struct OptionalHelpModifier: ViewModifier {
    let text: String?

    func body(content: Content) -> some View {
        if let text {
            content.help(text)
        } else {
            content
        }
    }
}

/// Xcode-style progressive path-then-file breadcrumb (`[folder] seg › … › [doc] leaf`) reused across
/// Guided Review Tour stops and the composer Changes popover so the filename always follows its path.
public struct XcodePathBreadcrumbView: View {
    public let path: String
    public let emphasized: Bool
    public let fontStep: Typography.Step

    @Environment(\.themeColors) private var theme

    public init(path: String, emphasized: Bool = true, fontStep: Typography.Step = .body) {
        self.path = path
        self.emphasized = emphasized
        self.fontStep = fontStep
    }

    public var body: some View {
        let components = Self.splitPath(path)
        let folders = components.folders
        let leaf = components.leaf

        ViewThatFits(in: .horizontal) {
            if !folders.isEmpty {
                breadcrumbRow(folders: folders, leaf: leaf, truncateLeaf: false)
            }
            if folders.count >= 3 {
                compressedMiddleRow(first: folders[0], last: folders[folders.count - 1], leaf: leaf)
            }
            if folders.count >= 2 {
                tightParentRow(lastFolder: folders[folders.count - 1], leaf: leaf)
            }
            leafView(leaf: leaf, truncate: true)
        }
        .accessibilityLabel(path)
    }

    private func breadcrumbRow(folders: [String], leaf: String, truncateLeaf: Bool) -> some View {
        HStack(spacing: PaneHeaderMetrics.breadcrumbGap) {
            folderIcon
            ForEach(Array(folders.enumerated()), id: \.offset) { index, segment in
                if index > 0 {
                    chevronIcon
                }
                segmentLabel(segment)
            }
            chevronIcon
            leafView(leaf: leaf, truncate: truncateLeaf)
        }
    }

    private func compressedMiddleRow(first: String, last: String, leaf: String) -> some View {
        HStack(spacing: PaneHeaderMetrics.breadcrumbGap) {
            folderIcon
            segmentLabel(first)
            chevronIcon
            segmentLabel("…")
            chevronIcon
            segmentLabel(last)
            chevronIcon
            leafView(leaf: leaf, truncate: false)
        }
    }

    private func tightParentRow(lastFolder: String, leaf: String) -> some View {
        HStack(spacing: PaneHeaderMetrics.breadcrumbGap) {
            segmentLabel("…")
            chevronIcon
            folderIcon
            segmentLabel(lastFolder)
            chevronIcon
            leafView(leaf: leaf, truncate: false)
        }
    }

    private func leafView(leaf: String, truncate: Bool) -> some View {
        HStack(spacing: Spacing.xs) {
            Image(systemName: "doc.text")
                .font(Typography.font(.small, weight: .regular))
                .foregroundStyle(theme.roleColor(.textMuted))
                .accessibilityHidden(true)
            Text(leaf)
                .font(Typography.font(fontStep, weight: emphasized ? .semibold : .regular))
                .foregroundStyle(emphasized ? theme.roleColor(.text) : theme.roleColor(.textMuted))
                .lineLimit(1)
                .truncationMode(.middle)
                .fixedSize(horizontal: !truncate, vertical: false)
        }
    }

    private var folderIcon: some View {
        Image(systemName: "folder")
            .font(Typography.font(.small, weight: .regular))
            .foregroundStyle(theme.roleColor(.textMuted))
            .accessibilityHidden(true)
    }

    private var chevronIcon: some View {
        Image(systemName: "chevron.right")
            .font(Typography.font(.caption, weight: .semibold))
            .foregroundStyle(theme.roleColor(.textMuted).opacity(PaneHeaderMetrics.breadcrumbChevronOpacity))
            .accessibilityHidden(true)
    }

    private func segmentLabel(_ segment: String) -> some View {
        Text(segment)
            .font(Typography.font(.small, weight: .regular))
            .foregroundStyle(theme.roleColor(.textMuted))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
    }

    nonisolated public static func splitPath(_ path: String) -> (folders: [String], leaf: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ([], "") }
        if let colonIndex = trimmed.firstIndex(of: ":"),
           !trimmed[..<colonIndex].contains("/") {
            let worktree = String(trimmed[..<colonIndex])
            let rest = String(trimmed[trimmed.index(after: colonIndex)...])
            let parts = rest.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            guard let leaf = parts.last else { return ([], trimmed) }
            return ([worktree] + Array(parts.dropLast()), leaf)
        }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let leaf = parts.last else { return ([], trimmed) }
        return (Array(parts.dropLast()), leaf)
    }
}
