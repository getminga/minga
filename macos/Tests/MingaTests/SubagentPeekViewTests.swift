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

    @Test("Activity heading, model metadata, full task disclosure, and stale details guard")
    @MainActor func detailsAndAccessibility() throws {
        let rect = Wire.SubagentPeek.Rect(row: 0, col: 0, width: 40, height: 24)
        let pane = Wire.SubagentPeek.Pane(
            windowID: 8, parentRect: rect, peekRect: rect, token: "child-1",
            parent: "Parent", title: "Audit Peek", state: 1, elapsed: "2s",
            index: 1, siblings: [], brief: "Raw fallback brief", result: "", prompt: "",
            cursorRow: 0, cursorColumn: 0, flags: 5, notice: ""
        )
        let heading = Wire.AgentMarkdownBlock(
            id: 1, kind: .heading, flags: 0,
            lines: [[Wire.StyledTextRun(text: "Task", fgR: 255, fgG: 255, fgB: 255, bgR: 0, bgG: 0, bgB: 0, bold: true, italic: false, underline: false, code: false, linkURL: "")]],
            level: 2, indent: 0, ordered: false, ordinal: 0, height: 1, language: "", label: "", targetPath: "", capabilityFlags: 0
        )
        let table = Wire.AgentMarkdownBlock(
            id: 2, kind: .table, flags: 0, lines: [], level: 0, indent: 0, ordered: false, ordinal: 0, height: 1,
            language: "", label: "", targetPath: "", capabilityFlags: 0,
            tableAlignments: [.left, .right],
            tableHeaderCells: [
                [Wire.StyledTextRun(text: "Area", fgR: 255, fgG: 255, fgB: 255, bgR: 0, bgG: 0, bgB: 0, bold: true, italic: false, underline: false, code: false, linkURL: "")],
                [Wire.StyledTextRun(text: "Checks", fgR: 255, fgG: 255, fgB: 255, bgR: 0, bgG: 0, bgB: 0, bold: true, italic: false, underline: false, code: false, linkURL: "")]
            ],
            tableRows: [[
                [Wire.StyledTextRun(text: "Peek", fgR: 255, fgG: 255, fgB: 255, bgR: 0, bgG: 0, bgB: 0, bold: false, italic: false, underline: false, code: false, linkURL: "")],
                [Wire.StyledTextRun(text: "6", fgR: 255, fgG: 255, fgB: 255, bgR: 0, bgG: 0, bgB: 0, bold: false, italic: false, underline: false, code: true, linkURL: "")]
            ]]
        )
        let details = Wire.SubagentPeek.Details(
            windowID: 8, token: "child-1",
            assignment: "Full un-truncated assignment for the child subagent.",
            model: "claude-sonnet-4-5", modelSource: .explicit,
            thinkingLevel: "", thinkingSource: .unsupported,
            briefBlocks: [heading, table]
        )

        let view = SubagentPeekView(pane: pane, details: details, transcript: AgentChatState(), sendAction: nil)
            .environment(\.themeColors, ThemeColors())
            .frame(width: 220)
        let inspected = try view.inspect()
        #expect(try inspected.find(text: "Activity").string() == "Activity")
        #expect(try inspected.find(text: "No activity yet.").string() == "No activity yet.")
        #expect(try inspected.find(text: "claude-sonnet-4-5").string() == "claude-sonnet-4-5")
        #expect(throws: (any Error).self) { _ = try inspected.find(text: "Thinking:") }
        #expect(throws: (any Error).self) { _ = try inspected.find(text: "So far") }

        let state = SubagentPeekState()
        state.publish(metadata: .init(parentWindowID: 1, steps: [], pane: pane))
        state.publish(details: details)
        #expect(state.matchingDetails == details)
        let stale = Wire.SubagentPeek.Details(
            windowID: 8, token: "other-child", assignment: "Stale",
            model: "wrong", modelSource: .explicit,
            thinkingLevel: "High", thinkingSource: .explicit
        )
        state.publish(details: stale)
        #expect(state.matchingDetails == details)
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
