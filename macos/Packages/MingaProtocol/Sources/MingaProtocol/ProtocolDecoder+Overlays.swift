import Foundation

// The shared Rust core decodes and retains which-key, the picker with its preview, the minibuffer, completion, hover, signature help, the float popup and git status; Swift reads them from its chrome snapshot. These walk their bespoke framing only far enough to step over them, so the core alone decides what they hold and refuses what it cannot read.

/// The size of a `gui_which_key` command.
func coreOwnedWhichKeyCommandSize(data: Data, rest: Int) throws -> Int {
    var cursor = try ByteCursor(data, range: rest..<data.endIndex)
    guard try cursor.readUInt8() != 0 else { return 2 }
    try skipString16(&cursor) // path
    for _ in 0..<(try cursor.readUInt8()) { // crumbs: key, label, path
        try skipString8(&cursor)
        try skipString16(&cursor)
        try skipString16(&cursor)
    }
    try skipString16(&cursor) // count
    try cursor.advance(by: 1) // count tone
    for _ in 0..<(try cursor.readUInt8()) { // hints: key, label
        try skipString8(&cursor)
        try skipString16(&cursor)
    }
    for _ in 0..<(try cursor.readUInt16()) { // entries
        try cursor.advance(by: 1) // kind
        try skipString8(&cursor) // key
        try cursor.advance(by: 5) // codepoint, modifiers
        try skipString16(&cursor) // label
        try skipString16(&cursor) // section
        try skipString16(&cursor) // count
        try cursor.advance(by: 1) // count tone
        try skipString8(&cursor) // platform key
    }
    return cursor.index - rest + 1
}

/// The size of a `gui_picker_preview` command.
func coreOwnedPickerPreviewCommandSize(data: Data, rest: Int) throws -> Int {
    var cursor = try ByteCursor(data, range: rest..<data.endIndex)
    guard try cursor.readUInt8() != 0 else { return 2 }
    for _ in 0..<(try cursor.readUInt16()) {
        for _ in 0..<(try cursor.readUInt8()) {
            try cursor.advance(by: 4) // fg, flags
            try skipString16(&cursor)
        }
    }
    return cursor.index - rest + 1
}

/// The size of a `gui_minibuffer` command.
func coreOwnedMinibufferCommandSize(data: Data, rest: Int) throws -> Int {
    var cursor = try ByteCursor(data, range: rest..<data.endIndex)
    guard try cursor.readUInt8() != 0 else { return 2 }
    try cursor.advance(by: 3) // mode, cursor position
    try skipString8(&cursor) // prompt
    try skipString16(&cursor) // input
    try skipString16(&cursor) // context
    try cursor.advance(by: 2) // selected index
    let candidateCount = Int(try cursor.readUInt16())
    try cursor.advance(by: 2) // total candidates
    for _ in 0..<candidateCount {
        try cursor.advance(by: 1) // match score
        try skipString16(&cursor) // label
        try skipString16(&cursor) // description
        try skipString16(&cursor) // annotation
        try cursor.advance(by: 2 * Int(try cursor.readUInt8())) // match positions
    }
    try cursor.advance(by: 4) // generation
    for _ in 0..<candidateCount { try skipString16(&cursor) } // candidate ids
    return cursor.index - rest + 1
}

private func skipString8(_ cursor: inout ByteCursor) throws {
    try cursor.advance(by: Int(try cursor.readUInt8()))
}

private func skipString16(_ cursor: inout ByteCursor) throws {
    try cursor.advance(by: Int(try cursor.readUInt16()))
}

/// The size of a `gui_completion` command: `visible`, and when it is 1 the anchor, selected offset, items, selected id, counts and generation.
func coreOwnedCompletionCommandSize(data: Data, rest: Int) throws -> Int {
    var cursor = try ByteCursor(data, range: rest..<data.endIndex)
    guard try cursor.readUInt8() == 1 else { return 2 }
    try cursor.advance(by: 6) // anchor row and column, selected offset
    for _ in 0..<(try cursor.readUInt16()) { // items
        try cursor.advance(by: 1) // kind
        try skipString16(&cursor) // label
        try skipString16(&cursor) // detail
        try skipString8(&cursor) // id
        try skipString16(&cursor) // source
        try cursor.advance(by: 4 * Int(try cursor.readUInt8())) // match ranges
    }
    try skipString8(&cursor) // selected item id
    try cursor.advance(by: 13) // total and matched counts, incomplete, generation
    return cursor.index - rest + 1
}

/// The size of a `gui_hover_popup` command.
func coreOwnedHoverPopupCommandSize(data: Data, rest: Int) throws -> Int {
    var cursor = try ByteCursor(data, range: rest..<data.endIndex)
    guard try cursor.readUInt8() != 0 else { return 2 }
    try cursor.advance(by: 7) // anchor row and column, focused, scroll offset
    for _ in 0..<(try cursor.readUInt16()) { // lines
        try cursor.advance(by: 1) // line type
        for _ in 0..<(try cursor.readUInt16()) { // segments
            switch try cursor.readUInt8() {
            case 13: try cursor.advance(by: 4) // syntax colour and flags
            case 14, 15: try cursor.advance(by: 2) // link id
            default: break
            }
            try skipString16(&cursor)
        }
    }
    return cursor.index - rest + 1
}

/// The size of a `gui_signature_help` command.
func coreOwnedSignatureHelpCommandSize(data: Data, rest: Int) throws -> Int {
    var cursor = try ByteCursor(data, range: rest..<data.endIndex)
    guard try cursor.readUInt8() != 0 else { return 2 }
    try cursor.advance(by: 6) // anchor row and column, active signature and parameter
    for _ in 0..<(try cursor.readUInt8()) { // signatures: label, documentation, parameters
        try skipString16(&cursor)
        try skipString16(&cursor)
        for _ in 0..<(try cursor.readUInt8()) {
            try skipString16(&cursor)
            try skipString16(&cursor)
        }
    }
    return cursor.index - rest + 1
}

/// The size of a `gui_float_popup` command.
func coreOwnedFloatPopupCommandSize(data: Data, rest: Int) throws -> Int {
    var cursor = try ByteCursor(data, range: rest..<data.endIndex)
    guard try cursor.readUInt8() != 0 else { return 2 }
    try cursor.advance(by: 4) // width, height
    try skipString16(&cursor) // title
    for _ in 0..<(try cursor.readUInt16()) { try skipString16(&cursor) } // lines
    return cursor.index - rest + 1
}

/// The size of a `gui_git_status` command, which has no length prefix: the header, the entries, the toast (whose fields follow only when `present` is 1), the paths and counts, the panel and commit target ids, and the trailing `empty_list`.
func coreOwnedGitStatusCommandSize(data: Data, rest: Int) throws -> Int {
    var cursor = try ByteCursor(data, range: rest..<data.endIndex)
    try cursor.advance(by: 6) // repo state, syncing, ahead, behind
    try skipString16(&cursor) // branch
    for _ in 0..<(try cursor.readUInt16()) { // entries: path hash, section, status, path
        try cursor.advance(by: 6)
        try skipString16(&cursor)
    }
    if try cursor.readUInt8() == 1 { // toast: level, action, message, id
        try cursor.advance(by: 2)
        try skipString16(&cursor)
        try cursor.advance(by: 8)
    }
    try skipString16(&cursor) // entry base path
    try skipString16(&cursor) // last commit message
    try cursor.advance(by: 23) // stash count, terminal cursor, collapsed sections, panel id, commit target id
    try skipString8(&cursor) // empty list: glyph, title, why, selected, actions
    try skipString16(&cursor)
    try skipString16(&cursor)
    try cursor.advance(by: 1)
    for _ in 0..<(try cursor.readUInt8()) { // action: id, key, label
        try skipString8(&cursor)
        try skipString16(&cursor)
        try skipString16(&cursor)
    }
    return cursor.index - rest + 1
}
