/// Swift steps over the keyboard overlays the shared Rust core owns. A wrong skip size would misread every command after one, so each BEAM golden payload must leave the decoder exactly at the next command.

import Foundation
import MingaProtocol
import Testing

@Suite("Core-owned overlay framing")
struct CoreOwnedOverlayFramingTests {
    private static let overlayMessages: Set<String> = [
        "gui_which_key", "gui_which_key_panel", "gui_minibuffer", "gui_act_menu",
        "gui_picker", "gui_picker_preview", "gui_picker_selection",
    ]

    private static func goldens() throws -> [(name: String, message: String, payload: Data)] {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("test/fixtures/protocol_golden/beam_to_frontend.json")
        let fixtures = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        return fixtures.compactMap { fixture in
            guard let message = fixture["message"] as? String, overlayMessages.contains(message),
                  let name = fixture["name"] as? String,
                  let payload = (fixture["payload"] as? String).flatMap({ Data(base64Encoded: $0) }) else { return nil }
            return (name, message, payload)
        }
    }

    @Test("Every overlay golden is stepped over to exactly the command after it")
    func goldenOverlaysStepToTheNextCommand() throws {
        let goldens = try Self.goldens()
        #expect(Set(goldens.map(\.message)) == Self.overlayMessages, "every overlay message has golden fixtures")
        #expect(goldens.count > 20)
        let sentinel = Data([OP_SET_TITLE, 0, 8]) + Data("sentinel".utf8)
        for golden in goldens {
            let packet = golden.payload + sentinel
            let (command, size) = try decodeCommand(data: packet, offset: 0)
            #expect(command == nil, "\(golden.name): the core owns it")
            #expect(size == golden.payload.count, "\(golden.name): skip size")
            let (next, nextSize) = try decodeCommand(data: packet, offset: size)
            guard case .setTitle(let title) = next else {
                Issue.record("\(golden.name): the sentinel did not decode")
                continue
            }
            #expect(title == "sentinel" && nextSize == sentinel.count, "\(golden.name): the sentinel decodes")
            if golden.payload.count > 2 {
                #expect(throws: ProtocolDecodeError.self, "\(golden.name): a truncated payload is refused") {
                    _ = try decodeCommand(data: Data(golden.payload.prefix(golden.payload.count - 1)), offset: 0)
                }
            }
        }
    }
}
