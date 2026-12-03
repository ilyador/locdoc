import SwiftUI

extension EnvironmentValues {
    @Entry var keyboardVisible = false
}

// The installed phone layout places its status row against the physical
// bottom edge. Only the keyboard should shorten the editing area there.
struct PhoneLayout: ViewModifier {
    @State private var keyboardVisible = false

    func body(content: Content) -> some View {
        content
            .environment(\.keyboardVisible, keyboardVisible)
            .font(LD.font(15))
            .foregroundStyle(LD.text)
            .buttonStyle(.plain)
            .tint(LD.accent)
            .background(LD.surface.ignoresSafeArea())
            .ignoresSafeArea(.container, edges: .bottom)
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                keyboardVisible = true
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                keyboardVisible = false
            }
    }
}

struct WorkspaceFooter: View {
    @Environment(\.keyboardVisible) private var keyboardVisible

    var body: some View {
        if !keyboardVisible {
            HStack(spacing: 6) {
                Glyph("FileText", 15)
                Text("Local workspace")
                Spacer()
            }
            .font(LD.font(12)).foregroundStyle(LD.muted)
            .padding(.horizontal, 24).frame(height: 36)
            .overlay(alignment: .top) { LD.line.frame(height: 1) }
        }
    }
}
