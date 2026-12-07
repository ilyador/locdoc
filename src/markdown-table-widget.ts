import { isolateHistory } from "@codemirror/commands";
import {
  Facet,
  MapMode,
  StateEffect,
  StateField,
  type Transaction,
} from "@codemirror/state";
import { sortButton, sortedRows, type TableSort } from "./table-sort";
import { EditorView, WidgetType, runScopeHandlers } from "@codemirror/view";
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
  removeTableRow,
  removeTableColumn,
  tableCellChange,
  tableWidthChanges,
} from "./markdown-table";
import { setupTableLayout } from "./table-layout";
import type { Entry } from "./model";

// A removal must undo independently of typing just before or after it.
export const tableUndoBoundary = Facet.define<() => void>();

// Keep each view's order through scrolling, resizing and edits above a table.
// The effect never changes the shared document or its undo history.
export const sortTable = StateEffect.define<{ at: number; sort: TableSort }>();
export const tableOrders = StateField.define<ReadonlyMap<number, TableSort>>({
  create: () => new Map(),
  update(previous, tr) {
    if (!tr.docChanged && !tr.effects.some((e) => e.is(sortTable)))
      return previous;
    const next = new Map<number, TableSort>();
    for (const [at, sort] of previous) {
      if (!sort) continue;
      const mapped = mappedOrder(tr, at, sort);
      if (mapped) next.set(mapped.at, mapped.sort);
    }
    for (const effect of tr.effects)
      if (effect.is(sortTable)) {
        const { at, sort } = effect.value;
        if (sort) next.set(at, sort);
        else next.delete(at);
      }
    return next;
  },
});

// Follow the separator token through column removal, including remote
// edits and Undo. Resizing replaces dashes but keeps the same column order.
function mappedOrder(
  tr: Transaction,
  at: number,
  sort: NonNullable<TableSort>,
) {
  const mapped = tr.isUserEvent("input.table")
    ? tr.changes.mapPos(at, -1)
    : tr.changes.mapPos(at, 1, MapMode.TrackAfter);
  const unchanged = mapped === null ? null : { at: mapped, sort };
  const before = tr.startState.doc,
    after = tr.newDoc;
  const header = before.lineAt(at);
  if (header.number === before.lines) return null;
  const divider = before.line(header.number + 1);
  if (!tr.changes.touchesRange(divider.from, divider.to)) return unchanged;
  const line = after.lineAt(tr.changes.mapPos(divider.to, -1));
  if (line.number < 2) return null;
  const heading = after.line(line.number - 1);
  const old = parseMarkdownTable(before.sliceString(at, divider.to), at);
  const current = parseMarkdownTable(
    after.sliceString(heading.from, line.to),
    heading.from,
  );
  if (!old || !current) return null;
  if (old.widths.length === current.widths.length) return unchanged;
  const token = old.separator[sort.column];
  if (!token) return null;
  const pos = tr.changes.mapPos(token.from, 1, MapMode.TrackAfter);
  const column = current.separator.findIndex((cell) => cell.from === pos);
  if (column < 0) return null;
  return {
    at: heading.from + heading.text.search(/\S/),
    sort: { ...sort, column },
  };
}

export function sourceCell(
  wrap: HTMLElement,
  row: number,
  col: number,
): HTMLTableCellElement | undefined {
  return mounted.get(wrap)?.cell(row, col);
}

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
    readonly sort: TableSort = null,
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
    return (
      this.source === other.source &&
      this.sort === other.sort &&
      this.sameContext(other)
    );
  }
  toDOM(view: EditorView) {
    const wrap = view.dom.ownerDocument.createElement("div");
    wrap.className = "md-table-preview";
    wrap.contentEditable = "false";
    mounted.set(wrap, mount(wrap, view, this));
    return wrap;
  }
  updateDOM(dom: HTMLElement, _view: EditorView, old: this) {
    return (
      this.sameContext(old) &&
      !!mounted.get(dom)?.update(this.source, this.sort)
    );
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
  // Keep source indices independent of the order of the DOM rows. All edits,
  // toolbar commands and collaboration offsets refer to the original row.
  const rows: HTMLTableRowElement[] = [];
  let order = data.rows.map((_, i) => i);
  const position = order.slice();
  let sort = widget.sort;
  function applyOrder() {
    const chosen = sort && sort.column < data.widths.length ? sort : null;
    Array.from(head.rows[0].cells).forEach((th, column) => {
      sortButton(th, column, chosen, (next) => {
        active?.input.blur();
        if (wrap.isConnected)
          view.dispatch({
            effects: sortTable.of({ at: view.posAtDOM(wrap), sort: next }),
          });
      });
    });
    const next = [
      0,
      ...sortedRows(rows.length - 1, chosen, (row, col) => {
        const cell = rows[row].cells[col];
        return cell.textContent?.trim() || cell.querySelector("img")?.alt || "";
      }),
    ];
    if (next.every((row, i) => row === order[i])) return;
    const focused = doc.activeElement as HTMLElement | null;
    const restore = focused && body.contains(focused);
    order = next;
    const fragment = doc.createDocumentFragment();
    order.forEach((row, index) => {
      if (!row) return;
      if (widget.editable && position[row] !== index) {
        position[row] = index;
        Array.from(rows[row].cells).forEach((_, col) => labelCell(row, col));
      }
      fragment.append(rows[row]);
    });
    body.replaceChildren(fragment);
    if (restore) focused.focus({ preventScroll: true });
  }
  let active:
    { row: number; col: number; input: HTMLTextAreaElement } | undefined;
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
  function commit(
    changes: ReturnType<typeof tableCellChange>,
    removal = false,
  ) {
    const from = start();
    if (from === null || !changes?.length) return;
    const x = scroll.scrollLeft;
    const boundaries = removal ? view.state.facet(tableUndoBoundary) : [];
    for (const stop of boundaries) stop();
    writing = true;
    try {
      view.dispatch({
        changes: changes.map((c) => ({
          ...c,
          from: from + c.from,
          to: from + c.to,
        })),
        annotations: removal ? isolateHistory.of("full") : undefined,
        userEvent: "input.table",
      });
    } finally {
      writing = false;
      for (const stop of boundaries) stop();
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
  function cellContent(row: number, col: number) {
    const cell = data.rows[row][col];
    if (!nodes) {
      nodes = new Map();
      const index = nodes;
      commentParser.parse(source).iterate({
        enter: ({ node }) => {
          if (node.name === "TableCell") index.set(node.from, node);
        },
      });
    }
    return inlineContent(source, nodes.get(cell.from), cell.text);
  }
  function inlineContent(
    text: string,
    node: SyntaxNode | undefined,
    fallback: string,
  ) {
    const content = doc.createElement("div");
    content.className = "md-table-cell";
    if (node)
      renderInline(
        (a, b) => text.slice(a, b),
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
    else content.textContent = fallback || "\u00a0";
    return content;
  }
  function render(row: number, col: number) {
    const td = rows[row].cells[col];
    td.dir = textDirection(data.rows[row][col].text) || "auto";
    td.style.textAlign = data.align[col];
    const content = cellContent(row, col);
    if (td.firstChild) td.firstChild.replaceWith(content);
    else td.append(content);
    if (widget.editable) labelCell(row, col);
  }
  function labelCell(row: number, col: number) {
    const td = rows[row].cells[col],
      content = td.firstElementChild!;
    td.setAttribute(
      "aria-label",
      label(row, col) +
        (content.textContent?.trim() ? ": " + content.textContent : ""),
    );
  }
  function label(row: number, col: number) {
    return `Edit row ${position[row] + 1}, column ${col + 1}`;
  }
  // Hit-test before replacing the rendered text or reordering a sorted row.
  // A pointer places the caret, while keyboard navigation selects the cell.
  function caret(content: Element, event: MouseEvent, text: string) {
    const { clientX: x, clientY: y } = event;
    const point = doc.caretPositionFromPoint?.(x, y);
    const range = doc.createRange();
    if (point) range.setEnd(point.offsetNode, point.offset);
    else {
      const hit = doc.caretRangeFromPoint?.(x, y);
      if (!hit) return text.length;
      range.setEnd(hit.startContainer, hit.startOffset);
    }
    if (!content.contains(range.endContainer)) return text.length;
    range.setStart(content, 0);
    const prefix = range.toString();
    if (content.textContent === text) return prefix.length;
    // Inline marks hide delimiters. Locate the clicked run in cell source.
    const runs = doc.createTreeWalker(content, 4 /* SHOW_TEXT */);
    let offset = 0;
    for (let run = runs.nextNode(); run; run = runs.nextNode()) {
      const value = run.textContent || "";
      const start = text.indexOf(value, offset);
      if (start < 0) continue;
      if (run === range.endContainer) return start + range.endOffset;
      offset = start + value.length;
    }
    return text.length;
  }
  let observer: ResizeObserver | undefined;
  function edit(row: number, col: number, event?: MouseEvent) {
    if (start() === null) return;
    const td = rows[row].cells[col];
    if (active?.input.parentElement === td) {
      active.input.focus();
      return;
    }
    const content = td.firstElementChild!;
    const at = event?.detail
      ? caret(content, event, data.rows[row][col].text)
      : undefined;
    if (active) active.input.blur();
    const input = doc.createElement("textarea");
    input.rows = 1;
    // Older WebKit lacks field-sizing. Measure only the active cell.
    const natural = doc.defaultView?.CSS?.supports("field-sizing", "content");
    const fit = () => {
      if (natural) return;
      input.style.blockSize = "auto";
      input.style.blockSize = input.scrollHeight + "px";
    };
    input.className = "md-table-input";
    input.dir = "auto";
    input.setAttribute("aria-label", label(row, col));
    input.value = data.rows[row][col].text;
    // Keep uniformly styled text and loaded pictures visible while exposing
    // inline delimiters for editing. Pictures stay outside the text selection.
    const preview = doc.createElement("div");
    preview.className = "md-table-cell";
    function decorate(rendered: Element | null) {
      const run =
        rendered?.childNodes.length === 1 && rendered.firstElementChild;
      input.dataset.inline = run ? run.localName : "";
      const images = rendered?.querySelectorAll("img");
      if (images?.length) {
        preview.replaceChildren(...images);
        input.after(preview);
      } else preview.remove();
    }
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
      // A Markdown table row occupies one physical line, including on paste.
      if (input.value.includes("\n")) {
        const before = (i: number) =>
          input.value.slice(0, i).replace(/\n+/g, " ").length;
        const a = before(input.selectionStart),
          b = before(input.selectionEnd);
        input.value = input.value.replace(/\n+/g, " ");
        input.setSelectionRange(a, b);
      }
      if (active?.input !== input) return;
      commit(tableCellChange(source, row, col, input.value));
      if (!input.isConnected) return;
      if (/[*_~`[<:]/.test(input.value)) {
        // Parse only the active cell on each keystroke, in table context.
        const cell = data.rows[row][col];
        const text = "| " + source.slice(cell.from, cell.to) + " |\n| --- |";
        const node = commentParser
          .parse(text)
          .topNode.getChild("Table")
          ?.getChild("TableHeader")
          ?.getChild("TableCell");
        decorate(inlineContent(text, node ?? undefined, cell.text));
      } else decorate(null);
      fit();
      syncSelection();
    };
    input.onblur = () => {
      if (active?.input !== input) return;
      active = undefined;
      observer?.disconnect();
      preview.remove();
      render(row, col);
      direction();
      if (sort) applyOrder();
      view.requestMeasure();
    };
    input.onkeydown = (event) => {
      if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === "k")
        return;
      event.stopPropagation();
      if (event.isComposing) return;
      const n = data.widths.length;
      const index = order.indexOf(row) * n + col + (event.shiftKey ? -1 : 1);
      if (event.key === "Tab" && index >= 0 && index < data.rows.length * n) {
        event.preventDefault();
        edit(order[Math.floor(index / n)], index % n);
      } else if (event.key === "Escape" || event.key === "Enter") {
        event.preventDefault();
        input.blur();
        td.focus({ preventScroll: true });
      }
    };
    content.before(input);
    decorate(content);
    content.remove();
    fit();
    if (!natural && doc.defaultView?.ResizeObserver) {
      let width = input.clientWidth;
      observer = new doc.defaultView.ResizeObserver(() => {
        if (width === input.clientWidth) return;
        width = input.clientWidth;
        fit();
        view.requestMeasure();
      });
      observer.observe(input);
    }
    if (at === undefined) input.select();
    else input.setSelectionRange(at, at);
    input.focus();
    syncSelection();
    view.requestMeasure();
  }
  // Keep the pressed cell under the pointer until click chooses its source
  // row. Otherwise the current field blurs on mousedown and moves the target.
  body.onmousedown = (event) => {
    if (
      sort &&
      active &&
      event.button === 0 &&
      !(event.target as Element).closest("textarea,video")
    )
      event.preventDefault();
  };
  data.rows.forEach((cells, row) => {
    const tr = (row ? body : head).insertRow();
    rows.push(tr);
    cells.forEach((_, col) => {
      const td = doc.createElement(row ? "td" : "th");
      tr.append(td);
      render(row, col);
      if (!widget.editable) return;
      td.tabIndex = 0;
      td.onclick = (event) => {
        if (
          !(event.target as Element).closest(
            "a,video,textarea,button,.md-table-resize",
          )
        )
          edit(row, col, event);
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
  applyOrder();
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
        if (next)
          sourceCell(
            next,
            row ? data.rows.length : 0,
            row ? 0 : data.widths.length,
          )?.click();
      };
      actions.append(button);
    }
    let selected: { row: number; col: number } | undefined;
    const message = doc.createElement("span");
    message.setAttribute("role", "status");
    function highlight(kind?: "Row" | "Column") {
      for (const cell of table.querySelectorAll(".is-removing"))
        cell.classList.remove("is-removing");
      if (!selected || !kind) return;
      const { row, col } = selected;
      const cells =
        kind === "Row" ? rows[row].cells : rows.map((r) => r.cells[col]);
      for (const cell of cells) cell.classList.add("is-removing");
    }
    const remove = (kind: "Row" | "Column") => {
      const button = doc.createElement("button");
      button.type = "button";
      button.className = "md-table-remove";
      button.textContent = "− " + kind;
      button.setAttribute("aria-label", "Remove " + kind.toLowerCase());
      button.hidden = true;
      button.onpointerenter = button.onfocus = () => {
        if (!button.disabled) highlight(kind);
      };
      button.onpointerleave =
        button.onpointercancel =
        button.onblur =
          () => highlight();
      // Keep the field and the pressed target in place through click. Blur
      // can reorder a sorted row or shrink the table when an editor closes.
      button.onpointerdown = (event) => {
        if (!button.disabled && event.button === 0) {
          event.preventDefault();
          highlight(kind);
        }
      };
      button.onmousedown = (event) => event.preventDefault();
      button.onclick = () => {
        if (!selected || button.disabled || start() === null) return;
        const { row, col } = selected;
        const byRow = kind === "Row";
        const changes = byRow
          ? removeTableRow(source, row)
          : removeTableColumn(source, col);
        if (!changes?.length) {
          message.textContent =
            "This " + kind.toLowerCase() + " cannot be removed safely.";
          highlight();
          return;
        }
        active?.input.blur();
        const neighbor = byRow
          ? (order[position[row] + 1] ?? order[position[row] - 1])
          : row;
        const next = commit(changes, true);
        if (next)
          sourceCell(
            next,
            byRow && neighbor > row ? neighbor - 1 : neighbor,
            byRow ? col : Math.min(col, data.widths.length - 2),
          )?.focus({ preventScroll: true });
      };
      actions.append(button);
      return button;
    };
    const removeRow = remove("Row"),
      removeColumn = remove("Column");
    function select(cell?: HTMLTableCellElement) {
      highlight();
      message.textContent = "";
      selected = cell
        ? {
            row: rows.indexOf(cell.parentElement as HTMLTableRowElement),
            col: cell.cellIndex,
          }
        : undefined;
      removeRow.hidden = removeColumn.hidden = !selected;
      removeRow.disabled = !selected?.row;
      removeColumn.disabled = data.widths.length === 1;
      removeRow.title = removeRow.disabled
        ? "Keep the heading row"
        : "Remove selected row";
      removeColumn.title = removeColumn.disabled
        ? "Keep at least one column"
        : "Remove selected column";
      view.requestMeasure();
    }
    wrap.addEventListener("focusin", (event) => {
      const target = event.target as Element;
      if (actions.contains(target)) return;
      select(
        target.matches("td,th,textarea")
          ? (target.closest<HTMLTableCellElement>("td,th") ?? undefined)
          : undefined,
      );
    });
    // The field replaces itself on blur, before focusout can bubble.
    // Capture the departure while it still belongs to this table.
    wrap.addEventListener(
      "blur",
      (event) => {
        if (
          event.relatedTarget instanceof Node &&
          wrap.contains(event.relatedTarget)
        )
          return;
        queueMicrotask(() => {
          if (selected && wrap.isConnected && !wrap.contains(doc.activeElement))
            select();
        });
      },
      true,
    );
    wrap.addEventListener("keydown", (event) => {
      if (
        event.target !== active?.input &&
        (event.ctrlKey || event.metaKey) &&
        /^[zy]$/i.test(event.key) &&
        runScopeHandlers(view, event, "editor")
      ) {
        event.preventDefault();
        event.stopPropagation();
      }
    });
    actions.append(message);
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
    cell: (row: number, col: number): HTMLTableCellElement | undefined =>
      rows[row]?.cells[col],
    cellOffset: (row: number, col: number): number | undefined =>
      data.rows[row]?.[col]?.from,
    dispose() {
      observer?.disconnect();
      if (pendingCell.get(view)?.wrap === wrap) pendingCell.delete(view);
      dispose();
    },
    // Keep the native input mounted across keystrokes, including composition.
    // A conflicting edit ends this session before it can overwrite new text.
    update(next: string, nextSort: TableSort) {
      if (next === source && nextSort !== sort) {
        sort = nextSort;
        applyOrder();
        return true;
      }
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
