import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { runDemo } from "../src/demo.js";

/** Plan 12.1/12.2: a recorded demo replays to the same decisions with no model calls. */
describe.skipIf(!process.env.MALTA_FORK_TESTS)("demo record and replay on mainnet fork", () => {
  it("replay from tape repeats the recorded run exactly", async () => {
    const dir = mkdtempSync(join(tmpdir(), "malta-demo-"));
    const tapePath = join(dir, "tape.jsonl");
    const replies = ['{"choice":"B","confidence":90}', '{"choice":"A","confidence":40}', '{"move":"hold","reason":"calm"}'];
    let i = 0;
    const recorded = await runDemo({ home: join(dir, "a"), tapeMode: "record", tapePath, swaps: 60, every: 6, chat: async () => replies[i++ % replies.length]! });
    let calls = 0;
    const played = await runDemo({
      home: join(dir, "b"),
      tapeMode: "replay",
      tapePath,
      swaps: 60,
      every: 6,
      chat: async () => {
        calls++;
        return "";
      },
    });
    const key = (r: typeof recorded) => r.decisions.map((d) => `${d.brain}:${d.choice}:${d.verdict}:${d.code ?? ""}`);
    expect(calls).toBe(0);
    expect(key(played)).toEqual(key(recorded));
    expect(played.race).toEqual(recorded.race);
    expect(recorded.decisions.some((d) => d.verdict === "ok")).toBe(true);
    expect(recorded.epoch[0]).toMatch(/epoch closed/);
  }, 900_000);
});
