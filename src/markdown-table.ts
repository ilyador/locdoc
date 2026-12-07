import {
  commentParser,
  sourceComments,
  writingBlocks,
} from "./comment-syntax.ts";

export type TableCell = { text: string; from: number; to: number };
// Each separator dash represents half the advance of a regular cell zero.
export const minimumColumnDashes = 18;
export type MarkdownTable = {
  rows: TableCell[][];
  separator: TableCell[];
  // Separator dash counts are relative widths; other Markdown readers simply
  // ignore their lengths. No hidden metadata or separate layout state is needed.
  widths: number[];
  // A column without colons starts where each cell's text starts: at the
  // right in a Hebrew cell. Colons ask for an edge or the center.
  align: ("start" | "left" | "center" | "right")[];
};

// Retain source offsets so editing a cell leaves its neighbors untouched.
function cells(line: string, offset: number): TableCell[] {
  const boundaries = [-1];
  for (let i = 0; i < line.length; i++) {
    if (line[i] === "\\") {
      i++;
      continue;
    }
    if (line[i] === "|") boundaries.push(i);
  }
  boundaries.push(line.length);
  const result: TableCell[] = [];
  for (let i = 1; i < boundaries.length; i++) {
    const from = boundaries[i - 1] + 1;
    const to = boundaries[i];
    const raw = line.slice(from, to);
    if (!raw.trim() && (i === 1 || i === boundaries.length - 1)) continue;
    const leading = raw.length - raw.trimStart().length;
    result.push({
      text: raw.trim().replace(/\\\|/g, "|"),
      from: offset + from + leading,
      to: Math.max(
        offset + from + leading,
        offset + to - (raw.length - raw.trimEnd().length),
      ),
    });
  }
  return result;
}

export function parseMarkdownTable(
  source: string,
  offset = 0,
): MarkdownTable | null {
  const lines = source.split("\n");
  if (lines.length < 2) return null;
  const header = cells(lines[0], offset);
  const separator = cells(lines[1], offset + lines[0].length + 1);
  if (
    !header.length ||
    separator.length !== header.length ||
    !separator.every((cell) => /^:?-+:?$/.test(cell.text))
  )
    return null;
  const align = separator.map((cell): MarkdownTable["align"][number] =>
    cell.text.endsWith(":")
      ? cell.text.startsWith(":")
        ? "center"
        : "right"
      : cell.text.startsWith(":")
        ? "left"
        : "start",
  );
  const rows = [header];
  let start = offset + lines[0].length + lines[1].length + 2;
  for (const line of lines.slice(2)) {
    if (!line.trim()) break;
    const row = cells(line, start).slice(0, header.length);
    while (row.length < header.length)
      row.push({
        text: "",
        from: start + line.length,
        to: start + line.length,
      });
    rows.push(row);
    start += line.length + 1;
  }
  return {
    rows,
    align,
    separator,
    widths: separator.map((cell) => cell.text.replace(/:/g, "").length),
  };
}

type Edit = { from: number; to: number; insert: string };

function insertion(from: number, insert: string): Edit {
  return { from, to: from, insert };
}

// A short row has virtual empty cells. Materialize only the ones through the
// requested column. Extra cells ignored by Markdown stay beyond the new column.
function insertCell(
  line: string,
  start: number,
  column: number,
  value: string,
) {
  const row = cells(line, start);
  if (row[column]) return insertion(row[column].from, ` ${value} | `);
  const tail = line.slice((row.at(-1)?.to ?? start) - start);
  const delimiter = tail.includes("|") ? "" : " |";
  const gaps = "  |".repeat(column - row.length);
  return insertion(start + line.length, `${delimiter}${gaps} ${value} |`);
}

// Keep the identities of unchanged characters across local and remote edits.
// Never split a surrogate pair when two emoji share half of one.
function replaceCell(old: string, value: string, start: number): Edit {
  let left = 0,
    end = old.length,
    next = value.length;
  while (left < end && old[left] === value[left]) left++;
  if (left && /[\uDC00-\uDFFF]/.test(old[left])) left--;
  while (end > left && next > left && old[end - 1] === value[next - 1]) {
    end--;
    next--;
  }
  if (/[\uDC00-\uDFFF]/.test(old[end])) {
    end++;
    next++;
  }
  return {
    from: start + left,
    to: start + end,
    insert: value.slice(left, next),
  };
}

function protectRecords(source: string, changes: Edit[]) {
  for (const record of sourceComments(source))
    if (changes.some(({ from, to }) => from < record.to && to > record.from))
      return null;
  return changes;
}

export function tableCellChange(
  source: string,
  row: number,
  column: number,
  value: string,
) {
  const cell = parseMarkdownTable(source)?.rows[row]?.[column];
  if (!cell) return null;
  const text = value.replace(/[\r\n]+/g, " ").trim();
  if (text && text === cell.text) return [];
  // A pipe is a delimiter unless an odd number of backslashes precedes it.
  const encoded = text.replace(/\\+\|?|\|/g, (match) =>
    match.endsWith("|") && match.length % 2 ? "\\" + match : match,
  );
  const start = source.lastIndexOf("\n", cell.from - 1) + 1;
  const end = source.indexOf("\n", cell.to);
  const line = source.slice(start, end < 0 ? undefined : end);
  const rowCells = cells(line, start);
  if (!rowCells[column])
    return protectRecords(source, [insertCell(line, start, column, encoded)]);
  if (text === cell.text) return [];
  if (!cell.text) {
    const paddedStart =
      start + line.slice(0, cell.from - start).trimEnd().length;
    return protectRecords(source, [
      {
        from: paddedStart,
        to: cell.to,
        insert: ` ${encoded} `,
      },
    ]);
  }
  const changes: Edit[] = [];
  // An exposed first cell can turn into a heading or list as it is typed.
  // Outer pipes also keep cleared edge cells from disappearing.
  if (!column && !line.trimStart().startsWith("|"))
    changes.push(insertion(cell.from, "| "));
  const suffix = line.slice(cell.to - start);
  let replacement = encoded;
  if (suffix.startsWith("|") && encoded.endsWith("\\")) replacement += " ";
  if (!text && !suffix.includes("|")) replacement += " |";
  changes.push(
    replaceCell(source.slice(cell.from, cell.to), replacement, cell.from),
  );
  return protectRecords(source, changes);
}

const tableParser = commentParser.configure(writingBlocks);

// Toolbar selections refer to the Markdown source. Translate just the selected
// part of one cell, preserving its inline formatting and escaped pipes.
export function tableSelection(source: string, from: number, to: number) {
  if (!source.includes("|")) return null;
  const tree = tableParser.parse(source);
  for (const side of [1, -1] as const) {
    let node = tree.resolveInner(from, side);
    while (node.name !== "Table" && node.parent) node = node.parent;
    if (node.name !== "Table" || to > node.to) continue;
    const offset = node.from;
    const block = source.slice(offset, node.to);
    const data = parseMarkdownTable(block, offset);
    if (!data) return null;
    for (const [row, cells] of data.rows.entries()) {
      const column = cells.findIndex(
        (cell) => cell.from <= from && to <= cell.to,
      );
      if (column < 0) continue;
      const cell = cells[column];
      // Pin delayed operations to a delimiter in this row, even when all
      // of its text changes. A one-cell short row may have no pipe at all.
      const lineStart = source.lastIndexOf("\n", from - 1) + 1;
      const leading = source.slice(lineStart, cells[0].from).indexOf("|");
      const trailing = source.slice(cells[0].to).match(/^[ \t]*\|/);
      const boundary =
        leading >= 0
          ? lineStart + leading
          : trailing
            ? cells[0].to + trailing[0].length - 1
            : lineStart - 1;
      return {
        row,
        column,
        boundary,
        replace(value: string, keepSelection = false) {
          const before = source.slice(cell.from, keepSelection ? to : from);
          const after = source.slice(to, cell.to);
          const changes = tableCellChange(
            block,
            row,
            column,
            before.replace(/\\\|/g, "|") + value + after.replace(/\\\|/g, "|"),
          );
          return (
            changes?.map((change) => ({
              from: offset + change.from,
              to: offset + change.to,
              insert: change.insert,
            })) ?? null
          );
        },
      };
    }
    return null;
  }
  return null;
}

export function appendTableRow(source: string) {
  const data = parseMarkdownTable(source);
  if (!data) return null;
  const end = source.split("\n", data.rows.length + 1).join("\n").length;
  return [insertion(end, "\n|" + "  |".repeat(data.widths.length))];
}

export function appendTableColumn(source: string) {
  const data = parseMarkdownTable(source);
  if (!data) return null;
  const column = data.widths.length;
  // Match the average width, including after a manual resize. A fixed three
  // dashes next to a resized column would make the new column tiny.
  const separator = "-".repeat(
    Math.round(data.widths.reduce((a, b) => a + b, 0) / column),
  );
  let start = 0;
  const changes = source
    .split("\n", data.rows.length + 1)
    .map((line, index) => {
      const change = insertCell(
        line,
        start,
        column,
        index === 1 ? separator : "",
      );
      start += line.length + 1;
      return change;
    });
  return protectRecords(source, changes);
}

// Remove the preceding line break with the body row. The header, separator
// and any conversation following the last row keep their original items.
export function removeTableRow(source: string, row: number) {
  const data = parseMarkdownTable(source);
  if (!data || !Number.isInteger(row) || row < 1 || row >= data.rows.length)
    return null;
  const lines = source.split("\n", row + 2);
  const to = lines.join("\n").length;
  return protectRecords(source, [
    { from: to - lines[row + 1].length - 1, to, insert: "" },
  ]);
}

export function removeTableColumn(source: string, column: number) {
  const data = parseMarkdownTable(source);
  if (
    !data ||
    data.widths.length === 1 ||
    !Number.isInteger(column) ||
    !data.separator[column]
  )
    return null;
  const changes: Edit[] = [];
  let start = 0;
  for (const line of source.split("\n", data.rows.length + 1)) {
    // Include surplus source cells and skip virtual ones. Neither should
    // shift into a visible column when the header gets shorter.
    const row = cells(line, 0);
    const cell = row[column];
    if (cell) {
      const from = line.slice(0, cell.from).trimEnd().length;
      let to = line.length - line.slice(cell.to).trimStart().length;
      let insert = "";
      if (row.length === 1) {
        // A ragged body row loses its only actual cell. Keep an explicit
        // empty cell so the line cannot end the table.
        insert = (from ? "" : "|") + "  " + (to < line.length ? "" : "|");
      } else if (from && to < line.length) {
        // Drop one adjacent separator only when both exist. An exposed
        // edge keeps its pipe, even when a two-column table becomes one.
        to++;
      }
      // Frame the remaining cell when narrowing to one column. In
      // particular Lezer needs a pipe *after* the sole separator token.
      const single = data.widths.length === 2 && row.length === 2;
      if (single && column === 1 && !line.trimStart().startsWith("|"))
        changes.push(insertion(start + row[0].from, "| "));
      changes.push({ from: start + from, to: start + to, insert });
      if (single && column === 0 && !line.slice(row[1].to).includes("|"))
        changes.push(insertion(start + row[1].to, " |"));
    }
    start += line.length + 1;
  }
  return protectRecords(source, changes);
}

// Change only the separator tokens, preserving alignment, spaces, escaped
// content and every body-cell offset outside this one Markdown line.
export function tableWidthChanges(source: string, widths: number[]) {
  const data = parseMarkdownTable(source);
  if (
    !data ||
    widths.length !== data.widths.length ||
    widths.some(
      (width) => !Number.isInteger(width) || width < minimumColumnDashes,
    )
  )
    return null;
  return data.separator.flatMap((cell, index) => {
    const dashes = "-".repeat(widths[index]);
    const insert =
      (cell.text.startsWith(":") ? ":" : "") +
      dashes +
      (cell.text.endsWith(":") ? ":" : "");
    return insert === cell.text
      ? []
      : [{ from: cell.from, to: cell.to, insert }];
  });
}

export function createMarkdownTable(rows: number, columns: number) {
  rows = Math.min(10, Math.max(1, Math.trunc(rows) || 1));
  columns = Math.min(8, Math.max(1, Math.trunc(columns) || 1));
  const row = (values: string[]) => `| ${values.join(" | ")} |`;
  return [
    row(Array.from({ length: columns }, (_, i) => `Column ${i + 1}`)),
    row(Array(columns).fill("---")),
    ...Array.from({ length: rows - 1 }, () => row(Array(columns).fill("   "))),
  ].join("\n");
}
