/// Tests for the conversation's drag preview and the inline object fade (#5297).

import MingaCore
@testable import MingaUI
import Foundation
import Testing

@Suite("Conversation drop preview")
struct ConversationDropPreviewTests {
    private let caret = CGRect(x: 10, y: 20, width: 2, height: 18)

    private func files(_ names: String...) -> [DroppedFileCandidate] {
        names.map { DroppedFileCandidate(url: URL(fileURLWithPath: "/tmp/\($0)")) }
    }

    @Test("one image names the file and keeps the caret")
    func oneImage() {
        let preview = ConversationDropPreview(files: files("shot.PNG"), caret: caret)
        #expect(preview.verdict == .attach)
        #expect(preview.caption == "Drop to attach shot.PNG")
        #expect(preview.reason.isEmpty)
        #expect(preview.caret == caret)
    }

    @Test("several images are counted")
    func severalImages() {
        let preview = ConversationDropPreview(files: files("a.png", "b.webp"), caret: caret)
        #expect(preview.caption == "Drop to attach 2 images")
    }

    @Test("a promised image without a name yet reads as one image")
    func unnamedPromise() {
        let preview = ConversationDropPreview(files: [DroppedFileCandidate(name: nil, isImage: true)], caret: caret)
        #expect(preview.caption == "Drop to attach 1 image")
    }

    @Test("a drag where nothing attaches is refused, says why and has no caret")
    func refused() {
        let preview = ConversationDropPreview(files: files("notes.txt"), caret: caret)
        #expect(preview.verdict == .refused)
        #expect(!preview.attachesAnything)
        #expect(preview.caption == "Can't attach notes.txt")
        #expect(preview.reason == "· PNG, JPEG, GIF or WebP only")
        #expect(preview.caret == nil)
    }

    @Test("a mixed drag counts what attaches and what is skipped")
    func mixed() {
        let preview = ConversationDropPreview(files: files("a.png", "b.jpg", "notes.txt"), caret: caret)
        #expect(preview.verdict == .mixed)
        #expect(preview.attachesAnything)
        #expect(preview.caption == "Attach 2")
        #expect(preview.reason == "· skip 1")
    }
}

@Suite("Inline object fade")
struct InlineObjectFadeTests {
    @Test("the first frame and a restored draft show their objects at once")
    func noFadeWithoutPriorFrame() {
        var fade = InlineObjectFade()
        #expect(fade.opacities(objects: [1], presentation: 9, now: 0, reduceMotion: false).isEmpty)
        // A new presentation (a draft restored into the composer) is not a landing either.
        #expect(fade.opacities(objects: [1, 2], presentation: 10, now: 0.01, reduceMotion: false).isEmpty)
        #expect(!fade.isAnimating)
    }

    @Test("a new object in the same presentation fades in over 160 ms, then stops")
    func landingFades() {
        var fade = InlineObjectFade()
        _ = fade.opacities(objects: [1], presentation: 9, now: 0, reduceMotion: false)
        let start = fade.opacities(objects: [1, 2], presentation: 9, now: 1, reduceMotion: false)
        #expect(start == [2: 0])
        let middle = fade.opacities(objects: [1, 2], presentation: 9, now: 1.08, reduceMotion: false)
        #expect((middle[2] ?? 0) > 0 && (middle[2] ?? 1) < 1)
        #expect(fade.isAnimating)
        #expect(fade.opacities(objects: [1, 2], presentation: 9, now: 1.2, reduceMotion: false).isEmpty)
        #expect(!fade.isAnimating)
    }

    @Test("Reduce Motion shows a new object at once")
    func reduceMotion() {
        var fade = InlineObjectFade()
        _ = fade.opacities(objects: [1], presentation: 9, now: 0, reduceMotion: true)
        #expect(fade.opacities(objects: [1, 2], presentation: 9, now: 1, reduceMotion: true).isEmpty)
        #expect(!fade.isAnimating)
    }
}

@Suite("Inline object preview placement")
struct InlineObjectPreviewPlacementTests {
    @Test("keeps horizontal anchor and extends vertically over the caret row so flips stay clear")
    @MainActor
    func avoidsCursorRow() {
        let markerOnLine2 = CGRect(x: 40, y: 120, width: 70, height: 14)
        let caretOnLine1 = CGRect(x: 10, y: 100, width: 2, height: 16)
        let caretOnLine2 = CGRect(x: 10, y: 118, width: 2, height: 16)
        let caretOnLine3 = CGRect(x: 10, y: 136, width: 2, height: 16)

        let noCaret = EditorNSView.inlineObjectPreviewAnchor(markerRect: markerOnLine2, caretRect: nil)
        #expect(noCaret.preferredEdge == .minY)
        #expect(noCaret.rect == markerOnLine2)

        let above = EditorNSView.inlineObjectPreviewAnchor(markerRect: markerOnLine2, caretRect: caretOnLine1)
        #expect(above.preferredEdge == .maxY)
        #expect(above.rect == CGRect(x: 40, y: 100, width: 70, height: 34))

        let sameRow = EditorNSView.inlineObjectPreviewAnchor(markerRect: markerOnLine2, caretRect: caretOnLine2)
        #expect(sameRow.preferredEdge == .minY)
        #expect(sameRow.rect == CGRect(x: 40, y: 118, width: 70, height: 16))

        let below = EditorNSView.inlineObjectPreviewAnchor(markerRect: markerOnLine2, caretRect: caretOnLine3)
        #expect(below.preferredEdge == .minY)
        #expect(below.rect == CGRect(x: 40, y: 120, width: 70, height: 32))
    }
}
