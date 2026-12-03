import SwiftUI

struct EditorAppearance: View {
    @Binding var face: String
    @Binding var size: Int
    @Binding var height: Double
    @Binding var spacing: Double
    @Binding var width: Double
    @Binding var scroll: Bool
    let script: Bool
    let api: API
    let close: () -> Void
    @State private var query = ""
    @State private var installing: (id: UUID, family: String)?
    @State private var failure: String?
    @State private var tab = "Font"
    @AppStorage("theme") private var theme = "system"

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Appearance").font(LD.font(16, .semibold))
                Spacer()
                Button(action: close) { Glyph("X", 18).frame(width: 36, height: 36) }.accessibilityLabel(
                    "Close appearance")
            }.padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 4)
            HStack(spacing: 0) {
                ForEach(["Font", "Layout", "Theme"], id: \.self) { title in
                    Button {
                        tab = title
                    } label: {
                        Text(title).font(LD.font(14, tab == title ? .semibold : .regular))
                            .frame(maxWidth: .infinity).frame(height: 38)
                            .foregroundStyle(tab == title ? LD.accent : LD.muted)
                            .overlay(alignment: .bottom) { if tab == title { LD.accent.frame(height: 2) } }
                    }
                }
            }.padding(.horizontal, 16)
            LD.line.frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if tab == "Font" {
                        Text("Document font").padding(.bottom, -8)
                        Menu {
                            ForEach(families, id: \.self) { family in
                                Button(family) { face = family }
                            }
                        } label: {
                            HStack {
                                Text(face).font(LD.font(16))
                                Spacer()
                                Glyph("CaretDown", 16)
                            }
                            .padding(.leading, 12).padding(.trailing, 14).frame(height: 44)
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(LD.line))
                        }
                        slider(
                            "Text size", "\(size) px", Binding(get: { Double(size) }, set: { size = Int($0) }), 10...28,
                            1)
                        if api.token == nil { catalog }
                    } else if tab == "Layout" {
                        slider("Line height", String(format: "%.2f×", height), $height, 1.2...2.4, 0.05)
                        slider("Paragraph spacing", "\(Int((spacing * 100).rounded()))%", $spacing, 0...1, 0.05)
                        slider(
                            "Page width", width == 0 ? "Auto" : "\(Int(width)) px",
                            Binding(get: { width == 0 ? 890 : width }, set: { width = $0 }), 480...1400, 10)
                        Text("Maximum page width. Fits smaller screens automatically.").foregroundStyle(LD.muted)
                        Button("Reset size & spacing") {
                            size = 12
                            height = 1.85
                            spacing = 0.15
                            width = 0
                        }
                        .foregroundStyle(LD.accent)
                        Toggle("Scroll past end", isOn: $scroll)
                    } else {
                        Text("Auto follows your device and switches when its appearance changes.").foregroundStyle(
                            LD.muted)
                        HStack {
                            themeButton("system", "Auto", "Desktop")
                            themeButton("light", "Light", "Sun")
                            themeButton("dark", "Dark", "Moon")
                        }
                    }
                    if tab != "Theme" {
                        Text("For all \(script ? "Fountain" : "Markdown, Ink and plain text") files on this device.")
                            .font(LD.font(12)).foregroundStyle(LD.muted)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 16).padding(.trailing, 31).padding(
                    .vertical, 13)
            }
        }
        .font(LD.font(14)).foregroundStyle(LD.text).tint(LD.accent).buttonStyle(.plain)
        .background(LD.surface)
        .clipShape(UnevenRoundedRectangle(topLeadingRadius: 16, topTrailingRadius: 16))
        .overlay(
            UnevenRoundedRectangle(topLeadingRadius: 16, topTrailingRadius: 16).strokeBorder(LD.line, lineWidth: 1))
    }

    private var families: [String] {
        EditorFonts.families(api: api)
    }

    private func choose(_ family: String) {
        guard installing == nil else { return }
        failure = nil
        if families.contains(family) {
            face = family
            return
        }
        let search = query
        let previous = face
        let id = UUID()
        installing = (id, family)
        Task {
            defer { if installing?.id == id { installing = nil } }
            do {
                try await EditorFonts.install(family, api: api)
                guard installing?.id == id, query == search, face == previous else { return }
                face = family
                query = ""
            } catch {
                if installing?.id == id && query == search { failure = error.localizedDescription }
            }
        }
    }

    private var catalog: some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = EditorFonts.matching(search)
        return VStack(alignment: .leading, spacing: 8) {
            Text("Search Google Fonts")
            HStack {
                Glyph("MagnifyingGlass", 16)
                TextField("Search by name or style…", text: $query).font(LD.font(16))
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                    .onSubmit {
                        if let exact = matches.first(where: { $0.family.caseInsensitiveCompare(search) == .orderedSame }
                        ) {
                            choose(exact.family)
                        }
                    }
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Glyph("X", 16)
                    }.accessibilityLabel("Clear search")
                }
            }.padding(.horizontal, 10).frame(height: 44)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(LD.line))
            if let failure { Text(failure).foregroundStyle(LD.warning) }
            if !search.isEmpty {
                ScrollView {
                    VStack(spacing: 0) {
                        if matches.isEmpty {
                            Text("No matching fonts. Try another name or style.").foregroundStyle(LD.muted).padding(12)
                        }
                        ForEach(matches) { item in
                            if item.id != matches.first?.id { LD.line.frame(height: 1) }
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.family).font(LD.font(14, .semibold))
                                    Text(item.category).font(LD.font(12)).foregroundStyle(LD.muted)
                                }
                                Spacer()
                                let action = families.contains(item.family) ? "Use" : "Install"
                                Button(installing?.family == item.family ? "Installing…" : action) {
                                    choose(item.family)
                                }
                                .accessibilityLabel("\(action) \(item.family)")
                                .disabled(installing != nil).foregroundStyle(LD.accent)
                            }.padding(12)
                        }
                    }
                }.frame(height: min(230, CGFloat(max(1, matches.count)) * 62))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(LD.line))
            }
            Text(
                "Search \(EditorFonts.catalog.count) Google Fonts families. Installed fonts are saved and served locally."
            )
            .font(LD.font(12)).foregroundStyle(LD.muted)
        }
        .onChange(of: query) { failure = nil }
        .onDisappear { installing = nil }
    }

    private func slider(
        _ title: String, _ value: String, _ binding: Binding<Double>, _ range: ClosedRange<Double>, _ step: Double
    ) -> some View {
        VStack(spacing: 2) {
            HStack {
                Text(title).font(LD.font(14, .medium))
                Spacer()
                Text(value).foregroundStyle(LD.muted)
            }
            AppearanceSlider(value: binding, range: range, step: step)
                .frame(height: 44).accessibilityLabel(title).accessibilityValue(value)
        }
    }

    private func themeButton(_ key: String, _ title: String, _ icon: String) -> some View {
        Button {
            theme = key
        } label: {
            HStack {
                Glyph(icon, 18)
                Text(title)
            }.frame(maxWidth: .infinity).frame(height: 42)
                .background(theme == key ? LD.soft : LD.surface, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(LD.line))
        }
    }
}

// Keep native tracking, VoiceOver and scroll arbitration while matching the
// writing controls' small round thumb and eight-point rail.
private struct AppearanceSlider: UIViewRepresentable {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    @Environment(\.colorScheme) private var scheme

    final class Control: UISlider {
        var changed: ((Int) -> Void)?
        var scheme: ColorScheme?
        override func trackRect(forBounds bounds: CGRect) -> CGRect {
            CGRect(x: 0, y: bounds.midY - 4, width: bounds.width, height: 8)
        }
        override func accessibilityIncrement() { adjust(value + 1) }
        override func accessibilityDecrement() { adjust(value - 1) }
        private func adjust(_ newValue: Float) {
            value = newValue
            sendActions(for: .valueChanged)
        }
    }

    func makeUIView(context: Context) -> Control {
        let slider = Control()
        slider.addAction(
            UIAction { [weak slider] _ in
                guard let slider else { return }
                slider.value = slider.value.rounded()
                slider.changed?(Int(slider.value))
            }, for: .valueChanged)
        return slider
    }

    func updateUIView(_ slider: Control, context: Context) {
        slider.maximumValue = Float(((range.upperBound - range.lowerBound) / step).rounded())
        slider.value = Float(((value - range.lowerBound) / step).rounded())
        slider.changed = { value = min(range.upperBound, range.lowerBound + Double($0) * step) }
        guard slider.scheme != scheme else { return }
        slider.scheme = scheme
        let traits = UITraitCollection(userInterfaceStyle: scheme == .dark ? .dark : .light)
        let accent = UIColor(LD.accent).resolvedColor(with: traits)
        func pill(_ diameter: CGFloat, fill: UIColor, edge: UIColor? = nil) -> UIImage {
            let size = CGSize(width: diameter, height: diameter)
            return UIGraphicsImageRenderer(size: size).image { _ in
                let bounds = CGRect(origin: .zero, size: size)
                fill.setFill()
                UIBezierPath(ovalIn: bounds).fill()
                if let edge {
                    edge.setStroke()
                    UIBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5)).stroke()
                }
            }
        }
        let cap = UIEdgeInsets(top: 3, left: 3, bottom: 3, right: 3)
        let track = pill(
            8, fill: UIColor(white: scheme == .dark ? 0.23 : 0.94, alpha: 1),
            edge: UIColor(white: scheme == .dark ? 0.42 : 0.68, alpha: 1))
        slider.setMaximumTrackImage(track.resizableImage(withCapInsets: cap), for: .normal)
        slider.setMinimumTrackImage(pill(8, fill: accent).resizableImage(withCapInsets: cap), for: .normal)
        slider.setThumbImage(pill(16, fill: accent), for: .normal)
    }
}
