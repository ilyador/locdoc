import { EditorView, WidgetType } from "@codemirror/view";
import { csvGrid } from "./csv";
import { sortButton, type TableSort } from "./table-sort";
import { registerMediaRetry } from "./markdown-widgets";

const requests = new WeakMap<HTMLElement, AbortController>();
export class CsvWidget extends WidgetType {
  constructor(
    readonly src: string,
    readonly label: string,
    readonly editable: boolean,
  ) {
    super();
  }
  eq(other: CsvWidget) {
    return (
      this.src === other.src &&
      this.label === other.label &&
      this.editable === other.editable
    );
  }
  toDOM(view: EditorView) {
    const doc = view.dom.ownerDocument;
    const wrap = doc.createElement("div");
    wrap.className = "md-table-preview md-csv";
    wrap.contentEditable = "false";
    const bar = doc.createElement("div");
    bar.className = "md-table-actions";
    const link = doc.createElement("a");
    link.href = this.src;
    link.download =
      new URL(this.src, doc.baseURI).searchParams
        .get("path")
        ?.split("/")
        .pop() || "data.csv";
    link.dir = "auto";
    link.textContent = this.label;
    link.title = "Download CSV";
    bar.append(link);
    const button = (parent: HTMLElement, label: string, click: () => void) => {
      const b = doc.createElement("button");
      b.type = "button";
      b.textContent = label;
      b.onclick = click;
      parent.append(b);
      return b;
    };
    if (this.editable)
      button(bar, "Edit link", () => {
        if (!wrap.isConnected || view.state.readOnly) return;
        view.dispatch({
          selection: { anchor: view.posAtDOM(wrap) },
          userEvent: "select",
        });
        view.focus();
      });
    const scroll = doc.createElement("div");
    scroll.className = "md-table-scroll";
    const nav = doc.createElement("div");
    nav.className = "md-table-actions";
    wrap.append(bar, scroll, nav);
    let sort: TableSort = null;
    let sortedHeader = "";
    const load = async () => {
      const left = scroll.scrollLeft;
      requests.get(wrap)?.abort();
      const controller = new AbortController();
      requests.set(wrap, controller);
      const { signal } = controller;
      scroll.onscroll = null;
      scroll.classList.remove("media-missing");
      scroll.textContent = "Loading CSV…";
      nav.replaceChildren();
      try {
        const response = await fetch(this.src, { signal, cache: "no-store" });
        if (
          !response.ok ||
          !/^text\/csv\b/i.test(response.headers.get("content-type") || "")
        )
          throw new Error();
        const text = await response.text();
        if (signal.aborted) return;
        const grid = csvGrid(text);
        if (!grid.rows) {
          scroll.textContent = "Empty CSV";
          return;
        }
        // A refresh can replace the entire sheet. Only keep a sort when
        // the same column still carries the same heading.
        if (
          sort &&
          (sort.column >= grid.columns ||
            grid.row(0, sort.column, 1)[0] !== sortedHeader)
        )
          sort = null;
        let order = grid.order(sort);
        // Keep one continuous horizontal scrollbar even on very wide files.
        // Only mount nearby columns and one page of rows.
        const page = 100,
          unit = 128,
          span = 64;
        const wide = grid.columns > span;
        const track = doc.createElement("div");
        wrap.style.setProperty("--table-min", grid.columns * unit + "px");
        track.style.minInlineSize = "var(--table-min)";
        scroll.replaceChildren(track);
        scroll.scrollLeft = left;
        let row = 1,
          col = -1;
        const draw = () => {
          const first = wide
            ? Math.max(
                0,
                Math.min(
                  grid.columns - span,
                  Math.floor(scroll.scrollLeft / unit / 16) * 16 - 16,
                ),
              )
            : 0;
          if (first === col) return;
          col = first;
          const width = Math.min(span, grid.columns);
          const table = doc.createElement("table");
          table.setAttribute("aria-label", this.label);
          table.setAttribute("aria-colcount", String(grid.columns));
          if (wide) {
            table.style.minInlineSize = "0";
            table.style.inlineSize = width * unit + "px";
            table.style.marginInlineStart = col * unit + "px";
          }
          const head = table.createTHead(),
            body = table.createTBody();
          const add = (index: number) => {
            const tr = (index ? body : head).insertRow();
            tr.setAttribute("aria-colindex", String(col + 1));
            for (const value of grid.row(index, col, width)) {
              const td = doc.createElement(index ? "td" : "th");
              td.dir = "auto";
              const cell = doc.createElement("div");
              cell.className = "md-table-cell";
              cell.textContent = value;
              td.append(cell);
              if (!index) {
                const column = col + tr.cells.length;
                sortButton(td, column, sort, (next) => {
                  sort = next;
                  sortedHeader = next ? value : "";
                  order = grid.order(next);
                  showPage(1);
                  track
                    .querySelector<HTMLButtonElement>(
                      `th:nth-child(${column - col + 1}) button`,
                    )
                    ?.focus({ preventScroll: true });
                });
              }
              tr.append(td);
            }
          };
          add(0);
          for (let i = row; i < Math.min(grid.rows, row + page); i++)
            add(order?.[i - 1] ?? i);
          track.replaceChildren(table);
          view.requestMeasure();
        };
        const showPage = (start: number) => {
          row = start;
          col = -1;
          draw();
          nav.replaceChildren();
          if (grid.rows <= page + 1) return;
          button(nav, "Previous rows", () => {
            showPage(row - page);
            link.focus();
          }).disabled = row === 1;
          nav.append(
            `${row}–${Math.min(row + page - 1, grid.rows - 1)} of ${grid.rows - 1} rows`,
          );
          button(nav, "Next rows", () => {
            showPage(row + page);
            link.focus();
          }).disabled = row + page >= grid.rows;
        };
        if (wide) scroll.onscroll = draw;
        showPage(1);
      } catch {
        if (signal.aborted) return;
        scroll.textContent = "CSV unavailable";
        scroll.classList.add("media-missing");
        registerMediaRetry(scroll, load);
      } finally {
        if (!signal.aborted) view.requestMeasure();
      }
    };
    button(bar, "Refresh", load);
    void load();
    return wrap;
  }
  destroy(dom: HTMLElement) {
    requests.get(dom)?.abort();
    requests.delete(dom);
  }
}
