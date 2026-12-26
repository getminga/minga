/// Step 3 (`AI and models`) of the `Servus.` onboarding wizard matching `design/boards/Chrome_Onboarding_Full.dc.html` (#6173).
///
/// Uses `ThemeColors` semantic roles, `OnboardingMetrics`, `Spacing`, `Radius`, and `Typography` tokens exclusively.
/// Raw API keys and gateway bearer tokens live only in local `@State` drafts inside `OnboardingNSSecureTextField`
/// (registered with `EditorFocusPolicy`) and are sent write-only to the BEAM; never mirrored back from wire state.

import AppKit
import MingaProtocol
import SwiftUI

struct OnboardingAiStepView: View {
    let ai: OnboardingAiSection
    let configPreviewLines: [OnboardingConfigPreviewLine]
    let contentWidth: CGFloat
    let isNarrow: Bool
    let keyboard: OnboardingKeyboardController
    let sendAction: ViewActionHandler<OnboardingView.Action>?

    @Environment(\.themeColors) private var theme
    @State private var selectedApiKeyProviderID: String = ""
    @State private var apiKeyDraft: String = ""
    @State private var gatewayNameDraft: String = ""
    @State private var gatewayBaseURLDraft: String = ""
    @State private var gatewayTokenDraft: String = ""
    @State private var isGatewayNameEditing: Bool = false
    @State private var isGatewayBaseURLEditing: Bool = false
    @State private var manualModelID: String = ""
    @State private var manualModelContext: String = ""
    @State private var manualModelMaxOutput: String = ""
    @State private var manualModelTools: Bool = true
    @State private var manualModelError: String = ""

    private var activeProviderID: String {
        if !selectedApiKeyProviderID.isEmpty,
           ai.apiKeyProviders.contains(where: { $0.id == selectedApiKeyProviderID }) {
            return selectedApiKeyProviderID
        }
        return ai.apiKeyProviders.first?.id ?? "anthropic"
    }

    private var activeProvider: OnboardingApiKeyProvider? {
        ai.apiKeyProviders.first(where: { $0.id == activeProviderID })
    }

    private var hasNonEmptyApiKeyDraft: Bool {
        !apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasNonEmptyGatewayTokenDraft: Bool {
        !gatewayTokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canVerifyGateway: Bool {
        ai.gateway.canVerify
            && (hasNonEmptyGatewayTokenDraft || ai.gateway.hasToken)
            && ai.gateway.verifyStatus != 1
    }

    private var showDiscardGateway: Bool {
        ai.gateway.hasDraft || hasNonEmptyGatewayTokenDraft
    }

    var body: some View {
        let _ = keyboard.syncAiDraftPresence(
            hasApiKeyDraft: hasNonEmptyApiKeyDraft,
            hasGatewayTokenDraft: hasNonEmptyGatewayTokenDraft
        )
        let layout = isNarrow
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: OnboardingMetrics.columnGap))
            : AnyLayout(HStackLayout(alignment: .top, spacing: OnboardingMetrics.columnGap))
        let usable = max(0, contentWidth - OnboardingMetrics.columnGap)
        let ratioSum = OnboardingMetrics.columnLeadingRatio + OnboardingMetrics.columnTrailingRatio
        let leftWidth = isNarrow ? contentWidth : floor(usable * (OnboardingMetrics.columnLeadingRatio / ratioSum))
        let rightWidth = isNarrow ? contentWidth : max(0, usable - leftWidth)

        layout {
            formColumn
                .frame(width: leftWidth, alignment: .topLeading)
            previewColumn
                .frame(width: rightWidth, alignment: .topLeading)
        }
        .onAppear {
            selectedApiKeyProviderID = ai.apiKeyProviders.first?.id ?? "anthropic"
            gatewayNameDraft = ai.gateway.name
            gatewayBaseURLDraft = ai.gateway.baseURL
        }
        .onChange(of: ai.gateway.name) { _, newValue in
            if !isGatewayNameEditing && gatewayNameDraft != newValue {
                gatewayNameDraft = newValue
            }
        }
        .onChange(of: ai.gateway.baseURL) { oldValue, newValue in
            if oldValue != newValue {
                Self.clearTokenOnURLChange(previousURL: oldValue, newURL: newValue, tokenDraft: &gatewayTokenDraft)
            }
            if !isGatewayBaseURLEditing && gatewayBaseURLDraft != newValue {
                gatewayBaseURLDraft = newValue
            }
        }
        .onChange(of: ai.gateway.hasDraft) { _, hasDraft in
            if !hasDraft && !ai.gateway.hasToken && ai.gateway.name.isEmpty && ai.gateway.baseURL.isEmpty {
                gatewayTokenDraft = ""
            }
        }
        .onChange(of: keyboard.pendingAiActivation) { _, activation in
            guard let activation else { return }
            handleKeyboardActivation(activation.control)
        }
        .anatomyPart("onboarding.aiStep")
    }

    private func handleKeyboardActivation(_ control: OnboardingKeyboardController.Control) {
        switch control {
        case .apiKeyProvider(let id):
            selectedApiKeyProviderID = id
        case .apiKeySave:
            submitApiKey()
        case .gatewayVerify:
            verifyGateway()
        case .gatewayDiscard:
            discardGatewayDraft()
        case .gatewayClearToken:
            clearGatewayToken()
        case .gatewayManualTools:
            manualModelTools.toggle()
        case .gatewayManualAdd:
            submitManualModel()
        default:
            break
        }
    }

    private var formColumn: some View {
        VStack(alignment: .leading, spacing: OnboardingMetrics.sectionGap) {
            VStack(alignment: .leading, spacing: Spacing.hairline) {
                Text("Connect your AI models")
                    .font(Typography.font(.heading, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.text))
                Text("Pick any mix of your existing subscriptions, a company proxy, or direct credentials. You can skip and connect later from Home.")
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !ai.plugins.isEmpty {
                sectionHeading("Subscriptions via official plugins")
                pluginsGrid
            }

            sectionHeading("Built-in and on-device providers")
            VStack(alignment: .leading, spacing: Spacing.md) {
                if ai.appleIntelligence.visible {
                    appleIntelligenceRow
                }
                oauthRow
                apiKeysRow
                gatewayCard
            }
        }
        .anatomyPart("onboarding.aiForm")
    }

    private func sectionHeading(_ title: String) -> some View {
        Text(title.uppercased())
            .font(Typography.font(.small, weight: .semibold))
            .tracking(0.6)
            .foregroundStyle(theme.roleColor(.textMuted))
    }

    // MARK: - Official Plugins

    private var pluginsGrid: some View {
        let layout = isNarrow
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.md + Spacing.hairline))
            : AnyLayout(HStackLayout(alignment: .top, spacing: Spacing.md + Spacing.hairline))

        return layout {
            ForEach(ai.plugins, id: \.id) { plugin in
                pluginCard(plugin)
            }
        }
        .anatomyPart("onboarding.aiPlugins")
    }

    private func pluginCard(_ plugin: OnboardingAiPlugin) -> some View {
        let isDetected = plugin.cliStatus == 1
        let isMissing = plugin.cliStatus == 2
        let borderColor = plugin.selected
            ? theme.roleColor(.focus).opacity(OnboardingMetrics.choiceSelectedBorderOpacity)
            : theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity)
        let fill = plugin.selected
            ? theme.roleColor(.focus).opacity(OnboardingMetrics.selectedFillOpacity)
            : theme.roleColor(.surface)

        return VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(alignment: .center, spacing: Spacing.md) {
                Text(plugin.name)
                    .font(Typography.font(.emphasis, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.text))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    sendAction?(.toggleAiPlugin(pluginID: plugin.id, selected: !plugin.selected))
                } label: {
                    Text(plugin.selected ? "Added" : "+ Add")
                        .font(Typography.font(.body, weight: .medium))
                        .foregroundStyle(plugin.selected ? theme.roleColor(.surfaceBar) : theme.roleColor(.textMuted))
                        .padding(.horizontal, Spacing.md + Spacing.hairline)
                        .frame(height: OnboardingMetrics.compactButtonHeight)
                        .background(
                            plugin.selected ? theme.roleColor(.focus) : theme.roleColor(.surfaceBar),
                            in: RoundedRectangle(cornerRadius: Radius.md)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: Radius.md)
                                .stroke(
                                    plugin.selected
                                        ? theme.roleColor(.focus)
                                        : theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity),
                                    lineWidth: Spacing.pixel
                                )
                        )
                }
                .buttonStyle(.plain)
                .pointingHandCursor(isEnabled: true)
                .id(OnboardingKeyboardController.Control.aiPlugin(plugin.id))
                .onboardingFocusRing(
                    active: keyboard.focusedControl == .aiPlugin(plugin.id),
                    cornerRadius: Radius.md,
                    color: theme.roleColor(.focus)
                )
                .accessibilityLabel("\(plugin.selected ? "Remove" : "Add") \(plugin.name)")
                .accessibilityAddTraits(plugin.selected ? .isSelected : [])
                .anatomyPart("onboarding.aiPluginToggle", text: plugin.selected ? "Added" : "+ Add", font: .body)
            }

            if isDetected {
                HStack(spacing: Spacing.xs) {
                    Circle()
                        .fill(theme.roleColor(.done))
                        .frame(width: OnboardingMetrics.providerDotSize, height: OnboardingMetrics.providerDotSize)
                    Text(plugin.cliStatusText.isEmpty ? "\(plugin.cliName) detected" : plugin.cliStatusText)
                        .font(Typography.font(.small, design: .monospaced))
                        .foregroundStyle(theme.roleColor(.done))
                        .lineLimit(1)
                }
            } else if isMissing {
                Text(plugin.installGuidance.isEmpty ? "○ \(plugin.cliName) not found" : "○ \(plugin.installGuidance)")
                    .font(Typography.font(.small))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else {
                HStack(spacing: Spacing.xs) {
                    StateMark(state: .working, color: theme.roleColor(.textMuted))
                        .frame(width: OnboardingMetrics.workingMarkSize, height: OnboardingMetrics.workingMarkSize)
                    Text(plugin.cliStatusText.isEmpty ? "Checking \(plugin.cliName)…" : plugin.cliStatusText)
                        .font(Typography.font(.small, design: .monospaced))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .lineLimit(1)
                }
            }

            if !plugin.restartHint.isEmpty {
                Text(plugin.restartHint)
                    .font(Typography.font(.small))
                    .foregroundStyle(theme.roleColor(.warning))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(OnboardingMetrics.stepPaddingH)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(fill, in: RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius))
        .overlay(
            RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius)
                .stroke(borderColor, lineWidth: Spacing.pixel)
        )
        .opacity(plugin.selected || isDetected ? 1.0 : OnboardingMetrics.themeOpacityUnselected)
        .anatomyPart("onboarding.aiPluginCard", text: plugin.name, font: .emphasis)
    }

    // MARK: - Apple Intelligence

    private var appleIntelligenceRow: some View {
        let apple = ai.appleIntelligence
        let isUnavailable = apple.status == 2
        let isChecking = apple.status == 0
        let borderColor = apple.selected
            ? theme.roleColor(.focus).opacity(OnboardingMetrics.choiceSelectedBorderOpacity)
            : theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity)
        let labelText = (apple.label.isEmpty || apple.label == "Use Apple Intelligence as default")
            ? "Apple Intelligence (On Device)"
            : apple.label

        return HStack(alignment: .center, spacing: Spacing.md) {
            VStack(alignment: .leading, spacing: Spacing.hairline) {
                Text(labelText)
                    .font(Typography.font(.emphasis, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.text))
                if isUnavailable {
                    Text(apple.reason.isEmpty ? "○ Unavailable on this Mac" : "○ \(apple.reason)")
                        .font(Typography.font(.small))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .fixedSize(horizontal: false, vertical: true)
                } else if isChecking {
                    HStack(spacing: Spacing.xs) {
                        StateMark(state: .working, color: theme.roleColor(.textMuted))
                            .frame(width: OnboardingMetrics.workingMarkSize, height: OnboardingMetrics.workingMarkSize)
                        Text("Checking availability…")
                            .font(Typography.font(.small))
                            .foregroundStyle(theme.roleColor(.textMuted))
                    }
                } else {
                    let subtitle = apple.sourceLabel.isEmpty
                        ? "On-device model for new conversations"
                        : apple.sourceLabel
                    Text(subtitle)
                        .font(Typography.font(.small))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if apple.canToggle {
                Button {
                    sendAction?(.setAppleIntelligence(!apple.selected))
                } label: {
                    HStack(spacing: Spacing.xs) {
                        if apple.selected {
                            Image(systemName: "checkmark")
                                .font(Typography.font(.caption, weight: .bold))
                        }
                        Text(apple.selected ? "Default" : "Use default")
                            .font(Typography.font(.body, weight: .medium))
                    }
                    .foregroundStyle(apple.selected ? theme.roleColor(.surfaceBar) : theme.roleColor(.text))
                    .padding(.horizontal, Spacing.md + Spacing.hairline)
                    .frame(height: OnboardingMetrics.compactButtonHeight)
                    .background(
                        apple.selected ? theme.roleColor(.focus) : theme.roleColor(.surfaceBar),
                        in: RoundedRectangle(cornerRadius: Radius.md)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: Radius.md)
                            .stroke(
                                apple.selected
                                    ? theme.roleColor(.focus)
                                    : theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity),
                                lineWidth: Spacing.pixel
                            )
                    )
                }
                .buttonStyle(.plain)
                .pointingHandCursor(isEnabled: true)
                .id(OnboardingKeyboardController.Control.appleIntelligence)
                .onboardingFocusRing(
                    active: keyboard.focusedControl == .appleIntelligence,
                    cornerRadius: Radius.md,
                    color: theme.roleColor(.focus)
                )
                .accessibilityLabel(labelText)
                .accessibilityValue(apple.selected ? "Selected" : "Off")
                .accessibilityAddTraits(apple.selected ? .isSelected : [])
            } else if isUnavailable {
                Text("Unavailable")
                    .font(Typography.font(.small))
                    .foregroundStyle(theme.roleColor(.textMuted))
            } else if !apple.sourceLabel.isEmpty {
                Text("Locked")
                    .font(Typography.font(.small))
                    .foregroundStyle(theme.roleColor(.textMuted))
            }
        }
        .padding(.horizontal, OnboardingMetrics.stepPaddingH + Spacing.hairline)
        .padding(.vertical, OnboardingMetrics.stepPaddingV + Spacing.hairline)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            apple.selected
                ? theme.roleColor(.focus).opacity(OnboardingMetrics.selectedFillOpacity)
                : theme.roleColor(.surface),
            in: RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius)
        )
        .overlay(
            RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius)
                .stroke(borderColor, lineWidth: Spacing.pixel)
        )
        .opacity(isUnavailable ? OnboardingMetrics.themeOpacityUnselected : 1.0)
        .anatomyPart("onboarding.appleIntelligence", text: labelText, font: .emphasis)
    }

    // MARK: - ChatGPT OAuth

    static func visibleOAuthError(for oauth: OnboardingOAuthState) -> String? {
        if !oauth.error.isEmpty {
            return oauth.error
        }
        if oauth.status == 3 {
            return "Browser sign-in timed out or was cancelled. Try again to open your browser."
        }
        return nil
    }

    private var oauthRow: some View {
        let oauth = ai.oauth
        let isWaiting = oauth.status == 1
        let isSignedIn = oauth.status == 2
        let isFailed = oauth.status == 3
        let visibleError = Self.visibleOAuthError(for: oauth)
        let borderColor: Color = {
            if isFailed || visibleError != nil { return theme.roleColor(.failure).opacity(OnboardingMetrics.errorBorderOpacity) }
            if isWaiting { return theme.roleColor(.focus).opacity(OnboardingMetrics.choiceSelectedBorderOpacity) }
            if isSignedIn { return theme.roleColor(.done).opacity(OnboardingMetrics.choiceSelectedBorderOpacity) }
            return theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity)
        }()
        let actionLabel: String = {
            if !oauth.actionLabel.isEmpty { return oauth.actionLabel }
            switch oauth.status {
            case 1: return "Cancel"
            case 2: return "Sign out"
            case 3: return "Retry sign-in"
            default: return "Sign in"
            }
        }()

        return VStack(alignment: .leading, spacing: Spacing.md) {
            HStack(alignment: .center, spacing: Spacing.md) {
                VStack(alignment: .leading, spacing: Spacing.hairline) {
                    Text("ChatGPT OAuth")
                        .font(Typography.font(.emphasis, weight: .semibold))
                        .foregroundStyle(theme.roleColor(.text))

                    if isWaiting {
                        HStack(spacing: Spacing.sm) {
                            StateMark(state: .working, color: theme.roleColor(.focus))
                                .frame(width: OnboardingMetrics.workingMarkSize, height: OnboardingMetrics.workingMarkSize)
                            Text("Waiting for browser sign-in…")
                                .font(Typography.font(.small))
                                .foregroundStyle(theme.roleColor(.textMuted))
                        }
                    } else if isSignedIn {
                        Text("✓ \(oauth.statusLabel.isEmpty ? "Signed in" : oauth.statusLabel)")
                            .font(Typography.font(.small, weight: .medium))
                            .foregroundStyle(theme.roleColor(.done))
                    } else if !isFailed {
                        Text(oauth.statusLabel.isEmpty ? "Not connected" : oauth.statusLabel)
                            .font(Typography.font(.small))
                            .foregroundStyle(theme.roleColor(.textMuted))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    switch oauth.status {
                    case 1: sendAction?(.oauthCancel)
                    case 2: sendAction?(.oauthSignOut)
                    default: sendAction?(.oauthStart)
                    }
                } label: {
                    Text(actionLabel)
                        .font(Typography.font(.body, weight: .medium))
                        .foregroundStyle(isWaiting ? theme.roleColor(.textMuted) : theme.roleColor(.text))
                        .padding(.horizontal, Spacing.md + Spacing.hairline)
                        .frame(height: OnboardingMetrics.compactButtonHeight)
                        .background(
                            isWaiting ? Color.clear : theme.roleColor(.surfaceBar),
                            in: RoundedRectangle(cornerRadius: Radius.md)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: Radius.md)
                                .stroke(
                                    theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity),
                                    lineWidth: isWaiting ? 0 : Spacing.pixel
                                )
                        )
                }
                .buttonStyle(.plain)
                .pointingHandCursor(isEnabled: true)
                .id(OnboardingKeyboardController.Control.oauthAction)
                .onboardingFocusRing(
                    active: keyboard.focusedControl == .oauthAction,
                    cornerRadius: Radius.md,
                    color: theme.roleColor(.focus)
                )
                .accessibilityLabel("ChatGPT OAuth: \(actionLabel)")
                .anatomyPart("onboarding.oauthAction", text: actionLabel, font: .body)
            }

            if let visibleError {
                inlineErrorBanner(visibleError)
            }
        }
        .padding(.horizontal, OnboardingMetrics.stepPaddingH + Spacing.hairline)
        .padding(.vertical, OnboardingMetrics.stepPaddingV + Spacing.hairline)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.roleColor(.surface), in: RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius))
        .overlay(
            RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius)
                .stroke(borderColor, lineWidth: Spacing.pixel)
        )
        .anatomyPart("onboarding.oauthRow", text: "ChatGPT OAuth", font: .emphasis)
    }

    // MARK: - Direct API Keys

    private var apiKeysRow: some View {
        let savedSummary = ai.savedApiKeys.map(\.providerLabel).joined(separator: ", ")
        let hasSaved = !ai.savedApiKeys.isEmpty
        let formVisible = !hasSaved || keyboard.showAddApiKeyForm

        return VStack(alignment: .leading, spacing: Spacing.md) {
            HStack(alignment: .center, spacing: Spacing.md) {
                VStack(alignment: .leading, spacing: Spacing.hairline) {
                    Text("Direct API keys")
                        .font(Typography.font(.emphasis, weight: .semibold))
                        .foregroundStyle(theme.roleColor(.text))
                    if !savedSummary.isEmpty {
                        Text("● \(savedSummary) saved")
                            .font(Typography.font(.small))
                            .foregroundStyle(theme.roleColor(.done))
                    } else {
                        Text("Stored write-only in credentials.json.")
                            .font(Typography.font(.small))
                            .foregroundStyle(theme.roleColor(.textMuted))
                    }
                }
                Spacer(minLength: 0)
                if hasSaved {
                    Button {
                        keyboard.toggleAddApiKeyForm()
                    } label: {
                        Text(keyboard.showAddApiKeyForm ? "Hide" : "+ Add another")
                            .font(Typography.font(.body, weight: .medium))
                            .foregroundStyle(theme.roleColor(.textMuted))
                            .padding(.horizontal, Spacing.md + Spacing.hairline)
                            .frame(height: OnboardingMetrics.compactButtonHeight)
                            .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.md))
                            .overlay(
                                RoundedRectangle(cornerRadius: Radius.md)
                                    .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity), lineWidth: Spacing.pixel)
                            )
                    }
                    .buttonStyle(.plain)
                    .pointingHandCursor(isEnabled: true)
                    .id(OnboardingKeyboardController.Control.apiKeyAddToggle)
                    .onboardingFocusRing(
                        active: keyboard.focusedControl == .apiKeyAddToggle,
                        cornerRadius: Radius.md,
                        color: theme.roleColor(.focus)
                    )
                }
            }

            if formVisible {
                if !ai.apiKeyProviders.isEmpty {
                    HStack(spacing: 0) {
                        ForEach(Array(ai.apiKeyProviders.enumerated()), id: \.element.id) { index, provider in
                            let isSelected = provider.id == activeProviderID
                            let segmentShape = UnevenRoundedRectangle(
                                topLeadingRadius: index == 0 ? Radius.md : 0,
                                bottomLeadingRadius: index == 0 ? Radius.md : 0,
                                bottomTrailingRadius: index == ai.apiKeyProviders.count - 1 ? Radius.md : 0,
                                topTrailingRadius: index == ai.apiKeyProviders.count - 1 ? Radius.md : 0
                            )
                            if index > 0 {
                                Rectangle()
                                    .fill(theme.roleColor(.border).opacity(OnboardingMetrics.subtleBorderOpacity))
                                    .frame(width: Spacing.pixel)
                            }
                            Button {
                                selectedApiKeyProviderID = provider.id
                            } label: {
                                Text(provider.label)
                                    .font(Typography.font(.body, weight: .medium))
                                    .foregroundStyle(isSelected ? theme.roleColor(.surfaceBar) : theme.roleColor(.textMuted))
                                    .padding(.horizontal, Spacing.md + Spacing.hairline)
                                    .frame(maxHeight: .infinity)
                                    .background(isSelected ? theme.roleColor(.focus) : Color.clear, in: segmentShape)
                                    .contentShape(segmentShape)
                            }
                            .buttonStyle(.plain)
                            .pointingHandCursor(isEnabled: true)
                            .id(OnboardingKeyboardController.Control.apiKeyProvider(provider.id))
                            .onboardingFocusRing(
                                active: keyboard.focusedControl == .apiKeyProvider(provider.id),
                                cornerRadius: Radius.md,
                                color: theme.roleColor(.focus)
                            )
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                    .frame(height: OnboardingMetrics.segmentedHeight)
                    .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.md))
                    .overlay(
                        RoundedRectangle(cornerRadius: Radius.md)
                            .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity), lineWidth: Spacing.pixel)
                            .allowsHitTesting(false)
                    )
                    .fixedSize(horizontal: true, vertical: false)
                }

                HStack(spacing: Spacing.md) {
                    OnboardingSecureTextField(
                        text: $apiKeyDraft,
                        placeholder: activeProvider?.placeholder ?? "API key",
                        font: NSFont.monospacedSystemFont(ofSize: Typography.Step.body.rawValue, weight: .regular),
                        textColor: NSColor(theme.roleColor(.text)),
                        placeholderColor: NSColor(theme.roleColor(.textMuted)),
                        alignment: .left,
                        wantsFocus: keyboard.focusedControl == .apiKeyField,
                        focusRequestID: keyboard.aiFieldFocusRequestID,
                        accessibilityLabel: "\(activeProvider?.label ?? "API") key",
                        accessibilityIdentifier: "onboarding.apiKeyField",
                        onFocusChange: { editing in
                            if editing {
                                keyboard.focusedControl = .apiKeyField
                            }
                            sendAction?(.aiInputFocus(editing))
                        },
                        onTextChange: nil,
                        onSubmit: {
                            submitApiKey()
                            sendAction?(.aiInputFocus(false))
                        },
                        onCancel: {
                            keyboard.focusedControl = nil
                            sendAction?(.aiInputFocus(false))
                        },
                        onTab: { backward in
                            sendAction?(.aiInputFocus(false))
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
                                keyboard.focusedControl == .apiKeyField
                                    ? theme.roleColor(.focus).opacity(OnboardingMetrics.selectedBorderOpacity)
                                    : theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity),
                                lineWidth: Spacing.pixel
                            )
                    )
                    .id(OnboardingKeyboardController.Control.apiKeyField)
                    .onboardingFocusRing(
                        active: keyboard.focusedControl == .apiKeyField,
                        cornerRadius: Radius.md,
                        color: theme.roleColor(.focus)
                    )

                    Button {
                        submitApiKey()
                    } label: {
                        Text("Save key")
                            .font(Typography.font(.body, weight: .medium))
                            .foregroundStyle(hasNonEmptyApiKeyDraft ? theme.roleColor(.text) : theme.roleColor(.textMuted))
                            .padding(.horizontal, Spacing.md + Spacing.hairline)
                            .frame(height: OnboardingMetrics.segmentedHeight)
                            .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.md))
                            .overlay(
                                RoundedRectangle(cornerRadius: Radius.md)
                                    .stroke(
                                        theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity),
                                        lineWidth: Spacing.pixel
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(!hasNonEmptyApiKeyDraft)
                    .pointingHandCursor(isEnabled: hasNonEmptyApiKeyDraft)
                    .fixedSize(horizontal: true, vertical: false)
                    .id(OnboardingKeyboardController.Control.apiKeySave)
                    .onboardingFocusRing(
                        active: keyboard.focusedControl == .apiKeySave,
                        cornerRadius: Radius.md,
                        color: theme.roleColor(.focus)
                    )
                    .accessibilityLabel("Save key")
                    .anatomyPart("onboarding.apiKeySave", text: "Save key", font: .body)
                }
            }

            if !ai.savedApiKeys.isEmpty {
                HomeWrapFlowLayout(horizontalSpacing: Spacing.sm, verticalSpacing: Spacing.xs) {
                    ForEach(ai.savedApiKeys, id: \.providerID) { saved in
                        savedApiKeyChip(saved)
                    }
                }
            }

            if formVisible && !ai.credentialsNote.isEmpty {
                Text(ai.credentialsNote)
                    .font(Typography.font(.small))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, OnboardingMetrics.stepPaddingH + Spacing.hairline)
        .padding(.vertical, OnboardingMetrics.stepPaddingV + Spacing.hairline)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.roleColor(.surface), in: RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius))
        .overlay(
            RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius)
                .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity), lineWidth: Spacing.pixel)
        )
        .anatomyPart("onboarding.apiKeysRow", text: "Direct API keys", font: .emphasis)
    }

    private func savedApiKeyChip(_ saved: OnboardingSavedApiKey) -> some View {
        let chipText = "\(saved.providerLabel) · \(saved.maskedValue)"
        return HStack(spacing: Spacing.sm) {
            Circle()
                .fill(theme.roleColor(.done))
                .frame(width: OnboardingMetrics.providerDotSize, height: OnboardingMetrics.providerDotSize)
            Text(chipText)
                .font(Typography.font(.small, design: .monospaced))
                .foregroundStyle(theme.roleColor(.text))
                .lineLimit(1)
            Button {
                sendAction?(.apiKeyDelete(providerID: saved.providerID))
            } label: {
                Image(systemName: "xmark")
                    .font(Typography.font(.caption, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .padding(Spacing.xs)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointingHandCursor(isEnabled: true)
            .id(OnboardingKeyboardController.Control.apiKeyDelete(saved.providerID))
            .onboardingFocusRing(
                active: keyboard.focusedControl == .apiKeyDelete(saved.providerID),
                cornerRadius: Radius.sm,
                color: theme.roleColor(.focus)
            )
            .accessibilityLabel("Remove \(saved.providerLabel) API key")
        }
        .padding(.horizontal, Spacing.md)
        .frame(height: OnboardingMetrics.compactButtonHeight)
        .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.md))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.md)
                .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity), lineWidth: Spacing.pixel)
        )
        .anatomyPart("onboarding.savedApiKeyChip", text: chipText, font: .small)
    }

    private func submitApiKey() {
        let trimmed = apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let providerID = activeProviderID
        apiKeyDraft = ""
        sendAction?(.apiKeySave(providerID: providerID, apiKey: trimmed))
    }

    // MARK: - Company LLM Gateway

    private var gatewayCard: some View {
        let gw = ai.gateway
        let isVerifying = gw.verifyStatus == 1
        let isVerified = gw.verifyStatus == 2
        let isFailed = gw.verifyStatus == 3
        let borderColor: Color = {
            if isFailed { return theme.roleColor(.failure).opacity(OnboardingMetrics.errorBorderOpacity) }
            if gw.expanded { return theme.roleColor(.focus).opacity(OnboardingMetrics.choiceSelectedBorderOpacity) }
            return theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity)
        }()

        return VStack(alignment: .leading, spacing: Spacing.md) {
            Button {
                sendAction?(.gatewayToggle(expanded: !gw.expanded))
            } label: {
                HStack(spacing: Spacing.md) {
                    ZStack {
                        RoundedRectangle(cornerRadius: Radius.sm)
                            .fill(gw.expanded ? theme.roleColor(.focus) : theme.roleColor(.surfaceBar))
                        RoundedRectangle(cornerRadius: Radius.sm)
                            .stroke(
                                gw.expanded
                                    ? theme.roleColor(.focus)
                                    : theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity),
                                lineWidth: Spacing.pixel
                            )
                        if gw.expanded {
                            Image(systemName: "checkmark")
                                .font(Typography.font(.caption, weight: .bold))
                                .foregroundStyle(theme.roleColor(.surfaceBar))
                        }
                    }
                    .frame(width: OnboardingMetrics.checkboxSize, height: OnboardingMetrics.checkboxSize)

                    Text("Add a company LLM gateway")
                        .font(Typography.font(.emphasis, weight: .semibold))
                        .foregroundStyle(theme.roleColor(.text))
                    Spacer(minLength: 0)
                    Image(systemName: gw.expanded ? "chevron.up" : "chevron.down")
                        .font(Typography.font(.small, weight: .semibold))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointingHandCursor(isEnabled: true)
            .id(OnboardingKeyboardController.Control.gatewayToggle)
            .onboardingFocusRing(
                active: keyboard.focusedControl == .gatewayToggle,
                cornerRadius: Radius.md,
                color: theme.roleColor(.focus)
            )
            .accessibilityLabel("Add a company LLM gateway")
            .accessibilityValue(gw.expanded ? "Expanded" : "Collapsed")

            if gw.hasExisting && !gw.existingGuidance.isEmpty {
                Text(gw.existingGuidance)
                    .font(Typography.font(.small))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .fixedSize(horizontal: false, vertical: true)
            }

            if gw.expanded {
                gatewayFields(gw, isVerifying: isVerifying, isVerified: isVerified, isFailed: isFailed)
            }
        }
        .padding(.horizontal, OnboardingMetrics.stepPaddingH + Spacing.hairline)
        .padding(.vertical, OnboardingMetrics.stepPaddingV + Spacing.hairline)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.roleColor(.surface), in: RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius))
        .overlay(
            RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius)
                .stroke(borderColor, lineWidth: Spacing.pixel)
        )
        .id("onboarding.gatewayCard")
        .anatomyPart("onboarding.gatewayCard", text: "Add a company LLM gateway", font: .emphasis)
    }

    @ViewBuilder
    private func gatewayFields(_ gw: OnboardingGateway, isVerifying: Bool, isVerified: Bool, isFailed: Bool) -> some View {
        let fieldsLayout = isNarrow
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.md))
            : AnyLayout(HStackLayout(alignment: .center, spacing: Spacing.md))

        fieldsLayout {
            OnboardingTextField(
                text: $gatewayNameDraft,
                placeholder: "work",
                font: NSFont.monospacedSystemFont(ofSize: Typography.Step.body.rawValue, weight: .regular),
                textColor: NSColor(theme.roleColor(.text)),
                placeholderColor: NSColor(theme.roleColor(.textMuted)),
                alignment: .left,
                wantsFocus: keyboard.focusedControl == .gatewayName,
                focusRequestID: keyboard.aiFieldFocusRequestID,
                accessibilityLabel: "Gateway name",
                accessibilityIdentifier: "onboarding.gatewayName",
                onFocusChange: { editing in
                    isGatewayNameEditing = editing
                    if editing { keyboard.focusedControl = .gatewayName }
                    sendAction?(.aiInputFocus(editing))
                },
                onTextChange: { newValue in
                    sendAction?(.gatewayUpdate(.setName(newValue)))
                },
                onSubmit: {
                    isGatewayNameEditing = false
                    sendAction?(.aiInputFocus(false))
                },
                onCancel: {
                    isGatewayNameEditing = false
                    keyboard.focusedControl = nil
                    sendAction?(.aiInputFocus(false))
                },
                onTab: { backward in
                    isGatewayNameEditing = false
                    sendAction?(.aiInputFocus(false))
                    keyboard.advanceFocus(backward: backward)
                }
            )
            .frame(height: Typography.Step.heading.rawValue)
            .padding(.horizontal, Spacing.md + Spacing.hairline)
            .frame(width: isNarrow ? nil : 120, height: OnboardingMetrics.segmentedHeight)
            .frame(maxWidth: isNarrow ? .infinity : nil)
            .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.md))
            .overlay(
                RoundedRectangle(cornerRadius: Radius.md)
                    .stroke(
                        keyboard.focusedControl == .gatewayName
                            ? theme.roleColor(.focus).opacity(OnboardingMetrics.selectedBorderOpacity)
                            : theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity),
                        lineWidth: Spacing.pixel
                    )
            )
            .id(OnboardingKeyboardController.Control.gatewayName)
            .onboardingFocusRing(
                active: keyboard.focusedControl == .gatewayName,
                cornerRadius: Radius.md,
                color: theme.roleColor(.focus)
            )

            OnboardingTextField(
                text: $gatewayBaseURLDraft,
                placeholder: "https://llm-proxy.company.internal/v1",
                font: NSFont.monospacedSystemFont(ofSize: Typography.Step.body.rawValue, weight: .regular),
                textColor: NSColor(theme.roleColor(.text)),
                placeholderColor: NSColor(theme.roleColor(.textMuted)),
                alignment: .left,
                wantsFocus: keyboard.focusedControl == .gatewayBaseURL,
                focusRequestID: keyboard.aiFieldFocusRequestID,
                accessibilityLabel: "Gateway base URL",
                accessibilityIdentifier: "onboarding.gatewayBaseURL",
                onFocusChange: { editing in
                    isGatewayBaseURLEditing = editing
                    if editing { keyboard.focusedControl = .gatewayBaseURL }
                    sendAction?(.aiInputFocus(editing))
                },
                onTextChange: { newValue in
                    Self.clearTokenOnURLChange(previousURL: ai.gateway.baseURL, newURL: newValue, tokenDraft: &gatewayTokenDraft)
                    sendAction?(.gatewayUpdate(.setBaseURL(newValue)))
                },
                onSubmit: {
                    isGatewayBaseURLEditing = false
                    sendAction?(.aiInputFocus(false))
                },
                onCancel: {
                    isGatewayBaseURLEditing = false
                    keyboard.focusedControl = nil
                    sendAction?(.aiInputFocus(false))
                },
                onTab: { backward in
                    isGatewayBaseURLEditing = false
                    sendAction?(.aiInputFocus(false))
                    keyboard.advanceFocus(backward: backward)
                }
            )
            .frame(height: Typography.Step.heading.rawValue)
            .padding(.horizontal, Spacing.md + Spacing.hairline)
            .frame(maxWidth: .infinity)
            .frame(height: OnboardingMetrics.segmentedHeight)
            .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.md))
            .overlay(
                RoundedRectangle(cornerRadius: Radius.md)
                    .stroke(
                        keyboard.focusedControl == .gatewayBaseURL
                            ? theme.roleColor(.focus).opacity(OnboardingMetrics.selectedBorderOpacity)
                            : theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity),
                        lineWidth: Spacing.pixel
                    )
            )
            .id(OnboardingKeyboardController.Control.gatewayBaseURL)
            .onboardingFocusRing(
                active: keyboard.focusedControl == .gatewayBaseURL,
                cornerRadius: Radius.md,
                color: theme.roleColor(.focus)
            )
        }

        OnboardingSecureTextField(
            text: $gatewayTokenDraft,
            placeholder: gw.hasToken ? "Bearer token staged (leave blank to keep)" : "Bearer token",
            font: NSFont.monospacedSystemFont(ofSize: Typography.Step.body.rawValue, weight: .regular),
            textColor: NSColor(theme.roleColor(.text)),
            placeholderColor: NSColor(theme.roleColor(.textMuted)),
            alignment: .left,
            wantsFocus: keyboard.focusedControl == .gatewayToken,
            focusRequestID: keyboard.aiFieldFocusRequestID,
            accessibilityLabel: "Gateway bearer token",
            accessibilityIdentifier: "onboarding.gatewayToken",
            onFocusChange: { editing in
                if editing { keyboard.focusedControl = .gatewayToken }
                sendAction?(.aiInputFocus(editing))
            },
            onTextChange: nil,
            onSubmit: {
                sendAction?(.aiInputFocus(false))
            },
            onCancel: {
                keyboard.focusedControl = nil
                sendAction?(.aiInputFocus(false))
            },
            onTab: { backward in
                sendAction?(.aiInputFocus(false))
                keyboard.advanceFocus(backward: backward)
            }
        )
        .frame(height: Typography.Step.heading.rawValue)
        .padding(.horizontal, Spacing.md + Spacing.hairline)
        .frame(maxWidth: .infinity)
        .frame(height: OnboardingMetrics.segmentedHeight)
        .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.md))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.md)
                .stroke(
                    keyboard.focusedControl == .gatewayToken
                        ? theme.roleColor(.focus).opacity(OnboardingMetrics.selectedBorderOpacity)
                        : theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity),
                    lineWidth: Spacing.pixel
                )
        )
        .id(OnboardingKeyboardController.Control.gatewayToken)
        .onboardingFocusRing(
            active: keyboard.focusedControl == .gatewayToken,
            cornerRadius: Radius.md,
            color: theme.roleColor(.focus)
        )

        Text("Bearer token saved only in credentials.json on Finish.")
            .font(Typography.font(.small))
            .foregroundStyle(theme.roleColor(.textMuted))
            .fixedSize(horizontal: false, vertical: true)

        HStack(spacing: Spacing.sm) {
            Spacer(minLength: 0)

            if gw.hasToken {
                Button {
                    clearGatewayToken()
                } label: {
                    Text("Clear token")
                        .font(Typography.font(.small, weight: .medium))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .padding(.horizontal, Spacing.md)
                        .frame(height: OnboardingMetrics.compactButtonHeight)
                        .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.md))
                        .overlay(
                            RoundedRectangle(cornerRadius: Radius.md)
                                .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity), lineWidth: Spacing.pixel)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: Radius.md))
                }
                .buttonStyle(.plain)
                .pointingHandCursor(isEnabled: true)
                .id(OnboardingKeyboardController.Control.gatewayClearToken)
                .onboardingFocusRing(
                    active: keyboard.focusedControl == .gatewayClearToken,
                    cornerRadius: Radius.md,
                    color: theme.roleColor(.focus)
                )
                .anatomyPart("onboarding.gatewayClearToken", text: "Clear token", font: .small)
            }

            if showDiscardGateway {
                Button {
                    discardGatewayDraft()
                } label: {
                    Text("Discard draft")
                        .font(Typography.font(.small, weight: .medium))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .padding(.horizontal, Spacing.md)
                        .frame(height: OnboardingMetrics.compactButtonHeight)
                        .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.md))
                        .overlay(
                            RoundedRectangle(cornerRadius: Radius.md)
                                .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity), lineWidth: Spacing.pixel)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: Radius.md))
                }
                .buttonStyle(.plain)
                .pointingHandCursor(isEnabled: true)
                .id(OnboardingKeyboardController.Control.gatewayDiscard)
                .onboardingFocusRing(
                    active: keyboard.focusedControl == .gatewayDiscard,
                    cornerRadius: Radius.md,
                    color: theme.roleColor(.focus)
                )
                .anatomyPart("onboarding.gatewayDiscard", text: "Discard draft", font: .small)
            }

            gatewayVerifyButton(gw, isVerifying: isVerifying, isVerified: isVerified, isFailed: isFailed)
        }

        if !gw.validationError.isEmpty {
            inlineErrorBanner(gw.validationError)
        }
        if !gw.verifyError.isEmpty {
            inlineErrorBanner(gw.verifyError)
        }

        if !gw.discoveredModels.isEmpty {
            discoveredModelsSection(gw.discoveredModels)
        }

        manualModelsSection(gw.manualModels)
    }

    @ViewBuilder
    private func gatewayVerifyButton(_ gw: OnboardingGateway, isVerifying: Bool, isVerified: Bool, isFailed: Bool) -> some View {
        if isVerifying {
            let verifyingLabel = isNarrow ? "Verifying…" : "Verifying /models…"
            HStack(spacing: Spacing.sm) {
                StateMark(state: .working, color: theme.roleColor(.textMuted))
                    .frame(width: OnboardingMetrics.workingMarkSize, height: OnboardingMetrics.workingMarkSize)
                Text(verifyingLabel)
                    .font(Typography.font(.small, weight: .medium))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, Spacing.md + Spacing.hairline)
            .frame(height: OnboardingMetrics.compactButtonHeight)
            .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.md))
            .overlay(
                RoundedRectangle(cornerRadius: Radius.md)
                    .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.rowBorderOpacity), lineWidth: Spacing.pixel)
            )
            .anatomyPart("onboarding.gatewayVerifying", text: verifyingLabel, font: .small)
        } else {
            let label = isVerified
                ? "✓ \(gw.discoveredModels.count) models"
                : (isFailed ? "Retry verify" : "Verify /models")
            let tint = isVerified ? theme.roleColor(.done) : (canVerifyGateway ? theme.roleColor(.text) : theme.roleColor(.textMuted))
            let fill = isVerified
                ? theme.roleColor(.done).opacity(OnboardingMetrics.badgeFillOpacity)
                : theme.roleColor(.surfaceBar)
            let border = isVerified
                ? theme.roleColor(.done).opacity(OnboardingMetrics.errorBorderOpacity)
                : theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity)

            Button {
                verifyGateway()
            } label: {
                Text(label)
                    .font(Typography.font(.small, weight: .medium))
                    .foregroundStyle(tint)
                    .padding(.horizontal, Spacing.md + Spacing.hairline)
                    .frame(height: OnboardingMetrics.compactButtonHeight)
                    .background(fill, in: RoundedRectangle(cornerRadius: Radius.md))
                    .overlay(
                        RoundedRectangle(cornerRadius: Radius.md)
                            .stroke(border, lineWidth: Spacing.pixel)
                    )
            }
            .buttonStyle(.plain)
            .disabled(!canVerifyGateway)
            .pointingHandCursor(isEnabled: canVerifyGateway)
            .fixedSize(horizontal: true, vertical: false)
            .id(OnboardingKeyboardController.Control.gatewayVerify)
            .onboardingFocusRing(
                active: keyboard.focusedControl == .gatewayVerify,
                cornerRadius: Radius.md,
                color: theme.roleColor(.focus)
            )
            .anatomyPart("onboarding.gatewayVerify", text: label, font: .small)
        }
    }

    static func clearTokenOnURLChange(previousURL: String, newURL: String, tokenDraft: inout String) {
        if previousURL.trimmingCharacters(in: .whitespacesAndNewlines) != newURL.trimmingCharacters(in: .whitespacesAndNewlines) {
            tokenDraft = ""
        }
    }

    static func verifyGatewayActions(
        localToken: String,
        hasStagedToken: Bool,
        canVerify: Bool,
        verifyStatus: UInt8
    ) -> [OnboardingView.Action] {
        let trimmed = localToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canVerify, verifyStatus != 1, !trimmed.isEmpty || hasStagedToken else {
            return []
        }
        var actions: [OnboardingView.Action] = []
        if !trimmed.isEmpty {
            actions.append(.gatewayUpdate(.setToken(trimmed)))
        }
        actions.append(.gatewayVerify)
        return actions
    }

    private func verifyGateway() {
        let actions = Self.verifyGatewayActions(
            localToken: gatewayTokenDraft,
            hasStagedToken: ai.gateway.hasToken,
            canVerify: ai.gateway.canVerify,
            verifyStatus: ai.gateway.verifyStatus
        )
        guard !actions.isEmpty else { return }
        gatewayTokenDraft = ""
        for action in actions {
            sendAction?(action)
        }
    }

    private func clearGatewayToken() {
        gatewayTokenDraft = ""
        sendAction?(.gatewayUpdate(.setToken("")))
    }

    private func discardGatewayDraft() {
        gatewayNameDraft = ""
        gatewayBaseURLDraft = ""
        gatewayTokenDraft = ""
        manualModelError = ""
        sendAction?(.gatewayDiscardDraft)
    }

    private func discoveredModelsSection(_ models: [OnboardingGatewayModel]) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text("DISCOVERED MODELS")
                .font(Typography.font(.caption, weight: .semibold))
                .foregroundStyle(theme.roleColor(.textMuted))
            ForEach(models, id: \.id) { model in
                Button {
                    sendAction?(.gatewayUpdate(.toggleModel(modelID: model.id, selected: !model.selected)))
                } label: {
                    HStack(spacing: Spacing.sm) {
                        Image(systemName: model.selected ? "checkmark.square.fill" : "square")
                            .font(Typography.font(.body))
                            .foregroundStyle(model.selected ? theme.roleColor(.focus) : theme.roleColor(.textMuted))
                        Text(model.id)
                            .font(Typography.font(.small, design: .monospaced))
                            .foregroundStyle(theme.roleColor(.text))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                        if model.tools {
                            Text("tools")
                                .font(Typography.font(.caption, design: .monospaced))
                                .foregroundStyle(theme.roleColor(.done))
                        }
                        if model.contextWindow > 0 {
                            Text("\(model.contextWindow) ctx / \(model.maxOutput) out")
                                .font(Typography.font(.caption, design: .monospaced))
                                .foregroundStyle(theme.roleColor(.textMuted))
                        }
                    }
                    .padding(.horizontal, Spacing.md)
                    .padding(.vertical, Spacing.xs)
                    .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.sm))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .pointingHandCursor(isEnabled: true)
                .id(OnboardingKeyboardController.Control.gatewayModel(model.id))
                .onboardingFocusRing(
                    active: keyboard.focusedControl == .gatewayModel(model.id),
                    cornerRadius: Radius.sm,
                    color: theme.roleColor(.focus)
                )
            }
        }
    }

    private func manualModelsSection(_ models: [OnboardingGatewayModel]) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            if !models.isEmpty {
                Text("MODEL SETTINGS")
                    .font(Typography.font(.caption, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.textMuted))
                ForEach(models, id: \.id) { model in
                    HStack(spacing: Spacing.sm) {
                        Text(model.id)
                            .font(Typography.font(.small, design: .monospaced))
                            .foregroundStyle(theme.roleColor(.text))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Text("ctx \(model.contextWindow) · out \(model.maxOutput)\(model.tools ? " · tools" : "")")
                            .font(Typography.font(.caption, design: .monospaced))
                            .foregroundStyle(theme.roleColor(.textMuted))
                        Button {
                            sendAction?(.gatewayUpdate(.removeManualModel(modelID: model.id)))
                        } label: {
                            Text(verbatim: "×")
                                .font(Typography.font(.body, weight: .semibold))
                                .foregroundStyle(theme.roleColor(.textMuted))
                        }
                        .buttonStyle(.plain)
                        .pointingHandCursor(isEnabled: true)
                        .id(OnboardingKeyboardController.Control.gatewayManualRemove(model.id))
                        .onboardingFocusRing(
                            active: keyboard.focusedControl == .gatewayManualRemove(model.id),
                            cornerRadius: Radius.sm,
                            color: theme.roleColor(.focus)
                        )
                        .accessibilityLabel("Remove manual model \(model.id)")
                    }
                    .padding(.horizontal, Spacing.md)
                    .padding(.vertical, Spacing.xs)
                    .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.sm))
                }
            }

            HStack(spacing: Spacing.sm) {
                compactTextField(
                    text: $manualModelID,
                    placeholder: "Model ID",
                    control: .gatewayManualID,
                    accessibilityLabel: "Manual model ID"
                )
                compactTextField(
                    text: $manualModelContext,
                    placeholder: "Context",
                    control: .gatewayManualContext,
                    accessibilityLabel: "Manual model context window"
                )
                .frame(width: 84)
                compactTextField(
                    text: $manualModelMaxOutput,
                    placeholder: "Max out",
                    control: .gatewayManualMaxOutput,
                    accessibilityLabel: "Manual model max output"
                )
                .frame(width: 84)

                Button {
                    manualModelTools.toggle()
                } label: {
                    Text(manualModelTools ? "Tools ✓" : "Tools")
                        .font(Typography.font(.caption, weight: .medium))
                        .foregroundStyle(manualModelTools ? theme.roleColor(.focus) : theme.roleColor(.textMuted))
                        .padding(.horizontal, Spacing.sm)
                        .frame(height: OnboardingMetrics.compactButtonHeight)
                        .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.sm))
                        .overlay(
                            RoundedRectangle(cornerRadius: Radius.sm)
                                .stroke(
                                    manualModelTools
                                        ? theme.roleColor(.focus).opacity(OnboardingMetrics.errorBorderOpacity)
                                        : theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity),
                                    lineWidth: Spacing.pixel
                                )
                        )
                }
                .buttonStyle(.plain)
                .pointingHandCursor(isEnabled: true)
                .id(OnboardingKeyboardController.Control.gatewayManualTools)
                .onboardingFocusRing(
                    active: keyboard.focusedControl == .gatewayManualTools,
                    cornerRadius: Radius.sm,
                    color: theme.roleColor(.focus)
                )

                Button {
                    submitManualModel()
                } label: {
                    Text("Add")
                        .font(Typography.font(.caption, weight: .semibold))
                        .foregroundStyle(theme.roleColor(.text))
                        .padding(.horizontal, Spacing.md)
                        .frame(height: OnboardingMetrics.compactButtonHeight)
                        .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.sm))
                        .overlay(
                            RoundedRectangle(cornerRadius: Radius.sm)
                                .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity), lineWidth: Spacing.pixel)
                        )
                }
                .buttonStyle(.plain)
                .pointingHandCursor(isEnabled: true)
                .id(OnboardingKeyboardController.Control.gatewayManualAdd)
                .onboardingFocusRing(
                    active: keyboard.focusedControl == .gatewayManualAdd,
                    cornerRadius: Radius.sm,
                    color: theme.roleColor(.focus)
                )
            }

            if !manualModelError.isEmpty {
                inlineErrorBanner(manualModelError)
            }
        }
    }

    private func compactTextField(
        text: Binding<String>,
        placeholder: String,
        control: OnboardingKeyboardController.Control,
        accessibilityLabel: String
    ) -> some View {
        OnboardingTextField(
            text: text,
            placeholder: placeholder,
            font: NSFont.monospacedSystemFont(ofSize: Typography.Step.small.rawValue, weight: .regular),
            textColor: NSColor(theme.roleColor(.text)),
            placeholderColor: NSColor(theme.roleColor(.textMuted)),
            alignment: .left,
            wantsFocus: keyboard.focusedControl == control,
            focusRequestID: keyboard.aiFieldFocusRequestID,
            accessibilityLabel: accessibilityLabel,
            onFocusChange: { editing in
                if editing { keyboard.focusedControl = control }
                sendAction?(.aiInputFocus(editing))
            },
            onTextChange: nil,
            onSubmit: {
                submitManualModel()
                sendAction?(.aiInputFocus(false))
            },
            onCancel: {
                keyboard.focusedControl = nil
                sendAction?(.aiInputFocus(false))
            },
            onTab: { backward in
                sendAction?(.aiInputFocus(false))
                keyboard.advanceFocus(backward: backward)
            }
        )
        .frame(height: Typography.Step.title.rawValue)
        .padding(.horizontal, Spacing.sm)
        .frame(height: OnboardingMetrics.compactButtonHeight)
        .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.sm))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.sm)
                .stroke(
                    keyboard.focusedControl == control
                        ? theme.roleColor(.focus).opacity(OnboardingMetrics.selectedBorderOpacity)
                        : theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity),
                    lineWidth: Spacing.pixel
                )
        )
        .id(control)
        .onboardingFocusRing(
            active: keyboard.focusedControl == control,
            cornerRadius: Radius.sm,
            color: theme.roleColor(.focus)
        )
    }

    private func submitManualModel() {
        let id = manualModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else {
            manualModelError = "Enter a model ID before adding."
            return
        }
        guard let ctx = UInt32(manualModelContext.trimmingCharacters(in: .whitespacesAndNewlines)),
              let maxOut = UInt32(manualModelMaxOutput.trimmingCharacters(in: .whitespacesAndNewlines)),
              ctx > 0,
              maxOut > 0,
              maxOut < ctx else {
            manualModelError = "Context window and max output must be positive integers with max output less than context window."
            return
        }
        manualModelError = ""
        sendAction?(.gatewayUpdate(.upsertManualModel(
            modelID: id,
            tools: manualModelTools,
            contextWindow: ctx,
            maxOutput: maxOut
        )))
        manualModelID = ""
        manualModelContext = ""
        manualModelMaxOutput = ""
    }

    // MARK: - Helpers

    private func inlineErrorBanner(_ message: String) -> some View {
        HStack(spacing: Spacing.md) {
            StateMark(state: .failed, color: theme.roleColor(.failure))
                .frame(width: Typography.Step.body.rawValue, height: Typography.Step.body.rawValue)
            Text(message)
                .font(Typography.font(.small))
                .foregroundStyle(theme.roleColor(.failure))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, Spacing.md + Spacing.hairline)
        .padding(.vertical, Spacing.sm + Spacing.pixel)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            theme.roleColor(.failure).opacity(OnboardingMetrics.errorFillOpacity),
            in: RoundedRectangle(cornerRadius: Radius.lg)
        )
        .anatomyPart("onboarding.aiInlineError", text: message, font: .small)
    }

    // MARK: - Right Column: config.exs Preview + Footnote

    private var previewColumn: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            if !configPreviewLines.isEmpty {
                OnboardingConfigPreviewCard(
                    lines: configPreviewLines,
                    keyboard: keyboard,
                    sendAction: sendAction,
                    autoScrollActive: true
                )
            }

            if !ai.configPreviewFootnote.isEmpty {
                Text(ai.configPreviewFootnote)
                    .font(Typography.font(.small))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Spacing.xs)
                    .anatomyPart("onboarding.aiConfigFootnote", text: ai.configPreviewFootnote, font: .small)
            }
        }
        .anatomyPart("onboarding.aiPreview")
    }
}

/// Native single-line secure AppKit text input registered with `EditorFocusPolicy`,
/// reusing `OnboardingTextField.Coordinator` so responder ownership stays centralized.
struct OnboardingSecureTextField: NSViewRepresentable {
    @Environment(\.editorFocusPolicy) private var focusPolicy
    @Binding var text: String
    let placeholder: String
    let font: NSFont
    let textColor: NSColor
    let placeholderColor: NSColor
    let alignment: NSTextAlignment
    let wantsFocus: Bool
    var focusRequestID: Int = 0
    var accessibilityLabel: String = ""
    var accessibilityIdentifier: String = ""
    var onFocusChange: ((Bool) -> Void)?
    var onTextChange: ((String) -> Void)?
    var onSubmit: (() -> Void)?
    var onCancel: (() -> Void)?
    var onTab: ((Bool) -> Void)?

    func makeCoordinator() -> OnboardingTextField.Coordinator {
        OnboardingTextField.Coordinator(
            text: $text,
            onFocusChange: onFocusChange,
            onTextChange: onTextChange,
            onSubmit: onSubmit,
            onCancel: onCancel,
            onTab: onTab
        )
    }

    func makeNSView(context: Context) -> OnboardingNSSecureTextField {
        let field = OnboardingNSSecureTextField()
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
        context.coordinator.reconcileFocusPolicy(focusPolicy, field: field, wantsFocus: wantsFocus, focusRequestID: focusRequestID)
        return field
    }

    func updateNSView(_ field: OnboardingNSSecureTextField, context: Context) {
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
        coordinator.reconcileTextIfIdle(field: field, nextText: text)
        coordinator.reconcileFocusPolicy(focusPolicy, field: field, wantsFocus: wantsFocus, focusRequestID: focusRequestID)
    }

    static func dismantleNSView(_ field: OnboardingNSSecureTextField, coordinator: OnboardingTextField.Coordinator) {
        let wasEditing = coordinator.isEditing || field.currentEditor() != nil
        coordinator.retire()
        coordinator.focusPolicy?.unregisterLocalTextField(field)
        if wasEditing {
            field.window?.endEditing(for: field)
            coordinator.focusPolicy?.nativeTextEditingDidEnd()
        }
    }
}

final class OnboardingNSSecureTextField: NSSecureTextField {
    weak var focusCoordinator: OnboardingTextField.Coordinator?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        focusCoordinator?.focusPolicy?.nativeLocalTextFieldDidAttach(self)
    }
}
