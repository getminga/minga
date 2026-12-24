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
}
