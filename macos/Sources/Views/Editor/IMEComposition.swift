/// Pure IME composition state tracker.
///
/// Extracted from EditorNSView so the composition logic is unit-testable
/// without AppKit dependencies. Follows the ScrollAccumulator pattern.

import Foundation

/// Tracks the state of an active IME composition (marked text).
package struct IMEComposition: Equatable {
    /// Native destinations not already handled by an exact composer or menu route.
    package enum CommitOwner {
        case document(windowID: UInt16?, presentationID: UInt64?)
        case other
        case unknown
    }

    package enum CommitDisposition: Equatable {
        case keys
        case ordered
        case document(windowID: UInt16, presentationID: UInt64)
        case discard
    }

    package init() {}

    /// Multi-scalar document callbacks describe a complete string. Marked
    /// compositions additionally require authority from the original source.
    package static func commitDisposition(_ text: String, wasComposing: Bool, owner: CommitOwner) -> CommitDisposition {
        switch owner {
        case .document(let windowID, let presentationID) where wasComposing:
            guard let windowID, windowID != 0, let presentationID, presentationID != 0 else { return .discard }
            return .document(windowID: windowID, presentationID: presentationID)
        case .unknown where wasComposing:
            return .discard
        case .document, .unknown:
            return text.unicodeScalars.dropFirst().first != nil ? .ordered : .keys
        case .other:
            return .keys
        }
    }

    /// The current composition text, or nil if no composition is active.
    package private(set) var markedText: String?

    /// Selection range within the marked text.
    package private(set) var selectedRange: NSRange = NSRange(location: NSNotFound, length: 0)

    /// Range in the "document" being replaced by this composition.
    package private(set) var replacementRange: NSRange = NSRange(location: NSNotFound, length: 0)

    /// Whether a composition is currently active.
    package var hasMarkedText: Bool { markedText != nil }

    /// The range of the marked text. Returns (NSNotFound, 0) when no composition.
    package var markedRange: NSRange {
        guard let text = markedText else {
            return NSRange(location: NSNotFound, length: 0)
        }
        return NSRange(location: 0, length: (text as NSString).length)
    }

    /// Update the composition with new marked text.
    ///
    /// Called by NSTextInputClient.setMarkedText. If text is empty,
    /// treats it as clearing the composition (some IMEs do this when
    /// the user deletes back through their composition).
    package mutating func setMarked(text: String, selectedRange: NSRange, replacementRange: NSRange) {
        if text.isEmpty {
            clear()
            return
        }
        self.markedText = text
        self.selectedRange = selectedRange
        self.replacementRange = replacementRange
    }

    /// Clear the composition and return the text for commit.
    ///
    /// Returns the marked text if a composition was active, nil otherwise.
    /// After calling, hasMarkedText will be false.
    package mutating func unmark() -> String? {
        let text = markedText
        clear()
        return text
    }

    /// Reset all state.
    package mutating func clear() {
        markedText = nil
        selectedRange = NSRange(location: NSNotFound, length: 0)
        replacementRange = NSRange(location: NSNotFound, length: 0)
    }
}
