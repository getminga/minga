import AppKit
import Foundation
import XCTest
@MainActor
final class MingaAccessibilityWorkflowTests: XCTestCase {
    private let timeout: TimeInterval = 15
    // A clean hosted runner can take more than 15 seconds to publish the embedded release's first semantic frame. This remains a predicate wait; all later operations keep the tighter deadline.
    private let firstFrameTimeout: TimeInterval = 30
    private var accessibilityClient: AccessibilityClient?
    private var launchedApplication: XCUIApplication?
    private var timings: [OperationTiming] = []

    func testRealApplicationAccessibilityNavigationAndFocus() throws {
        let environment = ProcessInfo.processInfo.environment
        let variant = environment["MINGA_AX_VARIANT"] ?? "unspecified"
        defer {
            launchedApplication?.terminate()
            launchedApplication = nil
        }

        do {
            let inputs = try AccessibilityTestInputs.fromEnvironment(environment)
            try AccessibilityClient.requireProcessTrust(
                waitForTrust: environment["MINGA_AX_WAIT_FOR_TRUST"] == "YES"
            )
            let application = configuredApplication(inputs: inputs)
            launchedApplication = application
            let client = try launch(
                application,
                environment: environment,
                variant: variant
            )
            accessibilityClient = client
            try runScenario(app: application, client: client, environment: environment)
            try writeTimings(variant: variant, status: "passed")
        } catch {
            try? writeTimings(variant: variant, status: "failed")
            captureFailure(message: String(describing: error))
            XCTFail(String(describing: error))
        }
    }
}
private extension MingaAccessibilityWorkflowTests {
    func runScenario(
        app: XCUIApplication,
        client: AccessibilityClient,
        environment: [String: String]
    ) throws {
        try openInitialAlpha(app: app, client: client)
        try verifyInitialEditorFocus(app: app, client: client)
        try activateBetaThroughPicker(app: app, client: client)
        try dismissPickerAndVerifyBeta(app: app, client: client)
        try splitAndMoveFocus(app: app, client: client)
        try restartAndVerifyReconnect(app: app, client: client, environment: environment)
    }

    func openInitialAlpha(app: XCUIApplication, client: AccessibilityClient) throws {
        _ = try timed("first-frame-home") {
            try client.waitForNode(
                "the initial home surface before opening the project picker",
                timeout: firstFrameTimeout,
                query: client.elements(ofType: .button, label: "Find a file, SPC SPC")
            ) { _ in true }
        }
        try openProjectPicker(app: app, client: client)
        app.typeText("alpha_target")
        _ = try client.waitForNode(
            "the initial alpha_target.ex picker choice",
            timeout: timeout,
            query: client.elements(ofType: .button, identifierPrefix: "picker-choice-", label: "alpha_target.ex")
        ) { $0.value?.hasPrefix("selected") == true }
        app.typeKey(.return, modifierFlags: [])
    }

    func verifyInitialEditorFocus(app: XCUIApplication, client: AccessibilityClient) throws {
        let alphaQuery = client.elements(
            ofType: .textView,
            identifierPrefix: "minga.editor.",
            labelContains: "alpha_target.ex"
        )
        let alpha = try timed("first-frame") {
            try client.waitForNode(
                "the first fixture editor pane",
                timeout: firstFrameTimeout,
                query: alphaQuery
            ) {
                $0.value?.contains("ALPHA PANE λ🙂") == true
            }
        }
        try require(
            alpha.identifier?.hasPrefix("minga.editor.") == true,
            "Alpha pane lacks its stable accessibility identity"
        )
        try client.requireRawAccessibilityAccess()
        try client.waitForRawFocus(
            "the initial alpha editor AX focus",
            timeout: timeout,
            node: alpha
        )
        let initialSelection = try client.waitForRawFocusedEditorNode(
            "the initial insertion position",
            timeout: timeout,
            query: alphaQuery
        ) {
            $0.selectedTextRange == NSRange(location: 0, length: 0) && $0.selectedText == nil
        }
        try require(
            initialSelection.selectedTextRange == NSRange(location: 0, length: 0),
            "Alpha pane does not expose the initial insertion position"
        )

        app.typeText("$")
        _ = try client.waitForRawFocusedEditorNode(
            "the insertion position before the Unicode emoji", timeout: timeout, query: alphaQuery
        ) {
            $0.selectedTextRange == NSRange(location: 12, length: 0) && $0.selectedText == nil
        }

        app.typeText("v")
        _ = try client.waitForRawFocusedEditorNode(
            "the visual selection of the Unicode emoji", timeout: timeout, query: alphaQuery
        ) {
            $0.selectedTextRange == NSRange(location: 12, length: 2) && $0.selectedText == "🙂"
        }

        app.typeKey(.escape, modifierFlags: [])
        _ = try timed("focus-after-mode-cycle") {
            try client.waitForRawFocusedEditorNode(
                "the restored alpha editor insertion state", timeout: timeout, query: alphaQuery
            ) {
                $0.selectedTextRange == NSRange(location: 12, length: 0) && $0.selectedText == nil
            }
        }
    }

    func activateBetaThroughPicker(app: XCUIApplication, client: AccessibilityClient) throws {
        try openProjectPicker(app: app, client: client)
        app.typeText("target")

        let alphaChoiceQuery = client.elements(
            ofType: .button,
            identifierPrefix: "picker-choice-",
            label: "alpha_target.ex"
        )
        let betaChoiceQuery = client.elements(
            ofType: .button,
            identifierPrefix: "picker-choice-",
            label: "beta_target.ex"
        )
        let betaChoice = try timed("picker-filter") {
            let choices = try client.waitForNodes(
                "both fixture picker choices after filtering target",
                timeout: timeout,
                query: client.elements(ofType: .button, identifierPrefix: "picker-choice-")
            ) { items in
                items.contains { $0.label == "alpha_target.ex" }
                    && items.contains { $0.label == "beta_target.ex" }
            }
            if choices.first(where: { $0.label == "beta_target.ex" })?.value?.hasPrefix("selected") == true {
                app.typeKey(.downArrow, modifierFlags: [])
                _ = try client.waitForNode(
                    "alpha_target.ex selected so beta_target.ex is nonselected",
                    timeout: timeout,
                    query: alphaChoiceQuery
                ) {
                    $0.value?.hasPrefix("selected") == true
                }
            }
            return try client.waitForNode(
                "a nonselected beta_target.ex picker choice",
                timeout: timeout,
                query: betaChoiceQuery
            ) {
                $0.value?.hasPrefix("available") == true
            }
        }
        try require(betaChoice.identifier?.isEmpty == false, "The beta picker choice lacks semantic identity")

        try timed("picker-ax-activation") {
            try client.performPress(on: betaChoice)
            try client.waitForAbsence(
                "the picker to dismiss after accessibility activation",
                timeout: timeout,
                query: findFileChoicesQuery(client: client)
            )
        }

        let beta = try client.waitForNode(
            "the activated beta_target.ex editor",
            timeout: timeout,
            query: editorPaneQuery(named: "beta_target.ex", client: client)
        ) {
            $0.value?.contains("BETA PANE é🙂") == true
        }
        try client.waitForRawFocus(
            "the activated beta_target.ex editor AX focus",
            timeout: timeout,
            node: beta
        )
        try waitForFocusedFileTitle(named: "beta_target.ex", client: client)
    }

    func dismissPickerAndVerifyBeta(app: XCUIApplication, client: AccessibilityClient) throws {
        try openProjectPicker(app: app, client: client)
        app.typeText("alpha")
        _ = try client.waitForNode(
            "the filtered alpha_target.ex picker choice",
            timeout: timeout,
            query: client.elements(
                ofType: .button,
                identifierPrefix: "picker-choice-",
                label: "alpha_target.ex"
            )
        ) { _ in true }
        app.typeKey(.escape, modifierFlags: [])
        _ = try timed("picker-dismissal-focus-return") {
            let beta = try client.waitForNode(
                "beta editor focus after picker dismissal",
                timeout: timeout,
                query: editorPaneQuery(named: "beta_target.ex", client: client)
            ) {
                $0.value?.contains("BETA PANE é🙂") == true
            }
            try client.waitForRawFocus(
                "beta editor raw AX focus after picker dismissal",
                timeout: timeout,
                node: beta
            )
        }
        try waitForFocusedFileTitle(named: "beta_target.ex", client: client)
    }

    func splitAndMoveFocus(app: XCUIApplication, client: AccessibilityClient) throws {
        app.typeText(" wv")
        let splitPanes = try timed("split-discovery") {
            try client.waitForNodes(
                "two distinct editor panes",
                timeout: timeout,
                query: client.elements(ofType: .textView, identifierPrefix: "minga.editor."),
                until: { $0.count == 2 && Set($0.compactMap(\.identifier)).count == 2 }
            )
        }
        try require(
            splitPanes.allSatisfy { $0.label?.contains("beta_target.ex") == true },
            "The split did not expose the expected beta fixture in both panes"
        )

        try openProjectPicker(app: app, client: client)
        app.typeText("alpha_target")
        let alphaChoice = try client.waitForNode(
            "the alpha_target.ex picker choice",
            timeout: timeout,
            query: client.elements(
                ofType: .button,
                identifierPrefix: "picker-choice-",
                label: "alpha_target.ex"
            )
        ) {
            $0.value?.hasPrefix("available") == true || $0.value?.hasPrefix("selected") == true
        }
        try timed("picker-ax-switch") {
            try client.performPress(on: alphaChoice)
            try client.waitForAbsence(
                "the picker to dismiss after switching left pane to alpha_target.ex",
                timeout: timeout,
                query: findFileChoicesQuery(client: client)
            )
        }

        let distinctPanes = try distinctAlphaAndBetaPanes(client: client)
        let activeAlpha = try requireNode(
            distinctPanes.first { isEditorPane($0, named: "alpha_target.ex") },
            "Accessibility activation for alpha_target.ex did not expose the alpha pane"
        )
        try client.waitForRawFocus(
            "alpha AX focus after switching left pane",
            timeout: timeout,
            node: activeAlpha
        )
        try require(
            activeAlpha.value?.contains("ALPHA PANE λ🙂") == true,
            "Focused alpha pane exposes the wrong text"
        )
        try waitForFocusedFileTitle(named: "alpha_target.ex", client: client)

        let inactiveBeta = try requireNode(
            distinctPanes.first { isEditorPane($0, named: "beta_target.ex") },
            "The beta pane disappeared after opening alpha_target.ex in the left pane"
        )
        try timed("pane-ax-focus") { try client.focus(inactiveBeta) }
        try verifyFocusedBeta(client: client)

        // Verify keyboard split switching updates the real AX focused element and unfocuses the sibling pane.
        app.typeText(" wh")
        let keyboardAlpha = try client.waitForNode(
            "alpha_target.ex to receive keyboard split focus",
            timeout: timeout,
            query: editorPaneQuery(named: "alpha_target.ex", client: client)
        ) { _ in true }
        try client.waitForRawFocus(
            "alpha_target.ex raw AX focus after SPC w h",
            timeout: timeout,
            node: keyboardAlpha
        )
        try waitForFocusedFileTitle(named: "alpha_target.ex", client: client)
        let unfocusedBeta = try client.waitForNode(
            "beta_target.ex pane after switching left",
            timeout: timeout,
            query: editorPaneQuery(named: "beta_target.ex", client: client)
        ) { _ in true }
        try require(
            try !client.rawElementIsFocused(unfocusedBeta),
            "Beta remained AX-focused after keyboard navigation to alpha"
        )

        app.typeText(" wl")
        try verifyFocusedBeta(client: client)
    }

    func restartAndVerifyReconnect(
        app: XCUIApplication,
        client: AccessibilityClient,
        environment: [String: String]
    ) throws {
        let initialPanes = try distinctAlphaAndBetaPanes(client: client)
        let retiredIdentifiers = Set(initialPanes.compactMap(\.identifier))
        try require(
            retiredIdentifiers.count == 2 && retiredIdentifiers.allSatisfy { $0.hasPrefix("minga.editor.1.") },
            "Expected two connection-1 editor pane identifiers before restart, got \(retiredIdentifiers)"
        )
        let bundleIdentifier = try requiredEnvironmentValue(environment, key: "MINGA_AX_APP_BUNDLE_ID")
        let executablePath = try requiredEnvironmentValue(environment, key: "MINGA_AX_APP_EXECUTABLE")
        let executableURL = URL(fileURLWithPath: executablePath).resolvingSymlinksInPath().standardizedFileURL

        app.typeText(" qr")

        let replacementPanes = try timed("beam-restart-reconnect") {
            client.resetElementCache()
            let panes = try client.waitForNodes(
                "replacement connection-2 editor panes after BEAM restart",
                timeout: firstFrameTimeout,
                query: client.elements(ofType: .textView, identifierPrefix: "minga.editor.2."),
                until: { panes in
                    panes.count == 2
                        && panes.contains { self.isEditorPane($0, named: "alpha_target.ex") }
                        && panes.contains { self.isEditorPane($0, named: "beta_target.ex") }
                }
            )
            let pidAfterRestart = try RunningApplicationLocator.pid(
                bundleIdentifier: bundleIdentifier,
                executableURL: executableURL,
                timeout: timeout
            )
            try require(
                pidAfterRestart == client.processID,
                "Expected bundled Minga.app PID \(client.processID) to stay alive across BEAM restart, got \(pidAfterRestart)"
            )
            return panes
        }

        let currentPanes = try client.waitForNodes(
            "all editor panes after reconnect",
            timeout: timeout,
            query: client.elements(ofType: .textView, identifierPrefix: "minga.editor."),
            until: { $0.count == 2 }
        )
        let currentIdentifiers = Set(currentPanes.compactMap(\.identifier))
        try require(
            currentIdentifiers.isDisjoint(with: retiredIdentifiers),
            "Retired pane identifiers survived BEAM restart: \(currentIdentifiers.intersection(retiredIdentifiers))"
        )
        try require(
            currentIdentifiers.allSatisfy { $0.hasPrefix("minga.editor.2.") },
            "Expected only connection-2 pane identifiers after reconnect, got \(currentIdentifiers)"
        )
        for retired in retiredIdentifiers {
            try require(
                try !client.hasRawAccessibilityElement(identifier: retired),
                "Retired AX element \(retired) remained reachable in raw AX tree after reconnect"
            )
        }
        try require(
            replacementPanes.count == 2,
            "Expected two replacement panes after reconnect, got \(replacementPanes.count)"
        )

        try verifyFocusedBeta(client: client)
        let betaQuery = editorPaneQuery(named: "beta_target.ex", client: client)
        app.typeText("$v")
        _ = try client.waitForRawFocusedEditorNode(
            "visual selection on replacement beta pane after reconnect",
            timeout: timeout,
            query: betaQuery
        ) {
            $0.selectedTextRange == NSRange(location: 12, length: 2) && $0.selectedText == "🙂"
        }
        app.typeKey(.escape, modifierFlags: [])
        _ = try client.waitForRawFocusedEditorNode(
            "cleared selection on replacement beta pane after reconnect",
            timeout: timeout,
            query: betaQuery
        ) {
            $0.selectedTextRange == NSRange(location: 12, length: 0) && $0.selectedText == nil
        }
    }

    func distinctAlphaAndBetaPanes(client: AccessibilityClient) throws -> [AccessibilityNode] {
        try client.waitForNodes(
            "alpha and beta in distinct panes",
            timeout: timeout,
            query: client.elements(ofType: .textView, identifierPrefix: "minga.editor."),
            until: { panes in
                panes.count == 2
                    && panes.contains { self.isEditorPane($0, named: "alpha_target.ex") }
                    && panes.contains { self.isEditorPane($0, named: "beta_target.ex") }
            }
        )
    }

    func verifyFocusedBeta(client: AccessibilityClient) throws {
        let focusedBeta = try client.waitForNode(
            "beta_target.ex to own real keyboard focus",
            timeout: timeout,
            query: editorPaneQuery(named: "beta_target.ex", client: client)
        ) { _ in true }
        try client.waitForRawFocus(
            "beta_target.ex raw AX focus",
            timeout: timeout,
            node: focusedBeta
        )
        try require(
            focusedBeta.value?.contains("BETA PANE é🙂") == true,
            "Focused beta pane exposes the wrong text"
        )
        let alpha = try client.waitForNode(
            "the inactive alpha_target.ex pane",
            timeout: timeout,
            query: editorPaneQuery(named: "alpha_target.ex", client: client)
        ) { _ in true }
        try require(
            try !client.rawElementIsFocused(alpha),
            "Alpha remained AX-focused after focusing the named beta pane"
        )
        try waitForFocusedFileTitle(named: "beta_target.ex", client: client)
    }
}

private extension MingaAccessibilityWorkflowTests {
    func configuredApplication(inputs: AccessibilityTestInputs) -> XCUIApplication {
        let application = XCUIApplication()
        application.launchArguments = [
            "-NSTreatUnknownArgumentsAsOpen", "NO",
            "--editor",
            "--config", inputs.config.path,
            "--debug-log", inputs.debugLog.path,
            "--minga-ipc-runtime-parent", inputs.runtimeParent.path,
            inputs.alpha.deletingLastPathComponent().path
        ]
        application.launchEnvironment = isolatedEnvironment(inputs: inputs)
        return application
    }

    func launch(
        _ application: XCUIApplication,
        environment: [String: String],
        variant: String
    ) throws -> AccessibilityClient {
        let bundleIdentifier = try requiredEnvironmentValue(environment, key: "MINGA_AX_APP_BUNDLE_ID")
        let executablePath = try requiredEnvironmentValue(environment, key: "MINGA_AX_APP_EXECUTABLE")
        let executableURL = URL(fileURLWithPath: executablePath).resolvingSymlinksInPath().standardizedFileURL
        let processID = try timed("launch-\(variant)") {
            application.launch()
            return try RunningApplicationLocator.pid(
                bundleIdentifier: bundleIdentifier,
                executableURL: executableURL,
                timeout: timeout
            )
        }
        return AccessibilityClient(application: application, processID: processID)
    }

    func openProjectPicker(app: XCUIApplication, client: AccessibilityClient) throws {
        app.typeText("  ")
        _ = try client.waitForNode(
            "the Find file choices container",
            timeout: timeout,
            query: findFileChoicesQuery(client: client)
        ) { _ in true }
        let queryField = try client.waitForNode(
            "the native picker query field",
            timeout: timeout,
            query: client.elements(ofType: .textField, identifierPrefix: "minga.picker.query")
        ) { _ in true }
        try client.waitForRawFocus(
            "the native picker query field AX focus",
            timeout: timeout,
            node: queryField
        )
    }

    func waitForFocusedFileTitle(named fileName: String, client: AccessibilityClient) throws {
        _ = try client.waitForNode(
            "the focused Jump Bar for \(fileName)",
            timeout: timeout,
            query: focusedFileQuery(named: fileName, client: client)
        ) { node in
            node.value == "Active pane" || node.value?.hasPrefix("Active pane") == true
        }
    }

    func isEditorPane(_ node: AccessibilityNode, named fileName: String) -> Bool {
        node.role == .textView && node.label?.contains(fileName) == true
    }

    func editorPaneQuery(named fileName: String, client: AccessibilityClient) -> XCUIElementQuery {
        client.elements(
            ofType: .textView,
            identifierPrefix: "minga.editor.",
            labelContains: fileName
        )
    }

    func focusedFileQuery(named fileName: String, client: AccessibilityClient) -> XCUIElementQuery {
        client.elements(
            ofType: .any,
            identifierPrefix: "minga.pane-header.",
            labelContains: fileName
        )
    }

    func findFileChoicesQuery(client: AccessibilityClient) -> XCUIElementQuery {
        client.elements(ofType: .any, label: "Find file choices")
    }

    func isolatedEnvironment(inputs: AccessibilityTestInputs) -> [String: String] {
        [
            "HOME": inputs.home.path,
            "CFFIXED_USER_HOME": inputs.home.path,
            "XDG_CONFIG_HOME": inputs.xdgConfigHome.path,
            "XDG_DATA_HOME": inputs.xdgDataHome.path,
            "XDG_CACHE_HOME": inputs.xdgCacheHome.path,
            "XDG_STATE_HOME": inputs.xdgStateHome.path,
            "TMPDIR": inputs.temporaryDirectory.path,
            "MINGA_DEV_PROFILE": inputs.home.deletingLastPathComponent().path,
            "MINGA_AX_ISOLATED_RUN": "1",
            "MINGA_AX_FOCUS_LOG": inputs.debugLog
                .deletingLastPathComponent()
                .appendingPathComponent("focus-diagnostics.json")
                .path
        ]
    }
}

private extension MingaAccessibilityWorkflowTests {
    func timed<T>(_ operation: String, body: () throws -> T) rethrows -> T {
        let start = ContinuousClock.now
        defer {
            let duration = start.duration(to: .now)
            let milliseconds = Double(duration.components.seconds) * 1_000
                + Double(duration.components.attoseconds) / 1_000_000_000_000_000
            timings.append(OperationTiming(operation: operation, milliseconds: milliseconds))
        }
        return try body()
    }

    func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try condition() else { throw WorkflowFailure.unmet(message) }
    }

    func requireNode(_ node: AccessibilityNode?, _ message: String) throws -> AccessibilityNode {
        guard let node else { throw WorkflowFailure.unmet(message) }
        return node
    }

    func requiredEnvironmentValue(_ environment: [String: String], key: String) throws -> String {
        guard let value = environment[key], !value.isEmpty else {
            throw WorkflowFailure.unmet("INFRASTRUCTURE: \(key) is required")
        }
        return value
    }

    func captureFailure(message: String) {
        attachText(message, name: "Minga accessibility failure")
        if let launchedApplication, launchedApplication.exists {
            let screenshot = launchedApplication.screenshot()
            let attachment = XCTAttachment(screenshot: screenshot)
            attachment.name = "Minga accessibility failure"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        if let accessibilityClient {
            let tree = accessibilityClient.boundedTreeDump()
            attachText(tree, name: "Bounded accessibility tree")
        }
    }

    func writeTimings(variant: String, status: String) throws {
        let payload: [String: Any] = [
            "variant": variant,
            "status": status,
            "operations": timings.map {
                ["operation": $0.operation, "milliseconds": $0.milliseconds]
            }
        ]
        let data = try JSONSerialization.data(
            withJSONObject: payload,
            options: [.prettyPrinted, .sortedKeys]
        )
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "Accessibility workflow timings"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func attachText(_ contents: String, name: String) {
        let attachment = XCTAttachment(string: contents)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
