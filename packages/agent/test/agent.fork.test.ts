import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { createTestClient, http } from "viem";
import { mainnet } from "viem/chains";
import { parseStrategy } from "@malta/brain";
import { maltaVaultAbi } from "@malta/sdk";
import { ANVIL_KEYS, advance, buildWorld, openVault, pushPrice, qualifyManager, replay, walletFor, type World } from "@malta/sim";
import { Agent, DecisionLog } from "../src/index.js";

/** Scripted fake model so fork tests are deterministic and need no network. */
function scripted(replies: string[]) {
  let i = 0;
  return async () => replies[Math.min(i++, replies.length - 1)]!;
}

/** Phase 9 on a mainnet fork: the agent proposes through the agent key; the vault decides. */
describe.skipIf(!process.env.MALTA_FORK_TESTS)("agent on mainnet fork", () => {
  let w: World;
  let vault: `0x${string}`;
  let ghost: bigint;

  beforeAll(async () => {
    w = await buildWorld();
    ghost = await qualifyManager(w);
    vault = await openVault(w, w.center - 1200, w.center + 1200);
    await w.alice.deposit(vault, 20_000n * 10n ** 6n, 10n * 10n ** 18n);
    // Manager gives the agent key propose-only rights.
    const mw = walletFor(w.fork.url, ANVIL_KEYS[1]);
    const h = await mw.writeContract({ address: vault, abi: maltaVaultAbi, functionName: "setAgent", args: [w.agent.wallet!.account.address] });
    await w.manager.public.waitForTransactionReceipt({ hash: h });
  });

  afterAll(async () => {
    await w?.fork.stop();
  });

  const strategy = (extra = "") => parseStrategy(`vault: "${vault}"\nghosts: [${ghost}]\n${extra}`);
  const newLog = () => new DecisionLog(join(mkdtempSync(join(tmpdir(), "malta-agent-")), "decisions.jsonl"));

  it("fast brain shift is executed, then the same move is refused by cooldown", async () => {
    const test = createTestClient({ chain: mainnet, mode: "anvil", transport: http(w.fork.url) });
    const snap = await test.snapshot();
    const log = newLog();
    const agent = new Agent({ malta: w.agent, strategy: strategy(), log, chat: scripted(['{"choice":"B","confidence":95}']) });
    await agent.init();

    const a = await agent.tick();
    expect(a).toMatchObject({ brain: "fast", choice: "shift", verdict: "ok" });
    expect(a!.tx).toMatch(/^0x/);
    const pos = await w.agent.position(vault);
    expect(pos.tickLower).toBe(w.center - 600); // the ghost's range
    expect(pos.tickUpper).toBe(w.center + 600);

    await advance(w.fork.url, 12);
    const b = await agent.tick();
    expect(b).toMatchObject({ choice: "shift", verdict: "refused", code: "Cooldown" });
    expect(log.tail().map((r) => r.verdict)).toEqual(["ok", "refused"]);
    await test.revert({ id: snap });
  }, 300_000);

  it("unsure fast brain falls back to the llm, and a paused agent sends nothing", async () => {
    const test = createTestClient({ chain: mainnet, mode: "anvil", transport: http(w.fork.url) });
    const snap = await test.snapshot();
    const agent = new Agent({
      malta: w.agent,
      strategy: strategy(),
      log: newLog(),
      chat: scripted(['{"choice":"E","confidence":30}', '{"move":"hold","reason":"price is calm"}']),
    });
    await agent.init();
    const a = await agent.tick();
    expect(a).toMatchObject({ brain: "llm", choice: "hold", verdict: "hold", reason: "price is calm" });
    expect(a!.trail.map((t) => t.brain)).toEqual(["rules", "fast", "llm"]);
    agent.paused = true;
    expect((await agent.tick())!.verdict).toBe("paused");
    await test.revert({ id: snap });
  }, 300_000);

  it("rules exit the vault after a sustained crash, without any model call", async () => {
    const test = createTestClient({ chain: mainnet, mode: "anvil", transport: http(w.fork.url) });
    const snap = await test.snapshot();
    let calls = 0;
    const agent = new Agent({
      malta: w.agent,
      strategy: strategy("brain: fast\n"),
      log: newLog(),
      chat: async () => {
        calls++;
        return '{"choice":"A","confidence":99}';
      },
    });
    await agent.init();
    await pushPrice(w.fork.url, ANVIL_KEYS[0], w.routers.swap, w.d.pools[0]!, w.center + 2500);
    await advance(w.fork.url, 3600);
    const r = await agent.tick();
    expect(r).toMatchObject({ brain: "rules", choice: "exit", verdict: "ok" });
    expect(calls).toBe(0);
    expect(await w.agent.vaultState(vault)).toBe("Idle");
    await test.revert({ id: snap });
  }, 300_000);

  it("decisions on a real replay do not depend on replay speed", async () => {
    const test = createTestClient({ chain: mainnet, mode: "anvil", transport: http(w.fork.url) });
    const run = async (pauseMs: number) => {
      const snap = await test.snapshot();
      const agent = new Agent({ malta: w.agent, strategy: strategy("brain: rules\n"), log: newLog() });
      await agent.init();
      const choices: string[] = [];
      await replay(w.fx, {
        url: w.fork.url,
        key: ANVIL_KEYS[0],
        swapRouter: w.routers.swap,
        pool: w.d.pools[0]!,
        count: 30,
        pauseMs,
        onBlock: async () => {
          const r = await agent.tick();
          if (r) choices.push(`${r.choice}:${r.verdict}:${r.tick}`);
        },
      });
      await test.revert({ id: snap });
      return choices;
    };
    const fast = await run(0);
    const slow = await run(25);
    expect(fast).toHaveLength(30);
    expect(slow).toEqual(fast);
  }, 600_000);
});
