import SwiftUI
import WidgetKit

#if LOCDOC_WIDGET_TESTS
    @testable import Locdoc
#endif

struct RecentDocumentsView: View {
    let snapshot: WidgetSnapshot?
    let date: Date

    @ScaledMetric(relativeTo: .body) private var titleSize: CGFloat = 14.5

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                BrandWordmark(size: 24)
                Spacer()
                Text("By date").font(LD.font(13)).foregroundStyle(LD.muted)
            }
            .frame(height: 28).padding(.horizontal, 7).padding(.bottom, 7)
            LD.line.frame(height: 1).padding(.horizontal, 7)
            if let snapshot, !snapshot.documents.isEmpty {
                GeometryReader { area in
                    // Reserve the same row height even when only one file
                    // exists. Never expose a partially tappable bottom row.
                    let capacity = Self.capacity(height: area.size.height, titleSize: titleSize)
                    let rows = snapshot.documents.prefix(capacity)
                    VStack(spacing: 0) {
                        ForEach(rows) { document in
                            Link(destination: document.url(workspace: snapshot.workspace)) {
                                row(document)
                                    .frame(height: area.size.height / CGFloat(capacity))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .privacySensitive()
                        }
                    }
                }
                .padding(.top, 3)
            } else {
                VStack(spacing: 8) {
                    Glyph("FileText", 25).foregroundStyle(LD.accent)
                    Text(snapshot == nil ? "Open Locdoc to see your documents." : "No documents yet.")
                        .font(LD.font(titleSize)).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .foregroundStyle(LD.muted).padding(.horizontal)
            }
        }
        .padding(.horizontal, 11).padding(.top, 16).padding(.bottom, 7)
        .foregroundStyle(LD.text)
        .environment(\.layoutDirection, .leftToRight)
    }

    static func capacity(height: CGFloat, titleSize: CGFloat) -> Int {
        // One title, two IBM Plex Sans reading lines and a little breathing room.
        max(1, Int(height / (ceil(titleSize * 3.55) + 3)))
    }

    private func row(_ document: WidgetDocument) -> some View {
        let suffix = documentSuffix(document.path)
        let age = document.modified.flatMap { $0 > 0 ? recentAge($0, date) : nil }
        let detail = titleSize * 0.82
        return HStack(alignment: .top, spacing: 7) {
            Glyph("FileText", titleSize + 1).padding(.top, 2).foregroundStyle(LD.secondary)
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(verbatim: document.title).font(LD.font(titleSize, .semibold))
                        .foregroundStyle(LD.text)
                    if !suffix.isEmpty { Text(suffix).fixedSize() }
                    Spacer(minLength: 2)
                    if document.shared {
                        Glyph("LinkSimple", detail).accessibilityHidden(false).accessibilityLabel("Shared")
                    }
                    if let age { Text(age).monospacedDigit().fixedSize() }
                }
                .lineLimit(1)
                Text(verbatim: document.preview ?? "")
                    .lineLimit(2, reservesSpace: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(LD.font(detail))
        }
        .foregroundStyle(LD.muted)
        .padding(.horizontal, 7)
        .accessibilityElement(children: .combine)
    }
}
