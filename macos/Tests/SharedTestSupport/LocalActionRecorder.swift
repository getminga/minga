@testable import MingaUI

@MainActor
final class LocalActionRecorder<Action: Sendable> {
    private(set) var actions: [Action] = []

    var handler: ViewActionHandler<Action> {
        { [self] action in actions.append(action) }
    }
}
