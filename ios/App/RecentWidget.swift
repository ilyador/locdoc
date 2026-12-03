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

// One cache per shelf, bounded by the widget's recent rows. A committed
// edit invalidates just that excerpt, including a read still in flight.
@MainActor
final class WidgetPreviews {
    private struct Excerpt {
        let format: String
        let text: String
    }

    private var watched = Set<String>()
    private var excerpts = [String: Excerpt]()
    private var generation = 0
    private var changed = Set<String>()

    func invalidate(_ id: String) -> Bool {
        guard watched.contains(id) else { return false }
        changed.insert(id)
        return true
    }

    func fill(_ snapshot: WidgetSnapshot, directory: URL) async -> WidgetSnapshot? {
        generation += 1
        let ticket = generation
        var documents = snapshot.documents
        watched = Set(documents.map(\.id))
        excerpts = excerpts.filter { watched.contains($0.key) }
        changed.formIntersection(watched)
        for index in documents.indices {
            let row = documents[index]
            let format = (row.path as NSString).pathExtension.lowercased()
            // A write during extraction stays dirty for the next pass.
            // Continuous typing must not starve the other rows.
            if changed.remove(row.id) != nil { excerpts[row.id] = nil }
            if excerpts[row.id]?.format != format {
                guard let source = try? await SyncSession.previewSource(row.id, directory: directory) else { continue }
                let text = await ReadingWords.preview(source, format: format)
                guard generation == ticket, !Task.isCancelled else { return nil }
                excerpts[row.id] = Excerpt(format: format, text: text)
            }
            documents[index].preview = excerpts[row.id]?.text
        }
        guard generation == ticket, !Task.isCancelled else { return nil }
        return WidgetSnapshot(workspace: snapshot.workspace, documents: documents)
    }
}
