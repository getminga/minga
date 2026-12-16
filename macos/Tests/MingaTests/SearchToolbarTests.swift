import MingaCore
import MingaProtocol
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import MingaUI

@Suite("Search session reconciliation")
@MainActor
struct SearchSessionReconciliationTests {
    @Test("delayed query and option echoes do not replace newer local input")
    func ignoresDelayedEcho() {
        let state = SearchState()
        state.update(active: true, matchCount: 1, currentIndex: 1, flags: 0, query: "", sessionID: 4, acknowledgedEditSeq: 0)

        let editA = state.recordQueryEdit("A")
        let editB = state.recordQueryEdit("B")
        let optionEdit = state.toggle(.wholeWord)

        #expect(editA?.sequence == 1)
        #expect(editB?.sequence == 2)
        #expect(optionEdit?.sequence == 3)
        state.update(active: true, matchCount: 10, currentIndex: 2, flags: SearchFlags.caseSensitive, query: "A", sessionID: 4, acknowledgedEditSeq: 1)

        #expect(state.query == "B")
        #expect(state.wholeWord)
        #expect(!state.caseSensitive)
        #expect(state.latestSentSequence == 3)
    }

    @Test("an old session echo cannot replace a reopened session")
    func ignoresOldSession() {
        let state = SearchState()
        state.update(active: true, matchCount: 1, currentIndex: 1, flags: 0, query: "old", sessionID: 8, acknowledgedEditSeq: 0)
        _ = state.recordQueryEdit("unacknowledged local edit")
        state.update(active: true, matchCount: 2, currentIndex: 1, flags: SearchFlags.regex, query: "new", sessionID: 9, acknowledgedEditSeq: 0)
        state.update(active: true, matchCount: 99, currentIndex: 9, flags: SearchFlags.caseSensitive, query: "stale", sessionID: 8, acknowledgedEditSeq: 4)

        #expect(state.sessionID == 9)
        #expect(state.query == "new")
        #expect(state.regex)
        #expect(!state.caseSensitive)
    }

    @Test("acknowledgement installs authoritative Unicode query and match counters")
    func acceptsAcknowledgement() {
        let state = SearchState()
        state.update(active: true, matchCount: 0, currentIndex: 0, flags: 0, query: "", sessionID: 2, acknowledgedEditSeq: 0)
        let edit = state.recordQueryEdit("茶🙂")
        state.update(active: true, matchCount: 3, currentIndex: 2, flags: SearchFlags.regex, query: "茶🙂", sessionID: 2, acknowledgedEditSeq: edit?.sequence ?? 0)

        #expect(state.query == "茶🙂")
        #expect(state.matchCount == 3)
        #expect(state.currentIndex == 2)
        #expect(state.regex)
    }

    @Test("marked text stays local until IME commit")
    func preservesMarkedTextUntilCommit() {
        let state = SearchState()
        state.update(active: true, matchCount: 0, currentIndex: 0, flags: 0, query: "", sessionID: 5, acknowledgedEditSeq: 0)
        let recorder = LocalActionRecorder<SearchQueryField.Action>()
        let style = InlineEditFieldStyle(textColor: .white, selectionBackgroundColor: .blue, selectionForegroundColor: .white, insertionPointColor: .blue)
        let coordinator = SearchQueryField.Coordinator(searchState: state, sendAction: recorder.handler, style: style)
        let field = SearchNSTextField()
        field.isEditable = true
        let editor = NSTextView()

        field.stringValue = "に"
        editor.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        coordinator.handleTextChange(field: field, editor: editor)
        #expect(recorder.actions.isEmpty)
        #expect(state.query == "")

        editor.unmarkText()
        field.stringValue = "日本🙂"
        coordinator.handleTextChange(field: field, editor: editor)

        #expect(recorder.actions == [.query(sessionID: 5, editSequence: 1, query: "日本🙂", flags: 0)])
        #expect(state.query == "日本🙂")
    }

    @Test("wire limit and UTF-16 selection clamp are exact")
    func wireLimitAndSelectionClamp() {
        #expect(SearchState.queryFitsWire(String(repeating: "a", count: Int(UInt16.max))))
        #expect(!SearchState.queryFitsWire(String(repeating: "🙂", count: 16_384)))
        #expect(SearchState.clampSelection(NSRange(location: 9, length: 4), to: "a🙂") == NSRange(location: 3, length: 0))
    }

    /// Commits `searchState` bytes in a keyframe through the shared Rust core, which owns `gui_search_state`, and returns the shell's search state and the dispatcher.
    private func commitSearchState(_ bytes: Data) -> (SearchState, CommandDispatcher) {
        let gui = GUIState()
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: bytes)
        return (gui.searchState, dispatcher)
    }

    @Test("a committed frame installs the complete authoritative search state from the core's chrome snapshot")
    func committedFrameCarriesCompleteState() throws {
        let (state, dispatcher) = commitSearchState(searchStateCommand(matchCount: 70_000, currentIndex: 65_536, status: .ready))
        #expect(dispatcher.lastCommittedFrameSeq == 1)
        #expect(state.visible)
        #expect(state.matchCount == 70_000)
        #expect(state.currentIndex == 65_536)
        #expect(state.caseSensitive && !state.wholeWord && !state.regex)
        #expect(state.query == "café")
        #expect(state.sessionID == 7)
        #expect(state.acknowledgedEditSeq == 3)
        #expect(state.status == .ready)
    }

    @Test("the committed state preserves exact counts across the former u16 boundary", arguments: [UInt32(65_535), UInt32(65_536), UInt32(70_000)])
    func committedStatePreservesWideCounts(count: UInt32) throws {
        let (state, _) = commitSearchState(searchStateCommand(matchCount: count, currentIndex: count, status: .ready))
        #expect(state.matchCount == count)
        #expect(state.currentIndex == count)
    }

    @Test("every search status survives the core and native reconciliation", arguments: [SearchStatus.ready, .loading, .rebuilding, .failed])
    func preservesStatuses(status: SearchStatus) throws {
        let (state, _) = commitSearchState(searchStateCommand(matchCount: 4, currentIndex: 2, status: status))
        #expect(state.status == status)
    }

    @Test("a malformed status or a legacy u16 payload refuses the frame and leaves the search state alone")
    func rejectsIncompatiblePayloads() {
        var malformedStatus = searchStateCommand(matchCount: 4, currentIndex: 2, status: .ready)
        malformedStatus[malformedStatus.count - 1] = 4

        let legacyPayload = Data([1, 0, 4, 0, 2, 0, 0, 0, 0, 0, 0, 0, 7, 0, 0, 0, 3])
        var legacy = Data([OP_GUI_SEARCH_STATE, 0, UInt8(legacyPayload.count)])
        legacy.append(legacyPayload)

        for bytes in [malformedStatus, legacy] {
            let (state, dispatcher) = commitSearchState(bytes)
            #expect(dispatcher.lastCommittedFrameSeq == 0)
            #expect(!state.visible)
            #expect(state.matchCount == 0)
            #expect(state.query.isEmpty)
        }
    }

    private func searchStateCommand(matchCount: UInt32, currentIndex: UInt32, status: SearchStatus) -> Data {
        CoreFrameHarness.searchState(
            active: true, matchCount: matchCount, currentIndex: currentIndex, flags: SearchFlags.caseSensitive,
            query: "café", sessionID: 7, acknowledgedEditSeq: 3, status: status.rawValue
        )
    }
}
