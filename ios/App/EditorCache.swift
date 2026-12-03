import Foundation

struct EditorCache {
    let directory: URL

    func comments(api: API, id: String) async throws -> Data {
        try await CommentJournal.shared.read(api, directory, id)
    }

    func comment(api: API, id: String, thread: String, body: Data) async throws -> Bool {
        try await CommentJournal.shared.submit(api, directory, id, thread, body)
    }
}

// All views and the workspace worker share one ordered outbox per workspace.
// Persist the request ID before sending so a lost response can be retried.
actor CommentJournal {
    static let shared = CommentJournal()
    struct Command: Codable, Identifiable {
        let id: UUID
        let document, thread: String
        let body: Data
    }
    private var sending = Set<URL>()
    private var reads = [URL: Int]()

    private func file(_ directory: URL) -> URL { directory.appending(path: "pending-comments.json") }

    func pending(_ directory: URL) throws -> [Command] {
        let url = file(directory)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode([Command].self, from: Data(contentsOf: url))
    }

    private func save(_ items: [Command], _ directory: URL) throws {
        try JSONEncoder().encode(items).write(to: file(directory), options: .atomic)
    }

    func cancel(_ id: UUID, in directory: URL) throws {
        guard !sending.contains(directory) else { throw SyncFailure("Wait for the current comment to finish sending.") }
        try save(pending(directory).filter { $0.id != id }, directory)
    }

    func submit(_ api: API, _ directory: URL, _ document: String, _ thread: String, _ body: Data) async throws -> Bool {
        try WorkspaceWrites.shared.check(directory)
        let request = try object(body)
        let id = (request["requestId"] as? String).flatMap(UUID.init(uuidString:)) ?? UUID()
        var items = try pending(directory)
        if !items.contains(where: { $0.id == id }) {
            items.append(Command(id: id, document: document, thread: thread, body: body))
            try save(items, directory)
            // Older reads did not ask whether this request was accepted.
            reads[cache(directory, document), default: 0] += 1
        }
        // Anchors must reach the server after the text they refer to.
        let dirty = try await SyncSession.pendingIDs(directory: directory)
        do { try await replay(api, directory, waiting: dirty) } catch { return false }
        return try !pending(directory).contains { $0.id == id }
    }

    func replay(_ api: API, _ directory: URL, waiting: Set<String>) async throws {
        guard sending.insert(directory).inserted else { return }
        defer { sending.remove(directory) }
        var blocked = waiting
        var failure: Error?
        for command in try pending(directory) where !blocked.contains(command.document) {
            try Task.checkCancellation()
            let new = command.thread.isEmpty
            let path = "/api/docs/\(command.document)/comments" + (new ? "" : "/" + command.thread)
            do {
                // The persisted command ID also covers resolve/reopen requests
                // queued before they carried an explicit wire request ID.
                var payload = try object(command.body)
                if payload["requestId"] == nil { payload["requestId"] = command.id.uuidString }
                let response = try await api.data(
                    path, method: new ? "POST" : "PATCH",
                    body: JSONSerialization.data(withJSONObject: payload))
                var thread = try object(response)
                guard let id = thread["id"] as? String else { throw URLError(.cannotParseResponse) }
                let url = cache(directory, command.document)
                reads[url, default: 0] += 1
                var rows = try stored(url)
                // Keep the local selection attached to this exact thread when
                // the queued placeholder acquires its permanent server ID.
                if new {
                    thread["localID"] = "local-" + command.id.uuidString
                } else {
                    thread["localID"] = rows.first { $0["id"] as? String == id }?["localID"]
                }
                if let index = rows.firstIndex(where: { $0["id"] as? String == id }) {
                    rows[index] = thread
                } else {
                    rows.append(thread)
                }
                try encode(rows).write(to: url, options: .atomic)
                try save(pending(directory).filter { $0.id != command.id }, directory)
            } catch {
                blocked.insert(command.document)
                failure = error
            }
        }
        if let failure { throw failure }
    }

    private func cache(_ directory: URL, _ id: String) -> URL {
        directory.appending(path: "comments-" + id + ".json")
    }

    private typealias Object = [String: Any]
    private func object(_ data: Data) throws -> Object {
        guard let result = try JSONSerialization.jsonObject(with: data) as? Object else {
            throw URLError(.cannotParseResponse)
        }
        return result
    }

    private func encode(_ rows: [Object]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["comments": rows])
    }

    private func stored(_ url: URL) throws -> [Object] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try object(Data(contentsOf: url))["comments"] as? [Object] ?? []
    }

    static func retainingLocalIDs(in data: Data, previous: [[String: Any]]) throws -> [[String: Any]] {
        var ids = [String: String]()
        for row in previous {
            guard let id = row["id"] as? String, let local = row["localID"] as? String else { continue }
            ids[id] = local
        }
        guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            var rows = payload["comments"] as? [[String: Any]]
        else { throw URLError(.cannotParseResponse) }
        for i in rows.indices {
            guard let id = rows[i]["id"] as? String else { throw URLError(.cannotParseResponse) }
            rows[i]["localID"] = ids[id]
        }
        return rows
    }

    func read(_ api: API, _ directory: URL, _ id: String, requireFresh: Bool = false) async throws -> Data {
        let url = cache(directory, id)
        reads[url, default: 0] += 1
        let generation = reads[url]
        var rows: [Object]
        do {
            let head = try pending(directory).first { $0.document == id }
            let data = try await api.comments(id, pending: head?.id)
            if reads[url] == generation {
                let previous = (try? stored(url)) ?? []
                rows = try Self.retainingLocalIDs(in: data, previous: previous)
                if !(previous as NSArray).isEqual(to: rows) {
                    try encode(rows).write(to: url, options: .atomic)
                }
            } else {
                if requireFresh { throw URLError(.resourceUnavailable) }
                rows = try stored(url)
            }
        } catch let error as URLError where !requireFresh && error.code != .cancelled {
            // A transport outage leaves the last confirmed discussion available.
            rows = try stored(url)
        }
        for command in try pending(directory) where command.document == id {
            // The server may have committed the first queued item before
            // its response was lost. Keep the outbox until normal replay.
            if let index = rows.firstIndex(where: {
                ($0["confirmedRequest"] as? String).flatMap(UUID.init(uuidString:)) == command.id
            }) {
                if command.thread.isEmpty { rows[index]["localID"] = "local-" + command.id.uuidString }
                continue
            }
            var change = try object(command.body)
            if command.thread.isEmpty {
                change["id"] = "local-" + command.id.uuidString
                change["resolved"] = false
                change["canResolve"] = false
                change["replies"] = [Object]()
                rows.append(change)
            } else if let index = rows.firstIndex(where: { $0["id"] as? String == command.thread }) {
                if let resolved = change["resolved"] as? Bool {
                    rows[index]["resolved"] = resolved
                } else {
                    rows[index]["replies"] = (rows[index]["replies"] as? [Object] ?? []) + [change]
                }
            }
        }
        return try encode(rows)
    }
}
