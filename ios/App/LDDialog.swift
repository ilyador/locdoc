import SwiftUI

// Animate presentation changes only. Editing, polling and measuring a
// dialog's content should never inherit the transition's timing.
enum PresentationMotion {
    static func animation(open: Bool, reduced: Bool) -> Animation? {
        guard !reduced else { return nil }
        return open
            ? .timingCurve(0.2, 0.8, 0.2, 1, duration: 0.21)
            : .timingCurve(0.4, 0, 0.6, 1, duration: 0.15)
    }

    static let panel = AnyTransition.asymmetric(
        insertion: .opacity.combined(with: .scale(scale: 0.975)).combined(with: .offset(y: 9)),
        removal: .opacity.combined(with: .scale(scale: 0.985)).combined(with: .offset(y: 5)))
}

private struct CoveredContent: ViewModifier {
    let covered: Bool
    @Environment(\.modalPresented) private var parentPresented
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.accessibilityReduceTransparency) private var opaque

    func body(content: Content) -> some View {
        content
            .animation(PresentationMotion.animation(open: covered, reduced: reduced)) { view in
                view.blur(radius: covered && !opaque ? 2 : 0)
            }
            .environment(\.modalPresented, parentPresented || covered)
            .allowsHitTesting(!covered)
            .accessibilityHidden(covered)
    }
}

private struct ModalHost<Item: Hashable, Panel: View>: ViewModifier {
    let item: Item?
    @ViewBuilder let panel: (Item) -> Panel
    @Environment(\.accessibilityReduceMotion) private var reduced

    func body(content: Content) -> some View {
        content.modifier(CoveredContent(covered: item != nil))
            .overlay {
                ZStack {
                    if let item {
                        panel(item).id(item)
                            .transition(reduced ? .identity : PresentationMotion.panel)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(item != nil)
                .animation(PresentationMotion.animation(open: item != nil, reduced: reduced), value: item)
            }
    }
}

extension View {
    func modal<Panel: View>(isPresented: Bool, @ViewBuilder panel: @escaping () -> Panel) -> some View {
        modal(isPresented ? true : nil) { _ in panel() }
    }

    func modal<Item: Hashable, Panel: View>(_ item: Item?, @ViewBuilder panel: @escaping (Item) -> Panel) -> some View {
        modifier(ModalHost(item: item, panel: panel))
    }
}

struct LDDialog<Content: View>: View {
    let title: String
    let close: (() -> Void)?
    @ViewBuilder let content: () -> Content
    @State private var height: CGFloat = 0
    @Environment(\.accessibilityReduceTransparency) private var opaque

    private var shadow: Color {
        Color(
            uiColor: UIColor { traits in
                traits.userInterfaceStyle == .dark
                    ? UIColor.black.withAlphaComponent(7 / 15)
                    : UIColor(red: 21 / 255, green: 33 / 255, blue: 49 / 255, alpha: 0.10)
            })
    }

    var body: some View {
        GeometryReader { frame in
            ZStack {
                Color(red: 24 / 255, green: 37 / 255, blue: 54 / 255).opacity(opaque ? 0.54 : 0.30)
                    // Keep the dim layer edge to edge as the card lifts.
                    .ignoresSafeArea().scaleEffect(1.15).onTapGesture { close?() }.accessibilityHidden(true)
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 20) {
                            Text(title).font(LD.font(24, .semibold)).tracking(-0.48)
                                .accessibilityAddTraits(.isHeader)
                            Spacer(minLength: 0)
                            if let close {
                                Button(action: close) {
                                    Glyph("X", 18).frame(width: 36, height: 36).contentShape(Rectangle())
                                }
                                .foregroundStyle(LD.secondary)
                                .accessibilityLabel("Close dialog")
                                .keyboardShortcut(.cancelAction)
                            }
                        }
                        .padding(.bottom, 12)
                        content()
                    }
                    .padding(frame.size.width > 760 ? 26 : 23)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        GeometryReader { body in
                            Color.clear.onChange(of: body.size.height, initial: true) { _, value in
                                height = value
                            }
                        })
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(
                    width: min(520, max(1, frame.size.width - 28)),
                    height: min(max(1, height), max(1, frame.size.height - 40))
                )
                .background(LD.surface, in: RoundedRectangle(cornerRadius: 12))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .shadow(color: shadow, radius: 35, y: 20)
                .opacity(height > 0 ? 1 : 0)
                .buttonStyle(.plain)
                .font(LD.font(14))
                .foregroundStyle(LD.text)
                .accessibilityAddTraits(.isModal)
                .accessibilityAction(.escape) { close?() }
            }
            .frame(width: frame.size.width, height: frame.size.height)
        }
    }
}
