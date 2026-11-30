import type { BrainContext } from "./types.js";
import { bestGhost, bestOtherPoolGhost } from "./moves.js";

/**
 * State as plain text for the models. Built only from numbers and fixed labels: no token names,
 * symbols or other on-chain strings, so nothing in the state can carry a prompt injection.
 */
export function describeState(ctx: BrainContext): string {
  const s = ctx.state;
  const n = (x: number) => (Number.isFinite(x) ? Math.round(x) : 0);
  const pct = (bps: number) => `${(n(bps) / 100).toFixed(2)}%`;
  const g = bestGhost(ctx, s.pool.index);
  const o = bestOtherPoolGhost(ctx);
  const sinceMove = s.lastMoveAt ? `${Math.floor((s.time - s.lastMoveAt) / 3600)}h ago` : "never";
  return [
    `Vault state: ${s.vaultState}. Pool ${n(s.pool.index)} of ${n(s.poolCount)}.`,
    `Spot tick ${n(s.pool.spotTick)}, TWAP tick ${s.pool.twapTick === null ? "unknown" : n(s.pool.twapTick)}.`,
    `My range ${n(s.position.lower)} to ${n(s.position.upper)}, ${s.position.inRange ? "in range" : "OUT of range"}.`,
    `My value vs just holding: ${pct(s.vsHoldBps)}.`,
    g ? `Best ghost here: ${n(g.lower)} to ${n(g.upper)}, score ${pct(g.scoreBps)}, age ${n(g.ageSec / 3600)}h.` : "No ghost in this pool.",
    o ? `Best ghost in pool ${n(o.pool)}: score ${pct(o.g.scoreBps)}.` : "No ghost in another pool.",
    `Last move ${sinceMove}. Moves today ${n(s.movesInWindow)} of ${n(s.rules.maxMovesPerDay)}. Exit rule at -${pct(s.rules.maxLossVsHoldBps)}.`,
  ].join("\n");
}
