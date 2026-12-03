import QuickLook
import SwiftUI

private struct SavedVersion: Decodable, Identifiable {
    let id: String
    let created: TimeInterval
    var date: Date { Date(timeIntervalSince1970: created) }
    var timestamp: String { date.formatted(date: .abbreviated, time: .standard) }
}

private struct Snapshot: Decodable {
    struct Previous: Decodable {
        let created: TimeInterval
        let content: String
    }
    let content: String
    let previous: Previous?
}

private enum SelectedVersion {
    case loading(SavedVersion)
    case loaded(SavedVersion, Snapshot)
    case failed(SavedVersion, String)

    var version: SavedVersion {
        switch self {
        case .loading(let version), .loaded(let version, _), .failed(let version, _): return version
        }
    }

    var snapshot: Snapshot? {
        if case .loaded(_, let snapshot) = self { return snapshot }
        return nil
    }
}

private var deletionColor: Color {
    Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 228 / 255, green: 154 / 255, blue: 157 / 255, alpha: 1)
                : UIColor(red: 189 / 255, green: 69 / 255, blue: 73 / 255, alpha: 1)
        })
}

struct History: View {
    let api: API
    let id: String
    let path: String
    let directory: URL
    let close: () -> Void
    @State private var versions: [SavedVersion]?
    @State private var selected: SelectedVersion?
    @State private var problem: String?
    @State private var datesOpen = false
    @State private var changes = true
    @State private var restoring = false

    private var endpoint: String { "/api/docs/\(id)/versions" }
    private var error: String? {
        if case .failed(_, let message) = selected { return message }
        return problem
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button(action: close) {
                    Glyph("ArrowLeft", 20).frame(width: 36, height: 36).contentShape(Rectangle())
                }
                .disabled(restoring).accessibilityLabel("Back to document").keyboardShortcut(.cancelAction)
                Text("Version history").font(LD.font(15, .semibold)).lineLimit(1).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button {
                    datesOpen.toggle()
                } label: {
                    Glyph("CalendarBlank", 20).frame(width: 36, height: 36).contentShape(Rectangle())
                }
                .accessibilityLabel("Choose version date").accessibilityValue(datesOpen ? "Expanded" : "Collapsed")
                Button(action: restore) {
                    Text(restoring ? "Restoring…" : "Restore").font(LD.font(14, .medium))
                        .padding(.horizontal, 13).frame(height: 40)
                        .foregroundStyle(LD.primaryText).background(LD.primary, in: RoundedRectangle(cornerRadius: 6))
                }
                .accessibilityLabel("Restore this version")
                .disabled(restoring || selected?.snapshot == nil)
                .opacity(restoring || selected?.snapshot == nil ? 0.48 : 1)
            }
            .foregroundStyle(LD.secondary).padding(.horizontal, 12).frame(height: 63)
            LD.line.frame(height: 1)
            GeometryReader { frame in
                VStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 0) {
                        heading
                        if let error {
                            Text(error).font(LD.font(14)).padding(.horizontal, 24).padding(.vertical, 12)
                                .frame(maxWidth: .infinity, alignment: .leading).background(.orange.opacity(0.12))
                        }
                        if selected?.snapshot?.previous != nil && changes { legend }
                        preview
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    if datesOpen { dates.frame(height: frame.size.height * 0.35) }
                }
            }
        }
        .buttonStyle(.plain).foregroundStyle(LD.text).background(LD.surface.ignoresSafeArea())
        .accessibilityAddTraits(.isModal)
        .task { await load() }
        .task(id: selected?.version.id) { await readSelection() }
    }

    private var caption: String {
        guard let snapshot = selected?.snapshot else { return "Select a saved date to preview it." }
        guard let previous = snapshot.previous else { return "Earliest saved version" }
        return "Compared with "
            + Date(timeIntervalSince1970: previous.created).formatted(date: .abbreviated, time: .standard)
    }

    private var timestamp: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(selected?.version.timestamp ?? "Saved versions").font(LD.font(14, .medium))
            Text(caption).font(LD.font(12)).foregroundStyle(LD.muted)
        }
    }

    private var changeToggle: some View {
        Button {
            changes.toggle()
        } label: {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 3).fill(changes ? LD.accent : LD.surface)
                    .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(changes ? LD.accent : LD.muted))
                    .overlay { if changes { Glyph("Check", 12).foregroundStyle(LD.surface) } }
                    .frame(width: 14, height: 14)
                Text("Show changes").font(LD.font(12))
            }.frame(minHeight: 32).contentShape(Rectangle())
        }.accessibilityValue(changes ? "On" : "Off")
    }

    private var heading: some View {
        Group {
            if selected?.snapshot?.previous != nil {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        timestamp.fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 0)
                        changeToggle.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        timestamp
                        changeToggle
                    }
                }
            } else {
                timestamp
            }
        }
        .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 8)
    }

    private var legend: some View {
        HStack(spacing: 12) {
            Text("Added").underline(color: LD.accent).padding(.horizontal, 4)
                .background(LD.soft, in: RoundedRectangle(cornerRadius: 3))
            Text("Removed").strikethrough().foregroundStyle(deletionColor).padding(.horizontal, 4)
                .background(deletionColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 3))
        }.font(LD.font(12)).padding(.horizontal, 20).padding(.bottom, 12)
    }

    @ViewBuilder private var preview: some View {
        if case .loaded(let version, let snapshot) = selected {
            HistoryPreview(api: api, directory: directory, id: id, path: path, snapshot: snapshot, changes: changes)
                .id(version.id + (changes ? "-diff" : "-plain"))
        } else {
            let message =
                versions == nil && problem == nil
                ? "Loading versions…"
                : versions?.isEmpty == true
                    ? "Saved versions will appear here as you edit."
                    : error == nil ? "Loading version…" : "Choose a version to read it."
            Text(message).font(LD.font(14)).foregroundStyle(LD.muted).padding(.horizontal, 20).padding(.top, 24)
        }
    }

    private var dates: some View {
        let days = Dictionary(grouping: versions ?? []) { Calendar.current.startOfDay(for: $0.date) }
        return VStack(spacing: 0) {
            LD.line.frame(height: 1)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 24) {
                    ForEach(days.keys.sorted(by: >), id: \.self) { day in
                        VStack(alignment: .leading, spacing: 0) {
                            Text(day.formatted(date: .long, time: .omitted)).font(LD.font(12, .medium))
                                .foregroundStyle(LD.muted).padding(.horizontal, 12).padding(.bottom, 8)
                            ForEach(days[day] ?? []) { version in
                                let current = version.id == selected?.version.id
                                Button {
                                    guard !restoring, !current else { return }
                                    selected = .loading(version)
                                    problem = nil
                                } label: {
                                    HStack {
                                        Text(version.date.formatted(date: .omitted, time: .standard))
                                            .font(LD.font(14, current ? .medium : .regular)).monospacedDigit()
                                        Spacer()
                                        if current { Glyph("Check", 16) }
                                    }
                                    .foregroundStyle(current ? LD.accent : LD.secondary)
                                    .padding(.horizontal, 12).frame(minHeight: 44)
                                    .background(current ? LD.soft : Color.clear, in: RoundedRectangle(cornerRadius: 5))
                                    .contentShape(Rectangle())
                                }
                                .disabled(restoring).accessibilityLabel("Saved version " + version.timestamp)
                                .accessibilityAddTraits(current ? .isSelected : [])
                            }
                        }
                    }
                }.padding(12)
            }
        }.background(LD.sidebar)
    }

    private func load() async {
        struct Response: Decodable { let versions: [SavedVersion] }
        do {
            let result: Response = try await api.get(endpoint)
            try Task.checkCancellation()
            versions = result.versions
            selected = result.versions.first.map(SelectedVersion.loading)
        } catch { if !Task.isCancelled { problem = error.localizedDescription } }
    }

    private func readSelection() async {
        guard case .loading(let version) = selected else { return }
        do {
            let snapshot: Snapshot = try await api.get(endpoint + "/" + version.id)
            guard !Task.isCancelled, selected?.version.id == version.id else { return }
            selected = .loaded(version, snapshot)
        } catch {
            guard !Task.isCancelled, selected?.version.id == version.id else { return }
            selected = .failed(version, error.localizedDescription)
        }
    }

    private func restore() {
        guard !restoring, case .loaded(let version, _) = selected else { return }
        restoring = true
        problem = nil
        Task {
            defer { restoring = false }
            do {
                _ = try await api.data(endpoint + "/" + version.id + "/restore", method: "POST")
                close()
            } catch { problem = error.localizedDescription }
        }
    }
}

private struct HistoryPreview: View {
    let api: API
    let directory: URL
    let id, path: String
    let snapshot: Snapshot
    let changes: Bool
    @State private var source: PreviewSource?
    @State private var error: String?
    @State private var media: URL?

    var body: some View {
        let format = (path as NSString).pathExtension.lowercased()
        Group {
            if let source, !source.diff.text.isEmpty {
                VersionText(api: api, directory: directory, id: id, source: source, style: style(format)) { media = $0 }
                    .quickLookPreview($media)
            } else {
                Text(error ?? (source == nil ? "Loading version…" : "Empty version"))
                    .font(LD.font(14)).foregroundStyle(LD.muted).padding(.horizontal, 20).padding(.top, 24)
            }
        }
        .task {
            guard source == nil else { return }
            do {
                source = try await PreviewSource.make(
                    snapshot.content, previous: changes ? snapshot.previous?.content : nil, format: format)
            } catch { self.error = error.localizedDescription }
        }
    }

    private func style(_ format: String) -> EditorStyle {
        let script = format == "fountain"
        let key = script ? "editor.script." : "editor.prose."
        let prefs = UserDefaults.standard
        let face = prefs.string(forKey: key + "face") ?? (script ? "Courier Prime" : "JetBrains Mono")
        return EditorStyle(
            format: format, size: prefs.object(forKey: key + "size") as? Int ?? 12,
            face: face, fonts: EditorFonts.faces(face, api: api),
            lineHeight: prefs.object(forKey: key + "lineHeight") as? Double ?? 1.85,
            spacing: prefs.object(forKey: key + "spacing") as? Double ?? 0.15,
            width: prefs.double(forKey: key + "width"), scroll: true)
    }
}

private struct PreviewSource {
    let diff: HistoryDiff
    let marks: [EditorMark]

    static func make(_ content: String, previous: String?, format: String) async throws -> PreviewSource {
        func reading(_ raw: String) throws -> String {
            let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            return try EditorProjection.parse(normalized, plain: format == "txt" || format == "ink").display(normalized)
        }
        let diff = try HistoryDiff(current: reading(content), previous: previous.map(reading))
        let marks = format == "md" ? try EditorMark.parse(diff.text) : []
        return PreviewSource(diff: diff, marks: marks)
    }
}

// A preview has no undo manager or connection to the live CRDT. Restore uses
// the selected server identity, preserving the original hidden conversation records.
private struct VersionText: UIViewRepresentable {
    let api: API
    let directory: URL
    let id: String
    let source: PreviewSource
    let style: EditorStyle
    let open: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(open: open) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.backgroundColor = .clear
        view.textContainer.lineFragmentPadding = 0
        view.textContainerInset = UIEdgeInsets(top: 12, left: 20, bottom: 32, right: 20)
        view.accessibilityLabel = "Saved version content"
        view.textStorage.setAttributedString(NSAttributedString(string: source.diff.text, attributes: style.base))
        view.addGestureRecognizer(
            UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap(_:))))
        context.coordinator.load(view, preview: self)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {}
    static func dismantleUIView(_ view: UITextView, coordinator: Coordinator) { coordinator.work?.cancel() }

    @MainActor final class Coordinator: NSObject {
        private static let media = NSAttributedString.Key("LocdocHistoryMedia")
        let open: (URL) -> Void
        var work: Task<Void, Never>?

        init(open: @escaping (URL) -> Void) { self.open = open }

        @objc func tap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view as? UITextView else { return }
            var point = gesture.location(in: view)
            point.x -= view.textContainerInset.left
            point.y -= view.textContainerInset.top
            let index = view.layoutManager.characterIndex(
                for: point, in: view.textContainer,
                fractionOfDistanceBetweenInsertionPoints: nil)
            guard index < view.textStorage.length,
                let url = view.textStorage.attribute(Self.media, at: index, effectiveRange: nil) as? URL
            else { return }
            open(url)
        }

        private func paint(_ view: UITextView, _ preview: VersionText) async {
            let storage = view.textStorage
            var offset = 0
            while offset < storage.length && !Task.isCancelled {
                let length = min(8192, storage.length - offset)
                let range = storage.mutableString.lineRange(for: NSRange(location: offset, length: length))
                storage.beginEditing()
                preview.style.paint(
                    storage, range, active: nil, marks: preview.source.marks, column: max(1, view.bounds.width - 40))
                for mark in preview.source.diff.marks {
                    let span = NSIntersectionRange(mark.range, range)
                    guard span.length > 0 else { continue }
                    if mark.kind == .added {
                        storage.addAttributes(
                            [
                                .backgroundColor: UIColor(LD.soft), .underlineStyle: NSUnderlineStyle.single.rawValue,
                                .underlineColor: UIColor(LD.accent),
                            ], range: span)
                    } else {
                        let color = UIColor(deletionColor)
                        storage.addAttributes(
                            [
                                .backgroundColor: color.withAlphaComponent(0.12), .foregroundColor: color,
                                .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                            ], range: span)
                    }
                }
                storage.endEditing()
                offset = NSMaxRange(range)
                await Task.yield()
            }
        }

        func load(_ view: UITextView, preview: VersionText) {
            work = Task { [weak view] in
                await Task.yield()
                guard let view, !Task.isCancelled else { return }
                await paint(view, preview)
                guard !Task.isCancelled else { return }
                if let first = preview.source.diff.marks.first {
                    let range = NSRange(location: first.range.location, length: 1)
                    let glyph = view.layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                    view.layoutManager.ensureLayout(forGlyphRange: glyph)
                    let rect = view.layoutManager.boundingRect(forGlyphRange: glyph, in: view.textContainer)
                    let y = max(0, rect.minY + view.textContainerInset.top - 24)
                    view.setContentOffset(
                        CGPoint(x: 0, y: min(y, max(0, view.contentSize.height - view.bounds.height))), animated: false)
                }
                let cache = EditorCache(directory: preview.directory)
                for mark in preview.source.marks.reversed() where mark.kind == .image {
                    guard !Task.isCancelled else { return }
                    guard
                        let url = try? await cache.media(api: preview.api, id: preview.id, path: mark.value, token: nil)
                    else { continue }
                    let image = UIImage(contentsOfFile: url.path)
                    let thumbnail = await image?.byPreparingThumbnail(ofSize: CGSize(width: 1000, height: 720))
                    let play = UIImage(
                        systemName: "play.circle", withConfiguration: UIImage.SymbolConfiguration(pointSize: 48))
                    guard let thumb = thumbnail ?? play, !Task.isCancelled else { continue }
                    let attachment = NSTextAttachment()
                    attachment.image = thumb
                    let scale = min(
                        1, max(1, view.bounds.width - 40) / max(1, thumb.size.width), 240 / max(1, thumb.size.height))
                    attachment.bounds.size = CGSize(width: thumb.size.width * scale, height: thumb.size.height * scale)
                    let row = NSMutableAttributedString(attachment: attachment)
                    row.addAttribute(Self.media, value: url, range: NSRange(location: 0, length: row.length))
                    row.append(NSAttributedString(string: "\n"))
                    view.textStorage.insert(row, at: mark.range.location)
                }
            }
        }
    }
}
