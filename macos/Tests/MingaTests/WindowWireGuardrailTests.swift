import Foundation
import Testing

@Suite("Editor windows reach the core as wire bytes")
struct WindowWireGuardrailTests {
    /// A way of handing Swift an editor window or window update that the shared Rust core never reads.
    private struct Bypass {
        let name: String
        let pattern: String
        let roots: [String]
    }

    private static let bypasses: [Bypass] = [
        Bypass(
            name: "hand-built window command",
            pattern: #"\.(dispatch|applyForTesting)\s*\(\s*\.(guiWindowContent|guiWindowRowsDelta|guiWindowViewportDelta|guiWindowOverlayDelta|guiResidentSemantics)\b"#,
            roots: ["Sources", "Tests"]
        ),
        Bypass(name: "keyed windowContents write", pattern: #"\.windowContents\[[^\]]*\]\s*=[^=]"#, roots: ["Tests"]),
        Bypass(name: "whole windowContents assignment", pattern: #"\.windowContents\s*=[^=]"#, roots: ["Tests"]),
        Bypass(name: "GUIState seeded with windows", pattern: #"GUIState\(\s*windowContents:\s*\[\s*[^\]\s:]"#, roots: ["Tests"]),
        Bypass(name: "applyForTesting of a command variable", pattern: #"applyForTesting\(\s*[a-z]\w*\s*\)"#, roots: ["Tests"]),
    ]

    /// Sites that keep a bypass on purpose: the exact count per file and why. Each is named in the PR that moves the renderer onto the core's snapshot (#5941).
    private static let permitted: [(path: String, bypass: String, count: Int, reason: String)] = [
        ("Tests/MingaTests/GUIFrameSwiftUIInvalidationTests.swift", "GUIState seeded with windows", 1, "Tests GUIState's own observation backings, with no frame or renderer involved"),
        ("Tests/MingaTests/GUIFrameSwiftUIInvalidationTests.swift", "whole windowContents assignment", 2, "Replaces GUIState's backing directly to test which observers it wakes"),
        ("Tests/MingaTests/GUIFrameRoutingAndMetricsTests.swift", "GUIState seeded with windows", 1, "Tests that shell updates leave GUIState's window storage shared, with no frame involved"),
        ("Tests/MingaTests/ConformanceTranscriptTests.swift", "applyForTesting of a command variable", 1, "Applies commands decoded from recorded BEAM bytes for the non-focus conformance replay"),
    ]

    /// A test or preview that hands Swift a hand-built window or window update directly would show rows the shared Rust core never saw, so every one goes through `CoreFrameHarness` or `WindowWire`, which encode it. The Swift decoder's own tests live in the MingaProtocol package, outside these roots.
    @Test("no test or preview gives Swift an editor window or window update the core never read")
    func noSwiftOnlyWindows() throws {
        let macos = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath()
        var seen: [String: [String: Int]] = [:]
        for bypass in Self.bypasses {
            let regex = try NSRegularExpression(pattern: bypass.pattern)
            for root in bypass.roots {
                let files = try #require(FileManager.default.enumerator(at: macos.appendingPathComponent(root), includingPropertiesForKeys: nil))
                for case let file as URL in files where file.pathExtension == "swift" {
                    let source = try String(contentsOf: file, encoding: .utf8)
                    let count = regex.numberOfMatches(in: source, range: NSRange(source.startIndex..., in: source))
                    guard count > 0 else { continue }
                    let path = String(file.resolvingSymlinksInPath().path.dropFirst(macos.path.count + 1))
                    seen[path, default: [:]][bypass.name] = count
                    let site = Self.permitted.first { $0.path == path && $0.bypass == bypass.name }
                    #expect(site != nil, "\(path) has \(count) \(bypass.name): send the window through CoreFrameHarness or CommandDispatcher.deliver(_:)")
                    if let site { #expect(count == site.count, "\(path) changed its \(bypass.name) count to \(count)") }
                }
            }
        }
        for site in Self.permitted {
            #expect(!site.reason.isEmpty)
            #expect(seen[site.path]?[site.bypass] == site.count, "Stale exemption: \(site.path) \(site.bypass)")
        }
    }
}
