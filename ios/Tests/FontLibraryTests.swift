import CoreText
import XCTest

@testable import Locdoc

final class FontLibraryTests: XCTestCase {
    private let origin = URL(string: "https://example.invalid")!
    private func path(_ digit: String) -> String { "/fonts/" + String(repeating: digit, count: 64) + ".woff2" }

    func testOnlyLocalPublicFontPathsAreAccepted() throws {
        let api = API(origin: origin, token: "guest")
        let request = try api.request(path("a"))
        XCTAssertEqual(request.url?.absoluteString, origin.absoluteString + path("a"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        for invalid in [
            "/fonts/short.woff2", path("g"), path("a") + "?extra", "/fonts/../api/fonts",
            "https://example.invalid" + path("a"),
        ] {
            XCTAssertThrowsError(try api.request(invalid))
        }
        XCTAssertThrowsError(try api.request(path("a"), socket: true))
    }

    func testSubsetsStaySeparateAndSharedVariableFilesAreDeduplicated() throws {
        let library = FontLibrary(origin: origin)
        let css = """
            /* Hebrew */
            @font-face {font-family: 'Sample'; font-weight: 400 700; src:url(\(path("a"))) format('woff2');}
            /* Latin */
            @font-face {font-family: "Sample"; font-weight:400; src: url('\(path("b"))');}
            @font-face {font-family: Sample; font-weight:700; src: url(\(path("c")));}
            @font-face {font-family: Sample; font-weight:700; src: url(\(path("c")));}
            """
        let faces = try XCTUnwrap(library.parse(css, names: ["Sample"])["Sample"])
        XCTAssertEqual(
            FontLibrary.Face.matching(faces, weight: 400).map(\.lastPathComponent),
            [path("b"), path("a")].map { String($0.dropFirst(7)) })
        XCTAssertEqual(
            FontLibrary.Face.matching(faces, weight: 700).map(\.lastPathComponent),
            [path("c"), path("a")].map { String($0.dropFirst(7)) })
        XCTAssertThrowsError(
            try library.parse(
                css.replacingOccurrences(of: "/fonts/", with: "https://elsewhere.invalid/fonts/"), names: ["Sample"]))
    }

    func testOfflineReopenAndFailedReplacementKeepLastCompleteFamily() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = FontLibrary(origin: origin, root: root)
        let resource = try XCTUnwrap(Bundle.main.url(forResource: "cousine-hebrew-400-normal", withExtension: "woff2"))
        let bytes = try Data(contentsOf: resource)
        let css = "@font-face {font-family: Sample; src: url(\(path("a")));}"
        let first = try await library.store(css: css, names: ["Sample"]) { _ in bytes }
        _ = try await library.store(css: css, names: ["Sample"]) { _ in throw URLError(.notConnectedToInternet) }
        do {
            _ = try await library.store(
                css: css.replacingOccurrences(of: self.path("a"), with: self.path("b")), names: ["Sample"]
            ) { _ in Data() }
            XCTFail("Accepted an empty font")
        } catch is SyncFailure {}
        let reopened = await FontLibrary(origin: origin, root: root).cached()
        XCTAssertEqual(reopened, first)
        let file = try XCTUnwrap(reopened["Sample"]?.first?.file)
        let descriptor = try XCTUnwrap(FontLibrary.Face.descriptor(file, weight: 400))
        let font = CTFontCreateWithFontDescriptor(descriptor, 15, nil)
        var letter: UniChar = 0x05D0
        var glyph: CGGlyph = 0
        XCTAssertTrue(CTFontGetGlyphsForCharacters(font, &letter, &glyph, 1))
    }
}

#if os(iOS)
    import UIKit

    extension FontLibraryTests {
        @MainActor
        func testInstalledHebrewPrecedesCategoryPartnerAndMatchesWeight() throws {
            let regular = try XCTUnwrap(
                Bundle.main.url(forResource: "cousine-hebrew-400-normal", withExtension: "woff2"))
            let bold = try XCTUnwrap(Bundle.main.url(forResource: "cousine-hebrew-700-normal", withExtension: "woff2"))
            let latin = try XCTUnwrap(Bundle.main.url(forResource: "Lora-Regular", withExtension: "ttf"))
            let faces = [
                FontLibrary.Face(file: regular, weights: 400...400),
                FontLibrary.Face(file: bold, weights: 700...700),
                FontLibrary.Face(file: latin, weights: 400...700),
            ]
            for (traits, expected) in [(UIFontDescriptor.SymbolicTraits(), regular), (.traitBold, bold)] {
                let body = EditorFonts.font("Sample", faces: faces, size: 16, traits: traits)
                let hebrew = CTFontCreateForString(body as CTFont, "א" as CFString, CFRange(location: 0, length: 1))
                let file = CTFontCopyAttribute(hebrew, kCTFontURLAttribute) as? URL
                XCTAssertEqual(file?.lastPathComponent, expected.lastPathComponent)
            }
        }

        @MainActor
        func testCatalogSearchCombinesNameAndCategoryAndPrefersPrefix() {
            XCTAssertEqual(EditorFonts.matching("lora").first?.family, "Lora")
            XCTAssertTrue(EditorFonts.matching("jet mono").contains { $0.family == "JetBrains Mono" })
            XCTAssertEqual(EditorFonts.matching("sans").count, 6)
        }
    }
#endif
