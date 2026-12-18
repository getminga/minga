import Foundation
import MingaProtocol
import MingaRustCore
import Testing

/// Differential test suite comparing Swift's `MingaProtocol` reference decoding and
/// state-machine semantics against Rust's `MingaCoreSession` and `MingaOutboundEncoder`
/// over identical binary wire payloads.
@Suite("Swift vs Rust Differential Suite")
struct SwiftRustDifferentialTests {
    // MARK: - Repo & fixture helpers

    private static func repoRoot(from filePath: StaticString = #filePath) -> URL {
        URL(fileURLWithPath: "\(filePath)")
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    /// The BEAM's own focus owner for a step (`MingaEditor.FocusOwner.derive/1`), by name.
    private struct CorpusFocusTarget: Decodable {
        let responder: String
        let surface: String
        let windowID: UInt32
        let generation: UInt32

        enum CodingKeys: String, CodingKey {
            case responder, surface
            case windowID = "window_id"
            case generation
        }

        static let responders = ["editor_view", "picker_query", "search_query", "inline_edit"]
        static let surfaces = ["editor", "file_tree", "agent", "git_status", "conflict", "inline_edit",
                               "inline_ask", "prompt", "picker", "completion", "command_completion",
                               "search", "hover_popup", "empty_state"]

        /// The owner as the wire names it, or `nil` for a name this table lacks.
        var owner: MingaFocusOwner? {
            guard let responder = Self.responders.firstIndex(of: responder),
                  let surface = Self.surfaces.firstIndex(of: surface) else { return nil }
            return MingaFocusOwner(surface: UInt8(surface), responder: UInt8(responder), windowID: windowID, generation: generation)
        }
    }

    private struct CorpusExpect: Decodable {
        let storeRejected: Bool?
        let storePresent: Bool?
        let focusTarget: CorpusFocusTarget?

        enum CodingKeys: String, CodingKey {
            case storeRejected = "store_rejected"
            case storePresent = "store_present"
            case focusTarget = "focus_target"
        }
    }

    private struct CorpusStep: Decodable {
        let kind: String?
        let resetFrontend: Bool?
        let payloadBase64: Data?
        let afterCommandsBase64: [Data]?
        let expect: CorpusExpect?

        enum CodingKeys: String, CodingKey {
            case kind
            case resetFrontend = "reset_frontend"
            case payloadBase64 = "payload_base64"
            case afterCommandsBase64 = "after_commands_base64"
            case expect
        }
    }

    private struct CorpusTranscript: Decodable {
        let steps: [CorpusStep]
    }

    private struct FrontendGoldenFixture: Decodable {
        let name: String
        let payload: Data
    }

    private static func packet4(_ payload: Data) -> Data {
        var out = Data()
        out.reserveCapacity(4 + payload.count)
        var len = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }

    private static func discoverCorpusFiles(category: String) throws -> [URL] {
        let dir = repoRoot()
            .appendingPathComponent("test/conformance/corpus")
            .appendingPathComponent(category)
        let items = try FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil
        )
        return items.filter { $0.pathExtension == "json" }.sorted { $0.path < $1.path }
    }

    private static func loadTranscript(_ url: URL, decoder: JSONDecoder) throws -> CorpusTranscript {
        let data = try Data(contentsOf: url)
        return try decoder.decode(CorpusTranscript.self, from: data)
    }

    private static func loadFrontendGoldenFixtures() throws -> [FrontendGoldenFixture] {
        let url = repoRoot().appendingPathComponent("test/fixtures/protocol_golden/frontend_to_beam.json")
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode([FrontendGoldenFixture].self, from: data)
    }

    // MARK: - Binary wire builders

    private static func appendU16(_ out: inout Data, _ value: UInt16) {
        out.append(UInt8(value >> 8))
        out.append(UInt8(value & 0xFF))
    }

    private static func appendU32(_ out: inout Data, _ value: UInt32) {
        out.append(UInt8((value >> 24) & 0xFF))
        out.append(UInt8((value >> 16) & 0xFF))
        out.append(UInt8((value >> 8) & 0xFF))
        out.append(UInt8(value & 0xFF))
    }

    private static func appendU64(_ out: inout Data, _ value: UInt64) {
        for shift in stride(from: 56, through: 0, by: -8) {
            out.append(UInt8((value >> shift) & 0xFF))
        }
    }

    private static func appendString8(_ out: inout Data, _ text: String) {
        let utf8 = Array(text.utf8)
        out.append(UInt8(utf8.count))
        out.append(contentsOf: utf8)
    }

    private static func appendString16(_ out: inout Data, _ text: String) {
        let utf8 = Array(text.utf8)
        appendU16(&out, UInt16(utf8.count))
        out.append(contentsOf: utf8)
    }

    static func len16Command(_ opcode: UInt8, _ body: Data) -> Data {
        var out = Data([opcode])
        appendU16(&out, UInt16(body.count))
        out.append(body)
        return out
    }

    private static func len32Command(_ opcode: UInt8, _ body: Data) -> Data {
        var out = Data([opcode])
        appendU32(&out, UInt32(body.count))
        out.append(body)
        return out
    }

    static func beginFrameCmd(frameSeq: UInt32, baseFrameSeq: UInt32, generation: UInt32) -> Data {
        var out = Data([OP_BEGIN_FRAME])
        appendU32(&out, frameSeq)
        appendU32(&out, baseFrameSeq)
        appendU32(&out, generation)
        return out
    }

    static func commitFrameCmd(frameSeq: UInt32, inputSeq: UInt32) -> Data {
        var out = Data([OP_COMMIT_FRAME])
        appendU32(&out, frameSeq)
        appendU32(&out, inputSeq)
        return out
    }

    private static let requiredThemeSlots: [UInt8] = [
        0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A,
        0x0B, 0x0C, 0x0D, 0x0E, 0x0F,
        0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17,
        0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, GUI_COLOR_SURFACE_ALT, 0x2A,
        0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3A,
        0x40,
        0x50, 0x51, 0x52, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5A, 0x5B,
        0x5C, 0x5D, 0x5E, 0x5F, 0x60, 0x61,
        0x62,
        0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7, 0xA8, 0xA9, 0xAA, 0xAB, 0xAC, 0xAD, 0xAE,
    ]

    static let prebuiltFullThemeCmd: Data = {
        var out = Data([OP_GUI_THEME, UInt8(requiredThemeSlots.count)])
        out.reserveCapacity(2 + requiredThemeSlots.count * 4)
        for (index, slot) in requiredThemeSlots.enumerated() {
            out.append(slot)
            switch slot {
            case GUI_COLOR_EDITOR_BG:
                out.append(contentsOf: [0x1E, 0x20, 0x29])
            case GUI_COLOR_EDITOR_FG:
                out.append(contentsOf: [0xC6, 0xD0, 0xF5])
            case GUI_COLOR_ACCENT:
                out.append(contentsOf: [0xCA, 0x9E, 0xE6])
            case GUI_COLOR_SELECTION_BG:
                out.append(contentsOf: [0x41, 0x48, 0x68])
            case GUI_COLOR_GUTTER_FG:
                out.append(contentsOf: [0x56, 0x5F, 0x89])
            case GUI_COLOR_GUTTER_CURRENT_FG:
                out.append(contentsOf: [0xC0, 0xCA, 0xF5])
            default:
                let base = UInt8((index * 3) & 0xFF)
                out.append(contentsOf: [base, base &+ 1, base &+ 2])
            }
        }
        return out
    }()

    private static func fullThemeCmd() -> Data {
        prebuiltFullThemeCmd
    }

    private static func windowContentCmd(
        windowID: UInt16,
        contentEpoch: UInt32 = 1,
        resident: Bool = true,
        rows: [(rowID: UInt64, bufLine: UInt32, text: String)]
    ) -> Data {
        var payload = Data([3]) // sections: header(0x01), rows(0x02), geometry(0x08)

        var header = Data()
        appendU16(&header, windowID)
        let flags: UInt8 = 0x01 | 0x02 | (resident ? 0x04 : 0x00)
        header.append(flags)
        appendU16(&header, 0) // cursor_row
        appendU16(&header, 0) // cursor_col
        header.append(0) // block
        appendU16(&header, 0) // scroll_left
        appendU32(&header, contentEpoch)
        payload.append(0x01)
        appendU32(&payload, UInt32(header.count))
        payload.append(header)

        var rowsSec = Data()
        appendU32(&rowsSec, UInt32(rows.count))
        for (idx, row) in rows.enumerated() {
            rowsSec.append(0) // normal
            appendU64(&rowsSec, row.rowID)
            appendU32(&rowsSec, row.bufLine)
            appendU32(&rowsSec, UInt32(idx + 10)) // content_hash
            appendU32(&rowsSec, 1) // source_lines
            let textData = Data(row.text.utf8)
            appendU32(&rowsSec, UInt32(textData.count))
            rowsSec.append(textData)
            appendU16(&rowsSec, 0) // spans
            appendU16(&rowsSec, 0) // inline_objects
        }
        payload.append(0x02)
        appendU32(&payload, UInt32(rowsSec.count))
        payload.append(rowsSec)

        var geomSec = Data()
        appendU16(&geomSec, windowID)
        for _ in 0..<5 {
            appendU16(&geomSec, 0)
            appendU16(&geomSec, 0)
            appendU16(&geomSec, 80)
            appendU16(&geomSec, 24)
        }
        appendU32(&geomSec, 0) // viewport_top
        appendU16(&geomSec, 0) // viewport_left
        appendU16(&geomSec, 24) // viewport_rows
        appendU16(&geomSec, 80) // viewport_cols
        appendU32(&geomSec, UInt32(rows.count)) // total_lines
        appendU32(&geomSec, 0) // visual_row_offset
        appendU32(&geomSec, UInt32(rows.count)) // total_visual_rows
        appendU16(&geomSec, 4) // line_number_width
        appendU16(&geomSec, 2) // sign_col_width
        geomSec.append(0) // hit_regions
        payload.append(0x08)
        appendU32(&payload, UInt32(geomSec.count))
        payload.append(geomSec)

        return len32Command(OP_GUI_WINDOW_CONTENT, payload)
    }

    private static func residentSemanticsHydrationCmd(for content: GUIWindowContent) -> Data {
        var body = Data()
        body.append(1) // version
        body.append(0) // mode: keyframe
        appendU16(&body, content.windowId)
        appendU32(&body, content.contentEpoch)
        appendU32(&body, 0) // base_semantic_revision
        appendU32(&body, 1) // result_semantic_revision
        appendU32(&body, 1) // target_row_revision
        let count = UInt32(content.rows.count)
        appendU32(&body, count)
        let firstID = content.rows.first?.rowId ?? 0
        let lastID = content.rows.last?.rowId ?? 0
        appendU64(&body, firstID)
        appendU64(&body, lastID)
        body.append(0x18) // flags: DIAGNOSTICS_REPLACE | ANNOTATIONS_REPLACE
        appendU32(&body, 0) // cursor_row
        appendU16(&body, 0) // cursor_col
        body.append(2) // tab_width
        appendU16(&body, 0xFFFF) // active_guide_col
        appendU16(&body, 0) // guide_cols
        appendU16(&body, 0) // row_splices
        appendU16(&body, 1) // guide_replacements (keyframe requires 1 covering 0..<count)
        appendU32(&body, 0) // start_row
        appendU32(&body, count) // end_row
        if count > 0 {
            appendU32(&body, 1) // run_count (u32)
            appendU32(&body, 0) // run.start_row
            appendU32(&body, count) // run.end_row
            appendU16(&body, 0) // run.level
        } else {
            appendU32(&body, 0) // run_count (u32)
        }
        appendU32(&body, 0) // diagnostics count (u32)
        appendU32(&body, 0) // annotations count (u32)
        return len32Command(OP_GUI_RESIDENT_SEMANTICS, body)
    }

    private static func guiGutterCmd(
        windowID: UInt16,
        active: Bool = true,
        cursorLine: UInt32 = 0,
        lineNumberStyle: UInt8 = 0,
        lineNumberWidth: UInt8 = 4,
        signColWidth: UInt8 = 2,
        resident: (epoch: UInt32, lineCount: UInt32, retainOverrides: UInt8)?,
        authorshipHeader: (kind: UInt8, base: UInt64, revision: UInt64)? = nil,
        addedRegions: [(role: UInt8, unit: UInt64, firstLine: UInt32, firstColumn: UInt32, lastLine: UInt32)] = [],
        removedRegions: [(role: UInt8, unit: UInt64, firstLine: UInt32, firstColumn: UInt32, lastLine: UInt32)] = [],
        includeAddedSectionWhenEmpty: Bool = false,
        includeRemovedSectionWhenEmpty: Bool = false,
        labels: [(unit: UInt64, label: String)]? = nil
    ) -> Data {
        var sections: [(UInt8, Data)] = []

        var win = Data()
        appendU16(&win, windowID)
        appendU16(&win, 0) // content_row
        appendU16(&win, 0) // content_col
        appendU16(&win, 24) // content_height
        win.append(active ? 1 : 0)
        appendU16(&win, 80) // content_width
        sections.append((0x01, win))

        var cfg = Data()
        appendU32(&cfg, cursorLine)
        cfg.append(lineNumberStyle)
        cfg.append(lineNumberWidth)
        cfg.append(signColWidth)
        sections.append((0x02, cfg))

        if let resident {
            var res = Data()
            appendU32(&res, resident.epoch)
            appendU32(&res, resident.lineCount)
            res.append(resident.retainOverrides)
            sections.append((0x04, res))
            if resident.retainOverrides == 0 {
                var overrides = Data()
                appendU16(&overrides, 0)
                sections.append((0x05, overrides))
            }
        } else {
            var dense = Data()
            appendU16(&dense, 0)
            sections.append((0x03, dense))
        }

        if let authorshipHeader {
            var hdr = Data([authorshipHeader.kind])
            appendU64(&hdr, authorshipHeader.base)
            appendU64(&hdr, authorshipHeader.revision)
            sections.append((0x06, hdr))
        }

        if !addedRegions.isEmpty || includeAddedSectionWhenEmpty {
            var body = Data()
            appendU16(&body, UInt16(addedRegions.count))
            for region in addedRegions {
                body.append(region.role)
                appendU64(&body, region.unit)
                appendU32(&body, region.firstLine)
                appendU32(&body, region.firstColumn)
                appendU32(&body, region.lastLine)
            }
            sections.append((0x07, body))
        }

        if !removedRegions.isEmpty || includeRemovedSectionWhenEmpty {
            var body = Data()
            appendU16(&body, UInt16(removedRegions.count))
            for region in removedRegions {
                body.append(region.role)
                appendU64(&body, region.unit)
                appendU32(&body, region.firstLine)
                appendU32(&body, region.firstColumn)
                appendU32(&body, region.lastLine)
            }
            sections.append((0x08, body))
        }

        if let labels {
            var body = Data()
            appendU16(&body, UInt16(labels.count))
            for entry in labels {
                appendU64(&body, entry.unit)
                appendString16(&body, entry.label)
            }
            sections.append((0x0D, body))
        }

        var out = Data([OP_GUI_GUTTER, UInt8(sections.count)])
        for (id, body) in sections {
            out.append(id)
            appendU16(&out, UInt16(body.count))
            out.append(body)
        }
        return out
    }

    // MARK: - Swift reference model (mirrors CommandDispatcher + MingaProtocol)

    private struct SwiftWindowChromeState {
        var gutter: Wire.WindowGutter?
        var hasIndentGuides = false
        var presentationID: UInt64?
        /// Whether the window holds pane geometry: set by its content, and by a delta that carries geometry.
        var hasGeometry = false
        /// The window's accessibility section (0x0C) as Swift decoded it: label, generation and selection ranges, with the accessible cursor beside it.
        var accessibilityLabel = ""
        var accessibilityGeneration: UInt64 = 0
        var accessibilityRanges: [GUIAccessibilityRange] = []
        var accessibilityCursor: GUIAccessibilityCursor?

        /// Takes the accessibility a decoded window holds.
        mutating func takeAccessibility(of content: GUIWindowContent) {
            accessibilityLabel = content.accessibilityLabel
            accessibilityGeneration = content.accessibilityGeneration
            accessibilityRanges = content.accessibilitySelectionRanges
            accessibilityCursor = content.accessibilityCursor
        }

        /// Takes the accessibility a decoded rows or viewport delta carries, unless it carried no section. Swift's decoded delta cannot say so directly; a section the BEAM sends always has a nonzero generation, so all-default fields mean no section, and the window keeps its accessibility as the core does.
        mutating func takeAccessibility(of delta: GUIWindowRowsDelta) {
            guard delta.accessibilityGeneration != 0 || !delta.accessibilityLabel.isEmpty
                || !delta.accessibilitySelectionRanges.isEmpty || delta.accessibilityCursor != nil else { return }
            accessibilityLabel = delta.accessibilityLabel
            accessibilityGeneration = delta.accessibilityGeneration
            accessibilityRanges = delta.accessibilitySelectionRanges
            accessibilityCursor = delta.accessibilityCursor
        }
    }

    /// The editor-wide facts Swift's `PreparedFrameTransaction.preparedMetadata` and `CommandDispatcher` keep: the cursor shape (a setting kept across keyframes), the last `gui_gutter_sep` and split separators since the last keyframe, and the frame's own presentation target.
    private struct SwiftEditorWideState: Equatable {
        var cursorShape: UInt8?
        var gutterSeparator: (col: UInt16, rgb: UInt32)?
        var splitSeparators: (rgb: UInt32, verticals: [[UInt16]], horizontals: [[UInt16]])?
        var presentationTarget: PresentationTarget?

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.cursorShape == rhs.cursorShape
                && lhs.gutterSeparator?.col == rhs.gutterSeparator?.col && lhs.gutterSeparator?.rgb == rhs.gutterSeparator?.rgb
                && lhs.splitSeparators?.rgb == rhs.splitSeparators?.rgb && lhs.splitSeparators?.verticals == rhs.splitSeparators?.verticals
                && lhs.splitSeparators?.horizontals == rhs.splitSeparators?.horizontals
                && lhs.presentationTarget == rhs.presentationTarget
        }
    }

    /// The reference holds a window's content as the last `gui_window_content` for it decoded; Swift no longer applies deltas, so after a delta only the core knows the window's rows and overlays and the reference holds nil (the core is the reference for them).
    private struct SwiftReferenceState {
        var generation: UInt32 = 0
        var frameSeq: UInt32 = 0
        var hasCommitted = false
        var lastInputSeq: UInt32 = 0
        var themeSlots: [UInt8: UInt32] = [:]
        var windowBg: UInt32?
        var registeredFontIDs: Set<UInt8> = [0]
        var windows: [UInt16: GUIWindowContent?] = [:]
        var windowChrome: [UInt16: SwiftWindowChromeState] = [:]
        var cursorAnimationEnabled: Bool?
        var lineSpacingX100: UInt16 = 100
        var openSurfacesMask: UInt32 = 0
        var committedSubagentPeekPane = false
        var editorWide = SwiftEditorWideState()

        mutating func applyOutOfBand(data: Data) throws {
            let decoded = try decodeFrame(from: data, includeCoreShellEffects: true)
            for item in decoded.commands {
                applySidecarEffect(item.command)
            }
        }

        private mutating func applySidecarEffect(_ command: RenderCommand) {
            switch command {
            case .setWindowBg(let r, let g, let b):
                windowBg = (UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b)
            default:
                break
            }
        }

        /// `coreCommitted` is whether the core applied the packet: the core alone judges the editor's windows, deltas and gutters now, so the reference refuses a frame that carries them when the core did. Nil (a test that sends Swift first) accepts them.
        @discardableResult
        mutating func applyFramedPacket(_ data: Data, coreCommitted: Bool? = nil) -> Bool {
            let decoded: DecodedFrame
            do {
                decoded = try decodeFrame(from: data, includeCoreShellEffects: true)
            } catch {
                return false
            }
            guard let first = decoded.commands.first?.command,
                  case .beginFrame(let incomingSeq, let baseSeq, let incomingGen) = first else {
                return false
            }
            if hasCommitted && incomingGen < generation {
                // Stale generation frames are silently dropped without state mutation.
                return false
            }
            guard let last = decoded.commands.last?.command,
                  case .commitFrame(let commitSeq, let inputSeq) = last,
                  commitSeq == incomingSeq else {
                return false
            }
            if hasCommitted && incomingSeq <= frameSeq {
                return false
            }
            let isKeyframe = baseSeq == 0
            if !isKeyframe && (!hasCommitted || baseSeq != frameSeq) {
                return false
            }

            // Swift steps over gui_theme, which the core commits, so the reference reads the theme's slots from the bytes itself.
            guard let themes = SwiftRustDifferentialTests.themeCommands(in: data) else { return false }

            // Stage candidate state atomically.
            var nextTheme = themeSlots
            let sawTheme = !themes.isEmpty
            for slots in themes {
                nextTheme = Dictionary(slots, uniquingKeysWith: { _, last in last })
            }
            var nextWindowBg = windowBg
            var nextFontIDs = registeredFontIDs
            var nextWindows = isKeyframe ? [:] : windows
            var nextWinChrome = isKeyframe ? [:] : windowChrome
            var nextCursorAnim = cursorAnimationEnabled
            var nextLineSpacing = lineSpacingX100
            var nextMask = isKeyframe ? UInt32(0) : openSurfacesMask
            var nextPeekPane = isKeyframe ? false : committedSubagentPeekPane
            var nextEditorWide = editorWide
            // A presentation target names only its own frame; a keyframe drops the gutter separator and split separators but keeps the cursor shape.
            nextEditorWide.presentationTarget = nil
            if isKeyframe {
                nextEditorWide.gutterSeparator = nil
                nextEditorWide.splitSeparators = nil
            }
            // Swift steps over gui_agent_chat, which the core commits, so the reference reads each chat's visibility from the bytes itself.
            guard let chats = SwiftRustDifferentialTests.agentChatVisibility(in: data) else { return false }
            for visible in chats { setSurface(&nextMask, .agentChat, open: visible) }
            // Swift steps over the subagent peek and its child transcript too, which the core commits: the peek is open with a step or a pane, and a child transcript fits only a peek with a pane.
            guard let peeks = SwiftRustDifferentialTests.subagentPeekCommands(in: data) else { return false }
            for peek in peeks {
                switch peek {
                case .peek(let open, let pane):
                    setSurface(&nextMask, .subagentPeek, open: open)
                    nextPeekPane = pane
                case .childTranscript:
                    guard nextPeekPane else { return false }
                }
            }
            var touchedWindows = Set<UInt16>()
            var referencedWindows = Set<UInt16>()
            var guttersSeen = Set<UInt16>()
            var carriesEditor = false

            for item in decoded.commands.dropFirst().dropLast() {
                switch item.command {
                case .beginFrame, .commitFrame:
                    return false
                case .registerFont(let id, _):
                    nextFontIDs.insert(id)
                case .setWindowBg(let r, let g, let b):
                    nextWindowBg = (UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b)
                case .guiWindowContent(let content):
                    carriesEditor = true
                    nextWindows[content.windowId] = .some(content)
                    touchedWindows.insert(content.windowId)
                    var wc = nextWinChrome[content.windowId] ?? SwiftWindowChromeState()
                    wc.presentationID = nextWinChrome[content.windowId]?.presentationID
                    wc.hasGeometry = content.paneGeometry != nil
                    wc.takeAccessibility(of: content)
                    nextWinChrome[content.windowId] = wc
                case .guiWindowOverlayDelta(let delta):
                    carriesEditor = true
                    guard nextWindows[delta.windowId] != nil else { return false }
                    nextWindows[delta.windowId] = .some(nil)
                    touchedWindows.insert(delta.windowId)
                    // An overlay delta moves only the accessible cursor, in the core: it keeps the accessible cursor's row and takes the delta's UTF-16 offset.
                    var wc = nextWinChrome[delta.windowId] ?? SwiftWindowChromeState()
                    if let utf16 = delta.accessibilityCursorUTF16 {
                        wc.accessibilityCursor = GUIAccessibilityCursor(row: delta.cursorRow, utf16: utf16)
                    } else {
                        wc.accessibilityCursor = nil
                    }
                    nextWinChrome[delta.windowId] = wc
                case .guiWindowViewportDelta(let delta), .guiWindowRowsDelta(let delta):
                    carriesEditor = true
                    guard nextWindows[delta.windowId] != nil else { return false }
                    nextWindows[delta.windowId] = .some(nil)
                    touchedWindows.insert(delta.windowId)
                    // A delta without an accessibility section keeps the window's accessibility in the core.
                    var wc = nextWinChrome[delta.windowId] ?? SwiftWindowChromeState()
                    if delta.paneGeometry != nil { wc.hasGeometry = true }
                    wc.takeAccessibility(of: delta)
                    nextWinChrome[delta.windowId] = wc
                case .guiGutter(let update):
                    carriesEditor = true
                    guard guttersSeen.insert(update.windowId).inserted else { return false }
                    referencedWindows.insert(update.windowId)
                    let baseGutter = isKeyframe ? nil : windowChrome[update.windowId]?.gutter
                    guard let resolved = update.resolved(reusing: baseGutter) else { return false }
                    var wc = nextWinChrome[update.windowId] ?? SwiftWindowChromeState()
                    wc.gutter = resolved
                    nextWinChrome[update.windowId] = wc
                case .guiIndentGuides(let guides):
                    carriesEditor = true
                    referencedWindows.insert(guides.windowId)
                    var wc = nextWinChrome[guides.windowId] ?? SwiftWindowChromeState()
                    wc.hasIndentGuides = true
                    nextWinChrome[guides.windowId] = wc
                case .guiTextPresentation(let windowID, let presentationID):
                    carriesEditor = true
                    referencedWindows.insert(windowID)
                    var wc = nextWinChrome[windowID] ?? SwiftWindowChromeState()
                    wc.presentationID = presentationID
                    nextWinChrome[windowID] = wc
                case .guiCursorAnimation(let enabled):
                    nextCursorAnim = enabled
                case .setCursorShape(let shape):
                    nextEditorWide.cursorShape = shape.rawValue
                case .guiGutterSeparator(let col, let r, let g, let b):
                    nextEditorWide.gutterSeparator = (col, (UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b))
                case .guiSplitSeparators(let borderColor, let verticals, let horizontals):
                    nextEditorWide.splitSeparators = (
                        borderColor,
                        verticals.map { [$0.col, $0.startRow, $0.endRow] },
                        horizontals.map { [$0.row, $0.col, $0.width] }
                    )
                case .presentationTarget(let target):
                    nextEditorWide.presentationTarget = target
                case .guiLineSpacing(let spacing):
                    nextLineSpacing = UInt16((spacing * 100.0).rounded())
                default:
                    break
                }
            }

            if isKeyframe && !sawTheme { return false }
            if sawTheme {
                for slot in SwiftRustDifferentialTests.requiredThemeSlots where nextTheme[slot] == nil {
                    return false
                }
            }
            for winID in referencedWindows where nextWindows[winID] == nil {
                return false
            }
            for winID in touchedWindows {
                guard let content = nextWindows[winID] ?? nil else { continue }
                for row in content.rows where row.spans.contains(where: { $0.fontId != 0 && !nextFontIDs.contains($0.fontId) }) {
                    return false
                }
            }
            // The core judges the editor's windows, deltas and gutters (row splices, resident geometry, gutter overrides against the window); Swift has no implementation of them to judge with.
            if carriesEditor, coreCommitted == false { return false }
            nextWinChrome = nextWinChrome.filter { nextWindows[$0.key] != nil }

            // Commit atomically.
            hasCommitted = true
            generation = incomingGen
            frameSeq = incomingSeq
            lastInputSeq = inputSeq
            themeSlots = nextTheme
            windowBg = nextWindowBg
            registeredFontIDs = nextFontIDs
            windows = nextWindows
            windowChrome = nextWinChrome
            cursorAnimationEnabled = nextCursorAnim
            lineSpacingX100 = nextLineSpacing
            openSurfacesMask = nextMask
            committedSubagentPeekPane = nextPeekPane
            editorWide = nextEditorWide
            return true
        }

        /// The active window, given the focus owner. Swift no longer decodes `gui_focus_owner`, so the caller passes the core's committed owner and this checks only the window choice.
        func activeWindowID(focusOwner: MingaFocusOwner?) -> UInt16? {
            if let focusOwner,
               focusOwner.windowID <= UInt32(UInt16.max),
               focusOwner.windowID != 65_534 {
                let id = UInt16(focusOwner.windowID)
                if windows[id] != nil { return id }
            }
            let sortedIDs = windows.keys.sorted()
            if let active = sortedIDs.first(where: { $0 != 65_534 && windowChrome[$0]?.gutter?.isActive == true }) {
                return active
            }
            if let withGeom = sortedIDs.first(where: { $0 != 65_534 && windowChrome[$0]?.hasGeometry == true }) {
                return withGeom
            }
            return sortedIDs.first(where: { $0 != 65_534 })
        }

        private func setSurface(_ mask: inout UInt32, _ surface: MingaSurfaceKind, open: Bool) {
            if open {
                mask |= surface.bitMask
            } else {
                mask &= ~surface.bitMask
            }
        }
    }

    /// The slots of each `gui_theme` in a decodable packet, in wire order (`opcode, count, count × (slot, r, g, b)`), or nil when a command does not frame. Swift's decoder steps over the theme, which the shared Rust core commits.
    static func themeCommands(in data: Data) -> [[(UInt8, UInt32)]]? {
        var themes: [[(UInt8, UInt32)]] = []
        var offset = data.startIndex
        while offset < data.endIndex {
            guard let (_, size) = try? decodeCommand(data: data, offset: offset), size > 0 else { return nil }
            if data[offset] == OP_GUI_THEME {
                let count = Int(data[offset + 1])
                themes.append((0..<count).map { index in
                    let slot = offset + 2 + index * 4
                    return (data[slot], (UInt32(data[slot + 1]) << 16) | (UInt32(data[slot + 2]) << 8) | UInt32(data[slot + 3]))
                })
            }
            offset += size
        }
        return themes
    }

    /// Whether each `gui_agent_chat` in a decodable packet shows the chat, in wire order, or nil when a command does not frame: a header section (0x01) whose first byte is not 0, the last header winning. Swift's decoder steps over the chat, which the shared Rust core commits.
    static func agentChatVisibility(in data: Data) -> [Bool]? {
        var chats: [Bool] = []
        var offset = data.startIndex
        while offset < data.endIndex {
            guard let (_, size) = try? decodeCommand(data: data, offset: offset), size > 0 else { return nil }
            if data[offset] == OP_GUI_AGENT_CHAT {
                var visible = false
                var section = offset + 2
                for _ in 0..<Int(data[offset + 1]) {
                    let length = Int(data[section + 1]) << 8 | Int(data[section + 2])
                    if data[section] == 0x01, length >= 2 { visible = data[section + 3] != 0 }
                    section += 3 + length
                }
                chats.append(visible)
            }
            offset += size
        }
        return chats
    }

    /// A subagent peek command as the reference reads it from the bytes.
    enum PeekCommand: Equatable {
        /// `gui_subagent_peek`: whether it opens the peek (a step or a pane) and whether it carries a pane.
        case peek(open: Bool, pane: Bool)
        /// `gui_subagent_peek_transcript`.
        case childTranscript
    }

    /// The subagent peek commands in a decodable packet, in wire order, or nil when a command does not frame. A `gui_subagent_peek` is read up to its pane count: `len:u32, parent:u16, step_count:u16, step_count × (entry:u32, token, label, report: string16), pane_count:u8`.
    static func subagentPeekCommands(in data: Data) -> [PeekCommand]? {
        var commands: [PeekCommand] = []
        var offset = data.startIndex
        func u16(_ at: Int) -> Int { Int(data[at]) << 8 | Int(data[at + 1]) }
        while offset < data.endIndex {
            guard let (_, size) = try? decodeCommand(data: data, offset: offset), size > 0 else { return nil }
            switch data[offset] {
            case OP_GUI_SUBAGENT_PEEK:
                let steps = u16(offset + 7)
                var cursor = offset + 9
                for _ in 0..<steps {
                    cursor += 4
                    for _ in 0..<3 { cursor += 2 + u16(cursor) }
                }
                guard cursor < offset + size else { return nil }
                let panes = Int(data[cursor])
                commands.append(.peek(open: steps > 0 || panes > 0, pane: panes > 0))
            case OP_GUI_SUBAGENT_PEEK_TRANSCRIPT:
                commands.append(.childTranscript)
            default:
                break
            }
            offset += size
        }
        return commands
    }

    // MARK: - Parity assertion helper

    private static func assertDifferentialParity(
        swift: SwiftReferenceState,
        rust: borrowing MingaCoreSession,
        context: String
    ) throws {
        // 1. Frame identity
        if swift.hasCommitted {
            let maybeRustID = rust.frameIdentity
            let rustID = try #require(maybeRustID, "\(context): missing Rust frame identity")
            #expect(rustID.generation == swift.generation, "\(context): generation")
            #expect(rustID.frameSeq == swift.frameSeq, "\(context): frameSeq")
        } else {
            let maybeRustID = rust.frameIdentity
            #expect(maybeRustID == nil, "\(context): unexpected Rust frame identity")
        }

        // 2. Theme summary
        let theme = rust.themeSummary
        #expect(theme.hasTheme == !swift.themeSlots.isEmpty, "\(context): hasTheme")
        if theme.hasTheme {
            #expect(theme.editorBg == (swift.themeSlots[GUI_COLOR_EDITOR_BG] ?? 0), "\(context): editorBg")
            #expect(theme.editorFg == (swift.themeSlots[GUI_COLOR_EDITOR_FG] ?? 0), "\(context): editorFg")
            #expect(theme.accent == (swift.themeSlots[GUI_COLOR_ACCENT] ?? 0), "\(context): accent")
            #expect(theme.selectionBg == (swift.themeSlots[GUI_COLOR_SELECTION_BG] ?? 0), "\(context): selectionBg")
            #expect(theme.gutterFg == (swift.themeSlots[GUI_COLOR_GUTTER_FG] ?? 0), "\(context): gutterFg")
            #expect(theme.gutterCurrentFg == (swift.themeSlots[GUI_COLOR_GUTTER_CURRENT_FG] ?? 0), "\(context): gutterCurrentFg")
        }
        #expect(theme.windowBg == swift.windowBg, "\(context): windowBg")

        // 3. Windows, rows, and spans
        let rustWindows = rust.windows()
        let swiftIDs = swift.windows.keys.sorted()
        #expect(rustWindows.map(\.windowID) == swiftIDs, "\(context): window IDs")
        let chromeSnapshot = rust.chromeSnapshot()
        let swiftActiveID = swift.activeWindowID(focusOwner: chromeSnapshot.focusOwner)

        for rustWin in rustWindows {
            let knownWin = try #require(swift.windows[rustWin.windowID], "\(context): missing Swift window \(rustWin.windowID)")
            #expect(rustWin.active == (swiftActiveID == rustWin.windowID), "\(context): window \(rustWin.windowID) active")
            // After a delta only the core holds the window's content; its rows are compared while the reference still holds the window it decoded.
            if let swiftWin = knownWin {
            if let geom = rustWin.geometry, let swiftGeom = swiftWin.paneGeometry {
                #expect(geom.contentRect.row == swiftGeom.contentRect.row, "\(context): contentRow")
                #expect(geom.contentRect.col == swiftGeom.contentRect.col, "\(context): contentCol")
                #expect(geom.contentRect.height == swiftGeom.contentRect.height, "\(context): contentHeight")
                #expect(geom.contentRect.width == swiftGeom.contentRect.width, "\(context): contentWidth")
            } else {
                #expect((rustWin.geometry == nil) == (swiftWin.paneGeometry == nil), "\(context): geometry presence")
            }
            #expect(rustWin.rowCount == swiftWin.rows.count, "\(context): window \(rustWin.windowID) rowCount")

            for rowIndex in 0..<rustWin.rowCount {
                let swiftRow = try #require(swiftWin.rows.indices.contains(rowIndex) ? swiftWin.rows[rowIndex] : nil, "\(context): Swift row \(rowIndex)")
                let zeroCopyMatches = rust.withWindowRow(windowID: rustWin.windowID, rowIndex: rowIndex) { view, bytes in
                    view.rowID == swiftRow.rowId
                        && view.bufLine == swiftRow.bufLine
                        && bytes.elementsEqual(swiftRow.text.utf8)
                }
                if zeroCopyMatches != true {
                    Issue.record("\(context): window \(rustWin.windowID) row \(rowIndex) parity mismatch")
                }

                let rustSpans = rust.rowSpans(windowID: rustWin.windowID, rowIndex: rowIndex)
                if rustSpans.count != swiftRow.spans.count {
                    Issue.record("\(context): row \(rowIndex) span count mismatch (\(rustSpans.count) vs \(swiftRow.spans.count))")
                } else {
                    for spanIdx in 0..<rustSpans.count {
                        let rSpan = rustSpans[spanIdx]
                        let sSpan = swiftRow.spans[spanIdx]
                        if rSpan.startCol != sSpan.startCol
                            || rSpan.endCol != sSpan.endCol
                            || rSpan.fg != sSpan.fg
                            || rSpan.bg != sSpan.bg
                            || rSpan.attrs != sSpan.attrs
                            || rSpan.fontWeight != sSpan.fontWeight
                            || rSpan.fontID != sSpan.fontId {
                            Issue.record("\(context): row \(rowIndex) span \(spanIdx) mismatch")
                            break
                        }
                    }
                }
            }
            }

            // 5. Per-window chrome
            let rustWinChrome = rust.windowChrome(id: rustWin.windowID)
            let swiftWinChrome = swift.windowChrome[rustWin.windowID]
            if let rwc = rustWinChrome {
                let swc = swiftWinChrome ?? SwiftWindowChromeState()
                #expect(rwc.hasGutter == (swc.gutter != nil), "\(context): hasGutter")
                if let g = swc.gutter {
                    #expect(rwc.gutterActive == g.isActive, "\(context): gutterActive")
                    #expect(rwc.lineNumberWidth == UInt16(g.lineNumberWidth), "\(context): lineNumberWidth")
                    #expect(rwc.signColWidth == UInt16(g.signColWidth), "\(context): signColWidth")
                    #expect(rwc.lineNumberStyle == g.lineNumberStyle.rawValue, "\(context): lineNumberStyle")
                    if let cursorLine = rwc.cursorLine {
                        #expect(cursorLine == g.cursorLine, "\(context): cursorLine")
                    }
                    let expectedEntryCount: Int
                    if let overrides = g.entries.residentOverrides {
                        expectedEntryCount = overrides.count
                    } else {
                        expectedEntryCount = Set((0..<g.entries.count).map { g.entries[$0].bufLine }).count
                    }
                    #expect(rwc.gutterEntryCount == expectedEntryCount, "\(context): gutterEntryCount")
                    #expect(rwc.hasAuthorship == (chromeSnapshot.authorship(windowID: rustWin.windowID) != nil), "\(context): hasAuthorship")
                }
                #expect(rwc.hasIndentGuides == swc.hasIndentGuides, "\(context): hasIndentGuides")
                #expect(rwc.presentationID == swc.presentationID, "\(context): presentationID")
            }
        }

        // 6. The editor snapshot the renderer reads holds the same panes.
        Self.assertEditorSnapshotParity(swift: swift, snapshot: rust.editorSnapshot(), chrome: chromeSnapshot, context: context)

        // 4. Chrome summary
        let chrome = rust.chromeSummary
        // The snapshot the shell reads and the session's own summary describe the same committed owner.
        #expect(chromeSnapshot.focusOwner == chrome.focusOwner, "\(context): snapshot focus owner")
        // Swift no longer decodes which-key, the minibuffer, the picker, the act menu, the tasks drawer, the agent queue, agent help, task review, completion, hover, signature help, the float popup, the file tree, the sidebar host, the list drawers, notifications, the edit timeline, the project home or the extension overlays and panels, so their bits come from what the snapshot the shell reads holds.
        var expectedMask = swift.openSurfacesMask
        for (surface, open) in [
            (MingaSurfaceKind.whichKey, chromeSnapshot.whichKey != nil),
            (.minibuffer, chromeSnapshot.minibuffer != nil),
            (.picker, chromeSnapshot.picker != nil),
            (.actMenu, chromeSnapshot.actMenu != nil),
            (.tasksDrawer, chromeSnapshot.tasksDrawer != nil),
            (.agentQueue, chromeSnapshot.agentQueue != nil),
            (.agentHelp, chromeSnapshot.agentHelp != nil),
            (.taskReview, chromeSnapshot.taskReview != nil),
            (.completion, chromeSnapshot.completion != nil),
            (.hover, chromeSnapshot.hover != nil),
            (.signatureHelp, chromeSnapshot.signatureHelp != nil),
            (.floatPopup, chromeSnapshot.floatPopup != nil),
            (.fileTree, (chromeSnapshot.fileTree?.treeState ?? 0) != 0),
            (.sidebar, chromeSnapshot.sidebars?.sidebars.contains { $0.flags & 0x01 != 0 && $0.semanticKind != "file_tree" } ?? false),
            (.diagnosticsDrawer, (chromeSnapshot.diagnosticsDrawer?.offer ?? 0) != 0),
            (.quickfixDrawer, (chromeSnapshot.quickfixDrawer?.offer ?? 0) != 0),
            (.outputDrawer, chromeSnapshot.outputDrawer != nil),
            (.installOutputDrawer, chromeSnapshot.installOutputDrawer != nil),
            (.notifications, !(chromeSnapshot.notifications ?? []).isEmpty),
            (.editTimeline, chromeSnapshot.editTimeline?.visible ?? false),
            (.emptyState, chromeSnapshot.emptyState != nil),
            (.extension, !(chromeSnapshot.extensionOverlay ?? []).isEmpty || !(chromeSnapshot.extensionPanels ?? []).isEmpty),
        ] {
            expectedMask = open ? expectedMask | surface.bitMask : expectedMask & ~surface.bitMask
        }
        #expect(chrome.openSurfacesMask == expectedMask, "\(context): openSurfacesMask")
        // Swift no longer decodes the status bar, so the count the session reports is checked against the needs-you section (0x14) of the snapshot the shell reads.
        #expect(chrome.needsYouCount == (chromeSnapshot.statusBar?.needsYouCount ?? 0), "\(context): needsYouCount")
        #expect(chrome.lineSpacingX100 == swift.lineSpacingX100, "\(context): lineSpacingX100")
        #expect(chrome.cursorAnimationEnabled == swift.cursorAnimationEnabled, "\(context): cursorAnimationEnabled")
        #expect(chrome.lastInputSeq == swift.lastInputSeq, "\(context): lastInputSeq")
    }

    // MARK: - Editor snapshot parity

    /// Every per-window fact the editor pane draws, read from the immutable editor snapshot, against what Swift's retired window decoding committed for the same bytes.
    private static func assertEditorSnapshotParity(
        swift: SwiftReferenceState,
        snapshot: MingaEditorSnapshot,
        chrome: MingaChromeSnapshot,
        context: String
    ) {
        #expect(snapshot.windowIDs == swift.windows.keys.sorted(), "\(context): snapshot window IDs")
        #expect(snapshot.activeWindowID == swift.activeWindowID(focusOwner: chrome.focusOwner), "\(context): snapshot active window")
        for (id, known) in swift.windows {
            let label = "\(context): snapshot window \(id)"
            guard let window = snapshot.window(id: id) else {
                Issue.record("\(label) missing")
                continue
            }
            let swiftChrome = swift.windowChrome[id] ?? SwiftWindowChromeState()
            Self.assertSnapshotChromeParity(swiftChrome: swiftChrome, snapshot: snapshot, id: id, label: label)
            // After a delta only the core holds the window's rows and overlays; they are compared while the reference holds the window it decoded.
            guard let content = known else { continue }
            #expect(window.contentEpoch == content.contentEpoch, "\(label) contentEpoch")
            #expect(window.cursorVisible == content.cursorVisible, "\(label) cursorVisible")
            #expect(window.cursorRow == content.cursorRow && window.cursorCol == content.cursorCol, "\(label) cursor")
            #expect(window.cursorShape == content.cursorShape.rawValue, "\(label) cursorShape")
            #expect(window.scrollLeft == content.scrollLeft, "\(label) scrollLeft")
            #expect(window.rowCount == content.rows.count, "\(label) rowCount")

            for index in 0..<window.rowCount {
                guard content.rows.indices.contains(index) else {
                    Issue.record("\(label) Swift row \(index)")
                    break
                }
                let row = content.rows[index]
                let same = snapshot.withRow(windowID: id, index: index) { view, bytes in
                    view.rowID == row.rowId && view.bufLine == row.bufLine && view.contentHash == row.contentHash
                        && view.rowType == row.rowType.rawValue && bytes.elementsEqual(row.text.utf8)
                }
                if same != true { Issue.record("\(label) row \(index)") }
                let spans = snapshot.rowSpans(windowID: id, index: index).map { [$0.startCol, $0.endCol, UInt16($0.attrs), UInt16($0.fontWeight), UInt16($0.fontID)] + [$0.fg, $0.bg].map { UInt16($0 & 0xFFFF) } }
                let swiftSpans = row.spans.map { [$0.startCol, $0.endCol, UInt16($0.attrs), UInt16($0.fontWeight), UInt16($0.fontId)] + [$0.fg, $0.bg].map { UInt16($0 & 0xFFFF) } }
                if spans != swiftSpans { Issue.record("\(label) row \(index) spans") }
                let objects = snapshot.inlineObjects(windowID: id, index: index)
                let sameObjects = objects.count == row.inlineObjects.count && zip(objects, row.inlineObjects).allSatisfy {
                    $0.startCol == $1.startCol && $0.endCol == $1.endCol && $0.kind == $1.kind.rawValue
                        && $0.objectID == $1.objectId && $0.label == $1.label && $0.accessibilityLabel == $1.accessibilityLabel
                }
                if !sameObjects { Issue.record("\(label) row \(index) inline objects") }
            }

            #expect(window.selection.map { [UInt16($0.type), $0.startRow, $0.startCol, $0.endRow, $0.endCol] }
                == content.selection.map { [UInt16($0.type.rawValue), $0.startRow, $0.startCol, $0.endRow, $0.endCol] }, "\(label) selection")
            #expect(snapshot.searchMatches(windowID: id).map { [$0.startRow, $0.startCol, $0.endCol, UInt16($0.kind)] }
                == content.searchMatches.map { [$0.row, $0.startCol, $0.endCol, $0.isCurrent ? 1 : 0] }, "\(label) search matches")
            #expect(snapshot.diagnostics(windowID: id).map { [$0.startRow, $0.startCol, $0.endRow, $0.endCol, UInt16($0.kind)] }
                == content.diagnosticUnderlines.map { [$0.startRow, $0.startCol, $0.endRow, $0.endCol, UInt16($0.severity.rawValue)] }, "\(label) diagnostics")
            #expect(snapshot.documentHighlights(windowID: id).map { [$0.startRow, $0.startCol, $0.endRow, $0.endCol, UInt16($0.kind)] }
                == content.documentHighlights.map { [$0.startRow, $0.startCol, $0.endRow, $0.endCol, UInt16($0.kind.rawValue)] }, "\(label) document highlights")
            #expect(snapshot.annotations(windowID: id).map { "\($0.row) \($0.kind) \($0.fg) \($0.bg) \($0.text)" }
                == content.lineAnnotations.map { "\($0.row) \($0.kind.rawValue) \($0.fg) \($0.bg) \($0.text)" }, "\(label) annotations")
            #expect(window.cursorline.map { "\($0.row) \($0.rgb)" } == content.cursorline.map { "\($0.row) \($0.bg)" }, "\(label) cursorline")
            #expect(snapshot.hiddenRanges(windowID: id).map { Int($0.startRow)..<Int($0.startRow + $0.rowCount) } == content.hiddenRows.storeRanges, "\(label) hidden rows")
            // A whole window moves no line.
            #expect(snapshot.sourceLineShifts(windowID: id).isEmpty, "\(label) source line shifts")

            let geometry = snapshot.geometry(windowID: id)
            #expect((geometry == nil) == (content.paneGeometry == nil), "\(label) geometry presence")
            if let geometry, let pane = content.paneGeometry {
                let rects = [geometry.totalRect, geometry.contentRect, geometry.textRect, geometry.gutterRect, geometry.clipRect].map { [$0.row, $0.col, $0.width, $0.height] }
                let swiftRects = [pane.totalRect, pane.contentRect, pane.textRect, pane.gutterRect, pane.clipRect].map { [$0.row, $0.col, $0.width, $0.height] }
                #expect(rects == swiftRects, "\(label) geometry rects")
                #expect(geometry.viewportTop == pane.viewport.top && geometry.viewportLeft == pane.viewport.left
                    && geometry.viewportRows == pane.viewport.rows && geometry.viewportCols == pane.viewport.cols
                    && geometry.viewportTotalLines == pane.viewport.totalLines
                    && geometry.viewportVisualRowOffset == pane.viewport.visualRowOffset
                    && geometry.viewportTotalVisualRows == pane.viewport.totalVisualRows, "\(label) viewport")
                #expect(geometry.lineNumberWidth == pane.gutterMetrics.lineNumberWidth && geometry.signColWidth == pane.gutterMetrics.signColWidth, "\(label) gutter metrics")
                #expect(geometry.hitRegions.count == pane.hitRegions.count, "\(label) hit regions")
            }

            let scroll = snapshot.scrollPresentation(windowID: id)
            #expect((scroll == nil) == (content.scrollPresentation == nil), "\(label) scroll presentation presence")
            if let scroll, let presentation = content.scrollPresentation {
                #expect([scroll.flags & 0x01 != 0, scroll.flags & 0x02 != 0, scroll.flags & 0x04 != 0]
                    == [presentation.resetRequired, presentation.isWrapped, presentation.canPanHorizontally], "\(label) scroll flags")
                let coreFields: [UInt32] = [
                    scroll.anchorTop, UInt32(scroll.anchorLeft), UInt32(scroll.anchorVisualRowOffset),
                    scroll.visibleStartLine, scroll.visibleEndLine, scroll.overscanStartLine, scroll.overscanEndLine,
                    scroll.contentEpoch, scroll.layoutGeneration, scroll.scrollSeq, scroll.horizontalPanAck,
                    UInt32(scroll.horizontalPanLimit), scroll.scrollAck, scroll.foldGeneration,
                ]
                let swiftFields: [UInt32] = [
                    presentation.anchorTop, UInt32(presentation.anchorLeft), UInt32(presentation.anchorVisualRowOffset),
                    presentation.visibleStartLine, presentation.visibleEndLine, presentation.overscanStartLine, presentation.overscanEndLine,
                    presentation.contentEpoch, presentation.layoutGeneration, presentation.scrollSeq, presentation.horizontalPanAck,
                    UInt32(presentation.horizontalPanLimit), presentation.scrollAck, presentation.foldGeneration,
                ]
                #expect(coreFields == swiftFields, "\(label) scroll presentation")
                #expect(scroll.authoritativeScrollSeq == presentation.authoritativeScrollSeq, "\(label) authoritative scroll seq")
                #expect(scroll.bufferSequence == presentation.bufferSequence, "\(label) buffer sequence")
            }

            // Task cursors: primary first, then the extra list, in both.
            let pane = snapshot.paneChrome(windowID: id)
            #expect((pane?.taskCursors ?? []).map { "\($0.rowID) \($0.column) \($0.labelColumn) \($0.title) \($0.label)" }
                == content.mingaCursors.map { "\($0.rowID) \($0.column) \($0.labelColumn) \($0.title) \($0.label)" }, "\(label) task cursors")
            #expect((pane?.taskCursors ?? []).map(\.target) == content.mingaCursors.map { Data($0.target.utf8) }, "\(label) task cursor targets")
        }

        // Editor-wide facts. Divergence (documented): Swift's frame state keeps the gutter separator colour across a keyframe and the core drops it with the keyframe; the reference follows Swift's committed metadata, which resets the separator column on a keyframe, so both are compared as "since the last keyframe".
        let editor = snapshot.editorChrome
        let held = SwiftEditorWideState(
            cursorShape: editor.cursorShape,
            gutterSeparator: editor.gutterSeparator.map { ($0.col, $0.rgb) },
            splitSeparators: editor.splitSeparators.map { ($0.rgb, $0.verticals.map { [$0.col, $0.startRow, $0.endRow] }, $0.horizontals.map { [$0.row, $0.col, $0.width] }) },
            presentationTarget: editor.presentationTarget.map {
                PresentationTarget(token: $0.token, windowID: $0.windowID, applicationRevision: $0.revision, focusRequired: $0.focusRequired)
            }
        )
        if swift.hasCommitted {
            #expect(held == swift.editorWide, "\(context): editor-wide facts")
        }
    }

    /// The window's gutter, indent guides, text presentation and accessibility, which the reference follows through deltas too.
    private static func assertSnapshotChromeParity(swiftChrome: SwiftWindowChromeState, snapshot: MingaEditorSnapshot, id: UInt16, label: String) {
        let gutter = snapshot.gutter(windowID: id)
        #expect((gutter == nil) == (swiftChrome.gutter == nil), "\(label) gutter presence")
        if let gutter, let swiftGutter = swiftChrome.gutter {
            #expect(gutter.isActive == swiftGutter.isActive, "\(label) gutter active")
            #expect(gutter.lineNumberWidth == UInt16(swiftGutter.lineNumberWidth) && gutter.signColWidth == UInt16(swiftGutter.signColWidth), "\(label) gutter widths")
            #expect(gutter.lineNumberStyle == swiftGutter.lineNumberStyle.rawValue, "\(label) gutter style")
            #expect(gutter.hasAuthorship == (snapshot.authorship(windowID: id) != nil), "\(label) gutter authorship")
            if let overrides = swiftGutter.entries.residentOverrides {
                for entry in overrides {
                    #expect(snapshot.gutterEntry(windowID: id, line: entry.bufLine)?.signText == entry.signText, "\(label) gutter override \(entry.bufLine)")
                }
            }
        }
        if let gutter, let swiftGutter = swiftChrome.gutter {
            // The cursor diagnostic is display text: one that is not UTF-8 reads with U+FFFD from the core (documented), so only valid text is compared byte for byte.
            if !(gutter.cursorDiagnostic ?? "").contains("\u{FFFD}") {
                #expect(gutter.cursorDiagnostic == swiftGutter.cursorDiagnostic, "\(label) gutter cursor diagnostic")
            }
            #expect(gutter.overviewRevision == swiftGutter.diagnosticOverview?.revision, "\(label) gutter overview revision")
            #expect(snapshot.overviewMarks(windowID: id).map { "\($0.line) \($0.severity)" }
                == (swiftGutter.diagnosticOverview?.marks ?? []).map { "\($0.line) \($0.severity.rawValue)" }, "\(label) gutter overview marks")
            // Swift keys review marks by row id; the core keeps them in the order sent (documented), so they are compared as the same map.
            let reviewMarks = Dictionary(snapshot.reviewMarks(windowID: id).map { ($0.rowID, $0.kind) }, uniquingKeysWith: { _, last in last })
            #expect(reviewMarks == swiftGutter.reviewMarks.mapValues(\.rawValue), "\(label) gutter review marks")
        }
        #expect((snapshot.indentGuides(windowID: id) != nil) == swiftChrome.hasIndentGuides, "\(label) indent guides")
        let pane = snapshot.paneChrome(windowID: id)
        #expect(pane?.presentationID == swiftChrome.presentationID, "\(label) presentation id")

        // Accessibility: the core holds no section as nil, Swift as empty defaults. A label that is not UTF-8 reads with U+FFFD from the core (documented), so only valid labels are compared.
        let accessibility = pane?.accessibility
        if !(accessibility?.label ?? "").contains("\u{FFFD}") {
            #expect((accessibility?.label ?? "") == swiftChrome.accessibilityLabel, "\(label) accessibility label")
        }
        #expect((accessibility?.ranges ?? []).map { [UInt32($0.row), $0.startUTF16, $0.endUTF16] }
            == swiftChrome.accessibilityRanges.map { [UInt32($0.row), $0.startUTF16, $0.endUTF16] }, "\(label) accessibility ranges")
        #expect((pane?.accessibilityGeneration ?? 0) == swiftChrome.accessibilityGeneration, "\(label) accessibility generation")
        #expect(pane?.accessibleCursor.map { "\($0.row) \($0.utf16)" } == swiftChrome.accessibilityCursor.map { "\($0.row) \($0.utf16)" }, "\(label) accessible cursor")
    }

    // MARK: - Suite 1: Full Conformance Corpus Differential Replay

    @Test("Suite 1: conformance corpus differential replay", arguments: ["focus", "recovery", "pixels", "store"])
    func fullConformanceCorpusDifferentialReplay(category: String) throws {
        let files = try Self.discoverCorpusFiles(category: category)
        #expect(!files.isEmpty)

        let decoder = JSONDecoder()
        var replayedSteps = 0
        var focusTargetsChecked = 0

        for fileURL in files {
            let transcript = try Self.loadTranscript(fileURL, decoder: decoder)
            let name = fileURL.deletingPathExtension().lastPathComponent

            var swift = SwiftReferenceState()
            var rust = MingaCoreSession()

            for (stepIdx, step) in transcript.steps.enumerated() {
                let kind = step.kind ?? ""
                if step.resetFrontend == true {
                    swift = SwiftReferenceState()
                    rust = MingaCoreSession()
                }

                switch kind {
                case "framed":
                    let payload = try #require(step.payloadBase64)
                    let stepLabel = "\(name)#\(stepIdx)"

                    let rustStatus = rust.feedData(Self.packet4(payload))
                    let swiftCommitted = swift.applyFramedPacket(payload, coreCommitted: rustStatus.framesCommitted == 1)
                    #expect(rustStatus.ok, "\(stepLabel): stream framing ok")
                    if swiftCommitted {
                        #expect(rustStatus.framesCommitted == 1, "\(stepLabel): expected Rust commit")
                    } else {
                        #expect(rustStatus.framesCommitted == 0, "\(stepLabel): expected Rust non-commit")
                    }

                    for cmdBytes in step.afterCommandsBase64 ?? [] {
                        try swift.applyOutOfBand(data: cmdBytes)
                        let oobStatus = rust.feedData(Self.packet4(cmdBytes))
                        #expect(oobStatus.ok, "\(stepLabel) after_cmd")
                    }

                    // The snapshot's focus owner is exactly the one the BEAM derived for this step.
                    if let target = step.expect?.focusTarget {
                        let expected = try #require(target.owner, "\(stepLabel): unknown focus target name")
                        #expect(rust.chromeSnapshot().focusOwner == expected, "\(stepLabel): snapshot focus owner")
                        focusTargetsChecked += 1
                    }

                    try Self.assertDifferentialParity(swift: swift, rust: rust, context: stepLabel)
                    replayedSteps += 1

                case "frame":
                    let barePayload = try #require(step.payloadBase64)
                    let stepLabel = "\(name)#\(stepIdx)"

                    let payloadToSend: Data
                    let isFullFrame = barePayload.first == OP_BEGIN_FRAME
                    if isFullFrame {
                        payloadToSend = barePayload
                    } else {
                        let nextGen: UInt32 = swift.hasCommitted ? swift.generation : 1
                        let nextSeq: UInt32 = swift.hasCommitted ? swift.frameSeq + 1 : 1
                        let baseSeq: UInt32 = swift.hasCommitted ? swift.frameSeq : 0

                        var wrapped = Self.beginFrameCmd(frameSeq: nextSeq, baseFrameSeq: baseSeq, generation: nextGen)
                        if baseSeq == 0 {
                            wrapped.append(Self.fullThemeCmd())
                        }
                        wrapped.append(barePayload)

                        // Bare `residentWrapped` store steps have no transaction-paired `0xA9`; synthesize matching hydration.
                        if barePayload.first == OP_GUI_WINDOW_CONTENT,
                           let decodedBare = try? decodeFrame(from: barePayload, includeCoreShellEffects: true),
                           let contentCmd = decodedBare.commands.first?.command,
                           case .guiWindowContent(let content) = contentCmd,
                           content.rowStoreMode == .residentWrapped {
                            wrapped.append(Self.residentSemanticsHydrationCmd(for: content))
                        }
                        wrapped.append(Self.commitFrameCmd(frameSeq: nextSeq, inputSeq: 0))
                        payloadToSend = wrapped
                    }

                    let rustStatus = rust.feedData(Self.packet4(payloadToSend))
                    let swiftCommitted = swift.applyFramedPacket(payloadToSend, coreCommitted: rustStatus.framesCommitted == 1)
                    #expect(rustStatus.ok, "\(stepLabel): stream framing ok")
                    #expect((rustStatus.framesCommitted == 1) == swiftCommitted, "\(stepLabel): commit agreement")

                    // The corpus says which bare window steps the store refuses; the core is judged against it.
                    let expectsRefusal = (step.expect?.storeRejected == true) || (step.expect?.storePresent == false)
                    if !isFullFrame {
                        #expect((rustStatus.framesCommitted == 1) == !expectsRefusal, "\(stepLabel): corpus expectation")
                    }

                    try Self.assertDifferentialParity(swift: swift, rust: rust, context: stepLabel)
                    replayedSteps += 1

                default:
                    continue
                }
            }
        }

        #expect(replayedSteps > 0)
        if category == "focus" {
            #expect(focusTargetsChecked > 0, "the focus corpus names BEAM focus targets")
        }
    }

    // MARK: - Suite 2: Chrome Surface Lifecycle Parity

    private static func guiExtensionOverlayCmd(entries: [(ext: String, oid: String, content: String)]) -> Data {
        var body = Data([UInt8(entries.count)])
        for entry in entries {
            appendString8(&body, entry.ext)
            appendString8(&body, entry.oid)
            appendU16(&body, 1) // window_id
            appendU16(&body, 0) // row
            appendU16(&body, 0) // col
            body.append(0) // shape
            body.append(contentsOf: [0xFF, 0xFF, 0xFF, 0xFF]) // rgba
            appendString16(&body, entry.content)
        }
        return len16Command(OP_GUI_EXTENSION_OVERLAY, body)
    }

    private static func guiExtensionPanelCmd(panels: [(ext: String, id: String, title: String)]) -> Data {
        var body = Data([UInt8(panels.count)])
        for panel in panels {
            appendString8(&body, panel.ext)
            appendString8(&body, panel.id)
            appendString8(&body, panel.title)
            body.append(contentsOf: [0, 0, 30, 1]) // pos, size_type, size_val, visible
            body.append(0) // block_count = 0
        }
        return len16Command(OP_GUI_EXTENSION_PANEL, body)
    }

    private static func guiStatusBarNeedsYouCmd(needsYouCount: UInt16) -> Data {
        var nyBody = Data()
        appendU16(&nyBody, needsYouCount)
        var out = Data([OP_GUI_STATUS_BAR, 1, 0x14])
        appendU16(&out, UInt16(nyBody.count))
        out.append(nyBody)
        return out
    }

    private static func guiLineSpacingCmd(_ spacingX100: UInt16) -> Data {
        var body = Data()
        appendU16(&body, spacingX100)
        return len16Command(OP_GUI_LINE_SPACING, body)
    }

    private static func guiCursorAnimationCmd(_ enabled: Bool) -> Data {
        len16Command(OP_GUI_CURSOR_ANIMATION, Data([enabled ? 1 : 0]))
    }

    private static func guiFocusOwnerCmd(responder: UInt8, surface: UInt8, windowID: UInt32, generation: UInt32) -> Data {
        var body = Data([responder, surface])
        appendU32(&body, windowID)
        appendU32(&body, generation)
        return len16Command(OP_GUI_FOCUS_OWNER, body)
    }

    private static func guiIndentGuidesCmd(windowID: UInt16) -> Data {
        var body = Data()
        appendU16(&body, windowID)
        body.append(2) // tab_width
        appendU16(&body, 2) // active_guide_col
        body.append(1) // guide_count
        appendU16(&body, 2) // col 2
        return len16Command(OP_GUI_INDENT_GUIDES, body)
    }

    private static func guiWhichKeyPanelCmd(visible: Bool) -> Data {
        guard visible else {
            return len32Command(OP_GUI_WHICH_KEY_PANEL, Data([0]))
        }
        var body = Data([1])
        appendString16(&body, "SPC") // path
        body.append(0) // crumbs_count (u8)
        appendString16(&body, "") // count
        body.append(0) // count_tone
        body.append(0) // hints_count (u8)
        appendU16(&body, 0) // entries_count (u16)
        return len32Command(OP_GUI_WHICH_KEY_PANEL, body)
    }

    private static func guiMinibufferCmd(visible: Bool) -> Data {
        guard visible else {
            return Data([OP_GUI_MINIBUFFER, 0])
        }
        var out = Data([OP_GUI_MINIBUFFER, 1, 0]) // visible, mode=command
        appendU16(&out, 0) // cursor_pos
        appendString8(&out, ":") // prompt
        appendString16(&out, "w") // input
        appendString16(&out, "") // context
        appendU16(&out, 0) // selected_index
        appendU16(&out, 0) // candidate_count
        appendU16(&out, 0) // total_candidates
        appendU32(&out, 1) // generation
        return out
    }

    private static func guiHoverPopupCmd(visible: Bool) -> Data {
        guard visible else { return Data([OP_GUI_HOVER_POPUP, 0]) }
        var out = Data([OP_GUI_HOVER_POPUP, 1])
        appendU16(&out, 3) // anchor_row
        appendU16(&out, 4) // anchor_col
        out.append(0) // focused
        appendU16(&out, 0) // scroll_offset
        appendU16(&out, 0) // line_count
        return out
    }

    private static func guiFloatPopupCmd(visible: Bool) -> Data {
        guard visible else { return Data([OP_GUI_FLOAT_POPUP, 0]) }
        var out = Data([OP_GUI_FLOAT_POPUP, 1])
        appendU16(&out, 40)
        appendU16(&out, 10)
        appendString16(&out, "Info")
        appendU16(&out, 0) // line_count
        return out
    }

    private static func guiNotificationsCmd(active: Bool) -> Data {
        var body = Data([2]) // version 2
        if !active {
            appendU16(&body, 0)
        } else {
            appendU16(&body, 1)
            appendString16(&body, "n1")
            body.append(0) // level info
            body.append(0) // flags
            appendU64(&body, 100)
            appendU64(&body, 100)
            appendU32(&body, UInt32.max)
            appendString16(&body, "Saved")
            appendString16(&body, "Wrote file")
            appendString16(&body, "editor")
            appendU16(&body, 1) // repeat_count
            body.append(0) // actions
        }
        return len16Command(OP_GUI_NOTIFICATIONS, body)
    }

    private static func guiEditTimelineCmd(visible: Bool) -> Data {
        var body = Data([visible ? 1 : 0])
        appendU16(&body, 0) // viewing_index
        body.append(0) // entry_count
        body.append(0) // file_count
        if visible {
            appendU32(&body, 5) // generation
        }
        return len16Command(OP_GUI_EDIT_TIMELINE, body)
    }

    private static func guiEmptyStateCmd(visible: Bool) -> Data {
        guard visible else { return len16Command(OP_GUI_EMPTY_STATE, Data([0])) }
        var body = Data([2]) // version 2 = visible project home
        appendString16(&body, "minga")
        appendString16(&body, "/tmp/minga")
        appendString16(&body, "clean")
        appendString16(&body, "")
        appendString8(&body, "") // focused_id
        body.append(0) // section_count
        return len16Command(OP_GUI_EMPTY_STATE, body)
    }

    private static func guiSearchStateCmd(active: Bool) -> Data {
        var body = Data([active ? 1 : 0])
        appendU32(&body, active ? 3 : 0) // match_count
        appendU32(&body, active ? 1 : 0) // current_index
        body.append(0) // flags
        appendString16(&body, active ? "needle" : "")
        appendU32(&body, 11) // session_id
        appendU32(&body, 2) // ack_edit_seq
        body.append(0) // status
        return len16Command(OP_GUI_SEARCH_STATE, body)
    }

    @Test("Suite 2: chrome surface lifecycle and extension overlay vs panel parity")
    func chromeSurfaceLifecycleParity() throws {
        var swift = SwiftReferenceState()
        var rust = MingaCoreSession()

        func runFrame(seq: UInt32, base: UInt32, inputSeq: UInt32 = 0, _ commands: [Data]) throws {
            var frame = Self.beginFrameCmd(frameSeq: seq, baseFrameSeq: base, generation: 1)
            if base == 0 {
                frame.append(Self.fullThemeCmd())
            }
            for cmd in commands {
                frame.append(cmd)
            }
            frame.append(Self.commitFrameCmd(frameSeq: seq, inputSeq: inputSeq))
            let swiftOk = swift.applyFramedPacket(frame)
            #expect(swiftOk)
            let status = rust.feedData(Self.packet4(frame))
            #expect(status.ok && status.framesCommitted == 1)
            try Self.assertDifferentialParity(swift: swift, rust: rust, context: "chrome seq=\(seq)")
        }

        let winCmd = Self.windowContentCmd(windowID: 1, rows: [(100, 0, "let x = 1")])
        let gutterCmd = Self.guiGutterCmd(windowID: 1, resident: (epoch: 1, lineCount: 1, retainOverrides: 0))

        // Frame 1: open overlay + panel + all tracked chrome surfaces + metadata.
        try runFrame(seq: 1, base: 0, inputSeq: 12, [
            winCmd,
            gutterCmd,
            Self.guiIndentGuidesCmd(windowID: 1),
            Self.guiFocusOwnerCmd(responder: 0, surface: 0, windowID: 1, generation: 4),
            Self.guiLineSpacingCmd(135),
            Self.guiCursorAnimationCmd(false),
            Self.guiStatusBarNeedsYouCmd(needsYouCount: 3),
            Self.guiExtensionOverlayCmd(entries: [("extA", "ov1", "hint")]),
            Self.guiExtensionPanelCmd(panels: [("extB", "p1", "Panel")]),
            Self.guiWhichKeyPanelCmd(visible: true),
            Self.guiMinibufferCmd(visible: true),
            Self.guiHoverPopupCmd(visible: true),
            Self.guiFloatPopupCmd(visible: true),
            Self.guiNotificationsCmd(active: true),
            Self.guiEditTimelineCmd(visible: true),
            Self.guiEmptyStateCmd(visible: true),
            Self.guiSearchStateCmd(active: true),
        ])

        let chrome1 = rust.chromeSummary
        let winChrome1 = rust.windowChrome(id: 1)
        #expect(chrome1.isOpen(.extension))
        #expect(chrome1.isOpen(.whichKey))
        #expect(chrome1.isOpen(.minibuffer))
        #expect(chrome1.isOpen(.hover))
        #expect(chrome1.isOpen(.floatPopup))
        #expect(chrome1.isOpen(.notifications))
        #expect(chrome1.isOpen(.editTimeline))
        #expect(chrome1.isOpen(.emptyState))
        #expect(chrome1.needsYouCount == 3)
        #expect(chrome1.lineSpacingX100 == 135)
        #expect(chrome1.cursorAnimationEnabled == false)
        #expect(winChrome1?.hasIndentGuides == true)
        #expect(rust.chromeSnapshot().searchState == MingaSearchState(
            active: true, matchCount: 3, currentIndex: 1, flags: 0, query: Data("needle".utf8),
            sessionID: 11, acknowledgedEditSeq: 2, status: 0
        ))

        // Frame 2: close extension overlay while extension panel stays open -> .extension stays open.
        try runFrame(seq: 2, base: 1, inputSeq: 13, [
            Self.guiExtensionOverlayCmd(entries: []),
            Self.guiWhichKeyPanelCmd(visible: false),
            Self.guiHoverPopupCmd(visible: false),
        ])
        let chrome2 = rust.chromeSummary
        #expect(chrome2.isOpen(.extension))
        #expect(!chrome2.isOpen(.whichKey))
        #expect(!chrome2.isOpen(.hover))

        // Frame 3: close extension panel too -> .extension now closes, plus remaining surfaces close.
        try runFrame(seq: 3, base: 2, inputSeq: 14, [
            Self.guiExtensionPanelCmd(panels: []),
            Self.guiStatusBarNeedsYouCmd(needsYouCount: 0),
            Self.guiCursorAnimationCmd(true),
            Self.guiLineSpacingCmd(100),
            Self.guiMinibufferCmd(visible: false),
            Self.guiFloatPopupCmd(visible: false),
            Self.guiNotificationsCmd(active: false),
            Self.guiEditTimelineCmd(visible: false),
            Self.guiEmptyStateCmd(visible: false),
            Self.guiSearchStateCmd(active: false),
        ])
        let chrome3 = rust.chromeSummary
        #expect(!chrome3.isOpen(.extension))
        #expect(chrome3.openSurfacesMask == 0)
        #expect(chrome3.needsYouCount == 0)
        #expect(chrome3.cursorAnimationEnabled == true)
        #expect(chrome3.lineSpacingX100 == 100)
        #expect(rust.chromeSnapshot().searchState?.active == false)
    }

    // MARK: - Suite 3: Authorship from the chrome snapshot

    /// One region of the Suite 3 set, by role and first line, which name it uniquely there.
    private struct AuthoredRegionKey: Hashable {
        let role: UInt8
        let firstLine: UInt32
    }

    /// The strands Swift's own authorship model (`Wire.GutterAuthorship.region(at:pin:continuation:)`, retired with this snapshot) resolved for the Suite 3 sets, recorded before it was deleted.
    /// One row per source line 0 to 11; each cell is `(pin, continuation)` = (false, false), (false, true), (true, false), (true, true), written `role/firstLine/head/shared` or `-` for no strand.
    private static let recordedSnapshotStrands = [
        "- - - -",
        "2/1/0/0 2/1/0/0 2/1/0/0 2/1/0/0",
        "0/2/1/0 0/2/0/0 0/2/1/0 0/2/1/0",
        "0/2/0/1 0/2/0/1 0/2/1/1 0/2/1/1",
        "1/4/1/1 0/2/0/1 1/4/1/1 0/2/1/1",
        "0/2/0/1 0/2/0/1 0/2/1/1 0/2/1/1",
        "3/3/0/0 3/3/0/0 3/3/0/0 3/3/0/0",
        "3/3/0/0 3/3/0/0 3/3/0/0 3/3/0/0",
        "4/8/0/1 4/8/0/1 4/8/0/1 4/8/0/1",
        "4/8/0/1 4/8/0/1 4/8/0/1 4/8/0/1",
        "- - - -",
        "- - - -",
    ]

    private static let recordedPatchedStrands = [
        "- - - -",
        "- - - -",
        "0/2/1/0 0/2/0/0 0/2/1/0 0/2/1/0",
        "0/2/0/1 0/2/0/1 0/2/1/1 0/2/1/1",
        "1/4/1/1 0/2/0/1 1/4/1/1 0/2/1/1",
        "0/2/0/1 0/2/0/1 0/2/1/1 0/2/1/1",
        "3/3/0/0 3/3/0/0 3/3/0/0 3/3/0/0",
        "3/3/0/0 3/3/0/0 3/3/0/0 3/3/0/0",
        "4/8/0/1 4/8/0/1 4/8/0/1 4/8/0/1",
        "4/8/0/1 4/8/0/1 4/8/0/1 4/8/0/1",
        "4/10/0/1 4/10/0/1 4/10/0/1 4/10/0/1",
        "- - - -",
    ]

    @Test("Suite 3: authorship strands, labels and revision come from the chrome snapshot exactly as Swift's retired model resolved them")
    func authorshipSnapshotParity() throws {
        var rust = MingaCoreSession()

        let rows = (0..<12).map { (rowID: UInt64($0 + 1), bufLine: UInt32($0), text: "line \($0)") }
        let winCmd = Self.windowContentCmd(windowID: 1, contentEpoch: 9, resident: true, rows: rows)

        let pendingRegion: (UInt8, UInt64, UInt32, UInt32, UInt32) = (0, 42, 2, 0, 5)
        let deletionRegion: (UInt8, UInt64, UInt32, UInt32, UInt32) = (1, 43, 4, 0, 4)
        let keptRegion: (UInt8, UInt64, UInt32, UInt32, UInt32) = (2, 0, 1, 0, 3)
        let youRegion: (UInt8, UInt64, UInt32, UInt32, UInt32) = (3, 0, 3, 2, 7)
        let sharedRegion: (UInt8, UInt64, UInt32, UInt32, UInt32) = (4, 0, 8, 0, 9)
        let addedShared: (UInt8, UInt64, UInt32, UInt32, UInt32) = (4, 0, 10, 0, 10)
        var regions: [AuthoredRegionKey: (unit: UInt64, firstColumn: UInt32, lastLine: UInt32)] = [:]
        for region in [pendingRegion, deletionRegion, keptRegion, youRegion, sharedRegion, addedShared] {
            regions[AuthoredRegionKey(role: region.0, firstLine: region.2)] = (region.1, region.3, region.4)
        }

        func assertStrands(_ snapshot: MingaChromeSnapshot, _ recorded: [String], context: String) throws {
            let authorship = try #require(snapshot.authorship(windowID: 1), "\(context): authorship")
            for (line, row) in recorded.enumerated() {
                let cells = row.split(separator: " ")
                var index = 0
                for pin in [false, true] {
                    for continuation in [false, true] {
                        let mark = authorship.mark(line: UInt32(line), pin: pin, continuation: continuation)
                        let label = "\(context): line=\(line) pin=\(pin) cont=\(continuation)"
                        let cell = cells[index]
                        index += 1
                        guard cell != "-" else {
                            #expect(mark == nil, "\(label): unexpected strand")
                            continue
                        }
                        let fields = cell.split(separator: "/").map { UInt64($0)! }
                        let strand = try #require(mark, "\(label): missing strand")
                        let key = AuthoredRegionKey(role: UInt8(fields[0]), firstLine: UInt32(fields[1]))
                        let region = try #require(regions[key], "\(label): unknown region")
                        #expect(strand.role == key.role && strand.firstLine == key.firstLine, "\(label): region")
                        #expect(strand.unit == region.unit && strand.firstColumn == region.firstColumn && strand.lastLine == region.lastLine, "\(label): region fields")
                        #expect(strand.isHead == (fields[2] == 1), "\(label): head")
                        #expect(strand.sharedWithUser == (fields[3] == 1), "\(label): shared")
                    }
                }
            }
        }

        func commit(_ frame: Data, context: String) {
            let status = rust.feedData(Self.packet4(frame))
            #expect(status.ok && status.framesCommitted == 1, "\(context): commits")
            _ = rust.drainOutbound()
        }

        // Frame 1: a snapshot with every role, overlapping, and unit labels.
        commit(Self.beginFrameCmd(frameSeq: 1, baseFrameSeq: 0, generation: 1)
            + Self.fullThemeCmd()
            + winCmd
            + Self.guiGutterCmd(
                windowID: 1,
                resident: (epoch: 9, lineCount: 12, retainOverrides: 0),
                authorshipHeader: (kind: 0, base: 0, revision: 10),
                addedRegions: [pendingRegion, deletionRegion, keptRegion, youRegion, sharedRegion],
                labels: [(42, "Fix auth lookup"), (43, "Drop the cache ✓")]
            )
            + Self.commitFrameCmd(frameSeq: 1, inputSeq: 0), context: "snapshot")
        let first = rust.chromeSnapshot()
        try assertStrands(first, Self.recordedSnapshotStrands, context: "snapshot")
        let firstAuthorship = try #require(first.authorship(windowID: 1))
        #expect(firstAuthorship.revision == 10)
        #expect(!firstAuthorship.isEmpty)
        #expect(firstAuthorship.unitLabel(for: 42) == "Fix auth lookup")
        #expect(firstAuthorship.unitLabel(for: 43).map { Data($0.utf8) } == Data("Drop the cache ✓".utf8))
        #expect(firstAuthorship.unitLabel(for: 0) == nil && firstAuthorship.unitLabel(for: 99) == nil)
        #expect(first.authorship(windowID: 2) == nil)

        // Frame 2: a retain keeps the regions, labels and revision.
        commit(Self.beginFrameCmd(frameSeq: 2, baseFrameSeq: 1, generation: 1)
            + Self.guiGutterCmd(
                windowID: 1,
                resident: (epoch: 9, lineCount: 12, retainOverrides: 1),
                authorshipHeader: (kind: 1, base: 10, revision: 10)
            )
            + Self.commitFrameCmd(frameSeq: 2, inputSeq: 0), context: "retain")
        let retained = rust.chromeSnapshot()
        try assertStrands(retained, Self.recordedSnapshotStrands, context: "retain")
        #expect(retained.authorship(windowID: 1)?.unitLabel(for: 42) == "Fix auth lookup")

        // Frame 3: a patch adds a shared line, removes the kept region and clears the labels with an empty replacement.
        commit(Self.beginFrameCmd(frameSeq: 3, baseFrameSeq: 2, generation: 1)
            + Self.guiGutterCmd(
                windowID: 1,
                resident: (epoch: 9, lineCount: 12, retainOverrides: 1),
                authorshipHeader: (kind: 2, base: 10, revision: 11),
                addedRegions: [addedShared],
                removedRegions: [keptRegion],
                labels: []
            )
            + Self.commitFrameCmd(frameSeq: 3, inputSeq: 0), context: "patch")
        let patched = rust.chromeSnapshot()
        try assertStrands(patched, Self.recordedPatchedStrands, context: "patch")
        #expect(patched.authorship(windowID: 1)?.revision == 11)
        #expect(patched.authorship(windowID: 1)?.unitLabel(for: 42) == nil)
        // An earlier snapshot never changes under a later frame.
        try assertStrands(first, Self.recordedSnapshotStrands, context: "first snapshot after the patch")
        #expect(firstAuthorship.unitLabel(for: 42) == "Fix auth lookup")

        // Frames Swift's retired decoder refused: the core refuses each and keeps the committed set.
        let invalidGutters: [(label: String, gutter: Data)] = [
            ("unknown authorship kind=9", Self.guiGutterCmd(
                windowID: 1, resident: (epoch: 9, lineCount: 12, retainOverrides: 1),
                authorshipHeader: (kind: 9, base: 11, revision: 12))),
            ("snapshot with nonzero base", Self.guiGutterCmd(
                windowID: 1, resident: (epoch: 9, lineCount: 12, retainOverrides: 1),
                authorshipHeader: (kind: 0, base: 1, revision: 12))),
            ("snapshot with zero revision", Self.guiGutterCmd(
                windowID: 1, resident: (epoch: 9, lineCount: 12, retainOverrides: 1),
                authorshipHeader: (kind: 0, base: 0, revision: 0))),
            ("retain with revision != base", Self.guiGutterCmd(
                windowID: 1, resident: (epoch: 9, lineCount: 12, retainOverrides: 1),
                authorshipHeader: (kind: 1, base: 11, revision: 12))),
            ("patch with revision <= base", Self.guiGutterCmd(
                windowID: 1, resident: (epoch: 9, lineCount: 12, retainOverrides: 1),
                authorshipHeader: (kind: 2, base: 11, revision: 11))),
            ("region first > last", Self.guiGutterCmd(
                windowID: 1, resident: (epoch: 9, lineCount: 12, retainOverrides: 1),
                authorshipHeader: (kind: 2, base: 11, revision: 12), addedRegions: [(0, 99, 6, 0, 4)])),
            ("deletion first != last", Self.guiGutterCmd(
                windowID: 1, resident: (epoch: 9, lineCount: 12, retainOverrides: 1),
                authorshipHeader: (kind: 2, base: 11, revision: 12), addedRegions: [(1, 99, 4, 0, 5)])),
            ("non-pending with nonzero unit", Self.guiGutterCmd(
                windowID: 1, resident: (epoch: 9, lineCount: 12, retainOverrides: 1),
                authorshipHeader: (kind: 2, base: 11, revision: 12), addedRegions: [(2, 99, 1, 0, 1)])),
            ("pending with unit 0", Self.guiGutterCmd(
                windowID: 1, resident: (epoch: 9, lineCount: 12, retainOverrides: 1),
                authorshipHeader: (kind: 2, base: 11, revision: 12), addedRegions: [(0, 0, 1, 0, 1)])),
            ("region past the line count", Self.guiGutterCmd(
                windowID: 1, resident: (epoch: 9, lineCount: 12, retainOverrides: 1),
                authorshipHeader: (kind: 2, base: 11, revision: 12), addedRegions: [(3, 0, 11, 0, 12)])),
            ("label for unit 0", Self.guiGutterCmd(
                windowID: 1, resident: (epoch: 9, lineCount: 12, retainOverrides: 1),
                authorshipHeader: (kind: 2, base: 11, revision: 12), labels: [(0, "none")])),
            ("empty label", Self.guiGutterCmd(
                windowID: 1, resident: (epoch: 9, lineCount: 12, retainOverrides: 1),
                authorshipHeader: (kind: 2, base: 11, revision: 12), labels: [(42, "")])),
            ("duplicate label", Self.guiGutterCmd(
                windowID: 1, resident: (epoch: 9, lineCount: 12, retainOverrides: 1),
                authorshipHeader: (kind: 2, base: 11, revision: 12), labels: [(42, "a"), (42, "b")])),
            ("labels on a retain", Self.guiGutterCmd(
                windowID: 1, resident: (epoch: 9, lineCount: 12, retainOverrides: 1),
                authorshipHeader: (kind: 1, base: 11, revision: 11), labels: [(42, "a")])),
        ]

        // Malformed label text is a decode failure, as Swift's decoder reported it; a region that does not fit the committed set is invalid retained rows.
        let decodeFailure = GeneratedProtocol.FrameRejectionReason.decodeFailure.rawValue
        let invalidRows = GeneratedProtocol.FrameRejectionReason.invalidRetainedRows.rawValue
        let decodeFailureCases: Set<String> = [
            "label for unit 0", "empty label", "duplicate label",
        ]

        var nextSeq: UInt32 = 4
        for (label, badGutter) in invalidGutters {
            let badFrame = Self.beginFrameCmd(frameSeq: nextSeq, baseFrameSeq: 3, generation: 1)
                + badGutter
                + Self.commitFrameCmd(frameSeq: nextSeq, inputSeq: 0)
            nextSeq += 1
            let rustStatus = rust.feedData(Self.packet4(badFrame))
            #expect(rustStatus.ok, "\(label): stream framing stays ok")
            #expect(rustStatus.framesCommitted == 0 && rustStatus.framesRejected == 1, "\(label): refused")
            #expect(rust.revision == 3, "\(label): revision unchanged")
            let rejected = rust.drainOutbound().first
            #expect(rejected?[4] == OP_FRAME_REJECTED, "\(label): frame_rejected")
            let expected = decodeFailureCases.contains(label) ? decodeFailure : invalidRows
            #expect(rejected?[17] == expected, "\(label): reason \(rejected.map { String($0[17]) } ?? "none")")
            #expect(rust.chromeSnapshot().authorship(windowID: 1)?.revision == 11, "\(label): committed revision")
        }
        try assertStrands(rust.chromeSnapshot(), Self.recordedPatchedStrands, context: "after the refusals")

    }

    // MARK: - Suite 3a: Repeated gutter sections read by the rule both sides share

    /// One `gui_gutter` command with `sections` in the order given, so a test can repeat a section.
    private static func gutterBytes(_ sections: [(UInt8, Data)]) -> Data {
        var out = Data([OP_GUI_GUTTER, UInt8(sections.count)])
        for (id, body) in sections {
            out.append(id)
            appendU16(&out, UInt16(body.count))
            out.append(body)
        }
        return out
    }

    @Test("Suite 3a: a gutter that sends every section twice, as rust/reference's every_section_twice lays it out, means the same command to the core and to Swift")
    func everyGutterSectionTwiceAgrees() throws {
        var rust = MingaCoreSession()
        func commit(_ frame: Data, context: String) {
            let status = rust.feedData(Self.packet4(frame))
            #expect(status.ok && status.framesCommitted == 1 && status.framesRejected == 0, "\(context): commits")
            _ = rust.drainOutbound()
        }
        func swiftGutter(_ bytes: Data, context: String) throws -> Wire.WindowGutterUpdate {
            let (command, size) = try decodeCommand(data: bytes, offset: 0)
            #expect(size == bytes.count, "\(context): Swift reads the whole command")
            guard case .guiGutter(let update) = command else { throw ProtocolDecodeError.malformed }
            return update
        }
        typealias Region = (role: UInt8, unit: UInt64, firstLine: UInt32, firstColumn: UInt32, lastLine: UInt32)
        func regions(_ list: [Region]) -> Data {
            var body = Data()
            Self.appendU16(&body, UInt16(list.count))
            for region in list {
                body.append(region.role)
                Self.appendU64(&body, region.unit)
                Self.appendU32(&body, region.firstLine)
                Self.appendU32(&body, region.firstColumn)
                Self.appendU32(&body, region.lastLine)
            }
            return body
        }
        func window(row: UInt16) -> Data {
            var body = Data()
            for value: UInt16 in [1, row, 0, 24] { Self.appendU16(&body, value) }
            body.append(1)
            Self.appendU16(&body, 80)
            return body
        }
        func config(cursorLine: UInt32) -> Data {
            var body = Data()
            Self.appendU32(&body, cursorLine)
            body.append(contentsOf: [0, 4, 2])
            return body
        }
        func resident(epoch: UInt32, lineCount: UInt32, retain: UInt8) -> Data {
            var body = Data()
            Self.appendU32(&body, epoch)
            Self.appendU32(&body, lineCount)
            body.append(retain)
            return body
        }
        func overrides(line: UInt32) -> Data {
            var body = Data()
            Self.appendU16(&body, 1)
            Self.appendU32(&body, line)
            body.append(contentsOf: [0, 1])
            Self.appendU32(&body, 0xFFFF_FFFF)
            return body
        }
        func authorship(kind: UInt8, base: UInt64, revision: UInt64) -> Data {
            var body = Data([kind])
            Self.appendU64(&body, base)
            Self.appendU64(&body, revision)
            return body
        }
        func message(_ text: String) -> Data {
            var body = Data()
            Self.appendString16(&body, text)
            return body
        }
        func overview(revision: UInt64, retain: UInt8) -> Data {
            var body = Data()
            Self.appendU64(&body, revision)
            body.append(retain)
            return body
        }
        func marks(line: UInt32) -> Data {
            var body = Data()
            Self.appendU16(&body, 1)
            Self.appendU32(&body, line)
            body.append(0)
            return body
        }
        func review(rowID: UInt64) -> Data {
            var body = Data()
            Self.appendU16(&body, 1)
            Self.appendU64(&body, rowID)
            body.append(2)
            return body
        }
        func labels(unit: UInt64, _ text: String) -> Data {
            var body = Data()
            Self.appendU16(&body, 1)
            Self.appendU64(&body, unit)
            Self.appendString16(&body, text)
            return body
        }

        let rows = (0..<12).map { (rowID: UInt64($0 + 1), bufLine: UInt32($0), text: "line \($0)") }
        let winCmd = Self.windowContentCmd(windowID: 1, contentEpoch: 9, resident: true, rows: rows)
        let first: Region = (0, 42, 2, 0, 5)
        let second: Region = (4, 0, 8, 0, 9)
        commit(Self.beginFrameCmd(frameSeq: 1, baseFrameSeq: 0, generation: 1)
            + Self.fullThemeCmd()
            + winCmd
            + Self.gutterBytes([
                (0x01, window(row: 0)), (0x02, config(cursorLine: 0)), (0x04, resident(epoch: 9, lineCount: 12, retain: 0)),
                (0x05, overrides(line: 0)), (0x06, authorship(kind: 0, base: 0, revision: 10)), (0x07, regions([first, second])),
            ])
            + Self.commitFrameCmd(frameSeq: 1, inputSeq: 0), context: "snapshot")

        // Each copy differs, and the first would not stand alone: another epoch and line count, an overview that retains
        // a revision nothing committed, labels for a unit the frame does not keep. The command means the second copies
        // of 0x01, 0x02, 0x04, 0x06, 0x09, 0x0A and 0x0D and both chunks of 0x05, 0x07, 0x08, 0x0B and 0x0C. Dense
        // entries (0x03) are left out because a gutter cannot carry them with resident ones; MingaProtocol's decoder
        // tests cover a repeated 0x03.
        let added: [Region] = [(0, 77, 0, 0, 0), (0, 78, 6, 0, 6)]
        func copy(_ n: Int) -> [(UInt8, Data)] {
            [
                (0x01, window(row: n == 1 ? 7 : 0)),
                (0x02, config(cursorLine: UInt32(n))),
                (0x04, n == 1 ? resident(epoch: 5, lineCount: 3, retain: 0) : resident(epoch: 9, lineCount: 12, retain: 0)),
                (0x05, overrides(line: UInt32(n + 2))),
                (0x06, authorship(kind: 2, base: 10, revision: UInt64(10 + n))),
                (0x07, regions([added[n - 1]])),
                (0x08, regions([n == 1 ? first : second])),
                (0x09, message("message \(n)")),
                (0x0A, overview(revision: UInt64(40 + n), retain: n == 1 ? 1 : 0)),
                (0x0B, marks(line: UInt32(4 + n))),
                (0x0C, review(rowID: UInt64(2 + n))),
                (0x0D, n == 1 ? labels(unit: 42, "label 1") : labels(unit: 78, "label 2")),
            ]
        }
        let twice = Self.gutterBytes(copy(1) + copy(2))
        commit(Self.beginFrameCmd(frameSeq: 2, baseFrameSeq: 1, generation: 1)
            + twice
            + Self.commitFrameCmd(frameSeq: 2, inputSeq: 0), context: "every section twice")
        let committed = try #require(rust.chromeSnapshot().authorship(windowID: 1))
        #expect(committed.revision == 12)
        #expect(committed.unitLabel(for: 78) == "label 2" && committed.unitLabel(for: 42) == nil)
        #expect(committed.mark(line: 0, pin: false, continuation: false)?.unit == 77)
        #expect(committed.mark(line: 6, pin: false, continuation: false)?.unit == 78)
        #expect(committed.mark(line: 2, pin: false, continuation: false) == nil)
        #expect(committed.mark(line: 8, pin: false, continuation: false) == nil)

        let update = try swiftGutter(twice, context: "every section twice")
        #expect(update.windowId == 1 && update.contentRow == 0 && update.cursorLine == 2)
        #expect(update.cursorDiagnostic == "message 2")
        #expect(update.replacementEntries?.residentIdentity == Wire.ResidentGutterIdentity(contentEpoch: 9, lineCount: 12))
        let resolved = try #require(update.resolved(reusing: nil))
        #expect(resolved.diagnosticOverview == Wire.DiagnosticOverview(revision: 42, marks: [
            .init(line: 5, severity: .error), .init(line: 6, severity: .error),
        ]))
        #expect(resolved.reviewMarks == [3: .added, 4: .added])

        // Overview marks before their header: the core reads sections into fields whatever their order, and so does Swift.
        // Production staging of both frames, review rows included, is in MingaTests' VerdictParityTests.
        let marksFirst = Self.gutterBytes([
            (0x01, window(row: 0)), (0x02, config(cursorLine: 0)), (0x04, resident(epoch: 9, lineCount: 12, retain: 1)),
            (0x06, authorship(kind: 1, base: 12, revision: 12)), (0x0B, marks(line: 3)), (0x0A, overview(revision: 43, retain: 0)),
        ])
        commit(Self.beginFrameCmd(frameSeq: 3, baseFrameSeq: 2, generation: 1)
            + marksFirst
            + Self.commitFrameCmd(frameSeq: 3, inputSeq: 0), context: "marks before their header")
        #expect(rust.chromeSnapshot().authorship(windowID: 1)?.revision == 12)
        let reordered = try swiftGutter(marksFirst, context: "marks before their header")
        #expect(reordered.resolved(reusing: resolved)?.diagnosticOverview == Wire.DiagnosticOverview(revision: 43, marks: [
            .init(line: 3, severity: .error),
        ]))
    }

    // MARK: - Suite 3b: Focus owner and search state from the chrome snapshot

    private static func guiSearchStateCmd(
        active: Bool, matchCount: UInt32, currentIndex: UInt32, flags: UInt8,
        query: Data, sessionID: UInt32, ackEditSeq: UInt32, status: UInt8
    ) -> Data {
        var body = Data([active ? 1 : 0])
        appendU32(&body, matchCount)
        appendU32(&body, currentIndex)
        body.append(flags)
        appendU16(&body, UInt16(query.count))
        body.append(query)
        appendU32(&body, sessionID)
        appendU32(&body, ackEditSeq)
        body.append(status)
        return len16Command(OP_GUI_SEARCH_STATE, body)
    }

    @Test("Suite 3b: focus owner and search state come from the snapshot byte for byte, once per command, and never change under later frames")
    func focusAndSearchSnapshotParity() throws {
        var rust = MingaCoreSession()
        let winCmd = Self.windowContentCmd(windowID: 1, rows: [(100, 0, "let x = 1")])
        let query = Data("néedle 🔍".utf8)

        func frame(_ seq: UInt32, _ commands: [Data]) -> MingaFeedStatus {
            var bytes = Self.beginFrameCmd(frameSeq: seq, baseFrameSeq: seq == 1 ? 0 : seq - 1, generation: 1)
            if seq == 1 { bytes.append(Self.fullThemeCmd()); bytes.append(winCmd) }
            for command in commands { bytes.append(command) }
            bytes.append(Self.commitFrameCmd(frameSeq: seq, inputSeq: 0))
            defer { _ = rust.drainOutbound() }
            return rust.feedData(Self.packet4(bytes))
        }

        let empty = rust.chromeSnapshot()
        #expect(empty.focusOwner == nil && empty.searchState == nil)
        #expect(empty.hasSameFocusOwner(as: nil) && empty.hasSameSearchState(as: nil))

        #expect(frame(1, [
            Self.guiFocusOwnerCmd(responder: 2, surface: 11, windowID: 0xA1B2_C3D4, generation: 0x1234_5678),
            Self.guiSearchStateCmd(active: true, matchCount: 0xDEAD_BEEF, currentIndex: 7, flags: 0x0B, query: query, sessionID: 0x0102_0304, ackEditSeq: 0x0A0B_0C0D, status: 3),
        ]).framesCommitted == 1)
        let first = rust.chromeSnapshot()
        #expect(first.focusOwner == MingaFocusOwner(surface: 11, responder: 2, windowID: 0xA1B2_C3D4, generation: 0x1234_5678))
        #expect(first.focusOwner == rust.chromeSummary.focusOwner)
        let search = try #require(first.searchState)
        #expect(search == MingaSearchState(active: true, matchCount: 0xDEAD_BEEF, currentIndex: 7, flags: 0x0B, query: query, sessionID: 0x0102_0304, acknowledgedEditSeq: 0x0A0B_0C0D, status: 3))
        #expect(search.queryText == "néedle 🔍")
        #expect(!first.hasSameFocusOwner(as: empty) && !first.hasSameSearchState(as: empty))
        #expect(!first.hasSameFocusOwner(as: nil) && !first.hasSameSearchState(as: nil))

        // A frame that sends neither keeps the very same commands.
        #expect(frame(2, []).framesCommitted == 1)
        let retained = rust.chromeSnapshot()
        #expect(retained.hasSameFocusOwner(as: first) && retained.hasSameSearchState(as: first))
        #expect(retained.searchState == search)

        // The same values sent again are new commands, which the shell applies again.
        #expect(frame(3, [
            Self.guiFocusOwnerCmd(responder: 2, surface: 11, windowID: 0xA1B2_C3D4, generation: 0x1234_5678),
            Self.guiSearchStateCmd(active: true, matchCount: 0xDEAD_BEEF, currentIndex: 7, flags: 0x0B, query: query, sessionID: 0x0102_0304, ackEditSeq: 0x0A0B_0C0D, status: 3),
        ]).framesCommitted == 1)
        let resent = rust.chromeSnapshot()
        #expect(resent.focusOwner == first.focusOwner && resent.searchState == search)
        #expect(!resent.hasSameFocusOwner(as: retained) && !resent.hasSameSearchState(as: retained))

        // Values the protocol does not name refuse the frame and change nothing; the editor view alone may own surfaces from the act menu on.
        for (label, bad) in [
            ("responder 4", Self.guiFocusOwnerCmd(responder: 4, surface: 0, windowID: 1, generation: 0)),
            ("surface 21", Self.guiFocusOwnerCmd(responder: 0, surface: 21, windowID: 1, generation: 0)),
            ("picker query on Show output", Self.guiFocusOwnerCmd(responder: 1, surface: 20, windowID: 1, generation: 0)),
            ("picker query on the act menu", Self.guiFocusOwnerCmd(responder: 1, surface: 16, windowID: 1, generation: 0)),
            ("inline edit on quickfix", Self.guiFocusOwnerCmd(responder: 3, surface: 19, windowID: 1, generation: 0)),
            ("search status 4", Self.guiSearchStateCmd(active: true, matchCount: 0, currentIndex: 0, flags: 0, query: Data(), sessionID: 1, ackEditSeq: 0, status: 4)),
            ("search query not UTF-8", Self.guiSearchStateCmd(active: true, matchCount: 0, currentIndex: 0, flags: 0, query: Data([0x61, 0xFF]), sessionID: 1, ackEditSeq: 0, status: 0)),
            ("focus payload of 11 bytes", Self.len16Command(OP_GUI_FOCUS_OWNER, Data(repeating: 0, count: 11))),
        ] {
            let status = frame(4, [bad])
            #expect(status.framesCommitted == 0 && status.framesRejected == 1, "\(label): refused")
            #expect(rust.chromeSnapshot().hasSameFocusOwner(as: resent) && rust.chromeSnapshot().hasSameSearchState(as: resent), "\(label): unchanged")
        }

        // A keyframe starts from empty chrome; earlier snapshots keep what they held.
        var keyframe = Self.beginFrameCmd(frameSeq: 10, baseFrameSeq: 0, generation: 2)
        keyframe.append(Self.fullThemeCmd())
        keyframe.append(winCmd)
        keyframe.append(Self.commitFrameCmd(frameSeq: 10, inputSeq: 0))
        #expect(rust.feedData(Self.packet4(keyframe)).framesCommitted == 1)
        let afterKeyframe = rust.chromeSnapshot()
        #expect(afterKeyframe.focusOwner == nil && afterKeyframe.searchState == nil)
        #expect(first.focusOwner?.surface == 11 && first.searchState == search)

        // A snapshot outlives the session that published it.
        rust = MingaCoreSession()
        #expect(resent.searchState?.query == query)
    }

    // MARK: - Suite 4: Out-of-Band Effects & QuitHandshake Parity

    private static func setFontCmd(family: String, size: UInt16, weight: UInt8, ligatures: Bool) -> Data {
        var out = Data([OP_SET_FONT])
        appendU16(&out, size)
        out.append(weight)
        out.append(ligatures ? 1 : 0)
        appendString16(&out, family)
        return out
    }

    private static func setFontFallbackCmd(families: [String]) -> Data {
        var out = Data([OP_SET_FONT_FALLBACK, UInt8(families.count)])
        for family in families {
            appendString16(&out, family)
        }
        return out
    }

    private static func quitResponseCmd(
        requestID: UInt32,
        outcome: UInt8,
        dirtyCount: UInt16,
        bufferName: String,
        detail: String
    ) -> Data {
        var body = Data()
        appendU32(&body, requestID)
        body.append(outcome)
        appendU16(&body, dirtyCount)
        appendString16(&body, bufferName)
        appendString16(&body, detail)
        return len16Command(OP_APPLICATION_QUIT_RESPONSE, body)
    }

    @Test("Suite 4: out-of-band effect payloads and quit handshake parity")
    func outOfBandEffectsAndQuitHandshakeParity() throws {
        var rust = MingaCoreSession()

        let titleCmd = Self.len16Command(OP_SET_TITLE, Data("buffer.ex - Minga".utf8))
        let bgCmd = Data([OP_SET_WINDOW_BG, 0x24, 0x27, 0x3A])
        var clipBody = Data([1]) // Selection
        Self.appendU32(&clipBody, 6)
        clipBody.append(Data("copied".utf8))
        let clipCmd = Self.len32Command(OP_CLIPBOARD_WRITE, clipBody)
        let fontCmd = Self.setFontCmd(family: "JetBrains Mono", size: 15, weight: 3, ligatures: true)
        let fallbackCmd = Self.setFontFallbackCmd(families: ["Symbols Nerd Font", "Apple Color Emoji"])
        let protoErrCmd = Self.len16Command(OP_PROTOCOL_ERROR, Data("version mismatch".utf8))

        let notifUUID = UUID(uuidString: "11223344-5566-7788-99AA-BBCCDD001122")!
        let uuidBytes = withUnsafeBytes(of: notifUUID.uuid) { Data($0) }
        var notifNeedsYouCmd = Data([OP_AGENT_DESKTOP_NOTIFICATION, 1])
        notifNeedsYouCmd.append(uuidBytes)
        var notifWithdrawnCmd = Data([OP_AGENT_DESKTOP_NOTIFICATION, 2])
        notifWithdrawnCmd.append(uuidBytes)
        let shutdownCmd = Data([OP_RENDERER_SHUTDOWN])

        let commandsPacket = titleCmd + bgCmd + clipCmd + fontCmd + fallbackCmd + protoErrCmd
            + notifNeedsYouCmd + notifWithdrawnCmd + shutdownCmd

        var swiftDecoded: [RenderCommand] = []
        try decodeCommands(from: commandsPacket) { cmd in
            swiftDecoded.append(cmd)
        }
        // OP_RENDERER_SHUTDOWN is in swiftSkippedOpcodes, so Swift decodes 8 commands and skips shutdown cleanly.
        #expect(swiftDecoded.count == 8)

        let rustStatus = rust.feedData(Self.packet4(commandsPacket))
        #expect(rustStatus.ok)
        #expect(rustStatus.framesCommitted == 0)
        #expect(rustStatus.protocolError)
        #expect(rustStatus.shutdownRequested)

        let effects = rust.drainEffects()
        #expect(effects.count == 9)

        // Compare every decoded Swift RenderCommand against the corresponding Rust MingaCoreEffect.
        guard case .setTitle(let sTitle) = swiftDecoded[0], case .title(let rTitle) = effects[0] else {
            Issue.record("title mismatch"); return
        }
        #expect(rTitle == sTitle)

        guard case .setWindowBg(let sR, let sG, let sB) = swiftDecoded[1],
              case .windowBackground(let rBg) = effects[1] else {
            Issue.record("windowBg mismatch"); return
        }
        #expect(rBg == ((UInt32(sR) << 16) | (UInt32(sG) << 8) | UInt32(sB)))

        guard case .clipboardWrite(let sTarget, let sText) = swiftDecoded[2],
              case .clipboard(let rTarget, let rText) = effects[2] else {
            Issue.record("clipboard mismatch"); return
        }
        #expect(rTarget == sTarget && rText == sText)

        guard case .setFont(let sFam, let sSize, let sLig, let sWeight) = swiftDecoded[3],
              case .font(let rFam, let rSize, let rWeight, let rLig) = effects[3] else {
            Issue.record("font mismatch"); return
        }
        #expect(rFam == sFam && rSize == sSize && rWeight == sWeight && rLig == sLig)

        guard case .setFontFallback(let sFallback) = swiftDecoded[4],
              case .fontFallback(let rFallback) = effects[4] else {
            Issue.record("fontFallback mismatch"); return
        }
        #expect(rFallback == sFallback)

        guard case .protocolError(let sErr) = swiftDecoded[5],
              case .protocolError(let rErr) = effects[5] else {
            Issue.record("protocolError mismatch"); return
        }
        #expect(rErr == sErr)

        guard case .agentDesktopNotification(.needsYou(let sUUID1)) = swiftDecoded[6],
              case .agentDesktopNotification(let rKind1, let rID1) = effects[6] else {
            Issue.record("needsYou notification mismatch"); return
        }
        #expect(rKind1 == 1 && rID1 == withUnsafeBytes(of: sUUID1.uuid) { Data($0) })

        guard case .agentDesktopNotification(.withdrawn(let sUUID2)) = swiftDecoded[7],
              case .agentDesktopNotification(let rKind2, let rID2) = effects[7] else {
            Issue.record("withdrawn notification mismatch"); return
        }
        #expect(rKind2 == 2 && rID2 == withUnsafeBytes(of: sUUID2.uuid) { Data($0) })
        #expect(effects[8] == .shutdown)

        // Application quit handshake: every response Swift decodes drives the Rust handshake through quitReceive.
        func apply(_ packet: Data) throws -> MingaQuitDirectives? {
            var decoded: [RenderCommand] = []
            try decodeCommands(from: packet) { decoded.append($0) }
            guard case .applicationQuitResponse(let response) = decoded.first else {
                Issue.record("expected applicationQuitResponse")
                return nil
            }
            #expect(rust.feedData(Self.packet4(packet)).ok)
            #expect(rust.drainEffects() == [.quitResponse(
                requestID: response.requestID, outcome: response.outcome.rawValue,
                dirtyCount: response.dirtyCount, bufferName: response.bufferName, detail: response.detail
            )])
            return rust.quitReceive(
                requestID: response.requestID, outcome: response.outcome.rawValue,
                dirtyCount: response.dirtyCount, bufferName: response.bufferName, detail: response.detail
            )
        }
        func begin() -> UInt32? {
            let directives = rust.quitBegin(waitingForFirstFrame: false)
            guard let id = directives.requestToSend else { return nil }
            #expect(rust.quitRequestSent(delivered: true).pending)
            return id
        }

        let req1 = try #require(begin())
        #expect(req1 == 1)
        #expect(begin() == nil) // a repeated Quit joins the waiting attempt

        // A response for another request changes nothing.
        #expect(try apply(Self.quitResponseCmd(requestID: 99, outcome: 1, dirtyCount: 0, bufferName: "", detail: "")) == nil)

        // Cancelled ends the attempt and answers the waiting host.
        let cancelled = try apply(Self.quitResponseCmd(requestID: req1, outcome: 2, dirtyCount: 1, bufferName: "a.ex", detail: ""))
        #expect(cancelled == MingaQuitDirectives(replyToHost: false, restoreFocus: true))
        let req2 = try #require(begin())
        #expect(req2 == 2)

        // Save failed ends it with the notice that names the buffer.
        let saveFailed = try apply(Self.quitResponseCmd(requestID: req2, outcome: 3, dirtyCount: 1, bufferName: "b.ex", detail: "EACCES"))
        #expect(saveFailed == MingaQuitDirectives(replyToHost: false, failure: "Quit was cancelled. b.ex: EACCES", restoreFocus: true))
        let req3 = try #require(begin())
        #expect(req3 == 3)

        // Needs decision releases the host; Proceeding then waits for the core to exit.
        let needsDecision = try apply(Self.quitResponseCmd(requestID: req3, outcome: 0, dirtyCount: 2, bufferName: "c.ex", detail: ""))
        #expect(needsDecision == MingaQuitDirectives(replyToHost: false))
        #expect(begin() == nil)
        let proceeding = try apply(Self.quitResponseCmd(requestID: req3, outcome: 1, dirtyCount: 0, bufferName: "", detail: ""))
        #expect(proceeding == MingaQuitDirectives())
        #expect(rust.quitCoreDidExit() == MingaQuitDirectives(quitApplication: true, disposition: .approvedTermination))
    }

    // MARK: - Suite 5: Outbound Wire Encoding Parity

    @Test("Suite 5: outbound wire encoding parity against protocol_golden and MingaProtocol constants")
    func outboundWireEncodingParity() throws {
        let fixtures = try Self.loadFrontendGoldenFixtures()
        var byName: [String: Data] = [:]
        byName.reserveCapacity(fixtures.count)
        for item in fixtures {
            byName[item.name] = item.payload
        }

        // 1. ready (0x03)
        let v2Caps = MingaCapabilities(
            frontendType: 0, colorDepth: 1, unicodeWidth: 1, imageSupport: 1,
            floatSupport: 0, textRendering: 0, semanticUI: 1, resourcePolicyVersion: 1,
            maxFrameBytes: 67_108_864, maxFrameCommands: 0, maxWindowRows: 0
        )
        let readyPacket = try #require(
            MingaOutboundEncoder.encodeReady(width: 80, height: 24, capabilities: v2Caps, protocolVersion: 98)
        )
        #expect(readyPacket == Self.packet4(try #require(byName["ready.caps_v2_versioned"])))
        #expect(readyPacket[4] == OP_READY)
        #expect(MingaCoreSession.protocolVersion == PROTOCOL_VERSION)

        let v3Caps = MingaCapabilities(
            frontendType: 1, colorDepth: 2, unicodeWidth: 0, imageSupport: 3,
            floatSupport: 1, textRendering: 1, semanticUI: 1, resourcePolicyVersion: 1,
            maxFrameBytes: UInt32.max, maxFrameCommands: 1, maxWindowRows: 2,
            v3: .init(platform: 2, presentationBoundary: 2, focusEvidence: 1)
        )
        let readyV3Packet = try #require(
            MingaOutboundEncoder.encodeReady(width: 65535, height: 1, capabilities: v3Caps, protocolVersion: 65535)
        )
        #expect(readyV3Packet == Self.packet4(try #require(byName["ready.caps_v3_versioned"])))

        // 2. resize (0x02)
        let resizeTypical = try #require(MingaOutboundEncoder.encodeResize(width: 120, height: 40))
        #expect(resizeTypical == Self.packet4(try #require(byName["resize.typical"])))
        #expect(resizeTypical[4] == OP_RESIZE)
        let resizeMax = try #require(MingaOutboundEncoder.encodeResize(width: 65535, height: 65535))
        #expect(resizeMax == Self.packet4(try #require(byName["resize.max"])))

        // 3. keyPress (0x01)
        let keyA = try #require(MingaOutboundEncoder.encodeKey(codepoint: "a" as UnicodeScalar, modifiers: 0, seq: 1))
        #expect(keyA == Self.packet4(try #require(byName["key_press.no_offer"])))
        #expect(keyA[4] == OP_KEY_PRESS)
        let rocket = try #require(UnicodeScalar(128640))
        let keyRocket = try #require(MingaOutboundEncoder.encodeKey(codepoint: rocket, modifiers: 15, seq: UInt32.max))
        #expect(keyRocket == Self.packet4(try #require(byName["key_press.every_modifier"])))
        let crScalar = try #require(UnicodeScalar(13))
        let keyOffer = try #require(MingaOutboundEncoder.encodeKey(codepoint: crScalar, modifiers: 0, seq: 7, offer: UInt64.max))
        #expect(keyOffer == Self.packet4(try #require(byName["key_press.with_offer"])))

        // 4. mouseEvent (0x04)
        let mouseLeft = try #require(MingaOutboundEncoder.encodeMouse(row: 0, col: 0, button: MOUSE_BUTTON_LEFT, modifiers: 0, eventType: MOUSE_PRESS, clickCount: 1))
        #expect(mouseLeft == Self.packet4(try #require(byName["mouse_event.left_press"])))
        #expect(mouseLeft[4] == OP_MOUSE_EVENT)
        let mouseHoverClear = try #require(MingaOutboundEncoder.encodeMouse(row: -1, col: -1, button: MOUSE_BUTTON_NONE, modifiers: 0, eventType: MOUSE_MOTION, clickCount: 0))
        #expect(mouseHoverClear == Self.packet4(try #require(byName["mouse_event.outside_window_hover_clear"])))
        let mouseExtremes = try #require(MingaOutboundEncoder.encodeMouse(row: Int16.min, col: Int16.max, button: MOUSE_BUTTON_LEFT, modifiers: 15, eventType: MOUSE_PRESS, clickCount: 3))
        #expect(mouseExtremes == Self.packet4(try #require(byName["mouse_event.extremes_triple_click"])))

        // 5. guiAction (0x07) and the remaining messages through the descriptor, against golden fixtures.
        func encoded(_ message: MingaOutboundMessage) throws -> Data {
            try #require(MingaOutboundEncoder.encode(message))
        }
        let utf8 = { (text: String) in Data(text.utf8) }
        let descriptorGoldenPairs: [(String, MingaOutboundMessage)] = [
            ("gui_action.toggle_panel.typical", .guiAction(GUI_ACTION_TOGGLE_PANEL, u8s: [2])),
            ("gui_action.file_tree_collapse_all.empty", .guiAction(GUI_ACTION_FILE_TREE_COLLAPSE_ALL)),
            ("gui_action.file_tree_refresh.empty", .guiAction(GUI_ACTION_FILE_TREE_REFRESH)),
            ("gui_action.system_will_sleep.empty", .guiAction(GUI_ACTION_SYSTEM_WILL_SLEEP)),
            ("gui_action.system_did_wake.empty", .guiAction(GUI_ACTION_SYSTEM_DID_WAKE)),
            ("gui_action.cmd_copy.empty", .guiAction(GUI_ACTION_CMD_COPY)),
            ("gui_action.cmd_cut.empty", .guiAction(GUI_ACTION_CMD_CUT)),
            ("gui_action.search_next.empty", .guiAction(GUI_ACTION_SEARCH_NEXT)),
            ("gui_action.search_prev.empty", .guiAction(GUI_ACTION_SEARCH_PREV)),
            ("gui_action.search_dismiss.empty", .guiAction(GUI_ACTION_SEARCH_DISMISS)),
            ("scroll_batch.unanchored_up_negative_delta", MingaOutboundMessage(opcode: OP_SCROLL_BATCH, kind: 1, u16s: [65535], i32s: [-32768], u32s: [99])),
            ("resize.text_inset", MingaOutboundMessage(opcode: OP_RESIZE, u8s: [3], flags: [true], u16s: [120, 40])),
            ("application_quit_request.typical", MingaOutboundMessage(opcode: OP_APPLICATION_QUIT_REQUEST, u32s: [UInt32.max])),
        ]
        for (fixtureName, message) in descriptorGoldenPairs {
            let golden = try #require(byName[fixtureName], "missing fixture \(fixtureName)")
            #expect(try encoded(message) == Self.packet4(golden), "golden mismatch for \(fixtureName)")
        }
        let execCmd = try encoded(.guiAction(GUI_ACTION_EXECUTE_COMMAND, bytes: [utf8("buffer_next")]))
        #expect(execCmd[4] == OP_GUI_ACTION && execCmd[5] == GUI_ACTION_EXECUTE_COMMAND)
        let fontInc = try encoded(.guiAction(GUI_ACTION_FONT_SIZE_ADJUST, kind: 1))
        #expect(fontInc == Self.packet4(Data([OP_GUI_ACTION, GUI_ACTION_FONT_SIZE_ADJUST, 1])))
        let drop = try encoded(.guiAction(GUI_ACTION_DROP_FILES, kind: 1, u32s: [0, 0, 7], list: [utf8("/a"), utf8("/b")]))
        #expect(drop == Self.packet4(Data([OP_GUI_ACTION, GUI_ACTION_DROP_FILES, 0, 0, 0, 7, 1, 0, 2, 0, 2, 0x2F, 0x61, 0, 2, 0x2F, 0x62])))
        #expect(MingaOutboundEncoder.encode(.guiAction(0xEE)) == nil)
        #expect(MingaOutboundEncoder.encode(MingaOutboundMessage(opcode: OP_SCROLL_BATCH, kind: 2)) == nil)
        #expect(MingaOutboundEncoder.framePacket(Data([OP_INPUT_BARRIER, 0, 0, 0, 1])) == Data([0, 0, 0, 5, OP_INPUT_BARRIER, 0, 0, 0, 1]))
        #expect(MingaOutboundEncoder.framePacket(Data()) == nil)

        // 6. frameApplied (0x0A) & frameRejected (0x0B) emitted by MingaCoreSession.
        var session = MingaCoreSession()
        let appliedFrame = Self.beginFrameCmd(frameSeq: 41, baseFrameSeq: 0, generation: 2)
            + Self.fullThemeCmd()
            + Self.commitFrameCmd(frameSeq: 41, inputSeq: 0)
        let appliedStatus = session.feedData(Self.packet4(appliedFrame))
        #expect(appliedStatus.framesCommitted == 1)
        let appliedPackets = session.drainOutbound()
        let appliedOut = try #require(appliedPackets.first)
        #expect(appliedOut == Self.packet4(try #require(byName["frame_applied.typical"])))
        #expect(appliedOut[4] == OP_FRAME_APPLIED)

        // Trigger base_sequence_mismatch rejection (reason=4, disposition=1) and check wire layout.
        let rejectedFrame = Self.beginFrameCmd(frameSeq: 42, baseFrameSeq: 99, generation: 2)
            + Self.commitFrameCmd(frameSeq: 42, inputSeq: 0)
        let rejectedStatus = session.feedData(Self.packet4(rejectedFrame))
        #expect(rejectedStatus.framesRejected == 1)
        let rejectedPackets = session.drainOutbound()
        let rejectedOut = try #require(rejectedPackets.first)
        var expectedReject = Data([OP_FRAME_REJECTED])
        Self.appendU32(&expectedReject, 2)
        Self.appendU32(&expectedReject, 42)
        Self.appendU32(&expectedReject, 41)
        expectedReject.append(4) // base_sequence_mismatch
        expectedReject.append(1) // retryable_recovery
        #expect(rejectedOut == Self.packet4(expectedReject))

        // 7. applicationQuitRequest (0x0D): the id the handshake allocates goes out through the descriptor.
        let quitReqID = try #require(session.quitBegin(waitingForFirstFrame: false).requestToSend)
        #expect(quitReqID == 1)
        let quitPacket = try #require(MingaOutboundEncoder.encode(MingaOutboundMessage(opcode: OP_APPLICATION_QUIT_REQUEST, u32s: [quitReqID])))
        #expect(quitPacket == Self.packet4(Data([OP_APPLICATION_QUIT_REQUEST, 0, 0, 0, 1])))
    }
}

// MARK: - Suite 3c: Keyboard overlays from the chrome snapshot

extension SwiftRustDifferentialTests {
    /// One BEAM-encoded overlay command from `test/fixtures/protocol_golden/beam_to_frontend.json`, with the values the BEAM gave its encoder.
    private struct OverlayGolden {
        let name: String
        let message: String
        let payload: Data
        let expected: [String: Any]
    }

    private static let overlayMessages: Set<String> = [
        "gui_which_key", "gui_which_key_panel", "gui_minibuffer", "gui_act_menu",
        "gui_picker", "gui_picker_preview", "gui_picker_selection",
    ]

    private static func loadOverlayGoldens() throws -> [OverlayGolden] {
        let url = repoRoot().appendingPathComponent("test/fixtures/protocol_golden/beam_to_frontend.json")
        let fixtures = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        return fixtures.compactMap { fixture in
            guard let message = fixture["message"] as? String, overlayMessages.contains(message),
                  let name = fixture["name"] as? String,
                  let payload = (fixture["payload"] as? String).flatMap({ Data(base64Encoded: $0) }),
                  let expected = fixture["expected"] as? [String: Any] else { return nil }
            return OverlayGolden(name: name, message: message, payload: payload, expected: expected)
        }
    }

    /// A keyframe holding `commands`, which the core must commit.
    private static func overlayKeyframe(_ commands: [Data], seq: UInt32 = 1) -> Data {
        var frame = beginFrameCmd(frameSeq: seq, baseFrameSeq: 0, generation: 1)
        frame.append(fullThemeCmd())
        frame.append(windowContentCmd(windowID: 1, rows: [(100, 0, "let x = 1")]))
        for command in commands { frame.append(command) }
        frame.append(commitFrameCmd(frameSeq: seq, inputSeq: 0))
        return frame
    }

    /// Checks one string accessor against a fixture value byte for byte. A value that is not UTF-8 reads as the empty string, as Swift's retired overlay decoders read it.
    private static func expectText(_ actual: String, _ expected: Any?, _ label: String) {
        let bytes: Data
        switch expected {
        case let text as String: bytes = Data(text.utf8)
        case let raw as [String: Any]: bytes = (raw["base64"] as? String).flatMap { Data(base64Encoded: $0) } ?? Data()
        default: bytes = Data()
        }
        let readable = String(data: bytes, encoding: .utf8) != nil
        #expect(Data(actual.utf8) == (readable ? bytes : Data()), "\(label)")
    }

    /// Checks one display-text accessor against a fixture value: the BEAM's bytes, with each invalid UTF-8 sequence read as U+FFFD, since the core keeps display text that is not UTF-8 as sent.
    private static func expectDisplayText(_ actual: String, _ expected: Any?, _ label: String) {
        let bytes: Data
        switch expected {
        case let text as String: bytes = Data(text.utf8)
        case let raw as [String: Any]: bytes = (raw["base64"] as? String).flatMap { Data(base64Encoded: $0) } ?? Data()
        default: bytes = Data()
        }
        #expect(actual == String(decoding: bytes, as: UTF8.self), "\(label)")
    }

    private static func number(_ value: Any?) -> UInt64 {
        (value as? NSNumber)?.uint64Value ?? 0
    }

    private static func list(_ value: Any?) -> [[String: Any]] {
        value as? [[String: Any]] ?? []
    }

    private static func object(_ value: Any?) -> [String: Any]? {
        value as? [String: Any]
    }

    private static func expectWhichKey(_ panel: MingaWhichKeyPanel?, _ expected: [String: Any], hasIcons: Bool, _ label: String) throws {
        guard number(expected["Visible"]) == 1 else {
            #expect(panel == nil, "\(label): hidden")
            return
        }
        let panel = try #require(panel, "\(label): shown")
        expectText(panel.path, expected["Path"], "\(label) path")
        expectText(panel.count, expected["Count"], "\(label) count")
        #expect(UInt64(panel.countTone) == number(expected["CountTone"]), "\(label) count tone")
        let crumbs = list(expected["Crumbs"])
        #expect(panel.crumbs.count == crumbs.count, "\(label) crumbs")
        for (crumb, want) in zip(panel.crumbs, crumbs) {
            expectText(crumb.key, want["Key"], "\(label) crumb key")
            expectText(crumb.label, want["Label"], "\(label) crumb label")
            expectText(crumb.path, want["Path"], "\(label) crumb path")
        }
        let hints = list(expected["Hints"])
        #expect(panel.hints.count == hints.count, "\(label) hints")
        for (hint, want) in zip(panel.hints, hints) {
            expectText(hint.key, want["Key"], "\(label) hint key")
            expectText(hint.label, want["Label"], "\(label) hint label")
        }
        let entries = list(expected["Entries"])
        #expect(panel.entries.count == entries.count, "\(label) entries")
        for (entry, want) in zip(panel.entries, entries) {
            #expect(UInt64(entry.kind) == number(want["Kind"]) && UInt64(entry.codepoint) == number(want["Codepoint"])
                && UInt64(entry.modifiers) == number(want["Modifiers"]) && UInt64(entry.countTone) == number(want["CountTone"]),
                "\(label) entry scalars")
            expectText(entry.key, want["Key"], "\(label) entry key")
            expectText(entry.label, want["Label"], "\(label) entry label")
            expectText(entry.section, want["Section"], "\(label) entry section")
            expectText(entry.count, want["Count"], "\(label) entry count")
            expectText(entry.platformKey, want["PlatformKey"], "\(label) entry platform key")
            expectText(entry.icon, hasIcons ? want["Icon"] : nil, "\(label) entry icon")
        }
    }

    private static func expectMinibuffer(_ minibuffer: MingaMinibuffer?, _ expected: [String: Any], _ label: String) throws {
        guard number(expected["Visible"]) == 1 else {
            #expect(minibuffer == nil, "\(label): hidden")
            return
        }
        let minibuffer = try #require(minibuffer, "\(label): shown")
        #expect(UInt64(minibuffer.mode) == number(expected["Mode"]) && UInt64(minibuffer.cursorPos) == number(expected["CursorPos"])
            && UInt64(minibuffer.selectedIndex) == number(expected["SelectedIndex"])
            && UInt64(minibuffer.totalCandidates) == number(expected["TotalCandidates"])
            && UInt64(minibuffer.generation) == number(expected["Generation"]), "\(label) scalars")
        expectText(minibuffer.prompt, expected["Prompt"], "\(label) prompt")
        expectText(minibuffer.input, expected["Input"], "\(label) input")
        expectText(minibuffer.context, expected["Context"], "\(label) context")
        let candidates = list(expected["Candidates"])
        let ids = expected["CandidateIds"] as? [Any] ?? []
        #expect(minibuffer.candidates.count == candidates.count && ids.count == candidates.count, "\(label) candidates")
        for (index, (candidate, want)) in zip(minibuffer.candidates, candidates).enumerated() {
            #expect(UInt64(candidate.matchScore) == number(want["MatchScore"]), "\(label) score")
            #expect(candidate.matchPositions.map(UInt64.init) == (want["MatchPositions"] as? [NSNumber] ?? []).map(\.uint64Value), "\(label) positions")
            expectText(candidate.label, want["Label"], "\(label) candidate label")
            expectText(candidate.description, want["Description"], "\(label) candidate description")
            expectText(candidate.annotation, want["Annotation"], "\(label) candidate annotation")
            expectText(candidate.id, ids[index], "\(label) candidate id")
        }
    }

    private static func expectActMenu(_ menu: MingaActMenu?, _ expected: [String: Any], _ label: String) throws {
        guard number(expected["Visible"]) == 1 else {
            #expect(menu == nil, "\(label): hidden")
            return
        }
        let menu = try #require(menu, "\(label): shown")
        #expect(menu.offerID == number(expected["OfferID"]) && UInt64(menu.role) == number(expected["Role"])
            && menu.boundKeys == (number(expected["BoundKeys"]) == 1)
            && UInt64(menu.anchorRow) == number(expected["AnchorRow"]) && UInt64(menu.anchorColumn) == number(expected["AnchorColumn"])
            && UInt64(menu.selected) == number(expected["Selected"]), "\(label) scalars")
        expectText(menu.title, expected["Title"], "\(label) title")
        expectText(menu.query, expected["Query"], "\(label) query")
        for (rows, key) in [(menu.lead, "Lead"), (menu.rows, "Rows")] {
            let want = list(expected[key])
            #expect(rows.count == want.count, "\(label) \(key)")
            for (row, wantRow) in zip(rows, want) {
                #expect(UInt64(row.id) == number(wantRow["ID"]) && row.destructive == (number(wantRow["Destructive"]) == 1), "\(label) \(key) scalars")
                expectText(row.key, wantRow["Key"], "\(label) \(key) key")
                expectText(row.label, wantRow["Label"], "\(label) \(key) label")
                expectText(row.hint, wantRow["Hint"], "\(label) \(key) hint")
                expectText(row.detail, wantRow["Detail"], "\(label) \(key) detail")
                expectText(row.section, wantRow["Section"], "\(label) \(key) section")
            }
        }
    }

    private static func expectPicker(_ picker: MingaPicker?, _ expected: [String: Any], _ label: String) throws {
        guard let header = object(expected["Header"]), number(header["Visible"]) == 1 else {
            #expect(picker == nil, "\(label): closed")
            return
        }
        let picker = try #require(picker, "\(label): open")
        let items = list(expected["Items"])
        // The core clamps the selection to the rows it holds, as `PickerState` did with the value Swift decoded.
        let selected = min(number(header["SelectedIndex"]), UInt64(max(items.count - 1, 0)))
        #expect(UInt64(picker.selectedIndex) == selected, "\(label) selected index")
        #expect(UInt64(picker.selectedItemID) == (items.isEmpty ? 0 : number(items[Int(selected)]["ActivationID"])), "\(label) selected item")
        #expect(UInt64(picker.filteredCount) == number(header["FilteredCount"]) && UInt64(picker.totalCount) == number(header["TotalCount"])
            && picker.hasPreview == (number(header["HasPreview"]) != 0)
            && UInt64(picker.activationGeneration) == number(header["ActivationGeneration"])
            && UInt64(picker.listRevision) == number(header["ListRevision"]) && UInt64(picker.presentation) == number(header["Presentation"]),
            "\(label) header")
        expectText(picker.title, header["Title"], "\(label) title")
        let query = object(expected["Query"]) ?? [:]
        expectText(picker.query, query["Text"], "\(label) query")
        #expect(UInt64(picker.queryGeneration) == number(query["Generation"]) && UInt64(picker.acknowledgedQueryEditSeq) == number(query["AcknowledgedEditSeq"]), "\(label) query identity")
        expectText(picker.modePrefix, object(expected["ModePrefix"])?["Text"], "\(label) mode prefix")
        let load = object(expected["LoadStatus"]) ?? [:]
        #expect(UInt64(picker.loadStatus) == number(load["Status"]), "\(label) load status")
        expectText(picker.loadMessage, load["Message"], "\(label) load message")
        #expect(picker.enterSelects == (number(object(expected["EnterSelection"])?["Selects"]) != 0), "\(label) enter selects")
        #expect(picker.items.count == items.count, "\(label) items")
        for (item, want) in zip(picker.items, items) {
            #expect(UInt64(item.iconColor) == number(want["IconColor"]) && UInt64(item.flags) == number(want["Flags"])
                && UInt64(item.activationID) == number(want["ActivationID"]) && UInt64(item.statusTone) == number(want["StatusTone"])
                && item.matchPositions.map(UInt64.init) == (want["MatchPositions"] as? [NSNumber] ?? []).map(\.uint64Value),
                "\(label) item scalars")
            for (actual, key) in [(item.label, "Label"), (item.description, "Description"), (item.annotation, "Annotation"),
                                  (item.status, "Status"), (item.group, "Group"), (item.subgroup, "Subgroup")] {
                expectText(actual, want[key], "\(label) item \(key)")
            }
        }
        let keys = list(expected["Keys"])
        #expect(picker.keys.map { [UInt64($0.codepoint), UInt64($0.modifiers), UInt64($0.preview)] }
            == keys.map { [number($0["Codepoint"]), number($0["Modifiers"]), number($0["Preview"])] }, "\(label) keys")
        let empty = object(expected["Empty"])
        #expect(picker.listKeys == (number(empty?["ListKeys"]) == 1), "\(label) list keys")
        // The hints section wins; a picker offering next steps takes its empty state's hints.
        let hints = expected["Hints"].map(list) ?? list(empty?["Hints"])
        #expect(picker.hints.count == hints.count, "\(label) hints")
        for (hint, want) in zip(picker.hints, hints) {
            expectText(hint.keys, want["Keys"], "\(label) hint keys")
            expectText(hint.word, want["Word"], "\(label) hint word")
        }
        guard let emptyList = object(empty?["Empty"]) else {
            #expect(picker.empty == nil, "\(label) no empty state")
            return
        }
        let actual = try #require(picker.empty, "\(label) empty state")
        expectText(actual.glyph, emptyList["Glyph"], "\(label) empty glyph")
        expectText(actual.title, emptyList["Title"], "\(label) empty title")
        expectText(actual.why, emptyList["Why"], "\(label) empty why")
        #expect(UInt64(actual.selected) == number(emptyList["Selected"]), "\(label) empty selected")
        let actions = list(emptyList["Actions"])
        #expect(actual.actions.count == actions.count, "\(label) empty actions")
        for (action, want) in zip(actual.actions, actions) {
            expectText(action.id, want["ID"], "\(label) action id")
            expectText(action.key, want["Key"], "\(label) action key")
            expectText(action.label, want["Label"], "\(label) action label")
        }
    }

    private static func expectPreview(_ preview: [[MingaPreviewSegment]]?, _ expected: [String: Any], _ label: String) throws {
        guard number(expected["Visible"]) == 1 else {
            #expect(preview == nil, "\(label): hidden")
            return
        }
        let preview = try #require(preview, "\(label): shown")
        let lines = list(expected["Lines"])
        #expect(preview.count == lines.count, "\(label) lines")
        for (line, want) in zip(preview, lines) {
            let segments = list(want["Segments"])
            #expect(line.count == segments.count, "\(label) segments")
            for (segment, wantSegment) in zip(line, segments) {
                #expect(UInt64(segment.fg) == number(wantSegment["FG"]) && UInt64(segment.flags) == number(wantSegment["Flags"]), "\(label) segment style")
                #expect(segment.bold == (number(wantSegment["Flags"]) & 1 == 1), "\(label) bold")
                expectText(segment.text, wantSegment["Text"], "\(label) segment text")
            }
        }
    }

    @Test("Suite 3c: which-key, the minibuffer, the act menu and the picker come from the snapshot byte for byte as the BEAM encoded them")
    func overlayGoldenParity() throws {
        let goldens = try Self.loadOverlayGoldens()
        #expect(Set(goldens.map(\.message)) == Self.overlayMessages, "every overlay message has golden fixtures")
        for golden in goldens {
            var rust = MingaCoreSession()
            let status = rust.feedData(Self.packet4(Self.overlayKeyframe([golden.payload])))
            #expect(status.ok && status.framesCommitted == 1, "\(golden.name): commits")
            let snapshot = rust.chromeSnapshot()
            switch golden.message {
            case "gui_which_key":
                try Self.expectWhichKey(snapshot.whichKey, golden.expected, hasIcons: false, golden.name)
            case "gui_which_key_panel":
                try Self.expectWhichKey(snapshot.whichKey, golden.expected, hasIcons: true, golden.name)
            case "gui_minibuffer":
                try Self.expectMinibuffer(snapshot.minibuffer, golden.expected, golden.name)
            case "gui_act_menu":
                try Self.expectActMenu(snapshot.actMenu, golden.expected, golden.name)
            case "gui_picker":
                try Self.expectPicker(snapshot.picker, golden.expected, golden.name)
            case "gui_picker_preview":
                try Self.expectPreview(snapshot.pickerPreview, golden.expected, golden.name)
            default:
                #expect(snapshot.pickerSelection == MingaPickerSelection(
                    generation: UInt32(Self.number(golden.expected["ActivationGeneration"])),
                    selectedItemID: UInt32(Self.number(golden.expected["SelectedItemID"]))
                ), "\(golden.name)")
            }
        }
    }

    private static func golden(_ name: String, in goldens: [OverlayGolden]) throws -> Data {
        try #require(goldens.first { $0.name == name }, "fixture \(name)").payload
    }

    private static func pickerSelectionCmd(generation: UInt32, itemID: UInt32) -> Data {
        var body = Data()
        appendU32(&body, generation)
        appendU32(&body, itemID)
        appendU32(&body, 0)
        return len16Command(OP_GUI_PICKER_SELECTION, body)
    }

    private static func actMenuCmd(
        visible: UInt8 = 1, offerID: UInt64 = 9, role: UInt8 = 0, boundKeys: UInt8 = 0,
        anchorRow: UInt16 = 0xFFFF, anchorColumn: UInt16 = 0xFFFF, leadCount: Int = 1
    ) -> Data {
        var body = Data([visible])
        guard visible != 0 else { return len32Command(OP_GUI_ACT_MENU, body) }
        appendU64(&body, offerID)
        body.append(contentsOf: [role, boundKeys])
        appendU16(&body, anchorRow)
        appendU16(&body, anchorColumn)
        appendU16(&body, 1)
        appendString16(&body, "Change")
        appendString16(&body, "")
        func row(_ id: UInt16) {
            appendU16(&body, id)
            appendString8(&body, "y")
            for text in ["Keep", "y", "", "This change"] { appendString16(&body, text) }
            body.append(0)
        }
        body.append(UInt8(leadCount))
        for index in 0..<leadCount { row(UInt16(index + 1)) }
        appendU16(&body, 1)
        row(UInt16(leadCount + 1))
        return len32Command(OP_GUI_ACT_MENU, body)
    }

    @Test("Suite 3c: each overlay command is applied once, a selection is its own command, snapshots never change under later frames, and the core refuses what Swift's retired decoders refused")
    func overlayIdentityAndRefusalParity() throws {
        let goldens = try Self.loadOverlayGoldens()
        let whichKey = try Self.golden("gui_which_key_panel.typical", in: goldens)
        let minibuffer = try Self.golden("gui_minibuffer.typical", in: goldens)
        let menu = try Self.golden("gui_act_menu.lead_and_rows", in: goldens)
        let picker = try Self.golden("gui_picker.typical", in: goldens)
        let preview = try Self.golden("gui_picker_preview.styled_lines", in: goldens)
        let hiddenAll = try ["gui_which_key_panel.hidden", "gui_minibuffer.hidden", "gui_act_menu.hidden", "gui_picker.hidden", "gui_picker_preview.hidden"]
            .map { try Self.golden($0, in: goldens) }

        var rust = MingaCoreSession()
        func delta(_ seq: UInt32, _ commands: [Data]) -> MingaFeedStatus {
            var frame = Self.beginFrameCmd(frameSeq: seq, baseFrameSeq: seq - 1, generation: 1)
            for command in commands { frame.append(command) }
            frame.append(Self.commitFrameCmd(frameSeq: seq, inputSeq: 0))
            defer { _ = rust.drainOutbound() }
            return rust.feedData(Self.packet4(frame))
        }

        let empty = rust.chromeSnapshot()
        #expect(empty.whichKey == nil && empty.minibuffer == nil && empty.actMenu == nil && empty.picker == nil)
        #expect(empty.pickerPreview == nil && empty.pickerSelection == nil)

        #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([whichKey, minibuffer, menu, picker, preview]))).framesCommitted == 1)
        _ = rust.drainOutbound()
        let first = rust.chromeSnapshot()
        let firstPicker = try #require(first.picker)
        #expect(first.whichKey != nil && first.minibuffer != nil && first.actMenu != nil && first.pickerPreview != nil)
        #expect(!first.hasSameWhichKey(as: empty) && !first.hasSameMinibuffer(as: empty) && !first.hasSameActMenu(as: empty))
        #expect(!first.hasSamePicker(as: empty) && !first.hasSamePickerPreview(as: nil) && first.hasSamePickerSelection(as: nil))

        // A frame that sends none of them keeps every command.
        #expect(delta(2, []).framesCommitted == 1)
        let retained = rust.chromeSnapshot()
        #expect(retained.hasSameWhichKey(as: first) && retained.hasSameMinibuffer(as: first) && retained.hasSameActMenu(as: first))
        #expect(retained.hasSamePicker(as: first) && retained.hasSamePickerPreview(as: first) && retained.hasSamePickerSelection(as: first))

        // A selection the picker holds moves its row but leaves the picker command; one it does not hold is still a new selection.
        let other = try #require(firstPicker.items.first { $0.activationID != firstPicker.selectedItemID })
        #expect(delta(3, [Self.pickerSelectionCmd(generation: firstPicker.activationGeneration, itemID: other.activationID)]).framesCommitted == 1)
        let selected = rust.chromeSnapshot()
        #expect(selected.hasSamePicker(as: retained) && !selected.hasSamePickerSelection(as: retained))
        #expect(selected.pickerSelection == MingaPickerSelection(generation: firstPicker.activationGeneration, selectedItemID: other.activationID))
        #expect(selected.picker?.selectedItemID == other.activationID)
        #expect(delta(4, [Self.pickerSelectionCmd(generation: firstPicker.activationGeneration &+ 1, itemID: other.activationID)]).framesCommitted == 1)
        let stale = rust.chromeSnapshot()
        #expect(!stale.hasSamePickerSelection(as: selected) && stale.picker == selected.picker)

        // The same bytes sent again are new commands; a new picker command drops the selection.
        #expect(delta(5, [whichKey, minibuffer, menu, picker, preview]).framesCommitted == 1)
        let resent = rust.chromeSnapshot()
        #expect(!resent.hasSameWhichKey(as: stale) && !resent.hasSameMinibuffer(as: stale) && !resent.hasSameActMenu(as: stale))
        #expect(!resent.hasSamePicker(as: stale) && !resent.hasSamePickerPreview(as: stale))
        #expect(resent.pickerSelection == nil && resent.picker == firstPicker && resent.whichKey == first.whichKey)

        // Frames Swift's retired decoders refused: the core refuses each and changes nothing.
        for (label, bad) in [
            ("act menu visible 2", Self.actMenuCmd(visible: 2)),
            ("act menu role 3", Self.actMenuCmd(role: 3)),
            ("act menu offer 0", Self.actMenuCmd(offerID: 0)),
            ("act menu with three lead rows", Self.actMenuCmd(leadCount: 3)),
            ("act menu bound keys 2", Self.actMenuCmd(boundKeys: 2)),
            ("act menu caret row on a grid column", Self.actMenuCmd(anchorRow: 0xFFFE, anchorColumn: 4)),
            ("which-key panel visible 2", Self.len32Command(OP_GUI_WHICH_KEY_PANEL, Data([2]))),
        ] {
            let status = delta(6, [bad])
            #expect(status.framesCommitted == 0 && status.framesRejected == 1, "\(label): refused")
            let after = rust.chromeSnapshot()
            #expect(after.hasSameActMenu(as: resent) && after.hasSameWhichKey(as: resent), "\(label): unchanged")
        }
        for (label, good) in [
            ("act menu at a grid point", Self.actMenuCmd(role: 2, boundKeys: 1, anchorRow: 3, anchorColumn: 7, leadCount: 2)),
            ("act menu at the caret", Self.actMenuCmd(anchorRow: 0xFFFE, anchorColumn: 0xFFFE)),
        ] {
            var fresh = MingaCoreSession()
            #expect(fresh.feedData(Self.packet4(Self.overlayKeyframe([good]))).framesCommitted == 1, "\(label): commits")
        }

        // Hiding is a new command, and a hidden surface reads as absent.
        let beforeHide = rust.chromeSnapshot()
        #expect(delta(6, hiddenAll).framesCommitted == 1)
        let hidden = rust.chromeSnapshot()
        #expect(hidden.whichKey == nil && hidden.minibuffer == nil && hidden.actMenu == nil && hidden.picker == nil && hidden.pickerPreview == nil)
        #expect(!hidden.hasSameWhichKey(as: beforeHide) && !hidden.hasSameMinibuffer(as: beforeHide) && !hidden.hasSameActMenu(as: beforeHide))
        #expect(!hidden.hasSamePicker(as: beforeHide) && !hidden.hasSamePickerPreview(as: beforeHide))

        // A keyframe starts from empty chrome; earlier snapshots keep what they held, even after their session is gone.
        rust = MingaCoreSession()
        #expect(first.picker == firstPicker && first.whichKey != nil && first.actMenu != nil && first.minibuffer != nil)
    }
}

// MARK: - Suite 3d: The status bar from the chrome snapshot

extension SwiftRustDifferentialTests {
    /// The BEAM's `gui_status_bar` golden fixtures from `test/fixtures/protocol_golden/beam_to_frontend.json`, with the values the BEAM gave its encoder.
    private static func loadStatusBarGoldens() throws -> [OverlayGolden] {
        let url = repoRoot().appendingPathComponent("test/fixtures/protocol_golden/beam_to_frontend.json")
        let fixtures = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        return fixtures.compactMap { fixture in
            guard fixture["message"] as? String == "gui_status_bar",
                  let name = fixture["name"] as? String,
                  let payload = (fixture["payload"] as? String).flatMap({ Data(base64Encoded: $0) }),
                  let expected = fixture["expected"] as? [String: Any] else { return nil }
            return OverlayGolden(name: name, message: "gui_status_bar", payload: payload, expected: expected)
        }
    }

    private static func expectSegments(_ segments: [MingaModelineSegment], _ expected: [[String: Any]], _ label: String) {
        #expect(segments.count == expected.count, "\(label) count")
        for (segment, want) in zip(segments, expected) {
            #expect(UInt64(segment.fg) == number(want["FG"]) && UInt64(segment.bg) == number(want["BG"])
                && UInt64(segment.attrs) == number(want["Attrs"]) && UInt64(segment.drop) == number(want["Drop"])
                && UInt64(segment.flags) == number(want["Flags"]) && UInt64(segment.state) == number(want["State"]),
                "\(label) scalars")
            for (actual, key) in [(segment.name, "Name"), (segment.text, "Text"), (segment.target, "Target"), (segment.compact, "Compact"),
                                  (segment.key, "Key"), (segment.label, "Label"), (segment.icon, "Icon"), (segment.detail, "Detail")] {
                expectText(actual, want[key], "\(label) \(key)")
            }
        }
    }

    /// Checks every accessor of `bar` against the values the BEAM encoded: a section the fixture lacks reads as zero, empty or absent.
    private static func expectStatusBar(_ bar: MingaStatusBar?, _ expected: [String: Any], _ label: String) throws {
        let bar = try #require(bar, "\(label): held")
        let identity = object(expected["Identity"]) ?? [:]
        #expect(UInt64(bar.contentKind) == number(identity["ContentKind"]) && UInt64(bar.mode) == number(identity["Mode"])
            && UInt64(bar.flags) == number(identity["Flags"]), "\(label) identity")
        let cursor = object(expected["Cursor"]) ?? [:]
        #expect(UInt64(bar.cursorLine) == number(cursor["Line"]) && UInt64(bar.cursorCol) == number(cursor["Col"])
            && UInt64(bar.lineCount) == number(cursor["LineCount"]), "\(label) cursor")
        let diagnostics = object(expected["Diagnostics"]) ?? [:]
        #expect([bar.errorCount, bar.warningCount, bar.infoCount, bar.hintCount].map(UInt64.init)
            == ["Errors", "Warnings", "Info", "Hints"].map { number(diagnostics[$0]) }, "\(label) diagnostics")
        let language = object(expected["Language"]) ?? [:]
        #expect(UInt64(bar.lspStatus) == number(language["LSPStatus"]) && UInt64(bar.parserStatus) == number(language["ParserStatus"]), "\(label) language")
        let git = object(expected["Git"]) ?? [:]
        expectText(bar.gitBranch, git["Branch"], "\(label) branch")
        #expect([bar.gitAdded, bar.gitModified, bar.gitDeleted].map(UInt64.init)
            == ["Added", "Modified", "Deleted"].map { number(git[$0]) }, "\(label) git counts")
        let file = object(expected["File"]) ?? [:]
        expectText(bar.fileIcon, file["Icon"], "\(label) file icon")
        #expect(UInt64(bar.fileIconColor) == number(file["IconColor"]), "\(label) file icon color")
        expectText(bar.filename, file["Filename"], "\(label) filename")
        expectText(bar.filetype, file["Filetype"], "\(label) filetype")
        expectText(bar.message, object(expected["Message"])?["Text"], "\(label) message")
        #expect(UInt64(bar.macroRegister) == number(object(expected["Recording"])?["MacroRegister"]), "\(label) recording")
        let selection = object(expected["Selection"]) ?? [:]
        #expect(UInt64(bar.selectionMode) == number(selection["SelectionMode"]) && UInt64(bar.selectionSize) == number(selection["SelectionSize"]), "\(label) selection")
        expectText(bar.pendingKeys, object(expected["PendingKeys"])?["Keys"], "\(label) pending keys")

        let actions = list(expected["MessageActions"])
        #expect(bar.messageActions.count == actions.count, "\(label) message actions")
        for (action, want) in zip(bar.messageActions, actions) {
            expectText(action.id, want["ID"], "\(label) action id")
            expectText(action.key, want["Key"], "\(label) action key")
            expectText(action.label, want["Label"], "\(label) action label")
        }

        #expect(bar.needsYouCount.map(UInt64.init) == object(expected["NeedsYou"]).map { number($0["NeedsYouCount"]) }, "\(label) needs you")
        #expect(bar.indent.map { [UInt64($0.type), UInt64($0.size)] }
            == object(expected["Indent"]).map { [number($0["IndentType"]), number($0["IndentSize"])] }, "\(label) indent")
        #expect(bar.reviewConflictIndex.map(UInt64.init) == object(expected["ReviewConflict"]).map { number($0["ConflictIndex"]) }, "\(label) conflict")

        if let review = object(expected["Review"]) {
            let actual = try #require(bar.review, "\(label) review")
            expectText(actual.path, review["Path"], "\(label) review path")
            expectText(actual.itemID, review["ItemID"], "\(label) review item")
            #expect(UInt64(actual.freshness) == number(review["Freshness"]) && UInt64(actual.generation) == number(review["Generation"]), "\(label) review scalars")
        } else {
            #expect(bar.review == nil, "\(label) no review")
        }
        if let keys = object(expected["ReviewConflictKeys"]) {
            let actual = try #require(bar.reviewConflictKeys, "\(label) conflict keys")
            expectText(actual.keepMine, keys["KeepMineKey"], "\(label) keep mine key")
            expectText(actual.useAgent, keys["UseAgentKey"], "\(label) use agent key")
        } else {
            #expect(bar.reviewConflictKeys == nil, "\(label) no conflict keys")
        }
        if let modeline = object(expected["Modeline"]) {
            let actual = try #require(bar.modeline, "\(label) modeline")
            #expect(UInt64(actual.format) == number(modeline["Format"]), "\(label) modeline format")
            expectSegments(actual.left, list(modeline["LeftSegments"]), "\(label) left")
            expectSegments(actual.right, list(modeline["RightSegments"]), "\(label) right")
        } else {
            #expect(bar.modeline == nil, "\(label) no modeline")
        }
        if let agent = object(expected["Agent"]) {
            let actual = try #require(bar.agent, "\(label) agent")
            #expect(UInt64(actual.agentStatus) == number(agent["AgentStatus"]) && UInt64(actual.backgroundCount) == number(agent["BackgroundCount"]), "\(label) agent scalars")
            expectText(actual.backgroundLabel, agent["BackgroundLabel"], "\(label) background label")
            expectText(actual.activeToolName, agent["ActiveToolName"], "\(label) active tool")
            if agent["ModelName"] != nil {
                let session = try #require(actual.session, "\(label) agent session")
                expectText(session.modelName, agent["ModelName"], "\(label) model")
                #expect(UInt64(session.messageCount) == number(agent["MessageCount"]) && UInt64(session.sessionStatus) == number(agent["SessionStatus"]), "\(label) session scalars")
            } else {
                #expect(actual.session == nil, "\(label) buffer variant")
            }
        } else {
            #expect(bar.agent == nil, "\(label) no agent")
        }
    }

    @Test("Suite 3d: the status bar and its modeline come from the snapshot byte for byte as the BEAM encoded them")
    func statusBarGoldenParity() throws {
        let goldens = try Self.loadStatusBarGoldens()
        #expect(!goldens.isEmpty, "gui_status_bar has golden fixtures")
        #expect(goldens.contains { $0.expected["Modeline"] != nil && $0.expected["ReviewConflict"] != nil && $0.expected["Agent"] != nil },
                "one fixture sends every section the snapshot reads")
        for golden in goldens {
            var rust = MingaCoreSession()
            let status = rust.feedData(Self.packet4(Self.overlayKeyframe([golden.payload])))
            #expect(status.ok && status.framesCommitted == 1, "\(golden.name): commits")
            try Self.expectStatusBar(rust.chromeSnapshot().statusBar, golden.expected, golden.name)
        }
    }

    @Test("Suite 3d: Swift steps over every visible status bar the BEAM encodes by its framing, landing on the next command")
    func statusBarGoldensStepOverExactly() throws {
        for golden in try Self.loadStatusBarGoldens() {
            var data = golden.payload
            data.append(contentsOf: [OP_SET_CURSOR_SHAPE, CURSOR_BEAM])
            let (command, size) = try decodeCommand(data: data, offset: 0)
            #expect(command == nil && size == golden.payload.count, "\(golden.name): stepped over by its framing")
            let (next, nextSize) = try decodeCommand(data: data, offset: size)
            guard case .setCursorShape(.beam) = next else {
                Issue.record("\(golden.name): the sentinel after the status bar did not decode"); continue
            }
            #expect(nextSize == 2, "\(golden.name): sentinel size")
        }
    }

    /// `gui_status_bar` with the review offer, conflict and key hint sections as given, as the BEAM frames them.
    private static func statusBarCmd(freshness: UInt8 = 0, generation: UInt32 = 4, itemID: String = "hunk-1", review: Bool = true, conflictIndex: UInt32? = nil) -> Data {
        var sections: [(UInt8, Data)] = []
        if review {
            var body = Data()
            appendString16(&body, "lib/a.ex")
            body.append(freshness)
            appendU32(&body, generation)
            appendString16(&body, itemID)
            sections.append((0x10, body))
        }
        if let conflictIndex {
            var body = Data()
            appendU32(&body, conflictIndex)
            sections.append((0x11, body))
        }
        var data = Data([OP_GUI_STATUS_BAR, UInt8(sections.count)])
        for (id, body) in sections {
            data.append(id)
            appendU16(&data, UInt16(body.count))
            data.append(body)
        }
        return data
    }

    @Test("Suite 3d: a status bar is applied once, snapshots never change under later frames, and the core refuses what Swift's retired decoder refused")
    func statusBarIdentityAndRefusalParity() throws {
        let goldens = try Self.loadStatusBarGoldens()
        let every = try Self.golden("gui_status_bar.every_section_buffer", in: goldens)
        let minimal = try Self.golden("gui_status_bar.minimal_buffer", in: goldens)

        var rust = MingaCoreSession()
        func delta(_ seq: UInt32, _ commands: [Data]) -> MingaFeedStatus {
            var frame = Self.beginFrameCmd(frameSeq: seq, baseFrameSeq: seq - 1, generation: 1)
            for command in commands { frame.append(command) }
            frame.append(Self.commitFrameCmd(frameSeq: seq, inputSeq: 0))
            defer { _ = rust.drainOutbound() }
            return rust.feedData(Self.packet4(frame))
        }

        let empty = rust.chromeSnapshot()
        #expect(empty.statusBar == nil && empty.hasSameStatusBar(as: nil))
        #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([every]))).framesCommitted == 1)
        _ = rust.drainOutbound()
        let first = rust.chromeSnapshot()
        let firstBar = try #require(first.statusBar)
        #expect(!first.hasSameStatusBar(as: empty) && !first.hasSameStatusBar(as: nil))

        // A frame that does not send it keeps the command; the same bytes sent again are a new one; other bytes replace it whole.
        #expect(delta(2, []).framesCommitted == 1)
        let retained = rust.chromeSnapshot()
        #expect(retained.hasSameStatusBar(as: first))
        #expect(delta(3, [every]).framesCommitted == 1)
        let resent = rust.chromeSnapshot()
        #expect(!resent.hasSameStatusBar(as: retained) && resent.statusBar == firstBar)
        #expect(delta(4, [minimal]).framesCommitted == 1)
        let replaced = rust.chromeSnapshot()
        #expect(!replaced.hasSameStatusBar(as: resent) && replaced.statusBar?.modeline == nil && replaced.statusBar?.review == nil)

        // Frames Swift's retired decoder refused: the core refuses each and changes nothing.
        for (label, bad) in [
            ("review freshness 2", Self.statusBarCmd(freshness: 2)),
            ("conflict index 0", Self.statusBarCmd(conflictIndex: 0)),
            ("conflict without a review", Self.statusBarCmd(review: false, conflictIndex: 1)),
            ("conflict on generation 0", Self.statusBarCmd(generation: 0, conflictIndex: 1)),
            ("conflict on an empty item", Self.statusBarCmd(itemID: "", conflictIndex: 1)),
        ] {
            let status = delta(5, [bad])
            #expect(status.framesCommitted == 0 && status.framesRejected == 1, "\(label): refused")
            #expect(rust.chromeSnapshot().hasSameStatusBar(as: replaced), "\(label): unchanged")
        }
        var fresh = MingaCoreSession()
        #expect(fresh.feedData(Self.packet4(Self.overlayKeyframe([Self.statusBarCmd(freshness: 1, conflictIndex: 3)]))).framesCommitted == 1)
        #expect(fresh.chromeSnapshot().statusBar?.reviewConflictIndex == 3)

        // A keyframe that sends none leaves none; earlier snapshots keep what they held, even after their session is gone.
        #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([], seq: 5))).framesCommitted == 1)
        let cleared = rust.chromeSnapshot()
        #expect(cleared.statusBar == nil && !cleared.hasSameStatusBar(as: replaced))
        rust = MingaCoreSession()
        #expect(first.statusBar == firstBar)
    }
}

// MARK: - Suite 3e: Agent-workflow surfaces from the chrome snapshot

extension SwiftRustDifferentialTests {
    private static let agentMessages: Set<String> = [
        "gui_tasks_drawer", "gui_task_review", "gui_agent_queue", "gui_agent_help", "gui_surface_layout",
    ]

    /// The BEAM's golden fixtures for the agent-workflow surfaces, with the values the BEAM gave its encoder.
    private static func loadAgentGoldens() throws -> [OverlayGolden] {
        let url = repoRoot().appendingPathComponent("test/fixtures/protocol_golden/beam_to_frontend.json")
        let fixtures = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        return fixtures.compactMap { fixture in
            guard let message = fixture["message"] as? String, agentMessages.contains(message),
                  let name = fixture["name"] as? String,
                  let payload = (fixture["payload"] as? String).flatMap({ Data(base64Encoded: $0) }),
                  let expected = fixture["expected"] as? [String: Any] else { return nil }
            return OverlayGolden(name: name, message: message, payload: payload, expected: expected)
        }
    }

    private static func expectEmptyList(_ empty: MingaEmptyList?, _ expected: [String: Any]?, _ label: String) {
        guard let empty, let expected else {
            Issue.record("\(label): empty list missing"); return
        }
        expectText(empty.glyph, expected["Glyph"], "\(label) glyph")
        expectText(empty.title, expected["Title"], "\(label) title")
        expectText(empty.why, expected["Why"], "\(label) why")
        #expect(UInt64(empty.selected) == number(expected["Selected"]), "\(label) selected")
        let actions = list(expected["Actions"])
        #expect(empty.actions.count == actions.count, "\(label) action count")
        for (action, want) in zip(empty.actions, actions) {
            expectText(action.id, want["ID"], "\(label) action id")
            expectText(action.key, want["Key"], "\(label) action key")
            expectText(action.label, want["Label"], "\(label) action label")
        }
    }

    private static func expectTasksDrawer(_ drawer: MingaTasksDrawer?, _ expected: [String: Any], _ label: String) {
        guard number(expected["Visible"]) == 1 else {
            #expect(drawer == nil, "\(label): hidden"); return
        }
        guard let drawer else { Issue.record("\(label): drawer missing"); return }
        #expect(UInt64(drawer.focused) == number(expected["Focused"]), "\(label) focused")
        for (actual, key) in [(drawer.name, "Name"), (drawer.title, "Title"), (drawer.note, "Note"), (drawer.viewTitle, "ViewTitle"), (drawer.prompt, "Prompt")] {
            expectText(actual, expected[key], "\(label) \(key)")
        }
        let counts = list(expected["Counts"])
        #expect(drawer.counts.map { [UInt64($0.state), UInt64($0.count)] } == counts.map { [number($0["State"]), number($0["Count"])] }, "\(label) counts")
        func expectHints(_ hints: [MingaTasksDrawerHint], _ want: [[String: Any]], _ what: String) {
            #expect(hints.count == want.count, "\(what) count")
            for (hint, item) in zip(hints, want) {
                expectText(hint.key, item["Key"], "\(what) key")
                expectText(hint.label, item["Label"], "\(what) label")
            }
        }
        func expectLines(_ lines: [MingaTasksDrawerLine], _ want: [[String: Any]], _ what: String) {
            #expect(lines.map { UInt64($0.number) } == want.map { number($0["Number"]) }, "\(what) numbers")
            for (line, item) in zip(lines, want) { expectText(line.text, item["Text"], "\(what) text") }
        }
        expectHints(drawer.hints, list(expected["Hints"]), "\(label) hints")
        let rows = list(expected["Rows"])
        #expect(drawer.rows.count == rows.count, "\(label) row count")
        for (row, want) in zip(drawer.rows, rows) {
            let context = "\(label) row \(row.id)"
            #expect([UInt64(row.depth), UInt64(row.flags), UInt64(row.state), row.approvalOffer]
                == [number(want["Depth"]), number(want["Flags"]), number(want["State"]), number(want["ApprovalOffer"])], "\(context) scalars")
            for (actual, key) in [(row.id, "ID"), (row.title, "Title"), (row.words, "Words"), (row.age, "Age")] {
                expectText(actual, want[key], "\(context) \(key)")
            }
            expectLines(row.detail, list(want["Detail"]), "\(context) detail")
            expectHints(row.actions, list(want["Actions"]), "\(context) actions")
        }
        #expect(UInt64(drawer.view) == number(expected["View"]) && UInt64(drawer.viewOffset) == number(expected["ViewOffset"])
            && drawer.keyOffer == number(expected["KeyOffer"]), "\(label) view and offer")
        expectLines(drawer.viewLines, list(expected["ViewLines"]), "\(label) view lines")
        if number(expected["HasEmpty"]) == 1 {
            expectEmptyList(drawer.empty, object(expected["Empty"]), "\(label) empty")
        } else {
            #expect(drawer.empty == nil, "\(label) no empty state")
        }
    }

    private static func expectAgentQueue(_ queue: MingaAgentQueue?, _ expected: [String: Any], _ label: String) {
        guard number(expected["Visible"]) == 1 else {
            #expect(queue == nil, "\(label): hidden"); return
        }
        guard let queue else { Issue.record("\(label): queue missing"); return }
        #expect([UInt64(queue.focused), UInt64(queue.workspaceID), queue.selectedID]
            == [number(expected["Focused"]), number(expected["WorkspaceID"]), number(expected["SelectedID"])], "\(label) scalars")
        expectText(queue.recordID, expected["RecordID"], "\(label) RecordID")
        for (actual, key) in [(queue.title, "Title"), (queue.summary, "Summary"), (queue.removedNote, "RemovedNote")] {
            expectDisplayText(actual, expected[key], "\(label) \(key)")
        }
        let hints = list(expected["Hints"])
        #expect(queue.hints.map { UInt64($0.action) } == hints.map { number($0["Action"]) }, "\(label) hint actions")
        for (hint, want) in zip(queue.hints, hints) {
            expectDisplayText(hint.key, want["Key"], "\(label) hint key")
            expectDisplayText(hint.label, want["Label"], "\(label) hint label")
        }
        for (rows, key) in [(queue.pending, "Pending"), (queue.removed, "Removed")] {
            let want = list(expected[key])
            #expect(rows.count == want.count, "\(label) \(key) count")
            for (row, item) in zip(rows, want) {
                let context = "\(label) \(key) \(row.id)"
                #expect([row.id, row.revision, UInt64(row.kind), UInt64(row.attachmentCount), UInt64(row.moreLines), UInt64(row.sendNow)]
                    == [number(item["ID"]), number(item["Revision"]), number(item["Kind"]), number(item["AttachmentCount"]), number(item["MoreLines"]), number(item["SendNow"])],
                    "\(context) scalars")
                expectDisplayText(row.label, item["Label"], "\(context) label")
                expectDisplayText(row.preview, item["Preview"], "\(context) preview")
                let attachments = list(item["Attachments"])
                #expect(row.attachments.count == attachments.count, "\(context) attachment count")
                for (attachment, want) in zip(row.attachments, attachments) { expectDisplayText(attachment, want["Label"], "\(context) attachment") }
            }
        }
        expectEmptyList(queue.empty, object(expected["Empty"]), "\(label) empty")
    }

    private static func expectAgentHelp(_ groups: [MingaAgentHelpGroup]?, _ expected: [String: Any], _ label: String) {
        guard number(expected["Visible"]) == 1 else {
            #expect(groups == nil, "\(label): hidden"); return
        }
        guard let groups else { Issue.record("\(label): help missing"); return }
        let want = list(expected["Groups"])
        #expect(groups.count == want.count, "\(label) group count")
        for (group, item) in zip(groups, want) {
            expectDisplayText(group.title, item["Title"], "\(label) title")
            let bindings = list(item["Bindings"])
            #expect(group.bindings.count == bindings.count, "\(label) binding count")
            for (binding, b) in zip(group.bindings, bindings) {
                expectDisplayText(binding.key, b["Key"], "\(label) key")
                expectDisplayText(binding.description, b["Description"], "\(label) description")
            }
        }
    }

    private static func expectSurfaceLayout(_ placements: [MingaSurfacePlacement]?, _ expected: [String: Any], _ label: String) {
        guard let placements else { Issue.record("\(label): layout missing"); return }
        let want = list(expected["Placements"]).map { item -> [UInt64] in
            let rect = object(item["Rect"]) ?? [:]
            return [number(item["SurfaceID"]), number(rect["Row"]), number(rect["Col"]), number(rect["Width"]), number(rect["Height"]), number(item["Z"]), number(item["HitKind"])]
        }
        #expect(placements.map { [UInt64($0.surfaceID), UInt64($0.row), UInt64($0.col), UInt64($0.width), UInt64($0.height), UInt64($0.z), UInt64($0.hitKind)] } == want, "\(label) placements")
    }

    private static func expectTaskReview(_ snapshot: MingaChromeSnapshot, _ expected: [String: Any], _ label: String) {
        guard let review = snapshot.taskReview else { Issue.record("\(label): review missing"); return }
        #expect([UInt64(review.windowID), review.generation, review.offer, UInt64(review.selectedLine)]
            == [number(expected["WindowID"]), number(expected["Generation"]), number(expected["Offer"]), number(expected["SelectedLine"])], "\(label) scalars")
        #expect(review.closedGroups.map(UInt64.init) == list(expected["ClosedGroups"]).map { number($0["Line"]) }, "\(label) closed groups")
        let nodes = list(expected["Nodes"])
        let actual = snapshot.taskReviewNodes
        #expect(review.nodeCount == nodes.count && actual.count == nodes.count, "\(label) node count")
        for (node, want) in zip(actual, nodes) {
            let context = "\(label) node \(node.line)"
            #expect([UInt64(node.kind), UInt64(node.line), UInt64(node.flags)] == [number(want["Kind"]), number(want["Line"]), number(want["Flags"])], "\(context) scalars")
            expectText(node.id, want["ID"], "\(context) id")
            expectText(node.parentID, want["ParentID"], "\(context) parent")
            let fields = list(want["Fields"])
            #expect(node.fields.map { [UInt64($0.role), UInt64($0.state), UInt64($0.action), UInt64($0.firstByte), UInt64($0.lastByte)] }
                == fields.map { [number($0["Role"]), number($0["State"]), number($0["Action"]), number($0["FirstByte"]), number($0["LastByte"])] }, "\(context) fields")
            for (field, f) in zip(node.fields, fields) { expectText(field.text, f["Text"], "\(context) field text") }
        }
    }

    @Test("Suite 3e: the tasks drawer, task review, agent queue, agent help and surface layout come from the snapshot byte for byte as the BEAM encoded them")
    func agentSurfaceGoldenParity() throws {
        let goldens = try Self.loadAgentGoldens()
        #expect(Set(goldens.map(\.message)) == Self.agentMessages, "every agent surface has golden fixtures")
        for golden in goldens {
            var rust = MingaCoreSession()
            let status = rust.feedData(Self.packet4(Self.overlayKeyframe([golden.payload])))
            #expect(status.ok && status.framesCommitted == 1, "\(golden.name): commits")
            let snapshot = rust.chromeSnapshot()
            switch golden.message {
            case "gui_tasks_drawer": Self.expectTasksDrawer(snapshot.tasksDrawer, golden.expected, golden.name)
            case "gui_agent_queue": Self.expectAgentQueue(snapshot.agentQueue, golden.expected, golden.name)
            case "gui_agent_help": Self.expectAgentHelp(snapshot.agentHelp, golden.expected, golden.name)
            case "gui_surface_layout": Self.expectSurfaceLayout(snapshot.surfaceLayout, golden.expected, golden.name)
            default: Self.expectTaskReview(snapshot, golden.expected, golden.name)
            }
        }
    }

    @Test("Suite 3e: Swift steps over every agent surface the BEAM encodes by its framing, landing on the next command")
    func agentSurfaceGoldensStepOverExactly() throws {
        for golden in try Self.loadAgentGoldens() {
            var data = golden.payload
            data.append(contentsOf: [OP_SET_CURSOR_SHAPE, CURSOR_BEAM])
            let (command, size) = try decodeCommand(data: data, offset: 0)
            #expect(command == nil && size == golden.payload.count, "\(golden.name): stepped over by its framing")
            let (next, nextSize) = try decodeCommand(data: data, offset: size)
            guard case .setCursorShape(.beam) = next else {
                Issue.record("\(golden.name): the sentinel after the command did not decode"); continue
            }
            #expect(nextSize == 2, "\(golden.name): sentinel size")
        }
    }

    /// One queue row as the BEAM frames it.
    private struct QueueRowBytes {
        var id: UInt64 = 1
        var revision: UInt64 = 1
        var kind: UInt8 = 0
        var sendNow: UInt8 = 0
        var preview = Data("preview".utf8)
    }

    /// `gui_agent_queue` with one pending row and one hint, as given.
    private static func agentQueueCmd(visible: UInt8 = 1, focused: UInt8 = 1, recordID: Data = Data("record".utf8), hintAction: UInt8 = 5, row: QueueRowBytes = QueueRowBytes()) -> Data {
        var body = Data([visible])
        guard visible != 0 else { return len32Command(OP_GUI_AGENT_QUEUE, body) }
        body.append(focused)
        appendU32(&body, 1)
        appendU16(&body, UInt16(recordID.count))
        body.append(recordID)
        for text in ["*minga-queue*", "1 queued", ""] { appendString16(&body, text) }
        appendU64(&body, 0)
        body.append(1)
        body.append(hintAction)
        appendString8(&body, "q")
        appendString16(&body, "close")
        body.append(1)
        appendU64(&body, row.id)
        appendU64(&body, row.revision)
        body.append(row.kind)
        appendString8(&body, "1")
        appendU16(&body, UInt16(row.preview.count))
        body.append(row.preview)
        appendU16(&body, 0)
        appendU16(&body, 0)
        body.append(row.sendNow)
        body.append(0)
        body.append(0)
        appendString8(&body, "")
        appendString16(&body, "")
        appendString16(&body, "")
        body.append(contentsOf: [0, 0])
        return len32Command(OP_GUI_AGENT_QUEUE, body)
    }

    /// Visible `gui_agent_help` with one group of the given bindings, raw bytes as given.
    private static func agentHelpCmd(title: Data = Data("Chat".utf8), bindings: [(key: Data, description: Data)]) -> Data {
        var body = Data([1, 1, 1])
        appendU16(&body, UInt16(title.count))
        body.append(title)
        body.append(UInt8(bindings.count))
        for binding in bindings {
            body.append(UInt8(binding.key.count))
            body.append(binding.key)
            appendU16(&body, UInt16(binding.description.count))
            body.append(binding.description)
        }
        return len32Command(OP_GUI_AGENT_HELP, body)
    }

    /// One review node as the BEAM frames it, with one field.
    private struct ReviewNodeBytes {
        var id = "a"
        var line: UInt32 = 0
        var flags: UInt8 = 1
        var action: UInt8 = 1
        var firstByte: UInt32 = 0
        var lastByte: UInt32 = 1
    }

    /// `gui_task_review` as given.
    private static func taskReviewCmd(
        window: UInt16 = 5, generation: UInt64 = 3, offer: UInt64 = 1, selected: UInt32 = .max, closed: [UInt32] = [],
        replace: UInt8 = 1, nodes: [ReviewNodeBytes] = [ReviewNodeBytes(), ReviewNodeBytes(id: "b", line: 1, flags: 0)]
    ) -> Data {
        var body = Data()
        appendU16(&body, window)
        appendU64(&body, generation)
        appendU64(&body, offer)
        appendU32(&body, selected)
        appendU32(&body, UInt32(closed.count))
        for line in closed { appendU32(&body, line) }
        body.append(replace)
        appendU32(&body, UInt32(nodes.count))
        for node in nodes {
            appendString16(&body, node.id)
            appendString16(&body, "")
            body.append(5)
            appendU32(&body, node.line)
            body.append(node.flags)
            appendU16(&body, 1)
            body.append(contentsOf: [4, 0, node.action])
            appendU32(&body, node.firstByte)
            appendU32(&body, node.lastByte)
            appendU32(&body, 1)
            body.append(UInt8(ascii: "x"))
        }
        return len32Command(OP_GUI_TASK_REVIEW, body)
    }

    @Test("Suite 3e: Help longer than 65,535 bytes comes from the snapshot whole, not truncated")
    func largeHelpFromSnapshot() throws {
        let long = String(repeating: "b", count: 40_000)
        var rust = MingaCoreSession()
        let command = Self.agentHelpCmd(title: Data("Large help".utf8), bindings: [
            (Data("a".utf8), Data(String(repeating: "a", count: 40_000).utf8)), (Data("b".utf8), Data(long.utf8)),
        ])
        #expect(command.count > 65_535)
        #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([command]))).framesCommitted == 1)
        let groups = try #require(rust.chromeSnapshot().agentHelp)
        #expect(groups.map(\.title) == ["Large help"])
        #expect(groups.first?.bindings.map(\.key) == ["a", "b"])
        #expect(groups.first?.bindings.last?.description == long)
    }

    @Test("Suite 3e: queue and help display text that is not UTF-8 is kept, and reads with U+FFFD where each invalid byte was")
    func agentDisplayTextIsLossyNotRefused() throws {
        let goldens = try Self.loadAgentGoldens()
        let messages = try Self.golden("gui_agent_queue.messages", in: goldens)
        let help = Self.agentHelpCmd(title: Data([0x43, 0xFF]), bindings: [(Data([0xFE]), Data("bad \u{1}".utf8) + Data([0xC0]))])
        var rust = MingaCoreSession()
        let status = rust.feedData(Self.packet4(Self.overlayKeyframe([messages, help])))
        #expect(status.ok && status.framesCommitted == 1 && status.framesRejected == 0)
        let snapshot = rust.chromeSnapshot()
        let queue = try #require(snapshot.agentQueue)
        #expect(queue.recordID == "conversation")
        #expect(queue.removed.map(\.preview) == ["bad \u{FFFD}\u{FFFD} text \u{FFFD}"])
        let groups = try #require(snapshot.agentHelp)
        #expect(groups.map(\.title) == ["C\u{FFFD}"])
        #expect(groups.first?.bindings.map(\.key) == ["\u{FFFD}"])
        #expect(groups.first?.bindings.map(\.description) == ["bad \u{1}\u{FFFD}"])
    }

    @Test("Suite 3e: each agent surface is applied once, review nodes keep their identity under metadata updates, snapshots never change under later frames, and the core refuses what Swift's retired decoders refused")
    func agentSurfaceIdentityAndRefusalParity() throws {
        let goldens = try Self.loadAgentGoldens()
        let drawer = try Self.golden("gui_tasks_drawer.rows_and_diff", in: goldens)
        let queue = try Self.golden("gui_agent_queue.empty_state", in: goldens)
        let help = try Self.golden("gui_agent_help.visible_groups", in: goldens)
        let layout = try Self.golden("gui_surface_layout.typical", in: goldens)
        let review = try Self.golden("gui_task_review.nodes", in: goldens)

        var rust = MingaCoreSession()
        func delta(_ seq: UInt32, _ commands: [Data]) -> MingaFeedStatus {
            var frame = Self.beginFrameCmd(frameSeq: seq, baseFrameSeq: seq - 1, generation: 1)
            for command in commands { frame.append(command) }
            frame.append(Self.commitFrameCmd(frameSeq: seq, inputSeq: 0))
            defer { _ = rust.drainOutbound() }
            return rust.feedData(Self.packet4(frame))
        }
        func same(_ a: MingaChromeSnapshot, _ b: MingaChromeSnapshot) -> [Bool] {
            [a.hasSameTasksDrawer(as: b), a.hasSameAgentQueue(as: b), a.hasSameAgentHelp(as: b),
             a.hasSameSurfaceLayout(as: b), a.hasSameTaskReview(as: b), a.hasSameTaskReviewNodes(as: b)]
        }

        let empty = rust.chromeSnapshot()
        #expect(empty.tasksDrawer == nil && empty.agentQueue == nil && empty.agentHelp == nil && empty.surfaceLayout == nil && empty.taskReview == nil)
        #expect(same(empty, empty) == Array(repeating: true, count: 6) && empty.hasSameTaskReviewNodes(as: nil))
        #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([drawer, queue, help, layout, review]))).framesCommitted == 1)
        _ = rust.drainOutbound()
        let first = rust.chromeSnapshot()
        let firstDrawer = try #require(first.tasksDrawer)
        #expect(same(first, empty) == Array(repeating: false, count: 6))

        // A frame that does not send them keeps every command; the same bytes sent again are new commands with the same values.
        #expect(delta(2, []).framesCommitted == 1)
        let retained = rust.chromeSnapshot()
        #expect(same(retained, first) == Array(repeating: true, count: 6))
        #expect(delta(3, [drawer, queue, help, layout, review]).framesCommitted == 1)
        let resent = rust.chromeSnapshot()
        #expect(same(resent, retained) == Array(repeating: false, count: 6))
        #expect(resent.tasksDrawer == firstDrawer && resent.agentQueue == first.agentQueue && resent.agentHelp == first.agentHelp
            && resent.surfaceLayout == first.surfaceLayout && resent.taskReview == first.taskReview && resent.taskReviewNodes == first.taskReviewNodes)

        // A review metadata update is a new review command on the very same nodes, which the snapshot still reads.
        #expect(delta(4, [Self.taskReviewCmd(window: 5, generation: .max, offer: 13, selected: 0, replace: 0, nodes: [])]).framesCommitted == 1)
        let moved = rust.chromeSnapshot()
        #expect(!moved.hasSameTaskReview(as: resent) && moved.hasSameTaskReviewNodes(as: resent))
        #expect(moved.taskReview?.offer == 13 && moved.taskReview?.selectedLine == 0 && moved.taskReviewNodes == resent.taskReviewNodes)

        // Frames Swift's retired decoders refused: the core refuses each and changes nothing.
        let close = Self.taskReviewCmd(window: 0, generation: 0, offer: 0, replace: 0, nodes: [])
        for (label, bad) in [
            ("queue visibility 2", Self.agentQueueCmd(visible: 2)),
            ("queue focus 2", Self.agentQueueCmd(focused: 2)),
            ("queue hint action 8", Self.agentQueueCmd(hintAction: 8)),
            ("queue row id 0", Self.agentQueueCmd(row: QueueRowBytes(id: 0))),
            ("queue row revision 0", Self.agentQueueCmd(row: QueueRowBytes(revision: 0))),
            ("queue row kind 2", Self.agentQueueCmd(row: QueueRowBytes(kind: 2))),
            ("queue row send-now 2", Self.agentQueueCmd(row: QueueRowBytes(sendNow: 2))),
            ("queue record id not UTF-8", Self.agentQueueCmd(recordID: Data([0x72, 0xFF]))),
            ("review replace 2", Self.taskReviewCmd(replace: 2)),
            ("review close naming an offer", Self.taskReviewCmd(window: 0, generation: 0, offer: 1, replace: 0, nodes: [])),
            ("review close naming a selection", Self.taskReviewCmd(window: 0, generation: 0, offer: 0, selected: 0, replace: 0, nodes: [])),
            ("review open on window 0", Self.taskReviewCmd(window: 0)),
            ("review field action 5", Self.taskReviewCmd(nodes: [ReviewNodeBytes(action: 5)])),
            ("review backwards field", Self.taskReviewCmd(nodes: [ReviewNodeBytes(firstByte: 2, lastByte: 1)])),
            ("review nodes on one line", Self.taskReviewCmd(nodes: [ReviewNodeBytes(), ReviewNodeBytes(id: "b")])),
            ("review nodes with one id", Self.taskReviewCmd(nodes: [ReviewNodeBytes(), ReviewNodeBytes(line: 1)])),
        ] {
            let status = delta(5, [bad])
            #expect(status.framesCommitted == 0 && status.framesRejected == 1, "\(label): refused")
            #expect(same(rust.chromeSnapshot(), moved) == Array(repeating: true, count: 6), "\(label): unchanged")
        }
        // Accepted: a hidden queue, the BEAM's close, and a review for a window the frame does not hold.
        #expect(delta(5, [Self.agentQueueCmd(visible: 0), close]).framesCommitted == 1)
        let closed = rust.chromeSnapshot()
        #expect(closed.agentQueue == nil && closed.taskReview == nil && closed.taskReviewNodes.isEmpty)
        #expect(delta(6, [Self.taskReviewCmd(window: 9)]).framesCommitted == 1)
        #expect(rust.chromeSnapshot().taskReview?.windowID == 9)

        // A keyframe that sends none leaves none; earlier snapshots keep what they held, even after their session is gone.
        #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([], seq: 7))).framesCommitted == 1)
        let cleared = rust.chromeSnapshot()
        #expect(cleared.tasksDrawer == nil && cleared.agentQueue == nil && cleared.agentHelp == nil
            && cleared.surfaceLayout == nil && cleared.taskReview == nil)
        rust = MingaCoreSession()
        #expect(first.tasksDrawer == firstDrawer && first.taskReviewNodes.count == 2)
    }
}

// MARK: - Suite 3f: Editor popups from the chrome snapshot

extension SwiftRustDifferentialTests {
    private static let popupMessages: Set<String> = [
        "gui_completion", "gui_completion_selection", "gui_hover_popup", "gui_hover_action",
        "gui_signature_help", "gui_float_popup",
    ]

    /// The BEAM's golden fixtures for the editor popups, with the values the BEAM gave its encoder.
    private static func loadPopupGoldens() throws -> [OverlayGolden] {
        let url = repoRoot().appendingPathComponent("test/fixtures/protocol_golden/beam_to_frontend.json")
        let fixtures = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        return fixtures.compactMap { fixture in
            guard let message = fixture["message"] as? String, popupMessages.contains(message),
                  let name = fixture["name"] as? String,
                  let payload = (fixture["payload"] as? String).flatMap({ Data(base64Encoded: $0) }),
                  let expected = fixture["expected"] as? [String: Any] else { return nil }
            return OverlayGolden(name: name, message: message, payload: payload, expected: expected)
        }
    }

    private static func expectRichLines(_ lines: [MingaRichLine], _ expected: [[String: Any]], _ label: String) {
        #expect(lines.map { UInt64($0.lineType) } == expected.map { number($0["LineType"]) }, "\(label) line types")
        for (line, want) in zip(lines, expected) {
            let segments = list(want["Segments"])
            #expect(line.segments.map { [UInt64($0.style), UInt64($0.rgb), UInt64($0.flags), UInt64($0.linkID)] }
                == segments.map { [number($0["Style"]), number($0["FG"]), number($0["Flags"]), number($0["LinkID"])] }, "\(label) segment styles")
            for (segment, item) in zip(line.segments, segments) { expectText(segment.text, item["Text"], "\(label) segment text") }
        }
    }

    private static func expectCompletion(_ completion: MingaCompletion?, _ expected: [String: Any], _ label: String) {
        guard number(expected["Visible"]) == 1 else {
            #expect(completion == nil, "\(label): hidden"); return
        }
        guard let completion else { Issue.record("\(label): completion missing"); return }
        #expect([UInt64(completion.anchorRow), UInt64(completion.anchorCol), UInt64(completion.selectedOffset), UInt64(completion.totalCount),
                 UInt64(completion.matchedCount), completion.incomplete ? 1 : 0, UInt64(completion.generation)]
            == [number(expected["CursorRow"]), number(expected["CursorCol"]), number(expected["SelectedOffset"]), number(expected["TotalCount"]),
                number(expected["MatchedCount"]), number(expected["Incomplete"]), number(expected["Generation"])], "\(label) scalars")
        expectText(completion.selectedItemID, expected["SelectedItemID"], "\(label) selected id")
        let items = list(expected["Items"])
        #expect(completion.items.count == items.count, "\(label) item count")
        for (item, want) in zip(completion.items, items) {
            #expect(UInt64(item.kind) == number(want["Kind"]), "\(label) kind")
            for (actual, key) in [(item.label, "Label"), (item.detail, "Detail"), (item.id, "ID"), (item.source, "Source")] {
                expectText(actual, want[key], "\(label) \(key)")
            }
            #expect(item.matchRanges.map { [UInt64($0.start), UInt64($0.length)] } == list(want["MatchRanges"]).map { [number($0["Start"]), number($0["Length"])] }, "\(label) ranges")
        }
        #expect(completion.documentation.isEmpty, "\(label): no selection has merged documentation yet")
    }

    private static func expectHover(_ hover: MingaHoverPopup?, _ expected: [String: Any], _ label: String) {
        guard number(expected["Visible"]) == 1 else {
            #expect(hover == nil, "\(label): hidden"); return
        }
        guard let hover else { Issue.record("\(label): hover missing"); return }
        #expect([UInt64(hover.anchorRow), UInt64(hover.anchorCol), hover.focused ? 1 : 0, UInt64(hover.scrollOffset)]
            == [number(expected["AnchorRow"]), number(expected["AnchorCol"]), number(expected["Focused"]), number(expected["ScrollOffset"])], "\(label) scalars")
        #expect(hover.offer == nil, "\(label): no action has been sent")
        expectRichLines(hover.lines, list(expected["Lines"]), label)
    }

    private static func expectSignatureHelp(_ help: MingaSignatureHelp?, _ expected: [String: Any], _ label: String) {
        guard number(expected["Visible"]) == 1 else {
            #expect(help == nil, "\(label): hidden"); return
        }
        guard let help else { Issue.record("\(label): signature help missing"); return }
        #expect([UInt64(help.anchorRow), UInt64(help.anchorCol), UInt64(help.activeSignature), UInt64(help.activeParameter)]
            == [number(expected["AnchorRow"]), number(expected["AnchorCol"]), number(expected["ActiveSignature"]), number(expected["ActiveParameter"])], "\(label) scalars")
        let signatures = list(expected["Signatures"])
        #expect(help.signatures.count == signatures.count, "\(label) signature count")
        for (signature, want) in zip(help.signatures, signatures) {
            expectText(signature.label, want["Label"], "\(label) label")
            expectText(signature.documentation, want["Documentation"], "\(label) documentation")
            let parameters = list(want["Parameters"])
            #expect(signature.parameters.count == parameters.count, "\(label) parameter count")
            for (parameter, item) in zip(signature.parameters, parameters) {
                expectText(parameter.label, item["Label"], "\(label) parameter label")
                expectText(parameter.documentation, item["Documentation"], "\(label) parameter documentation")
            }
        }
    }

    private static func expectFloatPopup(_ popup: MingaFloatPopup?, _ expected: [String: Any], _ label: String) {
        guard number(expected["Visible"]) == 1 else {
            #expect(popup == nil, "\(label): hidden"); return
        }
        guard let popup else { Issue.record("\(label): float popup missing"); return }
        #expect([UInt64(popup.width), UInt64(popup.height)] == [number(expected["Width"]), number(expected["Height"])], "\(label) size")
        expectText(popup.title, expected["Title"], "\(label) title")
        let lines = expected["Lines"] as? [Any] ?? []
        #expect(popup.lines.count == lines.count, "\(label) line count")
        for (line, want) in zip(popup.lines, lines) { expectText(line, want, "\(label) line") }
    }

    /// The documentation each `gui_completion_selection` golden sends, as its styled lines decode: line type, style and text of each segment.
    private static let selectionDocumentation: [String: [String]] = [
        "gui_completion_selection.multibyte_id_with_docs": ["0 0 Returns λ.", "1 4 foo()"],
        "gui_completion_selection.empty_id": [],
    ]

    private static func describe(_ lines: [MingaRichLine]) -> [String] {
        lines.flatMap { line in line.segments.map { "\(line.lineType) \($0.style) \($0.text)" } }
    }

    @Test("Suite 3f: completion, hover with its action, signature help and the float popup come from the snapshot byte for byte as the BEAM encoded them")
    func popupGoldenParity() throws {
        let goldens = try Self.loadPopupGoldens()
        #expect(Set(goldens.map(\.message)) == Self.popupMessages, "every editor popup has golden fixtures")
        // The completion every selection golden belongs to: generation u32::MAX, holding both items they name.
        let completion = try Self.golden("gui_completion.typical", in: goldens)
        let hover = try Self.golden("gui_hover_popup.typical", in: goldens)
        for golden in goldens {
            var rust = MingaCoreSession()
            let commands: [Data] = switch golden.message {
            case "gui_completion_selection": [completion, golden.payload]
            case "gui_hover_action": [hover, golden.payload]
            default: [golden.payload]
            }
            let status = rust.feedData(Self.packet4(Self.overlayKeyframe(commands)))
            #expect(status.ok && status.framesCommitted == 1, "\(golden.name): commits")
            let snapshot = rust.chromeSnapshot()
            switch golden.message {
            case "gui_completion": Self.expectCompletion(snapshot.completion, golden.expected, golden.name)
            case "gui_hover_popup": Self.expectHover(snapshot.hover, golden.expected, golden.name)
            case "gui_signature_help": Self.expectSignatureHelp(snapshot.signatureHelp, golden.expected, golden.name)
            case "gui_float_popup": Self.expectFloatPopup(snapshot.floatPopup, golden.expected, golden.name)
            case "gui_hover_action":
                let offer = snapshot.hover?.offer
                if Self.number(golden.expected["Valid"]) == 1 {
                    #expect([offer?.id ?? 0, UInt64(offer?.flags ?? 0)] == [Self.number(golden.expected["OfferID"]), Self.number(golden.expected["Flags"])], "\(golden.name) offer")
                    for (actual, key) in [(offer?.openLabel, "OpenLabel"), (offer?.openKey, "OpenKey"), (offer?.actionsKey, "ActionsKey")] {
                        Self.expectText(actual ?? "", golden.expected[key], "\(golden.name) \(key)")
                    }
                } else {
                    #expect(snapshot.hover != nil && offer == nil, "\(golden.name): the popup shows no offer")
                }
            default:
                let selection = try #require(snapshot.completionSelection, "\(golden.name): selection held")
                #expect(UInt64(selection.generation) == Self.number(golden.expected["Generation"]), "\(golden.name) generation")
                Self.expectText(selection.selectedItemID, golden.expected["SelectedItemID"], "\(golden.name) id")
                #expect(Self.describe(selection.documentation) == Self.selectionDocumentation[golden.name], "\(golden.name) documentation")
                // Its generation and item match the completion, so it lands on it with its documentation.
                #expect(snapshot.completion?.selectedItemID == selection.selectedItemID, "\(golden.name) merged id")
                #expect(snapshot.completion?.documentation == selection.documentation, "\(golden.name) merged documentation")
                #expect(snapshot.hasSameCompletion(as: nil) == false)
            }
        }
    }

    @Test("Suite 3f: Swift steps over every editor popup the BEAM encodes by its framing, landing on the next command")
    func popupGoldensStepOverExactly() throws {
        for golden in try Self.loadPopupGoldens() {
            var data = golden.payload
            data.append(contentsOf: [OP_SET_CURSOR_SHAPE, CURSOR_BEAM])
            let (command, size) = try decodeCommand(data: data, offset: 0)
            #expect(command == nil && size == golden.payload.count, "\(golden.name): stepped over by its framing")
            let (next, nextSize) = try decodeCommand(data: data, offset: size)
            guard case .setCursorShape(.beam) = next else {
                Issue.record("\(golden.name): the sentinel after the command did not decode"); continue
            }
            #expect(nextSize == 2, "\(golden.name): sentinel size")
        }
    }

    /// A `gui_hover_action` offer as the BEAM frames it.
    private static func hoverActionCmd(offer: UInt64, flags: UInt8) -> Data {
        var body = Data([1])
        appendU64(&body, offer)
        body.append(flags)
        for text in ["Open", "gd", ""] { appendString16(&body, text) }
        var out = Data([OP_GUI_HOVER_ACTION])
        appendU16(&out, UInt16(body.count))
        out.append(body)
        return out
    }

    /// A visible `gui_hover_popup` with one line of one link segment.
    private static func hoverLinkCmd(linkID: UInt16) -> Data {
        var out = Data([OP_GUI_HOVER_POPUP, 1])
        for value: UInt16 in [1, 2] { appendU16(&out, value) }
        out.append(0)
        appendU16(&out, 0)
        appendU16(&out, 1)
        out.append(0)
        appendU16(&out, 1)
        out.append(14)
        appendU16(&out, linkID)
        appendString16(&out, "docs")
        return out
    }

    /// A `gui_completion_selection` with no documentation.
    private static func completionSelectionCmd(generation: UInt32, itemID: String) -> Data {
        var body = Data()
        appendU32(&body, generation)
        appendString8(&body, itemID)
        appendU16(&body, 0)
        var out = Data([OP_GUI_COMPLETION_SELECTION])
        appendU16(&out, UInt16(body.count))
        out.append(body)
        return out
    }

    @Test("Suite 3f: each popup keeps its identity until a frame sends it again; a selection or action merges, and a keyframe clears them")
    func popupIdentityMergesAndRefusals() throws {
        let goldens = try Self.loadPopupGoldens()
        let completion = try Self.golden("gui_completion.typical", in: goldens)
        let hover = try Self.golden("gui_hover_popup.typical", in: goldens)
        let help = try Self.golden("gui_signature_help.typical", in: goldens)
        let popup = try Self.golden("gui_float_popup.typical", in: goldens)

        var rust = MingaCoreSession()
        func delta(_ seq: UInt32, _ commands: [Data]) -> MingaFeedStatus {
            var frame = Self.beginFrameCmd(frameSeq: seq, baseFrameSeq: seq - 1, generation: 1)
            for command in commands { frame.append(command) }
            frame.append(Self.commitFrameCmd(frameSeq: seq, inputSeq: 0))
            defer { _ = rust.drainOutbound() }
            return rust.feedData(Self.packet4(frame))
        }
        func same(_ a: MingaChromeSnapshot, _ b: MingaChromeSnapshot) -> [Bool] {
            [a.hasSameCompletion(as: b), a.hasSameCompletionSelection(as: b), a.hasSameHover(as: b),
             a.hasSameSignatureHelp(as: b), a.hasSameFloatPopup(as: b)]
        }

        let empty = rust.chromeSnapshot()
        #expect(empty.completion == nil && empty.completionSelection == nil && empty.hover == nil && empty.signatureHelp == nil && empty.floatPopup == nil)
        // An action with no hover open is ignored.
        #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([Self.hoverActionCmd(offer: 4, flags: 1), completion, help, popup]))).framesCommitted == 1)
        _ = rust.drainOutbound()
        let first = rust.chromeSnapshot()
        #expect(first.hover == nil)
        #expect(same(first, empty) == [false, true, true, false, false])

        // A frame that sends none keeps every command; the same bytes sent again are new commands.
        #expect(delta(2, []).framesCommitted == 1)
        let retained = rust.chromeSnapshot()
        #expect(same(retained, first) == Array(repeating: true, count: 5))
        #expect(delta(3, [completion, help, popup]).framesCommitted == 1)
        let resent = rust.chromeSnapshot()
        #expect(same(resent, retained) == [false, true, true, false, false])
        #expect(resent.completion == first.completion && resent.signatureHelp == first.signatureHelp && resent.floatPopup == first.floatPopup)

        // A selection of the completion's generation for an item it holds lands and keeps the completion command; one that does not is held but changes nothing shown.
        #expect(delta(4, [Self.completionSelectionCmd(generation: .max, itemID: "foo-id")]).framesCommitted == 1)
        let selected = rust.chromeSnapshot()
        #expect(same(selected, resent) == [true, false, true, true, true])
        #expect(selected.completion?.selectedItemID == "foo-id")
        #expect(delta(5, [Self.completionSelectionCmd(generation: 1, itemID: "foo-id")]).framesCommitted == 1)
        let stale = rust.chromeSnapshot()
        #expect(!stale.hasSameCompletionSelection(as: selected) && stale.completion == selected.completion)
        #expect(stale.completionSelection?.generation == 1)

        // An action before its popup in one frame lands on it; a popup without an action keeps the offer; an action alone replaces it.
        #expect(delta(6, [Self.hoverActionCmd(offer: 9, flags: 0x03), hover]).framesCommitted == 1)
        let shown = rust.chromeSnapshot()
        #expect(shown.hover?.offer?.id == 9 && shown.hover?.offer?.flags == 0x03)
        #expect(delta(7, [hover]).framesCommitted == 1)
        let moved = rust.chromeSnapshot()
        #expect(!moved.hasSameHover(as: shown) && moved.hover?.offer?.id == 9)
        #expect(delta(8, [Self.hoverActionCmd(offer: 11, flags: 0)]).framesCommitted == 1)
        let replaced = rust.chromeSnapshot()
        #expect(replaced.hover?.offer?.id == 11 && replaced.hover?.lines == moved.hover?.lines)

        // A link to a footer action is refused (docs/GUI_PROTOCOL.md 0x96: link ids start at 2, and 0 and 1 name Open and Actions), and changes nothing.
        let footerLink = delta(9, [Self.hoverLinkCmd(linkID: 1)])
        #expect(footerLink.framesCommitted == 0 && footerLink.framesRejected == 1)
        #expect(same(rust.chromeSnapshot(), replaced) == Array(repeating: true, count: 5))
        #expect(delta(9, [Self.hoverLinkCmd(linkID: 2)]).framesCommitted == 1, "the first link id is accepted")

        // Offer 0 and a flag the shell does not know are accepted and held as sent: only Swift's retired decoder refused them.
        #expect(delta(10, [Self.hoverActionCmd(offer: 0, flags: 0), hover]).framesCommitted == 1)
        #expect(rust.chromeSnapshot().hover?.offer?.id == 0)
        #expect(delta(11, [Self.hoverActionCmd(offer: 3, flags: 0x21)]).framesCommitted == 1)
        #expect(rust.chromeSnapshot().hover?.offer?.flags == 0x21)

        // A keyframe that sends none leaves none; earlier snapshots keep what they held.
        #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([], seq: 12))).framesCommitted == 1)
        let cleared = rust.chromeSnapshot()
        #expect(cleared.completion == nil && cleared.completionSelection == nil && cleared.hover == nil
            && cleared.signatureHelp == nil && cleared.floatPopup == nil)
        rust = MingaCoreSession()
        #expect(replaced.hover?.offer?.id == 11 && first.completion?.items.count == 3)
    }
}

// MARK: - Suite 3g: The file tree, git status, sidebars and the Observatory from the chrome snapshot

extension SwiftRustDifferentialTests {
    private static let sidebarMessages: Set<String> = [
        "gui_file_tree", "gui_file_tree_selection", "gui_git_status", "gui_sidebars", "gui_observatory",
    ]

    /// The BEAM's golden fixtures for the sidebar surfaces, with the values the BEAM gave its encoder.
    private static func loadSidebarGoldens() throws -> [OverlayGolden] {
        let url = repoRoot().appendingPathComponent("test/fixtures/protocol_golden/beam_to_frontend.json")
        let fixtures = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        return fixtures.compactMap { fixture in
            guard let message = fixture["message"] as? String, sidebarMessages.contains(message),
                  let name = fixture["name"] as? String,
                  let payload = (fixture["payload"] as? String).flatMap({ Data(base64Encoded: $0) }),
                  let expected = fixture["expected"] as? [String: Any] else { return nil }
            return OverlayGolden(name: name, message: message, payload: payload, expected: expected)
        }
    }

    /// An empty list the fixture may leave out, which the snapshot must then not hold.
    private static func expectOptionalEmptyList(_ empty: MingaEmptyList?, _ expected: [String: Any]?, _ label: String) {
        guard let expected else {
            #expect(empty == nil, "\(label): no empty list"); return
        }
        expectEmptyList(empty, expected, label)
    }

    private static func expectAction(_ action: MingaEmptyListAction?, _ expected: [String: Any], _ label: String) {
        expectText(action?.id ?? "", expected["ID"], "\(label) action ID")
        for (actual, key) in [(action?.key, "Key"), (action?.label, "Label")] { expectDisplayText(actual ?? "", expected[key], "\(label) action \(key)") }
    }

    private static func expectFileTree(_ tree: MingaFileTree?, _ expected: [String: Any], _ label: String) {
        guard let tree else { Issue.record("\(label): tree missing"); return }
        #expect([UInt64(tree.treeFlags), UInt64(tree.treeState), UInt64(tree.generation), UInt64(tree.treeWidth), tree.focused ? 1 : 0]
            == [number(expected["TreeFlags"]), number(expected["TreeState"]), number(expected["Generation"]), number(expected["TreeWidth"]), number(expected["TreeFlags"]) & 0x02 == 0 ? 0 : 1], "\(label) scalars")
        for (actual, key) in [(tree.selectedID, "SelectedID"), (tree.root, "Root")] { expectText(actual, expected[key], "\(label) \(key)") }
        expectDisplayText(tree.errorReason, expected["ErrorReason"], "\(label) ErrorReason")
        let rows = list(expected["Rows"])
        #expect(tree.rows.count == rows.count, "\(label) row count")
        for (row, want) in zip(tree.rows, rows) {
            #expect([UInt64(row.pathHash), UInt64(row.rowFlags), UInt64(row.depth), UInt64(row.gitStatus), UInt64(row.diagnosticErrorCount), UInt64(row.diagnosticWarningCount),
                     UInt64(row.diagnosticInfoCount), UInt64(row.diagnosticHintCount), UInt64(row.editingType), UInt64(row.editingToken), UInt64(row.iconColor), UInt64(row.heatLevel)]
                == [number(want["PathHash"]), number(want["RowFlags"]), number(want["Depth"]), number(want["GitStatus"]), number(want["DiagnosticErrorCount"]), number(want["DiagnosticWarningCount"]),
                    number(want["DiagnosticInfoCount"]), number(want["DiagnosticHintCount"]), number(want["EditingType"]), number(want["EditingToken"]), number(want["IconColor"]), number(want["HeatLevel"])], "\(label) row scalars")
            #expect(row.guides.map(UInt64.init) == (want["Guides"] as? [Any] ?? []).map(number), "\(label) guides")
            for (actual, key) in [(row.id, "ID"), (row.path, "Path"), (row.relPath, "RelPath")] {
                expectText(actual, want[key], "\(label) row \(key)")
            }
            for (actual, key) in [(row.name, "Name"), (row.icon, "Icon"), (row.editingText, "EditingText")] {
                expectDisplayText(actual, want[key], "\(label) row \(key)")
            }
        }
        expectOptionalEmptyList(tree.empty, object(expected["EmptyList"]), label)
        if let hint = object(expected["CloseHint"]) { expectAction(tree.closeHint, hint, "\(label) close hint") } else { #expect(tree.closeHint == nil, "\(label): no close hint") }
    }

    private static func expectGitStatus(_ status: MingaGitStatus?, _ expected: [String: Any], _ label: String) {
        guard let status else { Issue.record("\(label): git status missing"); return }
        #expect([UInt64(status.repoState), status.syncing ? 1 : 0, UInt64(status.ahead), UInt64(status.behind), UInt64(status.stashCount), status.panelID, status.commitTargetID]
            == [number(expected["RepoState"]), number(expected["Syncing"]), number(expected["Ahead"]), number(expected["Behind"]), number(expected["StashCount"]),
                number(expected["PanelID"]), number(expected["CommitTargetID"])], "\(label) scalars")
        expectText(status.entryBasePath, expected["EntryBasePath"], "\(label) EntryBasePath")
        for (actual, key) in [(status.branch, "Branch"), (status.lastCommitMessage, "LastCommitMessage")] { expectDisplayText(actual, expected[key], "\(label) \(key)") }
        let entries = list(expected["Entries"])
        #expect(status.entries.map { [UInt64($0.pathHash), UInt64($0.section), UInt64($0.status)] } == entries.map { [number($0["PathHash"]), number($0["Section"]), number($0["Status"])] }, "\(label) entries")
        for (entry, want) in zip(status.entries, entries) { expectText(entry.path, want["Path"], "\(label) entry path") }
        let toast = object(expected["Toast"]) ?? [:]
        if number(toast["Present"]) == 1 {
            #expect([UInt64(status.toast?.level ?? 9), UInt64(status.toast?.action ?? 9), status.toast?.id ?? 0]
                == [number(toast["Level"]), number(toast["Action"]), number(toast["ID"])], "\(label) toast")
            expectDisplayText(status.toast?.message ?? "", toast["Message"], "\(label) toast message")
        } else {
            #expect(status.toast == nil, "\(label): no toast")
        }
        expectEmptyList(status.empty, object(expected["Empty"]), label)
        #expect(status.warnings.isEmpty, "\(label): the BEAM sends only known sections")
    }

    private static func expectSidebars(_ sidebars: MingaSidebars?, _ expected: [String: Any], _ label: String) {
        guard let sidebars else { Issue.record("\(label): sidebars missing"); return }
        expectText(sidebars.activeID, expected["ActiveID"], "\(label) active id")
        let items = list(expected["Sidebars"])
        #expect(sidebars.sidebars.map { [UInt64($0.order), UInt64($0.flags), UInt64($0.preferredWidth), UInt64($0.badgeCount)] }
            == items.map { [number($0["Order"]), number($0["Flags"]), number($0["PreferredWidth"]), number($0["BadgeCount"])] }, "\(label) scalars")
        for (sidebar, want) in zip(sidebars.sidebars, items) {
            for (actual, key) in [(sidebar.id, "ID"), (sidebar.semanticKind, "SemanticKind")] {
                expectText(actual, want[key], "\(label) \(key)")
            }
            for (actual, key) in [(sidebar.displayName, "DisplayName"), (sidebar.icon, "Icon")] {
                expectDisplayText(actual, want[key], "\(label) \(key)")
            }
        }
    }

    private static func expectObservatory(_ nodes: [MingaObservatoryNode]?, _ expected: [String: Any], _ label: String) {
        guard number(object(expected["Header"])?["Visible"]) == 1 else {
            #expect(nodes == nil, "\(label): hidden"); return
        }
        guard let nodes else { Issue.record("\(label): observatory missing"); return }
        let want = list(expected["Nodes"])
        #expect(nodes.map { [UInt64($0.processClass), UInt64($0.depth), UInt64($0.memory), UInt64($0.messageQueueLength), UInt64($0.reductions)] }
            == want.map { [number($0["Class"]), number($0["Depth"]), number($0["Memory"]), number($0["MessageQueueLen"]), number($0["Reductions"])] }, "\(label) scalars")
        // The last sparkline sent for a pid is the one its node shows, as Swift's retired decoder kept it.
        var samples: [String: [UInt64]] = [:]
        for sparkline in list(expected["Sparklines"]) {
            samples[sparkline["Pid"] as? String ?? ""] = (sparkline["Samples"] as? [Any] ?? []).map(number)
        }
        for (node, item) in zip(nodes, want) {
            for (actual, key) in [(node.pid, "Pid"), (node.parentPID, "ParentPid")] { expectText(actual, item[key], "\(label) \(key)") }
            expectDisplayText(node.name, item["Name"], "\(label) Name")
            #expect(node.samples.map(UInt64.init) == samples[item["Pid"] as? String ?? ""] ?? [], "\(label) samples")
        }
    }

    @Test("Suite 3g: the file tree with its selection, git status, the sidebars and the Observatory come from the snapshot byte for byte as the BEAM encoded them")
    func sidebarGoldenParity() throws {
        let goldens = try Self.loadSidebarGoldens()
        #expect(Set(goldens.map(\.message)) == Self.sidebarMessages, "every sidebar surface has golden fixtures")
        for golden in goldens {
            var rust = MingaCoreSession()
            let status = rust.feedData(Self.packet4(Self.overlayKeyframe([golden.payload])))
            #expect(status.ok && status.framesCommitted == 1, "\(golden.name): commits")
            let snapshot = rust.chromeSnapshot()
            switch golden.message {
            case "gui_file_tree":
                Self.expectFileTree(snapshot.fileTree, golden.expected, golden.name)
            case "gui_file_tree_selection":
                let selection = try #require(snapshot.fileTreeSelection, "\(golden.name): selection held")
                #expect([UInt64(selection.generation), selection.focused ? 1 : 0] == [Self.number(golden.expected["Generation"]), Self.number(golden.expected["Flags"]) & 1], "\(golden.name) scalars")
                Self.expectText(selection.selectedID, golden.expected["SelectedID"], "\(golden.name) id")
                #expect(snapshot.fileTree == nil, "\(golden.name): a selection makes no tree")
            case "gui_git_status": Self.expectGitStatus(snapshot.gitStatus, golden.expected, golden.name)
            case "gui_sidebars": Self.expectSidebars(snapshot.sidebars, golden.expected, golden.name)
            default: Self.expectObservatory(snapshot.observatory, golden.expected, golden.name)
            }
        }
    }

    @Test("Suite 3g: Swift steps over every sidebar surface the BEAM encodes by its framing, landing on the next command")
    func sidebarGoldensStepOverExactly() throws {
        for golden in try Self.loadSidebarGoldens() {
            var data = golden.payload
            data.append(contentsOf: [OP_SET_CURSOR_SHAPE, CURSOR_BEAM])
            let (command, size) = try decodeCommand(data: data, offset: 0)
            #expect(command == nil && size == golden.payload.count, "\(golden.name): stepped over by its framing")
            let (next, nextSize) = try decodeCommand(data: data, offset: size)
            guard case .setCursorShape(.beam) = next else {
                Issue.record("\(golden.name): the sentinel after the command did not decode"); continue
            }
            #expect(nextSize == 2, "\(golden.name): sentinel size")
        }
    }

    /// A v4 `gui_file_tree` in `state` with one row per id, and an empty list when `emptyTitle` is given.
    private static func fileTreeCmd(generation: UInt32, state: UInt8 = 3, flags: UInt8 = 0x03, selectedID: String = "", ids: [String] = [], emptyTitle: String? = nil) -> Data {
        var body = Data([4, flags, state])
        appendU32(&body, generation)
        appendString16(&body, selectedID)
        appendString16(&body, "/project")
        appendU16(&body, 30)
        appendU16(&body, UInt16(ids.count))
        appendString16(&body, "")
        for (index, id) in ids.enumerated() {
            appendU32(&body, UInt32(index))
            appendU16(&body, 0)
            body.append(contentsOf: [0, 0])
            for _ in 0..<4 { appendU16(&body, 0) }
            body.append(0) // guides
            for text in [id, "/project/\(id)", id, id] { appendString16(&body, text) }
            appendString8(&body, "")
            body.append(0xFF)
            appendU32(&body, 0)
            appendString16(&body, "")
            body.append(contentsOf: [0x6D, 0x80, 0x86, 0xFF])
        }
        if let emptyTitle {
            appendString8(&body, "")
            appendString16(&body, emptyTitle)
            appendString16(&body, "")
            body.append(contentsOf: [0, 0])
        }
        var out = Data([OP_GUI_FILE_TREE])
        appendU32(&out, UInt32(body.count))
        out.append(body)
        return out
    }

    private static func fileTreeSelectionCmd(generation: UInt32, id: String, focused: Bool) -> Data {
        var body = Data([focused ? 1 : 0])
        appendU32(&body, generation)
        appendString16(&body, id)
        var out = Data([OP_GUI_FILE_TREE_SELECTION])
        appendU16(&out, UInt16(body.count))
        out.append(body)
        return out
    }

    /// A `gui_git_status` with one entry per section, an optional toast, and the given panel and commit target ids.
    private static func gitStatusCmd(
        syncing: UInt8 = 0, branch: Data = Data("main".utf8), sections: [UInt8] = [], toast: Data? = nil,
        basePath: Data = Data("/repo".utf8), lastCommitMessage: Data = Data(), panelID: UInt64, commitTargetID: UInt64
    ) -> Data {
        var out = Data([OP_GUI_GIT_STATUS, 0, syncing])
        func appendBytes16(_ bytes: Data) {
            appendU16(&out, UInt16(bytes.count))
            out.append(bytes)
        }
        appendU16(&out, 0)
        appendU16(&out, 0)
        appendBytes16(branch)
        appendU16(&out, UInt16(sections.count))
        for (index, section) in sections.enumerated() {
            appendU32(&out, UInt32(index))
            out.append(contentsOf: [section, 1])
            appendString16(&out, "lib/\(index).ex")
        }
        if let toast {
            out.append(contentsOf: [1, 0, 0])
            appendBytes16(toast)
            appendU64(&out, 7)
        } else {
            out.append(0)
        }
        appendBytes16(basePath)
        appendBytes16(lastCommitMessage)
        appendU16(&out, 0)
        appendU32(&out, 0)
        out.append(0)
        appendU64(&out, panelID)
        appendU64(&out, commitTargetID)
        out.append(Data(repeating: 0, count: 7))
        return out
    }

    /// A visible `gui_observatory` whose header claims `count` nodes and that holds one node per pid.
    private static func observatoryCmd(count: UInt16, pids: [String]) -> Data {
        func section(_ id: UInt8, _ payload: Data) -> Data {
            var out = Data([id])
            appendU16(&out, UInt16(payload.count))
            out.append(payload)
            return out
        }
        var header = Data([1])
        appendU16(&header, count)
        var body = section(0x01, header)
        for pid in pids {
            var node = Data()
            appendString8(&node, pid)
            appendString8(&node, "")
            appendString16(&node, "Proc")
            node.append(contentsOf: [0, 0])
            appendU32(&node, 1)
            appendU16(&node, 0)
            appendU32(&node, 1)
            body.append(section(0x02, node))
        }
        var out = Data([OP_GUI_OBSERVATORY])
        appendU32(&out, UInt32(body.count))
        out.append(body)
        return out
    }

    /// Text fields of one sidebar test command as raw bytes, so a test can send bytes that are not UTF-8.
    private struct SidebarText {
        var selectedID = Data("/project/a".utf8)
        var root = Data("/project".utf8)
        var errorReason = Data()
        var rowID = Data("/project/a".utf8)
        var rowPath = Data("/project/a".utf8)
        var rowRelPath = Data("a".utf8)
        var rowName = Data("a".utf8)
        var rowIcon = Data("i".utf8)
        var rowEditingText = Data()
        var closeHint: (id: Data, key: Data, label: Data)? = nil
        var activeID = Data("git".utf8)
        var sidebarID = Data("git".utf8)
        var displayName = Data("Git".utf8)
        var sidebarIcon = Data("g".utf8)
        var pid = Data("<0.1.0>".utf8)
        var parentPID = Data()
        var processName = Data("Proc".utf8)
    }

    private static func appendBytes8(_ out: inout Data, _ bytes: Data) {
        out.append(UInt8(bytes.count))
        out.append(bytes)
    }

    private static func appendBytes16(_ out: inout Data, _ bytes: Data) {
        appendU16(&out, UInt16(bytes.count))
        out.append(bytes)
    }

    /// A v4 `gui_file_tree` of generation 5 with one row, and with an empty list and `text.closeHint` when one is given, since only an empty folder carries a close hint.
    private static func fileTreeCmd(_ text: SidebarText) -> Data {
        let emptyFolder = text.closeHint != nil
        var body = Data([4, 0x03, emptyFolder ? 2 : 3])
        appendU32(&body, 5)
        appendBytes16(&body, text.selectedID)
        appendBytes16(&body, text.root)
        appendU16(&body, 30)
        appendU16(&body, emptyFolder ? 0 : 1)
        appendBytes16(&body, text.errorReason)
        if !emptyFolder {
            appendU32(&body, 1)
            appendU16(&body, 0)
            body.append(contentsOf: [0, 0])
            for _ in 0..<4 { appendU16(&body, 0) }
            body.append(0) // guides
            for bytes in [text.rowID, text.rowPath, text.rowRelPath, text.rowName] { appendBytes16(&body, bytes) }
            appendBytes8(&body, text.rowIcon)
            body.append(2) // rename
            appendU32(&body, 9)
            appendBytes16(&body, text.rowEditingText)
            body.append(contentsOf: [0x6D, 0x80, 0x86, 0xFF])
        }
        if let hint = text.closeHint {
            appendString8(&body, "")
            appendString16(&body, "Empty.")
            appendString16(&body, "")
            body.append(contentsOf: [0, 0])
            appendBytes8(&body, hint.id)
            appendBytes16(&body, hint.key)
            appendBytes16(&body, hint.label)
        }
        var out = Data([OP_GUI_FILE_TREE])
        appendU32(&out, UInt32(body.count))
        out.append(body)
        return out
    }

    private static func fileTreeSelectionCmd(generation: UInt32, id: Data) -> Data {
        var body = Data([1])
        appendU32(&body, generation)
        appendBytes16(&body, id)
        var out = Data([OP_GUI_FILE_TREE_SELECTION])
        appendU16(&out, UInt16(body.count))
        out.append(body)
        return out
    }

    /// A `gui_sidebars` holding one visible sidebar.
    private static func sidebarsCmd(_ text: SidebarText) -> Data {
        var body = Data([1])
        appendU16(&body, 1)
        appendBytes16(&body, text.activeID)
        for bytes in [text.sidebarID, text.displayName, Data("git_status".utf8), text.sidebarIcon] { appendBytes16(&body, bytes) }
        appendU16(&body, 0)
        body.append(0x01)
        appendU16(&body, 280)
        appendU16(&body, 0xFFFF)
        var out = Data([OP_GUI_SIDEBARS])
        appendU32(&out, UInt32(body.count))
        out.append(body)
        return out
    }

    /// A visible `gui_observatory` holding one node.
    private static func observatoryCmd(_ text: SidebarText) -> Data {
        func section(_ id: UInt8, _ payload: Data) -> Data {
            var out = Data([id])
            appendU16(&out, UInt16(payload.count))
            out.append(payload)
            return out
        }
        var header = Data([1])
        appendU16(&header, 1)
        var node = Data()
        appendBytes8(&node, text.pid)
        appendBytes8(&node, text.parentPID)
        appendBytes16(&node, text.processName)
        node.append(contentsOf: [0, 0])
        appendU32(&node, 1)
        appendU16(&node, 0)
        appendU32(&node, 1)
        var body = section(0x01, header)
        body.append(section(0x02, node))
        var out = Data([OP_GUI_OBSERVATORY])
        appendU32(&out, UInt32(body.count))
        out.append(body)
        return out
    }

    @Test("Suite 3g: the core refuses a BEAM-made sidebar identifier that is not UTF-8, holds filesystem paths that are not UTF-8, and sidebar display text that is not UTF-8 reads with U+FFFD")
    func sidebarTextThatIsNotUTF8() throws {
        let bad = Data([0x61, 0xFF])
        var rust = MingaCoreSession()
        func delta(_ seq: UInt32, _ commands: [Data]) -> MingaFeedStatus {
            var frame = Self.beginFrameCmd(frameSeq: seq, baseFrameSeq: seq - 1, generation: 1)
            for command in commands { frame.append(command) }
            frame.append(Self.commitFrameCmd(frameSeq: seq, inputSeq: 0))
            defer { _ = rust.drainOutbound() }
            return rust.feedData(Self.packet4(frame))
        }
        let valid = SidebarText()
        #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([
            Self.fileTreeCmd(valid), Self.sidebarsCmd(valid), Self.observatoryCmd(valid),
        ]))).framesCommitted == 1)
        _ = rust.drainOutbound()
        let before = rust.chromeSnapshot()

        // An identifier the BEAM makes that is not UTF-8 is malformed: the core refuses the frame and keeps what it held.
        func with(_ edit: (inout SidebarText) -> Void) -> SidebarText {
            var text = valid
            edit(&text)
            return text
        }
        let refused: [(String, Data)] = [
            ("the close hint's id", Self.fileTreeCmd(with { $0.closeHint = (bad, Data("q".utf8), Data("close".utf8)) })),
            ("the sidebar host's active id", Self.sidebarsCmd(with { $0.activeID = bad })),
            ("a sidebar's id", Self.sidebarsCmd(with { $0.sidebarID = bad })),
            ("an Observatory pid", Self.observatoryCmd(with { $0.pid = bad })),
            ("an Observatory parent pid", Self.observatoryCmd(with { $0.parentPID = bad })),
        ]
        for (label, command) in refused {
            let status = delta(2, [command])
            #expect(status.framesCommitted == 0 && status.framesRejected == 1, "\(label): refused")
            let after = rust.chromeSnapshot()
            #expect(after.hasSameFileTree(as: before) && after.hasSameFileTreeSelection(as: before) && after.hasSameSidebars(as: before) && after.hasSameObservatory(as: before), "\(label): unchanged")
        }

        // Filesystem paths are held as the filesystem's bytes and the frame commits; Swift reads each as "", as its file tree decoder did before the core owned the command.
        let paths = with { $0.selectedID = bad; $0.root = bad; $0.rowID = bad; $0.rowPath = bad; $0.rowRelPath = bad }
        #expect(delta(2, [Self.fileTreeCmd(paths), Self.fileTreeSelectionCmd(generation: 5, id: bad)]).framesCommitted == 1)
        let held = rust.chromeSnapshot()
        let pathRow = try #require(held.fileTree?.rows.first)
        #expect(pathRow.id == "" && pathRow.path == "" && pathRow.relPath == "" && pathRow.name == "a")
        #expect(held.fileTree?.root == "" && held.fileTree?.selectedID == "" && held.fileTreeSelection?.selectedID == "")
        // Each such path reports that it is lossy, so the shell builds no local URL from it.
        #expect(pathRow.pathIsLossy && held.fileTree?.rootIsLossy == true && !pathRow.editingTextIsLossy)

        // Display text is held as sent and reads with U+FFFD.
        let lossy = with {
            $0.rowName = bad; $0.rowIcon = bad; $0.rowEditingText = bad; $0.errorReason = bad
            $0.displayName = bad; $0.sidebarIcon = bad; $0.processName = bad
        }
        #expect(delta(3, [Self.fileTreeCmd(lossy), Self.sidebarsCmd(lossy), Self.observatoryCmd(lossy)]).framesCommitted == 1)
        let shown = rust.chromeSnapshot()
        let row = try #require(shown.fileTree?.rows.first)
        #expect(row.name == "a\u{FFFD}" && row.icon == "a\u{FFFD}" && row.editingText == "a\u{FFFD}")
        // Rename text that is not UTF-8 reports that it is lossy, so confirming it unchanged renames nothing.
        #expect(row.editingTextIsLossy && !row.pathIsLossy && shown.fileTree?.rootIsLossy == false)
        #expect(row.id == "/project/a" && shown.fileTree?.errorReason == "a\u{FFFD}")
        let sidebar = try #require(shown.sidebars?.sidebars.first)
        #expect(sidebar.displayName == "a\u{FFFD}" && sidebar.icon == "a\u{FFFD}" && sidebar.id == "git")
        #expect(shown.observatory?.first?.name == "a\u{FFFD}" && shown.observatory?.first?.pid == "<0.1.0>")

        // The close hint's key and label are display text too.
        let hinted = with { $0.closeHint = (Data("tree_close:5".utf8), bad, bad) }
        #expect(delta(4, [Self.fileTreeCmd(hinted)]).framesCommitted == 1)
        let hint = try #require(rust.chromeSnapshot().fileTree?.closeHint)
        #expect(hint.id == "tree_close:5" && hint.key == "a\u{FFFD}" && hint.label == "a\u{FFFD}")
    }

    @Test("Suite 3g: a file tree selection lands only on the tree of its generation; git status shows by its panel id; each surface keeps its identity until sent again; a keyframe clears them")
    func sidebarIdentityMergesAndRefusals() throws {
        let goldens = try Self.loadSidebarGoldens()
        let sidebars = try Self.golden("gui_sidebars.sorted_by_order", in: goldens)
        let observatory = try Self.golden("gui_observatory.typical", in: goldens)
        let tree = Self.fileTreeCmd(generation: 5, selectedID: "a", ids: ["a", "b"])

        var rust = MingaCoreSession()
        func delta(_ seq: UInt32, _ commands: [Data]) -> MingaFeedStatus {
            var frame = Self.beginFrameCmd(frameSeq: seq, baseFrameSeq: seq - 1, generation: 1)
            for command in commands { frame.append(command) }
            frame.append(Self.commitFrameCmd(frameSeq: seq, inputSeq: 0))
            defer { _ = rust.drainOutbound() }
            return rust.feedData(Self.packet4(frame))
        }
        func same(_ a: MingaChromeSnapshot, _ b: MingaChromeSnapshot) -> [Bool] {
            [a.hasSameFileTree(as: b), a.hasSameFileTreeSelection(as: b), a.hasSameGitStatus(as: b), a.hasSameSidebars(as: b), a.hasSameObservatory(as: b)]
        }

        let empty = rust.chromeSnapshot()
        #expect(empty.fileTree == nil && empty.fileTreeSelection == nil && empty.gitStatus == nil && empty.sidebars == nil && empty.observatory == nil)
        let git = Self.gitStatusCmd(sections: [0, 9, 3], panelID: 4, commitTargetID: 5)
        #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([tree, git, sidebars, observatory]))).framesCommitted == 1)
        _ = rust.drainOutbound()
        let first = rust.chromeSnapshot()
        #expect(same(first, empty) == [false, true, false, false, false])
        // An unknown section is accepted: its entry is dropped and the core reports it for Swift's warning log, as Swift's decoder did.
        #expect(first.gitStatus?.entries.map(\.section) == [0, 3])
        #expect(first.gitStatus?.warnings == ["Invalid git status section: 9"])

        // A frame that sends none keeps every command; the same bytes sent again are new commands.
        #expect(delta(2, []).framesCommitted == 1)
        let retained = rust.chromeSnapshot()
        #expect(same(retained, first) == Array(repeating: true, count: 5))
        #expect(delta(3, [tree, git, sidebars, observatory]).framesCommitted == 1)
        let resent = rust.chromeSnapshot()
        #expect(same(resent, retained) == [false, true, false, false, false])
        #expect(resent.fileTree == first.fileTree && resent.gitStatus == first.gitStatus && resent.sidebars == first.sidebars && resent.observatory == first.observatory)

        // A selection of the tree's generation lands without a new tree command; an id the tree does not hold still moves focus.
        #expect(delta(4, [Self.fileTreeSelectionCmd(generation: 5, id: "b", focused: false)]).framesCommitted == 1)
        let selected = rust.chromeSnapshot()
        #expect(same(selected, resent) == [true, false, true, true, true])
        #expect(selected.fileTree?.selectedID == "b" && selected.fileTree?.focused == false)
        #expect(delta(5, [Self.fileTreeSelectionCmd(generation: 5, id: "gone", focused: true)]).framesCommitted == 1)
        let refocused = rust.chromeSnapshot()
        #expect(refocused.fileTree?.selectedID == "b" && refocused.fileTree?.focused == true)
        // A selection of another generation is held but leaves the tree as it was.
        #expect(delta(6, [Self.fileTreeSelectionCmd(generation: 4, id: "a", focused: false)]).framesCommitted == 1)
        let stale = rust.chromeSnapshot()
        #expect(!stale.hasSameFileTreeSelection(as: refocused) && stale.fileTree == refocused.fileTree)
        #expect(stale.fileTreeSelection?.generation == 4)
        // A tree and then its selection in one frame land in wire order; a new tree clears the held selection.
        #expect(delta(7, [Self.fileTreeCmd(generation: 6, ids: ["a", "b"]), Self.fileTreeSelectionCmd(generation: 6, id: "a", focused: false)]).framesCommitted == 1)
        #expect(rust.chromeSnapshot().fileTree?.selectedID == "a")
        #expect(delta(8, [Self.fileTreeCmd(generation: 7, ids: ["a"])]).framesCommitted == 1)
        let fresh = rust.chromeSnapshot()
        #expect(fresh.fileTreeSelection == nil && fresh.fileTree?.generation == 7)

        // A git status with panel id 0 is held hidden with its toast and syncing state.
        #expect(delta(9, [Self.gitStatusCmd(syncing: 1, toast: Data("Pushed".utf8), panelID: 0, commitTargetID: 0)]).framesCommitted == 1)
        let hidden = try #require(rust.chromeSnapshot().gitStatus)
        #expect(hidden.panelID == 0 && hidden.syncing && hidden.toast?.message == "Pushed")

        // Frames the protocol does not allow: the core refuses each and changes nothing.
        let before = rust.chromeSnapshot()
        for (label, bad) in [
            ("an empty list on a ready tree", Self.fileTreeCmd(generation: 8, ids: ["a"], emptyTitle: "Nothing")),
            ("an Observatory count the nodes do not match", Self.observatoryCmd(count: 2, pids: ["<0.1.0>"])),
        ] {
            let status = delta(10, [bad])
            #expect(status.framesCommitted == 0 && status.framesRejected == 1, "\(label): refused")
            #expect(same(rust.chromeSnapshot(), before) == Array(repeating: true, count: 5), "\(label): unchanged")
        }
        #expect(delta(10, [Self.observatoryCmd(count: 1, pids: ["<0.1.0>"])]).framesCommitted == 1, "a matching count is accepted")

        // A git status base path that is not UTF-8 is a filesystem path: it is held as sent and the frame commits.
        #expect(delta(11, [Self.gitStatusCmd(basePath: Data([0x2F, 0xFF]), panelID: 4, commitTargetID: 5)]).framesCommitted == 1)
        #expect(rust.chromeSnapshot().gitStatus.map { $0.entryBasePath == "" && $0.entryBasePathIsLossy } == true)

        // Values only Swift's retired decoder refused are accepted: a syncing byte above 1 reads as syncing, and a panel without a commit target shows the panel.
        #expect(delta(12, [Self.gitStatusCmd(syncing: 2, panelID: 4, commitTargetID: 5)]).framesCommitted == 1)
        #expect(rust.chromeSnapshot().gitStatus?.syncing == true)
        #expect(delta(13, [Self.gitStatusCmd(panelID: 4, commitTargetID: 0)]).framesCommitted == 1)
        #expect(rust.chromeSnapshot().gitStatus.map { $0.panelID == 4 && $0.commitTargetID == 0 } == true)

        // Display text that is not UTF-8 is held as sent and reads with U+FFFD: the branch, the last commit message and the toast.
        let display = Self.gitStatusCmd(
            branch: Data([0x6D, 0xFF]), toast: Data([0xFE]), lastCommitMessage: Data("fix ".utf8) + Data([0xC0]), panelID: 4, commitTargetID: 5
        )
        #expect(delta(14, [display]).framesCommitted == 1)
        let lossy = try #require(rust.chromeSnapshot().gitStatus)
        #expect(lossy.branch == "m\u{FFFD}" && lossy.lastCommitMessage == "fix \u{FFFD}" && lossy.toast?.message == "\u{FFFD}")
        // A last commit message that is not UTF-8 reports that it is lossy, so amend mode does not prefill it.
        #expect(lossy.lastCommitMessageIsLossy && !lossy.entryBasePathIsLossy)

        // A keyframe that sends none leaves none; earlier snapshots keep what they held.
        #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([], seq: 15))).framesCommitted == 1)
        let cleared = rust.chromeSnapshot()
        #expect(cleared.fileTree == nil && cleared.fileTreeSelection == nil && cleared.gitStatus == nil && cleared.sidebars == nil && cleared.observatory == nil)
        rust = MingaCoreSession()
        #expect(first.sidebars?.sidebars.count == 3 && refocused.fileTree?.rows.count == 2)
    }
}

// MARK: - Suite 3h: The diagnostics, output and quickfix drawers from the chrome snapshot

extension SwiftRustDifferentialTests {
    private static let drawerMessages: Set<String> = ["gui_diagnostics_drawer", "gui_output_drawer", "gui_quickfix_drawer"]

    /// The BEAM's golden fixtures for the list drawers, with the values the BEAM gave its encoder.
    private static func loadDrawerGoldens() throws -> [OverlayGolden] {
        let url = repoRoot().appendingPathComponent("test/fixtures/protocol_golden/beam_to_frontend.json")
        let fixtures = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        return fixtures.compactMap { fixture in
            guard let message = fixture["message"] as? String, drawerMessages.contains(message),
                  let name = fixture["name"] as? String,
                  let payload = (fixture["payload"] as? String).flatMap({ Data(base64Encoded: $0) }),
                  let expected = fixture["expected"] as? [String: Any] else { return nil }
            return OverlayGolden(name: name, message: message, payload: payload, expected: expected)
        }
    }

    private static func expectHints(_ hints: [MingaTasksDrawerHint], _ expected: Any?, _ label: String) {
        let want = list(expected)
        #expect(hints.count == want.count, "\(label) hint count")
        for (hint, item) in zip(hints, want) {
            expectText(hint.key, item["Key"], "\(label) hint key")
            expectText(hint.label, item["Label"], "\(label) hint label")
        }
    }

    private static func expectDiagnosticsDrawer(_ snapshot: MingaChromeSnapshot, _ expected: [String: Any], _ label: String) {
        guard let drawer = snapshot.diagnosticsDrawer else { Issue.record("\(label): drawer missing"); return }
        #expect([drawer.offer, UInt64(drawer.focused), drawer.selectedID] == [number(expected["Offer"]), number(expected["Focused"]), number(expected["SelectedID"])], "\(label) scalars")
        expectText(drawer.title, expected["Title"], "\(label) title")
        expectHints(drawer.hints, expected["Hints"], label)
        expectEmptyList(drawer.empty, object(expected["Empty"]), "\(label) empty")
        let rows = list(expected["Rows"])
        let held = snapshot.diagnosticsDrawerRows
        #expect(drawer.rowCount == rows.count && held.count == rows.count, "\(label) row count")
        for (row, want) in zip(held, rows) {
            #expect([row.id, UInt64(row.severity)] == [number(want["ID"]), number(want["Severity"])], "\(label) row scalars")
            for (actual, key) in [(row.message, "Message"), (row.location, "Location"), (row.producer, "Producer")] { expectText(actual, want[key], "\(label) row \(key)") }
        }
    }

    private static func expectQuickfixDrawer(_ snapshot: MingaChromeSnapshot, _ expected: [String: Any], _ label: String) {
        guard let drawer = snapshot.quickfixDrawer else { Issue.record("\(label): drawer missing"); return }
        #expect([drawer.offer, UInt64(drawer.focused), UInt64(drawer.selectedID), UInt64(drawer.currentID)]
            == [number(expected["Offer"]), number(expected["Focused"]), number(expected["SelectedID"]), number(expected["CurrentID"])], "\(label) scalars")
        expectText(drawer.title, expected["Title"], "\(label) title")
        expectHints(drawer.hints, expected["Hints"], label)
        let rows = list(expected["Rows"])
        let held = snapshot.quickfixDrawerRows
        #expect(drawer.rowCount == rows.count && held.count == rows.count, "\(label) row count")
        for (row, want) in zip(held, rows) {
            expectText(row.location, want["Location"], "\(label) row location")
            expectText(row.text, want["Text"], "\(label) row text")
        }
    }

    private static func expectOutputDrawer(_ snapshot: MingaChromeSnapshot, _ expected: [String: Any], _ label: String) {
        guard number(expected["Offer"]) != 0, number(expected["StreamInstance"]) != 0 else {
            #expect(snapshot.outputDrawer == nil && snapshot.outputDrawerRows.isEmpty, "\(label): hidden"); return
        }
        guard let drawer = snapshot.outputDrawer else { Issue.record("\(label): drawer missing"); return }
        #expect([drawer.offer, UInt64(drawer.streamInstance), drawer.focused ? 1 : 0, UInt64(drawer.levelMask), UInt64(drawer.subsystemMask), UInt64(drawer.selectedID),
                 drawer.follow ? 1 : 0, UInt64(drawer.heightPercent), UInt64(drawer.firstRetainedID), UInt64(drawer.anchorID), UInt64(drawer.resumeGeneration),
                 UInt64(drawer.scrollSequence), drawer.filtersChanged ? 1 : 0]
            == ["Offer", "StreamInstance", "Focused", "LevelMask", "SubsystemMask", "SelectedID", "Follow", "HeightPercent", "FirstRetainedID", "AnchorID",
                "ResumeGeneration", "ScrollSequence", "FiltersChanged"].map { number(expected[$0]) }, "\(label) scalars")
        for (actual, key) in [(drawer.title, "Title"), (drawer.query, "Query"), (drawer.levelLabel, "LevelLabel"), (drawer.subsystemLabel, "SubsystemLabel")] { expectText(actual, expected[key], "\(label) \(key)") }
        let rows = list(expected["Rows"])
        let held = snapshot.outputDrawerRows
        #expect(held.count == rows.count, "\(label) row count")
        for (index, (row, want)) in zip(held, rows).enumerated() {
            #expect([UInt64(row.id), UInt64(row.level), UInt64(row.subsystem), UInt64(row.tsSecs), row.hasSource ? 1 : 0]
                == [number(want["ID"]), number(want["Level"]), number(want["Subsystem"]), number(want["TsSecs"]), number(want["HasSource"])], "\(label) row scalars")
            #expect(held.id(at: index) == row.id, "\(label) row id read alone")
            expectText(row.text, want["Text"], "\(label) row text")
        }
    }

    @Test("Suite 3h: the diagnostics, output and quickfix drawers come from the snapshot byte for byte as the BEAM encoded them")
    func drawerGoldenParity() throws {
        let goldens = try Self.loadDrawerGoldens()
        #expect(Set(goldens.map(\.message)) == Self.drawerMessages, "every list drawer has golden fixtures")
        for golden in goldens {
            var rust = MingaCoreSession()
            let status = rust.feedData(Self.packet4(Self.overlayKeyframe([golden.payload])))
            #expect(status.ok && status.framesCommitted == 1, "\(golden.name): commits")
            let snapshot = rust.chromeSnapshot()
            switch golden.message {
            case "gui_diagnostics_drawer": Self.expectDiagnosticsDrawer(snapshot, golden.expected, golden.name)
            case "gui_quickfix_drawer": Self.expectQuickfixDrawer(snapshot, golden.expected, golden.name)
            default: Self.expectOutputDrawer(snapshot, golden.expected, golden.name)
            }
        }
    }

    @Test("Suite 3h: Swift steps over every list drawer the BEAM encodes by its framing, landing on the next command")
    func drawerGoldensStepOverExactly() throws {
        for golden in try Self.loadDrawerGoldens() {
            var data = golden.payload
            data.append(contentsOf: [OP_SET_CURSOR_SHAPE, CURSOR_BEAM])
            let (command, size) = try decodeCommand(data: data, offset: 0)
            #expect(command == nil && size == golden.payload.count, "\(golden.name): stepped over by its framing")
            let (next, nextSize) = try decodeCommand(data: data, offset: size)
            guard case .setCursorShape(.beam) = next else {
                Issue.record("\(golden.name): the sentinel after the command did not decode"); continue
            }
            #expect(nextSize == 2, "\(golden.name): sentinel size")
        }
    }

    private static func appendString32(_ out: inout Data, _ text: String) {
        appendU32(&out, UInt32(text.utf8.count))
        out.append(contentsOf: text.utf8)
    }

    /// A `gui_diagnostics_drawer` for `offer`: a replacement with one row per id when `rows` is given, otherwise a metadata update.
    private static func diagnosticsCmd(offer: UInt64, selectedID: UInt64 = 0, replace: UInt8? = nil, rows: [(id: UInt64, severity: UInt8)]? = nil) -> Data {
        var body = Data()
        appendU64(&body, offer)
        body.append(0)
        appendU64(&body, selectedID)
        appendString16(&body, offer == 0 ? "" : "Diagnostics")
        body.append(0) // hints
        appendString8(&body, "")
        appendString16(&body, "")
        appendString16(&body, "")
        body.append(contentsOf: [0, 0]) // empty: selected, actions
        body.append(replace ?? (rows == nil ? 0 : 1))
        appendU32(&body, UInt32(rows?.count ?? 0))
        for row in rows ?? [] {
            appendU64(&body, row.id)
            body.append(row.severity)
            appendString32(&body, "problem \(row.id)")
            appendString16(&body, "1:1")
            appendString32(&body, "elixir")
        }
        return len32Command(OP_GUI_DIAGNOSTICS_DRAWER, body)
    }

    /// A `gui_quickfix_drawer` for `offer`: a replacement with `rows` when given, otherwise a metadata update.
    private static func quickfixCmd(offer: UInt64, selectedID: UInt32 = 0, replace: UInt8? = nil, rows: [String]? = nil) -> Data {
        var body = Data()
        appendU64(&body, offer)
        body.append(0)
        appendU32(&body, selectedID)
        appendU32(&body, 0)
        appendString16(&body, "grep")
        body.append(0)
        body.append(replace ?? (rows == nil ? 0 : 1))
        appendU32(&body, UInt32(rows?.count ?? 0))
        for text in rows ?? [] {
            appendString16(&body, "lib/a.ex:1")
            appendString32(&body, text)
        }
        return len32Command(OP_GUI_QUICKFIX_DRAWER, body)
    }

    /// A `gui_output_drawer` of offer 41 on stream 7 with level mask 14 unless told otherwise; `rows` are ids.
    private static func outputCmd(
        offer: UInt64 = 41, stream: UInt32 = 7, levelMask: UInt8 = 14, query: String = "", selectedID: UInt32 = 0, follow: UInt8 = 1,
        replace: UInt8, firstRetained: UInt32 = 1, rows: [UInt32] = [], level: UInt8 = 2, anchor: UInt32 = 0, changed: UInt8 = 0, trailing: Bool = false
    ) -> Data {
        var body = Data()
        appendU64(&body, offer)
        appendU32(&body, stream)
        body.append(1)
        appendString16(&body, "Messages")
        body.append(contentsOf: [levelMask, 255])
        appendString16(&body, query)
        appendU32(&body, selectedID)
        body.append(contentsOf: [follow, 30, replace])
        appendU32(&body, firstRetained)
        appendU16(&body, UInt16(rows.count))
        for id in rows {
            appendU32(&body, id)
            body.append(contentsOf: [level, 1])
            appendU32(&body, 3661)
            body.append(0)
            appendString32(&body, "message \(id)")
        }
        appendU32(&body, anchor)
        appendU32(&body, 0)
        appendU32(&body, 0)
        appendString16(&body, "Info and up")
        appendString16(&body, "All sources")
        body.append(changed)
        if trailing { body.append(0) }
        return len32Command(OP_GUI_OUTPUT_DRAWER, body)
    }

    @Test("Suite 3h: drawers keep or merge rows by today's rules, in wire order within a frame; each keeps its identity until sent again; a keyframe clears them; malformed drawers are refused")
    func drawerIdentityMergesAndRefusals() throws {
        var rust = MingaCoreSession()
        func delta(_ seq: UInt32, _ commands: [Data]) -> MingaFeedStatus {
            var frame = Self.beginFrameCmd(frameSeq: seq, baseFrameSeq: seq - 1, generation: 1)
            for command in commands { frame.append(command) }
            frame.append(Self.commitFrameCmd(frameSeq: seq, inputSeq: 0))
            defer { _ = rust.drainOutbound() }
            return rust.feedData(Self.packet4(frame))
        }
        func ids(_ snapshot: MingaChromeSnapshot) -> [UInt32] { snapshot.outputDrawerRows.map(\.id) }

        let empty = rust.chromeSnapshot()
        #expect(empty.diagnosticsDrawer == nil && empty.quickfixDrawer == nil && empty.outputDrawer == nil && empty.outputDrawerRows.isEmpty)
        #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([
            Self.diagnosticsCmd(offer: 5, selectedID: 1, rows: [(1, 1), (4, 2)]),
            Self.quickfixCmd(offer: 9, selectedID: 1, rows: ["a", "b"]),
            Self.outputCmd(replace: 1, rows: [1, 3, 5]),
        ]))).framesCommitted == 1)
        _ = rust.drainOutbound()
        let first = rust.chromeSnapshot()
        #expect(first.diagnosticsDrawerRows.map(\.id) == [1, 4] && first.quickfixDrawerRows.map(\.text) == ["a", "b"] && ids(first) == [1, 3, 5])
        #expect(rust.chromeSummary.isOpen(.diagnosticsDrawer) && rust.chromeSummary.isOpen(.outputDrawer))

        // A frame that sends none keeps every drawer and its rows.
        #expect(delta(2, []).framesCommitted == 1)
        let retained = rust.chromeSnapshot()
        #expect(retained.hasSameDiagnosticsDrawer(as: first) && retained.hasSameQuickfixDrawer(as: first) && retained.hasSameOutputDrawer(as: first))

        // Metadata updates of the held offers are new commands that keep the very rows; an output delta prunes and appends.
        #expect(delta(3, [
            Self.diagnosticsCmd(offer: 5, selectedID: 4), Self.quickfixCmd(offer: 9, selectedID: 2),
            Self.outputCmd(replace: 0, firstRetained: 3, rows: [5, 6]),
        ]).framesCommitted == 1)
        let merged = rust.chromeSnapshot()
        #expect(!merged.hasSameDiagnosticsDrawer(as: retained) && merged.hasSameDiagnosticsDrawerRows(as: retained))
        #expect(!merged.hasSameQuickfixDrawer(as: retained) && merged.hasSameQuickfixDrawerRows(as: retained))
        #expect(merged.diagnosticsDrawer?.selectedID == 4 && merged.quickfixDrawer?.selectedID == 2 && merged.quickfixDrawerRows.count == 2)
        #expect(!merged.hasSameOutputDrawerRows(as: retained) && ids(merged) == [3, 5, 6])
        // An output delta with nothing to prune or append keeps the very rows.
        #expect(delta(4, [Self.outputCmd(selectedID: 6, follow: 0, replace: 0, firstRetained: 3, anchor: 5)]).framesCommitted == 1)
        let anchored = rust.chromeSnapshot()
        #expect(!anchored.hasSameOutputDrawer(as: merged) && anchored.hasSameOutputDrawerRows(as: merged))
        #expect(anchored.outputDrawer?.anchorID == 5 && anchored.outputDrawer?.follow == false)

        // A metadata update of another offer lands on diagnostics and quickfix with no rows; an output delta of another stream or filter hides the drawer.
        #expect(delta(5, [Self.diagnosticsCmd(offer: 6), Self.quickfixCmd(offer: 10), Self.outputCmd(query: "PARSE", replace: 0, rows: [7])]).framesCommitted == 1)
        let mismatched = rust.chromeSnapshot()
        #expect(mismatched.diagnosticsDrawer?.offer == 6 && mismatched.diagnosticsDrawerRows.isEmpty)
        #expect(mismatched.quickfixDrawer?.offer == 10 && mismatched.quickfixDrawerRows.isEmpty)
        #expect(mismatched.outputDrawer == nil && mismatched.outputDrawerRows.isEmpty)
        #expect(!rust.chromeSummary.isOpen(.outputDrawer) && rust.chromeSummary.isOpen(.diagnosticsDrawer))

        // A replacement and the updates after it in one frame apply in wire order.
        #expect(delta(6, [
            Self.diagnosticsCmd(offer: 6, rows: [(2, 3)]), Self.diagnosticsCmd(offer: 6, selectedID: 2),
            Self.quickfixCmd(offer: 9, rows: ["a", "b"]),
            Self.outputCmd(stream: 8, replace: 1, rows: [10, 11]), Self.outputCmd(stream: 8, replace: 0, firstRetained: 11, rows: [12]),
        ]).framesCommitted == 1)
        let sameFrame = rust.chromeSnapshot()
        #expect(sameFrame.diagnosticsDrawer?.offer == 6 && sameFrame.diagnosticsDrawer?.selectedID == 2 && sameFrame.diagnosticsDrawerRows.map(\.id) == [2])
        #expect(sameFrame.outputDrawer?.streamInstance == 8 && ids(sameFrame) == [11, 12])

        // Frames the protocol does not allow: rows out of id order, and bytes after the payload. The core refuses each and changes nothing.
        for (label, bad) in [
            ("diagnostics ids that do not ascend", Self.diagnosticsCmd(offer: 6, rows: [(3, 1), (3, 1)])),
            ("output row below the first retained id", Self.outputCmd(replace: 1, firstRetained: 2, rows: [1])),
            ("output bytes after the payload", Self.outputCmd(replace: 1, trailing: true)),
        ] {
            let status = delta(7, [bad])
            #expect(status.framesCommitted == 0 && status.framesRejected == 1, "\(label): refused")
            let after = rust.chromeSnapshot()
            #expect(after.hasSameDiagnosticsDrawer(as: sameFrame) && after.hasSameQuickfixDrawer(as: sameFrame) && after.hasSameOutputDrawer(as: sameFrame), "\(label): unchanged")
        }

        // Values only Swift's retired decoders refused are accepted. Rows on a metadata update are ignored, so the drawer keeps its rows.
        #expect(delta(7, [Self.diagnosticsCmd(offer: 6, replace: 0, rows: [(3, 1)]), Self.quickfixCmd(offer: 9, replace: 0, rows: ["x"])]).framesCommitted == 1)
        let updated = rust.chromeSnapshot()
        #expect(updated.hasSameDiagnosticsDrawerRows(as: sameFrame) && updated.diagnosticsDrawerRows.map(\.id) == [2])
        #expect(updated.hasSameQuickfixDrawerRows(as: sameFrame) && updated.quickfixDrawerRows.map(\.text) == ["a", "b"])
        // A replace flag above 1 replaces, and a severity outside 1 to 4 is held as sent.
        #expect(delta(8, [Self.diagnosticsCmd(offer: 6, replace: 2, rows: [(3, 5)])]).framesCommitted == 1)
        #expect(rust.chromeSnapshot().diagnosticsDrawerRows.map(\.severity) == [5])
        // An unknown level, a filters-changed flag above 1 and an anchor while following are held as sent; the shell reads a flag above 1 as set.
        #expect(delta(9, [Self.outputCmd(replace: 1, rows: [1], level: 4, anchor: 1, changed: 2)]).framesCommitted == 1)
        let odd = rust.chromeSnapshot()
        #expect(odd.outputDrawerRows.first?.level == 4 && odd.outputDrawer?.anchorID == 1 && odd.outputDrawer?.follow == true)
        #expect(odd.outputDrawer?.filtersChanged == true)
        // A hidden output drawer that carries rows hides the drawer.
        #expect(delta(10, [Self.outputCmd(offer: 0, replace: 1, rows: [1])]).framesCommitted == 1)
        #expect(rust.chromeSnapshot().outputDrawer == nil)

        // Offer 0 hides diagnostics and quickfix but is held; offer 0 hides the output drawer and holds nothing.
        #expect(delta(11, [Self.diagnosticsCmd(offer: 0, rows: []), Self.quickfixCmd(offer: 0, rows: []), Self.outputCmd(offer: 0, stream: 0, replace: 1)]).framesCommitted == 1)
        let hidden = rust.chromeSnapshot()
        #expect(hidden.diagnosticsDrawer?.offer == 0 && hidden.quickfixDrawer?.offer == 0 && hidden.outputDrawer == nil)
        #expect(!rust.chromeSummary.isOpen(.diagnosticsDrawer) && !rust.chromeSummary.isOpen(.quickfixDrawer))

        // A keyframe that sends none leaves none; earlier snapshots keep what they held.
        #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([], seq: 12))).framesCommitted == 1)
        let cleared = rust.chromeSnapshot()
        #expect(cleared.diagnosticsDrawer == nil && cleared.quickfixDrawer == nil && cleared.outputDrawer == nil)
        rust = MingaCoreSession()
        #expect(ids(first) == [1, 3, 5] && first.diagnosticsDrawerRows.count == 2 && ids(anchored) == [3, 5, 6])
    }
}

// MARK: - Suite 3i: Notifications, the edit timeline, the project home, settings, the menu bar and the theme from the chrome snapshot

extension SwiftRustDifferentialTests {
    private static let shellMessages: Set<String> = [
        "gui_notifications", "gui_edit_timeline", "gui_empty_state", "gui_config_state", "gui_menu_bar", "gui_theme",
    ]

    /// The BEAM's golden fixtures for the shell chrome, with the values the BEAM gave its encoder.
    private static func loadShellGoldens() throws -> [OverlayGolden] {
        let url = repoRoot().appendingPathComponent("test/fixtures/protocol_golden/beam_to_frontend.json")
        let fixtures = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        return fixtures.compactMap { fixture in
            guard let message = fixture["message"] as? String, shellMessages.contains(message),
                  let name = fixture["name"] as? String,
                  let payload = (fixture["payload"] as? String).flatMap({ Data(base64Encoded: $0) }),
                  let expected = fixture["expected"] as? [String: Any] else { return nil }
            return OverlayGolden(name: name, message: message, payload: payload, expected: expected)
        }
    }

    private static func expectNotifications(_ snapshot: MingaChromeSnapshot, _ expected: [String: Any], _ label: String) {
        guard let cards = snapshot.notifications else { Issue.record("\(label): notifications missing"); return }
        let want = list(expected["Notifications"])
        #expect(cards.count == want.count, "\(label) count")
        for (card, item) in zip(cards, want) {
            #expect([UInt64(card.level), UInt64(card.flags), card.createdAt, card.updatedAt, UInt64(card.autoDismissMs), UInt64(card.repeatCount)]
                == ["Level", "Flags", "CreatedAt", "UpdatedAt", "AutoDismissMs", "RepeatCount"].map { number(item[$0]) }, "\(label) scalars")
            expectText(card.id, item["ID"], "\(label) ID")
            for (actual, key) in [(card.title, "Title"), (card.body, "Body"), (card.source, "Source")] { expectDisplayText(actual, item[key], "\(label) \(key)") }
            let actions = list(item["Actions"])
            #expect(card.actions.count == actions.count, "\(label) action count")
            for (action, wantAction) in zip(card.actions, actions) {
                expectText(action.id, wantAction["ID"], "\(label) action ID")
                for (actual, key) in [(action.label, "Label"), (action.key, "Key")] { expectDisplayText(actual, wantAction[key], "\(label) action \(key)") }
            }
        }
    }

    private static func expectEditTimeline(_ snapshot: MingaChromeSnapshot, _ expected: [String: Any], _ label: String) {
        guard let timeline = snapshot.editTimeline else { Issue.record("\(label): timeline missing"); return }
        let visible = number(expected["Visible"]) == 1
        #expect(timeline.visible == visible && UInt64(timeline.viewingIndex) == number(expected["ViewingIndex"]), "\(label) visibility")
        #expect(UInt64(timeline.generation) == (visible ? number(expected["Generation"]) : 0), "\(label) generation")
        let entries = list(expected["Entries"])
        let ids = expected["EntryIds"] as? [Any] ?? []
        #expect(timeline.entries.count == entries.count, "\(label) entry count")
        for (index, (entry, want)) in zip(timeline.entries, entries).enumerated() {
            #expect([UInt64(entry.index), UInt64(entry.timestampDelta)] == [number(want["Index"]), number(want["TimestampDelta"])], "\(label) entry scalars")
            expectDisplayText(entry.toolName, want["ToolName"], "\(label) tool name")
            expectText(entry.entryID, visible && index < ids.count ? ids[index] : "", "\(label) entry id")
        }
        let files = list(expected["Files"])
        #expect(timeline.files.count == files.count, "\(label) file count")
        for (file, want) in zip(timeline.files, files) {
            #expect([UInt64(file.entryCount), UInt64(file.linesAdded), UInt64(file.linesRemoved), UInt64(file.reviewStatus)]
                == ["EntryCount", "LinesAdded", "LinesRemoved", "ReviewStatus"].map { number(want[$0]) }, "\(label) file scalars")
            expectText(file.path, want["Path"], "\(label) file path")
        }
    }

    private static func expectEmptyState(_ snapshot: MingaChromeSnapshot, _ expected: [String: Any], _ label: String) {
        guard number(expected["Version"]) != 0 else {
            #expect(snapshot.emptyState == nil, "\(label): hidden"); return
        }
        guard let home = snapshot.emptyState else { Issue.record("\(label): home missing"); return }
        for (actual, key) in [(home.title, "Title"), (home.path, "Path"), (home.status, "Status"), (home.note, "Note")] { expectDisplayText(actual, expected[key], "\(label) \(key)") }
        expectText(home.focusedID, expected["FocusedID"], "\(label) FocusedID")
        let sections = list(expected["Sections"])
        #expect(home.sections.count == sections.count, "\(label) section count")
        for (section, want) in zip(home.sections, sections) {
            #expect(UInt64(section.sectionID) == number(want["SectionID"]), "\(label) section id")
            expectDisplayText(section.title, want["Title"], "\(label) section title")
            expectDisplayText(section.empty, want["Empty"], "\(label) section empty")
            let items = list(want["Items"])
            #expect(section.items.count == items.count, "\(label) item count")
            for (item, wantItem) in zip(section.items, items) {
                #expect([UInt64(item.kind), UInt64(item.iconColor)] == [number(wantItem["Kind"]), number(wantItem["IconColor"])], "\(label) item scalars")
                expectText(item.id, wantItem["ID"], "\(label) item ID")
                for (actual, key) in [(item.label, "Label"), (item.detail, "Detail"), (item.meta, "Meta"), (item.jumpKey, "JumpKey"), (item.chord, "Chord"), (item.icon, "Icon"), (item.state, "State")] {
                    expectDisplayText(actual, wantItem[key], "\(label) item \(key)")
                }
            }
        }
    }

    private static func expectConfigState(_ snapshot: MingaChromeSnapshot, _ expected: [String: Any], _ label: String) {
        guard let config = snapshot.configState else { Issue.record("\(label): config state missing"); return }
        let options = list(expected["Options"])
        #expect(config.options.count == options.count, "\(label) option count")
        for (option, want) in zip(config.options, options) {
            expectText(option.name, want["Name"], "\(label) option name")
            switch (option.value, number(want["TypeTag"])) {
            case (.bool(let value), 1): #expect((value ? 1 : 0) == number(want["Value"]), "\(label) bool")
            case (.int(let value), 2): #expect(Int64(value) == (want["Value"] as? NSNumber)?.int64Value, "\(label) int")
            case (.string(let value), 3): expectDisplayText(value, want["Value"], "\(label) string")
            case (.atom(let value), 4): expectText(value, want["Value"], "\(label) atom")
            case (.float(let value), 5): #expect(value == (want["Value"] as? NSNumber)?.doubleValue, "\(label) float")
            default: Issue.record("\(label): option \(option.name) has the wrong type")
            }
        }
        let previews = list(expected["ThemePreviews"])
        #expect(config.themePreviews.count == previews.count, "\(label) preview count")
        for (preview, want) in zip(config.themePreviews, previews) {
            #expect([UInt64(preview.editorBg), UInt64(preview.editorFg), UInt64(preview.accent)] == ["EditorBG", "EditorFG", "Accent"].map { number(want[$0]) }, "\(label) preview colours")
            expectDisplayText(preview.name, want["DisplayName"], "\(label) preview name")
            expectText(preview.atom, want["Atom"], "\(label) preview atom")
        }
        let bindings = list(expected["Keybindings"])
        #expect(config.keybindings.count == bindings.count, "\(label) keybinding count")
        for (binding, want) in zip(config.keybindings, bindings) {
            for (actual, key) in [(binding.mode, "Mode"), (binding.key, "Key"), (binding.command, "Command"), (binding.description, "Description")] { expectDisplayText(actual, want[key], "\(label) keybinding \(key)") }
        }
    }

    private static func expectMenuBar(_ snapshot: MingaChromeSnapshot, _ expected: [String: Any], _ label: String) {
        guard let items = snapshot.menuBar else { Issue.record("\(label): menu bar missing"); return }
        let want = list(expected["Items"])
        #expect(items.count == want.count, "\(label) item count")
        for (item, wantItem) in zip(items, want) {
            #expect(UInt64(item.kind) == number(wantItem["Kind"]), "\(label) kind")
            for (actual, key) in [(item.path, "Path"), (item.command, "Command"), (item.platformKey, "PlatformKey")] { expectText(actual, wantItem[key], "\(label) \(key)") }
            for (actual, key) in [(item.label, "Label"), (item.section, "Section")] { expectDisplayText(actual, wantItem[key], "\(label) \(key)") }
        }
    }

    /// A golden theme replaces the keyframe's complete one: the core commits it only when it carries every required slot.
    private static func expectTheme(_ golden: OverlayGolden, committed: Bool, _ snapshot: MingaChromeSnapshot) {
        let slots = list(golden.expected["Slots"]).map { (UInt8(number($0["SlotID"])), UInt32(number($0["R"]) << 16 | number($0["G"]) << 8 | number($0["B"]))) }
        let complete = Set(requiredThemeSlots).isSubset(of: Set(slots.map(\.0)))
        #expect(committed == complete, "\(golden.name): a theme commits only when complete")
        guard committed else { return }
        let held = snapshot.theme ?? []
        let byID = Dictionary(slots, uniquingKeysWith: { _, last in last })
        #expect(held.map(\.slot) == byID.keys.sorted(), "\(golden.name): slots in ascending order")
        #expect(held.allSatisfy { byID[$0.slot] == $0.rgb }, "\(golden.name): colours")
    }

    @Test("Suite 3i: notifications, the edit timeline, the project home, settings, the menu bar and the theme come from the snapshot byte for byte as the BEAM encoded them")
    func shellGoldenParity() throws {
        let goldens = try Self.loadShellGoldens()
        #expect(Set(goldens.map(\.message)) == Self.shellMessages, "every shell message has golden fixtures")
        for golden in goldens {
            var rust = MingaCoreSession()
            let status = rust.feedData(Self.packet4(Self.overlayKeyframe([golden.payload])))
            let snapshot = rust.chromeSnapshot()
            if golden.message == "gui_theme" {
                Self.expectTheme(golden, committed: status.framesCommitted == 1, snapshot)
                continue
            }
            #expect(status.ok && status.framesCommitted == 1, "\(golden.name): commits")
            switch golden.message {
            case "gui_notifications": Self.expectNotifications(snapshot, golden.expected, golden.name)
            case "gui_edit_timeline": Self.expectEditTimeline(snapshot, golden.expected, golden.name)
            case "gui_empty_state": Self.expectEmptyState(snapshot, golden.expected, golden.name)
            case "gui_config_state": Self.expectConfigState(snapshot, golden.expected, golden.name)
            default: Self.expectMenuBar(snapshot, golden.expected, golden.name)
            }
        }
    }

    @Test("Suite 3i: Swift steps over every shell message the BEAM encodes by its framing, landing on the next command")
    func shellGoldensStepOverExactly() throws {
        for golden in try Self.loadShellGoldens() {
            var data = golden.payload
            data.append(contentsOf: [OP_SET_CURSOR_SHAPE, CURSOR_BEAM])
            let (command, size) = try decodeCommand(data: data, offset: 0)
            #expect(command == nil && size == golden.payload.count, "\(golden.name): stepped over by its framing")
            let (next, nextSize) = try decodeCommand(data: data, offset: size)
            guard case .setCursorShape(.beam) = next else {
                Issue.record("\(golden.name): the sentinel after the command did not decode"); continue
            }
            #expect(nextSize == 2, "\(golden.name): sentinel size")
        }
    }

    /// A `gui_notifications` of one info card, in payload `version`, at `level`.
    private static func notificationCmd(version: UInt8 = 2, level: UInt8 = 0) -> Data {
        var body = Data([version])
        appendU16(&body, 1)
        appendString16(&body, "n1")
        body.append(contentsOf: [level, 0])
        appendU64(&body, 100)
        appendU64(&body, 100)
        appendU32(&body, UInt32.max)
        for text in ["Saved", "Wrote file", "editor"] { appendString16(&body, text) }
        appendU16(&body, 1)
        body.append(0)
        return len16Command(OP_GUI_NOTIFICATIONS, body)
    }

    /// A `gui_config_state` with one option `name` of value type `tag` (1 boolean, 2 integer) holding `value`.
    private static func configCmd(_ name: String = "wrap", tag: UInt8 = 1, value: UInt8 = 1) -> Data {
        var body = Data()
        appendU16(&body, 1)
        appendString8(&body, name)
        body.append(tag)
        if tag == 2 { appendU32(&body, UInt32(value)) } else { body.append(value) }
        appendU16(&body, 0)
        appendU16(&body, 0)
        return len16Command(OP_GUI_CONFIG_STATE, body)
    }

    /// A `gui_menu_bar` of one item of `kind`.
    private static func menuCmd(_ label: String = "Save", kind: UInt8 = 0) -> Data {
        var body = Data()
        appendU16(&body, 1)
        for text in ["f s", label, ""] { appendString16(&body, text) }
        body.append(kind)
        appendString16(&body, "save")
        appendString8(&body, "")
        return len16Command(OP_GUI_MENU_BAR, body)
    }

    @Test("Suite 3i: each shell surface keeps its identity until a frame sends it again; a keyframe clears notifications, the timeline and the home but keeps settings and the menu; the theme is the committed one; malformed commands are refused")
    func shellIdentityKeyframesAndRefusals() throws {
        var rust = MingaCoreSession()
        func delta(_ seq: UInt32, _ commands: [Data]) -> MingaFeedStatus {
            var frame = Self.beginFrameCmd(frameSeq: seq, baseFrameSeq: seq - 1, generation: 1)
            for command in commands { frame.append(command) }
            frame.append(Self.commitFrameCmd(frameSeq: seq, inputSeq: 0))
            defer { _ = rust.drainOutbound() }
            return rust.feedData(Self.packet4(frame))
        }

        let empty = rust.chromeSnapshot()
        #expect(empty.notifications == nil && empty.editTimeline == nil && empty.emptyState == nil && empty.configState == nil && empty.menuBar == nil && empty.theme == nil)
        #expect(empty.hasSameTheme(as: nil))
        #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([
            Self.notificationCmd(), Self.guiEditTimelineCmd(visible: true), Self.guiEmptyStateCmd(visible: true), Self.configCmd(), Self.menuCmd(),
        ]))).framesCommitted == 1)
        _ = rust.drainOutbound()
        let first = rust.chromeSnapshot()
        #expect(first.notifications?.first?.title == "Saved" && first.editTimeline?.generation == 5 && first.emptyState?.title == "minga")
        #expect(first.configState?.options.map(\.name) == ["wrap"] && first.configState?.options.first?.value == .bool(true) && first.menuBar?.first?.label == "Save")
        #expect(first.theme?.count == Self.requiredThemeSlots.count)
        #expect(!first.hasSameNotifications(as: empty) && !first.hasSameTheme(as: empty) && !first.hasSameMenuBar(as: nil))

        // A frame that sends none keeps every surface and the theme.
        #expect(delta(2, []).framesCommitted == 1)
        let retained = rust.chromeSnapshot()
        #expect(retained.hasSameNotifications(as: first) && retained.hasSameEditTimeline(as: first) && retained.hasSameEmptyState(as: first))
        #expect(retained.hasSameConfigState(as: first) && retained.hasSameMenuBar(as: first) && retained.hasSameTheme(as: first))

        // A surface sent again, even unchanged, is a new command; the others keep their identity.
        #expect(delta(3, [Self.notificationCmd(), Self.menuCmd(), Self.guiEmptyStateCmd(visible: false)]).framesCommitted == 1)
        let resent = rust.chromeSnapshot()
        #expect(!resent.hasSameNotifications(as: retained) && !resent.hasSameMenuBar(as: retained) && !resent.hasSameEmptyState(as: retained))
        #expect(resent.hasSameEditTimeline(as: retained) && resent.hasSameConfigState(as: retained) && resent.hasSameTheme(as: retained))
        #expect(resent.emptyState == nil && !rust.chromeSummary.isOpen(.emptyState) && rust.chromeSummary.isOpen(.notifications))

        // A theme in a delta replaces the committed one.
        #expect(delta(4, [Self.fullThemeCmd()]).framesCommitted == 1)
        #expect(!rust.chromeSnapshot().hasSameTheme(as: resent))

        // A keyframe that sends none clears notifications, the timeline and the home, and keeps the very settings and menu.
        #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([], seq: 5))).framesCommitted == 1)
        _ = rust.drainOutbound()
        let cleared = rust.chromeSnapshot()
        #expect(cleared.notifications == nil && cleared.editTimeline == nil && cleared.emptyState == nil)
        #expect(cleared.hasSameConfigState(as: resent) && cleared.hasSameMenuBar(as: resent) && cleared.menuBar?.first?.label == "Save")
        #expect(!rust.chromeSummary.isOpen(.notifications) && !rust.chromeSummary.isOpen(.editTimeline))

        // Commands Swift's retired decoders refused, or that hold a value the protocol does not name: the core refuses each frame and changes nothing.
        for (label, bad) in [
            ("notifications version 1", Self.notificationCmd(version: 1)),
            ("notification level 5", Self.notificationCmd(level: 5)),
            ("config value type 6", Self.configCmd(tag: 6)),
            ("menu item kind 2", Self.menuCmd(kind: 2)),
        ] {
            let status = delta(6, [bad])
            #expect(status.framesCommitted == 0 && status.framesRejected == 1, "\(label): refused")
            let after = rust.chromeSnapshot()
            #expect(after.hasSameNotifications(as: cleared) && after.hasSameConfigState(as: cleared) && after.hasSameMenuBar(as: cleared), "\(label): unchanged")
        }

        // Earlier snapshots keep what they held.
        rust = MingaCoreSession()
        #expect(first.notifications?.count == 1 && first.emptyState?.title == "minga" && retained.editTimeline?.visible == true)
    }

    /// Bytes that are not UTF-8, and how the shell shows them.
    private static let shellInvalid = Data([0x62, 0x61, 0x64, 0x20, 0xFF, 0x21])
    private static let shellInvalidShown = "bad \u{FFFD}!"

    /// A `gui_notifications` of one card with id `id`, one action with id `actionID`, and display text `display`.
    private static func notificationBytesCmd(id: Data, actionID: Data, display: Data) -> Data {
        var body = Data([2])
        appendU16(&body, 1)
        appendBytes16(&body, id)
        body.append(contentsOf: [0, 0])
        appendU64(&body, 1)
        appendU64(&body, 1)
        appendU32(&body, UInt32.max)
        for _ in 0..<3 { appendBytes16(&body, display) }
        appendU16(&body, 1)
        body.append(1)
        appendBytes16(&body, actionID)
        appendBytes16(&body, display)
        appendBytes16(&body, display)
        return len16Command(OP_GUI_NOTIFICATIONS, body)
    }

    /// A visible `gui_edit_timeline` with one entry named `display` whose id is `entryID`, and one file at `path`.
    private static func timelineBytesCmd(entryID: Data, path: Data, display: Data) -> Data {
        var body = Data([1])
        appendU16(&body, 0)
        body.append(1)
        body.append(0)
        appendBytes8(&body, display)
        appendU32(&body, 7)
        body.append(1)
        appendBytes16(&body, path)
        body.append(1)
        appendU32(&body, 2)
        appendU32(&body, 3)
        body.append(0)
        appendU32(&body, 9)
        appendBytes16(&body, entryID)
        return len16Command(OP_GUI_EDIT_TIMELINE, body)
    }

    /// A visible `gui_empty_state` focused on `focusedID` with one recent file `itemID`; every display string is `display`.
    private static func homeBytesCmd(focusedID: Data, itemID: Data, display: Data) -> Data {
        var body = Data([2])
        for _ in 0..<4 { appendBytes16(&body, display) }
        appendBytes8(&body, focusedID)
        body.append(1)
        body.append(1)
        appendBytes8(&body, display)
        appendBytes16(&body, display)
        body.append(1)
        body.append(1)
        appendBytes8(&body, itemID)
        for _ in 0..<3 { appendBytes16(&body, display) }
        for _ in 0..<3 { appendBytes8(&body, display) }
        appendU32(&body, 0x112233)
        appendBytes8(&body, display)
        return len16Command(OP_GUI_EMPTY_STATE, body)
    }

    /// A `gui_config_state` with option `name` holding string `display`, option `theme` holding atom `atomValue`, one theme preview `previewAtom` named `display`, and one keybinding of `display`.
    private static func configBytesCmd(name: Data, atomValue: Data, previewAtom: Data, display: Data) -> Data {
        var body = Data()
        appendU16(&body, 2)
        appendBytes8(&body, name)
        body.append(3)
        appendBytes16(&body, display)
        appendBytes8(&body, Data("theme".utf8))
        body.append(4)
        appendBytes16(&body, atomValue)
        appendU16(&body, 1)
        appendBytes8(&body, display)
        appendBytes8(&body, previewAtom)
        body.append(contentsOf: [0, 0, 1, 0, 0, 2, 0, 0, 3])
        appendU16(&body, 1)
        appendBytes8(&body, display)
        for _ in 0..<3 { appendBytes16(&body, display) }
        return len16Command(OP_GUI_CONFIG_STATE, body)
    }

    /// A `gui_menu_bar` of one command item at `path` running `command` with `platformKey`; its label and section are `display`.
    private static func menuBytesCmd(path: Data, command: Data, platformKey: Data, display: Data) -> Data {
        var body = Data()
        appendU16(&body, 1)
        appendBytes16(&body, path)
        appendBytes16(&body, display)
        appendBytes16(&body, display)
        body.append(0)
        appendBytes16(&body, command)
        appendBytes8(&body, platformKey)
        return len16Command(OP_GUI_MENU_BAR, body)
    }

    @Test("Suite 3i: the core refuses a shell identifier the BEAM makes from atoms or counters when it is not UTF-8, and holds every other identity and the display text, which the shell shows with U+FFFD")
    func shellIdentifiersAndLossyDisplay() throws {
        let bad = Self.shellInvalid
        let ok = { (text: String) in Data(text.utf8) }
        for (label, command) in [
            ("project home focused id", Self.homeBytesCmd(focusedID: bad, itemID: ok("recent-1"), display: ok("x"))),
            ("project home item id", Self.homeBytesCmd(focusedID: ok("recent-1"), itemID: bad, display: ok("x"))),
            ("config option name", Self.configBytesCmd(name: bad, atomValue: ok("doom_one"), previewAtom: ok("doom_one"), display: ok("x"))),
            ("theme preview atom", Self.configBytesCmd(name: ok("font_family"), atomValue: ok("doom_one"), previewAtom: bad, display: ok("x"))),
            ("menu bar path", Self.menuBytesCmd(path: bad, command: ok("save"), platformKey: ok(""), display: ok("x"))),
            ("menu bar command", Self.menuBytesCmd(path: ok("f s"), command: bad, platformKey: ok(""), display: ok("x"))),
            ("menu bar platform key", Self.menuBytesCmd(path: ok("f s"), command: ok("save"), platformKey: bad, display: ok("x"))),
        ] {
            var rust = MingaCoreSession()
            let status = rust.feedData(Self.packet4(Self.overlayKeyframe([command])))
            #expect(status.framesCommitted == 0 && status.framesRejected == 1, "\(label): refused")
        }

        var rust = MingaCoreSession()
        let status = rust.feedData(Self.packet4(Self.overlayKeyframe([
            Self.notificationBytesCmd(id: bad, actionID: bad, display: bad),
            Self.timelineBytesCmd(entryID: bad, path: bad, display: bad),
            Self.homeBytesCmd(focusedID: ok("recent-1"), itemID: ok("recent-1"), display: bad),
            Self.configBytesCmd(name: ok("font_family"), atomValue: bad, previewAtom: ok("doom_one"), display: bad),
            Self.menuBytesCmd(path: ok("f s"), command: ok("save"), platformKey: ok("\u{2318}S"), display: bad),
        ])))
        #expect(status.ok && status.framesCommitted == 1, "held identities and display text commit")
        let snapshot = rust.chromeSnapshot()
        let shown = Self.shellInvalidShown

        let card = try #require(snapshot.notifications?.first)
        #expect(card.id == "" && card.actions.first?.id == "", "notification identities read as empty")
        #expect([card.title, card.body, card.source] == [shown, shown, shown])
        #expect(card.actions.first?.label == shown && card.actions.first?.key == shown)

        let timeline = try #require(snapshot.editTimeline)
        #expect(timeline.entries.first?.entryID == "" && timeline.files.first?.path == "", "timeline identities read as empty")
        #expect(timeline.entries.first?.toolName == shown)

        let home = try #require(snapshot.emptyState)
        #expect([home.title, home.path, home.status, home.note] == Array(repeating: shown, count: 4))
        #expect(home.focusedID == "recent-1")
        let section = try #require(home.sections.first)
        #expect(section.title == shown && section.empty == shown)
        let item = try #require(section.items.first)
        #expect(item.id == "recent-1")
        #expect([item.label, item.detail, item.meta, item.jumpKey, item.chord, item.icon, item.state] == Array(repeating: shown, count: 7))

        let config = try #require(snapshot.configState)
        #expect(config.options.map(\.name) == ["font_family", "theme"])
        #expect(config.options.map(\.value) == [.string(shown), .atom("")], "a string value shows; an atom value reads as empty")
        #expect(config.themePreviews.first?.name == shown && config.themePreviews.first?.atom == "doom_one")
        let binding = try #require(config.keybindings.first)
        #expect([binding.mode, binding.key, binding.command, binding.description] == Array(repeating: shown, count: 4))

        let menu = try #require(snapshot.menuBar?.first)
        #expect(menu.path == "f s" && menu.command == "save" && menu.platformKey == "\u{2318}S")
        #expect(menu.label == shown && menu.section == shown)
    }
}

// MARK: - Suite 3j: Extension overlays, panels and runtime messages from the core

extension SwiftRustDifferentialTests {
    private static let extensionMessages: Set<String> = ["gui_extension_overlay", "gui_extension_panel", "gui_extension_runtime"]

    /// The BEAM's golden fixtures for the extension surfaces and runtime messages, with the values the BEAM gave its encoder.
    private static func loadExtensionGoldens() throws -> [OverlayGolden] {
        let url = repoRoot().appendingPathComponent("test/fixtures/protocol_golden/beam_to_frontend.json")
        let fixtures = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        return fixtures.compactMap { fixture in
            guard let message = fixture["message"] as? String, extensionMessages.contains(message),
                  let name = fixture["name"] as? String,
                  let payload = (fixture["payload"] as? String).flatMap({ Data(base64Encoded: $0) }),
                  let expected = fixture["expected"] as? [String: Any] else { return nil }
            return OverlayGolden(name: name, message: message, payload: payload, expected: expected)
        }
    }

    private static func fixtureBytes(_ value: Any?) -> Data {
        switch value {
        case let text as String: Data(text.utf8)
        case let raw as [String: Any]: (raw["base64"] as? String).flatMap { Data(base64Encoded: $0) } ?? Data()
        default: Data()
        }
    }

    /// How many nodes a fixture tree holds, counting every child.
    private static func treeNodeCount(_ nodes: [[String: Any]]) -> Int {
        nodes.reduce(0) { $0 + 1 + treeNodeCount(list($1["Children"])) }
    }

    private static func expectExtensionOverlay(_ snapshot: MingaChromeSnapshot, _ expected: [String: Any], _ label: String) {
        guard let entries = snapshot.extensionOverlay else { Issue.record("\(label): overlay missing"); return }
        let want = list(expected["Entries"])
        #expect(entries.count == want.count, "\(label) count")
        for (entry, item) in zip(entries, want) {
            #expect([UInt64(entry.windowID), UInt64(entry.row), UInt64(entry.col), UInt64(entry.shape), UInt64(entry.fg), UInt64(entry.opacity)]
                == ["WindowID", "Row", "Col", "Shape", "FG", "Opacity"].map { number(item[$0]) }, "\(label) scalars")
            for (actual, key) in [(entry.extensionName, "Extension"), (entry.overlayID, "OverlayID")] { expectText(actual, item[key], "\(label) \(key)") }
            expectDisplayText(entry.content, item["Content"], "\(label) Content")
        }
    }

    private static func expectExtensionBlock(_ block: MingaExtensionPanelBlock, _ want: [String: Any], _ label: String) {
        switch (block, number(want["Kind"])) {
        case (.text(let text), 0):
            expectDisplayText(text, want["Text"], "\(label) text")
        case (.styledText(let runs), 1):
            let wantRuns = list(want["Runs"])
            #expect(runs.count == wantRuns.count, "\(label) run count")
            for (run, wantRun) in zip(runs, wantRuns) {
                #expect([UInt64(run.fg), run.bold ? 1 : 0, run.italic ? 1 : 0] == ["FG", "Bold", "Italic"].map { number(wantRun[$0]) }, "\(label) run style")
                expectDisplayText(run.text, wantRun["Text"], "\(label) run text")
            }
        case (.table(let columns, let rows, let selected), 2):
            #expect(UInt64(selected) == number(want["Selected"]), "\(label) selected")
            let wantColumns = want["Columns"] as? [Any] ?? []
            #expect(columns.count == wantColumns.count, "\(label) column count")
            for (column, wantColumn) in zip(columns, wantColumns) { expectDisplayText(column, wantColumn, "\(label) column") }
            let wantRows = want["Rows"] as? [[Any]] ?? []
            #expect(rows.count == wantRows.count, "\(label) row count")
            for (row, wantRow) in zip(rows, wantRows) {
                #expect(row.count == wantRow.count, "\(label) cells in a row")
                for (cell, wantCell) in zip(row, wantRow) { expectDisplayText(cell, wantCell, "\(label) cell") }
            }
        case (.keyValue(let pairs), 3):
            let wantPairs = list(want["Pairs"])
            #expect(pairs.count == wantPairs.count, "\(label) pair count")
            for (pair, wantPair) in zip(pairs, wantPairs) {
                expectDisplayText(pair.key, wantPair["Key"], "\(label) key")
                expectDisplayText(pair.value, wantPair["Value"], "\(label) value")
            }
        case (.separator, 4):
            break
        case (.progress(let label2, let percent), 5):
            #expect(UInt64(percent) == number(want["Percent"]), "\(label) percent")
            expectDisplayText(label2, want["Label"], "\(label) progress label")
        case (.tree(let nodeCount), 6):
            #expect(nodeCount == treeNodeCount(list(want["Nodes"])), "\(label) tree nodes")
        case (.unknown, 255):
            break
        default:
            Issue.record("\(label): block \(block) is not kind \(number(want["Kind"]))")
        }
    }

    private static func expectExtensionPanels(_ snapshot: MingaChromeSnapshot, _ expected: [String: Any], _ label: String) {
        guard let panels = snapshot.extensionPanels else { Issue.record("\(label): panels missing"); return }
        let want = list(expected["Panels"])
        #expect(panels.count == want.count, "\(label) count")
        for (panel, item) in zip(panels, want) {
            #expect([UInt64(panel.position), UInt64(panel.sizeType), UInt64(panel.sizeValue), panel.visible ? 1 : 0]
                == ["Position", "SizeType", "SizeValue", "Visible"].map { number(item[$0]) }, "\(label) scalars")
            for (actual, key) in [(panel.extensionName, "Extension"), (panel.panelID, "PanelID")] { expectText(actual, item[key], "\(label) \(key)") }
            expectDisplayText(panel.title, item["Title"], "\(label) Title")
            let blocks = list(item["Blocks"])
            #expect(panel.blocks.count == blocks.count, "\(label) block count")
            for (index, (block, wantBlock)) in zip(panel.blocks, blocks).enumerated() {
                expectExtensionBlock(block, wantBlock, "\(label) block \(index)")
            }
        }
    }

    /// A runtime message comes out of the core as an effect of the frame that carried it, its bytes as the BEAM sent them.
    private static func expectExtensionRuntime(_ effects: [MingaCoreEffect], _ expected: [String: Any], _ label: String) {
        let runtime = effects.compactMap { effect -> (String, String, Data)? in
            guard case .extensionRuntime(let extensionID, let channel, let payload) = effect else { return nil }
            return (extensionID, channel, payload)
        }
        guard runtime.count == 1, let (extensionID, channel, payload) = runtime.first else {
            Issue.record("\(label): expected one runtime effect, got \(runtime.count)"); return
        }
        expectText(extensionID, expected["ExtensionID"], "\(label) extension id")
        expectText(channel, expected["Channel"], "\(label) channel")
        #expect(payload == fixtureBytes(expected["Payload"]), "\(label) payload")
    }

    @Test("Suite 3j: extension overlays, panels and runtime messages come from the core byte for byte as the BEAM encoded them")
    func extensionGoldenParity() throws {
        let goldens = try Self.loadExtensionGoldens()
        #expect(Set(goldens.map(\.message)) == Self.extensionMessages, "every extension message has golden fixtures")
        for golden in goldens {
            var rust = MingaCoreSession()
            let status = rust.feedData(Self.packet4(Self.overlayKeyframe([golden.payload])))
            #expect(status.ok && status.framesCommitted == 1, "\(golden.name): commits")
            let snapshot = rust.chromeSnapshot()
            switch golden.message {
            case "gui_extension_overlay": Self.expectExtensionOverlay(snapshot, golden.expected, golden.name)
            case "gui_extension_panel": Self.expectExtensionPanels(snapshot, golden.expected, golden.name)
            default: Self.expectExtensionRuntime(rust.drainEffects(), golden.expected, golden.name)
            }
        }
    }

    @Test("Suite 3j: Swift steps over every extension message the BEAM encodes by its framing, landing on the next command")
    func extensionGoldensStepOverExactly() throws {
        for golden in try Self.loadExtensionGoldens() {
            var data = golden.payload
            data.append(contentsOf: [OP_SET_CURSOR_SHAPE, CURSOR_BEAM])
            let (command, size) = try decodeCommand(data: data, offset: 0)
            #expect(command == nil && size == golden.payload.count, "\(golden.name): stepped over by its framing")
            let (next, nextSize) = try decodeCommand(data: data, offset: size)
            guard case .setCursorShape(.beam) = next else {
                Issue.record("\(golden.name): the sentinel after the command did not decode"); continue
            }
            #expect(nextSize == 2, "\(golden.name): sentinel size")
        }
    }

    /// A `gui_extension_runtime` for extension `board` on `channel`, carrying `payload`.
    private static func runtimeCmd(_ channel: String, _ payload: [UInt8]) -> Data {
        var body = Data()
        appendString16(&body, "board")
        appendString16(&body, channel)
        body.append(contentsOf: payload)
        var out = Data([OP_GUI_EXTENSION_RUNTIME])
        appendU32(&out, UInt32(body.count))
        out.append(body)
        return out
    }

    @Test("Suite 3j: extension chrome keeps its identity until a frame sends it again and a keyframe clears it; runtime messages are delivered once each, in wire order, only from a published frame")
    func extensionIdentityKeyframesAndRuntimeOrder() throws {
        var rust = MingaCoreSession()
        func delta(_ seq: UInt32, base: UInt32? = nil, _ commands: [Data]) -> MingaFeedStatus {
            var frame = Self.beginFrameCmd(frameSeq: seq, baseFrameSeq: base ?? seq - 1, generation: 1)
            for command in commands { frame.append(command) }
            frame.append(Self.commitFrameCmd(frameSeq: seq, inputSeq: 0))
            defer { _ = rust.drainOutbound() }
            return rust.feedData(Self.packet4(frame))
        }
        func runtime(_ effects: [MingaCoreEffect]) -> [String] {
            effects.compactMap { effect in
                guard case .extensionRuntime(let extensionID, let channel, let payload) = effect else { return nil }
                return "\(extensionID)/\(channel)/\(payload.map(String.init).joined(separator: ","))"
            }
        }

        let empty = rust.chromeSnapshot()
        #expect(empty.extensionOverlay == nil && empty.extensionPanels == nil)
        #expect(empty.hasSameExtensionOverlay(as: nil) && empty.hasSameExtensionPanels(as: nil))
        #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([
            Self.guiExtensionOverlayCmd(entries: [("extA", "ov1", "hint")]),
            Self.guiExtensionPanelCmd(panels: [("extB", "p1", "Panel")]),
        ]))).framesCommitted == 1)
        _ = rust.drainOutbound()
        _ = rust.drainEffects()
        let first = rust.chromeSnapshot()
        #expect(first.extensionOverlay?.map(\.content) == ["hint"] && first.extensionPanels?.map(\.title) == ["Panel"])
        #expect(!first.hasSameExtensionOverlay(as: empty) && !first.hasSameExtensionPanels(as: nil))

        // A frame that sends neither keeps both; its runtime messages are its effects, in wire order among its other effects, two identical ones delivered twice.
        let title = { (text: String) -> Data in
            var out = Data([OP_SET_TITLE])
            Self.appendU16(&out, UInt16(text.utf8.count))
            out.append(Data(text.utf8))
            return out
        }
        #expect(delta(2, [Self.runtimeCmd("a", [1]), title("between"), Self.runtimeCmd("a", [1]), Self.runtimeCmd("b", [0, 0xFF])]).framesCommitted == 1)
        let effects = rust.drainEffects()
        #expect(runtime(effects) == ["board/a/1", "board/a/1", "board/b/0,255"])
        let order = effects.compactMap { effect -> String? in
            switch effect {
            case .extensionRuntime(_, let channel, _): channel
            case .title(let text): text
            default: nil
            }
        }
        #expect(order == ["a", "between", "a", "b"])
        let retained = rust.chromeSnapshot()
        #expect(retained.hasSameExtensionOverlay(as: first) && retained.hasSameExtensionPanels(as: first))

        // The messages are not retained: a frame that sends none delivers none.
        #expect(delta(3, []).framesCommitted == 1)
        #expect(runtime(rust.drainEffects()).isEmpty)

        // A frame the core rejects delivers none of its messages and changes no chrome.
        let rejected = delta(9, base: 1, [Self.runtimeCmd("rejected", []), Self.guiExtensionOverlayCmd(entries: [])])
        #expect(rejected.framesCommitted == 0 && rejected.framesRejected == 1)
        #expect(runtime(rust.drainEffects()).isEmpty)
        #expect(rust.chromeSnapshot().hasSameExtensionOverlay(as: first))

        // Outside a frame a runtime message is ignored.
        _ = rust.feedData(Self.packet4(Self.runtimeCmd("loose", [])))
        #expect(runtime(rust.drainEffects()).isEmpty)

        // Sending the overlay again, even unchanged, is a new command; the panel keeps its identity.
        #expect(delta(4, [Self.guiExtensionOverlayCmd(entries: [("extA", "ov1", "hint")])]).framesCommitted == 1)
        let resent = rust.chromeSnapshot()
        #expect(!resent.hasSameExtensionOverlay(as: retained) && resent.hasSameExtensionPanels(as: retained))

        // A keyframe that sends neither clears both.
        #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([], seq: 5))).framesCommitted == 1)
        let cleared = rust.chromeSnapshot()
        #expect(cleared.extensionOverlay == nil && cleared.extensionPanels == nil && !rust.chromeSummary.isOpen(.extension))

        // A panel position the protocol does not name is refused, as before, and changes nothing.
        var badPanel = Self.guiExtensionPanelCmd(panels: [("extB", "p1", "Panel")])
        // opcode and length (3), panel count (1), then "extB", "p1" and "Panel" as string8, then the position byte.
        badPanel[badPanel.startIndex + 3 + 1 + (1 + 4) + (1 + 2) + (1 + 5)] = 0xFF
        let refused = delta(6, [badPanel])
        #expect(refused.framesCommitted == 0 && refused.framesRejected == 1)
        #expect(rust.chromeSnapshot().hasSameExtensionPanels(as: cleared))

        // Earlier snapshots keep what they held.
        rust = MingaCoreSession()
        #expect(first.extensionOverlay?.first?.extensionName == "extA" && retained.extensionPanels?.first?.panelID == "p1")
    }

    @Test("Suite 3j: the core holds extension text that is not UTF-8 as sent and never refuses the frame; identities read as empty and display text shows U+FFFD")
    func extensionTextThatIsNotUTF8() throws {
        let bad = Self.shellInvalid
        let shown = Self.shellInvalidShown
        var overlay = Data([1])
        Self.appendBytes8(&overlay, bad)
        Self.appendBytes8(&overlay, bad)
        for value: UInt16 in [1, 0, 0] { Self.appendU16(&overlay, value) }
        overlay.append(contentsOf: [2, 0xAA, 0xBB, 0xCC, 0xFF])
        Self.appendBytes16(&overlay, bad)
        // One panel whose extension, id and title are not UTF-8, with every block kind that carries text holding text that is not UTF-8.
        var panel = Data([1])
        for _ in 0..<3 { Self.appendBytes8(&panel, bad) }
        panel.append(contentsOf: [0, 0, 30, 1, 5])
        panel.append(0)
        Self.appendBytes16(&panel, bad)
        panel.append(contentsOf: [1, 1])
        Self.appendBytes16(&panel, bad)
        panel.append(contentsOf: [1, 2, 3, 0, 1])
        panel.append(contentsOf: [2, 1])
        Self.appendU16(&panel, 1)
        Self.appendU16(&panel, 0)
        Self.appendBytes16(&panel, bad)
        Self.appendBytes16(&panel, bad)
        panel.append(contentsOf: [3, 1])
        Self.appendBytes16(&panel, bad)
        Self.appendBytes16(&panel, bad)
        panel.append(5)
        Self.appendBytes16(&panel, bad)
        Self.appendU16(&panel, 50)
        var runtime = Data()
        Self.appendBytes16(&runtime, bad)
        Self.appendBytes16(&runtime, bad)
        runtime.append(contentsOf: [0, 0xFF])
        var runtimeCommand = Data([OP_GUI_EXTENSION_RUNTIME])
        Self.appendU32(&runtimeCommand, UInt32(runtime.count))
        runtimeCommand.append(runtime)

        var rust = MingaCoreSession()
        let status = rust.feedData(Self.packet4(Self.overlayKeyframe([
            Self.len16Command(OP_GUI_EXTENSION_OVERLAY, overlay),
            Self.len16Command(OP_GUI_EXTENSION_PANEL, panel),
            runtimeCommand,
        ])))
        #expect(status.ok && status.framesCommitted == 1 && status.framesRejected == 0, "extension text that is not UTF-8 commits")

        let snapshot = rust.chromeSnapshot()
        let entry = try #require(snapshot.extensionOverlay?.first)
        #expect(entry.extensionName == "" && entry.overlayID == "", "overlay identities read as empty")
        #expect(entry.content == shown)
        let held = try #require(snapshot.extensionPanels?.first)
        #expect(held.extensionName == "" && held.panelID == "", "panel identities read as empty")
        #expect(held.title == shown)
        #expect(held.blocks.count == 5)
        var texts: [String] = []
        for block in held.blocks {
            switch block {
            case .text(let text): texts.append(text)
            case .styledText(let runs): texts += runs.map(\.text)
            case .table(let columns, let rows, _): texts += columns + rows.flatMap { $0 }
            case .keyValue(let pairs): texts += pairs.flatMap { [$0.key, $0.value] }
            case .progress(let label, let percent):
                texts.append(label)
                #expect(percent == 50)
            default: Issue.record("unexpected block \(block)")
            }
        }
        #expect(texts == Array(repeating: shown, count: 7), "every block's display text shows U+FFFD")

        // The runtime message is delivered; its extension id and channel read as empty, so no registered runtime is addressed by them, and its payload is the BEAM's bytes.
        let delivered = rust.drainEffects().compactMap { effect -> (String, String, Data)? in
            guard case .extensionRuntime(let extensionID, let channel, let payload) = effect else { return nil }
            return (extensionID, channel, payload)
        }
        #expect(delivered.count == 1)
        #expect(delivered.first?.0 == "" && delivered.first?.1 == "" && delivered.first?.2 == Data([0, 0xFF]))
    }
}

// MARK: - Suite 3k: The agent chat from the core's committed conversation

extension SwiftRustDifferentialTests {
    /// The BEAM's golden fixtures for `gui_agent_chat`, with the values the BEAM gave its encoder.
    private static func loadAgentChatGoldens() throws -> [OverlayGolden] {
        let url = repoRoot().appendingPathComponent("test/fixtures/protocol_golden/beam_to_frontend.json")
        let fixtures = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        return fixtures.compactMap { fixture in
            guard fixture["message"] as? String == "gui_agent_chat",
                  let name = fixture["name"] as? String,
                  let payload = (fixture["payload"] as? String).flatMap({ Data(base64Encoded: $0) }),
                  let expected = fixture["expected"] as? [String: Any] else { return nil }
            return OverlayGolden(name: name, message: "gui_agent_chat", payload: payload, expected: expected)
        }
    }

    /// Checks the conversation snapshot's chat, and the pane target the chrome snapshot holds for the same command, against the values the BEAM encoded. A section the fixture leaves out must read as its default.
    private static func expectAgentChat(
        _ conversation: MingaConversationSnapshot, _ chrome: MingaChromeSnapshot, _ expected: [String: Any], _ label: String
    ) {
        let chat = conversation.chat
        let header = object(expected["Header"]) ?? [:]
        let visible = number(header["Visible"]) != 0
        #expect(chat.visible == visible, "\(label) visible")
        guard visible else {
            #expect(chat.model.isEmpty && chat.completion == nil && chat.question == nil
                && chat.lifecycle == nil && chat.composerHints.isEmpty, "\(label) hidden chat holds nothing")
            #expect(chrome.agentPaneTarget == nil, "\(label) hidden chat has no pane target")
            return
        }
        #expect(UInt64(chat.status) == number(header["Status"]), "\(label) status")
        expectText(chat.model, object(expected["Model"])?["Model"], "\(label) model")
        expectText(chat.thinkingLevel, object(expected["Thinking"])?["Level"], "\(label) thinking level")
        let prompt = object(expected["Prompt"]) ?? ["LineCount": 1, "VisibleRows": 1]
        expectText(chat.prompt, prompt["Prompt"], "\(label) prompt")
        #expect([UInt64(chat.promptLineCount), UInt64(chat.promptCursorLine), UInt64(chat.promptCursorCol),
                 UInt64(chat.promptVimMode), UInt64(chat.promptVisibleRows)]
            == ["LineCount", "CursorLine", "CursorCol", "VimMode", "VisibleRows"].map { number(prompt[$0]) }, "\(label) prompt scalars")
        #expect(chat.inputFocused == (number(object(expected["InputFocused"])?["InputFocused"]) != 0), "\(label) input focused")

        let completion = object(expected["Completion"])
        if let completion, number(completion["Visible"]) != 0 {
            guard let actual = chat.completion else { Issue.record("\(label): completion missing"); return }
            #expect([UInt64(actual.kind), UInt64(actual.selected), UInt64(actual.anchorLine), UInt64(actual.anchorCol)]
                == ["Type", "Selected", "AnchorLine", "AnchorCol"].map { number(completion[$0]) }, "\(label) completion scalars")
            expectText(actual.note, completion["Note"], "\(label) completion note")
            let candidates = list(completion["Candidates"])
            #expect(actual.candidates.count == candidates.count, "\(label) candidate count")
            for (candidate, want) in zip(actual.candidates, candidates) {
                for (text, key) in [(candidate.name, "Name"), (candidate.detail, "Detail"), (candidate.id, "ID"),
                                    (candidate.tag, "Tag"), (candidate.group, "Group")] {
                    expectText(text, want[key], "\(label) candidate \(key)")
                }
                #expect(candidate.matches.map(UInt64.init) == (want["Matches"] as? [Any] ?? []).map { number($0) }, "\(label) matches")
            }
        } else {
            #expect(chat.completion == nil, "\(label) no completion")
        }

        let draft = object(expected["DraftAttachments"])
        #expect([UInt64(chat.draftAttachmentCount), chat.draftAttachmentOffer]
            == [number(draft?["Count"]), number(draft?["Offer"])], "\(label) draft attachments")
        #expect(chat.promptPresentation == number(object(expected["PromptPresentation"])?["Generation"]), "\(label) prompt presentation")

        if let card = object(expected["PendingQuestion"]) {
            guard let question = chat.question else { Issue.record("\(label): question missing"); return }
            #expect([question.offer, question.focused ? 1 : 0, UInt64(question.step), question.multiSelect ? 1 : 0,
                     UInt64(question.highlight), question.editing ? 1 : 0, UInt64(question.cursor)]
                == ["Offer", "Focused", "Step", "MultiSelect", "Highlight", "Editing", "Cursor"].map { number(card[$0]) },
                "\(label) question scalars")
            for (text, key) in [(question.prompt, "Prompt"), (question.typed, "Typed"),
                                (question.submitLabel, "SubmitLabel"), (question.queueNote, "QueueNote")] {
                expectText(text, card[key], "\(label) question \(key)")
            }
            let steps = list(card["Steps"])
            #expect(question.steps.count == steps.count, "\(label) step count")
            for (step, want) in zip(question.steps, steps) {
                expectText(step.header, want["Header"], "\(label) step header")
                #expect((step.answered ? 1 : 0) == number(want["Answered"]), "\(label) step answered")
            }
            let options = list(card["Options"])
            #expect(question.options.count == options.count, "\(label) option count")
            for (option, want) in zip(question.options, options) {
                expectText(option.label, want["Label"], "\(label) option label")
                expectText(option.description, want["Description"], "\(label) option description")
                #expect([option.recommended ? 1 : 0, option.checked ? 1 : 0]
                    == [number(want["Recommended"]), number(want["Checked"])], "\(label) option flags")
            }
        } else {
            #expect(chat.question == nil, "\(label) no question")
        }

        for (actual, key) in [(chat.stopTarget, "StopTarget"), (chat.continueTarget, "ContinueTarget"), (chat.queueTarget, "QueueTarget")] {
            guard let want = object(expected[key]) else {
                #expect(actual == nil, "\(label) no \(key)"); continue
            }
            guard let actual else { Issue.record("\(label): \(key) missing"); continue }
            expectText(actual.sessionID, want["SessionID"], "\(label) \(key) session")
            expectText(actual.requestID, want["RequestID"], "\(label) \(key) request")
            #expect(actual.sequence == number(want["Sequence"]), "\(label) \(key) sequence")
        }

        if let want = object(expected["Lifecycle"]) {
            guard let lifecycle = chat.lifecycle else { Issue.record("\(label): lifecycle missing"); return }
            #expect([UInt64(lifecycle.kind), UInt64(lifecycle.remedy)] == [number(want["Kind"]), number(want["Remedy"])], "\(label) lifecycle bytes")
            for (text, key) in [(lifecycle.reason, "Reason"), (lifecycle.actionLabel, "ActionLabel"), (lifecycle.keyHint, "KeyHint"),
                                (lifecycle.headline, "Headline"), (lifecycle.note, "Note")] {
                expectText(text, want[key], "\(label) lifecycle \(key)")
            }
        } else {
            #expect(chat.lifecycle == nil, "\(label) live conversation")
        }

        let hints = list(object(expected["ComposerHints"])?["Hints"])
        #expect(chat.composerHints.count == hints.count, "\(label) hint count")
        for (hint, want) in zip(chat.composerHints, hints) {
            expectText(hint.first, want["Keys"], "\(label) hint keys")
            expectText(hint.second, want["Action"], "\(label) hint action")
        }
        expectText(chat.title, object(expected["ConversationTitle"])?["Title"], "\(label) title")
        if let usage = object(expected["ContextUsage"]) {
            expectText(chat.contextUsage?.first ?? "", usage["Label"], "\(label) context label")
            expectText(chat.contextUsage?.second ?? "", usage["Detail"], "\(label) context detail")
        } else {
            #expect(chat.contextUsage == nil, "\(label) no context usage")
        }
        expectText(chat.pendingModelChange, object(expected["PendingModelChange"])?["Label"], "\(label) pending model change")
        let options = list(object(expected["ThinkingOptions"])?["Options"])
        #expect(chat.thinkingOptions.count == options.count, "\(label) thinking option count")
        for (option, want) in zip(chat.thinkingOptions, options) {
            expectText(option.first, want["Level"], "\(label) thinking level")
            expectText(option.second, want["Label"], "\(label) thinking label")
        }
        let paneLabel = object(expected["PaneLabel"]).map { number($0["Focused"]) != 0 ? 2 : 1 } ?? 0
        #expect(UInt64(chat.paneLabel) == UInt64(paneLabel), "\(label) pane label")
        expectText(chat.modelPill, object(expected["ModelPill"])?["Label"], "\(label) model pill")
        expectText(chat.stopKeyHint, object(expected["StopKeyHint"])?["Key"], "\(label) stop key hint")
        expectText(chat.replyReviewKey, object(expected["ReplyChrome"])?["ReviewKey"], "\(label) review key")
        #expect(UInt64(chat.sessionStartedAtUnixMs) == (object(expected["ReplyChrome"]).map { number($0["SessionStartedAtUnixMs"]) } ?? 0), "\(label) clock anchor")
        if let target = object(expected["PaneTarget"]) {
            #expect(chrome.agentPaneTarget.map { [UInt64($0.windowID), $0.generation] }
                == [number(target["WindowID"]), number(target["Generation"])], "\(label) pane target")
        } else {
            #expect(chrome.agentPaneTarget == nil, "\(label) no pane target")
        }
    }

    @Test("Suite 3k: the agent chat comes from the core's committed conversation byte for byte as the BEAM encoded it")
    func agentChatGoldenParity() throws {
        let goldens = try Self.loadAgentChatGoldens()
        #expect(goldens.count >= 2 && goldens.contains { $0.name.hasSuffix("every_section") }, "the every-section chat has a golden fixture")
        for golden in goldens {
            var rust = MingaCoreSession()
            let status = rust.feedData(Self.packet4(Self.overlayKeyframe([golden.payload])))
            #expect(status.ok && status.framesCommitted == 1, "\(golden.name): commits")
            Self.expectAgentChat(rust.conversationSnapshot(), rust.chromeSnapshot(), golden.expected, golden.name)
        }
    }

    @Test("Suite 3k: Swift steps over every agent chat the BEAM encodes by its framing, landing on the next command")
    func agentChatGoldensStepOverExactly() throws {
        for golden in try Self.loadAgentChatGoldens() {
            var data = golden.payload
            data.append(contentsOf: [OP_SET_CURSOR_SHAPE, CURSOR_BEAM])
            let (command, size) = try decodeCommand(data: data, offset: 0)
            #expect(command == nil && size == golden.payload.count, "\(golden.name): stepped over by its framing")
            let (next, nextSize) = try decodeCommand(data: data, offset: size)
            guard case .setCursorShape(.beam) = next else {
                Issue.record("\(golden.name): the sentinel after the command did not decode"); continue
            }
            #expect(nextSize == 2, "\(golden.name): sentinel size")
        }
    }

    /// `gui_agent_chat` with a header saying `visible` and, when visible, a model section naming `model`.
    private static func agentChatCmd(visible: Bool, model: String = "") -> Data {
        guard visible else { return Data([OP_GUI_AGENT_CHAT, 0]) }
        var model16 = Data()
        appendString16(&model16, model)
        var out = Data([OP_GUI_AGENT_CHAT, 2, 0x01, 0, 2, 1, 0, 0x02])
        appendU16(&out, UInt16(model16.count))
        out.append(model16)
        return out
    }

    @Test("Suite 3k: the chat keeps its identity until a frame sends it again, survives a keyframe that leaves it out, and a rejected frame changes nothing")
    func agentChatIdentityAndKeyframes() throws {
        var rust = MingaCoreSession()
        func delta(_ seq: UInt32, base: UInt32? = nil, _ commands: [Data]) -> MingaFeedStatus {
            var frame = Self.beginFrameCmd(frameSeq: seq, baseFrameSeq: base ?? seq - 1, generation: 1)
            for command in commands { frame.append(command) }
            frame.append(Self.commitFrameCmd(frameSeq: seq, inputSeq: 0))
            defer { _ = rust.drainOutbound() }
            return rust.feedData(Self.packet4(frame))
        }

        let empty = rust.conversationSnapshot()
        #expect(!empty.chat.visible && empty.hasSameChat(as: nil))
        #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([Self.agentChatCmd(visible: true, model: "first")]))).framesCommitted == 1)
        _ = rust.drainOutbound()
        let first = rust.conversationSnapshot()
        #expect(first.chat.visible && first.chat.model == "first")
        #expect(!first.hasSameChat(as: empty) && !first.hasSameChat(as: nil) && first.hasSameChat(as: first))

        // A frame that sends no chat keeps the very chat.
        #expect(delta(2, []).framesCommitted == 1)
        let kept = rust.conversationSnapshot()
        #expect(kept.hasSameChat(as: first))

        // A keyframe that leaves the chat out keeps it too.
        #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([], seq: 3))).framesCommitted == 1)
        _ = rust.drainOutbound()
        let afterKeyframe = rust.conversationSnapshot()
        #expect(afterKeyframe.hasSameChat(as: first) && afterKeyframe.chat.model == "first")

        // Sending the chat again, even unchanged, is a new chat.
        #expect(delta(4, [Self.agentChatCmd(visible: true, model: "first")]).framesCommitted == 1)
        let resent = rust.conversationSnapshot()
        #expect(!resent.hasSameChat(as: afterKeyframe) && resent.chat == afterKeyframe.chat)

        // A frame the core rejects changes no chat.
        let rejected = delta(9, base: 1, [Self.agentChatCmd(visible: true, model: "rejected")])
        #expect(rejected.framesCommitted == 0 && rejected.framesRejected == 1)
        #expect(rust.conversationSnapshot().hasSameChat(as: resent))

        // The last chat in a frame wins; a hidden chat is a new, empty one.
        #expect(delta(5, [Self.agentChatCmd(visible: true, model: "lost"), Self.agentChatCmd(visible: false)]).framesCommitted == 1)
        let hidden = rust.conversationSnapshot()
        #expect(!hidden.hasSameChat(as: resent) && !hidden.chat.visible && hidden.chat.model.isEmpty && hidden.hasSameChat(as: nil))
        #expect(!rust.chromeSummary.isOpen(.agentChat))

        // Earlier snapshots keep what they held after the session is gone.
        rust = MingaCoreSession()
        #expect(first.chat.model == "first" && resent.chat.visible)
    }

    @Test("Suite 3k: the core holds chat text that is not UTF-8 as sent and never refuses the frame; display text shows U+FFFD, identities read as empty, and the last stop key hint wins; the reply chrome holds its clock anchor and Review shortcut")
    func agentChatTextThatIsNotUTF8() throws {
        let bad = Self.shellInvalid
        let shown = Self.shellInvalidShown
        func string16(_ bytes: Data) -> Data {
            var out = Data()
            Self.appendBytes16(&out, bytes)
            return out
        }
        var prompt = string16(bad)
        prompt.append(1)
        Self.appendU16(&prompt, 0)
        Self.appendU16(&prompt, 0)
        prompt.append(contentsOf: [0, 1])
        var completion = Data([1, 0, 0])
        Self.appendU16(&completion, 0)
        Self.appendU16(&completion, 0)
        completion.append(1)
        for field in [bad, bad, Data([0xFF, 0x69, 0x64]), bad, bad] { completion.append(string16(field)) }
        completion.append(0)
        completion.append(string16(bad))
        let sections: [(UInt8, Data)] = [
            (0x01, Data([1, 2])),
            (0x02, string16(bad)),
            (0x03, prompt),
            (0x07, completion),
            (0x08, string16(Data([0xFF, 0x68]))),
            (0x0C, string16(Data("session-1".utf8)) + string16(Data("request-1".utf8))),
            (0x12, string16(bad)),
            (0x13, string16(bad) + string16(bad)),
            (0x14, string16(bad)),
            (0x15, Data([1]) + string16(Data([0xFF, 0x6F])) + string16(bad)),
            (0x17, string16(bad)),
            (0x1A, string16(Data("Esc".utf8))),
            (0x1A, string16(bad)),
            (0x19, Data([0, 0, 0x01, 0xA3, 0x18, 0x5C, 0x50, 0x00]) + string16(bad)),
        ]
        var command = Data([OP_GUI_AGENT_CHAT, UInt8(sections.count)])
        for (id, payload) in sections {
            command.append(id)
            Self.appendU16(&command, UInt16(payload.count))
            command.append(payload)
        }

        var rust = MingaCoreSession()
        let status = rust.feedData(Self.packet4(Self.overlayKeyframe([command])))
        #expect(status.ok && status.framesCommitted == 1 && status.framesRejected == 0, "chat text that is not UTF-8 commits")
        let chat = rust.conversationSnapshot().chat
        #expect(chat.visible)
        #expect([chat.model, chat.prompt, chat.title, chat.pendingModelChange, chat.modelPill, chat.stopKeyHint, chat.replyReviewKey]
            == Array(repeating: shown, count: 7), "display text shows U+FFFD")
        #expect(chat.sessionStartedAtUnixMs == 1_800_000_000_000, "the reply chrome's clock anchor is held as sent")
        #expect(chat.thinkingLevel == "", "the thinking level is an identity and reads as empty")
        #expect(chat.contextUsage == MingaAgentChatPair(first: shown, second: shown))
        #expect(chat.thinkingOptions == [MingaAgentChatPair(first: "", second: shown)], "an option's level reads as empty and its label shows U+FFFD")
        let candidate = try #require(chat.completion?.candidates.first)
        #expect([candidate.name, candidate.detail, candidate.tag, candidate.group, chat.completion?.note ?? ""]
            == Array(repeating: shown, count: 5))
        #expect(candidate.id == "", "a candidate id is an identity and reads as empty")
        #expect(chat.stopTarget?.requestID == "request-1")
    }
}

// MARK: - Suite 3l: The agent transcript and the subagent peek from the core's committed conversation

extension SwiftRustDifferentialTests {
    private static let transcriptMessages: Set<String> = [
        "gui_agent_transcript", "gui_agent_transcript_details", "gui_subagent_peek", "gui_subagent_peek_transcript",
    ]

    /// The BEAM's golden fixtures for the transcript and peek commands, with the values the BEAM gave its encoder.
    private static func loadTranscriptGoldens() throws -> [OverlayGolden] {
        let url = repoRoot().appendingPathComponent("test/fixtures/protocol_golden/beam_to_frontend.json")
        let fixtures = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        return fixtures.compactMap { fixture in
            guard let message = fixture["message"] as? String, transcriptMessages.contains(message),
                  let name = fixture["name"] as? String,
                  let payload = (fixture["payload"] as? String).flatMap({ Data(base64Encoded: $0) }),
                  let expected = fixture["expected"] as? [String: Any] else { return nil }
            return OverlayGolden(name: name, message: message, payload: payload, expected: expected)
        }
    }

    /// A transcript state as one comparable line, since the state's initializer is the package's own.
    private static func shape(_ state: MingaTranscriptState?) -> String? {
        state.map { "seeded=\($0.seeded) epoch=\($0.epoch) truncated=\($0.truncated) count=\($0.messageCount)" }
    }

    private static func overlap(_ overlap: MingaTranscriptOverlap) -> [Int] { [overlap.trimFront, overlap.kept] }

    private static func golden(_ goldens: [OverlayGolden], _ name: String) throws -> OverlayGolden {
        try #require(goldens.first { $0.name == name }, "golden \(name)")
    }

    /// A transcript command (`opcode` 0x86 or 0xB0) holding user messages `ids`, each saying "seed <id>".
    private static func transcriptCmd(
        _ opcode: UInt8 = OP_GUI_AGENT_TRANSCRIPT, epoch: UInt32, append: (trimFront: UInt32, baseCount: UInt32)? = nil,
        truncated: Bool = false, _ ids: [UInt32]
    ) -> Data {
        var payload = Data([1, append == nil ? 0 : 1])
        appendU32(&payload, epoch)
        payload.append(truncated ? 1 : 0)
        if let append {
            appendU32(&payload, append.trimFront)
            appendU32(&payload, append.baseCount)
        }
        appendU32(&payload, UInt32(ids.count))
        for id in ids {
            let text = Data("seed \(id)".utf8)
            appendU32(&payload, id)
            appendU32(&payload, UInt32(5 + text.count))
            payload.append(0x01)
            appendU32(&payload, UInt32(text.count))
            payload.append(text)
        }
        var out = Data([opcode])
        appendU32(&out, UInt32(payload.count))
        out.append(payload)
        return out
    }

    /// An offer fixture (`{"base64": ...}`, 16 bytes) as the core's two big-endian halves.
    private static func offer(_ value: Any?) -> [UInt64]? {
        guard let raw = object(value), let bytes = (raw["base64"] as? String).flatMap({ Data(base64Encoded: $0) }), bytes.count == 16 else { return nil }
        let high = bytes.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        let low = bytes.suffix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return [high, low]
    }

    private static func expectRuns(_ actual: [[MingaTranscriptRun]], _ expected: Any?, _ label: String) {
        let lines = list(expected)
        #expect(actual.count == lines.count, "\(label) line count")
        for (line, (runs, want)) in zip(0..., zip(actual, lines)) {
            let wantRuns = list(want["Runs"])
            #expect(runs.count == wantRuns.count, "\(label) line \(line) run count")
            for (run, wantRun) in zip(runs, wantRuns) {
                expectText(run.text, wantRun["Text"], "\(label) run text")
                #expect([UInt64(run.fg), UInt64(run.bg), UInt64(run.flags)]
                    == ["FG", "BG", "Flags"].map { number(wantRun[$0]) }, "\(label) run style")
                if let url = wantRun["URL"] {
                    expectText(run.url ?? "", url, "\(label) run url")
                } else {
                    #expect(run.url == nil, "\(label) run has no url")
                }
            }
        }
    }

    private static func expectToolCall(_ tool: MingaToolCall, _ body: [String: Any], _ type: UInt64, _ label: String) {
        let styled = [8, 12, 15].contains(type)
        #expect(tool.styled == styled, "\(label) styled")
        #expect([UInt64(tool.status), tool.isError ? 1 : 0, tool.collapsed ? 1 : 0, UInt64(tool.durationMs), UInt64(tool.state),
                 UInt64(tool.autoApproved), UInt64(tool.previewKind)]
            == ["Status", "Error", "Collapsed", "DurationMs", "State", "AutoApproved", "PreviewKind"].map { number(body[$0]) },
            "\(label) tool scalars")
        for (text, key) in [(tool.name, "Name"), (tool.summary, "Summary"), (tool.step, "Step")] {
            expectText(text, body[key], "\(label) tool \(key)")
        }
        if styled {
            expectRuns(tool.resultLines, body["Lines"], "\(label) result lines")
        } else {
            expectText(tool.result, body["Result"], "\(label) result")
        }
        #expect(tool.previewLines == (body["PreviewLines"] as? [String] ?? []), "\(label) preview lines")
        let retained = offer(body["RetainedOutputOffer"])
        #expect(tool.retainedOutput.map { [$0.high, $0.low] } == retained, "\(label) retained output")
        if let folder = offer(body["FolderRecoveryOffer"]) {
            #expect(tool.folderRecovery.map { [$0.offer.high, $0.offer.low] } == folder, "\(label) folder offer")
            expectText(tool.folderRecovery?.label ?? "", body["ActionLabel"], "\(label) folder label")
            expectText(tool.folderRecovery?.keyHint ?? "", body["KeyHint"], "\(label) folder key hint")
        } else {
            #expect(tool.folderRecovery == nil, "\(label) no folder recovery")
        }
        if let source = offer(body["SourceOffer"]) {
            #expect(tool.source.map { [$0.offer.high, $0.offer.low] } == source, "\(label) source offer")
            expectText(tool.source?.label ?? "", body["SourceLabel"], "\(label) source label")
        } else {
            #expect(tool.source == nil, "\(label) no source")
        }
    }

    /// Checks one message the core holds against the values the BEAM encoded.
    private static func expectMessage(_ message: MingaTranscriptMessage?, _ expected: [String: Any], _ label: String) {
        guard let message else { Issue.record("\(label): message missing"); return }
        #expect(UInt64(message.id) == number(expected["ID"]), "\(label) id")
        let body = object(expected["Body"]) ?? [:]
        let type = number(body["Type"])
        switch (type, message.body) {
        case (1, .user(let text)), (2, .assistant(let text)), (16, .sentNow(let text)):
            expectText(text, body["Text"], "\(label) text")
        case (3, .thinking(let text, let collapsed, let durationMs)):
            expectText(text, body["Text"], "\(label) text")
            #expect([collapsed ? 1 : 0, UInt64(durationMs)] == [number(body["Collapsed"]), number(body["DurationMs"])], "\(label) thinking")
        case (5, .system(let text, let isError)):
            expectText(text, body["Text"], "\(label) text")
            #expect((isError ? 1 : 0) == number(body["Level"]), "\(label) level")
        case (6, .usage(let usage)):
            #expect([usage.input, usage.output, usage.cacheRead, usage.cacheWrite, usage.costMicros].map(UInt64.init)
                == ["Input", "Output", "CacheRead", "CacheWrite", "CostMicros"].map { number(body[$0]) }, "\(label) usage")
        case (7, .styledAssistant(let lines)):
            expectRuns(lines, body["Lines"], "\(label) styled")
        case (10, .markdown(let blocks)):
            let wantBlocks = list(body["Blocks"])
            #expect(blocks.count == wantBlocks.count, "\(label) block count")
            for (block, want) in zip(blocks, wantBlocks) {
                #expect([UInt64(block.id), UInt64(block.kind), UInt64(block.flags), UInt64(block.level), UInt64(block.indent),
                         block.ordered ? 1 : 0, UInt64(block.ordinal), UInt64(block.height), UInt64(block.capabilityFlags)]
                    == ["BlockID", "Kind", "Flags", "Level", "Indent", "Ordered", "Ordinal", "Height", "CapabilityFlags"].map { number(want[$0]) },
                    "\(label) block scalars")
                for (text, key) in [(block.language, "Language"), (block.label, "Label"), (block.targetPath, "TargetPath")] {
                    expectText(text, want[key], "\(label) block \(key)")
                }
                expectRuns(block.lines, want["Lines"], "\(label) block lines")
            }
        case (9, .approval(let card)):
            #expect([UInt64(card.status), UInt64(card.previewKind)] == [number(body["Status"]), number(body["PreviewKind"])], "\(label) approval scalars")
            for (text, key) in [(card.name, "Name"), (card.summary, "Summary"), (card.toolCallID, "ToolCallID"),
                                (card.sessionID, "SessionID"), (card.requestID, "RequestID"), (card.ruleText, "RuleText"),
                                (card.keyHintKeys, "KeyHintKeys"), (card.keyHintAction, "KeyHintAction")] {
                expectText(text, body[key], "\(label) approval \(key)")
            }
            #expect(card.previewLines == (body["PreviewLines"] as? [String] ?? []), "\(label) approval preview")
            #expect(card.accessLines == (body["AccessLines"] as? [String] ?? []), "\(label) approval access")
            let actions = list(body["Actions"])
            #expect(card.actions.count == actions.count, "\(label) action count")
            for (action, want) in zip(card.actions, actions) {
                expectText(action.key, want["Key"], "\(label) action key")
                expectText(action.label, want["Label"], "\(label) action label")
                #expect(UInt64(action.decision) == number(want["Decision"]), "\(label) action decision")
            }
        case (4, .toolCall(let tool)), (8, .toolCall(let tool)), (11, .toolCall(let tool)), (12, .toolCall(let tool)),
             (13, .toolCall(let tool)), (14, .toolCall(let tool)), (15, .toolCall(let tool)):
            expectToolCall(tool, body, type, label)
        default:
            Issue.record("\(label): body type \(type) read as \(message.body)")
        }
    }

    /// Checks the transcript `which` against a golden's header and messages, after a full replace or an append onto `seedCount` seed messages.
    private static func expectTranscript(
        _ conversation: MingaConversationSnapshot, _ which: MingaTranscriptSelector, _ golden: OverlayGolden, kept: Int = 0
    ) {
        let expected = golden.expected
        let messages = list(expected["Messages"])
        guard let state = conversation.transcript(which) else { Issue.record("\(golden.name): no transcript"); return }
        #expect(state.seeded && UInt64(state.epoch) == number(expected["Epoch"]) && (state.truncated ? 1 : 0) == number(expected["Truncated"]),
                "\(golden.name) header")
        #expect(state.messageCount == kept + messages.count, "\(golden.name) message count")
        for (offset, want) in messages.enumerated() {
            expectMessage(conversation.message(which, at: kept + offset), want, "\(golden.name) message \(offset)")
        }
    }

    @Test("Suite 3l: the main transcript comes from the core byte for byte as the BEAM encoded it, and invalid UTF-8 is refused")
    func mainTranscriptGoldenParity() throws {
        let goldens = try Self.loadTranscriptGoldens().filter { $0.message == "gui_agent_transcript" }
        #expect(goldens.contains { $0.name.hasSuffix("every_body") } && goldens.contains { $0.name.hasSuffix("trim_front") },
                "the every-body and trimming transcripts have golden fixtures")
        for golden in goldens {
            var rust = MingaCoreSession()
            let expected = golden.expected
            if Self.number(expected["Mode"]) == 0 {
                let status = rust.feedData(Self.packet4(Self.overlayKeyframe([golden.payload])))
                if golden.name.hasSuffix("invalid_utf8") {
                    #expect(status.framesCommitted == 0 && status.framesRejected == 1, "\(golden.name): refused")
                    #expect(rust.conversationSnapshot().transcript(.main)?.seeded != true, "\(golden.name): nothing seeded")
                    continue
                }
                #expect(status.framesCommitted == 1, "\(golden.name): commits")
                Self.expectTranscript(rust.conversationSnapshot(), .main, golden)
                continue
            }
            // An append lands on a seeded transcript of its epoch holding exactly the messages it trims and keeps.
            let trimFront = Int(Self.number(expected["TrimFront"]) )
            let baseCount = Int(Self.number(expected["BaseCount"]) )
            let seed = (0..<(trimFront + baseCount)).map { UInt32(100 + $0) }
            let epoch = UInt32(Self.number(expected["Epoch"]))
            #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([Self.transcriptCmd(epoch: epoch, seed)]))).framesCommitted == 1)
            var delta = Self.beginFrameCmd(frameSeq: 2, baseFrameSeq: 1, generation: 1)
            delta.append(golden.payload)
            delta.append(Self.commitFrameCmd(frameSeq: 2, inputSeq: 0))
            #expect(rust.feedData(Self.packet4(delta)).framesCommitted == 1, "\(golden.name): commits")
            let conversation = rust.conversationSnapshot()
            for index in 0..<baseCount {
                #expect(conversation.messageID(.main, at: index) == seed[trimFront + index], "\(golden.name): kept message \(index)")
            }
            Self.expectTranscript(conversation, .main, golden, kept: baseCount)
        }
    }

    @Test("Suite 3l: the subagent peek and its child transcript come from the core as the BEAM encoded them, together")
    func subagentPeekGoldenParity() throws {
        let goldens = try Self.loadTranscriptGoldens()
        let open = try Self.golden(goldens, "gui_subagent_peek.open_pane")
        let stepsOnly = try Self.golden(goldens, "gui_subagent_peek.steps_only")
        let full = try Self.golden(goldens, "gui_subagent_peek_transcript.full_replace")
        let append = try Self.golden(goldens, "gui_subagent_peek_transcript.append")
        let empty = try Self.golden(goldens, "gui_subagent_peek_transcript.empty")

        var rust = MingaCoreSession()
        #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([open.payload, full.payload]))).framesCommitted == 1)
        let chrome = rust.chromeSnapshot()
        let peek = try #require(chrome.subagentPeek)
        #expect(UInt64(peek.parentWindowID) == Self.number(open.expected["ParentWindowID"]))
        let steps = Self.list(open.expected["Steps"])
        #expect(peek.steps.count == steps.count)
        for (step, want) in zip(peek.steps, steps) {
            #expect(UInt64(step.entryID) == Self.number(want["EntryID"]), "step entry id")
            Self.expectText(step.token, want["Token"], "step token")
            for (text, key) in [(step.label, "Label"), (step.report, "Report")] {
                Self.expectDisplayText(text, want[key], "step \(key)")
            }
        }
        let wantPane = try #require(Self.list(open.expected["Panes"]).first)
        let pane = try #require(peek.pane)
        for (rect, key) in [(pane.parentRect, "ParentRect"), (pane.peekRect, "PeekRect")] {
            let want = Self.object(wantPane[key]) ?? [:]
            #expect([rect.row, rect.col, rect.width, rect.height].map(UInt64.init)
                == ["Row", "Col", "Width", "Height"].map { Self.number(want[$0]) }, "pane \(key)")
        }
        #expect([UInt64(pane.windowID), UInt64(pane.state), UInt64(pane.index), UInt64(pane.cursorRow), UInt64(pane.cursorColumn), UInt64(pane.flags)]
            == ["WindowID", "State", "Index", "CursorRow", "CursorColumn", "Flags"].map { Self.number(wantPane[$0]) }, "pane scalars")
        // The token is an identity and reads as empty when it is not UTF-8; the rest is display text, shown with U+FFFD.
        Self.expectText(pane.token, wantPane["Token"], "pane token")
        for (text, key) in [(pane.parent, "Parent"), (pane.title, "Title"), (pane.elapsed, "Elapsed"),
                            (pane.brief, "Brief"), (pane.result, "Result"), (pane.prompt, "Prompt"), (pane.notice, "Notice")] {
            Self.expectDisplayText(text, wantPane[key], "pane \(key)")
        }
        let promptBytes = (Self.object(wantPane["Prompt"])?["base64"] as? String).flatMap { Data(base64Encoded: $0) }
            ?? Data(((wantPane["Prompt"] as? String) ?? "").utf8)
        #expect(pane.promptIsLossy == (String(data: promptBytes, encoding: .utf8) == nil), "pane prompt lossiness")
        let siblings = Self.list(wantPane["Siblings"])
        #expect(pane.siblings.count == siblings.count)
        for (sibling, want) in zip(pane.siblings, siblings) {
            Self.expectText(sibling.token, want["Token"], "sibling token")
            Self.expectDisplayText(sibling.title, want["Title"], "sibling title")
            #expect(UInt64(sibling.state) == Self.number(want["State"]), "sibling state")
        }
        #expect(rust.conversationSnapshot().peekToken == Array("sa-1".utf8))
        Self.expectTranscript(rust.conversationSnapshot(), .peek, full)

        // The child transcript appends onto what the same pane holds.
        var delta = Self.beginFrameCmd(frameSeq: 2, baseFrameSeq: 1, generation: 1)
        delta.append(append.payload)
        delta.append(Self.commitFrameCmd(frameSeq: 2, inputSeq: 0))
        #expect(rust.feedData(Self.packet4(delta)).framesCommitted == 1)
        let appended = rust.conversationSnapshot()
        Self.expectTranscript(appended, .peek, append, kept: Int(Self.number(append.expected["BaseCount"])))
        #expect(appended.transcript(.main)?.seeded != true, "the child transcript is not the main one")

        // An empty full replace empties the child transcript and keeps it seeded.
        #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([open.payload, empty.payload], seq: 3))).framesCommitted == 1)
        Self.expectTranscript(rust.conversationSnapshot(), .peek, empty)

        // Steps without a pane open the peek but hold no child transcript, so a child transcript in the same frame does not fit.
        var fresh = MingaCoreSession()
        #expect(fresh.feedData(Self.packet4(Self.overlayKeyframe([stepsOnly.payload]))).framesCommitted == 1)
        #expect(fresh.chromeSnapshot().subagentPeek?.pane == nil && fresh.chromeSnapshot().subagentPeek?.steps.count == 2)
        #expect(fresh.conversationSnapshot().transcript(.peek) == nil && fresh.conversationSnapshot().peekToken == nil)
        let refused = fresh.feedData(Self.packet4(Self.overlayKeyframe([stepsOnly.payload, full.payload], seq: 2)))
        #expect(refused.framesCommitted == 0 && refused.framesRejected == 1)
    }

    /// A `gui_agent_transcript_details` (0xB9) of `epoch` with one record per entry, as the BEAM lays it out (`docs/GUI_PROTOCOL.md`).
    private static func transcriptDetailsCmd(
        epoch: UInt32, _ entries: [(id: UInt32, hasDiff: UInt8, added: UInt32, removed: UInt32, filename: Data, startedAt: UInt64, stopKey: Data)],
        presentations: [UInt32: (timestamp: Data, footerKind: UInt8, label: Data, duration: Data)] = [:]
    ) -> Data {
        var payload = Data()
        appendU32(&payload, epoch)
        appendU32(&payload, UInt32(entries.count))
        for entry in entries {
            appendU32(&payload, entry.id)
            payload.append(entry.hasDiff)
            appendU32(&payload, entry.added)
            appendU32(&payload, entry.removed)
            appendBytes16(&payload, entry.filename)
            for shift in stride(from: 56, through: 0, by: -8) { payload.append(UInt8(truncatingIfNeeded: entry.startedAt >> UInt64(shift))) }
            appendBytes16(&payload, entry.stopKey)
            let presentation = presentations[entry.id] ?? (Data(), 0, Data(), Data())
            appendBytes16(&payload, presentation.timestamp)
            payload.append(presentation.footerKind)
            appendBytes16(&payload, presentation.label)
            appendBytes16(&payload, presentation.duration)
        }
        var out = Data([OP_GUI_AGENT_TRANSCRIPT_DETAILS])
        appendU32(&out, UInt32(payload.count))
        out.append(payload)
        return out
    }

    @Test("Suite 3l: transcript details attach to the messages their update emits, as the BEAM encoded them")
    func transcriptDetailsGoldenParity() throws {
        let golden = try Self.golden(Self.loadTranscriptGoldens(), "gui_agent_transcript_details.tool_and_approval")
        let epoch = UInt32(Self.number(golden.expected["Epoch"]))
        let entries = Self.list(golden.expected["Entries"])
        let ids = entries.map { UInt32(Self.number($0["ID"])) }
        var rust = MingaCoreSession()
        // A plain message between the annotated ones has no details.
        let status = rust.feedData(Self.packet4(Self.overlayKeyframe([golden.payload, Self.transcriptCmd(epoch: epoch, [ids[0], 50] + ids.dropFirst())])))
        #expect(status.ok && status.framesCommitted == 1)
        let conversation = rust.conversationSnapshot()
        #expect(conversation.message(.main, at: 1)?.details == nil)
        for (index, want) in zip([0] + Array(2...entries.count), entries) {
            let details = try #require(conversation.message(.main, at: index)?.details, "\(golden.name) entry \(index)")
            if Self.number(want["HasDiff"]) == 1 {
                #expect(details.diffCounts == MingaTranscriptDetails.DiffCounts(
                    added: UInt32(Self.number(want["LinesAdded"])), removed: UInt32(Self.number(want["LinesRemoved"]))))
            } else {
                #expect(details.diffCounts == nil)
            }
            let started = Self.number(want["StartedAtUnixMs"])
            #expect(details.startedAtUnixMs == (started == 0 ? nil : started))
            Self.expectText(details.editFilename, want["EditFilename"], "\(golden.name) filename")
            Self.expectText(details.stopKey, want["StopKey"], "\(golden.name) stop key")
            Self.expectText(details.timestamp, want["Timestamp"], "\(golden.name) timestamp")
            #expect(UInt64(details.footerKind) == Self.number(want["FooterKind"]), "\(golden.name) footer kind")
            Self.expectText(details.footerLabel, want["FooterLabel"], "\(golden.name) footer label")
            Self.expectText(details.footerDuration, want["FooterDuration"], "\(golden.name) footer duration")
        }
    }

    @Test("Suite 3l: a details companion that does not describe its update refuses the frame; a dangling one annotates nothing; a filename, Stop key, timestamp or footer that is not UTF-8, and a footer kind the protocol does not name, are held as sent")
    func transcriptDetailsRefusalsAndText() throws {
        func record(_ id: UInt32, hasDiff: UInt8 = 1, filename: Data = Data(), stopKey: Data = Data())
            -> (id: UInt32, hasDiff: UInt8, added: UInt32, removed: UInt32, filename: Data, startedAt: UInt64, stopKey: Data) {
            (id, hasDiff, 4, 1, filename, 0, stopKey)
        }
        var rust = MingaCoreSession()
        #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([Self.transcriptCmd(epoch: 3, [1, 2])]))).framesCommitted == 1)
        _ = rust.drainOutbound()
        let seeded = rust.conversationSnapshot()
        func delta(_ seq: UInt32, _ commands: [Data]) -> MingaFeedStatus {
            var frame = Self.beginFrameCmd(frameSeq: seq, baseFrameSeq: seq - 1, generation: 1)
            for command in commands { frame.append(command) }
            frame.append(Self.commitFrameCmd(frameSeq: seq, inputSeq: 0))
            defer { _ = rust.drainOutbound() }
            return rust.feedData(Self.packet4(frame))
        }
        let update = Self.transcriptCmd(epoch: 3, append: (0, 2), [3, 4])
        for companion in [
            Self.transcriptDetailsCmd(epoch: 4, [record(3)]),
            Self.transcriptDetailsCmd(epoch: 3, [record(5)]),
            Self.transcriptDetailsCmd(epoch: 3, [record(4), record(3)]),
        ] {
            let refused = delta(2, [companion, update])
            #expect(refused.framesCommitted == 0 && refused.framesRejected == 1)
            #expect(rust.conversationSnapshot().hasSameTranscript(.main, as: seeded))
        }

        // A dangling companion annotates nothing.
        #expect(delta(2, [update, Self.transcriptDetailsCmd(epoch: 3, [record(3)])]).framesCommitted == 1)
        #expect(rust.conversationSnapshot().message(.main, at: 2)?.details == nil)

        // The filename and Stop key are display text; a has_diff byte other than 1 is no counts, and refuses nothing.
        let bad = Self.shellInvalid
        let companion = Self.transcriptDetailsCmd(
            epoch: 3, [record(4, hasDiff: 2, filename: bad, stopKey: bad)], presentations: [4: (bad, 9, bad, bad)]
        )
        #expect(delta(3, [companion, Self.transcriptCmd(epoch: 3, append: (0, 3), [4])]).framesCommitted == 1)
        let details = try #require(rust.conversationSnapshot().message(.main, at: 3)?.details)
        let shown = Self.shellInvalidShown
        #expect(details == MingaTranscriptDetails(
            diffCounts: nil, editFilename: shown, startedAtUnixMs: nil, stopKey: shown,
            timestamp: shown, footerKind: 9, footerLabel: shown, footerDuration: shown
        ))
        // The kept messages keep what their own update said.
        #expect(rust.conversationSnapshot().message(.main, at: 2)?.details == nil)
    }

    @Test("Suite 3l: Swift steps over every transcript and peek command the BEAM encodes by its framing, landing on the next command")
    func transcriptGoldensStepOverExactly() throws {
        let goldens = try Self.loadTranscriptGoldens()
        #expect(Set(goldens.map(\.message)) == Self.transcriptMessages)
        for golden in goldens {
            var data = golden.payload
            data.append(contentsOf: [OP_SET_CURSOR_SHAPE, CURSOR_BEAM])
            let (command, size) = try decodeCommand(data: data, offset: 0)
            #expect(command == nil && size == golden.payload.count, "\(golden.name): stepped over by its framing")
            let (next, nextSize) = try decodeCommand(data: data, offset: size)
            guard case .setCursorShape(.beam) = next else {
                Issue.record("\(golden.name): the sentinel after the command did not decode"); continue
            }
            #expect(nextSize == 2, "\(golden.name): sentinel size")
        }
    }

    @Test("Suite 3l: a transcript keeps its messages' identities across appends, shares what it keeps, survives a keyframe, and a rejected frame changes nothing")
    func transcriptIdentityAndKeyframes() throws {
        var rust = MingaCoreSession()
        func delta(_ seq: UInt32, base: UInt32? = nil, _ commands: [Data]) -> MingaFeedStatus {
            var frame = Self.beginFrameCmd(frameSeq: seq, baseFrameSeq: base ?? seq - 1, generation: 1)
            for command in commands { frame.append(command) }
            frame.append(Self.commitFrameCmd(frameSeq: seq, inputSeq: 0))
            defer { _ = rust.drainOutbound() }
            return rust.feedData(Self.packet4(frame))
        }

        let empty = rust.conversationSnapshot()
        #expect(Self.shape(empty.transcript(.main)) == "seeded=false epoch=0 truncated=false count=0")
        #expect(empty.hasSameTranscript(.main, as: nil))
        #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([Self.transcriptCmd(epoch: 3, [1, 2, 3])]))).framesCommitted == 1)
        _ = rust.drainOutbound()
        let seeded = rust.conversationSnapshot()
        #expect(Self.shape(seeded.transcript(.main)) == "seeded=true epoch=3 truncated=false count=3")
        #expect(!seeded.hasSameTranscript(.main, as: empty) && seeded.hasSameTranscript(.main, as: seeded))
        #expect(Self.overlap(seeded.transcriptOverlap(.main, with: empty)) == [0, 0])
        let identities = seeded.messageIdentities(.main, from: 0, count: 10)
        #expect(identities.count == 3 && Set(identities).count == 3)
        #expect(identities == (0..<3).compactMap { seeded.messageIdentity(.main, at: $0) })
        #expect(seeded.messageIdentity(.main, at: 3) == nil && seeded.messageID(.main, at: -1) == nil)
        #expect(seeded.message(.main, at: 1) == MingaTranscriptMessage(id: 2, body: .user("seed 2")))

        // A frame that sends no transcript keeps the very transcript.
        #expect(delta(2, []).framesCommitted == 1)
        let kept = rust.conversationSnapshot()
        #expect(kept.hasSameTranscript(.main, as: seeded))

        // A streaming patch keeps the head's identities and replaces the tail.
        #expect(delta(3, [Self.transcriptCmd(epoch: 3, append: (0, 2), [3])]).framesCommitted == 1)
        let patched = rust.conversationSnapshot()
        #expect(!patched.hasSameTranscript(.main, as: kept))
        #expect(Self.overlap(patched.transcriptOverlap(.main, with: kept)) == [0, 2])
        #expect(Array(patched.messageIdentities(.main, from: 0, count: 2)) == Array(identities.prefix(2)))
        #expect(patched.messageIdentity(.main, at: 2) != identities[2] && patched.messageID(.main, at: 2) == 3)

        // A trim drops the head and keeps the rest's identities.
        #expect(delta(4, [Self.transcriptCmd(epoch: 3, append: (1, 2), truncated: true, [4])]).framesCommitted == 1)
        let trimmed = rust.conversationSnapshot()
        #expect(Self.shape(trimmed.transcript(.main)) == "seeded=true epoch=3 truncated=true count=3")
        #expect(Self.overlap(trimmed.transcriptOverlap(.main, with: patched)) == [1, 2])
        #expect(trimmed.messageIdentity(.main, at: 0) == identities[1])

        // A keyframe that leaves the transcript out keeps it.
        #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([], seq: 5))).framesCommitted == 1)
        _ = rust.drainOutbound()
        let afterKeyframe = rust.conversationSnapshot()
        #expect(afterKeyframe.hasSameTranscript(.main, as: trimmed))

        // An append that does not fit, another epoch or too long a base, is rejected and changes nothing.
        for commands in [[Self.transcriptCmd(epoch: 4, append: (0, 1), [9])], [Self.transcriptCmd(epoch: 3, append: (1, 3), [9])]] {
            let rejected = delta(6, commands)
            #expect(rejected.framesCommitted == 0 && rejected.framesRejected == 1)
            #expect(rust.conversationSnapshot().hasSameTranscript(.main, as: afterKeyframe))
        }

        // A full replace shares nothing, even with equal messages.
        #expect(delta(6, [Self.transcriptCmd(epoch: 3, [2, 3, 4])]).framesCommitted == 1)
        let replaced = rust.conversationSnapshot()
        #expect(Self.overlap(replaced.transcriptOverlap(.main, with: afterKeyframe)) == [0, 0])

        // A hidden chat in the frame unseeds the main transcript, wherever the transcript sat.
        #expect(delta(7, [Self.transcriptCmd(epoch: 3, append: (0, 3), [5]), Data([OP_GUI_AGENT_CHAT, 0])]).framesCommitted == 1)
        #expect(Self.shape(rust.conversationSnapshot().transcript(.main)) == "seeded=false epoch=0 truncated=false count=0")

        // Earlier snapshots keep what they held after the session is gone.
        rust = MingaCoreSession()
        #expect(seeded.message(.main, at: 2) == MingaTranscriptMessage(id: 3, body: .user("seed 3")))
        #expect(trimmed.messageID(.main, at: 2) == 4)
    }

    @Test("Suite 3l: the peek keeps its child transcript while the same child shows, starts another for a new child, and closes with a keyframe or no pane")
    func peekIdentityAndKeyframes() throws {
        let open = try Self.golden(Self.loadTranscriptGoldens(), "gui_subagent_peek.open_pane")
        var rust = MingaCoreSession()
        func delta(_ seq: UInt32, _ commands: [Data]) -> MingaFeedStatus {
            var frame = Self.beginFrameCmd(frameSeq: seq, baseFrameSeq: seq - 1, generation: 1)
            for command in commands { frame.append(command) }
            frame.append(Self.commitFrameCmd(frameSeq: seq, inputSeq: 0))
            defer { _ = rust.drainOutbound() }
            return rust.feedData(Self.packet4(frame))
        }
        /// The open-pane golden with its pane token `sa-1` swapped for the same-length `sa-9`.
        var otherChild = open.payload
        if let range = otherChild.range(of: Data("\u{0}\u{4}sa-1".utf8), options: [], in: otherChild.index(otherChild.startIndex, offsetBy: 60)..<otherChild.endIndex) {
            otherChild.replaceSubrange(range, with: Data("\u{0}\u{4}sa-9".utf8))
        }

        let before = rust.chromeSnapshot()
        #expect(before.subagentPeek == nil && before.hasSameSubagentPeek(as: nil))
        #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([open.payload, Self.transcriptCmd(OP_GUI_SUBAGENT_PEEK_TRANSCRIPT, epoch: 9, [1, 2])]))).framesCommitted == 1)
        _ = rust.drainOutbound()
        let first = rust.conversationSnapshot()
        let firstChrome = rust.chromeSnapshot()
        #expect(!firstChrome.hasSameSubagentPeek(as: before) && firstChrome.hasSameSubagentPeek(as: firstChrome))
        #expect(first.transcript(.peek)?.messageCount == 2 && first.transcript(.main)?.seeded == false)

        // The same child sent again keeps its transcript, though the metadata is new.
        #expect(delta(2, [open.payload]).framesCommitted == 1)
        #expect(!rust.chromeSnapshot().hasSameSubagentPeek(as: firstChrome))
        #expect(rust.conversationSnapshot().hasSameTranscript(.peek, as: first))
        #expect(delta(3, [Self.transcriptCmd(OP_GUI_SUBAGENT_PEEK_TRANSCRIPT, epoch: 9, append: (0, 2), [3])]).framesCommitted == 1)
        #expect(rust.conversationSnapshot().transcript(.peek)?.messageCount == 3)

        // Another child starts unseeded, so an append to it does not fit.
        try #require(otherChild != open.payload)
        #expect(delta(4, [otherChild]).framesCommitted == 1)
        let other = rust.conversationSnapshot()
        #expect(other.peekToken == Array("sa-9".utf8))
        #expect(Self.shape(other.transcript(.peek)) == "seeded=false epoch=0 truncated=false count=0")
        let refused = delta(5, [Self.transcriptCmd(OP_GUI_SUBAGENT_PEEK_TRANSCRIPT, epoch: 9, append: (0, 0), [4])])
        #expect(refused.framesCommitted == 0 && refused.framesRejected == 1)

        // A keyframe closes the peek and its transcript.
        #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([], seq: 5))).framesCommitted == 1)
        _ = rust.drainOutbound()
        #expect(rust.chromeSnapshot().subagentPeek == nil && rust.conversationSnapshot().transcript(.peek) == nil)
        #expect(first.transcript(.peek)?.messageCount == 2, "an earlier snapshot keeps its peek")
    }

    // MARK: - Suite 3m: editor panes

    private static func editorPaneKeyframe(frameSeq: UInt32, rows: [String]) -> Data {
        var frame = beginFrameCmd(frameSeq: frameSeq, baseFrameSeq: 0, generation: 1)
        frame.append(fullThemeCmd())
        frame.append(windowContentCmd(
            windowID: 1, resident: false,
            rows: rows.enumerated().map { (rowID: UInt64($0.offset + 1), bufLine: UInt32($0.offset), text: $0.element) }
        ))
        frame.append(guiGutterCmd(windowID: 1, cursorLine: 1, lineNumberStyle: 1, resident: nil))
        frame.append(guiIndentGuidesCmd(windowID: 1))
        var presentation = Data([OP_GUI_TEXT_PRESENTATION])
        appendU16(&presentation, 1)
        appendU64(&presentation, 42)
        frame.append(presentation)
        // Split separators: bg, one vertical and one horizontal line.
        var separators = Data([OP_GUI_SPLIT_SEPARATORS, 0x22, 0x22, 0x22, 1])
        for value: UInt16 in [40, 0, 20] { appendU16(&separators, value) }
        separators.append(1)
        for value: UInt16 in [10, 0, 40] { appendU16(&separators, value) }
        frame.append(separators)
        frame.append(Data([OP_SET_CURSOR_SHAPE, 1]))
        var gutterSeparator = Data([OP_GUI_GUTTER_SEP])
        appendU16(&gutterSeparator, 6)
        gutterSeparator.append(contentsOf: [0x12, 0x34, 0x56])
        frame.append(gutterSeparator)
        var target = Data([OP_PRESENTATION_TARGET])
        appendU64(&target, 5)
        appendU16(&target, 1)
        appendU32(&target, 2)
        target.append(1)
        frame.append(target)
        frame.append(commitFrameCmd(frameSeq: frameSeq, inputSeq: 0))
        return frame
    }

    @Test("Suite 3m: the editor snapshot holds each pane's rows, gutter, guides, text presentation and the editor-wide settings the core committed, and never changes under later frames")
    func editorSnapshotHoldsTheCommittedPanes() throws {
        var rust = MingaCoreSession()
        #expect(rust.editorSnapshot().windowIDs.isEmpty)
        #expect(rust.editorSnapshot().editorChrome.cursorShape == nil)

        #expect(rust.feedData(Self.packet4(Self.editorPaneKeyframe(frameSeq: 1, rows: ["one", "two", "three"]))).framesCommitted == 1)
        let first = rust.editorSnapshot()
        #expect(first.windowIDs == [1])
        #expect(first.activeWindowID == 1)
        let window = try #require(first.window(id: 1))
        #expect(window.rowCount == 3 && window.storeMode == 0 && window.cursorVisible)
        #expect(window == first.window(id: 1))
        #expect(first.window(id: 2) == nil)

        // Rows are the session's, in place.
        for index in 0..<window.rowCount {
            let fromSnapshot = first.withRow(windowID: 1, index: index) { view, bytes in "\(view.rowID) \(String(decoding: bytes, as: UTF8.self))" }
            let fromSession = rust.withWindowRow(windowID: 1, rowIndex: index) { view, bytes in "\(view.rowID) \(String(decoding: bytes, as: UTF8.self))" }
            #expect(fromSnapshot != nil && fromSnapshot == fromSession)
        }
        #expect(first.withRow(windowID: 1, index: 3) { _, _ in true } == nil)
        #expect(first.row(windowID: 1, rowID: 2)?.bufLine == 1)

        let geometry = try #require(first.geometry(windowID: 1))
        #expect(geometry.viewportRows == 24 && geometry.lineNumberWidth == 4 && geometry.hitRegions.isEmpty)

        let gutter = try #require(first.gutter(windowID: 1))
        #expect(gutter.isActive && gutter.cursorLine == 1 && gutter.lineNumberStyle == 1 && gutter.resident == nil)
        #expect(gutter.overviewMarkCount == 0 && gutter.reviewMarkCount == 0 && gutter.cursorDiagnostic == nil)
        #expect(first.overviewMarks(windowID: 1).isEmpty && first.reviewMarks(windowID: 1).isEmpty)
        let guides = try #require(first.indentGuides(windowID: 1))
        #expect(guides.tabWidth == 2 && guides.activeGuideCol == 2 && guides.guideCols == [2] && guides.indentLevels == nil)
        #expect(first.paneChrome(windowID: 1)?.presentationID == 42)

        let editor = first.editorChrome
        #expect(editor.cursorShape == 1)
        #expect(editor.gutterSeparator?.col == 6 && editor.gutterSeparator?.rgb == 0x123456)
        let separators = try #require(editor.splitSeparators)
        #expect(separators.rgb == 0x222222)
        #expect(separators.verticals.map { [$0.col, $0.startRow, $0.endRow] } == [[40, 0, 20]])
        #expect(separators.horizontals.map { [$0.row, $0.col, $0.width] } == [[10, 0, 40]])
        let target = try #require(editor.presentationTarget)
        #expect(target.token == 5 && target.windowID == 1 && target.revision == 2 && target.focusRequired)

        // A later keyframe replaces the session's panes; the snapshot taken before it still reads its own frame.
        #expect(rust.feedData(Self.packet4(Self.editorPaneKeyframe(frameSeq: 2, rows: ["uno"]))).framesCommitted == 1)
        var delta = Self.beginFrameCmd(frameSeq: 3, baseFrameSeq: 2, generation: 1)
        delta.append(Self.commitFrameCmd(frameSeq: 3, inputSeq: 0))
        #expect(rust.feedData(Self.packet4(delta)).framesCommitted == 1)
        #expect(first.window(id: 1)?.rowCount == 3)
        #expect(first.withRow(windowID: 1, index: 0) { _, bytes in String(decoding: bytes, as: UTF8.self) } == "one")
        #expect(first.editorChrome.presentationTarget != nil)

        let later = rust.editorSnapshot()
        #expect(later.window(id: 1)?.rowCount == 1)
        #expect(later.withRow(windowID: 1, index: 0) { _, bytes in String(decoding: bytes, as: UTF8.self) } == "uno")
        // A presentation target names only its own frame; the cursor shape and the separators stay.
        #expect(later.editorChrome.presentationTarget == nil)
        #expect(later.editorChrome.cursorShape == 1 && later.editorChrome.gutterSeparator != nil)
    }

    /// `command` (opcode, u32 length, section count, sections) with `sections` appended.
    private static func appendingWindowSections(_ command: Data, _ sections: [(UInt8, Data)]) -> Data {
        var payload = Data(command.dropFirst(5))
        payload[payload.startIndex] += UInt8(sections.count)
        for (id, body) in sections {
            payload.append(id)
            appendU32(&payload, UInt32(body.count))
            payload.append(body)
        }
        return len32Command(command[command.startIndex], payload)
    }

    /// `command` (opcode, section count, sections with u16 lengths) with `sections` appended.
    private static func appendingGutterSections(_ command: Data, _ sections: [(UInt8, Data)]) -> Data {
        var out = command
        out[out.startIndex + 1] += UInt8(sections.count)
        for (id, body) in sections {
            out.append(id)
            appendU16(&out, UInt16(body.count))
            out.append(body)
        }
        return out
    }

    private static func taskCursorBytes(rowID: UInt64, title: String) -> Data {
        var out = Data()
        appendU64(&out, rowID)
        appendU32(&out, 1)
        appendU32(&out, 3)
        appendString16(&out, title)
        appendString16(&out, "task")
        appendString16(&out, "Minga")
        return out
    }

    /// A keyframe whose window carries an accessibility section and task cursors, whose gutter carries a cursor diagnostic, a diagnostic overview with marks and review marks, and the editor-wide cursor shape, gutter separator and presentation target.
    private static func decoratedEditorKeyframe(frameSeq: UInt32) -> Data {
        var accessibility = Data()
        appendU64(&accessibility, 9) // generation
        appendU16(&accessibility, 1) // cursor row
        appendU32(&accessibility, 2) // cursor UTF-16
        appendU16(&accessibility, 1) // one range
        appendU16(&accessibility, 1)
        appendU32(&accessibility, 0)
        appendU32(&accessibility, 3)
        appendString16(&accessibility, "main.rs, editor")
        var extra = Data()
        appendU16(&extra, 1)
        extra.append(taskCursorBytes(rowID: 3, title: "second"))
        let window = appendingWindowSections(
            windowContentCmd(windowID: 1, resident: false, rows: [(1, 0, "one"), (2, 1, "two"), (3, 2, "three")]),
            [(0x0C, accessibility), (0x11, taskCursorBytes(rowID: 2, title: "first")), (0x12, extra)]
        )

        var diagnostic = Data()
        appendString16(&diagnostic, "unused variable")
        var overview = Data()
        appendU64(&overview, 7)
        overview.append(0) // replace
        var overviewMarks = Data()
        appendU16(&overviewMarks, 2)
        appendU32(&overviewMarks, 0)
        overviewMarks.append(0)
        appendU32(&overviewMarks, 2)
        overviewMarks.append(1)
        var reviewMarks = Data()
        appendU16(&reviewMarks, 2)
        appendU64(&reviewMarks, 3)
        reviewMarks.append(2)
        appendU64(&reviewMarks, 1)
        reviewMarks.append(2)
        let gutter = appendingGutterSections(
            guiGutterCmd(windowID: 1, cursorLine: 1, resident: nil),
            [(0x09, diagnostic), (0x0A, overview), (0x0B, overviewMarks), (0x0C, reviewMarks)]
        )

        var frame = beginFrameCmd(frameSeq: frameSeq, baseFrameSeq: 0, generation: 1)
        frame.append(fullThemeCmd())
        frame.append(window)
        frame.append(gutter)
        frame.append(Data([OP_SET_CURSOR_SHAPE, 1]))
        var gutterSeparator = Data([OP_GUI_GUTTER_SEP])
        appendU16(&gutterSeparator, 6)
        gutterSeparator.append(contentsOf: [0x12, 0x34, 0x56])
        frame.append(gutterSeparator)
        var target = Data([OP_PRESENTATION_TARGET])
        appendU64(&target, 5)
        appendU16(&target, 1)
        appendU32(&target, 2)
        target.append(1)
        frame.append(target)
        frame.append(commitFrameCmd(frameSeq: frameSeq, inputSeq: 0))
        return frame
    }

    @Test("Suite 3m: accessibility, task cursors, gutter marks and cursor diagnostic, cursor shape, gutter separator and presentation target read from the editor snapshot as Swift decodes them, frame by frame")
    func editorSnapshotFactsMatchSwiftDecoding() throws {
        var swift = SwiftReferenceState()
        var rust = MingaCoreSession()
        var plainKeyframe = Self.beginFrameCmd(frameSeq: 3, baseFrameSeq: 0, generation: 1)
        plainKeyframe.append(Self.fullThemeCmd())
        plainKeyframe.append(Self.windowContentCmd(windowID: 1, resident: false, rows: [(1, 0, "one")]))
        plainKeyframe.append(Self.commitFrameCmd(frameSeq: 3, inputSeq: 0))
        var emptyDelta = Self.beginFrameCmd(frameSeq: 2, baseFrameSeq: 1, generation: 1)
        emptyDelta.append(Self.commitFrameCmd(frameSeq: 2, inputSeq: 0))
        // The decorated keyframe, a delta that sends nothing (the target goes, the rest stays), and a keyframe without any of it (the separator goes, the cursor shape stays).
        for (step, frame) in [Self.decoratedEditorKeyframe(frameSeq: 1), emptyDelta, plainKeyframe].enumerated() {
            let swiftCommitted = swift.applyFramedPacket(frame)
            let rustStatus = rust.feedData(Self.packet4(frame))
            #expect(swiftCommitted, "step \(step): Swift commits")
            #expect(rustStatus.framesCommitted == 1, "step \(step): core commits")
            try Self.assertDifferentialParity(swift: swift, rust: rust, context: "decorated#\(step)")
            let snapshot = rust.editorSnapshot()
            if step == 0 {
                // The comparison above is not vacuous: every fact is present.
                let pane = try #require(snapshot.paneChrome(windowID: 1))
                #expect(pane.accessibility?.label == "main.rs, editor" && pane.accessibility?.ranges.count == 1)
                #expect(pane.accessibleCursor?.utf16 == 2 && pane.taskCursors.map(\.title) == ["first", "second"])
                let gutter = try #require(snapshot.gutter(windowID: 1))
                #expect(gutter.cursorDiagnostic == "unused variable" && gutter.overviewRevision == 7)
                #expect(gutter.overviewMarkCount == 2 && snapshot.overviewMarks(windowID: 1).count == 2)
                #expect(gutter.reviewMarkCount == 2 && snapshot.reviewMarks(windowID: 1).map(\.rowID) == [3, 1])
                let editor = snapshot.editorChrome
                #expect(editor.cursorShape == 1 && editor.gutterSeparator?.col == 6 && editor.presentationTarget?.token == 5)
            }
        }
        #expect(rust.editorSnapshot().editorChrome.cursorShape == 1)
        #expect(rust.editorSnapshot().paneChrome(windowID: 1)?.accessibility == nil)
    }
}

// MARK: - Suite 3i: The install output drawer from the chrome snapshot

extension SwiftRustDifferentialTests {
    /// The BEAM's `gui_install_output_drawer` golden fixtures, with the values the BEAM gave its encoder.
    private static func loadInstallOutputGoldens() throws -> [OverlayGolden] {
        let url = repoRoot().appendingPathComponent("test/fixtures/protocol_golden/beam_to_frontend.json")
        let fixtures = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        return fixtures.compactMap { fixture in
            guard fixture["message"] as? String == "gui_install_output_drawer",
                  let name = fixture["name"] as? String,
                  let payload = (fixture["payload"] as? String).flatMap({ Data(base64Encoded: $0) }),
                  let expected = fixture["expected"] as? [String: Any] else { return nil }
            return OverlayGolden(name: name, message: "gui_install_output_drawer", payload: payload, expected: expected)
        }
    }

    /// A `gui_install_output_drawer` for `offer`. `lines` are ids, each with the text `line <id>` unless `text` gives the bytes.
    private static func installOutputCmd(
        offer: UInt64 = 7, focused: UInt8 = 1, stage: UInt8 = 3, hints: [(UInt8, String, String)] = [(0, "q", "close")],
        follow: UInt8 = 1, selectedID: UInt32 = 0, markedID: UInt32 = 0, replace: UInt8, firstRetained: UInt32 = 1,
        lines: [UInt32] = [], text: [UInt32: [UInt8]] = [:]
    ) -> Data {
        var body = Data()
        appendU64(&body, offer)
        body.append(focused)
        appendString16(&body, offer == 0 ? "" : "minga_org")
        body.append(stage)
        appendString16(&body, offer == 0 ? "" : "Compiling")
        appendString16(&body, offer == 0 ? "" : "install output")
        body.append(UInt8(hints.count))
        for (action, key, label) in hints {
            body.append(action)
            appendString8(&body, key)
            appendString16(&body, label)
        }
        body.append(follow)
        appendU32(&body, selectedID)
        appendU32(&body, markedID)
        body.append(replace)
        appendU32(&body, firstRetained)
        appendU32(&body, UInt32(lines.count))
        for id in lines {
            let bytes = text[id] ?? Array("line \(id)".utf8)
            appendU32(&body, id)
            appendU16(&body, UInt16(bytes.count))
            body.append(contentsOf: bytes)
        }
        return len32Command(OP_GUI_INSTALL_OUTPUT_DRAWER, body)
    }

    private static func expectInstallOutputHeader(_ snapshot: MingaChromeSnapshot, _ expected: [String: Any], _ label: String) {
        guard number(expected["Offer"]) != 0 else {
            #expect(snapshot.installOutputDrawer == nil && snapshot.installOutputDrawerLines.isEmpty, "\(label): hidden"); return
        }
        guard let drawer = snapshot.installOutputDrawer else { Issue.record("\(label): drawer missing"); return }
        #expect([drawer.offer, drawer.focused ? 1 : 0, UInt64(drawer.stage), drawer.follow ? 1 : 0, UInt64(drawer.selectedID), UInt64(drawer.markedID), UInt64(drawer.firstRetainedID)]
            == ["Offer", "Focused", "Stage", "Follow", "SelectedID", "MarkedID", "FirstRetainedID"].map { number(expected[$0]) }, "\(label) scalars")
        for (actual, key) in [(drawer.name, "Name"), (drawer.stageLabel, "StageLabel"), (drawer.caption, "Caption")] { expectText(actual, expected[key], "\(label) \(key)") }
        let hints = list(expected["Hints"])
        #expect(drawer.hints.count == hints.count, "\(label) hint count")
        for (hint, want) in zip(drawer.hints, hints) {
            #expect(UInt64(hint.action) == number(want["Action"]), "\(label) hint action")
            expectText(hint.key, want["Key"], "\(label) hint key")
            expectText(hint.label, want["Label"], "\(label) hint label")
        }
    }

    @Test("Suite 3i: the install output drawer comes from the snapshot as the BEAM encoded it, its lines appended to the ones the core holds")
    func installOutputGoldenParity() throws {
        let goldens = try Self.loadInstallOutputGoldens()
        #expect(goldens.count >= 15, "gui_install_output_drawer has golden fixtures")
        #expect(goldens.contains { Self.number($0.expected["ReplaceLines"]) == 0 } && goldens.contains { Self.list($0.expected["Lines"]).contains { $0["Text"] is [String: Any] } },
                "the goldens include appends and a line that is not UTF-8")
        for golden in goldens {
            let expected = golden.expected
            let lines = Self.list(expected["Lines"])
            let firstRetained = UInt32(Self.number(expected["FirstRetainedID"]))
            // An append continues the lines the frontend holds for the run, so a replacement of the same run holding the lines it continues comes first.
            var held: [UInt32] = []
            var commands: [Data] = []
            if Self.number(expected["ReplaceLines"]) == 0 {
                let next = lines.first.map { UInt32(Self.number($0["ID"])) } ?? firstRetained
                held = Array(firstRetained..<next)
                commands.append(Self.installOutputCmd(offer: Self.number(expected["Offer"]), stage: 0, hints: [], replace: 1, firstRetained: firstRetained, lines: held))
            }
            commands.append(golden.payload)
            var rust = MingaCoreSession()
            let status = rust.feedData(Self.packet4(Self.overlayKeyframe(commands)))
            #expect(status.ok && status.framesCommitted == 1, "\(golden.name): commits")
            let snapshot = rust.chromeSnapshot()
            Self.expectInstallOutputHeader(snapshot, expected, golden.name)
            guard Self.number(expected["Offer"]) != 0 else { continue }
            #expect(rust.chromeSummary.isOpen(.installOutputDrawer), "\(golden.name): open")
            let shown = snapshot.installOutputDrawerLines
            #expect(shown.count == held.count + lines.count, "\(golden.name) line count")
            #expect(shown.indices.map(shown.id(at:)) == held + lines.map { UInt32(Self.number($0["ID"])) }, "\(golden.name) line ids")
            for (line, want) in zip(shown.suffix(lines.count), lines) {
                Self.expectDisplayText(line.text, want["Text"], "\(golden.name) line text")
            }
        }
    }

    @Test("Suite 3i: Swift steps over every install output drawer the BEAM encodes by its framing, landing on the next command")
    func installOutputGoldensStepOverExactly() throws {
        for golden in try Self.loadInstallOutputGoldens() {
            var data = golden.payload
            data.append(contentsOf: [OP_SET_CURSOR_SHAPE, CURSOR_BEAM])
            let (command, size) = try decodeCommand(data: data, offset: 0)
            #expect(command == nil && size == golden.payload.count, "\(golden.name): stepped over by its framing")
            let (next, nextSize) = try decodeCommand(data: data, offset: size)
            guard case .setCursorShape(.beam) = next else {
                Issue.record("\(golden.name): the sentinel after the command did not decode"); continue
            }
            #expect(nextSize == 2, "\(golden.name): sentinel size")
        }
    }

    @Test("Suite 3i: install output lines append and prune in wire order, keep their identity until a frame changes them, show text that is not UTF-8 with U+FFFD, and an append that does not continue them is refused")
    func installOutputIdentityAppendsAndRefusals() throws {
        var rust = MingaCoreSession()
        func delta(_ seq: UInt32, _ commands: [Data]) -> MingaFeedStatus {
            var frame = Self.beginFrameCmd(frameSeq: seq, baseFrameSeq: seq - 1, generation: 1)
            for command in commands { frame.append(command) }
            frame.append(Self.commitFrameCmd(frameSeq: seq, inputSeq: 0))
            defer { _ = rust.drainOutbound() }
            return rust.feedData(Self.packet4(frame))
        }
        func ids(_ snapshot: MingaChromeSnapshot) -> [UInt32] { snapshot.installOutputDrawerLines.map(\.id) }

        let empty = rust.chromeSnapshot()
        #expect(empty.installOutputDrawer == nil && empty.installOutputDrawerLines.isEmpty && empty.hasSameInstallOutputDrawer(as: nil))
        #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([
            Self.installOutputCmd(replace: 1, lines: [1, 2], text: [2: [0x63, 0x61, 0x66, 0xC3, 0x28]]),
        ]))).framesCommitted == 1)
        _ = rust.drainOutbound()
        let first = rust.chromeSnapshot()
        #expect(ids(first) == [1, 2] && first.installOutputDrawerLines[1].text == "caf\u{FFFD}(")
        #expect(first.installOutputDrawer?.hints.map { "\($0.action) \($0.key) \($0.label)" } == ["0 q close"])

        // A frame that does not send the drawer keeps it; a header update keeps the very lines.
        #expect(delta(2, []).framesCommitted == 1)
        let retained = rust.chromeSnapshot()
        #expect(retained.hasSameInstallOutputDrawer(as: first) && retained.hasSameInstallOutputDrawerLines(as: first))
        #expect(delta(3, [Self.installOutputCmd(follow: 0, selectedID: 2, replace: 0)]).framesCommitted == 1)
        let selected = rust.chromeSnapshot()
        #expect(!selected.hasSameInstallOutputDrawer(as: retained) && selected.hasSameInstallOutputDrawerLines(as: retained))
        #expect(selected.installOutputDrawer?.selectedID == 2 && selected.installOutputDrawer?.follow == false)

        // Appends and a prune apply in wire order within one frame.
        #expect(delta(4, [Self.installOutputCmd(replace: 0, lines: [3]), Self.installOutputCmd(replace: 0, firstRetained: 3, lines: [4, 5])]).framesCommitted == 1)
        let appended = rust.chromeSnapshot()
        #expect(!appended.hasSameInstallOutputDrawerLines(as: selected) && ids(appended) == [3, 4, 5])

        // An append with a gap, one that repeats a line, or one for another run is malformed (docs/GUI_PROTOCOL.md 0xBA), and the core refuses the frame and changes nothing.
        for (label, bad) in [
            ("a gap", Self.installOutputCmd(replace: 0, lines: [7])),
            ("a repeated line", Self.installOutputCmd(replace: 0, lines: [5])),
            ("another run", Self.installOutputCmd(offer: 8, replace: 0, lines: [6])),
        ] {
            let status = delta(5, [bad])
            #expect(status.framesCommitted == 0 && status.framesRejected == 1, "\(label): refused")
            #expect(rust.chromeSnapshot().hasSameInstallOutputDrawer(as: appended), "\(label): unchanged")
        }

        // A retry is a new run that replaces the lines; offer 0 hides the drawer and holds nothing.
        #expect(delta(5, [Self.installOutputCmd(offer: 8, stage: 1, replace: 1, lines: [1])]).framesCommitted == 1)
        let retried = rust.chromeSnapshot()
        #expect(retried.installOutputDrawer?.offer == 8 && ids(retried) == [1] && !retried.hasSameInstallOutputDrawerLines(as: appended))
        #expect(delta(6, [Self.installOutputCmd(offer: 0, focused: 0, stage: 0, hints: [], follow: 0, replace: 1, firstRetained: 0)]).framesCommitted == 1)
        #expect(rust.chromeSnapshot().installOutputDrawer == nil && !rust.chromeSummary.isOpen(.installOutputDrawer))

        // A keyframe that does not send the drawer leaves none; earlier snapshots keep what they held.
        #expect(delta(7, [Self.installOutputCmd(replace: 1, lines: [1])]).framesCommitted == 1)
        #expect(rust.feedData(Self.packet4(Self.overlayKeyframe([], seq: 8))).framesCommitted == 1)
        #expect(rust.chromeSnapshot().installOutputDrawer == nil)
        rust = MingaCoreSession()
        #expect(ids(first) == [1, 2] && ids(appended) == [3, 4, 5])
    }
}
