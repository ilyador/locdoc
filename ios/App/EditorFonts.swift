import CoreText
import Observation
import UIKit

@MainActor @Observable final class EditorFonts {
    struct Family: Decodable, Identifiable {
        let family: String
        let category: String
        var id: String { family }
    }

    static let catalog: [Family] = {
        struct Catalog: Decodable { let fonts: [Family] }
        guard let url = Bundle.main.url(forResource: "font-catalog", withExtension: "json"),
            let data = try? Data(contentsOf: url)
        else { return [] }
        return (try? JSONDecoder().decode(Catalog.self, from: data).fonts) ?? []
    }()

    static func matching(_ search: String) -> [Family] {
        guard !search.isEmpty else { return [] }
        let query = search.lowercased()
        let terms = query.split(whereSeparator: \.isWhitespace)
        // The catalog is already alphabetical. Prefer prefix matches
        // without sorting every matching family on each keystroke.
        var prefix = [Family]()
        var other = [Family]()
        for item in catalog {
            let name = item.family.lowercased()
            if name.hasPrefix(query) {
                prefix.append(item)
                if prefix.count == 6 { break }
            } else if other.count < 6 {
                let label = name + " " + item.category.lowercased()
                if terms.allSatisfy({ label.contains($0) }) { other.append(item) }
            }
        }
        return Array((prefix + other).prefix(6))
    }

    static let bundled = [
        "JetBrains Mono", "Courier Prime", "IBM Plex Sans", "DM Sans", "Lora", "Georgia", "monospace",
    ]
    private static let shared = EditorFonts()
    private var libraries = [URL: FontLibrary.Families]()
    private var refreshing = [URL: Task<Void, Error>]()
    private var checked = [URL: ContinuousClock.Instant]()

    static func families(api: API) -> [String] {
        bundled + (shared.libraries[api.origin] ?? [:]).keys.filter { !bundled.contains($0) }.sorted()
    }

    static func faces(_ family: String, api: API) -> [FontLibrary.Face] {
        bundled.contains(family) ? [] : shared.libraries[api.origin]?[family] ?? []
    }

    static func refresh(api: API) async throws {
        let key = api.origin
        if let task = shared.refreshing[key] { return try await task.value }
        if let last = shared.checked[key], last.duration(to: .now) < .seconds(60) { return }
        let task = Task {
            defer { shared.refreshing[key] = nil }
            let library = FontLibrary(origin: key)
            if shared.libraries[key] == nil { shared.libraries[key] = await library.cached() }
            let next = try await library.refresh(api: api)
            if next != shared.libraries[key] { shared.libraries[key] = next }
            shared.checked[key] = .now
        }
        shared.refreshing[key] = task
        try await task.value
    }

    static func install(_ family: String, api: API) async throws {
        _ = try await api.data("/api/fonts", method: "POST", body: JSONEncoder().encode(["family": family]))
        // A refresh started before the installation may still have the old list.
        _ = try? await shared.refreshing[api.origin]?.value
        shared.checked[api.origin] = nil
        try await refresh(api: api)
        guard families(api: api).contains(family) else { throw SyncFailure("The installed font is unavailable.") }
    }

    private struct Style: Hashable {
        let family: String
        let faces: [FontLibrary.Face]
        let traits: UInt32
    }
    private static var descriptors = [Style: CTFontDescriptor]()

    static func font(
        _ family: String, faces: [FontLibrary.Face], size: CGFloat,
        traits: UIFontDescriptor.SymbolicTraits = []
    ) -> UIFont {
        let key = Style(family: family, faces: faces, traits: traits.rawValue)
        if let descriptor = descriptors[key] {
            return CTFontCreateWithFontDescriptor(descriptor, size, nil) as UIFont
        }
        let weight = traits.contains(.traitBold) ? 700 : 400
        var stack = FontLibrary.Face.matching(faces, weight: weight).compactMap {
            FontLibrary.Face.descriptor($0, weight: weight)
        }
        if stack.isEmpty {
            let name =
                [
                    "JetBrains Mono": "JetBrainsMono-Regular", "Courier Prime": "CourierPrime-Regular",
                    "IBM Plex Sans": "IBMPlexSans-Regular", "DM Sans": "DMSans9pt-Regular",
                    "Lora": "Lora-Regular", "Georgia": "Georgia", "monospace": "Menlo-Regular",
                ][family] ?? "JetBrainsMono-Regular"
            let body = UIFont(name: name, size: size) ?? UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
            let styled = traits.isEmpty ? nil : body.fontDescriptor.withSymbolicTraits(traits)
            stack.append((styled ?? body.fontDescriptor) as CTFontDescriptor)
        }
        let primary = stack.removeFirst()
        if let partner = hebrew(family, weight: weight) { stack.append(partner) }
        let descriptor = CTFontDescriptorCreateCopyWithAttributes(
            primary, [kCTFontCascadeListAttribute: stack] as CFDictionary)
        if descriptors.count >= 48 { descriptors.removeAll() }
        descriptors[key] = descriptor
        return CTFontCreateWithFontDescriptor(descriptor, size, nil) as UIFont
    }

    private static func hebrew(_ family: String, weight: Int) -> CTFontDescriptor? {
        let category = bundled.contains(family) ? nil : catalog.first { $0.family == family }?.category
        let partner: String
        if ["JetBrains Mono", "monospace"].contains(family) || category == "Monospace" {
            let name = weight == 700 ? "CascadiaMono-Bold" : "CascadiaMono-Regular"
            return CTFontDescriptorCreateWithNameAndSize(name as CFString, 0)
        } else if family == "Courier Prime" {
            partner = "cousine"
        } else if family == "DM Sans" {
            partner = "miriam-libre"
        } else if ["Lora", "Georgia", "Asul"].contains(family) || category == "Serif" {
            partner = "frank-ruhl-libre"
        } else if weight == 400 {
            return CTFontDescriptorCreateWithNameAndSize("IBMPlexSansHebrew-Regular" as CFString, 0)
        } else {
            partner = "ibm-plex-sans-hebrew"
        }
        guard let file = Bundle.main.url(forResource: "\(partner)-hebrew-\(weight)-normal", withExtension: "woff2")
        else { return nil }
        return FontLibrary.Face.descriptor(file, weight: weight)
    }
}
