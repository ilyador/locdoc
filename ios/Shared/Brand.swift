import SwiftUI
import WidgetKit

enum LD {
    static func color(_ light: Int, _ dark: Int) -> Color {
        Color(
            uiColor: UIColor { traits in
                let rgb = traits.userInterfaceStyle == .dark ? dark : light
                return UIColor(
                    red: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                    blue: CGFloat(rgb & 255) / 255, alpha: 1)
            })
    }
    static let surface = color(0xffffff, 0x222427)
    static let sidebar = color(0xf4f4f2, 0x1c1e21)
    static let subtle = color(0xf6f7f8, 0x2a2d31)
    static let line = color(0xe2e5e8, 0x3b4047)
    static let text = color(0x2b3036, 0xeeefef)
    static let muted = color(0x626b76, 0xafb7c2)
    static let secondary = color(0x4c5663, 0xc4cbd3)
    static let accent = color(0x315f7a, 0xacd2ec)
    static let soft = color(0xe7f0f7, 0x303f4d)
    static let primary = color(0xdcebf5, 0xc4dfee)
    static let primaryText = color(0x28475d, 0x243d50)
    static let warning = color(0x946800, 0xf2ce8f)

    static func font(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        let face =
            weight == .bold ? "Bold" : weight == .semibold ? "SemiBold" : weight == .medium ? "Medium" : "Regular"
        return .custom("IBMPlexSans-" + face, fixedSize: size)
    }
}

struct Glyph: View {
    let name: String
    let size: CGFloat
    init(_ name: String, _ size: CGFloat = 18) {
        self.name = name
        self.size = size
    }
    var body: some View {
        Image("ph-" + name).renderingMode(.template).resizable().frame(width: size, height: size).accessibilityHidden(
            true)
    }
}

struct BrandWordmark: View {
    var size: CGFloat = 28

    @ViewBuilder private var mark: some View {
        let image = Image("BrandMark").resizable()
        if #available(iOS 18.0, *) {
            image.widgetAccentedRenderingMode(.fullColor)
        } else {
            image
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            mark.frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: 5))
            (Text("locdoc") + Text(".").foregroundColor(LD.accent))
                .font(.custom("BebasNeue-Regular", fixedSize: size + 4)).tracking(-0.64)
        }.accessibilityElement(children: .ignore).accessibilityLabel("Locdoc")
    }
}
