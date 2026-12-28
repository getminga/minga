import Foundation
import MingaCore
import MingaProtocol
@testable import MingaUI
import Testing

enum OutputDrawerFixture {
    static func row(_ id: UInt64, source: Bool = false, text: String = "message") -> Wire.StructuredListRow {
        .init(
            id: id, glyph: .warning, tone: .warning,
            flags: source ? [.tinted, .edgeMark, .actionable] : [.tinted, .edgeMark],
            title: text, badge: "Parser", meta: "01:01:01"
        )
    }

    static func controls(
        levelLabel: String = "Info and up", subsystemLabel: String = "All sources",
        query: String = "", filtersChanged: Bool = false, follow: Bool = true
    ) -> [Wire.StructuredListControl] {
        var out: [Wire.StructuredListControl] = [
            .init(kind: .filter, key: "l", label: "Levels", value: levelLabel, actionID: "open_levels", accessibilityLabel: "Levels"),
            .init(kind: .filter, key: "s", label: "Sources", value: subsystemLabel, actionID: "open_subsystems", accessibilityLabel: "Sources"),
            .init(kind: .filter, key: "/", label: "Search", value: query, actionID: "open_query", accessibilityLabel: "Search messages"),
        ]
        if filtersChanged {
            out.append(.init(kind: .toolbar, key: "r", label: "Reset filters", actionID: "reset_filters", accessibilityLabel: "Reset filters"))
        }
        out.append(.init(kind: .toolbar, key: "G", label: follow ? "Following" : "Latest", actionID: "follow_latest", flags: follow ? [] : [.active]))
        out.append(.init(kind: .toolbar, key: "q", label: "Close", actionID: "close", accessibilityLabel: "Close Messages"))
        return out
    }

    static func update(
        offer: UInt64 = 41, focused: Bool = true, title: String = "Messages",
        query: String = "", selected: UInt64 = 0, follow: Bool = true,
        height: UInt8 = 30, firstRetained: UInt64 = 1, rows: [Wire.StructuredListRow] = [],
        anchor: UInt64 = 0, resume: UInt32 = 0, sequence: UInt32 = 0,
        levelLabel: String = "Info and up", subsystemLabel: String = "All sources",
        filtersChanged: Bool = false
    ) -> Wire.StructuredList {
        var flags: Wire.StructuredListFlags = [.resizable, .selectableText]
        if follow { flags.insert(.follow) }
        if filtersChanged { flags.insert(.filtersChanged) }
        return Wire.StructuredList(
            surface: .output, offer: offer, focused: focused, flags: flags,
            heightPercent: height, selectedID: selected, currentID: 0,
            anchorID: anchor, resumeGeneration: resume, scrollSequence: sequence,
            title: title, hints: [],
            controls: controls(levelLabel: levelLabel, subsystemLabel: subsystemLabel, query: query, filtersChanged: filtersChanged, follow: follow),
            empty: nil, firstRetainedID: firstRetained, rows: rows
        )
    }
}

/// Commits each `gui_structured_list` Output command in its own frame through the shared Rust core and dispatcher.
@MainActor
final class OutputDrawerFeed {
    let harness = CoreFrameHarness()
    let gui = GUIState()
    let dispatcher: CommandDispatcher
    private var frameSeq: UInt32 = 0

    var state: StructuredListState { gui.outputDrawerState }

    init() {
        dispatcher = harness.makeDispatcher(guiState: gui)
    }

    /// Commits one frame holding `(list, replaceRows)`. The first frame (or an explicit recovery) is a keyframe.
    func send(_ list: Wire.StructuredList, replaceRows: UInt8 = 1, keyframe: Bool = false) {
        frameSeq += 1
        let frame = (frameSeq == 1 || keyframe)
            ? CoreFrameHarness.keyframe(frameSeq: frameSeq)
            : CoreFrameHarness.delta(frameSeq: frameSeq, base: frameSeq - 1)
        harness.send(frame, to: dispatcher, coreOnly: CoreFrameHarness.structuredList(list, replaceRows: replaceRows))
    }
}

@Suite("Output drawer state and semantic control routing on StructuredList")
@MainActor
struct OutputDrawerTests {
    @Test("Filter controls and filtersChanged flag are presented as the BEAM sent them")
    func filterWordsAndResetOffer() {
        let feed = OutputDrawerFeed()
        let state = feed.state
        feed.send(OutputDrawerFixture.update())
        #expect(state.list.controls.first(where: { $0.actionID == "open_levels" })?.value == "Info and up")
        #expect(state.list.controls.first(where: { $0.actionID == "open_subsystems" })?.value == "All sources")
        #expect(!state.list.flags.contains(.filtersChanged))

        feed.send(OutputDrawerFixture.update(subsystemLabel: "LSP only", filtersChanged: true))
        #expect(state.list.controls.first(where: { $0.actionID == "open_subsystems" })?.value == "LSP only")
        #expect(state.list.flags.contains(.filtersChanged))
    }

    @Test("Rows append and prune incrementally with replace_rows = 2")
    func appendAndPruneDeltas() {
        let feed = OutputDrawerFeed()
        let state = feed.state
        feed.send(OutputDrawerFixture.update(selected: 8, rows: [OutputDrawerFixture.row(1), OutputDrawerFixture.row(8)]))
        #expect(state.rows.map(\.id) == [1, 8])

        feed.send(
            OutputDrawerFixture.update(focused: false, selected: 8, follow: false, height: 40, rows: [OutputDrawerFixture.row(12)]),
            replaceRows: 2
        )
        #expect(state.rows.map(\.id) == [1, 8, 12])
        #expect(state.list.focused == false)
        #expect(state.list.selectedID == 8)
        #expect(!state.list.flags.contains(.follow))
        #expect(state.list.heightPercent == 40)

        feed.send(
            OutputDrawerFixture.update(selected: 12, follow: false, firstRetained: 10, rows: []),
            replaceRows: 2
        )
        #expect(state.rows.map(\.id) == [12])
        #expect(state.row(id: 8) == nil)
        #expect(state.row(id: 12)?.id == 12)
    }

    @Test("A reoffered drawer restores the held row rather than the selected row")
    func restoresCoveredAnchor() {
        let feed = OutputDrawerFeed()
        let state = feed.state
        let rows = [UInt64(5), 8, 12, 13].map { OutputDrawerFixture.row($0) }
        feed.send(OutputDrawerFixture.update(selected: 13, rows: rows))
        var scroll = OutputDrawerScroll()
        let following = state.list
        _ = scroll.update(state: state, previous: nil, newestChanged: false, firstVisible: 8,
                          selectionVisible: true, isUserScrolling: false)

        feed.send(OutputDrawerFixture.update(selected: 13, follow: false, anchor: 8), replaceRows: 0)
        let hold = scroll.update(state: state, previous: following, newestChanged: false, firstVisible: 8,
                                 selectionVisible: true, isUserScrolling: false)
        #expect(hold == nil)
        #expect(scroll.readingAnchor == 8)

        let held = state.list
        feed.send(OutputDrawerFixture.update(selected: 12, follow: false, anchor: 8), replaceRows: 0)
        let selection = scroll.update(state: state, previous: held, newestChanged: false, firstVisible: 8,
                                      selectionVisible: true, isUserScrolling: false)
        #expect(selection == nil)
        let observed = scroll.observe(at: 8, list: state.list)
        #expect(observed)

        state.hide()
        feed.send(OutputDrawerFixture.update(offer: 42, selected: 12, follow: false, rows: rows, anchor: 8))

        scroll = OutputDrawerScroll()
        let reoffered = scroll.update(state: state, previous: nil, newestChanged: false, firstVisible: nil,
                                      selectionVisible: false, isUserScrolling: false)
        #expect(reoffered == .top(8))
        #expect(scroll.readingAnchor == 8)
    }

    @Test("Output drawer viewport decisions match the shared native replay")
    func sharedViewportReplay() throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("test/fixtures/output_drawer_viewport.tsv")
        let steps = try String(contentsOf: fixture, encoding: .utf8).split(whereSeparator: \.isNewline)
        try #require(steps.contains { $0.hasPrefix("frame\t") })
        try #require(steps.contains { $0.hasPrefix("hold\t") })

        let feed = OutputDrawerFeed()
        let state = feed.state
        var scroll = OutputDrawerScroll()
        var firstVisible: UInt64?
        var priorScrollSequence: UInt32?
        var latestScrollSequence: UInt32?
        var acknowledgedSequence: UInt32 = 0

        for step in steps where !step.hasPrefix("#") {
            let fields = step.split(separator: "\t", omittingEmptySubsequences: false)
            let context: Comment = "\(step)"
            switch (fields[0], fields.count) {
            case ("hold", 3):
                let expectedID = try #require(UInt64(fields[2]), context)
                let oldest = try #require(state.rows.firstID, context)
                firstVisible = oldest
                priorScrollSequence = latestScrollSequence
                let localSequence = scroll.hold(at: oldest)
                latestScrollSequence = try #require(localSequence, context)
                try #require(scroll.readingAnchor == expectedID, context)

            case ("frame", 11):
                let replaceRows = try #require(UInt8(fields[2]), context)
                try #require(replaceRows <= 2, context)
                let firstRetained = try #require(UInt64(fields[3]), context)
                let firstNew = try #require(UInt64(fields[4]), context)
                let lastNew = try #require(UInt64(fields[5]), context)
                try #require(firstNew == 0 ? lastNew == 0 : firstNew <= lastNew, context)
                try #require(fields[6] == "0" || fields[6] == "1", context)
                let follow = fields[6] == "1"
                let resume = try #require(UInt32(fields[7]), context)
                let sequence: UInt32
                switch fields[8] {
                case "zero": sequence = 0
                case "prior": sequence = try #require(priorScrollSequence, context)
                case "latest": sequence = try #require(latestScrollSequence, context)
                default:
                    Issue.record("Invalid acknowledgment in viewport fixture: \(step)")
                    return
                }
                try #require(sequence >= acknowledgedSequence, context)
                acknowledgedSequence = sequence
                let expectedID = try #require(UInt64(fields[10]), context)
                let expected: OutputDrawerScroll.Destination
                switch fields[9] {
                case "top", "held": expected = .top(expectedID)
                case "bottom": expected = .bottom(expectedID)
                default:
                    Issue.record("Invalid viewport expectation in fixture: \(step)")
                    return
                }

                let previousList = state.list
                let previousNewest = state.rows.lastID
                let rows = firstNew == 0 ? [] : (firstNew...lastNew).map { OutputDrawerFixture.row($0) }
                feed.send(OutputDrawerFixture.update(
                    follow: follow, firstRetained: firstRetained, rows: rows, resume: resume, sequence: sequence
                ), replaceRows: replaceRows)

                let sameOffer = previousList.offer == state.list.offer
                let destination = scroll.update(
                    state: state, previous: sameOffer ? previousList : nil,
                    newestChanged: sameOffer && previousNewest != state.rows.lastID,
                    firstVisible: firstVisible, selectionVisible: false, isUserScrolling: false
                )
                // A nil request only preserves the top if the reading anchor is still at that row.
                let actual: OutputDrawerScroll.Destination? = destination ?? firstVisible.flatMap { id in
                    scroll.readingAnchor == id ? .top(id) : nil
                }
                try #require(actual == expected, context)
                switch destination {
                case .top(let id): firstVisible = id
                case .bottom: firstVisible = nil
                case nil: break
                }

            default:
                Issue.record("Invalid viewport fixture step: \(step)")
                return
            }
        }
    }

    @Test("An unchanged follow flag preserves a pending local hold until an explicit resume commits")
    func coalescedResumeReleasesLocalHold() {
        let feed = OutputDrawerFeed()
        let state = feed.state
        let rows = [UInt64(5), 8, 13].map { OutputDrawerFixture.row($0) }
        feed.send(OutputDrawerFixture.update(selected: 13, rows: rows))
        var scroll = OutputDrawerScroll()
        let following = scroll.update(state: state, previous: nil, newestChanged: false, firstVisible: nil,
                                      selectionVisible: false, isUserScrolling: false)
        #expect(following == .bottom(13))
        let firstScroll = scroll.hold(at: 8)
        #expect(firstScroll == 1)

        let initial = state.list
        feed.send(OutputDrawerFixture.update(selected: 14, rows: [OutputDrawerFixture.row(14)]), replaceRows: 2)
        let appendedTarget = scroll.update(state: state, previous: initial, newestChanged: true, firstVisible: 8,
                                           selectionVisible: false, isUserScrolling: false)
        #expect(appendedTarget == nil)
        #expect(scroll.readingAnchor == 8)

        let appended = state.list
        feed.send(OutputDrawerFixture.update(selected: 14, resume: 1, sequence: 1), replaceRows: 0)
        #expect(state.list.flags.contains(.follow))
        let resumed = scroll.update(state: state, previous: appended, newestChanged: false, firstVisible: 8,
                                    selectionVisible: false, isUserScrolling: false)
        #expect(resumed == .bottom(14))
        #expect(scroll.readingAnchor == nil)
    }

    @Test("Hiding clears list and rows; unseeded append is rejected")
    func hideAndUnseededAppend() {
        let feed = OutputDrawerFeed()
        let state = feed.state
        feed.send(OutputDrawerFixture.update(rows: [OutputDrawerFixture.row(1, text: "old")]))
        feed.send(Wire.StructuredList.hidden(surface: .output), replaceRows: 1)
        #expect(state.list.offer == 0)
        #expect(state.rows.isEmpty)

        // An append without a matching resident offer is rejected and leaves state hidden.
        feed.send(OutputDrawerFixture.update(offer: 42, rows: [OutputDrawerFixture.row(2)]), replaceRows: 2)
        #expect(state.list.offer == 0)
        #expect(state.rows.isEmpty)

        // The rejected append triggers core recovery, so the next valid state arrives as a keyframe.
        feed.send(
            OutputDrawerFixture.update(offer: 42, title: "Warnings", selected: 1, rows: [OutputDrawerFixture.row(1, text: "new")]),
            keyframe: true
        )
        #expect(state.list.title == "Warnings")
        #expect(state.rows.map(\.title) == ["new"])
    }

    @Test("SurfaceAction and SurfaceActionPayload compose cleanly for Output")
    func outboundPayloadComposition() {
        let action = StructuredListView.Action.triggerPayload(
            surface: .output, offer: 41, actionID: "scroll_away", rowID: 42, auxID: 5, payload: ""
        )
        #expect(
            FrontendActionComposition.outbound(action)
                == .surfaceActionPayload(surface: .structuredList(.output), offer: 41, actionID: "scroll_away", rowID: 42, auxID: 5, payload: "")
        )
    }
}
