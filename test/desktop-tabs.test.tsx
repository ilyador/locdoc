import { after, afterEach, before, test } from "node:test";
import assert from "node:assert/strict";
import React from "react";
import { workspaceDOM } from "./fixtures/workspace-dom.ts";
import { fileApi } from "./fixtures/file-api.ts";

let render, fireEvent, waitFor, cleanup, act;
let WorkspaceView, useWorkspace, EditorView;
let workspace;

before(async () => {
  workspaceDOM();
  Object.defineProperty(globalThis, "sessionStorage", {
    configurable: true,
    get: () => window.sessionStorage,
  });
  window.matchMedia = (query) =>
    ({
      matches:
        query.includes("pointer: fine") && query.includes("hover: hover"),
      addEventListener() {},
      removeEventListener() {},
    }) as MediaQueryList;
  ({ render, fireEvent, waitFor, cleanup, act } =
    await import("@testing-library/react"));
  ({ WorkspaceView } = await import("../src/app.tsx"));
  ({ useWorkspace } = await import("../src/workspace.ts"));
  ({ EditorView } = await import("@codemirror/view"));
});
afterEach(() => {
  cleanup();
  localStorage.clear();
  sessionStorage.clear();
});
after(() => window.close());

function App() {
  workspace = useWorkspace();
  return <WorkspaceView workspace={workspace} />;
}

const row = (name: string) =>
  document.querySelector<HTMLElement>(
    `[role="treeitem"][data-path="${name}.md"]`,
  )!;
const contents = () => [
  ...document.querySelectorAll<HTMLElement>(".cm-content"),
];
const pane = (content: HTMLElement) => content.closest<HTMLElement>("main")!;
const button = (label: string) =>
  document.querySelector<HTMLButtonElement>(`button[aria-label="${label}"]`)!;
const divider = () =>
  document.querySelector<HTMLElement>(
    '[aria-label="Resize documents 1 and 2"]',
  )!;

async function split(first: string, second: string) {
  history.replaceState(null, "", "/");
  globalThis.fetch = fileApi([first + ".md", second + ".md"])
    .fetch as typeof fetch;
  localStorage.setItem("locdoc.document", first + "-md");
  const page = render(<App />);
  await waitFor(() => assert.equal(contents().length, 1));
  const original = contents()[0];
  fireEvent.click(row(second), { ctrlKey: true });
  await waitFor(() => assert.equal(contents().length, 2));
  assert.ok(
    original === contents()[0],
    "opening a split keeps the first editor mounted",
  );
  assert.ok(divider(), "desktop panes share a resize handle");
  assert.equal(workspace.id, second + "-md");
  return page;
}

test("pointer and keyboard focus route the shared toolbar without losing the other editor or selection", async () => {
  await split("alpha", "beta");
  const [a, b] = contents();
  const first = EditorView.findFromDOM(a)!;
  const second = EditorView.findFromDOM(b)!;
  act(() => {
    second.focus();
    second.dispatch({ selection: { anchor: 5, head: 9 } });
    first.dispatch({ selection: { anchor: 0, head: 5 } });
  });
  fireEvent.pointerDown(a);
  assert.equal(workspace.id, "alpha-md");
  assert.equal(location.pathname, "/d/alpha-md");
  assert.equal(
    document.querySelectorAll('button[aria-label="Bold"]').length,
    1,
  );
  fireEvent.click(button("Bold"));
  assert.equal(first.state.doc.toString(), "**alpha** text");
  assert.equal(second.state.doc.toString(), "beta text");
  assert.deepEqual(
    [second.state.selection.main.anchor, second.state.selection.main.head],
    [5, 9],
  );
  act(() => second.focus());
  assert.equal(workspace.id, "beta-md");
  assert.equal(location.pathname, "/d/beta-md");
  fireEvent.click(button("Italic"));
  assert.equal(second.state.doc.toString(), "beta *text*");
  assert.equal(first.state.doc.toString(), "**alpha** text");
  assert.ok(
    contents()[0] === a && contents()[1] === b,
    "both editors survive focus changes",
  );
});

test("increasing text size applies only to the active Markdown pane", async () => {
  await split("small", "large");
  const [a, b] = contents();
  const size = (content: HTMLElement) =>
    parseFloat(pane(content).style.getPropertyValue("--doc-size"));
  const before = [size(a), size(b)];
  assert.ok(before.every(Number.isFinite));
  fireEvent.click(button("Increase text size"));
  assert.deepEqual([size(a), size(b)], [before[0], before[1] + 1]);
  fireEvent.click(pane(a).querySelector(".document-tab-name")!);
  assert.equal(workspace.id, "small-md");
  assert.equal(
    document.querySelector('[aria-label="Text size"]')?.textContent,
    String(before[0]),
  );
  assert.deepEqual([size(a), size(b)], [before[0], before[1] + 1]);
});

test("keyboard resizing survives reopening and closing a tab keeps the remaining editor mounted", async () => {
  const page = await split("left", "right");
  Object.defineProperty(divider().closest(".document-deck"), "clientWidth", {
    value: 1200,
  });
  const width = () => Number(divider().getAttribute("aria-valuenow"));
  assert.equal(width(), 50);
  fireEvent.keyDown(divider(), { key: "ArrowRight" });
  assert.equal(width(), 52);
  page.unmount();
  render(<App />);
  await waitFor(() => assert.equal(contents().length, 2));
  assert.equal(workspace.id, "right-md");
  assert.equal(width(), 52);
  fireEvent.keyDown(divider(), { key: "Enter" });
  assert.equal(width(), 50);
  const [left] = contents();
  fireEvent.click(button("Close tab right"));
  await waitFor(() => assert.equal(contents().length, 1));
  assert.equal(location.pathname, "/d/left-md");
  assert.ok(contents()[0] === left, "closing the split preserves the neighbor");
  assert.ok(!divider());
});

test("an internal link can open beside the source and respects the four-document limit", async () => {
  const { LinkPreview } = await import("../src/link-preview.tsx");
  globalThis.fetch = async () =>
    Response.json({
      kind: "document",
      owner: true,
      id: "next",
      title: "Notes",
      url: "/d/next",
    });
  const opened: string[] = [];
  const preview = (tabs: string[]) => (
    <LinkPreview
      target={{
        url: "https://example.org/d/next",
        label: "Notes",
        rect: { left: 10, bottom: 40 },
      }}
      source="source"
      onClose={() => {}}
      onDocument={() => assert.fail("should keep the source open")}
      tabActions={{ tabs, openTab: (id) => opened.push(id) }}
    />
  );
  const page = render(preview(["source", "b", "c", "d"]));
  const action = () =>
    page.container.querySelector<HTMLButtonElement>(".link-preview-tab");
  await waitFor(() => assert.ok(action()?.disabled));
  page.rerender(preview(["source", "b", "c", "next"]));
  fireEvent.click(action()!);
  assert.deepEqual(opened, ["next"]);
});
