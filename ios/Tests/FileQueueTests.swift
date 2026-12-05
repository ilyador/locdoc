import XCTest

@testable import Locdoc

final class FileQueueTests: XCTestCase {
    private func file(_ id: String, _ path: String) -> Entry {
        Entry(.empty(id: id, path: path, state: ""))
    }

    func testUndoDuringAnotherDeleteStaysBoundToItsOwnItem() throws {
        let a = file("a", "A.md")
        let b = file("b", "B.md")
        let first = FileDeletion(id: "first", entry: a, removed: [a])
        let second = FileDeletion(id: "second", entry: b, removed: [b])
        var feedback = FileFeedback()
        let request = feedback.beginDelete()
        feedback.deleted(first, request: request)
        let visible = try XCTUnwrap(feedback.notice)
        let next = feedback.beginDelete()
        XCTAssertTrue(feedback.beginRestore(try XCTUnwrap(visible.undo)))
        XCTAssertFalse(feedback.beginRestore(first))
        feedback.deleted(second, request: next)
        XCTAssertFalse(feedback.isRestoring(second))
        feedback.restored(first, queued: false)
        feedback.endRestore(first)
        feedback.dismiss(visible.id)
        XCTAssertEqual(feedback.notice?.undo?.id, second.id)
        feedback.dismiss(try XCTUnwrap(feedback.notice?.id))
        XCTAssertEqual(feedback.shortcut?.id, second.id)
    }

    func testLateDeleteAndRestoreCannotHideAnError() throws {
        let entry = file("doc", "Note.md")
        let deletion = FileDeletion(id: "delete", entry: entry, removed: [entry])
        var feedback = FileFeedback()
        let request = feedback.beginDelete()
        let failure = FileNotice(name: "Other.md", result: "Could not delete.", failed: true)
        feedback.failed(failure)
        feedback.deleted(deletion, request: request)
        XCTAssertEqual(feedback.notice?.id, failure.id)
        feedback.dismiss(failure.id)
        XCTAssertEqual(feedback.notice?.undo?.id, deletion.id)
        XCTAssertTrue(feedback.beginRestore(deletion))
        feedback.failed(failure)
        feedback.restored(deletion, queued: true)
        XCTAssertEqual(feedback.notice?.id, failure.id)
        feedback.dismiss(failure.id)
        XCTAssertNil(feedback.shortcut)
    }

    func testFileChangesExpireOnlyTheFallbackAndLateResponsesCannotReviveIt() throws {
        let entry = file("doc", "Note.md")
        let deletion = FileDeletion(id: "delete", entry: entry, removed: [entry])
        var feedback = FileFeedback()
        let older = feedback.beginDelete()
        let latest = feedback.beginDelete()
        feedback.deleted(deletion, request: latest)
        let id = try XCTUnwrap(feedback.notice?.id)
        feedback.forgetShortcut()
        XCTAssertEqual(feedback.shortcut?.id, deletion.id)
        feedback.dismiss(id)
        feedback.deleted(deletion, request: older)
        XCTAssertNil(feedback.shortcut)
        let pending = feedback.beginDelete()
        feedback.clear()
        feedback.deleted(deletion, request: pending)
        XCTAssertNil(feedback.notice)
        XCTAssertNil(feedback.shortcut)
    }

    func testInvalidMoveDoesNotBlockLaterChangesAndProjectedFoldersAreValid() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = FileQueue(directory: root)
        let original = file("doc", "Note.md")
        for target in ["Draft", "Draft.pdf", "Missing/Note.md", "Note.md/Other.md"] {
            do {
                try await queue.enqueue(kind: "move-file", entry: original, path: target, entries: [original])
                XCTFail("Accepted invalid move")
            } catch is SyncFailure {}
        }
        let pending = try await queue.hasPending()
        XCTAssertFalse(pending)
        try await queue.enqueue(kind: "create-folder", entry: nil, path: "New", entries: [original])
        let entries = try await queue.project([original])
        try await queue.enqueue(kind: "move-file", entry: original, path: "New/Draft.MD", entries: entries)
        let projected = try await queue.project([original])
        XCTAssertEqual(projected.first?.path, "New/Draft.MD")
    }

    func testUndoRetractsUnsentDeleteAcrossReopen() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = file("doc", "Note.md")
        let id = try await FileQueue(directory: root).enqueue(
            kind: "delete-file", entry: original, path: original.path, entries: [original]).id
        let reopened = FileQueue(directory: root)
        try await reopened.enqueue(kind: "restore", entry: nil, path: original.path, entries: [], trashID: id)
        let pending = try await reopened.hasPending()
        XCTAssertFalse(pending)
        let visible = try await reopened.project([original])
        XCTAssertEqual(visible, [original])
    }

    func testUndoAfterReconciliationProjectsOnlyItsOriginalAndRejectsDuplicateRestore() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = FileQueue(directory: root)
        let original = file("doc", "Note.md")
        let replacement = file("other", original.path)
        let id = UUID().uuidString
        do {
            try await queue.enqueue(
                kind: "restore", entry: nil, path: original.path,
                entries: [replacement], trashID: id, undoEntries: [original])
            XCTFail("Undo must not replace another file")
        } catch is SyncFailure {}
        try await queue.enqueue(
            kind: "restore", entry: nil, path: original.path,
            entries: [], trashID: id, undoEntries: [original])
        let reopened = FileQueue(directory: root)
        let visible = try await reopened.project([])
        XCTAssertEqual(visible, [original])
        let occupied = try await reopened.project([replacement])
        XCTAssertEqual(occupied, [replacement])
        do {
            try await reopened.enqueue(
                kind: "restore", entry: nil, path: original.path,
                entries: [], trashID: "server-trash-id")
            XCTFail("Recently deleted must not queue a second restore for the same path")
        } catch is SyncFailure {}
    }

    func testQueuedRestoreDoesNotPutChildrenInsideAReplacementFolder() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = FileQueue(directory: root)
        let old = Entry(folder: "Notes", identity: "old")
        let replacement = Entry(folder: old.path, identity: "replacement")
        try await queue.enqueue(
            kind: "restore", entry: nil, path: old.path, entries: [], trashID: UUID().uuidString,
            undoEntries: [old, file("doc", "Notes/A.md")])
        let visible = try await queue.project([replacement])
        XCTAssertEqual(visible, [replacement])
    }

    func testReopenMoveDeleteRestoreAndReplacementAtSameName() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = file("first", "draft.md")
        let queue = FileQueue(directory: root)
        try await queue.enqueue(kind: "move-file", entry: original, path: "final.md", entries: [original])
        let reopened = FileQueue(directory: root)
        let moved = try await reopened.project([original])
        XCTAssertEqual(moved.map(\.path), ["final.md"])
        try await reopened.enqueue(kind: "delete-file", entry: moved.first, path: "final.md", entries: moved)
        let deleted = try await queue.project([original])
        XCTAssertTrue(deleted.isEmpty)
        let items = try await queue.items()
        let deletion = try XCTUnwrap(items.first { $0.deletedPath == "final.md" })
        try await queue.enqueue(kind: "restore", entry: nil, path: "final.md", entries: [], trashID: deletion.id)
        let restored = try await reopened.project([original])
        XCTAssertEqual(restored, moved)
        let replacement = file("second", "draft.md")
        let projected = try await reopened.project([replacement])
        XCTAssertTrue(projected.contains(replacement))
    }

    @MainActor
    func testCollisionMovesOnlyTheDraftAndFreezesCancellationWithItsTarget() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = FileQueue(directory: root)
        let local = try await SyncSession.create(path: "Taken.md", directory: root)
        let other = file("other", local.path)
        let rows = [other, Entry(local)]
        try await queue.enqueue(kind: "move-file", entry: rows[1], path: "Free.md", entries: rows)
        let projected = try await queue.project(rows)
        XCTAssertEqual(projected.map(\.path), ["Taken.md", "Free.md"])
        let store = SyncStore(directory: root)
        let saved = try await store.creation(local.id)
        let original = try XCTUnwrap(saved)
        let alternate = try await queue.alternative(for: local.id, from: local.path)
        var next = original
        next.earlier.append(original.request)
        next.request = try XCTUnwrap(alternate)
        try await queue.redirect(local.id, from: original, to: next)
        let move = try XCTUnwrap(next.request.moves.first)
        do {
            try await FileQueue(directory: root).cancel(id: move)
            XCTFail("A frozen creation still depends on this target")
        } catch is SyncFailure {}
        try await store.discard(local.id, revision: nil, creation: next)
        try await queue.cancel(id: move)
        let pending = try await queue.hasPending()
        XCTAssertFalse(pending)
    }

    func testPendingFolderUsesReceiptIdentityAndCannotMoveIntoItself() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = FileQueue(directory: root)
        try await queue.enqueue(kind: "create-folder", entry: nil, path: "A", entries: [])
        let rows = try await queue.project([file("one", "A/Page.md"), file("two", "AB/Other.md")])
        let folder = try XCTUnwrap(rows.first(where: \.folder))
        let commands = try await queue.items()
        XCTAssertEqual(folder.identity, "new." + (try XCTUnwrap(commands.first)).id)
        do {
            try await queue.enqueue(kind: "move-folder", entry: folder, path: "A/Inside", entries: rows)
            XCTFail("A folder cannot contain itself")
        } catch is SyncFailure {}
        try await queue.enqueue(kind: "move-folder", entry: folder, path: "B", entries: rows)
        let moved = try await queue.project(rows)
        XCTAssertEqual(moved.map(\.path), ["B/Page.md", "AB/Other.md", "B"])
        let queued = try await queue.items()
        try await queue.cancel(id: XCTUnwrap(queued.last).id)
        let unchanged = try await queue.project(rows)
        XCTAssertEqual(unchanged, rows)
    }

    func testPendingFolderDeletionKeepsUnexpectedChildrenVisible() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = FileQueue(directory: root)
        try await queue.enqueue(kind: "create-folder", entry: nil, path: "Notes", entries: [])
        let rows = try await queue.project([file("a", "Notes/A.md")])
        let folder = try XCTUnwrap(rows.first(where: \.folder))
        try await queue.enqueue(kind: "delete-folder", entry: folder, path: folder.path, entries: rows)
        let before = try await queue.project(rows)
        XCTAssertTrue(before.isEmpty)
        let changed = rows + [file("b", "Notes/B.md")]
        let after = try await queue.project(changed)
        XCTAssertEqual(after, changed)
    }
}
