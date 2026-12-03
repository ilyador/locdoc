import XCTest

@testable import Locdoc

final class SyncTests: XCTestCase {
    func testWireHandlesServerIDsAndRejectsTruncation() throws {
        for number: UInt64 in [0, 127, 128, 16_384, 9_007_199_254_740_991, .max] {
            var input = SyncWire(SyncWire.encode(number))
            XCTAssertEqual(try input.number(), number)
        }
        var truncated = SyncWire(Data([4, 1]))
        XCTAssertThrowsError(try truncated.blob())
        var overflow = SyncWire(Data(repeating: 255, count: 10))
        XCTAssertThrowsError(try overflow.number())
    }

    func testReceiptCannotAcknowledgeLaterEditsOrSurviveReconnect() throws {
        var checkpoint = SyncCheckpoint()
        var first = try SyncWire(XCTUnwrap(checkpoint.request(for: "a")))
        XCTAssertEqual(try first.number(), 124)
        let ticket = try first.string()
        XCTAssertNotNil(UUID(uuidString: ticket))
        XCTAssertNil(checkpoint.request(for: "b"))
        XCTAssertNil(checkpoint.accept("other"))
        XCTAssertEqual(checkpoint.accept(ticket), "a")
        var next = try SyncWire(XCTUnwrap(checkpoint.request(for: "b")))
        _ = try next.number()
        let stale = try next.string()
        checkpoint = SyncCheckpoint()
        XCTAssertNotNil(checkpoint.request(for: "b"))
        XCTAssertNil(checkpoint.accept(stale))
    }

    func testOnlyCleanHandshakeCanOmitOversizedHistory() throws {
        let limit = Data(repeating: 0, count: 6_000_000 - 6)
        XCTAssertEqual(SyncWire.update(limit, kind: 1, pending: true)?.count, 6_000_000)
        let oversized = limit + Data([0])
        XCTAssertNil(SyncWire.update(oversized, kind: 1, pending: true))
        XCTAssertNil(SyncWire.update(oversized, kind: 2, pending: true))
        XCTAssertEqual(SyncWire.update(oversized, kind: 1, pending: false), Data([0, 1, 2, 0, 0]))
    }

    func testPartialListingChecksOneMissingCreationAtATimeAndRequiresPositiveRemoval() {
        var checks = CreationChecks()
        let now = ContinuousClock.now
        let missing: Set<String> = ["first", "second"]
        let first = checks.probe(missing, now: now)
        let second = checks.probe(missing, now: now + .seconds(8))
        XCTAssertNotNil(first)
        XCTAssertNotNil(second)
        XCTAssertNotEqual(first, second)
        XCTAssertNil(checks.probe(missing, now: now + .seconds(59)))
        XCTAssertEqual(checks.probe(missing, now: now + .seconds(60)), first)
        XCTAssertFalse(CreationChecks.removed(URLError(.timedOut)))
        XCTAssertFalse(CreationChecks.removed(APIError(status: 404, message: "Not Found")))
        XCTAssertFalse(CreationChecks.removed(APIError(status: 403, message: "Document not found.")))
        XCTAssertTrue(CreationChecks.removed(APIError(status: 404, message: "Document not found.")))
    }

    func testPresenceTracksUnicodeEditAndDisconnect() throws {
        let replica = try Replica()
        _ = try replica.edit(TextEdit(range: NSRange(location: 0, length: 0), text: "a🙂b"))
        let id: UInt64 = 9_007_199_254_740_991
        var frame = try SyncWire(
            SyncWire.presence(
                client: id, clock: 1, name: "Sam",
                anchor: replica.position(1), head: replica.position(3)))
        XCTAssertEqual(try frame.number(), 1)
        var peers = SyncPresence()
        try peers.apply(frame.blob())
        XCTAssertEqual(peers.people(in: replica).first?.selection, NSRange(location: 1, length: 2))
        _ = try replica.edit(TextEdit(range: NSRange(location: 0, length: 0), text: "x"))
        XCTAssertEqual(peers.people(in: replica).first?.selection, NSRange(location: 2, length: 2))
        try peers.apply(Data([1]) + SyncWire.encode(id) + Data([2, 4]) + Data("null".utf8))
        XCTAssertTrue(peers.people(in: replica).isEmpty)
    }

    @MainActor
    func testReopenOrdersWritesAndProtectsNewerDraftThroughCompaction() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = SyncStore(directory: directory)
        let replica = try Replica()
        let doc = Document.empty(id: "a", path: "test.md", state: try replica.snapshot().base64EncodedString())
        try await store.cache(doc)
        for index in 0..<513 {
            let change = TextEdit(range: NSRange(location: index, length: 0), text: "x")
            let update = try replica.edit(change)
            store.submit(.append(update, revision: index == 512 ? nil : String(index)), id: doc.id) {
                XCTAssertNil($0)
            }
        }
        store.submit(.acknowledge("510"), id: doc.id) { XCTAssertNil($0) }
        let reopened = try await SyncStore(directory: directory).load(doc.id)
        XCTAssertEqual(reopened?.revision, "511")
        XCTAssertEqual(reopened?.text, String(repeating: "x", count: 513))
        do {
            try await store.cache(doc)
            XCTFail("Replacing a queued draft should fail")
        } catch is SyncFailure {}
        store.submit(.acknowledge("511"), id: doc.id) { XCTAssertNil($0) }
        let ids = try await store.pendingIDs()
        XCTAssertTrue(ids.isEmpty)
    }

    @MainActor
    func testOfflineCreationAndRejectionSurviveRelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let document = try await SyncSession.create(path: "New.md", directory: directory)
        let store = SyncStore(directory: directory)
        let initial = try await store.load(document.id)
        XCTAssertNotNil(initial?.creation)
        let pending = try await SyncSession.pendingIDs(directory: directory)
        XCTAssertEqual(pending, [document.id])
        store.submit(.reject("Review this draft"), id: document.id) { XCTAssertNil($0) }
        let reopened = try await SyncStore(directory: directory).load(document.id)
        XCTAssertEqual(reopened?.creation, initial?.creation)
        XCTAssertEqual(reopened?.rejection, "Review this draft")
    }

    @MainActor
    func testConfirmedCreationSurvivesRelaunchUntilItsListingIsSaved() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SyncStore(directory: directory)
        let first = try await SyncSession.create(path: "First.md", directory: directory)
        let second = try await SyncSession.create(path: "Second.md", directory: directory)
        store.submit(.metadata(first, created: true), id: first.id) { XCTAssertNil($0) }
        let beforeRequest = try await store.confirmedCreations()
        XCTAssertEqual(beforeRequest, [first.id])
        // A second confirmation overtakes the listing. A background download
        // can also replace the first snapshot before that listing is saved.
        store.submit(.metadata(second, created: true), id: second.id) { XCTAssertNil($0) }
        try await store.cache(first)
        let reopened = SyncStore(directory: directory)
        let pending = try await reopened.pendingIDs()
        XCTAssertTrue(pending.isEmpty)
        let visible = try await reopened.localDocuments(uploads: [])
        XCTAssertEqual(Set(visible.map(\.id)), [first.id, second.id])
        try await Listing(entries: [Entry(first)]).write(to: directory)
        try await reopened.reconciledCreations(beforeRequest)
        let remaining = try await reopened.localDocuments(uploads: [])
        XCTAssertEqual(remaining.map(\.id), [second.id])
        let listing = try await Listing.read(from: directory)
        XCTAssertEqual(listing.entries.first?.id, first.id)
    }

    @MainActor
    func testOversizedReconnectPreservesDraftAndOffersRecoveryAcrossRelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SyncStore(directory: directory)
        let doc = Document.empty(id: "a", path: "test.md", state: try Replica().snapshot().base64EncodedString())
        try await store.cache(doc)
        // Two individually valid edits form a legacy draft whose combined
        // diff exceeds the socket limit, including the CRDT framing.
        for revision in ["first", "second"] {
            let update = try Replica().edit(
                TextEdit(range: NSRange(location: 0, length: 0), text: String(repeating: "x", count: 3_000_000)))
            store.submit(.append(update, revision: revision), id: doc.id) { XCTAssertNil($0) }
        }
        let api = API(origin: URL(string: "http://127.0.0.1:0")!, token: nil)
        let session = SyncSession(id: doc.id, api: api, directory: directory)
        let open = Task { await session.run() }
        defer { open.cancel() }
        let deadline = ContinuousClock.now + .seconds(10)
        while !session.editable && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(session.editable)
        XCTAssertNil(session.recoveryDraft)
        try session.reply(to: Replica().vector())
        XCTAssertNotNil(session.recoveryDraft)
        XCTAssertFalse(session.editable)
        let saved = try await SyncStore(directory: directory).load(doc.id)
        XCTAssertEqual(saved?.revision, "second")
        XCTAssertEqual(saved?.text.utf8.count, 6_000_000)
        XCTAssertTrue(saved?.rejection?.contains("too large") == true)
    }

    @MainActor
    func testDiscardRequiresTheConfirmedRevisionAndWorksWithoutServerAccess() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let doc = try await SyncSession.create(path: "Local.md", directory: directory)
        let store = SyncStore(directory: directory)
        let api = API(origin: URL(string: "http://127.0.0.1:0")!, token: nil)
        let session = SyncSession(id: doc.id, api: api, directory: directory)
        let open = Task { await session.run() }
        defer { open.cancel() }
        let deadline = ContinuousClock.now + .seconds(5)
        while !session.editable && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let stale = try XCTUnwrap(session.recoveryDraft)
        XCTAssertTrue(session.edit(.init(range: NSRange(location: 0, length: 0), text: "later")))
        do {
            try await session.discardDraft(stale)
            XCTFail("A stale confirmation must not discard later edits")
        } catch is SyncFailure {}
        let saved = try await store.load(doc.id)
        XCTAssertEqual(saved?.text, "later")
        let key = directory.appendingPathComponent(doc.id)
        try WorkspaceWrites.shared.beginUpload(key)
        do {
            try await session.discardDraft(XCTUnwrap(session.recoveryDraft))
            XCTFail("Discard raced an attachment write")
        } catch is SyncFailure {}
        WorkspaceWrites.shared.endUpload(key)
        try await session.discardDraft(XCTUnwrap(session.recoveryDraft))
        let reopened = try await store.load(doc.id)
        XCTAssertNil(reopened)
        XCTAssertFalse(session.ready)
        XCTAssertEqual(session.restart, 1)
    }

    func testLegacyCreationRetainsItsExactRequestIdentity() throws {
        let request = UUID().uuidString.lowercased()
        let old = try SyncStore.Creation.decode(request, path: "Draft.md")
        XCTAssertEqual(old.request.id, request)
        XCTAssertEqual(old.request.path, "Draft.md")
        XCTAssertNil(old.prerequisites)
        XCTAssertEqual(try SyncStore.Creation.decode(old.encoded(), path: "Other.md"), old)
    }

    @MainActor
    func testFailedStorageRetainsTheWholeSuffixForReopen() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        // A regular file prevents SQLite from creating its directory.
        try Data().write(to: directory)
        let store = SyncStore(directory: directory)
        let replica = try Replica()
        let state = try replica.snapshot()
        let document = Document.empty(id: "a", path: "test.md", state: state.base64EncodedString())
        let update = try replica.edit(TextEdit(range: NSRange(location: 0, length: 0), text: "retained"))
        store.submit(.save(document, state, creation: nil), id: document.id) { XCTAssertNotNil($0) }
        store.submit(.append(update, revision: "latest"), id: document.id) { XCTAssertNotNil($0) }
        store.submit(.acknowledge("earlier"), id: document.id) { XCTAssertNotNil($0) }
        do {
            _ = try await store.load(document.id)
            XCTFail("The unavailable directory should prevent reads")
        } catch {}
        try FileManager.default.removeItem(at: directory)
        let reopened = try await SyncStore(directory: directory).load(document.id)
        XCTAssertEqual(reopened?.text, "retained")
        XCTAssertEqual(reopened?.revision, "latest")
    }

    @MainActor
    func testLateDownloadCannotRewindAcceptedEdits() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = SyncStore(directory: directory)
        let replica = try Replica()
        let stale = Document.empty(id: "a", path: "test.md", state: try replica.snapshot().base64EncodedString())
        try await store.cache(stale)
        let update = try replica.edit(TextEdit(range: NSRange(location: 0, length: 0), text: "newer"))
        store.submit(.append(update, revision: "r"), id: stale.id) { XCTAssertNil($0) }
        store.submit(.acknowledge("r"), id: stale.id) { XCTAssertNil($0) }
        try await store.cache(stale)
        let reopened = try await store.load(stale.id)
        XCTAssertEqual(reopened?.text, "newer")
        XCTAssertNil(reopened?.revision)
    }

    func testMetadataCannotBeUsedAsAnEmptyBootstrap() throws {
        let json = Data(
            #"{"id":"a","path":"test.md","edit":true,"owner":true,"permission":"private","offlineMedia":[{"path":"a.png","bytes":40,"version":"v1"}]}"#
                .utf8)
        let document = try JSONDecoder().decode(Document.self, from: json)
        XCTAssertEqual(document.offlineMedia?.first?.version, "v1")
        XCTAssertThrowsError(try document.syncState())
    }
}
