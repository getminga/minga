import AppKit
import MingaProtocol
@testable import MingaUI
import SwiftUI
import Testing
import ViewInspector

@Suite("Tasks drawer presentation", .serialized)
@MainActor
struct TasksDrawerPresentationTests {
    private let approvalActions: [Wire.TasksDrawer.Hint] = [
        .init(key: "y", label: "Allow once"),
        .init(key: "a", label: "Always for this session"),
        .init(key: "t", label: "This turn"),
        .init(key: "n", label: "Deny"),
        .init(key: "=", label: "Show diff"),
        .init(key: "↩", label: "Open conversation")
    ]

    private func requestRow(offer: UInt64 = 81,
                            summary: String = "Create test/minga_agent/usage_limit_test.exs +86") -> Wire.TasksDrawer.Row {
        .init(id: "request", depth: 0, isLastChild: false, isSelected: true, state: .needsYou,
              title: "Add tests for the usage-limit classifier", words: "Needs you · wants to change a file",
              age: "2m", detail: [summary], actions: approvalActions, approvalOffer: offer)
    }

    private var rows: [Wire.TasksDrawer.Row] {
        [
            requestRow(),
            .init(id: "working", depth: 0, isLastChild: false, isSelected: false, state: .working,
                  title: "Show the plan limit instead of rate limited", words: "Editing chrome_state.ex · step 2 of 3",
                  age: "4m", detail: [], actions: [.init(key: "i", label: "Inspect"), .init(key: "↩", label: "Open")]),
            .init(id: "waiting", depth: 0, isLastChild: false, isSelected: false, state: .waiting,
                  title: "Refactor the picker sources", words: "Waiting · retry in 40 s",
                  age: "9m", detail: [], actions: [.init(key: "r", label: "Retry now")]),
            .init(id: "failed", depth: 0, isLastChild: false, isSelected: false, state: .failed,
                  title: "Run the session test suite", words: "Failed · test run crashed",
                  age: "11m", detail: [], actions: [.init(key: "o", label: "Output")]),
            .init(id: "done", depth: 0, isLastChild: false, isSelected: false, state: .done,
                  title: "Update the docs for the Spine", words: "Done",
                  age: "12m", detail: [], actions: [.init(key: "↩", label: "Review")])
        ]
    }

    private func drawer(focused: Bool, rows: [Wire.TasksDrawer.Row]) -> Wire.TasksDrawer {
        .init(visible: true, focused: focused, name: "*minga-tasks*", title: "Agents", note: "",
              counts: [(.needsYou, 1), (.working, 1), (.waiting, 1), (.failed, 1), (.done, 1)],
              hints: [.init(key: "j/k", label: "move"), .init(key: "↩", label: "open"), .init(key: "c", label: "new agent"),
                      .init(key: "x", label: "stop"), .init(key: "q", label: "close")],
              rows: rows, keyOffer: focused ? 81 : 0)
    }

    @Test("Wide task rows share title and state starts and trailing ages; compact controls wrap without clipping",
          arguments: [CGFloat(1440), 420])
    func rowColumnsAndControls(width: CGFloat) throws {
        let recorder = AnatomyPartRecorder()
        AnatomyPartRecorder.shared = recorder
        defer { AnatomyPartRecorder.shared = nil }
        let state = TasksDrawerState(drawer: drawer(focused: true, rows: rows))
        let host = NSHostingView(rootView: TasksDrawerView(state: state, sendAction: nil, availableHeight: 1500)
            .environment(\.themeColors, PreviewFixtures.theme()))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        let parts = recorder.frames
        let titles = parts.filter { $0.name == "listRow.title" }
        let words = parts.filter { $0.name == "listRow.meta" }
        let ages = parts.filter { $0.name == "listRow.age" }
        let controls = parts.filter { $0.name == "listRow.action" }
        #expect(Set(titles.compactMap(\.text)) == Set(rows.map(\.title)))
        #expect(Set(words.compactMap(\.text)) == Set(rows.map(\.words)))
        #expect(Set(ages.compactMap(\.text)) == Set(rows.map(\.age)))
        #expect(Set(controls.compactMap(\.text)) == Set(rows.flatMap(\.actions).map { "\($0.label) \($0.key)" }))
        #expect(controls.count == rows.flatMap(\.actions).count)
        let request = try #require(parts.first { $0.name == "listRow.request" })
        let firstTitle = try #require(titles.first)
        #expect(abs(request.frame.minX - firstTitle.frame.minX) < 1)
        let approvalLabels = Set(approvalActions.map { "\($0.label) \($0.key)" })
        let approvalControls = controls.filter { approvalLabels.contains($0.text ?? "") }
        let firstAction = try #require(approvalControls.first)
        #expect(abs(firstAction.frame.minX - firstTitle.frame.minX) < 1)
        #expect(firstAction.frame.minY >= request.frame.maxY)
        #expect(controls.allSatisfy {
            $0.frame.minX >= 0 && $0.frame.maxX <= width + 1 && $0.frame.maxY <= 600
                && $0.frame.height >= ListDrawerMetrics.pillHeight
        })
        #expect(words.allSatisfy { $0.frame.width > Typography.Step.small.rawValue * 4 })
        #expect(ages.allSatisfy { abs($0.frame.maxX - (width - ListDrawerMetrics.sideInset)) < 1 })
        if width > 1000 {
            #expect(titles.allSatisfy { abs($0.frame.minX - firstTitle.frame.minX) < 1 })
            let firstWords = try #require(words.first)
            #expect(words.allSatisfy { abs($0.frame.minX - firstWords.frame.minX) < 1 })
            #expect(approvalControls.allSatisfy { abs($0.frame.midY - firstAction.frame.midY) < 1 })
        } else {
            #expect(approvalControls.contains { $0.frame.minY > firstAction.frame.maxY })
        }
        let drawerHeader = try #require(parts.first { $0.name == "drawer.header" })
        #expect(abs(drawerHeader.frame.height - ListDrawerMetrics.headerHeight) < 1)
        let drawerTitles = parts.filter { $0.name == "drawer.title" }
        #expect(drawerTitles.map(\.text) == ["Agents"])
        let rowFrames = parts.filter { $0.name == "listRow" }
        #expect(rowFrames.allSatisfy { $0.frame.height >= ListDrawerMetrics.rowHeight - 0.5 })
    }

    @Test("Quickfix drawer shares the 42pt header, 32pt rows, 16pt insets, and omits the raw buffer prefix")
    func quickfixDrawerParity() throws {
        let recorder = AnatomyPartRecorder()
        AnatomyPartRecorder.shared = recorder
        defer { AnatomyPartRecorder.shared = nil }
        let drawer = Wire.StructuredList(
            surface: .quickfix, offer: 7, focused: true, flags: [.selectionOnlyWhenFocused, .showCurrentArrow],
            selectedID: 1, currentID: 1,
            title: "Quickfix 2 · from :Minga review",
            hints: [
                .init(key: "↩", label: "jump"),
                .init(key: "]q [q", label: "next / prev"),
                .init(key: "q", label: "close", actionID: "close", accessibilityLabel: "Close Quickfix")
            ],
            empty: nil,
            rows: [
                .init(id: 1, tone: .accent, flags: [.titleAccent, .titleTruncateHead], title: "lib/a.ex:12", subtitle: "replaced 1 line with 3"),
                .init(id: 2, tone: .accent, flags: [.titleAccent, .titleTruncateHead], title: "lib/b.ex:40", subtitle: "added 2 lines")
            ]
        )
        let state = StructuredListState(surface: .quickfix)
        state.update(drawer)
        let host = NSHostingView(rootView: StructuredListView(state: state, sendAction: nil, availableHeight: 900)
            .environment(\.themeColors, PreviewFixtures.theme()))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1000, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        let parts = recorder.frames
        let header = try #require(parts.first { $0.name == "drawer.header" })
        #expect(abs(header.frame.height - ListDrawerMetrics.headerHeight) < 1)
        let titlePart = try #require(parts.first { $0.name == "drawer.title" })
        #expect(titlePart.text == "Quickfix 2 · from :Minga review")
        #expect(abs(titlePart.frame.minX - ListDrawerMetrics.sideInset) < 1)
        let rowFrames = parts.filter { $0.name == "listRow" }
        #expect(rowFrames.count == 2)
        #expect(rowFrames.allSatisfy { $0.frame.height >= ListDrawerMetrics.rowHeight - 0.5 })
    }

    @Test("Tasks diff and output views lay out consecutive monospaced lines at 18pt pitch",
          arguments: [Wire.TasksDrawer.View.output, .diff])
    func viewBodyLinePitch(viewMode: Wire.TasksDrawer.View) throws {
        let recorder = AnatomyPartRecorder()
        AnatomyPartRecorder.shared = recorder
        defer { AnatomyPartRecorder.shared = nil }
        let drawer = Wire.TasksDrawer(
            visible: true, focused: true,
            name: viewMode == .output ? "*minga-output*" : "*minga-approval*",
            title: viewMode == .output ? "Read only" : "Add tests",
            note: "",
            counts: [(.failed, 1)],
            hints: [.init(key: "q", label: "close")],
            rows: [],
            view: viewMode,
            viewTitle: "Line 1\nLine 2",
            viewLines: ["+line one", "+line two", "+line three"],
            viewLineNumbers: viewMode == .diff ? [1, 2, 3] : [],
            viewOffset: 0,
            prompt: "",
            empty: nil,
            keyOffer: 0
        )
        let state = TasksDrawerState(drawer: drawer)
        let host = NSHostingView(rootView: TasksDrawerView(state: state, sendAction: nil, availableHeight: 900)
            .environment(\.themeColors, PreviewFixtures.theme()))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1000, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        let partName = viewMode == .output ? "output.body" : "approval.body"
        let lines = recorder.frames.filter { $0.name == partName }
        #expect(lines.count == 3)
        for index in 1..<lines.count {
            let pitch = lines[index].frame.minY - lines[index - 1].frame.minY
            #expect(abs(pitch - ListDrawerMetrics.monoLineHeight) < 0.5,
                    "Expected \(ListDrawerMetrics.monoLineHeight)pt pitch, got \(pitch)pt")
        }
    }

    @Test("A long provider error cannot collapse the other task goals", arguments: [CGFloat(1440), 720])
    func longStatePreservesGoals(width: CGFloat) throws {
        var tasks = rows
        tasks[3] = .init(id: "failed", depth: 0, isLastChild: false, isSelected: false, state: .failed,
                         title: "Run the session test suite", words: "Failed · " + String(repeating: "provider error ", count: 40),
                         age: "11m", detail: [], actions: [.init(key: "o", label: "Output")])
        let recorder = AnatomyPartRecorder()
        AnatomyPartRecorder.shared = recorder
        defer { AnatomyPartRecorder.shared = nil }
        let state = TasksDrawerState(drawer: drawer(focused: true, rows: tasks))
        let host = NSHostingView(rootView: TasksDrawerView(state: state, sendAction: nil, availableHeight: 1500)
            .environment(\.themeColors, PreviewFixtures.theme()))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        // The selected goal wraps to its own lines, so measure an unselected goal, which keeps one line at the column width.
        let title = try #require(recorder.frames.first { $0.name == "listRow.title" && $0.text == tasks[1].title })
        #expect(title.frame.width >= min(200, width * 0.23))
        let controls = recorder.frames.filter { $0.name == "listRow.action" }
        #expect(controls.count == tasks.flatMap(\.actions).count)
        #expect(controls.allSatisfy { $0.frame.maxX <= width + 1 })
    }

    @Test("Compact approval buttons send their drawn offer, and a retained control cannot claim its replacement was drawn")
    func compactControlActivation() async throws {
        let original = requestRow()
        let replacement = requestRow(offer: 82, summary: "Edit test/minga_agent/replacement_test.exs +4")
        let presentation = ApprovalKeyboardPresentation()
        let sink = Actions()
        let theme = PreviewFixtures.theme()
        func rowView(_ row: Wire.TasksDrawer.Row) -> some View {
            TasksDrawerRowView(row: row, columns: TasksDrawerColumns(rows: [row], width: 420), focused: true,
                               sendAction: { sink.values.append($0) }, requestPresentation: presentation)
                .environment(\.themeColors, theme)
        }
        let originalView = rowView(original)
        let host = NSHostingView(rootView: originalView)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 420, height: 360),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }

        func awaitDraw(_ offer: UInt64) async throws {
            for _ in 0..<10 {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if presentation.visibleOffer == offer { return }
                await Task.yield()
            }
            try #require(presentation.visibleOffer == offer)
        }

        // Exercise the real SwiftUI Button activations instead of injecting NSWindow mouse events in
        // an XCTest host. rowColumnsAndControls checks their mounted geometry; minga-drive checks
        // pointer delivery in the running editor. The request witness here comes from the real draw.
        try await awaitDraw(81)
        let retained = try originalView.inspect().findAll(ViewType.Button.self)
        #expect(try retained.map { try $0.accessibilityLabel().string() } == approvalActions.map(\.label))
        for button in retained { try button.tap() }
        let originalActions = approvalActions.map {
            TasksDrawerView.Action.rowAction(rowID: original.id, action: $0.key, offer: 81, targetVisible: true)
        }
        #expect(sink.values == originalActions)

        // Commit another request on the same task, with the same labels. The old buttons must not
        // substitute its offer or claim the old request is still visible.
        let replacementView = rowView(replacement)
        host.rootView = replacementView
        try await awaitDraw(82)
        for button in retained { try button.tap() }
        let staleActions = approvalActions.map {
            TasksDrawerView.Action.rowAction(rowID: original.id, action: $0.key, offer: 81, targetVisible: false)
        }
        #expect(sink.values == originalActions + staleActions)

        let fresh = try replacementView.inspect().findAll(ViewType.Button.self)
        #expect(try fresh.map { try $0.accessibilityLabel().string() } == approvalActions.map(\.label))
        for button in fresh { try button.tap() }
        let freshActions = approvalActions.map {
            TasksDrawerView.Action.rowAction(rowID: replacement.id, action: $0.key, offer: 82, targetVisible: true)
        }
        #expect(sink.values == originalActions + staleActions + freshActions)
    }

    @Test("Multi-line detail requires every line to fit before marking the approval offer visible")
    func multiLineDetailVisibilityRequiresAllLinesInViewport() async throws {
        let moveRow = Wire.TasksDrawer.Row(
            id: "move-request",
            depth: 0,
            isLastChild: false,
            isSelected: true,
            state: .needsYou,
            title: "Move conversation to project",
            words: "Needs you · wants to move chat",
            age: "1m",
            detail: [
                "/Users/example/projects/acme",
                "New project directory",
                "Will create and initialize with git init"
            ],
            actions: [.init(key: "y", label: "Allow once"), .init(key: "n", label: "Deny")],
            approvalOffer: 91
        )
        let model = drawer(focused: true, rows: [moveRow])
        let state = TasksDrawerState(drawer: model)
        let sink = Actions()
        let theme = PreviewFixtures.theme()
        let recorder = AnatomyPartRecorder()
        AnatomyPartRecorder.shared = recorder
        defer { AnatomyPartRecorder.shared = nil }

        func drawerView(availableHeight: CGFloat) -> some View {
            TasksDrawerView(state: state, sendAction: { sink.values.append($0) }, availableHeight: availableHeight)
                .environment(\.themeColors, theme)
        }

        // Start tall so RetainListDrawerViewport keeps scroll at top and every detail line fits.
        let host = NSHostingView(rootView: drawerView(availableHeight: 800))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 720, height: 320),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }

        for _ in 0..<10 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            if state.requestPresentation.visibleOffer == 91 { break }
            await Task.yield()
        }
        #expect(state.requestPresentation.visibleOffer == 91)

        let tallButtons = try drawerView(availableHeight: 800).inspect().findAll(ViewType.Button.self)
        let tallAllowOnce = try #require(tallButtons.first { (try? $0.accessibilityLabel().string()) == "Allow once" })
        try tallAllowOnce.tap()
        #expect(sink.values.last == .rowAction(rowID: "move-request", action: "y", offer: 91, targetVisible: true))

        // Measure line 0 vs last line in the tall drawer, then resize to sit cleanly between them
        // so line 0 remains fully inside the scroll viewport while the creation-status line is clipped below it.
        let tallHeader = try #require(recorder.frames.last { $0.name == "drawer.header" })
        let tallDetails = recorder.frames.filter { $0.name == "listRow.request" }
        #expect(tallDetails.count >= 3)
        let line0 = tallDetails[tallDetails.count - 3]
        let lastLine = tallDetails[tallDetails.count - 1]
        let clippedHeight = max(
            ceil((line0.frame.maxY + lastLine.frame.maxY) / 2.0),
            ListDrawerMetrics.minimumHeight
        )
        let clippedAvailableHeight = ceil(clippedHeight / ListDrawerMetrics.defaultShare)

        let shortRecorder = AnatomyPartRecorder()
        AnatomyPartRecorder.shared = shortRecorder
        window.setContentSize(NSSize(width: 720, height: clippedHeight))
        host.rootView = drawerView(availableHeight: clippedAvailableHeight)
        for _ in 0..<10 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            await Task.yield()
        }

        let shortDrawer = try #require(shortRecorder.frames.last { $0.name == "drawer" })
        #expect(tallHeader.frame.maxY <= line0.frame.minY)
        #expect(line0.frame.maxY <= shortDrawer.frame.maxY + 0.5)
        #expect(lastLine.frame.maxY > shortDrawer.frame.maxY + 0.5)
        #expect(state.requestPresentation.visibleOffer == nil)

        let shortButtons = try drawerView(availableHeight: clippedAvailableHeight).inspect().findAll(ViewType.Button.self)
        let allowOnce = try #require(shortButtons.first { (try? $0.accessibilityLabel().string()) == "Allow once" })
        try allowOnce.tap()
        #expect(sink.values.last == .rowAction(rowID: "move-request", action: "y", offer: 91, targetVisible: false))
    }

    @Test("Diff view keeps the pinned bottom prompt actionable when the header scrolls away, and gates empty-prompt diffs on the header")
    func diffViewWithPromptUsesPinnedPromptViewportProbe() async throws {
        let moveDiffModel = Wire.TasksDrawer(
            visible: true,
            focused: true,
            name: "*minga-approval*",
            title: "Move conversation to project",
            note: "",
            counts: [(.needsYou, 1)],
            hints: [.init(key: "y", label: "Allow once"), .init(key: "n", label: "Deny")],
            rows: [],
            view: .diff,
            viewTitle: "Needs you · Move conversation to project\n/Users/example/projects/acme\nWill create and initialize with git init",
            viewLines: (1...40).map { "+line \($0)" },
            viewLineNumbers: Array(1...40),
            viewOffset: 0,
            prompt: "Create and git init /Users/example/projects/acme, then move chat?",
            empty: nil,
            keyOffer: 92
        )
        let state = TasksDrawerState(drawer: moveDiffModel)
        let sink = Actions()
        let theme = PreviewFixtures.theme()
        let recorder = AnatomyPartRecorder()
        AnatomyPartRecorder.shared = recorder
        defer { AnatomyPartRecorder.shared = nil }

        func drawerView(availableHeight: CGFloat, targetState: TasksDrawerState) -> some View {
            TasksDrawerView(state: targetState, sendAction: { sink.values.append($0) }, availableHeight: availableHeight)
                .environment(\.themeColors, theme)
        }

        // Shrink the drawer so the scrollable approval header overflows the viewport while the
        // pinned bottom prompt stays fully visible: the offer must remain actionable (`targetVisible: true`).
        let host = NSHostingView(rootView: drawerView(availableHeight: 800, targetState: state))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 720, height: 320),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }

        for _ in 0..<10 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            if state.requestPresentation.visibleOffer == 92 { break }
            await Task.yield()
        }
        #expect(state.requestPresentation.visibleOffer == 92)

        let tallHeader = try #require(recorder.frames.last { $0.name == "drawer.header" })
        let tallPrompt = try #require(recorder.frames.last { $0.name == "drawer.prompt" })
        let approvalTargets = recorder.frames.filter { $0.name == "approval.target" }
        #expect(approvalTargets.count >= 2)
        let firstTarget = approvalTargets[approvalTargets.count - 2]
        let lastTarget = approvalTargets[approvalTargets.count - 1]
        let scrollViewportMid = ceil((firstTarget.frame.maxY + lastTarget.frame.maxY) / 2.0) - tallHeader.frame.maxY
        let clippedHeight = max(
            tallHeader.frame.height + scrollViewportMid + tallPrompt.frame.height,
            ListDrawerMetrics.minimumHeight
        )
        let clippedAvailableHeight = ceil(clippedHeight / ListDrawerMetrics.defaultShare)

        let shortPromptState = TasksDrawerState(drawer: moveDiffModel)
        let shortPromptRecorder = AnatomyPartRecorder()
        AnatomyPartRecorder.shared = shortPromptRecorder
        let shortPromptHost = NSHostingView(
            rootView: drawerView(availableHeight: clippedAvailableHeight, targetState: shortPromptState)
        )
        let shortPromptWindow = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 720, height: clippedHeight),
                                         styleMask: [.borderless], backing: .buffered, defer: false)
        shortPromptWindow.contentView = shortPromptHost
        shortPromptWindow.makeKeyAndOrderFront(nil)
        defer { shortPromptWindow.orderOut(nil); shortPromptWindow.contentView = nil }

        for _ in 0..<10 {
            shortPromptHost.layoutSubtreeIfNeeded()
            shortPromptWindow.displayIfNeeded()
            if shortPromptState.requestPresentation.visibleOffer == 92 { break }
            await Task.yield()
        }

        let shortPrompt = try #require(shortPromptRecorder.frames.last { $0.name == "drawer.prompt" })
        let shortLastTarget = try #require(shortPromptRecorder.frames.filter { $0.name == "approval.target" }.last)
        #expect(shortPrompt.frame.height > 0)
        #expect(shortLastTarget.frame.maxY > shortPrompt.frame.minY + 0.5)
        #expect(shortPromptState.requestPresentation.visibleOffer == 92)

        let allowOnceButtons = try drawerView(availableHeight: clippedAvailableHeight, targetState: shortPromptState)
            .inspect()
            .findAll(ViewType.Button.self)
        let allowOnce = try #require(allowOnceButtons.first { (try? $0.accessibilityLabel().string()) == "Allow once" })
        try allowOnce.tap()
        #expect(sink.values.last == .rowAction(rowID: "", action: "y", offer: 92, targetVisible: true))

        // When a diff has NO prompt, clipping the approval header itself withholds the offer.
        let emptyPromptHeight = ListDrawerMetrics.minimumHeight
        let emptyPromptAvailableHeight = ceil(emptyPromptHeight / ListDrawerMetrics.defaultShare)
        let emptyPromptDiff = Wire.TasksDrawer(
            visible: true,
            focused: true,
            name: "*minga-approval*",
            title: "Move conversation to project",
            note: "",
            counts: [(.needsYou, 1)],
            hints: [.init(key: "y", label: "Allow once"), .init(key: "n", label: "Deny")],
            rows: [],
            view: .diff,
            viewTitle: "Needs you · Move conversation to project\n/Users/example/projects/acme\nLine 3\nLine 4\nLine 5\nWill create and initialize with git init",
            viewLines: (1...40).map { "+line \($0)" },
            viewLineNumbers: Array(1...40),
            viewOffset: 0,
            prompt: "",
            empty: nil,
            keyOffer: 93
        )
        let emptyPromptState = TasksDrawerState(drawer: emptyPromptDiff)
        let emptyPromptHost = NSHostingView(
            rootView: drawerView(availableHeight: emptyPromptAvailableHeight, targetState: emptyPromptState)
        )
        let emptyPromptWindow = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 720, height: emptyPromptHeight),
                                         styleMask: [.borderless], backing: .buffered, defer: false)
        emptyPromptWindow.contentView = emptyPromptHost
        emptyPromptWindow.makeKeyAndOrderFront(nil)
        defer { emptyPromptWindow.orderOut(nil); emptyPromptWindow.contentView = nil }

        for _ in 0..<10 {
            emptyPromptHost.layoutSubtreeIfNeeded()
            emptyPromptWindow.displayIfNeeded()
            await Task.yield()
        }
        #expect(emptyPromptState.requestPresentation.visibleOffer == nil)
    }

    @Test("Tasks focus dims the source without changing its frame or mouse recipient")
    func focusDimmingDoesNotMoveOrShieldSource() throws {
        func editorFrame(drawer: Wire.TasksDrawer) throws -> CGRect {
            let gui = GUIState()
            gui.tasksDrawerState.update(drawer)
            let marker = NSView()
            let recorder = AnatomyPartRecorder()
            AnatomyPartRecorder.shared = recorder
            defer { AnatomyPartRecorder.shared = nil }
            let root = ContentView(gui: gui, encoder: { nil }, editorGeometry: { .preview }, chrome: .preview,
                                   onAgentChatVisibleChange: { _ in }) {
                SourceSurface(view: marker)
            }
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 700),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            let host = NSHostingView(rootView: root)
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded()
            let frame = marker.convert(marker.bounds, to: host)
            let point = host.convert(NSPoint(x: frame.midX, y: frame.midY), to: host.superview)
            let hit = try #require(host.hitTest(point))
            #expect(hit === marker || (hit !== host && marker.isDescendant(of: hit)))
            let dims = recorder.frames.filter { $0.name == "editor.tasksDimming" }
            #expect(dims.count == (drawer.visible && drawer.focused ? 1 : 0))
            if let dim = dims.first {
                #expect(abs(dim.frame.width - frame.width) < 1)
                #expect(abs(dim.frame.height - frame.height) < 1)
            }
            return frame
        }
        let focused = try editorFrame(drawer: drawer(focused: true, rows: rows))
        let unfocused = try editorFrame(drawer: drawer(focused: false, rows: rows))
        #expect(focused == unfocused)
        #expect(try editorFrame(drawer: .hidden).height > unfocused.height)
    }

    @Test("Compact header hints keep full action name and key for VoiceOver")
    func compactHeaderHintsRetainFullAccessibilityLabel() throws {
        let model = Wire.TasksDrawer(
            visible: true, focused: true, name: "*minga-tasks*", title: "Agents", note: "",
            counts: [(state: .working, count: 1)],
            hints: [
                .init(key: "j/k", label: "move"),
                .init(key: "↩", label: "open"),
                .init(key: "q", label: "close"),
            ],
            rows: []
        )
        let state = TasksDrawerState()
        state.update(model)
        let body = try TasksDrawerView(state: state, sendAction: nil, availableHeight: 600)
            .environment(\.themeColors, ThemeColors())
            .inspect()
        // ViewThatFits renders both wide (showLabel=true) and compact (showLabel=false) header lines; both must keep the full label.
        let moveParts = body.findAll { (try? $0.accessibilityLabel().string()) == "move j/k" }
        let openParts = body.findAll { (try? $0.accessibilityLabel().string()) == "open ↩" }
        #expect(moveParts.count >= 2)
        #expect(openParts.count >= 2)
    }

    @Test("Small state ink and selection remain readable on dark and light raised panels")
    func readableSelectionAndStateInk() throws {
        for (panel, text, tint, state) in [(0x414559, 0xC6D0F5, 0x8CAAEE, 0xEF9F76),
                                          (0xCCD0DA, 0x4C4F69, 0x1E66F5, 0x7C7F93)] {
            let theme = ThemeColors()
            theme.popupBg = rgb(panel)
            theme.popupFg = rgb(text)
            theme.accent = rgb(tint)
            let preferred = rgb(state)
            let resolved = TasksDrawerColors.readable(preferred, on: theme.popupBg, fallback: theme.popupFg)
            #expect(TasksDrawerColors.contrast(resolved, theme.popupBg) >= 4.5)
            let active = try composite(TasksDrawerColors.selection(theme, focused: true), over: theme.popupBg)
            let inactive = try composite(TasksDrawerColors.selection(theme, focused: false), over: theme.popupBg)
            #expect(TasksDrawerColors.contrast(theme.popupFg, active) >= 4.5)
            #expect(TasksDrawerColors.contrast(theme.popupFg, inactive) >= 4.5)
            #expect(TasksDrawerColors.contrast(active, inactive) > 1)
        }
    }

    @Test("Column measurement matches reference widths for empty, box-drawing, multiline, whitespace, and combining text")
    func columnMeasurementUsesCoreTextWidths() {
        let bodyFont = NSFont.systemFont(ofSize: Typography.Step.body.rawValue)
        let monoFont = NSFont.monospacedSystemFont(ofSize: Typography.Step.body.rawValue, weight: .semibold)
        let actionKeyFont = NSFont.monospacedSystemFont(ofSize: Typography.Step.small.rawValue, weight: .semibold)
        func reference(_ text: String, font: NSFont) -> CGFloat {
            ceil((text as NSString).size(withAttributes: [.font: font]).width)
        }

        #expect(TasksDrawerColumns.measure("", attributes: TasksDrawerColumns.bodyAttributes) == 0)
        let samples = [
            "Working", "1m", "Retry", "foo  ", "e\u{0301}",
            "line1\nline1", "line1\r\nlonger line2", "line1\rlonger line2",
            "first\u{000B}longer second",
            "foo\nbar  ", "foo  \nbar", "foo  \n", "foo\nbar  \n", "foo\nbar\t", "foo\n   ", "foo\r\nbar  ", "foo\u{000B}bar  ",
            "Failed · \t\nرؤية رؤية   ", "Failed · \t\nرؤية", "Failed · \t\nfoo",
            "Failed · \t\u{2028}رؤية   ", "Failed · \t\u{000C}رؤية   ", "Failed · \t\u{0085}رؤية   ", "Failed · \t\u{2029}رؤية   ",
            "Failed · \t\n\u{200F}run", "Failed · \t\u{2028}\u{200F}run", "Failed · \t\n123 رؤية", "Failed · \t\n\u{200E}رؤية",
            "Failed · \t\n\u{202E}retry\u{202C}", "Failed · \u{2028}\tرؤية",
            "Failed · \nرؤية\t\t\u{2028}a", "Failed · \t\n\u{2028}رؤية", "Failed · \t\n \u{2028}رؤية",
            "foo  \nرؤية", "foo رؤية   ", "שלום  \nfoo", "שלום  \nשלום", "שלום  ",
            "\u{200F}run   ", "\u{200E}رؤية   ", "\u{061C}run   ", "123 \u{200F}run   ",
        ]
        for sample in samples {
            #expect(TasksDrawerColumns.measure(sample, attributes: TasksDrawerColumns.bodyAttributes) == reference(sample, font: bodyFont))
        }
        #expect(TasksDrawerColumns.measure("first\u{000B}longer second", attributes: TasksDrawerColumns.bodyAttributes) > TasksDrawerColumns.measure("longer second", attributes: TasksDrawerColumns.bodyAttributes))
        #expect(TasksDrawerColumns.measure("foo\nbar  ", attributes: TasksDrawerColumns.bodyAttributes) == TasksDrawerColumns.measure("foo", attributes: TasksDrawerColumns.bodyAttributes))
        #expect(TasksDrawerColumns.measure("foo  \nbar", attributes: TasksDrawerColumns.bodyAttributes) == TasksDrawerColumns.measure("foo  ", attributes: TasksDrawerColumns.bodyAttributes))

        let rtlFailedRow = Wire.TasksDrawer.Row(
            id: "rtl-failed", depth: 0, isLastChild: false, isSelected: false,
            state: .failed, title: "Task", words: "Failed · \t\nرؤية رؤية   ",
            age: "1m", detail: [], actions: [.init(key: "o", label: "Output")]
        )
        let rtlColumns = TasksDrawerColumns(rows: [rtlFailedRow], width: 280)
        #expect(rtlColumns.inlineActions)
        #expect(!rtlColumns.stacked)

        let lineSeparatorRow = Wire.TasksDrawer.Row(
            id: "ls-rtl", depth: 0, isLastChild: false, isSelected: false,
            state: .failed, title: "Task", words: "Failed · \t\u{2028}رؤية   ",
            age: "1m", detail: [], actions: [.init(key: "o", label: "Output")]
        )
        let lineSeparatorColumns = TasksDrawerColumns(rows: [lineSeparatorRow], width: 280)
        #expect(!lineSeparatorColumns.inlineActions)
        #expect(!lineSeparatorColumns.stacked)

        let rlmRow = Wire.TasksDrawer.Row(
            id: "rlm-rtl", depth: 0, isLastChild: false, isSelected: false,
            state: .failed, title: "Task", words: "Failed · \t\n\u{200F}run",
            age: "1m", detail: [], actions: [.init(key: "o", label: "Output")]
        )
        let rlmColumns = TasksDrawerColumns(rows: [rlmRow], width: 280)
        #expect(rlmColumns.inlineActions)
        #expect(!rlmColumns.stacked)

        let overrideRow = Wire.TasksDrawer.Row(
            id: "rlo-override", depth: 0, isLastChild: false, isSelected: false,
            state: .failed, title: "Task", words: "Failed · \t\n\u{202E}retry\u{202C}",
            age: "1m", detail: [], actions: [.init(key: "o", label: "Output")]
        )
        let overrideColumns = TasksDrawerColumns(rows: [overrideRow], width: 280)
        #expect(!overrideColumns.inlineActions)
        #expect(!overrideColumns.stacked)

        let lineTabRow = Wire.TasksDrawer.Row(
            id: "ls-tab-rtl", depth: 0, isLastChild: false, isSelected: false,
            state: .failed, title: "Task", words: "Failed · \u{2028}\tرؤية",
            age: "1m", detail: [], actions: [.init(key: "o", label: "Output")]
        )
        let lineTabColumns = TasksDrawerColumns(rows: [lineTabRow], width: 276)
        #expect(!lineTabColumns.inlineActions)
        #expect(!lineTabColumns.stacked)

        let softBreakRTLRow = Wire.TasksDrawer.Row(
            id: "soft-break-rtl", depth: 0, isLastChild: false, isSelected: false,
            state: .failed, title: "Task", words: "Failed · \nرؤية\t\t\u{2028}a",
            age: "1m", detail: [], actions: [.init(key: "o", label: "Output")]
        )
        let softBreakRTLColumns = TasksDrawerColumns(rows: [softBreakRTLRow], width: 280)
        #expect(softBreakRTLColumns.inlineActions)
        #expect(!softBreakRTLColumns.stacked)

        let emptyBeforeRTLRow = Wire.TasksDrawer.Row(
            id: "empty-before-rtl", depth: 0, isLastChild: false, isSelected: false,
            state: .failed, title: "Task", words: "Failed · \t\n\u{2028}رؤية",
            age: "1m", detail: [], actions: [.init(key: "o", label: "Output")]
        )
        let emptyBeforeRTLColumns = TasksDrawerColumns(rows: [emptyBeforeRTLRow], width: 280)
        #expect(!emptyBeforeRTLColumns.inlineActions)
        #expect(!emptyBeforeRTLColumns.stacked)
        #expect(TasksDrawerColumns.measure("└─", attributes: TasksDrawerColumns.monoAttributes) == reference("└─", font: monoFont))
        #expect(TasksDrawerColumns.measure("r", attributes: TasksDrawerColumns.actionKeyAttributes) == reference("r", font: actionKeyFont))

        let single = TasksDrawerColumns.measure("line1", attributes: TasksDrawerColumns.bodyAttributes)
        #expect(TasksDrawerColumns.measure("line1\nline1", attributes: TasksDrawerColumns.bodyAttributes) == single)
        let longer = TasksDrawerColumns.measure("longer line2", attributes: TasksDrawerColumns.bodyAttributes)
        #expect(TasksDrawerColumns.measure("line1\r\nlonger line2", attributes: TasksDrawerColumns.bodyAttributes) == longer)

        let emptyAgeRow = Wire.TasksDrawer.Row(
            id: "empty-age", depth: 0, isLastChild: false, isSelected: false,
            state: nil, title: "Task", words: "", age: "", detail: [], actions: []
        )
        #expect(TasksDrawerColumns(rows: [emptyAgeRow], width: 400).ageWidth == 0)

        let actionRow = Wire.TasksDrawer.Row(
            id: "task-1", depth: 1, isLastChild: false, isSelected: false,
            state: .working, title: "Task 1", words: "Working",
            age: "1m", detail: [], actions: [.init(key: "r", label: "Retry")]
        )
        let wide = TasksDrawerColumns(rows: [actionRow], width: 900)
        #expect(wide.branchWidth == reference("└─", font: monoFont))
        #expect(wide.ageWidth == reference("1m", font: bodyFont))
        #expect(wide.actionWidth == reference("Retry", font: bodyFont) + Spacing.md + reference("r", font: actionKeyFont))
        #expect(wide.inlineActions)
        #expect(!wide.stacked)
        let narrow = TasksDrawerColumns(rows: [actionRow], width: 120)
        #expect(narrow.stacked)
        #expect(!narrow.inlineActions)
        #expect(narrow.actionWidth == 0)
    }

    private func rgb(_ value: Int) -> Color {
        Color(red: Double((value >> 16) & 255) / 255, green: Double((value >> 8) & 255) / 255,
              blue: Double(value & 255) / 255)
    }

    private func composite(_ fill: Color, over background: Color) throws -> Color {
        let fg = try #require(NSColor(fill).usingColorSpace(.sRGB))
        let bg = try #require(NSColor(background).usingColorSpace(.sRGB))
        let alpha = fg.alphaComponent
        return Color(red: Double(fg.redComponent * alpha + bg.redComponent * (1 - alpha)),
                     green: Double(fg.greenComponent * alpha + bg.greenComponent * (1 - alpha)),
                     blue: Double(fg.blueComponent * alpha + bg.blueComponent * (1 - alpha)))
    }

    @MainActor
    private final class Actions {
        var values: [TasksDrawerView.Action] = []
    }

    private struct SourceSurface: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ nsView: NSView, context: Context) {}
    }
}
