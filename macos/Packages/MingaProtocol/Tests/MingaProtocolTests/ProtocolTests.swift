/// Protocol decode round-trip tests.

import Foundation
import MingaProtocol
import Testing

@Test("Horizontal split separators carry only their hit and draw geometry")
func horizontalSeparatorGeometryWire() throws {
    let packet = Data([OP_GUI_SPLIT_SEPARATORS, 0x44, 0x55, 0x66, 0, 2,
                       0, 3, 0, 5, 0, 11, 0, 17, 0, 19, 0, 29])
    let (command, bytes) = try decodeCommand(data: packet, offset: 0)
    guard case .guiSplitSeparators(let color, let verticals, let horizontals)? = command else {
        Issue.record("Expected split separator geometry")
        return
    }
    #expect(color == 0x445566)
    #expect(verticals.isEmpty)
    #expect(horizontals.map(\.row) == [3, 17])
    #expect(horizontals.map(\.col) == [5, 19])
    #expect(horizontals.map(\.width) == [11, 29])
    #expect(bytes == packet.count)
}

private func appendConfigStateU16(_ data: inout Data, _ value: UInt16) {
    data.append(UInt8((value >> 8) & 0xFF))
    data.append(UInt8(value & 0xFF))
}

private func appendConfigStateU32(_ data: inout Data, _ value: UInt32) {
    data.append(UInt8((value >> 24) & 0xFF))
    data.append(UInt8((value >> 16) & 0xFF))
    data.append(UInt8((value >> 8) & 0xFF))
    data.append(UInt8(value & 0xFF))
}

private func appendConfigStateU64(_ data: inout Data, _ value: UInt64) {
    data.append(UInt8((value >> 56) & 0xFF))
    data.append(UInt8((value >> 48) & 0xFF))
    data.append(UInt8((value >> 40) & 0xFF))
    data.append(UInt8((value >> 32) & 0xFF))
    data.append(UInt8((value >> 24) & 0xFF))
    data.append(UInt8((value >> 16) & 0xFF))
    data.append(UInt8((value >> 8) & 0xFF))
    data.append(UInt8(value & 0xFF))
}

private func appendConfigStateString8(_ data: inout Data, _ text: String) {
    let bytes = Array(text.utf8.prefix(Int(UInt8.max)))
    data.append(UInt8(bytes.count))
    data.append(contentsOf: bytes)
}

private func appendConfigStateString16(_ data: inout Data, _ text: String) {
    let bytes = Array(text.utf8.prefix(Int(UInt16.max)))
    appendConfigStateU16(&data, UInt16(bytes.count))
    data.append(contentsOf: bytes)
}

private func appendWireU16(_ data: inout Data, _ value: UInt16) {
    appendConfigStateU16(&data, value)
}

private func appendWireU32(_ data: inout Data, _ value: UInt32) {
    appendConfigStateU32(&data, value)
}

private func appendWireU64(_ data: inout Data, _ value: UInt64) {
    appendConfigStateU64(&data, value)
}

private func appendWireString8(_ data: inout Data, _ text: String) {
    let bytes = Array(text.utf8.prefix(Int(UInt8.max)))
    data.append(UInt8(bytes.count))
    data.append(contentsOf: bytes)
}

private func appendWireString16(_ data: inout Data, _ text: String) {
    appendConfigStateString16(&data, text)
}

private func appendConfigStateValue(_ data: inout Data, _ value: SettingValue) {
    switch value {
    case .bool(let enabled):
        data.append(SETTING_VALUE_BOOL)
        data.append(enabled ? 1 : 0)
    case .int(let number):
        data.append(SETTING_VALUE_INT)
        let unsigned = UInt32(bitPattern: Int32(clamping: number))
        data.append(UInt8((unsigned >> 24) & 0xFF))
        data.append(UInt8((unsigned >> 16) & 0xFF))
        data.append(UInt8((unsigned >> 8) & 0xFF))
        data.append(UInt8(unsigned & 0xFF))
    case .string(let text):
        data.append(SETTING_VALUE_STRING)
        appendConfigStateString16(&data, text)
    case .atom(let text):
        data.append(SETTING_VALUE_ATOM)
        appendConfigStateString16(&data, text)
    case .float(let number):
        data.append(SETTING_VALUE_FLOAT)
        let bits = number.bitPattern.bigEndian
        withUnsafeBytes(of: bits) { data.append(contentsOf: $0) }
    }
}

@Suite("Protocol Decoder")
struct ProtocolDecoderTests {
    @Test("gui_focus_owner and gui_search_state are stepped over whole and left to the shared Rust core")
    func coreOwnedCommandsAreSteppedOver() throws {
        var search = Data([1])
        appendWireU32(&search, 3)
        appendWireU32(&search, 1)
        search.append(0)
        search.append(contentsOf: [0, 6])
        search.append(contentsOf: Array("needle".utf8))
        appendWireU32(&search, 11)
        appendWireU32(&search, 2)
        search.append(0)
        var focus = Data([1, 8])
        appendWireU32(&focus, 0xA1B2_C3D4)
        appendWireU32(&focus, 0x1234_5678)
        for (opcode, body) in [(OP_GUI_FOCUS_OWNER, focus), (OP_GUI_SEARCH_STATE, search)] {
            var packet = Data([0xFF, opcode, UInt8(body.count >> 8), UInt8(body.count & 0xFF)])
            packet.append(body)
            packet.append(contentsOf: [OP_COMMIT_FRAME, 0, 0, 0, 7, 0, 0, 0, 0])
            let (command, consumed) = try decodeCommand(data: packet, offset: 1)
            #expect(command == nil, "Swift does not decode opcode \(opcode)")
            #expect(consumed == 3 + body.count)
            let (next, _) = try decodeCommand(data: packet, offset: consumed + 1)
            guard case .commitFrame(7, _) = next else {
                Issue.record("Opcode \(opcode) consumed the following command")
                return
            }
            // A command cut short of its declared length still breaks the packet.
            var truncated = Data([opcode, UInt8(body.count >> 8), UInt8(body.count & 0xFF)])
            truncated.append(body.dropLast())
            #expect(throws: ProtocolDecodeError.self) {
                _ = try decodeCommand(data: truncated, offset: 0)
            }
        }
    }

    @Test("Resident semantics decode all 65,536 guide runs")
    func decodeMaximumResidentGuideRunCount() throws {
        var body = Data()
        body.append(1)
        body.append(0)
        appendWireU16(&body, 7)
        appendWireU32(&body, 9)
        appendWireU32(&body, 0)
        appendWireU32(&body, 1)
        appendWireU32(&body, 1)
        appendWireU32(&body, 65_536)
        appendWireU64(&body, 1)
        appendWireU64(&body, 65_536)
        body.append(0x18)
        appendWireU32(&body, 0)
        appendWireU16(&body, 0)
        body.append(2)
        appendWireU16(&body, 0)
        appendWireU16(&body, 0)
        appendWireU16(&body, 0)
        appendWireU16(&body, 1)
        appendWireU32(&body, 0)
        appendWireU32(&body, 65_536)
        appendWireU32(&body, 65_536)
        for row in UInt32(0)..<65_536 {
            appendWireU32(&body, row)
            appendWireU32(&body, row + 1)
            appendWireU16(&body, UInt16(row % 8))
        }
        appendWireU32(&body, 0)
        appendWireU32(&body, 0)

        var data = Data([OP_GUI_RESIDENT_SEMANTICS])
        appendWireU32(&data, UInt32(body.count))
        data.append(body)
        let (command, size) = try decodeCommand(data: data, offset: 0)
        guard case .guiResidentSemantics(let semantics) = command else {
            Issue.record("expected resident semantics command")
            return
        }
        #expect(size == data.count)
        #expect(semantics.guideReplacements.first?.runs.count == 65_536)
    }

    @Test("Parser commands are rejected even with complete payloads")
    func rejectCompleteParserCommands() throws {
        var parseBuffer = Data([OP_PARSE_BUFFER])
        appendWireU32(&parseBuffer, 7)
        appendWireU32(&parseBuffer, 11)
        appendWireU32(&parseBuffer, 0)

        #expect(throws: ProtocolDecodeError.self) {
            _ = try decodeCommand(data: parseBuffer, offset: 0)
        }
        #expect(throws: ProtocolDecodeError.self) {
            _ = try decodeCommand(data: Data(parseBuffer.dropLast()), offset: 0)
        }

        var queryLanguage = Data([OP_QUERY_LANGUAGE_AT])
        appendWireU32(&queryLanguage, 7)
        appendWireU32(&queryLanguage, 23)
        appendWireU32(&queryLanguage, 41)

        #expect(throws: ProtocolDecodeError.self) {
            _ = try decodeCommand(data: queryLanguage, offset: 0)
        }
        #expect(throws: ProtocolDecodeError.self) {
            _ = try decodeCommand(data: Data(queryLanguage.dropLast()), offset: 0)
        }
    }

    @Test("Decode application quit response with buffer-specific failure detail")
    func decodeApplicationQuitResponse() throws {
        var body = Data()
        appendWireU32(&body, 0xA1B2_C3D4)
        body.append(ApplicationQuitResponse.Outcome.saveFailed.rawValue)
        appendWireU16(&body, 2)
        appendWireString16(&body, "notes.txt")
        appendWireString16(&body, "file changed outside Minga")

        var data = Data([OP_APPLICATION_QUIT_RESPONSE])
        appendWireU16(&data, UInt16(body.count))
        data.append(body)

        let (command, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == data.count)
        guard case .applicationQuitResponse(let response) = command else {
            Issue.record("Expected .applicationQuitResponse, got \(String(describing: command))")
            return
        }
        #expect(response.requestID == 0xA1B2_C3D4)
        #expect(response.outcome == .saveFailed)
        #expect(response.dirtyCount == 2)
        #expect(response.bufferName == "notes.txt")
        #expect(response.detail == "file changed outside Minga")
    }

    @Test("Reject malformed application quit response outcome")
    func rejectMalformedApplicationQuitOutcome() {
        let data = Data([
            OP_APPLICATION_QUIT_RESPONSE,
            0, 11,
            0, 0, 0, 1,
            0xFF,
            0, 0,
            0, 0,
            0, 0
        ])

        #expect(throws: ProtocolDecodeError.self) {
            try decodeCommand(data: data, offset: 0)
        }
    }

    @Test("A needs-you alert and its withdrawal carry the alert's identity and nothing else")
    func decodeDesktopNeedsYouLifecycle() throws {
        let bytes: [UInt8] = Array(1...16)
        let id = try #require(UUID(uuidString: "01020304-0506-0708-090A-0B0C0D0E0F10"))
        let cases: [(UInt8, AgentDesktopNotification)] = [(1, .needsYou(id)), (2, .withdrawn(id))]

        for (kind, expected) in cases {
            let data = Data([OP_AGENT_DESKTOP_NOTIFICATION, kind] + bytes)
            let (command, size) = try decodeCommand(data: data, offset: 0)
            guard case .agentDesktopNotification(let notification) = command else {
                Issue.record("Expected a desktop agent notification")
                continue
            }
            #expect(notification == expected)
            #expect(size == 18)
        }

        // Terminal-only kinds are bounded, non-rendering commands on macOS.
        for kind: UInt8 in [3, 4, 5] {
            let (command, size) = try decodeCommand(data: Data([OP_AGENT_DESKTOP_NOTIFICATION, kind] + bytes), offset: 0)
            #expect(command == nil)
            #expect(size == 18)
        }

        for kind: UInt8 in [0, 6, 255] {
            #expect(throws: ProtocolDecodeError.self) {
                try decodeCommand(data: Data([OP_AGENT_DESKTOP_NOTIFICATION, kind] + bytes), offset: 0)
            }
        }
    }

    @Test("Decode correlated native Save As request")
    func decodeNativeSaveAsRequest() throws {
        let path = "/tmp/notes.txt"
        var body = Data()
        appendWireU32(&body, 0x0102_0304)
        body.append(NativeFileDialogRequest.Kind.saveAs.rawValue)
        appendWireString16(&body, path)
        var data = Data([OP_GUI_REQUEST])
        appendWireU16(&data, UInt16(body.count))
        data.append(body)

        let (command, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == data.count)
        guard case .guiRequest(let request) = command else {
            Issue.record("Expected .guiRequest, got \(String(describing: command))")
            return
        }
        #expect(request.requestID == 0x0102_0304)
        #expect(request.kind == .saveAs)
        #expect(request.suggestedPath == path)
    }

    @Test("Reject malformed native file-dialog request")
    func rejectMalformedNativeFileDialogRequest() {
        let data = Data([OP_GUI_REQUEST, 0, 7, 0, 0, 0, 1, 0xFF, 0, 0])
        #expect(throws: ProtocolDecodeError.self) {
            try decodeCommand(data: data, offset: 0)
        }
    }

    @Test("Decode commit_frame command")
    func decodeCommitFrame() throws {
        // commit_frame (#2219): frame_seq:u32 + input_seq:u32. input_seq is the
        // echoed input correlation sequence (#2215, formerly carried by batch_end).
        let data = Data([OP_COMMIT_FRAME, 0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x10, 0x2A])
        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == 9)
        guard case .commitFrame(let frameSeq, let seq) = cmd else {
            Issue.record("Expected .commitFrame, got \(String(describing: cmd))")
            return
        }
        #expect(frameSeq == 7)
        #expect(seq == 0x0000_102A)
    }

    @Test("Decode set_link_cursor active command (#2630)")
    func decodeSetLinkCursorActive() throws {
        let data = Data([OP_SET_LINK_CURSOR, 0x01])
        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == 2)
        guard case .setLinkCursor(let active) = cmd else {
            Issue.record("Expected .setLinkCursor, got \(String(describing: cmd))")
            return
        }
        #expect(active == true)
    }

    @Test("Decode set_link_cursor inactive command (#2630)")
    func decodeSetLinkCursorInactive() throws {
        let data = Data([OP_SET_LINK_CURSOR, 0x00])
        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == 2)
        guard case .setLinkCursor(let active) = cmd else {
            Issue.record("Expected .setLinkCursor, got \(String(describing: cmd))")
            return
        }
        #expect(active == false)
    }

    @Test("Decode begin_frame command")
    func decodeBeginFrame() throws {
        // begin_frame (#2739): frame_seq:u32 + base_frame_seq:u32 + generation:u32.
        let data = Data([OP_BEGIN_FRAME, 0, 0, 0, 7, 0, 0, 0, 3, 0, 0, 0, 9])
        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == 13)
        guard case .beginFrame(let frameSeq, let baseFrameSeq, let generation) = cmd else {
            Issue.record("Expected .beginFrame, got \(String(describing: cmd))")
            return
        }
        #expect(frameSeq == 7)
        #expect(baseFrameSeq == 3)
        #expect(generation == 9)
    }

    @Test("Decode reset_probe command")
    func decodeResetProbe() throws {
        let data = Data([OP_RESET_PROBE, 0, 0, 0, 42])
        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == 5)
        guard case .resetProbe(let epoch) = cmd else {
            Issue.record("Expected .resetProbe, got \(String(describing: cmd))")
            return
        }
        #expect(epoch == 42)
        #expect(throws: ProtocolDecodeError.self) {
            _ = try decodeCommand(data: Data([OP_RESET_PROBE, 0, 0, 1]), offset: 0)
        }
    }

    @Test("The retired agent context opcode fails closed")
    func retiredAgentContextOpcodeIsRejected() throws {
        let retiredOpcode: UInt8 = 0x88
        do {
            _ = try decodeCommand(data: Data([retiredOpcode, 0, 0]), offset: 0)
            Issue.record("Retired agent context opcode decoded instead of failing closed")
        } catch ProtocolDecodeError.unknownOpcode(let opcode) {
            #expect(opcode == retiredOpcode)
        }
    }

    @Test("A visible minibuffer is stepped over through its generation and candidate identities, which the core decodes")
    func stepOverMinibufferIdentityTrailer() throws {
        var data = Data([OP_GUI_MINIBUFFER, 1, 0, 0, 3])
        appendWireString8(&data, "M-x ")
        appendWireString16(&data, "org")
        appendWireString16(&data, "")
        appendWireU16(&data, 1)
        appendWireU16(&data, 2)
        appendWireU16(&data, 20)
        for label in ["org-mode", "org-agenda"] {
            data.append(99)
            appendWireString16(&data, label)
            appendWireString16(&data, "description")
            appendWireString16(&data, "key")
            data.append(2)
            appendWireU16(&data, 0)
            appendWireU16(&data, 2)
        }
        appendWireU32(&data, 0x0102_0304)
        appendWireString16(&data, "id-mode")
        appendWireString16(&data, "id-agenda")
        let boundary = data.count
        data.append(contentsOf: [OP_GUI_MINIBUFFER, 0])
        let (command, size) = try decodeCommand(data: data, offset: 0)
        #expect(command == nil)
        #expect(size == boundary)
        for end in (boundary - 4)..<boundary {
            #expect(throws: ProtocolDecodeError.self) {
                _ = try decodeCommand(data: Data(data.prefix(end)), offset: 0)
            }
        }
    }

    @Test("Hidden minibuffer has no identity trailer")
    func hiddenMinibufferHasNoTrailer() throws {
        let (_, size) = try decodeCommand(data: Data([OP_GUI_MINIBUFFER, 0, OP_GUI_MINIBUFFER, 0]), offset: 0)
        #expect(size == 2)
    }

    @Test("Swift steps over a surface layout by its sections; the core holds the placements")
    func surfaceLayoutStepsOver() throws {
        let trailing: [UInt8] = [OP_COMMIT_FRAME, 0, 0, 0, 7, 0, 0, 0, 0]
        for layout: [UInt8] in [
            [OP_GUI_SURFACE_LAYOUT, 1, 1, 0, 15, 0, 1, 0, 4, 0, 2, 0, 45, 0, 30, 0, 20, 0, 1, 0],
            [OP_GUI_SURFACE_LAYOUT, 1, 1, 0, 2, 0, 0],
        ] {
            let data = Data(layout + trailing)
            let (command, size) = try decodeCommand(data: data, offset: 0)
            #expect(command == nil && size == layout.count)
            let (next, _) = try decodeCommand(data: data, offset: size)
            guard case .commitFrame(let seq, _) = next else {
                Issue.record("Expected trailing commit"); continue
            }
            #expect(seq == 7)
            for end in 1..<layout.count {
                #expect(throws: ProtocolDecodeError.self) { _ = try decodeCommand(data: Data(layout.prefix(end)), offset: 0) }
            }
        }
    }

    // Per-frontend framing contract (generalized from PR #2347).
    //
    // The generated direction set enumerates exactly the BEAM-to-frontend opcodes;
    // parser and input opcodes must never enter the renderer's framing contract.
    // Generated sizing owns fixed/length/sectioned boundaries. Required custom
    // commands use the live semantic decoder to find their smallest zero-filled
    // body. Only generated consumer skips may advance without a render command.
    // A trailing commit_frame guards against swallowing the next command.
    @Test("Framing contract: every beam_to_frontend opcode is exactly framed")
    func framingContractEveryFramedOpcode() throws {
        let opcodes = beamToFrontendOpcodes.sorted().map { value in
            GeneratedOpcode(
                name: SwiftRequiredOpcode(rawValue: value).map { String(describing: $0) }
                    ?? String(format: "skipped opcode 0x%02X", value),
                value: value
            )
        }
        #expect(!opcodes.isEmpty, "generated BEAM-to-frontend opcode set is empty")

        var framed = 0
        for op in opcodes {
            // Classify each opcode by its framing kind on a minimal zero body. The two
            // framing layers have different authorities and so are asserted differently:
            //
            //   .sized  -> the generated commandSize table is the authority and frames
            //              the opcode from its length fields alone, no decoder needed.
            //              An all-zero body gives zero length fields, i.e. the minimal
            //              frame, for every fixed / len16 / len32 / sectioned opcode,
            //              including ones whose hand decoder rejects empty content (the
            //              decoder's content validation is orthogonal to framing). This
            //              is the exact #2347 class: declared skipped opcodes must
            //              use their generated size, never a guessed boundary.
            //
            //   .custom -> the opcode uses bespoke framing; its live decoder owns sizing.
            //              Here the live decodeCommand IS the framing authority, so the
            //              contract drives it directly (zero-fill search, or an override
            //              for a content-strict custom).
            //
            //   .unknown/.incomplete -> invalid for a declared output opcode on
            //                          this generously sized probe; fail closed.
            let probe = [op.value] + [UInt8](repeating: 0, count: Self.maxMinimalBodyProbe)
            switch commandSize(probe) {
            case .sized:
                framed += 1
                Self.assertSizedFramesToSentinel(op: op)
            case .custom:
                framed += 1
                guard let body = Self.minimalCustomBody(for: op.value) else {
                    Issue.record("custom opcode \(op.name) (0x\(String(op.value, radix: 16))) is framed by the renderer but no minimal zero-filled body within \(Self.maxMinimalBodyProbe) bytes yields an exact live frame; its decoder likely mis-frames or needs nonzero structure. Fix the framing or add an entry to minimalBodyOverrides.")
                    continue
                }
                Self.assertCustomFramesToSentinel(op: op, body: body)
            case .unknown, .incomplete:
                Issue.record("Declared output opcode \(op.name) has no complete framing")
            }
        }

        #expect(framed == opcodes.count, "every declared output opcode must be framed")
    }

    // commit_frame is a complete fixed:9 command appended as the sentinel.
    static let commitFrameSentinel: [UInt8] = [OP_COMMIT_FRAME, 0, 0, 0, 7, 0, 0, 0, 0]

    // Bounds the zero-fill search for custom opcodes. The largest known minimal bounded
    // custom frame is well under this; a failed search stays fast and unambiguous.
    static let maxMinimalBodyProbe = 64

    // Hand-built minimal bodies for CUSTOM opcodes whose live decoder rejects an all-zero
    // body and requires a nonzero inner length field. Keyed by opcode value. Empty today;
    // a new custom opcode that needs nonzero structure goes here, and until it does the
    // contract fails and names it.
    static let minimalBodyOverrides: [UInt8: [UInt8]] = [:]

    // assertSizedFramesToSentinel asserts the generated commandSize authority frames a
    // sized opcode exactly. The body is a zero-filled command of the authority's own
    // size (zero length fields = minimal). The trailing commit_frame must then size as
    // its own 9-byte command: a sizer that fell back to data.count on this minimal body
    // would consume the sentinel and fail (the #2322 sentinel guarantee).
    static func assertSizedFramesToSentinel(op: GeneratedOpcode) {
        let label = "\(op.name) (0x\(String(op.value, radix: 16)))"
        // Resolve the authority's size for a minimal zero body of this opcode.
        let probe = [op.value] + [UInt8](repeating: 0, count: maxMinimalBodyProbe)
        guard case .sized(let size) = commandSize(probe), size >= 1, size <= 1 + maxMinimalBodyProbe else {
            Issue.record("\(label): expected a sized framing on a minimal body")
            return
        }
        var body = [UInt8](repeating: 0, count: size)
        body[0] = op.value

        let framed = body + commitFrameSentinel
        guard case .sized(let framedFirst) = commandSize(framed), framedFirst == size else {
            Issue.record("\(label): commandSize re-framed the minimal body to a different size with the sentinel appended; the framing is not stable")
            return
        }
        // The sentinel must remain an intact, separately-sized commit_frame.
        let trailing = Array(framed[size...])
        guard case .sized(let sentinelSize) = commandSize(trailing), sentinelSize == commitFrameSentinel.count else {
            Issue.record("\(label): the trailing commit_frame did not size as a standalone 9-byte command (got \(commandSize(trailing))); the opcode frame over-read into the sentinel")
            return
        }

        // And the live decodeCommand must advance by exactly that size: a sized opcode
        // is either decoded or skipped, but never consumes past its commandSize bound.
        // A content-strict decoder may throw .malformed on this synthetic minimal body;
        // that is a content concern, not a framing one, so only a size mismatch fails.
        if let (_, liveSize) = try? decodeCommand(data: Data(framed), offset: 0) {
            if liveSize != size {
                Issue.record("\(label): live decodeCommand advanced \(liveSize) bytes, want \(size) (the commandSize authority); the live path disagrees with the framing table")
            }
        }
    }

    static func minimalCustomBody(for opcode: UInt8) -> [UInt8]? {
        if let override = minimalBodyOverrides[opcode] {
            return customFramesExactly(override) ? override : nil
        }
        for n in 0...maxMinimalBodyProbe {
            var candidate = [UInt8](repeating: 0, count: 1 + n)
            candidate[0] = opcode
            if customFramesExactly(candidate) {
                return candidate
            }
        }
        return nil
    }

    // customFramesExactly reports whether a custom body ++ commit_frame decodes through
    // the live path as exactly [body's command, commit_frame]: the first command consumes
    // exactly body.count and the trailing 9 bytes decode as commit_frame. A decoder that
    // throws on a too-short probe, or mis-sizes and swallows the sentinel, returns false
    // so the search continues; a length that genuinely frames converges.
    static func customFramesExactly(_ body: [UInt8]) -> Bool {
        let data = Data(body + commitFrameSentinel)
        guard let (_, size) = try? decodeCommand(data: data, offset: 0) else { return false }
        guard size == body.count else { return false }
        guard let (next, _) = try? decodeCommand(data: data, offset: size) else { return false }
        if case .commitFrame = next { return true }
        return false
    }

    static func assertCustomFramesToSentinel(op: GeneratedOpcode, body: [UInt8]) {
        let data = Data(body + commitFrameSentinel)
        let label = "\(op.name) (0x\(String(op.value, radix: 16)))"
        do {
            let (_, size) = try decodeCommand(data: data, offset: 0)
            guard size == body.count else {
                Issue.record("\(label): live decoder framed to \(size) bytes, want \(body.count); the custom opcode was mis-sized and swallowed or split the commit_frame sentinel")
                return
            }
            let (next, _) = try decodeCommand(data: data, offset: size)
            guard case .commitFrame = next else {
                Issue.record("\(label): trailing command is \(String(describing: next)), want .commitFrame; the custom frame did not stop at the sentinel boundary")
                return
            }
        } catch {
            Issue.record("\(label): live decode threw while framing a minimal custom payload: \(error)")
        }
    }

    struct GeneratedOpcode {
        let name: String
        let value: UInt8
    }


    @Test("Decode protocol_error command")
    func decodeProtocolError() throws {
        let message = "protocol_version mismatch: frontend 1, beam 2"
        let messageBytes = Array(message.utf8)
        var data = Data([OP_PROTOCOL_ERROR, UInt8(messageBytes.count >> 8), UInt8(messageBytes.count & 0xFF)])
        data.append(contentsOf: messageBytes)
        // A trailing commit_frame proves the len16 frame is bounded.
        data.append(contentsOf: [OP_COMMIT_FRAME, 0, 0, 0, 0, 0, 0, 0, 0])

        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == 3 + messageBytes.count)
        guard case .protocolError(let decoded) = cmd else {
            Issue.record("Expected .protocolError, got \(String(describing: cmd))")
            return
        }
        #expect(decoded == message)

        // The next command must still decode from the bounded offset.
        let (next, _) = try decodeCommand(data: data, offset: size)
        guard case .commitFrame = next else {
            Issue.record("Expected trailing .commitFrame, got \(String(describing: next))")
            return
        }
    }

    @Test("Decode protocol_error rejects truncated payloads")
    func decodeProtocolErrorTruncated() {
        #expect(throws: ProtocolDecodeError.self) {
            _ = try decodeCommand(data: Data([OP_PROTOCOL_ERROR, 0x00]), offset: 0)
        }
        #expect(throws: ProtocolDecodeError.self) {
            _ = try decodeCommand(data: Data([OP_PROTOCOL_ERROR, 0x00, 0x05, 0x68, 0x69]), offset: 0)
        }
    }

    @Test("Decode set_cursor_shape command")
    func decodeSetCursorShape() throws {
        let data = Data([OP_SET_CURSOR_SHAPE, CURSOR_BEAM])
        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == 2)
        guard case .setCursorShape(let shape) = cmd else {
            Issue.record("Expected .setCursorShape, got \(String(describing: cmd))")
            return
        }
        #expect(shape == .beam)
    }

    @Test("Decode gui_cursor_animation command")
    func decodeGuiCursorAnimation() throws {
        let data = Data([OP_GUI_CURSOR_ANIMATION, 0x00, 0x01, 0x00])
        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == 4)
        guard case .guiCursorAnimation(let enabled) = cmd else {
            Issue.record("Expected .guiCursorAnimation, got \(String(describing: cmd))")
            return
        }
        #expect(enabled == false)
    }

    @Test("gui_sidebars is stepped over by its length; the shared Rust core decodes it")
    func decodeGuiSidebars() throws {
        var payload = Data()
        payload.append(1)
        appendConfigStateU16(&payload, 2)
        appendConfigStateString16(&payload, "file_tree")

        appendConfigStateString16(&payload, "file_tree")
        appendConfigStateString16(&payload, "File Tree")
        appendConfigStateString16(&payload, "file_tree")
        appendConfigStateString16(&payload, "folder")
        appendConfigStateU16(&payload, 10)
        payload.append(0x03)
        appendConfigStateU16(&payload, 32)
        appendConfigStateU16(&payload, UInt16.max)

        appendConfigStateString16(&payload, "git_status")
        appendConfigStateString16(&payload, "Git Status")
        appendConfigStateString16(&payload, "git_status")
        appendConfigStateString16(&payload, "point.3.filled.connected.trianglepath.dotted")
        appendConfigStateU16(&payload, 20)
        payload.append(0x00)
        appendConfigStateU16(&payload, 30)
        appendConfigStateU16(&payload, 7)

        var encoded = Data([OP_GUI_SIDEBARS])
        appendConfigStateU32(&encoded, UInt32(payload.count))
        encoded.append(payload)

        let (cmd, size) = try decodeCommand(data: encoded, offset: 0)
        #expect(cmd == nil && size == encoded.count)
    }

    @Test("Decode multiple commands in one payload")
    func decodeMultipleCommands() throws {
        // Transport survivors only: set_cursor_shape(2) + set_window_bg(4) + commit_frame(9).
        var data = Data()
        data.append(OP_SET_CURSOR_SHAPE)
        data.append(CURSOR_BLOCK)
        data.append(OP_SET_WINDOW_BG)
        data.append(contentsOf: [0x28, 0x2C, 0x34])
        data.append(OP_COMMIT_FRAME)
        data.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 0]) // commit_frame frame_seq + echoed input_seq (fixed:9, #2219/#2215)

        var commands: [RenderCommand] = []
        try decodeCommands(from: data) { cmd in
            commands.append(cmd)
        }
        #expect(commands.count == 3)
    }

    @Test("Decode set_window_bg command")
    func decodeSetWindowBg() throws {
        let data = Data([OP_SET_WINDOW_BG, 0x28, 0x2C, 0x34])
        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == 4)
        guard case .setWindowBg(let r, let g, let b) = cmd else {
            Issue.record("Expected .setWindowBg, got \(String(describing: cmd))")
            return
        }
        #expect(r == 0x28)
        #expect(g == 0x2C)
        #expect(b == 0x34)
    }

    @Test("Decode set_font command with ligatures enabled, regular weight")
    func decodeSetFont() throws {
        var data = Data()
        data.append(OP_SET_FONT)
        data.append(contentsOf: [0x00, 0x0E]) // size=14
        data.append(0x02) // weight=regular
        data.append(0x01) // ligatures=true
        let name = "JetBrains Mono"
        data.append(contentsOf: [UInt8(name.utf8.count >> 8), UInt8(name.utf8.count & 0xFF)])
        data.append(contentsOf: name.utf8)

        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == 1 + 6 + name.utf8.count)
        guard case .setFont(let family, let fontSize, let ligatures, let weight) = cmd else {
            Issue.record("Expected .setFont, got \(String(describing: cmd))")
            return
        }
        #expect(family == "JetBrains Mono")
        #expect(fontSize == 14)
        #expect(weight == 2)
        #expect(ligatures == true)
    }

    @Test("Decode set_font command with ligatures disabled, bold weight")
    func decodeSetFontNoLigatures() throws {
        var data = Data()
        data.append(OP_SET_FONT)
        data.append(contentsOf: [0x00, 0x0D]) // size=13
        data.append(0x05) // weight=bold
        data.append(0x00) // ligatures=false
        let name = "Menlo"
        data.append(contentsOf: [0x00, UInt8(name.utf8.count)])
        data.append(contentsOf: name.utf8)

        let (cmd, _) = try decodeCommand(data: data, offset: 0)
        guard case .setFont(let family, let fontSize, let ligatures, let weight) = cmd else {
            Issue.record("Expected .setFont, got \(String(describing: cmd))")
            return
        }
        #expect(family == "Menlo")
        #expect(fontSize == 13)
        #expect(weight == 5)
        #expect(ligatures == false)
    }

    @Test("Reject parser highlight commands instead of silently skipping")
    func rejectHighlightOpcodes() throws {
        // set_language with buffer_id=1 and name "elixir"
        var data = Data()
        data.append(OP_SET_LANGUAGE)
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x01]) // buffer_id=1
        data.append(contentsOf: [0x00, 0x06]) // name_len=6
        data.append(contentsOf: "elixir".utf8)

        #expect(throws: ProtocolDecodeError.self) {
            _ = try decodeCommand(data: data, offset: 0)
        }
    }
}
