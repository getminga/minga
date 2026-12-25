import AppKit
import MingaProtocol
import SwiftUI
import Testing
@testable import MingaCore
@testable import MingaUI

@MainActor
@Suite("OnboardingView")
struct OnboardingViewTests {
    private func host<V: View>(_ view: V, size: CGSize) -> NSView {
        let hosting = NSHostingView(rootView: view.environment(\.themeColors, ThemeColors()))
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.layoutSubtreeIfNeeded()
        return hosting
    }

    @Test("OnboardingView renders Step 1 Vim and CUA without error")
    func stepOneVimAndCUA() {
        let vimState = OnboardingState()
        vimState.update(snapshot: PreviewFixtures.onboardingSnapshot(stepIndex: 0, editingModel: 0))
        let vimView = host(OnboardingView(state: vimState, sendAction: nil), size: CGSize(width: 1160, height: 760))
        #expect(vimView.bounds.size == CGSize(width: 1160, height: 760))

        let cuaState = OnboardingState()
        cuaState.update(snapshot: PreviewFixtures.onboardingSnapshot(stepIndex: 0, editingModel: 1))
        let cuaView = host(OnboardingView(state: cuaState, sendAction: nil), size: CGSize(width: 1160, height: 760))
        #expect(cuaView.bounds.size == CGSize(width: 1160, height: 760))
    }

    @Test("OnboardingView renders Step 2 across themes, custom font states, ligatures off, save error, and narrow width")
    func stepTwoVariantsAndNarrow() {
        let themes = ["catppuccin_frappe", "catppuccin_latte", "astrodark"]
        for theme in themes {
            let state = OnboardingState()
            state.update(snapshot: PreviewFixtures.onboardingSnapshot(stepIndex: 1, theme: theme))
            let view = host(OnboardingView(state: state, sendAction: nil), size: CGSize(width: 1160, height: 800))
            #expect(view.bounds.width == 1160)
        }

        // Custom font found
        let foundState = OnboardingState()
        foundState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            customFontSelected: true,
            customFontText: "Menlo",
            customFontStatus: 1,
            customFontStatusText: "Found on this machine",
            fontLigatures: false
        ))
        let foundView = host(OnboardingView(state: foundState, sendAction: nil), size: CGSize(width: 1160, height: 800))
        #expect(foundView.bounds.width == 1160)

        // Custom font not found + save error + omitted zoom hint
        let notFoundState = OnboardingState()
        notFoundState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            customFontSelected: true,
            customFontText: "Input Mono",
            customFontFocused: true,
            customFontStatus: 2,
            customFontStatusText: "Font not found on this machine; previewing fallback",
            fontSize: 6,
            fontLigatures: false,
            fontZoomHint: "",
            saveError: "Could not write ~/.config/minga/config.exs: permission denied"
        ))
        let notFoundView = host(OnboardingView(state: notFoundState, sendAction: nil), size: CGSize(width: 480, height: 800))
        #expect(notFoundView.bounds.width == 480)
    }

    @Test("OnboardingView discovers monospace fonts and ThemeColors supplies 5-dot swatches")
    func fontDiscoveryAndThemeSwatches() {
        let fonts = OnboardingView.discoverMonospaceFonts()
        #expect(!fonts.isEmpty)
        let lower = fonts.map { $0.lowercased() }
        #expect(Set(lower).count == lower.count)

        #expect(ThemeColors.onboardingSwatches(for: "catppuccin_frappe").count == 5)
        #expect(ThemeColors.onboardingSwatches(for: "catppuccin_latte").count == 5)
        #expect(ThemeColors.onboardingSwatches(for: "astrodark").count == 5)
        #expect(ThemeColors.onboardingSwatches(for: "unknown").isEmpty)
    }

    @Test("FrontendActionComposition maps every OnboardingView.Action to its OutboundAction")
    func actionComposition() {
        let surface: Wire.SurfaceID = .singleton(.onboarding)
        let offer = Wire.SurfaceID.singletonOffer
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.selectStep("keys")) == .surfaceActionPayload(surface: surface, offer: offer, actionID: "select_step", rowID: 0, auxID: 0, payload: "keys"))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.next) == .surfaceAction(surface: surface, offer: offer, actionID: "next", rowID: 0))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.back) == .surfaceAction(surface: surface, offer: offer, actionID: "back", rowID: 0))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.finish) == .surfaceAction(surface: surface, offer: offer, actionID: "finish", rowID: 0))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.skip) == .surfaceAction(surface: surface, offer: offer, actionID: "skip", rowID: 0))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.cancel) == .surfaceAction(surface: surface, offer: offer, actionID: "cancel", rowID: 0))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.setEditingModel(1)) == .surfaceAction(surface: surface, offer: offer, actionID: "set_editing_model", rowID: 1))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.setTheme("astrodark")) == .surfaceActionPayload(surface: surface, offer: offer, actionID: "set_theme", rowID: 0, auxID: 0, payload: "astrodark"))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.setFontFamily("Menlo")) == .surfaceActionPayload(surface: surface, offer: offer, actionID: "set_font_family", rowID: 0, auxID: 0, payload: "Menlo"))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.customFontFocus(true)) == .surfaceAction(surface: surface, offer: offer, actionID: "custom_font_focus", rowID: 1))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.customFontChange("Input Mono")) == .surfaceActionPayload(surface: surface, offer: offer, actionID: "custom_font_change", rowID: 0, auxID: 0, payload: "Input Mono"))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.setFontSize(14)) == .surfaceAction(surface: surface, offer: offer, actionID: "set_font_size", rowID: 14))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.adjustFontSize(0x01)) == .fontSizeAdjust(direction: 0x01))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.adjustFontSize(0x00)) == .fontSizeAdjust(direction: 0x00))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.setFontLigatures(false)) == .surfaceAction(surface: surface, offer: offer, actionID: "set_font_ligatures", rowID: 0))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.copyConfigPreview) == .surfaceAction(surface: surface, offer: offer, actionID: "copy_config_preview", rowID: 0))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.setAvailableFonts("Menlo\nMonaco")) == .surfaceActionPayload(surface: surface, offer: offer, actionID: "set_available_fonts", rowID: 0, auxID: 0, payload: "Menlo\nMonaco"))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.retryFailed) == .onboardingRetryFailed)
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.openHome) == .onboardingOpenHome)
    }

    @Test("OnboardingKeyboardController includes Retry and Open Home in focus loop and locks while running")
    func keyboardLoopIncludesFinishRecoveryAndLocksWhileRunning() {
        let controller = OnboardingKeyboardController()
        let baseState = OnboardingState()
        let failedFinish = OnboardingFinishResult(
            phase: 3,
            applyOutcome: 2,
            statusText: "Setup saved; reload rejected",
            recoveryText: "Retry or continue",
            restartSummary: "",
            canRetry: true,
            canOpenHome: false,
            canContinueToHome: true
        )
        let snapshot = OnboardingSnapshot(
            stepIndex: 1,
            steps: [
                OnboardingStep(id: "keys", label: "Keys", subtitle: "Vim", completed: true),
                OnboardingStep(id: "appearance", label: "Appearance", subtitle: "Frappé", completed: false)
            ],
            header: OnboardingHeader(headerSubtitle: "", configPathDisplay: "config.exs", saveError: "", statusLabel: "2 of 2"),
            keys: OnboardingKeysSection(editingModel: 0, options: [], previewTitle: "", previewBadge: "", previewRows: [], paletteTitle: "", paletteCrumb: "", paletteItems: []),
            appearance: OnboardingAppearanceSection(theme: "catppuccin_frappe", themeOptions: [], fontFamily: "Menlo", fontOptions: [], customFontSelected: false, customFontText: "", customFontFocused: false, customFontStatus: 0, customFontStatusText: "", fontSize: 13, fontLigatures: true, fontZoomHint: "", ligatureSample: "", sampleLines: []),
            configPreviewLines: [],
            nav: OnboardingNav(canBack: false, canNext: true, nextLabel: "Retry failed", nextKey: "↩", backLabel: "", backKey: "", skipLabel: "Cancel", skipKey: "esc", footerMoveKey: "j/k", footerMoveLabel: "move", footerNextKey: "↩", footerNextLabel: "retry"),
            finish: failedFinish
        )
        baseState.update(snapshot: snapshot)
        controller.sync(state: baseState, sendAction: nil)

        let controls = controller.orderedControls()
        #expect(controls.contains(.retryFailed))
        #expect(controls.contains(.openHome))

        let runningSnapshot = OnboardingSnapshot(
            stepIndex: 1,
            steps: snapshot.steps,
            header: snapshot.header,
            keys: snapshot.keys,
            appearance: snapshot.appearance,
            configPreviewLines: [],
            nav: snapshot.nav,
            finish: OnboardingFinishResult(phase: 1, applyOutcome: 0, statusText: "Saving…")
        )
        baseState.update(snapshot: runningSnapshot)
        controller.sync(state: baseState, sendAction: nil)
        #expect(controller.orderedControls().isEmpty)
    }

    @Test("OnboardingTextField routes auto-focus through EditorFocusPolicy, handles Escape/Return, and preserves draft while editing")
    func textFieldFocusEscapeReturnAndStaleEcho() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let contentView = try #require(window.contentView)
        let editorView = NSView(frame: contentView.bounds)
        contentView.addSubview(editorView)
        let focusOwnerState = FocusOwnerState()
        let policy = EditorFocusPolicy(editorView: editorView, focusOwnerState: focusOwnerState)
        policy.attach(to: window)
        policy.focusOwnerDidChange(Wire.FocusOwner(responder: Wire.FocusOwner.Responder.editorView.rawValue, surface: 0, windowID: 0, generation: 0))

        var draft = "Input Mono"
        var submitted = 0
        var cancelled = 0
        var focusEvents: [Bool] = []
        let binding = Binding(get: { draft }, set: { draft = $0 })
        let field = OnboardingNSTextField(frame: NSRect(x: 10, y: 10, width: 200, height: 20))
        field.isEditable = true
        let coordinator = OnboardingTextField.Coordinator(
            text: binding,
            onFocusChange: { focusEvents.append($0) },
            onTextChange: nil,
            onSubmit: { submitted += 1 },
            onCancel: { cancelled += 1 }
        )
        field.delegate = coordinator
        field.focusCoordinator = coordinator
        contentView.addSubview(field)

        // Style guard avoids re-writing placeholder when unchanged.
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let textColor = NSColor.labelColor
        let placeholderColor = NSColor.secondaryLabelColor
        coordinator.applyStyleIfNeeded(
            to: field,
            placeholder: "Font name…",
            font: font,
            textColor: textColor,
            placeholderColor: placeholderColor,
            alignment: .left
        )
        let initialPlaceholder = field.placeholderAttributedString
        coordinator.applyStyleIfNeeded(
            to: field,
            placeholder: "Font name…",
            font: font,
            textColor: textColor,
            placeholderColor: placeholderColor,
            alignment: .left
        )
        #expect(field.placeholderAttributedString === initialPlaceholder)

        // Auto-focus flows through EditorFocusPolicy.
        coordinator.reconcileFocusPolicy(policy, field: field, wantsFocus: true)
        #expect(window.firstResponder === field || window.firstResponder === field.currentEditor())

        // Stale echo while editing must not overwrite the active field value.
        field.stringValue = "Typed Locally"
        coordinator.controlTextDidBeginEditing(Notification(name: NSControl.textDidBeginEditingNotification, object: field))
        coordinator.reconcileTextIfIdle(field: field, nextText: "Stale Echo")
        #expect(field.stringValue == "Typed Locally")
        #expect(focusEvents == [true])

        // Return commits and blurs.
        let editor = (field.currentEditor() as? NSTextView) ?? NSTextView()
        let handledReturn = coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
        #expect(handledReturn)
        #expect(submitted == 1)
        #expect(!coordinator.isEditing)
        // A SwiftUI re-render before the BEAM clears customFontFocused (still true) must not re-focus.
        coordinator.reconcileFocusPolicy(policy, field: field, wantsFocus: true)
        #expect(window.firstResponder !== field && window.firstResponder !== field.currentEditor())

        // Simulate BEAM clearing then re-requesting focus, then test Escape cancels and blurs.
        coordinator.reconcileFocusPolicy(policy, field: field, wantsFocus: false)
        coordinator.reconcileFocusPolicy(policy, field: field, wantsFocus: true)
        coordinator.controlTextDidBeginEditing(Notification(name: NSControl.textDidBeginEditingNotification, object: field))
        let handledEscape = coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
        #expect(handledEscape)
        #expect(cancelled == 1)
        #expect(!coordinator.isEditing)
        // A SwiftUI re-render before the BEAM clears customFontFocused (still true) must not re-focus.
        coordinator.reconcileFocusPolicy(policy, field: field, wantsFocus: true)
        #expect(window.firstResponder !== field && window.firstResponder !== field.currentEditor())

        // Unregistering an old instance does not disturb a replacement field.
        let replacement = OnboardingNSTextField(frame: NSRect(x: 10, y: 40, width: 200, height: 20))
        contentView.addSubview(replacement)
        policy.registerLocalTextField(replacement, wantsFocus: true)
        policy.unregisterLocalTextField(field)
        #expect(window.firstResponder === replacement || window.firstResponder === replacement.currentEditor())
        policy.unregisterLocalTextField(replacement)
        policy.detach()
    }

    @Test("OnboardingFontCard dropdown label does not append (Ligatures) for non-ligature fonts")
    func fontDropdownLabelOmitsLigaturesSuffix() throws {
        let menloState = OnboardingState()
        menloState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            fontFamily: "Menlo",
            fontLigatures: true
        ))
        let menlo = try #require(menloState.appearance)
        #expect(OnboardingFontCard.dropdownLabel(for: menlo) == "Menlo")

        let jbState = OnboardingState()
        jbState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            fontFamily: "JetBrains Mono",
            fontLigatures: true
        ))
        let jb = try #require(jbState.appearance)
        #expect(OnboardingFontCard.dropdownLabel(for: jb) == "JetBrains Mono")

        let customState = OnboardingState()
        customState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            customFontSelected: true,
            customFontText: "Input Mono"
        ))
        let custom = try #require(customState.appearance)
        #expect(OnboardingFontCard.dropdownLabel(for: custom) == "Custom font…")

        let emptyState = OnboardingState()
        emptyState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            fontFamily: ""
        ))
        let empty = try #require(emptyState.appearance)
        #expect(OnboardingFontCard.dropdownLabel(for: empty) == "monospace")
    }

    @Test("OnboardingTextField emits rapid edit and reversal before BEAM echo, then blurs cleanly")
    func rapidCustomFontEditAndReversalBeforeEcho() throws {
        var draft = "Menlo"
        var emitted: [String] = []
        var focusEvents: [Bool] = []
        let binding = Binding(get: { draft }, set: { draft = $0 })
        let field = OnboardingNSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        field.isEditable = true
        field.stringValue = "Menlo"
        let coordinator = OnboardingTextField.Coordinator(
            text: binding,
            onFocusChange: { focusEvents.append($0) },
            onTextChange: { emitted.append($0) },
            onSubmit: nil,
            onCancel: nil
        )
        coordinator.seedLastSentText("Menlo")
        field.delegate = coordinator
        coordinator.applyAccessibility(to: field, label: "Custom font family", identifier: "onboarding.customFont")
        #expect(field.accessibilityLabel() == "Custom font family")
        #expect(field.accessibilityIdentifier() == "onboarding.customFont")

        // User begins editing, types "x", then deletes "x" back to "Menlo" before BEAM echoes anything.
        coordinator.controlTextDidBeginEditing(Notification(name: NSControl.textDidBeginEditingNotification, object: field))
        field.stringValue = "Menlox"
        coordinator.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        // Note: simulate stale echo still at "Menlo" while user is editing.
        coordinator.reconcileTextIfIdle(field: field, nextText: "Menlo")
        field.stringValue = "Menlo"
        coordinator.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        // Repeating the identical value without a real edit does not spam a duplicate.
        coordinator.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        coordinator.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: field))

        #expect(emitted == ["Menlox", "Menlo"])
        #expect(focusEvents == [true, false])
        #expect(!coordinator.isEditing)
    }

    @Test("OnboardingCodeSampleCard scales glyphs and line height above 16pt inside a bounded scroller")
    func codeSampleScalesAboveSixteenPoints() {
        let small = OnboardingCodeSampleCard.sampleMetrics(fontSize: 13)
        #expect(small.glyphSize == 13)
        #expect(small.lineHeight == OnboardingMetrics.codeLineHeight)
        #expect(!small.usesBoundedScroller)

        let sixteen = OnboardingCodeSampleCard.sampleMetrics(fontSize: 16)
        #expect(sixteen.glyphSize == 16)
        #expect(sixteen.lineHeight == OnboardingMetrics.codeLineHeight)
        #expect(!sixteen.usesBoundedScroller)

        let twentyFour = OnboardingCodeSampleCard.sampleMetrics(fontSize: 24)
        #expect(twentyFour.glyphSize == 24)
        #expect(twentyFour.lineHeight > OnboardingMetrics.codeLineHeight)
        #expect(twentyFour.usesBoundedScroller)

        let fortyEight = OnboardingCodeSampleCard.sampleMetrics(fontSize: 48)
        #expect(fortyEight.glyphSize == 48)
        #expect(fortyEight.lineHeight > twentyFour.lineHeight)
        #expect(fortyEight.usesBoundedScroller)

        let seventyTwo = OnboardingCodeSampleCard.sampleMetrics(fontSize: 72)
        #expect(seventyTwo.glyphSize == 72)
        #expect(seventyTwo.lineHeight > seventyTwo.glyphSize)
        #expect(seventyTwo.usesBoundedScroller)

        // Renders cleanly across all sizes without layout failure.
        for size in [13, 24, 48, 72] {
            let state = OnboardingState()
            state.update(snapshot: PreviewFixtures.onboardingSnapshot(stepIndex: 1, fontSize: UInt8(size)))
            let view = host(OnboardingView(state: state, sendAction: nil), size: CGSize(width: 1160, height: 800))
            #expect(view.bounds.width == 1160)
        }
    }

    @Test("accessibleStatusSummary includes step count and all persistent warnings even when nothing overflows")
    func accessibleStatusSummaryIncludesPersistentWarnings() {
        let header = OnboardingHeader(
            headerSubtitle: "",
            configPathDisplay: "",
            saveError: "",
            statusLabel: "1 of 2"
        )
        let statusBar = StatusBarState()
        statusBar.modelineLeftSegments = [
            Wire.StatusBarSegment(id: 0, kind: "mode", text: "NORMAL", fgColor: 0, bgColor: 0, attrs: 0, command: "", drop: 0, compact: nil, state: nil, key: "", label: "Normal mode", icon: "", detail: ""),
            Wire.StatusBarSegment(id: 1, kind: "needs_you", text: "1 needs you", fgColor: 0, bgColor: 0, attrs: 0, command: "", drop: 0, compact: "1", state: .needsYou, key: "", label: "1 agent needs you", icon: "", detail: ""),
            Wire.StatusBarSegment(id: 2, kind: "filename", text: "Welcome", fgColor: 0, bgColor: 0, attrs: 0, command: "", drop: 0, compact: nil, state: nil, key: "", label: "Welcome", icon: "", detail: ""),
            Wire.StatusBarSegment(id: 3, kind: "problem", text: "config: defaults", fgColor: 0, bgColor: 0, attrs: 0, command: "", drop: 0, compact: nil, state: nil, key: "", label: "Syntax error", icon: "problem", detail: ""),
            Wire.StatusBarSegment(id: 4, kind: "problem", text: "Parser failed", fgColor: 0, bgColor: 0, attrs: 0, command: "", drop: 0, compact: nil, state: nil, key: "", label: "Parser failed", icon: "problem", detail: ""),
            Wire.StatusBarSegment(id: 5, kind: "mcp", text: "MCP control", fgColor: 0, bgColor: 0, attrs: 0, command: "", drop: 0, compact: nil, state: nil, key: "", label: "External tool active", icon: "mcp", detail: "")
        ]
        statusBar.modelineRightSegments = [
            Wire.StatusBarSegment(id: 6, kind: "position", text: "1 of 2", fgColor: 0, bgColor: 0, attrs: 0, command: "", drop: 0, compact: nil, state: nil, key: "", label: "Step 1 of 2", icon: "", detail: "")
        ]

        let summary = OnboardingView.accessibleStatusSummary(header: header, statusBarState: statusBar)
        #expect(summary.contains("Step 1 of 2"))
        #expect(summary.contains("1 needs you"))
        #expect(summary.contains("config: defaults"))
        #expect(summary.contains("Parser failed"))
        #expect(summary.contains("MCP control"))
        #expect(!summary.contains("NORMAL"))
        #expect(!summary.contains("Welcome"))

        let quiet = OnboardingView.accessibleStatusSummary(header: header, statusBarState: nil)
        #expect(quiet == "Step 1 of 2")
    }

    @Test("EditorFocusPolicy keeps active local field lease, supports explicit refocus, and consumes j/k on non-cycling Appearance controls")
    func localLeaseRefocusAndArrowConsumption() throws {
        // 1. Passing wantsFocus: false for an unrelated field must not clobber the active local field lease.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let contentView = try #require(window.contentView)
        let editorView = NSView(frame: contentView.bounds)
        let customField = OnboardingNSTextField(frame: NSRect(x: 10, y: 10, width: 200, height: 20))
        let sizeField = OnboardingNSTextField(frame: NSRect(x: 10, y: 40, width: 80, height: 20))
        contentView.addSubview(editorView)
        contentView.addSubview(customField)
        contentView.addSubview(sizeField)
        let policy = EditorFocusPolicy(editorView: editorView, focusOwnerState: FocusOwnerState())
        policy.attach(to: window)
        policy.focusOwnerDidChange(Wire.FocusOwner(responder: Wire.FocusOwner.Responder.editorView.rawValue, surface: 0, windowID: 0, generation: 0))

        policy.registerLocalTextField(customField, wantsFocus: true)
        policy.registerLocalTextField(sizeField, wantsFocus: false)
        #expect(window.firstResponder === customField || window.firstResponder === customField.currentEditor())

        // 2. focusRequestID allows explicit refocus before BEAM echoes false, without re-focusing on plain re-renders.
        var draft = "Menlo"
        let coordinator = OnboardingTextField.Coordinator(
            text: Binding(get: { draft }, set: { draft = $0 }),
            onFocusChange: nil, onTextChange: nil, onSubmit: nil, onCancel: nil
        )
        coordinator.reconcileFocusPolicy(policy, field: customField, wantsFocus: true, focusRequestID: 1)
        try #require(window.makeFirstResponder(editorView))
        // Same focusRequestID: does not steal focus back.
        coordinator.reconcileFocusPolicy(policy, field: customField, wantsFocus: true, focusRequestID: 1)
        #expect(window.firstResponder === editorView)
        // Incremented focusRequestID: immediately refocuses even while wantsFocus stayed true.
        coordinator.reconcileFocusPolicy(policy, field: customField, wantsFocus: true, focusRequestID: 2)
        #expect(window.firstResponder === customField || window.firstResponder === customField.currentEditor())
        policy.detach()

        // 3. j/k/Up/Down on non-cycling Appearance controls are consumed without emitting setTheme.
        let state = OnboardingState()
        state.update(snapshot: PreviewFixtures.onboardingSnapshot(stepIndex: 1, theme: "catppuccin_frappe"))
        var actions: [OnboardingView.Action] = []
        let controller = OnboardingKeyboardController()
        controller.sync(state: state, sendAction: { actions.append($0) })
        let downEvent = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, characters: "j", charactersIgnoringModifiers: "j", isARepeat: false, keyCode: 38
        ))
        for control: OnboardingKeyboardController.Control in [.ligatures, .copyConfigPreview, .back, .next, .step("appearance"), .skip] {
            controller.focusedControl = control
            #expect(controller.handleKeyDown(downEvent))
        }
        #expect(actions.isEmpty)

        // 4. Cycling font onto Custom font… uses the shared selectCustomFont() autofocus path.
        controller.focusedControl = .fontPicker
        let lastFontIndex = (state.appearance?.fontOptions.count ?? 0) - 1
        if let lastFont = state.appearance?.fontOptions.last, lastFontIndex >= 0 {
            let beforeRequestID = controller.customFontFocusRequestID
            state.update(snapshot: PreviewFixtures.onboardingSnapshot(stepIndex: 1, fontFamily: lastFont.name))
            controller.sync(state: state, sendAction: { actions.append($0) })
            #expect(controller.handleKeyDown(downEvent))
            #expect(actions.contains(.setFontFamily("")))
            #expect(actions.contains(.customFontFocus(true)))
            #expect(controller.focusedControl == .customFontField)
            #expect(controller.customFontFocusRequestID == beforeRequestID + 1)
        }

        // 5. OnboardingCodeSampleCard renders with working StateMark under normal and reduced motion.
        let sampleState = OnboardingState()
        sampleState.update(snapshot: PreviewFixtures.onboardingSnapshot(stepIndex: 1))
        let appearance = try #require(sampleState.appearance)
        let normalHost = NSHostingView(rootView: OnboardingCodeSampleCard(appearance: appearance).environment(\.themeColors, ThemeColors()))
        normalHost.frame = NSRect(x: 0, y: 0, width: 480, height: 320)
        normalHost.layoutSubtreeIfNeeded()
        #expect(normalHost.bounds.width == 480)
        let reducedHost = NSHostingView(
            rootView: OnboardingCodeSampleCard(appearance: appearance)
                .environment(\.themeColors, ThemeColors())
                .environment(\.motionPaused, true)
        )
        reducedHost.frame = NSRect(x: 0, y: 0, width: 480, height: 320)
        reducedHost.layoutSubtreeIfNeeded()
        #expect(reducedHost.bounds.width == 480)
    }

    @Test("OnboardingFontCard excludes uninstalled font options from selection")
    func excludesUninstalledFonts() throws {
        let state = OnboardingState()
        state.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            fontFamily: "Menlo",
            fontOptions: [
                OnboardingFontOption(name: "JetBrains Mono", bundled: true, installed: false, selected: false),
                OnboardingFontOption(name: "Menlo", bundled: false, installed: true, selected: true),
            ]
        ))
        let appearance = try #require(state.appearance)
        let selectable = OnboardingFontCard.selectableFontOptions(for: appearance)
        #expect(selectable.map(\.name) == ["Menlo"])
    }

    @Test("Reopening Setup with missing JetBrains Mono shows Custom font fallback")
    func reopenedMissingFontShowsCustomFallback() throws {
        let state = OnboardingState()
        state.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            fontFamily: "JetBrains Mono",
            customFontSelected: true,
            customFontText: "JetBrains Mono",
            customFontStatus: 2,
            customFontStatusText: "Font not found on this machine; previewing fallback",
            fontOptions: [
                OnboardingFontOption(name: "Menlo", bundled: false, installed: true, selected: false),
            ]
        ))
        let appearance = try #require(state.appearance)
        #expect(OnboardingFontCard.dropdownLabel(for: appearance) == "Custom font…")
        #expect(OnboardingFontCard.selectableFontOptions(for: appearance).map(\.name) == ["Menlo"])
    }

    @Test("OnboardingView.formattedPaletteTitle uppercases heading without altering shortcut case")
    func paletteTitlePreservesShortcutCase() {
        #expect(OnboardingView.formattedPaletteTitle("Command palette") == "COMMAND PALETTE")
        #expect(OnboardingView.formattedPaletteTitle("Command palette (x)") == "COMMAND PALETTE (x)")
        #expect(OnboardingView.formattedPaletteTitle("Command palette (⇧⌘P)") == "COMMAND PALETTE (⇧⌘P)")
        #expect(OnboardingView.formattedPaletteTitle("Docked which-key (C-S-k)") == "DOCKED WHICH-KEY (C-S-k)")
    }
}
