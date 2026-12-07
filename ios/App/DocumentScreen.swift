import SwiftUI

struct PageHeader<Actions: View>: View {
    let title: String
    let modified: Int64?
    @Binding var drawer: Bool
    @ViewBuilder let actions: () -> Actions

    private var timestamp: String {
        guard let modified, modified > 0 else { return " " }
        let date = Date(timeIntervalSince1970: Double(modified))
        return date.formatted(date: .abbreviated, time: .omitted) + ", "
            + date.formatted(date: .omitted, time: .shortened)
    }

    var body: some View {
        HStack(spacing: 6) {
            Button {
                drawer = true
            } label: {
                Glyph("SidebarSimple").frame(width: 36, height: 36).contentShape(Rectangle())
            }.foregroundStyle(LD.secondary).accessibilityLabel("Open sidebar")
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text((title as NSString).deletingPathExtension).font(LD.font(13, .medium))
                    let ext = (title as NSString).pathExtension
                    if !ext.isEmpty {
                        Text("." + ext).font(LD.font(11)).foregroundStyle(LD.muted).fixedSize()
                    }
                }
                Text(timestamp)
                    .font(LD.font(12)).foregroundStyle(LD.muted)
            }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 7) { actions() }
        }.padding(.horizontal, 13).padding(.bottom, 1).frame(height: 64)
            .overlay(alignment: .bottom) { LD.line.frame(height: 1) }
    }
}

struct DocumentScreen: View {
    let shelf: Shelf
    let restoring: Bool
    let restore: (FileDeletion) -> Void
    let pending: () -> Void
    @Binding var drawer: Bool
    @Binding var appearanceOpen: Bool
    @State private var session: SyncSession
    @State private var commentsOpen = false
    private enum Panel: Hashable {
        case options, sharing, history, help, login
        case link(EditorAnchor, String)
    }
    @State private var controls = EditorControls()
    @State private var panel: Panel?
    @State private var command: String?
    @State private var discard: SyncSession.Draft?
    @State private var problem: String?
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @Environment(\.keyboardVisible) private var keyboardVisible
    @Environment(\.scenePhase) private var phase

    init(
        id: String, shelf: Shelf, drawer: Binding<Bool>, appearanceOpen: Binding<Bool>,
        restoring: Bool, restore: @escaping (FileDeletion) -> Void, pending: @escaping () -> Void
    ) {
        self.shelf = shelf
        self.restoring = restoring
        self.restore = restore
        self.pending = pending
        _drawer = drawer
        _appearanceOpen = appearanceOpen
        _session = State(
            initialValue: SyncSession(id: id, api: shelf.space.api, directory: shelf.space.directory) {
                shelf.allowsEditing(id)
            })
    }

    private var entry: Entry? {
        shelf.entries.first { $0.id == session.id } ?? shelf.openDeletion?.removed.first { $0.id == session.id }
    }
    private var path: String { entry?.path ?? session.document?.path ?? "" }
    private func showing(_ target: Panel) -> Binding<Bool> {
        Binding(
            get: { panel == target },
            set: { open in
                if open { panel = target } else if panel == target { panel = nil }
            })
    }

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(
                title: (path as NSString).lastPathComponent,
                modified: shelf.space.single == nil ? entry?.modified : nil, drawer: $drawer
            ) { if shelf.openDeletion == nil { actions } }
            if let deletion = shelf.openDeletion { trashNotice(deletion) }
            if session.ready {
                NativeEditor(
                    session: session, api: shelf.space.api, id: session.id, path: path,
                    trashed: shelf.openDeletion != nil, name: shelf.space.name, directory: shelf.space.directory,
                    entries: shelf.entries, openDocument: { shelf.selection = [$0] },
                    controls: controls, showLink: { panel = .link($0, $1) },
                    commentsOpen: $commentsOpen, optionsOpen: showing(.options), command: $command,
                    appearanceOpen: $appearanceOpen)
                    .task(id: shelf.chapterJump?.id) { await jumpToChapter() }
            } else {
                Spacer()
                if shelf.openDeletion == nil {
                    if let error = session.error {
                        Button(error) { session.retry() }.padding().foregroundStyle(LD.warning)
                    } else {
                        ProgressView()
                    }
                }
                Spacer()
            }
            if shelf.openDeletion == nil && !appearanceOpen && !keyboardVisible {
                DocumentFooter(
                    session: session, format: (path as NSString).pathExtension.lowercased(),
                    help: showing(.help), options: showing(.options), showOptions: !controls.editing
                ).id((path as NSString).pathExtension)
            }
        }
        .animation(PresentationMotion.animation(open: appearanceOpen, reduced: reducedMotion), value: appearanceOpen)
        .background { DrawerEdge() }
        .modal(panel) { current in
            let close = { if panel == current { panel = nil } }
            switch current {
            case .options:
                DocumentOptions(
                    session: session, shelf: shelf, path: path, command: $command,
                    editing: controls.editing, history: showing(.history),
                    discard: Binding(
                        get: { discard != nil },
                        set: { discard = $0 ? session.recoveryDraft : nil }), close: close)
            case .sharing:
                Sharing(
                    api: shelf.space.api, target: .document(session.id), name: shelf.space.name,
                    directory: shelf.space.directory, changed: shelf.refresh, close: close)
            case .history:
                History(
                    api: shelf.space.api, id: session.id, path: path, directory: shelf.space.directory, close: close)
            case .help:
                SyntaxHelp(format: (path as NSString).pathExtension.lowercased(), close: close)
            case .login:
                Connect(close: close)
            case .link(let anchor, let label):
                EditorLinkPicker(
                    entries: shelf.entries,
                    insert: { title, destination in
                        guard panel == current else { return }
                        close()
                        controls.insertLink(title, destination, anchor: anchor, linkLabel: label, session: session)
                    }, close: close)
            }
        }
        .confirmationDialog(
            "Discard the unsynced copy on this iPhone?",
            isPresented: Binding(get: { discard != nil }, set: { if !$0 { discard = nil } }),
            titleVisibility: .visible, presenting: discard
        ) { confirmed in
            Button("Discard local draft", role: .destructive) {
                Task {
                    do {
                        try await session.discardDraft(confirmed)
                        shelf.discardedCopy(session.id)
                        if shelf.selection.last == session.id { panel = nil }
                    } catch { problem = error.localizedDescription }
                }
            }
        } message: { _ in
            Text(
                "Download your draft first if you want to keep it. Anything already received by the server stays there."
            )
        }
        .problem($problem)
        .task(id: session.restart) {
            session.setName(shelf.space.name)
            await session.run()
        }
        .task(id: shelf.openCheck(session)) { await shelf.prepareOpen(session) }
        .onChange(of: shelf.space.name) { _, name in session.setName(name) }
        .onChange(of: session.editable && shelf.openDeletion == nil) { _, allowed in
            guard !allowed else { return }
            controls.setEditing(false)
            command = nil
            if case .link = panel { panel = nil }
        }
        .onChange(of: shelf.openDeletion?.id) { _, deletion in
            if deletion == nil {
                session.retry()
            } else {
                panel = nil
                commentsOpen = false
                appearanceOpen = false
            }
        }
        .onChange(of: phase) { old, next in
            if old != .active && next == .active && session.error != nil { session.retry() }
        }
    }

    private func jumpToChapter() async {
        guard let jump = shelf.chapterJump, jump.document == session.id else { return }
        let format = (path as NSString).pathExtension.lowercased()
        do {
            let changed = SyncFailure("This heading changed. Choose it again in Folders.")
            for attempt in 0..<2 {
                let revision = session.revision
                let chapters = try await Chapter.read(session.text, format: format)
                guard !Task.isCancelled, shelf.chapterJump?.id == jump.id else { return }
                guard revision == session.revision else {
                    if attempt == 0 { continue }
                    throw changed
                }
                guard let offset = jump.resolve(in: chapters) else { throw changed }
                commentsOpen = false
                appearanceOpen = false
                controls.link = nil
                controls.chapter = EditorReading.Target(anchor: try session.position(offset), offset: offset)
                break
            }
        } catch {
            guard !Task.isCancelled, shelf.chapterJump?.id == jump.id else { return }
            problem = error.localizedDescription
        }
        if shelf.chapterJump?.id == jump.id { shelf.chapterJump = nil }
    }

    private func trashNotice(_ deletion: FileDeletion) -> some View {
        let folder = deletion.entry.folder
        let queued = shelf.fileChanges.first { $0.restoringID == deletion.id }
        return HStack(spacing: 10) {
            Glyph("Trash", 16).foregroundStyle(LD.muted)
            VStack(alignment: .leading, spacing: 0) {
                if folder {
                    Text("This document is in Recently deleted with the folder")
                    Text(verbatim: deletion.entry.isolatedFilename + ".").lineLimit(1).truncationMode(.middle)
                } else {
                    Text("This document is in Recently deleted.")
                }
                if let queued {
                    Text(queued.error == nil ? "Restore queued." : "Restore needs attention.")
                } else if shelf.deletionConfirmed {
                    Text("Links and MCP access are paused until you restore it.")
                } else {
                    Text("Links and MCP access pause when deletion syncs.")
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            Button {
                if queued != nil { pending() } else { restore(deletion) }
            } label: {
                HStack(spacing: 6) {
                    if queued != nil {
                        Text("Pending changes")
                    } else {
                        Glyph("ArrowCounterClockwise", 16)
                        Text(restoring ? "Restoring…" : folder ? "Restore folder" : "Restore")
                    }
                }
                .font(LD.font(14, .medium)).padding(.horizontal, 10).frame(height: 36)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(LD.line))
                .frame(minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(restoring).fixedSize()
        }
        .font(LD.font(12)).foregroundStyle(LD.secondary)
        .padding(.horizontal, 13).padding(.vertical, 8)
        .background(LD.subtle).overlay(alignment: .bottom) { LD.line.frame(height: 1) }
    }

    @ViewBuilder private var actions: some View {
        if !shelf.space.owner {
            Button {
                panel = .login
            } label: {
                Glyph("Key", 17).frame(width: 40, height: 40)
            }
            .accessibilityLabel("Open workspace")
        }
        if let document = session.document {
            Button {
                commentsOpen.toggle()
            } label: {
                Glyph("ChatCircle", 17).foregroundStyle(LD.secondary).frame(width: 40, height: 40)
                    .background(commentsOpen ? LD.subtle : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(LD.line))
                    .contentShape(Rectangle())
            }.accessibilityLabel("Toggle comments")
            if document.owner {
                Button {
                    panel = .sharing
                } label: {
                    HStack(spacing: 8) {
                        Glyph("ShareNetwork", 17)
                        Text("Share")
                    }.font(LD.font(14, .medium)).frame(width: 90, height: 40)
                        .foregroundStyle(LD.primaryText).background(LD.primary, in: RoundedRectangle(cornerRadius: 6))
                }
            } else {
                HStack(spacing: 5) {
                    Glyph(document.edit ? "PencilSimple" : "LockSimple", 14)
                    Text(document.edit ? "Can edit" : "View & comment")
                }.font(LD.font(12)).foregroundStyle(LD.muted)
            }
        }
    }
}
