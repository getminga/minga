import CMingaMacosCore
import Foundation

/// Owning Swift 6 handle around the Rust protocol assembler and committed `minga_model::Model`.
///
/// `MingaCoreSession` is move-only (`~Copyable`) with deterministic `deinit` cleanup.
/// Zero-copy row accessors (`withWindowRow`) borrow directly from the currently committed
/// Rust `RowContent` allocation; Swift exclusivity rules statically prevent mutating the
/// session while a row borrow is active.
public struct MingaCoreSession: ~Copyable {
    private let handle: OpaquePointer

    /// Wire protocol version compiled into the linked `minga-wire` crate.
    public static var protocolVersion: UInt16 {
        minga_core_protocol_version()
    }

    /// Creates a fresh core session before any frame has been committed.
    public init() {
        guard let created = minga_core_new() else {
            preconditionFailure("minga_core_new returned NULL")
        }
        self.handle = created
    }

    deinit {
        minga_core_free(handle)
    }

    /// Resets admission identity after `reset_probe`, preserving committed snapshots, chrome, and any active quit handshake until a replacement keyframe publishes.
    public mutating func resetConnection() {
        minga_core_reset_connection(handle)
    }

    /// Monotonic revision counter incremented on each newly committed frame (0 before the first).
    public var revision: UInt64 {
        minga_core_revision(handle)
    }

    /// Committed frame identity (`generation` and `frameSeq`), or `nil` before the first frame.
    public var frameIdentity: MingaFrameIdentity? {
        let raw = minga_core_frame_identity(handle)
        guard raw.has_identity else { return nil }
        return MingaFrameIdentity(generation: raw.generation, frameSeq: raw.frame_seq)
    }

    /// Summary of key RGB colors (`0xRRGGBB`) from the committed theme and window background.
    public var themeSummary: MingaThemeSummary {
        MingaThemeSummary(minga_core_theme_summary(handle))
    }

    /// Looks up one committed theme color slot (`0xRRGGBB`), or `nil` if unset.
    public borrowing func themeRGB(slotID: UInt8) -> UInt32? {
        var rgb: UInt32 = 0
        guard minga_core_theme_rgb(handle, slotID, &rgb) else {
            return nil
        }
        return rgb
    }

    /// Active primary font configuration, or `nil` if `set_font` has not been received yet.
    public var fontConfig: MingaFontConfig? {
        let raw = minga_core_font(handle)
        guard raw.has_font else { return nil }
        let family: String
        if let ptr = raw.family_ptr, raw.family_len > 0 {
            let buffer = UnsafeBufferPointer(start: ptr, count: Int(raw.family_len))
            family = String(decoding: buffer, as: UTF8.self)
        } else {
            family = ""
        }
        return MingaFontConfig(
            family: family,
            size: raw.size,
            weight: raw.weight,
            ligatures: raw.ligatures,
            lineSpacingX100: raw.line_spacing_x100
        )
    }

    /// Looks up a secondary font family registered via `register_font` (0x52).
    public borrowing func registeredFontFamily(fontID: UInt8) -> String? {
        var ptr: UnsafePointer<UInt8>?
        var len: Int = 0
        guard minga_core_registered_font(handle, fontID, &ptr, &len) else {
            return nil
        }
        guard let ptr, len > 0 else {
            return ""
        }
        let buffer = UnsafeBufferPointer(start: ptr, count: len)
        return String(decoding: buffer, as: UTF8.self)
    }

    /// Number of committed windows in the model.
    public var windowCount: Int {
        Int(minga_core_window_count(handle))
    }

    /// Returns snapshots of all committed windows in ascending `windowID` order.
    public borrowing func windows() -> [WindowSnapshot] {
        let count = windowCount
        var result: [WindowSnapshot] = []
        result.reserveCapacity(count)
        for index in 0..<count {
            if let snapshot = window(at: index) {
                result.append(snapshot)
            }
        }
        return result
    }

    /// Returns the window snapshot at `index` (ascending `windowID` order).
    public borrowing func window(at index: Int) -> WindowSnapshot? {
        guard index >= 0 else { return nil }
        var meta = CMingaMacosCore.MingaWindowMeta()
        guard minga_core_window_meta(handle, index, &meta) else {
            return nil
        }
        return WindowSnapshot(meta)
    }

    /// Returns the window snapshot for `windowID`, or `nil` if absent.
    public borrowing func window(id windowID: UInt16) -> WindowSnapshot? {
        var meta = CMingaMacosCore.MingaWindowMeta()
        guard minga_core_window_meta_by_id(handle, windowID, &meta) else {
            return nil
        }
        return WindowSnapshot(meta)
    }

    /// Number of committed rows in `windowID`'s row store (0 if not found).
    public borrowing func rowCount(windowID: UInt16) -> Int {
        Int(minga_core_window_row_count(handle, windowID))
    }

    /// Provides zero-copy borrowed access to one row's metadata and UTF-8 bytes.
    ///
    /// The `UnsafeBufferPointer<UInt8>` passed to `body` points directly into the committed
    /// Rust `RowContent` allocation and must not escape `body`.
    public borrowing func withWindowRow<Result>(
        windowID: UInt16,
        rowIndex: Int,
        _ body: (WindowRowView, UnsafeBufferPointer<UInt8>) throws -> Result
    ) rethrows -> Result? {
        guard rowIndex >= 0 else { return nil }
        var raw = CMingaMacosCore.MingaWindowRowView()
        guard minga_core_window_row(handle, windowID, rowIndex, &raw) else {
            return nil
        }
        let view = WindowRowView(raw)
        let buffer = UnsafeBufferPointer(start: raw.text_ptr, count: Int(raw.text_len))
        return try body(view, buffer)
    }

    /// Reads one highlight span at `spanIndex` on `rowIndex` of `windowID`.
    public borrowing func rowSpan(windowID: UInt16, rowIndex: Int, spanIndex: Int) -> RowSpan? {
        guard rowIndex >= 0, spanIndex >= 0 else { return nil }
        var raw = CMingaMacosCore.MingaRowSpan()
        guard minga_core_window_row_span(handle, windowID, rowIndex, spanIndex, &raw) else {
            return nil
        }
        return RowSpan(raw)
    }

    /// Reads all highlight spans for `rowIndex` of `windowID`.
    public borrowing func rowSpans(windowID: UInt16, rowIndex: Int) -> [RowSpan] {
        guard rowIndex >= 0 else { return [] }
        var rawRow = CMingaMacosCore.MingaWindowRowView()
        guard minga_core_window_row(handle, windowID, rowIndex, &rawRow) else {
            return []
        }
        let count = Int(rawRow.span_count)
        var spans: [RowSpan] = []
        spans.reserveCapacity(count)
        for index in 0..<count {
            var rawSpan = CMingaMacosCore.MingaRowSpan()
            if minga_core_window_row_span(handle, windowID, rowIndex, index, &rawSpan) {
                spans.append(RowSpan(rawSpan))
            }
        }
        return spans
    }

    /// Takes one packet's deliveries from the reader thread; `settleStep()` settles them in wire order.
    public mutating func receive(_ deliveries: MingaInboundDeliveries) {
        minga_core_receive(handle, deliveries.take())
    }

    /// Settles the next waiting delivery. The core alone decides whether a frame commits; Swift passes no verdict. The frame's status lands in the outbound queue (`takeOutbound()`) and a committed frame's effects in the effect queue (`takeEffect()`).
    public mutating func settleStep() -> MingaSettleStep {
        var raw = CMingaMacosCore.MingaSettlement()
        switch minga_core_settle_step(handle, &raw) {
        case 1: return .outOfBand
        case 2: return .settled(MingaFrameSettlement(raw))
        default: return .exhausted
        }
    }

    /// A copy of the session's current state, for the reader thread to settle its next packet on (`MingaCoreFork.prepare(_:)`). It shares everything with the session, so taking it costs a few reference counts.
    public borrowing func fork() -> MingaCoreFork {
        guard let fork = MingaCoreFork(minga_core_fork(handle)) else {
            preconditionFailure("minga_core_fork returned NULL")
        }
        return fork
    }

    /// The token naming the session's current state. Every settlement, reset and replaced connection changes it, and no token repeats, so a fork or prepared step with this token was taken from exactly this state.
    public var token: UInt64 {
        minga_core_token(handle)
    }

    /// Installs step `index` of `packet`: the session takes the state the step left, exactly as if it had settled the step's delivery itself, but only while its own state is the one the step was settled on and no delivery waits to be settled first. Returns whether it did; a refused step changes nothing. The step's statuses and effects stay with `packet` (`MingaPreparedStep`).
    public mutating func install(_ packet: MingaPreparedPacket, step index: Int) -> Bool {
        minga_core_install(handle, packet.handle, index)
    }

    /// Hands the session `packet`'s deliveries from step `index` on, to settle the ordinary way with `settleStep()`: the path for a packet whose steps the session could not install. A delivery is handed over at most once.
    public mutating func receive(_ packet: MingaPreparedPacket, from index: Int) {
        minga_core_receive_prepared(handle, packet.handle, index)
    }

    /// A new connection replaced the old one: forgets its frames, chrome, waiting deliveries, statuses and effects, and keeps the quit handshake.
    public mutating func replaceConnection() {
        minga_core_replace_connection(handle)
    }

    /// Test seam: feeds raw `{:packet, 4}` stream bytes and settles every frame with no Swift check. The app frames on its reader thread with `MingaInboundFramer`.
    @discardableResult
    public mutating func feedBytes(_ bytes: UnsafeRawBufferPointer) -> MingaFeedStatus {
        var status = CMingaMacosCore.MingaFeedStatus()
        let ptr = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self)
        _ = minga_core_feed_bytes(handle, ptr, bytes.count, &status)
        return MingaFeedStatus(status)
    }

    /// Feeds raw `{:packet, 4}` stream bytes from `Data` into the core.
    @discardableResult
    public mutating func feedData(_ data: Data) -> MingaFeedStatus {
        data.withUnsafeBytes { buffer in
            feedBytes(buffer)
        }
    }

    /// Pops the next queued `{:packet, 4}` outbound response (such as `frame_applied` or `frame_rejected`).
    public mutating func takeOutbound() -> Data? {
        var buffer = CMingaMacosCore.MingaByteBuffer()
        guard minga_core_take_outbound(handle, &buffer) else {
            return nil
        }
        defer { minga_core_free_bytes(buffer) }
        guard let ptr = buffer.ptr, buffer.len > 0 else {
            return Data()
        }
        return Data(bytes: ptr, count: Int(buffer.len))
    }

    /// Drains all queued `{:packet, 4}` outbound responses in FIFO order.
    public mutating func drainOutbound() -> [Data] {
        var packets: [Data] = []
        while let packet = takeOutbound() {
            packets.append(packet)
        }
        return packets
    }

    /// Summary of the committed platform-neutral chrome published with the current revision.
    public var chromeSummary: MingaChromeSummary {
        MingaChromeSummary(minga_core_chrome_summary(handle))
    }

    /// Per-window chrome metadata for `windowID`, or `nil` if `windowID` has no chrome.
    public borrowing func windowChrome(id windowID: UInt16) -> MingaWindowChrome? {
        var raw = CMingaMacosCore.MingaWindowChromeMeta()
        guard minga_core_window_chrome(handle, windowID, &raw) else {
            return nil
        }
        return MingaWindowChrome(raw)
    }

    /// The chrome the last published frame left, as an immutable snapshot that later frames never change. Take it at the settlement that publishes the frame, so chrome and windows come from the same frame.
    public borrowing func chromeSnapshot() -> MingaChromeSnapshot {
        guard let snapshot = MingaChromeSnapshot(minga_core_chrome_snapshot(handle)) else {
            preconditionFailure("minga_core_chrome_snapshot returned NULL")
        }
        return snapshot
    }

    /// The editor panes the last published frame left, as an immutable snapshot that later frames never change and any thread can read. Take it beside `chromeSnapshot()` at the settlement that publishes the frame, so the panes and the chrome come from the same frame.
    public borrowing func editorSnapshot() -> MingaEditorSnapshot {
        guard let snapshot = MingaEditorSnapshot(minga_core_editor_snapshot(handle)) else {
            preconditionFailure("minga_core_editor_snapshot returned NULL")
        }
        return snapshot
    }

    /// The agent conversation the last published frame left, as an immutable snapshot that later frames never change. Take it beside `chromeSnapshot()` at the settlement that publishes the frame, so the chat and the chrome come from the same frame.
    public borrowing func conversationSnapshot() -> MingaConversationSnapshot {
        guard let snapshot = MingaConversationSnapshot(minga_core_conversation_snapshot(handle)) else {
            preconditionFailure("minga_core_conversation_snapshot returned NULL")
        }
        return snapshot
    }

    /// Pops the next queued post-frame or out-of-band effect.
    public mutating func takeEffect() -> MingaCoreEffect? {
        var raw = CMingaMacosCore.MingaCoreEffect()
        guard minga_core_take_effect(handle, &raw) else {
            return nil
        }
        defer { minga_core_free_effect(raw) }
        return MingaCoreEffect(raw)
    }

    /// Drains all queued post-frame or out-of-band effects in FIFO order.
    public mutating func drainEffects() -> [MingaCoreEffect] {
        var effects: [MingaCoreEffect] = []
        while let effect = takeEffect() {
            effects.append(effect)
        }
        return effects
    }

    // MARK: - Application quit handshake

    /// Quit was chosen. `pending` says whether the host waits (`terminateLater`) or cancels.
    public mutating func quitBegin(waitingForFirstFrame: Bool) -> MingaQuitDirectives {
        quitEvent(0, flag: waitingForFirstFrame)
    }

    /// The first frame arrived; a Quit deferred during startup now asks the core.
    public mutating func quitStartupDidFinish() -> MingaQuitDirectives { quitEvent(1) }

    /// Reports whether the request named by `requestToSend` was written.
    public mutating func quitRequestSent(delivered: Bool) -> MingaQuitDirectives { quitEvent(2, flag: delivered) }

    /// The core process ended.
    public mutating func quitCoreDidExit() -> MingaQuitDirectives { quitEvent(3) }

    /// A new core connection replaced the old one.
    public mutating func quitReplaceConnection() -> MingaQuitDirectives { quitEvent(4) }

    /// The reader saw the transport close.
    public mutating func quitTransportDidDisconnect() -> MingaQuitDirectives { quitEvent(5) }

    /// A broken transport did not confirm the quit within its recovery window.
    public mutating func quitTransportRecoveryDidExpire() -> MingaQuitDirectives { quitEvent(6) }

    /// Startup failed before the first frame.
    public mutating func quitStartupDidFail() -> MingaQuitDirectives { quitEvent(7) }

    /// Applies one `application_quit_response`, or returns `nil` when it does not match the active request.
    public mutating func quitReceive(
        requestID: UInt32,
        outcome: UInt8,
        dirtyCount: UInt16,
        bufferName: String,
        detail: String
    ) -> MingaQuitDirectives? {
        var raw = CMingaMacosCore.MingaQuitDirectives()
        let name = Array(bufferName.utf8)
        let detailBytes = Array(detail.utf8)
        let matched = name.withUnsafeBufferPointer { namePtr in
            detailBytes.withUnsafeBufferPointer { detailPtr in
                minga_core_quit_receive(
                    handle, requestID, outcome, dirtyCount,
                    namePtr.baseAddress, namePtr.count,
                    detailPtr.baseAddress, detailPtr.count,
                    &raw
                )
            }
        }
        guard matched else { return nil }
        return Self.directives(raw)
    }

    /// Where the active quit attempt stands.
    public mutating func quitPhase() -> MingaQuitPhase {
        var requestID: UInt32 = 0
        switch minga_core_quit_phase(handle, &requestID) {
        case 1: return .awaitingStartup
        case 2: return .awaitingResponse(requestID: requestID)
        case 3: return .awaitingDecision(requestID: requestID)
        case 4: return .proceeding(requestID: requestID)
        default: return .idle
        }
    }

    private mutating func quitEvent(_ event: UInt8, flag: Bool = false) -> MingaQuitDirectives {
        var raw = CMingaMacosCore.MingaQuitDirectives()
        guard minga_core_quit_event(handle, event, flag, &raw) else {
            preconditionFailure("minga_core_quit_event rejected event \(event)")
        }
        return Self.directives(raw)
    }

    private static func directives(_ raw: CMingaMacosCore.MingaQuitDirectives) -> MingaQuitDirectives {
        defer { minga_core_free_quit_directives(raw) }
        let failure = raw.failure.len > 0 ? String(decoding: copyBuffer(raw.failure), as: UTF8.self) : nil
        return MingaQuitDirectives(
            requestToSend: raw.has_request ? raw.request_id : nil,
            replyToHost: raw.reply_to_host == 0 ? nil : raw.reply_to_host == 1,
            quitApplication: raw.quit_application,
            failure: failure,
            restoreFocus: raw.restore_focus,
            pending: raw.pending,
            disposition: raw.disposition == 0 ? nil : MingaCoreExitDisposition(rawValue: raw.disposition - 1)
        )
    }

    static func copyBuffer(_ buf: CMingaMacosCore.MingaByteBuffer) -> Data {
        guard let ptr = buf.ptr, buf.len > 0 else {
            return Data()
        }
        return Data(bytes: ptr, count: Int(buf.len))
    }
}

extension MingaCoreEffect {
    /// The Swift value of one effect the core handed over in C form. The caller still owns and frees `raw`. Nil for a kind this shell does not know.
    init?(_ raw: CMingaMacosCore.MingaCoreEffect) {
        guard let effect = Self.converted(raw) else { return nil }
        self = effect
    }

    private static func converted(_ raw: CMingaMacosCore.MingaCoreEffect) -> MingaCoreEffect? {
        let primaryData = MingaCoreSession.copyBuffer(raw.text_buf)
        let primaryText = String(decoding: primaryData, as: UTF8.self)
        let detailText = String(decoding: MingaCoreSession.copyBuffer(raw.detail_buf), as: UTF8.self)

        switch raw.kind {
        case 0:
            return .title(primaryText)
        case 1:
            return .windowBackground(raw.u32_arg)
        case 2:
            return .clipboard(target: UInt8(truncatingIfNeeded: raw.u32_arg), text: primaryText)
        case 3:
            return .font(
                family: primaryText,
                size: UInt16(truncatingIfNeeded: raw.u32_arg),
                weight: UInt8(truncatingIfNeeded: raw.u32_aux & 0xFF),
                ligatures: (raw.u32_aux & 0x100) != 0
            )
        case 4:
            let families = primaryText.isEmpty ? [] : primaryText.split(separator: "\n").map(String.init)
            return .fontFallback(families)
        case 5:
            return .protocolError(primaryText)
        case 6:
            return .quitResponse(
                requestID: raw.u32_arg,
                outcome: UInt8(truncatingIfNeeded: raw.u32_aux & 0xFF),
                dirtyCount: UInt16(truncatingIfNeeded: (raw.u32_aux >> 8) & 0xFFFF),
                bufferName: primaryText,
                detail: detailText
            )
        case 7:
            return .agentDesktopNotification(
                kind: UInt8(truncatingIfNeeded: raw.u32_aux),
                identity: primaryData
            )
        case 8:
            return .shutdown
        case 9:
            return .needsYouCount(UInt16(truncatingIfNeeded: raw.u32_arg))
        case 10:
            return .resetProbe(epoch: raw.u32_arg)
        case 11:
            return .extensionRuntime(
                extensionID: String(data: primaryData, encoding: .utf8) ?? "",
                channel: String(data: MingaCoreSession.copyBuffer(raw.detail_buf), encoding: .utf8) ?? "",
                payload: MingaCoreSession.copyBuffer(raw.payload_buf)
            )
        case 12:
            return .linkCursor(raw.u32_arg != 0)
        case 13:
            return .registerFont(id: UInt8(truncatingIfNeeded: raw.u32_arg), family: primaryText)
        case 14:
            return .presentationOperation(
                operationID: raw.u64_arg,
                targetToken: raw.u64_aux,
                windowID: UInt16(truncatingIfNeeded: raw.u32_aux & 0xFFFF),
                applicationRevision: raw.u32_arg,
                postcondition: UInt8(truncatingIfNeeded: raw.u32_aux >> 16)
            )
        case 15:
            return .fileDialog(
                requestID: raw.u32_arg,
                kind: UInt8(truncatingIfNeeded: raw.u32_aux & 0xFF),
                suggestedPath: primaryText,
                suggestedPathIsExact: (raw.u32_aux & 0x100) != 0
            )
        case 16:
            return .fileLocation(kind: UInt8(truncatingIfNeeded: raw.u32_arg), path: primaryText, openable: raw.u32_aux == 1)
        case 17:
            return .dropResult(dropID: raw.u32_arg, outcome: UInt8(truncatingIfNeeded: raw.u32_aux), announcement: primaryText)
        case 18:
            return .assetPut(
                sha256: primaryText,
                totalBytes: raw.u32_arg,
                offset: raw.u32_aux,
                mediaType: detailText,
                data: MingaCoreSession.copyBuffer(raw.payload_buf)
            )
        case 19:
            return .assetRelease(sha256: primaryText)
        case 20:
            return .inlineObjectAssets(
                windowID: UInt16(truncatingIfNeeded: raw.u32_arg),
                entries: Self.decodeInlineObjectAssets(MingaCoreSession.copyBuffer(raw.payload_buf))
            )
        case 21:
            return .inlineObjectPreview(
                windowID: UInt16(truncatingIfNeeded: raw.u32_arg),
                objectID: raw.u32_aux
            )
        case 22:
            return .messageImages(
                surface: UInt8(truncatingIfNeeded: raw.u32_arg),
                entries: Self.decodeMessageImages(MingaCoreSession.copyBuffer(raw.payload_buf))
            )
        default:
            return nil
        }
    }

    private static func decodeInlineObjectAssets(_ data: Data) -> [MingaInlineObjectAsset] {
        var offset = data.startIndex
        func readU16() -> UInt16? {
            guard data.distance(from: offset, to: data.endIndex) >= 2 else { return nil }
            let hi = UInt16(data[offset])
            let lo = UInt16(data[data.index(offset, offsetBy: 1)])
            offset = data.index(offset, offsetBy: 2)
            return (hi << 8) | lo
        }
        func readU32() -> UInt32? {
            guard data.distance(from: offset, to: data.endIndex) >= 4 else { return nil }
            var value: UInt32 = 0
            for i in 0..<4 {
                value = (value << 8) | UInt32(data[data.index(offset, offsetBy: i)])
            }
            offset = data.index(offset, offsetBy: 4)
            return value
        }
        func readString16() -> String? {
            guard let len = readU16() else { return nil }
            let count = Int(len)
            guard data.distance(from: offset, to: data.endIndex) >= count else { return nil }
            let end = data.index(offset, offsetBy: count)
            let string = String(data: data[offset..<end], encoding: .utf8) ?? ""
            offset = end
            return string
        }
        guard let count = readU16() else { return [] }
        var entries: [MingaInlineObjectAsset] = []
        entries.reserveCapacity(Int(count))
        for _ in 0..<count {
            guard let objectID = readU32(),
                  let byteSize = readU32(),
                  let sha256 = readString16(),
                  let mediaType = readString16(),
                  let filename = readString16() else {
                break
            }
            entries.append(MingaInlineObjectAsset(
                objectID: objectID,
                sha256: sha256,
                mediaType: mediaType,
                byteSize: byteSize,
                filename: filename
            ))
        }
        return entries
    }

    private static func decodeMessageImages(_ data: Data) -> [MingaMessageImageEntry] {
        var offset = data.startIndex
        func readU8() -> UInt8? {
            guard data.distance(from: offset, to: data.endIndex) >= 1 else { return nil }
            let value = data[offset]
            offset = data.index(after: offset)
            return value
        }
        func readU16() -> UInt16? {
            guard data.distance(from: offset, to: data.endIndex) >= 2 else { return nil }
            let hi = UInt16(data[offset])
            let lo = UInt16(data[data.index(offset, offsetBy: 1)])
            offset = data.index(offset, offsetBy: 2)
            return (hi << 8) | lo
        }
        func readU32() -> UInt32? {
            guard data.distance(from: offset, to: data.endIndex) >= 4 else { return nil }
            var value: UInt32 = 0
            for i in 0..<4 {
                value = (value << 8) | UInt32(data[data.index(offset, offsetBy: i)])
            }
            offset = data.index(offset, offsetBy: 4)
            return value
        }
        func readU64() -> UInt64? {
            guard data.distance(from: offset, to: data.endIndex) >= 8 else { return nil }
            var value: UInt64 = 0
            for i in 0..<8 {
                value = (value << 8) | UInt64(data[data.index(offset, offsetBy: i)])
            }
            offset = data.index(offset, offsetBy: 8)
            return value
        }
        func readString16() -> String? {
            guard let len = readU16() else { return nil }
            let count = Int(len)
            guard data.distance(from: offset, to: data.endIndex) >= count else { return nil }
            let end = data.index(offset, offsetBy: count)
            let string = String(data: data[offset..<end], encoding: .utf8) ?? ""
            offset = end
            return string
        }
        guard let entryCount = readU16() else { return [] }
        var entries: [MingaMessageImageEntry] = []
        entries.reserveCapacity(Int(entryCount))
        for _ in 0..<entryCount {
            guard let messageID = readU64(),
                  let imageCount = readU16() else {
                break
            }
            var images: [MingaMessageImage] = []
            images.reserveCapacity(Int(imageCount))
            for _ in 0..<imageCount {
                guard let startByte = readU32(),
                      let endByte = readU32(),
                      let byteSize = readU32(),
                      let available = readU8(),
                      let label = readString16(),
                      let filename = readString16(),
                      let mediaType = readString16(),
                      let sha256 = readString16() else {
                    break
                }
                images.append(MingaMessageImage(
                    startByte: startByte,
                    endByte: endByte,
                    label: label,
                    filename: filename,
                    mediaType: mediaType,
                    byteSize: byteSize,
                    sha256: sha256,
                    available: available != 0
                ))
            }
            entries.append(MingaMessageImageEntry(messageID: messageID, images: images))
        }
        return entries
    }
}
