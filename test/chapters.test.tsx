import assert from "node:assert/strict";
import { test } from "node:test";
import { markdownLanguage } from "@codemirror/lang-markdown";
import { commentMarkdown, commentParser } from "../src/comment-syntax";
import { readHeadings } from "../src/read-headings";
import { chapters } from "../src/chapters";

test("Markdown chapters follow the writing parser and retain exact source positions", () => {
  const source = [
    "😀 Notes",
    "======",
    "",
    '   # **First** [*draft*](doc.md "Title") &amp; `a*b` ###',
    "~~~",
    "## Example",
    "~~~",
    "",
    "    # Code",
    "",
    "> ## Repeated",
    "- #### Repeated",
    "###### ![Map](map.png) ~~old~~ \\* <https://example.org>",
    "#",
    "####### Too deep",
  ].join("\n");
  assert.deepEqual(chapters(source, "markdown"), [
    { title: "First draft & a*b", level: 1, from: source.indexOf("   #") },
    { title: "Repeated", level: 2, from: source.indexOf("> ##") },
    { title: "Repeated", level: 4, from: source.indexOf("- ####") },
    {
      title: "Map old * https://example.org",
      level: 6,
      from: source.indexOf("###### !"),
    },
  ]);
  assert.deepEqual(chapters(source, "text"), []);
});

test("chapter labels omit hidden records, preserve literal examples and skip empty titles", () => {
  const record = "[[comment(Ada): **private**]]";
  const source = [
    "# One" + record + "Two",
    "# " + record,
    "## `" + record + "`",
    record,
    "### עברית [notes] <b>literal</b>",
  ].join("\n");
  assert.deepEqual(chapters(source, "markdown"), [
    { title: "OneTwo", level: 1, from: 0 },
    { title: record, level: 2, from: source.indexOf("## `") },
    {
      title: "עברית [notes] <b>literal</b>",
      level: 3,
      from: source.indexOf("###"),
    },
  ]);
});

test("Fountain scenes follow their section and exclude notes and omissions", () => {
  const source = [
    "INT. ROOM - DAY #1#",
    "",
    "# Act *one*",
    "/*",
    "# Hidden",
    ".Hidden",
    "*/",
    "## [[note]] _Later_",
    ".FLASHBACK [[comment(Ada): secret]]",
    "",
    "חוץ. רחוב",
  ].join("\n");
  assert.deepEqual(chapters(source, "fountain"), [
    { title: "INT. ROOM - DAY 1", level: 1, from: 0 },
    { title: "Act one", level: 1, from: source.indexOf("# Act") },
    { title: "Later", level: 2, from: source.indexOf("## [[note]]") },
    { title: "FLASHBACK", level: 3, from: source.indexOf(".FLASHBACK") },
    { title: "חוץ. רחוב", level: 3, from: source.indexOf("חוץ") },
  ]);
});

test("Ink chapters use knot and stitch identifiers and ignore comments and tags", () => {
  const source = [
    "# tag",
    "/*",
    "=== hidden ===",
    "*/",
    " // = skipped",
    "  === start_here(x) ===",
    "= étape // comment",
    "== function add(x, y)",
    "===",
    "Story text",
  ].join("\n");
  assert.deepEqual(chapters(source, "ink"), [
    { title: "start_here", level: 1, from: source.indexOf("  ===") },
    { title: "étape", level: 2, from: source.indexOf("= étape") },
    { title: "add", level: 1, from: source.indexOf("== function") },
  ]);
});

test("the worker's standalone Markdown grammar matches the editor", () => {
  const sample = [
    "# **Strong** [[comment(Ada): note]]",
    "",
    "- [x] ~~old~~ H~2~ x^2^ :smile: https://example.org",
    "",
    "| A | B |",
    "| - | - |",
    "| *x* | [y](z) |",
  ].join("\n");
  const editor = markdownLanguage.parser.configure(commentMarkdown);
  assert.equal(
    commentParser.parse(sample).toString(),
    editor.parse(sample).toString(),
  );
});

test("superseded large parses stop and cannot replace another file's result", async (t) => {
  const original = globalThis.Worker;
  t.after(() => {
    if (original) globalThis.Worker = original;
    else Reflect.deleteProperty(globalThis, "Worker");
  });
  const workers: FakeWorker[] = [];
  class FakeWorker {
    terminated = false;
    onmessage!: (event: { data: unknown }) => void;
    postMessage() {
      workers.push(this);
    }
    terminate() {
      this.terminated = true;
    }
  }
  globalThis.Worker = FakeWorker as unknown as typeof Worker;
  assert.equal((await readHeadings("# Small", "markdown"))[0].title, "Small");
  assert.equal(workers.length, 0);
  const large = "x".repeat(50_000);
  const old = new AbortController();
  const cancelled = readHeadings(large, "markdown", old.signal);
  const active = readHeadings(large, "fountain");
  old.abort();
  await assert.rejects(cancelled, { name: "AbortError" });
  assert.equal(workers[0].terminated, true);
  assert.equal(workers[1].terminated, false);
  workers[0].onmessage({ data: [] });
  const result = [{ title: "Scene", level: 1, from: 0 }];
  workers[1].onmessage({ data: result });
  assert.deepEqual(await active, result);
  assert.equal(workers[1].terminated, true);
});
