import Foundation
import Observation
import Synchronization

/// A report is local plain text. Only a reviewed, unmodified body within the
/// encoded budget may become a browser URL. No clipboard or network fallback.
@Observable
package final class StartupReport: Sendable {
    package enum Review: Equatable {
        case ready(URL)
        case credential
        case unverified
        case tooLong
    }

    private static let prefix = "https://github.com/getminga/minga/issues/new?title=macOS%20startup%20failure&body="
    private static let budget = 7000
    private static let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
    private struct Credentials {
        var values = Set<String>()
        var bytes = 0
        var overflow = false

        mutating func remember(_ value: String) {
            guard !overflow, !value.isEmpty, !values.contains(value) else { return }
            guard values.count < 1024, bytes + value.utf8.count <= StartupOutput.byteLimit else {
                overflow = true
                return
            }
            values.insert(value)
            bytes += value.utf8.count
        }
    }

    // Independent of the evicting transcript. A user can copy a value,
    // wait for more output, then paste it without its identifying label.
    private let storage: Mutex<Credentials>
    private var credentials: Credentials {
        access(keyPath: \.credentials)
        return storage.withLock { $0 }
    }

    /// Only the names and values known to this launch, never the entire environment.
    package init(environment: [String: String] = [:]) {
        var initial = Credentials()
        for (name, value) in environment where name != "MINGA_RANDOM_RELEASE_COOKIE" && Self.hasCredential(name + "=") {
            initial.remember(value)
        }
        storage = Mutex(initial)
    }

    /// Read the value at a recognized field boundary, before merging streams.
    /// Quoted Elixir atoms and JSON strings can contain spaces and commas.
    func remember(_ field: Substring) {
        let value = field.drop(while: \.isWhitespace)
        // Shell operators terminate only an unquoted assignment. Otherwise
        // `COOKIE=value; next` remembers the separator as part of the cookie.
        guard let match = value.prefixMatch(of: #/:?(?:\\"([^"]*?)\\"|"((?:\\.|[^"\\])*)"|'((?:\\.|[^'\\])*)'|([^\s,}\];|&()<>"']+))/#),
              let raw = match.1 ?? match.2 ?? match.3 ?? match.4, !raw.isEmpty else { return }
        withMutation(keyPath: \.credentials) {
            storage.withLock { $0.remember(String(raw)) }
        }
    }

    private static func hasCredential(_ text: String) -> Bool {
        var redaction = Redaction()
        return redaction.hides(text)
    }

    /// One per stream, upstream of the merged, evicting transcript. An
    /// unrelated message on the other pipe cannot consume a pending value.
    struct Redaction {
        private enum Pending { case delimiter, value }
        private var pending: Pending?

        mutating func hides(_ line: String, incomplete: Bool = false, remember: ((Substring) -> Void)? = nil) -> Bool {
            var rest = line.drop(while: \.isWhitespace)
            guard !rest.isEmpty else { return incomplete }

            // A name alone is harmless. Only a separator on this stream's
            // next nonblank line turns it into a credential field.
            var hidden = incomplete || pending == .value
            if pending == .value { remember?(rest) }
            if pending == .delimiter, let separator = rest.first, ":=,".contains(separator) {
                hidden = true
                rest = rest.dropFirst(rest.hasPrefix("=>") ? 2 : 1).drop(while: \.isWhitespace)
                remember?(rest)
                if rest.isEmpty {
                    pending = .value
                    return true
                }
            }
            pending = nil

            // Match the label, not a guessed alphabet for the value. Minga
            // also stores bare keys under quoted provider names. A single
            // record may close one field and begin another.
            let field = #/(?i)(?:(?:cookie|api[_-]?key|[_-]token|authToken|accessToken|minga[_-]launch[_-]nonce|\bauthorization|\btoken)\b[\\"'`]*\s*(?:=>|=|:|,|\z)|["'](?:anthropic|openai|google|openrouter|groq|mistral|deepseek)\\?["']\s*(?::|=>|\z))/#
            while let match = rest.firstMatch(of: field) {
                guard let last = match.output.last, ":=>,".contains(last) else {
                    pending = .delimiter
                    break
                }
                hidden = true
                rest = rest[match.range.upperBound...].drop(while: \.isWhitespace)
                remember?(rest)
                if rest.isEmpty {
                    pending = .value
                    return true
                }
            }

            let token = line.contains(#/(?i)(?:-setcookie(?:\s|$)|\bbearer(?:\s|$|[\\"']*\s*[:,])|\b(?:sk-(?:ant-|proj-)?|gh[pousr]_|github_pat_|AIza)[A-Za-z0-9_-]{8,})/#)
            if token, let remember {
                for marker in line.matches(of: #/(?i)(?:-setcookie|\bbearer)(?:\s+|[\\"']*\s*[:,]\s*)/#) {
                    remember(line[marker.range.upperBound...])
                }
            }
            if token || incomplete {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.lowercased().hasSuffix("bearer") || trimmed.hasSuffix("-setcookie") ||
                    trimmed.last.map({ "=:>,".contains($0) }) == true {
                    pending = .value
                }
            }
            return hidden || token
        }
    }

    private func redact(_ text: String, values: Set<String>) -> String {
        let matches = values.filter(text.contains)
        guard !matches.isEmpty else { return text }
        guard !matches.contains(where: { $0.contains("\n") }) else { return "[redacted]" }
        // Match against the original lines. Replacing one value at a time
        // could leave a suffix when a second credential shares its prefix.
        return text.split(separator: "\n", omittingEmptySubsequences: false).lazy.map { line in
            matches.contains(where: line.contains) ? "[redacted]" : line
        }.joined(separator: "\n")
    }

    package func draft(reason: String, output: StartupOutput.Snapshot, version: String, build: String, system: String) -> String {
        // Even a short read can end in the middle of an unlabelled secret.
        // The raw preview belongs only in the local diagnostic.
        let diagnosis = EditorCoreLifecycle.reportableReason(reason)
        let known = credentials
        let failure = Self.hasCredential(diagnosis) || known.overflow ? "[redacted]" : redact(diagnosis, values: known.values)
        let header = """
        Steps to reproduce:
        1.

        Minga \(version) (\(build)) · macOS \(system)
        \(failure)

        Startup log:

        """
        let marker = "[Earlier output omitted]\n"
        let log = known.overflow ? "[redacted]" : redact(output.shareableText, values: known.values)
        if !output.omittedPrefix, Self.fits(header + log) { return header + log }

        // Redact before taking a suffix. Spend only the remaining encoded bytes,
        // walking backwards by whole characters so even the last line can fit.
        var remaining = Self.budget - Self.prefix.utf8.count - Self.encodedLength((header + marker).utf8)
        var start = log.endIndex
        while start > log.startIndex {
            let previous = log.index(before: start)
            remaining -= Self.encodedLength(log[previous..<start].utf8)
            if remaining < 0 { break }
            start = previous
        }
        return header + marker + log[start...]
    }

    package func review(_ text: String) -> Review {
        guard text.utf8.count <= Self.budget - Self.prefix.utf8.count else { return .tooLong }
        let known = credentials
        guard !known.overflow else { return .unverified }
        guard !Self.hasCredential(text), !known.values.contains(where: text.contains) else { return .credential }
        guard let body = text.addingPercentEncoding(withAllowedCharacters: Self.unreserved),
              body.utf8.count <= Self.budget - Self.prefix.utf8.count,
              let url = URL(string: Self.prefix + body) else { return .tooLong }
        return .ready(url)
    }

    private static func fits(_ text: String) -> Bool {
        text.utf8.count <= budget - prefix.utf8.count && encodedLength(text.utf8) <= budget - prefix.utf8.count
    }

    private static func encodedLength(_ bytes: some Sequence<UInt8>) -> Int {
        // Only RFC 3986 unreserved ASCII survives. In particular '+' is not a space.
        bytes.reduce(0) { $0 + (unreserved.contains(Unicode.Scalar($1)) ? 1 : 3) }
    }
}
