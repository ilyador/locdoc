import CReplica
import Foundation

enum ReadingWords {
    static func count(_ source: String, format: String) async -> Int {
        var source = source
        guard !Task.isCancelled,
            let data = try? source.withUTF8({ bytes in
                try Replica.data(ld_reading(bytes.baseAddress, bytes.count, format))
            }), !Task.isCancelled
        else { return 0 }
        let text = String(decoding: data, as: UTF8.self)
        var count = 0
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: [.byWords, .substringNotRequired]) {
            _, _, _, stop in
            count += 1
            if Task.isCancelled { stop = true }
        }
        return count
    }
}
