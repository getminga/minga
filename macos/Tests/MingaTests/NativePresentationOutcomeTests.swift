import Foundation
import Metal
import MingaCore
@testable import MingaUI
import Testing

@MainActor
@Suite("Native presentation outcomes")
struct NativePresentationOutcomeTests {
    enum Refusal: CaseIterable {
        case renderCompletion, missingDrawable, copySubmission, copyCompletion, handoff
    }

    private enum InjectedFailure: Error { case refused }

    @Test("an asynchronous refusal reports once after its credits and lease retire", arguments: Refusal.allCases)
    func asyncRefusalNotifiesAfterRetirement(_ refusal: Refusal) throws {
        let attempt = try PresentationAttempts { factories in
            switch refusal {
            case .copySubmission:
                factories.prePresentationSubmit = { _ in throw InjectedFailure.refused }
            case .handoff:
                factories.present = { _ in throw InjectedFailure.refused }
            default:
                break
            }
        }

        try #require(attempt.draw(1, providesDrawable: refusal != .missingDrawable) == .submitted)
        #expect(attempt.events.isEmpty)
        try attempt.complete(0, succeeds: refusal != .renderCompletion)
        if refusal == .copyCompletion || refusal == .handoff {
            #expect(attempt.events.isEmpty)
            #expect(attempt.renderer.unpresentedDrawableCount == 1)
            try attempt.complete(1, succeeds: refusal != .copyCompletion)
        }

        #expect(attempt.events == [.leaseFinished(1), .refused(1, slots: 0, drawables: 0)])
        #expect(attempt.drawables.allSatisfy { $0.presentCount == 0 })
        #expect(attempt.renderer.lastCompletedPresentationGeneration == 0)
    }

    @Test("an immediate refusal only finishes its lease and reopening both pools emits one capacity wakeup")
    func synchronousRefusalsKeepFailureAndCapacitySeparate() throws {
        var shouldRefuse = true
        let attempt = try PresentationAttempts { factories in
            factories.preSubmit = { _ in
                if shouldRefuse { throw InjectedFailure.refused }
            }
        }
        #expect(attempt.draw(1) == .failed)
        #expect(attempt.renderer.inFlightPresentationCount == 0)

        shouldRefuse = false
        try #require(attempt.draw(2) == .submitted)
        try #require(attempt.draw(3) == .submitted)
        try #require(attempt.draw(4) == .submitted)
        #expect(attempt.draw(5) == .deferredCapacity)
        #expect(attempt.events == [.leaseFinished(1), .leaseFinished(5)])

        try attempt.complete(0)
        try attempt.complete(1)
        try attempt.complete(3)
        #expect(attempt.events == [
            .leaseFinished(1), .leaseFinished(5), .capacity(slots: 2, drawables: 1), .leaseFinished(2)
        ])

        try attempt.complete(4)
        try attempt.complete(2)
        try attempt.complete(5)
        #expect(attempt.drawables.map(\.presentCount) == [1, 1, 1])
        #expect(attempt.events.suffix(2) == [.leaseFinished(3), .leaseFinished(4)])
    }

    @Test("a newer handoff fences older completions before drawable acquisition or failure delivery")
    func newerHandoffFencesOlderCompletions() throws {
        let attempt = try PresentationAttempts()
        try #require(attempt.draw(1) == .submitted)
        try attempt.complete(0)
        try #require(attempt.draw(2) == .submitted)
        try #require(attempt.draw(3) == .submitted)
        try attempt.complete(3)
        try attempt.complete(4)

        try attempt.complete(1, succeeds: false)
        try attempt.complete(2)

        #expect(attempt.events == [
            .capacity(slots: 2, drawables: 1), .leaseFinished(3), .leaseFinished(1), .leaseFinished(2)
        ])
        #expect(attempt.drawables.map(\.presentCount) == [0, 1])
        #expect(attempt.renderer.lastNativePresentationFailure == nil)
        #expect(attempt.renderer.inFlightPresentationCount == 0)
        #expect(attempt.renderer.unpresentedDrawableCount == 0)
    }

    enum Retirement: CaseIterable { case view, configuration }

    @Test("retiring the view or rebuilding the renderer leaves only the copy's credit and lease cleanup",
          arguments: Retirement.allCases, [false, true])
    func retiredCopyCannotHandOffOrRequestRetry(_ retirement: Retirement, succeeds: Bool) throws {
        let attempt = try PresentationAttempts()
        var viewIsCurrent = true
        try #require(attempt.draw(1, isCurrent: { viewIsCurrent }) == .submitted)
        try attempt.complete(0)

        switch retirement {
        case .view: viewIsCurrent = false
        case .configuration: attempt.renderer.setupRenderers(fontManager: attempt.font)
        }
        try attempt.complete(1, succeeds: succeeds)

        #expect(attempt.events == [.leaseFinished(1)])
        #expect(attempt.drawables.map(\.presentCount) == [0])
        #expect(attempt.renderer.lastNativePresentationFailure == nil)
        #expect(attempt.renderer.inFlightPresentationCount == 0)
        #expect(attempt.renderer.unpresentedDrawableCount == 0)
    }
}

@MainActor
private final class PresentationAttempts {
    enum Event: Equatable {
        case leaseFinished(UInt32)
        case refused(UInt32, slots: Int, drawables: Int)
        case capacity(slots: Int, drawables: Int)
    }

    private final class Completions {
        typealias Delivery = @MainActor @Sendable (Bool, Int) -> Void
        var pending: [Delivery?] = []
    }

    let renderer: CoreTextMetalRenderer
    let font: FontManager
    private let completions: Completions
    private(set) var drawables: [ReadbackDrawable] = []
    private(set) var events: [Event] = []

    init(configure: (inout NativeRenderFactories) -> Void = { _ in }) throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let font = FontManager(name: "Menlo", size: 13, scale: 1)
        let completions = Completions()
        var factories = offscreenNativeTestFactories()
        factories.observeCompletion = { _, deliver in completions.pending.append(deliver) }
        factories.reportFailure = { _ in }
        configure(&factories)
        self.renderer = try #require(makeOffscreenRenderer(device: device, factories: factories, fontManager: font))
        self.font = font
        self.completions = completions
        renderer.onPresentationCapacityAvailable = { [weak self] in
            guard let self else { return }
            events.append(.capacity(slots: renderer.inFlightPresentationCount, drawables: renderer.unpresentedDrawableCount))
        }
    }

    func draw(
        _ sequence: UInt32, providesDrawable: Bool = true,
        isCurrent: @escaping @MainActor () -> Bool = { true }
    ) -> NativeRenderSubmissionOutcome {
        renderer.render(
            snapshot: CommittedEditorSnapshot(
                generation: 1, frameSeq: sequence, frameState: FrameState(cols: 4, rows: 4),
                themeColors: nil, surfaces: [], activeWindowId: nil, metadata: .empty
            ),
            fontManager: font,
            drawableProvider: { [weak self] in
                guard let self, providesDrawable else { return nil }
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .bgra8Unorm_srgb, width: 64, height: 64, mipmapped: false
                )
                descriptor.usage = .renderTarget
                guard let texture = renderer.device.makeTexture(descriptor: descriptor) else {
                    Issue.record("Metal drawable texture unavailable")
                    return nil
                }
                let drawable = ReadbackDrawable(texture: texture)
                drawables.append(drawable)
                return drawable
            },
            viewportSize: CGSize(width: 64, height: 64), contentScale: 1,
            isPresentationCurrent: isCurrent,
            onPresentationFailed: { [weak self] in
                guard let self else { return }
                events.append(.refused(sequence, slots: renderer.inFlightPresentationCount, drawables: renderer.unpresentedDrawableCount))
            },
            onAttemptFinished: { [weak self] in self?.events.append(.leaseFinished(sequence)) }
        )
    }

    func complete(_ index: Int, succeeds: Bool = true) throws {
        let deliver = try #require(completions.pending.indices.contains(index) ? completions.pending[index] : nil)
        completions.pending[index] = nil
        let status: MTLCommandBufferStatus = succeeds ? .completed : .error
        deliver(succeeds, Int(status.rawValue))
    }
}
