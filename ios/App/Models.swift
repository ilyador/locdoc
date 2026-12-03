import Foundation

struct OfflineMedia: Codable, Sendable, Equatable {
    let path, version: String
    let bytes: Int
}

struct Document: Codable, Sendable {
    var id, path: String
    var owner, edit: Bool
    var permission: String
    var shareUrl: String?
    var content, state: String
    var usage: Int?
    var attachmentDepth: Int?
    var modified: Int64?
    var diskPending, diskSaving, diskConflict: Bool?
    var collaborationEpoch, mediaToken: String?
    var offlineMedia: [OfflineMedia]?
    var offlineMutable: Bool?

    static func empty(id: String, path: String, state: String) -> Document {
        Document(
            id: id, path: path, owner: true, edit: true, permission: "private",
            content: "", state: state, modified: Int64(Date().timeIntervalSince1970), collaborationEpoch: "")
    }
}

// The lightweight reconnect endpoint omits content and state. Full opens
// additionally require a valid binary bootstrap before they become editable.
extension Document {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        path = try values.decode(String.self, forKey: .path)
        owner = try values.decode(Bool.self, forKey: .owner)
        edit = try values.decode(Bool.self, forKey: .edit)
        permission = try values.decode(String.self, forKey: .permission)
        shareUrl = try values.decodeIfPresent(String.self, forKey: .shareUrl)
        content = try values.decodeIfPresent(String.self, forKey: .content) ?? ""
        state = try values.decodeIfPresent(String.self, forKey: .state) ?? ""
        usage = try values.decodeIfPresent(Int.self, forKey: .usage)
        attachmentDepth = try values.decodeIfPresent(Int.self, forKey: .attachmentDepth)
        modified = try values.decodeIfPresent(Int64.self, forKey: .modified)
        diskPending = try values.decodeIfPresent(Bool.self, forKey: .diskPending)
        diskSaving = try values.decodeIfPresent(Bool.self, forKey: .diskSaving)
        diskConflict = try values.decodeIfPresent(Bool.self, forKey: .diskConflict)
        collaborationEpoch = try values.decodeIfPresent(String.self, forKey: .collaborationEpoch)
        mediaToken = try values.decodeIfPresent(String.self, forKey: .mediaToken)
        offlineMutable = try values.decodeIfPresent(Bool.self, forKey: .offlineMutable)
        offlineMedia = try values.decodeIfPresent([OfflineMedia].self, forKey: .offlineMedia)
    }

    var metadata: Document {
        var copy = self
        copy.content = ""
        copy.state = ""
        return copy
    }
}

func hasDocumentExtension(_ path: String) -> Bool {
    ["md", "fountain", "ink", "txt"].contains((path as NSString).pathExtension.lowercased())
}

func parentFolder(_ path: String) -> String {
    // A filename can begin with a combining mark, making the separator
    // and that mark one Swift Character. Split at the slash scalar itself.
    guard let slash = path.unicodeScalars.lastIndex(of: "/") else { return "" }
    return String(path.unicodeScalars[..<slash])
}

struct Entry: Codable, Hashable {
    var path, kind: String
    var id: String?
    var shared: Bool
    var modified: Int64?
    var title: String?
    var url, workspacePathHash: String?
    var offlineVersion: String?
    var identity: String?
    var folder: Bool { kind == "folder" }
    var parent: String { parentFolder(path) }
    var filename: String { (path as NSString).lastPathComponent }
    var label: String { title ?? filename }
    var displayName: String { title ?? (folder ? filename : (filename as NSString).deletingPathExtension) }

    static func byDate(_ lhs: Entry, _ rhs: Entry) -> Bool {
        let a = lhs.modified ?? 0
        let b = rhs.modified ?? 0
        return a == b ? lhs.path < rhs.path : a > b
    }

    init(_ document: Document) {
        path = document.path
        kind = "file"
        id = document.id
        shared = document.permission != "private"
        modified = document.modified
    }
}

struct Configuration: Decodable {
    struct Folder: Decodable { let name: String }
    let owner: Bool
    let ownerName: String?
    let root: String?
    let offlineScope: String
    let folder: Folder?
    let entries: [Entry]?
    let document: Document?
}
