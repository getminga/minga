/// Three-zone `Servus.` first-run and `:setup` onboarding wizard matching `design/boards/Chrome_Onboarding_Core.dc.html` (#6096).
///
/// Renders only the steps provided by `OnboardingState` (2 steps in Slice 1, expanding to 5 in later slices).
/// All layout metrics come from `OnboardingMetrics`, `Spacing`, `Radius`, and `Typography`; all colours come from
/// shipping `ThemeColors` roles with zero colour literals and zero `@Environment(\.colorScheme)` branching.

import AppKit
import CoreText
import MingaProtocol
import SwiftUI

public struct OnboardingView: View {
    public enum Action: Equatable, Sendable {
        case selectStep(String)
        case next
        case back
        case finish
        case skip
        case cancel
        case setEditingModel(UInt8)
        case setTheme(String)
        case setFontFamily(String)
        case customFontFocus(Bool)
        case customFontChange(String)
        case setFontSize(UInt8)
        case adjustFontSize(UInt8)
        case setFontLigatures(Bool)
        case copyConfigPreview
        case setAvailableFonts(String)
        case toggleAiPlugin(pluginID: String, selected: Bool)
        case setAppleIntelligence(Bool)
        case oauthStart
        case oauthCancel
        case oauthSignOut
        case apiKeySave(providerID: String, apiKey: String)
        case apiKeyDelete(providerID: String)
        case gatewayToggle(expanded: Bool)
        case gatewayUpdate(OnboardingGatewayUpdate)
        case gatewayVerify
        case gatewayDiscardDraft
        case aiInputFocus(Bool)
        case retryFailed
        case openHome
        case setMcpServer(UInt8)
        case toggleMcpHarness(harnessID: String)
        case remoteHostFocus(Bool)
        case remoteHostChange(String)
        case remoteHostAdd
        case remoteHostRemove(hostID: String)
        case setInstallCli(Bool)
        case setAgentApproval(UInt8)
        case setSandboxEnabled(Bool)
        case setExtensionSource(UInt8)
        case toggleExtension(extensionID: String)
    }

    public static let minFontSize: Int = 6
    public static let maxFontSize: Int = 72
    public static let nerdFontFamily: String = "Symbols Nerd Font Mono"

    public let state: OnboardingState
    public let statusBarState: StatusBarState?
    public let sendAction: ViewActionHandler<Action>?

    @Environment(\.themeColors) private var theme
    @Environment(\.editorFocusPolicy) private var focusPolicy
    @State private var didReportFonts = false
    @State private var showOverflowWarnings = false
    @State private var hoveredChoiceID: UInt8?
    @State private var hoveredThemeID: String?
    @State private var keyboard = OnboardingKeyboardController()
    @State private var accessibilityAnchorBox = OnboardingAccessibilityAnchorBox()

    public init(
        state: OnboardingState,
        statusBarState: StatusBarState? = nil,
        sendAction: ViewActionHandler<Action>?
    ) {
        self.state = state
        self.statusBarState = statusBarState
        self.sendAction = sendAction
    }

    /// Returns the completed Step 5 footer label, honoring BEAM's `statusText` (for example config override active).
    package static func completedFooterLabel(for finish: OnboardingFinishResult) -> String {
        let trimmed = finish.statusText.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Setup saved" : trimmed
    }

    /// Uppercases the section heading while preserving the exact case of any trailing ` (<shortcut>)` suffix.
    package static func formattedPaletteTitle(_ title: String) -> String {
        if title.hasSuffix(")"), let open = title.range(of: " (", options: .backwards) {
            let heading = title[..<open.lowerBound].uppercased()
            let shortcut = title[open.lowerBound...]
            return "\(heading)\(shortcut)"
        }
        return title.uppercased()
    }

    /// Builds a VoiceOver summary containing the Setup step count and all active persistent
    /// status segments (`needs_you`, `problem`, `mcp`) regardless of whether they fit or overflow.
    public static func accessibleStatusSummary(header: OnboardingHeader, statusBarState: StatusBarState?) -> String {
        var parts: [String] = []
        let step = header.statusLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !step.isEmpty {
            parts.append("Step \(step)")
        } else if let pos = statusBarState?.modelineRightSegments.first(where: { $0.kind == "position" }),
                  !pos.text.isEmpty {
            parts.append("Step \(pos.text)")
        }
        if let left = statusBarState?.modelineLeftSegments {
            for segment in left where segment.kind == "needs_you" || segment.kind == "problem" || segment.kind == "mcp" {
                let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let label = segment.label.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty || !label.isEmpty else { continue }
                if label.isEmpty || label == text {
                    parts.append(text)
                } else if text.isEmpty {
                    parts.append(label)
                } else {
                    parts.append("\(text): \(label)")
                }
            }
        }
        return parts.joined(separator: ". ")
    }

    /// Discovers installed monospace font families on macOS using `NSFontManager`, sorted case-insensitively.
    public static func discoverMonospaceFonts() -> [String] {
        let manager = NSFontManager.shared
        var seen = Set<String>()
        var families: [String] = []
        for family in manager.availableFontFamilies {
            let trimmed = family.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            guard let members = manager.availableMembers(ofFontFamily: trimmed),
                  let first = members.first,
                  let psName = first.first as? String,
                  let font = NSFont(name: psName, size: Typography.Step.body.rawValue) else {
                continue
            }
            let isFixedPitch = manager.traits(of: font).contains(.fixedPitchFontMask)
                || font.isFixedPitch
            guard isFixedPitch else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                families.append(trimmed)
            }
        }
        return families.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    public var body: some View {
        let _ = keyboard.sync(state: state, sendAction: sendAction)
        ZStack {
            // Keeps visibility observers mounted across `state.visible` transitions
            // when `ContentView` retains the same `OnboardingView` instance.
            Color.clear
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            if state.visible,
               let header = state.header,
               let keys = state.keys,
               let appearance = state.appearance,
               let nav = state.nav {
                GeometryReader { proxy in
                    let paneWidth = proxy.size.width
                    let isNarrow = paneWidth < OnboardingMetrics.collapseWidth
                    let availableInner = max(0, paneWidth - OnboardingMetrics.shellPaddingH * 2)
                    let contentWidth = min(availableInner, OnboardingMetrics.maxWidth)
                    let overflowWarnings = statusBarState.map {
                        StatusBarView.onboardingOverflowSegments(for: $0, width: paneWidth)
                    } ?? []
                    let _ = keyboard.syncOverflowWarnings(hasWarnings: !overflowWarnings.isEmpty) {
                        showOverflowWarnings.toggle()
                    }

                    let statusSummary = Self.accessibleStatusSummary(header: header, statusBarState: statusBarState)

                    VStack(spacing: 0) {
                        OnboardingHeaderZone(
                            state: state,
                            header: header,
                            nav: nav,
                            contentWidth: contentWidth,
                            isNarrow: isNarrow,
                            keyboard: keyboard,
                            sendAction: sendAction
                        )

                        ScrollViewReader { scrollProxy in
                            let scrollCustomFontIntoView: () -> Void = {
                                Task { @MainActor in
                                    guard keyboard.focusedControl == .customFontField else { return }
                                    scrollProxy.scrollTo(OnboardingKeyboardController.Control.customFontField, anchor: .center)
                                }
                            }
                            ScrollView(.vertical) {
                                VStack(alignment: .leading, spacing: Spacing.lg) {
                                    if !overflowWarnings.isEmpty {
                                        OnboardingOverflowWarningsBanner(
                                            overflowWarnings: overflowWarnings,
                                            showOverflowWarnings: $showOverflowWarnings,
                                            keyboard: keyboard
                                        )
                                    }

                                    if activeStepID == "extras" {
                                        let isFinishRunning = state.finish?.phase == 1
                                        let isExtrasLocked = isFinishRunning || (state.finish.map { $0.applyOutcome != 0 } ?? false)
                                        OnboardingExtrasStepView(
                                            extras: state.extras ?? OnboardingExtrasSection(),
                                            finish: state.finish ?? OnboardingFinishResult(),
                                            configPreviewLines: state.configPreviewLines,
                                            contentWidth: contentWidth,
                                            isNarrow: isNarrow,
                                            isFinishRunning: isFinishRunning,
                                            isExtrasLocked: isExtrasLocked,
                                            keyboard: keyboard,
                                            sendAction: sendAction
                                        )
                                    } else if activeStepID == "integrations" {
                                        let isFinishRunning = state.finish?.phase == 1
                                        let isMcpLocked = isFinishRunning || (state.finish.map { $0.applyOutcome != 0 } ?? false)
                                        OnboardingIntegrationsStepView(
                                            integrations: state.integrations ?? OnboardingIntegrationsSection(),
                                            configPreviewLines: state.configPreviewLines,
                                            contentWidth: contentWidth,
                                            isNarrow: isNarrow,
                                            isFinishRunning: isFinishRunning,
                                            isMcpLocked: isMcpLocked,
                                            keyboard: keyboard,
                                            sendAction: sendAction
                                        )
                                    } else if activeStepID == "ai" {
                                        OnboardingAiStepView(
                                            ai: state.ai ?? OnboardingAiSection(),
                                            configPreviewLines: state.configPreviewLines,
                                            contentWidth: contentWidth,
                                            isNarrow: isNarrow,
                                            keyboard: keyboard,
                                            sendAction: sendAction
                                        )
                                    } else if activeStepID == "appearance" {
                                        OnboardingAppearanceStepView(
                                            appearance: appearance,
                                            configPreviewLines: state.configPreviewLines,
                                            contentWidth: contentWidth,
                                            isNarrow: isNarrow,
                                            hoveredThemeID: $hoveredThemeID,
                                            keyboard: keyboard,
                                            sendAction: sendAction,
                                            onCustomFontAppear: scrollCustomFontIntoView
                                        )
                                    } else {
                                        OnboardingKeysStepView(
                                            keys: keys,
                                            contentWidth: contentWidth,
                                            isNarrow: isNarrow,
                                            hoveredChoiceID: $hoveredChoiceID,
                                            keyboard: keyboard,
                                            sendAction: sendAction
                                        )
                                    }
                                }
                                .frame(width: contentWidth, alignment: .leading)
                                .padding(.horizontal, OnboardingMetrics.shellPaddingH)
                                .padding(.top, OnboardingMetrics.bodyPaddingTop)
                                .padding(.bottom, OnboardingMetrics.bodyPaddingBottom)
                                .frame(maxWidth: .infinity, alignment: .center)
                            }
                            .scrollIndicators(.automatic)
                            .onChange(of: state.ai?.gateway.expanded == true) { _, isExpanded in
                                if activeStepID == "ai", isExpanded {
                                    scrollProxy.scrollTo("onboarding.gatewayCard", anchor: .bottom)
                                }
                            }
                            .onChange(of: keyboard.focusedControl) { _, target in
                                if let target, target.isBodyControl {
                                    scrollProxy.scrollTo(target, anchor: .center)
                                }
                            }
                            .onChange(of: state.appearance?.customFontSelected == true) { _, isSelected in
                                if isSelected {
                                    scrollCustomFontIntoView()
                                }
                            }
                            .anatomyPart("onboarding.body")
                        }

                        OnboardingFooterZone(
                            state: state,
                            nav: nav,
                            contentWidth: contentWidth,
                            keyboard: keyboard,
                            sendAction: sendAction
                        )
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(theme.roleColor(.surface))
                    .background {
                        ZStack {
                            OnboardingAccessibilityAnchor(
                                box: accessibilityAnchorBox,
                                label: "\(Voice.welcome) setup"
                            ) { view in
                                if state.visible {
                                    keyboard.register(on: focusPolicy, accessibilityTarget: view)
                                }
                            }
                            if !statusSummary.isEmpty {
                                OnboardingStatusAccessibilityElement(label: statusSummary)
                                    .frame(width: 1, height: 1)
                            }
                        }
                        .allowsHitTesting(false)
                    }
                    .onChange(of: overflowWarnings.isEmpty) { _, isEmpty in
                        if isEmpty {
                            showOverflowWarnings = false
                            if keyboard.focusedControl == .statusWarnings {
                                keyboard.focusedControl = nil
                            }
                        }
                    }
                    .anatomyPart("onboarding.shell")
                }
                .onDisappear {
                    handleVisibilityChange(false)
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("\(Voice.welcome) setup")
            }
        }
        .onAppear {
            keyboard.reconcilePendingMoves(appearance: state.appearance)
            handleVisibilityChange(state.visible)
        }
        .onChange(of: state.visible) { _, isVisible in
            handleVisibilityChange(isVisible)
        }
        .onChange(of: state.appearance) { _, appearance in
            keyboard.reconcilePendingMoves(appearance: appearance)
        }
        .onChange(of: activeStepID) { _, newStep in
            keyboard.focusedControl = nil
            keyboard.resetPendingMoves()
            if newStep != "ai" {
                sendAction?(.aiInputFocus(false))
            }
            if newStep != "integrations" {
                sendAction?(.remoteHostFocus(false))
            }
        }
        .onChange(of: state.finish?.phase == 1) { _, isRunning in
            if isRunning {
                keyboard.focusedControl = nil
                if activeStepID == "integrations" {
                    sendAction?(.remoteHostFocus(false))
                }
            }
        }
        .onChange(of: state.finish?.applyOutcome != 0) { _, isPostSave in
            if isPostSave, let focused = keyboard.focusedControl {
                switch focused {
                case .mcpMode, .mcpHarness,
                     .installCli, .approvalMode, .sandboxEnabled,
                     .extensionSource, .extensionOption:
                    keyboard.focusedControl = nil
                default:
                    break
                }
            }
        }
        .onDisappear {
            keyboard.unregister(from: focusPolicy)
        }
    }

    private func handleVisibilityChange(_ isVisible: Bool) {
        if isVisible {
            keyboard.register(on: focusPolicy, accessibilityTarget: accessibilityAnchorBox.view)
            reportAvailableFontsIfNeeded()
        } else {
            if activeStepID == "integrations" {
                sendAction?(.remoteHostFocus(false))
            }
            didReportFonts = false
            showOverflowWarnings = false
            keyboard.focusedControl = nil
            keyboard.unregister(from: focusPolicy)
        }
    }

    private func reportAvailableFontsIfNeeded() {
        guard !didReportFonts else { return }
        didReportFonts = true
        let families = Self.discoverMonospaceFonts().joined(separator: "\n")
        sendAction?(.setAvailableFonts(families))
    }

    private var activeStepID: String {
        let index = Int(state.stepIndex)
        guard state.steps.indices.contains(index) else { return "keys" }
        return state.steps[index].id
    }
}

// MARK: - Modal Keyboard Traversal Controller

@MainActor
@Observable
final class OnboardingKeyboardController {
    enum Control: Equatable, Hashable {
        case editingModel(UInt8)
        case theme(String)
        case ligatures
        case fontPicker
        case fontSizeDecrease
        case fontSizeField
        case fontSizeIncrease
        case customFontField
        case aiPlugin(String)
        case appleIntelligence
        case oauthAction
        case apiKeyAddToggle
        case apiKeyProvider(String)
        case apiKeyField
        case apiKeySave
        case apiKeyDelete(String)
        case gatewayToggle
        case gatewayName
        case gatewayBaseURL
        case gatewayToken
        case gatewayVerify
        case gatewayClearToken
        case gatewayDiscard
        case gatewayModel(String)
        case gatewayManualID
        case gatewayManualContext
        case gatewayManualMaxOutput
        case gatewayManualTools
        case gatewayManualAdd
        case gatewayManualRemove(String)
        case mcpMode(UInt8)
        case mcpHarness(String)
        case remoteHostField
        case remoteHostAdd
        case remoteHostRemove(String)
        case installCli
        case approvalMode(UInt8)
        case sandboxEnabled
        case extensionSource(UInt8)
        case extensionOption(String)
        case copyConfigPreview
        case back
        case next
        case retryFailed
        case continueToHome
        case openHome
        case step(String)
        case skip
        case statusWarnings

        var isBodyControl: Bool {
            switch self {
            case .editingModel, .theme, .ligatures, .fontPicker,
                 .fontSizeDecrease, .fontSizeField, .fontSizeIncrease,
                 .customFontField, .aiPlugin, .appleIntelligence, .oauthAction,
                 .apiKeyAddToggle, .apiKeyProvider, .apiKeyField, .apiKeySave, .apiKeyDelete,
                 .gatewayToggle, .gatewayName, .gatewayBaseURL, .gatewayToken,
                 .gatewayVerify, .gatewayClearToken, .gatewayDiscard, .gatewayModel,
                 .gatewayManualID, .gatewayManualContext, .gatewayManualMaxOutput,
                 .gatewayManualTools, .gatewayManualAdd, .gatewayManualRemove,
                 .mcpMode, .mcpHarness, .remoteHostField, .remoteHostAdd, .remoteHostRemove,
                 .installCli, .approvalMode, .sandboxEnabled, .extensionSource, .extensionOption,
                 .copyConfigPreview, .statusWarnings:
                return true
            case .back, .next, .retryFailed, .continueToHome, .openHome, .step, .skip:
                return false
            }
        }

        var isAiTextField: Bool {
            switch self {
            case .apiKeyField, .gatewayName, .gatewayBaseURL, .gatewayToken,
                 .gatewayManualID, .gatewayManualContext, .gatewayManualMaxOutput:
                return true
            default:
                return false
            }
        }
        var isTextField: Bool {
            isAiTextField || self == .remoteHostField
        }
    }

    struct AiActivation: Equatable {
        let id: Int
        let control: Control
    }

    var focusedControl: Control?
    var fontSizeFocusRequestID: Int = 0
    var customFontFocusRequestID: Int = 0
    var aiFieldFocusRequestID: Int = 0
    var remoteHostFocusRequestID: Int = 0
    var pendingAiActivation: AiActivation?
    var copyConfigTriggerID: Int = 0
    var showAddApiKeyForm: Bool = false

    @ObservationIgnored private let handlerID = UUID()
    @ObservationIgnored private var state: OnboardingState?
    @ObservationIgnored private var sendAction: ViewActionHandler<OnboardingView.Action>?
    @ObservationIgnored private var hasOverflowWarnings: Bool = false
    @ObservationIgnored private var toggleStatusWarnings: (() -> Void)?
    @ObservationIgnored private var hasApiKeyDraft: Bool = false
    @ObservationIgnored private var hasGatewayTokenDraft: Bool = false
    @ObservationIgnored var openFontMenu: (() -> Void)?
    @ObservationIgnored private var pendingMoves = PendingMoves()

    private struct PendingMoves {
        var themes: [String] = []
        var lastSnapshotTheme: String?
        var fonts: [String] = []
        var lastSnapshotFont: String?

        mutating func reconcile(appearance: OnboardingAppearanceSection) {
            Self.reconcileQueue(snapshot: appearance.theme, lastSnapshot: &lastSnapshotTheme, queue: &themes)
            let snapshotFont = appearance.customFontSelected
                ? ""
                : (OnboardingFontCard.selectableFontOptions(for: appearance).first(where: \.selected)?.name ?? appearance.fontFamily)
            Self.reconcileQueue(snapshot: snapshotFont, lastSnapshot: &lastSnapshotFont, queue: &fonts)
        }

        private static func reconcileQueue<T: Equatable>(snapshot: T, lastSnapshot: inout T?, queue: inout [T]) {
            guard lastSnapshot != snapshot else { return }
            lastSnapshot = snapshot
            if let idx = queue.firstIndex(of: snapshot) {
                queue.removeSubrange(0...idx)
            } else {
                queue.removeAll()
            }
        }
    }

    func sync(state: OnboardingState, sendAction: ViewActionHandler<OnboardingView.Action>?) {
        self.state = state
        self.sendAction = sendAction
    }

    func syncOverflowWarnings(hasWarnings: Bool, toggle: @escaping () -> Void) {
        hasOverflowWarnings = hasWarnings
        toggleStatusWarnings = toggle
    }

    func syncAiDraftPresence(hasApiKeyDraft: Bool, hasGatewayTokenDraft: Bool) {
        if self.hasApiKeyDraft != hasApiKeyDraft {
            self.hasApiKeyDraft = hasApiKeyDraft
        }
        if self.hasGatewayTokenDraft != hasGatewayTokenDraft {
            self.hasGatewayTokenDraft = hasGatewayTokenDraft
        }
    }

    func reconcilePendingMoves(appearance: OnboardingAppearanceSection?) {
        guard let appearance else { return }
        pendingMoves.reconcile(appearance: appearance)
    }

    func resetPendingMoves() {
        pendingMoves = PendingMoves()
    }

    func register(on policy: (any EditorFocusControlling)?, accessibilityTarget: AnyObject? = nil) {
        policy?.registerModalKeyHandler(handlerID, accessibilityTarget: accessibilityTarget) { [weak self] event in
            self?.handleKeyDown(event) ?? false
        }
    }

    func unregister(from policy: (any EditorFocusControlling)?) {
        resetPendingMoves()
        policy?.unregisterModalKeyHandler(handlerID)
    }

    func orderedControls() -> [Control] {
        guard let state, state.visible,
              let keys = state.keys,
              let appearance = state.appearance,
              let nav = state.nav else { return [] }
        if state.finish?.phase == 1 {
            return []
        }
        var controls: [Control] = []
        let activeID: String
        let stepIndex = Int(state.stepIndex)
        if state.steps.indices.contains(stepIndex) {
            activeID = state.steps[stepIndex].id
        } else {
            activeID = "keys"
        }

        if let finish = state.finish, finish.phase != 0, activeID != "extras" {
            if finish.canRetry {
                controls.append(.retryFailed)
            }
            if finish.canOpenHome || finish.canContinueToHome {
                controls.append(.openHome)
            }
        }

        if activeID == "extras" {
            let extras = state.extras ?? OnboardingExtrasSection()
            let isExtrasLocked = state.finish?.phase == 1 || (state.finish.map { $0.applyOutcome != 0 } ?? false)
            if !isExtrasLocked {
                if !extras.cliAlreadyInstalled {
                    controls.append(.installCli)
                }
                controls.append(.approvalMode(0))
                controls.append(.approvalMode(1))
                controls.append(.sandboxEnabled)
                if extras.extensions.contains(where: \.supportsHex) {
                    controls.append(.extensionSource(0))
                }
                controls.append(.extensionSource(1))
                for ext in extras.extensions {
                    controls.append(.extensionOption(ext.id))
                }
            }
            if !state.configPreviewLines.isEmpty {
                controls.append(.copyConfigPreview)
            }
        } else if activeID == "integrations" {
            let integrations = state.integrations ?? OnboardingIntegrationsSection()
            let isMcpLocked = state.finish?.phase == 1 || (state.finish.map { $0.applyOutcome != 0 } ?? false)
            if !isMcpLocked {
                for mode: UInt8 in 0...2 {
                    controls.append(.mcpMode(mode))
                }
                for harness in integrations.harnesses where harness.selectable {
                    controls.append(.mcpHarness(harness.id))
                }
            }
            controls.append(.remoteHostField)
            if integrations.canAddRemote {
                controls.append(.remoteHostAdd)
            }
            for host in integrations.remoteHosts {
                controls.append(.remoteHostRemove(host.id))
            }
            if !state.configPreviewLines.isEmpty {
                controls.append(.copyConfigPreview)
            }
        } else if activeID == "ai" {
            let ai = state.ai ?? OnboardingAiSection()
            for plugin in ai.plugins {
                controls.append(.aiPlugin(plugin.id))
            }
            if ai.appleIntelligence.visible && ai.appleIntelligence.canToggle {
                controls.append(.appleIntelligence)
            }
            controls.append(.oauthAction)
            let apiKeyFormVisible = ai.savedApiKeys.isEmpty || showAddApiKeyForm
            if !ai.savedApiKeys.isEmpty {
                controls.append(.apiKeyAddToggle)
            }
            if apiKeyFormVisible {
                for provider in ai.apiKeyProviders {
                    controls.append(.apiKeyProvider(provider.id))
                }
                controls.append(.apiKeyField)
                if hasApiKeyDraft {
                    controls.append(.apiKeySave)
                }
            }
            for saved in ai.savedApiKeys {
                controls.append(.apiKeyDelete(saved.providerID))
            }
            controls.append(.gatewayToggle)
            if ai.gateway.expanded {
                controls.append(.gatewayName)
                controls.append(.gatewayBaseURL)
                controls.append(.gatewayToken)
                if ai.gateway.hasToken {
                    controls.append(.gatewayClearToken)
                }
                if ai.gateway.hasDraft || hasGatewayTokenDraft {
                    controls.append(.gatewayDiscard)
                }
                if ai.gateway.canVerify && (ai.gateway.hasToken || hasGatewayTokenDraft) && ai.gateway.verifyStatus != 1 {
                    controls.append(.gatewayVerify)
                }
                for model in ai.gateway.discoveredModels {
                    controls.append(.gatewayModel(model.id))
                }
                for model in ai.gateway.manualModels {
                    controls.append(.gatewayManualRemove(model.id))
                }
                controls.append(.gatewayManualID)
                controls.append(.gatewayManualContext)
                controls.append(.gatewayManualMaxOutput)
                controls.append(.gatewayManualTools)
                controls.append(.gatewayManualAdd)
            }
            if !state.configPreviewLines.isEmpty {
                controls.append(.copyConfigPreview)
            }
        } else if activeID == "appearance" {
            for option in appearance.themeOptions {
                controls.append(.theme(option.id))
            }
            controls.append(.ligatures)
            controls.append(.fontPicker)
            if Int(appearance.fontSize) > OnboardingView.minFontSize {
                controls.append(.fontSizeDecrease)
            }
            controls.append(.fontSizeField)
            if Int(appearance.fontSize) < OnboardingView.maxFontSize {
                controls.append(.fontSizeIncrease)
            }
            if appearance.customFontSelected {
                controls.append(.customFontField)
            }
            if state.configPreviewLines.count > 1 {
                controls.append(.copyConfigPreview)
            }
        } else {
            for option in keys.options {
                controls.append(.editingModel(option.id))
            }
        }

        if activeID == "extras", let finish = state.finish, finish.phase != 0 {
            if finish.phase == 3 {
                if finish.canRetry {
                    controls.append(.retryFailed)
                }
                if finish.canContinueToHome {
                    controls.append(.continueToHome)
                } else if finish.canOpenHome {
                    controls.append(.openHome)
                }
            } else if finish.phase == 2 {
                if finish.canOpenHome || finish.canContinueToHome {
                    controls.append(.openHome)
                }
            }
        } else {
            if nav.canBack && !nav.backLabel.isEmpty {
                controls.append(.back)
            }
            if nav.canNext {
                controls.append(.next)
            }
        }
        for step in state.steps {
            controls.append(.step(step.id))
        }
        if !nav.skipLabel.isEmpty {
            controls.append(.skip)
        }
        if hasOverflowWarnings {
            controls.append(.statusWarnings)
        }
        return controls
    }

    func advanceFocus(backward: Bool) {
        let controls = orderedControls()
        guard !controls.isEmpty else {
            focusedControl = nil
            return
        }
        let nextIndex: Int
        if let current = focusedControl, let idx = controls.firstIndex(of: current) {
            nextIndex = (idx + (backward ? -1 : 1) + controls.count) % controls.count
        } else {
            nextIndex = backward ? controls.count - 1 : 0
        }
        let previous = focusedControl
        let target = controls[nextIndex]
        focusedControl = target
        if previous == .remoteHostField && target != .remoteHostField {
            sendAction?(.remoteHostFocus(false))
        }
        if target == .fontSizeField {
            fontSizeFocusRequestID &+= 1
        } else if target == .customFontField {
            customFontFocusRequestID &+= 1
            sendAction?(.customFontFocus(true))
        } else if target.isAiTextField {
            aiFieldFocusRequestID &+= 1
            sendAction?(.aiInputFocus(true))
        } else if target == .remoteHostField {
            remoteHostFocusRequestID &+= 1
            sendAction?(.remoteHostFocus(true))
        }
    }

    func handleKeyDown(_ event: NSEvent) -> Bool {
        guard let state, state.visible else { return false }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let forbiddenMods: NSEvent.ModifierFlags = [.command, .control, .option]

        // Strict mid-flight lock while Finish is running: consume navigation and activation keys
        // without changing focus or dispatching any action.
        if state.finish?.phase == 1 {
            let isLockedKey = event.keyCode == 48 // Tab / Shift+Tab
                || event.keyCode == 49 // Space
                || event.keyCode == 36 || event.keyCode == 76 // Return / Keypad Enter
                || event.keyCode == 53 // Escape
                || event.keyCode == 123 || event.keyCode == 124 // Left/Right arrows
                || event.keyCode == 125 || event.keyCode == 126 // Down/Up arrows
                || (mods.isEmpty && (event.charactersIgnoringModifiers == "j" || event.charactersIgnoringModifiers == "k"))
            return isLockedKey
        }

        // Tab / Shift+Tab traverses all interactive controls on the active step.
        if event.keyCode == 48, mods.intersection(forbiddenMods).isEmpty {
            let backward = mods.contains(.shift)
            advanceFocus(backward: backward)
            return true
        }

        // Space activates the currently focused control; Return/keypad Enter follows the
        // Step 5 footer default after a partial failure when nothing is focused, and activates
        // focused Step 3/4/5 controls (outside .next and native text fields).
        if mods.isEmpty, event.keyCode == 49, let focusedControl {
            return activate(focusedControl, state: state)
        }
        let isUnmodified = KeyPressIdentity.modifierBits(from: event.modifierFlags) == 0
        let activeStep = activeStepID(for: state)
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        if isUnmodified, isReturn,
           activeStep == "extras",
           focusedControl == nil,
           let finish = state.finish,
           finish.phase == 3 {
            if finish.canContinueToHome || finish.canOpenHome {
                sendAction?(.openHome)
                return true
            }
            return false
        }
        if isUnmodified, isReturn,
           let focusedControl,
           focusedControl != .next,
           !focusedControl.isTextField,
           activeStep == "ai" || activeStep == "integrations" || activeStep == "extras" {
            return activate(focusedControl, state: state)
        }

        // Up/Down or j/k on Appearance cycles themes, font picker options, or font size.
        let isDown = event.keyCode == 125 || (mods.isEmpty && event.charactersIgnoringModifiers == "j")
        let isUp = event.keyCode == 126 || (mods.isEmpty && event.charactersIgnoringModifiers == "k")
        if mods.intersection(forbiddenMods).isEmpty, isDown || isUp,
           activeStepID(for: state) == "appearance",
           let appearance = state.appearance {
            let delta = isDown ? 1 : -1
            switch focusedControl {
            case .fontPicker:
                cycleFont(appearance: appearance, delta: delta)
                return true
            case .fontSizeDecrease, .fontSizeIncrease:
                stepFontSize(delta: isUp ? 1 : -1)
                return true
            case .theme, nil:
                cycleTheme(appearance: appearance, delta: delta)
                return true
            default:
                // Consume so j/k/arrows never leak to the BEAM and silently change the theme
                // while focus sits on a non-cycling control (Ligatures, Copy, Back, Next, Step, Skip).
                return true
            }
        }

        return false
    }

    private func activeStepID(for state: OnboardingState) -> String {
        let index = Int(state.stepIndex)
        guard state.steps.indices.contains(index) else { return "keys" }
        return state.steps[index].id
    }

    @discardableResult
    func toggleAddApiKeyForm() -> Bool {
        guard let state, !(state.ai?.savedApiKeys.isEmpty ?? true) else { return false }
        showAddApiKeyForm.toggle()
        if !showAddApiKeyForm {
            switch focusedControl {
            case .apiKeyProvider, .apiKeyField, .apiKeySave:
                focusedControl = .apiKeyAddToggle
            default:
                break
            }
            if let pending = pendingAiActivation {
                switch pending.control {
                case .apiKeyProvider, .apiKeyField, .apiKeySave:
                    pendingAiActivation = nil
                default:
                    break
                }
            }
        }
        return true
    }

    private func activate(_ control: Control, state: OnboardingState) -> Bool {
        guard let appearance = state.appearance, let nav = state.nav else { return false }
        switch control {
        case .editingModel(let id):
            sendAction?(.setEditingModel(id))
            return true
        case .theme(let id):
            selectTheme(id, appearance: appearance)
            return true
        case .ligatures:
            sendAction?(.setFontLigatures(!appearance.fontLigatures))
            return true
        case .fontPicker:
            openFontMenu?()
            return true
        case .fontSizeDecrease:
            stepFontSize(delta: -1)
            return true
        case .fontSizeIncrease:
            stepFontSize(delta: 1)
            return true
        case .fontSizeField, .customFontField, .remoteHostField,
             .apiKeyField, .gatewayName, .gatewayBaseURL, .gatewayToken,
             .gatewayManualID, .gatewayManualContext, .gatewayManualMaxOutput:
            return false
        case .mcpMode(let mode):
            let isMcpLocked = state.finish?.phase == 1 || (state.finish.map { $0.applyOutcome != 0 } ?? false)
            guard !isMcpLocked else { return false }
            sendAction?(.setMcpServer(mode))
            return true
        case .mcpHarness(let id):
            let isMcpLocked = state.finish?.phase == 1 || (state.finish.map { $0.applyOutcome != 0 } ?? false)
            guard !isMcpLocked,
                  let harness = state.integrations?.harnesses.first(where: { $0.id == id }),
                  harness.selectable else { return false }
            sendAction?(.toggleMcpHarness(harnessID: id))
            return true
        case .remoteHostAdd:
            guard state.integrations?.canAddRemote == true else { return false }
            sendAction?(.remoteHostAdd)
            return true
        case .remoteHostRemove(let id):
            sendAction?(.remoteHostRemove(hostID: id))
            return true
        case .installCli:
            let isExtrasLocked = state.finish?.phase == 1 || (state.finish.map { $0.applyOutcome != 0 } ?? false)
            guard !isExtrasLocked, let extras = state.extras, !extras.cliAlreadyInstalled else { return false }
            sendAction?(.setInstallCli(!extras.installCli))
            return true
        case .approvalMode(let mode):
            let isExtrasLocked = state.finish?.phase == 1 || (state.finish.map { $0.applyOutcome != 0 } ?? false)
            guard !isExtrasLocked else { return false }
            sendAction?(.setAgentApproval(mode))
            return true
        case .sandboxEnabled:
            let isExtrasLocked = state.finish?.phase == 1 || (state.finish.map { $0.applyOutcome != 0 } ?? false)
            guard !isExtrasLocked, let extras = state.extras else { return false }
            sendAction?(.setSandboxEnabled(!extras.sandboxEnabled))
            return true
        case .extensionSource(let source):
            let isExtrasLocked = state.finish?.phase == 1 || (state.finish.map { $0.applyOutcome != 0 } ?? false)
            guard !isExtrasLocked else { return false }
            if source == 0, !(state.extras?.extensions.contains(where: \.supportsHex) ?? false) {
                return false
            }
            sendAction?(.setExtensionSource(source))
            return true
        case .extensionOption(let id):
            let isExtrasLocked = state.finish?.phase == 1 || (state.finish.map { $0.applyOutcome != 0 } ?? false)
            guard !isExtrasLocked,
                  state.extras?.extensions.contains(where: { $0.id == id }) == true else { return false }
            sendAction?(.toggleExtension(extensionID: id))
            return true
        case .aiPlugin(let id):
            let selected = state.ai?.plugins.first(where: { $0.id == id })?.selected ?? false
            sendAction?(.toggleAiPlugin(pluginID: id, selected: !selected))
            return true
        case .appleIntelligence:
            guard let apple = state.ai?.appleIntelligence, apple.canToggle else { return false }
            sendAction?(.setAppleIntelligence(!apple.selected))
            return true
        case .oauthAction:
            switch state.ai?.oauth.status ?? 0 {
            case 1: sendAction?(.oauthCancel)
            case 2: sendAction?(.oauthSignOut)
            default: sendAction?(.oauthStart)
            }
            return true
        case .apiKeyAddToggle:
            return toggleAddApiKeyForm()
        case .apiKeyDelete(let providerID):
            sendAction?(.apiKeyDelete(providerID: providerID))
            return true
        case .gatewayToggle:
            let expanded = state.ai?.gateway.expanded ?? false
            sendAction?(.gatewayToggle(expanded: !expanded))
            return true
        case .gatewayModel(let id):
            let selected = state.ai?.gateway.discoveredModels.first(where: { $0.id == id })?.selected ?? false
            sendAction?(.gatewayUpdate(.toggleModel(modelID: id, selected: !selected)))
            return true
        case .gatewayManualRemove(let id):
            sendAction?(.gatewayUpdate(.removeManualModel(modelID: id)))
            return true
        case .apiKeyProvider, .apiKeySave, .gatewayVerify, .gatewayClearToken, .gatewayDiscard,
             .gatewayManualTools, .gatewayManualAdd:
            let nextID = (pendingAiActivation?.id ?? 0) &+ 1
            pendingAiActivation = AiActivation(id: nextID, control: control)
            return true
        case .copyConfigPreview:
            copyConfigTriggerID &+= 1
            sendAction?(.copyConfigPreview)
            return true
        case .back:
            guard state.finish?.phase != 1 else { return false }
            sendAction?(.back)
            return true
        case .next:
            guard state.finish?.phase != 1 else { return false }
            if let finish = state.finish, finish.phase != 0 {
                if finish.phase == 3 && finish.canRetry {
                    sendAction?(.retryFailed)
                } else if finish.canOpenHome || finish.canContinueToHome {
                    sendAction?(.openHome)
                }
                return true
            }
            let index = Int(state.stepIndex)
            let isFinal = !state.steps.isEmpty && index >= state.steps.count - 1
            sendAction?(isFinal ? .finish : .next)
            return true
        case .retryFailed:
            guard state.finish?.phase != 1, state.finish?.canRetry == true else { return false }
            sendAction?(.retryFailed)
            return true
        case .continueToHome:
            guard state.finish?.phase != 1, state.finish?.canContinueToHome == true else { return false }
            sendAction?(.openHome)
            return true
        case .openHome:
            guard state.finish?.phase != 1,
                  state.finish?.canOpenHome == true || state.finish?.canContinueToHome == true else { return false }
            sendAction?(.openHome)
            return true
        case .step(let id):
            guard state.finish?.phase != 1 else { return false }
            sendAction?(.selectStep(id))
            return true
        case .skip:
            guard state.finish?.phase != 1 else { return false }
            sendAction?(nav.skipLabel == "Cancel" ? .cancel : .skip)
            return true
        case .statusWarnings:
            toggleStatusWarnings?()
            return true
        }
    }

    func selectTheme(_ id: String, appearance: OnboardingAppearanceSection) {
        pendingMoves.reconcile(appearance: state?.appearance ?? appearance)
        pendingMoves.themes.append(id)
        sendAction?(.setTheme(id))
    }

    func selectFontFamily(_ family: String, appearance: OnboardingAppearanceSection) {
        pendingMoves.reconcile(appearance: state?.appearance ?? appearance)
        pendingMoves.fonts.append(family)
        sendAction?(.setFontFamily(family))
    }

    func selectFontSize(_ size: Int) {
        let clamped = min(OnboardingView.maxFontSize, max(OnboardingView.minFontSize, size))
        sendAction?(.setFontSize(UInt8(clamped)))
    }

    func stepFontSize(delta: Int) {
        guard delta != 0 else { return }
        sendAction?(.adjustFontSize(delta > 0 ? 0x01 : 0x00))
    }

    private func cycleTheme(appearance: OnboardingAppearanceSection, delta: Int) {
        pendingMoves.reconcile(appearance: appearance)
        let options = appearance.themeOptions
        guard !options.isEmpty else { return }
        let baseID = pendingMoves.themes.last ?? appearance.theme
        let current = options.firstIndex(where: { $0.id == baseID }) ?? options.firstIndex(where: \.selected) ?? 0
        let next = (current + delta + options.count) % options.count
        let id = options[next].id
        pendingMoves.themes.append(id)
        if case .theme = focusedControl {
            focusedControl = .theme(id)
        }
        sendAction?(.setTheme(id))
    }

    func selectCustomFont(appearance: OnboardingAppearanceSection? = nil) {
        if let currentAppearance = state?.appearance ?? appearance {
            pendingMoves.reconcile(appearance: currentAppearance)
        }
        pendingMoves.fonts.append("")
        sendAction?(.setFontFamily(""))
        sendAction?(.customFontFocus(true))
        focusedControl = .customFontField
        customFontFocusRequestID &+= 1
    }

    private func cycleFont(appearance: OnboardingAppearanceSection, delta: Int) {
        pendingMoves.reconcile(appearance: appearance)
        let options = OnboardingFontCard.selectableFontOptions(for: appearance)
        var entries: [String] = options.map(\.name)
        entries.append("") // Custom font…
        guard !entries.isEmpty else { return }
        let current: Int
        if let pending = pendingMoves.fonts.last {
            current = entries.firstIndex(of: pending) ?? (entries.count - 1)
        } else if appearance.customFontSelected {
            current = entries.count - 1
        } else {
            current = options.firstIndex(where: \.selected) ?? 0
        }
        let next = (current + delta + entries.count) % entries.count
        let family = entries[next]
        if family.isEmpty {
            selectCustomFont(appearance: appearance)
        } else {
            pendingMoves.fonts.append(family)
            sendAction?(.setFontFamily(family))
        }
    }
}

@MainActor
final class OnboardingAccessibilityAnchorBox {
    weak var view: NSView?
}

private final class OnboardingAccessibilityAnchorView: NSView {
    var onAttach: ((NSView) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        onAttach?(self)
    }
}

private struct OnboardingAccessibilityAnchor: NSViewRepresentable {
    let box: OnboardingAccessibilityAnchorBox
    let label: String
    let onAttach: @MainActor (NSView) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = OnboardingAccessibilityAnchorView()
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.group)
        view.setAccessibilityLabel(label)
        view.setAccessibilityIdentifier("onboarding.shell")
        view.onAttach = { [weak box] attached in
            box?.view = attached
            onAttach(attached)
        }
        box.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        view.setAccessibilityLabel(label)
        box.view = view
        if let anchor = view as? OnboardingAccessibilityAnchorView {
            anchor.onAttach = { [weak box] attached in
                box?.view = attached
                onAttach(attached)
            }
        }
    }

    static func dismantleNSView(_ view: NSView, coordinator: ()) {
        // Box holds only a weak reference to `view`.
    }
}

/// Non-visual VoiceOver element exposing the wizard step count and all active persistent
/// modeline warnings at every window width, even when the shell behind Setup is hidden.
private struct OnboardingStatusAccessibilityElement: NSViewRepresentable {
    let label: String

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.staticText)
        view.setAccessibilityIdentifier("onboarding.statusSummary")
        view.setAccessibilityLabel(label)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        view.setAccessibilityLabel(label)
    }
}

extension View {
    func onboardingFocusRing(active: Bool, cornerRadius: CGFloat, color: Color) -> some View {
        overlay(
            RoundedRectangle(cornerRadius: cornerRadius)
                .stroke(color, lineWidth: OnboardingMetrics.focusRingWidth)
                .opacity(active ? 1 : 0)
                .allowsHitTesting(false)
        )
    }
}

// MARK: - Header & Stepper Zone

private struct OnboardingHeaderZone: View {
    let state: OnboardingState
    let header: OnboardingHeader
    let nav: OnboardingNav
    let contentWidth: CGFloat
    let isNarrow: Bool
    let keyboard: OnboardingKeyboardController
    let sendAction: ViewActionHandler<OnboardingView.Action>?

    @Environment(\.themeColors) private var theme

    private var isExtrasActive: Bool {
        let index = Int(state.stepIndex)
        guard state.steps.indices.contains(index) else { return false }
        return state.steps[index].id == "extras"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.lg) {
            titleRow
            if let finish = state.finish, finish.phase != 0 {
                if !isExtrasActive {
                    finishBanner(finish)
                }
            } else if !header.saveError.isEmpty {
                saveErrorBanner
            }
            if !state.steps.isEmpty {
                OnboardingStepperView(
                    steps: state.steps,
                    activeIndex: Int(state.stepIndex),
                    contentWidth: contentWidth,
                    isFinishRunning: isFinishRunning,
                    keyboard: keyboard,
                    sendAction: sendAction
                )
            }
        }
        .frame(width: contentWidth, alignment: .leading)
        .padding(.horizontal, OnboardingMetrics.shellPaddingH)
        .padding(.top, OnboardingMetrics.headerPaddingTop)
        .padding(.bottom, OnboardingMetrics.headerPaddingBottom)
        .frame(maxWidth: .infinity, alignment: .center)
        .background(theme.roleColor(.surface))
    }

    private var titleRow: some View {
        HStack(alignment: .lastTextBaseline, spacing: Spacing.lg) {
            HStack(alignment: .firstTextBaseline, spacing: OnboardingMetrics.wordmarkGap) {
                Text(verbatim: "minga")
                    .font(serifItalicFont(size: OnboardingMetrics.wordmarkSize))
                    .foregroundStyle(theme.roleColor(.minga))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .anatomyPart("onboarding.wordmark", text: "minga")

                Text(verbatim: Voice.welcome)
                    .font(serifItalicFont(size: OnboardingMetrics.greetingSize))
                    .foregroundStyle(theme.roleColor(.text))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                if !isNarrow && !header.headerSubtitle.isEmpty {
                    subtitleText
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .anatomyPart("onboarding.subtitle", text: header.headerSubtitle, font: .body)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if !nav.skipLabel.isEmpty {
                skipButton
            }
        }
    }

    private var subtitleText: some View {
        let path = header.configPathDisplay
        if !path.isEmpty, let range = header.headerSubtitle.range(of: path) {
            let prefix = String(header.headerSubtitle[..<range.lowerBound])
            let suffix = String(header.headerSubtitle[range.upperBound...])
            let pathText = Text(path)
                .font(Typography.font(.body, design: .monospaced))
                .foregroundStyle(theme.roleColor(.textMuted))
            return Text("\(prefix)\(pathText)\(suffix)")
                .font(Typography.font(.body))
                .foregroundStyle(theme.roleColor(.textMuted))
        }
        return Text(header.headerSubtitle)
            .font(Typography.font(.body))
            .foregroundStyle(theme.roleColor(.textMuted))
    }

    private var skipButton: some View {
        Button {
            if nav.skipLabel == "Cancel" {
                sendAction?(.cancel)
            } else {
                sendAction?(.skip)
            }
        } label: {
            HStack(spacing: Spacing.md) {
                Text(nav.skipLabel)
                    .font(Typography.font(.body, weight: .medium))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .lineLimit(1)
                if !nav.skipKey.isEmpty {
                    OnboardingShortcutLabel(chord: nav.skipKey, color: theme.roleColor(.textMuted))
                }
            }
            .padding(.horizontal, OnboardingMetrics.secondaryButtonPaddingH)
            .frame(height: OnboardingMetrics.secondaryButtonHeight)
            .contentShape(RoundedRectangle(cornerRadius: Radius.md))
        }
        .buttonStyle(.plain)
        .disabled(isFinishRunning)
        .opacity(isFinishRunning ? OnboardingMetrics.choiceOpacityUnselected : 1.0)
        .pointingHandCursor(isEnabled: !isFinishRunning)
        .fixedSize(horizontal: true, vertical: false)
        .onboardingFocusRing(active: keyboard.focusedControl == .skip, cornerRadius: Radius.md, color: theme.roleColor(.focus))
        .anatomyPart("onboarding.skip", text: nav.skipLabel, font: .body)
    }

    private var isFinishRunning: Bool {
        state.finish?.phase == 1
    }

    private func finishBanner(_ finish: OnboardingFinishResult) -> some View {
        let accentColor: Color = {
            switch finish.phase {
            case 1: theme.roleColor(.focus)
            case 2: finish.applyOutcome == 4 ? theme.roleColor(.warning) : theme.roleColor(.done)
            default: theme.roleColor(.failure)
            }
        }()
        let markState: SpineState = {
            switch finish.phase {
            case 1: .working
            case 2: finish.applyOutcome == 4 ? .waiting : .done
            default: .failed
            }
        }()
        let titleText = finish.statusText.isEmpty ? (finish.phase == 1 ? "Saving setup…" : "Setup status") : finish.statusText
        let detailText = finish.recoveryText.isEmpty && finish.phase == 3 ? header.saveError : finish.recoveryText
        let showHomeButton = finish.canOpenHome || finish.canContinueToHome
        let homeLabel = finish.canOpenHome ? "Open Home" : "Continue to Home"

        return VStack(alignment: .leading, spacing: Spacing.md) {
            HStack(alignment: .top, spacing: Spacing.md) {
                StateMark(state: markState, color: accentColor)
                    .frame(width: Typography.Step.title.rawValue, height: Typography.Step.title.rawValue)
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text(titleText)
                        .font(Typography.font(.body, weight: .semibold))
                        .foregroundStyle(accentColor)
                        .fixedSize(horizontal: false, vertical: true)
                    if !detailText.isEmpty {
                        Text(detailText)
                            .font(Typography.font(.body))
                            .foregroundStyle(theme.roleColor(.text))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !finish.restartSummary.isEmpty {
                        Text(finish.restartSummary)
                            .font(Typography.font(.small))
                            .foregroundStyle(theme.roleColor(.textMuted))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }

            if finish.canRetry || showHomeButton {
                HStack(spacing: Spacing.md) {
                    if finish.canRetry {
                        Button {
                            sendAction?(.retryFailed)
                        } label: {
                            Text("Retry failed")
                                .font(Typography.font(.body, weight: .medium))
                                .foregroundStyle(theme.roleColor(.text))
                                .padding(.horizontal, OnboardingMetrics.secondaryButtonPaddingH)
                                .frame(height: OnboardingMetrics.secondaryButtonHeight)
                                .contentShape(RoundedRectangle(cornerRadius: Radius.md))
                        }
                        .buttonStyle(.plain)
                        .pointingHandCursor(isEnabled: true)
                        .overlay(
                            RoundedRectangle(cornerRadius: Radius.md)
                                .stroke(theme.roleColor(.border), lineWidth: Spacing.pixel)
                        )
                        .onboardingFocusRing(active: keyboard.focusedControl == .retryFailed, cornerRadius: Radius.md, color: theme.roleColor(.focus))
                        .anatomyPart("onboarding.retryFailed", text: "Retry failed", font: .body)
                    }

                    if showHomeButton {
                        Button {
                            sendAction?(.openHome)
                        } label: {
                            Text(homeLabel)
                                .font(Typography.font(.body, weight: .semibold))
                                .foregroundStyle(theme.roleColor(.surfaceBar))
                                .padding(.horizontal, OnboardingMetrics.buttonPaddingH)
                                .frame(height: OnboardingMetrics.secondaryButtonHeight)
                                .background(theme.roleColor(.focus), in: RoundedRectangle(cornerRadius: Radius.md))
                                .contentShape(RoundedRectangle(cornerRadius: Radius.md))
                        }
                        .buttonStyle(.plain)
                        .pointingHandCursor(isEnabled: true)
                        .onboardingFocusRing(active: keyboard.focusedControl == .openHome, cornerRadius: Radius.md, color: theme.roleColor(.focus))
                        .anatomyPart("onboarding.openHome", text: homeLabel, font: .body)
                    }
                }
            }
        }
        .padding(.horizontal, OnboardingMetrics.stepPaddingH)
        .padding(.vertical, OnboardingMetrics.stepPaddingV)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            accentColor.opacity(OnboardingMetrics.errorFillOpacity),
            in: RoundedRectangle(cornerRadius: Radius.lg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radius.lg)
                .stroke(accentColor.opacity(OnboardingMetrics.errorBorderOpacity), lineWidth: Spacing.pixel)
        )
        .anatomyPart("onboarding.finishResult", text: titleText, font: .body)
    }

    private var saveErrorBanner: some View {
        HStack(spacing: Spacing.md) {
            StateMark(state: .failed, color: theme.roleColor(.failure))
                .frame(width: Typography.Step.title.rawValue, height: Typography.Step.title.rawValue)
            Text(header.saveError)
                .font(Typography.font(.body))
                .foregroundStyle(theme.roleColor(.failure))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, OnboardingMetrics.stepPaddingH)
        .padding(.vertical, OnboardingMetrics.stepPaddingV)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            theme.roleColor(.failure).opacity(OnboardingMetrics.errorFillOpacity),
            in: RoundedRectangle(cornerRadius: Radius.lg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radius.lg)
                .stroke(theme.roleColor(.failure).opacity(OnboardingMetrics.errorBorderOpacity), lineWidth: Spacing.pixel)
        )
        .anatomyPart("onboarding.saveError", text: header.saveError, font: .body)
    }

    private func serifItalicFont(size: CGFloat) -> Font {
        WordmarkFont.isAvailable
            ? Font.custom(WordmarkFont.postScriptName, fixedSize: size)
            : Font.system(size: size, design: .serif).italic()
    }
}

private struct OnboardingOverflowWarningsBanner: View {
    let overflowWarnings: [Wire.StatusBarSegment]
    @Binding var showOverflowWarnings: Bool
    let keyboard: OnboardingKeyboardController

    @Environment(\.themeColors) private var theme

    var body: some View {
        let count = overflowWarnings.count
        let summary = count == 1
            ? "1 status item hidden by window width"
            : "\(count) status items hidden by window width"
        let actionText = showOverflowWarnings ? "Hide" : "Show ›"

        VStack(alignment: .leading, spacing: Spacing.sm) {
            Button {
                showOverflowWarnings.toggle()
            } label: {
                HStack(spacing: Spacing.md) {
                    StateMark(state: .failed, color: theme.roleColor(.failure))
                        .frame(width: Typography.Step.body.rawValue, height: Typography.Step.body.rawValue)
                    Text(summary)
                        .font(Typography.font(.small, weight: .medium))
                        .foregroundStyle(theme.roleColor(.failure))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                    Text(actionText)
                        .font(Typography.font(.small, weight: .semibold))
                        .foregroundStyle(theme.roleColor(.text))
                        .fixedSize()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointingHandCursor(isEnabled: true)
            .id(OnboardingKeyboardController.Control.statusWarnings)
            .accessibilityIdentifier("onboarding.statusWarningsToggle")
            .accessibilityLabel("\(summary). \(showOverflowWarnings ? "Hide details" : "Show details")")
            .onboardingFocusRing(active: keyboard.focusedControl == .statusWarnings, cornerRadius: Radius.md, color: theme.roleColor(.focus))
            .anatomyPart("onboarding.statusWarningsToggle", text: actionText, font: .small)

            if showOverflowWarnings {
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    ForEach(Array(overflowWarnings.enumerated()), id: \.offset) { _, segment in
                        let detail = segment.label.isEmpty || segment.label == segment.text
                            ? segment.text
                            : "\(segment.text): \(segment.label)"
                        Text(detail)
                            .font(Typography.font(.small))
                            .foregroundStyle(theme.roleColor(.text))
                            .fixedSize(horizontal: false, vertical: true)
                            .anatomyPart("onboarding.statusWarning", text: segment.text, font: .small)
                    }
                }
                .padding(.top, Spacing.xs)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("onboarding.statusWarningsList")
            }
        }
        .padding(.horizontal, OnboardingMetrics.stepPaddingH)
        .padding(.vertical, OnboardingMetrics.stepPaddingV)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            theme.roleColor(.failure).opacity(OnboardingMetrics.errorFillOpacity),
            in: RoundedRectangle(cornerRadius: Radius.lg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radius.lg)
                .stroke(theme.roleColor(.failure).opacity(OnboardingMetrics.errorBorderOpacity), lineWidth: Spacing.pixel)
        )
    }
}

private struct OnboardingStepperView: View {
    let steps: [OnboardingStep]
    let activeIndex: Int
    var contentWidth: CGFloat = OnboardingMetrics.maxWidth
    var isFinishRunning: Bool = false
    let keyboard: OnboardingKeyboardController
    let sendAction: ViewActionHandler<OnboardingView.Action>?

    @Environment(\.themeColors) private var theme

    private var isCompactStepper: Bool {
        contentWidth < 640
    }

    var body: some View {
        HStack(spacing: Spacing.md) {
            ForEach(Array(steps.enumerated()), id: \.element.id) { index, step in
                stepCard(index: index, step: step)
            }
        }
        .frame(maxWidth: .infinity)
        .anatomyPart("onboarding.stepper")
    }

    private func stepCard(index: Int, step: OnboardingStep) -> some View {
        let isCurrent = index == activeIndex
        let isCompleted = step.completed && !isCurrent
        let showText = !isCompactStepper || isCurrent
        let cardOpacity: Double = isCurrent
            ? OnboardingMetrics.stepOpacityCurrent
            : (isCompleted ? OnboardingMetrics.stepOpacityCompleted : OnboardingMetrics.stepOpacityFuture)
        let borderColor: Color = isCurrent
            ? theme.roleColor(.focus).opacity(OnboardingMetrics.selectedBorderOpacity)
            : (isCompleted
                ? theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity)
                : theme.roleColor(.border).opacity(OnboardingMetrics.futureBorderOpacity))

        return Button {
            guard !isFinishRunning else { return }
            sendAction?(.selectStep(step.id))
        } label: {
            HStack(spacing: showText ? OnboardingMetrics.previewRowPaddingV + Spacing.hairline : 0) {
                stepBadge(index: index, isCurrent: isCurrent, isCompleted: isCompleted)

                if showText {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(step.label)
                            .font(Typography.font(.body, weight: .semibold))
                            .foregroundStyle(isCurrent || isCompleted ? theme.roleColor(.text) : theme.roleColor(.textMuted))
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if !step.subtitle.isEmpty {
                            Text(step.subtitle)
                                .font(Typography.font(.small))
                                .foregroundStyle(theme.roleColor(.textMuted))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, showText ? OnboardingMetrics.stepPaddingH : OnboardingMetrics.stepPaddingV)
            .padding(.vertical, OnboardingMetrics.stepPaddingV)
            .frame(maxWidth: showText ? .infinity : nil, alignment: showText ? .leading : .center)
            .background(theme.roleColor(.surface), in: RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius))
            .overlay(
                RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius)
                    .stroke(borderColor, lineWidth: Spacing.pixel)
            )
            .opacity(cardOpacity)
            .contentShape(RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius))
        }
        .buttonStyle(.plain)
        .disabled(isFinishRunning)
        .pointingHandCursor(isEnabled: !isFinishRunning)
        .onboardingFocusRing(active: keyboard.focusedControl == .step(step.id), cornerRadius: OnboardingMetrics.cardRadius, color: theme.roleColor(.focus))
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .anatomyPart("onboarding.step", text: step.label, font: .body)
    }

    private func stepBadge(index: Int, isCurrent: Bool, isCompleted: Bool) -> some View {
        ZStack {
            if isCompleted {
                Circle()
                    .fill(theme.roleColor(.done))
                Image(systemName: "checkmark")
                    .font(Typography.font(.caption, weight: .bold))
                    .foregroundStyle(theme.roleColor(.surfaceBar))
            } else if isCurrent {
                Circle()
                    .fill(theme.roleColor(.focus))
                Text(verbatim: "\(index + 1)")
                    .font(Typography.font(.small, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.surfaceBar))
            } else {
                Circle()
                    .fill(theme.roleColor(.surfaceBar))
                Text(verbatim: "\(index + 1)")
                    .font(Typography.font(.small, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.textMuted))
            }
        }
        .frame(width: OnboardingMetrics.stepCircleSize, height: OnboardingMetrics.stepCircleSize)
    }
}

// MARK: - Step 1: Keys

private struct OnboardingKeysStepView: View {
    let keys: OnboardingKeysSection
    let contentWidth: CGFloat
    let isNarrow: Bool
    @Binding var hoveredChoiceID: UInt8?
    let keyboard: OnboardingKeyboardController
    let sendAction: ViewActionHandler<OnboardingView.Action>?

    @Environment(\.themeColors) private var theme

    var body: some View {
        if isNarrow {
            VStack(alignment: .leading, spacing: OnboardingMetrics.columnGap) {
                formColumn
                previewCard
            }
        } else {
            let usable = max(0, contentWidth - OnboardingMetrics.columnGap)
            let ratioSum = OnboardingMetrics.columnLeadingRatio + OnboardingMetrics.columnTrailingRatio
            let leftWidth = floor(usable * (OnboardingMetrics.columnLeadingRatio / ratioSum))
            let rightWidth = max(0, usable - leftWidth)

            HStack(alignment: .top, spacing: OnboardingMetrics.columnGap) {
                formColumn
                    .frame(width: leftWidth, alignment: .topLeading)
                previewCard
                    .frame(width: rightWidth, alignment: .topLeading)
            }
        }
    }

    private var formColumn: some View {
        VStack(alignment: .leading, spacing: OnboardingMetrics.sectionGap) {
            VStack(alignment: .leading, spacing: Spacing.hairline) {
                Text("How do you like to edit?")
                    .font(Typography.font(.heading, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.text))
                Text("Minga is keyboard-first either way. Every action also has a click, and every click teaches its key.")
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: OnboardingMetrics.optionListGap) {
                ForEach(Array(keys.options.enumerated()), id: \.element.id) { _, option in
                    choiceCard(option)
                }
            }
        }
        .anatomyPart("onboarding.keysForm")
    }

    private func choiceCard(_ option: OnboardingEditingModelOption) -> some View {
        let isHovered = hoveredChoiceID == option.id
        let opacity: Double = option.selected || isHovered ? 1.0 : OnboardingMetrics.choiceOpacityUnselected
        let fill: Color = option.selected
            ? theme.roleColor(.focus).opacity(OnboardingMetrics.selectedFillOpacity)
            : theme.roleColor(.surface)
        let borderColor: Color = option.selected
            ? theme.roleColor(.focus).opacity(OnboardingMetrics.choiceSelectedBorderOpacity)
            : theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity)

        return Button {
            sendAction?(.setEditingModel(option.id))
        } label: {
            VStack(alignment: .leading, spacing: OnboardingMetrics.optionListGap) {
                HStack(spacing: Spacing.md) {
                    OnboardingRadioDot(selected: option.selected)
                    Text(option.title)
                        .font(Typography.font(.title, weight: .semibold))
                        .foregroundStyle(theme.roleColor(.text))
                        .lineLimit(1)

                    Spacer(minLength: 0)

                    if !option.badge.isEmpty {
                        Text(option.badge)
                            .font(Typography.font(.small, weight: .medium))
                            .foregroundStyle(option.selected ? theme.roleColor(.focus) : theme.roleColor(.textMuted))
                            .padding(.horizontal, OnboardingMetrics.badgePaddingH)
                            .frame(height: OnboardingMetrics.badgeHeight)
                            .background(
                                option.selected
                                    ? theme.roleColor(.focus).opacity(OnboardingMetrics.badgeFillOpacity)
                                    : theme.roleColor(.text).opacity(OnboardingMetrics.tagFillOpacity),
                                in: Capsule()
                            )
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }

                Text(option.description)
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .fixedSize(horizontal: false, vertical: true)

                if !option.hints.isEmpty {
                    HomeWrapFlowLayout(horizontalSpacing: OnboardingMetrics.hintGroupGap, verticalSpacing: Spacing.xs) {
                        ForEach(Array(option.hints.enumerated()), id: \.offset) { _, hint in
                            HStack(spacing: Spacing.sm) {
                                OnboardingShortcutLabel(
                                    chord: hint.key,
                                    color: option.selected ? theme.roleColor(.focus) : theme.roleColor(.text)
                                )
                                Text(hint.label)
                                    .font(Typography.font(.small))
                                    .foregroundStyle(theme.roleColor(.textMuted))
                            }
                            .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                }
            }
            .padding(OnboardingMetrics.cardPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(fill, in: RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius))
            .overlay(
                RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius)
                    .stroke(borderColor, lineWidth: Spacing.pixel)
            )
            .shadow(
                color: option.selected && !theme.isLightSurface
                    ? theme.roleColor(.surfaceBar).opacity(OnboardingMetrics.shadowOpacity * 2)
                    : Color.clear,
                radius: OnboardingMetrics.shadowRadius,
                x: 0,
                y: OnboardingMetrics.shadowYOffset
            )
            .opacity(opacity)
            .contentShape(RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                hoveredChoiceID = option.id
            } else if hoveredChoiceID == option.id {
                hoveredChoiceID = nil
            }
        }
        .pointingHandCursor(isEnabled: true)
        .id(OnboardingKeyboardController.Control.editingModel(option.id))
        .onboardingFocusRing(active: keyboard.focusedControl == .editingModel(option.id), cornerRadius: OnboardingMetrics.cardRadius, color: theme.roleColor(.focus))
        .accessibilityAddTraits(option.selected ? .isSelected : [])
        .anatomyPart("onboarding.choiceCard", text: option.title, font: .title)
    }

    private var previewCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Spacing.md) {
                Text(keys.previewTitle)
                    .font(Typography.font(.body, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.text))
                Spacer(minLength: 0)
                if !keys.previewBadge.isEmpty {
                    Text(keys.previewBadge)
                        .font(Typography.font(.caption, weight: .bold))
                        .foregroundStyle(theme.roleColor(.focus))
                        .padding(.horizontal, OnboardingMetrics.tagPaddingH)
                        .padding(.vertical, OnboardingMetrics.tagPaddingV)
                        .background(
                            theme.roleColor(.focus).opacity(OnboardingMetrics.badgeFillOpacity),
                            in: RoundedRectangle(cornerRadius: Radius.sm)
                        )
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, OnboardingMetrics.previewHeaderPaddingH)
            .frame(height: OnboardingMetrics.headerHeight)
            .background(theme.roleColor(.surfaceBar))
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(theme.roleColor(.border).opacity(OnboardingMetrics.subtleBorderOpacity))
                    .frame(height: Spacing.pixel)
            }
            .anatomyPart("onboarding.previewHeader", text: keys.previewTitle, font: .body)

            VStack(alignment: .leading, spacing: OnboardingMetrics.previewRowGap) {
                ForEach(Array(keys.previewRows.enumerated()), id: \.offset) { _, row in
                    HStack(spacing: OnboardingMetrics.optionListGap) {
                        Text(row.description)
                            .font(Typography.font(.body))
                            .foregroundStyle(theme.roleColor(.text))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if !row.key.isEmpty {
                            OnboardingShortcutLabel(chord: row.key, color: theme.roleColor(.focus))
                        }
                    }
                    .padding(.horizontal, OnboardingMetrics.previewRowPaddingH)
                    .padding(.vertical, OnboardingMetrics.previewRowPaddingV)
                    .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.lg))
                    .overlay(
                        RoundedRectangle(cornerRadius: Radius.lg)
                            .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.rowBorderOpacity), lineWidth: Spacing.pixel)
                    )
                }

                if !keys.paletteItems.isEmpty {
                    palettePreviewBox
                        .padding(.top, Spacing.xs)
                }
            }
            .padding(OnboardingMetrics.previewBodyPadding)
        }
        .background(theme.roleColor(.surface))
        .clipShape(RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius))
        .overlay(
            RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius)
                .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.cardBorderOpacity), lineWidth: Spacing.pixel)
        )
        .anatomyPart("onboarding.keysPreview")
    }

    private var palettePreviewBox: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            HStack(spacing: Spacing.md) {
                Text(OnboardingView.formattedPaletteTitle(keys.paletteTitle))
                    .font(Typography.font(.small, weight: .bold))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .lineLimit(1)
                Spacer(minLength: 0)
                if !keys.paletteCrumb.isEmpty {
                    Text(keys.paletteCrumb)
                        .font(Typography.font(.small))
                        .foregroundStyle(theme.roleColor(.group))
                        .lineLimit(1)
                }
            }

            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: OnboardingMetrics.paletteGridGap),
                    GridItem(.flexible(), spacing: OnboardingMetrics.paletteGridGap),
                ],
                spacing: OnboardingMetrics.paletteGridGap
            ) {
                ForEach(Array(keys.paletteItems.enumerated()), id: \.offset) { _, item in
                    HStack(spacing: Spacing.md) {
                        Text(item.label)
                            .font(Typography.font(.body))
                            .foregroundStyle(item.muted ? theme.roleColor(.group) : theme.roleColor(.text))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 0)
                        if !item.key.isEmpty {
                            OnboardingShortcutLabel(chord: item.key, color: theme.roleColor(.focus))
                        }
                    }
                    .padding(.horizontal, OnboardingMetrics.paletteItemPaddingH)
                    .padding(.vertical, OnboardingMetrics.paletteItemPaddingV)
                    .background(theme.roleColor(.surface), in: RoundedRectangle(cornerRadius: Radius.md))
                    .overlay(
                        RoundedRectangle(cornerRadius: Radius.md)
                            .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.rowBorderOpacity), lineWidth: Spacing.pixel)
                    )
                }
            }
        }
        .padding(Spacing.lg)
        .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.lg))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.lg)
                .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.subtleBorderOpacity), lineWidth: Spacing.pixel)
        )
    }
}

// MARK: - Step 2: Appearance

private struct OnboardingAppearanceStepView: View {
    let appearance: OnboardingAppearanceSection
    let configPreviewLines: [OnboardingConfigPreviewLine]
    let contentWidth: CGFloat
    let isNarrow: Bool
    @Binding var hoveredThemeID: String?
    let keyboard: OnboardingKeyboardController
    let sendAction: ViewActionHandler<OnboardingView.Action>?
    var onCustomFontAppear: (() -> Void)? = nil

    @Environment(\.themeColors) private var theme

    var body: some View {
        let layout = isNarrow
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: OnboardingMetrics.columnGap))
            : AnyLayout(HStackLayout(alignment: .top, spacing: OnboardingMetrics.columnGap))
        let usable = max(0, contentWidth - OnboardingMetrics.columnGap)
        let ratioSum = OnboardingMetrics.appearanceColumnLeadingRatio + OnboardingMetrics.columnTrailingRatio
        let leftWidth = isNarrow ? contentWidth : floor(usable * (OnboardingMetrics.appearanceColumnLeadingRatio / ratioSum))
        let rightWidth = isNarrow ? contentWidth : max(0, usable - leftWidth)

        layout {
            formColumn
                .frame(width: leftWidth, alignment: .topLeading)
            previewColumn(width: rightWidth)
                .frame(width: rightWidth, alignment: .topLeading)
        }
    }

    private var formColumn: some View {
        VStack(alignment: .leading, spacing: OnboardingMetrics.sectionGap) {
            VStack(alignment: .leading, spacing: Spacing.hairline) {
                Text("Choose your theme and editor font")
                    .font(Typography.font(.heading, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.text))
                Text("Every color maps to a semantic role, and font choices pull from monospace families installed on your machine.")
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: OnboardingMetrics.optionListGap) {
                ForEach(appearance.themeOptions, id: \.id) { option in
                    themeCard(option)
                }
            }

            OnboardingFontCard(
                appearance: appearance,
                keyboard: keyboard,
                sendAction: sendAction,
                onCustomFontAppear: onCustomFontAppear
            )
        }
        .anatomyPart("onboarding.appearanceForm")
    }

    private func themeCard(_ option: OnboardingThemeOption) -> some View {
        let isHovered = hoveredThemeID == option.id
        let opacity: Double = option.selected || isHovered ? 1.0 : OnboardingMetrics.themeOpacityUnselected
        let fill: Color = option.selected
            ? theme.roleColor(.focus).opacity(OnboardingMetrics.selectedFillOpacity)
            : theme.roleColor(.surface)
        let borderColor: Color = option.selected
            ? theme.roleColor(.focus).opacity(OnboardingMetrics.selectedBorderOpacity)
            : theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity)
        let swatches = ThemeColors.onboardingSwatches(for: option.id)

        return Button {
            keyboard.selectTheme(option.id, appearance: appearance)
        } label: {
            HStack(spacing: Spacing.lg) {
                OnboardingRadioDot(selected: option.selected)

                VStack(alignment: .leading, spacing: 0) {
                    Text(option.label)
                        .font(Typography.font(.emphasis, weight: .semibold))
                        .foregroundStyle(theme.roleColor(.text))
                        .lineLimit(1)
                    if !option.description.isEmpty {
                        Text(option.description)
                            .font(Typography.font(.body))
                            .foregroundStyle(theme.roleColor(.textMuted))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if !swatches.isEmpty {
                    HStack(spacing: Spacing.sm) {
                        ForEach(Array(swatches.enumerated()), id: \.offset) { _, swatch in
                            Circle()
                                .fill(swatch)
                                .overlay(
                                    Circle()
                                        .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.swatchBorderOpacity), lineWidth: Spacing.pixel)
                                )
                                .frame(width: OnboardingMetrics.swatchSize, height: OnboardingMetrics.swatchSize)
                        }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, OnboardingMetrics.themeCardPaddingH)
            .padding(.vertical, OnboardingMetrics.themeCardPaddingV)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(fill, in: RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius))
            .overlay(
                RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius)
                    .stroke(borderColor, lineWidth: Spacing.pixel)
            )
            .opacity(opacity)
            .contentShape(RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                hoveredThemeID = option.id
            } else if hoveredThemeID == option.id {
                hoveredThemeID = nil
            }
        }
        .pointingHandCursor(isEnabled: true)
        .id(OnboardingKeyboardController.Control.theme(option.id))
        .onboardingFocusRing(active: keyboard.focusedControl == .theme(option.id), cornerRadius: OnboardingMetrics.cardRadius, color: theme.roleColor(.focus))
        .accessibilityAddTraits(option.selected ? .isSelected : [])
        .anatomyPart("onboarding.themeCard", text: option.label, font: .emphasis)
    }

    private func previewColumn(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: Spacing.lg) {
            OnboardingCodeSampleCard(appearance: appearance, viewportWidth: width)

            Text("Minga bundles \(OnboardingView.nerdFontFamily) for file and git icons, so any coding font works without patching. Terminal users can install a Nerd Font at nerdfonts.com.")
                .font(Typography.font(.small))
                .foregroundStyle(theme.roleColor(.textMuted))
                .fixedSize(horizontal: false, vertical: true)

            if configPreviewLines.count > 1 {
                OnboardingConfigPreviewCard(lines: configPreviewLines, keyboard: keyboard, sendAction: sendAction)
            }
        }
        .anatomyPart("onboarding.appearancePreview")
    }
}

struct OnboardingFontCard: View {
    let appearance: OnboardingAppearanceSection
    let keyboard: OnboardingKeyboardController
    let sendAction: ViewActionHandler<OnboardingView.Action>?
    var onCustomFontAppear: (() -> Void)? = nil

    @Environment(\.themeColors) private var theme
    @State private var customFontDraft: String = ""
    @State private var fontSizeDraft: String = ""
    @State private var fontSizeDraftDirty: Bool = false
    @State private var isCustomFontEditing: Bool = false
    @State private var isFontSizeEditing: Bool = false
    @State private var menuAnchor = OnboardingFontMenuBox()

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.lg) {
            headerRow
            controlsRow
            if appearance.customFontSelected {
                customFontRow
            }
        }
        .padding(OnboardingMetrics.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.roleColor(.surface), in: RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius))
        .overlay(
            RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius)
                .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.cardBorderOpacity), lineWidth: Spacing.pixel)
        )
        .onAppear {
            customFontDraft = appearance.customFontText
            fontSizeDraft = "\(appearance.fontSize)"
            fontSizeDraftDirty = false
            keyboard.openFontMenu = { [menuAnchor] in
                menuAnchor.popUp()
            }
        }
        .onDisappear {
            keyboard.openFontMenu = nil
        }
        .onChange(of: appearance.customFontText) { _, newValue in
            if !isCustomFontEditing && customFontDraft != newValue {
                customFontDraft = newValue
            }
        }
        .onChange(of: appearance.fontSize) { _, newSize in
            if !isFontSizeEditing {
                fontSizeDraft = "\(newSize)"
                fontSizeDraftDirty = false
            }
        }
        .anatomyPart("onboarding.fontCard")
    }

    private var headerRow: some View {
        HStack(alignment: .top, spacing: Spacing.lg) {
            VStack(alignment: .leading, spacing: Spacing.hairline) {
                Text("Editor font")
                    .font(Typography.font(.emphasis, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.text))

                if appearance.fontZoomHint.isEmpty {
                    Text("Detected monospace fonts")
                        .font(Typography.font(.small))
                        .foregroundStyle(theme.roleColor(.textMuted))
                } else {
                    Text("Detected monospace fonts · \(appearance.fontZoomHint)")
                        .font(Typography.font(.small))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .anatomyPart("onboarding.fontZoomHint", text: appearance.fontZoomHint, font: .small)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            ligaturesCheckbox
        }
    }

    private var ligaturesCheckbox: some View {
        Button {
            sendAction?(.setFontLigatures(!appearance.fontLigatures))
        } label: {
            HStack(spacing: Spacing.sm) {
                ZStack {
                    RoundedRectangle(cornerRadius: Radius.sm)
                        .fill(appearance.fontLigatures ? theme.roleColor(.focus) : theme.roleColor(.surfaceBar))
                    RoundedRectangle(cornerRadius: Radius.sm)
                        .stroke(
                            appearance.fontLigatures
                                ? theme.roleColor(.focus)
                                : theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity),
                            lineWidth: Spacing.pixel
                        )
                    if appearance.fontLigatures {
                        Image(systemName: "checkmark")
                            .font(Typography.font(.caption, weight: .bold))
                            .foregroundStyle(theme.roleColor(.surfaceBar))
                    }
                }
                .frame(width: OnboardingMetrics.checkboxSize, height: OnboardingMetrics.checkboxSize)

                Text("Ligatures")
                    .font(Typography.font(.body, weight: .medium))
                    .foregroundStyle(theme.roleColor(.text))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointingHandCursor(isEnabled: true)
        .id(OnboardingKeyboardController.Control.ligatures)
        .onboardingFocusRing(active: keyboard.focusedControl == .ligatures, cornerRadius: Radius.sm, color: theme.roleColor(.focus))
        .accessibilityLabel("Ligatures")
        .accessibilityValue(appearance.fontLigatures ? "On" : "Off")
        .accessibilityAddTraits(appearance.fontLigatures ? .isSelected : [])
    }

    private var controlsRow: some View {
        HStack(spacing: Spacing.md) {
            fontDropdown
            fontSizeStepper
        }
    }

    private var fontDropdown: some View {
        let menuItems = buildFontMenuItems()
        return Button {
            keyboard.focusedControl = .fontPicker
            menuAnchor.popUp()
        } label: {
            HStack(spacing: Spacing.md) {
                Text(selectedFontDropdownLabel)
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.roleColor(.text))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down")
                    .font(Typography.font(.micro, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, Spacing.md + Spacing.hairline)
            .frame(maxWidth: .infinity)
            .frame(height: OnboardingMetrics.segmentedHeight)
            .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.md))
            .overlay(
                RoundedRectangle(cornerRadius: Radius.md)
                    .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity), lineWidth: Spacing.pixel)
            )
            .contentShape(RoundedRectangle(cornerRadius: Radius.md))
        }
        .buttonStyle(.plain)
        .background {
            OnboardingFontMenuAnchor(box: menuAnchor, items: menuItems)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity)
        .id(OnboardingKeyboardController.Control.fontPicker)
        .onboardingFocusRing(active: keyboard.focusedControl == .fontPicker, cornerRadius: Radius.md, color: theme.roleColor(.focus))
        .pointingHandCursor(isEnabled: true)
        .accessibilityLabel("Editor font")
        .accessibilityValue(selectedFontDropdownLabel)
        .accessibilityIdentifier("onboarding.fontPicker")
    }

    static func selectableFontOptions(for appearance: OnboardingAppearanceSection) -> [OnboardingFontOption] {
        appearance.fontOptions.filter(\.installed)
    }

    private func buildFontMenuItems() -> [OnboardingFontMenuItem] {
        var items = Self.selectableFontOptions(for: appearance).map { option in
            OnboardingFontMenuItem(
                title: fontOptionLabel(option),
                selected: option.selected,
                isDivider: false
            ) { [keyboard, appearance] in
                keyboard.selectFontFamily(option.name, appearance: appearance)
            }
        }
        items.append(OnboardingFontMenuItem(title: "", selected: false, isDivider: true, action: {}))
        items.append(OnboardingFontMenuItem(
            title: "Custom font…",
            selected: appearance.customFontSelected,
            isDivider: false
        ) { [keyboard, appearance] in
            keyboard.selectCustomFont(appearance: appearance)
        })
        return items
    }

    static func dropdownLabel(for appearance: OnboardingAppearanceSection) -> String {
        if appearance.customFontSelected {
            return "Custom font…"
        }
        return appearance.fontFamily.isEmpty ? "monospace" : appearance.fontFamily
    }

    private var selectedFontDropdownLabel: String {
        Self.dropdownLabel(for: appearance)
    }

    private func fontOptionLabel(_ option: OnboardingFontOption) -> String {
        if option.bundled && option.installed {
            return "\(option.name) (Bundled)"
        }
        return option.name
    }

    private var fontSizeStepper: some View {
        let canDecrease = Int(appearance.fontSize) > OnboardingView.minFontSize
        let canIncrease = Int(appearance.fontSize) < OnboardingView.maxFontSize

        return HStack(spacing: 0) {
            Button {
                keyboard.stepFontSize(delta: -1)
                fontSizeDraft = "\(appearance.fontSize)"
                fontSizeDraftDirty = false
                isFontSizeEditing = false
            } label: {
                Text(verbatim: "−")
                    .font(Typography.font(.emphasis, weight: .medium))
                    .foregroundStyle(canDecrease ? theme.roleColor(.text) : theme.roleColor(.textMuted))
                    .frame(width: OnboardingMetrics.stepperButtonWidth, height: OnboardingMetrics.segmentedHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canDecrease)
            .pointingHandCursor(isEnabled: canDecrease)
            .id(OnboardingKeyboardController.Control.fontSizeDecrease)
            .onboardingFocusRing(active: keyboard.focusedControl == .fontSizeDecrease, cornerRadius: Radius.sm, color: theme.roleColor(.focus))
            .accessibilityLabel("Decrease font size")

            Rectangle()
                .fill(theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity))
                .frame(width: Spacing.pixel, height: OnboardingMetrics.segmentedHeight)

            HStack(alignment: .center, spacing: Spacing.xs) {
                OnboardingTextField(
                    text: Binding(
                        get: { isFontSizeEditing ? fontSizeDraft : "\(appearance.fontSize)" },
                        set: { fontSizeDraft = $0 }
                    ),
                    placeholder: "",
                    font: NSFont.monospacedSystemFont(ofSize: Typography.Step.body.rawValue, weight: .medium),
                    textColor: NSColor(theme.roleColor(.text)),
                    placeholderColor: NSColor(theme.roleColor(.textMuted)),
                    alignment: .right,
                    wantsFocus: keyboard.focusedControl == .fontSizeField,
                    focusRequestID: keyboard.fontSizeFocusRequestID,
                    accessibilityLabel: "Font size",
                    accessibilityIdentifier: "onboarding.fontSize",
                    onFocusChange: { editing in
                        if editing {
                            if !fontSizeDraftDirty {
                                fontSizeDraft = "\(appearance.fontSize)"
                            }
                            isFontSizeEditing = true
                            keyboard.focusedControl = .fontSizeField
                        } else {
                            if fontSizeDraftDirty {
                                commitFontSizeDraft()
                                fontSizeDraftDirty = false
                            }
                            isFontSizeEditing = false
                        }
                    },
                    onTextChange: { _ in
                        fontSizeDraftDirty = true
                    },
                    onSubmit: {
                        if fontSizeDraftDirty {
                            commitFontSizeDraft()
                            fontSizeDraftDirty = false
                        }
                        isFontSizeEditing = false
                        keyboard.focusedControl = nil
                    },
                    onCancel: {
                        fontSizeDraft = "\(appearance.fontSize)"
                        fontSizeDraftDirty = false
                        isFontSizeEditing = false
                        keyboard.focusedControl = nil
                    },
                    onTab: { backward in
                        if fontSizeDraftDirty {
                            commitFontSizeDraft()
                            fontSizeDraftDirty = false
                        }
                        isFontSizeEditing = false
                        keyboard.advanceFocus(backward: backward)
                    }
                )
                .frame(width: OnboardingMetrics.stepperValueWidth, height: Typography.Step.heading.rawValue)

                Text(verbatim: "pt")
                    .font(Typography.font(.small))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .accessibilityHidden(true)
            }
            .frame(width: OnboardingMetrics.stepperFieldWidth, height: OnboardingMetrics.segmentedHeight)
            .background(theme.roleColor(.surface))
            .id(OnboardingKeyboardController.Control.fontSizeField)
            .onboardingFocusRing(active: keyboard.focusedControl == .fontSizeField, cornerRadius: Radius.sm, color: theme.roleColor(.focus))

            Rectangle()
                .fill(theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity))
                .frame(width: Spacing.pixel, height: OnboardingMetrics.segmentedHeight)

            Button {
                keyboard.stepFontSize(delta: 1)
                fontSizeDraft = "\(appearance.fontSize)"
                fontSizeDraftDirty = false
                isFontSizeEditing = false
            } label: {
                Text(verbatim: "+")
                    .font(Typography.font(.emphasis, weight: .medium))
                    .foregroundStyle(canIncrease ? theme.roleColor(.text) : theme.roleColor(.textMuted))
                    .frame(width: OnboardingMetrics.stepperButtonWidth, height: OnboardingMetrics.segmentedHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canIncrease)
            .pointingHandCursor(isEnabled: canIncrease)
            .id(OnboardingKeyboardController.Control.fontSizeIncrease)
            .onboardingFocusRing(active: keyboard.focusedControl == .fontSizeIncrease, cornerRadius: Radius.sm, color: theme.roleColor(.focus))
            .accessibilityLabel("Increase font size")
        }
        .background(theme.roleColor(.surfaceBar))
        .clipShape(RoundedRectangle(cornerRadius: Radius.md))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.md)
                .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity), lineWidth: Spacing.pixel)
        )
        .fixedSize(horizontal: true, vertical: false)
        .anatomyPart("onboarding.fontStepper")
    }

    private func commitFontSizeDraft() {
        let trimmed = fontSizeDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = Int(trimmed) else {
            fontSizeDraft = "\(appearance.fontSize)"
            return
        }
        let clamped = min(OnboardingView.maxFontSize, max(OnboardingView.minFontSize, parsed))
        fontSizeDraft = "\(appearance.fontSize)"
        keyboard.selectFontSize(clamped)
    }

    private var customFontRow: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            OnboardingTextField(
                text: $customFontDraft,
                placeholder: "Enter installed font family name…",
                font: NSFont.monospacedSystemFont(ofSize: Typography.Step.body.rawValue, weight: .regular),
                textColor: NSColor(theme.roleColor(.text)),
                placeholderColor: NSColor(theme.roleColor(.textMuted)),
                alignment: .left,
                wantsFocus: appearance.customFontFocused || keyboard.focusedControl == .customFontField,
                focusRequestID: keyboard.customFontFocusRequestID,
                accessibilityLabel: "Custom font family",
                accessibilityIdentifier: "onboarding.customFont",
                onFocusChange: { editing in
                    isCustomFontEditing = editing
                    if editing {
                        keyboard.focusedControl = .customFontField
                    }
                    sendAction?(.customFontFocus(editing))
                },
                onTextChange: { newValue in
                    sendAction?(.customFontChange(newValue))
                },
                onSubmit: {
                    sendAction?(.customFontChange(customFontDraft))
                    isCustomFontEditing = false
                    keyboard.focusedControl = nil
                    sendAction?(.customFontFocus(false))
                },
                onCancel: {
                    isCustomFontEditing = false
                    keyboard.focusedControl = nil
                    sendAction?(.customFontFocus(false))
                },
                onTab: { backward in
                    sendAction?(.customFontChange(customFontDraft))
                    isCustomFontEditing = false
                    sendAction?(.customFontFocus(false))
                    keyboard.advanceFocus(backward: backward)
                }
            )
            .frame(height: Typography.Step.heading.rawValue)
            .padding(.horizontal, Spacing.md + Spacing.hairline)
            .frame(height: OnboardingMetrics.segmentedHeight)
            .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.md))
            .overlay(
                RoundedRectangle(cornerRadius: Radius.md)
                    .stroke(
                        appearance.customFontFocused || isCustomFontEditing || keyboard.focusedControl == .customFontField
                            ? theme.roleColor(.focus).opacity(OnboardingMetrics.selectedBorderOpacity)
                            : theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity),
                        lineWidth: Spacing.pixel
                    )
            )
            .id(OnboardingKeyboardController.Control.customFontField)
            .onboardingFocusRing(active: keyboard.focusedControl == .customFontField, cornerRadius: Radius.md, color: theme.roleColor(.focus))
            .onAppear {
                onCustomFontAppear?()
            }

            if !appearance.customFontStatusText.isEmpty {
                Text(appearance.customFontStatusText)
                    .font(Typography.font(.small))
                    .foregroundStyle(
                        appearance.customFontStatus == 1
                            ? theme.roleColor(.done)
                            : theme.roleColor(.textMuted)
                    )
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct OnboardingFontMenuItem {
    let title: String
    let selected: Bool
    let isDivider: Bool
    let action: @MainActor () -> Void
}

@MainActor
final class OnboardingFontMenuBox {
    weak var anchorView: NSView?
    var items: [OnboardingFontMenuItem] = []
    private var targets: [MenuItemTarget] = []

    func popUp() {
        guard let view = anchorView, view.window != nil else { return }
        let menu = NSMenu()
        targets = []
        for entry in items {
            if entry.isDivider {
                menu.addItem(.separator())
                continue
            }
            let target = MenuItemTarget(action: entry.action)
            targets.append(target)
            let item = NSMenuItem(title: entry.title, action: #selector(MenuItemTarget.invoke), keyEquivalent: "")
            item.target = target
            item.state = entry.selected ? .on : .off
            menu.addItem(item)
        }
        // Non-flipped AppKit view: y=0 is the bottom edge, so -Spacing.hairline places the menu below the button.
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -Spacing.hairline), in: view)
    }

    @MainActor
    private final class MenuItemTarget: NSObject {
        let handler: @MainActor () -> Void

        init(action: @escaping @MainActor () -> Void) {
            self.handler = action
        }

        @objc func invoke() {
            handler()
        }
    }
}

private struct OnboardingFontMenuAnchor: NSViewRepresentable {
    let box: OnboardingFontMenuBox
    let items: [OnboardingFontMenuItem]

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        box.anchorView = view
        box.items = items
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        box.anchorView = view
        box.items = items
    }

    static func dismantleNSView(_ view: NSView, coordinator: ()) {
        // Box holds only a weak reference to `view`.
    }
}

/// Native single-line AppKit text input registered with `EditorFocusPolicy`,
/// keeping AppKit responder ownership centralized with no SwiftUI focus writers.
struct OnboardingTextField: NSViewRepresentable {
    @Environment(\.editorFocusPolicy) private var focusPolicy
    @Binding var text: String
    let placeholder: String
    let font: NSFont
    let textColor: NSColor
    let placeholderColor: NSColor
    let alignment: NSTextAlignment
    let wantsFocus: Bool
    var focusRequestID: Int = 0
    var isEnabled: Bool = true
    var blurRequestID: Int = 0
    var accessibilityLabel: String = ""
    var accessibilityIdentifier: String = ""
    var onFocusChange: ((Bool) -> Void)?
    var onTextChange: ((String) -> Void)?
    var onSubmit: (() -> Void)?
    var onCancel: (() -> Void)?
    var onTab: ((Bool) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(
            text: $text,
            onFocusChange: onFocusChange,
            onTextChange: onTextChange,
            onSubmit: onSubmit,
            onCancel: onCancel,
            onTab: onTab
        )
    }

    func makeNSView(context: Context) -> OnboardingNSTextField {
        let field = OnboardingNSTextField()
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.isSelectable = true
        field.isEditable = true
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = context.coordinator
        field.focusCoordinator = context.coordinator
        context.coordinator.applyAccessibility(
            to: field,
            label: accessibilityLabel,
            identifier: accessibilityIdentifier
        )
        context.coordinator.applyStyleIfNeeded(
            to: field,
            placeholder: placeholder,
            font: font,
            textColor: textColor,
            placeholderColor: placeholderColor,
            alignment: alignment
        )
        field.stringValue = text
        context.coordinator.seedLastSentText(text)
        context.coordinator.reconcileEnabledState(field: field, isEnabled: isEnabled)
        context.coordinator.reconcileBlurRequest(field: field, blurRequestID: blurRequestID)
        context.coordinator.reconcileFocusPolicy(focusPolicy, field: field, wantsFocus: isEnabled && wantsFocus, focusRequestID: focusRequestID)
        return field
    }

    func updateNSView(_ field: OnboardingNSTextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.text = $text
        coordinator.onFocusChange = onFocusChange
        coordinator.onTextChange = onTextChange
        coordinator.onSubmit = onSubmit
        coordinator.onCancel = onCancel
        coordinator.onTab = onTab
        coordinator.applyAccessibility(
            to: field,
            label: accessibilityLabel,
            identifier: accessibilityIdentifier
        )
        coordinator.applyStyleIfNeeded(
            to: field,
            placeholder: placeholder,
            font: font,
            textColor: textColor,
            placeholderColor: placeholderColor,
            alignment: alignment
        )
        coordinator.reconcileEnabledState(field: field, isEnabled: isEnabled)
        coordinator.reconcileBlurRequest(field: field, blurRequestID: blurRequestID)
        coordinator.reconcileTextIfIdle(field: field, nextText: text)
        coordinator.reconcileFocusPolicy(focusPolicy, field: field, wantsFocus: isEnabled && wantsFocus, focusRequestID: focusRequestID)
    }

    static func dismantleNSView(_ field: OnboardingNSTextField, coordinator: Coordinator) {
        let wasEditing = coordinator.isEditing || field.currentEditor() != nil
        coordinator.retire()
        coordinator.focusPolicy?.unregisterLocalTextField(field)
        if wasEditing {
            field.window?.endEditing(for: field)
            coordinator.focusPolicy?.nativeTextEditingDidEnd()
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var text: Binding<String>
        var onFocusChange: ((Bool) -> Void)?
        var onTextChange: ((String) -> Void)?
        var onSubmit: (() -> Void)?
        var onCancel: (() -> Void)?
        var onTab: ((Bool) -> Void)?
        weak var focusPolicy: (any EditorFocusControlling)?
        private(set) var isEditing = false
        private(set) var lastSentText: String?
        private var lastWantsFocus = false
        private var lastFocusRequestID = 0
        private var lastBlurRequestID = 0
        private var retired = false
        private var suppressEndEditingCallbacks = false
        private var appliedPlaceholder: String?
        private var appliedFont: NSFont?
        private var appliedTextColor: NSColor?
        private var appliedPlaceholderColor: NSColor?
        private var appliedAlignment: NSTextAlignment?
        private var appliedAccessibilityLabel: String?
        private var appliedAccessibilityIdentifier: String?

        init(
            text: Binding<String>,
            onFocusChange: ((Bool) -> Void)?,
            onTextChange: ((String) -> Void)?,
            onSubmit: (() -> Void)?,
            onCancel: (() -> Void)?,
            onTab: ((Bool) -> Void)? = nil
        ) {
            self.text = text
            self.onFocusChange = onFocusChange
            self.onTextChange = onTextChange
            self.onSubmit = onSubmit
            self.onCancel = onCancel
            self.onTab = onTab
        }

        func seedLastSentText(_ value: String) {
            lastSentText = value
        }

        func retire() {
            retired = true
            isEditing = false
        }

        func applyAccessibility(to field: NSTextField, label: String, identifier: String) {
            if appliedAccessibilityLabel != label {
                field.setAccessibilityLabel(label.isEmpty ? nil : label)
                appliedAccessibilityLabel = label
            }
            if appliedAccessibilityIdentifier != identifier {
                field.setAccessibilityIdentifier(identifier)
                appliedAccessibilityIdentifier = identifier
            }
        }

        func reconcileFocusPolicy(_ policy: (any EditorFocusControlling)?, field: NSTextField, wantsFocus: Bool, focusRequestID: Int = 0) {
            let explicitRefocus = wantsFocus && focusRequestID != lastFocusRequestID
            guard focusPolicy !== policy || lastWantsFocus != wantsFocus || explicitRefocus else { return }
            if focusPolicy !== policy {
                focusPolicy?.unregisterLocalTextField(field)
                focusPolicy = policy
            }
            lastWantsFocus = wantsFocus
            lastFocusRequestID = focusRequestID
            policy?.registerLocalTextField(field, wantsFocus: wantsFocus)
        }

        func applyStyleIfNeeded(
            to field: NSTextField,
            placeholder: String,
            font: NSFont,
            textColor: NSColor,
            placeholderColor: NSColor,
            alignment: NSTextAlignment
        ) {
            let fontChanged = appliedFont != font
            if fontChanged {
                field.font = font
                appliedFont = font
            }
            if appliedTextColor != textColor {
                field.textColor = textColor
                appliedTextColor = textColor
            }
            if appliedAlignment != alignment {
                field.alignment = alignment
                appliedAlignment = alignment
            }
            if fontChanged || appliedPlaceholder != placeholder || appliedPlaceholderColor != placeholderColor {
                if !placeholder.isEmpty {
                    field.placeholderAttributedString = NSAttributedString(
                        string: placeholder,
                        attributes: [
                            .foregroundColor: placeholderColor,
                            .font: font,
                        ]
                    )
                } else {
                    field.placeholderString = nil
                }
                appliedPlaceholder = placeholder
                appliedPlaceholderColor = placeholderColor
            }
        }

        func reconcileEnabledState(field: NSTextField, isEnabled: Bool) {
            if field.isEnabled != isEnabled {
                field.isEnabled = isEnabled
            }
            if field.isEditable != isEnabled {
                field.isEditable = isEnabled
            }
            if !isEnabled {
                endEditingIfActive(field: field, notifyPolicy: true)
            }
        }

        func reconcileBlurRequest(field: NSTextField, blurRequestID: Int) {
            guard blurRequestID != lastBlurRequestID else { return }
            lastBlurRequestID = blurRequestID
            endEditingIfActive(field: field, notifyPolicy: true)
        }

        func endEditingIfActive(field: NSTextField, notifyPolicy: Bool = true) {
            let wasEditing = isEditing || field.currentEditor() != nil
            guard wasEditing else { return }
            isEditing = false
            suppressEndEditingCallbacks = true
            focusPolicy?.unregisterLocalTextField(field)
            field.window?.endEditing(for: field)
            if notifyPolicy {
                focusPolicy?.nativeTextEditingDidEnd()
            }
            suppressEndEditingCallbacks = false
        }

        func reconcileTextIfIdle(field: NSTextField, nextText: String) {
            let editor = field.currentEditor() as? NSTextView
            guard !isEditing, editor?.hasMarkedText() != true else { return }
            if field.stringValue != nextText {
                field.stringValue = nextText
            }
            lastSentText = nextText
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            guard !retired else { return }
            isEditing = true
            onFocusChange?(true)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            isEditing = false
            if let responder = notification.object as? NSResponder {
                focusPolicy?.unregisterLocalTextField(responder)
            }
            focusPolicy?.nativeTextEditingDidEnd()
            guard !retired, !suppressEndEditingCallbacks else {
                suppressEndEditingCallbacks = false
                return
            }
            onFocusChange?(false)
        }

        func controlTextDidChange(_ notification: Notification) {
            guard !retired, let field = notification.object as? NSTextField else { return }
            let editor = field.currentEditor() as? NSTextView
            guard editor?.hasMarkedText() != true else { return }
            let value = field.stringValue
            if text.wrappedValue != value {
                text.wrappedValue = value
            }
            // Deduplicate against the last value sent to the BEAM rather than the last committed echo,
            // so a rapid edit + reversal before the first echo delivers both edits in order.
            if lastSentText != value {
                lastSentText = value
                onTextChange?(value)
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard !retired else { return false }
            switch commandSelector {
            case #selector(NSResponder.insertNewline(_:)):
                guard let onSubmit else { return false }
                isEditing = false
                suppressEndEditingCallbacks = true
                focusPolicy?.unregisterLocalTextField(control)
                onSubmit()
                control.window?.endEditing(for: control)
                focusPolicy?.nativeTextEditingDidEnd()
                suppressEndEditingCallbacks = false
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                guard let onCancel else { return false }
                isEditing = false
                suppressEndEditingCallbacks = true
                focusPolicy?.unregisterLocalTextField(control)
                onCancel()
                control.window?.endEditing(for: control)
                focusPolicy?.nativeTextEditingDidEnd()
                suppressEndEditingCallbacks = false
                return true
            case #selector(NSResponder.insertTab(_:)),
                 #selector(NSResponder.insertTabIgnoringFieldEditor(_:)):
                guard let onTab else { return false }
                isEditing = false
                suppressEndEditingCallbacks = true
                focusPolicy?.unregisterLocalTextField(control)
                onTab(false)
                control.window?.endEditing(for: control)
                focusPolicy?.nativeTextEditingDidEnd()
                suppressEndEditingCallbacks = false
                return true
            case #selector(NSResponder.insertBacktab(_:)):
                guard let onTab else { return false }
                isEditing = false
                suppressEndEditingCallbacks = true
                focusPolicy?.unregisterLocalTextField(control)
                onTab(true)
                control.window?.endEditing(for: control)
                focusPolicy?.nativeTextEditingDidEnd()
                suppressEndEditingCallbacks = false
                return true
            default:
                return false
            }
        }
    }
}

final class OnboardingNSTextField: NSTextField {
    weak var focusCoordinator: OnboardingTextField.Coordinator?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        focusCoordinator?.focusPolicy?.nativeLocalTextFieldDidAttach(self)
    }
}

// MARK: - Step 2: Code Sample & Config Preview

struct OnboardingCodeSampleCard: View {
    let appearance: OnboardingAppearanceSection
    var viewportWidth: CGFloat = 0

    @Environment(\.themeColors) private var theme
    @State private var codeViewportWidth: CGFloat = 0

    static func sampleMetrics(fontSize: Int) -> (glyphSize: CGFloat, lineHeight: CGFloat, usesBoundedScroller: Bool) {
        let glyphSize = CGFloat(min(OnboardingView.maxFontSize, max(OnboardingView.minFontSize, fontSize)))
        let lineHeight = max(OnboardingMetrics.codeLineHeight, ceil(glyphSize * 1.35))
        let usesBoundedScroller = glyphSize > Typography.Step.heading.rawValue
        return (glyphSize, lineHeight, usesBoundedScroller)
    }

    private var effectiveFontFamily: String {
        if appearance.customFontSelected {
            let trimmed = appearance.customFontText.trimmingCharacters(in: .whitespacesAndNewlines)
            if appearance.customFontStatus == 1 && !trimmed.isEmpty {
                return trimmed
            }
            return "Menlo"
        }
        let trimmed = appearance.fontFamily.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Menlo" : trimmed
    }

    private var metrics: (glyphSize: CGFloat, lineHeight: CGFloat, usesBoundedScroller: Bool) {
        Self.sampleMetrics(fontSize: Int(appearance.fontSize))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Spacing.md) {
                HStack(spacing: Spacing.sm) {
                    Text(verbatim: "retry.ex")
                        .font(Typography.font(.body, weight: .semibold))
                        .foregroundStyle(theme.roleColor(.text))
                    Text(verbatim: "lib/minga_agent")
                        .font(Typography.font(.small))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Text("Minga's edit 1 of 2")
                    .font(Typography.font(.small, weight: .medium))
                    .foregroundStyle(theme.roleColor(.minga))
                    .padding(.horizontal, OnboardingMetrics.badgePaddingH)
                    .frame(height: OnboardingMetrics.badgeHeight)
                    .background(
                        theme.roleColor(.minga).opacity(OnboardingMetrics.badgeFillOpacity),
                        in: Capsule()
                    )
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, OnboardingMetrics.previewHeaderPaddingH)
            .frame(height: OnboardingMetrics.headerHeight)
            .background(theme.roleColor(.surfaceBar))
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(theme.roleColor(.border).opacity(OnboardingMetrics.subtleBorderOpacity))
                    .frame(height: Spacing.pixel)
            }
            .anatomyPart("onboarding.sampleHeader", text: "retry.ex", font: .body)

            codeSampleBody
                .background {
                    GeometryReader { geo in
                        Color.clear
                            .onAppear { codeViewportWidth = geo.size.width }
                            .onChange(of: geo.size.width) { _, width in codeViewportWidth = width }
                    }
                }
                .background(theme.roleColor(.surface))

            Rectangle()
                .fill(theme.roleColor(.border).opacity(OnboardingMetrics.subtleBorderOpacity))
                .frame(height: Spacing.pixel)

            specimenBar
                .padding(.horizontal, OnboardingMetrics.previewHeaderPaddingH)
                .padding(.vertical, Spacing.md)
                .background(theme.roleColor(.surfaceBar))

            Rectangle()
                .fill(theme.roleColor(.border).opacity(OnboardingMetrics.rowBorderOpacity))
                .frame(height: Spacing.pixel)

            twistLegendBar
                .padding(.horizontal, OnboardingMetrics.previewHeaderPaddingH)
                .padding(.vertical, Spacing.md)
                .background(theme.roleColor(.surfaceBar))
        }
        .background(theme.roleColor(.surface))
        .clipShape(RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius))
        .overlay(
            RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius)
                .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.cardBorderOpacity), lineWidth: Spacing.pixel)
        )
        .anatomyPart("onboarding.sampleCard")
    }

    @ViewBuilder
    private var codeSampleBody: some View {
        let minWidth = viewportWidth > 0 ? viewportWidth : codeViewportWidth
        if metrics.usesBoundedScroller {
            ScrollView([.horizontal, .vertical]) {
                codeLinesStack
                    .frame(minWidth: minWidth, alignment: .leading)
            }
            .frame(maxHeight: OnboardingMetrics.codeSampleMaxHeight)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                codeLinesStack
                    .frame(minWidth: minWidth, alignment: .leading)
            }
        }
    }

    private var codeLinesStack: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(appearance.sampleLines.enumerated()), id: \.offset) { _, line in
                codeLineRow(line)
            }
        }
        .padding(.vertical, Spacing.sm)
    }

    private func codeLineRow(_ line: OnboardingConfigPreviewLine) -> some View {
        let isTwisted = line.twistKind != 0
        let sample = metrics

        return HStack(spacing: Spacing.xs) {
            Text(verbatim: "\(line.lineNumber)")
                .font(Typography.font(.small, design: .monospaced))
                .foregroundStyle(theme.roleColor(.textMuted))
                .frame(width: OnboardingMetrics.codeGutterLineNumberWidth, alignment: .trailing)

            OnboardingTwistMark(
                kind: line.twistKind,
                primary: theme.roleColor(.minga),
                shade: theme.roleColor(.mingaShade),
                cutout: theme.roleColor(.surface)
            )
            .frame(width: OnboardingMetrics.twistGutterWidth, height: sample.lineHeight)

            OnboardingLigatureText(
                tokens: line.tokens,
                fontFamily: effectiveFontFamily,
                fontSize: sample.glyphSize,
                ligatures: appearance.fontLigatures,
                theme: theme
            )
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.leading, Spacing.xs)
        .padding(.trailing, Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: sample.lineHeight)
        .background(isTwisted ? theme.roleColor(.minga).opacity(OnboardingMetrics.activeLineFillOpacity) : Color.clear)
    }

    private var specimenBar: some View {
        HStack(spacing: Spacing.md) {
            Text("Ligatures")
                .font(Typography.font(.small, weight: .medium))
                .foregroundStyle(theme.roleColor(.textMuted))

            OnboardingLigatureText(
                tokens: [OnboardingToken(text: appearance.ligatureSample, tone: 0)],
                fontFamily: effectiveFontFamily,
                fontSize: Typography.Step.small.rawValue,
                ligatures: appearance.fontLigatures,
                theme: theme
            )

            Spacer(minLength: 0)

            HStack(spacing: Spacing.sm) {
                Text("Icons")
                    .font(Typography.font(.small))
                    .foregroundStyle(theme.roleColor(.textMuted))
                Circle()
                    .fill(theme.roleColor(.done))
                    .frame(width: Spacing.sm, height: Spacing.sm)
                Text("Bundled")
                    .font(Typography.font(.small, weight: .medium))
                    .foregroundStyle(theme.roleColor(.text))
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var twistLegendBar: some View {
        HStack(spacing: Spacing.md) {
            let twistWord = Text("twist")
                .font(Typography.font(.small, weight: .semibold))
                .foregroundStyle(theme.roleColor(.minga))
            Text("The \(twistWord) marks lines Minga wrote.")
                .font(Typography.font(.small))
                .foregroundStyle(theme.roleColor(.textMuted))

            Spacer(minLength: 0)

            HStack(spacing: Spacing.sm) {
                illustrationButton(label: "Keep", key: "y")
                illustrationButton(label: "Reject", key: "n")
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func illustrationButton(label: String, key: String) -> some View {
        HStack(spacing: Spacing.xs) {
            Text(label)
                .font(Typography.font(.small, weight: .medium))
                .foregroundStyle(theme.roleColor(.text))
            Text(key)
                .font(Typography.font(.small, weight: .semibold, design: .monospaced))
                .foregroundStyle(theme.roleColor(.textMuted))
        }
        .padding(.horizontal, Spacing.md)
        .frame(height: OnboardingMetrics.compactButtonHeight)
        .background(theme.roleColor(.surface), in: RoundedRectangle(cornerRadius: Radius.md))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.md)
                .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity), lineWidth: Spacing.pixel)
        )
    }
}

struct OnboardingConfigPreviewCard: View {
    let lines: [OnboardingConfigPreviewLine]
    let keyboard: OnboardingKeyboardController
    let sendAction: ViewActionHandler<OnboardingView.Action>?
    var autoScrollActive: Bool = false

    @Environment(\.themeColors) private var theme
    @State private var copiedConfig: Bool = false
    @State private var copiedResetTask: Task<Void, Never>?

    private var firstActiveTwistLineIndex: Int? {
        lines.firstIndex(where: { $0.isActiveStep && $0.twistKind != 0 })
            ?? lines.firstIndex(where: \.isActiveStep)
    }

    var body: some View {
        let hasTwist = lines.contains { $0.twistKind != 0 }
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Spacing.md) {
                Text(verbatim: "config.exs")
                    .font(Typography.font(.small, weight: .semibold, design: .monospaced))
                    .foregroundStyle(theme.roleColor(.text))
                Spacer(minLength: 0)
                Button {
                    triggerCopy()
                } label: {
                    Text(copiedConfig ? "Copied ✓" : "Copy")
                        .font(Typography.font(.small, weight: .medium))
                        .foregroundStyle(copiedConfig ? theme.roleColor(.done) : theme.roleColor(.text))
                        .padding(.horizontal, Spacing.md)
                        .frame(height: OnboardingMetrics.compactButtonHeight)
                        .background(theme.roleColor(.surface), in: RoundedRectangle(cornerRadius: Radius.md))
                        .overlay(
                            RoundedRectangle(cornerRadius: Radius.md)
                                .stroke(
                                    copiedConfig
                                        ? theme.roleColor(.done).opacity(OnboardingMetrics.choiceSelectedBorderOpacity)
                                        : theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity),
                                    lineWidth: Spacing.pixel
                                )
                        )
                }
                .buttonStyle(.plain)
                .pointingHandCursor(isEnabled: true)
                .id(OnboardingKeyboardController.Control.copyConfigPreview)
                .onboardingFocusRing(active: keyboard.focusedControl == .copyConfigPreview, cornerRadius: Radius.md, color: theme.roleColor(.focus))
                .accessibilityLabel(copiedConfig ? "Copied config.exs" : "Copy config.exs")
                .anatomyPart("onboarding.copyConfig", text: copiedConfig ? "Copied ✓" : "Copy", font: .small)
            }
            .padding(.horizontal, OnboardingMetrics.previewHeaderPaddingH)
            .frame(height: OnboardingMetrics.headerHeight)
            .background(theme.roleColor(.surfaceBar))
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(theme.roleColor(.border).opacity(OnboardingMetrics.subtleBorderOpacity))
                    .frame(height: Spacing.pixel)
            }

            let contentHeight = CGFloat(lines.count) * OnboardingMetrics.codeLineHeight + Spacing.xs * 2
            if autoScrollActive && contentHeight > OnboardingMetrics.configPreviewMaxHeight {
                ScrollViewReader { scrollProxy in
                    ScrollView(.vertical) {
                        previewLinesStack(hasTwist: hasTwist)
                    }
                    .frame(height: OnboardingMetrics.configPreviewMaxHeight)
                    .background(theme.roleColor(.surfaceBar))
                    .onAppear {
                        scrollToActiveLine(scrollProxy)
                    }
                    .onChange(of: lines) { _, _ in
                        scrollToActiveLine(scrollProxy)
                    }
                }
            } else {
                previewLinesStack(hasTwist: hasTwist)
                    .background(theme.roleColor(.surfaceBar))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius))
        .overlay(
            RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius)
                .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.subtleBorderOpacity), lineWidth: Spacing.pixel)
        )
        .onChange(of: keyboard.copyConfigTriggerID) { _, _ in
            showCopiedFeedback()
        }
        .onDisappear {
            copiedResetTask?.cancel()
            copiedResetTask = nil
        }
        .anatomyPart("onboarding.configPreview")
    }

    private func previewLinesStack(hasTwist: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(lines.enumerated()), id: \.offset) { idx, line in
                HStack(spacing: Spacing.sm) {
                    Text(verbatim: "\(line.lineNumber)")
                        .font(Typography.font(.caption, design: .monospaced))
                        .foregroundStyle(line.twistKind != 0 ? theme.roleColor(.minga) : theme.roleColor(.textMuted))
                        .frame(width: OnboardingMetrics.codeGutterLineNumberWidth, alignment: .trailing)

                    if hasTwist {
                        OnboardingTwistMark(
                            kind: line.twistKind,
                            primary: theme.roleColor(.minga),
                            shade: theme.roleColor(.mingaShade),
                            cutout: theme.roleColor(.surfaceBar)
                        )
                        .frame(width: OnboardingMetrics.twistGutterWidth, height: OnboardingMetrics.codeLineHeight)
                    }

                    OnboardingLigatureText(
                        tokens: line.tokens,
                        fontFamily: "Menlo",
                        fontSize: Typography.Step.small.rawValue,
                        ligatures: false,
                        theme: theme
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, Spacing.md)
                .frame(height: OnboardingMetrics.codeLineHeight)
                .background(
                    line.isActiveStep
                        ? (line.twistKind != 0
                            ? theme.roleColor(.minga).opacity(OnboardingMetrics.activeLineFillOpacity)
                            : theme.roleColor(.focus).opacity(OnboardingMetrics.activeLineFillOpacity))
                        : Color.clear
                )
                .id(idx)
            }
        }
        .padding(.vertical, Spacing.xs)
    }

    private func scrollToActiveLine(_ proxy: ScrollViewProxy) {
        guard let target = firstActiveTwistLineIndex else { return }
        proxy.scrollTo(target, anchor: .center)
    }

    private func triggerCopy() {
        sendAction?(.copyConfigPreview)
        showCopiedFeedback()
    }

    private func showCopiedFeedback() {
        copiedResetTask?.cancel()
        copiedConfig = true
        copiedResetTask = Task { @MainActor in
            try? await Task.sleep(for: OnboardingMetrics.copiedHoldDuration)
            guard !Task.isCancelled else { return }
            copiedConfig = false
        }
    }
}

// MARK: - Footer Zone

private struct OnboardingFooterZone: View {
    let state: OnboardingState
    let nav: OnboardingNav
    let contentWidth: CGFloat
    let keyboard: OnboardingKeyboardController
    let sendAction: ViewActionHandler<OnboardingView.Action>?

    @Environment(\.themeColors) private var theme

    private var isExtrasActive: Bool {
        let index = Int(state.stepIndex)
        guard state.steps.indices.contains(index) else { return false }
        return state.steps[index].id == "extras"
    }

    var body: some View {
        Group {
            if isExtrasActive, let finish = state.finish, finish.phase != 0 {
                extrasFinishFooter(finish)
            } else {
                defaultFooter
            }
        }
        .frame(width: contentWidth)
        .padding(.horizontal, OnboardingMetrics.shellPaddingH)
        .padding(.vertical, OnboardingMetrics.footerPaddingV)
        .frame(maxWidth: .infinity, alignment: .center)
        .background(theme.roleColor(.surface))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(theme.roleColor(.border).opacity(OnboardingMetrics.subtleBorderOpacity))
                .frame(height: Spacing.pixel)
        }
        .anatomyPart("onboarding.footer")
    }

    private func extrasFinishFooter(_ finish: OnboardingFinishResult) -> some View {
        HStack(spacing: Spacing.lg) {
            switch finish.phase {
            case 1:
                Text("Applying setup…")
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .lineLimit(1)
                    .anatomyPart("onboarding.finishStatus", text: "Applying setup…", font: .body)

                Spacer(minLength: 0)

                Text("Setting up…")
                    .font(Typography.font(.body, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .padding(.horizontal, OnboardingMetrics.buttonPaddingH)
                    .frame(height: OnboardingMetrics.buttonHeight)
                    .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.md))
                    .overlay(
                        RoundedRectangle(cornerRadius: Radius.md)
                            .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity), lineWidth: Spacing.pixel)
                    )
                    .opacity(OnboardingMetrics.choiceOpacityUnselected)
                    .accessibilityLabel("Setting up…")
                    .anatomyPart("onboarding.settingUp", text: "Setting up…", font: .body)

            case 3:
                let failedCount = state.extras?.finishTasks.filter { $0.status == 6 }.count ?? 0
                let summaryText: String = {
                    if failedCount == 1 {
                        return "1 step failed"
                    } else if failedCount > 1 {
                        return "\(failedCount) steps failed"
                    }
                    return finish.statusText.isEmpty ? SpineState.failed.word : finish.statusText
                }()

                HStack(spacing: Spacing.sm) {
                    FailureMark(color: theme.roleColor(.failure))
                        .frame(width: Typography.Step.body.rawValue, height: Typography.Step.body.rawValue)
                    Text(summaryText)
                        .font(Typography.font(.body, weight: .medium))
                        .foregroundStyle(theme.roleColor(.failure))
                        .lineLimit(1)
                }
                .anatomyPart("onboarding.finishStatus", text: summaryText, font: .body)

                Spacer(minLength: 0)

                HStack(spacing: Spacing.md) {
                    if finish.canRetry {
                        Button {
                            sendAction?(.retryFailed)
                        } label: {
                            Text("Retry failed")
                                .font(Typography.font(.body, weight: .medium))
                                .foregroundStyle(theme.roleColor(.text))
                                .padding(.horizontal, OnboardingMetrics.buttonPaddingH)
                                .frame(height: OnboardingMetrics.buttonHeight)
                                .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.md))
                                .overlay(
                                    RoundedRectangle(cornerRadius: Radius.md)
                                        .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity), lineWidth: Spacing.pixel)
                                )
                                .contentShape(RoundedRectangle(cornerRadius: Radius.md))
                        }
                        .buttonStyle(.plain)
                        .pointingHandCursor(isEnabled: true)
                        .id(OnboardingKeyboardController.Control.retryFailed)
                        .onboardingFocusRing(active: keyboard.focusedControl == .retryFailed, cornerRadius: Radius.md, color: theme.roleColor(.focus))
                        .anatomyPart("onboarding.retryFailed", text: "Retry failed", font: .body)
                    }

                    if finish.canContinueToHome {
                        Button {
                            sendAction?(.openHome)
                        } label: {
                            HStack(spacing: Spacing.md) {
                                Text("Continue to Home")
                                    .font(Typography.font(.body, weight: .semibold))
                                    .foregroundStyle(theme.roleColor(.surfaceBar))
                                OnboardingShortcutLabel(
                                    chord: "↩",
                                    color: theme.roleColor(.surfaceBar).opacity(OnboardingMetrics.primaryShortcutOpacity)
                                )
                            }
                            .padding(.horizontal, OnboardingMetrics.buttonPaddingH)
                            .frame(height: OnboardingMetrics.buttonHeight)
                            .background(theme.roleColor(.focus), in: RoundedRectangle(cornerRadius: Radius.md))
                            .contentShape(RoundedRectangle(cornerRadius: Radius.md))
                        }
                        .buttonStyle(.plain)
                        .pointingHandCursor(isEnabled: true)
                        .id(OnboardingKeyboardController.Control.continueToHome)
                        .onboardingFocusRing(active: keyboard.focusedControl == .continueToHome, cornerRadius: Radius.md, color: theme.roleColor(.focus))
                        .anatomyPart("onboarding.continueToHome", text: "Continue to Home", font: .body)
                    } else if finish.canOpenHome {
                        openHomeButton(control: .openHome)
                    }
                }

            default:
                let savedLabel = OnboardingView.completedFooterLabel(for: finish)
                HStack(spacing: Spacing.sm) {
                    Image(systemName: "checkmark")
                        .font(Typography.font(.small, weight: .bold))
                        .foregroundStyle(theme.roleColor(.done))
                    Text(savedLabel)
                        .font(Typography.font(.body, weight: .medium))
                        .foregroundStyle(theme.roleColor(.done))
                        .lineLimit(1)
                }
                .anatomyPart("onboarding.finishStatus", text: savedLabel, font: .body)

                Spacer(minLength: 0)

                if finish.canOpenHome || finish.canContinueToHome {
                    openHomeButton(control: .openHome)
                }
            }
        }
    }

    private func openHomeButton(control: OnboardingKeyboardController.Control) -> some View {
        Button {
            sendAction?(.openHome)
        } label: {
            HStack(spacing: Spacing.md) {
                Text("Open Home")
                    .font(Typography.font(.body, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.surfaceBar))
                OnboardingShortcutLabel(
                    chord: "↩",
                    color: theme.roleColor(.surfaceBar).opacity(OnboardingMetrics.primaryShortcutOpacity)
                )
            }
            .padding(.horizontal, OnboardingMetrics.buttonPaddingH)
            .frame(height: OnboardingMetrics.buttonHeight)
            .background(theme.roleColor(.focus), in: RoundedRectangle(cornerRadius: Radius.md))
            .contentShape(RoundedRectangle(cornerRadius: Radius.md))
        }
        .buttonStyle(.plain)
        .pointingHandCursor(isEnabled: true)
        .id(control)
        .onboardingFocusRing(active: keyboard.focusedControl == control, cornerRadius: Radius.md, color: theme.roleColor(.focus))
        .anatomyPart("onboarding.openHome", text: "Open Home", font: .body)
    }

    private var defaultFooter: some View {
        let showBack = nav.canBack && !nav.backLabel.isEmpty
        return HStack(spacing: Spacing.lg) {
            if showBack {
                Button {
                    sendAction?(.back)
                } label: {
                    HStack(spacing: Spacing.md) {
                        Text(nav.backLabel)
                            .font(Typography.font(.body, weight: .medium))
                            .foregroundStyle(theme.roleColor(.textMuted))
                        if !nav.backKey.isEmpty {
                            OnboardingShortcutLabel(chord: nav.backKey, color: theme.roleColor(.textMuted))
                        }
                    }
                    .padding(.horizontal, OnboardingMetrics.secondaryButtonPaddingH)
                    .frame(height: OnboardingMetrics.secondaryButtonHeight)
                    .contentShape(RoundedRectangle(cornerRadius: Radius.md))
                }
                .buttonStyle(.plain)
                .disabled(isFinishRunning)
                .opacity(isFinishRunning ? OnboardingMetrics.choiceOpacityUnselected : 1.0)
                .pointingHandCursor(isEnabled: !isFinishRunning)
                .onboardingFocusRing(active: keyboard.focusedControl == .back, cornerRadius: Radius.md, color: theme.roleColor(.focus))
                .anatomyPart("onboarding.back", text: nav.backLabel, font: .body)
            } else {
                HStack(spacing: OnboardingMetrics.hintGroupGap) {
                    if !nav.footerMoveKey.isEmpty {
                        HStack(spacing: Spacing.xs) {
                            OnboardingShortcutLabel(chord: nav.footerMoveKey, color: theme.roleColor(.text))
                            Text(nav.footerMoveLabel)
                                .font(Typography.font(.small))
                                .foregroundStyle(theme.roleColor(.textMuted))
                        }
                    }
                    if !nav.footerNextKey.isEmpty {
                        HStack(spacing: Spacing.xs) {
                            OnboardingShortcutLabel(chord: nav.footerNextKey, color: theme.roleColor(.text))
                            Text(nav.footerNextLabel)
                                .font(Typography.font(.small))
                                .foregroundStyle(theme.roleColor(.textMuted))
                        }
                    }
                }
            }

            Spacer(minLength: 0)

            HStack(spacing: Spacing.md) {
                Button {
                    if let finish = state.finish, finish.phase != 0 {
                        if finish.phase == 3 && finish.canRetry {
                            sendAction?(.retryFailed)
                        } else if finish.canOpenHome || finish.canContinueToHome {
                            sendAction?(.openHome)
                        }
                    } else if isFinalStep {
                        sendAction?(.finish)
                    } else {
                        sendAction?(.next)
                    }
                } label: {
                    HStack(spacing: Spacing.md) {
                        Text(nav.nextLabel)
                            .font(Typography.font(.body, weight: .semibold))
                            .foregroundStyle(theme.roleColor(.surfaceBar))
                        if !nav.nextKey.isEmpty {
                            OnboardingShortcutLabel(
                                chord: nav.nextKey,
                                color: theme.roleColor(.surfaceBar).opacity(OnboardingMetrics.primaryShortcutOpacity)
                            )
                        }
                    }
                    .padding(.horizontal, OnboardingMetrics.buttonPaddingH)
                    .frame(height: OnboardingMetrics.buttonHeight)
                    .background(theme.roleColor(.focus), in: RoundedRectangle(cornerRadius: Radius.md))
                    .contentShape(RoundedRectangle(cornerRadius: Radius.md))
                }
                .buttonStyle(.plain)
                .disabled(!nav.canNext || isFinishRunning)
                .pointingHandCursor(isEnabled: nav.canNext && !isFinishRunning)
                .onboardingFocusRing(active: keyboard.focusedControl == .next, cornerRadius: Radius.md, color: theme.roleColor(.focus))
                .anatomyPart("onboarding.next", text: nav.nextLabel, font: .body)
            }
        }
    }

    private var isFinishRunning: Bool {
        state.finish?.phase == 1
    }

    private var isFinalStep: Bool {
        let index = Int(state.stepIndex)
        return !state.steps.isEmpty && index >= state.steps.count - 1
    }
}

// MARK: - Primitives

private struct OnboardingRadioDot: View {
    let selected: Bool

    @Environment(\.themeColors) private var theme

    var body: some View {
        ZStack {
            Circle()
                .stroke(
                    selected ? theme.roleColor(.focus) : theme.roleColor(.border),
                    lineWidth: Spacing.pixel * 1.5
                )
            if selected {
                Circle()
                    .fill(theme.roleColor(.focus))
                    .frame(width: OnboardingMetrics.radioDotSize, height: OnboardingMetrics.radioDotSize)
            }
        }
        .frame(width: OnboardingMetrics.radioSize, height: OnboardingMetrics.radioSize)
    }
}

/// Renders shortcuts obeying `docs/design/style_guide.md`: macOS modifier clusters use proportional
/// system text with `2 pt` between glyphs (`⇧ ⌘ P`), and leader chords use semibold monospaced text.
struct OnboardingShortcutLabel: View {
    let chord: String
    let color: Color

    private static let modifierGlyphs: Set<Character> = ["⇧", "⌘", "⌥", "⌃", "↩", "⌫", "↑", "↓"]

    var body: some View {
        if usesModifierCluster {
            HStack(spacing: OnboardingMetrics.modifierGap) {
                ForEach(Array(chord.enumerated()), id: \.offset) { _, ch in
                    Text(String(ch))
                        .font(Typography.font(.small, weight: .medium))
                        .foregroundStyle(color)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        } else {
            Text(chord)
                .font(Typography.font(.small, weight: .semibold, design: .monospaced))
                .foregroundStyle(color)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var usesModifierCluster: Bool {
        !chord.contains(" ") && chord.contains(where: { Self.modifierGlyphs.contains($0) })
    }
}

/// Draws the real two-strand `minga` Twist from `docs/design/marks/twist-{head,body,last}.svg`.
private struct OnboardingTwistMark: View {
    let kind: UInt8
    let primary: Color
    let shade: Color
    let cutout: Color

    var body: some View {
        Canvas { context, size in
            guard kind != 0 else { return }
            let sx = size.width / 10
            let sy = size.height / 26
            let strokeWidth = 2.6 * sx
            let cutoutWidth = 5.0 * sx

            switch kind {
            case 1: // single
                let singleStroke = 2.1 * sx
                let singleCutout = 3.8 * sx
                var shadePath = Path()
                shadePath.move(to: CGPoint(x: 7 * sx, y: 3 * sy))
                shadePath.addCurve(
                    to: CGPoint(x: 3 * sx, y: 15 * sy),
                    control1: CGPoint(x: 7 * sx, y: 9 * sy),
                    control2: CGPoint(x: 3 * sx, y: 9 * sy)
                )
                shadePath.addLine(to: CGPoint(x: 3 * sx, y: 23 * sy))
                context.stroke(shadePath, with: .color(shade), style: StrokeStyle(lineWidth: singleStroke, lineCap: .round))

                var mainPath = Path()
                mainPath.move(to: CGPoint(x: 3 * sx, y: 3 * sy))
                mainPath.addCurve(
                    to: CGPoint(x: 7 * sx, y: 15 * sy),
                    control1: CGPoint(x: 3 * sx, y: 9 * sy),
                    control2: CGPoint(x: 7 * sx, y: 9 * sy)
                )
                mainPath.addLine(to: CGPoint(x: 7 * sx, y: 23 * sy))
                context.stroke(mainPath, with: .color(cutout), style: StrokeStyle(lineWidth: singleCutout, lineCap: .round))
                context.stroke(mainPath, with: .color(primary), style: StrokeStyle(lineWidth: singleStroke, lineCap: .round))

            case 2: // head
                var shadePath = Path()
                shadePath.move(to: CGPoint(x: 7 * sx, y: 4 * sy))
                shadePath.addCurve(
                    to: CGPoint(x: 3 * sx, y: 16 * sy),
                    control1: CGPoint(x: 7 * sx, y: 10 * sy),
                    control2: CGPoint(x: 3 * sx, y: 10 * sy)
                )
                shadePath.addLine(to: CGPoint(x: 3 * sx, y: size.height))
                context.stroke(shadePath, with: .color(shade), style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round))

                var mainPath = Path()
                mainPath.move(to: CGPoint(x: 3 * sx, y: 4 * sy))
                mainPath.addCurve(
                    to: CGPoint(x: 7 * sx, y: 16 * sy),
                    control1: CGPoint(x: 3 * sx, y: 10 * sy),
                    control2: CGPoint(x: 7 * sx, y: 10 * sy)
                )
                mainPath.addLine(to: CGPoint(x: 7 * sx, y: size.height))
                context.stroke(mainPath, with: .color(cutout), style: StrokeStyle(lineWidth: cutoutWidth, lineCap: .round))
                context.stroke(mainPath, with: .color(primary), style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round))

            case 3: // body
                var shadePath = Path()
                shadePath.move(to: CGPoint(x: 3 * sx, y: 0))
                shadePath.addLine(to: CGPoint(x: 3 * sx, y: size.height))
                context.stroke(shadePath, with: .color(shade), style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round))

                var mainPath = Path()
                mainPath.move(to: CGPoint(x: 7 * sx, y: 0))
                mainPath.addLine(to: CGPoint(x: 7 * sx, y: size.height))
                context.stroke(mainPath, with: .color(primary), style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round))

            case 4: // last
                var shadePath = Path()
                shadePath.move(to: CGPoint(x: 3 * sx, y: 0))
                shadePath.addLine(to: CGPoint(x: 3 * sx, y: 20 * sy))
                context.stroke(shadePath, with: .color(shade), style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round))

                var mainPath = Path()
                mainPath.move(to: CGPoint(x: 7 * sx, y: 0))
                mainPath.addLine(to: CGPoint(x: 7 * sx, y: 20 * sy))
                context.stroke(mainPath, with: .color(primary), style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round))

            default:
                break
            }
        }
        .accessibilityHidden(true)
    }
}

/// Renders syntax-toned tokens using an explicit `CTFont` configured for OpenType ligatures (`liga` / `calt`).
private struct OnboardingLigatureText: View {
    let tokens: [OnboardingToken]
    let fontFamily: String
    let fontSize: CGFloat
    let ligatures: Bool
    let theme: ThemeColors

    var body: some View {
        let font = Self.resolvedFont(family: fontFamily, size: fontSize, ligatures: ligatures)
        let combined = tokens.reduce(AttributedString()) { acc, token in
            var run = AttributedString(token.text)
            run.foregroundColor = Self.color(for: token.tone, theme: theme)
            return acc + run
        }
        Text(combined)
            .font(Font(font))
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private static func resolvedFont(family: String, size: CGFloat, ligatures: Bool) -> CTFont {
        let base = NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size)
            ?? NSFont(name: family, size: size)
            ?? NSFont(name: "Menlo", size: size)
            ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        let features: [[CFString: Any]] = [
            [
                kCTFontFeatureTypeIdentifierKey: kLigaturesType,
                kCTFontFeatureSelectorIdentifierKey: ligatures ? kCommonLigaturesOnSelector : kCommonLigaturesOffSelector,
            ],
            [
                kCTFontFeatureTypeIdentifierKey: kContextualAlternatesType,
                kCTFontFeatureSelectorIdentifierKey: ligatures ? kContextualAlternatesOnSelector : kContextualAlternatesOffSelector,
            ],
        ]
        let attributes: [CFString: Any] = [
            kCTFontFeatureSettingsAttribute: features,
        ]
        let descriptor = CTFontDescriptorCreateCopyWithAttributes(base.fontDescriptor as CTFontDescriptor, attributes as CFDictionary)
        return CTFontCreateWithFontDescriptor(descriptor, size, nil)
    }

    private static func color(for tone: UInt8, theme: ThemeColors) -> Color {
        switch tone {
        case 1: return theme.roleColor(.focus)
        case 2: return theme.roleColor(.textMuted)
        case 3: return theme.roleColor(.failure)
        case 4: return theme.roleColor(.warning)
        case 5: return theme.roleColor(.info)
        case 6: return theme.roleColor(.info)
        case 7: return theme.roleColor(.done)
        case 8: return theme.roleColor(.minga)
        case 16: return theme.roleColor(.minga) // syntax_keyword
        case 17: return theme.roleColor(.focus) // syntax_function
        case 18: return theme.roleColor(.warning) // syntax_type
        case 19: return theme.roleColor(.done) // syntax_string
        case 20: return theme.roleColor(.needsYou) // syntax_number
        case 21: return theme.roleColor(.textMuted) // syntax_comment
        case 22: return theme.roleColor(.info) // syntax_operator
        case 23: return theme.roleColor(.needsYou) // syntax_constant
        case 24: return theme.roleColor(.text) // syntax_variable
        case 25: return theme.roleColor(.textMuted) // syntax_punctuation
        case 26: return theme.roleColor(.group) // syntax_attribute
        case 27: return theme.roleColor(.warning) // syntax_module
        default: return theme.roleColor(.text)
        }
    }
}
