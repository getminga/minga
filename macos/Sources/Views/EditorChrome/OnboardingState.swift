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

/// Value snapshot passed from `CommandDispatcher` into `OnboardingState`.
nonisolated public struct OnboardingSnapshot: Sendable, Equatable {
    public let stepIndex: UInt8
    public let steps: [OnboardingStep]
    public let header: OnboardingHeader
    public let keys: OnboardingKeysSection
    public let appearance: OnboardingAppearanceSection
    public let configPreviewLines: [OnboardingConfigPreviewLine]
    public let nav: OnboardingNav

    public init(
        stepIndex: UInt8,
        steps: [OnboardingStep],
        header: OnboardingHeader,
        keys: OnboardingKeysSection,
        appearance: OnboardingAppearanceSection,
        configPreviewLines: [OnboardingConfigPreviewLine],
        nav: OnboardingNav
    ) {
        self.stepIndex = stepIndex
        self.steps = steps
        self.header = header
        self.keys = keys
        self.appearance = appearance
        self.configPreviewLines = configPreviewLines
        self.nav = nav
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

    /// Updates onboarding state from a committed snapshot and marks it visible.
    public func update(snapshot: OnboardingSnapshot) {
        stepIndex = snapshot.stepIndex
        steps = snapshot.steps
        header = snapshot.header
        keys = snapshot.keys
        appearance = snapshot.appearance
        configPreviewLines = snapshot.configPreviewLines
        nav = snapshot.nav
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
    }
}
