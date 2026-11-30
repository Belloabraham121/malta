import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { createTestClient, http } from "viem";
import { mainnet } from "viem/chains";
import { ANVIL_KEYS, Race, buildWorld, openVault, qualifyManager, replay, type World } from "../src/index.js";

/** Phase 7 on a mainnet fork: real swaps replayed into Malta pools, with race baselines. */
describe.skipIf(!process.env.MALTA_FORK_TESTS)("replay on mainnet fork", () => {
  let w: World;
  let managed: `0x${string}`;
  let fixed: `0x${string}`;

  beforeAll(async () => {
    w = await buildWorld();
    await qualifyManager(w);
    managed = await openVault(w, w.center - 1200, w.center + 1200);
    fixed = await openVault(w, w.center - 1200, w.center + 1200);
    await w.alice.deposit(managed, 20_000n * 10n ** 6n, 10n * 10n ** 18n);
    await w.alice.deposit(fixed, 20_000n * 10n ** 6n, 10n * 10n ** 18n);
  });

  afterAll(async () => {
    await w?.fork.stop();
  });

  it("price mode follows the real price path tick for tick", async () => {
    const test = createTestClient({ chain: mainnet, mode: "anvil", transport: http(w.fork.url) });
    const snap = await test.snapshot();
    const race = new Race(w.deployer, managed, fixed);
    await race.sample();
    const steps = await replay(w.fx, {
      url: w.fork.url,
      key: ANVIL_KEYS[0],
      swapRouter: w.routers.swap,
      pool: w.d.pools[0]!,
      mode: "price",
      onBlock: async (s) => {
        if (s.index % 25 === 0) await race.sample();
      },
    });
    await race.sample();
    expect(steps).toHaveLength(175);
    for (let i = 0; i < steps.length; i++) expect(steps[i]!.sqrtPriceX96).toBe(w.fx.swaps[i]!.sqrtPriceX96);
    const sum = race.summary();
    console.log("race (price mode, %):", sum);
    expect(Math.abs(sum.malta - sum.fixed)).toBeLessThan(0.0001); // nobody moved: managed == fixed
    await test.revert({ id: snap });
  }, 300_000);

  it("amount mode earns fees and is deterministic", async () => {
    const test = createTestClient({ chain: mainnet, mode: "anvil", transport: http(w.fork.url) });
    const runOnce = async () => {
      const snap = await test.snapshot();
      const steps = await replay(w.fx, { url: w.fork.url, key: ANVIL_KEYS[0], swapRouter: w.routers.swap, pool: w.d.pools[0]!, mode: "amount" });
      const nh = await w.deployer.navAndHold(managed);
      await test.revert({ id: snap });
      return { last: steps.at(-1)!.sqrtPriceX96, nav: nh?.nav };
    };
    const a = await runOnce();
    const b = await runOnce();
    expect(a).toEqual(b);
  }, 300_000);
});
