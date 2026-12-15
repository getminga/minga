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

    /// Feeds raw `{:packet, 4}` stream bytes from BEAM stdout into the core.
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

    /// Resolves the authorship strand on `line` for `windowID`.
    public borrowing func authorshipStrand(
        windowID: UInt16,
        line: UInt32,
        pin: Bool = false,
        continuation: Bool = false
    ) -> MingaAuthorshipStrand? {
        var raw = CMingaMacosCore.MingaAuthorshipStrand()
        guard minga_core_window_authorship_strand(handle, windowID, line, pin, continuation, &raw)
        else {
            return nil
        }
        return MingaAuthorshipStrand(raw)
    }

    /// Pops the next queued post-frame or out-of-band effect.
    public mutating func takeEffect() -> MingaCoreEffect? {
        var raw = CMingaMacosCore.MingaCoreEffect()
        guard minga_core_take_effect(handle, &raw) else {
            return nil
        }
        defer { minga_core_free_effect(raw) }

        let primaryData = Self.copyBuffer(raw.text_buf)
        let primaryText = String(decoding: primaryData, as: UTF8.self)
        let detailText = String(decoding: Self.copyBuffer(raw.detail_buf), as: UTF8.self)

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
        default:
            return nil
        }
    }

    /// Drains all queued post-frame or out-of-band effects in FIFO order.
    public mutating func drainEffects() -> [MingaCoreEffect] {
        var effects: [MingaCoreEffect] = []
        while let effect = takeEffect() {
            effects.append(effect)
        }
        return effects
    }

    /// Starts a quit request and returns its correlation ID, or `nil` if one is already active.
    public mutating func beginQuit() -> UInt32? {
        var requestID: UInt32 = 0
        guard minga_core_quit_begin(handle, &requestID) else {
            return nil
        }
        return requestID
    }

    /// Marks the active quit request as failed to send so the next close attempt can retry.
    public mutating func markQuitRequestFailed() {
        minga_core_quit_failed(handle)
    }

    /// Whether the BEAM has confirmed that quitting is proceeding.
    public var isQuitProceeding: Bool {
        minga_core_quit_proceeding(handle)
    }

    private static func copyBuffer(_ buf: CMingaMacosCore.MingaByteBuffer) -> Data {
        guard let ptr = buf.ptr, buf.len > 0 else {
            return Data()
        }
        return Data(bytes: ptr, count: Int(buf.len))
    }
}
