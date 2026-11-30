import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { AnswerTape, type ChatOptions } from "@malta/brain";
import { ANVIL_KEYS, Race, replay } from "@malta/sim";
import type { DecisionRecord } from "@malta/agent";
import { run } from "./commands.js";
import { Session } from "./session.js";

export interface DemoOptions {
  home: string;
  /** "record": call the real models and save answers. "replay": play answers back (no network). */
  tapeMode: "live" | "record" | "replay";
  tapePath: string;
  swaps?: number;
  /** Agent decides every N real blocks (free models are rate-limited). */
  every?: number;
  feedPort?: number | null;
  chat?: (o: ChatOptions) => Promise<string>;
  log?: (line: string) => void;
}

export interface DemoResult {
  decisions: DecisionRecord[];
  race: { malta: number; hold: number; fixed: number };
  epoch: string[];
  summaryPath: string;
}

/**
 * The 3-minute demo (docs/design/build-plan.md "Demo script"): fork, vault, deposits, a replay of the
 * real ETH/USDC swap window with the agent deciding, a fixed-range baseline, then an epoch close.
 */
export async function runDemo(o: DemoOptions): Promise<DemoResult> {
  const say = o.log ?? (() => {});
  const s = new Session({ home: o.home, chat: o.chat, feedPort: o.feedPort === undefined ? null : o.feedPort });
  s.tape = new AnswerTape(o.tapePath, o.tapeMode);
  try {
    say((await run(s, "/init fork")).lines[0]!);
    const v = await run(s, "/vault new balanced");
    say(v.lines.at(-2)!);
    const managed = s.vault!;
    await run(s, "/deposit 20000 10");
    // Fixed-range baseline: same rules and range, never moved.
    const lower = (v.data as { lower: number }).lower;
    const upper = (v.data as { upper: number }).upper;
    const fixed = await s.manager!.openVault({
      name: "Fixed",
      symbol: "mFIX",
      pools: s.deployment!.pools,
      rules: await s.manager!.rules(managed),
      tickLower: lower,
      tickUpper: upper,
      perfFeeBps: 0,
    });
    await s.manager!.deposit(fixed, 20_000n * 10n ** 6n, 10n * 10n ** 18n);
    await run(s, "/brain fast");
    const agent = await s.ensureAgent();
    const race = new Race(s.manager!, managed, fixed);
    await race.sample();
    const w = s.world!;
    const every = o.every ?? 5;
    const decisions: DecisionRecord[] = [];
    await replay(w.fx, {
      url: w.fork.url,
      key: ANVIL_KEYS[0],
      swapRouter: w.routers.swap,
      pool: w.d.pools[0]!,
      mode: "price",
      count: o.swaps ?? w.fx.swaps.length,
      onBlock: async (step) => {
        if (step.index % every !== 0) return;
        const r = await agent.tick();
        if (r) {
          decisions.push(r);
          say(`${r.brain.padEnd(5)} ${r.choice.padEnd(7)} ${r.verdict}${r.code ? ` (${r.code})` : ""}${r.reason ? `  ${r.reason.slice(0, 70)}` : ""}`);
        }
        await race.sample();
      },
    });
    const sum = race.summary();
    say(`race: Malta ${sum.malta}%  Hold ${sum.hold}%  Fixed ${sum.fixed}%`);
    const epoch = (await run(s, "/epoch close")).lines;
    epoch.forEach(say);
    await run(s, `/export ${join(o.home, "demo-decisions.csv")}`);
    const summaryPath = join(o.home, "demo-summary.json");
    writeFileSync(
      summaryPath,
      JSON.stringify({ race: sum, decisions: decisions.map((d) => ({ block: d.block, brain: d.brain, choice: d.choice, verdict: d.verdict, code: d.code, reason: d.reason })) }, null, 2),
    );
    return { decisions, race: sum, epoch, summaryPath };
  } finally {
    await s.close();
  }
}
