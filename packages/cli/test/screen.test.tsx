import React from "react";
import { render } from "ink-testing-library";
import { describe, expect, it } from "vitest";
import type { DecisionRecord } from "@malta/agent";
import { Kind, rulePreset, type BrainState } from "@malta/sdk";
import { feedLine, priceRows, raceSeries, Screen, type ScreenProps } from "../src/App.js";
import { bars, barChart, plot } from "../src/charts.js";
import { HELP, parseMove } from "../src/commands.js";
import { get, initialControls, press, sync } from "../src/controls.js";

const rec = (i: number, over: Partial<DecisionRecord> = {}): DecisionRecord => ({
  id: String(i),
  t: 1_700_000_000 + i * 12,
  block: String(100 + i),
  brain: "fast",
  choice: "hold",
  confidence: 0.91,
  reason: "fast pick",
  verdict: "hold",
  ms: 900,
  trail: [],
  tick: 202400 + (i % 7),
  twap: 202400,
  lower: 202000,
  upper: 202800,
  vsHoldBps: 10,
  nav: String(1000 + i),
  hold: "1000",
  ...over,
});

const state: BrainState = {
  block: 1n,
  time: 1,
  vault: "0x0000000000000000000000000000000000000001",
  vaultState: "Cooling",
  pool: { index: 0, id: "0x01", spotTick: 202403, twapTick: 202400, tickSpacing: 10 },
  position: { lower: 202000, upper: 202800, liquidity: 1n, inRange: true },
  navValue: 1n,
  holdValue: 1n,
  vsHoldBps: 21,
  ghosts: [],
  rules: rulePreset("balanced", true),
  lastMoveAt: 0,
  movesInWindow: 1,
  poolCount: 2,
};

const props = (over: Partial<ScreenProps> = {}): ScreenProps => ({
  title: "malta ── fork:mainnet",
  records: [rec(0), rec(1, { verdict: "ok", choice: "shift" }), ...Array.from({ length: 20 }, (_, i) => rec(i + 2)), rec(22, { verdict: "refused", code: "Cooldown", reason: "" })],
  snap: { state, heat: { from: 2020, width: 100, center: 2024, values: Array.from({ length: 81 }, (_, i) => (i === 40 ? 50 : i % 5)) } },
  controls: initialControls(),
  focus: "controls",
  agent: { running: false, paused: false, replaying: false },
  output: ["› /score"],
  input: "",
  busy: false,
  confirming: null,
  width: 160,
  ...over,
});

describe("dashboard screen", () => {
  it("shows every panel of the web view plus Controls", () => {
    const f = render(<Screen {...props()} />).lastFrame()!;
    for (const t of ["PRICE · RANGE · MOVES", "RULES & NOW", "FEE HEATMAP (HOOK)", "RACE", "DECISION FEED", "CONTROLS"]) expect(f).toContain(t);
    expect(f).toContain("cooldown 12h · 2 moves/day · stop-loss −5%");
    expect(f).toContain("range 202000..202800 IN · Cooling");
    expect(f).toContain("vs hold 0.21%");
    expect(f).toContain("HOOK refused: Cooldown");
    expect(f).toContain("Malta +2.2000%");
    expect(f).toContain("Hold +0.0000%");
    expect(f).toContain("█"); // heatmap and price chart drawn
    expect(f).toContain("─");
    expect(f).toMatch(/range 202000 \(below view\) \.\. 202800 \(above view\)/);
    for (const c of ["Brain", "Min confidence", "Range lower", "Move to this range", "Watch this range", "Pull the replay", "Rules preset", "Open a vault", "Deposit"]) expect(f).toContain(c);
    expect(f).toContain("‹ fast ›");
    expect(f).toContain("[ Start ]");
  });

  it("empty and confirm states", () => {
    const f = render(<Screen {...props({ records: [], snap: { state: null, heat: null }, confirming: "send it? (y/n)", focus: "prompt" })} />).lastFrame()!;
    expect(f).toContain("no vault yet");
    expect(f).toContain("no chain data");
    expect(f).toContain("waiting for the agent");
    expect(f).toContain("send it? (y/n)");
  });

  it("agent button follows the agent", () => {
    expect(render(<Screen {...props({ agent: { running: true, paused: false, replaying: true } })} />).lastFrame()).toContain("[ Pause ]");
    expect(render(<Screen {...props({ agent: { running: true, paused: true, replaying: false } })} />).lastFrame()).toContain("[ Resume ]");
  });
});

describe("charts", () => {
  it("plot draws lines, band and marks inside the box", () => {
    const rows = plot([{ values: [1, 2, 3, 4, 5], char: "─" }], 20, 5, { lower: [0, 0, 0, 0, 0], upper: [6, 6, 6, 6, 6], char: "░" }, [2]);
    expect(rows).toHaveLength(5);
    expect(rows.every((r) => r.length === 20)).toBe(true);
    expect(rows.join("")).toContain("─");
    expect(rows.join("")).toContain("●");
    expect(rows.join("")).toContain("░");
    expect(plot([], 10, 3).join("").trim()).toBe("");
  });

  it("bars scale to the max", () => {
    expect(bars([0, 5, 10], 3)).toBe(" ▄█");
    expect(barChart([0, 10], 2, 2)).toEqual([" █", " █"]);
  });

  it("price rows and race series come from records", () => {
    expect(priceRows([rec(0), rec(1, { verdict: "ok" })], 30, 6).join("")).toContain("●");
    expect(raceSeries([rec(0), rec(10)])).toEqual({ malta: [0, 1], hold: [0, 0] });
  });
});

describe("controls", () => {
  const ctx = { agentRunning: false, agentPaused: false };
  const at = (key: string) => initialControls().fields.findIndex((f) => f.key === key);

  it("brain choice cycles and sends /brain", () => {
    const r = press({ ...initialControls(), index: at("brain") }, { right: true }, ctx);
    expect(get(r.state, "brain")).toBe("llm");
    expect(r.command).toBe("/brain llm");
  });

  it("min confidence nudges and clamps", () => {
    let s = { ...initialControls(), index: at("minConf") };
    for (let i = 0; i < 10; i++) s = press(s, { right: true }, ctx).state;
    expect(get(s, "minConf")).toBe("1.00");
    expect(press(s, { left: true }, ctx).command).toBe("/confidence 0.95");
  });

  it("type a range, then apply it as a confirmed move", () => {
    let s = { ...initialControls(), index: at("rangeLo") };
    s = press(s, { enter: true }, ctx).state;
    for (const ch of "-1200") s = press(s, { ch }, ctx).state;
    s = press(s, { backspace: true }, ctx).state;
    for (const ch of "0") s = press(s, { ch }, ctx).state;
    s = press(s, { enter: true }, ctx).state;
    expect(get(s, "rangeLo")).toBe("-1200");
    s = press(s, { down: true }, ctx).state;
    s = press(s, { enter: true }, ctx).state;
    for (const ch of "600") s = press(s, { ch }, ctx).state;
    s = press(s, { enter: true }, ctx).state;
    s = press(s, { down: true }, ctx).state;
    expect(press(s, { enter: true }, ctx).command).toBe("/move shift -1200 600");
  });

  it("esc cancels an edit; garbage is ignored", () => {
    let s = press({ ...initialControls(), index: at("rangeLo") }, { enter: true }, ctx).state;
    s = press(s, { ch: "x" }, ctx).state;
    expect(s.buffer).toBe("");
    s = press(s, { ch: "5" }, ctx).state;
    s = press(s, { esc: true }, ctx).state;
    expect(get(s, "rangeLo")).toBe("0");
    expect(s.editing).toBe(false);
  });

  it("watch, replay, vault, deposit and agent actions", () => {
    const s = initialControls();
    const cmd = (key: string, c = ctx) => press({ ...s, index: at(key) }, { enter: true }, c).command;
    expect(cmd("addWatch")).toBe("/ghost add 0 0");
    expect(cmd("replay")).toBe("/replay 175 price 0");
    expect(cmd("newVault")).toBe("/vault new balanced");
    expect(cmd("deposit")).toBe("/deposit 20000 10");
    expect(cmd("exit")).toBe("/move exit");
    expect(cmd("agent")).toBe("/run");
    expect(cmd("agent", { agentRunning: true, agentPaused: false })).toBe("/pause");
    expect(cmd("agent", { agentRunning: true, agentPaused: true })).toBe("/resume");
  });

  it("live sync fills untouched fields only", () => {
    let s = sync(initialControls(), { rangeLo: "201000", rangeHi: "203000" });
    expect(get(s, "rangeLo")).toBe("201000");
    s = press({ ...s, index: at("rangeHi") }, { right: true }, ctx).state; // user nudged it
    s = sync(s, { rangeLo: "1", rangeHi: "2" });
    expect(get(s, "rangeLo")).toBe("1");
    expect(get(s, "rangeHi")).toBe("203060");
  });

  it("navigation wraps", () => {
    const s = initialControls();
    expect(press(s, { up: true }, ctx).state.index).toBe(s.fields.length - 1);
  });
});

describe("commands", () => {
  it("parses manual moves", () => {
    expect(parseMove(["exit"])).toMatchObject({ kind: Kind.Exit });
    expect(parseMove(["resize", "-5000"])).toMatchObject({ kind: Kind.Resize, resizeBps: -5000 });
    expect(parseMove(["shift", "100", "300"])).toMatchObject({ kind: Kind.Shift, tickLower: 100, tickUpper: 300 });
    expect(parseMove(["migrate", "1", "-60", "60"])).toMatchObject({ kind: Kind.Migrate, targetPool: 1n });
    expect(typeof parseMove(["shift"])).toBe("string");
  });

  it("help lists every command", () => {
    const cmds = HELP.map(([c]) => c.split(" ")[0]);
    for (const c of ["/init", "/vault", "/deposit", "/withdraw", "/ghost", "/ghosts", "/score", "/rules", "/brain", "/confidence", "/run", "/pause", "/move", "/explain", "/replay", "/export"]) {
      expect(cmds).toContain(c);
    }
  });

  it("feed line keeps confidence and reason", () => {
    expect(feedLine(rec(0))).toContain("conf 0.91");
    expect(feedLine(rec(0, { brain: "rules" }))).not.toContain("conf");
  });
});
