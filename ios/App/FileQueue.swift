import Foundation

extension Entry {
    init(folder: String, identity: String) {
        path = folder
        kind = "folder"
        shared = false
        self.identity = identity
    }
}

struct FileDeletion: Codable, Equatable {
    let id: String
    let entry: Entry
    let removed: [Entry]

    func contains(_ document: String?) -> Bool {
        guard let document else { return false }
        return removed.contains { $0.id == document }
    }
}

/// Freeze each request before projecting it. On a lost reply the server can
/// recover its receipt only if the UUID and every command field are unchanged.
actor FileQueue {
    struct Item: Identifiable {
        let id: String
        let title: String
        let error: String?
        let deletedPath: String?
        let restoringID: String?
    }

    struct Submission: Sendable {
        let id: String
        let queued: Bool
    }

    private enum Kind: String, Codable {
        case create = "create-folder"
        case moveFile = "move-file"
        case moveFolder = "move-folder"
        case deleteFile = "delete-file"
        case deleteFolder = "delete-folder"
        case restore
        var deleting: Bool { self == .deleteFile || self == .deleteFolder }
    }

    private struct Command: Codable {
        let id: String
        let kind: Kind
        let document, from, path, identity: String
        let children: [String]
    }

    private struct Record: Codable {
        let command: Command
        let removed: [Entry]
        // Missing in older journals means the request may have reached the server.
        var dispatched: Bool?
        var folderIdentity: String?
        var complete = false
        var error: String?

        func deletion(of selected: String?) -> FileDeletion? {
            // Undo carries the original entries after the delete receipt has
            // retired. Reopening one of those projected rows must still lock it.
            let restoring = command.kind == .restore && !complete
            guard command.kind.deleting || restoring, let selected, removed.contains(where: { $0.id == selected }),
                let entry = removed.first(where: { $0.path == command.path })
            else { return nil }
            return FileDeletion(id: restoring ? command.document : command.id, entry: entry, removed: removed)
        }

        var title: String {
            switch command.kind {
            case .create: return "Create \(command.path)"
            case .moveFile, .moveFolder: return "Move \(command.from) to \(command.path)"
            case .deleteFile, .deleteFolder: return "Delete \(command.from)"
            case .restore: return "Restore \(command.path)"
            }
        }

        func project(_ entries: inout [Entry]) {
            let c = command
            switch c.kind {
            case .create:
                if !entries.contains(where: { $0.path == c.path }) {
                    entries.append(Entry(folder: c.path, identity: folderIdentity ?? "new." + c.id))
                }
            case .restore:
                // An occupied folder belongs to the current listing. Never
                // graft the old children into a replacement at that name.
                guard !entries.contains(where: { $0.path == c.path }) else { return }
                var paths = Set(entries.map(\.path))
                var ids = Set(entries.compactMap(\.id))
                for entry in removed where !paths.contains(entry.path) {
                    if let id = entry.id, !ids.insert(id).inserted { continue }
                    paths.insert(entry.path)
                    entries.append(entry)
                }
            case .moveFile, .moveFolder, .deleteFile, .deleteFolder:
                // A refreshed listing may contain a different item at the old
                // name. Never project a destructive action onto a replacement.
                guard
                    entries.contains(where: { entry in
                        guard entry.path == c.from else { return false }
                        if !c.document.isEmpty { return entry.id == c.document }
                        return entry.folder
                            && (entry.identity == c.identity
                                || (folderIdentity != nil && entry.identity == folderIdentity))
                    })
                else { return }
                if c.kind.deleting {
                    if c.kind == .deleteFolder {
                        let current = entries.lazy.filter { within($0.path, c.from) }.compactMap(\.id)
                        guard Set(current) == Set(c.children) else { return }
                    }
                    entries.removeAll { c.kind == .deleteFile ? $0.id == c.document : within($0.path, c.from) }
                } else if !entries.contains(where: { $0.path == c.path }) {
                    for index in entries.indices where within(entries[index].path, c.from) {
                        // A refused local create and a server file may share this name.
                        if c.kind == .moveFile && entries[index].id != c.document { continue }
                        if entries[index].path == c.from { entries[index].title = nil }
                        entries[index].path = c.path + entries[index].path.dropFirst(c.from.count)
                    }
                }
            }
        }
    }

    private let file: URL
    private var observedReceipts = Set<String>()

    init(directory: URL) {
        file = directory.appendingPathComponent("file-queue.json")
    }

    // Different shelves can briefly own the same workspace during navigation.
    // Serialize read/modify/write across instances, without holding the disk
    // executor over the network. Re-read after every suspension.
    private actor Journal {
        var sending = [URL: String]()
        private var changingTarget = Set<URL>()

        // Cancellation and freezing a new create target span both journals.
        // Exclude each other through the SQLite check, including across shelves.
        func redirect(_ file: URL, id: String, from previous: SyncStore.Creation, to next: SyncStore.Creation)
            async throws
        {
            guard changingTarget.insert(file).inserted else { throw SyncFailure("A file change is in progress.") }
            defer { changingTarget.remove(file) }
            let prefix = try read(file).filter { !$0.complete }.prefix(next.request.moves.count)
            guard prefix.map({ $0.command.id }) == next.request.moves else { throw CancellationError() }
            try await SyncStore(directory: file.deletingLastPathComponent()).redirect(id, from: previous, to: next)
        }

        func cancel(_ file: URL, id: String) async throws {
            guard changingTarget.insert(file).inserted else { throw SyncFailure("A file change is in progress.") }
            defer { changingTarget.remove(file) }
            if let record = try read(file).first(where: { $0.command.id == id }), record.command.kind == .moveFile {
                let store = SyncStore(directory: file.deletingLastPathComponent())
                if try await store.creation(record.command.document)?.request.moves.contains(id) == true {
                    throw SyncFailure(
                        "This name is part of the pending creation. Rename the draft again or discard it first.")
                }
            }
            try change(file) { records, sending in
                guard sending != id else { throw SyncFailure("Wait for this request to finish.") }
                guard let record = records.first(where: { !$0.complete && $0.command.id == id }) else { return }
                if record.command.kind == .restore && sending == record.command.document {
                    throw SyncFailure("Wait for this request to finish.")
                }
                records.removeAll {
                    $0.command.id == id || ($0.command.kind == .restore && $0.command.document == id)
                }
            }
        }

        func read(_ file: URL) throws -> [Record] {
            do { return try JSONDecoder().decode([Record].self, from: Data(contentsOf: file)) } catch let error
                as CocoaError where error.code == .fileReadNoSuchFile
            { return [] }
        }

        func change<Result: Sendable>(_ file: URL, _ update: (inout [Record], String?) throws -> Result) throws -> Result {
            var records = try read(file)
            let result = try update(&records, sending[file])
            try WorkspaceWrites.shared.check(file.deletingLastPathComponent())
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(records).write(to: file, options: .atomic)
            return result
        }

        func next(_ file: URL, queued: Set<String>, pending: Set<String>) throws -> (Command, Bool)? {
            let records = try read(file)
            guard sending[file] == nil, let record = records.first(where: { !$0.complete }),
                queued.contains(record.command.id)
            else { return nil }
            let c = record.command
            // Once Undo is queued, never issue the destructive request again.
            // Resolve its original UUID even if a new draft is waiting for
            // the restore. The server either seals a no-op or finds its trash.
            let undo =
                c.kind.deleting
                && records.contains {
                    $0.command.kind == .restore && $0.command.document == c.id
                }
            if !undo && (pending.contains(c.document) || !pending.isDisjoint(with: c.children)) {
                throw SyncFailure("Sync the affected documents before continuing. \(record.title)")
            }
            if c.kind.deleting && record.dispatched == false {
                try change(file) { records, _ in
                    if let index = records.firstIndex(where: { $0.command.id == c.id }) {
                        records[index].dispatched = true
                    }
                }
            }
            sending[file] = c.id
            return (c, undo)
        }

        func finish(_ file: URL, command: Command, identity: String?, error: String?, cancelled: Bool = false) throws {
            defer { sending[file] = nil }
            try change(file) { records, _ in
                guard let index = records.firstIndex(where: { $0.command.id == command.id }) else { return }
                if cancelled && command.kind.deleting {
                    records.removeAll {
                        $0.command.id == command.id
                            || ($0.command.kind == .restore && $0.command.document == command.id)
                    }
                    return
                }
                records[index].error = error
                records[index].complete = error == nil
                if let identity, command.kind == .create {
                    records[index].folderIdentity = identity
                    for i in records.indices where records[i].command.identity == "new." + command.id {
                        records[i].folderIdentity = identity
                    }
                }
            }
        }
    }
    private static let journal = Journal()

    @discardableResult
    func enqueue(
        kind: String, entry: Entry?, path: String, entries: [Entry], trashID: String? = nil,
        undoEntries: [Entry]? = nil
    ) async throws -> Submission {
        guard let kind = Kind(rawValue: kind) else { throw SyncFailure("Unknown file operation.") }
        let from = entry?.path ?? ""
        let destination = kind.deleting ? from : path
        if !kind.deleting && kind != .restore {
            let parts = destination.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && !$0.contains("\\") }) else {
                throw SyncFailure("Choose a valid path.")
            }
            if kind == .moveFile {
                guard hasDocumentExtension(destination) else {
                    throw SyncFailure("Document names must end with .md, .fountain, .ink or .txt.")
                }
                let parent = parentFolder(destination)
                guard parent.isEmpty || entries.contains(where: { $0.folder && $0.path == parent }) else {
                    throw SyncFailure("Choose an existing destination folder.")
                }
            }
            guard !entries.contains(where: { $0.path == destination }) else {
                throw SyncFailure("That name is already taken.")
            }
        }
        let request = UUID().uuidString.lowercased()
        let queued = try await Self.journal.change(file) { records, _ in
            var document = ""
            var identity = ""
            var affected = [Entry]()
            switch kind {
            case .create:
                break
            case .restore:
                guard let trashID, !trashID.isEmpty else { throw SyncFailure("Choose a deleted item.") }
                // Recently deleted names the server trash item, while Undo
                // names the original delete request. Both restore to this path.
                guard !records.contains(where: { $0.command.kind == .restore && $0.command.document == trashID }),
                    records.last(where: { $0.command.path == path })?.command.kind != .restore
                else { throw SyncFailure("This restore is already queued.") }
                let deletion = records.first { $0.command.id == trashID && $0.command.kind.deleting }
                if let original = undoEntries?.first(where: { $0.path == path }),
                    entries.contains(where: {
                        $0.path == path
                            && ($0.folder != original.folder
                                || ($0.folder ? $0.identity != original.identity : $0.id != original.id))
                    })
                {
                    throw SyncFailure("That name is already taken.")
                }
                // Only retract a known unsent final command. Otherwise the
                // original UUID resolves its exact trash item, even after
                // reconciliation removed the local delete from the journal.
                if let deletion, deletion.dispatched == false,
                    records.last?.command.id == deletion.command.id
                {
                    records.removeLast()
                    return false
                }
                document = trashID
                affected = deletion?.removed ?? undoEntries ?? []
            case .moveFile, .deleteFile:
                guard let entry, !entry.folder, let id = entry.id,
                    entries.contains(where: { $0.id == id && $0.path == from })
                else {
                    throw SyncFailure("This document changed. Choose it again.")
                }
                document = id
                affected = [entry]
            case .moveFolder, .deleteFolder:
                guard let entry, entry.folder, let value = entry.identity, !value.isEmpty,
                    entries.contains(where: { $0.folder && $0.identity == value && $0.path == from })
                else {
                    throw SyncFailure("Reconnect to identify this folder.")
                }
                guard kind.deleting || !within(destination, from) else {
                    throw SyncFailure("A folder cannot move inside itself.")
                }
                identity = value
                affected = entries.filter { within($0.path, from) }
            }
            if kind.deleting, let last = records.last(where: { $0.command.path == from }), last.command.kind.deleting {
                throw SyncFailure("This deletion is already queued.")
            }
            let command = Command(
                id: request, kind: kind, document: document,
                from: from, path: destination, identity: identity,
                children: identity.isEmpty ? [] : affected.compactMap(\.id).sorted())
            let resolved = records.first { "new." + $0.command.id == identity }?.folderIdentity
            records.append(
                Record(
                    command: command, removed: kind.deleting || kind == .restore ? affected : [],
                    dispatched: kind.deleting ? false : nil, folderIdentity: resolved))
            return true
        }
        return Submission(id: request, queued: queued)
    }

    // Read the tree, pending actions and selected deletion from one journal
    // revision. A restore or cancellation may land between independent reads.
    func snapshot(_ entries: [Entry], selected: String?, saved: FileDeletion?) async throws
        -> (entries: [Entry], items: [Item], deletion: FileDeletion?)
    {
        let records = try await Self.journal.read(file)
        var result = entries
        var deletion = saved
        for record in records {
            record.project(&result)
            if let current = record.deletion(of: selected) { deletion = current }
        }
        let items = pendingItems(records)
        // Projected restores can still fail. Keep the open copy read-only
        // until the server acknowledges the restore or the delete is retracted.
        let restoring = items.contains { $0.restoringID != nil && $0.restoringID == deletion?.id }
        if deletion?.contains(selected) != true || (!restoring && result.contains(where: { $0.id == selected })) {
            deletion = nil
        }
        return (result, items, deletion)
    }

    // The listing keeps the selected receipt when reconciliation retires
    // the journal entry. Its UUID still identifies the exact trash item.
    func confirmedDeletion(of selected: String) async throws -> FileDeletion? {
        guard !observedReceipts.isEmpty else { return nil }
        let records = try await Self.journal.read(file)
        for record in records.reversed() where record.complete && observedReceipts.contains(record.command.id) {
            if let deletion = record.deletion(of: selected) { return deletion }
        }
        return nil
    }

    func project(_ entries: [Entry]) async throws -> [Entry] {
        try await snapshot(entries, selected: nil, saved: nil).entries
    }

    func items() async throws -> [Item] {
        pendingItems(try await Self.journal.read(file))
    }

    private func pendingItems(_ records: [Record]) -> [Item] {
        let restoring = Set(records.filter { $0.command.kind == .restore }.map { $0.command.document })
        return records.filter { !$0.complete }.map { record in
            let c = record.command
            return Item(
                id: c.id, title: record.title, error: record.error,
                deletedPath: c.kind.deleting && !restoring.contains(c.id) ? c.from : nil,
                restoringID: c.kind == .restore ? c.document : nil)
        }
    }

    // A create runs in a document session, including when the editor opens
    // before the shelf starts replaying. Freeze only earlier changes to this
    // path. Later moves/deletes of this draft already wait for its receipt.
    func prerequisites(for path: String, document: String) async throws -> [String] {
        var ids = [String]()
        for record in try await Self.journal.read(file) where !record.complete {
            let command = record.command
            // Older journals didn't record prerequisites. Stop at the first
            // operation that already depends on this draft.
            if command.document == document || command.children.contains(document) { break }
            if within(path, command.path) || (!command.from.isEmpty && within(path, command.from)) {
                ids.append(command.id)
            }
        }
        return ids
    }

    func requireCompleted(_ ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        let waiting = Set(ids)
        if let record = try await Self.journal.read(file).first(where: {
            !$0.complete && waiting.contains($0.command.id)
        }) {
            throw SyncFailure("Waiting for an earlier file change. \(record.title)")
        }
    }

    // After a refused create, consecutive renames can supply a new target.
    // Don't jump across a folder change or any operation on another file.
    func alternative(for document: String, from original: String) async throws -> SyncStore.Creation.Attempt? {
        var path = original
        var moves = [String]()
        for record in try await Self.journal.read(file) where !record.complete {
            let command = record.command
            guard command.kind == .moveFile, command.document == document, command.from == path else { break }
            moves.append(command.id)
            path = command.path
        }
        return moves.isEmpty ? nil : .init(path: path, moves: moves)
    }

    // A receipt for creation at the final name covers these exact moves.
    // Preserve their offline projection until the shelf stores a fresh tree.
    func createdThrough(_ moves: [String]) async throws {
        guard !moves.isEmpty else { return }
        let covered = Set(moves)
        try await Self.journal.change(file) { records, _ in
            for index in records.indices where covered.contains(records[index].command.id) {
                records[index].complete = true
                records[index].error = nil
            }
        }
    }

    func hasPending() async throws -> Bool {
        try await Self.journal.read(file).contains { !$0.complete }
    }

    func cancel(id: String) async throws {
        try await Self.journal.cancel(file, id: id)
    }

    func redirect(_ id: String, from previous: SyncStore.Creation, to next: SyncStore.Creation) async throws {
        try await Self.journal.redirect(file, id: id, from: previous, to: next)
    }

    func replay(api: API, pending: Set<String>) async throws {
        struct Receipt: Decodable {
            let ok: Bool
            let identity: String?
            let cancelled: Bool?
        }
        let records = try await Self.journal.read(file)
        observedReceipts = Set(records.filter(\.complete).map { $0.command.id })
        // Commands added during this replay need a fresh pending-draft check.
        let queued = Set(records.map { $0.command.id })
        guard !queued.isEmpty else { return }
        while !Task.isCancelled,
            let (command, undo) = try await Self.journal.next(file, queued: queued, pending: pending)
        {
            let receipt: Receipt
            do {
                let body = try JSONEncoder().encode(command)
                let endpoint = undo ? "/api/offline/file/undo" : "/api/offline/file"
                let bytes = try await api.data(endpoint, method: "POST", body: body)
                receipt = try JSONDecoder().decode(Receipt.self, from: bytes)
                guard receipt.ok, command.kind != .create || receipt.identity != nil else {
                    throw SyncFailure("The server did not confirm the file change.")
                }
            } catch {
                try await Self.journal.finish(file, command: command, identity: nil, error: error.localizedDescription)
                throw error
            }
            try await Self.journal.finish(
                file, command: command, identity: receipt.identity, error: nil, cancelled: receipt.cancelled == true)
            observedReceipts.insert(command.id)
        }
    }

    /// Call only after storing the listing fetched after replay. A failed tree
    /// refresh must leave the acknowledged projection available offline.
    func reconciled() async throws {
        let ids = observedReceipts
        guard !ids.isEmpty else { return }
        // Once the delete projection is retired, an unlisted creation must
        // not bring the trashed file back into the drawer. A queued restore
        // carries the same entries and may already have brought it back.
        var deleted = Set<String>()
        for record in try await Self.journal.read(file) {
            if record.complete && ids.contains(record.command.id) && record.command.kind.deleting {
                deleted.formUnion(record.removed.compactMap(\.id))
            } else if record.command.kind == .restore {
                deleted.subtract(record.removed.compactMap(\.id))
            }
        }
        if !deleted.isEmpty {
            let store = SyncStore(directory: file.deletingLastPathComponent())
            let confirmed = try await store.confirmedCreations()
            try await store.reconciledCreations(deleted.intersection(confirmed))
        }
        try await Self.journal.change(file) { records, _ in
            records.removeAll { $0.complete && ids.contains($0.command.id) }
        }
        observedReceipts.subtract(ids)
    }
}

private func within(_ path: String, _ root: String) -> Bool {
    path == root || path.hasPrefix(root + "/")
}
