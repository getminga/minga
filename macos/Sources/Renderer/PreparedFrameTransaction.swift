/// Value-semantic frame preparation.
///
/// The shared Rust core decides whether a frame commits, holds every editor window it commits, and reports what each published frame changed (`MingaFrameFacts`): the windows it changed and the editor-wide commands it sent. Swift's staging only charges each decoded command's weight against its resource policy, so that its refusal can join the core's verdict; the editor snapshot, the windows to read again and the regions to redraw all come from the core once it applied the frame.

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

/// Swift's own refusal of a staged frame, passed to the core as its wire reason. Frame identity and every content check are the shared Rust core's; Swift refuses only a frame its decoder could not read or whose staged commands exceed its resource policy.
package enum PreparedFrameRejection: Error, Sendable, Equatable {
    case decodeFailure(frameSeq: UInt32)
    case resourcePolicy

    /// Stable wire value generated from docs/protocol_schema.toml: the reason the core rejects with when its own checks pass.
    package var wireCode: UInt8 {
        switch self {
        case .decodeFailure: return GeneratedProtocol.FrameRejectionReason.decodeFailure.rawValue
        case .resourcePolicy: return GeneratedProtocol.FrameRejectionReason.resourcePolicy.rawValue
        }
    }

    package var logDescription: String {
        switch self {
        case .decodeFailure(let frameSeq):
            return "decode failure in frame \(frameSeq)"
        case .resourcePolicy:
            return "frontend resource policy exceeded"
        }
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

/// Frozen transaction, waiting for the core to settle its frame.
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

/// The key under which repeated commands for the same state replace each other's weight while staging, so a frame that sends one setting many times is charged for it once.
private enum PreparedCoalescingKey: Hashable {
    case command(Int)
    case font(UInt8)
}

/// Mutable value builder owned only by CommandDispatcher while a frame is open.
///
/// It charges each decoded command's weight to Swift's staging limit, with repeated settings charged once, and refuses the frame under the resource policy when the limit is reached. Everything the frame changes is the core's to apply and report.
@MainActor
struct PreparedFrameTransactionBuilder {
    let frameSeq: UInt32
    let baseFrameSeq: UInt32
    let generation: UInt32

    private var coalescedWeights: [PreparedCoalescingKey: FrameResourceWeight] = [:]
    private var stagingWeight = FrameResourceWeight()
    private var rejection: PreparedFrameRejection?
    private let stagingLimit: FrameResourceWeight

    init(
        frameSeq: UInt32,
        baseFrameSeq: UInt32,
        generation: UInt32,
        stagingLimit: FrameResourceWeight = FrameResourcePolicy.default.staging.weight
    ) {
        self.frameSeq = frameSeq
        self.baseFrameSeq = baseFrameSeq
        self.generation = generation
        self.stagingLimit = stagingLimit
    }

    mutating func stage(
        _ command: RenderCommand,
        resourceWeight: FrameResourceWeight = FrameResourceWeight(commands: 1)
    ) {
        guard rejection == nil else { return }
        switch command {
        case .guiWindowContent, .guiWindowOverlayDelta, .guiWindowViewportDelta, .guiWindowRowsDelta,
             .guiResidentSemantics, .guiGutter, .guiIndentGuides, .guiTextPresentation,
             .setCursorShape, .guiGutterSeparator, .guiCursorline, .guiSplitSeparators, .presentationTarget:
            _ = replaceStagingWeight(removing: .init(), adding: resourceWeight)

        case .registerFont(let id, _):
            stageReplacing(key: .font(id), weight: resourceWeight)

        case .setFont, .setFontFallback, .setLinkCursor, .protocolError, .guiLineSpacing,
             .setTitle, .setWindowBg, .guiCursorAnimation, .clipboardWrite:
            stageReplacing(key: .command(command.preparedUpdateKey), weight: resourceWeight)

        case .beginFrame, .commitFrame, .presentationOperation, .resetProbe, .applicationQuitResponse,
             .agentDesktopNotification, .guiRequest, .guiFileLocationAction, .guiDropResult:
            break
        }
    }

    /// Freezes the staged frame: its identity, or Swift's refusal of it. What it changes joins the transaction once the core applied it (`committing`, `withTheme`).
    func freeze() -> Result<PreparedFrameTransaction, PreparedFrameRejection> {
        if let rejection { return .failure(rejection) }
        return .success(PreparedFrameTransaction(frameSeq: frameSeq, baseFrameSeq: baseFrameSeq, generation: generation))
    }

    private mutating func stageReplacing(key: PreparedCoalescingKey, weight: FrameResourceWeight) {
        let previousWeight = coalescedWeights[key] ?? FrameResourceWeight()
        guard replaceStagingWeight(removing: previousWeight, adding: weight) else { return }
        coalescedWeights[key] = weight
    }

    private mutating func replaceStagingWeight(
        removing previousWeight: FrameResourceWeight,
        adding nextWeight: FrameResourceWeight
    ) -> Bool {
        do {
            let prospective = try stagingWeight.subtracting(previousWeight).adding(nextWeight)
            guard prospective.firstExceeded(limit: stagingLimit) == nil else {
                rejection = .resourcePolicy
                return false
            }
            stagingWeight = prospective
            return true
        } catch {
            rejection = .resourcePolicy
            return false
        }
    }
}

private extension RenderCommand {
    /// Stable semantic key used only within a prepared domain. Repeated payloads
    /// for the same state replace earlier payloads while staging.
    var preparedUpdateKey: Int {
        switch self {
        case .beginFrame: 1
        case .commitFrame: 2
        case .setCursorShape: 3
        case .setTitle: 4
        case .setWindowBg: 5
        case .setLinkCursor: 6
        case .protocolError: 7
        case .setFont: 8
        case .setFontFallback: 9
        case .registerFont: 10
        case .guiGutterSeparator: 24
        case .guiCursorline: 25
        case .guiGutter: 26
        case .guiWindowContent: 28
        case .guiWindowOverlayDelta: 29
        case .guiWindowViewportDelta: 30
        case .guiWindowRowsDelta: 31
        case .guiResidentSemantics: 63
        case .clipboardWrite: 38
        case .guiIndentGuides: 39
        case .guiLineSpacing: 40
        case .guiCursorAnimation: 41
        case .guiSplitSeparators: 42
        case .applicationQuitResponse: 56
        case .presentationTarget: 57
        case .presentationOperation: 58
        case .guiRequest: 59
        case .guiTextPresentation: 62
        case .agentDesktopNotification: 66
        case .guiFileLocationAction: 73
        case .guiDropResult: 78
        case .resetProbe: 79
        }
    }
}
