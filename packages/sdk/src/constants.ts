import type { Address, Hex } from "viem";

/** Ethereum mainnet addresses used by Malta (also valid on a mainnet fork). */
export const MAINNET = {
  chainId: 1,
  poolManager: "0x000000000004444c5dc75cB358380D2e3dE08A90",
  stateView: "0x7fFE42C4a5DEeA5b0feC41C94C136Cf115597227",
  usdc: "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48",
  weth: "0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2",
  /** Real ETH/USDC 0.05% v4 pool (ETH is token0 there). */
  realEthUsdcPool: "0x21c67e77068de97969ba93d4aab21826d33ca12bb9f565d8496e8fda8a82ca27",
} as const satisfies Record<string, Address | Hex | number>;

export const MIN_TICK = -887272;
export const MAX_TICK = 887272;
export const Q96 = 2n ** 96n;
export const Q128 = 2n ** 128n;
export const Q192 = 2n ** 192n;
export const WAD = 10n ** 18n;
