/// Native SwiftUI minibuffer with inline completion candidates.
///
/// Replaces the cell-grid minibuffer for GUI frontends. Positioned between
/// the editor surface and the status bar. The input bar (32px) shows the
/// prompt, typed text, and a blinking cursor. When completion candidates
/// are present, a candidate list expands upward above the input field.
///
/// All input still flows through EditorNSView -> BEAM. This view is
/// purely a renderer; it never captures keyboard focus.

import SwiftUI
import MingaProtocol

public struct MinibufferView: View {
    public enum Action: Equatable, Sendable {
        case select(generation: UInt32, itemID: String)
    }

    public init(state: MinibufferState, sendAction: ViewActionHandler<Action>?) {
        self.state = state
        self.sendAction = sendAction
    }
    public let state: MinibufferState
    @Environment(\.themeColors) private var theme

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    public let sendAction: ViewActionHandler<Action>?

    @State private var hoveredIndex: Int? = nil
    @AccessibilityFocusState private var accessibilityFocus: Int?

    private let barHeight: CGFloat = 32
    private let candidateHeight: CGFloat = 28
    private let maxCandidateCount: Int = 15

    private var isConfirmationPrompt: Bool {
        state.mode == .textPrompt && !state.showCursor && !state.isNewTask && state.hasCandidates
    }

    public var body: some View {
        VStack(spacing: 0) {
            if isConfirmationPrompt {
                confirmationHeaderBar
                Rectangle()
                    .fill(theme.roleColor(.border).opacity(0.35))
                    .frame(height: 1)
                candidateList
            } else {
                if !state.isNewTask && state.hasCandidates && state.mode != .reviewConfirm {
                    candidateList
                }

                // Count indicator (when more results exist than visible)
                if state.totalCandidates > state.candidates.count {
                    HStack {
                        Spacer()
                        Text("↕ \(state.candidates.count) of \(state.totalCandidates)")
                            .font(Typography.font(.body))
                            .foregroundStyle(theme.roleColor(.textMuted))
                            .padding(.trailing, Spacing.lg)
                            .padding(.vertical, Spacing.hairline)
                    }
                }

                // Top border (fully opaque when Increase Contrast is on)
                Rectangle()
                    .fill(theme.roleColor(.border).opacity(
                        colorSchemeContrast == .increased ? 1.0 : 0.35
                    ))
                    .frame(height: 1)

                // Input bar
                if state.mode == .reviewConfirm {
                    reviewConfirmation
                } else {
                    inputBar
                }

                // New task asks for the goal first; its attached context and controls follow it.
                if state.isNewTask {
                    newTaskControls
                }
            }
        }
        .background {
            theme.roleColor(.surface)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Minibuffer")
        .onChange(of: state.visible) { _, visible in
            updateAccessibilityFocus()
            NSAccessibility.post(
                element: NSApp.mainWindow as Any,
                notification: visible ? .layoutChanged : .layoutChanged
            )
        }
        .onChange(of: state.selectedIndex) { _, _ in
            updateAccessibilityFocus()
        }
        .onAppear {
            updateAccessibilityFocus()
        }
    }

    /// The controls New task offers, in the board's reading order: @ Add context, Start, Cancel.
    private var newTaskActions: [MinibufferCandidate] {
        ["Context", "Start", "Cancel"].compactMap { id in
            state.candidates.first(where: { $0.itemID == id })
        }
    }

    /// One row under the goal: the attached context chips, then the controls.
    private var newTaskControls: some View {
        HStack(spacing: Spacing.md) {
            Text(state.context)
                .font(Typography.font(.body, design: .monospaced))
                .foregroundStyle(theme.popupFg)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("Attached context: \(state.context)")
            ForEach(newTaskActions) { candidate in
                newTaskAction(candidate)
            }
        }
        .padding(.horizontal, Spacing.lg)
        .frame(height: candidateHeight)
    }

    private func newTaskAction(_ candidate: MinibufferCandidate) -> some View {
        let generation = state.generation
        return Button {
            activate(candidate, offeredGeneration: generation)
        } label: {
            // Key first, as the board writes it: "↩ Start", "esc Cancel".
            HStack(spacing: Spacing.xs) {
                if !candidate.annotation.isEmpty {
                    Text(candidate.annotation)
                        .font(Typography.font(.body, design: .monospaced))
                }
                Text(candidate.label)
                    .font(Typography.font(.body))
            }
            .foregroundStyle(theme.popupFg)
            .fixedSize(horizontal: true, vertical: false)
        }
        .buttonStyle(.bordered)
        .focusable(false)
        .accessibilityLabel(candidate.label)
        .accessibilityValue(candidate.description)
        .onChange(of: generation, initial: true) { _, offered in
            if candidate.itemID == "Start" { state.presentReview(offered) }
        }
    }

    // MARK: - Input bar

    private struct ReviewChoice: Identifiable {
        struct ID: Hashable {
            let generation: UInt32
            let itemID: String
        }

        let id: ID
        let candidate: MinibufferCandidate
    }

    private var reviewConfirmation: some View {
        let offeredGeneration = state.generation
        let choices = state.candidates.map {
            ReviewChoice(id: .init(generation: offeredGeneration, itemID: $0.itemID), candidate: $0)
        }
        return VStack(alignment: .leading, spacing: Spacing.sm) {
            Text(state.prompt + state.input)
                .font(Typography.font(.emphasis, weight: .semibold))
                .foregroundStyle(theme.popupFg)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: Spacing.md) {
                Spacer(minLength: 0)
                ForEach(choices) { choice in
                    let candidate = choice.candidate
                    Button {
                        activate(candidate, offeredGeneration: choice.id.generation)
                    } label: {
                        HStack(spacing: Spacing.xs) {
                            Text(candidate.annotation)
                                .font(Typography.font(.body, design: .monospaced))
                            Text(candidate.label)
                                .font(Typography.font(.emphasis))
                        }
                    }
                    .buttonStyle(.bordered)
                    .focusable(false)
                    .accessibilityLabel(candidate.label)
                    .accessibilityValue(candidate.annotation)
                }
            }
        }
        .padding(.horizontal, Spacing.lg)
        .padding(.vertical, Spacing.sm)
        .background {
            ApprovalKeyboardDrawProbe(state: state.confirmationPresentation, offer: UInt64(offeredGeneration))
                .allowsHitTesting(false)
        }
    }

    private var confirmationHeaderBar: some View {
        HStack(spacing: 0) {
            Text(state.prompt)
                .font(Typography.font(.emphasis, weight: .semibold))
                .foregroundStyle(theme.roleColor(.text))
                .padding(.leading, Spacing.lg)
            Spacer(minLength: Spacing.xs)
        }
        .frame(height: barHeight)
        .background(theme.roleColor(.surfaceBar))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(theme.roleColor(.border).opacity(
                    colorSchemeContrast == .increased ? 1.0 : 0.35
                ))
                .frame(height: 1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(state.prompt)
        .accessibilityAddTraits(.isStaticText)
    }

    @ViewBuilder
    private var inputBar: some View {
        HStack(spacing: 0) {
            // Confirmation text is the question, not a command prefix.
            Text(state.prompt)
                .font(Typography.font(.emphasis, weight: .semibold))
                .foregroundStyle(state.mode == .textPrompt ? theme.popupFg : theme.accent)
                .padding(.leading, Spacing.lg)

            if state.mode == .textPrompt && state.showCursor {
                scrollingPromptInput
            } else if state.isInputMode {
                inputTextWithCursor
            }

            Spacer(minLength: Spacing.xs)

            // Context (right-aligned, dimmed)
            if !state.context.isEmpty && !state.isNewTask {
                if state.isPromptMode {
                    actionKeyBadges
                } else {
                    Text(state.context)
                        .font(Typography.font(.body, design: .monospaced))
                        .foregroundStyle(theme.popupFg.opacity(0.4))
                }
            }

            Spacer().frame(width: Spacing.lg)
        }
        .frame(height: barHeight)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(state.prompt)
        .accessibilityValue(state.input)
        .accessibilityAddTraits(state.isInputMode ? .isSearchField : .isStaticText)
    }

    private var scrollingPromptInput: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                inputTextWithCursor
                    .fixedSize(horizontal: true, vertical: false)
            }
            .onChange(of: state.inputVersion, initial: true) { _, _ in
                proxy.scrollTo("promptCursor")
            }
        }
    }

    // MARK: - Input text with blinking cursor

    @ViewBuilder
    private var inputTextWithCursor: some View {
        let chars = Array(state.input)
        let cursorIdx = min(Int(state.cursorPos), chars.count)

        HStack(spacing: 0) {
            // Text before cursor
            if cursorIdx > 0 {
                Text(String(chars[0..<cursorIdx]))
                    .font(Typography.font(.emphasis, design: .monospaced))
                    .foregroundStyle(theme.popupFg)
            }

            // Blinking cursor (resets on every input change via inputVersion)
            Group {
                if state.showCursor {
                    BlinkingCursor(color: theme.accent, resetToken: state.inputVersion)
                } else {
                    Color.clear.frame(width: 1)
                }
            }
            .id("promptCursor")

            // Text after cursor
            if cursorIdx < chars.count {
                Text(String(chars[cursorIdx...]))
                    .font(Typography.font(.emphasis, design: .monospaced))
                    .foregroundStyle(theme.popupFg)
            }
        }
        .padding(.leading, Spacing.xs)
    }

    // MARK: - Action key badges (for prompt modes like substitute confirm)

    @ViewBuilder
    private var actionKeyBadges: some View {
        // Parse "y/n/a/q (2 of 15)" into key badges + context.
        // Format contract: the BEAM sends context as "keys count_text" where keys
        // are slash-separated single chars. If the BEAM's substitute_confirm context
        // format changes, update this parsing logic to match.
        let parts = state.context.split(separator: " ", maxSplits: 1)
        let keysPart = parts.first.map(String.init) ?? state.context
        let countPart = parts.count > 1 ? String(parts[1]) : ""

        HStack(spacing: Spacing.sm) {
            ForEach(keysPart.split(separator: "/"), id: \.self) { key in
                Text(String(key))
                    .font(Typography.font(.body, weight: .medium, design: .monospaced))
                    .foregroundStyle(theme.popupFg.opacity(0.8))
                    .padding(.horizontal, Spacing.sm)
                    .padding(.vertical, Spacing.hairline)
                    .background(
                        RoundedRectangle(cornerRadius: Radius.sm)
                            .fill(theme.popupFg.opacity(0.1))
                    )
                    .accessibilityLabel("Press \(key)")
            }

            if !countPart.isEmpty {
                Text(countPart)
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.popupFg.opacity(0.35))
            }
        }
        .accessibilityElement(children: .contain)
    }

    // MARK: - Candidate list

    @ViewBuilder
    private var candidateList: some View {
        let visibleCount = min(state.candidates.count, maxCandidateCount)

        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 0) {
                    ForEach(state.candidates) { candidate in
                        candidateRow(candidate)
                    }
                }
            }
            .frame(maxHeight: CGFloat(visibleCount) * candidateHeight)
            .onChange(of: state.selectedIndex) { _, newIndex in
                withAnimation(nil) {
                    proxy.scrollTo(Int(newIndex), anchor: .center)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Minibuffer choices")
        .accessibilityValue("\(state.candidates.count) of \(max(state.candidates.count, Int(state.totalCandidates))) choices")
    }

    @ViewBuilder
    private func candidateRow(_ candidate: MinibufferCandidate) -> some View {
        let isPromptAction: Bool = state.mode == .textPrompt
        let isSelected: Bool = !isPromptAction && candidate.id == Int(state.selectedIndex)
        let isHovered: Bool = hoveredIndex == candidate.id
        let offeredInputVersion: Int = state.inputVersion
        let offeredGeneration: UInt32 = state.generation
        let rowAnimation: Animation? = SystemBlinkTiming.blinkingDisabled
            ? nil
            : .easeOut(duration: 0.15).delay(Double(candidate.id) * 0.02)
        let selectedTraits: AccessibilityTraits = isSelected ? .isSelected : []

        Button {
            activate(candidate, offeredGeneration: offeredGeneration)
        } label: {
            candidateRowLabel(candidate, isPromptAction: isPromptAction, isSelected: isSelected, isHovered: isHovered)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering in
            hoveredIndex = hovering ? candidate.id : nil
        }
        .id(candidate.id)
        .onChange(of: offeredGeneration, initial: true) { _, generation in
            if candidate.itemID == "Confirm" { state.presentReview(generation) }
        }
        .transition(.opacity)
        .animation(rowAnimation, value: state.inputVersion)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("minibuffer-choice-\(offeredInputVersion)-\(candidate.id)")
        .accessibilityLabel(candidate.label)
        .accessibilityValue(candidateAccessibilityValue(candidate, isSelected: isSelected))
        .accessibilityAddTraits(selectedTraits)
        .accessibilityFocused($accessibilityFocus, equals: candidate.id)
    }

    @ViewBuilder
    private func candidateRowLabel(
        _ candidate: MinibufferCandidate,
        isPromptAction: Bool,
        isSelected: Bool,
        isHovered: Bool
    ) -> some View {
        let descriptionColor: Color = isPromptAction
            ? theme.popupFg
            : (isSelected ? theme.popupSelFg.opacity(0.75) : theme.popupFg.opacity(0.4))
        let annotationFg: Color = isSelected ? theme.popupSelFg.opacity(0.65) : theme.popupFg.opacity(0.3)
        let annotationFill: Color = isSelected ? theme.popupSelFg.opacity(0.08) : theme.popupFg.opacity(0.06)

        HStack(spacing: Spacing.md) {
            // Command name with fuzzy match highlighting
            highlightedLabel(candidate, isSelected: isSelected)

            if isPromptAction && !candidate.annotation.isEmpty {
                Text(candidate.annotation)
                    .font(Typography.font(.small, weight: .semibold, design: .monospaced))
                    .foregroundStyle(theme.roleColor(.focus))
                    .padding(.horizontal, Spacing.sm)
                    .padding(.vertical, Spacing.pixel)
                    .background(
                        RoundedRectangle(cornerRadius: Radius.sm)
                            .fill(theme.roleColor(.focus).opacity(0.12))
                    )
                    .fixedSize()
            }

            // Description (dimmed)
            if !candidate.description.isEmpty {
                Text(candidate.description)
                    .font(Typography.font(.body))
                    .foregroundStyle(descriptionColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 0)

            // Command completions keep their shortcuts aligned at the trailing edge.
            if !isPromptAction && !candidate.annotation.isEmpty {
                Text(candidate.annotation)
                    .font(Typography.font(.body, design: .monospaced))
                    .foregroundStyle(annotationFg)
                    .padding(.horizontal, Spacing.xs)
                    .padding(.vertical, Spacing.pixel)
                    .background(
                        RoundedRectangle(cornerRadius: Radius.sm)
                            .fill(annotationFill)
                    )
            }
        }
        .padding(.horizontal, Spacing.lg)
        .frame(height: candidateHeight)
        .background(candidateBackground(isSelected: isSelected, isHovered: isHovered))
        .contentShape(Rectangle())
    }

    private func candidateAccessibilityValue(_ candidate: MinibufferCandidate, isSelected: Bool) -> String {
        var value = isSelected ? "selected" : "available"
        if !candidate.description.isEmpty {
            value += ", \(candidate.description)"
        }
        if state.mode == .textPrompt && !candidate.annotation.isEmpty {
            value += ", \(candidate.annotation)"
        }
        return value
    }

    private func activate(_ offeredCandidate: MinibufferCandidate, offeredGeneration: UInt32) {
        guard state.visible,
              state.generation == offeredGeneration,
              state.candidates.contains(where: { $0.itemID == offeredCandidate.itemID }) else { return }
        if state.mode == .reviewConfirm,
           state.confirmationPresentation.visibleOffer != UInt64(offeredGeneration) { return }
        sendAction?(.select(generation: offeredGeneration, itemID: offeredCandidate.itemID))
    }

    private func updateAccessibilityFocus() {
        guard state.mode != .textPrompt, state.mode != .reviewConfirm else {
            accessibilityFocus = nil
            return
        }
        let selected = Int(state.selectedIndex)
        accessibilityFocus = state.visible && state.candidates.contains(where: { $0.id == selected }) ? selected : nil
    }

    @ViewBuilder
    private func highlightedLabel(_ candidate: MinibufferCandidate, isSelected: Bool) -> some View {
        if candidate.matchPositions.isEmpty {
            Text(candidate.label)
                .font(Typography.font(.emphasis, design: .monospaced))
                .foregroundStyle(isSelected ? theme.popupSelFg : theme.popupFg)
                .lineLimit(1)
        } else {
            let baseColor = isSelected ? theme.popupSelFg.opacity(0.82) : theme.popupFg
            let matchColor = isSelected ? theme.popupSelFg : Color(theme.accent)
            let attributed = TextHighlighting.attributedString(
                candidate.label,
                matchPositions: candidate.matchPositions,
                baseFont: Typography.font(.emphasis, design: .monospaced),
                matchFont: Typography.font(.emphasis, weight: .semibold, design: .monospaced),
                baseColor: baseColor,
                matchColor: matchColor
            )
            Text(attributed)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private func candidateBackground(isSelected: Bool, isHovered: Bool) -> some View {
        if isSelected {
            RoundedRectangle(cornerRadius: Radius.sm)
                .fill(theme.popupSelBg)
                .padding(.horizontal, Spacing.xs)
        } else if isHovered {
            RoundedRectangle(cornerRadius: Radius.sm)
                .fill(theme.popupFg.opacity(0.06))
                .padding(.horizontal, Spacing.xs)
        } else {
            Color.clear
        }
    }
}

#Preview("Minibuffer") {
    let theme = PreviewFixtures.theme()
    let state = MinibufferState()
    state.update(
        visible: true,
        mode: .command,
        cursorPos: 7,
        prompt: "M-x ",
        input: "org-mod",
        context: "",
        selectedIndex: 0,
        totalCandidates: 23,
        generation: 1,
        rawCandidates: [
            Wire.MinibufferCandidate(id: "org-mode", matchScore: 95, label: "org-mode", description: "Toggle Org major mode", annotation: "SPC m o", matchPositions: [0, 1, 2, 3, 4, 5, 6]),
            Wire.MinibufferCandidate(id: "org-mode-restart", matchScore: 80, label: "org-mode-restart", description: "Restart Org mode parser", annotation: "", matchPositions: [0, 1, 2, 3, 4, 5, 6]),
            Wire.MinibufferCandidate(id: "org-modernize", matchScore: 72, label: "org-modernize", description: "Modernize Org buffer syntax", annotation: "", matchPositions: [0, 1, 2, 3, 4, 5, 6, 8]),
        ]
    )
    return MinibufferView(state: state, sendAction: { _ in })
        .frame(width: 600, height: 140)
        .background(theme.editorBg)
        .environment(theme)
}
