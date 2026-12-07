import test from "node:test";
import assert from "node:assert/strict";
import { JSDOM } from "jsdom";
import { nextSort, sortedRows, sortButton } from "../src/table-sort.ts";

test("sorting cycles through both directions and restores source order without reading cells", () => {
  const up = nextSort(null, 1);
  const down = nextSort(up, 1);
  assert.deepEqual(up, { column: 1, direction: "ascending" });
  assert.deepEqual(down, { column: 1, direction: "descending" });
  assert.deepEqual(nextSort(down, 0), { column: 0, direction: "ascending" });
  assert.equal(nextSort(down, 1), null);
  assert.deepEqual(
    sortedRows(3, null, () => assert.fail()),
    [1, 2, 3],
  );
});

test("signed decimals, natural names and equivalent values sort stably with blanks last", () => {
  const values = [
    " ",
    "Item 10",
    "-1.2",
    " +.5 ",
    "item 2",
    "-10",
    "0.50",
    "",
    "0",
    "ITEM 02",
  ];
  const up = nextSort(null, 2);
  for (const [sort, expected] of [
    [up, [6, 3, 9, 4, 7, 5, 10, 2, 1, 8]],
    [nextSort(up, 2), [2, 5, 10, 4, 7, 9, 3, 6, 1, 8]],
  ]) {
    const reads = [];
    const result = sortedRows(values.length, sort, (row, column) => {
      assert.equal(column, 2);
      reads.push(row);
      return values[row - 1];
    });
    assert.deepEqual(result, expected);
    assert.deepEqual(
      reads,
      values.map((_, i) => i + 1),
    );
  }
});

test("the sort control updates in place without opening a header editor or changing its text", () => {
  const dom = new JSDOM(
    "<table><thead><tr><th>Name</th><th>Rank</th></tr></thead></table>",
  );
  try {
    const cells = Array.from(dom.window.document.querySelectorAll("th"));
    cells[0].onclick = () => assert.fail("sort bubbled to header edit");
    const render = (sort) =>
      cells.map((th, column) => sortButton(th, column, sort, render));
    const [first, second] = render(null);
    first.focus();
    first.click();
    assert.equal(cells[0].textContent, "Name");
    assert.equal(cells[0].getAttribute("aria-sort"), "ascending");
    assert.match(first.getAttribute("aria-label"), /descending/);
    assert.ok(
      dom.window.document.activeElement === first,
      "keyboard focus survives a direction change",
    );
    first.click();
    assert.equal(cells[0].getAttribute("aria-sort"), "descending");
    assert.match(first.getAttribute("aria-label"), /original/);
    second.click();
    assert.equal(cells[0].hasAttribute("aria-sort"), false);
    assert.equal(cells[1].getAttribute("aria-sort"), "ascending");
  } finally {
    dom.window.close();
  }
});
