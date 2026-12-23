import Foundation
import MingaCore
import MingaProtocol
import MingaRustCore
import MingaUI

/// A command a test or preview builds a frame from. It is only an encoder input: `CoreFrameHarness` turns each into the wire bytes the BEAM sends (`CoreFrameHarness.wire`, `WindowWire`), and the shared Rust core decodes and commits them. Swift never decodes a packet, so nothing ever turns bytes back into one of these.
enum FrameCommand {
    case beginFrame(frameSeq: UInt32, baseFrameSeq: UInt32, generation: UInt32)
    case commitFrame(frameSeq: UInt32, seq: UInt32)
    case presentationTarget(PresentationTarget)
    case presentationOperation(PresentationOperation)
    case resetProbe(epoch: UInt32)
    case setCursorShape(CursorShape)
    case setTitle(String)
    case setWindowBg(r: UInt8, g: UInt8, b: UInt8)
    case setLinkCursor(active: Bool)
    case protocolError(message: String)
    case applicationQuitResponse(ApplicationQuitResponse)
    case guiRequest(NativeFileDialogRequest)
    case guiFileLocationAction(NativeFileLocationAction)
    case guiDropResult(DropResult)
    case setFont(family: String, size: UInt16, ligatures: Bool, weight: UInt8)
    case setFontFallback(families: [String])
    case registerFont(id: UInt8, family: String)
    case guiGutterSeparator(col: UInt16, r: UInt8, g: UInt8, b: UInt8)
    case guiCursorline(row: UInt16, r: UInt8, g: UInt8, b: UInt8)
    case guiGutter(data: Wire.WindowGutterUpdate)
    case guiTextPresentation(windowID: UInt16, presentationID: UInt64)
    case guiWindowContent(data: GUIWindowContent)
    case guiWindowOverlayDelta(data: GUIWindowOverlayDelta)
    case guiWindowViewportDelta(data: GUIWindowRowsDelta)
    case guiWindowRowsDelta(data: GUIWindowRowsDelta)
    case guiResidentSemantics(data: GUIResidentSemanticsUpdate)
    case clipboardWrite(target: UInt8, text: String)
    case guiIndentGuides(data: IndentGuideData)
    case guiLineSpacing(spacing: Float)
    case guiCursorAnimation(enabled: Bool)
    case guiSplitSeparators(borderColor: UInt32, verticals: [Wire.VerticalSeparator], horizontals: [Wire.HorizontalSeparator])

    /// A gutter given as resolved state, sent as a replacement.
    static func guiGutter(data: Wire.WindowGutter) -> FrameCommand {
        .guiGutter(data: Wire.WindowGutterUpdate(replacing: data))
    }
}

/// Settles hand-built frames through the shared Rust core, the production commit authority. Each packet goes to the core as bytes, as the reader thread delivers it, and the core alone decides and commits it. Every command is encoded: identity, theme and shell effects, every editor window with each delta and resident semantics update to it (`WindowWire`), and the editor's gutters, indent guides, text presentations, separators and cursor shape, which the committed editor snapshot reads back from the core.
/// Every keyframe carries the complete theme the core requires, as bytes after its `begin_frame`. `theme` replaces that for the packet's first frame (`Data()` for none); a delta carries a theme only through it.
/// Chrome that has no `FrameCommand` (focus owner, search state, a window and its gutter's authorship, which-key, the picker, the act menu, the minibuffer, the status bar, the tasks drawer, the agent queue, agent help, the surface layout, task review, completion with its selection, the hover popup with its action, signature help, the float popup, the file tree with its selection, git status, the sidebar host, the Observatory, the diagnostics, quickfix, output and install output drawers, notifications, the edit timeline, the project home, settings, the menu bar, extension overlays and panels, extension runtime messages, and the agent chat) goes in as wire bytes through `coreOnly`, which lands inside the frame just before its `commit_frame`.
@MainActor
final class CoreFrameHarness {
    let core: EditorCoreSession
    private let recorder: StatusRecorder
    private let framer: MingaInboundFramer

    /// The transaction the harness's framer holds open across packets until its commit, as the reader thread's framer does.
    var openTransaction: MingaFrameIdentity? { framer.openTransaction }

    /// The framer limits with only the open transaction's command count lowered, so a test reaches the core's terminal resource refusal with a few small commands.
    static func limits(commands: Int) -> MingaTransactionLimits {
        var limits = MingaTransactionLimits.production
        limits.commands = commands
        return limits
    }

    /// The opcode of each length-prefixed status packet the core wrote, in order.
    var statusOpcodes: [UInt8] { recorder.packets.compactMap { $0.count > 4 ? $0[$0.startIndex + 4] : nil } }

    /// `limits` holds the core's framer to other transaction limits than production's, so a test reaches them with small frames.
    init(limits: MingaTransactionLimits? = nil) {
        framer = limits.map { MingaInboundFramer(maxPacketBytes: Int(UInt32.max), limits: $0) }
            ?? MingaInboundFramer(maxPacketBytes: Int(UInt32.max))
        let recorder = StatusRecorder()
        self.recorder = recorder
        core = EditorCoreSession { recorder.packets.append($0) }
    }

    /// A dispatcher whose frames the harness's core settles. The harness is its frame authority and passes every call to the core unchanged, so the dispatcher settles as the app's does and `CommandDispatcher.deliver(_:)` can find the harness that frames its packets.
    func makeDispatcher(
        cols: UInt16 = 80, rows: UInt16 = 24,
        guiState: GUIState,
        applicationEffectSink: @escaping CommandDispatcher.ApplicationEffectSink = { _ in }
    ) -> CommandDispatcher {
        CommandDispatcher(
            cols: cols, rows: rows, guiState: guiState,
            frameAuthority: self, applicationEffectSink: applicationEffectSink
        )
    }

    /// Delivers one packet through the dispatcher's production entry point. `rawTail` appends bytes after the commands (for example an unknown opcode, or bytes that do not decode); `connectionID` delivers it as from that connection.
    func send(
        _ commands: [FrameCommand], to dispatcher: CommandDispatcher,
        coreOnly: Data = Data(), theme: Data? = nil, rawTail: Data = Data(), connectionID: UInt64? = nil
    ) {
        let packet = packet(commands, coreOnly: coreOnly, theme: theme, rawTail: rawTail)
        if let connectionID {
            dispatcher.dispatch(packet, connectionID: connectionID)
        } else {
            dispatcher.dispatch(packet)
        }
    }

    /// The packet the reader thread would deliver for a recorded payload: the core's framer reads its bytes.
    func recorded(_ payload: Data) -> InboundPacket {
        frame(payload)
    }

    /// Delivers one command as its own packet, for a test written one command at a time: a frame's commands may arrive in several packets, and the core settles the frame at its `commit_frame` as it does when the BEAM splits one.
    func dispatch(_ command: FrameCommand, to dispatcher: CommandDispatcher) {
        send([command], to: dispatcher)
    }

    /// The packet the reader thread would deliver for `commands`. A window goes to the core as its `gui_window_content` bytes, which `CoreWindowCheck` checks a core reads as the window the test built.
    func packet(_ commands: [FrameCommand], coreOnly: Data = Data(), theme: Data? = nil, rawTail: Data = Data()) -> InboundPacket {
        frame(Self.payload(commands, coreOnly: coreOnly, theme: theme) + rawTail)
    }

    /// Frames one payload through the harness's framer, which keeps a transaction open across packets as the reader thread's does.
    private func frame(_ payload: Data) -> InboundPacket {
        var framed = Data()
        Self.appendU32(UInt32(payload.count), to: &framed)
        framed.append(payload)
        framed.withUnsafeBytes { framer.push($0) }
        guard case .packet(let byteCount, let deliveries) = framer.next() else {
            preconditionFailure("a whole packet did not frame")
        }
        return InboundPacket(deliveries: deliveries, packetBytes: byteCount)
    }

    /// A packet holding a complete keyframe; the packet adds the required theme.
    static func keyframe(frameSeq: UInt32, generation: UInt32 = 1, _ content: [FrameCommand] = []) -> [FrameCommand] {
        [.beginFrame(frameSeq: frameSeq, baseFrameSeq: 0, generation: generation)]
            + content + [.commitFrame(frameSeq: frameSeq, seq: 0)]
    }

    /// The wire bytes of `commands` as `packet` delivers them, each window checked against the core, for a test that feeds a core of its own.
    static func bytes(_ commands: [FrameCommand]) -> Data {
        commands.reduce(into: Data()) { $0.append(encoded($1)) }
    }

    /// The bytes the core reads for one command. A window is checked to read back from the core as the window the test built.
    private static func encoded(_ command: FrameCommand) -> Data {
        switch command {
        case .guiWindowContent(let content):
            let bytes = WindowWire.content(content)
            // A window the core refuses alone is a test's invalid window, whose refusal the frame under test reports; one it applies must read as built.
            if let projection = CoreWindowCheck.projection(of: content, bytes: bytes, theme: theme(completeTheme())) {
                let differences = CoreWindowCheck.differences(content, projection)
                precondition(differences.isEmpty, "window \(content.windowId) does not survive the wire: " + differences.joined(separator: "; "))
            }
            return bytes
        case .guiWindowRowsDelta(let delta):
            return WindowWire.rowsDelta(delta, viewport: false)
        case .guiWindowViewportDelta(let delta):
            return WindowWire.rowsDelta(delta, viewport: true)
        case .guiWindowOverlayDelta(let delta):
            return WindowWire.overlayDelta(delta)
        case .guiResidentSemantics(let update):
            return WindowWire.semantics(update)
        default:
            return wire(command)
        }
    }

    /// The wire bytes of `commands`: `coreOnly` before each `commit_frame`, and after each `begin_frame` the complete theme when it opens a keyframe, or `theme` instead for the first one.
    static func payload(_ commands: [FrameCommand], coreOnly: Data = Data(), theme: Data? = nil) -> Data {
        var payload = Data()
        var first = true
        for command in commands {
            if case .commitFrame = command { payload.append(coreOnly) }
            payload.append(encoded(command))
            if case .beginFrame(_, let base, _) = command {
                if first, let theme {
                    payload.append(theme)
                } else if base == 0 {
                    payload.append(Self.theme(completeTheme()))
                }
                first = false
            }
        }
        return payload
    }

    /// `gui_theme` as the BEAM encodes it.
    static func theme(_ slots: [(UInt8, UInt8, UInt8, UInt8)]) -> Data {
        var data = Data([OP_GUI_THEME, UInt8(slots.count)])
        for slot in slots { data.append(contentsOf: [slot.0, slot.1, slot.2, slot.3]) }
        return data
    }

    /// A packet holding a complete delta against `base`.
    static func delta(frameSeq: UInt32, base: UInt32, generation: UInt32 = 1, _ content: [FrameCommand] = []) -> [FrameCommand] {
        [.beginFrame(frameSeq: frameSeq, baseFrameSeq: base, generation: generation)]
            + content + [.commitFrame(frameSeq: frameSeq, seq: 0)]
    }

    static func completeTheme() -> [(UInt8, UInt8, UInt8, UInt8)] {
        CommandDispatcher.requiredThemeSlots.map { ($0, $0, $0, $0) }
    }

    /// The wire bytes of a command the core reads for identity, theme and shell effects, as `packet` encodes it.
    static func wire(_ command: FrameCommand) -> Data {
        var data = Data()
        switch command {
        case .beginFrame(let frameSeq, let base, let generation):
            data.append(OP_BEGIN_FRAME)
            appendU32(frameSeq, to: &data)
            appendU32(base, to: &data)
            appendU32(generation, to: &data)
        case .commitFrame(let frameSeq, let seq):
            data.append(OP_COMMIT_FRAME)
            appendU32(frameSeq, to: &data)
            appendU32(seq, to: &data)
        case .setTitle(let title):
            let bytes = Data(title.utf8)
            data.append(OP_SET_TITLE)
            data.append(contentsOf: [UInt8(bytes.count >> 8), UInt8(bytes.count & 0xFF)])
            data.append(bytes)
        case .protocolError(let message):
            let bytes = Data(message.utf8)
            data.append(OP_PROTOCOL_ERROR)
            data.append(contentsOf: [UInt8(bytes.count >> 8), UInt8(bytes.count & 0xFF)])
            data.append(bytes)
        case .setFont(let family, let size, let ligatures, let weight):
            let bytes = Data(family.utf8)
            data.append(OP_SET_FONT)
            data.append(contentsOf: [UInt8(size >> 8), UInt8(size & 0xFF), weight, ligatures ? 1 : 0])
            data.append(contentsOf: [UInt8(bytes.count >> 8), UInt8(bytes.count & 0xFF)])
            data.append(bytes)
        case .setFontFallback(let families):
            data.append(OP_SET_FONT_FALLBACK)
            data.append(UInt8(families.count))
            for family in families {
                let bytes = Data(family.utf8)
                data.append(contentsOf: [UInt8(bytes.count >> 8), UInt8(bytes.count & 0xFF)])
                data.append(bytes)
            }
        case .applicationQuitResponse(let response):
            let name = Data(response.bufferName.utf8)
            let detail = Data(response.detail.utf8)
            var body = Data()
            appendU32(response.requestID, to: &body)
            body.append(response.outcome.rawValue)
            body.append(contentsOf: [UInt8(response.dirtyCount >> 8), UInt8(response.dirtyCount & 0xFF)])
            body.append(contentsOf: [UInt8(name.count >> 8), UInt8(name.count & 0xFF)])
            body.append(name)
            body.append(contentsOf: [UInt8(detail.count >> 8), UInt8(detail.count & 0xFF)])
            body.append(detail)
            data.append(OP_APPLICATION_QUIT_RESPONSE)
            data.append(contentsOf: [UInt8(body.count >> 8), UInt8(body.count & 0xFF)])
            data.append(body)
        case .setWindowBg(let r, let g, let b):
            data.append(contentsOf: [OP_SET_WINDOW_BG, r, g, b])
        case .resetProbe(let epoch):
            data.append(OP_RESET_PROBE)
            appendU32(epoch, to: &data)
        case .clipboardWrite(let target, let text):
            let bytes = Data(text.utf8)
            data.append(OP_CLIPBOARD_WRITE)
            appendU32(UInt32(5 + bytes.count), to: &data)
            data.append(target)
            appendU32(UInt32(bytes.count), to: &data)
            data.append(bytes)
        case .setCursorShape(let shape):
            data.append(contentsOf: [OP_SET_CURSOR_SHAPE, shape.rawValue])
        case .setLinkCursor(let active):
            data.append(contentsOf: [OP_SET_LINK_CURSOR, active ? 1 : 0])
        case .registerFont(let id, let family):
            let bytes = Data(family.utf8)
            data.append(contentsOf: [OP_REGISTER_FONT, id])
            appendU16(UInt16(bytes.count), to: &data)
            data.append(bytes)
        case .guiGutterSeparator(let col, let r, let g, let b):
            data.append(OP_GUI_GUTTER_SEP)
            appendU16(col, to: &data)
            data.append(contentsOf: [r, g, b])
        case .guiCursorline(let row, let r, let g, let b):
            data.append(OP_GUI_CURSORLINE)
            appendU16(row, to: &data)
            data.append(contentsOf: [r, g, b])
        case .guiTextPresentation(let windowID, let presentationID):
            data.append(OP_GUI_TEXT_PRESENTATION)
            appendU16(windowID, to: &data)
            appendU64(presentationID, to: &data)
        case .presentationTarget(let target):
            data.append(OP_PRESENTATION_TARGET)
            appendU64(target.token, to: &data)
            appendU16(target.windowID, to: &data)
            appendU32(target.applicationRevision, to: &data)
            data.append(target.focusRequired ? 1 : 0)
        case .guiSplitSeparators(let color, let verticals, let horizontals):
            data.append(OP_GUI_SPLIT_SEPARATORS)
            data.append(contentsOf: [UInt8((color >> 16) & 0xFF), UInt8((color >> 8) & 0xFF), UInt8(color & 0xFF)])
            data.append(UInt8(verticals.count))
            for separator in verticals {
                appendU16(separator.col, to: &data)
                appendU16(separator.startRow, to: &data)
                appendU16(separator.endRow, to: &data)
            }
            data.append(UInt8(horizontals.count))
            for separator in horizontals {
                appendU16(separator.row, to: &data)
                appendU16(separator.col, to: &data)
                appendU16(separator.width, to: &data)
            }
        case .guiIndentGuides(let guides):
            var body = Data()
            appendU16(guides.windowId, to: &body)
            body.append(guides.tabWidth)
            appendU16(guides.activeGuideCol, to: &body)
            body.append(UInt8(guides.guideCols.count))
            for col in guides.guideCols { appendU16(col, to: &body) }
            if !guides.lineIndentLevels.isEmpty {
                appendU16(UInt16(guides.lineIndentLevels.count), to: &body)
                body.append(contentsOf: guides.lineIndentLevels)
            }
            data = length16(OP_GUI_INDENT_GUIDES, body)
        case .guiLineSpacing(let spacing):
            var body = Data()
            appendU16(UInt16((spacing * 100).rounded()), to: &body)
            data = length16(OP_GUI_LINE_SPACING, body)
        case .guiCursorAnimation(let enabled):
            data = length16(OP_GUI_CURSOR_ANIMATION, Data([enabled ? 1 : 0]))
        case .guiGutter(let update):
            data = WindowWire.gutter(update)
        case .presentationOperation(let operation):
            data.append(OP_PRESENTATION_OPERATION)
            appendU64(operation.operationID, to: &data)
            appendU64(operation.targetToken, to: &data)
            appendU16(operation.windowID, to: &data)
            appendU32(operation.applicationRevision, to: &data)
            data.append(1)
        case .guiRequest(let request):
            data = fileDialogRequest(requestID: request.requestID, kind: request.kind.rawValue, suggestedPath: Data(request.suggestedPath.utf8))
        case .guiFileLocationAction(let action):
            data = fileLocationAction(kind: action.kind.rawValue, path: Data(action.path.utf8))
        case .guiDropResult(let result):
            data = dropResult(dropID: result.dropID, outcome: result.outcome.rawValue, announcement: Data(result.announcement.utf8))
        default:
            break
        }
        return data
    }

    /// `gui_request` as the BEAM encodes it, with the suggested path's bytes as sent.
    static func fileDialogRequest(requestID: UInt32, kind: UInt8, suggestedPath: Data) -> Data {
        var body = Data()
        appendU32(requestID, to: &body)
        body.append(kind)
        appendU16(UInt16(suggestedPath.count), to: &body)
        body.append(suggestedPath)
        return length16(OP_GUI_REQUEST, body)
    }

    /// `gui_file_location_action` as the BEAM encodes it, with the path's bytes as sent.
    static func fileLocationAction(kind: UInt8, path: Data) -> Data {
        var body = Data([kind])
        appendU16(UInt16(path.count), to: &body)
        body.append(path)
        return length16(OP_GUI_FILE_LOCATION_ACTION, body)
    }

    /// `gui_drop_result` as the BEAM encodes it, with the announcement's bytes as sent.
    static func dropResult(dropID: UInt32, outcome: UInt8, announcement: Data) -> Data {
        var body = Data()
        appendU32(dropID, to: &body)
        body.append(outcome)
        appendU16(UInt16(announcement.count), to: &body)
        body.append(announcement)
        var data = Data([OP_GUI_DROP_RESULT])
        appendU32(UInt32(body.count), to: &data)
        data.append(body)
        return data
    }

    static func appendU32(_ value: UInt32, to data: inout Data) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    // MARK: - Core-only chrome bytes

    /// `gui_focus_owner` as the BEAM encodes it.
    static func focusOwner(_ owner: Wire.FocusOwner) -> Data {
        var body = Data([owner.responder, owner.surface])
        appendU32(owner.windowID, to: &body)
        appendU32(owner.generation, to: &body)
        return length16(OP_GUI_FOCUS_OWNER, body)
    }

    /// `gui_search_state` as the BEAM encodes it.
    static func searchState(
        active: Bool, matchCount: UInt32 = 0, currentIndex: UInt32 = 0, flags: UInt8 = 0,
        query: String = "", sessionID: UInt32 = 0, acknowledgedEditSeq: UInt32 = 0, status: UInt8 = 0
    ) -> Data {
        let queryBytes = Data(query.utf8)
        var body = Data([active ? 1 : 0])
        appendU32(matchCount, to: &body)
        appendU32(currentIndex, to: &body)
        body.append(flags)
        body.append(contentsOf: [UInt8(queryBytes.count >> 8), UInt8(queryBytes.count & 0xFF)])
        body.append(queryBytes)
        appendU32(sessionID, to: &body)
        appendU32(acknowledgedEditSeq, to: &body)
        body.append(status)
        return length16(OP_GUI_SEARCH_STATE, body)
    }

    /// One authored region as `gui_gutter` section 0x07 carries it.
    struct AuthoredRegion {
        var role: UInt8
        var unit: UInt64 = 0
        var firstLine: UInt32
        var firstColumn: UInt32 = 0
        var lastLine: UInt32
    }

    /// `gui_window_content` for a resident window of `lineCount` one-line rows in `epoch`, whose rows have IDs 1 to `lineCount`.
    static func residentWindowContent(windowID: UInt16, epoch: UInt32, lineCount: UInt32) -> Data {
        var data = Data()
        var header = Data()
        appendU16(windowID, to: &header)
        header.append(0x01 | 0x02 | 0x04)
        header.append(contentsOf: [0, 0, 0, 0, 0, 0, 0])
        appendU32(epoch, to: &header)
        var rows = Data()
        appendU32(lineCount, to: &rows)
        for line in 0..<lineCount {
            rows.append(0)
            appendU64(UInt64(line + 1), to: &rows)
            appendU32(line, to: &rows)
            appendU32(line + 10, to: &rows)
            appendU32(1, to: &rows)
            let text = Data("line \(line)".utf8)
            appendU32(UInt32(text.count), to: &rows)
            rows.append(text)
            rows.append(contentsOf: [0, 0, 0, 0])
        }
        var geometry = Data()
        appendU16(windowID, to: &geometry)
        for _ in 0..<5 { for value: UInt16 in [0, 0, 80, 24] { appendU16(value, to: &geometry) } }
        appendU32(0, to: &geometry)
        for value: UInt16 in [0, 24, 80] { appendU16(value, to: &geometry) }
        appendU32(lineCount, to: &geometry)
        appendU32(0, to: &geometry)
        appendU32(lineCount, to: &geometry)
        appendU16(4, to: &geometry)
        appendU16(2, to: &geometry)
        geometry.append(0)
        var payload = Data([3])
        for (id, section) in [(UInt8(0x01), header), (0x02, rows), (0x08, geometry)] {
            payload.append(id)
            appendU32(UInt32(section.count), to: &payload)
            payload.append(section)
        }
        data.append(OP_GUI_WINDOW_CONTENT)
        appendU32(UInt32(payload.count), to: &data)
        data.append(payload)
        return data
    }

    /// `update`'s `gui_gutter` with the authorship sections a resident gutter carries (`kind` 0 snapshot, 1 retain, 2 patch, and the regions it adds), for a frame that sends one gutter both sides read.
    static func authoredGutter(
        _ update: Wire.WindowGutterUpdate, authorship: (kind: UInt8, base: UInt64, revision: UInt64), added: [AuthoredRegion] = []
    ) -> Data {
        let plain = WindowWire.gutter(update)
        var sections: [(UInt8, Data)] = []
        var offset = 2
        for _ in 0..<Int(plain[1]) {
            let id = plain[offset]
            let length = Int(plain[offset + 1]) << 8 | Int(plain[offset + 2])
            sections.append((id, plain.subdata(in: (offset + 3)..<(offset + 3 + length))))
            offset += 3 + length
        }
        var header = Data([authorship.kind])
        appendU64(authorship.base, to: &header)
        appendU64(authorship.revision, to: &header)
        sections.append((0x06, header))
        if !added.isEmpty {
            var body = Data()
            appendU16(UInt16(added.count), to: &body)
            for region in added {
                body.append(region.role)
                appendU64(region.unit, to: &body)
                appendU32(region.firstLine, to: &body)
                appendU32(region.firstColumn, to: &body)
                appendU32(region.lastLine, to: &body)
            }
            sections.append((0x07, body))
        }
        sections.sort { $0.0 < $1.0 }
        var data = Data([OP_GUI_GUTTER, UInt8(sections.count)])
        for (id, body) in sections {
            data.append(id)
            appendU16(UInt16(body.count), to: &data)
            data.append(body)
        }
        return data
    }

    /// A resident `gui_window_content` with `lineCount` plain rows and its `gui_gutter`, which carries authorship when `authorship` is set: `kind` 0 (snapshot), 1 (retain) or 2 (patch). Only the core reads these bytes. `includeContent: false` sends neither the window nor the gutter's entries, for a later frame that retains both. A packet that also sends the window as a command already gives the core its bytes, so it passes `windowBytes: false` to send only the gutter.
    static func authoredWindow(
        windowID: UInt16, epoch: UInt32, lineCount: UInt32, includeContent: Bool = true, windowBytes: Bool = true,
        authorship: (kind: UInt8, base: UInt64, revision: UInt64)?,
        added: [AuthoredRegion] = [], labels: [(unit: UInt64, label: String)]? = nil
    ) -> Data {
        var data = includeContent && windowBytes ? residentWindowContent(windowID: windowID, epoch: epoch, lineCount: lineCount) : Data()

        var sections: [(UInt8, Data)] = []
        var window = Data()
        for value: UInt16 in [windowID, 0, 0, 24] { appendU16(value, to: &window) }
        window.append(1)
        appendU16(80, to: &window)
        sections.append((0x01, window))
        var config = Data()
        appendU32(0, to: &config)
        config.append(contentsOf: [0, 4, 2])
        sections.append((0x02, config))
        var resident = Data()
        appendU32(epoch, to: &resident)
        appendU32(lineCount, to: &resident)
        resident.append(includeContent ? 0 : 1)
        sections.append((0x04, resident))
        if includeContent { sections.append((0x05, Data([0, 0]))) }
        if let authorship {
            var header = Data([authorship.kind])
            appendU64(authorship.base, to: &header)
            appendU64(authorship.revision, to: &header)
            sections.append((0x06, header))
        }
        if !added.isEmpty {
            var body = Data()
            appendU16(UInt16(added.count), to: &body)
            for region in added {
                body.append(region.role)
                appendU64(region.unit, to: &body)
                appendU32(region.firstLine, to: &body)
                appendU32(region.firstColumn, to: &body)
                appendU32(region.lastLine, to: &body)
            }
            sections.append((0x07, body))
        }
        if let labels {
            var body = Data()
            appendU16(UInt16(labels.count), to: &body)
            for entry in labels {
                appendU64(entry.unit, to: &body)
                let text = Data(entry.label.utf8)
                appendU16(UInt16(text.count), to: &body)
                body.append(text)
            }
            sections.append((0x0D, body))
        }
        data.append(contentsOf: [OP_GUI_GUTTER, UInt8(sections.count)])
        for (id, body) in sections {
            data.append(id)
            appendU16(UInt16(body.count), to: &data)
            data.append(body)
        }
        return data
    }

    /// `gui_which_key_panel` as the BEAM encodes it; `.hidden` hides the panel.
    static func whichKey(_ model: Wire.WhichKey) -> Data {
        var body = Data([model.visible ? 1 : 0])
        if model.visible {
            appendString16(model.path, to: &body)
            body.append(UInt8(model.breadcrumb.count))
            for crumb in model.breadcrumb {
                appendString8(crumb.key, to: &body)
                appendString16(crumb.label, to: &body)
                appendString16(crumb.path, to: &body)
            }
            appendString16(model.count, to: &body)
            body.append(model.countTone.rawValue)
            body.append(UInt8(model.hints.count))
            for hint in model.hints {
                appendString8(hint.key, to: &body)
                appendString16(hint.label, to: &body)
            }
            appendU16(UInt16(model.entries.count), to: &body)
            for entry in model.entries {
                body.append(entry.kind)
                appendString8(entry.key, to: &body)
                appendU32(entry.codepoint, to: &body)
                body.append(entry.modifiers)
                appendString16(entry.label, to: &body)
                appendString16(entry.section, to: &body)
                appendString16(entry.count, to: &body)
                body.append(entry.countTone.rawValue)
                appendString8(entry.platformKey, to: &body)
                appendString8(entry.icon, to: &body)
            }
        }
        return length32(OP_GUI_WHICH_KEY_PANEL, body)
    }

    /// The picker a `gui_picker` command opens.
    struct Picker {
        var selectedIndex: UInt16 = 0
        var filteredCount: UInt16 = 0
        var totalCount: UInt16 = 0
        var title = ""
        var query = ""
        var hasPreview = false
        var items: [Wire.PickerItem] = []
        var modePrefix = ""
        var loadStatus: Wire.PickerLoadStatus = .ready
        var queryGeneration: UInt32 = 0
        var acknowledgedQueryEditSeq: UInt32 = 0
        var activationGeneration: UInt32 = 0
        var listRevision: UInt32 = 0
        var empty: Wire.EmptyList?
        var listKeys = false
        var keys: [Wire.PickerKey] = []
        var enterSelects = false
        var hints: [Wire.KeyHint] = []
        var presentation: Wire.PickerPresentation = .popup
    }

    /// `gui_picker` as the BEAM encodes it; `nil` closes the picker.
    static func picker(_ picker: Picker?) -> Data {
        guard let picker else { return Data([OP_GUI_PICKER, 0]) }
        var sections: [(UInt8, Data)] = []
        var header = Data([1])
        appendU16(picker.selectedIndex, to: &header)
        appendU16(picker.filteredCount, to: &header)
        appendU16(picker.totalCount, to: &header)
        header.append(picker.hasPreview ? 1 : 0)
        appendString16(picker.title, to: &header)
        appendU32(picker.activationGeneration, to: &header)
        appendU32(picker.listRevision, to: &header)
        header.append(picker.presentation.rawValue)
        sections.append((0x01, header))
        var query = Data()
        appendString16(picker.query, to: &query)
        appendU32(picker.queryGeneration, to: &query)
        appendU32(picker.acknowledgedQueryEditSeq, to: &query)
        sections.append((0x02, query))
        var items = Data()
        appendU16(UInt16(picker.items.count), to: &items)
        for item in picker.items {
            items.append(contentsOf: [UInt8((item.iconColor >> 16) & 0xFF), UInt8((item.iconColor >> 8) & 0xFF), UInt8(item.iconColor & 0xFF)])
            items.append(item.flags)
            appendString16(item.label, to: &items)
            appendString16(item.description, to: &items)
            appendString16(item.annotation, to: &items)
            items.append(UInt8(item.matchPositions.count))
            for position in item.matchPositions { appendU16(position, to: &items) }
            appendU32(item.activationID, to: &items)
            appendString16(item.status, to: &items)
            items.append(item.statusTone.rawValue)
            appendString16(item.group, to: &items)
            appendString16(item.subgroup, to: &items)
        }
        sections.append((0x03, items))
        var prefix = Data()
        appendString16(picker.modePrefix, to: &prefix)
        sections.append((0x05, prefix))
        switch picker.loadStatus {
        case .ready: sections.append((0x06, Data([0])))
        case .loading: sections.append((0x06, Data([1])))
        case .error(let message):
            var status = Data([2])
            appendString16(message, to: &status)
            sections.append((0x06, status))
        }
        if let empty = picker.empty {
            var body = Data()
            appendString8(empty.glyph, to: &body)
            appendString16(empty.title, to: &body)
            appendString16(empty.why, to: &body)
            body.append(empty.selected)
            body.append(UInt8(empty.actions.count))
            for action in empty.actions {
                appendString8(action.id, to: &body)
                appendString16(action.key, to: &body)
                appendString16(action.label, to: &body)
            }
            body.append(picker.listKeys ? 1 : 0)
            appendKeyHints(picker.hints, to: &body)
            sections.append((0x07, body))
        } else if !picker.hints.isEmpty {
            var body = Data()
            appendKeyHints(picker.hints, to: &body)
            sections.append((0x0A, body))
        }
        var keys = Data()
        appendU32(UInt32(picker.keys.count), to: &keys)
        for key in picker.keys {
            appendU32(key.codepoint, to: &keys)
            keys.append(key.modifiers)
            keys.append(key.completesQuery ? 3 : key.delta > 0 ? 1 : key.delta < 0 ? 2 : 0)
        }
        sections.append((0x08, keys))
        sections.append((0x09, Data([picker.enterSelects ? 1 : 0])))
        var data = Data([OP_GUI_PICKER, UInt8(sections.count)])
        for (id, body) in sections {
            data.append(id)
            appendU32(UInt32(body.count), to: &data)
            data.append(body)
        }
        return data
    }

    /// `gui_picker_selection` as the BEAM encodes it.
    static func pickerSelection(generation: UInt32, selectedItemID: UInt32) -> Data {
        var body = Data()
        appendU32(generation, to: &body)
        appendU32(selectedItemID, to: &body)
        appendU32(0, to: &body)
        return length16(OP_GUI_PICKER_SELECTION, body)
    }

    /// `gui_act_menu` as the BEAM encodes it; `nil` hides the menu.
    static func actMenu(_ menu: Wire.ActMenu?) -> Data {
        guard let menu else { return length32(OP_GUI_ACT_MENU, Data([0])) }
        var body = Data([1])
        appendU64(menu.offerID, to: &body)
        body.append(contentsOf: [menu.role.rawValue, menu.boundKeys ? 1 : 0])
        let anchor: (row: UInt16, column: UInt16) = switch menu.anchor {
        case .centered: (.max, .max)
        case .caret: (0xFFFE, 0xFFFE)
        case .grid(let row, let column): (row, column)
        }
        appendU16(anchor.row, to: &body)
        appendU16(anchor.column, to: &body)
        appendU16(menu.selectedID, to: &body)
        appendString16(menu.title, to: &body)
        appendString16(menu.query, to: &body)
        func append(_ row: Wire.ActMenu.Row) {
            appendU16(row.id, to: &body)
            appendString8(row.key, to: &body)
            appendString16(row.label, to: &body)
            appendString16(row.hint, to: &body)
            appendString16(row.detail, to: &body)
            appendString16(row.section, to: &body)
            body.append(row.destructive ? 1 : 0)
        }
        body.append(UInt8(menu.lead.count))
        menu.lead.forEach(append)
        appendU16(UInt16(menu.rows.count), to: &body)
        menu.rows.forEach(append)
        return length32(OP_GUI_ACT_MENU, body)
    }

    /// `gui_minibuffer` as the BEAM encodes it; `nil` hides it.
    static func minibuffer(
        mode: UInt8 = 0, cursorPos: UInt16 = 0, prompt: String = ":", input: String = "", context: String = "",
        selectedIndex: UInt16 = 0, totalCandidates: UInt16 = 0, candidates: [Wire.MinibufferCandidate] = [], generation: UInt32 = 1,
        visible: Bool = true
    ) -> Data {
        guard visible else { return Data([OP_GUI_MINIBUFFER, 0]) }
        var data = Data([OP_GUI_MINIBUFFER, 1, mode])
        appendU16(cursorPos, to: &data)
        appendString8(prompt, to: &data)
        appendString16(input, to: &data)
        appendString16(context, to: &data)
        appendU16(selectedIndex, to: &data)
        appendU16(UInt16(candidates.count), to: &data)
        appendU16(totalCandidates, to: &data)
        for candidate in candidates {
            data.append(candidate.matchScore)
            appendString16(candidate.label, to: &data)
            appendString16(candidate.description, to: &data)
            appendString16(candidate.annotation, to: &data)
            data.append(UInt8(candidate.matchPositions.count))
            for position in candidate.matchPositions { appendU16(position, to: &data) }
        }
        appendU32(generation, to: &data)
        for candidate in candidates { appendString16(candidate.id, to: &data) }
        return data
    }

    /// `gui_status_bar` as the BEAM encodes it, carrying everything `update` holds: the modeline in format 4 with its inspection shortcut as the reserved last segment, and the optional sections only when they hold something.
    static func statusBar(_ update: StatusBarUpdate) -> Data {
        var sections: [(UInt8, Data)] = []
        func section(_ id: UInt8, _ build: (inout Data) -> Void) {
            var body = Data()
            build(&body)
            sections.append((id, body))
        }
        section(0x01) { $0.append(contentsOf: [update.contentKind.rawValue, update.mode.rawValue, update.flags.rawValue]) }
        section(0x02) {
            appendU32(update.cursorLine, to: &$0)
            appendU32(update.cursorCol, to: &$0)
            appendU32(update.lineCount, to: &$0)
        }
        section(0x03) {
            for count in [update.errorCount, update.warningCount, update.infoCount, update.hintCount] { appendU16(count, to: &$0) }
        }
        section(0x04) { $0.append(contentsOf: [update.lspStatus, update.parserStatus]) }
        section(0x05) {
            appendString8(update.gitBranch, to: &$0)
            for count in [update.gitAdded, update.gitModified, update.gitDeleted] { appendU16(count, to: &$0) }
        }
        section(0x06) {
            appendString8(update.icon, to: &$0)
            $0.append(contentsOf: [update.iconColorR, update.iconColorG, update.iconColorB])
            appendString16(update.filename, to: &$0)
            appendString8(update.filetype, to: &$0)
        }
        section(0x07) { appendString16(update.message, to: &$0) }
        section(0x08) { $0.append(update.macroRecording) }
        section(0x0A) { $0.append(contentsOf: [update.indent.kind, update.indent.size]) }
        let inspection = update.modelineInspectionKey.isEmpty ? [] : [Wire.StatusBarSegment(
            id: 0, kind: "modeline_inspection", text: "", fgColor: 0, bgColor: 0, attrs: 0,
            command: "inspect_modeline", drop: 1, key: update.modelineInspectionKey
        )]
        if update.modelineSegmentsPresent || !update.modelineLeftSegments.isEmpty || !update.modelineRightSegments.isEmpty || !inspection.isEmpty {
            section(0x0B) { body in
                let right = update.modelineRightSegments + inspection
                body.append(4)
                appendU16(UInt16(update.modelineLeftSegments.count), to: &body)
                appendU16(UInt16(right.count), to: &body)
                for segment in update.modelineLeftSegments + right { appendModelineSegment(segment, to: &body) }
            }
        }
        section(0x0C) {
            $0.append(update.selection.mode)
            appendU32(update.selection.size, to: &$0)
        }
        if !update.pendingKeys.isEmpty { section(0x0E) { appendString16(update.pendingKeys, to: &$0) } }
        if !update.messageActions.isEmpty {
            section(0x13) { body in
                body.append(UInt8(update.messageActions.count))
                for action in update.messageActions {
                    appendString8(action.id, to: &body)
                    appendString16(action.key, to: &body)
                    appendString16(action.label, to: &body)
                }
            }
        }
        if update.needsYouCount > 0 { section(0x14) { appendU16(UInt16(update.needsYouCount), to: &$0) } }
        if let review = update.review {
            section(0x10) {
                appendString16(review.path, to: &$0)
                $0.append(review.freshness.rawValue)
                appendU32(review.generation, to: &$0)
                appendString16(review.itemID, to: &$0)
            }
            if let conflictIndex = review.conflictIndex {
                section(0x11) { appendU32(conflictIndex, to: &$0) }
                section(0x12) {
                    appendString16(review.keepMineKey, to: &$0)
                    appendString16(review.useAgentKey, to: &$0)
                }
            }
        }
        section(0x09) {
            if update.contentKind == .agent {
                appendString8(update.modelName, to: &$0)
                appendU32(update.messageCount, to: &$0)
                $0.append(update.sessionStatus.rawValue)
            }
            $0.append(update.agentStatus.rawValue)
            appendU16(update.backgroundSubagentCount, to: &$0)
            appendString16(update.backgroundSubagentLabel, to: &$0)
            appendString8(update.activeToolName, to: &$0)
        }
        var data = Data([OP_GUI_STATUS_BAR, UInt8(sections.count)])
        for (id, body) in sections {
            data.append(id)
            appendU16(UInt16(body.count), to: &data)
            data.append(body)
        }
        return data
    }

    private static func appendModelineSegment(_ segment: Wire.StatusBarSegment, to data: inout Data) {
        appendString8(segment.kind, to: &data)
        for color in [segment.fgColor, segment.bgColor] {
            data.append(contentsOf: [UInt8(truncatingIfNeeded: color >> 16), UInt8(truncatingIfNeeded: color >> 8), UInt8(truncatingIfNeeded: color)])
        }
        data.append(segment.attrs)
        appendString16(segment.text, to: &data)
        appendString16(segment.command, to: &data)
        let state: UInt8 = switch segment.state {
        case .working: 1
        case .needsYou: 2
        case .waiting: 3
        case .stopped: 4
        case .failed: 5
        case .done: 6
        case nil: 0
        }
        data.append(contentsOf: [segment.drop, segment.compact == nil ? 0 : 0x01, state])
        appendString16(segment.compact ?? "", to: &data)
        appendString8(segment.key, to: &data)
        appendString16(segment.label, to: &data)
        appendString8(segment.icon, to: &data)
        appendString16(segment.detail, to: &data)
    }

    /// `gui_tasks_drawer` as the BEAM encodes it; a hidden drawer sends the all-zero payload.
    static func tasksDrawer(_ drawer: Wire.TasksDrawer) -> Data {
        var body = Data([drawer.visible ? 1 : 0, drawer.focused ? 1 : 0])
        appendString8(drawer.name, to: &body)
        appendString16(drawer.title, to: &body)
        appendString16(drawer.note, to: &body)
        body.append(UInt8(drawer.counts.count))
        for count in drawer.counts {
            body.append(spineWire(count.state))
            appendU16(UInt16(count.count), to: &body)
        }
        func hints(_ hints: [Wire.TasksDrawer.Hint]) {
            body.append(UInt8(hints.count))
            for hint in hints {
                appendString8(hint.key, to: &body)
                appendString16(hint.label, to: &body)
            }
        }
        hints(drawer.hints)
        appendU16(UInt16(drawer.rows.count), to: &body)
        for row in drawer.rows {
            appendString8(row.id, to: &body)
            body.append(contentsOf: [row.depth, (row.isLastChild ? 1 : 0) | (row.isSelected ? 2 : 0), row.state.map(spineWire) ?? 0])
            appendString16(row.title, to: &body)
            appendString16(row.words, to: &body)
            appendString8(row.age, to: &body)
            body.append(UInt8(row.detail.count))
            for text in row.detail {
                appendString16(text, to: &body)
                appendU32(0, to: &body)
            }
            hints(row.actions)
            appendU64(row.approvalOffer, to: &body)
        }
        body.append(drawer.view.rawValue)
        appendString16(drawer.viewTitle, to: &body)
        appendU16(UInt16(drawer.viewLines.count), to: &body)
        for (index, line) in drawer.viewLines.enumerated() {
            appendString16(line, to: &body)
            appendU32(index < drawer.viewLineNumbers.count ? drawer.viewLineNumbers[index] : 0, to: &body)
        }
        appendU16(UInt16(drawer.viewOffset), to: &body)
        appendString16(drawer.prompt, to: &body)
        body.append(drawer.empty == nil ? 0 : 1)
        appendEmptyList(drawer.empty, to: &body)
        appendU64(drawer.keyOffer, to: &body)
        return length32(OP_GUI_TASKS_DRAWER, body)
    }

    /// `gui_agent_queue` as the BEAM encodes it; `nil` hides the queue.
    static func agentQueue(_ queue: Wire.AgentQueue?) -> Data {
        guard let queue else { return length32(OP_GUI_AGENT_QUEUE, Data([0])) }
        var body = Data([1, queue.focused ? 1 : 0])
        appendU32(queue.origin.workspaceID, to: &body)
        appendString16(queue.origin.recordID, to: &body)
        appendString16(queue.title, to: &body)
        appendString16(queue.summary, to: &body)
        appendString16(queue.removedNote, to: &body)
        appendU64(queue.selectedID ?? 0, to: &body)
        body.append(UInt8(queue.hints.count))
        for hint in queue.hints {
            body.append(hint.action.rawValue)
            appendString8(hint.key, to: &body)
            appendString16(hint.label, to: &body)
        }
        func rows(_ rows: [Wire.AgentQueue.Row]) {
            body.append(UInt8(rows.count))
            for row in rows {
                appendU64(row.identity.id, to: &body)
                appendU64(row.identity.revision, to: &body)
                body.append(row.kind.rawValue)
                appendString8(row.label, to: &body)
                appendString16(row.preview, to: &body)
                appendU16(row.attachmentCount, to: &body)
                appendU16(row.moreLines, to: &body)
                body.append(row.sendNow ? 1 : 0)
                body.append(UInt8(row.attachments.count))
                for label in row.attachments { appendString16(label, to: &body) }
            }
        }
        rows(queue.pending)
        rows(queue.removed)
        appendEmptyList(queue.empty, to: &body)
        return length32(OP_GUI_AGENT_QUEUE, body)
    }

    /// `gui_agent_help` (version 1) as the BEAM encodes it.
    static func agentHelp(visible: Bool, groups: [Wire.HelpGroup] = []) -> Data {
        var body = Data([1, visible ? 1 : 0])
        if visible {
            body.append(UInt8(groups.count))
            for group in groups {
                appendString16(group.title, to: &body)
                body.append(UInt8(group.bindings.count))
                for binding in group.bindings {
                    appendString8(binding.key, to: &body)
                    appendString16(binding.description, to: &body)
                }
            }
        }
        return length32(OP_GUI_AGENT_HELP, body)
    }

    /// `gui_surface_layout` as the BEAM encodes it, placing only the conversation (surface 4) when `conversation` is set.
    static func surfaceLayout(conversation: GUICellRect?) -> Data {
        var placements = Data()
        let rects = conversation.map { [$0] } ?? []
        appendU16(UInt16(rects.count), to: &placements)
        for rect in rects {
            for value in [4, rect.row, rect.col, rect.width, rect.height, 0] as [UInt16] { appendU16(value, to: &placements) }
            placements.append(0)
        }
        var data = Data([OP_GUI_SURFACE_LAYOUT, 1, 1])
        appendU16(UInt16(placements.count), to: &data)
        data.append(placements)
        return data
    }

    /// `gui_task_review` as the BEAM encodes it; generation 0 closes the review.
    static func taskReview(_ review: Wire.TaskReview) -> Data {
        var body = Data()
        appendU16(review.windowID, to: &body)
        appendU64(review.generation, to: &body)
        appendU64(review.offer, to: &body)
        appendU32(review.selectedLine ?? .max, to: &body)
        appendU32(UInt32(review.closedGroups.count), to: &body)
        for line in review.closedGroups.sorted() { appendU32(line, to: &body) }
        body.append(review.replaceNodes ? 1 : 0)
        appendU32(UInt32(review.nodes.count), to: &body)
        for node in review.nodes {
            appendString16(node.id, to: &body)
            appendString16(node.parentID, to: &body)
            body.append(node.kind.rawValue)
            appendU32(node.line, to: &body)
            body.append(node.flags)
            appendU16(UInt16(node.fields.count), to: &body)
            for field in node.fields {
                body.append(contentsOf: [field.role.rawValue, field.state, field.action])
                appendU32(field.firstByte, to: &body)
                appendU32(field.lastByte, to: &body)
                let text = Data(field.text.utf8)
                appendU32(UInt32(text.count), to: &body)
                body.append(text)
            }
        }
        return length32(OP_GUI_TASK_REVIEW, body)
    }

    /// The close the BEAM sends for a review: generation 0 with no selection.
    static let closedTaskReview = taskReview(Wire.TaskReview(
        windowID: 0, generation: 0, offer: 0, selectedLine: nil, closedGroups: [], replaceNodes: false, nodes: []
    ))

    private static func appendEmptyList(_ empty: Wire.EmptyList?, to data: inout Data) {
        appendString8(empty?.glyph ?? "", to: &data)
        appendString16(empty?.title ?? "", to: &data)
        appendString16(empty?.why ?? "", to: &data)
        data.append(empty?.selected ?? 0)
        let actions = empty?.actions ?? []
        data.append(UInt8(actions.count))
        for action in actions {
            appendString8(action.id, to: &data)
            appendString16(action.key, to: &data)
            appendString16(action.label, to: &data)
        }
    }

    private static func spineWire(_ state: SpineState) -> UInt8 {
        (1...6).first { SpineState(wire: $0) == state } ?? 0
    }

    private static func appendKeyHints(_ hints: [Wire.KeyHint], to data: inout Data) {
        data.append(UInt8(hints.count))
        for hint in hints {
            appendString16(hint.keys, to: &data)
            appendString16(hint.word, to: &data)
        }
    }

    // MARK: - Editor popups

    /// A `gui_completion` (0x73) command. `selectedItemID` defaults to the item at `selectedIndex`.
    static func completion(
        visible: Bool = true, anchorRow: UInt16 = 0, anchorCol: UInt16 = 0, selectedIndex: UInt16 = 0,
        selectedItemID: String? = nil, items: [Wire.CompletionItem] = [], totalCount: UInt32? = nil,
        matchedCount: UInt32? = nil, incomplete: Bool = false, generation: UInt32 = 0
    ) -> Data {
        var data = Data([OP_GUI_COMPLETION, visible ? 1 : 0])
        guard visible else { return data }
        appendU16(anchorRow, to: &data)
        appendU16(anchorCol, to: &data)
        appendU16(selectedIndex, to: &data)
        appendU16(UInt16(items.count), to: &data)
        for item in items {
            data.append(item.kind.rawValue)
            appendString16(item.label, to: &data)
            appendString16(item.detail, to: &data)
            appendString8(item.id, to: &data)
            appendString16(item.source, to: &data)
            data.append(UInt8(item.matchRanges.count))
            for range in item.matchRanges {
                appendU16(range.start, to: &data)
                appendU16(range.length, to: &data)
            }
        }
        let fallbackID = items.indices.contains(Int(selectedIndex)) ? items[Int(selectedIndex)].id : ""
        appendString8(selectedItemID ?? fallbackID, to: &data)
        appendU32(totalCount ?? UInt32(items.count), to: &data)
        appendU32(matchedCount ?? UInt32(items.count), to: &data)
        data.append(incomplete ? 1 : 0)
        appendU32(generation, to: &data)
        return data
    }

    /// A `gui_completion_selection` (0xA6) command carrying `documentation` as styled lines.
    static func completionSelection(generation: UInt32 = 0, selectedItemID: String, documentation: [Wire.HoverLine] = []) -> Data {
        var body = Data()
        appendU32(generation, to: &body)
        appendString8(selectedItemID, to: &body)
        var lines = Data()
        if !documentation.isEmpty { appendRichLines(documentation, to: &lines) }
        appendU16(UInt16(lines.count), to: &body)
        body.append(lines)
        return length16(OP_GUI_COMPLETION_SELECTION, body)
    }

    /// A `gui_hover_popup` (0x81) command.
    static func hoverPopup(
        visible: Bool = true, anchorRow: UInt16 = 0, anchorCol: UInt16 = 0, focused: Bool = false,
        scrollOffset: UInt16 = 0, lines: [Wire.HoverLine] = []
    ) -> Data {
        var data = Data([OP_GUI_HOVER_POPUP, visible ? 1 : 0])
        guard visible else { return data }
        appendU16(anchorRow, to: &data)
        appendU16(anchorCol, to: &data)
        data.append(focused ? 1 : 0)
        appendU16(scrollOffset, to: &data)
        appendRichLines(lines, to: &data)
        return data
    }

    /// A `gui_hover_action` (0x96) command; an offer with id 0 clears the footer.
    static func hoverAction(_ offer: Wire.HoverOffer) -> Data {
        guard offer.id != 0 else { return length16(OP_GUI_HOVER_ACTION, Data([0])) }
        var body = Data([1])
        appendU64(offer.id, to: &body)
        var flags: UInt8 = 0
        if offer.showsActions { flags |= 0x01 }
        if offer.canFocusDocument { flags |= 0x02 }
        if offer.canCopyDocument { flags |= 0x04 }
        if offer.canCloseDocument { flags |= 0x08 }
        if offer.hasDocumentLinks { flags |= 0x10 }
        body.append(flags)
        appendString16(offer.openLabel, to: &body)
        appendString16(offer.openKey, to: &body)
        appendString16(offer.actionsKey, to: &body)
        return length16(OP_GUI_HOVER_ACTION, body)
    }

    /// A `gui_signature_help` (0x82) command.
    static func signatureHelp(
        visible: Bool = true, anchorRow: UInt16 = 0, anchorCol: UInt16 = 0, activeSignature: UInt8 = 0,
        activeParameter: UInt8 = 0, signatures: [Wire.Signature] = []
    ) -> Data {
        var data = Data([OP_GUI_SIGNATURE_HELP, visible ? 1 : 0])
        guard visible else { return data }
        appendU16(anchorRow, to: &data)
        appendU16(anchorCol, to: &data)
        data.append(contentsOf: [activeSignature, activeParameter, UInt8(signatures.count)])
        for signature in signatures {
            appendString16(signature.label, to: &data)
            appendString16(signature.documentation, to: &data)
            data.append(UInt8(signature.parameters.count))
            for parameter in signature.parameters {
                appendString16(parameter.label, to: &data)
                appendString16(parameter.documentation, to: &data)
            }
        }
        return data
    }

    /// A `gui_float_popup` (0x83) command.
    static func floatPopup(visible: Bool = true, width: UInt16 = 0, height: UInt16 = 0, title: String = "", lines: [String] = []) -> Data {
        var data = Data([OP_GUI_FLOAT_POPUP, visible ? 1 : 0])
        guard visible else { return data }
        appendU16(width, to: &data)
        appendU16(height, to: &data)
        appendString16(title, to: &data)
        appendU16(UInt16(lines.count), to: &data)
        for line in lines { appendString16(line, to: &data) }
        return data
    }

    // MARK: - Sidebar surfaces

    /// A v4 `gui_file_tree` (0x93) command. Row flags come from each entry's booleans, as `FileTreeEncoder` packs them.
    static func fileTree(
        generation: UInt32 = 0, treeFlags: UInt8 = 0x03, treeState: UInt8 = 3, selectedId: String = "", treeWidth: UInt16 = 30,
        rootPath: String = "", errorReason: String = "", entries: [Wire.FileTreeEntry] = [],
        empty: Wire.EmptyList? = nil, closeHint: Wire.EmptyListAction? = nil
    ) -> Data {
        var body = Data([4, treeFlags, treeState])
        appendU32(generation, to: &body)
        appendString16(selectedId, to: &body)
        appendString16(rootPath, to: &body)
        appendU16(treeWidth, to: &body)
        appendU16(UInt16(entries.count), to: &body)
        appendString16(errorReason, to: &body)
        for entry in entries {
            appendU32(entry.pathHash, to: &body)
            let bits: [Bool] = [entry.isDir, entry.isExpanded, entry.isSelected, entry.isFocused, entry.isActive, entry.isDirty, entry.isEditing, entry.isLastChild]
            appendU16(bits.enumerated().reduce(0) { $1.element ? $0 | (1 << $1.offset) : $0 }, to: &body)
            body.append(contentsOf: [entry.depth, entry.gitStatus])
            for count in [entry.diagnosticErrorCount, entry.diagnosticWarningCount, entry.diagnosticInfoCount, entry.diagnosticHintCount] { appendU16(count, to: &body) }
            body.append(UInt8(entry.guides.count))
            body.append(contentsOf: entry.guides.map { $0 ? 1 : 0 })
            for text in [entry.id, entry.path, entry.relPath, entry.name] { appendString16(text, to: &body) }
            appendString8(entry.icon, to: &body)
            body.append(entry.editingType)
            appendU32(entry.editingToken, to: &body)
            appendString16(entry.editingText, to: &body)
            body.append(contentsOf: [entry.iconColorR, entry.iconColorG, entry.iconColorB, entry.heatLevel])
        }
        if let empty {
            appendEmptyList(empty, to: &body)
            if let closeHint { appendEmptyListAction(closeHint, to: &body) }
        }
        return length32(OP_GUI_FILE_TREE, body)
    }

    /// A `gui_file_tree_selection` (0x94) command.
    static func fileTreeSelection(generation: UInt32 = 0, selectedId: String, focused: Bool) -> Data {
        var body = Data([focused ? 1 : 0])
        appendU32(generation, to: &body)
        appendString16(selectedId, to: &body)
        return length16(OP_GUI_FILE_TREE_SELECTION, body)
    }

    /// A `gui_git_status` (0x85) command. Panel id 0 with commit target 0 is the hidden panel.
    static func gitStatus(
        repoState: UInt8 = 0, syncing: Bool = false, ahead: UInt16 = 0, behind: UInt16 = 0, branchName: String = "",
        entries: [Wire.GitStatusEntry] = [], toast: (message: String, level: UInt8, action: UInt8)? = nil, toastID: UInt64 = 0,
        entryBasePath: String = "", lastCommitMessage: String = "", stashCount: UInt16 = 0,
        panelID: UInt64 = 0, commitTargetID: UInt64 = 0, cleanTree: Wire.EmptyList? = nil
    ) -> Data {
        var data = Data([OP_GUI_GIT_STATUS, repoState, syncing ? 1 : 0])
        appendU16(ahead, to: &data)
        appendU16(behind, to: &data)
        appendString16(branchName, to: &data)
        appendU16(UInt16(entries.count), to: &data)
        for entry in entries {
            appendU32(entry.pathHash, to: &data)
            data.append(contentsOf: [entry.section, entry.status])
            appendString16(entry.path, to: &data)
        }
        if let toast {
            data.append(contentsOf: [1, toast.level, toast.action])
            appendString16(toast.message, to: &data)
            appendU64(toastID, to: &data)
        } else {
            data.append(0)
        }
        appendString16(entryBasePath, to: &data)
        appendString16(lastCommitMessage, to: &data)
        appendU16(stashCount, to: &data)
        appendU32(0, to: &data) // terminal cursor
        data.append(0) // terminal collapsed sections
        appendU64(panelID, to: &data)
        appendU64(commitTargetID, to: &data)
        appendEmptyList(cleanTree ?? Wire.EmptyList(glyph: "", title: "", why: "", selected: 0, actions: []), to: &data)
        return data
    }

    /// A `gui_sidebars` (0x9F) command. A sidebar with no badge carries 0xFFFF.
    static func sidebars(activeId: String, sidebars: [Wire.SidebarMetadata]) -> Data {
        var body = Data([1])
        appendU16(UInt16(sidebars.count), to: &body)
        appendString16(activeId, to: &body)
        for sidebar in sidebars {
            for text in [sidebar.id, sidebar.displayName, sidebar.semanticKind, sidebar.icon] { appendString16(text, to: &body) }
            appendU16(sidebar.order, to: &body)
            body.append((sidebar.visible ? 0x01 : 0) | (sidebar.focused ? 0x02 : 0))
            appendU16(sidebar.preferredWidth, to: &body)
            appendU16(sidebar.badgeCount ?? .max, to: &body)
        }
        return length32(OP_GUI_SIDEBARS, body)
    }

    /// A `gui_observatory` (0x9A) command: the header, one node section and one sparkline section, with each sample scaled back to 0...65535.
    static func observatory(visible: Bool = true, nodes: [Wire.ObservatoryNode] = []) -> Data {
        func section(_ id: UInt8, _ payload: Data) -> Data {
            var out = Data([id])
            appendU16(UInt16(payload.count), to: &out)
            out.append(payload)
            return out
        }
        var header = Data([visible ? 1 : 0])
        appendU16(visible ? UInt16(nodes.count) : 0, to: &header)
        var body = section(0x01, header)
        if visible {
            var entries = Data()
            var sparklines = Data()
            for node in nodes {
                appendString8(node.pid, to: &entries)
                appendString8(node.parentPid, to: &entries)
                appendString16(node.name, to: &entries)
                entries.append(contentsOf: [node.processClass, node.depth])
                appendU32(node.memory, to: &entries)
                appendU16(node.messageQueueLen, to: &entries)
                appendU32(node.reductions, to: &entries)
                appendString8(node.pid, to: &sparklines)
                sparklines.append(UInt8(node.sparkline.count))
                for sample in node.sparkline { appendU16(UInt16((sample * 65535).rounded()), to: &sparklines) }
            }
            body.append(section(0x02, entries))
            body.append(section(0x03, sparklines))
        }
        return length32(OP_GUI_OBSERVATORY, body)
    }

    private static func appendEmptyList(_ empty: Wire.EmptyList, to data: inout Data) {
        appendString8(empty.glyph, to: &data)
        appendString16(empty.title, to: &data)
        appendString16(empty.why, to: &data)
        data.append(contentsOf: [empty.selected, UInt8(empty.actions.count)])
        for action in empty.actions { appendEmptyListAction(action, to: &data) }
    }

    private static func appendEmptyListAction(_ action: Wire.EmptyListAction, to data: inout Data) {
        appendString8(action.id, to: &data)
        appendString16(action.key, to: &data)
        appendString16(action.label, to: &data)
    }

    /// `line_count(u16)` and the lines, as `RichLineEncoder` writes them.
    private static func appendRichLines(_ lines: [Wire.HoverLine], to data: inout Data) {
        appendU16(UInt16(lines.count), to: &data)
        for line in lines {
            data.append(line.lineType.rawValue)
            appendU16(UInt16(line.segments.count), to: &data)
            for segment in line.segments {
                data.append(segment.style.rawValue)
                switch segment.style {
                case .syntaxHighlighted:
                    let rgb = segment.fgColor ?? 0
                    data.append(contentsOf: [UInt8(rgb >> 16 & 0xFF), UInt8(rgb >> 8 & 0xFF), UInt8(rgb & 0xFF), segment.flags])
                case .link, .selectedLink:
                    appendU16(segment.linkID ?? 2, to: &data)
                default:
                    break
                }
                appendString16(segment.text, to: &data)
            }
        }
    }

    private static func appendString8(_ text: String, to data: inout Data) {
        let bytes = Data(text.utf8)
        data.append(UInt8(bytes.count))
        data.append(bytes)
    }

    private static func appendString16(_ text: String, to data: inout Data) {
        let bytes = Data(text.utf8)
        appendU16(UInt16(bytes.count), to: &data)
        data.append(bytes)
    }

    private static func length32(_ opcode: UInt8, _ body: Data) -> Data {
        var data = Data([opcode])
        appendU32(UInt32(body.count), to: &data)
        data.append(body)
        return data
    }

    /// `gui_structured_list` as the BEAM encodes it (v126 wire layout): a replacement with `list`'s rows, or with `replaceRows` false a metadata update that sends none.
    static func structuredList(_ list: Wire.StructuredList, replaceRows: Bool = true) -> Data {
        var body = Data()
        body.append(list.surface.rawValue)
        appendU64(0, to: &body) // instance_id
        body.append(list.placement)
        appendU64(list.offer, to: &body)
        body.append(list.focused ? 1 : 0)
        body.append(list.flags.rawValue)
        body.append(0) // status
        appendString16("", to: &body) // status_label
        body.append(0) // height_percent
        appendU64(list.selectedID, to: &body)
        appendU64(list.currentID, to: &body)
        appendU64(0, to: &body) // marked_id
        appendU64(0, to: &body) // anchor_id
        appendU32(0, to: &body) // resume_generation
        appendU32(0, to: &body) // scroll_sequence
        appendString16(list.title, to: &body)
        appendString16("", to: &body) // subtitle
        appendString16("", to: &body) // footer_caption
        body.append(UInt8(list.hints.count))
        for hint in list.hints {
            appendString8(hint.key, to: &body)
            appendString16(hint.label, to: &body)
            appendString8(hint.actionID, to: &body)
            appendString16(hint.accessibilityLabel, to: &body)
        }
        body.append(0) // controls
        // banner: id(u64), tone(u8), message(string16), action_id(string8), action_label(string16)
        appendU64(0, to: &body)
        body.append(0)
        appendString16("", to: &body)
        appendString8("", to: &body)
        appendString16("", to: &body)
        appendEmptyList(list.empty, to: &body)
        body.append(replaceRows ? 1 : 0)
        appendU64(0, to: &body) // first_retained_id
        let rows = replaceRows ? list.rows : []
        appendU32(UInt32(rows.count), to: &body)
        for row in rows {
            appendU64(row.id, to: &body)
            appendU64(0, to: &body) // parent_id
            body.append(0) // depth
            body.append(row.glyph.rawValue)
            body.append(row.tone.rawValue)
            body.append(row.flags.rawValue)
            appendString8("", to: &body) // icon
            appendString32(row.title, to: &body)
            appendString32(row.subtitle, to: &body)
            appendString32(row.badge, to: &body)
            appendString16(row.meta, to: &body)
            body.append(0) // samples
            body.append(0) // actions
        }
        return length32(OP_GUI_STRUCTURED_LIST, body)
    }

    /// `gui_popover_card` (`0xBC`) as the BEAM encodes it.
    static func popoverCard(_ card: Wire.PopoverCard) -> Data {
        var body = Data()
        body.append(card.surface.rawValue)
        appendU64(card.cardID, to: &body)
        appendU64(card.offer, to: &body)
        body.append(card.placement.rawValue)
        body.append(card.sizeHint.rawValue)
        body.append(card.extentKind.rawValue)
        appendU16(card.extentValue, to: &body)
        appendU16(card.anchorRow, to: &body)
        appendU16(card.anchorCol, to: &body)
        body.append(card.focused ? 1 : 0)
        body.append(card.flags.rawValue)
        appendU16(card.scrollOffset, to: &body)
        appendString16(card.title, to: &body)
        appendString16(card.subtitle, to: &body)
        appendString16(card.badge, to: &body)
        body.append(UInt8(card.actions.count))
        for action in card.actions {
            appendString8(action.actionID, to: &body)
            appendString16(action.label, to: &body)
            appendString8(action.key, to: &body)
            appendString16(action.accessibilityLabel, to: &body)
            body.append(action.tone.rawValue)
        }
        appendU32(UInt32(card.blocks.count), to: &body)
        for block in card.blocks {
            body.append(block.kind.rawValue)
            body.append(block.tone.rawValue)
            body.append(block.flags.rawValue)
            body.append(block.level)
            appendU16(block.value, to: &body)
            appendU64(block.id, to: &body)
            appendString16(block.label, to: &body)
            appendString32(block.text, to: &body)
            appendU16(UInt16(block.spans.count), to: &body)
            for span in block.spans {
                body.append(span.tone.rawValue)
                body.append(span.flags.rawValue)
                appendU64(span.linkID, to: &body)
                appendString32(span.text, to: &body)
            }
            body.append(UInt8(block.cells.count))
            for cell in block.cells {
                appendString16(cell, to: &body)
            }
        }
        return length32(OP_GUI_POPOVER_CARD, body)
    }

    /// One `gui_output_drawer` command as the BEAM sends it: a replacement of the rows, or a delta that prunes below `firstRetainedID` and appends.
    struct OutputDrawer {
        var offer: UInt64 = 41
        var streamInstance: UInt32 = 7
        var focused = true
        var title = "Messages"
        var levelMask: UInt8 = 14
        var subsystemMask: UInt8 = 255
        var query = ""
        var selectedID: UInt32 = 0
        var follow = true
        var heightPercent: UInt8 = 30
        var replaceRows = true
        var firstRetainedID: UInt32 = 1
        var rows: [Wire.OutputDrawerRow] = []
        var anchorID: UInt32 = 0
        var resumeGeneration: UInt32 = 0
        var scrollSequence: UInt32 = 0
        var levelLabel = "Info and up"
        var subsystemLabel = "All sources"
        var filtersChanged = false

        /// The presentation the drawer shows for this command.
        var presentation: OutputDrawerState.Presentation {
            .init(
                offer: offer, streamInstance: streamInstance, focused: focused, title: title, levelMask: levelMask,
                subsystemMask: subsystemMask, query: query, selectedID: selectedID, follow: follow, heightPercent: heightPercent,
                anchorID: anchorID, resumeGeneration: resumeGeneration, scrollSequence: scrollSequence,
                levelLabel: levelLabel, subsystemLabel: subsystemLabel, filtersChanged: filtersChanged
            )
        }
    }

    /// `gui_output_drawer` as the BEAM encodes it.
    static func outputDrawer(_ drawer: OutputDrawer) -> Data {
        var body = Data()
        appendU64(drawer.offer, to: &body)
        appendU32(drawer.streamInstance, to: &body)
        body.append(drawer.focused ? 1 : 0)
        appendString16(drawer.title, to: &body)
        body.append(contentsOf: [drawer.levelMask, drawer.subsystemMask])
        appendString16(drawer.query, to: &body)
        appendU32(drawer.selectedID, to: &body)
        body.append(contentsOf: [drawer.follow ? 1 : 0, drawer.heightPercent, drawer.replaceRows ? 1 : 0])
        appendU32(drawer.firstRetainedID, to: &body)
        appendU16(UInt16(drawer.rows.count), to: &body)
        for row in drawer.rows {
            appendU32(row.id, to: &body)
            body.append(contentsOf: [row.level.rawValue, row.subsystem.rawValue])
            appendU32(row.tsSecs, to: &body)
            body.append(row.hasSource ? 1 : 0)
            appendString32(row.text, to: &body)
        }
        appendU32(drawer.anchorID, to: &body)
        appendU32(drawer.resumeGeneration, to: &body)
        appendU32(drawer.scrollSequence, to: &body)
        appendString16(drawer.levelLabel, to: &body)
        appendString16(drawer.subsystemLabel, to: &body)
        body.append(drawer.filtersChanged ? 1 : 0)
        return length32(OP_GUI_OUTPUT_DRAWER, body)
    }

    /// One `gui_install_output_drawer` command as the BEAM sends it: a replacement of the run's lines, or an append that prunes below `firstRetainedID`. Each line's text is `line <id>` unless `text` gives its bytes.
    struct InstallOutputDrawer {
        var offer: UInt64 = 7
        var focused = true
        var name = "minga_org"
        var stage: InstallOutputDrawerState.Presentation.Stage = .compiling
        var stageLabel = "Compiling"
        var caption = "install output"
        var hints: [InstallOutputDrawerState.Presentation.Hint] = [.init(action: .close, key: "q", label: "close")]
        var follow = true
        var selectedID: UInt32 = 0
        var markedID: UInt32 = 0
        var replaceLines = true
        var firstRetainedID: UInt32 = 1
        var lines: [UInt32] = []
        var text: [UInt32: [UInt8]] = [:]

        /// The hidden drawer: offer 0, a replacement, every other field empty.
        static let hidden = InstallOutputDrawer(
            offer: 0, focused: false, name: "", stage: .waiting, stageLabel: "", caption: "", hints: [], follow: false, firstRetainedID: 0
        )

        /// The presentation the drawer shows for this command.
        var presentation: InstallOutputDrawerState.Presentation {
            .init(
                offer: offer, focused: focused, name: name, stage: stage, stageLabel: stageLabel, caption: caption,
                hints: hints, follow: follow, selectedID: selectedID, markedID: markedID
            )
        }
    }

    /// `gui_install_output_drawer` as the BEAM encodes it.
    static func installOutputDrawer(_ drawer: InstallOutputDrawer) -> Data {
        var body = Data()
        appendU64(drawer.offer, to: &body)
        body.append(drawer.focused ? 1 : 0)
        appendString16(drawer.name, to: &body)
        body.append(drawer.stage.rawValue)
        appendString16(drawer.stageLabel, to: &body)
        appendString16(drawer.caption, to: &body)
        body.append(UInt8(drawer.hints.count))
        for hint in drawer.hints {
            body.append(hint.action.rawValue)
            appendString8(hint.key, to: &body)
            appendString16(hint.label, to: &body)
        }
        body.append(drawer.follow ? 1 : 0)
        appendU32(drawer.selectedID, to: &body)
        appendU32(drawer.markedID, to: &body)
        body.append(drawer.replaceLines ? 1 : 0)
        appendU32(drawer.firstRetainedID, to: &body)
        appendU32(UInt32(drawer.lines.count), to: &body)
        for id in drawer.lines {
            let bytes = drawer.text[id] ?? Array("line \(id)".utf8)
            appendU32(id, to: &body)
            appendU16(UInt16(bytes.count), to: &body)
            body.append(contentsOf: bytes)
        }
        return length32(OP_GUI_INSTALL_OUTPUT_DRAWER, body)
    }

    private static func appendDrawerHints(_ hints: [Wire.TasksDrawer.Hint], to data: inout Data) {
        data.append(UInt8(hints.count))
        for hint in hints {
            appendString8(hint.key, to: &data)
            appendString16(hint.label, to: &data)
        }
    }

    private static func appendString32(_ text: String, to data: inout Data) {
        let bytes = Data(text.utf8)
        appendU32(UInt32(bytes.count), to: &data)
        data.append(bytes)
    }

    /// The chrome a fresh core commits for one keyframe holding `coreOnly`, for renderer tests that draw a hand-built snapshot.
    static func committedChrome(_ coreOnly: Data) -> MingaChromeSnapshot {
        let payload = payload(keyframe(frameSeq: 1), coreOnly: coreOnly, theme: nil)
        var framed = Data()
        appendU32(UInt32(payload.count), to: &framed)
        framed.append(payload)
        var session = MingaCoreSession()
        let status = session.feedData(framed)
        precondition(status.ok && status.framesCommitted == 1, "the core refused the chrome fixture")
        return session.chromeSnapshot()
    }

    // MARK: - Shell chrome

    /// `gui_notifications` (payload version 2) as the BEAM encodes it. A card with no auto-dismiss sends `UInt32.max`.
    static func notifications(_ cards: [Wire.EditorNotification]) -> Data {
        var body = Data([2])
        appendU16(UInt16(cards.count), to: &body)
        for card in cards {
            appendString16(card.id, to: &body)
            body.append(contentsOf: [notificationLevelWire(card.level), card.flags])
            appendU64(card.createdAt, to: &body)
            appendU64(card.updatedAt, to: &body)
            appendU32(card.autoDismissMs ?? UInt32.max, to: &body)
            appendString16(card.title, to: &body)
            appendString16(card.body, to: &body)
            appendString16(card.source, to: &body)
            appendU16(card.repeatCount, to: &body)
            body.append(UInt8(card.actions.count))
            for action in card.actions {
                appendString16(action.id, to: &body)
                appendString16(action.label, to: &body)
                appendString16(action.key, to: &body)
            }
        }
        return length16(OP_GUI_NOTIFICATIONS, body)
    }

    private static func notificationLevelWire(_ level: NotificationLevel) -> UInt8 {
        switch level {
        case .info: 0
        case .warning: 1
        case .error: 2
        case .success: 3
        case .progress: 4
        case .unknown(let raw): raw
        }
    }

    /// `gui_edit_timeline` as the BEAM encodes it. A hidden timeline sends no generation and no entry ids.
    static func editTimeline(
        visible: Bool, viewingIndex: UInt16 = 0xFFFF, entries: [Wire.TimelineEntry] = [], files: [Wire.TimelineFile] = [], generation: UInt32 = 0
    ) -> Data {
        var body = Data([visible ? 1 : 0])
        appendU16(viewingIndex, to: &body)
        body.append(UInt8(entries.count))
        for entry in entries {
            body.append(entry.index)
            appendString8(entry.toolName, to: &body)
            appendU32(entry.timestampDelta, to: &body)
        }
        body.append(UInt8(files.count))
        for file in files {
            appendString16(file.path, to: &body)
            body.append(file.entryCount)
            appendU32(file.linesAdded, to: &body)
            appendU32(file.linesRemoved, to: &body)
            body.append(file.reviewStatus)
        }
        if visible {
            appendU32(generation, to: &body)
            for entry in entries { appendString16(entry.entryID, to: &body) }
        }
        return length16(OP_GUI_EDIT_TIMELINE, body)
    }

    /// `gui_empty_state` (payload version 2) as the BEAM encodes it; `nil` is the hidden home.
    static func emptyState(_ header: Wire.EmptyStateHeader?, focusedId: String = "", sections: [Wire.EmptyStateSection] = []) -> Data {
        guard let header else { return length16(OP_GUI_EMPTY_STATE, Data([0])) }
        var body = Data([2])
        for text in [header.title, header.path, header.status, header.note] { appendString16(text, to: &body) }
        appendString8(focusedId, to: &body)
        body.append(UInt8(sections.count))
        for section in sections {
            body.append(section.sectionId)
            appendString8(section.title, to: &body)
            appendString16(section.empty, to: &body)
            body.append(UInt8(section.items.count))
            for item in section.items {
                body.append(item.kind)
                appendString8(item.id, to: &body)
                for text in [item.label, item.detail, item.meta] { appendString16(text, to: &body) }
                for text in [item.jumpKey, item.chord, item.icon] { appendString8(text, to: &body) }
                appendU32(item.iconColorRGB, to: &body)
                appendString8(item.state, to: &body)
            }
        }
        return length16(OP_GUI_EMPTY_STATE, body)
    }

    /// `gui_config_state` as the BEAM encodes it, with the options in `options`' order.
    static func configState(options: [(String, SettingValue)], themePreviews: [Wire.ThemePreview] = [], keybindings: [Wire.KeybindingEntry] = []) -> Data {
        var body = Data()
        appendU16(UInt16(options.count), to: &body)
        for (name, value) in options {
            appendString8(name, to: &body)
            switch value {
            case .bool(let enabled): body.append(contentsOf: [SETTING_VALUE_BOOL, enabled ? 1 : 0])
            case .int(let number):
                body.append(SETTING_VALUE_INT)
                appendU32(UInt32(bitPattern: Int32(number)), to: &body)
            case .string(let text):
                body.append(SETTING_VALUE_STRING)
                appendString16(text, to: &body)
            case .atom(let text):
                body.append(SETTING_VALUE_ATOM)
                appendString16(text, to: &body)
            case .float(let number):
                body.append(SETTING_VALUE_FLOAT)
                appendU64(number.bitPattern, to: &body)
            }
        }
        appendU16(UInt16(themePreviews.count), to: &body)
        for preview in themePreviews {
            appendString8(preview.name, to: &body)
            appendString8(preview.atom, to: &body)
            for rgb in [preview.editorBg, preview.editorFg, preview.accent] {
                body.append(contentsOf: [UInt8((rgb >> 16) & 0xFF), UInt8((rgb >> 8) & 0xFF), UInt8(rgb & 0xFF)])
            }
        }
        appendU16(UInt16(keybindings.count), to: &body)
        for binding in keybindings {
            appendString8(binding.mode, to: &body)
            for text in [binding.key, binding.command, binding.description] { appendString16(text, to: &body) }
        }
        return length16(OP_GUI_CONFIG_STATE, body)
    }

    /// `gui_menu_bar` as the BEAM encodes it.
    static func menuBar(_ items: [Wire.MenuBarItem]) -> Data {
        var body = Data()
        appendU16(UInt16(items.count), to: &body)
        for item in items {
            for text in [item.path, item.label, item.section] { appendString16(text, to: &body) }
            body.append(item.kind)
            appendString16(item.command, to: &body)
            appendString8(item.platformKey, to: &body)
        }
        return length16(OP_GUI_MENU_BAR, body)
    }

    /// `gui_extension_overlay` as the BEAM encodes it.
    static func extensionOverlay(_ entries: [Wire.ExtensionOverlayEntry]) -> Data {
        var body = Data([UInt8(entries.count)])
        for entry in entries {
            appendString8(entry.extensionName, to: &body)
            appendString8(entry.overlayID, to: &body)
            for value in [entry.windowID, entry.row, entry.col] { appendU16(value, to: &body) }
            body.append(contentsOf: [entry.shape, entry.colorR, entry.colorG, entry.colorB, entry.opacity])
            appendString16(entry.content, to: &body)
        }
        return length16(OP_GUI_EXTENSION_OVERLAY, body)
    }

    /// `gui_extension_panel` as the BEAM encodes it.
    static func extensionPanels(_ panels: [Wire.ExtensionPanelEntry]) -> Data {
        var body = Data([UInt8(panels.count)])
        for panel in panels {
            for text in [panel.extensionName, panel.panelID, panel.title] { appendString8(text, to: &body) }
            body.append(contentsOf: [panel.position, panel.sizeType, panel.sizeValue, panel.visible ? 1 : 0, UInt8(panel.blocks.count)])
            for block in panel.blocks { appendPanelBlock(block, to: &body) }
        }
        return length16(OP_GUI_EXTENSION_PANEL, body)
    }

    private static func appendPanelBlock(_ block: Wire.PanelContentBlock, to data: inout Data) {
        switch block {
        case .text(let text):
            data.append(0)
            appendString16(text, to: &data)
        case .styledText(let runs):
            data.append(contentsOf: [1, UInt8(runs.count)])
            for run in runs {
                appendString16(run.text, to: &data)
                data.append(contentsOf: [run.r, run.g, run.b, run.bold ? 1 : 0, run.italic ? 1 : 0])
            }
        case .table(let columns, let rows, let selected):
            data.append(contentsOf: [2, UInt8(columns.count)])
            appendU16(UInt16(rows.count), to: &data)
            appendU16(selected, to: &data)
            for text in columns + rows.flatMap({ $0 }) { appendString16(text, to: &data) }
        case .keyValue(let pairs):
            data.append(contentsOf: [3, UInt8(pairs.count)])
            for pair in pairs {
                appendString16(pair.key, to: &data)
                appendString16(pair.value, to: &data)
            }
        case .separator:
            data.append(4)
        case .progress(let label, let percent):
            data.append(5)
            appendString16(label, to: &data)
            appendU16(UInt16(percent * 100), to: &data)
        case .tree, .unknown:
            preconditionFailure("the frame tests encode no tree or unknown panel block")
        }
    }

    /// `gui_extension_runtime` as the BEAM encodes it.
    static func extensionRuntime(_ message: FrontendExtensionRuntimeMessage) -> Data {
        var body = Data()
        appendString16(message.extensionID, to: &body)
        appendString16(message.channel, to: &body)
        body.append(message.payload)
        return length32(OP_GUI_EXTENSION_RUNTIME, body)
    }

    // MARK: - Agent chat

    /// `gui_agent_chat` as the BEAM encodes it: hidden, or visible with its header, model, prompt, completion, thinking level and input focus, each other section only when an argument names it, and `extraSections` (id and payload) last.
    static func agentChat(
        visible: Bool = true, status: AgentStatus = .idle, model: String = "", thinkingLevel: String = "",
        prompt: String = "", promptLineCount: UInt8 = 1, promptCursorLine: UInt16 = 0, promptCursorCol: UInt16 = 0,
        promptMode: EditorMode = .normal, promptVisibleRows: UInt8 = 1, promptFocused: Bool = false,
        title: String? = nil, paneTarget: AgentPaneTarget? = nil, extraSections: [(UInt8, Data)] = []
    ) -> Data {
        guard visible else { return Data([OP_GUI_AGENT_CHAT, 0]) }
        var sections: [(UInt8, Data)] = [(0x01, Data([1, status.rawValue]))]
        var model16 = Data()
        appendString16(model, to: &model16)
        sections.append((0x02, model16))
        var promptSection = Data()
        appendString16(prompt, to: &promptSection)
        promptSection.append(promptLineCount)
        appendU16(promptCursorLine, to: &promptSection)
        appendU16(promptCursorCol, to: &promptSection)
        promptSection.append(promptMode.rawValue)
        promptSection.append(promptVisibleRows)
        sections.append((0x03, promptSection))
        sections.append((0x07, Data([0])))
        sections.append((0x04, Data([0])))
        var thinking = Data()
        appendString16(thinkingLevel, to: &thinking)
        sections.append((0x08, thinking))
        sections.append((0x09, Data([promptFocused ? 1 : 0])))
        if let title {
            var payload = Data()
            appendString16(title, to: &payload)
            sections.append((0x12, payload))
        }
        if let paneTarget {
            var payload = Data()
            appendU16(paneTarget.windowID, to: &payload)
            appendU64(paneTarget.generation, to: &payload)
            sections.append((0x18, payload))
        }
        sections += extraSections
        var data = Data([OP_GUI_AGENT_CHAT, UInt8(sections.count)])
        for (id, payload) in sections {
            data.append(id)
            appendU16(UInt16(payload.count), to: &data)
            data.append(payload)
        }
        return data
    }

    static func appendU16(_ value: UInt16, to data: inout Data) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    static func appendU64(_ value: UInt64, to data: inout Data) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    private static func length16(_ opcode: UInt8, _ body: Data) -> Data {
        var data = Data([opcode, UInt8(body.count >> 8), UInt8(body.count & 0xFF)])
        data.append(body)
        return data
    }
}

/// The harness settles its dispatchers' frames by passing every call to its core.
extension CoreFrameHarness: FrameCommitAuthority {
    var committedFrame: MingaFrameIdentity? { core.committedFrame }
    func receive(_ deliveries: MingaInboundDeliveries) { core.receive(deliveries) }
    func step() -> MingaSettleStep { core.step() }
    func acknowledge() { core.acknowledge() }
    func takeEffects() -> [MingaCoreEffect] { core.takeEffects() }
    func chromeSnapshot() -> MingaChromeSnapshot? { core.chromeSnapshot() }
    func conversationSnapshot() -> MingaConversationSnapshot? { core.conversationSnapshot() }
    func editorSnapshot() -> MingaEditorSnapshot? { core.editorSnapshot() }
    func replaceConnection() { core.replaceConnection() }
    func fork() -> MingaCoreFork? { core.fork() }
    func install(_ packet: MingaPreparedPacket, step: Int) -> Bool { core.install(packet, step: step) }
    func receive(_ packet: MingaPreparedPacket, from step: Int) { core.receive(packet, from: step) }
    func write(_ statuses: [Data]) { core.write(statuses) }
}

extension CommandDispatcher {
    /// Delivers one command as its own packet through the harness that made this dispatcher (`CoreFrameHarness.makeDispatcher`), for tests written one command at a time. Every command reaches the core as its wire bytes; the core settles each frame at its `commit_frame`.
    func deliver(_ command: FrameCommand) {
        guard let harness = frameAuthority as? CoreFrameHarness else {
            preconditionFailure("deliver(_:) needs a dispatcher made by CoreFrameHarness.makeDispatcher")
        }
        harness.dispatch(command, to: self)
    }
}

@MainActor
private final class StatusRecorder {
    var packets: [Data] = []
}

extension CoreFrameHarness {
    /// `content` as the core commits it, alone in a keyframe: the window a renderer, scroll or accessibility test reads, built from the core's projection as the dispatcher builds it.
    static func committedWindow(_ content: GUIWindowContent) -> CommittedWindow? {
        CoreWindowCheck.projection(of: content, bytes: WindowWire.content(content), theme: theme(completeTheme()))
            .map { CommittedWindow(projection: $0, fullRefresh: content.fullRefresh) }
    }
}
