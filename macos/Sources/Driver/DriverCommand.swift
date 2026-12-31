#if DEBUG || MINGA_VISIBLE_RESPONSE
import Foundation

/// One action of a `minga-drive` script, as the debug control socket receives it (#4656).
///
/// A script is one JSON object per line. The runner (`scripts/minga-drive`) keeps `launch` and `assert` for itself and sends every other line to each instance's socket unchanged. The opt-in Release benchmark reuses the parser and event builders, not the socket.
package enum DriverCommand: Equatable, Sendable {
    /// Presses each key of a Vim-notation sequence, such as `gg`, `<C-u>` or `<Esc>`.
    case key([DriverKey])
    /// Holds one key down while another key is pressed and released.
    case keyChord(held: DriverKey, tapped: DriverKey)
    /// Types text one character at a time through the editor's text input path.
    case text(String)
    /// One scroll-wheel event, as a mouse wheel (`precise` false, line deltas) or a trackpad (`precise` true, point deltas).
    case wheel(DriverWheel)
    /// A whole trackpad or mouse-wheel gesture over `lines` rows, built from `wheel` events.
    case scroll(DriverScrollGesture)
    /// A left, right or middle click.
    case click(DriverClick)
    /// Moves the pointer to a point, as a mouse does, without pressing a button.
    case hover(DriverPoint, modifiers: DriverModifiers = [])
    /// Presses a button at one point, moves the pointer to another with the button held, and releases it there (#4742).
    case drag(DriverDrag)
    /// Sends one event of a left-button drag so a script can observe frames before releasing.
    case dragPhase(DriverDragPhase)
    /// Lists every target a pointer reaches by name (#4664); with `all`, the covered ones too, each with what covers it.
    case targets(all: Bool)
    case activate(target: String)
    case selectNativeFiles(targets: [String])
    case setNativeFilename(target: String, filename: String)
    /// Sets the window's content size in points.
    case resize(width: Double, height: Double)
    /// Waits until the BEAM has drained this instance's input and the last committed frame is on screen.
    case waitFrame(timeoutMilliseconds: Int, quietMilliseconds: Int)
    /// Writes `<path>.png` and `<path>.json` for the window as it is now.
    case capture(path: String)
    /// Reports presented pane metadata and open windows without writing an image or reading visible text.
    case captureSummary
    /// Reports whether the instance stayed out of the user's way (#4795): whether it is active, which app is frontmost, and where its windows sit.
    case placement
    /// Quits the instance.
    case quit
}

/// Where a pointer action lands: a point in the window, a cell of the active editor pane, or a named target.
package enum DriverPoint: Equatable, Sendable {
    /// Window points with a top-left origin.
    case window(x: Double, y: Double)
    /// Text-area cell of the active editor pane: `row` counts visible rows from the pane's top, `col` display columns.
    case cell(row: Int, col: Int)
    /// The centre of the target `list_targets` names, such as `filetree/row:lib/ledger` (#4664). It resolves against the frame on screen when the action runs, and the action fails without sending an event when nothing has the name or something else covers its centre.
    case target(String)
}

/// The phase of one scroll event, named as `NSEvent.Phase` names them.
package enum DriverPhase: String, Equatable, Sendable {
    case none, began, changed, stationary, ended, cancelled, mayBegin
}

package struct DriverWheel: Equatable, Sendable {
    package var dx: Double = 0
    package var dy: Double = 0
    package var precise = true
    package var phase: DriverPhase = .none
    package var momentumPhase: DriverPhase = .none
    package var at: DriverPoint?

    package init(dx: Double = 0, dy: Double = 0, precise: Bool = true, phase: DriverPhase = .none, momentumPhase: DriverPhase = .none, at: DriverPoint? = nil) {
        self.dx = dx
        self.dy = dy
        self.precise = precise
        self.phase = phase
        self.momentumPhase = momentumPhase
        self.at = at
    }
}

package struct DriverScrollGesture: Equatable, Sendable {
    package enum Device: String, Equatable, Sendable { case trackpad, mouse }
    /// Rows to scroll; positive scrolls toward the end of the buffer.
    package var lines: Int
    package var device: Device = .trackpad
    /// Adds a momentum tail after the fingers lift, carrying `momentumLines` more rows.
    package var momentumLines = 0
    package var at: DriverPoint?
    /// Time between events. A trackpad reports at about 120 Hz, so the default lets frames and the BEAM's echoes interleave with the gesture as they do for a real one; 0 sends the whole gesture at once.
    package var intervalMilliseconds = 8

    package init(lines: Int, device: Device = .trackpad, momentumLines: Int = 0, at: DriverPoint? = nil, intervalMilliseconds: Int = 8) {
        self.lines = lines
        self.device = device
        self.momentumLines = momentumLines
        self.at = at
        self.intervalMilliseconds = intervalMilliseconds
    }
}

package struct DriverClick: Equatable, Sendable {
    package enum Button: String, Equatable, Sendable { case left, right, middle }
    package var at: DriverPoint
    package var button: Button = .left
    package var count = 1
    package var modifiers: DriverModifiers = []

    package init(at: DriverPoint, button: Button = .left, count: Int = 1, modifiers: DriverModifiers = []) {
        self.at = at
        self.button = button
        self.count = count
        self.modifiers = modifiers
    }
}

package enum DriverDragPhase: Equatable, Sendable {
    case start(DriverPoint)
    case move(DriverPoint)
    case end
}

/// A press, a move with the button held, and a release: a split divider dragged to resize the split, or a selection dragged out.
package struct DriverDrag: Equatable, Sendable {
    /// Where the drag ends: another point, or an offset in window points from where it starts.
    package enum End: Equatable, Sendable {
        case to(DriverPoint)
        case by(dx: Double, dy: Double)
    }

    package var from: DriverPoint
    package var end: End
    package var button: DriverClick.Button = .left
    package var modifiers: DriverModifiers = []
    /// Mouse-dragged events between the press and the release, evenly spaced along the line; the last lands on the end point.
    package var steps = 10
    /// Time between events, about the rate a mouse reports, so frames and the BEAM's echoes interleave with the drag as they do for a real one; 0 sends the whole drag at once.
    package var intervalMilliseconds = 8

    package init(from: DriverPoint, end: End, button: DriverClick.Button = .left, modifiers: DriverModifiers = [], steps: Int = 10, intervalMilliseconds: Int = 8) {
        self.from = from
        self.end = end
        self.button = button
        self.modifiers = modifiers
        self.steps = steps
        self.intervalMilliseconds = intervalMilliseconds
    }
}

/// Modifier keys held during a key or click.
package struct DriverModifiers: OptionSet, Equatable, Sendable, Hashable {
    package let rawValue: UInt8
    package static let shift = DriverModifiers(rawValue: 1)
    package static let control = DriverModifiers(rawValue: 2)
    package static let option = DriverModifiers(rawValue: 4)
    package static let command = DriverModifiers(rawValue: 8)

    package init(rawValue: UInt8) { self.rawValue = rawValue }

    package init(names: [String]) throws {
        var value: DriverModifiers = []
        for name in names {
            switch name.lowercased() {
            case "shift", "s": value.insert(.shift)
            case "control", "ctrl", "c": value.insert(.control)
            case "option", "alt", "a", "m": value.insert(.option)
            case "command", "cmd", "d": value.insert(.command)
            default: throw DriverParseError.invalid("unknown modifier \(name)")
            }
        }
        self = value
    }
}

/// One key press: the character it types without modifiers, or a named key, plus the modifiers held.
package struct DriverKey: Equatable, Sendable {
    package enum Base: Equatable, Sendable {
        case character(Character)
        case named(DriverNamedKey)
    }

    package let base: Base
    package let modifiers: DriverModifiers

    package init(base: Base, modifiers: DriverModifiers) {
        self.base = base
        self.modifiers = modifiers
    }
}

/// Keys that type no text, with their ANSI virtual key codes.
package enum DriverNamedKey: String, CaseIterable, Equatable, Sendable {
    case escape, enter, tab, backspace, delete, up, down, left, right, home, end, pageUp, pageDown, f6

    package var keyCode: UInt16 {
        switch self {
        case .escape: 53
        case .enter: 36
        case .tab: 48
        case .backspace: 51
        case .delete: 117
        case .up: 126
        case .down: 125
        case .left: 123
        case .right: 124
        case .home: 115
        case .end: 119
        case .pageUp: 116
        case .pageDown: 121
        case .f6: 97
        }
    }

    /// The character AppKit reports for the key, so responders that read `characters` see what a keyboard sends.
    package var character: String {
        switch self {
        case .escape: "\u{1B}"
        case .enter: "\r"
        case .tab: "\t"
        case .backspace: "\u{7F}"
        case .delete: "\u{F728}"
        case .up: "\u{F700}"
        case .down: "\u{F701}"
        case .left: "\u{F702}"
        case .right: "\u{F703}"
        case .home: "\u{F729}"
        case .end: "\u{F72B}"
        case .pageUp: "\u{F72C}"
        case .pageDown: "\u{F72D}"
        case .f6: "\u{F709}"
        }
    }

    init?(notation: String) {
        switch notation.lowercased() {
        case "esc", "escape": self = .escape
        case "cr", "enter", "return": self = .enter
        case "tab": self = .tab
        case "bs", "backspace": self = .backspace
        case "del", "delete": self = .delete
        case "up": self = .up
        case "down": self = .down
        case "left": self = .left
        case "right": self = .right
        case "home": self = .home
        case "end": self = .end
        case "pageup": self = .pageUp
        case "pagedown": self = .pageDown
        case "f6": self = .f6
        default: return nil
        }
    }
}

package enum DriverParseError: Error, Equatable, CustomStringConvertible {
    case notJSON
    case missingAction
    case runnerAction(String)
    case unknownAction(String)
    case invalid(String)

    package var description: String {
        switch self {
        case .notJSON: "the line is not a JSON object"
        case .missingAction: "the object has no \"action\""
        case .runnerAction(let action): "\"\(action)\" is a runner action; minga-drive handles it and never sends it to an instance"
        case .unknownAction(let action): "unknown action \"\(action)\""
        case .invalid(let detail): detail
        }
    }
}

extension DriverCommand {
    /// Actions the runner performs itself. An instance rejects them so a script cannot silently skip one.
    static let runnerActions: Set<String> = ["launch", "assert"]

    /// Parses one script line.
    package static func parse(line: String) throws -> DriverCommand {
        guard let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DriverParseError.notJSON
        }
        return try parse(object)
    }

    static func parse(_ object: [String: Any]) throws -> DriverCommand {
        guard let action = object["action"] as? String else { throw DriverParseError.missingAction }
        if runnerActions.contains(action) { throw DriverParseError.runnerAction(action) }
        let fields = Fields(action: action, object: object)
        switch action {
        case "key":
            return .key(try DriverKey.sequence(fields.string("keys")))
        case "keyChord":
            let heldKeys = try DriverKey.sequence(fields.string("hold"))
            let keys = try DriverKey.sequence(fields.string("tap"))
            guard keys.count == 1, let tapped = keys.first, !tapped.modifiers.contains(.command),
                  heldKeys.count == 1, let held = heldKeys.first, KeyStroke(held).flags.isEmpty,
                  KeyStroke(held).keyCode != KeyStroke(tapped).keyCode else {
                throw DriverParseError.invalid("keyChord: hold one unmodified key and tap one different key without Command")
            }
            return .keyChord(held: held, tapped: tapped)
        case "text":
            let text = try fields.string("text")
            guard !text.isEmpty else { throw DriverParseError.invalid("text: \"text\" is empty") }
            return .text(text)
        case "wheel":
            var wheel = DriverWheel()
            wheel.dx = try fields.optionalDouble("dx") ?? 0
            wheel.dy = try fields.optionalDouble("dy") ?? 0
            wheel.precise = try fields.optionalBool("precise") ?? true
            wheel.phase = try fields.phase("phase")
            wheel.momentumPhase = try fields.phase("momentumPhase")
            wheel.at = try fields.point()
            guard wheel.dx != 0 || wheel.dy != 0 || wheel.phase != .none || wheel.momentumPhase != .none else {
                throw DriverParseError.invalid("wheel: give dx, dy, phase or momentumPhase")
            }
            return .wheel(wheel)
        case "scroll":
            let lines = try fields.int("lines")
            guard lines != 0 else { throw DriverParseError.invalid("scroll: \"lines\" is 0") }
            var gesture = DriverScrollGesture(lines: lines)
            if let device = try fields.optionalString("device") {
                guard let parsed = DriverScrollGesture.Device(rawValue: device) else {
                    throw DriverParseError.invalid("scroll: device is trackpad or mouse, not \(device)")
                }
                gesture.device = parsed
            }
            gesture.momentumLines = try fields.optionalInt("momentumLines") ?? 0
            guard gesture.momentumLines >= 0 else { throw DriverParseError.invalid("scroll: momentumLines is negative") }
            if gesture.device == .mouse, gesture.momentumLines > 0 {
                throw DriverParseError.invalid("scroll: a mouse wheel has no momentum")
            }
            gesture.intervalMilliseconds = try fields.optionalInt("intervalMs") ?? 8
            guard (0...1000).contains(gesture.intervalMilliseconds) else {
                throw DriverParseError.invalid("scroll: intervalMs is 0 to 1000")
            }
            gesture.at = try fields.point()
            return .scroll(gesture)
        case "click":
            guard let at = try fields.point() else {
                throw DriverParseError.invalid("click: give target, x and y (window points), or row and col (editor cells)")
            }
            var click = DriverClick(at: at)
            if let button = try fields.optionalString("button") {
                guard let parsed = DriverClick.Button(rawValue: button) else {
                    throw DriverParseError.invalid("click: button is left, right or middle, not \(button)")
                }
                click.button = parsed
            }
            click.count = try fields.optionalInt("count") ?? 1
            guard (1...3).contains(click.count) else { throw DriverParseError.invalid("click: count is 1, 2 or 3") }
            click.modifiers = try DriverModifiers(names: fields.optionalStrings("modifiers") ?? [])
            return .click(click)
        case "hover":
            guard let at = try fields.point() else {
                throw DriverParseError.invalid("hover: give target, x and y (window points), or row and col (editor cells)")
            }
            return .hover(at, modifiers: try DriverModifiers(names: fields.optionalStrings("modifiers") ?? []))
        case "drag":
            return .drag(try fields.drag())
        case "dragStart", "dragMove":
            guard let point = try fields.point() else {
                throw DriverParseError.invalid("\(action): give target, x and y (window points), or row and col (editor cells)")
            }
            return .dragPhase(action == "dragStart" ? .start(point) : .move(point))
        case "dragEnd":
            return .dragPhase(.end)
        case "targets":
            return .targets(all: try fields.optionalBool("all") ?? false)
        case "activate":
            guard let target = try fields.optionalString("target"), !target.isEmpty else {
                throw DriverParseError.invalid("activate: give a native target name from list_targets")
            }
            return .activate(target: target)
        case "select":
            let target = try fields.optionalString("target")
            let targets = try fields.optionalStrings("targets")
            guard (target == nil) != (targets == nil) else {
                throw DriverParseError.invalid("select: give target or targets, not both")
            }
            let names = targets ?? target.map { [$0] } ?? []
            guard (1...128).contains(names.count), names.allSatisfy({ !$0.isEmpty }), Set(names).count == names.count else {
                throw DriverParseError.invalid("select: give 1 to 128 distinct file target names from list_targets")
            }
            return .selectNativeFiles(targets: names)
        case "set_filename":
            let target = try fields.string("target")
            let filename = try fields.string("filename")
            guard !filename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  filename != ".", filename != "..",
                  !filename.utf8.contains(0x2F), !filename.utf8.contains(0) else {
                throw DriverParseError.invalid("set_filename: give a file name without a directory")
            }
            return .setNativeFilename(target: target, filename: filename)
        case "resize":
            let width = try fields.double("width")
            let height = try fields.double("height")
            guard width >= 200, height >= 150 else { throw DriverParseError.invalid("resize: the window is at least 200x150 points") }
            return .resize(width: width, height: height)
        case "waitFrame":
            let timeout = try fields.optionalInt("timeoutMs") ?? 15_000
            let quiet = try fields.optionalInt("quietMs") ?? 150
            guard timeout > 0, quiet >= 0 else { throw DriverParseError.invalid("waitFrame: timeoutMs > 0 and quietMs >= 0") }
            return .waitFrame(timeoutMilliseconds: timeout, quietMilliseconds: quiet)
        case "capture":
            let path = try fields.string("path")
            guard path.hasPrefix("/") else { throw DriverParseError.invalid("capture: \"path\" is absolute") }
            return .capture(path: path)
        case "captureSummary":
            return .captureSummary
        case "placement":
            return .placement
        case "quit":
            return .quit
        default:
            throw DriverParseError.unknownAction(action)
        }
    }
}

/// Typed reads of one action's fields, with errors that name the action and the field.
private struct Fields {
    let action: String
    let object: [String: Any]

    func string(_ key: String) throws -> String {
        guard let value = try optionalString(key) else { throw missing(key) }
        return value
    }

    func optionalString(_ key: String) throws -> String? {
        guard let raw = object[key] else { return nil }
        guard let value = raw as? String else { throw wrongType(key, "a string") }
        return value
    }

    func optionalStrings(_ key: String) throws -> [String]? {
        guard let raw = object[key] else { return nil }
        guard let value = raw as? [String] else { throw wrongType(key, "a list of strings") }
        return value
    }

    func double(_ key: String) throws -> Double {
        guard let value = try optionalDouble(key) else { throw missing(key) }
        return value
    }

    func optionalDouble(_ key: String) throws -> Double? {
        guard let raw = object[key] else { return nil }
        guard let number = raw as? NSNumber, !isBool(number) else { throw wrongType(key, "a number") }
        return number.doubleValue
    }

    func int(_ key: String) throws -> Int {
        guard let value = try optionalInt(key) else { throw missing(key) }
        return value
    }

    func optionalInt(_ key: String) throws -> Int? {
        guard let value = try optionalDouble(key) else { return nil }
        guard value.rounded() == value, abs(value) < 1_000_000 else { throw wrongType(key, "a whole number") }
        return Int(value)
    }

    func optionalBool(_ key: String) throws -> Bool? {
        guard let raw = object[key] else { return nil }
        guard let number = raw as? NSNumber, isBool(number) else { throw wrongType(key, "true or false") }
        return number.boolValue
    }

    func phase(_ key: String) throws -> DriverPhase {
        guard let name = try optionalString(key) else { return .none }
        guard let phase = DriverPhase(rawValue: name) else {
            throw DriverParseError.invalid("\(action): \(key) \"\(name)\" is not a scroll phase")
        }
        return phase
    }

    /// A `target` name, `x` and `y` in window points, or `row` and `col` in editor cells; nil when the action gives none.
    func point() throws -> DriverPoint? {
        let x = try optionalDouble("x"), y = try optionalDouble("y")
        let row = try optionalInt("row"), col = try optionalInt("col")
        if let target = try optionalString("target") {
            guard x == nil, y == nil, row == nil, col == nil else {
                throw DriverParseError.invalid("\(action): give target, or a position, not both")
            }
            guard !target.isEmpty else { throw DriverParseError.invalid("\(action): \"target\" is empty") }
            return .target(target)
        }
        switch (x, y, row, col) {
        case (nil, nil, nil, nil):
            return nil
        case let (x?, y?, nil, nil):
            return .window(x: x, y: y)
        case let (nil, nil, row?, col):
            guard row >= 0, (col ?? 0) >= 0 else { throw DriverParseError.invalid("\(action): row and col are not negative") }
            return .cell(row: row, col: col ?? 0)
        default:
            throw DriverParseError.invalid("\(action): give x and y, or row (and col), not a mix")
        }
    }

    /// A drag's `from` and `to` (each an object holding a target, x and y, or row and col) or `by` (`dx` and `dy` in window points), with its button, modifiers and pacing.
    func drag() throws -> DriverDrag {
        guard let fromObject = try optionalObject("from"), let from = try Fields(action: "drag: from", object: fromObject).point() else {
            throw DriverParseError.invalid("drag: \"from\" is an object with target, x and y, or row and col")
        }
        let end: DriverDrag.End
        switch (try optionalObject("to"), try optionalObject("by")) {
        case let (to?, nil):
            guard let point = try Fields(action: "drag: to", object: to).point() else {
                throw DriverParseError.invalid("drag: \"to\" is an object with target, x and y, or row and col")
            }
            end = .to(point)
        case let (nil, by?):
            let offset = Fields(action: "drag: by", object: by)
            end = .by(dx: try offset.optionalDouble("dx") ?? 0, dy: try offset.optionalDouble("dy") ?? 0)
        default:
            throw DriverParseError.invalid("drag: give \"to\" (a target or position) or \"by\" (dx and dy), one of them")
        }
        var drag = DriverDrag(from: from, end: end)
        if let button = try optionalString("button") {
            guard let parsed = DriverClick.Button(rawValue: button) else {
                throw DriverParseError.invalid("drag: button is left, right or middle, not \(button)")
            }
            drag.button = parsed
        }
        drag.modifiers = try DriverModifiers(names: optionalStrings("modifiers") ?? [])
        drag.steps = try optionalInt("steps") ?? 10
        guard (1...200).contains(drag.steps) else { throw DriverParseError.invalid("drag: steps is 1 to 200") }
        drag.intervalMilliseconds = try optionalInt("intervalMs") ?? 8
        guard (0...1000).contains(drag.intervalMilliseconds) else { throw DriverParseError.invalid("drag: intervalMs is 0 to 1000") }
        return drag
    }

    func optionalObject(_ key: String) throws -> [String: Any]? {
        guard let raw = object[key] else { return nil }
        guard let value = raw as? [String: Any] else { throw wrongType(key, "an object") }
        return value
    }

    private func isBool(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    private func missing(_ key: String) -> DriverParseError {
        .invalid("\(action): \"\(key)\" is required")
    }

    private func wrongType(_ key: String, _ expected: String) -> DriverParseError {
        .invalid("\(action): \"\(key)\" is \(expected)")
    }
}

extension DriverKey {
    /// Parses Vim key notation: plain characters, `<Esc>`, `<CR>`, `<C-u>`, `<S-Tab>`, `<D-s>`, `<Space>`, `<lt>`.
    package static func sequence(_ notation: String) throws -> [DriverKey] {
        guard !notation.isEmpty else { throw DriverParseError.invalid("key: \"keys\" is empty") }
        var keys: [DriverKey] = []
        var rest = Substring(notation)
        while let first = rest.first {
            if first == "<", let close = rest.firstIndex(of: ">"), close > rest.index(after: rest.startIndex) {
                let inner = rest[rest.index(after: rest.startIndex)..<close]
                keys.append(try bracketed(String(inner)))
                rest = rest[rest.index(after: close)...]
            } else {
                keys.append(DriverKey(base: .character(first), modifiers: []))
                rest = rest.dropFirst()
            }
        }
        return keys
    }

    private static func bracketed(_ inner: String) throws -> DriverKey {
        var parts = inner.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        // `<C-->` names Control and the minus key.
        if parts.count >= 2, parts.suffix(2) == ["", ""] {
            parts.removeLast(2)
            parts.append("-")
        }
        guard let name = parts.popLast(), !name.isEmpty else { throw DriverParseError.invalid("key: <\(inner)> names no key") }
        let modifiers = try DriverModifiers(names: parts)
        if let named = DriverNamedKey(notation: name) {
            return DriverKey(base: .named(named), modifiers: modifiers)
        }
        switch name.lowercased() {
        case "space": return DriverKey(base: .character(" "), modifiers: modifiers)
        case "lt": return DriverKey(base: .character("<"), modifiers: modifiers)
        default: break
        }
        guard name.count == 1, let character = name.first else {
            throw DriverParseError.invalid("key: <\(inner)> is not a key")
        }
        return DriverKey(base: .character(character), modifiers: modifiers)
    }
}
#endif
