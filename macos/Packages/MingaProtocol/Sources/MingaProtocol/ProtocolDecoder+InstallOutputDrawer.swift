import Foundation

// The install output drawer (0xBA), which Swift still decodes until the shared Rust core holds it (#5804).

func decodeGUIInstallOutputDrawerCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    guard data.count >= rest + 4 else { throw ProtocolDecodeError.malformed }
    let payloadLength = Int(try readU32(data, rest))
    let start = rest + 4
    let end = start + payloadLength
    guard end <= data.count else { throw ProtocolDecodeError.malformed }
    let (fields, next) = try GeneratedProtocol.decodeGuiInstallOutputDrawerFields(data, start, end)
    try FrameDecodeAccounting.reserve(.arrayEntries, fields.lines.count)
    guard next == end, installOutputDrawerIsWellFormed(fields) else { throw ProtocolDecodeError.malformed }
    let hints = fields.hints.compactMap { hint in
        Wire.InstallOutputDrawer.Hint.Action(rawValue: hint.action.rawValue).map {
            Wire.InstallOutputDrawer.Hint(action: $0, key: hint.key, label: hint.label)
        }
    }
    let drawer = Wire.InstallOutputDrawer(
        offer: fields.offer, focused: fields.focused != 0, name: fields.name,
        stage: Wire.InstallOutputDrawer.Stage(rawValue: fields.stage.rawValue) ?? .waiting,
        stageLabel: fields.stageLabel, caption: fields.caption, hints: hints, follow: fields.follow != 0,
        selectedID: fields.selectedID, markedID: fields.markedID, replaceLines: fields.replaceLines != 0,
        firstRetainedID: fields.firstRetainedID,
        lines: try installOutputLines(data, start..<end, count: fields.lines.count)
    )
    return (.guiInstallOutputDrawer(drawer), 5 + payloadLength)
}

/// The drawer's lines read again with invalid UTF-8 drawn as U+FFFD, as 0xBA requires: a line is the bytes the
/// installer wrote, and the generated reader would blank a line that is not valid UTF-8. The generated reader has
/// already checked the framing and accounted for the bytes, so this only walks to the lines and decodes their text.
private func installOutputLines(_ data: Data, _ payload: Range<Int>, count: Int) throws -> [Wire.InstallOutputLine] {
    var cursor = try ByteCursor(data, range: payload)
    func skipString16() throws { _ = try cursor.readSlice(count: Int(try cursor.readUInt16())) }
    _ = try cursor.readSlice(count: 9) // offer, focused
    try skipString16() // name
    _ = try cursor.readUInt8() // stage
    try skipString16() // stage_label
    try skipString16() // caption
    for _ in 0..<Int(try cursor.readUInt8()) {
        _ = try cursor.readUInt8() // action
        _ = try cursor.readSlice(count: Int(try cursor.readUInt8())) // key
        try skipString16() // label
    }
    _ = try cursor.readSlice(count: 1 + 4 + 4 + 1 + 4) // follow, selected_id, marked_id, replace_lines, first_retained_id
    guard Int(try cursor.readUInt32()) == count else { throw ProtocolDecodeError.malformed }
    var lines: [Wire.InstallOutputLine] = []
    lines.reserveCapacity(count)
    for _ in 0..<count {
        let id = try cursor.readUInt32()
        let bytes = try cursor.readSlice(count: Int(try cursor.readUInt16()))
        lines.append(Wire.InstallOutputLine(id: id, text: String(decoding: bytes, as: UTF8.self)))
    }
    return lines
}

/// What one packet can be checked for on its own (docs/GUI_PROTOCOL.md 0xBA): flags are 0 or 1, the hidden drawer is
/// empty, a drawer has at most one close and one retry hint, and the lines are consecutive ids from 1 up, starting at
/// `first_retained_id` in a replacement. Whether an append continues the lines the frontend holds is the frame
/// transaction's check.
private func installOutputDrawerIsWellFormed(_ fields: GeneratedProtocol.GuiInstallOutputDrawerFields) -> Bool {
    guard fields.focused <= 1, fields.follow <= 1, fields.replaceLines <= 1, fields.lines.count <= 10_000 else {
        return false
    }
    if fields.offer == 0 {
        return fields.replaceLines == 1 && fields.focused == 0 && fields.name.isEmpty && fields.stage == .waiting
            && fields.stageLabel.isEmpty && fields.caption.isEmpty && fields.hints.isEmpty && fields.follow == 0
            && fields.selectedID == 0 && fields.markedID == 0 && fields.firstRetainedID == 0 && fields.lines.isEmpty
    }
    let actions = fields.hints.map(\.action)
    guard fields.firstRetainedID > 0, actions.count <= 2, Set(actions).count == actions.count,
          !actions.contains(.select),
          fields.markedID == 0 || fields.stage == .failed else {
        return false
    }
    guard let first = fields.lines.first else { return true }
    guard first.id >= fields.firstRetainedID,
          fields.replaceLines == 0 || first.id == fields.firstRetainedID else {
        return false
    }
    return zip(fields.lines, fields.lines.dropFirst()).allSatisfy { $0.id != .max && $1.id == $0.id + 1 }
}
