import SwiftUI
import UniformTypeIdentifiers

private struct ExportText: FileDocument {
    static let readableContentTypes = [UTType.data]
    let text: String
    init(_ text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents, let value = String(data: data, encoding: .utf8)
        else { throw CocoaError(.fileReadCorruptFile) }
        text = value
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

func formatLabel(_ ext: String) -> String {
    switch ext {
    case "txt": "Plain text"
    case "fountain": "Fountain"
    case "ink": "Ink"
    default: "Markdown"
    }
}

struct DocumentOptions: View {
    let session: SyncSession
    let shelf: Shelf
    let path: String
    @Binding var command: String?
    var editing = true
    @Binding var history: Bool
    @Binding var discard: Bool
    let close: () -> Void
    @State private var draft: String?
    @State private var exporting = false
    @State private var moving = false
    @State private var cancelReference: String?
    @State private var problem: String?

    private var ext: String { (path as NSString).pathExtension.lowercased() }
    private var tools: [(String, String)] {
        guard editing, session.editable else { return [] }
        switch ext {
        case "md":
            return [
                ("TextH", "Heading"), ("ListBullets", "Bulleted list"), ("ListChecks", "Todo list"),
                ("Quotes", "Blockquote"), ("Code", "Inline code"),
            ]
        case "ink": return [("GitBranch", "Insert choice"), ("ArrowBendUpRight", "Insert divert")]
        default: return []
        }
    }

    var body: some View {
        LDDialog(title: "Document options", close: close) {
            Text(path).font(LD.font(15)).foregroundStyle(LD.muted).frame(minHeight: 24).padding(.bottom, 22)
            if !tools.isEmpty {
                LazyVGrid(columns: [.init(), .init()], spacing: 0) {
                    ForEach(tools, id: \.0) { icon, title in
                        row(icon, title, height: 38) {
                            close()
                            command = icon
                        }
                    }
                }
                LD.line.frame(height: 1).padding(.top, 10).padding(.bottom, 8)
            }
            row("DownloadSimple", "Download " + formatLabel(ext)) { exporting = true }
            if shelf.space.owner {
                row("ArrowCounterClockwise", "Version history") {
                    close()
                    history = true
                }
                if let entry = shelf.entries.first(where: { $0.id == session.id }) { rename(entry) }
            }
            if ext == "md" || ext == "fountain" {
                HStack(spacing: 10) {
                    Glyph("Image").foregroundStyle(LD.accent)
                    VStack(alignment: .leading, spacing: 7) {
                        Text(String(format: "%.1f MB of 50 MB used", Double(session.document?.usage ?? 0) / 1e6))
                            .font(LD.font(14, .semibold))
                        Text("Images up to 5 MB · Videos up to 20 MB").font(LD.font(13)).foregroundStyle(LD.muted)
                    }
                }.padding(16).frame(maxWidth: .infinity, minHeight: 78, alignment: .leading)
                    .background(LD.subtle, in: RoundedRectangle(cornerRadius: 6)).padding(.vertical, 22)
            }
            ForEach(session.blockedUploads, id: \.self) { reference in
                Button("Cancel upload " + reference) {
                    if session.needsRecovery && !session.editable && session.text.contains(reference) {
                        cancelReference = reference
                        return
                    }
                    Task {
                        do { try await session.cancelUpload(reference) } catch { problem = error.localizedDescription }
                    }
                }
            }
            if session.creationRefused {
                Text("The server could not create this document. Try a different name above or download your draft.")
                    .font(LD.font(13)).foregroundStyle(LD.warning)
            }
            if session.recoveryDraft != nil {
                Button("Discard local draft", role: .destructive) { discard = true }
            }
            if let error = session.error { Button(error) { session.retry() }.foregroundStyle(LD.warning) }
            if let problem { Text(problem).foregroundStyle(LD.warning) }
        }
        .confirmationDialog(
            "Cancel this upload? The attachment link will remain in the draft and may stop working.",
            isPresented: Binding(get: { cancelReference != nil }, set: { if !$0 { cancelReference = nil } }),
            titleVisibility: .visible, presenting: cancelReference
        ) { reference in
            Button("Cancel upload", role: .destructive) {
                Task {
                    do { try await session.cancelUpload(reference, confirmedReference: true) } catch {
                        problem = error.localizedDescription
                    }
                }
            }
        }
        .fileExporter(
            isPresented: $exporting, document: exporting ? ExportText(session.text) : nil,
            contentType: UTType(filenameExtension: ext) ?? .data,
            defaultFilename: (path as NSString).lastPathComponent
        ) { result in
            if case .failure(let error) = result { problem = error.localizedDescription }
        }
    }

    private func row(_ icon: String, _ title: String, height: CGFloat = 46, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 11) {
                Glyph(icon)
                Text(title).font(LD.font(height == 38 ? 14 : 15))
            }
            .padding(.horizontal, 8).frame(maxWidth: .infinity, minHeight: height, alignment: .leading)
            .contentShape(Rectangle())
        }
    }

    private func rename(_ entry: Entry) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Rename or move document").font(LD.font(14, .medium))
            HStack(spacing: 8) {
                TextField("Path", text: Binding(get: { draft ?? path }, set: { draft = $0 }))
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                    .font(LD.font(15)).padding(.horizontal, 12).frame(height: 44)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(LD.line))
                Button("Apply") {
                    guard !moving else { return }
                    let value = draft ?? path
                    moving = true
                    Task {
                        defer { moving = false }
                        do {
                            try await shelf.move(entry, to: value)
                            if (draft ?? path) == value { close() }
                        } catch { problem = error.localizedDescription }
                    }
                }.disabled(moving)
                    .foregroundStyle(LD.secondary).padding(.horizontal, 15).frame(height: 44)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(LD.line))
            }
            Text("Change the folder path to move. Relative attachment links may need updating.")
                .font(LD.font(13)).lineSpacing(3).foregroundStyle(LD.muted)
        }.padding(.top, 22)
    }
}
