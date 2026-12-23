import AppKit
import SwiftUI

/// Configures the enclosing AppKit `NSScrollView` to use native floating overlay scrollbars with theme-matched knob contrast.
private struct OverlayScrollbarProbe: NSViewRepresentable {
    let isLightSurface: Bool

    final class ProbeView: NSView {
        var isLightSurface: Bool
        private var styleTask: Task<Void, Never>?

        init(isLightSurface: Bool) {
            self.isLightSurface = isLightSurface
            super.init(frame: .zero)
            setAccessibilityElement(false)
        }

        required init?(coder: NSCoder) { nil }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                startObserving()
                applyStyle()
                DispatchQueue.main.async { [weak self] in
                    self?.applyStyle()
                }
            } else {
                stopObserving()
            }
        }

        func applyStyle() {
            guard let scrollView = enclosingScrollView else { return }
            if scrollView.scrollerStyle != .overlay {
                scrollView.scrollerStyle = .overlay
            }
            let targetKnob: NSScroller.KnobStyle = isLightSurface ? .dark : .light
            if scrollView.scrollerKnobStyle != targetKnob {
                scrollView.scrollerKnobStyle = targetKnob
            }
        }

        private func startObserving() {
            guard styleTask == nil else { return }
            styleTask = Task { @MainActor [weak self] in
                for await _ in NotificationCenter.default.notifications(named: NSScroller.preferredScrollerStyleDidChangeNotification) {
                    self?.applyStyle()
                }
            }
        }

        @MainActor
        func stopObserving() {
            styleTask?.cancel()
            styleTask = nil
        }
    }

    func makeNSView(context: Context) -> ProbeView {
        ProbeView(isLightSurface: isLightSurface)
    }

    func updateNSView(_ view: ProbeView, context: Context) {
        view.isLightSurface = isLightSurface
        view.applyStyle()
    }

    static func dismantleNSView(_ view: ProbeView, coordinator: ()) {
        view.stopObserving()
    }
}

private struct ModernOverlayScrollbarsModifier: ViewModifier {
    @Environment(\.themeColors) private var theme

    func body(content: Content) -> some View {
        content.modernOverlayScrollbars(isLightSurface: theme.isLightSurface)
    }
}

extension View {
    public func modernOverlayScrollbars() -> some View {
        modifier(ModernOverlayScrollbarsModifier())
    }

    public func modernOverlayScrollbars(isLightSurface: Bool) -> some View {
        background(
            OverlayScrollbarProbe(isLightSurface: isLightSurface)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        )
    }
}
