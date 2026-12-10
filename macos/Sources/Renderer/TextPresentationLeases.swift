import Foundation
import MingaUI

/// Retains exactly the immutable input snapshots referenced by commit, native attempts, and display.
@MainActor
package final class TextPresentationLeases {
    package struct Reference: Hashable {
        package let windowID: UInt16
        package let presentationID: UInt64
    }

    private var counts: [Reference: Int] = [:]
    private var committed: Set<Reference> = []
    private var visible: Set<Reference> = []
    package var onState: ((UInt16, UInt64, TextPresentationState) -> Void)?

    package init() {}

    private func references(_ snapshot: CommittedEditorSnapshot) -> Set<Reference> {
        Set(snapshot.metadata.textPresentations.map { Reference(windowID: $0.key, presentationID: $0.value) })
    }

    package func commit(_ snapshot: CommittedEditorSnapshot) {
        let next = references(snapshot)
        retain(next)
        release(committed)
        committed = next
    }

    package func beginAttempt(_ snapshot: CommittedEditorSnapshot) -> Set<Reference> {
        let refs = references(snapshot)
        retain(refs)
        return refs
    }

    package func finishAttempt(_ refs: Set<Reference>) { release(refs) }

    package func present(_ snapshot: CommittedEditorSnapshot) {
        let next = references(snapshot)
        retain(next)
        for ref in next.subtracting(visible) {
            onState?(ref.windowID, ref.presentationID, .active)
        }
        release(visible)
        visible = next
    }

    package func replaceConnection() {
        counts = [:]
        committed = []
        visible = []
    }

    private func retain(_ refs: Set<Reference>) {
        for ref in refs { counts[ref, default: 0] += 1 }
    }

    private func release(_ refs: Set<Reference>) {
        for ref in refs {
            guard let count = counts[ref] else { continue }
            if count == 1 {
                counts.removeValue(forKey: ref)
                onState?(ref.windowID, ref.presentationID, .discarded)
            } else {
                counts[ref] = count - 1
            }
        }
    }
}
