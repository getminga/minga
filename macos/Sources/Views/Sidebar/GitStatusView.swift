/// Git status panel for the left sidebar.
///
/// Shows branch info, file changes grouped by section (staged, changes,
/// untracked, conflicts), and a commit message input. Matches the visual
/// density and interaction patterns of FileTreeView.

import AppKit
import MingaProtocol
import SwiftUI

public struct GitStatusView: View {
    @_spi(FocusPolicy) public static func isCommitEditorResponder(_ responder: NSResponder?) -> Bool {
        responder is GitCommitTextView
    }

    public enum Action: Equatable, Sendable {
        case discardFile(GitStatusEntryTarget)
        case unstageAll(panelID: UInt64)
        case stageAll(panelID: UInt64)
        case openFile(GitStatusEntryTarget)
        case openDiff(GitStatusEntryTarget)
        case copyPath(GitStatusEntryTarget)
        case stageFile(GitStatusEntryTarget)
        case unstageFile(GitStatusEntryTarget)
        case pull(panelID: UInt64)
        case push(panelID: UInt64)
        case fetch(panelID: UInt64)
        case commit(panelID: UInt64, message: String)
        case amend(panelID: UInt64, message: String)
        case pullAndRetry(toastID: UInt64)
        /// Runs a clean tree's next step by the command it names.
        case executeCommand(name: String)
    }

    public let state: GitStatusState
    @Environment(\.themeColors) private var theme
    @Environment(\.editorFocusPolicy) private var focusPolicy

    private var isSuspended: Bool {
        focusPolicy?.focusOwnerState.promptControlsSuspended == true
    }

    public let sendAction: ViewActionHandler<Action>?
    public let usesPreviewEagerLayout: Bool

    public init(
        state: GitStatusState,
        sendAction: ViewActionHandler<Action>?,
        usesPreviewEagerLayout: Bool = false
    ) {
        self.state = state
        self.sendAction = sendAction
        self.usesPreviewEagerLayout = usesPreviewEagerLayout
    }

    private let rowHeight: CGFloat = 26
    private let sectionHeaderHeight: CGFloat = 28
    private let commitMessageEditorHeight: CGFloat = 72
    private let directoryMaxWidth: CGFloat = 120
    @Namespace private var fileMoveNamespace

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var animDuration: Double {
        reduceMotion ? 0 : 0.15
    }

    @State private var hoveredEntryId: UInt32? = nil
    @State private var hoveredSection: GitStatusSection? = nil
    @State private var fileToDiscard: (filename: String, target: GitStatusEntryTarget)? = nil

    public var body: some View {
        let snapshot = state.snapshot
        VStack(spacing: 0) {
            // Toast banner
            if let toast = snapshot.toastMessage {
                toastBanner(message: toast, level: snapshot.toastLevel, action: snapshot.toastAction, id: snapshot.toastID)
            }

            Group {
                if snapshot.repoState == .notARepo {
                    notARepoView
                } else if snapshot.repoState == .loading {
                    loadingView
                } else if snapshot.isClean {
                    cleanView(snapshot)
                } else {
                    fileList(snapshot)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(minHeight: 0, maxHeight: .infinity)
            .clipped()
            .layoutPriority(0)

            // Preserve explicit commit/amend controls, even for a clean tree.
            if snapshot.repoState == .normal, snapshot.panelID != 0 {
                commitArea(snapshot)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
            }
        }
        .background(theme.treeBg)
        .focusable(false)
        .focusEffectDisabled()
        .alert("Discard Changes?", isPresented: Binding(
            get: { fileToDiscard != nil },
            set: { if !$0 { fileToDiscard = nil } }
        ), presenting: fileToDiscard) { offer in
            Button("Cancel", role: .cancel) {
                fileToDiscard = nil
            }
            Button("Discard", role: .destructive) {
                sendAction?(.discardFile(offer.target))
                fileToDiscard = nil
            }
        } message: { offer in
            Text("Discard changes in \(offer.filename)? This cannot be undone.")
        }
    }

    // MARK: - Empty states

    @ViewBuilder
    private var notARepoView: some View {
        VStack(spacing: Spacing.sm) {
            Spacer()
            Image(systemName: "folder.badge.questionmark")
                .font(Typography.font(.illustration))
                .foregroundStyle(theme.treeFg.opacity(0.2))
            Text("Not a git repository")
                .font(Typography.font(.emphasis, weight: .medium))
                .foregroundStyle(theme.treeFg.opacity(0.4))
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var loadingView: some View {
        VStack(spacing: Spacing.sm) {
            Spacer()
            ProgressView()
                .scaleEffect(0.6)
                .tint(theme.treeFg.opacity(0.4))
            Text("Loading\u{2026}")
                .font(Typography.font(.body))
                .foregroundStyle(theme.treeFg.opacity(0.4))
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func cleanView(_ snapshot: GitStatusSnapshot) -> some View {
        if let clean = state.cleanTree {
            EmptyListPanel(empty: clean, textColor: theme.treeFg, accentColor: theme.accent, selectionColor: theme.treeSelectionBg) { action in
                sendAction?(.executeCommand(name: "git_status_clean_action:\(snapshot.panelID):\(action.id)"))
            }
        } else {
            legacyCleanView
        }
    }

    @ViewBuilder
    private var legacyCleanView: some View {
        VStack(spacing: Spacing.sm) {
            Spacer()
            Image(systemName: "checkmark.circle")
                .font(Typography.font(.illustration))
                .foregroundStyle(theme.gitAddedFg.opacity(0.4))
            Text("Nothing to commit")
                .font(Typography.font(.emphasis, weight: .medium))
                .foregroundStyle(theme.treeFg.opacity(0.5))
            Text("Working tree clean")
                .font(Typography.font(.body))
                .foregroundStyle(theme.treeFg.opacity(0.3))
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - File list

    @ViewBuilder
    private func fileList(_ snapshot: GitStatusSnapshot) -> some View {
        if usesPreviewEagerLayout {
            VStack(spacing: 0) {
                sectionBlock(.conflicted, snapshot: snapshot)
                sectionBlock(.staged, snapshot: snapshot)
                sectionBlock(.changed, snapshot: snapshot)
                sectionBlock(.untracked, snapshot: snapshot)
            }
            .padding(.top, Spacing.hairline)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .clipped()
            .animation(.easeInOut(duration: animDuration), value: snapshot.entriesRevision)
        } else {
            ScrollView(.vertical) {
                LazyVStack(spacing: 0) {
                    sectionBlock(.conflicted, snapshot: snapshot)
                    sectionBlock(.staged, snapshot: snapshot)
                    sectionBlock(.changed, snapshot: snapshot)
                    sectionBlock(.untracked, snapshot: snapshot)
                }
                .padding(.top, Spacing.hairline)
                .animation(.easeInOut(duration: animDuration), value: snapshot.entriesRevision)
                .modernOverlayScrollbars()
            }
        }
    }

    @ViewBuilder
    private func sectionBlock(_ section: GitStatusSection, snapshot: GitStatusSnapshot) -> some View {
        let entries = snapshot.entries(for: section)
        let panelID = snapshot.panelID
        if !entries.isEmpty {
            sectionHeader(section, count: entries.count, panelID: panelID)
            if !state.session.collapsedSections.contains(section) {
                ForEach(entries) { entry in
                    fileRow(entry, panelID: panelID)
                }
            }
        }
    }

    // MARK: - Section header

    @ViewBuilder
    private func sectionHeader(_ section: GitStatusSection, count: Int, panelID: UInt64) -> some View {
        let isCollapsed: Bool = state.session.collapsedSections.contains(section)
        let isHovered: Bool = hoveredSection == section
        let performBulkAction: () -> Void = {
            performSectionBulkAction(section, panelID: panelID)
        }
        let fileWord: String = count == 1 ? "file" : "files"
        let stateWord: String = isCollapsed ? "collapsed" : "expanded"
        let accessibilityVal: String = "\(count) \(fileWord), \(stateWord)"
        let accessibilityHintText: String = isCollapsed ? "Activate to expand" : "Activate to collapse"

        sectionHeaderContent(section, count: count, isCollapsed: isCollapsed, isHovered: isHovered, performBulkAction: performBulkAction)
            .padding(.horizontal, Spacing.lg)
            .frame(height: sectionHeaderHeight)
            .contentShape(Rectangle())
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("git-section-\(section.rawValue)")
            .accessibilityLabel(section.label)
            .accessibilityValue(accessibilityVal)
            .accessibilityHint(accessibilityHintText)
            .accessibilityAction {
                toggleSection(section)
            }
            .modifier(GitSectionAccessibilityActions(section: section, perform: performBulkAction))
            .onTapGesture {
                toggleSection(section)
            }
            .onHover { isHovered in
                hoveredSection = isHovered ? section : nil
            }
    }

    @ViewBuilder
    private func sectionHeaderContent(
        _ section: GitStatusSection,
        count: Int,
        isCollapsed: Bool,
        isHovered: Bool,
        performBulkAction: @escaping () -> Void
    ) -> some View {
        let chevronAngle: Angle = .degrees(isCollapsed ? 0 : 90)
        HStack(spacing: Spacing.xs) {
            Image(systemName: "chevron.right")
                .font(Typography.font(.caption, weight: .semibold))
                .foregroundStyle(theme.treeFg.opacity(0.5))
                .rotationEffect(chevronAngle)
                .animation(.easeInOut(duration: animDuration), value: isCollapsed)
                .frame(width: 14)

            Text(section.label)
                .font(Typography.font(.body, weight: .semibold))
                .foregroundStyle(theme.treeFg.opacity(0.7))
                .textCase(.uppercase)

            Text("\(count)")
                .font(Typography.font(.body, weight: .medium).monospacedDigit())
                .foregroundStyle(theme.treeFg.opacity(0.4))
                .padding(.horizontal, Spacing.sm)
                .padding(.vertical, Spacing.pixel)
                .background(
                    Capsule().fill(theme.treeFg.opacity(0.08))
                )

            Spacer()

            // Bulk action buttons (visible on hover)
            if isHovered {
                sectionActions(section, perform: performBulkAction)
                    .transition(.opacity.animation(.easeInOut(duration: animDuration)))
            }
        }
    }

    @ViewBuilder
    private func sectionActions(_ section: GitStatusSection, perform: @escaping () -> Void) -> some View {
        HStack(spacing: Spacing.hairline) {
            switch section {
            case .staged:
                actionButton(systemName: "minus", tooltip: "Unstage All", action: perform)
            case .changed, .untracked:
                actionButton(systemName: "plus", tooltip: "Stage All", action: perform)
            case .conflicted:
                EmptyView()
            }
        }
    }

    @ViewBuilder
    private func actionButton(systemName: String, tooltip: String, action: @escaping () -> Void) -> some View {
        SidebarHeaderButton(
            systemName: systemName,
            barFg: theme.treeFg,
            tooltip: tooltip,
            height: 24,
            action: action
        )
    }

    // MARK: - File row

    @ViewBuilder
    private func fileRow(_ entry: GitStatusEntry, panelID: UInt64) -> some View {
        let isHovered: Bool = hoveredEntryId == entry.id
        let target = GitStatusEntryTarget(panelID: panelID, path: entry.path, section: entry.section.rawValue)
        let perform: (GitEntryAccessibilityAction) -> Void = { action in
            performEntryAction(action, for: entry, target: target)
        }
        let accessibilityLbl: String = "\(statusAccessibilityLabel(entry.status)) file: \(entry.filename)"
        let accessibilityVal: String = "\(entry.section.label), \(entry.path)"

        fileRowContent(entry, isHovered: isHovered, perform: perform)
            .padding(.horizontal, Spacing.lg)
            .frame(height: rowHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(rowBackground(isHovered: isHovered))
            .contentShape(Rectangle())
            .onHover { hovered in
                hoveredEntryId = hovered ? entry.id : nil
            }
            .matchedGeometryEffect(id: state.animationID(for: entry), in: fileMoveNamespace)
            .onTapGesture {
                perform(.open)
            }
            .contextMenu { fileContextMenu(entry.section, offersReveal: state.snapshot.revealPath(for: entry) != nil, perform: perform) }
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("git-file-\(entry.id)")
            .accessibilityLabel(accessibilityLbl)
            .accessibilityValue(accessibilityVal)
            .accessibilityAction {
                perform(.open)
            }
            .modifier(GitEntryAccessibilityActions(section: entry.section, offersReveal: state.snapshot.revealPath(for: entry) != nil, perform: perform))
    }

    @ViewBuilder
    private func fileRowContent(
        _ entry: GitStatusEntry,
        isHovered: Bool,
        perform: @escaping (GitEntryAccessibilityAction) -> Void
    ) -> some View {
        HStack(spacing: 0) {
            // Status letter (M, A, D, R, C, ?, !)
            Text(statusLetter(entry.status))
                .font(Typography.font(.body, weight: .bold, design: .monospaced))
                .foregroundStyle(statusColor(entry.status))
                .frame(width: 18, alignment: .center)

            Spacer().frame(width: Spacing.sm)

            // Filename
            Text(entry.filename)
                .font(Typography.font(.emphasis))
                .foregroundStyle(theme.treeFg)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(2)

            // Parent directory (dimmed)
            if !entry.directory.isEmpty {
                Spacer().frame(width: Spacing.xs)

                Text(entry.directory)
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.treeDisabledFg)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .frame(maxWidth: directoryMaxWidth, alignment: .leading)
                    .layoutPriority(0)
            }

            Spacer(minLength: Spacing.xs)

            // Hover-revealed action buttons
            if isHovered {
                rowActions(entry.section, perform: perform)
                    .transition(.opacity.animation(.easeInOut(duration: animDuration)))
            }
        }
    }

    @ViewBuilder
    private func rowActions(_ section: GitStatusSection, perform: @escaping (GitEntryAccessibilityAction) -> Void) -> some View {
        HStack(spacing: Spacing.hairline) {
            switch section {
            case .staged:
                actionButton(systemName: "minus", tooltip: "Unstage") {
                    perform(.unstage)
                }
            case .changed:
                actionButton(systemName: "arrow.uturn.backward", tooltip: "Discard Changes") {
                    perform(.discard)
                }
                actionButton(systemName: "plus", tooltip: "Stage") {
                    perform(.stage)
                }
            case .untracked:
                actionButton(systemName: "plus", tooltip: "Stage") {
                    perform(.stage)
                }
            case .conflicted:
                actionButton(systemName: "plus", tooltip: "Stage (mark resolved)") {
                    perform(.stage)
                }
            }
        }
    }

    @ViewBuilder
    private func fileContextMenu(_ section: GitStatusSection, offersReveal: Bool, perform: @escaping (GitEntryAccessibilityAction) -> Void) -> some View {
        Button("Open File") {
            perform(.open)
        }
        Button("Open Diff") {
            perform(.openDiff)
        }

        Divider()

        switch section {
        case .staged:
            Button("Unstage") {
                perform(.unstage)
            }
        case .changed, .untracked, .conflicted:
            Button(section == .conflicted ? "Stage (Mark Resolved)" : "Stage") {
                perform(.stage)
            }
            Button(role: .destructive) {
                perform(.discard)
            } label: {
                Text("Discard Changes")
            }
        }

        Divider()

        Button("Copy Path") {
            perform(.copyPath)
        }
        if offersReveal {
            Button("Reveal in Finder") {
                perform(.revealInFinder)
            }
        }
    }

    private func toggleSection(_ section: GitStatusSection) {
        guard !state.entries(for: section).isEmpty else { return }
        withAnimation(.easeInOut(duration: animDuration)) {
            state.toggleSection(section)
        }
    }

    private func performSectionBulkAction(_ section: GitStatusSection, panelID: UInt64) {
        switch section {
        case .staged:
            sendAction?(.unstageAll(panelID: panelID))
        case .changed, .untracked:
            sendAction?(.stageAll(panelID: panelID))
        case .conflicted:
            break
        }
    }

    private func performEntryAction(_ action: GitEntryAccessibilityAction, for offeredEntry: GitStatusEntry, target: GitStatusEntryTarget) {
        guard target.panelID == state.snapshot.panelID,
              let entry = currentEntry(matching: offeredEntry) else { return }
        switch action {
        case .open:
            sendAction?(.openFile(target))
        case .openDiff:
            sendAction?(.openDiff(target))
        case .stage:
            sendAction?(.stageFile(target))
        case .unstage:
            sendAction?(.unstageFile(target))
        case .discard:
            fileToDiscard = (entry.filename, target)
        case .copyPath:
            sendAction?(.copyPath(target))
        case .revealInFinder:
            revealInFinder(entry)
        }
    }

    private func currentEntry(matching offeredEntry: GitStatusEntry) -> GitStatusEntry? {
        state.entries(for: offeredEntry.section).first { $0.id == offeredEntry.id && $0 == offeredEntry }
    }

    private func revealInFinder(_ entry: GitStatusEntry) {
        guard let path = state.snapshot.revealPath(for: entry) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    @ViewBuilder
    private func rowBackground(isHovered: Bool) -> some View {
        if isHovered {
            RoundedRectangle(cornerRadius: Radius.sm)
                .fill(theme.treeFg.opacity(0.06))
                .padding(.horizontal, Spacing.xs)
        } else {
            Color.clear
        }
    }

    // MARK: - Commit area

    @ViewBuilder
    private func commitArea(_ snapshot: GitStatusSnapshot) -> some View {
        let panelID = snapshot.panelID
        VStack(spacing: 0) {
            Rectangle()
                .fill(theme.treeSeparatorFg.opacity(0.3))
                .frame(height: 1)

            VStack(spacing: Spacing.md) {
                // Amend toggle
                HStack {
                    Toggle(isOn: Binding(
                        get: { state.session.amendMode },
                        set: { state.setAmendMode($0, for: panelID) }
                    )) {
                        Text("Amend")
                            .font(Typography.font(.body))
                            .foregroundStyle(theme.treeMutedFg)
                    }
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    Spacer()
                }

                // Commit message input with character counter
                ZStack(alignment: .topLeading) {
                    if state.session.draft.isEmpty {
                        Text("Commit message\u{2026}")
                            .font(Typography.font(.body))
                            .foregroundStyle(theme.treeDisabledFg)
                            .padding(.horizontal, Spacing.md)
                            .padding(.vertical, Spacing.sm)
                            .allowsHitTesting(false)
                    }

                    GitCommitTextEditor(
                        text: Binding(
                            get: { state.session.draft },
                            set: { state.updateDraft($0, for: panelID) }
                        ),
                        textColor: theme.treeFg,
                        insertionPointColor: theme.accent
                    )
                    .frame(height: commitMessageEditorHeight)

                    // Character counter (bottom-right)
                    charCounter
                }
                .background(
                    RoundedRectangle(cornerRadius: Radius.sm)
                        .fill(theme.editorBg.opacity(0.5))
                        .overlay(
                            RoundedRectangle(cornerRadius: Radius.sm)
                                .stroke(commitBorderColor, lineWidth: 1)
                        )
                )

                // The synchronized clean-tree offer is local. Keep explicit remote controls for dirty and unsynchronized repositories.
                if !snapshot.isClean || snapshot.ahead > 0 || snapshot.behind > 0 || state.cleanTree == nil {
                    HStack(spacing: Spacing.sm) {
                        if snapshot.behind > 0 {
                            miniButton(systemName: "arrow.down.circle", label: "Pull \(snapshot.behind)") {
                                sendAction?(.pull(panelID: panelID))
                            }
                        }
                        if snapshot.ahead > 0 {
                            miniButton(systemName: "arrow.up.circle", label: "Push \(snapshot.ahead)") {
                                sendAction?(.push(panelID: panelID))
                            }
                        }
                        miniButton(systemName: "arrow.2.circlepath", label: "Fetch") {
                            sendAction?(.fetch(panelID: panelID))
                        }
                        Spacer()
                    }
                }

                // Commit / Amend button
                Button {
                    guard let submission = state.submit(panelID: panelID) else { return }
                    switch submission.action {
                    case .commit:
                        sendAction?(.commit(panelID: submission.panelID, message: submission.message))
                    case .amend:
                        sendAction?(.amend(panelID: submission.panelID, message: submission.message))
                    }
                } label: {
                    HStack(spacing: Spacing.xs) {
                        Image(systemName: state.session.amendMode ? "pencil" : "checkmark")
                            .font(Typography.font(.body, weight: .semibold))
                        Text(state.session.amendMode ? "Amend" : "Commit")
                            .font(Typography.font(.body, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 28)
                    .foregroundStyle(commitButtonEnabled ? readableAccentForeground : theme.treeDisabledFg)
                    .background(
                        RoundedRectangle(cornerRadius: Radius.sm)
                            .fill(commitButtonEnabled ? theme.accent : theme.treeFg.opacity(0.10))
                    )
                }
                .buttonStyle(.plain)
                .disabled(!commitButtonEnabled)
                .help(commitButtonHelp)
            }
            .padding(.horizontal, Spacing.lg)
            .padding(.vertical, Spacing.lg)
        }
        .disabled(isSuspended)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var charCounter: some View {
        let firstLine = state.session.draft.components(separatedBy: "\n").first ?? ""
        let count = firstLine.count
        let color = subjectCountColor(count)

        if !state.session.draft.isEmpty {
            Text("\(count)")
                .font(Typography.font(.body, weight: .medium).monospacedDigit())
                .foregroundStyle(color)
                .padding(.trailing, Spacing.sm)
                .padding(.bottom, Spacing.xs)
                .frame(maxWidth: .infinity, maxHeight: commitMessageEditorHeight, alignment: .bottomTrailing)
                .allowsHitTesting(false)
        }
    }

    private func subjectCountColor(_ count: Int) -> Color {
        if count >= 72 {
            return theme.gutterErrorFg
        }
        if count >= 50 {
            return theme.gutterWarningFg
        }
        return theme.treeDisabledFg
    }

    private var commitBorderColor: Color {
        let firstLine = state.session.draft.components(separatedBy: "\n").first ?? ""
        if firstLine.count >= 72 {
            return theme.gutterErrorFg.opacity(0.5)
        } else if firstLine.count >= 50 {
            return theme.gutterWarningFg.opacity(0.5)
        }
        return theme.treeSeparatorFg
    }

    private var commitButtonEnabled: Bool {
        state.canSubmit
    }

    private var commitButtonHelp: String {
        if let draftCommitTargetID = state.session.draftCommitTargetID, draftCommitTargetID != state.snapshot.commitTargetID {
            return "Clear the draft from the previous Git target before committing"
        }
        if state.session.amendMode {
            return state.session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "Enter a commit message"
                : "Amend the previous commit"
        }
        if state.snapshot.stagedEntries.isEmpty {
            return "Stage files before committing"
        }
        if state.session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Enter a commit message"
        }
        return "Commit staged changes"
    }

    /// Derived locally for readable text on accent-filled controls.
    private var readableAccentForeground: Color {
        theme.treeBg
    }

    private func miniButton(systemName: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Spacing.xs) {
                Image(systemName: systemName)
                    .font(Typography.font(.body))
                Text(label)
                    .font(Typography.font(.body))
            }
            .foregroundStyle(theme.treeMutedFg)
            .padding(.horizontal, Spacing.md)
            .padding(.vertical, Spacing.xs)
            .background(
                RoundedRectangle(cornerRadius: Radius.sm)
                    .fill(theme.treeFg.opacity(0.06))
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Toast banner

    @ViewBuilder
    private func toastBanner(message: String, level: ToastLevel, action: ToastAction, id: UInt64) -> some View {
        HStack(spacing: Spacing.sm) {
            Image(systemName: level == .success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(Typography.font(.body))
                .foregroundStyle(level == .success ? theme.gitAddedFg : theme.gutterErrorFg)

            Text(message)
                .font(Typography.font(.body))
                .foregroundStyle(theme.treeFg)
                .lineLimit(2)

            Spacer(minLength: Spacing.xs)

            if action == .pullAndRetry && id != 0 {
                Button("Pull & Retry") {
                    sendAction?(.pullAndRetry(toastID: id))
                }
                .font(Typography.font(.body, weight: .medium))
                .buttonStyle(.plain)
                .foregroundStyle(theme.accent)
            }
        }
        .padding(.horizontal, Spacing.md)
        .padding(.vertical, Spacing.sm)
        .background(
            RoundedRectangle(cornerRadius: Radius.sm)
                .fill(level == .success
                    ? theme.gitAddedFg.opacity(0.1)
                    : theme.gutterErrorFg.opacity(0.1))
        )
        .padding(.horizontal, Spacing.sm)
        .padding(.top, Spacing.xs)
        .transition(.move(edge: .top).combined(with: .opacity))
        .animation(.easeInOut(duration: 0.2), value: state.snapshot.toastMessage)
    }

    // MARK: - Status formatting

    private func statusLetter(_ status: GitFileStatus) -> String {
        switch status {
        case .unknown: "•"
        case .modified: "M"
        case .added: "A"
        case .deleted: "D"
        case .renamed: "R"
        case .copied: "C"
        case .untracked: "?"
        case .conflicted: "!"
        }
    }

    private func statusColor(_ status: GitFileStatus) -> Color {
        switch status {
        case .unknown: theme.treeDisabledFg
        case .modified: theme.gitModifiedFg
        case .added: theme.gitAddedFg
        case .deleted: theme.gitDeletedFg
        case .renamed: theme.gitModifiedFg
        case .copied: theme.gitAddedFg
        case .untracked: theme.treeMutedFg
        case .conflicted: theme.gutterErrorFg
        }
    }

    private func statusAccessibilityLabel(_ status: GitFileStatus) -> String {
        switch status {
        case .unknown: "Unknown"
        case .modified: "Modified"
        case .added: "Added"
        case .deleted: "Deleted"
        case .renamed: "Renamed"
        case .copied: "Copied"
        case .untracked: "Untracked"
        case .conflicted: "Conflicted"
        }
    }
}

private enum GitEntryAccessibilityAction {
    case open
    case openDiff
    case stage
    case unstage
    case discard
    case copyPath
    case revealInFinder
}

/// Reveal in Finder, offered only for an entry with a local path the shell can name.
private struct RevealAccessibilityAction: ViewModifier {
    let offered: Bool
    let perform: (GitEntryAccessibilityAction) -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if offered {
            content.accessibilityAction(named: Text("Reveal in Finder")) { perform(.revealInFinder) }
        } else {
            content
        }
    }
}

private struct GitSectionAccessibilityActions: ViewModifier {
    let section: GitStatusSection
    let perform: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        switch section {
        case .staged:
            content.accessibilityAction(named: Text("Unstage All")) { perform() }
        case .changed, .untracked:
            content.accessibilityAction(named: Text("Stage All")) { perform() }
        case .conflicted:
            content
        }
    }
}

private struct GitEntryAccessibilityActions: ViewModifier {
    let section: GitStatusSection
    let offersReveal: Bool
    let perform: (GitEntryAccessibilityAction) -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        let commonActions = content
            .accessibilityAction(named: Text("Open Diff")) { perform(.openDiff) }
            .accessibilityAction(named: Text("Copy Path")) { perform(.copyPath) }
            .modifier(RevealAccessibilityAction(offered: offersReveal, perform: perform))

        switch section {
        case .staged:
            commonActions.accessibilityAction(named: Text("Unstage")) { perform(.unstage) }
        case .changed, .untracked:
            commonActions
                .accessibilityAction(named: Text("Stage")) { perform(.stage) }
                .accessibilityAction(named: Text("Discard Changes")) { perform(.discard) }
        case .conflicted:
            commonActions
                .accessibilityAction(named: Text("Stage (Mark Resolved)")) { perform(.stage) }
                .accessibilityAction(named: Text("Discard Changes")) { perform(.discard) }
        }
    }
}

/// Native multi-line commit message editor so focus policy can hand off cleanly and preserve IME drafts.
struct GitCommitTextEditor: NSViewRepresentable {
    @Environment(\.editorFocusPolicy) private var focusPolicy
    @Binding var text: String
    let textColor: Color
    let insertionPointColor: Color

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true

        let textView = GitCommitTextView()
        textView.delegate = context.coordinator
        textView.drawsBackground = false
        textView.isRichText = false
        textView.usesFindBar = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.font = NSFont.systemFont(ofSize: Typography.Step.body.rawValue)
        textView.textContainerInset = NSSize(width: Spacing.xs, height: Spacing.sm)
        textView.textContainer?.lineFragmentPadding = Spacing.xs
        textView.textContainer?.widthTracksTextView = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.setAccessibilityLabel("Commit message")
        textView.setAccessibilityIdentifier("minga.git-status.commit-message")
        textView.isEditable = context.environment.isEnabled
        textView.isSelectable = context.environment.isEnabled
        applyStyle(to: textView)
        context.coordinator.focusPolicy = focusPolicy
        context.coordinator.reconcile(textView: textView, text: text)

        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.text = $text
        context.coordinator.focusPolicy = focusPolicy
        guard let textView = scrollView.documentView as? GitCommitTextView else { return }
        textView.isEditable = context.environment.isEnabled
        textView.isSelectable = context.environment.isEnabled
        applyStyle(to: textView)
        context.coordinator.reconcile(textView: textView, text: text)
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.focusPolicy?.nativeTextEditingDidEnd()
    }

    private func applyStyle(to textView: GitCommitTextView) {
        textView.textColor = NSColor(textColor)
        textView.insertionPointColor = NSColor(insertionPointColor)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        weak var focusPolicy: (any EditorFocusControlling)?
        private var applyingAuthoritativeText = false

        init(text: Binding<String>) {
            self.text = text
        }

        func reconcile(textView: NSTextView, text: String) {
            guard !applyingAuthoritativeText, !textView.hasMarkedText(), textView.string != text else { return }
            applyingAuthoritativeText = true
            let selection = textView.selectedRange()
            textView.string = text
            textView.setSelectedRange(SearchState.clampSelection(selection, to: text))
            applyingAuthoritativeText = false
        }

        func textDidChange(_ notification: Notification) {
            guard !applyingAuthoritativeText,
                  let textView = notification.object as? NSTextView,
                  textView.isEditable,
                  !textView.hasMarkedText()
            else { return }
            text.wrappedValue = textView.string
            if focusPolicy?.focusOwnerState.decodedOwner?.ownsPrompt == true {
                focusPolicy?.nativeTextEditingDidEnd()
            }
        }

        func textDidEndEditing(_ notification: Notification) {
            focusPolicy?.nativeTextEditingDidEnd()
        }
    }
}

final class GitCommitTextView: NSTextView {
    override var mouseDownCanMoveWindow: Bool { false }
}

// MARK: - Previews

private func gitStatusPreviewState() -> GitStatusState {
    let state = GitStatusState()
    PreviewFixtures.populateGitStatus(state)
    return state
}

#Preview("Git Status") {
    let theme = PreviewFixtures.theme()
    GitStatusView(state: gitStatusPreviewState(), sendAction: { _ in }, usesPreviewEagerLayout: true)
        .frame(width: 280, height: 600)
        .background(theme.treeBg)
        .environment(\.themeColors, theme)
}
