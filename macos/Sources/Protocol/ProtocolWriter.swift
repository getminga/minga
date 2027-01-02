/// The transport writer: it sends the GUI's actions to the BEAM over stdout.
///
/// The shared Rust core (`MingaOutboundEncoder`) builds every packet's bytes, length prefix included (`{:packet, 4}` framing). The writer only queues them on a serial write queue and drains stdout asynchronously, so UI threads never block behind pipe backpressure.

import Darwin
import Foundation
import os
import MingaProtocol
import MingaRustCore
import MingaUI

/// Thread-safe writer of `{:packet, 4}` framed packets to stdout.
///
/// Uses POSIX `write()` instead of `FileHandle.write()` to avoid
/// `NSFileHandleOperationException` (ObjC exception) on broken pipes.
/// ObjC exceptions cannot be caught from Swift, so `FileHandle.write()`
/// to a dead pipe zombifies the app (beachball). POSIX `write()` returns
/// -1 with `errno = EPIPE`, which becomes one terminal transport failure.
package enum OutboundTransportFailure: Equatable, Sendable {
    case capacityExhausted(limit: Int, attemptedFrameBytes: Int)
    case frameTooLarge(limit: Int, payloadBytes: Int)
    case peerDisconnected
    case writeFailed(errorCode: Int32)

    package var userFacingMessage: String {
        switch self {
        case .capacityExhausted(let limit, let attemptedFrameBytes):
            let cause = "The \(attemptedFrameBytes)-byte frame did not fit in the configured \(limit)-byte queue."
            return "Minga stopped accepting input. " + cause + " Restart the editor core before continuing."
        case .frameTooLarge(let limit, let payloadBytes):
            let cause = "The \(payloadBytes)-byte outbound payload exceeded the \(limit)-byte protocol limit."
            return "Minga stopped accepting input. " + cause + " Restart the editor core before continuing."
        case .peerDisconnected:
            return "The editor connection closed unexpectedly."
        case .writeFailed(let errorCode):
            let detail = "Minga lost its connection to the editor core while sending an outbound frame "
                + "(write error \(errorCode))."
            return detail + " Restart the editor core before continuing."
        }
    }
}

package struct OutboundTransportFailureReport: Equatable, Sendable {
    package let failure: OutboundTransportFailure
    package let undeliveredDurableFrameCount: Int
    package let undeliveredDurableByteCount: Int

    package init(
        failure: OutboundTransportFailure,
        undeliveredDurableFrameCount: Int,
        undeliveredDurableByteCount: Int
    ) {
        self.failure = failure
        self.undeliveredDurableFrameCount = undeliveredDurableFrameCount
        self.undeliveredDurableByteCount = undeliveredDurableByteCount
    }

    package var userFacingMessage: String {
        guard undeliveredDurableFrameCount > 0 else { return failure.userFacingMessage }
        let summary = "Undelivered accepted input: \(undeliveredDurableFrameCount) durable frames, "
            + "\(undeliveredDurableByteCount) bytes."
        return failure.userFacingMessage + " " + summary
    }
}

/// An input action rejected before transport admission; the connection remains usable.
package enum OutboundInputRejection: Equatable, Sendable {
    case pasteTooLarge(limitBytes: Int, attemptedBytes: Int)

    package var userFacingMessage: String {
        switch self {
        case .pasteTooLarge(let limitBytes, let attemptedBytes):
            return "Minga did not insert the clipboard text. Its UTF-8 encoding is \(attemptedBytes) bytes; the current limit is \(limitBytes) bytes."
        }
    }
}

package enum OutboundTransportInitializationError: Error, Equatable {
    case nonBlockingSetupFailed(errorCode: Int32)

    package var userFacingMessage: String {
        switch self {
        case .nonBlockingSetupFailed(let errorCode):
            return "Minga could not configure nonblocking input transport (error \(errorCode))."
        }
    }
}

/// Writes the packets the shared Rust core encodes to the BEAM's stdin, in order, without blocking the caller.
package final class ProtocolWriter: OutboundActionEncoding, @unchecked Sendable {
    // @unchecked: mutable transport state is confined to the serial `writeQueue`, which the compiler cannot see.
    package enum DisconnectReason: Sendable {
        case expectedTeardown
        case unexpectedPeerClosure
    }

    private enum CoalescingClass: Equatable, Sendable {
        case viewportResize
        case nativePresentationObservation
    }

    private enum DeliveryPolicy: Equatable, Sendable {
        case durable
        case diagnostic
        case coalescing(CoalescingClass)
    }

    private struct QueuedFrame: Sendable {
        let bytes: Data
        let deliveryPolicy: DeliveryPolicy
        var writeOffset: Int = 0

        var remainingByteCount: Int { bytes.count - writeOffset }
    }

    package typealias WriteOperation = @Sendable (Int32, UnsafeRawPointer, Int) -> Int
    package typealias NonBlockingSetupOperation = @Sendable (Int32) -> Int32?

    private let fd: Int32
    private let writeQueue = DispatchQueue(label: "minga.encoder.write", qos: .userInteractive)
    private let writeQueueKey = DispatchSpecificKey<Void>()
    private let maxBufferSize: Int
    private let maximumPayloadSize: Int
    private let retryDelay: DispatchTimeInterval?
    private let writeOperation: WriteOperation
    private let onTransportFailure: @MainActor @Sendable (OutboundTransportFailureReport) -> Void
    private let onInputRejection: @MainActor @Sendable (OutboundInputRejection) -> Void
    private let maximumWriteCallsPerDrainPass = 32

    /// All mutable transport state is confined to `writeQueue`.
    private var connected: Bool = true
    private var queuedFrames: [QueuedFrame] = []
    private var firstQueuedFrameIndex: Int = 0
    private var bufferSize: Int = 0
    private var drainPassScheduled: Bool = false
    private var drainRetryScheduled: Bool = false
    private var terminalFailureReported: Bool = false
    private var lastAdmissionRejection: OutboundActionRejection?

    /// Creates an encoder. Defaults to stdout for production use.
    /// Pass a pipe's write handle for testing binary layout.
    package init(
        output: FileHandle = .standardOutput,
        maxBufferSize: Int = Int(RESOURCE_MAX_FRAME_BYTES) + 4,
        maximumPayloadSize: Int = Int(RESOURCE_MAX_FRAME_BYTES),
        retryDelay: DispatchTimeInterval? = .milliseconds(10),
        nonBlockingSetupOperation: @escaping NonBlockingSetupOperation = ProtocolWriter.configureNonBlocking,
        writeOperation: @escaping WriteOperation = { fileDescriptor, pointer, count in
            Darwin.write(fileDescriptor, pointer, count)
        },
        onTransportFailure: @escaping @MainActor @Sendable (OutboundTransportFailureReport) -> Void = { _ in },
        onInputRejection: @escaping @MainActor @Sendable (OutboundInputRejection) -> Void = { _ in }
    ) throws {
        if let errorCode = nonBlockingSetupOperation(output.fileDescriptor) {
            throw OutboundTransportInitializationError.nonBlockingSetupFailed(errorCode: errorCode)
        }
        self.fd = output.fileDescriptor
        self.maxBufferSize = maxBufferSize
        self.maximumPayloadSize = maximumPayloadSize
        self.retryDelay = retryDelay
        self.writeOperation = writeOperation
        self.onTransportFailure = onTransportFailure
        self.onInputRejection = onInputRejection
        writeQueue.setSpecific(key: writeQueueKey, value: ())
    }

    /// Encode and admit one typed outbound action.
    @discardableResult
    package func send(_ action: OutboundAction) -> OutboundActionResult {
        if let rejection = preflight(action) {
            if case .paste = action,
               case .payloadTooLarge(let limitBytes, let attemptedBytes) = rejection {
                let callback = onInputRejection
                MainRunLoopAction {
                    callback(.pasteTooLarge(limitBytes: limitBytes, attemptedBytes: attemptedBytes))
                }.enqueue()
            }
            if case .invalidPayload(let message) = rejection {
                protocolLogger.warning("\(message, privacy: .public)")
                withWriteQueue { encode(.log(level: LOG_LEVEL_WARN, message: message)) }
            }
            return .rejected(rejection)
        }

        return withWriteQueue {
            guard connected else { return .rejected(.disconnected) }
            lastAdmissionRejection = nil
            encode(action)
            return lastAdmissionRejection.map(OutboundActionResult.rejected) ?? .accepted
        }
    }

    private func preflight(_ action: OutboundAction) -> OutboundActionRejection? {
        switch action {
        case .fileDialogResult(_, _, let paths):
            if paths.count > Int(UInt16.max) {
                return .collectionTooLarge(limitCount: Int(UInt16.max), attemptedCount: paths.count)
            }
            return firstOversizedString(in: paths, limit: Int(UInt16.max))
        case .paste(let text):
            return oversizedString(text, limit: Int(UInt16.max))
        case .textCommit(let text, let origin):
            if case .document(let windowID, let presentationID) = origin,
               windowID == 0 || presentationID == 0 {
                return .invalidPayload("Composition needs its displayed document")
            }
            return oversizedString(text, limit: Int(UInt16.max))
        case .log(_, let message):
            return oversizedString(message, limit: Int(UInt16.max))
        case .emptyStateActivate(let id):
            return oversizedString(id, limit: Int(UInt8.max))
        case .taskReviewAction(_, let generation, let offer, let intent):
            guard generation != 0 else { return .invalidPayload("Review generation is missing") }
            switch intent {
            case .fit(let columns, let rows):
                return columns > 0 && rows > 0 && offer == 0 ? nil : .invalidPayload("Invalid Review fit")
            case .keep, .reject, .keepAll:
                return offer != 0 ? nil : .invalidPayload("Review decisions require a displayed offer")
            case .field: return nil
            }
        case .tasksDrawerAction(let rowID, let action, _, _):
            guard !action.isEmpty else { return .invalidPayload("Tasks actions need a verb") }
            return oversizedString(rowID, limit: Int(UInt8.max)) ?? oversizedString(action, limit: Int(UInt8.max))
        case .surfaceAction(let surface, let offer, let actionID, let rowID):
            guard offer != 0, !actionID.isEmpty, actionID.utf8.count <= Int(UInt8.max) else {
                return .invalidPayload("Surface actions need a displayed offer and a 1..255 byte action id")
            }
            switch surface {
            case .structuredList(let listSurface):
                switch listSurface {
                case .output:
                    if ["close", "reset_filters", "follow_latest", "open_query", "open_levels", "open_subsystems"].contains(actionID), rowID != 0 {
                        return .invalidPayload("Output header surface actions must carry row id 0")
                    }
                    if ["visit", "select"].contains(actionID), rowID == 0 {
                        return .invalidPayload("Output row surface actions need a non-zero row id")
                    }
                    if actionID == "resize", !(10...60).contains(rowID) {
                        return .invalidPayload("Output resize surface action needs row id in 10..60")
                    }
                case .snapshotDrawer:
                    if ["filter_offer", "set_query"].contains(actionID) {
                        return .invalidPayload("Snapshot metadata and text edits are not simple actions")
                    }
                    if ["close", "finish_filter", "clear_filter"].contains(actionID), rowID != 0 {
                        return .invalidPayload("Snapshot drawer controls must carry row id 0")
                    }
                case .installOutput:
                    if ["close", "retry"].contains(actionID), rowID != 0 {
                        return .invalidPayload("Install output control surface actions must carry row id 0")
                    }
                    if actionID == "select", rowID == 0 {
                        return .invalidPayload("Install output select surface action needs a non-zero row id")
                    }
                case .extensionSidebar:
                    // The acknowledged sidebar declaration determines which rows offer an action.
                    break
                default:
                    if ["close", "lsp_restart", "lsp_info", "tool_manage"].contains(actionID), rowID != 0 {
                        return .invalidPayload("Close and remedy surface actions must carry row id 0")
                    }
                    if actionID == "visit", rowID == 0 {
                        return .invalidPayload("Visit surface actions need a non-zero row id")
                    }
                }
            case .popoverCard(.mcpStatus):
                if !["mcp_setup", "mcp_stop", "dismiss"].contains(actionID) || rowID != 0 {
                    return .invalidPayload("MCP status popover actions require mcp_setup, mcp_stop, or dismiss with row id 0")
                }
            case .popoverCard:
                if ["open", "actions", "focus", "copy", "close"].contains(actionID), rowID != 0 {
                    return .invalidPayload("Known popover surface actions must carry row id 0")
                }
                if actionID == "link", rowID == 0 {
                    return .invalidPayload("Link popover surface actions need a non-zero row id")
                }
            case .singleton(let singletonSurface):
                guard singletonSurface == .remoteConversation || singletonSurface == .agentErrorRecovery || singletonSurface == .extensionCardFocus || singletonSurface == .agentDraftAttachments || offer == Wire.SurfaceID.singletonOffer else {
                    return .invalidPayload("Singleton surface actions require offer 1")
                }
                if let rejection = validateSingletonSurfaceAction(singletonSurface, actionID: actionID, rowID: rowID) {
                    return rejection
                }
            }
            return nil
        case .surfaceActionPayload(let surface, let offer, let actionID, let rowID, let auxID, let payload):
            guard offer != 0, !actionID.isEmpty, actionID.utf8.count <= Int(UInt8.max), payload.utf8.count <= Int(UInt16.max) else {
                return .invalidPayload("Payload surface actions need a displayed offer, a 1..255 byte action id, and a <= 65535 byte payload")
            }
            if case .structuredList(.installOutput) = surface {
                return .invalidPayload("Install output has no payload controls")
            }
            if case .structuredList(.snapshotDrawer) = surface {
                if ["filter_offer", "finish_filter", "clear_filter"].contains(actionID) {
                    return .invalidPayload("Snapshot metadata and edit exits are not payload actions")
                }
                if actionID == "set_query", rowID != 0 || auxID != 0 {
                    return .invalidPayload("Snapshot set_query must carry row id 0 and aux id 0")
                }
            }
            if case .structuredList(.output) = surface {
                if actionID == "set_query", rowID != 0 || auxID != 0 {
                    return .invalidPayload("Output set_query must carry row id 0 and aux id 0")
                }
                if actionID == "scroll_away", rowID == 0 || auxID == 0 || auxID > UInt64(UInt32.max) || !payload.isEmpty {
                    return .invalidPayload("Output scroll_away requires row id > 0, aux id in 1..u32::MAX, and empty payload")
                }
                if actionID == "observe_viewport", rowID == 0 || auxID > UInt64(UInt32.max) || !payload.isEmpty {
                    return .invalidPayload("Output observe_viewport requires row id > 0, aux id in 0..u32::MAX, and empty payload")
                }
            }
            if case .singleton(let singletonSurface) = surface {
                guard singletonSurface == .remoteConversation || singletonSurface == .agentErrorRecovery || offer == Wire.SurfaceID.singletonOffer else {
                    return .invalidPayload("Singleton payload surface actions require offer 1")
                }
                if let rejection = validateSingletonSurfaceActionPayload(singletonSurface, actionID: actionID, rowID: rowID, auxID: auxID, payload: payload) {
                    return rejection
                }
            }
            return nil
        case .pickerQueryChanged(_, _, let text):
            return oversizedString(text, limit: Int(UInt16.max))
        case .fileTreeEditConfirm(_, let text):
            return oversizedString(text, limit: Int(UInt16.max))
        case .fileTreeDrop(let sourcePaths, _, let targetID, _, let targetPath, _, _, _):
            return fileTreeDropPayloadError(sourcePaths: sourcePaths, targetId: targetID, targetPath: targetPath)
                .map(OutboundActionRejection.invalidPayload)
        case .extensionAction(let extensionID, let action, _):
            return firstOversizedString(in: [extensionID, action], limit: Int(UInt16.max))
        case .systemWillUnmount(let volumePath):
            return oversizedString(volumePath, limit: Int(UInt16.max))
        case .executeCommand(let name):
            return oversizedString(name, limit: Int(UInt16.max))
        case .whichKeyPress(let path, _, _), .whichKeyBack(let path):
            return oversizedString(path, limit: Int(UInt16.max))
        case .agentReadRetainedOutput(let messageID, let offer):
            return messageID == 0 || (offer.high == 0 && offer.low == 0) ? .invalidPayload("Retained output requires a tool message identity and displayed offer") : nil
        case .agentOpenTranscriptSource(let messageID, let offer):
            return messageID == 0 || (offer.high == 0 && offer.low == 0) ? .invalidPayload("Transcript source requires a tool message identity and displayed offer") : nil
        case .agentFolderRecovery(let messageID, let offer):
            return messageID == 0 || (offer.high == 0 && offer.low == 0) ? .invalidPayload("Folder recovery requires a tool message identity and displayed offer") : nil
        case .agentComposerSubmit(let generation, _):
            return generation == 0 ? .invalidPayload("Agent submit requires a displayed prompt presentation") : nil
        case .agentComposerQueue(let generation, _, _, let target):
            guard generation != 0, target.sequence != 0, !target.turn.sessionID.isEmpty, !target.turn.requestID.isEmpty else {
                return .invalidPayload("Agent queue submission requires a displayed draft and active turn")
            }
            return oversizedString(target.turn.sessionID, limit: Int(UInt16.max))
                ?? oversizedString(target.turn.requestID, limit: Int(UInt16.max))
        case .agentQueueAction(let action, let origin, let row, let removed):
            let validTargets: Bool = switch action {
            case .select, .remove, .edit, .sendNow: row?.isValid == true && removed == nil
            case .pasteAfter, .pasteBefore: row?.isValid != false && removed?.isValid == true
            case .close, .composer: row == nil && removed == nil
            }
            guard validTargets, !origin.recordID.isEmpty else {
                return .invalidPayload("Agent queue action requires the displayed queue and action targets")
            }
            return oversizedString(origin.recordID, limit: Int(UInt16.max))
        case .subagentPeek(let action, let windowID, let displayed, let target, _, _):
            let valid = switch action {
            case .started: displayed.isEmpty && !target.isEmpty
            case .startedKey: !target.isEmpty
            case .sibling, .insertText: !displayed.isEmpty && !target.isEmpty
            default: !displayed.isEmpty && target.isEmpty
            }
            guard valid, windowID != 0 else { return .invalidPayload("Subagent peek requires a displayed target") }
            return firstOversizedString(in: [displayed, target], limit: Int(UInt16.max))
        case .agentQuestionAction(let offer, _, _, _):
            return offer == 0 ? .invalidPayload("Agent question requires a displayed offer") : nil
        case .agentStopTurn(let target), .agentContinueTurn(let target):
            guard !target.sessionID.isEmpty, !target.requestID.isEmpty else {
                return .invalidPayload("Agent turn control requires session and request identity")
            }
            return oversizedString(target.sessionID, limit: Int(UInt16.max))
                ?? oversizedString(target.requestID, limit: Int(UInt16.max))
        case .agentReviewOpen(let target):
            guard target.windowID != 0, target.generation != 0 else {
                return .invalidPayload("Opening Review requires a displayed Talk pane")
            }
            return nil
        case .agentToolApproval(let sessionId, let requestId, let toolCallId, _):
            guard !sessionId.isEmpty, !requestId.isEmpty, !toolCallId.isEmpty else {
                return .invalidPayload("Tool approval requires session, request, and tool call identity")
            }
            return oversizedString(sessionId, limit: Int(UInt16.max))
                ?? oversizedString(requestId, limit: Int(UInt16.max))
                ?? oversizedString(toolCallId, limit: Int(UInt16.max))
        case .openFile(let path):
            return oversizedString(path, limit: Int(UInt16.max))
        case .dropFiles(_, let target, let paths):
            if case .text(let position) = target, position.windowID == 0 {
                return .invalidPayload("A drop on text requires a displayed window")
            }
            if case .homeComposer(let offer) = target, offer == 0 {
                return .invalidPayload("A drop on Home requires a displayed offer")
            }
            guard !paths.isEmpty else { return .invalidPayload("A drop requires at least one path") }
            if paths.count > Int(UInt16.max) {
                return .collectionTooLarge(limitCount: Int(UInt16.max), attemptedCount: paths.count)
            }
            return firstOversizedString(in: paths, limit: Int(UInt16.max))
        case .dropImageData(_, let target, let image):
            if case .text(let position) = target, position.windowID == 0 {
                return .invalidPayload("A raw image drop on text requires a displayed window")
            }
            if case .homeComposer(let offer) = target, offer == 0 {
                return .invalidPayload("A raw image drop on Home requires a displayed offer")
            }
            guard !image.data.isEmpty else {
                return .invalidPayload("A raw image drop requires non-empty image bytes")
            }
            if image.data.count > DroppedImageData.maxBytes {
                return .payloadTooLarge(limitBytes: DroppedImageData.maxBytes, attemptedBytes: image.data.count)
            }
            return firstOversizedString(in: [image.mediaType, image.suggestedName, image.sourceLabel], limit: Int(UInt16.max))
        case .inlineObjectAction(let objectID, let intent):
            guard objectID != 0 else { return .invalidPayload("An inline object action requires a displayed object") }
            if case .move(let position) = intent, position.windowID == 0 {
                return .invalidPayload("Moving an inline object requires a displayed landing position")
            }
            return nil
        case .findPasteboardSearch(let text, _):
            return oversizedString(text, limit: Int(UInt16.max))
        case .configUpdate(let key, let value):
            return oversizedString(key, limit: Int(UInt8.max)) ?? oversizedSettingValue(value)
        case .notificationDismiss(let id):
            return oversizedString(id, limit: Int(UInt16.max))
        case .notificationAction(let id, let actionID):
            return firstOversizedString(in: [id, actionID], limit: Int(UInt16.max))
        case .semanticItemActivate(_, _, _, let itemID):
            return itemID.count > Int(UInt16.max) ? .payloadTooLarge(limitBytes: Int(UInt16.max), attemptedBytes: itemID.count) : nil
        case .searchQuery(_, _, let query, _):
            return oversizedString(query, limit: Int(UInt16.max))
        case .searchReplace(let replacement), .searchReplaceAll(let replacement):
            return oversizedString(replacement, limit: Int(UInt16.max))
        case .agentPromptFit(let windowID, _, let columns, let maxRows, let proportional):
            guard windowID == 65534, columns > 0, maxRows > 0, proportional?.isValid ?? true else {
                return .invalidPayload("Invalid agent prompt fit")
            }
            return nil
        case .agentPromptScroll(let windowID, _, _):
            return windowID == 65534 ? nil : .invalidPayload("Invalid agent prompt scroll target")
        case .pickerFit(let generation, let rows):
            return generation > 0 && rows > 0 ? nil : .invalidPayload("Invalid picker fit")
        case .paneRowFit(let windowID, _, let rows):
            return windowID > 0 && rows > 0 ? nil : .invalidPayload("Invalid pane row fit")
        case .horizontalPan(_, _, let inputSeq):
            return inputSeq > 0 ? nil : .invalidPayload("Horizontal pan requires a positive input sequence")
        case .inputBarrier(let sequence):
            return sequence > 0 ? nil : .invalidPayload("Input barrier requires a positive input sequence")
        case .actMenuTarget(.fileTree(_, let itemID)), .actMenuTarget(.tasksDrawer(let itemID, _)):
            return oversizedString(itemID, limit: Int(UInt16.max))
        case .actMenuTarget(.approval(let sessionID, let requestID, let toolCallID)):
            return firstOversizedString(in: [sessionID, requestID, toolCallID], limit: Int(UInt16.max))
        case .actMenuFilterText(_, let text):
            return oversizedString(text, limit: Int(UInt32.max) - 15)
        case .onboardingApiKeySave(let providerID, let apiKey):
            return oversizedString(providerID, limit: Int(UInt8.max))
                ?? oversizedString(apiKey, limit: Int(UInt16.max))
        case .onboardingApiKeyDelete(let providerID):
            return oversizedString(providerID, limit: Int(UInt8.max))
        case .onboardingGatewayUpdate(let update):
            switch update {
            case .setName(let value), .setBaseURL(let value), .setToken(let value),
                 .toggleModel(let value, _), .upsertManualModel(let value, _, _, _),
                 .removeManualModel(let value):
                return oversizedString(value, limit: Int(UInt16.max))
            }
        case .ready, .keyPress, .resize, .frontendForeground, .requestKeyframe, .frameApplied, .frameRejected,
             .windowReferenceMiss, .operationNativeResult, .nativePresentationObservation,
             .applicationQuitRequest, .applicationQuitDecision, .mouse, .editorText, .textPresentationState, .scrollBatch,
             .pickerItemActivate, .tasksDrawerKey,
             .actMenuAction, .actMenuKey, .reviewRibbonAct, .actMenuTarget(.picker), .actMenuTarget(.fold),
             .onboardingOAuthStart, .onboardingOAuthCancel, .onboardingOAuthSignOut,
             .onboardingGatewayVerify, .onboardingGatewayDiscardDraft, .onboardingAiInputFocus,
             .fileTreeEditCancel, .fileTreeCollapseAll,
             .fileTreeRefresh, .togglePanel, .systemWillSleep,
             .systemDidWake, .powerThermalState, .commandCopy, .commandCut,
             .agentToolToggle,
             .spaceLeaderGesture, .chatScrolledAwayFromBottom,
             .chatReturnedToBottom, .chatVisibleAnchor, .scrollToLine, .scrollToVisualRank, .foldToggleAtLine, .focusWindow,
             .configQuery, .fontSizeAdjust, .searchFocus, .searchNext, .agentStartRemedy,
             .searchPrevious, .searchDismiss, .agentNotificationOpen:
            return nil
        }
    }

    private func validateSingletonSurfaceAction(_ surface: Wire.SingletonSurface, actionID: String, rowID: UInt64) -> OutboundActionRejection? {
        switch surface {
        case .emptyState:
            if actionID == "composer_focus", rowID > 1 {
                return .invalidPayload("Home composer_focus requires row id 0 or 1")
            }
            if actionID == "composer_remove_image", rowID == 0 {
                return .invalidPayload("Removing a Home image requires its row ID")
            }
            if ["composer_submit", "composer_insert_newline", "pick_model", "review"].contains(actionID), rowID != 0 {
                return .invalidPayload("Known Home unit surface actions must carry row id 0")
            }
            if actionID == "activate_item" {
                return .invalidPayload("Home activate_item requires an item ID payload")
            }
        case .newProjectModal:
            if ["submit", "cancel"].contains(actionID), rowID != 0 {
                return .invalidPayload("Known New project modal surface actions must carry row id 0")
            }
        case .onboarding:
            if ["next", "back", "finish", "skip", "cancel", "copy_config_preview", "remote_host_add", "retry_failed", "open_home"].contains(actionID), rowID != 0 {
                return .invalidPayload("Known onboarding unit surface actions must carry row id 0")
            }
            if ["set_editing_model", "custom_font_focus", "set_font_ligatures", "remote_host_focus", "adjust_font_size", "set_apple_intelligence", "set_gateway_expanded"].contains(actionID), rowID > 1 {
                return .invalidPayload("Onboarding boolean/model surface actions require row id 0 or 1")
            }
            if actionID == "set_ai_plugin_selected" {
                return .invalidPayload("Onboarding set_ai_plugin_selected requires a catalog ID payload")
            }
            if actionID == "set_mcp_server", rowID > 2 {
                return .invalidPayload("Onboarding set_mcp_server requires row id in 0..2")
            }
            if actionID == "set_font_size", rowID > 255 {
                return .invalidPayload("Onboarding set_font_size requires row id in 0..255")
            }
        case .remoteConversation:
            if actionID != "activate_remote" || rowID != 0 {
                return .invalidPayload("Saved remote actions use the displayed conversation offer")
            }
        case .agentErrorRecovery:
            let validActions = ["retry", "sign_in", "choose_model", "open_messages"]
            if !validActions.contains(actionID) || rowID == 0 || rowID > UInt64(UInt32.max) {
                return .invalidPayload("Send-error recovery actions require a known action id and nonzero u32 message id")
            }
        case .messageImages:
            return .invalidPayload("Message image actions must carry a payload")
        case .extensionCardFocus:
            if !["enter", "leave", "rail_enter", "rail_leave"].contains(actionID) || rowID != 0 {
                return .invalidPayload("Extension focus requires a card or rail edge with row id 0")
            }
        case .agentDraftAttachments:
            if actionID != "remove_snapshot" || rowID == 0 {
                return .invalidPayload("Draft attachment actions require remove_snapshot and a nonzero row id")
            }
        }
        return nil
    }

    private func validateSingletonSurfaceActionPayload(_ surface: Wire.SingletonSurface, actionID: String, rowID: UInt64, auxID: UInt64, payload: String) -> OutboundActionRejection? {
        switch surface {
        case .emptyState:
            if actionID == "composer_change", rowID != 0 || auxID != 0 {
                return .invalidPayload("Home composer_change must carry row id 0 and aux id 0")
            }
            if actionID == "activate_item" {
                let byteCount = payload.utf8.count
                let hasItemID = (payload.hasPrefix("action-") && byteCount > 7)
                    || (payload.hasPrefix("task-") && byteCount > 5)
                if rowID != 0 || auxID != 0 || byteCount > Int(UInt8.max) || !hasItemID {
                    return .invalidPayload("Home activate_item requires an action or conversation ID of at most 255 bytes")
                }
            }
        case .newProjectModal:
            if actionID == "change", rowID != 0 || auxID != 0 {
                return .invalidPayload("New project modal change must carry row id 0 and aux id 0")
            }
        case .onboarding:
            if actionID == "select_step", rowID != 0 || auxID != 0 || payload.isEmpty || payload.utf8.count > Int(UInt8.max) {
                return .invalidPayload("Onboarding select_step requires row id 0, aux id 0, and a 1..255 byte payload")
            }
            if actionID == "set_ai_plugin_selected", rowID > 1 || auxID != 0 || payload.isEmpty || payload.utf8.count > Int(UInt8.max) {
                return .invalidPayload("Onboarding set_ai_plugin_selected requires row id 0 or 1, aux id 0, and a 1..255 byte catalog ID")
            }
            if ["adjust_font_size", "set_apple_intelligence", "set_gateway_expanded", "retry_failed", "open_home"].contains(actionID) {
                return .invalidPayload("This onboarding action does not carry a payload")
            }
            if ["set_theme", "set_font_family", "custom_font_change", "set_available_fonts", "toggle_mcp_harness", "remote_host_change", "remote_host_remove"].contains(actionID), rowID != 0 || auxID != 0 {
                return .invalidPayload("Onboarding payload surface actions must carry row id 0 and aux id 0")
            }
        case .remoteConversation:
            return .invalidPayload("Saved remote actions have no payload")
        case .agentErrorRecovery:
            return .invalidPayload("Send-error recovery actions have no payload")
        case .extensionCardFocus:
            return .invalidPayload("Extension card focus actions have no payload")
        case .agentDraftAttachments:
            return .invalidPayload("Draft attachment actions have no payload")
        case .messageImages:
            if actionID == "open_image", rowID == 0 || auxID > 1 || payload.isEmpty {
                return .invalidPayload("Message image open_image requires row id > 0, surface aux id 0 or 1, and a non-empty sha256 payload")
            }
        }
        return nil
    }

    private func oversizedString(_ text: String, limit: Int) -> OutboundActionRejection? {
        let attemptedBytes = text.utf8.count
        guard attemptedBytes > limit else { return nil }
        return .payloadTooLarge(limitBytes: limit, attemptedBytes: attemptedBytes)
    }

    private func firstOversizedString(in values: [String], limit: Int) -> OutboundActionRejection? {
        values.lazy.compactMap { self.oversizedString($0, limit: limit) }.first
    }

    private func oversizedSettingValue(_ value: SettingValue) -> OutboundActionRejection? {
        switch value {
        case .string(let text), .atom(let text):
            return oversizedString(text, limit: Int(UInt16.max))
        case .bool, .int, .float:
            return nil
        }
    }

    /// Encodes the action through the shared Rust core and admits the packet it frames.
    ///
    /// `MingaOutboundEncoder` writes every byte; this transport only chooses how the packet is queued.
    private func encode(_ action: OutboundAction) {
        guard let packet = MingaOutboundEncoder.encode(action.wireMessage) else {
            // Only the case name is logged: the payload can hold the user's text.
            let kind = Mirror(reflecting: action).children.first?.label ?? String(describing: action)
            protocolLogger.warning("The shared encoder could not encode outbound \(kind, privacy: .public); the input was dropped")
            lastAdmissionRejection = .invalidPayload("The editor core protocol cannot carry this input")
            return
        }
        if case .keyPress(let codepoint, let modifiers, let seq, _) = action {
            os_signpost(.event, log: inputLog, name: "InputSent", "seq=%{public}u codepoint=%{public}u modifiers=%{public}u", seq, codepoint, modifiers)
        }
        writePacket(packet, deliveryPolicy: Self.deliveryPolicy(for: action))
    }

    /// How the transport queues each action: viewport resizes and presentation observations replace an unsent predecessor, logs never fail the transport, and everything else is durable input.
    private static func deliveryPolicy(for action: OutboundAction) -> DeliveryPolicy {
        switch action {
        case .resize: .coalescing(.viewportResize)
        case .nativePresentationObservation: .coalescing(.nativePresentationObservation)
        case .log: .diagnostic
        default: .durable
        }
    }

    /// Mark the encoder as disconnected. Called by the reader's
    /// `onDisconnect` callback so writes stop immediately without
    /// waiting for the next EPIPE.
    package func disconnect(
        reason: DisconnectReason,
        afterRetirement: @escaping @Sendable () -> Void = {}
    ) {
        writeQueue.async { [self] in
            defer { afterRetirement() }
            guard self.connected else { return }
            switch reason {
            case .expectedTeardown:
                self.connected = false
                self.clearQueue()
            case .unexpectedPeerClosure:
                self.failTransport(.peerDisconnected)
            }
        }
    }

    /// Snapshot of buffered bytes for diagnostics and tests.
    package var bufferedByteCount: Int {
        if DispatchQueue.getSpecific(key: writeQueueKey) != nil {
            return bufferSize
        }
        return writeQueue.sync { bufferSize }
    }

    /// Snapshot of currently buffered framed bytes for unit tests.
    package func bufferedDataForTesting() -> Data {
        if DispatchQueue.getSpecific(key: writeQueueKey) != nil {
            return bufferedData()
        }
        return writeQueue.sync { bufferedData() }
    }

    /// Snapshot of the partially written head offset for unit tests.
    package var headWriteOffsetForTesting: Int? {
        if DispatchQueue.getSpecific(key: writeQueueKey) != nil {
            return headWriteOffset()
        }
        return writeQueue.sync { headWriteOffset() }
    }

    /// Writes a `{:packet, 4}` frame status (`frame_applied`, `frame_rejected` or `window_ref_miss`) that the shared Rust core decided and encoded, in order with every other outbound message.
    @discardableResult
    package func sendCoreStatus(_ packet: Data) -> OutboundActionResult {
        withWriteQueue {
            guard connected else { return .rejected(.disconnected) }
            lastAdmissionRejection = nil
            writePacket(packet, deliveryPolicy: .durable)
            return lastAdmissionRejection.map(OutboundActionResult.rejected) ?? .accepted
        }
    }

    /// Admits an arbitrary legal payload, framed by the Rust core, through the production admission path for boundary tests.
    package func writePayloadForTesting(_ payload: Data) {
        guard let packet = MingaOutboundEncoder.framePacket(payload) else { return }
        writePacket(packet, deliveryPolicy: .durable)
    }

    /// Blocks until previously enqueued writes have had a chance to drain.
    /// This is for unit tests only; production callers must not use it.
    @discardableResult
    package func waitForPendingWritesForTesting(timeout: TimeInterval = 1.0) -> Bool {
        if DispatchQueue.getSpecific(key: writeQueueKey) != nil {
            return true
        }

        let semaphore = DispatchSemaphore(value: 0)
        writeQueue.async { [weak self] in
            self?.drainBuffer(writeCallBudget: .max)
            semaphore.signal()
        }
        return semaphore.wait(timeout: .now() + timeout) == .success
    }

    // MARK: - Private

    /// Admit a `{:packet, 4}` packet the Rust core framed before scheduling asynchronous POSIX `write()` work.
    ///
    /// `FileHandle.write()` raises an ObjC `NSFileHandleOperationException`
    /// on EPIPE that Swift cannot catch, zombifying the app. POSIX `write()`
    /// returns -1 and sets `errno = EPIPE`, which we handle by flipping
    /// `connected` to false. The file descriptor is non-blocking, so pipe
    /// backpressure returns EAGAIN instead of freezing the caller.
    private func writePacket(_ packet: Data, deliveryPolicy: DeliveryPolicy) {
        withWriteQueue {
            if let rejection = admit(packet: packet, deliveryPolicy: deliveryPolicy) {
                lastAdmissionRejection = rejection
                return
            }
            lastAdmissionRejection = nil
            scheduleDrainPass()
        }
    }

    private func withWriteQueue<T>(_ operation: () -> T) -> T {
        if DispatchQueue.getSpecific(key: writeQueueKey) != nil {
            return operation()
        }
        return writeQueue.sync(execute: operation)
    }

    private func admit(packet: Data, deliveryPolicy: DeliveryPolicy) -> OutboundActionRejection? {
        guard connected else { return .disconnected }
        let payloadBytes = packet.count - MingaOutboundEncoder.packetHeaderBytes
        guard payloadBytes <= maximumPayloadSize else {
            if deliveryPolicy != .diagnostic {
                failTransport(.frameTooLarge(limit: maximumPayloadSize, payloadBytes: payloadBytes))
            }
            return .payloadTooLarge(limitBytes: maximumPayloadSize, attemptedBytes: payloadBytes)
        }

        let frame = QueuedFrame(bytes: packet, deliveryPolicy: deliveryPolicy)
        if replaceCoalescibleTail(with: frame) {
            return nil
        }

        guard frame.bytes.count <= maxBufferSize,
              bufferSize <= maxBufferSize - frame.bytes.count else {
            if deliveryPolicy != .diagnostic {
                failTransport(.capacityExhausted(limit: maxBufferSize, attemptedFrameBytes: frame.bytes.count))
            }
            return .capacityExhausted(limitBytes: maxBufferSize, attemptedBytes: frame.bytes.count)
        }

        queuedFrames.append(frame)
        bufferSize += frame.bytes.count
        return nil
    }

    private func replaceCoalescibleTail(with frame: QueuedFrame) -> Bool {
        guard case .coalescing = frame.deliveryPolicy,
              firstQueuedFrameIndex < queuedFrames.count,
              let tail = queuedFrames.last,
              tail.writeOffset == 0,
              tail.deliveryPolicy == frame.deliveryPolicy else { return false }

        let replacementSize = bufferSize - tail.bytes.count + frame.bytes.count
        guard replacementSize <= maxBufferSize else { return false }

        queuedFrames[queuedFrames.count - 1] = frame
        bufferSize = replacementSize
        return true
    }

    private func drainBuffer(writeCallBudget: Int) {
        guard connected else { return }

        var writeCalls = 0
        while firstQueuedFrameIndex < queuedFrames.count, writeCalls < writeCallBudget {
            let head = queuedFrames[firstQueuedFrameIndex]
            writeCalls += 1
            let written = head.bytes.withUnsafeBytes { buffer -> Int in
                guard let ptr = buffer.baseAddress else { return 0 }
                return writeOperation(fd, ptr.advanced(by: head.writeOffset), head.remainingByteCount)
            }

            if written > 0 {
                guard written <= head.remainingByteCount else {
                    failTransport(.writeFailed(errorCode: EIO))
                    return
                }

                let nextOffset = head.writeOffset + written
                if nextOffset == head.bytes.count {
                    firstQueuedFrameIndex += 1
                    bufferSize -= head.bytes.count
                    compactCompletedFramesIfNeeded()
                } else {
                    queuedFrames[firstQueuedFrameIndex].writeOffset = nextOffset
                }
                continue
            }

            if written == 0 {
                scheduleDrainRetry()
                return
            }

            let error = errno
            if error == EINTR {
                continue
            }
            if error == EAGAIN || error == EWOULDBLOCK {
                scheduleDrainRetry()
                return
            }

            failTransport(.writeFailed(errorCode: Int32(error)))
            return
        }

        if firstQueuedFrameIndex < queuedFrames.count {
            scheduleDrainPass()
        }
    }

    private func scheduleDrainPass() {
        guard !drainPassScheduled, connected else { return }
        drainPassScheduled = true
        writeQueue.async { [weak self] in
            guard let self else { return }
            self.drainPassScheduled = false
            self.drainBuffer(writeCallBudget: self.maximumWriteCallsPerDrainPass)
        }
    }

    private func scheduleDrainRetry() {
        guard let retryDelay, !drainRetryScheduled, connected else { return }
        drainRetryScheduled = true
        writeQueue.asyncAfter(deadline: .now() + retryDelay) { [weak self] in
            guard let self else { return }
            self.drainRetryScheduled = false
            self.drainBuffer(writeCallBudget: self.maximumWriteCallsPerDrainPass)
        }
    }

    private func failTransport(_ failure: OutboundTransportFailure) {
        guard !terminalFailureReported else { return }
        let undeliveredFrames = queuedFrames[firstQueuedFrameIndex...]
            .filter { $0.deliveryPolicy == .durable }
        let report = OutboundTransportFailureReport(
            failure: failure,
            undeliveredDurableFrameCount: undeliveredFrames.count,
            undeliveredDurableByteCount: undeliveredFrames.reduce(0) { $0 + $1.remainingByteCount }
        )
        terminalFailureReported = true
        connected = false
        clearQueue()

        let callback = onTransportFailure
        MainRunLoopAction {
            callback(report)
        }.enqueue()
    }

    private func bufferedData() -> Data {
        queuedFrames[firstQueuedFrameIndex...].reduce(into: Data()) { data, frame in
            data.append(frame.bytes.subdata(in: frame.writeOffset..<frame.bytes.count))
        }
    }

    private func headWriteOffset() -> Int? {
        guard firstQueuedFrameIndex < queuedFrames.count else { return nil }
        return queuedFrames[firstQueuedFrameIndex].writeOffset
    }

    private func compactCompletedFramesIfNeeded() {
        if firstQueuedFrameIndex == queuedFrames.count {
            queuedFrames.removeAll(keepingCapacity: true)
            firstQueuedFrameIndex = 0
            return
        }

        guard firstQueuedFrameIndex >= 64,
              firstQueuedFrameIndex * 2 >= queuedFrames.count else { return }
        queuedFrames.removeFirst(firstQueuedFrameIndex)
        firstQueuedFrameIndex = 0
    }

    private func clearQueue() {
        queuedFrames.removeAll(keepingCapacity: false)
        firstQueuedFrameIndex = 0
        bufferSize = 0
    }

    package static func configureNonBlocking(fileDescriptor: Int32) -> Int32? {
        let flags = fcntl(fileDescriptor, F_GETFL, 0)
        guard flags >= 0 else { return errno }
        guard fcntl(fileDescriptor, F_SETFL, flags | O_NONBLOCK) >= 0 else { return errno }
        return nil
    }

    private func fileTreeDropPayloadError(sourcePaths: [String], targetId: String, targetPath: String) -> String? {
        if sourcePaths.count > Int(UInt16.max) {
            return "File tree drop rejected: too many source paths for GUI protocol"
        }

        if !fitsString16(targetId) {
            return "File tree drop rejected: target identity exceeds GUI protocol limit"
        }

        if !fitsString16(targetPath) {
            return "File tree drop rejected: target path exceeds GUI protocol limit"
        }

        if sourcePaths.contains(where: { !fitsString16($0) }) {
            return "File tree drop rejected: source path exceeds GUI protocol limit"
        }

        return nil
    }

    private func fitsString16(_ text: String) -> Bool {
        text.utf8.count <= Int(UInt16.max)
    }
}
