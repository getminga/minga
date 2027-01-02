/// The values the shell acts on when the shared Rust core hands it an effect: a quit response, a file dialog request, a file location action, a drop result and an agent desktop notification. They are presentation values, independent of any decoder.

import Foundation

/// A correlated response from the BEAM-owned native application-quit policy.
public struct ApplicationQuitResponse: Sendable, Equatable {
    public enum Outcome: UInt8, Sendable {
        case needsDecision = 0
        case proceeding = 1
        case cancelled = 2
        case saveFailed = 3
    }

    public let requestID: UInt32
    public let outcome: Outcome
    public let dirtyCount: UInt16
    public let bufferName: String
    public let detail: String

    public init(
        requestID: UInt32,
        outcome: Outcome,
        dirtyCount: UInt16,
        bufferName: String,
        detail: String
    ) {
        self.requestID = requestID
        self.outcome = outcome
        self.dirtyCount = dirtyCount
        self.bufferName = bufferName
        self.detail = detail
    }
}

/// One BEAM-owned request for AppKit's native open, save, or attach-files panel.
public struct NativeFileDialogRequest: Sendable, Equatable {
    public enum Kind: UInt8, Sendable {
        case open = 0
        case saveAs = 1
        case attachFiles = 2
    }

    public let requestID: UInt32
    public let kind: Kind
    public let suggestedPath: String

    public init(requestID: UInt32, kind: Kind, suggestedPath: String) {
        self.requestID = requestID
        self.kind = kind
        self.suggestedPath = suggestedPath
    }
}

/// An out-of-band host action approved by the BEAM after it validates a file offer.
public struct NativeFileLocationAction: Sendable, Equatable {
    public enum Kind: UInt8, Sendable {
        case reveal, openTerminal
    }

    public let kind: Kind
    public let path: String

    public init(kind: Kind, path: String) {
        self.kind = kind
        self.path = path
    }
}

/// The BEAM's answer to one drop_files action (gui_drop_result, 0xB7).
public struct DropResult: Sendable, Equatable {
    public enum Outcome: UInt8, Sendable {
        case attached = 0
        /// Nothing was attached or opened.
        case refused = 1
        case opened = 2
    }

    public let dropID: UInt32
    public let outcome: Outcome
    /// The sentence a screen reader speaks, such as "Attached 2 images" or the refusal notice.
    public let announcement: String

    public init(dropID: UInt32, outcome: Outcome, announcement: String) {
        self.dropID = dropID
        self.outcome = outcome
        self.announcement = announcement
    }
}

/// The BEAM's "a task needs you" alert, or its withdrawal, by the alert's opaque identity.
/// The BEAM decides when to alert: only when a task starts needing you while Minga is in the background.
public enum AgentDesktopNotification: Sendable, Equatable {
    case needsYou(UUID)
    case withdrawn(UUID)
}
