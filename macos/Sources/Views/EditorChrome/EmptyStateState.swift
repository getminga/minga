/// Observable project home state, `*home*` (#4056, #6093, #6094), driven by the BEAM via gui_empty_state (0xA5, v3).
///
/// The home is a resting two-column workspace hub: header, inline composer card, quick actions,
/// recent projects or recent files, and a floating right `Recent chats` card with `All sessions`
/// pinned in its footer. `CommandDispatcher` is the single writer; the view only reads.

import SwiftUI
import MingaProtocol

/// Where `*home*` was opened (`gui_empty_state` v3 `place`).
nonisolated public enum EmptyStatePlace: UInt8, Sendable, Equatable {
    case outside = 0
    case project = 1
    case folder = 2
}

/// Active AI provider / install state for the Home composer control bar.
nonisolated public enum EmptyStateProviderStatus: UInt8, Sendable, Equatable {
    case none = 0
    case connected = 1
    case installing = 2
}

/// Section identifiers from the gui_empty_state v3 wire format.
nonisolated public enum EmptyStateSectionKind: UInt8, Sendable, Equatable {
    case recent = 1
    case projects = 4
    case tasks = 5
    case next = 6
    case recentChats = 7
}

/// Row kinds from the gui_empty_state v3 wire format.
nonisolated public enum EmptyStateItemKind: UInt8, Sendable, Equatable {
    case recentFile = 1
    case action = 2
    case project = 4
    case task = 5
    case recentChat = 6
}

/// Monochrome icon hints from `gui_empty_state` v3 `icon_kind`.
nonisolated public enum EmptyStateIconKind: UInt8, Sendable, Equatable {
    case none = 0
    case file = 1
    case folder = 2
    case project = 3
    case chat = 4
    case action = 5
    case add = 6
    case git = 7
    case search = 8
    case tree = 9
    case switchProject = 10
    case sessions = 11
    case review = 12
}

/// Structured live state byte from `gui_empty_state` v3 `state_code`.
nonisolated public enum EmptyStateItemStateCode: UInt8, Sendable, Equatable {
    case none = 0
    case needsYou = 1
    case working = 2
    case done = 3
}

/// Section grouping for `Recent chats` rows.
nonisolated public enum EmptyStateChatGroup: UInt8, Sendable, Equatable {
    case none = 0
    case active = 1
    case earlier = 2
}

/// Bitfield flags for `EmptyStateItemModel`.
nonisolated public struct EmptyStateItemFlags: OptionSet, Sendable, Equatable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let unsavedRecovery = EmptyStateItemFlags(rawValue: 0x01)
    public static let pinned = EmptyStateItemFlags(rawValue: 0x02)
    public static let mingaEdit = EmptyStateItemFlags(rawValue: 0x04)
    public static let isScratch = EmptyStateItemFlags(rawValue: 0x08)
}

/// A single home row for SwiftUI rendering.
nonisolated public struct EmptyStateItemModel: Identifiable, Equatable, Sendable {
    public init(
        kind: UInt8,
        itemId: String,
        label: String,
        detail: String,
        jumpKey: String,
        chord: String,
        icon: String,
        iconColor: Color?,
        meta: String = "",
        state: String = "",
        iconKind: UInt8 = 0,
        stateCode: UInt8 = 0,
        group: UInt8 = 0,
        flags: UInt8 = 0,
        needsYouCount: UInt16 = 0,
        workingCount: UInt16 = 0,
        branch: String = "",
        changedCount: UInt32 = 0,
        openFilesCount: UInt16 = 0,
        gitStatus: String = "",
        lineHint: String = "",
        dirPath: String = "",
        filename: String = "",
        errorCount: UInt16 = 0,
        recencyLabel: String = "",
        targetLabel: String = "",
        snippet: String = ""
    ) {
        self.kind = kind
        self.itemId = itemId
        self.label = label
        self.detail = detail
        self.jumpKey = jumpKey
        self.chord = chord
        self.icon = icon
        self.iconColor = iconColor
        self.meta = meta
        self.state = state
        self.iconKind = iconKind
        self.stateCode = stateCode
        self.group = group
        self.flags = flags
        self.needsYouCount = needsYouCount
        self.workingCount = workingCount
        self.branch = branch
        self.changedCount = changedCount
        self.openFilesCount = openFilesCount
        self.gitStatus = gitStatus
        self.lineHint = lineHint
        self.dirPath = dirPath
        self.filename = filename
        self.errorCount = errorCount
        self.recencyLabel = recencyLabel
        self.targetLabel = targetLabel
        self.snippet = snippet
    }

    public let kind: UInt8
    public let itemId: String
    public let label: String
    public let detail: String
    public let jumpKey: String
    public let chord: String
    public let icon: String
    public let iconColor: Color?
    public let meta: String
    /// Design-token state name for a task/chat row ("needs_you", "working", "done"), empty otherwise.
    public let state: String
    public let iconKind: UInt8
    public let stateCode: UInt8
    public let group: UInt8
    public let flags: UInt8
    public let needsYouCount: UInt16
    public let workingCount: UInt16
    public let branch: String
    public let changedCount: UInt32
    public let openFilesCount: UInt16
    public let gitStatus: String
    public let lineHint: String
    public let dirPath: String
    public let filename: String
    public let errorCount: UInt16
    public let recencyLabel: String
    public let targetLabel: String
    public let snippet: String

    public var id: String { itemId }
    public var kindEnum: EmptyStateItemKind? { EmptyStateItemKind(rawValue: kind) }
    public var iconKindEnum: EmptyStateIconKind { EmptyStateIconKind(rawValue: iconKind) ?? .none }
    public var stateCodeEnum: EmptyStateItemStateCode { EmptyStateItemStateCode(rawValue: stateCode) ?? .none }
    public var groupEnum: EmptyStateChatGroup { EmptyStateChatGroup(rawValue: group) ?? .none }
    public var itemFlags: EmptyStateItemFlags { EmptyStateItemFlags(rawValue: flags) }

    /// Resolved spine state for marks and colour roles.
    public var resolvedState: SpineState? {
        switch stateCodeEnum {
        case .needsYou: return .needsYou
        case .working: return .working
        case .done: return .done
        case .none: return SpineState(rawValue: state)
        }
    }

    /// What the key column shows: the number key or the chord.
    public var keyText: String { jumpKey.isEmpty ? chord : jumpKey }

    /// Whether this row represents the `All sessions` footer action inside `Recent chats`.
    public var isAllSessionsAction: Bool {
        kindEnum == .action && (itemId == "action-agent_session_history" || iconKindEnum == .sessions)
    }
}

/// A home section for SwiftUI rendering.
nonisolated public struct EmptyStateSectionModel: Identifiable, Equatable, Sendable {
    public init(sectionId: UInt8, title: String, items: [EmptyStateItemModel], empty: String = "", activeCount: UInt16 = 0) {
        self.sectionId = sectionId
        self.title = title
        self.empty = empty
        self.activeCount = activeCount
        self.items = items
    }

    public let sectionId: UInt8
    public let title: String
    /// Muted line shown when the section has no rows.
    public let empty: String
    public let activeCount: UInt16
    public let items: [EmptyStateItemModel]

    public var id: UInt8 { sectionId }
    public var kindEnum: EmptyStateSectionKind? { EmptyStateSectionKind(rawValue: sectionId) }
}

/// One committed image chip in the Home composer.
nonisolated public struct HomeComposerImage: Identifiable, Sendable, Equatable {
    public let id: UInt64
    public let name: String

    package init(id: UInt64, name: String) {
        self.id = id
        self.name = name
    }
}

/// Complete v3 snapshot DTO carried between `CommandDispatcher` and `EmptyStateState`.
nonisolated public struct EmptyStateSnapshot: Sendable, Equatable {
    public let version: UInt8
    public let place: UInt8
    public let title: String
    public let path: String
    public let projectIcon: String
    public let gitBranch: String
    public let gitChangedCount: UInt32
    public let lastCommitAge: String
    public let folderNote: String
    public let needsYouCount: UInt16
    public let workingCount: UInt16
    public let reviewLabel: String
    public let reviewShortcut: String
    public let status: String
    public let note: String
    public let focusedId: String
    public let composerFocused: Bool
    public let composerText: String
    public let composerImageOffer: UInt64
    public let composerImages: [HomeComposerImage]
    public let composerTargetLabel: String
    public let composerIsScratch: Bool
    public let composerPlaceholder: String
    public let composerFocusHint: String
    public let modelLabel: String
    public let thinkingLabel: String
    public let providerStatus: UInt8
    public let installingLabel: String
    public let sections: [EmptyStateSectionModel]

    public init(
        version: UInt8 = 3,
        place: UInt8 = 0,
        title: String = "",
        path: String = "",
        projectIcon: String = "",
        gitBranch: String = "",
        gitChangedCount: UInt32 = 0,
        lastCommitAge: String = "",
        folderNote: String = "",
        needsYouCount: UInt16 = 0,
        workingCount: UInt16 = 0,
        reviewLabel: String = "",
        reviewShortcut: String = "",
        status: String = "",
        note: String = "",
        focusedId: String = "",
        composerFocused: Bool = false,
        composerText: String = "",
        composerImageOffer: UInt64 = 0,
        composerImages: [HomeComposerImage] = [],
        composerTargetLabel: String = "Scratch",
        composerIsScratch: Bool = true,
        composerPlaceholder: String = "",
        composerFocusHint: String = "",
        modelLabel: String = "",
        thinkingLabel: String = "",
        providerStatus: UInt8 = 1,
        installingLabel: String = "",
        sections: [EmptyStateSectionModel] = []
    ) {
        self.version = version
        self.place = place
        self.title = title
        self.path = path
        self.projectIcon = projectIcon
        self.gitBranch = gitBranch
        self.gitChangedCount = gitChangedCount
        self.lastCommitAge = lastCommitAge
        self.folderNote = folderNote
        self.needsYouCount = needsYouCount
        self.workingCount = workingCount
        self.reviewLabel = reviewLabel
        self.reviewShortcut = reviewShortcut
        self.status = status
        self.note = note
        self.focusedId = focusedId
        self.composerFocused = composerFocused
        self.composerText = composerText
        self.composerImageOffer = composerImageOffer
        self.composerImages = composerImages
        self.composerTargetLabel = composerTargetLabel
        self.composerIsScratch = composerIsScratch
        self.composerPlaceholder = composerPlaceholder
        self.composerFocusHint = composerFocusHint
        self.modelLabel = modelLabel
        self.thinkingLabel = thinkingLabel
        self.providerStatus = providerStatus
        self.installingLabel = installingLabel
        self.sections = sections
    }
}

/// Observable state for the project home, driven by BEAM protocol messages.
@Observable
public final class EmptyStateState {
    public init(
        visible: Bool = false,
        version: UInt8 = 3,
        place: UInt8 = 0,
        title: String = "",
        path: String = "",
        projectIcon: String = "",
        gitBranch: String = "",
        gitChangedCount: UInt32 = 0,
        lastCommitAge: String = "",
        folderNote: String = "",
        needsYouCount: UInt16 = 0,
        workingCount: UInt16 = 0,
        reviewLabel: String = "",
        reviewShortcut: String = "",
        status: String = "",
        note: String = "",
        focusedId: String = "",
        composerFocused: Bool = false,
        composerText: String = "",
        composerImageOffer: UInt64 = 0,
        composerImages: [HomeComposerImage] = [],
        composerTargetLabel: String = "Scratch",
        composerIsScratch: Bool = true,
        composerPlaceholder: String = "",
        composerFocusHint: String = "",
        modelLabel: String = "",
        thinkingLabel: String = "",
        providerStatus: UInt8 = 1,
        installingLabel: String = "",
        sections: [EmptyStateSectionModel] = []
    ) {
        self.visible = visible
        self.version = version
        self.place = place
        self.projectIcon = projectIcon
        self.gitBranch = gitBranch
        self.gitChangedCount = gitChangedCount
        self.lastCommitAge = lastCommitAge
        self.folderNote = folderNote
        self.needsYouCount = needsYouCount
        self.workingCount = workingCount
        self.reviewLabel = reviewLabel
        self.reviewShortcut = reviewShortcut
        self.status = status
        self.note = note
        self.focusedId = focusedId
        self.composerFocused = composerFocused
        self.composerText = composerText
        self.composerImageOffer = composerImageOffer
        self.composerImages = composerImages
        self.composerTargetLabel = composerTargetLabel
        self.composerIsScratch = composerIsScratch
        self.composerPlaceholder = composerPlaceholder
        self.composerFocusHint = composerFocusHint
        self.modelLabel = modelLabel
        self.thinkingLabel = thinkingLabel
        self.providerStatus = providerStatus
        self.installingLabel = installingLabel
        self.sections = sections
    }

    public var visible: Bool = false
    public var version: UInt8 = 3
    public var place: UInt8 = 0
    /// Project or folder name, or "Minga" outside a project.
    public var title: String = ""
    /// Home-relative path of the root.
    public var path: String = ""
    public var projectIcon: String = ""
    public var gitBranch: String = ""
    public var gitChangedCount: UInt32 = 0
    public var lastCommitAge: String = ""
    public var folderNote: String = ""
    public var needsYouCount: UInt16 = 0
    public var workingCount: UInt16 = 0
    public var reviewLabel: String = ""
    public var reviewShortcut: String = ""
    /// One line: branch and change count, or why there is no project.
    public var status: String = ""
    /// Optional muted second line.
    public var note: String = ""
    /// Item id of the currently focused row (BEAM-authoritative).
    public var focusedId: String = ""
    public var composerFocused: Bool = false
    public var composerText: String = ""
    public private(set) var composerImageOffer: UInt64 = 0
    public private(set) var composerImages: [HomeComposerImage] = []
    public var composerTargetLabel: String = "Scratch"
    public var composerIsScratch: Bool = true
    public var composerPlaceholder: String = ""
    public var composerFocusHint: String = ""
    public var modelLabel: String = ""
    public var thinkingLabel: String = ""
    public var providerStatus: UInt8 = 1
    public var installingLabel: String = ""
    public var sections: [EmptyStateSectionModel] = []

    @ObservationIgnored private weak var composerDropView: NSView?

    func registerComposerDropView(_ view: NSView) {
        composerDropView = view
    }

    /// The offer and visible bounds of the native composer in the editor view's coordinate space.
    package func composerDropRegion(in view: NSView) -> (offer: UInt64, rect: CGRect)? {
        guard visible, composerImageOffer != 0, let composerDropView,
              let window = view.window, composerDropView.window === window,
              !composerDropView.isHiddenOrHasHiddenAncestor else { return nil }
        return (composerImageOffer, view.convert(composerDropView.visibleRect, from: composerDropView))
    }

    public var placeEnum: EmptyStatePlace { EmptyStatePlace(rawValue: place) ?? .outside }
    public var providerStatusEnum: EmptyStateProviderStatus {
        EmptyStateProviderStatus(rawValue: providerStatus) ?? .connected
    }

    /// Infers CUA mode from resolved action chords (macOS CUA bindings carry `⌘` or `⌃`, Vim uses `SPC`).
    public var isCUA: Bool {
        guard let next = sections.first(where: { $0.kindEnum == .next }) else { return false }
        return next.items.contains { $0.chord.contains("⌘") || $0.chord.contains("⌃") }
    }

    /// Update from a v3 `EmptyStateSnapshot`.
    public func update(snapshot: EmptyStateSnapshot) {
        self.version = snapshot.version
        self.place = snapshot.place
        self.title = snapshot.title
        self.path = snapshot.path
        self.projectIcon = snapshot.projectIcon
        self.gitBranch = snapshot.gitBranch
        self.gitChangedCount = snapshot.gitChangedCount
        self.lastCommitAge = snapshot.lastCommitAge
        self.folderNote = snapshot.folderNote
        self.needsYouCount = snapshot.needsYouCount
        self.workingCount = snapshot.workingCount
        self.reviewLabel = snapshot.reviewLabel
        self.reviewShortcut = snapshot.reviewShortcut
        self.status = snapshot.status
        self.note = snapshot.note
        self.focusedId = snapshot.focusedId
        self.composerFocused = snapshot.composerFocused
        self.composerText = snapshot.composerText
        self.composerImageOffer = snapshot.composerImageOffer
        self.composerImages = snapshot.composerImages
        self.composerTargetLabel = snapshot.composerTargetLabel
        self.composerIsScratch = snapshot.composerIsScratch
        self.composerPlaceholder = snapshot.composerPlaceholder
        self.composerFocusHint = snapshot.composerFocusHint
        self.modelLabel = snapshot.modelLabel
        self.thinkingLabel = snapshot.thinkingLabel
        self.providerStatus = snapshot.providerStatus
        self.installingLabel = snapshot.installingLabel
        self.sections = snapshot.sections
        self.visible = true
    }

    /// Update from a legacy v2 `gui_empty_state` header and section list (previews and unit tests).
    public func update(header: Wire.EmptyStateHeader, focusedId: String, sections: [Wire.EmptyStateSection]) {
        self.version = 2
        self.place = sections.contains(where: { $0.sectionId == EmptyStateSectionKind.projects.rawValue })
            ? EmptyStatePlace.outside.rawValue
            : EmptyStatePlace.project.rawValue
        self.title = header.title
        self.path = header.path
        self.projectIcon = ""
        self.gitBranch = ""
        self.gitChangedCount = 0
        self.lastCommitAge = ""
        self.folderNote = header.status.hasPrefix("Not a project") ? header.status : ""
        self.needsYouCount = 0
        self.workingCount = 0
        self.reviewLabel = ""
        self.reviewShortcut = ""
        self.status = header.status
        self.note = header.note
        self.focusedId = focusedId
        self.composerFocused = false
        self.composerText = ""
        self.composerImageOffer = 0
        self.composerImages = []
        self.composerTargetLabel = self.place == EmptyStatePlace.outside.rawValue ? "Scratch" : header.title
        self.composerIsScratch = self.place == EmptyStatePlace.outside.rawValue
        self.composerPlaceholder = ""
        self.composerFocusHint = "i"
        self.modelLabel = ""
        self.thinkingLabel = ""
        self.providerStatus = EmptyStateProviderStatus.connected.rawValue
        self.installingLabel = ""
        self.sections = sections.map { section in
            EmptyStateSectionModel(
                sectionId: section.sectionId,
                title: section.title,
                items: section.items.map { item in
                    EmptyStateItemModel(
                        kind: item.kind,
                        itemId: item.id,
                        label: item.label,
                        detail: item.detail,
                        jumpKey: item.jumpKey,
                        chord: item.chord,
                        icon: item.icon,
                        iconColor: Self.color(from: item.iconColorRGB),
                        meta: item.meta,
                        state: item.state
                    )
                },
                empty: section.empty
            )
        }
        self.visible = true
    }

    /// Whether `itemId` is the focused row.
    public func isFocused(_ itemId: String) -> Bool {
        !focusedId.isEmpty && focusedId == itemId
    }

    /// Clear all home state.
    public func hide() {
        visible = false
        version = 3
        place = 0
        title = ""
        path = ""
        projectIcon = ""
        gitBranch = ""
        gitChangedCount = 0
        lastCommitAge = ""
        folderNote = ""
        needsYouCount = 0
        workingCount = 0
        reviewLabel = ""
        reviewShortcut = ""
        status = ""
        note = ""
        focusedId = ""
        composerFocused = false
        composerText = ""
        composerImageOffer = 0
        composerImages = []
        composerTargetLabel = "Scratch"
        composerIsScratch = true
        composerPlaceholder = ""
        composerFocusHint = ""
        modelLabel = ""
        thinkingLabel = ""
        providerStatus = 1
        installingLabel = ""
        sections = []
    }

    nonisolated public static func color(from rgb: UInt32) -> Color? {
        guard rgb != 0 else { return nil }
        return Color(
            .sRGB,
            red: Double((rgb >> 16) & 0xFF) / 255.0,
            green: Double((rgb >> 8) & 0xFF) / 255.0,
            blue: Double(rgb & 0xFF) / 255.0
        )
    }
}
