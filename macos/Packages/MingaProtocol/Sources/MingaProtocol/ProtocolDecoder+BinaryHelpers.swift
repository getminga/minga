import Foundation


struct BoundedSection {
    let id: UInt8
    let start: Int
    let end: Int
}

func readSection16(_ data: Data, at offset: Int, containingEnd: Int) throws -> BoundedSection {
    var container = try ByteCursor(data, range: offset..<containingEnd)
    let id = try container.readUInt8()
    let length = Int(try container.readUInt16())
    let payload = try container.readSubcursor(count: length)
    return BoundedSection(id: id, start: payload.offset, end: payload.offset + payload.remaining)
}

func readSection32(_ data: Data, at offset: Int, containingEnd: Int) throws -> BoundedSection {
    var container = try ByteCursor(data, range: offset..<containingEnd)
    let id = try container.readUInt8()
    let length = Int(try container.readUInt32())
    let payload = try container.readSubcursor(count: length)
    return BoundedSection(id: id, start: payload.offset, end: payload.offset + payload.remaining)
}

func decodeUTF8(_ data: Data) throws -> String? {
    var cursor = ByteCursor(data)
    try FrameDecodeAccounting.reserve(.ownedUTF8Bytes, cursor.remaining)
    let bytes = try cursor.readSlice(count: cursor.remaining)
    return String(bytes: bytes, encoding: .utf8)
}

func readRequiredUTF8(_ data: Data.SubSequence) throws -> String {
    guard let string = try decodeUTF8(data) else {
        throw ProtocolDecodeError.malformed
    }
    return string
}

func readString8(data: Data, pos: inout Int, end: Int) throws -> String {
    guard pos + 1 <= end else { throw ProtocolDecodeError.malformed }
    let len = Int(data[pos])
    pos += 1
    guard pos + len <= end else { throw ProtocolDecodeError.malformed }
    let string = try readRequiredUTF8(data[pos..<(pos + len)])
    pos += len
    return string
}

func readString16(data: Data, pos: inout Int, end: Int) throws -> String {
    guard pos + 2 <= end else { throw ProtocolDecodeError.malformed }
    let len = Int(try readU16(data, pos))
    pos += 2
    guard pos + len <= end else { throw ProtocolDecodeError.malformed }
    let string = try readRequiredUTF8(data[pos..<(pos + len)])
    pos += len
    return string
}

func readRequiredString16(data: Data, pos: inout Int, end: Int) throws -> String {
    guard end >= pos + 2 else { throw ProtocolDecodeError.malformed }
    let length = Int(try readU16(data, pos))
    guard end >= pos + 2 + length else { throw ProtocolDecodeError.malformed }
    let value = try readRequiredUTF8(data[(pos + 2)..<(pos + 2 + length)])
    pos += 2 + length
    return value
}

func readCellRect(_ data: Data, _ offset: Int, _ end: Int) throws -> GUICellRect {
    guard offset + 8 <= end else { throw ProtocolDecodeError.malformed }
    return GUICellRect(
        row: try readU16(data, offset),
        col: try readU16(data, offset + 2),
        width: try readU16(data, offset + 4),
        height: try readU16(data, offset + 6)
    )
}

/// The size of a command the shared Rust core owns, framed as `opcode(1) + payload_length(2) + payload`, checked against the packet without reading the payload.
func coreOwnedLength16CommandSize(data: Data, rest: Int) throws -> Int {
    guard data.count >= rest + 2 else { throw ProtocolDecodeError.malformed }
    let payloadLength = Int(try readU16(data, rest))
    guard data.count >= rest + 2 + payloadLength else { throw ProtocolDecodeError.malformed }
    return 3 + payloadLength
}

/// The size of a command the shared Rust core owns, framed as `opcode(1) + section_count(1)` and that many `id(1) + length(2) + body` sections (`gui_agent_chat`), checked against the packet without reading the sections.
func coreOwnedSectioned16CommandSize(data: Data, rest: Int) throws -> Int {
    var cursor = try ByteCursor(data, range: rest..<data.endIndex)
    for _ in 0..<(try cursor.readUInt8()) {
        try cursor.advance(by: 1)
        try cursor.advance(by: Int(try cursor.readUInt16()))
    }
    return cursor.index - rest + 1
}

/// The size of a `gui_theme` command, which the shared Rust core owns: `opcode(1) + count(1)` and `count` four-byte slots, checked against the packet without reading them.
func coreOwnedThemeCommandSize(data: Data, rest: Int) throws -> Int {
    var cursor = try ByteCursor(data, range: rest..<data.endIndex)
    let count = Int(try cursor.readUInt8())
    try cursor.advance(by: count * 4)
    return 2 + count * 4
}

/// The size of a command the shared Rust core owns whose framing the schema declares, from the generated `commandSize`, so its framing has one source.
func coreOwnedSchemaCommandSize(data: Data, offset: Int) throws -> Int {
    switch commandSize(data[offset...]) {
    case .sized(let size): return size
    case .incomplete: throw ProtocolDecodeError.insufficientData
    case .custom, .unknown: throw ProtocolDecodeError.malformed
    }
}

func readU16(_ data: Data, _ offset: Int) throws -> UInt16 {
    var cursor = try checkedCursor(data, offset: offset, count: 2)
    return try cursor.readUInt16()
}

func readU24(_ data: Data, _ offset: Int) throws -> UInt32 {
    var cursor = try checkedCursor(data, offset: offset, count: 3)
    return UInt32(try cursor.readUInt8()) << 16 |
           UInt32(try cursor.readUInt8()) << 8 |
           UInt32(try cursor.readUInt8())
}

func readU32(_ data: Data, _ offset: Int) throws -> UInt32 {
    var cursor = try checkedCursor(data, offset: offset, count: 4)
    return try cursor.readUInt32()
}

func readU64(_ data: Data, _ offset: Int) throws -> UInt64 {
    var cursor = try checkedCursor(data, offset: offset, count: 8)
    return try cursor.readUInt64()
}

func checkedCursor(_ data: Data, offset: Int, count: Int) throws -> ByteCursor {
    guard offset >= data.startIndex,
          count >= 0,
          offset <= data.endIndex,
          count <= data.endIndex - offset else {
        throw ProtocolDecodeError.outOfBounds(
            offset: max(data.startIndex, min(offset, data.endIndex)),
            required: max(count, 0),
            remaining: offset <= data.endIndex ? max(data.endIndex - max(offset, data.startIndex), 0) : 0
        )
    }
    return try ByteCursor(data, range: offset..<(offset + count))
}
