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
    private let cuaHints = [
        AgentComposerHint(keys: "↩", action: "send"),
        AgentComposerHint(keys: "⌥↩", action: "new line"),
    ]

    @Test("releases native panel focus for Vim Insert and Normal-to-Insert drops only")
    func releasePredicate() {
        // Already in Vim Insert mode when drop attaches.
        #expect(EditorNSView.shouldReleaseNativePanelAfterDrop(
            chatVisible: true,
            promptFocused: true,
            statusMode: .insert,
            ownsAgentConversation: true,
            composerHints: vimInsertHints,
            transitionedToInsert: false
        ))

        // Transitioned from Normal to Insert on the frame following the drop (even with mention popup hints).
        #expect(EditorNSView.shouldReleaseNativePanelAfterDrop(
            chatVisible: true,
            promptFocused: true,
            statusMode: .insert,
            ownsAgentConversation: true,
            composerHints: [],
            transitionedToInsert: true
        ))

        // CUA mode does not release native panel focus, even if mode happens to be .insert.
        #expect(!EditorNSView.shouldReleaseNativePanelAfterDrop(
            chatVisible: true,
            promptFocused: true,
            statusMode: .insert,
            ownsAgentConversation: true,
            composerHints: cuaHints,
            transitionedToInsert: false
        ))

        // Unfocused composer, non-agent surface, hidden chat, or non-insert mode stay untouched.
        #expect(!EditorNSView.shouldReleaseNativePanelAfterDrop(
            chatVisible: true, promptFocused: false, statusMode: .insert,
            ownsAgentConversation: true, composerHints: vimInsertHints, transitionedToInsert: true
        ))
        #expect(!EditorNSView.shouldReleaseNativePanelAfterDrop(
            chatVisible: true, promptFocused: true, statusMode: .insert,
            ownsAgentConversation: false, composerHints: vimInsertHints, transitionedToInsert: true
        ))
        #expect(!EditorNSView.shouldReleaseNativePanelAfterDrop(
            chatVisible: false, promptFocused: true, statusMode: .insert,
            ownsAgentConversation: true, composerHints: vimInsertHints, transitionedToInsert: true
        ))
        #expect(!EditorNSView.shouldReleaseNativePanelAfterDrop(
            chatVisible: true, promptFocused: true, statusMode: .normal,
            ownsAgentConversation: true, composerHints: vimInsertHints, transitionedToInsert: false
        ))
    }

    @Test("returnFocusFromNativePanel releases sidebar focus and restores editor responder while owner stays agent")
    func returnFocusFromSidebarWhileOwnerStaysAgent() async throws {
        final class FakeEditorView: NSView {
            override var acceptsFirstResponder: Bool { true }
        }
        final class FakeSidebarPanel: NSView, NativePanelFocusResponder {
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

        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 400, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let editor = FakeEditorView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
        let sidebar = FakeSidebarPanel(frame: NSRect(x: 300, y: 0, width: 100, height: 300))
        container.addSubview(editor)
        container.addSubview(sidebar)
        window.contentView = container
        let policy = EditorFocusPolicy(editorView: editor, focusOwnerState: FocusOwnerState())
        policy.attach(to: window)
        policy.registerNativePanel(sidebar, kind: .sidebar)
        defer {
            policy.unregisterNativePanel(sidebar, kind: .sidebar)
            policy.detach()
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }

        let agentOwner = Wire.FocusOwner(
            responder: Wire.FocusOwner.Responder.editorView.rawValue,
            surface: 2,
            windowID: 0,
            generation: 1
        )
        policy.focusOwnerDidChange(agentOwner)
        policy.cycleNativePanelFocus(reverse: false)
        try await FocusWait.settle(policy)
        #expect(window.firstResponder === sidebar)

        // A plain fileDropDidComplete keeps the sidebar focused while the owner stays agent.
        policy.fileDropDidComplete()
        try await FocusWait.settle(policy)
        #expect(window.firstResponder === sidebar)

        // Releasing the native panel for a successful Vim drop moves focus back to the editor view.
        policy.returnFocusFromNativePanel()
        try await FocusWait.settle(policy)
        #expect(sidebar.exitCount == 1)
        #expect(window.firstResponder === editor)
        #expect(policy.decodedOwner == agentOwner)
    }
}
