import SwiftUI

// Only the system's left-edge recognizer competes with the editor. A drag
// elsewhere stays entirely with the text view, table or scroll view.
struct DrawerDrag {
    let width: CGFloat
    var changed: (CGFloat) -> Void
    var finished: (Bool) -> Void

    func fraction(_ distance: CGFloat) -> CGFloat {
        min(1, max(0, distance / width))
    }

    func opens(distance: CGFloat, velocity: CGFloat) -> Bool {
        fraction(distance + velocity * 0.18) >= 0.5
    }
}

extension EnvironmentValues {
    @Entry var drawerDrag: DrawerDrag? = nil
    @Entry var modalPresented = false
}

// Place this inside the page, below its modal layer. A presented modal
// removes the gesture from the environment, even when it belongs to a parent.
struct DrawerEdge: UIViewRepresentable {
    @Environment(\.drawerDrag) private var drag

    @Environment(\.modalPresented) private var blocked

    func makeUIView(context: Context) -> Anchor { Anchor() }

    func updateUIView(_ view: Anchor, context: Context) {
        view.drag = blocked ? nil : drag
        view.pan.isEnabled = view.drag != nil
    }

    static func dismantleUIView(_ view: Anchor, coordinator: ()) {
        view.pan.view?.removeGestureRecognizer(view.pan)
    }

    final class Anchor: UIView, UIGestureRecognizerDelegate {
        var drag: DrawerDrag?
        private var active: DrawerDrag?
        lazy var pan: UIScreenEdgePanGestureRecognizer = {
            let gesture = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(trackEdge(_:)))
            gesture.edges = .left
            gesture.delegate = self
            return gesture
        }()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            pan.view?.removeGestureRecognizer(pan)
            window?.addGestureRecognizer(pan)
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === pan else { return super.gestureRecognizerShouldBegin(gestureRecognizer) }
            let velocity = pan.velocity(in: window)
            let direction = velocity == .zero ? pan.translation(in: window) : velocity
            return drag != nil && window?.rootViewController?.presentedViewController == nil
                && direction.x > abs(direction.y)
        }

        @objc private func trackEdge(_ gesture: UIScreenEdgePanGestureRecognizer) {
            let distance = gesture.translation(in: window).x
            switch gesture.state {
            case .began:
                active = drag
                window?.endEditing(true)
                active?.changed(distance)
            case .changed:
                active?.changed(distance)
            case .ended:
                if let active {
                    active.finished(active.opens(distance: distance, velocity: gesture.velocity(in: window).x))
                }
                active = nil
            case .cancelled, .failed:
                active?.finished(false)
                active = nil
            default: break
            }
        }
    }
}

struct Drawer<Page: View, Sidebar: View>: View {
    @Binding var open: Bool
    @ViewBuilder let page: () -> Page
    @ViewBuilder let sidebar: (Bool) -> Sidebar
    @State private var distance: CGFloat?
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.accessibilityReduceTransparency) private var opaque

    var body: some View {
        GeometryReader { proxy in
            let width = min(290, max(1, proxy.size.width - 40))
            let drag = DrawerDrag(width: width, changed: { distance = $0 }) { show in
                withAnimation(PresentationMotion.animation(open: show, reduced: reduced)) {
                    distance = nil
                    open = show
                }
            }
            let progress = open ? 1 : drag.fraction(distance ?? 0)
            ZStack(alignment: .leading) {
                page()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .environment(\.drawerDrag, open ? nil : drag)
                    .blur(radius: opaque ? 0 : progress * 2)
                    .allowsHitTesting(!open).accessibilityHidden(open)
                Color(red: 24 / 255, green: 37 / 255, blue: 54 / 255)
                    .ignoresSafeArea().opacity(Double(progress) * (opaque ? 0.54 : 1 / 3))
                    .onTapGesture { open = false }.allowsHitTesting(open).accessibilityHidden(true)
                VStack(spacing: 0) { sidebar(open || distance != nil) }
                    .frame(width: width - 1).frame(maxHeight: .infinity)
                    .background(LD.sidebar.ignoresSafeArea())
                    .padding(.trailing, 1)
                    .overlay(alignment: .trailing) { LD.line.frame(width: 1).ignoresSafeArea() }
                    .offset(x: (progress - 1) * width)
                    .buttonStyle(.plain).foregroundStyle(LD.text).font(LD.font(15))
                    .allowsHitTesting(open).accessibilityHidden(!open)
                    .accessibilityAction(.escape) { open = false }
            }
            .animation(PresentationMotion.animation(open: open, reduced: reduced), value: open)
        }
        .onChange(of: open) { _, shown in
            if shown {
                UIApplication.shared.sendAction(
                    #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            }
        }
    }
}
