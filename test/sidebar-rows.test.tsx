import { after, afterEach, before, test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { JSDOM } from "jsdom";
import React from "react";

// jsdom applies no layout and only matches screen media, so these tests read
// the cascade the app stylesheet gives each part of a row: as written for a
// desktop with a fine pointer, and with the touch and narrow rules applied.
const stylesheet = readFileSync(
  new URL("../src/style.css", import.meta.url),
  "utf8",
);
const touch = stylesheet.replace(/@media ([^{]+)\{/g, (rule, query) =>
  /pointer: coarse|max-width: 760px/.test(query) && !/min-width/.test(query)
    ? "@media screen {"
    : rule,
);

let render, cleanup, fireEvent;
let DocumentSidebar, useFileActions;
let style: HTMLStyleElement;
before(async () => {
  const dom = new JSDOM(
    "<!doctype html><html><head><style></style></head><body></body></html>",
    { url: "http://localhost/", pretendToBeVisual: true },
  );
  for (const key of [
    "window",
    "document",
    "location",
    "history",
    "localStorage",
    "navigator",
    "Node",
    "Element",
    "HTMLElement",
    "MutationObserver",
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
  window.matchMedia = () =>
    ({
      matches: false,
      addEventListener() {},
      removeEventListener() {},
    }) as any;
  style = document.querySelector("style")!;
  globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  ({ render, cleanup, fireEvent } = await import("@testing-library/react"));
  ({ DocumentSidebar } = await import("../src/document-sidebar.tsx"));
  ({ useFileActions } = await import("../src/file-actions.ts"));
});
afterEach(() => {
  cleanup();
  document.documentElement.removeAttribute("data-keyboard-open");
});
after(() => window.close());

const entries = [
  { id: null, path: "Notes", kind: "folder", shared: false },
  {
    id: "trip",
    path: "Notes/Renamed outline for the trip.md",
    kind: "file",
    shared: true,
    modified: 1_700_000_000,
  },
  {
    id: "list",
    path: "Shopping list.txt",
    kind: "file",
    shared: false,
    modified: 1_700_000_100,
  },
];

function Sidebar({
  view,
  tabActions,
  owner = true,
  choose = () => {},
}: {
  view: "date" | "folders";
  tabActions?: { tabs: string[]; openTab: (id: string) => void };
  owner?: boolean;
  choose?: (entry: { id: string }) => void;
}) {
  const files = useFileActions({
    owner,
    root: "/tmp/fixture",
    entries,
    patchEntries() {},
    async loadTree() {},
    currentId: () => "trip",
    navigate: async () => true,
    setExpanded() {},
    view,
    setView() {},
    setQuery() {},
    setSidebar() {},
  });
  return (
    <aside className="sidebar">
      <DocumentSidebar
        entries={entries}
        id="trip"
        query=""
        view={view}
        setView={() => {}}
        expanded={new Set(["Notes"])}
        toggleFolder={() => {}}
        choose={choose}
        tabActions={tabActions}
        shareFolder={owner ? () => {} : undefined}
        fileActions={files}
        prepare={async () => {}}
      />
      <div className="sidebar-bottom">Workspace information</div>
    </aside>
  );
}

test("desktop row menus and modifiers open tabs without changing ordinary navigation", () => {
  for (const view of ["folders", "date"] as const) {
    const calls: string[] = [];
    const page = render(
      <Sidebar
        view={view}
        choose={({ id }) => calls.push("choose " + id)}
        tabActions={{
          tabs: ["trip"],
          openTab: (id) => calls.push("tab " + id),
        }}
      />,
    );
    const file = page.container.querySelector(
      '[data-path="Shopping list.txt"]',
    )!;
    fireEvent.click(file);
    fireEvent.click(file, { ctrlKey: true });
    fireEvent.click(file, { metaKey: true });
    fireEvent.keyDown(file, { key: "Enter", ctrlKey: true });
    fireEvent.contextMenu(file);
    assert.ok(page.getByRole("menuitem", { name: /Rename/ }));
    fireEvent.click(page.getByRole("menuitem", { name: /Open in tab/ }));
    assert.deepEqual(calls, [
      "choose list",
      "tab list",
      "tab list",
      "tab list",
      "tab list",
    ]);
    if (view === "folders") {
      fireEvent.contextMenu(
        page.container.querySelector('[data-path="Notes"]')!,
      );
      assert.ok(page.queryByRole("menuitem", { name: /Open in tab/ }) === null);
    }
    cleanup();
  }
});

test("shared folders expose only tab navigation and explain the limit without replacing a document", () => {
  const opened: string[] = [];
  const openTab = (id: string) => opened.push(id);
  const sidebar = (tabs?: string[]) => (
    <Sidebar
      view="folders"
      owner={false}
      tabActions={tabs && { tabs, openTab }}
      choose={({ id }) => opened.push("choose " + id)}
    />
  );
  const page = render(sidebar());
  const file = page.container.querySelector('[data-path="Shopping list.txt"]')!;
  assert.ok(file.querySelector(".tree-more") === null);
  fireEvent.click(file, { ctrlKey: true });
  page.rerender(sidebar(["trip"]));
  fireEvent.click(file.querySelector(".tree-more")!);
  assert.equal(page.getAllByRole("menuitem").length, 1);
  fireEvent.click(page.getByRole("menuitem", { name: /Open in tab/ }));

  page.rerender(sidebar(["trip", "b", "c", "d"]));
  fireEvent.click(file, { metaKey: true });
  const full = page.getByRole("menuitem", { name: /Close a tab .*4 max/ });
  assert.equal(full.getAttribute("aria-disabled"), "true");
  fireEvent.click(full);
  fireEvent.keyDown(document.activeElement!, { key: "Escape" });
  fireEvent.keyDown(file, { key: "ContextMenu" });
  fireEvent.keyDown(document.activeElement!, { key: "Escape" });
  assert.ok(
    document.activeElement === file,
    "Escape returns to the row at the limit",
  );
  fireEvent.click(page.container.querySelector('[data-path^="Notes/"]')!, {
    ctrlKey: true,
  });
  assert.deepEqual(opened, ["choose list", "list", "trip"]);
});

function rowStyles(view: "date" | "folders", path: string) {
  const page = render(<Sidebar view={view} />);
  const row = page.container.querySelector(`[data-path="${path}"]`)!;
  // Folder rows have no time, and only By date rows show a folder.
  const css = (selector: string) => {
    const element = row.querySelector(selector);
    return element ? getComputedStyle(element) : null;
  };
  return {
    row: getComputedStyle(row),
    name: css(".doc-name")!,
    label: css(".doc-label")!,
    meta: css(".doc-meta")!,
    actions: css(".tree-actions")!,
    more: row.querySelector(".tree-more"),
    path: css("small"),
  };
}

test("on touch and narrow layouts By date puts time and the folder path below the title", () => {
  style.textContent = touch;
  const file = rowStyles("date", "Notes/Renamed outline for the trip.md");
  assert.equal(file.row.display, "grid");
  assert.equal(
    file.row.gridTemplateAreas.replace(/\s+/g, " "),
    '"icon title title actions" "icon meta path actions"',
  );
  assert.equal(file.name.display, "contents");
  assert.equal(file.label.gridArea, "title");
  assert.equal(file.meta.gridArea, "meta");
  assert.equal(file.path!.gridArea, "path");
  assert.ok(file.more);
  assert.equal(file.actions.gridArea, "actions");
  assert.equal(file.actions.opacity, "1");
  assert.equal(file.actions.pointerEvents, "auto");
});

test("on touch and narrow layouts Folders keeps the title, time and More on one row", () => {
  style.textContent = touch;
  const file = rowStyles("folders", "Notes/Renamed outline for the trip.md");
  assert.equal(file.row.display, "flex");
  assert.equal(file.row.alignItems, "center");
  assert.equal(file.name.flexGrow, "1");
  assert.equal(file.name.minWidth, "0px");
  assert.equal(file.meta.flexShrink, "0");
  assert.ok(file.more);
  assert.equal(file.actions.position, "static");
  assert.equal(file.actions.opacity, "1");
  assert.equal(file.actions.pointerEvents, "auto");
  cleanup();

  const folder = rowStyles("folders", "Notes");
  assert.equal(folder.row.display, "flex");
  assert.equal(folder.actions.opacity, "1");
});

test("the keyboard gives the sidebar's footer space to its scrolling files", () => {
  style.textContent = touch;
  const page = render(<Sidebar view="folders" />);
  const list = page.container.querySelector<HTMLElement>(".file-tree")!;
  const footer = page.container.querySelector<HTMLElement>(".sidebar-bottom")!;
  assert.notEqual(getComputedStyle(footer).display, "none");
  document.documentElement.setAttribute("data-keyboard-open", "");
  assert.equal(getComputedStyle(footer).display, "none");
  assert.equal(getComputedStyle(list).display, "flex");
  assert.equal(getComputedStyle(list).overflowY, "auto");
  document.documentElement.removeAttribute("data-keyboard-open");
  assert.notEqual(getComputedStyle(footer).display, "none", "closing restores the footer");
});

test("the list keeps its scroll offset when an edited document moves to the top of By date", () => {
  // React keeps the moved row's element and moves the rows above it after it;
  // the browser's scroll anchoring would then follow that row to the top.
  for (const css of [stylesheet, touch]) {
    style.textContent = css;
    for (const view of ["date", "folders"] as const) {
      const page = render(<Sidebar view={view} />);
      const list = page.container.querySelector(".file-tree")!;
      assert.equal(getComputedStyle(list).overflowY, "auto", view);
      assert.equal(getComputedStyle(list).overflowAnchor, "none", view);
      cleanup();
    }
  }
});

test("desktop date rows give the title its own line and keep actions available on hover", () => {
  style.textContent = stylesheet;
  for (const view of ["date", "folders"] as const) {
    const file = rowStyles(view, "Notes/Renamed outline for the trip.md");
    if (view === "date") {
      assert.equal(file.row.display, "grid");
      assert.equal(file.name.display, "contents");
      assert.equal(file.meta.gridArea, "meta");
      assert.equal(file.path!.gridArea, "path");
    } else {
      assert.equal(file.row.display, "flex");
      assert.equal(file.meta.marginLeft, "auto");
    }
    assert.equal(file.actions.position, "absolute", view);
    assert.equal(file.actions.opacity, "0", view);
    const row = document.querySelector(".tree-item.file")!;
    row.classList.add("menu-open");
    const shown = getComputedStyle(row.querySelector(".tree-actions")!);
    assert.equal(shown.position, "static", "visible actions have their own space");
    assert.equal(shown.opacity, "1");
    cleanup();
  }
});
