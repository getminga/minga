import MingaProtocol
import SwiftUI

/// Shared 32 pt chrome rail header rendered above split file and agent conversation panes (#5571, ADR-0009).
/// Single-pane windows show no header at all. When split, the focused pane lifts onto an `editorBg` (`surface`)
/// tab with 8 pt top corners, 4 pt top/side inset inside the recessed `surfaceBar` rail, and a seamless open
/// bottom edge into the pane body. Unfocused panes stay recessed in the rail with muted regular text and a
/// 1 pt bottom hairline divider.
public struct SplitPaneHeaderView: View {
    public enum Kind: Equatable, Sendable {
        case file(GUIFileIdentity, icon: GUIFileIcon?, reviewSource: GUIReviewSource?)
        case agent(status: AgentStatus, title: String)
    }

    public let kind: Kind
    public let focused: Bool
    public let hasTopHorizontalDivider: Bool
    public let accessibilityID: String
    public let onFocus: (() -> Void)?

    @Environment(\.themeColors) private var theme

    private let nerdFont = "Symbols Nerd Font Mono"

    public init(
        kind: Kind,
        focused: Bool,
        hasTopHorizontalDivider: Bool = false,
        accessibilityID: String = "split-pane-header",
        onFocus: (() -> Void)? = nil
    ) {
        self.kind = kind
        self.focused = focused
        self.hasTopHorizontalDivider = hasTopHorizontalDivider
        self.accessibilityID = accessibilityID
        self.onFocus = onFocus
    }

    public var body: some View {
        ZStack(alignment: .topLeading) {
            visualRail
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            interactiveSurface
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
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

    private var visualRail: some View {
        ZStack(alignment: .bottomLeading) {
            theme.roleColor(.surfaceBar)

            if focused {
                tabBackground
            } else {
                Rectangle()
                    .fill(theme.roleColor(.border).opacity(PaneHeaderMetrics.unfocusedHairlineOpacity))
                    .frame(height: PaneHeaderMetrics.hairlineHeight)
            }

            contentRow
                .padding(.top, focused ? PaneHeaderMetrics.tabOuterInset : 0)
                .padding(.horizontal, PaneHeaderMetrics.railPaddingH)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
    }

    private var tabBackground: some View {
        UnevenRoundedRectangle(
            topLeadingRadius: PaneHeaderMetrics.tabCornerRadius,
            bottomLeadingRadius: 0,
            bottomTrailingRadius: 0,
            topTrailingRadius: PaneHeaderMetrics.tabCornerRadius,
            style: .continuous
        )
        .fill(theme.roleColor(.surface))
        .padding(.top, PaneHeaderMetrics.tabOuterInset)
        .padding(.horizontal, PaneHeaderMetrics.tabOuterInset)
    }

    private var contentRow: some View {
        HStack(spacing: PaneHeaderMetrics.iconToTitleGap) {
            leadingIcon
                .frame(width: PaneHeaderMetrics.iconSlotSize, height: PaneHeaderMetrics.iconSlotSize)
                .anatomyPart("pane.header.icon")

            primaryTitle

            if case .file(let identity, _, _) = kind, identity.isModified {
                Circle()
                    .fill(theme.roleColor(focused ? .warning : .textMuted))
                    .frame(width: PaneHeaderMetrics.modifiedDotSize, height: PaneHeaderMetrics.modifiedDotSize)
            }

            secondaryContext

            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var leadingIcon: some View {
        switch kind {
        case .file(_, let icon, _):
            if let icon, !icon.icon.isEmpty {
                Text(icon.icon)
                    .font(.custom(nerdFont, size: PaneHeaderMetrics.iconSize))
                    .foregroundStyle(focused ? rgbColor(icon.color) : theme.roleColor(.textMuted))
                    .lineLimit(1)
            } else {
                Image(systemName: "doc.text")
                    .font(.system(size: PaneHeaderMetrics.iconSize, weight: .regular))
                    .foregroundStyle(theme.roleColor(focused ? .text : .textMuted))
            }

        case .agent(let status, _):
            if let spineState = status.spineState {
                StateMark(state: spineState)
                    .frame(width: PaneHeaderMetrics.iconSize, height: PaneHeaderMetrics.iconSize)
            } else {
                Image(systemName: "sparkles")
                    .font(.system(size: PaneHeaderMetrics.iconSize, weight: .regular))
                    .foregroundStyle(theme.roleColor(focused ? .minga : .textMuted))
            }
        }
    }

    private var primaryTitle: some View {
        Text(primaryLabelText)
            .font(Typography.font(.emphasis, weight: focused ? .semibold : .regular))
            .foregroundStyle(theme.roleColor(focused ? .text : .textMuted))
            .lineLimit(1)
            .truncationMode(.tail)
            .layoutPriority(1)
            .anatomyPart("pane.header.title")
    }

    @ViewBuilder
    private var secondaryContext: some View {
        switch kind {
        case .file(let identity, _, let reviewSource):
            HStack(spacing: PaneHeaderMetrics.secondaryToMetaGap) {
                if !identity.displayDirectory.isEmpty || !identity.qualifier.isEmpty {
                    fileDirectoryView(identity: identity, hasReviewSource: reviewSource != nil)
                        .font(Typography.font(.body))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                if let reviewSource {
                    reviewSourceView(reviewSource)
                        .font(Typography.font(.body))
                        .foregroundStyle(
                            focused
                                ? theme.roleColor(.minga)
                                : theme.roleColor(.minga).opacity(PaneHeaderMetrics.unfocusedReviewOpacity)
                        )
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .padding(.leading, PaneHeaderMetrics.secondaryToMetaGap)
            .anatomyPart("pane.header.meta")

        case .agent(_, let title):
            if !title.isEmpty {
                Text(title)
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(title)
                    .padding(.leading, PaneHeaderMetrics.secondaryToMetaGap)
                    .anatomyPart("pane.header.meta")
            }
        }
    }

    @ViewBuilder
    private func fileDirectoryView(identity: GUIFileIdentity, hasReviewSource: Bool) -> some View {
        let primary = identity.displayDirectory
        let qualifier = identity.qualifier
        if hasReviewSource {
            ViewThatFits(in: .horizontal) {
                if !primary.isEmpty {
                    Text(primary).fixedSize()
                }
                if !qualifier.isEmpty && qualifier != primary {
                    Text(qualifier).fixedSize()
                }
                EmptyView()
            }
        } else if !qualifier.isEmpty && qualifier != primary && !primary.isEmpty {
            ViewThatFits(in: .horizontal) {
                Text(primary).fixedSize()
                Text(qualifier).fixedSize()
                Text(qualifier)
            }
        } else {
            Text(primary.isEmpty ? qualifier : primary)
        }
    }

    private func reviewSourceView(_ source: GUIReviewSource) -> some View {
        ViewThatFits(in: .horizontal) {
            Text("change \(source.ordinal) of \(source.total)")
            Text("\(source.ordinal)/\(source.total)")
        }
    }

    private var interactiveSurface: some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture {
                onFocus?()
            }
            .padding(.top, hasTopHorizontalDivider ? PaneHeaderMetrics.dividerTopClearance : 0)
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(accessibilityLabelText)
            .accessibilityValue(focused ? "Active pane" : "")
            .accessibilityIdentifier(accessibilityID)
    }

    private var primaryLabelText: String {
        switch kind {
        case .file(let identity, _, _): return identity.basename
        case .agent: return "Minga"
        }
    }

    private var accessibilityLabelText: String {
        switch kind {
        case .file(let identity, _, _):
            return identity.isModified ? "\(identity.accessibilityName), unsaved changes" : identity.accessibilityName
        case .agent(_, let title):
            return title.isEmpty ? "Minga" : "Minga, \(title)"
        }
    }

    private func rgbColor(_ rgb: UInt32) -> Color {
        Color(
            red: Double((rgb >> 16) & 0xFF) / 255.0,
            green: Double((rgb >> 8) & 0xFF) / 255.0,
            blue: Double(rgb & 0xFF) / 255.0
        )
    }
}
