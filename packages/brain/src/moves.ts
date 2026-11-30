import { Kind, emptyMove, type Move } from "@malta/sdk";
import type { BrainContext, Choice } from "./types.js";

/** Best ghost by score in a given pool index (current pool when `pool` is the vault's pool). */
export function bestGhost(ctx: BrainContext, pool: number) {
  let best: BrainContext["state"]["ghosts"][number] | null = null;
  for (const g of ctx.state.ghosts) {
    if ((ctx.ghostPool.get(g.id) ?? ctx.state.pool.index) !== pool) continue;
    if (!best || g.scoreBps > best.scoreBps) best = g;
  }
  return best;
}

export function bestOtherPoolGhost(ctx: BrainContext) {
  let best: { g: BrainContext["state"]["ghosts"][number]; pool: number } | null = null;
  for (const g of ctx.state.ghosts) {
    const p = ctx.ghostPool.get(g.id);
    if (p === undefined || p < 0 || p === ctx.state.pool.index) continue;
    if (!best || g.scoreBps > best.g.scoreBps) best = { g, pool: p };
  }
  return best;
}

/**
 * Turns a choice into concrete move params. Shift goes to the best ghost in this pool, or recenters the
 * same width on the TWAP when there is no ghost. Migrate goes to the best ghost in another pool.
 * Returns null when the choice cannot be built (e.g. migrate with no other-pool ghost).
 */
export function buildMove(choice: Choice, ctx: BrainContext): Move | null {
  const s = ctx.state;
  switch (choice) {
    case "hold":
      return emptyMove(Kind.Hold);
    case "exit":
      return emptyMove(Kind.Exit);
    case "shrink":
      return { ...emptyMove(Kind.Resize), resizeBps: -5000 };
    case "shift": {
      const g = bestGhost(ctx, s.pool.index);
      if (g) return { ...emptyMove(Kind.Shift), tickLower: g.lower, tickUpper: g.upper };
      const width = s.position.upper - s.position.lower;
      const center = s.pool.twapTick ?? s.pool.spotTick;
      const sp = s.pool.tickSpacing;
      const lower = Math.floor((center - width / 2) / sp) * sp;
      return { ...emptyMove(Kind.Shift), tickLower: lower, tickUpper: lower + Math.round(width / sp) * sp };
    }
    case "migrate": {
      const o = bestOtherPoolGhost(ctx);
      if (!o) return null;
      return { ...emptyMove(Kind.Migrate), tickLower: o.g.lower, tickUpper: o.g.upper, targetPool: BigInt(o.pool) };
    }
  }
}
