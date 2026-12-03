import UIKit

// The table retains its original text and cell offsets. Tapping a preview
// moves into the corresponding source cell, including escaped pipes.
struct EditorGrid {
    struct Cell {
        let text: String
        let offset: Int
        let length: Int
    }
    let rows: [[Cell]]
    let separators: [Cell]

    init?(_ source: NSString, range: NSRange) {
        var lines = [[Cell]]()
        var start = range.location
        while start < NSMaxRange(range) {
            let line = source.lineRange(for: NSRange(location: start, length: 0))
            var boundaries = [start - 1]
            var cursor = start
            while cursor < NSMaxRange(line) {
                switch source.character(at: cursor) {
                case 92: cursor += 1
                case 124: boundaries.append(cursor)
                default: break
                }
                cursor += 1
            }
            boundaries.append(NSMaxRange(line))
            var cells = [Cell]()
            for i in 1..<boundaries.count {
                let from = boundaries[i - 1] + 1
                let span = NSRange(location: from, length: boundaries[i] - from)
                let raw = source.substring(with: span)
                let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty && (i == 1 || i == boundaries.count - 1) { continue }
                let leading = raw.prefix(while: { $0 == " " || $0 == "\t" }).utf16.count
                cells.append(
                    Cell(
                        text: text.replacingOccurrences(of: "\\|", with: "|"), offset: from + leading,
                        length: text.utf16.count))
            }
            lines.append(cells)
            start = NSMaxRange(line)
        }
        guard lines.count >= 2, !lines[0].isEmpty, lines[0].count == lines[1].count else { return nil }
        separators = lines.remove(at: 1)
        guard separators.allSatisfy({ $0.text.range(of: #"^:?-+:?$"#, options: .regularExpression) != nil }) else {
            return nil
        }
        rows = lines
    }
    func resized(_ widths: [CGFloat], map: EditorProjection, selection: NSRange) -> EditorCommand? {
        guard widths.count == separators.count else { return nil }
        var changes = [TextEdit]()
        var next = selection
        for i in separators.indices.reversed() {
            let cell = separators[i]
            guard widths[i].isFinite, widths[i] > 0, widths[i] < 1_000_000 else { return nil }
            let dashes = max(3, Int((widths[i] / 4).rounded()))
            let count = cell.text.filter { $0 == "-" }.count
            if dashes == count { continue }
            let start = cell.offset + (cell.text.hasPrefix(":") ? 1 : 0)
            let visible = NSRange(location: start, length: count)
            let source = map.source(visible)
            guard source.length == visible.length else { return nil }
            let text = String(repeating: "-", count: dashes)
            changes.append(TextEdit(range: source, text: text))
            next = EditorProjection.moved(next, by: TextEdit(range: visible, text: text))
        }
        return changes.isEmpty ? nil : EditorCommand(changes: changes, selection: next)
    }
}

@MainActor
private final class ColumnHandle: UIControl {
    var change: ((CGFloat, Bool) -> Void)?
    lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(drag(_:)))
    override var canBecomeFirstResponder: Bool { true }
    override var keyCommands: [UIKeyCommand]? {
        [
            UIKeyCommand(input: UIKeyCommand.inputLeftArrow, modifierFlags: [], action: #selector(narrow)),
            UIKeyCommand(input: UIKeyCommand.inputRightArrow, modifierFlags: [], action: #selector(widen)),
        ]
    }
    @objc private func narrow() { change?(-16, true) }
    @objc private func widen() { change?(16, true) }
    override func accessibilityIncrement() { widen() }
    override func accessibilityDecrement() { narrow() }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = true
        accessibilityTraits = .adjustable
        let bar = UIView()
        bar.backgroundColor = UIColor(LD.accent).withAlphaComponent(0.35)
        bar.isUserInteractionEnabled = false
        addSubview(bar)
        addGestureRecognizer(pan)
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        subviews.first?.frame = CGRect(x: bounds.midX - 1, y: 6, width: 2, height: bounds.height - 12)
    }

    @objc private func drag(_ gesture: UIPanGestureRecognizer) {
        let x = gesture.translation(in: superview).x
        switch gesture.state {
        case .began: becomeFirstResponder()
        case .changed: change?(x, false)
        case .ended: change?(x, true)
        case .cancelled, .failed: change?(0, false)
        default: break
        }
    }
}

@MainActor
final class EditorTablePreview: UIScrollView {
    private weak var editor: UITextView?
    private weak var controls: EditorControls?
    private var cells = [[(UIButton, UILabel)]]()
    private var handles = [ColumnHandle]()
    private var original = ""
    private var range = NSRange()
    private var widths = [CGFloat]()

    // Fall back to editable source for malformed or exceptionally large tables.
    static func make(
        _ view: UITextView, mark: EditorMark, style: EditorStyle, controls: EditorControls, links: [EditorMark]
    ) -> EditorTablePreview? {
        let source = view.textStorage.mutableString
        guard mark.range.length < 100_000, NSMaxRange(mark.range) <= source.length,
            let grid = EditorGrid(source, range: mark.range), grid.rows.count * grid.separators.count <= 500
        else { return nil }
        let result = EditorTablePreview()
        result.editor = view
        result.controls = controls
        result.range = mark.range
        result.original = source.substring(with: mark.range)
        let width = max(1, view.bounds.width - view.textContainerInset.left - view.textContainerInset.right)
        let weights = grid.separators.map { CGFloat($0.text.filter { $0 == "-" }.count) }
        let total = weights.reduce(0, +)
        let available = max(width, 72 * CGFloat(weights.count))
        result.widths = weights.map { max(28, available * $0 / total) }
        let font = (style.base[.font] as? UIFont) ?? .preferredFont(forTextStyle: .body)
        for (rowIndex, row) in grid.rows.enumerated() {
            var cells = [(UIButton, UILabel)]()
            for column in result.widths.indices {
                let label = UILabel()
                let separator = grid.separators[column].text
                if separator.hasSuffix(":") {
                    label.textAlignment = separator.hasPrefix(":") ? .center : .right
                } else if separator.hasPrefix(":") {
                    label.textAlignment = .left
                }
                label.numberOfLines = 0
                label.textColor = UIColor(LD.text)
                let descriptor = rowIndex == 0 ? font.fontDescriptor.withSymbolicTraits(.traitBold) : nil
                label.font = UIFont(descriptor: descriptor ?? font.fontDescriptor, size: font.pointSize * 0.9)
                let cell = row.indices.contains(column) ? row[column] : nil
                if let cell {
                    let relevant = links.filter {
                        $0.range.location >= cell.offset && NSMaxRange($0.range) <= cell.offset + cell.length
                    }
                    result.render(cell.text, in: label, links: relevant)
                }
                let button = UIButton()
                button.tag = cell?.offset ?? row.last?.offset ?? mark.range.location
                button.accessibilityLabel = "Row \(rowIndex + 1), column \(column + 1), " + (label.text ?? "")
                button.backgroundColor = UIColor(rowIndex == 0 ? LD.subtle : LD.surface)
                button.layer.borderWidth = 0.5
                button.layer.borderColor = UIColor(LD.line).resolvedColor(with: view.traitCollection).cgColor
                button.addTarget(result, action: #selector(open(_:)), for: .touchUpInside)
                result.addSubview(button)
                result.addSubview(label)
                cells.append((button, label))
            }
            result.cells.append(cells)
        }
        if view.isEditable {
            for i in result.widths.indices.dropLast() {
                let handle = ColumnHandle()
                handle.accessibilityLabel = "Resize column \(i + 1)"
                handle.change = { [weak result] delta, commit in result?.resize(i, delta: delta, commit: commit) }
                result.panGestureRecognizer.require(toFail: handle.pan)
                view.panGestureRecognizer.require(toFail: handle.pan)
                result.handles.append(handle)
                result.addSubview(handle)
            }
        }
        let height = result.arrange(result.widths)
        result.frame = CGRect(x: view.textContainerInset.left, y: 0, width: width, height: height)
        return result
    }

    private static let destination = NSAttributedString.Key("locdoc.tableDestination")

    // Carry only inline typography into UILabel. Navigation always uses
    // destinations from the document parser, never attachment or HTML data.
    private func render(_ text: String, in label: UILabel, links: [EditorMark]) {
        if links.isEmpty && !text.contains(where: { "*_~[`".contains($0) }) {
            label.text = text
            return
        }
        guard
            let parsed = try? AttributedString(
                markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        else {
            label.text = text
            return
        }
        let display = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = label.textAlignment
        paragraph.lineSpacing = label.font.pointSize * 0.28
        for run in parsed.runs {
            var traits = label.font.fontDescriptor.symbolicTraits
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.stronglyEmphasized) { traits.insert(.traitBold) }
            if intent.contains(.emphasized) { traits.insert(.traitItalic) }
            let descriptor = label.font.fontDescriptor.withSymbolicTraits(traits) ?? label.font.fontDescriptor
            var attributes: [NSAttributedString.Key: Any] = [
                .font: UIFont(descriptor: descriptor, size: label.font.pointSize),
                .foregroundColor: UIColor(LD.text), .paragraphStyle: paragraph,
            ]
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let url = run.link, let link = links.first(where: { URL(string: $0.value) == url }) {
                attributes[Self.destination] = link.value
                attributes[.foregroundColor] = UIColor(LD.accent)
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            display.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attributes))
        }
        label.attributedText = display
        if !links.isEmpty {
            label.isUserInteractionEnabled = true
            label.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapLabel(_:))))
        }
    }

    @objc private func tapLabel(_ gesture: UITapGestureRecognizer) {
        guard let label = gesture.view as? UILabel, let text = label.attributedText, let editor else { return }
        let storage = NSTextStorage(attributedString: text)
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: label.bounds.size)
        container.lineFragmentPadding = 0
        storage.addLayoutManager(manager)
        manager.addTextContainer(container)
        let point = gesture.location(in: label)
        let glyph = manager.glyphIndex(for: point, in: container)
        if glyph < manager.numberOfGlyphs {
            let index = manager.characterIndexForGlyph(at: glyph)
            if let target = text.attribute(Self.destination, at: index, effectiveRange: nil) as? String {
                let tap = gesture.location(in: editor)
                controls?.link = EditorLinkTarget(
                    raw: target, label: label.text ?? target,
                    point: CGPoint(x: tap.x - editor.bounds.minX, y: tap.y - editor.bounds.minY))
                return
            }
        }
        if let cell = cells.joined().first(where: { $0.1 === label }) { open(cell.0) }
    }

    @discardableResult private func arrange(_ sizes: [CGFloat]) -> CGFloat {
        var y: CGFloat = 0
        let total = sizes.reduce(0, +)
        for row in cells {
            var x: CGFloat = 0
            var height: CGFloat = 46
            for (i, cell) in row.enumerated() {
                let width = sizes[i] - 26
                let h = cell.1.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
                cell.1.frame = CGRect(x: x + 13, y: y + 9, width: width, height: h)
                height = max(height, h + 18)
                x += sizes[i]
                if y == 0, handles.indices.contains(i) {
                    handles[i].frame = CGRect(x: x - 22, y: 0, width: 44, height: 46)
                    handles[i].accessibilityValue = "\(Int((100 * sizes[i] / total).rounded()))%"
                }
            }
            for (i, cell) in row.enumerated() {
                cell.0.frame = CGRect(x: cell.1.frame.minX - 13, y: y, width: sizes[i], height: height)
            }
            y += height
        }
        contentSize = CGSize(width: total, height: y)
        return y
    }

    private var current: UITextView? {
        guard let editor, superview === editor, editor.isEditable,
            NSMaxRange(range) <= editor.textStorage.length,
            editor.textStorage.mutableString.substring(with: range).utf8.elementsEqual(original.utf8)
        else { return nil }
        return editor
    }

    private func resize(_ i: Int, delta: CGFloat, commit: Bool) {
        guard let editor = current, let controls else { return }
        let minimum = min(72, widths[i], widths[i + 1])
        let change = max(minimum - widths[i], min(widths[i + 1] - minimum, delta))
        var next = widths
        next[i] += change
        next[i + 1] -= change
        if !commit {
            arrange(next)
            return
        }
        arrange(widths)
        guard change != 0, let grid = EditorGrid(editor.textStorage.mutableString, range: range),
            let command = grid.resized(next, map: controls.projection, selection: editor.selectedRange)
        else { return }
        controls.submit?(command)
    }

    @objc private func open(_ sender: UIButton) {
        guard let editor = current, sender.tag <= editor.textStorage.length else { return }
        editor.becomeFirstResponder()
        editor.selectedRange = NSRange(location: sender.tag, length: 0)
        editor.scrollRangeToVisible(editor.selectedRange)
    }
}
