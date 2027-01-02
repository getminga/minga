/// Anchored MCP status popover (`gui_popover_card`, `0xBC`, `surface_id = 132`, `chrome_anchor = modeline_mcp`).
///
/// Renders header and footer bands on `surface_bar` and body content on `surface` so semantic roles stay legible across AstroDark, Catppuccin Frappé, and Catppuccin Latte without a clipping inner border.

import MingaProtocol
import SwiftUI

public struct MCPStatusPopoverView: View {
    public let card: Wire.PopoverCard
    public let onAction: (String) -> Void

    public init(card: Wire.PopoverCard, onAction: @escaping (String) -> Void) {
        self.card = card
        self.onAction = onAction
    }

    @Environment(\.themeColors) private var theme

    private var isControl: Bool {
        card.blocks.contains { $0.kind == .paragraph && $0.tone == .warning }
    }

    private var footerActions: [Wire.PopoverAction] {
        card.actions.filter { $0.actionID != "dismiss" }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBand
            Rectangle()
                .fill(theme.roleColor(.border).opacity(MCPPopoverMetrics.dividerOpacity))
                .frame(height: Spacing.pixel)
            bodyContent
            if !footerActions.isEmpty {
                Rectangle()
                    .fill(theme.roleColor(.border).opacity(MCPPopoverMetrics.dividerOpacity))
                    .frame(height: Spacing.pixel)
                footerBand
            }
        }
        .frame(width: MCPPopoverMetrics.width, alignment: .leading)
        .background(theme.roleColor(.surface))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("mcp-status-popover")
        .anatomyPart("popover.mcp", text: card.title)
    }

    private var headerBand: some View {
        HStack(spacing: Spacing.md) {
            Text(card.title.isEmpty ? "MCP Server" : card.title)
                .font(Typography.font(.title, weight: .semibold))
                .foregroundStyle(theme.roleColor(.text))
                .lineLimit(1)
            Spacer(minLength: Spacing.sm)
            if !card.badge.isEmpty {
                let badgeColor = isControl ? theme.roleColor(.warning) : theme.roleColor(.done)
                Text(card.badge)
                    .font(Typography.font(.small, weight: .semibold))
                    .foregroundStyle(badgeColor)
                    .padding(.horizontal, Spacing.md)
                    .frame(height: MCPPopoverMetrics.badgeHeight)
                    .background(
                        RoundedRectangle(cornerRadius: MCPPopoverMetrics.badgeRadius)
                            .fill(badgeColor.opacity(MCPPopoverMetrics.badgeWashOpacity))
                    )
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, MCPPopoverMetrics.bodyPaddingH)
        .frame(height: MCPPopoverMetrics.bandHeight)
        .background(theme.roleColor(.surfaceBar))
    }

    private var bodyContent: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            ForEach(Array(card.blocks.enumerated()), id: \.offset) { _, block in
                switch block.kind {
                case .paragraph:
                    Text(block.text)
                        .font(Typography.font(.body, weight: block.tone == .warning ? .medium : .regular))
                        .foregroundStyle(block.tone == .warning ? theme.roleColor(.warning) : theme.roleColor(.text))
                        .fixedSize(horizontal: false, vertical: true)
                case .keyValue:
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.lg) {
                        Text(block.label)
                            .font(Typography.font(.body))
                            .foregroundStyle(theme.roleColor(.textMuted))
                            .fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: Spacing.sm)
                        Text(block.text)
                            .font(Typography.font(.body))
                            .foregroundStyle(theme.roleColor(.text))
                            .multilineTextAlignment(.trailing)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                default:
                    EmptyView()
                }
            }
        }
        .padding(.horizontal, MCPPopoverMetrics.bodyPaddingH)
        .padding(.vertical, MCPPopoverMetrics.bodyPaddingV)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.roleColor(.surface))
    }

    private var footerBand: some View {
        HStack(spacing: Spacing.md) {
            ForEach(Array(footerActions.enumerated()), id: \.offset) { index, action in
                if index == footerActions.count - 1 && footerActions.count > 1 {
                    Spacer(minLength: Spacing.sm)
                }
                MCPPopoverActionButton(action: action) {
                    onAction(action.actionID)
                }
            }
        }
        .padding(.horizontal, MCPPopoverMetrics.bodyPaddingH)
        .frame(height: MCPPopoverMetrics.bandHeight)
        .background(theme.roleColor(.surfaceBar))
    }
}

private struct MCPPopoverActionButton: View {
    let action: Wire.PopoverAction
    let perform: () -> Void

    @Environment(\.themeColors) private var theme
    @State private var isHovered = false

    var body: some View {
        Button(action: perform) {
            HStack(spacing: Spacing.md) {
                Text(action.label)
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.roleColor(.text))
                if !action.key.isEmpty {
                    Text(action.key)
                        .font(Typography.font(.small, design: .monospaced))
                        .foregroundStyle(theme.roleColor(.textMuted))
                }
            }
            .padding(.horizontal, Spacing.md)
            .frame(height: MCPPopoverMetrics.actionHeight)
            .background(
                RoundedRectangle(cornerRadius: Radius.md)
                    .fill(theme.roleColor(.text).opacity(isHovered ? MCPPopoverMetrics.buttonHoverFillOpacity : MCPPopoverMetrics.buttonFillOpacity))
            )
            .overlay(
                RoundedRectangle(cornerRadius: Radius.md)
                    .strokeBorder(theme.roleColor(.border).opacity(MCPPopoverMetrics.buttonBorderOpacity), lineWidth: Spacing.pixel)
            )
            .contentShape(RoundedRectangle(cornerRadius: Radius.md))
        }
        .buttonStyle(MCPPopoverPressedStyle())
        .onHover { isHovered = $0 }
        .accessibilityLabel(action.accessibilityLabel.isEmpty ? action.label : action.accessibilityLabel)
        .accessibilityIdentifier("mcp-popover-action-\(action.actionID)")
        .pointingHandCursor()
    }
}

private struct MCPPopoverPressedStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.8 : 1.0)
    }
}
