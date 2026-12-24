import AppKit
import SwiftUI

/// Native single-line search editor that preserves AppKit marked text until IME commit.
struct SearchQueryField: NSViewRepresentable {
    @Environment(\.editorFocusPolicy) private var focusPolicy
    enum Action: Equatable, Sendable {
        case query(sessionID: UInt32, editSequence: UInt32, query: String, flags: UInt8)
        case previous
        case next
        case dismiss
    }

    let searchState: SearchState
    let style: InlineEditFieldStyle
    let sendAction: ViewActionHandler<Action>?

    func makeCoordinator() -> Coordinator {
        Coordinator(searchState: searchState, sendAction: sendAction, style: style)
    }

    func makeNSView(context: Context) -> SearchNSTextField {
        let field = SearchNSTextField()
        field.setAccessibilityIdentifier("minga.search.query")
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: Typography.Step.emphasis.rawValue)
        field.lineBreakMode = .byClipping
        field.isSelectable = true
        field.isEnabled = context.environment.isEnabled
        field.isEditable = context.environment.isEnabled && sendAction != nil
        field.placeholderString = "Find"
        field.delegate = context.coordinator
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        context.coordinator.apply(style: style, to: field)
        context.coordinator.reconcile(field: field, query: searchState.query)
        context.coordinator.reconcileFocusPolicy(focusPolicy, field: field)
        return field
    }

    func updateNSView(_ field: SearchNSTextField, context: Context) {
        let wasEnabled = field.isEnabled
        context.coordinator.sendAction = sendAction
        context.coordinator.style = style
        field.isEnabled = context.environment.isEnabled
        field.isEditable = context.environment.isEnabled && sendAction != nil
        context.coordinator.apply(style: style, to: field)
        context.coordinator.reconcileFocusPolicy(focusPolicy, field: field)
        context.coordinator.flushPendingCommittedQuery(searchState: searchState)
        context.coordinator.reconcile(field: field, query: searchState.query)
        if !wasEnabled && field.isEnabled {
            focusPolicy?.nativeTextEditingDidEnd()
        }
    }

    static func dismantleNSView(_ field: SearchNSTextField, coordinator: Coordinator) {
        coordinator.focusPolicy?.unregister(field, as: .searchQuery)
        field.window?.endEditing(for: field)
        coordinator.focusPolicy?.nativeTextEditingDidEnd()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView field: SearchNSTextField, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? field.fittingSize.width, height: field.fittingSize.height)
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        let searchState: SearchState
        var sendAction: ViewActionHandler<Action>?
        var style: InlineEditFieldStyle
        weak var focusPolicy: (any EditorFocusControlling)?
        private var applyingAuthoritativeText = false
        private var pendingCommittedQuery: (sessionID: UInt32, query: String)?

        init(searchState: SearchState, sendAction: ViewActionHandler<Action>?, style: InlineEditFieldStyle) {
            self.searchState = searchState
            self.sendAction = sendAction
            self.style = style
        }

        func reconcileFocusPolicy(_ policy: (any EditorFocusControlling)?, field: NSTextField) {
            guard focusPolicy !== policy else { return }
            focusPolicy?.unregister(field, as: .searchQuery)
            focusPolicy = policy
            policy?.register(field, as: .searchQuery)
        }

        func flushPendingCommittedQuery(searchState: SearchState) {
            guard focusPolicy?.focusOwnerState.decodedOwner?.ownsPrompt != true,
                  let pending = pendingCommittedQuery
            else { return }
            pendingCommittedQuery = nil
            guard pending.sessionID == searchState.sessionID,
                  let edit = searchState.recordQueryEdit(pending.query)
            else { return }
            sendAction?(.query(sessionID: edit.sessionID, editSequence: edit.sequence, query: edit.query, flags: edit.flags))
        }

        func reconcile(field: NSTextField, query: String) {
            let effectiveQuery: String
            if let pending = pendingCommittedQuery, pending.sessionID == searchState.sessionID {
                effectiveQuery = pending.query
            } else {
                effectiveQuery = query
            }
            let editor = field.currentEditor() as? NSTextView
            guard editor?.hasMarkedText() != true, field.stringValue != effectiveQuery else { return }

            applyingAuthoritativeText = true
            let selection = editor?.selectedRange()
            field.stringValue = effectiveQuery
            if let editor, let selection {
                editor.string = effectiveQuery
                editor.setSelectedRange(SearchState.clampSelection(selection, to: effectiveQuery))
            }
            applyingAuthoritativeText = false
        }

        func apply(style: InlineEditFieldStyle, to field: NSTextField) {
            field.textColor = style.nsTextColor
            guard let editor = field.currentEditor() as? NSTextView else { return }
            style.apply(to: editor)
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            apply(style: style, to: field)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            focusPolicy?.nativeTextEditingDidEnd()
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField,
                  let editor = field.currentEditor() as? NSTextView
            else { return }
            handleTextChange(field: field, editor: editor)
        }

        func handleTextChange(field: NSTextField, editor: NSTextView) {
            if !applyingAuthoritativeText, !editor.hasMarkedText(),
               focusPolicy?.focusOwnerState.decodedOwner?.ownsPrompt == true
            {
                if field.isEditable {
                    pendingCommittedQuery = (sessionID: searchState.sessionID, query: field.stringValue)
                }
                focusPolicy?.nativeTextEditingDidEnd()
                return
            }
            guard !applyingAuthoritativeText,
                  field.isEditable,
                  let sendAction,
                  !editor.hasMarkedText(),
                  let edit = searchState.recordQueryEdit(field.stringValue)
            else { return }

            sendAction(.query(sessionID: edit.sessionID, editSequence: edit.sequence, query: edit.query, flags: edit.flags))
        }

        func control(_ control: NSControl, textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange, replacementString: String?) -> Bool {
            let replacement = replacementString ?? ""
            let candidate = (textView.string as NSString).replacingCharacters(in: affectedCharRange, with: replacement)
            return SearchState.queryFitsWire(candidate)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            switch NSStringFromSelector(commandSelector) {
            case "insertNewline:", "insertNewlineIgnoringFieldEditor:":
                if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                    sendAction?(.previous)
                } else {
                    sendAction?(.next)
                }
                return true
            case "cancelOperation:":
                sendAction?(.dismiss)
                return true
            default:
                return false
            }
        }
    }
}

final class SearchNSTextField: NSTextField {
    override var mouseDownCanMoveWindow: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, let coordinator = delegate as? SearchQueryField.Coordinator else { return }
        coordinator.focusPolicy?.nativeResponderDidAttach(self, as: .searchQuery)
    }
}

/// Native single-line Replace editor identified by `SearchToolbar.isReplaceFieldResponder` for overlay handoff.
struct SearchReplaceField: NSViewRepresentable {
    @Environment(\.editorFocusPolicy) private var focusPolicy

    @Binding var text: String
    let style: InlineEditFieldStyle
    let onSubmit: () -> Void
    let onDismiss: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, style: style, onSubmit: onSubmit, onDismiss: onDismiss)
    }

    func makeNSView(context: Context) -> SearchReplaceNSTextField {
        let field = SearchReplaceNSTextField()
        field.setAccessibilityIdentifier("minga.search.replace")
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: Typography.Step.emphasis.rawValue)
        field.lineBreakMode = .byClipping
        field.isSelectable = true
        field.isEnabled = context.environment.isEnabled
        field.isEditable = context.environment.isEnabled
        field.placeholderString = "Replace"
        field.delegate = context.coordinator
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        context.coordinator.apply(style: style, to: field)
        context.coordinator.reconcile(field: field, text: text)
        context.coordinator.focusPolicy = focusPolicy
        return field
    }

    func updateNSView(_ field: SearchReplaceNSTextField, context: Context) {
        context.coordinator.text = $text
        context.coordinator.style = style
        context.coordinator.onSubmit = onSubmit
        context.coordinator.onDismiss = onDismiss
        context.coordinator.focusPolicy = focusPolicy
        field.isEnabled = context.environment.isEnabled
        field.isEditable = context.environment.isEnabled
        context.coordinator.apply(style: style, to: field)
        context.coordinator.reconcile(field: field, text: text)
    }

    static func dismantleNSView(_ field: SearchReplaceNSTextField, coordinator: Coordinator) {
        field.window?.endEditing(for: field)
        coordinator.focusPolicy?.nativeTextEditingDidEnd()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView field: SearchReplaceNSTextField, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? field.fittingSize.width, height: field.fittingSize.height)
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var text: Binding<String>
        var style: InlineEditFieldStyle
        var onSubmit: () -> Void
        var onDismiss: () -> Void
        weak var focusPolicy: (any EditorFocusControlling)?
        private var applyingAuthoritativeText = false
        private var pendingCommittedQuery: (sessionID: UInt32, query: String)?

        init(text: Binding<String>, style: InlineEditFieldStyle, onSubmit: @escaping () -> Void, onDismiss: @escaping () -> Void) {
            self.text = text
            self.style = style
            self.onSubmit = onSubmit
            self.onDismiss = onDismiss
        }

        func reconcile(field: NSTextField, text: String) {
            let editor = field.currentEditor() as? NSTextView
            guard editor?.hasMarkedText() != true, field.stringValue != text else { return }

            applyingAuthoritativeText = true
            let selection = editor?.selectedRange()
            field.stringValue = text
            if let editor, let selection {
                editor.string = text
                editor.setSelectedRange(SearchState.clampSelection(selection, to: text))
            }
            applyingAuthoritativeText = false
        }

        func apply(style: InlineEditFieldStyle, to field: NSTextField) {
            field.textColor = style.nsTextColor
            guard let editor = field.currentEditor() as? NSTextView else { return }
            style.apply(to: editor)
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            apply(style: style, to: field)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            focusPolicy?.nativeTextEditingDidEnd()
        }

        func controlTextDidChange(_ notification: Notification) {
            guard !applyingAuthoritativeText,
                  let field = notification.object as? NSTextField,
                  field.isEditable,
                  let editor = field.currentEditor() as? NSTextView,
                  !editor.hasMarkedText()
            else { return }
            text.wrappedValue = field.stringValue
            if focusPolicy?.focusOwnerState.decodedOwner?.ownsPrompt == true {
                focusPolicy?.nativeTextEditingDidEnd()
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            switch NSStringFromSelector(commandSelector) {
            case "insertNewline:", "insertNewlineIgnoringFieldEditor:":
                onSubmit()
                return true
            case "cancelOperation:":
                onDismiss()
                return true
            default:
                return false
            }
        }
    }
}

final class SearchReplaceNSTextField: NSTextField {
    override var mouseDownCanMoveWindow: Bool { false }
}
