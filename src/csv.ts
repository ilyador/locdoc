// Index record boundaries once. Only materialize the displayed rectangle:
// a small CSV made of commas or newlines can contain millions of cells.
export function csvGrid(raw: string) {
  const text = raw.replace(/^\uFEFF/, "");
  const starts: number[] = [];
  let columns = 0;
  function record(start: number, first = 0, cells?: string[], count = 0) {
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
      column++;
      if (text[i] !== ",") break;
      i++;
    }
    columns = Math.max(columns, column);
    return i + (text[i] === "\r" && text[i + 1] === "\n" ? 2 : 1);
  }
  for (let i = 0; i < text.length;) {
    starts.push(i);
    i = record(i);
  }
  return {
    rows: starts.length,
    columns,
    row(index: number, first: number, count: number) {
      const cells: string[] = [];
      record(starts[index], first, cells, count);
      while (cells.length < count) cells.push("");
      return cells;
    },
  };
}
