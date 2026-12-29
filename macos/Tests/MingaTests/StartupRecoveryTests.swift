import AppKit
@testable import MingaCore
import MingaProtocol
import MingaUI
import SwiftUI
import Testing

@Suite("Local startup reports")
struct StartupReportTests {
    private let report = StartupReport(environment: [
        "MINGA_GATEWAY_TOKEN": "synthetic-environment-canary",
        "MINGA_RANDOM_RELEASE_COOKIE": "1"
    ])

    private func draft(_ lines: [String], reason: String = "Exit 1") -> String {
        let output = StartupOutput(environment: [:])
        var stream = CoreOutputLines(startup: output)
        for line in lines { stream.consume(Data((line + "\n").utf8)) { _ in } }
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

    @Test("short reads and clipped previews both omit unlabelled credential fragments", arguments: ["synthetic-environ", "synthetic-environ…"])
    func clippedPreview(_ fragment: String) {
        let text = draft([], reason: "Not a frame. The output began: \"\(fragment)\"")
        #expect(text.contains("Not a frame."))
        #expect(!text.contains("synthetic-environ"))
    }

    @Test("saved provider fields are private even when the key has no distinctive prefix",
          arguments: ["anthropic", "openai", "google", "openrouter", "groq", "mistral", "deepseek"])
    func provider(_ name: String) {
        let field = "\"\(name)\": \"synthetic-bare-canary\""
        let output = StartupOutput(environment: [:])
        var stream = CoreOutputLines(startup: output)
        stream.consume(Data("{\(field)}\ntrace.ex:123\n".utf8)) { _ in }
        let report = output.report
        let text = report.draft(reason: "Exit", output: output.snapshot, version: "1", build: "2", system: "3")
        #expect(!text.contains("synthetic-bare-canary"))
        #expect(text.contains("trace.ex:123"))
        #expect(report.review("reproduce: " + field) == .credential)
        #expect(report.review(text + "\nreproduce: synthetic-bare-canary") == .credential)
        guard case .ready = report.review(text) else { Issue.record("Redacted draft should be usable"); return }
    }

    @Test("late output protects bare copies even after eviction, not across attempts", arguments: [
        #"MINGA_COOKIE='synthetic-bare-canary'"#, #"OPENAI_API_KEY=synthetic-bare-canary"#,
        #"{\"cookie\":\"synthetic-bare-canary\"}"#, #"Authorization: Bearer synthetic-bare-canary"#,
        #"-setcookie synthetic-bare-canary"#, #"{"openai": "other", "google": "synthetic-bare-canary"}"#
    ])
    func lateCredential(_ field: String) {
        let output = StartupOutput(environment: [:])
        let report = output.report
        var lines = CoreOutputLines(startup: output)
        lines.consume(Data("trace.ex:42\nsynthetic-bare-canary\n".utf8)) { _ in }
        let draft = report.draft(reason: "Exit", output: output.snapshot, version: "1", build: "2", system: "3")
        guard case .ready = report.review(draft) else { Issue.record("Unexpected block before recognition"); return }
        lines.consume(Data((field + "\n").utf8)) { _ in }
        #expect(report.review(draft) == .credential)
        let replacement = report.draft(reason: "Exit", output: output.snapshot, version: "1", build: "2", system: "3")
        #expect(!replacement.contains("synthetic-bare-canary"))
        #expect(replacement.contains("trace.ex:42"))
        lines.consume(Data(String(repeating: "trace.ex:42\n", count: 1024).utf8)) { _ in }
        #expect(!output.snapshot.text.contains("synthetic-bare-canary"))
        #expect(report.review(draft) == .credential)
        guard case .ready = StartupOutput(environment: [:]).report.review(draft) else { Issue.record("Leaked across retry"); return }
    }

    @Test("a copied shell value excludes operators unless they are quoted",
          arguments: [";", "&&", "||", "|", ">", "<", ")"])
    func shellValue(_ separator: String) {
        let output = StartupOutput(environment: [:])
        var lines = CoreOutputLines(startup: output)
        let quoted = "synthetic\(separator)quoted"
        lines.consume(Data("MINGA_COOKIE=synthetic-cookie\(separator) next\nRELEASE_COOKIE='\(quoted)'\n".utf8)) { _ in }
        #expect(output.report.review("copied: synthetic-cookie") == .credential)
        #expect(output.report.review("copied: \(quoted)") == .credential)
        guard case .ready = output.report.review("synthetic example") else { Issue.record("Truncated a quoted value"); return }
    }

    @Test("the credential bound fails closed rather than forgetting a copied value")
    func saturated() {
        let output = StartupOutput(environment: [:])
        var lines = CoreOutputLines(startup: output)
        for i in 0...1024 { lines.consume(Data("MINGA_COOKIE=synthetic-\(i)\n".utf8)) { _ in } }
        #expect(output.report.review("synthetic-0") == .unverified)
        #expect(output.report.review("synthetic-1024") == .unverified)
    }

    @Test("a pending value survives the other stream and eviction of its label", arguments: [1, 1024])
    func interleaved(_ intervening: Int) {
        let output = StartupOutput(environment: [:])
        var stderr = CoreOutputLines(startup: output)
        var stdout = CoreOutputLines(startup: output)
        stderr.consume(Data("cookie:\n".utf8)) { _ in }
        stdout.consume(Data(String(repeating: "ordinary line\n", count: intervening).utf8)) { _ in }
        stderr.consume(Data("  :synthetic_cookie_canary\n".utf8)) { _ in }
        stdout.consume(Data("\"mistral\":\n".utf8)) { _ in }
        stderr.consume(Data("trace.ex:42\n".utf8)) { _ in }
        stdout.consume(Data("  \"synthetic_provider_canary\"".utf8)) { _ in }
        stdout.finish { _ in }
        let local = output.snapshot
        #expect(local.omittedPrefix == (intervening == 1024))
        #expect(local.text.contains("synthetic_cookie_canary"))
        #expect(local.text.contains("synthetic_provider_canary"))
        let text = report.draft(reason: "Exit", output: local, version: "1", build: "2", system: "3")
        #expect(!text.contains("canary"))
        #expect(text.contains("trace.ex:42"))
        #expect(text.contains("ordinary line"))
        #expect(output.report.review("copied: synthetic_cookie_canary") == .credential)
        #expect(output.report.review("copied: synthetic_provider_canary") == .credential)
    }

    @Test("a name split from its separator keeps source-stream context across eviction",
          arguments: ["mistral", "cookie", "MINGA_LAUNCH_NONCE", "api_key"], [false, true])
    func splitField(_ name: String, _ separateValue: Bool) {
        let output = StartupOutput(environment: [:])
        var stderr = CoreOutputLines(startup: output)
        var stdout = CoreOutputLines(startup: output)
        let field = "{\"\(name)\"\n"
        let value = "  \"synthetic-bare-canary\"}"
        stderr.consume(Data(field.utf8)) { _ in }
        stdout.consume(Data(String(repeating: "ordinary output\n", count: 1024).utf8)) { _ in }
        stderr.consume(Data("   \n  :".utf8)) { _ in }
        if separateValue {
            stderr.consume(Data("\n".utf8)) { _ in }
            stdout.consume(Data("interleaved output\n".utf8)) { _ in }
        }
        stderr.consume(Data((value + "\ntrace.ex:42\n").utf8)) { _ in }
        let local = output.snapshot
        #expect(local.omittedPrefix)
        #expect(local.text.contains("synthetic-bare-canary"))
        let text = report.draft(reason: "Exit", output: local, version: "1", build: "2", system: "3")
        #expect(!text.contains("canary"))
        #expect(text.contains("ordinary output"))
        #expect(text.contains("trace.ex:42"))
        if separateValue { #expect(text.contains("interleaved output")) }
        #expect(report.review(field + (separateValue ? ":\n" : ":") + value) == .credential)
        #expect(output.report.review(text + " synthetic-bare-canary") == .credential)
    }

    @Test("a standalone provider name does not hide a later diagnostic")
    func ordinaryName() {
        let text = draft(["Selected \"mistral\"", "Config.load failed", ":missing_settings",
                          "A reference to cookie", "trace.ex:42"])
        #expect(text.contains("Selected \"mistral\"\nConfig.load failed\n:missing_settings"))
        #expect(text.contains("A reference to cookie\ntrace.ex:42"))
        guard case .ready = report.review(text) else { Issue.record("Ordinary output must be reviewable"); return }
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

@Suite("Startup text readability")
@MainActor
struct StartupViewportTests {
    private func withDocument(_ text: String, editable: Bool = false, appearance: NSAppearance.Name = .aqua,
                              check: (StartupText.ScrollView, StartupText.Document) throws -> Void) throws {
        _ = NSApplication.shared
        let frame = NSRect(x: -20_000, y: -20_000, width: 656, height: 251)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: appearance)
        let host = NSHostingView(rootView: StartupText(text: .constant(text), editable: editable, active: true, editing: StartupEditing()))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: frame.size)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let document = try #require(window.firstResponder as? StartupText.Document)
        let scroll = try #require(document.enclosingScrollView as? StartupText.ScrollView)
        try check(scroll, document)
    }

    @Test("the full final line and bottom inset survive initial layout, rewrap and late output")
    func tail() throws {
        let text = String(repeating: "a startup line long enough to wrap in the narrow log\n", count: 1000) + "initial"
        try withDocument(text) { scroll, view in
            let window = try #require(view.window)
            @MainActor func checkTail() {
                scroll.layoutSubtreeIfNeeded()
                let last = (view.string as NSString).lineRange(for: NSRange(location: view.string.utf16.count - 1, length: 1))
                let line = view.firstRect(forCharacterRange: last, actualRange: nil)
                let visible = window.convertToScreen(view.convert(view.visibleRect, to: nil))
                #expect(!line.isEmpty && visible.contains(line))
                #expect(line.minY - visible.minY >= Spacing.lg)
                #expect(scroll.verticalScroller?.doubleValue == 1)
            }
            checkTail()
            scroll.setFrameSize(NSSize(width: 344, height: 238))
            checkTail()
            scroll.updateLog(text + "\n" + String(repeating: "more output\n", count: 20) + "late final line", start: 0)
            checkTail()
        }
    }

    @Test("a reader or selection stays anchored across eviction of wrapped Unicode records", arguments: [true, false])
    func readEarlier(select: Bool) throws {
        let output = StartupOutput(environment: [:])
        var stream = CoreOutputLines(startup: output)
        for index in 0..<1024 {
            stream.consume(Data("record \(index): 𝄞 wrapped line of ordinary text and context\n".utf8)) { _ in }
        }
        try withDocument(output.snapshot.text) { scroll, view in
            scroll.setFrameSize(NSSize(width: 344, height: 238))
            scroll.layoutSubtreeIfNeeded()
            scroll.contentView.scroll(to: NSPoint(x: 0, y: view.bounds.height / 2))
            let original = (view.string as NSString).substring(with: view.accessibilityVisibleCharacterRange())
            if select {
                view.setSelectedRange((view.string as NSString).range(of: "record 514: 𝄞"))
            }
            stream.consume(Data(String(repeating: "another line\n", count: 32).utf8)) { _ in }
            let next = output.snapshot
            scroll.updateLog(next.text, start: next.start)
            scroll.layoutSubtreeIfNeeded()
            #expect(view.string.hasSuffix("another line"))
            #expect((view.string as NSString).substring(with: view.accessibilityVisibleCharacterRange()) == original)
            #expect((view.string as NSString).substring(with: view.selectedRange()) == (select ? "record 514: 𝄞" : ""))
        }
    }

    @Test("widening a wrapped log keeps the top record and does not resume following late output",
          arguments: [12, 32])
    func rewrap(lines: Int) throws {
        let rows = (0..<120).map { "record \($0) long enough to wrap in the narrow log" }
        let text = rows.joined(separator: "\n")
        try withDocument(text) { scroll, view in
            scroll.setFrameSize(NSSize(width: 344, height: 238))
            scroll.layoutSubtreeIfNeeded()
            let target = (text as NSString).range(of: rows[rows.count - lines])
            let layout = try #require(view.layoutManager)
            let glyph = layout.glyphIndexForCharacter(at: target.location)
            let line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: view.textContainerOrigin.y + line.minY))
            scroll.setFrameSize(NSSize(width: 656, height: 251))
            scroll.layoutSubtreeIfNeeded()
            let visible = view.accessibilityVisibleCharacterRange()
            if lines == 12 {
                // Widening fits the remainder of the log. It should not
                // behave like manually scrolling back to the tail.
                #expect(scroll.verticalScroller?.doubleValue == 1)
                #expect(NSLocationInRange(target.location, visible))
            } else {
                #expect(visible.location == target.location)
            }
            scroll.updateLog(text + "\n" + String(repeating: "more output\n", count: 40), start: 0)
            scroll.layoutSubtreeIfNeeded()
            #expect(view.accessibilityVisibleCharacterRange().location == visible.location)
            #expect(scroll.verticalScroller?.doubleValue != 1)
        }
    }

    @Test("a temporary full fit preserves the reader's choice until they scroll to the end",
          arguments: [true, false])
    func fullFit(reading: Bool) throws {
        let text = (0..<12).map { "record \($0) long enough to wrap in the narrow log" }.joined(separator: "\n")
        try withDocument(text) { scroll, view in
            scroll.setFrameSize(NSSize(width: 344, height: 238))
            scroll.layoutSubtreeIfNeeded()
            #expect(view.visibleRect.minY > 0)
            if reading {
                scroll.contentView.scroll(to: .zero)
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            scroll.setFrameSize(NSSize(width: 656, height: 251))
            scroll.layoutSubtreeIfNeeded()
            #expect(view.visibleRect.height == view.bounds.height)

            let late = text + String(repeating: "\nnew output", count: 40)
            scroll.updateLog(late, start: 0)
            scroll.layoutSubtreeIfNeeded()
            #expect(view.visibleRect.height < view.bounds.height)
            if reading {
                #expect(view.visibleRect.minY == 0)
                scroll.contentView.scroll(to: NSPoint(x: 0, y: view.bounds.height - scroll.contentSize.height))
                scroll.reflectScrolledClipView(scroll.contentView)
            } else {
                #expect(view.visibleRect.maxY == view.bounds.maxY)
            }

            scroll.updateLog(late + "\nlast line", start: 0)
            scroll.layoutSubtreeIfNeeded()
            #expect(view.visibleRect.maxY == view.bounds.maxY)
        }
    }

    @Test("selected log and report text contrast with both active and inactive fills",
          arguments: [false, true], [NSAppearance.Name.aqua, .darkAqua])
    func contrast(editable: Bool, appearance: NSAppearance.Name) throws {
        try withDocument("selected text", editable: editable, appearance: appearance) { _, view in
            let attributes = view.selectedTextAttributes
            let ink = try #require(attributes[.foregroundColor] as? NSColor)
            let active = try #require(attributes[.backgroundColor] as? NSColor)
            var inactive: NSColor?
            view.effectiveAppearance.performAsCurrentDrawingAppearance {
                inactive = NSColor.unemphasizedSelectedTextBackgroundColor.usingColorSpace(.sRGB)
            }
            let linear = try #require(CGColorSpace(name: CGColorSpace.linearSRGB))
            let space = try #require(NSColorSpace(cgColorSpace: linear))
            func luminance(_ color: NSColor) throws -> CGFloat {
                let rgb = try #require(color.usingColorSpace(space))
                return 0.2126 * rgb.redComponent + 0.7152 * rgb.greenComponent + 0.0722 * rgb.blueComponent
            }
            let foreground = try luminance(ink)
            for color in [active, try #require(inactive)] {
                let background = try luminance(color)
                let ratio = (max(background, foreground) + 0.05) / (min(background, foreground) + 0.05)
                #expect(ratio >= 4.5)
            }
        }
    }
}

@Suite("Native startup output")
struct StartupOutputTests {
    @Test("only readable files written by the current attempt are offered")
    func logOwnership() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("minga.log")
        try "older launch".write(to: file, atomically: true, encoding: .utf8)
        let output = StartupOutput(environment: [:])
        #expect(CoreOutputLog(url: file.appendingPathComponent("invalid")) == nil)
        #expect(await output.fullLog == nil)
        let log = try #require(CoreOutputLog(url: file))
        #expect(await output.fullLog == nil)
        log.append("current", recordingIn: output)
        var redaction = StartupReport.Redaction()
        output.append("current", redaction: &redaction)
        #expect(await output.fullLog == file)
        #expect(output.snapshot.text == "current")
        try FileManager.default.setAttributes([.posixPermissions: 0o200], ofItemAtPath: file.path)
        #expect(await output.fullLog == nil)
        try FileManager.default.removeItem(at: file)
        #expect(await output.fullLog == nil)
        try "unrelated replacement".write(to: file, atomically: true, encoding: .utf8)
        #expect(await output.fullLog == nil)
    }

    @Test("append keeps the attempt record valid but an in-place rewrite invalidates it")
    func sameInodeRewrite() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let output = StartupOutput(environment: [:])
        let log = try #require(CoreOutputLog(url: file))
        log.append("current launch", recordingIn: output)
        let writer = try FileHandle(forWritingTo: file)
        defer { try? writer.close() }
        try writer.seekToEnd()
        try writer.write(contentsOf: Data("another writer\n".utf8))
        #expect(await output.fullLog == file)
        try writer.truncate(atOffset: 0)
        try writer.seek(toOffset: 0)
        try writer.write(contentsOf: Data(String(repeating: "unrelated content\n", count: 32).utf8))
        #expect(await output.fullLog == nil)
    }

    @Test("a busy child retains only a bounded tail, and a retry never sees that tail")
    func boundedTail() {
        let output = StartupOutput(environment: [:])
        var redaction = StartupReport.Redaction()
        for n in 0..<2500 { output.append("entry \(n)" + String(repeating: "x", count: 100), redaction: &redaction) }
        let last = output.snapshot
        #expect(last.omittedPrefix)
        #expect(last.text.utf8.count <= StartupOutput.byteLimit)
        #expect(last.text.contains("entry 2499"))
        #expect(!last.text.contains("entry 0"))
        let retry = StartupOutput(environment: [:])
        var next = StartupReport.Redaction()
        retry.append("new", redaction: &next)
        output.append("late", redaction: &redaction)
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
