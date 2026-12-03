import XCTest

@testable import Locdoc

final class InkRuntimeTests: XCTestCase {
    private let player = InkRuntime()
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let story = """
        VAR key = false
        The gate is shut. # outside
        * [Take the key]
        ~ key = true
        -> gate
        * [Leave]
        -> END
        === gate ===
        {key: The gate opens.|Locked.}
        -> END
        """

    private func play(_ source: String, entries: [Entry] = [], history: [String] = []) async throws -> InkResult {
        let api = API(origin: URL(string: "https://offline.invalid")!, token: nil)
        return try await player.compile(
            source: source, path: "Stories/main.ink", entries: entries,
            api: api, directory: directory, history: history)
    }

    func testVariablesTagsAndUnambiguousReplay() async throws {
        let first = try await play(story)
        XCTAssertEqual(first.messages.map(\.text), [])
        XCTAssertEqual(first.choices, ["Take the key", "Leave"])
        XCTAssertEqual(first.turns.first?.tags, ["outside"])
        let next = try await player.choose(0)
        XCTAssertEqual(next.history, ["Take the key"])
        XCTAssertTrue(next.turns.contains { $0.choice && $0.text == "Take the key" })
        XCTAssertEqual(next.turns.last?.text, "The gate opens.")
        let replay = try await play(story.replacingOccurrences(of: "opens", with: "swings open"), history: next.history)
        XCTAssertEqual(replay.turns.last?.text, "The gate swings open.")
        let changed = try await play(
            story.replacingOccurrences(of: "Take the key", with: "Knock"), history: next.history)
        XCTAssertEqual(changed.history, [])
        XCTAssertEqual(changed.choices, ["Knock", "Leave"])
    }

    func testLimitsErrorsAndRestart() async throws {
        for source in ["-> missing", "EXTERNAL secret()\n~ secret()\n-> END"] {
            let result = try await play(source)
            XCTAssertTrue(result.messages.contains { $0.severity == "error" })
        }
        let loop = try await play("-> loop\n=== loop ===\n-> loop")
        XCTAssertTrue(loop.messages.contains { $0.text.contains("limit") })
        let restarted = try await play("<b>Literal</b>\n-> END")
        XCTAssertEqual(restarted.turns.map(\.text), ["<b>Literal</b>"])
    }

    @MainActor
    func testNestedIncludesReadPendingOfflineEditsAndIgnoreComments() async throws {
        let folder = directory
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let store = SyncStore(directory: folder)
        var entries = [Entry]()
        for (path, source) in [
            ("Stories/parts/first.ink", "INCLUDE ../end.ink\n=== start ===\nHello.[[comment(Sam): hidden]]\n-> end"),
            ("Stories/end.ink", "=== end ===\nGoodbye.\n-> END"),
        ] {
            let replica = try Replica()
            let id = UUID().uuidString
            let doc = Document.empty(id: id, path: path, state: try replica.snapshot().base64EncodedString())
            try await store.cache(doc)
            let delta = try replica.edit(TextEdit(range: NSRange(location: 0, length: 0), text: source))
            store.submit(.append(delta, revision: "1"), id: id) { XCTAssertNil($0) }
            entries.append(Entry(doc))
        }
        let result = try await play(
            "/* 🍊\nINCLUDE absent.ink\n*/\nINCLUDE parts/first.ink // chapter\n-> start", entries: entries)
        XCTAssertEqual(result.messages.map(\.text), [])
        XCTAssertEqual(result.turns.map(\.text), ["Hello.", "Goodbye."])
    }

    @MainActor
    func testChangedChapterRefreshesOnceAfterCacheCommit() async throws {
        let folder = directory
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let store = SyncStore(directory: folder)
        let replica = try Replica()
        var doc = Document.empty(
            id: UUID().uuidString, path: "chapter.ink", state: try replica.snapshot().base64EncodedString())
        try await store.cache(doc)
        let target = folder.appendingPathComponent(doc.id)
        let changed = expectation(description: "Only changed text refreshes the player")
        changed.assertForOverFulfill = true
        let token = NotificationCenter.default.addObserver(forName: .inkChapterUpdated, object: nil, queue: nil) {
            event in
            if event.object as? URL == target { changed.fulfill() }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        _ = try replica.edit(TextEdit(range: NSRange(location: 0, length: 0), text: "New ending."))
        doc.state = try replica.snapshot().base64EncodedString()
        try await store.cache(doc)
        try await store.cache(doc)
        await fulfillment(of: [changed], timeout: 1)
        let local = try await store.load(doc.id)
        XCTAssertEqual(local?.text, "New ending.")
    }

    func testRefusesUnlistedOrInvalidIncludes() async throws {
        for path in [
            "absent.ink", "../../secret.ink", "https://example.test/a.ink", "/a.ink", ".hidden/a.ink", "a.txt",
        ] {
            do {
                _ = try await play("INCLUDE " + path)
                XCTFail("Accepted \(path)")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("INCLUDE"))
            }
        }
    }
}
