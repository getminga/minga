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

    @Test("OnboardingKeyboardController omits copyConfigPreview on Step 2 when only boilerplate line exists")
    func stepTwoOmitsCopyConfigPreviewForSingleLine() {
        let singleLine = OnboardingConfigPreviewLine(
            lineNumber: 1,
            isActiveStep: false,
            twistKind: 0,
            tokens: [OnboardingToken(text: "use Minga.Config", tone: 0)]
        )
        let secondLine = OnboardingConfigPreviewLine(
            lineNumber: 2,
            isActiveStep: true,
            twistKind: 1,
            tokens: [OnboardingToken(text: "set :theme, :astrodark", tone: 0)]
        )
        let base = PreviewFixtures.onboardingSnapshot(stepIndex: 1)
        let state = OnboardingState()
        state.update(snapshot: OnboardingSnapshot(
            stepIndex: base.stepIndex,
            steps: base.steps,
            header: base.header,
            keys: base.keys,
            appearance: base.appearance,
            configPreviewLines: [singleLine],
            nav: base.nav,
            ai: base.ai,
            finish: base.finish,
            integrations: base.integrations
        ))
        let controller = OnboardingKeyboardController()
        controller.sync(state: state, sendAction: nil)
        #expect(!controller.orderedControls().contains(.copyConfigPreview))

        state.update(snapshot: OnboardingSnapshot(
            stepIndex: base.stepIndex,
            steps: base.steps,
            header: base.header,
            keys: base.keys,
            appearance: base.appearance,
            configPreviewLines: [singleLine, secondLine],
            nav: base.nav,
            ai: base.ai,
            finish: base.finish,
            integrations: base.integrations
        ))
        #expect(controller.orderedControls().contains(.copyConfigPreview))
    }

    @Test("OnboardingView renders Step 3 AI and models across themes, widths, OAuth states, Apple states, and gateway states")
    func stepThreeVariants() {
        let themes = ["catppuccin_frappe", "catppuccin_latte", "astrodark"]
        for theme in themes {
            let state = OnboardingState()
            state.update(snapshot: PreviewFixtures.onboardingAiSnapshot(theme: theme))
            let wide = host(OnboardingView(state: state, sendAction: nil), size: CGSize(width: 1160, height: 860))
            #expect(wide.bounds.width == 1160)
            let narrow = host(OnboardingView(state: state, sendAction: nil), size: CGSize(width: 480, height: 860))
            #expect(narrow.bounds.width == 480)
        }

        // OAuth waiting (normal + Reduce Motion), signed in, failed
        let waitingState = OnboardingState()
        waitingState.update(snapshot: PreviewFixtures.onboardingAiSnapshot(
            oauth: OnboardingOAuthState(status: 1, error: "", statusLabel: "Waiting for browser…", actionLabel: "Cancel")
        ))
        let waitingReduced = NSHostingView(
            rootView: OnboardingView(state: waitingState, sendAction: nil)
                .environment(\.themeColors, ThemeColors())
                .environment(\.motionPaused, true)
        )
        waitingReduced.frame = NSRect(origin: .zero, size: CGSize(width: 1160, height: 860))
        waitingReduced.layoutSubtreeIfNeeded()
        #expect(waitingReduced.bounds.width == 1160)

        let oauthFailedState = OnboardingState()
        oauthFailedState.update(snapshot: PreviewFixtures.onboardingAiSnapshot(
            appleIntelligence: OnboardingAppleIntelligence(
                visible: true,
                status: 2,
                reason: "Disabled in System Settings",
                selected: false,
                canToggle: false,
                sourceLabel: "",
                label: "Use Apple Intelligence as default"
            ),
            oauth: OnboardingOAuthState(
                status: 3,
                error: "Could not open browser. Retry sign-in to try again.",
                statusLabel: "Sign-in failed",
                actionLabel: "Retry sign-in"
            ),
            gateway: OnboardingGateway(
                expanded: true,
                hasExisting: true,
                existingGuidance: "Edit or remove existing gateways in config.exs. Rotate tokens or reconnect in /model.",
                name: "work",
                baseURL: "http://insecure.internal/v1",
                hasToken: true,
                verifyStatus: 3,
                verifyError: "Model gateways require https:// so bearer tokens never traverse plain HTTP.",
                validationError: "",
                discoveredModels: [
                    OnboardingGatewayModel(id: "claude-sonnet-4", selected: true, tools: true, contextWindow: 200_000, maxOutput: 16_384),
                ],
                manualModels: [
                    OnboardingGatewayModel(id: "acme-coder-32b", selected: true, tools: true, contextWindow: 131_072, maxOutput: 16_384),
                ],
                canVerify: true,
                hasDraft: true
            )
        ))
        let failedView = host(OnboardingView(state: oauthFailedState, sendAction: nil), size: CGSize(width: 1160, height: 960))
        #expect(failedView.bounds.width == 1160)

        // Gateway verifying state
        let verifyingState = OnboardingState()
        verifyingState.update(snapshot: PreviewFixtures.onboardingAiSnapshot(
            gateway: OnboardingGateway(
                expanded: true,
                name: "work",
                baseURL: "https://llm-proxy.company.internal/v1",
                hasToken: true,
                verifyStatus: 1,
                canVerify: false,
                hasDraft: true
            )
        ))
        let verifyingView = host(OnboardingView(state: verifyingState, sendAction: nil), size: CGSize(width: 1160, height: 900))
        #expect(verifyingView.bounds.width == 1160)
    }

    @Test("FrontendActionComposition maps every Step 3 OnboardingView.Action to its OutboundAction")
    func stepThreeActionComposition() {
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.toggleAiPlugin(pluginID: "claude_bridge", selected: true)) == .onboardingToggleAiPlugin(pluginID: "claude_bridge", selected: true))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.setAppleIntelligence(true)) == .onboardingSetAppleIntelligence(selected: true))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.oauthStart) == .onboardingOAuthStart)
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.oauthCancel) == .onboardingOAuthCancel)
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.oauthSignOut) == .onboardingOAuthSignOut)
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.apiKeySave(providerID: "anthropic", apiKey: "secret")) == .onboardingApiKeySave(providerID: "anthropic", apiKey: "secret"))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.apiKeyDelete(providerID: "anthropic")) == .onboardingApiKeyDelete(providerID: "anthropic"))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.gatewayToggle(expanded: true)) == .onboardingGatewayToggle(expanded: true))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.gatewayUpdate(.setName("acme"))) == .onboardingGatewayUpdate(.setName("acme")))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.gatewayUpdate(.setBaseURL("https://acme.internal/v1"))) == .onboardingGatewayUpdate(.setBaseURL("https://acme.internal/v1")))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.gatewayUpdate(.setToken("tok"))) == .onboardingGatewayUpdate(.setToken("tok")))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.gatewayUpdate(.toggleModel(modelID: "m1", selected: true))) == .onboardingGatewayUpdate(.toggleModel(modelID: "m1", selected: true)))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.gatewayUpdate(.upsertManualModel(modelID: "m2", tools: true, contextWindow: 131_072, maxOutput: 16_384))) == .onboardingGatewayUpdate(.upsertManualModel(modelID: "m2", tools: true, contextWindow: 131_072, maxOutput: 16_384)))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.gatewayUpdate(.removeManualModel(modelID: "m2"))) == .onboardingGatewayUpdate(.removeManualModel(modelID: "m2")))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.gatewayVerify) == .onboardingGatewayVerify)
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.gatewayDiscardDraft) == .onboardingGatewayDiscardDraft)
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.aiInputFocus(true)) == .onboardingAiInputFocus(focused: true))
    }

    @Test("OnboardingKeyboardController traverses Step 3 controls with Tab and Shift+Tab and activates with Space and Return")
    func stepThreeKeyboardTraversalAndActivation() throws {
        let state = OnboardingState()
        state.update(snapshot: PreviewFixtures.onboardingAiSnapshot(
            oauth: OnboardingOAuthState(status: 3, error: "Launch failed", statusLabel: "Sign-in failed", actionLabel: "Retry sign-in"),
            gateway: OnboardingGateway(
                expanded: true,
                hasExisting: false,
                name: "work",
                baseURL: "https://llm.company.internal/v1",
                hasToken: true,
                verifyStatus: 0,
                discoveredModels: [
                    OnboardingGatewayModel(id: "m1", selected: false, tools: true, contextWindow: 128_000, maxOutput: 8_192),
                ],
                manualModels: [
                    OnboardingGatewayModel(id: "m2", selected: true, tools: false, contextWindow: 64_000, maxOutput: 4_096),
                ],
                canVerify: true,
                hasDraft: true
            )
        ))
        var actions: [OnboardingView.Action] = []
        let controller = OnboardingKeyboardController()
        controller.sync(state: state, sendAction: { actions.append($0) })
        controller.syncAiDraftPresence(hasApiKeyDraft: true, hasGatewayTokenDraft: true)

        let controls = controller.orderedControls()
        #expect(controls.contains(.aiPlugin("claude_bridge")))
        #expect(controls.contains(.aiPlugin("minga_antigravity")))
        #expect(controls.contains(.appleIntelligence))
        #expect(controls.contains(.oauthAction))
        // Saved key collapses the add-key form behind .apiKeyAddToggle until toggled open.
        #expect(controls.contains(.apiKeyAddToggle))
        #expect(!controls.contains(.apiKeyProvider("anthropic")))
        #expect(!controls.contains(.apiKeyField))
        #expect(!controls.contains(.apiKeySave))
        #expect(controls.contains(.apiKeyDelete("anthropic")))

        let spaceEvent = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49
        ))
        controller.focusedControl = .apiKeyAddToggle
        #expect(controller.handleKeyDown(spaceEvent))
        #expect(controller.showAddApiKeyForm)
        controller.focusedControl = .apiKeySave
        // Closing the form moves focus back to .apiKeyAddToggle so Return cannot trigger the hidden Save key.
        #expect(controller.toggleAddApiKeyForm())
        #expect(!controller.showAddApiKeyForm)
        #expect(controller.focusedControl == .apiKeyAddToggle)
        let hideReturnEvent = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))
        #expect(controller.handleKeyDown(hideReturnEvent))
        #expect(controller.pendingAiActivation == nil)
        #expect(controller.showAddApiKeyForm)
        controller.focusedControl = nil
        let expandedControls = controller.orderedControls()
        #expect(expandedControls.contains(.apiKeyProvider("anthropic")))
        #expect(expandedControls.contains(.apiKeyField))
        #expect(expandedControls.contains(.apiKeySave))
        #expect(expandedControls.contains(.gatewayToggle))
        #expect(expandedControls.contains(.gatewayName))
        #expect(expandedControls.contains(.gatewayBaseURL))
        #expect(expandedControls.contains(.gatewayToken))
        #expect(expandedControls.contains(.gatewayDiscard))
        #expect(expandedControls.contains(.gatewayVerify))
        #expect(expandedControls.contains(.gatewayModel("m1")))
        #expect(expandedControls.contains(.gatewayManualRemove("m2")))
        #expect(expandedControls.contains(.gatewayManualID))
        #expect(expandedControls.contains(.gatewayManualContext))
        #expect(expandedControls.contains(.gatewayManualMaxOutput))
        #expect(expandedControls.contains(.gatewayManualTools))
        #expect(expandedControls.contains(.gatewayManualAdd))
        #expect(expandedControls.contains(.copyConfigPreview))

        let tabEvent = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48
        ))
        let shiftTabEvent = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.shift], timestamp: 0, windowNumber: 0,
            context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48
        ))
        let returnEvent = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))

        // Tab forward visits first control, Shift+Tab wraps back to last control.
        #expect(controller.handleKeyDown(tabEvent))
        #expect(controller.focusedControl == controls.first)
        #expect(controller.handleKeyDown(shiftTabEvent))
        #expect(controller.focusedControl == controls.last)

        // Return on failed OAuth Retry sign-in triggers a fresh oauthStart attempt.
        controller.focusedControl = .oauthAction
        #expect(controller.handleKeyDown(returnEvent))
        #expect(actions == [.oauthStart])

        // Space on Apple Intelligence toggles default preference on and back off.
        actions.removeAll()
        controller.focusedControl = .appleIntelligence
        #expect(controller.handleKeyDown(spaceEvent))
        #expect(actions == [.setAppleIntelligence(true)])

        state.update(snapshot: PreviewFixtures.onboardingAiSnapshot(
            appleIntelligence: OnboardingAppleIntelligence(
                visible: true,
                status: 1,
                reason: "",
                selected: true,
                canToggle: true,
                sourceLabel: "",
                label: "Use Apple Intelligence as default"
            )
        ))
        controller.sync(state: state, sendAction: { actions.append($0) })
        actions.removeAll()
        controller.focusedControl = .appleIntelligence
        #expect(controller.handleKeyDown(spaceEvent))
        #expect(actions == [.setAppleIntelligence(false)])

        // Space/Return on Copy sends copyConfigPreview and triggers Copied ✓ feedback signal.
        actions.removeAll()
        let beforeCopyTrigger = controller.copyConfigTriggerID
        controller.focusedControl = .copyConfigPreview
        #expect(controller.handleKeyDown(spaceEvent))
        #expect(actions == [.copyConfigPreview])
        #expect(controller.copyConfigTriggerID == beforeCopyTrigger + 1)

        actions.removeAll()
        #expect(controller.handleKeyDown(returnEvent))
        #expect(actions == [.copyConfigPreview])
        #expect(controller.copyConfigTriggerID == beforeCopyTrigger + 2)

        // Advancing onto a Step 3 text field emits aiInputFocus(true) and Return is not hijacked.
        actions.removeAll()
        controller.focusedControl = .apiKeyProvider("google")
        #expect(controller.handleKeyDown(tabEvent))
        #expect(controller.focusedControl == .apiKeyField)
        #expect(actions == [.aiInputFocus(true)])
        #expect(!controller.handleKeyDown(returnEvent))
    }

    @Test("OnboardingSecureTextField isolates editing focus through EditorFocusPolicy and emits submit/cancel/tab")
    func secureTextFieldFocusIsolation() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let contentView = try #require(window.contentView)
        let editorView = NSView(frame: contentView.bounds)
        contentView.addSubview(editorView)
        let policy = EditorFocusPolicy(editorView: editorView, focusOwnerState: FocusOwnerState())
        policy.attach(to: window)
        policy.focusOwnerDidChange(Wire.FocusOwner(responder: Wire.FocusOwner.Responder.editorView.rawValue, surface: 0, windowID: 0, generation: 0))

        var draft = "sk-test"
        var focusEvents: [Bool] = []
        var tabEvents: [Bool] = []
        var submits = 0
        var cancels = 0
        let field = OnboardingNSSecureTextField(frame: NSRect(x: 10, y: 10, width: 200, height: 20))
        field.isEditable = true
        let coordinator = OnboardingTextField.Coordinator(
            text: Binding(get: { draft }, set: { draft = $0 }),
            onFocusChange: { focusEvents.append($0) },
            onTextChange: nil,
            onSubmit: { submits += 1 },
            onCancel: { cancels += 1 },
            onTab: { tabEvents.append($0) }
        )
        field.delegate = coordinator
        field.focusCoordinator = coordinator
        contentView.addSubview(field)

        coordinator.reconcileFocusPolicy(policy, field: field, wantsFocus: true, focusRequestID: 1)
        #expect(window.firstResponder === field || window.firstResponder === field.currentEditor())

        coordinator.controlTextDidBeginEditing(Notification(name: NSControl.textDidBeginEditingNotification, object: field))
        let editor = (field.currentEditor() as? NSTextView) ?? NSTextView()
        #expect(coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertTab(_:))))
        #expect(tabEvents == [false])

        coordinator.controlTextDidBeginEditing(Notification(name: NSControl.textDidBeginEditingNotification, object: field))
        #expect(coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        #expect(submits == 1)

        coordinator.controlTextDidBeginEditing(Notification(name: NSControl.textDidBeginEditingNotification, object: field))
        #expect(coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        #expect(cancels == 1)
        #expect(focusEvents == [true, true, true])
        policy.detach()
    }

    @Test("Gateway bearer token is write-only on Verify /models and never sent on typing, submit, or tab-out")
    func gatewayBearerTokenWriteOnlyOnVerify() {
        // First verify with local token sends [setToken, gatewayVerify].
        let firstActions = OnboardingAiStepView.verifyGatewayActions(
            localToken: "  secret-tok-1  ",
            hasStagedToken: false,
            canVerify: true,
            verifyStatus: 0
        )
        #expect(firstActions == [
            .gatewayUpdate(.setToken("secret-tok-1")),
            .gatewayVerify,
        ])

        // Retry verify after local field was cleared (BEAM holds staged token) sends [gatewayVerify] alone.
        let retryActions = OnboardingAiStepView.verifyGatewayActions(
            localToken: "",
            hasStagedToken: true,
            canVerify: true,
            verifyStatus: 3
        )
        #expect(retryActions == [.gatewayVerify])

        // Empty token with nothing staged sends nothing.
        #expect(OnboardingAiStepView.verifyGatewayActions(
            localToken: "   ",
            hasStagedToken: false,
            canVerify: true,
            verifyStatus: 0
        ).isEmpty)

        // In-flight verifying suppresses duplicate requests.
        #expect(OnboardingAiStepView.verifyGatewayActions(
            localToken: "secret",
            hasStagedToken: true,
            canVerify: true,
            verifyStatus: 1
        ).isEmpty)

        // Typing/tabbing/submitting the OnboardingSecureTextField used for gatewayToken emits zero setToken actions.
        var actions: [OnboardingView.Action] = []
        let field = OnboardingNSSecureTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        field.isEditable = true
        var draft = ""
        let coordinator = OnboardingTextField.Coordinator(
            text: Binding(get: { draft }, set: { draft = $0 }),
            onFocusChange: { actions.append(.aiInputFocus($0)) },
            onTextChange: nil,
            onSubmit: { actions.append(.aiInputFocus(false)) },
            onCancel: { actions.append(.aiInputFocus(false)) },
            onTab: { _ in actions.append(.aiInputFocus(false)) }
        )
        field.delegate = coordinator
        coordinator.controlTextDidBeginEditing(Notification(name: NSControl.textDidBeginEditingNotification, object: field))
        field.stringValue = "secret-tok-1"
        coordinator.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        let editor = (field.currentEditor() as? NSTextView) ?? NSTextView()
        _ = coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
        coordinator.controlTextDidBeginEditing(Notification(name: NSControl.textDidBeginEditingNotification, object: field))
        _ = coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertTab(_:)))
        #expect(!actions.contains(where: {
            if case .gatewayUpdate(.setToken) = $0 { return true }
            return false
        }))
        #expect(draft == "secret-tok-1")
    }

    @Test("Editing gateway URL clears unsent bearer token draft and blocks sending old token")
    func gatewayURLChangeClearsLocalBearerToken() {
        var tokenDraft = "secret-for-old-endpoint"
        // Same URL (with whitespace) preserves the draft token.
        OnboardingAiStepView.clearTokenOnURLChange(
            previousURL: "https://old.example/v1",
            newURL: " https://old.example/v1 ",
            tokenDraft: &tokenDraft
        )
        #expect(tokenDraft == "secret-for-old-endpoint")

        // Changing to a new URL wipes the unsent token draft so Verify cannot send it there.
        OnboardingAiStepView.clearTokenOnURLChange(
            previousURL: "https://old.example/v1",
            newURL: "https://new.example/v1",
            tokenDraft: &tokenDraft
        )
        #expect(tokenDraft.isEmpty)
        #expect(OnboardingAiStepView.verifyGatewayActions(
            localToken: tokenDraft,
            hasStagedToken: false,
            canVerify: true,
            verifyStatus: 0
        ).isEmpty)
    }

    @Test("Return and Tab on gateway name and URL fields emit zero gatewayUpdate actions")
    func gatewayNameAndURLSubmitTabDoNotInvalidateVerification() {
        for initial in ["work", "https://llm.example/v1"] {
            var actions: [OnboardingView.Action] = []
            var draft = initial
            let field = OnboardingNSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
            field.isEditable = true
            field.stringValue = initial
            let coordinator = OnboardingTextField.Coordinator(
                text: Binding(get: { draft }, set: { draft = $0 }),
                onFocusChange: { actions.append(.aiInputFocus($0)) },
                onTextChange: { _ in actions.append(.gatewayUpdate(.setName("unexpected"))) },
                onSubmit: { actions.append(.aiInputFocus(false)) },
                onCancel: { actions.append(.aiInputFocus(false)) },
                onTab: { _ in actions.append(.aiInputFocus(false)) }
            )
            coordinator.seedLastSentText(initial)
            field.delegate = coordinator
            coordinator.controlTextDidBeginEditing(Notification(name: NSControl.textDidBeginEditingNotification, object: field))
            let editor = (field.currentEditor() as? NSTextView) ?? NSTextView()
            _ = coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
            coordinator.controlTextDidBeginEditing(Notification(name: NSControl.textDidBeginEditingNotification, object: field))
            _ = coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertTab(_:)))
            #expect(!actions.contains(where: {
                if case .gatewayUpdate = $0 { return true }
                return false
            }))
        }
    }

    @Test("ChatGPT OAuth displays failed sign-out error while keeping Sign out available")
    func oauthSignedInShowsSignOutError() {
        let signOutError = "Could not sign out of ChatGPT. Please try again."
        let signedInWithError = OnboardingOAuthState(
            status: 2,
            error: signOutError,
            statusLabel: "Signed in",
            actionLabel: "Sign out"
        )
        #expect(OnboardingAiStepView.visibleOAuthError(for: signedInWithError) == signOutError)

        let state = OnboardingState()
        state.update(snapshot: PreviewFixtures.onboardingAiSnapshot(oauth: signedInWithError))
        let view = host(OnboardingView(state: state, sendAction: nil), size: CGSize(width: 1160, height: 860))
        #expect(view.bounds.width == 1160)

        var actions: [OnboardingView.Action] = []
        let controller = OnboardingKeyboardController()
        controller.sync(state: state, sendAction: { actions.append($0) })
        controller.focusedControl = .oauthAction
        let spaceEvent = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49
        )
        if let spaceEvent {
            #expect(controller.handleKeyDown(spaceEvent))
        }
        #expect(actions == [.oauthSignOut])

        let signedInClean = OnboardingOAuthState(
            status: 2,
            error: "",
            statusLabel: "Signed in",
            actionLabel: "Sign out"
        )
        #expect(OnboardingAiStepView.visibleOAuthError(for: signedInClean) == nil)
        #expect(OnboardingAiStepView.visibleOAuthError(for: OnboardingOAuthState(status: 3, error: "", statusLabel: "Sign-in failed", actionLabel: "Retry sign-in")) != nil)
    }

    @Test("Finish handles restart-pending and failed save states on the 3-step macOS shell")
    func threeStepFinishStates() {
        let restartPending = OnboardingState()
        restartPending.update(snapshot: PreviewFixtures.onboardingAiSnapshot(
            finish: OnboardingFinishResult(
                phase: 2,
                applyOutcome: 4,
                statusText: "Saved for next launch",
                recoveryText: "Restart Minga to activate newly added plugins.",
                restartSummary: "Restart required for Claude Code",
                canRetry: false,
                canOpenHome: true,
                canContinueToHome: false
            )
        ))
        let pendingView = host(OnboardingView(state: restartPending, sendAction: nil), size: CGSize(width: 1160, height: 860))
        #expect(pendingView.bounds.width == 1160)
        let pendingController = OnboardingKeyboardController()
        pendingController.sync(state: restartPending, sendAction: nil)
        #expect(pendingController.orderedControls().contains(.openHome))
        #expect(!pendingController.orderedControls().contains(.retryFailed))

        let failedSave = OnboardingState()
        failedSave.update(snapshot: PreviewFixtures.onboardingAiSnapshot(
            finish: OnboardingFinishResult(
                phase: 3,
                applyOutcome: 0,
                statusText: "Could not save config.exs",
                recoveryText: "Permission denied writing config.exs",
                restartSummary: "",
                canRetry: true,
                canOpenHome: false,
                canContinueToHome: false
            )
        ))
        let failedView = host(OnboardingView(state: failedSave, sendAction: nil), size: CGSize(width: 1160, height: 860))
        #expect(failedView.bounds.width == 1160)
        let failedController = OnboardingKeyboardController()
        failedController.sync(state: failedSave, sendAction: nil)
        #expect(failedController.orderedControls().contains(.retryFailed))
        #expect(!failedController.orderedControls().contains(.openHome))
    }

    @Test("OnboardingView renders Step 4 Integrations across themes, widths, 0-detected rows, and SSH chips")
    func stepFourVariantsAndNarrow() {
        let themes = ["catppuccin_frappe", "catppuccin_latte", "astrodark"]
        for theme in themes {
            for width: CGFloat in [1440, 1160, 480] {
                let state = OnboardingState()
                state.update(snapshot: PreviewFixtures.onboardingIntegrationsSnapshot(
                    theme: theme,
                    mcpMode: 1,
                    remoteDraft: "not a valid host!!",
                    canAddRemote: false,
                    remoteError: "Enter a valid SSH target like user@devbox or user@host.tailnet."
                ))
                let view = host(OnboardingView(state: state, sendAction: nil), size: CGSize(width: width, height: 820))
                #expect(view.bounds.width == width)
            }
        }

        // Detected harnesses + distinct port-aware SSH chips
        let detectedState = OnboardingState()
        detectedState.update(snapshot: PreviewFixtures.onboardingIntegrationsSnapshot(
            mcpMode: 2,
            harnesses: [
                OnboardingMcpHarness(id: "claude", label: "Claude Code", detected: true, selectable: true, selected: true),
                OnboardingMcpHarness(id: "antigravity", label: "Antigravity", detected: false, selectable: true, selected: false),
                OnboardingMcpHarness(id: "codex", label: "Codex", detected: false, selectable: false, selected: false, installHint: "Install the Codex CLI (codex on PATH) to enable automatic MCP setup."),
                OnboardingMcpHarness(id: "cursor", label: "Cursor", detected: true, selectable: true, selected: true),
            ],
            remoteHosts: [
                OnboardingRemoteHost(id: "dev@box", display: "dev@box", host: "box", user: "dev", hasPort: false, port: 0),
                OnboardingRemoteHost(id: "dev@box:22", display: "dev@box:22", host: "box", user: "dev", hasPort: true, port: 22),
                OnboardingRemoteHost(id: "dev@box:2222", display: "dev@box:2222", host: "box", user: "dev", hasPort: true, port: 2222),
            ],
            remoteDraft: "ops@build.tailnet",
            canAddRemote: true
        ))
        let detectedView = host(OnboardingView(state: detectedState, sendAction: nil), size: CGSize(width: 1160, height: 820))
        #expect(detectedView.bounds.width == 1160)
    }

    @Test("FrontendActionComposition maps every Step 4 OnboardingView.Action to surface 194")
    func stepFourActionComposition() {
        let surface: Wire.SurfaceID = .singleton(.onboarding)
        let offer = Wire.SurfaceID.singletonOffer
        #expect(FrontendActionComposition.outbound(.setMcpServer(0)) == .surfaceAction(surface: surface, offer: offer, actionID: "set_mcp_server", rowID: 0))
        #expect(FrontendActionComposition.outbound(.setMcpServer(2)) == .surfaceAction(surface: surface, offer: offer, actionID: "set_mcp_server", rowID: 2))
        #expect(FrontendActionComposition.outbound(.toggleMcpHarness(harnessID: "cursor")) == .surfaceActionPayload(surface: surface, offer: offer, actionID: "toggle_mcp_harness", rowID: 0, auxID: 0, payload: "cursor"))
        #expect(FrontendActionComposition.outbound(.remoteHostFocus(true)) == .surfaceAction(surface: surface, offer: offer, actionID: "remote_host_focus", rowID: 1))
        #expect(FrontendActionComposition.outbound(.remoteHostFocus(false)) == .surfaceAction(surface: surface, offer: offer, actionID: "remote_host_focus", rowID: 0))
        #expect(FrontendActionComposition.outbound(.remoteHostChange("dev@box:2222")) == .surfaceActionPayload(surface: surface, offer: offer, actionID: "remote_host_change", rowID: 0, auxID: 0, payload: "dev@box:2222"))
        #expect(FrontendActionComposition.outbound(.remoteHostAdd) == .surfaceAction(surface: surface, offer: offer, actionID: "remote_host_add", rowID: 0))
        #expect(FrontendActionComposition.outbound(.remoteHostRemove(hostID: "dev@box:22")) == .surfaceActionPayload(surface: surface, offer: offer, actionID: "remote_host_remove", rowID: 0, auxID: 0, payload: "dev@box:22"))
    }

    @Test("OnboardingKeyboardController traverses Step 4 with Tab/Shift+Tab, skips CLI-backed unavailable rows, and isolates SSH typing")
    func stepFourKeyboardTraversalAndActivation() {
        var sent: [OnboardingView.Action] = []
        let state = OnboardingState()
        state.update(snapshot: PreviewFixtures.onboardingIntegrationsSnapshot(
            mcpMode: 1,
            remoteHosts: [
                OnboardingRemoteHost(id: "dev@box", display: "dev@box", host: "box", user: "dev", hasPort: false, port: 0),
                OnboardingRemoteHost(id: "dev@box:22", display: "dev@box:22", host: "box", user: "dev", hasPort: true, port: 22),
                OnboardingRemoteHost(id: "dev@box:2222", display: "dev@box:2222", host: "box", user: "dev", hasPort: true, port: 2222),
            ],
            remoteDraft: "ops@build.tailnet",
            canAddRemote: false
        ))

        let controller = OnboardingKeyboardController()
        controller.sync(state: state, sendAction: { sent.append($0) })

        // With 0 detected harnesses: Antigravity and Cursor are selectable (file-backed); Claude Code and Codex are omitted (CLI-backed).
        // Disabled + Add server is omitted while canAddRemote == false.
        let expectedWithoutAdd: [OnboardingKeyboardController.Control] = [
            .mcpMode(0), .mcpMode(1), .mcpMode(2),
            .mcpHarness("antigravity"), .mcpHarness("cursor"),
            .remoteHostField,
            .remoteHostRemove("dev@box"),
            .remoteHostRemove("dev@box:22"),
            .remoteHostRemove("dev@box:2222"),
            .copyConfigPreview,
            .back, .next,
            .step("keys"), .step("appearance"), .step("ai"), .step("integrations"),
            .skip,
        ]
        #expect(controller.orderedControls() == expectedWithoutAdd)

        // Enable Add server and confirm it joins the loop right after remoteHostField.
        state.update(snapshot: PreviewFixtures.onboardingIntegrationsSnapshot(
            mcpMode: 1,
            remoteHosts: [
                OnboardingRemoteHost(id: "dev@box", display: "dev@box", host: "box", user: "dev", hasPort: false, port: 0),
                OnboardingRemoteHost(id: "dev@box:22", display: "dev@box:22", host: "box", user: "dev", hasPort: true, port: 22),
                OnboardingRemoteHost(id: "dev@box:2222", display: "dev@box:2222", host: "box", user: "dev", hasPort: true, port: 2222),
            ],
            remoteDraft: "ops@build.tailnet",
            canAddRemote: true
        ))
        controller.sync(state: state, sendAction: { sent.append($0) })
        let expected: [OnboardingKeyboardController.Control] = [
            .mcpMode(0), .mcpMode(1), .mcpMode(2),
            .mcpHarness("antigravity"), .mcpHarness("cursor"),
            .remoteHostField, .remoteHostAdd,
            .remoteHostRemove("dev@box"),
            .remoteHostRemove("dev@box:22"),
            .remoteHostRemove("dev@box:2222"),
            .copyConfigPreview,
            .back, .next,
            .step("keys"), .step("appearance"), .step("ai"), .step("integrations"),
            .skip,
        ]
        #expect(controller.orderedControls() == expected)

        func keyEvent(keyCode: UInt16, chars: String, modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: chars,
                charactersIgnoringModifiers: chars,
                isARepeat: false,
                keyCode: keyCode
            )!
        }

        // Forward Tab walks every control in order.
        for control in expected {
            #expect(controller.handleKeyDown(keyEvent(keyCode: 48, chars: "\t")))
            #expect(controller.focusedControl == control)
        }
        // Shift+Tab steps backward onto .step("integrations").
        #expect(controller.handleKeyDown(keyEvent(keyCode: 48, chars: "\t", modifiers: [.shift])))
        #expect(controller.focusedControl == .step("integrations"))

        // Focused SSH TextField emits remoteHostFocus(true) and passes Space/Return through for native editing.
        controller.focusedControl = .remoteHostAdd
        #expect(controller.handleKeyDown(keyEvent(keyCode: 48, chars: "\t", modifiers: [.shift])))
        #expect(controller.focusedControl == .remoteHostField)
        #expect(sent.contains(.remoteHostFocus(true)))
        let beforeTyping = sent.count
        #expect(!controller.handleKeyDown(keyEvent(keyCode: 49, chars: " ")))
        #expect(!controller.handleKeyDown(keyEvent(keyCode: 36, chars: "\r")))
        #expect(sent.count == beforeTyping)

        // Stepping forward off .remoteHostField emits remoteHostFocus(false) and activates + Add server on Space.
        #expect(controller.handleKeyDown(keyEvent(keyCode: 48, chars: "\t")))
        #expect(controller.focusedControl == .remoteHostAdd)
        #expect(sent.last == .remoteHostFocus(false))
        #expect(controller.handleKeyDown(keyEvent(keyCode: 49, chars: " ")))
        #expect(sent.last == .remoteHostAdd)

        // Activate MCP segment, harness toggle, and exact port-aware chip removal via Return/Space.
        controller.focusedControl = .mcpMode(2)
        #expect(controller.handleKeyDown(keyEvent(keyCode: 36, chars: "\r")))
        #expect(sent.last == .setMcpServer(2))

        controller.focusedControl = .mcpHarness("cursor")
        #expect(controller.handleKeyDown(keyEvent(keyCode: 49, chars: " ")))
        #expect(sent.last == .toggleMcpHarness(harnessID: "cursor"))

        controller.focusedControl = .remoteHostRemove("dev@box:22")
        #expect(controller.handleKeyDown(keyEvent(keyCode: 36, chars: "\r")))
        #expect(sent.last == .remoteHostRemove(hostID: "dev@box:22"))

        // Return on .next is left unhandled by modal Space/Return shortcut so normal Finish/Next path owns it.
        controller.focusedControl = .next
        let beforeNextReturn = sent.count
        #expect(!controller.handleKeyDown(keyEvent(keyCode: 36, chars: "\r")))
        #expect(sent.count == beforeNextReturn)
    }

    @Test("Focused SSH host TextField isolates keyboard focus and preserves rapid edit and reversal")
    func remoteHostTextFieldFocusIsolation() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let contentView = try #require(window.contentView)
        let editorView = NSView(frame: contentView.bounds)
        contentView.addSubview(editorView)
        let policy = EditorFocusPolicy(editorView: editorView, focusOwnerState: FocusOwnerState())
        policy.attach(to: window)
        policy.focusOwnerDidChange(Wire.FocusOwner(responder: Wire.FocusOwner.Responder.editorView.rawValue, surface: 0, windowID: 0, generation: 0))

        var sent: [OnboardingView.Action] = []
        var draft = ""
        let field = OnboardingNSTextField(frame: NSRect(x: 10, y: 10, width: 200, height: 20))
        field.isEditable = true
        let coordinator = OnboardingTextField.Coordinator(
            text: Binding(get: { draft }, set: { draft = $0 }),
            onFocusChange: { sent.append(.remoteHostFocus($0)) },
            onTextChange: { sent.append(.remoteHostChange($0)) },
            onSubmit: { sent.append(.remoteHostAdd); sent.append(.remoteHostFocus(false)) },
            onCancel: { sent.append(.remoteHostFocus(false)) },
            onTab: { _ in sent.append(.remoteHostFocus(false)) }
        )
        field.delegate = coordinator
        field.focusCoordinator = coordinator
        contentView.addSubview(field)

        coordinator.reconcileFocusPolicy(policy, field: field, wantsFocus: true, focusRequestID: 1)
        #expect(window.firstResponder === field || window.firstResponder === field.currentEditor())

        coordinator.controlTextDidBeginEditing(Notification(name: NSControl.textDidBeginEditingNotification, object: field))
        field.stringValue = "dev@box:2222"
        coordinator.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        field.stringValue = "dev@box:22"
        coordinator.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))

        #expect(sent == [
            .remoteHostFocus(true),
            .remoteHostChange("dev@box:2222"),
            .remoteHostChange("dev@box:22"),
        ])

        // Escape blurs cleanly and releases focus lease.
        let textView = (field.currentEditor() as? NSTextView) ?? NSTextView()
        #expect(coordinator.control(field, textView: textView, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        #expect(sent.last == .remoteHostFocus(false))
        policy.detach()
    }

    @Test("Finish handles restart-pending mode and partial harness registration on the 4-step macOS shell")
    func fourStepFinishRestartPendingAndPartialHarness() {
        let state = OnboardingState()
        state.update(snapshot: PreviewFixtures.onboardingIntegrationsSnapshot(
            mcpMode: 2,
            harnesses: [
                OnboardingMcpHarness(id: "claude", label: "Claude Code", detected: true, selectable: true, selected: true, result: 1, resultDetail: "Updated ~/.claude.json"),
                OnboardingMcpHarness(id: "antigravity", label: "Antigravity", detected: false, selectable: true, selected: false),
                OnboardingMcpHarness(id: "codex", label: "Codex", detected: false, selectable: false, selected: false, installHint: "Install the Codex CLI (codex on PATH) to enable automatic MCP setup."),
                OnboardingMcpHarness(id: "cursor", label: "Cursor", detected: true, selectable: true, selected: true, result: 2, resultDetail: "Permission denied writing ~/.cursor/mcp.json"),
            ],
            finish: OnboardingFinishResult(
                phase: 2,
                applyOutcome: 4,
                statusText: "Saved for next launch",
                recoveryText: "One MCP harness could not be updated.",
                restartSummary: "MCP settings written for :sessions; live server stays :read_only until restart.",
                canRetry: true,
                canOpenHome: true,
                canContinueToHome: false
            )
        ))
        let view = host(OnboardingView(state: state, sendAction: nil), size: CGSize(width: 1160, height: 860))
        #expect(view.bounds.width == 1160)

        var sent: [OnboardingView.Action] = []
        let controller = OnboardingKeyboardController()
        controller.sync(state: state, sendAction: { sent.append($0) })
        let controls = controller.orderedControls()
        #expect(controls.contains(.retryFailed))
        #expect(controls.contains(.openHome))

        // Only Retry and Open Home appear when permitted by the BEAM.
        state.update(snapshot: PreviewFixtures.onboardingIntegrationsSnapshot(
            mcpMode: 2,
            finish: OnboardingFinishResult(
                phase: 2,
                applyOutcome: 4,
                statusText: "Saved for next launch",
                recoveryText: "Restart Minga to enable :sessions.",
                restartSummary: "Effective mode is :off until restart.",
                canRetry: false,
                canOpenHome: false,
                canContinueToHome: true
            )
        ))
        controller.sync(state: state, sendAction: { sent.append($0) })
        #expect(!controller.orderedControls().contains(.retryFailed))
        #expect(controller.orderedControls().contains(.openHome))
    }

    @Test("OnboardingTextField disables editing and resigns focus while Finish is running, and blur request clears active draft")
    func remoteHostTextFieldRunningDisableAndAddBlur() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let contentView = try #require(window.contentView)
        let editorView = NSView(frame: contentView.bounds)
        contentView.addSubview(editorView)
        let policy = EditorFocusPolicy(editorView: editorView, focusOwnerState: FocusOwnerState())
        policy.attach(to: window)
        policy.focusOwnerDidChange(Wire.FocusOwner(responder: Wire.FocusOwner.Responder.editorView.rawValue, surface: 0, windowID: 0, generation: 0))

        var draft = "ops@build.tailnet"
        let field = OnboardingNSTextField(frame: NSRect(x: 10, y: 10, width: 200, height: 20))
        field.isEditable = true
        field.isEnabled = true
        field.stringValue = draft
        let coordinator = OnboardingTextField.Coordinator(
            text: Binding(get: { draft }, set: { draft = $0 }),
            onFocusChange: nil,
            onTextChange: nil,
            onSubmit: nil,
            onCancel: nil,
            onTab: nil
        )
        field.delegate = coordinator
        field.focusCoordinator = coordinator
        contentView.addSubview(field)

        // Focus field and simulate active editing (as when clicking + Add server without resigning first responder).
        coordinator.reconcileFocusPolicy(policy, field: field, wantsFocus: true, focusRequestID: 1)
        coordinator.controlTextDidBeginEditing(Notification(name: NSControl.textDidBeginEditingNotification, object: field))
        #expect(coordinator.isEditing)
        #expect(window.firstResponder === field || window.firstResponder === field.currentEditor())

        // Clicking + Add server bumps blurRequestID and BEAM resets remoteDraft to "".
        // Blur runs before reconcileTextIfIdle so field.stringValue clears immediately.
        draft = ""
        coordinator.reconcileBlurRequest(field: field, blurRequestID: 1)
        coordinator.reconcileTextIfIdle(field: field, nextText: draft)
        #expect(!coordinator.isEditing)
        #expect(field.stringValue == "")
        #expect(field.currentEditor() == nil)

        // Re-focus, then simulate finish.phase == 1 (isEnabled: false).
        draft = "dev@box:2222"
        field.stringValue = draft
        coordinator.reconcileFocusPolicy(policy, field: field, wantsFocus: true, focusRequestID: 2)
        coordinator.controlTextDidBeginEditing(Notification(name: NSControl.textDidBeginEditingNotification, object: field))
        #expect(coordinator.isEditing)

        coordinator.reconcileEnabledState(field: field, isEnabled: false)
        coordinator.reconcileFocusPolicy(policy, field: field, wantsFocus: false, focusRequestID: 2)
        #expect(!field.isEnabled)
        #expect(!field.isEditable)
        #expect(!coordinator.isEditing)
        #expect(field.currentEditor() == nil)

        // Re-enabling after finish ends restores native editability.
        coordinator.reconcileEnabledState(field: field, isEnabled: true)
        #expect(field.isEnabled)
        #expect(field.isEditable)

        // Step 4 with finish.phase == 1 yields an empty modal keyboard loop.
        let runningState = OnboardingState()
        runningState.update(snapshot: PreviewFixtures.onboardingIntegrationsSnapshot(
            finish: OnboardingFinishResult(phase: 1, applyOutcome: 0, statusText: "Saving setup…")
        ))
        let runningView = host(OnboardingView(state: runningState, sendAction: nil), size: CGSize(width: 1160, height: 820))
        #expect(runningView.bounds.width == 1160)
        let runningController = OnboardingKeyboardController()
        runningController.sync(state: runningState, sendAction: nil)
        #expect(runningController.orderedControls().isEmpty)

        policy.detach()
    }

    @Test("Post-Save Finish locks MCP controls while keeping Retry/Open Home available; pre-Save failure stays editable")
    func stepFourPostSaveMcpLockVsPreSaveFailure() {
        var sent: [OnboardingView.Action] = []
        let state = OnboardingState()
        let controller = OnboardingKeyboardController()
        controller.sync(state: state, sendAction: { sent.append($0) })

        // Post-Save outcome (applyOutcome != 0): MCP segments and harness checkboxes are omitted and activation is rejected.
        state.update(snapshot: PreviewFixtures.onboardingIntegrationsSnapshot(
            mcpMode: 2,
            finish: OnboardingFinishResult(
                phase: 2,
                applyOutcome: 4,
                statusText: "Saved for next launch",
                restartSummary: "MCP settings written for :sessions.",
                canRetry: true,
                canOpenHome: true,
                canContinueToHome: false
            )
        ))
        let postSaveControls = controller.orderedControls()
        #expect(!postSaveControls.contains(.mcpMode(0)))
        #expect(!postSaveControls.contains(.mcpMode(1)))
        #expect(!postSaveControls.contains(.mcpMode(2)))
        #expect(!postSaveControls.contains(.mcpHarness("antigravity")))
        #expect(!postSaveControls.contains(.mcpHarness("cursor")))
        #expect(postSaveControls.contains(.retryFailed))
        #expect(postSaveControls.contains(.openHome))

        let space = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: " ",
            charactersIgnoringModifiers: " ",
            isARepeat: false,
            keyCode: 49
        )!
        controller.focusedControl = .mcpMode(0)
        #expect(!controller.handleKeyDown(space))
        controller.focusedControl = .mcpHarness("cursor")
        #expect(!controller.handleKeyDown(space))
        #expect(sent.isEmpty)

        // Pre-Save failure (phase == 3, applyOutcome == 0): MCP controls remain editable and traversable.
        state.update(snapshot: PreviewFixtures.onboardingIntegrationsSnapshot(
            mcpMode: 2,
            finish: OnboardingFinishResult(
                phase: 3,
                applyOutcome: 0,
                statusText: "Could not save config.exs",
                recoveryText: "Permission denied writing config.exs",
                canRetry: true,
                canOpenHome: false,
                canContinueToHome: false
            )
        ))
        let preSaveFailControls = controller.orderedControls()
        #expect(preSaveFailControls.contains(.mcpMode(0)))
        #expect(preSaveFailControls.contains(.mcpMode(1)))
        #expect(preSaveFailControls.contains(.mcpMode(2)))
        #expect(preSaveFailControls.contains(.mcpHarness("antigravity")))
        #expect(preSaveFailControls.contains(.mcpHarness("cursor")))
        #expect(preSaveFailControls.contains(.retryFailed))
        #expect(!preSaveFailControls.contains(.openHome))

        controller.focusedControl = .mcpMode(1)
        #expect(controller.handleKeyDown(space))
        #expect(sent.last == .setMcpServer(1))
    }

    @Test("OnboardingView renders Step 5 Extras across themes, widths, truthful existing-user states, and all 7 ON FINISH statuses")
    func stepFiveRendersAllStates() {
        let allTasks = [
            OnboardingFinishTask(id: "save_config", label: "Save config.exs and gateway credential", status: 2),
            OnboardingFinishTask(id: "apply_config", label: "Apply settings", status: 1, detail: "Applying..."),
            OnboardingFinishTask(id: "extensions", label: "Save extensions", status: 4, detail: "Saved for next launch"),
            OnboardingFinishTask(id: "mcp_harnesses", label: "Register MCP harnesses", status: 6, detail: "Permission denied writing ~/.claude.json"),
            OnboardingFinishTask(id: "ssh_bootstrap", label: "Bootstrap remote hosts", status: 3, detail: "Continuing in background"),
            OnboardingFinishTask(id: "cli_launcher", label: "Install minga CLI", status: 5, detail: "Waiting for Apply settings"),
            OnboardingFinishTask(id: "pending_item", label: "Pending task", status: 0),
        ]

        let variants: [(String, ThemeColors, OnboardingSnapshot, CGFloat)] = [
            ("frappe-idle-wide", ThemeColors(), PreviewFixtures.onboardingExtrasSnapshot(theme: "catppuccin_frappe"), 1440),
            ("latte-preserved-narrow", ThemeColors(), PreviewFixtures.onboardingExtrasSnapshot(
                theme: "catppuccin_latte",
                cliAlreadyInstalled: true,
                cliStatusNote: "Already installed at /opt/homebrew/bin/minga (Homebrew). Left untouched.",
                approvalMode: 2,
                sandboxEnabled: false,
                sandboxAvailable: false,
                sandboxStatusNote: "Sandbox unavailable (bwrap not found). Commands will run unconfined with a warning.",
                extensionSource: 1
            ), 480),
            ("astrodark-running", ThemeColors(), PreviewFixtures.onboardingExtrasSnapshot(
                theme: "astrodark",
                finishTasks: allTasks,
                finish: OnboardingFinishResult(phase: 1, applyOutcome: 0, statusText: "Saving setup...")
            ), 1440),
            ("frappe-failed-continue", ThemeColors(), PreviewFixtures.onboardingExtrasSnapshot(
                theme: "catppuccin_frappe",
                finishTasks: allTasks,
                finish: OnboardingFinishResult(
                    phase: 3,
                    applyOutcome: 3,
                    statusText: "Setup saved; minga CLI install failed",
                    recoveryText: "Permission denied writing /usr/local/bin/minga",
                    canRetry: true,
                    canOpenHome: false,
                    canContinueToHome: true
                )
            ), 1440),
            ("frappe-failed-no-continue", ThemeColors(), PreviewFixtures.onboardingExtrasSnapshot(
                theme: "catppuccin_frappe",
                finishTasks: [
                    OnboardingFinishTask(id: "save_config", label: "Save config.exs", status: 6, detail: "Permission denied"),
                    OnboardingFinishTask(id: "apply_config", label: "Apply settings", status: 5, detail: "Waiting for Save config.exs"),
                ],
                finish: OnboardingFinishResult(
                    phase: 3,
                    applyOutcome: 0,
                    statusText: "Save failed",
                    recoveryText: "Permission denied writing config.exs",
                    canRetry: true,
                    canOpenHome: false,
                    canContinueToHome: false
                )
            ), 1440),
            ("latte-completed-restart", ThemeColors(), PreviewFixtures.onboardingExtrasSnapshot(
                theme: "catppuccin_latte",
                finishTasks: [
                    OnboardingFinishTask(id: "save_config", label: "Save config.exs", status: 2),
                    OnboardingFinishTask(id: "apply_config", label: "Apply settings", status: 4, detail: "Saved for next launch"),
                    OnboardingFinishTask(id: "extensions", label: "Save extensions", status: 4, detail: "Saved for next launch"),
                ],
                finish: OnboardingFinishResult(
                    phase: 2,
                    applyOutcome: 4,
                    statusText: "Saved for next launch",
                    restartSummary: "Restart Minga to activate GitExtended and Claude Code.",
                    canRetry: false,
                    canOpenHome: true,
                    canContinueToHome: false
                )
            ), 1440),
        ]

        for (name, colors, snapshot, width) in variants {
            let state = OnboardingState()
            state.update(snapshot: snapshot)
            let view = OnboardingView(state: state, sendAction: nil)
                .environment(\.themeColors, colors)
                .frame(width: width, height: 900)
            let hosting = NSHostingView(rootView: view)
            hosting.frame = NSRect(x: 0, y: 0, width: width, height: 900)
            hosting.layoutSubtreeIfNeeded()
            #expect(hosting.bounds.width == width, "variant \(name) rendered cleanly")
        }
    }

    @Test("FrontendActionComposition maps every Step 5 OnboardingView.Action to surface 194")
    func stepFiveActionMapping() {
        let surface: Wire.SurfaceID = .singleton(.onboarding)
        let offer = Wire.SurfaceID.singletonOffer

        #expect(FrontendActionComposition.outbound(.setInstallCli(true)) ==
            .surfaceAction(surface: surface, offer: offer, actionID: "set_install_cli", rowID: 1))
        #expect(FrontendActionComposition.outbound(.setInstallCli(false)) ==
            .surfaceAction(surface: surface, offer: offer, actionID: "set_install_cli", rowID: 0))
        #expect(FrontendActionComposition.outbound(.setAgentApproval(0)) ==
            .surfaceAction(surface: surface, offer: offer, actionID: "set_agent_approval", rowID: 0))
        #expect(FrontendActionComposition.outbound(.setAgentApproval(1)) ==
            .surfaceAction(surface: surface, offer: offer, actionID: "set_agent_approval", rowID: 1))
        #expect(FrontendActionComposition.outbound(.setSandboxEnabled(true)) ==
            .surfaceAction(surface: surface, offer: offer, actionID: "set_sandbox_enabled", rowID: 1))
        #expect(FrontendActionComposition.outbound(.setExtensionSource(1)) ==
            .surfaceAction(surface: surface, offer: offer, actionID: "set_extension_source", rowID: 1))
        #expect(FrontendActionComposition.outbound(.toggleExtension(extensionID: "git_extended")) ==
            .surfaceActionPayload(surface: surface, offer: offer, actionID: "toggle_extension", rowID: 0, auxID: 0, payload: "git_extended"))
    }

    @Test("OnboardingKeyboardController traverses every Step 5 control with Tab/Shift+Tab, activates with Space/Return, and honors existing-user states")
    func stepFiveKeyboardTraversal() {
        var sent: [OnboardingView.Action] = []
        let state = OnboardingState()
        let hexCapableExtensions = [
            OnboardingExtensionOption(id: "git_extended", label: "GitExtended", recommended: true, selected: true, supportsHex: true, supportedSourcesNote: ""),
            OnboardingExtensionOption(id: "org_mode", label: "Org Mode", recommended: false, selected: false, supportsHex: false, supportedSourcesNote: "Git only"),
            OnboardingExtensionOption(id: "knowledge_graph", label: "Knowledge Graph", recommended: false, selected: false, supportsHex: false, supportedSourcesNote: "Git only"),
        ]
        state.update(snapshot: PreviewFixtures.onboardingExtrasSnapshot(extensions: hexCapableExtensions))
        let controller = OnboardingKeyboardController()
        controller.sync(state: state, sendAction: { sent.append($0) })

        let controls = controller.orderedControls()
        #expect(controls.contains(.installCli))
        #expect(controls.contains(.approvalMode(0)))
        #expect(controls.contains(.approvalMode(1)))
        #expect(controls.contains(.sandboxEnabled))
        #expect(controls.contains(.extensionSource(0)))
        #expect(controls.contains(.extensionSource(1)))
        #expect(controls.contains(.extensionOption("git_extended")))
        #expect(controls.contains(.extensionOption("org_mode")))
        #expect(controls.contains(.extensionOption("knowledge_graph")))
        #expect(controls.contains(.copyConfigPreview))
        #expect(controls.contains(.back))
        #expect(controls.contains(.next))

        func keyEvent(_ keyCode: UInt16, chars: String, mods: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: mods,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: chars,
                charactersIgnoringModifiers: chars,
                isARepeat: false,
                keyCode: keyCode
            )!
        }

        let tab = keyEvent(48, chars: "\t")
        let shiftTab = keyEvent(48, chars: "\t", mods: [.shift])
        let space = keyEvent(49, chars: " ")
        let ret = keyEvent(36, chars: "\r")

        // Walk forward through every control and verify exact order.
        var visited: [OnboardingKeyboardController.Control] = []
        for _ in 0..<controls.count {
            #expect(controller.handleKeyDown(tab))
            if let current = controller.focusedControl {
                visited.append(current)
            }
        }
        #expect(visited == controls)

        // Shift+Tab walks backward to the previous control.
        #expect(controller.handleKeyDown(shiftTab))
        #expect(controller.focusedControl == controls[controls.count - 2])

        // Activate Step 5 controls with Space and Return.
        controller.focusedControl = .installCli
        #expect(controller.handleKeyDown(space))
        #expect(sent.last == .setInstallCli(false))

        controller.focusedControl = .approvalMode(1)
        #expect(controller.handleKeyDown(ret))
        #expect(sent.last == .setAgentApproval(1))

        controller.focusedControl = .sandboxEnabled
        #expect(controller.handleKeyDown(space))
        #expect(sent.last == .setSandboxEnabled(false))

        controller.focusedControl = .extensionSource(1)
        #expect(controller.handleKeyDown(ret))
        #expect(sent.last == .setExtensionSource(1))

        controller.focusedControl = .extensionOption("org_mode")
        #expect(controller.handleKeyDown(space))
        #expect(sent.last == .toggleExtension(extensionID: "org_mode"))

        // Real first launch (all supportsHex == false, BEAM default extensionSource == 0)
        // displays Git selected and never highlights the disabled Hex segment.
        let defaultSnapshot = PreviewFixtures.onboardingExtrasSnapshot(
            cliAlreadyInstalled: true,
            cliStatusNote: "Already installed via Homebrew",
            extensionSource: 0
        )
        #expect(OnboardingExtrasStepView.displayedExtensionSource(for: defaultSnapshot.extras) == 1)
        state.update(snapshot: defaultSnapshot)
        let restrictedControls = controller.orderedControls()
        #expect(!restrictedControls.contains(.installCli))
        #expect(!restrictedControls.contains(.extensionSource(0)))
        #expect(restrictedControls.contains(.extensionSource(1)))
    }

    @Test("OnboardingKeyboardController strictly locks Tab, Shift+Tab, Space, Return, Esc, and step clicks while Finish is running")
    func stepFiveRunningLockAndPostFinishGating() {
        var sent: [OnboardingView.Action] = []
        let state = OnboardingState()
        let controller = OnboardingKeyboardController()
        controller.sync(state: state, sendAction: { sent.append($0) })

        func keyEvent(_ keyCode: UInt16, chars: String, mods: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: mods,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: chars,
                charactersIgnoringModifiers: chars,
                isARepeat: false,
                keyCode: keyCode
            )!
        }

        // Running state: strict lock rejects every navigation and activation key.
        state.update(snapshot: PreviewFixtures.onboardingExtrasSnapshot(
            finish: OnboardingFinishResult(phase: 1, applyOutcome: 0, statusText: "Saving setup...")
        ))
        controller.focusedControl = .step("keys")
        #expect(controller.orderedControls().isEmpty)
        for ev in [
            keyEvent(48, chars: "\t"),
            keyEvent(48, chars: "\t", mods: [.shift]),
            keyEvent(49, chars: " "),
            keyEvent(36, chars: "\r"),
            keyEvent(76, chars: "\r"),
            keyEvent(53, chars: "\u{1b}"),
            keyEvent(123, chars: ""),
            keyEvent(124, chars: ""),
        ] {
            #expect(controller.handleKeyDown(ev))
        }
        #expect(sent.isEmpty)

        // Failed with canContinueToHome == false (config save failed): Retry failed only, no Home button, left column stays editable.
        state.update(snapshot: PreviewFixtures.onboardingExtrasSnapshot(
            finish: OnboardingFinishResult(
                phase: 3,
                applyOutcome: 0,
                statusText: "Save failed",
                recoveryText: "Permission denied writing config.exs",
                canRetry: true,
                canOpenHome: false,
                canContinueToHome: false
            )
        ))
        let saveFailControls = controller.orderedControls()
        #expect(saveFailControls.contains(.installCli))
        #expect(saveFailControls.contains(.retryFailed))
        #expect(!saveFailControls.contains(.continueToHome))
        #expect(!saveFailControls.contains(.openHome))

        controller.focusedControl = .continueToHome
        #expect(!controller.handleKeyDown(keyEvent(49, chars: " ")))
        #expect(sent.isEmpty)

        // Failed post-Save with canContinueToHome == true: Step 5 controls locked, Retry failed + Continue to Home both reachable.
        state.update(snapshot: PreviewFixtures.onboardingExtrasSnapshot(
            finish: OnboardingFinishResult(
                phase: 3,
                applyOutcome: 3,
                statusText: "CLI install failed",
                canRetry: true,
                canOpenHome: false,
                canContinueToHome: true
            )
        ))
        let postSaveFailControls = controller.orderedControls()
        #expect(!postSaveFailControls.contains(.installCli))
        #expect(!postSaveFailControls.contains(.approvalMode(0)))
        #expect(!postSaveFailControls.contains(.sandboxEnabled))
        #expect(!postSaveFailControls.contains(.extensionOption("git_extended")))
        #expect(postSaveFailControls.contains(.retryFailed))
        #expect(postSaveFailControls.contains(.continueToHome))

        controller.focusedControl = .retryFailed
        #expect(controller.handleKeyDown(keyEvent(36, chars: "\r")))
        #expect(sent.last == .retryFailed)

        controller.focusedControl = .continueToHome
        #expect(controller.handleKeyDown(keyEvent(49, chars: " ")))
        #expect(sent.last == .openHome)

        // Completed: Step 5 controls locked, Open Home reachable, Retry omitted, and .continueToHome strictly rejects when canContinueToHome == false.
        state.update(snapshot: PreviewFixtures.onboardingExtrasSnapshot(
            finish: OnboardingFinishResult(
                phase: 2,
                applyOutcome: 4,
                statusText: "Saved for next launch",
                restartSummary: "Restart Minga to activate GitExtended.",
                canRetry: false,
                canOpenHome: true,
                canContinueToHome: false
            )
        ))
        let completedControls = controller.orderedControls()
        #expect(!completedControls.contains(.installCli))
        #expect(!completedControls.contains(.retryFailed))
        #expect(!completedControls.contains(.continueToHome))
        #expect(completedControls.contains(.openHome))

        let sentBefore = sent.count
        controller.focusedControl = .continueToHome
        #expect(!controller.handleKeyDown(keyEvent(49, chars: " ")))
        #expect(sent.count == sentBefore)

        controller.focusedControl = .openHome
        #expect(controller.handleKeyDown(keyEvent(36, chars: "\r")))
        #expect(sent.last == .openHome)
    }

    @Test("OnboardingOnFinishCard keeps combined recoveryText visible and suppresses only exact duplicates")
    func stepFiveRecoveryNoteSuppression() {
        let tasks = [
            OnboardingFinishTask(
                id: "cli_launcher",
                label: "Install minga CLI",
                status: 6,
                detail: "Permission denied writing /usr/local/bin/minga"
            ),
        ]

        // Exact duplicate of a failed task's inline detail is suppressed.
        let exactFinish = OnboardingFinishResult(
            phase: 3,
            applyOutcome: 3,
            recoveryText: "Permission denied writing /usr/local/bin/minga"
        )
        #expect(!OnboardingOnFinishCard.shouldShowRecoveryNote(finish: exactFinish, displayedTasks: tasks))

        // Combined guidance containing the failed task detail stays visible so override/recovery notes are never lost.
        let combinedFinish = OnboardingFinishResult(
            phase: 3,
            applyOutcome: 3,
            recoveryText: "Effective agent_sandbox_enabled is false from config. CLI install failed: Permission denied writing /usr/local/bin/minga Retry failed or continue to Home."
        )
        #expect(OnboardingOnFinishCard.shouldShowRecoveryNote(finish: combinedFinish, displayedTasks: tasks))

        // Completed result with config override active renders both statusText and recoveryText visibly.
        let overrideCompleted = OnboardingFinishResult(
            phase: 2,
            applyOutcome: 1,
            statusText: "Setup saved (config override active)",
            recoveryText: "Effective agent_sandbox_enabled is false from config (overriding requested true).",
            canRetry: false,
            canOpenHome: true,
            canContinueToHome: false
        )
        #expect(OnboardingView.completedFooterLabel(for: overrideCompleted) == "Setup saved (config override active)")
        #expect(OnboardingView.completedFooterLabel(for: OnboardingFinishResult(phase: 2, applyOutcome: 1)) == "Setup saved")
        #expect(OnboardingOnFinishCard.shouldShowRecoveryNote(finish: overrideCompleted, displayedTasks: []))

        let overrideState = OnboardingState()
        overrideState.update(snapshot: PreviewFixtures.onboardingExtrasSnapshot(
            finishTasks: [
                OnboardingFinishTask(id: "save_config", label: "Save config.exs", status: 2),
                OnboardingFinishTask(id: "apply_config", label: "Apply settings", status: 2, detail: "Applied with config override"),
            ],
            finish: overrideCompleted
        ))
        let hosting = NSHostingView(
            rootView: OnboardingView(state: overrideState, sendAction: nil)
                .environment(\.themeColors, ThemeColors())
                .frame(width: 1440, height: 900)
        )
        hosting.frame = NSRect(x: 0, y: 0, width: 1440, height: 900)
        hosting.layoutSubtreeIfNeeded()
        #expect(hosting.bounds.width == 1440)
    }

    @Test("Step 5 unfocused Return follows partial-failure footer while focused Retry failed retries")
    func stepFiveUnfocusedReturnOnPartialFailure() {
        var sent: [OnboardingView.Action] = []
        let state = OnboardingState()
        let controller = OnboardingKeyboardController()
        controller.sync(state: state, sendAction: { sent.append($0) })

        func keyEvent(_ keyCode: UInt16, flags: NSEvent.ModifierFlags = [], chars: String = "\r") -> NSEvent {
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: flags,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: chars,
                charactersIgnoringModifiers: chars,
                isARepeat: false,
                keyCode: keyCode
            )!
        }

        state.update(snapshot: PreviewFixtures.onboardingExtrasSnapshot(
            finish: OnboardingFinishResult(
                phase: 3,
                applyOutcome: 3,
                statusText: "CLI install failed",
                canRetry: true,
                canOpenHome: false,
                canContinueToHome: true
            )
        ))

        controller.focusedControl = nil
        #expect(controller.handleKeyDown(keyEvent(36, flags: [.capsLock])))
        #expect(sent == [.openHome])

        #expect(controller.handleKeyDown(keyEvent(76, flags: [.numericPad])))
        #expect(sent == [.openHome, .openHome])

        controller.focusedControl = .retryFailed
        #expect(controller.handleKeyDown(keyEvent(36, flags: [.capsLock])))
        #expect(sent == [.openHome, .openHome, .retryFailed])

        // When neither Home action is allowed, unfocused Return does not send openHome.
        state.update(snapshot: PreviewFixtures.onboardingExtrasSnapshot(
            finish: OnboardingFinishResult(
                phase: 3,
                applyOutcome: 0,
                statusText: "Save failed",
                canRetry: true,
                canOpenHome: false,
                canContinueToHome: false
            )
        ))
        controller.focusedControl = nil
        let before = sent.count
        #expect(!controller.handleKeyDown(keyEvent(36)))
        #expect(sent.count == before)
    }

    @Test("OnboardingOnFinishCard renders BEAM-supplied idle finishTasks directly")
    func stepFiveRendersBeamIdleTasksDirectly() {
        let beamTasks = [
            OnboardingFinishTask(id: "save_config", label: "Save config.exs", status: 0),
            OnboardingFinishTask(id: "apply_config", label: "Apply settings", status: 0),
            OnboardingFinishTask(id: "extensions", label: "Save extensions", status: 0),
            OnboardingFinishTask(id: "mcp_harnesses", label: "Register MCP harnesses", status: 0),
            OnboardingFinishTask(id: "ssh_bootstrap", label: "Bootstrap remote hosts", status: 0),
        ]
        let section = OnboardingExtrasSection(
            installCli: true,
            cliAlreadyInstalled: false,
            finishTasks: beamTasks
        )
        #expect(OnboardingOnFinishCard.resolvedTasks(for: section) == beamTasks)

        let emptySection = OnboardingExtrasSection(installCli: true, cliAlreadyInstalled: false, finishTasks: [])
        #expect(OnboardingOnFinishCard.resolvedTasks(for: emptySection).isEmpty)
    }
}
