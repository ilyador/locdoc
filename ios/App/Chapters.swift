import CReplica
import SwiftUI

struct Chapter: Identifiable, Decodable, Equatable, Sendable {
    let offset: Int
    let level: Int
    let title: String
    var depth = 0
    var id: Int { offset }

    private enum CodingKeys: CodingKey { case offset, level, title }

    // Parse on the cooperative executor. Only expanded documents need this
    // work. Keep offsets in source coordinates for the editor's reading anchor.
    static func read(_ source: String, format: String) async throws -> [Chapter] {
        try Task.checkCancellation()
        let projection = try EditorProjection.parse(source, plain: format == "ink")
        var text = projection.display(source)
        var headings = [Chapter]()
        switch format {
        case "md":
            let bytes = try text.withUTF8 { try Replica.data(ld_headings($0.baseAddress, $0.count)) }
            headings = try JSONDecoder().decode([Chapter].self, from: bytes)
        case "fountain":
            headings = screenplay(text)
        case "ink":
            let lines = text as NSString
            EditorInk.declarations(in: text) { name, knot, marker in
                let start = lines.lineRange(for: NSRange(location: marker, length: 0)).location
                headings.append(Chapter(offset: start, level: knot ? 1 : 2, title: name))
            }
        default:
            return []
        }
        var ancestors = [Int]()
        return headings.compactMap { heading in
            let title = heading.title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !title.isEmpty else { return nil }
            while let level = ancestors.last, level >= heading.level { ancestors.removeLast() }
            let depth = ancestors.count
            ancestors.append(heading.level)
            let offset = projection.source(heading.offset, trailing: true)
            return Chapter(offset: offset, level: heading.level, title: title, depth: depth)
        }
    }

    private static let notes = try! NSRegularExpression(pattern: #"\[\[[\s\S]*?\]\]|/\*[\s\S]*?(?:\*/|$)"#)

    private static func screenplay(_ source: String) -> [Chapter] {
        let visible = source.contains("[[") || source.contains("/*") ? notes.maskingText(in: source) : source
        let lines = visible.components(separatedBy: "\n")
        var script = EditorFountain()
        var headings = [Chapter]()
        var section = 0
        var offset = 0
        for index in lines.indices {
            let line = lines[index]
            defer { offset += line.utf16.count + 1 }
            let next = index + 1 < lines.count && !lines[index + 1].trimmingCharacters(in: .whitespaces).isEmpty
            let role = script.read(line, followedByText: next)
            guard role == .section || role == .scene else { continue }
            let raw = (line as NSString).substring(from: script.prefixLength)
            let name = EditorFountain.inline.stringByReplacingMatches(
                in: raw, range: NSRange(location: 0, length: raw.utf16.count), withTemplate: "$2")
            if role == .section {
                section = line.drop(while: \.isWhitespace).prefix(while: { $0 == "#" }).count
                headings.append(Chapter(offset: offset, level: section, title: name))
            } else {
                let title = EditorFountain.sceneNumber.stringByReplacingMatches(
                    in: name, range: NSRange(location: 0, length: name.utf16.count), withTemplate: "$1")
                headings.append(Chapter(offset: offset, level: section + 1, title: title))
            }
        }
        return headings
    }

    func matches(_ other: Chapter) -> Bool { title == other.title && level == other.level }
}

struct ChapterJump: Identifiable {
    let id = UUID()
    let document: String
    private let chapter: Chapter
    private let occurrence: Int
    private let count: Int

    init?(document: String, chapter: Chapter, in chapters: [Chapter]) {
        let matches = chapters.filter(chapter.matches)
        guard let occurrence = matches.firstIndex(of: chapter) else { return nil }
        self.document = document
        self.chapter = chapter
        self.occurrence = occurrence
        self.count = matches.count
    }

    // Opening may merge newer edits. Follow the same occurrence, and refuse
    // to guess when another copy of the heading appeared or disappeared.
    func resolve(in chapters: [Chapter]) -> Int? {
        let matches = chapters.filter(chapter.matches)
        return matches.count == count ? matches[occurrence].offset : nil
    }
}

extension Entry {
    var chapterFormat: String? {
        guard !folder, id != nil else { return nil }
        let format = suffix.dropFirst().lowercased()
        return format == "txt" ? nil : format
    }
}

struct ChapterRows: View {
    let document: String
    let format: String
    let shelf: Shelf
    let active: Bool
    let choose: (ChapterJump) -> Void
    @State private var result: Result<[Chapter], Error>?
    @State private var change = 0

    private struct Request: Equatable {
        let change: Int
        let online: Bool
    }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            switch result {
            case nil:
                label("Loading headings…")
            case .failure:
                label("Headings unavailable")
            case .success(let chapters):
                if chapters.isEmpty { label("No headings") }
                ForEach(chapters) { chapter in
                    Button {
                        if let jump = ChapterJump(document: document, chapter: chapter, in: chapters) { choose(jump) }
                    } label: {
                        label(chapter.title)
                            .padding(.leading, CGFloat(min(4, chapter.depth)) * 10)
                            .contentShape(Rectangle())
                    }
                }
            }
        }
        .font(LD.font(13)).foregroundStyle(LD.muted)
        .padding(.leading, 12)
        .overlay(alignment: .leading) { LD.line.frame(width: 1) }
        .onReceive(NotificationCenter.default.publisher(for: .documentTextChanged).receive(on: DispatchQueue.main)) {
            guard active, let url = $0.object as? URL,
                url == shelf.space.directory.appendingPathComponent(document)
            else { return }
            change += 1
        }
        .task(id: active ? Request(change: change, online: shelf.serverStatus == .ready) : nil) {
            guard active else { return }
            do {
                if result != nil { try await Task.sleep(for: .milliseconds(150)) }
                let source: String
                if let cached = try await SyncSession.previewSource(document, directory: shelf.space.directory) {
                    source = cached
                } else {
                    let fresh: Document = try await shelf.space.api.get("/api/docs/" + document)
                    guard fresh.id == document else { throw URLError(.cannotParseResponse) }
                    source = fresh.content
                }
                let chapters = try await Chapter.read(source, format: format)
                try Task.checkCancellation()
                result = .success(chapters)
            } catch {
                if !Task.isCancelled { result = .failure(error) }
            }
        }
    }

    private func label(_ text: String) -> some View {
        Text(verbatim: text).lineLimit(1).frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
    }
}
