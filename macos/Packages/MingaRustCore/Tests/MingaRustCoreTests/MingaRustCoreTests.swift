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

        // Epoch-tagged ready encodes ready.caps_v3_conn_epoch bytes identically.
        let v3EpochCaps = MingaCapabilities(
            frontendType: 1,
            colorDepth: 2,
            unicodeWidth: 0,
            imageSupport: 3,
            floatSupport: 1,
            textRendering: 1,
            semanticUI: 1,
            resourcePolicyVersion: 1,
            maxFrameBytes: UInt32.max,
            maxFrameCommands: 1,
            maxWindowRows: 2,
            v3: MingaCapabilities.CapabilitiesV3(platform: 2, presentationBoundary: 2, focusEvidence: 1)
        )
        let readyEpochPacket = try #require(
            MingaOutboundEncoder.encodeReady(
                width: 80,
                height: 24,
                capabilities: v3EpochCaps,
                protocolVersion: 105,
                textInset: 2,
                connEpoch: 77
            )
        )
        #expect(readyEpochPacket == Self.packet4(try #require(byName["ready.caps_v3_conn_epoch"])))

        let descriptorEpoch = try #require(
            MingaOutboundEncoder.encode(MingaOutboundMessage(
                opcode: 0x03,
                u8s: [2],
                flags: [true, true],
                u16s: [80, 24],
                u32s: [77]
            ))
        )
        #expect(descriptorEpoch.count == 4 + 34)
        #expect(descriptorEpoch.suffix(5) == Data([2, 0, 0, 0, 77]))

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

        // scroll_batch through the descriptor: window_id(2), flags(1), delta_rows(2), dir(1), seq(4), anchor_line(4), anchor_offset(2), buffer_sequence(8), auth_seq(4 on the wire until protocol version 117, handed over in a u64 slot), fold_gen(4), content_epoch(4)
        let scrollPacket = try #require(
            MingaOutboundEncoder.encode(MingaOutboundMessage(
                opcode: 0x09, kind: 0, u8s: [1], u16s: [1, 120], i32s: [3],
                u32s: [7, 120, 5, 9], u64s: [42, 3]
            ).with(anchorOffset: 2))
        )
        #expect(scrollPacket == Self.packet4(try #require(byName["scroll_batch.anchored_down"])))

        // paste_event.multibyte
        let pastePacket = try #require(
            MingaOutboundEncoder.encodePaste("Café λ 日本語 🚀")
        )
        #expect(pastePacket == Self.packet4(try #require(byName["paste_event.multibyte"])))

        // gui_action.execute_command.typical (if present) or execute_command structural check
        let execPacket = try #require(
            MingaOutboundEncoder.encode(.guiAction(0x16, bytes: [Data("save".utf8)]))
        )
        #expect(execPacket == Data([0, 0, 0, 8, 0x07, 0x16, 0, 4, 0x73, 0x61, 0x76, 0x65]))
    }

    @Test("tracks picker open surface and focus/commit owner across corpus steps")
    func pickerCorpusTracksOpenSurfaceAndFocusOwner() throws {
        let transcript = try Self.loadCorpusJSON("test/conformance/corpus/focus/picker_open_close.json")
        let steps = try #require(transcript["steps"] as? [[String: Any]])
        #expect(steps.count >= 2)

        var session = MingaCoreSession()
        var sawPickerOpen = false
        for step in steps {
            let base64 = try #require(step["payload_base64"] as? String)
            let payload = try #require(Data(base64Encoded: base64))
            let status = session.feedData(Self.packet4(payload))
            #expect(status.ok)
            if session.chromeSummary.isOpen(.picker) {
                sawPickerOpen = true
            }
        }
        #expect(sawPickerOpen)
        // After the open-close corpus ends, picker is closed and editor document owns focus again.
        let summary = session.chromeSummary
        #expect(!summary.isOpen(.picker))
        #expect(summary.focusOwner != nil)
    }

    @Test("exposes chrome, effects, and quit handshake across Swift FFI")
    func chromeEffectsAndQuitHandshake() throws {
        var session = MingaCoreSession()
        #expect(session.quitBegin(waitingForFirstFrame: false) == MingaQuitDirectives(requestToSend: 1, pending: true))
        #expect(session.quitRequestSent(delivered: true).pending)
        // Duplicate close joins active quit request rather than starting a second one.
        #expect(session.quitBegin(waitingForFirstFrame: false) == MingaQuitDirectives(pending: true))

        // Build out-of-band commands: set_title, window_bg, clipboard, needs_decision, proceeding, shutdown.
        func len16(_ opcode: UInt8, _ body: Data) -> Data {
            var cmd = Data([opcode])
            var len = UInt16(body.count).bigEndian
            cmd.append(Data(bytes: &len, count: 2))
            cmd.append(body)
            return cmd
        }
        func len32(_ opcode: UInt8, _ body: Data) -> Data {
            var cmd = Data([opcode])
            var len = UInt32(body.count).bigEndian
            cmd.append(Data(bytes: &len, count: 4))
            cmd.append(body)
            return cmd
        }

        let titleCmd = len16(0x16, Data("notes.md - Minga".utf8))
        let bgCmd = Data([0x17, 0x1E, 0x20, 0x29])
        var clipBody = Data([0]) // General
        var clipLen = UInt32(5).bigEndian
        clipBody.append(Data(bytes: &clipLen, count: 4))
        clipBody.append(Data("hello".utf8))
        let clipCmd = len32(0x90, clipBody)

        var needsDecisionBody = Data()
        var req1 = UInt32(1).bigEndian
        needsDecisionBody.append(Data(bytes: &req1, count: 4))
        needsDecisionBody.append(0) // NeedsDecision
        var dirty = UInt16(2).bigEndian
        needsDecisionBody.append(Data(bytes: &dirty, count: 2))
        var bLen = UInt16(8).bigEndian
        needsDecisionBody.append(Data(bytes: &bLen, count: 2))
        needsDecisionBody.append(Data("notes.md".utf8))
        var dLen = UInt16(0).bigEndian
        needsDecisionBody.append(Data(bytes: &dLen, count: 2))
        let needsDecisionCmd = len16(0x1A, needsDecisionBody)

        var staleProceedBody = Data()
        var req2 = UInt32(2).bigEndian
        staleProceedBody.append(Data(bytes: &req2, count: 4))
        staleProceedBody.append(1) // Proceeding
        var zero16 = UInt16(0).bigEndian
        staleProceedBody.append(Data(bytes: &zero16, count: 2))
        staleProceedBody.append(Data(bytes: &zero16, count: 2))
        staleProceedBody.append(Data(bytes: &zero16, count: 2))
        let staleProceedCmd = len16(0x1A, staleProceedBody)

        // A stale quit response is still an effect; applying it to the handshake changes nothing.
        #expect(session.feedData(Self.packet4(staleProceedCmd)).ok)
        #expect(session.drainEffects() == [.quitResponse(requestID: 2, outcome: 1, dirtyCount: 0, bufferName: "", detail: "")])
        #expect(session.quitReceive(requestID: 2, outcome: 1, dirtyCount: 0, bufferName: "", detail: "") == nil)

        var proceedBody = Data()
        proceedBody.append(Data(bytes: &req1, count: 4))
        proceedBody.append(1) // Proceeding
        proceedBody.append(Data(bytes: &zero16, count: 2))
        proceedBody.append(Data(bytes: &zero16, count: 2))
        proceedBody.append(Data(bytes: &zero16, count: 2))
        let proceedCmd = len16(0x1A, proceedBody)

        let shutdownCmd = Data([0x14])

        for cmd in [titleCmd, bgCmd, clipCmd, needsDecisionCmd] {
            let status = session.feedData(Self.packet4(cmd))
            #expect(status.ok)
        }
        #expect(session.feedData(Self.packet4(proceedCmd)).ok)

        let shutdownStatus = session.feedData(Self.packet4(shutdownCmd))
        #expect(shutdownStatus.ok)
        #expect(shutdownStatus.shutdownRequested)

        let effects = session.drainEffects()
        #expect(effects == [
            .title("notes.md - Minga"),
            .windowBackground(0x1E2029),
            .clipboard(target: 0, text: "hello"),
            .quitResponse(requestID: 1, outcome: 0, dirtyCount: 2, bufferName: "notes.md", detail: ""),
            .quitResponse(requestID: 1, outcome: 1, dirtyCount: 0, bufferName: "", detail: ""),
            .shutdown
        ])
        #expect(session.drainEffects().isEmpty)

        // Needs decision releases the waiting host; a repeated Quit is then cancelled; after Proceeding, core exit quits the app.
        let released = session.quitReceive(requestID: 1, outcome: 0, dirtyCount: 2, bufferName: "notes.md", detail: "")
        #expect(released == MingaQuitDirectives(replyToHost: false))
        #expect(session.quitBegin(waitingForFirstFrame: false) == MingaQuitDirectives())
        #expect(session.quitReceive(requestID: 1, outcome: 1, dirtyCount: 0, bufferName: "", detail: "") == MingaQuitDirectives())
        #expect(session.quitCoreDidExit() == MingaQuitDirectives(quitApplication: true, disposition: .approvedTermination))
    }

    @Test("the six shell commands Swift's decoder used to serve reach Swift as core effects, outside content held as sent")
    func shellCommandEffects() throws {
        func u16(_ value: UInt16) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
        func u32(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
        func u64(_ value: UInt64) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
        func len16(_ opcode: UInt8, _ body: Data) -> Data { Data([opcode]) + u16(UInt16(body.count)) + body }
        let lossyPath = Data("/tmp/bad ".utf8) + Data([0xFF]) + Data(".md".utf8)

        let commands: [Data] = [
            Data([0x19, 1]),
            Data([0x52, 3]) + u16(5) + Data("Menlo".utf8),
            Data([0x52, 4]) + u16(2) + Data([0xFF, 0xFE]),
            Data([0x1C]) + u64(.max) + u64(77) + u16(2) + u32(4) + Data([1]),
            len16(0x87, u32(9) + Data([1]) + u16(UInt16(lossyPath.count)) + lossyPath),
            len16(0xB2, Data([1]) + u16(4) + Data("/tmp".utf8)),
            len16(0xB2, Data([0]) + u16(UInt16(lossyPath.count)) + lossyPath),
            len16(0xB2, Data([0]) + u16(8) + Data("notes.md".utf8)),
            Data([0xB7]) + u32(7 + 3) + u32(6) + Data([1]) + u16(3) + Data([0x4E, 0x6F, 0xFF]),
        ]
        var session = MingaCoreSession()
        for command in commands {
            #expect(session.feedData(Self.packet4(command)).ok)
        }
        #expect(session.drainEffects() == [
            .linkCursor(true),
            .registerFont(id: 3, family: "Menlo"),
            // A family that is not UTF-8 is the primary font, as the committed model registers it.
            .registerFont(id: 4, family: ""),
            .presentationOperation(operationID: .max, targetToken: 77, windowID: 2, applicationRevision: 4, postcondition: 1),
            .fileDialog(requestID: 9, kind: 1, suggestedPath: "/tmp/bad \u{FFFD}.md", suggestedPathIsExact: false),
            .fileLocation(kind: 1, path: "/tmp", openable: true),
            .fileLocation(kind: 0, path: "/tmp/bad \u{FFFD}.md", openable: false),
            .fileLocation(kind: 0, path: "notes.md", openable: false),
            .dropResult(dropID: 6, outcome: 1, announcement: "No\u{FFFD}"),
        ])
    }

    @Test("the editor snapshot reports which windows its frame changed")
    func frameFactsReachSwift() throws {
        let transcript = try Self.loadCorpusJSON("test/conformance/corpus/focus/agent_toggle.json")
        let steps = try #require(transcript["steps"] as? [[String: Any]])
        var session = MingaCoreSession()
        let base64 = try #require(steps.first?["payload_base64"] as? String)
        let first = try #require(Data(base64Encoded: base64))
        #expect(session.feedData(Self.packet4(first)).framesCommitted == 1)
        let facts = session.editorSnapshot().frameFacts
        #expect(facts.keyframe)
        #expect(facts.windowsChanged)
        #expect(facts.contentChanged == [1])
        #expect(facts.rowsChanged == [1])
        #expect(facts.stateChanged == [1])
    }

    @Test("resetConnection resets admission identity while keeping committed state visible")
    func resetConnectionPreservesSnapshotUntilReplacement() throws {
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
        let status1 = session.feedData(stream)
        #expect(status1.ok)
        #expect(status1.framesCommitted == 3)
        #expect(session.frameIdentity == MingaFrameIdentity(generation: 1, frameSeq: 3))
        let windowsBefore = session.windowCount
        #expect(windowsBefore == 1)

        session.resetConnection()
        #expect(session.frameIdentity == nil)
        #expect(session.windowCount == windowsBefore)

        // New epoch can re-start at frame_seq 1 cleanly after resetConnection.
        let step0Base64 = try #require(steps[0]["payload_base64"] as? String)
        let step0Payload = try #require(Data(base64Encoded: step0Base64))
        let status2 = session.feedData(Self.packet4(step0Payload))
        #expect(status2.ok)
        #expect(status2.framesCommitted == 1)
        #expect(session.frameIdentity == MingaFrameIdentity(generation: 1, frameSeq: 1))
    }
}

private extension MingaOutboundMessage {
    func with(anchorOffset: UInt16) -> MingaOutboundMessage {
        var copy = self
        copy.u16s = [u16s[0], anchorOffset]
        return copy
    }
}
