import Foundation
import Testing

/// The app settles every frame through the shared Rust core, which alone decodes the BEAM's packets (#5957). MingaProtocol still holds Swift's decoder for the reference tests and the protocol test harness until #5959 deletes it, so nothing under `macos/Sources` may name it again: then that deletion touches no app code.
@Suite("The app never decodes protocol traffic in Swift")
struct SwiftDecoderGuardrailTests {
    /// The Swift decoder's entry points and the values it produces, and the Swift staging verdict the core no longer takes.
    private static let decoderSymbols = #"\b(decodeFrame|decodeCommands?|RenderCommand|DecodedFrame\w*|DecodedCommand|ProtocolDecodeError|FrameResourceWeight|FrameResourcePolicy|MingaSwiftFrameInput|PreparedFrameTransactionBuilder)\b"#

    @Test("no app source names the Swift decoder, its decoded values or Swift's staging verdict")
    func appSourcesNeverNameTheSwiftDecoder() throws {
        let macos = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath()
        let regex = try NSRegularExpression(pattern: Self.decoderSymbols)
        let sources = macos.appendingPathComponent("Sources")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var scanned = 0
        for case let file as URL in files where file.pathExtension == "swift" {
            scanned += 1
            let source = try String(contentsOf: file, encoding: .utf8)
            let range = NSRange(source.startIndex..., in: source)
            let names = regex.matches(in: source, range: range).compactMap { Range($0.range, in: source).map { String(source[$0]) } }
            let path = String(file.resolvingSymlinksInPath().path.dropFirst(macos.path.count + 1))
            #expect(names.isEmpty, "\(path) names the Swift decoder: \(Set(names).sorted()). Read the frame from the shared Rust core instead.")
        }
        #expect(scanned > 100, "the scan found only \(scanned) app sources; the path to macos/Sources is wrong")
    }
}
