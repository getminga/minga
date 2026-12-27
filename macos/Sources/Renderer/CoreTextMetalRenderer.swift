/// CoreText-based Metal renderer.
///
/// Renders the editor screen from FrameState metadata + WindowContentRenderer, replacing
/// the cell-grid instanced drawing. Each visible line is a pre-rendered
/// texture composited as a textured quad over background color fills.
///
/// Passes:
/// 1. Background fill: one colored quad per line (using run bg colors)
/// 2. Block cursor background (drawn before text so text shows on top)
/// 3. Line texture blit: one textured quad per line (CoreText-rendered text)
/// 4. Gutter gap fill: colored rect to cover gutter padding gap
/// 5. Gutter separator line
/// 6. Beam/underline cursor overlay (drawn after text)

import MingaUI
import Dispatch
import Metal
import QuartzCore
import AppKit
import os.log
import os.signpost
import MingaProtocol
import MingaRustCore

private let rendererLog = Logger(subsystem: PortLogger.subsystem, category: "Renderer")

/// GPU quad instance for background fills and cursor (must match QuadInstance in CoreTextShaders.metal).
package struct QuadGPU {
    package var position: SIMD2<Float> = .zero
    package var size: SIMD2<Float> = .zero
    package var color: SIMD3<Float> = .zero
    package var alpha: Float = 1.0
    var paint: UInt32 = QuadPaint.solid.rawValue
    var paintOffset: SIMD2<Float> = .zero

    package init() {}
}

// Shared with QuadPaint in CoreTextShaders.metal.
enum QuadPaint: UInt32 {
    case solid, wave, dots, capsule, foldMark
}

/// GPU line instance for texture blitting (must match LineInstance in CoreTextShaders.metal).
package struct LineGPU {
    package var position: SIMD2<Float> = .zero
    package var size: SIMD2<Float> = .zero
    package var uvOrigin: SIMD2<Float> = .zero
    package var uvSize: SIMD2<Float> = SIMD2<Float>(1, 1)
    /// Opacity of the texture; below 1 only while a fold's capsule and count fade.
    package var alpha: Float = 1

    package init() {}
}

/// Uniforms for the CoreText renderer (must match CTUniforms in CoreTextShaders.metal).
struct CTUniformsGPU {
    var viewportSize: SIMD2<Float> = .zero
    var scrollOffset: SIMD2<Float> = .zero
}

/// Per-draw-call parameters for bg/cursor passes (must match BgParams in CoreTextShaders.metal).
struct BgParamsGPU {
    var cornerRadius: Float = 0.0
    var scale: Float = 1.0
}

/// Discardable AppKit composition projected at the caret of its owning Metal pane.
package struct MarkedEditorText {
    let windowID: UInt16
    let text: String
    let selectedRange: NSRange
}

/// Cursor geometry in device pixels for the current render frame.
package struct RenderCursor: Equatable {
    package let x: Float
    package let y: Float
    package let shape: CursorShape
    package let windowId: UInt16?

    package init(x: Float, y: Float, shape: CursorShape, windowId: UInt16? = nil) {
        self.x = x
        self.y = y
        self.shape = shape
        self.windowId = windowId
    }
}

/// One presented editor surface bundled with the bounded row preparation the
/// renderer computed for it in this frame.
///
/// This keeps the complete `PresentedWindowSurface` (content, gutter,
/// pane geometry, indent guides) travelling with its `prepared`/`slice`
/// products through metrics, atlas demand, content, gutter, indent-guide,
/// cursor, and scroll-indicator passes. No pass rejoins per-window state from
/// separate keyed collections after the transaction freeze.
package struct PreparedPresentedSurface {
    package let surface: PresentedWindowSurface
    package let prepared: RenderPreparationResult
    package let slice: RendererRowSlice
    package let residentSemanticSlice: ResidentSemanticSlice?
    package let residentSemanticRows: [PreparedResidentSemanticRow]

    package init(surface: PresentedWindowSurface, prepared: RenderPreparationResult) {
        self.surface = surface
        self.prepared = prepared
        self.slice = RendererSignposts.rowSlice(for: prepared)
        self.residentSemanticSlice = surface.residentSemantics?.slice(prepared.storeSpan)
        self.residentSemanticRows = surface.residentSemantics.map { semantics in
            prepared.commands.map { command in
                PreparedResidentSemanticRow(
                    absoluteRow: command.rowIndex,
                    presentationRow: command.presentationRow,
                    guideLevel: semantics.guideLevel(at: Int(command.rowIndex)),
                    annotations: semantics.annotations(at: Int(command.rowIndex)),
                    diagnostics: semantics.diagnostics(at: Int(command.rowIndex))
                )
            }
        } ?? []
    }

    var content: CommittedWindow { surface.content }
    var renderGutter: CommittedGutter { surface.renderGutter }
    var paneGeometry: GUIPaneGeometry { surface.paneGeometry }
    var indentGuides: IndentGuideData? { surface.residentSemantics == nil ? surface.indentGuides : nil }
    var windowId: UInt16 { surface.windowId }
}

package struct PreparedResidentSemanticRow: Sendable {
    package let absoluteRow: UInt32
    package let presentationRow: Int
    package let guideLevel: UInt16?
    package let annotations: [GUIResidentAnnotation]
    package let diagnostics: [GUIResidentDiagnostic]
}


/// Default background clear color (dark gray matching the default bg).
/// Linear equivalents of sRGB (0.12, 0.12, 0.14).
private let ctBgClearColorDefault = MTLClearColor(red: 0.01298, green: 0.01298, blue: 0.01681, alpha: 1.0)

package struct NativeActiveResourceSnapshot: Equatable {
    package let atlas: ObjectIdentifier?
    package let allocator: SlotAllocator?
    package let texture: ObjectIdentifier?
    package let windowRenderer: ObjectIdentifier?
    package let rasterizer: ObjectIdentifier?
    package let lineBuffer: ObjectIdentifier?
    package let quadBuffers: [ObjectIdentifier]
    package let completedGeneration: UInt64
}

/// Renders the editor using CoreText line textures instead of cell-grid instanced drawing.
///
/// `@MainActor` because it accesses `FontManager` (main-actor-isolated)
/// in the render path, and all callers are on the main thread already.
@MainActor
package final class CoreTextMetalRenderer {
    /// Left margin before the gutter (breathing room from the window edge).
    package static let gutterLeftMarginPt: CGFloat = 6.0
    /// Right gap between gutter and content (separator breathing room).
    package static let gutterRightGapPt: CGFloat = 14.0
    /// Total gutter pixel padding in points (left margin + right separator gap).
    /// Subtracted from the view width when computing cols for the BEAM so
    /// `content_w` accurately reflects the visible content area.
    package static let gutterPixelPaddingPt: CGFloat = gutterLeftMarginPt + gutterRightGapPt

    package let device: MTLDevice
    package let commandQueue: MTLCommandQueue
    private let resourcePolicy: NativeRendererLimits
    private let factories: NativeRenderFactories
    private var presentationGeneration = NativePresentationGeneration()
    /// Advances whenever font/scale-dependent renderer resources are rebuilt.
    private var configurationEpoch: UInt64 = 0
    /// Most recent renderer-local presentation failure. Semantic publication is unaffected.
    package private(set) var lastNativePresentationFailure: NativePresentationFailure?
    /// Domain-frame presentation telemetry owned by the GUI state.
    package weak var presentationMetrics: GUIFramePresentationMetrics?
    /// Correctness callback for an exact committed frame that failed before the Metal completion boundary.
    package var onNativePresentationFailure: ((GUICommittedFrame, NativeOperationResult.Outcome) -> Void)?
    /// Notifies the view asynchronously when saturation clears and a deferred redraw may retry.
    package var onPresentationCapacityAvailable: (@MainActor () -> Void)?
    /// Number of nonblocking submissions deferred because all native slots were occupied.
    package private(set) var capacityDeferralCount = 0
    /// Number of completed candidates set aside because the drawable limit was reached.
    package private(set) var drawableDeferralCount = 0
    /// Drawables taken from the provider whose copy has not reached `present()` yet.
    package private(set) var unpresentedDrawableCount = 0
    /// Generation of the last GPU-completed presentation whose candidate resources were promoted.
    package private(set) var lastCompletedPresentationGeneration: UInt64 = 0
    private var lastDisplayedInteractionGeneration: UInt64 = 0
    /// The rows each window drew last, so a draw that shows the same committed rows reads nothing from the core. It only memoizes what preparation computes from a committed window, so a draw that fails after preparing leaves nothing stale in it.
    private var preparedRowCaches: [UInt16: PreparedRowCache] = [:]
    let bgPipeline: MTLRenderPipelineState
    let linePipeline: MTLRenderPipelineState

    /// Dynamic clear color, updated when the theme's default bg changes.
    private var clearColor: MTLClearColor
    /// Cached defaultBg value to detect changes.
    private var cachedDefaultBg: UInt32 = 0

    /// Cursor color derived from the system accent color (sRGB components).
    /// Updated when the system appearance changes (user picks a new accent
    /// in System Settings). Note: these are sRGB values, not linear. The
    /// `.bgra8Unorm_srgb` framebuffer handles the sRGB→linear conversion
    /// for blending, so passing sRGB here is correct for visual accuracy.
    package private(set) var cursorColor: SIMD3<Float>

    /// Whether the cursor is currently gliding toward a new renderer-side target.
    package internal(set) var cursorAnimating: Bool = false

    /// Incremented each time a new cursor animation starts so the view can keep blink visible during movement.
    package internal(set) var cursorAnimationGeneration: UInt64 = 0

    /// Effective cursor animation setting after combining user config and Reduce Motion.
    package internal(set) var cursorAnimateEnabled: Bool = true

    /// User-configured cursor animation preference received from the BEAM.
    var cursorAnimateConfigEnabled: Bool = true

    /// System accessibility Reduce Motion state, which always disables cursor animation.
    var cursorAnimationReduceMotionDisabled: Bool = false

    var hasCursorAnimationPosition: Bool = false
    var currentCursorX: Float = 0
    var currentCursorY: Float = 0
    var startCursorX: Float = 0
    var startCursorY: Float = 0
    var targetCursorX: Float = 0
    var cursorAnimationScrollX: Float = 0
    var targetCursorY: Float = 0
    var targetCursorShape: CursorShape = .block
    var targetCursorWindowId: UInt16?
    var cursorAnimationStartTime: CFTimeInterval = 0
    let cursorAnimationDuration: CFTimeInterval = 0.035

    /// Scroll indicator opacity (0.0 = hidden, 1.0 = fully visible).
    /// Set by EditorNSView based on scroll activity and fade timer.
    package var scrollIndicatorAlpha: Float = 0.0

    /// The last placed overview. Placing reads the resident store once per mark, so it is redone only when its key changes.
    var overviewPlacement: (key: EditorScrollTrack.OverviewPlacementKey, marks: [EditorScrollTrack.OverviewMark])?

    /// Notification observer for system color changes. Stored so we can
    /// remove it in deinit if needed (though the renderer lives for the
    /// app's entire lifetime in practice).
    private var colorChangeObserver: NSObjectProtocol?

    /// System selection color from NSColor.selectedTextBackgroundColor.
    /// Used as fallback when no theme override is set. Computed once at
    /// class load time (macOS caches the system color).
    static let systemSelectionColor: SIMD3<Float> = {
        let nsColor = NSColor.selectedTextBackgroundColor.usingColorSpace(.sRGB)
            ?? NSColor.selectedTextBackgroundColor
        return SIMD3<Float>(
            Float(nsColor.redComponent),
            Float(nsColor.greenComponent),
            Float(nsColor.blueComponent)
        )
    }()

    /// Current theme colors reference, set at the start of each render call.
    /// Used by helper methods (appendSelectionQuads, etc.) to read theme-driven
    /// colors without threading the parameter through every call.
    var currentThemeColors: ThemeColors?
    /// In-memory content-addressed image thumbnail cache shared with SwiftUI chrome (#5298, #5299).
    package var assetThumbnailCache: AssetThumbnailCache?

    package init?(device: MTLDevice? = MTLCreateSystemDefaultDevice(),
                  resourcePolicy: NativeRendererLimits = .default,
                  factories: NativeRenderFactories = .production) {
        guard let device else { return nil }
        self.device = device
        self.resourcePolicy = resourcePolicy
        self.factories = factories
        guard let queue = device.makeCommandQueue() else { return nil }
        self.commandQueue = queue
        self.clearColor = ctBgClearColorDefault

        // Read the system accent color for the cursor.
        self.cursorColor = CoreTextMetalRenderer.readAccentColor()

        // Load the compiled Metal shader library through the renderer-owned
        // resource seam. Production preserves the app/executable lookup.
        guard let library = factories.makeLibrary(device) else {
            PortLogger.report(.error, "Failed to load Metal library", to: rendererLog)
            return nil
        }

        // Background fill pipeline (also used for cursor overlay).
        let bgDesc = MTLRenderPipelineDescriptor()
        bgDesc.vertexFunction = library.makeFunction(name: "ct_bg_vertex")
        bgDesc.fragmentFunction = library.makeFunction(name: "ct_bg_fragment")
        bgDesc.colorAttachments[0].pixelFormat = .bgra8Unorm_srgb
        // Premultiplied alpha blending for cursor overlay transparency.
        bgDesc.colorAttachments[0].isBlendingEnabled = true
        bgDesc.colorAttachments[0].sourceRGBBlendFactor = .one
        bgDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        bgDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
        bgDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha

        // Line texture blit pipeline.
        let lineDesc = MTLRenderPipelineDescriptor()
        lineDesc.vertexFunction = library.makeFunction(name: "ct_line_vertex")
        lineDesc.fragmentFunction = library.makeFunction(name: "ct_line_fragment")
        lineDesc.colorAttachments[0].pixelFormat = .bgra8Unorm_srgb
        lineDesc.colorAttachments[0].isBlendingEnabled = true
        lineDesc.colorAttachments[0].sourceRGBBlendFactor = .one
        lineDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        lineDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
        lineDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha

        // Try loading cached pipeline states first, fall back to runtime compilation.
        let pipelineStart = CFAbsoluteTimeGetCurrent()

        if let cached = PipelineCache.loadCachedPipelines(
            device: device, library: library,
            bgDescriptor: bgDesc, lineDescriptor: lineDesc
        ) {
            self.bgPipeline = cached.bg
            self.linePipeline = cached.line
            let elapsed = (CFAbsoluteTimeGetCurrent() - pipelineStart) * 1000
            PortLogger.report(.info, "Metal pipelines loaded from cache in \(String(format: "%.1f", elapsed))ms", to: rendererLog)
        } else {
            do {
                self.bgPipeline = try device.makeRenderPipelineState(descriptor: bgDesc)
                self.linePipeline = try device.makeRenderPipelineState(descriptor: lineDesc)
                let elapsed = (CFAbsoluteTimeGetCurrent() - pipelineStart) * 1000
                PortLogger.report(.info, "Metal pipelines compiled from shaders in \(String(format: "%.1f", elapsed))ms", to: rendererLog)

                // Cache the compiled pipelines for next launch.
                PipelineCache.savePipelineCache(
                    device: device, library: library,
                    bgDescriptor: bgDesc, lineDescriptor: lineDesc
                )
            } catch {
                PortLogger.report(.error, "Failed to create CoreText Metal pipeline", to: rendererLog, privateDetail: error.localizedDescription)
                return nil
            }
        }

        // Watch for system accent color changes so the cursor color stays
        // in sync with System Settings.
        colorChangeObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("AppleColorPreferencesChangedNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.cursorColor = CoreTextMetalRenderer.readAccentColor()
            }
        }
    }

    /// Read `NSColor.controlAccentColor` as an sRGB SIMD3 for Metal.
    ///
    /// Returns sRGB components (not linear). This is correct because the
    /// `.bgra8Unorm_srgb` framebuffer applies sRGB↔linear conversion
    /// during blending, so sRGB input produces accurate output.
    package static func readAccentColor() -> SIMD3<Float> {
        guard let rgb = NSColor.controlAccentColor.usingColorSpace(.sRGB) else {
            return SIMD3<Float>(0.8, 0.8, 0.8)
        }
        return SIMD3<Float>(Float(rgb.redComponent),
                            Float(rgb.greenComponent),
                            Float(rgb.blueComponent))
    }

    /// Semantic window content renderer (from 0x80 opcode).
    private(set) var windowContentRenderer: WindowContentRenderer?

    /// Set up the line renderer. Called once the FontManager is available.
    /// Shared pooled bitmap rasterizer for both line renderers.
    private var bitmapRasterizer: BitmapRasterizer?

    /// Line texture atlas for batched instanced drawing.
    package private(set) var atlas: LineTextureAtlas?

    /// Per-frame render metrics emitted through os_signpost.
    var frameMetrics = FrameMetrics()
    /// Last immutable content value whose staging counters were reported.
    /// Last successfully presented full-refresh value invalidated in each window's atlas namespace.
    private var atlasFullRefreshIdentities: [UInt16: UUID] = [:]

    /// Metal buffer most recently promoted for line GPU instances (one instanced draw call).
    private var instanceBuffer: MTLBuffer?
    private var maxInstanceSlots: Int = 0

    /// Number of renderer-owned reusable slots, matching the maximum allowed native generations in flight.
    package static let nativeFrameSlotCount = LineTextureAtlas.textureGenerationCount

    /// Drawable pool size for the editor's CAMetalLayer, which EditorNSView applies.
    package static let maximumDrawableCount = 3
    /// Most drawables the renderer holds before presenting them. One pool drawable is usually on screen, and a
    /// held drawable can only be presented once its copy's completion reaches the main actor. Taking one more
    /// than this would let `nextDrawable()` block the main actor on a drawable only the main actor can free.
    package static let unpresentedDrawableLimit = maximumDrawableCount - 1
    private static let quadBufferFrameCount = nativeFrameSlotCount

    /// Reusable line-instance buffers, one per native frame slot. Slots grow on demand and are reused after warm-up.
    private var lineBufferSlots: [MTLBuffer?] = Array(repeating: nil, count: CoreTextMetalRenderer.nativeFrameSlotCount)
    private var lineBufferSlotBytes: [Int] = Array(repeating: 0, count: CoreTextMetalRenderer.nativeFrameSlotCount)

    /// Reusable offscreen render targets, one per native frame slot. Slots grow on size changes and are reused after warm-up.
    private var renderTargetSlots: [MTLTexture?] = Array(repeating: nil, count: CoreTextMetalRenderer.nativeFrameSlotCount)
    private var renderTargetSlotSizes: [(width: Int, height: Int)] = Array(repeating: (0, 0), count: CoreTextMetalRenderer.nativeFrameSlotCount)

    /// Triple-buffered quad instance buffers for bg/overlay/diagnostic passes.
    ///
    /// `setVertexBytes` silently truncates above Metal's 4 KB inline limit, so
    /// multi-window splits plus overlays could exceed it and drop quads without
    /// any error. These reusable buffers replace that path. One buffer per
    /// in-flight frame (rotated each frame) avoids CPU/GPU contention: the CPU
    /// writes the next frame's buffer while the GPU reads the previous one.
    private var quadBuffers: [MTLBuffer] = []

    /// Reusable quad buffer sets, one set per native frame slot. Each slot owns the buffers needed for all in-flight-safe uploads for that generation.
    private var quadBufferSlots: [[MTLBuffer]] = Array(repeating: [], count: CoreTextMetalRenderer.nativeFrameSlotCount)
    private var quadBufferSlotBytes: [Int] = Array(repeating: 0, count: CoreTextMetalRenderer.nativeFrameSlotCount)

    /// Capacity (in quads) of each entry in `quadBuffers`. Grows on demand.
    private var quadBufferCapacity: Int = 0

    /// Alignment for per-pass offsets into a quad buffer. 256 bytes satisfies
    /// `setVertexBuffer(offset:)` constant-address-space alignment on all macOS GPUs.
    static let quadBufferOffsetAlignment = 256

    /// Set up the window content renderer and texture atlas. Called once the FontManager is available.
    package func setupRenderers(fontManager: FontManager) {
        configurationEpoch &+= 1
        let rasterizer = factories.makeRasterizer()
        self.bitmapRasterizer = rasterizer
        self.windowContentRenderer = WindowContentRenderer(
            device: device, fontManager: fontManager, rasterizer: rasterizer,
            resourcePolicy: resourcePolicy, makeTexture: factories.makeTexture
        )

        let linePixelHeight = Int(ceil(CGFloat(fontManager.cellHeight) * fontManager.scale))
        self.atlas = LineTextureAtlas(device: device, slotHeight: linePixelHeight,
                                      policy: resourcePolicy, makeTexture: factories.makeTexture,
                                      observeTextureCopy: factories.observeAtlasCopy)
    }

    /// Render the editor from one complete committed snapshot.
    ///
    /// Buffer windows with semantic content are rendered via their already-paired snapshot surfaces. The renderer must not accept independently read `FrameState` and window-content dictionaries from production call sites.
    ///
    /// `onPresentationFailed` reports a refused asynchronous presentation after its credits
    /// and text lease have been released. Immediate refusals use the return value instead.
    @discardableResult
    package func render(snapshot: CommittedEditorSnapshot, fontManager: FontManager,
                cursorBlinkVisible: Bool = true,
                isMouseInGutter: Bool = false,
                gutterHoverWindowId: UInt16? = nil,
                gutterHoverRowIndex: Int? = nil,
                drawableProvider: @escaping @MainActor () -> CAMetalDrawable?, viewportSize: CGSize,
                contentScale: Float, scrollOffset: SIMD2<Float> = .zero,
                presentationWindowId: UInt16? = nil,
                foldMotion: FoldMotionFrame? = nil,
                foldCapsuleHoverPoint: CGPoint? = nil,
                inlineObjectHover: InlineObjectHover? = nil,
                inlineObjectOpacity: [UInt32: Float] = [:],
                promptPlacement: AgentPromptPlacement? = nil,
                markedText: MarkedEditorText? = nil,
                presentationInputSeq: UInt32 = 0,
                latencyRecorder: LatencyRecorder? = nil,
                connectionID: UInt64 = 0,
                isPresentationCurrent: @escaping @MainActor () -> Bool = { true },
                onPresentationFailed: @escaping @MainActor () -> Void = {},
                onAttemptFinished: @escaping @MainActor () -> Void = {},
                onPresented: @escaping @MainActor (CommittedEditorSnapshot) -> Void = { _ in },
                onInteractionPresented: @escaping @MainActor (CommittedEditorSnapshot, PresentedTextLayout, PresentedEditorGeometry) -> Void = { _, _, _ in }) -> NativeRenderSubmissionOutcome {
        guard let reservation = presentationGeneration.issue(slotCount: Self.nativeFrameSlotCount) else {
            capacityDeferralCount += 1
            os_signpost(.event, log: renderLog, name: "NativeSlotMiss",
                        "input=%{public}u pending_redraw_count=1", presentationInputSeq)
            onAttemptFinished()
            return .deferredCapacity
        }
        let generation = reservation.generation
        let nativeFrameSlot = reservation.slot
        var submitted = false
        defer {
            if !submitted {
                releasePresentationResources(generation)
                onAttemptFinished()
            }
        }

        let frameState = snapshot.frameState
        let metadata = snapshot.metadata
        let themeColors = snapshot.themeColors
        // Keep every ordinary pane in the draw. The prompt has no native
        // pixels until the conversation mounts its aperture.
        let prompt = promptPlacement == nil ? nil : snapshot.surfaces.first { $0.windowId == 65534 }
        let surfaces = snapshot.surfaces.filter { surface in
            surface.review == nil && (promptPlacement != nil || surface.windowId != 65534)
        }
        let presentationFrame = GUICommittedFrame(connectionID: connectionID, generation: snapshot.generation, frameSeq: snapshot.frameSeq)
        let presentedSnapshot = snapshot
        let renderSignpostID = OSSignpostID(log: renderLog)
        os_signpost(.begin, log: renderLog, name: "Frame", signpostID: renderSignpostID)
#if MINGA_VISIBLE_RESPONSE
        VisibleTrace.draw(snapshot, attempt: generation, offset: scrollOffset.y)
#endif
        defer {
            os_signpost(.end, log: renderLog, name: "Frame", signpostID: renderSignpostID,
                        "buffer_rows_rasterized=%{public}d buffer_rows_reused=%{public}d other_textures_rasterized=%{public}d other_textures_reused=%{public}d texture_uploads=%{public}d texture_upload_bytes=%{public}d atlas_new_keys=%{public}d atlas_hash_changes=%{public}d atlas_evictions=%{public}d editor_rows_visited=%{public}d decorations_visited=%{public}d",
                        frameMetrics.bufferRowsRasterized, frameMetrics.bufferRowsReused,
                        frameMetrics.otherTexturesRasterized, frameMetrics.otherTexturesReused,
                        frameMetrics.textureUploads, frameMetrics.textureUploadBytes,
                        frameMetrics.atlasNewKeys, frameMetrics.atlasHashChanges, frameMetrics.atlasEvictions,
                        frameMetrics.editorRowsVisited, frameMetrics.decorationsVisited)
        }

        // The window that owns the current presentation scroll offset. During a live gesture this
        // is the gesture target; during a settle / spring-back / discrete ease the gesture target
        // is already nil, so the view resolves this from the settle/elastic window instead. The
        // gate below is unchanged: the offset applies only to this one pane.
        let scrollTargetWindowId = presentationWindowId

        frameMetrics.reset()
        // Store theme colors reference for helper methods.
        self.currentThemeColors = themeColors

        let cellW = Float(fontManager.cellWidth)
        let cellH = Float(fontManager.cellHeight)
        let scale = contentScale
        // Display cell height includes line spacing. Use for all row Y positioning
        // and quad heights. The original cellH is used for text texture sizing only.
        let displayCellH = cellH * frameState.lineSpacing
        // Source rows and their line numbers rasterize at the same font height and center that ink in the same row pitch.
        let textYOffset = (displayCellH - cellH) * scale * 0.5
        let smoothScrollOffsetPx = SIMD2<Float>(scrollOffset.x * scale, scrollOffset.y * scale)

        // Gutter spacing is also needed to derive the exact clipped command
        // viewport. Prepare each resident window once, then reuse that result
        // for metrics, atlas demand, gutters, and CoreText rendering.
        let hasGutterChrome = metadata.gutterCol > 0 || surfaces.contains(where: \.hasGutterChrome)
        let promptTransform = promptPlacement.flatMap { placement in
            prompt.map {
                AgentPromptPresentationTransform(
                    placement: placement, surface: $0,
                    cellWidth: CGFloat(cellW), rowPitch: CGFloat(displayCellH)
                )
            }
        }
        let sourceClipExtentPx = viewportSize
        let activeSurface = prompt?.content.cursorVisible == true ? prompt : snapshot.activeSurface
        let gutterLeftMarginPt: Float = hasGutterChrome ? round(Float(Self.gutterLeftMarginPt) * scale) / scale : 0
        let gutterLeftMarginPx = gutterLeftMarginPt * scale
        let gutterPaddingPt: Float = hasGutterChrome ? round(Float(Self.gutterRightGapPt) * scale) / scale : 0
        let gutterPaddingPx = gutterPaddingPt * scale

        // Each surface stays whole: its content, gutter, pane geometry, and
        // indent guides ride alongside the bounded preparation/slice this frame
        // computed for it. Every downstream pass reads this ordered array; no
        // per-window state is rejoined from a separate keyed collection.
        var preparedSurfaces: [PreparedPresentedSurface] = []
        preparedSurfaces.reserveCapacity(surfaces.count)
        // Local grid columns can change before the BEAM's resize echo. Find the edge in the committed layout instead.
        var rightmostClipColumn = 0
        for committedSurface in surfaces {
            let clip = committedSurface.paneGeometry.clipRect
            if committedSurface.windowId != 65_534 {
                rightmostClipColumn = max(rightmostClipColumn, Int(clip.col) + Int(clip.width))
            }
            let surface = Self.presentedSurface(committedSurface, foldMotion: foldMotion)
            let content = surface.content
            let gutter = surface.renderGutter
            // A fold in motion may pull up to its shown rows' count from below the viewport.
            let fallbackRows = Int(surface.paneGeometry.textRect.height)
                + (foldMotion?.windowId == surface.windowId ? foldMotion?.bodyRows ?? 0 : 0)
            let contentCols = CoreTextMetalRenderer.visibleTextCols(
                geometry: surface.paneGeometry,
                gutter: gutter,
                frameCols: frameState.cols,
                cellW: cellW,
                scale: scale,
                gutterLeftMarginPx: gutterLeftMarginPx,
                gutterPaddingPx: gutterPaddingPx
            )
            let localOffset = Self.presentationScrollOffset(
                scrollLeft: content.scrollLeft,
                scrollOffsetPx: Self.smoothScrollOffset(for: content.windowId, targetWindowId: scrollTargetWindowId, scrollOffsetPx: smoothScrollOffsetPx)
            )
            // Slice around the locally presented left edge, not the lagging committed anchor.
            let clipLeft = max(Int(content.scrollLeft) + Int(floor(localOffset.x / (cellW * scale))) - 1, 0)
            // A moving fold's tail slides left by up to `foldTailReachCols`, so every row keeps that many more columns than the
            // pane shows. It applies at rest too: the closed header's texture is cached by its identity, so the frame before a
            // fold opens must already hold the ink the slide brings into view.
            // The proportional macOS composer wraps by measured decipoints, not monospace
            // columns, so never slice its rows by `contentCols` (which also subtracts other
            // panes' gutter margins). `promptTransform.clip` performs the exact visual clip.
            let isPrompt = content.windowId == 65_534
            let prepared = RenderRowPreparation.prepare(
                window: content,
                fallbackVisibleRows: fallbackRows,
                overscanRows: RendererSignposts.configuredOverscanRows,
                localOffsetRows: Double(localOffset.y / (displayCellH * scale)),
                scrollLeft: isPrompt ? 0 : clipLeft,
                viewportCols: isPrompt ? Int(UInt16.max) : contentCols + 2 + Self.foldTailReachCols,
                cache: &preparedRowCaches[content.windowId, default: PreparedRowCache()]
            )
            let preparedSurface = PreparedPresentedSurface(surface: surface, prepared: prepared)
            preparedSurfaces.append(preparedSurface)
            // This is the sole production resident traversal counter update.
            RendererSignposts.recordVisibleSlice(preparedSurface.slice, in: &frameMetrics)
            frameMetrics.decorationsVisited += prepared.decorationsVisited
        }
        // A window this draw did not show lets go of its rows and the snapshots they borrow from.
        if preparedRowCaches.count > preparedSurfaces.count {
            let drawn = Set(preparedSurfaces.map(\.windowId))
            preparedRowCaches = preparedRowCaches.filter { drawn.contains($0.key) }
        }

        // Every attempt receives a private logical generation, including reuse-only
        // frames. Allocator/cache writes are value copies and atlas writes COW the
        // texture, so no preparation failure can mutate active resources.
        guard let activeAtlas = self.atlas,
              let activeWindowRenderer = self.windowContentRenderer else {
            recordNativeFailure(NativePresentationFailure(
                phase: .atlas, dimension: .texture,
                frameSequence: presentationInputSeq, reason: .unavailable
            ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        }
        let candidateConfigurationEpoch = configurationEpoch
        let candidateRasterizer = factories.makeRasterizer()
        let candidateWindowRenderer = activeWindowRenderer.makeCandidate(rasterizer: candidateRasterizer)
        let candidateAtlas = activeAtlas.makeCandidate(texturePoolSlot: nativeFrameSlot)
        factories.observeCandidateObjects(3)
        // A fold in motion may also draw the closed header row its committed content no longer holds.
        let neededSlots = Self.atlasSlotDemand(preparedSurfaces: preparedSurfaces)
            + (foldMotion == nil ? 0 : 1) + (markedText == nil ? 0 : 1)
        let atlasPixelWidth = Int(ceil(CGFloat(frameState.cols) * CGFloat(cellW) * CGFloat(scale)))
        switch candidateAtlas.ensureCapacity(maxSlots: neededSlots, width: atlasPixelWidth,
                                             spareSlots: max(Int(frameState.rows), 32), frameSequence: presentationInputSeq) {
        case .success:
            break
        case .failure(let failure):
            recordNativeFailure(failure, latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        }

        // Local shadowing guarantees all preparation below targets only candidates.
        let atlas: LineTextureAtlas? = candidateAtlas
        let windowContentRenderer: WindowContentRenderer? = candidateWindowRenderer
        candidateWindowRenderer.beginFrame()
        candidateWindowRenderer.updateViewportWidth(cols: frameState.cols)
        if let tc = themeColors { candidateWindowRenderer.defaultFgRGB = tc.editorFgRGB }
        candidateAtlas.beginFrame()
        defer { candidateAtlas.finishFrame() }
        let presentedWindowIDs = Set(surfaces.map(\.windowId))
        var candidateFullRefreshIdentities = atlasFullRefreshIdentities.filter {
            presentedWindowIDs.contains($0.key)
        }
        Self.invalidateFullRefreshWindows(
            in: candidateAtlas,
            surfaces: surfaces,
            lastIdentities: &candidateFullRefreshIdentities
        )

        // Default background color.
        let defaultBg = frameState.defaultBg != 0
            ? colorFromU24(frameState.defaultBg, default: SIMD3<Float>(0.12, 0.12, 0.14))
            : SIMD3<Float>(0.12, 0.12, 0.14)

        // Update clear color dynamically when the theme's default bg changes.
        if frameState.defaultBg != cachedDefaultBg {
            cachedDefaultBg = frameState.defaultBg
            if frameState.defaultBg != 0 {
                // Convert sRGB [0,1] to linear for MTLClearColor.
                let r = Double(defaultBg.x)
                let g = Double(defaultBg.y)
                let b = Double(defaultBg.z)
                func srgbToLinear(_ c: Double) -> Double {
                    c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
                }
                clearColor = MTLClearColor(red: srgbToLinear(r), green: srgbToLinear(g), blue: srgbToLinear(b), alpha: 1.0)
            } else {
                clearColor = ctBgClearColorDefault
            }
        }

        var resolvedCursor = CoreTextMetalRenderer.resolveCursor(
            preparedSurfaces: preparedSurfaces,
            activeWindowId: activeSurface?.windowId,
            cellW: cellW,
            displayCellH: displayCellH,
            scale: scale,
            gutterLeftMarginPx: gutterLeftMarginPx,
            gutterPaddingPx: gutterPaddingPx,
            metadata: metadata,
            frameCols: frameState.cols,
            frameRows: frameState.rows,
            viewportSizePx: sourceClipExtentPx
        )
        // The resolved cursor is its committed place; while a fold moves its window the draw passes move it with its row by this many pixels.
        var cursorFoldShiftPx: Float = 0
        // A cursor on a fold row in motion shows only inside the fold's open part, like its row; this is that edge, before the presentation offset.
        var cursorFoldClipBottomPx: Float = .infinity
        if let cursor = resolvedCursor, let motion = foldMotion, cursor.windowId == motion.windowId,
           let shift = Self.cursorFoldShift(preparedSurfaces: preparedSurfaces, motion: motion, pitchPx: displayCellH * scale) {
            resolvedCursor = RenderCursor(x: cursor.x, y: cursor.y + shift.toCommitted, shape: cursor.shape, windowId: cursor.windowId)
            cursorFoldShiftPx = shift.drawn
            if let gapBelow = shift.gapBelowRowPx { cursorFoldClipBottomPx = cursor.y + gapBelow }
        }
        var textPanes: [PresentedTextLayout.Pane] = []

        // Build background quads and line texture instances.
        var bgQuads: [QuadGPU] = []
        var lineInstances: [LineGPU] = []
        var gutterMarkInstances: [LineGPU] = []
        var gutterMarkQuads: [QuadGPU] = []
        var ribbonMarks: [PresentedEditorGeometry.RibbonMark] = []

        // Semantic window content rendering (from 0x80 opcode).
        // Buffer windows with semantic content rendered via WindowContentRenderer;
        // their line textures come from WindowContentRenderer instead.
        // Selection, search, and diagnostic overlays are drawn as Metal quads.
        var semanticOverlayQuads: [QuadGPU] = []
        // A closed fold's capsule draws after the cursor line and the selection, so neither hides it.
        var foldCapsuleQuads: [QuadGPU] = []
        var foldSummaries: [PresentedEditorGeometry.FoldSummary] = []
        var mingaCursors: [PresentedEditorGeometry.MingaCursor] = []
        var foldCapsuleRects: [CGRect] = []
        var textMarkQuads: [QuadGPU] = []
        // Inline object capsules (the composer's image markers) draw with the fold capsules, over the selection and under the text.
        var inlineObjectQuads: [QuadGPU] = []
        var inlineObjects: [PresentedEditorGeometry.InlineObject] = []
        // A block cursor on an inline object fills its capsule instead of drawing its one-cell block.
        var blockCursorFillsObject = false

        if let wcr = windowContentRenderer {
            for preparedSurface in preparedSurfaces {
                let surface = preparedSurface.surface
                let transform = surface.windowId == 65534 ? promptTransform : nil
                let renderingPrompt = transform != nil
                let sourceClipExtentPx = transform.map {
                    CGSize(width: $0.sourceClip.maxX * CGFloat(scale), height: $0.sourceClip.maxY * CGFloat(scale))
                } ?? viewportSize
                let gutterLeftMarginPx = renderingPrompt ? 0 : gutterLeftMarginPx
                let gutterPaddingPx = renderingPrompt ? 0 : gutterPaddingPx
                let bgStart = bgQuads.count
                let lineStart = lineInstances.count
                let overlayStart = semanticOverlayQuads.count
                let marksStart = textMarkQuads.count
                let objectQuadStart = inlineObjectQuads.count
                defer {
                    if let transform {
                        for index in bgStart..<bgQuads.count {
                            Self.placePromptQuad(&bgQuads[index], transform: transform, scale: scale)
                        }
                        for index in lineStart..<lineInstances.count {
                            Self.placePromptLine(&lineInstances[index], transform: transform, scale: scale)
                        }
                        for index in overlayStart..<semanticOverlayQuads.count {
                            Self.placePromptQuad(&semanticOverlayQuads[index], transform: transform, scale: scale)
                        }
                        for index in marksStart..<textMarkQuads.count {
                            Self.placePromptQuad(&textMarkQuads[index], transform: transform, scale: scale)
                        }
                        for index in objectQuadStart..<inlineObjectQuads.count {
                            Self.placePromptQuad(&inlineObjectQuads[index], transform: transform, scale: scale)
                        }
                    }
                }
                let content = surface.content
                // A panning pane retains the caret position even when its committed slice hides it.
                let panningCaret = surface.windowId == activeSurface?.windowId && surface.residentSemantics == nil
                    && content.scrollPresentation?.canPanHorizontally == true ? content.accessibilityCursor : nil
                if panningCaret != nil { resolvedCursor = nil }
                let gutter = surface.renderGutter
                let paneGeometry = surface.paneGeometry
                let surfaceBoundsPt = CoreTextMetalRenderer.paneContentBoundsPt(
                    surface: surface,
                    frameCols: frameState.cols,
                    frameRows: frameState.rows,
                    metadata: metadata,
                    cellW: cellW,
                    displayCellH: displayCellH,
                    viewportSizePx: sourceClipExtentPx,
                    scale: scale
                )
                let windowScrollOffsetPx = CoreTextMetalRenderer.smoothScrollOffset(
                    for: content.windowId,
                    targetWindowId: scrollTargetWindowId,
                    scrollOffsetPx: smoothScrollOffsetPx
                )
                let windowRowOffset = Float(surfaceBoundsPt.contentFrame.minY) * scale
                let presentationScrollOffsetPx = CoreTextMetalRenderer.presentationScrollOffset(
                    scrollLeft: content.scrollLeft,
                    scrollOffsetPx: windowScrollOffsetPx
                )
                let scrollableWindowRowOffset = windowRowOffset - presentationScrollOffsetPx.y
                let scrollableWindowColOffset = presentationScrollOffsetPx.x
                // This window's fold in motion, if any: it moves rows below a header and clips the fold's own rows.
                let motion = foldMotion?.windowId == content.windowId ? foldMotion : nil
                let rowPitchPx = displayCellH * scale
                let textCol = Float(paneGeometry.textRect.col)
                let contentColOffset = textCol * cellW * scale + gutterLeftMarginPx + gutterPaddingPx
                let windowBounds = CoreTextMetalRenderer.windowHorizontalBounds(
                    geometry: paneGeometry,
                    gutter: gutter,
                    frameCols: frameState.cols,
                    cellW: cellW,
                    scale: scale,
                    viewportWidth: Float(sourceClipExtentPx.width)
                )
                let textBounds = CoreTextMetalRenderer.textHorizontalBounds(
                    geometry: paneGeometry,
                    gutter: gutter,
                    frameCols: frameState.cols,
                    cellW: cellW,
                    scale: scale,
                    gutterLeftMarginPx: gutterLeftMarginPx,
                    gutterPaddingPx: gutterPaddingPx,
                    viewportWidth: Float(sourceClipExtentPx.width)
                )
                let contentRightPx = transform.map { Float($0.sourceClip.maxX) * scale } ?? (windowBounds.x + windowBounds.width)
                let contentTopPx = Float(surfaceBoundsPt.contentFrame.minY) * scale
                let contentFrameBottomPx = min(Float(surfaceBoundsPt.contentFrame.maxY) * scale, Float(sourceClipExtentPx.height))
                let visibleSlice = preparedSurface.slice
                let overscanBeforeRows = visibleSlice.overscanBeforeRows
                let committedVisibleRows = CoreTextMetalRenderer.committedVisibleRows(
                    paneGeometry: paneGeometry,
                    gutter: gutter,
                    fallback: max(visibleSlice.rows.count - overscanBeforeRows, 0)
                )
                let contentBottomPx = min(contentTopPx + Float(committedVisibleRows) * displayCellH * scale, contentFrameBottomPx)

                // Editor background fill covers only `contentFrame` (starting below any 32 pt split header rail
                // so `editorBg` never bleeds behind the lifted tab's 4 pt top/side corners) and stopping at `splitY`
                // on horizontal splits or extending to the drawable bottom for bottom-edge panes.
                if renderingPrompt, let transform {
                    let clip = transform.sourceClip
                    if clip.width > 0, clip.height > 0 {
                        var bgFill = QuadGPU()
                        bgFill.position = SIMD2<Float>(Float(clip.minX) * scale, Float(clip.minY) * scale)
                        bgFill.size = SIMD2<Float>(Float(clip.width) * scale, Float(clip.height) * scale)
                        bgFill.color = themeColors?.sentRoleColorRGB(.surfaceBar).map { colorFromU24($0, default: defaultBg) } ?? defaultBg
                        bgFill.alpha = 1.0
                        bgQuads.append(bgFill)
                    }
                } else if windowBounds.width > 0, contentFrameBottomPx > contentTopPx {
                    var bgFill = QuadGPU()
                    bgFill.position = SIMD2<Float>(windowBounds.x, contentTopPx)
                    bgFill.size = SIMD2<Float>(windowBounds.width, contentFrameBottomPx - contentTopPx)
                    bgFill.color = defaultBg
                    bgFill.alpha = 1.0
                    bgQuads.append(bgFill)
                }

                let residentCursorline = preparedSurface.residentSemanticSlice?.cursorline
                // A resident cursorline names a store index; a fold may hide it, and then it is not drawn.
                let cursorlineRow: Int? = if let residentCursorline {
                    content.hiddenRows.visibleRank(ofStoreIndex: Int(residentCursorline.row)).map { $0 - visibleSlice.originRank }
                } else {
                    content.cursorline.map { Int($0.row) }
                }
                let cursorlineBG = residentCursorline?.bg ?? content.cursorline?.bg ?? 0
                if let cursorlineRow, cursorlineBG != 0, textBounds.width > 0 {
                    let yPos = CoreTextMetalRenderer.viewportLocalRowY(
                        localRow: cursorlineRow, origin: scrollableWindowRowOffset,
                        cellHeight: displayCellH, scale: scale, motion: motion
                    )
                    let bottom = motion?.clipBottomPx(row: cursorlineRow, originPx: scrollableWindowRowOffset, pitchPx: rowPitchPx, paneBottom: contentBottomPx) ?? contentBottomPx
                    if let clipped = CoreTextMetalRenderer.clipVerticalQuad(y: yPos, height: displayCellH * scale, top: contentTopPx, bottom: bottom) {
                        // Only the outermost pane owns the pixels beyond the fitted grid. Leave splits and prompt clips alone.
                        let clip = paneGeometry.clipRect
                        let reachesViewportEdge = !renderingPrompt && Int(clip.col) + Int(clip.width) == rightmostClipColumn
                        let right = reachesViewportEdge ? Float(sourceClipExtentPx.width) : contentRightPx
                        var clQuad = QuadGPU()
                        clQuad.position = SIMD2<Float>(textBounds.x, clipped.y)
                        clQuad.size = SIMD2<Float>(right - textBounds.x, clipped.height)
                        clQuad.color = colorFromU24(cursorlineBG, default: defaultBg)
                        clQuad.alpha = 1.0
                        bgQuads.append(clQuad)
                    }
                }


                var surfaceBuffers = RenderPassBuffers(
                    bgQuads: bgQuads,
                    lineInstances: lineInstances,
                    gutterMarkInstances: gutterMarkInstances,
                    gutterMarkQuads: gutterMarkQuads,
                    ribbonMarks: ribbonMarks,
                    semanticOverlayQuads: semanticOverlayQuads,
                    foldCapsuleQuads: foldCapsuleQuads,
                    foldSummaries: foldSummaries,
                    mingaCursors: mingaCursors,
                    foldCapsuleRects: foldCapsuleRects,
                    textMarkQuads: textMarkQuads,
                    inlineObjectQuads: inlineObjectQuads,
                    inlineObjects: inlineObjects,
                    textPanes: textPanes,
                    blockCursorFillsObject: blockCursorFillsObject,
                    resolvedCursor: resolvedCursor
                )
                let surfaceCtx = RenderSurfaceDrawContext(
                    wcr: wcr,
                    preparedSurface: preparedSurface,
                    renderingPrompt: renderingPrompt,
                    transform: transform,
                    content: content,
                    panningCaret: panningCaret,
                    gutter: gutter,
                    windowRowOffset: windowRowOffset,
                    scrollableWindowRowOffset: scrollableWindowRowOffset,
                    scrollableWindowColOffset: scrollableWindowColOffset,
                    presentationScrollOffsetPx: presentationScrollOffsetPx,
                    motion: motion,
                    rowPitchPx: rowPitchPx,
                    contentColOffset: contentColOffset,
                    contentRightPx: contentRightPx,
                    contentTopPx: contentTopPx,
                    contentBottomPx: contentBottomPx,
                    visibleSlice: visibleSlice,
                    committedVisibleRows: committedVisibleRows,
                    cellW: cellW,
                    cellH: cellH,
                    displayCellH: displayCellH,
                    scale: scale,
                    textYOffset: textYOffset,
                    defaultBg: defaultBg,
                    frameState: frameState,
                    metadata: metadata,
                    activeSurface: activeSurface,
                    atlas: atlas,
                    cursorBlinkVisible: cursorBlinkVisible,
                    foldCapsuleHoverPoint: foldCapsuleHoverPoint,
                    inlineObjectHover: inlineObjectHover,
                    inlineObjectOpacity: inlineObjectOpacity
                )
                appendSurfaceContentAndOverlays(surfaceCtx, buffers: &surfaceBuffers, metrics: &frameMetrics)
                bgQuads = surfaceBuffers.bgQuads
                lineInstances = surfaceBuffers.lineInstances
                gutterMarkInstances = surfaceBuffers.gutterMarkInstances
                gutterMarkQuads = surfaceBuffers.gutterMarkQuads
                ribbonMarks = surfaceBuffers.ribbonMarks
                semanticOverlayQuads = surfaceBuffers.semanticOverlayQuads
                foldCapsuleQuads = surfaceBuffers.foldCapsuleQuads
                foldSummaries = surfaceBuffers.foldSummaries
                mingaCursors = surfaceBuffers.mingaCursors
                foldCapsuleRects = surfaceBuffers.foldCapsuleRects
                textMarkQuads = surfaceBuffers.textMarkQuads
                inlineObjectQuads = surfaceBuffers.inlineObjectQuads
                inlineObjects = surfaceBuffers.inlineObjects
                textPanes = surfaceBuffers.textPanes
                blockCursorFillsObject = surfaceBuffers.blockCursorFillsObject
                resolvedCursor = surfaceBuffers.resolvedCursor
            }
        }

        // Native gutter rendering from structured data.
        // One presented surface per editor window (split pane); its gutter and
        // slice travel together, so no per-window state is rejoined here.
        for preparedSurface in preparedSurfaces {
            let windowGutter = preparedSurface.renderGutter
            guard windowGutter.lineNumberWidth > 0 || windowGutter.signColWidth > 0 || windowGutter.hasEntries else { continue }
            let slice = preparedSurface.slice
            let surfaceBoundsPt = CoreTextMetalRenderer.paneContentBoundsPt(
                surface: preparedSurface.surface,
                frameCols: frameState.cols,
                frameRows: frameState.rows,
                metadata: metadata,
                cellW: cellW,
                displayCellH: displayCellH,
                viewportSizePx: sourceClipExtentPx,
                scale: scale
            )
            let gutterTopPx = Float(surfaceBoundsPt.contentFrame.minY) * scale
            let gutterFrameBottomPx = min(Float(surfaceBoundsPt.contentFrame.maxY) * scale, Float(sourceClipExtentPx.height))
            let committedVisibleRows = CoreTextMetalRenderer.committedVisibleRows(
                paneGeometry: preparedSurface.surface.paneGeometry,
                gutter: windowGutter,
                fallback: max(slice.rows.count - slice.overscanBeforeRows, 0)
            )
            let gutterBottomPx = min(gutterTopPx + Float(committedVisibleRows) * displayCellH * scale, gutterFrameBottomPx)
            renderGutterEntries(
                gutter: windowGutter,
                authorship: preparedSurface.surface.authorship,
                cellW: cellW, cellH: displayCellH, scale: scale,
                textYOffset: textYOffset,
                contentTopPx: gutterTopPx,
                contentBottomPx: gutterBottomPx,
                frameState: frameState,
                gutterLeftMarginPx: gutterLeftMarginPx,
                gutterPaddingPx: gutterPaddingPx,
                viewportWidthPx: Float(sourceClipExtentPx.width),
                isMouseInGutter: isMouseInGutter,
                gutterHoverWindowId: gutterHoverWindowId,
                gutterHoverRowIndex: gutterHoverRowIndex,
                scrollOffsetY: CoreTextMetalRenderer.smoothScrollOffset(
                    for: windowGutter.windowId,
                    targetWindowId: scrollTargetWindowId,
                    scrollOffsetPx: smoothScrollOffsetPx
                ).y,
                slice: slice,
                window: preparedSurface.surface.content,
                shownCursorLine: preparedSurface.surface.content.shownSourceLine(windowGutter.cursorLine),
                foldMotion: foldMotion?.windowId == windowGutter.windowId ? foldMotion : nil,
                atlas: candidateAtlas,
                windowRenderer: candidateWindowRenderer,
                bgQuads: &bgQuads,
                lineInstances: &lineInstances,
                gutterMarkInstances: &gutterMarkInstances,
                gutterMarkQuads: &gutterMarkQuads,
                ribbonMarks: &ribbonMarks
            )
        }

        if let failure = windowContentRenderer?.nativePresentationFailure ?? candidateAtlas.nativePresentationFailure {
            recordNativeFailure(failure, frameSequence: presentationInputSeq,
                                latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        }

        // Derive one exact aggregate buffer request before command creation. No
        // buffer is replaced or grown while a pass is being encoded.
        let gutterChromeQuads = CoreTextMetalRenderer.gutterChromeQuads(
            frameState: frameState, metadata: metadata, surfaces: surfaces,
            cellW: cellW, cellH: displayCellH, scale: scale,
            gutterLeftMarginPx: gutterLeftMarginPx, gutterPaddingPx: gutterPaddingPx,
            viewportHeight: Float(sourceClipExtentPx.height),
            viewportWidth: Float(sourceClipExtentPx.width),
            defaultBg: defaultBg,
            separatorColor: colorFromU24(frameState.gutterSeparatorColor,
                                         default: SIMD3<Float>(0.3, 0.3, 0.3))
        )
        let guidePassCounts = indentGuideQuadCounts(
            frameState: frameState, metadata: metadata, preparedSurfaces: preparedSurfaces,
            cellW: cellW, displayCellH: displayCellH, scale: scale,
            gutterLeftMarginPx: gutterLeftMarginPx, gutterPaddingPx: gutterPaddingPx,
            viewportSize: sourceClipExtentPx, scrollTargetWindowId: scrollTargetWindowId,
            smoothScrollOffsetPx: smoothScrollOffsetPx, foldMotion: foldMotion
        )
        let quadPassCounts = [bgQuads.count] + guidePassCounts
            + [semanticOverlayQuads.count, foldCapsuleQuads.count, inlineObjectQuads.count, textMarkQuads.count, gutterChromeQuads.count]
            + [gutterMarkQuads.count]
        let bufferDemand: NativeDrawBufferDemand
        do {
            bufferDemand = try NativeDrawBufferDemand.checked(
                lineCount: lineInstances.count + gutterMarkInstances.count, lineStride: MemoryLayout<LineGPU>.stride,
                quadPassCounts: quadPassCounts, quadStride: MemoryLayout<QuadGPU>.stride,
                quadBufferCount: Self.quadBufferFrameCount,
                alignment: Self.quadBufferOffsetAlignment,
                limit: resourcePolicy.aggregateDrawBufferBytes,
                deviceLimit: device.maxBufferLength,
                frameSequence: presentationInputSeq
            )
        } catch let failure as NativePresentationFailure {
            recordNativeFailure(failure, latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        } catch {
            recordNativeFailure(NativePresentationFailure(
                phase: .buffers, dimension: .arithmetic,
                frameSequence: presentationInputSeq, reason: .overflow
            ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        }
        let candidateInstanceBuffer: MTLBuffer?
        if bufferDemand.lineBytes > 0 {
            if lineBufferSlotBytes[nativeFrameSlot] < bufferDemand.lineBytes || lineBufferSlots[nativeFrameSlot] == nil {
                guard let buffer = factories.makeBuffer(device, bufferDemand.lineBytes, .storageModeShared) else {
                    recordNativeFailure(NativePresentationFailure(
                        phase: .buffers, dimension: .lineBuffer,
                        requested: bufferDemand.lineBytes,
                        frameSequence: presentationInputSeq, reason: .allocation
                    ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
                    return .failed
                }
                lineBufferSlots[nativeFrameSlot] = buffer
                lineBufferSlotBytes[nativeFrameSlot] = bufferDemand.lineBytes
            }
            candidateInstanceBuffer = lineBufferSlots[nativeFrameSlot]
        } else {
            candidateInstanceBuffer = nil
        }
        var candidateQuadBuffers: [MTLBuffer] = []
        if bufferDemand.quadBytesPerBuffer > 0 {
            if quadBufferSlotBytes[nativeFrameSlot] < bufferDemand.quadBytesPerBuffer || quadBufferSlots[nativeFrameSlot].count != Self.quadBufferFrameCount {
                var allocatedBuffers: [MTLBuffer] = []
                let dimensions: [NativeRenderResourceDimension] = [.quadBuffer0, .quadBuffer1, .quadBuffer2]
                for index in 0..<Self.quadBufferFrameCount {
                    guard let buffer = factories.makeBuffer(device, bufferDemand.quadBytesPerBuffer,
                                                            .storageModeShared) else {
                        recordNativeFailure(NativePresentationFailure(
                            phase: .buffers, dimension: dimensions[index],
                            requested: bufferDemand.quadBytesPerBuffer,
                            frameSequence: presentationInputSeq, reason: .allocation
                        ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
                        return .failed
                    }
                    allocatedBuffers.append(buffer)
                }
                quadBufferSlots[nativeFrameSlot] = allocatedBuffers
                quadBufferSlotBytes[nativeFrameSlot] = bufferDemand.quadBytesPerBuffer
            }
            candidateQuadBuffers = quadBufferSlots[nativeFrameSlot]
        }

        // Render into a private candidate image. The drawable remains untouched
        // until this command has completed successfully.
        guard viewportSize.width.isFinite, viewportSize.height.isFinite,
              viewportSize.width > 0, viewportSize.height > 0 else {
            recordNativeFailure(NativePresentationFailure(
                phase: .drawable, dimension: .renderTarget,
                frameSequence: presentationInputSeq, reason: .overflow
            ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        }
        let deviceDimensionLimit = nativeDeviceTextureDimensionLimit(device)
        let targetWidthLimit = min(resourcePolicy.textureWidth, deviceDimensionLimit)
        let targetHeightLimit = min(resourcePolicy.textureHeight, deviceDimensionLimit)
        guard viewportSize.width <= CGFloat(targetWidthLimit) else {
            let requested = viewportSize.width <= CGFloat(Int32.max)
                ? Int(viewportSize.width.rounded(.up)) : nil
            recordNativeFailure(NativePresentationFailure(
                phase: .drawable, dimension: .textureWidth,
                requested: requested, limit: targetWidthLimit,
                frameSequence: presentationInputSeq, reason: .limit
            ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        }
        guard viewportSize.height <= CGFloat(targetHeightLimit) else {
            let requested = viewportSize.height <= CGFloat(Int32.max)
                ? Int(viewportSize.height.rounded(.up)) : nil
            recordNativeFailure(NativePresentationFailure(
                phase: .drawable, dimension: .textureHeight,
                requested: requested, limit: targetHeightLimit,
                frameSequence: presentationInputSeq, reason: .limit
            ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        }
        let targetWidth = Int(viewportSize.width.rounded(.up))
        let targetHeight = Int(viewportSize.height.rounded(.up))
        let targetDemand: NativeRenderTargetDemand
        do {
            targetDemand = try NativeRenderTargetDemand.checked(
                width: targetWidth, height: targetHeight,
                policy: resourcePolicy,
                deviceTextureDimension: nativeDeviceTextureDimensionLimit(device),
                frameSequence: presentationInputSeq
            )
        } catch let failure as NativePresentationFailure {
            recordNativeFailure(failure, latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        } catch {
            recordNativeFailure(NativePresentationFailure(
                phase: .drawable, dimension: .arithmetic,
                frameSequence: presentationInputSeq, reason: .overflow
            ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        }
        if renderTargetSlots[nativeFrameSlot] == nil || renderTargetSlotSizes[nativeFrameSlot].width != targetDemand.width || renderTargetSlotSizes[nativeFrameSlot].height != targetDemand.height {
            let targetDescriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm_srgb,
                width: targetDemand.width,
                height: targetDemand.height,
                mipmapped: false
            )
            targetDescriptor.usage = .renderTarget
            targetDescriptor.storageMode = .private
            guard let renderTarget = factories.makeTexture(device, targetDescriptor) else {
                recordNativeFailure(NativePresentationFailure(
                    phase: .drawable, dimension: .renderTarget,
                    requested: targetDemand.byteCount, limit: resourcePolicy.renderTargetBytes,
                    frameSequence: presentationInputSeq, reason: .allocation
                ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
                return .failed
            }
            renderTargetSlots[nativeFrameSlot] = renderTarget
            renderTargetSlotSizes[nativeFrameSlot] = (targetDemand.width, targetDemand.height)
        }
        guard let candidateRenderTarget = renderTargetSlots[nativeFrameSlot] else {
            recordNativeFailure(NativePresentationFailure(
                phase: .drawable, dimension: .renderTarget,
                requested: targetDemand.byteCount, limit: resourcePolicy.renderTargetBytes,
                frameSequence: presentationInputSeq, reason: .allocation
            ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        }

        // Set up the offscreen render pass.
        let renderDesc = MTLRenderPassDescriptor()
        renderDesc.colorAttachments[0].texture = candidateRenderTarget
        renderDesc.colorAttachments[0].loadAction = .clear
        renderDesc.colorAttachments[0].storeAction = .store
        renderDesc.colorAttachments[0].clearColor = clearColor

        guard let cmdBuf = factories.makeCommandBuffer(commandQueue) else {
            recordNativeFailure(NativePresentationFailure(
                phase: .command, dimension: .commandBuffer,
                frameSequence: presentationInputSeq, reason: .unavailable
            ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        }
        guard let encoder = factories.makeEncoder(cmdBuf, renderDesc) else {
            recordNativeFailure(NativePresentationFailure(
                phase: .command, dimension: .encoder,
                frameSequence: presentationInputSeq, reason: .unavailable
            ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        }

        // The reservation selected one free frame slot without blocking AppKit.
        // Every early return above releases that exact reservation.
        var candidateQuadWriteOffset = 0
        let candidateQuadBuffer = candidateQuadBuffers.first

        var uniforms = CTUniformsGPU(
            viewportSize: SIMD2<Float>(Float(viewportSize.width), Float(viewportSize.height)),
            scrollOffset: .zero
        )

        // Default fragment params: no corner radius (sharp rectangles).
        // The cursor draw call overrides this with a nonzero radius.
        var defaultBgParams = BgParamsGPU(scale: scale)

        let passBuffers = RenderPassBuffers(
            bgQuads: bgQuads,
            lineInstances: lineInstances,
            gutterMarkInstances: gutterMarkInstances,
            gutterMarkQuads: gutterMarkQuads,
            ribbonMarks: ribbonMarks,
            semanticOverlayQuads: semanticOverlayQuads,
            foldCapsuleQuads: foldCapsuleQuads,
            foldSummaries: foldSummaries,
            mingaCursors: mingaCursors,
            foldCapsuleRects: foldCapsuleRects,
            textMarkQuads: textMarkQuads,
            inlineObjectQuads: inlineObjectQuads,
            inlineObjects: inlineObjects,
            textPanes: textPanes,
            blockCursorFillsObject: blockCursorFillsObject,
            resolvedCursor: resolvedCursor
        )
        let bgPassContext = RenderPassEncodingContext(
            encoder: encoder,
            candidateAtlas: candidateAtlas,
            candidateWindowRenderer: candidateWindowRenderer,
            candidateInstanceBuffer: candidateInstanceBuffer,
            candidateQuadBuffer: candidateQuadBuffer,
            gutterChromeQuads: gutterChromeQuads,
            preparedSurfaces: preparedSurfaces,
            surfaces: surfaces,
            frameState: frameState,
            metadata: metadata,
            themeColors: themeColors,
            activeSurface: activeSurface,
            cellW: cellW,
            displayCellH: displayCellH,
            scale: scale,
            viewportSize: viewportSize,
            sourceClipExtentPx: sourceClipExtentPx,
            gutterLeftMarginPx: gutterLeftMarginPx,
            gutterPaddingPx: gutterPaddingPx,
            defaultBg: defaultBg,
            scrollTargetWindowId: scrollTargetWindowId,
            presentationWindowId: presentationWindowId,
            scrollOffset: scrollOffset,
            smoothScrollOffsetPx: smoothScrollOffsetPx,
            foldMotion: foldMotion,
            cursorBlinkVisible: cursorBlinkVisible,
            renderCursor: nil,
            cursorSurface: nil,
            caretTransform: nil,
            caretGutterLeftMarginPx: gutterLeftMarginPx,
            caretGutterPaddingPx: gutterPaddingPx,
            cursorFoldShiftPx: cursorFoldShiftPx,
            cursorFoldClipBottomPx: cursorFoldClipBottomPx
        )
        encodeBackgroundAndOverlayPasses(
            bgPassContext, buffers: passBuffers, uniforms: &uniforms,
            defaultBgParams: &defaultBgParams, quadWriteOffset: &candidateQuadWriteOffset
        )
        let candidateTextLayout = PresentedTextLayout(panes: textPanes, renderedWindowIDs: Set(surfaces.map(\.windowId)))
        if let surface = activeSurface, surface.residentSemantics == nil, let cursor = surface.content.accessibilityCursor,
           surface.content.scrollPresentation?.canPanHorizontally != true,
           let point = candidateTextLayout.cursor(windowID: surface.windowId, row: cursor.row, utf16: cursor.utf16),
           surface.content.cursorVisible {
            // The layout returns committed coordinates. The cursor passes subtract local offset after animation.
            resolvedCursor = RenderCursor(x: Float(point.x) * scale, y: Float(point.y) * scale, shape: surface.content.cursorShape, windowId: surface.windowId)
        }
        let cursorSurface = resolvedCursor?.windowId.flatMap { id in surfaces.first { $0.windowId == id } }
        let caretTransform = cursorSurface?.windowId == 65534 ? promptTransform : nil
        let promptBlockCursorWidthPx: Float? = {
            guard cursorSurface?.windowId == 65_534,
                  let cursorSurface,
                  let cursor = cursorSurface.content.accessibilityCursor,
                  let pane = candidateTextLayout.panes.first(where: { $0.windowID == 65_534 }),
                  let row = pane.rows.first(where: { $0.presentationRow == Int(cursor.row) }),
                  let sourceRow = cursorSurface.content.row(atPresentationRow: Int(cursor.row)),
                  sourceRow.rowID == row.rowID else {
                return nil
            }
            let localUTF16 = Int(cursor.utf16) - row.composedUTF16Start
            let nsText = sourceRow.text as NSString
            guard localUTF16 >= 0, localUTF16 < nsText.length else { return 7.5 * scale }
            let charRange = nsText.rangeOfComposedCharacterSequence(at: localUTF16)
            let startX = row.x(at: UInt32(row.composedUTF16Start + charRange.location))
            let endX = row.x(at: UInt32(row.composedUTF16Start + NSMaxRange(charRange)))
            let widthPt = max(endX - startX, 0)
            return widthPt > 0 ? Float(widthPt) * scale : 7.5 * scale
        }()
        // The composer is drawn without the editor's gutter spacing, so its caret must not be clipped to that spacing either.
        let caretGutterLeftMarginPx = caretTransform == nil ? gutterLeftMarginPx : 0
        let caretGutterPaddingPx = caretTransform == nil ? gutterPaddingPx : 0
        rebaseCursorAnimation(scrollX: Float(cursorSurface?.content.scrollLeft ?? 0) * cellW * scale, windowId: resolvedCursor?.windowId)
        let presentedCellSize = CGSize(width: CGFloat(cellW), height: CGFloat(displayCellH))
        let presentedCaret = resolvedCursor.flatMap { cursor -> CGRect? in
            let offset = Self.presentationScrollOffset(
                scrollLeft: cursorSurface?.content.scrollLeft ?? 0,
                scrollOffsetPx: Self.smoothScrollOffset(for: cursor.windowId, targetWindowId: scrollTargetWindowId, scrollOffsetPx: smoothScrollOffsetPx)
            )
            let rect = CGRect(x: CGFloat((cursor.x - offset.x) / scale), y: CGFloat((cursor.y - offset.y) / scale),
                              width: presentedCellSize.width, height: presentedCellSize.height)
            let drawableBounds = CGRect(origin: .zero, size: CGSize(width: viewportSize.width / CGFloat(scale), height: viewportSize.height / CGFloat(scale)))
            let visible = (caretTransform?.rect(rect) ?? rect).intersection(drawableBounds)
            return visible.isNull || visible.isEmpty ? nil : visible
        }
        let candidateGeometry = PresentedEditorGeometry(
            cellSize: presentedCellSize, caret: presentedCaret, ribbonMarks: ribbonMarks,
            foldSummaries: foldSummaries, inlineObjects: inlineObjects, foldCapsules: foldCapsuleRects, mingaCursors: mingaCursors
        )
        let renderCursor = presentedCursor(
            for: resolvedCursor, ridesFoldMotion: foldMotion.map { $0.windowId == resolvedCursor?.windowId } ?? false,
            teleportLineThresholdPx: displayCellH * scale * 50.0
        )

        let cursorPassContext = RenderPassEncodingContext(
            encoder: encoder,
            candidateAtlas: candidateAtlas,
            candidateWindowRenderer: candidateWindowRenderer,
            candidateInstanceBuffer: candidateInstanceBuffer,
            candidateQuadBuffer: candidateQuadBuffer,
            gutterChromeQuads: gutterChromeQuads,
            preparedSurfaces: preparedSurfaces,
            surfaces: surfaces,
            frameState: frameState,
            metadata: metadata,
            themeColors: themeColors,
            activeSurface: activeSurface,
            cellW: cellW,
            displayCellH: displayCellH,
            scale: scale,
            viewportSize: viewportSize,
            sourceClipExtentPx: sourceClipExtentPx,
            gutterLeftMarginPx: gutterLeftMarginPx,
            gutterPaddingPx: gutterPaddingPx,
            defaultBg: defaultBg,
            scrollTargetWindowId: scrollTargetWindowId,
            presentationWindowId: presentationWindowId,
            scrollOffset: scrollOffset,
            smoothScrollOffsetPx: smoothScrollOffsetPx,
            foldMotion: foldMotion,
            cursorBlinkVisible: cursorBlinkVisible && (markedText == nil || markedText?.windowID != resolvedCursor?.windowId),
            renderCursor: renderCursor,
            cursorSurface: cursorSurface,
            caretTransform: caretTransform,
            caretGutterLeftMarginPx: caretGutterLeftMarginPx,
            caretGutterPaddingPx: caretGutterPaddingPx,
            cursorFoldShiftPx: cursorFoldShiftPx,
            cursorFoldClipBottomPx: cursorFoldClipBottomPx,
            promptBlockCursorWidthPx: promptBlockCursorWidthPx
        )
        encodeCursorAndChromePasses(
            cursorPassContext, buffers: passBuffers, uniforms: &uniforms,
            defaultBgParams: &defaultBgParams, quadWriteOffset: &candidateQuadWriteOffset,
            frameMetrics: &frameMetrics
        )
        if let markedText, let caret = resolvedCursor, caret.windowId == markedText.windowID {
            encodeMarkedText(markedText, at: caret, in: cursorPassContext, background: defaultBg,
                             textYOffset: textYOffset, uniforms: &uniforms, metrics: &frameMetrics)
        }
        encodeScrollIndicatorPass(cursorPassContext, uniforms: &uniforms)
        if let atlas {
            frameMetrics.textureUploads = atlas.frameTextureUploads
            frameMetrics.textureUploadBytes = atlas.frameTextureUploadBytes
        }
        factories.observeFrameMetrics(frameMetrics)
        #if MINGA_VISIBLE_RESPONSE
        if VisibleTrace.gutterRows != nil {
            VisibleTrace.record(.atlas(
                attempt: generation, poolSlot: nativeFrameSlot, occupied: candidateAtlas.allocator.occupiedCount,
                capacity: candidateAtlas.slotCount, text: frameMetrics.otherTexturesRasterized,
                rows: frameMetrics.bufferRowsRasterized, uploads: frameMetrics.textureUploads,
                bytes: frameMetrics.textureUploadBytes, evictions: frameMetrics.atlasEvictions
            ))
        }
        #endif

        if let failure = windowContentRenderer?.nativePresentationFailure ?? candidateAtlas.nativePresentationFailure {
            encoder.endEncoding()
            recordNativeFailure(failure, frameSequence: presentationInputSeq,
                                latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        }

        // Submit only the offscreen render. The drawable is neither written nor
        // registered for presentation until this command completes successfully.
        encoder.endEncoding()
        do {
            try factories.preSubmit(cmdBuf)
        } catch {
            recordNativeFailure(NativePresentationFailure(
                phase: .submission, dimension: .submission,
                frameSequence: presentationInputSeq, reason: .submission
            ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        }

        let canContinuePresentation: @MainActor @Sendable (CoreTextMetalRenderer) -> Bool = { renderer in
            guard isPresentationCurrent() else { return false }
            guard renderer.configurationEpoch == candidateConfigurationEpoch,
                  generation > renderer.presentationGeneration.completed else {
                latencyRecorder?.discard(seq: presentationInputSeq, reason: .superseded)
                renderer.presentationMetrics?.discard(
                    domain: .editor, outcome: .superseded, frame: presentationFrame
                )
                return false
            }
            return true
        }

        let notifyPresentationFailed: @MainActor @Sendable (CoreTextMetalRenderer?) -> Void = { renderer in
            // Recheck after release and lease callbacks, which may retire this presentation.
            guard let renderer, isPresentationCurrent(),
                  renderer.configurationEpoch == candidateConfigurationEpoch,
                  generation > renderer.presentationGeneration.completed else { return }
            onPresentationFailed()
        }

        let commitTime = CACurrentMediaTime()
        let candidateInstanceSlots = lineInstances.count
        let candidateQuadCapacity = bufferDemand.quadBytesPerBuffer / MemoryLayout<QuadGPU>.stride
        factories.observeCompletion(cmdBuf) { [weak self] completed, status in
            var presentationSubmitted = false
            var refused = false
            var holdsDrawable = false
            defer {
                if !presentationSubmitted {
                    self?.releasePresentationResources(generation, returningDrawable: holdsDrawable)
                    onAttemptFinished()
                    if refused { notifyPresentationFailed(self) }
                }
            }
            guard let self, canContinuePresentation(self) else { return }
            refused = true
            let completionLatencyMs = (CACurrentMediaTime() - commitTime) * 1000.0
            os_signpost(.event, log: renderLog, name: "GPU Timing", signpostID: renderSignpostID,
                        "commit_to_complete_ms=%{public}.3f", completionLatencyMs)
            guard completed else {
                self.recordNativeFailure(NativePresentationFailure(
                    phase: .completion, dimension: .completion,
                    frameSequence: presentationInputSeq, reason: .completion
                ), discardLatency: false, latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
                latencyRecorder?.discard(seq: presentationInputSeq, reason: .gpuFailure)
                os_signpost(.event, log: renderLog, name: "PresentationDropped", signpostID: renderSignpostID,
                            "input=%{public}u status=%{public}d", presentationInputSeq, status)
                return
            }
            guard self.unpresentedDrawableCount < Self.unpresentedDrawableLimit else {
                // Refuse the candidate without waiting for a drawable on the main actor.
                self.drawableDeferralCount += 1
                latencyRecorder?.discard(seq: presentationInputSeq, reason: .superseded)
                self.presentationMetrics?.discard(
                    domain: .editor, outcome: .superseded, frame: presentationFrame
                )
                os_signpost(.event, log: renderLog, name: "DrawableLimitDeferral",
                            "input=%{public}u unpresented=%{public}d", presentationInputSeq,
                            self.unpresentedDrawableCount)
                return
            }
            guard let drawable = drawableProvider() else {
                self.recordNativeFailure(NativePresentationFailure(
                    phase: .drawable, dimension: .drawable,
                    frameSequence: presentationInputSeq, reason: .unavailable
                ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
                return
            }
            self.unpresentedDrawableCount += 1
            holdsDrawable = true
            guard drawable.texture.width == candidateRenderTarget.width else {
                self.recordNativeFailure(NativePresentationFailure(
                    phase: .drawable, dimension: .textureWidth,
                    requested: drawable.texture.width, limit: candidateRenderTarget.width,
                    frameSequence: presentationInputSeq, reason: .mismatch
                ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
                return
            }
            guard drawable.texture.height == candidateRenderTarget.height else {
                self.recordNativeFailure(NativePresentationFailure(
                    phase: .drawable, dimension: .textureHeight,
                    requested: drawable.texture.height, limit: candidateRenderTarget.height,
                    frameSequence: presentationInputSeq, reason: .mismatch
                ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
                return
            }
            guard drawable.texture.pixelFormat == candidateRenderTarget.pixelFormat else {
                self.recordNativeFailure(NativePresentationFailure(
                    phase: .drawable, dimension: .renderTarget,
                    frameSequence: presentationInputSeq, reason: .mismatch
                ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
                return
            }
            guard let presentationBuffer = self.factories.makeCommandBuffer(self.commandQueue) else {
                self.recordNativeFailure(NativePresentationFailure(
                    phase: .command, dimension: .presentationCommandBuffer,
                    frameSequence: presentationInputSeq, reason: .unavailable
                ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
                return
            }
            guard let blit = self.factories.makeBlitEncoder(presentationBuffer) else {
                self.recordNativeFailure(NativePresentationFailure(
                    phase: .command, dimension: .presentationEncoder,
                    frameSequence: presentationInputSeq, reason: .unavailable
                ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
                return
            }
            blit.copy(
                from: candidateRenderTarget,
                sourceSlice: 0, sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                sourceSize: MTLSize(width: candidateRenderTarget.width,
                                    height: candidateRenderTarget.height, depth: 1),
                to: drawable.texture,
                destinationSlice: 0, destinationLevel: 0,
                destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
            )
            blit.endEncoding()
            do {
                try self.factories.prePresentationSubmit(presentationBuffer)
            } catch {
                self.recordNativeFailure(NativePresentationFailure(
                    phase: .submission, dimension: .presentationCopy,
                    frameSequence: presentationInputSeq, reason: .submission
                ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
                return
            }

            self.factories.observeCompletion(presentationBuffer) { [weak self] copied, _ in
                var handedOff = false
                var refused = false
                defer {
                    if !handedOff {
                        self?.releasePresentationResources(generation, returningDrawable: true)
                    }
                    onAttemptFinished()
                    if refused { notifyPresentationFailed(self) }
                }
                guard let self, canContinuePresentation(self) else { return }
                guard copied else {
                    refused = true
                    self.recordNativeFailure(NativePresentationFailure(
                        phase: .completion, dimension: .presentationCopy,
                        frameSequence: presentationInputSeq, reason: .completion
                    ), discardLatency: false, latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
                    latencyRecorder?.discard(seq: presentationInputSeq, reason: .gpuFailure)
                    return
                }
                let presentedTextLayout = if let promptTransform {
                    PresentedTextLayout(
                        panes: candidateTextLayout.panes, promptTransform: promptTransform,
                        renderedWindowIDs: candidateTextLayout.renderedWindowIDs
                    )
                } else {
                    candidateTextLayout
                }
                let publishInteraction: @MainActor @Sendable () -> Void = { [weak self] in
                    guard let self, isPresentationCurrent(),
                          self.configurationEpoch == candidateConfigurationEpoch,
                          generation > self.lastDisplayedInteractionGeneration else { return }
                    self.lastDisplayedInteractionGeneration = generation
                    onInteractionPresented(presentedSnapshot, presentedTextLayout, candidateGeometry)
                }
                let recordsStartup = ProcessInfo.processInfo.environment["MINGA_STARTUP_TIMER"] == "1"
                drawable.addPresentedHandler { shown in
#if MINGA_VISIBLE_RESPONSE
                    VisibleTrace.record(.display(attempt: generation, drawable: shown.drawableID, presented: shown.presentedTime))
#endif
                    if recordsStartup {
                        recordStartupPhase("drawable_presented", frameSequence: presentationFrame.frameSeq,
                                           presentedTime: shown.presentedTime)
                    }
                    if Thread.isMainThread {
                        MainActor.assumeIsolated { publishInteraction() }
                    } else {
                        DispatchQueue.main.async { publishInteraction() }
                    }
                }

                do {
                    try self.factories.present(drawable)
#if MINGA_VISIBLE_RESPONSE
                    VisibleTrace.record(.present(attempt: generation, drawable: drawable.drawableID))
#endif
                } catch {
                    refused = true
                    self.recordNativeFailure(NativePresentationFailure(
                        phase: .submission, dimension: .drawable,
                        frameSequence: presentationInputSeq, reason: .submission
                    ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
                    return
                }
                handedOff = true
                guard self.releasePresentationResources(generation, returningDrawable: true, handedOff: true) else {
                    latencyRecorder?.discard(seq: presentationInputSeq, reason: .superseded)
                    self.presentationMetrics?.discard(
                        domain: .editor, outcome: .superseded, frame: presentationFrame
                    )
                    return
                }

                self.atlas = candidateAtlas
                self.bitmapRasterizer = candidateRasterizer
                self.windowContentRenderer = candidateWindowRenderer
                self.atlasFullRefreshIdentities = candidateFullRefreshIdentities
                self.instanceBuffer = candidateInstanceBuffer
                self.maxInstanceSlots = candidateInstanceSlots
                self.quadBuffers = candidateQuadBuffers
                self.quadBufferCapacity = candidateQuadCapacity
                self.lastCompletedPresentationGeneration = generation
                latencyRecorder?.markPresented(seq: presentationInputSeq)
                self.presentationMetrics?.recordMetalPresented(presentationFrame: presentationFrame)
                onPresented(presentedSnapshot)
                os_signpost(.event, log: renderLog, name: "PresentationComplete",
                            signpostID: renderSignpostID,
                            "input=%{public}u", presentationInputSeq)
            }
            presentationSubmitted = true
#if MINGA_VISIBLE_RESPONSE
            VisibleTrace.observe(presentationBuffer, attempt: generation, copy: true)
#endif
            presentationBuffer.commit()
            self.presentationMetrics?.recordMetalSubmission(presentationFrame: presentationFrame)
            os_signpost(.event, log: renderLog, name: "MetalPresentationSubmit", signpostID: renderSignpostID,
                        "input=%{public}u frame=%{public}u", presentationInputSeq,
                        presentationFrame.frameSeq)
        }
        submitted = true
#if MINGA_VISIBLE_RESPONSE
        VisibleTrace.observe(cmdBuf, attempt: generation, copy: false)
#endif
        cmdBuf.commit()
        latencyRecorder?.markSubmitted(seq: presentationInputSeq)
        os_signpost(.event, log: renderLog, name: "MetalSubmit", signpostID: renderSignpostID,
                    "input=%{public}u", presentationInputSeq)
        return .submitted
    }

    package func activeResourceSnapshot() -> NativeActiveResourceSnapshot {
        NativeActiveResourceSnapshot(
            atlas: atlas.map(ObjectIdentifier.init), allocator: atlas?.allocator,
            texture: atlas?.texture.map(ObjectIdentifier.init),
            windowRenderer: windowContentRenderer.map(ObjectIdentifier.init),
            rasterizer: bitmapRasterizer.map(ObjectIdentifier.init),
            lineBuffer: instanceBuffer.map(ObjectIdentifier.init),
            quadBuffers: quadBuffers.map(ObjectIdentifier.init),
            completedGeneration: lastCompletedPresentationGeneration
        )
    }

    package var inFlightPresentationCount: Int { presentationGeneration.inFlightCount }

    @discardableResult
    private func releasePresentationResources(
        _ generation: UInt64, returningDrawable: Bool = false, handedOff: Bool = false
    ) -> Bool {
        let nativeWasFull = presentationGeneration.inFlightCount == Self.nativeFrameSlotCount
        let drawableCreditReturned = returningDrawable && unpresentedDrawableCount == Self.unpresentedDrawableLimit
        if returningDrawable { unpresentedDrawableCount -= 1 }

        let promoted: Bool
        if handedOff {
            promoted = presentationGeneration.complete(generation)
        } else {
            presentationGeneration.retire(generation)
            promoted = false
        }
        if drawableCreditReturned || (nativeWasFull && presentationGeneration.inFlightCount < Self.nativeFrameSlotCount) {
            onPresentationCapacityAvailable?()
        }
        return promoted
    }

    private func recordNativeFailure(
        _ failure: NativePresentationFailure,
        frameSequence: UInt32? = nil,
        discardLatency: Bool = true,
        latencyRecorder: LatencyRecorder?,
        presentationFrame: GUICommittedFrame? = nil
    ) {
        let recorded = NativePresentationFailure(
            phase: failure.phase,
            dimension: failure.dimension,
            requested: failure.requested,
            limit: failure.limit,
            frameSequence: frameSequence ?? failure.frameSequence,
            reason: failure.reason
        )
        lastNativePresentationFailure = recorded
        factories.reportFailure(recorded)
        if discardLatency {
            latencyRecorder?.discard(seq: recorded.frameSequence, reason: .nativeResourceFailure)
        }
        if let presentationFrame {
            let outcome: GUIFramePresentationMetrics.Outcome =
                recorded.reason == .unavailable ? .unavailable : .failed
            presentationMetrics?.discard(
                domain: .editor, outcome: outcome, frame: presentationFrame
            )
            let receiptOutcome: NativeOperationResult.Outcome =
                recorded.reason == .unavailable ? .unavailable : .presentationFailed
            onNativePresentationFailure?(presentationFrame, receiptOutcome)
        }
    }



    /// Convert a 24-bit RGB color to SIMD3<Float>. 0 maps to the provided default.
    func colorFromU24(_ color: UInt32, default defaultColor: SIMD3<Float>) -> SIMD3<Float> {
        if color == 0 { return defaultColor }
        return SIMD3<Float>(
            Float((color >> 16) & 0xFF) / 255.0,
            Float((color >> 8) & 0xFF) / 255.0,
            Float(color & 0xFF) / 255.0
        )
    }
}
