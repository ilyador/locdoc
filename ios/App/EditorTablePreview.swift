import UIKit

// Keep UTF-16 offsets into TextKit so table edits can use the same replica
// transactions as prose without rewriting untouched cells.
struct EditorGrid {
    struct Cell {
        let text: String
        let offset: Int
        let length: Int
    }
    let rows: [[Cell]]
    let separators: [Cell]

    private struct Line {
        let start: Int
        let end: Int
        let left: Bool
        let right: Bool
        let cells: [Cell]

        // Fill short rows only as far as the requested cell. Preserve surplus
        // fields beyond the Markdown header so adding a column won't expose them.
        func insert(_ column: Int, _ value: String) -> TextEdit {
            if cells.indices.contains(column) {
                return TextEdit(range: NSRange(location: cells[column].offset, length: 0), text: " \(value) | ")
            }
            let gaps = String(repeating: "  |", count: column - cells.count)
            return TextEdit(range: NSRange(location: end, length: 0), text: (right ? "" : " |") + gaps + " \(value) |")
        }
    }
    private let lines: [Line]

    init?(_ source: NSString, range: NSRange) {
        var lines = [Line]()
        var start = range.location
        while start < NSMaxRange(range) {
            let line = source.lineRange(for: NSRange(location: start, length: 0))
            var end = min(NSMaxRange(range), NSMaxRange(line))
            while end > start && [10, 13].contains(source.character(at: end - 1)) { end -= 1 }
            var boundaries = [start - 1]
            var cursor = start
            while cursor < end {
                switch source.character(at: cursor) {
                case 92: cursor += 1
                case 124: boundaries.append(cursor)
                default: break
                }
                cursor += 1
            }
            boundaries.append(end)
            var cells = [Cell]()
            var left = false
            var right = false
            for i in 1..<boundaries.count {
                let from = boundaries[i - 1] + 1
                let span = NSRange(location: from, length: boundaries[i] - from)
                let raw = source.substring(with: span)
                let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty && i == 1 {
                    left = true
                    continue
                }
                if text.isEmpty && i == boundaries.count - 1 {
                    right = true
                    continue
                }
                let leading = raw.prefix(while: { $0 == " " || $0 == "\t" }).utf16.count
                cells.append(
                    Cell(
                        text: text.replacingOccurrences(of: "\\|", with: "|"),
                        offset: from + leading, length: text.utf16.count))
            }
            lines.append(Line(start: start, end: end, left: left, right: right, cells: cells))
            start = NSMaxRange(line)
        }
        guard lines.count >= 2, !lines[0].cells.isEmpty, lines[0].cells.count == lines[1].cells.count else {
            return nil
        }
        separators = lines[1].cells
        guard separators.allSatisfy({ $0.text.range(of: #"^:?-+:?$"#, options: .regularExpression) != nil }) else {
            return nil
        }
        self.lines = lines
        rows = [lines[0].cells] + lines.dropFirst(2).map(\.cells)
    }

    func widths(page: CGFloat) -> [CGFloat] {
        let widths = separators.map { CGFloat($0.text.filter { $0 == "-" }.count) }
        let scale = max(4, 72 / widths.min()!, page / widths.reduce(0, +))
        return widths.map { $0 * scale }
    }

    func addRow() -> [TextEdit] {
        [
            TextEdit(
                range: NSRange(location: lines.last!.end, length: 0),
                text: "\n|" + String(repeating: "  |", count: separators.count))
        ]
    }

    func addColumn() -> [TextEdit] {
        let total = separators.reduce(0) { $0 + $1.text.filter { $0 == "-" }.count }
        let divider = String(repeating: "-", count: Int((Double(total) / Double(separators.count)).rounded()))
        return lines.indices.reversed().map { lines[$0].insert(separators.count, $0 == 1 ? divider : "") }
    }

    func edit(row: Int, column: Int, value: String, source: NSString) -> [TextEdit] {
        let line = lines[row == 0 ? 0 : row + 1]
        let text = value.components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var encoded = ""
        var escaped = false
        for scalar in text.unicodeScalars {
            if scalar == "|" && !escaped { encoded += "\\" }
            encoded.unicodeScalars.append(scalar)
            escaped = scalar == "\\" && !escaped
        }
        guard line.cells.indices.contains(column) else { return text.isEmpty ? [] : [line.insert(column, encoded)] }
        let cell = line.cells[column]
        if cell.text.utf8.elementsEqual(text.utf8) { return [] }
        let span = NSRange(location: cell.offset, length: cell.length)
        if escaped && NSMaxRange(span) < line.end && source.character(at: NSMaxRange(span)) == 124 { encoded += " " }
        if text.isEmpty && column == line.cells.count - 1 && !line.right { encoded += " |" }
        // A partial edit keeps other characters attached to peer cursors.
        let old = source.substring(with: span)
        guard
            let change = EditorProjection().changedText(
                in: old, range: NSRange(location: 0, length: cell.length),
                replacement: encoded, preferred: nil)
        else { return [] }
        var changes = [
            TextEdit(
                range: NSRange(location: cell.offset + change.range.location, length: change.range.length),
                text: change.text)
        ]
        if column == 0 && !line.left {
            changes.append(TextEdit(range: NSRange(location: cell.offset, length: 0), text: "| "))
        }
        return changes
    }

    func command(_ edits: [TextEdit], map: EditorProjection, selection: NSRange) -> EditorCommand? {
        var changes = [TextEdit]()
        var next = selection
        for edit in edits {
            var source = map.source(edit.range)
            guard source.length == edit.range.length else { return nil }
            // Append before any hidden conversation following this table.
            if edit.range.length == 0 && edit.range.location != lines[0].start {
                source.location = map.source(edit.range.location, trailing: false)
            }
            changes.append(TextEdit(range: source, text: edit.text))
            next = EditorProjection.moved(next, by: edit)
        }
        return changes.isEmpty ? nil : EditorCommand(changes: changes, selection: next)
    }

    func resized(_ widths: [CGFloat], map: EditorProjection, selection: NSRange) -> EditorCommand? {
        guard widths.count == separators.count else { return nil }
        var changes = [TextEdit]()
        var next = selection
        var remainingDashes = 5_000_000  // Replica document byte limit.
        for i in separators.indices.reversed() {
            let cell = separators[i]
            guard widths[i].isFinite, widths[i] > 0, widths[i] <= CGFloat(remainingDashes) * 4 else { return nil }
            let dashes = max(3, Int((widths[i] / 4).rounded()))
            remainingDashes -= dashes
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
        let x = gesture.translation(in: window).x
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
final class EditorTablePreview: UIScrollView, UITextFieldDelegate {
    private weak var editor: UITextView?
    private weak var controls: EditorControls?
    private var cells = [[(UIButton, UILabel)]]()
    private var handles = [ColumnHandle]()
    private var actions = [UIButton]()
    private(set) var slots = [EditorMark: UIView]()
    private var original = ""
    private var range = NSRange()
    private var widths = [CGFloat]()
    private var field: UITextField?
    private var acceptedValue = ""
    private var active: (row: Int, column: Int)?
    private var pending: (row: Int, column: Int)?
    private var grid: EditorGrid?
    private var rendered:
        (text: String, range: NSRange, width: CGFloat, style: EditorStyle, editable: Bool, marks: [EditorMark])?
    private let canvas = UIView()
    private var rowWindow = 0..<0
    private var columnWindow = 0..<0
    private var rebuilding = false
    private var large = false
    private let rowHeight: CGFloat = 156

    // A short Markdown row may imply thousands of empty cells. For a large
    // grid only mount a window of controls, keeping the full scroll extent.
    private func visibleCells(_ point: CGPoint, width: CGFloat, rows: Int) -> (Range<Int>, Range<Int>) {
        guard large else { return (0..<rows, widths.indices) }
        let first = min(rows - 1, max(0, Int(point.y / rowHeight) - 2))
        var left = 0
        var x: CGFloat = 0
        while left + 1 < widths.count && x + widths[left] < point.x - width {
            x += widths[left]
            left += 1
        }
        var right = left
        repeat {
            x += widths[right]
            right += 1
        } while right < widths.count && x < point.x + 2 * width
        return (first..<min(rows, first + 8), left..<right)
    }

    // Keep the same first responder through syntax scans, rotation, keyboard
    // layout and collaboration updates. Never reapply a stale field to a peer edit.
    func update(
        _ view: UITextView, mark: EditorMark, style: EditorStyle, controls: EditorControls,
        inline: [EditorMark]
    ) -> Bool {
        let source = view.textStorage.mutableString
        guard NSMaxRange(mark.range) <= source.length else { return false }
        let text = source.substring(with: mark.range)
        if let rendered, rendered.range == mark.range, rendered.width == view.bounds.width,
            rendered.style == style, rendered.editable == view.isEditable, rendered.marks == inline,
            rendered.text.utf8.elementsEqual(text.utf8)
        {
            return true
        }
        guard let grid = EditorGrid(source, range: mark.range) else { return false }
        rendered = (text, mark.range, view.bounds.width, style, view.isEditable, inline)
        editor = view
        self.controls = controls
        range = mark.range
        original = text
        self.grid = grid
        let page = max(1, view.bounds.width - view.textContainerInset.left - view.textContainerInset.right)
        widths = grid.widths(page: page)
        rebuilding = true
        defer { rebuilding = false }
        large = grid.rows.count * widths.count > 1200
        var offset = contentOffset
        if let pending, large {
            offset = CGPoint(x: widths.prefix(pending.column).reduce(0, +), y: CGFloat(pending.row) * rowHeight)
        }
        let maxX = max(0, widths.reduce(0, +) - view.bounds.width)
        offset.x = min(maxX, max(0, offset.x))
        offset.y = large ? min(max(0, CGFloat(grid.rows.count) * rowHeight - 440), max(0, offset.y)) : 0
        (rowWindow, columnWindow) = visibleCells(offset, width: view.bounds.width, rows: grid.rows.count)
        build(grid.rows, separators: grid.separators, style: style, inline: inline, editable: view.isEditable)
        let fullHeight = arrange(widths)
        let height = large ? min(fullHeight, 440) : fullHeight
        let width = min(view.bounds.width, contentSize.width)
        frame = CGRect(x: (view.bounds.width - width) / 2, y: frame.minY, width: width, height: height)
        contentOffset = offset
        if let active, let field {
            if view.isEditable, let cell = button(active), value(active) == acceptedValue {
                place(field, over: cell)
            } else {
                finish()
            }
        }
        if let pending, let cell = button(pending) {
            self.pending = nil
            open(cell)
        }
        return true
    }

    private func build(
        _ rows: [[EditorGrid.Cell]], separators: [EditorGrid.Cell], style: EditorStyle,
        inline: [EditorMark], editable: Bool
    ) {
        canvas.subviews.forEach { $0.removeFromSuperview() }
        if canvas.superview == nil { addSubview(canvas) }
        cells.removeAll()
        handles.removeAll()
        actions.removeAll()
        slots.removeAll()
        let font = (style.base[.font] as? UIFont) ?? .preferredFont(forTextStyle: .body)
        for rowIndex in rowWindow {
            let row = rows[rowIndex]
            var items = [(UIButton, UILabel)]()
            for column in columnWindow {
                let label = UILabel()
                let separator = separators[column].text
                if separator.hasSuffix(":") {
                    label.textAlignment = separator.hasPrefix(":") ? .center : .right
                } else if separator.hasPrefix(":") {
                    label.textAlignment = .left
                }
                label.numberOfLines = 0
                label.textColor = UIColor(LD.text)
                let descriptor = rowIndex == 0 ? font.fontDescriptor.withSymbolicTraits(.traitBold) : nil
                label.font = UIFont(descriptor: descriptor ?? font.fontDescriptor, size: font.pointSize * 0.9)
                let button = UIButton()
                if row.indices.contains(column) {
                    let cell = row[column]
                    let relevant = inline.filter {
                        $0.range.location >= cell.offset && NSMaxRange($0.range) <= cell.offset + cell.length
                    }
                    for image in relevant where image.kind == .image {
                        let slot = TableImageSlot()
                        slots[image] = slot
                        button.addSubview(slot)
                    }
                    render(cell.text, in: label, links: relevant.filter { $0.kind == .link })
                }
                button.tag = rowIndex * widths.count + column
                button.accessibilityLabel = "Row \(rowIndex + 1), column \(column + 1), " + (label.text ?? "")
                button.backgroundColor = UIColor(rowIndex == 0 ? LD.subtle : LD.surface)
                button.layer.borderWidth = 0.5
                button.layer.borderColor = UIColor(LD.line).resolvedColor(with: traitCollection).cgColor
                if editable {
                    button.addTarget(self, action: #selector(open(_:)), for: .touchUpInside)
                } else {
                    button.accessibilityTraits = .staticText
                }
                canvas.addSubview(button)
                canvas.addSubview(label)
                items.append((button, label))
            }
            cells.append(items)
        }
        if editable {
            for i in columnWindow where rowWindow.contains(0) {
                let handle = ColumnHandle()
                handle.accessibilityLabel = "Resize column \(i + 1)"
                handle.change = { [weak self] delta, commit in self?.resize(i, delta: delta, commit: commit) }
                panGestureRecognizer.require(toFail: handle.pan)
                editor?.panGestureRecognizer.require(toFail: handle.pan)
                handles.append(handle)
                canvas.addSubview(handle)
            }
            for name in ["Row", "Column"] {
                var config = UIButton.Configuration.plain()
                config.image = UIImage(systemName: "plus")
                config.preferredSymbolConfigurationForImage = .init(pointSize: 13, weight: .medium)
                config.imagePadding = 5
                config.title = name
                config.baseForegroundColor = UIColor(LD.accent)
                let button = UIButton(configuration: config)
                button.accessibilityLabel = "Add " + name.lowercased()
                button.addAction(
                    UIAction { [weak self] _ in self?.append(column: name == "Column") }, for: .touchUpInside)
                actions.append(button)
                canvas.addSubview(button)
            }
        }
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
        var y = CGFloat(rowWindow.lowerBound) * rowHeight
        let total = sizes.reduce(0, +)
        for row in cells {
            var x = sizes.prefix(columnWindow.lowerBound).reduce(0, +)
            var height: CGFloat = large ? rowHeight : 46
            for (j, cell) in row.enumerated() {
                let i = j + columnWindow.lowerBound
                let width = sizes[i] - 26
                var top: CGFloat = 9
                let images = cell.0.subviews.filter { $0 is TableImageSlot }
                for slot in images {
                    let limit = large ? max(1, 108 / CGFloat(images.count) - 6) : 148
                    slot.frame = CGRect(x: 13, y: top, width: width, height: min(limit, width))
                    top += slot.bounds.height + 6
                }
                let natural = cell.1.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
                let h = large ? max(0, min(natural, rowHeight - top - 9)) : natural
                cell.1.frame = CGRect(x: x + 13, y: y + top, width: width, height: h)
                if !large { height = max(height, top + h + 9) }
                x += sizes[i]
                if y == 0, handles.indices.contains(j) {
                    handles[j].frame = CGRect(x: x - (i == sizes.count - 1 ? 44 : 22), y: 0, width: 44, height: 46)
                    handles[j].accessibilityValue = "\(Int(sizes[i].rounded())) points"
                }
            }
            for (i, cell) in row.enumerated() {
                cell.0.frame = CGRect(
                    x: cell.1.frame.minX - 13, y: y, width: sizes[i + columnWindow.lowerBound], height: height)
            }
            y += height
        }
        if large { y = CGFloat(grid?.rows.count ?? 0) * rowHeight }
        for button in actions { button.frame = CGRect(x: 0, y: y, width: button.sizeThatFits(.zero).width, height: 44) }
        if !actions.isEmpty { y += 44 }
        canvas.frame = CGRect(x: 0, y: 0, width: total, height: y)
        contentSize = canvas.bounds.size
        return y
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if large, !rebuilding, let grid, let rendered, widths.count == grid.separators.count {
            let (rows, columns) = visibleCells(contentOffset, width: bounds.width, rows: grid.rows.count)
            if rows != rowWindow || columns != columnWindow {
                rebuilding = true
                rowWindow = rows
                columnWindow = columns
                build(
                    grid.rows, separators: grid.separators, style: rendered.style, inline: rendered.marks,
                    editable: rendered.editable)
                arrange(widths)
                (editor?.delegate as? EditorSurface.Coordinator)?.schedule()
                rebuilding = false
            }
        }
        var x = bounds.minX
        for button in actions {
            button.frame.origin.x = x
            x += button.bounds.width
        }
    }

    private var current: UITextView? {
        guard let editor, superview === editor, editor.isEditable,
            NSMaxRange(range) <= editor.textStorage.length,
            editor.textStorage.mutableString.substring(with: range).utf8.elementsEqual(original.utf8)
        else { return nil }
        return editor
    }

    private func resize(_ i: Int, delta: CGFloat, commit: Bool) {
        guard let editor = current, let controls, let grid else { return }
        var next = widths
        let borrowed = widths.indices.contains(i + 1) ? widths[i + 1] - 72 : 0
        let gutter = max(0, (editor.bounds.width - widths.reduce(0, +)) / 2)
        let change = max(72 - widths[i], delta + min(gutter, max(0, delta - borrowed)))
        next[i] += change
        if widths.indices.contains(i + 1) { next[i + 1] = max(72, widths[i + 1] - change) }
        if !commit {
            arrange(next)
            return
        }
        arrange(widths)
        guard next != widths,
            let command = grid.resized(next, map: controls.projection, selection: editor.selectedRange)
        else { return }
        controls.submitTable(command, at: range.location)
    }

    private func button(_ position: (row: Int, column: Int)) -> UIButton? {
        guard rowWindow.contains(position.row), columnWindow.contains(position.column) else { return nil }
        return cells[position.row - rowWindow.lowerBound][position.column - columnWindow.lowerBound].0
    }

    private func value(_ position: (row: Int, column: Int)) -> String {
        guard let grid, grid.rows.indices.contains(position.row),
            grid.rows[position.row].indices.contains(position.column)
        else { return "" }
        return grid.rows[position.row][position.column].text
    }

    private func place(_ field: UITextField, over cell: UIButton) {
        field.frame = cell.frame
        bringSubviewToFront(field)
    }

    @objc private func open(_ sender: UIButton) {
        guard current != nil else { return }
        finish()
        let position = (row: sender.tag / widths.count, column: sender.tag % widths.count)
        guard button(position) === sender else { return }
        let label = cells[position.row - rowWindow.lowerBound][position.column - columnWindow.lowerBound].1
        let field = UITextField()
        acceptedValue = value(position)
        field.text = acceptedValue
        field.textColor = UIColor(LD.text)
        field.font = label.font
        field.textAlignment = label.textAlignment
        field.backgroundColor = UIColor(LD.surface)
        field.layer.borderWidth = 1.5
        field.layer.borderColor = UIColor(LD.accent).resolvedColor(with: traitCollection).cgColor
        field.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 10, height: 1))
        field.leftViewMode = .always
        field.rightView = UIView(frame: CGRect(x: 0, y: 0, width: 10, height: 1))
        field.rightViewMode = .always
        field.accessibilityLabel = "Row \(position.row + 1), column \(position.column + 1)"
        field.returnKeyType = .done
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.delegate = self
        field.addTarget(self, action: #selector(changed(_:)), for: .editingChanged)
        active = position
        self.field = field
        addSubview(field)
        place(field, over: sender)
        let start = CGRect(
            origin: field.frame.origin, size: CGSize(width: min(bounds.width, field.bounds.width), height: 46))
        scrollRectToVisible(start, animated: false)
        field.becomeFirstResponder()
        editor?.scrollRectToVisible(convert(start, to: editor), animated: false)
        syncSelection()
    }

    // Keep link, formatting and attachment tools anchored in the cell even
    // when the keyboard belongs to the field instead of the document.
    func textFieldDidChangeSelection(_ textField: UITextField) { syncSelection() }

    private func syncSelection() {
        guard let field, let active, let grid, let editor = current, let selected = field.selectedTextRange,
            grid.rows.indices.contains(active.row), grid.rows[active.row].indices.contains(active.column)
        else { return }
        let cell = grid.rows[active.row][active.column]
        let raw = editor.textStorage.mutableString
        func offset(_ point: UITextPosition) -> Int {
            let target = field.offset(from: field.beginningOfDocument, to: point)
            var i = cell.offset
            for _ in 0..<target where i < cell.offset + cell.length {
                if raw.character(at: i) == 92 && i + 1 < cell.offset + cell.length && raw.character(at: i + 1) == 124 {
                    i += 1
                }
                i += 1
            }
            return i
        }
        let start = offset(selected.start)
        editor.selectedRange = NSRange(location: start, length: max(0, offset(selected.end) - start))
    }

    private func finish() {
        let old = field
        active = nil
        field = nil
        old?.resignFirstResponder()
        old?.removeFromSuperview()
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        guard field === textField else { return }
        changed(textField)
        finish()
    }

    @objc private func changed(_ sender: UITextField) {
        guard field === sender, sender.markedTextRange == nil, let active else { return }
        guard let editor = current, let grid, grid.rows.indices.contains(active.row),
            grid.separators.indices.contains(active.column)
        else {
            finish()
            return
        }
        let edits = grid.edit(
            row: active.row, column: active.column, value: sender.text ?? "",
            source: editor.textStorage.mutableString)
        if !edits.isEmpty && !apply(edits) {
            finish()
            return
        }
        acceptedValue = value(active)
        syncSelection()
    }

    private func append(column: Bool) {
        finish()
        guard let grid, apply(column ? grid.addColumn() : grid.addRow()) else { return }
        pending = column ? (0, grid.separators.count) : (grid.rows.count, 0)
    }

    // Read the accepted text back before the next keyboard event. A refused
    // command or a changed projection must never advance a stale cell offset.
    private func apply(_ edits: [TextEdit]) -> Bool {
        guard let editor = current, let controls, let grid,
            let command = grid.command(edits, map: controls.projection, selection: editor.selectedRange)
        else { return false }
        let expected = NSMutableString(string: original)
        for edit in edits {
            expected.replaceCharacters(
                in: NSRange(location: edit.range.location - range.location, length: edit.range.length),
                with: edit.text)
        }
        controls.submitTable(command, at: range.location)
        let next = NSRange(location: range.location, length: expected.length)
        let source = editor.textStorage.mutableString
        guard NSMaxRange(next) <= source.length,
            source.substring(with: next).utf8.elementsEqual((expected as String).utf8),
            let updated = EditorGrid(source, range: next)
        else { return false }
        range = next
        original = expected as String
        self.grid = updated
        return true
    }
}

private final class TableImageSlot: UIView {}
