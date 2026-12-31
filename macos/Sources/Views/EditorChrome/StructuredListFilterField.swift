import AppKit
import SwiftUI

/// Registers the snapshot drawer's actual field with the editor's focus policy.
/// Return and Escape retire that registration instead of leaving an AppKit field editor active.
struct StructuredListFilterField: NSViewRepresentable {
    @Environment(\.editorFocusPolicy) private var focusPolicy
    @Environment(\.isEnabled) private var isEnabled

    let text: String
    let label: String
    let placeholder: String
    let textColor: Color
    let placeholderColor: Color
    let offer: UInt64
    let drawerFocused: Bool
    let wantsFocus: Bool
    let queryDidChange: (String) -> Void
    let sendAction: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.installFilterEditor()
        field.filterEditor.navigate = { [weak coordinator = context.coordinator] action in
            coordinator?.sendAction?(action)
        }
        field.setAccessibilityElement(true)
        field.setAccessibilityRole(.textField)
        field.setAccessibilityIdentifier("minga.snapshot-drawer.query")
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: Typography.Step.body.rawValue)
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.delegate = context.coordinator
        field.didAttach = { [weak coordinator = context.coordinator] field in
            coordinator?.policy?.nativeLocalTextFieldDidAttach(field)
        }
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        let coordinator = context.coordinator
        coordinator.queryDidChange = queryDidChange
        coordinator.sendAction = sendAction
        field.setAccessibilityLabel(label)
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [.foregroundColor: NSColor(placeholderColor)]
        )
        field.textColor = NSColor(textColor)
        field.isEnabled = isEnabled

        coordinator.applyFocus(
            wantsFocus && isEnabled,
            offer: offer,
            drawerFocused: drawerFocused && isEnabled,
            policy: focusPolicy,
            to: field
        )
        let editor = field.currentEditor() as? NSTextView
        if editor?.hasMarkedText() != true, field.stringValue != text {
            field.stringValue = text
        }
    }

    static func dismantleNSView(_ field: Field, coordinator: Coordinator) {
        coordinator.queryDidChange = nil
        coordinator.sendAction = nil
        field.filterEditor.navigate = nil
        coordinator.retireFocus(from: field)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView field: Field, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? field.fittingSize.width, height: field.fittingSize.height)
    }

    final class Field: NSTextField {
        let filterEditor = FilterEditor(frame: .zero)
        var didAttach: ((Field) -> Void)?
        override var mouseDownCanMoveWindow: Bool { false }

        func installFilterEditor() {
            filterEditor.isFieldEditor = true
            cell = FilterCell(textCell: "")
            isEditable = true
            isSelectable = true
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { didAttach?(self) }
        }
    }

    private final class FilterCell: NSTextFieldCell {
        override func fieldEditor(for controlView: NSView) -> NSTextView? {
            (controlView as? Field)?.filterEditor
        }
    }

    /// AppKit may consume control chords before calling a text delegate's
    /// command hook. Handle navigation at the actual field editor instead.
    final class FilterEditor: NSTextView {
        var navigate: ((String) -> Void)?

        override func keyDown(with event: NSEvent) {
            if !routeNavigation(event) { super.keyDown(with: event) }
        }

        func routeNavigation(_ event: NSEvent) -> Bool {
            guard !hasMarkedText(),
                  let navigate,
                  event.modifierFlags.intersection([.control, .command, .option, .shift]) == .control
            else { return false }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "j", "n": navigate("select_next")
            case "k", "p": navigate("select_prev")
            default: return false
            }
            return true
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var queryDidChange: ((String) -> Void)?
        var sendAction: ((String) -> Void)?
        weak var policy: (any EditorFocusControlling)?
        private var requestedFocus = false
        private var displayedOffer: UInt64 = 0
        private var drawerFocused = false
        private var pointerFocusOffer: UInt64?

        func applyFocus(
            _ wantsFocus: Bool,
            offer: UInt64,
            drawerFocused: Bool,
            policy: (any EditorFocusControlling)?,
            to field: Field
        ) {
            if self.policy !== policy {
                retireFocus(from: field)
                self.policy = policy
                requestedFocus = false
            }
            displayedOffer = offer
            self.drawerFocused = drawerFocused
            let wasRequested = requestedFocus
            requestedFocus = wantsFocus
            if wantsFocus {
                if !wasRequested && pointerFocusOffer == nil {
                    policy?.registerLocalTextField(field, wantsFocus: true)
                }
                pointerFocusOffer = nil
            } else if wasRequested || (pointerFocusOffer != nil && (!drawerFocused || pointerFocusOffer != offer)) {
                retireFocus(from: field)
            }
        }

        func retireFocus(from field: Field) {
            pointerFocusOffer = nil
            policy?.unregisterLocalTextField(field)
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            guard let field = notification.object as? Field,
                  drawerFocused, displayedOffer != 0, !requestedFocus else { return }
            pointerFocusOffer = displayedOffer
            policy?.registerLocalTextField(field, wantsFocus: true)
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? Field,
                  let editor = field.currentEditor() as? NSTextView,
                  drawerFocused, displayedOffer != 0, !editor.hasMarkedText() else { return }
            queryDidChange?(field.stringValue)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard let field = control as? Field, !textView.hasMarkedText() else { return false }
            switch commandSelector {
            case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.cancelOperation(_:)):
                sendAction?(commandSelector == #selector(NSResponder.insertNewline(_:)) ? "finish_filter" : "clear_filter")
                retireFocus(from: field)
                policy?.nativeTextEditingDidEnd()
                return true
            case #selector(NSResponder.moveDown(_:)):
                sendAction?("select_next")
                return true
            case #selector(NSResponder.moveUp(_:)):
                sendAction?("select_prev")
                return true
            default:
                return false
            }
        }
    }
}
