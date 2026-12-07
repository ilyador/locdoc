import { type MarkdownTable, minimumColumnDashes } from "./markdown-table";

// Keep both preview and commit in whole dashes. Only the first resize of
// a fluid table needs to convert neighboring widths from layout pixels.
function resized(widths: number[], index: number, delta: number) {
  return widths.map((width, i) =>
    Math.max(
      minimumColumnDashes,
      Math.round(width + (index === i ? delta : 0)),
    ),
  );
}

// Invert the gutter transition in style.css. While the grid uses both
// gutters, two of every three extra pixels move its origin. Add those pixels
// to the dragged column so the divider stays under the pointer.
function dragDistance(wrap: HTMLElement, width: number) {
  const page = wrap.parentElement?.clientWidth ?? 0;
  const pane = wrap.closest<HTMLElement>(".writing-pane")?.clientWidth ?? page;
  const gutter = Math.max(0, (pane - page) / 2);
  const threshold = page + gutter / 2;
  const shift = Math.min(gutter, Math.max(0, ((width - threshold) * 2) / 3));
  return (movement: number) =>
    movement -
    shift +
    Math.min(gutter, Math.max(0, 2 * (width - shift + movement - threshold)));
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
  const apply = (widths: number[]) => {
    const total = widths.reduce((a, b) => a + b, 0);
    const narrowest = widths.reduce((a, b) => Math.min(a, b));
    // Preserve every column's minimum even for hand-written, uneven dashes.
    const minimum = total * Math.max(1, minimumColumnDashes / narrowest);
    wrap.style.setProperty("--table-min", `${minimum / 2}ch`);
    wrap.classList.toggle(
      "has-column-widths",
      narrowest >= minimumColumnDashes,
    );
    columns.forEach(
      (col, index) => (col.style.width = `${(100 * widths[index]) / total}%`),
    );
  };
  apply(data.widths);
  if (!editable) return () => {};

  const sign = () => (wrap.dir === "rtl" ? -1 : 1);
  const headers = Array.from(table.tHead!.rows[0].cells);
  // CSS tracks zoom, font changes and late font loads for all tables. Read
  // its current zero advance only when converting a gesture to dash counts.
  const ruler = doc.createElement("span");
  ruler.className = "md-table-measure";
  ruler.setAttribute("aria-hidden", "true");
  wrap.append(ruler);
  const dashSize = () => (ruler.getBoundingClientRect().width || 8) / 2;
  const widths = (unit: number) =>
    data.widths.every((width) => width >= minimumColumnDashes)
      ? data.widths
      : headers.map((cell) => cell.getBoundingClientRect().width / unit);
  let drag: {
    handle: HTMLElement;
    index: number;
    pointer: number;
    x: number;
    startX: number;
    startScroll: number;
    distance: (movement: number) => number;
    unit: number;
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
    if (save && isCurrent() && last.next !== last.widths) commit(last.next);
    else {
      apply(data.widths);
      scroll.scrollLeft = last.startScroll;
    }
  }

  function preview() {
    if (!drag) return;
    const movement = sign() * (drag.x - drag.startX);
    if (!movement) {
      drag.next = drag.widths;
      apply(data.widths);
      return;
    }
    drag.next = resized(
      drag.widths,
      drag.index,
      drag.distance(movement) / drag.unit,
    );
    apply(drag.next);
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
    // Make room for the first pan when pulling a divider outward.
    if (
      step * sign() > 0 &&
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
      const unit = dashSize();
      const start = widths(unit);
      drag = {
        handle,
        index,
        pointer: event.pointerId,
        x: event.clientX,
        startX: event.clientX,
        startScroll: scroll.scrollLeft,
        unit,
        distance: dragDistance(wrap, table.getBoundingClientRect().width),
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
          widths(dashSize()),
          index,
          sign() * (event.key === "ArrowRight" ? 4 : -4),
        ),
        index,
      );
    };
    cell.append(handle);
  });
  return () => finish(false);
}
