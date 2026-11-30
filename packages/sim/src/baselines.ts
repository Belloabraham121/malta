import type { Malta } from "@malta/sdk";
import type { Address } from "viem";

/** One row of the race chart: Malta vs Hold vs Fixed range (docs/design/simulation.md "Baselines"). */
export interface RaceRow {
  block: bigint;
  /** Values in token1 (WETH) units at the hook TWAP; null until the TWAP has history. */
  malta: bigint | null;
  hold: bigint | null;
  fixed: bigint | null;
}

/**
 * Tracks three things that started equal: the managed vault, "just hold" (the managed vault's own
 * hold baseline), and a second vault on the same first range that never moves.
 */
export class Race {
  readonly rows: RaceRow[] = [];
  constructor(
    private readonly malta: Malta,
    private readonly managed: Address,
    private readonly fixed: Address,
  ) {}

  async sample(): Promise<RaceRow> {
    const [a, b, block] = await Promise.all([
      this.malta.navAndHold(this.managed),
      this.malta.navAndHold(this.fixed),
      this.malta.public.getBlockNumber(),
    ]);
    const row = { block, malta: a?.nav ?? null, hold: a?.hold ?? null, fixed: b?.nav ?? null };
    this.rows.push(row);
    return row;
  }

  /** Percent change of each line from its first sample. */
  summary(): { malta: number; hold: number; fixed: number } {
    const first = this.rows.find((r) => r.malta && r.hold && r.fixed);
    const last = [...this.rows].reverse().find((r) => r.malta && r.hold && r.fixed);
    if (!first || !last) return { malta: 0, hold: 0, fixed: 0 };
    const pct = (a: bigint, b: bigint) => Number(((a - b) * 1_000_000n) / b) / 10_000;
    return {
      malta: pct(last.malta!, first.malta!),
      hold: pct(last.hold!, first.hold!),
      fixed: pct(last.fixed!, first.fixed!),
    };
  }
}
