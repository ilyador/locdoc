import SwiftUI

struct FileRow: Identifiable {
    let entry: Entry
    let depth: Int
    var id: String { entry.id ?? "/" + entry.path }

    static func rows(_ entries: [Entry], byDate: Bool, search: String, expanded: Set<String>) -> [FileRow] {
        if byDate || !search.isEmpty {
            return entries.filter {
                !$0.folder
                    && (search.isEmpty || $0.path.localizedCaseInsensitiveContains(search)
                        || $0.label.localizedCaseInsensitiveContains(search))
            }.sorted(by: Entry.byDate).map { FileRow(entry: $0, depth: 0) }
        }
        // A local draft can outlive its parent on disk. Keep disconnected
        // branches reachable at the root, including during folder search.
        let folders = Set(entries.lazy.filter(\.folder).map(\.path))
        let children = Dictionary(grouping: entries) { entry in
            let parent = entry.parent
            return folders.contains(parent) ? parent : ""
        }
        var newest = [String: Int64]()
        for file in entries where !file.folder {
            var parent = file.parent
            let time = file.modified ?? 0
            while !parent.isEmpty && (newest[parent] ?? -1) < time {
                newest[parent] = time
                parent = parentFolder(parent)
            }
        }
        func append(_ parent: String, depth: Int, to rows: inout [FileRow]) {
            let sorted = (children[parent] ?? []).sorted { a, b in
                if a.folder != b.folder { return a.folder }
                if a.folder && (newest[a.path] == nil) != (newest[b.path] == nil) { return newest[a.path] != nil }
                let x = newest[a.path] ?? a.modified ?? 0
                let y = newest[b.path] ?? b.modified ?? 0
                return x == y ? a.label.localizedStandardCompare(b.label) == .orderedAscending : x > y
            }
            for item in sorted {
                rows.append(FileRow(entry: item, depth: depth))
                if item.folder && expanded.contains(item.path) { append(item.path, depth: depth + 1, to: &rows) }
            }
        }
        var result = [FileRow]()
        append("", depth: 0, to: &result)
        return result
    }
}

private enum SidebarSpacing {
    static let edge: CGFloat = 14
    static let rowInset: CGFloat = 8
    static let disclosure: CGFloat = 16

    static func indent(_ depth: Int) -> CGFloat {
        // Keep room for a filename even several folders down.
        CGFloat(min(depth, 7)) * 12
    }
}

private struct BrandRow: View {
    let home: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button(action: home) {
                BrandWordmark()
            }.accessibilityLabel("Locdoc home")
            Spacer()
            Button(action: close) {
                Glyph("SidebarSimple", 18).foregroundStyle(LD.secondary).frame(width: 36, height: 36).contentShape(
                    Rectangle())
            }.accessibilityLabel("Close sidebar")
        }
        .padding(.leading, 16).padding(.trailing, SidebarSpacing.edge).frame(height: 68)
    }
}

private struct Profile: View {
    let name: String
    let owner: Bool
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 9) {
                let green = Color(red: 57 / 255, green: 121 / 255, blue: 94 / 255)
                Text(String((name.isEmpty ? "Guest" : name).prefix(1)).uppercased())
                    .font(LD.font(14, .semibold)).foregroundStyle(green)
                    .frame(width: 29, height: 29).background(green.opacity(0.13), in: Circle()).background(
                        LD.surface, in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    if !name.isEmpty { Text(name).font(LD.font(14, .semibold)).lineLimit(1).frame(height: 21) }
                    Text(owner ? "Workspace owner" : "Guest collaborator").font(LD.font(13)).foregroundStyle(LD.muted)
                        .frame(height: 19.5)
                }
                Spacer()
                Glyph("DotsThree", 22).foregroundStyle(LD.muted)
            }
            .padding(.horizontal, 16).padding(.vertical, 10).contentShape(Rectangle())
        }.overlay(alignment: .top) { LD.line.frame(height: 1) }
    }
}

struct WelcomeSidebar: View {
    let close: () -> Void
    let login: () -> Void
    var body: some View {
        BrandRow(home: close, close: close)
        Spacer()
        Profile(name: "", owner: false, open: login)
    }
}

private struct MenuAnchor: PreferenceKey {
    static var defaultValue: Anchor<CGRect>?
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

// A download changes the offline count repeatedly. Resort only when the
// listing or its filters change, and defer all hidden drawer work until open.
struct TreeInput: Equatable {
    let entries: [Entry]
    let byDate: Bool
    let needle: String
    let expanded: Set<String>
    let collapsedMatches: Set<String>

    func rows() -> [FileRow] {
        if byDate || needle.isEmpty {
            return FileRow.rows(entries, byDate: byDate, search: needle, expanded: expanded)
        }
        var matches = Set<String>()
        for entry in entries
        where entry.path.localizedCaseInsensitiveContains(needle)
            || entry.label.localizedCaseInsensitiveContains(needle)
        {
            var path = entry.path
            while !path.isEmpty && matches.insert(path).inserted { path = parentFolder(path) }
        }
        return FileRow.rows(entries, byDate: false, search: "", expanded: matches.subtracting(collapsedMatches))
            .filter { matches.contains($0.entry.path) }
    }
}

struct Browser: View {
    @Environment(Library.self) private var library
    @Environment(\.scenePhase) private var phase
    @State private var shelf: Shelf
    @State private var drawer: Bool
    @State private var appearanceOpen = false
    @State private var query = ""
    @State private var byDate: Bool
    @State private var expanded: Set<String>
    @State private var collapsedMatches = Set<String>()
    @State private var expandedFiles = Set<String>()
    @State private var visible = [FileRow]()
    @State private var cursor: Entry?
    @State private var draft: FileDraft?
    @State private var menu: Entry?
    private enum Panel: Hashable {
        case settings, connect, trash, pending
        case share(ShareTarget)
    }
    @State private var panel: Panel?
    @State private var details = false
    @State private var footerHeight: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var signingOut = false
    @State private var problem: String?
    @FocusState private var searching: Bool

    init(space: Workspace, drawerOpen: Bool = false, byDate: Bool? = nil) {
        self.init(shelf: Shelf(space), drawerOpen: drawerOpen, byDate: byDate)
    }

    init(shelf: Shelf, drawerOpen: Bool = false, byDate: Bool? = nil) {
        let space = shelf.space
        _drawer = State(initialValue: drawerOpen)
        _shelf = State(initialValue: shelf)
        _byDate = State(
            initialValue: byDate ?? (UserDefaults.standard.object(forKey: "byDate") as? Bool) ?? space.owner)
        _expanded = State(
            initialValue: Set(UserDefaults.standard.stringArray(forKey: "folders." + space.id.uuidString) ?? []))
    }

    private var space: Workspace { shelf.space }
    private var needle: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var selected: String? { shelf.selection.last }
    private var parent: String {
        guard let cursor,
            let current = shelf.entries.first(where: {
                cursor.folder
                    ? $0.folder && $0.identity == cursor.identity && $0.path == cursor.path : $0.id == cursor.id
            })
        else { return "" }
        return current.folder ? current.path : current.parent
    }

    var body: some View {
        Drawer(open: $drawer) {
            ZStack {
                LD.surface.ignoresSafeArea()
                if let id = selected {
                    DocumentScreen(
                        id: id, shelf: shelf, drawer: $drawer, appearanceOpen: $appearanceOpen,
                        restoring: shelf.feedback.isRestoring(shelf.openDeletion), restore: restore,
                        pending: { panel = .pending }
                    ).id(id)
                } else {
                    empty.background { DrawerEdge() }
                }
            }
        } sidebar: { active in
            BrandRow(home: close, close: close)
            if space.single == nil {
                search
                tabs
                if let folder = space.folder {
                    Text(folder).font(LD.font(12)).foregroundStyle(LD.muted).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 24).padding(
                            .bottom, 8)
                }
                tree(active: active)
            } else {
                sharedNote
            }
            // Keep the footer laid out offscreen so it slides with the drawer.
            if !searching && draft == nil {
                footer.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { footerHeight = $0 }
            }
        }
        .overlay(alignment: .bottom) {
            ZStack {
                if let notice = shelf.feedback.notice {
                    FileToast(
                        notice: notice, restoring: shelf.feedback.isRestoring(notice.undo),
                        undo: {
                            if shelf.feedback.notice?.id == notice.id, let deletion = notice.undo { restore(deletion) }
                        }
                    ) {
                        shelf.feedback.dismiss(notice.id)
                    }
                    .id(notice.id)
                    .transition(reduced ? .identity : PresentationMotion.panel)
                }
            }
            .padding(.bottom, drawer && !searching && draft == nil ? footerHeight + 8 : 45)
            .animation(reduced ? nil : .easeOut(duration: 0.18), value: shelf.feedback.notice?.id)
            .animation(PresentationMotion.animation(open: drawer, reduced: reduced), value: drawer)
        }
        .overlayPreferenceValue(MenuAnchor.self) { anchor in
            if let menu, let anchor {
                GeometryReader { proxy in
                    FileMenu(
                        entry: menu, entries: shelf.entries, byDate: byDate, anchor: proxy[anchor],
                        size: proxy.size, close: { self.menu = nil }, action: { act($0, on: menu) })
                }
            }
        }
        .modal(panel) { current in
            switch current {
            case .settings:
                WorkspacePanel(
                    space: space,
                    appearance: selected == nil
                        ? nil
                        : {
                            panel = nil
                            close()
                            appearanceOpen = true
                        }, close: { panel = nil }, connect: { panel = .connect },
                    trash: { panel = .trash },
                    signOut: {
                        panel = nil
                        signingOut = true
                    })
            case .connect:
                Connect { panel = nil }
            case .share(let target):
                Sharing(
                    api: space.api, target: target, name: space.name,
                    directory: space.directory, changed: shelf.refresh, close: { panel = nil })
            case .trash:
                Trash(shelf: shelf) { panel = nil }
            case .pending:
                PendingChanges(shelf: shelf) { panel = nil }
            }
        }
        .onChange(of: panel) { _, next in
            if next == .trash || next == .pending {
                // Both can independently restore or cancel the queued item.
                shelf.feedback.clear()
            }
        }
        .onChange(of: expanded) { _, paths in
            UserDefaults.standard.set(Array(paths), forKey: "folders." + space.id.uuidString)
        }
        .onChange(of: byDate) { _, value in UserDefaults.standard.set(value, forKey: "byDate") }
        .background {
            if space.single == nil && panel == nil {
                Group {
                    if drawer && !searching && draft == nil, let deletion = shelf.feedback.shortcut {
                        Button("Undo delete") { restore(deletion) }.keyboardShortcut("z", modifiers: .command)
                    }
                    Button("Find a document", action: find).keyboardShortcut("k", modifiers: .control)
                    Button("Find a document", action: find).keyboardShortcut("k", modifiers: .command)
                }.frame(width: 0, height: 0).clipped().accessibilityHidden(true)
            }
        }
        .onChange(of: query) { _, _ in collapsedMatches.removeAll() }
        .onChange(of: drawer) { _, open in
            if !open {
                searching = false
                menu = nil
            }
        }
        .onChange(of: shelf.entries, initial: true) { _, entries in
            if !expandedFiles.isEmpty { expandedFiles.formIntersection(entries.compactMap(\.id)) }
            if selected == nil, let first = entries.compactMap(\.id).first { shelf.selection = [first] }
        }
        .onChange(of: shelf.selection) { _, _ in shelf.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .documentTextChanged).receive(on: DispatchQueue.main)) {
            if let url = $0.object as? URL { shelf.widgetTextChanged(url) }
        }
        .task(id: shelf.widgetRevision) { await library.publishWidget(shelf) }
        .task(id: shelf.refreshID) { await shelf.run() }
        .task(id: phase) {
            if phase == .active { await library.refreshProfile(shelf) }
        }
        .onChange(of: phase) { _, next in
            if next == .active { shelf.refresh() } else { shelf.flushWidget() }
        }
        .confirmationDialog(
            "Remove this workspace and its offline copies from this iPhone?", isPresented: $signingOut,
            titleVisibility: .visible
        ) {
            Button("Sign out", role: .destructive) { perform { try await library.signOut(space) } }
        }
        .problem($problem)
    }

    private func close() { drawer = false }

    private func find() {
        drawer = true
        DispatchQueue.main.async { searching = true }
    }

    private var empty: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Your workspace", modified: nil, drawer: $drawer) { EmptyView() }
            Spacer()
            Glyph("FileText", 32).foregroundStyle(LD.accent).frame(width: 62, height: 62)
                .background(LD.soft, in: RoundedRectangle(cornerRadius: 15))
            Text(space.owner ? "A little room for your ideas." : "This folder is empty.")
                .font(.custom("JetBrainsMono-Bold", fixedSize: 32)).tracking(-0.64).padding(.vertical, 22).padding(
                    .horizontal, 30)
            Text(
                space.owner
                    ? "Create a document or open a Markdown, Fountain, Ink or text file from the sidebar. Your words stay on your computer."
                    : "Documents added here will appear automatically."
            )
            .foregroundStyle(LD.muted).lineSpacing(8).padding(.horizontal, 30)
            if space.owner {
                Button {
                    drawer = true
                    create(false, in: "")
                } label: {
                    HStack {
                        Glyph("Plus", 18)
                        Text("Create a document")
                    }.font(LD.font(14, .medium)).padding(.horizontal, 16).frame(height: 44)
                        .foregroundStyle(LD.primaryText).background(LD.primary, in: RoundedRectangle(cornerRadius: 6))
                }.padding(.top, 29)
            }
            Spacer()
            WorkspaceFooter()
        }.multilineTextAlignment(.center).font(LD.font(15)).foregroundStyle(LD.text).buttonStyle(.plain)
    }

    private var search: some View {
        HStack(spacing: 7) {
            Glyph("MagnifyingGlass", 16).padding(.trailing, 3)
            TextField("Find a document…", text: $query, prompt: Text("Find a document…").foregroundColor(LD.muted))
                .focused($searching).textFieldStyle(.plain).foregroundStyle(LD.text).font(LD.font(16))
                .autocorrectionDisabled().textInputAutocapitalization(.never).submitLabel(.search)
                .onSubmit { searching = false }
            if query.isEmpty {
                Button {
                    searching = true
                } label: {
                    Text("Ctrl K").font(.custom("JetBrainsMono-Regular", fixedSize: 12))
                        .padding(.horizontal, 4).frame(height: 21)
                        .overlay { RoundedRectangle(cornerRadius: 3).strokeBorder(LD.line) }
                }
            } else {
                Button {
                    query = ""
                    searching = true
                } label: {
                    Glyph("X", 16).frame(width: 32, height: 40)
                }
                .accessibilityLabel("Clear search")
            }
        }
        .foregroundStyle(LD.muted).padding(.horizontal, 10).frame(height: 38)
        .background(LD.surface, in: RoundedRectangle(cornerRadius: 6))
        .overlay {
            RoundedRectangle(cornerRadius: 6).strokeBorder(
                searching ? LD.accent : LD.line, lineWidth: searching ? 2 : 1)
        }
        .padding(.horizontal, SidebarSpacing.edge).padding(.bottom, 6)
    }

    private func tab(_ label: String, date: Bool) -> some View {
        Button {
            byDate = date
        } label: {
            Text(label).font(LD.font(14, byDate == date ? .semibold : .medium))
                .foregroundStyle(byDate == date ? LD.text : LD.muted).padding(.horizontal, 2).frame(height: 36)
                .overlay(alignment: .bottom) { if byDate == date { LD.accent.frame(height: 2).offset(y: 1) } }
        }.accessibilityAddTraits(byDate == date ? .isSelected : [])
    }

    private var tabs: some View {
        HStack(spacing: 0) {
            tab("By date", date: true).padding(.trailing, 12)
            tab("Folders", date: false)
            Spacer()
            if space.owner {
                Button {
                    create(true, in: parent)
                } label: {
                    Glyph("Folder", 16).frame(width: 44, height: 44).contentShape(Rectangle())
                }.disabled(draft != nil).accessibilityLabel("New folder")
                Button {
                    create(false, in: byDate ? "" : parent)
                } label: {
                    Glyph("Plus", 16).frame(width: 44, height: 44).contentShape(Rectangle())
                }.disabled(draft != nil).accessibilityLabel("New document")
            }
        }.frame(height: 44).foregroundStyle(LD.secondary).padding(.bottom, 1)
            // The larger hit areas extend into the space around the original divider.
            .background(alignment: .bottom) { LD.line.frame(height: 1).padding(.bottom, 4).padding(.trailing, 6) }
            .padding(.leading, SidebarSpacing.edge).padding(.trailing, SidebarSpacing.edge - 6).padding(.bottom, 2)
    }

    private func tree(active: Bool) -> some View {
        // Filtering, collapsing or a remote move can remove the draft's
        // row. Keep its text and cancellation control reachable at the top.
        let detached: UUID? = draft.flatMap { value in
            visible.contains { value.anchor($0.entry) } ? nil : value.id
        }
        let input =
            active
            ? TreeInput(
                entries: shelf.entries, byDate: byDate, needle: needle,
                expanded: expanded, collapsedMatches: collapsedMatches) : nil
        return ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let draft, detached != nil { field(draft, depth: 0) }
                    ForEach(visible) { row in
                        if let draft, !draft.creating && draft.anchor(row.entry) {
                            field(draft, depth: row.depth)
                        } else {
                            item(row)
                            if !byDate, let id = row.entry.id, expandedFiles.contains(id), let format = row.entry.chapterFormat {
                                ChapterRows(
                                    document: id, format: format,
                                    shelf: shelf, active: active
                                ) { jump in
                                    cursor = row.entry
                                    shelf.selection = [id]
                                    shelf.chapterJump = jump
                                    close()
                                }
                                .id(id + "." + format)
                                .padding(.leading, SidebarSpacing.indent(row.depth) + 32)
                                .padding(.trailing, 8)
                            }
                        }
                        if let draft, draft.creating && draft.anchor(row.entry) {
                            field(draft, depth: row.depth + 1)
                        }
                    }
                    if visible.isEmpty && draft == nil {
                        Text(
                            needle.isEmpty
                                ? "Create a document, or add a .md, .fountain, .ink or .txt file to your docs folder."
                                : "No matching documents."
                        )
                        .foregroundStyle(LD.muted).lineSpacing(5).padding(.horizontal, 10).padding(.vertical, 12)
                    }
                }.padding(.horizontal, SidebarSpacing.rowInset)
            }
            .scrollDismissesKeyboard(.interactively)
            .refreshable { shelf.refresh() }
            .onChange(of: input, initial: true) { _, value in
                if let value { visible = value.rows() }
            }
            .onChange(of: draft?.id) { _, id in
                if let id { DispatchQueue.main.async { scroll.scrollTo(id, anchor: .center) } }
            }
            .onChange(of: detached) { _, id in
                if let id { DispatchQueue.main.async { scroll.scrollTo(id, anchor: .center) } }
            }
        }
    }

    private func field(_ value: FileDraft, depth: Int) -> some View {
        InlineFileName(draft: value, shelf: shelf, current: { draft?.id == value.id }) { opened in
            guard draft?.id == value.id else { return }
            draft = nil
            if let opened {
                shelf.selection = [opened]
                close()
            }
        }.padding(.leading, byDate ? 8 : 8 + SidebarSpacing.disclosure + SidebarSpacing.indent(depth)).id(value.id)
    }

    private func item(_ row: FileRow) -> some View {
        let entry = row.entry
        let open = needle.isEmpty ? expanded.contains(entry.path) : !collapsedMatches.contains(entry.path)
        let active = !entry.folder && entry.id == selected
        let chapters = !byDate && entry.chapterFormat != nil
        let inset: CGFloat = byDate || entry.folder ? 8 : 8 + SidebarSpacing.disclosure
        return HStack(spacing: 0) {
            if chapters, let id = entry.id {
                let shown = expandedFiles.contains(id)
                Button {
                    if shown { expandedFiles.remove(id) } else { expandedFiles.insert(id) }
                } label: {
                    Glyph(shown ? "CaretDown" : "CaretRight", 12)
                        .padding(.leading, 12).padding(.trailing, 4)
                        .frame(height: 35).contentShape(Rectangle())
                }
                .padding(.leading, -4)
                .accessibilityLabel("\(shown ? "Hide" : "Show") headings for \(entry.label)")
            }
            Button {
                cursor = entry
                if entry.folder {
                    if needle.isEmpty {
                        if !expanded.insert(entry.path).inserted { expanded.remove(entry.path) }
                    } else if !collapsedMatches.insert(entry.path).inserted {
                        collapsedMatches.remove(entry.path)
                    }
                } else if let id = entry.id {
                    shelf.selection = [id]
                    close()
                }
            } label: {
                DrawerRow(entry: entry, byDate: byDate, open: open, active: active, atRoot: row.depth == 0)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading).contentShape(Rectangle())
            }.accessibilityAddTraits(active ? .isSelected : [])
            if space.owner {
                if entry.folder {
                    Button {
                        panel = .share(.folder(entry.path, identity: entry.identity))
                    } label: {
                        Glyph("ShareNetwork", 16).frame(width: 32, height: 35).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Share folder \(entry.label)")
                }
                Button {
                    menu = entry
                    cursor = entry
                } label: {
                    Glyph("DotsThree", 18).frame(width: 32, height: byDate ? 49 : 35).contentShape(Rectangle())
                }
                .disabled(draft != nil)
                .accessibilityLabel("More actions for \(entry.label)")
                .anchorPreference(key: MenuAnchor.self, value: .bounds) { menu?.path == entry.path ? $0 : nil }
            }
        }
        .padding(.leading, SidebarSpacing.indent(row.depth) + (chapters ? 0 : inset))
        .padding(.trailing, 2).frame(height: byDate ? 49 : 35)
        .foregroundStyle(active ? LD.accent : LD.muted)
        .background(active ? LD.soft : Color.clear, in: RoundedRectangle(cornerRadius: 5))
        .onLongPressGesture {
            if space.owner && draft == nil {
                menu = entry
                cursor = entry
            }
        }
    }

    private func create(_ folder: Bool, in parent: String) {
        guard draft == nil else { return }
        let next = FileDraft(parent: parent, folder: folder)
        next.revealParent(in: &expanded)
        query = ""
        if folder { byDate = false }
        draft = next
    }

    private func act(_ action: FileMenu.Action, on entry: Entry) {
        menu = nil
        guard draft == nil else { return }
        switch action {
        case .create(let folder): create(folder, in: byDate ? "" : entry.folder ? entry.path : entry.parent)
        case .rename: draft = FileDraft(parent: entry.parent, folder: entry.folder, original: entry)
        case .share: panel = .share(.folder(entry.path, identity: entry.identity))
        case .delete: delete(entry)
        case .copy(let relative):
            let root = relative ? nil : space.root
            UIPasteboard.general.string = (root.map { $0 + "/" } ?? "") + entry.path
        case .move(let folder):
            perform { try await shelf.move(entry, to: folder.isEmpty ? entry.filename : folder + "/" + entry.filename) }
        case .duplicate:
            let previous = selected
            perform {
                let id = try await shelf.duplicate(entry)
                if selected == previous {
                    shelf.selection = [id]
                    close()
                }
            }
        }
    }

    private func delete(_ entry: Entry) {
        let request = shelf.feedback.beginDelete()
        let generation = library.generation
        Task {
            do {
                let deletion = try await shelf.delete(entry) { library.generation == generation }
                guard library.generation == generation else { return }
                if entry.folder {
                    expanded = expanded.filter { $0 != entry.path && !$0.hasPrefix(entry.path + "/") }
                }
                shelf.feedback.deleted(deletion, request: request)
            } catch {
                guard library.generation == generation else { return }
                shelf.feedback.failed(
                    FileNotice(
                        name: entry.isolatedFilename, result: "Could not delete. \(error.localizedDescription)",
                        failed: true))
            }
        }
    }

    private func restore(_ deletion: FileDeletion) {
        guard shelf.feedback.beginRestore(deletion) else { return }
        let generation = library.generation
        Task {
            defer { shelf.feedback.endRestore(deletion) }
            do {
                let queued = try await shelf.undoDeletion(deletion)
                guard library.generation == generation else { return }
                var parent = deletion.entry.parent
                while !parent.isEmpty {
                    expanded.insert(parent)
                    parent = parentFolder(parent)
                }
                shelf.feedback.restored(deletion, queued: queued)
            } catch {
                guard library.generation == generation else { return }
                shelf.feedback.failed(
                    FileNotice(
                        name: deletion.entry.isolatedFilename, result: "Could not restore. \(error.localizedDescription)",
                        failed: true), restoring: deletion)
            }
        }
    }

    private func perform(_ operation: @escaping () async throws -> Void) {
        Task { do { try await operation() } catch { problem = error.localizedDescription } }
    }

    private var sharedNote: some View {
        VStack(alignment: .leading, spacing: 16) {
            Glyph("FileText", 28).foregroundStyle(LD.accent)
            if let entry = shelf.entries.first { Text(entry.filename).font(LD.font(15, .semibold)) }
            if let permission = shelf.singlePermission {
                if permission == "unavailable" {
                    Text("This link no longer opens the document. Ask the owner for access.")
                } else {
                    Text(
                        permission == "edit"
                            ? "You can edit this document and leave comments."
                            : "You can read this document and leave comments.")
                    HStack {
                        Glyph("GlobeSimple", 14)
                        Text("Anyone with this link")
                    }.font(LD.font(13)).foregroundStyle(LD.muted)
                }
            }
            Spacer()
        }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
    }

    private var footer: some View {
        let server = shelf.serverStatus
        let offline = HStack(spacing: 6) {
            Glyph(shelf.offlineReady ? "CloudCheck" : "CloudSlash", 15)
            Text(shelf.offlineStatus)
        }
        let connection = HStack(spacing: 6) {
            Circle().fill(server == .ready ? LD.accent : server == .checking ? LD.muted : LD.warning)
                .frame(width: 5, height: 5)
            Text(server.rawValue)
        }
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                details.toggle()
            } label: {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        offline
                        Spacer(minLength: 0)
                        connection
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        offline
                        connection
                    }
                }
                .font(LD.font(12)).foregroundStyle(LD.muted)
                .padding(.vertical, 12).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }.padding(.horizontal, SidebarSpacing.edge)
            if details {
                VStack(alignment: .leading, spacing: 8) {
                    Text(
                        shelf.offlineProblem
                            ?? "\(shelf.availability.ready) of \(shelf.availability.total) documents are stored on this device, including comments and media."
                    ).lineLimit(3)
                    if !shelf.fileChanges.isEmpty || !shelf.comments.isEmpty {
                        Button("Pending changes") { panel = .pending }
                    }
                    Button("Check again") { shelf.refresh() }
                }.font(LD.font(13)).foregroundStyle(LD.accent).padding(.horizontal, SidebarSpacing.edge)
                    .padding(.bottom, 12)
            }
            Profile(name: space.name, owner: space.owner) { panel = .settings }
        }
        .overlay(alignment: .top) { LD.line.frame(height: 1) }
    }
}

private struct DrawerRow: View {
    let entry: Entry
    let byDate: Bool
    let open: Bool
    let active: Bool
    let atRoot: Bool

    var body: some View {
        HStack(alignment: byDate ? .top : .center, spacing: byDate ? 6 : 4) {
            if entry.folder {
                Glyph(open ? "CaretDown" : "CaretRight", 12)
                Glyph(open ? "FolderOpen" : "Folder", 17)
            } else {
                Glyph("FileText", 16).padding(.top, byDate ? 3 : 0)
            }
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    let showParent = !byDate && atRoot && !entry.parent.isEmpty
                    Text(showParent ? entry.parent + "/" + entry.displayName : entry.displayName)
                        .font(LD.font(14.5, entry.folder || active ? .semibold : .regular))
                        .foregroundStyle(active ? LD.accent : LD.secondary).lineLimit(1)
                    if !entry.folder { Text(entry.suffix).font(LD.font(11)).foregroundStyle(LD.muted).fixedSize() }
                }.frame(height: 21)
                if byDate {
                    HStack(spacing: 5) {
                        metadata
                        if !entry.parent.isEmpty {
                            Text("·")
                            Text(entry.parent.replacingOccurrences(of: "/", with: " / ")).lineLimit(1)
                        }
                    }.font(LD.font(12)).foregroundStyle(LD.muted).frame(height: 18)
                }
            }
            if !byDate && !entry.folder {
                Spacer(minLength: 0)
                metadata.padding(.trailing, 2)
            }
        }
    }

    private var metadata: some View {
        HStack(spacing: 6) {
            if entry.shared { Glyph("LinkSimple", 12).accessibilityLabel("Shared") }
            if let time = entry.modified, time > 0 {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    Text(recentAge(time, context.date)).font(LD.font(11)).monospacedDigit().foregroundStyle(LD.muted)
                        .fixedSize()
                }
            }
        }
    }

}
