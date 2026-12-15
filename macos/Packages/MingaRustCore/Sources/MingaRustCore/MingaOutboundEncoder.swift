import CMingaMacosCore
import Foundation

/// Encodes frontend-to-BEAM messages into `{:packet, 4}`-framed `Data` using `minga-wire`.
public enum MingaOutboundEncoder {
    /// Encodes a `{:packet, 4}`-framed `ready` (0x03) packet.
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

    /// Encodes a `{:packet, 4}`-framed `resize` (0x02) packet.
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

    /// Encodes a `{:packet, 4}`-framed `scroll_batch` (0x09) packet.
    public static func encodeScroll(
        windowID: UInt16,
        deltaRows: Int16,
        direction: ScrollDirection,
        flags: UInt8 = 0,
        seq: UInt32 = 0,
        anchorLine: UInt32 = 0,
        anchorOffset: UInt16 = 0,
        bufferSequence: UInt64 = 0,
        authoritativeScrollSeq: UInt32 = 0,
        foldGeneration: UInt32 = 0
    ) -> Data? {
        var out = CMingaMacosCore.MingaByteBuffer()
        guard minga_core_encode_scroll(
            windowID,
            deltaRows,
            direction.rawValue,
            flags,
            seq,
            anchorLine,
            anchorOffset,
            bufferSequence,
            authoritativeScrollSeq,
            foldGeneration,
            &out
        ) else {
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

    /// Encodes a `{:packet, 4}`-framed `gui_action` (0x07) packet.
    public static func encodeGuiAction(_ action: MingaGuiAction) -> Data? {
        switch action {
        case .togglePanel(let panel):
            return encodeAction(code: 0x07, u8A: panel)
        case .openFile(let path):
            return encodeActionWithBytes(code: 0x0C, bytesA: Data(path.utf8))
        case .fileTreeCollapseAll:
            return encodeAction(code: 0x0F)
        case .fileTreeRefresh:
            return encodeAction(code: 0x10)
        case .executeCommand(let name):
            return encodeActionWithBytes(code: 0x16, bytesA: Data(name.utf8))
        case .scrollToLine(let windowID, let generation, let line):
            return encodeAction(code: 0x2F, u64A: generation, u32A: line, u16A: windowID)
        case .foldToggleAtLine(let windowID, let generation, let bufferLine):
            return encodeAction(code: 0x41, u64A: generation, u32A: bufferLine, u16A: windowID)
        case .focusWindow(let windowID, let generation):
            return encodeAction(code: 0x64, u64A: generation, u16A: windowID)
        case .paneRowFit(let windowID, let generation, let rows):
            return encodeAction(code: 0x86, u64A: generation, u16A: windowID, u16B: rows)
        case .pickerQueryChanged(let generation, let editSeq, let query):
            return encodeActionWithBytes(
                code: 0x5F,
                u32A: generation,
                u32B: editSeq,
                bytesA: Data(query.utf8)
            )
        case .pickerItemActivate(let activationGeneration, let activationID):
            return encodeAction(code: 0x60, u32A: activationGeneration, u32B: activationID)
        case .pickerFit(let generation, let rows):
            return encodeAction(code: 0x70, u32A: generation, u16A: rows)
        case .searchQuery(let sessionID, let editSeq, let query, let flags):
            return encodeActionWithBytes(
                code: 0x51,
                u32A: sessionID,
                u32B: editSeq,
                u8A: flags,
                bytesA: Data(query.utf8)
            )
        case .searchNext:
            return encodeAction(code: 0x52)
        case .searchPrev:
            return encodeAction(code: 0x53)
        case .searchDismiss:
            return encodeAction(code: 0x56)
        case .fontSizeAdjust(let adjustment):
            return encodeAction(code: 0x4E, subKind: adjustment.rawValue)
        case .cmdCopy:
            return encodeAction(code: 0x36)
        case .cmdCut:
            return encodeAction(code: 0x37)
        case .systemWillSleep:
            return encodeAction(code: 0x34)
        case .systemDidWake:
            return encodeAction(code: 0x35)
        }
    }

    private static func encodeAction(
        code: UInt8,
        subKind: UInt8 = 0,
        u64A: UInt64 = 0,
        u64B: UInt64 = 0,
        u32A: UInt32 = 0,
        u32B: UInt32 = 0,
        i32A: Int32 = 0,
        u16A: UInt16 = 0,
        u16B: UInt16 = 0,
        u16C: UInt16 = 0,
        u8A: UInt8 = 0,
        flagA: Bool = false
    ) -> Data? {
        var cAction = CMingaMacosCore.MingaGuiAction(
            action_code: code,
            sub_kind: subKind,
            u64_a: u64A,
            u64_b: u64B,
            u32_a: u32A,
            u32_b: u32B,
            i32_a: i32A,
            u16_a: u16A,
            u16_b: u16B,
            u16_c: u16C,
            u8_a: u8A,
            flag_a: flagA,
            bytes_a_ptr: nil,
            bytes_a_len: 0,
            bytes_b_ptr: nil,
            bytes_b_len: 0,
            bytes_c_ptr: nil,
            bytes_c_len: 0
        )
        var out = CMingaMacosCore.MingaByteBuffer()
        guard minga_core_encode_gui_action(&cAction, &out) else {
            return nil
        }
        return consumeBytes(out)
    }

    private static func encodeActionWithBytes(
        code: UInt8,
        subKind: UInt8 = 0,
        u64A: UInt64 = 0,
        u32A: UInt32 = 0,
        u32B: UInt32 = 0,
        u16A: UInt16 = 0,
        u8A: UInt8 = 0,
        bytesA: Data
    ) -> Data? {
        var out = CMingaMacosCore.MingaByteBuffer()
        let ok = bytesA.withUnsafeBytes { raw in
            var cAction = CMingaMacosCore.MingaGuiAction(
                action_code: code,
                sub_kind: subKind,
                u64_a: u64A,
                u64_b: 0,
                u32_a: u32A,
                u32_b: u32B,
                i32_a: 0,
                u16_a: u16A,
                u16_b: 0,
                u16_c: 0,
                u8_a: u8A,
                flag_a: false,
                bytes_a_ptr: raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                bytes_a_len: raw.count,
                bytes_b_ptr: nil,
                bytes_b_len: 0,
                bytes_c_ptr: nil,
                bytes_c_len: 0
            )
            return minga_core_encode_gui_action(&cAction, &out)
        }
        guard ok else { return nil }
        return consumeBytes(out)
    }

    private static func consumeBytes(_ buffer: CMingaMacosCore.MingaByteBuffer) -> Data {
        defer { minga_core_free_bytes(buffer) }
        guard let ptr = buffer.ptr, buffer.len > 0 else {
            return Data()
        }
        return Data(bytes: ptr, count: Int(buffer.len))
    }
}
