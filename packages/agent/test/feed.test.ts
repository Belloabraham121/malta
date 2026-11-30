import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import WebSocket from "ws";
import { agentKeyFromEnv, DecisionLog, Feed, type DecisionRecord } from "../src/index.js";

const rec = (i: number): DecisionRecord => ({
  t: i,
  block: String(i),
  brain: "fast",
  choice: "hold",
  confidence: 0.9,
  reason: "r",
  verdict: "hold",
  ms: 1,
  trail: [],
  tick: 0,
  twap: 0,
  lower: 0,
  upper: 1,
  vsHoldBps: 0,
  nav: "1",
  hold: "1",
});

describe("feed", () => {
  it("refuses any host that is not loopback", () => {
    expect(() => new Feed("0.0.0.0", 7457, () => ({ type: "status", paused: false, brain: "fast", block: "0" }))).toThrow(/localhost/);
    expect(() => new Feed("192.168.1.2", 7457, () => ({ type: "status", paused: false, brain: "fast", block: "0" }))).toThrow();
  });

  it("sends hello then decisions to clients", async () => {
    const port = 18000 + Math.floor(Math.random() * 1000);
    const feed = new Feed("127.0.0.1", port, () => ({ type: "hello", vault: "0x1", history: [rec(1)], deployment: null }));
    await feed.start();
    const ws = new WebSocket(`ws://127.0.0.1:${port}`);
    const got: unknown[] = [];
    await new Promise<void>((resolve) => {
      ws.on("message", (m) => {
        got.push(JSON.parse(String(m)));
        if (got.length === 1) feed.broadcast({ type: "decision", record: rec(2) });
        if (got.length === 2) resolve();
      });
    });
    expect(got[0]).toMatchObject({ type: "hello", history: [{ block: "1" }] });
    expect(got[1]).toMatchObject({ type: "decision", record: { block: "2" } });
    ws.close();
    await feed.stop();
  });
});

describe("log and config", () => {
  it("appends and tails jsonl", () => {
    const log = new DecisionLog(join(mkdtempSync(join(tmpdir(), "malta-log-")), "runs", "a", "decisions.jsonl"));
    for (let i = 0; i < 5; i++) log.append(rec(i));
    expect(log.tail(2).map((r) => r.block)).toEqual(["3", "4"]);
    expect(log.raw(1)).toContain('"block":"4"');
  });

  it("agent key only from env and must be a real key", () => {
    const old = process.env.MALTA_AGENT_KEY;
    delete process.env.MALTA_AGENT_KEY;
    expect(() => agentKeyFromEnv()).toThrow(/not set/);
    process.env.MALTA_AGENT_KEY = "0x1234";
    expect(() => agentKeyFromEnv()).toThrow(/32-byte/);
    process.env.MALTA_AGENT_KEY = `0x${"11".repeat(32)}`;
    expect(agentKeyFromEnv()).toBe(`0x${"11".repeat(32)}`);
    if (old === undefined) delete process.env.MALTA_AGENT_KEY;
    else process.env.MALTA_AGENT_KEY = old;
  });
});
