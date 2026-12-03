import SwiftUI
import UIKit

// Styling never changes source characters. Work on a buffered viewport, so
// opening a screenplay doesn't require constructing attributes for every line.
@MainActor
struct EditorStyle: Equatable {
    let format: String
    let size: Int
    let face: String
    var fonts: [FontLibrary.Face] = []
    var lineHeight = 1.85
    var spacing = 0.15
    var width = 0.0
    var scroll = true
    var playing = false
    var plain: Bool { format == "txt" || format == "ink" }

    private var font: UIFont { EditorFonts.font(face, faces: fonts, size: CGFloat(size)) }

    private static func color(_ light: Int, _ dark: Int) -> UIColor {
        UIColor(LD.color(light, dark))
    }
    private static let titleColor = color(0xc13600, 0xef9c78)
    private static let teal = color(0x117c72, 0x6cc5b8)
    private static let code = color(0x526600, 0xb4c96a)
    private static let scriptHeading = color(0x000000, 0xeeefef)

    private func paragraph(_ height: CGFloat) -> NSMutableParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = height
        style.maximumLineHeight = height
        style.baseWritingDirection = .natural
        return style
    }

    var base: [NSAttributedString.Key: Any] {
        let body = font
        let height = body.pointSize * lineHeight
        return [
            .font: body, .paragraphStyle: paragraph(height), .foregroundColor: UIColor(LD.text),
            .baselineOffset: (height - body.lineHeight) / 2,
        ]
    }

    private static let list = try! NSRegularExpression(
        pattern: #"^([ \t]*)(?:[-+*]|[0-9]{1,9}[.)])[ \t]+"#)
    private static let heading = try! NSRegularExpression(pattern: #"^(#{1,6})[ \t]+"#)
    private static let scriptInline = try! NSRegularExpression(
        pattern: #"(?<!\\)(\*{1,3}|_)(?=\S)(.+?\S|\S)\1"#)
    private static let sceneNumber = try! NSRegularExpression(pattern: #"#([\w.-]+)#\s*$"#)
    private static let dual = try! NSRegularExpression(pattern: #"\^\s*$"#)
    func paint(
        _ storage: NSTextStorage, _ range: NSRange, active: Int?, marks: [EditorMark] = [], inkBlocks: [NSRange] = [],
        speakers: [String: Double] = [:], taskButtons: Bool = false, column: CGFloat = 349,
        checkpoints: EditorFountain.Checkpoints? = nil
    ) {
        guard range.length > 0 else { return }
        let attributes = base
        let body = font
        let text = storage.mutableString
        storage.beginEditing()
        defer { storage.endEditing() }
        storage.setAttributes(attributes, range: range)
        let decorations = marks.filter { NSIntersectionRange($0.range, range).length > 0 }
        let continuations = Set(decorations.lazy.filter { $0.kind == .continuation }.map { $0.range.location })
        let height = body.pointSize * lineHeight
        let gap = height * spacing
        var ink = EditorInk.Lexer()
        let blocks = inkBlocks.filter { NSIntersectionRange($0, range).length > 0 }
        var offset = range.location
        var script =
            format == "fountain"
            ? (checkpoints ?? EditorFountain.Checkpoints()).state(at: offset, in: text)
            : EditorFountain()
        while offset < NSMaxRange(range) {
            let paragraph = text.lineRange(for: NSRange(location: offset, length: 0))
            guard paragraph.length > 0 else { break }
            let line = text.substring(with: paragraph).trimmingCharacters(in: .newlines)
            let start = offset
            offset = NSMaxRange(paragraph)
            var role = EditorFountain.Role.action
            if format == "fountain" {
                let next = offset < text.length && text.character(at: offset) != 10
                role = script.read(line, followedByText: next || active == start)
            }
            if line.isEmpty {
                if format == "fountain" {
                    storage.addAttributes(
                        [.paragraphStyle: self.paragraph(body.pointSize * 0.8), .baselineOffset: 0], range: paragraph)
                }
                continue
            }
            let visible = !line.trimmingCharacters(in: .whitespaces).isEmpty
            let paragraphGap = visible && !continuations.contains(offset - 1) ? gap : 0
            if format == "txt" {
                let style = self.paragraph(height)
                style.paragraphSpacing = paragraphGap
                storage.addAttribute(.paragraphStyle, value: style, range: paragraph)
                continue
            }
            let local = NSRange(location: 0, length: line.utf16.count)
            let editing = active.map { $0 >= start && $0 <= start + local.length } ?? false
            func mark(_ key: NSAttributedString.Key, _ value: Any, _ span: NSRange) {
                storage.addAttribute(
                    key, value: value, range: NSRange(location: start + span.location, length: span.length))
            }
            func delimiters(_ span: NSRange) {
                mark(.foregroundColor, editing ? UIColor.secondaryLabel : UIColor.clear, span)
                if !editing {
                    mark(.font, body.withSize(0.1), span)
                    mark(.kern, 0, span)
                    mark(.underlineStyle, 0, span)
                }
            }
            func emphasis(_ traits: UIFontDescriptor.SymbolicTraits, _ scale: CGFloat = 1) -> UIFont {
                EditorFonts.font(face, faces: fonts, size: body.pointSize * scale, traits: traits)
            }

            if decorations.contains(where: {
                $0.kind == .literal && NSIntersectionRange(paragraph, $0.range).length > 0
            }) {
                mark(.backgroundColor, UIColor.secondarySystemBackground, local)
                continue
            }
            if format == "ink" {
                if offset == text.length || text.character(at: offset) == 10 {
                    let style = self.paragraph(height)
                    style.paragraphSpacing = paragraphGap
                    storage.addAttribute(.paragraphStyle, value: style, range: paragraph)
                }
                ink.read(line, offset: start, blocks: blocks) { token, span in
                    switch token {
                    case .knot:
                        let style = self.paragraph(body.pointSize * lineHeight)
                        style.paragraphSpacingBefore = body.pointSize * 0.8
                        mark(.paragraphStyle, style, local)
                        mark(.font, emphasis(.traitBold), span)
                    case .stitch, .keyword, .declaration:
                        mark(.foregroundColor, UIColor(LD.accent), span)
                        mark(.font, emphasis(.traitBold), span)
                    case .choice, .divert:
                        mark(.foregroundColor, Self.teal, span)
                        mark(.font, emphasis(.traitBold), span)
                        if token == .choice { mark(.backgroundColor, Self.teal.withAlphaComponent(0.05), local) }
                    case .comment:
                        mark(.foregroundColor, UIColor(LD.muted), span)
                        mark(.font, emphasis(.traitItalic), span)
                    case .tag: mark(.foregroundColor, Self.color(0x946800, 0xd6b76b), span)
                    case .value: mark(.foregroundColor, Self.code, span)
                    case .name, .op: mark(.foregroundColor, UIColor(LD.secondary), span)
                    case .open, .close, .escaped: break
                    }
                }
                continue
            }
            if format == "fountain" {
                let style = self.paragraph(body.pointSize * lineHeight)
                if [.action, .dialogue, .lyric, .centered].contains(role) {
                    style.paragraphSpacing = paragraphGap
                }
                switch role {
                case .title, .section:
                    if role == .title { style.alignment = .center }
                    style.minimumLineHeight *= 1.25
                    style.maximumLineHeight = style.minimumLineHeight
                    mark(.font, emphasis(.traitBold, 1.25), local)
                    mark(.foregroundColor, Self.scriptHeading, local)
                case .metadata:
                    mark(.foregroundColor, UIColor(LD.secondary), local)
                case .pageBreak:
                    mark(.foregroundColor, UIColor(LD.muted), local)
                    if !editing { mark(.strikethroughStyle, NSUnderlineStyle.single.rawValue, local) }
                case .scene:
                    mark(.font, emphasis(.traitBold), local)
                    mark(.foregroundColor, Self.scriptHeading, local)
                    if let number = Self.sceneNumber.firstMatch(in: line, range: local)?.range(at: 1) {
                        delimiters(NSRange(location: number.location - 1, length: 1))
                        delimiters(NSRange(location: NSMaxRange(number), length: 1))
                    }
                case .transition:
                    style.alignment = .right
                    mark(.foregroundColor, UIColor(LD.secondary), local)
                case .centered, .credit:
                    style.alignment = .center
                case .cue:
                    style.firstLineHeadIndent = column / 3
                    style.headIndent = column / 3
                    mark(.font, emphasis(.traitBold), local)
                    let name = SpeakerInk.key(line)
                    let hue = speakers[name] ?? SpeakerInk.preferred(name)
                    mark(
                        .foregroundColor, Self.color(SpeakerInk.rgb(hue, dark: false), SpeakerInk.rgb(hue, dark: true)),
                        local)
                    if let suffix = Self.dual.firstMatch(in: line, range: local) {
                        mark(.foregroundColor, UIColor(LD.muted), suffix.range)
                    }
                case .parenthetical:
                    style.firstLineHeadIndent = column / 4
                    style.headIndent = column / 4
                    style.tailIndent = -column * 0.31667
                    mark(.foregroundColor, UIColor(LD.muted), local)
                case .dialogue, .lyric:
                    style.firstLineHeadIndent = column / 6
                    style.headIndent = column / 6
                    style.tailIndent = -column / 4
                    if role == .lyric { mark(.font, emphasis(.traitItalic), local) }
                case .note, .synopsis:
                    mark(.font, emphasis(.traitItalic), local)
                    mark(.foregroundColor, UIColor(LD.muted), local)
                case .action: break
                }
                if script.prefixLength > 0 { delimiters(NSRange(location: 0, length: script.prefixLength)) }
                if role == .centered, let end = line.lastIndex(of: "<") {
                    delimiters(NSRange(location: line[..<end].utf16.count, length: 1))
                }
                mark(.paragraphStyle, style, local)
                for token in Self.scriptInline.matches(in: line, range: local) {
                    let symbol = (line as NSString).substring(with: token.range(at: 1))
                    let content = token.range(at: 2)
                    switch symbol {
                    case "_": mark(.underlineStyle, NSUnderlineStyle.single.rawValue, content)
                    case "*": mark(.font, emphasis(.traitItalic), content)
                    case "**": mark(.font, emphasis(.traitBold), content)
                    default: mark(.font, emphasis([.traitBold, .traitItalic]), content)
                    }
                    delimiters(token.range(at: 1))
                    delimiters(NSRange(location: NSMaxRange(content), length: symbol.count))
                }
                continue
            } else if let title = Self.heading.firstMatch(in: line, range: local) {
                let level = title.range(at: 1).length - 1
                let scales: [CGFloat] = [1.953125, 1.5625, 1.25, 1.125, 1, 1]
                let heading = emphasis(.traitBold, scales[level])
                let height = heading.pointSize * [1.25, 1.3, 1.4, 1.5, 1.5, 1.5][level]
                let style = self.paragraph(height)
                style.paragraphSpacingBefore = heading.pointSize * [0, 0.45, 0.5, 0, 0, 0][level]
                style.paragraphSpacing = heading.pointSize * [0.35, 0.25, 0.15, 0, 0, 0][level]
                mark(.paragraphStyle, style, local)
                mark(.font, heading, local)
                mark(.baselineOffset, (height - heading.lineHeight) / 2, local)
                mark(.foregroundColor, Self.titleColor, local)
                if level < 2 {
                    mark(.kern, heading.pointSize * (level == 0 ? -0.025 : -0.02), local)
                    mark(.underlineStyle, NSUnderlineStyle.single.rawValue, local)
                    mark(.headingUnderline, heading.pointSize * 0.075, local)
                }
                delimiters(title.range)
            } else {
                let style = self.paragraph(height)
                style.paragraphSpacing = paragraphGap
                let quote = line.hasPrefix("> ")
                if quote {
                    style.firstLineHeadIndent = 14
                    style.headIndent = 14
                    mark(.foregroundColor, Self.teal, local)
                    mark(.backgroundColor, Self.teal.withAlphaComponent(0.05), local)
                    mark(.font, emphasis(.traitItalic), local)
                    delimiters(NSRange(location: 0, length: 2))
                }
                let content = NSRange(location: quote ? 2 : 0, length: local.length - (quote ? 2 : 0))
                if let list = Self.list.firstMatch(in: line, range: content) {
                    let task =
                        taskButtons
                        ? decorations.first {
                            $0.kind == .task && $0.range.location == start + NSMaxRange(list.range)
                                && NSMaxRange($0.range) <= start + local.length
                        } : nil
                    layoutList(line as NSString, list: list, task: task, style: style, body: body, mark: mark)
                }
                storage.addAttribute(.paragraphStyle, value: style, range: paragraph)
            }
            let absolute = NSRange(location: start, length: local.length)
            var syntax: [NSRange] = []
            func hide(_ range: NSRange) {
                let part = NSIntersectionRange(range, absolute)
                if part.length > 0 { syntax.append(NSRange(location: part.location - start, length: part.length)) }
            }
            for item in decorations {
                let part = NSIntersectionRange(item.range, absolute)
                guard part.length > 0, NSMaxRange(item.range) <= text.length else { continue }
                let span = NSRange(location: part.location - start, length: part.length)
                switch item.kind {
                case .link:
                    mark(.foregroundColor, Self.teal, span)
                    mark(.underlineStyle, NSUnderlineStyle.single.rawValue, span)
                    if text.character(at: item.range.location) == 91 {
                        var depth = 1
                        var i = item.range.location + 1
                        while i < NSMaxRange(item.range) {
                            let unit = text.character(at: i)
                            if unit == 92 {
                                i += 1
                            } else if unit == 91 {
                                depth += 1
                            } else if unit == 93 {
                                depth -= 1
                                if depth == 0 {
                                    hide(NSRange(location: item.range.location, length: 1))
                                    hide(NSRange(location: i, length: NSMaxRange(item.range) - i))
                                    break
                                }
                            }
                            i += 1
                        }
                    }
                    continue
                case .italic, .bold:
                    storage.enumerateAttribute(.font, in: part) { value, run, _ in
                        guard let current = value as? UIFont else { return }
                        var traits = current.fontDescriptor.symbolicTraits.intersection([.traitBold, .traitItalic])
                        traits.insert(item.kind == .bold ? .traitBold : .traitItalic)
                        storage.addAttribute(
                            .font, value: emphasis(traits, current.pointSize / body.pointSize), range: run)
                    }
                case .strike: mark(.strikethroughStyle, NSUnderlineStyle.single.rawValue, span)
                case .sub, .sup:
                    mark(.font, body.withSize(body.pointSize * 0.8), span)
                    mark(.baselineOffset, body.pointSize * (item.kind == .sub ? -0.2 : 0.45), span)
                case .code:
                    mark(.foregroundColor, Self.code, span)
                    mark(.backgroundColor, Self.code.withAlphaComponent(0.12), span)
                default: continue
                }
                if let width = Int(item.value), width > 0, item.range.length >= 2 * width {
                    hide(NSRange(location: item.range.location, length: width))
                    hide(NSRange(location: NSMaxRange(item.range) - width, length: width))
                }
            }
            for span in syntax { delimiters(span) }
        }
    }

    // Match the writing column's CSS ch units even for proportional fonts.
    // Keep real, selectable source characters and fit their advance to the
    // prefix width. TextKit then hangs only soft wraps at the same position.
    private func layoutList(
        _ line: NSString, list: NSTextCheckingResult, task: EditorMark?, style: NSMutableParagraphStyle,
        body: UIFont, mark: (NSAttributedString.Key, Any, NSRange) -> Void
    ) {
        let ch = ("0" as NSString).size(withAttributes: [.font: body]).width
        style.tabStops = []
        style.defaultTabInterval = 4 * ch
        var columns = 0
        func fitColumns(_ range: NSRange) {
            for index in range.location..<NSMaxRange(range) {
                if line.character(at: index) == 9 {
                    columns += 4 - columns % 4
                } else {
                    let span = NSRange(location: index, length: 1)
                    let width = (line.substring(with: span) as NSString).size(withAttributes: [.font: body]).width
                    mark(.kern, ch - width, span)
                    columns += 1
                }
            }
        }
        guard let task else {
            fitColumns(list.range)
            mark(.foregroundColor, UIColor(LD.muted), list.range)
            style.headIndent += CGFloat(columns) * ch
            return
        }
        let indent = list.range(at: 1)
        fitColumns(indent)
        let end = NSMaxRange(list.range) + task.range.length
        let box = NSRange(location: NSMaxRange(indent), length: end - NSMaxRange(indent))
        let width = (line.substring(with: box) as NSString).size(withAttributes: [.font: body]).width
        mark(.foregroundColor, UIColor.clear, box)
        mark(.kern, (28 - width) / CGFloat(box.length), box)
        mark(.taskMarker, true, box)
        var labelStart = end
        while labelStart < line.length, [9, 32].contains(line.character(at: labelStart)) { labelStart += 1 }
        fitColumns(NSRange(location: end, length: labelStart - end))
        style.headIndent += 28 + CGFloat(columns) * ch
        let height = max(24, body.pointSize * lineHeight)
        style.minimumLineHeight = height
        style.maximumLineHeight = height
        style.paragraphSpacing = max(26 - height, style.paragraphSpacing)
        mark(.baselineOffset, (height - body.lineHeight) / 2 + 3, NSRange(location: 0, length: line.length))
        let label = NSRange(location: labelStart, length: line.length - labelStart)
        guard label.length > 0 else { return }
        mark(.foregroundColor, UIColor(task.value == "x" ? LD.muted : LD.secondary), label)
        if task.value == "x" { mark(.strikethroughStyle, NSUnderlineStyle.single.rawValue, label) }
    }
}
