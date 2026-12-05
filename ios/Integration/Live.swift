import Foundation

/// Runs the app's HTTP, WebSocket, persistence and replica code on macOS.
/// Two independent stores simulate a phone and another writer.
@main @MainActor
struct Live {
    struct Share: Decodable { let shareUrl: String? }

    static func require(_ condition: Bool, _ reason: String) throws {
        if !condition { throw SyncFailure(reason) }
    }

    static func until(_ reason: String, _ session: SyncSession, _ done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !done() {
            guard ContinuousClock.now < deadline else {
                throw SyncFailure("\(reason): \(session.status), \(session.error ?? "no error")")
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    static func main() async {
        do { try await exercise() } catch {
            print("Native integration failed: \(error)")
            exit(1)
        }
    }

    static func exercise() async throws {
        func endpoint(_ index: Int) -> API {
            API(origin: URL(string: "http://127.0.0.1:\(CommandLine.arguments[index])")!, token: nil)
        }
        let online = try await endpoint(1).login(key: readLine()!)
        let offline = endpoint(2)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let phone = root.appendingPathComponent("phone")
        let desktop = root.appendingPathComponent("desktop")
        defer { try? FileManager.default.removeItem(at: root) }

        let document = try await SyncSession.create(path: "Native.md", directory: phone)
        let id = document.id
        let path = "/api/docs/\(id)"
        func share(_ permission: String) async throws -> String? {
            let body = try JSONEncoder().encode(["permission": permission])
            let bytes = try await online.data(path + "/share", method: "POST", body: body)
            return try JSONDecoder().decode(Share.self, from: bytes).shareUrl
        }
        func insert(_ session: SyncSession, _ offset: Int, _ value: String) throws {
            try require(
                session.edit(TextEdit(range: NSRange(location: offset, length: 0), text: value)),
                "Expected edit permission, got \(session.status)")
        }
        let first = SyncSession(id: id, api: offline, directory: phone)
        let creating = Task { await first.run() }
        try await until("Offline creation", first) { first.editable }
        try insert(first, 0, "🍊")
        first.stopCapturing()
        try insert(first, 2, "temporary")
        try first.undo()
        try require(first.text == "🍊" && first.canRedo, "Offline undo lost its capture boundary")
        creating.cancel()
        await creating.value
        try await SyncSession.replay(id: id, api: online, directory: phone)
        let created: Document = try await online.get(path)
        try require(created.content == "🍊", "Replayed creation lost its first edit")
        let visible = try await SyncSession.localDocuments(directory: phone)
        try require(visible.contains { $0.id == id }, "Confirmed file vanished before the listing was saved")
        print("Offline creation and journal replay passed.")

        // A peer attached a conversation after X. Undoing X would escape
        // its opening delimiter. The refusal must never reach the server.
        let probe = try await SyncSession.create(path: "Undo.txt", directory: phone)
        let editor = SyncSession(id: probe.id, api: online, directory: phone)
        let worker = Task { await editor.run() }
        defer { worker.cancel() }
        try await until("Undo connection", editor) { editor.editable && editor.canPrepareOffline }
        try insert(editor, 0, "A\\")
        editor.stopCapturing()
        try insert(editor, 2, "X")
        try await until("Original text", editor) { editor.canPrepareOffline }
        let comments = "/api/docs/\(probe.id)/comments"
        let note = try JSONEncoder().encode(["name": "Sam", "body": "Hello", "requestId": UUID().uuidString])
        _ = try await online.data(comments, method: "POST", body: note)
        try await until("Incoming conversation", editor) { editor.text.contains("[[comment") }
        let before = editor.text
        do {
            try editor.undo()
            throw URLError(.badServerResponse)
        } catch  where error.localizedDescription.contains("conversation") {}
        try require(editor.text == before, "Unsafe undo changed the local document")
        try require(editor.canUndo, "Refusal discarded undo history")
        try insert(editor, 0, "Next ")
        try await until("Edit after refused undo", editor) { editor.canPrepareOffline }
        let saved: Document = try await online.get("/api/docs/\(probe.id)")
        let listing = try JSONSerialization.jsonObject(with: await online.data(comments)) as? [String: Any]
        try require(
            saved.content == "Next " + before && (listing?["comments"] as? [Any])?.count == 1,
            "Undo lost the conversation or broke the next sync")
        worker.cancel()
        await worker.value
        print("Collaborator conversation survived refused undo and subsequent sync.")

        guard let url = try await share("edit"), let token = try Address(url).token else {
            throw SyncFailure("Missing edit link")
        }
        let guest = API(origin: online.origin, token: token)
        let opened: Configuration = try await guest.get("/api/open/\(token)")
        try require(opened.document?.edit == true && !opened.owner, "Incorrect link scope")
        let other = SyncSession(id: id, api: guest, directory: desktop)
        other.setName("Desktop")
        let live = Task { await other.run() }
        defer { live.cancel() }
        try await until("Guest connection", other) { other.editable && other.status == "Saved to disk" }

        let disconnected = SyncSession(id: id, api: offline, directory: phone)
        let drafting = Task { await disconnected.run() }
        try await until("Reopen cached document", disconnected) { disconnected.editable }
        try insert(disconnected, 0, "phone ")
        try insert(other, 2, " desktop")
        drafting.cancel()
        await drafting.value
        try require(try await SyncSession.pendingIDs(directory: phone).contains(id), "Lost offline revision")
        try await until("Guest receipt", other) { !other.pending }
        let resumed = SyncSession(id: id, api: online, directory: phone)
        resumed.setName("Phone")
        let connected = Task { await resumed.run() }
        defer { connected.cancel() }
        try await until("Concurrent merge", resumed) {
            resumed.text == "phone 🍊 desktop" && other.text == resumed.text && !resumed.pending
        }
        try await resumed.catchUp()
        resumed.select(NSRange(location: 6, length: 2))
        try await until("Remote selection", other) {
            other.people.contains { $0.name == "Phone" && $0.selection == NSRange(location: 6, length: 2) }
        }
        other.stopCapturing()
        try insert(other, other.text.utf16.count, "!")
        try await until("Live edit", resumed) { resumed.text == "phone 🍊 desktop!" && !other.pending }
        try require(try await SyncSession.pendingIDs(directory: phone).isEmpty, "Receipt was not persisted")
        try require(!resumed.canUndo, "Peer edits or journal replay entered local history")
        try insert(resumed, 0, "new ")
        try await until("Peer insertion", other) { other.text == "new phone 🍊 desktop!" }
        try other.undo()
        try await until("Shared undo", resumed) { resumed.text == "new phone 🍊 desktop" && !other.pending }
        try other.redo()
        try await until("Shared redo", resumed) { resumed.text == "new phone 🍊 desktop!" && !other.pending }
        try resumed.undo()
        try await until("Independent undo", other) { other.text == "phone 🍊 desktop!" && !resumed.pending }
        print("Concurrent merge, live update, independent undo/redo, presence and durable receipt passed.")

        // A third copy misses the permission change while editing offline.
        let delayed = root.appendingPathComponent("delayed")
        try await SyncSession.cache(guest.get(path), directory: delayed)
        let stale = SyncSession(id: id, api: offline, directory: delayed)
        let writing = Task { await stale.run() }
        try await until("Offline guest", stale) { stale.editable }
        try insert(stale, 0, "unpublished ")
        writing.cancel()
        await writing.value
        _ = try await share("view")
        try await until("Permission downgrade", other) { other.document?.edit == false }
        try require(
            !other.edit(TextEdit(range: NSRange(location: 0, length: 0), text: "bad")), "View link accepted an edit")
        try require(!other.canUndo && !other.canRedo, "View-only access exposed history commands")
        let previous = other.text
        do { try other.undo() } catch is SyncFailure {}
        try require(other.text == previous && !other.pending, "View-only undo changed the document")
        _ = try await share("private")
        do {
            _ = try await guest.data("/api/open/\(token)")
            throw SyncFailure("Revoked link remained open")
        } catch let error as APIError where error.status == 404 {}
        let revoked = SyncSession(id: id, api: guest, directory: delayed)
        let recovery = Task { await revoked.run() }
        defer { recovery.cancel() }
        try await until("Recovery after revocation", revoked) { revoked.needsRecovery }
        try require(!revoked.editable && revoked.text.hasPrefix("unpublished "), "Revocation lost the local draft")
        try require(try await SyncSession.pendingIDs(directory: delayed).contains(id), "Revocation cleared the journal")
        guard let confirmed = revoked.recoveryDraft else { throw SyncFailure("Missing recovery action") }
        try await revoked.discardDraft(confirmed)
        try require(try await SyncSession.pendingIDs(directory: delayed).isEmpty, "Revoked draft blocked sign-out")
        try require(try await SyncStore(directory: delayed).load(id) == nil, "Discard retained stale replica")
        print("Edit link, downgrade, revocation and confirmed local discard passed.")
        try await folderShare(online)
        try await queuedFiles(online, offline: offline, directory: phone)
        try await orderedCreation(online, directory: root.appendingPathComponent("ordered"))
        try await attachment(online, offline: offline, directory: phone)
    }

    static func folderShare(_ owner: API) async throws {
        for (kind, path) in [("folder", "Stories"), ("file", "Stories/Scene.fountain")] {
            let body = try JSONEncoder().encode(["kind": kind, "path": path])
            _ = try await owner.data("/api/files", method: "POST", body: body)
        }
        let grant = try JSONEncoder().encode(["path": "Stories", "permission": "view"])
        let bytes = try await owner.data("/api/folders/share", method: "POST", body: grant)
        guard let link = try JSONDecoder().decode(Share.self, from: bytes).shareUrl,
            let token = try Address(link).token
        else { throw SyncFailure("Missing folder link") }
        let guest = API(origin: owner.origin, token: token)
        let opened: Configuration = try await guest.get("/api/open/\(token)")
        try require(opened.folder?.name == "Stories" && opened.document?.edit == false, "Incorrect folder grant")
        guard let tree = try await guest.tree(tag: nil), let tag = tree.tag else {
            throw SyncFailure("Missing folder listing or validator")
        }
        guard let id = opened.document?.id else { throw SyncFailure("Missing shared document") }
        try require(tree.entries.compactMap(\.id) == [id], "Wrong folder listing")
        try require(
            try await guest.tree(tag: tag, entries: tree.entries) == nil, "Unchanged listing was downloaded again")
        print("Folder link, scoped listing and conditional refresh passed.")
    }

    static func orderedCreation(_ api: API, directory: URL) async throws {
        let queue = FileQueue(directory: directory)
        let store = SyncStore(directory: directory)
        try await queue.enqueue(kind: "create-folder", entry: nil, path: "Parent", entries: [])
        let child = try await SyncSession.create(path: "Parent/Page.md", directory: directory)
        let foreground = SyncSession(id: child.id, api: api, directory: directory)
        let open = Task { await foreground.run() }
        defer { open.cancel() }
        try await until("Waiting for parent creation", foreground) { foreground.error != nil }
        try require(foreground.editable, "A pending parent should not prevent local edits")
        try await queue.replay(api: api, pending: [child.id])
        foreground.retry()
        try await until("Foreground creation", foreground) { !foreground.pending }
        open.cancel()
        await open.value

        guard let tree = try await api.tree(tag: nil)?.entries,
            let parent = tree.first(where: { $0.path == "Parent" })
        else { throw SyncFailure("Missing parent") }
        try await queue.enqueue(kind: "move-folder", entry: parent, path: "Renamed", entries: tree)
        let next = try await SyncSession.create(path: "Renamed/Next.md", directory: directory)
        do {
            try await SyncSession.replay(id: next.id, api: api, directory: directory)
            throw URLError(.badServerResponse)
        } catch is SyncFailure {}
        try await queue.replay(api: api, pending: [next.id])
        try await SyncSession.replay(id: next.id, api: api, directory: directory)
        let moved: Document = try await api.get("/api/docs/\(child.id)")
        try require(moved.path == "Renamed/Page.md", "Child creation overtook parent move")

        // A different device takes two successive names. Relaunch after each
        // refusal and ensure only the phone's own draft reaches the third one.
        let local = try await SyncSession.create(path: moved.path, directory: directory)
        guard let loaded = try await store.load(local.id) else { throw SyncFailure("Missing draft") }
        let delta = try loaded.replica.edit(.init(range: NSRange(location: 0, length: 0), text: "keep me"))
        store.submit(.append(delta, revision: "draft"), id: local.id) { _ in }
        func refused() async throws {
            do {
                try await SyncSession.replay(id: local.id, api: api, directory: directory)
                throw SyncFailure("Expected a name collision")
            } catch let error as APIError where [400, 409].contains(error.status) {}
        }
        try await refused()
        var renamed = parent
        renamed.path = "Renamed"
        try await queue.enqueue(
            kind: "move-file", entry: Entry(local), path: "Renamed/Next.md", entries: [renamed, Entry(local)])
        try await refused()
        var second = Entry(local)
        second.path = "Renamed/Next.md"
        try await queue.enqueue(
            kind: "move-file", entry: second, path: "Renamed/Recovered.md", entries: [renamed, second])
        try await SyncSession.replay(id: local.id, api: api, directory: directory)
        let recovered: Document = try await api.get("/api/docs/\(local.id)")
        let original: Document = try await api.get("/api/docs/\(child.id)")
        try require(recovered.path == "Renamed/Recovered.md" && recovered.content == "keep me", "Lost renamed draft")
        try require(original.path == moved.path && original.content.isEmpty, "Replaced another device's document")
        try require(try await !queue.hasPending(), "Renames still blocked the queue")

        // Simulate a lost response by committing the exact create without
        // advancing the local journal. An ordinary rename must still replay.
        let lost = try await SyncSession.create(path: "Lost.md", directory: directory)
        guard let request = try await store.load(lost.id)?.creation?.request else {
            throw SyncFailure("Missing request")
        }
        let body = ["kind": "create-file", "id": request.id, "document": lost.id, "path": request.path]
        _ = try await api.data("/api/offline/file", method: "POST", body: JSONEncoder().encode(body))
        try await queue.enqueue(kind: "move-file", entry: Entry(lost), path: "Found.md", entries: [Entry(lost)])
        try await SyncSession.replay(id: lost.id, api: api, directory: directory)
        try await queue.replay(api: api, pending: [])
        let found: Document = try await api.get("/api/docs/\(lost.id)")
        try require(found.path == "Found.md", "Lost creation receipt stranded the rename")
        print("Ordered offline creation, repeated collisions and lost creation receipts passed.")
    }

    static func undoDeletion(_ owner: API, offline: API, directory: URL, folder: String) async throws {
        let queue = FileQueue(directory: directory)
        guard let base = try await owner.tree(tag: nil)?.entries,
            let parent = base.first(where: { $0.path == folder }),
            let file = base.first(where: { $0.parent == folder && $0.id != nil }),
            let id = file.id
        else { throw SyncFailure("Missing Undo fixture") }

        // Lock user input while the last edit is still awaiting its receipt.
        // Otherwise deletion either loses that edit or waits indefinitely.
        var writable = true
        let editor = SyncSession(id: id, api: owner, directory: directory) { writable }
        let worker = Task { await editor.run() }
        defer { worker.cancel() }
        try await until("Open before delete", editor) { editor.canPrepareOffline && editor.editable }
        let edit = TextEdit(range: NSRange(location: 0, length: 0), text: "Before delete\n")
        try require(editor.edit(edit), "Initial edit failed")
        writable = false
        try require(!editor.edit(edit) && !editor.canUndo, "Deleted document still accepts input")
        try await until("Receipt while read-only", editor) { editor.canPrepareOffline }

        // The listing can reconcile and retire the delete before the user taps Undo.
        let removal = try await queue.enqueue(kind: "delete-folder", entry: parent, path: folder, entries: base).id
        try await queue.replay(api: owner, pending: [])
        let absent = try await owner.tree(tag: nil)?.entries ?? []
        try require(!absent.contains { $0.id == id }, "Folder was not removed")
        guard let receipt = try await queue.confirmedDeletion(of: id) else {
            throw SyncFailure("Missing selected folder receipt")
        }
        try require(receipt.id == removal && editor.text.hasPrefix(edit.text), "Lost the open document")
        try await queue.reconciled()
        try await queue.enqueue(
            kind: "restore", entry: nil, path: folder, entries: absent, trashID: removal, undoEntries: [parent, file])
        let projected = try await FileQueue(directory: directory).project(absent)
        try require(projected.contains { $0.id == id }, "Undo lost the local copy after reconciliation")
        try await queue.replay(api: owner, pending: [])
        try await queue.reconciled()
        writable = true
        editor.retry()
        try await until("Restore open document", editor) { editor.canPrepareOffline && editor.editable }
        worker.cancel()
        await worker.value

        // After a timeout, the delete may have reached the server or still
        // be in flight. Undo must work even if a newer local edit is waiting.
        let before: Document = try await owner.get("/api/docs/\(id)")
        try require(before.content.hasPrefix(edit.text), "Restore lost the edit queued before deletion")
        for applied in [false, true] {
            let request = try await queue.enqueue(kind: "delete-file", entry: file, path: file.path, entries: [file]).id
            do { try await queue.replay(api: offline, pending: []) } catch is URLError {}
            let command = ["id": request, "kind": "delete-file", "document": id, "from": file.path, "path": file.path]
            let body = try JSONEncoder().encode(command)
            if applied { _ = try await owner.data("/api/offline/file", method: "POST", body: body) }
            try await queue.enqueue(
                kind: "restore", entry: nil, path: file.path, entries: [], trashID: request, undoEntries: [file])
            let reopened = FileQueue(directory: directory)
            try await reopened.replay(api: owner, pending: [id])
            try require(try await !reopened.hasPending(), "Uncertain delete blocked Undo")
            if !applied {
                // Deliver the original request late. It must leave the file alone.
                _ = try await owner.data("/api/offline/file", method: "POST", body: body)
            }
            let restored: Document = try await owner.get("/api/docs/\(id)")
            try require(restored.path == file.path && restored.content == before.content, "Undo changed the document")
            try await reopened.reconciled()
        }
        print("Undo after reconciliation, late deletion and lost delete response passed.")
    }

    static func queuedFiles(_ owner: API, offline: API, directory: URL) async throws {
        let queue = FileQueue(directory: directory)
        guard let base = try await owner.tree(tag: nil)?.entries,
            let scene = base.first(where: { $0.path == "Stories/Scene.fountain" }),
            let id = scene.id
        else { throw SyncFailure("Missing scene") }
        try await queue.enqueue(kind: "create-folder", entry: nil, path: "Drafts", entries: base)
        try await queue.enqueue(
            kind: "move-file", entry: scene, path: "Drafts/Revised.fountain", entries: try await queue.project(base))
        let moved = try await queue.project(base)
        let folder = moved.first { $0.path == "Drafts" }
        try await queue.enqueue(kind: "move-folder", entry: folder, path: "Final", entries: moved)
        let final = try await queue.project(base)
        try await queue.enqueue(
            kind: "delete-folder", entry: final.first { $0.path == "Final" },
            path: "Final", entries: final)
        guard let trash = try await queue.items().first(where: { $0.deletedPath == "Final" }) else {
            throw SyncFailure("Missing queued deletion")
        }
        try await queue.enqueue(kind: "restore", entry: nil, path: "Final", entries: [], trashID: trash.id)
        do { try await queue.replay(api: offline, pending: []) } catch is URLError {}
        let reopened = FileQueue(directory: directory)
        try require(try await reopened.items().first?.error != nil, "Lost failed request")
        do { try await reopened.replay(api: owner, pending: [id]) } catch is SyncFailure {}
        try require(try await reopened.items().count == 2, "File moved ahead of an unsaved draft")
        try await reopened.reconciled()
        try await reopened.replay(api: owner, pending: [])
        try await reopened.reconciled()
        try await undoDeletion(owner, offline: offline, directory: directory, folder: "Final")
        let document: Document = try await owner.get("/api/docs/\(id)")
        try require(document.path == "Final/Revised.fountain", "Lost identity across queued move and restore")
        try require(try await !reopened.hasPending(), "File requests did not drain")
        print("Queued file moves, folder identity, pending draft barrier, trash and restore passed.")

        let cache = EditorCache(directory: directory)
        let body = try JSONEncoder().encode(["name": "Phone", "body": "Review", "requestId": UUID().uuidString])
        let sent = try await cache.comment(api: offline, id: id, thread: "", body: body)
        try require(!sent, "Offline comment was marked sent")
        // Simulate a successful POST whose response never reached the outbox.
        _ = try await owner.data("/api/docs/\(id)/comments", method: "POST", body: body)
        let uncertain = try await cache.comments(api: owner, id: id)
        let visible = try JSONSerialization.jsonObject(with: uncertain) as? [String: Any]
        let roots = visible?["comments"] as? [[String: Any]]
        try require(roots?.count == 1 && roots?.first?["localID"] != nil, "Duplicate or detached pending root")
        try await CommentJournal.shared.replay(owner, directory, waiting: [])
        let data = try await cache.comments(api: owner, id: id)
        struct Comments: Decodable {
            struct Comment: Decodable {
                let id, body: String
                let resolved: Bool
            }
            let comments: [Comment]
        }
        let result = try JSONDecoder().decode(Comments.self, from: data)
        try require(result.comments.map(\.body) == ["Review"], "Queued comment failed")
        print("Offline comment replay passed.")

        let thread = result.comments[0].id
        let endpoint = "/api/docs/\(id)/comments/\(thread)"
        let queued = try await cache.comment(
            api: offline, id: id, thread: thread, body: Data(#"{"resolved":true}"#.utf8))
        try require(!queued, "Expected a queued resolution")
        let commands = try await CommentJournal.shared.pending(directory)
        guard let command = commands.first else { throw SyncFailure("Missing resolution") }
        // The phone lost the successful response. Another participant
        // reopens the conversation before the durable command is replayed.
        let first = try JSONSerialization.data(withJSONObject: ["resolved": true, "requestId": command.id.uuidString])
        _ = try await owner.data(endpoint, method: "PATCH", body: first)
        _ = try await owner.data(endpoint, method: "PATCH", body: Data(#"{"resolved":false}"#.utf8))
        try await CommentJournal.shared.replay(owner, directory, waiting: [])
        let cached = try await cache.comments(api: offline, id: id)
        let current = try JSONDecoder().decode(Comments.self, from: cached)
        try require(current.comments.first?.resolved == false, "Replay overwrote the later reopen")
        try require(try await CommentJournal.shared.pending(directory).isEmpty, "Resolution was not acknowledged")
        print("Lost resolution response and intervening reopen passed.")
        let metadata: Document = try await owner.get("/api/docs/\(id)/offline")
        try require(
            metadata.offlineMutable == true && metadata.offlineMedia?.isEmpty == true,
            "A media-free conversation needs periodic offline refresh")
        let version = OfflineVersion(Entry(metadata))
        let copy = OfflineCopy(file: version, media: [], mutable: metadata.offlineMutable)
        try require(copy.needsCheck(at: copy.checked.addingTimeInterval(61)), "Resolution refresh skipped")
        _ = try await owner.data(endpoint, method: "PATCH", body: Data(#"{"resolved":true}"#.utf8))
        _ = try await CommentJournal.shared.read(owner, directory, id, requireFresh: true)
        let refreshed = try await cache.comments(api: offline, id: id)
        try require(
            try JSONDecoder().decode(Comments.self, from: refreshed).comments.first?.resolved == true,
            "Offline cache missed another client's resolution")
        _ = try await owner.data(endpoint, method: "PATCH", body: Data(#"{"resolved":false}"#.utf8))
        let reply = try JSONEncoder().encode([
            "name": "Phone", "body": "Same", "requestId": UUID().uuidString.lowercased(),
        ])
        _ = try await cache.comment(api: offline, id: id, thread: thread, body: reply)
        _ = try await owner.data(endpoint, method: "PATCH", body: reply)
        func replyCount(_ data: Data) throws -> Int? {
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let rows = object?["comments"] as? [[String: Any]]
            return (rows?.first?["replies"] as? [Any])?.count
        }
        try require(
            try replyCount(await cache.comments(api: owner, id: id)) == 1, "Duplicate reply after lost response")
        try require(
            try replyCount(await cache.comments(api: offline, id: id)) == 1, "Duplicate reply after offline reopen")
        try await CommentJournal.shared.replay(owner, directory, waiting: [])
        let distinct = try JSONEncoder().encode(["name": "Phone", "body": "Same", "requestId": UUID().uuidString])
        _ = try await cache.comment(api: offline, id: id, thread: thread, body: distinct)
        try require(
            try replyCount(await cache.comments(api: owner, id: id)) == 2, "Distinct identical replies were merged")
        try await CommentJournal.shared.replay(owner, directory, waiting: [])
        print("Offline discussion refresh and lost root/reply responses passed.")
    }

    static func attachment(_ owner: API, offline: API, directory: URL) async throws {
        let doc = try await SyncSession.create(path: "Picture.md", directory: directory)
        let session = SyncSession(id: doc.id, api: offline, directory: directory)
        let task = Task { await session.run() }
        defer { task.cancel() }
        try await until("Offline media document", session) { session.editable }
        let png = Data(
            base64Encoded:
                "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAwUBAScY42YAAAAASUVORK5CYII=")!
        let cache = EditorCache(directory: directory)
        let path = try await cache.upload(api: offline, document: doc, data: png, filename: "test.png")
        let source = "![Picture](\(path))"
        try require(
            session.edit(TextEdit(range: NSRange(location: 0, length: 0), text: source)), "Attachment edit failed")
        task.cancel()
        await task.value
        try await SyncSession.replay(id: doc.id, api: owner, directory: directory)
        try require(try await cache.uploadIDs().isEmpty, "Attachment was not acknowledged")
        let saved: Document = try await owner.get("/api/docs/\(doc.id)")
        try require(saved.content == source, "Attachment reference did not sync")
        let fresh = EditorCache(directory: directory.appendingPathComponent("second-device"))
        _ = try await fresh.media(api: owner, id: doc.id, path: path, token: saved.mediaToken)
        let cached = try await fresh.media(api: offline, id: doc.id, path: path, token: nil)
        try require(try Data(contentsOf: cached) == png, "Attachment bytes changed")
        print("Offline upload, reference replay and second-device media cache passed.")
        try await sharedAttachment(owner, offline: offline, directory: directory, png: png)
    }

    static func sharedAttachment(_ owner: API, offline: API, directory: URL, png: Data) async throws {
        let doc = try await SyncSession.create(path: "Private/Sketches/Image.md", directory: directory)
        try await SyncSession.replay(id: doc.id, api: owner, directory: directory)
        let endpoint = "/api/docs/\(doc.id)"
        let grant = try await owner.data(
            endpoint + "/share", method: "POST", body: JSONEncoder().encode(["permission": "edit"]))
        guard let link = try JSONDecoder().decode(Share.self, from: grant).shareUrl,
            let token = try Address(link).token
        else { throw SyncFailure("Missing nested document link") }
        let guest = API(origin: owner.origin, token: token)
        let opened: Configuration = try await guest.get("/api/open/\(token)")
        let refreshed: Document = try await guest.get(endpoint + "/offline")
        guard let shared = opened.document, shared.path == "Image.md", refreshed.path == "Image.md",
            shared.attachmentDepth == 2, refreshed.attachmentDepth == 2
        else { throw SyncFailure("Shared upload needs the depth without the parent names") }
        let local = directory.appendingPathComponent("nested-guest")
        try await SyncSession.cache(shared, directory: local)
        let cache = EditorCache(directory: local)
        let session = SyncSession(id: doc.id, api: offline, directory: local)
        let open = Task { await session.run() }
        defer { open.cancel() }
        try await until("Reopening shared document offline", session) { session.editable }
        guard let stored = session.document else { throw SyncFailure("Missing shared metadata") }
        var legacy = stored
        legacy.attachmentDepth = nil
        do {
            _ = try await cache.upload(api: offline, document: legacy, data: png, filename: "legacy.png")
            throw URLError(.badServerResponse)
        } catch is SyncFailure {}
        try require(try await cache.uploadIDs().isEmpty, "Guessed a path for an older share")
        let path = try await cache.upload(api: offline, document: stored, data: png, filename: "nested.png")
        try require(path.hasPrefix("../../.assets/"), "Lost the private folder depth on reopen")
        let source = "![Nested](\(path))"
        try require(session.edit(.init(range: NSRange(location: 0, length: 0), text: source)), "Guest insert failed")
        open.cancel()
        await open.value
        try await SyncSession.replay(id: doc.id, api: guest, directory: local)
        try require(try await cache.uploadIDs().isEmpty, "Nested guest upload blocked sync")
        let saved: Document = try await owner.get(endpoint)
        try require(saved.content == source, "Guest reference did not reach disk")
        let fresh = EditorCache(directory: directory.appendingPathComponent("nested-reader"))
        let file = try await fresh.media(api: guest, id: doc.id, path: path, token: nil)
        try require(try Data(contentsOf: file) == png, "Nested guest upload was unreadable")
        print("Nested shared offline attachment and legacy metadata fallback passed.")
    }
}
