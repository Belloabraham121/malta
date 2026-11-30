import { describe, expect, it } from "vitest";
import { loadFixture, tickToSqrtPrice } from "../src/index.js";
import { Q96, sqrtPriceToTick } from "@malta/sdk";

describe("fixture", () => {
  it("loads 175 real swaps oriented for USDC/WETH", () => {
    const fx = loadFixture();
    expect(fx.swaps.length).toBe(175);
    expect(fx.forkBlock).toBe(26519999);
    expect(fx.startLiquidity).toBeGreaterThan(0n);
    // Real ETH/USDC ticks were -202512..-202379, so ours are the positive mirror.
    for (const s of fx.swaps) {
      const t = sqrtPriceToTick(s.sqrtPriceX96);
      expect(t).toBeGreaterThanOrEqual(202378);
      expect(t).toBeLessThanOrEqual(202513);
      expect(s.amountIn).toBeGreaterThan(0n);
    }
    const blocks = fx.swaps.map((s) => s.block);
    expect([...blocks].sort((a, b) => a - b)).toEqual(blocks);
  });

  it("tickToSqrtPrice is close to the exact price", () => {
    expect(tickToSqrtPrice(0)).toBeGreaterThan((Q96 * 9999n) / 10000n);
    expect(Math.abs(sqrtPriceToTick(tickToSqrtPrice(202400)) - 202400)).toBeLessThanOrEqual(1);
  });
});
