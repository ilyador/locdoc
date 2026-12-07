import { EditorView, WidgetType } from "@codemirror/view";
import type { SyntaxNode } from "@lezer/common";
import { textDirection } from "./bidi";
import { commentParser } from "./comment-syntax";
import { sameLinkTargets } from "./document-links";
import { renderInline } from "./markdown-inline";
import { explainMedia, mediaElement, mediaUrl } from "./markdown-widgets";
import {
  parseMarkdownTable,
  appendTableColumn,
  appendTableRow,
  tableCellChange,
  tableWidthChanges,
} from "./markdown-table";
import { setupTableLayout } from "./table-layout";
import type { Entry } from "./model";

const mounted = new WeakMap<HTMLElement, ReturnType<typeof mount>>();

// A ragged Markdown row can end in several virtual cells at the same offset.
// Give the chosen one a real destination only when a toolbar action needs it.
const pendingCell = new WeakMap<
  EditorView,
  { wrap: HTMLElement; prepare: () => void }
>();
export function prepareTableSelection(view: EditorView) {
  pendingCell.get(view)?.prepare();
  pendingCell.delete(view);
}

export class TableWidget extends WidgetType {
  constructor(
    readonly source: string,
    readonly editable: boolean,
    readonly path = "",
    readonly entries: Entry[] = [],
    readonly id = "",
    readonly token?: string,
  ) {
    super();
  }
  sameContext(other: TableWidget) {
    return (
      this.editable === other.editable &&
      this.path === other.path &&
      this.id === other.id &&
      this.token === other.token &&
      sameLinkTargets(this.entries, other.entries)
    );
  }
  eq(other: TableWidget) {
    return this.source === other.source && this.sameContext(other);
  }
  toDOM(view: EditorView) {
    const wrap = view.dom.ownerDocument.createElement("div");
    wrap.className = "md-table-preview";
    wrap.contentEditable = "false";
    mounted.set(wrap, mount(wrap, view, this));
    return wrap;
  }
  updateDOM(dom: HTMLElement, _view: EditorView, old: this) {
    return this.sameContext(old) && !!mounted.get(dom)?.update(this.source);
  }
  destroy(dom: HTMLElement) {
    mounted.get(dom)?.dispose();
    mounted.delete(dom);
  }
  ignoreEvent(event: Event) {
    if (
      event.type === "paste" &&
      (event as ClipboardEvent).clipboardData?.files.length
    )
      return false;
    if (event.type === "keydown") {
      const key = event as KeyboardEvent;
      if ((key.metaKey || key.ctrlKey) && key.key.toLowerCase() === "k")
        return false;
    }
    return !(
      event.target instanceof Element &&
      event.target.closest("a[data-link-url]") &&
      /^(click|pointerover|keydown)$/.test(event.type)
    );
  }
}

function mount(wrap: HTMLElement, view: EditorView, widget: TableWidget) {
  const doc = wrap.ownerDocument;
  let source = widget.source;
  let data = parseMarkdownTable(source)!;
  const scroll = doc.createElement("div");
  scroll.className = "md-table-scroll";
  const table = doc.createElement("table");
  table.setAttribute("aria-label", "Document table");
  scroll.append(table);
  wrap.append(scroll);
  const head = table.createTHead(),
    body = table.createTBody();
  let active: { row: number; col: number; input: HTMLInputElement } | undefined;
  let writing = false;
  let nodes: Map<number, SyntaxNode> | undefined;
  function direction() {
    wrap.dir =
      textDirection(
        data.rows.flatMap((row) => row.map((cell) => cell.text)).join(" "),
      ) || "ltr";
    for (const handle of wrap.querySelectorAll<HTMLElement>(".md-table-resize"))
      handle.dir = wrap.dir;
  }
  direction();
  function start() {
    if (!widget.editable || !wrap.isConnected || view.state.readOnly)
      return null;
    const from = view.posAtDOM(wrap);
    return view.state.sliceDoc(from, from + source.length) === source
      ? from
      : null;
  }
  // Resolve the mapped position at dispatch time. Never apply a delayed input or
  // a drag to another table after a remote edit or permission change.
  function commit(changes: ReturnType<typeof tableCellChange>) {
    const from = start();
    if (from === null || !changes?.length) return;
    const x = scroll.scrollLeft;
    writing = true;
    try {
      view.dispatch({
        changes: changes.map((c) => ({
          ...c,
          from: from + c.from,
          to: from + c.to,
        })),
        userEvent: "input.table",
      });
    } finally {
      writing = false;
    }
    const current = wrap.isConnected
      ? wrap
      : Array.from(
          view.dom.querySelectorAll<HTMLElement>(".md-table-preview"),
        ).find((el) => view.posAtDOM(el) === from);
    const next = current?.querySelector<HTMLElement>(".md-table-scroll");
    if (next && next !== scroll) next.scrollLeft = x;
    view.requestMeasure();
    return current;
  }
  function render(row: number, col: number) {
    const td = table.rows[row].cells[col],
      cell = data.rows[row][col];
    td.dir = textDirection(cell.text) || "auto";
    td.style.textAlign = data.align[col];
    const content = doc.createElement("div");
    content.className = "md-table-cell";
    if (!nodes) {
      nodes = new Map();
      const index = nodes;
      commentParser.parse(source).iterate({
        enter: ({ node }) => {
          if (node.name === "TableCell") index.set(node.from, node);
        },
      });
    }
    const node = nodes.get(cell.from);
    if (node)
      renderInline(
        (a, b) => source.slice(a, b),
        node,
        content,
        widget.path,
        widget.entries,
        (image) =>
          mediaElement(
            mediaUrl(widget.id, image.path, widget.token),
            image.alt,
            image.title,
            view.state.facet(explainMedia),
          ),
      );
    else content.textContent = cell.text || "\u00a0";
    if (td.firstChild) td.firstChild.replaceWith(content);
    else td.append(content);
    if (widget.editable)
      td.setAttribute(
        "aria-label",
        label(row, col) +
          (content.textContent?.trim() ? ": " + content.textContent : ""),
      );
  }
  function label(row: number, col: number) {
    return `Edit row ${row + 1}, column ${col + 1}`;
  }
  function edit(row: number, col: number) {
    if (start() === null) return;
    if (active) active.input.blur();
    const td = table.rows[row].cells[col];
    const input = doc.createElement("input");
    input.className = "md-table-input";
    input.dir = "auto";
    input.setAttribute("aria-label", label(row, col));
    input.value = data.rows[row][col].text;
    active = { row, col, input };
    pendingCell.delete(view);
    if (!input.value)
      pendingCell.set(view, {
        wrap,
        prepare: () => {
          const base = start();
          const cell = data.rows[row][col];
          const selection = view.state.selection.main;
          if (
            base === null ||
            cell.text ||
            !selection.empty ||
            selection.head !== base + cell.from
          )
            return;
          const changes = tableCellChange(source, row, col, "");
          if (!changes?.length) return;
          const current = commit(changes);
          const offset: number | undefined =
            current && mounted.get(current)?.cellOffset(row, col);
          if (offset !== undefined)
            view.dispatch({ selection: { anchor: base + offset } });
        },
      });
    // Toolbar links, comments and asynchronous uploads use the document's
    // selection. Map the field back through escaped pipes without focusing
    // CodeMirror or revealing the table source.
    const syncSelection = () => {
      if (active?.input !== input) return;
      const base = start();
      if (base === null) return;
      const cell = data.rows[row][col];
      const raw = source.slice(cell.from, cell.to);
      const offset = (position: number) => {
        let i = 0;
        while (position-- > 0 && i < raw.length) {
          if (raw[i] === "\\" && raw[i + 1] === "|") i++;
          i++;
        }
        return base + cell.from + i;
      };
      const anchor = offset(input.selectionStart ?? 0),
        head = offset(input.selectionEnd ?? 0);
      const current = view.state.selection.main;
      if (current.from !== anchor || current.to !== head)
        view.dispatch({ selection: { anchor, head } });
    };
    input.onselect = syncSelection;
    input.addEventListener("selectionchange", syncSelection);
    input.oninput = () => {
      if (active?.input === input)
        commit(tableCellChange(source, row, col, input.value));
      syncSelection();
    };
    input.onblur = () => {
      if (active?.input !== input) return;
      active = undefined;
      render(row, col);
      direction();
      view.requestMeasure();
    };
    input.onkeydown = (event) => {
      if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === "k")
        return;
      event.stopPropagation();
      if (event.isComposing) return;
      const n = data.widths.length;
      const index = row * n + col + (event.shiftKey ? -1 : 1);
      if (event.key === "Tab" && index >= 0 && index < data.rows.length * n) {
        event.preventDefault();
        edit(Math.floor(index / n), index % n);
      } else if (event.key === "Escape" || event.key === "Enter") {
        event.preventDefault();
        td.focus({ preventScroll: true });
      }
    };
    td.firstChild!.replaceWith(input);
    input.focus();
    input.select();
    syncSelection();
    view.requestMeasure();
  }
  data.rows.forEach((cells, row) => {
    const tr = (row ? body : head).insertRow();
    cells.forEach((_, col) => {
      const td = doc.createElement(row ? "td" : "th");
      tr.append(td);
      render(row, col);
      if (!widget.editable) return;
      td.tabIndex = 0;
      td.onclick = (event) => {
        if (
          !(event.target as Element).closest("a,video,input,.md-table-resize")
        )
          edit(row, col);
      };
      td.onkeydown = (event) => {
        if (
          event.target === td &&
          (event.key === "Enter" || event.key === " ")
        ) {
          event.preventDefault();
          edit(row, col);
        }
      };
    });
  });
  if (widget.editable) {
    const actions = doc.createElement("div");
    actions.className = "md-table-actions";
    actions.dir = "ltr";
    for (const kind of ["Row", "Column"]) {
      const button = doc.createElement("button");
      button.type = "button";
      button.textContent = "+ " + kind;
      button.setAttribute("aria-label", "Add " + kind.toLowerCase());
      button.onclick = () => {
        const row = kind === "Row";
        const next = commit(
          row ? appendTableRow(source) : appendTableColumn(source),
        );
        const grid = next?.querySelector("table");
        const cell = row
          ? grid?.rows[grid.rows.length - 1].cells[0]
          : grid?.rows[0].cells[data.widths.length];
        cell?.click();
      };
      actions.append(button);
    }
    wrap.append(actions);
  }
  const dispose = setupTableLayout(
    wrap,
    table,
    data,
    widget.editable,
    () => start() !== null,
    (widths, col) => {
      const next = commit(tableWidthChanges(source, widths));
      if (col !== undefined)
        next?.querySelectorAll<HTMLElement>(".md-table-resize")[col]?.focus();
    },
  );
  return {
    cellOffset: (row: number, col: number): number | undefined =>
      data.rows[row]?.[col]?.from,
    dispose() {
      if (pendingCell.get(view)?.wrap === wrap) pendingCell.delete(view);
      dispose();
    },
    // Keep the native input mounted across keystrokes, including composition.
    // A conflicting edit ends this session before it can overwrite new text.
    update(next: string) {
      if (!active) return false;
      const parsed = parseMarkdownTable(next);
      if (
        !parsed ||
        parsed.rows.length !== data.rows.length ||
        parsed.widths.join() !== data.widths.join() ||
        parsed.align.join() !== data.align.join() ||
        (!writing &&
          parsed.rows[active.row][active.col].text !==
            data.rows[active.row][active.col].text)
      )
        return false;
      const old = data;
      data = parsed;
      source = next;
      nodes = undefined;
      data.rows.forEach((cells, r) =>
        cells.forEach((cell, c) => {
          if (
            (r !== active!.row || c !== active!.col) &&
            old.rows[r][c].text !== cell.text
          )
            render(r, c);
        }),
      );
      return true;
    },
  };
}
