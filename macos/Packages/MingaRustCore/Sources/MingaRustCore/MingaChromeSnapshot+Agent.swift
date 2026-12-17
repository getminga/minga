import CMingaMacosCore
import Foundation

// The agent-workflow surfaces of a chrome snapshot: the tasks drawer (0xAC), task review (0xB6), the agent queue (0xAE), agent help (0xAB) and the surface layout (0xA4).
//
// Each property copies the committed command out of the snapshot into Swift values through the core's indexed child accessors, and is `nil` while the surface is hidden or no frame since the last keyframe sent it. `hasSame…(as:)` says whether this snapshot holds the very command `previous` holds, so no frame between them sent it again; the shell applies a surface only when it does not. Task review splits its metadata (`taskReview`) from its nodes (`taskReviewNodes`), and `hasSameTaskReviewNodes(as:)` says whether both hold the nodes of the very same command, so the shell reads the nodes only when a frame sent new ones. `nil` for `previous` stands for the empty chrome before any frame.

extension MingaChromeSnapshot {
    private func emptyList(
        _ read: (OpaquePointer?, UnsafeMutablePointer<CMingaMacosCore.MingaEmptyList>) -> Bool,
        action: (OpaquePointer?, Int, UnsafeMutablePointer<CMingaMacosCore.MingaEmptyListAction>) -> Bool
    ) -> MingaEmptyList? {
        var raw = CMingaMacosCore.MingaEmptyList()
        guard read(handle, &raw) else { return nil }
        let actions = (0..<raw.action_count).compactMap { index -> MingaEmptyListAction? in
            var item = CMingaMacosCore.MingaEmptyListAction()
            guard action(handle, index, &item) else { return nil }
            return MingaEmptyListAction(id: MingaText.string(item.id), key: MingaText.string(item.key), label: MingaText.string(item.label))
        }
        return MingaEmptyList(
            glyph: MingaText.string(raw.glyph), title: MingaText.string(raw.title),
            why: MingaText.string(raw.why), selected: raw.selected, actions: actions
        )
    }

    // MARK: Tasks drawer

    /// The open tasks drawer, or `nil` while it is hidden.
    public var tasksDrawer: MingaTasksDrawer? {
        var raw = CMingaMacosCore.MingaTasksDrawer()
        guard minga_chrome_snapshot_tasks_drawer(handle, &raw) else { return nil }
        func hint(_ h: CMingaMacosCore.MingaTasksDrawerHint) -> MingaTasksDrawerHint {
            MingaTasksDrawerHint(key: MingaText.string(h.key), label: MingaText.string(h.label))
        }
        func line(_ l: CMingaMacosCore.MingaTasksDrawerLine) -> MingaTasksDrawerLine {
            MingaTasksDrawerLine(text: MingaText.string(l.text), number: l.number)
        }
        let counts = (0..<raw.count_count).compactMap { index -> MingaTasksDrawerCount? in
            var count = CMingaMacosCore.MingaTasksDrawerCount()
            guard minga_chrome_snapshot_tasks_drawer_count(handle, index, &count) else { return nil }
            return MingaTasksDrawerCount(state: count.state, count: count.count)
        }
        let hints = (0..<raw.hint_count).compactMap { index -> MingaTasksDrawerHint? in
            var h = CMingaMacosCore.MingaTasksDrawerHint()
            guard minga_chrome_snapshot_tasks_drawer_hint(handle, index, &h) else { return nil }
            return hint(h)
        }
        let rows = (0..<raw.row_count).compactMap { index -> MingaTasksDrawerRow? in
            var row = CMingaMacosCore.MingaTasksDrawerRow()
            guard minga_chrome_snapshot_tasks_drawer_row(handle, index, &row) else { return nil }
            let detail = (0..<row.detail_count).compactMap { item -> MingaTasksDrawerLine? in
                var l = CMingaMacosCore.MingaTasksDrawerLine()
                guard minga_chrome_snapshot_tasks_drawer_row_detail(handle, index, item, &l) else { return nil }
                return line(l)
            }
            let actions = (0..<row.action_count).compactMap { item -> MingaTasksDrawerHint? in
                var h = CMingaMacosCore.MingaTasksDrawerHint()
                guard minga_chrome_snapshot_tasks_drawer_row_action(handle, index, item, &h) else { return nil }
                return hint(h)
            }
            return MingaTasksDrawerRow(
                id: MingaText.string(row.id), depth: row.depth, flags: row.flags, state: row.state,
                title: MingaText.string(row.title), words: MingaText.string(row.words), age: MingaText.string(row.age),
                detail: detail, actions: actions, approvalOffer: row.approval_offer
            )
        }
        let viewLines = (0..<raw.view_line_count).compactMap { index -> MingaTasksDrawerLine? in
            var l = CMingaMacosCore.MingaTasksDrawerLine()
            guard minga_chrome_snapshot_tasks_drawer_view_line(handle, index, &l) else { return nil }
            return line(l)
        }
        return MingaTasksDrawer(
            focused: raw.focused, name: MingaText.string(raw.name), title: MingaText.string(raw.title),
            note: MingaText.string(raw.note), counts: counts, hints: hints, rows: rows, view: raw.view,
            viewTitle: MingaText.string(raw.view_title), viewLines: viewLines, viewOffset: raw.view_offset,
            prompt: MingaText.string(raw.prompt),
            empty: emptyList(minga_chrome_snapshot_tasks_drawer_empty, action: minga_chrome_snapshot_tasks_drawer_empty_action),
            keyOffer: raw.key_offer
        )
    }

    /// Whether this snapshot holds the very tasks drawer command `previous` holds.
    public func hasSameTasksDrawer(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_tasks_drawer(handle, previous?.handle)
    }

    // MARK: Agent queue

    /// The open agent queue, or `nil` while it is hidden.
    public var agentQueue: MingaAgentQueue? {
        var raw = CMingaMacosCore.MingaAgentQueue()
        guard minga_chrome_snapshot_agent_queue(handle, &raw) else { return nil }
        let hints = (0..<raw.hint_count).compactMap { index -> MingaAgentQueueHint? in
            var h = CMingaMacosCore.MingaAgentQueueHint()
            guard minga_chrome_snapshot_agent_queue_hint(handle, index, &h) else { return nil }
            return MingaAgentQueueHint(action: h.action, key: MingaText.display(h.key), label: MingaText.display(h.label))
        }
        func rows(removed: Bool, count: Int) -> [MingaAgentQueueRow] {
            (0..<count).compactMap { index in
                var row = CMingaMacosCore.MingaAgentQueueRow()
                guard minga_chrome_snapshot_agent_queue_row(handle, removed, index, &row) else { return nil }
                let attachments = (0..<row.attachment_label_count).compactMap { item -> String? in
                    var label = CMingaMacosCore.MingaBytes()
                    guard minga_chrome_snapshot_agent_queue_row_attachment(handle, removed, index, item, &label) else { return nil }
                    return MingaText.display(label)
                }
                return MingaAgentQueueRow(
                    id: row.id, revision: row.revision, kind: row.kind, label: MingaText.display(row.label),
                    preview: MingaText.display(row.preview), attachmentCount: row.attachment_count,
                    moreLines: row.more_lines, sendNow: row.send_now, attachments: attachments
                )
            }
        }
        return MingaAgentQueue(
            focused: raw.focused, workspaceID: raw.workspace_id, recordID: MingaText.string(raw.record_id),
            title: MingaText.display(raw.title), summary: MingaText.display(raw.summary),
            removedNote: MingaText.display(raw.removed_note), selectedID: raw.selected_id, hints: hints,
            pending: rows(removed: false, count: raw.pending_count), removed: rows(removed: true, count: raw.removed_count),
            empty: emptyList(minga_chrome_snapshot_agent_queue_empty, action: minga_chrome_snapshot_agent_queue_empty_action)
                ?? MingaEmptyList(glyph: "", title: "", why: "", selected: 0, actions: [])
        )
    }

    /// Whether this snapshot holds the very agent queue command `previous` holds.
    public func hasSameAgentQueue(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_agent_queue(handle, previous?.handle)
    }

    // MARK: Agent help

    /// The groups of the shown agent help, or `nil` while it is hidden.
    public var agentHelp: [MingaAgentHelpGroup]? {
        var count = 0
        guard minga_chrome_snapshot_agent_help(handle, &count) else { return nil }
        return (0..<count).compactMap { index in
            var group = CMingaMacosCore.MingaAgentHelpGroup()
            guard minga_chrome_snapshot_agent_help_group(handle, index, &group) else { return nil }
            let bindings = (0..<group.binding_count).compactMap { item -> MingaAgentHelpBinding? in
                var binding = CMingaMacosCore.MingaAgentHelpBinding()
                guard minga_chrome_snapshot_agent_help_binding(handle, index, item, &binding) else { return nil }
                return MingaAgentHelpBinding(key: MingaText.display(binding.key), description: MingaText.display(binding.description))
            }
            return MingaAgentHelpGroup(title: MingaText.display(group.title), bindings: bindings)
        }
    }

    /// Whether this snapshot holds the very agent help command `previous` holds.
    public func hasSameAgentHelp(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_agent_help(handle, previous?.handle)
    }

    // MARK: Surface layout

    /// The placements of the committed surface layout in the order the BEAM sent them, or `nil` when no frame since the last keyframe sent one.
    public var surfaceLayout: [MingaSurfacePlacement]? {
        var count = 0
        guard minga_chrome_snapshot_surface_layout(handle, &count) else { return nil }
        return (0..<count).compactMap { index in
            var p = CMingaMacosCore.MingaSurfacePlacement()
            guard minga_chrome_snapshot_surface_layout_placement(handle, index, &p) else { return nil }
            return MingaSurfacePlacement(
                surfaceID: p.surface_id, row: p.row, col: p.col, width: p.width, height: p.height, z: p.z, hitKind: p.hit_kind
            )
        }
    }

    /// Whether this snapshot holds the very surface layout command `previous` holds.
    public func hasSameSurfaceLayout(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_surface_layout(handle, previous?.handle)
    }

    // MARK: Task review

    /// The open task review's metadata, or `nil` while no review is open. A metadata update merged since its nodes' command is included.
    public var taskReview: MingaTaskReview? {
        var raw = CMingaMacosCore.MingaTaskReview()
        guard minga_chrome_snapshot_task_review(handle, &raw) else { return nil }
        let closed = (0..<raw.closed_group_count).compactMap { index -> UInt32? in
            var line: UInt32 = 0
            return minga_chrome_snapshot_task_review_closed_group(handle, index, &line) ? line : nil
        }
        return MingaTaskReview(
            windowID: raw.window_id, generation: raw.generation, offer: raw.offer,
            selectedLine: raw.selected_line, closedGroups: closed, nodeCount: raw.node_count
        )
    }

    /// The open task review's nodes in the order the BEAM sent them; empty while no review is open.
    public var taskReviewNodes: [MingaTaskReviewNode] {
        var raw = CMingaMacosCore.MingaTaskReview()
        guard minga_chrome_snapshot_task_review(handle, &raw) else { return [] }
        return (0..<raw.node_count).compactMap { index in
            var node = CMingaMacosCore.MingaTaskReviewNode()
            guard minga_chrome_snapshot_task_review_node(handle, index, &node) else { return nil }
            let fields = (0..<node.field_count).compactMap { item -> MingaTaskReviewField? in
                var field = CMingaMacosCore.MingaTaskReviewField()
                guard minga_chrome_snapshot_task_review_field(handle, index, item, &field) else { return nil }
                return MingaTaskReviewField(
                    role: field.role, state: field.state, action: field.action,
                    firstByte: field.first_byte, lastByte: field.last_byte, text: MingaText.string(field.text)
                )
            }
            return MingaTaskReviewNode(
                id: MingaText.string(node.id), parentID: MingaText.string(node.parent_id), kind: node.kind,
                line: node.line, flags: node.flags, fields: fields
            )
        }
    }

    /// Whether this snapshot holds the very task review command `previous` holds, its metadata included.
    public func hasSameTaskReview(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_task_review(handle, previous?.handle)
    }

    /// Whether this snapshot holds the nodes of the very same `gui_task_review` command `previous` holds; a metadata update merged onto them since does not count.
    public func hasSameTaskReviewNodes(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_task_review_nodes(handle, previous?.handle)
    }
}

/// The tasks drawer as the BEAM sent it. `focused` is the wire byte; `view` is 0 the list, 1 a request's diff, 2 a task's output.
public struct MingaTasksDrawer: Sendable, Equatable {
    public let focused: UInt8
    public let name: String
    public let title: String
    public let note: String
    public let counts: [MingaTasksDrawerCount]
    public let hints: [MingaTasksDrawerHint]
    public let rows: [MingaTasksDrawerRow]
    public let view: UInt8
    public let viewTitle: String
    public let viewLines: [MingaTasksDrawerLine]
    public let viewOffset: UInt16
    public let prompt: String
    /// The empty-state anatomy, when the BEAM sent one (`has_empty`).
    public let empty: MingaEmptyList?
    public let keyOffer: UInt64
}

/// How many tasks are in one state; `state` is the design-token state byte.
public struct MingaTasksDrawerCount: Sendable, Equatable {
    public let state: UInt8
    public let count: UInt16
}

public struct MingaTasksDrawerHint: Sendable, Equatable {
    public let key: String
    public let label: String
}

/// One task or subagent row. `flags` bit 0 is the last child, bit 1 the selection; `state` is the design-token state byte.
public struct MingaTasksDrawerRow: Sendable, Equatable {
    public let id: String
    public let depth: UInt8
    public let flags: UInt8
    public let state: UInt8
    public let title: String
    public let words: String
    public let age: String
    public let detail: [MingaTasksDrawerLine]
    public let actions: [MingaTasksDrawerHint]
    public let approvalOffer: UInt64
}

/// One detail or view line, with its number in the file a diff changes (0 for none).
public struct MingaTasksDrawerLine: Sendable, Equatable {
    public let text: String
    public let number: UInt32
}

/// The agent queue as the BEAM sent it. `focused` is the wire byte; `selectedID` is 0 for no selection; `empty` has an empty title when the queue has messages.
public struct MingaAgentQueue: Sendable, Equatable {
    public let focused: UInt8
    public let workspaceID: UInt32
    public let recordID: String
    public let title: String
    public let summary: String
    public let removedNote: String
    public let selectedID: UInt64
    public let hints: [MingaAgentQueueHint]
    public let pending: [MingaAgentQueueRow]
    public let removed: [MingaAgentQueueRow]
    public let empty: MingaEmptyList
}

/// A key the queue offers; `action` is its `agent_queue_action` wire byte, which the core checks names an action.
public struct MingaAgentQueueHint: Sendable, Equatable {
    public let action: UInt8
    public let key: String
    public let label: String
}

/// One queued message. `kind` is 0 steering, 1 follow-up; `sendNow` is the wire byte. The core refuses an id or revision of 0 and any other kind or send-now byte.
public struct MingaAgentQueueRow: Sendable, Equatable {
    public let id: UInt64
    public let revision: UInt64
    public let kind: UInt8
    public let label: String
    public let preview: String
    public let attachmentCount: UInt16
    public let moreLines: UInt16
    public let sendNow: UInt8
    public let attachments: [String]
}

public struct MingaAgentHelpGroup: Sendable, Equatable {
    public let title: String
    public let bindings: [MingaAgentHelpBinding]
}

public struct MingaAgentHelpBinding: Sendable, Equatable {
    public let key: String
    public let description: String
}

/// Where one surface sits, in cells.
public struct MingaSurfacePlacement: Sendable, Equatable {
    public let surfaceID: UInt16
    public let row: UInt16
    public let col: UInt16
    public let width: UInt16
    public let height: UInt16
    public let z: UInt16
    public let hitKind: UInt8
}

/// The open task review's metadata. `selectedLine` is `UInt32.max` for no selection.
public struct MingaTaskReview: Sendable, Equatable {
    public let windowID: UInt16
    public let generation: UInt64
    public let offer: UInt64
    public let selectedLine: UInt32
    public let closedGroups: [UInt32]
    public let nodeCount: Int
}

/// One review node. `kind` is its wire byte; `flags` bit 0 says it expands, bit 1 that it is a new file.
public struct MingaTaskReviewNode: Sendable, Equatable {
    public let id: String
    public let parentID: String
    public let kind: UInt8
    public let line: UInt32
    public let flags: UInt8
    public let fields: [MingaTaskReviewField]
}

/// One field of a review node over UTF-8 bytes `firstByte..lastByte` of its line. `role` is its wire byte.
public struct MingaTaskReviewField: Sendable, Equatable {
    public let role: UInt8
    public let state: UInt8
    public let action: UInt8
    public let firstByte: UInt32
    public let lastByte: UInt32
    public let text: String
}
