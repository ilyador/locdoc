import SwiftUI
import XCTest

@testable import Locdoc

final class WorkspaceTests: XCTestCase {
    @MainActor
    func testCachedWorkspaceStaysAvailableWhenServerCannotBeReached() async throws {
        let api = API(origin: URL(string: "http://localhost:1")!, token: nil)
        let space = Workspace(id: UUID(), scope: "fixture", api: api, name: "", folder: nil, single: nil)
        try FileManager.default.createDirectory(at: space.directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: space.directory) }
        try await Listing(received: true).write(to: space.directory)
        let shelf = Shelf(space)
        XCTAssertEqual(shelf.serverStatus, .checking)
        XCTAssertFalse(shelf.offlineReady)
        let worker = Task { await shelf.run() }
        defer { worker.cancel() }
        let deadline = ContinuousClock.now + .seconds(5)
        while shelf.serverStatus == .checking && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(shelf.serverStatus, .unavailable)
        XCTAssertEqual(shelf.offlineStatus, "Available offline")
        XCTAssertTrue(shelf.offlineReady)
        worker.cancel()
        await worker.value
    }

    @MainActor
    func testDeleteAndUndoRespectLaterNavigationAndWorkspaceChanges() async throws {
        func file(_ id: String, _ path: String) -> Entry {
            Entry(.empty(id: id, path: path, state: ""))
        }
        let api = API(origin: URL(string: "http://localhost:1")!, token: nil)
        let space = Workspace(id: UUID(), scope: "fixture", api: api, name: "Alex", folder: nil, single: nil)
        defer {
            UserDefaults.standard.removeObject(forKey: space.id.uuidString)
            try? FileManager.default.removeItem(at: space.directory)
        }
        let shelf = Shelf(space)
        let folder = Entry(folder: "Notes", identity: "original")
        let inside = file("inside", "Notes/Nested/First.md")
        let outside = file("outside", "Notes elsewhere/Second.md")
        shelf.entries = [folder, inside, outside]
        shelf.selection = ["inside"]
        do {
            try await shelf.delete(file("replaced", inside.path)) { true }
            XCTFail("A stale deletion must fail")
        } catch is SyncFailure {}
        XCTAssertEqual(shelf.selection, ["inside"])
        let pending = try await shelf.files.hasPending()
        XCTAssertFalse(pending)

        let first = try await shelf.delete(folder) { true }
        XCTAssertEqual(first.result, "Moved to Recently deleted with 1 document.")
        XCTAssertEqual(shelf.selection, ["inside"])
        XCTAssertEqual(shelf.openDeletion, first)
        let remaining = try await shelf.files.project(shelf.entries)
        XCTAssertEqual(remaining, [outside])

        shelf.entries = remaining
        try await shelf.undoDeletion(first)
        XCTAssertEqual(shelf.selection, ["inside"])
        XCTAssertNil(shelf.openDeletion)

        shelf.entries = [folder, inside, outside]
        let second = try await shelf.delete(folder) { true }
        shelf.entries = remaining
        shelf.selection = ["another"]
        shelf.selection = ["outside"]
        XCTAssertNil(shelf.openDeletion)
        try await shelf.undoDeletion(second)
        XCTAssertEqual(shelf.selection, ["outside"])

        try await shelf.delete(outside) { false }
        XCTAssertEqual(shelf.selection, ["outside"])
        XCTAssertNil(shelf.openDeletion)
        let projected = try await shelf.files.project(remaining)
        XCTAssertTrue(projected.isEmpty)
    }

    @MainActor
    func testOpenTrashSurvivesRelaunchAndRestoresByIdentity() async throws {
        let api = API(origin: URL(string: "http://localhost:1")!, token: nil)
        let space = Workspace(id: UUID(), scope: "fixture", api: api, name: "Alex", folder: nil, single: nil)
        defer {
            UserDefaults.standard.removeObject(forKey: space.id.uuidString)
            try? FileManager.default.removeItem(at: space.directory)
        }
        let original = Entry(.empty(id: "original", path: "Notes.md", state: ""))
        let replacement = Entry(.empty(id: "other", path: original.path, state: ""))
        let shelf = Shelf(space)
        shelf.entries = [original]
        shelf.selection = ["original"]
        let deletion = try await shelf.delete(original) { true }
        try await Listing(entries: [original], received: true).write(to: space.directory)

        func reopen() async throws -> Shelf {
            let reopened = Shelf(space)
            try await reopened.loadLocal()
            XCTAssertEqual(reopened.selection, ["original"])
            return reopened
        }

        let queued = try await reopen()
        XCTAssertEqual(queued.openDeletion, deletion)
        XCTAssertFalse(queued.allowsEditing("original"))
        let awaitsServer = try await queued.undoDeletion(deletion)
        XCTAssertFalse(awaitsServer)
        XCTAssertTrue(queued.allowsEditing("original"))

        // After reconciliation the receipt lives with the tree. A new
        // document with the old filename must never clear the restore notice.
        try await Listing(entries: [replacement], received: true, openDeletion: deletion).write(to: space.directory)
        let settled = try await reopen()
        XCTAssertEqual(settled.openDeletion, deletion)
        XCTAssertFalse(settled.allowsEditing("original"))
        // The projected restore can fail after the phone reconnects, for
        // example if another client has occupied the destination in the meantime.
        try await Listing(received: true, openDeletion: deletion).write(to: space.directory)
        let available = try await reopen()
        let pending = try await available.undoDeletion(deletion)
        XCTAssertTrue(pending)
        do {
            try await settled.files.replay(api: api, pending: [])
            XCTFail("The fixture server must be unreachable")
        } catch {}
        let waiting = try await reopen()
        XCTAssertEqual(waiting.entries, [original])
        XCTAssertEqual(waiting.openDeletion, deletion)
        XCTAssertFalse(waiting.allowsEditing("original"))
        let restore = try XCTUnwrap(waiting.fileChanges.first)
        XCTAssertEqual(restore.restoringID, deletion.id)
        XCTAssertNotNil(restore.error)
        waiting.selection = ["another"]
        try await waiting.loadLocal()
        XCTAssertNil(waiting.openDeletion)
        waiting.selection = ["original"]
        XCTAssertFalse(waiting.allowsEditing("original"))
        try await waiting.loadLocal()
        XCTAssertEqual(waiting.openDeletion, deletion)
        XCTAssertFalse(waiting.allowsEditing("original"))
        let projected = try await waiting.files.snapshot([], selected: "original", saved: nil)
        XCTAssertEqual(projected.deletion, deletion)
        try await waiting.files.cancel(id: restore.id)
        let cancelled = try await reopen()
        XCTAssertEqual(cancelled.openDeletion, deletion)
        XCTAssertTrue(cancelled.fileChanges.isEmpty)

        try await Listing(entries: [original], received: true, openDeletion: deletion).write(to: space.directory)
        let restored = try await reopen()
        XCTAssertNil(restored.openDeletion)
        XCTAssertTrue(restored.allowsEditing("original"))
    }

    func testDirectShareRefusalPersistsUntilAccessReturns() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var document = Document.empty(id: "shared", path: "Draft.md", state: "")
        document.owner = false
        document.permission = "edit"
        var listing = Listing(entries: [Entry(document)], singlePermission: "edit")
        XCTAssertThrowsError(try listing.markUnavailable(APIError(status: 503, message: "Retry later")))
        XCTAssertEqual(listing.singlePermission, "edit")
        for status in [403, 404] {
            let refusal = APIError(status: status, message: "Unavailable")
            XCTAssertTrue(try listing.markUnavailable(refusal))
            XCTAssertFalse(try listing.markUnavailable(refusal))
            try await listing.write(to: directory)
            listing = try await Listing.read(from: directory)
            XCTAssertEqual(listing.singlePermission, "unavailable")
            XCTAssertEqual(listing.entries.first?.id, document.id)
            XCTAssertEqual(listing.entries.first?.shared, false)
            document.permission = "view"
            document.edit = false
            XCTAssertTrue(try listing.updateSingle(document.id, from: document))
            XCTAssertEqual(listing.singlePermission, "view")
            XCTAssertEqual(listing.entries.first?.shared, true)
        }
    }

    @MainActor
    func testDirectShareRenameAndPermissionSurviveOfflineReopen() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var document = Document.empty(id: "shared", path: "Before.md", state: "")
        document.owner = false
        document.permission = "edit"
        var listing = Listing(entries: [Entry(document)])
        document.path = "After.txt"
        document.permission = "view"
        document.edit = false
        document.modified = 42
        XCTAssertThrowsError(try listing.updateSingle("another", from: document))
        XCTAssertEqual(listing.entries.first?.path, "Before.md")
        XCTAssertTrue(try listing.updateSingle("shared", from: document))
        XCTAssertFalse(try listing.updateSingle("shared", from: document))
        try await listing.write(to: directory)
        var reopened = try await Listing.read(from: directory)
        XCTAssertEqual(reopened.singlePermission, "view")
        XCTAssertEqual(reopened.entries.first?.suffix, ".txt")
        let widget = await WidgetSnapshot.recent(workspace: UUID(), entries: reopened.entries)
        XCTAssertEqual(widget.documents.first?.path, "After.txt")
        XCTAssertEqual(widget.documents.first?.modified, 42)
        document.permission = "edit"
        document.edit = true
        XCTAssertTrue(try reopened.updateSingle("shared", from: document))
    }

    @MainActor
    func testCreationFromNestedSearchRevealsEveryAncestor() throws {
        XCTAssertEqual(parentFolder("A/\u{0301}Draft.md"), "A")
        let data = Data(
            #"[{"path":"A","kind":"folder","shared":false},{"path":"A/B","kind":"folder","shared":false}]"#.utf8)
        let entries = try JSONDecoder().decode([Entry].self, from: data)
        var expanded: Set<String> = ["Elsewhere"]
        let draft = FileDraft(parent: "A/B", folder: false)
        draft.revealParent(in: &expanded)
        XCTAssertEqual(expanded, ["Elsewhere", "A", "A/B"])
        let rows = FileRow.rows(entries, byDate: false, search: "", expanded: expanded)
        XCTAssertEqual(rows.filter { draft.anchor($0.entry) }.map(\.id), ["/A/B"])
    }

    @MainActor
    func testRenameRetainsTextWhenOriginalDisappearsOrIsReplaced() {
        let original = Entry(Document.empty(id: "one", path: "Old.md", state: ""))
        let replacement = Entry(Document.empty(id: "two", path: "Old.md", state: ""))
        let draft = FileDraft(parent: "", folder: false, original: original)
        draft.value = "My new name.md"
        XCTAssertNotNil(draft.validation([]))
        XCTAssertFalse(draft.anchor(replacement))
        XCTAssertNotNil(draft.validation([replacement]))
        XCTAssertEqual(draft.value, "My new name.md")
        XCTAssertTrue(draft.anchor(original))
        XCTAssertNil(draft.validation([original]))
    }

    func testListingChangesUseOriginalOffsetsAndRejectOverlaps() throws {
        let rows = ["a", "b", "c"].map { Entry(Document.empty(id: $0, path: $0, state: "")) }
        let delta = Data(#"{"edits":[[0,1,[]],[2,1,[{"kind":"folder","path":"d","shared":false}]]]}"#.utf8)
        XCTAssertEqual(try TreeDelta.apply(delta, to: rows).map(\.path), ["b", "d"])
        for edits in ["[[0,2,[]],[1,1,[]]]", "[[4,0,[]]]", "[[1,9223372036854775807,[]]]"] {
            XCTAssertThrowsError(try TreeDelta.apply(Data("{\"edits\":\(edits)}".utf8), to: rows))
        }
    }

    func testUniversalLinksOnlyClaimSharesOnTheAssociatedHost() throws {
        let token = String(repeating: "a", count: 64)
        let id = UUID().uuidString.lowercased()
        let base = Address.workspace + "/s/" + token
        let link = try XCTUnwrap(Address.shared(URL(string: base + "?doc=" + id)!))
        XCTAssertEqual(link.selection, id)
        XCTAssertEqual(link.token, token)
        for value in [
            Address.workspace, base + "/preview.png", base + "/extra",
            "https://other.example/s/" + token, Address.workspace + "/s/invalid",
        ] {
            XCTAssertNil(Address.shared(URL(string: value)!))
        }
    }

    func testHTTPSLoginKeepsTheOwnerSessionWhenTheServerAlsoExpiresALegacyCookie() throws {
        let origin = URL(string: Address.workspace)!
        let header =
            "__Host-locdoc_owner=fixture; Path=/; HttpOnly; SameSite=Strict; Max-Age=31536000; Secure, "
            + "locdoc_owner=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0; Secure"
        let response = try XCTUnwrap(
            HTTPURLResponse(
                url: origin, statusCode: 200, httpVersion: nil,
                headerFields: ["Set-Cookie": header]))
        let api = try API(origin: origin, token: nil).authenticated(data: Data("{}".utf8), response: response)
        let request = try api.request("/api/config")
        XCTAssertTrue(request.value(forHTTPHeaderField: "Cookie")?.contains("__Host-locdoc_owner=fixture") == true)
    }

    func testLinkScopeAndQueryEncoding() throws {
        let token = String(repeating: "b", count: 64)
        let id = UUID().uuidString
        let address = try Address("https://notes.example/s/\(token)?doc=\(id)")
        XCTAssertEqual(address.selection, id)
        XCTAssertEqual(address.origin.absoluteString, "https://notes.example")
        let api = API(origin: address.origin, token: address.token)
        let request = try api.request("/ws/\(id)?epoch=3", socket: true)
        XCTAssertEqual(request.url?.absoluteString, "wss://notes.example/ws/\(id)?epoch=3&token=\(token)")
        XCTAssertThrowsError(try api.request("//example.org"))
        XCTAssertThrowsError(try Address("https://notes.example@other.example"))
        XCTAssertThrowsError(try Address("https://notes.example/s/"))
        let folder = ShareTarget.folder("A+B & C", identity: "original")
        XCTAssertEqual(folder.read, "/api/folders/share?path=A%2BB%20%26%20C")
        XCTAssertNoThrow(try folder.checkFolder("original"))
        XCTAssertThrowsError(try folder.checkFolder("replacement"))
        XCTAssertThrowsError(try folder.checkFolder(nil))
        XCTAssertThrowsError(try ShareTarget.folder("A", identity: nil).checkFolder("replacement"))
        XCTAssertNoThrow(try ShareTarget.document(id).checkFolder(nil))
    }

    func testOrphanedDraftRemainsReachableInFoldersAndSearch() {
        let file = Entry(Document.empty(id: "draft", path: "Gone/Notes.md", state: ""))
        for needle in ["", "Notes", "Gone"] {
            let input = TreeInput(
                entries: [file], byDate: false, needle: needle, expanded: [], collapsedMatches: [])
            XCTAssertEqual(input.rows().map(\.id), ["draft"])
        }
    }

    func testOfflineCountTracksOnlyListedCopiesAcrossChanges() {
        let file = Entry(Document.empty(id: "draft", path: "Notes.md", state: ""))
        var count = OfflineAvailability()
        count.rebuild([file]) { _ in false }
        count.update("unlisted", ready: true)
        XCTAssertEqual(count.ready, 0)
        count.update("draft", ready: true)
        count.update("draft", ready: true)
        XCTAssertEqual(count.ready, 1)
        count.update("draft", ready: false)
        XCTAssertEqual(count.ready, 0)
        count.rebuild([file]) { _ in true }
        XCTAssertEqual(count.ready, 1)
        count.rebuild([]) { _ in true }
        XCTAssertEqual(count.total, 0)
        XCTAssertEqual(count.ready, 0)
    }

    func testWorkspaceLabelsUseCachedPathsAndDistinguishEqualNames() {
        func share(_ id: String) -> Workspace {
            let api = API(origin: URL(string: "https://notes.example")!, token: id)
            return Workspace(id: UUID(), scope: "fixture", api: api, name: "", folder: nil, single: id)
        }
        let a = share("first")
        let b = share("second")
        let c = share("third")
        let labels = Workspace.pickerLabels(
            [a, b, c], paths: [a.id: "Notes.md", b.id: "Notes.md", c.id: "Script.fountain"])
        XCTAssertEqual(labels[c.id], "Script.fountain")
        XCTAssertTrue(labels[a.id]?.hasPrefix("Notes.md") == true)
        XCTAssertNotEqual(labels[a.id], labels[b.id])
    }

    func testNestedRecencyAndSearch() throws {
        let data = Data(
            #"""
            [{"path":"A","kind":"folder","shared":false},
             {"path":"B","kind":"folder","shared":false},
             {"path":"B/z.md","kind":"file","shared":false,"id":"1","modified":20},
             {"path":"A/a.md","kind":"file","shared":false,"id":"2","modified":10}]
            """#.utf8)
        let entries = try JSONDecoder().decode([Entry].self, from: data)
        XCTAssertEqual(FileRow.rows(entries, byDate: false, search: "", expanded: ["B"]).map(\.id), ["/B", "1", "/A"])
        XCTAssertEqual(FileRow.rows(entries, byDate: true, search: "", expanded: []).map(\.id), ["1", "2"])
        XCTAssertEqual(FileRow.rows(entries, byDate: false, search: "Z", expanded: []).map(\.id), ["1"])
    }

    @MainActor
    func testOfflineCommentSurvivesReopenAndDuplicateSubmission() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let api = API(origin: URL(string: "http://localhost:1")!, token: nil)
        let doc = try await SyncSession.create(path: "Notes.md", directory: directory)
        let body = try JSONEncoder().encode(["body": "Check this", "name": "Alex", "requestId": UUID().uuidString])
        for _ in 0..<2 {
            let sent = try await EditorCache(directory: directory).comment(api: api, id: doc.id, thread: "", body: body)
            XCTAssertFalse(sent)
        }
        let items = try await CommentJournal.shared.pending(directory)
        XCTAssertEqual(items.count, 1)
        let data = try await EditorCache(directory: directory).comments(api: api, id: doc.id)
        struct Response: Decodable { let comments: [EditorThread] }
        let rows = try JSONDecoder().decode(Response.self, from: data).comments
        XCTAssertEqual(rows.map(\.body), ["Check this"])
    }

    @MainActor
    func testNativeTypingPersistsAfterClosingLongDocument() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let api = API(origin: URL(string: "http://localhost:1")!, token: nil)
        let id = UUID().uuidString
        let replica = try Replica()
        let source = "# Notes\n\n" + String(repeating: "A long paragraph with **bold** text and שלום.\n", count: 12000)
        _ = try replica.edit(TextEdit(range: NSRange(location: 0, length: 0), text: source))
        let doc = Document.empty(id: id, path: "Notes.md", state: try replica.snapshot().base64EncodedString())
        try await SyncSession.cache(doc, directory: directory)
        let session = SyncSession(id: id, api: api, directory: directory)
        let start = ContinuousClock.now
        let worker = Task { await session.run() }
        defer { worker.cancel() }
        while !session.editable && start.duration(to: .now) < .seconds(10) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(session.editable)
        let controls = EditorControls(editing: true)
        let editor = EditorSurface(
            session: session, controls: controls, api: api, directory: directory,
            style: EditorStyle(format: "md", size: 15, face: "JetBrains Mono"))
        let host = UIHostingController(rootView: editor)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        let view = try XCTUnwrap(controls.view)
        XCTAssertTrue(view.isEditable)
        let opened = ContinuousClock.now
        view.selectedRange = NSRange(location: 8, length: 0)
        for _ in 0..<50 { view.insertText("🙂") }
        let typed = ContinuousClock.now
        print(
            "Native editor, \(source.utf8.count) bytes. Open including 100ms layout wait \(start.duration(to: opened)), 50 insertions \(opened.duration(to: typed))"
        )
        XCTAssertEqual(session.text.utf16.count, source.utf16.count + 100)
        XCTAssertEqual(view.textStorage.length, session.text.utf16.count)
        worker.cancel()
        await worker.value
        let reopened = try await SyncStore(directory: directory).load(id)
        XCTAssertTrue(reopened?.text == session.text)
        XCTAssertNotNil(reopened?.revision)
    }
}

extension WorkspaceTests {
    @MainActor
    func testPrefetchContinuesPastFailureAndRetriesOnlyUnfinishedVersions() async throws {
        let data = Data(
            #"""
            [{"path":"Failed.md","kind":"file","shared":false,"id":"a","modified":4,"offlineVersion":"2"},
             {"path":"Next.md","kind":"file","shared":false,"id":"b","modified":3,"offlineVersion":"1"},
             {"path":"Open.md","kind":"file","shared":false,"id":"c"},
             {"path":"Dirty.md","kind":"file","shared":false,"id":"d"}]
            """#.utf8)
        let listing = Listing(entries: try JSONDecoder().decode([Entry].self, from: data))
        var attempts = [String]()
        var saved = [String: OfflineCopy]()
        let issue = await listing.prefetch(copies: saved, pending: ["d"], selected: "c") { id, version in
            attempts.append(id)
            if id == "a" { throw SyncFailure("Media unavailable") }
            saved[id] = OfflineCopy(file: version, media: [])
        }
        XCTAssertEqual(attempts, ["a", "b"])
        XCTAssertTrue(issue?.contains("Failed.md") == true)
        attempts.removeAll()
        let retry = await listing.prefetch(copies: saved, pending: ["d"], selected: "c") { id, _ in
            attempts.append(id)
        }
        XCTAssertNil(retry)
        XCTAssertEqual(attempts, ["a"])
    }

    @MainActor
    func testPartialDownloadsAndSameSecondReplacementsAreRetried() async throws {
        let data = Data(
            #"""
            [{"path":"A.md","kind":"file","shared":false,"id":"a","modified":4,"offlineVersion":"2"},
             {"path":"B.md","kind":"file","shared":false,"id":"b","modified":3,"offlineVersion":"1"},
             {"path":"C.md","kind":"file","shared":false,"id":"c","modified":2,"offlineVersion":"1"}]
            """#.utf8)
        let listing = Listing(entries: try JSONDecoder().decode([Entry].self, from: data))
        var old = listing.entries[0]
        old.offlineVersion = "1"
        let copies = [
            "a": OfflineCopy(file: OfflineVersion(old), media: []),
            "b": OfflineCopy(file: OfflineVersion(listing.entries[1]), media: nil),
            "c": OfflineCopy(file: OfflineVersion(listing.entries[2]), media: []),
        ]
        var attempts = [String]()
        let failure = await listing.prefetch(copies: copies, pending: [], selected: nil) { id, _ in
            attempts.append(id)
        }
        XCTAssertNil(failure)
        XCTAssertEqual(attempts, ["a", "b"])
    }

    @MainActor
    func testOfflineCompletionSurvivesRestartAndExpiresOnDocumentOrMediaChange() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SyncStore(directory: directory)
        let doc = try await SyncSession.create(path: "Example.md", directory: directory)
        var entry = Entry(doc)
        entry.offlineVersion = "version-1"
        let version = OfflineVersion(entry)
        let media = OfflineMedia(path: "photo.png", version: "1", bytes: 10)
        let copy = OfflineCopy(file: version, media: [media])
        XCTAssertFalse(copy.needsCheck(at: copy.checked.addingTimeInterval(59)))
        XCTAssertTrue(copy.needsCheck(at: copy.checked.addingTimeInterval(60)))
        let stable = OfflineCopy(file: version, media: [], mutable: false)
        let discussion = OfflineCopy(file: version, media: [], mutable: true)
        XCTAssertFalse(stable.needsCheck(at: stable.checked.addingTimeInterval(86400)))
        XCTAssertTrue(discussion.needsCheck(at: discussion.checked.addingTimeInterval(60)))
        let empty = try await store.offlineCopies()
        XCTAssertNil(empty[doc.id], "Text alone is incomplete")
        try await store.markOffline(doc.id, copy)
        let saved = try await SyncStore(directory: directory).offlineCopies()
        XCTAssertEqual(saved[doc.id]?.file, version)
        entry.offlineVersion = "version-2"
        XCTAssertNotEqual(saved[doc.id]?.file, OfflineVersion(entry))
        let replica = try Replica()
        let update = try replica.edit(TextEdit(range: NSRange(location: 0, length: 0), text: "New"))
        store.submit(.append(update, revision: "edit"), id: doc.id) { XCTAssertNil($0) }
        let afterEdit = try await store.offlineCopies()
        XCTAssertNil(afterEdit[doc.id])
        try await store.markOffline(doc.id, copy)
        store.submit(.invalidateOffline, id: doc.id) { XCTAssertNil($0) }
        let afterMediaChange = try await store.offlineCopies()
        XCTAssertNil(afterMediaChange[doc.id])
    }

    @MainActor
    func testSignOutChecksEarlierWritesAndRefusesNewDraftsUntilReopened() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let gate = WorkspaceWrites.shared
        defer {
            gate.reopen(directory)
            try? FileManager.default.removeItem(at: directory)
        }
        try gate.begin(directory)
        XCTAssertThrowsError(try gate.close(directory))
        gate.end(directory)
        _ = try await SyncSession.create(path: "First.md", directory: directory)
        try gate.close(directory)
        do {
            try await Library.requireClean(directory)
            XCTFail("Sign-out must retain offline creations.")
        } catch is APIError {}
        do {
            _ = try await SyncSession.create(path: "Late.md", directory: directory)
            XCTFail("A delayed callback cannot insert a new draft during sign-out.")
        } catch is SyncFailure {}
        let files = FileQueue(directory: directory)
        do {
            try await files.enqueue(kind: "create-folder", entry: nil, path: "Late", entries: [])
            XCTFail("File requests must respect sign-out too.")
        } catch is SyncFailure {}
        gate.reopen(directory)
        let docs = try await SyncSession.localDocuments(directory: directory)
        XCTAssertEqual(docs.map(\.path), ["First.md"])
        _ = try await SyncSession.create(path: "Second.md", directory: directory)
    }

    @MainActor
    func testLateReadCannotRecreateSignedOutCache() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try WorkspaceWrites.shared.close(directory)
        try await Library.requireClean(directory)
        try await SyncStore.removeSignedOutDirectory(directory)
        do {
            _ = try await SyncStore(directory: directory).offlineCopies()
            XCTFail("A retired workspace cannot reopen SQLite.")
        } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }
}

extension WorkspaceTests {
    func testWidgetShowsBoundedByDateRowsAndWritesOnlyChangedMetadata() async throws {
        let workspace = UUID()
        var entries = (0..<24).map { index in
            var document = Document.empty(
                id: UUID().uuidString.lowercased(), path: "Notes/\(index).md", state: "private-state")
            document.modified = Int64(index / 2)
            document.shareUrl = "private-share"
            document.mediaToken = "private-token"
            return Entry(document)
        }
        entries[23].title = "Display title"
        var folder = entries[0]
        folder.kind = "folder"
        folder.modified = 1000
        entries.append(folder)
        let snapshot = await WidgetSnapshot.recent(workspace: workspace, entries: entries)
        XCTAssertEqual(snapshot.documents.count, 12)
        XCTAssertEqual(snapshot.documents.prefix(4).map(\.title), ["22", "Display title", "20", "21"])
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertTrue(try WidgetSnapshot.replace(snapshot, at: file))
        XCTAssertFalse(try WidgetSnapshot.replace(snapshot, at: file))
        let bytes = try Data(contentsOf: file)
        XCTAssertEqual(try JSONDecoder().decode(WidgetSnapshot.self, from: bytes), snapshot)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("private-"))
        let switched = WidgetSnapshot(workspace: UUID(), documents: [])
        XCTAssertTrue(try WidgetSnapshot.replace(switched, at: file))
        XCTAssertEqual(try JSONDecoder().decode(WidgetSnapshot.self, from: Data(contentsOf: file)), switched)
        XCTAssertTrue(try WidgetSnapshot.replace(nil, at: file))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(try WidgetSnapshot.replace(nil, at: file))
    }

    @MainActor
    func testWidgetTapSelectsExactOfflineIDAndRejectsStaleWorkspace() async throws {
        let id = UUID().uuidString.lowercased()
        let api = API(origin: URL(string: "http://localhost:1")!, token: nil)
        let space = Workspace(id: UUID(), scope: "fixture", api: api, name: "", folder: nil, single: nil)
        let row = WidgetDocument(id: id, title: "Notes", path: "Private/Notes.md", modified: nil, shared: false)
        let url = row.url(workspace: space.id)
        XCTAssertFalse(url.absoluteString.contains("Private"))
        XCTAssertEqual(WidgetSnapshot.destination(url, in: space), id)
        let single = Workspace(
            id: space.id, scope: "fixture", api: api, name: "", folder: nil, single: UUID().uuidString)
        XCTAssertNil(WidgetSnapshot.destination(url, in: single))
        for invalid in [
            row.url(workspace: UUID()), url.appending(path: "extra"),
            URL(string: url.absoluteString + "?token=anything")!,
            URL(string: "locdoc://document/\(space.id)/invalid")!,
        ] {
            XCTAssertNil(WidgetSnapshot.destination(invalid, in: space))
        }
        let key = space.id.uuidString
        defer { UserDefaults.standard.removeObject(forKey: key) }
        XCTAssertNil(Library.widgetFile, "Fixtures must never publish to the live widget")
        let library = Library()
        library.spaces = [space]
        library.open(row.url(workspace: UUID()))
        XCTAssertNil(UserDefaults.standard.string(forKey: key))
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let other = UUID().uuidString.lowercased()
        for (key, folder) in [(id, "Private"), (other, "Other")] {
            let replica = try Replica()
            _ = try replica.edit(TextEdit(range: NSRange(location: 0, length: 0), text: folder))
            let doc = Document.empty(
                id: key, path: folder + "/Notes.md", state: try replica.snapshot().base64EncodedString())
            try await SyncSession.cache(doc, directory: directory)
        }
        UserDefaults.standard.set(other, forKey: key)
        library.open(url)
        let selected = try XCTUnwrap(Shelf(space).selection.last)
        XCTAssertEqual(selected, id)
        let session = SyncSession(id: selected, api: api, directory: directory)
        let worker = Task { await session.run() }
        defer { worker.cancel() }
        let deadline = ContinuousClock.now + .seconds(5)
        while !session.ready && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(session.text, "Private")
        worker.cancel()
        await worker.value
    }

    #if os(iOS)
        @MainActor
        func testWidgetAppGroupIsReachableWithoutChangingTheTimeline() throws {
            XCTAssertNil(Library.widgetFile)
            let file = try XCTUnwrap(WidgetSnapshot.file, "Check the App Group entitlement on the signed host")
            let probe = file.deletingLastPathComponent().appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: probe) }
            let snapshot = WidgetSnapshot(workspace: UUID(), documents: [])
            XCTAssertTrue(try WidgetSnapshot.replace(snapshot, at: probe))
            XCTAssertEqual(WidgetSnapshot.read(from: probe), snapshot)
        }
    #endif
}

extension WorkspaceTests {
    func testOfflineRequestsLeaveRoomForOtherClientsAcrossMinuteBoundaries() throws {
        var schedule = DownloadSchedule()
        let start = ContinuousClock.now
        var now = start
        var sent = [ContinuousClock.Instant]()
        for _ in 0..<1200 {
            while let deadline = try schedule.reserve(at: now) {
                XCTAssertGreaterThan(deadline, now)
                now = deadline
            }
            sent.append(now)
        }
        XCTAssertEqual(sent.prefix(5).last, start)
        XCTAssertGreaterThan(sent[5], start)
        for index in 180..<sent.count {
            XCTAssertGreaterThanOrEqual(sent[index], sent[index - 180] + .seconds(60))
        }
        // A long suspension must not accumulate an unlimited burst.
        now += .seconds(3600)
        for _ in 0..<5 { XCTAssertNil(try schedule.reserve(at: now)) }
        XCTAssertNotNil(try schedule.reserve(at: now))
    }

    func testOfflineCooldownSurvivesRetriesAndHonorsRetryAfter() throws {
        var schedule = DownloadSchedule()
        let start = ContinuousClock.now
        schedule.pause(at: start, retryAfter: nil)
        XCTAssertThrowsError(try schedule.reserve(at: start + .seconds(60))) {
            XCTAssertEqual(($0 as? APIError)?.status, 429)
        }
        XCTAssertNil(try schedule.reserve(at: start + .seconds(61)))
        schedule.pause(at: start + .seconds(62), retryAfter: "120")
        schedule.pause(at: start + .seconds(63), retryAfter: "1")
        XCTAssertThrowsError(try schedule.reserve(at: start + .seconds(181)))
        XCTAssertNil(try schedule.reserve(at: start + .seconds(182)))
    }

    @MainActor
    func testRateLimitStopsTheEntirePrefetchPass() async {
        let entries = (0..<500).map { Entry(Document.empty(id: String($0), path: "Notes.md", state: "")) }
        var count = 0
        let issue = await Listing(entries: entries).prefetch(copies: [:], pending: [], selected: nil) { _, _ in
            count += 1
            throw APIError(status: 429, message: "Try again later")
        }
        XCTAssertEqual(count, 1)
        XCTAssertEqual(issue, "Try again later")
    }
}
