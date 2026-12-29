import Darwin
import Foundation
import Synchronization

/// The manager retains one capture until retry or first commit. Relays have only weak
/// references: a trailing read can finish this attempt, never write into the next one.
package final class StartupOutput: Sendable {
    static let byteLimit = 64 * 1024
    private static let lineLimit = 1024

    /// A path alone is not proof of a write. Check the identity again when opening,
    /// since the file can be rotated or removed while recovery is visible.
    struct WrittenLog: Sendable {
        let url: URL
        let device: dev_t
        let inode: ino_t

        var readableURL: URL? {
            var info = stat()
            guard stat(url.path, &info) == 0, info.st_dev == device, info.st_ino == inode,
                  info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
                  FileManager.default.isReadableFile(atPath: url.path) else { return nil }
            return url
        }
    }

    package struct Snapshot: Sendable {
        package static let empty = Snapshot(text: "No startup output.", omittedPrefix: false, file: nil)
        package let text: String
        package let omittedPrefix: Bool
        fileprivate let file: WrittenLog?
        package var fullLog: URL? { file?.readableURL }
    }

    private struct Buffer {
        var lines: ArraySlice<String> = []
        var bytes = 0
        var discardedBytes = 0
        var omitted = false
        var file: WrittenLog?

        mutating func append(_ line: String, incomplete: Bool) {
            // Invalid UTF-8 can expand when decoded. Keep the visible tail,
            // but mark it incomplete so no unlabelled suffix enters a report.
            if incomplete || line.utf8.count >= byteLimit {
                omitted = true
                let tail = String(decoding: line.utf8.suffix(byteLimit - 4), as: UTF8.self)
                lines = [tail]
                bytes = tail.utf8.count + 1
                discardedBytes = 0
                return
            }
            bytes += line.utf8.count + 1
            lines.append(line)
            while bytes > byteLimit || lines.count > lineLimit {
                let removed = lines.removeFirst().utf8.count + 1
                bytes -= removed
                discardedBytes += removed
                omitted = true
            }
            // ArraySlice retains its removed prefix. Reclaim it amortized.
            if lines.startIndex >= lineLimit || discardedBytes >= byteLimit {
                lines = ArraySlice(Array(lines))
                discardedBytes = 0
            }
        }
    }

    let report: StartupReport

    init(environment: [String: String]) {
        report = StartupReport(environment: environment)
    }

    private let buffer = Mutex(Buffer())
    private let updates = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    var changes: AsyncStream<Void> { updates.stream }

    package var snapshot: Snapshot {
        buffer.withLock { buffer in
            guard !buffer.lines.isEmpty else { return .empty }
            return Snapshot(text: buffer.lines.joined(separator: "\n"), omittedPrefix: buffer.omitted, file: buffer.file)
        }
    }

    func append(_ line: String, incomplete: Bool = false) {
        buffer.withLock { $0.append(line, incomplete: incomplete) }
        updates.continuation.yield()
    }

    func recordWrite(_ file: WrittenLog) {
        buffer.withLock { $0.file = file }
        updates.continuation.yield()
    }
}
