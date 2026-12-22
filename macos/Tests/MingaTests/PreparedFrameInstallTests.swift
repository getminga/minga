/// The main thread installs frames the reader thread prepared (#5804): it checks the prepared packet was settled on the core's own state, installs it and assigns what was prepared, and settles anything else the ordinary way, counting it.

import Foundation
import MingaCore
import MingaProtocol
import MingaRustCore
import MingaUI
import Synchronization
import Testing

@Suite("Prepared frame install")
@MainActor
struct PreparedFrameInstallTests {
    private static func status(line: UInt32) -> StatusBarUpdate {
        StatusBarUpdate(
            contentKind: 0, mode: 0, cursorLine: line, cursorCol: 1, lineCount: 100,
            flags: 0, lspStatus: 0, gitBranch: "",
            message: "", filetype: "", errorCount: 0, warningCount: 0,
            modelName: "", messageCount: 0, sessionStatus: 0, infoCount: 0,
            hintCount: 0, macroRecording: 0, parserStatus: 0, agentStatus: 0,
            gitAdded: 0, gitModified: 0, gitDeleted: 0, icon: "",
            iconColorR: 0, iconColorG: 0, iconColorB: 0, filename: "",
            backgroundSubagentCount: 0,
            backgroundSubagentLabel: ""
        )
    }

    /// Frame `frameSeq` carrying a status bar at `line`: a keyframe for the first, a delta on the one before after that.
    private static func frame(_ frameSeq: UInt32) -> [FrameCommand] {
        frameSeq == 1
            ? CoreFrameHarness.keyframe(frameSeq: 1)
            : CoreFrameHarness.delta(frameSeq: frameSeq, base: frameSeq - 1)
    }

    /// The packet as the reader thread hands it over: framed, then prepared by the dispatcher's preparer.
    private static func readerPacket(_ frameSeq: UInt32, harness: CoreFrameHarness, dispatcher: CommandDispatcher) -> InboundPacket {
        let framed = harness.packet(frame(frameSeq), coreOnly: CoreFrameHarness.statusBar(status(line: frameSeq)))
        let prepared = dispatcher.preparer.prepare(framed.deliveries)
        return InboundPacket(deliveries: framed.deliveries, prepared: prepared, packetBytes: framed.packetBytes)
    }

    @Test("packets the reader thread prepared install with no fallback and publish what the core committed")
    func preparedPacketsInstall() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)

        for frameSeq: UInt32 in 1...3 {
            let packet = Self.readerPacket(frameSeq, harness: harness, dispatcher: dispatcher)
            #expect(packet.prepared != nil, "the reader prepares every packet for a core authority")
            #expect(dispatcher.lastCommittedFrameSeq == frameSeq - 1, "preparing commits nothing")
            dispatcher.dispatch(packet)
            #expect(dispatcher.lastCommittedFrameSeq == frameSeq)
            #expect(gui.statusBarState.cursorLine == frameSeq)
        }
        #expect(dispatcher.preparedFallbackCount == 0)
        #expect(dispatcher.preparedOnMainCount == 0)
        #expect(dispatcher.preparedInstallCount == 3)
        #expect(dispatcher.publicationCount == 3)
        #expect(harness.statusOpcodes == [0x0A, 0x0A, 0x0A], "each installed frame is acknowledged once, after it publishes")
    }

    @Test("a packet prepared on a state the core has left settles the ordinary way, is counted, and publishes the same frame")
    func stalePreparedPacketFallsBack() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        dispatcher.dispatch(Self.readerPacket(1, harness: harness, dispatcher: dispatcher))

        let stale = Self.readerPacket(2, harness: harness, dispatcher: dispatcher)
        // The core moves on outside any packet the dispatcher saw, so the packet above was prepared on a state it no longer holds.
        harness.core.receive(harness.packet([.setTitle("moved on")]).deliveries)
        while harness.core.step() != .exhausted {}
        _ = harness.core.takeEffects()

        dispatcher.dispatch(stale)
        #expect(dispatcher.preparedFallbackCount == 1)
        #expect(dispatcher.lastCommittedFrameSeq == 2)
        #expect(gui.statusBarState.cursorLine == 2)

        // The next packet is prepared on what the fallback published, and installs.
        dispatcher.dispatch(Self.readerPacket(3, harness: harness, dispatcher: dispatcher))
        #expect(dispatcher.preparedFallbackCount == 1)
        #expect(dispatcher.lastCommittedFrameSeq == 3)
        #expect(gui.statusBarState.cursorLine == 3)
        #expect(harness.statusOpcodes == [0x0A, 0x0A, 0x0A], "the fallback acknowledges its frame exactly once")
    }

    @Test("the protocol reader prepares every packet on its own thread, and the main thread installs each one")
    func readerPreparesEveryPacket() async throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        dispatcher.readerPrepares = true
        let frames: UInt32 = 4
        var stream = Data()
        for frameSeq in 1...frames {
            let payload = CoreFrameHarness.payload(Self.frame(frameSeq), coreOnly: CoreFrameHarness.statusBar(Self.status(line: frameSeq)))
            withUnsafeBytes(of: UInt32(payload.count).bigEndian) { stream.append(contentsOf: $0) }
            stream.append(payload)
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("minga-reader-prepares-\(UUID().uuidString).bin")
        try stream.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        // The app's one-slot handoff: the reader takes admission before each read, and the main thread gives it back only after dispatching the packet before, so the reader always prepares on what the main thread published.
        // Created at zero and released once for the first read: libdispatch traps when a semaphore is freed below its initial value, which the reader's last, end-of-input acquire leaves it at.
        let admission = DispatchSemaphore(value: 0)
        admission.signal()
        let preparedOffMain = Mutex(true)
        let (packets, delivered) = AsyncStream<InboundPacket>.makeStream()
        let preparer = dispatcher.preparer
        let reader = ProtocolReader(
            input: handle,
            prepare: { deliveries in preparer.prepare(deliveries) },
            onFramed: { _ in
                if Thread.isMainThread { preparedOffMain.withLock { $0 = false } }
            },
            handler: { delivered.yield($0) },
            onDisconnect: { _ in delivered.finish() },
            acquireAdmission: {
                admission.wait()
                return true
            }
        )
        reader.start()
        var received = 0
        for await packet in packets {
            #expect(packet.prepared != nil, "the reader hands over every packet prepared")
            dispatcher.dispatch(packet)
            received += 1
            admission.signal()
        }

        #expect(received == Int(frames))
        #expect(preparedOffMain.withLock { $0 })
        #expect(dispatcher.lastCommittedFrameSeq == frames)
        #expect(gui.statusBarState.cursorLine == frames)
        #expect(dispatcher.preparedInstallCount == Int(frames))
        #expect(dispatcher.preparedFallbackCount == 0)
        #expect(dispatcher.preparedOnMainCount == 0)
        #expect(harness.statusOpcodes == Array(repeating: 0x0A, count: Int(frames)))
    }

    @Test("the install path reads no core snapshot and projects nothing on the main thread")
    func installPathOnlyAssigns() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("Sources/Renderer/CommandDispatcher.swift"),
            encoding: .utf8
        )
        // Every function a prepared packet runs on the main thread between `dispatch` and its status: installing, publishing, and assigning each prepared surface.
        let fastPath = [
            "private func install(_ packet: PreparedPacket)",
            "private func settle(\n        _ settlement: MingaFrameSettlement, publication: PreparedPublication?",
            "private func publishApplied(_ publication: PreparedPublication",
            "private func publish(_ publication: PreparedPublication",
            "private func applyKeyboardOverlays(_ chrome: PreparedChrome",
            "private func applyAgentSurfaces(_ chrome: PreparedChrome",
            "private func applyAgentChat(_ chat: AgentChatProjection?",
            "private func applyEditorPopups(_ chrome: PreparedChrome",
            "private func applySidebarSurfaces(_ chrome: PreparedChrome",
            "private func applyExtensionChrome(_ chrome: PreparedChrome",
            "private func applyShellChrome(_ chrome: PreparedChrome",
            "private func applyListDrawers(_ chrome: PreparedChrome",
        ]
        // A core snapshot accessor, a snapshot comparison, or a projection from one: the work the reader thread does.
        let forbidden = [
            "Snapshot()", "MingaChromeSnapshot", "MingaEditorSnapshot", "MingaConversationSnapshot",
            "hasSame", "projected(", ".prepare(", "frameAuthority.step", "takeEffects",
        ]
        for signature in fastPath {
            let body = try #require(Self.body(of: signature, in: source), "\(signature) is missing")
            for token in forbidden {
                #expect(!body.contains(token), "\(signature) uses \(token) on the main thread")
            }
        }
    }

    /// The text of the function whose declaration starts with `signature`, through its closing brace.
    private static func body(of signature: String, in source: String) -> Substring? {
        guard let start = source.range(of: signature) else { return nil }
        guard let open = source[start.upperBound...].firstIndex(of: "{") else { return nil }
        var depth = 0
        var index = open
        while index < source.endIndex {
            switch source[index] {
            case "{": depth += 1
            case "}":
                depth -= 1
                if depth == 0 { return source[start.lowerBound...index] }
            default: break
            }
            index = source.index(after: index)
        }
        return nil
    }
}
