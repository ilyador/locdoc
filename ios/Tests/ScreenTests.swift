import SwiftUI
import XCTest

@testable import Locdoc

final class ScreenTests: XCTestCase {
    @Observable fileprivate final class Presentation {
        var open = false
    }

    private struct TransitionFixture: View {
        let presentation: Presentation
        var body: some View {
            Color.white.ignoresSafeArea()
                .modal(isPresented: presentation.open) {
                    LDDialog(title: "Preview", close: { presentation.open = false }) { Text("Ready") }
                }
        }
    }

    @MainActor
    func testModalOpensAndClosesOverTheSameContent() async throws {
        XCTAssertNil(PresentationMotion.animation(open: true, reduced: true))
        XCTAssertNil(PresentationMotion.animation(open: false, reduced: true))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        let presentation = Presentation()
        window.rootViewController = UIHostingController(rootView: TransitionFixture(presentation: presentation))
        window.makeKeyAndVisible()
        try await Task.sleep(for: .milliseconds(250))

        // Sample the composited dim layer away from the card. Keep intermediate
        // frames in the log for visual timing checks without requiring a given
        // frame rate from a busy device or the simulator.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1), format: format)
        func brightness() throws -> Int {
            let image = renderer.image { context in
                context.cgContext.translateBy(x: -28, y: -window.bounds.height * 0.23)
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
            }
            let bytes = try XCTUnwrap(image.cgImage?.dataProvider?.data) as Data
            return bytes.prefix(4).reduce(0) { $0 + Int($1) }
        }
        func samples(open: Bool) async throws -> [Int] {
            var values = [try brightness()]
            presentation.open = open
            for _ in 0..<14 {
                try await Task.sleep(for: .milliseconds(20))
                values.append(try brightness())
            }
            return values
        }
        let opening = try await samples(open: true)
        let closing = try await samples(open: false)
        print("Modal transition samples opening \(opening), closing \(closing)")
        let initial = try XCTUnwrap(opening.first)
        let covered = try XCTUnwrap(opening.last)
        XCTAssertGreaterThan(initial - covered, 50)
        XCTAssertEqual(try XCTUnwrap(closing.last), initial, accuracy: 4)
    }

    @MainActor
    func testWorkspaceOpensCachedEditorWithoutNetwork() async throws {
        let api = API(origin: URL(string: "http://localhost:1")!, token: nil)
        let space = Workspace(
            id: UUID(), scope: "fixture", api: api, name: "Alex", folder: nil, single: nil, root: "/Documents")
        let directory = space.directory
        let key = space.id.uuidString
        addTeardownBlock {
            UserDefaults.standard.removeObject(forKey: key)
            UserDefaults.standard.removeObject(forKey: "folders." + key)
            try? FileManager.default.removeItem(at: directory)
        }
        let source =
            "# Field notes\n\nThe **first draft** is ready for review.\nRead it aloud before the next rehearsal.\n\n- [ ] Read the opening scene and mark every line that needs a longer pause.\n- [x] Update the outline\n\n1. Compare both versions of the final conversation before choosing an ending.\n\n## Dialogue\n\nKeep the last line *short*.\n"
        let replica = try Replica()
        _ = try replica.edit(TextEdit(range: NSRange(location: 0, length: 0), text: source))
        let doc = Document.empty(
            id: UUID().uuidString, path: "Field notes.md", state: try replica.snapshot().base64EncodedString())
        try await SyncSession.cache(doc, directory: directory)
        try await Listing(entries: [Entry(doc)]).write(to: directory)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let previous = scene.keyWindow
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        let library = Library()
        @discardableResult
        func show<V: View>(_ name: String, _ view: V, dark: Bool = true) async throws -> UIImage {
            let host = UIHostingController(rootView: view.environment(library).modifier(PhoneLayout()))
            window.overrideUserInterfaceStyle = dark ? .dark : .light
            window.rootViewController = host
            window.makeKeyAndVisible()
            try await Task.sleep(for: .milliseconds(1100))
            func capture() throws -> UIImage? {
                host.view.layoutIfNeeded()
                let image = UIGraphicsImageRenderer(bounds: window.bounds).image { context in
                    if !host.view.drawHierarchy(in: window.bounds, afterScreenUpdates: true) {
                        window.layer.render(in: context.cgContext)
                    }
                }
                let pixels = try XCTUnwrap(image.cgImage)
                let sample = try XCTUnwrap(pixels.cropping(to: CGRect(x: 0, y: pixels.height / 2, width: 1, height: 1)))
                let bytes = try XCTUnwrap(sample.dataProvider?.data) as Data
                return bytes.prefix(4).contains { $0 != 0 } ? image : nil
            }
            // UIKit can return a transparent frame while replacing the root controller.
            var frame = try capture()
            for _ in 0..<5 where frame == nil {
                try await Task.sleep(for: .milliseconds(150))
                frame = try capture()
            }
            let image = try XCTUnwrap(frame, "Empty screenshot of \(name)")
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
            return image
        }
        try await show("Welcome", Welcome())
        try await show("Login", Welcome().modal(isPresented: true) { Connect {} })
        try await show("Library", Browser(space: space), dark: false)
        UserDefaults.standard.set(doc.id, forKey: key)
        let shelf = Shelf(space)
        shelf.entries = [Entry(doc)]
        try await show(
            "DeleteUndo",
            Browser(space: space, drawerOpen: true).overlay(alignment: .bottom) {
                FileToast(
                    notice: FileNotice(message: "Field notes.md moved to Recently deleted.", undo: true),
                    restoring: false, undo: {}, dismiss: {})
            }, dark: false)
        let session = SyncSession(id: doc.id, api: api, directory: directory)
        let worker = Task { await session.run() }
        defer { worker.cancel() }
        try await show(
            "Options",
            Welcome().modal(isPresented: true) {
                DocumentOptions(
                    session: session, shelf: shelf, path: doc.path, command: .constant(nil),
                    history: .constant(false), discard: .constant(false), close: {})
            })
        worker.cancel()
        await worker.value
        let folders = ["Writing", "Writing/Interviews", "Writing/Interviews/Transcripts", "Writing/Production notes"]
        var rows = try folders.map { path in
            try JSONDecoder().decode(
                Entry.self,
                from: JSONSerialization.data(withJSONObject: [
                    "path": path, "kind": "folder", "shared": true,
                ]))
        }
        let titles = [
            "Opening scene and introduction", "Field notes", "Interview outline", "Research questions",
            "First interview transcript", "Second interview transcript", "Follow-up conversation",
            "Location scouting", "Recording schedule", "Equipment checklist", "Final review", "Credits",
        ]
        for (index, title) in titles.enumerated() {
            var row = Entry(doc)
            if index != 1 { row.id = UUID().uuidString }
            let parent = index < 4 ? folders[1] : index < 7 ? folders[2] : folders[3]
            row.path = parent + "/" + title + ".md"
            row.modified = (doc.modified ?? 0) - Int64(index * 86400 + 420)
            rows.append(row)
        }
        UserDefaults.standard.set(folders, forKey: "folders." + key)
        try await Listing(entries: rows).write(to: directory)
        try await show("ByDate", Browser(space: space, drawerOpen: true, byDate: true), dark: false)
        let drawer = try await show("Drawer", Browser(space: space, drawerOpen: true, byDate: false), dark: false)
        func pixel(_ x: CGFloat, _ y: CGFloat) throws -> [UInt8] {
            let rect = CGRect(x: x * drawer.scale, y: y * drawer.scale, width: 1, height: 1)
            let sample = try XCTUnwrap(drawer.cgImage?.cropping(to: rect))
            // Screenshots may use extended-range half floats. Compare in 8-bit sRGB.
            let rgb = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
            let context = try XCTUnwrap(
                CGContext(
                    data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: rgb,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return Array(UnsafeRawBufferPointer(start: try XCTUnwrap(context.data), count: 4))
        }
        func contrast(_ a: [UInt8], _ b: [UInt8]) -> Int {
            zip(a, b).map { abs(Int($0) - Int($1)) }.max() ?? 0
        }
        if window.safeAreaInsets.top > 0 {
            // iOS dithers flat fills by one channel level when compositing blur.
            let top = try pixel(8, 12)
            XCTAssertLessThanOrEqual(try contrast(top, pixel(8, 120)), 2, "Drawer must extend behind the status bar")
            XCTAssertGreaterThan(
                try contrast(top, pixel(window.bounds.width - 12, 12)), 30, "No strip across the drawer and scrim")
        }
        try await Listing(entries: [Entry(doc)]).write(to: directory)
        try await show("Document", Browser(space: space))
        func editor(in view: UIView) -> UITextView? {
            if let editor = view as? UITextView, editor.accessibilityLabel == "Document" { return editor }
            for child in view.subviews { if let found = editor(in: child) { return found } }
            return nil
        }
        let view = try XCTUnwrap(editor(in: window))
        XCTAssertEqual(view.text, source)
        XCTAssertTrue(view.isEditable)
        let heading = (source as NSString).range(of: "Field notes")
        let headingFont = try XCTUnwrap(
            view.textStorage.attribute(.font, at: heading.location, effectiveRange: nil) as? UIFont)
        let bodyFont = try XCTUnwrap(
            view.textStorage.attribute(.font, at: heading.location + heading.length + 2, effectiveRange: nil) as? UIFont
        )
        XCTAssertGreaterThan(headingFont.pointSize, bodyFont.pointSize, "Render the heading on first layout")
        let frame = view.convert(view.bounds, to: window)
        XCTAssertEqual(frame.minY - window.safeAreaInsets.top, 113, accuracy: 0.5)
        XCTAssertEqual(window.bounds.height - frame.maxY, 36, accuracy: 0.5)
        if frame.width == 393 {
            XCTAssertEqual(view.textContainerInset.left, 22, accuracy: 0.5)
            XCTAssertEqual(view.textContainerInset.top, 20, accuracy: 0.5)
        }
        XCTAssertNotNil(UIFont(name: "JetBrainsMono-Regular", size: 15))
    }
}
