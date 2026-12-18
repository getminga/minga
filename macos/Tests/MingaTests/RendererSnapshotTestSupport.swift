import Foundation
import QuartzCore
import MingaCore
import MingaProtocol
import MingaRustCore
import MingaUI
import Testing

/// The editor snapshot a renderer test draws: `windowContents`, their gutters, indent guides and `metadata`'s editor-wide settings committed by a core in one keyframe, read back as the dispatcher reads a committed frame. A window without pane geometry gets its gutter's rectangle, or the whole frame, since the core draws only placed windows. `reusing` keeps the committed window of every window whose content is the same instance as in `previousContents`, as a frame that leaves a window alone keeps it.
@MainActor
func rendererSnapshot(
    generation: UInt32 = 1,
    frameSeq: UInt32 = 1,
    frameState: FrameState,
    themeColors: ThemeColors? = nil,
    windowContents: [UInt16: GUIWindowContent],
    windowGutters: [UInt16: Wire.WindowGutter] = [:],
    windowIndentGuides: [UInt16: IndentGuideData] = [:],
    metadata: EditorSnapshotMetadata = .empty,
    chrome: MingaChromeSnapshot? = nil,
    semantics: [GUIResidentSemanticsUpdate] = [],
    reusing prior: CommittedEditorSnapshot? = nil,
    unchangedWindowIds: Set<UInt16> = []
) -> CommittedEditorSnapshot {
    let contents = windowContents.keys.sorted().compactMap { windowId in
        windowContents[windowId].map { normalizedRendererContent($0, gutter: windowGutters[$0.windowId], frameState: frameState) }
    }
    var commands: [RenderCommand] = contents.map { .guiWindowContent(data: $0) }
    commands += semantics.map { .guiResidentSemantics(data: $0) }
    commands += windowGutters.keys.sorted().compactMap { windowGutters[$0].map { .guiGutter(data: $0) } }
    commands += windowIndentGuides.keys.sorted().compactMap { windowIndentGuides[$0].map { .guiIndentGuides(data: $0) } }
    commands += editorWideCommands(metadata, frameState: frameState)
    var body = CoreFrameHarness.bytes(commands)
    for content in contents where content.rowStoreMode == .residentWrapped && !semantics.contains(where: { $0.windowId == content.windowId }) {
        body.append(CoreWindowCheck.hydration(for: content))
    }
    let fonts = Set(contents.flatMap { $0.rows.flatMap { $0.spans.map(\.fontId) } }).subtracting([0])
    var registrations = Data()
    for font in fonts.sorted() { registrations.append(CoreFrameHarness.wire(.registerFont(id: font, family: "Menlo"))) }

    var payload = CoreFrameHarness.wire(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
    payload.append(CoreFrameHarness.theme(CoreFrameHarness.completeTheme()))
    payload.append(registrations)
    payload.append(body)
    payload.append(CoreFrameHarness.wire(.commitFrame(frameSeq: 1, seq: 0)))
    var packet = Data()
    CoreFrameHarness.appendU32(UInt32(payload.count), to: &packet)
    packet.append(payload)
    var core = MingaCoreSession()
    guard core.feedData(packet).framesCommitted == 1 else {
        let reply = core.drainOutbound().map { $0.map { String(format: "%02x", $0) }.joined() }.joined(separator: " ")
        let message = "Invalid renderer snapshot fixture: the core did not apply it; it replied \(reply)"
        Issue.record(Comment(rawValue: message))
        fatalError(message)
    }
    let changed = Set(contents.map(\.windowId)).subtracting(prior == nil ? [] : unchangedWindowIds)
    let snapshot = CommittedEditorSnapshot.make(
        generation: generation, frameSeq: frameSeq, frameState: frameState, themeColors: themeColors,
        editor: core.editorSnapshot(), reusing: prior, contentChangedWindowIds: prior == nil ? nil : changed,
        chromeChangedWindowIds: Set(contents.map(\.windowId)),
        fullRefreshWindowIds: Set(contents.filter(\.fullRefresh).map(\.windowId))
    )
    return chrome.map { snapshot.withChrome($0, review: nil) } ?? snapshot
}

/// The editor-wide commands `metadata` stands for: the cursor shape, the gutter separator (with `frameState`'s colour), the split separators, the presentation target and each window's text presentation.
private func editorWideCommands(_ metadata: EditorSnapshotMetadata, frameState: FrameState) -> [RenderCommand] {
    var commands: [RenderCommand] = [.setCursorShape(metadata.cursorShape)]
    if metadata.gutterCol > 0 || frameState.gutterSeparatorColor != 0 {
        let rgb = frameState.gutterSeparatorColor
        commands.append(.guiGutterSeparator(col: metadata.gutterCol, r: UInt8((rgb >> 16) & 0xFF), g: UInt8((rgb >> 8) & 0xFF), b: UInt8(rgb & 0xFF)))
    }
    if metadata.splitBorderColor != 0 || !metadata.verticalSeparators.isEmpty || !metadata.horizontalSeparators.isEmpty {
        commands.append(.guiSplitSeparators(borderColor: metadata.splitBorderColor, verticals: metadata.verticalSeparators, horizontals: metadata.horizontalSeparators))
    }
    if let target = metadata.presentationTarget { commands.append(.presentationTarget(target)) }
    for (windowID, presentationID) in metadata.textPresentations.sorted(by: { $0.key < $1.key }) {
        commands.append(.guiTextPresentation(windowID: windowID, presentationID: presentationID))
    }
    return commands
}

/// The surface `content` presents with `gutter`, committed by a core as `rendererSnapshot` commits it.
@MainActor
func committedSurface(
    content: GUIWindowContent, gutter: Wire.WindowGutter? = nil, indentGuides: IndentGuideData? = nil,
    semantics: GUIResidentSemanticsUpdate? = nil, frameState: FrameState = FrameState(cols: 80, rows: 24)
) -> PresentedWindowSurface {
    let snapshot = rendererSnapshot(
        frameState: frameState, windowContents: [content.windowId: content],
        windowGutters: gutter.map { [content.windowId: $0] } ?? [:],
        windowIndentGuides: indentGuides.map { [content.windowId: $0] } ?? [:],
        semantics: semantics.map { [$0] } ?? []
    )
    guard let surface = snapshot.surface(for: content.windowId) else { fatalError("the core committed no window \(content.windowId)") }
    return surface
}

/// `content` as a core commits it alone in a keyframe.
@MainActor
func committed(_ content: GUIWindowContent) throws -> CommittedWindow {
    try #require(CoreFrameHarness.committedWindow(content), "the core did not commit window \(content.windowId); it replied \(CoreWindowCheck.reply(to: content, bytes: WindowWire.content(content).bytes, theme: CoreFrameHarness.theme(CoreFrameHarness.completeTheme())))")
}

/// `gutter` as a core commits it, beside a window of its own: an empty one for a dense gutter, and for a resident gutter the resident store it follows, one row per line in its epoch.
@MainActor
func committedGutter(_ gutter: Wire.WindowGutter) throws -> CommittedGutter {
    let content: GUIWindowContent
    if let identity = gutter.entries.residentIdentity {
        let lines = Int(identity.lineCount)
        content = try GUIWindowContent(
            windowId: gutter.windowId, fullRefresh: true, contentEpoch: identity.contentEpoch,
            cursorRow: 0, cursorCol: 0, cursorShape: .block, rowStoreMode: .resident,
            rows: (0..<lines).map {
                GUIVisualRow(kind: .normal, rowId: UInt64($0 + 1), bufLine: UInt32($0), contentHash: UInt32($0 + 1), text: "", spans: [])
            },
            selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            scrollPresentation: GUIScrollPresentation(
                windowId: gutter.windowId, resetRequired: false, anchorTop: 0, anchorLeft: 0, anchorVisualRowOffset: 0,
                visibleStartLine: 0, visibleEndLine: UInt32(lines), overscanStartLine: 0, overscanEndLine: UInt32(lines),
                contentEpoch: identity.contentEpoch, layoutGeneration: 1
            )
        )
    } else {
        content = try GUIWindowContent(
            windowId: gutter.windowId, fullRefresh: true, cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rows: [], selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: []
        )
    }
    return try #require(committedSurface(content: content, gutter: gutter).gutter.gutter, "the core committed no gutter")
}

extension GUIState {
    /// The committed window the renderer draws for `windowId`.
    @MainActor
    func committedWindow(_ windowId: UInt16) -> CommittedWindow? { windowContents[windowId] as? CommittedWindow }
}

extension CommittedWindow {
    /// Every row of the window in store order, hidden rows included.
    var renderRows: [RenderRow] { (0..<rowCount).compactMap { row(at: $0).map(RenderRow.init) } }
}

/// `content` with pane geometry: its own, its gutter's rectangle, or the whole frame. A resident store's viewport counts its own lines and rows and sits at its scroll anchor, as the core requires of the pane that places it.
func normalizedRendererContent(_ content: GUIWindowContent, gutter: Wire.WindowGutter?, frameState: FrameState) -> GUIWindowContent {
    guard content.paneGeometry == nil else { return content }
    var geometry = gutter.map { rendererPaneGeometry(windowId: content.windowId, gutter: $0, frameState: frameState) }
        ?? rendererPaneGeometry(
            windowId: content.windowId,
            gutter: Wire.WindowGutter(windowId: content.windowId, contentRow: 0, contentCol: 0, contentHeight: frameState.rows, isActive: false,
                                      contentWidth: frameState.cols, cursorLine: 0, lineNumberStyle: .none, lineNumberWidth: 0, signColWidth: 0, entries: []),
            frameState: frameState
        )
    if content.rowStoreMode != .windowed {
        let viewport = geometry.viewport
        geometry = GUIPaneGeometry(
            windowId: geometry.windowId, totalRect: geometry.totalRect, contentRect: geometry.contentRect, textRect: geometry.textRect,
            gutterRect: geometry.gutterRect, clipRect: geometry.clipRect,
            viewport: GUIViewportSummary(
                top: content.scrollPresentation?.anchorTop ?? 0, left: viewport.left, rows: viewport.rows, cols: viewport.cols,
                totalLines: UInt32(content.rows.reduce(0) { $0 + $1.sourceLineCount }),
                visualRowOffset: UInt32(content.scrollPresentation?.anchorVisualRowOffset ?? 0), totalVisualRows: UInt32(content.rows.count)
            ),
            gutterMetrics: geometry.gutterMetrics, hitRegions: geometry.hitRegions
        )
    }
    return content.replacingPaneGeometry(geometry)
}

extension GUIWindowContent {
    /// This window with `geometry` as its pane geometry.
    func replacingPaneGeometry(_ geometry: GUIPaneGeometry?) -> GUIWindowContent {
        // swiftlint:disable:next force_try
        try! GUIWindowContent(
            windowId: windowId, fullRefresh: fullRefresh, contentEpoch: contentEpoch, cursorVisible: cursorVisible,
            cursorRow: cursorRow, cursorCol: cursorCol, cursorShape: cursorShape, scrollLeft: scrollLeft,
            rowStoreMode: rowStoreMode, rows: rows, selection: selection, searchMatches: searchMatches,
            diagnosticUnderlines: diagnosticUnderlines, documentHighlights: documentHighlights, lineAnnotations: lineAnnotations,
            paneGeometry: geometry, cursorline: cursorline, scrollPresentation: scrollPresentation,
            accessibilityLabel: accessibilityLabel, accessibilityGeneration: accessibilityGeneration,
            accessibilityCursor: accessibilityCursor, accessibilitySelectionRanges: accessibilitySelectionRanges,
            hiddenRows: hiddenRows, fileIdentity: fileIdentity, fileIcon: fileIcon, reviewSource: reviewSource,
            mingaCursors: mingaCursors
        )
    }
}

private func rendererPaneGeometry(windowId: UInt16, gutter: Wire.WindowGutter, frameState: FrameState) -> GUIPaneGeometry {
    let gutterWidth = min(UInt16(gutter.lineNumberWidth) + UInt16(gutter.signColWidth), gutter.contentWidth)
    let totalRect = GUICellRect(row: gutter.contentRow, col: gutter.contentCol, width: max(gutter.contentWidth, 1), height: gutter.contentHeight)
    let textRect = GUICellRect(row: gutter.contentRow, col: gutter.contentCol + gutterWidth, width: gutter.contentWidth - gutterWidth, height: gutter.contentHeight)
    let gutterRect = GUICellRect(row: gutter.contentRow, col: gutter.contentCol, width: gutterWidth, height: gutter.contentHeight)
    let viewportRows = gutter.contentHeight == 0 ? frameState.rows : gutter.contentHeight
    let totalLines = max(frameState.totalLineCount, UInt32(viewportRows))
    let hitRegions = gutterWidth == 0 ? [] : [GUIHitRegion(kind: .gutter, rect: gutterRect, windowId: windowId)]

    return GUIPaneGeometry(
        windowId: windowId,
        totalRect: totalRect,
        contentRect: totalRect,
        textRect: textRect,
        gutterRect: gutterRect,
        clipRect: totalRect,
        viewport: GUIViewportSummary(top: 0, left: 0, rows: viewportRows, cols: textRect.width, totalLines: totalLines, visualRowOffset: 0, totalVisualRows: totalLines),
        gutterMetrics: GUIGutterMetrics(lineNumberWidth: UInt16(gutter.lineNumberWidth), signColWidth: UInt16(gutter.signColWidth)),
        hitRegions: hitRegions
    )
}

/// A renderer's last test frame: the content instance of each window it drew and the snapshot it drew. It holds the contents and only a weak reference to the renderer, so neither address can be reused by another test's object while the frame is kept.
@MainActor private final class RendererTestFrame {
    weak var renderer: CoreTextMetalRenderer?
    let contents: [UInt16: GUIWindowContent]
    let snapshot: CommittedEditorSnapshot

    init(renderer: CoreTextMetalRenderer, contents: [UInt16: GUIWindowContent], snapshot: CommittedEditorSnapshot) {
        self.renderer = renderer
        self.contents = contents
        self.snapshot = snapshot
    }
}

@MainActor private var rendererTestFrames: [ObjectIdentifier: RendererTestFrame] = [:]

extension CoreTextMetalRenderer {
    @MainActor
    @discardableResult
    func render(
        frameState: FrameState,
        fontManager: FontManager,
        cursorBlinkVisible: Bool = true,
        windowContents: [UInt16: GUIWindowContent] = [:],
        windowGutters: [UInt16: Wire.WindowGutter] = [:],
        windowIndentGuides: [UInt16: IndentGuideData] = [:],
        metadata: EditorSnapshotMetadata = .empty,
        themeColors: ThemeColors? = nil,
        isMouseInGutter: Bool = false,
        gutterHoverWindowId: UInt16? = nil,
        gutterHoverRowIndex: Int? = nil,
        drawableProvider: @escaping @MainActor () -> CAMetalDrawable?,
        viewportSize: CGSize,
        contentScale: Float,
        scrollOffset: SIMD2<Float> = .zero,
        presentationWindowId: UInt16? = nil,
        foldMotion: FoldMotionFrame? = nil,
        presentationInputSeq: UInt32 = 0,
        presentationFrame: GUICommittedFrame? = nil,
        latencyRecorder: LatencyRecorder? = nil,
        connectionID: UInt64 = 0,
        isPresentationCurrent: @escaping @MainActor () -> Bool = { true },
        onPresented: @escaping @MainActor (CommittedEditorSnapshot) -> Void = { _ in }
    ) -> NativeRenderSubmissionOutcome {
        // A window whose content is the same instance as in this renderer's last test frame keeps its committed window, as a frame that leaves it alone does.
        rendererTestFrames = rendererTestFrames.filter { $0.value.renderer != nil }
        let key = ObjectIdentifier(self)
        let previous = rendererTestFrames[key].flatMap { $0.renderer === self ? $0 : nil }
        let unchanged = Set(windowContents.compactMap { windowId, content in
            previous?.contents[windowId] === content ? windowId : nil
        })
        let snapshot = rendererSnapshot(
            generation: presentationFrame?.generation ?? 1,
            frameSeq: presentationFrame?.frameSeq ?? presentationInputSeq,
            frameState: frameState,
            themeColors: themeColors,
            windowContents: windowContents,
            windowGutters: windowGutters,
            windowIndentGuides: windowIndentGuides,
            metadata: metadata,
            reusing: previous?.snapshot,
            unchangedWindowIds: unchanged
        )
        rendererTestFrames[key] = RendererTestFrame(renderer: self, contents: windowContents, snapshot: snapshot)
        return render(
            snapshot: snapshot,
            fontManager: fontManager,
            cursorBlinkVisible: cursorBlinkVisible,
            isMouseInGutter: isMouseInGutter,
            gutterHoverWindowId: gutterHoverWindowId,
            gutterHoverRowIndex: gutterHoverRowIndex,
            drawableProvider: drawableProvider,
            viewportSize: viewportSize,
            contentScale: contentScale,
            scrollOffset: scrollOffset,
            presentationWindowId: presentationWindowId,
            foldMotion: foldMotion,
            presentationInputSeq: presentationInputSeq,
            latencyRecorder: latencyRecorder,
            connectionID: connectionID,
            isPresentationCurrent: isPresentationCurrent,
            onPresented: onPresented
        )
    }

    nonisolated static func gutterChromeRects(
        frameState: FrameState,
        metadata: EditorSnapshotMetadata = .empty,
        gutters: [UInt16: Wire.WindowGutter],
        cellW: Float,
        cellH: Float,
        scale: Float,
        gutterLeftMarginPx: Float,
        gutterPaddingPx: Float,
        viewportHeight: Float
    ) -> (leftFills: [(x: Float, y: Float, width: Float, height: Float)], rightFills: [(x: Float, y: Float, width: Float, height: Float)], separators: [(x: Float, y: Float, width: Float, height: Float)]) {
        guard gutterLeftMarginPx > 0 || gutterPaddingPx > 0 || frameState.gutterSeparatorColor != 0 else { return ([], [], []) }
        var leftFills: [(x: Float, y: Float, width: Float, height: Float)] = []
        var rightFills: [(x: Float, y: Float, width: Float, height: Float)] = []
        var separators: [(x: Float, y: Float, width: Float, height: Float)] = []

        if !gutters.isEmpty {
            for gutter in gutters.values.sorted(by: { $0.windowId < $1.windowId }) {
                let gutterWidthCols = Int(gutter.lineNumberWidth) + Int(gutter.signColWidth)
                guard gutterWidthCols > 0 else { continue }
                let top = Float(gutter.contentRow) * cellH * scale
                let height = Float(gutter.contentHeight) * cellH * scale
                guard let vertical = clipVerticalQuad(y: top, height: height, top: 0, bottom: viewportHeight) else { continue }
                let gutterLeftX = Float(gutter.contentCol) * cellW * scale
                if gutterLeftMarginPx > 0 {
                    leftFills.append((x: gutterLeftX, y: vertical.y, width: gutterLeftMarginPx, height: vertical.height))
                }
                let gutterRightX = Float(Int(gutter.contentCol) + gutterWidthCols) * cellW * scale + gutterLeftMarginPx
                if gutterPaddingPx > 0 {
                    rightFills.append((x: gutterRightX, y: vertical.y, width: gutterPaddingPx, height: vertical.height))
                }
                if frameState.gutterSeparatorColor != 0 {
                    separators.append((x: gutterRightX + gutterPaddingPx * 0.5, y: vertical.y, width: 1.0, height: vertical.height))
                }
            }
            return (leftFills, rightFills, separators)
        }

        guard metadata.gutterCol > 0 else { return ([], [], []) }
        if gutterLeftMarginPx > 0 {
            leftFills.append((x: 0, y: 0, width: gutterLeftMarginPx, height: viewportHeight))
        }
        if gutterPaddingPx > 0 {
            rightFills.append((x: Float(metadata.gutterCol) * cellW * scale + gutterLeftMarginPx, y: 0, width: gutterPaddingPx, height: viewportHeight))
        }
        if frameState.gutterSeparatorColor != 0 {
            let gutterRightX = Float(metadata.gutterCol) * cellW * scale + gutterLeftMarginPx
            separators.append((x: gutterRightX + gutterPaddingPx * 0.5, y: 0, width: 1.0, height: viewportHeight))
        }
        return (leftFills, rightFills, separators)
    }

    nonisolated static func paneVerticalBounds(
        for windowId: UInt16?,
        windowContents: [UInt16: GUIWindowContent],
        gutters: [UInt16: Wire.WindowGutter],
        displayCellH: Float,
        scale: Float,
        viewportHeight: Float
    ) -> (top: Float, bottom: Float)? {
        guard let windowId else { return nil }
        if let geometry = windowContents[windowId]?.paneGeometry {
            return paneVerticalBounds(
                geometry: geometry,
                displayCellH: displayCellH,
                scale: scale,
                viewportHeight: viewportHeight
            )
        }
        if let gutter = gutters[windowId] {
            let top = Float(gutter.contentRow) * displayCellH * scale
            let rows = max(Int(gutter.contentHeight), 0)
            let bottom = min(top + Float(rows) * displayCellH * scale, viewportHeight)
            return bottom > top ? (top, bottom) : nil
        }
        return nil
    }

    /// The cursor the renderer draws for `windowContents` and their gutters, committed by a core as `rendererSnapshot` commits them.
    @MainActor
    static func resolveCursor(
        windowContents: [UInt16: GUIWindowContent],
        gutters: [UInt16: Wire.WindowGutter],
        activeWindowId: UInt16? = nil,
        cellW: Float,
        displayCellH: Float,
        scale: Float,
        gutterLeftMarginPx: Float,
        gutterPaddingPx: Float
    ) -> RenderCursor? {
        let snapshot = rendererSnapshot(frameState: FrameState(cols: 200, rows: 100), windowContents: windowContents, windowGutters: gutters)
        return resolveCursor(
            surfaces: snapshot.surfaces, activeWindowId: activeWindowId, cellW: cellW, displayCellH: displayCellH,
            scale: scale, gutterLeftMarginPx: gutterLeftMarginPx, gutterPaddingPx: gutterPaddingPx
        )
    }

    /// Returns active semantic cursor owners in deterministic priority order. The agent prompt uses a reserved window id and must win over the retained chat content when both are active during focus transitions.
    nonisolated static func semanticCursorWindowIds(
        _ gutters: [UInt16: Wire.WindowGutter],
        windowContents: [UInt16: GUIWindowContent] = [:],
        activeWindowId: UInt16? = nil
    ) -> [UInt16] {
        if let activeWindowId, windowContents[activeWindowId] != nil {
            return [activeWindowId]
        }

        let activeGutterWindowIds = gutters.values
            .filter(\.isActive)
            .map(\.windowId)
            .sorted { lhs, rhs in
                let leftPriority = semanticCursorPriority(windowId: lhs)
                let rightPriority = semanticCursorPriority(windowId: rhs)
                if leftPriority == rightPriority { return lhs < rhs }
                return leftPriority < rightPriority
            }

        if !activeGutterWindowIds.isEmpty { return activeGutterWindowIds }

        return windowContents.keys.sorted()
    }
}
