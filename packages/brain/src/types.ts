import type { BrainState, Move } from "@malta/sdk";

/** The five choices every brain picks from (docs/design/brains.md "Options"). */
export const CHOICES = ["hold", "shift", "shrink", "migrate", "exit"] as const;
export type Choice = (typeof CHOICES)[number];

export type BrainName = "rules" | "fast" | "llm";

export interface Proposal {
  brain: BrainName;
  choice: Choice;
  move: Move;
  /** 0..1. Rules are always 1. */
  confidence: number;
  reason: string;
}

/** One brain's answer. `null` = this brain passes (no rule matched / abstained / failed). */
export interface BrainAnswer {
  brain: BrainName;
  proposal: Proposal | null;
  note: string;
  ms: number;
}

/** Things the rules engine must remember between blocks (it is stateless otherwise). */
export interface Memory {
  outOfRangeSince: number | null;
  ghostBeatsSince: number | null;
  otherPoolBeatsSince: number | null;
  /** Daily vs-hold samples: [dayIndex, bps]. */
  daily: [number, number][];
}

export function emptyMemory(): Memory {
  return { outOfRangeSince: null, ghostBeatsSince: null, otherPoolBeatsSince: null, daily: [] };
}

export interface BrainContext {
  state: BrainState;
  memory: Memory;
  /** Map from ghost id to the index of its pool in the vault's pool list (-1 = not allowed). */
  ghostPool: Map<bigint, number>;
}
