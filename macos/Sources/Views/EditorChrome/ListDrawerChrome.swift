import AppKit
import SwiftUI

/// The opacities of a bottom list drawer's fills over its surface background, from faintest to strongest.
enum ListDrawerFill {
    static let row = 0.035
    static let header = 0.045
    static let chip = 0.08
    static let tint = 0.12
    static let selected = 0.45
    static let traceBlock = 0.6
    static let traceText = 0.85
}

/// Shared measurements for bottom list drawers (docs/design/anatomy.md, "Drawer" and "List row").
/// Heights are frame metrics with no token; insets and gaps between two Spacing steps are built from tokens.
enum ListDrawerMetrics {
    /// 42pt: the header band, room for a 24pt pill with 9pt above and below.
    static let headerHeight: CGFloat = 42
    /// 10pt between header items, between the `md` and `lg` steps.
    static let headerGap = Spacing.md + Spacing.hairline
    /// 16pt: shared horizontal rail for drawer headers and rows.
    static let sideInset = Spacing.xl
    /// 24pt: every header button, wide or compact, using `Radius.md` (6pt) corners.
    static let pillHeight: CGFloat = 24
    /// 10pt each side of a header button's contents (`md` + `hairline`).
    static let pillSide = Spacing.md + Spacing.hairline
    /// 32pt: the shortest row; wrapped or expanded content grows it.
    static let rowHeight: CGFloat = 32
    /// 2pt: hairline gap between adjacent rows so each row's fill stays separate.
    static let rowGap = Spacing.hairline
    /// 3pt: leading edge stripe on selected, active, or attention rows.
    static let selectionEdgeWidth: CGFloat = 3
    /// 14pt: leading icon column width, matching the `title` step.
    static let iconWidth = Typography.Step.title.rawValue
    /// 7pt each side of a metadata chip's word.
    static let chipSide = Spacing.md - Spacing.pixel
    /// 18pt from one 12pt monospaced line to the next.
    static let monoLineHeight: CGFloat = 18
    /// Extra space SwiftUI adds between 12pt monospaced lines to reach `monoLineHeight` inside one `Text`.
    static let monoLineSpacing: CGFloat = {
        let font = NSFont.monospacedSystemFont(ofSize: Typography.Step.body.rawValue, weight: .regular)
        return max(0, monoLineHeight - (font.ascender - font.descender + font.leading))
    }()
    /// Inter-row spacing in a stack of single-line 12pt monospaced `Text` views (whose height rounds up to whole points).
    static let monoRowSpacing: CGFloat = {
        let font = NSFont.monospacedSystemFont(ofSize: Typography.Step.body.rawValue, weight: .regular)
        return max(0, monoLineHeight - ceil(font.ascender - font.descender + font.leading))
    }()
    /// 5pt: resize hit target height over the 1pt top divider.
    static let dividerHitHeight: CGFloat = 5
    /// 96pt: minimum height of a bottom list drawer.
    static let minimumHeight: CGFloat = 96
    /// 40%: default height share of the editor column.
    static let defaultShare: CGFloat = 0.4
    /// 15%: minimum resize share.
    static let minimumShare: CGFloat = 0.15
    /// 70%: maximum resize share.
    static let maximumShare: CGFloat = 0.7
}

/// Applies the shared 42pt tinted header band geometry and anatomy part to a drawer header.
struct ListDrawerHeaderStyle: ViewModifier {
    let surfaceFg: Color
    let fixedHeight: Bool

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, ListDrawerMetrics.sideInset)
            .frame(
                maxWidth: .infinity,
                minHeight: ListDrawerMetrics.headerHeight,
                maxHeight: fixedHeight ? ListDrawerMetrics.headerHeight : nil,
                alignment: .leading
            )
            .background(surfaceFg.opacity(ListDrawerFill.header))
            .anatomyPart("drawer.header")
    }
}

extension View {
    /// Styles a drawer header with the shared 42pt tinted band, 16pt horizontal inset, and `drawer.header` tag.
    func listDrawerHeader(surfaceFg: Color, fixedHeight: Bool = true) -> some View {
        modifier(ListDrawerHeaderStyle(surfaceFg: surfaceFg, fixedHeight: fixedHeight))
    }
}

/// One 24pt rounded key-hint button in a drawer header (optional label followed by a plain monospaced accent key).
struct ListDrawerHintPill: View {
    let key: String
    let label: String
    var showLabel = true
    var surfaceFg: Color?

    @Environment(\.themeColors) private var theme

    var body: some View {
        let fg = surfaceFg ?? theme.editorFg
        HStack(spacing: Spacing.md) {
            if showLabel {
                Text(label)
                    .font(Typography.font(.body))
                    .foregroundStyle(fg)
                    .lineLimit(1)
            }
            Text(key)
                .font(Typography.font(.small, weight: .semibold, design: .monospaced))
                .foregroundStyle(theme.accent)
        }
        .padding(.horizontal, ListDrawerMetrics.pillSide)
        .frame(height: ListDrawerMetrics.pillHeight)
        .background(fg.opacity(ListDrawerFill.chip), in: RoundedRectangle(cornerRadius: Radius.md))
        .contentShape(RoundedRectangle(cornerRadius: Radius.md))
    }
}

/// Conditionally tags an anatomy part when the row or element is active.
struct OptionalAnatomyPart: ViewModifier {
    let active: Bool
    let name: String
    let text: String

    func body(content: Content) -> some View {
        if active {
            content.anatomyPart(name, text: text)
        } else {
            content
        }
    }
}
