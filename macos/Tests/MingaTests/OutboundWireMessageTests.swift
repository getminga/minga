/// Every `OutboundAction` case, encoded through the production path (`wireMessage` into `MingaOutboundEncoder`), against the frontend-to-BEAM golden fixtures.
///
/// `Case.init(_:)` switches over `OutboundAction` with no default, so a new action does not compile until it names its `Case`, and `everyCaseHasARow` then fails until the table holds a row for it.

import Foundation
import MingaCore
import MingaProtocol
import MingaRustCore
import MingaUI
import Testing

@Suite("Outbound wire messages")
struct OutboundWireMessageTests {
    private enum Expected {
        /// The payload of the named fixture in `test/fixtures/protocol_golden/frontend_to_beam.json`.
        case fixture(String)
        /// A payload no fixture covers, such as `ready` with the macOS capabilities.
        case payload(Data)
    }

    private enum Case: CaseIterable {
        case ready, keyPress, resize, frontendForeground, requestKeyframe, frameApplied, frameRejected, windowReferenceMiss
        case operationNativeResult, nativePresentationObservation, applicationQuitRequest, applicationQuitDecision, fileDialogResult
        case mouse, editorText, textPresentationState, agentPromptFit, agentPromptScroll, scrollBatch, horizontalPan, inputBarrier
        case paste, textCommit, log, emptyStateActivate
        case onboardingOAuthStart, onboardingOAuthCancel, onboardingOAuthSignOut
        case onboardingApiKeySave, onboardingApiKeyDelete, onboardingGatewayUpdate
        case onboardingGatewayVerify, onboardingGatewayDiscardDraft, onboardingAiInputFocus
        case tasksDrawerAction, tasksDrawerKey, taskReviewAction, surfaceAction, surfaceActionPayload
        case agentNotificationOpen, pickerQueryChanged, pickerItemActivate
        case actMenuAction, actMenuKey, actMenuFilterText, actMenuTarget, reviewRibbonAct, pickerFit, fileTreeEditConfirm, fileTreeEditCancel
        case fileTreeDrop, fileTreeCollapseAll, fileTreeRefresh, semanticItemActivate, togglePanel, extensionAction, systemWillSleep
        case systemDidWake, systemWillUnmount, powerThermalState, commandCopy, commandCut, agentToolApproval, agentToolToggle
        case agentReadRetainedOutput, agentOpenTranscriptSource, agentFolderRecovery, agentComposerSubmit, agentComposerQueue
        case agentQueueAction, subagentPeek, agentQuestionAction, agentStopTurn, agentReviewOpen, agentContinueTurn, agentStartRemedy, executeCommand
        case openFile, dropFiles, dropImageData, inlineObjectAction
        case spaceLeaderGesture, whichKeyPress
        case whichKeyBack, findPasteboardSearch, chatScrolledAwayFromBottom, chatReturnedToBottom, chatVisibleAnchor, scrollToLine, scrollToVisualRank
        case foldToggleAtLine, focusWindow, paneRowFit, configQuery, configUpdate, notificationDismiss, notificationAction
        case fontSizeAdjust, searchFocus, searchQuery, searchNext, searchPrevious, searchReplace, searchReplaceAll
        case searchDismiss

        // swiftlint:disable:next cyclomatic_complexity function_body_length
        init(_ action: OutboundAction) {
            switch action {
            case .ready: self = .ready
            case .keyPress: self = .keyPress
            case .resize: self = .resize
            case .frontendForeground: self = .frontendForeground
            case .requestKeyframe: self = .requestKeyframe
            case .frameApplied: self = .frameApplied
            case .frameRejected: self = .frameRejected
            case .windowReferenceMiss: self = .windowReferenceMiss
            case .operationNativeResult: self = .operationNativeResult
            case .nativePresentationObservation: self = .nativePresentationObservation
            case .applicationQuitRequest: self = .applicationQuitRequest
            case .applicationQuitDecision: self = .applicationQuitDecision
            case .fileDialogResult: self = .fileDialogResult
            case .mouse: self = .mouse
            case .editorText: self = .editorText
            case .textPresentationState: self = .textPresentationState
            case .agentPromptFit: self = .agentPromptFit
            case .agentPromptScroll: self = .agentPromptScroll
            case .scrollBatch: self = .scrollBatch
            case .horizontalPan: self = .horizontalPan
            case .inputBarrier: self = .inputBarrier
            case .paste: self = .paste
            case .textCommit: self = .textCommit
            case .log: self = .log
            case .emptyStateActivate: self = .emptyStateActivate
            case .onboardingOAuthStart: self = .onboardingOAuthStart
            case .onboardingOAuthCancel: self = .onboardingOAuthCancel
            case .onboardingOAuthSignOut: self = .onboardingOAuthSignOut
            case .onboardingApiKeySave: self = .onboardingApiKeySave
            case .onboardingApiKeyDelete: self = .onboardingApiKeyDelete
            case .onboardingGatewayUpdate: self = .onboardingGatewayUpdate
            case .onboardingGatewayVerify: self = .onboardingGatewayVerify
            case .onboardingGatewayDiscardDraft: self = .onboardingGatewayDiscardDraft
            case .onboardingAiInputFocus: self = .onboardingAiInputFocus
            case .tasksDrawerAction: self = .tasksDrawerAction
            case .tasksDrawerKey: self = .tasksDrawerKey
            case .taskReviewAction: self = .taskReviewAction
            case .surfaceAction: self = .surfaceAction
            case .surfaceActionPayload: self = .surfaceActionPayload
            case .agentNotificationOpen: self = .agentNotificationOpen
            case .pickerQueryChanged: self = .pickerQueryChanged
            case .pickerItemActivate: self = .pickerItemActivate
            case .actMenuAction: self = .actMenuAction
            case .actMenuKey: self = .actMenuKey
            case .actMenuFilterText: self = .actMenuFilterText
            case .actMenuTarget: self = .actMenuTarget
            case .reviewRibbonAct: self = .reviewRibbonAct
            case .pickerFit: self = .pickerFit
            case .fileTreeEditConfirm: self = .fileTreeEditConfirm
            case .fileTreeEditCancel: self = .fileTreeEditCancel
            case .fileTreeDrop: self = .fileTreeDrop
            case .fileTreeCollapseAll: self = .fileTreeCollapseAll
            case .fileTreeRefresh: self = .fileTreeRefresh
            case .semanticItemActivate: self = .semanticItemActivate
            case .togglePanel: self = .togglePanel
            case .extensionAction: self = .extensionAction
            case .systemWillSleep: self = .systemWillSleep
            case .systemDidWake: self = .systemDidWake
            case .systemWillUnmount: self = .systemWillUnmount
            case .powerThermalState: self = .powerThermalState
            case .commandCopy: self = .commandCopy
            case .commandCut: self = .commandCut
            case .agentToolApproval: self = .agentToolApproval
            case .agentToolToggle: self = .agentToolToggle
            case .agentReadRetainedOutput: self = .agentReadRetainedOutput
            case .agentOpenTranscriptSource: self = .agentOpenTranscriptSource
            case .agentFolderRecovery: self = .agentFolderRecovery
            case .agentComposerSubmit: self = .agentComposerSubmit
            case .agentComposerQueue: self = .agentComposerQueue
            case .agentQueueAction: self = .agentQueueAction
            case .subagentPeek: self = .subagentPeek
            case .agentQuestionAction: self = .agentQuestionAction
            case .agentStopTurn: self = .agentStopTurn
            case .agentReviewOpen: self = .agentReviewOpen
            case .agentContinueTurn: self = .agentContinueTurn
            case .agentStartRemedy: self = .agentStartRemedy
            case .executeCommand: self = .executeCommand
            case .openFile: self = .openFile
            case .dropFiles: self = .dropFiles
            case .dropImageData: self = .dropImageData
            case .inlineObjectAction: self = .inlineObjectAction
            case .spaceLeaderGesture: self = .spaceLeaderGesture
            case .whichKeyPress: self = .whichKeyPress
            case .whichKeyBack: self = .whichKeyBack
            case .findPasteboardSearch: self = .findPasteboardSearch
            case .chatScrolledAwayFromBottom: self = .chatScrolledAwayFromBottom
            case .chatReturnedToBottom: self = .chatReturnedToBottom
            case .chatVisibleAnchor: self = .chatVisibleAnchor
            case .scrollToLine: self = .scrollToLine
            case .scrollToVisualRank: self = .scrollToVisualRank
            case .foldToggleAtLine: self = .foldToggleAtLine
            case .focusWindow: self = .focusWindow
            case .paneRowFit: self = .paneRowFit
            case .configQuery: self = .configQuery
            case .configUpdate: self = .configUpdate
            case .notificationDismiss: self = .notificationDismiss
            case .notificationAction: self = .notificationAction
            case .fontSizeAdjust: self = .fontSizeAdjust
            case .searchFocus: self = .searchFocus
            case .searchQuery: self = .searchQuery
            case .searchNext: self = .searchNext
            case .searchPrevious: self = .searchPrevious
            case .searchReplace: self = .searchReplace
            case .searchReplaceAll: self = .searchReplaceAll
            case .searchDismiss: self = .searchDismiss
            }
        }
    }

    private static let maxU64 = UInt64.max
    private static let textTarget = EditorTextTarget(windowID: 3, presentationID: 9, rowIndex: 10, rowID: 11, utf16Offset: 12)
    private static let caretTarget = EditorTextTarget(windowID: 3, presentationID: 9, rowIndex: 100, rowID: maxU64, utf16Offset: 4)
    private static let multibyte = "Café λ 日本語 🚀"
    private static let offerHigh: UInt64 = 0x0102_0304_0506_0708
    private static let offerLow: UInt64 = 0x090A_0B0C_0D0E_0F10
    private static let queueOrigin = Wire.AgentQueue.Origin(workspaceID: 4, recordID: "rec-1")
    private static let queueRow = Wire.AgentQueue.RowIdentity(id: 5, revision: 6)
    private static let queueRemoved = Wire.AgentQueue.RowIdentity(id: 7, revision: 8)

    /// `ready` with the capabilities macOS advertises, which no fixture uses.
    private static var macOSReady: Data {
        var payload = Data([OP_READY, 0, 120, 0, 40, CAPS_VERSION, 20, 1, 2, 1, 3, 1, 1, 1, 1, 0x04, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        payload.append(UInt8(PROTOCOL_VERSION >> 8))
        payload.append(UInt8(PROTOCOL_VERSION & 0xFF))
        payload.append(3)
        return payload
    }

    private static var macOSReadyWithEpoch: Data {
        var payload = macOSReady
        payload.append(contentsOf: [0x01, 0x02, 0x03, 0x04])
        return payload
    }

    private static let rows: [(OutboundAction, Expected)] = [
        (.ready(cols: 120, rows: 40, textInset: 3), .payload(macOSReady)),
        (.ready(cols: 120, rows: 40, textInset: 3, connEpoch: 0x0102_0304), .payload(macOSReadyWithEpoch)),
        (.keyPress(codepoint: 13, modifiers: 0, sequence: 7, composerOffer: maxU64), .fixture("key_press.with_offer")),
        (.resize(cols: 120, rows: 40, textInset: 3), .fixture("resize.text_inset")),
        (.frontendForeground(true), .fixture("frontend_foreground.foreground")),
        (.frontendForeground(false), .fixture("frontend_foreground.background")),
        (.requestKeyframe(lastGoodFrameSequence: 0, generation: 1), .fixture("request_keyframe.no_good_frame")),
        (.frameApplied(generation: 2, frameSequence: 41), .fixture("frame_applied.typical")),
        (.frameRejected(generation: 3, frameSequence: 10, lastAppliedFrameSequence: 9, reason: 1, disposition: 1), .fixture("frame_rejected.truncation")),
        (.windowReferenceMiss(generation: 4, frameSequence: 12, lastAppliedFrameSequence: 11, windowID: 65535), .fixture("window_ref_miss.typical")),
        (.operationNativeResult(NativeOperationResult(
            operationID: maxU64, targetToken: 7, outcome: .superseded,
            evidence: NativePresentationEvidence(targetToken: 7, applicationRevision: 9, generation: 3, frameSeq: 20, windowID: 4, focusReady: false, boundary: .none),
            lastVisible: NativePresentationEvidence(targetToken: 6, applicationRevision: 8, generation: 2, frameSeq: 19, windowID: 4, focusReady: true, boundary: .none)
        )), .fixture("operation_native_result.superseded")),
        (.nativePresentationObservation(NativePresentationEvidence(
            targetToken: 11, applicationRevision: 2, generation: 5, frameSeq: 30, windowID: 1, focusReady: true, boundary: .none
        )), .fixture("native_presentation_observation.focus_ready")),
        (.applicationQuitRequest(requestID: UInt32.max), .fixture("application_quit_request.typical")),
        (.applicationQuitDecision(requestID: 5, decision: 1), .fixture("application_quit_decision.discard")),
        (.fileDialogResult(requestID: 4, outcome: 0, paths: []), .fixture("gui_action.file_dialog_result.cancel")),
        (.fileDialogResult(requestID: 4, outcome: 1, paths: ["/tmp/a λ.png", "/tmp/b.txt"]), .fixture("gui_action.file_dialog_result.open")),
        (.fileDialogResult(requestID: 4, outcome: 2, paths: ["/out λ.txt"]), .fixture("gui_action.file_dialog_result.save_as")),
        (.mouse(row: Int16.min, column: Int16.max, button: 0, modifiers: 15, eventType: 0, clickCount: 3), .fixture("mouse_event.extremes_triple_click")),
        (.editorText(target: caretTarget, button: 3, modifiers: 0, eventType: 2, clickCount: 1, scrollX: 0, scrollY: 0, anchorRow: 12, anchorCol: 40),
         .fixture("editor_text_event.motion_native_caret")),
        (.editorText(target: caretTarget, button: 0, modifiers: 1, eventType: 3, clickCount: 2, scrollX: -1, scrollY: 1),
         .fixture("editor_text_event.drag_edge_scroll")),
        (.textPresentationState(windowID: 3, presentationID: maxU64, state: .active), .fixture("text_presentation_state.active")),
        (.agentPromptFit(windowID: 65534, generation: 3, columns: 80, maxRows: 12), .fixture("gui_action.agent_prompt_fit.typical")),
        (.agentPromptScroll(windowID: 65534, generation: 3, deltaRows: 4), .fixture("gui_action.agent_prompt_scroll.down")),
        (.scrollBatch(windowID: 1, flags: 1, deltaLines: 3, direction: 0, seq: 7, anchorLine: 120, anchorOffset: 2, bufferSequence: 42,
                      authoritativeScrollSeq: 3, foldGeneration: 5, contentEpoch: 9), .fixture("scroll_batch.anchored_down")),
        (.scrollBatch(windowID: 65535, deltaLines: Int16.min, direction: 1, seq: 99), .fixture("scroll_batch.unanchored_up_negative_delta")),
        (.scrollBatch(windowID: 2, flags: 1, deltaLines: -1, direction: 1, seq: UInt32.max, anchorLine: 4, anchorOffset: 0, bufferSequence: UInt64.max,
                      authoritativeScrollSeq: 0x0000_0001_0000_0002, foldGeneration: UInt32.max, contentEpoch: 1), .fixture("scroll_batch.anchored_token_above_u32")),
        (.horizontalPan(windowID: 1, deltaColumns: -4, inputSeq: 1), .fixture("horizontal_pan.left")),
        (.inputBarrier(sequence: 42), .fixture("input_barrier.typical")),
        (.paste(multibyte), .fixture("paste_event.multibyte")),
        (.textCommit(multibyte, origin: .ordered), .fixture("gui_action.text_commit.ordered")),
        (.textCommit("日本", origin: .document(windowID: 3, presentationID: maxU64)), .fixture("gui_action.text_commit.document_composition")),
        (.log(level: 2, message: multibyte), .fixture("log_message.info")),
        (.emptyStateActivate(id: "recent:lib/café.ex"), .fixture("gui_action.empty_state_activate.typical")),
        (.surfaceAction(surface: .singleton(.emptyState), offer: Wire.SurfaceID.singletonOffer, actionID: "composer_focus", rowID: 1), .payload(Self.surfaceActionBytes(192, 1, "composer_focus", 1))),
        (.surfaceActionPayload(surface: .singleton(.emptyState), offer: Wire.SurfaceID.singletonOffer, actionID: "composer_change", rowID: 0, auxID: 0, payload: "Plan λ"), .payload(Self.surfaceActionPayloadBytes(192, 1, "composer_change", 0, 0, "Plan λ"))),
        (.surfaceActionPayload(surface: .singleton(.emptyState), offer: Wire.SurfaceID.singletonOffer, actionID: "act_menu", rowID: 0, auxID: 0, payload: "project-1"), .payload(Self.surfaceActionPayloadBytes(192, 1, "act_menu", 0, 0, "project-1"))),
        (.surfaceAction(surface: .singleton(.newProjectModal), offer: Wire.SurfaceID.singletonOffer, actionID: "submit", rowID: 0), .payload(Self.surfaceActionBytes(193, 1, "submit", 0))),
        (.surfaceActionPayload(surface: .singleton(.newProjectModal), offer: Wire.SurfaceID.singletonOffer, actionID: "change", rowID: 0, auxID: 0, payload: "~/code/pulse-cli"), .payload(Self.surfaceActionPayloadBytes(193, 1, "change", 0, 0, "~/code/pulse-cli"))),
        (.surfaceAction(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_font_size", rowID: 14), .payload(Self.surfaceActionBytes(194, 1, "set_font_size", 14))),
        (.surfaceActionPayload(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "select_step", rowID: 0, auxID: 0, payload: "keys"), .payload(Self.surfaceActionPayloadBytes(194, 1, "select_step", 0, 0, "keys"))),
        (.surfaceAction(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_mcp_server", rowID: 2), .payload(Self.surfaceActionBytes(194, 1, "set_mcp_server", 2))),
        (.surfaceAction(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "remote_host_focus", rowID: 1), .payload(Self.surfaceActionBytes(194, 1, "remote_host_focus", 1))),
        (.surfaceAction(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "remote_host_add", rowID: 0), .payload(Self.surfaceActionBytes(194, 1, "remote_host_add", 0))),
        (.surfaceActionPayload(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "toggle_mcp_harness", rowID: 0, auxID: 0, payload: "cursor"), .payload(Self.surfaceActionPayloadBytes(194, 1, "toggle_mcp_harness", 0, 0, "cursor"))),
        (.surfaceActionPayload(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "remote_host_change", rowID: 0, auxID: 0, payload: "dev@box:2222"), .payload(Self.surfaceActionPayloadBytes(194, 1, "remote_host_change", 0, 0, "dev@box:2222"))),
        (.surfaceActionPayload(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "remote_host_remove", rowID: 0, auxID: 0, payload: "dev@box:22"), .payload(Self.surfaceActionPayloadBytes(194, 1, "remote_host_remove", 0, 0, "dev@box:22"))),
        (FrontendActionComposition.outbound(OnboardingView.Action.adjustFontSize(0)), .fixture("gui_action.surface_action.onboarding_font_size_decrease")),
        (FrontendActionComposition.outbound(OnboardingView.Action.adjustFontSize(1)), .fixture("gui_action.surface_action.onboarding_font_size_increase")),
        (FrontendActionComposition.outbound(OnboardingView.Action.toggleAiPlugin(pluginID: "claude_bridge", selected: true)), .fixture("gui_action.surface_action_payload.onboarding_ai_plugin_select")),
        (FrontendActionComposition.outbound(OnboardingView.Action.toggleAiPlugin(pluginID: "claude_bridge", selected: false)), .fixture("gui_action.surface_action_payload.onboarding_ai_plugin_deselect")),
        (FrontendActionComposition.outbound(OnboardingView.Action.setAppleIntelligence(false)), .fixture("gui_action.surface_action.onboarding_apple_intelligence_off")),
        (FrontendActionComposition.outbound(OnboardingView.Action.setAppleIntelligence(true)), .fixture("gui_action.surface_action.onboarding_apple_intelligence_on")),
        (FrontendActionComposition.outbound(EmptyStateView.Action.activateItem(id: "action-project_find_file")), .fixture("gui_action.surface_action_payload.home_activate_quick_action")),
        (FrontendActionComposition.outbound(EmptyStateView.Action.activateItem(id: "action-project_add")), .fixture("gui_action.surface_action_payload.home_activate_add_project")),
        (FrontendActionComposition.outbound(EmptyStateView.Action.activateItem(id: "action-agent_session_history")), .fixture("gui_action.surface_action_payload.home_activate_all_sessions")),
        (FrontendActionComposition.outbound(EmptyStateView.Action.activateItem(id: "task-7b0d6c47")), .fixture("gui_action.surface_action_payload.home_activate_chat")),
        (.onboardingOAuthStart, .fixture("gui_action.onboarding_oauth_start.empty")),
        (.onboardingOAuthCancel, .fixture("gui_action.onboarding_oauth_cancel.empty")),
        (.onboardingOAuthSignOut, .fixture("gui_action.onboarding_oauth_sign_out.empty")),
        (.onboardingApiKeySave(providerID: "anthropic", apiKey: "demo-placeholder-key"), .fixture("gui_action.onboarding_api_key_save.typical")),
        (.onboardingApiKeyDelete(providerID: "anthropic"), .fixture("gui_action.onboarding_api_key_delete.typical")),
        (FrontendActionComposition.outbound(OnboardingView.Action.gatewayToggle(expanded: false)), .fixture("gui_action.surface_action.onboarding_gateway_collapse")),
        (FrontendActionComposition.outbound(OnboardingView.Action.gatewayToggle(expanded: true)), .fixture("gui_action.surface_action.onboarding_gateway_expand")),
        (.onboardingGatewayUpdate(.setName("acme")), .fixture("gui_action.onboarding_gateway_update.set_name")),
        (.onboardingGatewayUpdate(.setBaseURL("https://llm.acme.internal/v1")), .fixture("gui_action.onboarding_gateway_update.set_base_url")),
        (.onboardingGatewayUpdate(.setToken("demo-bearer-token")), .fixture("gui_action.onboarding_gateway_update.set_token")),
        (.onboardingGatewayUpdate(.setToken("")), .fixture("gui_action.onboarding_gateway_update.clear_token")),
        (.onboardingGatewayUpdate(.toggleModel(modelID: "llama-3.3-70b", selected: true)), .fixture("gui_action.onboarding_gateway_update.toggle_model")),
        (.onboardingGatewayUpdate(.upsertManualModel(modelID: "acme-coder-32b", tools: true, contextWindow: 131_072, maxOutput: 16_384)), .fixture("gui_action.onboarding_gateway_update.upsert_manual_model")),
        (.onboardingGatewayUpdate(.removeManualModel(modelID: "acme-coder-32b")), .fixture("gui_action.onboarding_gateway_update.remove_manual_model")),
        (.onboardingGatewayVerify, .fixture("gui_action.onboarding_gateway_verify.empty")),
        (.onboardingGatewayDiscardDraft, .fixture("gui_action.onboarding_gateway_discard_draft.empty")),
        (.onboardingAiInputFocus(focused: false), .fixture("gui_action.onboarding_ai_input_focus.blur")),
        (.onboardingAiInputFocus(focused: true), .fixture("gui_action.onboarding_ai_input_focus.focus")),
        (FrontendActionComposition.outbound(OnboardingView.Action.retryFailed), .fixture("gui_action.surface_action.onboarding_retry_failed")),
        (FrontendActionComposition.outbound(OnboardingView.Action.openHome), .fixture("gui_action.surface_action.onboarding_open_home")),
        (.tasksDrawerAction(rowID: "task-1", action: "select", offer: 5), .fixture("gui_action.tasks_drawer_action.click")),
        (.tasksDrawerAction(rowID: "", action: "empty:agent_new", offer: 5, targetVisible: true), .fixture("gui_action.tasks_drawer_action.click_visible_empty_row")),
        (.tasksDrawerKey(codepoint: 121, modifiers: 0, offer: 5), .fixture("gui_action.tasks_drawer_action.key")),
        (.tasksDrawerKey(codepoint: 13, modifiers: 2, offer: 5, targetVisible: true), .fixture("gui_action.tasks_drawer_action.key_visible")),
        (.taskReviewAction(windowID: 2, generation: 3, offer: 4, intent: .field(line: 10, index: 1)), .fixture("gui_action.task_review_action.press_field")),
        (.taskReviewAction(windowID: 2, generation: 3, offer: 4, intent: .keep), .fixture("gui_action.task_review_action.task_review_keep")),
        (.taskReviewAction(windowID: 2, generation: 3, offer: 4, intent: .reject), .fixture("gui_action.task_review_action.task_review_reject")),
        (.taskReviewAction(windowID: 2, generation: 3, offer: 4, intent: .keepAll), .fixture("gui_action.task_review_action.task_review_keep_all")),
        (.taskReviewAction(windowID: 2, generation: 3, offer: 0, intent: .fit(columns: 80, rows: 30)), .fixture("gui_action.task_review_action.fit")),
        (.surfaceAction(surface: .structuredList(.diagnostics), offer: 9, actionID: "close", rowID: 0), .fixture("gui_action.surface_action.close")),
        (.surfaceAction(surface: .structuredList(.diagnostics), offer: 9, actionID: "visit", rowID: 42), .fixture("gui_action.surface_action.visit")),
        (.surfaceAction(surface: .structuredList(.diagnostics), offer: 9, actionID: "lsp_restart", rowID: 0), .fixture("gui_action.surface_action.remedy")),
        (.surfaceAction(surface: .structuredList(.quickfix), offer: maxU64, actionID: "visit", rowID: maxU64), .fixture("gui_action.surface_action.quickfix_visit_limits")),
        (.surfaceActionPayload(surface: .structuredList(.output), offer: 9, actionID: "set_query", rowID: 0, auxID: 0, payload: "error λ"), .fixture("gui_action.surface_action_payload.output_set_query")),
        (.surfaceActionPayload(surface: .structuredList(.output), offer: 9, actionID: "scroll_away", rowID: 42, auxID: 5, payload: ""), .fixture("gui_action.surface_action_payload.output_scroll_away")),
        (.surfaceActionPayload(surface: .structuredList(.extensionSidebar), offer: maxU64, actionID: "commit", rowID: 0, auxID: 0, payload: "fix: λ\n\nbody"), .fixture("gui_action.surface_action_payload.git_commit")),
        (.agentNotificationOpen(alert: UUID(uuid: (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16))), .fixture("gui_action.agent_notification_open.typical")),
        (.pickerQueryChanged(generation: 4, editSequence: 9, text: multibyte), .fixture("gui_action.picker_query_changed.typical")),
        (.pickerItemActivate(generation: 4, activationID: 17), .fixture("gui_action.picker_item_activate.typical")),
        (.actMenuAction(offerID: 9, actionID: 65535), .fixture("gui_action.act_menu_action.pointer")),
        (.actMenuAction(offerID: 9, actionID: 0, targetVisible: true), .fixture("gui_action.act_menu_action.pointer_bound")),
        (.actMenuKey(offerID: 9, codepoint: 0x10FFFF, modifiers: 4, targetVisible: false), .fixture("gui_action.act_menu_action.key")),
        (.actMenuFilterText(offerID: 9, text: "ren λ"), .fixture("gui_action.act_menu_action.filter_text")),
        (.actMenuTarget(.picker(generation: 4, activationID: 17)), .fixture("gui_action.act_menu_target.picker")),
        (.actMenuTarget(.fold(windowID: 2, generation: 3, sourceLine: 40)), .fixture("gui_action.act_menu_target.fold")),
        (.actMenuTarget(.fileTree(generation: 3, itemID: "lib/a.ex")), .fixture("gui_action.act_menu_target.file_tree")),
        (.actMenuTarget(.approval(sessionID: "s-1", requestID: "r-1", toolCallID: "c-1")), .fixture("gui_action.act_menu_target.approval")),
        (.actMenuTarget(.tasksDrawer(rowID: "task-1", offer: 0)), .fixture("gui_action.act_menu_target.tasks_row")),
        (.reviewRibbonAct(windowID: 2, gutterRevision: 3, kind: .pending, unit: 4, sourceLine: 10, byteColumn: 5, screenRow: 6, screenColumn: 7),
         .fixture("gui_action.review_ribbon_act.text")),
        (.reviewRibbonAct(windowID: 2, gutterRevision: 3, kind: .deletion, unit: 4, sourceLine: 0, byteColumn: 0, screenRow: 0, screenColumn: 0),
         .fixture("gui_action.review_ribbon_act.deletion")),
        (.pickerFit(generation: 4, rows: 65535), .fixture("gui_action.picker_fit.typical")),
        (.fileTreeEditConfirm(token: 3, text: "new name λ.ex"), .fixture("gui_action.file_tree_edit_confirm.typical")),
        (.fileTreeEditCancel, .fixture("gui_action.file_tree_edit_cancel.empty")),
        (.fileTreeDrop(sourcePaths: ["/src/a.ex", "/src/λ.ex"], targetIndex: 3, targetID: "dir:lib", targetPathHash: 0xDEAD_BEEF,
                       targetPath: "/src/lib", targetIsDirectory: true, modifiers: 4, generation: 8), .fixture("gui_action.file_tree_drop.into_directory")),
        (.fileTreeCollapseAll, .fixture("gui_action.file_tree_collapse_all.empty")),
        (.fileTreeRefresh, .fixture("gui_action.file_tree_refresh.empty")),
        (.semanticItemActivate(surface: .fileTree, intent: 1, generation: 6, itemID: Data("item:λ".utf8)),
         .fixture("gui_action.semantic_item_activate.file_tree_primary")),
        (.togglePanel(panel: 2), .fixture("gui_action.toggle_panel.typical")),
        (.extensionAction(extensionID: "acme.tools", action: "run", payload: Data([0, 1, 2, 255])), .fixture("gui_action.extension_action.with_payload")),
        (.systemWillSleep, .fixture("gui_action.system_will_sleep.empty")),
        (.systemDidWake, .fixture("gui_action.system_did_wake.empty")),
        (.systemWillUnmount(volumePath: "/Volumes/USB λ"), .fixture("gui_action.system_will_unmount.typical")),
        (.powerThermalState(lowPowerMode: false, thermalState: 2), .fixture("gui_action.power_thermal_state.serious")),
        (.commandCopy, .fixture("gui_action.cmd_copy.empty")),
        (.commandCut, .fixture("gui_action.cmd_cut.empty")),
        (.agentToolApproval(sessionId: "s-1", requestId: "r-1", toolCallId: "call-λ", decision: .approve), .fixture("gui_action.agent_tool_approval.approve")),
        (.agentToolApproval(sessionId: "s-1", requestId: "r-1", toolCallId: "call-λ", decision: .approveSession), .fixture("gui_action.agent_tool_approval.approve_session")),
        (.agentToolApproval(sessionId: "s-1", requestId: "r-1", toolCallId: "call-λ", decision: .approveTurn), .fixture("gui_action.agent_tool_approval.approve_turn")),
        (.agentToolApproval(sessionId: "s-1", requestId: "r-1", toolCallId: "call-λ", decision: .reject), .fixture("gui_action.agent_tool_approval.reject")),
        (.agentToolApproval(sessionId: "s-1", requestId: "r-1", toolCallId: "call-λ", decision: .approveRuleSession),
         .fixture("gui_action.agent_tool_approval.approve_rule_session")),
        (.agentToolApproval(sessionId: "s-1", requestId: "r-1", toolCallId: "call-λ", decision: .approveRuleProject),
         .fixture("gui_action.agent_tool_approval.approve_rule_project")),
        (.agentToolToggle(messageID: UInt32.max), .fixture("gui_action.agent_tool_toggle.typical")),
        (.agentReadRetainedOutput(messageID: 9, offer: Wire.RetainedOutputOffer(high: offerHigh, low: offerLow)),
         .fixture("gui_action.agent_read_retained_output.typical")),
        (.agentOpenTranscriptSource(messageID: 9, offer: Wire.TranscriptSourceOffer(high: offerHigh, low: offerLow, label: "")),
         .fixture("gui_action.agent_open_transcript_source.typical")),
        (.agentFolderRecovery(messageID: 9, offer: Wire.FolderRecoveryOffer(high: offerHigh, low: offerLow, label: "", keyHint: "")),
         .fixture("gui_action.agent_folder_recovery.typical")),
        (.agentComposerSubmit(generation: 3, offer: maxU64), .fixture("gui_action.agent_composer_submit.with_offer")),
        (.agentComposerSubmit(generation: 3, offer: 0), .fixture("gui_action.agent_composer_submit.no_offer")),
        (.agentComposerQueue(generation: 3, offer: 0, followUp: false,
                             target: AgentQueueTarget(turn: AgentStopTarget(sessionID: "s-1", requestID: "r-1"), sequence: 1)),
         .fixture("gui_action.agent_composer_queue.steering")),
        (.agentComposerQueue(generation: 3, offer: 5, followUp: true,
                             target: AgentQueueTarget(turn: AgentStopTarget(sessionID: "s-1", requestID: "r-1"), sequence: maxU64)),
         .fixture("gui_action.agent_composer_queue.follow_up")),
        (.agentQueueAction(.select, origin: queueOrigin, row: queueRow, removed: nil), .fixture("gui_action.agent_queue_action.select")),
        (.agentQueueAction(.pasteAfter, origin: queueOrigin, row: queueRow, removed: queueRemoved), .fixture("gui_action.agent_queue_action.paste_after")),
        (.agentQueueAction(.pasteAfter, origin: queueOrigin, row: nil, removed: queueRemoved),
         .fixture("gui_action.agent_queue_action.paste_after_nothing_waiting")),
        (.agentQueueAction(.close, origin: queueOrigin, row: nil, removed: nil), .fixture("gui_action.agent_queue_action.close")),
        (.agentQueueAction(.sendNow, origin: queueOrigin, row: queueRow, removed: nil), .fixture("gui_action.agent_queue_action.send_now")),
        (.subagentPeek(.started, windowID: 3, displayed: "", target: "child-1", row: 0, column: 0), .fixture("gui_action.subagent_peek_action.started")),
        (.subagentPeek(.sibling, windowID: 4, displayed: "child-1", target: "child-2", row: 0, column: 0), .fixture("gui_action.subagent_peek_action.sibling")),
        (.subagentPeek(.compose, windowID: 4, displayed: "child-1", target: "", row: 2, column: 7), .fixture("gui_action.subagent_peek_action.compose")),
        (.subagentPeek(.insertText, windowID: 65534, displayed: "42", target: "hello λ", row: 0, column: 0),
         .fixture("gui_action.subagent_peek_action.insert_text")),
        (.agentQuestionAction(offer: maxU64, step: 4, action: .choose, index: 8), .fixture("gui_action.agent_question_action.action_0")),
        (.agentStopTurn(AgentStopTarget(sessionID: "s-1", requestID: "r-λ")), .fixture("gui_action.agent_stop_turn.typical")),
        (.agentReviewOpen(AgentPaneTarget(windowID: 0x0102, generation: 0x0102_0304_0506_0708)),
         .payload(Data([OP_GUI_ACTION, GUI_ACTION_EXECUTE_COMMAND, 0, 38] + Array("task_review_open:258:72623859790382856".utf8)))),
        (.agentContinueTurn(AgentStopTarget(sessionID: "s-1", requestID: "r-0")), .fixture("gui_action.agent_continue_turn.typical")),
        (.agentStartRemedy(.retry), .fixture("gui_action.agent_start_remedy.retry")),
        (.agentStartRemedy(.setUpProvider), .fixture("gui_action.agent_start_remedy.set_up_provider")),
        (.executeCommand(name: "buffer_next"), .fixture("gui_action.execute_command.typical")),
        (.openFile(path: "/src/lib/café.ex"), .fixture("gui_action.open_file.typical")),
        (.dropFiles(dropID: 1, target: .text(textTarget), paths: ["/tmp/a λ.png", "/tmp/b.txt"]), .fixture("gui_action.drop_files.text_position")),
        (.dropFiles(dropID: UInt32.max, target: .agentTranscript, paths: ["/x"]), .fixture("gui_action.drop_files.transcript")),
        (.dropImageData(
            dropID: 1,
            target: .text(textTarget),
            image: DroppedImageData(
                mediaType: "image/png",
                suggestedName: "shot λ.png",
                sourceLabel: "Firefox",
                data: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D])
            )
        ), .fixture("gui_action.drop_image_data.text_position")),
        (.dropImageData(
            dropID: UInt32.max,
            target: .agentTranscript,
            image: DroppedImageData(
                mediaType: "",
                suggestedName: "",
                sourceLabel: "",
                data: Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
            )
        ), .fixture("gui_action.drop_image_data.transcript")),
        (.dropImageData(
            dropID: 4,
            target: .homeComposer(offer: 91),
            image: DroppedImageData(
                mediaType: "image/webp",
                suggestedName: "clip.webp",
                sourceLabel: "Safari",
                data: Data([0x52, 0x49, 0x46, 0x46, 0x01, 0x02, 0x03, 0x04, 0x57, 0x45, 0x42, 0x50])
            )
        ), .fixture("gui_action.drop_image_data.home")),
        (.inlineObjectAction(objectID: 7, intent: .open), .fixture("gui_action.inline_object_action.open")),
        (.inlineObjectAction(objectID: 7, intent: .remove), .fixture("gui_action.inline_object_action.remove")),
        (.inlineObjectAction(objectID: 7, intent: .actMenu), .fixture("gui_action.inline_object_action.menu")),
        (.inlineObjectAction(objectID: 7, intent: .move(textTarget)), .fixture("gui_action.inline_object_action.move")),
        (.spaceLeaderGesture(.begin), .fixture("gui_action.space_leader_gesture.begin")),
        (.spaceLeaderGesture(.tap), .fixture("gui_action.space_leader_gesture.tap")),
        (.spaceLeaderGesture(.repeatInitial), .fixture("gui_action.space_leader_gesture.repeat_initial")),
        (.spaceLeaderGesture(.repeatNext), .fixture("gui_action.space_leader_gesture.repeat_next")),
        (.spaceLeaderGesture(.chord(codepoint: 102, modifiers: 15)), .fixture("gui_action.space_leader_gesture.chord")),
        (.spaceLeaderGesture(.cancel), .fixture("gui_action.space_leader_gesture.cancel")),
        (.whichKeyPress(path: "SPC f", codepoint: 102, modifiers: 0), .fixture("gui_action.which_key_press.typical")),
        (.whichKeyBack(path: "SPC"), .fixture("gui_action.which_key_back.typical")),
        (.findPasteboardSearch(text: "", direction: 1), .fixture("gui_action.find_pasteboard_search.backward")),
        (.chatScrolledAwayFromBottom, .fixture("gui_action.chat_scrolled_away_from_bottom.empty")),
        (.chatReturnedToBottom, .fixture("gui_action.chat_returned_to_bottom.empty")),
        (.chatVisibleAnchor(epoch: 7, entryID: 0, blockIndex: -1), .fixture("gui_action.chat_visible_anchor.clear")),
        (.chatVisibleAnchor(epoch: 7, entryID: 42, blockIndex: 3), .fixture("gui_action.chat_visible_anchor.typical")),
        (.chatVisibleAnchor(epoch: 7, entryID: 42, blockIndex: -1), .fixture("gui_action.chat_visible_anchor.whole_entry")),
        (.scrollToLine(windowID: 3, generation: maxU64, line: UInt32.max), .fixture("gui_action.scroll_to_line.typical")),
        (.scrollToVisualRank(windowID: 3, presentationID: 9, rank: 120), .fixture("gui_action.scroll_to_visual_rank.typical")),
        (.foldToggleAtLine(windowID: 2, generation: 5, bufferLine: 40), .fixture("gui_action.fold_toggle_at_line.typical")),
        (.focusWindow(windowID: 65535, generation: maxU64), .fixture("gui_action.focus_window.typical")),
        (.paneRowFit(windowID: 2, generation: 9, rows: 24), .fixture("gui_action.pane_row_fit.typical")),
        (.configQuery, .fixture("gui_action.config_query.empty")),
        (.configUpdate(key: "wrap", value: .bool(true)), .fixture("gui_action.config_update.wrap_1")),
        (.configUpdate(key: "cursorline", value: .bool(false)), .fixture("gui_action.config_update.cursorline_1")),
        (.configUpdate(key: "tab_width", value: .int(-1)), .fixture("gui_action.config_update.tab_width_2")),
        (.configUpdate(key: "font_family", value: .string("JetBrains Mono λ")), .fixture("gui_action.config_update.font_family_3")),
        (.configUpdate(key: "line_numbers", value: .atom("relative")), .fixture("gui_action.config_update.line_numbers_4")),
        (.configUpdate(key: "font_size", value: .float(13.5)), .fixture("gui_action.config_update.font_size_5")),
        (.notificationDismiss(id: "n-1"), .fixture("gui_action.notification_dismiss.typical")),
        (.notificationAction(id: "n-1", actionID: "retry λ"), .fixture("gui_action.notification_action.typical")),
        (.fontSizeAdjust(direction: 1), .fixture("gui_action.font_size_adjust.increase")),
        (.searchFocus(replaceMode: false), .fixture("gui_action.search_focus.find")),
        (.searchFocus(replaceMode: true), .fixture("gui_action.search_focus.replace")),
        (.searchQuery(sessionID: 2, editSequence: 5, query: "fo+ λ", flags: 7), .fixture("gui_action.search_query.typical")),
        (.searchNext, .fixture("gui_action.search_next.empty")),
        (.searchPrevious, .fixture("gui_action.search_prev.empty")),
        (.searchReplace(replacement: "bar λ"), .fixture("gui_action.search_replace.typical")),
        (.searchReplaceAll(replacement: ""), .fixture("gui_action.search_replace_all.empty")),
        (.searchDismiss, .fixture("gui_action.search_dismiss.empty")),
    ]

    private static func appendU64(_ value: UInt64, to data: inout Data) {
        for shift in stride(from: 56, through: 0, by: -8) {
            data.append(UInt8((value >> shift) & 0xFF))
        }
    }

    private static func surfaceActionBytes(_ surfaceID: UInt8, _ offer: UInt64, _ actionID: String, _ rowID: UInt64) -> Data {
        let actionBytes = Data(actionID.utf8)
        var data = Data([OP_GUI_ACTION, GUI_ACTION_SURFACE_ACTION, surfaceID])
        appendU64(offer, to: &data)
        data.append(UInt8(actionBytes.count))
        data.append(actionBytes)
        appendU64(rowID, to: &data)
        return data
    }

    private static func surfaceActionPayloadBytes(_ surfaceID: UInt8, _ offer: UInt64, _ actionID: String, _ rowID: UInt64, _ auxID: UInt64, _ payload: String) -> Data {
        let actionBytes = Data(actionID.utf8)
        let payloadBytes = Data(payload.utf8)
        var data = Data([OP_GUI_ACTION, GUI_ACTION_SURFACE_ACTION_PAYLOAD, surfaceID])
        appendU64(offer, to: &data)
        data.append(UInt8(actionBytes.count))
        data.append(actionBytes)
        appendU64(rowID, to: &data)
        appendU64(auxID, to: &data)
        data.append(UInt8((payloadBytes.count >> 8) & 0xFF))
        data.append(UInt8(payloadBytes.count & 0xFF))
        data.append(payloadBytes)
        return data
    }

    private static func goldenPayloads() throws -> [String: Data] {
        let path = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("test/fixtures/protocol_golden/frontend_to_beam.json")
        let entries = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [[String: Any]])
        var payloads: [String: Data] = [:]
        for entry in entries {
            if let name = entry["name"] as? String, let base64 = entry["payload"] as? String, let payload = Data(base64Encoded: base64) {
                payloads[name] = payload
            }
        }
        return payloads
    }

    @Test("every OutboundAction case has a row")
    func everyCaseHasARow() {
        let covered = Set(Self.rows.map { Case($0.0) })
        let missing = Case.allCases.filter { !covered.contains($0) }
        #expect(missing.isEmpty, "OutboundAction cases with no row: \(missing)")
    }

    @Test("every row encodes to its golden payload through wireMessage and MingaOutboundEncoder")
    func everyRowMatchesItsPayload() throws {
        let golden = try Self.goldenPayloads()
        for (action, expected) in Self.rows {
            let payload: Data
            switch expected {
            case .fixture(let name):
                payload = try #require(golden[name], "no fixture named \(name)")
            case .payload(let bytes):
                payload = bytes
            }
            var packet = Data([UInt8(payload.count >> 24 & 0xFF), UInt8(payload.count >> 16 & 0xFF), UInt8(payload.count >> 8 & 0xFF), UInt8(payload.count & 0xFF)])
            packet.append(payload)
            let encoded = MingaOutboundEncoder.encode(action.wireMessage)
            #expect(encoded == packet, "\(action) does not match \(expected)")
        }
    }

    @Test("Home Hub and New project modal compose to singleton surface_action messages")
    func singletonSurfaceComposition() {
        #expect(
            FrontendActionComposition.outbound(.openActMenu(id: "project-1"))
                == .surfaceActionPayload(surface: .singleton(.emptyState), offer: 1, actionID: "act_menu", rowID: 0, auxID: 0, payload: "project-1")
        )
        #expect(
            FrontendActionComposition.outbound(.focusComposer(true))
                == .surfaceAction(surface: .singleton(.emptyState), offer: 1, actionID: "composer_focus", rowID: 1)
        )
        #expect(
            FrontendActionComposition.outbound(.changeComposer("hi"))
                == .surfaceActionPayload(surface: .singleton(.emptyState), offer: 1, actionID: "composer_change", rowID: 0, auxID: 0, payload: "hi")
        )
        #expect(
            FrontendActionComposition.outbound(.submitComposer)
                == .surfaceAction(surface: .singleton(.emptyState), offer: 1, actionID: "composer_submit", rowID: 0)
        )
        #expect(
            FrontendActionComposition.outbound(.insertComposerNewline)
                == .surfaceAction(surface: .singleton(.emptyState), offer: 1, actionID: "composer_insert_newline", rowID: 0)
        )
        #expect(
            FrontendActionComposition.outbound(.pickModel)
                == .surfaceAction(surface: .singleton(.emptyState), offer: 1, actionID: "pick_model", rowID: 0)
        )
        #expect(
            FrontendActionComposition.outbound(.review)
                == .surfaceAction(surface: .singleton(.emptyState), offer: 1, actionID: "review", rowID: 0)
        )
        #expect(
            FrontendActionComposition.outbound(NewProjectModalView.Action.changePath("~/code/app"))
                == .surfaceActionPayload(surface: .singleton(.newProjectModal), offer: 1, actionID: "change", rowID: 0, auxID: 0, payload: "~/code/app")
        )
        #expect(
            FrontendActionComposition.outbound(NewProjectModalView.Action.submit)
                == .surfaceAction(surface: .singleton(.newProjectModal), offer: 1, actionID: "submit", rowID: 0)
        )
        #expect(
            FrontendActionComposition.outbound(NewProjectModalView.Action.cancel)
                == .surfaceAction(surface: .singleton(.newProjectModal), offer: 1, actionID: "cancel", rowID: 0)
        )
    }
}
