import Foundation
import Testing

@Suite("Editor windows reach the core as wire bytes")
struct WindowWireGuardrailTests {
    /// A test or preview that hands Swift a hand-built window or window update directly would show rows the shared Rust core never saw, so every one goes through `CoreFrameHarness` or `WindowWire`, which encode it. The Swift decoder's own tests live in the MingaProtocol package, outside these roots.
    @Test("no test or preview dispatches a hand-built editor window or window update to Swift alone")
    func noSwiftOnlyWindowDispatch() throws {
        let offenders = try matches(
            #"\.(dispatch|applyForTesting)\s*\(\s*\.(guiWindowContent|guiWindowRowsDelta|guiWindowViewportDelta|guiWindowOverlayDelta|guiResidentSemantics)\b"#,
            in: ["Sources", "Tests"]
        )
        #expect(offenders.isEmpty, "Send the window through CoreFrameHarness or CommandDispatcher.deliver(_:): \(offenders)")
    }

    /// A test that writes a window into `GUIState` directly gives Swift a window the core never committed; it commits a frame through the harness instead.
    @Test("no test writes an editor window into GUIState directly")
    func noDirectWindowWrites() throws {
        let offenders = try matches(#"\.windowContents\[[^\]]*\]\s*=[^=]"#, in: ["Tests"])
        #expect(offenders.isEmpty, "Commit the window through CoreFrameHarness instead: \(offenders)")
    }

    /// The `macos/` files under `roots` that match `pattern`, with how many times each does.
    private func matches(_ pattern: String, in roots: [String]) throws -> [String] {
        let macos = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath()
        let regex = try NSRegularExpression(pattern: pattern)
        var offenders: [String] = []
        for root in roots {
            let directory = macos.appendingPathComponent(root)
            let files = try #require(FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                let source = try String(contentsOf: file, encoding: .utf8)
                let count = regex.numberOfMatches(in: source, range: NSRange(source.startIndex..., in: source))
                if count > 0 { offenders.append("\(file.path.dropFirst(macos.path.count + 1)): \(count)") }
            }
        }
        return offenders
    }
}
