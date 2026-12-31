import MingaCore
import AppKit
import CoreText
import Metal
import MingaProtocol
@testable import MingaUI
import SwiftUI
import Testing

private final class PromptWheelEvent: NSEvent {
    let point: CGPoint
    let delta: CGFloat
    let precise: Bool
    let eventWindowNumber: Int

    init(point: CGPoint, delta: CGFloat, precise: Bool, windowNumber: Int) {
        self.point = point
        self.delta = delta
        self.precise = precise
        self.eventWindowNumber = windowNumber
        super.init()
    }

    required init?(coder: NSCoder) { nil }
    override var type: NSEvent.EventType { .scrollWheel }
    override var locationInWindow: NSPoint { point }
    override var windowNumber: Int { eventWindowNumber }
    override var modifierFlags: NSEvent.ModifierFlags { [] }
    override var scrollingDeltaY: CGFloat { delta }
    override var scrollingDeltaX: CGFloat { 0 }
    override var hasPreciseScrollingDeltas: Bool { precise }
    override var phase: NSEvent.Phase { .began }
    override var momentumPhase: NSEvent.Phase { [] }
}

/// Observes removal of the actual aperture, not a SwiftUI onDisappear surrogate.
@MainActor
private final class PromptApertureRemovalProbeNSView: NSView {
    private let removed: AsyncStream<Void>.Continuation
    private var hasEnteredWindow = false

    init(removed: AsyncStream<Void>.Continuation) {
        self.removed = removed
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            hasEnteredWindow = true
        } else if hasEnteredWindow {
            removed.yield(())
        }
    }
}

@MainActor
private struct PromptModeObservationProbe: View {
    let state: AgentChatState
    let changed: AsyncStream<EditorMode>.Continuation

    var body: some View {
        Color.clear.onChange(of: state.promptMode) { _, mode in
            changed.yield(mode)
        }
    }
}

@MainActor
private struct HelpVisibilityObservationProbe: View {
    let state: AgentHelpState
    let changed: AsyncStream<Bool>.Continuation

    var body: some View {
        Color.clear.onChange(of: state.visible) { _, visible in
            changed.yield(visible)
        }
    }
}

@Suite("Canonical multiline agent prompt", .serialized)
@MainActor
struct AgentPromptPresentationTests {
    private let generation: UInt64 = 0x0102030405060708

    /// These are already composed BEAM visual rows, not strings for the frontend to wrap.
    private func content(_ texts: [String], selection: Bool = false, cursorRow: UInt16 = 0, viewportTop: UInt32 = 0, visualRowOffset: UInt32 = 0, bufferLines: [UInt32]? = nil, sourceRow: UInt16 = 2, windowID: UInt16 = 65534) throws -> GUIWindowContent {
        let sourceCol: UInt16 = windowID == 65534 ? 3 : 0
        let rect = GUICellRect(row: sourceRow, col: sourceCol, width: 24, height: UInt16(texts.count))
        let geometry = GUIPaneGeometry(
            windowId: windowID, totalRect: rect, contentRect: rect, textRect: rect,
            gutterRect: GUICellRect(row: sourceRow, col: sourceCol, width: 0, height: UInt16(texts.count)), clipRect: rect,
            viewport: GUIViewportSummary(top: viewportTop, left: 0, rows: UInt16(texts.count), cols: 24, totalLines: bufferLines.map { ($0.max() ?? viewportTop) + 1 } ?? (viewportTop + 1), visualRowOffset: visualRowOffset, totalVisualRows: 19),
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: 0, signColWidth: 0), hitRegions: []
        )
        return GUIWindowContent(
            windowId: windowID, fullRefresh: true, contentEpoch: 7, cursorVisible: windowID == 65534,
            cursorRow: cursorRow, cursorCol: 0, cursorShape: .beam,
            rows: texts.enumerated().map { index, text in
                GUIVisualRow(kind: .normal, rowId: UInt64(index + 1), bufLine: bufferLines?[index] ?? viewportTop, contentHash: UInt32(index + 1), text: text,
                    spans: [GUIHighlightSpan(startCol: 0, endCol: 24, fg: 0xFFFFFF, bg: 0, attrs: 0, fontWeight: 0, fontId: 0)])
            },
            selection: selection ? GUISelectionOverlay(type: .char, startRow: 0, startCol: 0, endRow: UInt16(texts.count - 1), endCol: 1) : nil,
            searchMatches: [], diagnosticUnderlines: [], documentHighlights: [], paneGeometry: geometry,
            accessibilityLabel: windowID == 65534 ? "Agent prompt" : "Source", accessibilityGeneration: 9,
            accessibilityCursor: GUIAccessibilityCursor(row: cursorRow, utf16: 0),
            accessibilitySelectionRanges: selection ? texts.enumerated().map { index, text in
                GUIAccessibilityRange(row: UInt16(index), startUTF16: 0, endUTF16: UInt32(text.utf16.count))
            } : []
        )
    }

    /// Commits the prompt window through the shared Rust core, which owns the agent chat and the surface layout: the chat with its read-only prompt and as many visible rows as the window has, and the conversation's placement when `conversationRect` names one.
    private func commit(_ content: GUIWindowContent, dispatcher: CommandDispatcher, frame: UInt32 = 1, alongside source: GUIWindowContent? = nil, gutter: Wire.WindowGutter? = nil, conversationRect: GUICellRect? = nil, through harness: CoreFrameHarness) throws -> CommittedEditorSnapshot {
        var commands: [FrameCommand] = [.beginFrame(frameSeq: frame, baseFrameSeq: frame - 1, generation: 1)]
        // The first frame carries the preview theme as bytes the core commits.
        let theme = frame == 1 ? CoreFrameHarness.theme(PreviewFixtures.themeSlots) : nil
        commands.append(.guiLineSpacing(spacing: 1.25))
        if let source {
            commands.append(.guiWindowContent(data: source))
            commands.append(.guiTextPresentation(windowID: source.windowId, presentationID: 39))
        }
        if let gutter { commands.append(.guiGutter(data: gutter)) }
        commands.append(.guiWindowContent(data: content))
        commands.append(.guiTextPresentation(windowID: 65534, presentationID: generation + UInt64(frame - 1)))
        commands.append(.commitFrame(frameSeq: frame, seq: 0))
        let chat = CoreFrameHarness.agentChat(
            model: "test", thinkingLevel: "medium", prompt: "read-only metadata", promptMode: .insert,
            promptVisibleRows: UInt8(content.paneGeometry?.viewport.rows ?? 1)
        )
        harness.send(commands, to: dispatcher, coreOnly: chat + (conversationRect.map { CoreFrameHarness.surfaceLayout(conversation: $0) } ?? Data()), theme: theme)
        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        try #require(snapshot.frameSeq == frame, "The fixture must publish the requested frame, not retain an older accepted snapshot")
        return snapshot
    }

    @Test("aperture preference callbacks keep defaults neutral and replace valid resized rectangles")
    func aperturePreferenceReduction() {
        let initial = CGRect(x: 20, y: 200, width: 240, height: 40)
        let resized = CGRect(x: 30, y: 100, width: 180, height: 80)
        let cases: [([CGRect], CGRect)] = [
            ([.zero, initial], initial),
            ([initial, .zero], initial),
            ([initial, resized], resized),
            ([.zero, .zero], .zero),
        ]
        for (inputs, expected) in cases {
            var reduced = AgentPromptApertureKey.defaultValue
            for input in inputs {
                AgentPromptApertureKey.reduce(value: &reduced, nextValue: { input })
            }
            #expect(reduced == expected)
        }
    }

    @Test("capacity uses maximum allocation, never the collapsed aperture height")
    func physicalFit() throws {
        let collapsed = AgentPromptPlacement(rect: CGRect(x: 20, y: 200, width: 243, height: 25), maximumHeight: 225)
        let grown = AgentPromptPlacement(rect: CGRect(x: 20, y: 25, width: 243, height: 200), maximumHeight: 225)
        let expected = OutboundAction.agentPromptFit(windowID: 65534, generation: generation, columns: 24, maxRows: 9)
        #expect(collapsed.fit(cellWidth: 10, rowPitch: 25, generation: generation) == expected)
        #expect(grown.fit(cellWidth: 10, rowPitch: 25, generation: generation) == expected)
        #expect(AgentPromptPlacement(rect: collapsed.rect, maximumHeight: 24).fit(cellWidth: 10, rowPitch: 25, generation: generation) == nil)
        let resized = AgentPromptPlacement(rect: CGRect(x: 0, y: 0, width: 149, height: 25), maximumHeight: 75)
        #expect(resized.fit(cellWidth: 10, rowPitch: 25, generation: generation) == .agentPromptFit(windowID: 65534, generation: generation, columns: 14, maxRows: 3))
    }

    @Test("one through eight committed visual rows retain Unicode, empty rows, and source identity", arguments: 1...8)
    func committedRows(count: Int) throws {
        let texts = Array(["ordinary soft wrap", "verylongwordcontinuation", "é界👩‍💻é", "", "explicit newline", "[paste 2 lines]", "expanded paste", ""].prefix(count))
        let bufferLines: [UInt32] = Array([0, 0, 0, 1, 2, 2, 3, 4].prefix(count))
        let gui = GUIState()
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(cols: 60, rows: 30, guiState: gui)
        let font = FontManager(name: "Menlo", size: 13, scale: 1)
        dispatcher.fontManager = font
        let snapshot = try commit(content(texts, cursorRow: UInt16(count - 1), bufferLines: bufferLines), dispatcher: dispatcher, through: harness)
        let surface = try #require(snapshot.surface(for: 65534))
        #expect(surface.content.renderRows.map(\.text) == texts)
        #expect(surface.content.rowStoreMode == .windowed)
        #expect(surface.content.scrollLeft == 0)
        #expect(snapshot.metadata.textPresentations[65534] == generation)
        #expect(gui.agentChatState.promptVisibleRows == UInt8(count))
        #expect(gui.agentChatState.promptRowPitch == CGFloat(font.cellHeight) * 1.25)
        let placement = AgentPromptPlacement(rect: CGRect(x: 40, y: 220, width: 240, height: CGFloat(count) * 25), maximumHeight: 200)
        let transform = AgentPromptPresentationTransform(placement: placement, surface: surface, cellWidth: 10, rowPitch: 25)
        let projection = EditorAccessibilityProjection.build(surface: surface, connectionID: 1, isActivePane: true, localTransform: nil, cellWidth: 10, cellHeight: 25, promptTransform: transform)
        #expect(projection.frameInView == placement.rect)
        #expect(projection.rows.count == count)
        #expect(projection.rows.last?.localOrigin.y == placement.rect.minY + CGFloat(count - 1) * 25)
        #expect(projection.insertionPointLineNumber == Int(bufferLines[count - 1]))
    }
    @Test("windowed continuation anchors and reverse caret motion retain the committed row origin")
    func windowedOverflowAndReverseMotion() throws {
        let gui = GUIState()
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(cols: 60, rows: 30, guiState: gui)
        let scrolled = try commit(content(["continued", "tail"], selection: true, cursorRow: 1, viewportTop: 7, visualRowOffset: 4), dispatcher: dispatcher, through: harness)
        let surface = try #require(scrolled.surface(for: 65534))
        #expect(surface.visibleRanks == 0..<2)
        #expect(surface.paneGeometry.viewport.top == 7)
        #expect(surface.paneGeometry.viewport.visualRowOffset == 4)
        let projection = EditorAccessibilityProjection.build(surface: surface, connectionID: 1, isActivePane: true, localTransform: nil, cellWidth: 10, cellHeight: 25)
        #expect(projection.selectedText == "continuedtail")
        let reversed = try commit(content(["previous", "continued"], cursorRow: 0, viewportTop: 7, visualRowOffset: 3), dispatcher: dispatcher, frame: 2, through: harness)
        let reversedSurface = try #require(reversed.surface(for: 65534))
        #expect(reversedSurface.visibleRanks == 0..<2)
        #expect(reversed.metadata.textPresentations[65534] == generation + 1)
        #expect(reversedSurface.content.scrollLeft == 0)
        let reversedProjection = EditorAccessibilityProjection.build(surface: reversedSurface, connectionID: 1, isActivePane: true, localTransform: nil, cellWidth: 10, cellHeight: 25)
        #expect(reversedProjection.insertionPointLineNumber == 0)
        #expect(reversedProjection.value == "previouscontinued")
    }

    @Test("resize clips presented rows and captured drags, without wrapping or moving their caret")
    func resizeAndExactWidthCaret() throws {
        let gui = GUIState()
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(cols: 60, rows: 30, guiState: gui)
        let snapshot = try commit(content([String(repeating: "x", count: 24), ""], cursorRow: 1), dispatcher: dispatcher, through: harness)
        let surface = try #require(snapshot.surface(for: 65534))
        let sourceRows = surface.content.renderRows.enumerated().map { index, row in
            PresentedTextLayout.Row(
                rowIndex: UInt32(index), rowID: row.rowId, presentationRow: index,
                composedUTF16Start: 0, composedUTF16End: row.text.utf16.count,
                line: CTLineCreateWithAttributedString(NSAttributedString(string: row.text, attributes: [.font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)])),
                origin: CGPoint(x: 30, y: 50 + CGFloat(index) * 25),
                rect: CGRect(x: 30, y: 50 + CGFloat(index) * 25, width: 240, height: 25)
            )
        }
        let pane = PresentedTextLayout.Pane(windowID: 65534, presentationID: generation, rect: CGRect(x: 30, y: 50, width: 240, height: 50), scrollOffset: .zero, rows: sourceRows)
        let source = PresentedTextLayout.Pane(windowID: 2, presentationID: 456, rect: pane.rect, scrollOffset: .zero, rows: sourceRows)
        let fullPlacement = AgentPromptPlacement(rect: CGRect(x: 50, y: 200, width: 240, height: 50), maximumHeight: 200)
        let full = PresentedTextLayout(panes: [source, pane], promptTransform: AgentPromptPresentationTransform(placement: fullPlacement, surface: surface, cellWidth: 10, rowPitch: 25))
        let sourcePoint = CGPoint(x: 36, y: 54)
        #expect(full.hit(at: sourcePoint)?.target.windowID == 2)
        #expect(full.cursor(windowID: 2, row: 1, utf16: 0) == CGPoint(x: 30, y: 75))
        #expect(full.hit(at: CGPoint(x: 52, y: 203))?.target.windowID == 65534)
        #expect(full.cursor(windowID: 65534, row: 1, utf16: 0) == CGPoint(x: 50, y: 225))
        let narrowPlacement = AgentPromptPlacement(rect: CGRect(x: 80, y: 230, width: 120, height: 25), maximumHeight: 25)
        let narrow = PresentedTextLayout(panes: [source, pane], promptTransform: AgentPromptPresentationTransform(placement: narrowPlacement, surface: surface, cellWidth: 10, rowPitch: 25))
        #expect(narrow.hit(at: sourcePoint)?.target.windowID == 2)
        #expect(narrow.panes.last?.rows.count == 1)
        #expect(narrow.cursor(windowID: 65534, row: 1, utf16: 0) == nil)
        let edge = try #require(narrow.hit(at: CGPoint(x: 600, y: 400), capturedWindowID: 65534))
        #expect(edge.target.rowID == 1 && edge.scrollY == 1)
        #expect(surface.content.renderRows[0].text.count == 24)
        #expect(surface.content.renderRows[1].text.isEmpty)
    }

    @Test("rejected prompt geometry cannot publish new composer height")
    func rejectedFrameRetainsChrome() throws {
        let gui = GUIState()
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(cols: 60, rows: 30, guiState: gui)
        let font = FontManager(name: "Menlo", size: 13, scale: 1)
        dispatcher.fontManager = font
        _ = try commit(content(["first", "second"]), dispatcher: dispatcher, through: harness)
        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1, [
            .guiLineSpacing(spacing: 2.5),
            .guiGutter(data: Wire.WindowGutter(
                windowId: 42, contentRow: 0, contentCol: 0, contentHeight: 8, isActive: false,
                contentWidth: 24, cursorLine: 0, lineNumberStyle: .absolute, lineNumberWidth: 0, signColWidth: 0, entries: []
            )),
        ]), to: dispatcher, coreOnly: CoreFrameHarness.agentChat(
            model: "test", thinkingLevel: "medium", prompt: "rejected metadata", promptMode: .insert, promptVisibleRows: 8
        ))
        #expect(dispatcher.committedEditorSnapshot?.frameSeq == 1)
        #expect(gui.agentChatState.promptVisibleRows == 2)
        #expect(gui.agentChatState.prompt == "read-only metadata")
        #expect(gui.agentChatState.promptRowPitch == CGFloat(font.cellHeight) * 1.25)
    }


    @Test("composer caret stays visible at column zero beside a pane with line numbers")
    func caretVisibleBesideGutteredPane() async throws {
        _ = NSApplication.shared
        let font = FontManager(name: "Menlo", size: 13, scale: 1)
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(cols: 60, rows: 30, guiState: GUIState())
        let source = try content(["source"], sourceRow: 0, windowID: 2)
        let gutterEntries: [Wire.GutterEntry] = [Wire.GutterEntry(bufLine: 0, displayType: .normal, signType: .none)]
        let gutter = Wire.WindowGutter(
            windowId: 2, contentRow: 0, contentCol: 0, contentHeight: 1, isActive: false,
            contentWidth: 24, cursorLine: 0, lineNumberStyle: .absolute, lineNumberWidth: 0, signColWidth: 0,
            // One entry is enough for the editor to add gutter spacing, and the widths still match the fixture pane.
            entries: gutterEntries
        )
        let snapshot: CommittedEditorSnapshot = try commit(content([""]), dispatcher: dispatcher, alongside: source, gutter: gutter, through: harness)
        let waiter = PresentationWaiter()
        var factories: NativeRenderFactories = offscreenNativeTestFactories()
        factories.reportFailure = { waiter.fail($0) }
        let renderer = try #require(makeOffscreenRenderer(factories: factories, fontManager: font))
        let device = try #require(MTLCreateSystemDefaultDevice())
        let queue = try #require(device.makeCommandQueue())
        let pitch: CGFloat = CGFloat(font.cellHeight) * 1.25
        let placement = AgentPromptPlacement(rect: CGRect(x: 50, y: 250, width: font.cellWidth * 24, height: pitch), maximumHeight: pitch * 8)

        var images: [ReadbackImage] = []
        let blinkStates: [Bool] = [true, false]
        for blinkVisible in blinkStates {
            let texture = try #require(OffscreenReadback.makeDrawableTexture(device: device, width: 640, height: 480))
            let drawable = ReadbackDrawable(texture: texture, drawableID: images.count + 1)
            let outcome = await waiter.awaitOutcome {
                renderer.render(snapshot: snapshot, fontManager: font, cursorBlinkVisible: blinkVisible,
                    drawableProvider: { drawable }, viewportSize: CGSize(width: 640, height: 480), contentScale: 1,
                    promptPlacement: placement,
                    onInteractionPresented: { snapshot, _, _ in waiter.succeed(snapshot) })
            }
            guard case .presented = outcome else {
                Issue.record("Composer frame did not reach the Metal surface: \(outcome)")
                return
            }
            images.append(try #require(await OffscreenReadback.read(texture: texture, queue: queue)))
        }

        var caretPixels = 0
        for y in 250..<Int(placement.rect.maxY) {
            for x in 50..<54 {
                let shown = images[0].pixel(x: x, y: y)
                let hidden = images[1].pixel(x: x, y: y)
                if abs(shown.r - hidden.r) + abs(shown.g - hidden.g) + abs(shown.b - hidden.b) > 0.1 { caretPixels += 1 }
            }
        }
        #expect(caretPixels > 0, "The caret at column zero must be drawn inside the composer aperture")
    }

    @Test("production Metal draws retained source panes through the aperture after a drawable shrink", arguments: [UInt16(2), UInt16(26)])
    func productionPlacementAndInput(sourceRow: UInt16) async throws {
        _ = NSApplication.shared
        let font = FontManager(name: "Menlo", size: 13, scale: 1)
        let gui = GUIState()
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(cols: 60, rows: 30, guiState: gui)
        let source = try content(["preserved source text"], sourceRow: 0, windowID: 2)
        let snapshot = try commit(content(["é界👩‍💻", "continuation", ""], selection: true, cursorRow: 2, sourceRow: sourceRow), dispatcher: dispatcher, alongside: source, through: harness)
        let waiter = PresentationWaiter()
        var factories = offscreenNativeTestFactories()
        factories.reportFailure = { waiter.fail($0) }
        let renderer = try #require(makeOffscreenRenderer(factories: factories, fontManager: font))
        let spy = SpyEncoder()
        let editor = EditorNSView(encoder: spy, dispatcher: dispatcher, coreTextRenderer: renderer, fontManager: font)
        let container = NSView(frame: CGRect(x: 0, y: 0, width: 740, height: 620))
        let window = NSWindow(contentRect: container.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = container
        container.addSubview(editor)
        // Attachment restores saved window configuration, so establish dimensions afterwards.
        window.setContentSize(CGSize(width: 740, height: 620))
        container.frame = CGRect(x: 0, y: 0, width: 740, height: 620)
        editor.frame = CGRect(x: 37, y: 53, width: 640, height: 480)
        editor.autoResizeDrawable = false
        editor.drawableSize = CGSize(width: 640, height: 480)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        try #require(editor.window === window)
        try #require(editor.bounds.size == CGSize(width: 640, height: 480))
        let device = try #require(MTLCreateSystemDefaultDevice())
        let queue = try #require(device.makeCommandQueue())
        let texture = try #require(OffscreenReadback.makeDrawableTexture(device: device, width: 640, height: 480))
        let drawable = ReadbackDrawable(texture: texture, drawableID: 1)
        let pitch = CGFloat(font.cellHeight) * 1.25
        let placement = AgentPromptPlacement(rect: CGRect(x: 50, y: 250, width: font.cellWidth * 24, height: pitch * 3), maximumHeight: pitch * 8)
        let outcome = await waiter.awaitOutcome {
            renderer.render(snapshot: snapshot, fontManager: font, cursorBlinkVisible: true,
                drawableProvider: { drawable }, viewportSize: CGSize(width: 640, height: 480), contentScale: 1,
                promptPlacement: placement,
                onInteractionPresented: { snapshot, layout, geometry in
                    dispatcher.promoteVisibleEditorPresentation(snapshot: snapshot, localTransform: nil, geometry: geometry, textLayout: layout, connectionID: dispatcher.connectionID)
                    waiter.succeed(snapshot)
                })
        }
        guard case .presented = outcome else {
            Issue.record("Canonical prompt did not reach the production Metal surface: \(outcome)")
            return
        }
        let layout = try #require(dispatcher.visibleEditorPresentation?.textLayout)
        let pane = try #require(layout.panes.first(where: { $0.windowID == 65534 }))
        #expect(pane.windowID == 65534 && pane.presentationID == generation)
        #expect(pane.rect == placement.rect)
        #expect(pane.rows.count == 3)
        #expect(layout.cursor(windowID: 65534, row: 2, utf16: 0) == CGPoint(x: 50, y: 250 + pitch * 2))
        #expect(layout.hit(at: CGPoint(x: 51, y: 251))?.target.rowID == 1)
        let sourcePoint = CGPoint(x: 9, y: 4)
        #expect(layout.hit(at: sourcePoint)?.target.windowID == 2)
        #expect(layout.cursor(windowID: 2, row: 0, utf16: 0) == .zero)
        let outside = CGPoint(x: 620, y: 470)
        let dragged = try #require(layout.hit(at: outside, capturedWindowID: 65534))
        #expect(dragged.target.rowID == 3 && dragged.scrollY == 1)
        #expect(layout.hit(at: outside) == nil)
        let image = try #require(await OffscreenReadback.read(texture: texture, queue: queue))
        let clear = image.pixel(x: 620, y: 470)
        #expect(image.occupancy(x0: 50, y0: 250, x1: Int(placement.rect.maxX), y1: Int(placement.rect.maxY), differingFrom: clear, thresholdSquared: 0.01) > 0)
        #expect(image.occupancy(x0: 0, y0: 0, x1: 110, y1: Int(pitch), differingFrom: clear, thresholdSquared: 0.01) > 0, "The source grid must draw outside the prompt aperture")
        #expect(image.occupancy(x0: 0, y0: Int(pitch * 2), x1: 640, y1: 240, differingFrom: clear, thresholdSquared: 0.01) == 0, "Prompt pixels must not leak outside the aperture")
        var glyphPixels = 0
        for y in 250..<Int(placement.rect.maxY) {
            for x in 50..<Int(placement.rect.maxX) {
                let pixel = image.pixel(x: x, y: y)
                if pixel.r > 0.8, pixel.g > 0.8, pixel.b > 0.8 { glyphPixels += 1 }
            }
        }
        #expect(glyphPixels > 50, "The aperture must contain actual line-texture glyphs, not only its background or caret")

        let oldOwner = NSObject()
        let newOwner = NSObject()
        editor.setAgentPromptPlacement(placement, owner: ObjectIdentifier(oldOwner))
        editor.setAgentPromptPlacement(placement, owner: ObjectIdentifier(newOwner))
        editor.setAgentPromptPlacement(nil, owner: ObjectIdentifier(oldOwner))
        #expect(editor.agentPromptPlacement == placement)
        #expect(editor.layer?.isOpaque == false)
        let localPoint = CGPoint(x: 51, y: 251)
        #expect(editor.hitTest(editor.convert(localPoint, to: container)) === editor)
        #expect(editor.hitTest(editor.convert(CGPoint(x: 10, y: 10), to: container)) === editor)
        let windowPoint = editor.convert(localPoint, to: nil)
        let outsideWindowPoint = editor.convert(outside, to: nil)
        let down = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: windowPoint, modifierFlags: [], timestamp: 1, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        editor.mouseDown(with: down)
        let drag = try #require(NSEvent.mouseEvent(with: .leftMouseDragged, location: outsideWindowPoint, modifierFlags: [], timestamp: 1.5, windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 1))
        editor.mouseDragged(with: drag)
        let up = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: outsideWindowPoint, modifierFlags: [], timestamp: 2, windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0))
        editor.mouseUp(with: up)
        let beforeTyping = spy.actions.count
        editor.insertText("typed 界", replacementRange: NSRange(location: NSNotFound, length: 0))
        // The click/drag reaches the prompt before this unmarked AppKit commit.
        // Send the whole string in order so the BEAM routes it to that owner.
        #expect(Array(spy.actions.dropFirst(beforeTyping)) == [.textCommit("typed 界", origin: .ordered)])
        let targets = spy.actions.compactMap { action -> EditorTextTarget? in
            if case .editorText(let target, _, _, _, _, _, _, _, _) = action { return target }
            return nil
        }
        #expect(targets.count == 3)
        #expect(targets.allSatisfy { $0.windowID == 65534 && $0.presentationID == generation })
        #expect(targets.last?.rowID == 3)
        #expect(!spy.actions.contains(.keyPress(codepoint: 0x69, modifiers: 0, sequence: 0)))
        let ime = editor.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
        let localCaret = CGRect(x: 50, y: 250 + pitch * 2, width: font.cellWidth, height: pitch).intersection(placement.rect)
        let screenCaret = window.convertToScreen(editor.convert(localCaret, to: nil))
        #expect(abs(ime.minX - screenCaret.minX) < 0.001)
        #expect(abs(ime.minY - screenCaret.minY) < 0.001)
        #expect(abs(ime.width - screenCaret.width) < 0.001)
        #expect(abs(ime.height - screenCaret.height) < 0.001)
        let panes = try #require(editor.accessibilityChildren()).compactMap { $0 as? EditorPaneAccessibilityElement }
        let sourceAX = try #require(panes.first(where: { $0.accessibilityIdentifier() == "minga.editor.\(dispatcher.connectionID).2.9" }))
        #expect(sourceAX.accessibilityValue() as? String == "preserved source text")
        let projection = try #require(panes.first(where: { $0.accessibilityIdentifier() == "minga.editor.\(dispatcher.connectionID).65534.9" }))
        let identifier = projection.accessibilityIdentifier()
        #expect(projection.isAccessibilityEnabled())
        #expect(projection.accessibilityRole() == .textArea)
        #expect(projection.accessibilityValue() as? String == "é界👩‍💻continuation")
        #expect(identifier == "minga.editor.\(dispatcher.connectionID).65534.9")
        #expect(projection.accessibilitySelectedText() == "é界👩‍💻continuation")
        editor.scrollWheel(with: PromptWheelEvent(point: windowPoint, delta: -pitch * 2, precise: true, windowNumber: window.windowNumber))
        editor.scrollWheel(with: PromptWheelEvent(point: windowPoint, delta: 1, precise: false, windowNumber: window.windowNumber))
        #expect(spy.actions.contains(.agentPromptScroll(windowID: 65534, generation: generation, deltaRows: 2)))
        #expect(spy.actions.contains(.agentPromptScroll(windowID: 65534, generation: generation, deltaRows: -1)))
        #expect(editor.interactionSnapshot.scrollOffset == .zero)
        editor.setAgentPromptPlacement(nil, owner: ObjectIdentifier(newOwner))
        #expect(editor.agentPromptPlacement == nil)
        #expect(editor.layer?.isOpaque == true)
        projection.invalidate()
        #expect(!projection.isAccessibilityEnabled())
        #expect(projection.accessibilityValue() == nil)
        #expect(projection.accessibilityRole() == .textArea)
        #expect(projection.accessibilityIdentifier() == identifier)
    }

    @Test("Mounted conversation follows committed spacing, grid and divider changes without a new cell rect")
    func mountedConversationGeometryChanges() async throws {
        _ = NSApplication.shared
        let gui = GUIState()
        weak var editorReference: EditorNSView?
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(
            cols: 102, rows: 27, guiState: gui,
            applicationEffectSink: { effect in
                switch effect {
                case .agentChatVisibilityChanged(let visible): editorReference?.setAgentChatVisible(visible)
                case .lineSpacingChanged(let spacing): editorReference?.lineSpacingChanged(spacing)
                case .fontChanged(let family, let size, let ligatures, let weight):
                    guard let editor = editorReference else { return }
                    let manager = editor.fontManager
                    let update = manager.setPrimaryFont(.init(family: family, size: CGFloat(size), scale: manager.scale,
                                                              ligatures: ligatures, weight: weight))
                    editor.coreTextRenderer.setupRenderers(fontManager: manager)
                    editor.fontConfigurationChanged(metricsChanged: update.metricsChanged)
                default: break
                }
            }
        )
        let font = FontManager(name: "Menlo", size: 13, scale: 1)
        dispatcher.fontManager = font
        let renderer = try #require(makeOffscreenRenderer(factories: offscreenNativeTestFactories(), fontManager: font))
        let spy = SpyEncoder()
        let editor = EditorNSView(encoder: spy, dispatcher: dispatcher, coreTextRenderer: renderer, fontManager: font)
        editorReference = editor
        editor.editorInput = gui.editorInput
        editor.statusBarState = gui.statusBarState
        editor.onScaleFactorChanged = { [weak editor] scale in
            guard let editor else { return }
            let manager = editor.fontManager
            let update = manager.setPrimaryFont(manager.configuration.withScale(scale))
            editor.coreTextRenderer.setupRenderers(fontManager: manager)
            editor.fontConfigurationChanged(metricsChanged: update.metricsChanged)
        }

        // This pane has both a top and left divider, and ends short of the old grid bottom.
        // The later row-fit report makes the unchanged pane the bottom-most one.
        let rect = GUICellRect(row: 7, col: 31, width: 71, height: 15)
        _ = try commit(content(["canonical ", "continuation"]), dispatcher: dispatcher,
                       alongside: content(["source"], sourceRow: 0, windowID: 1), conversationRect: rect,
                       through: harness)
        let vertical = Wire.VerticalSeparator(col: rect.col - 1, startRow: rect.row, endRow: rect.row + rect.height - 1)
        let horizontal = Wire.HorizontalSeparator(row: rect.row - 1, col: 0, width: 102)
        func separators(verticals: [Wire.VerticalSeparator]) -> FrameCommand {
            .guiSplitSeparators(borderColor: 0x808080, verticals: verticals, horizontals: [horizontal])
        }
        func publish(_ frame: UInt32, _ commands: FrameCommand...) throws -> CommittedEditorSnapshot {
            harness.send(CoreFrameHarness.delta(frameSeq: frame, base: frame - 1, commands), to: dispatcher)
            let snapshot = try #require(dispatcher.committedEditorSnapshot)
            try #require(snapshot.frameSeq == frame)
            dispatcher.promoteVisibleEditorSnapshot(snapshot)
            #expect(gui.agentChatState.conversationRect == rect)
            return snapshot
        }
        _ = try publish(2, separators(verticals: [vertical]))

        let recorder = AnatomyPartRecorder()
        let root = ContentView(
            gui: gui, encoder: { editor.encoder },
            editorGeometry: { EditorGeometry(editorNSView: editor) },
            chrome: .preview, onAgentChatVisibleChange: { editor.setAgentChatVisible($0) }
        ) {
            EditorView(editorNSView: editor)
                .background { Color.clear.anatomyPart("test.editor").accessibilityHidden(true).allowsHitTesting(false) }
        }
        .environment(\.anatomyPartRecorder, recorder)
        .environment(\.editorFocusPolicy, editor.focusPolicy)
        .environment(\.agentPromptSurface, AgentPromptSurface(editor: editor))
        .environment(\.displayScale, 2)
        let host = NSHostingView(rootView: AnyView(root))
        // Tall enough that the editor above the 32 pt modeline first fits the dispatcher's 27 rows.
        host.frame = CGRect(x: 0, y: 0, width: 800, height: 608)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        defer {
            window.orderOut(nil)
            window.contentView = nil
            host.rootView = AnyView(EmptyView())
        }

        func part(_ name: String) -> CGRect? {
            recorder.frames.first { $0.name == name }?.frame
        }
        func check(pitch: CGFloat, reachesBottom: Bool, hasLeftDivider: Bool) async throws {
            let left = hasLeftDivider ? CGFloat(vertical.col) * editor.cellWidth + 0.5 : CGFloat(rect.col) * editor.cellWidth
            let top = (CGFloat(rect.row) - 0.5) * pitch
            let bottom = reachesBottom ? editor.bounds.height : CGFloat(rect.row + rect.height) * pitch
            // Wait for the observed SwiftUI geometry and native aperture to reach the accepted frame.
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                if let viewport = part("test.editor"), let pane = part("conversation.pane"),
                   let aperture = editor.agentPromptPlacement?.rect,
                   abs(pane.minX - viewport.minX - left) < 1,
                   abs(pane.minY - viewport.minY - top) < 1,
                   abs(pane.maxY - viewport.minY - bottom) < 1,
                   abs(aperture.height - pitch * 2) < 0.001,
                   abs(aperture.minX - left - ConversationMetrics.outerInset - ConversationMetrics.composerTextPaddingH) < 1 {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let viewport = try #require(part("test.editor"))
            let pane = try #require(part("conversation.pane"))
            let composer = try #require(part("conversation.composer"))
            let capsule = try #require(part("conversation.capsule"))
            let aperture = try #require(editor.agentPromptPlacement?.rect)
            let divider = try #require(editor.dividerFramesForDriver.first { !$0.vertical })
            #expect(abs(pane.minX - viewport.minX - left) < 1)
            #expect(abs(pane.minY - viewport.minY - top) < 1)
            #expect(abs(pane.minY - viewport.minY - divider.frame.midY) < 1)
            if hasLeftDivider {
                let verticalDivider = try #require(editor.dividerFramesForDriver.first { $0.vertical })
                #expect(abs(pane.minX - viewport.minX - verticalDivider.frame.midX - 0.5) < 1)
            }
            #expect(abs(pane.maxY - viewport.minY - bottom) < 1)
            #expect(abs(pane.maxX - viewport.maxX) < 1)
            #expect(abs(composer.maxY - pane.maxY) < 1)
            #expect(abs(aperture.minX - left - ConversationMetrics.outerInset - ConversationMetrics.composerTextPaddingH) < 1)
            #expect(abs(aperture.maxX + viewport.minX - (capsule.maxX - ConversationMetrics.composerTextPaddingH)) < 1)
            #expect(aperture.maxY + viewport.minY < capsule.maxY - Spacing.sm)
            #expect(abs(aperture.height - pitch * 2) < 0.001)
        }

        let firstPitch: CGFloat = CGFloat(font.cellHeight) * 1.25
        try await check(pitch: firstPitch, reachesBottom: false, hasLeftDivider: true)
        let spaced: CommittedEditorSnapshot = try publish(3, .guiLineSpacing(spacing: 1.5))
        let newPitch: CGFloat = CGFloat(font.cellHeight) * 1.5
        #expect(spaced.frameState.rows == 27, "The spacing frame precedes the row-fit echo")
        try await check(pitch: newPitch, reachesBottom: false, hasLeftDivider: true)

        // The native resize was reported by the spacing effect; the following accepted
        // frame changes the grid extent, not the conversation's semantic rectangle.
        try #require(dispatcher.frameState.rows == rect.row + rect.height)
        let fitted = try publish(4, separators(verticals: [vertical]))
        #expect(fitted.frameState.rows == rect.row + rect.height)
        try await check(pitch: newPitch, reachesBottom: true, hasLeftDivider: true)

        // Only the divider metadata changes; its former paint strip is no longer ours.
        _ = try publish(5, separators(verticals: []))
        try await check(pitch: newPitch, reachesBottom: true, hasLeftDivider: false)
        _ = try publish(6, separators(verticals: [vertical]))
        try await check(pitch: newPitch, reachesBottom: true, hasLeftDivider: true)

        // A native metric change can leave the fitted grid unchanged, so no BEAM
        // resize or new semantic frame follows. Both the pane and the aperture
        // must still move with the renderer's new font width.
        let grid = editor.reportedGrid
        let resizeCount = spy.resizeCalls.count
        let narrowFont = font.setPrimaryFont(.init(family: "Menlo", size: 12.92, scale: font.scale,
                                                  ligatures: true, weight: 2))
        try #require(narrowFont.metricsChanged)
        editor.coreTextRenderer.setupRenderers(fontManager: font)
        editor.fontConfigurationChanged(metricsChanged: narrowFont.metricsChanged)
        #expect(gui.agentChatState.conversationPaneGeometry?.cellWidth == font.cellWidth)
        try #require(editor.reportedGrid == grid)
        #expect(spy.resizeCalls.count == resizeCount)
        #expect(dispatcher.committedEditorSnapshot?.frameSeq == 6)
        try await check(pitch: CGFloat(font.cellHeight) * 1.5, reachesBottom: true, hasLeftDivider: true)

        // The core's set_font effect applies after the frame's editor snapshot publishes.
        // Returning to the previous font still fits the same grid.
        _ = try publish(7, .setFont(family: "Menlo", size: 13, ligatures: true, weight: 2), separators(verticals: [vertical]))
        try #require(editor.reportedGrid == grid)
        #expect(spy.resizeCalls.count == resizeCount)
        #expect(gui.agentChatState.conversationPaneGeometry?.cellWidth == font.cellWidth)
        try await check(pitch: newPitch, reachesBottom: true, hasLeftDivider: true)

        // A display-scale transition shares the native font metric owner but
        // has no corresponding accepted semantic frame.
        let newScale: CGFloat = font.scale == 2 ? 1 : 2
        editor.displayConfigurationChanged(newScale: newScale)
        #expect(font.scale == newScale)
        #expect(editor.reportedGrid == grid)
        #expect(dispatcher.committedEditorSnapshot?.frameSeq == 7)
        try await check(pitch: newPitch, reachesBottom: true, hasLeftDivider: true)
    }

    /// Mounted preference/placement evidence only, not final-window pixel evidence.
    @Test("production ContentView mounts one canonical prompt aperture and updates its preference on resize", .timeLimit(.minutes(1)))
    func mountedComposerPlacement() async throws {
        _ = NSApplication.shared
        let gui = GUIState()
        weak var editorReference: EditorNSView?
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(
            cols: 102, rows: 27, guiState: gui,
            applicationEffectSink: { effect in
                if case .agentChatVisibilityChanged(let visible) = effect {
                    editorReference?.setAgentChatVisible(visible)
                }
            }
        )
        let font = FontManager(name: "Menlo", size: 13, scale: 1)
        dispatcher.fontManager = font
        let renderer = try #require(makeOffscreenRenderer(factories: offscreenNativeTestFactories(), fontManager: font))
        let spy = SpyEncoder()
        let editor = EditorNSView(encoder: spy, dispatcher: dispatcher, coreTextRenderer: renderer, fontManager: font)
        editorReference = editor
        editor.editorInput = gui.editorInput
        editor.statusBarState = gui.statusBarState
        _ = try commit(content(["canonical ", "continuation"], cursorRow: 1), dispatcher: dispatcher, conversationRect: .init(row: 0, col: 30, width: 72, height: 27), through: harness)
        gui.agentChatState.promptMode = .insert

        let apertureValues = AsyncStream.makeStream(of: CGRect.self, bufferingPolicy: .bufferingNewest(32))
        var preferences = apertureValues.stream.makeAsyncIterator()
        defer { apertureValues.continuation.finish() }
        let modeValues = AsyncStream.makeStream(of: EditorMode.self, bufferingPolicy: .bufferingNewest(8))
        var modes = modeValues.stream.makeAsyncIterator()
        defer { modeValues.continuation.finish() }
        let helpValues = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingNewest(8))
        var helpChanges = helpValues.stream.makeAsyncIterator()
        defer { helpValues.continuation.finish() }
        let root = ContentView(
            gui: gui, encoder: { editor.encoder },
            editorGeometry: { EditorGeometry(editorNSView: editor) },
            chrome: .preview,
            onAgentChatVisibleChange: { editor.setAgentChatVisible($0) }
        ) {
            EditorView(editorNSView: editor)
        }
        .environment(\.editorFocusPolicy, editor.focusPolicy)
        .environment(\.agentPromptSurface, AgentPromptSurface(editor: editor))
        .onPreferenceChange(AgentPromptApertureKey.self) { rect in
            apertureValues.continuation.yield(rect)
        }
        .background(PromptModeObservationProbe(state: gui.agentChatState, changed: modeValues.continuation))
        .background(HelpVisibilityObservationProbe(state: gui.agentHelpState, changed: helpValues.continuation))
        let hostingView = NSHostingView(rootView: AnyView(root))
        let size = CGSize(width: 800, height: 600)
        hostingView.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: hostingView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = hostingView
        defer {
            window.orderOut(nil)
            window.contentView = nil
            hostingView.rootView = AnyView(EmptyView())
        }

        let rowPitch = CGFloat(font.cellHeight) * 1.25
        hostingView.layoutSubtreeIfNeeded()
        var initialPreference: CGRect?
        while let value = await preferences.next() {
            if !value.isEmpty {
                initialPreference = value
                break
            }
        }
        let reported = try #require(initialPreference, "The production SwiftUI aperture preference must be delivered")
        hostingView.layoutSubtreeIfNeeded()
        let placement = try #require(editor.agentPromptPlacement)
        #expect(editor.window === window)
        #expect(editor.bounds.width > 0 && editor.bounds.height > 0)
        #expect(abs(placement.rect.width - reported.width) < 0.5)
        #expect(abs(placement.rect.height - reported.height) < 0.5)
        #expect(abs(placement.rect.height - rowPitch * 2) < 0.001)
        #expect(placement.maximumHeight > placement.rect.height)

        var descendants: [NSView] = []
        var pending: [NSView] = [hostingView]
        while let view = pending.popLast() {
            descendants.append(view)
            pending.append(contentsOf: view.subviews)
        }
        #expect(descendants.filter { $0 is EditorNSView }.count == 1)
        let aperture = try #require(descendants.compactMap { $0 as? AgentPromptApertureNSView }.first)
        #expect(aperture.editor === editor)
        #expect(!aperture.acceptsFirstResponder)
        #expect(!aperture.isAccessibilityElement())
        #expect(aperture.convert(aperture.bounds, to: editor) == placement.rect)
        for mode in [EditorMode.normal, .visual, .command, .operatorPending, .search, .replace, .insert] {
            gui.agentChatState.promptMode = mode
            let observedMode = await modes.next()
            try #require(observedMode == mode, "The mounted composer must process the mode change")
            hostingView.layoutSubtreeIfNeeded()
            #expect(aperture.convert(aperture.bounds, to: editor) == placement.rect, "Mode changes must preserve the text target beneath a selection gesture")
        }


        window.setContentSize(CGSize(width: 640, height: 480))
        // The real BEAM learns the resized grid from the native editor before committing the new pane.
        hostingView.layoutSubtreeIfNeeded()
        let resizedGrid = dispatcher.frameState
        harness.send(
            CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher,
            coreOnly: CoreFrameHarness.surfaceLayout(conversation: .init(row: 0, col: 25, width: resizedGrid.cols - 25, height: resizedGrid.rows))
        )
        hostingView.layoutSubtreeIfNeeded()
        let expectedWidth = editor.bounds.width - 25 * editor.cellWidth - 2 * (ConversationMetrics.outerInset + ConversationMetrics.composerTextPaddingH)
        var resizedPreference: CGRect?
        while let value = await preferences.next() {
            if !value.isEmpty, abs(value.width - expectedWidth) < 1 {
                resizedPreference = value
                break
            }
        }
        let resizedReported = try #require(resizedPreference, "Resize must deliver a changed outer aperture preference")
        hostingView.layoutSubtreeIfNeeded()
        let resized = try #require(editor.agentPromptPlacement)
        #expect(editor.window === window)
        #expect(aperture.editor === editor)
        #expect(resized.rect.width < placement.rect.width)
        #expect(resized.maximumHeight < placement.maximumHeight)
        #expect(abs(resized.rect.height - rowPitch * 2) < 0.001)
        #expect(abs(resized.rect.width - resizedReported.width) < 0.5)
        #expect(abs(resized.rect.height - resizedReported.height) < 0.5)
        #expect(aperture.convert(aperture.bounds, to: editor) == resized.rect)

        try #require(window.makeFirstResponder(editor))
        let retainedDraft = gui.agentChatState.prompt
        let retainedMode = gui.agentChatState.promptMode
        let retainedOwner = gui.focusOwnerState.decodedOwner
        let retainedSelection = editor.selectedRange()
        editor.setMarkedText(
            "かな", selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        try #require(editor.hasMarkedText())
        let retainedMarkedRange = editor.markedRange()

        harness.send(
            CoreFrameHarness.delta(frameSeq: 3, base: 2), to: dispatcher,
            coreOnly: CoreFrameHarness.agentHelp(visible: true, groups: [
                .init(title: "Long Help", bindings: (0..<100).map { ("Key \($0)", "Binding \($0)") })
            ])
        )
        try #require(await helpChanges.next() == true)
        hostingView.layoutSubtreeIfNeeded()
        let attachment = gui.agentHelpState.scrollAttachment
        let scroll = try #require(attachment.scrollView(in: window), "Production Help must bind its real native scroll view")
        let initialBounds = scroll.contentView.bounds
        let pageDown = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1,
            windowNumber: window.windowNumber, context: nil, characters: "",
            charactersIgnoringModifiers: "", isARepeat: false, keyCode: 121
        ))
        var inputMethodKeys: [UInt16] = []
        editor.inputMethodEventHandlerForTesting = { event in
            inputMethodKeys.append(event.keyCode)
            return true
        }
        let composingKeys = spy.keyPressCalls.count
        editor.keyDown(with: pageDown)
        #expect(inputMethodKeys == [121])
        #expect(spy.keyPressCalls.count == composingKeys)
        #expect(scroll.contentView.bounds == initialBounds)
        #expect(editor.hasMarkedText())
        #expect(editor.markedRange() == retainedMarkedRange)
        #expect(window.firstResponder === editor)

        editor.unmarkText()
        editor.inputMethodEventHandlerForTesting = nil
        let navigationKeys = spy.keyPressCalls.count
        editor.keyDown(with: pageDown)
        #expect(scroll.contentView.bounds.origin.y > initialBounds.origin.y)
        #expect(spy.keyPressCalls.count == navigationKeys + 1)
        #expect(spy.keyPressCalls.last?.codepoint == 57363)
        #expect(window.firstResponder === editor)

        let repeatPage = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 2,
            windowNumber: window.windowNumber, context: nil, characters: "",
            charactersIgnoringModifiers: "", isARepeat: true, keyCode: 121
        ))
        let firstPage = scroll.contentView.bounds.origin.y
        editor.keyDown(with: repeatPage)
        #expect(scroll.contentView.bounds.origin.y > firstPage)
        #expect(spy.keyPressCalls.count == navigationKeys + 2)

        let treeEntries: [Wire.FileTreeEntry] = (0..<2).map { (index: Int) -> Wire.FileTreeEntry in
            Wire.FileTreeEntry(
                pathHash: UInt32(index + 1), id: "/project/\(index)", path: "/project/\(index)",
                isDir: false, isExpanded: false, isSelected: index == 0, isFocused: true,
                isActive: false, isDirty: false, isEditing: false, isLastChild: index == 1,
                depth: 0, gitStatus: 0, diagnosticErrorCount: 0, diagnosticWarningCount: 0,
                diagnosticInfoCount: 0, diagnosticHintCount: 0, guides: [], icon: "",
                iconColorR: 0, iconColorG: 0, iconColorB: 0,
                name: "\(index)", relPath: "\(index)", editingType: 0xFF, editingText: ""
            )
        }
        harness.send(
            CoreFrameHarness.delta(frameSeq: 4, base: 3), to: dispatcher,
            coreOnly: CoreFrameHarness.fileTree(treeFlags: 0x23, treeState: 3, selectedId: "/project/0", rootPath: "/project", entries: treeEntries)
        )
        let down = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 3,
            windowNumber: window.windowNumber, context: nil, characters: "",
            charactersIgnoringModifiers: "", isARepeat: false, keyCode: 125
        ))
        let beforeDown = scroll.contentView.bounds.origin.y
        editor.keyDown(with: down)
        #expect(scroll.contentView.bounds.origin.y > beforeDown)
        #expect(gui.fileTreeState.selectedId == "/project/0", "Help must not preview navigation beneath its modal")
        #expect(spy.keyPressCalls.count == navigationKeys + 3)
        #expect(spy.keyPressCalls.last?.codepoint == 57353)

        var helpDescendants: [NSView] = [hostingView]
        var originalProbe: AgentHelpScrollProbe.ProbeView?
        while let view = helpDescendants.popLast() {
            if let probe = view as? AgentHelpScrollProbe.ProbeView { originalProbe = probe }
            helpDescendants.append(contentsOf: view.subviews)
        }
        let probe = try #require(originalProbe)
        let replacement = NSView(frame: .zero)
        try #require(scroll.documentView).addSubview(replacement)
        attachment.attach(replacement)
        attachment.detach(probe)
        #expect(attachment.scrollView(in: window) === scroll)
        replacement.removeFromSuperview()
        #expect(attachment.scrollView(in: window) == nil)
        attachment.attach(probe)
        attachment.detach(replacement)
        #expect(attachment.scrollView(in: window) === scroll)
        #expect(attachment.scrollView(in: nil) == nil)

        harness.send(
            CoreFrameHarness.delta(frameSeq: 5, base: 4), to: dispatcher,
            coreOnly: CoreFrameHarness.agentHelp(visible: false)
                + CoreFrameHarness.fileTree(treeState: FileTreeVisibilityState.hidden.rawValue, rootPath: "/project")
        )
        try #require(await helpChanges.next() == false)
        hostingView.layoutSubtreeIfNeeded()
        #expect(editor.window === window)
        #expect(aperture.editor === editor)
        #expect(aperture.convert(aperture.bounds, to: editor) == resized.rect)
        #expect(window.firstResponder === editor)
        #expect(editor.selectedRange() == retainedSelection)
        #expect(gui.agentChatState.prompt == retainedDraft)
        #expect(gui.agentChatState.promptMode == retainedMode)
        #expect(gui.focusOwnerState.decodedOwner == retainedOwner)

        let removal = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        var removals = removal.stream.makeAsyncIterator()
        defer { removal.continuation.finish() }
        let removalProbe = PromptApertureRemovalProbeNSView(removed: removal.continuation)
        aperture.addSubview(removalProbe)
        try #require(removalProbe.window === window)
        harness.send(CoreFrameHarness.delta(frameSeq: 6, base: 5), to: dispatcher, coreOnly: CoreFrameHarness.surfaceLayout(conversation: nil))
        hostingView.layoutSubtreeIfNeeded()
        let removed = await removals.next()
        try #require(removed != nil, "The actual native aperture must leave its mounted window")
        #expect(aperture.window == nil)
        #expect(editor.agentPromptPlacement == nil)
    }

    @Test("The prompt capsule is one opaque surfaceBar background in Normal, Insert and while a turn runs",
          arguments: [(AgentStatus.idle, EditorMode.normal, false), (.idle, .insert, true), (.thinking, .normal, false), (.thinking, .insert, true)])
    func capsuleFillIsSurfaceBarBackground(status: AgentStatus, mode: EditorMode, insert: Bool) throws {
        let surfaceBar: (r: Double, g: Double, b: Double) = (0x20 / 255.0, 0x40 / 255.0, 0x60 / 255.0)
        let theme = ThemeColors()
        theme.applySlots([(ColorRole.surfaceBar.rawValue, 0x20, 0x40, 0x60)])
        theme.editorBg = Color(.sRGB, red: 0.1, green: 0.7, blue: 0.2)
        // Distinct colours behind and around the capsule, so a translucent or editorBg/agentInputBg fill cannot pass.
        theme.agentInputBg = Color(.sRGB, red: 0.8, green: 0.2, blue: 0.2)
        theme.agentPanelBg = Color(.sRGB, red: 0.9, green: 0.9, blue: 0.1)
        let state = AgentChatState(status: status, promptMode: mode, promptVisibleRows: 1)
        let view = AgentPromptView(state: state, isInsertMode: insert, sendAction: nil)
            .frame(width: 400)
            .background(theme.agentPanelBg)
            .environment(\.themeColors, theme)
            .environment(\.agentPromptSurface, AgentPromptSurface { _ in AnyView(Color.clear) })
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        let image = try #require(renderer.cgImage)
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        try #require(drawn)
        // The capsule starts Spacing.xs from the top; mid-way through its top writing-zone padding is clear of both border and text aperture.
        let x = width / 2
        let y = Int(Spacing.xs) + Int(ConversationMetrics.composerTextPaddingTop) / 2
        let offset = (y * width + x) * 4
        let sample = (r: Double(pixels[offset]) / 255, g: Double(pixels[offset + 1]) / 255, b: Double(pixels[offset + 2]) / 255)
        #expect(abs(sample.r - surfaceBar.r) < 0.02 && abs(sample.g - surfaceBar.g) < 0.02 && abs(sample.b - surfaceBar.b) < 0.02,
                "Capsule padding must be the opaque surfaceBar background, got \(sample)")
    }

    @Test("Proportional composer wrapping fits wide, uppercase, prose, and Unicode text across editor font sizes",
          arguments: [10.0, 13.0, 18.0])
    func wrappedWideCharactersFitPromptRect(fontSize: CGFloat) throws {
        let promptWidth: CGFloat = 728
        let font = NSFont.systemFont(ofSize: ConversationMetrics.proseFontSize, weight: .regular) as CTFont
        let fontManager = FontManager(name: "Menlo", size: fontSize, scale: 2)
        let placement = AgentPromptPlacement(
            rect: CGRect(x: 0, y: 0, width: promptWidth, height: 24),
            maximumHeight: 200
        )
        let metrics = try #require(PromptProportionalMetrics.measure(rectWidth: promptWidth, font: font))
        let action = try #require(placement.fit(
            cellWidth: fontManager.cellWidth,
            rowPitch: CGFloat(fontManager.cellHeight),
            generation: 1,
            proportional: metrics
        ))
        guard case .agentPromptFit(_, _, _, _, let carried) = action else {
            Issue.record("Expected agentPromptFit, got \(action)")
            return
        }
        #expect(carried == metrics)

        func wrapLines(_ text: String) -> [String] {
            var lines: [String] = []
            var current = ""
            var currentWidth = 0
            var lastSpaceIndex: String.Index?
            var widthAtLastSpace = 0
            func measure(_ ch: Character) -> Int {
                let s = String(ch)
                if s.utf8.count == 1, let byte = s.utf8.first, byte >= 0x20, byte <= 0x7E {
                    return Int(metrics.asciiAdvances[Int(byte - 0x20)])
                }
                let scalar = s.unicodeScalars.first!.value
                if scalar >= 0x2E80 { return Int(metrics.fallbackWideDpt) }
                return Int(metrics.fallbackNarrowDpt)
            }
            for ch in text {
                let w = measure(ch)
                if !current.isEmpty, currentWidth + w > Int(metrics.widthDpt) {
                    if let spaceIdx = lastSpaceIndex {
                        lines.append(String(current[..<spaceIdx]))
                        current = String(current[current.index(after: spaceIdx)...])
                        currentWidth = currentWidth - widthAtLastSpace
                    } else {
                        lines.append(current)
                        current = ""
                        currentWidth = 0
                    }
                    lastSpaceIndex = nil
                    widthAtLastSpace = 0
                }
                current.append(ch)
                currentWidth += w
                if ch == " " {
                    lastSpaceIndex = current.index(before: current.endIndex)
                    widthAtLastSpace = currentWidth
                }
            }
            if !current.isEmpty { lines.append(current) }
            return lines
        }

        func renderedWidth(_ line: String) -> CGFloat {
            let ctLine = CTLineCreateWithAttributedString(NSAttributedString(
                string: line,
                attributes: [.font: font, .ligature: 0]
            ))
            return CTLineGetTypographicBounds(ctLine, nil, nil, nil)
        }

        let wideSample = String(repeating: "W", count: 120)
        for line in wrapLines(wideSample) {
            #expect(renderedWidth(line) <= promptWidth,
                    "Wide row at editor \(fontSize) pt measured \(renderedWidth(line)) pt > \(promptWidth) pt")
        }

        let screaming = String(repeating: "SCREAMING_CASE_LONG_IDENTIFIER_", count: 5)
        for line in wrapLines(screaming) {
            #expect(renderedWidth(line) <= promptWidth,
                    "Uppercase row at editor \(fontSize) pt measured \(renderedWidth(line)) pt > \(promptWidth) pt")
        }

        let prose = "Ordinary prose should fill almost the entire composer width across every editor font size without ever clipping on the right edge."
        let proseLines = wrapLines(prose)
        #expect(proseLines.count >= 2)
        #expect(renderedWidth(proseLines[0]) > promptWidth * 0.80,
                "First prose line should fill >80% of \(promptWidth) pt, got \(renderedWidth(proseLines[0])) pt")
        for line in proseLines {
            #expect(renderedWidth(line) <= promptWidth)
        }

        let unicode = String(repeating: "é漢😀", count: 30)
        for line in wrapLines(unicode) {
            #expect(renderedWidth(line) <= promptWidth,
                    "Unicode row at editor \(fontSize) pt measured \(renderedWidth(line)) pt > \(promptWidth) pt")
        }
    }

    @Test("Accessibility projection exposes full narrow proportional prompt row and proportional bounds")
    func accessibilityExposesProportionalPromptRow() throws {
        let promptWidth: CGFloat = 728
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 2)
        let cellW = fontManager.cellWidth
        let cellH = CGFloat(fontManager.cellHeight)
        let narrowText = String(repeating: "i", count: 120)
        let gui = GUIState()
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(cols: 60, rows: 30, guiState: gui)
        dispatcher.fontManager = fontManager
        let snapshot = try commit(content([narrowText], cursorRow: 0), dispatcher: dispatcher, through: harness)
        let surface = try #require(snapshot.surface(for: 65534))
        let rowID = try #require(surface.content.renderRows.first?.rowId)
        let placement = AgentPromptPlacement(rect: CGRect(x: 224, y: 500, width: promptWidth, height: cellH), maximumHeight: 200)
        let transform = AgentPromptPresentationTransform(placement: placement, surface: surface, cellWidth: cellW, rowPitch: cellH)
        let propFont = NSFont.systemFont(ofSize: ConversationMetrics.proseFontSize, weight: .regular) as CTFont
        let ctLine = CTLineCreateWithAttributedString(NSAttributedString(string: narrowText, attributes: [.font: propFont, .ligature: 0]))
        let presentedRow = PresentedTextLayout.Row(
            rowIndex: 0, rowID: rowID, presentationRow: 0,
            composedUTF16Start: 0, composedUTF16End: narrowText.utf16.count,
            line: ctLine, origin: CGPoint(x: 224, y: 500),
            rect: CGRect(x: 224, y: 500, width: promptWidth, height: cellH)
        )
        let projection = EditorAccessibilityProjection.build(
            surface: surface, connectionID: 1, isActivePane: true, localTransform: nil,
            cellWidth: cellW, cellHeight: cellH, promptTransform: transform, presentedRows: [presentedRow]
        )
        #expect(projection.value == narrowText)
        let bounds = try #require(projection.localRect(for: NSRange(location: 0, length: 10)))
        let expectedWidth = CTLineGetOffsetForStringIndex(ctLine, 10, nil)
        #expect(abs(bounds.width - expectedWidth) < 0.5)
        #expect(bounds.width < 10 * cellW)
    }

    @Test("Composer inline-object icon slot clears label across editor font sizes",
          arguments: [10.0, 13.0, 18.0])
    func composerInlineObjectIconSlotClearsLabel(fontSize: CGFloat) throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let scale: CGFloat = 2
        let fontManager = FontManager(name: "Menlo", size: fontSize, scale: scale)
        let renderer = WindowContentRenderer(device: device, fontManager: fontManager, rasterizer: BitmapRasterizer())
        for (label, caption) in [("󰋩 [Image 1]", "Image 1"), ("󰆏 [pasted 12 lines]", "pasted 12 lines")] {
            let row = GUIVisualRow(kind: .normal, rowId: 42, bufLine: 0, contentHash: 42, text: label, spans: [])
            let ctLine = renderer.textLayout(row: RenderRow(row), windowId: 65_534, contentEpoch: 0)
            let extracted = CoreTextMetalRenderer.inlineObjectCaption(label)
            #expect(extracted.text == caption)
            let captionOffset = (label as NSString).range(of: caption).location
            #expect(extracted.utf16Offset == captionOffset)
            let left = CTLineGetOffsetForStringIndex(ctLine, 0, nil)
            let labelX = CTLineGetOffsetForStringIndex(ctLine, captionOffset, nil)
            let iconLeft = left + Spacing.xs
            let iconSlotWidth = labelX - iconLeft - Spacing.hairline
            #expect(iconSlotWidth >= 10,
                    "Expected icon slot >= 10 pt at editor \(fontSize) pt for \(label), got \(iconSlotWidth) pt (labelX=\(labelX))")
            #expect(iconLeft + iconSlotWidth < labelX)
        }
    }

    @Test("Collapsed paste capsules decode kind 2, render paste icons, and never expose image remove hit targets")
    func collapsedPasteCapsuleBehavior() throws {
        #expect(GUIInlineObject.Kind(rawValue: 1) == .image)
        #expect(GUIInlineObject.Kind(rawValue: 2) == .paste)
        #expect(GUIInlineObject.Kind(rawValue: 99) == nil)

        let edge = EditorTextTarget(windowID: 65_534, presentationID: 1, rowIndex: 0, rowID: 1, utf16Offset: 0)
        let rect = CGRect(x: 10, y: 20, width: 120, height: 14)
        let iconRect = CGRect(x: 14, y: 20, width: 16, height: 14)
        let imageObj = PresentedEditorGeometry.InlineObject(
            windowID: 65_534, objectID: 1, kind: .image, rect: rect, iconRect: iconRect,
            start: edge, end: edge, label: "Image 1", accessibilityLabel: "Image 1"
        )
        let pasteObj = PresentedEditorGeometry.InlineObject(
            windowID: 65_534, objectID: 0x10000, kind: .paste, rect: rect, iconRect: iconRect,
            start: edge, end: edge, label: "pasted 12 lines", accessibilityLabel: "Pasted 12 lines"
        )
        let onIcon = CGPoint(x: 20, y: 27)
        let onBody = CGPoint(x: 80, y: 27)
        #expect(imageObj.part(at: onIcon) == .remove)
        #expect(imageObj.part(at: onBody) == .body)
        #expect(pasteObj.part(at: onIcon) == .body)
        #expect(pasteObj.part(at: onBody) == .body)

        let pasteElement = EditorInlineObjectAccessibilityElement(objectID: 0x10000, kind: .paste) { _ in
            Issue.record("paste capsule accessibility element must not emit inlineObjectAction")
        }
        #expect(pasteElement.accessibilityRole() == .staticText)
        #expect((pasteElement.accessibilityCustomActions() ?? []).isEmpty)
        #expect(!pasteElement.accessibilityPerformPress())

        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 2)
        let renderer = WindowContentRenderer(device: device, fontManager: fontManager, rasterizer: BitmapRasterizer())
        let atlas = LineTextureAtlas(device: device, slotHeight: renderer.linePixelHeight)
        _ = atlas.ensureCapacity(maxSlots: 8, width: 256)
        atlas.beginFrame()
        var metrics = FrameMetrics()
        var slots: Set<Int> = []
        for icon: WindowContentRenderer.InlineObjectIcon in [.paste, .pasteOnCursor, .pasteHighlighted] {
            let entry = renderer.renderInlineObjectIcon(
                icon, ink: 0xC6D0F5, backdrop: 0x303446, width: 32, windowId: 65_534, atlas: atlas, metrics: &metrics
            )
            let unwrapped = try #require(entry)
            slots.insert(unwrapped.slotIndex)
        }
        #expect(slots.count == 3)
    }

    @Test("Composer inline-object capsule encloses descenders inside the row and leaves an optical gap before an adjacent beam")
    func composerInlineObjectCapsuleGeometryAndOpticalGap() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let scale: Float = 2.0
        let fontManager = FontManager(name: "Menlo", size: 13.0, scale: CGFloat(scale))
        let wcr = WindowContentRenderer(device: device, fontManager: fontManager, rasterizer: BitmapRasterizer())
        let cellH = Float(fontManager.cellHeight)
        let displayCellH = cellH * 1.2
        let rowHeight = displayCellH * scale
        let textHeight = cellH * scale
        let textYOffset = (displayCellH - cellH) * scale * 0.5

        for rowIndex in 0..<2 {
            let rowY = Float(rowIndex) * rowHeight
            let lineY = rowY + textYOffset
            let left: Float = 20.0 * scale
            let right: Float = 135.0 * scale
            let capsule = try #require(CoreTextMetalRenderer.inlineObjectCapsuleRect(
                left: left, right: right, rowY: rowY, lineY: lineY,
                rowHeight: rowHeight, textHeight: textHeight, linePixelHeight: Float(wcr.linePixelHeight),
                scale: scale, isPrompt: true,
                promptBaseline: Float(wcr.promptBaseline), promptCapHeight: Float(wcr.promptCapHeight),
                promptDescent: Float(wcr.promptDescent),
                clipLeft: 0, clipRight: 800, clipTop: 0, clipBottom: rowHeight * 2
            ))
            #expect(capsule.whole, "Composer capsule on row \(rowIndex) must remain whole so rounded ends draw")

            // Vertical enclosure: cap top and full font descent (including 'p'/'g' descenders) sit strictly inside the pill.
            let baselineY = lineY + Float(wcr.linePixelHeight) - Float(wcr.promptBaseline) * scale
            let capTopY = baselineY - Float(wcr.promptCapHeight) * scale
            let descentBottomY = baselineY + Float(wcr.promptDescent) * scale
            #expect(Float(capsule.paintRect.minY) < capTopY,
                    "Capsule top \(capsule.paintRect.minY) must clear cap top \(capTopY)")
            #expect(Float(capsule.paintRect.maxY) > descentBottomY,
                    "Capsule bottom \(capsule.paintRect.maxY) must enclose descenders down to \(descentBottomY)")
            #expect(Float(capsule.paintRect.minY) >= rowY && Float(capsule.paintRect.maxY) <= rowY + rowHeight,
                    "Capsule must stay strictly inside row [\(rowY), \(rowY + rowHeight)]")

            // Optical gap: painted pill insets 1 pt on each side so an Insert beam at `right` clears the rounded cap, while the hit rect keeps the full column span.
            let expectedInset = Float(Spacing.pixel) * scale
            #expect(abs(Float(capsule.paintRect.minX) - (left + expectedInset)) < 0.01)
            #expect(abs(Float(capsule.paintRect.maxX) - (right - expectedInset)) < 0.01)
            #expect(abs(Float(capsule.hitRect.minX) - left) < 0.01)
            #expect(abs(Float(capsule.hitRect.maxX) - right) < 0.01)
        }

        // Narrow pills clamp the inset so they never collapse.
        let narrow = try #require(CoreTextMetalRenderer.inlineObjectCapsuleRect(
            left: 10, right: 14, rowY: 0, lineY: textYOffset,
            rowHeight: rowHeight, textHeight: textHeight, linePixelHeight: Float(wcr.linePixelHeight),
            scale: scale, isPrompt: true,
            promptBaseline: Float(wcr.promptBaseline), promptCapHeight: Float(wcr.promptCapHeight),
            promptDescent: Float(wcr.promptDescent),
            clipLeft: 0, clipRight: 800, clipTop: 0, clipBottom: rowHeight
        ))
        #expect(narrow.paintRect.width >= 2.0)

        // Non-prompt editor inline objects stay unchanged (foldCapsuleRect sizing, no prompt inset).
        let editorCapsule = try #require(CoreTextMetalRenderer.inlineObjectCapsuleRect(
            left: 40, right: 200, rowY: 0, lineY: textYOffset,
            rowHeight: rowHeight, textHeight: textHeight, linePixelHeight: Float(wcr.linePixelHeight),
            scale: scale, isPrompt: false,
            promptBaseline: Float(wcr.promptBaseline), promptCapHeight: Float(wcr.promptCapHeight),
            promptDescent: Float(wcr.promptDescent),
            clipLeft: 0, clipRight: 800, clipTop: 0, clipBottom: rowHeight
        ))
        #expect(editorCapsule.paintRect == editorCapsule.hitRect)
        #expect(abs(Float(editorCapsule.paintRect.height) - round(textHeight * 0.875)) < 0.01)
    }

    @Test("Normal-mode cursor-filled inline-object capsule uses theme .focus fill with >= 4.5:1 WCAG AA contrast across bundled themes")
    func composerInlineObjectCursorFillContrast() {
        let bundledThemes: [(name: String, focus: UInt32, surface: UInt32, expectedInk: UInt32)] = [
            ("AstroDark", 0x50A4E9, 0x1A1D23, 0x1A1D23),
            ("Catppuccin Frappé", 0x8CAAEE, 0x303446, 0x303446),
            ("Catppuccin Latte", 0x1650C0, 0xEFF1F5, 0xFFFFFF),
        ]
        let fallbackAccent = SIMD3<Float>(0.0, Float(0x7A) / 255.0, 1.0)

        for entry in bundledThemes {
            let theme = ThemeColors()
            theme.applySlots([
                (ColorRole.focus.rawValue, UInt8((entry.focus >> 16) & 0xFF), UInt8((entry.focus >> 8) & 0xFF), UInt8(entry.focus & 0xFF)),
                (ColorRole.surface.rawValue, UInt8((entry.surface >> 16) & 0xFF), UInt8((entry.surface >> 8) & 0xFF), UInt8(entry.surface & 0xFF)),
            ])
            let resolved = CoreTextMetalRenderer.inlineObjectCursorColors(
                themeColors: theme, fallbackCursorColor: fallbackAccent, surfaceRGB: entry.surface
            )
            #expect(resolved.fillRGB == entry.focus, "\(entry.name) cursor capsule must fill with theme .focus")
            #expect(resolved.inkRGB == entry.expectedInk, "\(entry.name) cursor capsule must pick contrasting ink")
            let contrast = ThemeColors.contrastRatio(resolved.inkRGB, resolved.fillRGB)
            #expect(contrast >= 4.5, "\(entry.name) cursor capsule contrast \(contrast) must be >= 4.5:1 WCAG AA")
        }

        // Fallback when ThemeColors is absent still selects >= 4.5:1 ink against the fallback cursor color.
        let fallback = CoreTextMetalRenderer.inlineObjectCursorColors(
            themeColors: nil, fallbackCursorColor: fallbackAccent, surfaceRGB: 0x303446
        )
        #expect(fallback.fillRGB == 0x007AFF)
        #expect(ThemeColors.contrastRatio(fallback.inkRGB, fallback.fillRGB) >= 4.5)
    }

    @Test("locked file mention inline object uses wire kind 3, preserves bracketed paths, hits remove on icon only, never drags, and exposes Remove accessibility action")
    func fileMentionInlineObject() {
        #expect(GUIInlineObject.Kind.file.rawValue == 3)

        let normal = CoreTextMetalRenderer.inlineObjectCaption("󰈔  lib/minga/buffer/author.ex", stripBrackets: false)
        #expect(normal.text == "lib/minga/buffer/author.ex")

        let bracketed = CoreTextMetalRenderer.inlineObjectCaption("󰈔  app/pages/[id].tsx", stripBrackets: false)
        #expect(bracketed.text == "app/pages/[id].tsx")

        let rect = CGRect(x: 20, y: 10, width: 160, height: 18)
        let iconRect = CGRect(x: 22, y: 10, width: 18, height: 18)
        let edge = EditorTextTarget(windowID: 65534, presentationID: 1, rowIndex: 0, rowID: 1, utf16Offset: 0)
        let obj = PresentedEditorGeometry.InlineObject(
            windowID: 65534, objectID: 0x20001, kind: .file, rect: rect, iconRect: iconRect,
            start: edge, end: edge, label: "󰈔  lib/minga/buffer/author.ex",
            accessibilityLabel: "File mention: lib/minga/buffer/author.ex"
        )
        #expect(obj.part(at: CGPoint(x: 30, y: 18)) == .remove)
        #expect(obj.part(at: CGPoint(x: 100, y: 18)) == .body)
        #expect(obj.part(at: CGPoint(x: 5, y: 18)) == nil)

        var filePress = EditorInlineObjectState.Press(object: obj, part: .remove, origin: CGPoint(x: 30, y: 18))
        let fileDragging = filePress.advanceDrag(to: CGPoint(x: 80, y: 18), threshold: Spacing.xs)
        #expect(!fileDragging)
        #expect(!filePress.dragging)

        let imageObj = PresentedEditorGeometry.InlineObject(
            windowID: 65534, objectID: 1, kind: .image, rect: rect, iconRect: iconRect,
            start: edge, end: edge, label: "󰋩 [Image 1]",
            accessibilityLabel: "Image 1"
        )
        var imagePress = EditorInlineObjectState.Press(object: imageObj, part: .remove, origin: CGPoint(x: 30, y: 18))
        let imageDragging = imagePress.advanceDrag(to: CGPoint(x: 80, y: 18), threshold: Spacing.xs)
        #expect(imageDragging)
        #expect(imagePress.dragging)

        let element = EditorInlineObjectAccessibilityElement(objectID: 0x20001, kind: .file) { _ in }
        #expect(element.accessibilityRole() == .button)
        let actionNames = element.accessibilityCustomActions()?.map(\.name) ?? []
        #expect(actionNames == ["Remove"])
    }

    func publishStopTarget(_ target: AgentStopTarget?, to state: AgentChatState, status: AgentStatus = .thinking) {
        state.update(visible: true, status: status, model: "", thinkingLevel: "", prompt: state.prompt, promptLineCount: state.promptLineCount, promptCursorLine: state.promptCursorLine, promptCursorCol: state.promptCursorCol, promptMode: state.promptMode, promptVisibleRows: state.promptVisibleRows, promptCompletion: nil, stopTarget: target)
    }
}
