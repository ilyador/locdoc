import CReplica
import Foundation

struct TextEdit: Equatable, Sendable {
    let range: NSRange
    let text: String
}

/// Confine each replica to one executor. After an integration failure, reopen
/// from the journal before accepting more writes.
final class Replica {
    private let handle: OpaquePointer

    private struct InvalidData: LocalizedError {
        var errorDescription: String? { "Locdoc couldn’t read or apply the document change." }
    }

    init() throws {
        guard let value = ld_new() else { throw InvalidData() }
        handle = value
    }

    deinit { ld_drop(handle) }

    var clientID: UInt64 { ld_client(handle) }

    static func data(_ bytes: LDBytes) throws -> Data {
        guard let ptr = bytes.ptr else { throw InvalidData() }
        defer { ld_free(bytes) }
        return Data(bytes: ptr, count: bytes.len)
    }

    func text() throws -> String {
        let bytes = ld_text(handle)
        guard let ptr = bytes.ptr else { throw InvalidData() }
        defer { ld_free(bytes) }
        return String(decoding: UnsafeBufferPointer(start: ptr, count: bytes.len), as: UTF8.self)
    }

    func snapshot() throws -> Data { try Self.data(ld_snapshot(handle)) }
    func vector() throws -> Data { try Self.data(ld_vector(handle)) }

    func diff(_ vector: Data) throws -> Data {
        try vector.withUnsafeBytes { bytes in
            try Self.data(ld_diff(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count))
        }
    }

    private struct Refused: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private func accepted(_ bytes: LDBytes) throws -> Data {
        if bytes.ptr != nil { return try Self.data(bytes) }
        switch ld_refusal(handle) {
        case 1: throw Refused(message: "This change exceeds the 5 MB document limit. Shorten the text and try again.")
        case 2: throw Refused(message: "This change would exceed the 5 MB document limit. Nothing changed.")
        case 3:
            throw Refused(message: "This change would alter a conversation. Your text and undo history are unchanged.")
        default: throw InvalidData()
        }
    }

    func edit(_ change: TextEdit) throws -> Data {
        guard let start = UInt32(exactly: change.range.location),
            let length = UInt32(exactly: change.range.length)
        else { throw InvalidData() }
        var text = change.text
        return try text.withUTF8 { bytes in
            try accepted(ld_edit(handle, start, length, bytes.baseAddress, bytes.count))
        }
    }

    /// Format disjoint ranges without deleting the shared items between them.
    /// Ordinary typing stays on the direct single-edit path.
    func edit(_ changes: [TextEdit]) throws -> Data {
        if changes.count == 1 { return try edit(changes[0]) }
        let rows = changes.map { [$0.range.location, $0.range.length, $0.text] as [Any] }
        return try JSONSerialization.data(withJSONObject: rows).withUnsafeBytes { bytes in
            try accepted(ld_edit_many(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count))
        }
    }

    /// Supply no callback during cache replay to avoid copying the entire
    /// bootstrap through Swift twice.
    func replay(_ update: Data) throws {
        let ok = update.withUnsafeBytes { bytes in
            ld_apply(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, nil, nil)
        }
        guard ok else { throw InvalidData() }
    }

    /// Ranges refer to the result of all preceding edits, in UTF-16 units.
    private static let collect: LDEmit = { context, start, length, ptr, count in
        let text = String(decoding: UnsafeBufferPointer(start: ptr, count: count), as: UTF8.self)
        let range = NSRange(location: Int(start), length: Int(length))
        context!.assumingMemoryBound(to: [TextEdit].self).pointee.append(TextEdit(range: range, text: text))
    }

    @discardableResult
    func apply(_ update: Data) throws -> [TextEdit] {
        var edits = [TextEdit]()
        let ok = withUnsafeMutablePointer(to: &edits) { output in
            update.withUnsafeBytes { bytes in
                ld_apply(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, output, Self.collect)
            }
        }
        guard ok else { throw InvalidData() }
        return edits
    }

    var canUndo: Bool { ld_can_navigate(handle, false) }
    var canRedo: Bool { ld_can_navigate(handle, true) }
    func stopCapturing() { ld_stop_capture(handle) }

    func navigate(redo: Bool, plain: Bool = false, both: Bool = false) throws -> (Data, [TextEdit]) {
        var edits = [TextEdit]()
        let update = try withUnsafeMutablePointer(to: &edits) { output in
            try accepted(ld_navigate(handle, redo, plain, both, output, Self.collect))
        }
        return (update, edits)
    }

    func position(_ offset: Int, before: Bool = false) throws -> Data {
        guard let index = UInt32(exactly: offset) else { throw InvalidData() }
        return try Self.data(ld_position(handle, index, before))
    }

    // Match EditorProjection.moved. Insertions at either edge stay outside
    // a selection. A caret has one association so it cannot split in two.
    func selection(_ range: NSRange) throws -> (Data, Data) {
        let start = try position(range.location)
        return (start, range.length == 0 ? start : try position(NSMaxRange(range), before: true))
    }

    func resolve(_ position: Data) -> Int? {
        let index = position.withUnsafeBytes { bytes in
            ld_resolve(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
        }
        return index < 0 ? nil : Int(index)
    }
}
