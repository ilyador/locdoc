import ImageIO
import UIKit

// Keep actual Markdown in TextKit. A paragraph reserves room for its media,
// so copying, searching, undo and collaboration all use the same offsets.
@MainActor
final class EditorMedia {
    private let api: API
    private let cache: EditorCache
    private let session: SyncSession
    private let controls: EditorControls
    private var scan: Task<Void, Never>?
    private var thumbnails: [EditorMark: Thumbnail] = [:]
    private(set) var marks = EditorMarkIndex()
    private(set) var awaitingTables = false

    // Serialize scans. A queued scan superseded by another keystroke can
    // discard its snapshot before entering the synchronous Rust parser.
    private actor Parser {
        func parse(_ source: String) -> EditorMarkIndex? {
            guard !Task.isCancelled, let marks = try? EditorMark.parse(source) else { return nil }
            return EditorMarkIndex(marks)
        }
    }
    private let parser = Parser()
    var showingTables: Bool { !tables.isEmpty }
    private var tables: [EditorMark: EditorTablePreview] = [:]
    private weak var offscreenSelection: EditorTablePreview?
    private var csv = [EditorMark: CSVPreview]()
    private var sorts = [EditorMark: TableSort]()
    private var restoredSorts: [Int: TableSort]?
    private var boxes: [TaskButton] = []
    private var version = -1
    private var token: String?
    private static let height: CGFloat = 168

    init(api: API, directory: URL, session: SyncSession, controls: EditorControls) {
        self.api = api
        cache = EditorCache(directory: directory)
        self.session = session
        self.controls = controls
    }

    func refresh(_ storage: NSTextStorage, markdown: Bool, opening: Bool, changed: @escaping () -> Void) {
        scan?.cancel()
        guard markdown else {
            awaitingTables = false
            marks = EditorMarkIndex()
            clear()
            return
        }
        // Avoid briefly displaying raw syntax on ordinary document opens.
        // Longer files and subsequent typing always parse away from the UI.
        if opening, storage.length <= 16_384, let initial = try? EditorMark.parse(storage.string) {
            awaitingTables = false
            marks = EditorMarkIndex(initial)
            return
        }
        if opening {
            // Defer the first drawing of a large Markdown document that may
            // contain tables until its layout can include them. Start that scan
            // immediately. Never delay a mounted table during a full rebase.
            awaitingTables = storage.string.contains("|")
            if !awaitingTables || !showingTables { marks = EditorMarkIndex() }
        }
        let immediate = opening || awaitingTables
        scan = Task { [weak self, weak storage, parser] in
            if !immediate { do { try await Task.sleep(for: .milliseconds(120)) } catch { return } }
            guard let source = storage?.string else { return }
            let result = await parser.parse(source)
            guard !Task.isCancelled, let self else { return }
            self.awaitingTables = false
            self.marks = result ?? EditorMarkIndex()
            changed()
        }
    }

    // An undo can insert a column before the one being sorted. Follow a
    // surviving separator character through the replica rather than reusing
    // the old column number. A removed separator has no surviving span.
    func preservingTableSorts(_ change: () throws -> Void) rethrows {
        guard showingTables else { return try change() }
        let anchors = tables.values.compactMap { table -> (Data, Data, TableSort)? in
            guard let offset = table.sortedSeparator else { return nil }
            let source = controls.projection.source(offset, trailing: true)
            guard let start = try? session.position(source), let end = try? session.position(source + 1, assoc: -1)
            else { return nil }
            return (start, end, table.sort)
        }
        try change()
        var restored = [Int: TableSort]()
        for (start, end, sort) in anchors {
            guard let from = session.resolve(start), let to = session.resolve(end), to == from + 1 else { continue }
            restored[controls.projection.visible(from)] = sort
        }
        restoredSorts = restored
        sorts = sorts.filter { $0.key.kind != .table }
    }

    func moved(_ edit: TextEdit) {
        restoredSorts = nil
        marks.move(edit, editingTableAt: controls.editingTableAt)
        var movedSorts = [EditorMark: TableSort]()
        for (mark, sort) in sorts {
            if let next = mark.moving(by: edit, editingTableAt: controls.editingTableAt) { movedSorts[next] = sort }
        }
        sorts = movedSorts
        let mounted = tables
        tables.removeAll(keepingCapacity: true)
        for (mark, table) in mounted {
            if let next = mark.moving(by: edit, editingTableAt: controls.editingTableAt) {
                tables[next] = table
            } else {
                table.removeFromSuperview()
            }
        }
        let previous = thumbnails
        thumbnails.removeAll(keepingCapacity: true)
        for (mark, tile) in previous {
            if let next = mark.moving(by: edit) { thumbnails[next] = tile } else { tile.removeFromSuperview() }
        }
    }

    private func clear() {
        for thumbnail in thumbnails.values { thumbnail.removeFromSuperview() }
        thumbnails.removeAll()
        for preview in csv.values { preview.removeFromSuperview() }
        csv.removeAll()
    }

    func paragraphBelowTable(at point: CGPoint, in view: UITextView) -> (first: Int, missing: Int)? {
        let text = view.textStorage.mutableString
        if let (mark, table) = tables.max(by: { $0.key.range.location < $1.key.range.location }),
            point.y >= table.frame.maxY, let paragraph = mark.paragraphAfterTable(in: text)
        {
            return paragraph
        }
        // A linked CSV keeps its tappable label below the grid. Start a
        // paragraph only below the last line of that label.
        guard let mark = csv.keys.max(by: { $0.range.location < $1.range.location }),
            let paragraph = mark.paragraphAfterTable(in: text), mark.range.length > 0
        else { return nil }
        let layout = view.layoutManager
        let glyph = layout.glyphIndexForCharacter(at: NSMaxRange(mark.range) - 1)
        let line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        return point.y >= line.maxY + view.textContainerInset.top ? paragraph : nil
    }

    // TextKit can ignore spacing before the first paragraph. Reserve a
    // leading CSV explicitly in the text inset, even in a one-line document.
    func leadingSpace(_ storage: NSTextStorage) -> CGFloat {
        guard storage.length > 0 else { return 0 }
        let first = storage.mutableString.lineRange(for: NSRange())
        return marks.intersecting(first).contains { $0.kind == .csv } ? CSVPreview.height + 12 : 0
    }

    func reserve(_ view: UITextView, _ range: NSRange, style: EditorStyle) {
        let storage = view.textStorage
        var mounted = Dictionary(uniqueKeysWithValues: tables.map { ($0.key.range.location, $0.value) })
        var marks = range.length == 0 ? [] : self.marks.intersecting(range)
        // Scrolling past a cell must not remove its first responder and
        // collapse the toolbar. Only retain the selected table, and only
        // while the latest syntax index still recognizes it.
        offscreenSelection = nil
        if view.isEditable, let (mark, table) = tables.first(where: { $0.value.ownsTableBar }),
            NSIntersectionRange(mark.range, range).length == 0,
            self.marks.intersecting(NSRange(location: mark.range.location, length: 1)).contains(mark)
        {
            marks.append(mark)
            offscreenSelection = table
        }
        tables.removeAll()
        for mark in marks
        where mark.kind == .table && NSMaxRange(mark.range) <= storage.length
        {
            let table = mounted.removeValue(forKey: mark.range.location) ?? EditorTablePreview()
            let previousHeight = table.bounds.height
            if table.superview == nil {
                table.sort = sorts[mark] ?? TableSort()
                view.addSubview(table)
            }
            table.onSort = { [weak self, weak table] sort in
                guard let self, let table, let mark = tables.first(where: { $0.value === table })?.key else { return }
                sorts[mark] = sort.column == nil ? nil : sort
            }
            guard
                table.update(
                    view, mark: mark, style: style, controls: controls,
                    inline: self.marks.intersecting(mark.range).filter { $0.kind == .link || $0.kind == .image },
                    restoring: restoredSorts)
            else {
                table.removeFromSuperview()
                continue
            }
            if table === offscreenSelection && !table.ownsTableBar {
                table.removeFromSuperview()
                continue
            }
            tables[mark] = table
            if table.sort.column != nil { sorts[mark] = table.sort }
            // The offscreen paragraph was not repainted. Leave TextKit's
            // existing reservation intact unless the table actually reflowed.
            if table === offscreenSelection && previousHeight == table.bounds.height { continue }
            let paragraph = NSMutableParagraphStyle()
            paragraph.minimumLineHeight = 1
            paragraph.maximumLineHeight = 1
            storage.setAttributes(
                [
                    .paragraphStyle: paragraph, .font: UIFont.systemFont(ofSize: 0.1),
                    .foregroundColor: UIColor.clear,
                ], range: mark.range)
            let first = storage.mutableString.lineRange(for: NSRange(location: mark.range.location, length: 0))
            let leading = NSMutableParagraphStyle()
            leading.minimumLineHeight = table.bounds.height + 30
            leading.maximumLineHeight = leading.minimumLineHeight
            storage.addAttribute(.paragraphStyle, value: leading, range: first)
        }
        restoredSorts = nil
        for table in mounted.values { table.removeFromSuperview() }
        for image in marks
        where (image.kind == .image || image.kind == .csv)
            && NSLocationInRange(image.range.location, range)
            && !tables.keys.contains(where: { NSLocationInRange(image.range.location, $0.range) })
        {
            let line = storage.mutableString.lineRange(for: NSRange(location: image.range.location, length: 0))
            let existing =
                storage.attribute(.paragraphStyle, at: line.location, effectiveRange: nil) as? NSParagraphStyle
            let style = existing?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
            style.paragraphSpacingBefore =
                image.kind == .csv ? (line.location == 0 ? 0 : CSVPreview.height + 12) : Self.height + 12
            storage.addAttribute(.paragraphStyle, value: style, range: line)
        }
    }

    func openCSV(_ mark: EditorMark) { csv[mark]?.open() }

    // TextKit can revise estimated line positions and compensate the scroll
    // offset in the same layout pass. Move overlays before that frame displays,
    // without waiting for the asynchronously scheduled syntax paint.
    func positionTables(in view: UITextView) {
        guard !tables.isEmpty else { return }
        let layout = view.layoutManager
        for (mark, table) in tables where table !== offscreenSelection && mark.range.location < view.textStorage.length {
            let glyph = layout.glyphIndexForCharacter(at: mark.range.location)
            let line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let y = line.minY + view.textContainerInset.top + 14
            if table.frame.minY != y { table.frame.origin.y = y }
        }
    }

    func show(in view: UITextView, visible: NSRange) {
        if version != session.mediaDisplayRevision || token != session.document?.mediaToken {
            version = session.mediaDisplayRevision
            token = session.document?.mediaToken
            clear()
        }
        if let table = offscreenSelection, !table.ownsTableBar || !view.isEditable {
            tables = tables.filter { $0.value !== table }
            table.removeFromSuperview()
            offscreenSelection = nil
        }
        positionTables(in: view)
        let marks = self.marks.intersecting(visible)
        var count = 0
        for task in marks
        where task.kind == .task && NSLocationInRange(task.range.location, visible)
            && NSMaxRange(task.range) <= view.textStorage.length
        {
            if count == boxes.count {
                let button = TaskButton()
                boxes.append(button)
                view.addSubview(button)
            }
            boxes[count].update(task, in: view)
            count += 1
        }
        while boxes.count > count { boxes.removeLast().removeFromSuperview() }
        var oldCSV = csv
        let csvRange = NSUnionRange(visible, view.textStorage.mutableString.lineRange(for: visible))
        var csvMarks = self.marks.intersecting(csvRange).filter { $0.kind == .csv }
        if visible.length == 0, view.bounds.minY < view.textContainerInset.top {
            csvMarks = self.marks.intersecting(view.textStorage.mutableString.lineRange(for: NSRange())).filter {
                $0.kind == .csv
            }
        }
        for mark in csvMarks where NSMaxRange(mark.range) <= view.textStorage.length {
            let preview = oldCSV.removeValue(forKey: mark) ?? CSVPreview()
            if preview.superview == nil {
                preview.sort = sorts[mark] ?? TableSort()
                preview.onSort = { [weak self] sort in self?.sorts[mark] = sort.column == nil ? nil : sort }
                view.addSubview(preview)
                preview.load(api, cache, session.id, mark.value, token, controls)
            }
            csv[mark] = preview
            let glyph = view.layoutManager.glyphIndexForCharacter(at: mark.range.location)
            let line = view.layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            preview.frame = CGRect(
                x: 0, y: line.minY + view.textContainerInset.top - CSVPreview.height - 6,
                width: view.bounds.width, height: CSVPreview.height)
        }
        for (mark, preview) in oldCSV {
            preview.removeFromSuperview()
            csv[mark] = nil
        }
        var rows: [NSRange: [EditorMark]] = [:]
        for image in marks
        where image.kind == .image
            && !tables.keys.contains(where: { NSLocationInRange(image.range.location, $0.range) })
            && NSLocationInRange(image.range.location, visible)
            && NSMaxRange(image.range) <= view.textStorage.length
        {
            let line = view.textStorage.mutableString.lineRange(for: NSRange(location: image.range.location, length: 0))
            rows[line, default: []].append(image)
        }
        var remaining = thumbnails
        func tile(_ image: EditorMark, in parent: UIView) -> Thumbnail {
            remaining[image] = nil
            let thumbnail = thumbnails[image] ?? Thumbnail()
            if thumbnails[image] == nil {
                thumbnails[image] = thumbnail
                thumbnail.load(api, cache, session.id, image.value, token, controls)
            }
            if thumbnail.superview !== parent { parent.addSubview(thumbnail) }
            return thumbnail
        }
        for table in tables.values where view.bounds.intersects(table.frame) {
            for (image, slot) in table.slots {
                tile(image, in: slot).frame = slot.bounds
            }
        }
        let manager = view.layoutManager
        for (line, row) in rows {
            let glyphs = manager.glyphRange(forCharacterRange: line, actualCharacterRange: nil)
            let bounds = manager.boundingRect(forGlyphRange: glyphs, in: view.textContainer)
            let width = (view.bounds.width - 40) / CGFloat(row.count)
            for (index, image) in row.enumerated() {
                let thumbnail = tile(image, in: view)
                thumbnail.frame = CGRect(
                    x: 20 + CGFloat(index) * width,
                    y: bounds.minY + view.textContainerInset.top - Self.height - 6,
                    width: max(1, width - 4), height: Self.height)
            }
        }
        for (image, thumbnail) in remaining {
            thumbnail.removeFromSuperview()
            thumbnails[image] = nil
        }
    }
}

private final class Thumbnail: UIButton {
    private var work: Task<Void, Never>?
    deinit { work?.cancel() }

    func load(
        _ api: API, _ cache: EditorCache, _ id: String, _ path: String, _ token: String?, _ controls: EditorControls
    ) {
        accessibilityLabel = (path as NSString).lastPathComponent
        backgroundColor = .secondarySystemBackground
        layer.cornerRadius = 8
        clipsToBounds = true
        setImage(UIImage(systemName: "photo"), for: .normal)
        work = Task { [weak self, weak controls] in
            do {
                let url = try await cache.media(api: api, id: id, path: path, token: token)
                let image = await Task.detached(priority: .utility) { Self.preview(url) }.value
                guard let self, !Task.isCancelled else { return }
                if let image {
                    setImage(UIImage(cgImage: image), for: .normal)
                    imageView?.contentMode = .scaleAspectFit
                } else {
                    setImage(UIImage(systemName: "play.circle"), for: .normal)
                }
                addAction(UIAction { [weak controls] _ in controls?.preview = url }, for: .touchUpInside)
            } catch {
                self?.setTitle(" Unavailable", for: .normal)
                self?.setTitleColor(.secondaryLabel, for: .normal)
            }
        }
    }

    nonisolated private static func preview(_ url: URL) -> CGImage? {
        guard let image = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 900,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(image, 0, options as CFDictionary)
    }
}

extension NSAttributedString.Key {
    static let taskMarker = NSAttributedString.Key("locdoc.taskMarker")
}

private final class TaskButton: UIButton {
    private var range = NSRange()
    private weak var editor: UITextView?
    private var checked: Bool?
    private var dark = false

    func update(_ task: EditorMark, in view: UITextView) {
        editor = view
        range = task.range
        let done = task.value == "x"
        let manager = view.layoutManager
        var marker = NSRange()
        guard view.textStorage.attribute(.taskMarker, at: range.location, effectiveRange: &marker) != nil,
            let style = view.textStorage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil)
                as? NSParagraphStyle
        else {
            isHidden = true
            return
        }
        isHidden = false
        let glyphs = manager.glyphRange(forCharacterRange: marker, actualCharacterRange: nil)
        let box = manager.boundingRect(forGlyphRange: glyphs, in: view.textContainer)
        let line = manager.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil)
        let position = view.position(from: view.beginningOfDocument, offset: marker.location)
        let rtl = position.map { view.baseWritingDirection(for: $0, in: .forward) == .rightToLeft } ?? false
        frame = CGRect(
            x: (rtl ? box.maxX - 21 : box.minX - 4) + view.textContainerInset.left,
            y: line.minY + style.minimumLineHeight / 2 + view.textContainerInset.top - 12, width: 25, height: 24)
        accessibilityLabel = done ? "Mark incomplete" : "Mark complete"
        isEnabled = view.isEditable
        let night = view.traitCollection.userInterfaceStyle == .dark
        if checked != done || dark != night {
            checked = done
            dark = night
            let icon = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { _ in
                let box = UIBezierPath(roundedRect: CGRect(x: 0.5, y: 0.5, width: 15, height: 15), cornerRadius: 2)
                if done {
                    UIColor(LD.accent).resolvedColor(with: view.traitCollection).setFill()
                    UIColor(LD.accent).resolvedColor(with: view.traitCollection).setStroke()
                } else {
                    UIColor(white: night ? 0.23 : 1, alpha: 1).setFill()
                    UIColor(white: night ? 0.52 : 0.46, alpha: 1).setStroke()
                }
                box.fill()
                box.stroke()
                if done {
                    let tick = UIBezierPath()
                    tick.move(to: CGPoint(x: 3.5, y: 8))
                    tick.addLine(to: CGPoint(x: 7, y: 11))
                    tick.addLine(to: CGPoint(x: 12.5, y: 4))
                    tick.lineWidth = 2.3
                    UIColor(LD.surface).resolvedColor(with: view.traitCollection).setStroke()
                    tick.stroke()
                }
            }
            setImage(icon.withRenderingMode(.alwaysOriginal), for: .normal)
        }
        if !allTargets.contains(self) { addTarget(self, action: #selector(toggle), for: .touchUpInside) }
    }

    @objc private func toggle() {
        guard let view = editor, view.isEditable, NSMaxRange(range) <= view.textStorage.length else { return }
        let raw = view.textStorage.mutableString.substring(with: range).lowercased()
        guard raw == "[ ]" || raw == "[x]",
            let a = view.position(from: view.beginningOfDocument, offset: range.location + 1),
            let b = view.position(from: a, offset: 1),
            let target = view.textRange(from: a, to: b)
        else { return }
        view.replace(target, withText: raw == "[ ]" ? "x" : " ")
    }
}

// Keep byte offsets, even for a file of millions of empty fields. Only
// visible cells become strings or views. Quoted newlines are part of a cell.
struct CSVGrid: Sendable {
    private let bytes: [UInt8]
    private var starts = [Int32]()
    private var ends = [Int32]()
    private var rows = [Int32]()
    private(set) var columns = 0
    var count: Int { rows.count }

    init(_ data: Data) throws {
        guard data.count <= 5_000_000, !data.contains(0), String(data: data, encoding: .utf8) != nil else {
            throw URLError(.cannotDecodeContentData)
        }
        bytes = Array(data)
        var i = bytes.starts(with: [239, 187, 191]) ? 3 : 0
        while i < bytes.count {
            let first = starts.count
            rows.append(Int32(first))
            while true {
                starts.append(Int32(i))
                if i < bytes.count && bytes[i] == 34 {
                    i += 1
                    while true {
                        while i < bytes.count && bytes[i] != 34 { i += 1 }
                        guard i < bytes.count else { throw URLError(.cannotParseResponse) }
                        i += 1
                        if i == bytes.count || bytes[i] != 34 { break }
                        i += 1
                    }
                    if i < bytes.count && ![13, 10, 44].contains(bytes[i]) { throw URLError(.cannotParseResponse) }
                } else {
                    while i < bytes.count && ![13, 10, 44].contains(bytes[i]) { i += 1 }
                }
                ends.append(Int32(i))
                if i == bytes.count || bytes[i] != 44 { break }
                i += 1
            }
            columns = max(columns, starts.count - first)
            if i < bytes.count && bytes[i] == 13 { i += 1 }
            if i < bytes.count && bytes[i] == 10 { i += 1 }
        }
    }

    subscript(row: Int, column: Int) -> String {
        let index = Int(rows[row]) + column
        guard index < (row + 1 < count ? Int(rows[row + 1]) : starts.count) else { return "" }
        let a = Int(starts[index])
        let b = Int(ends[index])
        if a < b && bytes[a] == 34 {
            return String(decoding: bytes[(a + 1)..<(b - 1)], as: UTF8.self)
                .replacingOccurrences(of: "\"\"", with: "\"")
        }
        return String(decoding: bytes[a..<b], as: UTF8.self)
    }
}

@MainActor
final class CSVPreview: UIScrollView {
    static let height: CGFloat = 246
    private var work: Task<Void, Never>?
    private weak var controls: EditorControls?
    private var file: URL?
    private var grid: CSVGrid?
    private var cells = [UILabel]()
    private let status = UILabel()
    var sort = TableSort()
    var onSort: ((TableSort) -> Void)?
    private var order: [Int]?
    private var sorting: Task<Void, Never>?
    private var generation = 0
    private var sortButtons = [TableSortButton]()
    deinit {
        work?.cancel()
        sorting?.cancel()
    }

    @objc private func sortColumn(_ sender: UIButton) {
        sort.cycle(sender.tag)
        onSort?(sort)
        reorder()
    }

    private func reorder() {
        sorting?.cancel()
        generation += 1
        setNeedsLayout()
        guard let grid, let column = sort.column, column < grid.columns else {
            order = nil
            sort = TableSort()
            return
        }
        let request = generation
        let choice = sort
        sorting = Task.detached(priority: .userInitiated) { [weak self] in
            let order = choice.order(count: grid.count, cancellable: true) { grid[$0, $1] }
            guard !Task.isCancelled else { return }
            await self?.show(order, request: request)
        }
    }

    private func show(_ rows: [Int], request: Int) {
        guard generation == request, rows.count == grid?.count else { return }
        order = rows
        setNeedsLayout()
    }

    func load(
        _ api: API, _ cache: EditorCache, _ id: String, _ path: String, _ token: String?, _ controls: EditorControls
    ) {
        self.controls = controls
        status.text = "Loading CSV…"
        status.textAlignment = .center
        status.textColor = UIColor(LD.muted)
        addSubview(status)
        work = Task { [weak self] in
            do {
                let file = try await cache.media(api: api, id: id, path: path, token: token)
                let grid = try await Task.detached(priority: .utility) { try CSVGrid(Data(contentsOf: file)) }.value
                guard let self, !Task.isCancelled else { return }
                self.file = file
                display(grid)
            } catch { self?.status.text = "CSV unavailable" }
        }
    }

    func display(_ grid: CSVGrid) {
        self.grid = grid
        order = nil
        status.text = grid.count == 0 ? "Empty CSV" : nil
        reorder()
    }

    func open() { if let file { controls?.preview = file } }

    override func layoutSubviews() {
        super.layoutSubviews()
        status.frame = bounds
        guard let grid, grid.count > 0, bounds.width > 0 else { return }
        let width = max(128, (bounds.width - 44) / CGFloat(grid.columns))
        let height: CGFloat = 58
        let total = width * CGFloat(grid.columns)
        let left = max(0, (bounds.width - total) / 2)
        let size = CGSize(width: total + left * 2, height: height * CGFloat(grid.count))
        if contentSize != size { contentSize = size }
        let first = max(0, min(grid.count, Int(bounds.minY / height)))
        let column = max(0, min(grid.columns, Int((bounds.minX - left) / width)))
        var index = 0
        var headers = 0
        for row in first..<min(grid.count, first + Int(bounds.height / height) + 2) {
            for col in column..<min(grid.columns, column + Int(bounds.width / width) + 2) {
                if index == cells.count {
                    let label = CSVLabel()
                    label.numberOfLines = 2
                    label.textColor = UIColor(LD.text)
                    label.layer.borderWidth = 0.5
                    cells.append(label)
                    addSubview(label)
                }
                let label = cells[index]
                label.backgroundColor = UIColor(row == 0 ? LD.subtle : LD.surface)
                label.layer.borderColor = UIColor(LD.line).resolvedColor(with: traitCollection).cgColor
                label.font = .systemFont(ofSize: 15, weight: row == 0 ? .semibold : .regular)
                label.text = grid[order?[row] ?? row, col]
                (label as? CSVLabel)?.header = row == 0
                label.frame = CGRect(
                    x: left + CGFloat(col) * width, y: CGFloat(row) * height, width: width, height: height)
                if row == 0 {
                    if headers == sortButtons.count {
                        let button = TableSortButton()
                        button.addTarget(self, action: #selector(sortColumn(_:)), for: .touchUpInside)
                        sortButtons.append(button)
                        addSubview(button)
                    }
                    let button = sortButtons[headers]
                    sort.configure(button, column: col, name: label.text ?? "")
                    let text = label.sizeThatFits(CGSize(width: width - 56, height: height - 12))
                    let wrapped = text.height > label.font.lineHeight * 1.5
                    button.frame = CGRect(
                        x: label.frame.maxX - 44, y: wrapped ? label.frame.minY : label.frame.midY - 22,
                        width: 44, height: 44)
                    bringSubviewToFront(button)
                    headers += 1
                }
                index += 1
            }
        }
        while sortButtons.count > headers { sortButtons.removeLast().removeFromSuperview() }
        while cells.count > index { cells.removeLast().removeFromSuperview() }
    }

    private final class CSVLabel: UILabel {
        var header = false
        override func drawText(in rect: CGRect) {
            super.drawText(in: rect.inset(by: UIEdgeInsets(top: 6, left: 12, bottom: 6, right: header ? 44 : 12)))
        }
    }
}
