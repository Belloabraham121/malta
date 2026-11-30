import { appendFileSync, mkdirSync, readFileSync, existsSync } from "node:fs";
import { dirname } from "node:path";

/** One line of decisions.jsonl. Read by the CLI feed, Malta Watch and `explain`. */
export interface DecisionRecord {
  /** Unique per decision (wall-clock ms + counter), so identical decisions are never merged. */
  id?: string;
  t: number; // unix seconds (chain time)
  block: string;
  brain: "rules" | "fast" | "llm" | "manual";
  choice: string;
  confidence: number;
  reason: string;
  /** hold: nothing sent. ok: sent and mined. refused: vault rules said no. failed: simulation or tx failed. */
  verdict: "hold" | "ok" | "refused" | "failed" | "paused";
  code?: string; // RuleBox reason or error
  tx?: string;
  ms: number;
  trail: { brain: string; note: string; ms: number }[];
  tick: number;
  twap: number | null;
  lower: number;
  upper: number;
  vsHoldBps: number;
  nav: string;
  hold: string;
}

export class DecisionLog {
  constructor(readonly path: string) {
    mkdirSync(dirname(path), { recursive: true });
  }

  append(r: DecisionRecord) {
    appendFileSync(this.path, JSON.stringify(r) + "\n");
  }

  tail(n = 200): DecisionRecord[] {
    if (!existsSync(this.path)) return [];
    const lines = readFileSync(this.path, "utf8").trim().split("\n").filter(Boolean);
    return lines.slice(-n).map((l) => JSON.parse(l) as DecisionRecord);
  }

  raw(n = 50): string {
    return this.tail(n)
      .map((r) => JSON.stringify(r))
      .join("\n");
  }
}
