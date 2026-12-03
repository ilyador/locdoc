import SwiftUI

private struct SyntaxReference: Decodable {
    struct Example: Decodable {
        let source: [String]
        let meaning: String

        var sample: AttributedString {
            var text = AttributedString()
            for (index, value) in source.enumerated() {
                var part = AttributedString(value)
                part.foregroundColor = index.isMultiple(of: 2) ? LD.text : LD.muted
                text.append(part)
            }
            return text
        }
    }

    struct Section: Decodable {
        let title: String
        let examples: [Example]
    }

    let summary: String
    let columns: [[Section]]

    static let all: [String: SyntaxReference] = {
        guard let url = Bundle.main.url(forResource: "SyntaxReference", withExtension: "json"),
            let data = try? Data(contentsOf: url),
            let references = try? JSONDecoder().decode([String: SyntaxReference].self, from: data)
        else { return [:] }
        return references
    }()
}

struct SyntaxHelp: View {
    let format: String
    let close: () -> Void

    private var kind: String {
        switch format {
        case "fountain", "ink": return format
        case "txt": return "text"
        default: return "markdown"
        }
    }

    private var title: String { (kind == "text" ? "Plain text" : kind.capitalized) + " syntax" }

    var body: some View {
        GeometryReader { frame in
            ZStack(alignment: .bottomTrailing) {
                Color.clear.contentShape(Rectangle()).onTapGesture(perform: close)
                let reference = SyntaxReference.all[kind]
                let width = min((reference?.columns.count ?? 1) > 1 ? 800 : 456, max(1, frame.size.width - 32))
                VStack(spacing: 0) {
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(title).font(LD.font(14, .semibold)).accessibilityAddTraits(.isHeader)
                            Text(reference?.summary ?? "The syntax reference is unavailable.")
                                .font(LD.font(12)).lineSpacing(1).foregroundStyle(LD.muted)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Button(action: close) {
                            Glyph("X", 16).frame(width: 40, height: 40).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).accessibilityLabel("Close syntax reference")
                        .keyboardShortcut(.cancelAction).padding(.vertical, -6)
                    }
                    .padding(.vertical, 9).padding(.leading, 14).padding(.trailing, 4)
                    LD.line.frame(height: 1)
                    if let reference {
                        ScrollView {
                            if width >= 682 && reference.columns.count == 2 {
                                HStack(alignment: .top, spacing: 20) {
                                    ForEach(reference.columns.indices, id: \.self) { index in
                                        column(reference.columns[index], width: (width - 50) / 2, narrow: false)
                                    }
                                }
                            } else {
                                column(reference.columns.flatMap { $0 }, width: width - 30, narrow: width < 442)
                            }
                        }
                        .contentMargins(.horizontal, 14, for: .scrollContent)
                        .contentMargins(.top, 2, for: .scrollContent)
                        .contentMargins(.bottom, 10, for: .scrollContent)
                        .scrollBounceBehavior(.basedOnSize)
                    }
                }
                .padding(1).frame(width: width, height: frame.size.height * 0.72)
                .foregroundStyle(LD.text).background(LD.surface)
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(LD.line))
                .shadow(color: LD.color(0x152131, 0).opacity(0.16), radius: 16, y: 12)
                .shadow(color: .black.opacity(0.10), radius: 3, y: 2)
                .padding(.trailing, 16).padding(.bottom, 37)
                .accessibilityAction(.escape, close)
            }
        }
    }

    private func column(_ sections: [SyntaxReference.Section], width: CGFloat, narrow: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(sections, id: \.title) { section in
                Text(section.title).font(LD.font(12, .semibold)).foregroundStyle(LD.muted)
                    .frame(minHeight: 18).padding(.top, 10).padding(.bottom, 2).accessibilityAddTraits(.isHeader)
                ForEach(section.examples.indices, id: \.self) { index in
                    let example = section.examples[index]
                    let code = Text(example.sample).font(.custom("JetBrainsMono-Regular", fixedSize: 12))
                        .lineSpacing(3).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .frame(minHeight: 19).padding(.horizontal, 6).padding(.vertical, 1)
                        .background(LD.subtle, in: RoundedRectangle(cornerRadius: 4))
                    let meaning = Text(example.meaning).font(LD.font(13)).foregroundStyle(LD.secondary)
                        .lineSpacing(2).frame(minHeight: 19).fixedSize(horizontal: false, vertical: true)
                    if narrow {
                        VStack(alignment: .leading, spacing: 2) {
                            code
                            meaning
                        }.padding(.vertical, 4)
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 14) {
                            code.frame(width: width * 0.52, alignment: .leading)
                            meaning
                        }.padding(.vertical, 3)
                    }
                }
            }
        }.frame(width: width, alignment: .leading)
    }
}
