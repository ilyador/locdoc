import Foundation

struct EditorFountain {
    static let inline = try! NSRegularExpression(
        pattern: #"(?<!\\)(\*{1,3}|_)(?=\S)(.+?\S|\S)\1"#)
    static let sceneNumber = try! NSRegularExpression(pattern: #"#([\w.-]+)#\s*$"#)
    enum Role {
        case action, scene, cue, dialogue, parenthetical, transition, centered, lyric, note, section, title, credit,
            metadata, synopsis, pageBreak
    }
    private var boundary = true
    private var dialogue = false
    private var omitted = false
    private var titlePossible: Bool
    private var field: Role?
    private(set) var prefixLength = 0
    private static let fieldName = try! NSRegularExpression(pattern: #"^([A-Za-z][A-Za-z ]*):[ \t]*"#)
    private static let titleKeys = [
        "title", "credit", "author", "authors", "source", "draft date", "contact", "copyright", "notes",
    ]

    init(atStart: Bool = true) { titlePossible = atStart }

    private static let scene = try! NSRegularExpression(
        pattern: #"^(?:(?:INT\.?/EXT|I/E|INT|EXT|EST)[. ]|(?:פנים|חוץ)(?:\.?/(?:פנים|חוץ))?\.|\.[\p{L}\p{N}])"#,
        options: .caseInsensitive)
    private static let suffix = try! NSRegularExpression(pattern: #"\s*(?:\([^)]*\)\s*)?\^?\s*$"#)
    private static let prefix = try! NSRegularExpression(pattern: #"^\s*(@?)([\p{L}\p{M}\p{N} .’'_#-]+)$"#)

    static func name(_ cue: String) -> String {
        let raw = cue.hasPrefix("@") ? String(cue.dropFirst()) : cue
        return suffix.stringByReplacingMatches(
            in: raw, range: NSRange(location: 0, length: raw.utf16.count), withTemplate: ""
        )
        .trimmingCharacters(in: .whitespaces)
    }

    private static func capitalized(_ text: String) -> Bool {
        text.count >= 2 && text.prefix(2).allSatisfy(\.isUppercase)
    }

    mutating func read(_ raw: String, followedByText: Bool) -> Role {
        prefixLength = 0
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if omitted || line.hasPrefix("/*") {
            omitted = !line.contains("*/")
            return .note
        }
        if line.hasPrefix("[[") { return .note }
        if line.isEmpty {
            if dialogue && raw.utf16.count >= 2 { return .dialogue }
            field = nil
            boundary = true
            dialogue = false
            return .action
        }
        if titlePossible || field != nil {
            defer { titlePossible = false }
            if let match = Self.fieldName.firstMatch(in: raw, range: NSRange(location: 0, length: raw.utf16.count)) {
                let key = (raw as NSString).substring(with: match.range(at: 1)).lowercased()
                if field != nil || Self.titleKeys.contains(key) {
                    let role: Role =
                        key == "title"
                        ? .title : ["credit", "author", "authors", "source"].contains(key) ? .credit : .metadata
                    field = role
                    prefixLength = match.range.length
                    return role
                }
            } else if let field, raw.hasPrefix("   ") || raw.hasPrefix("\t") {
                prefixLength = raw.prefix(while: { $0 == " " || $0 == "\t" }).utf16.count
                return field
            }
            field = nil
        }
        let kind: Role
        if line.count >= 3 && line.allSatisfy({ $0 == "=" }) {
            kind = .pageBreak
        } else if line.hasPrefix("#") && line.drop(while: { $0 == "#" }).first?.isWhitespace == true {
            kind = .section
        } else if line.hasPrefix("=") && !line.hasPrefix("==") {
            kind = .synopsis
        } else if line.hasPrefix(">") {
            kind = line.hasSuffix("<") ? .centered : .transition
        } else if line.hasPrefix("!") {
            kind = .action
        } else if line.hasPrefix("~") {
            kind = .lyric
        } else if boundary && line.hasSuffix("TO:") && line == line.uppercased() {
            kind = .transition
        } else if (boundary || line.hasPrefix("."))
            && Self.scene.firstMatch(in: line, range: NSRange(location: 0, length: line.utf16.count)) != nil
        {
            kind = .scene
        } else if line.hasPrefix("@") {
            kind = .cue
        } else if dialogue {
            kind = line.hasPrefix("(") ? .parenthetical : .dialogue
        } else if boundary && followedByText {
            let name = Self.name(line)
            kind =
                Self.capitalized(name) && name == name.uppercased() && !".!?:;".contains(name.suffix(1))
                ? .cue : .action
        } else {
            kind = .action
        }
        let leading = raw.prefix(while: { $0 == " " || $0 == "\t" }).utf16.count
        switch kind {
        case .section, .synopsis, .transition, .centered:
            if let first = line.first, "#=>".contains(first) {
                prefixLength = leading + line.prefix(while: { $0 == first || $0.isWhitespace }).utf16.count
            }
        case .cue, .scene, .action, .lyric:
            if let first = line.first, "@!~.".contains(first), !line.hasPrefix("...") { prefixLength = leading + 1 }
        default: break
        }
        boundary = false
        dialogue = [.cue, .dialogue, .parenthetical].contains(kind) || (dialogue && kind == .lyric)
        return kind
    }

    static func names(in source: String) -> [String] {
        let lines = source.components(separatedBy: "\n")
        var script = EditorFountain()
        var seen = Set<String>()
        var result = [String]()
        for i in lines.indices {
            let next = i + 1 < lines.count && !lines[i + 1].trimmingCharacters(in: .whitespaces).isEmpty
            if script.read(lines[i], followedByText: next) == .cue {
                let name = name(lines[i].trimmingCharacters(in: .whitespaces))
                if !name.isEmpty, seen.insert(name).inserted { result.append(name) }
            }
        }
        return result
    }

    struct Completion: Equatable {
        let range: NSRange
        let typed: String
        let forced: Bool

        func replacement(_ name: String) -> String {
            forced || name == name.uppercased() ? name : "@" + name
        }
    }

    static func completion(in text: NSString, at caret: Int) -> Completion? {
        let line = text.lineRange(for: NSRange(location: caret, length: 0))
        let before = text.substring(with: NSRange(location: line.location, length: caret - line.location))
        let after = text.substring(with: NSRange(location: caret, length: NSMaxRange(line) - caret))
        let rest = NSRange(location: 0, length: after.utf16.count)
        guard suffix.firstMatch(in: after, range: rest)?.range == rest,
            let match = prefix.firstMatch(in: before, range: NSRange(location: 0, length: before.utf16.count))
        else { return nil }
        let range = match.range(at: 2)
        let typed = (before as NSString).substring(with: range)
        let forced = match.range(at: 1).length > 0
        if !forced {
            guard capitalized(typed) else { return nil }
            if line.location > 0 {
                let previous = text.lineRange(for: NSRange(location: line.location - 1, length: 0))
                guard text.substring(with: previous).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return nil
                }
            }
        }
        return Completion(
            range: NSRange(location: line.location + range.location, length: range.length), typed: typed, forced: forced
        )
    }
}

// Match the screenplay palette's OKLCH coordinates. Choose the next hue
// by its minimum perceptual separation from existing speakers in both themes.
enum SpeakerInk {
    private struct Tone {
        let hue: Double
        let light, dark: (Double, Double)
    }
    private static let palette: [Tone] = [
        Tone(hue: 255, light: (0.48, 0.133), dark: (0.78, 0.084)),
        Tone(hue: 65, light: (0.53, 0.098), dark: (0.82, 0.098)),
        Tone(hue: 180, light: (0.47, 0.07), dark: (0.75, 0.091)),
        Tone(hue: 15, light: (0.53, 0.126), dark: (0.79, 0.112)),
        Tone(hue: 305, light: (0.48, 0.133), dark: (0.78, 0.105)),
        Tone(hue: 120, light: (0.52, 0.091), dark: (0.83, 0.112)),
        Tone(hue: 40, light: (0.51, 0.112), dark: (0.79, 0.098)),
        Tone(hue: 220, light: (0.53, 0.07), dark: (0.81, 0.084)),
        Tone(hue: 340, light: (0.50, 0.126), dark: (0.77, 0.105)),
        Tone(hue: 150, light: (0.51, 0.098), dark: (0.80, 0.112)),
        Tone(hue: 280, light: (0.54, 0.119), dark: (0.75, 0.098)),
        Tone(hue: 90, light: (0.48, 0.07), dark: (0.77, 0.084)),
    ]

    static func key(_ cue: String) -> String {
        EditorFountain.name(cue.trimmingCharacters(in: .whitespaces))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ").precomposedStringWithCanonicalMapping
            .uppercased()
    }

    private static func tone(_ hue: Double) -> Tone {
        func distance(_ t: Tone) -> Double { 180 - abs(abs(t.hue - hue) - 180) }
        return palette.min { distance($0) < distance($1) }!
    }

    private static func separation(_ a: Tone, _ b: Tone) -> Double {
        let cosine = cos((a.hue - b.hue) * .pi / 180)
        func squared(_ p: (Double, Double), _ q: (Double, Double)) -> Double {
            let dl = p.0 - q.0
            return dl * dl + p.1 * p.1 + q.1 * q.1 - 2 * p.1 * q.1 * cosine
        }
        return min(squared(a.light, b.light), squared(a.dark, b.dark))
    }

    static func preferred(_ name: String) -> Double {
        let hash = name.unicodeScalars.reduce(UInt32(2_166_136_261)) { ($0 ^ $1.value) &* 16_777_619 }
        return tone(Double(hash) * 360 / 4_294_967_296).hue
    }

    static func assign(_ names: [String], keeping previous: [String: Double]) -> [String: Double] {
        var result = previous
        for cue in names {
            // Keep the cost bounded for scripts with thousands of apparent names.
            // Additional speakers still receive a stable name-derived hue.
            if result.count >= 256 { break }
            let name = key(cue)
            guard !name.isEmpty, result[name] == nil else { continue }
            if result.isEmpty {
                result[name] = preferred(name)
                continue
            }
            if result.count < palette.count {
                let used = result.values.map(tone)
                func score(_ next: Tone) -> Double { used.map { separation(next, $0) }.min()! }
                result[name] = palette.max { score($0) < score($1) }!.hue
            } else {
                let sorted = result.values.sorted()
                var gap = -1.0
                for (a, b) in zip(sorted, sorted.dropFirst() + [sorted[0] + 360]) where b - a > gap {
                    gap = b - a
                    result[name] = (a + gap / 2).truncatingRemainder(dividingBy: 360)
                }
            }
        }
        return result
    }

    static func rgb(_ hue: Double, dark: Bool) -> Int {
        let ink = tone(hue)
        let (l, c) = dark ? ink.dark : ink.light
        let a = c * cos(hue * .pi / 180)
        let b = c * sin(hue * .pi / 180)
        func cube(_ x: Double) -> Double { x * x * x }
        let x = cube(l + 0.39633778 * a + 0.21580376 * b)
        let y = cube(l - 0.10556135 * a - 0.06385417 * b)
        let z = cube(l - 0.08948418 * a - 1.29148555 * b)
        func channel(_ linear: Double) -> Int {
            let v = linear <= 0.0031308 ? 12.92 * linear : 1.055 * pow(linear, 1 / 2.4) - 0.055
            return Int((255 * min(1, max(0, v))).rounded())
        }
        return channel(4.07674166 * x - 3.30771159 * y + 0.23096993 * z) << 16
            | channel(-1.268438 * x + 2.6097574 * y - 0.3413194 * z) << 8
            | channel(-0.00419609 * x - 0.70341861 * y + 1.7076147 * z)
    }
}

// A blank line can be inside an omission. Resume from actual parser state
// instead of guessing at a nearby blank line. Each checkpoint describes
// the start of its line and depends on one line of lookahead.
extension EditorFountain {
    final class Checkpoints {
        private var entries = [(offset: 0, state: EditorFountain())]

        func invalidate(from edit: Int, in text: NSString) {
            let line = text.lineRange(for: NSRange(location: min(edit, text.length), length: 0))
            while entries.count > 1 && entries.last!.offset >= line.location { entries.removeLast() }
        }

        func state(at target: Int, in text: NSString) -> EditorFountain {
            var (offset, state) = entries.last { $0.offset <= target }!
            while offset < target {
                let range = text.lineRange(for: NSRange(location: offset, length: 0))
                let line = text.substring(with: range).trimmingCharacters(in: .newlines)
                offset = NSMaxRange(range)
                _ = state.read(line, followedByText: offset < text.length && text.character(at: offset) != 10)
                if offset >= entries.last!.offset + 2048 { entries.append((offset, state)) }
            }
            return state
        }
    }
}
