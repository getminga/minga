import Foundation
import MingaCore
import MingaProtocol
import MingaRustCore
import MingaUI

/// Settles hand-built frames through the shared Rust core, the production commit authority. Each packet goes to the core as bytes and to Swift as decoded commands, as the reader thread delivers it. Only the commands the core reads for identity, theme and shell effects are encoded; Swift-only content (menus, windows) reaches Swift alone, which the core accepts because it does not judge that content.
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
        rawTail: Data = Data(), swiftFailure: DecodedFrameFailure? = nil, connectionID: UInt64? = nil
    ) {
        let packet = packet(commands, rawTail: rawTail, swiftFailure: swiftFailure)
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
    func packet(_ commands: [RenderCommand], rawTail: Data = Data(), swiftFailure: DecodedFrameFailure? = nil) -> InboundPacket {
        var payload = Data()
        for command in commands { payload.append(Self.wire(command)) }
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
}

@MainActor
private final class StatusRecorder {
    var packets: [Data] = []
}
