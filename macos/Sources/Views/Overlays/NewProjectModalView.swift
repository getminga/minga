/// Window-level `New project` modal dialog matching `design/boards/Chrome_Home_Dialog.dc.html` (#6094).
///
/// Hosted at the root overlay layer in `ContentView` so `SPC p n` (`⇧⌘N`) opens identically over
/// `*home*` or any open editor buffer. Keyboard input flows through `EditorNSView` to the BEAM's
/// `Input.NewProjectModal`; this view never takes AppKit first responder.

import SwiftUI
import MingaProtocol

public struct NewProjectModalView: View {
    public enum Action: Equatable, Sendable {
        case changePath(String)
        case submit
        case cancel
    }

    public let state: NewProjectModalState
    public let sendAction: ViewActionHandler<Action>?

    @Environment(\.themeColors) private var theme

    public init(state: NewProjectModalState, sendAction: ViewActionHandler<Action>?) {
        self.state = state
        self.sendAction = sendAction
    }

    public var body: some View {
        if state.visible {
            ZStack {
                theme.roleColor(.surfaceBar)
                    .opacity(HomeMetrics.dialogBackdropOpacity)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        sendAction?(.cancel)
                    }
                    .accessibilityHidden(true)

                VStack(spacing: 0) {
                    Spacer(minLength: HomeMetrics.dialogTopOffset)
                    dialogCard
                        .padding(.horizontal, HomeMetrics.columnGap)
                    Spacer(minLength: 0)
                    Spacer(minLength: 0)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(state.title)
        }
    }

    private var dialogCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            dialogHeader
            dialogBody
        }
        .frame(maxWidth: HomeMetrics.dialogMaxWidth)
        .background(theme.roleColor(.surface))
        .clipShape(RoundedRectangle(cornerRadius: HomeMetrics.cardRadius))
        .overlay(
            RoundedRectangle(cornerRadius: HomeMetrics.cardRadius)
                .stroke(dialogBorderColor, lineWidth: Spacing.pixel)
        )
        .contentShape(RoundedRectangle(cornerRadius: HomeMetrics.cardRadius))
        .anatomyPart("newProject.dialog")
    }

    private var dialogBorderColor: Color {
        if !state.error.isEmpty {
            return theme.roleColor(.failure).opacity(HomeMetrics.dialogFocusBorderOpacity)
        }
        if state.submitting {
            return theme.roleColor(.border).opacity(HomeMetrics.composerBorderOpacity)
        }
        return theme.roleColor(.focus).opacity(HomeMetrics.dialogFocusBorderOpacity)
    }

    private var dialogHeader: some View {
        HStack(spacing: HomeMetrics.rowPaddingH) {
            Text("\(state.title) ›")
                .font(Typography.font(.emphasis, weight: .semibold))
                .foregroundStyle(theme.roleColor(.text))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .anatomyPart("newProject.header", text: state.title, font: .emphasis)

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Spacing.pixel) {
                        Text(state.pathText.isEmpty ? " " : state.pathText)
                            .font(Typography.font(.emphasis, design: .monospaced))
                            .foregroundStyle(state.submitting ? theme.roleColor(.textMuted) : theme.roleColor(.text))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .anatomyPart("newProject.path", text: state.pathText, font: .emphasis, monospaced: true)

                        if !state.submitting {
                            Rectangle()
                                .fill(theme.roleColor(.focus))
                                .frame(width: HomeMetrics.caretWidth, height: HomeMetrics.caretHeight)
                                .accessibilityHidden(true)
                        }

                        Color.clear
                            .frame(width: Spacing.pixel, height: Spacing.pixel)
                            .id("newProjectPathEnd")
                    }
                }
                .onChange(of: state.pathText, initial: true) { _, _ in
                    proxy.scrollTo("newProjectPathEnd", anchor: .trailing)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, HomeMetrics.cardHeaderPaddingH)
        .frame(height: HomeMetrics.dialogHeaderHeight)
        .background(theme.roleColor(.surfaceBar))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(theme.roleColor(.border).opacity(HomeMetrics.dialogHeaderDividerOpacity))
                .frame(height: Spacing.pixel)
        }
    }

    private var dialogBody: some View {
        VStack(alignment: .leading, spacing: HomeMetrics.leftColumnGap) {
            bodyContent
            footer
        }
        .padding(HomeMetrics.dialogBodyPadding)
    }

    @ViewBuilder
    private var bodyContent: some View {
        if !state.error.isEmpty {
            errorBanner
        } else if state.submitting {
            submittingBanner
        } else if state.isExistingGit {
            existingRepoBanner
        } else {
            validPathPreview
        }
    }

    private var errorBanner: some View {
        HStack(spacing: Spacing.md) {
            StateMark(state: .failed, color: theme.roleColor(.failure))
                .frame(width: HomeMetrics.wellIconSize, height: HomeMetrics.wellIconSize)
            Text(state.error)
                .font(Typography.font(.body))
                .foregroundStyle(theme.roleColor(.failure))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, HomeMetrics.rowPaddingH)
        .padding(.vertical, HomeMetrics.rowPaddingV)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.roleColor(.failure).opacity(HomeMetrics.dialogErrorFillOpacity), in: RoundedRectangle(cornerRadius: Radius.lg))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.lg)
                .stroke(theme.roleColor(.failure).opacity(HomeMetrics.dialogErrorBorderOpacity), lineWidth: Spacing.pixel)
        )
        .anatomyPart("newProject.error", text: state.error, font: .body)
    }

    private var submittingBanner: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            HStack(spacing: Spacing.md) {
                StateMark(state: .working, color: theme.roleColor(.minga))
                    .frame(width: HomeMetrics.rowMarkSize, height: HomeMetrics.rowMarkSize)
                Text(state.statusText.isEmpty ? "Creating directory and initializing git repository…" : state.statusText)
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, HomeMetrics.rowPaddingH)
            .padding(.vertical, HomeMetrics.rowPaddingV)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.lg))
            .overlay(
                RoundedRectangle(cornerRadius: Radius.lg)
                    .stroke(theme.roleColor(.border).opacity(HomeMetrics.dialogInfoBorderOpacity), lineWidth: Spacing.pixel)
            )
        }
        .anatomyPart("newProject.submitting", text: state.statusText, font: .body)
    }

    private var existingRepoBanner: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            HStack(spacing: Spacing.md) {
                StateMark(state: .done, color: theme.roleColor(.done))
                    .frame(width: HomeMetrics.rowMarkSize, height: HomeMetrics.rowMarkSize)
                Text(existingRepoMessage)
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.roleColor(.info))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, HomeMetrics.rowPaddingH)
            .padding(.vertical, HomeMetrics.rowPaddingV)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.roleColor(.info).opacity(HomeMetrics.dialogInfoFillOpacity), in: RoundedRectangle(cornerRadius: Radius.lg))
            .overlay(
                RoundedRectangle(cornerRadius: Radius.lg)
                    .stroke(theme.roleColor(.info).opacity(HomeMetrics.dialogInfoBorderOpacity), lineWidth: Spacing.pixel)
            )

            Text(existingRepoHint)
                .font(Typography.font(.small))
                .foregroundStyle(theme.roleColor(.textMuted))
                .fixedSize(horizontal: false, vertical: true)
        }
        .anatomyPart("newProject.existingRepo", text: existingRepoMessage, font: .body)
    }

    private var existingRepoMessage: String {
        if !state.statusText.isEmpty {
            return state.statusText
        }
        let target = state.resolvedPath.isEmpty ? state.pathText : state.resolvedPath
        return "Existing git repository found at \(target)."
    }

    private var existingRepoHint: String {
        if !state.createHint.isEmpty {
            return state.createHint
        }
        return "Will register this folder and open Project Home without re-running git init."
    }

    private var validPathPreview: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            if !state.resolvedPath.isEmpty {
                HStack(spacing: Spacing.xs) {
                    Text("Creates")
                        .font(Typography.font(.body))
                        .foregroundStyle(theme.roleColor(.text))
                    Text(HomePathFormatter.segmentMiddleTruncated(state.resolvedPath, maxCharacters: 48))
                        .font(Typography.font(.body, weight: .semibold, design: .monospaced))
                        .foregroundStyle(theme.roleColor(.text))
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            } else if !state.createHint.isEmpty {
                Text(state.createHint)
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.roleColor(.textMuted))
            }

            if !state.steps.isEmpty {
                HomeWrapFlowLayout(horizontalSpacing: Spacing.sm, verticalSpacing: Spacing.sm) {
                    ForEach(Array(state.steps.enumerated()), id: \.offset) { _, step in
                        Text(step)
                            .font(Typography.font(.small))
                            .foregroundStyle(theme.roleColor(.textMuted))
                            .padding(.vertical, HomeMetrics.dialogStepPaddingV)
                            .padding(.horizontal, HomeMetrics.dialogStepPaddingH)
                            .background(theme.roleColor(.text).opacity(HomeMetrics.tagFillOpacity), in: RoundedRectangle(cornerRadius: Radius.sm))
                            .overlay(
                                RoundedRectangle(cornerRadius: Radius.sm)
                                    .stroke(theme.roleColor(.border).opacity(HomeMetrics.subtleBorderOpacity), lineWidth: Spacing.pixel)
                            )
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
        }
        .padding(.horizontal, HomeMetrics.rowPaddingH)
        .padding(.vertical, HomeMetrics.rowPaddingV)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.lg))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.lg)
                .stroke(theme.roleColor(.border).opacity(HomeMetrics.subtleBorderOpacity), lineWidth: Spacing.pixel)
        )
    }

    private var footer: some View {
        HStack(spacing: Spacing.md) {
            Spacer(minLength: 0)

            Button {
                sendAction?(.cancel)
            } label: {
                HStack(spacing: Spacing.md) {
                    Text(state.cancelLabel)
                        .font(Typography.font(.body, weight: .medium))
                        .foregroundStyle(theme.roleColor(.textMuted))
                    if !state.cancelKey.isEmpty {
                        Text(formattedCancelKey)
                            .font(Typography.font(.small, design: .monospaced))
                            .foregroundStyle(theme.roleColor(.textMuted))
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .padding(.horizontal, HomeMetrics.actionPaddingH)
                .frame(height: HomeMetrics.dialogButtonHeight)
                .contentShape(RoundedRectangle(cornerRadius: Radius.md))
            }
            .buttonStyle(.plain)
            .pointingHandCursor(isEnabled: true)
            .anatomyPart("newProject.cancel", text: state.cancelLabel, font: .body)

            Button {
                if state.canSubmit && !state.submitting {
                    sendAction?(.submit)
                }
            } label: {
                HStack(spacing: Spacing.md) {
                    Text(state.submitLabel)
                        .font(Typography.font(.body, weight: .semibold))
                        .foregroundStyle(submitForeground)
                    if !state.submitKey.isEmpty {
                        HomeShortcutLabel(chord: state.submitKey, color: submitShortcutForeground)
                    }
                }
                .padding(.horizontal, Spacing.lg)
                .frame(height: HomeMetrics.dialogButtonHeight)
                .background(submitBackground, in: RoundedRectangle(cornerRadius: Radius.md))
                .overlay {
                    if !isPrimaryEnabled {
                        RoundedRectangle(cornerRadius: Radius.md)
                            .stroke(theme.roleColor(.border).opacity(HomeMetrics.subtleBorderOpacity), lineWidth: Spacing.pixel)
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: Radius.md))
            }
            .buttonStyle(.plain)
            .disabled(!isPrimaryEnabled)
            .pointingHandCursor(isEnabled: isPrimaryEnabled)
            .anatomyPart("newProject.submit", text: state.submitLabel, font: .body)
        }
        .padding(.top, Spacing.lg)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(theme.roleColor(.border).opacity(HomeMetrics.dialogFooterDividerOpacity))
                .frame(height: Spacing.pixel)
        }
    }

    private var formattedCancelKey: String {
        state.cancelKey == "Esc" ? "esc" : state.cancelKey
    }

    private var isPrimaryEnabled: Bool {
        state.canSubmit && !state.submitting
    }

    private var submitBackground: Color {
        isPrimaryEnabled ? theme.roleColor(.focus) : theme.roleColor(.surfaceBar)
    }

    private var submitForeground: Color {
        isPrimaryEnabled ? theme.roleColor(.surfaceBar) : theme.roleColor(.textMuted)
    }

    private var submitShortcutForeground: Color {
        isPrimaryEnabled
            ? theme.roleColor(.surfaceBar).opacity(HomeMetrics.primaryDisabledTextOpacity)
            : theme.roleColor(.textMuted)
    }
}
