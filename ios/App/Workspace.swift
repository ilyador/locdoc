import Foundation
import Observation
import Security

struct Workspace: Codable, Identifiable {
    let id: UUID
    let scope: String
    let api: API
    var name: String
    let folder: String?
    let single: String?
    var root: String? = nil
    var permission: String? = nil
    var owner: Bool { api.token == nil }
    var directory: URL { URL.applicationSupportDirectory.appending(path: id.uuidString, directoryHint: .isDirectory) }
}

// Persist the server-issued session and share capability only in this device's Keychain.
enum Accounts {
    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.simplicitybinary.locdoc",
            kSecAttrAccount as String: "workspaces",
        ]
    }

    static func read() throws -> [Workspace] {
        var value: CFTypeRef?
        var lookup = query
        lookup[kSecReturnData as String] = true
        let status = SecItemCopyMatching(lookup as CFDictionary, &value)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let data = value as? Data else { throw failure(status) }
        return try JSONDecoder().decode([Workspace].self, from: data)
    }

    static func save(_ spaces: [Workspace]) throws {
        let fields: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(spaces),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        var status = SecItemUpdate(query as CFDictionary, fields as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(fields) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw failure(status) }
    }

    private static func failure(_ status: OSStatus) -> NSError {
        NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
}

@MainActor @Observable final class Library {
    var spaces: [Workspace] = []
    var generation = UUID()
    var incoming: Address?
    private var connection = UUID()

    func open(_ url: URL) {
        if let space = spaces.first, let id = WidgetSnapshot.destination(url, in: space) {
            connection = UUID()
            incoming = nil
            UserDefaults.standard.set(id, forKey: space.id.uuidString)
            generation = UUID()
            return
        }
        guard let address = Address.shared(url) else { return }
        connection = UUID()
        if let existing = spaces.first(where: { $0.api.origin == address.origin && $0.api.token == address.token }) {
            // A previously opened share can reopen from disk in airplane mode.
            // The document session checks permission and replays changes on reconnect.
            if existing.single == nil, let id = address.selection {
                UserDefaults.standard.set(id, forKey: existing.id.uuidString)
            }
            do {
                try select(existing)
                incoming = nil
            } catch { problem = error.localizedDescription }
        } else {
            incoming = address
        }
    }
    var problem: String?

    private static let testing =
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        || NSClassFromString("XCTestCase") != nil
    static var widgetFile: URL? { testing ? nil : WidgetSnapshot.file }

    init() {
        // Hosted tests use temporary workspaces. Never open the signed-in
        // workspace or run its background sync while exercising fixtures.
        guard !Self.testing else { return }
        do {
            spaces = try Accounts.read()
            try WidgetSnapshot.activate(spaces.first?.id, at: Self.widgetFile)
        } catch { problem = error.localizedDescription }
    }

    func publishWidget(_ shelf: Shelf) async {
        let id = shelf.space.id
        let revision = shelf.widgetRevision
        let current = generation
        guard revision > 0, spaces.first?.id == id, let file = Self.widgetFile else { return }
        let rows = await WidgetSnapshot.recent(workspace: id, entries: shelf.entries)
        guard !Task.isCancelled, shelf.widgetRevision == revision,
            let snapshot = await shelf.previews.fill(rows, directory: shelf.space.directory)
        else { return }
        guard !Task.isCancelled, generation == current, spaces.first?.id == id,
            shelf.widgetRevision == revision
        else { return }
        do { try WidgetSnapshot.publish(snapshot, to: file) } catch { problem = error.localizedDescription }
    }

    func select(_ space: Workspace) throws {
        try WorkspaceWrites.shared.check(space.directory)
        let next = [space] + spaces.filter { $0.id != space.id }
        try Accounts.save(next)
        spaces = next
        generation = UUID()
        do { try WidgetSnapshot.activate(space.id, at: Self.widgetFile) } catch { problem = error.localizedDescription }
    }

    func connect(_ address: Address, key: String, name: String) async throws {
        let request = UUID()
        connection = request
        var api = API(origin: address.origin, token: address.token)
        let config: Configuration
        if let token = address.token {
            config = try await api.get("/api/open/" + token + (address.selection.map { "?doc=" + $0 } ?? ""))
        } else {
            api = try await api.login(key: key)
            config = try await api.get("/api/config")
            guard config.owner else { throw URLError(.userAuthenticationRequired) }
        }
        // A locked or temporarily unavailable Keychain may have prevented the
        // launch read. Never replace accounts and strand their offline drafts.
        spaces = try Accounts.read()
        guard connection == request else { throw CancellationError() }
        let old = spaces.first {
            $0.scope == config.offlineScope && $0.api.origin == address.origin && $0.api.token == address.token
        }
        if let old { api.guest = old.api.guest }
        let space = Workspace(
            id: old?.id ?? UUID(), scope: config.offlineScope, api: api,
            name: config.ownerName ?? name, folder: config.folder?.name,
            single: config.folder == nil ? config.document?.id : nil,
            root: config.root, permission: config.document?.permission)
        try WorkspaceWrites.shared.check(space.directory)
        try FileManager.default.createDirectory(at: space.directory, withIntermediateDirectories: true)
        if let document = config.document {
            let pending = try await SyncSession.pendingIDs(directory: space.directory)
            if !pending.contains(document.id) {
                try await SyncSession.cache(document, directory: space.directory)
            }
        }
        if let entries = config.entries ?? config.document.map({ [Entry($0)] }) {
            try await Listing(entries: entries, singlePermission: space.single == nil ? nil : space.permission)
                .write(to: space.directory)
        }
        guard connection == request else { throw CancellationError() }
        if let id = config.document?.id {
            UserDefaults.standard.set(id, forKey: space.id.uuidString)
        }
        try select(space)
        incoming = nil
    }

    func refreshProfile(_ shelf: Shelf) async {
        let original = shelf.space
        guard original.owner else { return }
        let current = generation
        guard let config: Configuration = try? await original.api.get("/api/config"),
            !Task.isCancelled, current == generation, spaces.first?.id == original.id,
            config.owner, config.offlineScope == original.scope
        else { return }
        let name = config.ownerName ?? original.name
        guard name != original.name || config.root != original.root else { return }
        var updated = original
        updated.name = name
        updated.root = config.root
        var next = spaces
        next[0] = updated
        do {
            try Accounts.save(next)
            spaces = next
            shelf.space = updated
        } catch { problem = error.localizedDescription }
    }

    func signOut(_ space: Workspace) async throws {
        guard spaces.contains(where: { $0.id == space.id }) else { return }
        let directory = space.directory
        try WorkspaceWrites.shared.close(directory)
        do {
            try await Self.requireClean(directory)
            if space.owner { _ = try await space.api.data("/api/logout", method: "POST") }
            let next = spaces.filter { $0.id != space.id }
            try Accounts.save(next)
            SyncSession.stopAll(directory: directory)
            spaces = next
            generation = UUID()
            do { try WidgetSnapshot.activate(next.first?.id, at: Self.widgetFile) } catch {
                problem = error.localizedDescription
            }
        } catch {
            WorkspaceWrites.shared.reopen(directory)
            throw error
        }
        // Keep the old ID closed. A late download or editor callback must not
        // recreate this workspace after its credentials have been removed.
        UserDefaults.standard.removeObject(forKey: space.id.uuidString)
        UserDefaults.standard.removeObject(forKey: "folders." + space.id.uuidString)
        try await SyncStore.removeSignedOutDirectory(directory)
    }

    static func requireClean(_ directory: URL) async throws {
        guard try await SyncSession.pendingIDs(directory: directory).isEmpty,
            try await !FileQueue(directory: directory).hasPending(),
            try await CommentJournal.shared.pending(directory).isEmpty
        else {
            throw APIError(status: 0, message: "Sync your local changes before signing out.")
        }
    }
}

struct Listing: Codable {
    var entries: [Entry] = []
    var tag: String?
    var received: Bool?
    var singlePermission: String?
    var openDeletion: FileDeletion?

    // Direct links have no tree endpoint. Keep the filename (including the
    // editor format), widget date and drawer permission together across opens.
    mutating func updateSingle(_ id: String, from document: Document) throws -> Bool {
        guard document.id == id else { throw URLError(.cannotParseResponse) }
        let next = [Entry(document)]
        guard entries != next || singlePermission != document.permission else { return false }
        entries = next
        singlePermission = document.permission
        return true
    }

    // Keep the cached document reachable for export and recovery. A timeout
    // says nothing about permission, so only replace it on an access refusal.
    mutating func markUnavailable(_ error: APIError) throws -> Bool {
        guard [401, 403, 404, 410].contains(error.status) else { throw error }
        guard singlePermission != "unavailable" else { return false }
        singlePermission = "unavailable"
        for i in entries.indices { entries[i].shared = false }
        return true
    }

    @MainActor
    func prefetch(
        copies: [String: OfflineCopy], pending: Set<String>, selected: String?,
        fetch: (String, OfflineVersion) async throws -> Void
    ) async -> String? {
        let candidates = entries.filter { entry in
            guard let id = entry.id, selected != id, !pending.contains(id) else { return false }
            guard let copy = copies[id], copy.file == OfflineVersion(entry) else { return true }
            return copy.needsCheck(at: Date())
        }.sorted { ($0.modified ?? 0) > ($1.modified ?? 0) }
        var failure: String?
        for entry in candidates {
            guard !Task.isCancelled, let id = entry.id else { break }
            do { try await fetch(id, OfflineVersion(entry)) } catch {
                if Task.isCancelled { break }
                if (error as? APIError)?.status == 429 { return error.localizedDescription }
                failure = failure ?? "Could not finish downloading \(entry.label). \(error.localizedDescription)"
            }
        }
        return failure
    }

    static func read(from directory: URL) async throws -> Listing {
        let url = directory.appending(path: "listing.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return Listing() }
        return try JSONDecoder().decode(Listing.self, from: Data(contentsOf: url))
    }

    func write(to directory: URL) async throws {
        try await ListingWriter.shared.write(self, to: directory)
    }
}

// A cancelled refresh can still be encoding a large tree when its successor
// starts. Serialize commits so an older listing cannot overwrite a newer one.
private actor ListingWriter {
    static let shared = ListingWriter()

    func write(_ listing: Listing, to directory: URL) throws {
        let data = try JSONEncoder().encode(listing)
        try Task.checkCancellation()
        try data.write(to: directory.appending(path: "listing.json"), options: .atomic)
    }
}

// Rebuild on listing changes, then update one ID per download. The drawer
// can display progress without scanning every document for each receipt.
struct OfflineAvailability {
    private var listed = Set<String>()
    private var available = Set<String>()
    var total: Int { listed.count }
    var ready: Int { available.count }

    mutating func rebuild(_ entries: [Entry], ready: (String) -> Bool) {
        listed = Set(entries.compactMap(\.id))
        available = listed.filter(ready)
    }

    mutating func update(_ id: String, ready: Bool) {
        if ready && listed.contains(id) { available.insert(id) } else { available.remove(id) }
    }
}

// A partial walk can omit a live document. Check one omitted creation per
// poll, oldest first, and give each ID at least a minute between checks.
struct CreationChecks {
    private var next = [String: ContinuousClock.Instant]()

    mutating func probe(_ missing: Set<String>, now: ContinuousClock.Instant = .now) -> String? {
        next = next.filter { missing.contains($0.key) }
        let unseen = missing.first { next[$0] == nil }
        let oldest = next.min { $0.value < $1.value }
        guard let id = unseen ?? oldest.flatMap({ $0.value <= now ? $0.key : nil }) else { return nil }
        next[id] = now + .seconds(60)
        return id
    }

    static func removed(_ error: Error) -> Bool {
        // Only Store.doc's explicit missing-identity response counts. A
        // proxy 404 or an inaccessible file says nothing about retirement.
        guard let failure = error as? APIError else { return false }
        return failure.status == 404 && failure.message == "Document not found."
    }
}

@MainActor @Observable final class Shelf {
    var feedback = FileFeedback()
    var space: Workspace
    let files: FileQueue
    var fileChanges: [FileQueue.Item] = []
    var comments: [CommentJournal.Command] = []
    var entries: [Entry] = [] {
        didSet { recount() }
    }
    private(set) var availability = OfflineAvailability()
    private var versions: [String: OfflineVersion] = [:]
    private var copies: [String: OfflineCopy] = [:] {
        didSet { copyRevision += 1 }
    }
    @ObservationIgnored private var copyRevision = 0
    @ObservationIgnored private var lastChange: UUID?
    private var openProblem: String?
    private var projected = false
    private var fontProblem: String?
    private var hasListing: Bool {
        projected && !changedListing && (listing.received == true || listing.tag != nil || !listing.entries.isEmpty)
    }

    enum ServerStatus: String {
        case checking = "Checking server…"
        case ready = "Server ready"
        case unavailable = "Server unavailable"
    }

    private(set) var serverStatus = ServerStatus.checking
    var offlineReady: Bool {
        hasListing && openProblem == nil && downloadProblem == nil && availability.ready == availability.total
    }

    var offlineStatus: String {
        if offlineProblem != nil && (!fileChanges.isEmpty || !comments.isEmpty || !pending.isEmpty) {
            return "Offline changes waiting"
        }
        if !offlineReady {
            return offlineProblem == nil ? "Preparing offline access…" : "Offline access incomplete"
        }
        return "Available offline"
    }

    var singlePermission: String? { loaded ? listing.singlePermission ?? space.permission : nil }
    var offlineProblem: String? { notice ?? openProblem ?? downloadProblem ?? fontProblem }

    func available(_ id: String) -> Bool {
        guard let copy = copies[id] else { return false }
        return versions[id] == copy.file && copy.media != nil
    }

    private func record(_ copy: OfflineCopy?, for id: String) {
        copies[id] = copy
        let ready = available(id)
        availability.update(id, ready: ready)
    }

    private func recount() {
        var next = OfflineAvailability()
        next.rebuild(entries, ready: available)
        availability = next
    }

    private func indexVersions() {
        versions = Dictionary(
            uniqueKeysWithValues: listing.entries.compactMap { entry in
                entry.id.map { ($0, OfflineVersion(entry)) }
            })
        recount()
    }
    var pending: Set<String> = []
    var notice: String?
    var openDeletion: FileDeletion?
    private var checkedSelection: String?
    var chapterJump: ChapterJump?

    var deletionConfirmed: Bool {
        openDeletion != nil && listing.openDeletion?.id == openDeletion?.id
    }

    func allowsEditing(_ id: String) -> Bool {
        checkedSelection == id && openDeletion == nil
    }

    var selection: [String] {
        didSet {
            if oldValue.last != selection.last {
                chapterJump = nil
                checkedSelection = nil
                openDeletion = nil
            }
            openProblem = nil
            UserDefaults.standard.set(selection.last, forKey: space.id.uuidString)
        }
    }
    private(set) var widgetRevision = 0
    @ObservationIgnored let previews = WidgetPreviews()
    @ObservationIgnored private var previewUpdate: Task<Void, Never>?

    func widgetTextChanged(_ url: URL) {
        guard url.deletingLastPathComponent().path == space.directory.path,
            previews.invalidate(url.lastPathComponent), previewUpdate == nil
        else { return }
        previewUpdate = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
            self?.flushWidget()
        }
    }

    func flushWidget() {
        guard let update = previewUpdate else { return }
        update.cancel()
        previewUpdate = nil
        widgetRevision += 1
    }
    var refreshID = 0
    private var listing = Listing()
    private var loaded = false
    private var changedListing = false
    @ObservationIgnored private var creationChecks = CreationChecks()
    private var downloadProblem: String?

    init(_ space: Workspace) {
        self.space = space
        files = FileQueue(directory: space.directory)
        selection = (space.single ?? UserDefaults.standard.string(forKey: space.id.uuidString)).map { [$0] } ?? []
    }

    func refresh() { refreshID += 1 }

    func discardedCopy(_ id: String) {
        record(nil, for: id)
        if selection.last == id, space.single == nil, versions[id] == nil { selection = [] }
        refresh()
    }

    func loadLocal() async throws {
        if !loaded {
            let saved = try await Listing.read(from: space.directory)
            try Task.checkCancellation()
            let stored = try await SyncStore(directory: space.directory).offlineCopies()
            try Task.checkCancellation()
            copies = stored
            listing = saved
            indexVersions()
            loaded = true
        }
        let revision = refreshID
        let selected = selection.last
        let directory = space.directory
        let local = try await SyncSession.localDocuments(directory: directory).map(Entry.init)
        let ids = Set(listing.entries.compactMap(\.id))
        let missing = local.filter { !($0.id.map(ids.contains) ?? false) }
        let comments = try await CommentJournal.shared.pending(directory)
        let dirty = try await SyncSession.pendingIDs(directory: directory)
        let snapshot = try await files.snapshot(listing.entries + missing, selected: selected, saved: listing.openDeletion)
        try Task.checkCancellation()
        guard revision == refreshID, selected == selection.last else { throw CancellationError() }
        let next = snapshot.entries
        fileChanges = snapshot.items
        if openDeletion?.id != snapshot.deletion?.id { openDeletion = snapshot.deletion }
        checkedSelection = selected
        self.comments = comments
        if next != entries || widgetRevision == 0 {
            entries = next
            widgetRevision += 1
        }
        if pending != dirty { pending = dirty }
        projected = true
    }

    // Save the selected receipt before reconciliation retires the delete.
    // Keep it during a queued restore so cancelling that restore can still
    // recover the original even after navigating away and coming back.
    private func rememberDeletion() async throws {
        var receipt: FileDeletion?
        if let selected = selection.last, versions[selected] == nil {
            receipt = try await files.confirmedDeletion(of: selected)
            try Task.checkCancellation()
            if receipt == nil, let current = openDeletion, current.contains(selected) {
                let restoring = fileChanges.contains { $0.restoringID == current.id }
                let deleting = fileChanges.contains { $0.id == current.id }
                if listing.openDeletion?.id == current.id || (restoring && !deleting) { receipt = current }
            }
        }
        if receipt == nil, let saved = listing.openDeletion,
            fileChanges.contains(where: { $0.restoringID == saved.id })
        {
            receipt = saved
        }
        if listing.openDeletion?.id != receipt?.id {
            listing.openDeletion = receipt
            changedListing = true
        }
    }

    func run() async {
        let directory = space.directory
        // Navigation can cancel an editor task immediately after a journal
        // commit. Reconcile its receipts when the shelf resumes.
        let revision = copyRevision
        if loaded, let saved = try? await SyncStore(directory: directory).offlineCopies(),
            !Task.isCancelled, revision == copyRevision
        {
            copies = saved
            recount()
        }
        #if os(iOS)
            let fonts = Task {
                while !Task.isCancelled {
                    do {
                        try await EditorFonts.refresh(api: space.api)
                        if !Task.isCancelled { fontProblem = nil }
                    } catch {
                        if !Task.isCancelled { fontProblem = error.localizedDescription }
                    }
                    try? await Task.sleep(for: .seconds(60))
                }
            }
            defer { fonts.cancel() }
        #endif
        // One bounded worker keeps downloads off the replay and listing path.
        // A new poll schedules at most one more pass over the newest tree.
        let (passes, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let worker = Task {
            for await _ in passes {
                if Task.isCancelled { break }
                await API.$preparingOffline.withValue(true) { await download() }
            }
        }
        defer {
            signal.finish()
            worker.cancel()
        }
        while !Task.isCancelled {
            do {
                try await loadLocal()
                var failures: [String] = []
                for id in pending where id != selection.last {
                    try Task.checkCancellation()
                    do { try await SyncSession.replay(id: id, api: space.api, directory: directory) } catch {
                        failures.append(error.localizedDescription)
                    }
                }
                try Task.checkCancellation()
                let dirty = try await SyncSession.pendingIDs(directory: directory)
                do { try await CommentJournal.shared.replay(space.api, directory, waiting: dirty) } catch {
                    failures.append(error.localizedDescription)
                }
                let waiting = try await CommentJournal.shared.pending(directory).map(\.document)
                do { try await files.replay(api: space.api, pending: dirty.union(waiting)) } catch {
                    failures.append(error.localizedDescription)
                }
                let store = SyncStore(directory: directory)
                let confirmed = space.owner ? try await store.confirmedCreations() : []
                try await refreshListing(failures: &failures)
                try Task.checkCancellation()
                try await rememberDeletion()
                if listing.received != true {
                    listing.received = true
                    changedListing = true
                }
                if changedListing {
                    try await listing.write(to: directory)
                    try Task.checkCancellation()
                    changedListing = false
                }
                try Task.checkCancellation()
                let listed = confirmed.filter { versions[$0] != nil }
                try await store.reconciledCreations(listed)
                if let id = creationChecks.probe(confirmed.subtracting(listed)) {
                    do {
                        _ = try await API.$preparingOffline.withValue(true) {
                            try await space.api.data("/api/docs/\(id)/offline")
                        }
                    } catch  where CreationChecks.removed(error) {
                        try Task.checkCancellation()
                        try await store.reconciledCreations([id])
                    } catch {
                        failures.append(error.localizedDescription)
                    }
                }
                try Task.checkCancellation()
                try await files.reconciled()
                try await loadLocal()
                notice = failures.first
                signal.yield(())
            } catch {
                if Task.isCancelled { return }
                notice = error.localizedDescription
            }
            try? await Task.sleep(for: .seconds(8))
        }
    }

    // A cached listing can be complete while the server is unreachable.
    // Use the existing workspace request, including an unchanged tree response.
    private func refreshListing(failures: inout [String]) async throws {
        let changed: Bool
        do {
            if let id = space.single {
                let metadata: Document = try await space.api.get("/api/docs/\(id)/offline")
                try Task.checkCancellation()
                changed = try listing.updateSingle(id, from: metadata)
            } else {
                let tree = try await space.api.tree(tag: listing.tag, entries: listing.entries)
                try Task.checkCancellation()
                if let tree {
                    listing.entries = tree.entries
                    listing.tag = tree.tag
                }
                changed = tree != nil
            }
            serverStatus = .ready
        } catch {
            try Task.checkCancellation()
            serverStatus = .unavailable
            guard space.single != nil, let failure = error as? APIError else { throw error }
            changed = try listing.markUnavailable(failure)
            failures.append(failure.localizedDescription)
        }
        if changed {
            projected = false
            indexVersions()
            changedListing = true
        }
    }

    private func download() async {
        let store = SyncStore(directory: space.directory)
        let failure = await listing.prefetch(copies: copies, pending: pending, selected: selection.last) {
            id, version in
            @MainActor func current() -> Bool {
                !Task.isCancelled && selection.last != id && !pending.contains(id) && versions[id] == version
            }
            guard current() else { return }
            let recheck = copies[id]?.file == version
            let document: Document = try await space.api.get("/api/docs/" + id + (recheck ? "/offline" : ""))
            guard current() else { return }
            guard document.id == id else { throw URLError(.cannotParseResponse) }
            if !recheck {
                guard try await SyncSession.cache(document, directory: space.directory) else {
                    if current() { throw SyncFailure("Open the document to refresh its offline copy.") }
                    return
                }
                guard current() else { return }
                let text = OfflineCopy(file: version, media: nil, epoch: document.collaborationEpoch)
                try await store.markOffline(id, text)
                guard current() else { return }
                record(text, for: id)
            }
            let copy = try await cacheExtras(document, version: version)
            guard current() else { return }
            try await store.markOffline(id, copy)
            if current() { record(copy, for: id) }
        }
        if !Task.isCancelled { downloadProblem = failure }
    }

    struct OpenCheck: Equatable {
        let id: String
        let file: OfflineVersion?
        let change: UUID?
        let connected: Bool
    }

    func openCheck(_ session: SyncSession) -> OpenCheck {
        OpenCheck(
            id: session.id, file: versions[session.id], change: session.offlineChange,
            connected: session.canPrepareOffline)
    }

    // The foreground owns its replica. Never overwrite it with an HTTP
    // snapshot. Coalesce typing and check only metadata and missing assets.
    func prepareOpen(_ session: SyncSession) async {
        await API.$preparingOffline.withValue(true) { await prepareCurrentVersion(session) }
    }

    private func prepareCurrentVersion(_ session: SyncSession) async {
        let check = openCheck(session)
        let id = check.id
        @MainActor func current() -> Bool { !Task.isCancelled && selection.last == id && openCheck(session) == check }
        guard current(), let version = check.file else { return }
        if let change = check.change, change != lastChange {
            lastChange = change
            record(nil, for: id)
        }
        openProblem = nil
        guard check.connected else { return }
        let store = SyncStore(directory: space.directory)
        if check.change != nil { try? await Task.sleep(for: .milliseconds(750)) }
        while current() {
            do {
                let document: Document = try await space.api.get("/api/docs/\(id)/offline")
                guard current() else { return }
                guard document.id == id, document.collaborationEpoch == session.document?.collaborationEpoch else {
                    throw SyncFailure("Reconnect to refresh this offline copy.")
                }
                let previous = copies[id]
                let copy = try await cacheExtras(document, version: version) {
                    if current() { session.reloadMedia() }
                }
                guard current() else { return }
                session.cachedMedia(document)
                if previous?.file != version { try await session.catchUp() }
                guard current() else { return }
                try await store.markOffline(id, copy)
                guard current() else { return }
                record(copy, for: id)
                openProblem = nil
                if copy.mutable == false { return }
                try await Task.sleep(for: .seconds(60))
            } catch {
                guard current() else { return }
                openProblem = error.localizedDescription
                try? await Task.sleep(for: .seconds(8))
            }
        }
    }

    private func cacheExtras(
        _ document: Document, version: OfflineVersion,
        changedMedia: @MainActor () -> Void = {}
    ) async throws -> OfflineCopy {
        guard let media = document.offlineMedia else { throw URLError(.cannotParseResponse) }
        let id = document.id
        let directory = space.directory
        if let previous = copies[id] {
            let changedEpoch = previous.epoch != document.collaborationEpoch
            if previous.media != nil && (changedEpoch || previous.media != media) {
                let text = OfflineCopy(file: previous.file, media: nil, epoch: previous.epoch)
                record(text, for: id)
                try await SyncStore(directory: directory).markOffline(id, text)
            }
            if changedEpoch { throw SyncFailure("Reopen the recovered document to refresh its offline copy.") }
        }
        async let comments = CommentJournal.shared.read(space.api, directory, id, requireFresh: true)
        try await EditorCache(directory: directory).preloadMedia(
            api: space.api, document: document, changedMedia: changedMedia)
        _ = try await comments
        return OfflineCopy(
            file: version, media: media, epoch: document.collaborationEpoch, mutable: document.offlineMutable)
    }
}
