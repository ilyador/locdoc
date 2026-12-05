import Foundation
import Observation

#if os(iOS)
    import UIKit
    import Network
#endif

@MainActor @Observable
final class SyncSession {
    let id: String
    private let api: API
    private let store: SyncStore
    private let allowsInput: @MainActor () -> Bool
    private(set) var document: Document?
    private(set) var text = ""
    private(set) var revision = 0
    private(set) var people = [SyncPerson]()
    private(set) var mediaDisplayRevision = 0
    private(set) var offlineChange: UUID?
    @ObservationIgnored private var barriers: [AsyncStream<Void>.Continuation] = []
    private(set) var blockedUploads = [String]()
    private var cancellingUpload = false
    @ObservationIgnored private var sendingUploads = false
    private(set) var error: String?
    @ObservationIgnored private(set) var editProblem: String?
    private var storageError: String?
    private var writes = 0
    private var dirty: String?
    private var creation: SyncStore.Creation?
    private(set) var restart = 0
    private(set) var creationRefused = false
    private var rejection: String?
    private var denied = false
    private var projection = "0"
    private var synced = false
    private var running = false
    @ObservationIgnored var onRemote: (([TextEdit]) -> Void)?
    @ObservationIgnored private var replica: Replica?
    private var hasUndo = false
    private var hasRedo = false
    var canUndo: Bool { editable && hasUndo }
    var canRedo: Bool { editable && hasRedo }
    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private var output: AsyncStream<Data>.Continuation?
    @ObservationIgnored private var checkpoint = SyncCheckpoint()
    @ObservationIgnored private var sentDiff = false
    @ObservationIgnored private var peers = SyncPresence()
    @ObservationIgnored private var name = ""
    @ObservationIgnored private var cursor: (Data, Data)?
    @ObservationIgnored private var clock: UInt64 = 0
    @ObservationIgnored private var cursorTask: Task<Void, Never>?
    @ObservationIgnored private var sleeper: Task<Void, Never>?
    @ObservationIgnored private var lastMessage = ContinuousClock.now
    @ObservationIgnored private var uploadRevision = 0
    @ObservationIgnored private var worker: Task<Void, Error>?

    private static var active = [URL: SyncSession]()
    private var key: URL { store.directory.appendingPathComponent(id) }

    init(id: String, api: API, directory: URL, allowsInput: @escaping @MainActor () -> Bool = { true }) {
        self.id = id
        self.api = api
        self.store = SyncStore(directory: directory)
        self.allowsInput = allowsInput
    }

    var ready: Bool { document != nil }
    var canPrepareOffline: Bool { synced && !pending && storageError == nil }

    func reloadMedia() { mediaDisplayRevision += 1 }

    func cachedMedia(_ fresh: Document) {
        guard var metadata = document, metadata.id == fresh.id else { return }
        let changed = metadata.offlineMedia != fresh.offlineMedia
        if changed || metadata.mediaToken != fresh.mediaToken || metadata.attachmentDepth != fresh.attachmentDepth {
            metadata.attachmentDepth = fresh.attachmentDepth
            metadata.offlineMedia = fresh.offlineMedia
            metadata.mediaToken = fresh.mediaToken
            document = metadata
            persist(.metadata(metadata, created: false))
        }
        if changed { reloadMedia() }
    }

    // A tree or HTTP response can overtake an update on the socket. Ask for
    // just the missing operations and wait for the ordered reply before the
    // store records completion behind the journal writes.
    func catchUp() async throws {
        guard canPrepareOffline, let replica else { throw CancellationError() }
        let frame = SyncWire.frame([0, 0], try replica.vector())
        let (replies, reply) = AsyncStream<Void>.makeStream()
        barriers.append(reply)
        send(frame)
        for await _ in replies { return }
        throw CancellationError()
    }
    var pending: Bool { dirty != nil || creation != nil }
    var needsRecovery: Bool {
        pending && (creationRefused || denied || rejection != nil || projection == "3" || document?.edit == false)
    }
    // A queued delete locks input immediately. Earlier edits must still
    // reach the server and receive their checkpoint before deletion runs.
    var editable: Bool { canSendChanges && allowsInput() }
    private var canSendChanges: Bool {
        running && !cancellingUpload && document?.edit == true && !denied && rejection == nil && projection != "3"
            && storageError == nil
    }
    var status: String {
        if let storageError { return "Keep open and export your text. Local save failed. \(storageError)" }
        if needsRecovery || projection == "3" { return "Recovery needed" }
        if denied { return "Access unavailable" }
        if !ready { return "Connecting" }
        if writes > 0 && !synced { return "Saving on this device…" }
        if !synced { return pending ? "Offline · draft saved here" : "Available offline" }
        if projection == "1" { return "Waiting for desktop file" }
        if pending || projection != "0" || writes > 0 { return "Saving…" }
        return "Saved to disk"
    }

    func position(_ offset: Int, assoc: Int = 0) throws -> Data {
        guard let replica else { throw SyncFailure("Open the document first.") }
        return try replica.position(offset, before: assoc < 0)
    }

    func resolve(_ position: Data) -> Int? { replica?.resolve(position) }

    private func persist(_ change: SyncStore.Change) {
        #if os(iOS)
            JournalBackgroundTime.shared.beginWrite()
        #endif
        writes += 1
        store.submit(change, id: id) { [weak self] failure in
            #if os(iOS)
                JournalBackgroundTime.shared.endWrite()
            #endif
            guard let self else { return }
            self.writes -= 1
            self.storageError = failure?.localizedDescription
            if failure != nil { self.socket?.cancel() }
        }
    }

    @discardableResult
    func edit(_ change: TextEdit) -> Bool { edit([change]) }

    @discardableResult
    func edit(_ changes: [TextEdit]) -> Bool {
        editProblem = nil
        guard editable, !changes.isEmpty, let replica else { return false }
        do {
            try WorkspaceWrites.shared.check(store.directory)
            let update = try replica.edit(changes)
            publish(update, changes: changes, notifyEditor: false)
            return true
        } catch {
            editProblem = error.localizedDescription
            return false
        }
    }

    func stopCapturing() { replica?.stopCapturing() }
    func undo(plain: Bool? = nil) throws { try navigate(redo: false, plain: plain ?? storedPlain) }
    func redo(plain: Bool? = nil) throws { try navigate(redo: true, plain: plain ?? storedPlain) }

    // A queued rename can switch the visible editor before the server
    // confirms the extension. Either grammar may still own conversations.
    var storedPlain: Bool {
        let format = ((document?.path ?? "") as NSString).pathExtension.lowercased()
        return format == "txt" || format == "ink"
    }

    private func navigate(redo: Bool, plain: Bool) throws {
        guard editable, let replica else { throw SyncFailure("This document is read-only.") }
        try WorkspaceWrites.shared.check(store.directory)
        let result: (Data, [TextEdit])
        do {
            result = try replica.navigate(redo: redo, plain: plain, both: plain != storedPlain)
        } catch {
            refreshHistory()
            throw error
        }
        let (update, changes) = result
        // A peer may already have removed the entire captured insertion.
        guard !update.isEmpty else {
            refreshHistory()
            return
        }
        publish(update, changes: changes, notifyEditor: true)
    }

    private func refreshHistory() {
        hasUndo = replica?.canUndo == true
        hasRedo = replica?.canRedo == true
    }

    private func publish(_ update: Data, changes: [TextEdit], notifyEditor: Bool) {
        let token = UUID().uuidString
        if !pending || offlineChange == nil { offlineChange = UUID() }
        dirty = token
        persist(.append(update, revision: token))
        refreshHistory()
        render(changes, notifyEditor: notifyEditor)
        if sentDiff {
            sendUpdate(update, kind: 2)
        }
    }

    private func render(_ changes: [TextEdit], notifyEditor: Bool) {
        guard !changes.isEmpty else { return }
        for change in changes {
            let start = String.Index(utf16Offset: change.range.location, in: text)
            let end = String.Index(utf16Offset: NSMaxRange(change.range), in: text)
            text.replaceSubrange(start..<end, with: change.text)
        }
        revision += 1
        if notifyEditor { offlineChange = UUID() }
        if let replica, !people.isEmpty { people = peers.people(in: replica) }
        if notifyEditor { onRemote?(changes) }
    }

    private func replaceText(_ value: String) {
        refreshHistory()
        let previous = text.utf16.count
        text = value
        cursor = nil
        revision += 1
        onRemote?([TextEdit(range: NSRange(location: 0, length: previous), text: value)])
    }

    func setName(_ name: String) {
        self.name = name
        schedulePresence()
    }

    func select(_ range: NSRange?) {
        cursor = range.flatMap { try? replica?.selection($0) }
        schedulePresence()
    }

    private func schedulePresence() {
        guard cursorTask == nil, synced else { return }
        cursorTask = Task {
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            cursorTask = nil
            publishPresence()
        }
    }

    private func publishPresence() {
        guard let replica, synced else { return }
        clock += 1
        do {
            send(
                try SyncWire.presence(
                    client: replica.clientID, clock: clock, name: name,
                    anchor: cursor?.0, head: cursor?.1))
        } catch { self.error = error.localizedDescription }
    }

    func retry() {
        sleeper?.cancel()
        socket?.cancel()
    }

    struct Draft: Equatable {
        fileprivate let revision: String?
        fileprivate let creation: SyncStore.Creation?
    }

    var recoveryDraft: Draft? {
        needsRecovery || creation != nil ? Draft(revision: dirty, creation: creation) : nil
    }

    func discardDraft(_ confirmed: Draft) async throws {
        try WorkspaceWrites.shared.beginDiscard(key)
        defer { WorkspaceWrites.shared.endDiscard(key) }
        let uploads = try await EditorCache(directory: store.directory).queuedReferences(id)
        guard recoveryDraft == confirmed, Self.active[key] === self, running else {
            throw SyncFailure("The draft changed. Review it again.")
        }
        guard uploads.isEmpty else {
            blockedUploads = uploads
            throw SyncFailure("Cancel the pending uploads before discarding this draft.")
        }
        // Stop the old socket and HTTP worker before queuing the deletion.
        // Reopen through the usual bootstrap, even if the deletion fails.
        // A revoked link or a failed create may never have another bootstrap.
        stop()
        defer { restart += 1 }
        try await store.discard(id, revision: confirmed.revision, creation: confirmed.creation)
        dirty = nil
        creation = nil
        creationRefused = false
        rejection = nil
        denied = false
        projection = "0"
        error = nil
        replica = nil
        document = nil
        offlineChange = UUID()
        replaceText("")
    }

    @discardableResult
    static func cache(_ document: Document, directory: URL) async throws -> Bool {
        guard active[directory.appendingPathComponent(document.id)] == nil else { return false }
        return try await SyncStore(directory: directory).cache(document)
    }

    static func pendingIDs(directory: URL) async throws -> Set<String> {
        let uploads = try await EditorCache(directory: directory).uploadIDs()
        return try await SyncStore(directory: directory).pendingIDs().union(uploads)
    }

    static func create(path: String, directory: URL) async throws -> Document {
        let document = Document.empty(
            id: UUID().uuidString.lowercased(), path: path,
            state: try Replica().snapshot().base64EncodedString())
        let prior = try await FileQueue(directory: directory).prerequisites(for: path, document: document.id)
        let creation = SyncStore.Creation(request: .init(path: path), prerequisites: prior)
        try await SyncStore(directory: directory).cache(document, creation: creation)
        return document
    }

    static func localDocuments(directory: URL) async throws -> [Document] {
        let uploads = try await EditorCache(directory: directory).uploadIDs()
        return try await SyncStore(directory: directory).localDocuments(uploads: uploads)
    }

    func cancelUpload(_ reference: String, confirmedReference: Bool = false) async throws {
        guard !text.contains(reference) || (confirmedReference && needsRecovery && !editable) else {
            throw SyncFailure("Remove the attachment from the text before cancelling its upload.")
        }
        guard !sendingUploads, !cancellingUpload else {
            throw SyncFailure("Wait for the current upload attempt to finish.")
        }
        cancellingUpload = true
        defer { cancellingUpload = false }
        try await EditorCache(directory: store.directory).cancelUpload(id: id, reference: reference)
        blockedUploads.removeAll { $0 == reference }
        retry()
    }

    static func uploadQueued(id: String, directory: URL) {
        guard let session = active[directory.appendingPathComponent(id)] else { return }
        session.uploadRevision += 1
        session.disconnect()
        session.retry()
    }

    static func previewSource(_ id: String, directory: URL) async throws -> String? {
        if let session = active[directory.appendingPathComponent(id)], session.ready { return session.text }
        return try await SyncStore(directory: directory).load(id)?.text
    }

    static func stopAll(directory: URL) {
        for session in active.values where session.store.directory.path == directory.path { session.stop() }
    }

    static func replay(id: String, api: API, directory: URL) async throws {
        let session = SyncSession(id: id, api: api, directory: directory)
        guard active[session.key] == nil else { return }
        try await session.start(replay: true)
    }

    func run() async {
        do { try await start(replay: false) } catch is CancellationError {} catch {
            self.error = error.localizedDescription
        }
    }

    // The foreground takes ownership before reading. A cancelled reader must
    // check this lease after every suspension, including HTTP and socket reads.
    private func start(replay: Bool) async throws {
        try Task.checkCancellation()
        try WorkspaceWrites.shared.check(store.directory)
        Self.active[key]?.stop()
        Self.active[key] = self
        let task = Task { try await self.loop(replay: replay) }
        worker = task
        defer {
            if Self.active[key] === self && worker == task {
                stop()
                Self.active[key] = nil
            }
        }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
            Task { @MainActor in if self.worker == task { self.stop() } }
        }
    }

    private func stop() {
        running = false
        worker?.cancel()
        sleeper?.cancel()
        disconnect()
    }

    private func loop(replay: Bool) async throws {
        #if os(iOS)
            // Wake a sleeping retry as soon as the phone regains connectivity.
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                if path.status == .satisfied { Task { @MainActor in self?.sleeper?.cancel() } }
            }
            if !replay { monitor.start(queue: .global(qos: .utility)) }
            defer { monitor.cancel() }
        #endif
        var loaded: SyncStore.Loaded?
        while true {
            do {
                loaded = try await store.load(id)
                break
            } catch {
                try Task.checkCancellation()
                if replay { throw error }
                self.error = error.localizedDescription
                await pause(seconds: 3)
                try Task.checkCancellation()
            }
        }
        try Task.checkCancellation()
        storageError = nil
        if let loaded {
            replica = loaded.replica
            dirty = loaded.revision
            creation = loaded.creation
            rejection = loaded.rejection
            error = rejection
            document = loaded.document
            projection = loaded.document.diskConflict == true ? "3" : "0"
            replaceText(loaded.text)
        }
        running = true
        var delay = 1
        while !Task.isCancelled {
            do {
                if denied && !allowsInput() {
                    await pause(seconds: 12)
                    continue
                }
                if storageError != nil {
                    try await store.drain()
                    try Task.checkCancellation()
                    storageError = nil
                }
                if let rejection { throw SyncFailure(rejection) }
                try await refresh()
                try Task.checkCancellation()
                if projection == "3" || needsRecovery { throw SyncFailure("Open the document to review recovery.") }
                let uploads = uploadRevision
                try await sendUploads()
                guard uploads == uploadRevision else { continue }
                try await connect(replay: replay)
                try Task.checkCancellation()
                if replay {
                    try await store.drain()  // Wait for the receipt transaction.
                    if let storageError { throw SyncFailure(storageError) }
                    return
                }
            } catch {
                try Task.checkCancellation()
                if let apiError = error as? APIError, [401, 403, 404, 410].contains(apiError.status), creation == nil {
                    denied = true
                    if var document, document.edit {
                        document.edit = false
                        self.document = document
                        persist(.metadata(document, created: false))
                    }
                }
                self.error = rejection ?? error.localizedDescription
                if replay { throw error }
                let queued = try? await EditorCache(directory: store.directory).queuedReferences(id)
                try Task.checkCancellation()
                blockedUploads = queued ?? []
            }
            if synced { delay = 1 }
            disconnect()
            await pause(seconds: delay)
            delay = min(delay * 2, 12)
        }
    }

    private func pause(seconds: Int) async {
        let wait = Task<Void, Never> { try? await Task.sleep(for: .seconds(seconds)) }
        sleeper = wait
        await wait.value
    }

    private func sendUploads() async throws {
        if cancellingUpload { throw SyncFailure("Cancelling upload…") }
        sendingUploads = true
        defer { sendingUploads = false }
        try await EditorCache(directory: store.directory).sendUploads(api: api, id: id)
        try Task.checkCancellation()
        blockedUploads = []
    }

    // Decode and integrate a full first-open snapshot away from the UI. Once
    // transferred, only this session's main actor accesses the replica.
    private nonisolated static func bootstrap(_ document: Document) async throws -> (Replica, Data, String) {
        let state = try document.syncState()
        let replica = try Replica()
        try replica.replay(state)
        return (replica, state, try replica.text())
    }

    private func sendCreation(_ attempt: SyncStore.Creation.Attempt) async throws {
        let command = ["kind": "create-file", "id": attempt.id, "document": id, "path": attempt.path]
        _ = try await api.data("/api/offline/file", method: "POST", body: JSONEncoder().encode(command))
        try Task.checkCancellation()
        try await FileQueue(directory: store.directory).createdThrough(attempt.moves)
    }

    private func createIfNeeded() async throws {
        guard var plan = creation else { return }
        let files = FileQueue(directory: store.directory)
        let prior: [String]
        if let frozen = plan.prerequisites {
            prior = frozen
        } else {
            prior = try await files.prerequisites(for: plan.request.path, document: id)
        }
        try await files.requireCompleted(prior)
        try Task.checkCancellation()
        do {
            try await sendCreation(plan.request)
        } catch let failure as APIError where [400, 409].contains(failure.status) {
            try Task.checkCancellation()
            creationRefused = true
            // A delayed earlier attempt can win the server's document lock.
            // Verify its original receipt by UUID before accepting that file.
            if !plan.earlier.isEmpty, let existing: Document = try? await api.get("/api/docs/\(id)/offline"),
                let winner = plan.earlier.first(where: { $0.path == existing.path })
            {
                try Task.checkCancellation()
                try await sendCreation(winner)
                return
            }
            let first = plan.earlier.first ?? plan.request
            guard let next = try await files.alternative(for: id, from: first.path), next.path != plan.request.path
            else { throw failure }
            try Task.checkCancellation()
            let original = plan
            plan.earlier.append(plan.request)
            plan.request = next
            plan.prerequisites = []
            // Never change a previously sent request or forget the CRDT tail.
            try await files.redirect(id, from: original, to: plan)
            try Task.checkCancellation()
            creation = plan
            try await sendCreation(plan.request)
        }
    }

    private func refresh() async throws {
        try await createIfNeeded()
        try Task.checkCancellation()
        let endpoint = "/api/docs/\(id)"
        var fresh: Document = try await api.get(replica == nil ? endpoint : endpoint + "/offline")
        try Task.checkCancellation()
        guard fresh.id == id else { throw SyncFailure("Unexpected document identity.") }
        let changedEpoch = replica != nil && (document?.collaborationEpoch ?? "") != (fresh.collaborationEpoch ?? "")
        if changedEpoch {
            if pending {
                let reason = "The server recovered a different version. Export your local draft before replacing it."
                reject(reason)
                throw SyncFailure(reason)
            }
            // Keep input locked through the second request. An edit here would
            // belong to the old epoch and must never be applied to the new one.
            denied = true
            fresh = try await api.get(endpoint)
            try Task.checkCancellation()
            guard fresh.id == id else { throw SyncFailure("Unexpected document identity.") }
        }
        if replica == nil || changedEpoch {
            let (next, state, value) = try await Self.bootstrap(fresh)
            try Task.checkCancellation()
            replica = next
            persist(.save(fresh, state, creation: nil))
            offlineChange = UUID()
            replaceText(value)
        } else {
            persist(.metadata(fresh, created: true))
        }
        if document?.offlineMedia != fresh.offlineMedia {
            offlineChange = UUID()
            persist(.invalidateOffline)
        }
        document = fresh.metadata
        creation = nil
        creationRefused = false
        denied = false
        error = nil
        projection =
            fresh.diskConflict == true ? "3" : fresh.diskPending == true ? "1" : fresh.diskSaving == true ? "2" : "0"
    }

    private func reject(_ reason: String) {
        rejection = reason
        error = reason
        persist(.reject(reason))
        socket?.cancel()
    }

    private func disconnect() {
        for barrier in barriers { barrier.finish() }
        barriers.removeAll()
        output?.finish()
        output = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        synced = false
        sentDiff = false
        checkpoint = SyncCheckpoint()
        cursorTask?.cancel()
        cursorTask = nil
        peers = SyncPresence()
        people = []
    }

    private func connect(replay: Bool) async throws {
        try Task.checkCancellation()
        guard let replica else { throw SyncFailure("Unable to open the document.") }
        var path = URLComponents()
        path.path = "/ws/\(id)"
        path.queryItems = [
            URLQueryItem(name: "client", value: "plain-text-v2"),
            URLQueryItem(name: "epoch", value: document?.collaborationEpoch ?? ""),
        ]
        guard let address = path.string else { throw URLError(.badURL) }
        let connection = try api.socket(address)
        connection.maximumMessageSize = 16 * 1024 * 1024
        socket = connection
        let (frames, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(256))
        output = continuation
        connection.resume()
        let writer = Task {
            do {
                for await frame in frames { try await connection.send(.data(frame)) }
            } catch { connection.cancel() }
        }
        lastMessage = .now
        let deadline = ContinuousClock.now + .seconds(35)
        let heartbeat = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                guard socket === connection else { return }
                if lastMessage.duration(to: .now) > .seconds(35) || (replay && ContinuousClock.now >= deadline) {
                    connection.cancel()
                    return
                }
                if !replay { publishPresence() }
            }
        }
        defer {
            continuation.finish()
            writer.cancel()
            heartbeat.cancel()
            connection.cancel()
        }
        send(SyncWire.frame([0, 0], try replica.vector()))
        while true {
            let message = try await connection.receive()
            try Task.checkCancellation()
            guard socket === connection else { throw URLError(.cancelled) }
            lastMessage = .now
            guard case .data(let data) = message else { continue }
            try receive(data, replica: replica, replay: replay)
            if replay && synced && !pending { return }
        }
    }

    private func send(_ data: Data) {
        // A slow network must never grow a second, unbounded outbox. Reconnect
        // and compute a fresh diff if the bounded transport queue fills.
        guard case .enqueued = output?.yield(data) else {
            socket?.cancel()
            return
        }
    }

    private func requestReceipt() {
        if synced, sentDiff, canSendChanges, let request = checkpoint.request(for: dirty) { send(request) }
    }

    // The server closes oversized frames before it can send a rejection.
    // A reconnect diff includes CRDT history and can exceed the wire limit
    // even when every individual edit and the visible source fit.
    private func sendUpdate(_ update: Data, kind: UInt8) {
        guard let frame = SyncWire.update(update, kind: kind, pending: pending) else {
            reject("These changes are too large to sync. Download your draft before discarding it.")
            return
        }
        send(frame)
        sentDiff = true
        requestReceipt()
    }

    func reply(to vector: Data) throws {
        guard canSendChanges, let replica else { return }
        sendUpdate(try replica.diff(vector), kind: 1)
    }

    private func receive(_ bytes: Data, replica: Replica, replay: Bool) throws {
        var wire = SyncWire(bytes)
        switch try wire.number() {
        case 0:
            let kind = try wire.number()
            let body = try wire.blob()
            switch kind {
            case 0:
                try reply(to: body)
            case 1, 2:
                let edits = try replica.apply(body)
                if body != Data([0, 0]) { persist(.append(body, revision: nil, changed: !edits.isEmpty)) }
                render(edits, notifyEditor: true)
                if kind == 1 {
                    if synced, !barriers.isEmpty {
                        let barrier = barriers.removeFirst()
                        barrier.yield(())
                        barrier.finish()
                        return
                    }
                    synced = true
                    requestReceipt()
                    if !replay { publishPresence() }
                }
            default: throw SyncFailure("Unknown collaboration message.")
            }
        case 1:
            try peers.apply(wire.blob())
            let next = peers.people(in: replica)
            if people != next { people = next }
        case 119:
            offlineChange = UUID()
            persist(.invalidateOffline)
        case 120: throw SyncFailure(try wire.string())
        case 121:
            projection = try wire.string()
            if projection == "3" {
                if var document {
                    document.diskConflict = true
                    document.edit = false
                    self.document = document
                    persist(.metadata(document, created: false))
                }
                throw SyncFailure("The desktop file needs owner recovery.")
            }
        case 123:
            if let bytes = Int(try wire.string()), bytes >= 0, document?.usage != bytes {
                document?.usage = bytes
                if let document { persist(.metadata(document, created: false)) }
            }
        case 125:
            let reason = try wire.string()
            if pending { reject(reason) }
            throw SyncFailure(reason)
        case 127:
            if let saved = checkpoint.accept(try wire.string()) {
                persist(.acknowledge(saved))
                if dirty == saved { dirty = nil }
                requestReceipt()
            }
        default: break  // Usage and queued checkpoints never confirm a disk save.
        }
    }
}

#if os(iOS)
    // SQLite commits outlive their editor. Ask iOS for time only if the app is
    // leaving the foreground with writes outstanding, and release it on drain.
    @MainActor
    private final class JournalBackgroundTime: NSObject {
        static let shared = JournalBackgroundTime()
        private var outstanding = 0
        private var task = UIBackgroundTaskIdentifier.invalid

        private override init() {
            super.init()
            NotificationCenter.default.addObserver(
                self, selector: #selector(enteredBackground(_:)),
                name: UIApplication.didEnterBackgroundNotification, object: nil)
        }

        func beginWrite() {
            outstanding += 1
            if UIApplication.shared.applicationState == .background { protect() }
        }

        func endWrite() {
            outstanding -= 1
            if outstanding == 0 { finish() }
        }

        @objc private func enteredBackground(_ notification: Notification) { protect() }

        private func protect() {
            guard outstanding > 0, task == .invalid else { return }
            task = UIApplication.shared.beginBackgroundTask(withName: "Finish document journal") { [weak self] in
                Task { @MainActor in self?.finish() }
            }
        }

        private func finish() {
            guard task != .invalid else { return }
            UIApplication.shared.endBackgroundTask(task)
            task = .invalid
        }
    }
#endif
