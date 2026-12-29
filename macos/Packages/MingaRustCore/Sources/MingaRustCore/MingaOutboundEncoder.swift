import CMingaMacosCore
import Foundation

/// One frontend-to-BEAM message described for the Rust encoder: the message name and typed, numbered slots.
///
/// `opcode` names the `frontend_to_beam` message, `action` the `gui_action` code when `opcode` is `gui_action`, and `kind` the variant where a message has several. `rust/minga-macos-core/src/outbound.rs` documents which slot holds which field for every message. The Rust core owns field order, widths, length prefixes and framing; this value only carries the fields.
public struct MingaOutboundMessage: Sendable, Equatable {
    public var opcode: UInt8
    public var action: UInt8
    public var kind: UInt8
    public var u8s: [UInt8]
    public var flags: [Bool]
    public var u16s: [UInt16]
    public var i32s: [Int32]
    public var u32s: [UInt32]
    public var u64s: [UInt64]
    public var bytes: [Data]
    public var list: [Data]

    /// Slot capacity per type, matching `MingaOutboundMessage` in `minga_macos_core.h`.
    public static let u8Slots = 4
    public static let flagSlots = 3
    public static let u16Slots = 4
    public static let i32Slots = 2
    public static let u32Slots = 6
    public static let u64Slots = 4
    public static let byteSlots = 4

    /// Creates a message whose unnamed slots are zero or empty.
    public init(
        opcode: UInt8,
        action: UInt8 = 0,
        kind: UInt8 = 0,
        u8s: [UInt8] = [],
        flags: [Bool] = [],
        u16s: [UInt16] = [],
        i32s: [Int32] = [],
        u32s: [UInt32] = [],
        u64s: [UInt64] = [],
        bytes: [Data] = [],
        list: [Data] = []
    ) {
        self.opcode = opcode
        self.action = action
        self.kind = kind
        self.u8s = u8s
        self.flags = flags
        self.u16s = u16s
        self.i32s = i32s
        self.u32s = u32s
        self.u64s = u64s
        self.bytes = bytes
        self.list = list
    }

    /// A `gui_action` (0x07) message.
    public static func guiAction(
        _ action: UInt8,
        kind: UInt8 = 0,
        u8s: [UInt8] = [],
        flags: [Bool] = [],
        u16s: [UInt16] = [],
        i32s: [Int32] = [],
        u32s: [UInt32] = [],
        u64s: [UInt64] = [],
        bytes: [Data] = [],
        list: [Data] = []
    ) -> MingaOutboundMessage {
        MingaOutboundMessage(
            opcode: guiActionOpcode, action: action, kind: kind, u8s: u8s, flags: flags, u16s: u16s,
            i32s: i32s, u32s: u32s, u64s: u64s, bytes: bytes, list: list
        )
    }

    /// The `gui_action` opcode.
    public static let guiActionOpcode: UInt8 = 0x07

    /// Whether every slot array fits the descriptor.
    var fitsSlots: Bool {
        u8s.count <= Self.u8Slots && flags.count <= Self.flagSlots && u16s.count <= Self.u16Slots
            && i32s.count <= Self.i32Slots && u32s.count <= Self.u32Slots && u64s.count <= Self.u64Slots
            && bytes.count <= Self.byteSlots
    }
}

/// Encodes frontend-to-BEAM messages into `{:packet, 4}`-framed `Data` using `minga-wire`.
public enum MingaOutboundEncoder {
    /// Bytes of the `{:packet, 4}` length prefix the encoder writes before every payload.
    public static let packetHeaderBytes = 4

    /// Encodes one message as a `{:packet, 4}` packet, or `nil` when it names no message this frontend sends, holds a value outside a closed vocabulary, or a field does not fit its wire format.
    public static func encode(_ message: MingaOutboundMessage) -> Data? {
        guard message.fitsSlots else { return nil }
        // Borrow every byte slot and list entry for the duration of the FFI call.
        let owned = message.bytes + message.list
        return withBorrowedBytes(owned) { slices -> Data? in
            let empty = CMingaMacosCore.MingaBytes(ptr: nil, len: 0)
            func slot(_ index: Int) -> CMingaMacosCore.MingaBytes {
                index < message.bytes.count ? slices[index] : empty
            }
            let listSlices = Array(slices[message.bytes.count...])
            return listSlices.withUnsafeBufferPointer { listBuffer -> Data? in
                var c = CMingaMacosCore.MingaOutboundMessage()
                c.opcode = message.opcode
                c.action = message.action
                c.kind = message.kind
                c.u8_0 = message.u8s.value(at: 0)
                c.u8_1 = message.u8s.value(at: 1)
                c.u8_2 = message.u8s.value(at: 2)
                c.u8_3 = message.u8s.value(at: 3)
                c.flag_0 = message.flags.value(at: 0)
                c.flag_1 = message.flags.value(at: 1)
                c.flag_2 = message.flags.value(at: 2)
                c.u16_0 = message.u16s.value(at: 0)
                c.u16_1 = message.u16s.value(at: 1)
                c.u16_2 = message.u16s.value(at: 2)
                c.u16_3 = message.u16s.value(at: 3)
                c.i32_0 = message.i32s.value(at: 0)
                c.i32_1 = message.i32s.value(at: 1)
                c.u32_0 = message.u32s.value(at: 0)
                c.u32_1 = message.u32s.value(at: 1)
                c.u32_2 = message.u32s.value(at: 2)
                c.u32_3 = message.u32s.value(at: 3)
                c.u32_4 = message.u32s.value(at: 4)
                c.u32_5 = message.u32s.value(at: 5)
                c.u64_0 = message.u64s.value(at: 0)
                c.u64_1 = message.u64s.value(at: 1)
                c.u64_2 = message.u64s.value(at: 2)
                c.u64_3 = message.u64s.value(at: 3)
                c.bytes_0 = slot(0)
                c.bytes_1 = slot(1)
                c.bytes_2 = slot(2)
                c.bytes_3 = slot(3)
                c.list_ptr = listBuffer.baseAddress
                c.list_len = listBuffer.count
                var out = CMingaMacosCore.MingaByteBuffer()
                guard minga_core_encode_outbound(&c, &out) else { return nil }
                return consumeBytes(out)
            }
        }
    }

    /// Frames an already encoded payload as one `{:packet, 4}` packet, or `nil` when it is empty or over the protocol's packet limit.
    public static func framePacket(_ payload: Data) -> Data? {
        var out = CMingaMacosCore.MingaByteBuffer()
        let ok = payload.withUnsafeBytes { raw in
            minga_core_frame_packet(raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count, &out)
        }
        guard ok else { return nil }
        return consumeBytes(out)
    }

    /// Encodes a `{:packet, 4}`-framed `ready` (0x03) packet with explicit capabilities.
    ///
    /// Pass `protocolVersion = 0` to use `MingaCoreSession.protocolVersion`.
    public static func encodeReady(
        width: UInt16,
        height: UInt16,
        capabilities: MingaCapabilities = .macOSDefault,
        protocolVersion: UInt16 = 0
    ) -> Data? {
        var cCaps = capabilities.cValue
        var out = CMingaMacosCore.MingaByteBuffer()
        guard minga_core_encode_ready(width, height, &cCaps, protocolVersion, &out) else {
            return nil
        }
        return consumeBytes(out)
    }

    /// Encodes a `{:packet, 4}`-framed `ready` (0x03) packet with `text_inset` and echoed `connEpoch`.
    ///
    /// Pass `protocolVersion = 0` to use `MingaCoreSession.protocolVersion`.
    public static func encodeReady(
        width: UInt16,
        height: UInt16,
        capabilities: MingaCapabilities = .macOSDefault,
        protocolVersion: UInt16 = 0,
        textInset: UInt8 = 0,
        connEpoch: UInt32
    ) -> Data? {
        var cCaps = capabilities.cValue
        var out = CMingaMacosCore.MingaByteBuffer()
        guard minga_core_encode_ready_with_epoch(
            width,
            height,
            &cCaps,
            protocolVersion,
            textInset,
            connEpoch,
            &out
        ) else {
            return nil
        }
        return consumeBytes(out)
    }

    /// Encodes a `{:packet, 4}`-framed `key_press` (0x01) packet.
    public static func encodeKey(
        codepoint: UnicodeScalar,
        modifiers: UInt8,
        seq: UInt32,
        offer: UInt64 = 0
    ) -> Data? {
        var out = CMingaMacosCore.MingaByteBuffer()
        guard minga_core_encode_key(codepoint.value, modifiers, seq, offer, &out) else {
            return nil
        }
        return consumeBytes(out)
    }

    /// Encodes a `{:packet, 4}`-framed `resize` (0x02) packet without a text inset.
    public static func encodeResize(width: UInt16, height: UInt16) -> Data? {
        var out = CMingaMacosCore.MingaByteBuffer()
        guard minga_core_encode_resize(width, height, &out) else {
            return nil
        }
        return consumeBytes(out)
    }

    /// Encodes a `{:packet, 4}`-framed `mouse_event` (0x04) packet.
    public static func encodeMouse(
        row: Int16,
        col: Int16,
        button: UInt8,
        modifiers: UInt8,
        eventType: UInt8,
        clickCount: UInt8
    ) -> Data? {
        var out = CMingaMacosCore.MingaByteBuffer()
        guard minga_core_encode_mouse(row, col, button, modifiers, eventType, clickCount, &out) else {
            return nil
        }
        return consumeBytes(out)
    }

    /// Encodes a `{:packet, 4}`-framed `paste_event` (0x06) packet from raw bytes.
    public static func encodePaste(_ bytes: Data) -> Data? {
        var out = CMingaMacosCore.MingaByteBuffer()
        let ok = bytes.withUnsafeBytes { raw in
            let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
            return minga_core_encode_paste(ptr, raw.count, &out)
        }
        guard ok else { return nil }
        return consumeBytes(out)
    }

    /// Encodes a `{:packet, 4}`-framed `paste_event` (0x06) packet from a UTF-8 string.
    public static func encodePaste(_ text: String) -> Data? {
        encodePaste(Data(text.utf8))
    }

    /// Copies every value into one contiguous buffer and hands `body` one borrowed `MingaBytes` per value, in order, valid only inside `body`. One buffer keeps the borrow flat however many list entries a message carries.
    private static func withBorrowedBytes<Result>(
        _ values: [Data],
        _ body: ([CMingaMacosCore.MingaBytes]) -> Result
    ) -> Result {
        var arena = Data()
        arena.reserveCapacity(values.reduce(0) { $0 + $1.count })
        var ranges: [Range<Int>] = []
        ranges.reserveCapacity(values.count)
        for value in values {
            let start = arena.count
            arena.append(value)
            ranges.append(start..<arena.count)
        }
        return arena.withUnsafeBytes { raw in
            let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
            let slices = ranges.map { range in
                CMingaMacosCore.MingaBytes(
                    ptr: range.isEmpty ? nil : base.map { $0 + range.lowerBound },
                    len: range.count
                )
            }
            return body(slices)
        }
    }

    private static func consumeBytes(_ buffer: CMingaMacosCore.MingaByteBuffer) -> Data {
        defer { minga_core_free_bytes(buffer) }
        guard let ptr = buffer.ptr, buffer.len > 0 else {
            return Data()
        }
        return Data(bytes: ptr, count: Int(buffer.len))
    }
}

private extension Array where Element: ExpressibleByIntegerLiteral {
    func value(at index: Int) -> Element { index < count ? self[index] : 0 }
}

private extension Array where Element == Bool {
    func value(at index: Int) -> Bool { index < count ? self[index] : false }
}
