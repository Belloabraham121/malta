/** Pure view model for Malta Watch. No DOM, no network: unit-tested in vitest. */

export interface Rec {
  id?: string;
  t: number;
  block: string;
  brain: string;
  choice: string;
  confidence: number;
  reason: string;
  verdict: string;
  code?: string;
  tx?: string;
  tick: number;
  twap: number | null;
  lower: number;
  upper: number;
  vsHoldBps: number;
  nav: string;
  hold: string;
}

export interface WatchState {
  connected: boolean;
  vault: string;
  rpcUrl: string | null;
  hook: string | null;
  pools: { currency0: string; currency1: string; fee: number; tickSpacing: number; hooks: string }[];
  brain: string;
  paused: boolean;
  records: Rec[];
}

export const initialState: WatchState = {
  connected: false,
  vault: "",
  rpcUrl: null,
  hook: null,
  pools: [],
  brain: "fast",
  paused: false,
  records: [],
};

export type Msg =
  | { type: "open" }
  | { type: "close" }
  | { type: "hello"; vault: string; history: Rec[]; deployment: { rpcUrl?: string; hook?: string; pools?: WatchState["pools"] } | null }
  | { type: "decision"; record: Rec }
  | { type: "status"; paused: boolean; brain: string; block: string };

const MAX = 2000;

export function reduce(s: WatchState, m: Msg): WatchState {
  switch (m.type) {
    case "open":
      return { ...s, connected: true };
    case "close":
      return { ...s, connected: false };
    case "hello":
      return {
        ...s,
        connected: true,
        vault: m.vault || s.vault,
        rpcUrl: m.deployment?.rpcUrl ?? s.rpcUrl,
        hook: m.deployment?.hook ?? s.hook,
        pools: m.deployment?.pools ?? s.pools,
        records: dedupe([...s.records, ...m.history]).slice(-MAX),
      };
    case "decision":
      return { ...s, records: dedupe([...s.records, m.record]).slice(-MAX) };
    case "status":
      return { ...s, paused: m.paused, brain: m.brain };
  }
}

function dedupe(rs: Rec[]): Rec[] {
  const seen = new Set<string>();
  const out: Rec[] = [];
  for (const r of rs) {
    const k = r.id ?? `${r.block}:${r.t}:${r.brain}:${r.choice}:${r.verdict}:${r.tx ?? ""}`;
    if (seen.has(k)) continue;
    seen.add(k);
    out.push(r);
  }
  return out;
}

export interface Series {
  points: { t: number; tick: number; twap: number | null; lower: number; upper: number }[];
  moves: { t: number; tick: number; choice: string }[];
  race: { t: number; malta: number; hold: number }[];
  counts: Record<string, number>;
}

/** Everything the charts need, from the decision records. */
export function series(rs: Rec[]): Series {
  const points = rs.map((r) => ({ t: r.t, tick: r.tick, twap: r.twap, lower: r.lower, upper: r.upper }));
  const moves = rs.filter((r) => r.verdict === "ok").map((r) => ({ t: r.t, tick: r.tick, choice: r.choice }));
  const withVal = rs.filter((r) => r.hold !== "0" && r.nav !== "0");
  const base = withVal[0];
  const race = base
    ? withVal.map((r) => ({
        t: r.t,
        malta: pct(BigInt(r.nav), BigInt(base.nav)),
        hold: pct(BigInt(r.hold), BigInt(base.hold)),
      }))
    : [];
  const counts: Record<string, number> = {};
  for (const r of rs) counts[`${r.brain}:${r.verdict}`] = (counts[`${r.brain}:${r.verdict}`] ?? 0) + 1;
  return { points, moves, race, counts };
}

function pct(a: bigint, b: bigint) {
  return b === 0n ? 0 : Number(((a - b) * 1_000_000n) / b) / 10_000;
}

/** Maps values into an SVG box. */
export function scale(values: number[], height: number, pad = 0.1) {
  const lo = Math.min(...values);
  const hi = Math.max(...values);
  const span = hi - lo || 1;
  const min = lo - span * pad;
  const max = hi + span * pad;
  return (v: number) => height - ((v - min) / (max - min)) * height;
}

/** Feed URL and RPC from the page query (?feed=ws://127.0.0.1:7457&rpc=…&vault=…). Loopback only. */
export function readParams(search: string) {
  const q = new URLSearchParams(search);
  const feed = q.get("feed") ?? "ws://127.0.0.1:7457";
  if (!/^ws:\/\/(127\.0\.0\.1|localhost|\[::1\]):\d+$/.test(feed)) throw new Error("feed must be a localhost ws:// address");
  return { feed, rpc: q.get("rpc"), vault: q.get("vault") };
}
