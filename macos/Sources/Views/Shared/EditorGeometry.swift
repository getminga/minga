/// Metal-free value types that carry app-only editor and window metrics into
/// the `MingaUI` framework.
///
/// `ContentView` used to read these directly off `AppState`, `EditorNSView`,
/// `FrameState`, and `CoreTextMetalRenderer` — all of which live in the Metal
/// app target and cannot be linked into the Metal-free `MingaUI` framework
/// (which must build SwiftUI canvas previews without the Metal toolchain).
/// The app builds these plain values and injects them, so `ContentView` renders
/// in Xcode's canvas.

import MingaProtocol
import SwiftUI

/// Editor surface geometry the chrome needs to position overlays.
///
/// Most overlays carry their own BEAM anchors. The displayed caret and effective cell size come from the visible Metal presentation.
public struct EditorGeometry: Equatable, Sendable {
    /// Width of one monospaced cell in points.
    public var cellWidth: CGFloat
    /// Height of one monospaced cell in points.
    public var cellHeight: CGFloat
    /// Width of the editor NSView's bounds in points.
    public var viewportWidth: CGFloat
    /// Column at which the gutter ends and text begins (0 when no gutter).
    public var gutterCol: Int
    /// Left margin inside the gutter, in points.
    public var gutterLeftMargin: CGFloat
    /// Gap between the gutter and the text column, in points.
    public var gutterRightGap: CGFloat
    public var actMenuGridCellSize: CGSize?
    public var presentedCaret: CGRect?

    public init(
        cellWidth: CGFloat,
        cellHeight: CGFloat,
        viewportWidth: CGFloat,
        gutterCol: Int,
        gutterLeftMargin: CGFloat,
        gutterRightGap: CGFloat,
        actMenuGridCellSize: CGSize? = nil,
        presentedCaret: CGRect? = nil
    ) {
        self.cellWidth = cellWidth
        self.cellHeight = cellHeight
        self.viewportWidth = viewportWidth
        self.gutterCol = gutterCol
        self.gutterLeftMargin = gutterLeftMargin
        self.gutterRightGap = gutterRightGap
        self.actMenuGridCellSize = actMenuGridCellSize
        self.presentedCaret = presentedCaret
    }

    /// Canvas-preview geometry with plausible metrics for a Metal-free preview.
    public static let preview = EditorGeometry(
        cellWidth: 8,
        cellHeight: 16,
        viewportWidth: 900,
        gutterCol: 5,
        gutterLeftMargin: 4,
        gutterRightGap: 6
    )
}

/// Read-only native geometry projected from the accepted editor snapshot and font metrics.
/// The conversation placement and composer use the same committed row pitch.
public struct ConversationPaneGeometry: Equatable, Sendable {
    public let cellWidth: CGFloat
    public let rowPitch: CGFloat
    public let columns: UInt16
    public let rows: UInt16
    public let verticalSeparators: [Wire.VerticalSeparator]

    public init(cellWidth: CGFloat, rowPitch: CGFloat, columns: UInt16, rows: UInt16,
                verticalSeparators: [Wire.VerticalSeparator]) {
        self.cellWidth = cellWidth
        self.rowPitch = rowPitch
        self.columns = columns
        self.rows = rows
        self.verticalSeparators = verticalSeparators
    }

    /// Project a committed conversation or peek rect into native pane bounds.
    /// The split reserves a column, but Metal paints only its first device pixel.
    /// The last pane also owns the native remainder after the fitted grid.
    public func frame(
        for rect: GUICellRect, viewport: CGSize, displayScale: CGFloat
    ) -> CGRect {
        let endColumn = Int(rect.col) + Int(rect.width)
        let endRow = Int(rect.row) + Int(rect.height)
        var left = CGFloat(rect.col) * cellWidth
        if verticalSeparators.contains(where: {
            Int($0.col) + 1 == Int(rect.col) &&
            $0.startRow <= rect.row && Int($0.endRow) + 1 >= endRow
        }) {
            left -= max(0, cellWidth - 1 / displayScale)
        }
        let top = CGFloat(rect.row) * rowPitch
        let right = Int(columns) == endColumn ? viewport.width : CGFloat(endColumn) * cellWidth
        let bottom = Int(rows) == endRow ? viewport.height : CGFloat(endRow) * rowPitch
        return CGRect(
            x: left, y: top,
            width: max(0, min(right, viewport.width) - left),
            height: max(0, min(bottom, viewport.height) - top)
        )
    }

}

/// Native title-bar measurements in points, with the button frame relative to the top-left of the window.
public struct NativeTitleBarGeometry: Equatable, Sendable {
    let height: CGFloat
    let trafficLightFrame: CGRect

    public init(nativeHeight: CGFloat, trafficLightFrame: CGRect) {
        self.height = max(nativeHeight, trafficLightFrame.maxY + TitleBarMetrics.trafficLightGap)
        self.trafficLightFrame = trafficLightFrame
    }

    /// Standard macOS title-bar dimensions until the window can supply its own, or in a canvas preview.
    public static let standard = NativeTitleBarGeometry(
        nativeHeight: 32, trafficLightFrame: CGRect(x: 9, y: 9, width: 60, height: 14)
    )
}

/// Window chrome metrics the shell needs to lay out the title bar and overlays.
///
/// Inputs are `@Observable` on `AppState`, so a plain value stays fresh: the app
/// rebuilds it whenever `ContentView`'s body re-evaluates.
public struct WindowChrome: Equatable, Sendable {
    /// Whether the window is in macOS full-screen mode.
    public var isFullScreen: Bool
    let nativeTitleBar: NativeTitleBarGeometry
    /// Window title (drives `.navigationTitle`).
    public var title: String
    /// Whether the BEAM-selected background is dark (drives `.preferredColorScheme`).
    public var backgroundIsDark: Bool

    public init(
        isFullScreen: Bool,
        nativeTitleBar: NativeTitleBarGeometry = .standard,
        title: String,
        backgroundIsDark: Bool
    ) {
        self.isFullScreen = isFullScreen
        self.nativeTitleBar = nativeTitleBar
        self.title = title
        self.backgroundIsDark = backgroundIsDark
    }

    var titleBarHeight: CGFloat {
        isFullScreen ? TitleBarMetrics.fullScreenHeight : nativeTitleBar.height
    }

    var titleBarCenterY: CGFloat {
        isFullScreen ? TitleBarMetrics.fullScreenHeight / 2 : nativeTitleBar.trafficLightFrame.midY
    }

    var titleBarLeadingInset: CGFloat {
        isFullScreen
            ? TitleBarMetrics.fullScreenLeadingInset
            : nativeTitleBar.trafficLightFrame.maxX + TitleBarMetrics.trafficLightGap
    }

    /// Canvas-preview chrome: windowed and dark.
    public static let preview = WindowChrome(
        isFullScreen: false,
        title: "Minga",
        backgroundIsDark: true
    )
}
