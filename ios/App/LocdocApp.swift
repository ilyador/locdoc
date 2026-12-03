import SwiftUI

@main struct LocdocApp: App {
    @State private var library = Library()
    @AppStorage("theme") private var theme = "system"

    var body: some Scene {
        WindowGroup {
            Group {
                if let space = library.spaces.first {
                    Browser(space: space).id(library.generation)
                } else {
                    Welcome()
                }
            }
            .modal(library.incoming) { address in
                Connect(address: address) { library.incoming = nil }
            }
            .onOpenURL { library.open($0) }
            .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                if let url = activity.webpageURL { library.open(url) }
            }
            .environment(library)
            .modifier(PhoneLayout())
            .preferredColorScheme(theme == "dark" ? .dark : theme == "light" ? .light : nil)
            .problem($library.problem)
        }
    }
}

extension View {
    func problem(_ message: Binding<String?>) -> some View {
        alert(
            "locdoc",
            isPresented: Binding(
                get: { message.wrappedValue != nil },
                set: { if !$0 { message.wrappedValue = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(message.wrappedValue ?? "")
        }
    }

    func primaryAction(height: CGFloat = 40) -> some View {
        font(LD.font(14, .medium)).padding(.horizontal, 15).frame(height: height)
            .foregroundStyle(LD.primaryText).background(LD.primary, in: RoundedRectangle(cornerRadius: 6))
    }
}

struct Welcome: View {
    @State private var drawer = false
    @State private var login = false

    var body: some View {
        Drawer(open: $drawer) {
            VStack(spacing: 0) {
                PageHeader(title: "Your workspace", modified: nil, drawer: $drawer) { EmptyView() }
                ViewThatFits(in: .vertical) {
                    message
                    ScrollView { message }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                WorkspaceFooter()
            }
            .background { DrawerEdge() }
        } sidebar: { _ in
            WelcomeSidebar(
                close: { drawer = false },
                login: {
                    drawer = false
                    login = true
                })
        }
        .modal(isPresented: login) { Connect { login = false } }
        .buttonStyle(.plain).foregroundStyle(LD.text)
    }

    private var message: some View {
        VStack(spacing: 0) {
            Glyph("Files", 32).foregroundStyle(LD.accent).frame(width: 62, height: 62)
                .background(LD.soft, in: RoundedRectangle(cornerRadius: 15))
            VStack(spacing: 0) {
                Text("Your words.").frame(height: 38)
                Text("Your own space.").frame(height: 38)
            }
            .font(.custom("JetBrainsMono-Bold", fixedSize: 32)).tracking(-0.64)
            .padding(.top, 23)
            Text("Open your local workspace with the owner API key stored on this computer.")
                .font(LD.font(15)).lineSpacing(8).foregroundStyle(LD.muted)
                .padding(.top, 24).padding(.bottom, 30)
            Button {
                login = true
            } label: {
                HStack(spacing: 8) {
                    Text("Open workspace")
                    Glyph("ArrowUpRight", 17)
                }.font(LD.font(14, .medium))
                    .frame(width: 161, height: 44).foregroundStyle(LD.primaryText)
                    .background(LD.primary, in: RoundedRectangle(cornerRadius: 6))
            }
            Text("npm run owner").font(.custom("JetBrainsMono-Regular", fixedSize: 13))
                .foregroundStyle(LD.muted).padding(.top, 21)
        }
        .multilineTextAlignment(.center).padding(.horizontal, 30).padding(.top, 50).padding(.bottom, 52)
    }
}

struct Connect: View {
    let close: () -> Void
    @State private var address: Address?

    init(address: Address? = nil, close: @escaping () -> Void) {
        _address = State(initialValue: address)
        self.close = close
    }
    @Environment(Library.self) private var library
    @State private var key = ""
    @State private var name = ""
    @State private var problem: String?
    @State private var busy = false
    @FocusState private var focused: Bool

    private var link: Address? {
        if let address { return address }
        guard let address = try? Address(key), address.token != nil else { return nil }
        return address
    }

    var body: some View {
        LDDialog(
            title: link == nil ? "Open your workspace" : "What should we call you?",
            close: link == nil ? { if !busy { close() } } : nil
        ) {
            if link == nil {
                Text(
                    "Enter your owner API key. It’s stored in \(Text(".locdoc/owner.key").font(.custom("JetBrainsMono-Regular", fixedSize: 13))) on the computer running Locdoc."
                )
                .font(LD.font(15)).lineSpacing(5).fixedSize(horizontal: false, vertical: true).foregroundStyle(LD.muted)
                .padding(.bottom, 23)
                Text("Owner API key").font(LD.font(14, .medium)).padding(.bottom, 9)
                SecureField("", text: Binding(get: { key }, set: { if !busy { key = $0 } })).accessibilityLabel(
                    "Owner API key"
                )
                .accessibilityHint("You can also paste a Locdoc share link.")
                .focused($focused).onSubmit(submit).modifier(InputBorder(focused: focused))
                Text("This iPhone will remember your owner session.")
                    .font(LD.font(13)).foregroundStyle(LD.muted).padding(.top, 9)
            } else {
                Text("Your name").font(LD.font(14, .medium)).padding(.bottom, 9)
                TextField("", text: Binding(get: { name }, set: { if !busy { name = $0 } })).accessibilityLabel(
                    "Your name"
                ).textContentType(.nickname)
                    .focused($focused).onSubmit(submit).modifier(InputBorder(focused: focused))
                Text("Shown beside your cursor and comments.")
                    .font(LD.font(13)).foregroundStyle(LD.muted).padding(.top, 9)
            }
            if let problem { Text(problem).foregroundStyle(LD.warning).padding(.top, 8) }
            HStack {
                if link != nil {
                    Button("Owner login") {
                        address = nil
                        key = ""
                        problem = nil
                    }.foregroundStyle(LD.accent).disabled(busy)
                }
                Spacer()
                Button(action: submit) {
                    Text(busy ? "Opening…" : link == nil ? "Open workspace" : "Continue").primaryAction()
                }.disabled(unavailable).opacity(unavailable ? 0.65 : 1)
            }.padding(.top, 23)
        }
        .onAppear { focused = true }
        .onChange(of: link) { _, _ in focused = true }
    }

    private var unavailable: Bool {
        busy || (link == nil && key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            || (link != nil && !(1...60).contains(name.trimmingCharacters(in: .whitespacesAndNewlines).utf16.count))
    }

    private func submit() {
        guard !unavailable else { return }
        let address = link
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if address == nil && value.contains("://") {
            problem = "Enter a valid Locdoc share link or your owner API key."
            return
        }
        busy = true
        Task {
            defer { busy = false }
            do {
                let target = try address ?? Address(Address.workspace)
                try await library.connect(
                    target, key: value, name: name.trimmingCharacters(in: .whitespacesAndNewlines))
                close()
            } catch is CancellationError { return } catch { problem = error.localizedDescription }
        }
    }
}

struct InputBorder: ViewModifier {
    let focused: Bool
    func body(content: Content) -> some View {
        content.font(LD.font(16)).padding(.horizontal, 11).frame(height: 44)
            .overlay(
                RoundedRectangle(cornerRadius: 6).strokeBorder(
                    focused ? LD.accent : LD.line, lineWidth: focused ? 2 : 1))
    }
}
