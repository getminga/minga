import MingaCore
import MingaProtocol
import MingaRustCore
@testable import MingaUI
import Observation
import Synchronization
import Testing

@Suite("GUI frame routing")
struct GUIFrameRoutingTests {
    @Test("direct shell and overlay updates preserve 65,536-row resident storage")
    @MainActor func directUpdatesPreserveResidentStorage() throws {
        var rows: [GUIVisualRow] = []
        rows.reserveCapacity(65_536)
        for index in 0..<65_536 {
            rows.append(GUIVisualRow(
                kind: .normal,
                rowId: UInt64(index + 1),
                bufLine: UInt32(index),
                contentHash: UInt32(index + 1),
                text: String(index),
                spans: []
            ))
        }
        let content = GUIWindowContent(
            windowId: 1,
            fullRefresh: true,
            cursorRow: 0,
            cursorCol: 0,
            cursorShape: .block,
            rows: rows,
            selection: nil,
            searchMatches: [],
            diagnosticUnderlines: [],
            documentHighlights: []
        )
        let gui = GUIState(windowContents: [1: try committed(content)])
        let original = try #require(gui.editorInput.windowContent(for: 1))

        let afterShell = try #require(gui.editorInput.windowContent(for: 1))
        #expect(afterShell === original)

        gui.completionState.update(
            visible: false,
            anchorRow: 0,
            anchorCol: 0,
            selectedIndex: 0,
            rawItems: [],
            documentation: []
        )
        let afterOverlay = try #require(gui.editorInput.windowContent(for: 1))
        #expect(afterOverlay === original)
    }

    @Test("Which-key transitions publish without borrowing an editor draw")
    @MainActor func whichKeyPublishesIndependently() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher)
        try #require(dispatcher.committedEditorSnapshot?.frameSeq == 1)
        var editorRequests = 0
        dispatcher.onFrameReady = { editorRequests += 1 }

        let whichKey = Wire.WhichKey(visible: true, path: "SPC", breadcrumb: [.init(key: "SPC", path: "SPC")],
                                     entries: [.init(kind: 0, key: "f", label: "Find file", icon: "file")])
        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher,
                     coreOnly: CoreFrameHarness.whichKey(whichKey))
        #expect(gui.whichKeyState.visible)
        harness.send(CoreFrameHarness.delta(frameSeq: 3, base: 2), to: dispatcher,
                     coreOnly: CoreFrameHarness.whichKey(.hidden))
        #expect(!gui.whichKeyState.visible)
        #expect(editorRequests == 0)
        #expect(dispatcher.committedEditorSnapshot?.frameSeq == 1)
    }

    @Test("semantic impact maps what the core reports a frame changed to the regions it redraws")
    func semanticImpact() throws {
        let cases: [(String, MingaFrameFacts, GUIFrameImpact)] = [
            ("keyframe", MingaFrameFacts(keyframe: true), [.editor, .editorOverlay]),
            ("resident rows and geometry", MingaFrameFacts(contentChanged: [1]), [.editor, .editorOverlay]),
            ("gutter", MingaFrameFacts(chromeChanged: [1]), [.editor, .editorOverlay]),
            ("line spacing", MingaFrameFacts(editorChanged: true, textMetricsChanged: true, lineSpacingX100: 120), [.editor, .editorOverlay]),
            ("cursor shape", MingaFrameFacts(editorChanged: true), .editor),
            ("nothing the editor draws", MingaFrameFacts(), [])
        ]

        for (name, facts, expected) in cases {
            #expect(GUIFrameImpact.impact(for: facts) == expected, Comment(rawValue: name))
        }
    }
}

@Suite("GUI frame presentation metrics")
struct GUIFramePresentationMetricsTests {
    @Test("pending native correlation is passive telemetry")
    @MainActor func pendingNativeCorrelationIsPassiveTelemetry() throws {
        let metrics = GUIFramePresentationMetrics()
        let notificationCount = Mutex(0)

        withObservationTracking {
            _ = metrics.expectedNativeDrawFrame(domain: .shell)
        } onChange: {
            notificationCount.withLock { $0 += 1 }
        }

        let frame = GUICommittedFrame(generation: 3, frameSeq: 5)
        metrics.beginCommitted(frame: frame, impact: .shell)

        #expect(notificationCount.withLock { $0 } == 0)
        #expect(try #require(metrics.expectedNativeDrawFrame(domain: .shell)) == frame)
    }

    @Test("stale native draw and availability callbacks cannot resolve a newer frame")
    @MainActor func staleNativeCallbacks() throws {
        let metrics = GUIFramePresentationMetrics()
        let first = GUICommittedFrame(generation: 7, frameSeq: 30)
        let second = GUICommittedFrame(generation: 7, frameSeq: 31)

        metrics.beginCommitted(frame: first, impact: .shell)
        let staleExpected = try #require(metrics.expectedNativeDrawFrame(domain: .shell))
        metrics.beginCommitted(frame: second, impact: .shell)
        let currentExpected = try #require(metrics.expectedNativeDrawFrame(domain: .shell))

        metrics.recordNativeDraw(domain: .shell, expectedFrame: staleExpected)
        metrics.discardNativeDraw(
            domain: .shell,
            outcome: .unavailable,
            expectedFrame: staleExpected
        )
        #expect(metrics.snapshot() == [
            .init(frame: first, domain: .shell, outcome: .superseded)
        ])

        metrics.recordNativeDraw(domain: .shell, expectedFrame: currentExpected)
        #expect(metrics.snapshot() == [
            .init(frame: first, domain: .shell, outcome: .superseded),
            .init(frame: second, domain: .shell, outcome: .nativeDraw)
        ])
    }

    @Test("reused frame sequences cannot resolve across BEAM generations")
    @MainActor func reusedFrameSequencesStayGenerationCorrelated() throws {
        let metrics = GUIFramePresentationMetrics()
        let stale = GUICommittedFrame(generation: 1, frameSeq: 30)
        let current = GUICommittedFrame(generation: 2, frameSeq: 30)

        metrics.beginCommitted(frame: stale, impact: .editor)
        metrics.beginCommitted(frame: current, impact: .editor)

        metrics.recordMetalSubmission(presentationFrame: stale)
        metrics.recordMetalPresented(presentationFrame: stale)
        metrics.discard(domain: .editor, outcome: .failed, frame: stale)
        #expect(metrics.snapshot() == [
            .init(frame: stale, domain: .editor, outcome: .superseded)
        ])

        metrics.recordMetalSubmission(presentationFrame: current)
        metrics.recordMetalPresented(presentationFrame: current)
        #expect(metrics.snapshot() == [
            .init(frame: stale, domain: .editor, outcome: .superseded),
            .init(frame: current, domain: .editor, outcome: .submitted),
            .init(frame: current, domain: .editor, outcome: .presented)
        ])
    }

    @Test("reused generation and sequence cannot resolve across connections")
    @MainActor func reusedIdentityStaysConnectionCorrelated() throws {
        let metrics = GUIFramePresentationMetrics()
        let old = GUICommittedFrame(connectionID: 1, generation: 7, frameSeq: 30)
        let replacement = GUICommittedFrame(connectionID: 2, generation: 7, frameSeq: 30)

        metrics.beginCommitted(frame: old, impact: .editor)
        metrics.replaceConnection()
        metrics.beginCommitted(frame: replacement, impact: .editor)

        metrics.recordMetalSubmission(presentationFrame: old)
        metrics.recordMetalPresented(presentationFrame: old)
        #expect(metrics.snapshot() == [
            .init(frame: old, domain: .editor, outcome: .connectionReplaced)
        ])

        metrics.recordMetalSubmission(presentationFrame: replacement)
        metrics.recordMetalPresented(presentationFrame: replacement)
        #expect(metrics.snapshot() == [
            .init(frame: old, domain: .editor, outcome: .connectionReplaced),
            .init(frame: replacement, domain: .editor, outcome: .submitted),
            .init(frame: replacement, domain: .editor, outcome: .presented),
        ])
    }

    @Test("successful native draw and Metal milestones keep committed frame identity")
    @MainActor func successfulOutcomes() throws {
        let frame = GUICommittedFrame(generation: 2, frameSeq: 8)
        #expect(try successfulOutcomeSamples() == [
            .init(frame: frame, domain: .shell, outcome: .nativeDraw),
            .init(frame: frame, domain: .editorOverlay, outcome: .nativeDraw),
            .init(frame: frame, domain: .windowOverlay, outcome: .nativeDraw),
            .init(frame: frame, domain: .editor, outcome: .submitted),
            .init(frame: frame, domain: .editor, outcome: .presented)
        ])
    }

    @Test("superseded hidden unavailable and failed samples remain distinct")
    @MainActor func discardedOutcomes() {
        let first = GUICommittedFrame(generation: 1, frameSeq: 1)
        let second = GUICommittedFrame(generation: 1, frameSeq: 2)
        #expect(discardedOutcomeSamples() == [
            .init(frame: first, domain: .shell, outcome: .superseded),
            .init(frame: second, domain: .shell, outcome: .hidden),
            .init(frame: first, domain: .editor, outcome: .unavailable),
            .init(frame: first, domain: .editorOverlay, outcome: .failed),
            .init(frame: first, domain: .windowOverlay, outcome: .superseded),
            .init(frame: first, domain: .editor, outcome: .connectionReplaced)
        ])
    }

    @Test("exercised metrics outcomes exactly match the declared outcome cases")
    @MainActor func outcomeCoverageIsExhaustive() throws {
        let exercised = Set((try successfulOutcomeSamples() + discardedOutcomeSamples()).map(\.outcome))
        #expect(exercised == Set(GUIFramePresentationMetrics.Outcome.allCases))
    }

    @MainActor
    private func successfulOutcomeSamples() throws -> [GUIFramePresentationMetrics.Sample] {
        let metrics = GUIFramePresentationMetrics()
        let frame = GUICommittedFrame(generation: 2, frameSeq: 8)

        metrics.beginCommitted(frame: frame, impact: .all)
        #expect(metrics.snapshot().isEmpty)

        let shell = try #require(metrics.expectedNativeDrawFrame(domain: .shell))
        let editorOverlay = try #require(metrics.expectedNativeDrawFrame(domain: .editorOverlay))
        let windowOverlay = try #require(metrics.expectedNativeDrawFrame(domain: .windowOverlay))
        metrics.recordNativeDraw(domain: .shell, expectedFrame: shell)
        metrics.recordNativeDraw(domain: .editorOverlay, expectedFrame: editorOverlay)
        metrics.recordNativeDraw(domain: .windowOverlay, expectedFrame: windowOverlay)
        metrics.recordMetalSubmission(
            presentationFrame: GUICommittedFrame(generation: 1, frameSeq: frame.frameSeq)
        )
        #expect(metrics.snapshot().count == 3)

        metrics.recordMetalSubmission(presentationFrame: frame)
        metrics.recordMetalPresented(presentationFrame: frame)
        return metrics.snapshot()
    }

    @MainActor
    private func discardedOutcomeSamples() -> [GUIFramePresentationMetrics.Sample] {
        let metrics = GUIFramePresentationMetrics()
        let first = GUICommittedFrame(generation: 1, frameSeq: 1)
        let second = GUICommittedFrame(generation: 1, frameSeq: 2)

        metrics.beginCommitted(frame: first, impact: .all)
        metrics.beginCommitted(frame: second, impact: .shell)
        metrics.discard(domain: .shell, outcome: .hidden, frame: second)
        metrics.discard(domain: .editor, outcome: .unavailable, frame: first)
        metrics.discard(domain: .editorOverlay, outcome: .failed, frame: first)
        metrics.discard(domain: .windowOverlay, outcome: .superseded, frame: first)
        metrics.beginCommitted(frame: first, impact: .editor)
        metrics.replaceConnection()
        return metrics.snapshot()
    }
}
