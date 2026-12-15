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

    private struct CorpusExpect: Decodable {
        let storeRejected: Bool?
        let storePresent: Bool?

        enum CodingKeys: String, CodingKey {
            case storeRejected = "store_rejected"
            case storePresent = "store_present"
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

    private static func len16Command(_ opcode: UInt8, _ body: Data) -> Data {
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

    private static func beginFrameCmd(frameSeq: UInt32, baseFrameSeq: UInt32, generation: UInt32) -> Data {
        var out = Data([OP_BEGIN_FRAME])
        appendU32(&out, frameSeq)
        appendU32(&out, baseFrameSeq)
        appendU32(&out, generation)
        return out
    }

    private static func commitFrameCmd(frameSeq: UInt32, inputSeq: UInt32) -> Data {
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

    private static let prebuiltFullThemeCmd: Data = {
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
        let count = UInt32(content.rowStore.count)
        appendU32(&body, count)
        let firstID = content.rowStore.row(at: 0)?.rowId ?? 0
        let lastID = count > 0 ? (content.rowStore.row(at: Int(count) - 1)?.rowId ?? 0) : 0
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
        includeRemovedSectionWhenEmpty: Bool = false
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
    }

    private struct SwiftReferenceState {
        var generation: UInt32 = 0
        var frameSeq: UInt32 = 0
        var hasCommitted = false
        var lastInputSeq: UInt32 = 0
        var themeSlots: [UInt8: UInt32] = [:]
        var windowBg: UInt32?
        var registeredFontIDs: Set<UInt8> = [0]
        var windows: [UInt16: GUIWindowContent] = [:]
        var windowChrome: [UInt16: SwiftWindowChromeState] = [:]
        var focusOwner: Wire.FocusOwner?
        var cursorAnimationEnabled: Bool?
        var lineSpacingX100: UInt16 = 100
        var needsYouCount: UInt16 = 0
        var openSurfacesMask: UInt32 = 0
        var extensionOverlayOpen = false
        var extensionPanelOpen = false
        var committedSubagentPeekOpen = false
        var committedTaskReview: (windowID: UInt16, generation: UInt64)?

        mutating func applyOutOfBand(data: Data) throws {
            let decoded = try decodeFrame(from: data)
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

        @discardableResult
        mutating func applyFramedPacket(_ data: Data) -> Bool {
            let decoded: DecodedFrame
            do {
                decoded = try decodeFrame(from: data)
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

            // Stage candidate state atomically.
            var nextTheme = themeSlots
            var sawTheme = false
            var nextWindowBg = windowBg
            var nextFontIDs = registeredFontIDs
            var nextWindows = isKeyframe ? [:] : windows
            var nextWinChrome = isKeyframe ? [:] : windowChrome
            var nextFocus = isKeyframe ? nil : focusOwner
            var nextCursorAnim = cursorAnimationEnabled
            var nextLineSpacing = lineSpacingX100
            var nextNeedsYou = isKeyframe ? UInt16(0) : needsYouCount
            var nextMask = isKeyframe ? UInt32(0) : openSurfacesMask
            var nextExtOverlay = isKeyframe ? false : extensionOverlayOpen
            var nextExtPanel = isKeyframe ? false : extensionPanelOpen
            var nextPeekOpen = isKeyframe ? false : committedSubagentPeekOpen
            var nextTaskReview = isKeyframe ? nil : committedTaskReview
            var touchedWindows = Set<UInt16>()
            var referencedWindows = Set<UInt16>()
            var guttersSeen = Set<UInt16>()

            for item in decoded.commands.dropFirst().dropLast() {
                switch item.command {
                case .beginFrame, .commitFrame:
                    return false
                case .guiTheme(let slots):
                    sawTheme = true
                    nextTheme.removeAll(keepingCapacity: true)
                    for slot in slots {
                        nextTheme[slot.slotId] = (UInt32(slot.r) << 16) | (UInt32(slot.g) << 8) | UInt32(slot.b)
                    }
                case .registerFont(let id, _):
                    nextFontIDs.insert(id)
                case .setWindowBg(let r, let g, let b):
                    nextWindowBg = (UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b)
                case .guiWindowContent(let content):
                    guard content.rowStore.validateInvariants() else { return false }
                    nextWindows[content.windowId] = content
                    touchedWindows.insert(content.windowId)
                    var wc = nextWinChrome[content.windowId] ?? SwiftWindowChromeState()
                    wc.presentationID = nextWinChrome[content.windowId]?.presentationID
                    nextWinChrome[content.windowId] = wc
                case .guiWindowOverlayDelta(let delta):
                    guard let existing = nextWindows[delta.windowId],
                          let updated = existing.applyingOverlayDelta(delta) else { return false }
                    nextWindows[delta.windowId] = updated
                    touchedWindows.insert(delta.windowId)
                case .guiWindowViewportDelta(let delta), .guiWindowRowsDelta(let delta):
                    guard let existing = nextWindows[delta.windowId],
                          case .success(let updated) = existing.applyingRowsDeltaChecked(delta) else { return false }
                    nextWindows[delta.windowId] = updated
                    touchedWindows.insert(delta.windowId)
                case .guiGutter(let update):
                    guard guttersSeen.insert(update.windowId).inserted else { return false }
                    referencedWindows.insert(update.windowId)
                    let baseGutter = isKeyframe ? nil : windowChrome[update.windowId]?.gutter
                    guard let resolved = update.resolved(reusing: baseGutter) else { return false }
                    if let id = resolved.entries.residentIdentity,
                       let overrides = resolved.entries.residentOverrides {
                        guard let stagedWin = nextWindows[update.windowId],
                              stagedWin.rowStore.mode.isResident,
                              stagedWin.contentEpoch == id.contentEpoch,
                              UInt32(stagedWin.rowStore.sourceLineCount) == id.lineCount else {
                            return false
                        }
                        for entry in overrides where entry.bufLine >= id.lineCount {
                            return false
                        }
                    }
                    var wc = nextWinChrome[update.windowId] ?? SwiftWindowChromeState()
                    wc.gutter = resolved
                    nextWinChrome[update.windowId] = wc
                case .guiIndentGuides(let guides):
                    referencedWindows.insert(guides.windowId)
                    var wc = nextWinChrome[guides.windowId] ?? SwiftWindowChromeState()
                    wc.hasIndentGuides = true
                    nextWinChrome[guides.windowId] = wc
                case .guiTextPresentation(let windowID, let presentationID):
                    referencedWindows.insert(windowID)
                    var wc = nextWinChrome[windowID] ?? SwiftWindowChromeState()
                    wc.presentationID = presentationID
                    nextWinChrome[windowID] = wc
                case .guiFocusOwner(let owner):
                    nextFocus = owner
                case .guiCursorAnimation(let enabled):
                    nextCursorAnim = enabled
                case .guiLineSpacing(let spacing):
                    nextLineSpacing = UInt16((spacing * 100.0).rounded())
                case .guiStatusBar(let bar):
                    nextNeedsYou = UInt16(bar.needsYouCount)
                case .guiExtensionOverlay(let entries):
                    nextExtOverlay = !entries.isEmpty
                    setSurface(&nextMask, .extension, open: nextExtOverlay || nextExtPanel)
                case .guiExtensionPanel(let panels):
                    nextExtPanel = !panels.isEmpty
                    setSurface(&nextMask, .extension, open: nextExtOverlay || nextExtPanel)
                case .guiWhichKey(let wk):
                    setSurface(&nextMask, .whichKey, open: wk.visible)
                case .guiMinibuffer(let visible, _, _, _, _, _, _, _, _, _):
                    setSurface(&nextMask, .minibuffer, open: visible)
                case .guiPicker(let visible, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _):
                    setSurface(&nextMask, .picker, open: visible)
                case .guiHoverPopup(let visible, _, _, _, _, _):
                    setSurface(&nextMask, .hover, open: visible)
                case .guiSignatureHelp(let visible, _, _, _, _, _):
                    setSurface(&nextMask, .signatureHelp, open: visible)
                case .guiFloatPopup(let visible, _, _, _, _):
                    setSurface(&nextMask, .floatPopup, open: visible)
                case .guiCompletion(let visible, _, _, _, _, _, _, _, _, _, _):
                    setSurface(&nextMask, .completion, open: visible)
                case .guiActMenu(let menu):
                    setSurface(&nextMask, .actMenu, open: menu != nil)
                case .guiNotifications(let list):
                    setSurface(&nextMask, .notifications, open: !list.isEmpty)
                case .guiEditTimeline(let visible, _, _, _, _):
                    setSurface(&nextMask, .editTimeline, open: visible)
                case .guiEmptyState(let visible, _, _, _):
                    setSurface(&nextMask, .emptyState, open: visible)
                case .guiFileTree(_, _, let treeState, _, _, _, _, _, _, _, _):
                    setSurface(&nextMask, .fileTree, open: treeState != 0)
                case .guiSidebars(_, _, let sidebars):
                    let open = sidebars.contains { $0.visible && $0.semanticKind != "file_tree" }
                    setSurface(&nextMask, .sidebar, open: open)
                case .guiDiagnosticsDrawer(let drawer):
                    setSurface(&nextMask, .diagnosticsDrawer, open: drawer.offer != 0)
                case .guiQuickfixDrawer(let drawer):
                    setSurface(&nextMask, .quickfixDrawer, open: drawer.offer != 0)
                case .guiOutputDrawer(let drawer):
                    setSurface(&nextMask, .outputDrawer, open: drawer.offer != 0)
                case .guiTasksDrawer(let drawer):
                    setSurface(&nextMask, .tasksDrawer, open: drawer.visible)
                case .guiAgentChat(let visible, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _):
                    setSurface(&nextMask, .agentChat, open: visible)
                case .guiAgentQueue(let queue):
                    setSurface(&nextMask, .agentQueue, open: queue != nil)
                case .guiAgentHelp(let visible, _):
                    setSurface(&nextMask, .agentHelp, open: visible)
                case .guiSubagentPeek(let peek):
                    nextPeekOpen = peek.pane != nil || !peek.steps.isEmpty
                    setSurface(&nextMask, .subagentPeek, open: nextPeekOpen)
                case .guiSubagentPeekTranscript:
                    guard nextPeekOpen else { return false }
                case .guiTaskReview(let review):
                    if review.generation == 0 {
                        nextTaskReview = nil
                        setSurface(&nextMask, .taskReview, open: false)
                    } else if review.replaceNodes {
                        nextTaskReview = (review.windowID, review.generation)
                        setSurface(&nextMask, .taskReview, open: true)
                    } else {
                        guard let prev = nextTaskReview,
                              prev.windowID == review.windowID,
                              prev.generation == review.generation,
                              review.nodes.isEmpty else {
                            return false
                        }
                        setSurface(&nextMask, .taskReview, open: true)
                    }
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
                guard let content = nextWindows[winID] else { continue }
                if content.rowStore.mode.isResident && !content.residentGeometryIsValid {
                    return false
                }
                for rowIndex in 0..<content.rowStore.count {
                    guard let row = content.rowStore.row(at: rowIndex) else { continue }
                    if row.spans.contains(where: { $0.fontId != 0 && !nextFontIDs.contains($0.fontId) }) {
                        return false
                    }
                }
            }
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
            focusOwner = nextFocus
            cursorAnimationEnabled = nextCursorAnim
            lineSpacingX100 = nextLineSpacing
            needsYouCount = nextNeedsYou
            openSurfacesMask = nextMask
            extensionOverlayOpen = nextExtOverlay
            extensionPanelOpen = nextExtPanel
            committedSubagentPeekOpen = nextPeekOpen
            committedTaskReview = nextTaskReview
            return true
        }

        func activeWindowID() -> UInt16? {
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
            if let withGeom = sortedIDs.first(where: { $0 != 65_534 && windows[$0]?.paneGeometry != nil }) {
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
        let swiftActiveID = swift.activeWindowID()

        for rustWin in rustWindows {
            let swiftWin = try #require(swift.windows[rustWin.windowID], "\(context): missing Swift window \(rustWin.windowID)")
            #expect(rustWin.active == (swiftActiveID == rustWin.windowID), "\(context): window \(rustWin.windowID) active")
            if let geom = rustWin.geometry, let swiftGeom = swiftWin.paneGeometry {
                #expect(geom.contentRect.row == swiftGeom.contentRect.row, "\(context): contentRow")
                #expect(geom.contentRect.col == swiftGeom.contentRect.col, "\(context): contentCol")
                #expect(geom.contentRect.height == swiftGeom.contentRect.height, "\(context): contentHeight")
                #expect(geom.contentRect.width == swiftGeom.contentRect.width, "\(context): contentWidth")
            } else {
                #expect((rustWin.geometry == nil) == (swiftWin.paneGeometry == nil), "\(context): geometry presence")
            }
            #expect(rustWin.rowCount == swiftWin.rowStore.count, "\(context): window \(rustWin.windowID) rowCount")

            for rowIndex in 0..<rustWin.rowCount {
                let swiftRow = try #require(swiftWin.rowStore.row(at: rowIndex), "\(context): Swift row \(rowIndex)")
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
                    #expect(rwc.hasAuthorship == (g.authorship != nil), "\(context): hasAuthorship")
                }
                #expect(rwc.hasIndentGuides == swc.hasIndentGuides, "\(context): hasIndentGuides")
                #expect(rwc.presentationID == swc.presentationID, "\(context): presentationID")
            }
        }

        // 4. Chrome summary
        let chrome = rust.chromeSummary
        if let sf = swift.focusOwner {
            let rf = try #require(chrome.focusOwner, "\(context): missing Rust focusOwner")
            #expect(rf.surface == sf.surface, "\(context): focus surface")
            #expect(rf.responder == sf.responder, "\(context): focus responder")
            #expect(rf.windowID == sf.windowID, "\(context): focus windowID")
            #expect(rf.generation == sf.generation, "\(context): focus generation")
        } else {
            #expect(chrome.focusOwner == nil, "\(context): unexpected Rust focusOwner")
        }
        #expect(chrome.openSurfacesMask == swift.openSurfacesMask, "\(context): openSurfacesMask")
        #expect(chrome.needsYouCount == swift.needsYouCount, "\(context): needsYouCount")
        #expect(chrome.lineSpacingX100 == swift.lineSpacingX100, "\(context): lineSpacingX100")
        #expect(chrome.cursorAnimationEnabled == swift.cursorAnimationEnabled, "\(context): cursorAnimationEnabled")
        #expect(chrome.lastInputSeq == swift.lastInputSeq, "\(context): lastInputSeq")
    }

    // MARK: - Suite 1: Full Conformance Corpus Differential Replay

    @Test("Suite 1: conformance corpus differential replay", arguments: ["focus", "recovery", "pixels", "store"])
    func fullConformanceCorpusDifferentialReplay(category: String) throws {
        let files = try Self.discoverCorpusFiles(category: category)
        #expect(!files.isEmpty)

        let decoder = JSONDecoder()
        var replayedSteps = 0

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

                    let swiftCommitted = swift.applyFramedPacket(payload)
                    let rustStatus = rust.feedData(Self.packet4(payload))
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
                           let decodedBare = try? decodeFrame(from: barePayload),
                           let contentCmd = decodedBare.commands.first?.command,
                           case .guiWindowContent(let content) = contentCmd,
                           content.rowStore.mode == .residentWrapped {
                            wrapped.append(Self.residentSemanticsHydrationCmd(for: content))
                        }
                        wrapped.append(Self.commitFrameCmd(frameSeq: nextSeq, inputSeq: 0))
                        payloadToSend = wrapped
                    }

                    let swiftCommitted = swift.applyFramedPacket(payloadToSend)
                    let rustStatus = rust.feedData(Self.packet4(payloadToSend))
                    #expect(rustStatus.ok, "\(stepLabel): stream framing ok")
                    #expect((rustStatus.framesCommitted == 1) == swiftCommitted, "\(stepLabel): commit agreement")

                    let expectsRefusal = (step.expect?.storeRejected == true) || (step.expect?.storePresent == false)
                    if !isFullFrame {
                        #expect(swiftCommitted == !expectsRefusal, "\(stepLabel): corpus expectation")
                    }

                    try Self.assertDifferentialParity(swift: swift, rust: rust, context: stepLabel)
                    replayedSteps += 1

                default:
                    continue
                }
            }
        }

        #expect(replayedSteps > 0)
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
    }

    // MARK: - Suite 3: Authorship Differential & Rejection Parity

    @Test("Suite 3: authorship snapshot, retain, patch, multi-strand resolution, and rejection parity")
    func authorshipDifferentialAndRejectionParity() throws {
        var swift = SwiftReferenceState()
        var rust = MingaCoreSession()

        let rows = (0..<12).map { (rowID: UInt64($0 + 1), bufLine: UInt32($0), text: "line \($0)") }
        let winCmd = Self.windowContentCmd(windowID: 1, contentEpoch: 9, resident: true, rows: rows)

        func assertAuthorshipLineParity(lines: ClosedRange<UInt32>, context: String) throws {
            let swiftAuth = swift.windowChrome[1]?.gutter?.authorship
            for line in lines {
                for pin in [false, true] {
                    for cont in [false, true] {
                        let sMark = swiftAuth?.region(at: line, pin: pin, continuation: cont)
                        let rStrand = rust.authorshipStrand(windowID: 1, line: line, pin: pin, continuation: cont)
                        if let sMark {
                            let r = try #require(rStrand, "\(context): expected Rust strand at line=\(line) pin=\(pin) cont=\(cont)")
                            #expect(r.role == sMark.region.role.rawValue, "\(context): role line=\(line)")
                            #expect(r.unit == sMark.region.unit, "\(context): unit line=\(line)")
                            #expect(r.firstLine == sMark.region.firstLine, "\(context): firstLine line=\(line)")
                            #expect(r.firstColumn == sMark.region.firstColumn, "\(context): firstColumn line=\(line)")
                            #expect(r.lastLine == sMark.region.lastLine, "\(context): lastLine line=\(line)")
                            #expect(r.isHead == sMark.head, "\(context): isHead line=\(line) pin=\(pin) cont=\(cont)")
                            #expect(r.sharedWithUser == sMark.shared, "\(context): shared line=\(line) pin=\(pin) cont=\(cont)")
                        } else {
                            #expect(rStrand == nil, "\(context): unexpected Rust strand at line=\(line) pin=\(pin) cont=\(cont)")
                        }
                    }
                }
            }
        }

        // Frame 1: Snapshot (kind=0) with overlapping multi-strand roles.
        let pendingRegion: (UInt8, UInt64, UInt32, UInt32, UInt32) = (0, 42, 2, 0, 5)
        let deletionRegion: (UInt8, UInt64, UInt32, UInt32, UInt32) = (1, 43, 4, 0, 4)
        let keptRegion: (UInt8, UInt64, UInt32, UInt32, UInt32) = (2, 0, 1, 0, 3)
        let youRegion: (UInt8, UInt64, UInt32, UInt32, UInt32) = (3, 0, 3, 2, 7)
        let sharedRegion: (UInt8, UInt64, UInt32, UInt32, UInt32) = (4, 0, 8, 0, 9)

        let snapFrame = Self.beginFrameCmd(frameSeq: 1, baseFrameSeq: 0, generation: 1)
            + Self.fullThemeCmd()
            + winCmd
            + Self.guiGutterCmd(
                windowID: 1,
                resident: (epoch: 9, lineCount: 12, retainOverrides: 0),
                authorshipHeader: (kind: 0, base: 0, revision: 10),
                addedRegions: [pendingRegion, deletionRegion, keptRegion, youRegion, sharedRegion]
            )
            + Self.commitFrameCmd(frameSeq: 1, inputSeq: 0)

        let snapOk = swift.applyFramedPacket(snapFrame)
        #expect(snapOk)
        let snapStatus = rust.feedData(Self.packet4(snapFrame))
        #expect(snapStatus.ok && snapStatus.framesCommitted == 1)
        try Self.assertDifferentialParity(swift: swift, rust: rust, context: "authorship snapshot")
        try assertAuthorshipLineParity(lines: 0...11, context: "authorship snapshot")

        // Frame 2: Retain (kind=1).
        let retainFrame = Self.beginFrameCmd(frameSeq: 2, baseFrameSeq: 1, generation: 1)
            + Self.guiGutterCmd(
                windowID: 1,
                resident: (epoch: 9, lineCount: 12, retainOverrides: 1),
                authorshipHeader: (kind: 1, base: 10, revision: 10)
            )
            + Self.commitFrameCmd(frameSeq: 2, inputSeq: 0)

        let retainOk = swift.applyFramedPacket(retainFrame)
        #expect(retainOk)
        let retainStatus = rust.feedData(Self.packet4(retainFrame))
        #expect(retainStatus.ok && retainStatus.framesCommitted == 1)
        try assertAuthorshipLineParity(lines: 0...11, context: "authorship retain")

        // Frame 3: Patch (kind=2) adding shared line 10 and removing keptRegion.
        let addedShared: (UInt8, UInt64, UInt32, UInt32, UInt32) = (4, 0, 10, 0, 10)
        let patchFrame = Self.beginFrameCmd(frameSeq: 3, baseFrameSeq: 2, generation: 1)
            + Self.guiGutterCmd(
                windowID: 1,
                resident: (epoch: 9, lineCount: 12, retainOverrides: 1),
                authorshipHeader: (kind: 2, base: 10, revision: 11),
                addedRegions: [addedShared],
                removedRegions: [keptRegion]
            )
            + Self.commitFrameCmd(frameSeq: 3, inputSeq: 0)

        let patchOk = swift.applyFramedPacket(patchFrame)
        #expect(patchOk)
        let patchStatus = rust.feedData(Self.packet4(patchFrame))
        #expect(patchStatus.ok && patchStatus.framesCommitted == 1)
        try assertAuthorshipLineParity(lines: 0...11, context: "authorship patch")

        // Mutual rejection cases: malformed headers and malformed regions.
        let invalidGutters: [(label: String, gutter: Data)] = [
            ("unknown authorship kind=9", Self.guiGutterCmd(
                windowID: 1,
                resident: (epoch: 9, lineCount: 12, retainOverrides: 1),
                authorshipHeader: (kind: 9, base: 11, revision: 12)
            )),
            ("snapshot with nonzero base", Self.guiGutterCmd(
                windowID: 1,
                resident: (epoch: 9, lineCount: 12, retainOverrides: 1),
                authorshipHeader: (kind: 0, base: 1, revision: 12)
            )),
            ("snapshot with zero revision", Self.guiGutterCmd(
                windowID: 1,
                resident: (epoch: 9, lineCount: 12, retainOverrides: 1),
                authorshipHeader: (kind: 0, base: 0, revision: 0)
            )),
            ("retain with revision != base", Self.guiGutterCmd(
                windowID: 1,
                resident: (epoch: 9, lineCount: 12, retainOverrides: 1),
                authorshipHeader: (kind: 1, base: 11, revision: 12)
            )),
            ("patch with revision <= base", Self.guiGutterCmd(
                windowID: 1,
                resident: (epoch: 9, lineCount: 12, retainOverrides: 1),
                authorshipHeader: (kind: 2, base: 11, revision: 11)
            )),
            ("region first > last", Self.guiGutterCmd(
                windowID: 1,
                resident: (epoch: 9, lineCount: 12, retainOverrides: 1),
                authorshipHeader: (kind: 2, base: 11, revision: 12),
                addedRegions: [(0, 99, 6, 0, 4)]
            )),
            ("deletion first != last", Self.guiGutterCmd(
                windowID: 1,
                resident: (epoch: 9, lineCount: 12, retainOverrides: 1),
                authorshipHeader: (kind: 2, base: 11, revision: 12),
                addedRegions: [(1, 99, 4, 0, 5)]
            )),
            ("non-pending with nonzero unit", Self.guiGutterCmd(
                windowID: 1,
                resident: (epoch: 9, lineCount: 12, retainOverrides: 1),
                authorshipHeader: (kind: 2, base: 11, revision: 12),
                addedRegions: [(2, 99, 1, 0, 1)]
            )),
            ("pending with unit 0", Self.guiGutterCmd(
                windowID: 1,
                resident: (epoch: 9, lineCount: 12, retainOverrides: 1),
                authorshipHeader: (kind: 2, base: 11, revision: 12),
                addedRegions: [(0, 0, 1, 0, 1)]
            )),
        ]

        var nextSeq: UInt32 = 4
        for (label, badGutter) in invalidGutters {
            let badFrame = Self.beginFrameCmd(frameSeq: nextSeq, baseFrameSeq: 3, generation: 1)
                + badGutter
                + Self.commitFrameCmd(frameSeq: nextSeq, inputSeq: 0)
            nextSeq += 1

            let badOk = swift.applyFramedPacket(badFrame)
            #expect(!badOk, "\(label): Swift must reject")
            let rustStatus = rust.feedData(Self.packet4(badFrame))
            #expect(rustStatus.ok, "\(label): stream framing stays ok")
            #expect(rustStatus.framesCommitted == 0, "\(label): Rust must not commit")
            #expect(rustStatus.framesRejected == 1, "\(label): Rust must reject")
            let currentRev = rust.revision
            #expect(currentRev == 3, "\(label): Rust revision must remain unchanged")
            _ = rust.drainOutbound()
        }
        try assertAuthorshipLineParity(lines: 0...11, context: "post-rejection stability")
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

        // QuitHandshake state machine parity across all four outcomes + stale filtering.
        let maybeReq1 = rust.beginQuit()
        let req1 = try #require(maybeReq1)
        #expect(req1 == 1)
        let dup1 = rust.beginQuit()
        #expect(dup1 == nil) // duplicate join
        let proc0 = rust.isQuitProceeding
        #expect(!proc0)

        // Stale mismatched requestID must decode in Swift but be ignored by Rust state & effect queue.
        let staleProceed = Self.quitResponseCmd(requestID: 99, outcome: 1, dirtyCount: 0, bufferName: "", detail: "")
        var swiftStale: [RenderCommand] = []
        try decodeCommands(from: staleProceed) { swiftStale.append($0) }
        guard case .applicationQuitResponse(let sStale) = swiftStale.first else {
            Issue.record("expected applicationQuitResponse"); return
        }
        #expect(sStale.requestID == 99 && sStale.outcome == .proceeding)
        let staleFeed = rust.feedData(Self.packet4(staleProceed))
        #expect(staleFeed.ok)
        let proc1 = rust.isQuitProceeding
        #expect(!proc1)
        let staleEffects = rust.drainEffects()
        #expect(staleEffects.isEmpty)

        // Cancelled (outcome=2) resets state so next beginQuit allocates requestID 2.
        let cancelResp = Self.quitResponseCmd(requestID: req1, outcome: 2, dirtyCount: 1, bufferName: "a.ex", detail: "")
        let cancelFeed = rust.feedData(Self.packet4(cancelResp))
        #expect(cancelFeed.ok)
        let proc2 = rust.isQuitProceeding
        #expect(!proc2)
        let maybeReq2 = rust.beginQuit()
        let req2 = try #require(maybeReq2)
        #expect(req2 == 2)

        // SaveFailed (outcome=3) resets state so next beginQuit allocates requestID 3.
        let saveFailedResp = Self.quitResponseCmd(requestID: req2, outcome: 3, dirtyCount: 1, bufferName: "b.ex", detail: "EACCES")
        let saveFeed = rust.feedData(Self.packet4(saveFailedResp))
        #expect(saveFeed.ok)
        let proc3 = rust.isQuitProceeding
        #expect(!proc3)
        let maybeReq3 = rust.beginQuit()
        let req3 = try #require(maybeReq3)
        #expect(req3 == 3)

        // NeedsDecision (0) -> still active (duplicate beginQuit == nil), then Proceeding (1) -> isQuitProceeding.
        let needsDecisionResp = Self.quitResponseCmd(requestID: req3, outcome: 0, dirtyCount: 2, bufferName: "c.ex", detail: "")
        let proceedingResp = Self.quitResponseCmd(requestID: req3, outcome: 1, dirtyCount: 0, bufferName: "", detail: "")
        for packet in [needsDecisionResp, proceedingResp] {
            var swiftCmds: [RenderCommand] = []
            try decodeCommands(from: packet) { swiftCmds.append($0) }
            guard case .applicationQuitResponse(let resp) = swiftCmds.first else {
                Issue.record("expected quit response"); return
            }
            let feedStatus = rust.feedData(Self.packet4(packet))
            #expect(feedStatus.ok)
            if resp.outcome == .needsDecision {
                let proc = rust.isQuitProceeding
                let dup = rust.beginQuit()
                #expect(!proc)
                #expect(dup == nil)
            } else if resp.outcome == .proceeding {
                let proc = rust.isQuitProceeding
                #expect(proc)
            }
        }

        let quitEffects = rust.drainEffects()
        #expect(quitEffects == [
            .quitResponse(requestID: 1, outcome: 2, dirtyCount: 1, bufferName: "a.ex", detail: ""),
            .quitResponse(requestID: 2, outcome: 3, dirtyCount: 1, bufferName: "b.ex", detail: "EACCES"),
            .quitResponse(requestID: 3, outcome: 0, dirtyCount: 2, bufferName: "c.ex", detail: ""),
            .quitResponse(requestID: 3, outcome: 1, dirtyCount: 0, bufferName: "", detail: ""),
        ])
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

        // 5. guiAction (0x07) against golden fixtures and MingaProtocol action codes.
        let togglePanel = try #require(MingaOutboundEncoder.encodeGuiAction(.togglePanel(panel: 2)))
        #expect(togglePanel[4] == OP_GUI_ACTION && togglePanel[5] == GUI_ACTION_TOGGLE_PANEL)

        let openFile = try #require(MingaOutboundEncoder.encodeGuiAction(.openFile(path: "lib/foo.ex")))
        #expect(openFile[4] == OP_GUI_ACTION && openFile[5] == GUI_ACTION_OPEN_FILE)

        let execCmd = try #require(MingaOutboundEncoder.encodeGuiAction(.executeCommand(name: "buffer_next")))
        #expect(execCmd[4] == OP_GUI_ACTION && execCmd[5] == GUI_ACTION_EXECUTE_COMMAND)

        let scrollToLine = try #require(MingaOutboundEncoder.encodeGuiAction(.scrollToLine(windowID: 1, generation: 2, line: 42)))
        #expect(scrollToLine[4] == OP_GUI_ACTION && scrollToLine[5] == GUI_ACTION_SCROLL_TO_LINE)

        let foldToggle = try #require(MingaOutboundEncoder.encodeGuiAction(.foldToggleAtLine(windowID: 1, generation: 2, bufferLine: 10)))
        #expect(foldToggle[4] == OP_GUI_ACTION && foldToggle[5] == GUI_ACTION_FOLD_TOGGLE_AT_LINE)

        let focusWin = try #require(MingaOutboundEncoder.encodeGuiAction(.focusWindow(windowID: 2, generation: 5)))
        #expect(focusWin[4] == OP_GUI_ACTION && focusWin[5] == GUI_ACTION_FOCUS_WINDOW)

        let paneFit = try #require(MingaOutboundEncoder.encodeGuiAction(.paneRowFit(windowID: 1, generation: 7, rows: 30)))
        #expect(paneFit[4] == OP_GUI_ACTION && paneFit[5] == GUI_ACTION_PANE_ROW_FIT)

        let pickerQuery = try #require(MingaOutboundEncoder.encodeGuiAction(.pickerQueryChanged(generation: 3, editSeq: 4, query: "abc")))
        #expect(pickerQuery[4] == OP_GUI_ACTION && pickerQuery[5] == GUI_ACTION_PICKER_QUERY_CHANGED)

        let pickerActivate = try #require(MingaOutboundEncoder.encodeGuiAction(.pickerItemActivate(activationGeneration: 3, activationID: 9)))
        #expect(pickerActivate[4] == OP_GUI_ACTION && pickerActivate[5] == GUI_ACTION_PICKER_ITEM_ACTIVATE)

        let pickerFit = try #require(MingaOutboundEncoder.encodeGuiAction(.pickerFit(generation: 3, rows: 12)))
        #expect(pickerFit[4] == OP_GUI_ACTION && pickerFit[5] == GUI_ACTION_PICKER_FIT)

        let searchQuery = try #require(MingaOutboundEncoder.encodeGuiAction(.searchQuery(sessionID: 1, editSeq: 2, query: "foo", flags: 1)))
        #expect(searchQuery[4] == OP_GUI_ACTION && searchQuery[5] == GUI_ACTION_SEARCH_QUERY)

        let searchNext = try #require(MingaOutboundEncoder.encodeGuiAction(.searchNext))
        #expect(searchNext == Self.packet4(Data([OP_GUI_ACTION, GUI_ACTION_SEARCH_NEXT])))

        let searchPrev = try #require(MingaOutboundEncoder.encodeGuiAction(.searchPrev))
        #expect(searchPrev == Self.packet4(Data([OP_GUI_ACTION, GUI_ACTION_SEARCH_PREV])))

        let searchDismiss = try #require(MingaOutboundEncoder.encodeGuiAction(.searchDismiss))
        #expect(searchDismiss == Self.packet4(Data([OP_GUI_ACTION, GUI_ACTION_SEARCH_DISMISS])))

        let fontInc = try #require(MingaOutboundEncoder.encodeGuiAction(.fontSizeAdjust(.increase)))
        #expect(fontInc == Self.packet4(Data([OP_GUI_ACTION, GUI_ACTION_FONT_SIZE_ADJUST, 1])))

        let copyPkt = try #require(MingaOutboundEncoder.encodeGuiAction(.cmdCopy))
        #expect(copyPkt == Self.packet4(Data([OP_GUI_ACTION, GUI_ACTION_CMD_COPY])))

        let cutPkt = try #require(MingaOutboundEncoder.encodeGuiAction(.cmdCut))
        #expect(cutPkt == Self.packet4(Data([OP_GUI_ACTION, GUI_ACTION_CMD_CUT])))

        let sleepPkt = try #require(MingaOutboundEncoder.encodeGuiAction(.systemWillSleep))
        #expect(sleepPkt == Self.packet4(Data([OP_GUI_ACTION, GUI_ACTION_SYSTEM_WILL_SLEEP])))

        let wakePkt = try #require(MingaOutboundEncoder.encodeGuiAction(.systemDidWake))
        #expect(wakePkt == Self.packet4(Data([OP_GUI_ACTION, GUI_ACTION_SYSTEM_DID_WAKE])))

        // Match available golden gui_action payloads directly where action codes overlap.
        let matchingGoldenPairs: [(String, Data)] = [
            ("gui_action.toggle_panel.typical", togglePanel),
            ("gui_action.file_tree_collapse_all.empty", try #require(MingaOutboundEncoder.encodeGuiAction(.fileTreeCollapseAll))),
            ("gui_action.file_tree_refresh.empty", try #require(MingaOutboundEncoder.encodeGuiAction(.fileTreeRefresh))),
            ("gui_action.execute_command.typical", execCmd),
            ("gui_action.system_will_sleep.empty", sleepPkt),
            ("gui_action.system_did_wake.empty", wakePkt),
            ("gui_action.cmd_copy.empty", copyPkt),
            ("gui_action.cmd_cut.empty", cutPkt),
            ("gui_action.search_next.empty", searchNext),
            ("gui_action.search_prev.empty", searchPrev),
            ("gui_action.search_dismiss.empty", searchDismiss),
        ]
        for (fixtureName, encoded) in matchingGoldenPairs {
            if let golden = byName[fixtureName] {
                #expect(encoded == Self.packet4(golden), "golden mismatch for \(fixtureName)")
            }
        }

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

        // 7. applicationQuitRequest (0x0D) wire layout check against golden fixture and beginQuit().
        let maybeQuitReqID = session.beginQuit()
        let quitReqID = try #require(maybeQuitReqID)
        #expect(quitReqID == 1)
        let quitGolden = try #require(byName["application_quit_request.typical"])
        #expect(quitGolden == Data([OP_APPLICATION_QUIT_REQUEST, 0xFF, 0xFF, 0xFF, 0xFF]))
    }
}
