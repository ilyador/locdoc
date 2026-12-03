# Locdoc for iPhone

Open [Locdoc.xcodeproj](Locdoc.xcodeproj) in Xcode and select the Locdoc scheme. The app uses SwiftUI and TextKit. Cargo builds the native Yrs library used for collaborative editing. SQLite stores local snapshots and queued edits. Only Ink playback uses JavaScriptCore, running the bundled inkjs compiler locally.

Install the Rust targets for the device and Apple silicon simulator with `rustup target add aarch64-apple-ios aarch64-apple-ios-sim`. The build script looks for Cargo in `~/.cargo/bin`. Keep the repository layout intact. The native library shares the server’s Markdown and comment parsers, and the app bundles the font catalog from `public/`.

The owner sign-in connects to the configured Locdoc host at `https://locdoc.sixbox.dedyn.io`. Tap a shared document or folder link and enter your name. If iOS opens the website, you can also paste the link into the Open workspace field. Network operations resume when the app is active. Keep the app open for the initial offline download.

## Recent documents widget

Open Locdoc once after installation. In the Home Screen widget gallery, search for Locdoc and add **Recent documents**. The large widget follows the active workspace’s **By date** order. Tap a row to open that document. Cached documents open offline. iOS schedules widget refreshes, so the list can lag behind the app.

The app and its WidgetKit extension share recent document metadata through the `group.com.simplicitybinary.locdoc` App Group. The widget needs no account credentials or document bodies.

## Checks in the full repository

- Run the Locdoc scheme’s tests on iPhone. ScreenTests attaches images from a temporary offline workspace.
- Run `cargo test --locked --manifest-path ios/Replica/Cargo.toml` for the native editing bridge.
- On a Mac with the debug server built, run `bash scripts/test-node.sh ios/Integration/fixture.mjs` from the repository root. It starts an isolated server and checks concurrent edits, reconnects, permissions, sharing, comments and attachments.
- Run `npm run verify` for the shared server and web client. Regenerate the bundled syntax examples with `node --import tsx scripts/ios-syntax.mjs > ios/Resources/SyntaxReference.json` when they change. Regenerate the Ink engine and license with `node scripts/ios-ink.mjs`.

After changing the target or adding files, run `xcodegen generate` inside this directory to refresh the checked-in project.
