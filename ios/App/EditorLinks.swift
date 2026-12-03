import CryptoKit
import Foundation
import SwiftUI

enum EditorLink: Equatable {
    case document(String)
    case web(URL)

    static func destination(_ entry: Entry) -> String? {
        if entry.workspacePathHash != nil || entry.url?.contains("?doc=") == true { return entry.url }
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "&%|?#<>")
        allowed.insert(charactersIn: " ")
        return entry.path.addingPercentEncoding(withAllowedCharacters: allowed).map { "/" + $0 }
    }

    static func pastedPath(_ value: String, from path: String, entries: [Entry]) -> String? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf16.count <= 4096, text.rangeOfCharacter(from: .newlines) == nil else { return nil }
        let root = text.hasPrefix("/") ? String(text.dropFirst()) : text
        let entry: Entry?
        if let direct = entries.first(where: { !$0.folder && $0.path == root }) {
            entry = direct
        } else if case .document(let id) = resolve(text, from: path, entries: entries) {
            entry = entries.first { $0.id == id }
        } else {
            return nil
        }
        guard let entry, entry.workspacePathHash == nil, entry.url?.contains("?doc=") != true,
            let target = destination(entry)
        else { return nil }
        return target.rangeOfCharacter(from: CharacterSet(charactersIn: " ()")) == nil ? target : "<" + target + ">"
    }

    static func resolve(_ value: String, from source: String, entries: [Entry]) -> EditorLink? {
        var value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("<"), value.hasSuffix(">") { value = String(value.dropFirst().dropLast()) }
        let target = value.hasPrefix("www.") ? "https://" + value : value
        if let url = URL(string: target), let scheme = url.scheme {
            guard ["http", "https"].contains(scheme.lowercased()), url.host != nil,
                url.user == nil, url.password == nil
            else { return nil }
            if let id = entries.first(where: { $0.url == target })?.id { return .document(id) }
            return .web(url)
        }
        guard let path = target.removingPercentEncoding, !path.hasPrefix("//"), !path.contains("\\") else { return nil }
        let rooted = path.hasPrefix("/")
        var parts = rooted ? [] : Array(source.split(separator: "/").dropLast())
        for component in path.split(separator: "/") {
            if component == ".." {
                guard parts.popLast() != nil else { return nil }
            } else if component != "." {
                parts.append(component)
            }
        }
        let resolved = parts.joined(separator: "/")
        let digest = SHA256.hash(data: Data(resolved.utf8)).map { String(format: "%02x", $0) }.joined()
        for entry in entries where !entry.folder {
            let matches =
                rooted
                ? entry.workspacePathHash.map { $0 == digest }
                    ?? (entry.url?.contains("?doc=") != true && entry.path == resolved)
                : entry.path == resolved
            if matches, let id = entry.id { return .document(id) }
        }
        return nil
    }
}

struct EditorLinkPicker: View {
    let entries: [Entry]
    let insert: (String, String) -> Void
    let close: () -> Void
    @State private var query = ""
    @FocusState private var focus: Bool

    private var matches: [Entry] {
        let search = query.hasPrefix("/") ? String(query.dropFirst()) : query
        return Array(
            entries.lazy.filter {
                !$0.folder
                    && (search.isEmpty || $0.path.localizedCaseInsensitiveContains(search)
                        || $0.label.localizedCaseInsensitiveContains(search))
            }
            .prefix(20))
    }

    var body: some View {
        LDDialog(title: "Insert link", close: close) {
            let matches = self.matches
            HStack {
                Glyph("MagnifyingGlass", 16)
                TextField("Search documents or paste a URL…", text: $query)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().focused($focus).font(LD.font(16))
                    .onSubmit {
                        if case .web(let url) = EditorLink.resolve(query, from: "", entries: []) {
                            insert(url.host ?? query, url.absoluteString)
                        } else if let first = matches.first, let target = EditorLink.destination(first) {
                            insert(first.label, target)
                        }
                    }
            }.padding(10).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(LD.line))
            if case .web(let url) = EditorLink.resolve(query, from: "", entries: []) {
                result(url.host ?? query, url.absoluteString, "LinkSimple", "ArrowUpRight", true) {
                    insert(url.host ?? query, url.absoluteString)
                }
            } else if matches.isEmpty {
                Text("No matching documents. You can also paste an HTTP or HTTPS URL.")
                    .foregroundStyle(LD.muted).padding(.top, 12)
            } else {
                ForEach(matches, id: \.path) { entry in
                    let title =
                        entry.title ?? ((entry.path as NSString).lastPathComponent as NSString).deletingPathExtension
                    result(
                        title, entry.path, "FileText", entry.shared ? nil : "LockSimple",
                        entry.path == matches.first?.path
                    ) {
                        if let target = EditorLink.destination(entry) { insert(title, target) }
                    }
                }
            }
        }
        .onAppear { focus = true }
    }

    private func result(
        _ title: String, _ detail: String, _ icon: String, _ trailing: String?, _ active: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Glyph(icon, 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(LD.font(16, .medium))
                    Text(detail).font(LD.font(13)).foregroundStyle(LD.muted)
                }.lineLimit(1)
                Spacer()
                if let trailing { Glyph(trailing, 14) }
            }.padding(10).background(active ? LD.soft : LD.surface, in: RoundedRectangle(cornerRadius: 6))
        }.padding(.top, 6)
    }
}

struct EditorTable: View {
    let close: () -> Void
    let insert: (Int, Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Insert table").font(LD.font(15, .semibold))
                Spacer()
                Button(action: close) { Glyph("X", 16).frame(width: 24, height: 24) }.accessibilityLabel("Close")
            }
            Text("3 columns × 3 rows").font(LD.font(14)).foregroundStyle(LD.secondary)
            Grid(horizontalSpacing: 4, verticalSpacing: 4) {
                ForEach(1...6, id: \.self) { row in
                    GridRow {
                        ForEach(1...8, id: \.self) { column in
                            let active = row <= 3 && column <= 3
                            Button {
                                insert(row, column)
                            } label: {
                                RoundedRectangle(cornerRadius: 3).fill(active ? LD.primary : LD.subtle).frame(
                                    height: 25
                                )
                                .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(active ? LD.accent : LD.line))
                            }.accessibilityLabel("\(row) rows, \(column) columns")
                        }
                    }
                }
            }
            Text("Tap a cell to choose the size.").font(LD.font(12)).foregroundStyle(LD.muted)
        }.padding(16).frame(width: 266).foregroundStyle(LD.text).buttonStyle(.plain)
            .background(LD.surface, in: RoundedRectangle(cornerRadius: 8))
            .shadow(color: .black.opacity(0.16), radius: 17, y: 8)
    }
}

struct EditorLinkTarget {
    let raw: String
    let label: String
    let point: CGPoint
}

struct EditorLinkCard: View {
    let target: EditorLinkTarget
    let path: String
    let document: String
    let entries: [Entry]
    let api: API
    let openDocument: (String) -> Void
    let close: () -> Void
    @Environment(\.openURL) private var openURL
    @State private var preview: Preview?
    @State private var loading = true
    @State private var height: CGFloat = 160

    private struct Preview: Decodable {
        let kind: String
        let id: String?
        let site, title, description: String
    }

    private var destination: EditorLink? {
        if let preview, preview.kind == "document", let id = preview.id, entries.contains(where: { $0.id == id }) {
            return .document(id)
        }
        return EditorLink.resolve(target.raw, from: path, entries: entries)
    }

    private var entry: Entry? {
        guard case .document(let id) = destination else { return nil }
        return entries.first { $0.id == id }
    }

    private var url: URL? {
        if case .web(let url) = destination { return url }
        return entry?.url.flatMap { URL(string: $0, relativeTo: api.origin)?.absoluteURL }
    }

    var body: some View {
        GeometryReader { area in
            let width = min(340, max(1, area.size.width - 32))
            let x = max(16, min(target.point.x, area.size.width - width - 16))
            let y = max(8, min(target.point.y + 12, area.size.height - height - 8))
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    Glyph(entry == nil ? "GlobeSimple" : "FileText", 15)
                    Text(preview?.site ?? (entry == nil ? url?.host ?? "Link" : "Locdoc")).lineLimit(1)
                }.font(LD.font(12)).foregroundStyle(LD.muted)
                Button {
                    close()
                    switch destination {
                    case .document(let id): openDocument(id)
                    case .web(let url): openURL(url)
                    case nil: break
                    }
                } label: {
                    HStack(alignment: .top, spacing: 12) {
                        Text(preview?.title ?? entry?.label ?? target.label).lineLimit(3)
                            .font(LD.font(16, .semibold)).foregroundStyle(LD.text)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Glyph("ArrowUpRight", 17).foregroundStyle(LD.muted)
                    }
                }.disabled(destination == nil)
                if let detail {
                    Text(detail).lineLimit(3).font(LD.font(14)).foregroundStyle(LD.secondary)
                }
            }
            .padding(.vertical, 18).padding(.horizontal, 20).frame(width: width, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .background(LD.surface, in: RoundedRectangle(cornerRadius: 12))
            .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
            .background(
                GeometryReader { geo in
                    Color.clear.onChange(of: geo.size.height, initial: true) { _, next in height = next }
                }
            )
            .buttonStyle(.plain)
            .contextMenu { Button("Copy link") { UIPasteboard.general.string = target.raw } }
            .accessibilityAction(.escape, close)
            .offset(x: x, y: y)
        }
        .task {
            defer { loading = false }
            guard let url else { return }
            var query = URLComponents()
            query.queryItems = [URLQueryItem(name: "url", value: url.absoluteString)]
            guard let encoded = query.percentEncodedQuery else { return }
            preview = try? await api.get("/api/docs/\(document)/link-preview?" + encoded)
        }
    }

    private var detail: String? {
        if destination == nil { return "This document is unavailable." }
        if let preview { return preview.description.isEmpty ? nil : preview.description }
        if let entry { return entry.path }
        return loading ? "Loading preview…" : "Preview unavailable. Open the link above."
    }
}
