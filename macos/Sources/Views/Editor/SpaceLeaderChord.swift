/// Resolves a bare SPC press from physical input, never by guessing from editor content.
/// A press remains pending until key-up, a chord key, or the first hardware auto-repeat.
package struct SpaceLeaderChord: Equatable {
    package enum Phase: Equatable {
        case idle
        case pending
        case repeating
        case spent
    }

    package enum Effect: Equatable {
        case passThrough
        case begin
        case tap
        case repeatInitial
        case repeatNext
        case chord(codepoint: UInt32, modifiers: UInt8)
        case cancel
        case consumed
    }

    package private(set) var phase: Phase = .idle

    package init() {}

    package mutating func spaceDown(isRepeat: Bool) -> Effect {
        guard isRepeat else {
            phase = .pending
            return .begin
        }
        switch phase {
        case .idle: return .passThrough
        case .pending:
            phase = .repeating
            return .repeatInitial
        case .repeating: return .repeatNext
        case .spent: return .consumed
        }
    }

    package mutating func keyDown(codepoint: UInt32, modifiers: UInt8) -> Effect {
        switch phase {
        case .idle, .spent: return .passThrough
        case .pending:
            phase = .spent
            return .chord(codepoint: codepoint, modifiers: modifiers)
        case .repeating:
            phase = .spent
            return .passThrough
        }
    }

    package mutating func spaceUp() -> Effect {
        defer { phase = .idle }
        switch phase {
        case .pending: return .tap
        case .repeating: return .cancel
        case .idle, .spent: return .consumed
        }
    }

    /// Interrupt a press without letting its later auto-repeat or release type into a new surface.
    package mutating func cancel() -> Effect {
        switch phase {
        case .pending, .repeating:
            phase = .spent
            return .cancel
        case .idle, .spent: return .consumed
        }
    }
}
