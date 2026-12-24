import AppKit
import MingaUI
import MingaProtocol
import SwiftUI
import Testing
import ViewInspector

@Suite("Edit timeline native activation")
struct EditTimelineViewTests {
    @Test("Review buttons distinguish duplicate basenames and preserve source order")
    @MainActor func reviewUsesFullOfferedPath() throws {
        let paths = ["z/日本語/duplicate.swift", "a/nested folder/duplicate.swift"]
        let state = timelineState(paths: paths, offer: 0x0102_0304)
        let spy = SpyEncoder()
        let sut = StructuredListView(state: state, sendAction: { action in
            _ = spy.send(FrontendActionComposition.outbound(action))
        }, availableHeight: 24).environment(\.themeColors, ThemeColors())
        let buttons = try sut.inspect().findAll(ViewType.Button.self)

        #expect(try buttons.map { try $0.accessibilityLabel().string() } == ["Search all Agent changed files"] + paths.map { "Review \($0)" })
        for button in buttons {
            try button.tap()
        }
        #expect(spy.actions == [
            .surfaceAction(surface: .structuredList(.editTimeline), offer: 0x0102_0304, actionID: "browse_files", rowID: 0),
            .surfaceAction(surface: .structuredList(.editTimeline), offer: 0x0102_0304, actionID: "review_file", rowID: 1),
            .surfaceAction(surface: .structuredList(.editTimeline), offer: 0x0102_0304, actionID: "review_file", rowID: 2),
        ])
    }

    @Test("Retained Review drops stale click when the committed offer advances")
    @MainActor func retainedReviewDropsStaleOffer() throws {
        let path = "Sources/original.swift"
        let state = timelineState(paths: [path], offer: 41)
        let spy = SpyEncoder()
        let sut = StructuredListView(state: state, sendAction: { action in
            _ = spy.send(FrontendActionComposition.outbound(action))
        }, availableHeight: 24).environment(\.themeColors, ThemeColors())
        let retained = try #require(sut.inspect().findAll(ViewType.Button.self).first {
            (try? $0.accessibilityLabel().string()) == "Review \(path)"
        })

        state.update(timelineList(paths: ["Tests/replacement.swift"], offer: 42))
        try retained.tap()

        #expect(spy.actions.isEmpty)
    }

    @Test("Unavailable review offers are disabled when handler is nil")
    @MainActor func unavailableReviewIsDisabled() throws {
        let state = timelineState(paths: ["Sources/single.swift"], offer: 41)
        let sut = StructuredListView(state: state, sendAction: nil, availableHeight: 24)
            .environment(\.themeColors, ThemeColors())
        let button = try #require(sut.inspect().findAll(ViewType.Button.self).first {
            (try? $0.accessibilityLabel().string()) == "Review Sources/single.swift"
        })

        #expect(try button.isDisabled())
        #expect(throws: (any Error).self) { try button.tap() }
    }

    @Test("Mounted timeline keeps its footprint from zero through a burst of files")
    @MainActor func mountedHeightIsIndependentOfFileCount() throws {
        for count in [0, 1, 100] {
            let paths = (0..<count).map { "Sources/\($0).swift" }
            let state = timelineState(paths: paths, offer: 1, status: count == 0 ? .empty : .ready)
            let view = StructuredListView(state: state, sendAction: nil, availableHeight: 24)
                .environment(\.themeColors, ThemeColors())
            let host = NSHostingView(rootView: view.frame(width: 640))
            #expect(host.fittingSize.height == 24)
            if count == 0 {
                let buttons = try view.inspect().findAll(ViewType.Button.self)
                #expect(try buttons.map { try $0.accessibilityLabel().string() } == ["Search all Agent changed files"])
                #expect(try buttons[0].isDisabled())
                #expect(try view.inspect().find(text: "No changed files").string() == "No changed files")
            }
        }
    }

    @MainActor private func timelineState(
        paths: [String], offer: UInt64, status: Wire.StructuredListStatus = .ready
    ) -> StructuredListState {
        let state = StructuredListState(surface: .editTimeline)
        state.update(timelineList(paths: paths, offer: offer, status: status))
        return state
    }

    private func timelineList(
        paths: [String], offer: UInt64, status: Wire.StructuredListStatus = .ready
    ) -> Wire.StructuredList {
        let rows = paths.enumerated().map { index, path in
            Wire.StructuredListRow(
                id: UInt64(index + 1), tone: .muted, flags: [.actionable, .titleTruncateHead],
                title: path, subtitle: "Review", meta: "2 +13/-4"
            )
        }
        return Wire.StructuredList(
            surface: .editTimeline,
            placement: Wire.StructuredListPlacement.strip.rawValue,
            offer: offer,
            focused: false,
            flags: [],
            status: status,
            selectedID: 0,
            currentID: 0,
            title: "Edit Timeline",
            subtitle: status == .empty ? "No changed files" : "",
            hints: [],
            controls: [Wire.StructuredListControl(kind: .toolbar, label: "All Changes", actionID: "browse_files", accessibilityLabel: "Search all Agent changed files", tone: .accent)],
            empty: nil,
            rows: rows
        )
    }
}
