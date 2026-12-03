import SwiftUI
import WidgetKit

private struct RecentEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot?
}

private struct RecentProvider: TimelineProvider {
    func placeholder(in context: Context) -> RecentEntry {
        let now = Date()
        let samples = [
            ("Field notes", "Writing/Field notes.md", 2),
            ("Opening scene", "Screenplay/Opening scene.fountain", 31),
            ("Interview questions", "Research/Interview questions.md", 120),
            ("Location scouting", "Production/Location scouting.txt", 300),
            ("Story outline", "Writing/Story outline.ink", 1440),
            ("Reading list", "Reading list.md", 2880),
            ("First draft", "Writing/First draft.md", 4320),
        ]
        let excerpts = [
            "We reached the coast just before sunrise. The last fishing boats were already leaving the harbour.",
            "A strip of light moves slowly across the floor as the door opens.",
            "What changed after the first rehearsal? Which scenes surprised you?",
            "Check the courtyard light before lunch and bring the longer lens.",
            "By the time Mara reaches the station, the platform is empty.",
            "Notes on the opening chapter.", "The train leaves at six.",
        ]
        let documents = zip(samples, excerpts).map { sample, excerpt in
            let (title, path, minutes) = sample
            return WidgetDocument(
                id: UUID().uuidString, title: title, path: path,
                modified: Int64(now.timeIntervalSince1970) - Int64(minutes * 60), shared: minutes == 31,
                preview: excerpt)
        }
        return RecentEntry(date: now, snapshot: WidgetSnapshot(workspace: UUID(), documents: documents))
    }

    func getSnapshot(in context: Context, completion: @escaping (RecentEntry) -> Void) {
        let snapshot = WidgetSnapshot.read()
        if context.isPreview && snapshot?.documents.isEmpty != false {
            completion(placeholder(in: context))
        } else {
            completion(RecentEntry(date: .now, snapshot: snapshot))
        }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<RecentEntry>) -> Void) {
        let now = Date()
        let snapshot = WidgetSnapshot.read()
        var entries = [RecentEntry(date: now, snapshot: snapshot)]
        guard let snapshot, !snapshot.documents.isEmpty else {
            completion(Timeline(entries: entries, policy: .never))
            return
        }
        // The app reloads on listing changes. Between edits only the short
        // ages change. Schedule those locally without waking the app.
        func ages(_ date: Date) -> [String?] {
            snapshot.documents.map { $0.modified.map { recentAge($0, date) } }
        }
        var previous = ages(now)
        for minute in stride(from: 5, through: 355, by: 5) {
            let date = now.addingTimeInterval(Double(minute * 60))
            let next = ages(date)
            if next != previous {
                entries.append(RecentEntry(date: date, snapshot: snapshot))
                previous = next
            }
        }
        completion(Timeline(entries: entries, policy: .after(now.addingTimeInterval(6 * 3600))))
    }
}

@main
struct RecentDocumentsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetSnapshot.kind, provider: RecentProvider()) { entry in
            RecentDocumentsView(snapshot: entry.snapshot, date: entry.date)
                .containerBackground(LD.sidebar, for: .widget)
        }
        .configurationDisplayName("Recent documents")
        .description("Open a recently edited Locdoc document.")
        .supportedFamilies([.systemLarge])
        .contentMarginsDisabled()
    }
}
