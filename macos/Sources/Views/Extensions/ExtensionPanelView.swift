import SwiftUI
import MingaProtocol

/// Renders an extension panel's structured content blocks with native SwiftUI widgets.
public struct ExtensionPanelView: View {
    public init(panel: Wire.ExtensionPanelEntry) {
        self.panel = panel
    }
    public let panel: Wire.ExtensionPanelEntry
    @Environment(\.themeColors) private var theme

    public var body: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            if !panel.title.isEmpty {
                Text(panel.title)
                    .font(Typography.font(.emphasis, weight: .semibold))
                    .foregroundStyle(theme.treeFg)
                    .padding(.bottom, Spacing.xs)
            }

            ForEach(Array(panel.blocks.enumerated()), id: \.offset) { _, block in
                contentBlockView(block)
            }
        }
        .padding(Spacing.lg)
    }

    @ViewBuilder
    private func contentBlockView(_ block: Wire.PanelContentBlock) -> some View {
        switch block {
        case .text(let text):
            Text(text)
                .font(Typography.font(.emphasis, design: .monospaced))
                .foregroundStyle(theme.treeFg)

        case .styledText(let runs):
            HStack(spacing: 0) {
                ForEach(Array(runs.enumerated()), id: \.offset) { _, run in
                    Text(run.text)
                        .foregroundStyle(Color(
                            red: Double(run.r) / 255.0,
                            green: Double(run.g) / 255.0,
                            blue: Double(run.b) / 255.0
                        ))
                        .bold(run.bold)
                        .italic(run.italic)
                }
            }
            .font(Typography.font(.emphasis, design: .monospaced))

        case .table(let columns, let rows, let selected):
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 0) {
                    ForEach(columns, id: \.self) { col in
                        Text(col)
                            .font(Typography.font(.body, weight: .semibold))
                            .foregroundStyle(theme.treeSecondaryFg)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, Spacing.xs)
                            .padding(.horizontal, Spacing.sm)
                    }
                }
                .background(theme.treeFg.opacity(0.06))

                ForEach(Array(rows.enumerated()), id: \.offset) { rowIdx, row in
                    HStack(spacing: 0) {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                            Text(cell)
                                .font(Typography.font(.emphasis, design: .monospaced))
                                .foregroundStyle(theme.treeFg)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, Spacing.xs)
                                .padding(.horizontal, Spacing.sm)
                        }
                    }
                    .background(rowIdx == Int(selected) ? theme.accent.opacity(0.15) : Color.clear)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: Radius.md))
            .overlay(RoundedRectangle(cornerRadius: Radius.md).stroke(theme.treeSeparatorFg.opacity(0.45), lineWidth: Spacing.pixel))

        case .keyValue(let pairs):
            VStack(alignment: .leading, spacing: Spacing.xs) {
                ForEach(Array(pairs.enumerated()), id: \.offset) { _, pair in
                    HStack {
                        Text(pair.key)
                            .font(Typography.font(.body, weight: .medium))
                            .foregroundStyle(theme.treeMutedFg)
                        Spacer()
                        Text(pair.value)
                            .font(Typography.font(.emphasis, design: .monospaced))
                            .foregroundStyle(theme.treeFg)
                    }
                }
            }

        case .separator:
            Rectangle()
                .fill(theme.treeSeparatorFg.opacity(0.4))
                .frame(height: Spacing.pixel)

        case .progress(let label, let percent):
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(label)
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.treeSecondaryFg)
                ProgressView(value: Double(percent))
                    .tint(theme.accent)
            }

        case .tree(let nodes):
            VStack(alignment: .leading, spacing: Spacing.hairline) {
                ForEach(Array(nodes.enumerated()), id: \.offset) { _, node in
                    treeNodeView(node, depth: 0)
                }
            }

        case .unknown:
            EmptyView()
        }
    }

    private func treeNodeView(_ node: Wire.PanelTreeNode, depth: Int) -> AnyView {
        AnyView(VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Spacing.xs) {
                if !node.children.isEmpty {
                    Image(systemName: node.expanded ? "chevron.down" : "chevron.right")
                        .font(Typography.font(.micro))
                        .foregroundStyle(theme.treeMutedFg)
                }

                Text(node.label)
                    .font(Typography.font(.emphasis, design: .monospaced))
                    .foregroundStyle(theme.treeFg)
            }
            .padding(.leading, CGFloat(depth) * Spacing.xl)

            if node.expanded {
                ForEach(Array(node.children.enumerated()), id: \.offset) { _, child in
                    treeNodeView(child, depth: depth + 1)
                }
            }
        })
    }
}
