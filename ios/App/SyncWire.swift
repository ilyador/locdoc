import Foundation

struct SyncFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// Locdoc uses lib0 unsigned varints and length-prefixed bytes on the Yjs v1 socket.
struct SyncWire {
    private static let malformed = SyncFailure("The collaboration server sent an invalid frame.")
    private var bytes: Data
    init(_ bytes: Data) { self.bytes = bytes }

    mutating func number() throws -> UInt64 {
        var result: UInt64 = 0
        for shift in stride(from: 0, through: 63, by: 7) {
            guard let byte = bytes.popFirst(), shift != 63 || byte < 2 else { throw Self.malformed }
            result |= UInt64(byte & 127) << shift
            if byte < 128 { return result }
        }
        throw Self.malformed
    }

    mutating func blob() throws -> Data {
        let count = try number()
        guard count <= bytes.count else { throw Self.malformed }
        let value = Data(bytes.prefix(Int(count)))
        bytes.removeFirst(Int(count))
        return value
    }

    mutating func string() throws -> String {
        guard let value = String(data: try blob(), encoding: .utf8) else { throw Self.malformed }
        return value
    }

    static func encode(_ number: UInt64) -> Data {
        var value = number
        var bytes = Data()
        while value >= 128 {
            bytes.append(UInt8(value & 127) | 128)
            value >>= 7
        }
        bytes.append(UInt8(value))
        return bytes
    }

    static func frame(_ prefix: [UInt8], _ body: Data) -> Data {
        Data(prefix) + encode(UInt64(body.count)) + body
    }

    static func update(_ body: Data, kind: UInt8, pending: Bool) -> Data? {
        if 2 + encode(UInt64(body.count)).count + body.count <= 6_000_000 {
            return frame([0, kind], body)
        }
        // A clean replica has no unacknowledged operations. Its delete set
        // alone can exceed the limit even after a fresh bootstrap. Complete
        // the handshake with an empty update and still pull the server diff.
        return kind == 1 && !pending ? frame([0, 1], Data([0, 0])) : nil
    }

    static func presence(client: UInt64, clock: UInt64, name: String, anchor: Data?, head: Data?) throws -> Data {
        let name = String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(60))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let colors = ["#487495", "#b46538", "#526db0", "#a04c73", "#80752c"]
        let color = colors[Int(name.utf16.first ?? 0) % colors.count]
        var state: [String: Any] = [:]
        if !name.isEmpty {
            state["user"] = ["name": name, "color": color, "colorLight": color + "24"]
        }
        if let anchor, let head {
            state["cursor"] = [
                "anchor": try JSONSerialization.jsonObject(with: anchor),
                "head": try JSONSerialization.jsonObject(with: head),
            ]
        }
        let json = try JSONSerialization.data(withJSONObject: state)
        return frame([1], encode(1) + encode(client) + encode(clock) + frame([], json))
    }
}

struct SyncPerson: Identifiable, Equatable {
    let id: UInt64
    let name: String
    let color: String
    let selection: NSRange?
}

struct SyncPresence {
    private struct Peer {
        let name: String
        let color: String
        let anchor: Data?
        let head: Data?
    }
    private var peers = [UInt64: Peer]()

    // Server assigns a fresh wire ID per connection and publishes changes in order.
    // Resolve the relative positions again after every edit, including local edits.
    mutating func apply(_ bytes: Data) throws {
        var wire = SyncWire(bytes)
        for _ in 0..<(try wire.number()) {
            let id = try wire.number()
            _ = try wire.number()
            let json = try wire.blob()
            guard
                let object = try JSONSerialization.jsonObject(with: json, options: .fragmentsAllowed) as? [String: Any],
                let user = object["user"] as? [String: Any], let name = user["name"] as? String
            else {
                peers.removeValue(forKey: id)
                continue
            }
            let cursor = object["cursor"] as? [String: Any]
            func position(_ key: String) throws -> Data? {
                guard let value = cursor?[key] as? [String: Any] else { return nil }
                return try JSONSerialization.data(withJSONObject: value)
            }
            peers[id] = try Peer(
                name: name, color: user["color"] as? String ?? "#487495",
                anchor: position("anchor"), head: position("head"))
        }
    }

    func people(in replica: Replica) -> [SyncPerson] {
        peers.map { id, peer in
            var selection: NSRange?
            if let start = peer.anchor.flatMap(replica.resolve), let end = peer.head.flatMap(replica.resolve) {
                selection = NSRange(location: min(start, end), length: abs(end - start))
            }
            return SyncPerson(id: id, name: peer.name, color: peer.color, selection: selection)
        }.sorted { $0.id < $1.id }
    }
}

// A receipt covers exactly the local revision that preceded it on this socket.
// A disconnect drops the checkpoint, leaving the revision queued for the next handshake.
struct SyncCheckpoint {
    private var outstanding: (id: String, revision: String)?

    mutating func request(for revision: String?) -> Data? {
        guard let revision, outstanding == nil else { return nil }
        let id = UUID().uuidString
        outstanding = (id, revision)
        return SyncWire.frame([124], Data(id.utf8))
    }

    mutating func accept(_ id: String) -> String? {
        guard let current = outstanding, current.id == id else { return nil }
        outstanding = nil
        return current.revision
    }
}
