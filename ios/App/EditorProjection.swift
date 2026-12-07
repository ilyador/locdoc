import CReplica
import Foundation

// TextKit and Yrs both count UTF-16 units. Only the latter sees the raw
// conversation records. Never replace a record as part of a visible edit.
struct EditorProjection: Equatable {
    private(set) var hidden: [NSRange]
    private(set) var records: [NSRange]
    private(set) var hasMarkers: Bool
    private var simple: Bool

    // Shifting intact records changes their offsets but never their lengths
    // or grouping. Reuse these prefix counts for scrolling and caret mapping.
    private struct Prefix: Equatable {
        var removed = 0
        var record = 0
    }
    private let prefixes: [Prefix]

    init(hidden: [NSRange] = [], records: [NSRange]? = nil, hasMarkers: Bool = false, simple: Bool = false) {
        let ranges = records ?? hidden
        self.records = ranges
        var prefix = Prefix()
        var counts = [prefix]
        for span in hidden {
            prefix.removed += span.length
            while prefix.record < ranges.count && ranges[prefix.record].location < NSMaxRange(span) {
                prefix.record += 1
            }
            counts.append(prefix)
        }
        prefixes = counts
        self.simple = simple
        self.hidden = hidden
        self.hasMarkers = hasMarkers || !hidden.isEmpty
    }

    func display(_ source: String) -> String {
        guard !hidden.isEmpty else { return source }
        let text = NSMutableString(string: source)
        for span in hidden.reversed() { text.deleteCharacters(in: span) }
        return text as String
    }

    private func firstGap(where matches: (Int) -> Bool) -> Int {
        var low = 0
        var high = hidden.count
        while low < high {
            let mid = low + (high - low) / 2
            if matches(mid) { high = mid } else { low = mid + 1 }
        }
        return low
    }

    private func caret(_ index: Int) -> Int {
        hidden[index].location - prefixes[index].removed
    }

    func markers(in range: NSRange) -> [(Int, ArraySlice<NSRange>)] {
        var result: [(Int, ArraySlice<NSRange>)] = []
        var index = firstGap { caret($0) >= range.location }
        while index < hidden.count && caret(index) <= NSMaxRange(range) {
            result.append((caret(index), records[prefixes[index].record..<prefixes[index + 1].record]))
            index += 1
        }
        return result
    }

    func visible(_ offset: Int) -> Int {
        let index = firstGap { NSMaxRange(hidden[$0]) > offset }
        let clipped = index < hidden.count ? min(offset, hidden[index].location) : offset
        return clipped - prefixes[index].removed
    }

    func visible(_ range: NSRange) -> NSRange {
        let start = visible(range.location)
        return NSRange(location: start, length: visible(NSMaxRange(range)) - start)
    }

    func source(_ offset: Int, trailing: Bool) -> Int {
        let index = firstGap { trailing ? caret($0) > offset : caret($0) >= offset }
        return offset + prefixes[index].removed
    }

    func source(_ range: NSRange) -> NSRange {
        let start = source(range.location, trailing: true)
        let end = source(NSMaxRange(range), trailing: false)
        return NSRange(location: start, length: max(0, end - start))
    }

    // TextKit inserts one visible string. A gap can hide line breaks, so
    // keep its first line with the preceding prose and insert the rest on
    // the far side. Apply in descending order in the same Yrs transaction.
    func replacements(_ range: NSRange, text: String, in original: @autoclosure () -> String) -> [TextEdit]? {
        let mapped = source(range)
        guard mapped.length == range.length else { return nil }
        let ordinary = [TextEdit(range: mapped, text: text)]
        guard range.length == 0, !hidden.isEmpty else { return ordinary }
        let leading = source(range.location, trailing: false)
        guard leading < mapped.location, leading > 0 else { return ordinary }
        let raw = original() as NSString
        guard raw.character(at: leading - 1) != 10 else { return ordinary }
        let line = text.prefix { $0 != "\n" }
        guard !line.isEmpty,
            raw.character(at: leading) != 91 || line.reversed().prefix(while: { $0 == "\\" }).count.isMultiple(of: 2)
        else { return ordinary }
        let first = TextEdit(range: NSRange(location: leading, length: 0), text: String(line))
        let tail = String(text[line.endIndex...])
        return tail.isEmpty ? [first] : [TextEdit(range: mapped, text: tail), first]
    }

    // Shift unchanged source items only. An edit between a span's two
    // endpoints can change its meaning even when it removes no characters.
    private static func shift(_ spans: inout [NSRange], by edit: TextEdit) -> Bool {
        let delta = edit.text.utf16.count - edit.range.length
        for i in spans.indices {
            if NSMaxRange(edit.range) <= spans[i].location {
                spans[i].location += delta
            } else if edit.range.location < NSMaxRange(spans[i]) {
                return false
            }
        }
        return true
    }

    // A command can preserve the literal bytes but turn a conversation into
    // code or link text. Check the resulting grammar before publishing it.
    func validated(_ edits: [TextEdit], in original: String, plain: Bool) -> EditorProjection? {
        var expected = records
        let text = NSMutableString(string: original)
        for edit in edits {
            guard NSMaxRange(edit.range) <= text.length, Self.shift(&expected, by: edit) else { return nil }
            text.replaceCharacters(in: edit.range, with: edit.text)
        }
        guard let parsed = try? Self.parse(text as String, plain: plain),
            Set(expected).isSubset(of: Set(parsed.records))
        else { return nil }
        return parsed
    }

    // When the same gaps moved exactly with visible edits, the native
    // buffer is already correct. Avoid rebuilding it to compare every byte.
    func projects(_ edits: [TextEdit], from previous: EditorProjection) -> Bool {
        var gaps = previous.hidden
        return edits.allSatisfy { Self.shift(&gaps, by: $0) } && gaps == hidden
    }

    private static let prose = CharacterSet.alphanumerics.union(.nonBaseCharacters)
        .union(CharacterSet(charactersIn: " .,!?;:'\"—–…’"))
    // Only shift when a surviving letter already anchors the text on this
    // line. Even a space can change indentation or merge two threads, and a
    // letter can complete a previously invalid record. In ambiguous source
    // the shared parser decides, including remote edits inside hidden text.
    mutating func advance(_ edit: TextEdit, removed: String, nearby: String, source: String) -> Bool {
        if !hasMarkers { return nearby.range(of: "[[comment(", options: .literal) == nil }
        guard edit.range.location > 0,
            edit.text.rangeOfCharacter(from: Self.prose.inverted) == nil,
            removed.rangeOfCharacter(from: Self.prose.inverted) == nil
        else { return false }
        let units = source.utf16
        let index = units.index(units.startIndex, offsetBy: edit.range.location - 1)
        guard let scalar = UnicodeScalar(units[index]), CharacterSet.letters.contains(scalar) else { return false }
        if !simple && !Self.ordinaryParagraph(around: index, in: units) { return false }
        guard Self.shift(&hidden, by: edit) else { return false }
        return Self.shift(&records, by: edit)
    }

    // A link or literal elsewhere need not slow every keystroke. Prove
    // the containing paragraph is plain prose on both sides of the edit.
    // Bound the inspection and defer long or ambiguous paragraphs to Rust.
    private static func ordinaryParagraph(around index: String.UTF16View.Index, in units: String.UTF16View) -> Bool {
        func ordinary(_ unit: UInt16) -> Bool {
            guard let scalar = UnicodeScalar(unit) else { return false }
            return scalar == "\n" || prose.contains(scalar)
        }
        var left = index
        var right = index
        for _ in 0..<2048 {
            if left == units.startIndex { break }
            let previous = units.index(before: left)
            if units[previous] == 10 && units[left] == 10 { break }
            guard ordinary(units[previous]) else { return false }
            left = previous
        }
        guard left == units.startIndex || (units[left] == 10 && units[units.index(before: left)] == 10)
        else { return false }
        for _ in 0..<2048 {
            if right == units.endIndex { return true }
            let next = units.index(after: right)
            if units[right] == 10 && next != units.endIndex && units[next] == 10 { return true }
            guard ordinary(units[right]) else { return false }
            right = next
        }
        return false
    }

    static func moved(_ selection: NSRange, by edit: TextEdit) -> NSRange {
        let inserted = edit.text.utf16.count
        func map(_ p: Int, trailing: Bool) -> Int {
            if p < edit.range.location || (p == edit.range.location && !trailing) { return p }
            if p < NSMaxRange(edit.range) { return edit.range.location + inserted }
            return p + inserted - edit.range.length
        }
        let start = map(selection.location, trailing: true)
        let end = map(NSMaxRange(selection), trailing: false)
        return NSRange(location: start, length: max(0, end - start))
    }
}

extension EditorProjection {
    static func parse(_ source: String, plain: Bool) throws -> EditorProjection {
        guard source.range(of: "[[comment(", options: .literal) != nil else { return EditorProjection() }
        var text = source
        let bytes = try text.withUTF8 { try Replica.data(ld_records($0.baseAddress, $0.count, plain)) }
        struct Ranges: Decodable {
            let hidden: [[Int]]
            let records: [[Int]]
            let simple: Bool
        }
        let ranges = try JSONDecoder().decode(Ranges.self, from: bytes)
        func span(_ pair: [Int]) -> NSRange { NSRange(location: pair[0], length: pair[1] - pair[0]) }
        return EditorProjection(
            hidden: ranges.hidden.map(span), records: ranges.records.map(span), hasMarkers: true, simple: ranges.simple)
    }
}

struct EditorMark: Decodable, Hashable, Sendable {
    var range: NSRange
    enum Kind: String, Decodable {
        case image, csv, link, task, literal, continuation, table, italic, bold, strike, sub, sup, code
    }
    let kind: Kind
    let value: String

    init(from decoder: Decoder) throws {
        var row = try decoder.unkeyedContainer()
        let start = try row.decode(Int.self)
        let end = try row.decode(Int.self)
        range = NSRange(location: start, length: end - start)
        kind = try row.decode(Kind.self)
        value = try row.decode(String.self)
    }

    static func parse(_ source: String) throws -> [EditorMark] {
        var text = source
        let bytes = try text.withUTF8 { try Replica.data(ld_preview($0.baseAddress, $0.count)) }
        var marks = try JSONDecoder().decode([EditorMark].self, from: bytes)
        // The parser may include the line ending after the last row. Keep it
        // outside the widget so adding or undoing a following paragraph never
        // invalidates the mounted table or reveals its source between scans.
        guard marks.contains(where: { $0.kind == .table }) else { return marks }
        let raw = source as NSString
        for i in marks.indices where marks[i].kind == .table {
            while marks[i].range.length > 0, [10, 13].contains(raw.character(at: NSMaxRange(marks[i].range) - 1)) {
                marks[i].range.length -= 1
            }
        }
        return marks
    }
}

struct EditorCommand {
    let changes: [TextEdit]
    let selection: NSRange

    // Escape the selected label in place. Replacing it wholesale detaches
    // every peer cursor and passage anchored to an otherwise unchanged item.
    static func link(_ range: NSRange, in text: NSString, suffix: String, map: EditorProjection) -> EditorCommand {
        let label = text.substring(with: range)
        let selected = map.source(range)
        var edits = [TextEdit(range: NSRange(location: NSMaxRange(selected), length: 0), text: suffix)]
        var length = range.length
        var index = label.utf16.count
        for unit in label.utf16.reversed() {
            index -= 1
            guard [10, 91, 92, 93].contains(unit) else { continue }
            let newline = unit == 10
            let at = NSRange(location: range.location + index, length: newline ? 1 : 0)
            edits.append(TextEdit(range: map.source(at), text: newline ? " " : "\\"))
            if !newline { length += 1 }
        }
        if edits.count == 1 { return wrap(range, in: text, map: map, before: "[", after: suffix) }
        edits.append(TextEdit(range: NSRange(location: selected.location, length: 0), text: "["))
        return EditorCommand(changes: edits, selection: NSRange(location: range.location + 1, length: length))
    }

    private static func trimmed(_ range: NSRange, in text: NSString) -> NSRange? {
        let first = text.rangeOfCharacter(from: .whitespacesAndNewlines.inverted, options: [], range: range)
        guard first.location != NSNotFound else { return nil }
        let last = text.rangeOfCharacter(from: .whitespacesAndNewlines.inverted, options: .backwards, range: range)
        return NSRange(location: first.location, length: NSMaxRange(last) - first.location)
    }

    // Edit only the delimiters. Selected Yrs items (including hidden
    // conversations and collaborators' anchors) keep their identities.
    static func wrap(
        _ range: NSRange, in text: NSString, map: EditorProjection,
        before: String, after: String
    ) -> EditorCommand {
        var range = range
        if range.length > 0 && before == after && !before.isEmpty {
            guard let content = trimmed(range, in: text) else { return EditorCommand(changes: [], selection: range) }
            range = content
        }
        let left = before.utf16.count
        let right = after.utf16.count
        let selected = map.source(range)
        if range.length == 0 {
            return EditorCommand(
                changes: [TextEdit(range: selected, text: before + after)],
                selection: NSRange(location: range.location + left, length: 0))
        }
        if before == after, !before.isEmpty, selected.length != range.length {
            // Keep each pair of delimiters on its own side of a record.
            // Select the complete result so the next tap unwraps each run.
            var boundaries = [range.location]
            var removed = 0
            for gap in map.hidden {
                let offset = gap.location - removed
                if offset > range.location && offset < NSMaxRange(range) { boundaries.append(offset) }
                removed += gap.length
            }
            boundaries.append(NSMaxRange(range))
            var changes = [TextEdit]()
            for i in boundaries.indices.dropFirst().reversed() {
                let run = NSRange(location: boundaries[i - 1], length: boundaries[i] - boundaries[i - 1])
                changes += wrap(run, in: text, map: map, before: before, after: after).changes
            }
            let delta = changes.reduce(0) { $0 + $1.text.utf16.count - $1.range.length }
            return EditorCommand(
                changes: changes, selection: NSRange(location: range.location, length: range.length + delta))
        }
        func unwrapped(_ outer: NSRange) -> EditorCommand? {
            guard outer.location >= 0, outer.length >= left + right, NSMaxRange(outer) <= text.length else {
                return nil
            }
            let a = NSRange(location: outer.location, length: left)
            let b = NSRange(location: NSMaxRange(outer) - right, length: right)
            guard text.substring(with: a) == before, text.substring(with: b) == after,
                map.source(outer).length == outer.length
            else { return nil }
            if before == after && (before == "*" || before == "**") {
                // One star is italic, two are bold, three combine both.
                // Count the complete run even if the selection includes
                // some of its delimiters. Never strip one star from bold.
                var start = a.location
                var end = NSMaxRange(b)
                while start > 0 && text.character(at: start - 1) == 42 { start -= 1 }
                while end < text.length && text.character(at: end) == 42 { end += 1 }
                var first = NSMaxRange(a)
                var last = b.location
                while first < last && text.character(at: first) == 42 { first += 1 }
                while last > first && text.character(at: last - 1) == 42 { last -= 1 }
                let count = min(first - start, end - last)
                guard first < last, left == 1 ? !count.isMultiple(of: 2) : count >= 2 else { return nil }
            }
            let changes = [b, a].filter { $0.length > 0 }.map { TextEdit(range: map.source($0), text: "") }
            return EditorCommand(
                changes: changes, selection: NSRange(location: outer.location, length: outer.length - left - right))
        }
        let surrounding = NSRange(location: range.location - left, length: left + range.length + right)
        if let remove = unwrapped(range) ?? unwrapped(surrounding) { return remove }
        var edits = [TextEdit]()
        if !after.isEmpty {
            edits.append(TextEdit(range: NSRange(location: NSMaxRange(selected), length: 0), text: after))
        }
        edits.append(TextEdit(range: NSRange(location: selected.location, length: 0), text: before))
        return EditorCommand(changes: edits, selection: NSRange(location: range.location + left, length: range.length))
    }
}

extension EditorProjection {
    // TextKit coalesces a character insertion and paragraph attribute fixes
    // into one editedRange. Sending that entire range as a replacement would
    // delete untouched Yrs items (and their anchors) on every keystroke.
    func changedText(in source: String, range: NSRange, replacement: String, preferred: NSRange?) -> TextEdit? {
        guard range.length > 0 else { return TextEdit(range: range, text: replacement) }
        let mapped = self.source(range)
        let utf16 = source.utf16
        guard let first = utf16.index(utf16.startIndex, offsetBy: mapped.location, limitedBy: utf16.endIndex),
            let end = utf16.index(first, offsetBy: mapped.length, limitedBy: utf16.endIndex)
        else { return nil }
        var old = Array(utf16[first..<end])
        if mapped.length != range.length {
            for span in hidden.reversed()
            where span.location >= mapped.location && NSMaxRange(span) <= NSMaxRange(mapped) {
                old.removeSubrange((span.location - mapped.location)..<(NSMaxRange(span) - mapped.location))
            }
        }
        let new = Array(replacement.utf16)
        let wanted = preferred.flatMap { value in
            value.location >= range.location && NSMaxRange(value) <= NSMaxRange(range) ? value : nil
        }
        let maxPrefix = wanted.map { $0.location - range.location } ?? old.count
        let maxSuffix = wanted.map { NSMaxRange(range) - NSMaxRange($0) } ?? old.count
        var left = 0
        while left < min(maxPrefix, new.count), old[left] == new[left] { left += 1 }
        if left > 0, (0xd800...0xdbff).contains(old[left - 1]) { left -= 1 }
        var right = 0
        while right < min(maxSuffix, min(old.count, new.count) - left),
            old[old.count - right - 1] == new[new.count - right - 1]
        { right += 1 }
        if right > 0, (0xdc00...0xdfff).contains(old[old.count - right]) { right -= 1 }
        return TextEdit(
            range: NSRange(location: range.location + left, length: old.count - left - right),
            text: String(decoding: new[left..<(new.count - right)], as: UTF16.self))
    }
}

extension EditorCommand {
    private static let list = try! NSRegularExpression(pattern: #"^([ \t]*)(?:(\d+[.)]|[-*+])[ \t]+(\[[ xX]\] )?)?"#)

    static func tasks(_ selection: NSRange, in text: NSString, map: EditorProjection) -> EditorCommand? {
        let first = text.lineRange(for: NSRange(location: selection.location, length: 0))
        let last = text.lineRange(for: NSRange(location: max(selection.location, NSMaxRange(selection) - 1), length: 0))
        var cursor = first.location
        var prefixes = [(NSRange, Bool)]()
        repeat {
            let line = text.lineRange(for: NSRange(location: cursor, length: 0))
            let value = text.substring(with: line)
            guard let match = list.firstMatch(in: value, range: NSRange(location: 0, length: line.length)) else {
                return nil
            }
            let indent = match.range(at: 1).length
            let prefix = NSRange(location: cursor + indent, length: match.range.length - indent)
            guard map.source(prefix).length == prefix.length else { return nil }
            prefixes.append((prefix, match.range(at: 3).location != NSNotFound))
            cursor = NSMaxRange(line)
        } while cursor <= last.location && cursor < text.length
        let remove = prefixes.allSatisfy { $0.1 }
        var end = NSMaxRange(last)
        if end > last.location, text.character(at: end - 1) == 10 { end -= 1 }
        let changes = prefixes.reversed().compactMap { prefix, task -> TextEdit? in
            if !remove && task { return nil }
            let value = remove ? "" : "- [ ] "
            end += value.utf16.count - prefix.length
            return TextEdit(range: map.source(prefix), text: value)
        }
        return EditorCommand(changes: changes, selection: NSRange(location: end, length: 0))
    }

    static func continueList(at caret: Int, in text: NSString, map: EditorProjection) -> EditorCommand? {
        let line = text.lineRange(for: NSRange(location: caret, length: 0))
        let value = text.substring(with: line)
        guard let match = list.firstMatch(in: value, range: NSRange(location: 0, length: line.length)),
            match.range(at: 2).location != NSNotFound, caret >= line.location + match.range.length
        else { return nil }
        let rest = (value as NSString).substring(from: match.range.length)
        if rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let prefix = NSRange(location: line.location, length: match.range.length)
            guard map.source(prefix).length == prefix.length else { return nil }
            return EditorCommand(
                changes: [TextEdit(range: map.source(prefix), text: "")],
                selection: NSRange(location: line.location, length: 0))
        }
        var marker = (value as NSString).substring(with: match.range(at: 2))
        if let number = Int(marker.dropLast()), number < Int.max {
            marker = String(number + 1) + marker.suffix(1)
        }
        let indent = (value as NSString).substring(with: match.range(at: 1))
        let task = match.range(at: 3).location == NSNotFound ? "" : "[ ] "
        let inserted = "\n" + indent + marker + " " + task
        let at = map.source(NSRange(location: caret, length: 0))
        return EditorCommand(
            changes: [TextEdit(range: at, text: inserted)],
            selection: NSRange(location: caret + inserted.utf16.count, length: 0))
    }
}

// Group marks by source position. Typing shifts whole groups with a single
// offset. Only groups crossing the edit need to inspect individual marks.
// Track the furthest end as well as the start for nested and multiline marks.
struct EditorMarkIndex: Sendable {
    private struct Group: Sendable {
        var marks: [EditorMark]
        var offset = 0
        var end: Int
        var start: Int { marks[0].range.location + offset }
    }
    private var groups: [Group] = []

    init(_ marks: [EditorMark] = []) {
        let ordered = marks.sorted { $0.range.location < $1.range.location }
        for i in stride(from: 0, to: ordered.count, by: 128) {
            let part = Array(ordered[i..<min(i + 128, ordered.count)])
            groups.append(Group(marks: part, end: part.map { NSMaxRange($0.range) }.max()!))
        }
    }

    func intersecting(_ range: NSRange) -> [EditorMark] {
        var result = [EditorMark]()
        for group in groups {
            if group.start >= NSMaxRange(range) { break }
            guard group.end > range.location else { continue }
            for var mark in group.marks {
                mark.range.location += group.offset
                if mark.range.location >= NSMaxRange(range) { break }
                if NSMaxRange(mark.range) > range.location { result.append(mark) }
            }
        }
        return result
    }

    mutating func move(_ edit: TextEdit, editingTableAt: Int? = nil) {
        let delta = edit.text.utf16.count - edit.range.length
        for i in groups.indices.reversed() {
            if groups[i].end < edit.range.location { continue }
            if groups[i].start > NSMaxRange(edit.range) {
                groups[i].offset += delta
                groups[i].end += delta
                continue
            }
            let offset = groups[i].offset
            let remaining = groups[i].marks.compactMap { mark -> EditorMark? in
                var next = mark
                next.range.location += offset
                return next.moving(by: edit, editingTableAt: editingTableAt)
            }
            if let end = remaining.map({ NSMaxRange($0.range) }).max() {
                groups[i] = Group(marks: remaining, end: end)
            } else {
                groups.remove(at: i)
            }
        }
    }
}

extension EditorMark {
    // Leave any following prose to native hit testing. If several blank
    // lines already follow the table, the second break starts the first
    // paragraph where typing cannot extend the last row.
    func paragraphAfterTable(in text: NSString) -> (first: Int, missing: Int)? {
        let end = NSMaxRange(range)
        guard end <= text.length else { return nil }
        var missing = 2
        var first = text.length
        for index in end..<text.length {
            switch text.character(at: index) {
            case 10:
                if missing > 0 {
                    missing -= 1
                    first = index + 1
                }
            case 13, 32, 9: continue
            default: return nil
            }
        }
        return (missing == 0 ? first : text.length + missing, missing)
    }

    func moving(by edit: TextEdit, editingTableAt: Int? = nil) -> EditorMark? {
        // The asynchronous syntax pass will check the new grammar. Keep the
        // table mounted in the meantime. An insertion at the boundary is
        // ordinary neighboring prose unless a table control made the edit.
        if kind == .table, edit.range.location >= range.location, NSMaxRange(edit.range) <= NSMaxRange(range),
            editingTableAt == range.location
                || (edit.range.location > range.location && edit.range.location < NSMaxRange(range))
        {
            var result = self
            result.range.length += edit.text.utf16.count - edit.range.length
            return result.range.length > 0 ? result : nil
        }
        if NSMaxRange(range) <= edit.range.location { return self }
        guard range.location >= NSMaxRange(edit.range) else { return nil }
        var result = self
        result.range.location += edit.text.utf16.count - edit.range.length
        return result
    }
}
