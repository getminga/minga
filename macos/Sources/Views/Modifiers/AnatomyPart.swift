import AppKit
import SwiftUI

/// Names a view after its part in `docs/design/anatomy.md`, so the storyboard renderer can measure it.
///
/// Without a recorder in the view's environment the modifier changes nothing. Storyboard and driven windows supply their own recorder. The view then uses the part name as its accessibility identifier and reports its frame in window points, its text and, for a text part, its first baseline.
///
/// Name parts `<surface>.<part>` with the anatomy's words, for example `whichKey.entryKey` or `modeline.segment`.
extension View {
    /// Tags this view as one instance of an anatomy part. Pass `text` for a part that shows text, and the
    /// typography step it is set in, so the recorder can place its baseline.
    public func anatomyPart(_ name: String, text: String? = nil, font: Typography.Step? = nil,
                            monospaced: Bool = false, enabled: Bool = true) -> some View {
        modifier(AnatomyPartModifier(name: name, text: text, font: font, monospaced: monospaced, enabled: enabled))
    }
}

/// One measured instance of an anatomy part, in window points with a top-left origin.
public struct AnatomyPartFrame: Sendable, Equatable {
    public let name: String
    public let frame: CGRect
    public let text: String?
    /// The first text baseline, in window points, when the part shows text in a known step.
    public let baseline: CGFloat?
}

private struct AnatomyPartRecorderKey: EnvironmentKey {
    static let defaultValue: AnatomyPartRecorder? = nil
}

package extension EnvironmentValues {
    var anatomyPartRecorder: AnatomyPartRecorder? {
        get { self[AnatomyPartRecorderKey.self] }
        set { self[AnatomyPartRecorderKey.self] = newValue }
    }
}

/// Collects part frames for one mounted view hierarchy.
@MainActor
public final class AnatomyPartRecorder {
    private var parts: [UUID: AnatomyPartFrame] = [:]

    public init() {}

    /// Every instance that is on screen now, top to bottom, then leading to trailing, then by name.
    public var frames: [AnatomyPartFrame] {
        parts.values.sorted {
            ($0.frame.minY, $0.frame.minX, $0.name) < ($1.frame.minY, $1.frame.minX, $1.name)
        }
    }

    func record(_ id: UUID, _ frame: AnatomyPartFrame) { parts[id] = frame }

    func recordText(_ id: UUID, _ text: String?) {
        guard let part = parts[id] else { return }
        parts[id] = AnatomyPartFrame(name: part.name, frame: part.frame, text: text, baseline: part.baseline)
    }

    func forget(_ id: UUID) { parts[id] = nil }
}

private struct AnatomyPartModifier: ViewModifier {
    let name: String
    let text: String?
    let font: Typography.Step?
    let monospaced: Bool
    let enabled: Bool
    @Environment(\.anatomyPartRecorder) private var recorder
    @State private var id = UUID()

    /// A single-line Text frame starts at the line top, so its first baseline sits one ascender below it.
    private func baseline(in frame: CGRect) -> CGFloat? {
        guard let font else { return nil }
        let face = monospaced
            ? NSFont.monospacedSystemFont(ofSize: font.rawValue, weight: .regular)
            : NSFont.systemFont(ofSize: font.rawValue)
        return frame.minY + face.ascender
    }

    func body(content: Content) -> some View {
        if enabled, let recorder {
            content
                .accessibilityIdentifier(name)
                .onGeometryChange(for: CGRect.self) { proxy in
                    proxy.frame(in: .global)
                } action: { frame in
                    recorder.record(id, AnatomyPartFrame(name: name, frame: frame, text: text, baseline: baseline(in: frame)))
                }
                .onChange(of: text) { _, text in recorder.recordText(id, text) }
                .onDisappear { recorder.forget(id) }
        } else {
            content
        }
    }
}
