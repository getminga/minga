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
    @ObservationIgnored private var visibleSteps: Set<String> = []

    public init() {}

    /// Publishes the peek a frame sent; the frame publishes the child's transcript on `transcript`.
    public func publish(metadata next: Wire.SubagentPeek) {
        guard next != metadata else { return }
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

    func setVisible(_ token: String, _ visible: Bool) {
        if visible {
            visibleSteps.insert(token)
        } else {
            visibleSteps.remove(token)
        }
    }

    public var visibleSelectedStep: String? {
        guard let selectedStep, visibleSteps.contains(selectedStep) else { return nil }
        return selectedStep
    }

    public func selectNextVisibleStep() -> Bool {
        var first: String?
        var passedSelection = visibleSelectedStep == nil
        for step in metadata.steps where visibleSteps.contains(step.token) {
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
        VStack(alignment: .leading, spacing: Spacing.sm) {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                HStack(alignment: .top, spacing: Spacing.sm) {
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        Text(pane.parent + " ›")
                            .font(Typography.font(.body))
                            .foregroundStyle(theme.agentMutedFg)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(pane.title)
                            .font(Typography.font(.emphasis, weight: .semibold))
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help("\(pane.parent) › \(pane.title)")
                    Button { send(.close) } label: {
                        if inspecting {
                            HStack(spacing: Spacing.md) {
                                Text("Close")
                                    .font(Typography.font(.body, weight: .medium))
                                Text("q")
                                    .font(Typography.font(.small, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(theme.accent)
                            }
                            .padding(.horizontal, ConversationMetrics.pillPaddingH)
                            .frame(minHeight: ConversationMetrics.pillHeight)
                            .background(RoundedRectangle(cornerRadius: Radius.md).fill(theme.agentTextFg.opacity(0.08)))
                            .contentShape(RoundedRectangle(cornerRadius: Radius.md))
                            .fixedSize()
                        } else {
                            Image(systemName: "xmark")
                                .font(Typography.font(.body, weight: .medium))
                                .foregroundStyle(theme.agentMutedFg)
                                .frame(width: ConversationMetrics.pillHeight, height: ConversationMetrics.pillHeight)
                                .background(Circle().fill(theme.agentTextFg.opacity(0.08)))
                                .contentShape(Circle())
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close subagent peek")
                }
                HStack(spacing: Spacing.sm) {
                    if let state = SpineState(wire: pane.state) {
                        StateMark(state: state)
                            .frame(width: ConversationMetrics.paneLabelMarkSize, height: ConversationMetrics.paneLabelMarkSize)
                        Text("\(state.word) · \(pane.elapsed)")
                            .font(Typography.font(.body))
                            .foregroundStyle(theme.agentMutedFg)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    if inspecting {
                        Spacer(minLength: 0)
                        HStack(spacing: Spacing.md) {
                            keyHint("]]", label: "Next")
                            keyHint("[[", label: "Prev")
                        }
                        .fixedSize()
                    }
                }
                HStack(spacing: Spacing.sm) {
                    ScrollView(.horizontal) {
                        HStack(spacing: Spacing.xs) {
                            ForEach(pane.siblings) { sibling in
                                Button { send(.sibling, target: sibling.token) } label: {
                                    StateMark(state: SpineState(wire: sibling.state) ?? .working)
                                        .frame(width: ConversationMetrics.paneLabelMarkSize, height: ConversationMetrics.paneLabelMarkSize)
                                        .frame(width: ConversationMetrics.pillHeight, height: ConversationMetrics.pillHeight)
                                        .background(RoundedRectangle(cornerRadius: Radius.md).fill(theme.agentCodeBg.opacity(pane.token == sibling.token ? 1 : 0)))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: Radius.md)
                                                .strokeBorder(pane.token == sibling.token ? theme.roleColor(.focus).opacity(0.5) : Color.clear, lineWidth: Spacing.pixel)
                                        )
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help(sibling.title)
                                .accessibilityLabel(sibling.title)
                                .accessibilityAddTraits(pane.token == sibling.token ? .isSelected : [])
                            }
                        }
                        .modernOverlayScrollbars()
                    }
                    Text("\(pane.index) of \(pane.siblings.count)")
                        .font(Typography.font(.body))
                        .foregroundStyle(theme.agentMutedFg)
                        .fixedSize()
                }
                Divider()
                Button { send(.brief) } label: {
                    HStack(spacing: Spacing.sm) {
                        Image(systemName: pane.briefOpen ? "chevron.down" : "chevron.right")
                            .font(Typography.font(.small, weight: .semibold))
                            .foregroundStyle(theme.agentMutedFg)
                        Text("Brief").font(Typography.font(.emphasis, weight: .semibold))
                        if inspecting {
                            Text("za")
                                .font(Typography.font(.body, weight: .medium, design: .monospaced))
                                .foregroundStyle(theme.accent)
                        }
                    }
                    .frame(minHeight: ConversationMetrics.pillHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Brief")
                .help(inspecting ? "Toggle brief (za)" : "Toggle brief")
                if pane.briefOpen { detail(pane.brief) }

                Button { send(.inspect) } label: {
                    Text("So far")
                        .font(Typography.font(.emphasis, weight: .semibold))
                        .frame(minHeight: ConversationMetrics.pillHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(.isHeader)
            }
            .padding(.horizontal, Spacing.xl)

            AgentConversationList(state: transcript, sendAction: nil, followStreamingRevisions: true)
                .id(pane.token)
                .layoutPriority(1)

            VStack(alignment: .leading, spacing: Spacing.sm) {
                if pane.hasResult {
                    Divider()
                    Text("Result")
                        .font(Typography.font(.emphasis, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    detail(pane.result, scrollAttachment: resultScrollAttachment)
                        .id(pane.token)
                        .padding(Spacing.md)
                        .background(RoundedRectangle(cornerRadius: Radius.md).fill(theme.roleColor(.done).opacity(0.12)))
                }
                composer
            }
            .padding(.horizontal, Spacing.xl)
        }
        .padding(.vertical, Spacing.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(theme.agentTextFg)
        .background(theme.agentPanelBg)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("subagent-peek")
    }

    private func keyHint(_ key: String, label: String) -> some View {
        HStack(spacing: Spacing.xs) {
            Text(key)
                .font(Typography.font(.body, weight: .semibold, design: .monospaced))
                .foregroundStyle(theme.accent)
            Text(label)
                .font(Typography.font(.body))
                .foregroundStyle(theme.agentMutedFg)
        }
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
                    HStack(spacing: Spacing.xs) {
                        if inspecting {
                            Text("i")
                                .font(Typography.font(.body, weight: .semibold, design: .monospaced))
                                .foregroundStyle(theme.accent)
                        }
                        ViewThatFits(in: .horizontal) {
                            Text("Message this subagent").fixedSize()
                            Text("Message child").fixedSize()
                        }
                    }
                    .font(Typography.font(.emphasis, weight: .medium))
                    .frame(maxWidth: .infinity, minHeight: ConversationMetrics.pillHeight, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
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
        .padding(Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Radius.lg).fill(theme.agentCodeBg))
        .overlay(RoundedRectangle(cornerRadius: Radius.lg).strokeBorder(pane.editing ? theme.roleColor(.focus) : theme.agentCodeBorder, lineWidth: 1))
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
