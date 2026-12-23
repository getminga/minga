import AppKit
import MingaCore
import CoreText
import Metal
import MingaProtocol
@testable import MingaUI
import QuartzCore
import Synchronization
import Testing

private final class NativeTestDrawable: NSObject, CAMetalDrawable {
    let texture: MTLTexture
    let layer = CAMetalLayer()
    let drawableID: Int = 1
    let presentedTime: CFTimeInterval = 0
    private var presentedHandlers: [MTLDrawablePresentedHandler] = []

    init(texture: MTLTexture) { self.texture = texture }
    func present() {
        let handlers = presentedHandlers
        presentedHandlers.removeAll(keepingCapacity: true)
        for handler in handlers { handler(self) }
    }
    func present(at presentationTime: CFTimeInterval) { present() }
    func present(afterMinimumDuration duration: CFTimeInterval) { present() }
    func addPresentedHandler(_ block: @escaping MTLDrawablePresentedHandler) { presentedHandlers.append(block) }
}

private enum InjectedSubmissionFailure: Error { case failed }

/// Lives above the editor and consumes presses without forwarding them to the editor responder.
private final class TestChromePressView: NSView {
    override func mouseDown(with event: NSEvent) {}
}

/// Zero-gutter pane geometry so `render(frameState:windowContents:)` fixtures can
/// build a committed snapshot without seeding removed `FrameState` gutter fields
/// (#2999 AC6). The gutter authority now lives on the snapshot's surfaces.
private func nativeContentGeometry(windowId: UInt16 = 1, cols: UInt16, rows: UInt16) -> GUIPaneGeometry {
    let rect = GUICellRect(row: 0, col: 0, width: cols, height: rows)
    return GUIPaneGeometry(
        windowId: windowId,
        totalRect: rect, contentRect: rect, textRect: rect,
        gutterRect: GUICellRect(row: 0, col: 0, width: 0, height: rows),
        clipRect: rect,
        viewport: GUIViewportSummary(top: 0, left: 0, rows: rows, cols: cols, totalLines: UInt32(rows), visualRowOffset: 0, totalVisualRows: UInt32(rows)),
        gutterMetrics: GUIGutterMetrics(lineNumberWidth: 0, signColWidth: 0),
        hitRegions: []
    )
}

@Suite("Failure-atomic native render demand")
struct NativeRenderResourcesTests {
    private let policy = NativeRendererLimits(
        rasterBytes: 4_096, atlasBytes: 16_384,
        aggregateDrawBufferBytes: 8_192, renderTargetBytes: 4_096,
        textureWidth: 128, textureHeight: 128
    )

    @MainActor private func nativeTestFactories() -> NativeRenderFactories {
        var factories = NativeRenderFactories.production
        factories.makeLibrary = { device in
            (try? device.makeDefaultLibrary(bundle: NativeRenderFactories.shaderBundle))
                ?? Bundle.allBundles.lazy.compactMap { try? device.makeDefaultLibrary(bundle: $0) }.first
        }
        return factories
    }

    @Test("checked multiply overflow is a typed local failure")
    func multiplyOverflow() {
        #expect(throws: NativePresentationFailure.self) {
            _ = try NativeRenderDemand.checked(
                textureWidth: Int.max, slotHeight: 2, atlasSlots: 1,
                lineInstances: 0, lineStride: 32,
                quadInstances: 0, quadStride: 48, quadBufferCount: 3,
                policy: policy, deviceTextureWidth: Int.max,
                deviceTextureHeight: Int.max, deviceMaxBufferLength: Int.max
            )
        }
    }

    @Test("checked aggregate add overflow is a typed local failure")
    func addOverflow() {
        let permissive = NativeRendererLimits(
            rasterBytes: .max, atlasBytes: .max,
            aggregateDrawBufferBytes: .max,
            textureWidth: 1, textureHeight: 1
        )
        #expect(throws: NativePresentationFailure.self) {
            _ = try NativeRenderDemand.checked(
                textureWidth: 1, slotHeight: 1, atlasSlots: 1,
                lineInstances: Int.max / 2, lineStride: 2,
                quadInstances: 1, quadStride: 2, quadBufferCount: 1,
                policy: permissive, deviceTextureWidth: 1,
                deviceTextureHeight: 1, deviceMaxBufferLength: .max
            )
        }
    }

    @Test("exact texture atlas raster and triple-buffer boundaries pass")
    func exactBoundaries() throws {
        let demand = try NativeRenderDemand.checked(
            textureWidth: 64, slotHeight: 16, atlasSlots: 4,
            lineInstances: 64, lineStride: 32,
            quadInstances: 32, quadStride: 48, quadBufferCount: 3,
            policy: policy, deviceTextureWidth: 128,
            deviceTextureHeight: 128, deviceMaxBufferLength: 8_192
        )
        #expect(demand.rasterBytes == 4_096)
        #expect(demand.atlasBytes == 16_384)
        #expect(demand.textureHeight == 64)
        #expect(demand.lineBufferBytes == 2_048)
        #expect(demand.quadBufferBytes == 4_608)
        #expect(demand.aggregateDrawBufferBytes == 6_656)
    }

    @Test("offscreen target dimensions and bytes are checked before allocation")
    func checkedRenderTargetDemand() throws {
        let exact = try NativeRenderTargetDemand.checked(
            width: 32, height: 32, policy: policy,
            deviceTextureDimension: 128, frameSequence: 5
        )
        #expect(exact.byteCount == 4_096)

        #expect(throws: NativePresentationFailure.self) {
            _ = try NativeRenderTargetDemand.checked(
                width: 33, height: 32, policy: policy,
                deviceTextureDimension: 128, frameSequence: 6
            )
        }
        #expect(throws: NativePresentationFailure.self) {
            _ = try NativeRenderTargetDemand.checked(
                width: 129, height: 1, policy: policy,
                deviceTextureDimension: 128, frameSequence: 7
            )
        }
    }

    @Test("atlas slots derive from bytes and native geometry")
    func derivedAtlasSlots() throws {
        #expect(try NativeRenderDemand.maximumAtlasSlots(
            textureWidth: 64, slotHeight: 16, policy: policy,
            deviceTextureHeight: 48
        ) == 3)
    }

    @Test("one byte beyond each hard ceiling fails without truncation")
    func beyondBoundaries() {
        #expect(throws: NativePresentationFailure.self) {
            _ = try NativeRenderDemand.checked(
                textureWidth: 65, slotHeight: 16, atlasSlots: 4,
                lineInstances: 0, lineStride: 32,
                quadInstances: 0, quadStride: 48, quadBufferCount: 3,
                policy: policy, deviceTextureWidth: 128,
                deviceTextureHeight: 128, deviceMaxBufferLength: 8_192
            )
        }
        #expect(throws: NativePresentationFailure.self) {
            _ = try NativeRenderDemand.checked(
                textureWidth: 64, slotHeight: 16, atlasSlots: 5,
                lineInstances: 0, lineStride: 32,
                quadInstances: 0, quadStride: 48, quadBufferCount: 3,
                policy: policy, deviceTextureWidth: 128,
                deviceTextureHeight: 128, deviceMaxBufferLength: 8_192
            )
        }
    }

    @Test("line and every triple-buffered quad allocation contribute to aggregate demand")
    func aggregateBufferClasses() throws {
        let demand = try NativeRenderDemand.checked(
            textureWidth: 1, slotHeight: 1, atlasSlots: 1,
            lineInstances: 17, lineStride: MemoryLayout<LineGPU>.stride,
            quadInstances: 19, quadStride: MemoryLayout<QuadGPU>.stride,
            quadBufferCount: 3, policy: policy,
            deviceTextureWidth: 128, deviceTextureHeight: 128,
            deviceMaxBufferLength: 8_192
        )
        #expect(demand.lineBufferBytes == 17 * MemoryLayout<LineGPU>.stride)
        #expect(demand.quadBufferBytes == 19 * MemoryLayout<QuadGPU>.stride * 3)
        #expect(demand.aggregateDrawBufferBytes == demand.lineBufferBytes + demand.quadBufferBytes)
    }

    @Test("aggregate may exceed the per-buffer device limit when every buffer fits")
    func aggregateMayExceedDeviceLimit() throws {
        let boundaryPolicy = NativeRendererLimits(
            rasterBytes: 4, atlasBytes: 4, aggregateDrawBufferBytes: 400,
            textureWidth: 1, textureHeight: 1
        )
        let demand = try NativeRenderDemand.checked(
            textureWidth: 1, slotHeight: 1, atlasSlots: 1,
            lineInstances: 80, lineStride: 1,
            quadInstances: 80, quadStride: 1, quadBufferCount: 3,
            policy: boundaryPolicy, deviceTextureWidth: 1,
            deviceTextureHeight: 1, deviceMaxBufferLength: 100
        )
        let prepared = try NativeDrawBufferDemand.checked(
            lineCount: 80, lineStride: 1, quadPassCounts: [80], quadStride: 1,
            quadBufferCount: 3, alignment: 0, limit: 400,
            deviceLimit: 100, frameSequence: 1
        )
        #expect(demand.aggregateDrawBufferBytes == 320)
        #expect(prepared.aggregateBytes == 320)
    }

    @Test("one individual buffer above the device limit fails")
    func individualBufferExceedsDeviceLimit() {
        let boundaryPolicy = NativeRendererLimits(
            rasterBytes: 4, atlasBytes: 4, aggregateDrawBufferBytes: 1_000,
            textureWidth: 1, textureHeight: 1
        )
        #expect(throws: NativePresentationFailure.self) {
            _ = try NativeRenderDemand.checked(
                textureWidth: 1, slotHeight: 1, atlasSlots: 1,
                lineInstances: 101, lineStride: 1,
                quadInstances: 1, quadStride: 1, quadBufferCount: 3,
                policy: boundaryPolicy, deviceTextureWidth: 1,
                deviceTextureHeight: 1, deviceMaxBufferLength: 100
            )
        }
        #expect(throws: NativePresentationFailure.self) {
            _ = try NativeDrawBufferDemand.checked(
                lineCount: 101, lineStride: 1, quadPassCounts: [1], quadStride: 1,
                quadBufferCount: 3, alignment: 0, limit: 1_000,
                deviceLimit: 100, frameSequence: 2
            )
        }
    }

    @Test("aggregate above product policy fails even when each buffer fits the device")
    func aggregateExceedsProductPolicy() {
        let boundaryPolicy = NativeRendererLimits(
            rasterBytes: 4, atlasBytes: 4, aggregateDrawBufferBytes: 319,
            textureWidth: 1, textureHeight: 1
        )
        #expect(throws: NativePresentationFailure.self) {
            _ = try NativeRenderDemand.checked(
                textureWidth: 1, slotHeight: 1, atlasSlots: 1,
                lineInstances: 80, lineStride: 1,
                quadInstances: 80, quadStride: 1, quadBufferCount: 3,
                policy: boundaryPolicy, deviceTextureWidth: 1,
                deviceTextureHeight: 1, deviceMaxBufferLength: 100
            )
        }
        #expect(throws: NativePresentationFailure.self) {
            _ = try NativeDrawBufferDemand.checked(
                lineCount: 80, lineStride: 1, quadPassCounts: [80], quadStride: 1,
                quadBufferCount: 3, alignment: 0, limit: 319,
                deviceLimit: 100, frameSequence: 3
            )
        }
    }

    @Test("65,536 visible rows retain a fixed exact instance range")
    func fixedVisibleRange65536() throws {
        let permissive = NativeRendererLimits(
            rasterBytes: 1_048_576, atlasBytes: 1_073_741_824,
            aggregateDrawBufferBytes: 1_073_741_824,
            textureWidth: 1, textureHeight: 65_536
        )
        let demand = try NativeRenderDemand.checked(
            textureWidth: 1, slotHeight: 1, atlasSlots: 65_536,
            lineInstances: 65_536, lineStride: MemoryLayout<LineGPU>.stride,
            quadInstances: 0, quadStride: MemoryLayout<QuadGPU>.stride,
            quadBufferCount: 3, policy: permissive,
            deviceTextureWidth: 1, deviceTextureHeight: 65_536,
            deviceMaxBufferLength: 1_073_741_824
        )
        #expect(demand.atlasSlots == 65_536)
        #expect(demand.lineInstances == 65_536)
        #expect(demand.lineBufferBytes == 65_536 * MemoryLayout<LineGPU>.stride)
    }

    @Test("each frame slot absorbs edit demand without copying its existing atlas")
    @MainActor func atlasSpendsHeadroomBeforeGrowing() throws {
        let atlas = LineTextureAtlas(device: try #require(MTLCreateSystemDefaultDevice()), slotHeight: 16)
        for slot in 0..<LineTextureAtlas.textureGenerationCount {
            let initial = atlas.makeCandidate(texturePoolSlot: slot)
            try initial.ensureCapacity(maxSlots: 64, width: 64, spareSlots: 32).get()
            let edited = atlas.makeCandidate(texturePoolSlot: slot)
            try edited.ensureCapacity(maxSlots: 70, width: 64, spareSlots: 32).get()
            #expect(edited.texture === initial.texture)
            try edited.ensureCapacity(maxSlots: 97, width: 64, spareSlots: 32).get()
            #expect(edited.slotCount >= 97)
            #expect(edited.texture !== initial.texture)
        }
    }

    @Test("optional atlas headroom respects byte and height limits without masking genuine overflow")
    @MainActor func atlasHeadroomFitsBudget() throws {
        let atlas = LineTextureAtlas(device: try #require(MTLCreateSystemDefaultDevice()), slotHeight: 16, policy: policy)
        try atlas.ensureCapacity(maxSlots: 3, width: 64, spareSlots: 32).get()
        #expect(atlas.slotCount == 4)
        try atlas.ensureCapacity(maxSlots: 4, width: 64, spareSlots: 32).get()
        #expect(throws: NativePresentationFailure.self) {
            try atlas.ensureCapacity(maxSlots: 5, width: 64, spareSlots: 32).get()
        }
        #expect(atlas.slotCount == 4)
    }

    @Test("atlas texture factory refusal preserves allocator index and cache")
    @MainActor func atlasTextureRefusalIsAtomic() {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let atlas = LineTextureAtlas(
            device: device, slotHeight: 16, policy: policy,
            makeTexture: { _, _ in nil }
        )
        let originalAllocator = atlas.allocator
        let result = atlas.ensureCapacity(maxSlots: 4, width: 64, frameSequence: 42)
        guard case .failure(let failure) = result else {
            Issue.record("texture refusal unexpectedly succeeded")
            return
        }
        #expect(failure.phase == .atlas)
        #expect(failure.dimension == .texture)
        #expect(atlas.slotCount == originalAllocator.capacity)
        #expect(atlas.texture == nil)
    }

    @Test("atlas exhaustion records one typed slot failure")
    @MainActor func atlasFullIsTyped() {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let atlas = LineTextureAtlas(device: device, slotHeight: 16, policy: policy)
        atlas.beginFrame()

        if case .some = atlas.lookupOrReserve(
            key: .bufferRow(windowId: 1, rowId: 1), contentHash: 1
        ) {
            Issue.record("zero-capacity atlas unexpectedly reserved a slot")
        }
        #expect(atlas.nativePresentationFailure == NativePresentationFailure(
            phase: .atlas, dimension: .atlasSlots,
            requested: 1, limit: 0, reason: .limit
        ))

        _ = atlas.lookupOrReserve(key: .bufferRow(windowId: 1, rowId: 2), contentHash: 2)
        #expect(atlas.nativePresentationFailure?.requested == 1)
    }

    @Test("warmed atlas generation slots reuse textures without copying")
    @MainActor func warmedAtlasGenerationSlotsReuseTextures() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        var textureAllocations = 0
        let atlas = LineTextureAtlas(
            device: device, slotHeight: 16, policy: policy,
            makeTexture: { device, descriptor in
                textureAllocations += 1
                return device.makeTexture(descriptor: descriptor)
            }
        )
        guard case .success = atlas.ensureCapacity(maxSlots: 4, width: 64) else { return }
        atlas.beginFrame()
        let key = AtlasKey.bufferRow(windowId: 1, rowId: 9)
        guard case .reserved(let reservation)? = atlas.lookupOrReserve(key: key, contentHash: 1),
              let bytes = malloc(64 * 16 * 4) else { return }
        defer { free(bytes) }
        memset(bytes, 0x7f, 64 * 16 * 4)
        #expect(atlas.commitUpload(reservation: reservation, pointer: bytes,
                                  pixelWidth: 64, bytesPerRow: 256) != nil)
        atlas.finishFrame()
        let slotZeroTexture = try #require(atlas.texture.map(ObjectIdentifier.init))

        var completed = atlas
        for slot in 1...2 {
            let candidate = completed.makeCandidate(texturePoolSlot: slot)
            guard case .success = candidate.ensureCapacity(maxSlots: 4, width: 64) else { return }
            candidate.beginFrame()
            guard case .reserved(let cold)? = candidate.lookupOrReserve(key: key, contentHash: 1) else { return }
            #expect(candidate.commitUpload(reservation: cold, pointer: bytes,
                                           pixelWidth: 64, bytesPerRow: 256) != nil)
            candidate.finishFrame()
            completed = candidate
        }
        #expect(textureAllocations == 3)

        let reused = completed.makeCandidate(texturePoolSlot: 0)
        guard case .success = reused.ensureCapacity(maxSlots: 4, width: 64) else { return }
        reused.beginFrame()
        guard case .reserved(let changed)? = reused.lookupOrReserve(key: key, contentHash: 2) else { return }
        #expect(reused.commitUpload(reservation: changed, pointer: bytes,
                                    pixelWidth: 64, bytesPerRow: 256) != nil)
        #expect(textureAllocations == 3)
        #expect(reused.texture.map(ObjectIdentifier.init) == slotZeroTexture)
        #expect(completed.allocator.pixelWidth(forSlot: 0) == 64)
    }

    @Test("window invalidation clears every warmed atlas generation")
    @MainActor func windowInvalidationClearsEveryAtlasGeneration() {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let atlas = LineTextureAtlas(device: device, slotHeight: 16, policy: policy)
        let key = AtlasKey.bufferRow(windowId: 7, rowId: 9)
        let bytes = UnsafeMutableRawPointer.allocate(byteCount: 64 * 16 * 4, alignment: 16)
        defer { bytes.deallocate() }
        memset(bytes, 0x7f, 64 * 16 * 4)

        var completed = atlas
        for slot in 0..<LineTextureAtlas.textureGenerationCount {
            let candidate = completed.makeCandidate(texturePoolSlot: slot)
            guard case .success = candidate.ensureCapacity(maxSlots: 4, width: 64) else { return }
            candidate.beginFrame()
            guard case .reserved(let reservation)? = candidate.lookupOrReserve(key: key, contentHash: 1) else { return }
            #expect(candidate.commitUpload(reservation: reservation, pointer: bytes,
                                           pixelWidth: 64, bytesPerRow: 256) != nil)
            candidate.finishFrame()
            completed = candidate
        }

        completed.invalidateWindow(7)

        for slot in 0..<LineTextureAtlas.textureGenerationCount {
            let candidate = completed.makeCandidate(texturePoolSlot: slot)
            candidate.beginFrame()
            guard case .reserved = candidate.lookupOrReserve(key: key, contentHash: 1) else {
                Issue.record("atlas generation \(slot) retained an invalidated window")
                return
            }
        }
    }

    @Test("a full atlas evicts its least recently used row and reuses that slot for the upload")
    @MainActor func fullAtlasEvictsLeastRecentlyUsedRow() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        var atlas = LineTextureAtlas(device: device, slotHeight: 16, policy: policy)
        guard case .success = atlas.ensureCapacity(maxSlots: 2, width: 64) else { return }
        let bytes = UnsafeMutableRawPointer.allocate(byteCount: 64 * 16 * 4, alignment: 16)
        defer { bytes.deallocate() }
        memset(bytes, 0x7f, 64 * 16 * 4)
        let first = AtlasKey.bufferRow(windowId: 1, rowId: 1)
        let second = AtlasKey.bufferRow(windowId: 1, rowId: 2)
        let third = AtlasKey.bufferRow(windowId: 1, rowId: 3)

        func upload(_ key: AtlasKey) -> Reservation? {
            guard case .reserved(let reservation)? = atlas.lookupOrReserve(key: key, contentHash: 1) else {
                return nil
            }
            #expect(atlas.commitUpload(reservation: reservation, pointer: bytes,
                                       pixelWidth: 64, bytesPerRow: 256) != nil)
            return reservation
        }

        atlas.beginFrame()
        let secondSlot = try #require(upload(second)).slotIndex
        let firstSlot = try #require(upload(first)).slotIndex
        atlas.finishFrame()

        // The generation sees only hits this frame. The next draw must still
        // evict the older row, not the first slot in the texture.
        atlas = atlas.makeCandidate(texturePoolSlot: 0)
        atlas.beginFrame()
        guard case .hit? = atlas.lookupOrReserve(key: second, contentHash: 1) else {
            Issue.record("the row was not retained across draws")
            return
        }
        atlas.finishFrame()
        atlas = atlas.makeCandidate(texturePoolSlot: 0)
        atlas.beginFrame()
        let evicting = try #require(upload(third))

        #expect(evicting.reason == .evicted(oldKey: first))
        #expect(evicting.slotIndex == firstSlot)
        atlas.beginFrame()
        guard case .hit(let entry)? = atlas.lookupOrReserve(key: second, contentHash: 1) else {
            Issue.record("the more recently used row was evicted")
            return
        }
        #expect(entry.slotIndex == secondSlot)
        atlas.beginFrame()
        guard case .reserved(let reload)? = atlas.lookupOrReserve(key: first, contentHash: 1) else {
            Issue.record("the evicted row still reported a cache hit")
            return
        }
        #expect(reload.reason == .evicted(oldKey: third))
    }

    @Test("growth staging refusal rolls back texture and allocator")
    @MainActor func growthStagingRefusalIsAtomic() {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        var refuseStaging = false
        let atlas = LineTextureAtlas(
            device: device, slotHeight: 16, policy: policy,
            allocateStaging: { refuseStaging ? nil : malloc($0) },
            deallocateStaging: { free($0) }
        )
        guard case .success = atlas.ensureCapacity(maxSlots: 2, width: 32) else { return }
        let activeAllocator = atlas.allocator
        let activeTexture = atlas.texture.map(ObjectIdentifier.init)
        let activeWidth = atlas.atlasWidth
        let activeHeight = atlas.atlasHeight

        refuseStaging = true
        let result = atlas.ensureCapacity(maxSlots: 4, width: 64, frameSequence: 43)
        guard case .failure(let failure) = result else {
            Issue.record("staging refusal unexpectedly grew atlas")
            return
        }
        #expect(failure.phase == .atlas)
        #expect(failure.dimension == .atlasBytes)
        #expect(failure.reason == .allocation)
        #expect(atlas.allocator == activeAllocator)
        #expect(atlas.texture.map(ObjectIdentifier.init) == activeTexture)
        #expect(atlas.atlasWidth == activeWidth)
        #expect(atlas.atlasHeight == activeHeight)
    }

    @Test("late older completion cannot replace a newer completed generation")
    func completionOrdering() throws {
        var ordering = NativePresentationGeneration()
        let olderReservation = ordering.issue(slotCount: 3)
        let newerReservation = ordering.issue(slotCount: 3)
        let older = try #require(olderReservation)
        let newer = try #require(newerReservation)
        let promotedNewer = ordering.complete(newer.generation)
        let promotedOlder = ordering.complete(older.generation)
        #expect(promotedNewer)
        #expect(!promotedOlder)
        #expect(ordering.completed == newer.generation)
        #expect(ordering.inFlightCount == 0)
    }

    @Test("retired generation releases its native frame slot")
    func retirementReleasesSlot() throws {
        var ordering = NativePresentationGeneration()
        let firstReservation = ordering.issue(slotCount: 2)
        let secondReservation = ordering.issue(slotCount: 2)
        let first = try #require(firstReservation)
        let second = try #require(secondReservation)
        #expect(ordering.issue(slotCount: 2) == nil)

        ordering.retire(first.generation)
        let replacementReservation = ordering.issue(slotCount: 2)
        let replacement = try #require(replacementReservation)

        #expect(replacement.slot == first.slot)
        #expect(replacement.slot != second.slot)
        #expect(ordering.inFlightCount == 2)
    }

    @Test("sequential native generations rotate reusable frame slots")
    func sequentialGenerationsRotateFrameSlots() throws {
        var ordering = NativePresentationGeneration()
        var slots: [Int] = []

        for _ in 0..<4 {
            let issued = ordering.issue(slotCount: 3)
            let reservation = try #require(issued)
            slots.append(reservation.slot)
            let completed = ordering.complete(reservation.generation)
            #expect(completed)
        }

        #expect(slots == [0, 1, 2, 0])
    }

    @Test("production raster allocator refusal is a typed local failure")
    @MainActor func productionRasterAllocatorRefusal() {
        let rasterizer = BitmapRasterizer()
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "x"))
        do {
            _ = try rasterizer.rasterize(
                line, width: Int.max / 8, height: 1, scale: 1, descent: 0
            )
            Issue.record("operating-system allocator unexpectedly accepted an impossible request")
        } catch let failure as NativePresentationFailure {
            #expect(failure.phase == .raster)
            #expect(failure.dimension == .buffer)
            #expect(failure.reason == .allocation)
        } catch {
            Issue.record("unexpected failure type: \(error)")
        }
    }

    @Test("raster allocation refusal is typed and does not create a context")
    @MainActor func rasterAllocationFailure() {
        var contextCalls = 0
        let rasterizer = BitmapRasterizer(factories: .init(
            allocate: { _ in nil },
            deallocate: { free($0) },
            makeContext: { _, _, _, _, _, _ in
                contextCalls += 1
                return nil
            }
        ))
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "x"))
        #expect(throws: NativePresentationFailure.self) {
            _ = try rasterizer.rasterize(line, width: 8, height: 16, scale: 1, descent: 2)
        }
        #expect(contextCalls == 0)
    }

    @Test("raster context refusal is typed after successful candidate allocation")
    @MainActor func rasterContextFailure() {
        let rasterizer = BitmapRasterizer(factories: .init(
            allocate: { malloc($0) },
            deallocate: { free($0) },
            makeContext: { _, _, _, _, _, _ in nil }
        ))
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "x"))
        do {
            _ = try rasterizer.rasterize(line, width: 8, height: 16, scale: 1, descent: 2)
            Issue.record("context refusal unexpectedly rasterized")
        } catch let failure as NativePresentationFailure {
            #expect(failure.phase == .raster)
            #expect(failure.dimension == .rasterContext)
            #expect(failure.reason == .context)
        } catch {
            Issue.record("unexpected failure type: \(error)")
        }
    }

    @Test("rasterizer releases cached context before freeing its pool")
    @MainActor func rasterizerTeardownOrdering() throws {
        weak var cachedContext: CGContext?
        var contextReleasedBeforeFree = false
        var rasterizer: BitmapRasterizer? = BitmapRasterizer(factories: .init(
            allocate: { malloc($0) },
            deallocate: { pointer in
                contextReleasedBeforeFree = cachedContext == nil
                free(pointer)
            },
            makeContext: { data, width, height, bytesPerRow, colorSpace, bitmapInfo in
                let context = CGContext(
                    data: data, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: bitmapInfo
                )
                cachedContext = context
                return context
            }
        ))
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "x"))
        _ = try rasterizer?.rasterize(line, width: 8, height: 16, scale: 1, descent: 2)
        #expect(cachedContext != nil)

        rasterizer = nil
        #expect(contextReleasedBeforeFree)
    }

    @Test("exact aggregate includes alignment once for every prebuilt quad pass")
    func exactAlignedAggregate() throws {
        let demand = try NativeDrawBufferDemand.checked(
            lineCount: 2, lineStride: 32,
            quadPassCounts: [1, 2, 0, 3], quadStride: 48,
            quadBufferCount: 3, alignment: 256,
            limit: 4_096, deviceLimit: 4_096, frameSequence: 9
        )
        #expect(demand.lineBytes == 64)
        #expect(demand.quadBytesPerBuffer == 656)
        #expect(demand.aggregateBytes == 64 + (656 * 3))
    }

    @Test("each exact line and quad candidate allocation failure is atomic")
    @MainActor func eachBufferClassFailureIsAtomic() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let drawableDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 640, height: 128, mipmapped: false
        )
        drawableDescriptor.usage = .renderTarget
        guard let drawableTexture = device.makeTexture(descriptor: drawableDescriptor) else { return }
        let row = GUIVisualRow(kind: .normal, rowId: 1, bufLine: 0,
                               contentHash: 1, text: "atomic", spans: [])
        let content = GUIWindowContent(
            windowId: 1, fullRefresh: true, cursorRow: 0, cursorCol: 0,
            cursorShape: .block, rows: [row], selection: nil,
            searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: nativeContentGeometry(cols: 40, rows: 2)
        )
        let frame = FrameState(cols: 40, rows: 2)
        let expected: [NativeRenderResourceDimension] = [
            .lineBuffer, .quadBuffer0, .quadBuffer1, .quadBuffer2
        ]
        for preallocatedAtlas in [false, true] {
            for failedCall in expected.indices {
                var bufferCall = 0
                var reports: [NativePresentationFailure] = []
                var presentCalls = 0
                var factories = nativeTestFactories()
                factories.makeBuffer = { device, length, options in
                    defer { bufferCall += 1 }
                    return bufferCall == failedCall ? nil : device.makeBuffer(length: length, options: options)
                }
                factories.present = { _ in presentCalls += 1 }
                factories.reportFailure = { reports.append($0) }
                guard let renderer = CoreTextMetalRenderer(factories: factories) else { continue }
                let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
                renderer.setupRenderers(fontManager: fontManager)
                if preallocatedAtlas {
                    guard case .success = renderer.atlas?.ensureCapacity(maxSlots: 32, width: 640) else {
                        Issue.record("failed to prepare no-growth atlas")
                        return
                    }
                }
                let before = renderer.activeResourceSnapshot()
                renderer.render(
                    frameState: frame, fontManager: fontManager,
                    windowContents: [1: content],
                    drawableProvider: { NativeTestDrawable(texture: drawableTexture) },
                    viewportSize: CGSize(width: 640, height: 128), contentScale: 1,
                    presentationInputSeq: UInt32(100 + failedCall)
                )
                #expect(reports.count == 1)
                #expect(reports.first?.dimension == expected[failedCall])
                #expect(renderer.activeResourceSnapshot() == before)
                #expect(renderer.lastCompletedPresentationGeneration == 0)
                #expect(presentCalls == 0)
            }
        }
    }

    @Test("growth preparation failures stay local across atlas raster context and encoder phases")
    @MainActor func growthPreparationFailuresAreAtomic() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let drawableDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 640, height: 128, mipmapped: false
        )
        drawableDescriptor.usage = .renderTarget
        guard let drawableTexture = device.makeTexture(descriptor: drawableDescriptor) else { return }
        let row = GUIVisualRow(kind: .normal, rowId: 2, bufLine: 0,
                               contentHash: 2, text: "fault", spans: [])
        let content = GUIWindowContent(
            windowId: 1, fullRefresh: true, cursorRow: 0, cursorCol: 0,
            cursorShape: .block, rows: [row], selection: nil,
            searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: nativeContentGeometry(cols: 40, rows: 2)
        )
        let frame = FrameState(cols: 40, rows: 2)
        let cases: [(NativePresentationFailure.Phase, (inout NativeRenderFactories) -> Void)] = [
            (.atlas, { factories in factories.makeTexture = { _, _ in nil } }),
            (.raster, { factories in
                factories.makeRasterizer = {
                    BitmapRasterizer(factories: .init(
                        allocate: { _ in nil },
                        deallocate: { free($0) },
                        makeContext: { _, _, _, _, _, _ in nil }
                    ))
                }
            }),
            (.raster, { factories in
                factories.makeRasterizer = {
                    BitmapRasterizer(factories: .init(
                        allocate: { malloc($0) },
                        deallocate: { free($0) },
                        makeContext: { _, _, _, _, _, _ in nil }
                    ))
                }
            }),
            (.command, { factories in factories.makeEncoder = { _, _ in nil } })
        ]
        for (expectedPhase, configure) in cases {
            var reports: [NativePresentationFailure] = []
            var presentCalls = 0
            var factories = nativeTestFactories()
            configure(&factories)
            factories.present = { _ in presentCalls += 1 }
            factories.reportFailure = { reports.append($0) }
            guard let renderer = CoreTextMetalRenderer(factories: factories) else {
                Issue.record("renderer unavailable")
                return
            }
            let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
            renderer.setupRenderers(fontManager: fontManager)
            let before = renderer.activeResourceSnapshot()
            renderer.render(
                frameState: frame, fontManager: fontManager,
                windowContents: [1: content],
                drawableProvider: { NativeTestDrawable(texture: drawableTexture) },
                viewportSize: CGSize(width: 640, height: 128), contentScale: 1,
                presentationInputSeq: 200
            )
            #expect(reports.count == 1)
            #expect(reports.first?.phase == expectedPhase)
            #expect(renderer.activeResourceSnapshot() == before)
            #expect(renderer.lastCompletedPresentationGeneration == 0)
            #expect(presentCalls == 0)
        }
    }

    @Test("submission gate failure preserves active generation and never registers present")
    @MainActor func submissionFailurePrecedesPresent() {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 64, height: 64, mipmapped: false
        )
        descriptor.usage = .renderTarget
        guard let texture = device.makeTexture(descriptor: descriptor) else { return }

        var reports: [NativePresentationFailure] = []
        var presentCalls = 0
        var factories = nativeTestFactories()
        factories.preSubmit = { _ in throw InjectedSubmissionFailure.failed }
        factories.present = { _ in presentCalls += 1 }
        factories.reportFailure = { reports.append($0) }
        guard let renderer = CoreTextMetalRenderer(factories: factories) else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)
        let before = renderer.activeResourceSnapshot()

        renderer.render(
            frameState: FrameState(cols: 4, rows: 4), fontManager: fontManager,
            drawableProvider: { NativeTestDrawable(texture: texture) },
            viewportSize: CGSize(width: 64, height: 64), contentScale: 1,
            presentationInputSeq: 77
        )

        #expect(presentCalls == 0)
        #expect(reports.count == 1)
        #expect(reports.first?.phase == .submission)
        #expect(renderer.lastNativePresentationFailure == reports.first)
        #expect(renderer.activeResourceSnapshot() == before)
        #expect(renderer.lastCompletedPresentationGeneration == 0)
    }

    @Test("completion failure cannot promote its candidate generation")
    @MainActor func completionFailureIsAtomic() {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 64, height: 64, mipmapped: false
        )
        descriptor.usage = .renderTarget
        guard let texture = device.makeTexture(descriptor: descriptor) else { return }
        var reports: [NativePresentationFailure] = []
        var finishedAttempts = 0
        var textPresentations = 0
        var factories = nativeTestFactories()
        factories.present = { _ in }
        factories.observeCompletion = { _, completion in
            completion(false, Int(MTLCommandBufferStatus.error.rawValue))
        }
        factories.reportFailure = { reports.append($0) }
        guard let renderer = CoreTextMetalRenderer(factories: factories) else {
            Issue.record("renderer unavailable")
            return
        }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)
        let before = renderer.activeResourceSnapshot()
        renderer.render(
            snapshot: CommittedEditorSnapshot(generation: 1, frameSeq: 1, frameState: FrameState(cols: 4, rows: 4), themeColors: nil, surfaces: [], activeWindowId: nil, metadata: .empty), fontManager: fontManager,
            drawableProvider: { NativeTestDrawable(texture: texture) },
            viewportSize: CGSize(width: 64, height: 64), contentScale: 1,
            presentationInputSeq: 301,
            onAttemptFinished: { finishedAttempts += 1 },
            onInteractionPresented: { _, _, _ in textPresentations += 1 }
        )
        #expect(reports.count == 1)
        #expect(finishedAttempts == 1 && textPresentations == 0)
        #expect(reports.first?.phase == .completion)
        #expect(renderer.activeResourceSnapshot() == before)
        #expect(renderer.lastCompletedPresentationGeneration == 0)
    }

    @Test("renderer recovers after three consecutive completion failures")
    @MainActor func completionFailuresReleaseNativeSlots() {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 64, height: 64, mipmapped: false
        )
        descriptor.usage = .renderTarget
        guard let texture = device.makeTexture(descriptor: descriptor) else { return }

        var completionCalls = 0
        var presentCalls = 0
        var reports: [NativePresentationFailure] = []
        var factories = nativeTestFactories()
        factories.observeCompletion = { _, completion in
            completionCalls += 1
            let succeeds = completionCalls > 3
            completion(succeeds, Int((succeeds ? MTLCommandBufferStatus.completed : .error).rawValue))
        }
        factories.present = { _ in presentCalls += 1 }
        factories.reportFailure = { reports.append($0) }
        guard let renderer = CoreTextMetalRenderer(factories: factories) else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)

        for sequence in 1...4 {
            renderer.render(
                frameState: FrameState(cols: 4, rows: 4), fontManager: fontManager,
                drawableProvider: { NativeTestDrawable(texture: texture) },
                viewportSize: CGSize(width: 64, height: 64), contentScale: 1,
                presentationInputSeq: UInt32(sequence)
            )
        }

        #expect(reports.count == 3)
        #expect(presentCalls == 1)
        #expect(renderer.lastCompletedPresentationGeneration == 4)
    }

    @Test("input keeps the old presentation until the submitted drawable reports display")
    @MainActor func twoStagePresentationOrdering() {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 64, height: 64, mipmapped: false
        )
        descriptor.usage = .renderTarget
        guard let texture = device.makeTexture(descriptor: descriptor) else { return }

        typealias Completion = @MainActor @Sendable (Bool, Int) -> Void
        var completions: [Completion] = []
        var presentCalls = 0
        var finishedAttempts = 0
        var textPresentations = 0
        let metrics = GUIFramePresentationMetrics()
        let committedFrame = GUICommittedFrame(generation: 3, frameSeq: 42)
        metrics.beginCommitted(frame: committedFrame, impact: .editor)
        var factories = nativeTestFactories()
        factories.observeCompletion = { _, completion in completions.append(completion) }
        factories.present = { _ in presentCalls += 1 }
        guard let renderer = CoreTextMetalRenderer(factories: factories) else { return }
        renderer.presentationMetrics = metrics
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)
        let before = renderer.activeResourceSnapshot()
        let drawable = NativeTestDrawable(texture: texture)

        renderer.render(
            snapshot: CommittedEditorSnapshot(generation: 3, frameSeq: 42, frameState: FrameState(cols: 4, rows: 4), themeColors: nil, surfaces: [], activeWindowId: nil, metadata: .empty), fontManager: fontManager,
            drawableProvider: { drawable },
            viewportSize: CGSize(width: 64, height: 64), contentScale: 1,
            presentationInputSeq: 302,
            onAttemptFinished: { finishedAttempts += 1 },
            onInteractionPresented: { snapshot, _, _ in
                #expect(snapshot.frameSeq == 42)
                textPresentations += 1
            }
        )
        #expect(completions.count == 1)
        #expect(finishedAttempts == 0 && textPresentations == 0)
        #expect(presentCalls == 0)
        #expect(metrics.snapshot().isEmpty)
        #expect(renderer.activeResourceSnapshot() == before)

        completions[0](true, Int(MTLCommandBufferStatus.completed.rawValue))
        #expect(completions.count == 2)
        #expect(finishedAttempts == 0 && textPresentations == 0)
        #expect(presentCalls == 0)
        #expect(metrics.snapshot() == [
            .init(frame: committedFrame, domain: .editor, outcome: .submitted)
        ])
        #expect(renderer.activeResourceSnapshot() == before)

        completions[1](true, Int(MTLCommandBufferStatus.completed.rawValue))
        #expect(presentCalls == 1)
        #expect(finishedAttempts == 1 && textPresentations == 0)
        #expect(metrics.snapshot() == [
            .init(frame: committedFrame, domain: .editor, outcome: .submitted),
            .init(frame: committedFrame, domain: .editor, outcome: .presented)
        ])
        #expect(renderer.lastCompletedPresentationGeneration == 1)
        #expect(renderer.activeResourceSnapshot() != before)

        drawable.present()
        #expect(textPresentations == 1)
    }

    @Test("old connection completion retires its slot without presenting or promoting resources")
    @MainActor func oldConnectionCompletionOnlyRetiresResources() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 64, height: 64, mipmapped: false
        )
        descriptor.usage = .renderTarget
        let texture = try #require(device.makeTexture(descriptor: descriptor))

        typealias Completion = @MainActor @Sendable (Bool, Int) -> Void
        var completions: [Completion] = []
        var presentCalls = 0
        var promotedConnections: [UInt64] = []
        let currentConnectionID = Mutex<UInt64>(1)
        var factories = nativeTestFactories()
        factories.observeCompletion = { _, completion in completions.append(completion) }
        factories.present = { _ in presentCalls += 1 }
        let renderer = try #require(CoreTextMetalRenderer(factories: factories))
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)
        let before = renderer.activeResourceSnapshot()
        let oldFrame = GUICommittedFrame(connectionID: 1, generation: 9, frameSeq: 90)

        renderer.render(
            frameState: FrameState(cols: 4, rows: 4), fontManager: fontManager,
            drawableProvider: { NativeTestDrawable(texture: texture) },
            viewportSize: CGSize(width: 64, height: 64), contentScale: 1,
            presentationInputSeq: 1, presentationFrame: oldFrame,
            connectionID: 1,
            isPresentationCurrent: { currentConnectionID.withLock { $0 == 1 } },
            onPresented: { _ in promotedConnections.append(1) }
        )
        #expect(renderer.inFlightPresentationCount == 1)
        #expect(completions.count == 1)

        currentConnectionID.withLock { $0 = 2 }
        completions[0](true, Int(MTLCommandBufferStatus.completed.rawValue))
        #expect(renderer.inFlightPresentationCount == 0)
        #expect(completions.count == 1)
        #expect(presentCalls == 0)
        #expect(promotedConnections.isEmpty)
        #expect(renderer.activeResourceSnapshot() == before)

        let newFrame = GUICommittedFrame(connectionID: 2, generation: 1, frameSeq: 1)
        renderer.render(
            frameState: FrameState(cols: 4, rows: 4), fontManager: fontManager,
            drawableProvider: { NativeTestDrawable(texture: texture) },
            viewportSize: CGSize(width: 64, height: 64), contentScale: 1,
            presentationInputSeq: 2, presentationFrame: newFrame,
            connectionID: 2,
            isPresentationCurrent: { currentConnectionID.withLock { $0 == 2 } },
            onPresented: { _ in promotedConnections.append(2) }
        )
        #expect(completions.count == 2)
        completions[1](true, Int(MTLCommandBufferStatus.completed.rawValue))
        #expect(completions.count == 3)
        completions[2](true, Int(MTLCommandBufferStatus.completed.rawValue))

        #expect(renderer.inFlightPresentationCount == 0)
        #expect(presentCalls == 1)
        #expect(promotedConnections == [2])
        #expect(renderer.activeResourceSnapshot() != before)
    }

    @Test("warm native slots reuse draw buffers and render targets after three in-flight generations")
    @MainActor func warmNativeSlotsReuseResources() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 64, height: 64, mipmapped: false
        )
        descriptor.usage = .renderTarget
        guard let texture = device.makeTexture(descriptor: descriptor) else { return }
        let row = GUIVisualRow(kind: .normal, rowId: 51, bufLine: 0,
                               contentHash: 51, text: "warm", spans: [])
        let content = GUIWindowContent(
            windowId: 1, fullRefresh: true, cursorRow: 0, cursorCol: 0,
            cursorShape: .block, rows: [row], selection: nil,
            searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: nativeContentGeometry(cols: 4, rows: 4)
        )
        let frame = FrameState(cols: 4, rows: 4)

        var bufferAllocations = 0
        var textureAllocations = 0
        var factories = nativeTestFactories()
        factories.makeBuffer = { device, length, options in
            bufferAllocations += 1
            return device.makeBuffer(length: length, options: options)
        }
        factories.makeTexture = { device, descriptor in
            textureAllocations += 1
            return device.makeTexture(descriptor: descriptor)
        }
        factories.observeCompletion = { _, completion in
            completion(true, Int(MTLCommandBufferStatus.completed.rawValue))
        }
        factories.present = { _ in }
        guard let renderer = CoreTextMetalRenderer(factories: factories) else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)

        for seq in 1...3 {
            renderer.render(
                frameState: frame, fontManager: fontManager,
                windowContents: [1: content], drawableProvider: { NativeTestDrawable(texture: texture) },
                viewportSize: CGSize(width: 64, height: 64), contentScale: 1,
                presentationInputSeq: UInt32(seq)
            )
        }
        let warmBufferAllocations = bufferAllocations
        let warmTextureAllocations = textureAllocations

        renderer.render(
            frameState: frame, fontManager: fontManager,
            windowContents: [1: content], drawableProvider: { NativeTestDrawable(texture: texture) },
            viewportSize: CGSize(width: 64, height: 64), contentScale: 1,
            presentationInputSeq: 4
        )

        #expect(bufferAllocations == warmBufferAllocations)
        #expect(textureAllocations == warmTextureAllocations)
        #expect(renderer.lastCompletedPresentationGeneration == 4)
    }

    @Test("a fourth native generation defers without failure until a complete slot releases")
    @MainActor func fourthInFlightGenerationDefersUntilCompleteSlotRelease() {
        guard let device = MTLCreateSystemDefaultDevice() else {
            Issue.record("Metal device is required for native generation coverage")
            return
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 64, height: 64, mipmapped: false
        )
        descriptor.usage = .renderTarget
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            Issue.record("Metal texture is required for native generation coverage")
            return
        }

        typealias Completion = @MainActor @Sendable (Bool, Int) -> Void
        var completions: [Completion] = []
        var reports: [NativePresentationFailure] = []
        var capacityAvailableCalls = 0
        var factories = nativeTestFactories()
        factories.observeCompletion = { _, completion in completions.append(completion) }
        factories.reportFailure = { reports.append($0) }
        guard let renderer = CoreTextMetalRenderer(factories: factories) else {
            Issue.record("Native renderer is required for generation coverage")
            return
        }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)
        renderer.onPresentationCapacityAvailable = { capacityAvailableCalls += 1 }
        let drawable = NativeTestDrawable(texture: texture)

        var outcomes: [NativeRenderSubmissionOutcome] = []
        for sequence in 1...4 {
            outcomes.append(renderer.render(
                frameState: FrameState(cols: 4, rows: 4),
                fontManager: fontManager,
                drawableProvider: { drawable },
                viewportSize: CGSize(width: 64, height: 64),
                contentScale: 1,
                presentationInputSeq: UInt32(sequence)
            ))
        }

        #expect(outcomes == [.submitted, .submitted, .submitted, .deferredCapacity])
        #expect(completions.count == 3)
        #expect(reports.isEmpty)
        #expect(renderer.capacityDeferralCount == 1)
        #expect(capacityAvailableCalls == 0)
        #expect(renderer.inFlightPresentationCount == 3)

        completions[0](true, Int(MTLCommandBufferStatus.completed.rawValue))
        #expect(completions.count == 4)
        #expect(capacityAvailableCalls == 0)
        #expect(renderer.inFlightPresentationCount == 3)

        completions[3](true, Int(MTLCommandBufferStatus.completed.rawValue))
        #expect(capacityAvailableCalls == 1)
        #expect(renderer.inFlightPresentationCount == 2)
        #expect(renderer.lastCompletedPresentationGeneration == 1)
    }

    @Test("each presentation takes its own drawable and never holds more than the pool can spare")
    @MainActor func presentationsHoldBoundedDistinctDrawables() {
        guard let device = MTLCreateSystemDefaultDevice() else {
            Issue.record("Metal device is required for drawable limit coverage")
            return
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 64, height: 64, mipmapped: false
        )
        descriptor.usage = .renderTarget

        typealias Completion = @MainActor @Sendable (Bool, Int) -> Void
        let completed = Int(MTLCommandBufferStatus.completed.rawValue)
        var completions: [Completion] = []
        var reports: [NativePresentationFailure] = []
        var presented: [ObjectIdentifier] = []
        var held = 0
        var mostHeld = 0
        var acquisitions = 0
        var deferrals = 0
        var capacityAvailableCalls = 0
        var factories = nativeTestFactories()
        factories.observeCompletion = { _, completion in completions.append(completion) }
        factories.reportFailure = { reports.append($0) }
        factories.present = { drawable in
            held -= 1
            presented.append(ObjectIdentifier(drawable))
            drawable.present()
        }
        guard let renderer = CoreTextMetalRenderer(factories: factories) else {
            Issue.record("Native renderer is required for drawable limit coverage")
            return
        }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)
        renderer.onPresentationCapacityAvailable = { capacityAvailableCalls += 1 }
        // Like CAMetalLayer.nextDrawable(): a new drawable per call, which the caller holds until it presents.
        let provider: @MainActor () -> CAMetalDrawable? = {
            guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
            acquisitions += 1
            held += 1
            mostHeld = max(mostHeld, held)
            return NativeTestDrawable(texture: texture)
        }
        func render(_ sequence: UInt32) -> NativeRenderSubmissionOutcome {
            renderer.render(
                snapshot: rendererSnapshot(frameSeq: sequence, frameState: FrameState(cols: 4, rows: 4), windowContents: [:]),
                fontManager: fontManager, drawableProvider: provider, viewportSize: CGSize(width: 64, height: 64),
                contentScale: 1, presentationInputSeq: sequence, onPresentationFailed: { deferrals += 1 }
            )
        }

        #expect([render(1), render(2), render(3)] == [.submitted, .submitted, .submitted])
        // Two candidates finish before either copy does: each takes its own drawable.
        completions[0](true, completed)
        completions[1](true, completed)
        #expect(acquisitions == 2)
        #expect(renderer.unpresentedDrawableCount == CoreTextMetalRenderer.unpresentedDrawableLimit)

        // The newest candidate must not ask for a third drawable while two wait on the main actor.
        completions[2](true, completed)
        #expect(acquisitions == 2)
        #expect(completions.count == 5, "The deferred candidate must not queue a drawable copy")
        #expect(deferrals == 1)
        #expect(renderer.drawableDeferralCount == 1)
        #expect(reports.isEmpty, "Deferring for drawable capacity is not a presentation failure")

        // Presenting a held drawable makes room and asks the view for the pending redraw.
        let callsBeforeRelease = capacityAvailableCalls
        completions[3](true, completed)
        #expect(renderer.unpresentedDrawableCount == 1)
        #expect(capacityAvailableCalls > callsBeforeRelease)

        // The redraw of the newest frame takes a drawable and reaches the screen.
        #expect(render(4) == .submitted)
        completions[5](true, completed)
        #expect(acquisitions == 3)
        completions[6](true, completed)
        #expect(renderer.lastCompletedPresentationGeneration == 4)
        completions[4](true, completed)

        #expect(renderer.unpresentedDrawableCount == 0)
        #expect(mostHeld == CoreTextMetalRenderer.unpresentedDrawableLimit)
        #expect(Set(presented).count == presented.count, "No drawable may be presented twice")
        #expect(renderer.inFlightPresentationCount == 0)
    }

    @Test("failed frame preserves a populated completed frame")
    @MainActor func failedFramePreservesPopulatedFrame() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 64, height: 64, mipmapped: false
        )
        descriptor.usage = .renderTarget
        guard let texture = device.makeTexture(descriptor: descriptor) else { return }
        let row = GUIVisualRow(kind: .normal, rowId: 41, bufLine: 0,
                               contentHash: 41, text: "ok", spans: [])
        let content = GUIWindowContent(
            windowId: 1, fullRefresh: true, cursorRow: 0, cursorCol: 0,
            cursorShape: .block, rows: [row], selection: nil,
            searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: nativeContentGeometry(cols: 4, rows: 4)
        )
        let frame = FrameState(cols: 4, rows: 4)

        var refuseSubmission = false
        var reports: [NativePresentationFailure] = []
        var presentCalls = 0
        var factories = nativeTestFactories()
        factories.preSubmit = { _ in
            if refuseSubmission { throw InjectedSubmissionFailure.failed }
        }
        factories.observeCompletion = { _, completion in
            completion(true, Int(MTLCommandBufferStatus.completed.rawValue))
        }
        factories.present = { _ in presentCalls += 1 }
        factories.reportFailure = { reports.append($0) }
        guard let renderer = CoreTextMetalRenderer(factories: factories) else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)
        let drawable = NativeTestDrawable(texture: texture)

        renderer.render(
            frameState: frame, fontManager: fontManager,
            windowContents: [1: content], drawableProvider: { drawable },
            viewportSize: CGSize(width: 64, height: 64),
            contentScale: 1, presentationInputSeq: 310
        )
        let completed = renderer.activeResourceSnapshot()
        #expect(renderer.lastCompletedPresentationGeneration == 1)
        #expect(completed.allocator?.occupiedCount == 1)
        #expect(presentCalls == 1)

        refuseSubmission = true
        renderer.render(
            frameState: frame, fontManager: fontManager,
            windowContents: [1: content], drawableProvider: { drawable },
            viewportSize: CGSize(width: 64, height: 64),
            contentScale: 1, presentationInputSeq: 311
        )

        #expect(reports.count == 1)
        #expect(reports.first?.phase == .submission)
        #expect(presentCalls == 1)
        #expect(renderer.activeResourceSnapshot() == completed)
        #expect(renderer.lastCompletedPresentationGeneration == 1)
    }

    @Test("late older renderer completion releases its slot without replacing newer resources")
    @MainActor func rendererCompletionOrdering() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 64, height: 64, mipmapped: false
        )
        descriptor.usage = .renderTarget
        guard let texture = device.makeTexture(descriptor: descriptor) else { return }

        typealias Completion = @MainActor @Sendable (Bool, Int) -> Void
        var completions: [Completion] = []
        var presentCalls = 0
        var factories = nativeTestFactories()
        factories.observeCompletion = { _, completion in completions.append(completion) }
        factories.present = { _ in presentCalls += 1 }
        guard let renderer = CoreTextMetalRenderer(factories: factories) else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)
        let drawable = NativeTestDrawable(texture: texture)
        var olderDrawableRequests = 0

        renderer.render(
            frameState: FrameState(cols: 4, rows: 4), fontManager: fontManager,
            drawableProvider: {
                olderDrawableRequests += 1
                return drawable
            },
            viewportSize: CGSize(width: 64, height: 64), contentScale: 1, presentationInputSeq: 320
        )
        renderer.render(
            frameState: FrameState(cols: 5, rows: 4), fontManager: fontManager,
            drawableProvider: { drawable }, viewportSize: CGSize(width: 64, height: 64),
            contentScale: 1, presentationInputSeq: 321
        )
        try #require(completions.count == 2)

        completions[1](true, Int(MTLCommandBufferStatus.completed.rawValue))
        try #require(completions.count == 3)
        completions[2](true, Int(MTLCommandBufferStatus.completed.rawValue))
        let newer = renderer.activeResourceSnapshot()
        #expect(renderer.lastCompletedPresentationGeneration == 2)
        #expect(presentCalls == 1)

        completions[0](true, Int(MTLCommandBufferStatus.completed.rawValue))
        #expect(olderDrawableRequests == 0)
        #expect(completions.count == 3, "The older offscreen completion must not queue a copy")
        #expect(renderer.inFlightPresentationCount == 0)
        #expect(renderer.activeResourceSnapshot() == newer)
        #expect(renderer.lastCompletedPresentationGeneration == 2)
        #expect(presentCalls == 1)
    }

    @Test("renderer setup rejects promotion from an older configuration epoch")
    @MainActor func setupInvalidatesInFlightCandidate() {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 64, height: 64, mipmapped: false
        )
        descriptor.usage = .renderTarget
        guard let texture = device.makeTexture(descriptor: descriptor) else { return }

        typealias Completion = @MainActor @Sendable (Bool, Int) -> Void
        var completions: [Completion] = []
        var presentCalls = 0
        var factories = nativeTestFactories()
        factories.observeCompletion = { _, completion in completions.append(completion) }
        factories.present = { _ in presentCalls += 1 }
        guard let renderer = CoreTextMetalRenderer(factories: factories) else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)
        renderer.render(
            frameState: FrameState(cols: 4, rows: 4), fontManager: fontManager,
            drawableProvider: { NativeTestDrawable(texture: texture) },
            viewportSize: CGSize(width: 64, height: 64), contentScale: 1,
            presentationInputSeq: 303
        )
        #expect(completions.count == 1)

        fontManager.setPrimaryFont(FontManager.Configuration(
            family: "Menlo", size: 15, scale: 2, ligatures: true, weight: 2
        ))
        renderer.setupRenderers(fontManager: fontManager)
        let configured = renderer.activeResourceSnapshot()
        completions[0](true, Int(MTLCommandBufferStatus.completed.rawValue))

        #expect(completions.count == 1)
        #expect(presentCalls == 0)
        #expect(renderer.activeResourceSnapshot() == configured)
        #expect(renderer.lastCompletedPresentationGeneration == 0)
    }

    @Test("presentation-copy submission failure leaves drawable and resources untouched")
    @MainActor func presentationCopySubmissionFailureIsAtomic() {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 64, height: 64, mipmapped: false
        )
        descriptor.usage = .renderTarget
        guard let texture = device.makeTexture(descriptor: descriptor) else { return }

        var reports: [NativePresentationFailure] = []
        var presentCalls = 0
        var factories = nativeTestFactories()
        factories.observeCompletion = { _, completion in
            completion(true, Int(MTLCommandBufferStatus.completed.rawValue))
        }
        factories.prePresentationSubmit = { _ in throw InjectedSubmissionFailure.failed }
        factories.present = { _ in presentCalls += 1 }
        factories.reportFailure = { reports.append($0) }
        guard let renderer = CoreTextMetalRenderer(factories: factories) else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)
        let before = renderer.activeResourceSnapshot()

        renderer.render(
            frameState: FrameState(cols: 4, rows: 4), fontManager: fontManager,
            drawableProvider: { NativeTestDrawable(texture: texture) },
            viewportSize: CGSize(width: 64, height: 64), contentScale: 1,
            presentationInputSeq: 304
        )

        #expect(reports.count == 1)
        #expect(reports.first?.phase == .submission)
        #expect(reports.first?.dimension == .presentationCopy)
        #expect(presentCalls == 0)
        #expect(renderer.activeResourceSnapshot() == before)
    }

    @Test("oversized viewport fails before integer conversion or allocation")
    @MainActor func oversizedViewportIsTyped() {
        var reports: [NativePresentationFailure] = []
        var factories = nativeTestFactories()
        factories.reportFailure = { reports.append($0) }
        guard let renderer = CoreTextMetalRenderer(factories: factories) else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)

        renderer.render(
            frameState: FrameState(cols: 4, rows: 4), fontManager: fontManager,
            drawableProvider: { nil },
            viewportSize: CGSize(width: CGFloat.greatestFiniteMagnitude, height: 64),
            contentScale: 1, presentationInputSeq: 307
        )

        #expect(reports.count == 1)
        #expect(reports.first?.dimension == .textureWidth)
        #expect(reports.first?.reason == .limit)
    }

    @Test("resized late-acquired drawable is rejected before copy or presentation")
    @MainActor func resizedDrawableIsAtomic() {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 65, height: 64, mipmapped: false
        )
        descriptor.usage = .renderTarget
        guard let texture = device.makeTexture(descriptor: descriptor) else { return }

        var reports: [NativePresentationFailure] = []
        var presentCalls = 0
        var factories = nativeTestFactories()
        factories.observeCompletion = { _, completion in
            completion(true, Int(MTLCommandBufferStatus.completed.rawValue))
        }
        factories.present = { _ in presentCalls += 1 }
        factories.reportFailure = { reports.append($0) }
        guard let renderer = CoreTextMetalRenderer(factories: factories) else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)
        let before = renderer.activeResourceSnapshot()

        renderer.render(
            frameState: FrameState(cols: 4, rows: 4), fontManager: fontManager,
            drawableProvider: { NativeTestDrawable(texture: texture) },
            viewportSize: CGSize(width: 64, height: 64),
            contentScale: 1, presentationInputSeq: 306
        )

        #expect(reports.count == 1)
        #expect(reports.first?.dimension == .textureWidth)
        #expect(reports.first?.reason == .mismatch)
        #expect(presentCalls == 0)
        #expect(renderer.activeResourceSnapshot() == before)
    }

    @Test("nil late-acquired drawable failure is typed and leaves resources untouched")
    @MainActor func nilDrawableIsAtomic() {
        var reports: [NativePresentationFailure] = []
        var receiptOutcomes: [NativeOperationResult.Outcome] = []
        var factories = nativeTestFactories()
        factories.observeCompletion = { _, completion in
            completion(true, Int(MTLCommandBufferStatus.completed.rawValue))
        }
        factories.reportFailure = { reports.append($0) }
        guard let renderer = CoreTextMetalRenderer(factories: factories) else { return }
        renderer.onNativePresentationFailure = { _, outcome in receiptOutcomes.append(outcome) }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)
        let before = renderer.activeResourceSnapshot()

        renderer.render(
            frameState: FrameState(cols: 4, rows: 4), fontManager: fontManager,
            drawableProvider: { nil }, viewportSize: CGSize(width: 64, height: 64),
            contentScale: 1, presentationInputSeq: 305,
            presentationFrame: GUICommittedFrame(generation: 2, frameSeq: 305)
        )

        #expect(reports.count == 1)
        #expect(reports.first?.phase == .drawable)
        #expect(reports.first?.frameSequence == 305)
        #expect(receiptOutcomes == [.unavailable])
        #expect(renderer.activeResourceSnapshot() == before)
    }

    @Test("device dimensions tighten configured policy")
    func deviceLimits() {
        #expect(throws: NativePresentationFailure.self) {
            _ = try NativeRenderDemand.checked(
                textureWidth: 65, slotHeight: 1, atlasSlots: 1,
                lineInstances: 0, lineStride: 32,
                quadInstances: 0, quadStride: 48, quadBufferCount: 3,
                policy: policy, deviceTextureWidth: 64,
                deviceTextureHeight: 128, deviceMaxBufferLength: 8_192
            )
        }
    }
}

// Use the view's real AppKit draw override and production admission, with explicit display ticks
// and a controlled Metal completion order. These traces do not require a foreground window.
extension ContentViewTests {
    private func pressKey(_ fixture: NativeViewFixture, spy: SpyEncoder, escape: Bool = false) throws -> UInt32 {
        let characters = escape ? "\u{1B}" : "\u{F701}"
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: escape ? [] : [.function, .numericPad], timestamp: 0,
            windowNumber: fixture.window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: escape ? 53 : 125
        ))
        let start = spy.actions.count
        fixture.view.keyDown(with: event)
        let inputs = spy.actions.dropFirst(start).compactMap { action -> UInt32? in
            guard case .keyPress(_, _, let sequence, _) = action else { return nil }
            return sequence
        }
        return try #require(inputs.first)
    }

    @Test("a key echo reveals the clipped cursor row without moving a fully visible cursor", arguments: [UInt32(0), 10])
    func keyRevealsClippedTrackpadRow(anchor: UInt32) throws {
        let spy = SpyEncoder()
        let fixture = try makeNativeViewFixture(encoder: spy)
        defer { fixture.window.contentView = nil }
        let view = fixture.view
        fixture.window.controlledKeyWindow = true
        let initial = try commitScrollFrame(fixture.dispatcher, frameSeq: 1, anchorTop: anchor, cursorRow: 2)
        fixture.dispatcher.promoteVisibleEditorSnapshot(initial)
        let point = view.convert(NSPoint(x: view.cellWidth * 8, y: view.cellHeight * 6), to: nil)
        let distance: CGFloat = anchor == 0 ? 9 : view.cellHeight - 1
        view.scrollWheel(with: preciseScrollEvent(window: fixture.window, locationInWindow: point, deltaY: -distance, phase: .began))
        view.scrollWheel(with: preciseScrollEvent(window: fixture.window, locationInWindow: point, deltaY: 0, phase: .ended))
        try #require(view.prepareLocalScrollPresentationForTesting(committedSnapshot: initial).presentation?.offset.y == distance)

        let first = try pressKey(fixture, spy: spy)
        let middle = try commitScrollFrame(fixture.dispatcher, frameSeq: 2, anchorTop: anchor, inputSeq: first, cursorRow: 1)
        #expect(view.prepareLocalScrollPresentationForTesting(committedSnapshot: middle).presentation?.offset.y == distance)
        let second = try pressKey(fixture, spy: spy)
        let top = try commitScrollFrame(fixture.dispatcher, frameSeq: 3, anchorTop: anchor, inputSeq: second, cursorRow: 0)
        #expect(view.prepareLocalScrollPresentationForTesting(committedSnapshot: top).presentation == nil)
    }

    @Test("only the newest accepted key can draw early, once, through the ordinary draw owner")
    func earlyKeyEcho() throws {
        let spy = SpyEncoder()
        let fixture = try makeNativeViewFixture(encoder: spy)
        defer { fixture.window.contentView = nil }
        let view = fixture.view
        fixture.window.controlledKeyWindow = true
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 1, anchorTop: 10)
        view.draw(view.bounds)
        try fixture.completions.completePresentation(0)
        view.presentationBoundaryReached()

        let first = try pressKey(fixture, spy: spy)
        let second = try pressKey(fixture, spy: spy)
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 2, anchorTop: 11, inputSeq: first)
        #expect(fixture.completions.completions.count == 2)
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 3, anchorTop: 12, inputSeq: second)
        try fixture.completions.completePresentation(2)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 3)
        view.draw(view.bounds)
        #expect(fixture.completions.completions.count == 4)

        let third = try pressKey(fixture, spy: spy)
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 4, anchorTop: 13, inputSeq: third)
        view.draw(view.bounds)
        #expect(fixture.completions.completions.count == 4)
        drawAtNextPresentationBoundary(view)
        try fixture.completions.completePresentation(4)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 4)

        // A later pointer update still carries the same sequence, even across a tick.
        view.presentationBoundaryReached()
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 5, anchorTop: 14, inputSeq: third)
        #expect(fixture.completions.completions.count == 6)
        view.draw(view.bounds)
        try fixture.completions.completePresentation(6)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 5)
    }

    enum ChromeEchoInterleave: CaseIterable {
        case splitKey, pressBeforeEcho, pressAfterEcho, dragAfterKeyDuringPress
    }

    @Test("Which-key retires no key echo by itself, but a real selection gesture makes that echo ineligible",
          arguments: ChromeEchoInterleave.allCases)
    func pointerCannotInheritChromeOnlyKey(_ interleave: ChromeEchoInterleave) throws {
        let harness = CoreFrameHarness()
        let spy = SpyEncoder()
        let fixture = try makeNativeViewFixture(encoder: spy, harness: harness)
        defer { fixture.window.contentView = nil }
        let view = fixture.view
        view.setCursorAnimationEnabled(false)
        fixture.window.controlledKeyWindow = true
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 1, anchorTop: 10)
        view.draw(view.bounds)
        try fixture.completions.completePresentation(0)
        view.presentationBoundaryReached()

        func whichKey(_ model: Wire.WhichKey, frame: UInt32, input: UInt32 = 0) {
            harness.send([.beginFrame(frameSeq: frame, baseFrameSeq: frame - 1, generation: 1),
                          .commitFrame(frameSeq: frame, seq: input)],
                         to: fixture.dispatcher, coreOnly: CoreFrameHarness.whichKey(model))
        }
        whichKey(.init(visible: true, path: "SPC", breadcrumb: [], entries: []), frame: 2)
        try #require(fixture.dispatcher.guiState.whichKeyState.visible)

        func pointer(_ type: NSEvent.EventType, x: CGFloat) throws -> NSEvent {
            try #require(mouseEvent(type: type, locationInWindow: view.convert(
                NSPoint(x: x * view.cellWidth, y: 2.5 * view.cellHeight), to: nil
            ), windowNumber: fixture.window.windowNumber))
        }
        if interleave == .dragAfterKeyDuringPress {
            view.mouseDown(with: try pointer(.leftMouseDown, x: 2))
        }

        let escape = try pressKey(fixture, spy: spy, escape: true)
        if interleave == .pressBeforeEcho {
            view.mouseDown(with: try pointer(.leftMouseDown, x: 2))
        }
        whichKey(.hidden, frame: 3, input: escape)
        #expect(!fixture.dispatcher.guiState.whichKeyState.visible)
        #expect(fixture.dispatcher.committedEditorSnapshot?.frameSeq == 1)
        #expect(fixture.completions.completions.count == 2)

        if interleave == .pressAfterEcho {
            view.mouseDown(with: try pointer(.leftMouseDown, x: 2))
        }
        if interleave != .splitKey {
            let isDrag = interleave != .pressBeforeEcho
            if isDrag { view.mouseDragged(with: try pointer(.leftMouseDragged, x: 14)) }
            let phase = isDrag ? MOUSE_DRAG : MOUSE_PRESS
            try #require(spy.actions.contains {
                switch $0 {
                case .mouse(_, _, _, _, phase, _), .editorText(_, _, _, phase, _, _, _, _, _): true
                default: false
                }
            })
        }
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 4, anchorTop: 10, inputSeq: escape, cursorCol: 2)
        if interleave == .splitKey {
            #expect(fixture.completions.completions.count == 3)
        } else {
            #expect(fixture.completions.completions.count == 2)
        }
        view.draw(view.bounds)
        try fixture.completions.completePresentation(2)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 4)
    }

    @Test("AppKit pointer ingress also retires a pending key on a click aimed at native window chrome")
    func chromePointerCannotInheritKey() throws {
        let spy = SpyEncoder()
        let fixture = try makeNativeViewFixture(encoder: spy)
        defer { fixture.window.contentView = nil }
        let view = fixture.view
        fixture.window.controlledKeyWindow = true
        view.setCursorAnimationEnabled(false)
        let nativeChrome = TestChromePressView(frame: NSRect(x: 10, y: 10, width: 50, height: 30))
        view.addSubview(nativeChrome)
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 1, anchorTop: 10)
        view.draw(view.bounds)
        try fixture.completions.completePresentation(0)
        view.presentationBoundaryReached()

        let sent = try pressKey(fixture, spy: spy, escape: true)
        let point = NSPoint(x: nativeChrome.frame.midX, y: nativeChrome.frame.midY)
        let location = view.convert(point, to: nil)
        try #require(view.hitTest(view.superview?.convert(location, from: nil) ?? location) === nativeChrome)
        let event = try #require(mouseEvent(type: .leftMouseDown, locationInWindow: location,
                                          windowNumber: fixture.window.windowNumber))
        let before = spy.actions.count
        NSApp.sendEvent(event)
        // This offscreen window is not frontmost. Whether AppKit delivers to its responder
        // or drops on the way, it must not take the editor's mouse route to retire the key.
        #expect(!spy.actions.dropFirst(before).contains {
            switch $0 {
            case .mouse, .editorText: true
            default: false
            }
        })

        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 2, anchorTop: 11, inputSeq: sent)
        #expect(fixture.completions.completions.count == 2)
        view.draw(view.bounds)
        try fixture.completions.completePresentation(2)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 2)
    }

    @Test("a single unobserved handoff requests a fresh exposure without promoting or spinning",
          arguments: [false, true])
    func missingDrawableObservationRecoversOnce(missingAgain: Bool) async throws {
        let clock = ManualClock()
        var handoffs: [CAMetalDrawable] = []
        let fixture = try makeNativeViewFixture(configure: { factories in
            factories.present = { handoffs.append($0) }
        })
        defer { fixture.window.contentView = nil }
        let view = fixture.view
        view.presentationObservationClock = clock
        view.setCursorAnimationEnabled(false)
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 1, anchorTop: 10)
        view.draw(view.bounds)
        try fixture.completions.completePresentation(0)
        try #require(handoffs.count == 1)
        #expect(fixture.dispatcher.visibleEditorSnapshot == nil)

        let timeout = try #require(view.presentationObservationTaskForTesting)
        await clock.waitForSleepers(1)
        clock.advance(by: .seconds(1))
        await timeout.value
        #expect(fixture.dispatcher.visibleEditorSnapshot == nil)
        view.draw(view.bounds)
        #expect(fixture.completions.completions.count == 2)

        drawAtNextPresentationBoundary(view)
        try fixture.completions.completePresentation(2)
        try #require(handoffs.count == 2)
        #expect(fixture.dispatcher.visibleEditorSnapshot == nil)
        #expect(view.presentationObservationTaskForTesting == nil)

        if !missingAgain { handoffs[1].present() }
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == (missingAgain ? nil : 1))
        // A newer commit and real callback retire either missing handler. Neither delayed
        // receipt can replace the newly observed frame nor manufacture any future work.
        for _ in 0..<3 { drawAtNextPresentationBoundary(view) }
        #expect(fixture.completions.completions.count == 4)
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 2, anchorTop: 12)
        drawAtNextPresentationBoundary(view)
        try fixture.completions.completePresentation(4)
        try #require(handoffs.count == 3)
        let newer = try #require(view.presentationObservationTaskForTesting)
        if missingAgain {
            // A delayed real receipt may truthfully report old pixels before the newer
            // handoff is observed, but it cannot cancel that handoff's deadline.
            handoffs[0].present()
            #expect(view.presentationObservationTaskForTesting != nil)
        }
        handoffs[2].present()
        await newer.value
        handoffs[0].present()
        handoffs[1].present()
        #expect(view.presentationObservationTaskForTesting == nil)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 2)
        clock.advance(by: .seconds(1))
        drawAtNextPresentationBoundary(view)
        #expect(fixture.completions.completions.count == 6)
    }

    @Test("a suspended or superseded observation cannot cancel recovery for the replacement exposure")
    func retiredDrawableObservationIsInert() async throws {
        let clock = ManualClock()
        var handoffs: [CAMetalDrawable] = []
        let fixture = try makeNativeViewFixture(configure: { factories in
            factories.present = { handoffs.append($0) }
        })
        defer { fixture.window.contentView = nil }
        let view = fixture.view
        view.presentationObservationClock = clock
        view.setCursorAnimationEnabled(false)
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 1, anchorTop: 10)
        view.draw(view.bounds)
        try fixture.completions.completePresentation(0)
        let superseded = try #require(view.presentationObservationTaskForTesting)
        await clock.waitForSleepers(1)

        view.isHidden = true
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 2, anchorTop: 12)
        view.isHidden = false
        drawAtNextPresentationBoundary(view)
        try fixture.completions.completePresentation(2)
        let replacement = try #require(view.presentationObservationTaskForTesting)
        await superseded.value
        try #require(handoffs.count == 2)
        handoffs[0].present()
        #expect(fixture.dispatcher.visibleEditorSnapshot == nil)

        await clock.waitForSleepers(1)
        clock.advance(by: .seconds(1))
        await replacement.value
        drawAtNextPresentationBoundary(view)
        try fixture.completions.completePresentation(4)
        try #require(handoffs.count == 3)
        handoffs[2].present()
        handoffs[1].present()
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 2)
        drawAtNextPresentationBoundary(view)
        #expect(fixture.completions.completions.count == 6)
    }

    @Test("a synchronous presented handler, even with a zero timestamp, needs no recovery")
    func synchronousDrawableObservationIsInert() throws {
        let fixture = try makeNativeViewFixture()
        defer { fixture.window.contentView = nil }
        let view = fixture.view
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 1, anchorTop: 10)
        view.draw(view.bounds)
        try fixture.completions.completePresentation(0)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 1)
        #expect(view.presentationObservationTaskForTesting == nil)
        drawAtNextPresentationBoundary(view)
        #expect(fixture.completions.completions.count == 2)
    }

    @Test("an authoritative thumb reset consumes the obsolete pointer tail but never the next text gesture",
          arguments: [false, true])
    func authoritativeThumbResetRetiresPress(lostMouseUp: Bool) async throws {
        let clock = ManualClock()
        let spy = SpyEncoder()
        weak var editor: EditorNSView?
        var resetWindows: [UInt16] = []
        let fixture = try makeNativeViewFixture(encoder: spy, applicationEffectSink: { effect in
            guard case .scrollPresentationReset(let windowID) = effect else { return }
            resetWindows.append(windowID)
            editor?.resetScrollPresentation(windowId: windowID)
        })
        defer { fixture.window.contentView = nil }
        let view = fixture.view
        editor = view
        view.setCursorAnimationEnabled(false)
        view.scrollerStyleDidChange(alwaysShowsScrollbar: true)
        view.thumbDragClock = clock
        var held = true
        view.thumbDragButtonIsHeld = { held }
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 1, anchorTop: 10)
        view.draw(view.bounds)
        try fixture.completions.completePresentation(0)

        func pointer(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat) throws -> NSEvent {
            let point = view.convert(NSPoint(x: x, y: y), to: nil)
            return try #require(mouseEvent(type: type, locationInWindow: point, windowNumber: fixture.window.windowNumber))
        }
        let trackX = view.bounds.width - 5
        view.mouseDown(with: try pointer(.leftMouseDown, x: trackX, y: view.bounds.height * 0.2))
        view.mouseDragged(with: try pointer(.leftMouseDragged, x: trackX, y: view.bounds.height * 0.5))
        drawAtNextPresentationBoundary(view)
        try fixture.completions.completePresentation(2)
        try #require((fixture.dispatcher.visibleEditorPresentation?.localTransform?.offset.y ?? 0) > 0)
        let watch = try #require(view.thumbDragWatchTaskForTesting)
        await clock.waitForSleepers(1)
        let resetsBefore = resetWindows.count

        // This sends the production application reset effect while the old button is still held.
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 2, anchorTop: 4, scrollSeq: 1)
        try #require(Array(resetWindows.dropFirst(resetsBefore)) == [1])
        drawAtNextPresentationBoundary(view)
        try fixture.completions.completePresentation(4)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.activeSurface?.content.scrollPresentation?.anchorTop == 4)
        #expect(fixture.dispatcher.visibleEditorPresentation?.localTransform == nil)

        let actionStart = spy.actions.count
        view.mouseDragged(with: try pointer(.leftMouseDragged, x: trackX, y: view.bounds.height * 0.7))
        held = false
        if !lostMouseUp {
            view.mouseUp(with: try pointer(.leftMouseUp, x: trackX, y: view.bounds.height * 0.7))
        }
        clock.advance(by: .seconds(1))
        await watch.value

        let rowY = 2.5 * view.cellHeight
        view.mouseDown(with: try pointer(.leftMouseDown, x: 2 * view.cellWidth, y: rowY))
        view.mouseDragged(with: try pointer(.leftMouseDragged, x: 8 * view.cellWidth, y: rowY))
        view.mouseUp(with: try pointer(.leftMouseUp, x: 8 * view.cellWidth, y: rowY))

        let sent = spy.actions.dropFirst(actionStart)
        #expect(!sent.contains { if case .scrollToLine = $0 { true } else { false } })
        let pointerPhases = sent.compactMap { action -> UInt8? in
            switch action {
            case .mouse(_, _, _, _, let phase, _), .editorText(_, _, _, let phase, _, _, _, _, _): phase
            default: nil
            }
        }
        #expect(pointerPhases == [MOUSE_PRESS, MOUSE_DRAG, MOUSE_RELEASE])
    }

    enum ThumbReleaseSettlement: CaseIterable {
        case echo, watchdog, authoritativeJump
    }

    @Test("a held thumb and unfinished release stop drawing while their monitor observes release and reconciliation",
          arguments: ThumbReleaseSettlement.allCases)
    func stationaryThumbStopsDrawing(_ settlement: ThumbReleaseSettlement) async throws {
        let clock = ManualClock()
        let spy = SpyEncoder()
        let fixture = try makeNativeViewFixture(encoder: spy)
        defer { fixture.window.contentView = nil }
        let view = fixture.view
        view.setCursorAnimationEnabled(false)
        view.scrollerStyleDidChange(alwaysShowsScrollbar: true)
        view.thumbDragClock = clock
        var now: CFTimeInterval = 0
        var held = true
        view.thumbDragNow = { now }
        view.thumbDragButtonIsHeld = { held }
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 1, anchorTop: 10)
        view.draw(view.bounds)
        try fixture.completions.completePresentation(0)

        func mouse(_ type: NSEvent.EventType, fraction: CGFloat) throws -> NSEvent {
            let point = NSPoint(x: view.bounds.width - 5, y: view.bounds.height * fraction)
            return try #require(mouseEvent(type: type, locationInWindow: view.convert(point, to: nil),
                                          windowNumber: fixture.window.windowNumber))
        }
        func targets() -> [UInt32] {
            spy.actions.compactMap { if case .scrollToLine(_, _, let line) = $0 { line } else { nil } }
        }
        func advanceMonitor(by duration: Duration, now next: CFTimeInterval) async {
            await clock.waitForSleepers(1)
            now = next
            clock.advance(by: duration)
        }

        view.mouseDown(with: try mouse(.leftMouseDown, fraction: 0.2))
        view.mouseDragged(with: try mouse(.leftMouseDragged, fraction: 0.5))
        drawAtNextPresentationBoundary(view)
        try fixture.completions.completePresentation(2)
        let heldTarget = try #require(targets().last)
        #expect(heldTarget > 10)
        let heldTransform = try #require(fixture.dispatcher.visibleEditorPresentation?.localTransform)
        await advanceMonitor(by: .milliseconds(100), now: 0.1)
        await clock.waitForSleepers(1)
        drawAtNextPresentationBoundary(view)
        drawAtNextPresentationBoundary(view)
        #expect(fixture.completions.completions.count == 4)
        #expect(fixture.dispatcher.visibleEditorPresentation?.localTransform == heldTransform)
        #expect(targets().last == heldTarget)

        // The final movement has not drawn. The mouseUp is lost, but the monitor must still flush its last intent.
        view.mouseDragged(with: try mouse(.leftMouseDragged, fraction: 0.65))
        let watch = try #require(view.thumbDragWatchTaskForTesting)
        if settlement == .authoritativeJump {
            _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 2, anchorTop: 8, scrollSeq: 1)
            view.mouseUp(with: try mouse(.leftMouseUp, fraction: 0.65))
            await watch.value
        } else {
            held = false
            await advanceMonitor(by: .milliseconds(100), now: 0.2)
            await clock.waitForSleepers(1)
            #expect(view.interactionSnapshot.consumesLeftGestureTail)
        }
        let finalTarget = try #require(targets().last)
        #expect(finalTarget > heldTarget)
        drawAtNextPresentationBoundary(view)
        try fixture.completions.completePresentation(4)
        if settlement == .authoritativeJump {
            #expect(fixture.dispatcher.visibleEditorSnapshot?.activeSurface?.content.scrollPresentation?.anchorTop == 8)
            #expect(fixture.dispatcher.visibleEditorPresentation?.localTransform == nil)
            drawAtNextPresentationBoundary(view)
            #expect(fixture.completions.completions.count == 6)
            return
        }
        let releaseOffset = try #require(fixture.dispatcher.visibleEditorPresentation?.localTransform?.offset.y)
        #expect(releaseOffset == CGFloat(finalTarget - 10) * view.cellHeight)
        drawAtNextPresentationBoundary(view)
        #expect(fixture.completions.completions.count == 6)

        if settlement == .echo {
            _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 2, anchorTop: finalTarget - 1)
            drawAtNextPresentationBoundary(view)
            try fixture.completions.completePresentation(6)
            #expect(fixture.dispatcher.visibleEditorPresentation?.localTransform?.offset.y == view.cellHeight)
            _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 3, anchorTop: finalTarget)
            drawAtNextPresentationBoundary(view)
            try fixture.completions.completePresentation(8)
        } else {
            await advanceMonitor(by: .seconds(1), now: 1.2)
            await watch.value
            drawAtNextPresentationBoundary(view)
            try fixture.completions.completePresentation(6)
        }
        #expect(fixture.dispatcher.visibleEditorPresentation?.localTransform == nil)
        #expect(view.thumbDragWatchTaskForTesting == nil)
        drawAtNextPresentationBoundary(view)
        #expect(fixture.completions.completions.count == (settlement == .echo ? 10 : 8))
    }

    @Test("a rejected key or a previous connection cannot make an unrelated frame draw early", arguments: [false, true])
    func ineligibleKeyEcho(reconnect: Bool) throws {
        let spy = SpyEncoder()
        let fixture = try makeNativeViewFixture(encoder: ClosureOutboundActionEncoder { action in
            spy.send(action)
            if case .keyPress = action, !reconnect { return .rejected(.disconnected) }
            return .accepted
        })
        defer { fixture.window.contentView = nil }
        let view = fixture.view
        fixture.window.controlledKeyWindow = true
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 1, anchorTop: 10)
        view.draw(view.bounds)
        try fixture.completions.completePresentation(0)
        let sent = try pressKey(fixture, spy: spy)
        if reconnect { view.replaceConnection(encoder: spy) }
        view.presentationBoundaryReached()
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 2, anchorTop: 11, inputSeq: sent)
        #expect(fixture.completions.completions.count == 2)
        view.draw(view.bounds)
        try fixture.completions.completePresentation(2)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 2)
    }

    @Test("commits coalesce at draw, and duplicate callbacks cannot redraw an owned revision")
    func coalescedSnapshotAndDuplicateCallbacks() throws {
        let fixture = try makeNativeViewFixture()
        defer { fixture.window.contentView = nil }

        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 1, anchorTop: 10)
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 2, anchorTop: 11)
        fixture.view.draw(fixture.view.bounds) // Eligible before the first boundary.
        fixture.view.draw(fixture.view.bounds)
        try #require(fixture.completions.completions.count == 1)
        try fixture.completions.completePresentation(0)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 2)

        for _ in 0..<3 { drawAtNextPresentationBoundary(fixture.view) }
        #expect(fixture.completions.completions.count == 2)
        #expect(fixture.completions.presentationCount == 1)
    }

    enum ViewRefusal: CaseIterable {
        case submission, offscreen, drawable, copy, handoff
    }

    @Test("a refused attempt restores demand without another commit and survives an early retry callback",
          arguments: ViewRefusal.allCases)
    func redrawAfterRefusal(_ refusal: ViewRefusal) async throws {
        var refuse = false
        let fixture = try makeNativeViewFixture(configure: { factories in
            let present = factories.present
            factories.preSubmit = { _ in
                if refuse && refusal == .submission { throw InjectedSubmissionFailure.failed }
            }
            factories.present = { drawable in
                if refuse && refusal == .handoff { throw InjectedSubmissionFailure.failed }
                try present(drawable)
            }
        })
        defer { fixture.window.contentView = nil }
        let view = fixture.view
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 1, anchorTop: 10)
        view.draw(view.bounds)
        try fixture.completions.completePresentation(0)

        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 2, anchorTop: 11)
        let provider = view.drawableProvider
        if refusal == .drawable { view.drawableProvider = { nil } }
        refuse = true
        drawAtNextPresentationBoundary(view)
        if refusal != .submission { try #require(fixture.completions.completions.count == 3) }
        switch refusal {
        case .submission:
            #expect(fixture.completions.completions.count == 2)
        case .offscreen:
            fixture.completions.fail(2)
        case .drawable:
            fixture.completions.complete(2)
            view.drawableProvider = provider
        case .copy, .handoff:
            fixture.completions.complete(2)
            try #require(fixture.completions.completions.count == 4)
            if refusal == .copy { fixture.completions.fail(3) }
            else { fixture.completions.complete(3) }
        }
        refuse = false
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 1)
        try await #require(view.pendingRedrawRetryForTesting).value

        let next = fixture.completions.completions.count
        view.draw(view.bounds) // Delivery spends the AppKit invalidation, not the pending work.
        #expect(fixture.completions.completions.count == next)
        drawAtNextPresentationBoundary(view)
        try #require(fixture.completions.completions.count == next + 1)
        try fixture.completions.completePresentation(next)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 2)
        drawAtNextPresentationBoundary(view)
        #expect(fixture.completions.completions.count == next + 2)
    }

    @Test("native pressure retains the latest revision, not one draw per queued input")
    func viewResolvesNativePressure() async throws {
        let fixture = try makeNativeViewFixture()
        defer { fixture.window.contentView = nil }
        let view = fixture.view

        for frame in UInt32(1)...3 {
            _ = try commitScrollFrame(fixture.dispatcher, frameSeq: frame, anchorTop: 10)
            drawAtNextPresentationBoundary(view)
        }
        try #require(fixture.completions.completions.count == 3)
        try #require(view.inFlightNativePresentationCountForTesting == 3)

        for frame in UInt32(4)...6 {
            let input = fixture.dispatcher.latency.stamp()
            _ = try commitScrollFrame(fixture.dispatcher, frameSeq: frame, anchorTop: frame + 7, inputSeq: input)
            drawAtNextPresentationBoundary(view)
            #expect(fixture.completions.completions.count == 3)
            #expect(fixture.dispatcher.capturePresentationInputSeq() == input)
        }

        fixture.completions.fail(0)
        try await #require(view.pendingRedrawRetryForTesting).value
        drawAtNextPresentationBoundary(view)
        try #require(fixture.completions.completions.count == 4)
        #expect(fixture.dispatcher.capturePresentationInputSeq() == 0)
        try fixture.completions.completePresentation(3)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 6)

        fixture.completions.fail(1)
        fixture.completions.fail(2)
        drawAtNextPresentationBoundary(view)
        #expect(fixture.completions.completions.count == 5)
        #expect(view.inFlightNativePresentationCountForTesting == 0)
    }

    @Test("drawable credit refusal restores the newest demand without waiting for fresh input")
    func drawablePressureRedrawsLatest() async throws {
        let fixture = try makeNativeViewFixture()
        defer { fixture.window.contentView = nil }
        let view = fixture.view
        for frame in UInt32(1)...3 {
            _ = try commitScrollFrame(fixture.dispatcher, frameSeq: frame, anchorTop: 10)
            drawAtNextPresentationBoundary(view)
        }
        try #require(fixture.completions.completions.count == 3)

        fixture.completions.complete(0)
        fixture.completions.complete(1)
        try #require(fixture.completions.completions.count == 5)
        fixture.completions.complete(2)
        #expect(fixture.completions.completions.count == 5, "No third drawable credit is available")
        fixture.completions.complete(3)
        try await #require(view.pendingRedrawRetryForTesting).value
        drawAtNextPresentationBoundary(view)
        try #require(fixture.completions.completions.count == 6)
        try fixture.completions.completePresentation(5)
        fixture.completions.complete(4)

        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 3)
        #expect(view.inFlightNativePresentationCountForTesting == 0)
        drawAtNextPresentationBoundary(view)
        #expect(fixture.completions.completions.count == 7)
    }

    @Test("persistent refusal parks after one retry and a later real change can recover")
    func permanentRefusalDoesNotSpin() async throws {
        let fixture = try makeNativeViewFixture()
        defer { fixture.window.contentView = nil }
        let view = fixture.view
        let provider = view.drawableProvider
        view.drawableProvider = { nil }
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 1, anchorTop: 10)
        view.draw(view.bounds)
        try #require(fixture.completions.completions.count == 1)
        fixture.completions.complete(0)
        try await #require(view.pendingRedrawRetryForTesting).value
        drawAtNextPresentationBoundary(view)
        try #require(fixture.completions.completions.count == 2)
        fixture.completions.complete(1)

        #expect(view.pendingRedrawRetryForTesting == nil)
        for _ in 0..<3 { drawAtNextPresentationBoundary(view) }
        #expect(fixture.completions.completions.count == 2)

        view.drawableProvider = provider
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 2, anchorTop: 11)
        drawAtNextPresentationBoundary(view)
        try fixture.completions.completePresentation(2)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 2)
    }

    @Test("a refused superseded attempt cannot rearm an already presented revision")
    func supersededRefusalIsInert() throws {
        let fixture = try makeNativeViewFixture()
        defer { fixture.window.contentView = nil }

        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 1, anchorTop: 10)
        fixture.view.draw(fixture.view.bounds)
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 2, anchorTop: 11)
        drawAtNextPresentationBoundary(fixture.view)
        try fixture.completions.completePresentation(1)

        fixture.completions.fail(0)
        #expect(fixture.view.pendingRedrawRetryForTesting == nil)
        drawAtNextPresentationBoundary(fixture.view)
        #expect(fixture.completions.completions.count == 3)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 2)
    }

    enum ExposureTransition: CaseIterable {
        case hidden, occluded, detached, sleep
    }

    @Test("suspension fences a queued copy and exposure presents the latest snapshot once",
          arguments: ExposureTransition.allCases)
    func exposureRetiresOldCopy(_ transition: ExposureTransition) throws {
        let fixture = try makeNativeViewFixture()
        defer { fixture.window.contentView = nil }
        let view = fixture.view
        func occlude(_ occluded: Bool) {
            fixture.window.controlledOcclusionState = occluded ? [] : .visible
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: fixture.window)
        }

        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 1, anchorTop: 10)
        view.draw(view.bounds)
        try fixture.completions.completePresentation(0)
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 2, anchorTop: 11)
        drawAtNextPresentationBoundary(view)
        try #require(fixture.completions.completions.count == 3)
        fixture.completions.complete(2)
        try #require(fixture.completions.completions.count == 4)

        switch transition {
        case .hidden: view.isHidden = true
        case .occluded: occlude(true)
        case .detached: fixture.window.contentView = nil
        case .sleep: view.pauseForScreenSleep()
        }
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 3, anchorTop: 12)
        drawAtNextPresentationBoundary(view)
        fixture.completions.complete(3)
        #expect(fixture.completions.completions.count == 4)
        #expect(fixture.completions.presentationCount == 1)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 1)

        switch transition {
        case .hidden: view.isHidden = false
        case .occluded: occlude(false)
        case .detached: fixture.window.contentView = view
        case .sleep: view.resumeAfterScreenWake()
        }
        drawAtNextPresentationBoundary(view)
        try fixture.completions.completePresentation(4)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 3)

        occlude(false) // A repeated availability callback isn't a second exposure.
        drawAtNextPresentationBoundary(view)
        #expect(fixture.completions.completions.count == 6)

        // A genuine exposure alone repaints even though the same snapshot is already visible.
        view.isHidden = true
        view.isHidden = false
        drawAtNextPresentationBoundary(view)
        try fixture.completions.completePresentation(6)
        #expect(fixture.completions.presentationCount == 3)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 3)
    }

    @Test("a cancelled retry cannot consume its replacement across reconnect")
    func cancelledRetryCannotEraseReplacement() async throws {
        let fixture = try makeNativeViewFixture()
        defer { fixture.window.contentView = nil }
        let view = fixture.view
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 1, anchorTop: 10)
        view.draw(view.bounds)
        try #require(fixture.completions.completions.count == 1)
        fixture.completions.complete(0) // Leave a copy outstanding on the retired connection.
        try #require(fixture.completions.completions.count == 2)
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 2, anchorTop: 11)
        drawAtNextPresentationBoundary(view)
        try #require(fixture.completions.completions.count == 3)
        fixture.completions.fail(2)
        let retiredRetry = try #require(view.pendingRedrawRetryForTesting)

        view.invalidateConnection()
        fixture.dispatcher.replaceConnection(with: 2)
        view.installConnectionEncoder(ClosureOutboundActionEncoder { _ in .accepted })
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 1, anchorTop: 33)
        drawAtNextPresentationBoundary(view)
        try #require(fixture.completions.completions.count == 4)
        fixture.completions.fail(3)
        let activeRetry = try #require(view.pendingRedrawRetryForTesting)
        fixture.completions.complete(1)
        #expect(fixture.completions.presentationCount == 0)

        await retiredRetry.value
        await activeRetry.value
        drawAtNextPresentationBoundary(view)
        try fixture.completions.completePresentation(4)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.activeSurface?.content.scrollPresentation?.anchorTop == 33)
    }

    @Test("a real geometry change fences old pixels and repaints the same committed revision",
          arguments: [false, true])
    func geometryRepaintsWithoutEditorCommit(scaleChange: Bool) throws {
        let fixture = try makeNativeViewFixture()
        defer { fixture.window.contentView = nil }
        let view = fixture.view
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 1, anchorTop: 10)
        view.draw(view.bounds)
        try #require(fixture.completions.completions.count == 1)
        fixture.completions.complete(0)
        try #require(fixture.completions.completions.count == 2)

        if scaleChange {
            view.displayConfigurationChanged(newScale: fixture.window.backingScaleFactor + 1, sendDimensions: false)
        } else {
            view.setFrameSize(NSSize(width: view.frame.width - 1, height: view.frame.height))
            view.drawableSize = CGSize(width: view.drawableSize.width - 1, height: view.drawableSize.height)
        }
        fixture.completions.complete(1)
        #expect(fixture.completions.presentationCount == 0)

        drawAtNextPresentationBoundary(view)
        try fixture.completions.completePresentation(2)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 1)
        drawAtNextPresentationBoundary(view)
        #expect(fixture.completions.completions.count == 4)
    }

    @Test("ordinary insert callbacks are inert until commit, while marked updates and clears draw locally",
          arguments: [false, true])
    func imeRedrawIsMarkedOnly(searchClosed: Bool) throws {
        let spy = SpyEncoder()
        let fixture = try makeNativeViewFixture(encoder: spy)
        defer { fixture.window.contentView = nil }
        let view = fixture.view
        let gui = fixture.dispatcher.guiState
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 1, anchorTop: 10)
        view.draw(view.bounds)
        try fixture.completions.completePresentation(0)
        // Search keeps the editor responder. Supply its committed focus owner as the app does;
        // a composition with no owner is correctly rejected even while search chrome is visible.
        view.focusPolicy.focusOwnerDidChange(.init(responder: 0, surface: 0, windowID: 1, generation: 1))
        gui.minibufferState.mode = .searchForward
        gui.minibufferState.visible = true

        let replacement = NSRange(location: NSNotFound, length: 0)
        view.insertText("a", replacementRange: replacement)
        drawAtNextPresentationBoundary(view)
        #expect(fixture.completions.completions.count == 2)
        #expect(spy.keyPressCalls.last?.codepoint == 0x61)

        func markAccent() {
            view.setMarkedText("´", selectedRange: NSRange(location: 1, length: 0), replacementRange: replacement)
        }
        markAccent()
        drawAtNextPresentationBoundary(view)
        try fixture.completions.completePresentation(2)
        #expect(view.hasMarkedText())

        markAccent()
        drawAtNextPresentationBoundary(view)
        #expect(fixture.completions.completions.count == 4)

        if searchClosed { gui.minibufferState.visible = false }
        view.insertText("é", replacementRange: replacement)
        #expect(!view.hasMarkedText())
        drawAtNextPresentationBoundary(view)
        try fixture.completions.completePresentation(4)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 1)
        #expect(spy.keyPressCalls.map(\.codepoint) == (searchClosed ? [0x61] : [0x61, 0xE9]))
    }

    @Test("preedit ink updates and clears at the actual caret without escaping its pane or reaching BEAM",
          arguments: [CGFloat(1), CGFloat(2)])
    func imePreeditDrawsPixels(scale: CGFloat) async throws {
        let spy = SpyEncoder()
        let realGPU = QueuedCompletionCoordinator()
        var drawable: CAMetalDrawable?
        let fixture = try makeNativeViewFixture(encoder: spy, configure: { factories in
            factories.observeCompletion = { realGPU.observeCompletion($0, $1) }
            factories.present = { drawable = $0; $0.present() }
        })
        defer { fixture.window.contentView = nil }
        let view = fixture.view
        view.setCursorAnimationEnabled(false)
        view.scrollerStyleDidChange(alwaysShowsScrollbar: true)
        view.displayConfigurationChanged(newScale: scale, sendDimensions: false)
        _ = view.fontManager.setPrimaryFont(view.fontManager.configuration.withScale(scale))
        view.coreTextRenderer.setupRenderers(fontManager: view.fontManager)
        let queue = try #require(view.coreTextRenderer.device.makeCommandQueue())
        let paneCols: UInt16 = 32
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 1, anchorTop: 10, paneCols: paneCols,
                                  cursorRow: 3, cursorCol: paneCols - 5, cursorShape: .beam)
        view.focusPolicy.focusOwnerDidChange(.init(responder: 0, surface: 0, windowID: 1, generation: 1))

        func drawImage() async throws -> ReadbackImage {
            drawable = nil
            drawAtNextPresentationBoundary(view)
            try #require(view.inFlightNativePresentationCountForTesting == 1)
            await realGPU.waitForPending(1)
            realGPU.flushFirst()
            try #require(view.inFlightNativePresentationCountForTesting == 1)
            await realGPU.waitForPending(1)
            realGPU.flushFirst()
            let texture = try #require(drawable?.texture)
            return try #require(await OffscreenReadback.read(texture: texture, queue: queue))
        }

        let baseline = try await drawImage()
        // The committed caret is in otherwise empty columns on the fourth row.
        let x = Int((CGFloat(paneCols - 5) * view.cellWidth * scale).rounded())
        let y = Int((3 * view.cellHeight * scale).rounded())
        let rowBottom = Int(ceil(4 * view.cellHeight * scale))
        let paneRight = Int(ceil(CGFloat(paneCols) * view.cellWidth * scale))
        try #require(x + 2 < paneRight && rowBottom < baseline.height && paneRight < baseline.width)

        let noReplacement = NSRange(location: NSNotFound, length: 0)
        func mark(_ text: String) {
            view.setMarkedText(text, selectedRange: NSRange(location: 1, length: 2), replacementRange: noReplacement)
        }
        mark("漢字漢字漢字漢字")
        let first = try await drawImage()
        mark("iiiiiiiiii")
        let second = try await drawImage()
        #expect(view.hasMarkedText())

        func changedPixels(_ a: ReadbackImage, _ b: ReadbackImage, xRange: Range<Int>, yRange: Range<Int>) -> Int {
            yRange.reduce(0) { count, py in
                count + xRange.count(where: { px in a.pixel(x: px, y: py) != b.pixel(x: px, y: py) })
            }
        }
        let glyphStart = x + Int(ceil(view.cellWidth * scale))
        #expect(changedPixels(baseline, first, xRange: glyphStart..<paneRight, yRange: y..<rowBottom) > 10)
        #expect(changedPixels(first, second, xRange: glyphStart..<paneRight, yRange: y..<rowBottom) > 10)
        #expect(changedPixels(baseline, first, xRange: paneRight..<baseline.width, yRange: y..<rowBottom) == 0)
        #expect(changedPixels(baseline, first, xRange: 0..<x, yRange: y..<rowBottom) == 0)
        #expect(changedPixels(baseline, first, xRange: x..<paneRight, yRange: rowBottom..<baseline.height) == 0)

        mark("")
        let cleared = try await drawImage()
        #expect(!view.hasMarkedText())
        #expect(changedPixels(baseline, cleared, xRange: 0..<baseline.width, yRange: 0..<baseline.height) == 0)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 1)
        #expect(!spy.actions.contains { action in
            switch action {
            case .keyPress, .textCommit: true
            default: false
            }
        })
    }

    @Test("duplicate Agent visibility changes cannot retire the replacement during its drawable copy")
    func duplicateAgentVisibilityIsInert() throws {
        let fixture = try makeNativeViewFixture()
        defer { fixture.window.contentView = nil }
        let view = fixture.view
        view.setAgentChatVisible(true)
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 1, anchorTop: 10)
        view.draw(view.bounds)
        try #require(fixture.completions.completions.count == 1)

        view.setAgentChatVisible(false)
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 2, anchorTop: 11)
        drawAtNextPresentationBoundary(view)
        try #require(fixture.completions.completions.count == 2)
        view.setAgentChatVisible(false)
        fixture.completions.complete(1)
        try #require(fixture.completions.completions.count == 3)
        view.setAgentChatVisible(false)
        fixture.completions.complete(2)

        fixture.completions.complete(0)
        #expect(fixture.completions.presentationCount == 1)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 2)
        drawAtNextPresentationBoundary(view)
        #expect(fixture.completions.completions.count == 3)
    }

    @Test("a local trackpad change presents before its echo and stays put without another draw on release")
    func trackpadRedrawsWithoutCommit() throws {
        let fixture = try makeNativeViewFixture()
        defer { fixture.window.contentView = nil }
        let view = fixture.view
        view.setCursorAnimationEnabled(false)
        view.scrollerStyleDidChange(alwaysShowsScrollbar: true)
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 1, anchorTop: 10)
        view.draw(view.bounds)
        try fixture.completions.completePresentation(0)

        let point = view.convert(NSPoint(x: view.cellWidth * 8, y: view.cellHeight * 6), to: nil)
        view.scrollWheel(with: preciseScrollEvent(window: fixture.window, locationInWindow: point,
                                                 deltaY: -view.cellHeight / 2, phase: .began))
        drawAtNextPresentationBoundary(view)
        try fixture.completions.completePresentation(2)
        let presented = try #require(fixture.dispatcher.visibleEditorPresentation)
        #expect(presented.snapshot.frameSeq == 1)
        #expect((presented.localTransform?.offset.y ?? 0) > 0)

        view.scrollWheel(with: preciseScrollEvent(window: fixture.window, locationInWindow: point, deltaY: 0, phase: .ended))
        drawAtNextPresentationBoundary(view)
        #expect(fixture.completions.completions.count == 4)
        view.invalidateLocalPresentation()
        drawAtNextPresentationBoundary(view)
        try fixture.completions.completePresentation(4)
        #expect(fixture.dispatcher.visibleEditorPresentation?.localTransform == presented.localTransform)
        drawAtNextPresentationBoundary(view)
        #expect(fixture.completions.completions.count == 6)
    }
}
