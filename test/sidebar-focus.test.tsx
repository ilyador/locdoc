import { before, after, afterEach, test } from "node:test";
import assert from "node:assert/strict";
import { JSDOM } from "jsdom";
import "fake-indexeddb/auto";
import React from "react";
import { fileApi } from "./fixtures/file-api.ts";

// The owner's workspace as the browser mounts it, on a phone-width screen
// where the sidebar is a drawer over the document, and on a desktop. jsdom
// has no Tab order, so these tests check the inert state and where focus
// lands.
let render, fireEvent, screen, waitFor, cleanup, within, act;
let WorkspaceView, useWorkspace;
let workspace;

before(async () => {
  const dom = new JSDOM(
    "<!doctype html><html><head></head><body></body></html>",
    { url: "http://localhost/", pretendToBeVisual: true },
  );
  for (const key of [
    "window",
    "Window",
    "document",
    "location",
    "history",
    "localStorage",
    "navigator",
    "Node",
    "Element",
    "HTMLElement",
    "HTMLVideoElement",
    "MutationObserver",
    "DOMRect",
    "KeyboardEvent",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
  ])
    Object.defineProperty(globalThis, key, {
      value: [
        "getComputedStyle",
        "requestAnimationFrame",
        "cancelAnimationFrame",
      ].includes(key)
        ? dom.window[key].bind(dom.window)
        : dom.window[key],
      configurable: true,
      writable: true,
    });
  // The drawer's breakpoint follows the window's width, as style.css does.
  window.matchMedia = (query: string) =>
    ({
      matches: /max-width: 760px/.test(query) && window.innerWidth <= 760,
      addEventListener() {},
      removeEventListener() {},
    }) as any;
  // Browsers refuse focus inside an inert subtree; jsdom would grant it.
  const focus = window.HTMLElement.prototype.focus;
  window.HTMLElement.prototype.focus = function (options) {
    if (!this.closest("[inert]")) focus.call(this, options);
  };
  window.HTMLDialogElement.prototype.showModal = function () {
    this.open = true;
  };
  window.HTMLDialogElement.prototype.close = function () {
    this.open = false;
  };
  window.Range.prototype.getClientRects = () => [] as any;
  window.Range.prototype.getBoundingClientRect = () => new window.DOMRect();
  globalThis.ResizeObserver = class {
    observe() {}
    unobserve() {}
    disconnect() {}
  } as any;
  // Document sockets never open here; tests drive the HTTP contract.
  globalThis.WebSocket = class {
    static OPEN = 1;
    static CONNECTING = 0;
    static CLOSING = 2;
    static CLOSED = 3;
    readyState = 0;
    send() {}
    close() {
      this.readyState = 3;
      this.onclose?.({});
    }
    onclose;
  } as any;
  globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  ({ render, fireEvent, screen, waitFor, cleanup, within, act } =
    await import("@testing-library/react"));
  ({ WorkspaceView } = await import("../src/app.tsx"));
  ({ useWorkspace } = await import("../src/workspace.ts"));
});
afterEach(() => {
  cleanup();
  for (const key of ["locdoc.sidebarView", "locdoc.document", "locdoc.sidebar"])
    localStorage.removeItem(key);
  width(1024);
});
after(() => window.close());

function width(value: number) {
  Object.defineProperty(window, "innerWidth", {
    value,
    configurable: true,
    writable: true,
  });
}
function App() {
  workspace = useWorkspace();
  return <WorkspaceView workspace={workspace} />;
}
// Listed newest first in By date: Doc 4 to Doc 0.
const files = ["Notes/", ...Array.from({ length: 5 }, (_, n) => `Doc ${n}.md`)];
const idOf = (path: string) => path.replace(/\W+/g, "-").toLowerCase();
async function open(document: string, { narrow }: { narrow: boolean }) {
  width(narrow ? 390 : 1024);
  const api = fileApi(files);
  globalThis.fetch = api.fetch as typeof fetch;
  localStorage.setItem("locdoc.sidebarView", "date");
  localStorage.setItem("locdoc.document", idOf(document));
  localStorage.setItem("locdoc.sidebar", "closed");
  render(<App />);
  await waitFor(() => assert.ok(workspace.entries.length));
  await opened(document);
  return api;
}
const row = (path: string) =>
  document.querySelector<HTMLElement>(
    `[role="treeitem"][data-path="${path}"]`,
  )!;
const main = () => document.querySelector<HTMLElement>("main.workspace")!;
const sidebar = () => document.querySelector<HTMLElement>(".sidebar")!;
const trigger = () => screen.getByRole("button", { name: "Open sidebar" });
const close = () =>
  within(sidebar()).getByRole("button", { name: "Close sidebar" });
const focused = () => (document.activeElement as HTMLElement)?.dataset?.path;
const press = (key: string, target = document.activeElement!) =>
  fireEvent.keyDown(target, { key });
// The next document's workspace has mounted once its editor shows it and its
// row is current.
async function opened(path: string) {
  await waitFor(() => assert.equal(workspace.id, idOf(path)));
  await waitFor(() =>
    assert.equal(row(path).getAttribute("aria-current"), "page"),
  );
  await waitFor(() =>
    assert.ok(screen.queryByRole("textbox", { name: "Markdown document" })),
  );
}
// Pressing Open sidebar from the keyboard.
function openSidebar() {
  const button = trigger();
  button.focus();
  fireEvent.click(button);
}

test("only the iPad gets the wider sidebar when Safari uses a desktop user agent", async () => {
  const device = window.navigator;
  const fields = ["userAgent", "platform", "maxTouchPoints"] as const;
  const original = fields.map((field) =>
    Object.getOwnPropertyDescriptor(device, field),
  );
  try {
    for (const touches of [0, 5]) {
      Object.defineProperties(device, {
        userAgent: {
          value: "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)",
          configurable: true,
        },
        platform: { value: "MacIntel", configurable: true },
        maxTouchPoints: { value: touches, configurable: true },
      });
      await open("Doc 4.md", { narrow: false });
      openSidebar();
      assert.equal(
        sidebar().closest(".app")?.hasAttribute("data-ipad"),
        touches > 1,
      );
      assert.equal(main().hasAttribute("inert"), false);
      cleanup();
    }
  } finally {
    fields.forEach((field, index) => {
      const descriptor = original[index];
      if (descriptor) Object.defineProperty(device, field, descriptor);
      else Reflect.deleteProperty(device, field);
    });
  }
});

test("on a narrow screen the drawer takes focus as it opens, keeps the document out of reach and closes with Escape", async () => {
  await open("Doc 2.md", { narrow: true });
  assert.equal(main().hasAttribute("inert"), false);
  openSidebar();
  assert.equal(workspace.sidebar, true);
  assert.equal(
    focused(),
    "Doc 2.md",
    "Focus enters the drawer at the open document's row",
  );
  assert.equal(
    main().hasAttribute("inert"),
    true,
    "The document, its toolbar and its footer behind the drawer cannot take focus",
  );
  assert.equal(sidebar().hasAttribute("inert"), false);
  press("ArrowDown");
  assert.equal(focused(), "Doc 1.md", "The tree's keys work in the drawer");
  press("Escape");
  assert.equal(workspace.sidebar, false, "Escape closes the drawer");
  assert.equal(main().hasAttribute("inert"), false);
  assert.ok(
    document.activeElement === trigger(),
    "Focus returns to Open sidebar",
  );
});

test("a document opened from the narrow drawer gets focus back to Open sidebar", async () => {
  await open("Doc 4.md", { narrow: true });
  const drawer = sidebar();
  const listed = row("Doc 0.md");
  openSidebar();
  assert.equal(focused(), "Doc 4.md");
  press("ArrowDown");
  press("ArrowDown");
  press("Enter");
  await opened("Doc 2.md");
  await waitFor(() => assert.equal(workspace.sidebar, false));
  assert.ok(
    sidebar() === drawer && row("Doc 0.md") === listed,
    "The drawer and its rows stay mounted for the next document",
  );
  assert.ok(
    document.activeElement === trigger(),
    "The next document's Open sidebar has focus, not the page",
  );
  assert.equal(main().hasAttribute("inert"), false);
  // The drawer opens again at the document now open.
  openSidebar();
  assert.equal(focused(), "Doc 2.md");
});

test("Close sidebar and the scrim give focus back, and Escape a field uses stays with it", async () => {
  await open("Doc 3.md", { narrow: true });
  openSidebar();
  fireEvent.click(close());
  assert.equal(workspace.sidebar, false);
  assert.ok(document.activeElement === trigger(), "Close sidebar");
  openSidebar();
  fireEvent.click(document.querySelector(".sidebar-scrim")!);
  assert.equal(workspace.sidebar, false);
  assert.ok(document.activeElement === trigger(), "the scrim");

  openSidebar();
  press("F2");
  const field = screen.getByRole("textbox", { name: "Rename Doc 3.md" });
  assert.ok(document.activeElement === field);
  press("Escape", field);
  assert.equal(workspace.sidebar, true, "Escape cancels the rename only");
  assert.equal(focused(), "Doc 3.md");
  press("Escape");
  assert.equal(workspace.sidebar, false);
});

test("Ctrl+K opens the drawer at its search field, and Escape gives focus back", async () => {
  await open("Doc 1.md", { narrow: true });
  const fonts = screen.getByRole("button", { name: "Fonts and appearance" });
  fonts.focus();
  fireEvent.keyDown(fonts, { key: "k", ctrlKey: true });
  assert.equal(workspace.sidebar, true);
  assert.ok(
    document.activeElement ===
      screen.getByRole("textbox", { name: "Find a document" }),
    "The search field has focus",
  );
  assert.equal(main().hasAttribute("inert"), true);
  press("Escape");
  assert.equal(workspace.sidebar, false);
  assert.ok(
    document.activeElement === fonts,
    "Focus returns to the control that had it",
  );
});

test("Ctrl+K in the editor finds a document, and links the text it selects", async () => {
  const { EditorView } = await import("@codemirror/view");
  // It edits a document that no later test opens.
  await open("Doc 3.md", { narrow: false });
  const input = screen.getByRole("textbox", { name: "Markdown document" });
  const view = EditorView.findFromDOM(input)!;
  const search = () => screen.getByRole("textbox", { name: "Find a document" });
  const picker = () => screen.queryByLabelText("Document title or URL");
  const ctrlK = () =>
    fireEvent.keyDown(view.contentDOM, { key: "k", ctrlKey: true });
  // A caret selects nothing: the key opens the sidebar's search.
  act(() => {
    view.focus();
    view.dispatch({ selection: { anchor: 2 } });
  });
  assert.equal(ctrlK(), false, "the workspace takes the key");
  assert.equal(workspace.sidebar, true);
  assert.ok(document.activeElement === search(), "The search field has focus");
  assert.equal(picker(), null, "No link is inserted");
  // A selection of only a hidden comment record shows no text to link.
  const record = "[[comment(ana): A note]]";
  act(() => {
    view.focus();
    view.dispatch({ changes: { from: 0, insert: record } });
    view.dispatch({ selection: { anchor: 0, head: record.length } });
  });
  search().blur();
  ctrlK();
  assert.ok(document.activeElement === search(), "The search field has focus");
  assert.equal(picker(), null, "No link is inserted");
  // Selected text: the key inserts a link on it.
  act(() => {
    view.focus();
    view.dispatch({
      selection: { anchor: record.length, head: record.length + 3 },
    });
  });
  assert.equal(ctrlK(), false, "the editor takes the key");
  assert.ok(picker(), "The link picker opens");
  assert.equal(
    screen.getByRole("heading", { name: "Insert link" }).id,
    "panel-title",
  );
  assert.ok(
    document.activeElement !== search(),
    "The search field does not take focus",
  );
});

test("a document created from the narrow drawer opens ready for writing", async () => {
  await open("Doc 0.md", { narrow: true });
  openSidebar();
  fireEvent.click(screen.getAllByRole("button", { name: "New document" })[0]);
  const field = screen.getByRole("textbox", { name: "New document name" });
  fireEvent.change(field, { target: { value: "Fresh" } });
  press("Enter", field);
  await waitFor(() => assert.equal(workspace.id, "new-1"));
  await waitFor(() => assert.equal(workspace.sidebar, false));
  await waitFor(() =>
    assert.ok(
      document.activeElement ===
        screen.getByRole("textbox", { name: "Markdown document" }),
      "The new document's editor has focus",
    ),
  );
});

test("on a desktop the sidebar takes focus as it opens but never covers the document", async () => {
  await open("Doc 1.md", { narrow: false });
  openSidebar();
  assert.equal(focused(), "Doc 1.md", "Open sidebar does not drop focus");
  assert.equal(main().hasAttribute("inert"), false);
  press("Escape");
  assert.equal(workspace.sidebar, true, "Escape leaves a desktop sidebar open");
  fireEvent.click(close());
  assert.ok(document.activeElement === trigger());
});

test("Folders lets you browse headings without opening a file, then jump within or across documents", async () => {
  const { EditorView } = await import("@codemirror/view");
  const api = await open("Doc 4.md", { narrow: true });
  const path = "Doc 1.md";
  api.texts.set(idOf(path), "# Intro\n\n### Detail\n\n# End");
  openSidebar();
  assert.equal(sidebar().querySelector(".chapter-toggle"), null);
  fireEvent.click(screen.getByRole("tab", { name: "Folders" }));
  const file = row(path);
  const headings = () =>
    Array.from(sidebar().querySelectorAll<HTMLElement>(".tree-chapter"));
  const toggle = () =>
    within(file).getByRole("button", { name: /headings for/ });
  assert.equal(file.getAttribute("aria-expanded"), "false");
  assert.equal(
    api.calls.some((call) => call.path === `/api/docs/${idOf(path)}`),
    false,
  );
  fireEvent.click(toggle());
  await waitFor(() =>
    assert.deepEqual(
      headings().map((h) => h.textContent),
      ["Intro", "Detail", "End"],
    ),
  );
  assert.equal(workspace.id, idOf("Doc 4.md"));
  assert.equal(file.getAttribute("aria-expanded"), "true");
  assert.equal(
    headings()[0].style.paddingLeft,
    headings()[2].style.paddingLeft,
  );
  assert.ok(
    parseInt(headings()[1].style.paddingLeft) >
      parseInt(headings()[0].style.paddingLeft),
  );
  press("ArrowRight");
  assert.ok(
    document.activeElement === headings()[0],
    "Right enters the outline",
  );
  assert.equal(
    sidebar().querySelectorAll('[role="treeitem"][tabindex="0"]').length,
    1,
  );
  press("ArrowDown");
  assert.ok(
    document.activeElement === headings()[1],
    "Down reaches the next heading",
  );
  press("ArrowDown");
  press("ArrowDown");
  press("ArrowUp");
  assert.ok(
    document.activeElement === headings()[2],
    "Up enters the previous file at its last heading",
  );
  press("Delete");
  assert.equal(
    api.calls.some((call) => call.method === "DELETE"),
    false,
  );
  press("ArrowLeft");
  assert.ok(document.activeElement === file, "Left returns to the file");
  press("ArrowLeft");
  assert.equal(headings().length, 0);
  press("ArrowRight");
  await waitFor(() => assert.equal(headings().length, 3));
  press("ArrowDown");
  press("Enter");
  await opened(path);
  assert.equal(workspace.chapter.target.title, "Intro");
  assert.equal(workspace.sidebar, false);

  const view = EditorView.findFromDOM(
    screen.getByRole("textbox", { name: "Markdown document" }),
  )!;
  act(() => {
    view.dispatch({
      changes: { from: view.state.doc.length, insert: "\n\n## New section" },
    });
  });
  openSidebar();
  await waitFor(() =>
    assert.equal(headings().at(-1)?.textContent, "New section"),
  );
  fireEvent.click(headings().at(-1)!);
  await waitFor(() => assert.equal(workspace.sidebar, false));
  assert.equal(workspace.id, idOf(path));
  assert.equal(workspace.chapter.target.title, "New section");
});

test("empty outlines stay collapsible and reopening retries a failed read", async () => {
  const api = await open("Doc 4.md", { narrow: false });
  openSidebar();
  fireEvent.click(screen.getByRole("tab", { name: "Folders" }));
  const path = "Doc 2.md";
  const file = row(path);
  api.fail(`GET /api/docs/${idOf(path)}`, 503, "Unavailable");
  fireEvent.click(within(file).getByRole("button", { name: /Show headings/ }));
  await within(sidebar()).findByText("Headings unavailable");
  assert.equal(workspace.id, idOf("Doc 4.md"));
  fireEvent.click(within(file).getByRole("button", { name: /Hide headings/ }));
  fireEvent.click(within(file).getByRole("button", { name: /Show headings/ }));
  await within(sidebar()).findByText("No headings");
  fireEvent.click(within(file).getByRole("button", { name: /Hide headings/ }));
  assert.equal(within(sidebar()).queryByText("No headings"), null);
});
