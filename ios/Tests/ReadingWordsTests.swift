import XCTest

@testable import Locdoc

final class ReadingWordsTests: XCTestCase {
    func testWidgetExcerptUsesReadingTextAndBoundsUnicode() async {
        let source =
            "## Heading\n\n**Read** [this](private.md)\n\n[[comment(Sam): " + String(repeating: "hidden ", count: 200)
            + "]]\n\nNext"
        let preview = await ReadingWords.preview(source, format: "md")
        XCTAssertEqual(preview, "Heading Read this Next")
        let emoji = await ReadingWords.preview(String(repeating: "👩🏽‍💻", count: 500), format: "txt")
        XCTAssertLessThanOrEqual(emoji.utf8.count, 640)
        XCTAssertEqual(emoji, String(repeating: "👩🏽‍💻", count: emoji.count))
    }

    // Shared examples from the web word-count, plain-text, Ink and Fountain tests.
    func testReadingContent() async {
        let plain =
            "# Title with ![alt](image.png) and **bold**\n[[comment(ana): hidden words here]]\n`code` [link](target.md)"
        let cases = [
            ("txt", plain, 9),
            ("md", plain, 6),
            ("md", "## **One**\n\n- [x] Done\n- [ ] Pending\n\n1. Next\n\n---", 4),
            ("md", "**Bold** and [linked words](https://example.test/path \"a hidden title\")", 4),
            ("md", "![an image caption](_media/a-photo.png)\n\n[reference]: https://example.test \"Hidden title\"", 0),
            ("md", "Read [this][ref].\n\n[ref]: https://example.test", 2),
            ("md", "```rust\nlet value = 2;\n```", 3),
            ("md", "Hello, world! Café déjà vu. שלום", 6),
            ("md", "wor[[comment(alex): note]]\n\n[[comment(ana): separate]]d", 1),
            ("md", "to**ge**ther and a`b`c", 3),
            ("md", "| First | Last |\n| --- | --- |\n| A | B |", 4),
            (
                "fountain",
                "Title: Signal\n\n!Hello world.\n\n[[Hidden note]]\n\n/* Hidden words */\n\n# Outline\n= Hidden synopsis",
                3
            ),
            ("fountain", "Author: One\nDraft Date: Today\n\n[[unfinished\n\nSpoken words\n/* literal", 5),
            ("fountain", "\\[[visible note]]\n#hashtag\n== spoken\n[[hidden\n  \nstill hidden]]", 4),
            ("ink", "VAR key = 1\n=== gate ===\nHello there. # tag\n* [Go inside] -> END\n// no words", 4),
            ("ink", "one{logic}word\n/*hidden*/ VAR state = 2\nRead <- knot\n/* unfinished", 2),
        ]
        for (format, source, expected) in cases {
            let actual = await ReadingWords.count(source, format: format)
            XCTAssertEqual(actual, expected, "\(format) \(source)")
        }
    }
}
