import AppKit
import SwiftUI

enum ListDrawerFill {
    static let traceBlock = 0.6
    static let traceText = 0.85
}

enum ListDrawerMetrics {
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
