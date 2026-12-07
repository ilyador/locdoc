import CryptoKit
import Foundation

extension EditorCache {
    func media(api: API, id: String, path: String, token: String?) async throws -> URL {
        try await MediaDownloads.shared.asset(directory, api, id, path, token, expected: nil).url
    }

    func preloadMedia(api: API, document: Document, changedMedia: @MainActor () -> Void) async throws {
        var changed = false
        var failure: Error?
        for item in document.offlineMedia ?? [] {
            try Task.checkCancellation()
            do {
                let result = try await MediaDownloads.shared.asset(
                    directory, api, document.id, item.path,
                    document.mediaToken, expected: item)
                if result.changed { changed = true }
            } catch let error as APIError where error.status == 429 {
                failure = error
                break
            } catch { failure = failure ?? error }
        }
        if changed { await changedMedia() }
        if let failure { throw failure }
    }

    func upload(api: API, document: Document, data: Data, filename: String) async throws -> String {
        let id = document.id
        try WorkspaceWrites.shared.begin(directory)
        defer { WorkspaceWrites.shared.end(directory) }
        // A picker can return after discard, or its upload can fail into the
        // outbox while discard checks it. Never leave an orphaned upload.
        let key = directory.appendingPathComponent(id)
        try WorkspaceWrites.shared.beginUpload(key)
        defer { WorkspaceWrites.shared.endUpload(key) }
        guard try await SyncStore(directory: directory).contains(id) else {
            throw SyncFailure("Reopen the document before adding an attachment.")
        }
        let suffix = try MediaFile.suffix(data)
        let limit = ["mp4", "webm", "mov"].contains(suffix) ? 20 : 5
        guard data.count <= limit * 1_000_000 else { throw SyncFailure("This attachment exceeds \(limit) MB.") }
        let upload = UUID().uuidString.lowercased()
        // Only owners have a workspace-relative path. An older guest cache
        // can use an online upload response, but cannot predict a local link.
        let depth =
            document.owner
            ? document.path.unicodeScalars.filter { $0 == "/" }.count : document.attachmentDepth
        let knownDepth = depth.flatMap { (0...4096).contains($0) ? $0 : nil }
        let prefix = String(repeating: "../", count: knownDepth ?? 0)
        let reference = "\(prefix).assets/\(id)/\(upload).\(suffix)"
        let item = Upload(document: id, upload: upload, reference: reference, filename: filename)
        do {
            let result = try await item.send(api, data)
            _ = try MediaFile(directory, id, result).write(data, version: nil)
            return result
        } catch let failure as APIError {
            // A locally created document can still be waiting for its server ID.
            guard failure.status == 404,
                try await SyncStore(directory: directory).creating(id)
            else { throw failure }
        } catch is URLError {
            try Task.checkCancellation()
        }
        guard knownDepth != nil else {
            throw SyncFailure("Reconnect to refresh this shared document before adding attachments offline.")
        }
        _ = try MediaFile(directory, id, reference).write(data, version: nil)
        let outbox = directory.appendingPathComponent("uploads")
        try FileManager.default.createDirectory(at: outbox, withIntermediateDirectories: true)
        try JSONEncoder().encode(item).write(to: outbox.appendingPathComponent(upload + ".json"), options: .atomic)
        // The caller can insert the reference only after both bytes and intent
        // are durable and the live socket has stopped sending document changes.
        await SyncSession.uploadQueued(id: id, directory: directory)
        return reference
    }

    private func uploads() throws -> [(URL, Upload)] {
        let outbox = directory.appendingPathComponent("uploads")
        guard FileManager.default.fileExists(atPath: outbox.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: outbox, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .map { ($0, try JSONDecoder().decode(Upload.self, from: Data(contentsOf: $0))) }
    }

    func uploadIDs() async throws -> Set<String> { Set(try uploads().map { $0.1.document }) }

    func queuedReferences(_ id: String) async throws -> [String] {
        try uploads().compactMap { $0.1.document == id ? $0.1.reference : nil }
    }

    func cancelUpload(id: String, reference: String) async throws {
        for (receipt, item) in try uploads() where item.document == id && item.reference == reference {
            // Keep the local media available to undo and manual export.
            try FileManager.default.removeItem(at: receipt)
        }
    }

    func sendUploads(api: API, id: String) async throws {
        for (receipt, item) in try uploads() where item.document == id {
            try Task.checkCancellation()
            guard let file = try MediaFile(directory, id, item.reference).cached(version: nil) else {
                throw SyncFailure("The queued attachment \(item.filename) is missing from this device.")
            }
            let result = try await item.send(api, Data(contentsOf: file))
            try Task.checkCancellation()
            guard result == item.reference else {
                throw SyncFailure(
                    "The document moved or the attachment type changed. Review \(item.filename) before syncing.")
            }
            try FileManager.default.removeItem(at: receipt)
        }
    }
}

// A preview and the offline worker can request the same path concurrently.
// Serialize publication of the bytes and their version. A late transfer
// cannot replace an image after a newer manifest has superseded it.
private actor MediaDownloads {
    static let shared = MediaDownloads()
    typealias Result = (url: URL, changed: Bool)
    private struct Transfer {
        let id: UUID
        let expected: OfflineMedia?
        let task: Task<Result, Error>
    }
    private var transfers: [URL: Transfer] = [:]

    func asset(
        _ directory: URL, _ api: API, _ id: String, _ path: String, _ token: String?,
        expected: OfflineMedia?
    ) async throws -> Result {
        try Task.checkCancellation()
        let file = MediaFile(directory, id, path)
        if let transfer = transfers[file.base] {
            if expected == nil || transfer.expected == expected { return try await transfer.task.value }
            transfer.task.cancel()
            transfers[file.base] = nil
        }
        let csv = path.lowercased().hasSuffix(".csv")
        let cached = try file.cached(version: expected?.version)
        // Recheck the current embed and its grant when reopening a CSV.
        // A versioned offline manifest already identifies the exact file.
        if let cached, !csv || expected != nil { return (cached, false) }
        // Only Locdoc resolves paths. A reference never becomes an arbitrary
        // local path or URL to which credentials could be sent.
        var route = URLComponents()
        route.path = "/api/docs/\(id)/media"
        route.queryItems = [URLQueryItem(name: "path", value: path)]
        if api.token == nil, let token { route.queryItems?.append(URLQueryItem(name: "token", value: token)) }
        guard let address = route.string else { throw URLError(.badURL) }
        let ticket = UUID()
        let task = Task<Result, Error> {
            let path = address.replacingOccurrences(of: "+", with: "%2B")
            let data: Data
            do {
                data = try await (csv ? api.csv(path) : api.data(path))
            } catch let error as URLError
                where [
                    .notConnectedToInternet, .networkConnectionLost, .cannotFindHost,
                    .cannotConnectToHost, .timedOut,
                ].contains(error.code)
            {
                guard csv, let cached else { throw error }
                return (cached, false)
            }
            try Task.checkCancellation()
            if let expected, data.count != expected.bytes { throw URLError(.badServerResponse) }
            if csv, let cached, (try? Data(contentsOf: cached)) == data { return (cached, false) }
            try WorkspaceWrites.shared.begin(directory)
            defer { WorkspaceWrites.shared.end(directory) }
            return (try file.write(data, version: expected?.version, csv: csv), true)
        }
        transfers[file.base] = Transfer(id: ticket, expected: expected, task: task)
        defer { if transfers[file.base]?.id == ticket { transfers[file.base] = nil } }
        return try await task.value
    }
}

private struct Upload: Codable {
    let document, upload, reference, filename: String

    func send(_ api: API, _ data: Data) async throws -> String {
        struct Result: Decodable { let path: String }
        let boundary = UUID().uuidString
        let safe = filename.filter { $0.isLetter || $0.isNumber || ".-_ ".contains($0) }
        let header =
            "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(safe)\"\r\nContent-Type: application/octet-stream\r\n\r\n"
        let payload = Data(header.utf8) + data + Data("\r\n--\(boundary)--\r\n".utf8)
        let response = try await api.data(
            "/api/docs/\(document)/upload/\(upload)", method: "POST",
            body: payload, contentType: "multipart/form-data; boundary=\(boundary)")
        return try JSONDecoder().decode(Result.self, from: response).path
    }
}

private struct MediaFile {
    let base: URL
    private struct Record: Codable {
        let suffix: String
        let version: String?
    }

    init(_ directory: URL, _ id: String, _ path: String) {
        let key = SHA256.hash(data: Data((id + "\u{0}" + path).utf8)).map { String(format: "%02x", $0) }.joined()
        base = directory.appendingPathComponent("media").appendingPathComponent(key)
    }

    func cached(version: String?) throws -> URL? {
        let info = base.appendingPathExtension("json")
        guard FileManager.default.fileExists(atPath: info.path) else { return nil }
        let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: info))
        guard version == nil || version == record.version else { return nil }
        let file = base.appendingPathExtension(record.suffix)
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    func write(_ data: Data, version: String?, csv: Bool = false) throws -> URL {
        if csv {
            guard data.count <= 5_000_000, !data.contains(0), String(data: data, encoding: .utf8) != nil else {
                throw URLError(.cannotDecodeContentData)
            }
        }
        let record = Record(suffix: try csv ? "csv" : Self.suffix(data), version: version)
        let file = base.appendingPathExtension(record.suffix)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        try JSONEncoder().encode(record).write(to: base.appendingPathExtension("json"), options: .atomic)
        return file
    }

    // Offline uploads must predict the same extension as the server's byte
    // detector. The replay also checks the actual path before releasing edits.
    static func suffix(_ data: Data) throws -> String {
        let head = Data(data.prefix(512))
        func ascii(_ offset: Int, _ count: Int) -> String {
            String(decoding: head.dropFirst(offset).prefix(count), as: UTF8.self)
        }
        if head.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) { return "png" }
        if head.starts(with: [255, 216, 255]) { return "jpg" }
        if ["GIF87a", "GIF89a"].contains(ascii(0, 6)) { return "gif" }
        if ascii(0, 4) == "RIFF", ascii(8, 4) == "WEBP" { return "webp" }
        if ascii(4, 4) == "ftyp" {
            let brands = ascii(8, 56)
            if brands.contains("avif") || brands.contains("avis") { return "avif" }
            if brands.hasPrefix("qt  ") { return "mov" }
            if ["isom", "iso", "mp41", "mp42", "avc1", "M4A ", "M4V ", "dash", "MSNV"].contains(where: brands.hasPrefix)
            {
                return "mp4"
            }
        }
        if head.starts(with: [26, 69, 223, 163]), ascii(0, 512).contains("webm") { return "webm" }
        throw SyncFailure("Choose a PNG, JPEG, GIF, WebP, AVIF, MP4, WebM or MOV file.")
    }
}
