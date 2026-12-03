import Foundation
import WidgetKit

extension WidgetSnapshot {
    private static let rowLimit = 12

    // Scan once without sorting the entire library a second time.
    static func recent(workspace: UUID, entries: [Entry]) async -> WidgetSnapshot {
        var newest = [Entry]()
        for entry in entries where !entry.folder && entry.id != nil {
            if Task.isCancelled { break }
            if newest.count == rowLimit, let last = newest.last, !Entry.byDate(entry, last) { continue }
            let index = newest.firstIndex { Entry.byDate(entry, $0) } ?? newest.endIndex
            newest.insert(entry, at: index)
            if newest.count > rowLimit { newest.removeLast() }
        }
        return WidgetSnapshot(
            workspace: workspace,
            documents: newest.compactMap { entry in
                guard let id = entry.id else { return nil }
                return WidgetDocument(
                    id: id, title: entry.displayName, path: entry.path,
                    modified: entry.modified, shared: entry.shared)
            })
    }

    // A late tap from a previous timeline must never switch accounts. A row
    // can legitimately have moved out of the newest twelve since rendering.
    static func destination(_ url: URL, in space: Workspace) -> String? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
            parts.scheme == "locdoc", parts.host == "document",
            parts.user == nil, parts.password == nil, parts.port == nil,
            parts.query == nil, parts.fragment == nil
        else { return nil }
        let path = parts.path.components(separatedBy: "/")
        guard path.count == 3, path[0].isEmpty, UUID(uuidString: path[1]) == space.id,
            UUID(uuidString: path[2]) != nil, space.single == nil || space.single == path[2]
        else { return nil }
        return path[2]
    }

    // Account switches synchronously replace the old list before the next
    // browser starts. A cold launch preserves the matching snapshot offline.
    @MainActor static func activate(_ workspace: UUID?, at file: URL?) throws {
        guard let file else { return }
        if let workspace {
            if read(from: file)?.workspace != workspace {
                try publish(WidgetSnapshot(workspace: workspace, documents: []), to: file)
            }
        } else {
            try publish(nil, to: file)
        }
    }

    @MainActor static func publish(_ next: WidgetSnapshot?, to file: URL) throws {
        if try replace(next, at: file) { WidgetCenter.shared.reloadTimelines(ofKind: kind) }
    }

    static func replace(_ next: WidgetSnapshot?, at file: URL) throws -> Bool {
        if let next {
            if let bytes = try? Data(contentsOf: file),
                (try? JSONDecoder().decode(Self.self, from: bytes)) == next
            {
                return false
            }
            var options: Data.WritingOptions = .atomic
            #if os(iOS)
                options.insert(.completeFileProtectionUntilFirstUserAuthentication)
            #endif
            try JSONEncoder().encode(next).write(to: file, options: options)
        } else {
            guard FileManager.default.fileExists(atPath: file.path) else { return false }
            try FileManager.default.removeItem(at: file)
        }
        return true
    }
}
