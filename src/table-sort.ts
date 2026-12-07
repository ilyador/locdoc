import { compareNames } from "./recent-documents.ts";

export type TableSort = {
  column: number;
  direction: "ascending" | "descending";
} | null;

export function nextSort(sort: TableSort, column: number): TableSort {
  if (sort?.column !== column) return { column, direction: "ascending" };
  return sort.direction === "ascending"
    ? { column, direction: "descending" }
    : null;
}

// Keep the source row numbers even when two rows look identical. Read each
// key once: a CSV lookup may have to scan a whole quoted record.
export function sortedRows(
  count: number,
  sort: TableSort,
  value: (row: number, column: number) => string,
): number[] {
  const order = Array.from({ length: count }, (_, i) => i + 1);
  if (!sort) return order;
  const keys = order.map((row) => {
    const text = value(row, sort.column).trim();
    return /^[+-]?(?:\d+(?:\.\d*)?|\.\d+)$/.test(text) ? Number(text) : text;
  });
  const sign = sort.direction === "ascending" ? 1 : -1;
  return order.sort((a, b) => {
    const left = keys[a - 1],
      right = keys[b - 1];
    if (left === right) return 0;
    if (left === "") return 1;
    if (right === "") return -1;
    // Group numbers together so mixed columns have a consistent order.
    if (typeof left === "number")
      return typeof right === "number" ? sign * (left - right) : -sign;
    if (typeof right === "number") return sign;
    return sign * compareNames(left, right);
  });
}

export function sortButton(
  th: HTMLTableCellElement,
  column: number,
  sort: TableSort,
  change: (next: TableSort) => void,
) {
  const button =
    th.querySelector<HTMLButtonElement>(".md-table-sort") ??
    th.ownerDocument.createElement("button");
  button.className = "md-table-sort";
  button.type = "button";
  if (sort?.column === column) th.setAttribute("aria-sort", sort.direction);
  else th.removeAttribute("aria-sort");
  const next = nextSort(sort, column);
  const label = next
    ? `Sort column ${column + 1} ${next.direction}`
    : "Restore original row order";
  button.title = label;
  button.setAttribute("aria-label", label);
  button.onclick = (event) => {
    event.stopPropagation();
    change(next);
  };
  if (!button.parentElement) th.append(button);
  return button;
}
