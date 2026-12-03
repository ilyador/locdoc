import Foundation
import XCTest

@testable import Locdoc

final class ConversationTests: XCTestCase {
    func testMarkerWaitsForExactRecordWhenThreadsArriveOutOfOrder() throws {
        let source = "A\n  [[comment(Sam): Same]]\n\nB\n[[comment(Sam): Same]]"
        let replica = try Replica()
        _ = try replica.edit(TextEdit(range: NSRange(location: 0, length: 0), text: source))
        let projection = try EditorProjection.parse(source, plain: true)
        XCTAssertEqual(projection.records.count, 2)
        XCTAssertNotEqual(projection.records.first?.location, projection.hidden.first?.location)
        func thread(_ index: Int) throws -> EditorThread {
            let position = try replica.position(projection.records[index].location)
            let row: [String: Any] = [
                "id": String(index), "source": try JSONSerialization.jsonObject(with: position),
                "name": "Sam", "body": "Same", "resolved": false, "canResolve": true, "replies": [],
            ]
            return try JSONDecoder().decode(EditorThread.self, from: JSONSerialization.data(withJSONObject: row))
        }
        let first = try thread(0)
        let second = try thread(1)
        let marker = try XCTUnwrap(first.source?.item)
        XCTAssertNil(EditorThread.current(in: [second], selected: nil, marker: marker))
        XCTAssertEqual(EditorThread.current(in: [second, first], selected: nil, marker: marker)?.id, first.id)
        XCTAssertNil(EditorThread.current(in: [second], selected: first.id, marker: marker))
        _ = try replica.edit(TextEdit(range: NSRange(location: 0, length: 0), text: "Earlier\n"))
        let shifted = try replica.position(projection.records[0].location + 8)
        XCTAssertEqual(try JSONDecoder().decode(EditorAnchor.Position.self, from: shifted).item, marker)
    }
}
