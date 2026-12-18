import Foundation

// Decoded resident updates: what `gui_window_rows_delta` (0xA1/0xA2) and `gui_resident_semantics` (0xA3) carry, as Swift reads them. The shared Rust core applies them to the window it holds.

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

public struct GUIResidentRowSplice: Sendable, Equatable {
    public let start: UInt32
    public let deleteCount: UInt32
    public let insertCount: UInt32

    public init(start: UInt32, deleteCount: UInt32, insertCount: UInt32) {
        self.start = start
        self.deleteCount = deleteCount
        self.insertCount = insertCount
    }
}

public struct GUIResidentGuideRun: Sendable, Equatable {
    public let start: UInt32
    public let end: UInt32
    public let level: UInt16

    public init(start: UInt32, end: UInt32, level: UInt16) {
        self.start = start
        self.end = end
        self.level = level
    }
}

public struct GUIResidentGuideReplacement: Sendable, Equatable {
    public let start: UInt32
    public let end: UInt32
    public let runs: [GUIResidentGuideRun]

    public init(start: UInt32, end: UInt32, runs: [GUIResidentGuideRun]) {
        self.start = start
        self.end = end
        self.runs = runs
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

public struct GUIResidentDiagnosticReplacement: Sendable, Equatable {
    public let start: UInt32
    public let end: UInt32
    public let diagnostics: [GUIResidentDiagnostic]

    public init(start: UInt32, end: UInt32, diagnostics: [GUIResidentDiagnostic]) {
        self.start = start
        self.end = end
        self.diagnostics = diagnostics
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

public struct GUIResidentAnnotationReplacement: Sendable, Equatable {
    public let start: UInt32
    public let end: UInt32
    public let annotations: [GUIResidentAnnotation]

    public init(start: UInt32, end: UInt32, annotations: [GUIResidentAnnotation]) {
        self.start = start
        self.end = end
        self.annotations = annotations
    }
}

public enum GUIResidentAnnotationUpdate: Sendable, Equatable {
    case retain
    case replace([GUIResidentAnnotation])
    case replaceRanges([GUIResidentAnnotationReplacement])
}

public enum GUIResidentDiagnosticUpdate: Sendable, Equatable {
    case retain
    case replace([GUIResidentDiagnostic])
    case replaceRanges([GUIResidentDiagnosticReplacement])
}

public struct GUIResidentSemanticsHeader: Sendable, Equatable {
    public let version: UInt8
    public let mode: UInt8
    public let windowId: UInt16
    public let contentEpoch: UInt32
    public let baseRevision: UInt32
    public let revision: UInt32
    public let targetRowRevision: UInt32
    public let rowCount: UInt32
    public let firstRowId: UInt64
    public let lastRowId: UInt64

    public init(
        version: UInt8, mode: UInt8, windowId: UInt16, contentEpoch: UInt32, baseRevision: UInt32, revision: UInt32,
        targetRowRevision: UInt32, rowCount: UInt32, firstRowId: UInt64, lastRowId: UInt64
    ) {
        self.version = version
        self.mode = mode
        self.windowId = windowId
        self.contentEpoch = contentEpoch
        self.baseRevision = baseRevision
        self.revision = revision
        self.targetRowRevision = targetRowRevision
        self.rowCount = rowCount
        self.firstRowId = firstRowId
        self.lastRowId = lastRowId
    }
}

public struct GUIResidentGuideUpdate: Sendable, Equatable {
    public let tabWidth: UInt8
    public let activeGuideCol: UInt16
    public let guideCols: [UInt16]
    public let rowSplices: [GUIResidentRowSplice]
    public let replacements: [GUIResidentGuideReplacement]

    public init(
        tabWidth: UInt8, activeGuideCol: UInt16, guideCols: [UInt16], rowSplices: [GUIResidentRowSplice],
        replacements: [GUIResidentGuideReplacement]
    ) {
        self.tabWidth = tabWidth
        self.activeGuideCol = activeGuideCol
        self.guideCols = guideCols
        self.rowSplices = rowSplices
        self.replacements = replacements
    }
}

public struct GUIResidentSemanticsUpdate: Sendable, Equatable {
    public let header: GUIResidentSemanticsHeader
    public let cursor: GUIResidentCursor
    public let cursorline: GUIResidentCursorline?
    public let selection: GUIResidentSelection?
    public let guides: GUIResidentGuideUpdate
    public let diagnostics: GUIResidentDiagnosticUpdate
    public let annotations: GUIResidentAnnotationUpdate

    public var version: UInt8 { header.version }
    public var mode: UInt8 { header.mode }
    public var windowId: UInt16 { header.windowId }
    public var contentEpoch: UInt32 { header.contentEpoch }
    public var baseRevision: UInt32 { header.baseRevision }
    public var revision: UInt32 { header.revision }
    public var targetRowRevision: UInt32 { header.targetRowRevision }
    public var rowCount: UInt32 { header.rowCount }
    public var firstRowId: UInt64 { header.firstRowId }
    public var lastRowId: UInt64 { header.lastRowId }
    public var tabWidth: UInt8 { guides.tabWidth }
    public var activeGuideCol: UInt16 { guides.activeGuideCol }
    public var guideCols: [UInt16] { guides.guideCols }
    public var rowSplices: [GUIResidentRowSplice] { guides.rowSplices }
    public var guideReplacements: [GUIResidentGuideReplacement] { guides.replacements }

    public init(
        header: GUIResidentSemanticsHeader, cursor: GUIResidentCursor, cursorline: GUIResidentCursorline?,
        selection: GUIResidentSelection?, guides: GUIResidentGuideUpdate, diagnostics: GUIResidentDiagnosticUpdate,
        annotations: GUIResidentAnnotationUpdate
    ) {
        self.header = header
        self.cursor = cursor
        self.cursorline = cursorline
        self.selection = selection
        self.guides = guides
        self.diagnostics = diagnostics
        self.annotations = annotations
    }

    public init(
        version: UInt8, mode: UInt8, windowId: UInt16, contentEpoch: UInt32, baseRevision: UInt32, revision: UInt32,
        targetRowRevision: UInt32, rowCount: UInt32, firstRowId: UInt64, lastRowId: UInt64, cursor: GUIResidentCursor,
        cursorline: GUIResidentCursorline?, selection: GUIResidentSelection?, tabWidth: UInt8, activeGuideCol: UInt16,
        guideCols: [UInt16], rowSplices: [GUIResidentRowSplice], guideReplacements: [GUIResidentGuideReplacement],
        diagnostics: GUIResidentDiagnosticUpdate, annotations: GUIResidentAnnotationUpdate
    ) {
        self.init(
            header: GUIResidentSemanticsHeader(
                version: version, mode: mode, windowId: windowId, contentEpoch: contentEpoch,
                baseRevision: baseRevision, revision: revision, targetRowRevision: targetRowRevision,
                rowCount: rowCount, firstRowId: firstRowId, lastRowId: lastRowId),
            cursor: cursor,
            cursorline: cursorline,
            selection: selection,
            guides: GUIResidentGuideUpdate(
                tabWidth: tabWidth, activeGuideCol: activeGuideCol, guideCols: guideCols, rowSplices: rowSplices,
                replacements: guideReplacements),
            diagnostics: diagnostics,
            annotations: annotations
        )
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

