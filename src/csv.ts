import { sortedRows, type TableSort } from "./table-sort";

// Index record boundaries once. Only materialize the displayed rectangle
// and, when requested, the single column used for sorting.
// A small CSV made of commas or newlines can contain millions of cells.
export function csvGrid(raw: string) {
  const text = raw.replace(/^\uFEFF/, "");
  // Physical lines bound the number of records, even with quoted newlines.
  // A packed offset index leaves room for sorting millions of short rows.
  let capacity = 1;
  for (let i = 0; i < text.length; i++)
    if (text[i] === "\n" || text[i] === "\r") capacity++;
  const starts = new Uint32Array(capacity);
  let rows = 0;
  let columns = 0;
  function record(
    start: number,
    first = 0,
    cells?: string[],
    count = 0,
  ): number {
    let i = start,
      column = 0;
    for (;;) {
      const begin = i;
      const quoted = text[i] === '"';
      if (quoted) {
        i++;
        for (;;) {
          const quote = text.indexOf('"', i);
          if (quote < 0) throw new Error("Unclosed CSV quote");
          i = quote + 1;
          if (text[i] !== '"') break;
          i++;
        }
        if (i < text.length && !/[,\r\n]/.test(text[i]))
          throw new Error("Invalid CSV field");
      } else {
        while (i < text.length && !/[,\r\n]/.test(text[i])) i++;
      }
      if (cells && column >= first && cells.length < count)
        cells.push(
          quoted
            ? text.slice(begin + 1, i - 1).replace(/""/g, '"')
            : text.slice(begin, i),
        );
      if (cells?.length === count) return i;
      column++;
      if (text[i] !== ",") break;
      i++;
    }
    columns = Math.max(columns, column);
    return i + (text[i] === "\r" && text[i + 1] === "\n" ? 2 : 1);
  }
  for (let i = 0; i < text.length;) {
    starts[rows++] = i;
    i = record(i);
  }
  return {
    rows,
    columns,
    order(sort: TableSort) {
      if (!sort) return null;
      const key: string[] = [];
      return sortedRows(rows - 1, sort, (index) => {
        key.length = 0;
        record(starts[index], sort.column, key, 1);
        return key[0] ?? "";
      });
    },
    row(index: number, first: number, count: number) {
      const cells: string[] = [];
      record(starts[index], first, cells, count);
      while (cells.length < count) cells.push("");
      return cells;
    },
  };
}
