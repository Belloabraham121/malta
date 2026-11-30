import { readFileSync } from "node:fs";
import { MAINNET, MAX_TICK, MIN_TICK, invertSqrtPrice, poolId, poolSwapTestAbi, stateViewAbi, type PoolKey } from "@malta/sdk";
import { createPublicClient, createTestClient, http, type Address, type Hex } from "viem";
import { mainnet } from "viem/chains";
import { FIXTURE } from "./env.js";
import { walletFor } from "./fork.js";

/** A real swap oriented for a USDC(0)/WETH(1) pool (the real pool is ETH(0)/USDC(1)). */
export interface RealSwap {
  block: number;
  zeroForOne: boolean;
  amountIn: bigint;
  /** Real post-swap price, inverted to our orientation. */
  sqrtPriceX96: bigint;
}

export interface Fixture {
  forkBlock: number;
  fromBlock: number;
  toBlock: number;
  swaps: RealSwap[];
  /** Real pool's active liquidity at the first swap. */
  startLiquidity: bigint;
}

/** Loads the real-swap fixture (docs/design/simulation.md step 5). */
export function loadFixture(path: string = FIXTURE): Fixture {
  const j = JSON.parse(readFileSync(path, "utf8"));
  const swaps: RealSwap[] = (j.blocks as string[]).map((b, i) => {
    const a0 = BigInt(j.amount0[i]);
    const a1 = BigInt(j.amount1[i]);
    const ethIn = a0 < 0n;
    return {
      block: Number(b),
      zeroForOne: !ethIn,
      amountIn: ethIn ? -a0 : -a1,
      sqrtPriceX96: invertSqrtPrice(BigInt(j.sqrtPriceX96[i])),
    };
  });
  return {
    forkBlock: j.forkBlock,
    fromBlock: j.fromBlock,
    toBlock: j.toBlock,
    swaps,
    startLiquidity: BigInt(j.liquidity[0]),
  };
}

export type ReplayMode = "price" | "amount";

export interface ReplayStep {
  index: number;
  realBlock: number;
  /** Our pool's tick after the step. */
  tick: number;
  sqrtPriceX96: bigint;
  swapped: boolean;
}

export interface ReplayOptions {
  url: string;
  key: Hex; // pays for the replayed swaps (anvil account)
  swapRouter: Address;
  pool: PoolKey;
  mode?: ReplayMode;
  from?: number;
  count?: number;
  /** Wall-clock pause between real blocks (0 = as fast as possible). Decisions do not depend on it. */
  pauseMs?: number;
  /** Called after every real block; the agent acts here. Awaited, so replay waits for it. */
  onBlock?: (step: ReplayStep) => Promise<void> | void;
}

const MIN_LIMIT = 4295128740n; // TickMath.MIN_SQRT_PRICE + 1
const MAX_LIMIT = 1461446703485210103287273052203988822378723970341n; // MAX_SQRT_PRICE - 1

/**
 * Replays real swaps into a Malta pool (docs/design/simulation.md "Replay modes").
 * Time is block-driven: each real block becomes 12 s of fork time, so results do not depend on pauseMs.
 */
export async function replay(fx: Fixture, o: ReplayOptions): Promise<ReplayStep[]> {
  const mode = o.mode ?? "price";
  const pub = createPublicClient({ chain: mainnet, pollingInterval: 50, transport: http(o.url) });
  const test = createTestClient({ chain: mainnet, mode: "anvil", transport: http(o.url) });
  const w = walletFor(o.url, o.key);
  const id = poolId(o.pool);
  const from = o.from ?? 0;
  const end = Math.min(fx.swaps.length, from + (o.count ?? fx.swaps.length));
  const steps: ReplayStep[] = [];

  let t = (await pub.getBlock()).timestamp;
  let lastRealBlock = fx.swaps[from]?.block ?? 0;
  for (let i = from; i < end; i++) {
    const s = fx.swaps[i]!;
    const gap = Math.max(1, (s.block - lastRealBlock) * 12);
    t += BigInt(gap);
    lastRealBlock = s.block;
    await test.setNextBlockTimestamp({ timestamp: t });

    let swapped = false;
    const [cur] = await pub.readContract({ address: MAINNET.stateView, abi: stateViewAbi, functionName: "getSlot0", args: [id] });
    let params: { zeroForOne: boolean; amountSpecified: bigint; sqrtPriceLimitX96: bigint } | null = null;
    if (mode === "price") {
      if (s.sqrtPriceX96 !== cur) {
        const zeroForOne = s.sqrtPriceX96 < cur;
        params = { zeroForOne, amountSpecified: -(10n ** 30n), sqrtPriceLimitX96: s.sqrtPriceX96 };
      }
    } else {
      params = { zeroForOne: s.zeroForOne, amountSpecified: -s.amountIn, sqrtPriceLimitX96: s.zeroForOne ? MIN_LIMIT : MAX_LIMIT };
    }
    if (params) {
      const hash = await w.writeContract({
        address: o.swapRouter,
        abi: poolSwapTestAbi,
        functionName: "swap",
        args: [o.pool, params, { takeClaims: false, settleUsingBurn: false }, "0x"],
      });
      const rc = await pub.waitForTransactionReceipt({ hash });
      if (rc.status !== "success") throw new Error(`replay swap ${i} reverted`);
      swapped = true;
    } else {
      await test.mine({ blocks: 1 });
    }
    const [after, tick] = await pub.readContract({ address: MAINNET.stateView, abi: stateViewAbi, functionName: "getSlot0", args: [id] });
    const step = { index: i, realBlock: s.block, tick, sqrtPriceX96: after, swapped };
    steps.push(step);
    if (o.onBlock) await o.onBlock(step);
    if (o.pauseMs) await new Promise((r) => setTimeout(r, o.pauseMs));
  }
  return steps;
}

/** Pushes the pool price to `targetTick` with one swap (used to build scenarios like a crash). */
export async function pushPrice(url: string, key: Hex, swapRouter: Address, pool: PoolKey, targetTick: number) {
  if (targetTick <= MIN_TICK || targetTick >= MAX_TICK) throw new Error("tick out of range");
  const pub = createPublicClient({ chain: mainnet, pollingInterval: 50, transport: http(url) });
  const id = poolId(pool);
  const [cur, tick] = await pub.readContract({ address: MAINNET.stateView, abi: stateViewAbi, functionName: "getSlot0", args: [id] });
  if (tick === targetTick) return;
  const target = tickToSqrtPrice(targetTick);
  const w = walletFor(url, key);
  const hash = await w.writeContract({
    address: swapRouter,
    abi: poolSwapTestAbi,
    functionName: "swap",
    args: [pool, { zeroForOne: target < cur, amountSpecified: -(10n ** 30n), sqrtPriceLimitX96: target }, { takeClaims: false, settleUsingBurn: false }, "0x"],
  });
  await pub.waitForTransactionReceipt({ hash });
}

/** Close-enough sqrtPrice for a tick (float; only used as a swap limit). */
export function tickToSqrtPrice(tick: number): bigint {
  const r = Math.sqrt(Math.pow(1.0001, tick));
  // Split to keep precision: r * 2^96
  const hi = Math.floor(r * 2 ** 48);
  return BigInt(hi) * 2n ** 48n;
}
