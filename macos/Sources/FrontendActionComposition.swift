import Foundation
import MingaProtocol

/// Translates consumer-owned view actions into the canonical outbound protocol action.
nonisolated public enum FrontendActionComposition {
    @MainActor
    public static func settingsHandler(encoder: OutboundActionEncoding?) -> ViewActionHandler<SettingsView.Action>? {
        translatedHandler(encoder: encoder, translate: outbound)
    }

    @MainActor
    public static func settingsStateHandler(encoder: OutboundActionEncoding?) -> ViewActionHandler<SettingsState.Action>? {
        translatedHandler(encoder: encoder, translate: outbound)
    }

    @MainActor
    private static func translatedHandler<Action: Sendable>(encoder: OutboundActionEncoding?, translate: @escaping @Sendable (Action) -> OutboundAction) -> ViewActionHandler<Action>? {
        guard let encoder else { return nil }
        return { action in encoder.send(translate(action)) }
    }

    public static func outbound(_ action: AgentChatView.Action) -> OutboundAction {
        switch action {
        case .toolApproval(let approval): outbound(approval)
        case .executeCommand(let name): .executeCommand(name: name)
        case .agentToolToggle(let messageID): .agentToolToggle(messageID: messageID)
        case .agentReadRetainedOutput(let messageID, let offer): .agentReadRetainedOutput(messageID: messageID, offer: offer)
        case .agentOpenTranscriptSource(let messageID, let offer): .agentOpenTranscriptSource(messageID: messageID, offer: offer)
        case .agentFolderRecovery(let messageID, let offer): .agentFolderRecovery(messageID: messageID, offer: offer)
        case .composerSubmit(let generation, let offer): .agentComposerSubmit(generation: generation, offer: offer)
        case .composerQueue(let generation, let offer, let followUp, let target):
            .agentComposerQueue(generation: generation, offer: offer, followUp: followUp, target: target)
        case .queue(let request):
            .agentQueueAction(request.action, origin: request.origin, row: request.row, removed: request.removed)
        case .subagentPeek(let action, let windowID, let displayed, let target, let row, let column):
            .subagentPeek(action, windowID: windowID, displayed: displayed, target: target, row: row, column: column)
        case .question(let request):
            .agentQuestionAction(offer: request.offer, step: request.step, action: request.action, index: request.index)
        case .stopTurn(let target): .agentStopTurn(target)
        case .reviewChanges(let target): .agentReviewOpen(target)
        case .continueTurn(let target): .agentContinueTurn(target)
        case .startRemedy(let kind): .agentStartRemedy(kind)
        case .activateRemote(let offer):
            .surfaceAction(surface: .singleton(.remoteConversation), offer: offer, actionID: "activate_remote", rowID: 0)
        case .sendErrorRecovery(let offer, let messageID, let kind):
            .surfaceAction(surface: .singleton(.agentErrorRecovery), offer: offer, actionID: kind.actionID, rowID: UInt64(messageID))
        case .chatScrolledAwayFromBottom: .chatScrolledAwayFromBottom
        case .chatReturnedToBottom: .chatReturnedToBottom
        case .chatVisibleAnchor(let epoch, let entryID, let blockIndex):
            .chatVisibleAnchor(epoch: epoch, entryID: entryID, blockIndex: blockIndex)
        case .acceptPromptCompletion(let id):
            .semanticItemActivate(surface: .agentPromptCompletion, intent: 1, generation: 0, itemID: Data(id.utf8))
        case .openMessageImage(let surface, let messageID, let sha256):
            .surfaceActionPayload(
                surface: .singleton(.messageImages),
                offer: Wire.SurfaceID.singletonOffer,
                actionID: "open_image",
                rowID: messageID,
                auxID: UInt64(surface),
                payload: sha256
            )
        case .editTimelineAction(let offer, let actionID, let rowID):
            .surfaceAction(surface: .structuredList(.editTimeline), offer: offer, actionID: actionID, rowID: rowID)
        case .removeDraftSnapshot(let offer, let rowID):
            .surfaceAction(surface: .singleton(.agentDraftAttachments), offer: offer, actionID: "remove_snapshot", rowID: rowID)
        }
    }
    public static func outbound(_ action: AgentApprovalCard.Action) -> OutboundAction {
        switch action {
        case .decide(let sessionId, let requestId, let toolCallId, let decision):
            .agentToolApproval(sessionId: sessionId, requestId: requestId, toolCallId: toolCallId, decision: decision)
        case .openActMenu(let sessionId, let requestId, let toolCallId):
            .actMenuTarget(.approval(sessionID: sessionId, requestID: requestId, toolCallID: toolCallId))
        }
    }


    public static func outbound(_ action: WhichKeyOverlay.Action) -> OutboundAction {
        switch action {
        case .press(let path, let codepoint, let modifiers): .whichKeyPress(path: path, codepoint: codepoint, modifiers: modifiers)
        case .back(let path): .whichKeyBack(path: path)
        }
    }

    public static func outbound(_ action: AgentHelpView.Action) -> OutboundAction {
        switch action {
        case .dismiss: .executeCommand(name: "agent_dismiss_help")
        }
    }

    public static func outbound(_ action: SearchToolbar.Action) -> OutboundAction {
        switch action {
        case .focus(let replaceMode): .searchFocus(replaceMode: replaceMode)
        case .query(let sessionID, let editSequence, let query, let flags): .searchQuery(sessionID: sessionID, editSequence: editSequence, query: query, flags: flags)
        case .next: .searchNext
        case .previous: .searchPrevious
        case .replace(let replacement): .searchReplace(replacement: replacement)
        case .replaceAll(let replacement): .searchReplaceAll(replacement: replacement)
        case .dismiss: .searchDismiss
        }
    }

    public static func outbound(_ action: TasksDrawerView.Action) -> OutboundAction {
        switch action {
        case .rowAction(let rowID, let action, let offer, let targetVisible):
            .tasksDrawerAction(rowID: rowID, action: action, offer: offer, targetVisible: targetVisible)
        case .openActMenu(let rowID, let offer): .actMenuTarget(.tasksDrawer(rowID: rowID, offer: offer))
        }
    }

    public static func outbound(_ action: StructuredListView.Action) -> OutboundAction {
        switch action {
        case .trigger(let surface, let offer, let actionID, let rowID):
            .surfaceAction(surface: .structuredList(surface), offer: offer, actionID: actionID, rowID: rowID)
        case .triggerPayload(let surface, let offer, let actionID, let rowID, let auxID, let payload):
            .surfaceActionPayload(
                surface: .structuredList(surface), offer: offer, actionID: actionID,
                rowID: rowID, auxID: auxID, payload: payload
            )
        }
    }

    public static func outbound(_ action: PopoverCardView.Action) -> OutboundAction {
        switch action {
        case .trigger(let surface, let offer, let actionID, let rowID):
            .surfaceAction(surface: .popoverCard(surface), offer: offer, actionID: actionID, rowID: rowID)
        case .triggerPayload(let surface, let offer, let actionID, let payload):
            .surfaceActionPayload(
                surface: .popoverCard(surface), offer: offer, actionID: actionID,
                rowID: payload.rowID, auxID: payload.auxID, payload: String(decoding: payload.bytes, as: UTF8.self)
            )
        }
    }

    public static func outbound(_ action: EmptyStateView.Action) -> OutboundAction {
        let surface: Wire.SurfaceID = .singleton(.emptyState)
        let offer = Wire.SurfaceID.singletonOffer
        return switch action {
        case .activatePosition(let id): .emptyStateActivate(id: id)
        case .activateItem(let id):
            .surfaceActionPayload(surface: surface, offer: offer, actionID: "activate_item", rowID: 0, auxID: 0, payload: id)
        case .openActMenu(let id):
            .surfaceActionPayload(surface: surface, offer: offer, actionID: "act_menu", rowID: 0, auxID: 0, payload: id)
        case .focusComposer(let focused):
            .surfaceAction(surface: surface, offer: offer, actionID: "composer_focus", rowID: focused ? 1 : 0)
        case .changeComposer(let text):
            .surfaceActionPayload(surface: surface, offer: offer, actionID: "composer_change", rowID: 0, auxID: 0, payload: text)
        case .submitComposer:
            .surfaceAction(surface: surface, offer: offer, actionID: "composer_submit", rowID: 0)
        case .removeComposerImage(let id):
            .surfaceAction(surface: surface, offer: offer, actionID: "composer_remove_image", rowID: id)
        case .insertComposerNewline:
            .surfaceAction(surface: surface, offer: offer, actionID: "composer_insert_newline", rowID: 0)
        case .pickModel:
            .surfaceAction(surface: surface, offer: offer, actionID: "pick_model", rowID: 0)
        case .review:
            .surfaceAction(surface: surface, offer: offer, actionID: "review", rowID: 0)
        }
    }

    public static func outbound(_ action: NewProjectModalView.Action) -> OutboundAction {
        let surface: Wire.SurfaceID = .singleton(.newProjectModal)
        let offer = Wire.SurfaceID.singletonOffer
        return switch action {
        case .changePath(let pathText):
            .surfaceActionPayload(surface: surface, offer: offer, actionID: "change", rowID: 0, auxID: 0, payload: pathText)
        case .submit:
            .surfaceAction(surface: surface, offer: offer, actionID: "submit", rowID: 0)
        case .cancel:
            .surfaceAction(surface: surface, offer: offer, actionID: "cancel", rowID: 0)
        }
    }

    public static func outbound(_ action: OnboardingView.Action) -> OutboundAction {
        let surface: Wire.SurfaceID = .singleton(.onboarding)
        let offer = Wire.SurfaceID.singletonOffer
        return switch action {
        case .selectStep(let stepID):
            .surfaceActionPayload(surface: surface, offer: offer, actionID: "select_step", rowID: 0, auxID: 0, payload: stepID)
        case .next:
            .surfaceAction(surface: surface, offer: offer, actionID: "next", rowID: 0)
        case .back:
            .surfaceAction(surface: surface, offer: offer, actionID: "back", rowID: 0)
        case .finish:
            .surfaceAction(surface: surface, offer: offer, actionID: "finish", rowID: 0)
        case .skip:
            .surfaceAction(surface: surface, offer: offer, actionID: "skip", rowID: 0)
        case .cancel:
            .surfaceAction(surface: surface, offer: offer, actionID: "cancel", rowID: 0)
        case .setEditingModel(let model):
            .surfaceAction(surface: surface, offer: offer, actionID: "set_editing_model", rowID: UInt64(model))
        case .setTheme(let themeID):
            .surfaceActionPayload(surface: surface, offer: offer, actionID: "set_theme", rowID: 0, auxID: 0, payload: themeID)
        case .setFontFamily(let family):
            .surfaceActionPayload(surface: surface, offer: offer, actionID: "set_font_family", rowID: 0, auxID: 0, payload: family)
        case .customFontFocus(let focused):
            .surfaceAction(surface: surface, offer: offer, actionID: "custom_font_focus", rowID: focused ? 1 : 0)
        case .customFontChange(let text):
            .surfaceActionPayload(surface: surface, offer: offer, actionID: "custom_font_change", rowID: 0, auxID: 0, payload: text)
        case .setFontSize(let size):
            .surfaceAction(surface: surface, offer: offer, actionID: "set_font_size", rowID: UInt64(size))
        case .adjustFontSize(let direction):
            .surfaceAction(surface: surface, offer: offer, actionID: "adjust_font_size", rowID: UInt64(direction))
        case .setFontLigatures(let enabled):
            .surfaceAction(surface: surface, offer: offer, actionID: "set_font_ligatures", rowID: enabled ? 1 : 0)
        case .copyConfigPreview:
            .surfaceAction(surface: surface, offer: offer, actionID: "copy_config_preview", rowID: 0)
        case .setAvailableFonts(let families):
            .surfaceActionPayload(surface: surface, offer: offer, actionID: "set_available_fonts", rowID: 0, auxID: 0, payload: families)
        case .toggleAiPlugin(let pluginID, let selected):
            .surfaceActionPayload(surface: surface, offer: offer, actionID: "set_ai_plugin_selected", rowID: selected ? 1 : 0, auxID: 0, payload: pluginID)
        case .setAppleIntelligence(let selected):
            .surfaceAction(surface: surface, offer: offer, actionID: "set_apple_intelligence", rowID: selected ? 1 : 0)
        case .oauthStart:
            .onboardingOAuthStart
        case .oauthCancel:
            .onboardingOAuthCancel
        case .oauthSignOut:
            .onboardingOAuthSignOut
        case .apiKeySave(let providerID, let apiKey):
            .onboardingApiKeySave(providerID: providerID, apiKey: apiKey)
        case .apiKeyDelete(let providerID):
            .onboardingApiKeyDelete(providerID: providerID)
        case .gatewayToggle(let expanded):
            .surfaceAction(surface: surface, offer: offer, actionID: "set_gateway_expanded", rowID: expanded ? 1 : 0)
        case .gatewayUpdate(let update):
            .onboardingGatewayUpdate(update)
        case .gatewayVerify:
            .onboardingGatewayVerify
        case .gatewayDiscardDraft:
            .onboardingGatewayDiscardDraft
        case .aiInputFocus(let focused):
            .onboardingAiInputFocus(focused: focused)
        case .retryFailed:
            .surfaceAction(surface: surface, offer: offer, actionID: "retry_failed", rowID: 0)
        case .openHome:
            .surfaceAction(surface: surface, offer: offer, actionID: "open_home", rowID: 0)
        case .setMcpServer(let mode):
            .surfaceAction(surface: surface, offer: offer, actionID: "set_mcp_server", rowID: UInt64(mode))
        case .toggleMcpHarness(let harnessID):
            .surfaceActionPayload(surface: surface, offer: offer, actionID: "toggle_mcp_harness", rowID: 0, auxID: 0, payload: harnessID)
        case .remoteHostFocus(let focused):
            .surfaceAction(surface: surface, offer: offer, actionID: "remote_host_focus", rowID: focused ? 1 : 0)
        case .remoteHostChange(let text):
            .surfaceActionPayload(surface: surface, offer: offer, actionID: "remote_host_change", rowID: 0, auxID: 0, payload: text)
        case .remoteHostAdd:
            .surfaceAction(surface: surface, offer: offer, actionID: "remote_host_add", rowID: 0)
        case .remoteHostRemove(let hostID):
            .surfaceActionPayload(surface: surface, offer: offer, actionID: "remote_host_remove", rowID: 0, auxID: 0, payload: hostID)
        case .setInstallCli(let enabled):
            .surfaceAction(surface: surface, offer: offer, actionID: "set_install_cli", rowID: enabled ? 1 : 0)
        case .setAgentApproval(let mode):
            .surfaceAction(surface: surface, offer: offer, actionID: "set_agent_approval", rowID: UInt64(mode))
        case .setSandboxEnabled(let enabled):
            .surfaceAction(surface: surface, offer: offer, actionID: "set_sandbox_enabled", rowID: enabled ? 1 : 0)
        case .setExtensionSource(let source):
            .surfaceAction(surface: surface, offer: offer, actionID: "set_extension_source", rowID: UInt64(source))
        case .toggleExtension(let extensionID):
            .surfaceActionPayload(surface: surface, offer: offer, actionID: "toggle_extension", rowID: 0, auxID: 0, payload: extensionID)
        }
    }

    public static func outbound(_ action: StatusBarView.Action) -> OutboundAction {
        switch action {
        case .executeCommand(let name): .executeCommand(name: name)
        case .togglePanel(let panel): .togglePanel(panel: panel)
        case .mcpPopoverAction(let offer, let actionID):
            .surfaceAction(surface: .popoverCard(.mcpStatus), offer: offer, actionID: actionID, rowID: 0)
        case .reviewBack(let generation, let itemID):
            .semanticItemActivate(surface: .review, intent: 1, generation: generation, itemID: Data(itemID.utf8))
        case .reviewLatest(let generation, let itemID):
            .semanticItemActivate(surface: .review, intent: 2, generation: generation, itemID: Data(itemID.utf8))
        case .reviewKeepMine(let generation, let itemID):
            .semanticItemActivate(surface: .review, intent: 3, generation: generation, itemID: Data(itemID.utf8))
        case .reviewUseAgentVersion(let generation, let itemID):
            .semanticItemActivate(surface: .review, intent: 4, generation: generation, itemID: Data(itemID.utf8))
        }
    }

    public static func outbound(_ action: MinibufferView.Action) -> OutboundAction {
        switch action {
        case .select(let generation, let itemID): .semanticItemActivate(surface: .commandCompletion, intent: 1, generation: generation, itemID: Data(itemID.utf8))
        }
    }

    public static func outbound(_ action: CompletionOverlay.Action) -> OutboundAction {
        switch action {
        case .select(let generation, let itemID): .semanticItemActivate(surface: .completion, intent: 1, generation: generation, itemID: Data(itemID.utf8))
        }
    }

    public static func outbound(_ action: PickerOverlay.Action) -> OutboundAction {
        switch action {
        case .queryChanged(let generation, let editSequence, let text): .pickerQueryChanged(generation: generation, editSequence: editSequence, text: text)
        case .activateItem(let generation, let activationID): .semanticItemActivate(surface: .picker, intent: 1, generation: generation, itemID: activationID.bigEndianData)
        case .openActMenu(let generation, let activationID): .actMenuTarget(.picker(generation: generation, activationID: activationID))
        case .fitChanged(let generation, let rows): .pickerFit(generation: generation, rows: rows)
        }
    }

    public static func outbound(_ action: NotificationCenterView.Action) -> OutboundAction {
        switch action {
        case .dismiss(let id): .notificationDismiss(id: id)
        case .invoke(let id, let actionID): .notificationAction(id: id, actionID: actionID)
        case .openMessages: .executeCommand(name: "view_messages")
        }
    }

    public static func outbound(_ action: SidebarContainer.Action) -> OutboundAction {
        switch action {
        case .fileTreeHeader(let action): outbound(action)
        case .fileTree(let action): outbound(action)
        case .structuredList(let action): outbound(action)
        }
    }

    public static func outbound(_ action: FileTreeHeaderView.Action) -> OutboundAction {
        switch action {
        case .newFile(let generation, let parentID): .semanticItemActivate(surface: .fileTree, intent: 7, generation: generation, itemID: Data(parentID.utf8))
        case .newFolder(let generation, let parentID): .semanticItemActivate(surface: .fileTree, intent: 8, generation: generation, itemID: Data(parentID.utf8))
        case .refresh: .fileTreeRefresh
        case .collapseAll: .fileTreeCollapseAll
        case .close(let command): .executeCommand(name: command)
        }
    }

    public static func outbound(_ action: FileTreeView.Action) -> OutboundAction {
        switch action {
        case .editConfirm(let token, let text): .fileTreeEditConfirm(token: token, text: text)
        case .editCancel: .fileTreeEditCancel
        case .drop(let sourcePaths, let targetIndex, let targetID, let targetPathHash, let targetPath, let targetIsDirectory, let modifiers, let generation): .fileTreeDrop(sourcePaths: sourcePaths, targetIndex: targetIndex, targetID: targetID, targetPathHash: targetPathHash, targetPath: targetPath, targetIsDirectory: targetIsDirectory, modifiers: modifiers, generation: generation)
        case .refresh: .fileTreeRefresh
        case .semantic(let intent, let generation, let itemID): .semanticItemActivate(surface: .fileTree, intent: intent.rawValue, generation: generation, itemID: Data(itemID.utf8))
        case .openActMenu(let generation, let itemID): .actMenuTarget(.fileTree(generation: UInt64(generation), itemID: itemID))
        case .executeCommand(let name): .executeCommand(name: name)
        }
    }

    public static func outbound(_ action: SettingsView.Action) -> OutboundAction {
        switch action {
        case .executeCommand(let name): .executeCommand(name: name)
        case .query: .configQuery
        case .update(let key, let value): .configUpdate(key: key, value: value)
        }
    }

    public static func outbound(_ action: SettingsState.Action) -> OutboundAction {
        switch action {
        case .query: .configQuery
        case .update(let key, let value): .configUpdate(key: key, value: value)
        }
    }

    public static func outbound(_ action: FrontendExtensionViewContext.Action) -> OutboundAction {
        switch action {
        case .invoke(let extensionID, let action, let payload): .extensionAction(extensionID: extensionID, action: action, payload: payload)
        }
    }
}

private extension UInt32 {
    nonisolated var bigEndianData: Data {
        Data([
            UInt8((self >> 24) & 0xFF),
            UInt8((self >> 16) & 0xFF),
            UInt8((self >> 8) & 0xFF),
            UInt8(self & 0xFF)
        ])
    }
}
