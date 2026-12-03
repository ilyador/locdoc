import Foundation

// Match unchanged lines first so repeated words in distant paragraphs cannot
// pull a small edit across the document. Bound the quadratic diff to short runs.
// A wholesale rewrite still shows both versions in full.
struct HistoryDiff: Sendable {
    enum Kind { case added, removed }
    struct Mark: Sendable {
        let kind: Kind
        let range: NSRange
    }

    private(set) var text = ""
    private(set) var marks = [Mark]()
    private var offset = 0

    init(current: String, previous: String?) {
        guard let previous, previous != current else {
            text = current
            return
        }
        compare(Self.lines(previous), Self.lines(current), lines: true)
    }

    private static func lines(_ source: String) -> [String] {
        var result = source.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        for i in result.indices.dropLast() { result[i].append("\n") }
        if result.last == "" { result.removeLast() }
        return result
    }

    private static func words(_ source: String) -> [String] {
        var parts = [String]()
        var word = ""
        for character in source {
            if character.isLetter || character.isNumber {
                word.append(character)
            } else {
                if !word.isEmpty {
                    parts.append(word)
                    word = ""
                }
                parts.append(String(character))
            }
        }
        if !word.isEmpty { parts.append(word) }
        return parts
    }

    private mutating func append(_ value: String, _ kind: Kind? = nil) {
        guard !value.isEmpty else { return }
        let length = value.utf16.count
        if let kind { marks.append(Mark(kind: kind, range: NSRange(location: offset, length: length))) }
        text += value
        offset += length
    }

    private mutating func changed(_ old: String, _ new: String, lines: Bool) {
        if lines, !old.isEmpty, !new.isEmpty, old.utf8.count + new.utf8.count < 16_384 {
            compare(Self.words(old), Self.words(new), lines: false)
        } else {
            append(old, .removed)
            append(new, .added)
        }
    }

    private mutating func compare(_ old: [String], _ new: [String], lines: Bool) {
        var a = old[...]
        var b = new[...]
        while let first = a.first, first == b.first {
            append(first)
            a.removeFirst()
            b.removeFirst()
        }
        while let last = a.last, last == b.last {
            a.removeLast()
            b.removeLast()
        }
        let suffix = new[b.endIndex...]
        defer { append(suffix.joined()) }
        guard !a.isEmpty, !b.isEmpty, a.count + b.count < 2_000 else {
            changed(a.joined(), b.joined(), lines: lines)
            return
        }
        let diff = b.difference(from: a)
        var removed = Set<Int>()
        var inserted = Set<Int>()
        for change in diff {
            switch change {
            case .remove(let i, _, _): removed.insert(a.startIndex + i)
            case .insert(let i, _, _): inserted.insert(b.startIndex + i)
            }
        }
        while !a.isEmpty || !b.isEmpty {
            let from = a.startIndex
            let to = b.startIndex
            while !a.isEmpty && removed.contains(a.startIndex) { a.removeFirst() }
            while !b.isEmpty && inserted.contains(b.startIndex) { b.removeFirst() }
            changed(old[from..<a.startIndex].joined(), new[to..<b.startIndex].joined(), lines: lines)
            guard let common = b.first else { break }
            append(common)
            a.removeFirst()
            b.removeFirst()
        }
    }
}
