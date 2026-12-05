import SwiftUI

extension Entry {
    var suffix: String { folder ? "" : documentSuffix(path) }

    var isolatedFilename: String {
        let stem = folder ? filename : (filename as NSString).deletingPathExtension
        return "\u{2068}\(stem)\u{2069}\(suffix)"
    }
}

extension FileDeletion {
    var result: String {
        let count = removed.lazy.compactMap(\.id).count
        let documents = entry.folder && count > 0 ? " with \(count) " + (count == 1 ? "document" : "documents") : ""
        return "Moved to Recently deleted" + documents + "."
    }
}

extension Shelf {
    @discardableResult
    func delete(_ entry: Entry, stillCurrent: () -> Bool) async throws -> FileDeletion {
        let removed = entries.filter { item in
            if entry.folder { return item.path == entry.path || item.path.hasPrefix(entry.path + "/") }
            return item.id == entry.id
        }
        let id = try await files.enqueue(
            kind: entry.folder ? "delete-folder" : "delete-file", entry: entry,
            path: entry.path, entries: entries).id
        let deletion = FileDeletion(id: id, entry: entry, removed: removed)
        if stillCurrent(), deletion.contains(selection.last) { openDeletion = deletion }
        refresh()
        return deletion
    }

    @discardableResult
    func undoDeletion(_ deletion: FileDeletion) async throws -> Bool {
        let restore = try await files.enqueue(
            kind: "restore", entry: nil, path: deletion.entry.path, entries: entries,
            trashID: deletion.id, undoEntries: deletion.removed)
        if !restore.queued && openDeletion?.id == deletion.id { openDeletion = nil }
        refresh()
        return restore.queued
    }

    func move(_ entry: Entry, to path: String) async throws {
        guard path != entry.path else { return }
        try await files.enqueue(
            kind: entry.folder ? "move-folder" : "move-file", entry: entry, path: path, entries: entries)
        feedback.forgetShortcut()
        refresh()
    }

    func duplicate(_ entry: Entry) async throws -> String {
        guard let id = entry.id, try await !SyncSession.pendingIDs(directory: space.directory).contains(id) else {
            throw SyncFailure("Sync the original before duplicating it.")
        }
        struct Copy: Decodable { let id: String }
        let stem = (entry.path as NSString).deletingPathExtension
            .replacingOccurrences(of: #" copy(?: \d+)?$"#, with: "", options: .regularExpression)
        let taken = Set(entries.map(\.path))
        var index = 1
        var retries = 0
        while true {
            let path = stem + " copy" + (index == 1 ? "" : " \(index)") + entry.suffix
            index += 1
            if taken.contains(path) { continue }
            do {
                let data = try await space.api.data(
                    "/api/docs/\(id)/duplicate", method: "POST",
                    body: JSONEncoder().encode(["path": path]))
                let copy = try JSONDecoder().decode(Copy.self, from: data)
                refresh()
                feedback.forgetShortcut()
                return copy.id
            } catch let error as APIError where error.status == 409 && retries < 3 { retries += 1 }
        }
    }
}

@Observable final class FileDraft: Identifiable {
    let id = UUID()
    let parent: String
    let folder: Bool
    let original: Entry?
    var creating: Bool { original == nil }
    var value: String
    var error: String?
    var saving = false

    init(parent: String, folder: Bool, original: Entry? = nil) {
        self.parent = parent
        self.folder = folder
        self.original = original
        value = original?.filename ?? ""
    }

    var trimmed: String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
    var name: String {
        if folder || hasDocumentExtension(trimmed) {
            return trimmed
        }
        return trimmed + (original?.suffix ?? UserDefaults.standard.string(forKey: "newDocumentSuffix") ?? ".md")
    }
    var path: String { parent.isEmpty ? name : parent + "/" + name }

    func revealParent(in expanded: inout Set<String>) {
        var path = parent
        while !path.isEmpty {
            expanded.insert(path)
            path = parentFolder(path)
        }
    }

    // Keep the draft attached to the original item, even when a refresh
    // places another file at its old name.
    func anchor(_ entry: Entry) -> Bool {
        guard let original else { return entry.folder && entry.path == parent }
        guard entry.path == original.path, entry.folder == original.folder else { return false }
        return entry.folder ? entry.identity == original.identity : entry.id == original.id
    }

    func validation(_ entries: [Entry]) -> String? {
        if let original, !entries.contains(where: anchor) {
            return "\(original.path) changed or moved. Copy your new name before cancelling."
        }
        if trimmed.isEmpty { return "Enter a name." }
        if trimmed.contains("/") || trimmed.contains("\\") {
            return "A name can’t include / or \\. To change folders, use Move to."
        }
        if trimmed.hasPrefix(".") { return "A name can’t start with a dot. Locdoc hides those files." }
        if trimmed.rangeOfCharacter(from: .controlCharacters) != nil { return "Remove the control characters." }
        if name.utf8.count > 255 { return "That name is too long." }
        if path != original?.path && entries.contains(where: { $0.path == path }) {
            return "\(name) already exists here."
        }
        return nil
    }
}

struct InlineFileName: View {
    @Bindable var draft: FileDraft
    let shelf: Shelf
    let current: () -> Bool
    let finish: (String?) -> Void
    @FocusState private var focused: Bool

    var body: some View {
        let issue = draft.error ?? (draft.trimmed.isEmpty ? nil : draft.validation(shelf.entries))
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Glyph(draft.folder ? "Folder" : "FileText", 16).foregroundStyle(LD.muted)
                TextField(
                    draft.folder ? "Folder name" : "Document name",
                    text: Binding(
                        get: { draft.value },
                        set: {
                            if !draft.saving {
                                draft.value = $0
                                draft.error = nil
                            }
                        }
                    )
                )
                .font(LD.font(16)).textFieldStyle(.plain).focused($focused).submitLabel(.done)
                .autocorrectionDisabled().textInputAutocapitalization(.never).onSubmit(save)
                .padding(.horizontal, 8).frame(height: 36).background(LD.surface, in: RoundedRectangle(cornerRadius: 5))
                .overlay {
                    RoundedRectangle(cornerRadius: 5).strokeBorder(issue == nil ? LD.accent : Color.red, lineWidth: 2)
                }
                .onKeyPress(.escape) {
                    if !draft.saving { finish(nil) }
                    return .handled
                }
                .accessibilityAction(.escape) { if !draft.saving { finish(nil) } }
                Button {
                    if !draft.saving { finish(nil) }
                } label: {
                    Glyph("X", 16).frame(width: 32, height: 36).contentShape(Rectangle())
                }.disabled(draft.saving).accessibilityLabel("Cancel naming")
            }
            if let issue {
                Text(issue).foregroundStyle(.red)
            } else if draft.saving {
                Text(draft.creating ? "Creating…" : "Renaming…")
            } else if !draft.trimmed.isEmpty && draft.name != draft.trimmed {
                Text("Saved as \(draft.name)")
            }
        }
        .font(LD.font(12)).padding(.vertical, 4).padding(.trailing, 4)
        .onAppear { focused = true }
        .onChange(of: focused) { _, active in
            guard !active, current(), !draft.saving else { return }
            if draft.trimmed.isEmpty {
                finish(nil)
            } else if draft.error == nil && draft.validation(shelf.entries) == nil {
                save()
            }
        }
    }

    private func save() {
        guard current(), !draft.saving else { return }
        if let error = draft.validation(shelf.entries) {
            draft.error = error
            focused = true
            return
        }
        let target = draft.path
        let previous = shelf.selection
        draft.saving = true
        Task {
            defer { draft.saving = false }
            do {
                var open: String?
                if let original = draft.original {
                    try await shelf.move(original, to: target)
                } else if draft.folder {
                    try await shelf.files.enqueue(
                        kind: "create-folder", entry: nil, path: target, entries: shelf.entries)
                } else {
                    open = try await SyncSession.create(path: target, directory: shelf.space.directory).id
                    UserDefaults.standard.set(
                        "." + (target as NSString).pathExtension.lowercased(), forKey: "newDocumentSuffix")
                }
                if draft.creating { shelf.feedback.forgetShortcut() }
                shelf.refresh()
                finish(shelf.selection == previous ? open : nil)
            } catch {
                draft.error = error.localizedDescription
                focused = true
            }
        }
    }
}

struct FileMenu: View {
    enum Action {
        case create(Bool)
        case rename, duplicate, share
        case move(String)
        case copy(Bool)
        case delete
    }
    let entry: Entry
    let entries: [Entry]
    let byDate: Bool
    let anchor: CGRect
    let size: CGSize
    let close: () -> Void
    let action: (Action) -> Void
    @State private var moving = false
    @State private var height: CGFloat = 0

    var body: some View {
        let width = min(220, size.width - 16)
        let panel = min(420, size.height - 16, height + 10)
        let x = max(8, min(size.width - width - 8, anchor.maxX - width))
        let below = anchor.maxY + 4
        let y = below + panel <= size.height - 8 ? below : max(8, anchor.minY - panel - 4)
        ZStack(alignment: .topLeading) {
            Color.clear.contentShape(Rectangle()).ignoresSafeArea().onTapGesture(perform: close)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if moving { destinations } else { commands }
                }
                .background(
                    GeometryReader { proxy in
                        Color.clear.onChange(of: proxy.size.height, initial: true) { _, value in height = value }
                    })
            }
            .scrollBounceBehavior(.basedOnSize).padding(5).frame(width: width, height: panel)
            .background(LD.surface, in: RoundedRectangle(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(LD.line) }
            .shadow(color: .black.opacity(0.14), radius: 16, y: 6)
            .offset(x: x, y: y)
        }
        .font(LD.font(15)).foregroundStyle(LD.text).buttonStyle(.plain).accessibilityAction(.escape, close)
    }

    private func row(
        _ icon: String, _ label: String, indent: Int = 0, detail: String? = nil, next: Bool = false,
        run: @escaping () -> Void
    ) -> some View {
        Button(action: run) {
            HStack(spacing: 10) {
                Glyph(icon, 16).foregroundStyle(LD.muted)
                Text(label).lineLimit(1)
                Spacer(minLength: 0)
                if let detail { Text(detail).font(LD.font(12)).foregroundStyle(LD.muted) }
                if next { Glyph("CaretRight", 14) }
            }.padding(.leading, CGFloat(indent) * 12).padding(.horizontal, 10).frame(height: 44).contentShape(
                Rectangle())
        }
    }

    private var line: some View { LD.line.frame(height: 1).padding(.vertical, 4) }

    @ViewBuilder private var commands: some View {
        if byDate {
            row("PencilSimple", "Rename…") { action(.rename) }
            row("CopySimple", "Duplicate") { action(.duplicate) }
        } else {
            row("FilePlus", "New document…") { action(.create(false)) }
            row("FolderPlus", "New folder…") { action(.create(true)) }
            line
            if entry.folder {
                row("ShareNetwork", "Share folder…") { action(.share) }
            } else {
                row("CopySimple", "Duplicate") { action(.duplicate) }
            }
            row("ArrowElbowDownRight", "Move to…", next: true) { moving = true }
        }
        line
        row("Copy", "Copy path") { action(.copy(false)) }
        row("Path", "Copy relative path") { action(.copy(true)) }
        line
        if !byDate { row("PencilSimple", "Rename…") { action(.rename) } }
        row("Trash", "Delete") { action(.delete) }
    }

    @ViewBuilder private var destinations: some View {
        let folders = entries.filter { $0.folder && $0.path != entry.path && !$0.path.hasPrefix(entry.path + "/") }
            .map(\.path).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        row("CaretLeft", "Move \(entry.filename) to") { moving = false }
        line
        ForEach([""] + folders, id: \.self) { path in
            let current = path == entry.parent
            row(
                path.isEmpty ? "Files" : "Folder", path.isEmpty ? "Documents" : (path as NSString).lastPathComponent,
                indent: path.split(separator: "/").count, detail: current ? "Current" : nil
            ) { action(.move(path)) }
            .disabled(current).opacity(current ? 0.5 : 1)
        }
    }
}

extension Workspace {
    func pickerLabel(documentPath: String?) -> String {
        if owner { return api.origin.host ?? "Documents" }
        return folder ?? documentPath ?? "Shared document"
    }

    static func pickerLabels(_ spaces: [Workspace], paths: [UUID: String]) -> [UUID: String] {
        let names = spaces.map { $0.pickerLabel(documentPath: paths[$0.id]) }
        let counts = Dictionary(grouping: names, by: { $0 }).mapValues(\.count)
        return Dictionary(
            uniqueKeysWithValues: zip(spaces, names).map { space, name in
                let host = space.api.origin.host ?? "Locdoc"
                let label =
                    counts[name] == 1 ? name : name + " · " + host + " · " + String(space.id.uuidString.prefix(6))
                return (space.id, label)
            })
    }
}

struct WorkspacePanel: View {
    let space: Workspace
    let appearance: (() -> Void)?
    let close: () -> Void
    let connect: () -> Void
    let trash: () -> Void
    let signOut: () -> Void
    @Environment(Library.self) private var library
    @State private var name: String?
    @State private var labels = [UUID: String]()
    @State private var busy = false
    @State private var problem: String?

    var body: some View {
        LDDialog(title: "Your workspace", close: { if !busy { close() } }) {
            Text("Your display name").font(LD.font(14, .semibold)).padding(.bottom, 7)
            HStack(spacing: 8) {
                TextField("Your name", text: Binding(get: { name ?? space.name }, set: { if !busy { name = $0 } }))
                    .textFieldStyle(.plain).padding(.horizontal, 10).frame(height: 40)
                    .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(LD.line) }
                    .submitLabel(.done).onSubmit(save)
                Button(busy ? "Saving…" : "Save", action: save)
                    .padding(.horizontal, 14).frame(height: 40).background(
                        LD.subtle, in: RoundedRectangle(cornerRadius: 6)
                    )
                    .disabled(busy || name == nil || name == space.name)
            }
            Text("Shown beside your cursor and comments.").font(LD.font(13)).foregroundStyle(LD.muted).padding(.top, 6)
            if space.owner, let root = space.root {
                HStack {
                    Glyph("Folder", 18)
                    VStack(alignment: .leading) {
                        Text("Documents folder").font(LD.font(14, .semibold))
                        Text(root).font(.custom("JetBrainsMono-Regular", size: 12)).textSelection(.enabled)
                    }
                }.padding(.vertical, 18)
            }
            if let appearance { option("TextAa", "Fonts and appearance", appearance) }
            if space.owner { option("Trash", "Recently deleted", trash) }
            ForEach(library.spaces.filter { $0.id != space.id }) { other in
                option("Files", labels[other.id] ?? other.pickerLabel(documentPath: nil)) {
                    do { try library.select(other) } catch { problem = error.localizedDescription }
                }
            }
            option("Plus", "Open workspace or link", connect)
            option("LockSimple", "Sign out", signOut)
        }
        .problem($problem)
        .task(id: library.spaces.map(\.id)) {
            let spaces = library.spaces
            var paths = [UUID: String]()
            for other in spaces {
                guard !Task.isCancelled else { return }
                if let id = other.single, let listing = try? await Listing.read(from: other.directory) {
                    paths[other.id] = listing.entries.first { $0.id == id }?.path
                }
            }
            if !Task.isCancelled { labels = Workspace.pickerLabels(spaces, paths: paths) }
        }
    }

    private func option(_ icon: String, _ text: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            HStack(spacing: 10) {
                Glyph(icon, 18).foregroundStyle(LD.muted)
                Text(text)
                Spacer()
                Glyph("CaretRight", 14).foregroundStyle(LD.muted)
            }.frame(height: 44).contentShape(Rectangle())
        }
    }

    private func save() {
        guard !busy, let value = name?.trimmingCharacters(in: .whitespacesAndNewlines),
            (1...60).contains(value.count)
        else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                var updated = space
                updated.name = value
                if space.owner {
                    struct Profile: Decodable { let name: String }
                    let bytes = try await space.api.data(
                        "/api/profile", method: "PATCH", body: JSONEncoder().encode(["name": value]))
                    updated.name = try JSONDecoder().decode(Profile.self, from: bytes).name
                }
                guard library.spaces.first?.id == space.id else { return }
                try library.select(updated)
            } catch { problem = error.localizedDescription }
        }
    }
}

// The visible Undo always belongs to its message. The keyboard fallback
// survives dismissal only until another file change succeeds.
struct FileFeedback {
    private var messages = [FileNotice]()
    private var fallback: FileDeletion?
    private var restoring = Set<String>()
    private var sequence = 0
    private var latestDelete = 0
    private var shortcutCleared = 0

    var notice: FileNotice? { messages.first }
    var shortcut: FileDeletion? { notice?.undo ?? fallback }

    mutating func forgetShortcut() {
        fallback = nil
        shortcutCleared = sequence
    }

    mutating func clear() {
        forgetShortcut()
        latestDelete = sequence
        messages.removeAll()
    }

    mutating func beginDelete() -> Int {
        sequence += 1
        return sequence
    }

    mutating func deleted(_ deletion: FileDeletion, request: Int) {
        guard request > latestDelete else { return }
        latestDelete = request
        if request > shortcutCleared { fallback = deletion }
        // Keep errors readable even if an earlier operation finishes late.
        // Only the latest successful deletion offers Undo.
        messages.removeAll { !$0.failed }
        messages.append(FileNotice(name: deletion.entry.isolatedFilename, result: deletion.result, undo: deletion))
    }

    func isRestoring(_ deletion: FileDeletion?) -> Bool {
        guard let deletion else { return false }
        return restoring.contains(deletion.id)
    }

    mutating func beginRestore(_ deletion: FileDeletion) -> Bool {
        restoring.insert(deletion.id).inserted
    }

    mutating func endRestore(_ deletion: FileDeletion) {
        restoring.remove(deletion.id)
    }

    mutating func restored(_ deletion: FileDeletion, queued: Bool) {
        if fallback?.id == deletion.id { fallback = nil }
        messages.removeAll { $0.undo?.id == deletion.id }
        if messages.isEmpty {
            let result = queued ? "Restore queued." : "Restored."
            messages.append(FileNotice(name: deletion.entry.isolatedFilename, result: result))
        }
    }

    mutating func failed(_ failure: FileNotice, restoring deletion: FileDeletion? = nil) {
        messages.removeAll { !$0.failed && ($0.undo == nil || $0.undo?.id == deletion?.id) }
        messages.append(failure)
    }

    mutating func dismiss(_ id: UUID) {
        if notice?.id == id { messages.removeFirst() }
    }
}

struct FileNotice: Identifiable {
    let id = UUID()
    let name: String
    let result: String
    var undo: FileDeletion?
    var failed = false

    var message: String { "\(name). \(result)" }
}

struct FileToast: View {
    let notice: FileNotice
    let restoring: Bool
    let undo: () -> Void
    let dismiss: () -> Void
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var hovered = false
    @AccessibilityFocusState private var focused: Bool

    private var held: Bool { hovered || focused || restoring || voiceOver }

    var body: some View {
        HStack(spacing: 9) {
            Glyph(notice.failed ? "WarningCircle" : "CheckCircle", 18)
                .foregroundStyle(
                    notice.failed
                        ? Color(red: 242 / 255, green: 206 / 255, blue: 143 / 255)
                        : Color(red: 195 / 255, green: 222 / 255, blue: 239 / 255))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: notice.name).lineLimit(1).truncationMode(.middle)
                Text(verbatim: notice.result).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 6)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: notice.message))
            if notice.undo != nil {
                Button(action: undo) {
                    Text(restoring ? "Restoring…" : "Undo")
                        .font(LD.font(14, .medium)).padding(.horizontal, 10).frame(height: 28)
                        .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
                        .padding(.vertical, 8).contentShape(Rectangle())
                }.fixedSize().disabled(restoring)
            }
            Button(action: dismiss) {
                Glyph("X", 14).frame(width: 44, height: 44).contentShape(Rectangle())
            }.accessibilityLabel("Dismiss notification")
        }
        .font(LD.font(14)).foregroundStyle(.white).buttonStyle(.plain)
        .padding(.leading, 15).padding(.vertical, 2)
        .background(Color(red: 45 / 255, green: 65 / 255, blue: 83 / 255), in: RoundedRectangle(cornerRadius: 7))
        .shadow(color: .black.opacity(0.13), radius: 15, y: 7)
        .padding(.horizontal, 14)
        .onHover { hovered = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityFocused($focused)
        .accessibilityAction(.escape, dismiss)
        .onAppear {
            let announcement = notice.message + (notice.undo == nil ? "" : " Undo available.")
            UIAccessibility.post(notification: .announcement, argument: announcement)
        }
        .task(id: held) {
            guard !held else { return }
            do { try await Task.sleep(for: .seconds(notice.undo != nil ? 10 : notice.failed ? 6 : 4)) } catch { return }
            if !Task.isCancelled { dismiss() }
        }
    }
}

struct Trash: View {
    struct Item: Decodable, Identifiable { let id, path: String }
    struct Items: Decodable { let items: [Item] }
    let shelf: Shelf
    let close: () -> Void
    @State private var items: [Item] = []
    @State private var problem: String?
    @State private var busy = false

    var body: some View {
        LDDialog(title: "Recently deleted", close: close) {
            if items.isEmpty { Text("No recently deleted items.").foregroundStyle(LD.muted) }
            ForEach(items) { item in
                HStack {
                    Text(item.path)
                    Spacer()
                    Button("Restore") {
                        busy = true
                        Task {
                            defer { busy = false }
                            do {
                                try await shelf.files.enqueue(
                                    kind: "restore", entry: nil, path: item.path,
                                    entries: shelf.entries, trashID: item.id)
                                items.removeAll { $0.id == item.id }
                                shelf.refresh()
                            } catch { problem = error.localizedDescription }
                        }
                    }.disabled(busy).foregroundStyle(LD.accent)
                }.frame(minHeight: 44)
            }
        }
        .task {
            do {
                let result: Items = try await shelf.space.api.get("/api/trash")
                items = result.items
            } catch { problem = error.localizedDescription }
        }
        .problem($problem)
    }
}

struct PendingChanges: View {
    let shelf: Shelf
    let close: () -> Void
    @State private var problem: String?
    @State private var cancellation: Cancellation?

    private enum Cancellation {
        case file(String)
        case comment(UUID)
    }

    var body: some View {
        LDDialog(title: "Pending changes", close: close) {
            ForEach(shelf.fileChanges) { item in
                Text(item.title).font(LD.font(15, .semibold))
                if let error = item.error { Text(error).foregroundStyle(LD.muted) }
                if let path = item.deletedPath {
                    Button("Restore") {
                        run {
                            try await shelf.files.enqueue(
                                kind: "restore", entry: nil, path: path,
                                entries: shelf.entries, trashID: item.id)
                        }
                    }.frame(height: 40)
                }
                Button("Cancel change", role: .destructive) { cancellation = .file(item.id) }.frame(height: 40)
            }
            ForEach(shelf.comments) { item in
                Text(shelf.entries.first { $0.id == item.document }?.label ?? "Comment").font(LD.font(15, .semibold))
                if let fields = try? JSONSerialization.jsonObject(with: item.body) as? [String: Any],
                    let body = fields["body"] as? String
                {
                    Text(body).textSelection(.enabled)
                }
                Button("Cancel change", role: .destructive) { cancellation = .comment(item.id) }.frame(height: 40)
            }
            Button("Retry") { shelf.refresh() }.foregroundStyle(LD.accent).frame(height: 40)
        }
        .confirmationDialog(
            "Stop retrying this change? If it already reached the server, it will stay there.",
            isPresented: Binding(get: { cancellation != nil }, set: { if !$0 { cancellation = nil } }),
            titleVisibility: .visible, presenting: cancellation
        ) { action in
            Button("Cancel change", role: .destructive) {
                run {
                    switch action {
                    case .file(let id): try await shelf.files.cancel(id: id)
                    case .comment(let id): try await CommentJournal.shared.cancel(id, in: shelf.space.directory)
                    }
                }
            }
        }
        .problem($problem)
    }

    private func run(_ operation: @escaping () async throws -> Void) {
        Task {
            do {
                try await operation()
                shelf.refresh()
            } catch { problem = error.localizedDescription }
        }
    }
}
