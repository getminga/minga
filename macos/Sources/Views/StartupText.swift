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

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let view = Document(frame: scroll.contentView.bounds)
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
        view.selectedTextAttributes = [
            .backgroundColor: NSColor(BundledFrappe.roleColor(.focus)),
            .foregroundColor: NSColor(BundledFrappe.roleColor(.surface))
        ]
        view.textContainerInset = NSSize(width: Spacing.lg, height: Spacing.lg)
        view.textContainer?.lineFragmentPadding = 0
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.setAccessibilityLabel(editable ? "Bug report" : "Startup log")
        view.string = text
        view.editing = editing
        view.delegate = view
        if editable { view.onChange = { text = $0 } }
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? Document else { return }
        view.active = active
        view.retry = retry
        guard !editable, view.string != text else { return }
        let selection = view.selectedRange()
        let following = selection.length == 0 && view.visibleRect.maxY >= view.bounds.maxY
        view.string = text
        if following {
            view.scrollToEndOfDocument(nil)
        } else {
            view.setSelectedRange(NSIntersectionRange(selection, NSRange(location: 0, length: text.utf16.count)))
        }
    }

    final class Document: NSTextView, NSTextViewDelegate {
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
            if window != nil && !isEditable { scrollToEndOfDocument(nil) }
        }

        override func didChangeText() {
            super.didChangeText()
            onChange?(string)
            editing?.changed(self)
        }
    }
}
