import type { ChatOptions } from "./openrouter.js";
import { fastBrain } from "./fast.js";
import { llmBrain } from "./llm.js";
import { buildMove } from "./moves.js";
import { AnswerTape, stateHash } from "./record.js";
import { rulesBrain, updateMemory } from "./rules.js";
import type { Strategy } from "./strategy.js";
import type { BrainAnswer, BrainContext, Memory, Proposal } from "./types.js";

export interface Decision {
  proposal: Proposal;
  /** Every brain that ran, in order, with its note and time. */
  trail: BrainAnswer[];
  memory: Memory;
}

export interface PipeDeps {
  chat?: (o: ChatOptions) => Promise<string>;
  tape?: AnswerTape;
}

/**
 * The decision pipe (docs/design/brains.md): rules first, then the fast brain, then the slow brain
 * only if the fast brain abstains. Always returns a proposal (hold at worst). The vault decides.
 */
export async function decide(ctx: BrainContext, mem: Memory, st: Strategy, deps: PipeDeps = {}): Promise<Decision> {
  const memory = updateMemory(mem, ctx, st);
  const trail: BrainAnswer[] = [];

  const r = rulesBrain(ctx, memory, st);
  trail.push(r);
  if (r.proposal) return { proposal: r.proposal, trail, memory };

  const hold = (reason: string): Proposal => ({ brain: "rules", choice: "hold", move: buildMove("hold", ctx)!, confidence: 1, reason });
  if (st.brain === "rules") return { proposal: hold("no rule matched"), trail, memory };

  const hash = stateHash(ctx.state);
  const taped = async (brain: "fast" | "llm", run: () => Promise<BrainAnswer>) => {
    const key = deps.tape?.key(ctx.state.block, hash, brain);
    const cached = key ? deps.tape?.get(key) : undefined;
    if (cached) return { ...cached, note: `${cached.note} (replayed)` };
    const a = await run();
    if (key) deps.tape?.put(key, a);
    return a;
  };

  if (st.brain === "fast") {
    const f = await taped("fast", () => fastBrain(ctx, { model: st.fast.model, minConfidence: st.fast.min_confidence, chat: deps.chat }));
    trail.push(f);
    if (f.proposal) return { proposal: f.proposal, trail, memory };
    if (st.fallback === "hold") return { proposal: hold("fast brain abstained"), trail, memory };
  }

  const l = await taped("llm", () => llmBrain(ctx, { model: st.llm.model, chat: deps.chat }));
  trail.push(l);
  return { proposal: l.proposal ?? hold("llm gave nothing"), trail, memory };
}
