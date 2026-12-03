import Foundation

// Resolve INCLUDE only against files visible in this workspace. Paths are
// compiler keys, never filesystem paths or URLs. Prefer the ordered journal
// so a freshly edited chapter plays immediately, even without a connection.
enum InkProject {
    static func load(_ source: String, path: String, entries: [Entry], api: API, directory: URL) async throws
        -> [String: String]
    {
        let store = SyncStore(directory: directory)
        var files = [String: String]()
        var size = 0
        func visit(_ path: String, _ source: String) async throws {
            try Task.checkCancellation()
            size += source.utf16.count
            guard files.count < 64, size <= 2_000_000 else {
                throw SyncFailure("This preview supports up to 64 Ink files and 2 MB of source.")
            }
            let (text, includes) = try prepare(source, path: path)
            files[path] = text
            for target in includes where files[target] == nil {
                guard let id = entries.first(where: { $0.kind == "file" && $0.path == target })?.id else {
                    throw SyncFailure(
                        "Cannot preview INCLUDE \(target). Open a workspace or folder link that contains this file.")
                }
                if let local = try await store.load(id) {
                    try await visit(target, local.text)
                } else {
                    let document: Document = try await api.get("/api/docs/" + id)
                    guard document.id == id else { throw SyncFailure("Unexpected document identity.") }
                    try Task.checkCancellation()
                    try await SyncSession.cache(document, directory: directory)
                    let local = try await store.load(id)
                    try await visit(target, local?.text ?? document.content)
                }
            }
        }
        try await visit(path, source)
        return files
    }

    private static let include = try! NSRegularExpression(pattern: #"(?m)^[\t ]*INCLUDE[\t ]+([^\r\n]+?)[\t ]*$"#)

    private static func prepare(_ source: String, path: String) throws -> (String, [String]) {
        // Preserve UTF-16 positions and line numbers for compiler diagnostics.
        // Ink comments are masked only while discovering include directives.
        var units = Array(source.utf16)
        for range in try EditorProjection.parse(source, plain: true).hidden {
            for i in range.location..<NSMaxRange(range) where units[i] != 10 { units[i] = 32 }
        }
        let text = String(decoding: units, as: UTF16.self)
        let range = NSRange(location: 0, length: units.count)
        let visible = EditorInk.maskComments(text)
        var targets = [String]()
        var result = ""
        var start = 0
        for match in include.matches(in: visible, range: range) {
            let name = (visible as NSString).substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
            let target = try resolve(name, from: path)
            targets.append(target)
            result += (text as NSString).substring(with: NSRange(location: start, length: match.range.location - start))
            result += "INCLUDE " + target
            start = NSMaxRange(match.range)
        }
        return (result + (text as NSString).substring(from: start), targets)
    }

    private static func resolve(_ name: String, from path: String) throws -> String {
        let invalid = SyncFailure("INCLUDE must name an Ink file inside this workspace.")
        guard !name.hasPrefix("/"), !name.contains(":"), !name.contains("\\"),
            !name.unicodeScalars.contains(where: { $0.value < 32 })
        else { throw invalid }
        var parts = Array(path.split(separator: "/").dropLast())
        for part in name.split(separator: "/") where part != "." {
            if part == ".." {
                guard parts.popLast() != nil else { throw invalid }
            } else {
                guard !part.hasPrefix(".") else { throw invalid }
                parts.append(part)
            }
        }
        let target = parts.joined(separator: "/")
        guard target.lowercased().hasSuffix(".ink") else { throw invalid }
        return target
    }
}
