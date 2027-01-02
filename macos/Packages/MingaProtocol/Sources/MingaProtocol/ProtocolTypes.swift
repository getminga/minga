/// Values the BEAM's chrome commands carry, as the shared Rust core commits them and the app reads them from its snapshots.
///
/// All types live inside the `Wire` namespace to distinguish them from
/// SwiftUI view model types that share the same domain names. Protocol
/// types hold what the wire carries; view model types in `*State.swift`
/// files add `Identifiable`, computed properties, and Swift-native types.
///
/// Example: `Wire.ObservatoryNode` is a node the core committed from the Observatory command.
/// `WorkspacePresentationEntry` is the SwiftUI view model.
///
/// These value types live in the MingaProtocol framework (Metal-free,
/// Foundation-only) so the app and the MingaUI preview framework can share
/// them across a module boundary. Every type is `public` and every struct
/// constructed outside this module carries an explicit `public init`.

import Foundation

/// A committed pending clarification card in the Agent workspace.
public struct AgentQuestionOffer: Sendable, Equatable {
    /// One step in a multi-question card.
    public struct Step: Sendable, Equatable {
        public let header: String
        public let answered: Bool

        public init(header: String, answered: Bool) {
            self.header = header
            self.answered = answered
        }
    }

    /// A displayed option, including recommendation and selection facts.
    public struct Option: Sendable, Equatable {
        public let label: String
        public let description: String
        public let recommended: Bool
        public let checked: Bool

        public init(label: String, description: String, recommended: Bool, checked: Bool) {
            self.label = label
            self.description = description
            self.recommended = recommended
            self.checked = checked
        }
    }

    /// A semantic pointer action on the exact displayed question.
    public enum Action: UInt8, Sendable, Equatable {
        case choose = 0, step = 1, submit = 2, decline = 3, later = 4
        case previousRow = 5, nextRow = 6, type = 7, confirm = 8
    }

    public let offer: UInt64
    public let focused: Bool
    public let step: UInt8
    public let steps: [Step]
    public let prompt: String
    public let multiSelect: Bool
    public let options: [Option]
    public let highlight: UInt8
    public let typed: String
    public let editing: Bool
    public let cursor: UInt16
    public let submitLabel: String
    public let queueNote: String

    public init(offer: UInt64, focused: Bool, step: UInt8, steps: [Step], prompt: String,
                multiSelect: Bool, options: [Option], highlight: UInt8, typed: String,
                editing: Bool, cursor: UInt16, submitLabel: String, queueNote: String = "") {
        self.offer = offer
        self.focused = focused
        self.step = step
        self.steps = steps
        self.prompt = prompt
        self.multiSelect = multiSelect
        self.options = options
        self.highlight = highlight
        self.typed = typed
        self.editing = editing
        self.cursor = cursor
        self.submitLabel = submitLabel
        self.queueNote = queueNote
    }
}

/// One of the focused composer's key hints, as the BEAM authors it (gui_agent_chat section 0x10): the keys as shown and what they do.
public struct AgentComposerHint: Sendable, Equatable {
    public let keys: String
    public let action: String

    public init(keys: String, action: String) {
        self.keys = keys
        self.action = action
    }
}

/// A thinking level the model in use offers, as the BEAM authors it (gui_agent_chat section 0x15):
/// the level the menu sends back as `agent_thinking_<level>` and the name it shows.
public struct AgentThinkingOption: Sendable, Equatable, Hashable {
    public let level: String
    public let label: String

    public init(level: String, label: String) {
        self.level = level
        self.label = label
    }
}

/// The conversation pane's one-row window label (gui_agent_chat section 0x16, ADR-0009): beside another window the
/// BEAM reserves a label row above the conversation rect, and the conversation is either the focused window or not.
/// `none` while the conversation fills the window, which then has no header.
public enum AgentPaneLabel: String, Sendable, Equatable {
    case none
    case unfocused
    case focused
}

/// Target window identity `{window_id, accessibility_generation}` carried by gui_agent_chat section 0x18
/// so clicking a split conversation header focuses its pane.
public struct AgentPaneTarget: Sendable, Equatable {
    public let windowID: UInt16
    public let generation: UInt64

    public init(windowID: UInt16, generation: UInt64) {
        self.windowID = windowID
        self.generation = generation
    }
}

/// Session clock anchor and active Review shortcut (gui_agent_chat section 0x19).
public struct AgentChatReplyChrome: Sendable, Equatable {
    public let sessionStartedAtUnixMs: UInt64?
    public let reviewKey: String?

    public init(sessionStartedAtUnixMs: UInt64?, reviewKey: String?) {
        self.sessionStartedAtUnixMs = sessionStartedAtUnixMs
        self.reviewKey = reviewKey
    }
}

/// How full the conversation's context is, as the BEAM authors it (gui_agent_chat section 0x13):
/// the short label the header shows and the detail that separates reported tokens from estimated ones.
public struct AgentContextUsage: Sendable, Equatable {
    public let label: String
    public let detail: String

    public init(label: String, detail: String) {
        self.label = label
        self.detail = detail
    }
}

/// Active model route, credential profile, capabilities, and ambient context pressure (`gui_agent_chat` section `0x1F`).
public struct AgentModelRouting: Sendable, Equatable {
    public let routeLabel: String
    public let credentialProfile: String
    public let capabilitiesLabel: String
    public let contextPressurePercent: UInt8?
    public let contextPressureHigh: Bool
    public let sessionDetailsHint: String

    public init(
        routeLabel: String,
        credentialProfile: String,
        capabilitiesLabel: String,
        contextPressurePercent: UInt8? = nil,
        contextPressureHigh: Bool = false,
        sessionDetailsHint: String = "SPC m u"
    ) {
        self.routeLabel = routeLabel
        self.credentialProfile = credentialProfile
        self.capabilitiesLabel = capabilitiesLabel
        self.contextPressurePercent = contextPressurePercent
        self.contextPressureHigh = contextPressureHigh
        self.sessionDetailsHint = sessionDetailsHint
    }
}

/// The session and request identity carried by a committed turn control.
public struct AgentStopTarget: Sendable, Equatable {
    public let sessionID: String
    public let requestID: String
    public let keyHint: String?

    public init(sessionID: String, requestID: String, keyHint: String? = nil) {
        self.sessionID = sessionID
        self.requestID = requestID
        self.keyHint = keyHint
    }
}

/// Queue insertion position of an exact displayed Agent turn.
public struct AgentQueueTarget: Sendable, Equatable {
    public let turn: AgentStopTarget
    public let sequence: UInt64

    public init(turn: AgentStopTarget, sequence: UInt64) {
        self.turn = turn
        self.sequence = sequence
    }
}

/// Config setting value encoded in GUI config actions and state pushes.
public enum SettingValue: Sendable, Equatable {
    case bool(Bool)
    case int(Int)
    case string(String)
    case atom(String)
    case float(Double)
}

/// Semantic severity for one editor notification.
public enum NotificationLevel: Sendable, Equatable {
    case info
    case warning
    case error
    case success
    case progress
    case unknown(UInt8)

    public init(rawValue: UInt8) {
        switch rawValue {
        case 0: self = .info
        case 1: self = .warning
        case 2: self = .error
        case 3: self = .success
        case 4: self = .progress
        default: self = .unknown(rawValue)
        }
    }

    public var name: String {
        switch self {
        case .info: return "info"
        case .warning: return "warning"
        case .error: return "error"
        case .success: return "success"
        case .progress: return "progress"
        case .unknown(let rawValue): return "unknown \(rawValue)"
        }
    }
}

/// Semantic tool-approval decisions; wire values belong to the generated protocol.
/// The BEAM names the decision each approval card control sends, and the frontend sends it back unchanged.
public enum AgentApprovalDecision: Equatable, Sendable {
    case approve
    case approveSession
    case approveTurn
    case reject
    /// Trust the rule the displayed card names (a program and subcommand, with its access) for this session.
    case approveRuleSession
    /// Trust the rule the displayed card names in every later session in this project.
    case approveRuleProject
}

/// Namespace for the values the BEAM's protocol carries, read from the shared Rust core's committed snapshots.
public enum Wire {

    /// The displayed parent's activations and its optional, exact child pane.
    public struct SubagentPeek: Equatable, Sendable {
        public enum Action: UInt8, Sendable {
            case started = 0, sibling, brief, compose, submit, close, inspect, startedKey, insertText
        }

        public struct Rect: Equatable, Sendable {
            public let row: UInt16
            public let col: UInt16
            public let width: UInt16
            public let height: UInt16

            public init(row: UInt16, col: UInt16, width: UInt16, height: UInt16) {
                self.row = row
                self.col = col
                self.width = width
                self.height = height
            }
        }

        public struct Step: Equatable, Sendable {
            public let entryID: UInt32
            public let token: String
            public let label: String
            public let report: String

            public init(entryID: UInt32, token: String, label: String, report: String) {
                self.entryID = entryID
                self.token = token
                self.label = label
                self.report = report
            }
        }

        public struct Sibling: Equatable, Sendable, Identifiable {
            public let token: String
            public let title: String
            public let state: UInt8
            public var id: String { token }

            public init(token: String, title: String, state: UInt8) {
                self.token = token
                self.title = title
                self.state = state
            }
        }

        public struct Pane: Equatable, Sendable {
            public let windowID: UInt16
            public let parentRect: Rect
            public let peekRect: Rect
            public let token: String
            public let parent: String
            public let title: String
            public let state: UInt8
            public let elapsed: String
            public let index: UInt16
            public let siblings: [Sibling]
            public let brief: String
            public let result: String
            public let prompt: String
            public let cursorRow: UInt32
            public let cursorColumn: UInt32
            public let flags: UInt8
            public let notice: String
            /// Whether `prompt` shows U+FFFD for bytes the BEAM sent that are not UTF-8, so a byte offset measured in it does not name a byte of the BEAM's draft.
            public let promptIsLossy: Bool

            public init(windowID: UInt16, parentRect: Rect, peekRect: Rect, token: String, parent: String, title: String, state: UInt8, elapsed: String, index: UInt16, siblings: [Sibling], brief: String, result: String, prompt: String, cursorRow: UInt32, cursorColumn: UInt32, flags: UInt8, notice: String, promptIsLossy: Bool = false) {
                self.windowID = windowID
                self.parentRect = parentRect
                self.peekRect = peekRect
                self.token = token
                self.parent = parent
                self.title = title
                self.state = state
                self.elapsed = elapsed
                self.index = index
                self.siblings = siblings
                self.brief = brief
                self.result = result
                self.prompt = prompt
                self.cursorRow = cursorRow
                self.cursorColumn = cursorColumn
                self.flags = flags
                self.notice = notice
                self.promptIsLossy = promptIsLossy
            }

            public var focused: Bool { flags & 1 != 0 }
            public var editing: Bool { flags & 2 != 0 }
            public var briefOpen: Bool { flags & 4 != 0 }
            public var sending: Bool { flags & 8 != 0 }
            public var hasResult: Bool { flags & 16 != 0 }
        }

        public enum SettingSource: UInt8, Equatable, Sendable {
            case unavailable = 0
            case unsupported = 1
            case inherited = 2
            case explicit = 3
        }

        /// Structured details from `gui_subagent_peek_details` (0xC4), matched strictly by `(windowID, token)`.
        public struct Details: Equatable, Sendable {
            public let windowID: UInt16
            public let token: String
            public let assignment: String
            public let model: String
            public let modelSource: SettingSource
            public let thinkingLevel: String
            public let thinkingSource: SettingSource
            public let briefBlocks: [AgentMarkdownBlock]

            public init(
                windowID: UInt16,
                token: String,
                assignment: String,
                model: String,
                modelSource: SettingSource,
                thinkingLevel: String,
                thinkingSource: SettingSource,
                briefBlocks: [AgentMarkdownBlock] = []
            ) {
                self.windowID = windowID
                self.token = token
                self.assignment = assignment
                self.model = model
                self.modelSource = modelSource
                self.thinkingLevel = thinkingLevel
                self.thinkingSource = thinkingSource
                self.briefBlocks = briefBlocks
            }
        }

        public let parentWindowID: UInt16
        public let steps: [Step]
        public let pane: Pane?
        public static let empty = SubagentPeek(parentWindowID: 0, steps: [], pane: nil)

        public init(parentWindowID: UInt16, steps: [Step], pane: Pane?) {
            self.parentWindowID = parentWindowID
            self.steps = steps
            self.pane = pane
        }
    }

    /// A committed projection of the current conversation's queued inputs.
    public struct AgentQueue: Sendable, Equatable {
        public enum Action: UInt8, Sendable {
            case select = 0, remove = 1, pasteAfter = 2, pasteBefore = 3, edit = 4, close = 5, composer = 6
            /// Sends a waiting message now, so Minga reads it after its current step.
            case sendNow = 7
        }

        public struct Origin: Sendable, Equatable, Hashable {
            public let workspaceID: UInt32
            public let recordID: String

            public init(workspaceID: UInt32, recordID: String) {
                self.workspaceID = workspaceID
                self.recordID = recordID
            }
        }

        public struct Hint: Sendable, Equatable {
            public let action: Action
            public let key: String
            public let label: String

            public init(action: Action, key: String, label: String) {
                self.action = action
                self.key = key
                self.label = label
            }
        }

        public struct RowIdentity: Sendable, Equatable {
            public let id: UInt64
            public let revision: UInt64

            public init(id: UInt64, revision: UInt64) {
                self.id = id
                self.revision = revision
            }

            public var isValid: Bool { id != 0 && revision != 0 }
        }

        public struct Row: Sendable, Equatable, Identifiable {
            public enum Kind: UInt8, Sendable {
                case steering = 0, followUp = 1
            }

            public let identity: RowIdentity
            public let kind: Kind
            public let label: String
            /// The message's first lines as typed, line breaks kept.
            public let preview: String
            public let attachmentCount: UInt16
            /// How many lines the preview leaves out; the row says "N more lines".
            public let moreLines: UInt16
            /// Whether the row offers send now: a message waiting for the turn to end while Minga works.
            public let sendNow: Bool
            /// What goes with the message, each by its label.
            public let attachments: [String]
            public var id: UInt64 { identity.id }

            public init(identity: RowIdentity, kind: Kind, label: String, preview: String, attachmentCount: UInt16, moreLines: UInt16 = 0, sendNow: Bool = false, attachments: [String] = []) {
                self.identity = identity
                self.kind = kind
                self.label = label
                self.preview = preview
                self.attachmentCount = attachmentCount
                self.moreLines = moreLines
                self.sendNow = sendNow
                self.attachments = attachments
            }
        }

        public let focused: Bool
        public let origin: Origin
        public let title: String
        public let summary: String
        public let removedNote: String
        public let selectedID: UInt64?
        public let hints: [Hint]
        public let pending: [Row]
        public let removed: [Row]
        public let empty: EmptyList?

        public init(
            focused: Bool, origin: Origin, title: String, summary: String, removedNote: String,
            selectedID: UInt64?, hints: [Hint], pending: [Row], removed: [Row], empty: EmptyList?
        ) {
            self.focused = focused
            self.origin = origin
            self.title = title
            self.summary = summary
            self.removedNote = removedNote
            self.selectedID = selectedID
            self.hints = hints
            self.pending = pending
            self.removed = removed
            self.empty = empty
        }
    }

    /// Identifies which shared structured list surface a `gui_structured_list` command or `surface_action` targets.
    public enum StructuredListSurface: UInt8, Equatable, Hashable, Sendable {
        case diagnostics = 0
        case quickfix = 1
        case output = 2
        case installOutput = 3
        case observatory = 4
        case editTimeline = 5
        case extensionSidebar = 7
        case snapshotDrawer = 8
    }

    /// Disjoint surface ID carried on `surface_action` (`0x89`) and `surface_action_payload` (`0x8A`): `0..127` structured lists, `128..191` popover cards, `192..255` dedicated surfaces.
    public enum SurfaceID: Equatable, Hashable, Sendable {
        /// Singleton offer id carried by singleton semantic surfaces (`192`, `193`, `194`).
        public static let singletonOffer: UInt64 = 1

        case structuredList(StructuredListSurface)
        case popoverCard(PopoverCardSurface)
        case singleton(SingletonSurface)

        public var rawValue: UInt8 {
            switch self {
            case .structuredList(let surface): return surface.rawValue
            case .popoverCard(let surface): return surface.rawValue
            case .singleton(let surface): return surface.rawValue
            }
        }
    }

    /// Identifies which singleton semantic surface a `surface_action` (`0x89`) or `surface_action_payload` (`0x8A`) targets.
    public enum SingletonSurface: UInt8, Equatable, Hashable, Sendable {
        case emptyState = 192
        case newProjectModal = 193
        case onboarding = 194
        case messageImages = 195
        case remoteConversation = 196
        case agentErrorRecovery = 198
        case extensionCardFocus = 199
        case agentDraftAttachments = 201
    }

    /// Identifies which shared popover card surface a `gui_popover_card` command or `surface_action` targets.
    public enum PopoverCardSurface: UInt8, Equatable, Hashable, Sendable {
        case hover = 128
        case signatureHelp = 129
        case floatPopup = 130
        case extensionPanel = 131
        case mcpStatus = 132
    }

    /// Where a popover card surface is placed relative to the anchor or window.
    public enum PopoverPlacement: UInt8, Equatable, Sendable {
        case anchoredAbove = 0
        case anchoredBelow = 1
        case floating = 2
        case dockBottom = 3
        case dockRight = 4
        case anchoredChrome = 5
    }

    /// Semantic chrome trigger that a chrome-anchored popover attaches to.
    public enum ChromeAnchor: UInt8, Equatable, Sendable {
        case none = 0
        case modelineMcp = 1
        case headerNodes = 2
        case modelineNodes = 3
    }

    /// Preferred sizing tier for a popover card.
    public enum PopoverSize: UInt8, Equatable, Sendable {
        case compact = 0
        case medium = 1
        case large = 2
    }

    /// How a docked or sized popover card specifies its primary extent.
    public enum PopoverExtentKind: UInt8, Equatable, Sendable {
        case auto = 0
        case percent = 1
        case lines = 2
    }

    /// Semantic and syntax color tone for popover card actions, spans, and blocks.
    public enum PopoverTone: UInt8, Equatable, Sendable {
        case none = 0
        case accent = 1
        case muted = 2
        case error = 3
        case warning = 4
        case info = 5
        case hint = 6
        case done = 7
        case minga = 8
        case syntaxKeyword = 16
        case syntaxFunction = 17
        case syntaxType = 18
        case syntaxString = 19
        case syntaxNumber = 20
        case syntaxComment = 21
        case syntaxOperator = 22
        case syntaxConstant = 23
        case syntaxVariable = 24
        case syntaxPunctuation = 25
        case syntaxAttribute = 26
        case syntaxModule = 27
    }

    /// Content block kind inside a popover card body.
    public enum PopoverBlockKind: UInt8, Equatable, Sendable {
        case paragraph = 0
        case heading = 1
        case code = 2
        case codeHeader = 3
        case blockquote = 4
        case listItem = 5
        case rule = 6
        case keyValue = 7
        case tableHeader = 8
        case tableRow = 9
        case progress = 10
        case treeRow = 11
        case empty = 12
    }

    /// Behavior flags on a popover card surface (`docs/protocol_schema.toml`, `gui_popover_card`).
    public struct PopoverCardFlags: OptionSet, Equatable, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }

        public static let selectableText = PopoverCardFlags(rawValue: 0x01)
        public static let protectCaret = PopoverCardFlags(rawValue: 0x02)
        public static let dismissOnOutsideClick = PopoverCardFlags(rawValue: 0x04)
        public static let occludePointer = PopoverCardFlags(rawValue: 0x08)
        public static let noShadow = PopoverCardFlags(rawValue: 0x10)
    }

    /// Presentation flags on a popover block (`docs/protocol_schema.toml`, `popover_block`).
    public struct PopoverBlockFlags: OptionSet, Equatable, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }

        public static let selected = PopoverBlockFlags(rawValue: 0x01)
        public static let expandable = PopoverBlockFlags(rawValue: 0x02)
        public static let expanded = PopoverBlockFlags(rawValue: 0x04)
        public static let compactHide = PopoverBlockFlags(rawValue: 0x08)
    }

    /// Presentation flags on a popover inline span (`docs/protocol_schema.toml`, `popover_span`).
    public struct PopoverSpanFlags: OptionSet, Equatable, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }

        public static let bold = PopoverSpanFlags(rawValue: 0x01)
        public static let italic = PopoverSpanFlags(rawValue: 0x02)
        public static let monospace = PopoverSpanFlags(rawValue: 0x04)
        public static let underline = PopoverSpanFlags(rawValue: 0x08)
        public static let selectedLink = PopoverSpanFlags(rawValue: 0x10)
    }

    /// One footer or header action offered by a popover card.
    public struct PopoverAction: Equatable, Sendable {
        /// The declared input of this footer control, including an empty payload.
        public struct Payload: Equatable, Sendable {
            public let rowID: UInt64
            public let auxID: UInt64
            public let bytes: Data

            public init(rowID: UInt64, auxID: UInt64, bytes: Data) {
                self.rowID = rowID
                self.auxID = auxID
                self.bytes = bytes
            }
        }

        public let actionID: String
        public let label: String
        public let key: String
        public let accessibilityLabel: String
        public let tone: PopoverTone
        public let payload: Payload?

        public init(
            actionID: String, label: String, key: String = "",
            accessibilityLabel: String = "", tone: PopoverTone = .none, payload: Payload? = nil
        ) {
            self.actionID = actionID
            self.label = label
            self.key = key
            self.accessibilityLabel = accessibilityLabel
            self.tone = tone
            self.payload = payload
        }
    }

    /// One styled inline span inside a popover block.
    public struct PopoverSpan: Equatable, Sendable {
        public let tone: PopoverTone
        public let flags: PopoverSpanFlags
        public let linkID: UInt64
        public let text: String

        public init(
            tone: PopoverTone = .none, flags: PopoverSpanFlags = [],
            linkID: UInt64 = 0, text: String
        ) {
            self.tone = tone
            self.flags = flags
            self.linkID = linkID
            self.text = text
        }
    }

    /// One content block inside a popover card body.
    public struct PopoverBlock: Equatable, Sendable {
        public let kind: PopoverBlockKind
        public let tone: PopoverTone
        public let flags: PopoverBlockFlags
        public let level: UInt8
        public let value: UInt16
        public let id: UInt64
        public let label: String
        public let text: String
        public let spans: [PopoverSpan]
        public let cells: [String]

        public init(
            kind: PopoverBlockKind, tone: PopoverTone = .none, flags: PopoverBlockFlags = [],
            level: UInt8 = 0, value: UInt16 = 0, id: UInt64 = 0,
            label: String = "", text: String = "",
            spans: [PopoverSpan] = [], cells: [String] = []
        ) {
            self.kind = kind
            self.tone = tone
            self.flags = flags
            self.level = level
            self.value = value
            self.id = id
            self.label = label
            self.text = text
            self.spans = spans
            self.cells = cells
        }
    }

    /// One committed popover card surface as the shared Rust core holds it.
    public struct PopoverCard: Equatable, Sendable, Identifiable {
        public let surface: PopoverCardSurface
        public let cardID: UInt64
        public let offer: UInt64
        public let placement: PopoverPlacement
        public let sizeHint: PopoverSize
        public let extentKind: PopoverExtentKind
        public let extentValue: UInt16
        public let anchorRow: UInt16
        public let anchorCol: UInt16
        public let focused: Bool
        public let flags: PopoverCardFlags
        public let scrollOffset: UInt16
        public let title: String
        public let subtitle: String
        public let badge: String
        public let chromeAnchor: ChromeAnchor
        public let actions: [PopoverAction]
        public let blocks: [PopoverBlock]

        public var id: UInt64 { cardID }
        public var isVisible: Bool { offer != 0 }

        public init(
            surface: PopoverCardSurface, cardID: UInt64 = 0, offer: UInt64,
            placement: PopoverPlacement = .anchoredAbove, sizeHint: PopoverSize = .medium,
            extentKind: PopoverExtentKind = .auto, extentValue: UInt16 = 0,
            anchorRow: UInt16 = 0, anchorCol: UInt16 = 0, focused: Bool = false,
            flags: PopoverCardFlags = [], scrollOffset: UInt16 = 0,
            title: String = "", subtitle: String = "", badge: String = "",
            chromeAnchor: ChromeAnchor = .none,
            actions: [PopoverAction] = [], blocks: [PopoverBlock] = []
        ) {
            self.surface = surface
            self.cardID = cardID
            self.offer = offer
            self.placement = placement
            self.sizeHint = sizeHint
            self.extentKind = extentKind
            self.extentValue = extentValue
            self.anchorRow = anchorRow
            self.anchorCol = anchorCol
            self.focused = focused
            self.flags = flags
            self.scrollOffset = scrollOffset
            self.title = title
            self.subtitle = subtitle
            self.badge = badge
            self.chromeAnchor = chromeAnchor
            self.actions = actions
            self.blocks = blocks
        }

        public static func hidden(surface: PopoverCardSurface, cardID: UInt64 = 0) -> PopoverCard {
            PopoverCard(surface: surface, cardID: cardID, offer: 0)
        }
    }

    /// Placement slot of a structured list surface (`docs/protocol_schema.toml`, `gui_structured_list`).
    public enum StructuredListPlacement: UInt8, Equatable, Sendable {
        case drawer = 0
        case sidebar = 1
        case strip = 2
    }

    /// High-level lifecycle status displayed in a structured list surface header.
    public enum StructuredListStatus: UInt8, Equatable, Sendable {
        case ready = 0
        case loading = 1
        case empty = 2
        case error = 3
        case waiting = 4
        case working = 5
    }

    /// Placement/role of a `StructuredListControl` entry.
    public enum StructuredListControlKind: UInt8, Equatable, Sendable {
        case toolbar = 0
        case filter = 1
        case footer = 2
        case rowAction = 3
    }

    /// Flags on a `StructuredListControl` entry (`docs/protocol_schema.toml`, `structured_list_control`).
    public struct StructuredListControlFlags: OptionSet, Equatable, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }

        public static let active = StructuredListControlFlags(rawValue: 0x01)
        public static let disabled = StructuredListControlFlags(rawValue: 0x02)
    }

    /// Semantic color tone carried by a structured list row, banner, or control.
    public enum StructuredListTone: UInt8, Equatable, Sendable {
        case none = 0
        case accent = 1
        case error = 2
        case warning = 3
        case info = 4
        case hint = 5
        case success = 6
        case muted = 7
    }

    /// Semantic leading glyph carried by a structured list row.
    public enum StructuredListGlyph: UInt8, Equatable, Sendable {
        case none = 0
        case error = 1
        case warning = 2
        case info = 3
        case hint = 4
        case currentArrow = 5
        case waiting = 6
        case working = 7
        case done = 8
        case failed = 9
        case supervisor = 10
        case buffer = 11
        case agentSession = 12
        case lsp = 13
        case service = 14
        case worker = 15
        case gitModified = 16
        case gitAdded = 17
        case gitDeleted = 18
        case gitRenamed = 19
        case gitCopied = 20
        case gitUntracked = 21
        case gitConflicted = 22
        case debug = 23
    }

    /// Behavior flags on a structured list surface (`docs/protocol_schema.toml`, `gui_structured_list`).
    public struct StructuredListFlags: OptionSet, Equatable, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }

        public static let requiresFocusForHitTesting = StructuredListFlags(rawValue: 0x01)
        public static let selectionOnlyWhenFocused = StructuredListFlags(rawValue: 0x02)
        public static let showCurrentArrow = StructuredListFlags(rawValue: 0x04)
        public static let follow = StructuredListFlags(rawValue: 0x08)
        public static let resizable = StructuredListFlags(rawValue: 0x10)
        public static let contiguousIDs = StructuredListFlags(rawValue: 0x20)
        public static let selectableText = StructuredListFlags(rawValue: 0x40)
        public static let filtersChanged = StructuredListFlags(rawValue: 0x80)
    }

    /// Presentation flags on a structured list row (`docs/protocol_schema.toml`, `structured_list_row`).
    public struct StructuredListRowFlags: OptionSet, Equatable, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }

        public static let titleAccent = StructuredListRowFlags(rawValue: 0x01)
        public static let titleTruncateHead = StructuredListRowFlags(rawValue: 0x02)
        public static let tinted = StructuredListRowFlags(rawValue: 0x04)
        public static let edgeMark = StructuredListRowFlags(rawValue: 0x08)
        public static let actionable = StructuredListRowFlags(rawValue: 0x10)
        public static let expandable = StructuredListRowFlags(rawValue: 0x20)
        public static let expanded = StructuredListRowFlags(rawValue: 0x40)
        public static let sectionHeader = StructuredListRowFlags(rawValue: 0x80)
    }

    /// One interactive control on a structured list surface or row.
    public struct StructuredListControl: Equatable, Sendable {
        public let kind: StructuredListControlKind
        public let key: String
        public let label: String
        public let value: String
        public let actionID: String
        public let accessibilityLabel: String
        public let tone: StructuredListTone
        public let flags: StructuredListControlFlags

        public init(
            kind: StructuredListControlKind, key: String = "", label: String, value: String = "",
            actionID: String, accessibilityLabel: String = "", tone: StructuredListTone = .none,
            flags: StructuredListControlFlags = []
        ) {
            self.kind = kind
            self.key = key
            self.label = label
            self.value = value
            self.actionID = actionID
            self.accessibilityLabel = accessibilityLabel
            self.tone = tone
            self.flags = flags
        }
    }

    /// Optional inline banner displayed above a structured list surface (`id == 0` means absent).
    public struct StructuredListBanner: Equatable, Sendable {
        public let id: UInt64
        public let tone: StructuredListTone
        public let message: String
        public let actionID: String
        public let actionLabel: String

        public init(id: UInt64, tone: StructuredListTone = .none, message: String, actionID: String = "", actionLabel: String = "") {
            self.id = id
            self.tone = tone
            self.message = message
            self.actionID = actionID
            self.actionLabel = actionLabel
        }
    }

    /// One header hint pill on a structured list surface. Empty `actionID` means passive display hint.
    public struct StructuredListHint: Equatable, Sendable {
        public let key: String
        public let label: String
        public let actionID: String
        public let accessibilityLabel: String

        public init(key: String, label: String, actionID: String = "", accessibilityLabel: String = "") {
            self.key = key
            self.label = label
            self.actionID = actionID
            self.accessibilityLabel = accessibilityLabel
        }
    }

    /// One row of a structured list surface, ordered by strictly ascending non-zero id.
    public struct StructuredListRow: Identifiable, Equatable, Sendable {
        public let id: UInt64
        public let parentID: UInt64
        public let depth: UInt8
        public let glyph: StructuredListGlyph
        public let tone: StructuredListTone
        public let flags: StructuredListRowFlags
        public let icon: String
        public let title: String
        public let subtitle: String
        public let badge: String
        public let meta: String
        public let samples: [Float]
        public let actions: [StructuredListControl]

        public init(
            id: UInt64, parentID: UInt64 = 0, depth: UInt8 = 0,
            glyph: StructuredListGlyph = .none, tone: StructuredListTone = .none,
            flags: StructuredListRowFlags = [], icon: String = "", title: String,
            subtitle: String = "", badge: String = "", meta: String = "",
            samples: [Float] = [], actions: [StructuredListControl] = []
        ) {
            self.id = id
            self.parentID = parentID
            self.depth = depth
            self.glyph = glyph
            self.tone = tone
            self.flags = flags
            self.icon = icon
            self.title = title
            self.subtitle = subtitle
            self.badge = badge
            self.meta = meta
            self.samples = samples
            self.actions = actions
        }
    }

    /// The committed structured list surface metadata (rows live in `StructuredListState.rows` so append frames stay lazy).
    public struct StructuredList: Equatable, Sendable {
        public let surface: StructuredListSurface
        public let instanceID: UInt64
        public let placement: UInt8
        public let offer: UInt64
        public let focused: Bool
        public let flags: StructuredListFlags
        public let status: StructuredListStatus
        public let statusLabel: String
        public let heightPercent: UInt8
        public let selectedID: UInt64
        public let currentID: UInt64
        public let markedID: UInt64
        public let anchorID: UInt64
        public let resumeGeneration: UInt32
        public let scrollSequence: UInt32
        public let title: String
        public let subtitle: String
        public let footerCaption: String
        public let hints: [StructuredListHint]
        public let controls: [StructuredListControl]
        public let banner: StructuredListBanner?
        public let empty: EmptyList?
        public let firstRetainedID: UInt64
        public let rows: [StructuredListRow]

        public init(
            surface: StructuredListSurface, instanceID: UInt64 = 0, placement: UInt8 = 0,
            offer: UInt64, focused: Bool, flags: StructuredListFlags,
            status: StructuredListStatus = .ready, statusLabel: String = "",
            heightPercent: UInt8 = 0, selectedID: UInt64, currentID: UInt64,
            markedID: UInt64 = 0, anchorID: UInt64 = 0, resumeGeneration: UInt32 = 0,
            scrollSequence: UInt32 = 0, title: String, subtitle: String = "",
            footerCaption: String = "", hints: [StructuredListHint],
            controls: [StructuredListControl] = [], banner: StructuredListBanner? = nil,
            empty: EmptyList?, firstRetainedID: UInt64 = 0, rows: [StructuredListRow] = []
        ) {
            self.surface = surface
            self.instanceID = instanceID
            self.placement = placement
            self.offer = offer
            self.focused = focused
            self.flags = flags
            self.status = status
            self.statusLabel = statusLabel
            self.heightPercent = heightPercent
            self.selectedID = selectedID
            self.currentID = currentID
            self.markedID = markedID
            self.anchorID = anchorID
            self.resumeGeneration = resumeGeneration
            self.scrollSequence = scrollSequence
            self.title = title
            self.subtitle = subtitle
            self.footerCaption = footerCaption
            self.hints = hints
            self.controls = controls
            self.banner = banner
            self.empty = empty
            self.firstRetainedID = firstRetainedID
            self.rows = rows
        }

        /// Returns a hidden surface retaining no rows.
        public static func hidden(surface: StructuredListSurface) -> StructuredList {
            StructuredList(
                surface: surface, placement: 0, offer: 0, focused: false, flags: [],
                selectedID: 0, currentID: 0, title: "", hints: [], empty: nil, rows: []
            )
        }
    }

    /// Rendered log text and row identity; source authority never leaves the editor.
    public struct OutputDrawerRow: Identifiable, Equatable, Sendable {
        public let id: UInt32
        public let level: MessageLevel
        public let subsystem: MessageSubsystem
        public let tsSecs: UInt32
        public let hasSource: Bool
        public let text: String

        public init(id: UInt32, level: MessageLevel, subsystem: MessageSubsystem, tsSecs: UInt32, hasSource: Bool, text: String) {
            self.id = id
            self.level = level
            self.subsystem = subsystem
            self.tsSecs = tsSecs
            self.hasSource = hasSource
            self.text = text
        }
    }

    /// Typed input payload following the exact displayed offer and stream.
    public enum OutputDrawerIntent: Equatable, Sendable {
        case close
        case visit(UInt32)
        case toggleLevel(UInt8)
        case toggleSubsystem(UInt8)
        case query(String)
        case resetFilters
        case scrolledAway(UInt32, sequence: UInt32)
        case latest
        case resize(UInt8)
        case select(UInt32)
        case openQuery
        case openLevels
        case openSubsystems
        case viewport(UInt32, resumeGeneration: UInt32)
    }

    /// The tasks drawer (`*minga-tasks*`): every task Minga is working on, as the BEAM wrote it (gui_tasks_drawer).
    public struct TasksDrawer: Sendable, Equatable {
        /// A key and what it does.
        public struct Hint: Sendable, Equatable {
            public let key: String
            public let label: String
            public init(key: String, label: String) {
                self.key = key
                self.label = label
            }
        }

        /// One task or subagent row. `id` is the row's identity; clicks carry it back.
        public struct Row: Sendable, Equatable, Identifiable {
            public let id: String
            public let depth: UInt8
            public let isLastChild: Bool
            public let isSelected: Bool
            public let state: SpineState?
            public let title: String
            public let words: String
            public let age: String
            public let detail: [String]
            public let actions: [Hint]
            /// Request identity shown by the row, or zero if it offers no approval.
            public let approvalOffer: UInt64

            public init(
                id: String, depth: UInt8, isLastChild: Bool, isSelected: Bool, state: SpineState?,
                title: String, words: String, age: String, detail: [String], actions: [Hint],
                approvalOffer: UInt64 = 0
            ) {
                self.id = id
                self.depth = depth
                self.isLastChild = isLastChild
                self.isSelected = isSelected
                self.state = state
                self.title = title
                self.words = words
                self.age = age
                self.detail = detail
                self.actions = actions
                self.approvalOffer = approvalOffer
            }
        }

        public let visible: Bool
        public let focused: Bool
        public let name: String
        public let title: String
        public let note: String
        public let counts: [(state: SpineState, count: Int)]
        public let hints: [Hint]
        public let rows: [Row]
        /// What the drawer shows: the list, one request's diff, or one task's output.
        public enum View: UInt8, Sendable { case list = 0, diff = 1, output = 2 }
        public let view: View
        public let viewTitle: String
        public let viewLines: [String]
        /// Each view line's number in the file a request's diff changes, 0 where a line has none; empty when no line is numbered.
        public let viewLineNumbers: [UInt32]
        public let viewOffset: Int
        /// A question the drawer is asking (a stop to confirm, or the shown request's "Create lib/a.ex?"), or empty.
        public let prompt: String
        /// The empty-state anatomy when the drawer has no tasks: what happened, why, and the next steps.
        public let empty: EmptyList?
        /// The decision offer for a key while this drawer owns the keyboard.
        public let keyOffer: UInt64

        public init(
            visible: Bool, focused: Bool, name: String, title: String, note: String,
            counts: [(state: SpineState, count: Int)], hints: [Hint], rows: [Row],
            view: View = .list, viewTitle: String = "", viewLines: [String] = [], viewLineNumbers: [UInt32] = [],
            viewOffset: Int = 0, prompt: String = "", empty: EmptyList? = nil, keyOffer: UInt64 = 0
        ) {
            self.visible = visible
            self.focused = focused
            self.name = name
            self.title = title
            self.note = note
            self.counts = counts
            self.hints = hints
            self.rows = rows
            self.view = view
            self.viewTitle = viewTitle
            self.viewLines = viewLines
            self.viewLineNumbers = viewLineNumbers
            self.viewOffset = viewOffset
            self.prompt = prompt
            self.empty = empty
            self.keyOffer = keyOffer
        }

        public static let hidden = TasksDrawer(
            visible: false, focused: false, name: "", title: "", note: "", counts: [], hints: [], rows: []
        )

        public static func == (lhs: TasksDrawer, rhs: TasksDrawer) -> Bool {
            lhs.visible == rhs.visible && lhs.focused == rhs.focused && lhs.name == rhs.name
                && lhs.title == rhs.title && lhs.note == rhs.note && lhs.hints == rhs.hints && lhs.rows == rhs.rows
                && lhs.view == rhs.view && lhs.viewTitle == rhs.viewTitle && lhs.viewLines == rhs.viewLines
                && lhs.viewLineNumbers == rhs.viewLineNumbers
                && lhs.viewOffset == rhs.viewOffset && lhs.prompt == rhs.prompt && lhs.empty == rhs.empty
                && lhs.keyOffer == rhs.keyOffer
                && lhs.counts.map(\.state) == rhs.counts.map(\.state) && lhs.counts.map(\.count) == rhs.counts.map(\.count)
        }
    }

    /// Structured presentation of the logical Review buffer. Ranges are UTF-8 byte offsets.
    public struct TaskReview: Sendable, Equatable {
        public enum Kind: UInt8, Sendable {
            case header, actions, task, summary, section, file, change, diff, outcome, emptyAction, hint, space
        }
        public enum Role: UInt8, Sendable {
            case plain, title, meta, section, file, done, blocked, key, primaryKey, keepKey, rejectKey,
                 action, primaryAction, position, current, hunk, added, removed, diffCode, addition, removal, state, connector
        }
        public struct Field: Sendable, Equatable {
            public let role: Role
            public let state: UInt8
            public let action: UInt8
            public let firstByte: UInt32
            public let lastByte: UInt32
            public let text: String
            public init(role: Role, state: UInt8, action: UInt8, firstByte: UInt32, lastByte: UInt32, text: String) {
                self.role = role; self.state = state; self.action = action
                self.firstByte = firstByte; self.lastByte = lastByte; self.text = text
            }
        }
        public struct Node: Sendable, Equatable, Identifiable {
            public let id: String
            public let parentID: String
            public let kind: Kind
            public let line: UInt32
            public let flags: UInt8
            public let fields: [Field]
            public var expandable: Bool { flags & 1 != 0 }
            public var newFile: Bool { flags & 2 != 0 }
            public var pinned: Bool { line >= 0xFFFFFFF0 }
            public init(id: String, parentID: String, kind: Kind, line: UInt32, flags: UInt8, fields: [Field]) {
                self.id = id; self.parentID = parentID; self.kind = kind
                self.line = line; self.flags = flags; self.fields = fields
            }
        }
        public let windowID: UInt16
        public let generation: UInt64
        public let offer: UInt64
        public let selectedLine: UInt32?
        public let closedGroups: Set<UInt32>
        public let replaceNodes: Bool
        public let nodes: [Node]
        public init(windowID: UInt16, generation: UInt64, offer: UInt64, selectedLine: UInt32?,
                    closedGroups: Set<UInt32>, replaceNodes: Bool, nodes: [Node]) {
            self.windowID = windowID; self.generation = generation; self.offer = offer
            self.selectedLine = selectedLine; self.closedGroups = closedGroups
            self.replaceNodes = replaceNodes; self.nodes = nodes
        }
    }

    /// Exact action against a committed Review document, never a replacement row lookup.
    public enum TaskReviewIntent: Sendable, Equatable {
        case field(line: UInt32, index: UInt16)
        case keep, reject, keepAll
        case fit(columns: UInt16, rows: UInt16)
    }

    /// Resident semantic nodes, paired with the window's actual row store at frame commit.
    public struct TaskReviewDocument: Sendable, Equatable {
        public let windowID: UInt16
        public let generation: UInt64
        public let offer: UInt64
        public let selectedLine: UInt32?
        public let closedGroups: Set<UInt32>
        public let nodes: [UInt32: TaskReview.Node]
        public let pinned: [TaskReview.Node]
        public let sectionIDs: Set<String>
        public let selectedFileID: String?

        /// The document `update` makes, on `previous`'s nodes for a metadata update. Nil for a close, a metadata update `previous` cannot take, or nodes sharing a line or an id. A fold or selection that names no node is left out rather than refusing the review.
        public init?(update: TaskReview, previous: Self?) {
            guard update.generation != 0 else { return nil }
            if update.replaceNodes {
                var nodes: [UInt32: TaskReview.Node] = [:]
                var identities: Set<String> = []
                for node in update.nodes {
                    guard nodes.updateValue(node, forKey: node.line) == nil,
                          identities.insert(node.id).inserted else { return nil }
                }
                self.nodes = nodes
                pinned = update.nodes.filter(\.pinned).sorted { $0.line < $1.line }
                sectionIDs = Set(update.nodes.lazy.filter { $0.kind == .section }.map(\.id))
            } else {
                guard let previous, previous.generation == update.generation,
                      previous.windowID == update.windowID, update.nodes.isEmpty else { return nil }
                nodes = previous.nodes
                pinned = previous.pinned
                sectionIDs = previous.sectionIDs
            }
            windowID = update.windowID; generation = update.generation; offer = update.offer
            // The core accepts a fold or selection that names no node (the BEAM's own golden folds lines no node starts), so the document shows the review without it: such a fold collapses nothing and such a selection selects nothing.
            let index = nodes
            let node = update.selectedLine.flatMap { index[$0] }
            selectedLine = node == nil ? nil : update.selectedLine
            closedGroups = update.closedGroups.filter { index[$0]?.expandable == true }
            if let node {
                selectedFileID = node.kind == .file ? node.id : node.parentID
            } else {
                selectedFileID = nil
            }
        }
    }

    /// The keyboard owner named by a committed BEAM frame.
    public struct FocusOwner: Sendable, Equatable {
        /// Native responder kinds, projected directly from the wire byte.
        public enum Responder: UInt8, CaseIterable, Sendable {
            case editorView = 0, pickerQuery = 1, searchQuery = 2, inlineEdit = 3
        }

        public let responder: UInt8
        public let surface: UInt8
        public let windowID: UInt32
        public let generation: UInt32

        public init(responder: UInt8, surface: UInt8, windowID: UInt32, generation: UInt32) {
            self.responder = responder
            self.surface = surface
            self.windowID = windowID
            self.generation = generation
        }

        /// Typed policy projection; never inferred from GUI state.
        public var responderKind: Responder? { Responder(rawValue: responder) }

        /// Parent Agent conversation and its peek share the editor responder.
        public var ownsAgentConversation: Bool { surface == 2 }

        /// The conversation's queue has its own keymap but uses the editor responder.
        public static let agentQueueSurface: UInt8 = 15
        public var ownsAgentQueue: Bool { surface == Self.agentQueueSurface }
    }

    // MARK: - Notifications

    /// A BEAM-owned editor notification decoded from gui_notifications.
    public struct EditorNotification: Sendable {
        public let id: String
        public let level: NotificationLevel
        public let flags: UInt8
        public let createdAt: UInt64
        public let updatedAt: UInt64
        public let autoDismissMs: UInt32?
        public let title: String
        public let body: String
        public let source: String
        public let actions: [NotificationAction]
        /// How often the same failure was reported while its card showed; 1 the first time.
        public let repeatCount: UInt16

        public var dismissable: Bool { flags & 0x01 != 0 }
        /// Flag bit 1: the actions are button chips with short `SPC !` keys, and the card carries no Messages action (docs/GUI_PROTOCOL.md, 0x99).
        public var chipActions: Bool { flags & 0x02 != 0 }

        public init(id: String, level: NotificationLevel, flags: UInt8, createdAt: UInt64, updatedAt: UInt64, autoDismissMs: UInt32?, title: String, body: String, source: String, actions: [NotificationAction], repeatCount: UInt16 = 1) {
            self.id = id
            self.level = level
            self.flags = flags
            self.createdAt = createdAt
            self.updatedAt = updatedAt
            self.autoDismissMs = autoDismissMs
            self.title = title
            self.body = body
            self.source = source
            self.actions = actions
            self.repeatCount = repeatCount
        }
    }

    /// An inline action decoded from a notification card.
    public struct NotificationAction: Sendable {
        public let id: String
        public let label: String
        /// The leader sequence that runs the action, shown beside its label; empty when none does.
        public let key: String

        public init(id: String, label: String, key: String = "") {
            self.id = id
            self.label = label
            self.key = key
        }
    }

    // MARK: - Settings

    /// Complete or incremental settings state from the BEAM.
    public struct ConfigState: Sendable {
        public let options: [String: SettingValue]
        public let themePreviews: [ThemePreview]
        public let keybindings: [KeybindingEntry]

        public init(options: [String: SettingValue], themePreviews: [ThemePreview], keybindings: [KeybindingEntry]) {
            self.options = options
            self.themePreviews = themePreviews
            self.keybindings = keybindings
        }
    }

    /// A compact built-in theme preview for the settings panel.
    public struct ThemePreview: Sendable, Identifiable {
        public let name: String
        public let atom: String
        public let editorBg: UInt32
        public let editorFg: UInt32
        public let accent: UInt32

        public var id: String { atom }

        public init(name: String, atom: String, editorBg: UInt32, editorFg: UInt32, accent: UInt32) {
            self.name = name
            self.atom = atom
            self.editorBg = editorBg
            self.editorFg = editorFg
            self.accent = accent
        }
    }

    /// A read-only keybinding row for the settings panel.
    public struct KeybindingEntry: Sendable, Identifiable {
        public let mode: String
        public let key: String
        public let command: String
        public let description: String

        public var id: String { "\(mode):\(key):\(command):\(description)" }

        public init(mode: String, key: String, command: String, description: String) {
            self.mode = mode
            self.key = key
            self.command = command
            self.description = description
        }
    }

    // MARK: - Project home

    /// The project home header decoded from gui_empty_state (0xA5, #4056): where you are.
    ///
    /// `title` is the project or folder name ("Minga" outside a project), `path` is home-relative,
    /// `status` is one line (branch and change count, or why there is no project), and `note` is an
    /// optional muted second line.
    public struct EmptyStateHeader: Sendable, Equatable {
        public let title: String
        public let path: String
        public let status: String
        public let note: String

        public init(title: String = "", path: String = "", status: String = "", note: String = "") {
            self.title = title
            self.path = path
            self.status = status
            self.note = note
        }
    }

    /// One project home row decoded from gui_empty_state (0xA5).
    ///
    /// `kind`: 1=recent file, 2=action, 4=project, 5=task. `jumpKey` is the number key that opens
    /// the row, `chord` the leader sequence an action runs. `detail` and `meta` are muted text after
    /// the label. `state` is a design-token state name ("needs_you") whose mark a task row draws.
    public struct EmptyStateItem: Sendable, Identifiable {
        public let kind: UInt8
        public let id: String
        public let label: String
        public let detail: String
        public let jumpKey: String
        public let chord: String
        public let icon: String
        public let iconColorRGB: UInt32
        public let meta: String
        public let state: String

        public init(kind: UInt8, id: String, label: String, detail: String, jumpKey: String, chord: String, icon: String, iconColorRGB: UInt32, meta: String = "", state: String = "") {
            self.kind = kind
            self.id = id
            self.label = label
            self.detail = detail
            self.jumpKey = jumpKey
            self.chord = chord
            self.icon = icon
            self.iconColorRGB = iconColorRGB
            self.meta = meta
            self.state = state
        }
    }

    /// A project home section decoded from gui_empty_state (0xA5).
    ///
    /// `sectionId`: 1=recent files, 4=recent projects, 5=Minga tasks, 6=next actions. `empty` is the
    /// muted line shown when the section has no rows.
    public struct EmptyStateSection: Sendable, Identifiable {
        public let sectionId: UInt8
        public let title: String
        public let empty: String
        public let items: [EmptyStateItem]

        public var id: UInt8 { sectionId }

        public init(sectionId: UInt8, title: String, items: [EmptyStateItem], empty: String = "") {
            self.sectionId = sectionId
            self.title = title
            self.empty = empty
            self.items = items
        }
    }

    // MARK: - BEAM Observatory

    /// A single process node decoded from the BEAM Observatory protocol message.
    public struct ObservatoryNode: Sendable {
        public let pid: String
        public let parentPid: String
        public let name: String
        public let processClass: UInt8
        public let depth: UInt8
        public let memory: UInt32
        public let messageQueueLen: UInt16
        public let reductions: UInt32
        public let sparkline: [Float]

        public init(pid: String, parentPid: String, name: String, processClass: UInt8, depth: UInt8, memory: UInt32, messageQueueLen: UInt16, reductions: UInt32, sparkline: [Float]) {
            self.pid = pid
            self.parentPid = parentPid
            self.name = name
            self.processClass = processClass
            self.depth = depth
            self.memory = memory
            self.messageQueueLen = messageQueueLen
            self.reductions = reductions
            self.sparkline = sparkline
        }
    }

    // MARK: - File tree

    /// A single file tree entry decoded from the semantic gui_file_tree protocol message.
    public struct FileTreeEntry: Sendable {
        public let pathHash: UInt32
        public let id: String
        public let path: String
        public let isDir: Bool
        public let isExpanded: Bool
        public let isSelected: Bool
        public let isFocused: Bool
        public let isActive: Bool
        public let isDirty: Bool
        public let isEditing: Bool
        public let isLastChild: Bool
        public let depth: UInt8
        public let gitStatus: UInt8
        public let diagnosticErrorCount: UInt16
        public let diagnosticWarningCount: UInt16
        public let diagnosticInfoCount: UInt16
        public let diagnosticHintCount: UInt16
        public let guides: [Bool]
        public let icon: String
        /// Per-row icon color (R, G, B), resolved from the active theme's icon palette.
        public let iconColorR: UInt8
        public let iconColorG: UInt8
        public let iconColorB: UInt8
        public let name: String
        public let relPath: String
        /// 0=new_file, 1=new_folder, 2=rename, 255=none.
        public let editingType: UInt8
        /// Pre-filled text for the editing field.
        public let editingText: String
        /// Whether `editingText` was not valid UTF-8, so it shows U+FFFD where the BEAM's bytes were and does not stand for them.
        public let editingTextIsLossy: Bool
        /// Whether `path` or `relPath` was not valid UTF-8, so it reads as "" and no local URL can be built from it.
        public let pathIsLossy: Bool
        /// BEAM-owned token for the admitted inline edit, or zero when no edit is active.
        public let editingToken: UInt32
        /// Extension-contributed familiarity/heat bucket 0...4, or 255 for none.
        public let heatLevel: UInt8

        public init(pathHash: UInt32, id: String, path: String, isDir: Bool, isExpanded: Bool, isSelected: Bool, isFocused: Bool, isActive: Bool, isDirty: Bool, isEditing: Bool, isLastChild: Bool, depth: UInt8, gitStatus: UInt8, diagnosticErrorCount: UInt16, diagnosticWarningCount: UInt16, diagnosticInfoCount: UInt16, diagnosticHintCount: UInt16, guides: [Bool], icon: String, iconColorR: UInt8, iconColorG: UInt8, iconColorB: UInt8, name: String, relPath: String, editingType: UInt8, editingText: String, editingTextIsLossy: Bool = false, pathIsLossy: Bool = false, editingToken: UInt32 = 0, heatLevel: UInt8 = 255) {
            self.pathHash = pathHash
            self.id = id
            self.path = path
            self.isDir = isDir
            self.isExpanded = isExpanded
            self.isSelected = isSelected
            self.isFocused = isFocused
            self.isActive = isActive
            self.isDirty = isDirty
            self.isEditing = isEditing
            self.isLastChild = isLastChild
            self.depth = depth
            self.gitStatus = gitStatus
            self.diagnosticErrorCount = diagnosticErrorCount
            self.diagnosticWarningCount = diagnosticWarningCount
            self.diagnosticInfoCount = diagnosticInfoCount
            self.diagnosticHintCount = diagnosticHintCount
            self.guides = guides
            self.icon = icon
            self.iconColorR = iconColorR
            self.iconColorG = iconColorG
            self.iconColorB = iconColorB
            self.name = name
            self.relPath = relPath
            self.editingType = editingType
            self.editingText = editingText
            self.editingTextIsLossy = editingTextIsLossy
            self.pathIsLossy = pathIsLossy
            self.editingToken = editingToken
            self.heatLevel = heatLevel
        }
    }

    // MARK: - Completion

    /// A contiguous completion-label match range in Unicode codepoint offsets.
    public struct CompletionMatchRange: Sendable, Equatable {
        public let start: UInt16
        public let length: UInt16

        public init(start: UInt16, length: UInt16) {
            self.start = start
            self.length = length
        }
    }

    /// A completion item from gui_completion.
    public struct CompletionItem: Sendable {
        public let id: String
        public let source: String
        public let kind: CompletionKind
        public let label: String
        public let detail: String
        public let matchRanges: [CompletionMatchRange]

        public init(kind: UInt8, label: String, detail: String, id: String = "", source: String = "", matchRanges: [CompletionMatchRange] = []) {
            self.id = id
            self.source = source
            self.kind = CompletionKind(rawValue: kind)
            self.label = label
            self.detail = detail
            self.matchRanges = matchRanges
        }
    }

    // MARK: - Which key

    /// The colour role a which-key count draws in. The BEAM decides it from the fact it counts; an unknown byte reads as muted.
    public enum WhichKeyCountTone: UInt8, Sendable, Equatable {
        /// A plain count, in the secondary colour.
        case muted = 0
        /// Minga needs you, in the needs-you role.
        case needsYou = 1
        /// Errors, in the failure role.
        case error = 2

        public init(byte: UInt8) { self = WhichKeyCountTone(rawValue: byte) ?? .muted }
    }

    /// One row from `gui_which_key_panel` (docs/GUI_PROTOCOL.md). `key` is the formatted key and
    /// `codepoint` with `modifiers` the raw key a click presses; `count`, `platformKey`, and `icon`
    /// are final display or semantic values, empty when there is none. `countTone` names the count's colour role.
    public struct WhichKeyEntry: Sendable, Equatable {
        public let kind: UInt8  // 0 = command, 1 = group
        public let key: String
        public let codepoint: UInt32
        public let modifiers: UInt8
        public let label: String
        public let section: String
        public let count: String
        public let countTone: WhichKeyCountTone
        public let platformKey: String
        public let icon: String

        public var isGroup: Bool { kind == 1 }

        public init(kind: UInt8, key: String, codepoint: UInt32 = 0, modifiers: UInt8 = 0, label: String,
                    section: String = "", count: String = "", countTone: WhichKeyCountTone = .muted,
                    platformKey: String = "", icon: String = "") {
            self.kind = kind
            self.key = key
            self.codepoint = codepoint
            self.modifiers = modifiers
            self.label = label
            self.section = section
            self.count = count
            self.countTone = countTone
            self.platformKey = platformKey
            self.icon = icon
        }
    }

    /// One breadcrumb part: the key, the group label it opened, and the prefix a click on it returns to.
    public struct WhichKeyCrumb: Sendable, Equatable {
        public let key: String
        public let label: String
        public let path: String

        public init(key: String, label: String = "", path: String) {
            self.key = key
            self.label = label
            self.path = path
        }
    }

    /// A key the which-key panel itself answers, such as `⌫ back`.
    public struct WhichKeyHint: Sendable, Equatable {
        public let key: String
        public let label: String

        public init(key: String, label: String) {
            self.key = key
            self.label = label
        }
    }

    /// One item of the leader keymap the macOS menu bar mirrors (gui_menu_bar). `path` is the formatted sequence
    /// after SPC (`a q f`), which the menu shows dimmed beside the title; `command` is what a click runs (empty for a
    /// group, or for a command the menu cannot name); `platformKey` is its ⌘ equivalent (`⌘S`), or empty.
    public struct MenuBarItem: Sendable, Equatable {
        public let path: String
        public let label: String
        public let section: String
        public let kind: UInt8
        public let command: String
        public let platformKey: String

        public var isGroup: Bool { kind == 1 }
        public var keys: [String] { path.split(separator: " ").map(String.init) }

        public init(path: String, label: String, section: String = "", kind: UInt8, command: String = "", platformKey: String = "") {
            self.path = path
            self.label = label
            self.section = section
            self.kind = kind
            self.command = command
            self.platformKey = platformKey
        }
    }

    /// The which-key panel. The BEAM sends the words, order and sections; the view decides the columns.
    public struct WhichKey: Sendable, Equatable {
        public let visible: Bool
        public let path: String
        public let breadcrumb: [WhichKeyCrumb]
        public let count: String
        public let countTone: WhichKeyCountTone
        public let hints: [WhichKeyHint]
        public let entries: [WhichKeyEntry]

        public static let hidden = WhichKey(visible: false)

        public init(visible: Bool, path: String = "", breadcrumb: [WhichKeyCrumb] = [], count: String = "",
                    countTone: WhichKeyCountTone = .muted, hints: [WhichKeyHint] = [], entries: [WhichKeyEntry] = []) {
            self.visible = visible
            self.path = path
            self.breadcrumb = breadcrumb
            self.count = count
            self.countTone = countTone
            self.hints = hints
            self.entries = entries
        }
    }

    // MARK: - Status bar

    /// A modeline segment from the gui_status_bar modeline section (format 3), in the BEAM's order.
    ///
    /// `drop` is the segment's rank when the window narrows (0 never drops); a segment with a `compact` form collapses to its state mark and that text at its rank instead of dropping. `state` is the design-token state the segment speaks in, `key` the key that does what a click does, and `label` what the segment means, for tooltips and VoiceOver.
    public struct StatusBarSegment: Sendable, Hashable, Identifiable {
        public let id: Int
        public let kind: String
        public let text: String
        public let fgColor: UInt32
        public let bgColor: UInt32
        public let attrs: UInt8
        public let command: String
        public let drop: UInt8
        public let compact: String?
        public let state: SpineState?
        public let key: String
        public let label: String
        /// The BEAM's name for what the item is ("file", "branch", "mcp"); the view picks the picture. Empty for none.
        public let icon: String
        /// Secondary text drawn after `text`, dimmer and smaller, such as the file's folder. Empty for none.
        public let detail: String

        public init(id: Int, kind: String = "custom", text: String, fgColor: UInt32, bgColor: UInt32, attrs: UInt8, command: String, drop: UInt8 = 0, compact: String? = nil, state: SpineState? = nil, key: String = "", label: String = "", icon: String = "", detail: String = "") {
            self.id = id
            self.kind = kind
            self.text = text
            self.fgColor = fgColor
            self.bgColor = bgColor
            self.attrs = attrs
            self.command = command
            self.drop = drop
            self.compact = compact
            self.state = state
            self.key = key
            self.label = label
            self.icon = icon
            self.detail = detail
        }

        public var isBold: Bool { attrs & 0x01 != 0 }
        public var isUnderline: Bool { attrs & 0x02 != 0 }
        public var isItalic: Bool { attrs & 0x04 != 0 }
    }

    // MARK: - Picker

    /// The tone of a picker item's status chip. The BEAM decides it; the frontend maps it to theme colors.
    public enum PickerStatusTone: UInt8, Sendable, Equatable {
        /// The item has no status chip.
        case absent = 0
        case ready = 1
        case warn = 2
        case error = 3
        case checking = 4
        case neutral = 5
    }

    /// A picker item from gui_picker (v2 extended format).
    public struct PickerItemColumns: Sendable, Equatable {
        public let itemIndex: UInt16
        public let primary: String
        public let secondary: String
        public let tertiary: String

        public init(itemIndex: UInt16, primary: String, secondary: String, tertiary: String) {
            self.itemIndex = itemIndex
            self.primary = primary
            self.secondary = secondary
            self.tertiary = tertiary
        }

        public var isEmpty: Bool {
            primary.isEmpty && secondary.isEmpty && tertiary.isEmpty
        }
    }

    public struct PickerGroupNotice: Sendable, Equatable {
        public let group: String
        public let status: String
        public let statusTone: PickerStatusTone
        public let message: String

        public init(group: String, status: String, statusTone: PickerStatusTone, message: String) {
            self.group = group
            self.status = status
            self.statusTone = statusTone
            self.message = message
        }

        public var hasStatus: Bool {
            !status.isEmpty && statusTone != .absent
        }
    }

    public struct PickerItem: Sendable {
        public let iconColor: UInt32  // 24-bit RGB
        public let flags: UInt8       // bit 1: marked, bit 3: active (current value); bits 0 and 2 are reserved
        public let label: String
        public let description: String
        public let annotation: String
        public let matchPositions: [UInt16]  // 0-based character indices of matched chars in label
        public let activationID: UInt32
        /// Status chip text, rendered verbatim. Empty when the item has no chip.
        public let status: String
        public let statusTone: PickerStatusTone
        /// The item's section, such as a model's route. Empty when the item has no section. Frontends draw a non-selectable header where the group changes.
        public let group: String
        /// A sub-section inside the group, such as one Minga task's files under Changed. Empty when the item has none.
        public let subgroup: String

        public var isActive: Bool { flags & 0x08 != 0 }

        public init(iconColor: UInt32, flags: UInt8, label: String, description: String, annotation: String, matchPositions: [UInt16], activationID: UInt32 = 0, status: String = "", statusTone: PickerStatusTone = .absent, group: String = "", subgroup: String = "") {
            self.iconColor = iconColor
            self.flags = flags
            self.label = label
            self.description = description
            self.annotation = annotation
            self.matchPositions = matchPositions
            self.activationID = activationID
            self.status = status
            self.statusTone = statusTone
            self.group = group
            self.subgroup = subgroup
        }
    }

    /// One key hint of a picker footer, resolved by the BEAM from the live keymap: the keys as displayed ("j k") and the word they do ("move").
    public struct KeyHint: Sendable, Equatable {
        public let keys: String
        public let word: String

        public init(keys: String, word: String) {
            self.keys = keys
            self.word = word
        }
    }

    /// One next step of an empty list: the id echoed back when it runs, the key that runs it, and its label.
    public struct EmptyListAction: Sendable, Equatable {
        public let id: String
        public let key: String
        public let label: String

        public init(id: String, key: String, label: String) {
            self.id = id
            self.key = key
            self.label = label
        }
    }

    /// The empty-state anatomy of a list surface (docs/design/anatomy.md, "Empty state"): what happened, why, and the next steps.
    /// A picker sends no actions: its next steps are its item rows.
    public struct EmptyList: Sendable, Equatable {
        public let glyph: String
        public let title: String
        public let why: String
        public let selected: UInt8
        public let actions: [EmptyListAction]

        public init(glyph: String = "", title: String, why: String = "", selected: UInt8 = 0, actions: [EmptyListAction] = []) {
            self.glyph = glyph
            self.title = title
            self.why = why
            self.selected = selected
            self.actions = actions
        }
    }

    /// One key bound in the picker's active scope, with its allowed local preview.
    public struct PickerKey: Sendable, Equatable {
        public let codepoint: UInt32
        public let modifiers: UInt8
        /// Rows to preview before the BEAM answers: 1 down, -1 up or 0 for no movement.
        public let delta: Int
        /// The BEAM may replace the native field query when it processes this key.
        public let completesQuery: Bool

        public init(codepoint: UInt32, modifiers: UInt8, delta: Int = 0, completesQuery: Bool = false) {
            self.codepoint = codepoint
            self.modifiers = modifiers
            self.delta = delta
            self.completesQuery = completesQuery
        }
    }

    /// The committed picker presentation. Unrecognized wire values use popup placement.
    public enum PickerPresentation: UInt8, Sendable {
        case popup = 0
        case switcher = 1
    }

    /// Declarative row column layout mode from `gui_picker` section `0x0B`.
    public enum PickerRowLayout: UInt8, Sendable, Equatable {
        case inline = 0
        case alignedRail = 1
        case alignedValueRail = 2
    }

    /// Declarative primary label font style from `gui_picker` section `0x0B`.
    public enum PickerLabelStyle: UInt8, Sendable, Equatable {
        case proportional = 0
        case monospaced = 1
    }

    /// Async loading status for picker sources.
    public enum PickerLoadStatus: Sendable, Equatable {
        case ready
        case loading
        case error(String)
    }

    /// A styled text segment for picker preview content.
    public struct PickerPreviewSegment: Sendable {
        public let fgColor: UInt32   // 24-bit RGB
        public let bold: Bool
        public let text: String

        public init(fgColor: UInt32, bold: Bool, text: String) {
            self.fgColor = fgColor
            self.bold = bold
            self.text = text
        }
    }

    /// A line of preview content (array of styled segments).
    public typealias PickerPreviewLine = [PickerPreviewSegment]

    // MARK: - Minibuffer

    public struct MinibufferCandidate: Sendable {
        public var id: String
        public let matchScore: UInt8
        public let label: String
        public let description: String
        public let annotation: String
        public let matchPositions: [UInt16]

        public init(id: String, matchScore: UInt8, label: String, description: String, annotation: String, matchPositions: [UInt16]) {
            self.id = id
            self.matchScore = matchScore
            self.label = label
            self.description = description
            self.annotation = annotation
            self.matchPositions = matchPositions
        }
    }

    // MARK: - Hover popup

    /// Markdown style for a hover text segment.
    public enum HoverStyle: UInt8, Sendable {
        case plain = 0
        case bold = 1
        case italic = 2
        case boldItalic = 3
        case code = 4
        case codeBlock = 5
        case codeContent = 6
        case header1 = 7
        case header2 = 8
        case header3 = 9
        case blockquote = 10
        case listBullet = 11
        case rule = 12
        case syntaxHighlighted = 13
        case link = 14
        case selectedLink = 15
    }

    /// Line type for hover content (block context).
    public enum HoverLineType: UInt8, Sendable {
        case text = 0
        case code = 1
        case codeHeader = 2
        case header = 3
        case blockquote = 4
        case listItem = 5
        case rule = 6
        case empty = 7
    }

    /// A styled text segment within a hover line.
    public struct HoverSegment: Sendable {
        public let style: HoverStyle
        public let fgColor: UInt32?
        public let flags: UInt8
        public let linkID: UInt16?
        public let text: String

        public init(style: HoverStyle, fgColor: UInt32?, flags: UInt8, text: String, linkID: UInt16? = nil) {
            self.style = style
            self.fgColor = fgColor
            self.flags = flags
            self.linkID = linkID
            self.text = text
        }
    }

    /// A line of hover content with its block type and styled segments.
    public struct HoverLine: Sendable {
        public let lineType: HoverLineType
        public let segments: [HoverSegment]

        public init(lineType: HoverLineType, segments: [HoverSegment]) {
            self.lineType = lineType
            self.segments = segments
        }
    }

    // MARK: - Signature help

    /// A parameter in a function signature.
    public struct SignatureParameter: Sendable {
        public let label: String
        public let documentation: String

        public init(label: String, documentation: String) {
            self.label = label
            self.documentation = documentation
        }
    }

    /// A function signature with its parameters.
    public struct Signature: Sendable {
        public let label: String
        public let documentation: String
        public let parameters: [SignatureParameter]

        public init(label: String, documentation: String, parameters: [SignatureParameter]) {
            self.label = label
            self.documentation = documentation
            self.parameters = parameters
        }
    }

    // MARK: - Split separators

    /// A vertical split separator line.
    public struct VerticalSeparator: Equatable, Sendable {
        public let col: UInt16
        public let startRow: UInt16
        public let endRow: UInt16

        public init(col: UInt16, startRow: UInt16, endRow: UInt16) {
            self.col = col
            self.startRow = startRow
            self.endRow = endRow
        }
    }

    /// A horizontal split separator line.
    public struct HorizontalSeparator: Equatable, Sendable {
        public let row: UInt16
        public let col: UInt16
        public let width: UInt16

        public init(row: UInt16, col: UInt16, width: UInt16) {
            self.row = row
            self.col = col
            self.width = width
        }
    }

    // MARK: - Gutter

    /// Line number display style from the BEAM.
    public enum LineNumberStyle: UInt8, Sendable {
        case hybrid = 0
        case absolute = 1
        case relative = 2
        case none = 3
    }

    /// Display type for a gutter row.
    public enum GutterDisplayType: UInt8, Sendable {
        case normal = 0
        case foldStart = 1
        case foldContinuation = 2
        case wrapContinuation = 3
        case foldOpen = 4
        case blank = 5
    }

    /// Sign type for the gutter sign column.
    public enum GutterSignType: UInt8, Sendable {
        case none = 0
        case gitAdded = 1
        case gitModified = 2
        case gitDeleted = 3
        // 4 to 7 and 10 were diagnostic signs, retired in protocol_version 74: diagnostics never take the sign column.
        case annotation = 8
        case gitRemoved = 9
    }

    /// A single gutter entry for one visible line.
    public struct GutterEntry: Sendable {
        public let bufLine: UInt32
        public let displayType: GutterDisplayType
        public let signType: GutterSignType
        /// Annotation icon foreground color (24-bit RGB). Only valid when signType == .annotation.
        public let signFg: UInt32
        /// Inclusive end line for the fold range when this row is foldable.
        public let foldEndLine: UInt32?
        /// Annotation icon text. Only valid when signType == .annotation.
        public let signText: String

        public init(bufLine: UInt32, displayType: GutterDisplayType, signType: GutterSignType,
                    foldEndLine: UInt32? = nil, signFg: UInt32 = 0, signText: String = "") {
            self.bufLine = bufLine
            self.displayType = displayType
            self.signType = signType
            self.foldEndLine = foldEndLine
            self.signFg = signFg
            self.signText = signText
        }
    }

    /// Stable identity for a resident gutter baseline.
    public struct ResidentGutterIdentity: Sendable, Equatable {
        public let contentEpoch: UInt32
        public let lineCount: UInt32

        /// Creates an identity for one complete buffer epoch and line count.
        public init(contentEpoch: UInt32, lineCount: UInt32) {
            self.contentEpoch = contentEpoch
            self.lineCount = lineCount
        }
    }

    /// Immutable gutter entries with O(1) lookup for dense and resident payloads.
    ///
    /// Resident payloads store only semantic exceptions. Every other buffer line resolves to
    /// the protocol baseline of a normal row with no sign, without allocating a document-sized
    /// array on each update.
    public struct GutterEntries: RandomAccessCollection, Sendable {
        /// Integer position used by the collection interface.
        public typealias Index = Int
        /// Gutter entry returned for a dense row or resident buffer line.
        public typealias Element = GutterEntry

        private enum Storage: Sendable {
            case dense([GutterEntry])
            case resident(identity: ResidentGutterIdentity, overrides: [UInt32: GutterEntry])
        }

        private let storage: Storage

        /// Wraps a dense visual-row gutter payload.
        public init(_ entries: [GutterEntry]) {
            storage = .dense(entries)
        }

        /// Creates a sparse resident entry collection when every override names a unique line
        /// inside the declared baseline.
        public static func resident(
            contentEpoch: UInt32,
            lineCount: UInt32,
            overrides: [GutterEntry]
        ) -> GutterEntries? {
            var byLine: [UInt32: GutterEntry] = [:]
            byLine.reserveCapacity(overrides.count)
            for entry in overrides {
                guard entry.bufLine < lineCount, byLine.updateValue(entry, forKey: entry.bufLine) == nil else {
                    return nil
                }
            }
            return GutterEntries(storage: .resident(
                identity: ResidentGutterIdentity(contentEpoch: contentEpoch, lineCount: lineCount),
                overrides: byLine
            ))
        }

        private init(storage: Storage) {
            self.storage = storage
        }

        /// First valid collection position.
        public var startIndex: Int { 0 }

        /// Position after the last dense row or resident buffer line.
        public var endIndex: Int {
            switch storage {
            case .dense(let entries):
                entries.count
            case .resident(let identity, _):
                Int(identity.lineCount)
            }
        }

        /// Returns a dense entry by visual-row index or a resident entry by buffer-line index.
        public subscript(position: Int) -> GutterEntry {
            precondition(indices.contains(position), "gutter entry index out of bounds")
            switch storage {
            case .dense(let entries):
                return entries[position]
            case .resident(_, let overrides):
                let line = UInt32(position)
                return overrides[line] ?? GutterEntry(
                    bufLine: line, displayType: .normal, signType: .none
                )
            }
        }

        /// Resident identity used to validate retained updates. Dense payloads have no identity.
        public var residentIdentity: ResidentGutterIdentity? {
            switch storage {
            case .dense:
                nil
            case .resident(let identity, _):
                identity
            }
        }

        /// Sparse resident overrides in ascending row order. Dense payloads return nil.
        public var residentOverrides: [GutterEntry]? {
            switch storage {
            case .dense:
                nil
            case .resident(_, let overrides):
                overrides.values.sorted { $0.bufLine < $1.bufLine }
            }
        }

        /// Returns the entry for one absolute row-store index without materializing the resident baseline.
        public func entry(rowIndex: Int) -> GutterEntry? {
            switch storage {
            case .dense(let entries):
                guard entries.indices.contains(rowIndex) else { return nil }
                return entries[rowIndex]
            case .resident(let identity, let overrides):
                guard rowIndex >= 0, UInt64(rowIndex) < UInt64(identity.lineCount) else { return nil }
                let line = UInt32(rowIndex)
                return overrides[line] ?? GutterEntry(
                    bufLine: line, displayType: .normal, signType: .none
                )
            }
        }
    }

    /// One scrollbar overview mark: a source line where a diagnostic starts and the most severe severity there.
    public struct DiagnosticOverviewMark: Sendable, Equatable {
        public let line: UInt32
        public let severity: GUIDiagnosticSeverity

        public init(line: UInt32, severity: GUIDiagnosticSeverity) {
            self.line = line
            self.severity = severity
        }
    }

    /// The whole document's diagnostics for the scrollbar overview, from one publication revision.
    ///
    /// Marks are in strictly ascending line order. The gutter carries them for windowed and resident panes alike,
    /// so the overview never depends on which rows the frontend holds.
    public struct DiagnosticOverview: Sendable, Equatable {
        public let revision: UInt64
        public let marks: [DiagnosticOverviewMark]

        public init(revision: UInt64, marks: [DiagnosticOverviewMark]) {
            self.revision = revision
            self.marks = marks
        }
    }

    /// A signed review row's number-column mark, keyed by exact visual row ID.
    public enum GutterReviewMark: UInt8, Sendable {
        case removed = 1
        case added = 2
    }

    /// Gutter data for one window, including its screen position.
    /// One message per window arrives each frame.
    public struct WindowGutter: Sendable {
        /// Window ID matching the gui_window_content (0x80) windowId.
        public let windowId: UInt16
        /// Screen row where this window's content area begins.
        public let contentRow: UInt16
        /// Screen column where this window's content area begins.
        public let contentCol: UInt16
        /// Height of this window's content area in rows.
        public let contentHeight: UInt16
        /// Whether this is the active (focused) window.
        public let isActive: Bool
        /// Width of this window's content area in columns.
        public let contentWidth: UInt16

        public let cursorLine: UInt32
        public let cursorDiagnostic: String?
        public let lineNumberStyle: LineNumberStyle
        public let lineNumberWidth: UInt8
        public let signColWidth: UInt8
        public let entries: GutterEntries
        /// The document's diagnostics for the scrollbar overview, or nil when it has none.
        public let diagnosticOverview: DiagnosticOverview?
        public let reviewMarks: [UInt64: GutterReviewMark]

        /// Creates resolved gutter state from dense visual-row entries.
        public init(windowId: UInt16, contentRow: UInt16, contentCol: UInt16, contentHeight: UInt16, isActive: Bool, contentWidth: UInt16, cursorLine: UInt32, lineNumberStyle: LineNumberStyle, lineNumberWidth: UInt8, signColWidth: UInt8, entries: [GutterEntry]) {
            self.init(
                windowId: windowId, contentRow: contentRow, contentCol: contentCol,
                contentHeight: contentHeight, isActive: isActive, contentWidth: contentWidth,
                cursorLine: cursorLine, lineNumberStyle: lineNumberStyle,
                lineNumberWidth: lineNumberWidth, signColWidth: signColWidth,
                entries: GutterEntries(entries)
            )
        }

        /// Creates resolved gutter state from an immutable entry collection.
        public init(windowId: UInt16, contentRow: UInt16, contentCol: UInt16, contentHeight: UInt16, isActive: Bool, contentWidth: UInt16, cursorLine: UInt32, lineNumberStyle: LineNumberStyle, lineNumberWidth: UInt8, signColWidth: UInt8, entries: GutterEntries, cursorDiagnostic: String? = nil, diagnosticOverview: DiagnosticOverview? = nil, reviewMarks: [UInt64: GutterReviewMark] = [:]) {
            self.windowId = windowId
            self.contentRow = contentRow
            self.contentCol = contentCol
            self.contentHeight = contentHeight
            self.isActive = isActive
            self.contentWidth = contentWidth
            self.cursorLine = cursorLine
            self.cursorDiagnostic = cursorDiagnostic
            self.lineNumberStyle = lineNumberStyle
            self.lineNumberWidth = lineNumberWidth
            self.signColWidth = signColWidth
            self.entries = entries
            self.diagnosticOverview = diagnosticOverview
            self.reviewMarks = reviewMarks
        }
    }

    // MARK: - Prompt completion

    /// Inline completion popup for the agent prompt (mention or slash command).
    /// The BEAM sends at most 8 rows around the selection, then an optional quiet note ("+N more" or "Type to search files").
    public struct PromptCompletion: Sendable, Equatable {
        /// One row: `name` leads, `detail` follows in the secondary colour (a file's directory or a command's description), `tag` sits on the right ("open", "edited" or "M" on a file, "current" on the thinking level in use), and `id` is what a click sends back.
        public struct Candidate: Sendable, Equatable {
            public let name: String
            public let detail: String
            public let id: String
            public let tag: String
            /// The heading this row sits under, such as "Conversation"; empty for none. Rows of one group arrive together.
            public let group: String
            /// Grapheme indices of `name` the typed letters matched, ascending, for highlighting.
            public let matches: [UInt16]

            public init(name: String, detail: String = "", id: String, tag: String = "", group: String = "", matches: [UInt16] = []) {
                self.name = name
                self.detail = detail
                self.id = id
                self.tag = tag
                self.group = group
                self.matches = matches
            }
        }

        /// 0 = mention (@file), 1 = slash (/command).
        public let type: UInt8
        public let selected: UInt8
        public let anchorLine: UInt16
        public let anchorCol: UInt16
        public let candidates: [Candidate]
        public let note: String

        public init(type: UInt8, selected: UInt8, anchorLine: UInt16, anchorCol: UInt16, candidates: [Candidate], note: String = "") {
            self.type = type
            self.selected = selected
            self.anchorLine = anchorLine
            self.anchorCol = anchorCol
            self.candidates = candidates
            self.note = note
        }
    }

    // MARK: - Agent chat

    /// A styled text run for GUI rendering. Carries pre-computed colors from the BEAM.
    public struct StyledTextRun: Sendable, Equatable {
        public let text: String
        public let fgR: UInt8
        public let fgG: UInt8
        public let fgB: UInt8
        public let bgR: UInt8
        public let bgG: UInt8
        public let bgB: UInt8
        public let bold: Bool
        public let italic: Bool
        public let underline: Bool
        public let code: Bool
        public let linkURL: String?

        public init(text: String, fgR: UInt8, fgG: UInt8, fgB: UInt8, bgR: UInt8, bgG: UInt8, bgB: UInt8, bold: Bool, italic: Bool, underline: Bool, code: Bool = false, linkURL: String? = nil) {
            self.text = text
            self.fgR = fgR
            self.fgG = fgG
            self.fgB = fgB
            self.bgR = bgR
            self.bgG = bgG
            self.bgB = bgB
            self.bold = bold
            self.italic = italic
            self.underline = underline
            self.code = code
            self.linkURL = linkURL
        }
    }

    /// A group of independent gui_agent_help keybindings.
    public struct HelpGroup: Sendable {
        public let title: String
        public let bindings: [(key: String, description: String)]

        public init(title: String, bindings: [(key: String, description: String)]) {
            self.title = title
            self.bindings = bindings
        }
    }

    /// Column alignment for a GFM markdown table block.
    public enum AgentMarkdownTableAlignment: UInt8, Sendable, Equatable {
        case none = 0
        case left = 1
        case center = 2
        case right = 3
    }

    /// Semantic markdown block kind from gui_agent_chat assistant_markdown messages.
    public enum AgentMarkdownBlockKind: UInt8, Sendable, Equatable {
        case paragraph = 0x01
        case heading = 0x02
        case listItem = 0x03
        case blockquote = 0x04
        case rule = 0x05
        case spacer = 0x06
        case codeBlock = 0x07
        case table = 0x08
    }

    /// BEAM-authored semantic markdown block. Frontends render this structure directly and never infer block semantics from styled-run flags.
    public struct AgentMarkdownBlock: Sendable, Equatable, Identifiable {
        public let id: UInt32
        public let kind: AgentMarkdownBlockKind
        public let flags: UInt8
        public let lines: [[StyledTextRun]]
        public let level: UInt8
        public let indent: UInt8
        public let ordered: Bool
        public let ordinal: UInt32
        public let height: UInt8
        public let language: String
        public let label: String
        public let targetPath: String
        public let capabilityFlags: UInt8
        public let tableAlignments: [AgentMarkdownTableAlignment]
        public let tableHeaderCells: [[StyledTextRun]]
        public let tableRows: [[[StyledTextRun]]]

        public var isComplete: Bool { flags & 0x01 != 0 }

        public init(
            id: UInt32,
            kind: AgentMarkdownBlockKind,
            flags: UInt8,
            lines: [[StyledTextRun]],
            level: UInt8,
            indent: UInt8,
            ordered: Bool,
            ordinal: UInt32,
            height: UInt8,
            language: String,
            label: String,
            targetPath: String,
            capabilityFlags: UInt8,
            tableAlignments: [AgentMarkdownTableAlignment] = [],
            tableHeaderCells: [[StyledTextRun]] = [],
            tableRows: [[[StyledTextRun]]] = []
        ) {
            self.id = id
            self.kind = kind
            self.flags = flags
            self.lines = lines
            self.level = level
            self.indent = indent
            self.ordered = ordered
            self.ordinal = ordinal
            self.height = height
            self.language = language
            self.label = label
            self.targetPath = targetPath
            self.capabilityFlags = capabilityFlags
            self.tableAlignments = tableAlignments
            self.tableHeaderCells = tableHeaderCells
            self.tableRows = tableRows
        }
    }

    public struct RetainedOutputOffer: Equatable, Sendable {
        public let high: UInt64
        public let low: UInt64

        public init(high: UInt64, low: UInt64) {
            self.high = high
            self.low = low
        }
    }

    /// The verified filename and opaque source identity offered for this transcript row.
    public struct TranscriptSourceOffer: Equatable, Sendable {
        public let high: UInt64
        public let low: UInt64
        public let label: String

        public init(high: UInt64, low: UInt64, label: String) {
            self.high = high
            self.low = low
            self.label = label
        }
    }

    /// The action and opaque identity offered by the BEAM for a tool stopped without a working folder.
    public struct FolderRecoveryOffer: Equatable, Sendable {
        public let high: UInt64
        public let low: UInt64
        public let label: String
        public let keyHint: String

        public init(high: UInt64, low: UInt64, label: String, keyHint: String) {
            self.high = high
            self.low = low
            self.label = label
            self.keyHint = keyHint
        }
    }

    /// The BEAM's line counts for a committed edit or proposed edit.
    public struct LineDiffCounts: Equatable, Sendable {
        public let added: UInt32
        public let removed: UInt32

        public init(added: UInt32, removed: UInt32) {
            self.added = added
            self.removed = removed
        }
    }

    /// A tool call's sentence, shared state byte and optional recovery action; frontends render them as sent.
    public struct ToolStep: Equatable, Sendable {
        public let text: String
        public let state: UInt8
        public let folderRecovery: FolderRecoveryOffer?
        public let diffCounts: LineDiffCounts?
        public let startedAtUnixMs: UInt64?
        public let stopKey: String?

        public init(text: String = "", state: UInt8 = 0, folderRecovery: FolderRecoveryOffer? = nil, diffCounts: LineDiffCounts? = nil, startedAtUnixMs: UInt64? = nil, stopKey: String? = nil) {
            self.text = text
            self.state = state
            self.folderRecovery = folderRecovery
            self.diffCounts = diffCounts
            self.startedAtUnixMs = startedAtUnixMs
            self.stopKey = stopKey
        }
    }

    /// One control on an approval card, authored by the BEAM: the key that answers the card, the decision the control sends, and its words.
    public struct ApprovalAction: Equatable, Sendable {
        public let key: String
        public let decision: AgentApprovalDecision
        public let label: String

        public init(key: String, decision: AgentApprovalDecision, label: String) {
            self.key = key
            self.decision = decision
            self.label = label
        }
    }

    /// What an approval card asks for and the controls that answer it, all authored by the BEAM.
    /// `accessLines` say what the call needs beyond the sandbox's defaults, `ruleText` names the trust rule a rule decision grants (empty when none is offered), and `actions` are the card's controls in display order.
    /// `keyHint` is nil while the actions' keys answer the card. While the composer has focus its keys type into the draft instead, so `keyHint` says how to leave it ("esc esc", "answer with keys") and the card draws its actions without their keys.
    public struct ApprovalOffer: Equatable, Sendable {
        public let accessLines: [String]
        public let ruleText: String
        public let actions: [ApprovalAction]
        public let keyHint: AgentComposerHint?
        public let filename: String?
        public let diffCounts: LineDiffCounts?

        public init(accessLines: [String], ruleText: String, actions: [ApprovalAction], keyHint: AgentComposerHint? = nil, filename: String? = nil, diffCounts: LineDiffCounts? = nil) {
            self.accessLines = accessLines
            self.ruleText = ruleText
            self.actions = actions
            self.keyHint = keyHint
            self.filename = filename
            self.diffCounts = diffCounts
        }
    }

    /// The footer projected on the last visible row of a reply.
    public enum AgentReplyFooter: Sendable, Equatable {
        case waiting(label: String)
        case changed(label: String, duration: String)
    }

    /// A transcript message's local time, wall-clock timestamp, reply footer, and authoritative 1-based user turn number, from the details companion (0xB9) the core attached to it.
    public struct AgentTurnPresentation: Sendable, Equatable {
        public let timestamp: String?
        public let occurredAtUnixMs: UInt64
        public let footer: AgentReplyFooter?
        /// Authoritative 1-based turn number for user prompts, or `0` for non-user entries and unset details.
        public let turnNumber: UInt32

        public init(timestamp: String?, footer: AgentReplyFooter?, occurredAtUnixMs: UInt64 = 0, turnNumber: UInt32 = 0) {
            self.timestamp = timestamp
            self.occurredAtUnixMs = occurredAtUnixMs
            self.footer = footer
            self.turnNumber = turnNumber
        }
    }

    // MARK: - Edit timeline

    public struct TimelineEntry: Sendable, Identifiable {
        public var entryID: String
        public let index: UInt8
        public let toolName: String
        public let timestampDelta: UInt32

        public var id: String { entryID }

        public init(entryID: String, index: UInt8, toolName: String, timestampDelta: UInt32) {
            self.entryID = entryID
            self.index = index
            self.toolName = toolName
            self.timestampDelta = timestampDelta
        }
    }

    public struct TimelineFile: Sendable, Identifiable, Equatable {
        public let path: String
        public let entryCount: UInt8
        public let linesAdded: UInt32
        public let linesRemoved: UInt32
        public let reviewStatus: UInt8

        public var id: String { path }

        public init(path: String, entryCount: UInt8, linesAdded: UInt32, linesRemoved: UInt32, reviewStatus: UInt8) {
            self.path = path
            self.entryCount = entryCount
            self.linesAdded = linesAdded
            self.linesRemoved = linesRemoved
            self.reviewStatus = reviewStatus
        }
    }

    // MARK: - Extension overlays

    /// An overlay entry from an extension (gui_extension_overlay, 0x9C), as the shell draws it from the shared Rust core's chrome snapshot.
    public struct ExtensionOverlayEntry: Sendable, Identifiable, Equatable {
        public let extensionName: String
        public let overlayID: String
        public let windowID: UInt16
        public let row: UInt16
        public let col: UInt16
        public let shape: UInt8
        public let colorR: UInt8
        public let colorG: UInt8
        public let colorB: UInt8
        public let opacity: UInt8
        public let content: String

        public var id: String { "\(extensionName):\(overlayID)" }

        public init(extensionName: String, overlayID: String, windowID: UInt16, row: UInt16, col: UInt16, shape: UInt8, colorR: UInt8, colorG: UInt8, colorB: UInt8, opacity: UInt8, content: String) {
            self.extensionName = extensionName
            self.overlayID = overlayID
            self.windowID = windowID
            self.row = row
            self.col = col
            self.shape = shape
            self.colorR = colorR
            self.colorG = colorG
            self.colorB = colorB
            self.opacity = opacity
            self.content = content
        }
    }
}

/// Cursor shape matching the protocol constants.
public enum CursorShape: UInt8, Sendable {
    case block = 0x00
    case beam = 0x01
    case underline = 0x02
}

/// Indent guide data from the BEAM (opcode 0x91).
public struct IndentGuideData: Sendable {
    public let windowId: UInt16
    public let tabWidth: UInt8
    /// Character column of the active guide. 0xFFFF = no active guide.
    public let activeGuideCol: UInt16
    /// Character columns where guides appear (content-relative, not screen-relative).
    public let guideCols: [UInt16]
    /// Per visible line indent level. Empty if the sender omitted per-line data (legacy); renderer falls back to full-height guides.
    public let lineIndentLevels: [UInt8]

    public init(windowId: UInt16, tabWidth: UInt8, activeGuideCol: UInt16, guideCols: [UInt16], lineIndentLevels: [UInt8]) {
        self.windowId = windowId
        self.tabWidth = tabWidth
        self.activeGuideCol = activeGuideCol
        self.guideCols = guideCols
        self.lineIndentLevels = lineIndentLevels
    }
}
