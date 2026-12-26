/// Observable state for the `Servus.` onboarding wizard (`gui_onboarding`, 0xBE, #6085).
///
/// `CommandDispatcher` is the single writer; the full visual SwiftUI view ships in #6096.

import Foundation
import Observation

/// One step in `gui_onboarding` (0xBE).
nonisolated public struct OnboardingStep: Sendable, Equatable {
    public let id: String
    public let label: String
    public let subtitle: String
    public let completed: Bool

    public init(id: String, label: String, subtitle: String, completed: Bool) {
        self.id = id
        self.label = label
        self.subtitle = subtitle
        self.completed = completed
    }
}

/// A key hint pill on an editing-model option card.
nonisolated public struct OnboardingKeyHint: Sendable, Equatable {
    public let key: String
    public let label: String
    public let tone: UInt8

    public init(key: String, label: String, tone: UInt8) {
        self.key = key
        self.label = label
        self.tone = tone
    }
}

/// An editing-model option card in Step 1 (`Keys`).
nonisolated public struct OnboardingEditingModelOption: Sendable, Equatable {
    public let id: UInt8
    public let title: String
    public let badge: String
    public let description: String
    public let selected: Bool
    public let hints: [OnboardingKeyHint]

    public init(
        id: UInt8,
        title: String,
        badge: String,
        description: String,
        selected: Bool,
        hints: [OnboardingKeyHint]
    ) {
        self.id = id
        self.title = title
        self.badge = badge
        self.description = description
        self.selected = selected
        self.hints = hints
    }
}

/// A live workflow preview row in Step 1 (`Keys`).
nonisolated public struct OnboardingPreviewRow: Sendable, Equatable {
    public let description: String
    public let key: String

    public init(description: String, key: String) {
        self.description = description
        self.key = key
    }
}

/// A palette preview row in Step 1 (`Keys`).
nonisolated public struct OnboardingPaletteItem: Sendable, Equatable {
    public let label: String
    public let key: String
    public let muted: Bool

    public init(label: String, key: String, muted: Bool) {
        self.label = label
        self.key = key
        self.muted = muted
    }
}

/// A theme card option in Step 2 (`Appearance`).
nonisolated public struct OnboardingThemeOption: Sendable, Equatable {
    public let id: String
    public let label: String
    public let description: String
    public let selected: Bool

    public init(id: String, label: String, description: String, selected: Bool) {
        self.id = id
        self.label = label
        self.description = description
        self.selected = selected
    }
}

/// A monospace font option in Step 2 (`Appearance`).
nonisolated public struct OnboardingFontOption: Sendable, Equatable {
    public let name: String
    public let bundled: Bool
    public let installed: Bool
    public let selected: Bool

    public init(name: String, bundled: Bool, installed: Bool, selected: Bool) {
        self.name = name
        self.bundled = bundled
        self.installed = installed
        self.selected = selected
    }
}

/// A syntax-toned token inside a preview line.
nonisolated public struct OnboardingToken: Sendable, Equatable {
    public let text: String
    public let tone: UInt8

    public init(text: String, tone: UInt8) {
        self.text = text
        self.tone = tone
    }
}

/// A line in the config preview or Step 2 sample code preview.
nonisolated public struct OnboardingConfigPreviewLine: Sendable, Equatable {
    public let lineNumber: UInt16
    public let isActiveStep: Bool
    public let twistKind: UInt8
    public let tokens: [OnboardingToken]

    public init(lineNumber: UInt16, isActiveStep: Bool, twistKind: UInt8, tokens: [OnboardingToken]) {
        self.lineNumber = lineNumber
        self.isActiveStep = isActiveStep
        self.twistKind = twistKind
        self.tokens = tokens
    }
}

/// Header fields of `gui_onboarding` (0xBE).
nonisolated public struct OnboardingHeader: Sendable, Equatable {
    public let headerSubtitle: String
    public let configPathDisplay: String
    public let saveError: String
    public let statusLabel: String

    public init(headerSubtitle: String, configPathDisplay: String, saveError: String, statusLabel: String) {
        self.headerSubtitle = headerSubtitle
        self.configPathDisplay = configPathDisplay
        self.saveError = saveError
        self.statusLabel = statusLabel
    }
}

/// Step 1 (`Keys`) section fields of `gui_onboarding` (0xBE).
nonisolated public struct OnboardingKeysSection: Sendable, Equatable {
    public let editingModel: UInt8
    public let options: [OnboardingEditingModelOption]
    public let previewTitle: String
    public let previewBadge: String
    public let previewRows: [OnboardingPreviewRow]
    public let paletteTitle: String
    public let paletteCrumb: String
    public let paletteItems: [OnboardingPaletteItem]

    public init(
        editingModel: UInt8,
        options: [OnboardingEditingModelOption],
        previewTitle: String,
        previewBadge: String,
        previewRows: [OnboardingPreviewRow],
        paletteTitle: String,
        paletteCrumb: String,
        paletteItems: [OnboardingPaletteItem]
    ) {
        self.editingModel = editingModel
        self.options = options
        self.previewTitle = previewTitle
        self.previewBadge = previewBadge
        self.previewRows = previewRows
        self.paletteTitle = paletteTitle
        self.paletteCrumb = paletteCrumb
        self.paletteItems = paletteItems
    }
}

/// Step 2 (`Appearance`) section fields of `gui_onboarding` (0xBE).
nonisolated public struct OnboardingAppearanceSection: Sendable, Equatable {
    public let theme: String
    public let themeOptions: [OnboardingThemeOption]
    public let fontFamily: String
    public let fontOptions: [OnboardingFontOption]
    public let customFontSelected: Bool
    public let customFontText: String
    public let customFontFocused: Bool
    public let customFontStatus: UInt8
    public let customFontStatusText: String
    public let fontSize: UInt8
    public let fontLigatures: Bool
    public let fontZoomHint: String
    public let ligatureSample: String
    public let sampleLines: [OnboardingConfigPreviewLine]

    public init(
        theme: String,
        themeOptions: [OnboardingThemeOption],
        fontFamily: String,
        fontOptions: [OnboardingFontOption],
        customFontSelected: Bool,
        customFontText: String,
        customFontFocused: Bool,
        customFontStatus: UInt8,
        customFontStatusText: String,
        fontSize: UInt8,
        fontLigatures: Bool,
        fontZoomHint: String,
        ligatureSample: String,
        sampleLines: [OnboardingConfigPreviewLine]
    ) {
        self.theme = theme
        self.themeOptions = themeOptions
        self.fontFamily = fontFamily
        self.fontOptions = fontOptions
        self.customFontSelected = customFontSelected
        self.customFontText = customFontText
        self.customFontFocused = customFontFocused
        self.customFontStatus = customFontStatus
        self.customFontStatusText = customFontStatusText
        self.fontSize = fontSize
        self.fontLigatures = fontLigatures
        self.fontZoomHint = fontZoomHint
        self.ligatureSample = ligatureSample
        self.sampleLines = sampleLines
    }
}

/// Footer and navigation chrome fields of `gui_onboarding` (0xBE).
nonisolated public struct OnboardingNav: Sendable, Equatable {
    public let canBack: Bool
    public let canNext: Bool
    public let nextLabel: String
    public let nextKey: String
    public let backLabel: String
    public let backKey: String
    public let skipLabel: String
    public let skipKey: String
    public let footerMoveKey: String
    public let footerMoveLabel: String
    public let footerNextKey: String
    public let footerNextLabel: String

    public init(
        canBack: Bool,
        canNext: Bool,
        nextLabel: String,
        nextKey: String,
        backLabel: String,
        backKey: String,
        skipLabel: String,
        skipKey: String,
        footerMoveKey: String,
        footerMoveLabel: String,
        footerNextKey: String,
        footerNextLabel: String
    ) {
        self.canBack = canBack
        self.canNext = canNext
        self.nextLabel = nextLabel
        self.nextKey = nextKey
        self.backLabel = backLabel
        self.backKey = backKey
        self.skipLabel = skipLabel
        self.skipKey = skipKey
        self.footerMoveKey = footerMoveKey
        self.footerMoveLabel = footerMoveLabel
        self.footerNextKey = footerNextKey
        self.footerNextLabel = footerNextLabel
    }
}

/// One curated AI plugin row on Step 3 (`gui_onboarding`, 0xBE).
nonisolated public struct OnboardingAiPlugin: Sendable, Equatable {
    public let id: String
    public let name: String
    public let description: String
    public let cliName: String
    public let cliStatus: UInt8
    public let cliStatusText: String
    public let installGuidance: String
    public let selected: Bool
    public let restartHint: String

    public init(
        id: String,
        name: String,
        description: String,
        cliName: String,
        cliStatus: UInt8,
        cliStatusText: String,
        installGuidance: String,
        selected: Bool,
        restartHint: String
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.cliName = cliName
        self.cliStatus = cliStatus
        self.cliStatusText = cliStatusText
        self.installGuidance = installGuidance
        self.selected = selected
        self.restartHint = restartHint
    }
}

/// Apple Intelligence default-model option on Step 3 (`gui_onboarding`, 0xBE).
nonisolated public struct OnboardingAppleIntelligence: Sendable, Equatable {
    public let visible: Bool
    public let status: UInt8
    public let reason: String
    public let selected: Bool
    public let canToggle: Bool
    public let sourceLabel: String
    public let label: String

    public init(
        visible: Bool = false,
        status: UInt8 = 0,
        reason: String = "",
        selected: Bool = false,
        canToggle: Bool = false,
        sourceLabel: String = "",
        label: String = ""
    ) {
        self.visible = visible
        self.status = status
        self.reason = reason
        self.selected = selected
        self.canToggle = canToggle
        self.sourceLabel = sourceLabel
        self.label = label
    }
}

/// ChatGPT OAuth status on Step 3 (`gui_onboarding`, 0xBE).
nonisolated public struct OnboardingOAuthState: Sendable, Equatable {
    public let status: UInt8
    public let error: String
    public let statusLabel: String
    public let actionLabel: String

    public init(status: UInt8 = 0, error: String = "", statusLabel: String = "", actionLabel: String = "") {
        self.status = status
        self.error = error
        self.statusLabel = statusLabel
        self.actionLabel = actionLabel
    }
}

/// One Direct API key provider option on Step 3 (`gui_onboarding`, 0xBE).
nonisolated public struct OnboardingApiKeyProvider: Sendable, Equatable {
    public let id: String
    public let label: String
    public let placeholder: String

    public init(id: String, label: String, placeholder: String) {
        self.id = id
        self.label = label
        self.placeholder = placeholder
    }
}

/// One BEAM-masked saved Direct API key chip on Step 3 (`gui_onboarding`, 0xBE).
nonisolated public struct OnboardingSavedApiKey: Sendable, Equatable {
    public let providerID: String
    public let providerLabel: String
    public let maskedValue: String

    public init(providerID: String, providerLabel: String, maskedValue: String) {
        self.providerID = providerID
        self.providerLabel = providerLabel
        self.maskedValue = maskedValue
    }
}

/// One discovered or manual model entry for the new company gateway draft (`gui_onboarding`, 0xBE).
nonisolated public struct OnboardingGatewayModel: Sendable, Equatable {
    public let id: String
    public let selected: Bool
    public let tools: Bool
    public let contextWindow: UInt32
    public let maxOutput: UInt32

    public init(id: String, selected: Bool, tools: Bool, contextWindow: UInt32, maxOutput: UInt32) {
        self.id = id
        self.selected = selected
        self.tools = tools
        self.contextWindow = contextWindow
        self.maxOutput = maxOutput
    }
}

/// Company gateway state and new-gateway draft (`gui_onboarding`, 0xBE).
nonisolated public struct OnboardingGateway: Sendable, Equatable {
    public let expanded: Bool
    public let hasExisting: Bool
    public let existingGuidance: String
    public let name: String
    public let baseURL: String
    public let hasToken: Bool
    public let verifyStatus: UInt8
    public let verifyError: String
    public let validationError: String
    public let discoveredModels: [OnboardingGatewayModel]
    public let manualModels: [OnboardingGatewayModel]
    public let canVerify: Bool
    public let hasDraft: Bool

    public init(
        expanded: Bool = false,
        hasExisting: Bool = false,
        existingGuidance: String = "",
        name: String = "",
        baseURL: String = "",
        hasToken: Bool = false,
        verifyStatus: UInt8 = 0,
        verifyError: String = "",
        validationError: String = "",
        discoveredModels: [OnboardingGatewayModel] = [],
        manualModels: [OnboardingGatewayModel] = [],
        canVerify: Bool = false,
        hasDraft: Bool = false
    ) {
        self.expanded = expanded
        self.hasExisting = hasExisting
        self.existingGuidance = existingGuidance
        self.name = name
        self.baseURL = baseURL
        self.hasToken = hasToken
        self.verifyStatus = verifyStatus
        self.verifyError = verifyError
        self.validationError = validationError
        self.discoveredModels = discoveredModels
        self.manualModels = manualModels
        self.canVerify = canVerify
        self.hasDraft = hasDraft
    }
}

/// Step 3 (AI and models) section of `gui_onboarding` (0xBE).
nonisolated public struct OnboardingAiSection: Sendable, Equatable {
    public let plugins: [OnboardingAiPlugin]
    public let appleIntelligence: OnboardingAppleIntelligence
    public let oauth: OnboardingOAuthState
    public let apiKeyProviders: [OnboardingApiKeyProvider]
    public let savedApiKeys: [OnboardingSavedApiKey]
    public let gateway: OnboardingGateway
    public let credentialsNote: String
    public let configPreviewFootnote: String

    public init(
        plugins: [OnboardingAiPlugin] = [],
        appleIntelligence: OnboardingAppleIntelligence = OnboardingAppleIntelligence(),
        oauth: OnboardingOAuthState = OnboardingOAuthState(),
        apiKeyProviders: [OnboardingApiKeyProvider] = [],
        savedApiKeys: [OnboardingSavedApiKey] = [],
        gateway: OnboardingGateway = OnboardingGateway(),
        credentialsNote: String = "",
        configPreviewFootnote: String = ""
    ) {
        self.plugins = plugins
        self.appleIntelligence = appleIntelligence
        self.oauth = oauth
        self.apiKeyProviders = apiKeyProviders
        self.savedApiKeys = savedApiKeys
        self.gateway = gateway
        self.credentialsNote = credentialsNote
        self.configPreviewFootnote = configPreviewFootnote
    }
}

/// Shared Finish result carried in `gui_onboarding` (0xBE).
nonisolated public struct OnboardingFinishResult: Sendable, Equatable {
    public let phase: UInt8
    public let applyOutcome: UInt8
    public let statusText: String
    public let recoveryText: String
    public let restartSummary: String
    public let canRetry: Bool
    public let canOpenHome: Bool
    public let canContinueToHome: Bool

    public init(
        phase: UInt8 = 0,
        applyOutcome: UInt8 = 0,
        statusText: String = "",
        recoveryText: String = "",
        restartSummary: String = "",
        canRetry: Bool = false,
        canOpenHome: Bool = false,
        canContinueToHome: Bool = false
    ) {
        self.phase = phase
        self.applyOutcome = applyOutcome
        self.statusText = statusText
        self.recoveryText = recoveryText
        self.restartSummary = restartSummary
        self.canRetry = canRetry
        self.canOpenHome = canOpenHome
        self.canContinueToHome = canContinueToHome
    }
}

/// One MCP harness integration row on Step 4 (`gui_onboarding`, 0xBE).
nonisolated public struct OnboardingMcpHarness: Sendable, Equatable {
    public let id: String
    public let label: String
    public let detected: Bool
    public let selectable: Bool
    public let selected: Bool
    public let installHint: String
    public let result: UInt8
    public let resultDetail: String

    public init(
        id: String,
        label: String,
        detected: Bool = false,
        selectable: Bool = false,
        selected: Bool = false,
        installHint: String = "",
        result: UInt8 = 0,
        resultDetail: String = ""
    ) {
        self.id = id
        self.label = label
        self.detected = detected
        self.selectable = selectable
        self.selected = selected
        self.installHint = installHint
        self.result = result
        self.resultDetail = resultDetail
    }
}

/// One configured remote SSH host endpoint on Step 4 (`gui_onboarding`, 0xBE).
nonisolated public struct OnboardingRemoteHost: Sendable, Equatable {
    public let id: String
    public let display: String
    public let host: String
    public let user: String
    public let hasPort: Bool
    public let port: UInt16

    public init(
        id: String,
        display: String,
        host: String,
        user: String = "",
        hasPort: Bool = false,
        port: UInt16 = 0
    ) {
        self.id = id
        self.display = display
        self.host = host
        self.user = user
        self.hasPort = hasPort
        self.port = port
    }
}

/// Step 4 (`Integrations`) section of `gui_onboarding` (0xBE).
nonisolated public struct OnboardingIntegrationsSection: Sendable, Equatable {
    public let mcpMode: UInt8
    public let mcpSummary: String
    public let harnesses: [OnboardingMcpHarness]
    public let remoteHosts: [OnboardingRemoteHost]
    public let remoteDraft: String
    public let canAddRemote: Bool
    public let remoteError: String

    public init(
        mcpMode: UInt8 = 0,
        mcpSummary: String = "",
        harnesses: [OnboardingMcpHarness] = [],
        remoteHosts: [OnboardingRemoteHost] = [],
        remoteDraft: String = "",
        canAddRemote: Bool = false,
        remoteError: String = ""
    ) {
        self.mcpMode = mcpMode
        self.mcpSummary = mcpSummary
        self.harnesses = harnesses
        self.remoteHosts = remoteHosts
        self.remoteDraft = remoteDraft
        self.canAddRemote = canAddRemote
        self.remoteError = remoteError
    }
}

/// One optional editor extension row on Step 5 (`gui_onboarding`, 0xBE).
nonisolated public struct OnboardingExtensionOption: Sendable, Equatable {
    public let id: String
    public let label: String
    public let recommended: Bool
    public let selected: Bool
    public let supportsHex: Bool
    public let supportedSourcesNote: String

    public init(
        id: String,
        label: String,
        recommended: Bool = false,
        selected: Bool = false,
        supportsHex: Bool = false,
        supportedSourcesNote: String = ""
    ) {
        self.id = id
        self.label = label
        self.recommended = recommended
        self.selected = selected
        self.supportsHex = supportsHex
        self.supportedSourcesNote = supportedSourcesNote
    }
}

/// One ordered `ON FINISH` checklist row on Step 5 (`gui_onboarding`, 0xBE).
nonisolated public struct OnboardingFinishTask: Sendable, Equatable {
    public let id: String
    public let label: String
    public let status: UInt8
    public let detail: String

    public init(
        id: String,
        label: String,
        status: UInt8 = 0,
        detail: String = ""
    ) {
        self.id = id
        self.label = label
        self.status = status
        self.detail = detail
    }
}

/// Step 5 (`Extras`) section of `gui_onboarding` (0xBE).
nonisolated public struct OnboardingExtrasSection: Sendable, Equatable {
    public let installCli: Bool
    public let cliAlreadyInstalled: Bool
    public let cliStatusNote: String
    public let approvalMode: UInt8
    public let sandboxEnabled: Bool
    public let sandboxAvailable: Bool
    public let sandboxStatusNote: String
    public let sandboxTooltip: String
    public let extensionSource: UInt8
    public let extensions: [OnboardingExtensionOption]
    public let finishTasks: [OnboardingFinishTask]

    public init(
        installCli: Bool = false,
        cliAlreadyInstalled: Bool = false,
        cliStatusNote: String = "",
        approvalMode: UInt8 = 0,
        sandboxEnabled: Bool = false,
        sandboxAvailable: Bool = false,
        sandboxStatusNote: String = "",
        sandboxTooltip: String = "",
        extensionSource: UInt8 = 0,
        extensions: [OnboardingExtensionOption] = [],
        finishTasks: [OnboardingFinishTask] = []
    ) {
        self.installCli = installCli
        self.cliAlreadyInstalled = cliAlreadyInstalled
        self.cliStatusNote = cliStatusNote
        self.approvalMode = approvalMode
        self.sandboxEnabled = sandboxEnabled
        self.sandboxAvailable = sandboxAvailable
        self.sandboxStatusNote = sandboxStatusNote
        self.sandboxTooltip = sandboxTooltip
        self.extensionSource = extensionSource
        self.extensions = extensions
        self.finishTasks = finishTasks
    }
}

/// Value snapshot passed from `CommandDispatcher` into `OnboardingState`.
nonisolated public struct OnboardingSnapshot: Sendable, Equatable {
    public let stepIndex: UInt8
    public let steps: [OnboardingStep]
    public let header: OnboardingHeader
    public let keys: OnboardingKeysSection
    public let appearance: OnboardingAppearanceSection
    public let configPreviewLines: [OnboardingConfigPreviewLine]
    public let nav: OnboardingNav
    public let ai: OnboardingAiSection
    public let finish: OnboardingFinishResult
    public let integrations: OnboardingIntegrationsSection
    public let extras: OnboardingExtrasSection

    public init(
        stepIndex: UInt8,
        steps: [OnboardingStep],
        header: OnboardingHeader,
        keys: OnboardingKeysSection,
        appearance: OnboardingAppearanceSection,
        configPreviewLines: [OnboardingConfigPreviewLine],
        nav: OnboardingNav,
        ai: OnboardingAiSection = OnboardingAiSection(),
        finish: OnboardingFinishResult = OnboardingFinishResult(),
        integrations: OnboardingIntegrationsSection = OnboardingIntegrationsSection(),
        extras: OnboardingExtrasSection = OnboardingExtrasSection()
    ) {
        self.stepIndex = stepIndex
        self.steps = steps
        self.header = header
        self.keys = keys
        self.appearance = appearance
        self.configPreviewLines = configPreviewLines
        self.nav = nav
        self.ai = ai
        self.finish = finish
        self.integrations = integrations
        self.extras = extras
    }
}

/// Observable presentation state for the `Servus.` onboarding wizard.
@Observable
public final class OnboardingState {
    public init() {}

    public var visible: Bool = false
    public var stepIndex: UInt8 = 0
    public var steps: [OnboardingStep] = []
    public var header: OnboardingHeader?
    public var keys: OnboardingKeysSection?
    public var appearance: OnboardingAppearanceSection?
    public var configPreviewLines: [OnboardingConfigPreviewLine] = []
    public var nav: OnboardingNav?
    public var ai: OnboardingAiSection?
    public var finish: OnboardingFinishResult?
    public var integrations: OnboardingIntegrationsSection?
    public var extras: OnboardingExtrasSection?

    /// Updates onboarding state from a committed snapshot and marks it visible.
    public func update(snapshot: OnboardingSnapshot) {
        stepIndex = snapshot.stepIndex
        steps = snapshot.steps
        header = snapshot.header
        keys = snapshot.keys
        appearance = snapshot.appearance
        configPreviewLines = snapshot.configPreviewLines
        nav = snapshot.nav
        ai = snapshot.ai
        finish = snapshot.finish
        integrations = snapshot.integrations
        extras = snapshot.extras
        visible = true
    }

    /// Clears and hides the onboarding wizard.
    public func hide() {
        visible = false
        stepIndex = 0
        steps = []
        header = nil
        keys = nil
        appearance = nil
        configPreviewLines = []
        nav = nil
        ai = nil
        finish = nil
        integrations = nil
        extras = nil
    }
}
