import SwiftUI

struct EditorAnchor: Codable, Hashable {
    struct Position: Codable, Hashable {
        struct ID: Codable, Hashable {
            let client: UInt64
            let clock: UInt32
        }
        let item: ID?
        let type: ID?
        let tname: String?
        let assoc: Int?
    }
    let start: Position
    let end: Position

    @MainActor init(session: SyncSession, range: NSRange) throws {
        let decoder = JSONDecoder()
        start = try decoder.decode(Position.self, from: session.position(range.location))
        end = try decoder.decode(Position.self, from: session.position(NSMaxRange(range), assoc: -1))
    }

    @MainActor func resolve(_ session: SyncSession) -> NSRange? {
        let encoder = JSONEncoder()
        guard let a = try? encoder.encode(start), let b = try? encoder.encode(end),
            let from = session.resolve(a), let to = session.resolve(b), from <= to
        else { return nil }
        return NSRange(location: from, length: to - from)
    }
}

struct EditorPassage {
    let quote: String
    let anchor: EditorAnchor
}

struct EditorThread: Decodable, Identifiable {
    struct Reply: Decodable {
        let name: String
        let body: String
        let created: Int?
    }
    let id: String
    let localID: String?
    let source: EditorAnchor.Position?
    let created: Int?
    let name: String
    let body: String
    let quote: String?
    let anchor: EditorAnchor?
    let replies: [Reply]
    let resolved: Bool
    let canResolve: Bool

    static func current(in threads: [EditorThread], selected: String?, marker: EditorAnchor.Position.ID?)
        -> EditorThread?
    {
        if let selected { return threads.first { $0.id == selected || $0.localID == selected } }
        // The replica and the discussion list arrive independently. Wait for
        // the matching Yrs item instead of acting on another conversation.
        if let marker { return threads.first { $0.source?.item == marker } }
        return threads.first { !$0.resolved } ?? threads.first
    }
}

@Observable @MainActor
final class EditorDiscussions {
    private struct Listing: Decodable { let comments: [EditorThread] }
    private struct Mutation: Encodable {
        var name: String?
        var body: String?
        var requestId: UUID?
        var quote: String?
        var anchor: EditorAnchor?
        var resolved: Bool?
    }
    private struct Draft {
        let body: String
        let requestID = UUID()
    }

    var passage: EditorPassage?
    var problem: String?
    private(set) var readError: String?
    private(set) var threads: [EditorThread] = []
    private(set) var sending = false
    private var drafts: [String: Draft] = [:]
    private var read = 0

    func body(_ key: String) -> String { drafts[key]?.body ?? "" }

    func set(_ value: String, for key: String) {
        if body(key) != value { drafts[key] = Draft(body: value) }
    }

    func refresh(_ api: API, _ cache: EditorCache, _ id: String) async {
        read += 1
        let ticket = read
        do {
            let data = try await cache.comments(api: api, id: id)
            let result = try JSONDecoder().decode(Listing.self, from: data)
            guard read == ticket, !Task.isCancelled else { return }
            threads = result.comments
            readError = nil
        } catch {
            if read == ticket, !Task.isCancelled { readError = error.localizedDescription }
        }
    }

    @discardableResult
    func send(_ api: API, _ cache: EditorCache, _ id: String, key: String, name: String, resolved: Bool? = nil) async
        -> String?
    {
        guard !sending else { return nil }
        let draft = drafts[key]
        var mutation = Mutation(resolved: resolved)
        if resolved == nil {
            guard let draft, !draft.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            mutation.name = name.isEmpty ? "Guest" : name
            mutation.body = draft.body
            mutation.requestId = draft.requestID
            if key.isEmpty {
                mutation.quote = passage?.quote
                mutation.anchor = passage?.anchor
            }
        }
        sending = true
        defer { sending = false }
        do {
            let accepted = try await cache.comment(api: api, id: id, thread: key, body: JSONEncoder().encode(mutation))
            if resolved == nil, drafts[key]?.requestID == draft?.requestID { drafts[key] = nil }
            problem = accepted ? nil : "Saved on this device. Your comment will sync when connected."
            await refresh(api, cache, id)
            return key.isEmpty ? draft.map { "local-" + $0.requestID.uuidString } : key
        } catch {
            problem = error.localizedDescription
            return nil
        }
    }
}

@MainActor
struct EditorComments: View {
    let model: EditorDiscussions
    let api: API
    let id: String
    let cache: EditorCache
    let name: String
    let canComment: Bool
    let font: Font
    @Binding var composing: Bool
    let marker: EditorAnchor.Position.ID?
    let locate: (EditorAnchor?) -> Void
    let close: () -> Void
    @Environment(\.scenePhase) private var phase
    @State private var selected: String?
    @State private var replying = false
    @FocusState private var focus: Bool

    private var current: EditorThread? {
        if composing { return nil }
        return EditorThread.current(in: model.threads, selected: selected, marker: marker)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let problem = model.problem ?? model.readError {
                Text(problem).font(LD.font(12)).foregroundStyle(LD.muted)
            }
            if let thread = current {
                HStack(alignment: .top, spacing: 8) {
                    message(thread.name, thread.body, created: thread.created, resolved: thread.resolved)
                    Spacer(minLength: 0)
                    Menu {
                        if let i = model.threads.firstIndex(where: { $0.id == thread.id }) {
                            Button("Previous comment") {
                                if model.threads.indices.contains(i - 1) { selected = model.threads[i - 1].id }
                            }.disabled(i == 0)
                            Button("Next comment") {
                                if model.threads.indices.contains(i + 1) { selected = model.threads[i + 1].id }
                            }.disabled(i + 1 >= model.threads.count)
                        }
                        if thread.canResolve && !thread.id.hasPrefix("local-") {
                            Button(thread.resolved ? "Reopen conversation" : "Resolve conversation") {
                                Task {
                                    await model.send(
                                        api, cache, id, key: thread.id, name: name, resolved: !thread.resolved)
                                }
                            }.disabled(model.sending)
                        }
                        Button("Close", action: close)
                    } label: {
                        Glyph("DotsThree", 18).frame(width: 28, height: 24)
                    }
                    .accessibilityLabel("Comment actions")
                }
                ForEach(thread.replies.indices, id: \.self) { i in
                    message(thread.replies[i].name, thread.replies[i].body, created: thread.replies[i].created)
                }
                if thread.id.hasPrefix("local-") {
                    Text("Waiting to sync").foregroundStyle(LD.muted)
                } else if !thread.resolved && canComment {
                    if replying || !model.body(thread.id).isEmpty {
                        composer(thread.id)
                    } else {
                        Button {
                            replying = true
                            focus = true
                        } label: {
                            HStack(spacing: 4) {
                                Glyph("ArrowBendUpLeft", 15)
                                Text("Reply")
                            }
                        }.font(LD.font(12, .medium)).foregroundStyle(LD.accent).frame(minHeight: 28)
                    }
                }
            } else if (selected != nil || marker != nil) && !composing {
                HStack {
                    Text("Conversation unavailable.").foregroundStyle(LD.muted)
                    Spacer()
                    Button("Close", action: close)
                }
            } else if canComment {
                composer("")
            }
        }
        .font(font).foregroundStyle(LD.text).buttonStyle(.plain)
        .padding(.vertical, 7).frame(maxWidth: .infinity, alignment: .leading)
        .background(LD.surface)
        .overlay(alignment: .top) { LD.line.frame(height: 1) }
        .overlay(alignment: .bottom) { LD.line.frame(height: 1) }
        .onChange(of: current?.id, initial: true) { _, _ in
            replying = false
            if let current { selected = current.id }
            locate(current?.anchor ?? model.passage?.anchor)
            if current == nil && composing { focus = true }
        }
        .onChange(of: composing) { _, active in
            if active { focus = true }
        }
        .task(id: phase) {
            while phase == .active && !Task.isCancelled {
                await model.refresh(api, cache, id)
                if current == nil && selected == nil && marker == nil && !composing && !Task.isCancelled {
                    composing = true
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func message(_ author: String, _ body: String, created: Int?, resolved: Bool = false) -> some View {
        let name = Text("\u{2068}\(author)\u{2069}: ").font(LD.font(12, .semibold)).foregroundColor(LD.secondary)
        let age = created.flatMap { $0 > 0 ? Date(timeIntervalSince1970: Double($0)) : nil }
        let time = age.map { Text(" [\(Text($0, style: .relative))]") } ?? Text("")
        let suffix = (time + Text(resolved ? " Resolved" : "")).font(LD.font(11)).foregroundColor(LD.muted)
        return (name + Text(body) + suffix).textSelection(.enabled)
    }

    private func composer(_ key: String) -> some View {
        HStack(spacing: 4) {
            TextField(
                key.isEmpty ? "Write a comment…" : "Reply…",
                text: Binding(
                    get: { model.body(key) },
                    set: {
                        if !model.sending {
                            if key.isEmpty { composing = true }
                            model.set($0, for: key)
                        }
                    }
                ), prompt: Text(key.isEmpty ? "Write a comment…" : "Reply…").foregroundColor(LD.muted), axis: .vertical
            ).lineLimit(1...8).focused($focus).padding(.trailing, 4)
            Button {
                model.set("", for: key)
                close()
            } label: {
                Glyph("X", 16).frame(width: 32, height: 32)
            }
            .accessibilityLabel("Cancel").disabled(model.sending)
            Button {
                Task {
                    guard let target = await model.send(api, cache, id, key: key, name: name),
                        model.body(key).isEmpty, (current?.id ?? "") == key
                    else { return }
                    replying = false
                    if key.isEmpty {
                        selected = target
                        composing = false
                    }
                }
            } label: {
                Glyph("PaperPlaneTilt", 16).frame(width: 32, height: 32)
                    .foregroundStyle(LD.primaryText).background(LD.primary, in: RoundedRectangle(cornerRadius: 6))
            }
            .accessibilityLabel("Post")
            .disabled(model.sending || model.body(key).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }
}
