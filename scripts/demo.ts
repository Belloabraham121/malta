#!/usr/bin/env -S npx tsx
/**
 * Malta demo on a local mainnet fork, with the real OpenRouter brains.
 *   npx tsx scripts/demo.ts record     # calls the models, saves answers to demo/tape.jsonl
 *   npx tsx scripts/demo.ts replay     # plays the saved answers back (no network): same result every time
 * Needs: anvil, forge, OPENROUTER_API_KEY in .env (record only).
 */
import { mkdirSync } from "node:fs";
import { join } from "node:path";
import { runDemo } from "../packages/cli/src/demo.js";
import { ROOT } from "../packages/sim/src/env.js";

const mode = (process.argv[2] ?? "replay") as "record" | "replay" | "live";
const home = join(ROOT, ".malta", "demo");
mkdirSync(home, { recursive: true });
const tapePath = join(ROOT, "demo", "tape.jsonl");
mkdirSync(join(ROOT, "demo"), { recursive: true });

const r = await runDemo({ home, tapeMode: mode, tapePath, every: Number(process.env.DEMO_EVERY ?? 5), log: (l) => console.log(l) });
console.log(`\n${r.decisions.length} decisions. Summary: ${r.summaryPath}`);
