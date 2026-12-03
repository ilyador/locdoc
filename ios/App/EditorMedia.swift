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
            marks = EditorMarkIndex()
            clear()
            return
        }
        // Avoid briefly displaying raw syntax on ordinary document opens.
        // Longer files and subsequent typing always parse away from the UI.
        if opening, storage.length <= 16_384, let initial = try? EditorMark.parse(storage.string) {
            marks = EditorMarkIndex(initial)
            return
        }
        if opening { marks = EditorMarkIndex() }
        scan = Task { [weak self, weak storage, parser] in
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            guard let source = storage?.string else { return }
            guard let result = await parser.parse(source), !Task.isCancelled, let self else { return }
            self.marks = result
            changed()
        }
    }

    func moved(_ edit: TextEdit) {
        marks.move(edit)
        let previous = thumbnails
        thumbnails.removeAll(keepingCapacity: true)
        for (mark, tile) in previous {
            if let next = mark.moving(by: edit) { thumbnails[next] = tile } else { tile.removeFromSuperview() }
        }
    }

    private func clear() {
        for thumbnail in thumbnails.values { thumbnail.removeFromSuperview() }
        thumbnails.removeAll()
    }

    func reserve(_ view: UITextView, _ range: NSRange, style: EditorStyle, active: Int?) {
        let storage = view.textStorage
        for table in tables.values { table.removeFromSuperview() }
        tables.removeAll()
        let marks = self.marks.intersecting(range)
        for mark in marks
        where mark.kind == .table && NSIntersectionRange(mark.range, range).length > 0
            && NSMaxRange(mark.range) <= storage.length
        {
            storage.setAttributes(style.base, range: mark.range)
            if let active, NSLocationInRange(active, mark.range) { continue }
            guard
                let table = EditorTablePreview.make(
                    view, mark: mark, style: style, controls: controls,
                    links: self.marks.intersecting(mark.range).filter { $0.kind == .link })
            else { continue }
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
            tables[mark] = table
            view.addSubview(table)
        }
        for image in marks where image.kind == .image && NSLocationInRange(image.range.location, range) {
            let line = storage.mutableString.lineRange(for: NSRange(location: image.range.location, length: 0))
            let existing =
                storage.attribute(.paragraphStyle, at: line.location, effectiveRange: nil) as? NSParagraphStyle
            let style = existing?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
            style.paragraphSpacingBefore = Self.height + 12
            storage.addAttribute(.paragraphStyle, value: style, range: line)
        }
    }

    func show(in view: UITextView, visible: NSRange) {
        if version != session.mediaDisplayRevision || token != session.document?.mediaToken {
            version = session.mediaDisplayRevision
            token = session.document?.mediaToken
            clear()
        }
        for (mark, table) in tables where mark.range.location < view.textStorage.length {
            let glyph = view.layoutManager.glyphIndexForCharacter(at: mark.range.location)
            let line = view.layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            table.frame.origin.y = line.minY + view.textContainerInset.top + 14
        }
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
        var rows: [NSRange: [EditorMark]] = [:]
        for image in marks
        where image.kind == .image && NSLocationInRange(image.range.location, visible)
            && NSMaxRange(image.range) <= view.textStorage.length
        {
            let line = view.textStorage.mutableString.lineRange(for: NSRange(location: image.range.location, length: 0))
            rows[line, default: []].append(image)
        }
        var remaining = thumbnails
        let manager = view.layoutManager
        for (line, row) in rows {
            let glyphs = manager.glyphRange(forCharacterRange: line, actualCharacterRange: nil)
            let bounds = manager.boundingRect(forGlyphRange: glyphs, in: view.textContainer)
            let width = (view.bounds.width - 40) / CGFloat(row.count)
            for (index, image) in row.enumerated() {
                remaining[image] = nil
                let thumbnail: Thumbnail
                if let current = thumbnails[image] {
                    thumbnail = current
                } else {
                    thumbnail = Thumbnail()
                    thumbnails[image] = thumbnail
                    view.addSubview(thumbnail)
                    thumbnail.load(api, cache, session.id, image.value, token, controls)
                }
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
