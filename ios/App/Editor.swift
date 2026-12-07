import PhotosUI
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
struct NativeEditor: View {
    let session: SyncSession
    let api: API
    let id: String
    let path: String
    let trashed: Bool
    let name: String
    let directory: URL
    let entries: [Entry]
    let openDocument: (String) -> Void
    @Environment(\.scenePhase) private var phase

    let controls: EditorControls
    let showLink: (EditorAnchor, String) -> Void
    @State private var discussions = EditorDiscussions()
    @State private var importing = false
    @State private var choosingPhoto = false
    @State private var photo: PhotosPickerItem?
    @State private var insertion: (anchor: Data, generation: Int)?
    @State private var uploading = false
    @Binding var commentsOpen: Bool
    @Binding var optionsOpen: Bool
    @Binding var command: String?
    @Binding var appearanceOpen: Bool
    @State private var playing = false
    @State private var tableOpen = false
    @State private var composing = false
    @AppStorage private var size: Int
    @AppStorage private var face: String
    @AppStorage private var height: Double
    @AppStorage private var spacing: Double
    @AppStorage private var scroll: Bool

    init(
        session: SyncSession, api: API, id: String, path: String, trashed: Bool, name: String, directory: URL,
        entries: [Entry], openDocument: @escaping (String) -> Void, controls: EditorControls,
        showLink: @escaping (EditorAnchor, String) -> Void, commentsOpen: Binding<Bool>,
        optionsOpen: Binding<Bool>, command: Binding<String?>, appearanceOpen: Binding<Bool>
    ) {
        self.session = session
        self.api = api
        self.id = id
        self.path = path
        self.trashed = trashed
        self.name = name
        self.directory = directory
        self.entries = entries
        self.openDocument = openDocument
        self.controls = controls
        self.showLink = showLink
        _commentsOpen = commentsOpen
        _optionsOpen = optionsOpen
        _command = command
        _appearanceOpen = appearanceOpen
        let script = path.lowercased().hasSuffix(".fountain")
        let key = script ? "editor.script." : "editor.prose."
        _size = AppStorage(wrappedValue: 12, key + "size")
        _face = AppStorage(wrappedValue: script ? "Courier Prime" : "JetBrains Mono", key + "face")
        _height = AppStorage(wrappedValue: 1.85, key + "lineHeight")
        _spacing = AppStorage(wrappedValue: 0.15, key + "spacing")
        _scroll = AppStorage(wrappedValue: true, key + "scroll")
    }

    private var format: String { (path as NSString).pathExtension.lowercased() }

    private var editing: Bool { controls.editing && session.editable && !trashed }

    var body: some View {
        GeometryReader { area in
            VStack(spacing: 0) {
                if !trashed {
                    toolbar
                    LD.line.frame(height: 1)
                    if editing, format == "md", let bar = controls.tableBar {
                        TableBarHost(bar: bar)
                            .id(ObjectIdentifier(bar))
                            .frame(height: 48)
                            .background(LD.surface)
                        LD.line.frame(height: 1)
                    }
                }
                let wide = area.size.width > 850
                let layout = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
                let fonts = EditorFonts.faces(face, api: api)
                layout {
                    EditorSurface(
                        session: session, controls: controls, api: api, directory: directory,
                        style: EditorStyle(
                            format: format, size: size, face: face, fonts: fonts, lineHeight: height, spacing: spacing,
                            scroll: scroll, playing: playing), path: path, entries: entries
                    )
                    .overlay(alignment: .top) {
                        if commentsOpen && !trashed {
                            EditorComments(
                                model: discussions, api: api, id: id, cache: EditorCache(directory: directory),
                                name: name,
                                font: Font(EditorFonts.font(face, faces: fonts, size: CGFloat(size - 1))),
                                composing: $composing, marker: controls.marker, locate: { controls.noteAnchor = $0 },
                                close: { commentsOpen = false }
                            )
                            .id(controls.marker)
                            .fixedSize(horizontal: false, vertical: true)
                            .background(
                                GeometryReader { geo in
                                    Color.clear.onChange(of: geo.size.height, initial: true) { _, value in
                                        controls.noteHeight = value
                                    }
                                }
                            )
                            .padding(.leading, 22).padding(.trailing, 37)
                            .offset(y: controls.noteTop)
                        }
                    }
                    .overlay {
                        if let target = controls.link {
                            EditorLinkCard(
                                target: target, path: path, document: id, entries: entries, api: api,
                                openDocument: openDocument
                            ) { controls.link = nil }
                            .id(target.raw)
                        }
                    }
                    .clipped()
                    if format == "ink" && playing {
                        let hidden = appearanceOpen && !wide
                        LD.line.frame(width: wide ? 1 : nil, height: wide ? nil : (hidden ? 0 : 1))
                        EditorInkPlayer(
                            session: session, path: path, entries: entries, api: api, directory: directory,
                            size: size, wide: wide
                        ) { playing = false }
                        .frame(
                            width: wide ? area.size.width * 0.4 : nil,
                            height: wide ? nil : (hidden ? 0 : max(0, (area.size.height - 50) / 2))
                        )
                        .clipped().opacity(hidden ? 0 : 1).accessibilityHidden(hidden)
                    }
                }
                if editing && ["fountain", "ink"].contains(format) && !controls.suggestions.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            ForEach(controls.suggestions, id: \.self) { name in
                                Button(name) { controls.complete(name, ink: format == "ink") }.buttonStyle(.bordered)
                            }
                        }.padding(.horizontal, 12)
                    }.frame(height: 44)
                }
                if appearanceOpen && !trashed {
                    EditorAppearance(
                        face: $face, size: $size, height: $height, spacing: $spacing,
                        scroll: $scroll, script: format == "fountain", api: api
                    ) { appearanceOpen = false }
                    .frame(height: min(380, max(100, (area.size.height - 49) * 0.48)))
                    .transition(.move(edge: .bottom))
                    .zIndex(1)
                }
            }
        }
        .background(LD.surface)
        .onChange(of: phase) { _, next in if next != .active { controls.saveReading?() } }
        .onDisappear { controls.saveReading?() }
        .onChange(of: controls.dismissNote) { _, _ in commentsOpen = false }
        .onChange(of: controls.marker) { _, marker in
            if marker != nil && !trashed {
                composing = false
                commentsOpen = true
            }
        }
        .onChange(of: commentsOpen) { _, open in
            if open {
                if controls.marker == nil && !discussions.body("").isEmpty { composing = true }
                if discussions.body("").isEmpty { discussions.passage = try? controls.passage(session) }
                controls.noteAnchor = discussions.passage?.anchor
            } else {
                composing = false
                controls.marker = nil
                controls.noteHeight = 0
                controls.noteAnchor = nil
            }
        }
        .onChange(of: editing) { _, active in
            if !active {
                insertion = nil
                tableOpen = false
                importing = false
                choosingPhoto = false
            }
        }
        .onChange(of: command) { _, action in
            if let action {
                command = nil
                perform(action)
            }
        }
        .overlay(alignment: .topTrailing) {
            if tableOpen && editing {
                Color.clear.contentShape(Rectangle()).onTapGesture { tableOpen = false }
                EditorTable(close: { tableOpen = false }) { rows, columns in
                    let header = "| " + (1...columns).map { "Column \($0)" }.joined(separator: " | ") + " |"
                    let divider = "|" + String(repeating: " --- |", count: columns)
                    let row = "|" + String(repeating: "     |", count: columns)
                    controls.insert(
                        "\n" + ([header, divider] + Array(repeating: row, count: rows - 1)).joined(separator: "\n")
                            + "\n")
                    tableOpen = false
                }.padding(.top, 52).padding(.trailing, 50)
            }
        }
        .quickLookPreview(Binding(get: { controls.preview }, set: { controls.preview = $0 }))
        .fileImporter(isPresented: $importing, allowedContentTypes: [.image, .movie]) { result in
            attach {
                let url = try result.get()
                return try await Task.detached {
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                    guard size <= 20_000_000 else { throw APIError(status: 0, message: "Choose a file under 20 MB.") }
                    return (try Data(contentsOf: url), url.lastPathComponent)
                }.value
            }
        }
        .photosPicker(
            isPresented: $choosingPhoto, selection: $photo, matching: .any(of: [.images, .videos]),
            preferredItemEncoding: .compatible
        )
        .onChange(of: photo) { _, value in
            guard let value else { return }
            photo = nil
            attach {
                guard let data = try await value.loadTransferable(type: Data.self) else {
                    throw CocoaError(.fileReadUnknown)
                }
                return (data, "Attachment")
            }
        }
        .alert(
            "Editing",
            isPresented: Binding(get: { controls.problem != nil }, set: { if !$0 { controls.problem = nil } })
        ) {
            Button("OK") {}
        } message: {
            Text(controls.problem ?? "")
        }
    }

    private var toolbar: some View {
        HStack(spacing: 0) {
            Button {
                appearanceOpen.toggle()
            } label: {
                Text("aA").editorToolbarTile(active: appearanceOpen)
            }.accessibilityLabel("Fonts and appearance")
            HStack(spacing: 0) {
                Button {
                    size -= 1
                } label: {
                    Glyph("Minus", 14).frame(width: 24, height: 32)
                }
                .disabled(size <= 10).accessibilityLabel("Decrease text size")
                Text("\(size)").monospacedDigit().frame(width: 22)
                Button {
                    size += 1
                } label: {
                    Glyph("Plus", 14).frame(width: 24, height: 32)
                }
                .disabled(size >= 28).accessibilityLabel("Increase text size")
            }.frame(width: 72).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(LD.line)).padding(
                .leading, 4)
            if format == "ink" {
                Button {
                    playing.toggle()
                } label: {
                    HStack(spacing: 7) {
                        Glyph("Play", 16)
                        Text(playing ? "Hide preview" : "Play story").font(LD.font(14, .medium))
                    }
                    .padding(.horizontal, 10).frame(height: 32).foregroundStyle(LD.accent)
                    .background(playing ? LD.soft : LD.surface, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(playing ? LD.accent : LD.line))
                }
                .accessibilityAddTraits(playing ? .isSelected : [])
                .padding(.horizontal, 4)
            }
            if editing {
                GeometryReader { space in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 0) { editingTools(compact: space.size.width < 244) }
                            .frame(minWidth: space.size.width, minHeight: 48, alignment: .trailing)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
            } else {
                Spacer(minLength: 2)
            }
            if session.editable {
                Button {
                    controls.setEditing(!editing)
                } label: {
                    Glyph(editing ? "Check" : "PencilSimple", 18)
                        .editorToolbarTile(active: editing)
                        .frame(width: 44, height: 44, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(editing ? "Done editing" : "Edit")
                .accessibilityHint(editing ? "Return to reading" : "Show editing tools")
            } else {
                tool("ChatCircle", "Add comment") { startComment() }
            }
        }
        .padding(.horizontal, 8).frame(height: 48).font(LD.font(14)).foregroundStyle(LD.secondary)
        .buttonStyle(.plain).background(LD.surface)
    }

    @ViewBuilder private func editingTools(compact: Bool) -> some View {
        if format == "fountain" {
            Menu {
                Button("Scene heading") { controls.wrap(".", "", line: true) }
                Button("Action") { controls.wrap("!", "", line: true) }
                Button("Character") { controls.wrap("@", "", line: true) }
                Button("Parenthetical") { controls.wrap("(", ")", line: true) }
                Button("Transition") { controls.wrap("> ", "", line: true) }
                Button("Centered") { controls.wrap("> ", " <", line: true) }
                Button("Lyrics") { controls.wrap("~", "", line: true) }
            } label: {
                HStack(spacing: 4) {
                    Text("Element")
                    if !compact { Glyph("CaretDown", 14) }
                }
                .frame(width: compact ? 66 : 86, height: 32)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(LD.line))
            }.padding(.trailing, 4)
        }
        if format == "md" || format == "fountain" {
            tool("TextB", "Bold") { controls.wrap("**", "**") }
            tool("TextItalic", "Italic") { controls.wrap("*", "*") }
            if format == "fountain" {
                tool("TextUnderline", "Underline") { controls.wrap("_", "_") }
            } else {
                tool("LinkSimple", "Insert link") { beginLink() }
                Menu {
                    Button("Photo or video") { capture { choosingPhoto = true } }
                    Button("Choose file") { capture { importing = true } }
                } label: {
                    Glyph("Image", 18).frame(width: 30, height: 32)
                }
                .accessibilityLabel("Insert local image or video").disabled(uploading)
                tool("Table", "Insert table") { tableOpen = true }
            }
        }
        tool("ChatCircle", "Add comment") { startComment() }
        Button {
            optionsOpen.toggle()
        } label: {
            Glyph("DotsThree", 22).frame(width: 30, height: 32)
        }
        .accessibilityLabel("Document options").padding(.leading, 4)
    }

    private func tool(_ icon: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Glyph(icon, 18).frame(width: 30, height: 32).contentShape(Rectangle()) }
            .accessibilityLabel(label)
    }

    private func perform(_ action: String) {
        guard editing || action == "MagnifyingGlass" else { return }
        switch action {
        case "TextH": controls.wrap("## ", "", line: true)
        case "ListBullets": controls.wrap("- ", "", line: true)
        case "ListChecks":
            if let view = controls.view,
                let edit = EditorCommand.tasks(
                    view.selectedRange, in: view.textStorage.mutableString, map: controls.projection)
            {
                view.becomeFirstResponder()
                controls.submit?(edit)
            }
        case "Quotes": controls.wrap("> ", "", line: true)
        case "Code": controls.wrap("`", "`")
        case "GitBranch": controls.insert("\n* [A choice]\n")
        case "ArrowBendUpRight": controls.insert("\n-> END\n")
        case "MagnifyingGlass": controls.view?.findInteraction?.presentFindNavigator(showingReplace: editing)
        case "Image": capture { importing = true }
        case "Table": tableOpen = true
        default: break
        }
    }

    private func startComment() {
        if discussions.body("").isEmpty {
            do { discussions.passage = try controls.passage(session) } catch {
                controls.problem = error.localizedDescription
                return
            }
        }
        controls.marker = nil
        composing = true
        commentsOpen = true
    }

    private func beginLink() {
        guard editing, let view = controls.view else { return }
        do {
            let anchor = try EditorAnchor(session: session, range: controls.projection.source(view.selectedRange))
            showLink(anchor, view.textStorage.mutableString.substring(with: view.selectedRange))
        } catch { controls.problem = error.localizedDescription }
    }

    private func capture(_ open: () -> Void) {
        guard editing, let view = controls.view else { return }
        do {
            let anchor = try session.position(NSMaxRange(controls.projection.source(view.selectedRange)))
            insertion = (anchor, controls.generation)
            open()
        } catch { controls.problem = error.localizedDescription }
    }

    private func attach(_ read: @escaping () async throws -> (Data, String)) {
        guard editing, let insertion, !uploading else { return }
        uploading = true
        Task {
            defer { uploading = false }
            do {
                let (data, filename) = try await read()
                let cache = EditorCache(directory: directory)
                guard editing, controls.generation == insertion.generation, let document = session.document,
                    document.id == id, session.resolve(insertion.anchor) != nil
                else { throw SyncFailure("Reopen the document before adding an attachment.") }
                let reference = try await cache.upload(api: api, document: document, data: data, filename: filename)
                let alt = filename.components(separatedBy: CharacterSet(charactersIn: "\\[]<>\r\n")).joined()
                guard editing, controls.generation == insertion.generation,
                    let offset = session.resolve(insertion.anchor), let submit = controls.submit
                else {
                    throw APIError(
                        status: 0, message: "The insertion point changed. The attachment is at \(reference).")
                }
                let inCell = try controls.isTableCell(controls.projection.visible(offset))
                let label = inCell ? alt.replacingOccurrences(of: "|", with: "\\|") : alt
                let image = "![\(label)](\(reference))"
                let markdown = inCell ? image : "\n" + image + "\n"
                let change = TextEdit(range: NSRange(location: offset, length: 0), text: markdown)
                let caret = controls.projection.visible(offset) + markdown.utf16.count
                submit(EditorCommand(changes: [change], selection: NSRange(location: caret, length: 0)))
            } catch { controls.problem = error.localizedDescription }
        }
    }
}

private extension View {
    func editorToolbarTile(active: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        return frame(width: 32, height: 32)
            .foregroundStyle(LD.secondary)
            .background(active ? LD.soft : LD.surface, in: shape)
            .overlay(shape.strokeBorder(LD.line))
    }
}

private struct TableBarHost: UIViewRepresentable {
    let bar: TableActionBar
    func makeUIView(context: Context) -> TableActionBar { bar }
    func updateUIView(_ view: TableActionBar, context: Context) {}
}

@MainActor @Observable
final class EditorControls {
    private(set) var editing: Bool
    @ObservationIgnored private(set) var generation = 0

    init(editing: Bool = false) { self.editing = editing }

    func setEditing(_ enabled: Bool) {
        guard enabled != editing else { return }
        let coordinator = view?.delegate as? EditorSurface.Coordinator
        guard !enabled || coordinator?.session.editable == true else { return }
        // Commit marked text, including an active table cell, before ending a writing session.
        if !enabled { view?.endEditing(true) }
        editing = enabled
        generation += 1
        coordinator?.updateEditing()
    }

    var tableBar: TableActionBar?
    @ObservationIgnored var saveReading: (() -> Void)?
    @ObservationIgnored var submit: ((EditorCommand) -> Void)?
    @ObservationIgnored private(set) var editingTableAt: Int?
    func submitTable(_ command: EditorCommand, at start: Int) {
        guard editing else { return }
        editingTableAt = start
        defer { editingTableAt = nil }
        submit?(command)
    }

    @ObservationIgnored weak var view: UITextView?
    @ObservationIgnored var projection = EditorProjection()
    @ObservationIgnored var inkBlocks: [NSRange] = []
    var chapter: EditorReading.Target?
    var marker: EditorAnchor.Position.ID?
    var dismissNote = 0
    var noteAnchor: EditorAnchor?
    var noteHeight: CGFloat = 0
    var noteTop: CGFloat = 0
    var suggestions: [String] = []
    var link: EditorLinkTarget?
    var preview: URL?
    var problem: String?

    func completion(ink: Bool) -> EditorFountain.Completion? {
        guard let view else { return nil }
        let source = view.textStorage.mutableString
        let offset = view.selectedRange.location
        if ink && inkBlocks.contains(where: { NSLocationInRange(max(0, offset - 1), $0) }) { return nil }
        return ink ? EditorInk.completion(in: source, at: offset) : EditorFountain.completion(in: source, at: offset)
    }

    func complete(_ name: String, ink: Bool) {
        guard editing, let view, view.isEditable, view.markedTextRange == nil, view.selectedRange.length == 0,
            let cue = completion(ink: ink),
            name.lowercased().hasPrefix(cue.typed.lowercased()),
            projection.source(cue.range).length == cue.range.length
        else { return }
        view.selectedRange = cue.range
        view.insertText(cue.replacement(name))
    }

    // Resolve the asynchronous picker destination against the current
    // projection before choosing inline or standalone attachment syntax.
    func isTableCell(_ offset: Int) throws -> Bool {
        guard let view else { throw SyncFailure("Reopen the document before inserting the attachment.") }
        let source = view.textStorage.mutableString
        guard
            let mark = try EditorMark.parse(view.textStorage.string).first(where: {
                $0.kind == .table && offset >= $0.range.location && offset <= NSMaxRange($0.range)
            })
        else { return false }
        if let grid = EditorGrid(source, range: mark.range),
            grid.rows.joined().contains(where: { offset >= $0.offset && offset <= $0.offset + $0.length })
        {
            return true
        }
        if offset == NSMaxRange(mark.range) { return false }
        throw SyncFailure("The insertion point changed. Select a table cell and try again.")
    }

    func insertLink(
        _ suggested: String, _ destination: String, anchor: EditorAnchor, linkLabel: String, session: SyncSession
    ) {
        guard editing, session.editable, let range = anchor.resolve(session), let view, view.isEditable else { return }
        let visible = projection.visible(range)
        guard NSMaxRange(visible) <= view.textStorage.length,
            view.textStorage.mutableString.substring(with: visible).utf8.elementsEqual(linkLabel.utf8)
        else {
            problem = "The selected text changed. Select the link text again."
            return
        }
        let inCell: Bool
        do { inCell = try isTableCell(visible.location) } catch {
            problem = error.localizedDescription
            return
        }
        let url = destination.replacingOccurrences(of: "<", with: "%3C").replacingOccurrences(of: ">", with: "%3E")
            .replacingOccurrences(of: "|", with: inCell ? "%7C" : "|")
        let suffix = "](<\(url)>)"
        if linkLabel.isEmpty {
            let label = suggested.replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "[", with: "\\[")
                .replacingOccurrences(of: "]", with: "\\]")
            view.selectedRange = visible
            if inCell {
                let link = "[" + label.replacingOccurrences(of: "|", with: "\\|") + suffix
                submit?(
                    EditorCommand(
                        changes: [TextEdit(range: range, text: link)],
                        selection: NSRange(location: visible.location + link.utf16.count, length: 0)))
            } else {
                insert("[" + label + suffix)
            }
        } else {
            submit?(.link(visible, in: view.textStorage.mutableString, suffix: suffix, map: projection))
        }
    }

    func passage(_ session: SyncSession) throws -> EditorPassage? {
        guard let view else { return nil }
        let text = view.textStorage.string as NSString
        var range = view.selectedRange
        if range.length == 0 { range = text.lineRange(for: range) }
        if range.length > 0, text.character(at: NSMaxRange(range) - 1) == 10 { range.length -= 1 }
        let source = projection.source(range)
        let anchor = try EditorAnchor(session: session, range: source)
        return EditorPassage(quote: String(text.substring(with: range).prefix(500)), anchor: anchor)
    }

    func wrap(_ before: String, _ after: String, line: Bool = false) {
        guard editing, let view, view.isEditable, view.markedTextRange == nil else { return }
        let text = view.textStorage.string as NSString
        var range = view.selectedRange
        if line {
            range = text.lineRange(for: range)
            if range.length > 0, text.character(at: NSMaxRange(range) - 1) == 10 { range.length -= 1 }
        }
        view.becomeFirstResponder()
        submit?(.wrap(range, in: text, map: projection, before: before, after: after))
    }

    func insert(_ text: String) {
        guard editing, let view, view.isEditable, view.markedTextRange == nil else { return }
        view.becomeFirstResponder()
        view.insertText(text)
    }
}
