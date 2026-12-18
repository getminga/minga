import Foundation

// The resident semantic layers the renderer reads from a committed resident window: its cursor, cursorline, selection, diagnostics and annotations, and how the store's rows address the document.

public struct GUIResidentCursor: Sendable, Equatable {
    public let eligible: Bool
    public let row: UInt32
    public let col: UInt16

    public init(eligible: Bool, row: UInt32, col: UInt16) {
        self.eligible = eligible
        self.row = row
        self.col = col
    }
}

public struct GUIResidentCursorline: Sendable, Equatable {
    public let row: UInt32
    public let bg: UInt32

    public init(row: UInt32, bg: UInt32) {
        self.row = row
        self.bg = bg
    }
}

public struct GUIResidentSelection: Sendable, Equatable {
    public let type: GUISelectionType
    public let startRow: UInt32
    public let startCol: UInt16
    public let endRow: UInt32
    public let endCol: UInt16

    public init(type: GUISelectionType, startRow: UInt32, startCol: UInt16, endRow: UInt32, endCol: UInt16) {
        self.type = type
        self.startRow = startRow
        self.startCol = startCol
        self.endRow = endRow
        self.endCol = endCol
    }
}

public struct GUIResidentDiagnostic: Sendable, Equatable {
    public let startRow: UInt32
    public let startCol: UInt16
    public let endRow: UInt32
    public let endCol: UInt16
    public let severity: GUIDiagnosticSeverity

    public init(startRow: UInt32, startCol: UInt16, endRow: UInt32, endCol: UInt16, severity: GUIDiagnosticSeverity) {
        self.startRow = startRow
        self.startCol = startCol
        self.endRow = endRow
        self.endCol = endCol
        self.severity = severity
    }
}

public struct GUIResidentAnnotation: Sendable, Equatable {
    public let row: UInt32
    public let kind: GUILineAnnotationKind
    public let fg: UInt32
    public let bg: UInt32
    public let text: String

    public init(row: UInt32, kind: GUILineAnnotationKind, fg: UInt32, bg: UInt32, text: String) {
        self.row = row
        self.kind = kind
        self.fg = fg
        self.bg = bg
        self.text = text
    }
}

/// Interpretation of `bufLine` metadata stored with resident rows.
public enum ResidentRowStoreMode: Sendable, Equatable {
    /// Rows retain their explicit BEAM-provided buffer-line ordering.
    case windowed
    /// The store is the complete unwrapped document. A row's current line comes from the source-line counts before it.
    case resident
    /// The complete document in a wrapped presentation. Lines resolve by the same counts as `.resident`.
    case residentWrapped

    /// Whether row and semantic deltas address the complete document by visual rank.
    public var isResident: Bool { self != .windowed }
}
