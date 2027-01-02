import Foundation
import Testing

@Suite("GUI Observation source guardrails")
struct GUIObservationGuardrailTests {
    private struct ProductionSource: Sendable {
        let path: String
        let contents: String
        let sanitized: String
        let tokens: [String]
        let tokenSet: Set<String>

        init(path: String, contents: String, sanitized: String) {
            self.path = path
            self.contents = contents
            self.sanitized = sanitized
            let tokens = GUIObservationGuardrailTests.identifierTokens(in: sanitized)
            self.tokens = tokens
            self.tokenSet = Set(tokens)
        }
    }

    private static let bannedTerms: Set<String> = [
        "GUIFrameVersion",
        "GUIFrameVersions",
        "GUIFrameChannel",
        "GUIFrameStore",
        "guiFrameVersion",
        "frameStore",
        "publishLocalIfChanged",
        "ObservableObject",
        "objectWillChange",
        "ObservationRegistrar",
    ]

    /// Every production `@Observable` type is classified here.
    private static let observationTypeAllowlist: [String: String] = [
        "Sources/AppState.swift#AppState": "application-owned observable state",
        "Sources/Protocol/FrameCommitAuthority.swift#SidebarGeometry": "committed sidebar capacity context and native sizing input",
        "Sources/StartupReport.swift#StartupReport": "attempt-local draft safety as late startup output arrives",
        "Sources/Extensions/FrontendExtensionRuntime.swift#FrontendExtensionRuntimeRegistry": "extension registry observable state",
        "Sources/Views/Agent/AgentChatState.swift#AgentChatState": "protocol presentation owner",
        "Sources/Views/Agent/AgentHelpState.swift#AgentHelpState": "protocol presentation owner",
        "Sources/Views/Agent/AgentQueueState.swift#AgentQueueState": "protocol presentation owner",
        "Sources/Views/Agent/ConversationDropState.swift#ConversationDropState": "local drag presentation owner",
        "Sources/Views/Agent/SubagentPeekView.swift#SubagentPeekState": "protocol presentation owner",

        "Sources/Views/EditorChrome/StructuredListState.swift#StructuredListState": "protocol presentation owner",
        "Sources/Views/EditorChrome/EmptyStateState.swift#EmptyStateState": "protocol presentation owner",
        "Sources/Views/EditorChrome/FeedbackState.swift#FeedbackState": "protocol presentation owner",
        "Sources/Views/EditorChrome/SearchState.swift#SearchState": "protocol presentation owner",
        "Sources/Views/EditorChrome/StatusBarState.swift#StatusBarState": "protocol presentation owner",
        "Sources/Views/EditorChrome/TasksDrawerState.swift#TasksDrawerState": "protocol presentation owner",
        "Sources/Views/EditorChrome/TaskReviewPaneState.swift#TaskReviewPaneState": "protocol presentation owner",
        "Sources/Views/Extensions/ExtensionOverlayState.swift#ExtensionOverlayState": "protocol presentation owner",
        "Sources/Views/Overlays/ActMenuState.swift#ActMenuState": "protocol presentation owner",
        "Sources/Views/Overlays/CompletionState.swift#CompletionState": "protocol presentation owner",
        "Sources/Views/Overlays/LatencyHUDState.swift#LatencyHUDState": "local diagnostics observable state",
        "Sources/Views/Overlays/MenuBarState.swift#MenuBarState": "protocol presentation owner",
        "Sources/Views/Overlays/MinibufferState.swift#MinibufferState": "protocol presentation owner",
        "Sources/Views/Overlays/NewProjectModalState.swift#NewProjectModalState": "protocol presentation owner",
        "Sources/Views/EditorChrome/OnboardingState.swift#OnboardingState": "protocol presentation owner",
        "Sources/Views/EditorChrome/OnboardingView.swift#OnboardingKeyboardController": "local modal keyboard traversal state",
        "Sources/Views/Overlays/NotificationCenterState.swift#NotificationCenterState": "protocol presentation owner",
        "Sources/Views/Overlays/PickerState.swift#PickerState": "protocol presentation owner",
        "Sources/Views/Overlays/PopoverCardState.swift#PopoverCardState": "protocol presentation owner",
        "Sources/Views/Overlays/PopoverCardCollectionState.swift#PopoverCardCollectionState": "protocol presentation owner",
        "Sources/Views/Overlays/ProtocolErrorState.swift#ProtocolErrorState": "protocol presentation owner",
        "Sources/Views/Overlays/ResyncState.swift#ResyncState": "protocol presentation owner",
        "Sources/Views/Overlays/WhichKeyState.swift#WhichKeyState": "protocol presentation owner",
        "Sources/Views/Settings/ExternalToolsSettingsState.swift#ExternalToolsSettingsState": "settings external tools observable state",
        "Sources/Views/EditorChrome/StructuredListState.swift#StructuredListCollectionState": "protocol presentation owner",
        "Sources/Views/Settings/SettingsState.swift#SettingsState": "settings observable state",
        "Sources/Views/Shared/AssetThumbnailCache.swift#AssetThumbnailCache": "in-memory image asset and binding cache",
        "Sources/Views/Shared/FocusOwnerState.swift#FocusOwnerState": "policy-owned keyboard focus mirror",
        "Sources/Views/Shared/GUIState.swift#GUIThemeBacking": "observable theme backing",
        "Sources/Views/Shared/GUIState.swift#GUIWindowContentBacking": "observable resident-window backing",
        "Sources/Views/Shared/GUIState.swift#GUIState": "aggregate observable state",
        "Sources/Views/Shared/GUIState.swift#SplitPaneHeaderState": "protocol presentation owner",
        "Sources/Views/Shared/LocalPresentationStore.swift#LocalPresentationStore": "local presentation identity owner",
        "Sources/Views/Shared/ThemeColors.swift#ThemeColors": "observable theme slots",
        "Sources/Views/Sidebar/FileTreeState.swift#FileTreeState": "protocol presentation owner",
        "Sources/Views/StartupText.swift#StartupEditing": "pre-frame native Edit menu responder",
    ]

    /// Path-qualified declarations make both a new ignored owner and a new ignored rendered field fail.
    private static let ignoredDeclarationAllowlist: [String: String] = [
        "Sources/Extensions/FrontendExtensionRuntime.swift: @ObservationIgnored private var decoders: [String: Decoder] = [:]": "decoder registry storage, not rendered state",
        "Sources/Extensions/FrontendExtensionRuntime.swift: @ObservationIgnored private var viewBuilders: [String: ViewBuilder] = [:]": "view-builder registry storage, not rendered state",
        "Sources/Views/Agent/AgentHelpState.swift: @ObservationIgnored let scrollAttachment = AgentHelpScrollAttachment()": "discardable mounted scroll attachment, not rendered state",
        "Sources/Views/Agent/SubagentPeekView.swift: @ObservationIgnored private var visibleEntries: Set<UInt32> = []": "mounted transcript entry identity for keyboard navigation, not rendered state",
        "Sources/Views/EditorChrome/StructuredListState.swift: @ObservationIgnored let viewport = ListDrawerViewport()": "discardable native reading position; committed list fields remain observed",
        "Sources/Views/EditorChrome/EmptyStateState.swift: @ObservationIgnored private weak var composerDropView: NSView?": "discardable hit-test geometry handle; the committed drop offer and attachments remain observed",
        "Sources/Views/EditorChrome/OnboardingView.swift: @ObservationIgnored private let handlerID = UUID()": "modal key handler registration identity, not rendered state",
        "Sources/Views/EditorChrome/OnboardingView.swift: @ObservationIgnored private var state: OnboardingState?": "snapshot reference for key routing, not rendered state",
        "Sources/Views/EditorChrome/OnboardingView.swift: @ObservationIgnored private var sendAction: ViewActionHandler<OnboardingView.Action>?": "action callback for key routing, not rendered state",
        "Sources/Views/EditorChrome/OnboardingView.swift: @ObservationIgnored var openFontMenu: (() -> Void)?": "native menu popup callback, not rendered state",
        "Sources/Views/EditorChrome/OnboardingView.swift: @ObservationIgnored private var hasOverflowWarnings: Bool = false": "latest overflow-banner presence for Tab traversal, not rendered state",
        "Sources/Views/EditorChrome/OnboardingView.swift: @ObservationIgnored private var toggleStatusWarnings: (() -> Void)?": "overflow warning disclosure toggle callback for keyboard activation, not rendered state",
        "Sources/Views/EditorChrome/OnboardingView.swift: @ObservationIgnored private var hasApiKeyDraft: Bool = false": "latest non-empty API key draft presence for Tab traversal, not rendered state",
        "Sources/Views/EditorChrome/OnboardingView.swift: @ObservationIgnored private var hasGatewayTokenDraft: Bool = false": "latest non-empty gateway token draft presence for Tab traversal, not rendered state",
        "Sources/Views/EditorChrome/OnboardingView.swift: @ObservationIgnored private var pendingMoves = PendingMoves()": "in-flight keyboard cycling queue reconciled against committed snapshots",
        "Sources/Views/EditorChrome/FeedbackState.swift: @ObservationIgnored private var holdTask: Task<Void, Never>?": "task lifecycle handle, not rendered state",
        "Sources/Views/EditorChrome/FeedbackState.swift: @ObservationIgnored private var lastMessage = \"\"": "feedback timing cache; rendered fields remain observed",
        "Sources/Views/EditorChrome/FeedbackState.swift: @ObservationIgnored private var showTask: Task<Void, Never>?": "task lifecycle handle, not rendered state",
        "Sources/Views/EditorChrome/FeedbackState.swift: @ObservationIgnored private var spinnerOnTime: Duration?": "timing bookkeeping, not rendered state",
        "Sources/Views/EditorChrome/StatusBarState.swift: @ObservationIgnored public var announce: @MainActor (String) -> Void = { message in": "VoiceOver announcement callback that tests replace, not rendered state",
        "Sources/Views/EditorChrome/TasksDrawerState.swift: @ObservationIgnored public let keyboardPresentation = ApprovalKeyboardPresentation()": "native keyboard draw receipt, not rendered state",
        "Sources/Views/EditorChrome/TasksDrawerState.swift: @ObservationIgnored public let requestPresentation = ApprovalKeyboardPresentation()": "native request draw receipt, not rendered state",
        "Sources/Views/EditorChrome/TasksDrawerState.swift: @ObservationIgnored let viewport = ListDrawerViewport()": "discardable native reading position; committed list fields remain observed",
        "Sources/Views/EditorChrome/TaskReviewPaneState.swift: @ObservationIgnored private var presentations: [UInt16: ReviewDrawWitness] = [:]": "native draw receipts, not rendered state",
        "Sources/Views/Overlays/ActMenuState.swift: @ObservationIgnored public let keyboardPresentation = ApprovalKeyboardPresentation()": "native keyboard draw receipt, not rendered state",
        "Sources/Views/Overlays/ActMenuState.swift: @ObservationIgnored public let requestPresentation = ApprovalKeyboardPresentation()": "native request draw receipt, not rendered state",
        "Sources/Views/Overlays/CompletionState.swift: @ObservationIgnored private let localPresentationStore: LocalPresentationStore": "stable local presentation dependency; owned preview fields remain observed",
        "Sources/Views/Overlays/PopoverCardState.swift: @ObservationIgnored private weak var pointerSurface: NSView?": "discardable hit-test geometry handle; popover card content remains observed",
        "Sources/Views/Overlays/PopoverCardState.swift: @ObservationIgnored private weak var scrollingDocument: NSView?": "discardable native scroll hit target; popover card content remains observed",
        "Sources/Views/Overlays/PopoverCardState.swift: @ObservationIgnored private var scrollingOfferID: UInt64?": "identity of the mounted scroll target, not rendered state",
        "Sources/Views/Overlays/PickerState.swift: @ObservationIgnored private let localPresentationStore: LocalPresentationStore": "stable local presentation dependency; owned preview fields remain observed",
        "Sources/Views/Shared/AssetThumbnailCache.swift: @ObservationIgnored public var onThumbnailReady: (() -> Void)?": "Metal redraw callback invoked after decoding, not rendered state",
        "Sources/Views/Shared/GUIState.swift: @ObservationIgnored private let themeBacking = GUIThemeBacking()": "stable dependency reference; backing fields are observed",
        "Sources/Views/Shared/GUIState.swift: @ObservationIgnored private let windowContentBacking: GUIWindowContentBacking": "stable dependency reference; backing fields are observed",
        "Sources/Views/Shared/GUIState.swift: @ObservationIgnored public lazy private(set) var editorInput = EditorHostInput(": "stable host dependency bundle, not rendered state",
        "Sources/Views/Shared/GUIState.swift: @ObservationIgnored public lazy private(set) var editorOverlayInput = EditorOverlayHostInput(": "stable host dependency bundle, not rendered state",
        "Sources/Views/Shared/GUIState.swift: @ObservationIgnored public lazy private(set) var shellInput: ShellHostInput = ShellHostInput(": "stable host dependency bundle, not rendered state",
        "Sources/Views/Shared/GUIState.swift: @ObservationIgnored public lazy private(set) var windowOverlayInput = WindowOverlayHostInput(": "stable host dependency bundle, not rendered state",
        "Sources/Views/Sidebar/FileTreeState.swift: @ObservationIgnored private let localPresentationStore: LocalPresentationStore": "stable local presentation dependency; owned preview fields remain observed",
        "Sources/Views/StartupText.swift: @ObservationIgnored private weak var document: StartupText.Document?": "mounted native view handle; the active responder is observed separately",
    ]

    /// Review field identities cancel native press tracking on a replacement
    /// action. The selected-row draw probe also belongs to an exact offered
    /// document: replacing it retires the old witness and requires a new draw.
    /// No enclosing pane or generic generation-driven identity is exempt.
    private static let reviewActionIdentities: [String: Int] = [
        ".id(ReviewActionIdentity(generation: document.generation, offer: document.offer, node: node.id, index: index))": 2,
        ".id(ReviewDrawIdentity(generation: document.generation, offer: document.offer))": 1
    ]

    @Test("production Swift stays free of synthetic invalidation")
    func productionSwiftRejectsSyntheticInvalidation() throws {
        var violations: [String] = []
        var reviewActionIdentities: [String] = []

        for source in try productionSources() {
            for term in Self.bannedTerms.intersection(source.tokenSet).sorted() {
                violations.append("\(source.path): banned identifier `\(term)`")
            }
            for read in try discardedCorrelationReads(in: source.sanitized) {
                violations.append("\(source.path): invalidation-only discarded read `\(read)`")
            }
            for call in try revisionDrivenIdentityCalls(in: source.sanitized, original: source.contents) {
                if source.path == "Sources/Views/EditorChrome/TaskReviewPaneView.swift",
                   Self.reviewActionIdentities[call] != nil {
                    reviewActionIdentities.append(call)
                    continue
                }
                violations.append("\(source.path): revision/frame-token identity `\(call)`")
            }
        }
        #expect(occurrenceCounts(reviewActionIdentities) == Self.reviewActionIdentities)

        record(violations)
    }

    @Test("editor presentation paths do not regain fragmented authorities")
    func editorPresentationRejectsFragmentedAuthorities() throws {
        let bannedFragments = [
            "func render(frameState:",
            "render(frameState:",
            "currentFrameWindowIds",
            "frameState.dirty",
            "markRendered(",
            "editorInput?.currentWindowContents",
            "visibleEditorSnapshot?.windowIds ?? dispatcher.committedEditorSnapshot",
        ]

        // AC6 (#2999) moved these editor authorities off mutable `FrameState` onto
        // the committed snapshot (its surfaces, `activeWindowId`, and
        // `EditorSnapshotMetadata`). A new `frameState.<field>` read for any of them
        // re-fragments that single authority. Word boundaries keep the still-valid
        // chrome fields `frameState.gutterColors` and `frameState.gutterSeparatorColor`
        // — and identically named snapshot/content/metadata properties — from
        // tripping the ban.
        let removedFrameStateFields = [
            "cursorRow", "cursorCol", "cursorShape", "cursorVisible", "gutterCol",
            "windowGutters", "activeWindowId", "splitBorderColor", "verticalSeparators",
            "horizontalSeparators", "windowIndentGuides",
        ]
        let removedFieldPatterns = try removedFrameStateFields.map { field in
            (field: field, regex: try NSRegularExpression(pattern: #"\bframeState\s*\.\s*"# + field + #"\b"#))
        }
        // `PreparedWindowUpdates` was the pre-AC6 fragmented per-window update
        // bundle; the committed editor snapshot fully replaced it.
        let preparedWindowUpdatesPattern = try NSRegularExpression(pattern: #"\bPreparedWindowUpdates\b"#)

        var violations: [String] = []

        for source in try productionSources() {
            for fragment in bannedFragments where source.sanitized.contains(fragment) {
                violations.append("\(source.path): banned editor presentation fragment `\(fragment)`")
            }

            if source.sanitized.contains("frameState") {
                let range = NSRange(source.sanitized.startIndex..<source.sanitized.endIndex, in: source.sanitized)
                for banned in removedFieldPatterns
                where banned.regex.firstMatch(in: source.sanitized, range: range) != nil {
                    violations.append("\(source.path): banned removed FrameState authority `frameState.\(banned.field)`")
                }
            }
            if source.sanitized.contains("PreparedWindowUpdates") {
                let range = NSRange(source.sanitized.startIndex..<source.sanitized.endIndex, in: source.sanitized)
                if preparedWindowUpdatesPattern.firstMatch(in: source.sanitized, range: range) != nil {
                    violations.append("\(source.path): banned fragmented authority `PreparedWindowUpdates`")
                }
            }
        }

        record(violations)
    }

    @Test("every production Observation type and ignored declaration is classified")
    func globalObservationInventoryIsExact() throws {
        let sources = try productionSources()
        let actualObservable = try Set(sources.flatMap(observableDeclarations(in:)))
        #expect(actualObservable == Set(Self.observationTypeAllowlist.keys))

        let actualIgnored = occurrenceCounts(sources.flatMap(ignoredDeclarations(in:)))
        let expectedIgnored = Dictionary(uniqueKeysWithValues: Self.ignoredDeclarationAllowlist.keys.map { ($0, 1) })
        #expect(actualIgnored == expectedIgnored)

        let attributeFixture = ProductionSource(
            path: "Fixture.swift",
            contents: "@Observable @MainActor final class InlineOwner {}\n@Observable\n@MainActor\nfinal class StackedOwner {}",
            sanitized: "@Observable @MainActor final class InlineOwner {}\n@Observable\n@MainActor\nfinal class StackedOwner {}"
        )
        #expect(try observableDeclarations(in: attributeFixture) == [
            "Fixture.swift#InlineOwner", "Fixture.swift#StackedOwner"
        ])

        let duplicateIgnored = ProductionSource(
            path: "Fixture.swift",
            contents: "@ObservationIgnored private var cache = 0\n@ObservationIgnored private var cache = 0",
            sanitized: "@ObservationIgnored private var cache = 0\n@ObservationIgnored private var cache = 0"
        )
        #expect(occurrenceCounts(ignoredDeclarations(in: duplicateIgnored)).values.first == 2)
    }

    @Test("committed correlation types and accessors stay inside owned boundaries")
    func committedCorrelationBoundaries() throws {
        let allowedPaths: [String: Set<String>] = [
            "GUICommittedFrame": [
                "Sources/Views/Shared/GUIFrameCorrelation.swift",
                "Sources/Views/Shared/GUIFramePresentationMetrics.swift",
                "Sources/Renderer/CommandDispatcher.swift",
                "Sources/Renderer/CoreTextMetalRenderer.swift",
                "Sources/Renderer/OperationReadiness.swift",
                "Sources/Views/Editor/EditorNSView.swift",
            ],
            "GUIFrameImpact": [
                "Sources/Views/Shared/GUIFrameCorrelation.swift",
                "Sources/Views/Shared/GUIFramePresentationMetrics.swift",
                "Sources/Renderer/CommandDispatcher.swift",
                "Sources/Renderer/PreparedFrameTransaction.swift",
            ],
            "expectedNativeDrawFrame": [
                "Sources/Views/Shared/GUIFramePresentationMetrics.swift",
            ],
            "pendingPresentationFrame": [
                "Sources/Renderer/CommandDispatcher.swift",
                "Sources/Views/Editor/EditorNSView.swift",
            ],
            "presentationFrame": [
                "Sources/Views/Shared/GUIFramePresentationMetrics.swift",
                "Sources/Renderer/CoreTextMetalRenderer.swift",
                "Sources/Views/Editor/EditorNSView.swift",
            ],
        ]
        var violations: [String] = []

        let sources = try productionSources()
        for source in sources {
            for term in allowedPaths.keys.sorted()
            where source.tokenSet.contains(term) && !allowedPaths[term, default: []].contains(source.path) {
                violations.append("\(source.path): `\(term)` is outside its correlation boundary")
            }
        }

        let exactAccessorOccurrences: [String: [String: Int]] = [
            "expectedNativeDrawFrame": ["Sources/Views/Shared/GUIFramePresentationMetrics.swift": 2],
            "pendingPresentationFrame": [
                "Sources/Renderer/CommandDispatcher.swift": 1,
            ],
        ]
        for (accessor, expected) in exactAccessorOccurrences {
            let actual = Dictionary(uniqueKeysWithValues: sources.compactMap { source -> (String, Int)? in
                guard source.tokenSet.contains(accessor) else { return nil }
                let count = source.tokens.count { $0 == accessor }
                return count == 0 ? nil : (source.path, count)
            })
            if actual != expected {
                violations.append("`\(accessor)` occurrences changed: \(actual)")
            }
        }

        record(violations)
    }

    @Test("stable semantic identity remains allowed while formatting cannot bypass the policy")
    func stableIdentityAllowances() throws {
        let allowed = ##"""
        // view.id(frameID)
        /* view.id(frameSequence); ObservableObject */
        let ordinary = "view.id(frameSequence)"
        let raw = #"view.id(currentGeneration)"#
        let multiline = """
        view.id(renderGeneration)
        """
        let rawMultiline = #"""
        view.id(frameToken)
        """#
        rows.id(item.id)
        rows.id(entry.id)
        rows.id(index)
        rows.id("bottom-anchor")
        rows.id(item.generation)
        rows.id(model.generation)
        let MyObservableObjectFactory = 1
        """##
        let sanitizedAllowed = Self.sanitizeSwiftSource(allowed)
        #expect(try revisionDrivenIdentityCalls(in: sanitizedAllowed).isEmpty)
        #expect(!Set(Self.identifierTokens(in: sanitizedAllowed)).contains("ObservableObject"))

        let rejected = """
        view.id(revision)
        view.id(state.presentationRevision)
        view.id(frameToken)
        view.id(committed.frameSeq)
        view.id(generation)
        view.id(generation + 1)
        view.id(
            state.presentationRevision
        )
        view
            .id(
                frameID
            )
        view.id(
            frameSequence
        )
        view.id(currentGeneration)
        view.id(renderGeneration)
        view.`id`(frameToken)
        let identity = state.presentationRevision
        view.id(identity)
        view.id("\\(frameToken)")
        view.id(#"\\#(revision)"#)
        view.id("\\(revision /* ( */)")
        """
        #expect(try revisionDrivenIdentityCalls(in: Self.sanitizeSwiftSource(rejected), original: rejected).count == 16)

        let discarded = """
        let _ = frameToken
        _ = generation
        let _ =
            frameSequence
        _ =
            currentGeneration
        // _ = renderGeneration
        let example = "_ = frameID"
        """
        #expect(try discardedCorrelationReads(in: Self.sanitizeSwiftSource(discarded)).count == 4)
        #expect(try discardedCorrelationReads(in: Self.sanitizeSwiftSource("_ = item.id")).isEmpty)
    }

    @Test("presentation metrics remain passive frame-correlated telemetry")
    func metricsSourcePolicy() throws {
        let source = try source(at: "Sources/Views/Shared/GUIFramePresentationMetrics.swift")
        #expect(source.sanitized.contains("\npublic final class GUIFramePresentationMetrics"))
        #expect(!source.sanitized.contains("@Observable\npublic final class GUIFramePresentationMetrics"))
        #expect(!source.sanitized.contains("nonisolated\npublic final class GUIFramePresentationMetrics"))
        #expect(source.sanitized.contains("private var pending: [GUIFrameImpact: Pending] = [:]"))
        #expect(source.sanitized.contains("expectedFrame: metrics.expectedNativeDrawFrame(domain: domain)"))
        #expect(source.sanitized.contains("func frameNativeDrawProbe("))
        #expect(source.tokens.count { $0 == "pending" } == 12)
    }

    private static let cachedProductionSources: Result<[ProductionSource], Error> = Result {
        let sourcesRoot = macosRoot.appendingPathComponent("Sources", isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(
            at: sourcesRoot,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            throw NSError(
                domain: "GUIObservationGuardrailTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Unable to enumerate production Swift sources at \(sourcesRoot.path)"]
            )
        }

        var urls: [URL] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey])
            if values.isRegularFile == true { urls.append(url) }
        }
        let sortedURLs = urls.sorted { $0.path < $1.path }
        return try sortedURLs.map { url in
            let relativePath = String(url.resolvingSymlinksInPath().path.dropFirst(macosRoot.path.count + 1))
            let contents = try String(contentsOf: url, encoding: .utf8)
            return ProductionSource(
                path: relativePath,
                contents: contents,
                sanitized: sanitizeSwiftSource(contents)
            )
        }
    }

    private func productionSources() throws -> [ProductionSource] {
        let sources = try Self.cachedProductionSources.get()
        #expect(!sources.isEmpty)
        return sources
    }

    private func source(at path: String) throws -> ProductionSource {
        if let cached = try? Self.cachedProductionSources.get().first(where: { $0.path == path }) {
            return cached
        }
        let url = Self.macosRoot.appendingPathComponent(path)
        let contents = try String(contentsOf: url, encoding: .utf8)
        return ProductionSource(path: path, contents: contents, sanitized: Self.sanitizeSwiftSource(contents))
    }

    private func observableDeclarations(in source: ProductionSource) throws -> [String] {
        guard source.tokenSet.contains("Observable") else { return [] }
        let regex = try NSRegularExpression(
            pattern: #"@Observable(?:(?:\s+@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?)|(?:\s+(?:public|private|fileprivate|internal|package|final)))*\s+(?:class|struct|actor)\s+([A-Za-z_][A-Za-z0-9_]*)"#
        )
        let range = NSRange(source.sanitized.startIndex..<source.sanitized.endIndex, in: source.sanitized)
        return regex.matches(in: source.sanitized, range: range).compactMap { match in
            guard let nameRange = Range(match.range(at: 1), in: source.sanitized) else { return nil }
            return "\(source.path)#\(source.sanitized[nameRange])"
        }
    }

    private func ignoredDeclarations(in source: ProductionSource) -> [String] {
        guard source.tokenSet.contains("ObservationIgnored") else { return [] }
        let originalLines = source.contents.split(separator: "\n", omittingEmptySubsequences: false)
        let sanitizedLines = source.sanitized.split(separator: "\n", omittingEmptySubsequences: false)
        return zip(originalLines, sanitizedLines).compactMap { original, sanitized in
            guard Self.identifierTokens(in: String(sanitized)).contains("ObservationIgnored") else { return nil }
            return "\(source.path): \(original.trimmingCharacters(in: .whitespaces))"
        }
    }

    private func discardedCorrelationReads(in source: String) throws -> [String] {
        let regex = try NSRegularExpression(
            pattern: #"\b(?:let\s+)?_\s*=\s*([A-Za-z_][A-Za-z0-9_]*(?:\s*\.\s*[A-Za-z_][A-Za-z0-9_]*)*)"#
        )
        let range = NSRange(source.startIndex..<source.endIndex, in: source)
        return regex.matches(in: source, range: range).compactMap { match in
            guard let expressionRange = Range(match.range(at: 1), in: source),
                  containsCorrelationIdentity(in: String(source[expressionRange])),
                  let readRange = Range(match.range, in: source) else { return nil }
            return source[readRange].split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        }
    }

    private func revisionDrivenIdentityCalls(in source: String, original: String? = nil) throws -> [String] {
        let regex = try NSRegularExpression(pattern: #"\.\s*`?id`?\s*\("#)
        let fullRange = NSRange(source.startIndex..<source.endIndex, in: source)
        let calls = regex.matches(in: source, range: fullRange)
        guard !calls.isEmpty else { return [] }
        let aliases = try correlationAliases(in: source)
        return calls.compactMap { match in
            guard let matchRange = Range(match.range, in: source) else { return nil }
            let open = source.index(before: matchRange.upperBound)
            let argumentStart = source.index(after: open)
            var cursor = argumentStart
            var depth = 1
            while cursor < source.endIndex, depth > 0 {
                if source[cursor] == "(" { depth += 1 }
                if source[cursor] == ")" { depth -= 1 }
                cursor = source.index(after: cursor)
            }
            guard depth == 0 else { return nil }
            let close = source.index(before: cursor)
            let argumentRange = argumentStart..<close
            let argument = String(source[argumentRange])
            let interpolationViolation = original.flatMap { correspondingSlice(argumentRange, from: source, in: $0) }
                .map { interpolationBodies(in: String($0)) }
                .map { bodies in
                    bodies.contains { body in
                        let sanitizedBody = Self.sanitizeSwiftSource(body)
                        return containsCorrelationIdentity(in: sanitizedBody)
                            || Self.identifierTokens(in: sanitizedBody).contains(where: aliases.contains)
                    }
                } ?? false
            guard containsCorrelationIdentity(in: argument)
                    || Self.identifierTokens(in: argument).contains(where: aliases.contains)
                    || interpolationViolation else { return nil }
            let callRange = matchRange.lowerBound..<cursor
            let reported = original.flatMap { correspondingSlice(callRange, from: source, in: $0) }
                .map(String.init) ?? String(source[callRange])
            return reported.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        }
    }

    private func correspondingSlice(
        _ range: Range<String.Index>,
        from sanitized: String,
        in original: String
    ) -> Substring? {
        guard let lowerUTF8 = range.lowerBound.samePosition(in: sanitized.utf8),
              let upperUTF8 = range.upperBound.samePosition(in: sanitized.utf8) else { return nil }
        let lowerOffset = sanitized.utf8.distance(from: sanitized.utf8.startIndex, to: lowerUTF8)
        let upperOffset = sanitized.utf8.distance(from: sanitized.utf8.startIndex, to: upperUTF8)
        guard let originalLower = String.Index(
            original.utf8.index(original.utf8.startIndex, offsetBy: lowerOffset),
            within: original
        ), let originalUpper = String.Index(
            original.utf8.index(original.utf8.startIndex, offsetBy: upperOffset),
            within: original
        ) else { return nil }
        return original[originalLower..<originalUpper]
    }

    private func interpolationBodies(in source: String) -> [String] {
        let bytes = Array(source.utf8)
        var bodies: [String] = []
        var index = 0
        while index < bytes.count {
            guard bytes[index] == 92 else {
                index += 1
                continue
            }
            var markerEnd = index + 1
            while markerEnd < bytes.count, bytes[markerEnd] == 35 { markerEnd += 1 }
            guard markerEnd < bytes.count, bytes[markerEnd] == 40 else {
                index += 1
                continue
            }
            let bodyStart = markerEnd + 1
            guard let bodyEnd = interpolationBodyEnd(in: bytes, startingAt: bodyStart) else { break }
            let body = String(decoding: bytes[bodyStart..<bodyEnd], as: UTF8.self)
            bodies.append(body)
            bodies.append(contentsOf: interpolationBodies(in: body))
            index = bodyEnd + 1
        }
        return bodies
    }

    private func interpolationBodyEnd(in bytes: [UInt8], startingAt start: Int) -> Int? {
        var cursor = start
        var depth = 1
        while cursor < bytes.count {
            if cursor + 1 < bytes.count, bytes[cursor] == 47, bytes[cursor + 1] == 47 {
                cursor += 2
                while cursor < bytes.count, bytes[cursor] != 10, bytes[cursor] != 13 { cursor += 1 }
                continue
            }
            if cursor + 1 < bytes.count, bytes[cursor] == 47, bytes[cursor + 1] == 42 {
                cursor = blockCommentEnd(in: bytes, startingAt: cursor + 2)
                continue
            }
            if let end = stringLiteralEnd(in: bytes, startingAt: cursor) {
                cursor = end
                continue
            }
            if bytes[cursor] == 40 { depth += 1 }
            if bytes[cursor] == 41 {
                depth -= 1
                if depth == 0 { return cursor }
            }
            cursor += 1
        }
        return nil
    }

    private func blockCommentEnd(in bytes: [UInt8], startingAt start: Int) -> Int {
        var cursor = start
        var depth = 1
        while cursor < bytes.count, depth > 0 {
            if cursor + 1 < bytes.count, bytes[cursor] == 47, bytes[cursor + 1] == 42 {
                depth += 1
                cursor += 2
            } else if cursor + 1 < bytes.count, bytes[cursor] == 42, bytes[cursor + 1] == 47 {
                depth -= 1
                cursor += 2
            } else {
                cursor += 1
            }
        }
        return cursor
    }

    private func stringLiteralEnd(in bytes: [UInt8], startingAt start: Int) -> Int? {
        var hashCount = 0
        while start + hashCount < bytes.count, bytes[start + hashCount] == 35 { hashCount += 1 }
        let quoteIndex = start + hashCount
        guard quoteIndex < bytes.count, bytes[quoteIndex] == 34 else { return nil }
        let multiline = quoteIndex + 2 < bytes.count
            && bytes[quoteIndex + 1] == 34
            && bytes[quoteIndex + 2] == 34
        let quoteCount = multiline ? 3 : 1
        var cursor = quoteIndex + quoteCount
        while cursor < bytes.count {
            let hasQuotes = cursor + quoteCount <= bytes.count
                && bytes[cursor..<(cursor + quoteCount)].allSatisfy { $0 == 34 }
            let hashesStart = cursor + quoteCount
            let hasHashes = hashesStart + hashCount <= bytes.count
                && bytes[hashesStart..<(hashesStart + hashCount)].allSatisfy { $0 == 35 }
            if hasQuotes, hasHashes {
                if hashCount > 0 || !quoteIsEscaped(in: bytes, at: cursor) {
                    return hashesStart + hashCount
                }
            }
            cursor += 1
        }
        return bytes.count
    }

    private func quoteIsEscaped(in bytes: [UInt8], at offset: Int) -> Bool {
        var cursor = offset
        var slashCount = 0
        while cursor > 0, bytes[cursor - 1] == 92 {
            slashCount += 1
            cursor -= 1
        }
        return !slashCount.isMultiple(of: 2)
    }

    private func correlationAliases(in source: String) throws -> Set<String> {
        let regex = try NSRegularExpression(
            pattern: #"\b(?:let|var)\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*([^;\n]+)"#
        )
        let range = NSRange(source.startIndex..<source.endIndex, in: source)
        let assignments = regex.matches(in: source, range: range)
        var aliases: Set<String> = []
        var changed = true
        while changed {
            changed = false
            for match in assignments {
                guard let nameRange = Range(match.range(at: 1), in: source),
                      let valueRange = Range(match.range(at: 2), in: source) else { continue }
                let name = String(source[nameRange])
                let value = String(source[valueRange])
                let aliasesCorrelation = Self.identifierTokens(in: value).contains(where: aliases.contains)
                if containsCorrelationIdentity(in: value) || aliasesCorrelation {
                    changed = aliases.insert(name).inserted || changed
                }
            }
        }
        return aliases
    }

    private func occurrenceCounts(_ values: [String]) -> [String: Int] {
        values.reduce(into: [:]) { counts, value in counts[value, default: 0] += 1 }
    }

    private func containsCorrelationIdentity(in expression: String) -> Bool {
        let identifiers = Self.identifierTokens(in: expression).map { $0.lowercased() }
        guard !identifiers.isEmpty else { return false }
        if identifiers.contains(where: {
            $0 == "frameid"
                || $0 == "framesequence"
                || $0 == "frameseq"
                || $0 == "currentgeneration"
                || $0 == "rendergeneration"
                || $0 == "committedframe"
                || $0 == "revision"
                || $0.hasSuffix("revision")
                || $0.hasSuffix("frameversion")
                || $0.hasSuffix("frametoken")
        }) {
            return true
        }
        let compact = expression.filter { !$0.isWhitespace }
        return compact.range(of: #"(?:^|[^.A-Za-z0-9_])generation\b"#, options: .regularExpression) != nil
    }

    private static func identifierTokens(in source: String) -> [String] {
        source.split { !$0.isLetter && !$0.isNumber && $0 != "_" }.map(String.init)
    }

    /// Blanks comments and all Swift string forms while retaining byte positions and newlines.
    private static func sanitizeSwiftSource(_ source: String) -> String {
        let bytes = Array(source.utf8)
        var result = bytes
        var index = 0

        func blank(_ range: Range<Int>) {
            for offset in range where result[offset] != 10 && result[offset] != 13 {
                result[offset] = 32
            }
        }

        func isEscapedQuote(at offset: Int) -> Bool {
            var cursor = offset
            var slashCount = 0
            while cursor > 0, bytes[cursor - 1] == 92 {
                slashCount += 1
                cursor -= 1
            }
            return !slashCount.isMultiple(of: 2)
        }

        while index < bytes.count {
            if index + 1 < bytes.count, bytes[index] == 47, bytes[index + 1] == 47 {
                let start = index
                index += 2
                while index < bytes.count, bytes[index] != 10, bytes[index] != 13 { index += 1 }
                blank(start..<index)
                continue
            }
            if index + 1 < bytes.count, bytes[index] == 47, bytes[index + 1] == 42 {
                let start = index
                var depth = 1
                index += 2
                while index < bytes.count, depth > 0 {
                    if index + 1 < bytes.count, bytes[index] == 47, bytes[index + 1] == 42 {
                        depth += 1
                        index += 2
                    } else if index + 1 < bytes.count, bytes[index] == 42, bytes[index + 1] == 47 {
                        depth -= 1
                        index += 2
                    } else {
                        index += 1
                    }
                }
                blank(start..<index)
                continue
            }

            var hashCount = 0
            while index + hashCount < bytes.count, bytes[index + hashCount] == 35 { hashCount += 1 }
            let quoteIndex = index + hashCount
            guard quoteIndex < bytes.count, bytes[quoteIndex] == 34 else {
                index += 1
                continue
            }

            let start = index
            let isMultiline = quoteIndex + 2 < bytes.count
                && bytes[quoteIndex + 1] == 34
                && bytes[quoteIndex + 2] == 34
            let quoteCount = isMultiline ? 3 : 1
            index = quoteIndex + quoteCount
            while index < bytes.count {
                let hasQuotes = index + quoteCount <= bytes.count
                    && bytes[index..<(index + quoteCount)].allSatisfy { $0 == 34 }
                let hashesStart = index + quoteCount
                let hasHashes = hashesStart + hashCount <= bytes.count
                    && bytes[hashesStart..<(hashesStart + hashCount)].allSatisfy { $0 == 35 }
                if hasQuotes, hasHashes, hashCount > 0 || !isEscapedQuote(at: index) {
                    index = hashesStart + hashCount
                    break
                }
                index += 1
            }
            blank(start..<index)
        }

        return String(decoding: result, as: UTF8.self)
    }

    private func record(_ violations: [String]) {
        guard !violations.isEmpty else { return }
        Issue.record(Comment(rawValue: violations.sorted().joined(separator: "\n")))
    }

    private static let macosRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .resolvingSymlinksInPath()
}
