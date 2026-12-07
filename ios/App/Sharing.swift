import SwiftUI

enum ShareTarget: Hashable {
    case document(String)
    case folder(String, identity: String?)

    var folderPath: String? {
        if case .folder(let path, _) = self { return path }
        return nil
    }

    var folderIdentity: String? {
        if case .folder(_, let identity) = self { return identity }
        return nil
    }

    func checkFolder(_ current: String?) throws {
        guard folderPath != nil else { return }
        guard let current else {
            throw SyncFailure("Update the Locdoc server before sharing folders from this iPhone.")
        }
        guard let folderIdentity, !folderIdentity.isEmpty, current == folderIdentity else {
            throw SyncFailure("This folder changed or is still syncing. Refresh and choose it again.")
        }
    }

    var base: String {
        switch self {
        case .document(let id): return "/api/docs/" + id
        case .folder: return "/api/folders"
        }
    }

    var read: String {
        guard let folderPath else { return base }
        var query = URLComponents()
        query.queryItems = [URLQueryItem(name: "path", value: folderPath)]
        return base + "/share?" + (query.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B")
    }
}

private struct MCPAccess: Decodable {
    let mcpAllowed, mcpDirect, mcpInherited: Bool
}

private struct LinkAccess: Decodable {
    let permission: String
    let shareUrl: String?
}

private struct HiddenItem: Decodable {
    let path, reason: String

    static func explanation(_ code: String) -> String {
        [
            "unapproved": "Not approved for link visitors", "missing": "File not found",
            "outside": "Outside your documents folder", "hidden": "In a hidden file or folder",
            "trash": "In a trash folder", "state": "In Locdoc's state folder",
            "too-large": "Over the 5 MB image or CSV limit, or the 20 MB video limit",
            "unsupported": "Not an image, video or CSV file Locdoc can show",
            "invalid": "Not a file path Locdoc can open", "unreferenced": "No longer in this document",
        ][code] ?? code
    }
}

private struct ShareState: Decodable {
    let path, mediaToken, identity: String?
    var hiddenMedia: [HiddenItem]?
    var link: LinkAccess
    var mcp: MCPAccess

    private enum CodingKeys: CodingKey { case path, mediaToken, hiddenMedia, identity }
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        path = try fields.decodeIfPresent(String.self, forKey: .path)
        identity = try fields.decodeIfPresent(String.self, forKey: .identity)
        mediaToken = try fields.decodeIfPresent(String.self, forKey: .mediaToken)
        hiddenMedia = try fields.decodeIfPresent([HiddenItem].self, forKey: .hiddenMedia)
        link = try LinkAccess(from: decoder)
        mcp = try MCPAccess(from: decoder)
    }
}

struct Sharing: View {
    let api: API
    let target: ShareTarget
    let name: String
    let directory: URL
    let changed: () -> Void
    let close: () -> Void

    var body: some View {
        LDDialog(title: target.folderPath == nil ? "Share document" : "Share folder", close: close) {
            ShareForm(api: api, target: target, name: name, directory: directory, changed: changed).id(target)
        }
    }
}

private struct ShareForm: View {
    let api: API
    let target: ShareTarget
    let name: String
    let directory: URL
    let changed: () -> Void
    @State private var state: ShareState?
    @State private var unsent: String?
    @State private var busy = false
    @State private var copied = false
    @State private var copiedPath = false
    @State private var problem: String?
    @State private var refused = [String: String]()
    @State private var notice = ""

    private static let choices = [
        ("private", "Private · link turned off"), ("view", "View & comment"), ("edit", "Edit & comment"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let path = target.folderPath ?? state?.path ?? unsent {
                let file = (path as NSString).lastPathComponent
                let title = target.folderPath == nil ? (file as NSString).deletingPathExtension : file
                Text(
                    target.folderPath == nil
                        ? "Share “\u{2068}\(title)\u{2069}” with a link."
                        : "Share “\u{2068}\(title)\u{2069}” and every document inside, including nested folders and future additions."
                )
                .font(LD.font(15)).foregroundStyle(LD.muted).lineSpacing(4).frame(minHeight: 24).padding(.bottom, 24)
            }
            if let state {
                if let path = state.path, target.folderPath == nil {
                    field("Relative file path")
                    copyField(path, label: "Copy document path", copied: copiedPath) {
                        UIPasteboard.general.string = path
                        copiedPath = true
                    }
                    help(copiedPath ? "Path copied." : "From the documents folder.").padding(.bottom, 16)
                }
                owner
                permissions(state.link)
                mcp(state.mcp)
                if case .document(let id) = target {
                    hidden(state.hiddenMedia ?? [], id: id, token: state.mediaToken)
                } else {
                    help("Individual document links keep their own access settings.").padding(.bottom, 16)
                }
            } else if unsent != nil {
                help("This document has not reached the server yet. Sharing and MCP access work once it has.")
            } else if problem == nil {
                help(target.folderPath == nil ? "Loading document access…" : "Loading folder access…")
            }
            if let problem {
                help(problem)
                if state == nil { Button("Retry") { Task { await load() } }.padding(.top, 8) }
            }
        }
        .task { if state == nil && unsent == nil { await load() } }
    }

    private var owner: some View {
        HStack(spacing: 10) {
            let color = Color(red: 72 / 255, green: 116 / 255, blue: 149 / 255)
            Text(String(name.prefix(1)).uppercased()).font(LD.font(14, .semibold)).foregroundStyle(color)
                .frame(width: 29, height: 29).background(color.opacity(0.13), in: Circle())
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(LD.font(15, .semibold))
                Text("Workspace owner").font(LD.font(13)).foregroundStyle(LD.muted)
            }
            Spacer(minLength: 0)
            Text("Always can edit").font(LD.font(13)).foregroundStyle(LD.muted)
        }
        .padding(.bottom, 24).overlay(alignment: .bottom) { rule }.padding(.bottom, 26)
    }

    private var rule: some View { LD.line.frame(height: 1) }

    private func field(_ label: String) -> some View {
        Text(label).font(LD.font(14, .medium)).frame(minHeight: 19).padding(.bottom, 8)
    }

    private func help(_ text: String) -> some View {
        Text(text).font(LD.font(13)).foregroundStyle(LD.muted).lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true).frame(minHeight: 20).padding(.top, 8)
    }

    private func copyField(_ text: String, label: String, copied: Bool, copy: @escaping () -> Void) -> some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal) {
                Text(text).font(LD.font(13)).foregroundStyle(LD.secondary).lineLimit(1).textSelection(.enabled)
            }.scrollIndicators(.hidden)
            Button(action: copy) {
                Glyph(copied ? "Check" : "Copy", 18).frame(width: 36, height: 36).contentShape(Rectangle())
            }.accessibilityLabel(label).foregroundStyle(LD.secondary)
        }
        .padding(.leading, 10).padding(.trailing, 7).frame(height: 46)
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(LD.line))
    }

    @ViewBuilder private func permissions(_ link: LinkAccess) -> some View {
        field("Link access")
        Menu {
            ForEach(Self.choices, id: \.0) { value, title in
                Button {
                    update(value)
                } label: {
                    if value == link.permission { Label(title, systemImage: "checkmark") } else { Text(title) }
                }
            }
        } label: {
            HStack(spacing: 8) {
                Glyph("GlobeSimple", 16).foregroundStyle(LD.accent)
                Text(Self.choices.first { $0.0 == link.permission }?.1 ?? link.permission)
                    .font(LD.font(14)).foregroundStyle(LD.text)
                Spacer()
                Glyph("CaretDown", 16).foregroundStyle(LD.muted)
            }
            .padding(.leading, 11).padding(.trailing, 15).frame(height: 42)
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(LD.line))
        }
        .disabled(busy).accessibilityLabel("Link access").accessibilityValue(link.permission)
        help(
            link.permission == "private"
                ? "This link is turned off." : "Anyone with this link can join. No account or email required.")
        if link.permission != "private", let url = link.shareUrl {
            field("Public URL").padding(.top, 17)
            copyField(url, label: "Copy sharing link", copied: copied) { copyLink(url) }.disabled(busy)
            HStack(spacing: 10) {
                Button {
                    update(link.permission, rotate: true)
                } label: {
                    HStack(spacing: 5) {
                        Glyph("ArrowCounterClockwise", 14)
                        Text("Replace link")
                    }
                    .foregroundStyle(LD.muted)
                }
                Spacer(minLength: 0)
                Button {
                    copyLink(url)
                } label: {
                    HStack(spacing: 8) {
                        Glyph(copied ? "Check" : "LinkSimple", 15)
                        Text(copied ? "Copied" : "Copy link")
                    }
                    .padding(.horizontal, 15).frame(height: 40)
                    .foregroundStyle(LD.primaryText).background(LD.primary, in: RoundedRectangle(cornerRadius: 6))
                }
            }
            .font(LD.font(14, .medium)).padding(.top, 23).disabled(busy)
            help("Replacing the link immediately revokes the previous one.")
        }
    }

    private func copyLink(_ value: String) {
        UIPasteboard.general.string = value
        copied = true
    }

    @ViewBuilder private func mcp(_ access: MCPAccess) -> some View {
        let allowed = access.mcpAllowed
        rule.padding(.top, 20)
        Button {
            changeMCP(!allowed)
        } label: {
            HStack {
                Text("Allow MCP").font(LD.font(14, .medium))
                Spacer()
                Capsule().fill(allowed ? LD.accent : LD.subtle)
                    .overlay(Capsule().strokeBorder(allowed ? LD.accent : LD.line))
                    .overlay(alignment: allowed ? .trailing : .leading) {
                        Circle().fill(allowed ? LD.surface : LD.muted).frame(width: 14, height: 14).padding(3)
                    }
                    .frame(width: 32, height: 20).opacity(access.mcpInherited ? 0.6 : 1)
            }.frame(minHeight: 32).contentShape(Rectangle())
        }
        .padding(.top, 12).disabled(busy || access.mcpInherited)
        .accessibilityValue(allowed ? "On" : "Off")
        let inherited =
            access.mcpDirect
            ? "Allowed here and by a folder. Turn off folder access first."
            : "Allowed by folder. Change access in the folder that allows MCP."
        let kind = target.folderPath == nil ? "document" : "folder"
        Text(access.mcpInherited ? inherited : "Let connected AI apps access this \(kind).")
            .font(LD.font(13)).foregroundStyle(LD.muted).lineSpacing(2).frame(minHeight: 20).padding(.top, 2)
    }

    @ViewBuilder private func hidden(_ items: [HiddenItem], id: String, token: String?) -> some View {
        if !items.isEmpty || !notice.isEmpty { rule.padding(.top, 20) }
        if !items.isEmpty {
            let paths = items.filter { $0.reason == "unapproved" }.map(\.path)
            HStack {
                Text("Hidden from link visitors")
                Spacer()
                if paths.count > 1 { Button("Show all") { approve(paths) }.disabled(busy) }
            }.font(LD.font(14, .medium)).frame(minHeight: 32).padding(.top, 12)
            help("People opening the link cannot see these files.").padding(.bottom, 8)
            rule
            ForEach(items, id: \.path) { item in
                HStack(alignment: .top, spacing: 12) {
                    HiddenThumbnail(api: api, directory: directory, id: id, token: token, item: item)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.path)
                        Text(
                            refused[item.path].map { "Not shown: " + HiddenItem.explanation($0) }
                                ?? HiddenItem.explanation(item.reason)
                        )
                        .font(LD.font(13)).foregroundStyle(LD.muted)
                        if item.reason == "unapproved" {
                            Button {
                                approve([item.path])
                            } label: {
                                HStack(spacing: 6) {
                                    Glyph("Eye", 16)
                                    Text("Show to link visitors")
                                }
                                .font(LD.font(14, .medium)).padding(.horizontal, 10).frame(height: 40)
                            }.disabled(busy)
                        }
                    }
                }.padding(.vertical, 10)
                rule
            }
        }
        if !notice.isEmpty { help(notice).padding(.bottom, 16) }
    }

    private func load() async {
        problem = nil
        do {
            if case .document(let id) = target, try await SyncStore(directory: directory).creating(id) {
                unsent = try await SyncSession.localDocuments(directory: directory).first { $0.id == id }?.path
                return
            }
            let value: ShareState = try await api.get(target.read)
            try Task.checkCancellation()
            try target.checkFolder(value.identity)
            state = value
        } catch { if !Task.isCancelled { problem = error.localizedDescription } }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        problem = nil
        Task {
            defer { busy = false }
            do {
                try await action()
                changed()
            } catch { problem = error.localizedDescription }
        }
    }

    private func update(_ permission: String, rotate: Bool = false) {
        guard rotate || state?.link.permission != permission else { return }
        struct Request: Encodable {
            let path, identity: String?
            let permission: String
            let rotate: Bool
        }
        copied = false
        perform {
            let request = Request(
                path: target.folderPath, identity: target.folderIdentity, permission: permission, rotate: rotate)
            let data = try await api.data(target.base + "/share", method: "POST", body: JSONEncoder().encode(request))
            state?.link = try JSONDecoder().decode(LinkAccess.self, from: data)
        }
    }

    private func changeMCP(_ allowed: Bool) {
        struct Request: Encodable {
            let path, identity: String?
            let allowed: Bool
        }
        perform {
            let request = Request(path: target.folderPath, identity: target.folderIdentity, allowed: allowed)
            let data = try await api.data(target.base + "/mcp", method: "POST", body: JSONEncoder().encode(request))
            state?.mcp = try JSONDecoder().decode(MCPAccess.self, from: data)
        }
    }

    private func approve(_ paths: [String]) {
        struct Result: Decodable {
            let shared: [String]
            let refused: [HiddenItem]
        }
        perform {
            let data = try await api.data(
                target.base + "/media/share", method: "POST",
                body: JSONEncoder().encode(["paths": paths]))
            let result = try JSONDecoder().decode(Result.self, from: data)
            let accepted = Set(result.shared)
            state?.hiddenMedia?.removeAll { accepted.contains($0.path) }
            for item in result.refused { refused[item.path] = item.reason }
            var messages = [String]()
            if !accepted.isEmpty {
                messages.append(
                    "Link visitors can now see " + (accepted.count == 1 ? "this file." : "\(accepted.count) files."))
            }
            if !result.refused.isEmpty {
                messages.append(
                    (result.refused.count == 1 ? "One file" : "\(result.refused.count) files")
                        + " could not be shown.")
            }
            notice = messages.joined(separator: " ")
        }
    }
}

private struct HiddenThumbnail: View {
    let api: API
    let directory: URL
    let id: String
    let token: String?
    let item: HiddenItem
    @State private var image: UIImage?

    private var csv: Bool { item.path.lowercased().hasSuffix(".csv") }
    private var available: Bool { ["unapproved", "hidden"].contains(item.reason) }
    private var video: Bool { ["mp4", "webm", "mov"].contains((item.path as NSString).pathExtension.lowercased()) }

    var body: some View {
        ZStack {
            LD.subtle
            if csv {
                Glyph("Table", 18).foregroundStyle(LD.muted)
            } else if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Glyph(available && video ? "VideoCamera" : "ImageBroken", 18).foregroundStyle(LD.muted)
            }
        }
        .frame(width: 40, height: 40).clipShape(RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(LD.line))
        .task {
            guard available, !video, !csv,
                let url = try? await EditorCache(directory: directory).media(
                    api: api, id: id, path: item.path, token: token),
                let original = UIImage(contentsOfFile: url.path)
            else { return }
            image = await original.byPreparingThumbnail(ofSize: CGSize(width: 120, height: 120))
        }
    }
}
