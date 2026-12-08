import { before, after, afterEach, test } from "node:test";
import assert from "node:assert/strict";
import { workspaceDOM } from "./fixtures/workspace-dom.ts";
import React from "react";
import { fileApi } from "./fixtures/file-api.ts";

// Back and Forward move between the documents someone opened, as each
// document has its own address.
let render, fireEvent, screen, waitFor, cleanup, act;
let WorkspaceView, useWorkspace, DraftJournal;
let api: ReturnType<typeof fileApi>;
let workspace;

before(async () => {
  workspaceDOM();
  ({ render, fireEvent, screen, waitFor, cleanup, act } =
    await import("@testing-library/react"));
  ({ WorkspaceView } = await import("../src/app.tsx"));
  ({ useWorkspace } = await import("../src/workspace.ts"));
  ({ DraftJournal } = await import("../src/drafts.ts"));
});
afterEach(() => {
  cleanup();
  for (const key of ["locdoc.sidebarView", "locdoc.document"])
    localStorage.removeItem(key);
});
after(() => window.close());

function App() {
  workspace = useWorkspace();
  return <WorkspaceView workspace={workspace} />;
}
const row = (path: string) =>
  document.querySelector<HTMLElement>(`[role="treeitem"][data-path="${path}"]`)!;
const shown = () => ({
  id: workspace.id,
  address: location.pathname,
  title: document.title,
});
// jsdom traverses history in a later task, as browsers do. Without an entry
// of this page to go to, no popstate comes.
const traverse = async (step: () => void) => {
  let timer;
  const moved = new Promise<void>((resolve, reject) => {
    window.addEventListener("popstate", () => resolve(), { once: true });
    timer = setTimeout(
      () => reject(new Error("no history entry of this page to go to")),
      2000,
    );
  });
  step();
  try {
    await moved;
  } finally {
    clearTimeout(timer);
  }
};

test("Back and Forward reopen the documents chosen in the sidebar", async () => {
  history.replaceState(null, "", "/");
  api = fileApi(["Notes/", "Notes/Plan.md", "Script.fountain", "todo.txt"]);
  globalThis.fetch = api.fetch as typeof fetch;
  localStorage.setItem("locdoc.sidebarView", "folders");
  localStorage.setItem("locdoc.document", "notes-plan-md");
  render(<App />);
  await waitFor(() =>
    assert.deepEqual(shown(), {
      id: "notes-plan-md",
      address: "/d/notes-plan-md",
      title: "Plan · locdoc",
    }),
  );
  // The document the workspace opened by itself takes the address it
  // opened with: Back leaves Locdoc from there.
  const start = history.length;
  fireEvent.click(row("Script.fountain"));
  await waitFor(() =>
    assert.deepEqual(shown(), {
      id: "script-fountain",
      address: "/d/script-fountain",
      title: "Script · locdoc",
    }),
  );
  fireEvent.click(row("todo.txt"));
  await waitFor(() => assert.equal(location.pathname, "/d/todo-txt"));
  assert.equal(history.length, start + 2, "each chosen document adds one entry");

  await traverse(() => history.back());
  await waitFor(() =>
    assert.deepEqual(shown(), {
      id: "script-fountain",
      address: "/d/script-fountain",
      title: "Script · locdoc",
    }),
  );
  await traverse(() => history.back());
  await waitFor(() =>
    assert.deepEqual(shown(), {
      id: "notes-plan-md",
      address: "/d/notes-plan-md",
      title: "Plan · locdoc",
    }),
  );
  await traverse(() => history.forward());
  await waitFor(() => assert.equal(workspace.id, "script-fountain"));
  assert.equal(location.pathname, "/d/script-fountain");
  assert.equal(history.length, start + 2, "going back and forward adds no entries");

  // Choosing a document after going back replaces what was ahead.
  fireEvent.click(row("Notes"));
  fireEvent.click(row("Notes/Plan.md"));
  // Selection changes before the asynchronous open commits its address.
  // Check the complete navigation together, as on the first open above.
  await waitFor(() =>
    assert.deepEqual(shown(), {
      id: "notes-plan-md",
      address: "/d/notes-plan-md",
      title: "Plan · locdoc",
    }),
  );
  assert.equal(history.length, start + 2);
  await traverse(() => history.back());
  await waitFor(() => assert.equal(workspace.id, "script-fountain"));
});

test("a document that cannot store its drafts keeps its address when Back is pressed", async () => {
  history.replaceState(null, "", "/");
  api = fileApi(["a.md", "b.md"]);
  globalThis.fetch = api.fetch as typeof fetch;
  localStorage.setItem("locdoc.document", "a-md");
  render(<App />);
  await waitFor(() => assert.equal(location.pathname, "/d/a-md"));
  fireEvent.click(row("b.md"));
  await waitFor(() => assert.equal(workspace.id, "b-md"));
  await waitFor(() => assert.equal(location.pathname, "/d/b-md"));
  const start = history.length;
  const flush = DraftJournal.prototype.flush;
  DraftJournal.prototype.flush = () =>
    Promise.reject(new Error("storage is unavailable"));
  try {
    await traverse(() => history.back());
    await waitFor(() =>
      assert.match(
        screen.getByRole("alert").textContent,
        /Could not store unsaved changes/,
      ),
    );
  } finally {
    DraftJournal.prototype.flush = flush;
  }
  assert.equal(workspace.id, "b-md", "the document stays open");
  assert.equal(location.pathname, "/d/b-md", "its address comes back");
  assert.equal(history.length, start, "in place of the entry ahead");
  // Back tries again once the drafts can be stored.
  await traverse(() => history.back());
  await waitFor(() => assert.equal(workspace.id, "a-md"));
  assert.equal(location.pathname, "/d/a-md");
});

async function tabWorkspace() {
  const { renderHook } = await import("@testing-library/react");
  api = fileApi(["a.md", "b.md", "c.md", "d.md", "e.md"]);
  globalThis.fetch = api.fetch as typeof fetch;
  const hook = renderHook(() => useWorkspace());
  await waitFor(() => assert.equal(hook.result.current.entries.length, 5));
  return hook;
}

test("tabs focus existing documents, replace in place and restore in this browser session", async () => {
  history.replaceState(null, "", "/");
  localStorage.setItem("locdoc.document", "a-md");
  const first = await tabWorkspace();
  try {
    const { openTab, activateTab, navigate, closeTab } = first.result.current;
    act(() => {
      openTab("b-md");
      openTab("c-md");
      openTab("d-md");
      openTab("e-md");
    });
    const all = ["a-md", "b-md", "c-md", "d-md"];
    assert.deepEqual(first.result.current.tabs, all);
    assert.equal(first.result.current.id, "d-md");
    act(() => openTab("c-md"));
    assert.deepEqual(first.result.current.tabs, all);
    assert.equal(location.pathname, "/d/c-md");
    const unexpected = async () => assert.fail("this document stays mounted");
    await act(async () => {
      assert.equal(await navigate("c-md", "b-md", unexpected), true);
    });
    assert.equal(location.pathname, "/d/b-md");
    assert.deepEqual(first.result.current.tabs, all);
    let flushed = 0;
    await act(async () => {
      assert.equal(
        await navigate("b-md", "e-md", async () => {
          flushed++;
        }),
        true,
      );
    });
    assert.equal(flushed, 1);
    assert.deepEqual(first.result.current.tabs, [
      "a-md",
      "e-md",
      "c-md",
      "d-md",
    ]);
    await act(async () => {
      assert.equal(await closeTab("e-md", async () => {}), true);
    });
    assert.equal(first.result.current.id, "c-md", "prefer the next neighbor");
    act(() => activateTab("a-md"));
    const length = history.length;
    await act(async () => {
      assert.equal(await closeTab("d-md", async () => {}), true);
    });
    assert.equal(first.result.current.id, "a-md");
    assert.equal(
      history.length,
      length,
      "closing a background tab preserves history",
    );
    assert.equal(localStorage.getItem("locdoc.document"), "a-md");
    first.unmount();
    const restored = await tabWorkspace();
    assert.deepEqual(restored.result.current.tabs, ["a-md", "c-md"]);
    assert.equal(restored.result.current.id, "a-md");
    act(() => restored.result.current.activateTab("c-md"));
    await act(async () => {
      assert.equal(
        await restored.result.current.closeTab("c-md", async () => {}),
        true,
      );
      assert.equal(
        await restored.result.current.closeTab("a-md", unexpected),
        false,
      );
    });
    assert.equal(
      restored.result.current.id,
      "a-md",
      "fall back to the previous neighbor",
    );
    assert.deepEqual(restored.result.current.tabs, ["a-md"]);
    assert.equal(window.sessionStorage.getItem("locdoc.tabs.owner"), null);
  } finally {
    cleanup();
    window.sessionStorage.clear();
  }
});

test("failed or superseded draft prepares cannot remove a tab or redirect a later choice", async () => {
  history.replaceState(null, "", "/");
  localStorage.setItem("locdoc.document", "a-md");
  const { result } = await tabWorkspace();
  try {
    const { openTab, activateTab, closeTab, navigate } = result.current;
    act(() => openTab("b-md"));
    const fail = async () => {
      throw Error("cannot store drafts");
    };
    await assert.rejects(closeTab("a-md", fail), /cannot store drafts/);
    await assert.rejects(navigate("b-md", "c-md", fail), /cannot store drafts/);
    assert.deepEqual(result.current.tabs, ["a-md", "b-md"]);
    assert.equal(result.current.id, "b-md");

    const delayed = Promise.withResolvers<void>();
    const pending = closeTab("a-md", () => delayed.promise);
    act(() => activateTab("a-md"));
    delayed.resolve();
    assert.equal(await pending, false);
    const later = Promise.withResolvers<void>();
    const replacing = navigate("a-md", "c-md", () => later.promise);
    act(() => {
      activateTab("b-md");
      activateTab("a-md");
    });
    later.resolve();
    assert.equal(await replacing, false);
    assert.deepEqual(result.current.tabs, ["a-md", "b-md"]);
    assert.equal(location.pathname, "/d/a-md");
  } finally {
    cleanup();
    window.sessionStorage.clear();
  }
});

test("blocked session storage leaves tabs and navigation usable", async () => {
  history.replaceState(null, "", "/");
  localStorage.setItem("locdoc.document", "a-md");
  const storage = Object.getOwnPropertyDescriptor(window, "sessionStorage")!;
  Object.defineProperty(window, "sessionStorage", {
    configurable: true,
    get() {
      throw Error("storage blocked");
    },
  });
  try {
    const { result } = await tabWorkspace();
    act(() => result.current.openTab("b-md"));
    assert.deepEqual(result.current.tabs, ["a-md", "b-md"]);
    assert.equal(location.pathname, "/d/b-md");
  } finally {
    cleanup();
    Object.defineProperty(window, "sessionStorage", storage);
  }
});

test("owner tabs wait for sign-in and survive the login prompt", async () => {
  const { renderHook } = await import("@testing-library/react");
  history.replaceState(null, "", "/");
  localStorage.setItem("locdoc.document", "a-md");
  const saved = JSON.stringify(["a-md", "b-md"]);
  window.sessionStorage.setItem("locdoc.tabs.owner", saved);
  globalThis.fetch = async () =>
    Response.json({ owner: false, root: "", guest: "guest" });
  try {
    const signedOut = renderHook(() => useWorkspace());
    await waitFor(() =>
      assert.equal(signedOut.result.current.config?.owner, false),
    );
    assert.deepEqual(signedOut.result.current.tabs, ["a-md"]);
    assert.equal(window.sessionStorage.getItem("locdoc.tabs.owner"), saved);
    signedOut.unmount();
    const owner = await tabWorkspace();
    assert.deepEqual(owner.result.current.tabs, ["a-md", "b-md"]);
  } finally {
    cleanup();
    window.sessionStorage.clear();
  }
});
