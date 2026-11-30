import React from "react";
import { render } from "ink-testing-library";
import { describe, expect, it } from "vitest";
import type { DecisionRecord } from "@malta/agent";
import { Kind, rulePreset, type BrainState } from "@malta/sdk";
import { ethPrice, feedLine, priceRows, raceSeries, Screen, type ScreenProps } from "../src/App.js";
import { bars, barChart, plot } from "../src/charts.js";
import { HELP, parseMove } from "../src/commands.js";
import { completeMenu, get, menuItems, press, setupControls, sync, vaultControls } from "../src/controls.js";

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

const wallet = {
  address: "0x70997970C51812dc3A010C7d01b50e0d17dc79C8",
  usdc: 9_980_000n * 10n ** 6n,
  weth: 9_990n * 10n ** 18n,
  shares: 5n * 10n ** 14n,
  totalShares: 10n ** 15n,
  myValue: 6n * 10n ** 18n,
};

const props = (over: Partial<ScreenProps> = {}): ScreenProps => ({
  title: "malta ── mainnet fork",
  records: [rec(0), rec(1, { verdict: "ok", choice: "shift" }), ...Array.from({ length: 20 }, (_, i) => rec(i + 2)), rec(22, { verdict: "refused", code: "Cooldown", reason: "" })],
  snap: { state, heat: { from: 2020, width: 100, center: 2024, values: Array.from({ length: 81 }, (_, i) => (i === 40 ? 50 : i % 5)) }, wallet },
  controls: vaultControls(),
  agent: { running: false, paused: false, replaying: false },
  output: ["› /score"],
  input: "",
  menu: null,
  busy: false,
  confirming: null,
  width: 160,
  ...over,
});

describe("setup screen", () => {
  it("the full dashboard is there from the start, setup settings on the right", () => {
    const f = render(<Screen {...props({ controls: setupControls(), snap: { state: null, heat: null, wallet: null }, records: [] })} />).lastFrame()!;
    for (const t of ["WALLET & VAULT", "PRICE · RANGE · MOVES", "RACE: YOU VS JUST HOLDING", "FEE HEATMAP", "DECISION FEED", "SETUP: CHOOSE, THEN START"]) expect(f).toContain(t);
    for (const c of ["Rules", "Range ± %", "Deposit USDC", "Deposit WETH", "Brain", "Min confidence", "After Start", "[ Start ]"]) expect(f).toContain(c);
    expect(f).toContain("◀ balanced ▶");
    expect(f).toContain("◀ play swaps ▶");
    expect(f).toContain("┈"); // empty chart frames, not missing panels
    expect(f).toContain("set your settings on the right, then press Start");
  });

  it("start builds one command from the settings", () => {
    let s = setupControls();
    s = press(s, { right: true }).state; // balanced -> aggressive
    s = press({ ...s, index: 1 }, { right: true }).state; // 10 -> 11 %
    const r = press({ ...s, index: s.fields.length - 1 }, { enter: true });
    expect(r.command).toBe("/start aggressive 11 20000 10 fast 0.80 play");
    const wait = press({ ...s, index: s.fields.length - 2 }, { right: true }).state;
    expect(press({ ...wait, index: wait.fields.length - 1 }, { enter: true }).command).toBe("/start aggressive 11 20000 10 fast 0.80");
  });
});

describe("vault screen", () => {
  it("shows wallet, chart panels, feed and the vault settings", () => {
    const f = render(<Screen {...props()} />).lastFrame()!;
    for (const t of ["WALLET & VAULT", "PRICE · RANGE · MOVES", "RACE: YOU VS JUST HOLDING", "FEE HEATMAP", "DECISION FEED", "SETTINGS FOR THIS VAULT"]) expect(f).toContain(t);
    expect(f).toContain("9,980,000 USDC");
    expect(f).toContain("9,990 WETH");
    expect(f).toContain("vault shares 50.00%");
    expect(f).toMatch(/ETH \$[\d,]+ · my range \$[\d,]+–\$[\d,]+ IN RANGE/);
    expect(f).toContain("vs just holding 0.21%");
    expect(f).toContain("HOOK refused: Cooldown");
    expect(f).toContain("Malta +2.2000%");
    for (const c of ["Auto-pilot", "Move my money here", "Exit to USDC", "Watch this range", "Play real swaps", "Withdraw all"]) expect(f).toContain(c);
    expect(f).not.toContain("Open a vault");
  });

  it("selected setting shows its help line", () => {
    const f = render(<Screen {...props({ controls: { ...vaultControls(), index: 13 } })} />).lastFrame()!;
    expect(f).toContain("plays the trades; the agent decides on each block");
  });

  it("slash menu lists commands", () => {
    const items = menuItems("/", HELP);
    const f = render(<Screen {...props({ input: "/", menu: { items, index: 0 } })} />).lastFrame()!;
    expect(f).toContain("/start");
    expect(f).toContain("/deposit");
    expect(f).toContain("Tab/Enter use");
  });

  it("confirm prompt", () => {
    expect(render(<Screen {...props({ confirming: "send it? (y/n)" })} />).lastFrame()).toContain("send it? (y/n)");
  });

  it("ETH price from a pool tick is sane", () => {
    const p = ethPrice(202403);
    expect(p).toBeGreaterThan(1000);
    expect(p).toBeLessThan(10000);
    expect(ethPrice(202800)).toBeLessThan(p); // higher tick = cheaper ETH in a USDC/WETH pool
  });
});

describe("slash menu", () => {
  it("'/' lists everything; a prefix filters; args stop the menu", () => {
    expect(menuItems("/", HELP).length).toBeGreaterThan(20);
    expect(menuItems("/de", HELP).map((m) => m.cmd)).toEqual(["/deposit"]);
    expect(menuItems("/pa", HELP).map((m) => m.cmd)).toEqual(["/pause"]);
    expect(menuItems("/deposit 1", HELP)).toEqual([]);
    expect(menuItems("hello", HELP)).toEqual([]);
  });

  it("completion fills args or runs", () => {
    const pick = (c: string) => menuItems(c, HELP)[0]!;
    expect(completeMenu(pick("/sco"))).toEqual({ input: "/score", run: true });
    expect(completeMenu(pick("/dep"))).toEqual({ input: "/deposit ", run: false });
    expect(completeMenu(menuItems("/init", HELP)[0]!)).toEqual({ input: "/init fork", run: true });
    expect(completeMenu(pick("/move"))).toEqual({ input: "/move ", run: false });
  });
});

describe("vault settings", () => {
  const ctx = { agentRunning: false, agentPaused: false };
  const v = vaultControls();
  const at = (key: string) => v.fields.findIndex((f) => f.key === key);
  const cmd = (key: string, c = ctx) => press({ ...v, index: at(key) }, { enter: true }, c).command;

  it("every button is a normal command", () => {
    expect(cmd("applyRange")).toBe("/move shift 0 0");
    expect(cmd("exit")).toBe("/move exit");
    expect(cmd("addWatch")).toBe("/ghost add 0 0");
    expect(cmd("replay")).toBe("/replay 175 price 0");
    expect(cmd("deposit")).toBe("/deposit 5000 2");
    expect(cmd("withdraw")).toBe("/withdraw all");
    expect(cmd("agent")).toBe("/run");
    expect(cmd("agent", { agentRunning: true, agentPaused: false })).toBe("/pause");
    expect(cmd("agent", { agentRunning: true, agentPaused: true })).toBe("/resume");
  });

  it("brain and confidence apply at once in the vault, not in setup", () => {
    expect(press({ ...v, index: at("brain") }, { right: true }).command).toBe("/brain llm");
    expect(press({ ...v, index: at("minConf") }, { left: true }).command).toBe("/confidence 0.75");
    expect(press({ ...setupControls(), index: 4 }, { right: true }).command).toBeUndefined();
    expect(setupControls().fields[4]!.key).toBe("brain");
  });

  it("type a number, Esc cancels, garbage ignored", () => {
    let s = press({ ...v, index: at("rangeLo") }, { enter: true }).state;
    for (const ch of "-12x00") s = press(s, { ch }).state;
    s = press(s, { enter: true }).state;
    expect(get(s, "rangeLo")).toBe("-1200");
    s = press(s, { enter: true }).state;
    s = press(s, { ch: "5" }).state;
    s = press(s, { esc: true }).state;
    expect(get(s, "rangeLo")).toBe("-1200");
  });

  it("live sync fills untouched fields only", () => {
    let s = sync(v, { rangeLo: "201000", rangeHi: "203000" });
    s = press({ ...s, index: at("rangeHi") }, { right: true }).state;
    s = sync(s, { rangeLo: "1", rangeHi: "2" });
    expect(get(s, "rangeLo")).toBe("1");
    expect(get(s, "rangeHi")).toBe("203060");
  });
});

describe("charts and commands", () => {
  it("plot, bars", () => {
    const rows = plot([{ values: [1, 2, 3, 4, 5], char: "─" }], 20, 5, { lower: [0, 0, 0, 0, 0], upper: [6, 6, 6, 6, 6], char: "░" }, [2]);
    expect(rows.join("")).toContain("●");
    expect(bars([0, 5, 10], 3)).toBe(" ▄█");
    expect(barChart([0, 10], 2, 2)).toEqual([" █", " █"]);
    expect(priceRows([rec(0), rec(1, { verdict: "ok" })], 30, 6).join("")).toContain("●");
    expect(raceSeries([rec(0), rec(10)])).toEqual({ malta: [0, 1], hold: [0, 0] });
  });

  it("moves parse; help covers commands; feed line", () => {
    expect(parseMove(["exit"])).toMatchObject({ kind: Kind.Exit });
    expect(parseMove(["shift", "100", "300"])).toMatchObject({ kind: Kind.Shift, tickLower: 100, tickUpper: 300 });
    const cmds = HELP.map(([c]) => c.split(" ")[0]);
    for (const c of ["/start", "/init", "/deposit", "/withdraw", "/move", "/replay", "/confidence", "/brain", "/run"]) expect(cmds).toContain(c);
    expect(feedLine(rec(0))).toContain("conf 0.91");
  });
});
