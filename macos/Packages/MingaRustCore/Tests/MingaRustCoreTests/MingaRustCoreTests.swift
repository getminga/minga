import Foundation
import MingaRustCore
import Testing

@Suite("MingaRustCore integration")
struct MingaRustCoreTests {
    private static func repoRoot(from filePath: StaticString = #filePath) -> URL {
        // macos/Packages/MingaRustCore/Tests/MingaRustCoreTests/MingaRustCoreTests.swift -> repo root
        URL(fileURLWithPath: "\(filePath)")
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static func packet4(_ payload: Data) -> Data {
        var length = UInt32(payload.count).bigEndian
        var framed = Data(bytes: &length, count: 4)
        framed.append(payload)
        return framed
    }

    private static func loadCorpusJSON(_ relativePath: String) throws -> [String: Any] {
        let url = repoRoot().appendingPathComponent(relativePath)
        let data = try Data(contentsOf: url)
        let object = try JSONSerialization.jsonObject(with: data)
        guard let dict = object as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return dict
    }

    private static func loadFrontendGoldenFixtures() throws -> [[String: Any]] {
        let url = repoRoot().appendingPathComponent("test/fixtures/protocol_golden/frontend_to_beam.json")
        let data = try Data(contentsOf: url)
        let object = try JSONSerialization.jsonObject(with: data)
        guard let list = object as? [[String: Any]] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return list
    }

    @Test("ingests real BEAM corpus frames in partial chunks with zero-copy row reads")
    func corpusReplayZeroCopyAndOutboundApplied() throws {
        let transcript = try Self.loadCorpusJSON("test/conformance/corpus/focus/agent_toggle.json")
        let steps = try #require(transcript["steps"] as? [[String: Any]])
        #expect(steps.count == 3)

        var stream = Data()
        for step in steps {
            let base64 = try #require(step["payload_base64"] as? String)
            let payload = try #require(Data(base64Encoded: base64))
            stream.append(Self.packet4(payload))
        }

        var session = MingaCoreSession()
        #expect(session.revision == 0)
        #expect(session.windowCount == 0)

        // Feed the multi-frame packet4 stream in 17-byte partial chunks.
        var committedTotal: UInt32 = 0
        var offset = 0
        let chunkSize = 17
        while offset < stream.count {
            let end = min(offset + chunkSize, stream.count)
            let chunk = stream.subdata(in: offset..<end)
            let status = session.feedData(chunk)
            #expect(status.ok)
            #expect(status.framesRejected == 0)
            committedTotal += status.framesCommitted
            offset = end
        }

        #expect(committedTotal == 3)
        #expect(session.revision == 3)

        let maybeIdentity = session.frameIdentity
        let identity = try #require(maybeIdentity)
        #expect(identity == MingaFrameIdentity(generation: 1, frameSeq: 3))

        let theme = session.themeSummary
        #expect(theme.hasTheme)
        #expect(theme.editorBg != 0 || theme.editorFg != 0)
        #expect(session.themeRGB(slotID: 0x01) == theme.editorBg)
        #expect(session.themeRGB(slotID: 0x02) == theme.editorFg)

        let windows = session.windows()
        #expect(windows.count == 1)
        let window = try #require(windows.first)
        #expect(window.windowID == 1)
        #expect(window.active)
        #expect(window.rowCount > 0)
        #expect(session.rowCount(windowID: 1) == window.rowCount)

        // Read row 0 text via zero-copy borrowed UnsafeBufferPointer<UInt8>.
        let rowText = session.withWindowRow(windowID: 1, rowIndex: 0) { view, bytes in
            #expect(view.rowID != 0)
            #expect(bytes.count > 0)
            return String(decoding: bytes, as: UTF8.self)
        }
        #expect(rowText == "focus replay")

        // Verify span accessors work on the committed row.
        let spans = session.rowSpans(windowID: 1, rowIndex: 0)
        if !spans.isEmpty {
            #expect(session.rowSpan(windowID: 1, rowIndex: 0, spanIndex: 0) == spans[0])
        }

        // Verify frame_applied (0x0A) packets were queued for all 3 committed frames.
        let outbound = session.drainOutbound()
        #expect(outbound.count == 3)
        for (index, packet) in outbound.enumerated() {
            #expect(packet.count == 13)
            #expect(packet.prefix(4) == Data([0, 0, 0, 9]))
            #expect(packet[4] == 0x0A) // frame_applied
            let expectedSeq = UInt8(index + 1)
            #expect(packet[5..<9] == Data([0, 0, 0, 1])) // generation 1
            #expect(packet[9..<13] == Data([0, 0, 0, expectedSeq]))
        }
        #expect(session.drainOutbound().isEmpty)
    }

    @Test("recovery corpus frame rejects atomically and preserves font and window_bg")
    func recoveryRejectedFrameAndOutOfBandSidecar() throws {
        let transcript = try Self.loadCorpusJSON("test/conformance/corpus/recovery/retryable_base_sequence.json")
        let steps = try #require(transcript["steps"] as? [[String: Any]])
        let step0 = try #require(steps.first)

        var session = MingaCoreSession()

        // Feed out-of-band commands first (includes set_font Menlo 13 and set_window_bg).
        let afterCmds = try #require(step0["after_commands_base64"] as? [String])
        for cmdB64 in afterCmds {
            let cmdBytes = try #require(Data(base64Encoded: cmdB64))
            let status = session.feedData(Self.packet4(cmdBytes))
            #expect(status.ok)
            #expect(status.framesCommitted == 0)
        }

        let maybeFont = session.fontConfig
        let font = try #require(maybeFont)
        #expect(font.family == "Menlo")
        #expect(font.size == 13)
        #expect(session.themeSummary.windowBg == 3_159_110)

        // Feed the adversarial delta frame whose base_frame_seq is 19 with no committed frame.
        let frameB64 = try #require(step0["payload_base64"] as? String)
        let frameBytes = try #require(Data(base64Encoded: frameB64))
        let status = session.feedData(Self.packet4(frameBytes))
        #expect(status.ok)
        #expect(status.framesCommitted == 0)
        #expect(status.framesRejected == 1)
        #expect(status.revision == 0)
        #expect(session.windowCount == 0)

        let outbound = session.drainOutbound()
        #expect(outbound.count == 1)
        let rejected = try #require(outbound.first)
        #expect(rejected.count == 19)
        #expect(rejected.prefix(4) == Data([0, 0, 0, 15]))
        #expect(rejected[4] == 0x0B) // frame_rejected
        #expect(rejected[17] == 4)   // base_sequence_mismatch
        #expect(rejected[18] == 1)   // retryable_recovery
    }

    @Test("outbound encoders match protocol_golden frontend_to_beam fixtures")
    func outboundEncodersMatchGolden() throws {
        let fixtures = try Self.loadFrontendGoldenFixtures()
        var byName: [String: Data] = [:]
        for item in fixtures {
            if let name = item["name"] as? String,
               let payloadB64 = item["payload"] as? String,
               let payload = Data(base64Encoded: payloadB64) {
                byName[name] = payload
            }
        }

        // key_press.no_offer: 'a', modifiers=0, seq=1
        let keyPacket = try #require(
            MingaOutboundEncoder.encodeKey(codepoint: "a" as UnicodeScalar, modifiers: 0, seq: 1)
        )
        #expect(keyPacket == Self.packet4(try #require(byName["key_press.no_offer"])))

        // key_press.with_offer: '\r' (13), modifiers=0, seq=7, offer=UInt64.max
        let crScalar = try #require(UnicodeScalar(13))
        let keyOfferPacket = try #require(
            MingaOutboundEncoder.encodeKey(
                codepoint: crScalar,
                modifiers: 0,
                seq: 7,
                offer: UInt64.max
            )
        )
        #expect(keyOfferPacket == Self.packet4(try #require(byName["key_press.with_offer"])))

        // resize.typical: 120x40
        let resizePacket = try #require(MingaOutboundEncoder.encodeResize(width: 120, height: 40))
        #expect(resizePacket == Self.packet4(try #require(byName["resize.typical"])))

        // ready.caps_v2_versioned (explicit capabilities + version 98)
        let v2Caps = MingaCapabilities(
            frontendType: 0,
            colorDepth: 1,
            unicodeWidth: 1,
            imageSupport: 1,
            floatSupport: 0,
            textRendering: 0,
            semanticUI: 1,
            resourcePolicyVersion: 1,
            maxFrameBytes: 67_108_864,
            maxFrameCommands: 0,
            maxWindowRows: 0
        )
        let readyGoldenPacket = try #require(
            MingaOutboundEncoder.encodeReady(
                width: 80,
                height: 24,
                capabilities: v2Caps,
                protocolVersion: 98
            )
        )
        #expect(readyGoldenPacket == Self.packet4(try #require(byName["ready.caps_v2_versioned"])))

        // Default macOS ready encodes current protocolVersion and 29-byte payload.
        let defaultReady = try #require(MingaOutboundEncoder.encodeReady(width: 100, height: 40))
        #expect(defaultReady.count == 4 + 29)
        #expect(defaultReady.prefix(5) == Data([0, 0, 0, 29, 0x03]))
        let encodedVer = (UInt16(defaultReady[31]) << 8) | UInt16(defaultReady[32])
        #expect(encodedVer == MingaCoreSession.protocolVersion)

        // mouse_event.outside_window_hover_clear
        let mousePacket = try #require(
            MingaOutboundEncoder.encodeMouse(
                row: -1,
                col: -1,
                button: 3,
                modifiers: 0,
                eventType: 2,
                clickCount: 0
            )
        )
        #expect(mousePacket == Self.packet4(try #require(byName["mouse_event.outside_window_hover_clear"])))

        // scroll_batch
        let scrollPacket = try #require(
            MingaOutboundEncoder.encodeScroll(windowID: 1, deltaRows: 3, direction: .up)
        )
        #expect(scrollPacket == Data([0, 0, 0, 6, 0x09, 0, 1, 0, 3, 1]))

        // paste_event.multibyte
        let pastePacket = try #require(
            MingaOutboundEncoder.encodePaste("Café λ 日本語 🚀")
        )
        #expect(pastePacket == Self.packet4(try #require(byName["paste_event.multibyte"])))

        // gui_action.execute_command.typical (if present) or execute_command structural check
        let execPacket = try #require(
            MingaOutboundEncoder.encodeGuiAction(.executeCommand(name: "save"))
        )
        #expect(execPacket == Data([0, 0, 0, 8, 0x07, 0x16, 0, 4, 0x73, 0x61, 0x76, 0x65]))
    }
}
