/// Shared read-only Markdown documentation line types and AppKit text view kept for `CompletionState` and `CompletionOverlay`.

import AppKit
import SwiftUI
import MingaProtocol

/// A styled text segment for rendering in completion documentation.
public struct HoverSegment: Identifiable {
    public init(id: Int, style: Wire.HoverStyle, fgColor: UInt32? = nil, flags: UInt8, text: String, linkID: UInt16? = nil) {
        self.id = id
        self.style = style
        self.fgColor = fgColor
        self.flags = flags
        self.linkID = linkID
        self.text = text
    }
    public let id: Int
    public let style: Wire.HoverStyle
    public let fgColor: UInt32?
    public let flags: UInt8
    public let linkID: UInt16?
    public let text: String
}

/// A line of styled documentation content with its block type.
public struct HoverLine: Identifiable {
    public init(id: Int, lineType: Wire.HoverLineType, segments: [HoverSegment]) {
        self.id = id
        self.lineType = lineType
        self.segments = segments
    }
    public let id: Int
    public let lineType: Wire.HoverLineType
    public let segments: [HoverSegment]

    /// Gives wire lines the stable identities documentation views need.
    public static func lines(from rawLines: [Wire.HoverLine]) -> [HoverLine] {
        var segmentID = 0
        return rawLines.enumerated().map { index, line in
            let segments = line.segments.map { segment in
                defer { segmentID += 1 }
                return HoverSegment(id: segmentID, style: segment.style, fgColor: segment.fgColor, flags: segment.flags, text: segment.text, linkID: segment.linkID)
            }
            return HoverLine(id: index, lineType: line.lineType, segments: segments)
        }
    }
}

/// Presentation value for styled documentation lines outside a popover card (such as completion documentation).
public struct HoverPopupContent {
    fileprivate init(lines: [HoverLine]) {
        self.lines = lines
    }

    /// Styled lines drawn outside a hover popup, such as completion documentation.
    static func document(lines: [HoverLine]) -> HoverPopupContent {
        HoverPopupContent(lines: lines)
    }

    public let lines: [HoverLine]
}

/// AppKit read-only documentation view used by `CompletionOverlay`.
struct HoverSelectableDocument: NSViewRepresentable {
    let content: HoverPopupContent
    let theme: ThemeColors
    let maximumWidth: CGFloat
    var selectable = false

    @Environment(\.editorFocusPolicy) private var focusPolicy

    func makeNSView(context: Context) -> HoverDocumentTextView {
        let view = HoverDocumentTextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isSelectable = selectable
        view.isRichText = true
        view.drawsBackground = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.heightTracksTextView = false
        view.delegate = view
        return view
    }

    func updateNSView(_ view: HoverDocumentTextView, context: Context) {
        let foreground = NSColor(theme.popupFg)
        view.focusPolicy = focusPolicy
        view.markerColor = NSColor(theme.popupBorder)
        let built = document(foreground: foreground)
        view.fillsAvailableWidth = built.hasRule
        view.install(built.text)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: HoverDocumentTextView, context: Context) -> CGSize? {
        guard let container = view.textContainer, let layout = view.layoutManager else { return nil }
        func measure(width: CGFloat) -> CGRect {
            container.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            layout.ensureLayout(for: container)
            return layout.usedRect(for: container)
        }

        let limit = max(1, min(proposal.width ?? maximumWidth, maximumWidth))
        let available = measure(width: limit)
        let width = view.fillsAvailableWidth ? limit : max(1, min(limit, ceil(available.maxX)))
        let height = width == limit ? available.height : measure(width: width).height
        return CGSize(width: width, height: ceil(height))
    }

    static func dismantleNSView(_ view: HoverDocumentTextView, coordinator: ()) {
        view.focusPolicy?.nativeTextEditingDidEnd()
    }

    func document(foreground: NSColor) -> (text: NSAttributedString, hasRule: Bool) {
        let value = NSMutableAttributedString(string: "")
        var hasRule = false
        let lines = content.lines
        for index in lines.indices {
            let line = lines[index]
            let start = value.length
            if line.lineType != .empty && line.lineType != .rule {
                for span in line.segments {
                    var attributes: [NSAttributedString.Key: Any] = [.font: font(span), .foregroundColor: foreground]
                    if span.style == .syntaxHighlighted {
                        if let rgb = span.fgColor {
                            attributes[.foregroundColor] = NSColor(
                                red: CGFloat((rgb >> 16) & 255) / 255,
                                green: CGFloat((rgb >> 8) & 255) / 255,
                                blue: CGFloat(rgb & 255) / 255, alpha: 1)
                        }
                        if span.flags & 4 != 0 { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                    }
                    value.append(NSAttributedString(string: span.text, attributes: attributes))
                }
            }
            if lines.index(after: index) < lines.endIndex || line.lineType == .rule || line.lineType == .empty {
                value.append(NSAttributedString(string: "\n", attributes: [.font: font(line.segments.last)]))
            }
            let range = NSRange(location: start, length: value.length - start)
            guard range.length > 0 else { continue }
            let paragraph = NSMutableParagraphStyle()
            paragraph.paragraphSpacing = Spacing.hairline
            switch line.lineType {
            case .empty:
                paragraph.minimumLineHeight = Spacing.sm
                paragraph.maximumLineHeight = Spacing.sm
            case .rule:
                hasRule = true
                paragraph.minimumLineHeight = 2 * Spacing.xs + 1
                paragraph.maximumLineHeight = paragraph.minimumLineHeight
                value.addAttribute(.docRule, value: true, range: range)
            case .blockquote:
                paragraph.firstLineHeadIndent = Spacing.md + 3
                paragraph.headIndent = paragraph.firstLineHeadIndent
                value.addAttribute(.docQuote, value: true, range: range)
            case .code, .codeHeader:
                paragraph.firstLineHeadIndent = Spacing.md
                paragraph.headIndent = Spacing.md
            default:
                break
            }
            value.addAttribute(.paragraphStyle, value: paragraph, range: range)
        }
        return (value, hasRule)
    }

    private func font(_ span: HoverSegment?) -> NSFont {
        let emphasis = Typography.Step.emphasis.rawValue
        switch span?.style {
        case .bold, .header3, .selectedLink:
            return NSFont.systemFont(ofSize: emphasis, weight: .semibold)
        case .italic:
            return NSFontManager.shared.convert(NSFont.systemFont(ofSize: emphasis), toHaveTrait: .italicFontMask)
        case .boldItalic:
            return NSFontManager.shared.convert(NSFont.systemFont(ofSize: emphasis, weight: .semibold), toHaveTrait: .italicFontMask)
        case .code, .codeBlock, .codeContent:
            return NSFont.monospacedSystemFont(ofSize: Typography.Step.body.rawValue, weight: .regular)
        case .syntaxHighlighted:
            let flags = span?.flags ?? 0
            let font = NSFont.monospacedSystemFont(ofSize: Typography.Step.body.rawValue, weight: flags & 1 != 0 ? .semibold : .regular)
            return flags & 2 != 0 ? NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) : font
        case .header1:
            return NSFont.systemFont(ofSize: Typography.Step.heading.rawValue, weight: .bold)
        case .header2:
            return NSFont.systemFont(ofSize: Typography.Step.title.rawValue, weight: .bold)
        default:
            return NSFont.systemFont(ofSize: emphasis)
        }
    }
}

private extension NSAttributedString.Key {
    static let docQuote = Self("MingaDocQuote")
    static let docRule = Self("MingaDocRule")
}

/// Shared read-only `NSTextView` class for documentation and popover card selection.
final class HoverDocumentTextView: NSTextView, NSTextViewDelegate {
    weak var focusPolicy: (any EditorFocusControlling)?
    var markerColor: NSColor = .secondaryLabelColor
    var fillsAvailableWidth = false

    func install(_ document: NSAttributedString) {
        guard let storage = textStorage else { return }
        if !storage.string.utf16.elementsEqual(document.string.utf16) || !storage.isEqual(to: document) {
            storage.setAttributedString(document)
        }
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let storage = textStorage, let layout = layoutManager, let container = textContainer else { return }
        let glyphs = layout.glyphRange(forBoundingRect: rect, in: container)
        let characters = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let text = storage.string as NSString
        var index = characters.location
        while index < NSMaxRange(characters) {
            let paragraph = text.paragraphRange(for: NSRange(location: index, length: 0))
            index = NSMaxRange(paragraph)
            let quote = storage.attribute(.docQuote, at: paragraph.location, effectiveRange: nil) != nil
            let rule = storage.attribute(.docRule, at: paragraph.location, effectiveRange: nil) != nil
            guard quote || rule else { continue }
            let glyphs = layout.glyphRange(forCharacterRange: paragraph, actualCharacterRange: nil)
            guard glyphs.length > 0 else { continue }
            if quote {
                let bounds = layout.boundingRect(forGlyphRange: glyphs, in: container)
                markerColor.withAlphaComponent(0.5).setFill()
                NSRect(x: 0, y: bounds.minY, width: 3, height: bounds.height).fill()
            } else {
                let bounds = layout.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil)
                markerColor.withAlphaComponent(0.3).setFill()
                NSRect(x: 0, y: bounds.midY, width: self.bounds.width, height: 1).fill()
            }
        }
    }
}
