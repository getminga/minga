import Foundation
import MingaCore
import MingaProtocol
import MingaRustCore
import MingaUI
import Testing

/// The core-backed window projection answers every query as the window Swift's row store published for the same bytes, on large windows of every store mode and after the deltas that move their rows. Each frame goes through `CoreFrameHarness`, so the core reads the `WindowWire` bytes Swift decoded.
@Suite("Core window projection parity")
@MainActor
struct CoreWindowProjectionParityTests {
    /// A document's rows as the BEAM would send them, with the source line each row is on worked out from the counts before it.
    struct Document {
        var rows: [(kind: GUIVisualRow.Kind, id: UInt64, text: String)]
        var hidden: [Range<Int>] = []
        var mode: ResidentRowStoreMode
        var anchor: (line: UInt32, offset: UInt16)
        var viewportRows: UInt16 = 40
        var epoch: UInt32 = 8

        var lineCount: UInt32 { rows.reduce(0) { $0 + UInt32(Self.count($1.kind)) } }

        static func count(_ kind: GUIVisualRow.Kind) -> Int {
            switch kind {
            case .normal: 1
            case .foldStart(let lines): Int(lines)
            case .virtualLine, .block, .wrapContinuation: 0
            }
        }

        /// The rows on their current lines: a counting row on the lines before it, any other row on its group's line.
        var visualRows: [GUIVisualRow] {
            var before = 0
            var groupLine = 0
            return rows.map { row in
                let count = Self.count(row.kind)
                if count > 0 { groupLine = before }
                before += count
                return GUIVisualRow(kind: row.kind, rowId: row.id, bufLine: UInt32(groupLine), contentHash: UInt32(truncatingIfNeeded: row.id &* 2_654_435_761), text: row.text, spans: [])
            }
        }

        var geometry: GUIPaneGeometry {
            let rect = GUICellRect(row: 0, col: 0, width: 80, height: viewportRows)
            return GUIPaneGeometry(
                windowId: 1, totalRect: rect, contentRect: rect, textRect: rect,
                gutterRect: GUICellRect(row: 0, col: 0, width: 0, height: viewportRows), clipRect: rect,
                viewport: GUIViewportSummary(
                    top: anchor.line, left: 0, rows: viewportRows, cols: 80, totalLines: lineCount,
                    visualRowOffset: UInt32(anchor.offset), totalVisualRows: UInt32(rows.count)
                ),
                gutterMetrics: GUIGutterMetrics(lineNumberWidth: 0, signColWidth: 0), hitRegions: []
            )
        }

        var scroll: GUIScrollPresentation {
            GUIScrollPresentation(
                windowId: 1, resetRequired: false, anchorTop: anchor.line, anchorLeft: 0, anchorVisualRowOffset: anchor.offset,
                visibleStartLine: anchor.line, visibleEndLine: min(anchor.line + UInt32(viewportRows), lineCount),
                overscanStartLine: 0, overscanEndLine: lineCount, contentEpoch: epoch, layoutGeneration: 1,
                isWrapped: mode == .residentWrapped || wrappedWindowed, bufferSequence: 1
            )
        }

        var wrappedWindowed = false

        var hiddenRows: HiddenRowRanges {
            HiddenRowRanges(ranges: hidden.map { (UInt32($0.lowerBound), UInt32($0.count)) })!
        }

        func content() throws -> GUIWindowContent {
            try GUIWindowContent(
                windowId: 1, fullRefresh: true, contentEpoch: epoch, cursorRow: 3, cursorCol: 2, cursorShape: .block,
                rowStoreMode: mode, rows: visualRows, selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
                paneGeometry: geometry, scrollPresentation: scroll, hiddenRows: hiddenRows
            )
        }

        /// The semantics keyframe a wrapped window needs: one guide run over every row.
        func semantics(revision: UInt32 = 1, splices: [GUIResidentRowSplice] = []) -> GUIResidentSemanticsUpdate {
            let count = UInt32(rows.count)
            let seed = splices.isEmpty
            return GUIResidentSemanticsUpdate(
                version: 1, mode: seed ? 0 : 1, windowId: 1, contentEpoch: epoch,
                baseRevision: seed ? 0 : revision - 1, revision: revision, targetRowRevision: revision,
                rowCount: count, firstRowId: rows.first?.id ?? 0, lastRowId: rows.last?.id ?? 0,
                cursor: GUIResidentCursor(eligible: true, row: 3, col: 2), cursorline: nil, selection: nil,
                tabWidth: 2, activeGuideCol: 0, guideCols: [], rowSplices: splices,
                guideReplacements: [GUIResidentGuideReplacement(start: 0, end: count, runs: [GUIResidentGuideRun(start: 0, end: count, level: 0)])],
                diagnostics: .replace([]), annotations: .replace([])
            )
        }

        /// This document after replacing `deleteCount` rows at `start` with `inserted`, and the A2 splice delta that does it.
        func splicing(at start: Int, deleteCount: Int, inserted: [(kind: GUIVisualRow.Kind, id: UInt64, text: String)], hidden: [Range<Int>]) -> (Document, GUIWindowRowsDelta) {
            var next = self
            next.rows.replaceSubrange(start..<(start + deleteCount), with: inserted)
            next.hidden = hidden
            let insertedRows = Array(next.visualRows[start..<(start + inserted.count)])
            let delta = GUIWindowRowsDelta(
                windowId: 1, contentEpoch: epoch, cursorVisible: true, cursorRow: 3, cursorCol: 2, cursorShape: .block, scrollLeft: 0,
                baseRowCount: UInt32(rows.count), resultRowCount: UInt32(next.rows.count),
                // A splice must delete or insert a row, so a frame that only changes the hidden rows sends none.
                rowSplices: deleteCount == 0 && inserted.isEmpty ? [] : [
                    GUIWindowRowSplice(startIndex: UInt32(start), deleteCount: UInt32(deleteCount), insertEntries: insertedRows.map { .full($0) }),
                ],
                selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [], lineAnnotations: [],
                paneGeometry: next.geometry, cursorline: nil, scrollPresentation: next.scroll, hiddenRows: next.hiddenRows
            )
            return (next, delta)
        }
    }

    /// An unwrapped resident document of `rows` rows: a leading virtual line, normal rows with virtual lines and blocks between them, closed folds whose rows are hidden, and an empty last line after a final newline.
    static func unwrapped(rows count: Int) -> Document {
        var rows: [(kind: GUIVisualRow.Kind, id: UInt64, text: String)] = []
        var hidden: [Range<Int>] = []
        var index = 0
        while rows.count < count - 1 {
            let id = UInt64(rows.count + 1)
            if rows.isEmpty {
                rows.append((.virtualLine, id, "above"))
            } else if index % 97 == 50 {
                // A closed fold: its header and the eight lines it hides.
                rows.append((.foldStart(sourceLines: 1), id, "fold \(index)"))
                let first = rows.count
                for offset in 0..<8 { rows.append((.normal, UInt64(rows.count + 1), "hidden \(index).\(offset)")) }
                hidden.append(first..<(first + 8))
            } else if index % 13 == 7 {
                rows.append((.virtualLine, id, "virtual \(index)"))
            } else if index % 29 == 3 {
                rows.append((.block, id, ""))
            } else {
                rows.append((.normal, id, index % 17 == 0 ? "" : "line \(index)"))
            }
            index += 1
        }
        rows.append((.normal, UInt64(rows.count + 1), ""))
        return Document(rows: rows, hidden: hidden, mode: .resident, anchor: (1_200, 0))
    }

    /// A wrapped resident document of `rows` rows: leading virtual and block rows, closed folds standing for several lines, wrapped lines with continuations and virtual lines between lines.
    static func wrapped(rows count: Int) -> Document {
        var rows: [(kind: GUIVisualRow.Kind, id: UInt64, text: String)] = [(.virtualLine, 1, "above"), (.block, 2, "")]
        var index = 0
        while rows.count < count {
            let id = UInt64(rows.count + 1)
            switch index % 11 {
            case 3: rows.append((.foldStart(sourceLines: UInt32(2 + index % 4)), id, "fold \(index)"))
            case 4, 5: rows.append((.wrapContinuation, id, "wrap \(index)"))
            case 7: rows.append((.virtualLine, id, "virtual \(index)"))
            default: rows.append((.normal, id, index % 19 == 0 ? "" : "line \(index)"))
            }
            index += 1
        }
        var document = Document(rows: rows, mode: .residentWrapped, anchor: (0, 0))
        // Anchor on the second screen row of a wrapped line in the middle of the document.
        let visual = document.visualRows
        let continuation = visual.indices.first { $0 > count / 2 && visual[$0].rowType == .wrapContinuation }!
        let countRow = visual.indices.last { $0 < continuation && visual[$0].sourceLineCount > 0 }!
        document.anchor = (visual[continuation].bufLine, UInt16(continuation - countRow))
        return document
    }

    private func send(_ commands: [RenderCommand], keyframe: Bool, frameSeq: UInt32, harness: CoreFrameHarness, dispatcher: CommandDispatcher) {
        harness.send(
            keyframe ? CoreFrameHarness.keyframe(frameSeq: frameSeq, commands) : CoreFrameHarness.delta(frameSeq: frameSeq, base: frameSeq - 1, commands),
            to: dispatcher
        )
    }

    /// Compares the published window with the projection of the core's snapshot and returns how many queries agreed.
    private func assertPublishedParity(_ harness: CoreFrameHarness, _ dispatcher: CommandDispatcher, frameSeq: UInt32, context: String, exhaustive: Bool = false) throws -> Int {
        #expect(dispatcher.lastCommittedFrameSeq == frameSeq, "\(context): frame \(frameSeq) committed")
        let surface = try #require(dispatcher.committedEditorSnapshot?.surface(for: 1), "\(context): published window")
        let snapshot = harness.core.session.editorSnapshot()
        // The harness hands gutters to Swift alone, so the core holds none here; the conformance corpora compare gutters, which reach both.
        return WindowProjectionParity.assertParity(
            content: surface.content, gutter: nil, snapshot: snapshot, context: context,
            coverage: .init(exhaustive: exhaustive), semantics: surface.residentSemantics
        )
    }

    @Test("an unwrapped resident window with folds, virtual lines and blocks, and the splice and overlay deltas after it")
    func unwrappedResidentWindow() throws {
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: GUIState())
        var document = Self.unwrapped(rows: 4_000)
        send([.guiWindowContent(data: try document.content())], keyframe: true, frameSeq: 1, harness: harness, dispatcher: dispatcher)
        var compared = try assertPublishedParity(harness, dispatcher, frameSeq: 1, context: "keyframe")

        // Replace two rows above the first fold with five, which moves every fold's hidden rows down by three.
        let firstFold = try #require(document.hidden.first)
        let inserted: [(kind: GUIVisualRow.Kind, id: UInt64, text: String)] = (0..<5).map { (.normal, UInt64(90_000 + $0), "inserted \($0)") }
        let (spliced, delta) = document.splicing(at: firstFold.lowerBound - 10, deleteCount: 2, inserted: inserted, hidden: document.hidden.map { ($0.lowerBound + 3)..<($0.upperBound + 3) })
        send([.guiWindowRowsDelta(data: delta)], keyframe: false, frameSeq: 2, harness: harness, dispatcher: dispatcher)
        compared += try assertPublishedParity(harness, dispatcher, frameSeq: 2, context: "splice")
        document = spliced

        // Open the first fold: its rows show again and every later rank moves down.
        let opened = Array(document.hidden.dropFirst())
        let (unfolded, openDelta) = document.splicing(at: 0, deleteCount: 0, inserted: [], hidden: opened)
        send([.guiWindowRowsDelta(data: openDelta)], keyframe: false, frameSeq: 3, harness: harness, dispatcher: dispatcher)
        compared += try assertPublishedParity(harness, dispatcher, frameSeq: 3, context: "fold opened")
        document = unfolded

        // An overlay delta moves only the cursor.
        send([.guiWindowOverlayDelta(data: GUIWindowOverlayDelta(
            windowId: 1, contentEpoch: document.epoch, cursorVisible: true, cursorRow: 5, cursorCol: 1, cursorShape: .beam, cursorline: nil
        ))], keyframe: false, frameSeq: 4, harness: harness, dispatcher: dispatcher)
        compared += try assertPublishedParity(harness, dispatcher, frameSeq: 4, context: "overlay")
        #expect(compared > 5_000)
    }

    @Test("a wrapped resident window with multi-line folds, wrap continuations and leading rows, anchored inside a wrapped line")
    func wrappedResidentWindow() throws {
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: GUIState())
        let document = Self.wrapped(rows: 3_000)
        #expect(document.anchor.offset > 0)
        send([.guiWindowContent(data: try document.content()), .guiResidentSemantics(data: document.semantics())],
             keyframe: true, frameSeq: 1, harness: harness, dispatcher: dispatcher)
        let compared = try assertPublishedParity(harness, dispatcher, frameSeq: 1, context: "wrapped keyframe")
        #expect(compared > 1_000)
        #expect(dispatcher.committedEditorSnapshot?.content(for: 1)?.wrappedResidentAnchor != nil)
    }

    @Test("an unwrapped resident window anchored near its end, where the maximum top follows the last line of text")
    func residentWindowNearItsEnd() throws {
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: GUIState())
        var document = Self.unwrapped(rows: 600)
        document.anchor = (document.lineCount - 3, 0)
        send([.guiWindowContent(data: try document.content())], keyframe: true, frameSeq: 1, harness: harness, dispatcher: dispatcher)
        _ = try assertPublishedParity(harness, dispatcher, frameSeq: 1, context: "near the end", exhaustive: true)
        let content = try #require(dispatcher.committedEditorSnapshot?.content(for: 1))
        #expect(content.residentMaxTop != nil)
    }

    @Test("a windowed wrapped store whose rows reach the end of the document, ending on an empty line")
    func windowedWrappedStore() throws {
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: GUIState())
        var rows: [(kind: GUIVisualRow.Kind, id: UInt64, text: String)] = []
        for line in 0..<60 {
            rows.append((line % 9 == 4 ? .foldStart(sourceLines: 1) : .normal, UInt64(rows.count + 1), "line \(line)"))
            if line % 5 == 2 { rows.append((.wrapContinuation, UInt64(rows.count + 1), "wrapped \(line)")) }
        }
        rows.append((.normal, UInt64(rows.count + 1), ""))
        var document = Document(rows: rows, mode: .windowed, anchor: (10, 0))
        document.wrappedWindowed = true
        send([.guiWindowContent(data: try document.content())], keyframe: true, frameSeq: 1, harness: harness, dispatcher: dispatcher)
        _ = try assertPublishedParity(harness, dispatcher, frameSeq: 1, context: "windowed", exhaustive: true)
        #expect(dispatcher.committedEditorSnapshot?.content(for: 1)?.windowedLastTextLineIndex != nil)
    }

    @Test("the projection is built from the snapshot alone, off the main actor")
    func projectionBuildsOffTheMainActor() async throws {
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: GUIState())
        let document = Self.unwrapped(rows: 2_000)
        send([.guiWindowContent(data: try document.content())], keyframe: true, frameSeq: 1, harness: harness, dispatcher: dispatcher)
        let content = try #require(dispatcher.committedEditorSnapshot?.content(for: 1))
        let snapshot = harness.core.session.editorSnapshot()
        let built = await Task.detached {
            MingaWindowProjection(snapshot: snapshot, windowID: 1).map { ($0.presentationRowOrigin, $0.residentMaxTop, $0.lastTextLineRank) }
        }.value
        #expect(built?.0 == content.presentationRowOrigin)
        #expect(built?.1 == content.residentMaxTop)
        #expect(built?.2 == content.lastTextLineRank)
    }
}
