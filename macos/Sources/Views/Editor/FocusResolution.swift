import MingaProtocol

/// Frontend-local reasons to defer a committed owner, never alternative owners.
package struct FocusLifecycleState: Sendable, Equatable {
    package var nativeModalDepth = 0
    package var windowIsKey = true
    package var nativeTextEditingActive = false

    package init(nativeModalDepth: Int = 0, windowIsKey: Bool = true, nativeTextEditingActive: Bool = false) {
        self.nativeModalDepth = nativeModalDepth
        self.windowIsKey = windowIsKey
        self.nativeTextEditingActive = nativeTextEditingActive
    }
}

/// Projects the BEAM fact to a responder without consulting surface visibility.
package enum FocusResolution {
    package static func resolve(
        committed: Wire.FocusOwner?, lifecycle: FocusLifecycleState
    ) -> Wire.FocusOwner.Responder? {
        guard lifecycle.nativeModalDepth == 0, lifecycle.windowIsKey,
              !lifecycle.nativeTextEditingActive else { return nil }
        return committed?.responderKind
    }
}
