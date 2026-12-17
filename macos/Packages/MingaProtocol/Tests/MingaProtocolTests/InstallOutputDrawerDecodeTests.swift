/// The Show output drawer (docs/GUI_PROTOCOL.md 0xBA): Swift reads every documented payload as the spec states it, and
/// refuses the packets the spec calls malformed on their own.

import Foundation
@testable import MingaProtocol
import Testing

@Suite("Show output drawer decoding")
struct InstallOutputDrawerDecodeTests {
    private static func goldens() throws -> [(name: String, payload: Data, expected: [String: Any])] {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("test/fixtures/protocol_golden/beam_to_frontend.json")
        let fixtures = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        return fixtures.compactMap { fixture in
            guard fixture["message"] as? String == "gui_install_output_drawer",
                  let name = fixture["name"] as? String,
                  let payload = (fixture["payload"] as? String).flatMap({ Data(base64Encoded: $0) }),
                  let expected = fixture["expected"] as? [String: Any] else { return nil }
            return (name, payload, expected)
        }
    }

    /// A fixture's text, which the fixtures write as a base64 blob when it is not valid UTF-8.
    private static func text(_ value: Any?) -> String {
        if let text = value as? String { return text }
        if let blob = value as? [String: Any], let encoded = blob["base64"] as? String,
           let bytes = Data(base64Encoded: encoded) {
            return String(decoding: bytes, as: UTF8.self)
        }
        return ""
    }

    private static func int(_ value: Any?) -> UInt64 { (value as? NSNumber)?.uint64Value ?? .max }

    @Test("Every gui_install_output_drawer golden decodes to the fields the spec documents")
    func goldensDecode() throws {
        let goldens = try Self.goldens()
        #expect(goldens.count >= 15)

        for golden in goldens {
            let (command, size) = try decodeCommand(data: golden.payload, offset: 0)
            #expect(size == golden.payload.count, "\(golden.name) size")
            guard case .guiInstallOutputDrawer(let drawer) = command else {
                Issue.record("\(golden.name) did not decode as the drawer")
                continue
            }
            let expected = golden.expected
            #expect(UInt64(drawer.offer) == Self.int(expected["Offer"]), "\(golden.name) offer")
            #expect(drawer.focused == (Self.int(expected["Focused"]) == 1), "\(golden.name) focused")
            #expect(drawer.name == Self.text(expected["Name"]), "\(golden.name) name")
            #expect(UInt64(drawer.stage.rawValue) == Self.int(expected["Stage"]), "\(golden.name) stage")
            #expect(drawer.stageLabel == Self.text(expected["StageLabel"]), "\(golden.name) stage label")
            #expect(drawer.caption == Self.text(expected["Caption"]), "\(golden.name) caption")
            let hints = try #require(expected["Hints"] as? [[String: Any]])
            #expect(drawer.hints.map { UInt64($0.action.rawValue) } == hints.map { Self.int($0["Action"]) }, "\(golden.name) hint actions")
            #expect(drawer.hints.map(\.key) == hints.map { Self.text($0["Key"]) }, "\(golden.name) hint keys")
            #expect(drawer.hints.map(\.label) == hints.map { Self.text($0["Label"]) }, "\(golden.name) hint labels")
            #expect(drawer.follow == (Self.int(expected["Follow"]) == 1), "\(golden.name) follow")
            #expect(UInt64(drawer.selectedID) == Self.int(expected["SelectedID"]), "\(golden.name) selected")
            #expect(UInt64(drawer.markedID) == Self.int(expected["MarkedID"]), "\(golden.name) marked")
            #expect(drawer.replaceLines == (Self.int(expected["ReplaceLines"]) == 1), "\(golden.name) replace")
            #expect(UInt64(drawer.firstRetainedID) == Self.int(expected["FirstRetainedID"]), "\(golden.name) first retained")
            let lines = try #require(expected["Lines"] as? [[String: Any]])
            #expect(drawer.lines.map { UInt64($0.id) } == lines.map { Self.int($0["ID"]) }, "\(golden.name) line ids")
            #expect(drawer.lines.map(\.text) == lines.map { Self.text($0["Text"]) }, "\(golden.name) line text")
        }
    }

    // ── Malformed packets ────────────────────────────────────────────────────────

    private struct Packet {
        var offer: UInt64 = 7
        var focused: UInt8 = 1
        var stage: UInt8 = 3
        var hints: [(UInt8, String, String)] = [(0, "q", "close")]
        var follow: UInt8 = 1
        var selected: UInt32 = 0
        var marked: UInt32 = 0
        var replace: UInt8 = 1
        var firstRetained: UInt32 = 1
        var lines: [(UInt32, String)] = [(1, "a"), (2, "b")]

        var data: Data {
            var payload = Data()
            func u16(_ v: Int) { payload.append(contentsOf: [UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]) }
            func u32(_ v: UInt32) { payload.append(contentsOf: withUnsafeBytes(of: v.bigEndian, Array.init)) }
            func string16(_ s: String) { u16(s.utf8.count); payload.append(contentsOf: Array(s.utf8)) }
            payload.append(contentsOf: withUnsafeBytes(of: offer.bigEndian, Array.init))
            payload.append(focused)
            string16(offer == 0 ? "" : "minga_org")
            payload.append(stage)
            string16(offer == 0 ? "" : "Compiling")
            string16(offer == 0 ? "" : "install output")
            payload.append(UInt8(hints.count))
            for (action, key, label) in hints {
                payload.append(action)
                payload.append(UInt8(key.utf8.count))
                payload.append(contentsOf: Array(key.utf8))
                string16(label)
            }
            payload.append(follow)
            u32(selected)
            u32(marked)
            payload.append(replace)
            u32(firstRetained)
            u32(UInt32(lines.count))
            for (id, text) in lines {
                u32(id)
                string16(text)
            }
            var packet = Data([OP_GUI_INSTALL_OUTPUT_DRAWER])
            packet.append(contentsOf: withUnsafeBytes(of: UInt32(payload.count).bigEndian, Array.init))
            packet.append(payload)
            return packet
        }
    }

    private func decodes(_ packet: Packet) -> Bool {
        (try? decodeCommand(data: packet.data, offset: 0)) != nil
    }

    @Test("A well-formed packet decodes")
    func wellFormed() {
        #expect(decodes(Packet()))
        #expect(decodes(Packet(replace: 0, firstRetained: 1, lines: [(3, "c")])))
        #expect(decodes(Packet(stage: 5, hints: [(1, "r", "retry"), (0, "q", "close")], marked: 2)))
        #expect(decodes(Packet(offer: 0, focused: 0, stage: 0, hints: [], follow: 0, firstRetained: 0, lines: [])))
    }

    @Test("Lines with a gap, out of order, or a replacement that does not start at first_retained_id are malformed")
    func badLines() {
        #expect(!decodes(Packet(lines: [(1, "a"), (3, "c")])))
        #expect(!decodes(Packet(lines: [(2, "b"), (1, "a")])))
        #expect(!decodes(Packet(firstRetained: 1, lines: [(2, "b")])))
        #expect(!decodes(Packet(replace: 0, firstRetained: 5, lines: [(4, "d")])))
    }

    @Test("A hidden drawer with any field set, a select hint, a repeated hint, or a mark outside failure is malformed")
    func badHeader() {
        #expect(!decodes(Packet(offer: 0, focused: 0, stage: 0, hints: [], follow: 0, firstRetained: 0)))
        #expect(!decodes(Packet(hints: [(2, "s", "select")])))
        #expect(!decodes(Packet(hints: [(0, "q", "close"), (0, "x", "close")])))
        #expect(!decodes(Packet(marked: 2)))
        #expect(!decodes(Packet(focused: 2)))
        #expect(!decodes(Packet(replace: 2)))
    }
}
