import Foundation
import MingaCore
import MingaProtocol
import MingaRustCore
import MingaUI

/// Settles hand-built frames through the shared Rust core, the production commit authority. Each packet goes to the core as bytes and to Swift as decoded commands, as the reader thread delivers it. Only the commands the core reads for identity, theme and shell effects are encoded; Swift-only content (menus, windows) reaches Swift alone, which the core accepts because it does not judge that content.
/// Chrome only the core decodes (focus owner, search state, a window and its gutter's authorship) goes in as wire bytes through `coreOnly`, which lands inside the frame just before its `commit_frame`.
@MainActor
final class CoreFrameHarness {
    let core: EditorCoreSession
    private let recorder: StatusRecorder
    private let framer: MingaInboundFramer

    /// The opcode of each length-prefixed status packet the core wrote, in order.
    var statusOpcodes: [UInt8] { recorder.packets.compactMap { $0.count > 4 ? $0[$0.startIndex + 4] : nil } }

    /// `limits` holds the core's framer to other transaction limits than production's, as a test holds Swift's staging to the same ones.
    init(limits: MingaTransactionLimits? = nil) {
        framer = limits.map { MingaInboundFramer(maxPacketBytes: Int(UInt32.max), limits: $0) }
            ?? MingaInboundFramer(maxPacketBytes: Int(UInt32.max))
        let recorder = StatusRecorder()
        self.recorder = recorder
        core = EditorCoreSession { recorder.packets.append($0) }
    }

    func makeDispatcher(
        cols: UInt16 = 80, rows: UInt16 = 24,
        guiState: GUIState,
        resourcePolicy: FrameResourcePolicy = .default,
        applicationEffectSink: @escaping CommandDispatcher.ApplicationEffectSink = { _ in }
    ) -> CommandDispatcher {
        CommandDispatcher(
            cols: cols, rows: rows, guiState: guiState, resourcePolicy: resourcePolicy,
            frameAuthority: core, applicationEffectSink: applicationEffectSink
        )
    }

    /// Delivers one packet through the dispatcher's production entry point. `rawTail` appends bytes only the core reads (for example an unknown opcode); `swiftFailure` makes Swift's decode of the packet fail; `connectionID` delivers it as from that connection.
    func send(
        _ commands: [RenderCommand], to dispatcher: CommandDispatcher,
        coreOnly: Data = Data(), rawTail: Data = Data(), swiftFailure: DecodedFrameFailure? = nil, connectionID: UInt64? = nil
    ) {
        let packet = packet(commands, coreOnly: coreOnly, rawTail: rawTail, swiftFailure: swiftFailure)
        if let connectionID {
            dispatcher.dispatch(packet, connectionID: connectionID)
        } else {
            dispatcher.dispatch(packet)
        }
    }

    /// The packet the reader thread would deliver for a recorded payload: the core frames its bytes and Swift decodes them.
    func recorded(_ payload: Data) -> InboundPacket {
        var framed = Data()
        Self.appendU32(UInt32(payload.count), to: &framed)
        framed.append(payload)
        framed.withUnsafeBytes { framer.push($0) }
        guard case .packet(let bytes, let deliveries) = framer.next() else {
            preconditionFailure("a whole recorded packet did not frame")
        }
        let decoded: DecodedFrameEvent
        do {
            decoded = .frame(try decodeFrame(from: bytes))
        } catch let error as ProtocolDecodeError {
            decoded = .failure(DecodedFrameFailure(error: error.unwrappedFrameFailure, envelope: error.frameEnvelope))
        } catch {
            decoded = .failure(DecodedFrameFailure(error: .malformed, envelope: nil))
        }
        return InboundPacket(deliveries: deliveries, decoded: decoded)
    }

    /// The packet the reader thread would deliver for `commands`.
    func packet(_ commands: [RenderCommand], coreOnly: Data = Data(), rawTail: Data = Data(), swiftFailure: DecodedFrameFailure? = nil) -> InboundPacket {
        var payload = Data()
        for command in commands {
            if case .commitFrame = command { payload.append(coreOnly) }
            payload.append(Self.wire(command))
        }
        payload.append(rawTail)
        var framed = Data()
        Self.appendU32(UInt32(payload.count), to: &framed)
        framed.append(payload)
        framed.withUnsafeBytes { framer.push($0) }
        guard case .packet(_, let deliveries) = framer.next() else {
            preconditionFailure("a whole hand-built packet did not frame")
        }
        if let swiftFailure {
            return InboundPacket(deliveries: deliveries, decoded: .failure(swiftFailure))
        }
        let decoded = commands.map { command in
            DecodedCommand(
                command: command, opcode: 0,
                resourceWeight: (try? FrameResourceWeight.measuringOwnedPayload(command)) ?? FrameResourceWeight()
            )
        }
        let frame = DecodedFrame(
            commands: decoded, resourceWeight: .init(),
            metrics: FrameDecodeMetrics(packetBytes: payload.count, bytesCopied: 0, allocations: 0, decodeDuration: .zero, actorHopCount: 0)
        )
        return InboundPacket(deliveries: deliveries, decoded: .frame(frame))
    }

    /// A packet holding a complete keyframe with the required theme.
    static func keyframe(frameSeq: UInt32, generation: UInt32 = 1, _ content: [RenderCommand] = []) -> [RenderCommand] {
        [.beginFrame(frameSeq: frameSeq, baseFrameSeq: 0, generation: generation), .guiTheme(slots: completeTheme())]
            + content + [.commitFrame(frameSeq: frameSeq, seq: 0)]
    }

    /// A packet holding a complete delta against `base`.
    static func delta(frameSeq: UInt32, base: UInt32, generation: UInt32 = 1, _ content: [RenderCommand] = []) -> [RenderCommand] {
        [.beginFrame(frameSeq: frameSeq, baseFrameSeq: base, generation: generation)]
            + content + [.commitFrame(frameSeq: frameSeq, seq: 0)]
    }

    static func completeTheme() -> [(UInt8, UInt8, UInt8, UInt8)] {
        CommandDispatcher.requiredThemeSlots.map { ($0, $0, $0, $0) }
    }

    private static func wire(_ command: RenderCommand) -> Data {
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
        case .guiTheme(let slots):
            data.append(OP_GUI_THEME)
            data.append(UInt8(slots.count))
            for slot in slots { data.append(contentsOf: [slot.slotId, slot.r, slot.g, slot.b]) }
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
        default:
            break
        }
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

    /// A resident `gui_window_content` with `lineCount` plain rows and its `gui_gutter`, which carries authorship when `authorship` is set: `kind` 0 (snapshot), 1 (retain) or 2 (patch). Only the core needs these bytes; Swift gets the window as commands.
    static func authoredWindow(
        windowID: UInt16, epoch: UInt32, lineCount: UInt32, includeContent: Bool = true,
        authorship: (kind: UInt8, base: UInt64, revision: UInt64)?,
        added: [AuthoredRegion] = [], labels: [(unit: UInt64, label: String)]? = nil
    ) -> Data {
        var data = Data()
        if includeContent {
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
        }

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

    /// The chrome a fresh core commits for one keyframe holding `coreOnly`, for renderer tests that draw a hand-built snapshot.
    static func committedChrome(_ coreOnly: Data) -> MingaChromeSnapshot {
        var payload = Data()
        for command in keyframe(frameSeq: 1) {
            if case .commitFrame = command { payload.append(coreOnly) }
            payload.append(wire(command))
        }
        var framed = Data()
        appendU32(UInt32(payload.count), to: &framed)
        framed.append(payload)
        var session = MingaCoreSession()
        let status = session.feedData(framed)
        precondition(status.ok && status.framesCommitted == 1, "the core refused the chrome fixture")
        return session.chromeSnapshot()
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

@MainActor
private final class StatusRecorder {
    var packets: [Data] = []
}
