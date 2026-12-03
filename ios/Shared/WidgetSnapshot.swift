import Foundation

// Only display fields and short reading excerpts cross into the App Group. The workspace UUID
// identifies a local account. Neither the server URL nor a share token is needed.
struct WidgetSnapshot: Codable, Equatable, Sendable {
    static let kind = "LocdocRecent"
    let workspace: UUID
    let documents: [WidgetDocument]

    static var file: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.simplicitybinary.locdoc")?
            .appending(path: "recent-documents.json")
    }

    static func read() -> WidgetSnapshot? { file.flatMap(read(from:)) }

    static func read(from file: URL) -> WidgetSnapshot? {
        try? JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
    }
}

struct WidgetDocument: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let title: String
    let path: String
    let modified: Int64?
    let shared: Bool
    var preview: String?

    func url(workspace: UUID) -> URL {
        URL(string: "locdoc://document")!.appending(path: workspace.uuidString).appending(component: id)
    }
}
