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

    @Test("Metadata-only currentID update moves the active marker while retaining muted rows")
    @MainActor func currentIDMovesActiveMarkerWithRetainedRows() throws {
        let paths = ["Sources/first.swift", "Sources/second.swift"]
        let state = timelineState(paths: paths, offer: 55, currentID: 1)
        let theme = ThemeColors()
        let sut = StructuredListView(state: state, sendAction: nil, availableHeight: 24)
            .environment(\.themeColors, theme)

        func selectedLabels() throws -> [String] {
            try sut.inspect().findAll(ViewType.Button.self).compactMap { button in
                let traits = try? button.accessibilityTraits()
                guard traits?.contains(.isSelected) == true else { return nil }
                return try button.accessibilityLabel().string()
            }
        }

        #expect(try selectedLabels() == ["Review Sources/first.swift"])

        // Simulate a replace_rows = 0 update: rows stay retained with tone .muted while currentID advances.
        let metadataOnly = timelineList(paths: [], offer: 55, status: .ready, currentID: 2)
        state.update(metadataOnly, rows: nil)
        #expect(state.rows.count == 2)
        #expect(try selectedLabels() == ["Review Sources/second.swift"])
    }

    @Test("Composer Changes control shows honest counts and Xcode path-then-file splitting")
    @MainActor func composerChangesControlAndBreadcrumbs() throws {
        let split = XcodePathBreadcrumbView.splitPath("lib/minga_editor/agent/task_review.ex")
        #expect(split.folders == ["lib", "minga_editor", "agent"])
        #expect(split.leaf == "task_review.ex")

        let worktree = XcodePathBreadcrumbView.splitPath("feat-tour:lib/foo.ex")
        #expect(worktree.folders == ["feat-tour", "lib"])
        #expect(worktree.leaf == "foo.ex")

        let state = StructuredListState(surface: .editTimeline)
        state.update(Wire.StructuredList(
            surface: .editTimeline,
            placement: Wire.StructuredListPlacement.strip.rawValue,
            offer: 7,
            focused: false,
            flags: [],
            status: .ready,
            statusLabel: "2 files · 1 pending",
            selectedID: 0,
            currentID: 1,
            title: "Changes",
            subtitle: "2 files",
            hints: [],
            controls: [Wire.StructuredListControl(kind: .toolbar, label: "All Changes", actionID: "browse_files", accessibilityLabel: "Search all Agent changed files", tone: .accent)],
            empty: nil,
            rows: [
                Wire.StructuredListRow(id: 1, tone: .accent, flags: [.actionable], title: "lib/a.ex", subtitle: "2 pending", badge: "/repo/lib/a.ex", meta: "+12 −3"),
                Wire.StructuredListRow(id: 2, tone: .success, flags: [.actionable], title: "lib/b.ex", subtitle: "reviewed", badge: "/repo/lib/b.ex", meta: "+4 −1")
            ]
        ))

        let control = AgentSessionChangesControl(state: state) { _, _, _ in }
            .environment(\.themeColors, ThemeColors())
        let button = try control.inspect().find(ViewType.Button.self)
        #expect(try button.accessibilityLabel().string() == "Session changes")
        #expect(try button.accessibilityValue().string() == "2 files · 1 pending")
    }

    @MainActor private func timelineState(
        paths: [String], offer: UInt64, status: Wire.StructuredListStatus = .ready, currentID: UInt64 = 0
    ) -> StructuredListState {
        let state = StructuredListState(surface: .editTimeline)
        state.update(timelineList(paths: paths, offer: offer, status: status, currentID: currentID))
        return state
    }

    private func timelineList(
        paths: [String], offer: UInt64, status: Wire.StructuredListStatus = .ready, currentID: UInt64 = 0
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
            currentID: currentID,
            title: "Edit Timeline",
            subtitle: status == .empty ? "No changed files" : "",
            hints: [],
            controls: [Wire.StructuredListControl(kind: .toolbar, label: "All Changes", actionID: "browse_files", accessibilityLabel: "Search all Agent changed files", tone: .accent)],
            empty: nil,
            rows: rows
        )
    }
}
