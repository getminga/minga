import Foundation

/// A report is local plain text. Only a reviewed, unmodified body within the
/// encoded budget may become a browser URL. No clipboard or network fallback.
package struct StartupReport: Sendable {
    package enum Review: Equatable {
        case ready(URL)
        case credential
        case tooLong
    }

    private static let prefix = "https://github.com/getminga/minga/issues/new?title=macOS%20startup%20failure&body="
    private static let budget = 7000
    private static let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
    private let values: [String]

    /// Only the names and values known to this launch, never the entire environment.
    package init(environment: [String: String] = [:]) {
        values = environment.compactMap { name, value in
            guard !value.isEmpty, name != "MINGA_RANDOM_RELEASE_COOKIE",
                  Self.hasCredential(name + "=") else { return nil }
            return value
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

        mutating func hides(_ line: String, incomplete: Bool = false) -> Bool {
            var rest = line.drop(while: \.isWhitespace)
            guard !rest.isEmpty else { return incomplete }

            // A name alone is harmless. Only a separator on this stream's
            // next nonblank line turns it into a credential field.
            var hidden = incomplete || pending == .value
            if pending == .delimiter, let separator = rest.first, ":=,".contains(separator) {
                hidden = true
                rest = rest.dropFirst(rest.hasPrefix("=>") ? 2 : 1).drop(while: \.isWhitespace)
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
                if rest.isEmpty {
                    pending = .value
                    return true
                }
            }

            let token = line.contains(#/(?i)(?:-setcookie(?:\s|$)|\bbearer(?:\s|$|[\\"']*\s*[:,])|\b(?:sk-(?:ant-|proj-)?|gh[pousr]_|github_pat_|AIza)[A-Za-z0-9_-]{8,})/#)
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

    private func redact(_ text: String) -> String {
        var result = text
        for value in values where result.contains(value) {
            result = result.replacingOccurrences(of: value, with: "[redacted]", options: .literal)
        }
        return result
    }

    package func draft(reason: String, output: StartupOutput.Snapshot, version: String, build: String, system: String) -> String {
        // Even a short read can end in the middle of an unlabelled secret.
        // The raw preview belongs only in the local diagnostic.
        let diagnosis = EditorCoreLifecycle.reportableReason(reason)
        let failure = Self.hasCredential(diagnosis) ? "[redacted]" : redact(diagnosis)
        let header = """
        Steps to reproduce:
        1.

        Minga \(version) (\(build)) · macOS \(system)
        \(failure)

        Startup log:

        """
        let marker = "[Earlier output omitted]\n"
        let log = redact(output.shareableText)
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
        guard !Self.hasCredential(text), !values.contains(where: text.contains) else { return .credential }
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
