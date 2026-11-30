import type { Address, Hex } from "viem";

/** RuleBox.Kind (contracts/src/libraries/RuleBox.sol). Order matters: it is the on-chain enum. */
export const Kind = { Hold: 0, Shift: 1, Resize: 2, Exit: 3, Migrate: 4 } as const;
export type KindName = keyof typeof Kind;
export const KIND_NAMES = Object.keys(Kind) as KindName[];

export const Reason = [
  "Ok",
  "BadState",
  "Cooldown",
  "TooManyMoves",
  "WidthTooSmall",
  "WidthTooLarge",
  "NotAligned",
  "TwapDeviation",
  "PoolNotAllowed",
  "BadParams",
] as const;
export type ReasonName = (typeof Reason)[number];

export const VaultState = ["Active", "Cooling", "Idle", "Retired"] as const;
export type VaultStateName = (typeof VaultState)[number];

export const ManagerState = ["None", "Shadow", "Qualified", "Active", "Slashed", "Retired"] as const;
export type ManagerStateName = (typeof ManagerState)[number];

export interface PoolKey {
  currency0: Address;
  currency1: Address;
  fee: number;
  tickSpacing: number;
  hooks: Address;
}

export interface Rules {
  cooldown: number;
  maxMovesPerDay: number;
  minWidth: number;
  maxWidth: number;
  maxSlippageTicks: number;
  maxTwapDeviation: number;
  maxLossVsHoldBps: number;
  safeIsToken0: boolean;
}

export interface Move {
  kind: number;
  tickLower: number;
  tickUpper: number;
  resizeBps: number;
  zeroForOne: boolean;
  swapAmount: bigint;
  targetPool: bigint;
}

export interface BucketTotals {
  fee0: bigint;
  fee1: bigint;
  growth0X128: bigint;
  growth1X128: bigint;
}

export interface Deployment {
  hook: Address;
  registry: Address;
  router: Address;
  pools: PoolKey[];
}

export interface GhostInfo {
  id: bigint;
  poolId: Hex;
  tickLower: number;
  tickUpper: number;
  liquidity: bigint;
  start: number;
  expiry: number;
  active: boolean;
  startTotals: BucketTotals[];
}

/** What every brain sees (docs/design/brains.md "State the brains see"). */
export interface BrainState {
  block: bigint;
  time: number;
  vault: Address;
  vaultState: VaultStateName;
  pool: { index: number; id: Hex; spotTick: number; twapTick: number | null; tickSpacing: number };
  position: { lower: number; upper: number; liquidity: bigint; inRange: boolean };
  navValue: bigint;
  holdValue: bigint;
  /** (nav - hold) / hold in basis points, signed. */
  vsHoldBps: number;
  ghosts: { id: bigint; lower: number; upper: number; scoreBps: number; ageSec: number }[];
  rules: Rules;
  lastMoveAt: number;
  movesInWindow: number;
  poolCount: number;
}
