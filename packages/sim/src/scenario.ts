import { Malta, alignDown, poolId, rulePreset, type Deployment, type Rules } from "@malta/sdk";
import type { Address } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { ANVIL_KEYS, mainnetRpcs } from "./env.js";
import {
  addLiquidity,
  advance,
  deployMalta,
  deployRouters,
  fund,
  rpcProblem,
  startFork,
  type Fork,
  type Routers,
} from "./fork.js";
import { loadFixture, type Fixture } from "./replay.js";

export interface World {
  fork: Fork;
  d: Deployment & { startBlock: bigint };
  routers: Routers;
  fx: Fixture;
  /** Clients: 0 deployer (replays swaps), 1 manager, 2 alice, 3 agent key. */
  deployer: Malta;
  manager: Malta;
  alice: Malta;
  agent: Malta;
  center: number;
}

/**
 * One-call demo world: mainnet fork, Malta deployed by the real script, both pools seeded with the
 * real pool's active liquidity, accounts funded with real USDC/WETH, TWAP history in place.
 */
export async function buildWorld(opts: { port?: number } = {}): Promise<World> {
  const fx = loadFixture();
  // If an RPC rate-limits or fails, try the next one instead of giving up.
  const rpcs = mainnetRpcs();
  let last: unknown;
  for (const rpc of rpcs) {
    let fork: Fork | undefined;
    try {
      fork = await startFork({ port: opts.port, forkBlock: fx.forkBlock, rpc });
      return await setUpWorld(fork, fx);
    } catch (e) {
      await fork?.stop(); // never leave a half-built fork running
      last = e;
      if (!rpcProblem((e as Error).message)) throw e; // a real bug, not the RPC
    }
  }
  throw last;
}

async function setUpWorld(fork: Fork, fx: Fixture): Promise<World> {
  const d = await deployMalta(fork.url);
  for (const k of ANVIL_KEYS.slice(0, 4)) await fund(fork.url, privateKeyToAccount(k).address, 10n ** 13n, 10n ** 22n);
  const routers = await deployRouters(fork.url, [ANVIL_KEYS[0]]);
  const mk = (i: number) =>
    new Malta({ rpcUrl: fork.url, deployment: d, account: privateKeyToAccount(ANVIL_KEYS[i]!), startBlock: d.startBlock });
  const deployer = mk(0);
  const s0 = await deployer.slot0(poolId(d.pools[0]!));
  const center = alignDown(s0.tick, 600);
  for (const p of d.pools) {
    await addLiquidity(fork.url, ANVIL_KEYS[0], routers.lp, p, center - 6000, center + 6000, fx.startLiquidity);
  }
  await advance(fork.url, 3600);
  return { fork, d, routers, fx, deployer, manager: mk(1), alice: mk(2), agent: mk(3), center };
}

/** Registers and qualifies the manager with one ghost (no swaps needed: score 0 >= 0). */
export async function qualifyManager(w: World): Promise<bigint> {
  const m = w.manager;
  const me = m.wallet!.account.address;
  if ((await m.manager(me)).state === "None") {
    await m.register("ipfs://malta-demo");
    await m.bond(10_000n * 10n ** 6n);
  }
  const g = await m.createGhost(w.d.pools[0]!, w.center - 600, w.center + 600, w.fx.startLiquidity / 4n);
  await advance(w.fork.url, 3 * 86_400 + 60);
  await m.qualify(me, [g]);
  return g;
}

export async function openVault(w: World, lower: number, upper: number, rules: Rules = rulePreset("balanced", true)): Promise<Address> {
  return w.manager.openVault({
    name: "Malta Alpha",
    symbol: "mALPHA",
    pools: w.d.pools,
    rules,
    tickLower: lower,
    tickUpper: upper,
    perfFeeBps: 1000,
  });
}
