import Foundation

// The values the renderer draws an editor pane from: rows and their spans, the overlays over them, the pane's geometry and scroll presentation, and the facts its header and gutter show. `CommittedWindow` fills them from the window the shared Rust core committed; nothing in the app decodes them from the wire.

/// Maps the BEAM's display-column coordinates to grapheme and UTF-16 boundaries.
///
/// The map follows `Minga.Core.Unicode.grapheme_width/1`. It keeps AppKit text
/// ranges coherent without treating display columns as string offsets.
public struct GUIDisplayColumnMap: Sendable {
    private struct Entry: Sendable {
        let displayRange: Range<Int>
        let utf16Range: Range<Int>
    }

    private let entries: [Entry]
    public let displayWidth: Int
    public let utf16Length: Int
    /// UTF-16 units inspected while constructing this bounded map.
    public let utf16UnitsVisited: Int

    public init(_ text: String, limitedTo requestedDisplayRange: Range<Int>? = nil) {
        var entries: [Entry] = []
        if let requestedDisplayRange {
            entries.reserveCapacity(max(requestedDisplayRange.count, 0))
        }
        var displayColumn = 0
        var utf16Offset = 0
        for character in text {
            let width = Self.width(of: character)
            if let requestedDisplayRange,
               displayColumn > requestedDisplayRange.upperBound
                || (displayColumn == requestedDisplayRange.upperBound && width > 0) { break }
            let utf16Count = String(character).utf16.count
            let nextDisplayColumn = displayColumn + width
            let intersectsRequestedRange = requestedDisplayRange.map {
                if width == 0 {
                    return displayColumn >= $0.lowerBound && displayColumn <= $0.upperBound
                }
                return nextDisplayColumn > $0.lowerBound && displayColumn < $0.upperBound
            } ?? true
            if intersectsRequestedRange {
                entries.append(Entry(
                    displayRange: displayColumn..<nextDisplayColumn,
                    utf16Range: utf16Offset..<(utf16Offset + utf16Count)
                ))
            }
            displayColumn = nextDisplayColumn
            utf16Offset += utf16Count
        }
        self.entries = entries
        displayWidth = displayColumn
        utf16Length = utf16Offset
        utf16UnitsVisited = utf16Offset
    }

    /// Returns the UTF-16 range occupied by graphemes that intersect the display-column range.
    public func utf16Range(intersecting displayRange: Range<Int>) -> Range<Int>? {
        guard !displayRange.isEmpty else {
            let offset = utf16Offset(at: displayRange.lowerBound)
            return offset..<offset
        }
        let matches = entries.filter { entry in
            if entry.displayRange.isEmpty {
                return entry.displayRange.lowerBound >= displayRange.lowerBound
                    && entry.displayRange.lowerBound <= displayRange.upperBound
            }
            return entry.displayRange.overlaps(displayRange)
        }
        guard let first = matches.first, let last = matches.last else { return nil }
        return first.utf16Range.lowerBound..<last.utf16Range.upperBound
    }

    /// Returns a clamped UTF-16 insertion offset for one display-column boundary.
    public func utf16Offset(at displayColumn: Int) -> Int {
        let column = min(max(displayColumn, 0), displayWidth)
        if column == displayWidth { return utf16Length }
        guard let entry = entries.first(where: { $0.displayRange.contains(column) || $0.displayRange.lowerBound >= column }) else {
            return utf16Length
        }
        return entry.utf16Range.lowerBound
    }

    /// Returns the display-column boundary at or before one UTF-16 offset.
    public func displayColumn(atUTF16Offset utf16Offset: Int) -> Int {
        let offset = min(max(utf16Offset, 0), utf16Length)
        if offset == utf16Length { return displayWidth }
        guard let entry = entries.first(where: { $0.utf16Range.contains(offset) || $0.utf16Range.lowerBound >= offset }) else {
            return displayWidth
        }
        return entry.displayRange.lowerBound
    }

    /// Width of one grapheme in the BEAM's display columns, without building a map.
    public static func width(of character: Character) -> Int {
        guard let scalar = character.unicodeScalars.first else { return 0 }
        let value = scalar.value
        if value <= 0x001F || value == 0x007F || (value >= 0x0300 && value <= 0x036F)
            || (value >= 0x1AB0 && value <= 0x1AFF) || (value >= 0x1DC0 && value <= 0x1DFF)
            || (value >= 0x20D0 && value <= 0x20FF) || (value >= 0xFE20 && value <= 0xFE2F)
            || value == 0x200B || value == 0x200C || value == 0x200D || value == 0xFEFF
            || (value >= 0xFE00 && value <= 0xFE0F) || (value >= 0xE0100 && value <= 0xE01EF) { return 0 }
        // CJK Extension B ends at U+2A6DF; extensions C–F are contiguous from U+2A700.
        if (value >= 0x4E00 && value <= 0x9FFF) || (value >= 0x3400 && value <= 0x4DBF)
            || (value >= 0x20000 && value <= 0x2A6DF) || (value >= 0x2A700 && value <= 0x2EBEF)
            || (value >= 0x30000 && value <= 0x3134F)
            || (value >= 0xF900 && value <= 0xFAFF) || (value >= 0x2F800 && value <= 0x2FA1F)
            || (value >= 0xAC00 && value <= 0xD7AF) || (value >= 0x2E80 && value <= 0x33FF)
            || (value >= 0xFE30 && value <= 0xFE6F) || (value >= 0xFF01 && value <= 0xFF60)
            || (value >= 0xFFE0 && value <= 0xFFE6) || (value >= 0x1F1E0 && value <= 0x1F1FF)
            || (value >= 0x1F300 && value <= 0x1FAFF) { return 2 }
        return 1
    }
}

/// What kind of content a visual row represents.
public enum GUIVisualRowType: UInt8, Sendable {
    case normal = 0
    case foldStart = 1
    case virtualLine = 2
    case block = 3
    case wrapContinuation = 4
}

/// A pre-resolved highlight span from the BEAM's syntax highlighter.
///
/// Colors are already resolved to 24-bit RGB. Swift applies them directly
/// when building NSAttributedString; no syntax-token-to-theme mapping.
public struct GUIHighlightSpan: Sendable, Equatable {
    public let startCol: UInt16
    public let endCol: UInt16
    public let fg: UInt32      // 24-bit RGB
    public let bg: UInt32      // 24-bit RGB (0 = transparent)
    public let attrs: UInt8    // bit 0: bold, 1: italic, 2: underline, 3: strikethrough, 4: curl
    public let fontWeight: UInt8
    public let fontId: UInt8

    public init(startCol: UInt16, endCol: UInt16, fg: UInt32, bg: UInt32, attrs: UInt8, fontWeight: UInt8, fontId: UInt8) {
        self.startCol = startCol
        self.endCol = endCol
        self.fg = fg
        self.bg = bg
        self.attrs = attrs
        self.fontWeight = fontWeight
        self.fontId = fontId
    }

    public var isBold: Bool { attrs & 0x01 != 0 }
    public var isItalic: Bool { attrs & 0x02 != 0 }
    public var isUnderline: Bool { attrs & 0x04 != 0 }
    public var isStrikethrough: Bool { attrs & 0x08 != 0 }
    public var isCurl: Bool { attrs & 0x10 != 0 }
}

/// An object a row draws in place of its text between two display columns.
///
/// The row text still holds the object's label (`󰋩 [Image 1]` for an image), so wrapping and cursor columns are the BEAM's; the GUI draws a capsule over `startCol..<endCol`. `objectId` names the object in the BEAM's draft and goes back in `inline_object_action`.
public struct GUIInlineObject: Sendable, Equatable {
    public enum Kind: UInt8, Sendable, Equatable {
        case image = 1
    }

    public let startCol: UInt16
    public let endCol: UInt16
    public let kind: Kind
    public let objectId: UInt32
    public let label: String
    /// What VoiceOver reads for the object, written by the BEAM: "Image 2, shot.png, PNG, 412 kilobytes".
    public let accessibilityLabel: String

    public init(startCol: UInt16, endCol: UInt16, kind: Kind, objectId: UInt32, label: String, accessibilityLabel: String = "") {
        self.startCol = startCol
        self.endCol = endCol
        self.kind = kind
        self.objectId = objectId
        self.label = label
        self.accessibilityLabel = accessibilityLabel
    }
}

/// A single visual row as the GUI should render it.
///
/// The BEAM has already resolved word wrap, folding, virtual text splicing,
/// and conceal ranges. The `text` field is the final composed UTF-8 string.
public struct GUIVisualRow: Sendable, Equatable {
    /// What a row shows. Only a fold header's source-line count varies, so only it is stored; every other kind implies its count.
    public enum Kind: Sendable, Equatable {
        case normal
        /// A closed fold's header row. In a windowed store it stands for its own line plus the lines the fold hides; an unwrapped resident store holds the hidden lines' rows, so there it stands for its own line only.
        case foldStart(sourceLines: UInt32)
        case virtualLine
        case block
        case wrapContinuation

        /// The kind a wire row stands for, or nil when its source-line count disagrees with its type.
        ///
        /// A normal row stands for exactly 1 line, a fold header for 1 through `maxFoldSourceLines`, and every other row for 0.
        public init?(rowType: GUIVisualRowType, sourceLines: UInt32) {
            switch (rowType, sourceLines) {
            case (.normal, 1): self = .normal
            case (.foldStart, 1...GUIVisualRow.maxFoldSourceLines): self = .foldStart(sourceLines: sourceLines)
            case (.virtualLine, 0): self = .virtualLine
            case (.block, 0): self = .block
            case (.wrapContinuation, 0): self = .wrapContinuation
            case (.normal, _), (.foldStart, _), (.virtualLine, _), (.block, _), (.wrapContinuation, _): return nil
            }
        }
    }

    /// Largest source-line count a fold header may carry on the wire.
    public static let maxFoldSourceLines: UInt32 = 67_108_862

    public let kind: Kind
    public let rowId: UInt64
    public let bufLine: UInt32
    public let contentHash: UInt32
    public let text: String
    public let spans: [GUIHighlightSpan]
    /// Objects drawn over the row's text between two display columns, such as the composer's image markers.
    public let inlineObjects: [GUIInlineObject]

    public init(
        kind: Kind, rowId: UInt64, bufLine: UInt32, contentHash: UInt32, text: String, spans: [GUIHighlightSpan],
        inlineObjects: [GUIInlineObject] = []
    ) {
        self.kind = kind
        self.rowId = rowId
        self.bufLine = bufLine
        self.contentHash = contentHash
        self.text = text
        self.spans = spans
        self.inlineObjects = inlineObjects
    }

    /// The wire row type, without a fold header's count.
    public var rowType: GUIVisualRowType {
        switch kind {
        case .normal: .normal
        case .foldStart: .foldStart
        case .virtualLine: .virtualLine
        case .block: .block
        case .wrapContinuation: .wrapContinuation
        }
    }

    /// Number of source lines this row stands for in a resident store.
    ///
    /// A normal row stands for one line and a fold header for the lines it covers. Wrap continuations, virtual lines and block rows stand for none and belong to the group of the row before them.
    public var sourceLineCount: Int {
        switch kind {
        case .normal: 1
        case .foldStart(let sourceLines): Int(sourceLines)
        case .virtualLine, .block, .wrapContinuation: 0
        }
    }

    /// Whether the row shows source text: a normal row, a fold header or a wrap continuation. Virtual and block rows show none.
    public var showsSourceText: Bool {
        switch kind {
        case .normal, .foldStart, .wrapContinuation: true
        case .virtualLine, .block: false
        }
    }

    /// Whether the row shows source line `line`. A fold header shows every line it stands for: in a windowed store a line hidden in the fold resolves to the header, while a resident header stands for its own line only.
    public func showsSource(line: UInt32) -> Bool {
        switch kind {
        case .normal, .wrapContinuation: line == bufLine
        case .foldStart(let sourceLines): line >= bufLine && line - bufLine < sourceLines
        case .virtualLine, .block: false
        }
    }

    /// The same row with a different buffer line, used to project a resident row onto its current line.
    public func placed(atBufferLine line: UInt32) -> GUIVisualRow {
        guard line != bufLine else { return self }
        return GUIVisualRow(kind: kind, rowId: rowId, bufLine: line, contentHash: contentHash, text: text, spans: spans,
                            inlineObjects: inlineObjects)
    }
}

/// Visual selection in display coordinates, rendered as Metal quads.
public enum GUISelectionType: UInt8, Sendable {
    case char = 1
    case line = 2
    case block = 3
}

public struct GUISelectionOverlay: Sendable, Equatable {
    public let type: GUISelectionType
    public let startRow: UInt16
    public let startCol: UInt16
    public let endRow: UInt16
    public let endCol: UInt16

    public init(type: GUISelectionType, startRow: UInt16, startCol: UInt16, endRow: UInt16, endCol: UInt16) {
        self.type = type
        self.startRow = startRow
        self.startCol = startCol
        self.endRow = endRow
        self.endCol = endCol
    }
}

/// One BEAM-resolved UTF-16 selection range on a presented visual row.
public struct GUIAccessibilityRange: Sendable, Equatable {
    public let row: UInt16
    public let startUTF16: UInt32
    public let endUTF16: UInt32

    public init(row: UInt16, startUTF16: UInt32, endUTF16: UInt32) {
        self.row = row
        self.startUTF16 = startUTF16
        self.endUTF16 = endUTF16
    }
}

/// One BEAM-resolved cursor position on a presented visual row.
public struct GUIAccessibilityCursor: Sendable, Equatable {
    public let row: UInt16
    public let utf16: UInt32

    public init(row: UInt16, utf16: UInt32) {
        self.row = row
        self.utf16 = utf16
    }
}

/// A search match in display coordinates, rendered as a highlight quad.
public struct GUISearchMatch: Sendable, Equatable {
    public let row: UInt16
    public let startCol: UInt16
    public let endCol: UInt16
    public let isCurrent: Bool

    public init(row: UInt16, startCol: UInt16, endCol: UInt16, isCurrent: Bool) {
        self.row = row
        self.startCol = startCol
        self.endCol = endCol
        self.isCurrent = isCurrent
    }
}

/// Diagnostic severity for underline rendering.
public enum GUIDiagnosticSeverity: UInt8, Sendable {
    case error = 0
    case warning = 1
    case info = 2
    case hint = 3
}

/// A diagnostic range in display coordinates, rendered as an underline.
public struct GUIDiagnosticUnderline: Sendable, Equatable {
    public let startRow: UInt16
    public let startCol: UInt16
    public let endRow: UInt16
    public let endCol: UInt16
    public let severity: GUIDiagnosticSeverity

    public init(startRow: UInt16, startCol: UInt16, endRow: UInt16, endCol: UInt16, severity: GUIDiagnosticSeverity) {
        self.startRow = startRow
        self.startCol = startCol
        self.endRow = endRow
        self.endCol = endCol
        self.severity = severity
    }
}

/// LSP reference values and the editor's transient hover source.
public enum GUIDocumentHighlightKind: UInt8, Sendable {
    case text = 1
    case read = 2
    case write = 3
    case hover = 4
}

/// A document highlight range in display coordinates.
/// Rendered as a subtle background quad behind text, similar to search matches.
public struct GUIDocumentHighlight: Sendable, Equatable {
    public let startRow: UInt16
    public let startCol: UInt16
    public let endRow: UInt16
    public let endCol: UInt16
    public let kind: GUIDocumentHighlightKind

    public init(startRow: UInt16, startCol: UInt16, endRow: UInt16, endCol: UInt16, kind: GUIDocumentHighlightKind) {
        self.startRow = startRow
        self.startCol = startCol
        self.endRow = endRow
        self.endCol = endCol
        self.kind = kind
    }
}

/// The visual kind of a line annotation.
public enum GUILineAnnotationKind: UInt8, Sendable {
    case inlinePill = 0
    case inlineText = 1
    case gutterIcon = 2
}

/// A line annotation in display coordinates.
///
/// Pill badges render as rounded-rect pills after line content.
/// Inline text renders as styled text after line content (no background).
/// Gutter icons render in the sign column.
public struct GUILineAnnotation: Sendable, Equatable {
    public let row: UInt16
    public let kind: GUILineAnnotationKind
    public let fg: UInt32      // 24-bit RGB
    public let bg: UInt32      // 24-bit RGB
    public let text: String

    public init(row: UInt16, kind: GUILineAnnotationKind, fg: UInt32, bg: UInt32, text: String) {
        self.row = row
        self.kind = kind
        self.fg = fg
        self.bg = bg
        self.text = text
    }
}

public struct GUICellRect: Sendable, Equatable {
    public let row: UInt16
    public let col: UInt16
    public let width: UInt16
    public let height: UInt16

    public init(row: UInt16, col: UInt16, width: UInt16, height: UInt16) {
        self.row = row
        self.col = col
        self.width = width
        self.height = height
    }
}

public struct GUIViewportSummary: Sendable, Equatable {
    public let top: UInt32
    public let left: UInt16
    public let rows: UInt16
    public let cols: UInt16
    public let totalLines: UInt32
    /// Full continuation ordinal, even when a windowed payload omits its prefix.
    public let visualRowOffset: UInt32
    public let totalVisualRows: UInt32

    public init(top: UInt32, left: UInt16, rows: UInt16, cols: UInt16, totalLines: UInt32, visualRowOffset: UInt32, totalVisualRows: UInt32) {
        self.top = top
        self.left = left
        self.rows = rows
        self.cols = cols
        self.totalLines = totalLines
        self.visualRowOffset = visualRowOffset
        self.totalVisualRows = totalVisualRows
    }
}

/// Metadata for client-local presentation scrolling.
///
/// The visible and overscan line ranges are half-open: start is inclusive and end is exclusive.
public struct GUIScrollPresentation: Sendable, Equatable {
    public let windowId: UInt16
    public let resetRequired: Bool
    /// Whether vertical scroll intents step through visual rows rather than source lines.
    public let isWrapped: Bool
    /// Whether the BEAM accepts horizontal pan intent for this pane.
    public let canPanHorizontally: Bool
    public let anchorTop: UInt32
    public let anchorLeft: UInt16
    public let anchorVisualRowOffset: UInt16
    public let visibleStartLine: UInt32
    public let visibleEndLine: UInt32
    public let overscanStartLine: UInt32
    public let overscanEndLine: UInt32
    public let contentEpoch: UInt32
    public let layoutGeneration: UInt32
    /// Monotonic scroll-authority sequence (#2661). Advances only when the BEAM
    /// commits a new anchor for a reason other than an echoed frontend scroll
    /// report, so a frontend can tell a genuine jump apart from its own report
    /// being reflected back even when the jump coincidentally lands on the same
    /// `anchorTop`.
    public let scrollSeq: UInt32
    /// Last horizontal pan input sequence processed for this pane, or zero before any input.
    public let horizontalPanAck: UInt32
    /// Rightmost left column allowed by the BEAM for the committed viewport.
    public let horizontalPanLimit: UInt16
    /// Last vertical wheel intent sequence processed for this pane, or zero before any wheel input.
    public let scrollAck: UInt32
    /// BEAM-owned opaque ordered token that advances whenever an authoritative jump or re-anchor runs. Frontends compare it and echo it unchanged; they never compute with it.
    public let authoritativeScrollSeq: UInt64
    /// Fold generation counter at the frame's commit time.
    public let foldGeneration: UInt32
    /// Monotonic buffer change sequence matching the snapshot that produced this frame.
    public let bufferSequence: UInt64

    public init(windowId: UInt16, resetRequired: Bool, anchorTop: UInt32, anchorLeft: UInt16,
                anchorVisualRowOffset: UInt16, visibleStartLine: UInt32, visibleEndLine: UInt32,
                overscanStartLine: UInt32, overscanEndLine: UInt32, contentEpoch: UInt32,
                layoutGeneration: UInt32, scrollSeq: UInt32 = 0, isWrapped: Bool = false,
                canPanHorizontally: Bool = false, horizontalPanAck: UInt32 = 0, horizontalPanLimit: UInt16 = 0,
                scrollAck: UInt32 = 0, authoritativeScrollSeq: UInt64 = 0,
                foldGeneration: UInt32 = 0, bufferSequence: UInt64 = 0) {
        self.windowId = windowId
        self.resetRequired = resetRequired
        self.isWrapped = isWrapped
        self.canPanHorizontally = canPanHorizontally
        self.anchorTop = anchorTop
        self.anchorLeft = anchorLeft
        self.anchorVisualRowOffset = anchorVisualRowOffset
        self.visibleStartLine = visibleStartLine
        self.visibleEndLine = visibleEndLine
        self.overscanStartLine = overscanStartLine
        self.overscanEndLine = overscanEndLine
        self.contentEpoch = contentEpoch
        self.layoutGeneration = layoutGeneration
        self.scrollSeq = scrollSeq
        self.horizontalPanAck = horizontalPanAck
        self.horizontalPanLimit = horizontalPanLimit
        self.scrollAck = scrollAck
        self.authoritativeScrollSeq = authoritativeScrollSeq
        self.foldGeneration = foldGeneration
        self.bufferSequence = bufferSequence
    }

    public func isSameAnchorKey(as other: GUIScrollPresentation) -> Bool {
        contentEpoch == other.contentEpoch
            && layoutGeneration == other.layoutGeneration
            && anchorTop == other.anchorTop
            && anchorLeft == other.anchorLeft
            && anchorVisualRowOffset == other.anchorVisualRowOffset
    }

    public func belongsTo(windowId: UInt16, contentEpoch: UInt32) -> Bool {
        self.windowId == windowId && self.contentEpoch == contentEpoch
    }
}

public struct GUIGutterMetrics: Sendable, Equatable {
    public let lineNumberWidth: UInt16
    public let signColWidth: UInt16

    public init(lineNumberWidth: UInt16, signColWidth: UInt16) {
        self.lineNumberWidth = lineNumberWidth
        self.signColWidth = signColWidth
    }
}

/// BEAM-authored file name and directory for a particular pane.
public struct GUIFileIdentity: Sendable, Equatable, Hashable {
    public let basename: String
    public let directory: String
    public let qualifier: String
    public let isFocused: Bool
    public let isModified: Bool
    public let showsLabel: Bool

    /// Creates the file identity for one pane.
    public init(basename: String, directory: String, qualifier: String = "",
                isFocused: Bool, isModified: Bool = false, showsLabel: Bool = false) {
        self.basename = basename
        self.directory = directory
        self.qualifier = qualifier
        self.isFocused = isFocused
        self.isModified = isModified
        self.showsLabel = showsLabel
    }

    /// Project-relative parent, or the distinguishing suffix for an external file.
    public var displayDirectory: String { directory.isEmpty ? qualifier : directory }

    /// Full human-readable identity, including any directory abbreviated on screen.
    public var accessibilityName: String {
        displayDirectory.isEmpty ? basename : "\(basename), \(displayDirectory)"
    }
}

/// Devicon glyph and 24-bit RGB color for a split file pane header.
public struct GUIFileIcon: Sendable, Equatable, Hashable {
    public let icon: String
    public let color: UInt32

    public init(icon: String, color: UInt32) {
        self.icon = icon
        self.color = color
    }
}

/// The committed position of the selected Review change in this source file.
public struct GUIReviewSource: Sendable, Equatable, Hashable {
    public let ordinal: UInt32
    public let total: UInt32
    public let path: String

    public init(ordinal: UInt32, total: UInt32, path: String) {
        self.ordinal = ordinal
        self.total = total
        self.path = path
    }
}

/// The row and columns of a task's current edit, and its exact activation.
public struct GUIMingaCursor: Sendable, Equatable {
    public let rowID: UInt64
    public let column: UInt32
    public let labelColumn: UInt32
    public let label: String
    public let title: String
    public let target: String

    /// Creates a committed cursor fact in the identified visual row.
    public init(rowID: UInt64, column: UInt32, labelColumn: UInt32, label: String = "Minga", title: String, target: String) {
        self.rowID = rowID
        self.column = column
        self.labelColumn = labelColumn
        self.label = label
        self.title = title
        self.target = target
    }
}

public struct GUIHitRegion: Sendable, Equatable {
    public enum Kind: UInt8, Sendable {
        case text = 1
        case gutter = 2
        case foldControl = 3
        case modeline = 4
        case divider = 5
        case statusBar = 6
        case fileLabel = 7
    }

    public let kind: Kind
    public let rect: GUICellRect
    public let windowId: UInt16

    public init(kind: Kind, rect: GUICellRect, windowId: UInt16) {
        self.kind = kind
        self.rect = rect
        self.windowId = windowId
    }
}

public struct GUICursorline: Sendable, Equatable {
    public let row: UInt16
    public let bg: UInt32

    public init(row: UInt16, bg: UInt32) {
        self.row = row
        self.bg = bg
    }
}

public struct GUIPaneGeometry: Sendable, Equatable {
    public let windowId: UInt16
    public let totalRect: GUICellRect
    public let contentRect: GUICellRect
    public let textRect: GUICellRect
    public let gutterRect: GUICellRect
    public let clipRect: GUICellRect
    public let viewport: GUIViewportSummary
    public let gutterMetrics: GUIGutterMetrics
    public let hitRegions: [GUIHitRegion]

    public init(windowId: UInt16, totalRect: GUICellRect, contentRect: GUICellRect, textRect: GUICellRect, gutterRect: GUICellRect, clipRect: GUICellRect, viewport: GUIViewportSummary, gutterMetrics: GUIGutterMetrics, hitRegions: [GUIHitRegion]) {
        self.windowId = windowId
        self.totalRect = totalRect
        self.contentRect = contentRect
        self.textRect = textRect
        self.gutterRect = gutterRect
        self.clipRect = clipRect
        self.viewport = viewport
        self.gutterMetrics = gutterMetrics
        self.hitRegions = hitRegions
    }
}

/// Complete semantic content for one editor window.
///
/// Source-line shift recorded by an incremental rows delta (`0xA1` / `0xA2`), matching `ShiftScrollLine` in `Scroll.tla`.
public struct GUISourceLineShift: Sendable, Equatable {
    public let startLine: UInt32
    public let deletedLines: Int
    public let insertedLines: Int
    public let previousLastTextLine: UInt32
    public let newLastTextLine: UInt32?

    public init(
        startLine: UInt32,
        deletedLines: Int,
        insertedLines: Int,
        previousLastTextLine: UInt32,
        newLastTextLine: UInt32? = nil
    ) {
        self.startLine = startLine
        self.deletedLines = deletedLines
        self.insertedLines = insertedLines
        self.previousLastTextLine = previousLastTextLine
        self.newLastTextLine = newLastTextLine
    }

    /// Shifts a tracked zero-based source line across this splice, clamping EOF contraction.
    public func shiftedLine(_ line: UInt32, newLastTextLine: UInt32) -> UInt32 {
        let l = Int(line)
        let s = Int(startLine)
        let maxText = Int(newLastTextLine)
        let shifted: Int
        if deletedLines == insertedLines {
            shifted = l
        } else if l < s {
            shifted = l
        } else if l < s + deletedLines {
            shifted = min(l, s + max(insertedLines - 1, 0))
        } else {
            shifted = max(0, l + insertedLines - deletedLines)
        }
        if line <= previousLastTextLine && shifted > maxText {
            return newLastTextLine
        }
        return UInt32(max(0, shifted))
    }
}
