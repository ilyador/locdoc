import SwiftUI

// A new source revision invalidates both the running preview and any choice
// made against it. Only accepted choices are replayed after an edit.
@MainActor
struct EditorInkPlayer: View {
    let session: SyncSession
    let path: String
    let entries: [Entry]
    let api: API
    let directory: URL
    let size: Int
    let wide: Bool
    let close: () -> Void

    private struct Source: Equatable {
        let revision: Int
        let path: String
        let includes: [Entry]
        let restart: Int
    }

    private struct Choice: Equatable {
        let id = UUID()
        let source: Source
        let index: Int
    }

    private struct Request: Equatable {
        let source: Source
        let choice: Choice?
    }

    private enum Stop: Hashable {
        case turn(Int)
        case choice(Int)
        case message(Int)
        case end
    }

    @State private var runtime = InkRuntime()
    @State private var restart = 0
    @State private var choice: Choice?
    @State private var completed: Request?
    @State private var result: InkResult?
    @State private var history: [String] = []
    @State private var failure: String?
    @AccessibilityFocusState private var focus: Stop?

    private var request: Request {
        let includes = entries.filter { $0.path != path && $0.path.lowercased().hasSuffix(".ink") }
        let source = Source(revision: session.revision, path: path, includes: includes, restart: restart)
        return Request(source: source, choice: choice?.source == source ? choice : nil)
    }

    private var errors: Bool {
        failure != nil || result?.messages.contains(where: { $0.severity == "error" }) == true
    }

    var body: some View {
        let current = request
        let pending = current != completed
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                Text("Story preview").font(LD.font(14, .semibold))
                Spacer()
                Button {
                    history = []
                    restart += 1
                } label: {
                    Glyph("ArrowCounterClockwise").frame(width: 32, height: 32)
                }.accessibilityLabel("Restart story")
                Button(action: close) { Glyph("X").frame(width: 32, height: 32) }
                    .accessibilityLabel("Close story preview")
            }
            .padding(.horizontal, wide ? 20 : 16).padding(.vertical, wide ? 14 : 8)
            LD.line.frame(height: 1)
            ScrollViewReader { proxy in
                ScrollView {
                    transcript(current, pending: pending)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20).padding(.top, wide ? 24 : 16).padding(.bottom, wide ? 40 : 16)
                }
                .accessibilityLabel("Story transcript")
                .task(id: current) {
                    await update(current, proxy: proxy)
                }
            }
            LD.line.frame(height: 1)
            Text(pending ? "Updating preview…" : errors ? "Fix the story above to continue" : "Updates as you write")
                .font(LD.font(12)).foregroundStyle(LD.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20).padding(.vertical, 10)
        }
        .buttonStyle(.plain).foregroundStyle(LD.text).background(LD.subtle)
        .onReceive(NotificationCenter.default.publisher(for: .inkChapterUpdated)) { event in
            guard let chapter = event.object as? URL,
                current.source.includes.contains(where: { entry in
                    guard let id = entry.id else { return false }
                    return directory.appendingPathComponent(id) == chapter
                })
            else { return }
            restart += 1
        }
    }

    private func transcript(_ request: Request, pending: Bool) -> some View {
        let points = CGFloat(max(15, size))
        let turns = result?.turns ?? []
        let choices = result?.choices ?? []
        let messages = result?.messages ?? []
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(turns.indices, id: \.self) { index in
                let turn = turns[index]
                VStack(alignment: .leading, spacing: 4) {
                    if turn.choice {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Glyph("ArrowRight", 14)
                            Text(turn.text)
                        }.font(LD.font(14, .medium)).foregroundStyle(LD.accent).padding(.top, 6)
                    } else {
                        Text(turn.text).textSelection(.enabled)
                    }
                    if !turn.tags.isEmpty {
                        Text(turn.tags.map { "# " + $0 }.joined(separator: " · "))
                            .font(LD.font(12)).foregroundStyle(LD.warning)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityFocused($focus, equals: .turn(index))
                .padding(.bottom, turn.choice ? 16 : points * 1.2)
                .id(Stop.turn(index))
            }
            if turns.isEmpty && !errors {
                Text(pending ? "Preparing your story…" : "Write a line, then follow where it leads.")
                    .foregroundStyle(LD.muted)
            }
            if !errors && !choices.isEmpty {
                VStack(spacing: 8) {
                    ForEach(choices.indices, id: \.self) { index in
                        Button {
                            guard completed == request, request == self.request else { return }
                            choice = Choice(source: request.source, index: index)

                        } label: {
                            HStack(spacing: 14) {
                                Text(choices[index].isEmpty ? "Continue" : choices[index])
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 0)
                                Glyph("ArrowRight")
                            }
                            .font(LD.font(15, .medium)).foregroundStyle(LD.accent)
                            .padding(.horizontal, 14).padding(.vertical, 11).frame(minHeight: 44)
                            .background(LD.surface, in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(LD.line))
                        }
                        .disabled(pending).opacity(pending ? 0.6 : 1)
                        .accessibilityFocused($focus, equals: .choice(index))
                        .id(Stop.choice(index))
                    }
                }.padding(.top, 10)
            }
            if let failure {
                message(failure, error: true, index: 0)
            }
            ForEach(messages.indices, id: \.self) { index in
                message(messages[index].text, error: messages[index].severity == "error", index: index)
            }
            if !pending && !errors && !turns.isEmpty && choices.isEmpty {
                Text("End of story").font(LD.font(14)).foregroundStyle(LD.muted).padding(.top, 14)
            }
            Color.clear.frame(height: 1).id(Stop.end)
        }
        .font(.custom("Lora-Regular", fixedSize: points)).lineSpacing(points * 0.45)
    }

    private func message(_ text: String, error: Bool, index: Int) -> some View {
        Text(text).font(LD.font(14)).foregroundStyle(error ? LD.color(0xbd4549, 0xe49a9d) : LD.warning)
            .padding(.vertical, 12).accessibilityFocused($focus, equals: .message(index)).id(Stop.message(index))
    }

    private func update(_ current: Request, proxy: ScrollViewProxy) async {
        guard completed != current else { return }
        let next = (result?.turns.count ?? 0) + 1
        do {
            let output: InkResult
            if let choice = current.choice {
                output = try await runtime.choose(choice.index)
            } else {
                try await Task.sleep(for: .milliseconds(400))
                guard current == request else { return }
                output = try await runtime.compile(
                    source: session.text, path: path, entries: entries,
                    api: api, directory: directory, history: history)
            }
            guard !Task.isCancelled, current == request else { return }
            history = output.history
            result = output
            failure = nil
        } catch {
            guard !Task.isCancelled, current == request else { return }
            failure = error.localizedDescription
            result = nil
        }
        completed = current
        await Task.yield()
        guard !Task.isCancelled, current == request else { return }
        if current.choice != nil {
            let target: Stop
            if (result?.turns.count ?? 0) > next {
                target = .turn(next)
            } else if errors {
                target = .message(0)
            } else if result?.choices.isEmpty == false {
                target = .choice(0)
            } else {
                target = .end
            }
            focus = target
            proxy.scrollTo(target, anchor: .top)
        } else {
            proxy.scrollTo(Stop.end, anchor: .bottom)
        }
    }
}
