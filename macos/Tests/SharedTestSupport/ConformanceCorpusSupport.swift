import Foundation
import MingaCore
import MingaProtocol
@testable import MingaUI
import Testing

struct ConformanceIndexEntry: Sendable, CustomTestStringConvertible {
    let name: String
    let category: String
    let file: String
    let swift: Bool
    let go: Bool

    var testDescription: String { name }
}

enum ConformanceError: Error {
    case badPayload(String)
    case badTranscript(String)
}

/// Transcripts the macOS suite runs (every transcript flagged `swift: true`).
let conformanceSwiftEntries: [ConformanceIndexEntry] = ConformanceCorpus.loadIndex().filter { $0.swift }

enum ConformanceCorpus {
    static func corpusURL() -> URL {
        if let directory = ProcessInfo.processInfo.environment["MINGA_CONFORMANCE_CORPUS_DIR"] {
            return URL(fileURLWithPath: directory, isDirectory: true)
        }
        return URL(fileURLWithPath: #filePath)          // .../macos/Tests/SharedTestSupport/ConformanceCorpusSupport.swift
            .deletingLastPathComponent()          // SharedTestSupport
            .deletingLastPathComponent()          // Tests
            .deletingLastPathComponent()          // macos
            .deletingLastPathComponent()          // repo root
            .appendingPathComponent("test/conformance/corpus")
    }

    static func loadIndex() -> [ConformanceIndexEntry] {
        let url = corpusURL().appendingPathComponent("index.json")
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["transcripts"] as? [[String: Any]] else {
            return []
        }
        return list.map { entry in
            ConformanceIndexEntry(
                name: entry["name"] as? String ?? "",
                category: entry["category"] as? String ?? "",
                file: entry["file"] as? String ?? "",
                swift: entry["swift"] as? Bool ?? true,
                go: entry["go"] as? Bool ?? true)
        }
    }

    static func loadSetup(_ file: String) throws -> [String: Any] {
        let data = try Data(contentsOf: corpusURL().appendingPathComponent(file))
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ConformanceError.badTranscript(file)
        }
        return root["setup"] as? [String: Any] ?? [:]
    }

    static func loadSteps(_ file: String) throws -> [[String: Any]] {
        let url = corpusURL().appendingPathComponent(file)
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let steps = root["steps"] as? [[String: Any]] else {
            throw ConformanceError.badTranscript(file)
        }
        if let directory = ProcessInfo.processInfo.environment["MINGA_CONFORMANCE_REPLAY_RECEIPTS"] {
            // Evidence must show the bytes actually loaded by this test process,
            // not merely the fixture directory named by an external launcher.
            let receipt = URL(fileURLWithPath: directory, isDirectory: true)
                .appendingPathComponent(URL(fileURLWithPath: file).lastPathComponent)
            try data.write(to: receipt, options: .atomic)
        }
        return steps
    }

    @MainActor
    static func assertFocusTarget(_ expect: [String: Any], gui: GUIState, index: Int, name: String) {
        guard let target = expect["focus_target"] as? [String: Any] else { return }
        guard let owner = gui.focusOwnerState.decodedOwner else {
            Issue.record("\(name) step \(index): no committed focus owner")
            return
        }
        let surfaces = ["editor", "file_tree", "agent", "git_status", "conflict", "inline_edit",
                        "inline_ask", "prompt", "picker", "completion", "command_completion",
                        "search", "hover_popup", "empty_state"]
        let responders = ["editor_view", "picker_query", "search_query", "inline_edit"]
        #expect(surfaces.indices.contains(Int(owner.surface)))
        if surfaces.indices.contains(Int(owner.surface)) {
            #expect(surfaces[Int(owner.surface)] == target["surface"] as? String,
                    "\(name) step \(index): wrong committed surface")
        }
        let resolved = FocusResolution.resolve(committed: owner, lifecycle: FocusLifecycleState())
        #expect(resolved != nil)
        if let resolved {
            #expect(responders[Int(resolved.rawValue)] == target["responder"] as? String,
                    "\(name) step \(index): wrong pure responder resolution")
        }
        #expect(Int(owner.generation) == target["generation"] as? Int)
        #expect(Int(owner.windowID) == target["window_id"] as? Int)
    }
}
