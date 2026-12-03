// Regenerate with node scripts/ios-ink.mjs after updating inkjs or the shared
// playback engine. JavaScriptCore receives one local script and no host APIs.
import { readFile, writeFile } from "node:fs/promises";
import { fileURLToPath, pathToFileURL } from "node:url";
import { build } from "vite";

export async function inkResources() {
  const [{ output }] = await build({
    configFile: false,
    logLevel: "silent",
    build: {
      write: false,
      target: "safari17",
      lib: {
        entry: fileURLToPath(new URL("../src/ink-runtime.ts", import.meta.url)),
        formats: ["iife"],
        name: "LocdocInk",
      },
    },
  });
  const license = new URL("../LICENSE.md", import.meta.resolve("inkjs/full"));
  return {
    "InkRuntime.txt": output[0].code,
    "InkLicense.txt": await readFile(license, "utf8"),
  };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  for (const [name, text] of Object.entries(await inkResources()))
    await writeFile(new URL("../ios/Resources/" + name, import.meta.url), text);
}
