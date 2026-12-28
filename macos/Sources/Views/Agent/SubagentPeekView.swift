import AppKit
import CoreText
import MingaProtocol
import SwiftUI

/// The peek overlay and its child's transcript, both from the shared Rust core's committed frame: the metadata from its chrome snapshot and the transcript from its conversation snapshot, published by the same frame.
@Observable
public final class SubagentPeekState {
    public private(set) var metadata: Wire.SubagentPeek = .empty
    private(set) var stepsByEntryID: [Int: Wire.SubagentPeek.Step] = [:]
    public let transcript = AgentChatState()
    // A weak attachment to the mounted result reader, never child/session state.
    let resultScrollAttachment = AgentHelpScrollAttachment()
    public private(set) var selectedStep: String?
    @ObservationIgnored private var visibleEntries: Set<UInt32> = []

    public init() {}

    /// Publishes the peek a frame sent; the frame publishes the child's transcript on `transcript`.
    public func publish(metadata next: Wire.SubagentPeek) {
        guard next != metadata else { return }
        if metadata.parentWindowID != next.parentWindowID { visibleEntries.removeAll() }
        if metadata.steps != next.steps || metadata.parentWindowID != next.parentWindowID {
            stepsByEntryID.removeAll(keepingCapacity: true)
            for step in next.steps { stepsByEntryID[Int(step.entryID)] = step }
            if !next.steps.contains(where: { $0.token == selectedStep }) { selectedStep = nil }
        }
        metadata = next
    }

    /// Closes the peek and empties its child transcript for a replacement BEAM connection, which knows nothing of the old one's children. The core's fresh session holds no peek, so no frame on the new connection would otherwise publish one.
    public func resetProtocolConnection() {
        publish(metadata: .empty)
        selectedStep = nil
        transcript.hide()
    }

    /// Previews page navigation in the mounted Result while the editor forwards the key to the BEAM.
    public func previewResultNavigation(_ event: NSEvent, in window: NSWindow?) {
        guard let pane = metadata.pane, pane.focused, !pane.editing, pane.hasResult,
              event.keyCode == 116 || event.keyCode == 121 else { return }
        resultScrollAttachment.previewNavigation(event, in: window)
    }

    func setVisible(_ entryID: UInt32, _ visible: Bool) {
        if visible {
            visibleEntries.insert(entryID)
        } else {
            visibleEntries.remove(entryID)
        }
    }

    public var visibleSelectedStep: String? {
        guard let selectedStep,
              metadata.steps.contains(where: { $0.token == selectedStep && visibleEntries.contains($0.entryID) }) else { return nil }
        return selectedStep
    }

    public func selectNextVisibleStep() -> Bool {
        var first: String?
        var passedSelection = visibleSelectedStep == nil
        for step in metadata.steps where !step.token.isEmpty && visibleEntries.contains(step.entryID) {
            if first == nil { first = step.token }
            if passedSelection {
                selectedStep = step.token
                return true
            }
            passedSelection = step.token == selectedStep
        }
        selectedStep = first
        return first != nil
    }
}

struct SubagentActivityRow: View {
    let role: String
    let summary: String
    let report: String
    let selected: Bool
    let activate: (() -> Void)?
    @Environment(\.themeColors) private var theme
    @State private var hovered = false

    private var label: String { [role, summary, report].filter { !$0.isEmpty }.joined(separator: ", ") }

    var body: some View {
        Group {
            if let activate {
                Button(action: activate) { content }
                    .buttonStyle(.plain)
                    .focusable()
                    .onKeyPress(.return) { activate(); return .handled }
                    .onHover { hovered = $0 }
                    .pointingHandCursor()
                    .help("Inspect: \(label) (↩)")
                    .accessibilityHint("Opens the subagent peek")
                    .accessibilityAddTraits(selected ? .isSelected : [])
            } else {
                content.accessibilityElement(children: .ignore)
            }
        }
        .accessibilityLabel(label)
    }

    private var content: some View {
        let parts = report.components(separatedBy: " · ")
        let state = SpineState.allCases.first { $0.word == parts.first }
        let details = state == nil ? [report] : Array(parts.dropFirst())
        let failedSuffix = " " + SpineState.failed.word.lowercased()
        let stoppedSuffix = " " + SpineState.stopped.word.lowercased()
        let exceptions = details.filter { $0.hasSuffix(failedSuffix) || $0.hasSuffix(stoppedSuffix) }.joined(separator: " · ")
        let progress = details.first { $0.hasSuffix(" reports in") } ?? ""
        let shape = RoundedRectangle(cornerRadius: Radius.md)

        return VStack(alignment: .trailing, spacing: Spacing.hairline) {
            HStack(spacing: Spacing.sm) {
                if !role.isEmpty {
                    Text(role)
                        .font(Typography.font(.small, weight: .semibold))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .fixedSize()
                        .anatomyPart("subagentActivity.role", text: role, font: .small)
                }
                Text(summary)
                    .font(Typography.font(.body, weight: .medium))
                    .foregroundStyle(theme.agentTextFg)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .anatomyPart("subagentActivity.summary", text: summary, font: .body)
                if !progress.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        Text(progress)
                            .font(Typography.font(.small))
                            .foregroundStyle(theme.roleColor(.textMuted))
                            .fixedSize()
                        Color.clear.frame(width: 0, height: 0)
                    }
                }
                if let state {
                    HStack(spacing: Spacing.xs) {
                        StateMark(state: state)
                            .frame(width: AgentToolCallCard.markSize, height: AgentToolCallCard.markSize)
                        Text(state.word)
                            .font(Typography.font(.small, weight: .semibold))
                            .foregroundStyle(theme.agentTextFg)
                            .anatomyPart("subagentActivity.state", text: state.word, font: .small)
                    }
                    .fixedSize()
                }
                if activate != nil {
                    Image(systemName: "chevron.right")
                        .font(Typography.font(.symbol, weight: .semibold))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: ConversationMetrics.toolStepMinHeight)

            if !exceptions.isEmpty {
                Text(exceptions)
                    .font(Typography.font(.small))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .padding(.bottom, Spacing.xs)
                    .anatomyPart("subagentActivity.exceptions", text: exceptions, font: .small)
            }
        }
        .padding(.horizontal, Spacing.sm)
        .background {
            if selected {
                shape.fill(theme.roleColor(.focus).opacity(ConversationMetrics.focusWashOpacity))
                shape.strokeBorder(theme.roleColor(.focus).opacity(ConversationMetrics.focusBorderOpacity), lineWidth: Spacing.pixel)
            } else if hovered {
                shape.fill(theme.roleColor(.surfaceRaised))
            }
        }
        .contentShape(shape)
        .anatomyPart("subagentActivity.row")
    }
}

struct SubagentPeekView: View {
    let pane: Wire.SubagentPeek.Pane
    let transcript: AgentChatState
    let sendAction: ViewActionHandler<AgentChatView.Action>?
    var resultScrollAttachment: AgentHelpScrollAttachment? = nil
    @Environment(\.themeColors) private var theme
    @State private var draftScrollerStyle = NSScroller.preferredScrollerStyle

    static let draftFont = NSFont.monospacedSystemFont(ofSize: Typography.Step.emphasis.rawValue, weight: .regular)
    private static let draftLineHeight = ceil(NSLayoutManager().defaultLineHeight(for: draftFont))

    static func draftViewportMinimumHeight(scrollerStyle: NSScroller.Style) -> CGFloat {
        // Legacy horizontal scrollbars occupy space inside the scroll view.
        // Keep a complete padded text line above that scroller.
        let scrollerHeight = scrollerStyle == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: scrollerStyle) : 0
        return draftLineHeight + Spacing.sm * 2 + scrollerHeight
    }

    private var inspecting: Bool { pane.focused && !pane.editing }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Rectangle()
                .fill(theme.roleColor(.border))
                .frame(height: Spacing.pixel)

            VStack(alignment: .leading, spacing: Spacing.md) {
                brief
                if pane.hasResult { result }
                Button { send(.inspect) } label: {
                    Text("So far")
                        .font(Typography.font(.emphasis, weight: .semibold))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(.isHeader)
                .anatomyPart("subagentPeek.activityHeading")
            }
            .padding(.top, Spacing.lg)
            .padding(.horizontal, Spacing.xl)

            if transcript.messages.isEmpty {
                Text("No activity recorded yet.")
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .padding(.horizontal, Spacing.xl)
                    .padding(.top, Spacing.sm)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                AgentConversationList(state: transcript, sendAction: nil, followStreamingRevisions: true, kickoffPrompt: pane.brief)
                    .id(pane.token)
                    .layoutPriority(1)
            }

            composer
                .anatomyPart("subagentPeek.composer")
                .padding(.horizontal, Spacing.xl)
                .padding(.vertical, Spacing.lg)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(theme.agentTextFg)
        .background(theme.agentPanelBg)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("subagent-peek")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            HStack(spacing: Spacing.sm) {
                Text(pane.parent + " ›")
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(pane.parent)
                Button { send(.close) } label: {
                    HStack(spacing: Spacing.sm) {
                        if inspecting {
                            Text("Close").font(Typography.font(.body, weight: .medium))
                            shortcut("q")
                        } else {
                            Image(systemName: "xmark").font(Typography.font(.small, weight: .semibold))
                        }
                    }
                    .padding(.horizontal, Spacing.md)
                    .frame(minHeight: ConversationMetrics.pillHeight)
                    .background(RoundedRectangle(cornerRadius: Radius.md).fill(theme.agentTextFg.opacity(0.08)))
                    .contentShape(RoundedRectangle(cornerRadius: Radius.md))
                    .fixedSize()
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .help(inspecting ? "Close subagent peek (q)" : "Close subagent peek")
                .accessibilityLabel("Close subagent peek")
            }
            Text(pane.title)
                .font(Typography.font(.title, weight: .semibold))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .help(pane.title)
                .anatomyPart("subagentPeek.title", text: pane.title, font: .title)

            HStack(spacing: Spacing.sm) {
                if let state = SpineState(wire: pane.state) {
                    StateMark(state: state)
                        .frame(width: AgentToolCallCard.markSize, height: AgentToolCallCard.markSize)
                        .accessibilityHidden(true)
                    Text(state.word)
                        .font(Typography.font(.body, weight: .semibold))
                        .fixedSize()
                        .anatomyPart("subagentPeek.state", text: state.word, font: .body)
                }
                if !pane.elapsed.isEmpty {
                    Text("· \(pane.elapsed)")
                        .font(Typography.font(.body))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .lineLimit(1)
                        .help(pane.elapsed)
                }
            }
            .accessibilityElement(children: .combine)

            if pane.siblings.count > 1 { siblings }
        }
        .padding(.horizontal, Spacing.xl)
        .padding(.vertical, Spacing.md)
        .background(theme.roleColor(.surfaceRaised))
        .anatomyPart("subagentPeek.header")
    }

    private var siblings: some View {
        HStack(spacing: Spacing.sm) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: Spacing.xs) {
                        ForEach(pane.siblings) { sibling in
                            let state = SpineState(wire: sibling.state) ?? .working
                            let selected = pane.token == sibling.token
                            Button { send(.sibling, target: sibling.token) } label: {
                                StateMark(state: state)
                                    .frame(width: AgentToolCallCard.markSize, height: AgentToolCallCard.markSize)
                                    .frame(width: ConversationMetrics.pillHeight, height: ConversationMetrics.pillHeight)
                                    .background(RoundedRectangle(cornerRadius: Radius.md).fill(selected ? theme.roleColor(.focus).opacity(ConversationMetrics.focusWashOpacity) : Color.clear))
                                    .overlay(RoundedRectangle(cornerRadius: Radius.md).strokeBorder(selected ? theme.roleColor(.focus) : Color.clear, lineWidth: Spacing.pixel))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .pointingHandCursor()
                            .help("\(sibling.title) · \(state.word)")
                            .accessibilityLabel("\(sibling.title), \(state.word)")
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .id(sibling.token)
                        }
                    }
                }
                .modernOverlayScrollbars()
                .onChange(of: pane.token, initial: true) { _, token in
                    proxy.scrollTo(token, anchor: .center)
                }
            }
            Text("\(pane.index) of \(pane.siblings.count)")
                .font(Typography.font(.small, design: .monospaced))
                .foregroundStyle(theme.roleColor(.textMuted))
                .fixedSize()
                .anatomyPart("subagentPeek.position")
            if inspecting {
                let position = Int(pane.index)
                siblingButton(at: position - 2, label: "Previous subagent", icon: "chevron.left", key: "[[")
                siblingButton(at: position, label: "Next subagent", icon: "chevron.right", key: "]]")
            }
        }
    }

    private func siblingButton(at index: Int, label: String, icon: String, key: String) -> some View {
        let enabled = pane.siblings.indices.contains(index)
        return Button {
            if enabled { send(.sibling, target: pane.siblings[index].token) }
        } label: {
            HStack(spacing: Spacing.xs) {
                Image(systemName: icon).font(Typography.font(.symbol, weight: .semibold))
                shortcut(key)
            }
            .padding(.horizontal, Spacing.xs)
            .frame(minHeight: ConversationMetrics.pillHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(!enabled)
        .pointingHandCursor(isEnabled: enabled)
        .help("\(label) (\(key))")
        .accessibilityLabel(label)
    }

    private var brief: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Button { send(.brief) } label: {
                HStack(spacing: Spacing.sm) {
                    Image(systemName: pane.briefOpen ? "chevron.down" : "chevron.right")
                        .font(Typography.font(.symbol, weight: .semibold))
                        .foregroundStyle(theme.roleColor(.textMuted))
                    Text("Brief")
                        .font(Typography.font(.emphasis, weight: .semibold))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if inspecting { shortcut("za") }
                }
                .padding(.horizontal, Spacing.md)
                .frame(minHeight: ConversationMetrics.pillHeight)
                .background(theme.roleColor(.surfaceRaised), in: RoundedRectangle(cornerRadius: Radius.md))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointingHandCursor()
            .accessibilityLabel("Brief")
            .accessibilityValue(pane.briefOpen ? "Expanded" : "Collapsed")
            .help(inspecting ? "Toggle brief (za)" : "Toggle brief")
            .anatomyPart("subagentPeek.brief")
            if pane.briefOpen {
                detail(pane.brief).padding(.horizontal, Spacing.md)
            }
        }
    }

    private var result: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text("Result")
                .font(Typography.font(.emphasis, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            detail(pane.result, scrollAttachment: resultScrollAttachment)
                .id(pane.token)
                .padding(Spacing.md)
                .background(theme.roleColor(.surfaceRaised), in: RoundedRectangle(cornerRadius: Radius.lg))
                .overlay(RoundedRectangle(cornerRadius: Radius.lg).strokeBorder(theme.roleColor(.border), lineWidth: Spacing.pixel).allowsHitTesting(false))
        }
        .anatomyPart("subagentPeek.result")
    }

    private func shortcut(_ key: String) -> some View {
        Text(key)
            .font(Typography.font(.small, weight: .semibold, design: .monospaced))
            .foregroundStyle(theme.roleColor(.focus))
            .accessibilityHidden(true)
    }

    private func detail(_ text: String, scrollAttachment: AgentHelpScrollAttachment? = nil) -> some View {
        SubagentPeekDetailBox(text: text, scrollAttachment: scrollAttachment)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            if !pane.notice.isEmpty {
                Text(pane.notice).font(Typography.font(.body)).foregroundStyle(theme.agentSecondaryFg)
            }
            if pane.editing || pane.sending {
                Text("Message this subagent").font(Typography.font(.emphasis, weight: .medium))
            } else {
                Button {
                    send(.compose, row: pane.cursorRow, column: pane.cursorColumn)
                } label: {
                    HStack(spacing: Spacing.sm) {
                        Image(systemName: "text.bubble")
                            .font(Typography.font(.body))
                            .foregroundStyle(theme.roleColor(.textMuted))
                            .accessibilityHidden(true)
                        Text("Message this subagent")
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if inspecting { shortcut("i").fixedSize() }
                    }
                    .font(Typography.font(.emphasis, weight: .medium))
                    .frame(maxWidth: .infinity, minHeight: ConversationMetrics.pillHeight, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .accessibilityLabel("Message this subagent")
                .help(inspecting ? "Message this subagent (i)" : "Message this subagent")
            }
            if !pane.prompt.isEmpty || pane.editing {
                ScrollViewReader { scroll in
                    ScrollView([.vertical, .horizontal]) {
                        let lines = pane.prompt.split(separator: "\n", omittingEmptySubsequences: false)
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(lines.indices, id: \.self) { row in
                                draftLine(lines[row], row: row)
                                    .id(row)
                            }
                        }
                        .padding(Spacing.sm)
                        .modernOverlayScrollbars()
                    }
                    .frame(minHeight: Self.draftViewportMinimumHeight(scrollerStyle: draftScrollerStyle), maxHeight: 80)
                    .task { @MainActor in
                        draftScrollerStyle = NSScroller.preferredScrollerStyle
                        for await _ in NotificationCenter.default.notifications(named: NSScroller.preferredScrollerStyleDidChangeNotification) {
                            draftScrollerStyle = NSScroller.preferredScrollerStyle
                        }
                    }
                    .onChange(of: pane.cursorRow, initial: true) { _, row in
                        if pane.editing { scroll.scrollTo(Int(row)) }
                    }
                }
            }
            if pane.sending {
                Text("Sending…").font(Typography.font(.body))
            } else if pane.editing {
                HStack(spacing: Spacing.md) {
                    Button { send(.submit) } label: {
                        Text("Send")
                            .font(Typography.font(.body, weight: .medium))
                            .foregroundStyle(pane.prompt.isEmpty ? theme.agentMutedFg : theme.editorBg)
                            .padding(.horizontal, ConversationMetrics.pillPaddingH)
                            .frame(minHeight: ConversationMetrics.pillHeight)
                            .background(RoundedRectangle(cornerRadius: Radius.md).fill(pane.prompt.isEmpty ? theme.agentTextFg.opacity(0.08) : theme.accent))
                            .contentShape(RoundedRectangle(cornerRadius: Radius.md))
                    }
                    .buttonStyle(.plain)
                    .disabled(pane.prompt.isEmpty)
                    .help("Send to this subagent (Return)")
                    Text("Esc · inspect")
                        .font(Typography.font(.body, weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.agentMutedFg)
                }
            }
        }
        .padding(.horizontal, Spacing.lg)
        .padding(.vertical, Spacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.roleColor(.surface), in: RoundedRectangle(cornerRadius: Radius.xl))
        .overlay(RoundedRectangle(cornerRadius: Radius.xl).strokeBorder(pane.editing ? theme.roleColor(.focus) : theme.roleColor(.border), lineWidth: Spacing.pixel).allowsHitTesting(false))
    }

    private func draftLine(_ value: Substring, row: Int) -> some View {
        let text = String(value)
        let font = Self.draftFont
        let attributed = NSAttributedString(string: text, attributes: [.font: font])
        let layout = CTLineCreateWithAttributedString(attributed)
        let cursor = pane.editing && row == Int(pane.cursorRow)
        let caret = cursor ? CTLineGetOffsetForStringIndex(layout, Self.utf16Index(atByte: Int(pane.cursorColumn), in: text), nil) : 0
        return Text(verbatim: text.isEmpty ? " " : text)
            .font(Font(font))
            .fixedSize()
            .overlay(alignment: .leading) {
                if cursor {
                    Rectangle().fill(theme.agentTextFg).frame(width: 1).offset(x: caret).allowsHitTesting(false)
                }
            }
            .padding(.trailing, Spacing.hairline)
            .contentShape(Rectangle())
            .onTapGesture { point in
                // A draft shown with U+FFFD has no byte offset that names a byte of the BEAM's draft, so the click keeps the BEAM's cursor.
                guard !pane.promptIsLossy else {
                    send(.compose, row: pane.cursorRow, column: pane.cursorColumn)
                    return
                }
                let character = CTLineGetStringIndexForPosition(layout, point)
                let byte = Self.byteIndex(atUTF16: character == kCFNotFound ? text.utf16.count : character, in: text)
                send(.compose, row: UInt32(clamping: row), column: UInt32(clamping: byte))
            }
    }

    private func send(_ action: Wire.SubagentPeek.Action, target: String = "", row: UInt32 = 0, column: UInt32 = 0) {
        sendAction?(.subagentPeek(action, windowID: pane.windowID, displayed: pane.token, target: target, row: row, column: column))
    }

    private static func utf16Index(atByte byte: Int, in text: String) -> Int {
        let index = text.utf8.index(text.utf8.startIndex, offsetBy: min(byte, text.utf8.count))
        return String.Index(index, within: text).map { $0.utf16Offset(in: text) } ?? 0
    }

    private static func byteIndex(atUTF16 offset: Int, in text: String) -> Int {
        var utf16 = 0
        var bytes = 0
        for character in text {
            let grapheme = String(character)
            utf16 += grapheme.utf16.count
            if utf16 > offset { break }
            bytes += grapheme.utf8.count
        }
        return bytes
    }
}

private struct SubagentPeekDetailBox: View {
    let text: String
    let scrollAttachment: AgentHelpScrollAttachment?
    @Environment(\.themeColors) private var theme
    @State private var contentHeight: CGFloat = 44

    var body: some View {
        ScrollView(.vertical) {
            Text(text).textSelection(.enabled)
                .font(Typography.font(.emphasis))
                .lineSpacing(ConversationMetrics.thinkingLineSpacing)
                .foregroundStyle(theme.agentSecondaryFg)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                .background {
                    if let scrollAttachment {
                        AgentHelpScrollProbe(attachment: scrollAttachment)
                    }
                }
                .modernOverlayScrollbars()
        }
        .defaultScrollAnchor(.top)
        .frame(height: min(max(contentHeight, 44), 120))
        .scrollBounceBehavior(.basedOnSize)
    }
}
