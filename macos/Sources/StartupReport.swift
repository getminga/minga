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

    // Match the start of the credential, not a guessed alphabet for its value.
    // In particular an Elixir atom, quoted string or tuple can contain spaces and
    // punctuation. Remove the rest of that record rather than exposing a suffix.
    private static func hasCredential(_ text: String) -> Bool {
        // Search by suffix rather than walking a provider-name wildcard at
        // every boundary of a potentially very long diagnostic.
        text.contains(#/(?i)(?:(?:cookie|api[_-]?key|[_-]token|authToken|accessToken|minga[_-]launch[_-]nonce|\bauthorization|\btoken)\b[\\"'`]*\s*(?:=>|=|:|,)|-setcookie(?:\s|$)|\bbearer(?:\s|$|[\\"']*\s*[:,])|\b(?:sk-(?:ant-|proj-)?|gh[pousr]_|github_pat_|AIza)[A-Za-z0-9_-]{8,})/#)
            // Minga.Agent.Credentials stores bare keys under these provider
            // names. Recognize the format without loading any credentials.
            || text.contains(#/(?i)["'](?:anthropic|openai|google|openrouter|groq|mistral|deepseek)\\?["']\s*(?::|=>)/#)
    }

    /// One per stream, upstream of the merged, evicting transcript. An
    /// unrelated message on the other pipe cannot consume a pending value.
    struct Redaction {
        private var awaitingValue = false

        mutating func hides(_ line: String, incomplete: Bool = false) -> Bool {
            let credential = StartupReport.hasCredential(line)
            guard credential || awaitingValue || incomplete else { return false }
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            awaitingValue = trimmed.isEmpty || ((credential || incomplete) &&
                (trimmed.last.map { "=:>,".contains($0) } == true ||
                    trimmed.lowercased().hasSuffix("bearer") || trimmed.hasSuffix("-setcookie")))
            return true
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
