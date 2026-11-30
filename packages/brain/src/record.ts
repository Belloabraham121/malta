import { appendFileSync, existsSync, readFileSync } from "node:fs";
import { createHash } from "node:crypto";
import type { BrainState } from "@malta/sdk";
import type { BrainAnswer } from "./types.js";

/** Stable hash of a brain state (bigints as strings), used as the replay key. */
export function stateHash(s: BrainState): string {
  return createHash("sha256")
    .update(JSON.stringify(s, (_k, v) => (typeof v === "bigint" ? v.toString() : v)))
    .digest("hex")
    .slice(0, 16);
}

/**
 * Records model answers keyed by (block, stateHash, brain) and plays them back, so a demo replay with
 * LLM brains gives the same result every time (docs/design/brains.md "Determinism for the demo").
 */
export class AnswerTape {
  private readonly map = new Map<string, BrainAnswer>();
  constructor(
    private readonly path: string | null,
    readonly mode: "live" | "record" | "replay",
  ) {
    if (path && existsSync(path) && mode === "replay") {
      for (const line of readFileSync(path, "utf8").split("\n")) {
        if (!line.trim()) continue;
        const r = JSON.parse(line, (_k, v) => (typeof v === "string" && /^\d+n$/.test(v) ? BigInt(v.slice(0, -1)) : v));
        this.map.set(r.key, r.answer);
      }
    }
  }

  key(block: bigint, hash: string, brain: string) {
    return `${block}:${hash}:${brain}`;
  }

  get(key: string): BrainAnswer | undefined {
    return this.mode === "replay" ? this.map.get(key) : undefined;
  }

  put(key: string, answer: BrainAnswer) {
    if (this.mode !== "record" || !this.path) return;
    appendFileSync(this.path, JSON.stringify({ key, answer }, (_k, v) => (typeof v === "bigint" ? `${v}n` : v)) + "\n");
  }

  size() {
    return this.map.size;
  }
}
