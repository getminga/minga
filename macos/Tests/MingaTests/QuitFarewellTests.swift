import Foundation
import MingaCore
import Testing

@Suite("Quit farewell")
@MainActor
struct QuitFarewellTests {
    @Test("the farewell starts at approval, and the app closes when the later core exit arrives")
    func slowCoreExit() {
        let fixture = Fixture()
        fixture.farewell.begin()
        #expect(fixture.events == ["show"])
        fixture.runTimer()
        fixture.runTimer()
        #expect(fixture.events == ["show", "fade"])

        fixture.farewell.complete { fixture.events.append("close") }
        #expect(fixture.events == ["show", "fade", "close"])
    }

    @Test("a core that exits first waits for the farewell to finish")
    func fastCoreExit() {
        let fixture = Fixture()
        fixture.farewell.begin()
        fixture.farewell.complete { fixture.events.append("close") }
        fixture.runTimer()
        #expect(fixture.events == ["show", "fade"])
        fixture.runTimer()
        #expect(fixture.events == ["show", "fade", "close"])
    }

    @Test("a quit that never began a farewell says it before closing")
    func completeStartsFarewell() {
        let fixture = Fixture()
        fixture.farewell.complete { fixture.events.append("close") }
        #expect(fixture.events == ["show"])
        fixture.runTimer()
        fixture.runTimer()
        #expect(fixture.events == ["show", "fade", "close"])
    }

    @Test("a withdrawn approval restores the window, and its timers cannot fade the next attempt")
    func cancelRetiresTimers() {
        let fixture = Fixture()
        fixture.farewell.begin()
        fixture.farewell.complete { fixture.events.append("close") }
        fixture.farewell.cancel()
        #expect(fixture.events == ["show", "restore"])

        fixture.farewell.begin()
        fixture.runTimer()
        #expect(fixture.events == ["show", "restore", "show"])
        fixture.runTimer()
        #expect(fixture.events == ["show", "restore", "show", "fade"])
    }

    @Test("a window that already faded comes back when the approval is withdrawn")
    func cancelAfterFade() {
        let fixture = Fixture()
        fixture.farewell.begin()
        fixture.runTimer()
        fixture.runTimer()
        fixture.farewell.cancel()
        #expect(fixture.events == ["show", "fade", "restore"])
    }

    @Test("without a visible window the app closes at once")
    func noWindow() {
        let fixture = Fixture(hasWindow: false)
        fixture.farewell.begin()
        fixture.farewell.complete { fixture.events.append("close") }
        #expect(fixture.events == ["close"])
    }

    @Test("Reduce Motion keeps the line and skips the fade")
    func reduceMotion() {
        let fixture = Fixture(fadeDuration: 0)
        fixture.farewell.complete { fixture.events.append("close") }
        fixture.runTimer()
        fixture.runTimer()
        #expect(fixture.events == ["show", "close"])
    }

    @MainActor
    private final class Fixture {
        var events: [String] = []
        private var timers: [@MainActor @Sendable () -> Void] = []
        private let hasWindow: Bool
        private let fadeDuration: TimeInterval
        private(set) lazy var farewell = QuitFarewell(
            fadeDuration: { [fadeDuration] in fadeDuration },
            show: { [unowned self] in
                if hasWindow { events.append("show") }
                return hasWindow
            },
            fade: { [unowned self] _ in events.append("fade") },
            restore: { [unowned self] in events.append("restore") },
            schedule: { [unowned self] _, action in timers.append(action) }
        )

        init(hasWindow: Bool = true, fadeDuration: TimeInterval = 0.3) {
            self.hasWindow = hasWindow
            self.fadeDuration = fadeDuration
        }

        func runTimer() { timers.removeFirst()() }
    }
}
