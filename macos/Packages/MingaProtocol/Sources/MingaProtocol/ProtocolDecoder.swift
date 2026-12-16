/// Decodes binary render commands from the BEAM into Swift enums.
///
/// Each command starts with a 1-byte opcode followed by opcode-specific
/// fields. Multi-byte integers are big-endian. See `docs/PROTOCOL.md`.
///
/// Data types live in `ProtocolTypes.swift` under the `Wire` namespace.
/// This file contains only the `RenderCommand` enum, decode functions,
/// and private helpers.

import Foundation

/// A correlated response from the BEAM-owned native application-quit policy.
public struct ApplicationQuitResponse: Sendable, Equatable {
    public enum Outcome: UInt8, Sendable {
        case needsDecision = 0
        case proceeding = 1
        case cancelled = 2
        case saveFailed = 3
    }

    public let requestID: UInt32
    public let outcome: Outcome
    public let dirtyCount: UInt16
    public let bufferName: String
    public let detail: String

    public init(
        requestID: UInt32,
        outcome: Outcome,
        dirtyCount: UInt16,
        bufferName: String,
        detail: String
    ) {
        self.requestID = requestID
        self.outcome = outcome
        self.dirtyCount = dirtyCount
        self.bufferName = bufferName
        self.detail = detail
    }
}

/// One BEAM-owned request for AppKit's native open or save panel.
public struct NativeFileDialogRequest: Sendable, Equatable {
    public enum Kind: UInt8, Sendable {
        case open = 0
        case saveAs = 1
    }

    public let requestID: UInt32
    public let kind: Kind
    public let suggestedPath: String

    public init(requestID: UInt32, kind: Kind, suggestedPath: String) {
        self.requestID = requestID
        self.kind = kind
        self.suggestedPath = suggestedPath
    }
}

/// An out-of-band host action approved by the BEAM after it validates a file offer.
public struct NativeFileLocationAction: Sendable, Equatable {
    public enum Kind: UInt8, Sendable {
        case reveal, openTerminal
    }

    public let kind: Kind
    public let path: String

    public init(kind: Kind, path: String) {
        self.kind = kind
        self.path = path
    }
}

/// The BEAM's answer to one drop_files action (gui_drop_result, 0xB7).
public struct DropResult: Sendable, Equatable {
    public enum Outcome: UInt8, Sendable {
        case attached = 0
        /// Nothing was attached or opened.
        case refused = 1
        case opened = 2
    }

    public let dropID: UInt32
    public let outcome: Outcome
    /// The sentence a screen reader speaks, such as "Attached 2 images" or the refusal notice.
    public let announcement: String
}

// `StatusBarUpdate` and its nested types moved to StatusBarUpdate.swift in the
// MingaProtocol framework. The decoder still constructs it below.

// MARK: - Render command types

/// The BEAM's "a task needs you" alert, or its withdrawal, by the alert's opaque identity.
/// The BEAM decides when to alert: only when a task starts needing you while Minga is in the background.
public enum AgentDesktopNotification: Sendable, Equatable {
    case needsYou(UUID)
    case withdrawn(UUID)
}

/// A decoded render command from the BEAM.
public enum RenderCommand: Sendable {
    /// Opens a frame transaction (#2219): frame_seq is the strictly monotonic
    /// global frame sequence; baseFrameSeq names the frame this transaction's
    /// deltas assume (0 means keyframe). Decoded but ignored for now; staging on
    /// begin/commit lands in a later child.
    ///
    /// The cell-paradigm render commands (clear, draw_text, draw_styled_text,
    /// set_cursor, and the region commands) were retired in protocol_version 2;
    /// all content now flows through gui_window_content (0x80) and the dedicated
    /// gui_* semantic opcodes.
    case beginFrame(frameSeq: UInt32, baseFrameSeq: UInt32, generation: UInt32)
    /// Closes a frame transaction (#2219): frameSeq matches the open begin_frame;
    /// seq is the echoed input correlation sequence (ticket #2215, formerly carried
    /// by batch_end). The frontend presents the frame and resolves keystroke latency
    /// here. 0 means "no correlation".
    case commitFrame(frameSeq: UInt32, seq: UInt32)
    /// Frame-scoped semantic identity. This is presentation correlation, not display telemetry.
    case presentationTarget(PresentationTarget)
    /// Out-of-band registration for one authenticated local operation.
    case presentationOperation(PresentationOperation)
    /// Out-of-band handshake probe sent when the BEAM connects over surviving pipes; handled as a wire-only decode before activation.
    case resetProbe(epoch: UInt32)
    case setCursorShape(CursorShape)
    case setTitle(String)
    case setWindowBg(r: UInt8, g: UInt8, b: UInt8)
    /// set_link_cursor (0x19, #2630): toggles the go-to-definition pointing-hand
    /// cursor while a Cmd+hover link preview is shown. `active` is the 1-byte body.
    case setLinkCursor(active: Bool)
    /// protocol_error (0x18): the BEAM rejected this frontend's handshake
    /// protocol_version, so it carries a UTF-8 reason the frontend shows as a
    /// blocking error instead of decoding a stream it cannot parse (ticket
    /// #2237). Wire format: opcode(1) + len(u16) + UTF-8 message.
    case protocolError(message: String)
    case applicationQuitResponse(ApplicationQuitResponse)
    case agentDesktopNotification(AgentDesktopNotification)
    case guiRequest(NativeFileDialogRequest)
    case guiFileLocationAction(NativeFileLocationAction)
    /// The BEAM's answer to a drop_files action.
    case guiDropResult(DropResult)
    case setFont(family: String, size: UInt16, ligatures: Bool, weight: UInt8)
    case setFontFallback(families: [String])
    case registerFont(id: UInt8, family: String)
    case guiTheme(slots: [(slotId: UInt8, r: UInt8, g: UInt8, b: UInt8)])
    case guiFileTree(version: UInt8, treeFlags: UInt8, treeState: UInt8, generation: UInt32, selectedId: String, treeWidth: UInt16, rootPath: String, errorReason: String, entries: [Wire.FileTreeEntry], empty: Wire.EmptyList? = nil, closeHint: Wire.EmptyListAction? = nil)
    case guiFileTreeSelection(generation: UInt32, selectedId: String, focused: Bool)
    case guiObservatory(visible: Bool, nodeCount: UInt16, nodes: [Wire.ObservatoryNode])
    case guiCompletion(visible: Bool, anchorRow: UInt16, anchorCol: UInt16, selectedIndex: UInt16, selectedItemID: String, items: [Wire.CompletionItem], documentation: [Wire.HoverLine], totalCount: UInt32, matchedCount: UInt32, incomplete: Bool, generation: UInt32)
    case guiCompletionSelection(generation: UInt32, selectedItemID: String, documentation: [Wire.HoverLine])
    case guiWhichKey(Wire.WhichKey)
    case guiStatusBar(StatusBarUpdate)
    case guiPicker(visible: Bool, selectedIndex: UInt16, filteredCount: UInt16, totalCount: UInt16, title: String, query: String, hasPreview: Bool, items: [Wire.PickerItem], modePrefix: String, loadStatus: Wire.PickerLoadStatus, queryGeneration: UInt32, acknowledgedQueryEditSeq: UInt32, activationGeneration: UInt32, listRevision: UInt32 = 0, empty: Wire.EmptyList? = nil, listKeys: Bool = false, keys: [Wire.PickerKey] = [], enterSelects: Bool = false, hints: [Wire.KeyHint] = [], presentation: Wire.PickerPresentation = .popup)
    case guiPickerSelection(generation: UInt32, selectedItemID: UInt32)
    case guiActMenu(Wire.ActMenu?)
    case guiPickerPreview(visible: Bool, lines: [Wire.PickerPreviewLine])
    case guiAgentChat(visible: Bool, status: AgentStatus, model: String, thinkingLevel: String, prompt: String, promptLineCount: UInt8, promptCursorLine: UInt16, promptCursorCol: UInt16, promptMode: EditorMode, promptVisibleRows: UInt8, promptCompletion: Wire.PromptCompletion?, pendingToolName: String?, pendingToolSummary: String, draftAttachmentCount: UInt8 = 0, draftAttachmentOffer: UInt64 = 0, question: AgentQuestionOffer? = nil, stopTarget: AgentStopTarget? = nil, promptPresentation: UInt64 = 0, queueTarget: AgentQueueTarget? = nil, lifecycle: AgentChatLifecycle = .conversation, composerHints: [AgentComposerHint] = [], continueTarget: AgentStopTarget? = nil, promptFocused: Bool = false, title: String = "", contextUsage: AgentContextUsage? = nil, pendingModelChange: String = "", thinkingOptions: [AgentThinkingOption] = [], paneLabel: AgentPaneLabel = .none, modelPill: String = "", paneTarget: AgentPaneTarget? = nil)
    case guiAgentQueue(Wire.AgentQueue?)
    case guiAgentHelp(visible: Bool, groups: [Wire.HelpGroup])
    case guiTasksDrawer(Wire.TasksDrawer)
    case guiTaskReview(Wire.TaskReview)
    case guiDiagnosticsDrawer(Wire.DiagnosticsDrawer)
    case guiOutputDrawer(Wire.OutputDrawer)
    case guiQuickfixDrawer(Wire.QuickfixDrawer)
    /// Resident agent-chat transcript stream (0x86, #2654). `mode` is 0=full_replace, 1=append.
    /// `truncated` marks older messages sitting outside the resident byte-cap window. On append,
    /// `trimFront` messages are first evicted from the store front, then over the remainder
    /// `baseCount` unchanged-leading messages are kept and the `count` entries are upserted;
    /// `baseCount` is the content-hash prefix of the remainder, NOT the client's resident count.
    /// full_replace carries `trimFront`/`baseCount` as 0. Each message carries its stable id in
    /// `beamId`; bodies use the shared agent-chat message body codec.
    case guiAgentTranscript(mode: UInt8, epoch: UInt32, truncated: Bool, trimFront: UInt32, baseCount: UInt32, messages: [Wire.ChatMessage])
    case guiSubagentPeek(Wire.SubagentPeek)
    case guiSubagentPeekTranscript(mode: UInt8, epoch: UInt32, truncated: Bool, trimFront: UInt32, baseCount: UInt32, messages: [Wire.ChatMessage])
    case guiConversationRect(GUICellRect?)
    case guiGutterSeparator(col: UInt16, r: UInt8, g: UInt8, b: UInt8)
    case guiCursorline(row: UInt16, r: UInt8, g: UInt8, b: UInt8)
    case guiGutter(data: Wire.WindowGutterUpdate)
    case guiTextPresentation(windowID: UInt16, presentationID: UInt64)
    case guiWindowContent(data: GUIWindowContent)
    case guiWindowOverlayDelta(data: GUIWindowOverlayDelta)
    case guiWindowViewportDelta(data: GUIWindowRowsDelta)
    case guiWindowRowsDelta(data: GUIWindowRowsDelta)
    case guiResidentSemantics(data: GUIResidentSemanticsUpdate)
    case guiMinibuffer(visible: Bool, mode: MinibufferMode, cursorPos: UInt16, prompt: String, input: String, context: String, selectedIndex: UInt16, totalCandidates: UInt16, candidates: [Wire.MinibufferCandidate], generation: UInt32)
    case guiHoverPopup(visible: Bool, anchorRow: UInt16, anchorCol: UInt16, focused: Bool, scrollOffset: UInt16, lines: [Wire.HoverLine])
    case guiHoverAction(Wire.HoverOffer)
    case guiSignatureHelp(visible: Bool, anchorRow: UInt16, anchorCol: UInt16, activeSignature: UInt8, activeParameter: UInt8, signatures: [Wire.Signature])
    case guiFloatPopup(visible: Bool, width: UInt16, height: UInt16, title: String, lines: [String])
    case clipboardWrite(target: UInt8, text: String)
    case guiIndentGuides(data: IndentGuideData)
    case guiLineSpacing(spacing: Float)
    case guiCursorAnimation(enabled: Bool)
    case guiFocusOwner(Wire.FocusOwner)
    case guiSplitSeparators(borderColor: UInt32, verticals: [Wire.VerticalSeparator], horizontals: [Wire.HorizontalSeparator])
    case guiGitStatus(repoState: UInt8, syncing: Bool, ahead: UInt16, behind: UInt16, branchName: String, entries: [Wire.GitStatusEntry], toast: (message: String, level: UInt8, action: UInt8)?, entryBasePath: String, lastCommitMessage: String, stashCount: UInt16, toastID: UInt64 = 0, panelID: UInt64, commitTargetID: UInt64, empty: Wire.EmptyList? = nil)
    case guiConfigState(Wire.ConfigState)
    case guiMenuBar([Wire.MenuBarItem])
    case guiNotifications([Wire.EditorNotification])
    case guiEditTimeline(visible: Bool, viewingIndex: UInt16, entries: [Wire.TimelineEntry], files: [Wire.TimelineFile], generation: UInt32)
    case guiExtensionOverlay([Wire.ExtensionOverlayEntry])
    case guiExtensionPanel([Wire.ExtensionPanelEntry])
    case guiExtensionRuntime(FrontendExtensionRuntimeMessage)
    case guiSearchState(active: Bool, matchCount: UInt32, currentIndex: UInt32, flags: UInt8, query: String, sessionID: UInt32, acknowledgedEditSeq: UInt32, status: UInt8)
    case guiSidebars(version: UInt8, activeId: String, sidebars: [Wire.SidebarMetadata])
    /// gui_empty_state (0xA5, payload version 2): the project home, shown while no tab is active.
    /// `visible` false means the home is hidden (payload is a single byte).
    /// The header names the project, path, repository status and a note; the sections (recent files or recent projects,
    /// Minga's tasks, next actions) carry semantic rows the frontend lays out.
    case guiEmptyState(visible: Bool, header: Wire.EmptyStateHeader, focusedId: String, sections: [Wire.EmptyStateSection])
}

public extension RenderCommand {
    /// Compatibility constructor for tests and callers that already hold resolved gutter state.
    static func guiGutter(data: Wire.WindowGutter) -> RenderCommand {
        .guiGutter(data: Wire.WindowGutterUpdate(replacing: data))
    }

    static func guiFileTree(version: UInt8, treeFlags: UInt8, treeState: UInt8, selectedId: String, treeWidth: UInt16, rootPath: String, errorReason: String, entries: [Wire.FileTreeEntry]) -> RenderCommand {
        .guiFileTree(version: version, treeFlags: treeFlags, treeState: treeState, generation: 0, selectedId: selectedId, treeWidth: treeWidth, rootPath: rootPath, errorReason: errorReason, entries: entries)
    }

    static func guiFileTreeSelection(selectedId: String, focused: Bool) -> RenderCommand {
        .guiFileTreeSelection(generation: 0, selectedId: selectedId, focused: focused)
    }

    static func guiCompletion(visible: Bool, anchorRow: UInt16, anchorCol: UInt16, selectedIndex: UInt16, selectedItemID: String, items: [Wire.CompletionItem], documentation: [Wire.HoverLine], totalCount: UInt32, matchedCount: UInt32, incomplete: Bool) -> RenderCommand {
        .guiCompletion(visible: visible, anchorRow: anchorRow, anchorCol: anchorCol, selectedIndex: selectedIndex, selectedItemID: selectedItemID, items: items, documentation: documentation, totalCount: totalCount, matchedCount: matchedCount, incomplete: incomplete, generation: 0)
    }

    /// Compatibility constructor for callers that do not provide completion metadata.
    static func guiCompletion(visible: Bool, anchorRow: UInt16, anchorCol: UInt16, selectedIndex: UInt16, items: [Wire.CompletionItem], documentation: [Wire.HoverLine]) -> RenderCommand {
        let selectedItemID = items.indices.contains(Int(selectedIndex)) ? items[Int(selectedIndex)].id : ""
        return .guiCompletion(visible: visible, anchorRow: anchorRow, anchorCol: anchorCol, selectedIndex: selectedIndex, selectedItemID: selectedItemID, items: items, documentation: documentation, totalCount: UInt32(items.count), matchedCount: UInt32(items.count), incomplete: false, generation: 0)
    }
}

// MARK: - Decoder

public indirect enum ProtocolDecodeError: Error, CustomStringConvertible, Sendable {
    case malformed
    case unknownOpcode(UInt8)
    case insufficientData
    case outOfBounds(offset: Int, required: Int, remaining: Int)
    case resource(FrameResourceError)
    case frameFailure(cause: ProtocolDecodeError, envelope: FrameEnvelope?)
    case commandFailed(opcode: UInt8, offset: Int, remaining: Int, cause: ProtocolDecodeError)
    /// A row's source-line count disagrees with its row type.
    case rowSourceLineMismatch(rowType: GUIVisualRowType, sourceLines: UInt32)

    public var description: String {
        switch self {
        case .malformed:
            return "malformed"
        case .rowSourceLineMismatch(let rowType, let sourceLines):
            return "row type \(rowType) cannot stand for \(sourceLines) source lines"
        case .unknownOpcode(let opcode):
            return String(format: "unknown opcode 0x%02X", opcode)
        case .insufficientData:
            return "insufficient data"
        case .outOfBounds(let offset, let required, let remaining):
            return "out of bounds at offset \(offset) (required=\(required), remaining=\(remaining))"
        case .resource(let error):
            return "frame resource policy: \(error)"
        case .frameFailure(let cause, _):
            return cause.description
        case .commandFailed(let opcode, let offset, let remaining, let cause):
            return String(format: "opcode 0x%02X at offset %d failed with %@ (remaining=%d)", opcode, offset, String(describing: cause), remaining)
        }
    }

    public var isResourceFailure: Bool {
        switch self {
        case .resource: true
        case .frameFailure(let cause, _), .commandFailed(_, _, _, let cause): cause.isResourceFailure
        default: false
        }
    }

    public var frameEnvelope: FrameEnvelope? {
        if case .frameFailure(_, let envelope) = self { return envelope }
        return nil
    }

    public var unwrappedFrameFailure: ProtocolDecodeError {
        if case .frameFailure(let cause, _) = self { return cause }
        return self
    }

    func contextualized(opcode: UInt8, offset: Int, remaining: Int) -> ProtocolDecodeError {
        switch self {
        case .commandFailed, .frameFailure:
            return self
        case .malformed, .unknownOpcode, .insufficientData, .outOfBounds, .resource, .rowSourceLineMismatch:
            return .commandFailed(opcode: opcode, offset: offset, remaining: remaining, cause: self)
        }
    }
}

extension RenderCommand {
    /// The commands whose effect (title, window background, clipboard, font, font fallback, protocol error, quit response, agent desktop notification) the shared Rust core produces. `decodeFrame` sizes and validates them but leaves them out of the frame Swift stages.
    public var isCoreShellEffect: Bool {
        switch self {
        case .setTitle, .setWindowBg, .clipboardWrite, .setFont, .setFontFallback, .protocolError,
             .applicationQuitResponse, .agentDesktopNotification:
            return true
        default:
            return false
        }
    }
}

/// Decodes and validates one complete `{:packet, 4}` payload transactionally.
///
/// Command values are accumulated locally and become observable only after the
/// final byte succeeds. This prevents partial frame application when a later
/// command is malformed or unknown.
///
/// Shell effects (`RenderCommand.isCoreShellEffect`) are validated but left out of the frame by default, because the app takes them only from the shared Rust core. `includeCoreShellEffects` keeps them for decoder parity tests and harness clients.
public func decodeFrame(
    from data: Data,
    collectOwnedMetrics: Bool = false,
    policy: FrameResourcePolicy = .default,
    reservationProbe: FrameResourceUsageBuilder.ReservationProbe? = nil,
    includeCoreShellEffects: Bool = false
) throws -> DecodedFrame {
    guard data.count <= policy.wire.payloadBytes else {
        throw ProtocolDecodeError.frameFailure(
            cause: .resource(.wirePayloadLimitExceeded(
                requested: data.count, limit: policy.wire.payloadBytes
            )),
            envelope: nil
        )
    }

    let usage = FrameResourceUsageBuilder(
        limit: policy.decode.weight, reservationProbe: reservationProbe
    )
    var envelope: FrameEnvelope?
    do {
        return try FrameDecodeAccounting.withUsage(
            usage, residentLimit: policy.resident.weightPerWindow
        ) {
            let clock = ContinuousClock()
            let started = clock.now
            var cursor = ByteCursor(data)
            var commands: [DecodedCommand] = []
            var ownedMetrics = DecoderOwnedMetrics()

            while !cursor.isAtEnd {
                let commandOffset = cursor.offset
                let commandStartWeight = usage.checkpoint()
                let opcode: UInt8
                do {
                    opcode = try cursor.readUInt8()
                    // Admission precedes command decoding and all command-owned materialization.
                    try usage.reserve(.commands, 1)
                } catch let error as FrameResourceError {
                    throw ProtocolDecodeError.resource(error)
                } catch let error as ByteCursor.BoundsError {
                    throw ProtocolDecodeError.outOfBounds(
                        offset: error.offset, required: error.required, remaining: error.remaining
                    )
                }

                let commandAndSize: (RenderCommand?, Int)
                do {
                    commandAndSize = try decodeCommand(data: data, offset: commandOffset)
                } catch let error as ProtocolDecodeError {
                    throw error.contextualized(
                        opcode: opcode, offset: commandOffset,
                        remaining: data.count - commandOffset
                    )
                } catch let error as FrameResourceError {
                    throw ProtocolDecodeError.resource(error).contextualized(
                        opcode: opcode, offset: commandOffset,
                        remaining: data.count - commandOffset
                    )
                }

                let (command, size) = commandAndSize
                guard size > 0 else { throw ProtocolDecodeError.malformed }
                do {
                    try cursor.advance(by: size - 1)
                } catch let error as ByteCursor.BoundsError {
                    throw ProtocolDecodeError.outOfBounds(
                        offset: error.offset, required: error.required, remaining: error.remaining
                    ).contextualized(
                        opcode: opcode, offset: commandOffset,
                        remaining: data.count - commandOffset
                    )
                }
                // Shell effects come only from the shared Rust core (MingaCoreSession effects), so the frame Swift stages never carries them.
                if let command, includeCoreShellEffects || !command.isCoreShellEffect {
                    if commandOffset == 0,
                       case .beginFrame(let frameSeq, let baseFrameSeq, let generation) = command {
                        envelope = FrameEnvelope(
                            generation: generation, frameSeq: frameSeq,
                            baseFrameSeq: baseFrameSeq
                        )
                    }
                    if collectOwnedMetrics { ownedMetrics.record(command) }
                    // Child-local scratch is published only after the complete command validated.
                    try FrameDecodeAccounting.reserve(.arrayEntries, 1)
                    let commandWeight = try usage.weight.subtracting(commandStartWeight)
                    commands.append(DecodedCommand(
                        command: command, opcode: opcode, resourceWeight: commandWeight
                    ))
                }
            }

            if collectOwnedMetrics { ownedMetrics.recordFrameCommandStorage(count: commands.count) }
            return DecodedFrame(
                commands: commands,
                envelope: envelope,
                resourceWeight: usage.weight,
                metrics: FrameDecodeMetrics(
                    packetBytes: data.count,
                    bytesCopied: collectOwnedMetrics ? ownedMetrics.bytesCopied : -1,
                    allocations: collectOwnedMetrics ? ownedMetrics.allocations : -1,
                    decodeDuration: started.duration(to: clock.now),
                    actorHopCount: 0
                )
            )
        }
    } catch let error as ProtocolDecodeError {
        throw ProtocolDecodeError.frameFailure(cause: error, envelope: envelope)
    } catch let error as FrameResourceError {
        throw ProtocolDecodeError.frameFailure(cause: .resource(error), envelope: envelope)
    }
}

/// Compatibility adapter for tests and harness clients. Delivery is atomic:
/// handlers run only after the entire packet has decoded successfully. It keeps shell effects, so it reports every command on the wire.
public func decodeCommands(from data: Data, handler: (RenderCommand) -> Void) throws {
    let frame = try decodeCompatibilityFrame(from: data)
    for decoded in frame.commands {
        handler(decoded.command)
    }
}

/// Compatibility adapter that also reports command wire opcodes.
public func decodeCommands(from data: Data, handler: (RenderCommand, UInt8) -> Void) throws {
    let frame = try decodeCompatibilityFrame(from: data)
    for decoded in frame.commands {
        handler(decoded.command, decoded.opcode)
    }
}

private func decodeCompatibilityFrame(from data: Data) throws -> DecodedFrame {
    do {
        return try decodeFrame(from: data, includeCoreShellEffects: true)
    } catch let error as ProtocolDecodeError {
        throw error.unwrappedFrameFailure
    }
}

/// Decodes a single known command at the given offset.
/// Returns the decoded command (nil for known non-rendering opcodes) and bytes consumed.
/// Unknown commands always fail closed, including size-framed high opcodes.
public func decodeCommand(data: Data, offset: Int) throws -> (RenderCommand?, Int) {
    guard offset >= data.startIndex, offset < data.endIndex else {
        throw ProtocolDecodeError.insufficientData
    }

    var packetCursor = try ByteCursor(data, range: offset..<data.endIndex)
    let opcode = try packetCursor.readUInt8()

    // Data slicing is a bounded view. Unlike Array(data[offset...]), this does
    // not materialize the unconsumed packet tail.
    switch commandSize(data[offset...]) {
    case .sized(let size):
        do {
            let (command, decodedSize) = try decodeCommandForRenderingChecked(data: data, offset: offset)
            guard decodedSize == size else { throw ProtocolDecodeError.malformed }
            return (command, size)
        } catch ProtocolDecodeError.unknownOpcode(let unknownOpcode) {
            guard swiftSkippedOpcodes[unknownOpcode] != nil else {
                throw ProtocolDecodeError.unknownOpcode(unknownOpcode)
            }
            // Only schema-declared skips may use generated framing without decoding.
            return (nil, size)
        }
    case .custom:
        return try decodeCommandForRenderingChecked(data: data, offset: offset)
    case .incomplete:
        throw ProtocolDecodeError.insufficientData
    case .unknown:
        throw ProtocolDecodeError.unknownOpcode(opcode)
    }
}

private func decodeCommandForRenderingChecked(data: Data, offset: Int) throws -> (RenderCommand?, Int) {
    do {
        return try decodeCommandForRendering(data: data, offset: offset)
    } catch let error as ByteCursor.BoundsError {
        throw ProtocolDecodeError.outOfBounds(
            offset: error.offset,
            required: error.required,
            remaining: error.remaining
        )
    }
}

private func decodeCommandForRendering(data: Data, offset: Int) throws -> (RenderCommand?, Int) {
    guard offset < data.count else {
        throw ProtocolDecodeError.insufficientData
    }

    guard let opcode = SwiftRequiredOpcode(rawValue: data[offset]) else {
        throw ProtocolDecodeError.unknownOpcode(data[offset])
    }
    let rest = offset + 1

    switch opcode {
    case .applicationQuitResponse: return try decodeApplicationQuitResponseCommand(data: data, rest: rest)
    case .guiRequest: return try decodeGUIRequestCommand(data: data, rest: rest)
    case .guiFileLocationAction: return try decodeGUIFileLocationActionCommand(data: data, rest: rest)
    case .guiDropResult: return try decodeGUIDropResultCommand(data: data, rest: rest)
    case .beginFrame: return try decodeBeginFrameCommand(data: data, rest: rest)
    case .commitFrame: return try decodeCommitFrameCommand(data: data, rest: rest)
    case .presentationTarget: return try decodePresentationTargetCommand(data: data, rest: rest)
    case .presentationOperation: return try decodePresentationOperationCommand(data: data, rest: rest)
    case .resetProbe:
        guard data.count >= rest + 4 else { throw ProtocolDecodeError.malformed }
        return (.resetProbe(epoch: try readU32(data, rest)), 5)
    case .agentDesktopNotification: return try decodeAgentDesktopNotificationCommand(data: data, rest: rest)
    case .setCursorShape:
        guard data.count >= rest + 1 else { throw ProtocolDecodeError.malformed }
        let shape = CursorShape(rawValue: data[rest]) ?? .block
        return (.setCursorShape(shape), 2)
    case .setTitle:
        guard data.count >= rest + 2 else { throw ProtocolDecodeError.malformed }
        let titleLen = Int(try readU16(data, rest))
        guard data.count >= rest + 2 + titleLen else { throw ProtocolDecodeError.malformed }
        let titleData = data[(rest + 2)..<(rest + 2 + titleLen)]
        let title = try decodeUTF8(titleData) ?? ""
        return (.setTitle(title), 1 + 2 + titleLen)
    case .setWindowBG:
        guard data.count >= rest + 3 else { throw ProtocolDecodeError.malformed }
        return (.setWindowBg(r: data[rest], g: data[rest + 1], b: data[rest + 2]), 4)
    case .setLinkCursor:
        guard data.count >= rest + 1 else { throw ProtocolDecodeError.malformed }
        return (.setLinkCursor(active: data[rest] != 0), 2)
    case .setFont:
        // size:2, weight:1, ligatures:1, name_len:2 = 6 bytes after opcode
        guard data.count >= rest + 6 else { throw ProtocolDecodeError.malformed }
        let fontSize = try readU16(data, rest)
        let weight = data[rest + 2]
        let ligatures = data[rest + 3] != 0
        let nameLen = Int(try readU16(data, rest + 4))
        guard data.count >= rest + 6 + nameLen else { throw ProtocolDecodeError.malformed }
        let nameData = data[(rest + 6)..<(rest + 6 + nameLen)]
        let family = try decodeUTF8(nameData) ?? "Menlo"
        return (.setFont(family: family, size: fontSize, ligatures: ligatures, weight: weight), 1 + 6 + nameLen)
    case .setFontFallback: return try decodeSetFontFallbackCommand(data: data, rest: rest)
    case .registerFont:
        // font_id:1, name_len:2, name:bytes
        guard data.count >= rest + 3 else { throw ProtocolDecodeError.malformed }
        let fontId = data[rest]
        let nameLen = Int(try readU16(data, rest + 1))
        guard data.count >= rest + 3 + nameLen else { throw ProtocolDecodeError.malformed }
        let nameData = data[(rest + 3)..<(rest + 3 + nameLen)]
        let family = try decodeUTF8(nameData) ?? "Menlo"
        return (.registerFont(id: fontId, family: family), 1 + 3 + nameLen)
    case .guiConfigState: return try decodeGUIConfigStateCommand(data: data, rest: rest)
    case .guiMenuBar: return try decodeGUIMenuBarCommand(data: data, rest: rest)
    case .guiNotifications: return try decodeGUINotificationsCommand(data: data, rest: rest)
    case .guiEmptyState: return try decodeGUIEmptyStateCommand(data: data, rest: rest)
    case .guiFileTree: return try decodeGUIFileTreeCommand(data: data, rest: rest)
    case .guiObservatory: return try decodeGUIObservatoryCommand(data: data, rest: rest)
    case .guiFileTreeSelection: return try decodeGUIFileTreeSelectionCommand(data: data, rest: rest)
    case .guiTheme: return try decodeGUIThemeCommand(data: data, rest: rest)
    case .guiCompletion: return try decodeGUICompletionCommand(data: data, offset: offset, rest: rest)
    case .guiCompletionSelection: return try decodeGUICompletionSelectionCommand(data: data, rest: rest)
    case .guiWhichKey: return try decodeGUIWhichKeyCommand(data: data, offset: offset, rest: rest)
    case .guiWhichKeyPanel: return try decodeGUIWhichKeyPanelCommand(data: data, rest: rest)
    case .guiStatusBar: return try decodeGUIStatusBarCommand(data: data, offset: offset, rest: rest)
    case .guiPicker: return try decodeGUIPickerCommand(data: data, offset: offset, rest: rest)
    case .guiPickerSelection: return try decodeGUIPickerSelectionCommand(data: data, rest: rest)
    case .guiPickerPreview: return try decodeGUIPickerPreviewCommand(data: data, offset: offset, rest: rest)
    case .guiAgentChat: return try decodeGUIAgentChatCommand(data: data, offset: offset, rest: rest)
    case .guiAgentHelp: return try decodeGUIAgentHelpCommand(data: data, rest: rest)
    case .guiSurfaceLayout: return try decodeGUISurfaceLayoutCommand(data: data, offset: offset, rest: rest)
    case .guiSubagentPeek: return try decodeGUISubagentPeekCommand(data: data, rest: rest)
    case .guiAgentTranscript: return try decodeGUIAgentTranscriptCommand(data: data, rest: rest, isSubagentPeek: false)
    case .guiSubagentPeekTranscript: return try decodeGUIAgentTranscriptCommand(data: data, rest: rest, isSubagentPeek: true)
    case .guiGutterSep:
        // col:2, r:1, g:1, b:1 = 5 bytes after opcode
        guard data.count >= rest + 5 else { throw ProtocolDecodeError.malformed }
        let col = try readU16(data, rest)
        return (.guiGutterSeparator(col: col, r: data[rest + 2], g: data[rest + 3], b: data[rest + 4]), 6)
    case .guiCursorline:
        // row:2, r:1, g:1, b:1 = 5 bytes after opcode
        guard data.count >= rest + 5 else { throw ProtocolDecodeError.malformed }
        let row = try readU16(data, rest)
        return (.guiCursorline(row: row, r: data[rest + 2], g: data[rest + 3], b: data[rest + 4]), 6)
    case .guiGutter: return try decodeGUIGutterCommand(data: data, offset: offset, rest: rest)
    case .guiTextPresentation:
        guard data.count >= offset + 11 else { throw ProtocolDecodeError.malformed }
        return (.guiTextPresentation(windowID: try readU16(data, rest), presentationID: try readU64(data, rest + 2)), 11)
    case .guiWindowContent: return try decodeGUIWindowContentCommand(data: data, rest: rest)
    case .guiWindowOverlayDelta: return try decodeGUIWindowOverlayDeltaCommand(data: data, offset: offset, rest: rest)
    case .guiWindowViewportDelta:
        let (delta, consumed) = try decodeWindowRowsDelta(data: data, offset: offset, allowsRowSplices: false)
        return (.guiWindowViewportDelta(data: delta), consumed)
    case .guiWindowRowsDelta:
        let (delta, consumed) = try decodeWindowRowsDelta(data: data, offset: offset, allowsRowSplices: true)
        return (.guiWindowRowsDelta(data: delta), consumed)
    case .guiResidentSemantics:
        let (semantics, consumed) = try decodeResidentSemantics(data: data, offset: offset)
        return (.guiResidentSemantics(data: semantics), consumed)
    case .guiMinibuffer: return try decodeGUIMinibufferCommand(data: data, offset: offset, rest: rest)
    case .guiHoverPopup: return try decodeGUIHoverPopupCommand(data: data, offset: offset, rest: rest)
    case .guiHoverAction: return try decodeGUIHoverActionCommand(data: data, rest: rest)
    case .guiSignatureHelp: return try decodeGUISignatureHelpCommand(data: data, offset: offset, rest: rest)
    case .guiFloatPopup: return try decodeGUIFloatPopupCommand(data: data, offset: offset, rest: rest)
    case .guiSplitSeparators: return try decodeGUISplitSeparatorsCommand(data: data, offset: offset, rest: rest)
    case .guiGitStatus: return try decodeGUIGitStatusCommand(data: data, offset: offset, rest: rest)
    case .guiIndentGuides: return try decodeGUIIndentGuidesCommand(data: data, rest: rest)
    case .guiLineSpacing: return try decodeGUILineSpacingCommand(data: data, rest: rest)
    case .guiCursorAnimation: return try decodeGUICursorAnimationCommand(data: data, rest: rest)
    case .guiFocusOwner: return try decodeGUIFocusOwnerCommand(data: data, rest: rest)
    case .guiActMenu: return try decodeGUIActMenuCommand(data: data, rest: rest)
    case .guiAgentQueue: return try decodeGUIAgentQueueCommand(data: data, rest: rest)
    case .guiTaskReview: return try decodeGUITaskReviewCommand(data: data, rest: rest)
    case .guiTasksDrawer: return try decodeGUITasksDrawerCommand(data: data, rest: rest)
    case .guiDiagnosticsDrawer: return try decodeGUIDiagnosticsDrawerCommand(data: data, rest: rest)
    case .guiQuickfixDrawer: return try decodeGUIQuickfixDrawerCommand(data: data, rest: rest)
    case .guiOutputDrawer: return try decodeGUIOutputDrawerCommand(data: data, rest: rest)
    case .guiEditTimeline: return try decodeGUIEditTimelineCommand(data: data, rest: rest)
    case .guiExtensionOverlay: return try decodeGUIExtensionOverlayCommand(data: data, rest: rest)
    case .guiExtensionPanel: return try decodeGUIExtensionPanelCommand(data: data, rest: rest)
    case .guiExtensionRuntime: return try decodeGUIExtensionRuntimeCommand(data: data, rest: rest)
    case .guiSearchState: return try decodeGUISearchStateCommand(data: data, rest: rest)
    case .guiSidebars: return try decodeGUISidebarsCommand(data: data, rest: rest)
    case .clipboardWrite:
        // Forward-compatible format: opcode(1) + payload_length(4) + target(1) + text_len(4) + text
        guard data.count >= rest + 4 else { throw ProtocolDecodeError.malformed }
        let payloadLen = Int(try readU32(data, rest))
        guard payloadLen >= 5, data.count >= rest + 4 + payloadLen else { throw ProtocolDecodeError.malformed }
        let payloadStart = rest + 4
        let target = data[payloadStart]
        let textLen = Int(try readU32(data, payloadStart + 1))
        guard payloadLen == 5 + textLen else { throw ProtocolDecodeError.malformed }
        let textData = data[(payloadStart + 5)..<(payloadStart + 5 + textLen)]
        let text = try decodeUTF8(textData) ?? ""
        return (.clipboardWrite(target: target, text: text), 1 + 4 + payloadLen)
    case .protocolError:
        // protocol_error: opcode(1) + message_len(2) + UTF-8 message. The BEAM
        // emits it when this frontend's handshake protocol_version does not match
        // the BEAM's, so the frontend shows a blocking error instead of decoding
        // a stream it cannot parse (ticket #2237).
        guard data.count >= rest + 2 else { throw ProtocolDecodeError.malformed }
        let messageLen = Int(try readU16(data, rest))
        guard data.count >= rest + 2 + messageLen else { throw ProtocolDecodeError.malformed }
        let messageData = data[(rest + 2)..<(rest + 2 + messageLen)]
        let message = try decodeUTF8(messageData) ?? ""
        return (.protocolError(message: message), 1 + 2 + messageLen)
    }
}

private func decodeApplicationQuitResponseCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    guard data.count >= rest + 2 else { throw ProtocolDecodeError.malformed }
    let payloadLength = Int(try readU16(data, rest))
    let payloadStart = rest + 2
    let payloadEnd = payloadStart + payloadLength
    guard data.count >= payloadEnd, payloadLength >= 11 else {
        throw ProtocolDecodeError.malformed
    }

    let requestID = try readU32(data, payloadStart)
    guard let outcome = ApplicationQuitResponse.Outcome(rawValue: data[payloadStart + 4]) else {
        throw ProtocolDecodeError.malformed
    }
    let dirtyCount = try readU16(data, payloadStart + 5)
    let nameLength = Int(try readU16(data, payloadStart + 7))
    let nameStart = payloadStart + 9
    let nameEnd = nameStart + nameLength
    guard nameEnd + 2 <= payloadEnd else { throw ProtocolDecodeError.malformed }
    let detailLength = Int(try readU16(data, nameEnd))
    let detailStart = nameEnd + 2
    let detailEnd = detailStart + detailLength
    guard detailEnd == payloadEnd else { throw ProtocolDecodeError.malformed }
    guard let bufferName = try decodeUTF8(data[nameStart..<nameEnd]),
          let detail = try decodeUTF8(data[detailStart..<detailEnd]) else {
        throw ProtocolDecodeError.malformed
    }

    return (
        .applicationQuitResponse(
            ApplicationQuitResponse(
                requestID: requestID,
                outcome: outcome,
                dirtyCount: dirtyCount,
                bufferName: bufferName,
                detail: detail
            )
        ),
        3 + payloadLength
    )
}

private func decodeGUIRequestCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    guard data.count >= rest + 2 else { throw ProtocolDecodeError.malformed }
    let payloadLength = Int(try readU16(data, rest))
    let payloadStart = rest + 2
    let payloadEnd = payloadStart + payloadLength
    guard data.count >= payloadEnd, payloadLength >= 7 else {
        throw ProtocolDecodeError.malformed
    }

    let requestID = try readU32(data, payloadStart)
    guard let kind = NativeFileDialogRequest.Kind(rawValue: data[payloadStart + 4]) else {
        throw ProtocolDecodeError.malformed
    }
    let pathLength = Int(try readU16(data, payloadStart + 5))
    let pathStart = payloadStart + 7
    let pathEnd = pathStart + pathLength
    guard pathEnd == payloadEnd,
          let suggestedPath = try decodeUTF8(data[pathStart..<pathEnd]) else {
        throw ProtocolDecodeError.malformed
    }

    return (
        .guiRequest(NativeFileDialogRequest(
            requestID: requestID,
            kind: kind,
            suggestedPath: suggestedPath
        )),
        3 + payloadLength
    )
}

private func decodeGUIFileLocationActionCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    var header = try ByteCursor(data, range: rest..<data.endIndex)
    let payloadLength = Int(try header.readUInt16())
    var payload = try header.readSubcursor(count: payloadLength)
    guard let kind = NativeFileLocationAction.Kind(rawValue: try payload.readUInt8()) else {
        throw ProtocolDecodeError.malformed
    }
    let path = try payload.readString(count: Int(try payload.readUInt16()))
    guard payload.isAtEnd, path.hasPrefix("/"), !path.utf8.contains(0) else {
        throw ProtocolDecodeError.malformed
    }
    return (.guiFileLocationAction(.init(kind: kind, path: path)), 3 + payloadLength)
}

private func decodeGUIDropResultCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    // gui_drop_result: len(u32) + drop_id(u32) outcome(u8) announcement(string16).
    var header = try ByteCursor(data, range: rest..<data.endIndex)
    let payloadLength = Int(try header.readUInt32())
    var payload = try header.readSubcursor(count: payloadLength)
    let dropID = try payload.readUInt32()
    guard let outcome = DropResult.Outcome(rawValue: try payload.readUInt8()) else {
        throw ProtocolDecodeError.malformed
    }
    let announcement = try payload.readString(count: Int(try payload.readUInt16()))
    guard payload.isAtEnd else { throw ProtocolDecodeError.malformed }
    return (.guiDropResult(.init(dropID: dropID, outcome: outcome, announcement: announcement)), 5 + payloadLength)
}

private func decodeBeginFrameCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    // begin_frame (#2739): <opcode, frame_seq:u32, base_frame_seq:u32, generation:u32>.
    guard data.count >= rest + 12 else { throw ProtocolDecodeError.malformed }
    let frameSeq = try readU32(data, rest)
    let baseFrameSeq = try readU32(data, rest + 4)
    let generation = try readU32(data, rest + 8)
    return (.beginFrame(frameSeq: frameSeq, baseFrameSeq: baseFrameSeq, generation: generation), 13)
}

private func decodeCommitFrameCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    // commit_frame (#2219): <opcode, frame_seq:u32, input_seq:u32>. input_seq is
    // the echoed input correlation sequence (ticket #2215, formerly batch_end).
    guard data.count >= rest + 8 else { throw ProtocolDecodeError.malformed }
    let frameSeq = try readU32(data, rest)
    let seq = try readU32(data, rest + 4)
    return (.commitFrame(frameSeq: frameSeq, seq: seq), 9)
}

private func decodePresentationTargetCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    guard data.count >= rest + 15 else { throw ProtocolDecodeError.malformed }
    let focus = data[rest + 14]
    guard focus <= 1 else { throw ProtocolDecodeError.malformed }
    return (
        .presentationTarget(PresentationTarget(
            token: try readU64(data, rest),
            windowID: try readU16(data, rest + 8),
            applicationRevision: try readU32(data, rest + 10),
            focusRequired: focus == 1
        )),
        16
    )
}

private func decodePresentationOperationCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    guard data.count >= rest + 23 else { throw ProtocolDecodeError.malformed }
    let postcondition = data[rest + 22]
    guard postcondition == 1 else { throw ProtocolDecodeError.malformed }
    return (
        .presentationOperation(PresentationOperation(
            operationID: try readU64(data, rest),
            targetToken: try readU64(data, rest + 8),
            windowID: try readU16(data, rest + 16),
            applicationRevision: try readU32(data, rest + 18),
            focusRequired: true
        )),
        24
    )
}

private func decodeAgentDesktopNotificationCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    guard data.endIndex >= rest + 17 else { throw ProtocolDecodeError.malformed }
    let id = data.withUnsafeBytes {
        UUID(uuid: $0.loadUnaligned(fromByteOffset: rest + 1 - data.startIndex, as: uuid_t.self))
    }
    let notification: AgentDesktopNotification
    switch data[rest] {
    case 1: notification = .needsYou(id)
    case 2: notification = .withdrawn(id)
    case 3, 4, 5: return (nil, 18) // Terminal-only delivery, never a native notification.
    default: throw ProtocolDecodeError.malformed
    }
    return (.agentDesktopNotification(notification), 18)
}

private func decodeSetFontFallbackCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    // count:1, then count * (name_len:2, name:bytes)
    guard data.count >= rest + 1 else { throw ProtocolDecodeError.malformed }
    let count = Int(data[rest])
    var families: [String] = []
    var offset = rest + 1
    for _ in 0..<count {
        guard data.count >= offset + 2 else { throw ProtocolDecodeError.malformed }
        let nameLen = Int(try readU16(data, offset))
        offset += 2
        guard data.count >= offset + nameLen else { throw ProtocolDecodeError.malformed }
        let nameData = data[offset..<(offset + nameLen)]
        let name = try decodeUTF8(nameData) ?? ""
        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        families.append(name)
        offset += nameLen
    }
    return (.setFontFallback(families: families), offset - rest + 1)
}
