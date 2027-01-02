/// File drops and inline object capsules on the editor view (#5297).
///
/// The editor view is the window's one drag destination: AppKit hands it every file drag over the editor surface, including the parts
/// the SwiftUI conversation covers, because no chrome view above it registers for files. So it decides where a drag is: over the
/// conversation it publishes the outline, caption and caret to `ConversationDropState`; over an ordinary pane it outlines that pane.
/// On release it reports the drop's position, transcript, or Home draft to the BEAM with `drop_files`, and the BEAM decides what the
/// drop means. The frontend judges file types from their names only and never reads a dropped file.
///
/// The composer's image markers draw as capsules (`CoreTextMetalRenderer.appendInlineObjects`). The pointer acts on them by the
/// capsule the frame on screen drew: hover lightens it and shows ×, a click on × removes the object, a click elsewhere opens it,
/// a right-click opens the act menu and a drag moves it. Each becomes an `inline_object_action`; the BEAM edits the draft.

import AppKit
import ImageIO
import MingaProtocol
import MingaUI
import SwiftUI
import UniformTypeIdentifiers

/// Fades newly appearing inline objects in over 160 ms (`design/boards/Composer_Image.dc.html`, Landing).
///
/// Only an object that appears while the composer was already showing the same presentation fades: a draft restored into the
/// composer, or the first frame, shows its objects at once, and so does Reduce Motion.
package struct InlineObjectFade: Equatable {
    static let duration: CFTimeInterval = 0.16

    private var known: Set<UInt32> = []
    private var knownPresentation: UInt64?
    private var starts: [UInt32: CFTimeInterval] = [:]

    package init() {}

    /// Whether any object is still fading, so the view draws again on the next vsync.
    package var isAnimating: Bool { !starts.isEmpty }

    /// Records the composer's objects in the frame about to draw and returns the opacity of each object still fading.
    /// `presentation` is the composer's text presentation, or nil when the composer is not showing.
    package mutating func opacities(objects: Set<UInt32>, presentation: UInt64?, now: CFTimeInterval, reduceMotion: Bool) -> [UInt32: Float] {
        if let presentation, presentation == knownPresentation, !reduceMotion {
            for object in objects.subtracting(known) { starts[object] = now }
        }
        known = objects
        knownPresentation = presentation
        starts = starts.filter { objects.contains($0.key) && now - $0.value < Self.duration && !reduceMotion }
        return starts.mapValues { start in
            Float(CubicBezierEasing.cssEaseOut.value(at: (now - start) / Self.duration))
        }
    }
}

/// The editor view's drop and inline object state. Only the editor view writes it.
package struct EditorInlineObjectState {
    /// A press on a capsule: released in place it clicks; moved, it drags image objects only.
    package struct Press {
        let object: PresentedEditorGeometry.InlineObject
        let part: PresentedEditorGeometry.InlineObject.Part
        let origin: CGPoint
        package var dragging = false

        package init(
            object: PresentedEditorGeometry.InlineObject,
            part: PresentedEditorGeometry.InlineObject.Part,
            origin: CGPoint,
            dragging: Bool = false
        ) {
            self.object = object
            self.part = part
            self.origin = origin
            self.dragging = dragging
        }

        /// Advances drag state past `threshold` points for draggable (`.image`) capsules only.
        package mutating func advanceDrag(to point: CGPoint, threshold: CGFloat) -> Bool {
            guard object.kind == .image else { return false }
            if !dragging, hypot(point.x - origin.x, point.y - origin.y) >= threshold {
                dragging = true
            }
            return dragging
        }
    }

    /// Promised files being received for one drop before it is sent.
    struct PendingPromises {
        let target: DropFilesTarget
        let folder: URL
        var remaining: Int
        var paths: [String]
        let acceptable: Bool
    }

    var hover: InlineObjectHover?
    var handCursorPushed = false
    var press: Press?
    var fade = InlineObjectFade()
    var nextDropID: UInt32 = 0
    /// Drops released over the conversation that the preview said would attach; the BEAM refusing one flashes the outline.
    var acceptableDrops: Set<UInt32> = []
    /// Clipboard image pastes awaiting a drop result: refuse flashes the outline, while attach never triggers Vim drop focus transitions.
    var clipboardDrops: Set<UInt32> = []
    /// Temporary folders holding promised files, deleted once the BEAM answers their drop.
    var promiseFolders: [UInt32: URL] = [:]
    var pendingPromises: [UInt32: PendingPromises] = [:]
    var homePromiseDeadlines: [UInt32: Task<Void, Never>] = [:]
    var paneHighlight: CAShapeLayer?
    var pendingVimDropFocus = false
    var accessibilityElements: [UInt32: EditorInlineObjectAccessibilityElement] = [:]
    var accessibilityObjectIDs: [UInt32] = []
    var previewPopover: NSPopover?
    var previewPopoverDelegate: InlineObjectPopoverDelegate?
    var previewObjectID: UInt32?
    var previewTimer: Task<Void, Never>?
    var previewKeyMonitor: Any?
    var popoverHovered = false
    var previewFocused = false
}

/// Ensures transient popover closure (outside click, right-click, app switch) cleans up key monitors and state.
final class InlineObjectPopoverDelegate: NSObject, NSPopoverDelegate {
    private let onClose: @MainActor () -> Void

    init(onClose: @escaping @MainActor () -> Void) {
        self.onClose = onClose
    }

    func popoverDidClose(_ notification: Notification) {
        Task { @MainActor [onClose] in
            onClose()
        }
    }
}

/// Where a drag over the editor view would land.
package enum EditorDropZone: Equatable {
    /// The composer, at the text position under the pointer.
    case composer(EditorTextTarget, caret: CGRect?)
    /// The transcript: the files land at the composer's cursor.
    case transcript(caret: CGRect?)
    /// The Home composer identified by its image drop offer.
    case homeComposer(offer: UInt64)
    /// An ordinary pane, which opens the files. The position is nil where no pane is drawn, such as outside the Home composer.
    case pane(EditorTextTarget?, outline: CGRect)

    var onConversation: Bool {
        switch self {
        case .composer, .transcript: true
        case .homeComposer, .pane: false
        }
    }
}

extension EditorNSView {
    package static let composerWindowID: UInt16 = 65534

    /// Raw image pasteboard types accepted when no file URL or file promise is present (e.g. drags from browsers or Photos).
    package static let draggedImageTypes: [NSPasteboard.PasteboardType] = [
        .png,
        NSPasteboard.PasteboardType(UTType.webP.identifier),
        NSPasteboard.PasteboardType(UTType.gif.identifier),
        NSPasteboard.PasteboardType(UTType.jpeg.identifier),
        .tiff,
    ]

    /// File URLs, file promises (screenshot thumbnail and other apps), and raw image pasteboard data.
    static var draggedFileTypes: [NSPasteboard.PasteboardType] {
        [.fileURL]
            + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
            + draggedImageTypes
    }

    // MARK: Drag destination

    package override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        updateDrag(sender)
    }

    package override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        updateDrag(sender)
    }

    package override func draggingExited(_ sender: NSDraggingInfo?) {
        endDragFeedback()
    }

    package override func draggingEnded(_ sender: NSDraggingInfo) {
        endDragFeedback()
    }

    package override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let payload = Self.draggedPayload(sender.draggingPasteboard)
        let zone = dropZone(at: convert(sender.draggingLocation, from: nil))
        endDragFeedback()
        guard let payload, let zone else { return false }

        switch payload {
        case .files(let files):
            if case .homeComposer(let offer) = zone {
                guard files.candidates.allSatisfy(\.isImage) else { return false }
                return sendDrop(files, target: .homeComposer(offer: offer), acceptable: false)
            }

            if zone.onConversation {
                let candidates = files.candidates
                // Nothing in it attaches, so releasing does nothing (the preview said why).
                guard ConversationDropPreview(files: candidates, caret: nil).attachesAnything else { return false }
                guard let target = conversationDropTarget(for: zone, allowOffscreenCursor: true) else { return false }
                // The BEAM focuses the composer and enters Insert mode for Vim on a successful drop; rejected/read-only drops leave both unchanged.
                sendDrop(files, target: target, acceptable: true)
                return true
            }

            guard case .pane(let position, _) = zone else { return false }
            if let position {
                sendDrop(files, target: .text(position), acceptable: false)
            } else {
                // No pane is drawn (the project home): there is no text position to name, so open each file.
                for url in files.urls { encoder.send(.openFile(path: url.path)) }
                if files.urls.isEmpty { return false }
            }
            focusPolicy.fileDropDidComplete()
            return true

        case .rawImage:
            let target: DropFilesTarget
            let acceptable: Bool
            switch zone {
            case .homeComposer(let offer):
                target = .homeComposer(offer: offer)
                acceptable = false
            case .composer, .transcript:
                guard let resolved = conversationDropTarget(for: zone) else { return false }
                target = resolved
                acceptable = true
            case .pane:
                // Raw image bytes have no backing file on disk for an editor pane to open.
                return false
            }

            let sourceLabel = Self.draggingSourceLabel(for: sender)
            return handleRawImageDrop(
                from: sender.draggingPasteboard,
                sourceLabel: sourceLabel,
                target: target,
                acceptable: acceptable
            )
        }
    }

    package func conversationDropTarget(
        for zone: EditorDropZone,
        allowOffscreenCursor: Bool = false
    ) -> DropFilesTarget? {
        switch zone {
        case .composer(let position, _):
            return .text(position)
        case .transcript:
            if let position = composerCursorTextTarget() {
                return .text(position)
            }
            if allowOffscreenCursor, let presentationID = composerPresentationID(), presentationID != 0 {
                return .text(EditorTextTarget(
                    windowID: Self.composerWindowID,
                    presentationID: presentationID,
                    rowIndex: 0,
                    rowID: 0,
                    utf16Offset: 0
                ))
            }
            dispatcher.guiState.conversationDropState.flashRefusal()
            announce("Not attached: scroll the draft back to its cursor or drop directly in the composer")
            return nil
        case .homeComposer, .pane:
            return nil
        }
    }

    private func composerPresentationID() -> UInt64? {
        let panePresentation = dispatcher.visibleEditorPresentation?.textLayout?.panes
            .first(where: { $0.windowID == Self.composerWindowID && $0.presentationID != 0 })?
            .presentationID
        if let panePresentation { return panePresentation }
        let chatPresentation = dispatcher.guiState.agentChatState.promptPresentation
        return chatPresentation != 0 ? chatPresentation : nil
    }

    package func handleRawImageDrop(
        from pasteboard: NSPasteboard,
        sourceLabel: String,
        target: DropFilesTarget,
        acceptable: Bool
    ) -> Bool {
        switch PasteboardImageDrop.extract(from: pasteboard, sourceLabel: sourceLabel) {
        case .none:
            return false
        case .tooLarge(let byteCount, let suggestedName):
            let name = suggestedName.isEmpty ? "image" : suggestedName
            let megabytes = String(format: "%.1f MB", Double(byteCount) / (1024.0 * 1024.0))
            let message = "Not attached: \(name) is \(megabytes), the limit is 25 MB"
            if acceptable {
                dispatcher.guiState.conversationDropState.flashRefusal()
            }
            _ = encoder.send(.log(level: PortLogger.Level.warning.rawValue, message: message))
            announce(message)
            return false
        case .refused(let reason, let suggestedName):
            let name = suggestedName.isEmpty ? "image" : suggestedName
            let message = "Not attached: \(name) (\(reason))"
            if acceptable {
                dispatcher.guiState.conversationDropState.flashRefusal()
            }
            _ = encoder.send(.log(level: PortLogger.Level.warning.rawValue, message: message))
            announce(message)
            return false
        case .image(let image):
            return sendRawImageDrop(image, target: target, acceptable: acceptable)
        }
    }

    /// True when the agent composer is the active keyboard paste target (never source code buffers, modals, act menus, prompts, or Agent Help).
    package var isComposerPasteTargetActive: Bool {
        let owner = focusPolicy.focusOwnerState.decodedOwner
        let chat = dispatcher.guiState.agentChatState
        return owner?.ownsAgentConversation == true
            && owner?.ownsActMenu != true
            && owner?.ownsPrompt != true
            && !dispatcher.guiState.newProjectModalState.visible
            && !dispatcher.guiState.agentHelpState.visible
            && chat.visible
            && chat.promptFocused
    }

    /// Handles `Cmd+V` / Edit > Paste: when the agent composer is active and the pasteboard carries image data without plain text, sends `drop_image_data` (`0xB1`) with `sourceLabel: "clipboard"`; otherwise delegates to `:paste_system_clipboard`.
    @discardableResult
    package func performSystemPaste(from pasteboard: NSPasteboard = .general) -> Bool {
        if isComposerPasteTargetActive,
           Self.pasteboardPlainText(pasteboard) == nil,
           PasteboardImageDrop.previewCandidate(from: pasteboard) != nil
        {
            return handleClipboardImagePaste(from: pasteboard)
        }
        return encoder.send(.pasteSystemClipboard).wasAccepted
    }

    private func handleClipboardImagePaste(from pasteboard: NSPasteboard) -> Bool {
        switch PasteboardImageDrop.extract(from: pasteboard, sourceLabel: "clipboard") {
        case .none:
            return encoder.send(.pasteSystemClipboard).wasAccepted
        case .tooLarge(let byteCount, let suggestedName):
            let name = suggestedName.isEmpty ? "image" : suggestedName
            let megabytes = String(format: "%.1f MB", Double(byteCount) / (1024.0 * 1024.0))
            let message = "Not attached: \(name) is \(megabytes), the limit is 25 MB"
            dispatcher.guiState.conversationDropState.flashRefusal()
            _ = encoder.send(.log(level: PortLogger.Level.warning.rawValue, message: message))
            announce(message)
            return false
        case .refused(let reason, let suggestedName):
            let name = suggestedName.isEmpty ? "image" : suggestedName
            let message = "Not attached: \(name) (\(reason))"
            dispatcher.guiState.conversationDropState.flashRefusal()
            _ = encoder.send(.log(level: PortLogger.Level.warning.rawValue, message: message))
            announce(message)
            return false
        case .image(let image):
            guard let target = composerCursorTextTarget() else {
                let message = "Not attached: scroll the draft back to its cursor or paste directly in the composer"
                dispatcher.guiState.conversationDropState.flashRefusal()
                _ = encoder.send(.log(level: PortLogger.Level.warning.rawValue, message: message))
                announce(message)
                return false
            }
            return sendRawImageDrop(image, target: .text(target), acceptable: true, isClipboardPaste: true)
        }
    }

    private static func pasteboardPlainText(_ pasteboard: NSPasteboard) -> String? {
        guard let text = pasteboard.string(forType: .string), !text.isEmpty else { return nil }
        return text
    }

    private func updateDrag(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let payload = Self.draggedPayload(sender.draggingPasteboard),
              let zone = dropZone(at: convert(sender.draggingLocation, from: nil)) else {
            endDragFeedback()
            return []
        }
        switch payload {
        case .files(let files):
            return showDragFeedback(files.candidates, zone: zone)
        case .rawImage(let candidate):
            if case .pane = zone {
                endDragFeedback()
                return []
            }
            return showDragFeedback([candidate], zone: zone)
        }
    }

    private func showDragFeedback(_ candidates: [DroppedFileCandidate], zone: EditorDropZone) -> NSDragOperation {
        let dropState = dispatcher.guiState.conversationDropState
        switch zone {
        case .composer(_, let caret), .transcript(let caret):
            hidePaneHighlight()
            let preview = ConversationDropPreview(files: candidates, caret: caret.flatMap(conversationLocal))
            dropState.show(preview)
            return preview.attachesAnything ? .copy : []
        case .homeComposer:
            dropState.clear()
            hidePaneHighlight()
            return candidates.allSatisfy(\.isImage) ? .copy : []
        case .pane(_, let outline):
            dropState.clear()
            showPaneHighlight(outline)
            return .copy
        }
    }

    /// For the storyboard: shows the feedback a drag of `files` gives over the middle of the composer or of the transcript,
    /// through the same hit test a real drag uses. Returns false when the conversation is not on screen.
    package func showStoryboardDrag(_ files: [DroppedFileCandidate], overComposer: Bool) -> Bool {
        guard let conversation = conversationFrame() else { return false }
        let point: CGPoint
        if overComposer {
            guard let clip = dispatcher.visibleEditorPresentation?.textLayout?.promptTransform?.clip else { return false }
            point = CGPoint(x: clip.midX, y: clip.midY)
        } else {
            point = CGPoint(x: conversation.midX, y: conversation.minY + conversation.height / 3)
        }
        guard let zone = dropZone(at: point), zone.onConversation else { return false }
        _ = showDragFeedback(files, zone: zone)
        return true
    }

    private func endDragFeedback() {
        dispatcher.guiState.conversationDropState.clear()
        hidePaneHighlight()
    }

    /// File URLs or file promises when present; otherwise raw image pasteboard data (from browsers, Photos, etc.).
    private static func draggedPayload(_ pasteboard: NSPasteboard) -> DraggedPayload? {
        if let files = draggedFiles(pasteboard) {
            return .files(files)
        }
        if let candidate = PasteboardImageDrop.previewCandidate(from: pasteboard) {
            return .rawImage(candidate)
        }
        return nil
    }

    /// The dragged files: URLs when the drag has them, else the promises it offers. Nil when it carries no files.
    private static func draggedFiles(_ pasteboard: NSPasteboard) -> DraggedFiles? {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !urls.isEmpty { return DraggedFiles(urls: urls, promises: []) }
        let promises = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver] ?? []
        return promises.isEmpty ? nil : DraggedFiles(urls: [], promises: promises)
    }

    /// Best-effort dragging application name when the drag originated outside Minga.
    private static func draggingSourceLabel(for sender: NSDraggingInfo) -> String {
        if sender.draggingSource != nil {
            return "Minga"
        }
        guard !NSApp.isActive,
              let front = NSWorkspace.shared.frontmostApplication,
              front.bundleIdentifier != Bundle.main.bundleIdentifier,
              let name = front.localizedName,
              !name.isEmpty else {
            return ""
        }
        return name
    }

    @discardableResult
    private func sendRawImageDrop(
        _ image: DroppedImageData,
        target: DropFilesTarget,
        acceptable: Bool,
        isClipboardPaste: Bool = false
    ) -> Bool {
        inlineObjectState.nextDropID &+= 1
        if inlineObjectState.nextDropID == 0 { inlineObjectState.nextDropID = 1 }
        let dropID = inlineObjectState.nextDropID
        if acceptable { inlineObjectState.acceptableDrops.insert(dropID) }
        if isClipboardPaste { inlineObjectState.clipboardDrops.insert(dropID) }
        return encoder.send(.dropImageData(dropID: dropID, target: target, image: image)).wasAccepted
    }

    /// Where a drop at `point` lands, judged from the frame on screen.
    func dropZone(at point: CGPoint) -> EditorDropZone? {
        if let region = dispatcher.guiState.emptyStateState.composerDropRegion(in: self), region.rect.contains(point) {
            return .homeComposer(offer: region.offer)
        }
        let presentation = dispatcher.visibleEditorPresentation
        let layout = presentation?.textLayout
        if let conversation = conversationFrame(), conversation.contains(point) {
            if let clip = layout?.promptTransform?.clip, clip.contains(point),
               let position = composerTextPosition(at: point) {
                return .composer(position, caret: layout?.caretRect(for: position))
            }
            return .transcript(caret: composerCursorCaret())
        }
        let pane = layout?.panes.first { $0.windowID != Self.composerWindowID && $0.rect.contains(point) }
        let position = pane.flatMap { _ in layout?.hit(at: point)?.target }
        return .pane(position, outline: pane?.rect ?? bounds)
    }

    /// The conversation's frame in this view, as ContentView places it over the editor surface.
    func conversationFrame() -> CGRect? {
        let chat = dispatcher.guiState.agentChatState
        guard chat.visible, let rect = chat.conversationRect, let geometry = chat.conversationPaneGeometry else { return nil }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        return geometry.frame(for: rect, viewport: bounds.size, displayScale: scale)
    }

    /// The composer position under `point`: the nearest character boundary, or the nearer edge of an inline object.
    func composerTextPosition(at point: CGPoint) -> EditorTextTarget? {
        guard let presentation = dispatcher.visibleEditorPresentation,
              let hit = presentation.textLayout?.hit(at: point, capturedWindowID: Self.composerWindowID) else { return nil }
        let object = presentation.geometry?.inlineObjects.first {
            $0.windowID == Self.composerWindowID && $0.start.rowID == hit.target.rowID
                && point.x >= $0.rect.minX && point.x < $0.rect.maxX
        }
        return object?.nearerEdge(to: point.x) ?? hit.target
    }

    /// One row of the committed composer window, used to resolve transcript drops against the release-time presentation.
    package struct ComposerCursorRow: Equatable, Sendable {
        package let storeIndex: UInt32
        package let rowID: UInt64
        package let text: String

        package init(storeIndex: UInt32, rowID: UInt64, text: String) {
            self.storeIndex = storeIndex
            self.rowID = rowID
            self.text = text
        }
    }

    /// Resolves the editor's exact cursor position in the presented composer rows to a wire `EditorTextTarget`, returning nil whenever the cursor is absent from the presented rows (for example when scrolled off-screen, even within a single wrapped line).
    package static func resolveComposerCursorTarget(
        presentationID: UInt64,
        accessibilityCursor: GUIAccessibilityCursor?,
        rowAtPresentationRow: (Int) -> ComposerCursorRow?
    ) -> EditorTextTarget? {
        guard presentationID != 0,
              let cursor = accessibilityCursor,
              let row = rowAtPresentationRow(Int(cursor.row)) else {
            return nil
        }
        let clampedUTF16 = min(cursor.utf16, UInt32(row.text.utf16.count))
        return EditorTextTarget(
            windowID: composerWindowID,
            presentationID: presentationID,
            rowIndex: row.storeIndex,
            rowID: row.rowID,
            utf16Offset: clampedUTF16
        )
    }

    /// The release-time composer cursor position for raw-image transcript drops, or nil if no composer presentation is committed or the cursor is absent from the presented rows.
    private func composerCursorTextTarget() -> EditorTextTarget? {
        guard let presentation = dispatcher.visibleEditorPresentation,
              let content = presentation.snapshot.content(for: Self.composerWindowID) else {
            return nil
        }
        let chat = dispatcher.guiState.agentChatState
        let panePresentation = presentation.textLayout?.panes
            .first(where: { $0.windowID == Self.composerWindowID && $0.presentationID != 0 })?
            .presentationID
        let presentationID = panePresentation ?? chat.promptPresentation
        return Self.resolveComposerCursorTarget(
            presentationID: presentationID,
            accessibilityCursor: content.accessibilityCursor
        ) { presentationRow in
            content.row(atPresentationRow: presentationRow).map { row in
                ComposerCursorRow(
                    storeIndex: UInt32(row.storeIndex),
                    rowID: row.rowID,
                    text: row.text
                )
            }
        }
    }

    /// A caret at the composer's cursor, for a drag over the transcript.
    private func composerCursorCaret() -> CGRect? {
        guard let presentation = dispatcher.visibleEditorPresentation,
              let layout = presentation.textLayout,
              let cursor = presentation.snapshot.content(for: Self.composerWindowID)?.accessibilityCursor,
              let point = layout.cursor(windowID: Self.composerWindowID, row: cursor.row, utf16: cursor.utf16),
              let row = layout.panes.first(where: { $0.windowID == Self.composerWindowID })?.rows
                .first(where: { $0.presentationRow == Int(cursor.row) }) else { return nil }
        return CGRect(x: point.x - 1, y: point.y, width: 2, height: row.rect.height)
    }

    /// `rect` in the conversation's own coordinates, where `ConversationDropOverlay` draws.
    private func conversationLocal(_ rect: CGRect) -> CGRect? {
        guard let frame = conversationFrame() else { return nil }
        return rect.offsetBy(dx: -frame.minX, dy: -frame.minY)
    }

    private func showPaneHighlight(_ rect: CGRect) {
        let path = CGPath(roundedRect: rect.insetBy(dx: Spacing.hairline, dy: Spacing.hairline),
                          cornerWidth: Radius.md, cornerHeight: Radius.md, transform: nil)
        if let highlight = inlineObjectState.paneHighlight {
            highlight.path = path
            return
        }
        guard let metalLayer = layer else { return }
        let accent = dispatcher.guiState.themeColors.roleColor(.focus)
        let highlight = CAShapeLayer()
        highlight.path = path
        highlight.strokeColor = NSColor(accent).cgColor
        highlight.fillColor = NSColor(accent).withAlphaComponent(0.06).cgColor
        highlight.lineWidth = Spacing.hairline
        metalLayer.addSublayer(highlight)
        inlineObjectState.paneHighlight = highlight
    }

    private func hidePaneHighlight() {
        inlineObjectState.paneHighlight?.removeFromSuperlayer()
        inlineObjectState.paneHighlight = nil
    }

    /// Sends one drop. Promised files are received into a temporary folder first, then sent as paths.
    @discardableResult
    private func sendDrop(_ files: DraggedFiles, target: DropFilesTarget, acceptable: Bool) -> Bool {
        inlineObjectState.nextDropID &+= 1
        if inlineObjectState.nextDropID == 0 { inlineObjectState.nextDropID = 1 }
        let dropID = inlineObjectState.nextDropID
        guard !files.promises.isEmpty else {
            if acceptable { inlineObjectState.acceptableDrops.insert(dropID) }
            let paths = files.urls.map { url in
                if case .homeComposer = target {
                    return url.deletingLastPathComponent().resolvingSymlinksInPath()
                        .appendingPathComponent(url.lastPathComponent).path
                }
                return url.path
            }
            return encoder.send(.dropFiles(dropID: dropID, target: target, paths: paths)).wasAccepted
        }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("minga-drops", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            promisedFilesMissing()
            return false
        }
        let isHome: Bool
        if case .homeComposer(let offer) = target {
            guard sendHomePromise("composer_image_promise", offer: offer, dropID: dropID) else {
                try? FileManager.default.removeItem(at: folder)
                return false
            }
            isHome = true
            inlineObjectState.homePromiseDeadlines[dropID] = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    return
                }
                if let self {
                    if self.inlineObjectState.pendingPromises[dropID] != nil {
                        self.promisedFilesMissing()
                    }
                    self.retireHomePromise(dropID: dropID)
                } else {
                    try? FileManager.default.removeItem(at: folder)
                }
            }
        } else {
            isHome = false
        }
        let expected = files.promises.reduce(0) { $0 + max($1.fileTypes.count, 1) }
        inlineObjectState.pendingPromises[dropID] = EditorInlineObjectState.PendingPromises(
            target: target, folder: folder, remaining: expected, paths: [], acceptable: acceptable)
        let homeFolder = isHome ? folder.resolvingSymlinksInPath() : nil
        for receiver in files.promises {
            receiver.receivePromisedFiles(atDestination: folder, options: [:], operationQueue: Self.promiseQueue) { [weak self] url, error in
                let path: String?
                if error != nil {
                    path = nil
                } else if let homeFolder {
                    path = url.deletingLastPathComponent().resolvingSymlinksInPath().path == homeFolder.path
                        ? homeFolder.appendingPathComponent(url.lastPathComponent).path : nil
                } else {
                    path = url.path
                }
                Task { @MainActor [weak self] in
                    if isHome, self?.inlineObjectState.homePromiseDeadlines[dropID] == nil {
                        // A provider can finish writing after we have retired the drop.
                        try? FileManager.default.removeItem(at: folder)
                        return
                    }
                    self?.promisedFileArrived(dropID: dropID, path: path)
                }
            }
        }
        return true
    }

    private static let promiseQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "minga.drop-promises"
        return queue
    }()

    private func promisedFileArrived(dropID: UInt32, path: String?) {
        guard var pending = inlineObjectState.pendingPromises[dropID] else { return }
        if let path { pending.paths.append(path) }
        pending.remaining -= 1
        guard pending.remaining <= 0 else {
            inlineObjectState.pendingPromises[dropID] = pending
            return
        }
        inlineObjectState.pendingPromises[dropID] = nil
        guard !pending.paths.isEmpty else {
            cancelHomePromise(pending.target, dropID: dropID)
            retireHomePromise(dropID: dropID)
            try? FileManager.default.removeItem(at: pending.folder)
            promisedFilesMissing()
            return
        }
        inlineObjectState.promiseFolders[dropID] = pending.folder
        if pending.acceptable { inlineObjectState.acceptableDrops.insert(dropID) }
        let result = encoder.send(.dropFiles(dropID: dropID, target: pending.target, paths: pending.paths))
        if !result.wasAccepted, retireHomePromise(dropID: dropID) {
            cancelHomePromise(pending.target, dropID: dropID)
            announce("Not attached: the editor could not accept the dropped file")
        }
    }

    private func sendHomePromise(_ action: String, offer: UInt64, dropID: UInt32) -> Bool {
        encoder.send(.surfaceActionPayload(
            surface: .singleton(.emptyState), offer: Wire.SurfaceID.singletonOffer, actionID: action,
            rowID: UInt64(dropID), auxID: offer, payload: ""
        )).wasAccepted
    }

    private func cancelHomePromise(_ target: DropFilesTarget, dropID: UInt32) {
        if case .homeComposer(let offer) = target {
            _ = sendHomePromise("composer_image_cancel", offer: offer, dropID: dropID)
        }
    }

    @discardableResult
    private func retireHomePromise(dropID: UInt32) -> Bool {
        guard let deadline = inlineObjectState.homePromiseDeadlines.removeValue(forKey: dropID) else { return false }
        deadline.cancel()
        let folder = inlineObjectState.pendingPromises.removeValue(forKey: dropID)?.folder
            ?? inlineObjectState.promiseFolders.removeValue(forKey: dropID)
        if let folder {
            try? FileManager.default.removeItem(at: folder)
        }
        return true
    }

    /// No promised file arrived (the screenshot went away before the drop resolved), so there is nothing to send:
    /// the outline flashes and VoiceOver says why, as a refusal from the BEAM would.
    private func promisedFilesMissing() {
        dispatcher.guiState.conversationDropState.flashRefusal()
        announce("Not attached: the dropped file could not be received")
    }

    private func announce(_ text: String) {
        NSAccessibility.post(
            element: self, notification: .announcementRequested,
            userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue]
        )
    }

    /// Whether a successful conversation drop should release a native panel's keyboard focus
    /// and reclaim the editor responder for immediate Vim typing.
    /// Handles Vim Insert directly, Vim Insert with a completion popup open (using the last
    /// non-completion focused composer editing model), and Normal-to-Insert frame transitions.
    /// CUA drops and unfocused/non-agent states return false.
    package static func shouldReleaseNativePanelAfterDrop(
        chatVisible: Bool,
        promptFocused: Bool,
        statusMode: EditorMode?,
        ownsAgentConversation: Bool,
        composerHints: [AgentComposerHint],
        completionOpen: Bool,
        lastFocusedComposerIsVim: Bool?,
        transitionedToInsert: Bool
    ) -> Bool {
        guard chatVisible, promptFocused, statusMode == .insert, ownsAgentConversation else {
            return false
        }
        let hasVimInsertHint = composerHints.contains { $0.keys == "esc" && $0.action == "normal" }
        return hasVimInsertHint
            || transitionedToInsert
            || (completionOpen && lastFocusedComposerIsVim == true)
    }

    /// Marks `dropID` as an acceptable conversation drop (used by the send paths and unit tests).
    package func recordAcceptableConversationDrop(_ dropID: UInt32) {
        inlineObjectState.acceptableDrops.insert(dropID)
    }

    /// Releases native panel focus once the BEAM's frame transitions a pending Vim drop into Insert mode.
    func consumePendingVimDropFocusIfReady() {
        guard inlineObjectState.pendingVimDropFocus else { return }
        inlineObjectState.pendingVimDropFocus = false
        let chat = dispatcher.guiState.agentChatState
        guard Self.shouldReleaseNativePanelAfterDrop(
            chatVisible: chat.visible,
            promptFocused: chat.promptFocused,
            statusMode: statusBarState?.mode,
            ownsAgentConversation: focusPolicy.decodedOwner?.ownsAgentConversation == true,
            composerHints: chat.composerHints,
            completionOpen: chat.promptCompletion != nil,
            lastFocusedComposerIsVim: chat.lastFocusedComposerIsVim,
            transitionedToInsert: true
        ) else { return }
        focusPolicy.returnFocusFromNativePanel()
        focusPolicy.fileDropDidComplete()
    }

    /// The BEAM answered a drop: VoiceOver speaks the result, and a refusal the preview did not foresee flashes the outline once.
    package func dropDidFinish(_ result: DropResult) {
        let acceptable = inlineObjectState.acceptableDrops.remove(result.dropID) != nil
        let isClipboardPaste = inlineObjectState.clipboardDrops.remove(result.dropID) != nil
        if acceptable, result.outcome == .refused {
            if !isClipboardPaste {
                inlineObjectState.pendingVimDropFocus = false
            }
            dispatcher.guiState.conversationDropState.flashRefusal()
        } else if acceptable, !isClipboardPaste, result.outcome == .attached {
            let chat = dispatcher.guiState.agentChatState
            let ready = Self.shouldReleaseNativePanelAfterDrop(
                chatVisible: chat.visible,
                promptFocused: chat.promptFocused,
                statusMode: statusBarState?.mode,
                ownsAgentConversation: focusPolicy.decodedOwner?.ownsAgentConversation == true,
                composerHints: chat.composerHints,
                completionOpen: chat.promptCompletion != nil,
                lastFocusedComposerIsVim: chat.lastFocusedComposerIsVim,
                transitionedToInsert: false
            )
            if ready {
                inlineObjectState.pendingVimDropFocus = false
                focusPolicy.returnFocusFromNativePanel()
                focusPolicy.fileDropDidComplete()
            } else {
                inlineObjectState.pendingVimDropFocus = statusBarState?.mode == .normal
            }
        }
        // A promised file the BEAM opened in an editor pane is that buffer's file now, so its folder stays.
        if !retireHomePromise(dropID: result.dropID),
           let folder = inlineObjectState.promiseFolders.removeValue(forKey: result.dropID), result.outcome != .opened {
            try? FileManager.default.removeItem(at: folder)
        }
        guard !result.announcement.isEmpty else { return }
        announce(result.announcement)
    }

    // MARK: Pointer on a capsule

    /// The capsule and part under `point` in the frame on screen, or nil.
    func inlineObjectHover(at point: CGPoint) -> InlineObjectHover? {
        guard let object = dispatcher.visibleEditorPresentation?.geometry?.inlineObjectHit(at: point) else { return nil }
        return InlineObjectHover(windowID: object.windowID, objectID: object.objectID, kind: object.kind, onRemove: object.part(at: point) == .remove)
    }

    /// Hover is local presentation: it lightens the capsule; for image markers it also turns the icon into ×, shows the pointing hand, and opens a preview popover after a 400 ms rest. File mentions also turn the icon into × and show the pointing hand on the remove slot, without opening an image preview.
    func setInlineObjectHover(_ hover: InlineObjectHover?) {
        guard hover != inlineObjectState.hover else { return }
        inlineObjectState.hover = hover
        let wantsHand = hover?.kind == .image || (hover?.kind == .file && hover?.onRemove == true)
        if wantsHand != inlineObjectState.handCursorPushed {
            inlineObjectState.handCursorPushed = wantsHand
            if wantsHand { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
        scheduleInlineObjectPreview(for: hover?.kind == .image ? hover : nil)
        invalidateLocalPresentation()
    }

    /// Shows the image preview popover after a 400 ms hover rest, or closes it after a 150 ms grace period.
    private func scheduleInlineObjectPreview(for hover: InlineObjectHover?) {
        inlineObjectState.previewTimer?.cancel()
        inlineObjectState.previewTimer = nil
        if let hover {
            if inlineObjectState.previewObjectID == hover.objectID { return }
            inlineObjectState.previewTimer = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled, let self else { return }
                self.showInlineObjectPreview(windowID: hover.windowID, objectID: hover.objectID)
            }
        } else if inlineObjectState.previewPopover != nil {
            scheduleInlineObjectPreviewDismiss()
        }
    }

    private func scheduleInlineObjectPreviewDismiss() {
        inlineObjectState.previewTimer?.cancel()
        inlineObjectState.previewTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self else { return }
            if self.inlineObjectState.popoverHovered {
                return
            }
            if let frame = self.inlineObjectState.previewPopover?.contentViewController?.view.window?.frame,
               frame.insetBy(dx: -Spacing.xs, dy: -Spacing.xs).contains(NSEvent.mouseLocation) {
                return
            }
            self.dismissInlineObjectPreview()
        }
    }

    /// Computes the anchor rect and preferred edge for an inline-object preview popover in flipped coordinates.
    ///
    /// Keeps the marker's horizontal bounds while extending the vertical span to include the visible caret row,
    /// so even when AppKit overrides `preferredEdge` near a screen edge, the popover stays clear of the caret line.
    package static func inlineObjectPreviewAnchor(
        markerRect: CGRect,
        caretRect: CGRect?
    ) -> (rect: CGRect, preferredEdge: NSRectEdge) {
        guard let caretRect else { return (markerRect, .minY) }
        let minY = min(markerRect.minY, caretRect.minY)
        let maxY = max(markerRect.maxY, caretRect.maxY)
        let anchorRect = CGRect(x: markerRect.minX, y: minY, width: markerRect.width, height: maxY - minY)
        let preferredEdge: NSRectEdge = caretRect.midY < markerRect.minY ? .maxY : .minY
        return (anchorRect, preferredEdge)
    }

    /// Opens the preview popover anchored to the capsule for `(windowID, objectID)`.
    package func showInlineObjectPreview(windowID: UInt16, objectID: UInt32, focused: Bool = false) {
        guard let object = dispatcher.visibleEditorPresentation?.geometry?.inlineObjects.first(where: {
            $0.windowID == windowID && $0.objectID == objectID && $0.kind == .image
        }) else { return }
        let cache = dispatcher.guiState.assetThumbnailCache

        let view = LiveImagePreviewPopover(
            cache: cache,
            windowID: windowID,
            objectID: objectID,
            fallbackLabel: object.label,
            fallbackDetails: object.accessibilityLabel,
            themeColors: dispatcher.guiState.themeColors,
            focused: focused,
            onOpen: { [weak self] in
                self?.dismissInlineObjectPreview()
                self?.encoder.send(.inlineObjectAction(objectID: objectID, intent: .open))
            },
            onRemove: { [weak self] in
                self?.dismissInlineObjectPreview()
                self?.encoder.send(.inlineObjectAction(objectID: objectID, intent: .remove))
            },
            onHoverChanged: { [weak self] isHovering in
                guard let self, self.inlineObjectState.previewObjectID == objectID else { return }
                self.inlineObjectState.popoverHovered = isHovering
                if isHovering {
                    self.inlineObjectState.previewTimer?.cancel()
                    self.inlineObjectState.previewTimer = nil
                } else if !self.inlineObjectState.previewFocused, self.inlineObjectState.hover == nil {
                    self.scheduleInlineObjectPreviewDismiss()
                }
            }
        )

        dismissInlineObjectPreview()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = !scrollAnimationsReduceMotionDisabled && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let delegate = InlineObjectPopoverDelegate { [weak self, weak popover] in
            guard let self, let popover else { return }
            if self.inlineObjectState.previewPopover === popover {
                self.clearInlineObjectPreviewState()
            }
        }
        popover.delegate = delegate
        let controller = NSHostingController(rootView: view)
        popover.contentViewController = controller
        // EditorNSView is flipped, so .minY places the popover above the anchor; extend the vertical anchor to include the caret row so AppKit flips stay clear of it too.
        let caretRect = windowID == Self.composerWindowID ? composerCursorCaret() : nil
        let anchor = Self.inlineObjectPreviewAnchor(markerRect: object.rect, caretRect: caretRect)
        popover.show(relativeTo: anchor.rect, of: self, preferredEdge: anchor.preferredEdge)
        inlineObjectState.previewPopover = popover
        inlineObjectState.previewPopoverDelegate = delegate
        inlineObjectState.previewObjectID = objectID
        inlineObjectState.previewFocused = focused

        if focused {
            inlineObjectState.previewKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.inlineObjectState.previewObjectID == objectID else { return event }
                let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
                // Allow Tab and Space through so VoiceOver / keyboard focus navigation and focused button activation keep working.
                if event.keyCode == 48 || event.keyCode == 49 {
                    return event
                }
                if event.keyCode == 36 || event.keyCode == 76 {
                    if let popWindow = self.inlineObjectState.previewPopover?.contentViewController?.view.window,
                       NSApp.keyWindow === popWindow,
                       popWindow.firstResponder is NSButton {
                        return event
                    }
                    self.dismissInlineObjectPreview()
                    self.encoder.send(.inlineObjectAction(objectID: objectID, intent: .open))
                    return nil
                }
                if event.keyCode == 53 {
                    self.dismissInlineObjectPreview()
                    return nil
                }
                if mods.isEmpty, event.charactersIgnoringModifiers == "x" {
                    self.dismissInlineObjectPreview()
                    self.encoder.send(.inlineObjectAction(objectID: objectID, intent: .remove))
                    return nil
                }
                self.dismissInlineObjectPreview()
                return event
            }
        }
    }

    /// The AppKit window hosting the active inline-object preview popover, if one is open.
    package var inlineObjectPreviewPopoverWindow: NSWindow? {
        inlineObjectState.previewPopover?.contentViewController?.view.window
    }

    /// Shows the preview popover for the first image inline object on screen (Storyboard capture only).
    package func showStoryboardInlineObjectPreview(focused: Bool) -> Bool {
        guard let first = dispatcher.visibleEditorPresentation?.geometry?.inlineObjects.first(where: { $0.kind == .image }) else { return false }
        if !focused {
            setInlineObjectHover(InlineObjectHover(windowID: first.windowID, objectID: first.objectID, kind: first.kind, onRemove: false))
        }
        showInlineObjectPreview(windowID: first.windowID, objectID: first.objectID, focused: focused)
        return true
    }

    /// Immediately closes any open inline-object preview popover.
    package func dismissInlineObjectPreview() {
        let popover = inlineObjectState.previewPopover
        clearInlineObjectPreviewState()
        popover?.performClose(nil)
    }

    private func clearInlineObjectPreviewState() {
        inlineObjectState.previewTimer?.cancel()
        inlineObjectState.previewTimer = nil
        if let monitor = inlineObjectState.previewKeyMonitor {
            NSEvent.removeMonitor(monitor)
            inlineObjectState.previewKeyMonitor = nil
        }
        inlineObjectState.previewPopover = nil
        inlineObjectState.previewPopoverDelegate = nil
        inlineObjectState.previewObjectID = nil
        inlineObjectState.popoverHovered = false
        inlineObjectState.previewFocused = false
    }

    /// A left press on an image capsule or on a file mention's remove slot, without Shift (Shift extends a selection through it as text). Returns whether it took the press.
    /// Paste capsules and file-mention bodies fall through to ordinary text clicks.
    func beginInlineObjectPress(_ event: NSEvent) -> Bool {
        guard !event.modifierFlags.contains(.shift) else { return false }
        let point = convert(event.locationInWindow, from: nil)
        guard let object = dispatcher.visibleEditorPresentation?.geometry?.inlineObjectHit(at: point),
              let part = object.part(at: point),
              object.kind == .image || (object.kind == .file && part == .remove) else { return false }
        inlineObjectState.press = EditorInlineObjectState.Press(object: object, part: part, origin: point)
        return true
    }

    /// Moves a capsule press; past a few points an image press becomes a drag that shows where the object would land. File mentions never drag. Returns whether it took the event.
    func continueInlineObjectPress(_ event: NSEvent) -> Bool {
        guard var press = inlineObjectState.press else { return false }
        let point = convert(event.locationInWindow, from: nil)
        let dragging = press.advanceDrag(to: point, threshold: Spacing.xs)
        inlineObjectState.press = press
        guard dragging else { return true }
        let landing = composerLanding(at: point)
        let caret = landing.flatMap { dispatcher.visibleEditorPresentation?.textLayout?.caretRect(for: $0) }
        dispatcher.guiState.conversationDropState.showMoveCaret(caret.flatMap(conversationLocal))
        return true
    }

    /// Releases a capsule press: a click opens the object or, on ×, removes it; a drag released over the composer moves it there.
    /// Returns whether it took the event, which never also becomes a text click.
    func endInlineObjectPress(_ event: NSEvent) -> Bool {
        guard let press = inlineObjectState.press else { return false }
        inlineObjectState.press = nil
        dispatcher.guiState.conversationDropState.showMoveCaret(nil)
        let objectID = press.object.objectID
        if press.dragging && press.object.kind == .image {
            let point = convert(event.locationInWindow, from: nil)
            // Released outside the composer, the move is cancelled.
            if let landing = composerLanding(at: point) {
                encoder.send(.inlineObjectAction(objectID: objectID, intent: .move(landing)))
            }
        } else if press.part == .remove {
            encoder.send(.inlineObjectAction(objectID: objectID, intent: .remove))
        } else if press.object.kind == .image {
            encoder.send(.inlineObjectAction(objectID: objectID, intent: .open))
        }
        return true
    }

    /// A right-click on an image capsule opens its act menu. Returns whether an image capsule took the click.
    func inlineObjectSecondaryPress(at point: CGPoint) -> Bool {
        guard let object = dispatcher.visibleEditorPresentation?.geometry?.inlineObjectHit(at: point),
              object.kind == .image else { return false }
        encoder.send(.inlineObjectAction(objectID: object.objectID, intent: .actMenu))
        return true
    }

    private func composerLanding(at point: CGPoint) -> EditorTextTarget? {
        guard let clip = dispatcher.visibleEditorPresentation?.textLayout?.promptTransform?.clip, clip.contains(point) else { return nil }
        return composerTextPosition(at: point)
    }

    /// The opacity of each composer object still fading in, for the frame about to draw.
    func inlineObjectOpacities(snapshot: CommittedEditorSnapshot, composerShown: Bool, reduceMotion: Bool) -> [UInt32: Float] {
        let content = composerShown ? snapshot.content(for: Self.composerWindowID) : nil
        var objects = Set<UInt32>()
        if let content {
            for index in 0..<content.rowCount {
                guard let row = content.row(at: index), row.inlineObjectCount > 0 else { continue }
                for object in row.inlineObjects { objects.insert(object.objectID) }
            }
        }
        let presentation = content == nil ? nil : snapshot.metadata.textPresentations[Self.composerWindowID]
        return inlineObjectState.fade.opacities(
            objects: objects, presentation: presentation, now: CACurrentMediaTime(), reduceMotion: reduceMotion)
    }

    /// A capsule the presented frame no longer draws is no longer hovered or pressed.
    func reconcileInlineObjects(with geometry: PresentedEditorGeometry) {
        if let hover = inlineObjectState.hover,
           !geometry.inlineObjects.contains(where: { $0.windowID == hover.windowID && $0.objectID == hover.objectID }) {
            setInlineObjectHover(nil)
        }
        if let previewID = inlineObjectState.previewObjectID,
           !geometry.inlineObjects.contains(where: { $0.objectID == previewID }) {
            dismissInlineObjectPreview()
        }
        let ids = geometry.inlineObjects.map(\.objectID)
        if ids != inlineObjectState.accessibilityObjectIDs {
            inlineObjectState.accessibilityObjectIDs = ids
            NSAccessibility.post(element: self, notification: .layoutChanged)
        }
    }

    /// Ends every drop, hover and press tied to the replaced connection.
    func resetInlineObjectInteraction() {
        dismissInlineObjectPreview()
        setInlineObjectHover(nil)
        inlineObjectState.press = nil
        inlineObjectState.pendingVimDropFocus = false
        inlineObjectState.acceptableDrops.removeAll()
        for dropID in Array(inlineObjectState.homePromiseDeadlines.keys) {
            retireHomePromise(dropID: dropID)
        }
        inlineObjectState.pendingPromises.removeAll()
        endDragFeedback()
        dispatcher.guiState.conversationDropState.showMoveCaret(nil)
        dispatcher.guiState.assetThumbnailCache.reset()
    }

    // MARK: Accessibility

    /// One accessibility element per capsule the composer pane shows, anchored to its frame. Image markers expose Open and Remove actions; file mentions expose Remove; collapsed pastes expose their spoken label without actions.
    func inlineObjectAccessibilityElements(windowID: UInt16, parent: NSAccessibilityElement) -> [NSAccessibilityElement] {
        let objects = dispatcher.visibleEditorPresentation?.geometry?.inlineObjects.filter { $0.windowID == windowID } ?? []
        var cache = inlineObjectState.accessibilityElements
        let elements = objects.map { object -> NSAccessibilityElement in
            let element: EditorInlineObjectAccessibilityElement
            if let existing = cache[object.objectID], existing.kind == object.kind {
                element = existing
            } else {
                element = EditorInlineObjectAccessibilityElement(objectID: object.objectID, kind: object.kind) { [weak self] intent in
                    self?.encoder.send(.inlineObjectAction(objectID: object.objectID, intent: intent))
                }
            }
            cache[object.objectID] = element
            let baseLabel = object.accessibilityLabel.isEmpty ? object.label : object.accessibilityLabel
            let label: String
            if object.kind == .image,
               let decoded = dispatcher.guiState.assetThumbnailCache.image(windowID: windowID, objectID: object.objectID) {
                label = "\(baseLabel), \(decoded.pixelWidth) by \(decoded.pixelHeight) pixels"
            } else {
                label = baseLabel
            }
            element.update(label: label, frame: accessibilityScreenRect(for: object.rect), parent: parent)
            return element
        }
        let live = Set(objects.map(\.objectID))
        inlineObjectState.accessibilityElements = cache.filter { live.contains($0.key) }
        return elements
    }
}

/// What a drag carries: local files/promises (preferred) or raw image bytes without a file URL.
private enum DraggedPayload {
    case files(DraggedFiles)
    case rawImage(DroppedFileCandidate)
}

/// Result of extracting raw image bytes from an `NSPasteboard` when no file URL is present (#5300).
package enum PasteboardImageExtraction: Equatable {
    case none
    case image(DroppedImageData)
    case tooLarge(byteCount: Int, suggestedName: String)
    case refused(reason: String, suggestedName: String)
}

/// Extracts raw image payloads (PNG, WebP, GIF, JPEG, or TIFF converted to PNG) from an `NSPasteboard`
/// when no file URL or file promise is present.
package enum PasteboardImageDrop {
    private static let urlNameType = NSPasteboard.PasteboardType("public.url-name")
    private static let maxUncompressedTiffBytes = 64 * 1024 * 1024
    private static let maxDimension = 16_384
    private static let maxPixels: Int64 = 67_108_864
    private static let maxAllocBytes: Int64 = 300 * 1024 * 1024
    private static let maxLongEdge = 1568

    private static let directTypes: [(NSPasteboard.PasteboardType, String)] = [
        (.png, "image/png"),
        (NSPasteboard.PasteboardType(UTType.webP.identifier), "image/webp"),
        (NSPasteboard.PasteboardType(UTType.gif.identifier), "image/gif"),
        (NSPasteboard.PasteboardType(UTType.jpeg.identifier), "image/jpeg"),
    ]

    /// Lightweight preview candidate inspected during drag hover without reading full image bytes.
    package static func previewCandidate(from pasteboard: NSPasteboard) -> DroppedFileCandidate? {
        guard let types = pasteboard.types else { return nil }
        let hasImage = EditorNSView.draggedImageTypes.contains { types.contains($0) }
        guard hasImage else { return nil }
        let name = suggestedImageName(from: pasteboard)
        return DroppedFileCandidate(name: name.isEmpty ? nil : name, isImage: true)
    }

    /// Reads raw image bytes from `pasteboard` when no file URL is present, converting TIFF to PNG and enforcing the 25 MB cap.
    package static func extract(from pasteboard: NSPasteboard, sourceLabel: String = "") -> PasteboardImageExtraction {
        let suggestedName = suggestedImageName(from: pasteboard)
        for (pbType, mediaType) in directTypes {
            if let data = pasteboard.data(forType: pbType), !data.isEmpty {
                if data.count > DroppedImageData.maxBytes {
                    return .tooLarge(byteCount: data.count, suggestedName: suggestedName)
                }
                return .image(DroppedImageData(
                    mediaType: mediaType,
                    suggestedName: suggestedName,
                    sourceLabel: sourceLabel,
                    data: data
                ))
            }
        }
        if let tiffData = pasteboard.data(forType: .tiff), !tiffData.isEmpty {
            if tiffData.count > maxUncompressedTiffBytes {
                return .tooLarge(byteCount: tiffData.count, suggestedName: suggestedName)
            }
            if let refusal = preflightTIFF(tiffData) {
                return .refused(reason: refusal, suggestedName: suggestedName)
            }
            guard let rep = NSBitmapImageRep(data: tiffData),
                  let pngData = rep.representation(using: .png, properties: [:]),
                  !pngData.isEmpty else {
                return .none
            }
            if pngData.count > DroppedImageData.maxBytes {
                return .tooLarge(byteCount: pngData.count, suggestedName: suggestedName)
            }
            return .image(DroppedImageData(
                mediaType: "image/png",
                suggestedName: suggestedName,
                sourceLabel: sourceLabel,
                data: pngData
            ))
        }
        return .none
    }

    private static func preflightTIFF(_ tiffData: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(tiffData as CFData, nil),
              CGImageSourceGetCount(source) >= 1,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              w > 0, h > 0 else {
            return nil
        }
        let depth = (props[kCGImagePropertyDepth] as? NSNumber)?.intValue ?? 8
        return preflightTIFFProperties(width: w, height: h, depth: depth, encodedByteCount: tiffData.count)
    }

    /// Validates decoded TIFF dimensions, bit depth, and working-memory budget without risking integer overflow.
    package static func preflightTIFFProperties(width w: Int, height h: Int, depth: Int, encodedByteCount: Int) -> String? {
        guard w > 0, h > 0 else { return nil }
        if w > maxDimension || h > maxDimension {
            return "image dimensions (\(w)x\(h)) exceed the \(maxDimension)px limit"
        }
        let maxDepth = 64
        guard depth <= maxDepth else {
            return "image decoded working memory (\(w)x\(h)) exceeds the 300 MiB safety limit"
        }
        let bytesPerSample = Int64(max(1, (max(0, depth) + 7) / 8))
        let w64 = Int64(w)
        let h64 = Int64(h)
        let encoded64 = Int64(max(0, encodedByteCount))
        let (pixels, pixOverflow) = w64.multipliedReportingOverflow(by: h64)
        if pixOverflow || pixels > maxPixels {
            return "image decoded working memory (\(w)x\(h)) exceeds the 300 MiB safety limit"
        }
        let (bytesPerPixel, bppOverflow) = bytesPerSample.multipliedReportingOverflow(by: 4)
        let (decodedBytes, decOverflow) = pixels.multipliedReportingOverflow(by: bytesPerPixel)
        let (basePeak, basePeakOverflow) = decodedBytes.addingReportingOverflow(encoded64)
        if bppOverflow || decOverflow || basePeakOverflow || decodedBytes > maxAllocBytes || basePeak > maxAllocBytes {
            return "image decoded working memory (\(w)x\(h)) exceeds the 300 MiB safety limit"
        }
        var peakBytes = basePeak
        let longEdge = max(w, h)
        if longEdge > maxLongEdge {
            let scale = Double(maxLongEdge) / Double(longEdge)
            let tw = min(maxLongEdge, max(1, Int((Double(w) * scale).rounded())))
            let th = min(maxLongEdge, max(1, Int((Double(h) * scale).rounded())))
            let (srcBuf, srcOverflow) = (w64 * Int64(th)).multipliedReportingOverflow(by: 16)
            let (dstBuf, dstOverflow) = (Int64(tw) * Int64(th)).multipliedReportingOverflow(by: 4)
            let (resizeBuf, resizeOverflow) = srcBuf.addingReportingOverflow(dstBuf)
            let (totalPeak, totalOverflow) = basePeak.addingReportingOverflow(resizeBuf)
            if srcOverflow || dstOverflow || resizeOverflow || totalOverflow {
                return "image decoded working memory (\(w)x\(h)) exceeds the 300 MiB safety limit"
            }
            peakBytes = totalPeak
        }
        if peakBytes > maxAllocBytes {
            return "image decoded working memory (\(w)x\(h)) exceeds the 300 MiB safety limit"
        }
        return nil
    }

    /// Best-effort filename from `public.url-name` or a non-file URL carried alongside dragged image data.
    package static func suggestedImageName(from pasteboard: NSPasteboard) -> String {
        if let rawName = pasteboard.string(forType: urlNameType) {
            let cleaned = sanitizeName(rawName)
            if !cleaned.isEmpty { return cleaned }
        }
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] {
            for url in urls where !url.isFileURL {
                let candidate = sanitizeName(url.lastPathComponent)
                if !candidate.isEmpty { return candidate }
            }
        }
        return ""
    }

    private static func sanitizeName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "/" else { return "" }
        let last = (trimmed as NSString).lastPathComponent
        let clean = last.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean != "/", clean != "." else { return "" }
        return clean
    }
}

/// The files a drag carries: URLs, or promises to be received after release.
private struct DraggedFiles {
    let urls: [URL]
    let promises: [NSFilePromiseReceiver]

    /// Each file as the preview judges it, from its name or its promised type.
    var candidates: [DroppedFileCandidate] {
        if !urls.isEmpty { return urls.map(DroppedFileCandidate.init(url:)) }
        return promises.flatMap { receiver in
            let types = receiver.fileTypes.isEmpty ? [""] : receiver.fileTypes
            return types.map { DroppedFileCandidate(name: nil, kind: Self.candidateKind($0)) }
        }
    }

    private static func candidateKind(_ identifier: String) -> DroppedFileCandidate.Kind {
        guard let type = UTType(identifier) else { return .unsupported }
        if [UTType.png, .jpeg, .gif, .webP].contains(where: { type.conforms(to: $0) }) {
            return .image
        }
        // Check unsupported image UTTypes (especially SVG, which conforms to XML) before text types.
        if type.conforms(to: .svg) || type.conforms(to: .bmp) || type.conforms(to: .heic)
            || type.conforms(to: .heif) || type.conforms(to: .tiff) || type.conforms(to: .ico)
            || identifier.lowercased().contains("avif") {
            return .unsupported
        }
        if [UTType.utf8PlainText, .plainText, .sourceCode, .json, .xml].contains(where: { type.conforms(to: $0) }) {
            return .text
        }
        return .unsupported
    }
}

/// A composer capsule as VoiceOver sees it: an image marker is a button with Open and Remove actions; a collapsed paste is read as its spoken label without image actions.
package final class EditorInlineObjectAccessibilityElement: NSAccessibilityElement {
    package let kind: GUIInlineObject.Kind
    private let perform: @MainActor @Sendable (InlineObjectIntent) -> Void

    @MainActor
    package init(objectID: UInt32, kind: GUIInlineObject.Kind, perform: @escaping @MainActor @Sendable (InlineObjectIntent) -> Void) {
        self.kind = kind
        self.perform = perform
        super.init()
        setAccessibilityIdentifier("minga.inline-object.\(objectID)")
        switch kind {
        case .image:
            setAccessibilityRole(.button)
            setAccessibilityEnabled(true)
            let perform = perform
            setAccessibilityCustomActions([
                NSAccessibilityCustomAction(name: "Open") {
                    Task { @MainActor in perform(.open) }
                    return true
                },
                NSAccessibilityCustomAction(name: "Remove") {
                    Task { @MainActor in perform(.remove) }
                    return true
                },
            ])
        case .paste:
            setAccessibilityRole(.staticText)
            setAccessibilityEnabled(true)
        case .file:
            setAccessibilityRole(.button)
            setAccessibilityEnabled(true)
            let perform = perform
            setAccessibilityCustomActions([
                NSAccessibilityCustomAction(name: "Remove") {
                    Task { @MainActor in perform(.remove) }
                    return true
                },
            ])
        }
    }

    @MainActor
    func update(label: String, frame: CGRect, parent: Any) {
        setAccessibilityParent(parent)
        setAccessibilityLabel(label)
        setAccessibilityFrame(frame)
    }

    /// Pressing an image button opens the image, as a click on the capsule does.
    package override func accessibilityPerformPress() -> Bool {
        guard kind == .image else { return false }
        let perform = perform
        Task { @MainActor in perform(.open) }
        return true
    }
}
