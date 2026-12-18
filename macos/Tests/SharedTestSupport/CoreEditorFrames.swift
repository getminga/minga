import Foundation
import MingaCore
import MingaProtocol
import MingaRustCore
import MingaUI
import Testing

/// A shared Rust core fed frames by a test, and the editor snapshots the dispatcher would publish from it.
///
/// Each `commit` sends one complete frame: a keyframe with the complete theme and the fonts its rows name, or a delta on the last frame. The snapshot after it is built as `PreparedFrameTransaction` builds a published one, so a window the frame leaves alone keeps its committed window and its identity.
@MainActor
final class CoreEditorFrames {
    private var core = MingaCoreSession()
    private var frameSeq: UInt32 = 0
    private var registeredFonts: Set<UInt8> = []
    private(set) var snapshot: CommittedEditorSnapshot?
    /// What the core sent back for the last frame it refused, as hex, so a test can say why.
    private(set) var lastRefusal: String?
    let frameState: FrameState
    let themeColors: ThemeColors?

    init(frameState: FrameState = FrameState(cols: 80, rows: 24), themeColors: ThemeColors? = nil) {
        self.frameState = frameState
        self.themeColors = themeColors
    }

    /// Commits `commands` as a keyframe, which replaces every window, and returns the snapshot, or records an issue and returns nil when the core refuses the frame.
    @discardableResult
    func keyframe(_ commands: [RenderCommand]) -> CommittedEditorSnapshot? {
        commit(commands, keyframe: true)
    }

    /// Commits `commands` as a delta on the last frame and returns the snapshot, or nil when the core refuses the frame.
    @discardableResult
    func delta(_ commands: [RenderCommand]) -> CommittedEditorSnapshot? {
        commit(commands, keyframe: false)
    }

    /// Commits `content` alone in a keyframe and returns the window the core commits.
    func keyframe(_ content: GUIWindowContent) -> CommittedWindow? {
        keyframe([.guiWindowContent(data: content)])?.surface(for: content.windowId)?.content
    }

    /// Commits `command` alone as a delta and returns window `windowId` after it.
    func delta(_ command: RenderCommand, windowId: UInt16) -> CommittedWindow? {
        delta([command])?.surface(for: windowId)?.content
    }

    private func commit(_ commands: [RenderCommand], keyframe: Bool) -> CommittedEditorSnapshot? {
        let base = keyframe ? 0 : frameSeq
        let seq = frameSeq + 1
        var payload = CoreFrameHarness.wire(.beginFrame(frameSeq: seq, baseFrameSeq: base, generation: 1))
        if keyframe { payload.append(CoreFrameHarness.theme(CoreFrameHarness.completeTheme())) }
        var semanticWindows: Set<UInt16> = []
        for case .guiResidentSemantics(let update) in commands { semanticWindows.insert(update.windowId) }
        for command in commands {
            switch command {
            case .guiWindowContent(let content):
                for font in Set(content.rows.flatMap { $0.spans.map(\.fontId) }).subtracting([0]).subtracting(registeredFonts).sorted() {
                    payload.append(CoreFrameHarness.wire(.registerFont(id: font, family: "Menlo")))
                    registeredFonts.insert(font)
                }
                payload.append(CoreFrameHarness.bytes([command]))
                if content.rowStoreMode == .residentWrapped, !semanticWindows.contains(content.windowId) {
                    payload.append(CoreWindowCheck.hydration(for: content))
                }
            default:
                payload.append(CoreFrameHarness.bytes([command]))
            }
        }
        payload.append(CoreFrameHarness.wire(.commitFrame(frameSeq: seq, seq: 0)))
        var packet = Data()
        CoreFrameHarness.appendU32(UInt32(payload.count), to: &packet)
        packet.append(payload)
        guard core.feedData(packet).framesCommitted == 1 else {
            lastRefusal = core.drainOutbound().map { $0.map { String(format: "%02x", $0) }.joined() }.joined(separator: " ")
            return nil
        }
        frameSeq = seq
        // The windows the frame changed are the ones the core reports, as the dispatcher reads them.
        let editor = core.editorSnapshot()
        let facts = editor.frameFacts
        let next = CommittedEditorSnapshot.make(
            generation: 1, frameSeq: seq, frameState: frameState, themeColors: themeColors,
            editor: editor, reusing: snapshot,
            contentChangedWindowIds: facts.keyframe ? nil : facts.contentChanged,
            chromeChangedWindowIds: facts.chromeChanged, fullRefreshWindowIds: facts.fullRefresh,
            rowsChangedWindowIds: facts.rowsChanged, stateChangedWindowIds: facts.stateChanged
        )
        snapshot = next
        return next
    }
}
