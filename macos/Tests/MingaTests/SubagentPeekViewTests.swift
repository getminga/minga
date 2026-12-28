import AppKit
import MingaProtocol
@testable import MingaUI
import SwiftUI
import Testing
import ViewInspector

@Suite("Subagent inspection controls")
struct SubagentPeekViewTests {
    @Test("Inspection controls address the displayed child and resume its saved draft", arguments: [620, 220])
    @MainActor func inspectionActions(width: Int) throws {
        let rect = Wire.SubagentPeek.Rect(row: 0, col: 0, width: 40, height: 24)
        let first = Wire.SubagentPeek.Sibling(token: "first", title: "Audit", state: 1)
        let second = Wire.SubagentPeek.Sibling(token: "second", title: "Review", state: 1)
        let pane = Wire.SubagentPeek.Pane(
            windowID: 8, parentRect: rect, peekRect: rect, token: second.token,
            parent: "Parent", title: second.title, state: 1, elapsed: "1s",
            index: 2, siblings: [first, second], brief: "Original setup and shared context", result: "Report", prompt: "Saved draft",
            cursorRow: 0, cursorColumn: 5, flags: 21, notice: ""
        )
        let spy = SpyEncoder()
        let view = SubagentPeekView(pane: pane, transcript: AgentChatState(), sendAction: { action in
            _ = spy.send(FrontendActionComposition.outbound(action))
        })
        .environment(\.themeColors, ThemeColors())
        .frame(width: CGFloat(width))
        let buttons = try view.inspect().findAll(ViewType.Button.self)
        #expect(try view.inspect().find(text: "Original setup and shared context").string() == "Original setup and shared context")
        for label in ["Audit, Working", "Brief", "Message this subagent", "Close subagent peek"] {
            let button = try #require(buttons.first { (try? $0.accessibilityLabel().string()) == label })
            try button.tap()
        }
        #expect(spy.actions == [
            .subagentPeek(.sibling, windowID: 8, displayed: "second", target: "first", row: 0, column: 0),
            .subagentPeek(.brief, windowID: 8, displayed: "second", target: "", row: 0, column: 0),
            .subagentPeek(.compose, windowID: 8, displayed: "second", target: "", row: 0, column: 5),
            .subagentPeek(.close, windowID: 8, displayed: "second", target: "", row: 0, column: 0)
        ])
    }

    @Test("Tab can reach a child that attaches while the activity row stays visible")
    @MainActor func attachmentDoesNotLoseVisibleRow() {
        let state = SubagentPeekState()
        let queued = Wire.SubagentPeek.Step(entryID: 7, token: "", label: "Audit", report: "Working")
        state.publish(metadata: .init(parentWindowID: 1, steps: [queued], pane: nil))
        state.setVisible(7, true)
        #expect(!state.selectNextVisibleStep())

        let attached = Wire.SubagentPeek.Step(entryID: 7, token: "child", label: "Audit", report: "Working")
        state.publish(metadata: .init(parentWindowID: 1, steps: [attached], pane: nil))
        #expect(state.selectNextVisibleStep())
        #expect(state.visibleSelectedStep == "child")
    }

    @Test("Draft viewport leaves room for a complete padded line with either native scrollbar style")
    @MainActor func draftViewportFitsLine() {
        let font = SubagentPeekView.draftFont
        #expect(font.pointSize == Typography.Step.emphasis.rawValue)
        let measuredLine = NSAttributedString(string: "Saved draft", attributes: [.font: font]).size().height
        let paddedLine = ceil(measuredLine) + Spacing.sm * 2
        let legacyScroller = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        let overlayHeight = SubagentPeekView.draftViewportMinimumHeight(scrollerStyle: .overlay)
        let legacyHeight = SubagentPeekView.draftViewportMinimumHeight(scrollerStyle: .legacy)

        #expect(overlayHeight >= paddedLine)
        #expect(legacyHeight - legacyScroller >= paddedLine)
        #expect(legacyHeight - overlayHeight == legacyScroller)
    }
}
