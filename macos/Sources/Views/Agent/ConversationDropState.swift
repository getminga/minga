/// Frontend-local drag feedback for the agent conversation (#5297).
///
/// While files are dragged over the conversation, the editor view, which is the window's one drag destination, publishes a preview here and `ConversationDropOverlay` draws it: the outline around the conversation, the caption at the composer's top edge and the caret where the files will land. It is a preview from the last committed frame, so it needs no round trip; the BEAM decides what the drop means after release. The file types are judged from the names only, never by reading the files.

import CoreGraphics
import Foundation
import Observation

/// One dragged file as the drag offers it: its name, when the drag names it yet, and whether its type is one the composer attaches.
nonisolated public struct DroppedFileCandidate: Equatable, Sendable {
    public let name: String?
    public let isImage: Bool

    public init(name: String?, isImage: Bool) {
        self.name = name
        self.isImage = isImage
    }

    /// The image extensions the composer attaches; the BEAM checks the files themselves after release.
    public static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp"]

    /// A file judged by its name's extension, case-insensitively.
    public init(url: URL) {
        self.init(name: url.lastPathComponent, isImage: Self.imageExtensions.contains(url.pathExtension.lowercased()))
    }
}

/// What releasing the dragged files over the conversation will do, and the caption that says so.
nonisolated public struct ConversationDropPreview: Equatable, Sendable {
    public enum Verdict: Equatable, Sendable {
        /// Every file attaches.
        case attach
        /// Some files attach and the rest are skipped.
        case mixed
        /// Nothing attaches; releasing does nothing.
        case refused
    }

    public let verdict: Verdict
    /// The caption's main text, such as "Drop to attach 2 images".
    public let caption: String
    /// The caption's dimmed reason, such as "· skip 1", or empty.
    public let reason: String
    /// Where the files will land, in the conversation's own points: a 2 pt bar a row tall. Nil when the composer is not on screen.
    public let caret: CGRect?

    public init(verdict: Verdict, caption: String, reason: String, caret: CGRect?) {
        self.verdict = verdict
        self.caption = caption
        self.reason = reason
        self.caret = caret
    }

    /// The preview for `files`, with the caret where they will land.
    public init(files: [DroppedFileCandidate], caret: CGRect?) {
        let images = files.filter(\.isImage)
        let skipped = files.count - images.count
        if images.isEmpty {
            let subject = files.count == 1 ? files[0].name ?? "this file" : "\(files.count) files"
            self.init(verdict: .refused, caption: "Can't attach \(subject)", reason: "· PNG, JPEG, GIF or WebP only", caret: nil)
        } else if skipped > 0 {
            self.init(verdict: .mixed, caption: "Attach \(images.count)", reason: "· skip \(skipped)", caret: caret)
        } else if images.count == 1 {
            self.init(verdict: .attach, caption: "Drop to attach \(images[0].name ?? "1 image")", reason: "", caret: caret)
        } else {
            self.init(verdict: .attach, caption: "Drop to attach \(images.count) images", reason: "", caret: caret)
        }
    }

    public var attachesAnything: Bool { verdict != .refused }
}

/// The conversation's drag feedback. The editor view is its one writer; `ConversationDropOverlay` reads it.
@Observable
public final class ConversationDropState {
    /// The drag over the conversation now, or nil when there is none.
    public private(set) var preview: ConversationDropPreview?
    /// Counts refusals the BEAM reported after a release that looked acceptable; each change flashes the outline once.
    public private(set) var refusalFlashes = 0
    /// Where a capsule being dragged within the composer would land, in the conversation's own points, or nil.
    public private(set) var moveCaret: CGRect?

    public init() {}

    /// Shows or updates the drag over the conversation.
    public func show(_ preview: ConversationDropPreview) {
        guard preview != self.preview else { return }
        self.preview = preview
    }

    /// The drag left the conversation, ended or was released.
    public func clear() {
        guard preview != nil else { return }
        preview = nil
    }

    /// Shows, moves or hides the caret for a capsule being dragged within the composer.
    public func showMoveCaret(_ caret: CGRect?) {
        guard caret != moveCaret else { return }
        moveCaret = caret
    }

    /// Flashes the outline once in the error colour: the BEAM refused a drop the preview had accepted.
    public func flashRefusal() {
        refusalFlashes &+= 1
    }
}
