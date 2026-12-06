import { readFileSync, writeFileSync } from "node:fs";

// CodeMirror splits adjacent text at 512 characters. Writing the split back
// to the DOM clears Chromium's spelling marks on the entire edited node.
// While rebuilding a paragraph, keep assembling the browser's existing node
// if its text matches or only a deletion separates the prefix and suffix.
// For an insertion at the start, that node is on the right.
const original = `if (prev && prev.isText() && !(prev.flags & 8 /* TileFlag.Composition */) && prev.length + text.length < 512 /* C.Chunk */) {
            this.cache.reused.set(prev, 2 /* Reused.DOM */);
            let tile = parent.children[parent.children.length - 1] = new TextTile(prev.dom, prev.text + text);
            tile.parent = parent;`;
const patched = `let canJoin = prev && prev.isText() && !(prev.flags & 8 /* TileFlag.Composition */);
        let nativeDOM = null;
        if (canJoin) {
            let length = prev.length + text.length;
            if (tile && tile.dom.length == length && tile.dom.data == prev.text + text)
                nativeDOM = tile.dom;
            else if (prev.dom.length >= length && prev.dom.data.startsWith(prev.text) &&
                     (prev.dom.data.startsWith(text, prev.length) || prev.dom.data.endsWith(text)))
                nativeDOM = prev.dom;
        }
        if (canJoin && (nativeDOM || prev.length + text.length < 512 /* C.Chunk */)) {
            this.cache.reused.set(prev, 2 /* Reused.DOM */);
            let joined = parent.children[parent.children.length - 1] = new TextTile(nativeDOM || prev.dom, prev.text + text);
            joined.parent = parent;`;

// Chromium checks the rest of an editable only after user-initiated focus.
// CodeMirror normally calls focus() and cancels mousedown. Let a plain first
// click take its native path, including CodeMirror's select.pointer tracking.
const mouse =
  "if (!style && event.button == 0)\n        style = basicMouseSelection(view, event);";
const nativeFocus = `let useNativeFocus = browser.chrome && !view.hasFocus && view.contentDOM.spellcheck &&
        view.contentDOM.isContentEditable && !event.shiftKey && !event.ctrlKey && !event.metaKey && !event.altKey;
    if (!style && event.button == 0 && !useNativeFocus)
        style = basicMouseSelection(view, event);`;

// Backspace runs as an editor command. Replacing nodeValue clears spelling
// marks even on untouched words. Use CodeMirror's own changed span so the
// browser can retain ranges on either side of the edit.
const rewrite = "this.dom.nodeValue = this.text;";
const edit = `let change = findDiff(this.dom.data, this.text, this.text.length, "start");
            this.dom.replaceData(change.from, change.toA - change.from, this.text.slice(change.from, change.toB));`;

const file = new URL(import.meta.resolve("@codemirror/view"));
const manifest = new URL("../package.json", file);
const source = readFileSync(file, "utf8");
if (JSON.parse(readFileSync(manifest, "utf8")).version !== "6.43.14")
  throw new Error("Review the spelling fix when upgrading CodeMirror.");
let updated = source;
for (const [before, after] of [
  [original, patched],
  [mouse, nativeFocus],
  [rewrite, edit],
]) {
  if (updated.includes(after)) continue;
  if (updated.split(before).length !== 2)
    throw new Error(
      "Unexpected CodeMirror source. Run npm ci to apply the current spelling fix.",
    );
  updated = updated.replace(before, after);
}
if (updated !== source) writeFileSync(file, updated);
