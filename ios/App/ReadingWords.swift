import CReplica
import Foundation

enum ReadingWords {
    private static func readingText(_ source: String, format: String) -> String {
        var source = source
        guard !Task.isCancelled,
            let data = try? source.withUTF8({ bytes in
                try Replica.data(ld_reading(bytes.baseAddress, bytes.count, format))
            }), !Task.isCancelled
        else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static func preview(_ source: String, format: String) async -> String {
        // Parse complete records before clipping. A long hidden conversation
        // can straddle any arbitrary prefix of the source.
        var excerpt = ""
        var space = false
        for character in readingText(source, format: format) {
            if character.isWhitespace {
                space = !excerpt.isEmpty
                continue
            }
            let bytes = character.utf8.count + (space ? 1 : 0)
            guard excerpt.utf8.count + bytes <= 640 else { break }
            if space { excerpt.append(" ") }
            excerpt.append(character)
            space = false
        }
        return excerpt
    }

    static func count(_ source: String, format: String) async -> Int {
        let text = readingText(source, format: format)
        var count = 0
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: [.byWords, .substringNotRequired]) {
            _, _, _, stop in
            count += 1
            if Task.isCancelled { stop = true }
        }
        return count
    }
}
