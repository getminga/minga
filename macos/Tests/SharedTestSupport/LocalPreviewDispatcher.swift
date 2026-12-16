import MingaCore
import MingaProtocol
import MingaUI

extension CommandDispatcher {
    /// A dispatcher for tests that dispatch hand-built commands with no BEAM packet behind them, so no core can decide their frames. Only test targets compile this; the app must pass its `EditorCoreSession`.
    convenience init(
        cols: UInt16, rows: UInt16, guiState: GUIState,
        resourcePolicy: FrameResourcePolicy = .default,
        applicationEffectSink: @escaping ApplicationEffectSink
    ) {
        self.init(
            cols: cols, rows: rows, guiState: guiState, resourcePolicy: resourcePolicy,
            frameAuthority: LocalPreviewFrameAuthority(), applicationEffectSink: applicationEffectSink
        )
    }
}
