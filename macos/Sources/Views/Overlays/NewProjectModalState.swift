/// Observable state for the window-level `New project` modal (`gui_new_project_modal`, 0xBD, #6093, #6094).
///
/// The modal is rendered above any active surface (`*home*` or open editor buffer) as a root window overlay.
/// `CommandDispatcher` is the single writer; the view only reads.

import Foundation
import Observation

/// Value snapshot passed from `CommandDispatcher` into `NewProjectModalState`.
nonisolated public struct NewProjectModalSnapshot: Sendable, Equatable {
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

    public init(
        isExistingGit: Bool = false,
        submitting: Bool = false,
        canSubmit: Bool = true,
        title: String = "New project",
        pathText: String = "",
        resolvedPath: String = "",
        error: String = "",
        statusText: String = "",
        createHint: String = "",
        submitLabel: String = "Create project",
        submitKey: String = "↩",
        cancelLabel: String = "Cancel",
        cancelKey: String = "Esc",
        steps: [String] = []
    ) {
        self.isExistingGit = isExistingGit
        self.submitting = submitting
        self.canSubmit = canSubmit
        self.title = title
        self.pathText = pathText
        self.resolvedPath = resolvedPath
        self.error = error
        self.statusText = statusText
        self.createHint = createHint
        self.submitLabel = submitLabel
        self.submitKey = submitKey
        self.cancelLabel = cancelLabel
        self.cancelKey = cancelKey
        self.steps = steps
    }
}

/// Observable presentation state for `NewProjectModalView`.
@Observable
public final class NewProjectModalState {
    public init() {}

    public var visible: Bool = false
    public var isExistingGit: Bool = false
    public var submitting: Bool = false
    public var canSubmit: Bool = false
    public var title: String = "New project"
    public var pathText: String = ""
    public var resolvedPath: String = ""
    public var error: String = ""
    public var statusText: String = ""
    public var createHint: String = ""
    public var submitLabel: String = "Create project"
    public var submitKey: String = "↩"
    public var cancelLabel: String = "Cancel"
    public var cancelKey: String = "Esc"
    public var steps: [String] = []

    /// Updates the modal from a committed snapshot and marks it visible.
    public func update(snapshot: NewProjectModalSnapshot) {
        isExistingGit = snapshot.isExistingGit
        submitting = snapshot.submitting
        canSubmit = snapshot.canSubmit
        title = snapshot.title
        pathText = snapshot.pathText
        resolvedPath = snapshot.resolvedPath
        error = snapshot.error
        statusText = snapshot.statusText
        createHint = snapshot.createHint
        submitLabel = snapshot.submitLabel
        submitKey = snapshot.submitKey
        cancelLabel = snapshot.cancelLabel
        cancelKey = snapshot.cancelKey
        steps = snapshot.steps
        visible = true
    }

    /// Clears and hides the modal.
    public func hide() {
        visible = false
        isExistingGit = false
        submitting = false
        canSubmit = false
        title = "New project"
        pathText = ""
        resolvedPath = ""
        error = ""
        statusText = ""
        createHint = ""
        submitLabel = "Create project"
        submitKey = "↩"
        cancelLabel = "Cancel"
        cancelKey = "Esc"
        steps = []
    }
}
