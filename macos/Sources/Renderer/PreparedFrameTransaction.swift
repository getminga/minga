/// Value-semantic frame preparation.
///
/// Commands are classified while a frame is staged, so publication never has to scan the command stream. The shared Rust core decides whether the frame commits and holds every editor window it commits; Swift stages only what it applies itself and notes which windows the frame changed, and the editor snapshot is read from the core once it applied the frame.

import Foundation
import MingaProtocol
import MingaRustCore
import MingaUI

package extension GUIFrameImpact {
    /// Exhaustive semantic dependency graph from protocol commands to consumer regions.
    static func impact(for command: RenderCommand) -> GUIFrameImpact {
        switch command {
        case .guiWindowContent, .guiWindowOverlayDelta, .guiWindowViewportDelta,
             .guiWindowRowsDelta, .guiResidentSemantics, .guiLineSpacing, .setFont, .setFontFallback,
             .registerFont:
            return [.editor, .editorOverlay]

        case .setCursorShape, .setLinkCursor, .presentationTarget, .guiTextPresentation,
             .guiGutterSeparator, .guiCursorline,
             .guiGutter, .guiIndentGuides, .guiCursorAnimation,
             .guiSplitSeparators:
            return .editor

        case .protocolError:
            return .windowOverlay

        case .beginFrame, .commitFrame, .presentationOperation, .setTitle, .setWindowBg,
             .clipboardWrite:
            return []

        case .applicationQuitResponse, .agentDesktopNotification, .guiRequest, .guiFileLocationAction, .guiDropResult, .resetProbe:
            return []
        }
    }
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
    package let overlays: Int
    package let resources: Int
    package let focus: Int
    package let metadata: Int

    package init(
        theme: Int,
        windows: Int,
        overlays: Int,
        resources: Int,
        focus: Int,
        metadata: Int
    ) {
        self.theme = theme
        self.windows = windows
        self.overlays = overlays
        self.resources = resources
        self.focus = focus
        self.metadata = metadata
    }

    package var total: Int { theme + windows + overlays + resources + focus + metadata }
}

/// The theme the shared Rust core committed with a frame, joined to the frame's transaction once the core applied it.
struct PreparedThemeUpdate: Sendable {
    let slots: [(slotId: UInt8, r: UInt8, g: UInt8, b: UInt8)]
}

struct PreparedOverlayUpdates: Sendable { let commands: [RenderCommand] }
struct PreparedResourceUpdates: Sendable { let commands: [RenderCommand] }
struct PreparedFocusUpdates: Sendable { let commands: [RenderCommand] }
struct PreparedMetadataUpdates: Sendable { let commands: [RenderCommand] }

/// What a staged frame changes in the editor. The editor itself is read from the core once it applied the frame.
struct PreparedEditorUpdate: Sendable {
    /// Windows whose content (rows, overlays or resident semantics) the frame changed, or nil when a keyframe replaced every window.
    let contentChangedWindowIds: Set<UInt16>?
    /// Windows whose gutter, indent guides or text presentation alone the frame changed.
    let chromeChangedWindowIds: Set<UInt16>
    /// Windows the frame sent whole with `full_refresh` set.
    let fullRefreshWindowIds: Set<UInt16>
    /// Windows whose rows the frame replaced, spliced or changed; a window the frame changed otherwise keeps its rows' identity.
    let rowsChangedWindowIds: Set<UInt16>
    /// Windows whose rows, overlays or viewport the frame changed; a window whose resident semantics alone changed keeps its render identity.
    let stateChangedWindowIds: Set<UInt16>
    /// Line spacing the frame set, which the snapshot draws with.
    let lineSpacing: Float?
}

/// Frozen transaction, waiting for the core to settle its frame.
struct PreparedFrameTransaction {
    let frameSeq: UInt32
    let baseFrameSeq: UInt32
    let generation: UInt32
    /// Final consumer impact, including effects introduced while freezing the transaction.
    let impact: GUIFrameImpact
    let theme: PreparedThemeUpdate?
    let overlays: PreparedOverlayUpdates?
    let resources: PreparedResourceUpdates?
    let focus: PreparedFocusUpdates?
    let metadata: PreparedMetadataUpdates?
    /// What the frame changes in the editor, or nil when it leaves the editor alone.
    let editor: PreparedEditorUpdate?
    /// The editor the core committed with the frame, read once the core applied it (`committing`).
    let editorSnapshot: CommittedEditorSnapshot?
    let operationCounts: PreparedFrameOperationCounts

    private func with(
        impact: GUIFrameImpact? = nil, theme: PreparedThemeUpdate?? = nil,
        editorSnapshot: CommittedEditorSnapshot?? = nil, operationCounts: PreparedFrameOperationCounts? = nil
    ) -> PreparedFrameTransaction {
        PreparedFrameTransaction(
            frameSeq: frameSeq, baseFrameSeq: baseFrameSeq, generation: generation, impact: impact ?? self.impact,
            theme: theme ?? self.theme, overlays: overlays, resources: resources, focus: focus,
            metadata: metadata, editor: editor, editorSnapshot: editorSnapshot ?? self.editorSnapshot,
            operationCounts: operationCounts ?? self.operationCounts
        )
    }

    /// This transaction with the editor the core committed for its frame: the windows the frame changed are read from `editor`, and every other window keeps its surface from `prior`.
    func committing(
        editor coreEditor: MingaEditorSnapshot?, prior: CommittedEditorSnapshot?, frameState: FrameState, themeColors: ThemeColors?
    ) -> PreparedFrameTransaction {
        guard let editor, let coreEditor else { return self }
        var state = frameState
        if let lineSpacing = editor.lineSpacing { state.lineSpacing = lineSpacing }
        return with(editorSnapshot: .some(CommittedEditorSnapshot.make(
            generation: generation, frameSeq: frameSeq, frameState: state, themeColors: themeColors,
            editor: coreEditor, reusing: prior, contentChangedWindowIds: editor.contentChangedWindowIds,
            chromeChangedWindowIds: editor.chromeChangedWindowIds, fullRefreshWindowIds: editor.fullRefreshWindowIds,
            rowsChangedWindowIds: editor.rowsChangedWindowIds, stateChangedWindowIds: editor.stateChangedWindowIds
        )))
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
                theme: 1, windows: operationCounts.windows, overlays: operationCounts.overlays,
                resources: operationCounts.resources, focus: operationCounts.focus, metadata: operationCounts.metadata
            )
        )
    }
}

/// Coalesces repeated updates to the same semantic state during staging. This is
/// what makes commit independent of decoded command count: each affected state
/// appears at most once in its prepared domain (per resource where keyed).
private enum PreparedCoalescingKey: Hashable {
    case command(Int)
    case font(UInt8)
}

private enum PreparedDomain {
    case overlay
    case resource
    case focus
    case metadata
}

private struct PreparedDomainBuffer {
    private var order: [PreparedCoalescingKey] = []
    private var commandsByKey: [PreparedCoalescingKey: RenderCommand] = [:]
    private var weightsByKey: [PreparedCoalescingKey: FrameResourceWeight] = [:]

    var isEmpty: Bool { order.isEmpty }
    var commands: [RenderCommand] { order.compactMap { commandsByKey[$0] } }

    func weight(for key: PreparedCoalescingKey) -> FrameResourceWeight {
        weightsByKey[key] ?? FrameResourceWeight()
    }

    mutating func replace(
        _ command: RenderCommand, key: PreparedCoalescingKey,
        weight: FrameResourceWeight
    ) {
        if commandsByKey[key] == nil { order.append(key) }
        commandsByKey[key] = command
        weightsByKey[key] = weight
    }
}

/// Mutable value builder owned only by CommandDispatcher while a frame is open.
///
/// Editor commands are the core's to apply: the builder records only which windows they change and charges their decoded weight to the staging limit.
@MainActor
struct PreparedFrameTransactionBuilder {
    let frameSeq: UInt32
    let baseFrameSeq: UInt32
    let generation: UInt32

    private var semanticImpact: GUIFrameImpact = []
    private var contentChangedWindowIds: Set<UInt16> = []
    private var chromeChangedWindowIds: Set<UInt16> = []
    private var fullRefreshWindowIds: Set<UInt16> = []
    private var rowsChangedWindowIds: Set<UInt16> = []
    private var stateChangedWindowIds: Set<UInt16> = []
    private var lineSpacing: Float?
    private var overlayCommands = PreparedDomainBuffer()
    private var resourceCommands = PreparedDomainBuffer()
    private var focusCommands = PreparedDomainBuffer()
    private var metadataCommands = PreparedDomainBuffer()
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
        semanticImpact.formUnion(GUIFrameImpact.impact(for: command))
        switch command {
        case .guiWindowContent(let content):
            changeWindow(content.windowId, content: true, weight: resourceWeight)
            rowsChangedWindowIds.insert(content.windowId)
            stateChangedWindowIds.insert(content.windowId)
            if content.fullRefresh {
                fullRefreshWindowIds.insert(content.windowId)
            } else {
                fullRefreshWindowIds.remove(content.windowId)
            }
        case .guiWindowOverlayDelta(let delta):
            changeWindow(delta.windowId, content: true, weight: resourceWeight)
            stateChangedWindowIds.insert(delta.windowId)
            fullRefreshWindowIds.remove(delta.windowId)
        case .guiWindowViewportDelta(let delta), .guiWindowRowsDelta(let delta):
            changeWindow(delta.windowId, content: true, weight: resourceWeight)
            stateChangedWindowIds.insert(delta.windowId)
            fullRefreshWindowIds.remove(delta.windowId)
            // An echo that moves only the viewport splices nothing, so the rows, and caches keyed on them, stay.
            if !delta.rows.isEmpty || !(delta.rowSplices ?? []).isEmpty { rowsChangedWindowIds.insert(delta.windowId) }
        case .guiResidentSemantics(let update):
            changeWindow(update.windowId, content: true, weight: resourceWeight)
        case .guiGutter(let data):
            changeWindow(data.windowId, content: false, weight: resourceWeight)
        case .guiIndentGuides(let data):
            changeWindow(data.windowId, content: false, weight: resourceWeight)
        case .guiTextPresentation(let windowID, _):
            changeWindow(windowID, content: false, weight: resourceWeight)
        case .setCursorShape, .guiGutterSeparator, .guiCursorline, .guiSplitSeparators, .presentationTarget:
            // The core keeps these with the editor; the snapshot reads them from its editor chrome.
            _ = replaceStagingWeight(removing: .init(), adding: resourceWeight)

        case .setFont, .setFontFallback:
            stageReplacing(
                command, key: .command(command.preparedUpdateKey),
                weight: resourceWeight, domain: .resource
            )

        case .registerFont(let id, _):
            stageReplacing(command, key: .font(id), weight: resourceWeight, domain: .resource)

        case .setLinkCursor:
            stageReplacing(
                command, key: .command(command.preparedUpdateKey),
                weight: resourceWeight, domain: .focus
            )

        case .protocolError:
            stageReplacing(
                command, key: .command(command.preparedUpdateKey),
                weight: resourceWeight, domain: .overlay
            )

        case .guiLineSpacing(let spacing):
            lineSpacing = max(spacing, 1.0)
            stageReplacing(command, key: .command(command.preparedUpdateKey), weight: resourceWeight, domain: .metadata)

        case .setTitle, .setWindowBg, .guiCursorAnimation, .clipboardWrite:
            stageReplacing(
                command, key: .command(command.preparedUpdateKey),
                weight: resourceWeight, domain: .metadata
            )

        case .beginFrame, .commitFrame, .presentationOperation, .resetProbe, .applicationQuitResponse,
             .agentDesktopNotification, .guiRequest, .guiFileLocationAction, .guiDropResult:
            break
        }
    }

    /// Freezes the staged frame. A theme the frame carries is the core's to check and commit; it joins the transaction once the core applied the frame (`withTheme`), as the editor does (`committing`).
    func freeze() -> Result<PreparedFrameTransaction, PreparedFrameRejection> {
        if let rejection { return .failure(rejection) }

        let windowsChanged = !contentChangedWindowIds.isEmpty || !chromeChangedWindowIds.isEmpty || baseFrameSeq == 0
        var finalImpact = semanticImpact
        if windowsChanged {
            // Includes authoritative pruning, pane geometry, scroll reset, and
            // local AppKit scroll-presentation discard performed during promotion.
            finalImpact.formUnion([.editor, .editorOverlay])
        }
        let editor: PreparedEditorUpdate? = finalImpact.contains(.editor) || baseFrameSeq == 0
            ? PreparedEditorUpdate(
                contentChangedWindowIds: baseFrameSeq == 0 ? nil : contentChangedWindowIds,
                chromeChangedWindowIds: chromeChangedWindowIds, fullRefreshWindowIds: fullRefreshWindowIds,
                rowsChangedWindowIds: rowsChangedWindowIds, stateChangedWindowIds: stateChangedWindowIds,
                lineSpacing: lineSpacing
            )
            : nil

        return .success(PreparedFrameTransaction(
            frameSeq: frameSeq,
            baseFrameSeq: baseFrameSeq,
            generation: generation,
            impact: finalImpact,
            theme: nil,
            overlays: overlayCommands.isEmpty ? nil : PreparedOverlayUpdates(commands: overlayCommands.commands),
            resources: resourceCommands.isEmpty ? nil : PreparedResourceUpdates(commands: resourceCommands.commands),
            focus: focusCommands.isEmpty ? nil : PreparedFocusUpdates(commands: focusCommands.commands),
            metadata: metadataCommands.isEmpty ? nil : PreparedMetadataUpdates(commands: metadataCommands.commands),
            editor: editor,
            editorSnapshot: nil,
            operationCounts: PreparedFrameOperationCounts(
                theme: 0,
                windows: windowsChanged ? 1 : 0,
                overlays: overlayCommands.isEmpty ? 0 : 1,
                resources: resourceCommands.isEmpty ? 0 : 1,
                focus: focusCommands.isEmpty ? 0 : 1,
                metadata: metadataCommands.isEmpty ? 0 : 1
            )
        ))
    }

    private mutating func changeWindow(_ windowId: UInt16, content: Bool, weight: FrameResourceWeight) {
        guard replaceStagingWeight(removing: .init(), adding: weight) else { return }
        if content {
            contentChangedWindowIds.insert(windowId)
        } else {
            chromeChangedWindowIds.insert(windowId)
        }
    }

    private mutating func stageReplacing(
        _ command: RenderCommand, key: PreparedCoalescingKey,
        weight: FrameResourceWeight, domain: PreparedDomain
    ) {
        let previousWeight = domainWeight(domain, key: key)
        guard replaceStagingWeight(removing: previousWeight, adding: weight) else { return }
        replaceDomainCommand(command, key: key, weight: weight, domain: domain)
    }

    private func domainWeight(
        _ domain: PreparedDomain, key: PreparedCoalescingKey
    ) -> FrameResourceWeight {
        switch domain {
        case .overlay: overlayCommands.weight(for: key)
        case .resource: resourceCommands.weight(for: key)
        case .focus: focusCommands.weight(for: key)
        case .metadata: metadataCommands.weight(for: key)
        }
    }

    private mutating func replaceDomainCommand(
        _ command: RenderCommand, key: PreparedCoalescingKey,
        weight: FrameResourceWeight, domain: PreparedDomain
    ) {
        switch domain {
        case .overlay: overlayCommands.replace(command, key: key, weight: weight)
        case .resource: resourceCommands.replace(command, key: key, weight: weight)
        case .focus: focusCommands.replace(command, key: key, weight: weight)
        case .metadata: metadataCommands.replace(command, key: key, weight: weight)
        }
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
