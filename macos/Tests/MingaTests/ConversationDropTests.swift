/// Tests for the conversation's drag preview and the inline object fade (#5297).

import AppKit
import MingaCore
import MingaProtocol
import MingaRustCore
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

    @Test("a single eligible text file shows a Text snapshot preview with the caret")
    func singleText() {
        let preview = ConversationDropPreview(files: files("notes.txt"), caret: caret)
        #expect(preview.verdict == .attach)
        #expect(preview.contentKind == .text)
        #expect(preview.attachesAnything)
        #expect(preview.caption == "Drop to attach notes.txt")
        #expect(preview.reason == "· Text snapshot")
        #expect(preview.caret == caret)
    }

    @Test("a drag where nothing attaches is refused, says why and has no caret")
    func refused() {
        let preview = ConversationDropPreview(files: files("notes.bmp"), caret: caret)
        #expect(preview.verdict == .refused)
        #expect(!preview.attachesAnything)
        #expect(preview.caption == "Can't attach notes.bmp")
        #expect(preview.reason == "· Images or UTF-8 text files only")
        #expect(preview.caret == nil)
    }

    @Test("a mixed drag of supported images and text attaches all with a breakdown caption")
    func mixedSupported() {
        let preview = ConversationDropPreview(files: files("a.png", "notes.txt"), caret: caret)
        #expect(preview.verdict == .attach)
        #expect(preview.contentKind == .mixed)
        #expect(preview.attachesAnything)
        #expect(preview.caption == "Drop to attach 2 files")
        #expect(preview.reason == "· 1 image, 1 text snapshot")
        #expect(preview.caret == caret)
    }

    @Test("a mixed drag counts what attaches and what is skipped")
    func mixed() {
        let preview = ConversationDropPreview(files: files("a.png", "b.jpg", "notes.bmp"), caret: caret)
        #expect(preview.verdict == .mixed)
        #expect(preview.attachesAnything)
        #expect(preview.caption == "Attach 2")
        #expect(preview.reason == "· skip 1")
    }

    @Test("non-image names like exported-public.key stay advisory text candidates matching the core")
    func advisoryTextExtension() {
        let preview = ConversationDropPreview(files: files("exported-public.key"), caret: caret)
        #expect(preview.verdict == .attach)
        #expect(preview.contentKind == .text)
        #expect(preview.attachesAnything)
        #expect(preview.caption == "Drop to attach exported-public.key")
        #expect(preview.reason == "· Text snapshot")
        #expect(preview.caret == caret)
    }

    @Test("transcript file drops pin the displayed draft presentation when cursor is offscreen and refuse without one")
    @MainActor
    func transcriptDropRequiresPinnedComposerPosition() throws {
        _ = NSApplication.shared
        let spy = SpyEncoder()
        let guiState = GUIState()
        let disp = CommandDispatcher(cols: 80, rows: 24, guiState: guiState)
        let fm = FontManager(name: "Menlo", size: 13.0, scale: 1.0)
        let ctRenderer = try #require(makeOffscreenRenderer(factories: offscreenNativeTestFactories(), fontManager: fm))
        let editor = EditorNSView(
            encoder: spy,
            dispatcher: disp,
            coreTextRenderer: ctRenderer,
            fontManager: fm
        )
        // With no presentation at all, even allowOffscreenCursor refuses.
        #expect(editor.conversationDropTarget(for: .transcript(caret: nil), allowOffscreenCursor: true) == nil)
        #expect(guiState.conversationDropState.refusalFlashes == 1)

        // With a live composer presentation (e.g. long draft scrolled offscreen), file drops pin that draft's identity with row/offset 0 so the core attaches at its real cursor or refuses after a chat switch.
        guiState.agentChatState.update(
            visible: true, status: .idle, model: "", thinkingLevel: "",
            prompt: "long draft", promptLineCount: 1, promptCursorLine: 0, promptCursorCol: 1,
            promptMode: .insert, promptVisibleRows: 2, promptCompletion: nil,
            promptPresentation: 901, promptFocused: false
        )
        #expect(
            editor.conversationDropTarget(for: .transcript(caret: nil), allowOffscreenCursor: true)
                == .text(EditorTextTarget(windowID: EditorNSView.composerWindowID, presentationID: 901, rowIndex: 0, rowID: 0, utf16Offset: 0))
        )
        // Raw image drops keep requiring a visible cursor row.
        #expect(editor.conversationDropTarget(for: .transcript(caret: nil), allowOffscreenCursor: false) == nil)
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

    @Test("accepts raw image payloads between 5 MB and 25 MB and refuses payloads exceeding 25 MB")
    @MainActor
    func rawImageSizeCaps() {
        let sevenMegabytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(repeating: 0x11, count: 7_081_647 - 8)
        let pbOk = Self.makePasteboard()
        pbOk.declareTypes([.png, NSPasteboard.PasteboardType("public.url-name")], owner: nil)
        pbOk.setData(sevenMegabytes, forType: .png)
        pbOk.setString("retina.png", forType: NSPasteboard.PasteboardType("public.url-name"))

        #expect(PasteboardImageDrop.extract(from: pbOk, sourceLabel: "Preview") == .image(DroppedImageData(
            mediaType: "image/png",
            suggestedName: "retina.png",
            sourceLabel: "Preview",
            data: sevenMegabytes
        )))

        let pb = Self.makePasteboard()
        let huge = Data(repeating: 0x42, count: DroppedImageData.maxBytes + 1)
        pb.declareTypes([.png, NSPasteboard.PasteboardType("public.url-name")], owner: nil)
        pb.setData(huge, forType: .png)
        pb.setString("huge.png", forType: NSPasteboard.PasteboardType("public.url-name"))

        let extracted = PasteboardImageDrop.extract(from: pb, sourceLabel: "Safari")
        #expect(extracted == .tooLarge(byteCount: DroppedImageData.maxBytes + 1, suggestedName: "huge.png"))
    }

    @Test("over-limit raw pasteboard drop logs warning to Messages and flashes refusal")
    @MainActor
    func overLimitRawDropLogsWarning() throws {
        _ = NSApplication.shared
        let spy = SpyEncoder()
        let guiState = GUIState()
        let disp = CommandDispatcher(cols: 80, rows: 24, guiState: guiState)
        let fm = FontManager(name: "Menlo", size: 13.0, scale: 1.0)
        let ctRenderer = try #require(makeOffscreenRenderer(factories: offscreenNativeTestFactories(), fontManager: fm))
        let editor = EditorNSView(
            encoder: spy,
            dispatcher: disp,
            coreTextRenderer: ctRenderer,
            fontManager: fm
        )
        let pb = Self.makePasteboard()
        let huge = Data(repeating: 0x42, count: DroppedImageData.maxBytes + 1)
        pb.declareTypes([.png, NSPasteboard.PasteboardType("public.url-name")], owner: nil)
        pb.setData(huge, forType: .png)
        pb.setString("huge.png", forType: NSPasteboard.PasteboardType("public.url-name"))

        #expect(!editor.handleRawImageDrop(from: pb, sourceLabel: "Safari", target: .agentTranscript, acceptable: true))
        #expect(guiState.conversationDropState.refusalFlashes == 1)
        #expect(spy.logCalls.count == 1)
        #expect(spy.logCalls[0].level == PortLogger.Level.warning.rawValue)
        #expect(spy.logCalls[0].message == "Not attached: huge.png is 25.0 MB, the limit is 25 MB")
    }

    @Test("performSystemPaste sends dropImageData with clipboard provenance only when composer is active without plain text")
    @MainActor
    func clipboardImagePasteRouting() throws {
        _ = NSApplication.shared
        let spy = SpyEncoder()
        let guiState = GUIState()
        let disp = CommandDispatcher(cols: 80, rows: 24, guiState: guiState)
        let fm = FontManager(name: "Menlo", size: 13.0, scale: 1.0)
        let ctRenderer = try #require(makeOffscreenRenderer(factories: offscreenNativeTestFactories(), fontManager: fm))
        let editor = EditorNSView(
            encoder: spy,
            dispatcher: disp,
            coreTextRenderer: ctRenderer,
            fontManager: fm
        )

        // Commit a real composer window so composerCursorTextTarget resolves.
        let composerHex = "800000015d0a010000000efffe000000000101000006801f6e02000000600000000200100000000000000400000000079a4109000000010000000465656565000100000004c6d0f530344600000000000010000000000000050000000001adda5e000000010000000466666666000100000004c6d0f53034460000000000030000000100040000000200000500000002000006000000020000070000000200000800000050fffe00000000000400020000000000040002000000000004000200000000000000020000000000040002000000000000000200040000000100000004000000090000000001010000000000040002fffe0a00000045fffe0000000000000000000000000000000001000000000000000106801f6e02bca5a2000000010000000000000000000000000000000000000000000000000000000000000c0000001e00000000000003860000000000010000000c4167656e742070726f6d7074"
        var raw = Data(capacity: composerHex.count / 2)
        var idx = composerHex.startIndex
        while idx < composerHex.endIndex {
            let next = composerHex.index(idx, offsetBy: 2)
            raw.append(UInt8(composerHex[idx..<next], radix: 16)!)
            idx = next
        }
        var payload = CoreFrameHarness.wire(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        payload.append(CoreFrameHarness.theme(CoreFrameHarness.completeTheme()))
        payload.append(raw)
        payload.append(CoreFrameHarness.bytes([
            .guiTextPresentation(windowID: EditorNSView.composerWindowID, presentationID: 902),
        ]))
        payload.append(CoreFrameHarness.wire(.commitFrame(frameSeq: 1, seq: 0)))
        var packet = Data()
        CoreFrameHarness.appendU32(UInt32(payload.count), to: &packet)
        packet.append(payload)
        let framer = MingaInboundFramer(maxPacketBytes: Int(UInt32.max))
        packet.withUnsafeBytes { framer.push($0) }
        guard case .packet(let packetBytes, let deliveries) = framer.next() else {
            Issue.record("expected framed packet")
            return
        }
        disp.dispatch(InboundPacket(deliveries: deliveries, packetBytes: packetBytes), connectionID: 0)
        if let committed = disp.committedEditorSnapshot {
            disp.promoteVisibleEditorPresentation(snapshot: committed, localTransform: nil, connectionID: 0)
        }
        guiState.agentChatState.update(
            visible: true, status: .idle, model: "test", thinkingLevel: "",
            prompt: "eeee", promptLineCount: 1, promptCursorLine: 0, promptCursorCol: 1,
            promptMode: .insert, promptVisibleRows: 1, promptCompletion: nil,
            promptPresentation: 902, promptFocused: true
        )

        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00])
        let pbImage = Self.makePasteboard()
        pbImage.declareTypes([.png], owner: nil)
        pbImage.setData(png, forType: .png)

        // 1. Composer focused + image-only pasteboard -> dropImageData with sourceLabel "clipboard".
        editor.focusPolicy.focusOwnerDidChange(Wire.FocusOwner(
            responder: Wire.FocusOwner.Responder.editorView.rawValue,
            surface: 2, windowID: 0, generation: 1
        ))
        #expect(editor.isComposerPasteTargetActive)
        #expect(editor.performSystemPaste(from: pbImage))
        guard case .dropImageData(_, let target, let dropped) = spy.actions.last else {
            Issue.record("expected dropImageData, got \(String(describing: spy.actions.last))")
            return
        }
        #expect(dropped.mediaType == "image/png")
        #expect(dropped.sourceLabel == "clipboard")
        #expect(dropped.data == png)
        if case .text(let pos) = target {
            #expect(pos.windowID == EditorNSView.composerWindowID)
            #expect(pos.presentationID == 902)
        } else {
            Issue.record("expected .text target, got \(target)")
        }

        // 2. Composer focused + plain text alongside image -> delegates to pasteSystemClipboard.
        let pbMixed = Self.makePasteboard()
        pbMixed.declareTypes([.png, .string], owner: nil)
        pbMixed.setData(png, forType: .png)
        pbMixed.setString("copied code", forType: .string)
        #expect(editor.performSystemPaste(from: pbMixed))
        #expect(spy.actions.last == .pasteSystemClipboard)

        // 3. Editor buffer focused (surface 0) + image-only pasteboard -> delegates to pasteSystemClipboard.
        editor.focusPolicy.focusOwnerDidChange(Wire.FocusOwner(
            responder: Wire.FocusOwner.Responder.editorView.rawValue,
            surface: 0, windowID: 1, generation: 2
        ))
        #expect(!editor.isComposerPasteTargetActive)
        #expect(editor.performSystemPaste(from: pbImage))
        #expect(spy.actions.last == .pasteSystemClipboard)

        // 4. Composer focused + oversized image -> logs warning, flashes refusal, does not send dropImageData.
        editor.focusPolicy.focusOwnerDidChange(Wire.FocusOwner(
            responder: Wire.FocusOwner.Responder.editorView.rawValue,
            surface: 2, windowID: 0, generation: 3
        ))
        let pbHuge = Self.makePasteboard()
        pbHuge.declareTypes([.png], owner: nil)
        pbHuge.setData(Data(repeating: 0x42, count: DroppedImageData.maxBytes + 1), forType: .png)
        let actionsBefore = spy.actions.count
        #expect(!editor.performSystemPaste(from: pbHuge))
        #expect(spy.actions.count == actionsBefore + 1)
        #expect(guiState.conversationDropState.refusalFlashes == 1)
        #expect(spy.logCalls.last?.message == "Not attached: image is 25.0 MB, the limit is 25 MB")

        // 5. Agent Help open over a focused composer blocks clipboard image paste and delegates to pasteSystemClipboard.
        guiState.agentHelpState.update(visible: true, groups: [])
        #expect(!editor.isComposerPasteTargetActive)
        #expect(editor.performSystemPaste(from: pbImage))
        #expect(spy.actions.last == .pasteSystemClipboard)
        guiState.agentHelpState.hide()
    }

    @Test("preflightTIFFProperties rejects malformed huge bit depths and dimensions without integer overflow")
    func preflightTIFFDepthOverflowProtection() {
        #expect(PasteboardImageDrop.preflightTIFFProperties(width: 4, height: 4, depth: 8, encodedByteCount: 128) == nil)
        #expect(PasteboardImageDrop.preflightTIFFProperties(width: 4, height: 4, depth: 0, encodedByteCount: 128) == nil)
        #expect(PasteboardImageDrop.preflightTIFFProperties(width: 4, height: 4, depth: 1_000_000_000, encodedByteCount: 128)?.contains("300 MiB safety limit") == true)
        #expect(PasteboardImageDrop.preflightTIFFProperties(width: 4, height: 4, depth: Int.max, encodedByteCount: 128)?.contains("300 MiB safety limit") == true)
        #expect(PasteboardImageDrop.preflightTIFFProperties(width: 17_000, height: 64, depth: 8, encodedByteCount: 128)?.contains("16384px limit") == true)
    }

    @Test("resolves release-time composer cursor presentation from accessibilityCursor and refuses absent or out-of-range cursors")
    @MainActor
    func transcriptRawImageCursorTargetValidation() {
        let rows = [
            EditorNSView.ComposerCursorRow(storeIndex: 0, rowID: 101, text: "hello"),
            EditorNSView.ComposerCursorRow(storeIndex: 1, rowID: 102, text: "world"),
        ]
        let lookup: (Int) -> EditorNSView.ComposerCursorRow? = { index in
            index >= 0 && index < rows.count ? rows[index] : nil
        }

        // Exact accessibilityCursor binds presentation and clamps UTF-16 to the row length.
        let accTarget = EditorNSView.resolveComposerCursorTarget(
            presentationID: 41,
            accessibilityCursor: GUIAccessibilityCursor(row: 0, utf16: 99),
            rowAtPresentationRow: lookup
        )
        #expect(accTarget == EditorTextTarget(windowID: EditorNSView.composerWindowID, presentationID: 41, rowIndex: 0, rowID: 101, utf16Offset: 5))

        // Absent accessibilityCursor (cursor scrolled off-screen or modal-suppressed) returns nil.
        #expect(EditorNSView.resolveComposerCursorTarget(
            presentationID: 42,
            accessibilityCursor: nil,
            rowAtPresentationRow: lookup
        ) == nil)

        // Out-of-range accessibilityCursor row returns nil.
        #expect(EditorNSView.resolveComposerCursorTarget(
            presentationID: 42,
            accessibilityCursor: GUIAccessibilityCursor(row: 8, utf16: 0),
            rowAtPresentationRow: lookup
        ) == nil)

        // Zero presentation ID is always refused.
        #expect(EditorNSView.resolveComposerCursorTarget(
            presentationID: 0,
            accessibilityCursor: GUIAccessibilityCursor(row: 0, utf16: 0),
            rowAtPresentationRow: lookup
        ) == nil)
    }

    @Test("real wrapped composer wire frame refuses off-screen cursor and resolves unfocused on-screen cursor")
    @MainActor
    func realWrappedComposerWireFrameCursorTarget() throws {
        // Real `PromptRenderWindow` + `WindowEncoder` `0x80` frames for `"aaaabbbbccccddddeeeeffffgggghhhhiii"` wrapped to 4x2 and scrolled to rows 4..5 (`"eeee"`, `"ffff"`), unfocused (`cursor_visible = false`). Both frames emit `row_type = 0` (`:normal`), `buf_line = 0`, and `cursor_row = 0`; only `accessibility_cursor` distinguishes an off-screen cursor at `{0, 1}` (absent) from an on-screen cursor at `{0, 17}` (`(0, 1)`).
        let offscreenHex = "800000015d0a010000000efffe000000000101000006801f6e02000000600000000200100000000000000400000000079a4109000000010000000465656565000100000004c6d0f530344600000000000010000000000000050000000001adda5e000000010000000466666666000100000004c6d0f53034460000000000030000000100040000000200000500000002000006000000020000070000000200000800000050fffe00000000000400020000000000040002000000000004000200000000000000020000000000040002000000000000000200040000000100000004000000090000000001010000000000040002fffe0a00000045fffe0000000000000000000000000000000001000000000000000106801f6e02bca5a2000000010000000000000000000000000000000000000000000000000000000000000c0000001e0000000000000385ffffffffffff0000000c4167656e742070726f6d7074"
        let onscreenHex = "800000015d0a010000000efffe000000000101000006801f6e02000000600000000200100000000000000400000000079a4109000000010000000465656565000100000004c6d0f530344600000000000010000000000000050000000001adda5e000000010000000466666666000100000004c6d0f53034460000000000030000000100040000000200000500000002000006000000020000070000000200000800000050fffe00000000000400020000000000040002000000000004000200000000000000020000000000040002000000000000000200040000000100000004000000090000000001010000000000040002fffe0a00000045fffe0000000000000000000000000000000001000000000000000106801f6e02bca5a2000000010000000000000000000000000000000000000000000000000000000000000c0000001e00000000000003860000000000010000000c4167656e742070726f6d7074"

        func decodeHex(_ hex: String) -> Data {
            var bytes = Data(capacity: hex.count / 2)
            var idx = hex.startIndex
            while idx < hex.endIndex {
                let next = hex.index(idx, offsetBy: 2)
                bytes.append(UInt8(hex[idx..<next], radix: 16)!)
                idx = next
            }
            return bytes
        }

        func commitRawWindow(_ hex: String, frameSeq: UInt32, presentationID: UInt64, core: inout MingaCoreSession) throws -> CommittedWindow {
            var payload = CoreFrameHarness.wire(.beginFrame(frameSeq: frameSeq, baseFrameSeq: 0, generation: 1))
            payload.append(CoreFrameHarness.theme(CoreFrameHarness.completeTheme()))
            payload.append(decodeHex(hex))
            payload.append(CoreFrameHarness.bytes([.guiTextPresentation(windowID: EditorNSView.composerWindowID, presentationID: presentationID)]))
            payload.append(CoreFrameHarness.wire(.commitFrame(frameSeq: frameSeq, seq: 0)))
            var packet = Data()
            CoreFrameHarness.appendU32(UInt32(payload.count), to: &packet)
            packet.append(payload)
            #expect(core.feedData(packet).framesCommitted == 1)
            let editor = core.editorSnapshot()
            let facts = editor.frameFacts
            let snapshot = CommittedEditorSnapshot.make(
                generation: 1, frameSeq: frameSeq, frameState: FrameState(cols: 80, rows: 24), themeColors: nil,
                editor: editor, reusing: nil,
                contentChangedWindowIds: nil,
                chromeChangedWindowIds: facts.chromeChanged, fullRefreshWindowIds: facts.fullRefresh,
                rowsChangedWindowIds: facts.rowsChanged, stateChangedWindowIds: facts.stateChanged
            )
            return try #require(snapshot.content(for: EditorNSView.composerWindowID))
        }

        var core = MingaCoreSession()
        let offscreen = try commitRawWindow(offscreenHex, frameSeq: 1, presentationID: 901, core: &core)
        #expect(!offscreen.cursorVisible)
        #expect(offscreen.cursorRow == 0)
        #expect(offscreen.row(atPresentationRow: 0)?.rowType == 0)
        #expect(offscreen.row(atPresentationRow: 0)?.text == "eeee")
        #expect(offscreen.accessibilityCursor == nil)
        #expect(EditorNSView.resolveComposerCursorTarget(
            presentationID: 901,
            accessibilityCursor: offscreen.accessibilityCursor
        ) { row in
            offscreen.row(atPresentationRow: row).map {
                EditorNSView.ComposerCursorRow(storeIndex: UInt32($0.storeIndex), rowID: $0.rowID, text: $0.text)
            }
        } == nil)

        let onscreen = try commitRawWindow(onscreenHex, frameSeq: 2, presentationID: 902, core: &core)
        #expect(!onscreen.cursorVisible)
        #expect(onscreen.cursorRow == 0)
        #expect(onscreen.accessibilityCursor == GUIAccessibilityCursor(row: 0, utf16: 1))
        let target = EditorNSView.resolveComposerCursorTarget(
            presentationID: 902,
            accessibilityCursor: onscreen.accessibilityCursor
        ) { row in
            onscreen.row(atPresentationRow: row).map {
                EditorNSView.ComposerCursorRow(storeIndex: UInt32($0.storeIndex), rowID: $0.rowID, text: $0.text)
            }
        }
        #expect(target == EditorTextTarget(
            windowID: EditorNSView.composerWindowID,
            presentationID: 902,
            rowIndex: 0,
            rowID: 1_152_921_504_606_846_980,
            utf16Offset: 1
        ))
    }
}

@Suite("Drop native panel focus release")
@MainActor
struct DropNativePanelFocusTests {
    private let vimInsertHints = [
        AgentComposerHint(keys: "↩", action: "send"),
        AgentComposerHint(keys: "esc", action: "normal"),
    ]
    private let completionHints = [
        AgentComposerHint(keys: "↑↓", action: "move"),
        AgentComposerHint(keys: "esc", action: "close"),
    ]
    private let cuaHints = [
        AgentComposerHint(keys: "↩", action: "send"),
        AgentComposerHint(keys: "⌥↩", action: "new line"),
    ]

    private final class FakeSidebarPanel: NSView, NativePanelFocusResponder {
        var hasFocusableControls: Bool { true }
        var exitCount = 0
        override var acceptsFirstResponder: Bool { true }
        func enterPanelFocus(fromEnd: Bool) {
            window?.makeFirstResponder(self)
        }
        func exitPanelFocus() {
            exitCount += 1
        }
    }

    private func makeDropTestRig() throws -> (NSWindow, EditorNSView, FakeSidebarPanel, GUIState) {
        _ = NSApplication.shared
        let guiState = GUIState()
        let disp = CommandDispatcher(cols: 80, rows: 24, guiState: guiState)
        let fm = FontManager(name: "Menlo", size: 13.0, scale: 1.0)
        let ctRenderer = try #require(makeOffscreenRenderer(factories: offscreenNativeTestFactories(), fontManager: fm))
        let editor = EditorNSView(
            encoder: SpyEncoder(),
            dispatcher: disp,
            coreTextRenderer: ctRenderer,
            fontManager: fm
        )
        editor.statusBarState = guiState.statusBarState
        editor.frame = NSRect(x: 0, y: 0, width: 300, height: 300)

        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 400, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let sidebar = FakeSidebarPanel(frame: NSRect(x: 300, y: 0, width: 100, height: 300))
        container.addSubview(editor)
        container.addSubview(sidebar)
        window.contentView = container
        editor.focusPolicy.attach(to: window)
        editor.focusPolicy.registerNativePanel(sidebar, kind: .sidebar)
        return (window, editor, sidebar, guiState)
    }

    private func tearDown(_ window: NSWindow, _ editor: EditorNSView, _ sidebar: FakeSidebarPanel) {
        editor.focusPolicy.unregisterNativePanel(sidebar, kind: .sidebar)
        editor.focusPolicy.detach()
        window.orderOut(nil)
        window.contentView = nil
        window.close()
    }

    private func agentOwner() -> Wire.FocusOwner {
        Wire.FocusOwner(
            responder: Wire.FocusOwner.Responder.editorView.rawValue,
            surface: 2,
            windowID: 0,
            generation: 1
        )
    }

    private func updateChat(
        _ state: AgentChatState,
        hints: [AgentComposerHint],
        completion: Wire.PromptCompletion? = nil,
        focused: Bool = true
    ) {
        state.update(
            visible: true, status: .idle, model: "test", thinkingLevel: "",
            prompt: "", promptLineCount: 1, promptCursorLine: 0, promptCursorCol: 0,
            promptMode: .insert, promptVisibleRows: 1, promptCompletion: completion,
            composerHints: hints, promptFocused: focused
        )
    }

    @Test("releases native panel focus for Vim Insert, completion in Vim Insert, and Normal-to-Insert drops only")
    func releasePredicate() {
        #expect(EditorNSView.shouldReleaseNativePanelAfterDrop(
            chatVisible: true,
            promptFocused: true,
            statusMode: .insert,
            ownsAgentConversation: true,
            composerHints: vimInsertHints,
            completionOpen: false,
            lastFocusedComposerIsVim: true,
            transitionedToInsert: false
        ))

        // Vim Insert with completion popup open replaces esc/normal with esc/close.
        #expect(EditorNSView.shouldReleaseNativePanelAfterDrop(
            chatVisible: true,
            promptFocused: true,
            statusMode: .insert,
            ownsAgentConversation: true,
            composerHints: completionHints,
            completionOpen: true,
            lastFocusedComposerIsVim: true,
            transitionedToInsert: false
        ))

        // Transitioned from Normal to Insert on the frame following the drop.
        #expect(EditorNSView.shouldReleaseNativePanelAfterDrop(
            chatVisible: true,
            promptFocused: true,
            statusMode: .insert,
            ownsAgentConversation: true,
            composerHints: [],
            completionOpen: false,
            lastFocusedComposerIsVim: true,
            transitionedToInsert: true
        ))

        // CUA mode does not release native panel focus, even with statusMode == .insert or completion open.
        #expect(!EditorNSView.shouldReleaseNativePanelAfterDrop(
            chatVisible: true,
            promptFocused: true,
            statusMode: .insert,
            ownsAgentConversation: true,
            composerHints: cuaHints,
            completionOpen: false,
            lastFocusedComposerIsVim: false,
            transitionedToInsert: false
        ))
        #expect(!EditorNSView.shouldReleaseNativePanelAfterDrop(
            chatVisible: true,
            promptFocused: true,
            statusMode: .insert,
            ownsAgentConversation: true,
            composerHints: completionHints,
            completionOpen: true,
            lastFocusedComposerIsVim: false,
            transitionedToInsert: false
        ))

        // Unfocused composer, non-agent surface, hidden chat, or non-insert mode stay untouched.
        #expect(!EditorNSView.shouldReleaseNativePanelAfterDrop(
            chatVisible: true, promptFocused: false, statusMode: .insert,
            ownsAgentConversation: true, composerHints: vimInsertHints,
            completionOpen: false, lastFocusedComposerIsVim: true, transitionedToInsert: true
        ))
        #expect(!EditorNSView.shouldReleaseNativePanelAfterDrop(
            chatVisible: true, promptFocused: true, statusMode: .insert,
            ownsAgentConversation: false, composerHints: vimInsertHints,
            completionOpen: false, lastFocusedComposerIsVim: true, transitionedToInsert: true
        ))
        #expect(!EditorNSView.shouldReleaseNativePanelAfterDrop(
            chatVisible: false, promptFocused: true, statusMode: .insert,
            ownsAgentConversation: true, composerHints: vimInsertHints,
            completionOpen: false, lastFocusedComposerIsVim: true, transitionedToInsert: true
        ))
        #expect(!EditorNSView.shouldReleaseNativePanelAfterDrop(
            chatVisible: true, promptFocused: true, statusMode: .normal,
            ownsAgentConversation: true, composerHints: vimInsertHints,
            completionOpen: false, lastFocusedComposerIsVim: true, transitionedToInsert: false
        ))
    }

    @Test("Vim Insert drop with completion popup open releases sidebar focus through dropDidFinish")
    func dropDidFinishWithCompletionOpenInVimInsert() async throws {
        let (window, editor, sidebar, guiState) = try makeDropTestRig()
        defer { tearDown(window, editor, sidebar) }

        let owner = agentOwner()
        guiState.statusBarState.mode = .insert
        // First observe Vim Insert hints so lastFocusedComposerIsVim records Vim.
        updateChat(guiState.agentChatState, hints: vimInsertHints)
        #expect(guiState.agentChatState.lastFocusedComposerIsVim == true)

        // Open completion popup (replaces esc/normal with esc/close while staying in Insert).
        let completion = Wire.PromptCompletion(type: 0, selected: 0, anchorLine: 0, anchorCol: 0, candidates: [], note: "")
        updateChat(guiState.agentChatState, hints: completionHints, completion: completion)

        editor.focusPolicy.focusOwnerDidChange(owner)
        editor.focusPolicy.cycleNativePanelFocus(reverse: false)
        try await FocusWait.settle(editor.focusPolicy)
        #expect(window.firstResponder === sidebar)

        editor.recordAcceptableConversationDrop(7)
        editor.dropDidFinish(DropResult(dropID: 7, outcome: .attached, announcement: "Attached shot.png as Image 1"))
        try await FocusWait.settle(editor.focusPolicy)

        #expect(sidebar.exitCount == 1)
        #expect(window.firstResponder === editor)
        #expect(editor.focusPolicy.decodedOwner == owner)
    }

    @Test("Vim Normal drop releases sidebar focus when status bar transitions to Insert")
    func dropDidFinishNormalTransitionsToInsert() async throws {
        let (window, editor, sidebar, guiState) = try makeDropTestRig()
        defer { tearDown(window, editor, sidebar) }

        let owner = agentOwner()
        guiState.statusBarState.mode = .normal
        updateChat(guiState.agentChatState, hints: [], focused: false)

        editor.focusPolicy.focusOwnerDidChange(owner)
        editor.focusPolicy.cycleNativePanelFocus(reverse: false)
        try await FocusWait.settle(editor.focusPolicy)
        #expect(window.firstResponder === sidebar)

        editor.recordAcceptableConversationDrop(8)
        editor.dropDidFinish(DropResult(dropID: 8, outcome: .attached, announcement: "Attached shot.png as Image 1"))
        try await FocusWait.settle(editor.focusPolicy)
        #expect(window.firstResponder === sidebar)

        guiState.statusBarState.mode = .insert
        updateChat(guiState.agentChatState, hints: vimInsertHints, focused: true)
        editor.statusBarModeDidChange()
        try await FocusWait.settle(editor.focusPolicy)

        #expect(sidebar.exitCount == 1)
        #expect(window.firstResponder === editor)
    }

    @Test("CUA drop and refused Vim drop keep sidebar focused")
    func cuaAndRefusedDropsKeepSidebarFocus() async throws {
        let (window, editor, sidebar, guiState) = try makeDropTestRig()
        defer { tearDown(window, editor, sidebar) }

        let owner = agentOwner()
        guiState.statusBarState.mode = .insert
        updateChat(guiState.agentChatState, hints: cuaHints)
        #expect(guiState.agentChatState.lastFocusedComposerIsVim == false)
        let completion = Wire.PromptCompletion(type: 0, selected: 0, anchorLine: 0, anchorCol: 0, candidates: [], note: "")
        updateChat(guiState.agentChatState, hints: completionHints, completion: completion)

        editor.focusPolicy.focusOwnerDidChange(owner)
        editor.focusPolicy.cycleNativePanelFocus(reverse: false)
        try await FocusWait.settle(editor.focusPolicy)
        #expect(window.firstResponder === sidebar)

        editor.recordAcceptableConversationDrop(9)
        editor.dropDidFinish(DropResult(dropID: 9, outcome: .attached, announcement: "Attached shot.png as Image 1"))
        try await FocusWait.settle(editor.focusPolicy)
        #expect(sidebar.exitCount == 0)
        #expect(window.firstResponder === sidebar)

        // Switch to Vim Insert with completion open, then verify a refused drop still leaves sidebar focused.
        updateChat(guiState.agentChatState, hints: vimInsertHints)
        updateChat(guiState.agentChatState, hints: completionHints, completion: completion)
        editor.recordAcceptableConversationDrop(10)
        editor.dropDidFinish(DropResult(dropID: 10, outcome: .refused, announcement: "Not attached"))
        try await FocusWait.settle(editor.focusPolicy)
        #expect(sidebar.exitCount == 0)
        #expect(window.firstResponder === sidebar)
    }
}
