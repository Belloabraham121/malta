/**
 * The settings panel. Two screens:
 *  - setup: before anything runs. Pick settings, then Start (fork + vault + deposit in one go).
 *  - vault: inside your vault. Change the agent, your range, where it looks, replays, money.
 * Pure state machine: every action becomes a normal slash command (same checks and y/n).
 *
 * Keys (when the prompt is empty): ↑/↓ pick · ←/→ change · Enter edit a number or press a button ·
 * digits/minus while editing · Esc cancel.
 */

export type FieldKind = "choice" | "number" | "action";

export interface Field {
  key: string;
  label: string;
  kind: FieldKind;
  value: string;
  options?: string[];
  step?: number;
  section: string;
  /** One-line help shown under the panel when selected. */
  help: string;
}

export interface ControlsState {
  screen: "setup" | "vault";
  fields: Field[];
  index: number;
  editing: boolean;
  buffer: string;
  /** Fields the user changed by hand: live data never overwrites them. */
  touched: string[];
}

const f = (section: string, key: string, label: string, kind: FieldKind, value: string, help: string, extra: Partial<Field> = {}): Field => ({
  section,
  key,
  label,
  kind,
  value,
  help,
  ...extra,
});

export function setupControls(): ControlsState {
  return {
    screen: "setup",
    index: 0,
    editing: false,
    buffer: "",
    touched: [],
    fields: [
      f("Vault", "preset", "Rules", "choice", "balanced", "safe: few moves, wide range · balanced · aggressive: many moves", {
        options: ["safe", "balanced", "aggressive"],
      }),
      f("Vault", "widthPct", "Range ± %", "number", "10", "your price range: this many % below and above today's price", { step: 1 }),
      f("Money", "usdc", "Deposit USDC", "number", "20000", "how much USDC to put in (test money on the fork)", { step: 1000 }),
      f("Money", "weth", "Deposit WETH", "number", "10", "how much WETH to put in (test money on the fork)", { step: 1 }),
      f("Agent", "brain", "Brain", "choice", "fast", "rules: only fixed rules · fast: quick AI · llm: slow AI that explains", {
        options: ["rules", "fast", "llm"],
      }),
      f("Agent", "minConf", "Min confidence", "number", "0.80", "fast AI acts only when this sure; less sure goes to the slow AI", { step: 0.05 }),
      f("Go", "autoplay", "After Start", "choice", "play swaps", "play swaps: real mainnet trades start right away so you see it run · wait: do nothing yet", {
        options: ["play swaps", "wait"],
      }),
      f("Go", "start", "Start", "action", "Start", "starts the mainnet fork, opens your vault and deposits (about 30 s)"),
    ],
  };
}

export function vaultControls(): ControlsState {
  return {
    screen: "vault",
    index: 0,
    editing: false,
    buffer: "",
    touched: [],
    fields: [
      f("Agent", "brain", "Brain", "choice", "fast", "who decides: rules · fast AI · slow AI", { options: ["rules", "fast", "llm"] }),
      f("Agent", "minConf", "Min confidence", "number", "0.80", "fast AI acts only when this sure", { step: 0.05 }),
      f("Agent", "agent", "Auto-pilot", "action", "Start", "on: the agent decides every block · off: nothing is sent"),
      f("My range", "rangeLo", "Lower tick", "number", "0", "bottom of your range (1 tick = 0.01% price, steps of 60)", { step: 60 }),
      f("My range", "rangeHi", "Upper tick", "number", "0", "top of your range", { step: 60 }),
      f("My range", "applyRange", "Move my money here", "action", "Apply", "moves your liquidity to this range (asks y/n)"),
      f("My range", "exit", "Exit to USDC", "action", "Exit", "takes everything out of the range into USDC (asks y/n)"),
      f("Agent looks at", "watchLo", "Lower tick", "number", "0", "a pretend range the agent scores, no money in it", { step: 100 }),
      f("Agent looks at", "watchHi", "Upper tick", "number", "0", "top of the pretend range"),
      f("Agent looks at", "addWatch", "Watch this range", "action", "Add", "agent compares your range with this one"),
      f("Replay", "replayN", "Real swaps", "number", "175", "how many real mainnet ETH/USDC trades to play back", { step: 25 }),
      f("Replay", "replayMode", "Copy", "choice", "price", "price: copy real price moves · amount: copy real trade sizes", { options: ["price", "amount"] }),
      f("Replay", "replaySpeed", "Slow down (ms)", "number", "0", "wait per block so you can watch; 0 = fastest", { step: 100 }),
      f("Replay", "replay", "Play real swaps", "action", "Start", "plays the trades; the agent decides on each block"),
      f("Money", "usdc", "Add USDC", "number", "5000", "", { step: 1000 }),
      f("Money", "weth", "Add WETH", "number", "2", "", { step: 1 }),
      f("Money", "deposit", "Deposit", "action", "Deposit", "puts this much more into your vault"),
      f("Money", "withdraw", "Withdraw all", "action", "Withdraw", "takes all your money out (asks y/n)"),
    ],
  };
}

/** Kept for older callers and tests. */
export const initialControls = setupControls;

export function get(s: ControlsState, key: string): string {
  return s.fields.find((x) => x.key === key)?.value ?? "";
}

function set(s: ControlsState, key: string, value: string, touch = true): ControlsState {
  return {
    ...s,
    fields: s.fields.map((x) => (x.key === key ? { ...x, value } : x)),
    touched: touch && !s.touched.includes(key) ? [...s.touched, key] : s.touched,
  };
}

/** Live values for fields the user has not touched. */
export function sync(s: ControlsState, live: Partial<Record<string, string>>): ControlsState {
  let n = s;
  for (const [k, v] of Object.entries(live)) {
    if (v !== undefined && n.fields.some((x) => x.key === k) && !s.touched.includes(k) && get(n, k) !== v) n = set(n, k, v, false);
  }
  return n;
}

export type Key = { up?: boolean; down?: boolean; left?: boolean; right?: boolean; enter?: boolean; esc?: boolean; backspace?: boolean; ch?: string };

export interface ControlResult {
  state: ControlsState;
  command?: string;
}

export interface Ctx {
  agentRunning: boolean;
  agentPaused: boolean;
}

export function press(s: ControlsState, k: Key, ctx: Ctx = { agentRunning: false, agentPaused: false }): ControlResult {
  const fld = s.fields[s.index]!;
  if (s.editing) {
    if (k.esc) return { state: { ...s, editing: false, buffer: "" } };
    if (k.backspace) return { state: { ...s, buffer: s.buffer.slice(0, -1) } };
    if (k.enter) {
      const v = Number(s.buffer);
      if (s.buffer === "" || !Number.isFinite(v)) return { state: { ...s, editing: false, buffer: "" } };
      const st = { ...set(s, fld.key, normalize(fld, v)), editing: false, buffer: "" };
      if (fld.key === "minConf" && s.screen === "vault") return { state: st, command: `/confidence ${get(st, "minConf")}` };
      return { state: st };
    }
    if (k.ch && /^[0-9.\-]$/.test(k.ch)) return { state: { ...s, buffer: s.buffer + k.ch } };
    return { state: s };
  }
  if (k.up) return { state: { ...s, index: (s.index - 1 + s.fields.length) % s.fields.length } };
  if (k.down) return { state: { ...s, index: (s.index + 1) % s.fields.length } };
  if (k.left || k.right) {
    const dir = k.right ? 1 : -1;
    if (fld.kind === "choice") {
      const o = fld.options!;
      const next = o[(o.indexOf(fld.value) + dir + o.length) % o.length]!;
      const st = set(s, fld.key, next);
      return { state: st, command: fld.key === "brain" && s.screen === "vault" ? `/brain ${next}` : undefined };
    }
    if (fld.kind === "number") {
      const st = set(s, fld.key, normalize(fld, Number(fld.value) + dir * (fld.step ?? 1)));
      return { state: st, command: fld.key === "minConf" && s.screen === "vault" ? `/confidence ${get(st, "minConf")}` : undefined };
    }
    return { state: s };
  }
  if (k.enter) {
    if (fld.kind === "number") return { state: { ...s, editing: true, buffer: "" } };
    if (fld.kind === "choice") return { state: s };
    return { state: s, command: actionCommand(s, fld.key, ctx) };
  }
  return { state: s };
}

function actionCommand(s: ControlsState, key: string, ctx: Ctx): string | undefined {
  const g = (k: string) => get(s, k);
  switch (key) {
    case "start":
      return `/start ${g("preset")} ${g("widthPct")} ${g("usdc")} ${g("weth")} ${g("brain")} ${g("minConf")}${g("autoplay") === "play swaps" ? " play" : ""}`;
    case "agent":
      return !ctx.agentRunning ? "/run" : ctx.agentPaused ? "/resume" : "/pause";
    case "applyRange":
      return `/move shift ${g("rangeLo")} ${g("rangeHi")}`;
    case "exit":
      return "/move exit";
    case "addWatch":
      return `/ghost add ${g("watchLo")} ${g("watchHi")}`;
    case "replay":
      return `/replay ${g("replayN")} ${g("replayMode")} ${g("replaySpeed")}`;
    case "deposit":
      return `/deposit ${g("usdc")} ${g("weth")}`;
    case "withdraw":
      return "/withdraw all";
  }
  return undefined;
}

export function actionLabel(fld: Field, ctx: Ctx): string {
  if (fld.key === "agent") return !ctx.agentRunning ? "Start" : ctx.agentPaused ? "Resume" : "Pause";
  return fld.value;
}

function normalize(fld: Field, v: number): string {
  if (fld.key === "minConf") return Math.min(1, Math.max(0, v)).toFixed(2);
  if (fld.key === "replayN") return String(Math.max(1, Math.min(175, Math.round(v))));
  if (fld.key === "replaySpeed") return String(Math.max(0, Math.round(v)));
  if (fld.key === "widthPct") return String(Math.max(1, Math.min(50, Math.round(v))));
  if (fld.key === "usdc" || fld.key === "weth") return String(Math.max(0, v));
  return String(Math.round(v));
}

// ---------------- slash command menu ----------------

export interface MenuItem {
  cmd: string;
  usage: string;
  help: string;
}

/** Commands that match what is typed so far ("/" alone lists them all). */
export function menuItems(input: string, help: [string, string][]): MenuItem[] {
  if (!input.startsWith("/") || input.includes(" ")) return [];
  const q = input.toLowerCase();
  const seen = new Set<string>();
  const out: MenuItem[] = [];
  for (const [usage, h] of help) {
    for (const part of usage.split(" | ")) {
      const cmd = part.split(" ")[0]!;
      const key = `${cmd}|${part}`;
      if (seen.has(key) || !cmd.startsWith(q)) continue;
      seen.add(key);
      out.push({ cmd, usage: part, help: h });
    }
  }
  return out;
}

/** What Enter or Tab does with the selected menu item: fill the prompt, or run it now. */
export function completeMenu(item: MenuItem): { input: string; run: boolean } {
  // The fixed words are everything before the first <required> or [optional] part.
  const fixed = item.usage.split(/\s+(?=[<[])/)[0]!.trim();
  const needsArgs = /<[^>]+>/.test(item.usage);
  return needsArgs ? { input: `${fixed} `, run: false } : { input: fixed, run: true };
}
