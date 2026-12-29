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
        text.contains(#/(?i)(?:(?:cookie|api[_-]?key|[_-]token|authToken|accessToken|minga[_-]launch[_-]nonce|\bauthorization|\btoken)\b[\\"'`]*\s*(?:=>|=|:|,)|-setcookie\s|\bbearer(?:\s|[\\"']*\s*[:,])|\b(?:sk-(?:ant-|proj-)?|gh[pousr]_|github_pat_|AIza)[A-Za-z0-9_-]{8,})/#)
    }

    private func redact(_ text: String, omittedPrefix: Bool = false) -> String {
        var result = text
        for value in values where result.contains(value) {
            result = result.replacingOccurrences(of: value, with: "[redacted]", options: .literal)
        }
        // The first surviving record can be the continuation of a discarded
        // assignment, or just the end of a line too large for the capture.
        var awaitingValue = omittedPrefix
        return result.components(separatedBy: "\n").map { line in
            let credential = Self.hasCredential(line)
            guard awaitingValue || credential else { return line }
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            awaitingValue = trimmed.isEmpty || (credential && trimmed.last.map { "=:>,".contains($0) } == true)
            return "[redacted]"
        }.joined(separator: "\n")
    }

    package func draft(reason: String, output: StartupOutput.Snapshot, version: String, build: String, system: String) -> String {
        // A protocol preview is untrusted child output. Keep its diagnosis
        // even if the preview has to be suppressed in its entirety.
        let diagnosis = reason.components(separatedBy: " The output began: ")
        let failure: String
        if diagnosis.count > 1 {
            let preview = diagnosis.dropFirst().joined(separator: " The output began: ")
            // A bounded preview can already have cut an unlabelled value.
            let clipped = preview.hasSuffix("…\"")
            failure = redact(diagnosis[0]) + " The output began: " + (clipped ? "[omitted]" : redact(preview))
        } else {
            failure = redact(reason)
        }
        let header = """
        Steps to reproduce:
        1.

        Minga \(version) (\(build)) · macOS \(system)
        \(failure)

        Startup log:

        """
        let marker = "[Earlier output omitted]\n"
        let log = redact(output.text, omittedPrefix: output.omittedPrefix)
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
