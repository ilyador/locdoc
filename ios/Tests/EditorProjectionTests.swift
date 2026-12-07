import XCTest

@testable import Locdoc

final class EditorProjectionTests: XCTestCase {
    private let record = "[[comment(Sam): Hello]]"

    func testParagraphAfterTableOrCSVPreservesExistingBreaks() throws {
        for block in ["| Name |\n| --- |\n| 🥭 |", "[Budget](budget.csv)", "![Budget](budget.csv)"] {
            let end = block.utf16.count
            for (suffix, missing) in [("", 2), ("\n", 1), ("\n\n", 0), ("\n\n\n", 0)] {
                let text = block + suffix
                let mark = try XCTUnwrap(EditorMark.parse(text).first { $0.kind == .table || $0.kind == .csv })
                let paragraph = try XCTUnwrap(mark.paragraphAfterTable(in: text as NSString))
                XCTAssertEqual(paragraph.first, end + 2)
                XCTAssertEqual(paragraph.missing, missing)
                XCTAssertNil(mark.paragraphAfterTable(in: (text + "More") as NSString))
                XCTAssertEqual(mark.moving(by: TextEdit(range: NSRange(location: end, length: suffix.utf16.count), text: "")), mark)
            }
        }
    }

    func testMarkdownChaptersKeepVisibleLabelsAndSourceOffsets() async throws {
        let source = [
            "😀 Notes", "======", "", "   # **First** [*draft*](doc.md) &amp; `a*b` ###",
            "~~~", "## Example", "~~~", "", "    # Code", "", "> ## Repeated", "- #### Repeated",
            "###### ![Map](map.png) ~~old~~ \\* <https://example.org>", "#", "####### Too deep",
            "# One" + record + "Two", "# " + record, "## `" + record + "`", record, "### עברית [notes] <b>literal</b>",
        ].joined(separator: "\n")
        let chapters = try await Chapter.read(source, format: "md")
        XCTAssertEqual(chapters.map(\.title), [
            "First draft & a*b", "Repeated", "Repeated", "Map old * https://example.org",
            "OneTwo", record, "עברית [notes] <b>literal</b>",
        ])
        XCTAssertEqual(chapters.map(\.level), [1, 2, 4, 6, 1, 2, 3])
        XCTAssertEqual(chapters.map(\.depth), [0, 1, 2, 3, 0, 1, 2])
        XCTAssertEqual(chapters.map(\.offset), ["   #", "> ##", "- ####", "###### !", "# One", "## `", "### עברית"]
            .map { (source as NSString).range(of: $0).location })
        let plain = try await Chapter.read(source, format: "txt")
        XCTAssertTrue(plain.isEmpty)
    }

    func testStoryChaptersExcludeNotesAndComments() async throws {
        let screenplay = [
            "INT. ROOM - DAY #1#", "", "# Act *one*", "/*", "# Hidden", ".Hidden", "*/",
            "## _Later_ [[note]]", ".FLASHBACK " + record, "", "חוץ. רחוב",
        ].joined(separator: "\n")
        let scenes = try await Chapter.read(screenplay, format: "fountain")
        XCTAssertEqual(scenes.map(\.title), ["INT. ROOM - DAY 1", "Act one", "Later", "FLASHBACK", "חוץ. רחוב"])
        XCTAssertEqual(scenes.map(\.level), [1, 1, 2, 3, 3])
        XCTAssertEqual(scenes.last?.offset, (screenplay as NSString).range(of: "חוץ").location)
        let story = "# tag\n/*\n=== hidden ===\n*/\n // = skipped\n  === start_here(x) ===\n= étape // comment\n== function add(x, y)\n===\nStory"
        let knots = try await Chapter.read(story, format: "ink")
        XCTAssertEqual(knots.map(\.title), ["start_here", "étape", "add"])
        XCTAssertEqual(knots.map(\.level), [1, 2, 1])
        XCTAssertEqual(knots.first?.offset, (story as NSString).range(of: "  ===").location)
    }

    func testChapterJumpFollowsShiftedDuplicateButRejectsAmbiguity() async throws {
        let source = "# Repeat\n# Repeat"
        let chapters = try await Chapter.read(source, format: "md")
        let jump = try XCTUnwrap(ChapterJump(document: "doc", chapter: try XCTUnwrap(chapters.last), in: chapters))
        let shifted = try await Chapter.read("A much longer introduction\n\n" + source, format: "md")
        XCTAssertEqual(jump.resolve(in: shifted), shifted.last?.offset)
        XCTAssertNil(jump.resolve(in: Array(shifted.dropFirst())))
    }

    func testItalicAndBoldToggleIndependentlyAndExcludeSelectionWhitespace() throws {
        let replica = try Replica()
        _ = try replica.edit(TextEdit(range: NSRange(), text: " word \n"))
        var selection = NSRange(location: 0, length: 7)
        for (delimiter, expected, bold, italic) in [
            ("**", " **word** \n", true, false), ("*", " ***word*** \n", true, true),
            ("**", " *word* \n", false, true), ("*", " word \n", false, false),
        ] {
            let command = EditorCommand.wrap(
                selection, in: try replica.text() as NSString, map: EditorProjection(),
                before: delimiter, after: delimiter)
            _ = try replica.edit(command.changes)
            let actual = try replica.text()
            XCTAssertEqual(actual, expected)
            selection = command.selection
            XCTAssertEqual((actual as NSString).substring(with: selection), "word")
            let kinds = try EditorMark.parse(actual).map(\.kind)
            XCTAssertEqual(kinds.contains(.bold), bold)
            XCTAssertEqual(kinds.contains(.italic), italic)
        }
    }

    func testLinkEscapesPreservePeerPassageAndUndoAsOneChange() throws {
        let original = "🍊 [word]\nend\\"
        let writer = try Replica()
        let peer = try Replica()
        try writer.replay(peer.edit(TextEdit(range: NSRange(), text: original)))
        let anchor = try peer.selection((original as NSString).range(of: "word"))
        let command = EditorCommand.link(
            NSRange(location: 0, length: original.utf16.count), in: original as NSString, suffix: "](<a.md>)",
            map: EditorProjection())
        try peer.replay(writer.edit(command.changes))
        XCTAssertEqual(try peer.text(), "[🍊 \\[word\\] end\\\\](<a.md>)")
        XCTAssertEqual(try EditorMark.parse(peer.text()).first?.kind, .link)
        XCTAssertEqual(peer.resolve(anchor.0), 6)
        XCTAssertEqual(peer.resolve(anchor.1), 10)
        try peer.replay(writer.navigate(redo: false).0)
        XCTAssertEqual(try peer.text(), original)
        XCTAssertEqual(peer.resolve(anchor.0), 4)
        XCTAssertEqual(peer.resolve(anchor.1), 8)
    }

    func testPresenceMatchesVisibleSelectionAndCaretAfterBoundaryInsert() throws {
        let writer = try Replica()
        let peer = try Replica()
        try peer.replay(writer.edit(TextEdit(range: NSRange(), text: "word end")))
        let range = NSRange(location: 0, length: 4)
        let selected = try writer.selection(range)
        let caret = try writer.selection(NSRange(location: 4, length: 0))
        let edit = TextEdit(range: NSRange(location: 4, length: 0), text: "new")
        try writer.replay(peer.edit(edit))
        let moved = EditorProjection.moved(range, by: edit)
        XCTAssertEqual(peer.resolve(selected.0), moved.location)
        XCTAssertEqual(peer.resolve(selected.1), NSMaxRange(moved))
        XCTAssertEqual(peer.resolve(caret.0), 7)
        XCTAssertEqual(peer.resolve(caret.1), 7)
    }

    func testQueuedRenameChecksTheOtherGrammarOnlyWhileItDiffers() throws {
        let literal = "`" + record + "`"
        for pending in [true, false] {
            let writer = try Replica()
            _ = try writer.edit(TextEdit(range: NSRange(), text: literal))
            if pending {
                XCTAssertThrowsError(try writer.navigate(redo: false, plain: false, both: true))
                XCTAssertEqual(try writer.text(), literal)
            } else {
                _ = try writer.navigate(redo: false, plain: false)
                XCTAssertEqual(try writer.text(), "")
            }
        }
    }

    func testRejectedUndoKeepsHistoryAndPeerRecord() throws {
        let writer = try Replica()
        let peer = try Replica()
        try writer.replay(peer.edit(TextEdit(range: NSRange(), text: "A\\")))
        try peer.replay(writer.edit(TextEdit(range: NSRange(location: 2, length: 0), text: "X")))
        try writer.replay(peer.edit(TextEdit(range: NSRange(location: 3, length: 0), text: record)))
        XCTAssertThrowsError(try writer.navigate(redo: false, plain: true)) { error in
            XCTAssertTrue(error.localizedDescription.contains("conversation"))
        }
        XCTAssertTrue(writer.canUndo)
        XCTAssertFalse(writer.canRedo)
        XCTAssertEqual(try writer.text(), try peer.text())
    }

    func testMarkerLookupAtGapEdgesAfterTyping() throws {
        let text = "Text" + record + "\n\n" + record + "\nTail" + record
        var map = try EditorProjection.parse(text, plain: true)
        XCTAssertEqual(map.records.count, 3)
        XCTAssertEqual(map.hidden.count, 2)
        let change = TextEdit(range: NSRange(location: 2, length: 0), text: "more")
        XCTAssertTrue(map.advance(change, removed: "", nearby: "", source: text))
        for (index, gap) in map.hidden.enumerated() {
            let caret = map.visible(gap.location)
            XCTAssertEqual(map.visible(NSMaxRange(gap) - 1), caret)
            XCTAssertEqual(map.source(caret, trailing: false), gap.location)
            XCTAssertEqual(map.source(caret, trailing: true), NSMaxRange(gap))
            let group = try XCTUnwrap(map.markers(in: NSRange(location: caret, length: 0)).first)
            XCTAssertEqual(group.0, caret)
            XCTAssertEqual(group.1.count, index == 0 ? 2 : 1)
            XCTAssertEqual(group.1.first?.location, gap.location)
            XCTAssertTrue(map.markers(in: NSRange(location: caret - 1, length: 0)).isEmpty)
        }
    }

    func testUTF16AroundHiddenConversation() throws {
        let source = "😀\(record)אב"
        let map = try EditorProjection.parse(source, plain: true)
        XCTAssertEqual(map.display(source), "😀אב")
        let caret = NSRange(location: 2, length: 0)
        let after = 2 + record.utf16.count
        XCTAssertEqual(map.replacements(caret, text: "x", in: source)?.first?.range.location, 2)
        XCTAssertEqual(map.replacements(caret, text: "\n", in: source)?.first?.range.location, after)
        XCTAssertEqual(map.replacements(caret, text: "\\", in: source)?.first?.range.location, after)
        XCTAssertEqual(
            map.replacements(NSRange(location: 2, length: 1), text: "", in: source)?.first?.range.location, after)
        XCTAssertEqual(map.replacements(NSRange(location: 0, length: 2), text: "", in: source)?.first?.range.length, 2)
        XCTAssertNil(map.replacements(NSRange(location: 0, length: 4), text: "", in: source))
        let full = NSRange(location: 0, length: 4)
        XCTAssertEqual(map.visible(map.source(full)), full)
    }

    func testLiteralMarkdownAndStandaloneThreads() throws {
        let source = "A\n\(record)\nB\n`\(record)`"
        XCTAssertEqual(try EditorProjection.parse(source, plain: false).display(source), "A\nB\n`\(record)`")
        XCTAssertEqual(try EditorProjection.parse(source, plain: true).display(source), "A\nB\n``")
    }

    func testOrdinaryTypingShiftsRecordsWithoutRewritingThem() throws {
        let source = "hello\(record)"
        var map = try EditorProjection.parse(source, plain: false)
        let change = TextEdit(range: NSRange(location: 1, length: 0), text: "i, ")
        let updated = "hi, ello" + record
        XCTAssertTrue(map.advance(change, removed: "", nearby: "", source: updated))
        XCTAssertEqual(map, try EditorProjection.parse(updated, plain: false))
        XCTAssertFalse(map.advance(TextEdit(range: change.range, text: "`"), removed: "", nearby: "", source: updated))
    }

    func testOrdinaryEditsThatChangeRecordGrammarRequireReparse() throws {
        for (original, at, inserted, plain) in [
            ("[[comment(Sam): ]]", 16, "X", true),
            ("   " + record, 0, " ", false),
        ] {
            var map = try EditorProjection.parse(original, plain: plain)
            let edit = TextEdit(range: NSRange(location: at, length: 0), text: inserted)
            let updated = (original as NSString).replacingCharacters(in: edit.range, with: inserted)
            XCTAssertFalse(map.advance(edit, removed: "", nearby: "", source: updated))
            let parsed = try EditorProjection.parse(updated, plain: plain)
            XCTAssertNotEqual(map.records.count, parsed.records.count)
        }
    }

    func testProseBetweenBlankLinesCanShiftRecordsInMarkdownWithLinks() throws {
        let source = "[read](a.md)\n\nA sentence.\n\n" + record
        var map = try EditorProjection.parse(source, plain: false)
        let edit = TextEdit(range: (source as NSString).range(of: "entence"), text: "tory")
        let updated = (source as NSString).replacingCharacters(in: edit.range, with: edit.text)
        XCTAssertTrue(map.advance(edit, removed: "entence", nearby: "", source: updated))
        XCTAssertEqual(map, try EditorProjection.parse(updated, plain: false))
    }

    func testPasteAtHiddenLineBreakIsOneUndoableChange() throws {
        let original = "A\n" + record
        let map = try EditorProjection.parse(original, plain: true)
        let replica = try Replica()
        _ = try replica.edit(TextEdit(range: NSRange(), text: original))
        replica.stopCapturing()
        let anchor = try replica.position(2)
        let edits = try XCTUnwrap(map.replacements(NSRange(location: 1, length: 0), text: "🍊\nC", in: original))
        _ = try replica.edit(edits)
        let updated = try replica.text()
        XCTAssertEqual(updated, "A🍊\n" + record + "\nC")
        XCTAssertEqual(replica.resolve(anchor), 4)
        let parsed = try EditorProjection.parse(updated, plain: true)
        XCTAssertEqual(parsed.display(updated), "A🍊\nC")
        _ = try replica.navigate(redo: false)
        XCTAssertEqual(try replica.text(), original)
        XCTAssertEqual(replica.resolve(anchor), 2)
    }

    func testDeletingLastLetterCannotEscapeAnIntactRecord() throws {
        let source = "A\\X" + record
        let map = try EditorProjection.parse(source, plain: true)
        let deletion = TextEdit(range: NSRange(location: 2, length: 1), text: "")
        var incremental = map
        XCTAssertFalse(incremental.advance(deletion, removed: "X", nearby: "", source: source))
        XCTAssertNil(map.validated([deletion], in: source, plain: true))
        XCTAssertNotNil(map.validated([TextEdit(range: deletion.range, text: "Y")], in: source, plain: true))
    }

    func testCodeSplitsAroundConversationsAndUnsafeLinksAreRefused() throws {
        let source = "left" + record + "right"
        let map = try EditorProjection.parse(source, plain: false)
        for (before, after, allowed) in [("`", "`", true), ("[", "](<doc.md>)", false), ("**", "**", true)] {
            let command = EditorCommand.wrap(
                NSRange(location: 0, length: 9), in: "leftright", map: map, before: before, after: after)
            XCTAssertEqual(map.validated(command.changes, in: source, plain: false) != nil, allowed)
            if before == "`" {
                let replica = try Replica()
                _ = try replica.edit(TextEdit(range: NSRange(), text: source))
                _ = try replica.edit(command.changes)
                XCTAssertEqual(try replica.text(), "`left`" + record + "`right`")
            }
        }
    }

    func testViewportKeepsOmissionAcrossBlankLinesAndInvalidatesOnEdit() {
        let text = NSMutableString(string: "/*\n" + String(repeating: "Cut scene.\n\n", count: 500) + "INT. ROOM\n*/")
        let start = text.range(of: "INT. ROOM").location
        let checkpoints = EditorFountain.Checkpoints()
        for _ in 0..<2 {
            var script = checkpoints.state(at: start, in: text)
            XCTAssertEqual(script.read("INT. ROOM", followedByText: true), .note)
        }
        text.replaceCharacters(in: NSRange(location: 0, length: 2), with: "AB")
        checkpoints.invalidate(from: 0, in: text)
        var script = checkpoints.state(at: start, in: text)
        XCTAssertEqual(script.read("INT. ROOM", followedByText: true), .scene)
    }

    func testMarkIndexTracksNestedRangesAcrossGroupBoundaries() throws {
        let text = String(repeating: "**[word](file.md)**\n", count: 250)
        var expected = try EditorMark.parse(text).sorted { $0.range.location < $1.range.location }
        var index = EditorMarkIndex(expected)
        for edit in [
            TextEdit(range: NSRange(), text: "🍊"),
            TextEdit(range: NSRange(location: 1250, length: 902), text: ""),
            TextEdit(range: NSRange(location: 6, length: 0), text: "new"),
        ] {
            index.move(edit)
            expected = expected.compactMap { $0.moving(by: edit) }
            for start in stride(from: 0, to: text.utf16.count, by: 43) {
                let range = NSRange(location: start, length: 17)
                XCTAssertEqual(
                    index.intersecting(range), expected.filter { NSIntersectionRange($0.range, range).length > 0 })
            }
        }
    }

    func testMediaUsesServerGrammarAndUTF16() throws {
        let text =
            "😀 ![label](a.png) \n`![literal](b.png)` [![linked](c.png)](https://example.org) ![external](https://example.org/d.png)"
        let images = try EditorMark.parse(text).filter { $0.kind == .image }
        XCTAssertEqual(images.map(\.value), ["a.png"])
        let image = try XCTUnwrap(images.first)
        XCTAssertEqual(image.range.location, 3)
        XCTAssertEqual((text as NSString).substring(with: image.range), "![label](a.png)")
    }

    func testOnlyBreaksInsideListParagraphsStayTight() throws {
        let text = "🍊 first\nsecond\n\n- item\n  continued  \n  still here\n  - nested\n    next\n- last"
        let breaks = try EditorMark.parse(text).filter { $0.kind == .continuation }
        let source = text as NSString
        let expected = ["\n  continued", "\n  still", "\n    next"].map {
            NSRange(location: source.range(of: $0).location, length: 1)
        }
        XCTAssertEqual(breaks.map(\.range), expected)
    }

    func testNativeTasksAndLinksExcludeLiteralCode() throws {
        let text = "- [x] [read](<Folder/Scene one.md>)\n\n```\n- [ ] [literal](x.md)\n```"
        let marks = try EditorMark.parse(text)
        XCTAssertEqual(marks.map(\.kind), [.task, .link, .literal])
        XCTAssertEqual((text as NSString).substring(with: marks[0].range), "[x]")
        XCTAssertEqual(marks[1].value, "Folder/Scene one.md")
    }

    func testNestedAndMultilineMarkdownRetainsExactSourceSpans() throws {
        let text = "🍊 **first *line\nsecond* end** and `*literal*`\n\n| A | B |\n|---|---|\n| [go](a.md) | x |"
        let marks = try EditorMark.parse(text)
        let source = text as NSString
        func spans(_ kind: EditorMark.Kind) -> [String] {
            marks.filter { $0.kind == kind }.map { source.substring(with: $0.range) }
        }
        XCTAssertEqual(spans(.bold), ["**first *line\nsecond* end**"])
        XCTAssertEqual(spans(.italic), ["*line\nsecond*"])
        XCTAssertEqual(spans(.code), ["`*literal*`"])
        XCTAssertEqual(spans(.link), ["[go](a.md)"])
    }

    func testTitlePageEndsBeforeDialogueAndDualCuesShareInk() {
        var script = EditorFountain()
        XCTAssertEqual(script.read("Title: Night", followedByText: true), .title)
        XCTAssertEqual(script.prefixLength, 7)
        XCTAssertEqual(script.read("Author:", followedByText: true), .credit)
        XCTAssertEqual(script.read("   Jo", followedByText: true), .credit)
        XCTAssertEqual(script.prefixLength, 3)
        XCTAssertEqual(script.read("Draft date: March", followedByText: false), .metadata)
        _ = script.read("", followedByText: true)
        XCTAssertEqual(script.read("Title: Another line", followedByText: false), .action)
        _ = script.read("", followedByText: true)
        XCTAssertEqual(script.read("SAM (V.O.) ^", followedByText: true), .cue)
        XCTAssertEqual(SpeakerInk.key("@Sam (V.O.) ^"), "SAM")
        let colors = SpeakerInk.assign(["Sam", "Jo"], keeping: [:])
        XCTAssertNotEqual(colors["SAM"], colors["JO"])
        XCTAssertEqual(SpeakerInk.assign(["Jo", "SAM"], keeping: colors), colors)
    }

    func testFountainDialogueAndCompletionPreserveExtensions() {
        let script = "INT. ROOM - DAY\n\nSAM (V.O.)\n(quietly)\nHere.\n\n@דנה\nכן."
        XCTAssertEqual(EditorFountain.names(in: script), ["SAM", "דנה"])
        var block = EditorFountain()
        XCTAssertEqual(block.read("SAM", followedByText: true), .cue)
        XCTAssertEqual(block.read("(quietly)", followedByText: true), .parenthetical)
        XCTAssertEqual(block.read("Here.", followedByText: false), .dialogue)
        let cue = EditorFountain.completion(in: "SA (V.O.)", at: 2)
        XCTAssertEqual(cue?.range, NSRange(location: 0, length: 2))
        XCTAssertEqual(cue?.replacement("Sam"), "@Sam")
        XCTAssertNil(EditorFountain.completion(in: "SA text", at: 2))
        XCTAssertEqual(EditorFountain.completion(in: "@ד", at: 2)?.typed, "ד")
    }

    func testTextKitParagraphFixesPreserveUntouchedCRDTItems() throws {
        let source = "AB" + record + "xx😀\n"
        let map = try EditorProjection.parse(source, plain: true)
        let range = NSRange(location: 0, length: 7)
        let expected = NSRange(location: 3, length: 0)
        let insertion = map.changedText(in: source, range: range, replacement: "ABxxx😀\n", preferred: expected)
        XCTAssertEqual(insertion, TextEdit(range: expected, text: "x"))
        let emoji = map.changedText(in: source, range: range, replacement: "ABxx😃\n", preferred: nil)
        XCTAssertEqual(emoji, TextEdit(range: NSRange(location: 4, length: 2), text: "😃"))
    }

    func testFormattingPreservesRecordAndRelativePositionsThroughUndo() throws {
        let original = "left" + record + "right"
        let replica = try Replica()
        _ = try replica.edit(TextEdit(range: NSRange(location: 0, length: 0), text: original))
        let anchor = try replica.position(5)
        let map = try EditorProjection.parse(original, plain: true)
        let bold = EditorCommand.wrap(
            NSRange(location: 0, length: 9), in: "leftright", map: map, before: "**", after: "**")
        _ = try replica.edit(bold.changes)
        XCTAssertEqual(try replica.text(), "**left**" + record + "**right**")
        XCTAssertEqual(replica.resolve(anchor), 9)
        let marked = try EditorProjection.parse(replica.text(), plain: true)
        let undo = EditorCommand.wrap(bold.selection, in: "**left****right**", map: marked, before: "**", after: "**")
        _ = try replica.edit(undo.changes)
        XCTAssertEqual(try replica.text(), original)
        XCTAssertEqual(replica.resolve(anchor), 5)
    }

    func testTaskListsContinueUncheckedAndToggleAcrossLines() throws {
        let source = "- [x] done\n- later"
        let map = EditorProjection()
        let edit = try XCTUnwrap(
            EditorCommand.tasks(NSRange(location: 0, length: source.utf16.count), in: source as NSString, map: map))
        XCTAssertEqual(edit.changes, [TextEdit(range: NSRange(location: 11, length: 2), text: "- [ ] ")])
        XCTAssertEqual(
            EditorCommand.continueList(at: 10, in: source as NSString, map: map)?.changes.first?.text, "\n- [ ] ")
        XCTAssertEqual(EditorCommand.continueList(at: 6, in: "- [ ] ", map: map)?.changes.first?.text, "")
    }

    func testInkTargetsRespectCommentsAndStitchScope() throws {
        let source = "=== garden ===\n= gate\n/*\n=== secret\n*/\n// = omitted\n=== house\n= gate"
        XCTAssertEqual(EditorInk.targets(in: source), ["END", "DONE", "garden", "garden.gate", "house", "house.gate"])
        let text = "🦊\n-> garden.g" as NSString
        let cue = try XCTUnwrap(EditorInk.completion(in: text, at: text.length))
        XCTAssertEqual(text.substring(with: cue.range), "garden.g")
        XCTAssertEqual(cue.replacement("garden.gate"), "garden.gate")
        XCTAssertNil(EditorInk.completion(in: "// -> x", at: 7))
    }

    func testInkHighlightKeepsProseInertAndMasksMultilineComments() {
        let source = "/* 🥭\n-> hidden */\n* Choice -> garden # tag"
        XCTAssertEqual(EditorInk.maskComments(source).utf16.count, source.utf16.count)
        let blocks = EditorInk.blockComments(in: source)
        var lexer = EditorInk.Lexer()
        var tokens: [EditorInk.Token] = []
        var start = 0
        for line in source.components(separatedBy: "\n") {
            lexer.read(line, offset: start, blocks: blocks) { kind, _ in tokens.append(kind) }
            start += line.utf16.count + 1
        }
        XCTAssertEqual(tokens, [.comment, .comment, .choice, .divert, .tag])
        tokens.removeAll()
        lexer.read("true prose {score > 2}", offset: 0, blocks: []) { kind, _ in tokens.append(kind) }
        XCTAssertEqual(tokens, [.name, .op, .value])
    }

    func testRejectsStaleTextKitRange() {
        XCTAssertNil(
            EditorProjection().changedText(
                in: "a", range: NSRange(location: 0, length: 2),
                replacement: "", preferred: nil))
    }

    func testRemoteSelectionBoundariesAndDeletion() {
        let selected = NSRange(location: 5, length: 3)
        func moved(_ at: Int, _ count: Int, _ value: String) -> NSRange {
            EditorProjection.moved(selected, by: TextEdit(range: NSRange(location: at, length: count), text: value))
        }
        XCTAssertEqual(moved(5, 0, "😀"), NSRange(location: 7, length: 3))
        XCTAssertEqual(moved(8, 0, "😀"), selected)
        XCTAssertEqual(moved(6, 0, "😀"), NSRange(location: 5, length: 5))
        XCTAssertEqual(moved(4, 6, "x"), NSRange(location: 5, length: 0))
    }
}
