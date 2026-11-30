import React from "react";
import { scale, series, type Rec, type WatchState } from "./model.js";

const COLOR: Record<string, string> = { rules: "var(--rules)", fast: "var(--fast)", llm: "var(--llm)", manual: "var(--text)" };
const VERDICT: Record<string, string> = { ok: "var(--ok)", refused: "var(--bad)", failed: "var(--bad)", hold: "var(--hold)", paused: "var(--hold)" };

export function Header({ s }: { s: WatchState }) {
  const last = s.records.at(-1);
  return (
    <header>
      <b>Malta Watch</b>
      <span className="dim">{s.connected ? "● live" : "○ offline"}</span>
      <span>vault {s.vault ? `${s.vault.slice(0, 10)}…` : "none"}</span>
      <span>
        brain {s.brain}
        {s.paused ? " (paused)" : ""}
      </span>
      {last ? <span>block {last.block}</span> : null}
    </header>
  );
}

export function Feed({ records }: { records: Rec[] }) {
  return (
    <div className="panel">
      <h2>Decision feed</h2>
      <div className="feed">
        {records.length === 0 ? <div className="dim">waiting for the agent…</div> : null}
        {[...records]
          .reverse()
          .slice(0, 200)
          .map((r, i) => (
            <div key={i} className="row">
              <span className="dim">{new Date(r.t * 1000).toISOString().slice(11, 19)} </span>
              <span style={{ color: COLOR[r.brain] }}>{r.brain.toUpperCase().padEnd(6)} </span>
              <span>{r.choice} </span>
              {r.brain === "fast" || r.brain === "llm" ? <span className="dim">conf {r.confidence.toFixed(2)} </span> : null}
              <span style={{ color: VERDICT[r.verdict] }}>
                {r.verdict === "refused" ? `HOOK refused: ${r.code}` : r.verdict === "ok" ? "moved" : r.verdict}
              </span>
              {r.reason && r.brain !== "rules" ? <span className="dim"> "{r.reason}"</span> : null}
            </div>
          ))}
      </div>
    </div>
  );
}

/** Price (spot and TWAP) with the vault range as a band and move markers. */
export function PriceChart({ records, width = 640, height = 220 }: { records: Rec[]; width?: number; height?: number }) {
  const { points, moves } = series(records);
  if (points.length < 2) return <div className="panel"><h2>Price</h2><div className="dim">not enough data yet</div></div>;
  const ys = points.flatMap((p) => [p.tick, p.lower, p.upper, ...(p.twap === null ? [] : [p.twap])]);
  const y = scale(ys, height);
  const t0 = points[0]!.t;
  const t1 = points.at(-1)!.t;
  const x = (t: number) => ((t - t0) / (t1 - t0 || 1)) * width;
  const line = (f: (p: (typeof points)[number]) => number | null) =>
    points
      .filter((p) => f(p) !== null)
      .map((p, i) => `${i ? "L" : "M"}${x(p.t).toFixed(1)},${y(f(p)!).toFixed(1)}`)
      .join(" ");
  const band =
    points.map((p, i) => `${i ? "L" : "M"}${x(p.t).toFixed(1)},${y(p.upper).toFixed(1)}`).join(" ") +
    " " +
    [...points].reverse().map((p) => `L${x(p.t).toFixed(1)},${y(p.lower).toFixed(1)}`).join(" ") +
    " Z";
  return (
    <div className="panel">
      <h2>Price · range · moves</h2>
      <svg width={width} height={height} role="img" aria-label="price chart">
        <path d={band} fill="var(--fast)" opacity={0.12} />
        <path d={line((p) => p.twap)} stroke="var(--dim)" fill="none" strokeDasharray="4 3" />
        <path d={line((p) => p.tick)} stroke="var(--text)" fill="none" />
        {moves.map((m, i) => (
          <circle key={i} cx={x(m.t)} cy={y(m.tick)} r={4} fill="var(--ok)">
            <title>{m.choice}</title>
          </circle>
        ))}
      </svg>
      <div className="dim">white: spot tick · dashed: TWAP · band: vault range · green dots: moves</div>
    </div>
  );
}

/** Malta NAV vs just holding, % change since the first sample. */
export function RaceChart({ records, width = 640, height = 160 }: { records: Rec[]; width?: number; height?: number }) {
  const { race } = series(records);
  const last = race.at(-1);
  if (race.length < 2) return <div className="panel"><h2>Race</h2><div className="dim">not enough data yet</div></div>;
  const y = scale(race.flatMap((r) => [r.malta, r.hold]), height);
  const t0 = race[0]!.t;
  const t1 = race.at(-1)!.t;
  const x = (t: number) => ((t - t0) / (t1 - t0 || 1)) * width;
  const path = (k: "malta" | "hold") => race.map((r, i) => `${i ? "L" : "M"}${x(r.t).toFixed(1)},${y(r[k]).toFixed(1)}`).join(" ");
  return (
    <div className="panel">
      <h2>Race</h2>
      <svg width={width} height={height} role="img" aria-label="race chart">
        <path d={path("hold")} stroke="var(--dim)" fill="none" />
        <path d={path("malta")} stroke="var(--ok)" fill="none" strokeWidth={2} />
      </svg>
      <div>
        <span style={{ color: "var(--ok)" }}>Malta {last!.malta >= 0 ? "+" : ""}{last!.malta.toFixed(4)}%</span>
        {"   "}
        <span className="dim">Hold {last!.hold >= 0 ? "+" : ""}{last!.hold.toFixed(4)}%</span>
      </div>
    </div>
  );
}

/** Fee per bucket from the hook (read straight from RPC). */
export function Heatmap({ buckets, from }: { buckets: { fee0: bigint; fee1: bigint }[]; from: number }) {
  const vals = buckets.map((b) => Number(b.fee0) + Number(b.fee1) / 1e12);
  const max = Math.max(1, ...vals);
  return (
    <div className="panel">
      <h2>Fee heatmap (hook)</h2>
      {buckets.length === 0 ? <div className="dim">no chain data</div> : null}
      <div style={{ display: "flex", alignItems: "flex-end", height: 80, gap: 1 }}>
        {vals.map((v, i) => (
          <div key={i} title={`bucket ${from + i}`} style={{ width: 6, height: `${Math.max(2, (v / max) * 80)}px`, background: "var(--fast)", opacity: 0.3 + 0.7 * (v / max) }} />
        ))}
      </div>
    </div>
  );
}

export function RulesPanel({ rules, records }: { rules: Record<string, number | boolean> | null; records: Rec[] }) {
  const last = records.at(-1);
  const { counts } = series(records);
  return (
    <div className="panel">
      <h2>Rules & now</h2>
      {rules ? (
        <div>
          cooldown {Number(rules.cooldown) / 3600}h · {String(rules.maxMovesPerDay)} moves/day · stop-loss −{Number(rules.maxLossVsHoldBps) / 100}%
        </div>
      ) : (
        <div className="dim">rules: no chain data</div>
      )}
      {last ? (
        <div>
          vs hold <span style={{ color: last.vsHoldBps >= 0 ? "var(--ok)" : "var(--bad)" }}>{(last.vsHoldBps / 100).toFixed(2)}%</span> · range{" "}
          {last.lower}..{last.upper}
        </div>
      ) : null}
      <div className="dim">{Object.entries(counts).map(([k, v]) => `${k} ${v}`).join(" · ")}</div>
    </div>
  );
}
