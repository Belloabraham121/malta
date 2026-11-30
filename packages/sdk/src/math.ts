import { encodeAbiParameters, keccak256, type Hex } from "viem";
import { MAX_TICK, MIN_TICK, Q96, Q192 } from "./constants.js";
import type { Move, PoolKey } from "./types.js";

/** v4 PoolId = keccak256(abi.encode(PoolKey)). */
export function poolId(key: PoolKey): Hex {
  return keccak256(
    encodeAbiParameters(
      [
        { type: "address" },
        { type: "address" },
        { type: "uint24" },
        { type: "int24" },
        { type: "address" },
      ],
      [key.currency0, key.currency1, key.fee, key.tickSpacing, key.hooks],
    ),
  );
}

/** Floor of tick to a multiple of `spacing` (works for negative ticks). */
export function alignDown(tick: number, spacing: number): number {
  if (spacing <= 0 || !Number.isInteger(spacing)) throw new Error(`bad spacing ${spacing}`);
  return Math.floor(tick / spacing) * spacing;
}

/** Price of token0 in token1 (raw units) at a tick. */
export function tickToPrice(tick: number): number {
  return Math.pow(1.0001, tick);
}

/** Human price of token1 per token0 given decimals. */
export function tickToHumanPrice(tick: number, decimals0: number, decimals1: number): number {
  return tickToPrice(tick) * Math.pow(10, decimals0 - decimals1);
}

/** Price inversion for sqrtPriceX96 (pair with tokens swapped). */
export function invertSqrtPrice(sqrtPriceX96: bigint): bigint {
  if (sqrtPriceX96 <= 0n) throw new Error("price must be > 0");
  return Q192 / sqrtPriceX96;
}

/** Approximate tick for a sqrtPriceX96 (float; fine for display and planning, not for contracts). */
export function sqrtPriceToTick(sqrtPriceX96: bigint): number {
  const ratio = Number(sqrtPriceX96) / Number(Q96);
  const t = Math.floor(Math.log(ratio * ratio) / Math.log(1.0001));
  return Math.max(MIN_TICK, Math.min(MAX_TICK, t));
}

/** WAD score (1e18 = 100%) to basis points. */
export function wadToBps(wad: bigint): number {
  return Number((wad * 10_000n) / 10n ** 18n);
}

/** Signed (a - b) / b in basis points. Zero when b is zero. */
export function diffBps(a: bigint, b: bigint): number {
  if (b === 0n) return 0;
  return Number(((a - b) * 10_000n) / b);
}

export function emptyMove(kind: number): Move {
  return { kind, tickLower: 0, tickUpper: 0, resizeBps: 0, zeroForOne: false, swapAmount: 0n, targetPool: 0n };
}
