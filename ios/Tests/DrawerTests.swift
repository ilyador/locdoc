import SwiftUI
import XCTest

@testable import Locdoc

final class DrawerTests: XCTestCase {
    func testEdgeDragTracksDistanceAndSettlesUsingReleaseVelocity() {
        let drag = DrawerDrag(width: 290, changed: { _ in }, finished: { _ in })
        XCTAssertEqual(drag.fraction(-10), 0)
        XCTAssertEqual(drag.fraction(145), 0.5)
        XCTAssertEqual(drag.fraction(340), 1)
        XCTAssertFalse(drag.opens(distance: 48, velocity: 0))
        XCTAssertTrue(drag.opens(distance: 48, velocity: 900))
        XCTAssertTrue(drag.opens(distance: 190, velocity: 0))
        XCTAssertFalse(drag.opens(distance: 190, velocity: -600))
    }

    @MainActor
    func testDrawerDismissesKeyboardAndOnlyRecognizesEdgesOnUncoveredPages() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        let state = StateModel()
        window.rootViewController = UIHostingController(rootView: Fixture(state: state))
        window.makeKeyAndVisible()
        try await Task.sleep(for: .milliseconds(250))
        let edge = try XCTUnwrap(
            window.gestureRecognizers?.compactMap { $0 as? UIScreenEdgePanGestureRecognizer }
                .first { $0.delegate is DrawerEdge.Anchor })
        XCTAssertEqual(edge.edges, .left)
        XCTAssertTrue(edge.isEnabled)
        let field = UITextField(frame: CGRect(x: 40, y: 100, width: 180, height: 40))
        window.addSubview(field)
        XCTAssertTrue(field.becomeFirstResponder())
        state.open = true
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertFalse(field.isFirstResponder)
        XCTAssertFalse(edge.isEnabled)
        state.open = false
        state.modal = true
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(edge.isEnabled)
        state.modal = false
        state.outerModal = true
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(edge.isEnabled)
        state.outerModal = false
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(edge.isEnabled)
    }

    @Observable fileprivate final class StateModel {
        var open = false
        var modal = false
        var outerModal = false
    }

    private struct Fixture: View {
        @Bindable var state: StateModel
        var body: some View {
            Drawer(open: $state.open) {
                Color.white.background { DrawerEdge() }
                    .modal(isPresented: state.modal) { Text("Dialog") }
            } sidebar: { _ in
                Text("Sidebar")
            }
            .modal(isPresented: state.outerModal) { Text("Workspace dialog") }
        }
    }
}
