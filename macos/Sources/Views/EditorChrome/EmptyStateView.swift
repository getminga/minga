/// Two-column `*home*` workspace hub matching `design/boards/Chrome_Home.dc.html` (#6094).
///
/// Rendered over the Metal editor surface when `EmptyStateState.visible` is true. Every layout
/// measurement comes from `HomeMetrics` / `Spacing` / `Radius` / `Typography`, every colour comes
/// from shipping `ThemeColors` roles (`surface`, `surfaceBar`, `border`, `text`, `textMuted`,
/// `focus`, `minga`, `done`, `needsYou`, `warning`, `failure`), and every state word comes from
/// `SpineState`. Keyboard input flows through `EditorNSView` to the BEAM; pointer actions emit
/// semantic `Action` values.

import SwiftUI
import MingaProtocol

public struct EmptyStateView: View {
    public enum Action: Equatable, Sendable {
        case activatePosition(id: String)
        case activateItem(id: String)
        case openActMenu(id: String)
        case focusComposer(Bool)
        case changeComposer(String)
        case removeComposerImage(UInt64)
        case submitComposer
        case insertComposerNewline
        case pickModel
        case review
    }

    public init(state: EmptyStateState, sendAction: ViewActionHandler<Action>?) {
        self.state = state
        self.sendAction = sendAction
    }

    public let state: EmptyStateState
    public let sendAction: ViewActionHandler<Action>?

    @Environment(\.themeColors) private var theme
    @State private var hoverId: String?
    @State private var composerContentHeight: CGFloat = 0
    @State private var chatsContentHeight: CGFloat = 0

    private let nerdFont = "Symbols Nerd Font Mono"

    public var body: some View {
        GeometryReader { proxy in
            let paneWidth = proxy.size.width
            let isStacked = paneWidth < HomeMetrics.collapseWidth
            let availableInnerWidth = max(0, paneWidth - HomeMetrics.outerPaddingH * 2)
            let contentWidth = min(availableInnerWidth, HomeMetrics.maxWidth)

            ScrollViewReader { outerProxy in
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: HomeMetrics.headerToGridGap) {
                        heroHeader(isStacked: isStacked)
                        if isStacked {
                            stackedBody
                        } else {
                            twoColumnBody(contentWidth: contentWidth)
                        }
                    }
                    .frame(width: contentWidth, alignment: .leading)
                    .padding(.horizontal, HomeMetrics.outerPaddingH)
                    .padding(.top, HomeMetrics.outerPaddingTop)
                    .padding(.bottom, HomeMetrics.outerPaddingBottom)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
                .scrollIndicators(.never)
                .onChange(of: state.focusedId, initial: true) { _, newFocusedId in
                    revealFocusedItem(newFocusedId, outerProxy: outerProxy)
                }
                .onChange(of: state.composerFocused, initial: true) { _, focused in
                    if focused {
                        outerProxy.scrollTo("home.composerSection", anchor: .top)
                    } else {
                        revealFocusedItem(state.focusedId, outerProxy: outerProxy)
                    }
                }
            }
            .background(theme.roleColor(.surface))
            .background {
                Color.clear
                    .anatomyPart("home.pane", text: isStacked ? "stacked" : "twoColumn")
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
            }
        }
    }

    private func outerItemAnchor(_ itemId: String) -> String {
        "outer-\(itemId)"
    }

    private func revealFocusedItem(_ focusedId: String, outerProxy: ScrollViewProxy) {
        guard !state.composerFocused, !focusedId.isEmpty else { return }
        if let chats = chatsSection,
           chats.items.contains(where: { !$0.isAllSessionsAction && $0.itemId == focusedId }) {
            outerProxy.scrollTo("home.chatsCard")
        } else {
            outerProxy.scrollTo(outerItemAnchor(focusedId))
        }
    }

    // MARK: - Grid Layouts

    private func twoColumnBody(contentWidth: CGFloat) -> some View {
        let usable = max(0, contentWidth - HomeMetrics.columnGap)
        let ratioSum = HomeMetrics.columnLeadingRatio + HomeMetrics.columnTrailingRatio
        let leftWidth = floor(usable * (HomeMetrics.columnLeadingRatio / ratioSum))
        let rightWidth = max(0, usable - leftWidth)

        return HomeColumnsLayout(
            leftWidth: leftWidth,
            rightWidth: rightWidth,
            columnGap: HomeMetrics.columnGap,
            chatsMinHeight: HomeMetrics.chatsMinHeight
        ) {
            VStack(alignment: .leading, spacing: HomeMetrics.leftColumnGap) {
                composerSection
                if let nextSection, !nextSection.items.isEmpty {
                    quickActionsStrip(nextSection)
                }
                if let primarySection {
                    primaryCard(primarySection, stretchToFill: true)
                }
            }
            .frame(width: leftWidth, alignment: .topLeading)
            .frame(maxHeight: .infinity, alignment: .topLeading)

            if let chatsSection {
                chatsCard(chatsSection, stretchToFill: true)
                    .frame(width: rightWidth, alignment: .topLeading)
            }
        }
    }

    private var stackedBody: some View {
        VStack(alignment: .leading, spacing: HomeMetrics.leftColumnGap) {
            composerSection
            if let nextSection, !nextSection.items.isEmpty {
                quickActionsStrip(nextSection)
            }
            if let primarySection {
                primaryCard(primarySection, stretchToFill: false)
            }
            if let chatsSection {
                chatsCard(chatsSection, stretchToFill: false)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Sections Lookup

    private var nextSection: EmptyStateSectionModel? {
        state.sections.first { $0.kindEnum == .next }
    }

    private var primarySection: EmptyStateSectionModel? {
        if state.placeEnum == .outside {
            return state.sections.first { $0.kindEnum == .projects }
                ?? state.sections.first { $0.kindEnum == .recent }
        }
        return state.sections.first { $0.kindEnum == .recent }
            ?? state.sections.first { $0.kindEnum == .projects }
    }

    private var chatsSection: EmptyStateSectionModel? {
        state.sections.first { $0.kindEnum == .recentChats }
            ?? state.sections.first { $0.kindEnum == .tasks }
    }

    // MARK: - Top Hero Header

    @ViewBuilder
    private func heroHeader(isStacked: Bool) -> some View {
        if state.placeEnum == .outside {
            outsideHeader
        } else {
            projectHeader(isStacked: isStacked)
        }
    }

    private var outsideHeader: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.md) {
            Text(verbatim: "minga")
                .font(heroWordmarkFont)
                .foregroundStyle(theme.roleColor(.minga))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

            Text(HomePathFormatter.segmentMiddleTruncated(state.path.isEmpty ? "~" : state.path, maxCharacters: 64))
                .font(Typography.font(.emphasis, design: .monospaced))
                .foregroundStyle(theme.roleColor(.textMuted))
                .lineLimit(1)
                .truncationMode(.head)
        }
        .padding(.horizontal, Spacing.hairline)
        .anatomyPart("home.header", text: "minga", font: .toolbar)
    }

    private var heroWordmarkFont: Font {
        WordmarkFont.isAvailable
            ? Font.custom(WordmarkFont.postScriptName, fixedSize: HomeMetrics.wordmarkHeroSize)
            : Font.system(size: HomeMetrics.wordmarkHeroSize, design: .serif).italic()
    }

    private func projectHeader(isStacked: Bool) -> some View {
        HStack(alignment: .center, spacing: Spacing.lg) {
            heroIconWell

            VStack(alignment: .leading, spacing: Spacing.hairline) {
                if isStacked {
                    VStack(alignment: .leading, spacing: Spacing.hairline) {
                        projectHeaderTitle
                        if !state.path.isEmpty {
                            projectHeaderPath
                        }
                    }
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.md) {
                        projectHeaderTitle
                        if !state.path.isEmpty {
                            projectHeaderPath
                        }
                    }
                }

                projectMetaLine
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if !state.reviewLabel.isEmpty {
                reviewButton
            } else if state.placeEnum == .folder {
                addProjectButton
            }
        }
        .anatomyPart("home.header", text: state.title, font: .completion)
    }

    private var projectHeaderTitle: some View {
        Text(state.title)
            .font(Typography.relative(to: HomeMetrics.projectTitleSize, weight: .semibold))
            .foregroundStyle(theme.roleColor(.text))
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private var projectHeaderPath: some View {
        Text(HomePathFormatter.segmentMiddleTruncated(state.path, maxCharacters: 64))
            .font(Typography.font(.small, design: .monospaced))
            .foregroundStyle(theme.roleColor(.textMuted))
            .lineLimit(1)
            .truncationMode(.head)
    }

    private var addProjectButton: some View {
        let chord = nextSection?.items.first { $0.itemId == "action-project_add" }?.chord ?? ""
        let hovered = hoverId == "header-project_add"

        return Button {
            sendAction?(.activateItem(id: "action-project_add"))
        } label: {
            HStack(spacing: Spacing.md) {
                Text("Add as project")
                    .font(Typography.font(.body, weight: .medium))
                    .foregroundStyle(theme.roleColor(.text))
                    .lineLimit(1)
                if !chord.isEmpty {
                    HomeShortcutLabel(chord: chord, color: theme.roleColor(.focus))
                }
            }
            .padding(.horizontal, HomeMetrics.actionPaddingH)
            .frame(height: HomeMetrics.actionHeight)
            .background(
                theme.roleColor(.focus).opacity(hovered ? HomeMetrics.badgeFillOpacity + 0.04 : HomeMetrics.focusRowFillOpacity),
                in: RoundedRectangle(cornerRadius: Radius.md)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Radius.md)
                    .stroke(theme.roleColor(.focus).opacity(HomeMetrics.focusRowBorderOpacity), lineWidth: Spacing.pixel)
            )
            .contentShape(RoundedRectangle(cornerRadius: Radius.md))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                hoverId = "header-project_add"
            } else if hoverId == "header-project_add" {
                hoverId = nil
            }
        }
        .pointingHandCursor(isEnabled: true)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var heroIconWell: some View {
        ZStack {
            RoundedRectangle(cornerRadius: Radius.md)
                .fill(theme.roleColor(.text).opacity(HomeMetrics.wellFillOpacity))
            RoundedRectangle(cornerRadius: Radius.md)
                .stroke(theme.roleColor(.border).opacity(HomeMetrics.subtleBorderOpacity), lineWidth: Spacing.pixel)
            HomeGlyph(
                kind: state.placeEnum == .folder ? .folder : .project,
                color: theme.roleColor(.textMuted),
                size: HomeMetrics.heroWellIconSize
            )
        }
        .frame(width: HomeMetrics.heroWellSize, height: HomeMetrics.heroWellSize)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var projectMetaLine: some View {
        if !state.gitBranch.isEmpty {
            HStack(spacing: Spacing.sm) {
                HomeBranchTag(branch: state.gitBranch)
                Text(state.gitChangedCount > 0 ? "· \(state.gitChangedCount) changed" : "· clean")
                    .font(Typography.font(.small).monospacedDigit())
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .lineLimit(1)
                if !state.lastCommitAge.isEmpty {
                    Text("· last commit \(state.lastCommitAge)")
                        .font(Typography.font(.small))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .lineLimit(1)
                }
            }
        } else if !state.folderNote.isEmpty {
            Text(state.folderNote)
                .font(Typography.font(.small))
                .foregroundStyle(theme.roleColor(.textMuted))
                .lineLimit(1)
                .truncationMode(.tail)
        } else if !state.status.isEmpty {
            Text(state.status)
                .font(Typography.font(.small))
                .foregroundStyle(theme.roleColor(.textMuted))
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private var reviewButton: some View {
        Button {
            sendAction?(.review)
        } label: {
            HStack(spacing: Spacing.md) {
                Text(state.reviewLabel)
                    .font(Typography.font(.body, weight: .medium))
                    .foregroundStyle(theme.roleColor(.text))
                if !state.reviewShortcut.isEmpty {
                    HomeShortcutLabel(chord: state.reviewShortcut, color: theme.roleColor(.textMuted))
                }
            }
            .padding(.horizontal, HomeMetrics.actionPaddingH)
            .frame(height: HomeMetrics.actionHeight)
            .background(theme.roleColor(.surface), in: RoundedRectangle(cornerRadius: Radius.md))
            .overlay(
                RoundedRectangle(cornerRadius: Radius.md)
                    .stroke(theme.roleColor(.border).opacity(HomeMetrics.neutralButtonBorderOpacity), lineWidth: Spacing.pixel)
            )
            .contentShape(RoundedRectangle(cornerRadius: Radius.md))
        }
        .buttonStyle(.plain)
        .pointingHandCursor(isEnabled: true)
        .fixedSize(horizontal: true, vertical: false)
        .anatomyPart("home.reviewButton", text: state.reviewLabel, font: .body)
    }

    // MARK: - Hero Composer Card (Option A + Style 3)

    private var composerSection: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            VStack(alignment: .leading, spacing: 0) {
                composerTextZone
                if !state.composerImages.isEmpty {
                    composerAttachments
                }
                composerControlBar
            }
            .background {
                HomeComposerDropRegion(state: state)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: HomeMetrics.cardRadius))
            .overlay(
                RoundedRectangle(cornerRadius: HomeMetrics.cardRadius)
                    .stroke(composerBorderColor, lineWidth: Spacing.pixel)
            )
            .overlay {
                if state.composerFocused {
                    RoundedRectangle(cornerRadius: HomeMetrics.cardRadius + HomeMetrics.leadingBarWidth)
                        .stroke(theme.roleColor(.focus).opacity(HomeMetrics.composerFocusRingOpacity), lineWidth: HomeMetrics.leadingBarWidth)
                        .allowsHitTesting(false)
                }
            }
            .anatomyPart("home.composer")

            if state.composerFocused {
                composerLegend
            }
        }
        .id("home.composerSection")
    }

    private var composerAttachments: some View {
        HomeWrapFlowLayout(horizontalSpacing: Spacing.sm, verticalSpacing: Spacing.sm) {
            ForEach(state.composerImages) { image in
                HStack(spacing: Spacing.sm) {
                    Image(systemName: "photo")
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .accessibilityHidden(true)
                    ViewThatFits(in: .horizontal) {
                        Text(image.name).fixedSize()
                        Text(image.name).truncationMode(.middle)
                    }
                    .lineLimit(1)
                    .frame(maxWidth: HomeMetrics.composerAttachmentNameWidth, alignment: .leading)
                    .foregroundStyle(theme.roleColor(.text))
                    Button {
                        sendAction?(.removeComposerImage(image.id))
                    } label: {
                        Image(systemName: "xmark")
                            .font(Typography.font(.caption, weight: .semibold))
                            .foregroundStyle(theme.roleColor(.textMuted))
                            .frame(width: HomeMetrics.sendButtonSize, height: HomeMetrics.sendButtonSize)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .pointingHandCursor(isEnabled: true)
                    .accessibilityLabel("Remove \(image.name)")
                    .help("Remove \(image.name)")
                }
                .font(Typography.font(.body))
                .padding(.leading, Spacing.sm)
                .background(theme.roleColor(.surface), in: RoundedRectangle(cornerRadius: Radius.md))
                .overlay {
                    RoundedRectangle(cornerRadius: Radius.md)
                        .strokeBorder(theme.roleColor(.border), lineWidth: Spacing.pixel)
                        .allowsHitTesting(false)
                }
                .anatomyPart("home.composerAttachment", text: image.name, font: .body)
            }
        }
        .padding(.horizontal, HomeMetrics.composerControlsPaddingH)
    }

    private var composerBorderColor: Color {
        state.composerFocused
            ? theme.roleColor(.focus).opacity(HomeMetrics.composerFocusBorderOpacity)
            : theme.roleColor(.border).opacity(HomeMetrics.composerBorderOpacity)
    }

    private var composerTextZone: some View {
        let clampedHeight = min(max(composerContentHeight, composerTextMinHeight), composerTextMaxHeight)

        return HStack(alignment: .top, spacing: HomeMetrics.rowPaddingH) {
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    composerDraftContent
                        .frame(maxWidth: .infinity, minHeight: composerTextMinHeight, alignment: .topLeading)
                        .id("composerTail")
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerContentHeight = $0 }
                }
                .scrollIndicators(.never)
                .defaultScrollAnchor(.bottom)
                .frame(height: clampedHeight, alignment: .topLeading)
                .onChange(of: state.composerText, initial: true) { _, _ in
                    proxy.scrollTo("composerTail", anchor: .bottom)
                }
                .onChange(of: composerContentHeight) { _, _ in
                    proxy.scrollTo("composerTail", anchor: .bottom)
                }
                .onChange(of: state.composerFocused) { _, focused in
                    if focused {
                        proxy.scrollTo("composerTail", anchor: .bottom)
                    }
                }
            }

            if !state.composerFocused && !state.composerFocusHint.isEmpty {
                HStack(spacing: Spacing.xs) {
                    Text(state.composerFocusHint)
                        .font(Typography.font(.small, weight: .semibold, design: .monospaced))
                        .foregroundStyle(theme.roleColor(.textMuted))
                    Text("type")
                        .font(Typography.font(.small))
                        .foregroundStyle(theme.roleColor(.textMuted))
                }
                .padding(.top, HomeMetrics.dialogStepPaddingV)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityHidden(true)
            }
        }
        .padding(.top, HomeMetrics.composerPaddingTop)
        .padding(.trailing, HomeMetrics.composerPaddingTrailing)
        .padding(.bottom, HomeMetrics.composerPaddingBottom)
        .padding(.leading, HomeMetrics.composerPaddingLeading)
        .contentShape(Rectangle())
        .onTapGesture {
            sendAction?(.focusComposer(true))
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(state.composerText.isEmpty ? state.composerPlaceholder : state.composerText)
        .accessibilityAction {
            sendAction?(.focusComposer(true))
        }
    }

    @ViewBuilder
    private var composerDraftContent: some View {
        if state.composerText.isEmpty {
            HStack(alignment: .top, spacing: Spacing.xs) {
                if state.composerFocused {
                    composerCaret
                }
                Text(state.composerPlaceholder.isEmpty ? "Ask Minga anything…" : state.composerPlaceholder)
                    .font(Typography.font(.title))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .lineSpacing(HomeMetrics.composerLineSpacing)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            HStack(alignment: .bottom, spacing: Spacing.pixel) {
                Text(state.composerText)
                    .font(Typography.font(.title))
                    .foregroundStyle(theme.roleColor(.text))
                    .lineSpacing(HomeMetrics.composerLineSpacing)
                    .fixedSize(horizontal: false, vertical: true)
                if state.composerFocused {
                    composerCaret
                }
            }
        }
    }

    private var composerCaret: some View {
        Rectangle()
            .fill(theme.roleColor(.focus))
            .frame(width: HomeMetrics.caretWidth, height: HomeMetrics.caretHeight)
            .accessibilityHidden(true)
    }

    private var composerTextMinHeight: CGFloat {
        HomeMetrics.composerMinHeight - HomeMetrics.composerPaddingTop - HomeMetrics.composerPaddingBottom
    }

    private var composerTextMaxHeight: CGFloat {
        HomeMetrics.composerMaxHeight - HomeMetrics.composerPaddingTop - HomeMetrics.composerPaddingBottom
    }

    private var composerControlBar: some View {
        HStack(alignment: .center, spacing: Spacing.md) {
            HomeWrapFlowLayout(horizontalSpacing: Spacing.sm, verticalSpacing: Spacing.xs) {
                composerTargetBadge
                composerProviderControl
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            composerSendButton
        }
        .padding(.top, HomeMetrics.composerControlsPaddingTop)
        .padding(.horizontal, HomeMetrics.composerControlsPaddingH)
        .padding(.bottom, HomeMetrics.composerControlsPaddingBottom)
    }

    private var composerTargetBadge: some View {
        let isScratch = state.composerIsScratch
        let label = state.composerTargetLabel.isEmpty ? (isScratch ? "Scratch" : state.title) : state.composerTargetLabel

        return HStack(spacing: Spacing.sm) {
            HomeGlyph(
                kind: isScratch ? .scratch : .folder,
                color: isScratch ? theme.roleColor(.textMuted) : theme.roleColor(.focus),
                size: Typography.Step.body.rawValue
            )
            Text(label)
                .font(Typography.font(.body, weight: .medium))
                .foregroundStyle(isScratch ? theme.roleColor(.text) : theme.roleColor(.focus))
                .lineLimit(1)
        }
        .padding(.horizontal, Spacing.md)
        .frame(height: HomeMetrics.targetBadgeHeight)
        .background {
            if !isScratch {
                RoundedRectangle(cornerRadius: Radius.sm)
                    .fill(theme.roleColor(.focus).opacity(HomeMetrics.dialogInfoFillOpacity))
            }
        }
        .overlay {
            if isScratch {
                RoundedRectangle(cornerRadius: Radius.sm)
                    .strokeBorder(
                        theme.roleColor(.border).opacity(HomeMetrics.dashedBorderOpacity),
                        style: StrokeStyle(lineWidth: Spacing.pixel, dash: [3, 2])
                    )
            } else {
                RoundedRectangle(cornerRadius: Radius.sm)
                    .stroke(theme.roleColor(.focus).opacity(HomeMetrics.attentionRowBorderOpacity), lineWidth: Spacing.pixel)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .anatomyPart("home.composerTarget", text: label, font: .body)
    }

    private var composerProviderControl: some View {
        Button {
            sendAction?(.pickModel)
        } label: {
            HStack(spacing: Spacing.sm) {
                switch state.providerStatusEnum {
                case .none:
                    Text("Connect provider ›")
                        .font(Typography.font(.body, weight: .medium))
                        .foregroundStyle(theme.roleColor(.text))
                case .installing:
                    StateMark(state: .working, color: theme.roleColor(.minga))
                        .frame(width: HomeMetrics.badgeMarkSize, height: HomeMetrics.badgeMarkSize)
                    Text(state.installingLabel.isEmpty ? "Installing…" : state.installingLabel)
                        .font(Typography.font(.body, weight: .medium))
                        .foregroundStyle(theme.roleColor(.textMuted))
                case .connected:
                    Circle()
                        .fill(state.modelLabel.isEmpty ? theme.roleColor(.textMuted) : theme.roleColor(.done))
                        .frame(width: HomeMetrics.statusDotSize, height: HomeMetrics.statusDotSize)
                    Text(connectedModelText)
                        .font(Typography.font(.body, weight: .medium))
                        .foregroundStyle(theme.roleColor(.textMuted))
                }
            }
            .lineLimit(1)
            .padding(.horizontal, Spacing.md)
            .frame(height: HomeMetrics.targetBadgeHeight)
            .background(
                providerButtonFill(hovered: hoverId == "composer-model"),
                in: RoundedRectangle(cornerRadius: Radius.md)
            )
            .overlay {
                if state.providerStatusEnum == .none {
                    RoundedRectangle(cornerRadius: Radius.md)
                        .stroke(theme.roleColor(.border).opacity(HomeMetrics.neutralButtonBorderOpacity), lineWidth: Spacing.pixel)
                } else if state.providerStatusEnum == .connected {
                    RoundedRectangle(cornerRadius: Radius.md)
                        .stroke(theme.roleColor(.border).opacity(HomeMetrics.subtleBorderOpacity), lineWidth: Spacing.pixel)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: Radius.md))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                hoverId = "composer-model"
            } else if hoverId == "composer-model" {
                hoverId = nil
            }
        }
        .pointingHandCursor(isEnabled: true)
        .fixedSize(horizontal: true, vertical: false)
        .anatomyPart("home.composerModel", text: providerAnatomyText, font: .body)
    }

    private func providerButtonFill(hovered: Bool) -> Color {
        if state.providerStatusEnum == .none {
            return theme.roleColor(.text).opacity(hovered ? HomeMetrics.washOpacity + 0.04 : HomeMetrics.wellFillOpacity)
        }
        if state.providerStatusEnum == .connected {
            return theme.roleColor(.text).opacity(hovered ? HomeMetrics.washOpacity : HomeMetrics.wellFillOpacity)
        }
        return hovered ? theme.roleColor(.text).opacity(HomeMetrics.washOpacity) : Color.clear
    }

    private var connectedModelText: String {
        let model = state.modelLabel.isEmpty ? "Select model" : state.modelLabel
        if state.thinkingLabel.isEmpty {
            return "\(model) ▾"
        }
        return "\(model) · \(state.thinkingLabel) ▾"
    }

    private var providerAnatomyText: String {
        switch state.providerStatusEnum {
        case .none: return "Connect provider ›"
        case .installing: return state.installingLabel.isEmpty ? "Installing…" : state.installingLabel
        case .connected: return connectedModelText
        }
    }

    private var composerSendButton: some View {
        let canSend = !state.composerImages.isEmpty || !state.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return Button {
            if canSend {
                sendAction?(.submitComposer)
            }
        } label: {
            Image(systemName: "arrow.up")
                .font(Typography.font(.body, weight: .bold))
                .foregroundStyle(canSend ? theme.roleColor(.surfaceBar) : theme.roleColor(.textMuted))
                .frame(width: HomeMetrics.sendButtonSize, height: HomeMetrics.sendButtonSize)
                .background(
                    canSend
                        ? theme.roleColor(.focus)
                        : theme.roleColor(.text).opacity(HomeMetrics.disabledSendWashOpacity),
                    in: Circle()
                )
        }
        .buttonStyle(.plain)
        .disabled(!canSend)
        .pointingHandCursor(isEnabled: canSend)
        .help(canSend ? "Send prompt (↩)" : "Type a prompt to send")
        .anatomyPart("home.composerSend")
    }

    private var composerLegend: some View {
        let target = state.composerTargetLabel.isEmpty ? "Scratch" : state.composerTargetLabel
        let listKey = state.isCUA ? "Tab / esc" : "esc"

        return HomeWrapFlowLayout(horizontalSpacing: Spacing.xl, verticalSpacing: Spacing.xs) {
            legendPair(key: "↩", verb: "send to \(target)")
            legendPair(key: "⌥↩", verb: "newline")
            legendPair(key: listKey, verb: "list")
        }
        .padding(.horizontal, Spacing.xs)
        .anatomyPart("home.composerLegend")
    }

    private func legendPair(key: String, verb: String) -> some View {
        HStack(spacing: Spacing.xs) {
            Text(key)
                .font(Typography.font(.small, weight: .semibold, design: .monospaced))
                .foregroundStyle(theme.roleColor(.text))
                .fixedSize(horizontal: true, vertical: false)
            Text(verb)
                .font(Typography.font(.small))
                .foregroundStyle(theme.roleColor(.textMuted))
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    // MARK: - Quick Actions Strip

    private func quickActionsStrip(_ section: EmptyStateSectionModel) -> some View {
        HomeWrapFlowLayout(horizontalSpacing: Spacing.md, verticalSpacing: Spacing.sm) {
            ForEach(Array(section.items.enumerated()), id: \.element.id) { index, item in
                quickActionButton(item, isPrimary: index == 0)
            }
        }
        .anatomyPart("home.quickActions")
    }

    private func quickActionButton(_ item: EmptyStateItemModel, isPrimary: Bool) -> some View {
        let hovered = hoverId == item.itemId

        return Button {
            sendAction?(.activateItem(id: item.itemId))
        } label: {
            HStack(spacing: Spacing.md) {
                HStack(spacing: Spacing.sm) {
                    if isPrimary && item.iconKindEnum == .add {
                        Text("+")
                            .font(Typography.font(.body, weight: .semibold))
                            .foregroundStyle(theme.roleColor(.focus))
                    }
                    Text(item.label)
                        .font(Typography.font(.body, weight: .medium))
                        .foregroundStyle(theme.roleColor(.text))
                        .lineLimit(1)
                }

                if !item.chord.isEmpty {
                    HomeShortcutLabel(
                        chord: item.chord,
                        color: isPrimary ? theme.roleColor(.focus) : theme.roleColor(.textMuted)
                    )
                }
            }
            .padding(.horizontal, HomeMetrics.actionPaddingH)
            .frame(height: HomeMetrics.actionHeight)
            .background(
                quickActionFill(isPrimary: isPrimary, hovered: hovered),
                in: RoundedRectangle(cornerRadius: Radius.md)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Radius.md)
                    .stroke(
                        isPrimary
                            ? theme.roleColor(.focus).opacity(HomeMetrics.focusRowBorderOpacity)
                            : theme.roleColor(.border).opacity(HomeMetrics.neutralButtonBorderOpacity),
                        lineWidth: Spacing.pixel
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: Radius.md))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                hoverId = item.itemId
            } else if hoverId == item.itemId {
                hoverId = nil
            }
        }
        .pointingHandCursor(isEnabled: true)
        .fixedSize(horizontal: true, vertical: false)
        .id(outerItemAnchor(item.itemId))
        .anatomyPart("home.quickAction", text: item.label, font: .body)
    }

    private func quickActionFill(isPrimary: Bool, hovered: Bool) -> Color {
        if isPrimary {
            return theme.roleColor(.focus).opacity(hovered ? HomeMetrics.badgeFillOpacity + 0.04 : HomeMetrics.focusRowFillOpacity)
        }
        if hovered {
            return theme.roleColor(.text).opacity(HomeMetrics.washOpacity)
        }
        return theme.roleColor(.surface)
    }

    // MARK: - Primary List Card (Recent projects / Recent files)

    private func primaryCard(_ section: EmptyStateSectionModel, stretchToFill: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            cardHeader(title: section.title, badgeText: section.items.isEmpty ? nil : "\(section.items.count)")

            if section.items.isEmpty {
                emptyCardBody(section.empty)
                    .frame(maxWidth: .infinity, maxHeight: stretchToFill ? .infinity : nil)
            } else {
                VStack(alignment: .leading, spacing: Spacing.hairline) {
                    ForEach(section.items) { item in
                        if item.kindEnum == .project {
                            projectRow(item)
                        } else {
                            fileRow(item)
                        }
                    }
                }
                .padding(HomeMetrics.cardInnerPadding)
                if stretchToFill {
                    Spacer(minLength: 0)
                }
            }
        }
        .frame(maxHeight: stretchToFill ? .infinity : nil, alignment: .topLeading)
        .background(theme.roleColor(.surface))
        .clipShape(RoundedRectangle(cornerRadius: HomeMetrics.cardRadius))
        .overlay(
            RoundedRectangle(cornerRadius: HomeMetrics.cardRadius)
                .stroke(theme.roleColor(.border).opacity(HomeMetrics.borderOpacity), lineWidth: Spacing.pixel)
        )
        .anatomyPart("home.primaryCard")
    }

    private func projectRow(_ item: EmptyStateItemModel) -> some View {
        let focused = !state.composerFocused && state.isFocused(item.itemId)
        let hovered = hoverId == item.itemId
        let attention = item.needsYouCount > 0
        let edgeColor: Color? = focused ? theme.roleColor(.focus) : (attention ? theme.roleColor(.needsYou) : nil)

        return rowSurface(item: item, activation: .activatePosition(id: item.itemId), focused: focused, hovered: hovered, edgeColor: edgeColor, attentionTint: false) {
            HStack(spacing: Spacing.lg) {
                rowIconWell(kind: .project, icon: "", color: nil)

                VStack(alignment: .leading, spacing: Spacing.hairline) {
                    HStack(spacing: Spacing.md) {
                        Text(item.label)
                            .font(Typography.font(.emphasis, weight: .semibold))
                            .foregroundStyle(theme.roleColor(.text))
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if !item.branch.isEmpty {
                            HStack(spacing: Spacing.sm) {
                                HomeBranchTag(branch: item.branch)
                                if item.changedCount > 0 {
                                    Text("· \(item.changedCount) changed")
                                        .font(Typography.font(.small).monospacedDigit())
                                        .foregroundStyle(theme.roleColor(.textMuted))
                                        .lineLimit(1)
                                }
                            }
                        }

                        if item.itemFlags.contains(.unsavedRecovery) {
                            statusCapsule(text: "unsaved recovery", color: theme.roleColor(.warning), state: nil)
                        }
                    }

                    HStack(spacing: Spacing.sm) {
                        Text(HomePathFormatter.segmentMiddleTruncated(item.detail, maxCharacters: 48))
                            .font(Typography.font(.small, design: .monospaced))
                            .foregroundStyle(theme.roleColor(.textMuted))
                            .lineLimit(1)
                            .truncationMode(.head)

                        if item.openFilesCount > 0 {
                            Text("· \(item.openFilesCount) open")
                                .font(Typography.font(.small))
                                .foregroundStyle(theme.roleColor(.textMuted))
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: Spacing.md) {
                    if item.needsYouCount > 0 {
                        statusCapsule(
                            text: "\(item.needsYouCount) \(SpineState.needsYou.word.lowercased())",
                            color: theme.roleColor(.needsYou),
                            state: .needsYou
                        )
                    }

                    if item.workingCount > 0 {
                        statusCapsule(
                            text: "\(item.workingCount) \(SpineState.working.word.lowercased())",
                            color: theme.roleColor(.minga),
                            state: .working
                        )
                    }

                    let recency = item.recencyLabel.isEmpty ? item.meta : item.recencyLabel
                    if !recency.isEmpty && !recency.contains("·") {
                        Text(recency)
                            .font(Typography.font(.small).monospacedDigit())
                            .foregroundStyle(theme.roleColor(.textMuted))
                    }

                    if !item.jumpKey.isEmpty {
                        Text(item.jumpKey)
                            .font(Typography.font(.small, weight: .semibold, design: .monospaced))
                            .foregroundStyle(focused ? theme.roleColor(.focus) : theme.roleColor(.textMuted))
                            .frame(width: HomeMetrics.jumpKeyWidth, alignment: .trailing)
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .id(outerItemAnchor(item.itemId))
        .anatomyPart("home.primaryRow", text: item.label, font: .emphasis)
    }

    private func fileRow(_ item: EmptyStateItemModel) -> some View {
        let focused = !state.composerFocused && state.isFocused(item.itemId)
        let hovered = hoverId == item.itemId
        let displayName = item.filename.isEmpty ? item.label : item.filename
        let displayDir = item.dirPath.isEmpty ? item.detail : item.dirPath
        let recency = item.recencyLabel.isEmpty ? item.meta : item.recencyLabel

        return rowSurface(item: item, activation: .activatePosition(id: item.itemId), focused: focused, hovered: hovered, edgeColor: focused ? theme.roleColor(.focus) : nil, attentionTint: false) {
            HStack(spacing: Spacing.lg) {
                rowIconWell(kind: .file, icon: item.icon, color: nil)

                VStack(alignment: .leading, spacing: Spacing.hairline) {
                    HStack(spacing: Spacing.sm) {
                        Text(displayName)
                            .font(Typography.font(.emphasis, weight: .semibold))
                            .foregroundStyle(theme.roleColor(.text))
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if item.itemFlags.contains(.pinned) {
                            Image(systemName: "star.fill")
                                .font(Typography.font(.caption))
                                .foregroundStyle(theme.roleColor(.textMuted))
                                .fixedSize(horizontal: true, vertical: false)
                        }

                        if item.itemFlags.contains(.mingaEdit) {
                            statusCapsule(text: "Minga edit", color: theme.roleColor(.minga), state: nil)
                        }

                        if item.errorCount > 0 {
                            HStack(spacing: Spacing.xs) {
                                StateMark(state: .failed, color: theme.roleColor(.failure))
                                    .frame(width: HomeMetrics.badgeMarkSize, height: HomeMetrics.badgeMarkSize)
                                Text("\(item.errorCount)")
                                    .font(Typography.font(.small, weight: .medium).monospacedDigit())
                                    .foregroundStyle(theme.roleColor(.failure))
                            }
                            .fixedSize(horizontal: true, vertical: false)
                        }
                    }

                    if !displayDir.isEmpty {
                        Text(HomePathFormatter.segmentMiddleTruncated(displayDir, maxCharacters: 48))
                            .font(Typography.font(.small, design: .monospaced))
                            .foregroundStyle(theme.roleColor(.textMuted))
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: Spacing.md) {
                    if !item.gitStatus.isEmpty {
                        Text(item.gitStatus)
                            .font(Typography.font(.small, weight: .medium, design: .monospaced))
                            .foregroundStyle(theme.roleColor(.warning))
                    }

                    if !item.lineHint.isEmpty {
                        Text(item.lineHint)
                            .font(Typography.font(.small, design: .monospaced))
                            .foregroundStyle(theme.roleColor(.textMuted))
                    }

                    if !recency.isEmpty {
                        Text(recency)
                            .font(Typography.font(.small).monospacedDigit())
                            .foregroundStyle(theme.roleColor(.textMuted))
                    }

                    if !item.jumpKey.isEmpty {
                        Text(item.jumpKey)
                            .font(Typography.font(.small, weight: .semibold, design: .monospaced))
                            .foregroundStyle(focused ? theme.roleColor(.focus) : theme.roleColor(.textMuted))
                            .frame(width: HomeMetrics.jumpKeyWidth, alignment: .trailing)
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .id(outerItemAnchor(item.itemId))
        .anatomyPart("home.primaryRow", text: displayName, font: .emphasis)
    }

    // MARK: - Recent Chats Card (Right Column)

    private func chatsCard(_ section: EmptyStateSectionModel, stretchToFill: Bool) -> some View {
        let allSessionsItem = section.items.first { $0.isAllSessionsAction }
        let chatRows = section.items.filter { !$0.isAllSessionsAction }
        let activeRows = chatRows.filter { $0.groupEnum == .active }
        let earlierRows = chatRows.filter { $0.groupEnum != .active }
        let activeBadge = section.activeCount > 0 ? "\(section.activeCount) active" : nil

        return VStack(alignment: .leading, spacing: 0) {
            cardHeader(title: section.title, badgeText: activeBadge)
                .anatomyPart("home.chatsHeader", text: section.title, font: .body)

            if chatRows.isEmpty {
                emptyCardBody(section.empty)
                    .frame(maxWidth: .infinity, maxHeight: stretchToFill ? .infinity : nil)
            } else {
                chatsScroll(
                    chatRows: chatRows,
                    activeRows: activeRows,
                    earlierRows: earlierRows,
                    allSessionsItem: allSessionsItem,
                    stretchToFill: stretchToFill
                )
            }

            if let allSessionsItem {
                chatsFooter(allSessionsItem)
            }
        }
        .frame(minHeight: stretchToFill ? HomeMetrics.chatsMinHeight : 0, maxHeight: stretchToFill ? .infinity : nil, alignment: .topLeading)
        .background(theme.roleColor(.surface))
        .clipShape(RoundedRectangle(cornerRadius: HomeMetrics.cardRadius))
        .overlay(
            RoundedRectangle(cornerRadius: HomeMetrics.cardRadius)
                .stroke(theme.roleColor(.border).opacity(HomeMetrics.borderOpacity), lineWidth: Spacing.pixel)
        )
        .id("home.chatsCard")
        .anatomyPart("home.chatsCard")
    }

    private func chatsScroll(
        chatRows: [EmptyStateItemModel],
        activeRows: [EmptyStateItemModel],
        earlierRows: [EmptyStateItemModel],
        allSessionsItem: EmptyStateItemModel?,
        stretchToFill: Bool
    ) -> some View {
        let maxStackedScrollHeight = max(
            0,
            HomeMetrics.chatsMinHeight
                - HomeMetrics.cardHeaderHeight
                - (allSessionsItem == nil ? 0 : HomeMetrics.cardFooterHeight)
        )
        let stackedHeight: CGFloat? = stretchToFill
            ? nil
            : (chatsContentHeight > 0 ? min(chatsContentHeight, maxStackedScrollHeight) : maxStackedScrollHeight)

        return ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: Spacing.hairline) {
                    if !activeRows.isEmpty {
                        chatGroupHeader(title: "Active", count: activeRows.count, first: true)
                        ForEach(activeRows) { item in
                            chatRow(item)
                                .id(item.itemId)
                        }
                    }

                    if !earlierRows.isEmpty {
                        chatGroupHeader(title: "Earlier", count: earlierRows.count, first: activeRows.isEmpty)
                        ForEach(earlierRows) { item in
                            chatRow(item)
                                .id(item.itemId)
                        }
                    }
                }
                .padding(HomeMetrics.cardInnerPadding)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { chatsContentHeight = $0 }
            }
            .scrollIndicators(.automatic)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .frame(height: stackedHeight, alignment: .topLeading)
            .frame(maxHeight: stretchToFill ? .infinity : nil, alignment: .topLeading)
            .onChange(of: state.focusedId, initial: true) { _, newFocusedId in
                guard !state.composerFocused,
                      !newFocusedId.isEmpty,
                      chatRows.contains(where: { $0.itemId == newFocusedId }) else { return }
                proxy.scrollTo(newFocusedId)
            }
            .onChange(of: state.composerFocused) { _, focused in
                guard !focused,
                      !state.focusedId.isEmpty,
                      chatRows.contains(where: { $0.itemId == state.focusedId }) else { return }
                proxy.scrollTo(state.focusedId)
            }
        }
    }

    private func chatGroupHeader(title: String, count: Int, first: Bool) -> some View {
        HStack {
            Text(title.uppercased())
                .font(Typography.font(.small, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(theme.roleColor(.textMuted))
            Spacer(minLength: 0)
            Text("\(count)")
                .font(Typography.font(.small).monospacedDigit())
                .foregroundStyle(theme.roleColor(.textMuted))
        }
        .padding(.top, first ? Spacing.xs : HomeMetrics.rowPaddingH)
        .padding(.horizontal, Spacing.md)
        .padding(.bottom, Spacing.hairline)
    }

    private func chatRow(_ item: EmptyStateItemModel) -> some View {
        let focused = !state.composerFocused && state.isFocused(item.itemId)
        let hovered = hoverId == item.itemId
        let liveState = item.resolvedState
        let isNeedsYou = liveState == .needsYou
        let edgeColor: Color? = focused ? theme.roleColor(.focus) : (isNeedsYou ? theme.roleColor(.needsYou) : nil)
        let snippetText = item.snippet.isEmpty ? item.detail : item.snippet
        let recencyText = item.recencyLabel.isEmpty ? (item.snippet.isEmpty ? "" : item.meta) : item.recencyLabel

        return rowSurface(
            item: item,
            activation: .activateItem(id: item.itemId),
            focused: focused,
            hovered: hovered,
            edgeColor: edgeColor,
            attentionTint: isNeedsYou && !focused
        ) {
            VStack(alignment: .leading, spacing: Spacing.hairline + Spacing.pixel) {
                HStack(alignment: .top, spacing: Spacing.md) {
                    chatMark(liveState)
                        .padding(.top, Spacing.hairline)

                    Text(item.label)
                        .font(Typography.font(.emphasis, weight: .medium))
                        .foregroundStyle(theme.roleColor(.text))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if !recencyText.isEmpty {
                        Text(recencyText)
                            .font(Typography.font(.small).monospacedDigit())
                            .foregroundStyle(theme.roleColor(.textMuted))
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }

                if !snippetText.isEmpty {
                    Text(snippetText)
                        .font(Typography.font(.body))
                        .foregroundStyle(isNeedsYou ? theme.roleColor(.needsYou) : theme.roleColor(.textMuted))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.leading, HomeMetrics.chatBodyIndent)
                }

                if liveState != nil || !item.targetLabel.isEmpty {
                    HomeWrapFlowLayout(horizontalSpacing: Spacing.sm, verticalSpacing: Spacing.xs) {
                        if let liveState {
                            chatStateBadge(item: item, state: liveState)
                        }
                        if !item.targetLabel.isEmpty {
                            chatTargetTag(label: item.targetLabel, isScratch: item.itemFlags.contains(.isScratch))
                        }
                    }
                    .padding(.leading, HomeMetrics.chatBodyIndent)
                    .padding(.top, Spacing.hairline)
                }
            }
        }
        .anatomyPart("home.chatRow", text: item.label, font: .emphasis)
    }

    @ViewBuilder
    private func chatMark(_ state: SpineState?) -> some View {
        if let state {
            StateMark(state: state, color: theme.stateColor(state))
                .frame(width: HomeMetrics.rowMarkSize, height: HomeMetrics.rowMarkSize)
        } else {
            Image(systemName: "bubble.left")
                .font(Typography.font(.body))
                .foregroundStyle(theme.roleColor(.textMuted))
                .frame(width: HomeMetrics.rowMarkSize, height: HomeMetrics.rowMarkSize)
        }
    }

    private func chatStateBadge(item: EmptyStateItemModel, state: SpineState) -> some View {
        let label: String = {
            if state == .done && !item.meta.isEmpty {
                return item.meta
            }
            return state.word
        }()
        return statusCapsule(text: label, color: theme.stateColor(state), state: state)
    }

    private func chatTargetTag(label: String, isScratch: Bool) -> some View {
        Text(label)
            .font(isScratch ? Typography.font(.small) : Typography.font(.small, design: .monospaced))
            .foregroundStyle(theme.roleColor(.textMuted))
            .lineLimit(1)
            .padding(.horizontal, HomeMetrics.tagPaddingH)
            .frame(height: HomeMetrics.badgeHeight)
            .background {
                if !isScratch {
                    RoundedRectangle(cornerRadius: Radius.sm)
                        .fill(theme.roleColor(.text).opacity(HomeMetrics.tagFillOpacity))
                }
            }
            .overlay {
                if isScratch {
                    RoundedRectangle(cornerRadius: Radius.sm)
                        .strokeBorder(
                            theme.roleColor(.border).opacity(HomeMetrics.dashedBorderOpacity),
                            style: StrokeStyle(lineWidth: Spacing.pixel, dash: [3, 2])
                        )
                } else {
                    RoundedRectangle(cornerRadius: Radius.sm)
                        .stroke(theme.roleColor(.border).opacity(HomeMetrics.tagBorderOpacity), lineWidth: Spacing.pixel)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
    }

    private func chatsFooter(_ item: EmptyStateItemModel) -> some View {
        let focused = !state.composerFocused && state.isFocused(item.itemId)
        let hovered = hoverId == item.itemId
        let fill: Color = {
            if focused { return theme.roleColor(.focus).opacity(HomeMetrics.focusRowFillOpacity) }
            if hovered { return theme.roleColor(.text).opacity(HomeMetrics.washOpacity) }
            return Color.clear
        }()

        return HStack {
            Button {
                sendAction?(.activateItem(id: item.itemId))
            } label: {
                HStack(spacing: Spacing.md) {
                    Text(item.label)
                        .font(Typography.font(.body, weight: .medium))
                        .foregroundStyle(focused ? theme.roleColor(.text) : theme.roleColor(.textMuted))
                    Spacer(minLength: Spacing.md)
                    if !item.chord.isEmpty {
                        HomeShortcutLabel(
                            chord: item.chord,
                            color: focused ? theme.roleColor(.focus) : theme.roleColor(.textMuted)
                        )
                    }
                }
                .padding(.horizontal, Spacing.md)
                .frame(maxWidth: .infinity)
                .frame(height: HomeMetrics.targetBadgeHeight)
                .background(fill, in: RoundedRectangle(cornerRadius: Radius.md))
                .overlay {
                    if focused {
                        RoundedRectangle(cornerRadius: Radius.md)
                            .stroke(theme.roleColor(.focus).opacity(HomeMetrics.focusRowBorderOpacity), lineWidth: Spacing.pixel)
                    }
                }
                .overlay(alignment: .leading) {
                    if focused {
                        Rectangle()
                            .fill(theme.roleColor(.focus))
                            .frame(width: HomeMetrics.leadingBarWidth)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: Radius.md))
                .contentShape(RoundedRectangle(cornerRadius: Radius.md))
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                if hovering {
                    hoverId = item.itemId
                } else if hoverId == item.itemId {
                    hoverId = nil
                }
            }
            .pointingHandCursor(isEnabled: true)
            .accessibilityAddTraits(focused ? .isSelected : [])
            .anatomyPart("home.allSessions", text: item.label, font: .body)
        }
        .padding(.horizontal, HomeMetrics.cardFooterPaddingH)
        .frame(height: HomeMetrics.cardFooterHeight)
        .background(theme.roleColor(.surfaceBar))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(theme.roleColor(.border).opacity(HomeMetrics.subtleBorderOpacity))
                .frame(height: Spacing.pixel)
        }
        .id(outerItemAnchor(item.itemId))
        .anatomyPart("home.chatsFooter")
    }

    // MARK: - Shared Card & Row Primitives

    private func cardHeader(title: String, badgeText: String?) -> some View {
        HStack(spacing: Spacing.md) {
            Text(title)
                .font(Typography.font(.body, weight: .semibold))
                .foregroundStyle(theme.roleColor(.text))
                .lineLimit(1)
            Spacer(minLength: Spacing.md)
            if let badgeText {
                Text(badgeText)
                    .font(Typography.font(.small).monospacedDigit())
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .padding(.horizontal, HomeMetrics.badgePaddingH)
                    .frame(height: HomeMetrics.badgeHeight)
                    .background(theme.roleColor(.text).opacity(HomeMetrics.washOpacity), in: Capsule())
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, HomeMetrics.cardHeaderPaddingH)
        .frame(height: HomeMetrics.cardHeaderHeight)
        .background(theme.roleColor(.surfaceBar))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(theme.roleColor(.border).opacity(HomeMetrics.subtleBorderOpacity))
                .frame(height: Spacing.pixel)
        }
    }

    private func emptyCardBody(_ text: String) -> some View {
        Text(text)
            .font(Typography.font(.body))
            .foregroundStyle(theme.roleColor(.textMuted))
            .multilineTextAlignment(.center)
            .padding(.horizontal, Spacing.panel)
            .padding(.vertical, Spacing.section)
            .frame(maxWidth: .infinity, alignment: .center)
    }

    private func rowIconWell(kind: HomeGlyph.GlyphKind, icon: String, color: Color?) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: Radius.md)
                .fill(theme.roleColor(.text).opacity(HomeMetrics.wellFillOpacity))
            RoundedRectangle(cornerRadius: Radius.md)
                .stroke(theme.roleColor(.border).opacity(HomeMetrics.subtleBorderOpacity), lineWidth: Spacing.pixel)
            if !icon.isEmpty {
                Text(icon)
                    .font(.custom(nerdFont, size: HomeMetrics.wellIconSize))
                    .foregroundStyle(color ?? theme.roleColor(.textMuted))
            } else {
                HomeGlyph(kind: kind, color: color ?? theme.roleColor(.textMuted), size: HomeMetrics.wellIconSize)
            }
        }
        .frame(width: HomeMetrics.rowWellSize, height: HomeMetrics.rowWellSize)
        .accessibilityHidden(true)
    }

    private func statusCapsule(text: String, color: Color, state: SpineState?) -> some View {
        HStack(spacing: Spacing.xs + Spacing.pixel) {
            if let state {
                StateMark(state: state, color: color)
                    .frame(width: HomeMetrics.badgeMarkSize, height: HomeMetrics.badgeMarkSize)
            }
            Text(text)
                .font(Typography.font(.small, weight: .medium))
                .foregroundStyle(color)
                .lineLimit(1)
        }
        .padding(.horizontal, HomeMetrics.badgePaddingH)
        .frame(height: HomeMetrics.badgeHeight)
        .background(color.opacity(HomeMetrics.badgeFillOpacity), in: Capsule())
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private func rowSurface<Content: View>(
        item: EmptyStateItemModel,
        activation: Action,
        focused: Bool,
        hovered: Bool,
        edgeColor: Color?,
        attentionTint: Bool,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let fill: Color = {
            if focused { return theme.roleColor(.focus).opacity(HomeMetrics.focusRowFillOpacity) }
            if attentionTint { return theme.roleColor(.needsYou).opacity(HomeMetrics.attentionRowFillOpacity) }
            if hovered { return theme.roleColor(.text).opacity(HomeMetrics.washOpacity) }
            return Color.clear
        }()

        content()
            .padding(.horizontal, HomeMetrics.rowPaddingH)
            .padding(.vertical, HomeMetrics.rowPaddingV)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(fill, in: RoundedRectangle(cornerRadius: Radius.lg))
            .overlay {
                if attentionTint {
                    RoundedRectangle(cornerRadius: Radius.lg)
                        .stroke(theme.roleColor(.needsYou).opacity(HomeMetrics.attentionRowBorderOpacity), lineWidth: Spacing.pixel)
                }
            }
            .overlay(alignment: .leading) {
                if let edgeColor {
                    Rectangle()
                        .fill(edgeColor)
                        .frame(width: HomeMetrics.leadingBarWidth)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: Radius.lg))
            .contentShape(RoundedRectangle(cornerRadius: Radius.lg))
            .onHover { hovering in
                if hovering {
                    hoverId = item.itemId
                } else if hoverId == item.itemId {
                    hoverId = nil
                }
            }
            .pointingHandCursor(isEnabled: true)
            .onTapGesture {
                sendAction?(activation)
            }
            .overlay {
                SecondaryClick {
                    sendAction?(.openActMenu(id: item.itemId))
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAddTraits(focused ? .isSelected : [])
            .accessibilityAction {
                sendAction?(activation)
            }
            .accessibilityAction(named: "Show actions") {
                sendAction?(.openActMenu(id: item.itemId))
            }
    }
}

/// Publishes the clipped native bounds without registering a second AppKit drag destination.
private struct HomeComposerDropRegion: NSViewRepresentable {
    let state: EmptyStateState

    func makeNSView(context: Context) -> NSView {
        let view = RegionView()
        state.registerComposerDropView(view)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        state.registerComposerDropView(view)
    }

    private final class RegionView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

// MARK: - Shared Home Helpers

/// Truncates paths on `/` segment boundaries so `/<basename>` stays intact instead of slicing mid-character.
enum HomePathFormatter {
    static func segmentMiddleTruncated(_ path: String, maxCharacters: Int = 56) -> String {
        guard path.count > maxCharacters else { return path }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 4 else { return path }
        let isAbsolute = parts[0].isEmpty
        let leading = isAbsolute ? "/\(parts[1])" : parts[0]
        let firstTailIndex = isAbsolute ? 2 : 1
        let trailing = parts.last ?? ""
        if trailing.isEmpty || firstTailIndex >= parts.count - 1 {
            return path
        }
        var keptStart = parts.count - 1
        var keptTail = trailing
        for idx in stride(from: parts.count - 2, through: firstTailIndex, by: -1) {
            let candidate = "\(parts[idx])/\(keptTail)"
            if leading.count + 3 + candidate.count <= maxCharacters {
                keptTail = candidate
                keptStart = idx
            } else {
                break
            }
        }
        if keptStart == firstTailIndex {
            return path
        }
        return "\(leading)/…/\(keptTail)"
    }
}

/// Renders shortcuts obeying the inline key glyph rule: macOS modifier clusters use proportional
/// system text with `2 pt` between glyphs (`⇧ ⌘ N`), and leader chords use semibold monospaced text.
struct HomeShortcutLabel: View {
    let chord: String
    let color: Color
    var uniformWeight: Font.Weight?

    private static let modifierGlyphs: Set<Character> = ["⇧", "⌘", "⌥", "⌃", "↩"]

    var body: some View {
        if usesModifierCluster {
            HStack(spacing: HomeMetrics.modifierGap) {
                ForEach(Array(chord.enumerated()), id: \.offset) { _, ch in
                    Text(String(ch))
                        .font(Typography.font(.small, weight: uniformWeight ?? .medium))
                        .foregroundStyle(color)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        } else {
            Text(chord)
                .font(Typography.font(.small, weight: uniformWeight ?? .semibold, design: .monospaced))
                .foregroundStyle(color)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var usesModifierCluster: Bool {
        !chord.contains(" ") && chord.contains(where: { Self.modifierGlyphs.contains($0) })
    }
}

/// Compact technical branch tag (`Radius.sm`, monochrome branch glyph + clean branch name).
private struct HomeBranchTag: View {
    let branch: String

    @Environment(\.themeColors) private var theme

    var body: some View {
        HStack(spacing: Spacing.xs) {
            HomeGlyph(kind: .git, color: theme.roleColor(.textMuted), size: HomeMetrics.badgeMarkSize)
            Text(branch)
                .font(Typography.font(.small, design: .monospaced))
                .foregroundStyle(theme.roleColor(.textMuted))
                .lineLimit(1)
        }
        .padding(.horizontal, HomeMetrics.tagPaddingH)
        .frame(height: HomeMetrics.badgeHeight)
        .background(theme.roleColor(.text).opacity(HomeMetrics.tagFillOpacity), in: RoundedRectangle(cornerRadius: Radius.sm))
        .fixedSize(horizontal: true, vertical: false)
    }
}

/// Monochrome vector glyphs matched to `Chrome_Home.dc.html`.
private struct HomeGlyph: View {
    enum GlyphKind {
        case project
        case folder
        case file
        case scratch
        case git
    }

    let kind: GlyphKind
    let color: Color
    let size: CGFloat

    init(kind: GlyphKind, color: Color, size: CGFloat) {
        self.kind = kind
        self.color = color
        self.size = size
    }

    var body: some View {
        switch kind {
        case .project:
            Image(systemName: "flame")
                .font(Typography.relative(to: size, weight: .regular))
                .foregroundStyle(color)
        case .folder:
            Image(systemName: "folder")
                .font(Typography.relative(to: size, weight: .regular))
                .foregroundStyle(color)
        case .file:
            Image(systemName: "doc.text")
                .font(Typography.relative(to: size, weight: .regular))
                .foregroundStyle(color)
        case .scratch:
            Image(systemName: "note.text")
                .font(Typography.relative(to: size, weight: .regular))
                .foregroundStyle(color)
        case .git:
            Image(systemName: "arrow.triangle.branch")
                .font(Typography.relative(to: size, weight: .regular))
                .foregroundStyle(color)
        }
    }
}

/// Two-column 7:5 layout that gives the right-hand `Recent chats` card a finite height matching `max(chatsMinHeight, leftColumnHeight)`.
private struct HomeColumnsLayout: Layout {
    let leftWidth: CGFloat
    let rightWidth: CGFloat
    let columnGap: CGFloat
    let chatsMinHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let left = subviews.first else { return .zero }
        let leftSize = left.sizeThatFits(ProposedViewSize(width: leftWidth, height: nil))
        guard subviews.count > 1 else {
            return CGSize(width: leftWidth, height: leftSize.height)
        }
        let rowHeight = max(chatsMinHeight, leftSize.height)
        _ = subviews[1].sizeThatFits(ProposedViewSize(width: rightWidth, height: rowHeight))
        return CGSize(width: leftWidth + columnGap + rightWidth, height: rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let left = subviews.first else { return }
        let leftSize = left.sizeThatFits(ProposedViewSize(width: leftWidth, height: nil))
        let rowHeight = max(chatsMinHeight, leftSize.height)
        left.place(
            at: CGPoint(x: bounds.minX, y: bounds.minY),
            proposal: ProposedViewSize(width: leftWidth, height: rowHeight)
        )
        if subviews.count > 1 {
            subviews[1].place(
                at: CGPoint(x: bounds.minX + leftWidth + columnGap, y: bounds.minY),
                proposal: ProposedViewSize(width: rightWidth, height: rowHeight)
            )
        }
    }
}

/// Wrapping horizontal flow layout used by the quick-action strip, composer controls, badges, and modal steps.
struct HomeWrapFlowLayout: Layout {
    let horizontalSpacing: CGFloat
    let verticalSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = computeRows(maxWidth: proposal.width ?? .infinity, subviews: subviews)
        let height = rows.reduce(CGFloat(0)) { $0 + $1.height } + CGFloat(max(0, rows.count - 1)) * verticalSpacing
        let width = rows.map(\.width).max() ?? 0
        return CGSize(width: min(width, proposal.width ?? width), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = computeRows(maxWidth: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in rows {
            var x = bounds.minX
            for item in row.items {
                item.subview.place(
                    at: CGPoint(x: x, y: y + (row.height - item.size.height) / 2),
                    proposal: ProposedViewSize(item.size)
                )
                x += item.size.width + horizontalSpacing
            }
            y += row.height + verticalSpacing
        }
    }

    private struct RowItem {
        let subview: LayoutSubview
        let size: CGSize
    }

    private struct Row {
        var items: [RowItem] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func computeRows(maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        let limit = maxWidth.isFinite && maxWidth > 0 ? maxWidth : .infinity

        for subview in subviews {
            let natural = subview.sizeThatFits(.unspecified)
            let size: CGSize
            if limit.isFinite && natural.width > limit {
                size = subview.sizeThatFits(ProposedViewSize(width: limit, height: nil))
            } else {
                size = natural
            }
            let needed = current.items.isEmpty ? size.width : current.width + horizontalSpacing + size.width
            if !current.items.isEmpty && needed > limit {
                rows.append(current)
                current = Row()
            }
            current.width = current.items.isEmpty ? size.width : current.width + horizontalSpacing + size.width
            current.height = max(current.height, size.height)
            current.items.append(RowItem(subview: subview, size: size))
        }
        if !current.items.isEmpty {
            rows.append(current)
        }
        return rows
    }
}
