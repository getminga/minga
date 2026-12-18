/// Value-semantic frame preparation.
///
/// The shared Rust core decides whether a frame commits, holds every editor window it commits, and reports what each published frame changed (`MingaFrameFacts`): the windows it changed and the editor-wide commands it sent. Swift stages nothing: once the core applied a frame, the dispatcher builds its transaction from the core's editor snapshot, chrome and facts, and the windows to read again and the regions to redraw all come from the core.

import Foundation
import MingaProtocol
import MingaRustCore
import MingaUI

package extension GUIFrameImpact {
    /// The regions a published frame changes, from what the core reports it changed: an editor-wide command redraws the editor, and a changed window, line spacing or a registered font also lays out the overlays drawn over its text again.
    nonisolated static func impact(for facts: MingaFrameFacts) -> GUIFrameImpact {
        var impact: GUIFrameImpact = []
        if facts.editorChanged { impact.formUnion(.editor) }
        if facts.windowsChanged || facts.textMetricsChanged { impact.formUnion([.editor, .editorOverlay]) }
        return impact
    }
}

extension MingaFrameFacts {
    /// The line spacing the frame sent, as the editor draws it: never below single spacing.
    nonisolated var lineSpacing: Float? { lineSpacingX100.map { max(Float($0) / 100.0, 1.0) } }
}

/// How the shared Rust core settled one frame, as it answered the BEAM. The dispatcher reports it after publishing or rejecting; it never sends it.
package enum FrameTransactionResult: Sendable, Equatable {
    case applied(generation: UInt32, frameSeq: UInt32)
    case rejected(generation: UInt32, frameSeq: UInt32, lastAppliedFrameSeq: UInt32, reason: UInt8, disposition: UInt8)
    case windowRefMiss(generation: UInt32, frameSeq: UInt32, lastAppliedFrameSeq: UInt32, windowId: UInt16)

    /// The status the core sent for this result.
    package var outboundAction: OutboundAction {
        switch self {
        case .applied(let generation, let seq):
            return .frameApplied(generation: generation, frameSequence: seq)
        case .rejected(let generation, let seq, let last, let reason, let disposition):
            return .frameRejected(generation: generation, frameSequence: seq,
                                  lastAppliedFrameSequence: last, reason: reason,
                                  disposition: disposition)
        case .windowRefMiss(let generation, let seq, let last, let window):
            return .windowReferenceMiss(generation: generation, frameSequence: seq,
                                        lastAppliedFrameSequence: last, windowID: window)
        }
    }

    /// Whether this is a terminal rejection (the frontend's resource policy), which the BEAM does not retry unchanged.
    package var isTerminalRejection: Bool {
        if case .rejected(_, _, _, _, let disposition) = self {
            return disposition == GeneratedProtocol.FrameRejectionDisposition.terminalFrontendFailure.rawValue
        }
        return false
    }
}

/// Instrumentation describes publication cost in domain operations, not commands.
package struct PreparedFrameOperationCounts: Sendable, Equatable {
    package let theme: Int
    package let windows: Int
    /// The frame sent line spacing or cursor animation, which publication applies.
    package let metadata: Int

    package init(theme: Int, windows: Int, metadata: Int) {
        self.theme = theme
        self.windows = windows
        self.metadata = metadata
    }

    package var total: Int { theme + windows + metadata }
}

/// The theme the shared Rust core committed with a frame, joined to the frame's transaction once the core applied it.
struct PreparedThemeUpdate: Sendable {
    let slots: [(slotId: UInt8, r: UInt8, g: UInt8, b: UInt8)]
}

/// The transaction of a frame the core applied, built from what the core committed with it.
struct PreparedFrameTransaction {
    let frameSeq: UInt32
    let baseFrameSeq: UInt32
    let generation: UInt32
    /// The regions the frame changes, known once the core applied it (`committing`, `withTheme`).
    let impact: GUIFrameImpact
    let theme: PreparedThemeUpdate?
    /// What the core reports the frame changed, read with its editor (`committing`); nil until then, and for an authority without a core.
    let facts: MingaFrameFacts?
    /// The editor the core committed with the frame, read once the core applied it (`committing`); nil when the frame changed nothing the editor draws.
    let editorSnapshot: CommittedEditorSnapshot?
    let operationCounts: PreparedFrameOperationCounts

    init(frameSeq: UInt32, baseFrameSeq: UInt32, generation: UInt32) {
        self.init(
            frameSeq: frameSeq, baseFrameSeq: baseFrameSeq, generation: generation, impact: [], theme: nil, facts: nil,
            editorSnapshot: nil, operationCounts: PreparedFrameOperationCounts(theme: 0, windows: 0, metadata: 0)
        )
    }

    private init(
        frameSeq: UInt32, baseFrameSeq: UInt32, generation: UInt32, impact: GUIFrameImpact, theme: PreparedThemeUpdate?,
        facts: MingaFrameFacts?, editorSnapshot: CommittedEditorSnapshot?, operationCounts: PreparedFrameOperationCounts
    ) {
        self.frameSeq = frameSeq
        self.baseFrameSeq = baseFrameSeq
        self.generation = generation
        self.impact = impact
        self.theme = theme
        self.facts = facts
        self.editorSnapshot = editorSnapshot
        self.operationCounts = operationCounts
    }

    private func with(
        impact: GUIFrameImpact? = nil, theme: PreparedThemeUpdate?? = nil, facts: MingaFrameFacts?? = nil,
        editorSnapshot: CommittedEditorSnapshot?? = nil, operationCounts: PreparedFrameOperationCounts? = nil
    ) -> PreparedFrameTransaction {
        PreparedFrameTransaction(
            frameSeq: frameSeq, baseFrameSeq: baseFrameSeq, generation: generation, impact: impact ?? self.impact,
            theme: theme ?? self.theme, facts: facts ?? self.facts, editorSnapshot: editorSnapshot ?? self.editorSnapshot,
            operationCounts: operationCounts ?? self.operationCounts
        )
    }

    /// This transaction with the editor the core committed for its frame and what the core reports the frame changed: the windows the frame changed are read from `editor`, and every other window keeps its surface from `prior`. A frame that changed nothing the editor draws keeps the committed snapshot, so none is built.
    func committing(
        editor coreEditor: MingaEditorSnapshot?, prior: CommittedEditorSnapshot?, frameState: FrameState, themeColors: ThemeColors?
    ) -> PreparedFrameTransaction {
        guard let coreEditor else { return self }
        let facts = coreEditor.frameFacts
        let impact = impact.union(.impact(for: facts))
        let counts = PreparedFrameOperationCounts(
            theme: operationCounts.theme, windows: facts.windowsChanged ? 1 : 0,
            metadata: facts.lineSpacingX100 != nil || facts.cursorAnimationEnabled != nil ? 1 : 0
        )
        guard impact.contains(.editor) else { return with(impact: impact, facts: .some(facts), operationCounts: counts) }
        var state = frameState
        if let lineSpacing = facts.lineSpacing { state.lineSpacing = lineSpacing }
        return with(impact: impact, facts: .some(facts), editorSnapshot: .some(CommittedEditorSnapshot.make(
            generation: generation, frameSeq: frameSeq, frameState: state, themeColors: themeColors,
            editor: coreEditor, reusing: prior, contentChangedWindowIds: facts.keyframe ? nil : facts.contentChanged,
            chromeChangedWindowIds: facts.chromeChanged, fullRefreshWindowIds: facts.fullRefresh,
            rowsChangedWindowIds: facts.rowsChanged, stateChangedWindowIds: facts.stateChanged
        )), operationCounts: counts)
    }

    /// This transaction with the core chrome its frame committed, so its editor snapshot draws the core's gutter authorship and its open task review (`review`, built from that chrome).
    func withChrome(_ chrome: MingaChromeSnapshot?, review: Wire.TaskReviewDocument?) -> PreparedFrameTransaction {
        // A snapshot's surfaces start with no authorship and no review, so an authority without a core changes nothing.
        guard let editorSnapshot, chrome != nil else { return self }
        return with(editorSnapshot: .some(editorSnapshot.withChrome(chrome, review: review)))
    }

    /// This transaction with the theme the core committed in the same frame. A theme repaints everything, so the frame's impact is all of it.
    func withTheme(_ slots: [(slotId: UInt8, r: UInt8, g: UInt8, b: UInt8)]) -> PreparedFrameTransaction {
        with(
            impact: impact.union(.all), theme: .some(PreparedThemeUpdate(slots: slots)),
            operationCounts: PreparedFrameOperationCounts(
                theme: 1, windows: operationCounts.windows, metadata: operationCounts.metadata
            )
        )
    }
}
