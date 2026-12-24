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
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.selectStep("keys")) == .onboardingSelectStep(stepID: "keys"))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.next) == .onboardingNext)
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.back) == .onboardingBack)
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.finish) == .onboardingFinish)
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.skip) == .onboardingSkip)
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.cancel) == .onboardingCancel)
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.setEditingModel(1)) == .onboardingSetEditingModel(editingModel: 1))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.setTheme("astrodark")) == .onboardingSetTheme(themeID: "astrodark"))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.setFontFamily("Menlo")) == .onboardingSetFontFamily(fontFamily: "Menlo"))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.customFontFocus(true)) == .onboardingCustomFontFocus(focused: true))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.customFontChange("Input Mono")) == .onboardingCustomFontChange(text: "Input Mono"))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.setFontSize(14)) == .onboardingSetFontSize(fontSize: 14))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.setFontLigatures(false)) == .onboardingSetFontLigatures(enabled: false))
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.copyConfigPreview) == .onboardingCopyConfigPreview)
        #expect(FrontendActionComposition.outbound(OnboardingView.Action.setAvailableFonts("Menlo\nMonaco")) == .onboardingSetAvailableFonts(families: "Menlo\nMonaco"))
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
}
