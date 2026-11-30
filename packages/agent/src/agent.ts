import { decide, emptyMemory, type ChatOptions, type Memory, type Proposal, type Strategy, AnswerTape } from "@malta/brain";
import { Kind, KIND_NAMES, Malta, poolId, type BrainState, type Move, type ReasonName } from "@malta/sdk";
import type { Address } from "viem";
import { Feed } from "./feed.js";
import { DecisionLog, type DecisionRecord } from "./log.js";

export interface AgentOptions {
  /** Client with the agent key (propose only). */
  malta: Malta;
  strategy: Strategy;
  log: DecisionLog;
  feed?: Feed;
  chat?: (o: ChatOptions) => Promise<string>;
  tape?: AnswerTape;
}

/**
 * The agent loop (docs/design/brains.md "The decision pipe"): build state -> brains -> vault.preview ->
 * simulate -> send -> log. It never bypasses the vault: a refused move is logged, not retried.
 */
export class Agent {
  readonly vault: Address;
  private memory: Memory = emptyMemory();
  private ghostPool = new Map<bigint, number>();
  private ghosts: bigint[];
  paused = false;
  private static seq = 0;
  private busy = false;
  lastState: BrainState | null = null;

  constructor(private readonly o: AgentOptions) {
    this.vault = o.strategy.vault as Address;
    this.ghosts = o.strategy.ghosts.map((g) => BigInt(g));
  }

  /** Maps each ghost to its pool's index in the vault (or -1 if that pool is not allowed). */
  async init(): Promise<void> {
    const pools = (await this.o.malta.pools(this.vault)).map(poolId);
    for (const g of this.ghosts) {
      const info = await this.o.malta.ghost(g);
      this.ghostPool.set(g, pools.indexOf(info.poolId));
    }
  }

  setBrain(brain: Strategy["brain"]) {
    this.o.strategy.brain = brain;
    this.o.feed?.broadcast({ type: "status", paused: this.paused, brain, block: String(this.lastState?.block ?? 0n) });
  }

  /** One decision for the current block. Safe to call from a replay's onBlock. */
  async tick(): Promise<DecisionRecord | null> {
    if (this.busy) return null; // never overlap two decisions
    this.busy = true;
    const t0 = Date.now();
    try {
      const state = await this.o.malta.brainState(this.vault, this.ghosts);
      this.lastState = state;
      if (this.paused) return this.record(state, null, "paused", t0, []);
      const ctx = { state, memory: this.memory, ghostPool: this.ghostPool };
      const d = await decide(ctx, this.memory, this.o.strategy, { chat: this.o.chat, tape: this.o.tape });
      this.memory = d.memory;
      const trail = d.trail.map((t) => ({ brain: t.brain, note: t.note, ms: t.ms }));
      return await this.act(state, d.proposal, trail, t0);
    } finally {
      this.busy = false;
    }
  }

  /** A move typed by a person in the CLI. Same checks as brain moves. */
  async manual(move: Move, reason: string): Promise<DecisionRecord> {
    const state = await this.o.malta.brainState(this.vault, this.ghosts);
    const choice = KIND_NAMES[move.kind]?.toLowerCase() ?? "hold";
    return this.act(state, { brain: "rules", choice: choice as Proposal["choice"], move, confidence: 1, reason }, [], Date.now(), "manual");
  }

  private async act(
    state: BrainState,
    p: Proposal,
    trail: DecisionRecord["trail"],
    t0: number,
    brain?: DecisionRecord["brain"],
  ): Promise<DecisionRecord> {
    if (p.move.kind === Kind.Hold) return this.record(state, p, "hold", t0, trail, brain);
    let reason: ReasonName;
    try {
      reason = await this.o.malta.preview(this.vault, p.move);
    } catch (e) {
      return this.record(state, p, "failed", t0, trail, brain, short(e));
    }
    if (reason !== "Ok") return this.record(state, p, "refused", t0, trail, brain, reason);
    try {
      const tx = await this.o.malta.propose(this.vault, p.move); // simulates first, then sends
      return this.record(state, p, "ok", t0, trail, brain, undefined, tx);
    } catch (e) {
      return this.record(state, p, "failed", t0, trail, brain, short(e));
    }
  }

  private record(
    s: BrainState,
    p: Proposal | null,
    verdict: DecisionRecord["verdict"],
    t0: number,
    trail: DecisionRecord["trail"],
    brain?: DecisionRecord["brain"],
    code?: string,
    tx?: string,
  ): DecisionRecord {
    const r: DecisionRecord = {
      id: `${Date.now()}-${++Agent.seq}`,
      t: s.time,
      block: s.block.toString(),
      brain: brain ?? p?.brain ?? "rules",
      choice: p?.choice ?? "hold",
      confidence: p?.confidence ?? 0,
      reason: p?.reason ?? (verdict === "paused" ? "agent paused" : ""),
      verdict,
      code,
      tx,
      ms: Date.now() - t0,
      trail,
      tick: s.pool.spotTick,
      twap: s.pool.twapTick,
      lower: s.position.lower,
      upper: s.position.upper,
      vsHoldBps: s.vsHoldBps,
      nav: s.navValue.toString(),
      hold: s.holdValue.toString(),
    };
    this.o.log.append(r);
    this.o.feed?.broadcast({ type: "decision", record: r });
    return r;
  }

  /** Runs on every new block until stop() (live mode; replays call tick() themselves). */
  run(): () => void {
    return this.o.malta.public.watchBlockNumber({
      emitOnBegin: true,
      onBlockNumber: () => {
        void this.tick().catch(() => {});
      },
    });
  }
}

function short(e: unknown) {
  const m = (e as { shortMessage?: string; message?: string }).shortMessage ?? (e as Error).message ?? String(e);
  return m.split("\n")[0]!.slice(0, 200);
}
