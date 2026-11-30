import React from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import { Feed, Heatmap, PriceChart, RaceChart, RulesPanel } from "../src/components.js";
import { initialState, readParams, reduce, scale, series, type Rec } from "../src/model.js";

const rec = (i: number, over: Partial<Rec> = {}): Rec => ({
  t: 1000 + i * 12,
  block: String(i),
  brain: i % 3 === 0 ? "rules" : i % 3 === 1 ? "fast" : "llm",
  choice: "hold",
  confidence: 0.9,
  reason: "calm",
  verdict: "hold",
  tick: 202400 + i,
  twap: 202400,
  lower: 202000,
  upper: 202800,
  vsHoldBps: i,
  nav: String(1000 + i),
  hold: "1000",
  ...over,
});

describe("view model", () => {
  it("hello then decisions, with dedupe and connection state", () => {
    let s = reduce(initialState, { type: "hello", vault: "0xabc", history: [rec(1), rec(2)], deployment: { rpcUrl: "http://127.0.0.1:8545", hook: "0xh", pools: [] } });
    expect(s).toMatchObject({ connected: true, vault: "0xabc", rpcUrl: "http://127.0.0.1:8545" });
    s = reduce(s, { type: "decision", record: rec(2) });
    s = reduce(s, { type: "decision", record: rec(3) });
    expect(s.records.map((r) => r.block)).toEqual(["1", "2", "3"]);
    s = reduce(s, { type: "status", paused: true, brain: "llm", block: "3" });
    expect(s).toMatchObject({ paused: true, brain: "llm" });
    expect(reduce(s, { type: "close" }).connected).toBe(false);
  });

  it("series: moves, race and counts", () => {
    const rs = [rec(0), rec(1, { verdict: "ok", choice: "shift" }), rec(2, { verdict: "refused", code: "Cooldown" }), rec(3, { nav: "1010" })];
    const s = series(rs);
    expect(s.moves).toEqual([{ t: 1012, tick: 202401, choice: "shift" }]);
    expect(s.race.at(-1)).toEqual({ t: 1036, malta: 1, hold: 0 });
    expect(s.counts["llm:refused"]).toBe(1);
  });

  it("scale maps into the box", () => {
    const y = scale([0, 10], 100, 0);
    expect(y(0)).toBe(100);
    expect(y(10)).toBe(0);
  });

  it("feed address must be localhost", () => {
    expect(readParams("").feed).toBe("ws://127.0.0.1:7457");
    expect(() => readParams("?feed=ws://evil.example:7457")).toThrow();
    expect(readParams("?rpc=http://127.0.0.1:8545&vault=0x1")).toMatchObject({ rpc: "http://127.0.0.1:8545", vault: "0x1" });
  });
});

describe("components", () => {
  const rs = Array.from({ length: 20 }, (_, i) => rec(i, i === 5 ? { verdict: "ok", choice: "shift" } : i === 6 ? { verdict: "refused", code: "Cooldown" } : {}));

  it("feed shows brains, confidence and the hook verdict", () => {
    const html = renderToStaticMarkup(<Feed records={rs} />);
    expect(html).toContain("HOOK refused: Cooldown");
    expect(html).toContain("conf 0.90");
    expect(html).toContain("moved");
  });

  it("charts draw paths and markers", () => {
    const price = renderToStaticMarkup(<PriceChart records={rs} />);
    expect(price).toContain("<path");
    expect(price).toContain("<circle");
    const race = renderToStaticMarkup(<RaceChart records={rs} />);
    expect(race).toContain("Malta +1.9000%");
    expect(race).toContain("Hold +0.0000%");
  });

  it("empty states", () => {
    expect(renderToStaticMarkup(<PriceChart records={[]} />)).toContain("not enough data");
    expect(renderToStaticMarkup(<Heatmap buckets={[]} from={0} />)).toContain("no chain data");
    expect(renderToStaticMarkup(<RulesPanel rules={null} records={[]} />)).toContain("no chain data");
  });
});
