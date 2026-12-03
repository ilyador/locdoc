import XCTest

@testable import Locdoc

final class HistoryTests: XCTestCase {
    func testBothVersionsSurviveInlineAndWholeLineChanges() {
        for (old, new) in [
            ("", "a"), ("a", ""), ("same", "same"),
            ("one\ntwo\nthree\n", "one\nthree\nfour\n"),
            ("A blue door\n🍊\nend", "A red door\n🍊🍊\nend"),
            ("abc\nabc\nabc", "abc\nabc"),
            (String(repeating: "old\n", count: 1500), String(repeating: "new\n", count: 1500)),
        ] {
            let diff = HistoryDiff(current: new, previous: old)
            let before = NSMutableString(string: diff.text)
            let after = NSMutableString(string: diff.text)
            for mark in diff.marks.reversed() {
                (mark.kind == .removed ? after : before).deleteCharacters(in: mark.range)
            }
            XCTAssertEqual(before as String, old)
            XCTAssertEqual(after as String, new)
        }
    }

    func testWordChangeKeepsSurroundingTextUnmarked() {
        let diff = HistoryDiff(current: "A red door", previous: "A blue door")
        XCTAssertEqual(diff.marks.map { (diff.text as NSString).substring(with: $0.range) }, ["blue", "red"])
    }
}
