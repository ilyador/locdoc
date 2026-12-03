import CoreText
import CryptoKit
import Foundation

// Keep CSS as a small manifest of local files. Different Unicode subsets
// often share a PostScript name, so never register them by name globally.
struct FontLibrary {
    struct Face: Codable, Hashable {
        let file: URL
        let weights: ClosedRange<Int>

        static func matching(_ faces: [Face], weight: Int) -> [URL] {
            func distance(_ face: Face) -> Int {
                max(0, face.weights.lowerBound - weight, weight - face.weights.upperBound)
            }
            guard let best = faces.map(distance).min() else { return [] }
            // Later CSS faces win for overlapping ranges. Google places
            // the basic Latin subset last.
            var seen = Set<URL>()
            return faces.reversed().compactMap {
                distance($0) == best && seen.insert($0.file).inserted ? $0.file : nil
            }
        }
    }

    typealias Families = [String: [Face]]
    let directory: URL

    init(origin: URL, root: URL = URL.applicationSupportDirectory) {
        let key = SHA256.hash(data: Data(origin.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        directory = root.appendingPathComponent("Fonts/" + key, isDirectory: true)
    }

    private var index: URL { directory.appendingPathComponent("families.json") }

    func cached() async -> Families {
        guard let data = try? Data(contentsOf: index),
            let stored = try? JSONDecoder().decode(Families.self, from: data)
        else { return [:] }
        // iOS can relocate Application Support after an app update.
        return stored.mapValues { faces in
            faces.map { Face(file: directory.appendingPathComponent($0.file.lastPathComponent), weights: $0.weights) }
        }.filter { $0.value.allSatisfy { FileManager.default.fileExists(atPath: $0.file.path) } }
    }

    func refresh(api: API) async throws -> Families {
        struct List: Decodable { let fonts: [String] }
        let list: List = try await api.get("/api/fonts")
        let css = list.fonts.isEmpty ? "" : String(decoding: try await api.data("/api/fonts.css"), as: UTF8.self)
        return try await store(css: css, names: list.fonts) { try await api.data($0) }
    }

    func store(css: String, names: [String], download: @escaping @Sendable (String) async throws -> Data) async throws
        -> Families
    {
        if names.isEmpty {
            if FileManager.default.fileExists(atPath: index.path) { try FileManager.default.removeItem(at: index) }
            return [:]
        }
        let families = try parse(css, names: names)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let files = Set(families.values.joined().map(\.file)).filter {
            !FileManager.default.fileExists(atPath: $0.path)
        }
        // Bound background requests so document opens and saves retain capacity.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (i, file) in files.enumerated() {
                if i >= 3 { try await group.next() }
                group.addTask {
                    let data = try await download("/fonts/" + file.lastPathComponent)
                    guard data.count <= 5 * 1024 * 1024,
                        CTFontManagerCreateFontDescriptorFromData(data as CFData) != nil
                    else {
                        throw SyncFailure("Locdoc received an unreadable font file.")
                    }
                    try data.write(to: file, options: .atomic)
                }
            }
            try await group.waitForAll()
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let encoded = try encoder.encode(families)
        if (try? Data(contentsOf: index)) != encoded { try encoded.write(to: index, options: .atomic) }
        return families
    }

    func parse(_ css: String, names: [String]) throws -> Families {
        let blocks = try NSRegularExpression(pattern: #"@font-face\s*\{([^{}]+)\}"#)
        let src = try NSRegularExpression(pattern: #"url\(\s*['"]?(/fonts/[a-f0-9]{64}\.woff2)['"]?\s*\)"#)
        let text = css as NSString
        var result = Families()
        for block in blocks.matches(in: css, range: NSRange(location: 0, length: text.length)) {
            var fields = [String: String]()
            for rule in text.substring(with: block.range(at: 1)).split(separator: ";") {
                let parts = rule.split(separator: ":", maxSplits: 1)
                if parts.count == 2 {
                    fields[parts[0].trimmingCharacters(in: .whitespacesAndNewlines)] =
                        parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            guard let name = fields["font-family"]?.trimmingCharacters(in: CharacterSet(charactersIn: "'\"")),
                let family = names.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }),
                fields["font-style", default: "normal"] == "normal", let source = fields["src"],
                let match = src.firstMatch(in: source, range: NSRange(location: 0, length: source.utf16.count))
            else { continue }
            let values = fields["font-weight", default: "400"].split(separator: " ").compactMap { Int($0) }
            guard let low = values.first, let high = values.last, (1...1000).contains(low), (low...1000).contains(high)
            else { continue }
            let path = (source as NSString).substring(with: match.range(at: 1))
            let file = directory.appendingPathComponent((path as NSString).lastPathComponent)
            result[family, default: []].append(Face(file: file, weights: low...high))
        }
        guard names.allSatisfy({ result[$0] != nil }) else {
            throw SyncFailure("The installed font list is incomplete. Try again.")
        }
        return result
    }
}

extension FontLibrary.Face {
    // Use the file descriptor throughout. Registering by PostScript name
    // would let the first subset shadow other scripts with the same name.
    static func descriptor(_ file: URL, weight: Int) -> CTFontDescriptor? {
        guard let list = CTFontManagerCreateFontDescriptorsFromURL(file as CFURL) as? [CTFontDescriptor],
            let first = list.first
        else { return nil }
        let font = CTFontCreateWithFontDescriptor(first, 12, nil)
        let axis = NSNumber(value: 0x7767_6874)  // OpenType wght
        guard let axes = CTFontCopyVariationAxes(font) as? [[String: Any]],
            axes.contains(where: { $0[kCTFontVariationAxisIdentifierKey as String] as? NSNumber == axis })
        else { return first }
        return CTFontDescriptorCreateCopyWithVariation(first, axis, CGFloat(weight))
    }
}
