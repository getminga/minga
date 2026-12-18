import MingaCore
import MingaUI

extension CommandDispatcher {
    /// A dispatcher for tests that need one but deliver no BEAM packets of their own. It settles through a shared Rust core like the app's, so anything it is handed is decided by the core; a test that sends frames uses `CoreFrameHarness.makeDispatcher` instead. Only test targets compile this; the app passes its `EditorCoreSession`.
    convenience init(
        cols: UInt16, rows: UInt16, guiState: GUIState,
        applicationEffectSink: @escaping ApplicationEffectSink
    ) {
        self.init(
            cols: cols, rows: rows, guiState: guiState,
            frameAuthority: EditorCoreSession(), applicationEffectSink: applicationEffectSink
        )
    }
}
