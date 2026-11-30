/**
 * The Controls panel: what the user sets with the keyboard. Pure state machine: every action becomes
 * a normal slash command, so controls go through the same checks (vault preview, y/n confirm).
 *
 * Keys: ↑/↓ pick a field · ←/→ change a choice or nudge a number · Enter edit a number or run an action ·
 * digits/minus while editing · Esc cancel edit.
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
}

export interface ControlsState {
  fields: Field[];
  index: number;
  editing: boolean;
  buffer: string;
  /** Fields the user changed by hand: live data never overwrites them. */
  touched: string[];
}

export function initialControls(): ControlsState {
  const f = (section: string, key: string, label: string, kind: FieldKind, value: string, extra: Partial<Field> = {}): Field => ({
    section,
    key,
    label,
    kind,
    value,
    ...extra,
  });
  return {
    index: 0,
    editing: false,
    buffer: "",
    touched: [],
    fields: [
      f("Agent", "brain", "Brain", "choice", "fast", { options: ["rules", "fast", "llm"] }),
      f("Agent", "minConf", "Min confidence", "number", "0.80", { step: 0.05 }),
      f("Agent", "agent", "Agent", "action", "Start"),
      f("Range", "rangeLo", "Range lower", "number", "0", { step: 60 }),
      f("Range", "rangeHi", "Range upper", "number", "0", { step: 60 }),
      f("Range", "applyRange", "Move to this range", "action", "Apply"),
      f("Range", "exit", "Exit to safe token", "action", "Exit"),
      f("Watch", "watchLo", "Watch lower", "number", "0", { step: 100 }),
      f("Watch", "watchHi", "Watch upper", "number", "0", { step: 100 }),
      f("Watch", "addWatch", "Watch this range", "action", "Add"),
      f("Replay", "replayN", "Real swaps", "number", "175", { step: 25 }),
      f("Replay", "replayMode", "Mode", "choice", "price", { options: ["price", "amount"] }),
      f("Replay", "replaySpeed", "Pause per block (ms)", "number", "0", { step: 50 }),
      f("Replay", "replay", "Pull the replay", "action", "Start"),
      f("Vault", "preset", "Rules preset", "choice", "balanced", { options: ["safe", "balanced", "aggressive"] }),
      f("Vault", "usdc", "Deposit USDC", "number", "20000", { step: 1000 }),
      f("Vault", "weth", "Deposit WETH", "number", "10", { step: 1 }),
      f("Vault", "newVault", "Open a vault", "action", "Open"),
      f("Vault", "deposit", "Deposit", "action", "Deposit"),
    ],
  };
}

export function get(s: ControlsState, key: string): string {
  return s.fields.find((f) => f.key === key)?.value ?? "";
}

function set(s: ControlsState, key: string, value: string, touch = true): ControlsState {
  return {
    ...s,
    fields: s.fields.map((f) => (f.key === key ? { ...f, value } : f)),
    touched: touch && !s.touched.includes(key) ? [...s.touched, key] : s.touched,
  };
}

/** Live values (current range, a watch range around the price) for fields the user has not touched. */
export function sync(s: ControlsState, live: Partial<Record<string, string>>): ControlsState {
  let n = s;
  for (const [k, v] of Object.entries(live)) if (v !== undefined && !s.touched.includes(k) && get(s, k) !== v) n = set(n, k, v, false);
  return n;
}

export type Key = { up?: boolean; down?: boolean; left?: boolean; right?: boolean; enter?: boolean; esc?: boolean; backspace?: boolean; ch?: string };

export interface ControlResult {
  state: ControlsState;
  /** Slash command to run, if this key triggered one. */
  command?: string;
}

/** Applies one key press. */
export function press(s: ControlsState, k: Key, ctx: { agentRunning: boolean; agentPaused: boolean } = { agentRunning: false, agentPaused: false }): ControlResult {
  const f = s.fields[s.index]!;
  if (s.editing) {
    if (k.esc) return { state: { ...s, editing: false, buffer: "" } };
    if (k.backspace) return { state: { ...s, buffer: s.buffer.slice(0, -1) } };
    if (k.enter) {
      const v = Number(s.buffer);
      if (s.buffer === "" || !Number.isFinite(v)) return { state: { ...s, editing: false, buffer: "" } };
      return { state: { ...set(s, f.key, normalize(f, v)), editing: false, buffer: "" } };
    }
    if (k.ch && /^[0-9.\-]$/.test(k.ch)) return { state: { ...s, buffer: s.buffer + k.ch } };
    return { state: s };
  }
  if (k.up) return { state: { ...s, index: (s.index - 1 + s.fields.length) % s.fields.length } };
  if (k.down) return { state: { ...s, index: (s.index + 1) % s.fields.length } };
  if (k.left || k.right) {
    const dir = k.right ? 1 : -1;
    if (f.kind === "choice") {
      const o = f.options!;
      const next = o[(o.indexOf(f.value) + dir + o.length) % o.length]!;
      const st = set(s, f.key, next);
      if (f.key === "brain") return { state: st, command: `/brain ${next}` };
      return { state: st };
    }
    if (f.kind === "number") {
      const st = set(s, f.key, normalize(f, Number(f.value) + dir * (f.step ?? 1)));
      if (f.key === "minConf") return { state: st, command: `/confidence ${get(st, "minConf")}` };
      return { state: st };
    }
    return { state: s };
  }
  if (k.enter) {
    if (f.kind === "number") return { state: { ...s, editing: true, buffer: "" } };
    if (f.kind === "choice") return { state: s };
    return { state: s, command: actionCommand(s, f.key, ctx) };
  }
  return { state: s };
}

function actionCommand(s: ControlsState, key: string, ctx: { agentRunning: boolean; agentPaused: boolean }): string | undefined {
  const g = (k: string) => get(s, k);
  switch (key) {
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
    case "newVault":
      return `/vault new ${g("preset")}`;
    case "deposit":
      return `/deposit ${g("usdc")} ${g("weth")}`;
  }
  return undefined;
}

/** Label for an action button that depends on live state. */
export function actionLabel(f: Field, ctx: { agentRunning: boolean; agentPaused: boolean }): string {
  if (f.key === "agent") return !ctx.agentRunning ? "Start" : ctx.agentPaused ? "Resume" : "Pause";
  return f.value;
}

function normalize(f: Field, v: number): string {
  if (f.key === "minConf") return Math.min(1, Math.max(0, v)).toFixed(2);
  if (f.key === "replayN") return String(Math.max(1, Math.min(175, Math.round(v))));
  if (f.key === "replaySpeed") return String(Math.max(0, Math.round(v)));
  if (f.key === "usdc" || f.key === "weth") return String(Math.max(0, v));
  return String(Math.round(v));
}
