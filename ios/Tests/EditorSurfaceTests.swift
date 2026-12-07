#if canImport(UIKit)
    import UIKit
    import XCTest
    @testable import Locdoc

    @MainActor
    private final class TimedEdits: NSObject, @preconcurrency NSTextStorageDelegate {
        let editor: EditorSurface.Coordinator
        var duration = Duration.zero
        var longestRange = 0

        init(_ editor: EditorSurface.Coordinator) { self.editor = editor }

        func textStorage(
            _ storage: NSTextStorage, didProcessEditing mask: NSTextStorage.EditActions,
            range: NSRange, changeInLength delta: Int
        ) {
            longestRange = max(longestRange, range.length)
            duration += ContinuousClock().measure {
                editor.textStorage(storage, didProcessEditing: mask, range: range, changeInLength: delta)
            }
        }
    }

    final class EditorSurfaceTests: XCTestCase {
        @MainActor
        func testWrappedListTextAlignsWithItsLabelWhileReadingAndEditing() throws {
            let words = String(repeating: "word ", count: 14)
            let prefixes = ["- ", "  1. ", "     - [x] "]
            let source = prefixes.map { $0 + words }.joined(separator: "\n")
            let marks = try EditorMark.parse(source)
            XCTAssertTrue(marks.contains { $0.kind == .task })
            for face in ["JetBrains Mono", "IBM Plex Sans"] {
                let style = EditorStyle(format: "md", size: 15, face: face)
                let storage = NSTextStorage(string: source)
                let manager = NSLayoutManager()
                let container = NSTextContainer(size: CGSize(width: 180, height: 2000))
                container.lineFragmentPadding = 0
                storage.addLayoutManager(manager)
                manager.addTextContainer(container)
                var start = 0
                for prefix in prefixes {
                    let line = (source as NSString).lineRange(for: NSRange(location: start, length: 0))
                    for active in [nil, Optional(start + prefix.utf16.count)] {
                        style.paint(storage, line, active: active, marks: marks, taskButtons: true)
                        manager.ensureLayout(for: container)
                        let first = manager.glyphIndexForCharacter(at: start + prefix.utf16.count)
                        var fragment = NSRange()
                        _ = manager.lineFragmentRect(forGlyphAt: first, effectiveRange: &fragment)
                        func x(_ glyph: Int) -> CGFloat {
                            manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container).minX
                        }
                        let zero = ("0" as NSString).size(withAttributes: style.base).width
                        let expected = prefix.contains("[x]") ? 28 + zero * 6 : zero * CGFloat(prefix.count)
                        XCTAssertEqual(x(first), expected, accuracy: 1, "\(face) \(prefix)")
                        XCTAssertEqual(x(NSMaxRange(fragment)), x(first), accuracy: 1, "\(face) \(prefix)")
                        XCTAssertEqual(storage.string, source)
                    }
                    start = NSMaxRange(line)
                }
            }
        }

        @MainActor
        func testExplicitParagraphsRespectSpacingButListContinuationsAndCodeStayTight() throws {
            let source = "one\ntwo\n\n- item\n  continuation\n- next\n\n```\n- code\n```\n"
            let marks = try EditorMark.parse(source)
            let storage = NSTextStorage(string: source)
            for format in ["md", "txt"] {
                for spacing in [0.0, 0.5] {
                    let style = EditorStyle(
                        format: format, size: 16, face: "JetBrains Mono", lineHeight: 2, spacing: spacing)
                    style.paint(
                        storage, NSRange(location: 0, length: storage.length), active: 1,
                        marks: format == "md" ? marks : [])
                    func paragraph(_ fragment: String) throws -> NSParagraphStyle {
                        let offset = (source as NSString).range(of: fragment).location
                        return try XCTUnwrap(
                            storage.attribute(.paragraphStyle, at: offset, effectiveRange: nil)
                                as? NSParagraphStyle)
                    }
                    for line in ["one", "two", "continuation", "- next"] {
                        XCTAssertEqual(try paragraph(line).paragraphSpacing, 32 * spacing)
                    }
                    let expected = format == "md" ? 0 : 32 * spacing
                    XCTAssertEqual(try paragraph("- item").paragraphSpacing, expected)
                    XCTAssertEqual(try paragraph("- code").paragraphSpacing, expected)
                    XCTAssertEqual(try paragraph("- code").headIndent, 0)
                    XCTAssertEqual(try paragraph("\n- item").paragraphSpacing, 0)
                }
            }
        }

        @MainActor
        func testNativeChangesSurviveReopenAndProtectConversations() async throws {
            let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
            addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
            let document = try await SyncSession.create(path: "Draft.md", directory: directory)
            // A file URL cannot be used as an HTTP API. Exercise offline operation
            // without a fixture that might connect to someone's running service.
            let api = API(origin: directory, token: nil)
            let session = SyncSession(id: document.id, api: api, directory: directory)
            let run = Task { await session.run() }
            defer { run.cancel() }
            for _ in 0..<100 where !session.editable { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(session.editable)
            let record = "[[comment(A): Keep me]]"
            XCTAssertTrue(session.edit(TextEdit(range: NSRange(location: 0, length: 0), text: "A" + record + "B")))
            let controls = EditorControls(editing: true)
            let surface = EditorSurface(
                session: session, controls: controls, api: api, directory: directory,
                style: EditorStyle(format: "md", size: 15, face: "JetBrains Mono"))
            let coordinator = surface.makeCoordinator()
            let view = UITextView(usingTextLayoutManager: false)
            controls.view = view
            view.textStorage.delegate = coordinator
            view.delegate = coordinator
            coordinator.reload()
            XCTAssertEqual(view.text, "AB")
            XCTAssertFalse(
                coordinator.textView(view, shouldChangeTextIn: NSRange(location: 0, length: 2), replacementText: ""))
            view.textStorage.replaceCharacters(in: NSRange(location: 1, length: 0), with: "🍊")
            XCTAssertEqual(session.text, "A🍊" + record + "B")
            let revision = session.revision
            // A native replacement may bypass shouldChangeTextIn. Replacing
            // the preceding character with a backslash would escape the record.
            view.textStorage.replaceCharacters(in: NSRange(location: 1, length: 2), with: "\\")
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            XCTAssertEqual(session.revision, revision)
            XCTAssertEqual(session.text, "A🍊" + record + "B")
            XCTAssertEqual(view.text, "A🍊B")
            controls.problem = nil
            view.selectedRange = NSRange(location: 3, length: 1)
            let passage = try XCTUnwrap(controls.passage(session))
            let incoming = TextEdit(range: NSRange(location: 0, length: 0), text: "אב")
            XCTAssertTrue(session.edit(incoming))
            coordinator.remote([incoming])
            XCTAssertEqual(view.text, "אבA🍊B")
            XCTAssertEqual(view.selectedRange, NSRange(location: 5, length: 1))
            XCTAssertEqual(passage.anchor.resolve(session), controls.projection.source(view.selectedRange))
            run.cancel()
            await run.value
            XCTAssertFalse(session.editable)
            XCTAssertFalse(coordinator.textView(view, shouldChangeTextIn: view.selectedRange, replacementText: ""))
            let reopened = try await SyncStore(directory: directory).load(document.id)
            XCTAssertEqual(reopened?.text, "אבA🍊" + record + "B")
        }

        @MainActor
        func testLocalAndRemoteChangesReclassifyRecordsBeforeFurtherEditing() async throws {
            let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
            addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
            let document = try await SyncSession.create(path: "Records.md", directory: directory)
            let api = API(origin: directory, token: nil)
            let session = SyncSession(id: document.id, api: api, directory: directory)
            let run = Task { await session.run() }
            defer { run.cancel() }
            for _ in 0..<100 where !session.editable { try await Task.sleep(for: .milliseconds(20)) }
            let initial = "   [[comment(Sam): ]]"
            XCTAssertTrue(session.edit(TextEdit(range: NSRange(), text: initial)))
            let controls = EditorControls(editing: true)
            let surface = EditorSurface(
                session: session, controls: controls, api: api, directory: directory,
                style: EditorStyle(format: "md", size: 12, face: "JetBrains Mono"))
            let coordinator = surface.makeCoordinator()
            let view = surface.makeView(coordinator)
            defer { EditorSurface.dismantleUIView(view, coordinator: coordinator) }
            let end = (initial as NSString).range(of: "]]").location
            view.textStorage.replaceCharacters(in: NSRange(location: end, length: 0), with: "X")
            // TextKit must finish processing before the changed projection is installed.
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            XCTAssertEqual(view.text, "")
            XCTAssertEqual(controls.projection.records.count, 1)
            let indent = TextEdit(range: NSRange(), text: " ")
            XCTAssertTrue(session.edit(indent))
            coordinator.remote([indent])
            XCTAssertEqual(view.text, "    [[comment(Sam): X]]")
            XCTAssertTrue(controls.projection.records.isEmpty)
            let unindent = TextEdit(range: NSRange(location: 0, length: 1), text: "")
            XCTAssertTrue(session.edit(unindent))
            coordinator.remote([unindent])
            XCTAssertEqual(view.text, "")
            XCTAssertEqual(controls.projection.records.count, 1)
            run.cancel()
            await run.value
        }

        @MainActor
        func testPartialFountainPaintMatchesWholeOmission() throws {
            let style = EditorStyle(format: "fountain", size: 15, face: "Courier Prime")
            let text = "/*\n" + String(repeating: "Omitted.\n\n", count: 400) + "INT. ROOM\n*/"
            let scene = (text as NSString).range(of: "INT. ROOM")
            func font(_ range: NSRange) throws -> String {
                let storage = NSTextStorage(string: text)
                style.paint(storage, range, active: nil)
                return try XCTUnwrap(storage.attribute(.font, at: scene.location, effectiveRange: nil) as? UIFont)
                    .fontName
            }
            XCTAssertEqual(try font(scene), try font(NSRange(location: 0, length: text.utf16.count)))
        }

        @MainActor
        func testMarkerTracksItsRecordAndOffersBothThreadsAtOneCaret() async throws {
            let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
            addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
            let document = try await SyncSession.create(path: "Draft.txt", directory: directory)
            let api = API(origin: directory, token: nil)
            let session = SyncSession(id: document.id, api: api, directory: directory)
            let run = Task { await session.run() }
            defer { run.cancel() }
            for _ in 0..<100 where !session.editable { try await Task.sleep(for: .milliseconds(20)) }
            let source = "Text[[comment(A): One]]\n\n[[comment(B): Two]]\nTail[[comment(C): Three]]"
            XCTAssertTrue(session.edit(TextEdit(range: NSRange(location: 0, length: 0), text: source)))
            let controls = EditorControls(editing: true)
            let surface = EditorSurface(
                session: session, controls: controls, api: api, directory: directory,
                style: EditorStyle(format: "txt", size: 15, face: "JetBrains Mono"))
            let coordinator = surface.makeCoordinator()
            let view = surface.makeView(coordinator)
            defer { withExtendedLifetime(coordinator) {} }
            view.frame = CGRect(x: 0, y: 0, width: 350, height: 600)
            func buttons() async -> [UIButton] {
                view.setNeedsLayout()
                view.layoutIfNeeded()
                await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
                return view.subviews.compactMap { $0 as? UIButton }.filter {
                    $0.accessibilityLabel == "Open conversation"
                }
            }
            let initial = await buttons()
            XCTAssertEqual(initial.count, 2)
            XCTAssertEqual(initial.first?.menu?.children.count, 2)
            let offset = (source as NSString).range(of: "[[comment(C)").location
            let id = try XCTUnwrap(
                JSONDecoder().decode(EditorAnchor.Position.self, from: session.position(offset)).item)
            try XCTUnwrap(initial.last).sendActions(for: .touchUpInside)
            XCTAssertEqual(controls.marker, id)
            controls.marker = nil
            let earlier = TextEdit(range: NSRange(location: 0, length: 0), text: "Earlier[[comment(D): Four]]\n\n")
            XCTAssertTrue(session.edit(earlier))
            coordinator.remote([earlier])
            let updated = await buttons()
            XCTAssertEqual(updated.count, 3)
            try XCTUnwrap(updated.last).sendActions(for: .touchUpInside)
            XCTAssertEqual(controls.marker, id)
        }

        @MainActor
        func testFirstLayoutPaintsAfterLoadingAtZeroSizeWithoutScrolling() async throws {
            let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
            addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
            let document = try await SyncSession.create(path: "Draft.md", directory: directory)
            let api = API(origin: directory, token: nil)
            let session = SyncSession(id: document.id, api: api, directory: directory)
            let run = Task { await session.run() }
            defer { run.cancel() }
            for _ in 0..<100 where !session.editable { try await Task.sleep(for: .milliseconds(20)) }
            let source = "## Heading\nFirst\nSecond\n\n1. " + String(repeating: "wrapped text ", count: 12)
            XCTAssertTrue(session.edit(TextEdit(range: NSRange(location: 0, length: 0), text: source)))
            let surface = EditorSurface(
                session: session, controls: EditorControls(editing: true), api: api, directory: directory,
                style: EditorStyle(format: "md", size: 15, face: "JetBrains Mono"))
            let coordinator = surface.makeCoordinator()
            let view = surface.makeView(coordinator)
            defer { withExtendedLifetime(coordinator) {} }
            // Drain the original scheduled paint while the view has no size.
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            view.frame = CGRect(x: 0, y: 0, width: 350, height: 600)
            view.setNeedsLayout()
            view.layoutIfNeeded()
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            let heading = try XCTUnwrap(view.textStorage.attribute(.font, at: 3, effectiveRange: nil) as? UIFont)
            XCTAssertGreaterThan(heading.pointSize, 15)
            let item = (source as NSString).range(of: "1.").location
            let paragraph = try XCTUnwrap(
                view.textStorage.attribute(.paragraphStyle, at: item, effectiveRange: nil) as? NSParagraphStyle)
            XCTAssertGreaterThan(paragraph.headIndent, 0)
            XCTAssertGreaterThan(paragraph.paragraphSpacing, 0)
            XCTAssertEqual(view.text, source)
            run.cancel()
            await run.value
        }

        @MainActor
        func testTypingMidwayThroughLongScreenplay() async throws {
            let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
            addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
            let document = try await SyncSession.create(path: "Long.fountain", directory: directory)
            let api = API(origin: directory, token: nil)
            let session = SyncSession(id: document.id, api: api, directory: directory)
            let run = Task { await session.run() }
            defer { run.cancel() }
            for _ in 0..<100 where !session.editable { try await Task.sleep(for: .milliseconds(20)) }
            let scene = "INT. LIBRARY - DAY\n\nSAM\nIs that the last page?\n\n"
            let half = String(repeating: scene, count: 5400)
            let source = half + half + "[[comment(A): Last scene]]"
            XCTAssertGreaterThan(source.utf8.count, 500_000)
            XCTAssertTrue(session.edit(TextEdit(range: NSRange(location: 0, length: 0), text: source)))
            let controls = EditorControls(editing: true)
            let surface = EditorSurface(
                session: session, controls: controls, api: api, directory: directory,
                style: EditorStyle(format: "fountain", size: 15, face: "JetBrains Mono"))
            let coordinator = surface.makeCoordinator()
            let view = UITextView(usingTextLayoutManager: false)
            view.frame = CGRect(x: 0, y: 0, width: 393, height: 610)
            view.layoutManager.allowsNonContiguousLayout = true
            controls.view = view
            coordinator.reload()
            let timer = TimedEdits(coordinator)
            view.textStorage.delegate = timer
            let start = half.utf16.count
            view.selectedRange = NSRange(location: start, length: 0)
            let elapsed = ContinuousClock().measure {
                for i in 0..<100 {
                    view.textStorage.replaceCharacters(in: NSRange(location: start + i, length: 0), with: "x")
                }
            }
            print("100 synchronous TextKit → replica insertions (no layout or disk wait): \(elapsed)")
            print("Editor delegate time: \(timer.duration), longest replacement: \(timer.longestRange) UTF-16 units")
            view.textStorage.delegate = nil
            run.cancel()
            await run.value
            let reopened = try await SyncStore(directory: directory).load(document.id)
            XCTAssertTrue(
                reopened?.text == half + String(repeating: "x", count: 100) + half + "[[comment(A): Last scene]]")
        }

        @MainActor
        func testQueuedFormatRenameProtectsBothGrammarsForHistoryTypingAndCommands() async throws {
            let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
            addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
            let document = try await SyncSession.create(path: "Records.md", directory: directory)
            let api = API(origin: directory, token: nil)
            let session = SyncSession(id: document.id, api: api, directory: directory)
            let run = Task { await session.run() }
            defer { run.cancel() }
            for _ in 0..<100 where !session.editable { try await Task.sleep(for: .milliseconds(20)) }
            let original = "`[[comment(Sam): hello]]`"
            XCTAssertTrue(session.edit(TextEdit(range: NSRange(), text: original)))
            let controls = EditorControls(editing: true)
            let surface = EditorSurface(
                session: session, controls: controls, api: api, directory: directory,
                style: EditorStyle(format: "txt", size: 12, face: "JetBrains Mono"))
            let coordinator = surface.makeCoordinator()
            let view = surface.makeView(coordinator)
            defer { EditorSurface.dismantleUIView(view, coordinator: coordinator) }
            let history = try XCTUnwrap(view.undoManager)
            XCTAssertEqual(controls.projection.records.count, 1)
            history.undo()
            XCTAssertEqual(session.text, original)
            XCTAssertTrue(controls.problem?.contains("conversation") == true)

            XCTAssertTrue(history.canUndo)
            XCTAssertFalse(history.canRedo)
            // Returning to Markdown makes the same bytes literal. Retry
            // the refused operation, then queue the plain-text rename again.
            coordinator.style = EditorStyle(format: "md", size: 12, face: "JetBrains Mono")
            coordinator.reload()
            history.undo()
            XCTAssertEqual(session.text, "")
            history.redo()
            XCTAssertEqual(session.text, original)
            session.stopCapturing()
            let body = (original as NSString).range(of: "hello")
            view.textStorage.replaceCharacters(in: body, with: "edited")
            XCTAssertTrue(session.text.contains("edited"))
            history.undo()
            XCTAssertEqual(session.text, original)
            coordinator.style = EditorStyle(format: "txt", size: 12, face: "JetBrains Mono")
            coordinator.reload()
            controls.problem = nil
            history.redo()
            XCTAssertEqual(session.text, original)
            XCTAssertTrue(controls.problem?.contains("conversation") == true)

            XCTAssertTrue(history.canUndo)
            XCTAssertTrue(history.canRedo)
            coordinator.style = EditorStyle(format: "md", size: 12, face: "JetBrains Mono")
            coordinator.reload()
            history.redo()
            XCTAssertTrue(session.text.contains("edited"))
            history.undo()
            XCTAssertEqual(session.text, original)
            history.undo()
            XCTAssertEqual(session.text, "")
            history.redo()
            XCTAssertEqual(session.text, original)
            coordinator.style = EditorStyle(format: "txt", size: 12, face: "JetBrains Mono")
            coordinator.reload()

            // Markdown still owns this second record. In plain text a
            // fence is ordinary prose, but on disk it would hide the thread.
            let record = "[[comment(Sam): keep]]"
            let insert = TextEdit(range: NSRange(), text: "Intro\n\n" + record + "\n")
            XCTAssertTrue(session.edit(insert))
            coordinator.remote([insert])
            let saved = session.text
            controls.problem = nil
            let fence = TextEdit(range: NSRange(), text: "```\n")
            coordinator.submit(EditorCommand(changes: [fence], selection: NSRange()))
            XCTAssertEqual(session.text, saved)
            XCTAssertNotNil(controls.problem)
            controls.problem = nil
            view.textStorage.replaceCharacters(in: NSRange(), with: fence.text)
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            XCTAssertEqual(session.text, saved)
            XCTAssertNotNil(controls.problem)
        }

        @MainActor
        func testRefusedPasteDoesNotReplaceSyncErrorOrBlockTheNextEdit() async throws {
            let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
            addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
            let document = try await SyncSession.create(path: "Paste.md", directory: directory)
            let session = SyncSession(id: document.id, api: API(origin: directory, token: nil), directory: directory)
            let run = Task { await session.run() }
            defer { run.cancel() }
            for _ in 0..<100 where !session.editable { try await Task.sleep(for: .milliseconds(20)) }
            let syncError = session.error
            let paste = TextEdit(range: NSRange(), text: String(repeating: "🍊", count: 1_250_001))
            XCTAssertFalse(session.edit(paste))
            XCTAssertTrue(session.editProblem?.contains("5 MB") == true)
            XCTAssertEqual(session.error, syncError)
            XCTAssertEqual(session.text, "")
            XCTAssertTrue(session.edit(TextEdit(range: NSRange(), text: "shorter")))
            XCTAssertNil(session.editProblem)
            XCTAssertEqual(session.error, syncError)
            XCTAssertEqual(session.text, "shorter")
        }

        @MainActor
        func testUIKitHistoryRechecksPermissionAndRestoresFormattingAtomically() async throws {
            let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
            addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
            let document = try await SyncSession.create(path: "History.md", directory: directory)
            let api = API(origin: directory, token: nil)
            let session = SyncSession(id: document.id, api: api, directory: directory)
            let run = Task { await session.run() }
            defer { run.cancel() }
            for _ in 0..<100 where !session.editable { try await Task.sleep(for: .milliseconds(20)) }
            let controls = EditorControls(editing: true)
            let surface = EditorSurface(
                session: session, controls: controls, api: api, directory: directory,
                style: EditorStyle(format: "md", size: 12, face: "JetBrains Mono"))
            let coordinator = surface.makeCoordinator()
            let view = surface.makeView(coordinator)
            defer { EditorSurface.dismantleUIView(view, coordinator: coordinator) }
            let history = try XCTUnwrap(view.undoManager)
            view.insertText("one")
            XCTAssertEqual(session.text, "one")
            let command = EditorCommand.wrap(
                NSRange(location: 0, length: 3), in: "one",
                map: controls.projection, before: "**", after: "**")
            coordinator.submit(command)
            XCTAssertEqual(view.text, "**one**")
            XCTAssertTrue(history.canUndo)
            history.undo()
            XCTAssertEqual(view.text, "one")
            XCTAssertTrue(history.canRedo)
            history.redo()
            XCTAssertEqual(view.text, "**one**")
            view.isEditable = false
            XCTAssertFalse(history.canUndo)
            history.undo()
            XCTAssertEqual(session.text, "**one**")
            view.isEditable = true
            history.undo()
            XCTAssertEqual(session.text, "one")
            run.cancel()
            await run.value
            // A keyboard command can keep a retained manager until the next
            // SwiftUI update. Both directions must refuse it immediately.
            XCTAssertFalse(history.canUndo)
            XCTAssertFalse(history.canRedo)
            history.redo()
            XCTAssertEqual(session.text, "one")
            history.undo()
            XCTAssertEqual(session.text, "one")
        }

        func testConcurrentCommentKeepsSelectionOnAcknowledgedID() throws {
            let local = "local-" + UUID().uuidString
            let before = [["id": "accepted", "localID": local]]
            let rows: [[String: Any]] = ["peer", "accepted"].map {
                [
                    "id": $0, "body": "Same words", "name": "Same author", "resolved": false,
                    "canResolve": true, "replies": [],
                ]
            }
            let incoming = try JSONSerialization.data(withJSONObject: ["comments": rows])
            let merged = try CommentJournal.retainingLocalIDs(in: incoming, previous: before)
            let data = try JSONSerialization.data(withJSONObject: ["comments": merged])
            struct Listing: Decodable { let comments: [EditorThread] }
            let threads = try JSONDecoder().decode(Listing.self, from: data).comments
            XCTAssertEqual(threads.map(\.id), ["peer", "accepted"])
            XCTAssertEqual(threads.first(where: { $0.localID == local })?.id, "accepted")
            XCTAssertNil(threads[0].localID)
        }

        @MainActor
        func testLiveTableTypingKeepsFocusAndHidesSource() async throws {
            let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
            addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
            let document = try await SyncSession.create(path: "Table.md", directory: directory)
            let api = API(origin: directory, token: nil)
            let session = SyncSession(id: document.id, api: api, directory: directory)
            let run = Task { await session.run() }
            defer { run.cancel() }
            for _ in 0..<100 where !session.editable { try await Task.sleep(for: .milliseconds(20)) }
            let source =
                "| Game | Notes |\n| --- | --- |\n| **EndStream** | First draft |\n| [Hades](https://example.org) | Released |"
            XCTAssertTrue(session.edit(TextEdit(range: NSRange(), text: source)))
            let controls = EditorControls(editing: true)
            let surface = EditorSurface(
                session: session, controls: controls, api: api, directory: directory,
                style: EditorStyle(format: "md", size: 16, face: "JetBrains Mono"))
            let coordinator = surface.makeCoordinator()
            let view = surface.makeView(coordinator)
            defer { EditorSurface.dismantleUIView(view, coordinator: coordinator) }
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let previous = scene.keyWindow
            let window = UIWindow(windowScene: scene)
            let controller = UIViewController()
            controller.view.backgroundColor = UIColor(LD.surface)
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                previous?.makeKey()
            }
            view.frame = CGRect(x: 0, y: 70, width: 390, height: 490)
            controller.view.addSubview(view)
            view.layoutIfNeeded()
            coordinator.invalidate()
            try await Task.sleep(for: .milliseconds(100))
            let table = try XCTUnwrap(view.subviews.compactMap { $0 as? EditorTablePreview }.first)
            let cell = try XCTUnwrap(
                table.subviews.flatMap(\.subviews).compactMap { $0 as? UIButton }.first {
                    $0.accessibilityLabel == "Row 2, column 2, First draft"
                })
            cell.sendActions(for: .touchUpInside)
            let field = try XCTUnwrap(table.subviews.compactMap { $0 as? UITextView }.first)
            field.insertText(" for the winter showcase")
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertTrue(field.isFirstResponder)
            XCTAssertTrue(session.text.contains("| **EndStream** | First draft for the winter showcase |"))
            XCTAssertGreaterThan(field.bounds.height, 40)
            XCTAssertEqual(view.textStorage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor, .clear)
            let image = UIGraphicsImageRenderer(size: view.bounds.size).image { context in
                view.layer.render(in: context.cgContext)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = "Editing a wrapped Markdown cell"
            attachment.lifetime = .keepAlways
            add(attachment)
            run.cancel()
            await run.value
        }

        @MainActor
        func testScrollingKeepsOnlyTheSelectedOffscreenTable() throws {
            let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let api = API(origin: directory, token: nil)
            let session = SyncSession(id: "scroll", api: api, directory: directory)
            let controls = EditorControls(editing: true)
            let media = EditorMedia(api: api, directory: directory, session: session, controls: controls)
            let style = EditorStyle(format: "md", size: 16, face: "JetBrains Mono")
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let previous = scene.keyWindow
            let window = UIWindow(windowScene: scene)
            let controller = UIViewController()
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                previous?.makeKey()
            }
            let view = UITextView(usingTextLayoutManager: false)
            view.frame = CGRect(x: 0, y: 70, width: 390, height: 490)
            controller.view.addSubview(view)
            controls.view = view
            let start = "Top\n\n| A |\n| --- |\n| First |\n\n| B |\n| --- |\n| Second |\n\n"
            view.text = start + String(repeating: "A distant paragraph.\n", count: 150)
            view.layoutIfNeeded()
            let near = NSRange(location: 0, length: start.utf16.count)
            let far = NSRange(location: view.textStorage.length - 10, length: 10)
            func refresh() {
                media.refresh(view.textStorage, markdown: true, opening: true) {}
            }
            func tables() -> [EditorTablePreview] { view.subviews.compactMap { $0 as? EditorTablePreview } }
            func select() throws -> EditorTablePreview {
                media.reserve(view, near, style: style)
                media.show(in: view, visible: near)
                XCTAssertEqual(tables().count, 2)
                let buttons = tables().flatMap(\.subviews).flatMap(\.subviews).compactMap { $0 as? UIButton }
                let cell = try XCTUnwrap(buttons.first { $0.accessibilityLabel == "Row 2, column 1, First" })
                cell.sendActions(for: .touchUpInside)
                return try XCTUnwrap(cell.superview?.superview as? EditorTablePreview)
            }
            // Drive the same disjoint paint windows as a fling without
            // depending on simulator momentum or display refresh timing.
            refresh()
            let table = try select()
            let field = try XCTUnwrap(table.subviews.compactMap { $0 as? UITextView }.first)
            let bar = try XCTUnwrap(controls.tableBar)
            media.reserve(view, far, style: style)
            media.show(in: view, visible: far)
            XCTAssertEqual(tables().count, 1)
            XCTAssertTrue(tables().first === table)
            XCTAssertTrue(field.isFirstResponder)
            XCTAssertTrue(controls.tableBar === bar)
            table.clearSelection()
            media.show(in: view, visible: far)
            XCTAssertTrue(tables().isEmpty)
            XCTAssertNil(controls.tableBar)

            _ = try select()
            view.isEditable = false
            media.reserve(view, far, style: style)
            XCTAssertTrue(tables().isEmpty)
            XCTAssertNil(controls.tableBar)

            view.isEditable = true
            _ = try select()
            view.textStorage.replaceCharacters(in: (view.text as NSString).range(of: "First"), with: "Other")
            refresh()
            media.reserve(view, far, style: style)
            XCTAssertTrue(tables().isEmpty)
            XCTAssertNil(controls.tableBar)

            // A new fence can invalidate the table without touching its bytes.
            view.textStorage.replaceCharacters(in: (view.text as NSString).range(of: "Other"), with: "First")
            refresh()
            _ = try select()
            view.textStorage.replaceCharacters(in: NSRange(location: 0, length: 3), with: "```")
            refresh()
            media.reserve(view, far, style: style)
            XCTAssertTrue(tables().isEmpty)
            XCTAssertNil(controls.tableBar)
        }

        @MainActor
        func testTapBelowFinalTableCreatesOnlyMissingBreaksAndAcceptsProse() async throws {
            let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
            addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
            let document = try await SyncSession.create(path: "Table.md", directory: directory)
            let api = API(origin: directory, token: nil)
            let session = SyncSession(id: document.id, api: api, directory: directory)
            let run = Task { await session.run() }
            defer { run.cancel() }
            for _ in 0..<100 where !session.editable { try await Task.sleep(for: .milliseconds(20)) }
            let controls = EditorControls(editing: true)
            let surface = EditorSurface(
                session: session, controls: controls, api: api, directory: directory,
                style: EditorStyle(format: "md", size: 16, face: "JetBrains Mono"))
            let coordinator = surface.makeCoordinator()
            let view = surface.makeView(coordinator)
            defer { EditorSurface.dismantleUIView(view, coordinator: coordinator) }
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let previous = scene.keyWindow
            let window = UIWindow(windowScene: scene)
            let controller = UIViewController()
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                previous?.makeKey()
            }
            view.frame = CGRect(x: 0, y: 70, width: 390, height: 490)
            controller.view.addSubview(view)
            view.layoutIfNeeded()
            let tableText = "| Name | Notes |\n| --- | --- |\n| Pear | Fresh |"
            let record = "[[comment(A): Keep this]]"
            for suffix in ["", "\n", "\n\n"] {
                let original = tableText + record + suffix
                XCTAssertTrue(
                    session.edit(
                        TextEdit(range: NSRange(location: 0, length: session.text.utf16.count), text: original)))
                coordinator.reload()
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertEqual(session.text, original)
                let table = try XCTUnwrap(view.subviews.compactMap { $0 as? EditorTablePreview }.first)
                let tap = CGPoint(x: 50, y: table.frame.maxY + 36)
                XCTAssertFalse(coordinator.placeCaretBelowTable(at: CGPoint(x: 50, y: table.frame.midY)))
                view.isEditable = false
                coordinator.placeCaretBelowTable(at: tap)
                XCTAssertEqual(session.text, original)
                view.isEditable = true
                XCTAssertTrue(coordinator.placeCaretBelowTable(at: tap))
                try await Task.sleep(for: .milliseconds(180))
                XCTAssertEqual(session.text, tableText + record + "\n\n")
                XCTAssertTrue(view.isFirstResponder)
                XCTAssertEqual(view.selectedRange.location, view.textStorage.length)
                let caret = view.caretRect(for: view.endOfDocument)
                XCTAssertGreaterThanOrEqual(caret.minY, table.frame.maxY)
                XCTAssertGreaterThan(caret.height, 8)
                XCTAssertTrue(coordinator.placeCaretBelowTable(at: tap))
                XCTAssertEqual(session.text, tableText + record + "\n\n")
                if suffix.isEmpty {
                    coordinator.history(redo: false)
                    XCTAssertEqual(session.text, original)
                    XCTAssertTrue(table.superview === view)
                    coordinator.history(redo: true)
                    XCTAssertEqual(session.text, tableText + record + "\n\n")
                    XCTAssertTrue(coordinator.placeCaretBelowTable(at: tap))
                }
                view.insertText("After the table")
                try await Task.sleep(for: .milliseconds(180))
                XCTAssertEqual(session.text, tableText + record + "\n\nAfter the table")
                XCTAssertEqual(view.text, tableText + "\n\nAfter the table")
                XCTAssertEqual(
                    view.textStorage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor, .clear)
                XCTAssertNotEqual(
                    view.textStorage.attribute(.foregroundColor, at: view.textStorage.length - 1, effectiveRange: nil)
                        as? UIColor, .clear)
                XCTAssertTrue(table.superview === view)
                XCTAssertFalse(coordinator.placeCaretBelowTable(at: tap))
                view.resignFirstResponder()
            }
        }

        @MainActor
        func testResizePreviewKeepsWrappedHeightAndScrollAcrossRepaint() throws {
            let view = UITextView(usingTextLayoutManager: false)
            view.frame = CGRect(x: 0, y: 0, width: 320, height: 640)
            let narrow = String(repeating: "-", count: 18)
            let wide = String(repeating: "-", count: 62)
            view.text =
                "| Item | Note |\n| \(narrow) | \(wide) |\n| [A long item name that wraps over many lines](https://example.org) | Ready |"
            let controls = EditorControls(editing: true)
            controls.view = view
            controls.submit = { command in
                for edit in command.changes { view.textStorage.replaceCharacters(in: edit.range, with: edit.text) }
            }
            let table = EditorTablePreview()
            view.addSubview(table)
            func render(links: Bool) throws {
                let marks = try EditorMark.parse(view.text)
                let mark = try XCTUnwrap(marks.first { $0.kind == .table })
                XCTAssertTrue(
                    table.update(
                        view, mark: mark,
                        style: EditorStyle(format: "md", size: 16, face: "JetBrains Mono"),
                        controls: controls, inline: links ? marks.filter { $0.kind == .link } : []))
            }
            try render(links: false)
            let cell = try XCTUnwrap(
                table.subviews.flatMap(\.subviews).compactMap { $0 as? UIButton }.first {
                    $0.accessibilityLabel == "Row 2, column 2, Ready"
                })
            cell.sendActions(for: .touchUpInside)
            let field = try XCTUnwrap(table.subviews.compactMap { $0 as? UITextView }.first)
            table.textViewDidEndEditing(field)
            let bar = try XCTUnwrap(controls.tableBar)
            let height = table.bounds.height
            let width = table.contentSize.width
            table.resize(0, delta: 225, commit: false)
            let preview = table.contentSize
            XCTAssertLessThan(preview.height, height)
            XCTAssertEqual(table.bounds.height, preview.height, accuracy: 0.01)
            table.contentOffset.x = 120
            try render(links: true)
            XCTAssertEqual(table.contentSize.width, preview.width, accuracy: 0.01)
            XCTAssertEqual(table.contentOffset.x, 120, accuracy: 0.01)
            XCTAssertEqual(table.bounds.height, table.contentSize.height, accuracy: 0.01)
            table.resize(0, delta: 225, commit: true)
            try render(links: true)
            XCTAssertEqual(table.contentSize.width, preview.width, accuracy: 0.01)
            XCTAssertEqual(table.contentOffset.x, 120, accuracy: 0.01)
            XCTAssertTrue(controls.tableBar === bar)
            let committed = table.bounds.height
            table.resize(0, delta: -225, commit: false)
            XCTAssertEqual(table.contentSize.width, width, accuracy: 1)
            XCTAssertGreaterThan(table.bounds.height, committed)
            XCTAssertEqual(table.bounds.height, table.contentSize.height, accuracy: 0.01)
            table.resize(0, delta: 0, commit: true)
            XCTAssertEqual(table.bounds.height, committed, accuracy: 0.01)
        }

        @MainActor
        func testWideningFirstColumnPushesEveryFollowingColumn() throws {
            let view = UITextView(usingTextLayoutManager: false)
            view.frame = CGRect(x: 0, y: 0, width: 360, height: 420)
            view.textContainerInset = .zero
            let controls = EditorControls(editing: true)
            controls.view = view
            controls.submit = { command in
                for edit in command.changes { view.textStorage.replaceCharacters(in: edit.range, with: edit.text) }
            }
            let table = EditorTablePreview()
            view.addSubview(table)
            func render(_ size: Int) throws -> [UIView] {
                let mark = try XCTUnwrap(EditorMark.parse(view.text).first { $0.kind == .table })
                XCTAssertTrue(
                    table.update(
                        view, mark: mark, style: EditorStyle(format: "md", size: size, face: "JetBrains Mono"),
                        controls: controls, inline: []))
                return table.subviews.flatMap(\.subviews).filter { $0.accessibilityLabel?.hasPrefix("Row 2,") == true }
            }
            let fluid = "| A | B | C |\n| --- | --- | --- |\n| 1 | 2 | 3 |"
            view.text = fluid
            let first = try XCTUnwrap(render(15).first)
            XCTAssertTrue(table.touchesShouldCancel(in: first))
            XCTAssertNil(table.divider(at: CGPoint(x: first.frame.maxX - 6, y: first.frame.midY)))
            XCTAssertEqual(table.divider(at: CGPoint(x: first.frame.maxX - 6, y: 22)), 0)
            XCTAssertNil(table.divider(at: CGPoint(x: first.frame.midX, y: first.frame.midY)))
            table.resize(0, delta: 50, commit: false)
            XCTAssertGreaterThan(table.contentSize.width, 360)
            table.resize(0, delta: 0, commit: true)
            XCTAssertEqual(table.contentSize.width, 360)
            XCTAssertEqual(view.text, fluid)

            let dashes = String(repeating: "-", count: 40)
            view.text =
                "| A | B | C |\n| \(dashes) | \(dashes) | \(dashes) |\n| 0000000000000000 | 00000000000000000 | 3 |"
            var zero: CGFloat = 0
            for size in [15, 23] {
                let row = try render(size)
                let cell = try XCTUnwrap(row.first)
                let labels = table.subviews.flatMap(\.subviews).compactMap { $0 as? UILabel }
                let label = try XCTUnwrap(labels.first { $0.text == "0000000000000000" })
                let advance = ("0" as NSString).size(withAttributes: [.font: label.font!]).width
                XCTAssertGreaterThan(advance, zero)
                zero = advance
                XCTAssertEqual(cell.frame.width, 20 * zero, accuracy: 0.01)
                let longer = try XCTUnwrap(labels.first { $0.text == "00000000000000000" })
                let available = CGSize(width: label.frame.width, height: .greatestFiniteMagnitude)
                XCTAssertLessThan(label.sizeThatFits(available).height, 1.5 * label.font.lineHeight)
                XCTAssertGreaterThan(longer.sizeThatFits(available).height, 1.5 * label.font.lineHeight)
            }
            let handle = try XCTUnwrap(
                table.subviews.flatMap(\.subviews).first { $0.accessibilityLabel == "Resize column 1" })
            handle.accessibilityIncrement()
            XCTAssertTrue(view.text.contains("| \(dashes)---- | \(dashes) | \(dashes) |"))
            let row = try render(23)
            XCTAssertEqual(row.map { $0.frame.width }, [22 * zero, 20 * zero, 20 * zero])
            XCTAssertEqual(row.map { $0.frame.minX }, [0, 22 * zero, 42 * zero])
            XCTAssertEqual(table.contentSize.width, 62 * zero)
        }

        func testTableDraftPreservesInlineMarkupAcrossEdits() {
            var draft = CellDraft("**Hello** [world](https://example.org)")
            XCTAssertEqual(draft.text, "Hello world")
            draft.replace(with: "Hi world", preferred: NSRange(location: 0, length: 5))
            XCTAssertEqual(draft.source, "**Hi** [world](https://example.org)")
            draft.replace(with: "Hi everyone", preferred: NSRange(location: 3, length: 5))
            XCTAssertEqual(draft.source, "**Hi** [everyone](https://example.org)")
        }

        @MainActor
        func testTableWrapsAndExpandsWhileEditingStyledText() throws {
            let view = UITextView(usingTextLayoutManager: false)
            view.frame = CGRect(x: 0, y: 0, width: 300, height: 420)
            view.text = "| A | B |\n| --- | --- |\n| **Hello** | other |"
            let controls = EditorControls(editing: true)
            controls.view = view
            controls.submit = { command in
                for edit in command.changes { view.textStorage.replaceCharacters(in: edit.range, with: edit.text) }
            }
            let table = EditorTablePreview()
            view.addSubview(table)
            func render() throws {
                let mark = try XCTUnwrap(EditorMark.parse(view.text).first { $0.kind == .table })
                XCTAssertTrue(
                    table.update(
                        view, mark: mark, style: EditorStyle(format: "md", size: 15, face: "JetBrains Mono"),
                        controls: controls, inline: []))
            }
            try render()
            let initial = table.bounds.height
            let cell = try XCTUnwrap(
                table.subviews.flatMap(\.subviews).compactMap { $0 as? UIButton }.first {
                    $0.accessibilityLabel == "Row 2, column 1, Hello"
                })
            cell.sendActions(for: .touchUpInside)
            let field = try XCTUnwrap(table.subviews.compactMap { $0 as? UITextView }.first)
            XCTAssertEqual(field.text, "Hello")
            XCTAssertFalse(field.isScrollEnabled)
            XCTAssertEqual(field.textContainer.lineFragmentPadding, 0)
            let long = String(repeating: "words that wrap ", count: 5) + "end"
            field.text = long
            table.textViewDidChange(field)
            try render()
            XCTAssertTrue(view.text.contains("**" + long + "**"))
            XCTAssertGreaterThan(table.bounds.height, initial + 44)
            XCTAssertGreaterThan(field.bounds.height, 44)
            XCTAssertTrue(field.superview === table)
        }

        func testTableSortCyclesWithStableNumbersTextAndBlanks() throws {
            let values = ["Amount", "item 10", "", "2.5", "-1", "  ", "item 2", "2.05", "+2.5"]
            var sort = TableSort()
            func order() -> [Int] { sort.order(count: values.count) { row, _ in values[row] } }
            sort.cycle(0)
            XCTAssertEqual(order(), [0, 4, 7, 3, 8, 6, 1, 2, 5])
            sort.cycle(0)
            XCTAssertEqual(order(), [0, 1, 6, 3, 8, 7, 4, 2, 5])
            sort.cycle(0)
            XCTAssertEqual(order(), Array(values.indices))
        }

        @MainActor
        func testSortArrowsShareFirstHeaderLineAndLeaveTextEditable() throws {
            let view = UITextView(usingTextLayoutManager: false)
            view.frame = CGRect(x: 0, y: 0, width: 390, height: 420)
            view.text = "| Product | Qty |\n| ------------------------------------ | ------------------ |\n| Pear | 3 |"
            let mark = try XCTUnwrap(EditorMark.parse(view.text).first { $0.kind == .table })
            let controls = EditorControls(editing: true)
            controls.view = view
            let table = EditorTablePreview()
            view.addSubview(table)
            let style = EditorStyle(format: "md", size: 16, face: "JetBrains Mono")
            for editable in [false, true] {
                view.isEditable = editable
                XCTAssertTrue(table.update(view, mark: mark, style: style, controls: controls, inline: []))
                table.layoutIfNeeded()
                let items = table.subviews.flatMap(\.subviews)
                for (column, name) in ["Product", "Qty"].enumerated() {
                    let label = try XCTUnwrap(items.compactMap { $0 as? UILabel }.first { $0.text == name })
                    let button = try XCTUnwrap(items.compactMap { $0 as? TableSortButton }.first { $0.tag == column })
                    button.layoutIfNeeded()
                    let arrows = button.convert(button.ascending.frame.union(button.descending.frame), to: table)
                    XCTAssertEqual(button.bounds.size, CGSize(width: 44, height: 44))
                    XCTAssertEqual(arrows.midY, label.frame.minY + label.font.lineHeight / 2, accuracy: 1)
                    XCTAssertGreaterThanOrEqual(arrows.minX, label.frame.maxX)
                    let center = CGPoint(x: arrows.midX, y: arrows.midY)
                    XCTAssertTrue(table.hitTest(center, with: nil) === button)
                    XCTAssertEqual(table.divider(at: center), editable ? column : nil)
                    let cell = try XCTUnwrap(
                        items.first { $0.accessibilityLabel == "Row 1, column \(column + 1), \(name)" } as? UIButton)
                    XCTAssertEqual(cell.frame.height, 46)
                    XCTAssertTrue(table.hitTest(CGPoint(x: label.frame.midX, y: label.frame.midY), with: nil) === cell)
                    if editable {
                        cell.sendActions(for: .touchUpInside)
                        let field = try XCTUnwrap(table.subviews.compactMap { $0 as? UITextView }.first)
                        XCTAssertLessThanOrEqual(field.frame.maxX, arrows.minX)
                        XCTAssertTrue(table.hitTest(center, with: nil) === button)
                    }
                }
            }
        }

        @MainActor
        func testSortedTableEditsOriginalRowAndSortWorksReadOnly() throws {
            let view = UITextView(usingTextLayoutManager: false)
            view.frame = CGRect(x: 0, y: 0, width: 320, height: 420)
            view.text = "| Name | Note |\n| --- | --- |\n| Item 10 | first |\n| **Item 2** | second |"
            let original = view.text
            let controls = EditorControls(editing: true)
            controls.view = view
            controls.submit = { command in
                for edit in command.changes { view.textStorage.replaceCharacters(in: edit.range, with: edit.text) }
            }
            let table = EditorTablePreview()
            view.addSubview(table)
            func render() throws {
                let mark = try XCTUnwrap(EditorMark.parse(view.text).first { $0.kind == .table })
                XCTAssertTrue(
                    table.update(
                        view, mark: mark, style: EditorStyle(format: "md", size: 15, face: "JetBrains Mono"),
                        controls: controls, inline: []))
            }
            func button(_ label: String) throws -> UIButton {
                try XCTUnwrap(
                    table.subviews.flatMap(\.subviews).compactMap { $0 as? UIButton }.first {
                        $0.accessibilityLabel == label
                    })
            }
            view.isEditable = false
            try render()
            try button("Sort Name ascending").sendActions(for: .touchUpInside)
            _ = try button("Row 2, column 2, second")
            XCTAssertEqual(view.text, original)
            view.isEditable = true
            try render()
            try button("Row 2, column 2, second").sendActions(for: .touchUpInside)
            let field = try XCTUnwrap(table.subviews.compactMap { $0 as? UITextView }.first)
            field.text = "edited"
            table.textViewDidChange(field)
            try render()
            XCTAssertTrue(view.text.hasSuffix("| Item 10 | first |\n| **Item 2** | edited |"))
            try button("Sort Name descending").sendActions(for: .touchUpInside)
            _ = try button("Row 2, column 2, first")
            try button("Restore original order").sendActions(for: .touchUpInside)
            _ = try button("Row 3, column 2, edited")
        }

        @MainActor
        func testCSVSortCyclesWithoutChangingSource() async throws {
            let preview = CSVPreview(frame: CGRect(x: 0, y: 0, width: 320, height: 246))
            let grid = try CSVGrid(Data("Value\n10\n2\n\n".utf8))
            preview.display(grid)
            var muted: UIColor?
            func tap(_ label: String) throws {
                preview.layoutIfNeeded()
                let button = try XCTUnwrap(
                    preview.subviews.compactMap { $0 as? TableSortButton }.first { $0.accessibilityLabel == label })
                XCTAssertNotNil(button.ascending.image)
                XCTAssertNotNil(button.descending.image)
                if muted == nil { muted = button.ascending.tintColor }
                XCTAssertEqual(button.ascending.tintColor == muted, button.accessibilityValue != "Ascending")
                XCTAssertEqual(button.descending.tintColor == muted, button.accessibilityValue != "Descending")
                button.sendActions(for: .touchUpInside)
            }
            func values() -> [String] {
                preview.layoutIfNeeded()
                return preview.subviews.compactMap { $0 as? UILabel }.sorted { $0.frame.minY < $1.frame.minY }
                    .compactMap(\.text)
            }
            try tap("Sort Value ascending")
            for _ in 0..<100 where values() != ["Value", "2", "10", ""] { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(values(), ["Value", "2", "10", ""])
            try tap("Sort Value descending")
            try tap("Restore original order")
            try await Task.sleep(for: .milliseconds(30))
            XCTAssertEqual(values(), ["Value", "10", "2", ""])
            XCTAssertEqual(grid[1, 0], "10")
        }

        func testGridEditsKeepDelimitersEscapesAndShortRows() throws {
            let source = NSMutableString(string: "A | B\n:--- | ---:\n🥭\n")
            func grid() throws -> EditorGrid {
                try XCTUnwrap(EditorGrid(source, range: NSRange(location: 0, length: source.length)))
            }
            func apply(_ edits: [TextEdit]) {
                for edit in edits { source.replaceCharacters(in: edit.range, with: edit.text) }
            }
            apply(try grid().edit(row: 1, column: 1, value: "A|B\nC", source: source))
            XCTAssertTrue(source.contains("A\\|B C"))
            apply(try grid().edit(row: 0, column: 0, value: "", source: source))
            XCTAssertEqual(try grid().rows[0].map(\.text), ["", "B"])
            apply(try grid().addColumn())
            apply(try grid().addRow())
            XCTAssertEqual(
                try grid().rows.map { $0.map(\.text) }, [["", "B", ""], ["🥭", "A|B C", ""], ["", "", ""]])
            XCTAssertEqual(try grid().separators.map(\.text), [":---", "---:", "---"])
            XCTAssertTrue(source.hasSuffix("\n"))
            XCTAssertEqual(try grid().widths(page: 360, unit: 4), [120, 120, 120])
            XCTAssertEqual(try grid().widths(page: 100, unit: 4), [72, 72, 72])
        }

        func testRemovingRowsAndColumnsPreservesMarkdownAndUndo() throws {
            let record = "[[comment(A): Keep this]]"
            let wide = String(repeating: "-", count: 42)
            let original = "Name | Note\n:--- | \(wide):\nPear\nMango | a\\|b | spare\nApple | Fresh" + record
            func remove(row: Int? = nil, column: Int = 0) throws -> String {
                let map = try EditorProjection.parse(original, plain: false)
                let text = map.display(original) as NSString
                let grid = try XCTUnwrap(EditorGrid(text, range: NSRange(location: 0, length: text.length)))
                XCTAssertTrue(grid.removeRow(0).isEmpty)
                let edits = row.map(grid.removeRow) ?? grid.removeColumn(column)
                let command = try XCTUnwrap(grid.command(edits, map: map, selection: NSRange(), removing: true))
                let next = try XCTUnwrap(map.validated(command.changes, in: original, plain: false))
                XCTAssertEqual(next.records.count, 1)
                let replica = try Replica()
                _ = try replica.edit(TextEdit(range: NSRange(), text: original))
                replica.stopCapturing()
                _ = try replica.edit(command.changes)
                let result = try replica.text()
                XCTAssertTrue(result.hasSuffix(record))
                let visible = next.display(result)
                let mark = try XCTUnwrap(EditorMark.parse(visible).first { $0.kind == .table })
                XCTAssertEqual(NSMaxRange(mark.range), visible.utf16.count)
                let smaller = try XCTUnwrap(EditorGrid(visible as NSString, range: mark.range))
                if row == nil { XCTAssertTrue(smaller.removeColumn(0).isEmpty) }
                _ = try replica.navigate(redo: false, plain: false, both: false)
                XCTAssertEqual(try replica.text(), original)
                return visible
            }
            XCTAssertEqual(try remove(), "| Note |\n| \(wide): |\n|  |\n| a\\|b | spare\n| Fresh |")
            XCTAssertEqual(try remove(column: 1), "| Name |\n| :--- |\nPear\nMango | spare\n| Apple |")
            XCTAssertTrue(try remove(row: 3).hasSuffix("Mango | a\\|b | spare"))
        }

        @MainActor
        func testUndoRestoresTypedRowSeparatelyAndTracksSortedSeparator() async throws {
            let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
            addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
            let document = try await SyncSession.create(path: "Undo.md", directory: directory)
            let api = API(origin: directory, token: nil)
            let session = SyncSession(id: document.id, api: api, directory: directory)
            let run = Task { await session.run() }
            defer { run.cancel() }
            for _ in 0..<100 where !session.editable { try await Task.sleep(for: .milliseconds(20)) }
            let original = "Name | Qty\n--- | ---\nPear | 10\nApple | 2"
            XCTAssertTrue(session.edit(TextEdit(range: NSRange(), text: original)))
            let surface = EditorSurface(
                session: session, controls: EditorControls(editing: true), api: api, directory: directory,
                style: EditorStyle(format: "md", size: 16, face: "JetBrains Mono"))
            let coordinator = surface.makeCoordinator()
            let view = surface.makeView(coordinator)
            defer { EditorSurface.dismantleUIView(view, coordinator: coordinator) }
            view.frame = CGRect(x: 0, y: 0, width: 390, height: 490)
            view.layoutIfNeeded()
            coordinator.invalidate()
            func table() throws -> EditorTablePreview {
                try XCTUnwrap(view.subviews.compactMap { $0 as? EditorTablePreview }.first)
            }
            func tap(_ label: String) throws {
                let buttons = try table().subviews.flatMap(\.subviews).compactMap { $0 as? UIButton }
                let button = try XCTUnwrap(
                    (buttons + (surface.controls.tableBar?.buttons ?? [])).first { $0.accessibilityLabel == label })
                button.sendActions(for: .touchUpInside)
            }
            try await Task.sleep(for: .milliseconds(150))
            try tap("Sort Qty ascending")
            try tap("Row 2, column 1, Apple")
            let field = try XCTUnwrap(table().subviews.compactMap { $0 as? UITextView }.first)
            field.text = "Apricot"
            try table().textViewDidChange(field)
            try tap("Remove row")
            XCTAssertFalse(session.text.contains("Apricot"))
            try await Task.sleep(for: .milliseconds(180))
            coordinator.history(redo: false)
            try await Task.sleep(for: .milliseconds(180))
            XCTAssertTrue(session.text.contains("Apricot"))
            XCTAssertEqual(try table().sort.column, 1)
            try tap("Row 1, column 1, Name")
            try tap("Remove column")
            try await Task.sleep(for: .milliseconds(180))
            XCTAssertEqual(try table().sort.column, 0)
            coordinator.history(redo: false)
            try await Task.sleep(for: .milliseconds(180))
            XCTAssertEqual(try table().sort.column, 1)
            XCTAssertTrue(session.text.contains("Apricot"))
            coordinator.history(redo: true)
            try await Task.sleep(for: .milliseconds(180))
            XCTAssertEqual(try table().sort.column, 0)
            XCTAssertFalse(session.text.contains("Apricot"))
        }

        @MainActor
        func testRemovalTargetsSelectedSourceCellAfterSortAndBlur() throws {
            let view = UITextView(usingTextLayoutManager: false)
            view.frame = CGRect(x: 0, y: 0, width: 280, height: 420)
            view.text = "| Name | Qty |\n| --- | --- |\n| Pear | 10 |\n| Apple | 2 |"
            let controls = EditorControls(editing: true)
            controls.view = view
            controls.submit = { command in
                for edit in command.changes { view.textStorage.replaceCharacters(in: edit.range, with: edit.text) }
            }
            let table = EditorTablePreview()
            view.addSubview(table)
            func render() throws {
                let mark = try XCTUnwrap(EditorMark.parse(view.text).first { $0.kind == .table })
                XCTAssertTrue(
                    table.update(
                        view, mark: mark, style: EditorStyle(format: "md", size: 16, face: "JetBrains Mono"),
                        controls: controls, inline: []))
                table.layoutIfNeeded()
            }
            func button(_ name: String) throws -> UIButton {
                try XCTUnwrap(
                    (table.subviews.flatMap(\.subviews).compactMap { $0 as? UIButton }
                        + (controls.tableBar?.buttons ?? [])).first {
                            $0.accessibilityLabel == name
                        })
            }
            try render()
            XCTAssertNil(controls.tableBar)
            try button("Sort Qty ascending").sendActions(for: .touchUpInside)
            let selected = try button("Row 2, column 1, Apple")
            selected.sendActions(for: .touchUpInside)
            let field = try XCTUnwrap(table.subviews.compactMap { $0 as? UITextView }.first)
            table.textViewDidEndEditing(field)
            let remove = try button("Remove row")
            XCTAssertFalse(remove.isHidden)
            let bar = try XCTUnwrap(controls.tableBar)
            bar.frame = CGRect(x: 0, y: 0, width: 320, height: 48)
            bar.layoutIfNeeded()
            XCTAssertEqual(bar.buttons.count, 4)
            XCTAssertTrue(bar.buttons.allSatisfy { bar.bounds.contains($0.frame) && $0.bounds.width >= 44 })
            XCTAssertFalse(bar.isDescendant(of: table))
            let normal = selected.backgroundColor
            remove.sendActions(for: .touchDown)
            XCTAssertNotEqual(selected.backgroundColor, normal)
            XCTAssertEqual(try button("Row 2, column 2, 2").backgroundColor, selected.backgroundColor)
            remove.sendActions(for: .touchCancel)
            XCTAssertEqual(selected.backgroundColor, normal)
            remove.sendActions(for: .touchUpInside)
            XCTAssertTrue(controls.tableBar === bar)
            XCTAssertFalse(view.text.contains("Apple"))
            XCTAssertTrue(view.text.contains("Pear"))
            try render()
            try button("Row 1, column 1, Name").sendActions(for: .touchUpInside)
            XCTAssertFalse(try button("Remove row").isEnabled)
            try button("Remove column").sendActions(for: .touchUpInside)
            try render()
            XCTAssertEqual(table.sort.column, 0)
            try button("Row 2, column 1, 10").sendActions(for: .touchUpInside)
            XCTAssertFalse(try button("Remove column").isEnabled)
            let before = view.text
            view.isEditable = false
            try button("Remove row").sendActions(for: .touchUpInside)
            XCTAssertEqual(view.text, before)
            try render()
            XCTAssertNil(controls.tableBar)
        }

        func testTableEditsRetainTrailingConversation() throws {
            let record = "[[comment(A): Keep this]]"
            let source = "| Name |\n| --- |\n| fruit |" + record
            let map = try EditorProjection.parse(source, plain: false)
            let text = map.display(source) as NSString
            let grid = try XCTUnwrap(EditorGrid(text, range: NSRange(location: 0, length: text.length)))
            for edits in [grid.addColumn(), grid.addRow()] {
                let command = try XCTUnwrap(grid.command(edits, map: map, selection: NSRange()))
                let next = try XCTUnwrap(map.validated(command.changes, in: source, plain: false))
                let result = NSMutableString(string: source)
                for edit in command.changes { result.replaceCharacters(in: edit.range, with: edit.text) }
                XCTAssertTrue(result.hasSuffix(record))
                XCTAssertEqual(next.records.count, 1)
            }
        }

        func testCSVUsesQuotedRecordsAndLiteralFields() throws {
            let text = "\u{feff}Name,Text,More\r\n🥭,\"a,\"\"b\"\"\r\nc\",\r\n=1+1\n"
            let grid = try CSVGrid(Data(text.utf8))
            XCTAssertEqual(grid.count, 3)
            XCTAssertEqual(grid.columns, 3)
            XCTAssertEqual(grid[0, 0], "Name")
            XCTAssertEqual(grid[1, 1], "a,\"b\"\r\nc")
            XCTAssertEqual(grid[2, 0], "=1+1")
            XCTAssertEqual(grid[2, 2], "")
            XCTAssertThrowsError(try CSVGrid(Data("\"unfinished".utf8)))
            XCTAssertThrowsError(try CSVGrid(Data([255])))
            let marks = try EditorMark.parse("[Open](a.csv)\n\n![Data](b.CSV)\n\nSee [file](c.csv) here")
            XCTAssertEqual(marks.filter { $0.kind == .csv }.map(\.value), ["a.csv", "b.CSV"])
        }

        @MainActor
        func testTableFieldSurvivesRepaintAndLosesEditingOnPermissionChange() throws {
            let view = UITextView(usingTextLayoutManager: false)
            view.frame = CGRect(x: 0, y: 0, width: 280, height: 420)
            view.text = "| A | B | C | D |\n| --- | --- | --- | --- |\n| x | y | z | ![pic](cover.png) |"
            let controls = EditorControls(editing: true)
            controls.view = view
            controls.submit = { command in
                for edit in command.changes { view.textStorage.replaceCharacters(in: edit.range, with: edit.text) }
            }
            let table = EditorTablePreview()
            view.addSubview(table)
            func render() throws {
                let marks = try EditorMark.parse(view.text)
                let mark = try XCTUnwrap(marks.first { $0.kind == .table })
                XCTAssertTrue(
                    table.update(
                        view, mark: mark, style: EditorStyle(format: "md", size: 15, face: "JetBrains Mono"),
                        controls: controls, inline: marks.filter { $0.kind == .image }))
            }
            func buttons() -> [UIButton] { table.subviews.flatMap(\.subviews).compactMap { $0 as? UIButton } }
            try render()
            XCTAssertGreaterThan(table.contentSize.width, view.bounds.width)
            XCTAssertEqual(table.frame.minX, 0)
            XCTAssertEqual(table.slots.count, 1)
            let cell = try XCTUnwrap(buttons().first { $0.accessibilityLabel == "Row 2, column 1, x" })
            cell.sendActions(for: .touchUpInside)
            let field = try XCTUnwrap(table.subviews.compactMap { $0 as? UITextView }.first)
            field.text = "one|two"
            table.textViewDidChange(field)
            try render()
            XCTAssertTrue(field.superview === table)
            XCTAssertTrue(view.text.contains("one\\|two"))
            let column = try XCTUnwrap(controls.tableBar?.buttons.first { $0.accessibilityLabel == "Add column" })
            column.sendActions(for: .touchUpInside)
            try render()
            let added = try XCTUnwrap(table.subviews.compactMap { $0 as? UITextView }.first)
            XCTAssertEqual(added.accessibilityLabel, "Row 1, column 5")
            XCTAssertGreaterThan(table.contentOffset.x, 0)
            view.isEditable = false
            try render()
            XCTAssertNil(added.superview)
            XCTAssertNil(controls.tableBar)
        }

        func testTableCellOffsetsRetainEscapesAndUTF16() throws {
            let text = "| 🥭 | A\\|B |\n| --- | ---: |\n|   | fruit |" as NSString
            let grid = try XCTUnwrap(EditorGrid(text, range: NSRange(location: 0, length: text.length)))
            XCTAssertEqual(grid.rows.map { $0.map(\.text) }, [["🥭", "A|B"], ["", "fruit"]])
            XCTAssertEqual(grid.rows[0][1].offset, text.range(of: "A").location)
            XCTAssertEqual(grid.rows[1][1].offset, text.range(of: "fruit").location)
        }

        @MainActor
        func testTableTracksTextLayoutBeforeNextScheduledPaint() async throws {
            let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
            addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
            let document = try await SyncSession.create(path: "Table.md", directory: directory)
            let api = API(origin: directory, token: nil)
            let session = SyncSession(id: document.id, api: api, directory: directory)
            let run = Task { await session.run() }
            defer { run.cancel() }
            for _ in 0..<100 where !session.editable { try await Task.sleep(for: .milliseconds(20)) }
            let prefix = "Orchard\n\n"
            let source = prefix + "| Fruit |\n| --- |\n| Pear |\n"
            XCTAssertTrue(session.edit(TextEdit(range: NSRange(), text: source)))
            let surface = EditorSurface(
                session: session, controls: EditorControls(editing: true), api: api, directory: directory,
                style: EditorStyle(format: "md", size: 15, face: "JetBrains Mono"))
            let coordinator = surface.makeCoordinator()
            let view = surface.makeView(coordinator)
            defer { EditorSurface.dismantleUIView(view, coordinator: coordinator) }
            view.frame = CGRect(x: 0, y: 0, width: 350, height: 420)
            view.layoutIfNeeded()
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            let table = try XCTUnwrap(view.subviews.compactMap { $0 as? EditorTablePreview }.first)
            let layout = view.layoutManager
            func lineY() -> CGFloat {
                let glyph = layout.glyphIndexForCharacter(at: prefix.utf16.count)
                return layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
            }
            let before = lineY()
            let gap = table.frame.minY - before
            // Reproduce TextKit revising the height above the visible table
            // during deceleration. Observe the frame before another run-loop turn.
            let paragraph = NSMutableParagraphStyle()
            paragraph.paragraphSpacing = 145
            view.textStorage.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: 8))
            view.setNeedsLayout()
            view.layoutIfNeeded()
            XCTAssertGreaterThan(lineY() - before, 100)
            XCTAssertEqual(table.frame.minY - lineY(), gap, accuracy: 1)
        }

        @MainActor
        func testReopenedReadingPositionFollowsEditsAboveThePassage() async throws {
            let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
            addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
            let document = try await SyncSession.create(path: "Reading.md", directory: directory)
            let api = API(origin: directory, token: nil)
            let session = SyncSession(id: document.id, api: api, directory: directory)
            let run = Task { await session.run() }
            defer { run.cancel() }
            for _ in 0..<100 where !session.editable { try await Task.sleep(for: .milliseconds(20)) }
            let start = NSRange(location: 0, length: 0)
            XCTAssertTrue(session.edit(TextEdit(range: start, text: String(repeating: "Line\n", count: 200))))
            let view = UITextView(usingTextLayoutManager: false)
            view.frame = CGRect(x: 0, y: 0, width: 393, height: 420)
            let controls = EditorControls(editing: true)
            controls.view = view
            func layout() {
                view.text = session.text
                view.layoutManager.ensureLayout(for: view.textContainer)
                view.layoutIfNeeded()
            }
            layout()
            let reading = EditorReading(directory: directory, session: session, controls: controls)
            view.contentOffset.y = 600
            reading.save()
            defer {
                view.contentOffset = .zero
                reading.save()
            }
            let before = view.layoutManager.usedRect(for: view.textContainer).height
            XCTAssertTrue(session.edit(TextEdit(range: start, text: String(repeating: "New\n", count: 10))))
            layout()
            let added = view.layoutManager.usedRect(for: view.textContainer).height - before
            XCTAssertGreaterThan(added, 0)
            view.contentOffset = .zero
            EditorReading(directory: directory, session: session, controls: controls).align(view)
            XCTAssertEqual(view.contentOffset.y, 600 + added, accuracy: 1)
            run.cancel()
            await run.value
        }

        func testTableResizeOnlyChangesDashesAndPreservesConversation() throws {
            let record = "[[comment(A): Keep this]]"
            let original = "| Name | More |\n| :---:  | ---: |\n| fruit | apple |" + record
            let map = try EditorProjection.parse(original, plain: false)
            let source = map.display(original) as NSString
            let table = try XCTUnwrap(EditorGrid(source, range: NSRange(location: 0, length: source.length)))
            let command = try XCTUnwrap(
                table.resized([80, 120], unit: 4, map: map, selection: NSRange(location: 0, length: 0)))
            XCTAssertEqual(command.changes.count, 2)
            let replica = try Replica()
            _ = try replica.edit(TextEdit(range: NSRange(location: 0, length: 0), text: original))
            let anchor = try replica.position((original as NSString).range(of: "apple").location)
            _ = try replica.edit(command.changes)
            let expected =
                "| Name | More |\n| :" + String(repeating: "-", count: 20) + ":  | "
                + String(repeating: "-", count: 30) + ": |\n| fruit | apple |" + record
            XCTAssertEqual(try replica.text(), expected)
            XCTAssertEqual(replica.resolve(anchor), (expected as NSString).range(of: "apple").location)
            let split = EditorProjection(hidden: [NSRange(location: source.range(of: "---").location + 1, length: 8)])
            XCTAssertNil(table.resized([80, 120], unit: 4, map: split, selection: NSRange()))
        }

        func testLinksStayInsideListingAndOnlyOpenWebURLs() {
            let entry = Entry(Document.empty(id: "scene", path: "Folder/A B.md", state: ""))
            XCTAssertEqual(
                EditorLink.resolve("../Folder/A%20B.md", from: "Other/Story.md", entries: [entry]), .document("scene"))
            XCTAssertNil(EditorLink.resolve("../../Folder/A%20B.md", from: "Other/Story.md", entries: [entry]))
            XCTAssertEqual(
                EditorLink.pastedPath("Folder/A B.md", from: "Other/Story.md", entries: [entry]), "</Folder/A B.md>")
            var guest = entry
            guest.url = "https://example.org/s/folder?doc=scene"
            XCTAssertNil(EditorLink.pastedPath("Folder/A B.md", from: "Other/Story.md", entries: [guest]))
            XCTAssertEqual(EditorLink.destination(guest), guest.url)
            XCTAssertNil(EditorLink.resolve("javascript:alert(1)", from: "", entries: []))
            XCTAssertNil(EditorLink.resolve("https://name@example.org", from: "", entries: []))
            XCTAssertEqual(
                EditorLink.resolve("www.example.org", from: "", entries: []),
                .web(URL(string: "https://www.example.org")!))
        }

        @MainActor
        func testNestedMarkdownAndFountainTitlesRenderWithoutEditingSource() throws {
            let text = "**first *line\nsecond* end**"
            let md = NSTextStorage(string: text)
            let prose = EditorStyle(format: "md", size: 12, face: "JetBrains Mono")
            prose.paint(md, NSRange(location: 0, length: md.length), active: nil, marks: try EditorMark.parse(text))
            let index = (text as NSString).range(of: "second").location
            let font = try XCTUnwrap(md.attribute(.font, at: index, effectiveRange: nil) as? UIFont)
            XCTAssertTrue(font.fontDescriptor.symbolicTraits.contains([.traitBold, .traitItalic]))
            XCTAssertEqual(md.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor, .clear)
            XCTAssertEqual(md.string, text)

            let script = "Title: Night\nAuthor: Jo\n\nSAM ^\n_Hello_."
            let storage = NSTextStorage(string: script)
            let style = EditorStyle(format: "fountain", size: 12, face: "Courier Prime")
            style.paint(storage, NSRange(location: 0, length: storage.length), active: nil)
            let title = storage.attribute(.paragraphStyle, at: 7, effectiveRange: nil) as? NSParagraphStyle
            XCTAssertEqual(title?.alignment, .center)
            XCTAssertEqual(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor, .clear)
            let hello = (script as NSString).range(of: "Hello").location
            XCTAssertEqual(
                storage.attribute(.underlineStyle, at: hello, effectiveRange: nil) as? Int,
                NSUnderlineStyle.single.rawValue)
            XCTAssertEqual(storage.string, script)
        }

        @MainActor
        func testPreviewRevealsActiveSyntaxWithoutChangingSource() {
            let style = EditorStyle(format: "md", size: 15, face: "JetBrains Mono")
            let source = "# Title\n\n**Text**"
            let storage = NSTextStorage(string: source)
            let range = NSRange(location: 0, length: storage.length)
            style.paint(storage, range, active: nil)
            XCTAssertEqual(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor, .clear)
            style.paint(storage, range, active: 0)
            XCTAssertEqual(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor, .secondaryLabel)
            XCTAssertEqual(storage.string, source)
        }

        @MainActor
        func testReadingKeepsSelectionAndRejectsNativeCommandsAndRetainedUndo() async throws {
            let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
            addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
            let document = try await SyncSession.create(path: "Reading.md", directory: directory)
            let api = API(origin: directory, token: nil)
            let session = SyncSession(id: document.id, api: api, directory: directory)
            let run = Task { await session.run() }
            defer { run.cancel() }
            for _ in 0..<100 where !session.editable { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(session.edit(TextEdit(range: NSRange(), text: "Read")))
            let controls = EditorControls()
            let surface = EditorSurface(
                session: session, controls: controls, api: api, directory: directory,
                style: EditorStyle(format: "md", size: 15, face: "JetBrains Mono"))
            let coordinator = surface.makeCoordinator()
            let view = surface.makeView(coordinator)
            defer { EditorSurface.dismantleUIView(view, coordinator: coordinator) }
            XCTAssertFalse(view.isEditable)
            XCTAssertTrue(view.isSelectable)
            let selection = NSRange(location: 0, length: 4)
            view.selectedRange = selection
            XCTAssertFalse(coordinator.textView(view, shouldChangeTextIn: selection, replacementText: "Write"))
            let format = EditorCommand.wrap(selection, in: "Read", map: controls.projection, before: "**", after: "**")
            controls.submit?(format)
            controls.insert("Blocked")
            XCTAssertEqual(session.text, "Read")

            controls.setEditing(true)
            XCTAssertTrue(view.isEditable)
            XCTAssertEqual(view.selectedRange, selection)
            controls.submit?(format)
            XCTAssertEqual(session.text, "**Read**")
            let history = try XCTUnwrap(view.undoManager)
            XCTAssertTrue(history.canUndo)
            controls.setEditing(false)
            XCTAssertNil(view.undoManager)
            XCTAssertFalse(history.canUndo)
            history.undo()
            controls.submitTable(format, at: 0)
            XCTAssertEqual(session.text, "**Read**")

            // Native replacements can bypass the preflight delegate.
            view.textStorage.replaceCharacters(in: selection, with: "Blocked")
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            XCTAssertEqual(view.text, "**Read**")
            XCTAssertEqual(session.text, "**Read**")
            XCTAssertFalse(view.isEditable)
            controls.setEditing(true)
            history.undo()
            XCTAssertEqual(session.text, "Read")
            controls.setEditing(false)

            let incoming = TextEdit(range: NSRange(location: 4, length: 0), text: " together")
            XCTAssertTrue(session.edit(incoming))
            coordinator.remote([incoming])
            XCTAssertEqual(view.text, "Read together")
            XCTAssertFalse(view.isEditable)
        }
    }
#endif
