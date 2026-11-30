import type { Rules } from "./types.js";

/** Same values as RuleBox.safe / balanced / aggressive (contracts/src/libraries/RuleBox.sol). */
export function rulePreset(name: "safe" | "balanced" | "aggressive", safeIsToken0: boolean): Rules {
  switch (name) {
    case "safe":
      return {
        cooldown: 86_400,
        maxMovesPerDay: 1,
        minWidth: 2000,
        maxWidth: 20_000,
        maxSlippageTicks: 20,
        maxTwapDeviation: 30,
        maxLossVsHoldBps: 300,
        safeIsToken0,
      };
    case "balanced":
      return {
        cooldown: 43_200,
        maxMovesPerDay: 2,
        minWidth: 200,
        maxWidth: 4000,
        maxSlippageTicks: 30,
        maxTwapDeviation: 50,
        maxLossVsHoldBps: 500,
        safeIsToken0,
      };
    case "aggressive":
      return {
        cooldown: 3600,
        maxMovesPerDay: 6,
        minWidth: 60,
        maxWidth: 2000,
        maxSlippageTicks: 50,
        maxTwapDeviation: 100,
        maxLossVsHoldBps: 1000,
        safeIsToken0,
      };
  }
}
