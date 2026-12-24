import CMingaMacosCore
import Foundation

// The shell chrome of a chrome snapshot: notifications (0x99), the edit timeline (0x9B), the empty state (0xA5), config state (0x97), the menu bar (0xAD) and the committed theme (0x74).
//
// Each command replaces its surface, so each accessor copies the whole surface out. Notifications, the edit timeline and the empty state are `nil` when no frame since the last keyframe sent them; config state and the menu bar are settings a keyframe keeps, `nil` only before the first frame sends them. The theme is the committed model's own. `hasSame…(as:)` says whether this snapshot holds the very command `previous` holds, so no frame between them sent it again; `nil` for `previous` stands for the empty chrome before any frame.
//
// The core refuses a frame whose identifiers made from the BEAM's atoms or counters are not UTF-8: the project home's focused id and item ids, config option names and theme preview atoms, and menu bar paths, commands and platform keys. Those read through `MingaText.string`, the same either way. The other identities are held as sent and read through `MingaText.string` too, so one that is not UTF-8 reads as empty, as Swift's retired decoders read the timeline's: a notification id and its action ids, an edit timeline entry id and file path, and a config option's atom value. Everything else is display text and reads through `MingaText.display`, which shows each invalid byte as U+FFFD.

extension MingaChromeSnapshot {
    // MARK: Notifications

    /// The last notification list since the last keyframe, in the BEAM's order, or `nil` when no frame since sent one.
    public var notifications: [MingaNotificationCard]? {
        var list = CMingaMacosCore.MingaNotifications()
        guard minga_chrome_snapshot_notifications(handle, &list) else { return nil }
        return (0..<list.count).compactMap { index in
            var card = CMingaMacosCore.MingaNotification()
            guard minga_chrome_snapshot_notification(handle, index, &card) else { return nil }
            let actions: [MingaNotificationCardAction] = (0..<card.action_count).compactMap { action in
                var raw = CMingaMacosCore.MingaNotificationAction()
                guard minga_chrome_snapshot_notification_action(handle, index, action, &raw) else { return nil }
                return MingaNotificationCardAction(id: MingaText.string(raw.id), label: MingaText.display(raw.label), key: MingaText.display(raw.key))
            }
            return MingaNotificationCard(
                id: MingaText.string(card.id), level: card.level, flags: card.flags,
                createdAt: card.created_at, updatedAt: card.updated_at, autoDismissMs: card.auto_dismiss_ms,
                title: MingaText.display(card.title), body: MingaText.display(card.body), source: MingaText.display(card.source),
                repeatCount: card.repeat_count, actions: actions
            )
        }
    }

    /// Whether this snapshot holds the very notification list `previous` holds.
    public func hasSameNotifications(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_notifications(handle, previous?.handle)
    }

    // MARK: Edit timeline

    /// The last edit timeline since the last keyframe, hidden or not, or `nil` when no frame since sent one.
    public var editTimeline: MingaEditTimeline? {
        var raw = CMingaMacosCore.MingaEditTimeline()
        guard minga_chrome_snapshot_edit_timeline(handle, &raw) else { return nil }
        let entries: [MingaEditTimelineEntry] = (0..<raw.entry_count).compactMap { index in
            var entry = CMingaMacosCore.MingaEditTimelineEntry()
            guard minga_chrome_snapshot_edit_timeline_entry(handle, index, &entry) else { return nil }
            return MingaEditTimelineEntry(
                index: entry.index, toolName: MingaText.display(entry.tool_name),
                timestampDelta: entry.timestamp_delta, entryID: MingaText.string(entry.entry_id)
            )
        }
        let files: [MingaEditTimelineFile] = (0..<raw.file_count).compactMap { index in
            var file = CMingaMacosCore.MingaEditTimelineFile()
            guard minga_chrome_snapshot_edit_timeline_file(handle, index, &file) else { return nil }
            return MingaEditTimelineFile(
                path: MingaText.string(file.path), entryCount: file.entry_count,
                linesAdded: file.lines_added, linesRemoved: file.lines_removed, reviewStatus: file.review_status
            )
        }
        return MingaEditTimeline(
            visible: raw.visible != 0, viewingIndex: raw.viewing_index, generation: raw.generation,
            entries: entries, files: files
        )
    }

    /// Whether this snapshot holds the very edit timeline `previous` holds.
    public func hasSameEditTimeline(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_edit_timeline(handle, previous?.handle)
    }

    // MARK: Empty state

    /// The visible project home, or `nil` while it is hidden or no frame since the last keyframe sent one.
    public var emptyState: MingaEmptyState? {
        var raw = CMingaMacosCore.MingaEmptyState()
        guard minga_chrome_snapshot_empty_state(handle, &raw) else { return nil }
        let sections: [MingaEmptyStateSection] = (0..<raw.section_count).compactMap { index in
            var section = CMingaMacosCore.MingaEmptyStateSection()
            guard minga_chrome_snapshot_empty_state_section(handle, index, &section) else { return nil }
            let items: [MingaEmptyStateItem] = (0..<section.item_count).compactMap { item in
                var row = CMingaMacosCore.MingaEmptyStateItem()
                guard minga_chrome_snapshot_empty_state_item(handle, index, item, &row) else { return nil }
                return MingaEmptyStateItem(
                    kind: row.kind, id: MingaText.string(row.id), label: MingaText.display(row.label),
                    detail: MingaText.display(row.detail), meta: MingaText.display(row.meta),
                    jumpKey: MingaText.display(row.jump_key), chord: MingaText.display(row.chord),
                    icon: MingaText.display(row.icon), iconColor: row.icon_color, iconKind: row.icon_kind,
                    state: MingaText.display(row.state), stateCode: row.state_code, group: row.group,
                    flags: row.flags, needsYouCount: row.needs_you_count, workingCount: row.working_count,
                    branch: MingaText.display(row.branch), changedCount: row.changed_count,
                    openFilesCount: row.open_files_count, gitStatus: MingaText.display(row.git_status),
                    lineHint: MingaText.display(row.line_hint), dirPath: MingaText.display(row.dir_path),
                    filename: MingaText.display(row.filename), errorCount: row.error_count,
                    recencyLabel: MingaText.display(row.recency_label), targetLabel: MingaText.display(row.target_label),
                    snippet: MingaText.display(row.snippet)
                )
            }
            return MingaEmptyStateSection(
                sectionID: section.section_id, title: MingaText.display(section.title),
                empty: MingaText.display(section.empty), activeCount: section.active_count, items: items
            )
        }
        return MingaEmptyState(
            version: raw.version, place: raw.place,
            title: MingaText.display(raw.title), path: MingaText.display(raw.path),
            projectIcon: MingaText.display(raw.project_icon), gitBranch: MingaText.display(raw.git_branch),
            gitChangedCount: raw.git_changed_count, lastCommitAge: MingaText.display(raw.last_commit_age),
            folderNote: MingaText.display(raw.folder_note), needsYouCount: raw.needs_you_count,
            workingCount: raw.working_count, reviewLabel: MingaText.display(raw.review_label),
            reviewShortcut: MingaText.display(raw.review_shortcut),
            status: MingaText.display(raw.status), note: MingaText.display(raw.note),
            focusedID: MingaText.string(raw.focused_id),
            composerFocused: raw.composer_focused != 0, composerText: MingaText.display(raw.composer_text),
            composerTargetLabel: MingaText.display(raw.composer_target_label),
            composerIsScratch: raw.composer_is_scratch != 0,
            composerPlaceholder: MingaText.display(raw.composer_placeholder),
            composerFocusHint: MingaText.display(raw.composer_focus_hint),
            modelLabel: MingaText.display(raw.model_label),
            thinkingLabel: MingaText.display(raw.thinking_label),
            providerStatus: raw.provider_status,
            installingLabel: MingaText.display(raw.installing_label),
            sections: sections
        )
    }

    /// Whether this snapshot holds the very empty state `previous` holds, hidden or not.
    public func hasSameEmptyState(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_empty_state(handle, previous?.handle)
    }

    // MARK: New project modal (0xBD)

    /// The visible window-level New project modal, or `nil` while hidden or not sent since the last keyframe.
    public var newProjectModal: MingaNewProjectModal? {
        var raw = CMingaMacosCore.MingaNewProjectModal()
        guard minga_chrome_snapshot_new_project_modal(handle, &raw) else { return nil }
        let steps: [String] = (0..<raw.step_count).compactMap { index in
            var step = CMingaMacosCore.MingaBytes()
            guard minga_chrome_snapshot_new_project_modal_step(handle, index, &step) else { return nil }
            return MingaText.display(step)
        }
        return MingaNewProjectModal(
            isExistingGit: raw.is_existing_git != 0,
            submitting: raw.submitting != 0,
            canSubmit: raw.can_submit != 0,
            title: MingaText.display(raw.title),
            pathText: MingaText.display(raw.path_text),
            resolvedPath: MingaText.display(raw.resolved_path),
            error: MingaText.display(raw.error),
            statusText: MingaText.display(raw.status_text),
            createHint: MingaText.display(raw.create_hint),
            submitLabel: MingaText.display(raw.submit_label),
            submitKey: MingaText.display(raw.submit_key),
            cancelLabel: MingaText.display(raw.cancel_label),
            cancelKey: MingaText.display(raw.cancel_key),
            steps: steps
        )
    }

    /// Whether this snapshot holds the very New project modal `previous` holds, hidden or not.
    public func hasSameNewProjectModal(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_new_project_modal(handle, previous?.handle)
    }

    // MARK: Config state

    /// The last config state any frame sent, or `nil` before the first; a keyframe keeps it.
    public var configState: MingaConfigState? {
        var raw = CMingaMacosCore.MingaConfigState()
        guard minga_chrome_snapshot_config_state(handle, &raw) else { return nil }
        let options: [MingaConfigOption] = (0..<raw.option_count).compactMap { index in
            var option = CMingaMacosCore.MingaConfigOption()
            guard minga_chrome_snapshot_config_option(handle, index, &option),
                  let value = MingaConfigValue(option) else { return nil }
            return MingaConfigOption(name: MingaText.string(option.name), value: value)
        }
        let previews: [MingaThemePreview] = (0..<raw.theme_preview_count).compactMap { index in
            var preview = CMingaMacosCore.MingaThemePreview()
            guard minga_chrome_snapshot_config_theme_preview(handle, index, &preview) else { return nil }
            return MingaThemePreview(
                name: MingaText.display(preview.display_name), atom: MingaText.string(preview.atom),
                editorBg: preview.editor_bg, editorFg: preview.editor_fg, accent: preview.accent
            )
        }
        let keybindings: [MingaConfigKeybinding] = (0..<raw.keybinding_count).compactMap { index in
            var binding = CMingaMacosCore.MingaConfigKeybinding()
            guard minga_chrome_snapshot_config_keybinding(handle, index, &binding) else { return nil }
            return MingaConfigKeybinding(
                mode: MingaText.display(binding.mode), key: MingaText.display(binding.key),
                command: MingaText.display(binding.command), description: MingaText.display(binding.description)
            )
        }
        return MingaConfigState(options: options, themePreviews: previews, keybindings: keybindings)
    }

    /// Whether this snapshot holds the very config state `previous` holds.
    public func hasSameConfigState(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_config_state(handle, previous?.handle)
    }

    // MARK: Menu bar

    /// The last menu bar any frame sent, in the BEAM's order, or `nil` before the first; a keyframe keeps it.
    public var menuBar: [MingaMenuBarItem]? {
        var raw = CMingaMacosCore.MingaMenuBar()
        guard minga_chrome_snapshot_menu_bar(handle, &raw) else { return nil }
        return (0..<raw.item_count).compactMap { index in
            var item = CMingaMacosCore.MingaMenuBarItem()
            guard minga_chrome_snapshot_menu_bar_item(handle, index, &item) else { return nil }
            return MingaMenuBarItem(
                path: MingaText.string(item.path), label: MingaText.display(item.label), section: MingaText.display(item.section),
                kind: item.kind, command: MingaText.string(item.command), platformKey: MingaText.string(item.platform_key)
            )
        }
    }

    /// Whether this snapshot holds the very menu bar `previous` holds.
    public func hasSameMenuBar(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_menu_bar(handle, previous?.handle)
    }

    // MARK: Theme

    /// The committed theme, one colour per slot in ascending slot order, or `nil` before the first frame.
    public var theme: [MingaThemeColor]? {
        var raw = CMingaMacosCore.MingaTheme()
        guard minga_chrome_snapshot_theme(handle, &raw) else { return nil }
        return (0..<raw.slot_count).compactMap { index in
            var color = CMingaMacosCore.MingaThemeColor()
            guard minga_chrome_snapshot_theme_color(handle, index, &color) else { return nil }
            return MingaThemeColor(slot: color.slot, rgb: color.rgb)
        }
    }

    /// Whether this snapshot holds the very theme `previous` holds: a frame that sent a theme between them, even an unchanged one, makes them differ.
    public func hasSameTheme(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_theme(handle, previous?.handle)
    }
}

/// One notification card. `level` is the wire byte (0 info, 1 warning, 2 error, 3 success, 4 progress); `autoDismissMs` is `UInt32.max` for a card that stays.
public struct MingaNotificationCard: Sendable, Equatable {
    public let id: String
    public let level: UInt8
    public let flags: UInt8
    public let createdAt: UInt64
    public let updatedAt: UInt64
    public let autoDismissMs: UInt32
    public let title: String
    public let body: String
    public let source: String
    public let repeatCount: UInt16
    public let actions: [MingaNotificationCardAction]
}

/// One action on a notification card.
public struct MingaNotificationCardAction: Sendable, Equatable {
    public let id: String
    public let label: String
    public let key: String
}

/// The edit timeline. `generation` is 0 while it is hidden.
public struct MingaEditTimeline: Sendable, Equatable {
    public let visible: Bool
    public let viewingIndex: UInt16
    public let generation: UInt32
    public let entries: [MingaEditTimelineEntry]
    public let files: [MingaEditTimelineFile]
}

/// One edit timeline entry; `entryID` is empty while the timeline is hidden.
public struct MingaEditTimelineEntry: Sendable, Equatable {
    public let index: UInt8
    public let toolName: String
    public let timestampDelta: UInt32
    public let entryID: String
}

/// One file the edit timeline touched.
public struct MingaEditTimelineFile: Sendable, Equatable {
    public let path: String
    public let entryCount: UInt8
    public let linesAdded: UInt32
    public let linesRemoved: UInt32
    public let reviewStatus: UInt8
}

/// The visible project home.
public struct MingaEmptyState: Sendable, Equatable {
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
    public let focusedID: String
    public let composerFocused: Bool
    public let composerText: String
    public let composerTargetLabel: String
    public let composerIsScratch: Bool
    public let composerPlaceholder: String
    public let composerFocusHint: String
    public let modelLabel: String
    public let thinkingLabel: String
    public let providerStatus: UInt8
    public let installingLabel: String
    public let sections: [MingaEmptyStateSection]
}

/// One project home section; `sectionID` is the wire byte.
public struct MingaEmptyStateSection: Sendable, Equatable {
    public let sectionID: UInt8
    public let title: String
    public let empty: String
    public let activeCount: UInt16
    public let items: [MingaEmptyStateItem]
}

/// One project home row; `kind` is the wire byte and `iconColor` 0xRRGGBB.
public struct MingaEmptyStateItem: Sendable, Equatable {
    public let kind: UInt8
    public let id: String
    public let label: String
    public let detail: String
    public let meta: String
    public let jumpKey: String
    public let chord: String
    public let icon: String
    public let iconColor: UInt32
    public let iconKind: UInt8
    public let state: String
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
}

/// The window-level New project modal (`gui_new_project_modal`, 0xBD).
public struct MingaNewProjectModal: Sendable, Equatable {
    public let isExistingGit: Bool
    public let submitting: Bool
    public let canSubmit: Bool
    public let title: String
    public let pathText: String
    public let resolvedPath: String
    public let error: String
    public let statusText: String
    public let createHint: String
    public let submitLabel: String
    public let submitKey: String
    public let cancelLabel: String
    public let cancelKey: String
    public let steps: [String]
}

/// The settings panel's state.
public struct MingaConfigState: Sendable, Equatable {
    /// In the BEAM's order; a name sent twice appears twice.
    public let options: [MingaConfigOption]
    public let themePreviews: [MingaThemePreview]
    public let keybindings: [MingaConfigKeybinding]
}

/// One option and its value.
public struct MingaConfigOption: Sendable, Equatable {
    public let name: String
    public let value: MingaConfigValue
}

/// An option's value, by its wire type.
public enum MingaConfigValue: Sendable, Equatable {
    case bool(Bool)
    case int(Int32)
    case string(String)
    case atom(String)
    case float(Double)

    /// The value the core held, or `nil` for a value type this build does not know, which the option is then left out for.
    init?(_ option: CMingaMacosCore.MingaConfigOption) {
        switch option.value_type {
        case 1: self = .bool(option.bool_value)
        case 2: self = .int(option.int_value)
        // A string value is shown in the settings panel; an atom value is matched against the shell's own names, such as a theme preview's atom.
        case 3: self = .string(MingaText.display(option.text))
        case 4: self = .atom(MingaText.string(option.text))
        case 5: self = .float(Double(bitPattern: option.float_bits))
        default:
            assertionFailure("config option value type \(option.value_type) is not one the core holds")
            return nil
        }
    }
}

/// One built-in theme preview; colours are 0xRRGGBB.
public struct MingaThemePreview: Sendable, Equatable {
    public let name: String
    public let atom: String
    public let editorBg: UInt32
    public let editorFg: UInt32
    public let accent: UInt32
}

/// One keybinding the settings panel lists.
public struct MingaConfigKeybinding: Sendable, Equatable {
    public let mode: String
    public let key: String
    public let command: String
    public let description: String
}

/// One menu bar item; `kind` is the wire byte (0 command, 1 group).
public struct MingaMenuBarItem: Sendable, Equatable {
    public let path: String
    public let label: String
    public let section: String
    public let kind: UInt8
    public let command: String
    public let platformKey: String
}

/// One theme slot and its colour, 0xRRGGBB.
public struct MingaThemeColor: Sendable, Equatable {
    public let slot: UInt8
    public let rgb: UInt32

    /// The slot as the shell applies it: id, red, green, blue.
    public var components: (slotId: UInt8, r: UInt8, g: UInt8, b: UInt8) {
        (slot, UInt8((rgb >> 16) & 0xFF), UInt8((rgb >> 8) & 0xFF), UInt8(rgb & 0xFF))
    }
}
