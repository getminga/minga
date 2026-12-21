/// File drops and inline object capsules on the editor view (#5297).
///
/// The editor view is the window's one drag destination: AppKit hands it every file drag over the editor surface, including the parts
/// the SwiftUI conversation covers, because no chrome view above it registers for files. So it decides where a drag is: over the
/// conversation it publishes the outline, caption and caret to `ConversationDropState`; over an ordinary pane it outlines that pane.
/// On release it reports the drop's text position, or the transcript, to the BEAM with `drop_files`, and the BEAM decides what the
/// drop means. The frontend judges file types from their names only and never reads a dropped file.
///
/// The composer's image markers draw as capsules (`CoreTextMetalRenderer.appendInlineObjects`). The pointer acts on them by the
/// capsule the frame on screen drew: hover lightens it and shows ×, a click on × removes the object, a click elsewhere opens it,
/// a right-click opens the act menu and a drag moves it. Each becomes an `inline_object_action`; the BEAM edits the draft.

import AppKit
import MingaProtocol
import MingaUI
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
struct EditorInlineObjectState {
    /// A press on a capsule: released in place it clicks; moved, it drags the object.
    struct Press {
        let object: PresentedEditorGeometry.InlineObject
        let part: PresentedEditorGeometry.InlineObject.Part
        let origin: CGPoint
        var dragging = false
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
    /// Temporary folders holding promised files, deleted once the BEAM answers their drop.
    var promiseFolders: [UInt32: URL] = [:]
    var pendingPromises: [UInt32: PendingPromises] = [:]
    var paneHighlight: CAShapeLayer?
    var accessibilityElements: [UInt32: EditorInlineObjectAccessibilityElement] = [:]
    var accessibilityObjectIDs: [UInt32] = []
}

/// Where a drag over the editor view would land.
enum EditorDropZone: Equatable {
    /// The composer, at the text position under the pointer.
    case composer(EditorTextTarget, caret: CGRect?)
    /// The transcript: the files land at the composer's cursor.
    case transcript(caret: CGRect?)
    /// An ordinary pane, which opens the files. The position is nil where no pane is drawn, such as the project home.
    case pane(EditorTextTarget?, outline: CGRect)

    var onConversation: Bool {
        switch self {
        case .composer, .transcript: true
        case .pane: false
        }
    }
}

extension EditorNSView {
    static let composerWindowID: UInt16 = 65534

    /// File URLs, and the file promises the screenshot thumbnail and other apps offer.
    static var draggedFileTypes: [NSPasteboard.PasteboardType] {
        [.fileURL] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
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
        let files = Self.draggedFiles(sender.draggingPasteboard)
        let zone = dropZone(at: convert(sender.draggingLocation, from: nil))
        endDragFeedback()
        guard let files, let zone else { return false }

        if zone.onConversation {
            let candidates = files.candidates
            // Nothing in it attaches, so releasing does nothing (the preview said why).
            guard ConversationDropPreview(files: candidates, caret: nil).attachesAnything else { return false }
            let target: DropFilesTarget = if case .composer(let position, _) = zone { .text(position) } else { .agentTranscript }
            // Focus and the composer's mode stay as they are: the BEAM attaches without moving either.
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
    }

    private func updateDrag(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let files = Self.draggedFiles(sender.draggingPasteboard),
              let zone = dropZone(at: convert(sender.draggingLocation, from: nil)) else {
            endDragFeedback()
            return []
        }
        return showDragFeedback(files.candidates, zone: zone)
    }

    private func showDragFeedback(_ candidates: [DroppedFileCandidate], zone: EditorDropZone) -> NSDragOperation {
        let dropState = dispatcher.guiState.conversationDropState
        switch zone {
        case .composer(_, let caret), .transcript(let caret):
            hidePaneHighlight()
            let preview = ConversationDropPreview(files: candidates, caret: caret.flatMap(conversationLocal))
            dropState.show(preview)
            return preview.attachesAnything ? .copy : []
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

    /// The dragged files: URLs when the drag has them, else the promises it offers. Nil when it carries no files.
    private static func draggedFiles(_ pasteboard: NSPasteboard) -> DraggedFiles? {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !urls.isEmpty { return DraggedFiles(urls: urls, promises: []) }
        let promises = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver] ?? []
        return promises.isEmpty ? nil : DraggedFiles(urls: [], promises: promises)
    }

    /// Where a drop at `point` lands, judged from the frame on screen.
    func dropZone(at point: CGPoint) -> EditorDropZone? {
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
    private func sendDrop(_ files: DraggedFiles, target: DropFilesTarget, acceptable: Bool) {
        inlineObjectState.nextDropID &+= 1
        if inlineObjectState.nextDropID == 0 { inlineObjectState.nextDropID = 1 }
        let dropID = inlineObjectState.nextDropID
        guard !files.promises.isEmpty else {
            if acceptable { inlineObjectState.acceptableDrops.insert(dropID) }
            encoder.send(.dropFiles(dropID: dropID, target: target, paths: files.urls.map(\.path)))
            return
        }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("minga-drops", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            promisedFilesMissing()
            return
        }
        let expected = files.promises.reduce(0) { $0 + max($1.fileTypes.count, 1) }
        inlineObjectState.pendingPromises[dropID] = EditorInlineObjectState.PendingPromises(
            target: target, folder: folder, remaining: expected, paths: [], acceptable: acceptable)
        for receiver in files.promises {
            receiver.receivePromisedFiles(atDestination: folder, options: [:], operationQueue: Self.promiseQueue) { url, error in
                let path = error == nil ? url.path : nil
                Task { @MainActor [weak self] in self?.promisedFileArrived(dropID: dropID, path: path) }
            }
        }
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
            try? FileManager.default.removeItem(at: pending.folder)
            promisedFilesMissing()
            return
        }
        inlineObjectState.promiseFolders[dropID] = pending.folder
        if pending.acceptable { inlineObjectState.acceptableDrops.insert(dropID) }
        encoder.send(.dropFiles(dropID: dropID, target: pending.target, paths: pending.paths))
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

    /// The BEAM answered a drop: VoiceOver speaks the result, and a refusal the preview did not foresee flashes the outline once.
    package func dropDidFinish(_ result: DropResult) {
        let acceptable = inlineObjectState.acceptableDrops.remove(result.dropID) != nil
        if acceptable, result.outcome == .refused {
            dispatcher.guiState.conversationDropState.flashRefusal()
        }
        // A promised file the BEAM opened in an editor pane is that buffer's file now, so its folder stays.
        if let folder = inlineObjectState.promiseFolders.removeValue(forKey: result.dropID), result.outcome != .opened {
            try? FileManager.default.removeItem(at: folder)
        }
        guard !result.announcement.isEmpty else { return }
        announce(result.announcement)
    }

    // MARK: Pointer on a capsule

    /// The capsule and part under `point` in the frame on screen, or nil.
    func inlineObjectHover(at point: CGPoint) -> InlineObjectHover? {
        guard let object = dispatcher.visibleEditorPresentation?.geometry?.inlineObjectHit(at: point) else { return nil }
        return InlineObjectHover(windowID: object.windowID, objectID: object.objectID, onRemove: object.part(at: point) == .remove)
    }

    /// Hover is local presentation: it lightens the capsule, turns its icon into × and shows the pointing hand.
    func setInlineObjectHover(_ hover: InlineObjectHover?) {
        guard hover != inlineObjectState.hover else { return }
        inlineObjectState.hover = hover
        if (hover != nil) != inlineObjectState.handCursorPushed {
            inlineObjectState.handCursorPushed = hover != nil
            if hover != nil { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
        invalidateLocalPresentation()
    }

    /// A left press on a capsule, without Shift (Shift extends a selection through it as text). Returns whether it took the press.
    func beginInlineObjectPress(_ event: NSEvent) -> Bool {
        guard !event.modifierFlags.contains(.shift) else { return false }
        let point = convert(event.locationInWindow, from: nil)
        guard let object = dispatcher.visibleEditorPresentation?.geometry?.inlineObjectHit(at: point),
              let part = object.part(at: point) else { return false }
        inlineObjectState.press = EditorInlineObjectState.Press(object: object, part: part, origin: point)
        return true
    }

    /// Moves a capsule press; past a few points it becomes a drag that shows where the object would land. Returns whether it took the event.
    func continueInlineObjectPress(_ event: NSEvent) -> Bool {
        guard var press = inlineObjectState.press else { return false }
        let point = convert(event.locationInWindow, from: nil)
        if !press.dragging, hypot(point.x - press.origin.x, point.y - press.origin.y) >= Spacing.xs {
            press.dragging = true
        }
        inlineObjectState.press = press
        guard press.dragging else { return true }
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
        if press.dragging {
            let point = convert(event.locationInWindow, from: nil)
            // Released outside the composer, the move is cancelled.
            if let landing = composerLanding(at: point) {
                encoder.send(.inlineObjectAction(objectID: objectID, intent: .move(landing)))
            }
        } else {
            encoder.send(.inlineObjectAction(objectID: objectID, intent: press.part == .remove ? .remove : .open))
        }
        return true
    }

    /// A right-click on a capsule opens its act menu. Returns whether there was a capsule.
    func inlineObjectSecondaryPress(at point: CGPoint) -> Bool {
        guard let object = dispatcher.visibleEditorPresentation?.geometry?.inlineObjectHit(at: point) else { return false }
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
        let ids = geometry.inlineObjects.map(\.objectID)
        if ids != inlineObjectState.accessibilityObjectIDs {
            inlineObjectState.accessibilityObjectIDs = ids
            NSAccessibility.post(element: self, notification: .layoutChanged)
        }
    }

    /// Ends every drop, hover and press tied to the replaced connection.
    func resetInlineObjectInteraction() {
        setInlineObjectHover(nil)
        inlineObjectState.press = nil
        inlineObjectState.acceptableDrops.removeAll()
        inlineObjectState.pendingPromises.removeAll()
        endDragFeedback()
        dispatcher.guiState.conversationDropState.showMoveCaret(nil)
    }

    // MARK: Accessibility

    /// One accessibility button per capsule the composer pane shows, anchored to its frame, with Open and Remove actions.
    func inlineObjectAccessibilityElements(windowID: UInt16, parent: NSAccessibilityElement) -> [NSAccessibilityElement] {
        let objects = dispatcher.visibleEditorPresentation?.geometry?.inlineObjects.filter { $0.windowID == windowID } ?? []
        var cache = inlineObjectState.accessibilityElements
        let elements = objects.map { object -> NSAccessibilityElement in
            let element = cache[object.objectID] ?? EditorInlineObjectAccessibilityElement(objectID: object.objectID) { [weak self] intent in
                self?.encoder.send(.inlineObjectAction(objectID: object.objectID, intent: intent))
            }
            cache[object.objectID] = element
            element.update(label: object.accessibilityLabel.isEmpty ? object.label : object.accessibilityLabel,
                           frame: accessibilityScreenRect(for: object.rect), parent: parent)
            return element
        }
        let live = Set(objects.map(\.objectID))
        inlineObjectState.accessibilityElements = cache.filter { live.contains($0.key) }
        return elements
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
            return types.map { DroppedFileCandidate(name: nil, isImage: Self.isImageType($0)) }
        }
    }

    private static func isImageType(_ identifier: String) -> Bool {
        guard let type = UTType(identifier) else { return false }
        return [UTType.png, .jpeg, .gif, .webP].contains { type.conforms(to: $0) }
    }
}

/// A composer capsule as VoiceOver sees it: a button read as the BEAM's spoken label, with Open and Remove actions.
final class EditorInlineObjectAccessibilityElement: NSAccessibilityElement {
    private let perform: @MainActor @Sendable (InlineObjectIntent) -> Void

    @MainActor
    init(objectID: UInt32, perform: @escaping @MainActor @Sendable (InlineObjectIntent) -> Void) {
        self.perform = perform
        super.init()
        setAccessibilityRole(.button)
        setAccessibilityIdentifier("minga.inline-object.\(objectID)")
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
    }

    @MainActor
    func update(label: String, frame: CGRect, parent: Any) {
        setAccessibilityParent(parent)
        setAccessibilityLabel(label)
        setAccessibilityFrame(frame)
    }

    /// Pressing the button opens the image, as a click on the capsule does.
    package override func accessibilityPerformPress() -> Bool {
        let perform = perform
        Task { @MainActor in perform(.open) }
        return true
    }
}
