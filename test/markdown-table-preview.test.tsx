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
  const field = view.dom.querySelector<HTMLInputElement>(".md-table-input")!;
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
    view.dom.querySelector<HTMLInputElement>("input")?.value,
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
    const field = view.dom.querySelector<HTMLInputElement>("input")!;
    assert.ok(
      document.activeElement === field && !!field,
      "focus appended cell",
    );
    field.value = kind;
    field.dispatchEvent(new dom.window.Event("input"));
  }
  const input = view.dom.querySelector<HTMLInputElement>("input")!;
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
  assert.equal(view.dom.querySelectorAll("input,button").length, 0);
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
  assert.ok(proportions(view)[0] > 65);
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
  assert.deepEqual(data.widths, [70, 30]);
  assert.deepEqual(proportions(editor(saved, false).view), [70, 30]);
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
  assert.ok(proportions(view)[0] > 45);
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
  assert.ok(proportions(view)[0] > 50);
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
  assert.equal(wrap.style.getPropertyValue("--table-min"), "2400px");
  assert.ok(wrap.querySelector(".md-table-scroll table"));
  assert.equal(undo(view), true);
  assert.equal(view.state.doc.toString(), source);
});

test("an internal divider keeps growing once its neighbor reaches minimum width", () => {
  const { view } = editor();
  measure(view);
  const divider = handle(view);
  pointer(divider, "pointerdown", 180);
  pointer(divider, "pointermove", 980);
  pointer(divider, "pointerup", 980);
  const saved = view.state.doc.toString();
  const data = parseMarkdownTable(saved.slice(saved.indexOf("| Name")))!;
  assert.deepEqual(data.widths, [245, 18]);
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
    view.dom.querySelectorAll("img,input,.md-table-resize").length,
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
  const input = view.dom.querySelector<HTMLInputElement>("input")!;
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
