import Foundation
import Testing

@Suite("Editor windows reach the core as wire bytes")
struct WindowWireGuardrailTests {
    /// A test or preview that hands Swift a hand-built window directly would show a window the shared Rust core never saw, so every one goes through `CoreFrameHarness` or `WindowWire`, which encode it. The Swift decoder's own tests live in the MingaProtocol package, outside these roots.
    @Test("no test or preview dispatches a hand-built editor window to Swift alone")
    func noSwiftOnlyWindowDispatch() throws {
        let macos = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath()
        let pattern = try NSRegularExpression(pattern: #"\.(dispatch|applyForTesting)\s*\(\s*\.(guiWindowContent|guiResidentSemantics)\b"#)
        var offenders: [String] = []
        for root in ["Sources", "Tests"] {
            let directory = macos.appendingPathComponent(root)
            let files = try #require(FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                let source = try String(contentsOf: file, encoding: .utf8)
                let count = pattern.numberOfMatches(in: source, range: NSRange(source.startIndex..., in: source))
                if count > 0 { offenders.append("\(file.path.dropFirst(macos.path.count + 1)): \(count)") }
            }
        }
        #expect(offenders.isEmpty, "Send the window through CoreFrameHarness or CommandDispatcher.deliver(_:): \(offenders)")
    }
}
