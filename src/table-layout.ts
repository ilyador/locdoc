import {
  type MarkdownTable,
  tableColumnMinimum,
  tableWidthUnit,
} from "./markdown-table";

// An internal divider first borrows space from the next column. Once that
// column reaches its minimum, or on the outer edge, the table itself grows.
function resized(widths: number[], index: number, delta: number) {
  const next = widths.slice();
  const change = Math.max(tableColumnMinimum - widths[index], delta);
  next[index] += change;
  if (index + 1 < next.length)
    next[index + 1] = Math.max(tableColumnMinimum, next[index + 1] - change);
  return next;
}

export function setupTableLayout(
  wrap: HTMLElement,
  table: HTMLTableElement,
  data: MarkdownTable,
  editable: boolean,
  isCurrent: () => boolean,
  commit: (widths: number[], focusColumn?: number) => void,
) {
  const doc = wrap.ownerDocument;
  const scroll = table.parentElement!;
  const group = doc.createElement("colgroup");
  const columns = data.widths.map(() => doc.createElement("col"));
  group.append(...columns);
  table.prepend(group);
  const apply = (widths: number[], unit: number) => {
    const total = widths.reduce((a, b) => a + b, 0);
    const narrowest = widths.reduce((a, b) => Math.min(a, b));
    // Preserve every column's minimum even for hand-written, uneven dashes.
    const minimum = total * Math.max(unit, tableColumnMinimum / narrowest);
    wrap.style.setProperty("--table-min", `${minimum}px`);
    columns.forEach(
      (col, index) => (col.style.width = `${(100 * widths[index]) / total}%`),
    );
  };
  apply(data.widths, tableWidthUnit);
  if (!editable) return () => {};

  const sign = () => (wrap.dir === "rtl" ? -1 : 1);
  const headers = Array.from(table.tHead!.rows[0].cells);
  const widths = () =>
    headers.map((cell) => cell.getBoundingClientRect().width);
  let drag: {
    handle: HTMLElement;
    index: number;
    pointer: number;
    x: number;
    startX: number;
    startScroll: number;
    gutter: number;
    widths: number[];
    next: number[];
  } | null = null;
  let frame = 0;

  function finish(save: boolean) {
    if (!drag) return;
    const last = drag;
    drag = null;
    if (frame) cancelAnimationFrame(frame);
    frame = 0;
    wrap.classList.remove("is-resizing");
    if (last.handle.hasPointerCapture?.(last.pointer))
      last.handle.releasePointerCapture(last.pointer);
    if (save && isCurrent() && last.next.some((n, i) => n !== last.widths[i]))
      commit(last.next);
    else {
      apply(data.widths, tableWidthUnit);
      scroll.scrollLeft = last.startScroll;
    }
  }

  function preview() {
    if (!drag) return;
    const delta = drag.x - drag.startX;
    const movement = sign() * delta;
    const borrowed =
      (drag.widths[drag.index + 1] ?? tableColumnMinimum) - tableColumnMinimum;
    // While centered, each extra pixel on the trailing edge also pushes the
    // leading edge out by one. Account for that until the gutter is gone.
    const expansion = Math.min(drag.gutter, Math.max(0, movement - borrowed));
    drag.next = resized(drag.widths, drag.index, movement + expansion);
    apply(drag.next, 1);
  }

  // Keep dragging past either visible edge, including when the outer handle
  // is already at the edge of a phone screen. Only this table pans.
  function pan() {
    frame = 0;
    if (!drag) return;
    const pane = wrap.closest<HTMLElement>(".writing-pane") ?? scroll;
    const { left } = pane.getBoundingClientRect();
    const right = left + pane.clientWidth;
    if (right <= left) return;
    const step = drag.x < left + 16 ? -8 : drag.x > right - 16 ? 8 : 0;
    if (!step) return;
    const before = scroll.scrollLeft;
    // A finger can reach the pane edge before there is anything to scroll.
    // Make room for the first pan when pulling the outer edge outward.
    if (
      step * sign() > 0 &&
      drag.index === columns.length - 1 &&
      (drag.x - drag.startX) * sign() > 0 &&
      scroll.scrollWidth <= scroll.clientWidth
    ) {
      drag.startX -= step;
      preview();
      frame = requestAnimationFrame(pan);
      return;
    }
    scroll.scrollLeft += step;
    if (scroll.scrollLeft === before) return;
    // Count only deliberate pan distance. Shrinking the table can clamp
    // scrollLeft on its own and must not amplify the next pointer movement.
    drag.startX -= scroll.scrollLeft - before;
    preview();
    frame = requestAnimationFrame(pan);
  }

  headers.forEach((cell, index) => {
    const handle = doc.createElement("span");
    handle.className = "md-table-resize";
    handle.dir = sign() === -1 ? "rtl" : "ltr";
    handle.tabIndex = 0;
    handle.setAttribute("role", "separator");
    handle.setAttribute("aria-orientation", "vertical");
    handle.setAttribute("aria-label", `Resize column ${index + 1}`);
    handle.setAttribute(
      "aria-valuenow",
      `${Math.round(parseFloat(columns[index].style.width))}`,
    );
    handle.title = "Drag to resize column or use the arrow keys";
    handle.onpointerdown = (event) => {
      if (drag || event.button !== 0 || !isCurrent()) return;
      event.preventDefault();
      event.stopPropagation();
      const start = widths();
      const pane = wrap.closest<HTMLElement>(".writing-pane");
      drag = {
        handle,
        index,
        pointer: event.pointerId,
        x: event.clientX,
        startX: event.clientX,
        startScroll: scroll.scrollLeft,
        gutter: pane
          ? Math.max(0, (pane.clientWidth - scroll.clientWidth) / 2)
          : 0,
        widths: start,
        next: start,
      };
      handle.setPointerCapture(event.pointerId);
      wrap.classList.add("is-resizing");
    };
    handle.onpointermove = (event) => {
      if (!drag || event.pointerId !== drag.pointer || handle !== drag.handle)
        return;
      drag.x = event.clientX;
      preview();
      if (!frame) frame = requestAnimationFrame(pan);
    };
    handle.onpointerup = (event) => {
      if (event.pointerId === drag?.pointer) finish(true);
    };
    handle.onpointercancel = handle.onlostpointercapture = (event) => {
      if (event.pointerId === drag?.pointer) finish(false);
    };
    handle.onkeydown = (event) => {
      if (event.key === "Escape" && drag) {
        event.preventDefault();
        event.stopPropagation();
        finish(false);
        return;
      }
      if (!/^(ArrowLeft|ArrowRight)$/.test(event.key) || drag || !isCurrent())
        return;
      event.preventDefault();
      event.stopPropagation();
      commit(
        resized(
          widths(),
          index,
          sign() * (event.key === "ArrowRight" ? 16 : -16),
        ),
        index,
      );
    };
    cell.append(handle);
  });
  return () => finish(false);
}
