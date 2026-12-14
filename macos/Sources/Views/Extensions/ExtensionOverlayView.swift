import AppKit
import SwiftUI

/// Renders extension overlays as positioned SwiftUI content on the editor surface.
///
/// Each overlay entry specifies a cell position (row, col), color, opacity,
/// shape, and optional content text. The view positions overlay elements
/// using the cell dimensions from the editor's font metrics.
public struct ExtensionOverlayView: View {
    public init(overlayState: ExtensionOverlayState, windowID: UInt16, cellWidth: CGFloat, cellHeight: CGFloat, contentOrigin: CGPoint, firstColumn: UInt16 = 0, columnCount: UInt16 = 0, rowCount: UInt16 = 0) {
        self.overlayState = overlayState
        self.windowID = windowID
        self.cellWidth = cellWidth
        self.cellHeight = cellHeight
        self.contentOrigin = contentOrigin
        self.firstColumn = firstColumn
        self.columnCount = columnCount
        self.rowCount = rowCount
    }
    public let overlayState: ExtensionOverlayState
    public let windowID: UInt16
    public let cellWidth: CGFloat
    public let cellHeight: CGFloat
    public let contentOrigin: CGPoint
    /// Visible text viewport for the window, in cells. Entries outside it are suppressed so
    /// scrolled-out overlays do not draw over the gutter or an adjacent pane. Defaults
    /// (0) mean "viewport unknown, do not suppress".
    public var firstColumn: UInt16 = 0
    public var columnCount: UInt16 = 0
    public var rowCount: UInt16 = 0
    @Environment(\.themeColors) private var theme

    public var body: some View {
        let entries = overlayState.entries(forWindow: windowID).filter {
            ExtensionOverlayState.isVisible(
                $0,
                firstColumn: firstColumn,
                columnCount: columnCount,
                rowCount: rowCount
            )
        }

        ZStack(alignment: .topLeading) {
            ForEach(entries) { entry in
                overlayContent(for: entry)
                    .position(
                        x: contentOrigin.x + CGFloat(entry.col) * cellWidth + cellWidth / 2,
                        y: contentOrigin.y + CGFloat(entry.row) * cellHeight + cellHeight / 2
                    )
            }
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func overlayContent(for entry: ExtensionOverlayState.OverlayEntry) -> some View {
        let (r, g, b) = entry.color
        let color = Color(red: r, green: g, blue: b)

        switch entry.shape {
        case 0: // cursor
            Rectangle()
                .fill(color.opacity(entry.opacityValue))
                .frame(width: cellWidth, height: cellHeight)

        case 1: // cursor_with_label
            VStack(spacing: 0) {
                Text(entry.content)
                    .font(Typography.font(.body, weight: .medium))
                    .foregroundStyle(badgeForeground(red: r, green: g, blue: b))
                    .padding(.horizontal, Spacing.xs)
                    .padding(.vertical, Spacing.pixel)
                    .background(color.opacity(0.85))
                    .clipShape(RoundedRectangle(cornerRadius: Radius.sm))
                    .offset(y: -Spacing.hairline)

                Rectangle()
                    .fill(color.opacity(entry.opacityValue))
                    .frame(width: cellWidth, height: cellHeight)
            }

        case 2: // label
            Text(entry.content)
                .font(Typography.font(.body, weight: .medium))
                .foregroundStyle(color)
                .padding(.horizontal, Spacing.xs)
                .padding(.vertical, Spacing.hairline)
                .background(
                    RoundedRectangle(cornerRadius: Radius.sm)
                        .fill(theme.popupBg.opacity(0.85))
                        .overlay(
                            RoundedRectangle(cornerRadius: Radius.sm)
                                .fill(color.opacity(0.15))
                        )
                )

        default: // indicator
            Circle()
                .fill(color.opacity(entry.opacityValue))
                .frame(width: Spacing.sm, height: Spacing.sm)
        }
    }

    private func badgeForeground(red: Double, green: Double, blue: Double) -> Color {
        let bgLuminance = 0.299 * red + 0.587 * green + 0.114 * blue
        let editorBgIsDark = luminance(of: theme.editorBg) < luminance(of: theme.editorFg)
        let darkInk = editorBgIsDark ? theme.editorBg : theme.editorFg
        let lightInk = editorBgIsDark ? theme.editorFg : theme.editorBg
        return bgLuminance > 0.55 ? darkInk : lightInk
    }

    private func luminance(of color: Color) -> Double {
        guard let srgb = NSColor(color).usingColorSpace(.sRGB) else { return 0 }
        return 0.299 * Double(srgb.redComponent) + 0.587 * Double(srgb.greenComponent) + 0.114 * Double(srgb.blueComponent)
    }
}
