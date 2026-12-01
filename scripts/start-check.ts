#!/usr/bin/env -S npx tsx
/** Runs the Start button's command once, prints every line or the full error, then stops. */
import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { run, Session } from "../packages/cli/src/index.js";

const s = new Session({ home: mkdtempSync(join(tmpdir(), "malta-start-")), feedPort: null });
try {
  const o = await run(s, process.argv[2] ?? "/start balanced 11 19000 10 fast 0.80");
  console.log(o.lines.join("\n"));
} catch (e) {
  console.log("FAILED:", (e as Error).message);
  console.log((e as Error).stack?.split("\n").slice(0, 12).join("\n"));
} finally {
  await s.close();
  process.exit(0);
}
