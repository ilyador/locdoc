// Run from the repository root with bash scripts/test-node.sh ios/Integration/fixture.mjs.
// The optional runner can forward loopback to a Mac hosting the Swift compiler.
import { spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { once } from "node:events";
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import assert from "node:assert/strict";
import { freePort } from "../../test/fixtures/free-port.mjs";

const port = await freePort();
const base = "http://127.0.0.1:" + port;
const dir = await mkdtemp(join(tmpdir(), "locdoc-native-"));
const docs = join(dir, "docs");
const state = join(dir, "state");
const key = randomUUID();
let server;
try {
  await mkdir(docs);
  await mkdir(state);
  await writeFile(join(state, "owner.key"), key);
  server = spawn(resolve("target/debug/locdoc"), [], {
    cwd: dir,
    env: {
      ...process.env,
      LOCDOC_BIND: "127.0.0.1:" + port,
      LOCDOC_STATE: state,
      LOCDOC_DOCS: docs,
      LOCDOC_PUBLIC_URL: base,
    },
    stdio: ["ignore", "ignore", "inherit"],
  });
  const deadline = Date.now() + 10000;
  while (true) {
    if (server.exitCode !== null || Date.now() >= deadline)
      throw Error("The isolated server did not start");
    if (
      await fetch(base + "/api/config").then(
        (r) => r.ok,
        () => false,
      )
    )
      break;
    await delay(30);
  }
  const client = spawn(
    process.argv[2] ?? "ios/Integration/run.sh",
    [String(port), String(await freePort())],
    {
      stdio: ["pipe", "inherit", "inherit"],
      timeout: 180000,
    },
  );
  client.stdin.end(key + "\n");
  assert.equal((await once(client, "exit"))[0], 0, "Native integration failed");
  assert.equal(
    await readFile(join(docs, "Native.md"), "utf8"),
    "phone 🍊 desktop!",
  );
  console.log("Confirmed merged content on disk.");
} finally {
  if (server?.pid && server.exitCode === null && server.signalCode === null) {
    server.kill("SIGINT");
    await once(server, "exit");
  }
  await rm(dir, { recursive: true, force: true });
}
