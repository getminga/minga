import CoreGraphics

/// What the transcript's scroll view reports after a layout or a scroll: where the view is, how tall it is, how tall the conversation is, and how many rows the conversation has.
struct TranscriptScrollGeometry: Equatable, Sendable {
    var offsetY: CGFloat
    var visibleHeight: CGFloat
    var contentHeight: CGFloat
    var rowCount: Int

    /// How far the bottom of the conversation is below the bottom of the view.
    var distanceFromBottom: CGFloat { contentHeight - (offsetY + visibleHeight) }

    /// How far `offsetY` sits past the maximum valid scroll offset (`max(0, contentHeight - visibleHeight)`), positive when the viewport extends into blank space past the end of the conversation.
    var bottomOvershoot: CGFloat {
        offsetY - max(0, contentHeight - visibleHeight)
    }
}

/// Decides whether the transcript keeps following the newest output.
///
/// The rule: the view follows new output until you scroll away from it. A scroll that moves the view up stops the follow, and reaching the bottom again resumes it. Output never stops it, however much arrives in one frame: a new message, or text that grows while Minga works, is Minga writing, not you scrolling. Opening a tool step while nothing is running is your own change, so the view holds still and offers Follow output.
enum TranscriptFollow {
    /// The outcome of one geometry change.
    enum Decision: Equatable, Sendable {
        /// Keep following. `catchUp` is true when the view must scroll to the bottom again.
        case following(catchUp: Bool)
        /// Hold the view still and offer Follow output.
        case holding
    }

    /// The view counts as at the bottom within this distance, so a short overscroll or a rounding step does not stop the follow.
    static let bottomSlack: CGFloat = 50

    /// The smallest upward move that counts. Offsets arrive rounded to whole points, so a slow scroll reports steps of exactly one point: each of them is a move, not rounding.
    static let scrollEpsilon: CGFloat = 1

    /// Overshoot past the maximum valid offset above this distance triggers a non-animated snap back when not rubber-banding, ignoring subpixel rounding jitter.
    static let overshootThreshold: CGFloat = 4

    /// Returns true when the viewport extends past the end of the conversation beyond `overshootThreshold` while not rubber-banding.
    static func isBottomOvershoot(
        _ geometry: TranscriptScrollGeometry,
        isRubberBanding: Bool = false
    ) -> Bool {
        guard !isRubberBanding else { return false }
        return geometry.bottomOvershoot > overshootThreshold
    }

    /// - Parameters:
    ///   - following: whether the view followed before this change.
    ///   - turnActive: whether Minga is working, so growth of the conversation is output.
    ///   - jumpingToBottom: whether an explicit resume-follow jump is materializing skipped lazy rows toward the bottom.
    ///   - allowUpwardHold: whether an upward offset change represents deliberate user scroll input rather than a layout-driven adjustment.
    ///   - holdingForNavigation: whether a deliberate programmatic jump away from the bottom (such as Jump to prompt) is still settling and must hold even while crossing bottom slack.
    ///   - isRubberBanding: whether the user is actively scrolling or decelerating in an elastic rubber-band bounce.
    static func decide(
        following: Bool,
        turnActive: Bool,
        jumpingToBottom: Bool = false,
        allowUpwardHold: Bool = true,
        holdingForNavigation: Bool = false,
        isRubberBanding: Bool = false,
        from old: TranscriptScrollGeometry,
        to new: TranscriptScrollGeometry
    ) -> Decision {
        if holdingForNavigation { return .holding }
        if isBottomOvershoot(new, isRubberBanding: isRubberBanding) {
            return .following(catchUp: true)
        }
        if following && (new.visibleHeight < old.visibleHeight || new.rowCount > old.rowCount) && new.distanceFromBottom > 0 && (!allowUpwardHold || old.offsetY - new.offsetY < scrollEpsilon) {
            return .following(catchUp: true)
        }
        if new.distanceFromBottom <= bottomSlack { return .following(catchUp: false) }
        guard following else { return .holding }
        if old.offsetY - new.offsetY >= scrollEpsilon {
            return allowUpwardHold ? .holding : .following(catchUp: true)
        }
        if new.visibleHeight < old.visibleHeight { return .following(catchUp: true) }
        guard new.contentHeight > old.contentHeight else { return .following(catchUp: false) }
        let outputArrived = turnActive
            || jumpingToBottom
            || new.rowCount > old.rowCount
            || (new.offsetY - old.offsetY >= scrollEpsilon)
        return outputArrived ? .following(catchUp: true) : .holding
    }
}

/// Separates deliberate pointer movement over settled transcript rows from rows moving under a stationary pointer during automatic scroll or layout shifts.
struct TranscriptHoverGate<ID: Hashable & Sendable>: Equatable, Sendable {
    /// Minimum pointer movement in stationary window points before suppressed hover metadata can appear again.
    static var movementEpsilon: CGFloat { 1 }

    /// Latest user card reported under the pointer by SwiftUI `onHover`.
    private(set) var trackedUserID: ID?
    /// Latest reply segments mapped to their reply group ID, as reported by SwiftUI `onHover`.
    private(set) var trackedReplySegments: [ID: ID] = [:]

    /// User card allowed to show its mouse-only hover metadata pill right now.
    private(set) var displayedUserID: ID?
    /// Reply group IDs allowed to show their mouse-only hover metadata pill right now.
    private(set) var displayedReplyGroupIDs: Set<ID> = []

    /// When true, mouse-only hover pills stay hidden until the pointer actually moves again or leaves and re-enters the transcript.
    private(set) var isSuppressed: Bool = false

    /// Last pointer coordinate seen in the stationary window coordinate space.
    private(set) var lastPointerLocation: CGPoint?

    /// Records a user card hover transition from SwiftUI `onHover`.
    /// Returns `true` when the displayed hover metadata state changed.
    mutating func setUserHovered(_ id: ID, hovering: Bool) -> Bool {
        if hovering {
            trackedUserID = id
        } else if trackedUserID == id {
            trackedUserID = nil
        }
        guard !isSuppressed else { return false }
        return syncDisplayed()
    }

    /// Records a reply segment hover transition from SwiftUI `onHover`.
    /// Returns `true` when the displayed hover metadata state changed.
    mutating func setReplySegmentHovered(_ segmentID: ID, groupID: ID, hovering: Bool) -> Bool {
        if hovering {
            trackedReplySegments[segmentID] = groupID
        } else {
            trackedReplySegments.removeValue(forKey: segmentID)
        }
        guard !isSuppressed else { return false }
        return syncDisplayed()
    }

    /// Clears and suppresses mouse-only hover metadata when the transcript moves automatically (auto-scroll, content growth, or viewport resize while following).
    /// Returns `true` when the displayed hover metadata state changed.
    mutating func suppressForAutomaticMovement() -> Bool {
        isSuppressed = true
        return clearDisplayed()
    }

    /// Handles pointer motion in the stationary window coordinate space.
    /// Returns `true` when the displayed hover metadata state changed.
    mutating func pointerMoved(to location: CGPoint) -> Bool {
        let moved: Bool
        if let previous = lastPointerLocation {
            moved = abs(location.x - previous.x) >= Self.movementEpsilon
                || abs(location.y - previous.y) >= Self.movementEpsilon
        } else {
            moved = true
        }
        guard moved else { return false }
        lastPointerLocation = location
        if isSuppressed {
            isSuppressed = false
        }
        return syncDisplayed()
    }

    /// Handles the pointer leaving the transcript viewport.
    /// Returns `true` when the displayed hover metadata state changed.
    mutating func pointerExited() -> Bool {
        lastPointerLocation = nil
        trackedUserID = nil
        trackedReplySegments.removeAll()
        isSuppressed = false
        return clearDisplayed()
    }

    /// Clears displayed and tracked hover state when the transcript switches epoch or hides.
    /// Returns `true` when the displayed hover metadata state changed.
    mutating func reset() -> Bool {
        lastPointerLocation = nil
        trackedUserID = nil
        trackedReplySegments.removeAll()
        isSuppressed = false
        return clearDisplayed()
    }

    private mutating func syncDisplayed() -> Bool {
        let nextUser = trackedUserID
        let nextGroups = Set(trackedReplySegments.values)
        guard nextUser != displayedUserID || nextGroups != displayedReplyGroupIDs else {
            return false
        }
        displayedUserID = nextUser
        displayedReplyGroupIDs = nextGroups
        return true
    }

    private mutating func clearDisplayed() -> Bool {
        guard displayedUserID != nil || !displayedReplyGroupIDs.isEmpty else {
            return false
        }
        displayedUserID = nil
        displayedReplyGroupIDs.removeAll()
        return true
    }
}
