import Foundation
import MingaProtocol
import MingaRustCore
import MingaUI

/// Describes each outbound action for the shared Rust encoder (`MingaOutboundEncoder`), which writes every byte macOS sends to the BEAM.
///
/// This file only places each action's fields in the descriptor slots that `rust/minga-macos-core/src/outbound.rs` names for its message. Field order, widths, length prefixes and `{:packet, 4}` framing belong to the Rust core.
extension OutboundAction {
    /// The descriptor the Rust encoder builds this action's message from.
    package nonisolated var wireMessage: MingaOutboundMessage {
        switch self {
        case .ready(let cols, let rows, let textInset, let connEpoch):
            return MingaOutboundMessage(
                opcode: OP_READY,
                u8s: [textInset],
                flags: [true, connEpoch != nil],
                u16s: [cols, rows],
                u32s: connEpoch.map { [$0] } ?? []
            )
        case .keyPress(let codepoint, let modifiers, let sequence, let composerOffer):
            return MingaOutboundMessage(opcode: OP_KEY_PRESS, u8s: [modifiers], u32s: [codepoint, sequence], u64s: [composerOffer])
        case .resize(let cols, let rows, let textInset):
            return MingaOutboundMessage(opcode: OP_RESIZE, u8s: [textInset], flags: [true], u16s: [cols, rows])
        case .frontendForeground(let foreground):
            return MingaOutboundMessage(opcode: OP_FRONTEND_FOREGROUND, flags: [foreground])
        case .requestKeyframe(let lastGoodFrameSequence, let generation):
            return MingaOutboundMessage(opcode: OP_REQUEST_KEYFRAME, u32s: [lastGoodFrameSequence, generation])
        case .frameApplied(let generation, let frameSequence):
            return MingaOutboundMessage(opcode: OP_FRAME_APPLIED, u32s: [generation, frameSequence])
        case .frameRejected(let generation, let frameSequence, let lastAppliedFrameSequence, let reason, let disposition):
            return MingaOutboundMessage(opcode: OP_FRAME_REJECTED, u8s: [reason, disposition], u32s: [generation, frameSequence, lastAppliedFrameSequence])
        case .windowReferenceMiss(let generation, let frameSequence, let lastAppliedFrameSequence, let windowID):
            return MingaOutboundMessage(opcode: OP_WINDOW_REF_MISS, u16s: [windowID], u32s: [generation, frameSequence, lastAppliedFrameSequence])
        case .operationNativeResult(let result):
            let evidence = result.evidence
            let last = result.lastVisible
            return MingaOutboundMessage(
                opcode: OP_OPERATION_NATIVE_RESULT,
                kind: result.outcome.rawValue,
                u8s: [evidence.boundary.rawValue],
                flags: [evidence.focusReady, last?.focusReady ?? false],
                u16s: [evidence.windowID, last?.windowID ?? 0],
                u32s: [
                    evidence.generation, evidence.frameSeq, evidence.applicationRevision,
                    last?.generation ?? 0, last?.frameSeq ?? 0, last?.applicationRevision ?? 0,
                ],
                u64s: [result.operationID, result.targetToken, last?.targetToken ?? 0]
            )
        case .nativePresentationObservation(let evidence):
            return MingaOutboundMessage(
                opcode: OP_NATIVE_PRESENTATION_OBSERVATION,
                flags: [evidence.focusReady],
                u16s: [evidence.windowID],
                u32s: [evidence.applicationRevision, evidence.generation, evidence.frameSeq],
                u64s: [evidence.targetToken]
            )
        case .applicationQuitRequest(let requestID):
            return MingaOutboundMessage(opcode: OP_APPLICATION_QUIT_REQUEST, u32s: [requestID])
        case .applicationQuitDecision(let requestID, let decision):
            return MingaOutboundMessage(opcode: OP_APPLICATION_QUIT_DECISION, kind: decision, u32s: [requestID])
        case .fileDialogResult(let requestID, let outcome, let paths):
            // The BEAM reads Open's paths as a list and Save as's one path as a string.
            if outcome == 2 {
                return .guiAction(GUI_ACTION_FILE_DIALOG_RESULT, kind: outcome, u32s: [requestID], bytes: [Data((paths.first ?? "").utf8)])
            }
            return .guiAction(GUI_ACTION_FILE_DIALOG_RESULT, kind: outcome, u32s: [requestID], list: paths.map { Data($0.utf8) })
        case .mouse(let row, let column, let button, let modifiers, let eventType, let clickCount):
            return MingaOutboundMessage(opcode: OP_MOUSE_EVENT, u8s: [button, modifiers, eventType, clickCount], i32s: [Int32(row), Int32(column)])
        case .editorText(let target, let button, let modifiers, let eventType, let clickCount, let scrollX, let scrollY, let anchorRow, let anchorCol):
            // Native hover protects the displayed caret in points, so it names no terminal caret row.
            var message = target.positionMessage(opcode: OP_EDITOR_TEXT_EVENT)
            message.u8s = [button, modifiers, eventType, clickCount]
            message.i32s = [Int32(scrollX), Int32(scrollY)]
            message.u16s = [target.windowID, anchorRow, anchorCol, UInt16.max]
            return message
        case .textPresentationState(let windowID, let presentationID, let state):
            return MingaOutboundMessage(opcode: OP_TEXT_PRESENTATION_STATE, kind: state.rawValue, u16s: [windowID], u64s: [presentationID])
        case .agentPromptFit(let windowID, let generation, let columns, let maxRows, let proportional):
            return .guiAction(
                GUI_ACTION_AGENT_PROMPT_FIT,
                u16s: [windowID, columns, maxRows],
                u64s: [generation],
                bytes: proportional.map { [$0.encodedBytes] } ?? []
            )
        case .agentPromptScroll(let windowID, let generation, let deltaRows):
            return .guiAction(GUI_ACTION_AGENT_PROMPT_SCROLL, u16s: [windowID], i32s: [deltaRows], u64s: [generation])
        case .scrollBatch(let windowID, let flags, let deltaLines, let direction, let seq, let anchorLine, let anchorOffset, let bufferSequence, let authoritativeScrollSeq, let foldGeneration, let contentEpoch):
            return MingaOutboundMessage(
                opcode: OP_SCROLL_BATCH,
                kind: direction,
                u8s: [flags],
                u16s: [windowID, anchorOffset],
                i32s: [Int32(deltaLines)],
                u32s: [seq, anchorLine, foldGeneration, contentEpoch],
                u64s: [bufferSequence, authoritativeScrollSeq]
            )
        case .horizontalPan(let windowID, let deltaColumns, let inputSeq):
            return MingaOutboundMessage(opcode: OP_HORIZONTAL_PAN, u16s: [windowID], i32s: [Int32(deltaColumns)], u32s: [inputSeq])
        case .inputBarrier(let sequence):
            return MingaOutboundMessage(opcode: OP_INPUT_BARRIER, u32s: [sequence])
        case .paste(let text):
            return MingaOutboundMessage(opcode: OP_PASTE_EVENT, bytes: [Data(text.utf8)])
        case .textCommit(let text, .ordered):
            return .guiAction(GUI_ACTION_TEXT_COMMIT, kind: 0, bytes: [Data(text.utf8)])
        case .textCommit(let text, .document(let windowID, let presentationID)):
            return .guiAction(GUI_ACTION_TEXT_COMMIT, kind: 1, u16s: [windowID], u64s: [presentationID], bytes: [Data(text.utf8)])
        case .log(let level, let message):
            return MingaOutboundMessage(opcode: OP_LOG_MESSAGE, u8s: [level], bytes: [Data(message.utf8)])
        case .emptyStateActivate(let id):
            return .guiAction(GUI_ACTION_EMPTY_STATE_ACTIVATE, bytes: [Data(id.utf8)])
        case .emptyStateComposerFocus(let focused):
            return .guiAction(GUI_ACTION_EMPTY_STATE_COMPOSER_FOCUS, u32s: [focused ? 1 : 0])
        case .emptyStateComposerChange(let text):
            return .guiAction(GUI_ACTION_EMPTY_STATE_COMPOSER_CHANGE, bytes: [Data(text.utf8)])
        case .emptyStateComposerSubmit:
            return .guiAction(GUI_ACTION_EMPTY_STATE_COMPOSER_SUBMIT)
        case .emptyStateComposerInsertNewline:
            return .guiAction(GUI_ACTION_EMPTY_STATE_COMPOSER_INSERT_NEWLINE)
        case .emptyStatePickModel:
            return .guiAction(GUI_ACTION_EMPTY_STATE_PICK_MODEL)
        case .emptyStateReview:
            return .guiAction(GUI_ACTION_EMPTY_STATE_REVIEW)
        case .newProjectModalChange(let pathText):
            return .guiAction(GUI_ACTION_NEW_PROJECT_MODAL_CHANGE, bytes: [Data(pathText.utf8)])
        case .newProjectModalSubmit:
            return .guiAction(GUI_ACTION_NEW_PROJECT_MODAL_SUBMIT)
        case .newProjectModalCancel:
            return .guiAction(GUI_ACTION_NEW_PROJECT_MODAL_CANCEL)
        case .onboardingSelectStep(let stepID):
            return .guiAction(GUI_ACTION_ONBOARDING_SELECT_STEP, bytes: [Data(stepID.utf8)])
        case .onboardingNext:
            return .guiAction(GUI_ACTION_ONBOARDING_NEXT)
        case .onboardingBack:
            return .guiAction(GUI_ACTION_ONBOARDING_BACK)
        case .onboardingFinish:
            return .guiAction(GUI_ACTION_ONBOARDING_FINISH)
        case .onboardingSkip:
            return .guiAction(GUI_ACTION_ONBOARDING_SKIP)
        case .onboardingCancel:
            return .guiAction(GUI_ACTION_ONBOARDING_CANCEL)
        case .onboardingSetEditingModel(let editingModel):
            return .guiAction(GUI_ACTION_ONBOARDING_SET_EDITING_MODEL, u8s: [editingModel])
        case .onboardingSetTheme(let themeID):
            return .guiAction(GUI_ACTION_ONBOARDING_SET_THEME, bytes: [Data(themeID.utf8)])
        case .onboardingSetFontFamily(let fontFamily):
            return .guiAction(GUI_ACTION_ONBOARDING_SET_FONT_FAMILY, bytes: [Data(fontFamily.utf8)])
        case .onboardingCustomFontFocus(let focused):
            return .guiAction(GUI_ACTION_ONBOARDING_CUSTOM_FONT_FOCUS, u8s: [focused ? 1 : 0])
        case .onboardingCustomFontChange(let text):
            return .guiAction(GUI_ACTION_ONBOARDING_CUSTOM_FONT_CHANGE, bytes: [Data(text.utf8)])
        case .onboardingSetFontSize(let fontSize):
            return .guiAction(GUI_ACTION_ONBOARDING_SET_FONT_SIZE, u8s: [fontSize])
        case .onboardingSetFontLigatures(let enabled):
            return .guiAction(GUI_ACTION_ONBOARDING_SET_FONT_LIGATURES, u8s: [enabled ? 1 : 0])
        case .onboardingCopyConfigPreview:
            return .guiAction(GUI_ACTION_ONBOARDING_COPY_CONFIG_PREVIEW)
        case .onboardingSetAvailableFonts(let families):
            return .guiAction(GUI_ACTION_ONBOARDING_SET_AVAILABLE_FONTS, bytes: [Data(families.utf8)])
        case .tasksDrawerAction(let rowID, let action, let offer, let targetVisible):
            return .guiAction(GUI_ACTION_TASKS_DRAWER_ACTION, kind: 0, flags: [targetVisible], u64s: [offer], bytes: [Data(rowID.utf8), Data(action.utf8)])
        case .tasksDrawerKey(let codepoint, let modifiers, let offer, let targetVisible):
            return .guiAction(GUI_ACTION_TASKS_DRAWER_ACTION, kind: 1, u8s: [modifiers], flags: [targetVisible], u32s: [codepoint], u64s: [offer])
        case .taskReviewAction(let windowID, let generation, let offer, let intent):
            switch intent {
            case .field(let line, let index):
                return .guiAction(GUI_ACTION_TASK_REVIEW_ACTION, kind: 0, u16s: [windowID, index], u32s: [line], u64s: [generation, offer])
            case .keep:
                return .guiAction(GUI_ACTION_TASK_REVIEW_ACTION, kind: 1, u16s: [windowID], u64s: [generation, offer])
            case .reject:
                return .guiAction(GUI_ACTION_TASK_REVIEW_ACTION, kind: 2, u16s: [windowID], u64s: [generation, offer])
            case .keepAll:
                return .guiAction(GUI_ACTION_TASK_REVIEW_ACTION, kind: 3, u16s: [windowID], u64s: [generation, offer])
            case .fit(let columns, let rows):
                return .guiAction(GUI_ACTION_TASK_REVIEW_ACTION, kind: 4, u16s: [windowID, columns, rows], u64s: [generation])
            }
        case .surfaceAction(let surface, let offer, let actionID, let rowID):
            return .guiAction(GUI_ACTION_SURFACE_ACTION, u8s: [surface.rawValue], u64s: [offer, rowID], bytes: [Data(actionID.utf8)])
        case .surfaceActionPayload(let surface, let offer, let actionID, let rowID, let auxID, let payload):
            return .guiAction(
                GUI_ACTION_SURFACE_ACTION_PAYLOAD,
                u8s: [surface.rawValue],
                u64s: [offer, rowID, auxID],
                bytes: [Data(actionID.utf8), Data(payload.utf8)]
            )
        case .installOutputDrawerAction(let offer, let kind, let line):
            return .guiAction(GUI_ACTION_INSTALL_OUTPUT_DRAWER_ACTION, kind: kind, u32s: [line], u64s: [offer])
        case .outputDrawerAction(let offer, let stream, let intent):
            return intent.wireMessage(offer: offer, streamInstance: stream)
        case .agentNotificationOpen(let alert):
            let identity = withUnsafeBytes(of: alert.uuid) { Data($0) }
            return .guiAction(GUI_ACTION_AGENT_NOTIFICATION_OPEN, bytes: [identity])
        case .pickerQueryChanged(let generation, let editSequence, let text):
            return .guiAction(GUI_ACTION_PICKER_QUERY_CHANGED, u32s: [generation, editSequence], bytes: [Data(text.utf8)])
        case .pickerItemActivate(let generation, let activationID):
            return .guiAction(GUI_ACTION_PICKER_ITEM_ACTIVATE, u32s: [generation, activationID])
        case .actMenuAction(let offerID, let actionID, let targetVisible):
            return .guiAction(GUI_ACTION_ACT_MENU_ACTION, kind: 0, flags: [targetVisible != nil, targetVisible ?? false], u16s: [actionID], u64s: [offerID])
        case .actMenuKey(let offerID, let codepoint, let modifiers, let targetVisible):
            return .guiAction(GUI_ACTION_ACT_MENU_ACTION, kind: 1, u8s: [modifiers], flags: [true, targetVisible], u32s: [codepoint], u64s: [offerID])
        case .actMenuFilterText(let offerID, let text):
            return .guiAction(GUI_ACTION_ACT_MENU_ACTION, kind: 2, u64s: [offerID], bytes: [Data(text.utf8)])
        case .actMenuTarget(.picker(let generation, let activationID)):
            return .guiAction(GUI_ACTION_ACT_MENU_TARGET, kind: 0, u32s: [generation, activationID])
        case .actMenuTarget(.fold(let windowID, let generation, let sourceLine)):
            return .guiAction(GUI_ACTION_ACT_MENU_TARGET, kind: 1, u16s: [windowID], u32s: [sourceLine], u64s: [generation])
        case .actMenuTarget(.fileTree(let generation, let itemID)):
            return .guiAction(GUI_ACTION_ACT_MENU_TARGET, kind: 2, u64s: [generation], bytes: [Data(itemID.utf8)])
        case .actMenuTarget(.approval(let sessionID, let requestID, let toolCallID)):
            return .guiAction(GUI_ACTION_ACT_MENU_TARGET, kind: 3, bytes: [Data(sessionID.utf8), Data(requestID.utf8), Data(toolCallID.utf8)])
        case .actMenuTarget(.tasksDrawer(let rowID, let offer)):
            return .guiAction(GUI_ACTION_ACT_MENU_TARGET, kind: 4, u64s: [offer], bytes: [Data(rowID.utf8)])
        case .reviewRibbonAct(let windowID, let gutterRevision, let kind, let unit, let sourceLine, let byteColumn, let screenRow, let screenColumn):
            return .guiAction(
                GUI_ACTION_REVIEW_RIBBON_ACT,
                kind: kind.rawValue,
                u16s: [windowID, screenRow, screenColumn],
                u32s: [sourceLine, byteColumn],
                u64s: [gutterRevision, unit]
            )
        case .pickerFit(let generation, let rows):
            return .guiAction(GUI_ACTION_PICKER_FIT, u16s: [rows], u32s: [generation])
        case .fileTreeEditConfirm(let token, let text):
            return .guiAction(GUI_ACTION_FILE_TREE_EDIT_CONFIRM, u32s: [token], bytes: [Data(text.utf8)])
        case .fileTreeEditCancel:
            return .guiAction(GUI_ACTION_FILE_TREE_EDIT_CANCEL)
        case .fileTreeDrop(let sourcePaths, let targetIndex, let targetID, let targetPathHash, let targetPath, let targetIsDirectory, let modifiers, let generation):
            return .guiAction(
                GUI_ACTION_FILE_TREE_DROP,
                u8s: [modifiers],
                flags: [targetIsDirectory],
                u16s: [targetIndex],
                u32s: [targetPathHash, generation],
                bytes: [Data(targetID.utf8), Data(targetPath.utf8)],
                list: sourcePaths.map { Data($0.utf8) }
            )
        case .fileTreeCollapseAll:
            return .guiAction(GUI_ACTION_FILE_TREE_COLLAPSE_ALL)
        case .fileTreeRefresh:
            return .guiAction(GUI_ACTION_FILE_TREE_REFRESH)
        case .semanticItemActivate(let surface, let intent, let generation, let itemID):
            return .guiAction(GUI_ACTION_SEMANTIC_ITEM_ACTIVATE, u8s: [surface.rawValue, intent], u32s: [generation], bytes: [itemID])
        case .togglePanel(let panel):
            return .guiAction(GUI_ACTION_TOGGLE_PANEL, u8s: [panel])
        case .extensionAction(let extensionID, let action, let payload):
            return .guiAction(GUI_ACTION_EXTENSION_ACTION, bytes: [Data(extensionID.utf8), Data(action.utf8), payload])
        case .systemWillSleep:
            return .guiAction(GUI_ACTION_SYSTEM_WILL_SLEEP)
        case .systemDidWake:
            return .guiAction(GUI_ACTION_SYSTEM_DID_WAKE)
        case .systemWillUnmount(let volumePath):
            return .guiAction(GUI_ACTION_SYSTEM_WILL_UNMOUNT, bytes: [Data(volumePath.utf8)])
        case .powerThermalState(let lowPowerMode, let thermalState):
            return .guiAction(GUI_ACTION_POWER_THERMAL_STATE, u8s: [thermalState], flags: [lowPowerMode])
        case .commandCopy:
            return .guiAction(GUI_ACTION_CMD_COPY)
        case .commandCut:
            return .guiAction(GUI_ACTION_CMD_CUT)
        case .agentToolApproval(let sessionId, let requestId, let toolCallId, let decision):
            return .guiAction(
                GUI_ACTION_AGENT_TOOL_APPROVAL,
                kind: decision.wireValue,
                bytes: [Data(sessionId.utf8), Data(requestId.utf8), Data(toolCallId.utf8)]
            )
        case .agentToolToggle(let messageID):
            return .guiAction(GUI_ACTION_AGENT_TOOL_TOGGLE, u32s: [messageID])
        case .agentReadRetainedOutput(let messageID, let offer):
            return .guiAction(GUI_ACTION_AGENT_READ_RETAINED_OUTPUT, u32s: [messageID], u64s: [offer.high, offer.low])
        case .agentOpenTranscriptSource(let messageID, let offer):
            return .guiAction(GUI_ACTION_AGENT_OPEN_TRANSCRIPT_SOURCE, u32s: [messageID], u64s: [offer.high, offer.low])
        case .agentFolderRecovery(let messageID, let offer):
            return .guiAction(GUI_ACTION_AGENT_FOLDER_RECOVERY, u32s: [messageID], u64s: [offer.high, offer.low])
        case .agentComposerSubmit(let generation, let offer):
            return .guiAction(GUI_ACTION_AGENT_COMPOSER_SUBMIT, u64s: [generation, offer])
        case .agentComposerQueue(let generation, let offer, let followUp, let target):
            return .guiAction(
                GUI_ACTION_AGENT_COMPOSER_QUEUE,
                kind: followUp ? 1 : 0,
                u64s: [generation, offer, target.sequence],
                bytes: [Data(target.turn.sessionID.utf8), Data(target.turn.requestID.utf8)]
            )
        case .agentQueueAction(let action, let origin, let row, let removed):
            return .guiAction(
                GUI_ACTION_AGENT_QUEUE_ACTION,
                kind: action.rawValue,
                u32s: [origin.workspaceID],
                u64s: [row?.id ?? 0, row?.revision ?? 0, removed?.id ?? 0, removed?.revision ?? 0],
                bytes: [Data(origin.recordID.utf8)]
            )
        case .subagentPeek(let action, let windowID, let displayed, let target, let row, let column):
            return .guiAction(
                GUI_ACTION_SUBAGENT_PEEK_ACTION,
                kind: action.rawValue,
                u16s: [windowID],
                u32s: [row, column],
                bytes: [Data(displayed.utf8), Data(target.utf8)]
            )
        case .agentQuestionAction(let offer, let step, let action, let index):
            return .guiAction(GUI_ACTION_AGENT_QUESTION_ACTION, u8s: [step, action.rawValue, index], u64s: [offer])
        case .agentStopTurn(let target):
            return .guiAction(GUI_ACTION_AGENT_STOP_TURN, bytes: [Data(target.sessionID.utf8), Data(target.requestID.utf8)])
        case .agentReviewOpen(let target):
            return .guiAction(GUI_ACTION_EXECUTE_COMMAND, bytes: [Data("task_review_open:\(target.windowID):\(target.generation)".utf8)])
        case .agentContinueTurn(let target):
            return .guiAction(GUI_ACTION_AGENT_CONTINUE_TURN, bytes: [Data(target.sessionID.utf8), Data(target.requestID.utf8)])
        case .agentStartRemedy(let kind):
            return .guiAction(GUI_ACTION_AGENT_START_REMEDY, kind: kind.rawValue)
        case .executeCommand(let name):
            return .guiAction(GUI_ACTION_EXECUTE_COMMAND, bytes: [Data(name.utf8)])
        case .openFile(let path):
            return .guiAction(GUI_ACTION_OPEN_FILE, bytes: [Data(path.utf8)])
        case .dropFiles(let dropID, .text(let position), let paths):
            var message = position.positionMessage(opcode: OP_GUI_ACTION)
            message.action = GUI_ACTION_DROP_FILES
            message.kind = 0
            message.u32s.append(dropID)
            message.list = paths.map { Data($0.utf8) }
            return message
        case .dropFiles(let dropID, .agentTranscript, let paths):
            return .guiAction(GUI_ACTION_DROP_FILES, kind: 1, u32s: [0, 0, dropID], list: paths.map { Data($0.utf8) })
        case .inlineObjectAction(let objectID, .move(let position)):
            var message = position.positionMessage(opcode: OP_GUI_ACTION)
            message.action = GUI_ACTION_INLINE_OBJECT_ACTION
            message.kind = 3
            message.u32s.append(objectID)
            return message
        case .inlineObjectAction(let objectID, let intent):
            let kind: UInt8 = switch intent {
            case .open: 0
            case .remove: 1
            case .actMenu: 2
            case .move: 3
            }
            return .guiAction(GUI_ACTION_INLINE_OBJECT_ACTION, kind: kind, u32s: [0, 0, objectID])
        case .gitStageFile(let target):
            return target.wireMessage(GUI_ACTION_GIT_STAGE_FILE)
        case .gitUnstageFile(let target):
            return target.wireMessage(GUI_ACTION_GIT_UNSTAGE_FILE)
        case .gitDiscardFile(let target):
            return target.wireMessage(GUI_ACTION_GIT_DISCARD_FILE)
        case .gitOpenFile(let target):
            return target.wireMessage(GUI_ACTION_GIT_OPEN_FILE)
        case .gitOpenDiff(let target):
            return target.wireMessage(GUI_ACTION_GIT_OPEN_DIFF)
        case .gitStageAll(let panelID):
            return .guiAction(GUI_ACTION_GIT_STAGE_ALL, u64s: [panelID])
        case .gitUnstageAll(let panelID):
            return .guiAction(GUI_ACTION_GIT_UNSTAGE_ALL, u64s: [panelID])
        case .gitCommit(let panelID, let message):
            return .guiAction(GUI_ACTION_GIT_COMMIT, flags: [false], u64s: [panelID], bytes: [Data(message.utf8)])
        case .gitCommitAmend(let panelID, let message):
            // macOS amends through git_commit's amend flag, the form the git panel has always sent.
            return .guiAction(GUI_ACTION_GIT_COMMIT, flags: [true], u64s: [panelID], bytes: [Data(message.utf8)])
        case .gitPush(let panelID):
            return .guiAction(GUI_ACTION_GIT_PUSH, u64s: [panelID])
        case .gitPull(let panelID):
            return .guiAction(GUI_ACTION_GIT_PULL, u64s: [panelID])
        case .gitFetch(let panelID):
            return .guiAction(GUI_ACTION_GIT_FETCH, u64s: [panelID])
        case .gitPullAndRetry(let toastID):
            return .guiAction(GUI_ACTION_GIT_PULL_AND_RETRY, u64s: [toastID])
        case .spaceLeaderGesture(let gesture):
            switch gesture {
            case .begin: return .guiAction(GUI_ACTION_SPACE_LEADER_GESTURE, kind: 0)
            case .tap: return .guiAction(GUI_ACTION_SPACE_LEADER_GESTURE, kind: 1)
            case .repeatInitial: return .guiAction(GUI_ACTION_SPACE_LEADER_GESTURE, kind: 2)
            case .repeatNext: return .guiAction(GUI_ACTION_SPACE_LEADER_GESTURE, kind: 3)
            case .chord(let codepoint, let modifiers):
                return .guiAction(GUI_ACTION_SPACE_LEADER_GESTURE, kind: 4, u8s: [modifiers], u32s: [codepoint])
            case .cancel: return .guiAction(GUI_ACTION_SPACE_LEADER_GESTURE, kind: 5)
            }
        case .whichKeyPress(let path, let codepoint, let modifiers):
            return .guiAction(GUI_ACTION_WHICH_KEY_PRESS, u8s: [modifiers], u32s: [codepoint], bytes: [Data(path.utf8)])
        case .whichKeyBack(let path):
            return .guiAction(GUI_ACTION_WHICH_KEY_BACK, bytes: [Data(path.utf8)])
        case .findPasteboardSearch(let text, let direction):
            return .guiAction(GUI_ACTION_FIND_PASTEBOARD_SEARCH, u8s: [direction], bytes: [Data(text.utf8)])
        case .chatScrolledAwayFromBottom:
            return .guiAction(GUI_ACTION_CHAT_SCROLLED_AWAY_FROM_BOTTOM)
        case .chatReturnedToBottom:
            return .guiAction(GUI_ACTION_CHAT_RETURNED_TO_BOTTOM)
        case .chatVisibleAnchor(let epoch, let entryID, let blockIndex):
            return .guiAction(GUI_ACTION_CHAT_VISIBLE_ANCHOR, i32s: [blockIndex], u32s: [epoch, entryID])
        case .scrollToLine(let windowID, let generation, let line):
            return .guiAction(GUI_ACTION_SCROLL_TO_LINE, u16s: [windowID], u32s: [line], u64s: [generation])
        case .scrollToVisualRank(let windowID, let presentationID, let rank):
            return .guiAction(GUI_ACTION_SCROLL_TO_VISUAL_RANK, u16s: [windowID], u32s: [rank], u64s: [presentationID])
        case .foldToggleAtLine(let windowID, let generation, let bufferLine):
            return .guiAction(GUI_ACTION_FOLD_TOGGLE_AT_LINE, u16s: [windowID], u32s: [bufferLine], u64s: [generation])
        case .focusWindow(let windowID, let generation):
            return .guiAction(GUI_ACTION_FOCUS_WINDOW, u16s: [windowID], u64s: [generation])
        case .paneRowFit(let windowID, let generation, let rows):
            return .guiAction(GUI_ACTION_PANE_ROW_FIT, u16s: [windowID, rows], u64s: [generation])
        case .configQuery:
            return .guiAction(GUI_ACTION_CONFIG_QUERY)
        case .configUpdate(let key, let value):
            let keyBytes = Data(key.utf8)
            switch value {
            case .bool(let enabled):
                return .guiAction(GUI_ACTION_CONFIG_UPDATE, kind: 1, flags: [enabled], bytes: [keyBytes])
            case .int(let number):
                return .guiAction(GUI_ACTION_CONFIG_UPDATE, kind: 2, i32s: [Int32(clamping: number)], bytes: [keyBytes])
            case .string(let text):
                return .guiAction(GUI_ACTION_CONFIG_UPDATE, kind: 3, bytes: [keyBytes, Data(text.utf8)])
            case .atom(let text):
                return .guiAction(GUI_ACTION_CONFIG_UPDATE, kind: 4, bytes: [keyBytes, Data(text.utf8)])
            case .float(let number):
                return .guiAction(GUI_ACTION_CONFIG_UPDATE, kind: 5, u64s: [number.bitPattern], bytes: [keyBytes])
            }
        case .notificationDismiss(let id):
            return .guiAction(GUI_ACTION_NOTIFICATION_DISMISS, bytes: [Data(id.utf8)])
        case .notificationAction(let id, let actionID):
            return .guiAction(GUI_ACTION_NOTIFICATION_ACTION, bytes: [Data(id.utf8), Data(actionID.utf8)])
        case .observatoryInspect(let pid):
            return .guiAction(GUI_ACTION_OBSERVATORY_INSPECT, bytes: [Data(pid.utf8)])
        case .fontSizeAdjust(let direction):
            return .guiAction(GUI_ACTION_FONT_SIZE_ADJUST, kind: direction)
        case .searchFocus(let replaceMode):
            return .guiAction(GUI_ACTION_SEARCH_FOCUS, flags: [replaceMode])
        case .searchQuery(let sessionID, let editSequence, let query, let flags):
            return .guiAction(GUI_ACTION_SEARCH_QUERY, u8s: [flags], u32s: [sessionID, editSequence], bytes: [Data(query.utf8)])
        case .searchNext:
            return .guiAction(GUI_ACTION_SEARCH_NEXT)
        case .searchPrevious:
            return .guiAction(GUI_ACTION_SEARCH_PREV)
        case .searchReplace(let replacement):
            return .guiAction(GUI_ACTION_SEARCH_REPLACE, bytes: [Data(replacement.utf8)])
        case .searchReplaceAll(let replacement):
            return .guiAction(GUI_ACTION_SEARCH_REPLACE_ALL, bytes: [Data(replacement.utf8)])
        case .searchDismiss:
            return .guiAction(GUI_ACTION_SEARCH_DISMISS)
        }
    }
}

private extension EditorTextTarget {
    /// A text position in the slots every message that names one shares: `u16s[0]` window, `u64s[0]` presentation, `u32s[0]` row index, `u64s[1]` row id, `u32s[1]` UTF-16 offset.
    nonisolated func positionMessage(opcode: UInt8) -> MingaOutboundMessage {
        MingaOutboundMessage(opcode: opcode, u16s: [windowID], u32s: [rowIndex, utf16Offset], u64s: [presentationID, rowID])
    }
}

private extension GitStatusEntryTarget {
    nonisolated func wireMessage(_ action: UInt8) -> MingaOutboundMessage {
        .guiAction(action, u8s: [section], u64s: [panelID], bytes: [Data(path.utf8)])
    }
}

private extension AgentApprovalDecision {
    /// The decision byte `docs/protocol_schema.toml` names for this decision.
    nonisolated var wireValue: UInt8 {
        let wire: GeneratedProtocol.AgentApprovalDecision = switch self {
        case .approve: .approve
        case .approveSession: .approveSession
        case .approveTurn: .approveTurn
        case .reject: .reject
        case .approveRuleSession: .approveRuleSession
        case .approveRuleProject: .approveRuleProject
        }
        return wire.rawValue
    }
}

private extension Wire.OutputDrawerIntent {
    nonisolated func wireMessage(offer: UInt64, streamInstance: UInt32) -> MingaOutboundMessage {
        let action = GUI_ACTION_OUTPUT_DRAWER_ACTION
        let u64s = [offer]
        switch self {
        case .close: return .guiAction(action, kind: 0, u32s: [streamInstance], u64s: u64s)
        case .visit(let id): return .guiAction(action, kind: 1, u32s: [streamInstance, id], u64s: u64s)
        case .toggleLevel(let index): return .guiAction(action, kind: 2, u8s: [index], u32s: [streamInstance], u64s: u64s)
        case .toggleSubsystem(let index): return .guiAction(action, kind: 3, u8s: [index], u32s: [streamInstance], u64s: u64s)
        case .query(let query): return .guiAction(action, kind: 4, u32s: [streamInstance], u64s: u64s, bytes: [Data(query.utf8)])
        case .resetFilters: return .guiAction(action, kind: 5, u32s: [streamInstance], u64s: u64s)
        case .scrolledAway(let id, let sequence): return .guiAction(action, kind: 6, u32s: [streamInstance, id, sequence], u64s: u64s)
        case .latest: return .guiAction(action, kind: 7, u32s: [streamInstance], u64s: u64s)
        case .resize(let percent): return .guiAction(action, kind: 8, u8s: [percent], u32s: [streamInstance], u64s: u64s)
        case .select(let id): return .guiAction(action, kind: 9, u32s: [streamInstance, id], u64s: u64s)
        case .openQuery: return .guiAction(action, kind: 10, u32s: [streamInstance], u64s: u64s)
        case .openLevels: return .guiAction(action, kind: 11, u32s: [streamInstance], u64s: u64s)
        case .openSubsystems: return .guiAction(action, kind: 12, u32s: [streamInstance], u64s: u64s)
        case .viewport(let id, let generation): return .guiAction(action, kind: 13, u32s: [streamInstance, id, generation], u64s: u64s)
        }
    }
}
