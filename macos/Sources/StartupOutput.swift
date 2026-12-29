import Darwin
import Foundation
import Synchronization

/// The manager retains one capture until retry or first commit. Relays have only weak
/// references: a trailing read can finish this attempt, never write into the next one.
package final class StartupOutput: Sendable {
    static let byteLimit = 64 * 1024
    private static let lineLimit = 1024

    package struct Snapshot: Sendable {
        package static let empty = Snapshot(text: "No startup output.", shareableText: "No startup output.", omittedPrefix: false, start: 0)
        package let text: String
        let shareableText: String
        package let omittedPrefix: Bool
        /// UTF-16 position of this tail in the attempt, for native selection and scroll anchoring.
        let start: Int
    }

    private struct Record {
        let text: String
        let hidden: Bool
    }

    private struct Buffer {
        var lines: ArraySlice<Record> = []
        var bytes = 0
        var discardedBytes = 0
        var omitted = false
        var start = 0

        mutating func append(_ line: String, hidden: Bool, incomplete: Bool) {
            // Invalid UTF-8 can expand when decoded. Keep the visible tail,
            // but never include a severed record in the draft.
            if incomplete || line.utf8.count >= byteLimit {
                omitted = true
                let tail = String(decoding: line.utf8.suffix(byteLimit - 4), as: UTF8.self)
                for record in lines { start += record.text.utf16.count + 1 }
                lines = [Record(text: tail, hidden: true)]
                bytes = tail.utf8.count + 1
                discardedBytes = 0
                return
            }
            bytes += line.utf8.count + 1
            lines.append(Record(text: line, hidden: hidden))
            while bytes > byteLimit || lines.count > lineLimit {
                let line = lines.removeFirst().text
                start += line.utf16.count + 1
                let removed = line.utf8.count + 1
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
    private let buffer = Mutex(Buffer())
    private let updates = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    var changes: AsyncStream<Void> { updates.stream }

    init(environment: [String: String]) {
        report = StartupReport(environment: environment)
    }

    deinit {
        log.withLock { $0?.watcher?.cancel() }
    }

    package var snapshot: Snapshot {
        buffer.withLock { buffer in
            guard !buffer.lines.isEmpty else { return .empty }
            let text = buffer.lines.lazy.map(\.text).joined(separator: "\n")
            let shareable = buffer.lines.contains(where: \.hidden)
                ? buffer.lines.lazy.map { $0.hidden ? "[redacted]" : $0.text }.joined(separator: "\n")
                : text
            return Snapshot(text: text, shareableText: shareable, omittedPrefix: buffer.omitted, start: buffer.start)
        }
    }

    func append(_ line: String, redaction: inout StartupReport.Redaction, incomplete: Bool = false) {
        let hidden = redaction.hides(line, incomplete: incomplete, remember: report.remember)
        buffer.withLock { $0.append(line, hidden: hidden, incomplete: incomplete) }
        updates.continuation.yield()
    }

    /// Retain one timestamped, line-limited write, not a copy of the file.
    /// A path and inode alone also match an in-place truncate and rewrite.
    private struct WrittenLog: Sendable {
        let url: URL
        let device: dev_t
        let inode: ino_t
        let offset: off_t
        let bytes: [UInt8]

        func verify() -> URL? {
            let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_dev == device, info.st_ino == inode,
                  info.st_mode & S_IFMT == S_IFREG else { return nil }
            var current = [UInt8](repeating: 0, count: bytes.count)
            let count = current.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, offset) }
            return count == bytes.count && current == bytes ? url : nil
        }
    }

    private struct Log {
        let record: WrittenLog
        let watcher: DispatchSourceFileSystemObject?
    }

    private let log = Mutex<Log?>(nil)
    private let logUpdates = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    var logChanges: AsyncStream<Void> { logUpdates.stream }

    package var fullLog: URL? {
        get async {
            guard let record = log.withLock({ $0?.record }) else { return nil }
            return await Task.detached(priority: .utility) { record.verify() }.value
        }
    }

    /// Called on the relay thread. Observe the original vnode without keeping
    /// the relay alive. All filesystem work stays outside the transcript lock.
    func recordWrite(to url: URL, descriptor: Int32, offset: off_t, bytes: [UInt8]) {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return }
        let record = WrittenLog(url: url, device: info.st_dev, inode: info.st_ino, offset: offset, bytes: bytes)
        let fd = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
        let watcher = fd < 0 ? nil : DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.delete, .rename, .attrib, .write, .revoke], queue: .global(qos: .utility)
        )
        watcher?.setEventHandler { [weak self] in self?.logUpdates.continuation.yield() }
        watcher?.setCancelHandler { close(fd) }
        watcher?.activate()
        log.withLock { state in
            state?.watcher?.cancel()
            state = Log(record: record, watcher: watcher)
        }
        logUpdates.continuation.yield()
    }
}
