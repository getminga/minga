import CMingaMacosCore
import Foundation

/// Status summary returned from feeding `{:packet, 4}` BEAM stream bytes into `MingaCoreSession`.
public struct MingaFeedStatus: Sendable, Equatable {
    /// Whether stream framing succeeded. False indicates an invalid buffer or fatal framing error.
    public let ok: Bool
    /// Monotonic committed revision after this feed call (0 before the first committed frame).
    public let revision: UInt64
    /// Number of frames newly committed during this feed call.
    public let framesCommitted: UInt32
    /// Number of frames rejected or ref-missed during this feed call.
    public let framesRejected: UInt32
    /// Committed frame generation (0 when no frame has been committed).
    public let lastAppliedGeneration: UInt32
    /// Committed frame sequence number (0 when no frame has been committed).
    public let lastAppliedFrameSeq: UInt32
    /// Whether `renderer_shutdown` was observed.
    public let shutdownRequested: Bool
    /// Whether `protocol_error` was observed.
    public let protocolError: Bool

    init(_ raw: CMingaMacosCore.MingaFeedStatus) {
        self.ok = raw.ok
        self.revision = raw.revision
        self.framesCommitted = raw.frames_committed
        self.framesRejected = raw.frames_rejected
        self.lastAppliedGeneration = raw.last_applied_generation
        self.lastAppliedFrameSeq = raw.last_applied_frame_seq
        self.shutdownRequested = raw.shutdown_requested
        self.protocolError = raw.protocol_error
    }
}

/// Committed frame identity (generation and sequence number).
public struct MingaFrameIdentity: Sendable, Equatable {
    public let generation: UInt32
    public let frameSeq: UInt32

    public init(generation: UInt32, frameSeq: UInt32) {
        self.generation = generation
        self.frameSeq = frameSeq
    }
}

/// Summary of key 24-bit RGB colors (`0xRRGGBB`) from the committed theme and window background.
public struct MingaThemeSummary: Sendable, Equatable {
    public let hasTheme: Bool
    public let editorBg: UInt32
    public let editorFg: UInt32
    public let accent: UInt32
    public let selectionBg: UInt32
    public let gutterFg: UInt32
    public let gutterCurrentFg: UInt32
    public let windowBg: UInt32?

    init(_ raw: CMingaMacosCore.MingaThemeSummary) {
        self.hasTheme = raw.has_theme
        self.editorBg = raw.editor_bg
        self.editorFg = raw.editor_fg
        self.accent = raw.accent
        self.selectionBg = raw.selection_bg
        self.gutterFg = raw.gutter_fg
        self.gutterCurrentFg = raw.gutter_current_fg
        self.windowBg = raw.has_window_bg ? raw.window_bg : nil
    }
}

/// Active primary font configuration and line spacing committed by the BEAM.
public struct MingaFontConfig: Sendable, Equatable {
    public let family: String
    public let size: UInt16
    public let weight: UInt8
    public let ligatures: Bool
    public let lineSpacingX100: UInt16

    public init(
        family: String,
        size: UInt16,
        weight: UInt8,
        ligatures: Bool,
        lineSpacingX100: UInt16
    ) {
        self.family = family
        self.size = size
        self.weight = weight
        self.ligatures = ligatures
        self.lineSpacingX100 = lineSpacingX100
    }
}

/// Cell-grid rectangle matching the wire `Rect` structure.
public struct MingaCellRect: Sendable, Equatable {
    public let row: UInt16
    public let col: UInt16
    public let width: UInt16
    public let height: UInt16

    init(_ raw: CMingaMacosCore.MingaRect) {
        self.row = raw.row
        self.col = raw.col
        self.width = raw.width
        self.height = raw.height
    }
}

/// Row storage mode for a window.
public enum MingaStoreMode: UInt8, Sendable, Equatable {
    case windowed = 0
    case resident = 1
    case residentWrapped = 2
}

/// Cursor shape for a window.
public enum MingaCursorShape: UInt8, Sendable, Equatable {
    case block = 0
    case beam = 1
    case underline = 2
}

/// Geometry section snapshot for a committed window.
public struct WindowGeometrySnapshot: Sendable, Equatable {
    public let totalRect: MingaCellRect
    public let contentRect: MingaCellRect
    public let textRect: MingaCellRect
    public let gutterRect: MingaCellRect
    public let clipRect: MingaCellRect
    public let viewportRows: UInt16
    public let viewportCols: UInt16
    public let viewportTop: UInt32
    public let viewportLeft: UInt16
    public let viewportTotalLines: UInt32
    public let viewportVisualRowOffset: UInt32
    public let viewportTotalVisualRows: UInt32
    public let lineNumberWidth: UInt16
    public let signColWidth: UInt16
}

/// Snapshot of a committed window's metadata, cursor, geometry, and anchor.
public struct WindowSnapshot: Sendable, Equatable {
    public let windowID: UInt16
    public let contentEpoch: UInt32
    public let storeMode: MingaStoreMode
    public let active: Bool
    public let geometry: WindowGeometrySnapshot?
    public let cursorVisible: Bool
    public let cursorRow: UInt16
    public let cursorCol: UInt16
    public let cursorShape: MingaCursorShape
    public let scrollLeft: UInt16
    public let rowCount: Int
    public let anchorRow: UInt64?
    public let anchorLine: UInt64?

    init(_ raw: CMingaMacosCore.MingaWindowMeta) {
        self.windowID = raw.window_id
        self.contentEpoch = raw.content_epoch
        self.storeMode = MingaStoreMode(rawValue: raw.store_mode) ?? .windowed
        self.active = raw.active
        if raw.has_geometry {
            self.geometry = WindowGeometrySnapshot(
                totalRect: MingaCellRect(raw.total_rect),
                contentRect: MingaCellRect(raw.content_rect),
                textRect: MingaCellRect(raw.text_rect),
                gutterRect: MingaCellRect(raw.gutter_rect),
                clipRect: MingaCellRect(raw.clip_rect),
                viewportRows: raw.viewport_rows,
                viewportCols: raw.viewport_cols,
                viewportTop: raw.viewport_top,
                viewportLeft: raw.viewport_left,
                viewportTotalLines: raw.viewport_total_lines,
                viewportVisualRowOffset: raw.viewport_visual_row_offset,
                viewportTotalVisualRows: raw.viewport_total_visual_rows,
                lineNumberWidth: raw.line_number_width,
                signColWidth: raw.sign_col_width
            )
        } else {
            self.geometry = nil
        }
        self.cursorVisible = raw.cursor_visible
        self.cursorRow = raw.cursor_row
        self.cursorCol = raw.cursor_col
        self.cursorShape = MingaCursorShape(rawValue: raw.cursor_shape) ?? .block
        self.scrollLeft = raw.scroll_left
        self.rowCount = Int(raw.row_count)
        if raw.has_anchor {
            self.anchorRow = raw.anchor_row
            self.anchorLine = raw.anchor_line
        } else {
            self.anchorRow = nil
            self.anchorLine = nil
        }
    }
}

/// Metadata for a single row inside a committed window's store.
public struct WindowRowView: Sendable, Equatable {
    public let rowType: UInt8
    public let rowID: UInt64
    public let bufLine: UInt32
    public let contentHash: UInt32
    public let sourceLines: UInt32
    public let spanCount: Int
    public let inlineObjectCount: Int

    init(_ raw: CMingaMacosCore.MingaWindowRowView) {
        self.rowType = raw.row_type
        self.rowID = raw.row_id
        self.bufLine = raw.buf_line
        self.contentHash = raw.content_hash
        self.sourceLines = raw.source_lines
        self.spanCount = Int(raw.span_count)
        self.inlineObjectCount = Int(raw.inline_object_count)
    }
}

/// One syntax/highlight span on a window row.
public struct RowSpan: Sendable, Equatable {
    public let startCol: UInt16
    public let endCol: UInt16
    public let fg: UInt32
    public let bg: UInt32
    public let attrs: UInt8
    public let fontWeight: UInt8
    public let fontID: UInt8

    init(_ raw: CMingaMacosCore.MingaRowSpan) {
        self.startCol = raw.start_col
        self.endCol = raw.end_col
        self.fg = raw.fg
        self.bg = raw.bg
        self.attrs = raw.attrs
        self.fontWeight = raw.font_weight
        self.fontID = raw.font_id
    }
}

/// Frontend capability block sent in `ready` (0x03).
public struct MingaCapabilities: Sendable, Equatable {
    public var frontendType: UInt8
    public var colorDepth: UInt8
    public var unicodeWidth: UInt8
    public var imageSupport: UInt8
    public var floatSupport: UInt8
    public var textRendering: UInt8
    public var semanticUI: UInt8
    public var resourcePolicyVersion: UInt8
    public var maxFrameBytes: UInt32
    public var maxFrameCommands: UInt32
    public var maxWindowRows: UInt32
    public var v3: CapabilitiesV3?

    /// Format-3 capability tail.
    public struct CapabilitiesV3: Sendable, Equatable {
        public var platform: UInt8
        public var presentationBoundary: UInt8
        public var focusEvidence: UInt8

        public init(platform: UInt8, presentationBoundary: UInt8, focusEvidence: UInt8) {
            self.platform = platform
            self.presentationBoundary = presentationBoundary
            self.focusEvidence = focusEvidence
        }
    }

    public init(
        frontendType: UInt8,
        colorDepth: UInt8,
        unicodeWidth: UInt8,
        imageSupport: UInt8,
        floatSupport: UInt8,
        textRendering: UInt8,
        semanticUI: UInt8,
        resourcePolicyVersion: UInt8,
        maxFrameBytes: UInt32,
        maxFrameCommands: UInt32,
        maxWindowRows: UInt32,
        v3: CapabilitiesV3? = nil
    ) {
        self.frontendType = frontendType
        self.colorDepth = colorDepth
        self.unicodeWidth = unicodeWidth
        self.imageSupport = imageSupport
        self.floatSupport = floatSupport
        self.textRendering = textRendering
        self.semanticUI = semanticUI
        self.resourcePolicyVersion = resourcePolicyVersion
        self.maxFrameBytes = maxFrameBytes
        self.maxFrameCommands = maxFrameCommands
        self.maxWindowRows = maxWindowRows
        self.v3 = v3
    }

    /// Default capabilities advertised by the macOS GUI frontend.
    public static var macOSDefault: MingaCapabilities {
        let raw = minga_core_default_macos_capabilities()
        return MingaCapabilities(
            frontendType: raw.frontend_type,
            colorDepth: raw.color_depth,
            unicodeWidth: raw.unicode_width,
            imageSupport: raw.image_support,
            floatSupport: raw.float_support,
            textRendering: raw.text_rendering,
            semanticUI: raw.semantic_ui,
            resourcePolicyVersion: raw.resource_policy_version,
            maxFrameBytes: raw.max_frame_bytes,
            maxFrameCommands: raw.max_frame_commands,
            maxWindowRows: raw.max_window_rows
        )
    }

    var cValue: CMingaMacosCore.MingaCapabilities {
        CMingaMacosCore.MingaCapabilities(
            frontend_type: frontendType,
            color_depth: colorDepth,
            unicode_width: unicodeWidth,
            image_support: imageSupport,
            float_support: floatSupport,
            text_rendering: textRendering,
            semantic_ui: semanticUI,
            resource_policy_version: resourcePolicyVersion,
            max_frame_bytes: maxFrameBytes,
            max_frame_commands: maxFrameCommands,
            max_window_rows: maxWindowRows,
            has_v3: v3 != nil,
            platform: v3?.platform ?? 0,
            presentation_boundary: v3?.presentationBoundary ?? 0,
            focus_evidence: v3?.focusEvidence ?? 0
        )
    }
}

/// Shared surface identity bit positions matching `minga_frontend_core::SurfaceKind`.
public enum MingaSurfaceKind: UInt8, Sendable, Equatable, CaseIterable {
    case editor = 0
    case modeline = 1
    case emptyState = 2
    case fileTree = 3
    case sidebar = 4
    case diagnosticsDrawer = 5
    case quickfixDrawer = 6
    case outputDrawer = 7
    case tasksDrawer = 8
    case agentChat = 9
    case agentQueue = 10
    case subagentPeek = 11
    case agentHelp = 12
    case taskReview = 13
    case editTimeline = 14
    case `extension` = 15
    case settings = 16
    case notifications = 17
    case hover = 18
    case signatureHelp = 19
    case floatPopup = 20
    case completion = 21
    case actMenu = 22
    case picker = 23
    case whichKey = 24
    case minibuffer = 25
    case installOutputDrawer = 26

    public var bitMask: UInt32 {
        UInt32(1) << rawValue
    }
}

/// Active focus owner metadata from `gui_focus_owner`.
public struct MingaFocusOwner: Sendable, Equatable {
    public let surface: UInt8
    public let responder: UInt8
    public let windowID: UInt32
    public let generation: UInt32

    public init(surface: UInt8, responder: UInt8, windowID: UInt32, generation: UInt32) {
        self.surface = surface
        self.responder = responder
        self.windowID = windowID
        self.generation = generation
    }
}

/// Input method commit routing owner derived from committed chrome (`CommitOwner`).
public enum MingaCommitOwner: Sendable, Equatable {
    case unknown
    case document(windowID: UInt16?, presentationID: UInt64?)
    case actMenuBound(offerID: UInt64)
    case subagentPeek(windowID: UInt16, tokenHash: UInt64)
    case other
}

/// Platform-neutral chrome state summary published atomically with each committed frame.
public struct MingaChromeSummary: Sendable, Equatable {
    public let focusOwner: MingaFocusOwner?
    public let commitOwner: MingaCommitOwner
    public let cursorAnimationEnabled: Bool?
    public let lineSpacingX100: UInt16
    public let lastInputSeq: UInt32
    public let needsYouCount: UInt16
    public let openSurfacesMask: UInt32

    public func isOpen(_ surface: MingaSurfaceKind) -> Bool {
        (openSurfacesMask & surface.bitMask) != 0
    }

    init(_ raw: CMingaMacosCore.MingaChromeSummary) {
        if raw.has_focus_owner {
            self.focusOwner = MingaFocusOwner(
                surface: raw.focus_surface,
                responder: raw.focus_responder,
                windowID: raw.focus_window_id,
                generation: raw.focus_generation
            )
        } else {
            self.focusOwner = nil
        }
        switch raw.commit_owner_kind {
        case 1:
            let windowID = raw.has_commit_owner_window_id ? raw.commit_owner_window_id : nil
            let presentationID = raw.has_commit_owner_presentation_id
                ? raw.commit_owner_presentation_id
                : nil
            self.commitOwner = .document(windowID: windowID, presentationID: presentationID)
        case 2:
            self.commitOwner = .actMenuBound(offerID: raw.commit_owner_aux_id)
        case 3:
            self.commitOwner = .subagentPeek(
                windowID: raw.commit_owner_window_id,
                tokenHash: raw.commit_owner_aux_id
            )
        case 4:
            self.commitOwner = .other
        default:
            self.commitOwner = .unknown
        }
        self.cursorAnimationEnabled = raw.has_cursor_animation ? raw.cursor_animation_enabled : nil
        self.lineSpacingX100 = raw.line_spacing_x100
        self.lastInputSeq = raw.last_input_seq
        self.needsYouCount = raw.needs_you_count
        self.openSurfacesMask = raw.open_surfaces_mask
    }
}

/// Per-window chrome metadata committed by `minga-frontend-core`.
public struct MingaWindowChrome: Sendable, Equatable {
    public let hasGutter: Bool
    public let gutterActive: Bool
    public let lineNumberWidth: UInt16
    public let signColWidth: UInt16
    public let lineNumberStyle: UInt8
    public let cursorLine: UInt32?
    public let gutterEntryCount: Int
    public let hasAuthorship: Bool
    public let hasIndentGuides: Bool
    public let presentationID: UInt64?
    public let accessibilityGeneration: UInt64

    init(_ raw: CMingaMacosCore.MingaWindowChromeMeta) {
        self.hasGutter = raw.has_gutter
        self.gutterActive = raw.gutter_active
        self.lineNumberWidth = raw.line_number_width
        self.signColWidth = raw.sign_col_width
        self.lineNumberStyle = raw.line_number_style
        self.cursorLine = raw.has_cursor_line ? raw.cursor_line : nil
        self.gutterEntryCount = Int(raw.gutter_entry_count)
        self.hasAuthorship = raw.has_authorship
        self.hasIndentGuides = raw.has_indent_guides
        self.presentationID = raw.has_presentation_id ? raw.presentation_id : nil
        self.accessibilityGeneration = raw.accessibility_generation
    }
}

/// Who wrote an authored region, as `gui_gutter` section 0x07 names it.
public enum MingaAuthoredRole: UInt8, Sendable {
    /// An agent's change the user has not yet reviewed.
    case pending = 0
    /// A pending deletion, anchored to one line.
    case deletion = 1
    /// An agent's change the user kept.
    case kept = 2
    /// The user's own text.
    case you = 3
    /// Text both the user and an agent wrote.
    case shared = 4
}

/// Authorship strand covering a single source line inside a window's gutter.
public struct MingaAuthorshipStrand: Sendable, Equatable {
    public let role: UInt8
    public let unit: UInt64
    public let firstLine: UInt32
    public let firstColumn: UInt32
    public let lastLine: UInt32
    public let isHead: Bool
    public let sharedWithUser: Bool

    init(_ raw: CMingaMacosCore.MingaAuthorshipStrand) {
        self.role = raw.role
        self.unit = raw.unit
        self.firstLine = raw.first_line
        self.firstColumn = raw.first_column
        self.lastLine = raw.last_line
        self.isHead = raw.is_head
        self.sharedWithUser = raw.shared_with_user
    }

    /// The role by name. The core refuses a region with any other role, so this is never `nil` for a strand it resolved.
    public var authoredRole: MingaAuthoredRole? { MingaAuthoredRole(rawValue: role) }
}

/// Post-frame or out-of-band side effect emitted by `minga-frontend-core`.
public enum MingaCoreEffect: Sendable, Equatable {
    case title(String)
    case windowBackground(UInt32)
    case clipboard(target: UInt8, text: String)
    case font(family: String, size: UInt16, weight: UInt8, ligatures: Bool)
    case fontFallback([String])
    case protocolError(String)
    case quitResponse(
        requestID: UInt32,
        outcome: UInt8,
        dirtyCount: UInt16,
        bufferName: String,
        detail: String
    )
    case agentDesktopNotification(kind: UInt8, identity: Data)
    case shutdown
    case needsYouCount(UInt16)
    case resetProbe(epoch: UInt32)
    /// A `gui_extension_runtime` message from a published frame, in the frame's wire order, delivered once. The extension id and channel read as empty when they are not UTF-8; the payload is the bytes the BEAM sent.
    case extensionRuntime(extensionID: String, channel: String, payload: Data)
    /// `set_link_cursor`: whether a navigable symbol is under the pointer.
    case linkCursor(Bool)
    /// `register_font`: the secondary font family under `id`, as the committed model holds it; empty means the primary font.
    case registerFont(id: UInt8, family: String)
    /// `presentation_operation`: an operation that waits until the shell has presented its target. `postcondition` is the wire byte.
    case presentationOperation(operationID: UInt64, targetToken: UInt64, windowID: UInt16, applicationRevision: UInt32, postcondition: UInt8)
    /// `gui_request`: open the native file dialog. `kind` is the wire byte (0 open, 1 save as, 2 attach files). The suggested path reads with U+FFFD where the BEAM's bytes were not UTF-8, and `suggestedPathIsExact` is false then: it only prefills the dialog, and the user chooses the path it returns.
    case fileDialog(requestID: UInt32, kind: UInt8, suggestedPath: String, suggestedPathIsExact: Bool)
    /// `gui_file_location_action`: reveal `path` in the file manager (kind 0) or open a terminal there (kind 1). `openable` is false when the shell must not act on the path (not UTF-8, not absolute, or holding a NUL); `path` is then only display text.
    case fileLocation(kind: UInt8, path: String, openable: Bool)
    /// `gui_drop_result`: the BEAM's answer to a `drop_files` action. `outcome` is the wire byte; the announcement reads with U+FFFD where it was not UTF-8.
    case dropResult(dropID: UInt32, outcome: UInt8, announcement: String)
    case assetPut(sha256: String, totalBytes: UInt32, offset: UInt32, mediaType: String, data: Data)
    case assetRelease(sha256: String)
    case inlineObjectAssets(windowID: UInt16, entries: [MingaInlineObjectAsset])
    case inlineObjectPreview(windowID: UInt16, objectID: UInt32)
    case messageImages(surface: UInt8, entries: [MingaMessageImageEntry])
}

/// Content-addressed image metadata bound to one inline object inside a window (#5298, #5299).
public struct MingaInlineObjectAsset: Equatable, Sendable {
    public let objectID: UInt32
    public let sha256: String
    public let mediaType: String
    public let byteSize: UInt32
    public let filename: String

    public init(objectID: UInt32, sha256: String, mediaType: String, byteSize: UInt32, filename: String) {
        self.objectID = objectID
        self.sha256 = sha256
        self.mediaType = mediaType
        self.byteSize = byteSize
        self.filename = filename
    }
}

/// One inline image span inside a sent transcript message or queued message (#5299).
public struct MingaMessageImage: Equatable, Sendable {
    public let startByte: UInt32
    public let endByte: UInt32
    public let label: String
    public let filename: String
    public let mediaType: String
    public let byteSize: UInt32
    public let sha256: String
    public let available: Bool

    public init(
        startByte: UInt32,
        endByte: UInt32,
        label: String,
        filename: String,
        mediaType: String,
        byteSize: UInt32,
        sha256: String,
        available: Bool
    ) {
        self.startByte = startByte
        self.endByte = endByte
        self.label = label
        self.filename = filename
        self.mediaType = mediaType
        self.byteSize = byteSize
        self.sha256 = sha256
        self.available = available
    }
}

/// Inline image metadata for one sent transcript message or queued row (#5299).
public struct MingaMessageImageEntry: Equatable, Sendable {
    public let messageID: UInt64
    public let images: [MingaMessageImage]

    public init(messageID: UInt64, images: [MingaMessageImage]) {
        self.messageID = messageID
        self.images = images
    }
}

/// What the end of the core's life means for a pending application quit.
public enum MingaCoreExitDisposition: UInt8, Sendable, Equatable {
    case noPendingQuit = 0
    case approvedTermination = 1
    case cancelledTermination = 2
    /// The core exited with a request out and the transport open: drain the final response first.
    case awaitingConfirmation = 3
}

/// What the shell does after one application quit transition, in order: send `requestToSend`, answer the waiting host (`replyToHost`) or quit the application, present `failure`, restore focus.
public struct MingaQuitDirectives: Sendable, Equatable {
    /// Write `application_quit_request` with this id, then report the write with `quitRequestSent(delivered:)`.
    public var requestToSend: UInt32?
    /// Answer the host's pending termination: `true` terminates, `false` cancels or releases it.
    public var replyToHost: Bool?
    /// The host is no longer waiting and the quit was approved: quit the application.
    public var quitApplication: Bool
    public var failure: String?
    public var restoreFocus: Bool
    /// Whether the host waits for this attempt rather than cancelling it (meaningful for `quitBegin`).
    public var pending: Bool
    public var disposition: MingaCoreExitDisposition?

    public init(
        requestToSend: UInt32? = nil,
        replyToHost: Bool? = nil,
        quitApplication: Bool = false,
        failure: String? = nil,
        restoreFocus: Bool = false,
        pending: Bool = false,
        disposition: MingaCoreExitDisposition? = nil
    ) {
        self.requestToSend = requestToSend
        self.replyToHost = replyToHost
        self.quitApplication = quitApplication
        self.failure = failure
        self.restoreFocus = restoreFocus
        self.pending = pending
        self.disposition = disposition
    }
}

/// Where the application quit attempt stands.
public enum MingaQuitPhase: Sendable, Equatable {
    case idle
    /// Quit was chosen before the first frame; the request waits for startup.
    case awaitingStartup
    case awaitingResponse(requestID: UInt32)
    /// The core asks in its own quit prompt; the host has been released.
    case awaitingDecision(requestID: UInt32)
    case proceeding(requestID: UInt32)
}
