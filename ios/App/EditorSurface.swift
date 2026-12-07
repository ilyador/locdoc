import SwiftUI
import UIKit

extension NSAttributedString.Key {
    static let headingUnderline = NSAttributedString.Key("locdoc.headingUnderline")
}

// Give heading descenders the same underline clearance as the writing pane.
private final class WritingLayout: NSLayoutManager {
    override func drawUnderline(
        forGlyphRange glyphRange: NSRange, underlineType underlineVal: NSUnderlineStyle,
        baselineOffset: CGFloat, lineFragmentRect lineRect: CGRect,
        lineFragmentGlyphRange lineGlyphRange: NSRange, containerOrigin: CGPoint
    ) {
        var origin = containerOrigin
        if glyphRange.length > 0 {
            let index = characterIndexForGlyph(at: glyphRange.location)
            origin.y += textStorage?.attribute(.headingUnderline, at: index, effectiveRange: nil) as? CGFloat ?? 0
        }
        super.drawUnderline(
            forGlyphRange: glyphRange, underlineType: underlineVal, baselineOffset: baselineOffset,
            lineFragmentRect: lineRect, lineFragmentGlyphRange: lineGlyphRange, containerOrigin: origin)
    }
}

// UIKit normally replays absolute character ranges. The replica tracks
// locally authored items instead, so a peer can edit inside an undo range.
private final class WritingHistory: UndoManager {
    @MainActor weak var editor: EditorSurface.Coordinator?

    override init() {
        super.init()
        disableUndoRegistration()
    }

    override var canUndo: Bool { MainActor.assumeIsolated { editor?.canUndo == true } }
    override var canRedo: Bool { MainActor.assumeIsolated { editor?.canRedo == true } }
    override func undo() { MainActor.assumeIsolated { editor?.history(redo: false) } }
    override func redo() { MainActor.assumeIsolated { editor?.history(redo: true) } }
}

private final class WritingView: UITextView {
    private var viewport = CGSize.zero

    override var contentSize: CGSize {
        didSet {
            // A jump near the end can be clamped to the old page height.
            // TextKit can revise that height without sending a scroll event.
            guard oldValue.height != contentSize.height,
                let coordinator = delegate as? EditorSurface.Coordinator,
                coordinator.reading.isRestoring
            else { return }
            coordinator.schedule()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        (delegate as? EditorSurface.Coordinator)?.positionTables(in: self)
        // SwiftUI may create and populate a zero-sized editor before the
        // first layout. Don't depend on scrolling or a syntax change to
        // paint the initial page. Rotation also changes wrapping and margins.
        guard viewport != bounds.size else { return }
        let shrinking = bounds.height < viewport.height
        viewport = bounds.size
        (delegate as? EditorSurface.Coordinator)?.invalidate()
        // The contextual toolbar and keyboard can arrive in separate layouts
        // after the cell took focus. Leave ordinary user scrolling alone.
        if shrinking {
            for case let table as EditorTablePreview in subviews { table.revealCaret() }
        }
    }

    var pastedDestination: ((String) -> String?)?
    override func paste(_ sender: Any?) {
        guard isEditable else { return }
        let start = selectedRange.location
        if let pastedDestination, start >= 2, start <= textStorage.length,
            textStorage.mutableString.substring(with: NSRange(location: start - 2, length: 2)) == "](",
            let text = UIPasteboard.general.string, let destination = pastedDestination(text)
        {
            insertText(destination)
        } else {
            super.paste(sender)
        }
    }

    let history = WritingHistory()
    override var undoManager: UndoManager? { isEditable ? history : nil }
}

@MainActor
struct EditorSurface: UIViewRepresentable {
    let session: SyncSession
    let controls: EditorControls
    let api: API
    let directory: URL
    let style: EditorStyle
    var path = ""
    var entries: [Entry] = []

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView { makeView(context.coordinator) }

    func makeView(_ coordinator: Coordinator) -> UITextView {
        let storage = NSTextStorage()
        let layout = WritingLayout()
        layout.allowsNonContiguousLayout = true
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        let view = WritingView(frame: .zero, textContainer: container)
        view.backgroundColor = .clear
        view.textContainer.lineFragmentPadding = 0
        view.textContainerInset = .init(top: 20, left: 22, bottom: 120, right: 22)
        view.tintColor = UIColor(LD.accent)
        view.keyboardDismissMode = .interactive
        view.isFindInteractionEnabled = true
        view.allowsEditingTextAttributes = false
        view.smartDashesType = .no
        view.smartQuotesType = .no
        view.smartInsertDeleteType = .no
        view.accessibilityLabel = "Document"
        view.history.editor = coordinator
        controls.view = view
        controls.saveReading = { [weak coordinator] in coordinator?.reading.save() }
        controls.submit = { [weak coordinator] command in coordinator?.submit(command) }
        let tap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.tap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = coordinator
        view.addGestureRecognizer(tap)
        view.delegate = coordinator
        view.textStorage.delegate = coordinator
        session.onRemote = { [weak coordinator] changes in coordinator?.remote(changes) }
        coordinator.reload()
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        _ = session.mediaDisplayRevision
        _ = controls.chapter
        (view as? WritingView)?.pastedDestination =
            style.format == "md"
            ? { [path, entries] text in
                EditorLink.pastedPath(text, from: path, entries: entries)
            } : nil
        view.autocorrectionType = style.format == "ink" ? .no : .default
        view.autocapitalizationType = style.format == "ink" ? .none : .sentences
        let coordinator = context.coordinator
        if coordinator.style != style {
            let changedGrammar = coordinator.style.format != style.format
            coordinator.style = style
            if changedGrammar { coordinator.reload() }
            coordinator.invalidate()
        }
        if coordinator.revision != session.revision { coordinator.reload() }
        coordinator.updateEditing()
        coordinator.people = session.people
        coordinator.note = controls.noteHeight > 0 ? controls.noteAnchor?.resolve(session) ?? view.selectedRange : nil
        coordinator.noteHeight = controls.noteHeight
        coordinator.schedule()
    }

    static func dismantleUIView(_ view: UITextView, coordinator: Coordinator) {
        coordinator.reading.save()
        view.delegate = nil
        view.textStorage.delegate = nil
        if coordinator.controls.view === view {
            coordinator.session.onRemote = nil
            coordinator.session.select(nil)
            coordinator.controls.saveReading = nil
            coordinator.controls.submit = nil
            coordinator.controls.tableBar = nil
            coordinator.controls.view = nil
        }
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate,
        @preconcurrency
        NSTextStorageDelegate
    {
        let session: SyncSession
        let controls: EditorControls
        let reading: EditorReading
        private let media: EditorMedia
        var style: EditorStyle
        var people: [SyncPerson] = []
        var note: NSRange? { didSet { if note != oldValue { invalidate() } } }
        var noteHeight: CGFloat = 0
        private var placedNote: NSRange?
        private var placedHeight: CGFloat = 0
        private static let gap = NSAttributedString.Key("locdoc.commentGap")
        private(set) var revision = -1
        private(set) var blocked = false
        private var applying = false
        private var expectedRange: NSRange?
        private var typingEnd: Int?
        private var scheduled = false
        private var candidates: [String] = []
        private var checkpoints = EditorFountain.Checkpoints()
        private var speakers: [String: Double] = [:]
        private var completionScan: Task<Void, Never>?
        private var painted: NSRange?
        private var dirtyLine: NSRange?
        private var activeLine: Int?
        private var cursors: [UIView] = []
        private final class ConversationButton: UIButton {
            var item: EditorAnchor.Position.ID?
            var revision = -1
            var sourceOffset = -1
        }
        private var markers: [ConversationButton] = []
        private var view: UITextView? { controls.view }

        init(_ editor: EditorSurface) {
            session = editor.session
            controls = editor.controls
            reading = EditorReading(directory: editor.directory, session: editor.session, controls: editor.controls)
            media = EditorMedia(
                api: editor.api, directory: editor.directory, session: editor.session, controls: editor.controls)
            style = editor.style
        }

        private var editable: Bool { controls.editing && session.ready && session.editable && !blocked }

        func updateEditing() {
            let enabled = editable
            guard let view, view.isEditable != enabled else { return }
            let selection = view.selectedRange
            let offset = view.contentOffset
            if !enabled {
                view.endEditing(true)
                view.findInteraction?.dismissFindNavigator()
            }
            view.isEditable = enabled
            view.isSelectable = true
            if selection != view.selectedRange && NSMaxRange(selection) <= view.textStorage.length {
                view.selectedRange = selection
            }
            if offset != view.contentOffset { view.setContentOffset(offset, animated: false) }
            expectedRange = nil
            typingEnd = nil
            invalidate()
        }

        func reload(selection: NSRange? = nil) {
            guard let view else { return }
            expectedRange = nil
            typingEnd = nil
            applying = true
            defer { applying = false }
            checkpoints = EditorFountain.Checkpoints()
            let source = session.text
            do {
                let next = try EditorProjection.parse(source, plain: style.plain)
                let visible = next.display(source)
                let target = selection.map(next.visible) ?? view.selectedRange
                controls.projection = next
                if !view.textStorage.string.utf8.elementsEqual(visible.utf8) {
                    view.unmarkText()
                    view.textStorage.setAttributedString(NSAttributedString(string: visible, attributes: style.base))
                }
                if NSMaxRange(target) <= view.textStorage.length { view.selectedRange = target }
                blocked = false
            } catch {
                blocked = true
                DispatchQueue.main.async { self.controls.problem = error.localizedDescription }
            }
            revision = session.revision
            updateEditing()
            refreshSyntax(opening: true)
            invalidate()
        }

        private func refreshSyntax(opening: Bool = false) {
            guard let view else { return }
            media.refresh(view.textStorage, markdown: style.format == "md", opening: opening) { [weak self] in
                self?.invalidate()
            }
            if media.awaitingTables { view.alpha = 0 }
            completionScan?.cancel()
            let ink = style.format == "ink"
            guard style.format == "fountain" || ink else { return }
            completionScan = Task { [weak self, weak view] in
                do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
                guard let source = view?.textStorage.string else { return }
                let (names, blocks) = await Task.detached(priority: .utility) {
                    ink
                        ? (EditorInk.targets(in: source), EditorInk.blockComments(in: source))
                        : (EditorFountain.names(in: source), [NSRange]())
                }.value
                guard !Task.isCancelled else { return }
                if self?.controls.inkBlocks != blocks {
                    self?.controls.inkBlocks = blocks
                    self?.invalidate()
                }
                if !ink, let self, names != self.candidates {
                    self.speakers = SpeakerInk.assign(names, keeping: self.speakers)
                    self.invalidate()
                }
                self?.candidates = names
                self?.schedule()
            }
        }

        private func suggest(in view: UITextView) {
            guard ["fountain", "ink"].contains(style.format), view.isFirstResponder, view.isEditable,
                view.selectedRange.length == 0,
                let cue = controls.completion(ink: style.format == "ink")
            else {
                if !controls.suggestions.isEmpty { controls.suggestions = [] }
                return
            }
            let typed = cue.typed.lowercased()
            let next = Array(
                candidates.lazy.filter { $0.lowercased().hasPrefix(typed) && $0.lowercased() != typed }.prefix(6))
            if controls.suggestions != next { controls.suggestions = next }
        }

        // Reject a native edit that no longer has a valid destination. Never
        // mutate NSTextStorage recursively during its own processing callback.
        private func restore(_ message: String? = nil, selection: NSRange? = nil) {
            blocked = true
            DispatchQueue.main.async { [weak self] in
                guard let self, self.blocked else { return }
                self.reload(selection: selection)
                if let message { self.controls.problem = message }
            }
        }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            reading.interacted()
            guard acceptsInput else { return false }
            // Never let a hardware caret, deletion or native paste edit an
            // invisible delimiter. Whole-table selections can still be removed.
            if style.format == "md",
                media.marks.intersecting(NSRange(location: range.location, length: max(1, range.length))).contains(
                    where: {
                        $0.kind == .table
                            && (range.location > $0.range.location || NSMaxRange(range) < NSMaxRange($0.range))
                    })
            {
                return false
            }
            if controls.projection.source(range).length != range.length {
                controls.problem = "This selection crosses a conversation. Edit one side at a time."
                return false
            }
            if style.format == "md", text == "\n", range.length == 0, textView.markedTextRange == nil,
                !media.marks.intersecting(NSRange(location: range.location, length: 1)).contains(where: {
                    $0.kind == .literal
                }),
                let command = EditorCommand.continueList(
                    at: range.location, in: textView.textStorage.mutableString, map: controls.projection)
            {
                submit(command)
                return false
            }
            expectedRange = range
            return true
        }

        // During an optimistic rename a visible Markdown literal may still
        // be a plain-text record on disk, or vice versa. Keep the usual
        // incremental path when the two formats agree.
        private func preservesStoredRecords(_ changes: [TextEdit]) -> Bool {
            guard controls.projection.hasMarkers, style.plain != session.storedPlain else { return true }
            let plain = session.storedPlain
            guard let stored = try? EditorProjection.parse(session.text, plain: plain) else { return false }
            return stored.records.isEmpty || stored.validated(changes, in: session.text, plain: plain) != nil
        }

        // Observe the actual mutation, including IME, dictation, native Find
        // replacements and undo. shouldChangeTextIn is only a preflight.
        func textStorage(
            _ store: NSTextStorage, didProcessEditing mask: NSTextStorage.EditActions,
            range: NSRange, changeInLength delta: Int
        ) {
            guard mask.contains(.editedCharacters), !applying, !blocked else { return }
            guard acceptsInput, range.length >= delta,
                NSMaxRange(range) <= store.length
            else {
                restore()
                return
            }
            let projection = controls.projection
            let actual = projection.changedText(
                in: session.text,
                range: NSRange(location: range.location, length: range.length - delta),
                replacement: store.mutableString.substring(with: range), preferred: expectedRange)
            expectedRange = nil
            guard let actual else {
                restore()
                return
            }
            let old = actual.range
            let raw = actual.text
            if old.length == 0 && raw.isEmpty { return }
            let replacement = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(
                of: "\r", with: "\n")
            guard let changes = projection.replacements(old, text: replacement, in: session.text) else {
                restore("This selection crosses a conversation. Edit one side at a time.")
                return
            }
            guard preservesStoredRecords(changes) else {
                restore("This change would alter a conversation in the saved format. Finish the rename first.")
                return
            }
            // For a split paste the trailing insertion runs first. The
            // leading insertion then shifts the final source caret.
            let change = changes[0]
            let caret = NSRange(location: change.range.location + replacement.utf16.count, length: 0)
            let removed =
                projection.hasMarkers && old.length > 0
                ? String(
                    decoding: session.text.utf16.dropFirst(change.range.location).prefix(old.length), as: UTF16.self)
                : ""
            let inserted = NSRange(location: old.location, length: raw.utf16.count)
            var next = projection
            var redraw = replacement != raw
            if changes.count > 1
                || !next.advance(change, removed: removed, nearby: nearby(store, inserted), source: session.text)
            {
                // TextKit has already changed its buffer. Validate before
                // touching the replica, including deletions that would leave
                // a backslash immediately before an otherwise intact record.
                guard let parsed = projection.validated(changes, in: session.text, plain: style.plain) else {
                    restore("This change would alter a conversation. Edit one side at a time.")
                    return
                }
                next = parsed
                redraw = redraw || !parsed.projects(changes, from: projection)
            }
            // Consecutive insertions and backspaces form one typing group.
            // A moved caret starts a separate undo item.
            if typingEnd != old.location && typingEnd != NSMaxRange(old) { session.stopCapturing() }
            typingEnd = old.location + replacement.utf16.count
            if changes.count > 1 { session.stopCapturing() }
            guard session.edit(changes) else {
                restore(session.editProblem ?? "Locdoc could not accept this edit. Check the sync status.")
                return
            }
            revision = session.revision
            if changes.count > 1 { session.stopCapturing() }
            if redraw && !next.display(session.text).utf8.elementsEqual(store.string.utf8) {
                restore(selection: caret)
                return
            }
            controls.projection = next
            let visibleEdit = TextEdit(range: old, text: replacement)
            media.moved(visibleEdit)
            let insertedTable =
                style.format == "md" && replacement.contains("|") && replacement.contains("\n")
                && replacement.contains("---")
            refreshSyntax(opening: insertedTable)
            if insertedTable {
                invalidate()
            } else if style.format == "fountain" {
                checkpoints.invalidate(from: old.location, in: store.mutableString)
                invalidate()
            } else if let previous = painted, !media.showingTables, dirtyLine == nil,
                NSIntersectionRange(previous, old) == old
                    || old.length == 0 && NSLocationInRange(old.location, previous)
            {
                painted = NSRange(location: previous.location, length: previous.length + delta)
                dirtyLine = store.mutableString.lineRange(for: inserted)
                schedule()
            } else {
                invalidate()
            }
        }

        private func nearby(_ store: NSTextStorage, _ range: NSRange) -> String {
            let start = max(0, range.location - 10)
            let end = min(store.length, NSMaxRange(range) + 10)
            return store.mutableString.substring(with: NSRange(location: start, length: end - start))
        }

        private var acceptsInput: Bool { editable && view?.isEditable == true && revision == session.revision }

        private var acceptsDirectEdit: Bool {
            acceptsInput && view?.markedTextRange == nil
        }

        var canUndo: Bool { acceptsDirectEdit && session.canUndo }
        var canRedo: Bool { acceptsDirectEdit && session.canRedo }

        func history(redo: Bool) {
            guard redo ? canRedo : canUndo else { return }
            do {
                let tables = media.showingTables
                try media.preservingTableSorts {
                    if redo { try session.redo(plain: style.plain) } else { try session.undo(plain: style.plain) }
                }
                if tables {
                    // A structural undo can replace the table's first pipe.
                    // Rebuild the mark before the next paint hides its source.
                    refreshSyntax(opening: true)
                    invalidate()
                }
                if let view { view.scrollRangeToVisible(view.selectedRange) }
            } catch { controls.problem = error.localizedDescription }
        }

        func submit(_ command: EditorCommand) {
            guard let view, acceptsInput else { return }
            guard !command.changes.isEmpty else { return }
            guard preservesStoredRecords(command.changes),
                controls.projection.records.isEmpty
                    || controls.projection.validated(command.changes, in: session.text, plain: style.plain) != nil
            else {
                controls.problem = "This change would alter a conversation. Edit one side at a time."
                return
            }
            session.stopCapturing()
            defer { session.stopCapturing() }
            guard session.edit(command.changes) else {
                controls.problem = session.editProblem ?? "Locdoc could not apply this change."
                return
            }
            remote(command.changes)
            if NSMaxRange(command.selection) <= view.textStorage.length { view.selectedRange = command.selection }
        }

        func remote(_ changes: [TextEdit]) {
            guard let view else { return }
            let initial = controls.projection.source(view.selectedRange)
            let target = changes.reduce(initial) { EditorProjection.moved($0, by: $1) }
            if blocked {
                reload(selection: target)
                return
            }
            expectedRange = nil
            typingEnd = nil
            applying = true
            defer { applying = false }
            view.unmarkText()
            let storage = view.textStorage
            var projection = controls.projection
            var reparse = false
            storage.beginEditing()
            for change in changes {
                let visible = projection.visible(change.range)
                guard NSMaxRange(visible) <= storage.length, visible.length == change.range.length else {
                    reparse = true
                    break
                }
                let removed = projection.hasMarkers ? storage.mutableString.substring(with: visible) : ""
                media.moved(TextEdit(range: visible, text: change.text))
                storage.replaceCharacters(in: visible, with: change.text)
                let range = NSRange(location: visible.location, length: change.text.utf16.count)
                if style.format == "fountain" {
                    checkpoints.invalidate(from: visible.location, in: storage.mutableString)
                }
                let context = nearby(storage, range)
                if (projection.hasMarkers && changes.count > 1)
                    || !projection.advance(change, removed: removed, nearby: context, source: session.text)
                {
                    reparse = true
                    break
                }
            }
            storage.endEditing()
            let selection = projection.visible(target)
            if reparse || NSMaxRange(selection) > storage.length {
                reload(selection: target)
                return
            }
            controls.projection = projection
            revision = session.revision
            view.selectedRange = selection
            refreshSyntax()
            invalidate()
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool { true }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            var target = touch.view
            while let current = target, current !== view {
                if current is UIControl || current is EditorTablePreview || current is CSVPreview { return false }
                target = current.superview
            }
            return true
        }

        @objc func tap(_ gesture: UITapGestureRecognizer) {
            controls.link = nil
            if note != nil { controls.dismissNote += 1 }
            guard let view, !blocked, view.markedTextRange == nil, style.format == "md" else { return }
            let point = gesture.location(in: view)
            for case let table as EditorTablePreview in view.subviews { table.clearSelection() }
            if placeCaretBelowTable(at: point) { return }
            let local = CGPoint(x: point.x - view.textContainerInset.left, y: point.y - view.textContainerInset.top)
            let manager = view.layoutManager
            let glyph = manager.glyphIndex(for: local, in: view.textContainer)
            guard glyph < manager.numberOfGlyphs,
                manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: view.textContainer)
                    .insetBy(dx: -4, dy: -8).contains(local)
            else { return }
            let index = manager.characterIndexForGlyph(at: glyph)
            guard
                let mark = media.marks.intersecting(NSRange(location: index, length: 1)).first(where: {
                    $0.kind == .link || $0.kind == .csv
                }),
                NSMaxRange(mark.range) <= view.textStorage.length
            else { return }
            if mark.kind == .csv {
                media.openCSV(mark)
                return
            }
            if mark.kind == .link {
                let source = view.textStorage.mutableString.substring(with: mark.range)
                let label = source.hasPrefix("[") ? String(source.dropFirst().prefix { $0 != "]" }) : source
                controls.link = EditorLinkTarget(
                    raw: mark.value, label: label,
                    point: CGPoint(x: point.x - view.bounds.minX, y: point.y - view.bounds.minY))
            }
        }

        // Without a blank line Markdown treats the next sentence as another
        // table row. Only an explicit tap can create that separation.
        @discardableResult
        func placeCaretBelowTable(at point: CGPoint) -> Bool {
            guard let view, style.format == "md", let paragraph = media.paragraphBelowTable(at: point, in: view)
            else { return false }
            guard acceptsDirectEdit else { return true }
            let end = view.textStorage.length
            if paragraph.missing > 0 {
                let source = controls.projection.source(NSRange(location: end, length: 0))
                let edit = TextEdit(range: source, text: String(repeating: "\n", count: paragraph.missing))
                submit(EditorCommand(changes: [edit], selection: NSRange(location: paragraph.first, length: 0)))
                guard view.textStorage.length == paragraph.first else { return true }
            }
            let nearest = view.closestPosition(to: point).map { view.offset(from: view.beginningOfDocument, to: $0) }
            let target = NSRange(location: max(paragraph.first, nearest ?? paragraph.first), length: 0)
            view.becomeFirstResponder()
            view.selectedRange = target
            view.typingAttributes = style.base
            // UIKit's simultaneous tap recognizer can finish by selecting
            // the last hidden glyph. Restore only this unchanged interaction.
            let version = revision
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let view, self.view === view, view.isFirstResponder, acceptsDirectEdit,
                    revision == version, view.selectedRange.location < paragraph.first
                else { return }
                view.selectedRange = target
                view.typingAttributes = style.base
            }
            view.scrollRangeToVisible(target)
            return true
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard !applying, !blocked else { return }
            session.select(controls.projection.source(textView.selectedRange))
            schedule()
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            session.select(nil)
            schedule()
        }
        func textViewDidBeginEditing(_ textView: UITextView) {
            reading.interacted()
            schedule()
        }
        func positionTables(in view: UITextView) {
            media.positionTables(in: view)
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            controls.link = nil
            reading.interacted()
        }
        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            reading.scroll()
            schedule()
        }
        func invalidate() {
            painted = nil
            dirtyLine = nil
            schedule()
        }

        func schedule() {
            guard !scheduled else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scheduled = false
                self.paint()
            }
        }

        private func paint() {
            guard let view, !blocked, view.markedTextRange == nil, view.bounds.width > 0, view.bounds.height > 0 else {
                return
            }
            guard !media.awaitingTables else { return }
            defer { if view.alpha != 1 { view.alpha = 1 } }
            let margin: CGFloat = style.playing ? 20 : 22
            let inset = UIEdgeInsets(
                top: 20 + media.leadingSpace(view.textStorage), left: margin,
                bottom: style.scroll ? max(24, view.bounds.height / 2) : 24, right: margin)
            if view.textContainerInset != inset {
                view.textContainerInset = inset
                painted = nil
            }
            let manager = view.layoutManager
            let rect = view.bounds.offsetBy(dx: -view.textContainerInset.left, dy: -view.textContainerInset.top)
            let glyphs = manager.glyphRange(forBoundingRect: rect, in: view.textContainer)
            let visible = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            if note != nil { reading.interacted() }
            let page = reading.beginChapter(in: view) ?? visible
            let active = view.isEditable && view.isFirstResponder ? view.selectedRange.location : nil
            let line = active.map {
                view.textStorage.mutableString.lineRange(for: NSRange(location: $0, length: 0)).location
            }
            if activeLine != line || painted.map({ NSIntersectionRange($0, page) != page }) != false {
                activeLine = line
                let start = max(0, page.location - 1024)
                let end = min(view.textStorage.length, NSMaxRange(page) + 1024)
                let range = view.textStorage.mutableString.lineRange(for: NSRange(location: start, length: end - start))
                painted = range
                dirtyLine = range
            }
            if let range = dirtyLine {
                dirtyLine = nil
                style.paint(
                    view.textStorage, range, active: active, marks: media.marks.intersecting(range),
                    inkBlocks: controls.inkBlocks,
                    speakers: speakers, taskButtons: true, column: max(1, view.bounds.width - margin * 2),
                    checkpoints: checkpoints)
                media.reserve(view, range, style: style)
                if let note {
                    let passage = NSIntersectionRange(controls.projection.visible(note), range)
                    if passage.length > 0 {
                        view.textStorage.addAttribute(
                            .backgroundColor, value: UIColor(LD.color(0xf7eac0, 0x66572c)), range: passage)
                    }
                }
                // TextKit lays out inserted characters before the next viewport
                // paint. Carry the paragraph geometry through that first pass
                // without inheriting hidden markers, links or comment padding.
                var typing = style.base
                if let active, active > 0, active <= view.textStorage.length,
                    view.textStorage.mutableString.character(at: active - 1) != 10
                {
                    let index = active - 1
                    typing[.paragraphStyle] =
                        view.textStorage.attribute(Self.gap, at: index, effectiveRange: nil)
                        ?? view.textStorage.attribute(.paragraphStyle, at: index, effectiveRange: nil)
                }
                view.typingAttributes = typing
            }
            suggest(in: view)
            reading.align(view)
            placeConversation(in: view)
            media.show(in: view, visible: visible)
            drawMarkers(in: view, visible: visible)
            drawPeers(in: view, visible: visible)
        }

        private func placeConversation(in view: UITextView) {
            let storage = view.textStorage
            let moved = note != placedNote || noteHeight != placedHeight
            if moved, placedNote != nil {
                storage.enumerateAttribute(Self.gap, in: NSRange(location: 0, length: storage.length)) {
                    value, range, _ in
                    guard let style = value as? NSParagraphStyle else { return }
                    storage.removeAttribute(Self.gap, range: range)
                    storage.addAttribute(.paragraphStyle, value: style, range: range)
                }
            }
            placedNote = note
            placedHeight = noteHeight
            guard let note else {
                if view.contentInset.bottom != 0 { view.contentInset.bottom = 0 }
                return
            }
            let visible = controls.projection.visible(note)
            let offset = min(storage.length, NSMaxRange(visible))
            let line = storage.mutableString.lineRange(for: NSRange(location: offset, length: 0))
            if line.length > 0, storage.attribute(Self.gap, at: line.location, effectiveRange: nil) == nil {
                let original =
                    storage.attribute(.paragraphStyle, at: line.location, effectiveRange: nil) as? NSParagraphStyle
                    ?? .default
                if let expanded = original.mutableCopy() as? NSMutableParagraphStyle {
                    expanded.paragraphSpacing += noteHeight + 4
                    storage.addAttributes([Self.gap: original, .paragraphStyle: expanded], range: line)
                }
            }
            let end = max(line.location, NSMaxRange(line) - 1)
            guard let point = view.position(from: view.beginningOfDocument, offset: end) else { return }
            // TextKit includes paragraph spacing in the trailing caret.
            // Anchor the composer at the start of its reserved space.
            let gap = line.length > 0 ? noteHeight + 4 : 0
            let y = view.caretRect(for: point).maxY - gap + 2
            let extra = NSMaxRange(line) == storage.length ? noteHeight + 12 : 0
            if view.contentInset.bottom != extra { view.contentInset.bottom = extra }
            if moved && (y < view.bounds.minY || y + noteHeight > view.bounds.maxY) {
                view.setContentOffset(
                    CGPoint(x: 0, y: max(0, y - max(28, view.bounds.height - noteHeight - 16))), animated: false)
            }
            let top = y - view.bounds.minY
            if controls.noteTop != top { controls.noteTop = top }
        }

        private func drawMarkers(in view: UITextView, visible: NSRange) {
            // The hidden span can include whitespace or several records.
            // Anchor the button to the first actual record character in Yrs.
            var count = 0
            for (offset, group) in controls.projection.markers(in: visible) {
                guard let record = group.first,
                    let point = view.position(from: view.beginningOfDocument, offset: offset)
                else { continue }
                if count == markers.count {
                    let button = ConversationButton(frame: .zero)
                    button.setImage(UIImage(named: "ph-ChatCircle")?.withRenderingMode(.alwaysTemplate), for: .normal)
                    button.imageView?.contentMode = .scaleAspectFit
                    button.accessibilityLabel = "Open conversation"
                    button.addTarget(self, action: #selector(openMarker(_:)), for: .touchUpInside)
                    view.addSubview(button)
                    markers.append(button)
                }
                let caret = view.caretRect(for: point)
                let button = markers[count]
                if button.revision != session.revision || button.sourceOffset != record.location {
                    button.revision = session.revision
                    button.sourceOffset = record.location
                    func position(_ range: NSRange) -> EditorAnchor.Position.ID? {
                        try? JSONDecoder().decode(EditorAnchor.Position.self, from: session.position(range.location))
                            .item
                    }
                    // Several threads may collapse to the same caret. Give each
                    // its own action instead of stacking inaccessible buttons.
                    button.item = group.count == 1 ? position(record) : nil
                    button.menu =
                        group.count == 1
                        ? nil
                        : UIMenu(
                            children: group.enumerated().compactMap { index, range in
                                guard let item = position(range) else { return nil }
                                return UIAction(title: "Conversation \(index + 1)") { [weak self] _ in self?.open(item)
                                }
                            })
                    button.showsMenuAsPrimaryAction = group.count > 1
                }
                button.frame = CGRect(
                    x: min(view.bounds.width - 22, caret.maxX + 1), y: caret.midY - 10, width: 20, height: 20)
                count += 1
            }
            while markers.count > count { markers.removeLast().removeFromSuperview() }
        }

        @objc private func openMarker(_ sender: UIButton) {
            guard let item = (sender as? ConversationButton)?.item else { return }
            open(item)
        }

        private func open(_ item: EditorAnchor.Position.ID) {
            if controls.marker == item { controls.dismissNote += 1 } else { controls.marker = item }
        }

        private func drawPeers(in view: UITextView, visible: NSRange) {
            var index = 0
            for person in people {
                guard let selection = person.selection else { continue }
                let range = controls.projection.visible(selection)
                guard range.location <= NSMaxRange(visible), NSMaxRange(range) >= visible.location else { continue }
                let lo = max(range.location, visible.location)
                let hi = min(NSMaxRange(range), NSMaxRange(visible))
                guard let start = view.position(from: view.beginningOfDocument, offset: lo),
                    let end = view.position(from: view.beginningOfDocument, offset: hi),
                    let selected = view.textRange(from: start, to: end)
                else { continue }
                let rgb = Int(person.color.dropFirst(), radix: 16) ?? 0x487495
                let color = UIColor(
                    red: CGFloat((rgb >> 16) & 255) / 255,
                    green: CGFloat((rgb >> 8) & 255) / 255,
                    blue: CGFloat(rgb & 255) / 255, alpha: 1)
                func overlay(_ frame: CGRect, _ tint: UIColor) {
                    if index == cursors.count {
                        let marker = UIView()
                        marker.isUserInteractionEnabled = false
                        view.addSubview(marker)
                        cursors.append(marker)
                    }
                    cursors[index].frame = frame
                    cursors[index].backgroundColor = tint
                    index += 1
                }
                if hi > lo {
                    for rect in view.selectionRects(for: selected) {
                        overlay(rect.rect, color.withAlphaComponent(0.16))
                    }
                }
                if hi == NSMaxRange(range) { overlay(view.caretRect(for: end), color) }
            }
            while cursors.count > index { cursors.removeLast().removeFromSuperview() }
        }
    }
}
