import SwiftUI
import WidgetKit

#if LOCDOC_WIDGET_TESTS
    @testable import Locdoc
#endif

struct RecentDocumentsView: View {
    let snapshot: WidgetSnapshot?
    let date: Date

    @ScaledMetric(relativeTo: .body) private var titleSize: CGFloat = 15

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                BrandWordmark(size: 24)
                Spacer()
                Text("By date").font(LD.font(13)).foregroundStyle(LD.muted)
            }
            .frame(height: 28).padding(.horizontal, 7).padding(.bottom, 10)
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
                                row(document, latest: document.id == rows.first?.id)
                                    .frame(height: area.size.height / CGFloat(capacity))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .privacySensitive()
                        }
                    }
                }
                .padding(.top, 6)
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
        .padding(.horizontal, 11).padding(.top, 16).padding(.bottom, 10)
        .foregroundStyle(LD.text)
        .environment(\.layoutDirection, .leftToRight)
    }

    static func capacity(height: CGFloat, titleSize: CGFloat) -> Int {
        max(1, Int(height / max(44, ceil(titleSize * 2.25) + 11)))
    }

    private func row(_ document: WidgetDocument, latest: Bool) -> some View {
        let path = document.path as NSString
        let folder = path.deletingLastPathComponent
        let suffix = documentSuffix(document.path)
        let age = document.modified.flatMap { $0 > 0 ? recentAge($0, date) : nil }
        return HStack(alignment: .top, spacing: 7) {
            Glyph("FileText", titleSize + 2).padding(.top, 2)
                .foregroundStyle(latest ? LD.accent : LD.secondary)
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(document.title).font(LD.font(titleSize, latest ? .semibold : .regular))
                        .foregroundStyle(latest ? LD.accent : LD.text)
                    if !suffix.isEmpty {
                        Text(suffix).font(LD.font(titleSize * 0.74)).fixedSize()
                    }
                }
                if document.shared || age != nil || !folder.isEmpty {
                    HStack(spacing: 5) {
                        if document.shared {
                            Glyph("LinkSimple", 12).accessibilityHidden(false).accessibilityLabel("Shared")
                        }
                        if let age { Text(age).monospacedDigit().fixedSize() }
                        if !folder.isEmpty {
                            if age != nil { Text("·") }
                            Text(folder.replacingOccurrences(of: "/", with: " / ")).truncationMode(.head)
                        }
                    }.font(LD.font(titleSize * 0.8))
                }
            }
            Spacer(minLength: 0)
        }
        .lineLimit(1).foregroundStyle(LD.muted)
        .padding(.horizontal, 7).padding(.vertical, 4)
        .background(latest ? LD.soft : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .combine)
    }
}
