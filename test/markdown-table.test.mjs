import test from "node:test";
import assert from "node:assert/strict";
import { markdownLanguage } from "@codemirror/lang-markdown";
import {
  createMarkdownTable,
  tableCellChange,
  tableSelection,
  appendTableColumn,
  appendTableRow,
  removeTableRow,
  removeTableColumn,
  parseMarkdownTable,
  tableWidthChanges,
} from "../src/markdown-table.ts";

test("table cell targets retain offsets and escaped pipes", () => {
  const source = "| Name | Note |\n| :--- | ---: |\n| Ada | one \\| two |";
  const table = parseMarkdownTable(source, 20);
  assert.deepEqual(table.align, ["left", "right"]);
  assert.equal(table.rows[1][1].text, "one | two");
  const cell = table.rows[1][1];
  assert.equal(source.slice(cell.from - 20, cell.to - 20), "one \\| two");
});

test("a column without colons starts where its text starts, so Hebrew cells align right", () => {
  const table = parseMarkdownTable(
    "| שם | Name | Note |\n| --- | :--- | :---: |\n| דנה | Ada | x |",
  );
  assert.deepEqual(table.align, ["start", "left", "center"]);
});

test("empty cells and missing trailing cells stay addressable", () => {
  const table = parseMarkdownTable(
    "| A | B |\n| --- | :---: |\n|   | ok |\n| only |",
  );
  assert.equal(table.rows.length, 3);
  assert.equal(table.rows[1][0].text, "");
  assert.equal(table.rows[2][1].text, "");
  assert.equal(table.align[1], "center");
  for (const row of table.rows)
    for (const cell of row) assert.ok(cell.from <= cell.to);
});

test("supports tables without outer pipes and rejects malformed separators", () => {
  assert.deepEqual(
    parseMarkdownTable("Name | Value\n--- | ---\nA | B").rows.map((r) =>
      r.map((c) => c.text),
    ),
    [
      ["Name", "Value"],
      ["A", "B"],
    ],
  );
  assert.equal(parseMarkdownTable("Name | Value\nnot | a separator"), null);
  assert.equal(parseMarkdownTable("Name | Value\n---"), null);
});

test("picker dimensions produce valid Markdown including a header-only table", () => {
  for (const [rows, columns] of [
    [1, 1],
    [3, 4],
    [6, 8],
  ]) {
    const parsed = parseMarkdownTable(createMarkdownTable(rows, columns));
    assert.equal(parsed.rows.length, rows);
    assert.ok(parsed.rows.every((row) => row.length === columns));
    const nodes = [];
    markdownLanguage.parser.parse(createMarkdownTable(rows, columns)).iterate({
      enter(node) {
        nodes.push(node.name);
      },
    });
    assert.equal(nodes.filter((name) => name === "Table").length, 1);
    // Lezer omits empty body-cell nodes, but retains each body row.
    assert.equal(nodes.filter((name) => name === "TableCell").length, columns);
    assert.equal(nodes.filter((name) => name === "TableRow").length, rows - 1);
  }
});

test("column widths round-trip as ordinary Markdown without changing contents or alignment", () => {
  const source = "Name | Note\n :--- | ---: \nAda | one \\| two";
  const changes = tableWidthChanges(source, [70, 30]);
  let resized = source;
  for (const change of changes.toReversed())
    resized =
      resized.slice(0, change.from) + change.insert + resized.slice(change.to);
  const parsed = parseMarkdownTable(resized);
  assert.deepEqual(parsed.widths, [70, 30]);
  assert.deepEqual(parsed.align, ["left", "right"]);
  assert.deepEqual(
    parsed.rows.map((row) => row.map((cell) => cell.text)),
    [
      ["Name", "Note"],
      ["Ada", "one | two"],
    ],
  );
  const nodes = [];
  markdownLanguage.parser.parse(resized).iterate({
    enter(node) {
      nodes.push(node.name);
    },
  });
  assert.equal(
    nodes.filter((name) => name === "Table").length,
    1,
    "the result remains standard Markdown",
  );
  assert.equal(tableWidthChanges(source, [0, 120]), null);
  assert.equal(tableWidthChanges(source, [NaN, 120]), null);
  assert.equal(tableWidthChanges(source, [120]), null);
});

function apply(source, edits) {
  assert.ok(edits);
  for (const { from, to, insert } of edits.toReversed())
    source = source.slice(0, from) + insert + source.slice(to);
  const table = markdownLanguage.parser.parse(source).topNode.firstChild;
  assert.equal(table?.name, "Table");
  assert.equal(table.to, source.split("\n\n")[0].length);
  return source;
}

test("cell edits preserve inline syntax and untouched characters, including escaped pipes and emoji", () => {
  const source = "|A|B|\n|-|-|\n|a\\|b😀c|[link](x.md)|";
  const edits = tableCellChange(source, 1, 0, "a|b😁c");
  const from = source.indexOf("😀");
  assert.deepEqual(edits, [{ from, to: from + 2, insert: "😁" }]);
  assert.equal(apply(source, edits), source.replace("😀", "😁"));
  const changed = apply(source, tableCellChange(source, 1, 0, "a|b\r\nc\\"));
  assert.deepEqual(
    parseMarkdownTable(changed).rows[1].map((c) => c.text),
    ["a|b c\\", "[link](x.md)"],
  );
  assert.equal(tableCellChange(source, 1, 2, "x"), null);
});

test("clearing unwrapped edges and typing block punctuation keeps the table intact", () => {
  let source = "Name | Value\n--- | ---\nAda | 1";
  for (const [row, col, value] of [
    [0, 0, ""],
    [0, 1, ""],
    [1, 0, "# Heading"],
    [1, 1, ""],
  ]) {
    source = apply(source, tableCellChange(source, row, col, value));
    assert.equal(parseMarkdownTable(source).rows[row][col].text, value);
  }
});

test("editing a missing trailing cell pads a ragged row without touching another row", () => {
  for (const last of ["Ada", "| Ada |", "| Ada |  |"]) {
    const source = "A | B | C\n--- | --- | ---\n" + last;
    const changed = apply(source, tableCellChange(source, 1, 2, "x | y"));
    assert.deepEqual(
      parseMarkdownTable(changed).rows[1].map((c) => c.text),
      ["Ada", "", "x | y"],
    );
  }
});

test("adding columns retains alignment, resized widths, short rows, surplus source and following records", () => {
  const note = "\n\n[[comment(A): keep]]";
  const source = "A | B\n:------ | ----------:\nAda\n| x | y | extra |" + note;
  const changed = apply(source, appendTableColumn(source));
  const table = parseMarkdownTable(changed);
  assert.deepEqual(table.widths, [6, 10, 8]);
  assert.deepEqual(table.align, ["left", "right", "start"]);
  assert.deepEqual(
    table.rows.map((row) => row.map((c) => c.text)),
    [
      ["A", "B", ""],
      ["Ada", "", ""],
      ["x", "y", ""],
    ],
  );
  assert.ok(changed.endsWith("extra |" + note));
  assert.equal(appendTableColumn("no table"), null);
});

test("row insertion works on a header-only table and leaves comments in place", () => {
  const note = "\n\n[[comment(A): keep]]";
  const source = createMarkdownTable(1, 2) + note;
  const changed = apply(source, appendTableRow(source));
  assert.ok(changed.endsWith(note));
  assert.deepEqual(
    parseMarkdownTable(changed).rows[1].map((c) => c.text),
    ["", ""],
  );
  const embedded = "| A |\n| - |\n| [[comment(A): keep]] |";
  assert.equal(tableCellChange(embedded, 1, 0, "erase"), null);
});

test("typing in padded blank cells keeps the source readable", () => {
  const source = createMarkdownTable(2, 2);
  const value = apply(source, tableCellChange(source, 1, 0, "Ocean"));
  assert.ok(value.includes("| Ocean |"));
});

test("toolbar selections materialize missing cells and preserve surrounding escapes", () => {
  const source = "A | B | C\n--- | --- | ---\n| one \\| two |";
  const changed = apply(source, tableCellChange(source, 1, 2, ""));
  assert.ok(changed.endsWith("|  |  |"));
  const at = changed.indexOf("two");
  const selection = tableSelection(changed, at, at + 3);
  assert.equal(selection.column, 0);
  const linked = apply(
    changed,
    selection.replace("[A|B](https://example.org)"),
  );
  assert.ok(linked.includes("one \\| [A\\|B](https://example.org)"));
  assert.equal(tableSelection(changed, at, changed.length), null);
  assert.equal(
    tableSelection("```\n" + changed + "\n```", at + 4, at + 7),
    null,
  );
});

test("removing body rows leaves the header and following conversation intact", () => {
  const note = "\n\n[[comment(A): keep]]\n\nAfter";
  const header = "| Name |\n| :-------: |";
  const source = header + "\n| Ada |\n| Eve |\n| Bob |" + note;
  for (const [row, name] of [
    [1, "Ada"],
    [2, "Eve"],
    [3, "Bob"],
  ]) {
    assert.equal(
      apply(source, removeTableRow(source, row)),
      source.replace("\n| " + name + " |", ""),
    );
  }
  const only = header + "\n| Ada |" + note;
  assert.equal(apply(only, removeTableRow(only, 1)), header + note);
  for (const row of [-1, 0, 1.5, 4, NaN])
    assert.equal(removeTableRow(source, row), null);
  assert.equal(removeTableRow(header, 1), null);
  assert.equal(removeTableRow("text", 1), null);
});

test("deleting a column touches only its source tokens and preserves alignment, escapes and extra cells", () => {
  const note = "\n\n[[comment(A): keep]]";
  const source =
    "| A | B | C |\n| :------ | :---: | ----------: |\n| a\\|b | x | [link](x.md) | extra |" +
    note;
  const edits = removeTableColumn(source, 1);
  assert.deepEqual(
    edits.map(({ from, to, insert }) => [source.slice(from, to), insert]),
    [
      [" B |", ""],
      [" :---: |", ""],
      [" x |", ""],
    ],
  );
  const changed = apply(source, edits);
  assert.equal(
    changed,
    "| A | C |\n| :------ | ----------: |\n| a\\|b | [link](x.md) | extra |" +
      note,
  );
  const parsed = parseMarkdownTable(changed);
  assert.deepEqual(parsed.widths, [6, 10]);
  assert.deepEqual(parsed.align, ["left", "right"]);
  assert.deepEqual(
    parsed.rows[1].map((c) => c.text),
    ["a|b", "[link](x.md)"],
  );
  for (const column of [-1, 1.5, 3, NaN])
    assert.equal(removeTableColumn(source, column), null);
  assert.equal(removeTableColumn("not a table", 0), null);
});

test("removing either column leaves a valid one-column table with optional outer pipes, blank and ragged rows", () => {
  for (const left of ["", "| "])
    for (const right of ["", " |"]) {
      const line = (a, b) => left + a + " | " + b + right;
      const source = [
        line("Name", "# Heading"),
        line(":---", "-----:"),
        line("one \\| two", "- list"),
        "|  |  |",
        "Ada",
        "| Eve",
        "Bob |",
        "| Mia |",
        "| x | y | surplus |",
      ].join("\n");
      const before = parseMarkdownTable(source);
      for (const column of [0, 1]) {
        const changed = apply(source, removeTableColumn(source, column));
        const after = parseMarkdownTable(changed);
        assert.deepEqual(
          after.rows.map((row) => row[0].text),
          before.rows.map((row) => row[1 - column].text),
        );
        assert.deepEqual(after.align, [before.align[1 - column]]);
        assert.ok(changed.endsWith("surplus |"));
        assert.equal(removeTableColumn(changed, 0), null);
      }
    }
});

test("deletions refuse hidden records in their range and preserve unrelated comment items", () => {
  const record = "[[comment(A): keep]]";
  const source = "| A | B |\n| --- | --- |\n| x | " + record + " |\n| y | z |";
  assert.equal(removeTableRow(source, 1), null);
  assert.equal(removeTableColumn(source, 1), null);
  for (const changes of [
    removeTableRow(source, 2),
    removeTableColumn(source, 0),
  ]) {
    const at = source.indexOf(record);
    assert.ok(
      changes.every(({ from, to }) => to <= at || from >= at + record.length),
    );
    assert.ok(apply(source, changes).includes(record));
  }
});
