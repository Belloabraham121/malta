import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { privateKeyToAccount } from "viem/accounts";
import { alignDown, emptyMove, Kind, Malta, MAINNET, poolId, rulePreset, type Deployment } from "../src/index.js";
import { addLiquidity, advance, ANVIL_KEYS, deployMalta, deployRouters, fund, startFork, type Fork } from "@malta/sim";

/**
 * Phase 6 on a mainnet fork: the SDK drives the real deployed contracts end to end.
 * Needs anvil, forge and an archive RPC (MAINNET_RPC or the free default).
 */
describe.skipIf(!process.env.MALTA_FORK_TESTS)("sdk on mainnet fork", () => {
  let fork: Fork;
  let d: Deployment & { startBlock: bigint };
  let mgr: Malta;
  let alice: Malta;
  let center = 0;

  beforeAll(async () => {
    fork = await startFork();
    d = await deployMalta(fork.url);
    const keys = [ANVIL_KEYS[0], ANVIL_KEYS[1], ANVIL_KEYS[2]];
    for (const k of keys) await fund(fork.url, privateKeyToAccount(k).address, 10n ** 13n, 10n ** 22n);
    const routers = await deployRouters(fork.url, [ANVIL_KEYS[0]]);
    mgr = new Malta({ rpcUrl: fork.url, deployment: d, account: privateKeyToAccount(ANVIL_KEYS[1]), startBlock: d.startBlock });
    alice = new Malta({ rpcUrl: fork.url, deployment: d, account: privateKeyToAccount(ANVIL_KEYS[2]), startBlock: d.startBlock });
    const pool = d.pools[0]!;
    const s0 = await mgr.slot0(poolId(pool));
    center = alignDown(s0.tick, 600);
    await addLiquidity(fork.url, ANVIL_KEYS[0], routers.lp, pool, center - 3000, center + 3000, 10n ** 16n);
    await addLiquidity(fork.url, ANVIL_KEYS[0], routers.lp, d.pools[1]!, center - 3000, center + 3000, 10n ** 16n);
    await advance(fork.url, 3600);
  });

  afterAll(async () => {
    await fork?.stop();
  });

  it("reads pool state at the real price", async () => {
    const id = poolId(d.pools[0]!);
    const s0 = await mgr.slot0(id);
    const real = await mgr.slot0(MAINNET.realEthUsdcPool);
    expect(Math.abs(s0.tick + real.tick)).toBeLessThanOrEqual(1);
    expect(await mgr.bucketWidth(id)).toBe(100);
    expect(await mgr.twapTick(id)).toBe(s0.tick);
  });

  it("register, bond, ghost, qualify, open vault, deposit, propose, withdraw", async () => {
    const pool = d.pools[0]!;
    await mgr.register("ipfs://sdk-test");
    await mgr.bond(10_000n * 10n ** 6n);
    expect((await mgr.manager(mgr.wallet!.account.address)).state).toBe("Shadow");

    const g = await mgr.createGhost(pool, center - 600, center + 600, 10n ** 15n);
    const info = await mgr.ghost(g);
    expect(info.startTotals.length).toBe(12);
    await advance(fork.url, 3 * 86_400);
    const score = await mgr.ghostScore(g);
    expect(score.score).toBe(0n); // no swaps: nothing earned, nothing lost

    await mgr.qualify(mgr.wallet!.account.address, [g]);
    expect((await mgr.manager(mgr.wallet!.account.address)).state).toBe("Qualified");

    const vault = await mgr.openVault({
      name: "SDK Vault",
      symbol: "mSDK",
      pools: d.pools,
      rules: rulePreset("balanced", true),
      tickLower: center - 1200,
      tickUpper: center + 1200,
      perfFeeBps: 1000,
    });
    expect((await mgr.manager(mgr.wallet!.account.address)).vaults).toContain(vault);

    const { shares } = await alice.deposit(vault, 5_000n * 10n ** 6n, 2n * 10n ** 18n);
    expect(shares).toBeGreaterThan(0n);
    expect(await alice.shares(vault, alice.wallet!.account.address)).toBeGreaterThan(0n);

    const shift = { ...emptyMove(Kind.Shift), tickLower: center - 600, tickUpper: center + 1800 };
    expect(await mgr.preview(vault, shift)).toBe("Ok");
    await mgr.propose(vault, shift);
    expect(await mgr.vaultState(vault)).toBe("Cooling");
    expect(await mgr.preview(vault, shift)).toBe("Cooldown");

    const st = await mgr.brainState(vault, [g]);
    expect(st.position.lower).toBe(center - 600);
    expect(st.ghosts).toHaveLength(1);
    expect(st.poolCount).toBe(2);

    const mine = await alice.shares(vault, alice.wallet!.account.address);
    await alice.withdraw(vault, mine);
    expect(await alice.shares(vault, alice.wallet!.account.address)).toBe(0n);
  });
});
