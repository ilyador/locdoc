# Locdoc for iPhone

Open [Locdoc.xcodeproj](Locdoc.xcodeproj) in Xcode and select the Locdoc scheme. The app uses SwiftUI and TextKit. Cargo builds the native Yrs library used for collaborative editing. SQLite stores local snapshots and queued edits. Only Ink playback uses JavaScriptCore, running the bundled inkjs compiler locally.

Install the Rust targets for the device and Apple silicon simulator with `rustup target add aarch64-apple-ios aarch64-apple-ios-sim`. The build script looks for Cargo in `~/.cargo/bin`. Keep the repository layout intact. The native library shares the server’s Markdown and comment parsers, and the app bundles the font catalog from `public/`.

The owner sign-in connects to the configured Locdoc host at `https://locdoc.sixbox.dedyn.io`. Tap a shared document or folder link and enter your name. If iOS opens the website, you can also paste the link into the Open workspace field. Network operations resume when the app is active. Keep the app open for the initial offline download.

## Reading and editing

Documents open in reading mode. You can change the font and size, follow links and sort tables without changing the text. Tap the pencil to edit. Tap the checkmark to return to reading. In reading mode, tap the status at the bottom to open document options.

## Markdown tables

In edit mode, tap a cell to edit its text in place. Long text wraps as you type. Tap below the last table to continue writing in a paragraph. Selecting a cell opens a second toolbar row. Use the minus and plus buttons beside **Row** or **Column** to remove or add one. Undo restores a removal. Tap in the document outside the table to hide these controls.

Drag a divider in the header row to resize. You can also drag the header arrows sideways, which gives you more room at the screen edge. Hold the drag near the right edge to keep widening the column. Swipe sideways to see the rest of a wide table. Swiping across a body divider scrolls the table.

Widths travel with the Markdown file. Each separator dash in a resized table represents half the width of a `0` in the current table font, including padding in the total column width.

Tap a header’s sort arrows in a Markdown table or CSV preview to cycle through ascending, descending and original order. The highlighted arrow shows the current direction. Empty cells stay last while sorted. Sorting changes only your view. Edits still go to the original row.

Put `[Budget](budget.csv)` or `![Budget](budget.csv)` on its own line for a read-only preview of a relative UTF-8 CSV file up to 5 MB. Scroll within the preview and tap the label to open the file. Share lists files that link visitors cannot see.

## Recent documents widget

Open Locdoc once after installation. In the Home Screen widget gallery, search for Locdoc and add **Recent documents**. The large widget follows the active workspace’s **By date** order. Tap a row to open that document. Cached documents open offline. iOS schedules widget refreshes, so the list can lag behind the app.

The app shares recent titles, dates, sharing indicators and short reading excerpts with the widget through the `group.com.simplicitybinary.locdoc` App Group. Excerpts come from the local copy, including offline edits. The widget needs no account credentials or network requests.

## Checks in the full repository

- Run the Locdoc scheme’s tests on iPhone. ScreenTests attaches images from a temporary offline workspace.
- Run `cargo test --locked --manifest-path ios/Replica/Cargo.toml` for the native editing bridge.
- On a Mac with the debug server built, run `bash scripts/test-node.sh ios/Integration/fixture.mjs` from the repository root. It starts an isolated server and checks concurrent edits, reconnects, permissions, sharing, comments and attachments.
- Run `npm run verify` for the shared server and web client. Regenerate the bundled syntax examples with `node --import tsx scripts/ios-syntax.mjs > ios/Resources/SyntaxReference.json` when they change. Regenerate the Ink engine and license with `node scripts/ios-ink.mjs`.

After changing the target or adding files, run `xcodegen generate` inside this directory to refresh the checked-in project.

### Checked Undo and Redo

Only the iOS replica uses the local copy of Yrs 0.28.0 in `Replica/vendor/yrs`.
The source is the MIT-licensed crates.io release (SHA-256
`52c70dc8beca8666c77612a96889106ca3cd65318609721f464624ff79685da9`,
upstream commit `23b7f5693bbf9e7d26340c521ee8647f79bdfba2`). The manifest includes
runtime dependencies only. The app ships the license in `Resources/YrsLicense.txt`.

Yrs snapshots omit the live links between restored items. Rebuilding from a snapshot
after rejecting an edit loses history. Here `src/undo.rs` separates target selection
from application and follows every restored fragment when a peer splits a run. Its `undo/checked.rs` module previews those same targets in one
transaction for Locdoc's single plain UTF-16 text. The replica can refuse a step
before either stack moves. When upgrading, recheck the preview against upstream
item restoration order and run the replica refusal, retry and peer-edit tests.
