import { rulePreset, type BrainState } from "@malta/sdk";
import { emptyMemory, parseStrategy, type BrainContext, type Strategy } from "../src/index.js";

export function state(over: Partial<BrainState> = {}): BrainState {
  return {
    block: 100n,
    time: 1_000_000,
    vault: "0x0000000000000000000000000000000000000001",
    vaultState: "Active",
    pool: { index: 0, id: "0x01", spotTick: 202400, twapTick: 202398, tickSpacing: 10 },
    position: { lower: 201800, upper: 203000, liquidity: 10n ** 15n, inRange: true },
    navValue: 1000n,
    holdValue: 1000n,
    vsHoldBps: 0,
    ghosts: [],
    rules: rulePreset("balanced", true),
    lastMoveAt: 0,
    movesInWindow: 0,
    poolCount: 2,
    ...over,
  };
}

export function ctx(s: BrainState, ghostPool: [bigint, number][] = []): BrainContext {
  return { state: s, memory: emptyMemory(), ghostPool: new Map(ghostPool) };
}

export function strategy(extra = ""): Strategy {
  return parseStrategy(`vault: "0x0000000000000000000000000000000000000001"\n${extra}`);
}

/** Fake OpenRouter: returns queued replies and records prompts. */
export function fakeChat(replies: (string | Error)[]) {
  const prompts: string[] = [];
  const models: string[] = [];
  const fn = async (o: { model: string; messages: { content: string }[] }) => {
    prompts.push(o.messages.map((m) => m.content).join("\n"));
    models.push(o.model);
    const r = replies.shift() ?? "";
    if (r instanceof Error) throw r;
    return r;
  };
  return { fn, prompts, models };
}
