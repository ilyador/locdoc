import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { tsImport } from "tsx/esm/api";

test("the native syntax reference follows the tested editor examples", async () => {
  const { syntaxReference } = await tsImport(
    "../src/syntax-reference.ts",
    import.meta.url,
  );
  const file = new URL(
    "../ios/Resources/SyntaxReference.json",
    import.meta.url,
  );
  assert.deepEqual(
    JSON.parse(readFileSync(file, "utf8")),
    syntaxReference,
    "Regenerate with node --import tsx scripts/ios-syntax.mjs > ios/Resources/SyntaxReference.json",
  );
});

test("the native Ink player bundles the current playback engine and license", async () => {
  const { inkResources } = await import("../scripts/ios-ink.mjs");
  for (const [name, expected] of Object.entries(await inkResources())) {
    const file = new URL("../ios/Resources/" + name, import.meta.url);
    assert.ok(
      readFileSync(file, "utf8") === expected,
      "Regenerate with node scripts/ios-ink.mjs",
    );
  }
});
