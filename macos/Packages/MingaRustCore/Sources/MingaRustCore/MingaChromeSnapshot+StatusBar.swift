import CMingaMacosCore
import Foundation

// The status bar and modeline of a chrome snapshot (`gui_status_bar`, 0x76).
//
// `statusBar` copies the committed command out of the snapshot into Swift values, reading the modeline segments and the notice's next steps through the core's indexed child accessors. `hasSameStatusBar(as:)` says whether this snapshot holds the very command `previous` holds, so no frame between them sent it again (even unchanged); the shell applies the status bar only when it does not. `nil` stands for the empty chrome before any frame.

extension MingaChromeSnapshot {
    /// The committed status bar, or `nil` when no frame since the last keyframe sent one.
    public var statusBar: MingaStatusBar? {
        var raw = CMingaMacosCore.MingaStatusBar()
        guard minga_chrome_snapshot_status_bar(handle, &raw) else { return nil }
        func segments(right: Bool, count: Int) -> [MingaModelineSegment] {
            (0..<count).compactMap { index in
                var segment = CMingaMacosCore.MingaModelineSegment()
                guard minga_chrome_snapshot_status_bar_segment(handle, right, index, &segment) else { return nil }
                return MingaModelineSegment(
                    name: MingaText.string(segment.name), fg: segment.fg, bg: segment.bg, attrs: segment.attrs,
                    text: MingaText.string(segment.text), target: MingaText.string(segment.target),
                    drop: segment.drop, flags: segment.flags, state: segment.state,
                    compact: MingaText.string(segment.compact), key: MingaText.string(segment.key),
                    label: MingaText.string(segment.label), icon: MingaText.string(segment.icon),
                    detail: MingaText.string(segment.detail)
                )
            }
        }
        let actions = (0..<raw.message_action_count).compactMap { index -> MingaEmptyListAction? in
            var action = CMingaMacosCore.MingaEmptyListAction()
            guard minga_chrome_snapshot_status_bar_message_action(handle, index, &action) else { return nil }
            return MingaEmptyListAction(id: MingaText.string(action.id), key: MingaText.string(action.key), label: MingaText.string(action.label))
        }
        let agent = raw.has_agent ? MingaStatusBar.Agent(
            session: raw.agent_session ? MingaStatusBar.AgentSession(
                modelName: MingaText.string(raw.model_name), messageCount: raw.message_count, sessionStatus: raw.session_status
            ) : nil,
            agentStatus: raw.agent_status, backgroundCount: raw.background_count,
            backgroundLabel: MingaText.string(raw.background_label), activeToolName: MingaText.string(raw.active_tool_name)
        ) : nil
        let review = raw.has_review ? MingaStatusBar.Review(
            path: MingaText.string(raw.review_path), freshness: raw.review_freshness,
            generation: raw.review_generation, itemID: MingaText.string(raw.review_item_id)
        ) : nil
        let conflictKeys = raw.has_review_conflict_keys ? MingaStatusBar.ConflictKeys(
            keepMine: MingaText.string(raw.keep_mine_key), useAgent: MingaText.string(raw.use_agent_key)
        ) : nil
        return MingaStatusBar(
            contentKind: raw.content_kind, mode: raw.mode, flags: raw.flags,
            cursorLine: raw.cursor_line, cursorCol: raw.cursor_col, lineCount: raw.line_count,
            errorCount: raw.error_count, warningCount: raw.warning_count, infoCount: raw.info_count, hintCount: raw.hint_count,
            lspStatus: raw.lsp_status, parserStatus: raw.parser_status,
            gitBranch: MingaText.string(raw.git_branch), gitAdded: raw.git_added, gitModified: raw.git_modified, gitDeleted: raw.git_deleted,
            fileIcon: MingaText.string(raw.file_icon), fileIconColor: raw.file_icon_color,
            filename: MingaText.string(raw.filename), filetype: MingaText.string(raw.filetype),
            message: MingaText.string(raw.message), messageActions: actions,
            macroRegister: raw.macro_register, agent: agent,
            indent: raw.has_indent ? MingaStatusBar.Indent(type: raw.indent_type, size: raw.indent_size) : nil,
            modeline: raw.has_modeline ? MingaStatusBar.Modeline(
                format: raw.modeline_format,
                left: segments(right: false, count: raw.left_segment_count),
                right: segments(right: true, count: raw.right_segment_count)
            ) : nil,
            selectionMode: raw.selection_mode, selectionSize: raw.selection_size,
            pendingKeys: MingaText.string(raw.pending_keys),
            review: review, reviewConflictIndex: raw.has_review_conflict ? raw.review_conflict_index : nil,
            reviewConflictKeys: conflictKeys,
            needsYouCount: raw.has_needs_you ? raw.needs_you_count : nil
        )
    }

    /// Whether this snapshot holds the very status bar command `previous` holds.
    public func hasSameStatusBar(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_status_bar(handle, previous?.handle)
    }
}

/// The status bar as the BEAM sent it. A section it did not send reads as zero and empty, except the optional ones. Status, mode, state and freshness values are wire bytes; `fileIconColor` is 24-bit RGB.
public struct MingaStatusBar: Sendable, Equatable {
    /// Section 0x09. `session` is set for the agent chat variant, which `contentKind` 1 selects.
    public struct Agent: Sendable, Equatable {
        public let session: AgentSession?
        public let agentStatus: UInt8
        public let backgroundCount: UInt16
        public let backgroundLabel: String
        public let activeToolName: String
    }

    public struct AgentSession: Sendable, Equatable {
        public let modelName: String
        public let messageCount: UInt32
        public let sessionStatus: UInt8
    }

    /// Section 0x0A.
    public struct Indent: Sendable, Equatable {
        public let type: UInt8
        public let size: UInt8
    }

    /// Section 0x0B in format 3 or 4, the left cluster then the right, in drawing order.
    public struct Modeline: Sendable, Equatable {
        public let format: UInt8
        public let left: [MingaModelineSegment]
        public let right: [MingaModelineSegment]
    }

    /// Section 0x10. `freshness` is 0 current or 1 stale; the core refuses any other.
    public struct Review: Sendable, Equatable {
        public let path: String
        public let freshness: UInt8
        public let generation: UInt32
        public let itemID: String
    }

    /// Section 0x12.
    public struct ConflictKeys: Sendable, Equatable {
        public let keepMine: String
        public let useAgent: String
    }

    public let contentKind: UInt8
    public let mode: UInt8
    public let flags: UInt8
    public let cursorLine: UInt32
    public let cursorCol: UInt32
    public let lineCount: UInt32
    public let errorCount: UInt16
    public let warningCount: UInt16
    public let infoCount: UInt16
    public let hintCount: UInt16
    public let lspStatus: UInt8
    public let parserStatus: UInt8
    public let gitBranch: String
    public let gitAdded: UInt16
    public let gitModified: UInt16
    public let gitDeleted: UInt16
    public let fileIcon: String
    public let fileIconColor: UInt32
    public let filename: String
    public let filetype: String
    public let message: String
    /// Section 0x13: the next steps the echo-line notice names.
    public let messageActions: [MingaEmptyListAction]
    /// Section 0x08: 0 for none, else the register's 1-based letter.
    public let macroRegister: UInt8
    public let agent: Agent?
    public let indent: Indent?
    public let modeline: Modeline?
    public let selectionMode: UInt8
    public let selectionSize: UInt32
    public let pendingKeys: String
    public let review: Review?
    /// Section 0x11, one-based; the core refuses 0 and a conflict without a review naming a generation and an item.
    public let reviewConflictIndex: UInt32?
    public let reviewConflictKeys: ConflictKeys?
    /// Section 0x14, sent only while some task needs you.
    public let needsYouCount: UInt16?
}

/// One modeline segment. `fg` and `bg` are 24-bit RGB; `flags` bit 0 says the segment has a compact form; `state` is the design-token state byte; `icon` and `detail` are empty in format 3.
public struct MingaModelineSegment: Sendable, Equatable {
    public let name: String
    public let fg: UInt32
    public let bg: UInt32
    public let attrs: UInt8
    public let text: String
    public let target: String
    public let drop: UInt8
    public let flags: UInt8
    public let state: UInt8
    public let compact: String
    public let key: String
    public let label: String
    public let icon: String
    public let detail: String

    /// Whether the segment collapses to its state mark and `compact` at its drop rank instead of dropping.
    public var hasCompact: Bool { flags & 0x01 != 0 }
}
