import AppKit
import MingaUI

/// Menu tracking has its own AppKit event loop, outside the local event monitor. Keep its acquisition epoch even after tracking ends: AppKit can send the selected item's action after that notification.
@MainActor
final class NativeMenuInputFence: NSObject {
    struct Action {
        fileprivate let fence: NativeMenuInputFence
        fileprivate let epoch: UInt64

        @MainActor var isCurrent: Bool { fence.admitsAction(epoch: epoch) }
    }

    private struct Tracking {
        let epoch: UInt64?
    }

    private let gui: GUIState
    private let currentEvent: @MainActor () -> NSEvent?
    private let notificationCenter: NotificationCenter
    private var floor: TimeInterval?
    private var tracking: Tracking?
    private var trackingMenus: [ObjectIdentifier: NSMenu] = [:]
    private var invocationEpochs: [UInt64?] = []
    private var freshKeys: Set<UInt16> = []
    private var freshButtons: Set<Int> = []
    private var drivenEvent: NSEvent?

    init(gui: GUIState, notificationCenter: NotificationCenter = .default, currentEvent: @escaping @MainActor () -> NSEvent? = { NSApp?.currentEvent }) {
        self.gui = gui
        self.currentEvent = currentEvent
        self.notificationCenter = notificationCenter
        super.init()
    }

    func capture() -> Action {
        Action(fence: self, epoch: gui.localEditorInputEpoch)
    }

    /// Selector notifications are synchronous on AppKit's main-thread tracking loop. An async notification observer can run after the action it is meant to fence.
    func startObserving() {
        let center = notificationCenter
        center.addObserver(self, selector: #selector(menuBeganTracking), name: NSMenu.didBeginTrackingNotification, object: nil)
        center.addObserver(self, selector: #selector(menuEndedTracking), name: NSMenu.didEndTrackingNotification, object: nil)
        center.addObserver(self, selector: #selector(menuWillSendAction), name: NSMenu.willSendActionNotification, object: nil)
        center.addObserver(self, selector: #selector(menuDidSendAction), name: NSMenu.didSendActionNotification, object: nil)
    }

    func stopObserving() {
        notificationCenter.removeObserver(self)
    }

    /// Invalidate before cancelling: cancellation can synchronously unwind menu tracking and deliver an action.
    func retireTracking(mainMenu: NSMenu? = nil) {
        if tracking != nil { tracking = Tracking(epoch: nil) }
        clearPresses()
        let menus = Array(trackingMenus.values)
        for menu in menus { menu.cancelTracking() }
        if let mainMenu, !menus.contains(where: { $0 === mainMenu }) { mainMenu.cancelTracking() }
    }

    func resume(at timestamp: TimeInterval) {
        floor = timestamp
        clearPresses()
    }

    private func clearPresses() {
        freshKeys.removeAll()
        freshButtons.removeAll()
    }

    /// Observe admitted presses outside tracking. In particular, a new Command shortcut may supersede a cancelled menu, but its old mouse release may not.
    func observeAdmittedEvent(_ event: NSEvent) {
        switch event.type {
        case .keyDown:
            guard trackingMenus.isEmpty else { return }
            if !event.isARepeat { freshKeys.insert(event.keyCode) }
            tracking = nil
        case .keyUp:
            freshKeys.remove(event.keyCode)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            guard trackingMenus.isEmpty else { return }
            freshButtons.insert(event.buttonNumber)
            tracking = nil
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            freshButtons.remove(event.buttonNumber)
        default:
            break
        }
    }

    /// The debug driver offers key equivalents directly to AppKit, without NSApplication.sendEvent or its local event monitor.
    func withKeyEquivalent(_ event: NSEvent, perform: () -> Bool) -> Bool {
        guard liveEpoch != nil, eventIsFresh(event) else { return true }
        observeAdmittedEvent(event)
        let previous = drivenEvent
        drivenEvent = event
        defer { drivenEvent = previous }
        return perform()
    }

    private var event: NSEvent? { drivenEvent ?? currentEvent() }
    private var liveEpoch: UInt64? { gui.localEditorRecoveryPaused ? nil : gui.localEditorInputEpoch }

    private func eventIsFresh(_ event: NSEvent) -> Bool {
        guard let floor else { return true }
        guard event.timestamp >= floor else { return false }
        return event.type != .keyDown || !event.isARepeat || freshKeys.contains(event.keyCode)
    }

    private func acquisitionEpoch() -> UInt64? {
        guard let epoch = liveEpoch else { return nil }
        guard floor != nil else { return epoch }
        guard let event else { return tracking == nil ? epoch : tracking?.epoch }
        guard eventIsFresh(event) else { return nil }
        switch event.type {
        case .leftMouseUp, .rightMouseUp, .otherMouseUp, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            return freshButtons.contains(event.buttonNumber) ? epoch : nil
        case .keyUp:
            return nil
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown:
            return epoch
        default:
            if let tracking, tracking.epoch != epoch { return nil }
            return epoch
        }
    }

    @objc private func menuBeganTracking(_ notification: Notification) {
        guard let menu = notification.object as? NSMenu else { return }
        if trackingMenus.isEmpty { tracking = Tracking(epoch: acquisitionEpoch()) }
        trackingMenus[ObjectIdentifier(menu)] = menu
        if tracking?.epoch == nil { menu.cancelTracking() }
    }

    @objc private func menuEndedTracking(_ notification: Notification) {
        guard let menu = notification.object as? NSMenu else { return }
        trackingMenus.removeValue(forKey: ObjectIdentifier(menu))
    }

    @objc private func menuWillSendAction(_ notification: Notification) {
        invocationEpochs.append(inputEpoch())
    }

    @objc private func menuDidSendAction(_ notification: Notification) {
        _ = invocationEpochs.popLast()
    }

    private func inputEpoch() -> UInt64? {
        guard let epoch = liveEpoch else { return nil }
        guard floor != nil else { return epoch }
        if let event {
            guard eventIsFresh(event) else { return nil }
            switch event.type {
            case .keyDown:
                if trackingMenus.isEmpty && tracking == nil { return epoch }
            case .keyUp, .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseUp, .rightMouseUp, .otherMouseUp,
                 .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
                return tracking?.epoch
            default:
                break
            }
        }
        if let tracking { return tracking.epoch }
        return epoch
    }

    private func admitsAction(epoch: UInt64) -> Bool {
        guard liveEpoch == epoch else { return false }
        if let invocation = invocationEpochs.last { return invocation == epoch }
        return inputEpoch() == epoch
    }

    /// System Quit reaches the application delegate rather than a SwiftUI command. Only a menu-originated termination uses menu admission; OS and core-approved termination retain their existing authority.
    var currentMenuInvocationIsAllowed: Bool {
        guard let invocation = invocationEpochs.last else { return true }
        return invocation != nil && invocation == liveEpoch
    }
}
