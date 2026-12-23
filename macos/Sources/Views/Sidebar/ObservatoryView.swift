import SwiftUI
import MingaProtocol

/// Native sidebar for observing the live BEAM supervision tree.
public struct ObservatoryView: View {
    public enum Action: Equatable, Sendable {
        case inspect(pid: String)
    }

    public init(state: ObservatoryState, sendAction: ViewActionHandler<Action>?) {
        self.state = state
        self.sendAction = sendAction
    }
    public let state: ObservatoryState
    @Environment(\.themeColors) private var theme

    public let sendAction: ViewActionHandler<Action>?

    @State private var expandedNodeIds: Set<String> = []
    @State private var selectedNodeId: String?
    @State private var hasInitializedExpansion = false

    public var body: some View {
        VStack(spacing: 0) {
            header

            treeList
        }
        .background(theme.treeBg)
        .focusable(false)
        .focusEffectDisabled()
        .onAppear(perform: reconcileLocalState)
        .onChange(of: state.nodes) { _, _ in reconcileLocalState() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            HStack {
                Text("BEAM Observatory")
                    .font(Typography.font(.emphasis, weight: .semibold))
                    .foregroundStyle(theme.treeFg)
                Spacer()
                Text("\(state.processCount)")
                    .font(Typography.font(.body, weight: .medium).monospacedDigit())
                    .foregroundStyle(theme.treeMutedFg)
                    .padding(.horizontal, Spacing.sm)
                    .padding(.vertical, Spacing.pixel)
                    .background(theme.treeFg.opacity(0.06), in: Capsule())
            }

            Label(formatBytes(state.totalMemory), systemImage: "memorychip")
                .font(Typography.font(.body))
                .foregroundStyle(theme.treeMutedFg)
        }
        .padding(.horizontal, Spacing.lg)
        .padding(.vertical, Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.treeFg.opacity(0.045))
    }

    private var treeList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Spacing.hairline) {
                ForEach(visibleTreeNodes()) { node in
                    row(node)
                }
            }
            .padding(.vertical, Spacing.sm)
            .modernOverlayScrollbars()
        }
        .focusable(false)
        .focusEffectDisabled()
    }

    private func row(_ node: ObservatoryNode) -> some View {
        HStack(spacing: Spacing.sm) {
            Button {
                activateRow(node)
            } label: {
                rowMainContent(node)
            }
            .buttonStyle(.plain)
            .focusable(false)
            .focusEffectDisabled()
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                selectedNodeId = node.id
                sendAction?(.inspect(pid: node.pid))
            } label: {
                Image(systemName: "info.circle")
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.treeMutedFg)
                    .frame(width: 20, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .focusEffectDisabled()
        }
        // 12pt per depth level (down from 14) keeps deep nodes from starving
        // the name column; the right-side memory/sparkline cluster is tightened
        // in rowMainContent for the same reason.
        .padding(.leading, CGFloat(node.depth) * Spacing.lg + Spacing.lg)
        .padding(.trailing, Spacing.lg)
        .padding(.vertical, Spacing.sm)
        .background(selectedNodeId == node.id ? theme.treeSelectionBg.opacity(0.55) : Color.clear, in: RoundedRectangle(cornerRadius: Radius.sm))
    }

    private func rowMainContent(_ node: ObservatoryNode) -> some View {
        HStack(spacing: Spacing.xs) {
            if node.isSupervisor {
                Image(systemName: disclosureIcon(node))
                    .font(Typography.font(.caption, weight: .semibold))
                    .frame(width: 14)
                    .foregroundStyle(theme.treeMutedFg)
            } else {
                Color.clear.frame(width: 14).allowsHitTesting(false)
            }

            Image(systemName: node.processClass.icon)
                .font(Typography.font(.body))
                .foregroundStyle(classColor(node))
                .frame(width: 16)

            VStack(alignment: .leading, spacing: Spacing.hairline) {
                HStack(spacing: Spacing.xs) {
                    Circle()
                        .fill(statusColor(node))
                        .frame(width: 6, height: 6)
                    Text(shortName(node.name))
                        .font(Typography.font(.emphasis, weight: .medium))
                        .lineLimit(1)
                        .foregroundStyle(theme.treeFg)
                }
                Text("\(node.processClass.label) · \(node.pid)")
                    .font(Typography.font(.body).monospacedDigit())
                    .lineLimit(1)
                    .foregroundStyle(theme.treeMutedFg)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(formatBytes(UInt64(node.memory)))
                .font(Typography.font(.body).monospacedDigit())
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(theme.treeMutedFg)
                .padding(.horizontal, Spacing.xs)
                .padding(.vertical, Spacing.pixel)
                .background(theme.treeSelectionBg.opacity(0.35), in: Capsule())

            SparklineView(data: node.sparkline, color: statusColor(node))
                .frame(width: 32, height: 14)
        }
        .contentShape(Rectangle())
    }

    private func disclosureIcon(_ node: ObservatoryNode) -> String {
        expandedNodeIds.contains(node.id) ? "chevron.down" : "chevron.right"
    }

    private func statusColor(_ node: ObservatoryNode) -> Color {
        if node.messageQueueLen == 0 { return theme.gitAddedFg }
        if node.messageQueueLen <= 10 { return theme.gutterWarningFg }
        return theme.gutterErrorFg
    }

    private func classColor(_ node: ObservatoryNode) -> Color {
        switch node.processClass {
        case .supervisor: return theme.treeDirFg
        case .buffer: return theme.gutterInfoFg
        case .agentSession: return theme.accent
        case .lsp: return theme.gitModifiedFg
        case .service: return theme.treeSecondaryFg
        case .worker: return theme.treeMutedFg
        }
    }

    private func shortName(_ name: String) -> String {
        name.replacingOccurrences(of: "Elixir.", with: "")
    }

    private func reconcileLocalState() {
        let nodeIds = Set(state.nodes.map(\.id))
        expandedNodeIds = expandedNodeIds.intersection(nodeIds)
        if !hasInitializedExpansion {
            expandedNodeIds = Set(state.nodes.filter(\.isSupervisor).map(\.id))
            hasInitializedExpansion = true
        }
        if let selectedNodeId, !nodeIds.contains(selectedNodeId) {
            self.selectedNodeId = nil
        }
        if state.nodes.isEmpty {
            hasInitializedExpansion = false
        }
    }

    private func activateRow(_ node: ObservatoryNode) {
        selectedNodeId = node.id
        dismissInspection()
        if node.isSupervisor {
            toggleExpanded(node.id)
        }
    }

    private func dismissInspection() {
        sendAction?(.inspect(pid: ""))
    }

    private func toggleExpanded(_ id: String) {
        if expandedNodeIds.contains(id) {
            expandedNodeIds.remove(id)
        } else {
            expandedNodeIds.insert(id)
        }
    }

    private func visibleTreeNodes() -> [ObservatoryNode] {
        state.nodes.filter { node in ancestorsExpanded(node) }
    }

    private func ancestorsExpanded(_ node: ObservatoryNode) -> Bool {
        var parent = node.parentPid
        while !parent.isEmpty {
            guard expandedNodeIds.contains(parent) else { return false }
            parent = state.nodes.first(where: { $0.id == parent })?.parentPid ?? ""
        }
        return true
    }

    private func formatBytes(_ bytes: UInt64) -> String {
        if bytes >= 1_048_576 { return String(format: "%.1f MB", Double(bytes) / 1_048_576.0) }
        if bytes >= 1024 { return String(format: "%.1f KB", Double(bytes) / 1024.0) }
        return "\(bytes) B"
    }
}

#Preview {
    let state = ObservatoryState()
    state.update(visible: true, rawNodes: [
        Wire.ObservatoryNode(pid: "<0.1.0>", parentPid: "", name: "Minga.Supervisor", processClass: 0, depth: 0, memory: 125_000, messageQueueLen: 0, reductions: 42, sparkline: [0, 0.2, 0.1]),
        Wire.ObservatoryNode(pid: "<0.2.0>", parentPid: "<0.1.0>", name: "Minga.Buffer.Process", processClass: 1, depth: 1, memory: 42_000, messageQueueLen: 2, reductions: 1024, sparkline: [0, 0.4, 0.2])
    ])
    return ObservatoryView(state: state, sendAction: { _ in })
        .environment(\.themeColors, ThemeColors())
}
