/// Step 4 (`Integrations`) of the `Servus.` onboarding wizard matching `design/boards/Chrome_Onboarding_Full.dc.html` (#6176).
///
/// Uses `ThemeColors` semantic roles, `OnboardingMetrics`, `Spacing`, `Radius`, and `Typography` tokens exclusively.
/// SSH host editing runs through `OnboardingTextField` registered with `EditorFocusPolicy` and isolates keyboard focus
/// via `remote_host_focus` on singleton surface 194.

import AppKit
import MingaProtocol
import SwiftUI

struct OnboardingIntegrationsStepView: View {
    let integrations: OnboardingIntegrationsSection
    let configPreviewLines: [OnboardingConfigPreviewLine]
    let contentWidth: CGFloat
    let isNarrow: Bool
    var isFinishRunning: Bool = false
    var isMcpLocked: Bool = false
    let keyboard: OnboardingKeyboardController
    let sendAction: ViewActionHandler<OnboardingView.Action>?

    @Environment(\.themeColors) private var theme
    @State private var remoteDraft: String = ""
    @State private var isRemoteEditing: Bool = false
    @State private var remoteBlurRequestID: Int = 0

    private static let mcpModes: [(mode: UInt8, label: String)] = [
        (0, "Off"),
        (1, "Read-only"),
        (2, "Sessions"),
    ]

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
        .onAppear {
            remoteDraft = integrations.remoteDraft
        }
        .onChange(of: integrations.remoteDraft) { _, newValue in
            if !isRemoteEditing && remoteDraft != newValue {
                remoteDraft = newValue
            }
        }
        .anatomyPart("onboarding.integrationsStep")
    }

    // MARK: - Left Column

    private var formColumn: some View {
        VStack(alignment: .leading, spacing: OnboardingMetrics.sectionGap) {
            VStack(alignment: .leading, spacing: Spacing.hairline) {
                Text("Connect external tools and remote compute")
                    .font(Typography.font(.heading, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.text))
                Text("Optional. Pair external AI harnesses with your running editor, or install Minga on remote servers over SSH.")
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .fixedSize(horizontal: false, vertical: true)
            }

            localMcpCard
            remoteServersCard
        }
        .opacity(isFinishRunning ? OnboardingMetrics.choiceOpacityUnselected : 1.0)
        .anatomyPart("onboarding.integrationsForm")
    }

    // MARK: - Local MCP Server Card

    private var localMcpCard: some View {
        let detectedCount = integrations.harnesses.filter(\.detected).count
        let headerLayout = isNarrow
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.md))
            : AnyLayout(HStackLayout(alignment: .top, spacing: Spacing.md))

        return VStack(alignment: .leading, spacing: Spacing.lg) {
            headerLayout {
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    HStack(spacing: Spacing.md) {
                        Text("Local MCP server")
                            .font(Typography.font(.emphasis, weight: .semibold))
                            .foregroundStyle(theme.roleColor(.text))
                        codeTag(":mcp_server")
                    }
                    if !integrations.mcpSummary.isEmpty {
                        Text(integrations.mcpSummary)
                            .font(Typography.font(.body))
                            .foregroundStyle(theme.roleColor(.textMuted))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                mcpModeSegmentedControl
            }

            VStack(alignment: .leading, spacing: Spacing.sm) {
                harnessInlineRow(detectedCount: detectedCount)

                if let footnote = unavailableHarnessFootnote {
                    Text(footnote)
                        .font(Typography.font(.caption))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .fixedSize(horizontal: false, vertical: true)
                        .anatomyPart("onboarding.mcpHarnessesFootnote", text: footnote, font: .caption)
                }

                if hasHarnessResults {
                    harnessResultList
                }
            }
            .anatomyPart("onboarding.mcpHarnesses")
        }
        .padding(OnboardingMetrics.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.roleColor(.surface), in: RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius))
        .overlay(
            RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius)
                .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.cardBorderOpacity), lineWidth: Spacing.pixel)
        )
        .opacity(isMcpLocked && !isFinishRunning ? OnboardingMetrics.choiceOpacityUnselected : 1.0)
        .anatomyPart("onboarding.mcpCard")
    }

    private var mcpModeSegmentedControl: some View {
        HStack(spacing: 0) {
            ForEach(Array(Self.mcpModes.enumerated()), id: \.element.mode) { index, item in
                let isSelected = integrations.mcpMode == item.mode
                let segmentShape = UnevenRoundedRectangle(
                    topLeadingRadius: index == 0 ? Radius.md : 0,
                    bottomLeadingRadius: index == 0 ? Radius.md : 0,
                    bottomTrailingRadius: index == Self.mcpModes.count - 1 ? Radius.md : 0,
                    topTrailingRadius: index == Self.mcpModes.count - 1 ? Radius.md : 0
                )
                if index > 0 {
                    Rectangle()
                        .fill(theme.roleColor(.border).opacity(OnboardingMetrics.subtleBorderOpacity))
                        .frame(width: Spacing.pixel)
                }
                Button {
                    sendAction?(.setMcpServer(item.mode))
                } label: {
                    Text(item.label)
                        .font(Typography.font(.body, weight: .medium))
                        .foregroundStyle(isSelected ? theme.roleColor(.surfaceBar) : theme.roleColor(.textMuted))
                        .padding(.horizontal, Spacing.md + Spacing.hairline)
                        .frame(maxHeight: .infinity)
                        .background(isSelected ? theme.roleColor(.focus) : Color.clear, in: segmentShape)
                        .contentShape(segmentShape)
                }
                .buttonStyle(.plain)
                .disabled(isMcpLocked || isFinishRunning)
                .pointingHandCursor(isEnabled: !(isMcpLocked || isFinishRunning))
                .id(OnboardingKeyboardController.Control.mcpMode(item.mode))
                .onboardingFocusRing(
                    active: keyboard.focusedControl == .mcpMode(item.mode),
                    cornerRadius: Radius.md,
                    color: theme.roleColor(.focus)
                )
                .accessibilityLabel("Local MCP server: \(item.label)")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .anatomyPart("onboarding.mcpMode", text: item.label, font: .body)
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

    @ViewBuilder
    private func harnessInlineRow(detectedCount: Int) -> some View {
        if isNarrow {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text("Auto-register (\(detectedCount) detected):")
                    .font(Typography.font(.small))
                    .foregroundStyle(theme.roleColor(.textMuted))

                LazyVGrid(
                    columns: [
                        GridItem(.flexible(minimum: 0), spacing: Spacing.md, alignment: .leading),
                        GridItem(.flexible(minimum: 0), spacing: Spacing.md, alignment: .leading),
                    ],
                    alignment: .leading,
                    spacing: Spacing.xs
                ) {
                    ForEach(integrations.harnesses, id: \.id) { harness in
                        harnessInlineItem(harness)
                    }
                }
            }
        } else {
            OnboardingWrapLayout(horizontalSpacing: Spacing.md, verticalSpacing: Spacing.xs) {
                Text("Auto-register (\(detectedCount) detected):")
                    .font(Typography.font(.small))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .frame(minHeight: OnboardingMetrics.compactButtonHeight, alignment: .center)

                ForEach(integrations.harnesses, id: \.id) { harness in
                    harnessInlineItem(harness)
                }
            }
        }
    }

    @ViewBuilder
    private func harnessInlineItem(_ harness: OnboardingMcpHarness) -> some View {
        if harness.selectable {
            selectableHarnessItem(harness)
        } else {
            unavailableHarnessItem(harness)
        }
    }

    private func selectableHarnessItem(_ harness: OnboardingMcpHarness) -> some View {
        Button {
            sendAction?(.toggleMcpHarness(harnessID: harness.id))
        } label: {
            HStack(spacing: Spacing.xs + Spacing.hairline) {
                checkboxIndicator(checked: harness.selected)

                if harness.detected {
                    Circle()
                        .fill(theme.roleColor(.done))
                        .frame(width: OnboardingMetrics.providerDotSize, height: OnboardingMetrics.providerDotSize)
                        .accessibilityHidden(true)
                }

                Text(harness.label)
                    .font(Typography.font(.body, weight: harness.selected ? .medium : .regular))
                    .foregroundStyle(harness.selected || harness.detected ? theme.roleColor(.text) : theme.roleColor(.textMuted))
                    .lineLimit(1)
            }
            .padding(.horizontal, Spacing.hairline)
            .frame(minHeight: OnboardingMetrics.compactButtonHeight)
            .contentShape(RoundedRectangle(cornerRadius: Radius.sm))
        }
        .buttonStyle(.plain)
        .disabled(isMcpLocked || isFinishRunning)
        .pointingHandCursor(isEnabled: !(isMcpLocked || isFinishRunning))
        .id(OnboardingKeyboardController.Control.mcpHarness(harness.id))
        .onboardingFocusRing(
            active: keyboard.focusedControl == .mcpHarness(harness.id),
            cornerRadius: Radius.sm,
            color: theme.roleColor(.focus)
        )
        .accessibilityLabel("\(harness.label)\(harness.detected ? ", detected" : ", not detected")")
        .accessibilityAddTraits(harness.selected ? .isSelected : [])
        .anatomyPart("onboarding.mcpHarness", text: harness.label, font: .body)
    }

    private func unavailableHarnessItem(_ harness: OnboardingMcpHarness) -> some View {
        let plainHint = harness.installHint.replacingOccurrences(of: "`", with: "")
        return HStack(spacing: Spacing.xs + Spacing.hairline) {
            Circle()
                .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.selectedBorderOpacity), lineWidth: Spacing.pixel)
                .frame(width: Spacing.md + Spacing.hairline, height: Spacing.md + Spacing.hairline)
                .accessibilityHidden(true)

            Text(harness.label)
                .font(Typography.font(.body))
                .foregroundStyle(theme.roleColor(.textMuted))
                .lineLimit(1)
        }
        .frame(minHeight: OnboardingMetrics.compactButtonHeight)
        .help(plainHint)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(plainHint.isEmpty ? "\(harness.label), unavailable" : "\(harness.label), unavailable. \(plainHint)")
        .anatomyPart("onboarding.mcpHarnessUnavailable", text: harness.label, font: .body)
    }

    private var hasHarnessResults: Bool {
        integrations.harnesses.contains { $0.result != 0 }
    }

    private var unavailableHarnessFootnote: String? {
        let unavailable = integrations.harnesses.filter { !$0.selectable }
        guard !unavailable.isEmpty else { return nil }
        if unavailable.count == 1 {
            let hint = unavailable[0].installHint.replacingOccurrences(of: "`", with: "")
            return hint.isEmpty ? "Install \(unavailable[0].label) on PATH to enable auto-register." : hint
        }
        let names = unavailable.map { harness -> String in
            let hint = harness.installHint.replacingOccurrences(of: "`", with: "")
            if let open = hint.range(of: "("),
               let close = hint.range(of: " on PATH)", range: open.upperBound..<hint.endIndex)
            {
                return String(hint[open.upperBound..<close.lowerBound])
            }
            return harness.label
        }
        let joined: String
        if names.count == 2 {
            joined = "\(names[0]) or \(names[1])"
        } else {
            joined = names.dropLast().joined(separator: ", ") + ", or " + (names.last ?? "")
        }
        return "Install \(joined) on PATH to enable auto-register."
    }

    private var harnessResultList: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            ForEach(integrations.harnesses.filter { $0.result != 0 }, id: \.id) { harness in
                HStack(alignment: .top, spacing: Spacing.sm) {
                    Text(harness.label)
                        .font(Typography.font(.caption, weight: .semibold))
                        .foregroundStyle(theme.roleColor(.text))
                        .lineLimit(1)
                    harnessResultBadge(harness)
                    if !harness.resultDetail.isEmpty {
                        Text(harness.resultDetail)
                            .font(Typography.font(.caption))
                            .foregroundStyle(harness.result == 2 ? theme.roleColor(.failure) : theme.roleColor(.textMuted))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.top, Spacing.hairline)
    }

    @ViewBuilder
    private func harnessResultBadge(_ harness: OnboardingMcpHarness) -> some View {
        let (label, color, state): (String, Color, SpineState) = {
            switch harness.result {
            case 1: return ("Configured", theme.roleColor(.done), .done)
            case 2: return (SpineState.failed.word, theme.roleColor(.failure), .failed)
            default: return ("Skipped", theme.roleColor(.textMuted), .waiting)
            }
        }()
        HStack(spacing: Spacing.xs) {
            StateMark(state: state, color: color)
                .frame(width: Typography.Step.caption.rawValue, height: Typography.Step.caption.rawValue)
            Text(label)
                .font(Typography.font(.caption, weight: .semibold))
                .foregroundStyle(color)
        }
        .fixedSize(horizontal: true, vertical: false)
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

    // MARK: - Remote Headless Servers Card

    private var remoteServersCard: some View {
        let hasError = !integrations.remoteError.isEmpty
        let cardBorder = hasError
            ? theme.roleColor(.failure).opacity(OnboardingMetrics.errorBorderOpacity)
            : theme.roleColor(.border).opacity(OnboardingMetrics.cardBorderOpacity)
        let inputBorder = hasError
            ? theme.roleColor(.failure).opacity(OnboardingMetrics.selectedBorderOpacity)
            : (keyboard.focusedControl == .remoteHostField
                ? theme.roleColor(.focus).opacity(OnboardingMetrics.selectedBorderOpacity)
                : theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity))

        return VStack(alignment: .leading, spacing: Spacing.md + Spacing.hairline) {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                HStack(spacing: Spacing.md) {
                    Text("Remote headless servers")
                        .font(Typography.font(.emphasis, weight: .semibold))
                        .foregroundStyle(theme.roleColor(.text))
                    codeTag("minga remote setup")
                }
                Text("Install Minga's headless daemon over SSH so agents keep running after you disconnect.")
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: Spacing.md) {
                OnboardingTextField(
                    text: $remoteDraft,
                    placeholder: "user@devbox",
                    font: NSFont.monospacedSystemFont(ofSize: Typography.Step.body.rawValue, weight: .regular),
                    textColor: NSColor(theme.roleColor(.text)),
                    placeholderColor: NSColor(theme.roleColor(.textMuted)),
                    alignment: .left,
                    wantsFocus: !isFinishRunning && keyboard.focusedControl == .remoteHostField,
                    focusRequestID: keyboard.remoteHostFocusRequestID,
                    isEnabled: !isFinishRunning,
                    blurRequestID: remoteBlurRequestID,
                    accessibilityLabel: "SSH remote server target",
                    accessibilityIdentifier: "onboarding.remoteHostField",
                    onFocusChange: { editing in
                        isRemoteEditing = editing
                        if editing {
                            keyboard.focusedControl = .remoteHostField
                        }
                        sendAction?(.remoteHostFocus(editing))
                    },
                    onTextChange: { value in
                        sendAction?(.remoteHostChange(value))
                    },
                    onSubmit: {
                        isRemoteEditing = false
                        if integrations.canAddRemote {
                            addRemoteHost()
                        }
                        sendAction?(.remoteHostFocus(false))
                    },
                    onCancel: {
                        isRemoteEditing = false
                        keyboard.focusedControl = nil
                        sendAction?(.remoteHostFocus(false))
                    },
                    onTab: { backward in
                        isRemoteEditing = false
                        sendAction?(.remoteHostFocus(false))
                        keyboard.advanceFocus(backward: backward)
                    }
                )
                .frame(height: Typography.Step.title.rawValue)
                .padding(.horizontal, Spacing.md + Spacing.hairline)
                .frame(height: OnboardingMetrics.segmentedHeight)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.md))
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.md)
                        .stroke(inputBorder, lineWidth: Spacing.pixel)
                )
                .id(OnboardingKeyboardController.Control.remoteHostField)
                .onboardingFocusRing(
                    active: keyboard.focusedControl == .remoteHostField,
                    cornerRadius: Radius.md,
                    color: theme.roleColor(.focus)
                )
                .anatomyPart("onboarding.remoteHostField")

                Button {
                    addRemoteHost()
                } label: {
                    Text("+ Add server")
                        .font(Typography.font(.body, weight: .medium))
                        .foregroundStyle(integrations.canAddRemote ? theme.roleColor(.text) : theme.roleColor(.textMuted))
                        .padding(.horizontal, Spacing.md + Spacing.hairline)
                        .frame(height: OnboardingMetrics.secondaryButtonHeight)
                        .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.md))
                        .overlay(
                            RoundedRectangle(cornerRadius: Radius.md)
                                .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity), lineWidth: Spacing.pixel)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: Radius.md))
                }
                .buttonStyle(.plain)
                .disabled(!integrations.canAddRemote || isFinishRunning)
                .pointingHandCursor(isEnabled: integrations.canAddRemote && !isFinishRunning)
                .fixedSize(horizontal: true, vertical: false)
                .id(OnboardingKeyboardController.Control.remoteHostAdd)
                .onboardingFocusRing(
                    active: keyboard.focusedControl == .remoteHostAdd,
                    cornerRadius: Radius.md,
                    color: theme.roleColor(.focus)
                )
                .anatomyPart("onboarding.remoteHostAdd", text: "+ Add server", font: .body)
            }

            if hasError {
                inlineErrorBanner(integrations.remoteError)
            }

            if !integrations.remoteHosts.isEmpty {
                OnboardingWrapLayout(horizontalSpacing: Spacing.sm, verticalSpacing: Spacing.sm) {
                    ForEach(integrations.remoteHosts, id: \.id) { host in
                        remoteHostChip(host)
                    }
                }
                .anatomyPart("onboarding.remoteHosts")
            }
        }
        .padding(OnboardingMetrics.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.roleColor(.surface), in: RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius))
        .overlay(
            RoundedRectangle(cornerRadius: OnboardingMetrics.cardRadius)
                .stroke(cardBorder, lineWidth: Spacing.pixel)
        )
        .anatomyPart("onboarding.remoteCard")
    }

    private func remoteHostChip(_ host: OnboardingRemoteHost) -> some View {
        HStack(spacing: Spacing.sm) {
            Text(verbatim: host.display)
                .font(Typography.font(.small, design: .monospaced))
                .foregroundStyle(theme.roleColor(.text))
                .lineLimit(1)

            Button {
                sendAction?(.remoteHostRemove(hostID: host.id))
            } label: {
                Text(verbatim: "×")
                    .font(Typography.font(.body, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .frame(minWidth: Typography.Step.title.rawValue, minHeight: Typography.Step.title.rawValue)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isFinishRunning)
            .pointingHandCursor(isEnabled: !isFinishRunning)
            .id(OnboardingKeyboardController.Control.remoteHostRemove(host.id))
            .onboardingFocusRing(
                active: keyboard.focusedControl == .remoteHostRemove(host.id),
                cornerRadius: Radius.sm,
                color: theme.roleColor(.focus)
            )
            .accessibilityLabel("Remove remote host \(host.display)")
        }
        .padding(.leading, Spacing.md)
        .padding(.trailing, Spacing.xs)
        .frame(height: OnboardingMetrics.compactButtonHeight)
        .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.md))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.md)
                .stroke(theme.roleColor(.border).opacity(OnboardingMetrics.unselectedBorderOpacity), lineWidth: Spacing.pixel)
        )
    }

    private func addRemoteHost() {
        guard integrations.canAddRemote && !isFinishRunning else { return }
        isRemoteEditing = false
        keyboard.focusedControl = nil
        remoteBlurRequestID &+= 1
        sendAction?(.remoteHostFocus(false))
        sendAction?(.remoteHostAdd)
    }

    // MARK: - Helpers

    private func codeTag(_ text: String) -> some View {
        Text(verbatim: text)
            .font(Typography.font(.small, design: .monospaced))
            .foregroundStyle(theme.roleColor(.textMuted))
            .padding(.horizontal, OnboardingMetrics.tagPaddingH)
            .padding(.vertical, OnboardingMetrics.tagPaddingV)
            .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.sm))
            .fixedSize(horizontal: true, vertical: false)
    }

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
        .anatomyPart("onboarding.remoteError", text: message, font: .small)
    }

    // MARK: - Right Column: config.exs Twist Preview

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
        }
        .anatomyPart("onboarding.integrationsPreview")
    }
}

/// Simple left-aligned wrapping flow layout for harness chips and SSH host chips.
private struct OnboardingWrapLayout: Layout {
    let horizontalSpacing: CGFloat
    let verticalSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var widest: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            x += size.width + (x > 0 ? horizontalSpacing : 0)
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, x)
        }
        return CGSize(width: proposal.width ?? widest, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
