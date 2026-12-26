/// Step 5 (`Extras`) and live `ON FINISH` checklist of the `Servus.` onboarding wizard matching `design/boards/Chrome_Onboarding_Full.dc.html` (#6179).
///
/// Uses `ThemeColors` semantic roles, `OnboardingMetrics`, `Spacing`, `Radius`, and `Typography` tokens exclusively.
/// Never uses literal state words (always `SpineState.failed.word`), colour literals, or `@Environment(\.colorScheme)`.

import MingaProtocol
import SwiftUI

struct OnboardingExtrasStepView: View {
    let extras: OnboardingExtrasSection
    let finish: OnboardingFinishResult
    let configPreviewLines: [OnboardingConfigPreviewLine]
    let contentWidth: CGFloat
    let isNarrow: Bool
    var isFinishRunning: Bool = false
    var isExtrasLocked: Bool = false
    let keyboard: OnboardingKeyboardController
    let sendAction: ViewActionHandler<OnboardingView.Action>?

    @Environment(\.themeColors) private var theme

    private static let fallbackSandboxTooltip = "OS sandboxing confines agent shell commands using Seatbelt (sandbox-exec) on macOS or Bubblewrap (bwrap) on Linux."

    /// Resolves the visually selected source segment so a disabled `Hex` option is never highlighted.
    static func displayedExtensionSource(for extras: OnboardingExtrasSection) -> UInt8 {
        extras.extensions.contains(where: \.supportsHex) ? extras.extensionSource : 1
    }

    private var anyExtensionSupportsHex: Bool {
        extras.extensions.contains(where: \.supportsHex)
    }

    var body: some View {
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
        .anatomyPart("onboarding.extrasStep")
    }

    // MARK: - Left Column

    private var formColumn: some View {
        VStack(alignment: .leading, spacing: OnboardingMetrics.sectionGap) {
            VStack(alignment: .leading, spacing: Spacing.hairline) {
                Text("Final touches and safety defaults")
                    .font(Typography.font(.heading, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.text))
                Text("Review your shell command, agent safety posture, and optional editor extensions before launching Home.")
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .fixedSize(horizontal: false, vertical: true)
            }

            topCardsRow
            extensionsCard
        }
        .anatomyPart("onboarding.extrasForm")
    }

    // MARK: - Row 1: Two Side-by-Side Compact Cards

    @ViewBuilder
    private var topCardsRow: some View {
        if isNarrow {
            VStack(alignment: .leading, spacing: Spacing.lg) {
                installCliCard
                agentSafetyCard
            }
        } else {
            HStack(alignment: .top, spacing: Spacing.lg) {
                installCliCard
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                agentSafetyCard
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var installCliCard: some View {
        let locked = isExtrasLocked || isFinishRunning
        let alreadyInstalled = extras.cliAlreadyInstalled
        let plainNote = extras.cliStatusNote.replacingOccurrences(of: "`", with: "")
        let showStatusNote = alreadyInstalled || (!plainNote.isEmpty && !plainNote.hasPrefix("Checking"))

        return VStack(alignment: .leading, spacing: Spacing.md) {
            HStack(alignment: .center, spacing: Spacing.md) {
                Text("Install minga CLI")
                    .font(Typography.font(.emphasis, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.text))
                    .lineLimit(1)

                Spacer(minLength: 0)

                if alreadyInstalled {
                    HStack(spacing: Spacing.xs) {
                        Image(systemName: "checkmark")
                            .font(Typography.font(.caption, weight: .bold))
                        Text("Installed")
                            .font(Typography.font(.caption, weight: .semibold))
                    }
                    .foregroundStyle(theme.roleColor(.done))
                    .padding(.horizontal, Spacing.sm)
                    .padding(.vertical, Spacing.hairline)
                    .background(
                        theme.roleColor(.done).opacity(OnboardingMetrics.badgeFillOpacity),
                        in: Capsule()
                    )
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("minga CLI already installed")
                    .anatomyPart("onboarding.cliInstalledBadge", text: "Installed", font: .caption)
                } else {
                    Button {
                        sendAction?(.setInstallCli(!extras.installCli))
                    } label: {
                        checkboxIndicator(checked: extras.installCli)
                            .padding(Spacing.hairline)
                            .contentShape(RoundedRectangle(cornerRadius: Radius.sm))
                    }
                    .buttonStyle(.plain)
                    .disabled(locked)
                    .pointingHandCursor(isEnabled: !locked)
                    .id(OnboardingKeyboardController.Control.installCli)
                    .onboardingFocusRing(
                        active: keyboard.focusedControl == .installCli,
                        cornerRadius: Radius.sm,
                        color: theme.roleColor(.focus)
                    )
                    .accessibilityLabel("Install minga CLI")
                    .accessibilityValue(extras.installCli ? "On" : "Off")
                    .accessibilityAddTraits(extras.installCli ? .isSelected : [])
                    .anatomyPart("onboarding.installCliToggle")
                }
            }

            if alreadyInstalled {
                Text(plainNote.isEmpty ? "The minga launcher is already on PATH and will be left untouched." : plainNote)
                    .font(Typography.font(.small))
                    .foregroundStyle(theme.roleColor(.done))
                    .fixedSize(horizontal: false, vertical: true)
                    .anatomyPart("onboarding.cliStatusNote", text: plainNote, font: .small)
            } else {
                cliInstallDescription
                    .font(Typography.font(.small))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .fixedSize(horizontal: false, vertical: true)

                if showStatusNote {
                    Text(plainNote)
                        .font(Typography.font(.caption))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .fixedSize(horizontal: false, vertical: true)
                        .anatomyPart("onboarding.cliStatusNote", text: plainNote, font: .caption)
                }
            }
        }
        .padding(OnboardingMetrics.cardPadding)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(theme.roleColor(.surface), in: RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius))
        .overlay(
            RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius)
                .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.cardBorderOpacity), lineWidth: Spacing.pixel)
        )
        .anatomyPart("onboarding.installCliCard")
    }

    private var cliInstallDescription: Text {
        var text = AttributedString("Symlinks minga into PATH for ")
        var dotCmd = AttributedString("minga .")
        dotCmd.font = Typography.font(.small, design: .monospaced)
        dotCmd.foregroundColor = theme.roleColor(.text)
        var mcpCmd = AttributedString("minga mcp")
        mcpCmd.font = Typography.font(.small, design: .monospaced)
        mcpCmd.foregroundColor = theme.roleColor(.text)
        text.append(dotCmd)
        text.append(AttributedString(" and "))
        text.append(mcpCmd)
        text.append(AttributedString("."))
        return Text(text)
    }

    private var agentSafetyCard: some View {
        let locked = isExtrasLocked || isFinishRunning
        let isPreservedAll = extras.approvalMode == 2
        let tooltipText = (extras.sandboxTooltip.isEmpty ? Self.fallbackSandboxTooltip : extras.sandboxTooltip)
            .replacingOccurrences(of: "`", with: "")
        let sandboxNote = extras.sandboxStatusNote.replacingOccurrences(of: "`", with: "")
        let showUnavailableNotice = !extras.sandboxAvailable && !sandboxNote.isEmpty && !sandboxNote.hasPrefix("Checking")

        return VStack(alignment: .leading, spacing: Spacing.md) {
            HStack(alignment: .center, spacing: Spacing.sm) {
                Text("Agent safety")
                    .font(Typography.font(.emphasis, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.text))
                    .lineLimit(1)

                Spacer(minLength: 0)

                HStack(spacing: Spacing.xs) {
                    Button {
                        sendAction?(.setSandboxEnabled(!extras.sandboxEnabled))
                    } label: {
                        HStack(spacing: Spacing.xs + Spacing.hairline) {
                            checkboxIndicator(checked: extras.sandboxEnabled)
                            Text("OS Sandbox")
                                .font(Typography.font(.small, weight: .medium))
                                .foregroundStyle(theme.roleColor(.textMuted))
                                .lineLimit(1)
                        }
                        .contentShape(RoundedRectangle(cornerRadius: Radius.sm))
                    }
                    .buttonStyle(.plain)
                    .disabled(locked)
                    .pointingHandCursor(isEnabled: !locked)
                    .id(OnboardingKeyboardController.Control.sandboxEnabled)
                    .onboardingFocusRing(
                        active: keyboard.focusedControl == .sandboxEnabled,
                        cornerRadius: Radius.sm,
                        color: theme.roleColor(.focus)
                    )
                    .accessibilityLabel("OS Sandbox")
                    .accessibilityValue(extras.sandboxEnabled ? "On" : "Off")
                    .accessibilityAddTraits(extras.sandboxEnabled ? .isSelected : [])
                    .anatomyPart("onboarding.sandboxToggle", text: "OS Sandbox", font: .small)

                    Image(systemName: "info.circle")
                        .font(Typography.font(.emphasis, weight: .light))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .frame(width: Typography.Step.emphasis.rawValue, height: Typography.Step.emphasis.rawValue)
                        .help(tooltipText)
                        .accessibilityLabel("About OS Sandbox: \(tooltipText)")
                        .anatomyPart("onboarding.sandboxInfo")
                }
                .fixedSize(horizontal: true, vertical: false)
            }

            HStack(spacing: Spacing.sm) {
                approvalButton(mode: 0, label: "Autonomous", locked: locked)
                approvalButton(mode: 1, label: "Ask before writes", locked: locked)
            }

            if isPreservedAll {
                Text("Preserving your existing :all approval policy until you choose one above.")
                    .font(Typography.font(.caption))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .fixedSize(horizontal: false, vertical: true)
                    .anatomyPart("onboarding.approvalPreservedNote", text: "Preserving your existing :all approval policy", font: .caption)
            }

            if showUnavailableNotice {
                HStack(alignment: .top, spacing: Spacing.sm) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(Typography.font(.caption, weight: .medium))
                        .foregroundStyle(theme.roleColor(.warning))
                        .padding(.top, Spacing.pixel)
                        .accessibilityHidden(true)
                    Text(sandboxNote)
                        .font(Typography.font(.caption))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, Spacing.md)
                .padding(.vertical, Spacing.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    theme.roleColor(.warning).opacity(OnboardingMetrics.tagFillOpacity),
                    in: RoundedRectangle(cornerRadius: Radius.md)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.md)
                        .stroke(theme.roleColor(.warning).opacity(OnboardingMetrics.errorBorderOpacity), lineWidth: Spacing.pixel)
                )
                .anatomyPart("onboarding.sandboxUnavailableNotice", text: sandboxNote, font: .caption)
            }
        }
        .padding(OnboardingMetrics.cardPadding)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(theme.roleColor(.surface), in: RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius))
        .overlay(
            RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius)
                .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.cardBorderOpacity), lineWidth: Spacing.pixel)
        )
        .anatomyPart("onboarding.agentSafetyCard")
    }

    private func approvalButton(mode: UInt8, label: String, locked: Bool) -> some View {
        let isSelected = extras.approvalMode == mode
        return Button {
            sendAction?(.setAgentApproval(mode))
        } label: {
            Text(label)
                .font(Typography.font(.small, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? theme.roleColor(.surfaceBar) : theme.roleColor(.textMuted))
                .lineLimit(1)
                .padding(.horizontal, Spacing.md)
                .frame(maxWidth: .infinity)
                .frame(height: OnboardingMetrics.segmentedHeight)
                .background(
                    isSelected ? theme.roleColor(.focus) : theme.roleColor(.surfaceBar),
                    in: RoundedRectangle(cornerRadius: Radius.md)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.md)
                        .stroke(
                            isSelected ? theme.roleColor(.focus) : theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity),
                            lineWidth: Spacing.pixel
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: Radius.md))
        }
        .buttonStyle(.plain)
        .disabled(locked)
        .pointingHandCursor(isEnabled: !locked)
        .id(OnboardingKeyboardController.Control.approvalMode(mode))
        .onboardingFocusRing(
            active: keyboard.focusedControl == .approvalMode(mode),
            cornerRadius: Radius.md,
            color: theme.roleColor(.focus)
        )
        .accessibilityLabel("Agent safety: \(label)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .anatomyPart("onboarding.approvalMode", text: label, font: .small)
    }

    // MARK: - Row 2: Optional Editor Extensions Card

    private var extensionsCard: some View {
        let locked = isExtrasLocked || isFinishRunning
        let headerLayout = isNarrow
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.sm))
            : AnyLayout(HStackLayout(alignment: .center, spacing: Spacing.md))

        return VStack(alignment: .leading, spacing: Spacing.md) {
            headerLayout {
                Text("Optional editor extensions")
                    .font(Typography.font(.emphasis, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.text))
                    .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: Spacing.sm) {
                    Text("Install via")
                        .font(Typography.font(.small))
                        .foregroundStyle(theme.roleColor(.textMuted))
                    extensionSourceSegmentedControl(locked: locked)
                }
                .fixedSize(horizontal: true, vertical: false)
            }

            VStack(alignment: .leading, spacing: Spacing.sm) {
                ForEach(extras.extensions, id: \.id) { ext in
                    extensionRow(ext, locked: locked)
                }
            }
            .anatomyPart("onboarding.extensionsList")

            if (extras.extensionSource == 0 || !anyExtensionSupportsHex), let note = hexLimitationFootnote {
                Text(note)
                    .font(Typography.font(.caption))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .fixedSize(horizontal: false, vertical: true)
                    .anatomyPart("onboarding.extensionsSourceNote", text: note, font: .caption)
            }
        }
        .padding(OnboardingMetrics.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.roleColor(.surface), in: RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius))
        .overlay(
            RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius)
                .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.cardBorderOpacity), lineWidth: Spacing.pixel)
        )
        .anatomyPart("onboarding.extensionsCard")
    }

    private func extensionSourceSegmentedControl(locked: Bool) -> some View {
        let displayedSource = Self.displayedExtensionSource(for: extras)
        let sources: [(value: UInt8, label: String, available: Bool)] = [
            (0, "Hex", anyExtensionSupportsHex),
            (1, "Git", true),
        ]

        return HStack(spacing: 0) {
            ForEach(Array(sources.enumerated()), id: \.element.value) { index, item in
                let isSelected = item.available && displayedSource == item.value
                let enabled = !locked && item.available
                let segmentShape = UnevenRoundedRectangle(
                    topLeadingRadius: index == 0 ? Radius.md : 0,
                    bottomLeadingRadius: index == 0 ? Radius.md : 0,
                    bottomTrailingRadius: index == sources.count - 1 ? Radius.md : 0,
                    topTrailingRadius: index == sources.count - 1 ? Radius.md : 0
                )
                if index > 0 {
                    Rectangle()
                        .fill(theme.roleColor(.border).opacity(OnboardingMetrics.subtleBorderOpacity))
                        .frame(width: Spacing.pixel)
                }
                Button {
                    sendAction?(.setExtensionSource(item.value))
                } label: {
                    Text(item.label)
                        .font(Typography.font(.small, weight: .medium))
                        .foregroundStyle(
                            isSelected
                                ? theme.roleColor(.surfaceBar)
                                : (item.available ? theme.roleColor(.textMuted) : theme.roleColor(.textMuted).opacity(OnboardingMetrics.stepOpacityCompleted))
                        )
                        .padding(.horizontal, Spacing.md + Spacing.hairline)
                        .frame(maxHeight: .infinity)
                        .background(isSelected ? theme.roleColor(.focus) : Color.clear, in: segmentShape)
                        .contentShape(segmentShape)
                }
                .buttonStyle(.plain)
                .disabled(!enabled)
                .pointingHandCursor(isEnabled: enabled)
                .help(item.available ? "Install extensions via \(item.label)" : "No listed extension currently publishes a compatible Hex package; use Git instead.")
                .id(OnboardingKeyboardController.Control.extensionSource(item.value))
                .onboardingFocusRing(
                    active: keyboard.focusedControl == .extensionSource(item.value),
                    cornerRadius: Radius.md,
                    color: theme.roleColor(.focus)
                )
                .accessibilityLabel("Install extensions via \(item.label)")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .anatomyPart("onboarding.extensionSource", text: item.label, font: .small)
            }
        }
        .frame(height: OnboardingMetrics.segmentedCompactHeight)
        .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.md))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.md)
                .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity), lineWidth: Spacing.pixel)
                .allowsHitTesting(false)
        )
        .fixedSize(horizontal: true, vertical: false)
    }

    private func extensionRow(_ ext: OnboardingExtensionOption, locked: Bool) -> some View {
        let plainSourceNote = ext.supportedSourcesNote.replacingOccurrences(of: "`", with: "")
        return Button {
            sendAction?(.toggleExtension(extensionID: ext.id))
        } label: {
            HStack(spacing: Spacing.md) {
                checkboxIndicator(checked: ext.selected)

                Text(ext.label)
                    .font(Typography.font(.body, weight: ext.selected ? .medium : .regular))
                    .foregroundStyle(ext.selected ? theme.roleColor(.text) : theme.roleColor(.textMuted))
                    .lineLimit(1)

                if ext.recommended {
                    Text("Recommended")
                        .font(Typography.font(.caption, weight: .medium))
                        .foregroundStyle(ext.selected ? theme.roleColor(.focus) : theme.roleColor(.textMuted))
                        .padding(.horizontal, Spacing.sm)
                        .padding(.vertical, Spacing.hairline)
                        .background(
                            ext.selected
                                ? theme.roleColor(.focus).opacity(OnboardingMetrics.badgeFillOpacity)
                                : theme.roleColor(.text).opacity(OnboardingMetrics.tagFillOpacity),
                            in: Capsule()
                        )
                        .fixedSize(horizontal: true, vertical: false)
                }

                if anyExtensionSupportsHex && !ext.supportsHex {
                    Text(plainSourceNote.isEmpty ? "Git only" : plainSourceNote)
                        .font(Typography.font(.caption))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 0)
            }
            .padding(.vertical, Spacing.hairline)
            .frame(minHeight: OnboardingMetrics.compactButtonHeight)
            .contentShape(RoundedRectangle(cornerRadius: Radius.sm))
        }
        .buttonStyle(.plain)
        .disabled(locked)
        .pointingHandCursor(isEnabled: !locked)
        .id(OnboardingKeyboardController.Control.extensionOption(ext.id))
        .onboardingFocusRing(
            active: keyboard.focusedControl == .extensionOption(ext.id),
            cornerRadius: Radius.sm,
            color: theme.roleColor(.focus)
        )
        .accessibilityLabel(ext.recommended ? "\(ext.label), Recommended" : ext.label)
        .accessibilityValue(ext.selected ? "Selected" : "Not selected")
        .accessibilityAddTraits(ext.selected ? .isSelected : [])
        .anatomyPart("onboarding.extensionOption", text: ext.label, font: .body)
    }

    private var hexLimitationFootnote: String? {
        let gitOnly = extras.extensions.filter { !$0.supportsHex }
        guard !gitOnly.isEmpty else { return nil }
        if !anyExtensionSupportsHex {
            return "All listed extensions currently install from Git until compatible Hex releases are confirmed."
        }
        let names = gitOnly.map(\.label).joined(separator: ", ")
        return "\(names) installs from Git because a compatible Hex package is not yet confirmed."
    }

    private func checkboxIndicator(checked: Bool) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: Radius.sm)
                .fill(checked ? theme.roleColor(.focus) : theme.roleColor(.surface))
            RoundedRectangle(cornerRadius: Radius.sm)
                .stroke(
                    checked ? theme.roleColor(.focus) : theme.roleColor(.border).opacity(OnboardingMetrics.selectedBorderOpacity),
                    lineWidth: Spacing.pixel
                )
            if checked {
                Image(systemName: "checkmark")
                    .font(Typography.font(.caption, weight: .bold))
                    .foregroundStyle(theme.roleColor(.surfaceBar))
            }
        }
        .frame(width: OnboardingMetrics.checkboxSize, height: OnboardingMetrics.checkboxSize)
        .accessibilityHidden(true)
    }

    // MARK: - Right Column: config.exs Preview + Borderless ON FINISH Checklist

    private var previewColumn: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            if !configPreviewLines.isEmpty {
                OnboardingConfigPreviewCard(
                    lines: configPreviewLines,
                    keyboard: keyboard,
                    sendAction: sendAction,
                    autoScrollActive: false
                )
            }

            OnboardingOnFinishCard(
                extras: extras,
                finish: finish
            )
        }
        .anatomyPart("onboarding.extrasPreview")
    }
}

/// Compact borderless `ON FINISH` checklist displayed directly beneath `config.exs` on Step 5.
/// Covers all 7 `onboarding_finish_task_status` states plus `restartSummary` and inline errors.
struct OnboardingOnFinishCard: View {
    let extras: OnboardingExtrasSection
    let finish: OnboardingFinishResult

    @Environment(\.themeColors) private var theme

    /// Returns the BEAM-projected `ON FINISH` task rows directly without synthesizing fallback rows.
    static func resolvedTasks(for extras: OnboardingExtrasSection) -> [OnboardingFinishTask] {
        extras.finishTasks
    }

    private var displayedTasks: [OnboardingFinishTask] {
        Self.resolvedTasks(for: extras)
    }

    private var headerTitle: String {
        switch finish.phase {
        case 1: return "ON FINISH · RUNNING SETUP…"
        case 2: return "ON FINISH · SETUP COMPLETE"
        case 3: return "ON FINISH · SETUP FINISHED WITH AN ERROR"
        default: return "ON FINISH"
        }
    }

    private var headerColor: Color {
        switch finish.phase {
        case 1: return theme.roleColor(.focus)
        case 2: return theme.roleColor(.done)
        case 3: return theme.roleColor(.failure)
        default: return theme.roleColor(.textMuted)
        }
    }

    private var headerTrailing: String {
        switch finish.phase {
        case 2: return "Ready for Home"
        default: return ""
        }
    }

    /// Shows `finish.recoveryText` on both completed (e.g. effective-config override) and failed results.
    /// Suppresses the banner only on failed results when `recoveryText` exactly equals a failed task's inline detail.
    static func shouldShowRecoveryNote(
        finish: OnboardingFinishResult,
        displayedTasks: [OnboardingFinishTask]
    ) -> Bool {
        guard finish.phase == 2 || finish.phase == 3 else { return false }
        let recovery = finish.recoveryText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !recovery.isEmpty else { return false }
        if finish.phase == 3 {
            let failedDetails = displayedTasks
                .filter { $0.status == 6 && !$0.detail.isEmpty }
                .map { $0.detail.trimmingCharacters(in: .whitespacesAndNewlines) }
            return !failedDetails.contains(recovery)
        }
        return true
    }

    private var showRecoveryNote: Bool {
        Self.shouldShowRecoveryNote(finish: finish, displayedTasks: displayedTasks)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            HStack(spacing: Spacing.md) {
                Text(headerTitle)
                    .font(Typography.font(.small, weight: .semibold))
                    .tracking(Spacing.pixel * 0.5)
                    .foregroundStyle(headerColor)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 0)

                if !headerTrailing.isEmpty {
                    Text(headerTrailing)
                        .font(Typography.font(.small))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .anatomyPart("onboarding.onFinishHeader", text: headerTitle, font: .small)

            if !finish.restartSummary.isEmpty {
                restartSummaryBanner
            }

            if showRecoveryNote {
                let isOverrideNotice = finish.phase == 2
                let accent = isOverrideNotice ? theme.roleColor(.warning) : theme.roleColor(.failure)
                let fill = isOverrideNotice
                    ? theme.roleColor(.warning).opacity(OnboardingMetrics.tagFillOpacity)
                    : theme.roleColor(.failure).opacity(OnboardingMetrics.errorFillOpacity)
                let textColor = isOverrideNotice ? theme.roleColor(.text) : theme.roleColor(.failure)

                HStack(alignment: .top, spacing: Spacing.sm) {
                    if isOverrideNotice {
                        Image(systemName: "exclamationmark.triangle")
                            .font(Typography.font(.caption, weight: .semibold))
                            .foregroundStyle(accent)
                            .padding(.top, Spacing.pixel)
                            .accessibilityHidden(true)
                    } else {
                        FailureMark(color: accent)
                            .frame(width: Typography.Step.small.rawValue, height: Typography.Step.small.rawValue)
                            .padding(.top, Spacing.pixel)
                    }
                    Text(finish.recoveryText)
                        .font(Typography.font(.small))
                        .foregroundStyle(textColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, Spacing.md)
                .padding(.vertical, Spacing.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(fill, in: RoundedRectangle(cornerRadius: Radius.md))
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.md)
                        .stroke(isOverrideNotice ? accent.opacity(OnboardingMetrics.errorBorderOpacity) : Color.clear, lineWidth: Spacing.pixel)
                )
                .anatomyPart("onboarding.onFinishRecovery", text: finish.recoveryText, font: .small)
            }

            VStack(alignment: .leading, spacing: Spacing.sm) {
                ForEach(displayedTasks, id: \.id) { task in
                    taskRow(task)
                }
            }
        }
        .padding(.horizontal, Spacing.xs)
        .padding(.top, Spacing.hairline)
        .frame(maxWidth: .infinity, alignment: .leading)
        .anatomyPart("onboarding.onFinishCard")
    }

    private var restartSummaryBanner: some View {
        HStack(alignment: .top, spacing: Spacing.sm) {
            Image(systemName: "arrow.clockwise")
                .font(Typography.font(.caption, weight: .semibold))
                .foregroundStyle(theme.roleColor(.warning))
                .padding(.top, Spacing.pixel)
                .accessibilityHidden(true)
            Text(finish.restartSummary)
                .font(Typography.font(.small))
                .foregroundStyle(theme.roleColor(.text))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, Spacing.md)
        .padding(.vertical, Spacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            theme.roleColor(.warning).opacity(OnboardingMetrics.tagFillOpacity),
            in: RoundedRectangle(cornerRadius: Radius.md)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radius.md)
                .stroke(theme.roleColor(.warning).opacity(OnboardingMetrics.errorBorderOpacity), lineWidth: Spacing.pixel)
        )
        .anatomyPart("onboarding.restartSummary", text: finish.restartSummary, font: .small)
    }

    private func taskRow(_ task: OnboardingFinishTask) -> some View {
        let isMuted = task.status == 0 || task.status == 3 || task.status == 5
        let showDetailInline = task.status == 6 && !task.detail.isEmpty

        return VStack(alignment: .leading, spacing: Spacing.hairline) {
            HStack(alignment: .center, spacing: Spacing.md) {
                taskStatusMark(task.status)
                    .frame(width: Typography.Step.body.rawValue, height: Typography.Step.body.rawValue)

                Text(task.label)
                    .font(Typography.font(.small))
                    .foregroundStyle(isMuted ? theme.roleColor(.textMuted) : theme.roleColor(.text))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 0)

                taskStatusBadge(task)
            }

            if showDetailInline {
                Text(task.detail)
                    .font(Typography.font(.caption))
                    .foregroundStyle(theme.roleColor(.failure))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, Typography.Step.body.rawValue + Spacing.md)
                    .anatomyPart("onboarding.onFinishTaskError", text: task.detail, font: .caption)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel(for: task))
        .anatomyPart("onboarding.onFinishTask", text: task.label, font: .small)
    }

    @ViewBuilder
    private func taskStatusMark(_ status: UInt8) -> some View {
        switch status {
        case 1: // running
            StateMark(state: .working, color: theme.roleColor(.focus))
        case 2: // done
            Image(systemName: "checkmark")
                .font(Typography.font(.caption, weight: .bold))
                .foregroundStyle(theme.roleColor(.done))
        case 3: // background
            StateMark(state: .working, color: theme.roleColor(.textMuted))
        case 4: // saved_for_next_launch
            Circle()
                .fill(theme.roleColor(.warning))
                .padding(Spacing.hairline + Spacing.pixel)
        case 5: // blocked
            Circle()
                .stroke(
                    theme.roleColor(.textMuted).opacity(OnboardingMetrics.choiceOpacityUnselected),
                    style: StrokeStyle(lineWidth: Spacing.pixel, dash: [Spacing.hairline, Spacing.hairline])
                )
                .padding(Spacing.pixel)
        case 6: // failed
            FailureMark(color: theme.roleColor(.failure))
        default: // pending (0): hollow ○
            Circle()
                .stroke(theme.roleColor(.textMuted), lineWidth: Spacing.pixel * 1.2)
                .padding(Spacing.pixel)
        }
    }

    @ViewBuilder
    private func taskStatusBadge(_ task: OnboardingFinishTask) -> some View {
        switch task.status {
        case 1: // running
            Text("running")
                .font(Typography.font(.caption))
                .foregroundStyle(theme.roleColor(.focus))
                .fixedSize(horizontal: true, vertical: false)
        case 3: // background
            Text("background")
                .font(Typography.font(.caption, weight: .medium))
                .foregroundStyle(theme.roleColor(.textMuted))
                .padding(.horizontal, Spacing.sm)
                .padding(.vertical, Spacing.pixel)
                .background(
                    theme.roleColor(.text).opacity(OnboardingMetrics.tagFillOpacity),
                    in: Capsule()
                )
                .fixedSize(horizontal: true, vertical: false)
        case 4: // saved_for_next_launch
            Text("Saved for next launch")
                .font(Typography.font(.caption, weight: .medium))
                .foregroundStyle(theme.roleColor(.warning))
                .padding(.horizontal, Spacing.sm)
                .padding(.vertical, Spacing.pixel)
                .background(
                    theme.roleColor(.warning).opacity(OnboardingMetrics.badgeFillOpacity),
                    in: Capsule()
                )
                .fixedSize(horizontal: true, vertical: false)
        case 5: // blocked
            Text("blocked")
                .font(Typography.font(.caption))
                .foregroundStyle(theme.roleColor(.textMuted))
                .fixedSize(horizontal: true, vertical: false)
        case 6: // failed
            Text(SpineState.failed.word)
                .font(Typography.font(.caption, weight: .semibold))
                .foregroundStyle(theme.roleColor(.failure))
                .fixedSize(horizontal: true, vertical: false)
        default:
            EmptyView()
        }
    }

    private func accessibilityLabel(for task: OnboardingFinishTask) -> String {
        let statusText: String = {
            switch task.status {
            case 1: return "running"
            case 2: return SpineState.done.word
            case 3: return "background"
            case 4: return "Saved for next launch"
            case 5: return "blocked"
            case 6: return SpineState.failed.word
            default: return "pending"
            }
        }()
        if task.detail.isEmpty {
            return "\(task.label), \(statusText)"
        }
        return "\(task.label), \(statusText). \(task.detail)"
    }
}
