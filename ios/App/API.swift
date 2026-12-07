import Foundation

struct APIError: LocalizedError {
    let status: Int
    let message: String
    var errorDescription: String? { message }
}

struct Address: Hashable {
    static let workspace = "https://locdoc.sixbox.dedyn.io"

    static func shared(_ url: URL) -> Address? {
        guard let address = try? Address(url.absoluteString),
            address.origin.absoluteString == workspace, address.token != nil
        else { return nil }
        return address
    }

    let origin: URL
    let token: String?
    let selection: String?

    init(_ input: String) throws {
        let invalid = APIError(status: 0, message: "Enter the server address or a Locdoc share link.")
        guard var parts = URLComponents(string: input.trimmingCharacters(in: .whitespacesAndNewlines)),
            let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
            parts.scheme == "https" || (parts.scheme == "http" && ["localhost", "127.0.0.1", "[::1]"].contains(host))
        else { throw invalid }
        let path = parts.path.split(separator: "/")
        if path.isEmpty {
            token = nil
        } else {
            guard path.count == 2, path[0] == "s", path[1].count == 64,
                path[1].allSatisfy(\.isHexDigit)
            else { throw invalid }
            token = String(path[1])
        }
        selection = parts.queryItems?.first { $0.name == "doc" }?.value.flatMap {
            UUID(uuidString: $0) == nil ? nil : $0
        }
        parts.path = ""
        parts.query = nil
        parts.fragment = nil
        guard let url = parts.url else { throw invalid }
        origin = url
    }
}

private final class DirectRequests: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

// Owner requests on every device share the server's 600/minute allowance.
// Let a few small downloads finish immediately, then spread automatic reads
// across time. Never delay opening, editing or explicitly requested actions.
struct DownloadSchedule {
    private var next: ContinuousClock.Instant?
    private var pausedUntil: ContinuousClock.Instant?

    mutating func reserve(at now: ContinuousClock.Instant) throws -> ContinuousClock.Instant? {
        if let pausedUntil, now < pausedUntil {
            throw APIError(status: 429, message: "Offline downloads will resume after the server’s rate limit resets.")
        }
        let earliest = now - .milliseconds(1400)
        let slot = max(next ?? earliest, earliest)
        if slot > now { return slot }
        next = slot + .milliseconds(350)
        return nil
    }

    mutating func pause(at now: ContinuousClock.Instant, retryAfter: String?) {
        let seconds = min(86400, max(1, Int(retryAfter ?? "") ?? 61))
        pausedUntil = max(pausedUntil ?? now, now + .seconds(seconds))
    }
}

private actor DownloadBudget {
    static let shared = DownloadBudget()
    private var schedules: [URL: DownloadSchedule] = [:]

    func wait(_ origin: URL) async throws {
        while true {
            try Task.checkCancellation()
            guard let deadline = try schedules[origin, default: DownloadSchedule()].reserve(at: .now) else { return }
            try await ContinuousClock().sleep(until: deadline)
        }
    }

    func pause(_ origin: URL, retryAfter: String?) {
        schedules[origin, default: DownloadSchedule()].pause(at: .now, retryAfter: retryAfter)
    }
}

struct API: Codable, Sendable {
    // Child comment reads and media transfers inherit this flag. Count each
    // actual HTTP request so a document with many assets cannot bypass pacing.
    @TaskLocal static var preparingOffline = false

    let origin: URL
    let token: String?
    var guest = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    private var ownerCookie: String?
    private var bearer: String?

    init(origin: URL, token: String?) {
        self.origin = origin
        self.token = token
    }

    private static let transport: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        return URLSession(configuration: config, delegate: DirectRequests(), delegateQueue: nil)
    }()

    static func isFontPath(_ path: String) -> Bool {
        path.hasPrefix("/fonts/")
            && path.range(of: #"\A/fonts/[a-f0-9]{64}\.woff2\z"#, options: .regularExpression) != nil
    }

    func request(_ path: String, socket: Bool = false) throws -> URLRequest {
        let font = !socket && Self.isFontPath(path)
        guard font || path.hasPrefix(socket ? "/ws/" : "/api/"),
            var url = URLComponents(string: origin.absoluteString + path),
            url.host == origin.host, url.port == origin.port
        else { throw URLError(.badURL) }
        // Public, immutable font assets need no workspace credentials.
        if font, let target = url.url { return URLRequest(url: target) }
        if let token, !path.hasPrefix("/api/open/") {
            url.queryItems = (url.queryItems ?? []) + [URLQueryItem(name: "token", value: token)]
        }
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        if socket { url.scheme = origin.scheme == "https" ? "wss" : "ws" }
        guard let target = url.url else { throw URLError(.badURL) }
        var request = URLRequest(url: target)
        var cookie = "locdoc_guest=\(guest)"
        if let ownerCookie { cookie += "; __Host-locdoc_owner=\(ownerCookie)" }
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        return request
    }

    func socket(_ path: String) throws -> URLSessionWebSocketTask {
        Self.transport.webSocketTask(with: try request(path, socket: true))
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if Self.preparingOffline { try await DownloadBudget.shared.wait(origin) }
        let (data, raw) = try await Self.transport.data(for: request)
        guard let response = raw as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if response.statusCode == 429 {
            await DownloadBudget.shared.pause(origin, retryAfter: response.value(forHTTPHeaderField: "Retry-After"))
        }
        guard (200...299).contains(response.statusCode) || response.statusCode == 304 else {
            struct Failure: Decodable { let error: String }
            let reason = try? JSONDecoder().decode(Failure.self, from: data)
            throw APIError(
                status: response.statusCode,
                message: reason?.error ?? HTTPURLResponse.localizedString(forStatusCode: response.statusCode))
        }
        return (data, response)
    }

    func login(key: String) async throws -> API {
        var request = try request("/api/login")
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["key": key])
        let (data, response) = try await send(request)
        return try authenticated(data: data, response: response)
    }

    func authenticated(data: Data, response: HTTPURLResponse) throws -> API {
        struct Login: Decodable { let session: String? }
        var result = self
        result.bearer = try JSONDecoder().decode(Login.self, from: data).session
        let header = response.value(forHTTPHeaderField: "Set-Cookie") ?? ""
        result.ownerCookie =
            HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": header], for: origin)
            .first { $0.name == "__Host-locdoc_owner" && !$0.value.isEmpty }?.value
        guard result.ownerCookie != nil || result.bearer != nil else { throw URLError(.userAuthenticationRequired) }
        return result
    }

    func data(
        _ path: String, method: String = "GET", body: Data? = nil,
        contentType: String = "application/json"
    ) async throws -> Data {
        var request = try request(path)
        request.httpMethod = method
        request.httpBody = body
        if body != nil { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        return try await send(request).0
    }

    func csv(_ path: String) async throws -> Data {
        let (data, response) = try await send(request(path))
        guard response.mimeType?.lowercased() == "text/csv" else { throw URLError(.cannotDecodeContentData) }
        return data
    }

    func comments(_ document: String, pending: UUID?) async throws -> Data {
        var request = try request("/api/docs/\(document)/comments")
        request.setValue(pending?.uuidString, forHTTPHeaderField: "X-Locdoc-Pending-Comment")
        return try await send(request).0
    }

    func get<T: Decodable>(_ path: String) async throws -> T {
        try JSONDecoder().decode(T.self, from: await data(path))
    }

    func tree(tag: String?, entries: [Entry] = []) async throws -> (entries: [Entry], tag: String?)? {
        var request = try request("/api/tree")
        request.setValue(tag, forHTTPHeaderField: "If-None-Match")
        if tag != nil { request.setValue("splice", forHTTPHeaderField: "A-IM") }
        let (data, response) = try await send(request)
        guard response.statusCode != 304 else { return nil }
        if response.statusCode == 226 {
            guard let tag else { throw URLError(.badServerResponse) }
            guard response.value(forHTTPHeaderField: "IM") == "splice",
                response.value(forHTTPHeaderField: "Delta-Base") == tag,
                let next = try? TreeDelta.apply(data, to: entries)
            else {
                return try await tree(tag: nil)
            }
            return (next, response.value(forHTTPHeaderField: "ETag"))
        }
        struct Tree: Decodable { let entries: [Entry] }
        return (try JSONDecoder().decode(Tree.self, from: data).entries, response.value(forHTTPHeaderField: "ETag"))
    }
}

// Every offset refers to the original listing. Build the result in one pass
// and keep the old listing intact until every range has been checked.
struct TreeDelta: Decodable {
    private struct Edit: Decodable {
        let start, removed: Int
        let inserted: [Entry]

        init(from decoder: Decoder) throws {
            var row = try decoder.unkeyedContainer()
            start = try row.decode(Int.self)
            removed = try row.decode(Int.self)
            inserted = try row.decode([Entry].self)
            guard row.isAtEnd else { throw URLError(.cannotParseResponse) }
        }
    }
    private let edits: [Edit]

    static func apply(_ data: Data, to original: [Entry]) throws -> [Entry] {
        let delta = try JSONDecoder().decode(Self.self, from: data)
        var result = [Entry]()
        result.reserveCapacity(original.count)
        var cursor = 0
        for edit in delta.edits {
            guard edit.start >= cursor, edit.start <= original.count,
                edit.removed >= 0, edit.removed <= original.count - edit.start
            else {
                throw URLError(.cannotParseResponse)
            }
            result.append(contentsOf: original[cursor..<edit.start])
            result.append(contentsOf: edit.inserted)
            cursor = edit.start + edit.removed
        }
        result.append(contentsOf: original[cursor...])
        return result
    }
}
