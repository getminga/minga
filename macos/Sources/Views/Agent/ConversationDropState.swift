/// Frontend-local drag feedback for the agent conversation (#5297).
///
/// While files are dragged over the conversation, the editor view, which is the window's one drag destination, publishes a preview here and `ConversationDropOverlay` draws it: the outline around the conversation, the caption at the composer's top edge and the caret where the files will land. It is a preview from the last committed frame, so it needs no round trip; the BEAM decides what the drop means after release. The file types are judged from the names only, never by reading the files.

import CoreGraphics
import Foundation
import Observation

/// One dragged file as the drag offers it: its name, when the drag names it yet, and what kind of attachment candidate it is.
nonisolated public struct DroppedFileCandidate: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case image
        case text
        case unsupported
    }

    public let name: String?
    public let kind: Kind

    public var isImage: Bool { kind == .image }
    public var isText: Bool { kind == .text }
    public var isSupported: Bool { kind != .unsupported }

    public init(name: String?, kind: Kind) {
        self.name = name
        self.kind = kind
    }

    public init(name: String?, isImage: Bool) {
        self.init(name: name, kind: isImage ? .image : .unsupported)
    }

    /// The image extensions the composer attaches; the BEAM checks the files themselves after release.
    public static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp"]

    /// Image extensions Minga recognizes but refuses rather than treating as text (matches `MingaAgent.ImageInput`).
    public static let unsupportedImageExtensions: Set<String> = [
        "bmp", "heic", "heif", "svg", "tif", "tiff", "avif", "ico"
    ]

    /// Known non-text binary extensions refused in drag previews; the BEAM still validates bytes on release.
    public static let binaryExtensions: Set<String> = [
        "bin", "pdf", "zip", "tar", "gz", "tgz", "xz", "bz2", "7z", "rar",
        "dmg", "pkg", "iso", "exe", "dll", "so", "dylib", "o", "a", "wasm",
        "mp3", "mp4", "m4a", "mov", "avi", "mkv", "wav", "flac", "ogg",
        "woff", "woff2", "ttf", "otf", "eot",
        "db", "sqlite", "sqlite3", "class", "pyc", "beam", "jar", "war",
        "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key"
    ]

    /// A file judged by its name's extension, case-insensitively.
    public init(url: URL) {
        let ext = url.pathExtension.lowercased()
        let kind: Kind
        if Self.imageExtensions.contains(ext) {
            kind = .image
        } else if Self.unsupportedImageExtensions.contains(ext) || Self.binaryExtensions.contains(ext) {
            kind = .unsupported
        } else {
            kind = .text
        }
        self.init(name: url.lastPathComponent, kind: kind)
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

    public enum ContentKind: Equatable, Sendable {
        case images
        case text
        case mixed
        case none
    }

    public let verdict: Verdict
    public let contentKind: ContentKind
    /// The caption's main text, such as "Drop to attach 2 images".
    public let caption: String
    /// The caption's dimmed reason, such as "· skip 1", or empty.
    public let reason: String
    /// Where the files will land, in the conversation's own points: a 2 pt bar a row tall. Nil when the composer is not on screen.
    public let caret: CGRect?

    public init(verdict: Verdict, contentKind: ContentKind = .images, caption: String, reason: String, caret: CGRect?) {
        self.verdict = verdict
        self.contentKind = contentKind
        self.caption = caption
        self.reason = reason
        self.caret = caret
    }

    /// The preview for `files`, with the caret where they will land.
    public init(files: [DroppedFileCandidate], caret: CGRect?) {
        let images = files.filter(\.isImage)
        let texts = files.filter(\.isText)
        let supportedCount = images.count + texts.count
        let skipped = files.count - supportedCount

        if supportedCount == 0 {
            let subject = files.count == 1 ? files[0].name ?? "this file" : "\(files.count) files"
            self.init(
                verdict: .refused,
                contentKind: .none,
                caption: "Can't attach \(subject)",
                reason: "· Images or UTF-8 text files only",
                caret: nil
            )
            return
        }

        let contentKind: ContentKind = switch (images.isEmpty, texts.isEmpty) {
        case (false, true): .images
        case (true, false): .text
        default: .mixed
        }

        if skipped > 0 {
            self.init(
                verdict: .mixed,
                contentKind: contentKind,
                caption: "Attach \(supportedCount)",
                reason: "· skip \(skipped)",
                caret: caret
            )
        } else if images.count == 1 && texts.isEmpty {
            self.init(
                verdict: .attach,
                contentKind: .images,
                caption: "Drop to attach \(images[0].name ?? "1 image")",
                reason: "",
                caret: caret
            )
        } else if texts.isEmpty {
            self.init(
                verdict: .attach,
                contentKind: .images,
                caption: "Drop to attach \(images.count) images",
                reason: "",
                caret: caret
            )
        } else if texts.count == 1 && images.isEmpty {
            self.init(
                verdict: .attach,
                contentKind: .text,
                caption: "Drop to attach \(texts[0].name ?? "1 file")",
                reason: "· Text snapshot",
                caret: caret
            )
        } else if images.isEmpty {
            self.init(
                verdict: .attach,
                contentKind: .text,
                caption: "Drop to attach \(texts.count) text snapshots",
                reason: "",
                caret: caret
            )
        } else {
            self.init(
                verdict: .attach,
                contentKind: .mixed,
                caption: "Drop to attach \(supportedCount) files",
                reason: "· \(images.count) image\(images.count == 1 ? "" : "s"), \(texts.count) text snapshot\(texts.count == 1 ? "" : "s")",
                caret: caret
            )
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
