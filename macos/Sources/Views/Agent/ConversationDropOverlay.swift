import SwiftUI
import MingaProtocol

/// Draws the conversation's drag feedback (`design/boards/Composer_Image.dc.html`, Drag and drop on macOS): a 2 pt outline inset to the conversation in the focus role, or the error role when nothing attaches, the caption above the composer, and the caret where the files will land.
///
/// It never takes the pointer: the drag itself belongs to the editor view underneath.
struct ConversationDropOverlay: View {
    let state: ConversationDropState
    /// The composer's height, so the caption sits on its top edge.
    let composerHeight: CGFloat

    @Environment(\.themeColors) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var flashOpacity: Double = 0
    @State private var isFlashing = false
    @State private var flashTask: Task<Void, Never>?

    var body: some View {
        ZStack(alignment: .bottom) {
            if let preview = state.preview {
                let ink = preview.attachesAnything ? theme.roleColor(.focus) : theme.roleColor(.failure)
                outline(ink)
                    .anatomyPart("conversation.dropOutline")
                if let caret = preview.caret {
                    caretBar(caret)
                }
                caption(preview, ink: ink)
                    .padding(.bottom, composerHeight + Spacing.sm)
            }
            if state.preview == nil, let caret = state.moveCaret {
                caretBar(caret)
            }
            refusalFlash
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onDisappear { flashTask?.cancel() }
    }

    /// The error outline that flashes once each time the BEAM refuses a drop after release.
    ///
    /// Mounted only while flashing so an invisible overlay never sits in the accessibility hit-test tree over the conversation.
    private var refusalFlash: some View {
        Group {
            if isFlashing {
                outline(theme.roleColor(.failure))
                    .opacity(flashOpacity)
            }
        }
        .onChange(of: state.refusalFlashes) { _, _ in
            runRefusalFlash()
        }
    }

    private func runRefusalFlash() {
        flashTask?.cancel()
        isFlashing = true
        flashTask = Task { @MainActor in
            if reduceMotion {
                flashOpacity = 1.0
                try? await Task.sleep(for: .milliseconds(300))
            } else {
                withAnimation(.linear(duration: 0.04)) { flashOpacity = 1.0 }
                try? await Task.sleep(for: .milliseconds(160))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.16)) { flashOpacity = 0.0 }
                try? await Task.sleep(for: .milliseconds(160))
            }
            guard !Task.isCancelled else { return }
            flashOpacity = 0.0
            isFlashing = false
        }
    }

    /// The 2 pt landing caret, a row tall, in the focus role.
    private func caretBar(_ caret: CGRect) -> some View {
        Rectangle()
            .fill(theme.roleColor(.focus))
            .frame(width: caret.width, height: caret.height)
            .position(x: caret.midX, y: caret.midY)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .anatomyPart("conversation.dropCaret")
    }

    private func outline(_ ink: Color) -> some View {
        RoundedRectangle(cornerRadius: Radius.lg)
            .fill(ink.opacity(0.06))
            .overlay {
                RoundedRectangle(cornerRadius: Radius.lg).strokeBorder(ink, lineWidth: Spacing.hairline)
                    .accessibilityHidden(true)
            }
            .padding(Spacing.hairline)
            .accessibilityHidden(true)
    }

    private func caption(_ preview: ConversationDropPreview, ink: Color) -> some View {
        HStack(spacing: Spacing.sm) {
            if preview.attachesAnything {
                let iconName = switch preview.contentKind {
                case .images: "photo"
                case .text: "doc.text"
                case .mixed: "paperclip"
                case .none: "photo"
                }
                Image(systemName: iconName)
                    .font(Typography.font(.small))
                    .foregroundStyle(theme.roleColor(.textMuted))
            }
            Text(preview.caption)
                .foregroundStyle(theme.roleColor(.text))
                .anatomyPart("conversation.dropCaption", text: preview.caption, font: .body)
            if !preview.reason.isEmpty {
                Text(preview.reason)
                    .foregroundStyle(theme.roleColor(.textMuted))
            }
        }
        .font(Typography.font(.body))
        .lineLimit(1)
        .padding(.horizontal, Spacing.md)
        .padding(.vertical, Spacing.xs)
        .background(Capsule().fill(theme.roleColor(.surfaceRaised)))
        .overlay(Capsule().strokeBorder(ink, lineWidth: Spacing.pixel))
    }
}
