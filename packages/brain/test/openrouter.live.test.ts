import { describe, expect, it } from "vitest";
import { loadEnv } from "@malta/sim";
import { decide, emptyMemory, explain, fastBrain, llmBrain, DEFAULT_FAST_MODEL, DEFAULT_SLOW_MODEL } from "../src/index.js";
import { ctx, state, strategy } from "./helpers.js";

loadEnv();

/** Calls the real OpenRouter free models. Run with MALTA_LIVE_LLM=1 (needs OPENROUTER_API_KEY in .env). */
describe.skipIf(!process.env.MALTA_LIVE_LLM || !process.env.OPENROUTER_API_KEY)("OpenRouter live", () => {
  const ghost = { id: 1n, lower: 202200, upper: 202600, scoreBps: 340, ageSec: 5 * 86400 };

  it("fast brain answers a valid choice in seconds", async () => {
    const a = await fastBrain(ctx(state({ ghosts: [ghost], vsHoldBps: 210 })), { model: DEFAULT_FAST_MODEL, minConfidence: 0 });
    console.log("fast:", a.note, `${a.ms}ms`);
    expect(a.proposal).not.toBeNull();
    expect(a.ms).toBeLessThan(15_000);
  }, 60_000);

  it("slow brain answers with a reason", async () => {
    const a = await llmBrain(ctx(state({ ghosts: [ghost], vsHoldBps: 210 })), { model: DEFAULT_SLOW_MODEL });
    console.log("llm:", a.note, `${a.ms}ms`);
    expect(a.proposal).not.toBeNull();
  }, 90_000);

  it("whole pipe on a live model", async () => {
    const d = await decide(ctx(state({ ghosts: [ghost] })), emptyMemory(), strategy());
    console.log("pipe:", d.trail.map((t) => `${t.brain}: ${t.note}`).join(" | "));
    expect(["hold", "shift", "shrink", "migrate", "exit"]).toContain(d.proposal.choice);
  }, 120_000);

  it("explain answers from the log", async () => {
    const text = await explain(
      "why did you hold?",
      '{"t":"12:16","brain":"llm","choice":"hold","reason":"volume spike looks like wash trading"}',
      "Vault Active, in range",
      { model: DEFAULT_SLOW_MODEL },
    );
    console.log("explain:", text.slice(0, 200));
    expect(text.length).toBeGreaterThan(5);
  }, 90_000);
});
