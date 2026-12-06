import { before, after, afterEach, test } from "node:test";
import assert from "node:assert/strict";
import { JSDOM } from "jsdom";
import React from "react";
import * as Y from "yjs";
import { EditorState } from "@codemirror/state";
import { EditorView } from "@codemirror/view";
import { Awareness } from "y-protocols/awareness";
import { yUndoManagerKeymap } from "y-codemirror.next";
import { commentParser } from "../src/comment-syntax";
import { MarkdownEditor } from "../src/editor";
import type { EditorHandle } from "../src/editor-types";
import { toggleInlineFormat } from "../src/inline-format";

function format(
  source: string,
  from: number,
  to: number,
  marker: "*" | "**" | "_",
  fountain = false,
) {
  const state = EditorState.create({
    doc: source,
    selection: { anchor: from, head: to },
  });
  return state.update(toggleInlineFormat(state, marker, fountain)).state;
}

test("repeating bold toggles off instead of multiplying asterisks in either format", () => {
  for (const fountain of [false, true]) {
    let state = format("sample words", 0, 12, "**", fountain);
    assert.equal(state.doc.toString(), "**sample words**");
    for (let n = 0; n < 20; n++) {
      state = state.update(toggleInlineFormat(state, "**", fountain)).state;
      assert.equal(
        state.doc.toString(),
        n % 2 === 0 ? "sample words" : "**sample words**",
      );
    }
  }
});

test("combined emphasis keeps the independent style and untouched literal stars", () => {
  const source = "The ***X*** marker. A literal \\* stays.";
  const at = source.indexOf("X");
  assert.equal(
    format(source, at, at + 1, "**").doc.toString(),
    "The *X* marker. A literal \\* stays.",
  );
  assert.equal(
    format(source, at, at + 1, "*").doc.toString(),
    "The **X** marker. A literal \\* stays.",
  );
  assert.equal(
    format("****sample words****", 4, 16, "**").doc.toString(),
    "sample words",
  );
  assert.equal(format("_quiet_", 1, 6, "_", true).doc.toString(), "quiet");
  assert.equal(format("*_quiet_*", 2, 7, "_", true).doc.toString(), "*quiet*");
});

test("partial and mixed selections split formatting without changing words or nested styles", () => {
  for (const [source, selected, expected] of [
    ["**hello world**", "hello", "hello **world**"],
    ["**hello world**", "world", "**hello** world"],
    ["**hello brave world**", "brave", "**hello** brave **world**"],
    ["**hello *world* more**", "world", "**hello** *world* **more**"],
  ]) {
    const from = source.indexOf(selected);
    assert.equal(
      format(source, from, from + selected.length, "**").doc.toString(),
      expected,
    );
  }
  assert.equal(format("a **b** c", 0, 9, "**").doc.toString(), "**a b c**");
  assert.equal(
    format("before\n\nafter", 0, 13, "**").doc.toString(),
    "**before**\n\n**after**",
  );
  assert.equal(
    format("*a text*", 1, 7, "_", true).doc.toString(),
    "*_a text_*",
  );
});

test("empty formatting pairs toggle back off at the caret", () => {
  let state = format("word", 4, 4, "**");
  assert.equal(state.doc.toString(), "word****");
  state = state.update(toggleInlineFormat(state, "**")).state;
  assert.equal(state.doc.toString(), "word");
  assert.equal(state.selection.main.head, 4);
});

test("ambiguous partial-character nested emphasis is refused without changing source", () => {
  const source = "***hello world***";
  const state = EditorState.create({
    doc: source,
    selection: { anchor: 4, head: 5 },
  });
  const errors: string[] = [];
  const next = state.update(
    toggleInlineFormat(state, "**", false, (error) => errors.push(error)),
  ).state;
  assert.equal(next.doc.toString(), source);
  assert.equal(errors.length, 1);
  assert.ok(errors[0].includes("nested formatting"));
});

test("formatting matrix preserves independent styles across word and character selections", () => {
  const project = (source: string) => {
    const spans: { kind: string; from: number; to: number }[] = [];
    commentParser.parse(source).iterate({
      enter(node) {
        if (node.name === "StrongEmphasis" || node.name === "Emphasis")
          spans.push({ kind: node.name, from: node.from, to: node.to });
      },
    });
    return [...source.matchAll(/[a-z]/g)].map((match) => ({
      char: match[0],
      at: match.index,
      bold: spans.some(
        (span) =>
          span.kind === "StrongEmphasis" &&
          span.from <= match.index &&
          match.index < span.to,
      ),
      italic: spans.some(
        (span) =>
          span.kind === "Emphasis" &&
          span.from <= match.index &&
          match.index < span.to,
      ),
    }));
  };
  let cases = 0;
  for (const source of [
    "**hello world**",
    "***hello world***",
    "**hello *world* more**",
    "*hello **world** more*",
    "a **b** c",
    "*hello* more",
    "**hello** **world**",
  ]) {
    const before = project(source);
    for (let start = 0; start < before.length; start++)
      for (let end = start; end < before.length; end++)
        for (const marker of ["*", "**"] as const) {
          cases++;
          const key = marker === "**" ? "bold" : "italic";
          const other = key === "bold" ? "italic" : "bold";
          const remove = before
            .slice(start, end + 1)
            .every((part) => part[key]);
          const state = EditorState.create({
            doc: source,
            selection: { anchor: before[start].at, head: before[end].at + 1 },
          });
          let refused = false;
          const next = state
            .update(
              toggleInlineFormat(state, marker, false, () => {
                refused = true;
              }),
            )
            .state.doc.toString();
          if (refused) {
            assert.equal(next, source);
            continue;
          }
          const after = project(next);
          assert.equal(after.length, before.length);
          for (let n = 0; n < before.length; n++) {
            assert.equal(after[n].char, before[n].char);
            assert.equal(after[n][other], before[n][other]);
            assert.equal(
              after[n][key],
              n >= start && n <= end ? !remove : before[n][key],
            );
          }
        }
  }
  assert.equal(cases, 852);
});

let dom: JSDOM;
let render: typeof import("@testing-library/react").render;
let act: typeof import("@testing-library/react").act;
let cleanup: typeof import("@testing-library/react").cleanup;
let waitFor: typeof import("@testing-library/react").waitFor;
before(async () => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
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
  globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  ({ render, act, cleanup, waitFor } = await import("@testing-library/react"));
});
afterEach(() => cleanup());
after(() => dom.window.close());

function mount(source: string, path = "Note.md") {
  const ydoc = new Y.Doc();
  const text = ydoc.getText("content");
  text.insert(0, source);
  const awareness = new Awareness(ydoc);
  const ref = React.createRef<EditorHandle>();
  const errors: string[] = [];
  const page = render(
    <MarkdownEditor
      ref={ref}
      ydoc={ydoc}
      provider={{ awareness } as any}
      editable
      id="integrity-fixture"
      path={path}
      onChange={() => {}}
      onComment={() => {}}
      onUpload={() => {}}
      onIntegrityError={(message) => errors.push(message)}
    />,
  );
  const view = EditorView.findFromDOM(
    page.container.querySelector(".cm-editor")!,
  )!;
  return {
    text,
    ydoc,
    ref,
    view,
    errors,
    close() {
      page.unmount();
      awareness.destroy();
      ydoc.destroy();
    },
  };
}

test("a first click leaves Chromium free to focus and spellcheck the whole editor", async () => {
  // CodeMirror detects the browser at module load. Use a fresh instance for
  // this case so other tests keep their normal platform.
  const agent = Object.getOwnPropertyDescriptor(navigator, "userAgent");
  Object.defineProperty(navigator, "userAgent", {
    configurable: true,
    value: "Chrome/140",
  });
  const moduleURL = import.meta.resolve("@codemirror/view");
  const { EditorView: ChromeView } = await import(moduleURL + "?chrome");
  const view = new ChromeView({
    parent: document.body,
    doc: "Mispelled words here.\nType here.",
    extensions: ChromeView.contentAttributes.of({ spellcheck: "true" }),
  });
  try {
    // jsdom does not reflect these editable attributes.
    Object.defineProperties(view.contentDOM, {
      isContentEditable: { value: true },
      spellcheck: { value: true },
    });
    // jsdom has no layout for CodeMirror's modified-click hit testing.
    view.posAndSideAtCoords = () => ({ pos: 3, assoc: 1 });
    const click = new window.MouseEvent("mousedown", {
      bubbles: true,
      cancelable: true,
      button: 0,
    });
    view.contentDOM.lastElementChild!.dispatchEvent(click);
    assert.equal(click.defaultPrevented, false);
    assert.ok(
      document.activeElement !== view.contentDOM,
      "Avoid scripted focus",
    );
    const extend = new window.MouseEvent("mousedown", {
      bubbles: true,
      cancelable: true,
      button: 0,
      detail: 1,
      shiftKey: true,
    });
    view.contentDOM.lastElementChild!.dispatchEvent(extend);
    assert.equal(extend.defaultPrevented, true);
    assert.equal(view.state.selection.main.to, 3);
    document.dispatchEvent(new window.MouseEvent("mouseup"));
  } finally {
    view.destroy();
    if (agent) Object.defineProperty(navigator, "userAgent", agent);
    else Reflect.deleteProperty(navigator, "userAgent");
  }
});

async function pressBackspace(view: EditorView) {
  await act(async () => {
    view.contentDOM.dispatchEvent(
      new window.KeyboardEvent("keydown", {
        key: "Backspace",
        code: "Backspace",
        keyCode: 8,
        bubbles: true,
        cancelable: true,
      }),
    );
  });
}

// A live range, like a spelling marker, collapses when the entire text node
// is overwritten. Backspace should leave words on both sides anchored.
for (const padding of [0, 540]) {
  test(`Backspace preserves spelling anchors around a deletion (${padding} extra characters)`, async () => {
    const source = "mispelled " + "a".repeat(padding) + "xy wurds";
    const fixture = mount(source, "Script.fountain");
    const { view } = fixture;
    try {
      const caret = source.indexOf("y") + 1;
      act(() => {
        view.dispatch({ selection: { anchor: caret } });
        view.focus();
      });
      const anchors = ["mispelled", "wurds"].map((word) => {
        const { node, offset } = view.domAtPos(source.indexOf(word), 1);
        const range = document.createRange();
        range.setStart(node, offset);
        range.setEnd(node, offset + word.length);
        return range;
      });
      await pressBackspace(view);
      assert.equal(fixture.text.toString(), source.replace("xy", "x"));
      assert.equal(view.state.selection.main.head, caret - 1);
      assert.deepEqual(anchors.map(String), ["mispelled", "wurds"]);
    } finally {
      fixture.close();
    }
  });
}

// Native spelling marks belong to browser text nodes. Even reusing the node
// loses its marks if reconciliation writes its whole value after native input.
for (const [length, caret, side] of [
  [511, 511, -1],
  [512, 30, 1],
  [700, 0, 1],
  [700, 30, 1],
  [700, 512, -1],
  [700, 512, 1],
  [1024, 1024, -1],
]) {
  test(`native typing at ${caret} (side ${side}) in a ${length}-character paragraph preserves spelling anchors`, async () => {
    const source = "Some mispelled prose here. ".repeat(40).slice(0, length);
    const fixture = mount(source);
    const { view } = fixture;
    const mutations: MutationRecord[] = [];
    const observer = new MutationObserver((batch) => mutations.push(...batch));
    try {
      act(() => {
        view.dispatch({ selection: { anchor: caret } });
        view.focus();
      });
      const { node, offset } = view.domAtPos(caret, side);
      assert.ok(node instanceof window.Text, "The caret is in prose");
      const word = node.data.indexOf("mispelled");
      assert.ok(word >= 0, "The edited node contains a spelling anchor");
      window.getSelection()!.collapse(node, offset);
      observer.observe(view.contentDOM, { characterData: true, subtree: true });
      const input = { inputType: "insertText", data: "x", bubbles: true };
      await act(async () => {
        const allowed = view.contentDOM.dispatchEvent(
          new window.InputEvent("beforeinput", { ...input, cancelable: true }),
        );
        assert.ok(allowed, "The browser can insert the character");
        node.insertData(offset, "x");
        window.getSelection()!.collapse(node, offset + 1);
        view.contentDOM.dispatchEvent(new window.InputEvent("input", input));
      });
      const expected = source.slice(0, caret) + "x" + source.slice(caret);
      await waitFor(() => assert.equal(fixture.text.toString(), expected));
      assert.equal(view.state.doc.toString(), expected);
      assert.equal(view.state.selection.main.head, caret + 1);
      assert.ok(
        view.domAtPos(caret + 1, -1).node === node,
        "Keep the native input node",
      );
      const movedWord = caret - offset + word + (offset <= word ? 1 : 0);
      assert.ok(
        view.domAtPos(movedWord + 1).node === node,
        "Keep the spelling anchor",
      );
      mutations.push(...observer.takeRecords());
      assert.equal(
        mutations.length,
        1,
        "Only the browser writes the typed character",
      );
      // Deleting the typed character must also preserve marks in the tail
      // of a node that grew past CodeMirror's normal chunk size.
      const tail = document.createRange();
      const last = node.data.lastIndexOf("mispelled");
      tail.setStart(node, last);
      tail.setEnd(node, last + "mispelled".length);
      await pressBackspace(view);
      assert.equal(fixture.text.toString(), source);
      assert.equal(tail.toString(), "mispelled");
    } finally {
      observer.disconnect();
      fixture.close();
    }
  });
}

test("native autocorrection updates collaborative text without changing formatting or comments", async () => {
  const source = "A **teh** word.[[comment(ana): Keep this note]]";
  for (const path of ["Note.md", "Script.fountain", "Note.txt"]) {
    const fixture = mount(source, path);
    try {
      act(() => {
        fixture.view.dispatch({
          selection: { anchor: source.indexOf("teh") + 3 },
        });
        fixture.view.focus();
      });
      await act(async () => {
        const allowed = fixture.view.contentDOM.dispatchEvent(
          new window.InputEvent("beforeinput", {
            inputType: "insertReplacementText",
            data: "the",
            bubbles: true,
            cancelable: true,
          }),
        );
        assert.equal(allowed, true, "native correction is not intercepted");
        const walker = document.createTreeWalker(
          fixture.view.contentDOM,
          window.NodeFilter.SHOW_TEXT,
        );
        let word: Text | null = null;
        while (walker.nextNode()) {
          if (walker.currentNode.nodeValue?.includes("teh")) {
            word = walker.currentNode as Text;
            break;
          }
        }
        assert.ok(word, "the misspelled word is rendered");
        const offset = word.data.indexOf("teh");
        word.replaceData(offset, 3, "the");
        window.getSelection()!.collapse(word, offset + 3);
        fixture.view.contentDOM.dispatchEvent(
          new window.InputEvent("input", {
            inputType: "insertReplacementText",
            data: "the",
            bubbles: true,
          }),
        );
        await waitFor(() =>
          assert.equal(
            fixture.text.toString(),
            source.replace("teh", "the"),
            path,
          ),
        );
      });
      assert.equal(
        fixture.view.state.doc.toString(),
        source.replace("teh", "the"),
      );
      act(() => {
        yUndoManagerKeymap.find((binding) => binding.key === "Mod-z")!.run!(
          fixture.view,
        );
      });
      assert.equal(fixture.text.toString(), source, "the correction can be undone");
    } finally {
      fixture.close();
    }
  }
});

test("native Backspace at a new line removes its break even when the browser mutates the preceding word", async () => {
  for (const path of ["Note.md", "Script.fountain"]) {
    const fixture = mount("First word\n", path);
    try {
      act(() => {
        fixture.view.dispatch({ selection: { anchor: fixture.text.length } });
        fixture.view.focus();
      });
      await act(async () => {
        fixture.view.contentDOM.dispatchEvent(
          new window.InputEvent("beforeinput", {
            inputType: "deleteContentBackward",
            bubbles: true,
            cancelable: true,
          }),
        );
        // Reproduce the mobile browser's reported DOM mutation. The caret's
        // logical intent is to join lines, never delete the preceding initial.
        const walker = document.createTreeWalker(
          fixture.view.contentDOM.querySelector(".cm-line")!,
          window.NodeFilter.SHOW_TEXT,
        );
        (walker.nextNode() as Text).deleteData(0, 1);
        fixture.view.contentDOM.dispatchEvent(
          new window.InputEvent("input", {
            inputType: "deleteContentBackward",
            bubbles: true,
          }),
        );
        await waitFor(() => {
          assert.equal(fixture.text.toString(), "First word", path);
        });
      });
      assert.equal(fixture.view.state.selection.main.head, 10);
      assert.equal(
        fixture.view.contentDOM.querySelector(".cm-line")!.textContent,
        "First word",
        "Repair the rendered text as well as the collaborative source",
      );
      act(() => {
        yUndoManagerKeymap.find((binding) => binding.key === "Mod-z")!.run!(
          fixture.view,
        );
      });
      assert.equal(fixture.text.toString(), "First word\n");
    } finally {
      fixture.close();
    }
  }
});

test("native line-join intent follows concurrent text without deleting the collaborator's insertion", async () => {
  for (const at of [0, 11]) {
    const fixture = mount("First word\n");
    try {
      act(() => {
        fixture.view.dispatch({ selection: { anchor: fixture.text.length } });
        fixture.view.focus();
        fixture.view.contentDOM.dispatchEvent(
          new window.InputEvent("beforeinput", {
            inputType: "deleteContentBackward",
            bubbles: true,
            cancelable: true,
          }),
        );
        fixture.ydoc.transact(() => fixture.text.insert(at, "Remote "), {});
      });
      await act(async () => {
        const node =
          fixture.view.contentDOM.querySelector(".cm-line")!.firstChild!;
        (node as Text).deleteData(0, 1);
        fixture.view.contentDOM.dispatchEvent(
          new window.InputEvent("input", {
            inputType: "deleteContentBackward",
            bubbles: true,
          }),
        );
        await waitFor(() =>
          assert.equal(
            fixture.text.toString(),
            at === 0 ? "Remote First word" : "First wordRemote ",
          ),
        );
      });
    } finally {
      fixture.close();
    }
  }
});

test("a collaborator deleting the pending line break cancels its old native intent", async () => {
  const fixture = mount("First word\n");
  try {
    act(() => {
      fixture.view.dispatch({ selection: { anchor: fixture.text.length } });
      fixture.view.focus();
      fixture.view.contentDOM.dispatchEvent(
        new window.InputEvent("beforeinput", {
          inputType: "deleteContentBackward",
          bubbles: true,
          cancelable: true,
        }),
      );
      fixture.ydoc.transact(() => fixture.text.delete(10, 1), {});
    });
    await act(async () => {
      const node =
        fixture.view.contentDOM.querySelector(".cm-line")!.firstChild!;
      (node as Text).deleteData(9, 1);
      fixture.view.contentDOM.dispatchEvent(
        new window.InputEvent("input", {
          inputType: "deleteContentBackward",
          bubbles: true,
        }),
      );
      await waitFor(() => assert.equal(fixture.text.toString(), "First wor"));
    });
  } finally {
    fixture.close();
  }
});

test("native line-join repair retains hidden comment records", async () => {
  const source = "First word[[comment(ana): Keep this record]]\n";
  const fixture = mount(source);
  try {
    act(() => {
      fixture.view.dispatch({ selection: { anchor: fixture.text.length } });
      fixture.view.focus();
    });
    await act(async () => {
      fixture.view.contentDOM.dispatchEvent(
        new window.InputEvent("beforeinput", {
          inputType: "deleteContentBackward",
          bubbles: true,
          cancelable: true,
        }),
      );
      const node =
        fixture.view.contentDOM.querySelector(".cm-line")!.firstChild!;
      (node as Text).deleteData(0, 1);
      fixture.view.contentDOM.dispatchEvent(
        new window.InputEvent("input", {
          inputType: "deleteContentBackward",
          bubbles: true,
        }),
      );
      await waitFor(() =>
        assert.equal(fixture.text.toString(), source.trimEnd()),
      );
    });
  } finally {
    fixture.close();
  }
});

test("native Backspace at the start of the line a record's own line shows joins it onto the line above", async () => {
  const record = "[[comment(ana): Keep this record]]";
  const source = `First word\n${record}\nSecond word`;
  const fixture = mount(source);
  try {
    act(() => {
      // The caret is after the record, where the line it shows starts.
      fixture.view.dispatch({ selection: { anchor: source.length - 11 } });
      fixture.view.focus();
    });
    await act(async () => {
      fixture.view.contentDOM.dispatchEvent(
        new window.InputEvent("beforeinput", {
          inputType: "deleteContentBackward",
          bubbles: true,
          cancelable: true,
        }),
      );
      const node =
        fixture.view.contentDOM.querySelector(".cm-line")!.firstChild!;
      (node as Text).deleteData(0, 1);
      fixture.view.contentDOM.dispatchEvent(
        new window.InputEvent("input", {
          inputType: "deleteContentBackward",
          bubbles: true,
        }),
      );
      await waitFor(() =>
        assert.equal(fixture.text.toString(), `First wordSecond word${record}`),
      );
    });
    assert.equal(fixture.view.state.selection.main.head, "First word".length);
  } finally {
    fixture.close();
  }
});

test("formatting retains visible and hidden CRDT item identities and supports undo", () => {
  const source = "left[[comment(ana): Keep this record]]right";
  const fixture = mount(source);
  try {
    const tracked = [
      source.indexOf("left"),
      source.indexOf("Keep"),
      source.indexOf("right"),
    ].map((at) => ({
      char: source[at],
      relative: Y.createRelativePositionFromTypeIndex(fixture.text, at),
    }));
    act(() => {
      fixture.view.dispatch({ selection: { anchor: 0, head: source.length } });
      fixture.ref.current!.wrap("**", "**");
    });
    assert.equal(
      fixture.text.toString(),
      "**left**[[comment(ana): Keep this record]]**right**",
    );
    for (const trackedItem of tracked) {
      const position = Y.createAbsolutePositionFromRelativePosition(
        trackedItem.relative,
        fixture.ydoc,
      );
      assert.ok(position !== null, "Original CRDT item must remain reachable");
      assert.equal(fixture.text.toString()[position!.index], trackedItem.char);
    }
    act(() => {
      yUndoManagerKeymap.find((binding) => binding.key === "Mod-z")!.run!(
        fixture.view,
      );
    });
    assert.equal(fixture.text.toString(), source);
  } finally {
    fixture.close();
  }
});

test("successive formatting toggles undo independently and retain backward selections", () => {
  const fixture = mount("sample words");
  try {
    act(() => {
      fixture.view.dispatch({ selection: { anchor: 12, head: 0 } });
      fixture.ref.current!.wrap("**", "**");
    });
    assert.ok(
      fixture.view.state.selection.main.anchor >
        fixture.view.state.selection.main.head,
    );
    act(() => fixture.ref.current!.wrap("**", "**"));
    assert.equal(fixture.text.toString(), "sample words");
    act(() => {
      yUndoManagerKeymap.find((binding) => binding.key === "Mod-z")!.run!(
        fixture.view,
      );
    });
    assert.equal(fixture.text.toString(), "**sample words**");
    act(() => {
      yUndoManagerKeymap.find((binding) => binding.key === "Mod-z")!.run!(
        fixture.view,
      );
    });
    assert.equal(fixture.text.toString(), "sample words");
  } finally {
    fixture.close();
  }
});

test("LF canonical editor inserts at the right line and normalizes pasted line endings", () => {
  const fixture = mount("one\ntwo\nthree");
  try {
    assert.equal(fixture.view.state.lineBreak, "\n");
    act(() => {
      fixture.view.dispatch({ selection: { anchor: 8 } });
      fixture.ref.current!.insert("X\r\nY\rZ");
    });
    assert.equal(fixture.text.toString(), "one\ntwo\nX\nY\nZthree");
    assert.equal(fixture.view.state.doc.toString(), fixture.text.toString());
    assert.equal(fixture.errors.length, 0);
  } finally {
    fixture.close();
  }
});

test("incompatible remote line endings pause editing and recover after canonical resync", async () => {
  const fixture = mount("one\r\ntwo\r\nthree");
  try {
    assert.equal(fixture.errors.length, 1);
    assert.equal(fixture.view.state.doc.length, fixture.text.length);
    assert.equal(fixture.view.state.readOnly, true);
    act(() => fixture.ref.current!.insert("must not apply"));
    assert.equal(fixture.text.toString(), "one\r\ntwo\r\nthree");
    await act(async () => {
      fixture.ydoc.transact(() => {
        fixture.text.delete(3, 1);
        fixture.text.delete(7, 1);
      }, "server-line-ending-migration");
      await Promise.resolve();
    });
    assert.equal(fixture.view.state.readOnly, false);
    act(() => {
      fixture.view.dispatch({ selection: { anchor: 8 } });
      fixture.ref.current!.insert("X");
    });
    assert.equal(fixture.text.toString(), "one\ntwo\nXthree");
  } finally {
    fixture.close();
  }
});

test("native undo after a remote LF migration restores text without reviving CR characters", async () => {
  const fixture = mount("one\r\ntwo");
  const remoteOrigin = {};
  try {
    await act(async () => {
      fixture.ydoc.transact(() => fixture.text.delete(3, 1), remoteOrigin);
      await Promise.resolve();
    });
    act(() => {
      fixture.view.dispatch({ selection: { anchor: 4 } });
      fixture.ref.current!.insert("X");
    });
    assert.equal(fixture.text.toString(), "one\nXtwo");
    act(() =>
      fixture.view.contentDOM.dispatchEvent(
        new dom.window.InputEvent("beforeinput", {
          inputType: "historyUndo",
          bubbles: true,
          cancelable: true,
        }),
      ),
    );
    assert.equal(fixture.text.toString(), "one\ntwo");
    act(() =>
      fixture.view.contentDOM.dispatchEvent(
        new dom.window.InputEvent("beforeinput", {
          inputType: "historyRedo",
          bubbles: true,
          cancelable: true,
        }),
      ),
    );
    assert.equal(fixture.text.toString(), "one\nXtwo");
  } finally {
    fixture.close();
  }
});

test("moving the cursor within one line reuses preview decoration sets", () => {
  for (const path of ["Note.md", "Script.fountain"]) {
    const fixture = mount("A **quiet** line.\n\nAnother line.", path);
    try {
      act(() => {
        fixture.view.focus();
        fixture.view.dispatch({ selection: { anchor: 3 } });
      });
      const before = fixture.view.state.facet(EditorView.decorations);
      act(() => fixture.view.dispatch({ selection: { anchor: 4 } }));
      const after = fixture.view.state.facet(EditorView.decorations);
      assert.equal(before.length, after.length);
      for (let n = 0; n < before.length; n++)
        assert.ok(
          before[n] === after[n],
          "Same-line selection must reuse preview decorations",
        );
    } finally {
      fixture.close();
    }
  }
});

// Each word count parses the whole document; count the parses.
function countParses() {
  const parse = commentParser.parse;
  const counted = { parses: 0 };
  commentParser.parse = function (...input: Parameters<typeof parse>) {
    counted.parses++;
    return parse.apply(this, input);
  };
  return { counted, restore: () => (commentParser.parse = parse) };
}

test("the word count waits for a pause in typing and then counts the text once", async (t) => {
  const { DocumentWordMetrics, WORDS_QUIET } =
    await import("../src/document-footer");
  const { countDocumentWords } = await import("../src/word-count");
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const doc = new Y.Doc();
  const text = doc.getText("content");
  text.insert(0, "one");
  const { counted, restore } = countParses();
  const page = render(
    <DocumentWordMetrics text={text} initial="one" path="Note.md" />,
  );
  try {
    assert.ok(page.container.textContent!.includes("1 word"));
    assert.equal(counted.parses, 1, "the initial text is counted once");
    act(() => {
      for (let n = 0; n < 30; n++) text.insert(text.length, " word");
    });
    assert.ok(
      page.container.textContent!.includes("1 word"),
      "Burst must not rerender counters synchronously",
    );
    act(() => t.mock.timers.tick(WORDS_QUIET - 1));
    assert.ok(page.container.textContent!.includes("1 word"));
    assert.equal(counted.parses, 1, "nothing is counted while typing goes on");
    act(() => t.mock.timers.tick(1));
    act(() => t.mock.timers.tick(0));
    assert.ok(page.container.textContent!.includes("31 words"));
    assert.equal(counted.parses, 2, "the burst is counted once");
    assert.equal(
      countDocumentWords(text.toString(), "Note.md"),
      31,
      "the count shown is the document's",
    );
  } finally {
    page.unmount();
    restore();
    doc.destroy();
  }
});

test("sustained typing counts words every few seconds, not on every keystroke", async (t) => {
  const { DocumentWordMetrics, WORDS_QUIET, WORDS_LONGEST } =
    await import("../src/document-footer");
  const { countDocumentWords } = await import("../src/word-count");
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const doc = new Y.Doc();
  const text = doc.getText("content");
  // A long document with headings, emphasis, links and a comment.
  const section = (n: number) =>
    `## Part ${n}\n\nA **paragraph** with [a link](part-${n}.md) and ordinary prose.[[comment(ana): check ${n}]]\n\n`;
  text.insert(0, Array.from({ length: 60 }, (_, n) => section(n)).join(""));
  const { counted, restore } = countParses();
  const page = render(
    <DocumentWordMetrics text={text} initial="" path="Long.md" />,
  );
  const shown = () =>
    Number(page.container.textContent!.split(" ")[0].replace(/\D/g, ""));
  try {
    const before = counted.parses;
    let previous = shown();
    let updates = 0;
    // Sixteen seconds of typing, a character every 100 ms.
    const typed = "the quick brown fox jumps over the lazy dog ";
    for (let n = 0; n < 160; n++) {
      act(() => {
        text.insert(text.length - 2, typed[n % typed.length]);
        t.mock.timers.tick(100);
      });
      act(() => t.mock.timers.tick(0));
      if (shown() !== previous) {
        updates++;
        previous = shown();
      }
    }
    // A count parses this text twice, for its comment and for its words.
    // Counting every 100 ms took 320 parses; now a count is due only every
    // WORDS_LONGEST of typing without a pause.
    const parses = counted.parses - before;
    assert.ok(
      parses <= 2 * (16_000 / WORDS_LONGEST + 1),
      `${parses} parses while typing`,
    );
    assert.ok(updates >= 16_000 / WORDS_LONGEST - 2, `${updates} updates`);
    act(() => t.mock.timers.tick(WORDS_QUIET));
    act(() => t.mock.timers.tick(0));
    assert.equal(
      shown(),
      countDocumentWords(text.toString(), "Long.md"),
      "once typing stops, the count is the document's",
    );
  } finally {
    page.unmount();
    restore();
    doc.destroy();
  }
});

test("a document's words are counted once as it opens, and again once its text changes", async (t) => {
  const { DocumentWordMetrics, WORDS_QUIET } = await import(
    "../src/document-footer"
  );
  const segment = t.mock.method(Intl.Segmenter.prototype, "segment");
  const doc = new Y.Doc();
  const text = doc.getText("content");
  text.insert(0, "INT. HOUSE - DAY\n\nMAYA\nWhere were you?");
  const page = render(
    <DocumentWordMetrics text={text} initial="" path="Plot.fountain" />,
  );
  try {
    assert.ok(page.container.textContent!.includes("7 words"));
    assert.equal(segment.mock.callCount(), 1, "one count as it opens");
    act(() => text.insert(text.length, " Here."));
    // A change is counted once typing pauses, on the next idle moment.
    await act(async () => {
      await new Promise((resolve) => setTimeout(resolve, WORDS_QUIET + 50));
    });
    assert.ok(page.container.textContent!.includes("8 words"));
    assert.equal(segment.mock.callCount(), 2);
  } finally {
    page.unmount();
    doc.destroy();
  }
});
