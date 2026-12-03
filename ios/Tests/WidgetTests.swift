import SwiftUI
import XCTest

@testable import Locdoc

final class WidgetTests: XCTestCase {
    func testOnlyCompleteRowsFit() {
        for height: CGFloat in [311, 338, 354, 382, 400] {
            // Content insets, the brand row and its divider take 71 points.
            let available = height - 71
            let count = RecentDocumentsView.capacity(height: available, titleSize: 15)
            XCTAssertGreaterThanOrEqual(count, 5)
            XCTAssertGreaterThanOrEqual(available / CGFloat(count), 44)
            XCTAssertLessThan(RecentDocumentsView.capacity(height: available, titleSize: 24), count)
        }
    }

    @MainActor
    func testWidgetLayouts() throws {
        let now = Date()
        let samples = [
            ("Field notes", "Writing/Field notes.md"),
            ("Opening scene and introduction", "Screenplay/Opening.fountain"),
            ("שאלות לראיון", "Research/Interviews/Questions.md"),
            ("Story outline", "Writing/Story outline.ink"),
            ("Location scouting and production schedule", "Production/Locations.txt"),
            ("Reading list", "Reading list.md"),
            ("First draft", "Writing/First draft.md"),
            ("Credits", "Production/Credits.md"),
        ]
        let documents = samples.enumerated().map { index, sample in
            WidgetDocument(
                id: UUID().uuidString, title: sample.0, path: sample.1,
                modified: Int64(now.timeIntervalSince1970) - Int64(120 + index * index * 1800),
                shared: index == 1)
        }
        let snapshot = WidgetSnapshot(workspace: UUID(), documents: documents)
        for (name, width, height, scheme) in [
            ("WidgetCompact", 292, 311, ColorScheme.light),
            ("Widget", 338, 354, ColorScheme.light),
            ("WidgetDark", 364, 382, ColorScheme.dark),
        ] {
            let view = RecentDocumentsView(snapshot: snapshot, date: now)
                .frame(width: CGFloat(width), height: CGFloat(height))
                .background(LD.sidebar).clipShape(RoundedRectangle(cornerRadius: 21))
                .environment(\.dynamicTypeSize, .large)
                .environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 3
            let image = try XCTUnwrap(renderer.uiImage)
            XCTAssertEqual(image.size, CGSize(width: width, height: height))
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
