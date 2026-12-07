import UIKit

// Keep UTF-16 offsets into TextKit so table edits can use the same replica
// transactions as prose without rewriting untouched cells.
struct EditorGrid {
    struct Cell {
        let text: String
        let offset: Int
        let length: Int
        fileprivate let field: NSRange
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
                        offset: from + leading, length: text.utf16.count, field: span))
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

    static let minimumDashes = 18

    func widths(page: CGFloat, unit: CGFloat) -> [CGFloat] {
        let widths = separators.map { CGFloat($0.text.filter { $0 == "-" }.count) }
        let smallest = widths.min()!
        let minimum = CGFloat(Self.minimumDashes) * unit
        let scale = smallest >= CGFloat(Self.minimumDashes) ? unit : max(minimum / smallest, page / widths.reduce(0, +))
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

    func removeRow(_ row: Int) -> [TextEdit] {
        guard row > 0, rows.indices.contains(row) else { return [] }
        let start = lines[row].end
        return [TextEdit(range: NSRange(location: start, length: lines[row + 1].end - start), text: "")]
    }

    func removeColumn(_ column: Int) -> [TextEdit] {
        guard separators.count > 1, separators.indices.contains(column) else { return [] }
        var edits = [TextEdit]()
        for line in lines.reversed() where line.cells.indices.contains(column) {
            var field = line.cells[column].field
            if line.cells.count == 1 {
                // A short row still needs a visible empty cell to stay a row.
                let empty = (line.left ? "" : "|") + "  " + (line.right ? "" : "|")
                edits.append(TextEdit(range: field, text: empty))
                continue
            }
            // Frame a single survivor on both sides for other Markdown readers.
            let single = separators.count == 2 && line.cells.count == 2
            if single && column == 0 && !line.right {
                let last = line.cells[1]
                edits.append(TextEdit(range: NSRange(location: last.offset + last.length, length: 0), text: " |"))
            }
            // Keep an exposed outer pipe. Remove the following delimiter only
            // when there is also one before the field.
            if field.location > line.start && NSMaxRange(field) < line.end { field.length += 1 }
            edits.append(TextEdit(range: field, text: ""))
            if single && column == 1 && !line.left {
                edits.append(TextEdit(range: NSRange(location: line.cells[0].offset, length: 0), text: "| "))
            }
        }
        return edits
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

    func command(_ edits: [TextEdit], map: EditorProjection, selection: NSRange, removing: Bool = false)
        -> EditorCommand?
    {
        var changes = [TextEdit]()
        var next = selection
        for edit in edits {
            var source = map.source(edit.range)
            if removing && source.length != edit.range.length {
                // Delete only visible runs. Leave conversation items in the
                // replica, where the normal command validation also checks
                // that their new placement still parses as a conversation.
                var end = NSMaxRange(edit.range)
                for (offset, _) in map.markers(in: edit.range).reversed()
                where offset > edit.range.location && offset < end {
                    let run = map.source(NSRange(location: offset, length: end - offset))
                    changes.append(TextEdit(range: run, text: ""))
                    end = offset
                }
                source = map.source(NSRange(location: edit.range.location, length: end - edit.range.location))
            } else if source.length != edit.range.length {
                return nil
            }
            // Append before any hidden conversation following this table.
            if edit.range.length == 0 && edit.range.location != lines[0].start {
                source.location = map.source(edit.range.location, trailing: false)
            }
            changes.append(TextEdit(range: source, text: edit.text))
            next = EditorProjection.moved(next, by: edit)
        }
        return changes.isEmpty ? nil : EditorCommand(changes: changes, selection: next)
    }

    func resized(_ widths: [CGFloat], unit: CGFloat, map: EditorProjection, selection: NSRange) -> EditorCommand? {
        guard widths.count == separators.count else { return nil }
        var changes = [TextEdit]()
        var next = selection
        var remainingDashes = 5_000_000  // Replica document byte limit.
        for i in separators.indices.reversed() {
            let cell = separators[i]
            guard widths[i].isFinite, widths[i] > 0, widths[i] <= CGFloat(remainingDashes) * unit else { return nil }
            let dashes = max(Self.minimumDashes, Int((widths[i] / unit).rounded()))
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

// Keep inline delimiters and destinations outside the editable text. The
// displayed runs stay stable during typing, including IME composition. The
// normal Markdown parser renders newly typed formatting when editing ends.
struct CellDraft {
    private struct Part {
        var text: String
        let visible: Bool
    }
    private var parts: [Part]
    var source: String { parts.map(\.text).joined() }
    var text: String { parts.filter(\.visible).map(\.text).joined() }

    init(_ source: String) {
        if source.isEmpty {
            parts = [Part(text: "", visible: true)]
            return
        }
        let raw = source as NSString
        var hidden = [NSRange]()
        // Prefix ordinary prose so a cell starting with # or - stays inline.
        for mark in (try? EditorMark.parse("x " + source)) ?? [] {
            let a = mark.range.location - 2
            let b = NSMaxRange(mark.range) - 2
            guard a >= 0, b <= raw.length else { continue }
            switch mark.kind {
            case .italic, .bold, .strike, .code, .sub, .sup:
                guard let n = Int(mark.value), b - a >= 2 * n else { continue }
                hidden.append(NSRange(location: a, length: n))
                hidden.append(NSRange(location: b - n, length: n))
            case .link, .image:
                let bracket = a + (mark.kind == .image ? 1 : 0)
                guard bracket < b, raw.character(at: bracket) == 91 else { continue }
                var depth = 1
                var i = bracket + 1
                while i < b {
                    let unit = raw.character(at: i)
                    if unit == 92 {
                        i += 1
                    } else if unit == 91 {
                        depth += 1
                    } else if unit == 93 {
                        depth -= 1
                        if depth == 0 {
                            hidden.append(NSRange(location: a, length: bracket + 1 - a))
                            hidden.append(NSRange(location: i, length: b - i))
                            break
                        }
                    }
                    i += 1
                }
            default: break
            }
        }
        var cursor = 0
        var pieces = [Part]()
        for span in hidden.sorted(by: { $0.location < $1.location }) where span.location >= cursor {
            if span.location > cursor {
                pieces.append(
                    Part(
                        text: raw.substring(with: NSRange(location: cursor, length: span.location - cursor)),
                        visible: true))
            }
            pieces.append(Part(text: raw.substring(with: span), visible: false))
            cursor = NSMaxRange(span)
        }
        if cursor < raw.length || pieces.isEmpty {
            pieces.append(Part(text: raw.substring(from: cursor), visible: true))
        }
        if !pieces.contains(where: \.visible) { pieces.append(Part(text: "", visible: true)) }
        parts = pieces
    }

    func sourceOffset(_ offset: Int, trailing: Bool) -> Int {
        var left = offset
        var start = 0
        var end = 0
        for part in parts {
            let length = part.text.utf16.count
            if part.visible {
                end = start + length
                if left < length || (left == length && !trailing) { return start + left }
                left -= length
            }
            start += length
        }
        return end
    }

    mutating func replace(with replacement: String, preferred: NSRange?) {
        let previous = text
        guard
            let edit = EditorProjection().changedText(
                in: previous, range: NSRange(location: 0, length: previous.utf16.count),
                replacement: replacement, preferred: preferred)
        else { return }
        var cursor = 0
        var inserted = false
        for i in parts.indices where parts[i].visible {
            let value = parts[i].text as NSString
            let start = max(0, min(value.length, edit.range.location - cursor))
            let end = max(start, min(value.length, NSMaxRange(edit.range) - cursor))
            let insert =
                !inserted && edit.range.location <= cursor + value.length
                && (edit.range.length == 0 || end > start)
            if insert || end > start {
                parts[i].text = value.replacingCharacters(
                    in: NSRange(location: start, length: end - start),
                    with: insert ? edit.text : "")
                inserted = inserted || insert
            }
            cursor += value.length
        }
    }
}

// The header stays first. Row IDs are always source indices, including for
// equal values and empty cells. The view never submits a sort to the replica.
struct TableSort: Equatable, Sendable {
    private(set) var column: Int?
    private(set) var descending = false

    mutating func cycle(_ index: Int) {
        if column != index {
            column = index
            descending = false
        } else if !descending {
            descending = true
        } else {
            column = nil
            descending = false
        }
    }

    func moved(to index: Int) -> TableSort {
        var copy = self
        copy.column = index
        return copy
    }

    mutating func removedColumn(_ index: Int) {
        guard let column else { return }
        if column == index { self = TableSort() } else if column > index { self.column = column - 1 }
    }

    func order(count: Int, cancellable: Bool = false, value: (Int, Int) -> String) -> [Int] {
        guard let column, count > 1 else { return Array(0..<count) }
        var filled = [(row: Int, text: String, number: Double?)]()
        var empty = [Int]()
        for row in 1..<count {
            if cancellable, row.isMultiple(of: 1024), Task.isCancelled { return [] }
            let text = value(row, column).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty {
                empty.append(row)
            } else {
                let number =
                    text.utf8.allSatisfy { (48...57).contains($0) || $0 == 43 || $0 == 45 || $0 == 46 }
                    ? Double(text) : nil
                filled.append((row, text, number?.isFinite == true ? number : nil))
            }
        }
        let locale = Locale.current
        filled.sort { a, b in
            let comparison: ComparisonResult
            switch (a.number, b.number) {
            case let (left?, right?):
                comparison = left == right ? .orderedSame : (left < right ? .orderedAscending : .orderedDescending)
            case (.some, nil): comparison = .orderedAscending
            case (nil, .some): comparison = .orderedDescending
            case (nil, nil):
                comparison = a.text.compare(
                    b.text, options: [.numeric, .caseInsensitive, .diacriticInsensitive], locale: locale)
            }
            if comparison == .orderedSame { return a.row < b.row }
            return comparison == (descending ? .orderedDescending : .orderedAscending)
        }
        return [0] + filled.map(\.row) + empty
    }
}

// The same two arrows stay in place as the direction changes. A tap
// sorts, while the table's pan recognizer can claim a horizontal drag.
@MainActor
final class TableSortButton: UIButton {
    let ascending = UIImageView()
    let descending = UIImageView()
    var reservedWidth: CGFloat = 44
    var textBounds = CGRect.null

    override init(frame: CGRect) {
        super.init(frame: frame)
        let style = UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        ascending.image = UIImage(systemName: "arrow.up", withConfiguration: style)
        descending.image = UIImage(systemName: "arrow.down", withConfiguration: style)
        for arrow in [ascending, descending] {
            arrow.contentMode = .scaleAspectFit
            addSubview(arrow)
        }
    }

    required init?(coder: NSCoder) { nil }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.55 : 1 }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let x = bounds.maxX - reservedWidth / 2
        ascending.frame = CGRect(x: x - 10, y: bounds.midY - 8, width: 10, height: 16)
        descending.frame = CGRect(x: x, y: bounds.midY - 8, width: 10, height: 16)
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        // Keep the full tap area above and below short text, even when a
        // narrow header needs part of the leading edge for its editable label.
        if textBounds.contains(point) {
            return false
        }
        return super.point(inside: point, with: event)
    }
}

extension TableSort {
    @MainActor func configure(_ button: TableSortButton, column index: Int, name: String) {
        let selected = column == index
        let muted = UIColor(LD.muted).withAlphaComponent(0.55)
        button.ascending.tintColor = selected && !descending ? UIColor(LD.accent) : muted
        button.descending.tintColor = selected && descending ? UIColor(LD.accent) : muted
        let label = name.isEmpty ? "column \(index + 1)" : name
        button.accessibilityLabel =
            selected && descending
            ? "Restore original order" : "Sort \(label) " + (selected ? "descending" : "ascending")
        button.accessibilityValue = selected ? (descending ? "Descending" : "Ascending") : nil
        button.tag = index
    }
}

@MainActor
private final class ColumnHandle: UIControl {
    var change: ((CGFloat) -> Void)?

    // Keep the adjustable accessibility element. Direct touches go through
    // to the sort button, whose horizontal drags resize this same column.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }
    override var canBecomeFirstResponder: Bool { true }
    override var keyCommands: [UIKeyCommand]? {
        [
            UIKeyCommand(input: UIKeyCommand.inputLeftArrow, modifierFlags: [], action: #selector(narrow)),
            UIKeyCommand(input: UIKeyCommand.inputRightArrow, modifierFlags: [], action: #selector(widen)),
        ]
    }
    @objc private func narrow() { change?(-4) }
    @objc private func widen() { change?(4) }
    override func accessibilityIncrement() { widen() }
    override func accessibilityDecrement() { narrow() }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = true
        accessibilityTraits = .adjustable
        let bar = UIView()
        bar.backgroundColor = UIColor(LD.muted).withAlphaComponent(0.5)
        bar.layer.cornerRadius = 2
        bar.isUserInteractionEnabled = false
        addSubview(bar)
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        subviews.first?.frame = CGRect(
            x: bounds.maxX - 3, y: 13, width: 3, height: bounds.height - 26)
    }

}

// Attach one recognizer to the persistent scroll view. A blur, sort or
// viewport repaint may replace every header while the finger is still down.
@MainActor
private final class ColumnDrag: NSObject, UIGestureRecognizerDelegate {
    weak var table: EditorTablePreview?
    private var candidate: Int?
    private(set) var column: Int?
    private var startOffset: CGFloat = 0
    private var travel: CGFloat = 0
    private var panTask: Task<Void, Never>?
    private lazy var gesture = UIPanGestureRecognizer(target: self, action: #selector(drag(_:)))

    func install(_ table: EditorTablePreview, editor: UITextView) {
        guard self.table == nil else { return }
        self.table = table
        gesture.maximumNumberOfTouches = 1
        gesture.delegate = self
        table.addGestureRecognizer(gesture)
        table.panGestureRecognizer.require(toFail: gesture)
        editor.panGestureRecognizer.require(toFail: gesture)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let table else { return false }
        candidate = table.divider(at: touch.location(in: table))
        return candidate != nil
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        let motion = gesture.translation(in: table?.window)
        return candidate != nil && abs(motion.x) > abs(motion.y)
    }

    @objc private func drag(_ gesture: UIPanGestureRecognizer) {
        guard let table else {
            cancel()
            return
        }
        switch gesture.state {
        case .began:
            guard let candidate else { return }
            column = candidate
            startOffset = table.contentOffset.x
            travel = 0
            table.beginResize()
            preview()
            panTask = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                    guard self?.column != nil else { return }
                    self?.advance()
                }
            }
        case .changed: preview()
        case .ended:
            guard let column else { return }
            let delta = gesture.translation(in: table.window).x + travel
            stop()
            table.resize(column, delta: delta, commit: true)
        case .cancelled, .failed: cancel()
        default: break
        }
    }

    private func advance() {
        guard let table, let pane = table.superview, table.window != nil else {
            cancel()
            return
        }
        let point = gesture.location(in: pane)
        let edge: CGFloat = 32
        let dx = gesture.translation(in: table.window).x
        let right = max(0, edge - (pane.bounds.maxX - point.x))
        let left = max(0, edge - (point.x - pane.bounds.minX))
        let step = min(7, right / 4) - min(7, left / 4)
        guard step != 0 else { return }
        if step > 0 && dx > 0 {
            travel += step
        } else if step < 0 {
            travel = max(-startOffset, travel + step)
        } else {
            return
        }
        preview()
    }

    private func preview() {
        guard let table, let column else { return }
        table.resize(column, delta: gesture.translation(in: table.window).x + travel, commit: false)
        table.contentOffset.x = min(max(0, table.contentSize.width - table.bounds.width), max(0, startOffset + travel))
    }

    private func stop() {
        panTask?.cancel()
        panTask = nil
        column = nil
        candidate = nil
    }

    func cancel() {
        guard column != nil else { return }
        stop()
        table?.restoreWidths(offset: startOffset)
    }
}

// Lives in the editor toolbar so even a wide or deeply scrolled table
// keeps both pairs of actions within reach.
@MainActor
final class TableActionBar: UIView {
    private(set) var buttons = [UIButton]()
    private var labels = [UILabel]()
    private let divider = UIView()

    func add(_ button: UIButton, title: String) {
        if buttons.isEmpty {
            divider.backgroundColor = UIColor(LD.line)
            addSubview(divider)
        }
        if buttons.count.isMultiple(of: 2) {
            let label = UILabel()
            label.text = title
            label.font = .preferredFont(forTextStyle: .subheadline)
            label.adjustsFontForContentSizeCategory = true
            label.adjustsFontSizeToFitWidth = true
            label.textColor = UIColor(LD.secondary)
            labels.append(label)
            addSubview(label)
        }
        buttons.append(button)
        addSubview(button)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard buttons.count == 4 else { return }
        let target: CGFloat = 44
        let labelGap: CGFloat = 8
        let fixed = target * CGFloat(buttons.count) + labelGap * CGFloat(labels.count)
        let natural = labels.map { ceil($0.intrinsicContentSize.width) }
        let total = natural.reduce(0, +)
        let available = max(0, bounds.width - fixed - 16)
        let gap = min(16, max(4, (available - total) / 2))
        let scale = min(1, max(0, available - 2 * gap) / max(1, total))
        let sizes = natural.map { floor($0 * scale) }
        var x = floor((bounds.width - sizes.reduce(0, +) - fixed - 2 * gap) / 2)
        for i in labels.indices {
            if i == 1 {
                x += gap
                divider.frame = CGRect(x: x, y: bounds.midY - 10, width: 1, height: 20)
                x += gap
            }
            labels[i].frame = CGRect(x: x, y: 0, width: sizes[i], height: bounds.height)
            x += sizes[i] + labelGap
            for button in buttons[(2 * i)...(2 * i + 1)] {
                button.frame = CGRect(x: x, y: bounds.midY - target / 2, width: target, height: target)
                x += target
            }
        }
    }
}

@MainActor
final class EditorTablePreview: UIScrollView, UITextViewDelegate {
    private weak var editor: UITextView?
    private weak var controls: EditorControls?
    private var cells = [[(UIButton, UILabel)]]()
    private var handles = [ColumnHandle]()
    private let drag = ColumnDrag()
    private enum Action: Int, CaseIterable {
        case removeRow, addRow, removeColumn, addColumn

        var column: Bool { self == .addColumn || self == .removeColumn }
        var removes: Bool { self == .removeRow || self == .removeColumn }
        var title: String { column ? "Column" : "Row" }
    }
    private let bar = TableActionBar()
    private var selected: (row: Int, column: Int)?
    private var pressed: Action?
    private var sortButtons = [TableSortButton]()
    var sort = TableSort()
    var onSort: ((TableSort) -> Void)?
    var ownsTableBar: Bool { selected != nil && controls?.tableBar === bar }
    var sortedSeparator: Int? {
        guard let grid, let column = sort.column, grid.separators.indices.contains(column) else { return nil }
        return grid.separators[column].offset
    }
    private var order = [Int]()
    private(set) var slots = [EditorMark: UIView]()
    private var original = ""
    private var range = NSRange()
    private var widths = [CGFloat]()
    // Widths in the document stay the drag baseline. TextKit can request
    // several repaints before the user lifts their finger or a commit lands.
    private var preview: [CGFloat]?
    private var bodyFont = UIFont.preferredFont(forTextStyle: .body)
    private var unit: CGFloat = 1
    private var padding: CGFloat { unit * 3 + 1 }
    private var field: UITextView?
    private var draft = CellDraft("")
    private var preferred: NSRange?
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
        inline: [EditorMark], restoring: [Int: TableSort]? = nil
    ) -> Bool {
        let source = view.textStorage.mutableString
        guard NSMaxRange(mark.range) <= source.length else { return false }
        let text = source.substring(with: mark.range)
        if restoring == nil, let rendered, rendered.range == mark.range, rendered.width == view.bounds.width,
            rendered.style == style, rendered.editable == view.isEditable, rendered.marks == inline,
            rendered.text.utf8.elementsEqual(text.utf8)
        {
            return true
        }
        // A syntax scan can finish as the keyboard closes. Keep the pending
        // drag alive across that repaint, but cancel on conflicting edits.
        if mark.range != range || !original.utf8.elementsEqual(text.utf8) || !view.isEditable
            || rendered?.style != style || rendered?.width != view.bounds.width
        {
            drag.cancel()
            preview = nil
        }
        if !view.isEditable || !original.utf8.elementsEqual(text.utf8) { clearSelection() }
        drag.install(self, editor: view)
        guard let grid = EditorGrid(source, range: mark.range) else { return false }
        if let restoring {
            sort = TableSort()
            for (index, separator) in grid.separators.enumerated() {
                if let previous = restoring[separator.offset] {
                    sort = previous.moved(to: index)
                    break
                }
            }
        }
        rendered = (text, mark.range, view.bounds.width, style, view.isEditable, inline)
        editor = view
        self.controls = controls
        range = mark.range
        original = text
        self.grid = grid
        let page = max(1, view.bounds.width - view.textContainerInset.left - view.textContainerInset.right)
        let font = (style.base[.font] as? UIFont) ?? .preferredFont(forTextStyle: .body)
        bodyFont = UIFont(descriptor: font.fontDescriptor, size: font.pointSize * 0.9)
        // A Markdown separator dash stores half a zero advance on both platforms.
        unit = ("0" as NSString).size(withAttributes: [.font: bodyFont]).width / 2
        widths = grid.widths(page: page, unit: unit)
        rebuilding = true
        defer { rebuilding = false }
        if restoring != nil || active == nil || order.count != grid.rows.count { order = orderedRows(grid) }
        large = grid.rows.count * widths.count > 1200
        var offset = contentOffset
        if let pending, large {
            offset = CGPoint(
                x: widths.prefix(pending.column).reduce(0, +),
                y: CGFloat(order.firstIndex(of: pending.row) ?? pending.row) * rowHeight)
        }
        let displayed = preview ?? widths
        let maxX = max(0, displayed.reduce(0, +) - view.bounds.width)
        offset.x = min(maxX, max(0, offset.x))
        offset.y = large ? min(max(0, CGFloat(grid.rows.count) * rowHeight - 440), max(0, offset.y)) : 0
        (rowWindow, columnWindow) = visibleCells(offset, width: view.bounds.width, rows: grid.rows.count)
        build(grid.rows, separators: grid.separators, style: style, inline: inline, editable: view.isEditable)
        let fullHeight = arrange(displayed)
        let height = large ? min(fullHeight, 440) : fullHeight
        let width = min(view.bounds.width, contentSize.width)
        frame = CGRect(
            x: leading(width, in: view), y: frame.minY, width: width, height: height
        )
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
        for item in canvas.subviews { item.removeFromSuperview() }
        if canvas.superview == nil { addSubview(canvas) }
        cells.removeAll()
        handles.removeAll()
        sortButtons.removeAll()
        slots.removeAll()
        for visual in rowWindow {
            let rowIndex = order[visual]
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
                label.lineBreakMode = .byWordWrapping
                label.textColor = UIColor(LD.text)
                let descriptor = rowIndex == 0 ? bodyFont.fontDescriptor.withSymbolicTraits(.traitBold) : nil
                label.font = descriptor.map { UIFont(descriptor: $0, size: bodyFont.pointSize) } ?? bodyFont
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
                button.accessibilityLabel = "Row \(visual + 1), column \(column + 1), " + (label.text ?? "")
                button.backgroundColor = UIColor(rowIndex == 0 ? LD.subtle : LD.surface)
                button.layer.borderWidth = 0.5
                button.layer.borderColor = UIColor(LD.line).resolvedColor(with: traitCollection).cgColor
                if editable {
                    button.addTarget(self, action: #selector(tapped(_:event:)), for: .touchUpInside)
                } else {
                    button.accessibilityTraits = .staticText
                }
                canvas.addSubview(button)
                canvas.addSubview(label)
                if rowIndex == 0 {
                    let control = TableSortButton()
                    sort.configure(control, column: column, name: label.text ?? "")
                    control.addTarget(self, action: #selector(sortColumn(_:)), for: .touchUpInside)
                    canvas.addSubview(control)
                    sortButtons.append(control)
                }
                items.append((button, label))
            }
            cells.append(items)
        }
        if editable {
            for i in columnWindow where rowWindow.contains(0) {
                let handle = ColumnHandle()
                handle.accessibilityLabel = "Resize column \(i + 1)"
                handle.change = { [weak self] steps in
                    guard let self else { return }
                    resize(i, delta: steps * unit, commit: true)
                }
                handles.append(handle)
                canvas.addSubview(handle)
            }
            showSelection()
        }
    }

    private func installActions() {
        for action in Action.allCases {
            var config = UIButton.Configuration.plain()
            config.image = UIImage(systemName: action.removes ? "minus" : "plus")
            config.preferredSymbolConfigurationForImage = .init(pointSize: 12, weight: .semibold)
            config.contentInsets = .init(top: 0, leading: 3, bottom: 0, trailing: 3)
            config.background.backgroundColor = UIColor(LD.subtle)
            config.background.backgroundInsets = .init(top: 5, leading: 2, bottom: 5, trailing: 2)
            config.background.cornerRadius = 8
            config.baseForegroundColor = UIColor(action.removes ? LD.secondary : LD.accent)
            let button = UIButton(configuration: config)
            button.accessibilityLabel = (action.removes ? "Remove " : "Add ") + action.title.lowercased()
            if action.removes {
                button.addAction(
                    UIAction { [weak self] _ in
                        self?.pressed = action
                        self?.showSelection()
                    }, for: [.touchDown, .touchDragEnter])
                button.addAction(
                    UIAction { [weak self] _ in
                        self?.pressed = nil
                        self?.showSelection()
                    }, for: [.touchCancel, .touchDragExit, .touchUpOutside])
            }
            button.addAction(
                UIAction { [weak self] _ in
                    guard let self else { return }
                    pressed = nil
                    guard controls?.tableBar === bar, selected != nil, pending == nil, current != nil,
                        field?.markedTextRange == nil
                    else { return }
                    if action.removes { remove(column: action.column) } else { append(column: action.column) }
                }, for: .touchUpInside)
            bar.add(button, title: action.title)
        }
    }

    func clearSelection() {
        guard selected != nil || pressed != nil else { return }
        selected = nil
        pending = nil
        pressed = nil
        showSelection()
    }

    private func showSelection() {
        if selected != nil {
            if bar.buttons.isEmpty { installActions() }
            if controls?.tableBar !== bar { controls?.tableBar = bar }
        } else if controls?.tableBar === bar {
            controls?.tableBar = nil
        }
        for action in Action.allCases where action.removes && !bar.buttons.isEmpty {
            let control = bar.buttons[action.rawValue]
            control.isEnabled = selected.map { action.column ? widths.count > 1 : $0.row > 0 } ?? false
        }
        guard !widths.isEmpty else { return }
        for (cell, _) in cells.joined() {
            let row = cell.tag / widths.count
            let column = cell.tag % widths.count
            let chosen = selected?.row == row && selected?.column == column
            let removing =
                pressed == .removeRow && selected?.row == row
                || pressed == .removeColumn && selected?.column == column
            cell.backgroundColor =
                removing
                ? UIColor.systemRed.withAlphaComponent(0.15)
                : UIColor(row == 0 ? LD.subtle : LD.surface)
            cell.layer.borderWidth = chosen ? 1 : 0.5
            let border = removing ? UIColor.systemRed : UIColor(chosen ? LD.accent : LD.line)
            cell.layer.borderColor = border.resolvedColor(with: traitCollection).cgColor
        }
    }

    private func orderedRows(_ grid: EditorGrid) -> [Int] {
        if let column = sort.column, !grid.separators.indices.contains(column) {
            sort = TableSort()
            onSort?(sort)
        }
        return sort.order(count: grid.rows.count) { row, column in
            guard grid.rows[row].indices.contains(column) else { return "" }
            let text = grid.rows[row][column].text
            guard text.contains(where: { "*_~[`".contains($0) }),
                let parsed = try? AttributedString(
                    markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
            else { return text }
            return String(parsed.characters)
        }
    }

    @objc private func sortColumn(_ sender: TableSortButton) {
        guard sortButtons.contains(sender), let rendered, let grid, grid.rows.count == order.count else { return }
        finish()
        sort.cycle(sender.tag)
        onSort?(sort)
        reorder(grid, rendered.style, rendered.marks, rendered.editable)
    }

    private func reorder(_ grid: EditorGrid, _ style: EditorStyle, _ inline: [EditorMark], _ editable: Bool) {
        order = orderedRows(grid)
        build(grid.rows, separators: grid.separators, style: style, inline: inline, editable: editable)
        arrange(widths)
        (editor?.delegate as? EditorSurface.Coordinator)?.schedule()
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
        if let cell = cells.joined().first(where: { $0.1 === label }) {
            open(cell.0)
            if let field { placeCaret(gesture.location(in: field)) }
        }
    }

    @discardableResult private func arrange(_ sizes: [CGFloat]) -> CGFloat {
        var y = CGFloat(rowWindow.lowerBound) * rowHeight
        let total = sizes.reduce(0, +)
        for row in cells {
            var x = sizes.prefix(columnWindow.lowerBound).reduce(0, +)
            let header = y == 0
            var height: CGFloat = large ? rowHeight : 46
            for (j, cell) in row.enumerated() {
                let i = j + columnWindow.lowerBound
                let reserve: CGFloat = header ? min(44, max(32, sizes[i] * 0.4)) : padding
                let inset = header ? min(padding, sizes[i] * 0.09) : padding
                let width = max(1, sizes[i] - inset - reserve)
                let line = cell.1.font.lineHeight
                var top: CGFloat = header ? max(9, (46 - line) / 2) : 9
                cell.0.frame.origin = CGPoint(x: x, y: y)
                let images = cell.0.subviews.filter { $0 is TableImageSlot }
                for slot in images {
                    let limit = large ? max(1, 108 / CGFloat(images.count) - 6) : 148
                    slot.frame = CGRect(x: inset, y: top, width: width, height: min(limit, width))
                    top += slot.bounds.height + 6
                }
                let size = CGSize(width: width, height: .greatestFiniteMagnitude)
                let editing = active.map { $0.row * widths.count + $0.column == cell.0.tag } ?? false
                let natural = editing ? (field?.sizeThatFits(size).height ?? 0) : cell.1.sizeThatFits(size).height
                let h = large ? max(0, min(natural, rowHeight - top - 9)) : natural
                cell.1.frame = CGRect(x: x + inset, y: y + top, width: width, height: h)
                if !large { height = max(height, top + h + 9) }
                x += sizes[i]
                if header {
                    let button = sortButtons[j]
                    button.reservedWidth = reserve
                    button.frame = CGRect(x: x - 44, y: top + line / 2 - 22, width: 44, height: 44)
                    button.textBounds = cell.1.frame.offsetBy(dx: -button.frame.minX, dy: -button.frame.minY)
                    button.setNeedsLayout()
                    if handles.indices.contains(j) {
                        handles[j].frame = button.frame
                        handles[j].accessibilityValue = "\(Int(sizes[i].rounded())) points"
                    }
                }
            }
            for (i, cell) in row.enumerated() {
                cell.0.frame.size = CGSize(width: sizes[i + columnWindow.lowerBound], height: height)
            }
            y += height
        }
        if large { y = CGFloat(grid?.rows.count ?? 0) * rowHeight }
        canvas.frame = CGRect(x: 0, y: 0, width: total, height: y)
        contentSize = canvas.bounds.size
        return y
    }

    // UIKit otherwise lets a cell button keep a slow swipe as a tap.
    // That opens the keyboard and scrolls back to the cell's leading edge.
    override func touchesShouldCancel(in view: UIView) -> Bool {
        view is UIButton || view is ColumnHandle || super.touchesShouldCancel(in: view)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if large, !rebuilding, preview == nil, drag.column == nil, let grid, let rendered,
            widths.count == grid.separators.count,
            order.count == grid.rows.count
        {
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
    }

    private var current: UITextView? {
        guard let editor, superview === editor, editor.isEditable,
            NSMaxRange(range) <= editor.textStorage.length,
            editor.textStorage.mutableString.substring(with: range).utf8.elementsEqual(original.utf8)
        else { return nil }
        return editor
    }

    // Start at the text margin. After using half the trailing gutter, let
    // both margins shrink until the table reaches the edges of the pane.
    private func leading(_ width: CGFloat, in view: UITextView) -> CGFloat {
        let gutter = view.textContainerInset.left
        let threshold = view.bounds.width - view.textContainerInset.right - gutter / 2
        return gutter - min(gutter, max(0, (width - threshold) * 2 / 3))
    }

    // Header taps sort and horizontal drags resize. Every body swipe,
    // including one directly on a divider, belongs to the scroll view.
    func divider(at point: CGPoint) -> Int? {
        guard current != nil, rowWindow.contains(0), let header = cells.first,
            let first = header.first, point.y >= first.0.frame.minY, point.y < first.0.frame.maxY
        else { return nil }
        if let index = sortButtons.firstIndex(where: { $0.point(inside: $0.convert(point, from: canvas), with: nil) }) {
            return columnWindow.lowerBound + index
        }
        guard let index = header.firstIndex(where: { abs(point.x - $0.0.frame.maxX) <= 12 }) else { return nil }
        return columnWindow.lowerBound + index
    }

    fileprivate func beginResize() {
        field?.resignFirstResponder()
        editor?.resignFirstResponder()
    }

    override func willMove(toSuperview newSuperview: UIView?) {
        if newSuperview == nil {
            drag.cancel()
            clearSelection()
        }
        super.willMove(toSuperview: newSuperview)
    }

    private func previewWidths(_ sizes: [CGFloat]?, in editor: UITextView) {
        guard preview != sizes else { return }
        preview = sizes
        let oldHeight = bounds.height
        let fullHeight = arrange(sizes ?? widths)
        let height = large ? min(fullHeight, 440) : fullHeight
        let width = min(editor.bounds.width, contentSize.width)
        frame = CGRect(x: leading(width, in: editor), y: frame.minY, width: width, height: height)
        if !large && contentOffset.y != 0 { contentOffset.y = 0 }
        if height != oldHeight {
            // Reflow the following paragraph along with the wrapping cells.
            (editor.delegate as? EditorSurface.Coordinator)?.invalidate()
        }
    }

    fileprivate func restoreWidths(offset: CGFloat) {
        guard let editor else { return }
        previewWidths(nil, in: editor)
        contentOffset.x = offset
        if sort.column != nil, let grid, let rendered, grid.rows.count == order.count,
            widths.count == grid.separators.count
        {
            reorder(grid, rendered.style, rendered.marks, rendered.editable)
        }
        setNeedsLayout()
    }

    func resize(_ i: Int, delta: CGFloat, commit: Bool) {
        guard let editor = current, let controls, let grid, widths.indices.contains(i) else { return }
        // Invert that shift so the dragged edge travels with the finger.
        let gutter = editor.textContainerInset.left
        let threshold = editor.bounds.width - editor.textContainerInset.right - gutter / 2
        let total = widths.reduce(0, +)
        let edge = total + leading(total, in: editor) - gutter + delta
        let growth = edge + min(gutter, max(0, 2 * (edge - threshold))) - total
        // Returning to the original divider must leave a fluid table fluid.
        if abs(growth) < unit / 2 {
            if commit { restoreWidths(offset: contentOffset.x) } else { previewWidths(nil, in: editor) }
            return
        }
        // Snap the preview to the same half-character steps stored in the divider.
        let next = widths.indices.map { index in
            max(
                CGFloat(EditorGrid.minimumDashes),
                ((widths[index] + (index == i ? growth : 0)) / unit).rounded())
                * unit
        }
        previewWidths(next, in: editor)
        guard commit else { return }
        guard next != widths,
            let command = grid.resized(
                next, unit: unit, map: controls.projection, selection: editor.selectedRange)
        else {
            restoreWidths(offset: contentOffset.x)
            return
        }
        let edits = command.changes.map {
            TextEdit(range: controls.projection.visible($0.range), text: $0.text)
        }
        if apply(command, edits: edits, in: editor, controls: controls) {
            // Treat the accepted resize as our own edit. Otherwise the next
            // paint clears the selection and collapses the toolbar mid-scroll.
            widths = next
            preview = nil
        } else {
            restoreWidths(offset: contentOffset.x)
        }
    }

    private func button(_ position: (row: Int, column: Int)) -> UIButton? {
        guard let visual = order.firstIndex(of: position.row), rowWindow.contains(visual),
            columnWindow.contains(position.column)
        else { return nil }
        return cells[visual - rowWindow.lowerBound][position.column - columnWindow.lowerBound].0
    }

    private func value(_ position: (row: Int, column: Int)) -> String {
        guard let grid, grid.rows.indices.contains(position.row),
            grid.rows[position.row].indices.contains(position.column)
        else { return "" }
        return grid.rows[position.row][position.column].text
    }

    private func place(_ field: UITextView, over cell: UIButton) {
        guard let active, let visual = order.firstIndex(of: active.row), rowWindow.contains(visual),
            columnWindow.contains(active.column)
        else { return }
        let label = cells[visual - rowWindow.lowerBound][active.column - columnWindow.lowerBound].1
        label.isHidden = true
        cell.layer.borderWidth = 1
        cell.layer.borderColor = UIColor(LD.accent).resolvedColor(with: traitCollection).cgColor
        field.frame = CGRect(
            x: label.frame.minX, y: label.frame.minY, width: label.frame.width,
            height: max(26, label.frame.height))
        field.isScrollEnabled = large
        bringSubviewToFront(field)
    }

    @objc private func tapped(_ sender: UIButton, event: UIEvent?) {
        open(sender)
        if let field, let touch = event?.allTouches?.first { placeCaret(touch.location(in: field)) }
    }

    func revealCaret() {
        guard let editor, let field, field.isFirstResponder, let end = field.selectedTextRange?.end
        else { return }
        let caret = field.convert(field.caretRect(for: end), to: editor)
        editor.scrollRectToVisible(caret.insetBy(dx: 0, dy: -8), animated: false)
    }

    private func placeCaret(_ point: CGPoint) {
        guard let field, let position = field.closestPosition(to: point) else { return }
        field.selectedTextRange = field.textRange(from: position, to: position)
        syncSelection()
    }

    private func open(_ sender: UIButton) {
        guard current != nil else { return }
        finish()
        let position = (row: sender.tag / widths.count, column: sender.tag % widths.count)
        guard button(position) === sender, let visual = order.firstIndex(of: position.row) else { return }
        let label = cells[visual - rowWindow.lowerBound][position.column - columnWindow.lowerBound].1
        let field = UITextView(usingTextLayoutManager: false)
        acceptedValue = value(position)
        draft = CellDraft(acceptedValue)
        preferred = nil
        field.textContainerInset = .zero
        field.textContainer.lineFragmentPadding = 0
        field.backgroundColor = .clear
        field.tintColor = UIColor(LD.accent)
        field.isScrollEnabled = large
        field.allowsEditingTextAttributes = false
        field.textColor = UIColor(LD.text)
        field.font = label.font
        field.textAlignment = label.textAlignment
        if let styled = label.attributedText, styled.string.utf8.elementsEqual(draft.text.utf8), styled.length > 0 {
            // UILabel adds a truncating paragraph style even to plain text.
            // Carry its typography into TextKit without inheriting truncation.
            let wrapped = NSMutableAttributedString(attributedString: styled)
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = label.textAlignment
            paragraph.lineBreakMode = .byWordWrapping
            if let existing = styled.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle {
                paragraph.lineSpacing = existing.lineSpacing
            }
            wrapped.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: wrapped.length))
            field.attributedText = wrapped
        } else {
            field.text = draft.text
        }
        field.selectedRange = NSRange(location: field.textStorage.length, length: 0)
        field.accessibilityLabel = "Row \(visual + 1), column \(position.column + 1)"
        field.returnKeyType = .done
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.delegate = self
        for case let other as EditorTablePreview in editor?.subviews ?? [] where other !== self {
            other.clearSelection()
        }
        active = position
        selected = position
        showSelection()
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
    func textViewDidChangeSelection(_ textView: UITextView) { syncSelection() }

    private func syncSelection() {
        guard let field, let active, let grid, let editor = current, let selected = field.selectedTextRange,
            grid.rows.indices.contains(active.row), grid.rows[active.row].indices.contains(active.column)
        else { return }
        let cell = grid.rows[active.row][active.column]
        let raw = editor.textStorage.mutableString
        func offset(_ point: UITextPosition, trailing: Bool) -> Int {
            let target = draft.sourceOffset(
                field.offset(from: field.beginningOfDocument, to: point), trailing: trailing)
            var i = cell.offset
            for _ in 0..<target where i < cell.offset + cell.length {
                if raw.character(at: i) == 92 && i + 1 < cell.offset + cell.length && raw.character(at: i + 1) == 124 {
                    i += 1
                }
                i += 1
            }
            return i
        }
        let start = offset(selected.start, trailing: true)
        editor.selectedRange = NSRange(location: start, length: max(0, offset(selected.end, trailing: false) - start))
    }

    private func finish() {
        let old = field
        if let active, let cell = button(active), let visual = order.firstIndex(of: active.row) {
            cells[visual - rowWindow.lowerBound][active.column - columnWindow.lowerBound].1.isHidden = false
            cell.layer.borderWidth = 0.5
            cell.layer.borderColor = UIColor(LD.line).resolvedColor(with: traitCollection).cgColor
        }
        active = nil
        field = nil
        old?.resignFirstResponder()
        old?.removeFromSuperview()
        showSelection()
        // An edited sort key must not move the field out from under the
        // keyboard. Reapply the order once editing actually leaves the grid.
        if old != nil && sort.column != nil {
            DispatchQueue.main.async { [weak self] in
                guard let self, active == nil, drag.column == nil, let grid, let rendered, current != nil,
                    order.count == grid.rows.count, widths.count == grid.separators.count
                else { return }
                reorder(grid, rendered.style, rendered.marks, rendered.editable)
            }
        }
    }

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        guard textView === field, current != nil else { return false }
        if text == "\n" {
            textView.resignFirstResponder()
            return false
        }
        preferred = range
        if text.rangeOfCharacter(from: .newlines) != nil {
            textView.insertText(text.components(separatedBy: .newlines).joined(separator: " "))
            return false
        }
        return true
    }

    func textViewDidEndEditing(_ textView: UITextView) {
        guard field === textView else { return }
        textViewDidChange(textView)
        finish()
    }

    func textViewDidChange(_ sender: UITextView) {
        guard field === sender, sender.markedTextRange == nil, let active else { return }
        guard let editor = current, let grid, grid.rows.indices.contains(active.row),
            grid.separators.indices.contains(active.column)
        else {
            finish()
            return
        }
        guard !draft.text.utf8.elementsEqual(sender.text.utf8) else {
            preferred = nil
            return
        }
        draft.replace(with: sender.text ?? "", preferred: preferred)
        preferred = nil
        let edits = grid.edit(
            row: active.row, column: active.column,
            value: draft.text.isEmpty && !draft.source.contains("![") ? "" : draft.source,
            source: editor.textStorage.mutableString)
        if !edits.isEmpty && !apply(edits) {
            finish()
            return
        }
        acceptedValue = value(active)
        syncSelection()
    }

    private func remove(column: Bool) {
        defer { showSelection() }
        guard current != nil, let selected, field?.markedTextRange == nil else { return }
        finish()
        guard let grid else { return }
        let edits = column ? grid.removeColumn(selected.column) : grid.removeRow(selected.row)
        guard !edits.isEmpty, apply(edits, removing: true) else { return }
        if column {
            sort.removedColumn(selected.column)
            onSort?(sort)
            pending = (selected.row, min(selected.column, grid.separators.count - 2))
        } else if let visual = order.firstIndex(of: selected.row), visual > 0 {
            // Keep the caret in a visible neighbor, even when displayed rows
            // have a different order from their source positions.
            let neighbor = order[visual + 1 < order.count ? visual + 1 : visual - 1]
            pending = (neighbor > selected.row ? neighbor - 1 : neighbor, selected.column)
        }
        // Keep the toolbar mounted until the next paint opens the neighboring cell.
        self.selected = pending
    }

    private func append(column: Bool) {
        finish()
        guard let grid, apply(column ? grid.addColumn() : grid.addRow()) else { return }
        pending = column ? (0, grid.separators.count) : (grid.rows.count, 0)
    }

    // Read the accepted text back before the next keyboard event. A refused
    // command or a changed projection must never advance a stale cell offset.
    private func apply(_ edits: [TextEdit], removing: Bool = false) -> Bool {
        guard let editor = current, let controls, let grid,
            let command = grid.command(
                edits, map: controls.projection, selection: editor.selectedRange, removing: removing)
        else { return false }
        return apply(command, edits: edits, in: editor, controls: controls)
    }

    private func apply(
        _ command: EditorCommand, edits: [TextEdit], in editor: UITextView, controls: EditorControls
    )
        -> Bool
    {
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
