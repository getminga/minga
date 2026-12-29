import Foundation
@testable import MingaCore
import MingaProtocol
import MingaUI
import Testing

@Suite("Local startup reports")
struct StartupReportTests {
    private let report = StartupReport(environment: [
        "MINGA_GATEWAY_TOKEN": "synthetic-environment-canary",
        "MINGA_RANDOM_RELEASE_COOKIE": "1"
    ])

    private func draft(_ lines: [String], reason: String = "Exit 1") -> String {
        let output = StartupOutput(environment: [:])
        for line in lines { output.append(line) }
        return report.draft(reason: reason, output: output.snapshot, version: "2.3", build: "41", system: "26.2")
    }

    @Test("known secrets never enter a report or pass the final local check", arguments: [
        "RELEASE_COOKIE=canary", "MINGA_COOKIE='canary'", "MINGA_GATEWAY_TOKEN = canary",
        "MINGA_LAUNCH_NONCE=canary", "-setcookie canary", "cookie: :canary",
        #"%{cookie: :"a space and a comma,canary"}"#, #"{:cookie, :"canary"}"#,
        #"{"cookie":"canary"}"#, #"%{"cookie" => "canary"}"#, #"{\"cookie\":\"canary\"}"#,
        #"{"OPENAI_API_KEY":"canary"}"#, "ANTHROPIC_API_KEY=canary", "GOOGLE_API_KEY=canary",
        "x-api-key: canary", "apiKey: canary", "Authorization: Bearer canary", "bearer canary",
        "sk-proj-canary123456789", "synthetic-environment-canary", "cookie:\n  :canary"
    ])
    func secret(_ secret: String) {
        let text = draft([secret, "    config.ex:42"], reason: "Connection error: " + secret)
        #expect(!text.contains("canary"))
        #expect(text.contains("config.ex:42"))
        #expect(report.review("Reproduced with " + secret) == .credential)
        guard case .ready = report.review(text) else { Issue.record("Sanitized draft should be usable"); return }
    }

    @Test("a clipped protocol preview cannot disclose the prefix of an unlabelled credential")
    func clippedPreview() {
        let text = draft([], reason: "Not a frame. The output began: \"synthetic-environ…\"")
        #expect(text.contains("Not a frame."))
        #expect(!text.contains("synthetic-environ"))
    }

    @Test("the issue form round trips the reviewed UTF-8 body without query injection")
    func reviewedBody() throws {
        let body = draft(["** (RuntimeError) missing", "    settings.ex:42"]) + "\n?title=#&+%=;/: ü 改行\r\nend"
        #expect(body.contains("Minga 2.3 (41) · macOS 26.2"))
        #expect(body.contains("Exit 1"))
        #expect(body.contains("Steps to reproduce:"))
        guard case .ready(let url) = report.review(body) else { Issue.record("Valid review refused"); return }
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(components.scheme == "https")
        #expect(components.host == "github.com")
        #expect(components.path == "/getminga/minga/issues/new")
        #expect(components.fragment == nil)
        #expect(components.queryItems?.map(\.name) == ["title", "body"])
        #expect(components.queryItems?.last?.value == body)
        #expect(url.absoluteString.contains("%2B"))
    }

    @Test("the 7000 byte cap applies to the entire encoded URL", arguments: ["ascii", "é中\n+&%#=?"])
    func encodedLimit(seed: String) {
        guard case .ready(let url) = report.review(seed) else { Issue.record("Seed refused"); return }
        let exact = seed + String(repeating: "a", count: 7000 - url.absoluteString.utf8.count)
        for size in [6999, 7000] {
            let body = String(exact.dropLast(7000 - size))
            guard case .ready(let reviewed) = report.review(body) else { Issue.record("Refused \(size) bytes"); return }
            #expect(reviewed.absoluteString.utf8.count == size)
        }
        #expect(report.review(exact + "a") == .tooLong)
        #expect(report.review(String(exact.dropLast()) + "é") == .tooLong)
    }

    @Test("initial excerpt counts encoded bytes, redacts before trimming and marks omissions")
    func excerpt() {
        let lines = ["oldest", "MINGA_COOKIE=" + String(repeating: "canary", count: 1200),
                     String(repeating: "é+", count: 820), "    trace.ex:123"]
        let text = draft(lines)
        #expect(text.contains("[Earlier output omitted]"))
        #expect(!text.contains("oldest"))
        #expect(!text.contains("canary"))
        #expect(text.hasSuffix("trace.ex:123"))
        guard case .ready(let url) = report.review(text) else { Issue.record("Excerpt should fit"); return }
        #expect((6995...7000).contains(url.absoluteString.utf8.count))
        #expect(draft([]).contains("No startup output."))
    }
}

@Suite("Native startup output")
struct StartupOutputTests {
    @Test("only readable files written by the current attempt are offered")
    func logOwnership() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("minga.log")
        try "older launch".write(to: file, atomically: true, encoding: .utf8)
        let output = StartupOutput(environment: [:])
        #expect(CoreOutputLog(url: file.appendingPathComponent("invalid")) == nil)
        #expect(output.snapshot.fullLog == nil)
        let log = try #require(CoreOutputLog(url: file))
        #expect(output.snapshot.fullLog == nil)
        try #require(log.append("current"))
        output.append("current")
        output.recordWrite(log.destination)
        #expect(output.snapshot.fullLog == file)
        #expect(output.snapshot.text == "current")
        try FileManager.default.setAttributes([.posixPermissions: 0o200], ofItemAtPath: file.path)
        #expect(output.snapshot.fullLog == nil)
        try FileManager.default.removeItem(at: file)
        #expect(output.snapshot.fullLog == nil)
        try "unrelated replacement".write(to: file, atomically: true, encoding: .utf8)
        #expect(output.snapshot.fullLog == nil)
    }

    @Test("a busy child retains only a bounded tail, and a retry never sees that tail")
    func boundedTail() {
        let output = StartupOutput(environment: [:])
        for n in 0..<2500 { output.append("entry \(n)" + String(repeating: "x", count: 100)) }
        let last = output.snapshot
        #expect(last.omittedPrefix)
        #expect(last.text.utf8.count <= StartupOutput.byteLimit)
        #expect(last.text.contains("entry 2499"))
        #expect(!last.text.contains("entry 0"))
        let retry = StartupOutput(environment: [:])
        retry.append("new")
        output.append("late")
        #expect(retry.snapshot.text == "new")
        #expect(output.snapshot.text.hasSuffix("late"))
    }

    @Test("unterminated output outlives the disk line limit without leaking a severed secret")
    func longLines() {
        let output = StartupOutput(environment: [:])
        var lines = CoreOutputLines(startup: output)
        var disk: [String] = []
        lines.consume(Data(("MINGA_COOKIE=" + String(repeating: "a", count: StartupOutput.byteLimit)).utf8)) { disk.append($0) }
        lines.consume(Data("canary\nMINGA_STARTUP_COMPILE\t{\"name\":\"not-for-report\"}\n".utf8)) { disk.append($0) }
        lines.consume(Data((String(repeating: "x", count: 1200) + " trace.ex:123").utf8)) { disk.append($0) }
        lines.finish { disk.append($0) }
        #expect(disk.first?.hasSuffix("…") == true)
        let snapshot = output.snapshot
        #expect(snapshot.omittedPrefix)
        #expect(snapshot.text.contains("canary"))
        #expect(snapshot.text.hasSuffix("trace.ex:123"))
        #expect(!snapshot.text.contains("not-for-report"))
        let report = output.report.draft(reason: "Exit", output: snapshot, version: "1", build: "2", system: "3")
        #expect(!report.contains("canary"))
        #expect(report.contains("trace.ex:123"))
        #expect(report.contains("[Earlier output omitted]"))
    }

    @MainActor @Test("bundled fallback agrees with every documented Frappé role")
    func frappeRoles() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let table = try String(contentsOf: root.appendingPathComponent("docs/design/themes.md"), encoding: .utf8)
        for role in ColorRole.allCases {
            let rgb = String(format: "%06X", BundledFrappe.rgb(role))
            #expect(table.contains("| \(role.id) | `#\(rgb)`"), "Frappé role \(role.id)")
        }
    }
}
