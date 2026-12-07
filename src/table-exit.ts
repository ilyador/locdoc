import { EditorView, ViewPlugin, type DecorationSet } from "@codemirror/view";
import { CsvWidget } from "./csv-widget";
import { TableWidget } from "./markdown-table-widget";

// A block replacement at EOF has no native caret position below it. Even
// one trailing newline is unsafe: Markdown consumes the next line as a row.
// Only an explicit move below the grid should create the missing paragraph.
export function tableExit(decorations: (view: EditorView) => DecorationSet) {
  return ViewPlugin.define((view) => {
    const canvas =
      view.dom.closest<HTMLElement>(".document-canvas") ?? view.dom;

    function tableEndingAt(end: number) {
      let start = -1;
      decorations(view).between(end, end, (from, to, decoration) => {
        const widget = decoration.spec.widget;
        if (
          to === end &&
          (widget instanceof TableWidget || widget instanceof CsvWidget)
        )
          start = from;
      });
      return start;
    }

    function lastTable() {
      const { doc, readOnly } = view.state;
      if (readOnly || !view.state.facet(EditorView.editable)) return;
      let line = doc.line(doc.lines);
      while (line.number > 1 && !line.text.trim())
        line = doc.line(line.number - 1);
      const start = tableEndingAt(line.to);
      if (start < 0) return;
      const wrap = Array.from(
        view.contentDOM.querySelectorAll<HTMLElement>(".md-table-preview"),
      ).find((el) => view.posAtDOM(el) === start);
      if (wrap)
        return {
          wrap,
          start,
          end: line.to,
          missing: Math.max(0, 2 - (doc.lines - line.number)),
        };
    }

    function move(
      missing: number,
      end = view.state.doc.length,
      anchor = end + missing,
    ) {
      view.dispatch({
        changes: missing
          ? { from: end, insert: "\n".repeat(missing) }
          : undefined,
        selection: { anchor },
        userEvent: missing ? "input" : "select",
        scrollIntoView: true,
      });
      view.focus();
    }

    function pointer(event: MouseEvent) {
      if (
        event.button ||
        event.shiftKey ||
        event.ctrlKey ||
        event.metaKey ||
        event.altKey
      )
        return;
      const target = event.target;
      if (
        !(target instanceof Element) ||
        view.state.readOnly ||
        !view.state.facet(EditorView.editable)
      )
        return;
      const lineDOM = target.closest(".cm-line");
      if (lineDOM) {
        // Keep a separator on both sides when writing between two blocks.
        // Landing on the following block can otherwise type into another grid.
        const doc = view.state.doc;
        const line = doc.lineAt(view.posAtDOM(lineDOM));
        if (line.text.trim() || !line.from || tableEndingAt(line.from - 1) < 0)
          return;
        event.preventDefault();
        event.stopPropagation();
        if (event.type === "click") {
          if (line.to === doc.length) move(1);
          else {
            const next = doc.line(line.number + 1);
            move(next.text.trim() ? 2 : 0, next.from, next.from);
          }
        }
        return;
      }
      if (
        target !== canvas &&
        target !== view.dom &&
        target !== view.scrollDOM &&
        target !== view.contentDOM &&
        !target.matches(".md-table-preview")
      )
        return;
      const table = lastTable();
      if (!table) return;
      const actions = table.wrap.querySelectorAll(".md-table-actions");
      const bottom = (
        actions[actions.length - 1] ?? table.wrap
      ).getBoundingClientRect().bottom;
      if (event.clientY < bottom) return;
      event.preventDefault();
      event.stopPropagation();
      if (event.type === "click") move(table.missing);
    }

    function key(event: KeyboardEvent) {
      if (event.isComposing || event.shiftKey || event.altKey) return;
      const end = event.key === "End" && (event.ctrlKey || event.metaKey);
      if (!end && event.key !== "ArrowDown" && event.key !== "Tab") return;
      const target = event.target;
      if (!(target instanceof Element)) return;
      const cell = target.closest("td,th");
      if (!end && !cell && event.key === "Tab") return;
      const table = lastTable();
      if (!table) return;
      if (!end && cell) {
        const rows = table.wrap.querySelector("table")?.rows;
        if (
          !rows ||
          cell.parentElement !== rows[rows.length - 1] ||
          target.closest("button,.md-table-resize,a")
        )
          return;
        if (event.key === "Tab" && cell.nextElementSibling) return;
        if (event.key === "ArrowDown" && target.tagName === "TEXTAREA") {
          const field = target as HTMLTextAreaElement;
          if (field.selectionEnd !== field.value.length) return;
        }
      } else if (!end) {
        if (target !== view.contentDOM) return;
        const selection = view.state.selection.main;
        if (
          !selection.empty ||
          selection.head < table.start ||
          selection.head > table.end + 1
        )
          return;
      }
      event.preventDefault();
      event.stopPropagation();
      move(table.missing);
    }

    canvas.addEventListener("mousedown", pointer, true);
    canvas.addEventListener("click", pointer, true);
    view.dom.addEventListener("keydown", key, true);
    return {
      destroy() {
        canvas.removeEventListener("mousedown", pointer, true);
        canvas.removeEventListener("click", pointer, true);
        view.dom.removeEventListener("keydown", key, true);
      },
    };
  });
}
