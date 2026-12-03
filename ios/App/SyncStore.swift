import Foundation
import SQLite3

extension Notification.Name {
    static let documentTextChanged = Notification.Name("Locdoc.documentTextChanged")
    static let inkChapterUpdated = Notification.Name("Locdoc.inkChapterUpdated")
}

// A workspace UUID is never reused after sign-out. Stop admitting new drafts
// before inspecting any outbox, including delayed callbacks from a closed UI.
// Never hold a lock over file I/O or a network request.
final class WorkspaceWrites: @unchecked Sendable {
    static let shared = WorkspaceWrites()
    private let lock = NSLock()
    private var closed = Set<String>()
    private var writers = [String: Int]()
    private var uploads = [URL: Int]()
    private var discarding = Set<URL>()

    func beginUpload(_ key: URL) throws {
        try lock.withLock {
            guard !discarding.contains(key) else { throw SyncFailure("The draft is being discarded.") }
            uploads[key, default: 0] += 1
        }
    }

    func endUpload(_ key: URL) {
        lock.withLock {
            if uploads[key] == 1 { uploads[key] = nil } else { uploads[key, default: 0] -= 1 }
        }
    }

    func beginDiscard(_ key: URL) throws {
        try lock.withLock {
            guard uploads[key] == nil, discarding.insert(key).inserted else {
                throw SyncFailure("Wait for the current document operation to finish.")
            }
        }
    }

    func endDiscard(_ key: URL) {
        _ = lock.withLock { discarding.remove(key) }
    }

    func check(_ directory: URL) throws {
        guard !lock.withLock({ closed.contains(directory.path) }) else {
            throw SyncFailure("This workspace is signing out. Reopen it to make changes.")
        }
    }

    func begin(_ directory: URL) throws {
        try lock.withLock {
            let path = directory.path
            guard !closed.contains(path) else { throw SyncFailure("This workspace is signing out.") }
            writers[path, default: 0] += 1
        }
    }

    func end(_ directory: URL) {
        lock.withLock {
            let path = directory.path
            if writers[path] == 1 { writers[path] = nil } else { writers[path, default: 0] -= 1 }
        }
    }

    func close(_ directory: URL) throws {
        try lock.withLock {
            let path = directory.path
            guard writers[path] == nil, closed.insert(path).inserted else {
                throw SyncFailure("Wait for the current workspace operation to finish before signing out.")
            }
        }
    }

    func reopen(_ directory: URL) {
        _ = lock.withLock { closed.remove(directory.path) }
    }
}

// One queue orders the final keystrokes of a closing editor before a new editor
// reads the same file. Queue admission is synchronous even when the caller
// doesn't await completion. SQLite commits, decoding and compaction stay off UI.
final class SyncStore: @unchecked Sendable {
    private static let queue = DispatchQueue(label: "Locdoc.documentJournal", qos: .userInitiated)
    let directory: URL
    private var connection: Database?
    private static var retired = Set<String>()

    // Run after stopping the sessions. Earlier commits drain first and stale
    // readers cannot open SQLite again and recreate the removed directory.
    static func removeSignedOutDirectory(_ directory: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                retired.insert(directory.path)
                continuation.resume(
                    with: Result {
                        if FileManager.default.fileExists(atPath: directory.path) {
                            try FileManager.default.removeItem(at: directory)
                        }
                    })
            }
        }
    }

    init(directory: URL) { self.directory = directory }

    private func database() throws -> Database {
        guard !Self.retired.contains(directory.path) else { throw CancellationError() }
        if let connection { return connection }
        let db = try Database(directory)
        connection = db
        return db
    }

    // A failed write must hold the entire suffix, including receipts. Otherwise a
    // later delta could survive without its causal predecessor. Retry on reopen
    // as well as on the next write, even if navigation destroyed the old session.
    private static var waiting = [String: [(String, Change)]]()

    private func flush() throws {
        while let (id, change) = Self.waiting[directory.path]?.first {
            try database().apply(change, id: id)
            switch change {
            case .save, .append(_, _, true): notifyTextChange(id)
            default: break
            }
            Self.waiting[directory.path]?.removeFirst()
        }
        Self.waiting[directory.path] = nil
    }

    private func notifyTextChange(_ id: String) {
        NotificationCenter.default.post(name: .documentTextChanged, object: directory.appendingPathComponent(id))
    }

    func submit(_ change: Change, id: String, done: @escaping @MainActor (Error?) -> Void) {
        Self.queue.async {
            let failure: Error?
            do {
                guard !Self.retired.contains(self.directory.path) else { throw CancellationError() }
                Self.waiting[self.directory.path, default: []].append((id, change))
                try self.flush()
                failure = nil
            } catch { failure = error }
            DispatchQueue.main.async { done(failure) }
        }
    }

    @MainActor private func perform<T>(_ operation: @escaping (Database) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            Self.queue.async {
                continuation.resume(
                    with: Result {
                        try self.flush()
                        return try operation(self.database())
                    })
            }
        }
    }

    struct Creation: Codable, Equatable {
        struct Attempt: Codable, Equatable {
            var id = UUID().uuidString.lowercased()
            let path: String
            var moves = [String]()
        }

        var request: Attempt
        var earlier: [Attempt] = []
        var prerequisites: [String]?

        func encoded() throws -> String {
            String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
        }

        static func decode(_ value: String, path: String) throws -> Self {
            // The first journal format stored the request UUID alone.
            if UUID(uuidString: value) != nil {
                return Self(request: Attempt(id: value, path: path), prerequisites: nil)
            }
            return try JSONDecoder().decode(Self.self, from: Data(value.utf8))
        }
    }

    enum Change {
        case save(Document, Data, creation: Creation?)
        case append(Data, revision: String?, changed: Bool = true)
        case invalidateOffline
        case metadata(Document, created: Bool)
        case acknowledge(String)
        case reject(String)
    }

    struct Loaded {
        let document: Document
        let replica: Replica
        let text: String
        let revision: String?
        let creation: Creation?
        let rejection: String?
    }

    @MainActor func drain() async throws {
        // perform flushes all earlier queued changes before resuming this caller.
        try await perform { _ in () }
    }

    @MainActor func load(_ id: String) async throws -> Loaded? {
        try await perform { try $0.load(id) }
    }

    @MainActor func contains(_ id: String) async throws -> Bool {
        try await perform { try $0.draft(id) != nil }
    }

    @MainActor func creation(_ id: String) async throws -> Creation? {
        try await perform { try $0.draft(id)?.creation }
    }

    @MainActor func redirect(_ id: String, from previous: Creation, to next: Creation) async throws {
        try Task.checkCancellation()
        try await perform { db in
            guard try db.draft(id)?.creation == previous else { throw CancellationError() }
            try db.query("UPDATE docs SET creation=? WHERE id=?", [.string(try next.encoded()), .string(id)])
        }
    }

    // The journal queue orders this check after the last edit. Never discard
    // a different draft, even if another editor took over during confirmation.
    @MainActor func discard(_ id: String, revision: String?, creation: Creation?) async throws {
        try await perform { db in
            guard let current = try db.draft(id), current.revision == revision, current.creation == creation,
                revision != nil || creation != nil
            else { throw SyncFailure("The draft changed. Review it again.") }
            try db.query("DELETE FROM docs WHERE id=?", [.string(id)])
            self.notifyTextChange(id)
        }
    }

    @MainActor func pendingIDs() async throws -> Set<String> {
        try await perform { db in
            var ids = Set<String>()
            try db.query("SELECT id FROM docs WHERE dirty IS NOT NULL OR creation IS NOT NULL") { row in
                if let id = row.string(0) { ids.insert(id) }
            }
            return ids
        }
    }

    // Snapshot before requesting the tree. A creation confirmed during that
    // request may be absent from its response and needs another listing.
    @MainActor func confirmedCreations() async throws -> Set<String> {
        try await perform { db in
            var ids = Set<String>()
            try db.query("SELECT id FROM confirmed_creations") { row in
                if let id = row.string(0) { ids.insert(id) }
            }
            return ids
        }
    }

    @MainActor func reconciledCreations(_ ids: Set<String>) async throws {
        guard !ids.isEmpty else { return }
        try await perform { db in
            for id in ids {
                try db.query("DELETE FROM confirmed_creations WHERE id=?", [.string(id)])
            }
        }
    }

    @MainActor func offlineCopies() async throws -> [String: OfflineCopy] {
        try await perform { db in
            var copies: [String: OfflineCopy] = [:]
            try db.query("SELECT id,receipt FROM offline_copies") { row in
                if let id = row.string(0) {
                    copies[id] = try? JSONDecoder().decode(OfflineCopy.self, from: row.data(1))
                }
            }
            return copies
        }
    }

    @MainActor func markOffline(_ id: String, _ copy: OfflineCopy) async throws {
        try await perform { db in
            try db.query(
                "INSERT OR REPLACE INTO offline_copies VALUES(?,?)",
                [.string(id), .data(try JSONEncoder().encode(copy))])
        }
    }

    @MainActor func creating(_ id: String) async throws -> Bool {
        try await perform { db in
            var found = false
            try db.query("SELECT 1 FROM docs WHERE id=? AND creation IS NOT NULL", [.string(id)]) { _ in found = true }
            return found
        }
    }

    @MainActor func localDocuments(uploads: Set<String>) async throws -> [Document] {
        try await perform { db in
            var documents = [Document]()
            try db.query(
                """
                SELECT metadata FROM docs WHERE creation IS NOT NULL OR dirty IS NOT NULL
                    OR id IN (SELECT id FROM confirmed_creations)
                """
            ) { row in
                documents.append(try JSONDecoder().decode(Document.self, from: row.data(0)))
            }
            for id in uploads.subtracting(documents.map(\.id)) {
                try db.query("SELECT metadata FROM docs WHERE id=?", [.string(id)]) { row in
                    documents.append(try JSONDecoder().decode(Document.self, from: row.data(0)))
                }
            }
            return documents
        }
    }

    @discardableResult
    @MainActor func cache(_ document: Document, creation: Creation? = nil) async throws -> Bool {
        try WorkspaceWrites.shared.check(directory)
        let ink = document.path.lowercased().hasSuffix(".ink")
        let result: (accepted: Bool, changed: Bool) = try await perform { db in
            guard !(try db.hasDraft(document.id)) else { throw SyncFailure("This document has local changes.") }
            let state = try document.syncState()
            // A slow download can finish after a more recent socket closed.
            // Merge same-epoch CRDT state and let a foreground open adjudicate
            // an epoch change. A stale download must never rewind the journal.
            if let existing = try db.load(document.id) {
                guard existing.document.collaborationEpoch == document.collaborationEpoch else { return (false, false) }
                let changed: Bool
                if ink {
                    changed = try !existing.replica.apply(state).isEmpty
                } else {
                    try existing.replica.replay(state)
                    changed = false
                }
                try db.apply(.save(document, try existing.replica.snapshot(), creation: nil), id: document.id)
                return (true, changed)
            }
            try Replica().replay(state)
            try db.apply(.save(document, state, creation: creation), id: document.id)
            return (true, false)
        }
        if result.accepted { notifyTextChange(document.id) }
        // A tree refresh can precede the download. Replay any open story
        // that previously read the older chapter from the journal.
        if result.changed {
            NotificationCenter.default.post(
                name: .inkChapterUpdated, object: directory.appendingPathComponent(document.id))
        }
        return result.accepted
    }
}

extension Document {
    func syncState() throws -> Data {
        guard let bytes = Data(base64Encoded: state), !bytes.isEmpty else {
            throw SyncFailure("The document has no collaboration state.")
        }
        return bytes
    }
}

private final class Database {
    private let handle: OpaquePointer
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var db: OpaquePointer?
        let status = sqlite3_open(directory.appendingPathComponent("replicas.sqlite").path, &db)
        guard let db, status == SQLITE_OK else {
            sqlite3_close(db)
            throw SyncFailure("Unable to open the local document journal.")
        }
        handle = db
        sqlite3_busy_timeout(db, 2000)
        try query("PRAGMA foreign_keys=ON")
        try query("PRAGMA journal_mode=WAL")
        try query("PRAGMA synchronous=FULL")
        try query(
            """
            CREATE TABLE IF NOT EXISTS docs(
                id TEXT PRIMARY KEY, metadata BLOB NOT NULL,
                dirty TEXT, creation TEXT, rejection TEXT, tail INTEGER NOT NULL DEFAULT 0)
            """)
        try query(
            """
            CREATE TABLE IF NOT EXISTS offline_copies(
                id TEXT PRIMARY KEY REFERENCES docs(id) ON DELETE CASCADE, receipt BLOB NOT NULL)
            """)
        // A snapshot replacement rewrites docs and cascades to its cached
        // data. This listing receipt must survive that replacement.
        try query("CREATE TABLE IF NOT EXISTS confirmed_creations(id TEXT PRIMARY KEY)")
        // A growing script must stay off the pages changed by each keystroke.
        try query(
            """
            CREATE TABLE IF NOT EXISTS snapshots(
                id TEXT PRIMARY KEY REFERENCES docs(id) ON DELETE CASCADE, base BLOB NOT NULL)
            """)
        try query(
            """
            CREATE TABLE IF NOT EXISTS updates(
                id TEXT REFERENCES docs(id) ON DELETE CASCADE, delta BLOB NOT NULL)
            """)
        try query("CREATE INDEX IF NOT EXISTS updates_by_doc ON updates(id)")
    }

    deinit { sqlite3_close(handle) }

    enum Value {
        case string(String?)
        case data(Data)
    }

    struct Row {
        let statement: OpaquePointer
        func string(_ i: Int32) -> String? {
            sqlite3_column_text(statement, i).map { String(cString: $0) }
        }
        func data(_ i: Int32) -> Data {
            guard let bytes = sqlite3_column_blob(statement, i) else { return Data() }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, i)))
        }
    }

    private var failure: SyncFailure { SyncFailure(String(cString: sqlite3_errmsg(handle))) }

    func query(_ sql: String, _ values: [Value] = [], read: (Row) throws -> Void = { _ in }) throws {
        var raw: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &raw, nil) == SQLITE_OK, let statement = raw else { throw failure }
        defer { sqlite3_finalize(statement) }
        for (index, value) in values.enumerated() {
            let i = Int32(index + 1)
            let status: Int32
            switch value {
            case .string(let string):
                status = sqlite3_bind_text(statement, i, string, -1, Self.transient)
            case .data(let data):
                status = data.withUnsafeBytes {
                    sqlite3_bind_blob(statement, i, $0.baseAddress, Int32($0.count), Self.transient)
                }
            }
            guard status == SQLITE_OK else { throw failure }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: try read(Row(statement: statement))
            case SQLITE_DONE: return
            default: throw failure
            }
        }
    }

    func draft(_ id: String) throws -> (revision: String?, creation: SyncStore.Creation?)? {
        var result: (String?, SyncStore.Creation?)?
        try query("SELECT dirty,creation,metadata FROM docs WHERE id=?", [.string(id)]) { row in
            let creation = try row.string(1).map {
                let document = try JSONDecoder().decode(Document.self, from: row.data(2))
                return try SyncStore.Creation.decode($0, path: document.path)
            }
            result = (row.string(0), creation)
        }
        return result
    }

    func hasDraft(_ id: String) throws -> Bool {
        var found = false
        try query("SELECT 1 FROM docs WHERE id=? AND (dirty IS NOT NULL OR creation IS NOT NULL)", [.string(id)]) { _ in
            found = true
        }
        return found
    }

    func load(_ id: String) throws -> SyncStore.Loaded? {
        var loaded: SyncStore.Loaded?
        try query(
            "SELECT metadata,base,dirty,creation,rejection FROM docs JOIN snapshots USING(id) WHERE id=?", [.string(id)]
        ) { row in
            let document = try JSONDecoder().decode(Document.self, from: row.data(0))
            guard document.id == id else { throw SyncFailure("The cached document identity changed.") }
            let replica = try Replica()
            try replica.replay(row.data(1))
            try query("SELECT delta FROM updates WHERE id=? ORDER BY rowid", [.string(id)]) { update in
                try replica.replay(update.data(0))
            }
            loaded = try SyncStore.Loaded(
                document: document, replica: replica, text: replica.text(),
                revision: row.string(2),
                creation: try row.string(3).map { try SyncStore.Creation.decode($0, path: document.path) },
                rejection: row.string(4))
        }
        return loaded
    }

    func apply(_ change: SyncStore.Change, id: String) throws {
        let key = Value.string(id)
        try query("BEGIN IMMEDIATE")
        do {
            switch change {
            case let .save(document, state, creation):
                // Replacing the base and forgetting the covered tail are atomic.
                try query(
                    "INSERT OR REPLACE INTO docs(id,metadata,creation) VALUES(?,?,?)",
                    [key, .data(try JSONEncoder().encode(document.metadata)), .string(try creation?.encoded())])
                try query("INSERT INTO snapshots(id,base) VALUES(?,?)", [key, .data(state)])
            case .invalidateOffline:
                try query("DELETE FROM offline_copies WHERE id=?", [key])
            case let .append(update, revision, changed):
                if changed { try query("DELETE FROM offline_copies WHERE id=?", [key]) }
                try query("INSERT INTO updates(id,delta) VALUES(?,?)", [key, .data(update)])
                try query("UPDATE docs SET dirty=COALESCE(?,dirty),tail=tail+1 WHERE id=?", [.string(revision), key])
                var compact = false
                try query("SELECT tail>=512 FROM docs WHERE id=?", [key]) { compact = $0.string(0) == "1" }
                if compact, let loaded = try load(id) {
                    try query("UPDATE snapshots SET base=? WHERE id=?", [.data(try loaded.replica.snapshot()), key])
                    try query("UPDATE docs SET tail=0 WHERE id=?", [key])
                    try query("DELETE FROM updates WHERE id=?", [key])
                }
            case .metadata(let document, let created):
                if created {
                    try query(
                        "INSERT OR IGNORE INTO confirmed_creations SELECT id FROM docs WHERE id=? AND creation IS NOT NULL",
                        [key])
                }
                let sql =
                    created
                    ? "UPDATE docs SET metadata=?, creation=NULL WHERE id=?" : "UPDATE docs SET metadata=? WHERE id=?"
                try query(sql, [.data(try JSONEncoder().encode(document.metadata)), key])
            case .acknowledge(let revision):
                try query("UPDATE docs SET dirty=NULL WHERE id=? AND dirty=?", [key, .string(revision)])
            case .reject(let reason):
                try query("UPDATE docs SET rejection=? WHERE id=?", [.string(reason), key])
            }
            try query("COMMIT")
        } catch {
            try? query("ROLLBACK")
            throw error
        }
    }
}

// A file can move or change twice within one displayed second. Keep the
// server's lossless marker, and retain the date for older servers.
struct OfflineVersion: Codable, Equatable {
    let path: String
    let modified: Int64?
    let version: String?

    init(_ entry: Entry) {
        path = entry.path
        modified = entry.modified
        version = entry.offlineVersion
    }
}

struct OfflineCopy: Codable {
    let file: OfflineVersion
    // nil records text-only progress. An empty array confirms that the
    // manifest contained no media and comments have been stored.
    let media: [OfflineMedia]?
    var epoch: String?
    var mutable: Bool?
    var checked = Date()

    func needsCheck(at now: Date) -> Bool {
        guard media != nil else { return true }
        // A missing flag means the cache predates the manifest check.
        return mutable != false && (now < checked || now.timeIntervalSince(checked) >= 60)
    }
}
