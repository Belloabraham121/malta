import { bestGhost, bestOtherPoolGhost, buildMove } from "./moves.js";
import type { Strategy } from "./strategy.js";
import type { BrainAnswer, BrainContext, Choice, Memory } from "./types.js";

/**
 * Updates the rules engine memory for this block. Must be called once per block before `rulesBrain`.
 * Pure: returns a new memory object.
 */
export function updateMemory(m: Memory, ctx: BrainContext, st: Strategy): Memory {
  const s = ctx.state;
  const now = s.time;
  const next: Memory = { ...m, daily: [...m.daily] };

  next.outOfRangeSince = s.position.liquidity > 0n && !s.position.inRange ? (m.outOfRangeSince ?? now) : null;

  const g = bestGhost(ctx, s.pool.index);
  const beats = (score: number, by: number) => score - s.vsHoldBps >= by * 100;
  next.ghostBeatsSince = g && beats(g.scoreBps, st.rules.shift_if_ghost_beats_me.by) ? (m.ghostBeatsSince ?? now) : null;
  const o = bestOtherPoolGhost(ctx);
  next.otherPoolBeatsSince =
    o && beats(o.g.scoreBps, st.rules.migrate_if_pool_beats_me.by) ? (m.otherPoolBeatsSince ?? now) : null;

  const day = Math.floor(now / 86400);
  const last = next.daily.at(-1);
  if (!last || last[0] !== day) next.daily.push([day, s.vsHoldBps]);
  else last[1] = s.vsHoldBps;
  if (next.daily.length > 30) next.daily.splice(0, next.daily.length - 30);
  return next;
}

/** First match wins (docs/design/brains.md "Rules engine"). No match: proposal null. */
export function rulesBrain(ctx: BrainContext, mem: Memory, st: Strategy): BrainAnswer {
  const t0 = Date.now();
  const s = ctx.state;
  const now = s.time;
  const r = st.rules;
  const done = (choice: Choice, reason: string): BrainAnswer => {
    const move = buildMove(choice, ctx);
    if (!move) return { brain: "rules", proposal: null, note: `${choice} matched but no target: ${reason}`, ms: Date.now() - t0 };
    return { brain: "rules", proposal: { brain: "rules", choice, move, confidence: 1, reason }, note: reason, ms: Date.now() - t0 };
  };

  if (s.holdValue > 0n && s.vsHoldBps <= -r.exit_if_loss_vs_hold * 100 && s.position.liquidity > 0n) {
    return done("exit", `loss vs hold ${s.vsHoldBps / 100}% <= -${r.exit_if_loss_vs_hold}%`);
  }
  if (mem.outOfRangeSince !== null && now - mem.outOfRangeSince >= r.shift_if_out_of_range) {
    return done("shift", `out of range for ${now - mem.outOfRangeSince}s`);
  }
  if (mem.ghostBeatsSince !== null && now - mem.ghostBeatsSince >= r.shift_if_ghost_beats_me.for) {
    return done("shift", `best ghost beats me by >= ${r.shift_if_ghost_beats_me.by}% for ${now - mem.ghostBeatsSince}s`);
  }
  if (mem.otherPoolBeatsSince !== null && now - mem.otherPoolBeatsSince >= r.migrate_if_pool_beats_me.for) {
    return done("migrate", `other pool ghost beats me by >= ${r.migrate_if_pool_beats_me.by}%`);
  }
  const n = r.shrink_if_falling_days;
  const d = mem.daily;
  if (d.length >= n + 1 && s.position.liquidity > 0n) {
    const tail = d.slice(-(n + 1));
    if (tail.every((x, i) => i === 0 || x[1] < tail[i - 1]![1])) return done("shrink", `score fell ${n} days in a row`);
  }
  return { brain: "rules", proposal: null, note: "no rule matched", ms: Date.now() - t0 };
}
