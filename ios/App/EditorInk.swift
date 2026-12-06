import Foundation

enum EditorInk {
    private static let declaration = try! NSRegularExpression(
        pattern: #"(?m)^[ \t]*(=+)[ \t]*(?:function[ \t]+)?([\p{L}_][\p{L}\p{N}_]*)"#)
    private static let comments = try! NSRegularExpression(pattern: #"//[^\n]*|/\*[\s\S]*?(?:\*/|$)"#)
    private static let divert = try! NSRegularExpression(pattern: #"(?:->|<-)\s*([\p{L}\p{N}_.]*)$"#)

    static func maskComments(_ source: String) -> String {
        guard source.contains("/") else { return source }
        return comments.maskingText(in: source)
    }

    static func declarations(in source: String, visit: (String, Bool, Int) -> Void) {
        let visible = maskComments(source)
        let text = visible as NSString
        for match in declaration.matches(in: visible, range: NSRange(location: 0, length: text.length)) {
            let marker = match.range(at: 1)
            visit(text.substring(with: match.range(at: 2)), marker.length > 1, marker.location)
        }
    }

    static func targets(in source: String) -> [String] {
        var names = ["END", "DONE"]
        var seen = Set(names)
        var knot: String?
        declarations(in: source) { name, isKnot, _ in
            let target: String
            if isKnot {
                knot = name
                target = name
            } else if let knot {
                target = knot + "." + name
            } else {
                return
            }
            if seen.insert(target).inserted { names.append(target) }
        }
        return names
    }

    static func completion(in text: NSString, at caret: Int) -> EditorFountain.Completion? {
        let start = text.lineRange(for: NSRange(location: caret, length: 0)).location
        let line = text.substring(with: NSRange(location: start, length: caret - start))
        guard !line.contains("//"), !line.contains("/*"),
            let match = divert.firstMatch(in: line, range: NSRange(location: 0, length: caret - start))
        else { return nil }
        let local = match.range(at: 1)
        return EditorFountain.Completion(
            range: NSRange(location: start + local.location, length: local.length),
            typed: (line as NSString).substring(with: local), forced: true)
    }
}

extension EditorInk {
    enum Token: Int, CaseIterable {
        case escaped = 1
        case comment, knot, stitch, tag, declaration, choice, divert, open, close, value, keyword, name, op
    }

    // The order matters. A tag consumes the rest of its line and quoted
    // values and escaped punctuation must never start a choice or a divert.
    private static let syntax = try! NSRegularExpression(
        pattern: [
            #"\\."#, #"//.*|/\*.*?(?:\*/|$)"#, #"^\s*={2,}[^/]*"#, #"^\s*=[^/]*"#,
            #"^\s*TODO:.*|#.*"#, #"^\s*(?:(?:VAR|CONST|LIST|INCLUDE|EXTERNAL)\b|~)"#,
            #"^\s*(?:(?:[*+]\s*)+|-(?!>)(?:\s*-(?!>))*)"#, #"(?:->->|->|<-)\s*[\p{L}\p{N}_.]*"#,
            #"\{"#, #"\}"#, #""(?:[^"\\]|\\.)*"|\b\d+(?:\.\d+)?\b"#,
            #"\b(?:true|false|not|and|or|mod|temp|return|else|function)\b"#,
            #"[\p{L}_][\p{L}\p{N}_.]*"#, #"[=!?+*/%<>:&()-]+"#,
        ].map { "(" + $0 + ")" }.joined(separator: "|"))

    static func blockComments(in source: String) -> [NSRange] {
        guard source.contains("/*") else { return [] }
        let text = source as NSString
        return comments.matches(in: source, range: NSRange(location: 0, length: text.length))
            .map(\.range).filter { text.character(at: $0.location + 1) == 42 }
    }

    struct Lexer {
        var depth = 0

        mutating func read(_ line: String, offset: Int, blocks: [NSRange], mark: (Token, NSRange) -> Void) {
            let local = NSRange(location: 0, length: line.utf16.count)
            var logic = false
            for match in syntax.matches(in: line, range: local) {
                guard let token = Token.allCases.first(where: { match.range(at: $0.rawValue).location != NSNotFound })
                else { continue }
                if blocks.contains(where: { NSLocationInRange(offset + match.range.location, $0) }) { continue }
                switch token {
                case .escaped: continue
                case .open:
                    depth += 1
                    continue
                case .close:
                    depth = max(0, depth - 1)
                    continue
                case .declaration: logic = true
                case .value, .keyword, .name, .op:
                    guard logic || depth > 0 else { continue }
                default: break
                }
                mark(token, match.range)
            }
            for block in blocks {
                let overlap = NSIntersectionRange(block, NSRange(location: offset, length: local.length))
                if overlap.length > 0 {
                    mark(.comment, NSRange(location: overlap.location - offset, length: overlap.length))
                }
            }
        }
    }
}

// Preserve source offsets and line boundaries while ignoring non-story text.
extension NSRegularExpression {
    func maskingText(in source: String) -> String {
        var units = Array(source.utf16)
        for match in matches(in: source, range: NSRange(location: 0, length: units.count)) {
            for i in match.range.location..<NSMaxRange(match.range) where units[i] != 10 { units[i] = 32 }
        }
        return String(decoding: units, as: UTF16.self)
    }
}
