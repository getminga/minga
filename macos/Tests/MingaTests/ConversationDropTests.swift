/// Tests for the conversation's drag preview and the inline object fade (#5297).

import AppKit
import MingaCore
import MingaProtocol
@testable import MingaUI
import Foundation
import Testing
import UniformTypeIdentifiers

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

@Suite("Raw image pasteboard drops")
struct RawImageDropTests {
    private static func makePasteboard() -> NSPasteboard {
        let pb = NSPasteboard.withUniqueName()
        pb.clearContents()
        return pb
    }

    private static func makeSampleTIFF() throws -> Data {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 4,
            pixelsHigh: 4,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
            NSColor.systemBlue.setFill()
            NSRect(x: 0, y: 0, width: 4, height: 4).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        return try #require(rep.tiffRepresentation)
    }

    @Test("extracts PNG data with suggested name from public.url-name and source label")
    @MainActor
    func pngWithSuggestedNameAndSource() {
        let pb = Self.makePasteboard()
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00])
        pb.declareTypes([.png, NSPasteboard.PasteboardType("public.url-name")], owner: nil)
        pb.setData(png, forType: .png)
        pb.setString("chart.png", forType: NSPasteboard.PasteboardType("public.url-name"))

        let preview = PasteboardImageDrop.previewCandidate(from: pb)
        #expect(preview == DroppedFileCandidate(name: "chart.png", isImage: true))

        let extracted = PasteboardImageDrop.extract(from: pb, sourceLabel: "Safari")
        #expect(extracted == .image(DroppedImageData(
            mediaType: "image/png",
            suggestedName: "chart.png",
            sourceLabel: "Safari",
            data: png
        )))
    }

    @Test("falls back to non-file URL filename when public.url-name is absent")
    @MainActor
    func suggestedNameFromWebURL() throws {
        let pb = Self.makePasteboard()
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        let jpegType = NSPasteboard.PasteboardType(UTType.jpeg.identifier)
        pb.declareTypes([jpegType, .URL], owner: nil)
        pb.setData(jpeg, forType: jpegType)
        let webURL = try #require(NSURL(string: "https://example.com/assets/diagram.jpg"))
        webURL.write(to: pb)

        let extracted = PasteboardImageDrop.extract(from: pb, sourceLabel: "")
        #expect(extracted == .image(DroppedImageData(
            mediaType: "image/jpeg",
            suggestedName: "diagram.jpg",
            sourceLabel: "",
            data: jpeg
        )))
    }

    @Test("converts raw TIFF pasteboard data to PNG when no compressed image format is present")
    @MainActor
    func tiffConvertsToPNG() throws {
        let pb = Self.makePasteboard()
        let tiff = try Self.makeSampleTIFF()
        pb.declareTypes([.tiff], owner: nil)
        pb.setData(tiff, forType: .tiff)

        let preview = PasteboardImageDrop.previewCandidate(from: pb)
        #expect(preview == DroppedFileCandidate(name: nil, isImage: true))

        let extracted = PasteboardImageDrop.extract(from: pb, sourceLabel: "Photos")
        guard case .image(let image) = extracted else {
            Issue.record("expected converted PNG image, got \(extracted)")
            return
        }
        #expect(image.mediaType == "image/png")
        #expect(image.sourceLabel == "Photos")
        #expect(image.suggestedName.isEmpty)
        #expect(image.data.prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))
    }

    @Test("refuses raw image payloads exceeding the 5 MB limit")
    @MainActor
    func refusesOverFiveMegabytes() {
        let pb = Self.makePasteboard()
        let huge = Data(repeating: 0x42, count: DroppedImageData.maxBytes + 1)
        pb.declareTypes([.png, NSPasteboard.PasteboardType("public.url-name")], owner: nil)
        pb.setData(huge, forType: .png)
        pb.setString("huge.png", forType: NSPasteboard.PasteboardType("public.url-name"))

        let extracted = PasteboardImageDrop.extract(from: pb, sourceLabel: "Safari")
        #expect(extracted == .tooLarge(byteCount: DroppedImageData.maxBytes + 1, suggestedName: "huge.png"))
    }

    @Test("resolves release-time composer cursor presentation for focused and unfocused transcript drops, refusing scrolled-away drafts")
    @MainActor
    func transcriptRawImageCursorTargetValidation() {
        let rows = [
            EditorNSView.ComposerCursorRow(storeIndex: 0, rowID: 101, rowType: 0, sentBufLine: 0, text: "hello"),
            EditorNSView.ComposerCursorRow(storeIndex: 1, rowID: 102, rowType: 0, sentBufLine: 1, text: "world"),
        ]
        let lookup: (Int) -> EditorNSView.ComposerCursorRow? = { idx in
            rows.indices.contains(idx) ? rows[idx] : nil
        }

        // Focused with BEAM accessibilityCursor binds exact presentation and UTF-16 offset.
        let accTarget = EditorNSView.resolveComposerCursorTarget(
            presentationID: 41,
            cursorVisible: true,
            cursorRow: 1,
            cursorCol: 3,
            accessibilityCursor: GUIAccessibilityCursor(row: 0, utf16: 99),
            promptFocused: true,
            promptCursorLine: 0,
            rowAtPresentationRow: lookup
        )
        #expect(accTarget == EditorTextTarget(windowID: EditorNSView.composerWindowID, presentationID: 41, rowIndex: 0, rowID: 101, utf16Offset: 5))

        // Unfocused composer on-screen resolves exact committed cursor row and column.
        let unfocusedTarget = EditorNSView.resolveComposerCursorTarget(
            presentationID: 42,
            cursorVisible: false,
            cursorRow: 1,
            cursorCol: 3,
            accessibilityCursor: nil,
            promptFocused: false,
            promptCursorLine: 1,
            rowAtPresentationRow: lookup
        )
        #expect(unfocusedTarget == EditorTextTarget(windowID: EditorNSView.composerWindowID, presentationID: 42, rowIndex: 1, rowID: 102, utf16Offset: 3))

        // Focused composer with cursorVisible == false means the draft is scrolled away from its cursor -> nil.
        let focusedOffscreen = EditorNSView.resolveComposerCursorTarget(
            presentationID: 42,
            cursorVisible: false,
            cursorRow: 0,
            cursorCol: 0,
            accessibilityCursor: nil,
            promptFocused: true,
            promptCursorLine: 0,
            rowAtPresentationRow: lookup
        )
        #expect(focusedOffscreen == nil)

        // Unfocused composer scrolled above cursor (row out of visible range) -> nil.
        let unfocusedAbove = EditorNSView.resolveComposerCursorTarget(
            presentationID: 42,
            cursorVisible: false,
            cursorRow: 8,
            cursorCol: 2,
            accessibilityCursor: nil,
            promptFocused: false,
            promptCursorLine: 8,
            rowAtPresentationRow: lookup
        )
        #expect(unfocusedAbove == nil)

        // Unfocused composer scrolled below cursor (row's sentBufLine mismatches promptCursorLine) -> nil.
        let scrolledRows = [
            EditorNSView.ComposerCursorRow(storeIndex: 0, rowID: 201, rowType: 0, sentBufLine: 5, text: "line 5"),
        ]
        let unfocusedBelow = EditorNSView.resolveComposerCursorTarget(
            presentationID: 42,
            cursorVisible: false,
            cursorRow: 0,
            cursorCol: 0,
            accessibilityCursor: nil,
            promptFocused: false,
            promptCursorLine: 0,
            rowAtPresentationRow: { $0 == 0 ? scrolledRows[0] : nil }
        )
        #expect(unfocusedBelow == nil)

        // Unfocused top wrap continuation at row 0 may be scrolled past the cursor -> nil.
        let wrappedRow = EditorNSView.ComposerCursorRow(storeIndex: 0, rowID: 301, rowType: 4, sentBufLine: 5, text: "wrapped")
        let unfocusedWrapped = EditorNSView.resolveComposerCursorTarget(
            presentationID: 42,
            cursorVisible: false,
            cursorRow: 0,
            cursorCol: 0,
            accessibilityCursor: nil,
            promptFocused: false,
            promptCursorLine: 5,
            rowAtPresentationRow: { $0 == 0 ? wrappedRow : nil }
        )
        #expect(unfocusedWrapped == nil)

        // Zero presentation ID is always refused.
        let noPresentation = EditorNSView.resolveComposerCursorTarget(
            presentationID: 0,
            cursorVisible: true,
            cursorRow: 0,
            cursorCol: 0,
            accessibilityCursor: nil,
            promptFocused: true,
            promptCursorLine: 0,
            rowAtPresentationRow: lookup
        )
        #expect(noPresentation == nil)
    }
}
