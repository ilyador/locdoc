import XCTest

@testable import Locdoc

final class ReplicaTests: XCTestCase {
    func testUndoGroupsTypingAndReplaysOnlyLocalChanges() throws {
        let writer = try Replica()
        let peer = try Replica()
        try writer.replay(peer.edit(TextEdit(range: NSRange(location: 0, length: 0), text: "base")))
        XCTAssertFalse(writer.canUndo)
        for (index, letter) in ["a", "b"].enumerated() {
            try peer.replay(writer.edit(TextEdit(range: NSRange(location: index, length: 0), text: letter)))
        }
        writer.stopCapturing()
        try peer.replay(writer.edit(TextEdit(range: NSRange(location: 2, length: 0), text: "!")))
        try writer.replay(peer.edit(TextEdit(range: NSRange(location: 1, length: 0), text: "🍊")))
        let (remove, changes) = try writer.navigate(redo: false)
        XCTAssertEqual(changes, [TextEdit(range: NSRange(location: 4, length: 1), text: "")])
        try peer.replay(remove)
        try peer.replay(writer.navigate(redo: false).0)
        XCTAssertEqual(try peer.text(), "🍊base")
        XCTAssertFalse(writer.canUndo)
        XCTAssertTrue(writer.canRedo)
        try peer.replay(writer.navigate(redo: true).0)
        XCTAssertEqual(try peer.text(), "a🍊bbase")
        _ = try writer.edit(TextEdit(range: NSRange(location: 0, length: 0), text: "new"))
        XCTAssertFalse(writer.canRedo)
    }

    func testBatchRejectsInvalidSuffixBeforePublishingAnyChange() throws {
        let writer = try Replica()
        let reader = try Replica()
        try reader.replay(writer.edit(TextEdit(range: NSRange(location: 0, length: 0), text: "🍊")))
        let prefix = TextEdit(range: NSRange(location: 0, length: 0), text: "**")
        let split = TextEdit(range: NSRange(location: 3, length: 1), text: "")
        XCTAssertThrowsError(try writer.edit([prefix, split]))
        XCTAssertEqual(try writer.text(), "🍊")
        let suffix = TextEdit(range: NSRange(location: 4, length: 0), text: "**")
        try reader.apply(writer.edit([prefix, suffix]))
        XCTAssertEqual(try reader.text(), "**🍊**")
    }

    // Match the TextKit workload so device runs can distinguish replica time
    // from text storage, projection and layout work.
    func testMidScriptReplicaCostAndDeltaSize() throws {
        let scene = "INT. LIBRARY - DAY\n\nSAM\nIs that the last page?\n\n"
        let half = String(repeating: scene, count: 5400)
        let tail = half + "[[comment(A): Last scene]]"
        let replica = try Replica()
        _ = try replica.edit(TextEdit(range: NSRange(location: 0, length: 0), text: half + tail))
        let start = half.utf16.count
        var bytes = 0
        let elapsed = try ContinuousClock().measure {
            for i in 0..<100 {
                let range = NSRange(location: start + i, length: 0)
                bytes += try replica.edit(TextEdit(range: range, text: "x")).count
            }
        }
        print("100 synchronous replica insertions: \(elapsed), \(bytes) update bytes")
        XCTAssertLessThan(bytes, 12_800)
        XCTAssertTrue(try replica.text() == half + String(repeating: "x", count: 100) + tail)
    }

    func testBridgeDeliversExactUTF16PatchesAndMovesPeerCursor() throws {
        let writer = try Replica()
        let reader = try Replica()
        try reader.replay(writer.edit(TextEdit(range: NSRange(location: 0, length: 0), text: "A🍊B")))
        let cursor = try reader.position(3)
        let replacement = TextEdit(range: NSRange(location: 1, length: 2), text: "אבג")
        let update = try writer.edit(replacement)
        XCTAssertEqual(try reader.apply(update), [replacement])
        XCTAssertEqual(try reader.apply(update), [])
        XCTAssertEqual(try reader.text(), "AאבגB")
        XCTAssertEqual(reader.resolve(cursor), 4)
    }

    func testFailedEditDoesNotConsumeFollowingDelta() throws {
        let writer = try Replica()
        let peer = try Replica()
        try peer.replay(writer.edit(TextEdit(range: NSRange(location: 0, length: 0), text: "🍊")))
        XCTAssertThrowsError(try writer.edit(TextEdit(range: NSRange(location: 1, length: 1), text: "")))
        XCTAssertThrowsError(try writer.apply(Data([1])))
        _ = try writer.edit(TextEdit(range: NSRange(location: 0, length: 2), text: ""))
        let resumed = try Replica()
        try resumed.replay(writer.snapshot())
        try peer.apply(resumed.diff(peer.vector()))
        XCTAssertEqual(try peer.text(), "")
    }
}
