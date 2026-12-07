import { after, afterEach, before, test } from "node:test";
import assert from "node:assert/strict";
import { JSDOM } from "jsdom";
import { Compartment, EditorState } from "@codemirror/state";
import { EditorView } from "@codemirror/view";
import { history, undo } from "@codemirror/commands";
import { documentPreview } from "../src/markdown-preview";
import { linkEvents } from "../src/editor-events";
import { parseMarkdownTable } from "../src/markdown-table";

let dom: JSDOM;
const views: EditorView[] = [];
before(() => {
  dom = new JSDOM("<!doctype html><body></body>", {
    url: "https://locdoc.test",
    pretendToBeVisual: true,
  });
  for (const key of [
    "window",
    "Window",
    "document",
    "navigator",
    "Node",
    "Element",
    "HTMLElement",
    "HTMLVideoElement",
    "MutationObserver",
    "DOMRect",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
  ])
    Object.defineProperty(globalThis, key, {
      configurable: true,
      writable: true,
      value: [
        "getComputedStyle",
        "requestAnimationFrame",
        "cancelAnimationFrame",
      ].includes(key)
        ? dom.window[key].bind(dom.window)
        : dom.window[key],
    });
  dom.window.Range.prototype.getClientRects = () => [] as any;
  dom.window.Range.prototype.getBoundingClientRect = () =>
    new dom.window.DOMRect();
  globalThis.ResizeObserver = class {
    observe() {}
    unobserve() {}
    disconnect() {}
  } as any;
  const captures = new WeakMap<Element, number>();
  HTMLElement.prototype.setPointerCapture = function (id) {
    captures.set(this, id);
  };
  HTMLElement.prototype.hasPointerCapture = function (id) {
    return captures.get(this) === id;
  };
  HTMLElement.prototype.releasePointerCapture = function () {
    captures.delete(this);
  };
});
afterEach(() => {
  for (const view of views.splice(0)) view.destroy();
  document.body.replaceChildren();
});
after(() => dom.window.close());

const table =
  "| Name | Link |\n| :--- | ---: |\n| Ada | [**Notes**](Sibling.md) |";
const source = `Before.\n\n${table}\n\nAfter.`;
function editor(text = source, editable = true) {
  const opened: string[] = [];
  const access = new Compartment();
  const view = new EditorView({
    state: EditorState.create({
      doc: text,
      extensions: [
        documentPreview("table", undefined, "Notes/Table.md", [
          {
            id: "sibling",
            path: "Notes/Sibling.md",
            kind: "file",
            shared: false,
            url: "/d/sibling",
          },
        ]),
        history(),
        access.of(EditorState.readOnly.of(!editable)),
        linkEvents(({ url }) => opened.push(url)),
      ],
    }),
    parent: document.body,
  });
  views.push(view);
  return { view, opened, access };
}
function handle(view: EditorView) {
  return view.dom.querySelector<HTMLElement>(".md-table-resize")!;
}
function measure(view: EditorView, sizes = [180, 220]) {
  view.dom
    .querySelectorAll<HTMLElement>("thead th")
    .forEach(
      (cell, index) =>
        (cell.getBoundingClientRect = () =>
          new dom.window.DOMRect(0, 0, sizes[index], 40)),
    );
}
function pointer(target: HTMLElement, type: string, x: number, id = 1) {
  const event = new dom.window.MouseEvent(type, {
    bubbles: true,
    cancelable: true,
    clientX: x,
    button: 0,
  });
  Object.defineProperties(event, {
    pointerId: { value: id },
    pointerType: { value: "touch" },
  });
  target.dispatchEvent(event);
}
function proportions(view: EditorView) {
  return Array.from(
    view.dom.querySelectorAll<HTMLTableColElement>("col"),
    (col) => parseFloat(col.style.width),
  );
}

test("table cells render formatted links and the shared preview opens them without entering source", () => {
  for (const editable of [true, false]) {
    const { view, opened } = editor(source, editable);
    const widget = view.dom.querySelector(".md-table-preview");
    const link = view.dom.querySelector<HTMLAnchorElement>("td a")!;
    assert.ok(link, "a document link in a table must render");
    assert.equal(link.getAttribute("href"), "/d/sibling");
    assert.equal(link.textContent, "Notes");
    assert.equal(link.querySelector("strong")?.textContent, "Notes");
    assert.equal(
      link.closest("button"),
      null,
      "anchors are never nested in edit buttons",
    );
    link.click();
    link.dispatchEvent(
      new dom.window.KeyboardEvent("keydown", {
        key: "Enter",
        bubbles: true,
        cancelable: true,
      }),
    );
    assert.deepEqual(opened, ["/d/sibling", "/d/sibling"]);
    assert.ok(
      view.dom.querySelector(".md-table-preview") === widget,
      "opening a link keeps the table preview",
    );
    assert.equal(view.state.doc.toString(), source);
  }
});

test("table web/autolinks, escapes, code and emphasis preview and local pictures preview while HTML and unsafe links remain inert", () => {
  const row =
    "| [Web](https://example.com?a=1&amp;b=2) | <https://example.org> | https://example.net | **bold** *em* ~~old~~ `x < y` one \\| two | <script>alert(1)</script> ![x](image.png) [bad](javascript:alert%281%29) |";
  const { view } = editor(
    `| A | B | C | D | E |\n| --- | --- | --- | --- | --- |\n${row}`,
    false,
  );
  const links = Array.from(
    view.dom.querySelectorAll<HTMLAnchorElement>("tbody a"),
  );
  assert.deepEqual(
    links.map((link) => link.href),
    [
      "https://example.com/?a=1&b=2",
      "https://example.org/",
      "https://example.net/",
    ],
  );
  assert.equal(view.dom.querySelector("tbody code")?.textContent, "x < y");
  assert.equal(view.dom.querySelector("tbody em")?.textContent, "em");
  assert.equal(view.dom.querySelector("tbody s")?.textContent, "old");
  assert.ok(view.dom.textContent?.includes("one | two"));
  assert.equal(
    view.dom.querySelectorAll("tbody script, tbody video").length,
    0,
  );
  assert.equal(
    view.dom.querySelector("tbody img")?.getAttribute("src"),
    "/api/docs/table/media?path=image.png",
  );
  assert.ok(view.dom.textContent?.includes("javascript:alert"));
  assert.ok(view.dom.textContent?.includes("<script>alert(1)</script>"));
});

test("typing keeps the grid and native field mounted, maps edits and escapes pipes", () => {
  const { view } = editor();
  view.dispatch({ changes: { from: 0, insert: "A prefix.\n\n" } });
  view.dispatch({
    selection: { anchor: view.state.doc.toString().indexOf("Ada") },
    userEvent: "select",
  });
  const grid = view.dom.querySelector("table");
  view.dom.querySelector<HTMLElement>("tbody td .md-table-cell")!.click();
  const field = view.dom.querySelector<HTMLTextAreaElement>(
    "textarea.md-table-input",
  )!;
  assert.equal(field.value, "Ada");
  for (const value of ["Grace", "Grace ", "Grace | Hopper"]) {
    field.value = value;
    field.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
    assert.ok(document.activeElement === field, "keep focus");
    assert.ok(view.dom.querySelector("table") === grid, "keep grid");
  }
  assert.ok(view.state.doc.toString().includes("Grace \\| Hopper"));
  field.dispatchEvent(
    new dom.window.KeyboardEvent("keydown", { key: "Tab", bubbles: true }),
  );
  assert.equal(
    view.dom.querySelector<HTMLTextAreaElement>("textarea.md-table-input")
      ?.value,
    "[**Notes**](Sibling.md)",
  );
  assert.equal(
    view.dom.querySelector("tbody td")?.textContent,
    "Grace | Hopper",
  );
});

test("append controls focus new cells and stale inputs cannot write after revocation", () => {
  const { view, access } = editor(table);
  for (const kind of ["row", "column"]) {
    view.dom
      .querySelector<HTMLButtonElement>(`[aria-label="Add ${kind}"]`)!
      .click();
    const field = view.dom.querySelector<HTMLTextAreaElement>(
      "textarea.md-table-input",
    )!;
    assert.ok(
      document.activeElement === field && !!field,
      "focus appended cell",
    );
    field.value = kind;
    field.dispatchEvent(new dom.window.Event("input"));
  }
  const input = view.dom.querySelector<HTMLTextAreaElement>(
    "textarea.md-table-input",
  )!;
  const saved = view.state.doc.toString();
  assert.deepEqual(
    parseMarkdownTable(saved)?.rows.map((row) => row.map((c) => c.text)),
    [
      ["Name", "Link", "column"],
      ["Ada", "[**Notes**](Sibling.md)", ""],
      ["row", "", ""],
    ],
  );
  view.dispatch({ effects: access.reconfigure(EditorState.readOnly.of(true)) });
  input.value = "stale";
  input.dispatchEvent(new dom.window.Event("input"));
  assert.equal(view.state.doc.toString(), saved);
  assert.equal(
    view.dom.querySelectorAll(".md-table-input,.md-table-actions button")
      .length,
    0,
  );
});

test("a drag previews without writing, commits separator widths once, survives reopening and undoes cleanly", () => {
  const { view } = editor();
  measure(view);
  const boundary = handle(view);
  pointer(boundary, "pointerdown", 180);
  pointer(boundary, "pointermove", 280);
  assert.equal(
    view.state.doc.toString(),
    source,
    "moving a pointer never writes partial document edits",
  );
  assert.equal(Math.round(proportions(view)[0]), 56);
  pointer(boundary, "pointerup", 280);
  const saved = view.state.doc.toString();
  assert.notEqual(saved, source);
  assert.equal(
    saved
      .split("\n")
      .filter((_, index) => index !== 3)
      .join("\n"),
    source
      .split("\n")
      .filter((_, index) => index !== 3)
      .join("\n"),
    "only the separator line changes",
  );
  const data = parseMarkdownTable(saved.slice(saved.indexOf("| Name")))!;
  assert.deepEqual(data.align, ["left", "right"]);
  assert.deepEqual(data.widths, [70, 55]);
  assert.deepEqual(
    proportions(editor(saved, false).view).map(Math.round),
    [56, 44],
  );
  assert.equal(undo(view), true);
  assert.equal(view.state.doc.toString(), source);
});

test("a cancelled drag writes nothing and a remote edit or permission loss cannot be overwritten by its completion", () => {
  for (const action of ["cancel", "edit", "readonly"] as const) {
    const { view, access } = editor();
    measure(view);
    const boundary = handle(view);
    pointer(boundary, "pointerdown", 180);
    pointer(boundary, "pointermove", 280);
    if (action === "cancel") pointer(boundary, "pointercancel", 280);
    if (action === "edit")
      view.dispatch({
        changes: {
          from: source.indexOf("Ada"),
          to: source.indexOf("Ada") + 3,
          insert: "Other",
        },
      });
    if (action === "readonly")
      view.dispatch({
        effects: access.reconfigure(EditorState.readOnly.of(true)),
      });
    pointer(boundary, "pointerup", 280);
    assert.equal(
      view.state.doc.toString(),
      action === "edit" ? source.replace("Ada", "Other") : source,
    );
    if (action === "readonly")
      assert.equal(view.dom.querySelectorAll(".md-table-resize").length, 0);
  }
});

test("keyboard column resizing retains focus, and right-to-left columns follow the visual drag direction", () => {
  const { view } = editor();
  measure(view);
  const boundary = handle(view);
  boundary.focus();
  boundary.dispatchEvent(
    new dom.window.KeyboardEvent("keydown", {
      key: "ArrowRight",
      bubbles: true,
      cancelable: true,
    }),
  );
  assert.deepEqual(
    parseMarkdownTable(
      view.state.doc.toString().slice(source.indexOf("| Name")),
    )!.widths,
    [49, 55],
  );
  assert.ok(
    document.activeElement === handle(view),
    "the new boundary retains keyboard focus",
  );
  const rtl = editor(
    "Before\n\n| שם | Name |\n| --- | --- |\n| דנה | Ada |",
  ).view;
  measure(rtl, [200, 200]);
  const rtlBoundary = handle(rtl);
  assert.equal(rtlBoundary.dir, "rtl");
  pointer(rtlBoundary, "pointerdown", 200);
  pointer(rtlBoundary, "pointermove", 160);
  pointer(rtlBoundary, "pointerup", 160);
  assert.ok(
    proportions(rtl)[0] > 50,
    "dragging a right-hand column left makes it wider",
  );
});

test("a table at the start of a document stays rendered while its widths and links are used", () => {
  const { view, opened } = editor(table);
  measure(view);
  handle(view).focus();
  handle(view).dispatchEvent(
    new dom.window.KeyboardEvent("keydown", {
      key: "ArrowRight",
      bubbles: true,
      cancelable: true,
    }),
  );
  assert.ok(handle(view), "resizing never reveals an unplaced caret's source");
  view.dom.querySelector<HTMLAnchorElement>("td a")!.click();
  assert.deepEqual(opened, ["/d/sibling"]);
  assert.ok(handle(view), "opening a link keeps a first-line table rendered");
});

test("another finger cannot take over or complete a column resize", () => {
  const { view } = editor();
  measure(view);
  const boundary = handle(view);
  pointer(boundary, "pointerdown", 180);
  pointer(boundary, "pointermove", 220);
  pointer(boundary, "pointerdown", 300, 2);
  pointer(boundary, "pointermove", 350, 2);
  pointer(boundary, "pointerup", 350, 2);
  assert.equal(
    view.state.doc.toString(),
    source,
    "only the initiating pointer can commit",
  );
  pointer(boundary, "pointerup", 220);
  assert.equal(Math.round(proportions(view)[0]), 50);
});

test("the outer handle grows a table beyond the page and persists its width across reopening", () => {
  const { view } = editor();
  measure(view);
  const edge = view.dom.querySelectorAll<HTMLElement>(".md-table-resize")[1];
  pointer(edge, "pointerdown", 400);
  pointer(edge, "pointermove", 2400);
  pointer(edge, "pointerup", 2400);
  const saved = view.state.doc.toString();
  const data = parseMarkdownTable(saved.slice(saved.indexOf("| Name")))!;
  assert.deepEqual(data.widths, [45, 555]);
  const reopened = editor(saved, false).view;
  const wrap = reopened.dom.querySelector<HTMLElement>(".md-table-preview")!;
  assert.equal(wrap.style.getPropertyValue("--table-min"), "300ch");
  assert.ok(wrap.querySelector(".md-table-scroll table"));
  assert.equal(undo(view), true);
  assert.equal(view.state.doc.toString(), source);
});

test("an internal divider grows without taking space from its neighbor", () => {
  const { view } = editor();
  measure(view);
  const divider = handle(view);
  pointer(divider, "pointerdown", 180);
  pointer(divider, "pointermove", 980);
  pointer(divider, "pointerup", 980);
  const saved = view.state.doc.toString();
  const data = parseMarkdownTable(saved.slice(saved.indexOf("| Name")))!;
  assert.deepEqual(data.widths, [245, 55]);
});

test("CSV previews match the server's standalone references", async (t) => {
  const { readFileSync } = await import("node:fs");
  const fixtures = JSON.parse(
    readFileSync(
      new URL("./fixtures/csv-references.json", import.meta.url),
      "utf8",
    ),
  );
  const calls: string[] = [];
  t.mock.method(globalThis, "fetch", async (url: string) => {
    calls.push(new URL(url, "https://locdoc.test").searchParams.get("path")!);
    return new Response("Name,Note\nAda,Hello", {
      headers: { "content-type": "text/csv" },
    });
  });
  for (const fixture of fixtures) {
    calls.length = 0;
    editor(fixture.source, false);
    assert.deepEqual(calls, fixture.paths, fixture.name);
  }
});

test("CSV keeps quoted fields and formulas inert and ignores a late refresh", async (t) => {
  const pending: ((r: Response) => void)[] = [];
  t.mock.method(
    globalThis,
    "fetch",
    () => new Promise<Response>((resolve) => pending.push(resolve)),
  );
  const { view } = editor("[Data](data.csv)", false);
  const reply = (i: number, text: string) =>
    pending[i](
      new Response(text, {
        headers: { "Content-Type": "text/csv; charset=utf-8" },
      }),
    );
  const refresh = view.dom.querySelector<HTMLButtonElement>(".md-csv button")!;
  assert.equal(refresh.textContent, "Refresh");
  refresh.click();
  reply(1, '\ufeffName,Note\r\n"A, B","line\n""two"""\r\n=1+2,<img src=x>\r\n');
  reply(0, "Old");
  await new Promise((resolve) => setImmediate(resolve));
  assert.deepEqual(
    Array.from(view.dom.querySelectorAll("th,td"), (el) => el.textContent),
    ["Name", "Note", "A, B", 'line\n"two"', "=1+2", "<img src=x>"],
  );
  assert.equal(
    view.dom.querySelectorAll("img,.md-table-input,.md-table-resize").length,
    0,
  );
  assert.equal(view.state.doc.toString(), "[Data](data.csv)");
});

test("an unavailable CSV can be retried, and Edit link returns to its source", async (t) => {
  let ok = false;
  t.mock.method(globalThis, "fetch", async () =>
    ok
      ? new Response("A,B\n1,2", { headers: { "Content-Type": "text/csv" } })
      : new Response("", { status: 403 }),
  );
  const { view } = editor("![Data](data.csv)");
  await new Promise((resolve) => setImmediate(resolve));
  assert.ok(view.dom.textContent?.includes("CSV unavailable"));
  ok = true;
  const { retryUnavailableMedia } = await import("../src/markdown-widgets");
  retryUnavailableMedia(view.dom);
  await new Promise((resolve) => setImmediate(resolve));
  assert.equal(view.dom.querySelector("td")?.textContent, "1");
  view.dom.querySelector<HTMLButtonElement>(".md-csv button")!.click();
  assert.equal(view.dom.querySelectorAll(".md-csv").length, 0);
  assert.ok(view.dom.textContent?.includes("![Data](data.csv)"));
});

test("collapsed deletion beside a table cannot remove it or its delimiters", async () => {
  const { deleteCharBackward, deleteCharForward } =
    await import("@codemirror/commands");
  const { view } = editor(table);
  for (const [anchor, remove] of [
    [0, deleteCharForward],
    [table.length, deleteCharBackward],
  ] as const) {
    view.dispatch({ selection: { anchor }, userEvent: "select" });
    remove(view);
    assert.equal(view.state.doc.toString(), table);
    assert.ok(view.dom.querySelector("table"));
  }
});

test("a remote cell change survives continued typing and conflicts retire the old input", () => {
  const { view } = editor(table);
  view.dom.querySelector<HTMLElement>("tbody td")!.click();
  const input = view.dom.querySelector<HTMLTextAreaElement>(
    "textarea.md-table-input",
  )!;
  const replace = (old: string, insert: string) => {
    const from = view.state.doc.toString().indexOf(old);
    view.dispatch({ changes: { from, to: from + old.length, insert } });
  };
  replace("Notes", "Read");
  input.value = "Grace";
  input.dispatchEvent(new dom.window.Event("input"));
  assert.ok(view.state.doc.toString().includes("Grace | [**Read**]"));
  replace("Grace", "Peer");
  input.value = "stale";
  input.dispatchEvent(new dom.window.Event("input"));
  assert.ok(view.state.doc.toString().includes("Peer | [**Read**]"));
});

test("a wide CSV scrolls through every column and pages through rows without editing the file", async (t) => {
  const header = Array.from({ length: 90 }, (_, i) => String(i)).join(",");
  const csv = [
    header,
    ...Array.from({ length: 101 }, (_, i) => String(i)),
  ].join("\n");
  t.mock.method(
    globalThis,
    "fetch",
    async () => new Response(csv, { headers: { "Content-Type": "text/csv" } }),
  );
  const { view } = editor("[Sheet](data.csv)");
  await new Promise((resolve) => setImmediate(resolve));
  const scroll = view.dom.querySelector<HTMLElement>(".md-table-scroll")!;
  scroll.scrollLeft = 10800;
  scroll.dispatchEvent(new dom.window.Event("scroll"));
  assert.equal(scroll.querySelector("th:last-child")?.textContent, "89");
  assert.equal(scroll.querySelectorAll("tbody tr").length, 100);
  scroll.scrollLeft = 0;
  scroll.dispatchEvent(new dom.window.Event("scroll"));
  Array.from(view.dom.querySelectorAll("button"))
    .find((b) => b.textContent === "Next rows")!
    .click();
  assert.equal(scroll.querySelector("td")?.textContent, "100");
  assert.equal(view.state.doc.toString(), "[Sheet](data.csv)");
});

test("toolbar links use the selected cell and return its rendered focus target", async () => {
  const Y = await import("yjs");
  const { insertDocumentLink, selectionAnchor } =
    await import("../src/editor-commands");
  const { view } = editor();
  const doc = new Y.Doc();
  try {
    doc.getText("content").insert(0, source);
    view.dom.querySelector<HTMLElement>("tbody td")!.click();
    const selection = selectionAnchor(view, doc, false);
    assert.equal(selection.quote, "Ada");
    const cell = insertDocumentLink(
      view,
      doc,
      "https://example.org",
      "A | B",
      selection.anchor!,
    );
    assert.ok(
      cell === view.dom.querySelector("tbody td"),
      "return the newly rendered cell",
    );
    assert.equal(cell?.querySelector("a")?.textContent, "A | B");
    assert.equal(view.dom.querySelectorAll("tbody td").length, 2);
  } finally {
    doc.destroy();
  }
});

test("CSV sort spans pages, stays local, and follows refreshed values under the same header", async (t) => {
  let csv = [
    "Name",
    ...Array.from({ length: 101 }, (_, i) => "Item " + (101 - i)),
  ].join("\n");
  t.mock.method(
    globalThis,
    "fetch",
    async () => new Response(csv, { headers: { "Content-Type": "text/csv" } }),
  );
  const source = "[Sheet](data.csv)";
  const { view } = editor(source, false);
  const settle = () => new Promise((resolve) => setImmediate(resolve));
  await settle();
  const sort = () => view.dom.querySelector<HTMLButtonElement>("th button")!;
  const first = () => view.dom.querySelector("td")?.textContent;
  const press = (label: string) =>
    Array.from(view.dom.querySelectorAll("button"))
      .find((button) => button.textContent === label)!
      .click();
  sort().click();
  assert.equal(first(), "Item 1");
  assert.equal(
    view.dom.querySelector("th")?.getAttribute("aria-sort"),
    "ascending",
  );
  assert.ok(document.activeElement === sort(), "sorting keeps keyboard focus");
  press("Next rows");
  assert.equal(first(), "Item 101");
  sort().click();
  assert.equal(first(), "Item 101");
  assert.equal(
    view.dom.querySelector("th")?.getAttribute("aria-sort"),
    "descending",
  );
  csv = 'Name\n"A, B"\nZed\nBob';
  press("Refresh");
  await settle();
  assert.equal(first(), "Zed");
  sort().click();
  assert.equal(first(), "A, B");
  sort().click();
  csv = "Replacement\nZed\nAda";
  press("Refresh");
  await settle();
  assert.equal(first(), "Zed");
  assert.equal(view.state.doc.toString(), source);
});

test("CSV sorting uses the original column after horizontal scrolling", async (t) => {
  const row = (first: string, last: string) => first + ",".repeat(89) + last;
  const csv = [row("Name", "Rank"), row("A", "2"), row("B", "1")].join("\n");
  t.mock.method(
    globalThis,
    "fetch",
    async () => new Response(csv, { headers: { "Content-Type": "text/csv" } }),
  );
  const { view } = editor("[Sheet](data.csv)");
  await new Promise((resolve) => setImmediate(resolve));
  const scroll = view.dom.querySelector<HTMLElement>(".md-table-scroll")!;
  const move = (left: number) => {
    scroll.scrollLeft = left;
    scroll.dispatchEvent(new dom.window.Event("scroll"));
  };
  move(10800);
  scroll.querySelector<HTMLButtonElement>("th:last-child button")!.click();
  assert.equal(scroll.querySelector("td:last-child")?.textContent, "1");
  move(0);
  assert.equal(scroll.querySelector("td")?.textContent, "B");
});

const sortable =
  "| Name | Rank |\n| --- | --- |\n| [Zed](Sibling.md) | 10 |\n| **Ada** | 2 |\n| Ben |  |";
function names(view: EditorView) {
  return Array.from(
    view.dom.querySelectorAll("tbody td:first-child"),
    (cell) => cell.textContent,
  );
}
function sortBy(view: EditorView, col: number) {
  view.dom
    .querySelectorAll<HTMLButtonElement>("th .md-table-sort")
    [col].click();
}

test("sorting uses displayed labels, cycles through file order and never writes even in editable views", () => {
  for (const editable of [true, false]) {
    const { view, opened } = editor(sortable, editable);
    sortBy(view, 0);
    assert.deepEqual(names(view), ["Ada", "Ben", "Zed"]);
    assert.equal(
      view.dom.querySelector("th")?.getAttribute("aria-sort"),
      "ascending",
    );
    view.dom.querySelector<HTMLAnchorElement>("td a")!.click();
    assert.deepEqual(opened, ["/d/sibling"]);
    sortBy(view, 0);
    assert.deepEqual(names(view), ["Zed", "Ben", "Ada"]);
    sortBy(view, 0);
    assert.deepEqual(names(view), ["Zed", "Ada", "Ben"]);
    assert.equal(view.dom.querySelectorAll("[aria-sort]").length, 0);
    sortBy(view, 1);
    assert.deepEqual(names(view), ["Ada", "Zed", "Ben"]);
    sortBy(view, 1);
    assert.deepEqual(names(view), ["Zed", "Ada", "Ben"]);
    assert.equal(view.state.doc.toString(), sortable);
    assert.equal(undo(view), false);
  }
});

test("sorted edits keep the field still, Tab follows visible rows and the original row receives the change", () => {
  const { view } = editor(sortable);
  sortBy(view, 1);
  view.dom
    .querySelector<HTMLElement>("tbody tr:first-child td:last-child")!
    .click();
  const input = view.dom.querySelector<HTMLTextAreaElement>(
    "textarea.md-table-input",
  )!;
  assert.equal(input.value, "2");
  input.value = "20";
  input.dispatchEvent(new dom.window.Event("input"));
  assert.deepEqual(names(view), ["Ada", "Zed", "Ben"]);
  input.dispatchEvent(
    new dom.window.KeyboardEvent("keydown", { key: "Tab", bubbles: true }),
  );
  assert.equal(
    view.dom.querySelector<HTMLTextAreaElement>("textarea.md-table-input")
      ?.value,
    "[Zed](Sibling.md)",
  );
  view.dom
    .querySelector<HTMLTextAreaElement>("textarea.md-table-input")!
    .blur();
  assert.deepEqual(names(view), ["Zed", "Ada", "Ben"]);
  assert.equal(view.state.doc.toString(), sortable.replace(" 2 |", " 20 |"));
});

test("sort follows its own table through mapped edits, resizing and adding rows", () => {
  const { view } = editor(sortable + "\n\n" + sortable);
  sortBy(view, 1);
  view.dispatch({ changes: { from: 0, insert: "Intro.\n\n" } });
  assert.deepEqual(names(view), ["Ada", "Zed", "Ben", "Zed", "Ada", "Ben"]);
  measure(view);
  handle(view).dispatchEvent(
    new dom.window.KeyboardEvent("keydown", {
      key: "ArrowRight",
      bubbles: true,
    }),
  );
  assert.deepEqual(names(view), ["Ada", "Zed", "Ben", "Zed", "Ada", "Ben"]);
  view.dom.querySelector<HTMLButtonElement>('[aria-label="Add row"]')!.click();
  const input = view.dom.querySelector<HTMLTextAreaElement>(
    "textarea.md-table-input",
  )!;
  input.value = "New";
  input.dispatchEvent(new dom.window.Event("input"));
  input.blur();
  assert.deepEqual(names(view), [
    "Ada",
    "Zed",
    "Ben",
    "New",
    "Zed",
    "Ada",
    "Ben",
  ]);
});

test("clicking the next cell after changing a sort key edits the pressed row", () => {
  const { view } = editor(sortable);
  sortBy(view, 1);
  const ranks = view.dom.querySelectorAll<HTMLElement>("tbody td:last-child");
  ranks[0].click();
  const field = view.dom.querySelector<HTMLTextAreaElement>(
    "textarea.md-table-input",
  )!;
  field.value = "20";
  field.dispatchEvent(new dom.window.Event("input"));
  const target = ranks[1];
  const press = new dom.window.MouseEvent("mousedown", {
    bubbles: true,
    cancelable: true,
  });
  if (target.dispatchEvent(press)) target.focus();
  assert.deepEqual(names(view), ["Ada", "Zed", "Ben"]);
  target.click();
  const next = view.dom.querySelector<HTMLTextAreaElement>(
    "textarea.md-table-input",
  )!;
  assert.equal(next.value, "10");
  assert.equal(next.getAttribute("aria-label"), "Edit row 2, column 2");
  assert.ok(document.activeElement === next, "the pressed cell takes focus");
  assert.deepEqual(names(view), ["Zed", "Ada", "Ben"]);
});

test("long cell text can wrap and finish with Enter without splitting its Markdown row", (t) => {
  t.mock.method(dom.window.CSS, "supports", () => false);
  const { view } = editor(table);
  const td = view.dom.querySelector<HTMLElement>("tbody td")!;
  td.click();
  const field = td.querySelector<HTMLTextAreaElement>(
    "textarea.md-table-input",
  )!;
  assert.ok(field, "a wrapping field edits the cell in place");
  assert.notEqual(field.wrap, "off");
  const line = "A long phrase with a literal | pipe. ".repeat(8).trim();
  // JSDOM has no layout or native field-sizing. Supply the measured height
  // that older WebKit reports when the text wraps to several visual lines.
  Object.defineProperty(field, "scrollHeight", { value: 192 });
  field.value = line + "\n\npasted text";
  field.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
  assert.equal(field.style.blockSize, "192px");
  assert.equal(field.value, line + " pasted text");
  assert.equal(field.selectionStart, field.value.length);
  const enter = new dom.window.KeyboardEvent("keydown", {
    key: "Enter",
    bubbles: true,
    cancelable: true,
  });
  field.dispatchEvent(enter);
  assert.ok(
    enter.defaultPrevented,
    "Enter finishes editing without a native line break",
  );
  assert.ok(!td.querySelector("textarea"), "the rendered cell returns");
  assert.equal(td.textContent, line + " pasted text");
  assert.equal(view.state.doc.lines, 3);
  assert.equal(
    parseMarkdownTable(view.state.doc.toString())?.rows[1][0].text,
    line + " pasted text",
  );
});

test("the active sorted cell keeps native pointer selection without reopening", () => {
  const { view } = editor(sortable);
  sortBy(view, 1);
  const td = view.dom.querySelector<HTMLElement>("tbody tr:first-child td")!;
  td.click();
  const field = td.querySelector<HTMLTextAreaElement>(
    "textarea.md-table-input",
  )!;
  const press = new dom.window.MouseEvent("mousedown", {
    bubbles: true,
    cancelable: true,
    detail: 1,
  });
  assert.ok(
    field.dispatchEvent(press),
    "native selection can start inside the active field",
  );
  // JSDOM has no layout. Simulate the selection made by the browser before click.
  field.setSelectionRange(3, 4);
  field.dispatchEvent(
    new dom.window.MouseEvent("click", { bubbles: true, detail: 1 }),
  );
  assert.ok(
    document.activeElement === field,
    "a second click keeps the field mounted",
  );
  assert.deepEqual([field.selectionStart, field.selectionEnd], [3, 4]);
  assert.equal(view.state.doc.toString(), sortable);
});

test("a pointer places the caret at the rendered hit, including WebKit hits inside emphasis", () => {
  for (const webkit of [false, true]) {
    const value = webkit ? "Ada and **Ada**" : "Ada";
    const { view } = editor(table.replace("Ada", value));
    const content = view.dom.querySelector<HTMLElement>(
      "tbody .md-table-cell",
    )!;
    const text = (content.querySelector("strong") ?? content).firstChild!;
    const doc = content.ownerDocument;
    const method = webkit ? "caretRangeFromPoint" : "caretPositionFromPoint";
    const original = Object.getOwnPropertyDescriptor(doc, method);
    Object.defineProperty(doc, method, {
      configurable: true,
      value: (x: number, y: number) => {
        if (x !== 45 || y !== 91) return null;
        if (!webkit) return { offsetNode: text, offset: 1 };
        const range = doc.createRange();
        range.setStart(text, 1);
        range.collapse(true);
        return range;
      },
    });
    try {
      content.dispatchEvent(
        new dom.window.MouseEvent("click", {
          bubbles: true,
          detail: 1,
          clientX: 45,
          clientY: 91,
        }),
      );
      const field = view.dom.querySelector<HTMLTextAreaElement>(
        "textarea.md-table-input",
      )!;
      const offset = webkit ? 11 : 1;
      assert.deepEqual(
        [field.selectionStart, field.selectionEnd],
        [offset, offset],
      );
      assert.equal(
        view.state.selection.main.head,
        view.state.doc.toString().indexOf(value) + offset,
      );
      assert.ok(view.state.selection.main.empty);
    } finally {
      if (original) Object.defineProperty(doc, method, original);
      else Reflect.deleteProperty(doc, method);
    }
  }
});

test("pictures and emphasis follow edits without leaving the cell", () => {
  const { view } = editor(table.replace("Ada", "![Lake](lake.png)"));
  const td = view.dom.querySelector<HTMLElement>("tbody td")!;
  td.click();
  const field = td.querySelector("textarea")!;
  assert.equal(td.querySelector("img")?.alt, "Lake");
  field.value = "![Sea](sea.png)";
  field.dispatchEvent(new dom.window.Event("input"));
  assert.equal(td.querySelector("img")?.alt, "Sea");
  field.value = "**Sea**";
  field.dispatchEvent(new dom.window.Event("input"));
  assert.equal(td.querySelectorAll("img").length, 0);
  assert.equal(field.dataset.inline, "strong");
  field.blur();
  assert.equal(td.querySelector("strong")?.textContent, "Sea");
});

test("dragging a middle divider moves every following column at its existing width", () => {
  const { view } = editor(
    "| A | B | C | D |\n| --- | --- | --- | --- |\n| a | b | c | d |",
  );
  measure(view, [120, 160, 200, 240]);
  const divider = view.dom.querySelectorAll<HTMLElement>(".md-table-resize")[1];
  pointer(divider, "pointerdown", 280);
  pointer(divider, "pointermove", 400);
  const wrap = view.dom.querySelector<HTMLElement>(".md-table-preview")!;
  assert.equal(wrap.style.getPropertyValue("--table-min"), "105ch");
  pointer(divider, "pointerup", 400);
  const saved = view.state.doc.toString();
  assert.deepEqual(parseMarkdownTable(saved)!.widths, [30, 70, 50, 60]);
  const reopened = editor(saved, false).view;
  assert.equal(
    reopened.dom
      .querySelector<HTMLElement>(".md-table-preview")!
      .style.getPropertyValue("--table-min"),
    "105ch",
  );
});

test("returning a divider to its starting position preserves the original Markdown widths", () => {
  const { view } = editor();
  measure(view, [181.5, 218.5]);
  const divider = handle(view);
  pointer(divider, "pointerdown", 182);
  pointer(divider, "pointermove", 290);
  pointer(divider, "pointermove", 182);
  pointer(divider, "pointerup", 182);
  assert.equal(view.state.doc.toString(), source);
  assert.equal(undo(view), false);
});

test("editing a pipe-free first heading keeps the sort as Markdown gains outer delimiters", () => {
  const { view } = editor("Name | Rank\n--- | ---\nBen | 10\nAda | 2");
  sortBy(view, 1);
  const head = view.dom.querySelector<HTMLElement>("th")!;
  head.click();
  const field = head.querySelector("textarea")!;
  field.value = "Person";
  field.dispatchEvent(new dom.window.Event("input"));
  field.blur();
  assert.deepEqual(names(view), ["Ada", "Ben"]);
  assert.equal(
    view.dom.querySelector("th[aria-sort]")?.getAttribute("aria-sort"),
    "ascending",
  );
});

test("the same character drag saves identical Markdown at different font sizes", () => {
  const resize = (zero: number) => {
    const { view } = editor(
      "| Name | Notes |\n| :--- | ---: |\n| Ada | Hello |",
    );
    measure(view, [16 * zero, 25 * zero]);
    const ruler = view.dom.querySelector<HTMLElement>(".md-table-measure")!;
    ruler.getBoundingClientRect = () => new dom.window.DOMRect(0, 0, zero, 1);
    const divider = handle(view);
    pointer(divider, "pointerdown", 16 * zero);
    pointer(divider, "pointermove", 20 * zero);
    pointer(divider, "pointerup", 20 * zero);
    const saved = view.state.doc.toString();
    const parsed = parseMarkdownTable(saved)!;
    assert.deepEqual(parsed.widths, [40, 50]);
    assert.deepEqual(parsed.align, ["left", "right"]);
    const reopened = editor(saved, false).view;
    const wrap = reopened.dom.querySelector<HTMLElement>(".md-table-preview")!;
    assert.equal(wrap.style.getPropertyValue("--table-min"), "45ch");
    return saved;
  };
  assert.equal(resize(8), resize(12.5));
});

test("a width change from another device updates the open sorted table without rewriting its cells", () => {
  const { view } = editor(sortable, false);
  sortBy(view, 1);
  const separator = view.state.doc.line(2);
  const widths = `| ${"-".repeat(40)} | ${"-".repeat(50)} |`;
  view.dispatch({
    changes: { from: separator.from, to: separator.to, insert: widths },
  });
  const wrap = view.dom.querySelector<HTMLElement>(".md-table-preview")!;
  assert.equal(wrap.style.getPropertyValue("--table-min"), "45ch");
  assert.deepEqual(names(view), ["Ada", "Zed", "Ben"]);
  assert.equal(
    view.state.doc.toString(),
    sortable.replace(separator.text, widths),
  );
});

test("a centered divider follows the pointer through the transition to sideways scrolling", () => {
  const { view } = editor("| Name | Notes |\n| --- | --- |\n| Ada | Hello |");
  view.dom.classList.add("writing-pane");
  Object.defineProperty(view.dom, "clientWidth", { value: 800 });
  measure(view, [180, 220]);
  const wrap = view.dom.querySelector<HTMLElement>(".md-table-preview")!;
  wrap.querySelector("table")!.getBoundingClientRect = () =>
    new dom.window.DOMRect(200, 0, 400, 80);
  const divider = handle(view);
  pointer(divider, "pointerdown", 380);
  // Half of the added width goes to the left while the table is centered.
  pointer(divider, "pointermove", 430);
  assert.equal(wrap.style.getPropertyValue("--table-min"), "62.5ch");
  // Once the pane is full, each additional pixel goes to the right.
  pointer(divider, "pointermove", 632);
  assert.equal(wrap.style.getPropertyValue("--table-min"), "106.5ch");
  pointer(divider, "pointerup", 632);
  assert.deepEqual(
    parseMarkdownTable(view.state.doc.toString())!.widths,
    [158, 55],
  );
});

function clickBelow(view: EditorView, target: HTMLElement = view.contentDOM) {
  for (const type of ["mousedown", "click"]) {
    target.dispatchEvent(
      new dom.window.MouseEvent(type, {
        bubbles: true,
        cancelable: true,
        clientY: 300,
      }),
    );
  }
}

test("clicking below a final table adds only missing breaks and typing stays ordinary prose", () => {
  for (const suffix of ["", "\n", "\n\n", "\n\n\n"]) {
    const { view } = editor(table + suffix);
    assert.equal(view.state.doc.toString(), table + suffix);
    clickBelow(view);
    const expected = table + (suffix.length >= 2 ? suffix : "\n\n");
    assert.equal(view.state.doc.toString(), expected);
    assert.equal(view.state.selection.main.head, expected.length);
    assert.ok(view.hasFocus, "the document owns the caret");
    clickBelow(view);
    assert.equal(view.state.doc.toString(), expected);
    view.dispatch(view.state.replaceSelection("Hello | there"), {
      userEvent: "input.type",
    });
    assert.equal(view.state.doc.toString(), expected + "Hello | there");
    assert.equal(view.dom.querySelectorAll("tbody tr").length, 1);
    assert.match(
      view.dom.querySelector(".cm-line:last-child")?.textContent ?? "",
      /Hello/,
    );
  }
});

test("leaving the last visible sorted cell with Tab or Down is undoable", () => {
  for (const key of ["Tab", "ArrowDown"]) {
    const { view } = editor(sortable);
    sortBy(view, 0);
    view.dom
      .querySelector<HTMLElement>("tbody tr:last-child td:last-child")!
      .click();
    const field = view.dom.querySelector("textarea")!;
    field.setSelectionRange(field.value.length, field.value.length);
    field.dispatchEvent(
      new dom.window.KeyboardEvent("keydown", {
        key,
        bubbles: true,
        cancelable: true,
      }),
    );
    assert.equal(view.state.doc.toString(), sortable + "\n\n");
    assert.ok(view.hasFocus, "keyboard focus returns to prose");
    assert.equal(undo(view), true);
    assert.equal(view.state.doc.toString(), sortable);
  }
});

test("a tap below the table preserves trailing hidden conversations", () => {
  const text = table + "\n\n[[comment(alex): note]]";
  const { view } = editor(text);
  clickBelow(view);
  assert.equal(view.state.doc.toString(), text + "\n\n");
  assert.equal(view.state.selection.main.head, text.length + 2);
});

test("leaving a table never edits a read-only document or appends after following prose", () => {
  for (const [text, editable] of [
    [table, false],
    [source, true],
  ] as const) {
    const { view } = editor(text, editable);
    clickBelow(view);
    assert.equal(view.state.doc.toString(), text);
  }
});

test("the blank separator under a table is never used as a writing line", () => {
  for (const suffix of ["\n", "\n\n", "\n\nAfter"]) {
    const { view } = editor(table + suffix);
    const separator = view.dom.querySelector<HTMLElement>(".cm-line")!;
    clickBelow(view, separator);
    assert.equal(view.state.selection.main.head, table.length + 2);
    assert.equal(
      view.state.doc.toString(),
      table + (suffix.endsWith("After") ? "\n\n\n\nAfter" : "\n\n"),
    );
    assert.ok(view.hasFocus, "the next line takes focus");
  }
});

test("the space below a final CSV preview leads to prose without revealing the link", async (t) => {
  t.mock.method(
    globalThis,
    "fetch",
    async () =>
      new Response("Name\nAda", {
        headers: { "content-type": "text/csv" },
      }),
  );
  const link = "[Data](data.csv)";
  const { view } = editor(link);
  const wrap = view.dom.querySelector<HTMLElement>(".md-csv")!;
  clickBelow(view, wrap);
  assert.equal(view.state.doc.toString(), link + "\n\n");
  assert.ok(view.dom.querySelector(".md-csv"), "the CSV preview stays mounted");
  assert.equal(view.state.selection.main.head, link.length + 2);
});

test("typing between consecutive tables leaves both tables intact", () => {
  const { view } = editor(table + "\n\n" + table);
  clickBelow(view, view.dom.querySelector<HTMLElement>(".cm-line")!);
  view.dispatch(view.state.replaceSelection("Hello"), {
    userEvent: "input.type",
  });
  assert.equal(view.state.doc.toString(), table + "\n\nHello\n\n" + table);
  assert.equal(view.dom.querySelectorAll(".md-table-preview").length, 2);
});

function removal(view: EditorView, kind: "row" | "column") {
  return view.dom.querySelector<HTMLButtonElement>(
    `button[aria-label="Remove ${kind}"]`,
  )!;
}

test("removal controls follow cell focus, highlight the target and protect the header and last column", async () => {
  const { view } = editor(table);
  assert.equal(removal(view, "row").hidden, true);
  view.dom.querySelector<HTMLElement>("th")!.click();
  assert.equal(removal(view, "row").hidden, false);
  assert.equal(removal(view, "row").disabled, true);
  removal(view, "column").focus();
  assert.equal(view.dom.querySelectorAll(".is-removing").length, 2);
  removal(view, "column").click();
  assert.equal(view.dom.querySelectorAll("th").length, 1);
  assert.equal(removal(view, "column").disabled, true);
  assert.equal(view.dom.querySelector("td a")?.textContent, "Notes");
  view.focus();
  await Promise.resolve();
  assert.equal(removal(view, "column").hidden, true);
  assert.equal(undo(view), true);
  assert.equal(view.state.doc.toString(), table);
});

test("removing a sorted row targets the edited source row and undoes separately from typing", () => {
  const { view } = editor(sortable);
  sortBy(view, 1);
  view.dom.querySelector<HTMLElement>("tbody td:last-child")!.click();
  const field = view.dom.querySelector("textarea")!;
  field.value = "22";
  field.dispatchEvent(new dom.window.Event("input"));
  removal(view, "row").click();
  assert.deepEqual(names(view), ["Zed", "Ben"]);
  assert.equal(
    view.state.doc.toString(),
    sortable.replace("| **Ada** | 2 |\n", ""),
  );
  assert.equal(undo(view), true);
  assert.equal(view.state.doc.toString(), sortable.replace(" 2 |", " 22 |"));
  assert.equal(undo(view), true);
  assert.equal(view.state.doc.toString(), sortable);
});

test("removing an earlier column keeps sorting on the same heading", () => {
  const { view } = editor(sortable);
  sortBy(view, 1);
  view.dom.querySelector<HTMLElement>("tbody td")!.click();
  removal(view, "column").click();
  assert.equal(view.dom.querySelector("th[aria-sort]")?.textContent, "Rank");
  assert.deepEqual(
    names(view).map((v) => v?.trim()),
    ["2", "10", ""],
  );
  assert.equal(undo(view), true);
  assert.equal(view.state.doc.toString(), sortable);
  assert.equal(view.dom.querySelector("th[aria-sort]")?.textContent, "Rank");
});

test("removing the sorted column clears ordering and revoked controls cannot delete", () => {
  const { view, access } = editor(sortable);
  sortBy(view, 0);
  view.dom.querySelector<HTMLElement>("tbody td")!.click();
  removal(view, "column").click();
  assert.equal(view.dom.querySelectorAll("th[aria-sort]").length, 0);
  const saved = view.state.doc.toString();
  view.dom.querySelector<HTMLElement>("tbody td")!.click();
  const stale = removal(view, "row");
  view.dispatch({ effects: access.reconfigure(EditorState.readOnly.of(true)) });
  stale.click();
  assert.equal(view.state.doc.toString(), saved);
  assert.equal(view.dom.querySelectorAll(".md-table-remove").length, 0);
});

test("moving directly between active cells hides the previous table's removal controls", async () => {
  const { view } = editor(table + "\n\n" + table);
  const tables = view.dom.querySelectorAll<HTMLElement>(".md-table-preview");
  for (const wrap of tables) wrap.querySelector<HTMLElement>("td")!.click();
  await Promise.resolve();
  const visible = (wrap: HTMLElement) =>
    wrap.querySelectorAll(".md-table-remove:not([hidden])").length;
  assert.equal(visible(tables[0]), 0);
  assert.equal(visible(tables[1]), 2);
  tables[1].querySelector<HTMLButtonElement>(".md-table-remove")!.focus();
  await Promise.resolve();
  assert.equal(visible(tables[1]), 2);
});
