import UIKit

// Keep the same passage at the top across rotation, reopen and edits above it.
// An obsolete anchor falls back to the original source offset.
@MainActor
final class EditorReading {
    struct Target {
        let anchor: Data
        let offset: Int
    }

    private struct Position: Codable {
        let anchor: Data
        let offset: Int
        let distance: CGFloat
    }
    private let key: String
    private let session: SyncSession
    private let controls: EditorControls
    private var restoring: Position?
    private var timer: Task<Void, Never>?

    init(directory: URL, session: SyncSession, controls: EditorControls) {
        self.session = session
        self.controls = controls
        key = "reading.\(directory.lastPathComponent).\(session.id)"
        restoring = UserDefaults.standard.data(forKey: key).flatMap {
            try? JSONDecoder().decode(Position.self, from: $0)
        }
    }

    var isRestoring: Bool { restoring != nil }

    func interacted() { restoring = nil }

    func scroll() {
        guard restoring == nil else { return }
        timer?.cancel()
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            self?.save()
        }
    }

    func save() {
        timer?.cancel()
        guard restoring == nil, let view = controls.view, view.bounds.height > 0 else { return }
        let y = view.bounds.minY - view.textContainerInset.top
        guard y > 0, view.textStorage.length > 0 else {
            UserDefaults.standard.removeObject(forKey: key)
            return
        }
        let manager = view.layoutManager
        let glyph = manager.glyphIndex(for: CGPoint(x: 1, y: y + 1), in: view.textContainer)
        guard glyph < manager.numberOfGlyphs else { return }
        var line = NSRange()
        let rect = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &line)
        let offset = controls.projection.source(manager.characterIndexForGlyph(at: line.location), trailing: true)
        guard let anchor = try? session.position(offset) else { return }
        let position = Position(anchor: anchor, offset: offset, distance: y - rect.minY)
        if let data = try? JSONEncoder().encode(position) { UserDefaults.standard.set(data, forKey: key) }
    }

    // Style the destination before measuring it. A distant page still has
    // provisional line heights until its headings and paragraphs are painted.
    func beginChapter(in view: UITextView) -> NSRange? {
        guard let target = controls.chapter, view.textStorage.length > 0 else { return nil }
        controls.chapter = nil
        let position = Position(anchor: target.anchor, offset: target.offset, distance: -view.textContainerInset.top)
        restoring = position
        if let data = try? JSONEncoder().encode(position) { UserDefaults.standard.set(data, forKey: key) }
        return NSRange(location: visibleOffset(position, in: view), length: 1)
    }

    private func visibleOffset(_ saved: Position, in view: UITextView) -> Int {
        let offset = session.resolve(saved.anchor) ?? saved.offset
        return min(view.textStorage.length - 1, max(0, controls.projection.visible(offset)))
    }

    func align(_ view: UITextView) {
        guard let saved = restoring, view.textStorage.length > 0 else { return }
        let visible = visibleOffset(saved, in: view)
        let manager = view.layoutManager
        manager.ensureLayout(forCharacterRange: NSRange(location: visible, length: 1))
        let glyph = manager.glyphIndexForCharacter(at: visible)
        let line = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let top = line.minY + view.textContainerInset.top + saved.distance
        let y = max(0, min(top, view.contentSize.height - view.bounds.height))
        if abs(view.contentOffset.y - y) >= 1 { view.setContentOffset(CGPoint(x: 0, y: y), animated: false) }
    }
}
