import SwiftUI
import XCTest

@testable import Locdoc

final class WidgetTests: XCTestCase {
    @MainActor
    func testOfflinePreviewFollowsCommittedDraftWithoutChangingTheRow() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let doc = try await SyncSession.create(path: "Notes.md", directory: directory)
        let store = SyncStore(directory: directory)
        let rows = await WidgetSnapshot.recent(workspace: UUID(), entries: [Entry(doc)])
        let previews = WidgetPreviews()
        let empty = await previews.fill(rows, directory: directory)
        XCTAssertEqual(empty?.documents.first?.preview, "")
        let loaded = try await store.load(doc.id)
        let replica = try XCTUnwrap(loaded?.replica)
        let delta = try replica.edit(
            .init(range: NSRange(location: 0, length: 0), text: "**Hello**[[comment(Sam): Private]]"))
        let changed = expectation(forNotification: .documentTextChanged, object: nil) { event in
            (event.object as? URL)?.lastPathComponent == doc.id
        }
        store.submit(.append(delta, revision: "draft"), id: doc.id) { XCTAssertNil($0) }
        await fulfillment(of: [changed], timeout: 3)
        XCTAssertFalse(previews.invalidate("unrelated"))
        XCTAssertTrue(previews.invalidate(doc.id))
        let updated = await previews.fill(rows, directory: directory)
        XCTAssertEqual(updated?.documents.first?.preview, "Hello")
        XCTAssertEqual(updated?.documents.first?.id, doc.id)
    }

    func testOnlyCompleteRowsFit() {
        for height: CGFloat in [311, 338, 354, 382, 400] {
            // Content insets, the brand row and its divider take 61 points.
            let available = height - 61
            let count = RecentDocumentsView.capacity(height: available, titleSize: 14.5)
            XCTAssertEqual(count, Int(available / 55))
            XCTAssertGreaterThanOrEqual(available / CGFloat(count), 55)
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
                shared: index == 1,
                preview: [
                    "We reached the coast just before sunrise. The last fishing boats were already leaving the harbour.",
                    "The room is almost dark. A strip of light moves slowly across the floor as the door opens.",
                    "מה השתנה מאז הפגישה האחרונה שלנו ואיך זה משפיע על העבודה המשותפת?",
                    "The train leaves at six. By the time Mara reaches the station, the platform is empty.",
                    "Check the light in the courtyard before lunch. Bring the longer lens and a spare battery.",
                    "Notes on the first chapter.", "", "Written and directed by the team.",
                ][index])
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
