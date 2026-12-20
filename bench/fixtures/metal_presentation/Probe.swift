
// Appended to the private copy of VisibleResponse.swift, never a member of an app target.
extension EditorNSView: @MainActor CAMetalDisplayLinkDelegate {}

/// Exactly one editor in a run. Only a key with an accepted, echoed sequence can take the early route.
@MainActor enum MetalProbe {
    enum Arm: String { case base, direct, link, early }
    struct Refused: Error {}
    static let arm: Arm = {
        guard let name = ProcessInfo.processInfo.environment["METAL_ARM"], let arm = Arm(rawValue: name) else {
            preconditionFailure("Not launched by the private benchmark")
        }
        return arm
    }()
    static let exercise = ProcessInfo.processInfo.environment["METAL_EXERCISE"] == "1"
    static var key: UInt32 = 0
    static var ticked = false
    static var earlyAvailable = true
    static var current = 0
    static var route = ""
    private static var revision = 0
    private static var fault: String?
    private static weak var view: EditorNSView?
    private static var restore: Task<Void, Error>?

    static func demand(_ source: String, _ input: UInt32) -> Int {
        revision += 1
        VisibleTrace.record(.demand(revision: revision, source: source, input: input))
        return revision
    }

    static func attempt(_ attempt: UInt64, inFlight: Int, held: Int) {
        VisibleTrace.record(.attempt(attempt: attempt, revision: current, route: route,
                                     inFlight: inFlight, held: held, firstTick: ticked))
    }

    static func acquire(_ attempt: UInt64, _ provide: () -> CAMetalDrawable?) -> CAMetalDrawable? {
        let start = CACurrentMediaTime()
        let drawable = inject("missing") ? nil : provide()
        VisibleTrace.record(.acquire(attempt: attempt, start: start, available: drawable != nil))
        return drawable
    }

    static func armFault(_ name: String?, editor: EditorNSView) {
        fault = name
        view = editor
    }

    static func inject(_ name: String) -> Bool {
        guard fault == name else { return false }
        fault = nil
        VisibleTrace.record(.injected(name: name, revision: current))
        if name == "busy" {
            // Deny one drawable credit, then drive the real capacity retry callback.
            restore = Task {
                try await Task.sleep(for: .milliseconds(40))
                view?.coreTextRenderer.onPresentationCapacityAvailable?()
            }
        }
        return true
    }

    static func afterSubmission(_ editor: EditorNSView) {
        guard let window = editor.window else { return }
        if inject("resize") {
            let frame = window.frame
            window.setFrame(frame.insetBy(dx: 32, dy: 16), display: true)
            restore = Task {
                try await Task.sleep(for: .milliseconds(100))
                window.setFrame(frame, display: true)
            }
        } else if inject("hide") {
            editor.isHidden = true
            restore = Task {
                try await Task.sleep(for: .milliseconds(100))
                editor.isHidden = false
                window.makeFirstResponder(editor)
            }
        }
    }

    static func checkpoint(_ phase: String, _ editor: EditorNSView) {
        let renderer = editor.coreTextRenderer
        VisibleTrace.record(.checkpoint(phase: phase, inFlight: renderer.inFlightPresentationCount,
                                        held: renderer.unpresentedDrawableCount,
                                        cpu: clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)))
    }

    static func idle(_ editor: EditorNSView) async throws {
        checkpoint("idle-start", editor)
        try await Task.sleep(for: .seconds(2))
        checkpoint("idle-end", editor)
    }

    static func checkRecovery(_ name: String?, editor: EditorNSView) async throws {
        guard let name else { return }
        guard fault == nil else { throw Failure("Fault never reached: \(name)") }
        try await restore?.value
        restore = nil
        checkpoint(name, editor)
        // Measure spontaneous recovery *before* asking for the same state again.
        editor.renderFrame()
        try await Task.sleep(for: .milliseconds(220))
        checkpoint("redraw-" + name, editor)
    }
}
