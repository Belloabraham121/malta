import { describe, expect, it } from "vitest";
import { alignDown, diffBps, invertSqrtPrice, poolId, Q96, rulePreset, sqrtPriceToTick, wadToBps } from "../src/index.js";

describe("math", () => {
  it("poolId matches the real mainnet ETH/USDC 0.05% pool", () => {
    const id = poolId({
      currency0: "0x0000000000000000000000000000000000000000",
      currency1: "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48",
      fee: 500,
      tickSpacing: 10,
      hooks: "0x0000000000000000000000000000000000000000",
    });
    expect(id).toBe("0x21c67e77068de97969ba93d4aab21826d33ca12bb9f565d8496e8fda8a82ca27");
  });

  it("alignDown floors negative ticks", () => {
    expect(alignDown(15, 10)).toBe(10);
    expect(alignDown(-15, 10)).toBe(-20);
    expect(alignDown(-20, 10)).toBe(-20);
    expect(() => alignDown(5, 0)).toThrow();
  });

  it("invert and tick round trip", () => {
    expect(sqrtPriceToTick(Q96)).toBe(0);
    const p = (Q96 * 3n) / 2n;
    expect(Math.abs(sqrtPriceToTick(invertSqrtPrice(p)) + sqrtPriceToTick(p))).toBeLessThanOrEqual(1);
  });

  it("bps helpers", () => {
    expect(wadToBps(10n ** 16n)).toBe(100);
    expect(diffBps(105n, 100n)).toBe(500);
    expect(diffBps(95n, 100n)).toBe(-500);
    expect(diffBps(1n, 0n)).toBe(0);
  });

  it("presets match RuleBox", () => {
    expect(rulePreset("balanced", true)).toMatchObject({ cooldown: 43200, maxMovesPerDay: 2, minWidth: 200 });
  });
});
