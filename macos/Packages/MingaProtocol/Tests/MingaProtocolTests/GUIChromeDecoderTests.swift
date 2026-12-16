/// Protocol decoder tests for all GUI chrome opcodes (0x70-0x7E).
///
/// These verify that the Swift decoder correctly parses binary payloads
/// matching the BEAM's wire format. Each test builds a binary payload,
/// decodes it, and asserts field values.
///
/// Pattern follows WindowContentTests.swift. No @testable import needed
/// because Sources are compiled directly into the test target.

import Testing
import Foundation
import MingaProtocol

// MARK: - Binary builder helpers

/// Appends a big-endian UInt16 to a Data buffer.
private func appendU16(_ data: inout Data, _ value: UInt16) {
    data.append(UInt8(value >> 8))
    data.append(UInt8(value & 0xFF))
}

/// Appends a big-endian UInt32 to a Data buffer.
private func appendU32(_ data: inout Data, _ value: UInt32) {
    data.append(UInt8((value >> 24) & 0xFF))
    data.append(UInt8((value >> 16) & 0xFF))
    data.append(UInt8((value >> 8) & 0xFF))
    data.append(UInt8(value & 0xFF))
}

/// Appends a 24-bit big-endian integer to a Data buffer.
private func appendU24(_ data: inout Data, _ value: UInt32) {
    data.append(UInt8((value >> 16) & 0xFF))
    data.append(UInt8((value >> 8) & 0xFF))
    data.append(UInt8(value & 0xFF))
}

/// Appends a length-prefixed UTF-8 string with a UInt16 length prefix.
private func appendString16(_ data: inout Data, _ string: String) {
    let utf8 = Array(string.utf8)
    appendU16(&data, UInt16(utf8.count))
    data.append(contentsOf: utf8)
}

/// Appends a length-prefixed UTF-8 string with a UInt8 length prefix.
private func appendString8(_ data: inout Data, _ string: String) {
    let utf8 = Array(string.utf8)
    data.append(UInt8(utf8.count))
    data.append(contentsOf: utf8)
}

/// Appends 3 bytes of RGB color.
private func appendRGB(_ data: inout Data, _ r: UInt8, _ g: UInt8, _ b: UInt8) {
    data.append(r)
    data.append(g)
    data.append(b)
}

// MARK: - Section builder helper (shared by all sectioned format tests)

/// Builds a section envelope: id(1) + len(2, big-endian) + payload
private func buildSectionData(_ id: UInt8, _ payload: Data) -> Data {
    var section = Data()
    section.append(id)
    appendU16(&section, UInt16(payload.count))
    section.append(payload)
    return section
}

// MARK: - gui_theme (0x74)

@Suite("GUI Theme Step-Over")
struct GUIThemeDecoderTests {
    @Test("gui_theme is stepped over by its slot count; the shared Rust core commits the theme")
    func themeStepsOver() throws {
        var data = Data([OP_GUI_THEME, 3])
        data.append(contentsOf: [0x01, 0x28, 0x2C, 0x34])
        data.append(contentsOf: [0x02, 0xBB, 0xC2, 0xCF])
        data.append(contentsOf: [0x40, 0x51, 0xAF, 0xEF])

        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == 1 + 1 + 3 * 4)
        #expect(cmd == nil)

        let (empty, emptySize) = try decodeCommand(data: Data([OP_GUI_THEME, 0]), offset: 0)
        #expect(emptySize == 2)
        #expect(empty == nil)
    }
}

// MARK: - retired gui_tab_bar (0x71)

@Suite("Retired GUI Tab Bar Opcode")
struct RetiredGUITabBarDecoderTests {
    @Test("0x71 no longer decodes, because the tab strip was removed")
    func retiredTabBarOpcodeIsUnknown() {
        let data = Data([0x71, 0, 0])
        #expect(throws: ProtocolDecodeError.self) {
            try decodeCommand(data: data, offset: 0)
        }
    }
}

// MARK: - gui_completion (0x73)

// The shared Rust core decodes completion and its selection; Swift steps over them by their framing (SwiftRustDifferentialTests covers what the core reads from them).
@Suite("GUI Completion Step-Over")
struct GUICompletionDecoderTests {
    @Test("gui_completion with items is stepped over by its framing")
    func decodeVisible() throws {
        var data = Data()
        data.append(OP_GUI_COMPLETION)
        data.append(1) // visible
        appendU16(&data, 5) // anchorRow
        appendU16(&data, 10) // anchorCol
        appendU16(&data, 0) // selectedIndex
        appendU16(&data, 2) // itemCount

        // Item 1
        data.append(1) // kind
        appendString16(&data, "def") // label
        appendString16(&data, "keyword") // detail
        appendString8(&data, "def-id") // stable id
        appendString16(&data, "elixir-ls") // source
        data.append(1) // match range count
        appendU16(&data, 0)
        appendU16(&data, 3)

        // Item 2
        data.append(6) // kind (variable)
        appendString16(&data, "my_var") // label
        appendString16(&data, "String.t()") // detail
        appendString8(&data, "var-id") // stable id
        appendString16(&data, "elixir-ls") // source
        data.append(0) // match range count

        appendString8(&data, "def-id")
        appendU32(&data, 200)
        appendU32(&data, 2)
        data.append(1)
        appendU32(&data, 9)

        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(cmd == nil && size == data.count)
        // One byte short of the generation is truncated, not a shorter command.
        #expect(throws: ProtocolDecodeError.self) {
            try decodeCommand(data: Data(data.dropLast()), offset: 0)
        }
    }

    @Test("gui_completion_selection with styled documentation is stepped over by its length")
    func decodeStyledDocumentation() throws {
        var payload = Data()
        appendU32(&payload, 9)
        appendString8(&payload, "def-id")
        var lines = Data()
        appendU16(&lines, 1) // line count
        lines.append(0) // text line
        appendU16(&lines, 1) // segment count
        lines.append(1) // bold
        appendString16(&lines, "Type:")
        appendU16(&payload, UInt16(lines.count)) // documentation field length
        payload.append(lines)
        var data = Data([OP_GUI_COMPLETION_SELECTION])
        appendU16(&data, UInt16(payload.count))
        data.append(payload)

        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == data.count)

        #expect(cmd == nil)
    }

    @Test("A hidden gui_completion is two bytes")
    func decodeHidden() throws {
        let data = Data([OP_GUI_COMPLETION, 0])

        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == 2)

        #expect(cmd == nil)
    }
}

// MARK: - gui_gutter_sep (0x79)

@Suite("GUI Gutter Separator Decoder")
struct GUIGutterSepDecoderTests {
    @Test("Decode gui_gutter_sep")
    func decodeGutterSep() throws {
        var data = Data()
        data.append(OP_GUI_GUTTER_SEP)
        appendU16(&data, 4) // col
        appendRGB(&data, 0x3F, 0x44, 0x4A)

        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == 6)

        guard case .guiGutterSeparator(let col, let r, let g, let b) = cmd else {
            Issue.record("Expected .guiGutterSeparator"); return
        }
        #expect(col == 4)
        #expect(r == 0x3F)
        #expect(g == 0x44)
        #expect(b == 0x4A)
    }
}

// MARK: - gui_cursorline (0x7A)

@Suite("GUI Cursorline Decoder")
struct GUICursorlineDecoderTests {
    @Test("Decode gui_cursorline")
    func decodeCursorline() throws {
        var data = Data()
        data.append(OP_GUI_CURSORLINE)
        appendU16(&data, 12) // row
        appendRGB(&data, 0x2C, 0x32, 0x3C)

        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == 6)

        guard case .guiCursorline(let row, let r, let g, let b) = cmd else {
            Issue.record("Expected .guiCursorline"); return
        }
        #expect(row == 12)
        #expect(r == 0x2C)
        #expect(g == 0x32)
        #expect(b == 0x3C)
    }
}

// MARK: - gui_observatory (0x9A) and gui_file_tree (0x93, 0x94)

// The shared Rust core decodes the Observatory and the file tree with its selection; Swift steps over them by their length (SwiftRustDifferentialTests covers what the core reads from them).
@Suite("GUI Observatory and File Tree Step-Over")
struct GUIObservatoryFileTreeStepOverTests {
    @Test("gui_observatory, gui_file_tree and gui_file_tree_selection are stepped over by their length, whatever the payload holds")
    func steppedOverByLength() throws {
        for (opcode, payload) in [
            (OP_GUI_OBSERVATORY, Data([0x01, 0x00, 0x03, 1, 0, 2])),
            (OP_GUI_FILE_TREE, Data([4, 0x03, 3, 0xAA])),
        ] {
            var data = Data([opcode])
            appendU32(&data, UInt32(payload.count))
            data.append(payload)
            let (cmd, size) = try decodeCommand(data: data, offset: 0)
            #expect(cmd == nil && size == data.count)
        }
        var selection = Data([0x01])
        appendU32(&selection, 7)
        appendString16(&selection, "/project/lib/editor.ex")
        var data = Data([OP_GUI_FILE_TREE_SELECTION])
        appendU16(&data, UInt16(selection.count))
        data.append(selection)
        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(cmd == nil && size == data.count)
    }

    @Test("A length past the packet is truncated, not a shorter command")
    func rejectTruncatedPayload() throws {
        for opcode in [OP_GUI_OBSERVATORY, OP_GUI_FILE_TREE] {
            var data = Data([opcode])
            appendU32(&data, 4)
            data.append(contentsOf: [0x01, 0x00])
            #expect(throws: ProtocolDecodeError.self) {
                _ = try decodeCommand(data: data, offset: 0)
            }
        }
    }
}

// MARK: - gui_gutter (0x7B)

@Suite("GUI Gutter Decoder")
struct GUIGutterDecoderTests {
    @Test("Decode gui_gutter with entries (sectioned)")
    func decodeGutter() throws {
        // Section 0x01: Window
        var window = Data()
        appendU16(&window, 1) // windowId
        appendU16(&window, 0) // contentRow
        appendU16(&window, 5) // contentCol
        appendU16(&window, 24) // contentHeight
        window.append(1) // isActive
        appendU16(&window, 80) // contentWidth

        // Section 0x02: Config
        var config = Data()
        appendU32(&config, 10) // cursorLine
        config.append(0) // lineNumberStyle = hybrid
        config.append(4) // lineNumberWidth
        config.append(1) // signColWidth

        // Section 0x03: Entries
        var entries = Data()
        appendU16(&entries, 4) // entry count
        // Entry 1
        appendU32(&entries, 8); entries.append(0); entries.append(1); appendU32(&entries, UInt32.max) // normal, gitAdded, no fold range
        // Entry 2
        appendU32(&entries, 9); entries.append(1); entries.append(0); appendU32(&entries, 14) // foldStart, none, fold end
        // Entry 3
        appendU32(&entries, 10); entries.append(3); entries.append(2); appendU32(&entries, UInt32.max) // wrapContinuation, gitModified, no fold range
        // Entry 4
        appendU32(&entries, 11); entries.append(5); entries.append(9); appendU32(&entries, UInt32.max) // blank, gitRemoved, no fold range

        var data = Data()
        data.append(OP_GUI_GUTTER)
        data.append(3) // section_count
        data.append(contentsOf: buildSectionData(0x01, window))
        data.append(contentsOf: buildSectionData(0x02, config))
        data.append(contentsOf: buildSectionData(0x03, entries))

        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == data.count)

        guard case .guiGutter(let gutterData) = cmd else {
            Issue.record("Expected .guiGutter"); return
        }

        #expect(gutterData.windowId == 1)
        #expect(gutterData.contentCol == 5)
        #expect(gutterData.contentHeight == 24)
        #expect(gutterData.isActive == true)
        #expect(gutterData.contentWidth == 80)
        #expect(gutterData.cursorLine == 10)
        #expect(gutterData.lineNumberStyle == .hybrid)
        #expect(gutterData.lineNumberWidth == 4)
        #expect(gutterData.signColWidth == 1)
        let decodedEntries = try #require(gutterData.replacementEntries)
        #expect(decodedEntries.count == 4)
        #expect(decodedEntries[0].bufLine == 8)
        #expect(decodedEntries[0].signType == .gitAdded)
        #expect(decodedEntries[1].displayType == .foldStart)
        #expect(decodedEntries[1].foldEndLine == 14)
        #expect(decodedEntries[2].displayType == .wrapContinuation)
        #expect(decodedEntries[2].signType == .gitModified)
        #expect(decodedEntries[3].displayType == .blank)
        #expect(decodedEntries[3].signType == .gitRemoved)
    }

    @Test("A gui_gutter window section without content_width is malformed, as the core's generated decoder reads it")
    func gutterWindowSectionWithoutWidthIsMalformed() throws {
        var window = Data()
        appendU16(&window, 1)
        appendU16(&window, 0)
        appendU16(&window, 5)
        appendU16(&window, 24)
        window.append(1)

        var config = Data()
        appendU32(&config, 10)
        config.append(0)
        config.append(4)
        config.append(1)

        var entries = Data()
        appendU16(&entries, 1)
        appendU32(&entries, 8); entries.append(0); entries.append(1); appendU32(&entries, UInt32.max)

        var data = Data()
        data.append(OP_GUI_GUTTER)
        data.append(3)
        data.append(contentsOf: buildSectionData(0x01, window))
        data.append(contentsOf: buildSectionData(0x02, config))
        data.append(contentsOf: buildSectionData(0x03, entries))

        #expect(throws: ProtocolDecodeError.self) { _ = try decodeCommand(data: data, offset: 0) }
    }

    @Test("Decode resident gutter replacement and retain transitions")
    func decodeResidentGutterTransitions() throws {
        let replacement = try decodeCommand(
            data: residentGutterData(epoch: 7, lineCount: 100, retain: false, overrides: [
                Wire.GutterEntry(bufLine: 42, displayType: .foldStart, signType: .gitModified)
            ]),
            offset: 0
        ).0
        guard case .guiGutter(let replacementUpdate) = replacement,
              case .replace(let entries) = replacementUpdate.entryUpdate else {
            Issue.record("Expected resident replacement")
            return
        }
        #expect(entries.count == 100)
        #expect(entries[0].bufLine == 0)
        #expect(entries[0].displayType == .normal)
        #expect(entries[0].signType == .none)
        #expect(entries[42].displayType == .foldStart)
        #expect(entries[42].signType == .gitModified)

        let retain = try decodeCommand(
            data: residentGutterData(epoch: 7, lineCount: 100, retain: true),
            offset: 0
        ).0
        guard case .guiGutter(let retainUpdate) = retain,
              case .retainResident(let identity) = retainUpdate.entryUpdate else {
            Issue.record("Expected resident retain")
            return
        }
        #expect(identity == Wire.ResidentGutterIdentity(contentEpoch: 7, lineCount: 100))
    }

    @Test("A cursor diagnostic belongs to an active gutter and a valid source line")
    func cursorDiagnosticOwnership() throws {
        let cases: [(active: Bool, lineCount: UInt32, valid: Bool)] = [
            (true, 11, true), (false, 11, false), (true, 10, false),
        ]
        for (active, lineCount, valid) in cases {
            var data = residentGutterData(epoch: 7, lineCount: lineCount, retain: true, active: active)
            var message = Data()
            appendString16(&message, "Probe: unused")
            data[1] += 1
            data.append(contentsOf: buildSectionData(0x09, message))

            if valid {
                guard case .guiGutter(let update) = try decodeCommand(data: data, offset: 0).0 else {
                    Issue.record("Expected cursor diagnostic gutter")
                    return
                }
                #expect(update.cursorDiagnostic == "Probe: unused")
            } else {
                #expect(throws: ProtocolDecodeError.self) {
                    _ = try decodeCommand(data: data, offset: 0)
                }
            }
        }
    }

    @Test("The diagnostic overview decodes in chunks and is retained only by the committed revision")
    func decodeDiagnosticOverview() throws {
        func header(_ revision: UInt8, retain: Bool) -> (UInt8, Data) {
            (0x0A, Data([0, 0, 0, 0, 0, 0, 0, revision, retain ? 1 : 0]))
        }
        func marks(_ pairs: [(UInt8, UInt8)]) -> (UInt8, Data) {
            var body = Data([0, UInt8(pairs.count)])
            for (line, severity) in pairs { body.append(contentsOf: [0, 0, 0, line, severity]) }
            return (0x0B, body)
        }
        func decode(_ sections: [(UInt8, Data)]) throws -> Wire.WindowGutterUpdate {
            var data = residentGutterData(epoch: 7, lineCount: 100, retain: false, overrides: [])
            data[1] += UInt8(sections.count)
            for (id, section) in sections { data.append(contentsOf: buildSectionData(id, section)) }
            guard case .guiGutter(let update) = try decodeCommand(data: data, offset: 0).0 else {
                throw ProtocolDecodeError.malformed
            }
            return update
        }

        let snapshot = try decode([header(9, retain: false), marks([(3, 0), (40, 1)]), marks([(99, 3)])])
        let first = try #require(snapshot.resolved(reusing: nil))
        #expect(first.diagnosticOverview == Wire.DiagnosticOverview(revision: 9, marks: [
            .init(line: 3, severity: .error), .init(line: 40, severity: .warning), .init(line: 99, severity: .hint),
        ]))

        let retained = try #require(try decode([header(9, retain: true)]).resolved(reusing: first))
        #expect(retained.diagnosticOverview == first.diagnosticOverview)
        #expect(try decode([header(8, retain: true)]).resolved(reusing: first) == nil)
        #expect(try decode([header(9, retain: true)]).resolved(reusing: nil) == nil)
        #expect(try decode([]).resolved(reusing: first)?.diagnosticOverview == nil)

        // Marks before their header read the same as after it, and a repeated header takes its last copy, as the core's decoder reads them.
        #expect(try decode([marks([(3, 0), (40, 1)]), marks([(99, 3)]), header(9, retain: false)])
            .resolved(reusing: nil)?.diagnosticOverview == first.diagnosticOverview)
        #expect(try decode([header(0, retain: true), marks([(3, 0), (40, 1)]), header(9, retain: false), marks([(99, 3)])])
            .resolved(reusing: nil)?.diagnosticOverview == first.diagnosticOverview)
        #expect(try decode([header(9, retain: false), header(9, retain: true)]).resolved(reusing: first)?.diagnosticOverview == first.diagnosticOverview)

        for malformed in [
            [header(9, retain: false)],
            [header(9, retain: true), marks([(3, 0)])],
            [marks([(3, 0)]), header(9, retain: true)],
            [header(9, retain: false), marks([(3, 0)]), header(0, retain: false)],
            [marks([(3, 0)])],
            [header(0, retain: false), marks([])],
            [header(9, retain: false), marks([(8, 0)]), marks([(8, 1)])],
            [header(9, retain: false), marks([(3, 4)])],
        ] {
            #expect(throws: ProtocolDecodeError.self) { _ = try decode(malformed) }
        }
    }

    @Test("A repeated window, config, entries, resident header or cursor diagnostic takes its last copy, as the core's decoder reads it")
    func repeatedGutterSectionsTakeTheirLastCopy() throws {
        func entries(_ lines: [UInt32]) -> Data {
            var body = Data([0, UInt8(lines.count)])
            for line in lines {
                appendU32(&body, line)
                body.append(contentsOf: [0, 0, 0xFF, 0xFF, 0xFF, 0xFF])
            }
            return body
        }
        func window(_ id: UInt16) -> Data {
            var body = Data()
            for value: UInt16 in [id, 0, 0, 24] { appendU16(&body, value) }
            body.append(1)
            appendU16(&body, 80)
            return body
        }
        func config(_ cursorLine: UInt32) -> Data {
            var body = Data()
            appendU32(&body, cursorLine)
            body.append(contentsOf: [0, 4, 1])
            return body
        }
        func resident(_ epoch: UInt32, _ lineCount: UInt32, retain: UInt8) -> Data {
            var body = Data()
            appendU32(&body, epoch)
            appendU32(&body, lineCount)
            body.append(retain)
            return body
        }
        func message(_ text: String) -> Data {
            var body = Data()
            appendString16(&body, text)
            return body
        }
        func gutter(_ sections: [(UInt8, Data)]) -> Data {
            var data = Data([OP_GUI_GUTTER, UInt8(sections.count)])
            for (id, section) in sections { data.append(contentsOf: buildSectionData(id, section)) }
            return data
        }
        func decode(_ sections: [(UInt8, Data)]) throws -> Wire.WindowGutterUpdate {
            guard case .guiGutter(let update) = try decodeCommand(data: gutter(sections), offset: 0).0 else {
                throw ProtocolDecodeError.malformed
            }
            return update
        }

        // The first copies would not stand alone: a retain byte of 9, a control character in the message.
        let residentUpdate = try decode([
            (0x01, window(2)), (0x04, resident(7, 100, retain: 9)), (0x09, message("bad\u{1}")), (0x02, config(3)),
            (0x01, window(1)), (0x05, entries([4])), (0x09, message("Probe: unused")), (0x04, resident(8, 120, retain: 0)),
            (0x02, config(10)),
        ])
        #expect(residentUpdate.windowId == 1 && residentUpdate.cursorLine == 10)
        #expect(residentUpdate.cursorDiagnostic == "Probe: unused")
        #expect(residentUpdate.replacementEntries?.residentIdentity == Wire.ResidentGutterIdentity(contentEpoch: 8, lineCount: 120))

        // A second dense entry list replaces the first, and only the last is charged to the frame's array budget.
        let dense = [(UInt8(0x01), window(1)), (UInt8(0x02), config(0))]
        let repeated = dense + [(0x03, entries([1, 2, 3])), (0x03, entries([5]))]
        #expect(try decode(repeated).replacementEntries.map { $0.map(\.bufLine) } == [5])
        let once = try decodeFrame(from: gutter(dense + [(0x03, entries([5]))])).resourceWeight
        #expect(try decodeFrame(from: gutter(repeated)).resourceWeight == once)

        // Every copy is framed whole, as the core's decoder reads it, so a short earlier copy is malformed even when a later one is whole.
        let shortHeader = Data(repeating: 0, count: 9)
        for malformed in [
            [(UInt8(0x01), Data(window(2).prefix(9)))] + dense + [(0x03, entries([5]))],
            [(UInt8(0x02), Data(config(3).prefix(6)))] + dense + [(0x03, entries([5]))],
            dense + [(0x03, entries([5])), (0x06, shortHeader)],
            dense + [(0x03, entries([5])), (0x09, Data([0, 5, 0x61]))],
            dense + [(0x03, entries([5])), (0x0A, Data([0, 0, 0, 0, 0, 0, 0, 9]))],
            dense + [(0x03, entries([1]) + Data([0])), (0x03, entries([5]))],
        ] {
            #expect(throws: ProtocolDecodeError.self) { _ = try decode(malformed) }
        }

        // Dense and resident entries in one command stay malformed in either order.
        for malformed in [
            dense + [(0x03, entries([5])), (0x04, resident(8, 120, retain: 1))],
            dense + [(0x04, resident(8, 120, retain: 1)), (0x03, entries([5]))],
            dense + [(0x05, entries([4])), (0x03, entries([5]))],
        ] {
            #expect(throws: ProtocolDecodeError.self) { _ = try decode(malformed) }
        }
    }

    @Test("Review marks replace by exact visual row ID across chunks, independently of retained entries")
    func decodeReviewGutterMarks() throws {
        let removed = Data([0, 1, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 1])
        let added = Data([0, 1, 0, 0, 0, 0, 0, 0, 0, 9, 2])
        func decode(_ chunks: [Data], retain: Bool) throws -> Wire.WindowGutterUpdate {
            var data = residentGutterData(epoch: 7, lineCount: 100, retain: retain, overrides: retain ? nil : [])
            data[1] += UInt8(chunks.count)
            for chunk in chunks { data.append(contentsOf: buildSectionData(0x0C, chunk)) }
            guard case .guiGutter(let update) = try decodeCommand(data: data, offset: 0).0 else {
                throw ProtocolDecodeError.malformed
            }
            return update
        }

        let update = try decode([removed, added], retain: false)
        let first = try #require(update.resolved(reusing: nil))
        #expect(first.reviewMarks == [0x0102030405060708: .removed, 9: .added])
        #expect(try decode([added], retain: true).resolved(reusing: first)?.reviewMarks == [9: .added])
        #expect(try decode([], retain: true).resolved(reusing: first)?.reviewMarks.isEmpty == true)
        #expect(try decode([Data([0, 0])], retain: true).resolved(reusing: first)?.reviewMarks.isEmpty == true)

        for chunks in [
            [removed, removed], [Data(added.dropLast())], [added + Data([0])],
            [Data([0, 1, 0, 0, 0, 0, 0, 0, 0, 9, 3])],
        ] {
            #expect(throws: ProtocolDecodeError.self) { _ = try decode(chunks, retain: false) }
        }
    }

    @Test("Gutter authorship sections (0x06 to 0x08, 0x0D) are stepped over and left to the shared Rust core")
    func residentGutterStepsOverAuthorship() throws {
        let snapshot = Data([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 5])
        let pending = Data([0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 41, 0, 0, 0, 5, 0, 0, 0, 2, 0, 0, 0, 6])
        var labels = Data([0, 1, 0, 0, 0, 0, 0, 0, 0, 41])
        appendString16(&labels, "Fix auth lookup")
        var data = residentGutterData(epoch: 7, lineCount: 100, retain: false, overrides: [])
        let sections: [(UInt8, Data)] = [(0x06, snapshot), (0x07, pending), (0x08, pending), (0x0D, labels)]
        data[1] += UInt8(sections.count)
        for (id, section) in sections {
            data.append(contentsOf: buildSectionData(id, section))
        }
        let (command, consumed) = try decodeCommand(data: data, offset: 0)
        #expect(consumed == data.count)
        guard case .guiGutter(let update) = command else {
            Issue.record("Expected gui_gutter")
            return
        }
        #expect(update.windowId == 1 && update.replacementEntries?.residentIdentity?.lineCount == 100)
    }

    @Test("Authorship regions and labels still count toward the frame's array and text budgets with the gutter's other collections")
    func authorshipChargesTheFrameDecodeBudget() throws {
        let snapshot = Data([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 5])
        // Two pending regions in one chunk.
        var regions = Data([0, 2])
        for line: UInt8 in [5, 9] {
            regions.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 0, 41, 0, 0, 0, line, 0, 0, 0, 0, 0, 0, 0, line])
        }
        var labels = Data([0, 1, 0, 0, 0, 0, 0, 0, 0, 41])
        appendString16(&labels, "Fix")
        let overrides = [
            Wire.GutterEntry(bufLine: 1, displayType: .normal, signType: .gitModified),
            Wire.GutterEntry(bufLine: 2, displayType: .normal, signType: .gitAdded),
        ]
        func packet(authorship: Bool, extraSections: [(UInt8, Data)] = []) -> Data {
            var data = residentGutterData(epoch: 7, lineCount: 100, retain: false, overrides: overrides)
            guard authorship else { return data }
            let sections: [(UInt8, Data)] = extraSections + [(0x06, snapshot), (0x07, regions), (0x0D, labels)]
            data[1] += UInt8(sections.count)
            for (id, section) in sections { data.append(contentsOf: buildSectionData(id, section)) }
            return data
        }
        let plain = try decodeFrame(from: packet(authorship: false)).resourceWeight
        let authored = try decodeFrame(from: packet(authorship: true)).resourceWeight
        // Two regions plus one label are array entries; the label's three bytes are owned text.
        #expect(authored.arrayEntries == plain.arrayEntries + 3)
        #expect(authored.ownedUTF8Bytes == plain.ownedUTF8Bytes + 3)
        // An earlier label table is replaced by the last one, as in the core's decoder, so only the last is charged.
        var earlierLabels = Data([0, 2, 0, 0, 0, 0, 0, 0, 0, 41])
        appendString16(&earlierLabels, "Earlier")
        earlierLabels.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 42])
        appendString16(&earlierLabels, "Other")
        let repeated = try decodeFrame(from: packet(authorship: true, extraSections: [(0x0D, earlierLabels)])).resourceWeight
        #expect(repeated.arrayEntries == authored.arrayEntries)
        #expect(repeated.ownedUTF8Bytes == authored.ownedUTF8Bytes)

        let defaults = FrameResourcePolicy.default
        func policy(arrayEntries: Int) -> FrameResourcePolicy {
            FrameResourcePolicy(
                wire: defaults.wire,
                decode: .init(weight: .init(
                    commands: 1, ownedUTF8Bytes: authored.ownedUTF8Bytes, arrayEntries: arrayEntries,
                    rows: 0, spans: 0, overlays: 0, spliceEntries: 0, locatorEntries: 0
                )),
                staging: defaults.staging,
                resident: defaults.resident
            )
        }
        // At the limit the mixed frame decodes; one entry under it, the authorship pushes the frame over.
        _ = try decodeFrame(from: packet(authorship: true), policy: policy(arrayEntries: authored.arrayEntries))
        // A replaced label table larger than the whole budget is only checked for framing: the last table fits, so the frame decodes.
        var oversized = Data()
        appendU16(&oversized, UInt16(authored.arrayEntries + 1))
        for unit in 0...UInt64(authored.arrayEntries) {
            oversized.append(contentsOf: withUnsafeBytes(of: (unit + 100).bigEndian, Array.init))
            appendString16(&oversized, "x")
        }
        _ = try decodeFrame(
            from: packet(authorship: true, extraSections: [(0x0D, oversized)]),
            policy: policy(arrayEntries: authored.arrayEntries)
        )
        _ = try decodeFrame(from: packet(authorship: false), policy: policy(arrayEntries: authored.arrayEntries - 1))
        do {
            _ = try decodeFrame(from: packet(authorship: true), policy: policy(arrayEntries: authored.arrayEntries - 1))
            Issue.record("expected the authorship entries to exceed the array budget")
        } catch let error as ProtocolDecodeError {
            #expect(error.isResourceFailure)
        }
        // A region chunk whose length disagrees with its count is malformed.
        var short = residentGutterData(epoch: 7, lineCount: 100, retain: false, overrides: [])
        short[1] += 2
        short.append(contentsOf: buildSectionData(0x06, snapshot))
        short.append(contentsOf: buildSectionData(0x07, regions.dropLast()))
        #expect(throws: ProtocolDecodeError.self) { _ = try decodeCommand(data: short, offset: 0) }
    }

    @Test("A repeated authorship header or label table decodes, as the core's generated decoder keeps the last copy, and region chunks repeat")
    func repeatedAuthorshipSectionsDecode() throws {
        let snapshot = Data([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 5])
        var region = Data([0, 1])
        region.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 0, 41, 0, 0, 0, 5, 0, 0, 0, 0, 0, 0, 0, 5])
        var labels = Data([0, 1, 0, 0, 0, 0, 0, 0, 0, 41])
        appendString16(&labels, "Fix")
        func gutter(_ sections: [(UInt8, Data)]) -> Data {
            var data = residentGutterData(epoch: 7, lineCount: 100, retain: false, overrides: [])
            data[1] += UInt8(sections.count)
            for (id, section) in sections { data.append(contentsOf: buildSectionData(id, section)) }
            return data
        }
        _ = try decodeCommand(data: gutter([(0x06, snapshot), (0x07, region), (0x07, region), (0x0D, labels)]), offset: 0)
        _ = try decodeCommand(data: gutter([(0x06, snapshot), (0x07, region), (0x06, snapshot)]), offset: 0)
        _ = try decodeCommand(data: gutter([(0x06, snapshot), (0x0D, labels), (0x0D, labels)]), offset: 0)
        // A malformed earlier copy is still malformed: each copy is read, as the core's decoder reads it.
        #expect(throws: ProtocolDecodeError.self) {
            _ = try decodeCommand(data: gutter([(0x06, snapshot), (0x0D, labels.dropLast()), (0x0D, labels)]), offset: 0)
        }
    }

    @Test("Resident gutter replacement requires explicit complete override section")
    func residentReplacementRequiresOverridesSection() {
        #expect(throws: ProtocolDecodeError.self) {
            _ = try decodeCommand(
                data: residentGutterData(
                    epoch: 7, lineCount: 100, retain: false,
                    overrides: nil
                ),
                offset: 0
            )
        }
    }

    @Test("Resident gutter retain forbids an override section")
    func residentRetainRejectsOverridesSection() {
        #expect(throws: ProtocolDecodeError.self) {
            _ = try decodeCommand(
                data: residentGutterData(
                    epoch: 7, lineCount: 100, retain: true,
                    overrides: []
                ),
                offset: 0
            )
        }
    }

    @Test("Resident gutter replacement rejects duplicate and out-of-range overrides")
    func residentReplacementValidatesOverrideIdentity() {
        let duplicate = Wire.GutterEntry(
            bufLine: 42, displayType: .normal, signType: .none
        )
        #expect(throws: ProtocolDecodeError.self) {
            _ = try decodeCommand(
                data: residentGutterData(
                    epoch: 7, lineCount: 100, retain: false,
                    overrides: [duplicate, duplicate]
                ),
                offset: 0
            )
        }

        #expect(throws: ProtocolDecodeError.self) {
            _ = try decodeCommand(
                data: residentGutterData(
                    epoch: 7, lineCount: 100, retain: false,
                    overrides: [Wire.GutterEntry(
                        bufLine: 100, displayType: .normal, signType: .none
                    )]
                ),
                offset: 0
            )
        }
    }

    private func residentGutterData(
        epoch: UInt32,
        lineCount: UInt32,
        retain: Bool,
        overrides: [Wire.GutterEntry]? = nil,
        active: Bool = true
    ) -> Data {
        var window = Data()
        appendU16(&window, 1)
        appendU16(&window, 0)
        appendU16(&window, 0)
        appendU16(&window, 24)
        window.append(active ? 1 : 0)
        appendU16(&window, 80)

        var config = Data()
        appendU32(&config, 10)
        config.append(0)
        config.append(4)
        config.append(1)

        var resident = Data()
        appendU32(&resident, epoch)
        appendU32(&resident, lineCount)
        resident.append(retain ? 1 : 0)

        var data = Data([OP_GUI_GUTTER, overrides == nil ? 3 : 4])
        data.append(contentsOf: buildSectionData(0x01, window))
        data.append(contentsOf: buildSectionData(0x02, config))
        data.append(contentsOf: buildSectionData(0x04, resident))
        if let overrides {
            var section = Data()
            appendU16(&section, UInt16(overrides.count))
            for entry in overrides {
                appendU32(&section, entry.bufLine)
                section.append(entry.displayType.rawValue)
                section.append(entry.signType.rawValue)
                appendU32(&section, entry.foldEndLine ?? UInt32.max)
            }
            data.append(contentsOf: buildSectionData(0x05, section))
        }
        return data
    }

    @Test("Truncated gui_gutter entry throws malformed")
    func decodeGutterTruncatedEntryThrows() throws {
        var entries = Data()
        appendU16(&entries, 1)
        appendU32(&entries, 8)
        entries.append(0)
        entries.append(1)
        // Missing fold_end_line u32.

        var data = Data()
        data.append(OP_GUI_GUTTER)
        data.append(1)
        data.append(contentsOf: buildSectionData(0x03, entries))

        #expect(throws: ProtocolDecodeError.self) {
            _ = try decodeCommand(data: data, offset: 0)
        }
    }

    @Test("Truncated gui_gutter annotation text throws malformed")
    func decodeGutterTruncatedAnnotationThrows() throws {
        var entries = Data()
        appendU16(&entries, 1)
        appendU32(&entries, 8)
        entries.append(0)
        entries.append(8)
        appendU32(&entries, UInt32.max)
        entries.append(contentsOf: [0xAA, 0xBB, 0xCC])
        entries.append(4)
        entries.append(contentsOf: [0xF0, 0x9F])

        var data = Data()
        data.append(OP_GUI_GUTTER)
        data.append(1)
        data.append(contentsOf: buildSectionData(0x03, entries))

        #expect(throws: ProtocolDecodeError.self) {
            _ = try decodeCommand(data: data, offset: 0)
        }
    }
}

// MARK: - gui_agent_chat (0x78)

// The shared Rust core decodes the agent chat into its committed conversation; Swift steps over it by its section framing.
@Suite("GUI Agent Chat Step-Over")
struct GUIAgentChatDecoderTests {
    /// A visible chat with a header, a model and a prompt section, then a sentinel command.
    private func chatThenSentinel() -> (chat: Data, packet: Data) {
        var chat = Data([OP_GUI_AGENT_CHAT, 3])
        for (id, payload) in [(UInt8(0x01), Data([1, 2])), (0x02, Data([0, 3]) + Data("abc".utf8)), (0x03, Data([0, 0, 1, 0, 0, 0, 0, 0, 1]))] {
            chat.append(id)
            appendU16(&chat, UInt16(payload.count))
            chat.append(payload)
        }
        return (chat, chat + Data([OP_SET_CURSOR_SHAPE, CURSOR_BEAM]))
    }

    @Test("A visible and a hidden chat are each stepped over by their framing, landing on the next command")
    func stepsOverItsFrame() throws {
        let (chat, packet) = chatThenSentinel()
        for (data, size) in [(packet, chat.count), (Data([OP_GUI_AGENT_CHAT, 0, OP_SET_CURSOR_SHAPE, CURSOR_BEAM]), 2)] {
            let (command, consumed) = try decodeCommand(data: data, offset: 0)
            #expect(command == nil && consumed == size)
            let (next, _) = try decodeCommand(data: data, offset: consumed)
            guard case .setCursorShape(.beam) = next else { Issue.record("the sentinel did not decode"); return }
        }
    }

    @Test("Every truncated chat fails instead of stepping past the packet")
    func truncatedFrame() {
        let (chat, _) = chatThenSentinel()
        for cutoff in 0..<chat.count {
            #expect(throws: (any Error).self) {
                _ = try decodeCommand(data: Data(chat.prefix(cutoff)), offset: 0)
            }
        }
    }
}


// MARK: - gui_hover_popup (0x81)

// The shared Rust core decodes the hover popup; Swift steps over it by walking its lines' framing.
@Suite("GUI Hover Popup Step-Over")
struct GUIHoverPopupDecoderTests {
    @Test("A syntax highlighted hover segment is stepped over with its colour and flags")
    func decodeSyntaxHighlightedSegment() throws {
        var data = Data()
        data.append(OP_GUI_HOVER_POPUP)
        data.append(1) // visible
        appendU16(&data, 10) // anchor_row
        appendU16(&data, 5) // anchor_col
        data.append(0) // focused
        appendU16(&data, 0) // scroll_offset
        appendU16(&data, 1) // line_count
        data.append(1) // line_type = code
        appendU16(&data, 1) // segment_count
        data.append(13) // syntaxHighlighted
        appendRGB(&data, 0xC6, 0x78, 0xDD)
        data.append(0x07) // bold + italic + underline
        appendString16(&data, "def")

        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == data.count)

        #expect(cmd == nil)
    }

    @Test("Truncated syntax metadata throws malformed")
    func truncatedSyntaxMetadataThrows() {
        var data = hoverHeader(lineCount: 1)
        data.append(1) // line_type = code
        appendU16(&data, 1) // segment_count
        data.append(13) // syntaxHighlighted, missing RGB + flags + len
        data.append(0xC6)

        #expect(throws: ProtocolDecodeError.self) {
            try decodeCommand(data: data, offset: 0)
        }
    }

    @Test("Truncated syntax text throws malformed")
    func truncatedSyntaxTextThrows() {
        var data = hoverHeader(lineCount: 1)
        data.append(1) // line_type = code
        appendU16(&data, 1) // segment_count
        data.append(13) // syntaxHighlighted
        appendRGB(&data, 0xC6, 0x78, 0xDD)
        data.append(0x00)
        appendU16(&data, 5)
        data.append(contentsOf: Array("de".utf8))

        #expect(throws: ProtocolDecodeError.self) {
            try decodeCommand(data: data, offset: 0)
        }
    }

    private func hoverHeader(lineCount: UInt16) -> Data {
        var data = Data()
        data.append(OP_GUI_HOVER_POPUP)
        data.append(1) // visible
        appendU16(&data, 10) // anchor_row
        appendU16(&data, 5) // anchor_col
        data.append(0) // focused
        appendU16(&data, 0) // scroll_offset
        appendU16(&data, lineCount)
        return data
    }
}


// MARK: - gui_git_status (0x85)

// The shared Rust core decodes git status; Swift steps over it by walking its framing, which has no length prefix (SwiftRustDifferentialTests covers what the core reads from it).
@Suite("GUI Git Status Step-Over")
struct GUIGitStatusDecoderTests {
    @Test("gui_git_status with entries, a toast and a clean-tree list is stepped over by its framing")
    func steppedOverWithToastAndCleanTree() throws {
        var data = Data()
        data.append(OP_GUI_GIT_STATUS)
        data.append(0) // normal repo
        data.append(1) // syncing
        appendU16(&data, 2) // ahead
        appendU16(&data, 1) // behind
        appendString16(&data, "feature/git")
        appendU16(&data, 1) // entry_count
        appendU32(&data, 0x01020304) // path_hash
        data.append(1) // changed section
        data.append(1) // modified status
        appendString16(&data, "lib/editor.ex")
        data.append(1) // toast_present
        data.append(1) // error level
        data.append(1) // pull_and_retry action
        appendString16(&data, "Push failed: fetch first")
        data.append(contentsOf: [0, 0, 0, 1, 0, 0, 0, 42])
        appendString16(&data, "/repo")
        appendString16(&data, "feat: previous commit")
        appendU16(&data, 3) // stash_count
        appendU32(&data, 4) // terminal cursor
        data.append(2) // terminal collapsed sections
        data.append(contentsOf: [0, 0, 0, 2, 0, 0, 0, 42]) // panel identity
        data.append(contentsOf: [0, 0, 0, 3, 0, 0, 0, 43]) // commit target identity
        let glyph = Data("●".utf8)
        data.append(UInt8(glyph.count)); data.append(glyph)
        appendString16(&data, "Nothing to commit on main.")
        appendString16(&data, "1 commit to push.")
        data.append(0) // selected
        data.append(1) // action count
        let id = Data("git_status_push".utf8)
        data.append(UInt8(id.count)); data.append(id)
        appendString16(&data, "P")
        appendString16(&data, "Push to remote")

        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(cmd == nil && size == data.count)
        // One byte short of the last action label is truncated, not a shorter command.
        #expect(throws: ProtocolDecodeError.self) {
            try decodeCommand(data: Data(data.dropLast()), offset: 0)
        }
    }

    @Test("A git status without a toast skips no toast fields")
    func steppedOverWithoutToast() throws {
        var data = Data([OP_GUI_GIT_STATUS, 1, 0]) // not a repo, not syncing
        appendU16(&data, 0) // ahead
        appendU16(&data, 0) // behind
        appendString16(&data, "")
        appendU16(&data, 0) // entry_count
        data.append(0) // toast_present
        appendString16(&data, "") // entry_base_path
        appendString16(&data, "") // last_commit_message
        appendU16(&data, 0) // stash_count
        appendU32(&data, 0) // terminal cursor
        data.append(0) // terminal collapsed sections
        data.append(Data(repeating: 0, count: 16)) // panel and commit target identity
        data.append(Data(repeating: 0, count: 7)) // empty_list with an empty title

        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(cmd == nil && size == data.count)
    }
}

@Suite("Independent Agent Help framing")
struct GUIAgentHelpDecoderTests {
    // The shared Rust core decodes Help and refuses a version or visibility it does not name; Swift only steps over its len32 frame.
    private func frame(_ payload: Data) -> Data {
        var data = Data([OP_GUI_AGENT_HELP])
        appendU32(&data, UInt32(payload.count))
        data.append(payload)
        return data
    }

    private func visiblePayload() -> Data {
        var payload = Data([1, 1, 2])
        appendString16(&payload, "Révision 👩‍💻")
        payload.append(1)
        appendString8(&payload, "⌘?")
        appendString16(&payload, "Afficher l’aide")
        appendString16(&payload, "Empty group")
        payload.append(0)
        return payload
    }

    @Test("Visible, empty, hidden and large Help each consume exactly their len32 frame")
    func stepsOverItsFrame() throws {
        var large = Data([1, 1, 1])
        appendString16(&large, "Large help")
        large.append(2)
        for key in ["a", "b"] {
            appendString8(&large, key)
            appendString16(&large, String(repeating: key, count: 40_000))
        }
        for payload in [visiblePayload(), Data([1, 0]), Data([1, 1, 0]), large] {
            let first = frame(payload)
            var packet = first
            packet.append(contentsOf: [OP_SET_CURSOR_SHAPE, CURSOR_BEAM])
            let (command, size) = try decodeCommand(data: packet, offset: 0)
            #expect(command == nil && size == first.count)
            let (next, consumed) = try decodeCommand(data: packet, offset: size)
            guard case .setCursorShape(.beam) = next else {
                Issue.record("Expected the following command"); return
            }
            #expect(consumed == 2)
        }
    }

    @Test("Every truncated Help frame fails instead of stepping past the packet")
    func truncatedFrame() {
        let data = frame(visiblePayload())
        for cutoff in 0..<data.count {
            #expect(throws: (any Error).self) {
                _ = try decodeCommand(data: Data(data.prefix(cutoff)), offset: 0)
            }
        }
    }
}
