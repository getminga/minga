import AppKit
import MingaUI
import SwiftUI

/// AppKit selection changes do not invalidate SwiftUI's Edit menu on their own.
@MainActor @Observable
package final class StartupEditing {
    @ObservationIgnored private weak var document: StartupText.Document?

    /// Before activation there may be no key window. Only use a field that
    /// is still its own window's first responder and is not behind a sheet.
    package var responder: NSResponder? {
        access(keyPath: \.responder)
        guard let document, document.active, document.window?.firstResponder === document else { return nil }
        return document
    }

    func changed(_ text: StartupText.Document) {
        guard text.active, text.window?.firstResponder === text else { return }
        withMutation(keyPath: \.responder) { document = text }
    }
}

/// Both surfaces use real AppKit text responders, even when there is no encoder.
struct StartupText: NSViewRepresentable {
    @Binding var text: String
    let editable: Bool
    let active: Bool
    let editing: StartupEditing
    var retry: ((Bool) -> Void)? = nil
    var logStart = 0

    func makeNSView(context: Context) -> ScrollView {
        let scroll = ScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        // The bounded log needs the exact height, not TextKit 2's estimates
        // for unlaid-out paragraphs. Keep native editing on TextKit 2.
        let view = Document(usingTextLayoutManager: editable)
        view.frame = scroll.contentView.bounds
        view.isEditable = editable
        view.isSelectable = true
        view.isRichText = false
        view.allowsUndo = editable
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.font = .monospacedSystemFont(ofSize: Typography.Step.body.rawValue, weight: .regular)
        view.textColor = NSColor(BundledFrappe.roleColor(.text))
        view.backgroundColor = NSColor(BundledFrappe.roleColor(.surfaceBar))
        view.insertionPointColor = NSColor(BundledFrappe.roleColor(.focus))
        // AppKit substitutes an inactive fill but keeps the selected ink.
        // Both fills must suit the same light ink on this always-dark surface.
        view.appearance = NSAppearance(named: .darkAqua)
        view.selectedTextAttributes = [
            .backgroundColor: NSColor(BundledFrappe.roleColor(.youShade)),
            .foregroundColor: NSColor(BundledFrappe.roleColor(.text))
        ]
        view.textContainerInset = NSSize(width: Spacing.lg, height: Spacing.lg)
        view.textContainer?.lineFragmentPadding = 0
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.setAccessibilityLabel(editable ? "Bug report" : "Startup log")
        if editable { view.string = text }
        view.editing = editing
        view.delegate = view
        if editable {
            view.onChange = { text = $0 }
            view.textStorage?.delegate = view
        }
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: ScrollView, context: Context) {
        guard let view = scroll.documentView as? Document else { return }
        view.active = active
        view.retry = retry
        if !editable { scroll.updateLog(text, start: logStart) }
    }

    /// AppKit can lay out the log at its provisional height before SwiftUI
    /// supplies the final window size. Keep the last record in view across
    /// that resize, but never jump while someone is reading or selecting.
    final class ScrollView: NSScrollView {
        private enum Position {
            case tail
            case reading(character: Int, offset: CGFloat)
        }

        private var pending: Position? = .tail
        private var start = 0
        private var clampedToEnd = false

        func updateLog(_ text: String, start: Int) {
            guard let view = documentView as? Document, self.start != start || view.string != text else { return }
            rememberPosition(in: view)
            let dropped = start - self.start
            self.start = start
            let selection = view.selectedRange()
            view.string = text
            if case .reading = pending {
                let length = text.utf16.count
                let first = min(length, max(0, selection.location - dropped))
                let last = min(length, max(0, NSMaxRange(selection) - dropped))
                view.setSelectedRange(NSRange(location: first, length: last - first))
            }
            needsLayout = true
        }

        override func setFrameSize(_ newSize: NSSize) {
            if newSize != frame.size, let view = documentView as? Document, !view.isEditable {
                rememberPosition(in: view)
            }
            super.setFrameSize(newSize)
        }

        // A wider window can fit the entire remainder of a scrolled log.
        // That clamp is not an instruction to resume following new output.
        override func reflectScrolledClipView(_ clipView: NSClipView) {
            super.reflectScrolledClipView(clipView)
            if clampedToEnd, let view = documentView, documentVisibleRect.maxY < view.bounds.maxY {
                clampedToEnd = false
            }
        }

        private func rememberPosition(in view: Document) {
            guard pending == nil else { return }
            let selection = view.selectedRange()
            if selection.length == 0 && !clampedToEnd && documentVisibleRect.maxY >= view.bounds.maxY {
                pending = .tail
                return
            }

            // Pixel offsets are unstable when records wrap or roll off the
            // front. Keep a visible selection, otherwise the first visible
            // character, at the same distance from the top of the viewport.
            guard let layout = view.layoutManager, let container = view.textContainer else { return }
            let rect = documentVisibleRect.offsetBy(dx: -view.textContainerOrigin.x, dy: -view.textContainerOrigin.y)
            let visible = layout.glyphRange(forBoundingRect: rect, in: container)
            guard visible.length > 0 else { return }
            let selected = layout.glyphRange(forCharacterRange: selection, actualCharacterRange: nil)
            let intersection = NSIntersectionRange(visible, selected)
            let glyph = intersection.length > 0 ? intersection.location : visible.location
            let line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            pending = .reading(character: start + layout.characterIndexForGlyph(at: glyph), offset: line.minY - rect.minY)
        }

        override func layout() {
            super.layout()
            guard let position = pending, let view = documentView as? Document, !view.isEditable,
                  contentSize.width > 2 * view.textContainerInset.width,
                  let container = view.textContainer, let layout = view.layoutManager else { return }
            pending = nil
            layout.ensureLayout(for: container)
            let bottom = max(0, view.bounds.height - contentSize.height)
            let y: CGFloat
            switch position {
            case .tail:
                guard view.selectedRange().length == 0 else { return }
                y = bottom
            case let .reading(character, offset):
                let index = character - start
                if index >= 0 && index < view.string.utf16.count {
                    let glyph = layout.glyphIndexForCharacter(at: index)
                    let line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                    y = min(bottom, max(0, view.textContainerOrigin.y + line.minY - offset))
                } else {
                    y = 0
                }
            }
            contentView.scroll(to: NSPoint(x: 0, y: y))
            reflectScrolledClipView(contentView)
            if case .reading = position {
                clampedToEnd = view.selectedRange().length == 0 && y == bottom && bottom > 0
            }
        }
    }

    final class Document: NSTextView, NSTextViewDelegate, @MainActor NSTextStorageDelegate {
        weak var editing: StartupEditing?

        func textViewDidChangeSelection(_ notification: Notification) {
            editing?.changed(self)
        }
        var active = false {
            didSet {
                if active && !oldValue { EditorFocusPolicy.registerStartupText(self) }
            }
        }
        var onChange: ((String) -> Void)?
        var retry: ((Bool) -> Void)?

        override func keyDown(with event: NSEvent) {
            // A read-only NSTextView otherwise consumes Return before the
            // window's default action. Never intercept a draft or a chord.
            if !isEditable, active, window?.attachedSheet == nil, let retry,
               event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
               event.keyCode == 36 || event.keyCode == 76 {
                retry(false)
                return
            }
            super.keyDown(with: event)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if active { EditorFocusPolicy.registerStartupText(self) }
        }

        // Undo can restore the backing storage without an NSTextView change
        // notification. Always validate the actual document, not the last paste.
        func textStorage(_ storage: NSTextStorage, didProcessEditing mask: NSTextStorageEditActions,
                         range: NSRange, changeInLength delta: Int) {
            guard mask.contains(.editedCharacters) else { return }
            onChange?(storage.string)
            editing?.changed(self)
        }
    }
}
