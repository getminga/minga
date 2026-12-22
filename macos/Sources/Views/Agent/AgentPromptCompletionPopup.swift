import SwiftUI
import MingaProtocol

/// The composer's `@` file mention and slash command completion, drawn as a popover above the composer.
///
/// The BEAM sends at most 8 rows around the selection and the selection within them; this view never filters or reorders.
/// Rows follow the list row anatomy: 24 pt pitch, the name first, its detail in the secondary colour and the tag right-aligned.
/// There is no icon column: the name says what the row is, and a folder's name ends in `/`.
/// A group heading sits above the first row of each group, and above the first row shown, so a scrolled list still names its group. Headings are not rows: selection and clicks address the rows only.
/// The letters the BEAM says the typed text matched are drawn in the accent colour.
/// A file row's directory shortens in the middle and the name keeps its width.
struct AgentPromptCompletionPopup: View {
    let completion: Wire.PromptCompletion
    let accept: (String) -> Void

    @Environment(\.themeColors) private var theme

    private var isSlash: Bool { completion.type == 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(completion.candidates.enumerated()), id: \.offset) { index, candidate in
                if let heading = Self.heading(completion.candidates, at: index) {
                    groupHeading(heading, isFirst: index == 0)
                }
                row(candidate, selected: index == Int(completion.selected))
            }
            if !completion.note.isEmpty {
                Text(completion.note)
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.popupMutedFg)
                    .lineLimit(1)
                    .padding(.horizontal, Spacing.lg)
                    .frame(maxWidth: .infinity, minHeight: ConversationMetrics.completionRowHeight, alignment: .leading)
                    .accessibilityLabel(completion.note)
            }
        }
        .padding(.bottom, Spacing.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(theme.popupBg)
        .clipShape(RoundedRectangle(cornerRadius: ConversationMetrics.cardRadius))
        .overlay(
            RoundedRectangle(cornerRadius: ConversationMetrics.cardRadius)
                .strokeBorder(theme.popupBorder, lineWidth: Spacing.pixel)
        )
        .shadow(radius: Spacing.lg, y: Spacing.xs)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(isSlash ? "Slash command completion" : "File mention completion")
    }

    private func row(_ candidate: Wire.PromptCompletion.Candidate, selected: Bool) -> some View {
        Button {
            accept(candidate.id)
        } label: {
            HStack(spacing: ConversationMetrics.completionColumnGap) {
                name(candidate)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(minWidth: ConversationMetrics.completionNameColumnWidth, alignment: .leading)
                    .layoutPriority(1)

                if !candidate.detail.isEmpty {
                    Text(candidate.detail)
                        .font(Typography.font(.body))
                        .foregroundStyle(selected ? theme.popupFg.opacity(0.85) : theme.popupMutedFg)
                        .lineLimit(1)
                        .truncationMode(isSlash ? .tail : .middle)
                }

                Spacer(minLength: Spacing.lg)

                if !candidate.tag.isEmpty {
                    tagView(candidate.tag, selected: selected)
                        .fixedSize()
                        .layoutPriority(2)
                }
            }
            .padding(.horizontal, Spacing.lg)
            .frame(maxWidth: .infinity, minHeight: ConversationMetrics.completionRowHeight, alignment: .leading)
            .background(selected ? theme.accent.opacity(0.16) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel(candidate))
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    @ViewBuilder
    private func tagView(_ tag: String, selected: Bool) -> some View {
        let secondaryColor = selected ? theme.popupFg.opacity(0.85) : theme.popupMutedFg

        if tag == "current" {
            currentBadge()
        } else if tag.hasPrefix("current · ") {
            let level = String(tag.dropFirst("current · ".count))
            HStack(spacing: Spacing.sm) {
                currentBadge()
                Text(level)
                    .font(Typography.font(.body))
                    .foregroundStyle(secondaryColor)
                    .lineLimit(1)
            }
        } else {
            Text(tag)
                .font(Typography.font(.body))
                .foregroundStyle(secondaryColor)
                .lineLimit(1)
        }
    }

    private func currentBadge() -> some View {
        Text("current")
            .font(Typography.font(.small, weight: .medium))
            .foregroundStyle(theme.accent)
            .lineLimit(1)
            .padding(.horizontal, Spacing.sm)
            .padding(.vertical, Spacing.hairline)
            .background(
                RoundedRectangle(cornerRadius: Radius.sm)
                    .fill(theme.accent.opacity(0.14))
            )
    }

    /// The heading drawn above row `index`: its group, when it starts a group or is the first row shown.
    static func heading(_ candidates: [Wire.PromptCompletion.Candidate], at index: Int) -> String? {
        guard index >= 0, index < candidates.count else { return nil }
        let group = candidates[index].group
        if group.isEmpty { return nil }
        if index > 0 && candidates[index - 1].group == group { return nil }
        return group
    }

    private func groupHeading(_ title: String, isFirst: Bool) -> some View {
        Text(title)
            .font(Typography.font(.small, weight: .semibold))
            .foregroundStyle(theme.popupGroupFg)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, Spacing.lg)
            .padding(.top, isFirst ? Spacing.md : Spacing.lg)
            .padding(.bottom, Spacing.hairline)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }

    private func name(_ candidate: Wire.PromptCompletion.Candidate) -> Text {
        guard !candidate.matches.isEmpty else {
            return Text(candidate.name).font(Typography.font(.emphasis)).foregroundStyle(theme.popupFg)
        }
        return Text(TextHighlighting.attributedString(
            candidate.name,
            matchPositions: Set(candidate.matches.map(Int.init)),
            baseFont: Typography.font(.emphasis),
            matchFont: Typography.font(.emphasis, weight: .semibold),
            baseColor: theme.popupFg,
            matchColor: theme.accent
        ))
    }

    private func accessibilityLabel(_ candidate: Wire.PromptCompletion.Candidate) -> String {
        [candidate.name, candidate.detail, candidate.tag].filter { !$0.isEmpty }.joined(separator: ", ")
    }
}
