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
    }

    /// The error outline that flashes once each time the BEAM refuses a drop after release.
    ///
    /// It stays in the tree at zero opacity, and a keyframe run keyed to the refusal count shows it, so the flash is
    /// its own animation rather than two writes SwiftUI would coalesce. With Reduce Motion it appears and goes without fading.
    private var refusalFlash: some View {
        outline(theme.roleColor(.failure))
            .keyframeAnimator(initialValue: 0.0, trigger: state.refusalFlashes) { content, opacity in
                content.opacity(opacity)
            } keyframes: { _ in
                if reduceMotion {
                    MoveKeyframe(1.0)
                    LinearKeyframe(1.0, duration: 0.3)
                    MoveKeyframe(0.0)
                } else {
                    LinearKeyframe(1.0, duration: 0.04)
                    LinearKeyframe(1.0, duration: 0.12)
                    CubicKeyframe(0.0, duration: 0.16)
                }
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
            }
            .padding(Spacing.hairline)
    }

    private func caption(_ preview: ConversationDropPreview, ink: Color) -> some View {
        HStack(spacing: Spacing.sm) {
            if preview.attachesAnything {
                Image(systemName: "photo")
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
