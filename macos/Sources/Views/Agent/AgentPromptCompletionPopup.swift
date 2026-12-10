import SwiftUI
import MingaProtocol

/// The composer's `@` file mention and slash command completion, drawn as a popover above the composer.
///
/// The BEAM sends at most 8 rows around the selection and the selection within them; this view never filters or reorders.
/// Rows follow the list row anatomy: 24 pt pitch, the name first, its detail in the secondary colour and the tag right-aligned.
/// There is no icon column: the name says what the row is, and a folder's name ends in `/`.
/// A file row's directory shortens in the middle and the name keeps its width.
struct AgentPromptCompletionPopup: View {
    let completion: Wire.PromptCompletion
    let accept: (String) -> Void

    @Environment(\.themeColors) private var theme

    /// Row pitch for clickable rows (docs/design/anatomy.md, "Row pitch").
    private static let rowPitch: CGFloat = 24

    private var isSlash: Bool { completion.type == 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(completion.candidates.enumerated()), id: \.offset) { index, candidate in
                row(candidate, selected: index == Int(completion.selected))
            }
            if !completion.note.isEmpty {
                Text(completion.note)
                    .font(Typography.font(.small))
                    .foregroundStyle(theme.popupMutedFg)
                    .lineLimit(1)
                    .padding(.leading, Spacing.md)
                    .padding(.trailing, Spacing.md)
                    .frame(maxWidth: .infinity, minHeight: Self.rowPitch, alignment: .leading)
                    .accessibilityLabel(completion.note)
            }
        }
        .padding(.vertical, Spacing.xs)
        .frame(minWidth: 280, maxWidth: 420, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            RoundedRectangle(cornerRadius: Radius.lg)
                .fill(theme.popupBg)
                .shadow(radius: Spacing.md, y: -Spacing.hairline)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radius.lg)
                .strokeBorder(theme.popupBorder.opacity(0.5), lineWidth: Spacing.pixel)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(isSlash ? "Slash command completion" : "File mention completion")
    }

    private func row(_ candidate: Wire.PromptCompletion.Candidate, selected: Bool) -> some View {
        Button {
            accept(candidate.id)
        } label: {
            HStack(spacing: Spacing.sm) {
                Text(candidate.name)
                    .font(Typography.font(.body))
                    .foregroundStyle(selected ? theme.popupSelFg : theme.popupFg)
                    .lineLimit(1)
                    .layoutPriority(2)

                if !candidate.detail.isEmpty {
                    Text(candidate.detail)
                        .font(Typography.font(.small))
                        .foregroundStyle(theme.popupSecondaryFg)
                        .lineLimit(1)
                        .truncationMode(isSlash ? .tail : .middle)
                }

                Spacer(minLength: Spacing.xl)

                if !candidate.tag.isEmpty {
                    Text(candidate.tag)
                        .font(Typography.font(.small))
                        .foregroundStyle(theme.popupMutedFg)
                        .lineLimit(1)
                        .fixedSize()
                        .layoutPriority(1)
                }
            }
            .padding(.horizontal, Spacing.md)
            .frame(height: Self.rowPitch)
            .background(
                RoundedRectangle(cornerRadius: Radius.sm)
                    .fill(selected ? theme.popupSelBg.opacity(0.7) : Color.clear)
                    .padding(.horizontal, Spacing.xs)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel(candidate))
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func accessibilityLabel(_ candidate: Wire.PromptCompletion.Candidate) -> String {
        [candidate.name, candidate.detail, candidate.tag].filter { !$0.isEmpty }.joined(separator: ", ")
    }
}
