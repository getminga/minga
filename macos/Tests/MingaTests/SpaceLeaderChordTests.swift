import MingaCore
@testable import MingaUI
import Testing

@Suite("Space leader physical gesture detector")
@MainActor
struct SpaceLeaderChordTests {
    @Test("Space stays pending for the entire physical hold and release types a single tap")
    func holdAndTap() {
        var detector = SpaceLeaderChord()
        #expect(detector.spaceDown(isRepeat: false) == .begin)
        #expect(detector.phase == .pending)
        #expect(detector.spaceUp() == .tap)
        #expect(detector.spaceUp() == .consumed)
    }

    @Test("A chord consumes the held Space, including late hardware repeats and release")
    func chord() {
        var detector = SpaceLeaderChord()
        #expect(detector.spaceDown(isRepeat: false) == .begin)
        #expect(detector.keyDown(codepoint: 0x41, modifiers: 1) == .chord(codepoint: 0x41, modifiers: 1))
        #expect(detector.spaceDown(isRepeat: true) == .consumed)
        #expect(detector.keyDown(codepoint: 0x66, modifiers: 0) == .passThrough)
        #expect(detector.spaceUp() == .consumed)
    }

    @Test("Hardware repeat commits the held space and first repeat, then stays literal until release")
    func repeatSpaces() {
        var detector = SpaceLeaderChord()
        #expect(detector.spaceDown(isRepeat: false) == .begin)
        #expect(detector.spaceDown(isRepeat: true) == .repeatInitial)
        #expect(detector.spaceDown(isRepeat: true) == .repeatNext)
        #expect(detector.spaceUp() == .cancel)
        #expect(detector.phase == .idle)
    }

    @Test("Typing another key after repeat is ordinary input, not a chord")
    func repeatThenKey() {
        var detector = SpaceLeaderChord()
        _ = detector.spaceDown(isRepeat: false)
        _ = detector.spaceDown(isRepeat: true)
        #expect(detector.keyDown(codepoint: 0x66, modifiers: 0) == .passThrough)
        #expect(detector.spaceDown(isRepeat: true) == .consumed)
        #expect(detector.spaceUp() == .consumed)
    }

    @Test("Two physical taps resolve separately")
    func doubleSpace() {
        var detector = SpaceLeaderChord()
        for _ in 0..<2 {
            #expect(detector.spaceDown(isRepeat: false) == .begin)
            #expect(detector.spaceUp() == .tap)
        }
    }

    @Test("Cancellation suppresses repeats and release but not the next physical press")
    func interrupt() {
        for repeating in [false, true] {
            var detector = SpaceLeaderChord()
            _ = detector.spaceDown(isRepeat: false)
            if repeating { _ = detector.spaceDown(isRepeat: true) }
            #expect(detector.cancel() == .cancel)
            #expect(detector.spaceDown(isRepeat: true) == .consumed)
            #expect(detector.spaceUp() == .consumed)
            #expect(detector.spaceDown(isRepeat: false) == .begin)
            #expect(detector.spaceUp() == .tap)
        }
    }

    @Test("Repeat of a non-intercepted press remains ordinary input")
    func uninterceptedRepeat() {
        var detector = SpaceLeaderChord()
        #expect(detector.spaceDown(isRepeat: true) == .passThrough)
        #expect(detector.keyDown(codepoint: 0x66, modifiers: 0) == .passThrough)
        #expect(detector.spaceUp() == .consumed)
    }
}
