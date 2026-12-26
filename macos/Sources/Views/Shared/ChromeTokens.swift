import AppKit
import SwiftUI

/// Frontend-owned chrome gaps. Editor cells and scroll tracks keep their own metrics.
nonisolated public enum Spacing {
    /// 1pt: optical separation for compact badges and rules.
    public static let pixel: CGFloat = 1
    /// 2pt: badge internals and tight vertical rhythm.
    public static let hairline: CGFloat = 2
    /// 4pt: tight inline groups.
    public static let xs: CGFloat = 4
    /// 6pt: compact row gaps and vertical control padding.
    public static let sm: CGFloat = 6
    /// 8pt: default control gaps and insets.
    public static let md: CGFloat = 8
    /// 12pt: comfortable rows and panel insets.
    public static let lg: CGFloat = 12
    /// 16pt: separation between groups.
    public static let xl: CGFloat = 16
    /// 20pt: section padding.
    public static let xxl: CGFloat = 20
    /// 24pt: spacious empty-state and dialog insets.
    public static let panel: CGFloat = 24
    /// 32pt: major section breaks.
    public static let section: CGFloat = 32
}

/// Title bar insets shared by the shell layout and the wordmark.
enum TitleBarMetrics {
    /// 12pt: space around the trailing and bottom edges of the native window controls.
    static let trafficLightGap: CGFloat = Spacing.lg
    /// 12pt: the wordmark's leading inset in full screen, where the traffic lights were.
    static let fullScreenLeadingInset: CGFloat = Spacing.lg
    /// 30pt: the title bar height when the native controls are absent in full screen.
    static let fullScreenHeight: CGFloat = 30
    /// 40pt: room for the 15pt `minga` wordmark, so the centred title never runs under it.
    static let wordmarkWidth: CGFloat = 40
}

/// Chrome text sizes and shared styles, independent of theme and editor state.
public enum Typography {
    /// Named point sizes, including display-only symbols that must not shrink to body text.
    nonisolated public enum Step: CGFloat, Sendable {
        case tiny = 7
        case symbol = 8
        case micro = 9
        case caption = 10
        case small = 11
        case body = 12
        case emphasis = 13
        case title = 14
        case toolbar = 15
        case heading = 16
        case illustration = 20
        case completion = 22
        case action = 24
    }

    /// Builds a chrome font with explicit size, weight, and design.
    public static func font(_ size: Step, weight: Font.Weight = .regular, design: Font.Design = .default) -> Font {
        .system(size: size.rawValue, weight: weight, design: design)
    }

    /// Key columns and candidate rows share this compact monospaced style.
    public static let monospacedSmall = font(.small, weight: .medium, design: .monospaced)

    /// Keeps runtime editor-relative text sizing explicit without assigning it a chrome step.
    public static func relative(to pointSize: CGFloat, scale: CGFloat = 1, weight: Font.Weight = .regular, design: Font.Design = .default) -> Font {
        .system(size: pointSize * scale, weight: weight, design: design)
    }
}

/// Chrome corner treatments, unrelated to scroll-thumb geometry.
nonisolated public enum Radius {
    /// 1pt: a narrow active-row accent, not a rounded card.
    public static let accent: CGFloat = 1
    /// 4pt: compact rows, badges, and fields.
    public static let sm: CGFloat = 4
    /// 6pt: small panels and controls.
    public static let md: CGFloat = 6
    /// 8pt: overlays and cards.
    public static let lg: CGFloat = 8
    /// 12pt: large cards and prompt capsules.
    public static let xl: CGFloat = 12
}

/// Empty state: every empty list and every notice with actions (docs/design/anatomy.md, "Empty state").
/// Split pane header rail (#5571, ADR-0009): one 32 pt flat Xcode-style Jump Bar shared by file and session split panes.
/// Focused panes sit on a slightly brighter intermediate shade between `surfaceBar` and `surface` (`editorBg`) with
/// a 2 pt bottom focus accent underline; unfocused panes stay on `surfaceBar` with a 1 pt bottom hairline divider.
nonisolated public enum PaneHeaderMetrics {
    public static let height: CGFloat = Spacing.section
    public static let railPaddingH: CGFloat = Spacing.xl
    public static let iconSize: CGFloat = Typography.Step.title.rawValue
    public static let breadcrumbIconSize: CGFloat = Typography.Step.body.rawValue
    public static let breadcrumbChevronSize: CGFloat = Typography.Step.caption.rawValue
    public static let breadcrumbGap: CGFloat = Spacing.xs
    public static let iconToTitleGap: CGFloat = Spacing.md
    public static let secondaryToMetaGap: CGFloat = Spacing.md
    public static let modifiedDotSize: CGFloat = 5
    public static let hairlineHeight: CGFloat = Spacing.pixel
    public static let focusUnderlineHeight: CGFloat = Spacing.hairline
    public static let focusedSurfaceBarTintOpacity = 0.60
    public static let unfocusedReviewOpacity = 0.75
    public static let unfocusedHairlineOpacity = 0.35
    public static let breadcrumbChevronOpacity = 0.55
}

public enum EmptyStateMetrics {
    /// Inset from the panel edge, and the leading edge the title, why line and action keys share.
    public static let inset = Spacing.panel
    /// The trailing inset of the title, why line and action labels: a list row's trailing inset (`lg`), as in the TUI, so a sidebar's short line has the panel's width to fit in instead of wrapping early.
    public static let trailingInset = Spacing.lg
    public static let glyphToTitle = Spacing.sm
    public static let titleToWhy = Spacing.xs
    public static let whyToActions = Spacing.xxl
    /// Row pitch of an action: every clickable row is at least 24pt tall.
    public static let actionPitch: CGFloat = 24
    /// The key column is as wide as the widest key plus this gap.
    public static let keyColumnGap = Spacing.lg
}

/// Conversation, composer, tool step, approval, question, and completion metrics from the Chrome_Chat boards (docs/design/anatomy.md).
/// Frame heights, line heights, and 10pt/14pt card radii live here so shared chrome tokens for other surfaces stay unchanged.
public enum ConversationMetrics {
    /// 16pt: shared horizontal outer inset for pane label, transcript, queue, question card, and composer.
    public static let outerInset = Spacing.xl
    /// 760pt: centered reading column max width shared across all conversation layers.
    public static let readingMaxWidth: CGFloat = 760
    /// 10pt: rounded corner radius for turn boxes, approval cards, question cards, completion popups, and hover cards.
    public static let cardRadius: CGFloat = Spacing.md + Spacing.hairline
    /// 12pt: rounded corner radius for the composer capsule and its footer toolbar.
    public static let composerRadius: CGFloat = Radius.xl
    /// 16pt: horizontal padding inside user prompt cards.
    public static let turnPaddingH: CGFloat = Spacing.xl
    /// 12pt: top padding inside user prompt cards.
    public static let turnPaddingTop: CGFloat = Spacing.lg
    /// 12pt: bottom padding inside user prompt cards.
    public static let turnPaddingBottom: CGFloat = Spacing.lg
    /// 5pt: gap between rows inside a turn container.
    public static let turnSpeakerGap: CGFloat = Spacing.xs + Spacing.pixel
    /// 0.52: neutral `surfaceRaised` tint opacity for resting user prompt cards.
    public static let userCardFillOpacity: Double = 0.52
    /// 0.28: softer `surfaceRaised` tint opacity for resting user prompt cards on light themes.
    public static let userCardFillOpacityLight: Double = 0.28
    /// 0.18: hairline neutral border opacity for resting user prompt cards.
    public static let userCardBorderOpacity: Double = 0.18
    /// 0.24: softer hairline neutral border opacity for resting user prompt cards on light themes.
    public static let userCardBorderOpacityLight: Double = 0.24
    /// 13.5pt: answer prose and user prompt reading size.
    public static let proseFontSize: CGFloat = 13.5
    /// 21.5pt: line height for 13.5pt conversation prose.
    public static let proseLineHeight: CGFloat = 21.5
    /// Line spacing added to 13.5pt system prose to reach 21.5pt leading.
    public static let proseLineSpacing: CGFloat = lineSpacing(
        for: NSFont.systemFont(ofSize: proseFontSize, weight: .regular),
        lineHeight: proseLineHeight
    )
    /// 0.78: regular prose foreground opacity so semibold anchors and headings stand out at 100%.
    public static let proseOpacity: Double = 0.78
    /// 12pt: vertical gap between adjacent prose paragraphs.
    public static let paragraphGap: CGFloat = Spacing.lg
    /// 6pt: vertical gap between adjacent list items.
    public static let listItemGap: CGFloat = Spacing.sm
    /// 10pt: vertical gap before a list.
    public static let listBeforeGap: CGFloat = Spacing.md + Spacing.hairline
    /// 14pt: vertical gap after a list.
    public static let listAfterGap: CGFloat = Spacing.lg + Spacing.hairline
    /// 16pt: vertical gap before a heading.
    public static let headingBeforeGap: CGFloat = Spacing.xl
    /// 8pt: vertical gap after a heading.
    public static let headingAfterGap: CGFloat = Spacing.md
    /// 16pt: hanging-indent base marker column width and nested indent step for list items.
    public static let listIndentStep: CGFloat = Spacing.xl
    /// 0.35: muted foreground opacity for bullet and ordinal list markers.
    public static let listMarkerOpacity: Double = 0.35
    /// 12.5pt: option label size inside the pinned question card.
    public static let questionOptionFontSize: CGFloat = 12.5
    /// 2.5pt: leading needs-you accent edge width on focused approval cards.
    public static let approvalEdgeWidth: CGFloat = 2.5
    /// 0.065: subtle needs-you fill tint for active approval cards sitting on the canvas.
    public static let approvalFocusedTintOpacity: Double = 0.065
    /// 0.38: warm needs-you border opacity for approval cards at rest while the composer holds focus.
    public static let approvalBorderOpacity: Double = 0.38
    /// 0.45: muted border opacity for unfocused approval cards.
    public static let approvalUnfocusedBorderOpacity: Double = 0.45
    /// 0.55: subtle background opacity for the compact reply footer chip.
    public static let replyFooterBgOpacity: Double = 0.55
    /// 0.35: subtle border opacity for the compact reply footer chip.
    public static let replyFooterBorderOpacity: Double = 0.35
    /// Scale factor for 12pt inline code spans inside 13.5pt prose.
    public static let inlineCodeScale: CGFloat = Typography.Step.body.rawValue / proseFontSize
    /// 12pt: fixed leading mark column width for tool steps and thinking headers.
    public static let stepMarkColumnWidth: CGFloat = Typography.Step.body.rawValue
    /// 10pt: gap after the status mark in tool steps and thinking headers.
    public static let stepMarkGap: CGFloat = Spacing.md + Spacing.hairline
    /// 26pt: minimum row height for a single tool step.
    public static let toolStepMinHeight: CGFloat = 26
    /// 24pt: minimum row height for a thinking block header.
    public static let thinkingHeaderMinHeight: CGFloat = 24
    /// 20pt: line height for 13pt thinking body text.
    public static let thinkingLineHeight: CGFloat = 20
    /// Line spacing added to 13pt system text to reach 20pt line height.
    public static let thinkingLineSpacing: CGFloat = lineSpacing(
        for: NSFont.systemFont(ofSize: Typography.Step.emphasis.rawValue, weight: .regular),
        lineHeight: thinkingLineHeight
    )
    /// 2pt: left accent rule width for thinking body text.
    public static let thinkingRuleWidth: CGFloat = Spacing.hairline
    /// 5pt: leading offset aligning the thinking rule under the 12pt mark column center.
    public static let thinkingRuleLeadingOffset: CGFloat = Spacing.sm - Spacing.pixel
    /// 10pt: horizontal padding inside expanded tool output and diff preview rows.
    public static let insetCodePaddingH: CGFloat = Spacing.md + Spacing.hairline
    /// 18pt: line height for 12pt monospaced expanded tool output.
    public static let monoOutputLineHeight: CGFloat = 18
    /// Line spacing added to 12pt monospaced text to reach 18pt line height.
    public static let monoOutputLineSpacing: CGFloat = lineSpacing(
        for: NSFont.monospacedSystemFont(ofSize: Typography.Step.body.rawValue, weight: .regular),
        lineHeight: monoOutputLineHeight
    )
    /// 200pt: maximum scroll height for expanded tool output.
    public static let toolOutputMaxHeight: CGFloat = 200
    /// 22pt: line height for 12pt monospaced approval diff preview lines.
    public static let approvalDiffLineHeight: CGFloat = 22
    /// Line spacing added to 12pt monospaced diff lines to reach 22pt line height.
    public static let approvalDiffLineSpacing: CGFloat = lineSpacing(
        for: NSFont.monospacedSystemFont(ofSize: Typography.Step.body.rawValue, weight: .regular),
        lineHeight: approvalDiffLineHeight
    )
    /// 3pt: vertical padding per single-line diff preview row so one line measures ~22pt.
    public static let approvalDiffRowPaddingV: CGFloat = Spacing.xs - Spacing.pixel
    /// 10pt: vertical gap between approval header, preview, and access lines.
    public static let approvalSectionGap: CGFloat = Spacing.md + Spacing.hairline
    /// 22pt: compact pill height for inline trailing action chips inside a 26pt tool step row.
    public static let toolActionChipHeight: CGFloat = 22
    /// 26pt: height of standalone approval action pills.
    public static let pillHeight: CGFloat = 26
    /// 10pt: horizontal padding inside standalone approval action pills.
    public static let pillPaddingH: CGFloat = Spacing.md + Spacing.hairline
    /// 7pt: gap between icon, label, and key inside pill controls.
    public static let pillContentGap: CGFloat = Spacing.md - Spacing.pixel
    /// 22pt: height of composer controls (attachments button, model pill, and overflow menu).
    public static let composerControlHeight: CGFloat = 22
    /// 8pt: horizontal padding inside the composer model selector hover pill.
    public static let composerPillPaddingH: CGFloat = Spacing.md
    /// 24pt: diameter of circular Send, Continue, and Stop composer buttons.
    public static let sendButtonSize: CGFloat = 24
    /// 24pt: fallback single-row text height in the composer when geometry is unavailable.
    public static let composerFallbackRowHeight: CGFloat = 24
    /// 10pt: top padding above the composer text writing zone.
    public static let composerTextPaddingTop: CGFloat = Spacing.md + Spacing.hairline
    /// 4pt: bottom padding below the composer text writing zone before the control row.
    public static let composerTextPaddingBottom: CGFloat = Spacing.xs
    /// 5pt: vertical padding around the composer control row.
    public static let composerControlsPaddingV: CGFloat = Spacing.xs + Spacing.pixel
    /// 14pt: horizontal padding around the composer text writing zone.
    public static let composerTextPaddingH: CGFloat = Spacing.lg + Spacing.hairline
    /// 12pt: state mark box in the pane label.
    public static let paneLabelMarkSize: CGFloat = Typography.Step.body.rawValue
    /// 28pt: row height in the composer completion popup.
    public static let completionRowHeight: CGFloat = 28
    /// 10pt: column gap in the composer completion popup.
    public static let completionColumnGap: CGFloat = Spacing.md + Spacing.hairline
    /// 110pt: fixed minimum width of the name column in completion popups.
    public static let completionNameColumnWidth: CGFloat = 110
    /// 70pt: label column width in the model hover card.
    public static let hoverLabelWidth: CGFloat = 70
    /// 340pt: ideal width of the model hover card.
    public static let hoverCardWidth: CGFloat = 340
    /// 3pt: vertical padding inside model hover card rows.
    public static let hoverRowPaddingV: CGFloat = Spacing.xs - Spacing.pixel
    /// 240pt: maximum scroll height for the expanded activity rail body.
    public static let railMaxHeight: CGFloat = 240
    /// 1.5pt: subtle left rule width for expanded activity rails.
    public static let railRuleWidth: CGFloat = 1.5
    /// 4pt: vertical padding inside the quiet borderless activity rail disclosure line.
    public static let railHeaderPaddingV: CGFloat = Spacing.xs
    /// 6pt: top vertical padding inside the expanded activity rail body.
    public static let railBodyPaddingTop: CGFloat = Spacing.sm
    /// 6pt: bottom vertical padding inside the expanded activity rail body.
    public static let railBodyPaddingBottom: CGFloat = Spacing.sm
    /// 24pt: minimum row height for compact steps inside an activity rail.
    public static let railRowMinHeight: CGFloat = 24
    /// 6pt: vertical padding inside the sticky prompt anchor bar.
    public static let stickyBarPaddingV: CGFloat = Spacing.sm
    /// 12pt: horizontal padding inside the sticky prompt anchor bar.
    public static let stickyBarPaddingH: CGFloat = Spacing.lg
    /// 72 chars: maximum stripped length for short single-line system milestones grouped as centered hairlines.
    public static let milestoneMaxLength: Int = 72
    /// 900,000 ms (15 min): quiet gap threshold before inserting a relative-time divider between exchanges.
    public static let timeGapThresholdMs: UInt64 = 15 * 60 * 1_000
    /// 0.11: subtle hairline opacity for centered milestone and relative-time dividers.
    public static let dividerRuleOpacity: Double = 0.11
    /// 0.92: backing fill opacity for the hover-only timestamp and token metadata pill.
    public static let hoverMetaPillOpacity: Double = 0.92
    /// 0.35: hairline border opacity for the hover-only timestamp and token metadata pill.
    public static let hoverMetaBorderOpacity: Double = 0.35
    /// 2.5pt: leading focus accent bar width on keyboard-focused replies, activity rails, and code blocks.
    public static let focusBarWidth: CGFloat = 2.5
    /// 0.06: subtle focus wash opacity behind keyboard-focused transcript items.
    public static let focusWashOpacity: Double = 0.06
    /// 0.06: subtle focus wash opacity behind keyboard-focused activity rails.
    public static let focusRailWashOpacity: Double = 0.06
    /// 0.65: focus border opacity on keyboard-focused user prompt cards.
    public static let focusBorderOpacity: Double = 0.65

    private static func lineSpacing(for font: NSFont, lineHeight: CGFloat) -> CGFloat {
        max(0, lineHeight - (font.ascender - font.descender + font.leading))
    }
}

/// Direction A Review sidebar metrics (#5628).
public enum TaskReviewMetrics {
    /// 16pt: horizontal inset for the 32pt Review header rail.
    public static let headerPaddingH: CGFloat = PaneHeaderMetrics.railPaddingH
    /// 12pt: horizontal outer inset around the Task Summary card and Decision Pill Bar.
    public static let cardOuterMarginH: CGFloat = Spacing.lg
    /// 10pt: top inset above the Task Summary card.
    public static let cardOuterMarginTop: CGFloat = Spacing.md + Spacing.hairline
    /// 12pt: inner horizontal padding inside the Task Summary card.
    public static let cardPaddingH: CGFloat = Spacing.lg
    /// 10pt: inner vertical padding inside the Task Summary card.
    public static let cardPaddingV: CGFloat = Spacing.md + Spacing.hairline
    /// 8pt: corner radius of the recessed Task Summary card.
    public static let cardRadius: CGFloat = Radius.lg
    /// 3pt: slim segmented progress bar height.
    public static let progressBarHeight: CGFloat = 3
    /// 25pt: height of clickable decision pills in the pinned action bar.
    public static let pillHeight: CGFloat = 25
    /// 8pt: horizontal inner padding of decision pills.
    public static let pillPaddingH: CGFloat = Spacing.md
    /// 6pt: gap between decision pills.
    public static let pillGap: CGFloat = Spacing.sm
    /// 22pt: hit size for the `···` overflow menu button in the header rail.
    public static let overflowButtonSize: CGFloat = 22
    /// 17pt: minimum width of the aligned monospaced shortcut key column.
    public static let keyColumnMinWidth: CGFloat = 17
    /// 5pt: pending dot diameter on unreviewed hunk rows.
    public static let pendingDotSize: CGFloat = PaneHeaderMetrics.modifiedDotSize
    /// 32pt: leading indent for hunk rows beneath a file row.
    public static let hunkLeading: CGFloat = Spacing.section
    /// 6pt: corner radius of the recessed inline diff container.
    public static let diffContainerRadius: CGFloat = Radius.md
    /// 20pt: height of one diff line inside the grouped horizontal scroll box (N*20 + 8 <= N*28).
    public static let diffLineHeight: CGFloat = 20
    /// 10pt: outer margin below the Decision Pill Bar before the pinned bottom hairline.
    public static let pillBarMarginBottom: CGFloat = Spacing.md + Spacing.hairline
    /// 172pt: conservative pinned-top height fallback before the first geometry measurement pass.
    public static let estimatedPinnedHeight: CGFloat = 172
}

/// Home (`*home*`) and window-level `New project` dialog metrics (docs/design/anatomy.md, "Home (*home*)").
/// All fills and borders reference shipping theme roles (`surface`, `surface_bar`, `border`, `focus`, `text`, `text_muted`, etc.).
public enum HomeMetrics {
    /// 1100pt: resting max content width centered inside the Home pane.
    public static let maxWidth: CGFloat = 1100
    /// 7:5 leading-to-trailing column ratio in two-column desktop layout.
    public static let columnLeadingRatio: CGFloat = 7
    public static let columnTrailingRatio: CGFloat = 5
    /// 20pt: gap between the two columns (`xxl`).
    public static let columnGap: CGFloat = Spacing.xxl
    /// 840pt: Home-pane width (not window width) at or above which the two-column grid holds; below it stacks vertically.
    public static let collapseWidth: CGFloat = 840
    /// 12pt: card corner radius (`Radius.xl`) for composer, list cards, and the `New project` dialog.
    public static let cardRadius: CGFloat = Radius.xl
    /// 36pt: tonal card header height.
    public static let cardHeaderHeight: CGFloat = 36
    /// 36pt: tonal card footer height (pins `All sessions`).
    public static let cardFooterHeight: CGFloat = 36
    /// 28×28pt: monochrome icon well inside list rows.
    public static let rowWellSize: CGFloat = 28
    /// 36×36pt: monochrome icon well beside the Project Home hero heading.
    public static let heroWellSize: CGFloat = 36
    /// 420pt: minimum height of `Recent chats` on both Outside Home and Project Home.
    public static let chatsMinHeight: CGFloat = 420
    /// 3pt: flush leading bar width for focused and `needs_you` attention rows.
    public static let leadingBarWidth: CGFloat = 3
    /// 14pt / 16pt / 6pt / 16pt: composer writing-zone padding.
    public static let composerPaddingTop: CGFloat = Spacing.lg + Spacing.hairline
    public static let composerPaddingTrailing: CGFloat = Spacing.xl
    public static let composerPaddingBottom: CGFloat = Spacing.sm
    public static let composerPaddingLeading: CGFloat = Spacing.xl
    /// 2..6 line auto-grow bounds for the inline composer.
    public static let composerMinLines: Int = 2
    public static let composerMaxLines: Int = 6
    public static let composerLineHeight: CGFloat = 21
    /// Line spacing added to 14pt system prose in the composer to reach 21pt leading.
    public static let composerLineSpacing: CGFloat = {
        let font = NSFont.systemFont(ofSize: Typography.Step.title.rawValue, weight: .regular)
        return max(0, composerLineHeight - (font.ascender - font.descender + font.leading))
    }()
    public static let composerMinHeight: CGFloat = 58
    public static let composerMaxHeight: CGFloat = 146
    /// Composer bottom control bar padding (`4pt` top, `12pt` horizontal, `10pt` bottom).
    public static let composerControlsPaddingTop: CGFloat = Spacing.xs
    public static let composerControlsPaddingH: CGFloat = Spacing.lg
    public static let composerControlsPaddingBottom: CGFloat = Spacing.md + Spacing.hairline
    /// 24pt: circular Send button diameter and composer target badge height.
    public static let sendButtonSize: CGFloat = 24
    public static let targetBadgeHeight: CGFloat = 24
    /// 28pt: quick-action button height and Project Home `Review` header button height.
    public static let actionHeight: CGFloat = 28
    public static let actionPaddingH: CGFloat = Spacing.md + Spacing.hairline
    /// 10pt H / 8pt V: row padding inside project, file, and chat cards.
    public static let rowPaddingH: CGFloat = Spacing.md + Spacing.hairline
    public static let rowPaddingV: CGFloat = Spacing.md
    /// 20pt: passive status badge and technical tag height.
    public static let badgeHeight: CGFloat = 20
    public static let badgePaddingH: CGFloat = Spacing.md
    public static let tagPaddingH: CGFloat = Spacing.sm
    /// 6pt: inner inset around rows inside a card body.
    public static let cardInnerPadding: CGFloat = Spacing.sm
    /// 16pt: horizontal inset inside tonal card headers.
    public static let cardHeaderPaddingH: CGFloat = Spacing.xl
    /// 8pt: horizontal inset inside tonal card footers.
    public static let cardFooterPaddingH: CGFloat = Spacing.md
    /// 24pt / 24pt / 26pt: outer padding around the centered Home grid.
    public static let outerPaddingH: CGFloat = Spacing.panel
    public static let outerPaddingTop: CGFloat = Spacing.panel
    public static let outerPaddingBottom: CGFloat = Spacing.panel + Spacing.hairline
    /// 16pt: gap between top hero header and the two-column grid.
    public static let headerToGridGap: CGFloat = Spacing.xl
    /// 14pt: vertical stack gap between composer, quick actions, and primary list card.
    public static let leftColumnGap: CGFloat = Spacing.lg + Spacing.hairline
    /// 21pt: leading indent aligning chat snippets and badges beneath the row title (`13pt` mark + `8pt` gap).
    public static let chatBodyIndent: CGFloat = Typography.Step.emphasis.rawValue + Spacing.md
    /// 32pt: Instrument Serif italic hero wordmark size on Outside Home.
    public static let wordmarkHeroSize: CGFloat = Spacing.section
    /// 22pt: Project Home / Folder Home title size.
    public static let projectTitleSize: CGFloat = Typography.Step.completion.rawValue
    /// 560pt max-width, 40pt header, 16pt body padding, 28pt button for `New project` dialog.
    public static let dialogMaxWidth: CGFloat = 560
    public static let dialogHeaderHeight: CGFloat = 40
    public static let dialogBodyPadding: CGFloat = Spacing.xl
    public static let dialogButtonHeight: CGFloat = 28
    public static let dialogTopOffset: CGFloat = 42
    public static let dialogStepPaddingV: CGFloat = Spacing.xs - Spacing.pixel
    public static let dialogStepPaddingH: CGFloat = Spacing.md - Spacing.pixel
    /// 2pt: gap between stacked macOS CUA modifier glyphs (`⇧ ⌘ N`).
    public static let modifierGap: CGFloat = Spacing.hairline
    /// 12pt: fixed width for right-aligned row jump ordinals `1`..`9`.
    public static let jumpKeyWidth: CGFloat = Spacing.lg
    /// State mark diameters inside Home badges, composer status, and chat rows.
    public static let badgeMarkSize: CGFloat = Typography.Step.small.rawValue
    public static let rowMarkSize: CGFloat = Typography.Step.emphasis.rawValue
    public static let wellIconSize: CGFloat = Typography.Step.title.rawValue
    public static let heroWellIconSize: CGFloat = Typography.Step.heading.rawValue
    public static let statusDotSize: CGFloat = Spacing.sm
    public static let caretWidth: CGFloat = Spacing.hairline
    public static let caretHeight: CGFloat = Typography.Step.toolbar.rawValue
    /// Hairline, ring, wash, and tint opacities matched to `Chrome_Home` and `Chrome_Home_Dialog`.
    public static let borderOpacity: Double = 0.42
    public static let neutralButtonBorderOpacity: Double = 0.34
    public static let subtleBorderOpacity: Double = 0.18
    public static let tagBorderOpacity: Double = 0.25
    public static let composerBorderOpacity: Double = 0.50
    public static let composerFocusBorderOpacity: Double = 0.80
    public static let composerFocusRingOpacity: Double = 0.14
    public static let washOpacity: Double = 0.08
    public static let disabledSendWashOpacity: Double = 0.08
    public static let wellFillOpacity: Double = 0.055
    public static let tagFillOpacity: Double = 0.06
    public static let badgeFillOpacity: Double = 0.16
    public static let attentionRowFillOpacity: Double = 0.09
    public static let attentionRowBorderOpacity: Double = 0.36
    public static let focusRowFillOpacity: Double = 0.14
    public static let focusRowBorderOpacity: Double = 0.42
    public static let dashedBorderOpacity: Double = 0.60
    public static let dialogBackdropOpacity: Double = 0.58
    public static let dialogFocusBorderOpacity: Double = 0.65
    public static let dialogErrorBorderOpacity: Double = 0.40
    public static let dialogErrorFillOpacity: Double = 0.12
    public static let dialogInfoBorderOpacity: Double = 0.35
    public static let dialogInfoFillOpacity: Double = 0.12
    public static let dialogHeaderDividerOpacity: Double = 0.35
    public static let dialogFooterDividerOpacity: Double = 0.25
    public static let primaryDisabledTextOpacity: Double = 0.78
}

/// `Servus.` onboarding wizard metrics (docs/design/anatomy.md, "Onboarding (Servus.)").
/// All fills and borders reference shipping theme roles (`surface`, `surface_bar`, `border`, `focus`, `minga`, `done`, `failure`, `group`, `text`, `text_muted`).
public enum OnboardingMetrics {
    /// 1080pt: max content width centered inside the onboarding pane.
    public static let maxWidth: CGFloat = 1080
    /// 7:5 leading-to-trailing column ratio (`anatomy.md`).
    public static let columnLeadingRatio: CGFloat = 7
    /// 6:5 leading-to-trailing column ratio for Step 2 Appearance so `retry.ex` fits without clipping `do` at 1440pt.
    public static let appearanceColumnLeadingRatio: CGFloat = 6
    public static let columnTrailingRatio: CGFloat = 5
    /// 20pt: gap between the two columns (`xxl`).
    public static let columnGap: CGFloat = Spacing.xxl
    /// 840pt: pane width at or above which the 7:5 grid holds; below it stacks vertically and hides the subtitle.
    public static let collapseWidth: CGFloat = 840
    /// 12pt: card corner radius (`Radius.xl`), plain `surface` body with `border` hairline.
    public static let cardRadius: CGFloat = Radius.xl
    /// 36pt: tonal card header and code block header height.
    public static let headerHeight: CGFloat = 36
    /// 36pt: footer bar height anchor.
    public static let footerHeight: CGFloat = 36
    /// 28pt standard / 24pt compact flush segmented control heights.
    public static let segmentedHeight: CGFloat = 28
    public static let segmentedCompactHeight: CGFloat = 24
    /// Action button heights: 32pt primary, 28pt secondary, 24pt compact toggle.
    public static let buttonHeight: CGFloat = 32
    public static let secondaryButtonHeight: CGFloat = 28
    public static let compactButtonHeight: CGFloat = 24
    /// 2pt: gap between stacked macOS CUA modifier glyphs (`⇧ ⌘ P`).
    public static let modifierGap: CGFloat = Spacing.hairline
    /// Step card opacity ladder: 100% current, 76% completed, 36% future.
    public static let stepOpacityCurrent: Double = 1.0
    public static let stepOpacityCompleted: Double = 0.76
    public static let stepOpacityFuture: Double = 0.36
    /// Choice card opacities: 72% unselected resting (100% hover), 68% selected focus border.
    public static let choiceOpacityUnselected: Double = 0.72
    public static let choiceSelectedBorderOpacity: Double = 0.68
    /// Theme card resting opacity when unselected.
    public static let themeOpacityUnselected: Double = 0.76
    /// Outer shell and inner layout insets matched to `Chrome_Onboarding_Core.dc.html`.
    public static let shellPaddingH: CGFloat = Spacing.xxl
    public static let headerPaddingTop: CGFloat = Spacing.xl
    public static let headerPaddingBottom: CGFloat = Spacing.lg
    public static let bodyPaddingTop: CGFloat = Spacing.xs
    public static let bodyPaddingBottom: CGFloat = Spacing.xxl
    public static let footerPaddingV: CGFloat = Spacing.lg
    public static let cardPadding: CGFloat = Spacing.lg + Spacing.hairline
    public static let previewBodyPadding: CGFloat = Spacing.lg + Spacing.hairline
    public static let previewHeaderPaddingH: CGFloat = Spacing.xl
    public static let previewRowPaddingH: CGFloat = Spacing.lg
    public static let previewRowPaddingV: CGFloat = Spacing.md
    public static let stepPaddingH: CGFloat = Spacing.lg
    public static let stepPaddingV: CGFloat = Spacing.md
    public static let themeCardPaddingH: CGFloat = Spacing.lg + Spacing.hairline
    public static let themeCardPaddingV: CGFloat = Spacing.md + Spacing.hairline
    public static let paletteGridGap: CGFloat = Spacing.sm
    public static let paletteItemPaddingH: CGFloat = Spacing.md + Spacing.hairline
    public static let paletteItemPaddingV: CGFloat = Spacing.sm
    public static let buttonPaddingH: CGFloat = Spacing.lg + Spacing.hairline
    public static let secondaryButtonPaddingH: CGFloat = Spacing.md + Spacing.hairline
    public static let badgeHeight: CGFloat = 20
    public static let badgePaddingH: CGFloat = Spacing.md
    public static let tagPaddingH: CGFloat = Spacing.sm
    public static let tagPaddingV: CGFloat = Spacing.hairline
    public static let stepCircleSize: CGFloat = 20
    public static let radioSize: CGFloat = 16
    public static let radioDotSize: CGFloat = 8
    public static let checkboxSize: CGFloat = 16
    public static let swatchSize: CGFloat = 14
    public static let stepperButtonWidth: CGFloat = 28
    public static let stepperFieldWidth: CGFloat = 54
    public static let stepperValueWidth: CGFloat = 22
    public static let codeLineHeight: CGFloat = 22
    /// 11pt: working StateMark orbit inside the Appearance preview badge.
    public static let workingMarkSize: CGFloat = 11
    /// 220pt: bounded height for the scrollable code sample once font size exceeds 16pt.
    public static let codeSampleMaxHeight: CGFloat = 220
    /// 260pt: bounded height for the Step 3 scrollable config.exs Twist preview card.
    public static let configPreviewMaxHeight: CGFloat = 260
    /// 28pt: monochrome icon well for official AI plugin rows.
    public static let pluginIconWellSize: CGFloat = 28
    /// 6pt: status dot diameter for CLI badges and saved API key chips.
    public static let providerDotSize: CGFloat = 6
    /// 1500ms: duration to show `Copied ✓` in `done` green after copying config.exs preview.
    public static let copiedHoldDuration: Duration = .milliseconds(1500)
    /// 2pt: keyboard focus ring stroke width on onboarding controls.
    public static let focusRingWidth: CGFloat = 2
    public static let codeGutterLineNumberWidth: CGFloat = 18
    public static let twistGutterWidth: CGFloat = 10
    public static let wordmarkSize: CGFloat = 40
    public static let greetingSize: CGFloat = Typography.Step.action.rawValue
    public static let sectionGap: CGFloat = Spacing.lg + Spacing.hairline
    public static let optionListGap: CGFloat = Spacing.md + Spacing.hairline
    public static let hintGroupGap: CGFloat = Spacing.lg + Spacing.hairline
    public static let wordmarkGap: CGFloat = Spacing.lg + Spacing.hairline
    public static let previewRowGap: CGFloat = Spacing.md
    /// Hairline, tint, and shadow opacities derived from shipping theme roles.
    public static let cardBorderOpacity: Double = 0.42
    public static let subtleBorderOpacity: Double = 0.18
    public static let rowBorderOpacity: Double = 0.14
    public static let unselectedBorderOpacity: Double = 0.36
    public static let futureBorderOpacity: Double = 0.30
    public static let selectedBorderOpacity: Double = 0.78
    public static let selectedFillOpacity: Double = 0.11
    public static let badgeFillOpacity: Double = 0.16
    public static let tagFillOpacity: Double = 0.06
    public static let errorFillOpacity: Double = 0.12
    public static let errorBorderOpacity: Double = 0.40
    public static let swatchBorderOpacity: Double = 0.40
    public static let activeLineFillOpacity: Double = 0.08
    public static let primaryShortcutOpacity: Double = 0.78
    public static let shadowRadius: CGFloat = Radius.md
    public static let shadowYOffset: CGFloat = Spacing.hairline
    public static let shadowOpacity: Double = 0.14
}
