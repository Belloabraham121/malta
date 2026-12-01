import { existsSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

/** Repo root (…/malta). */
export const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..", "..", "..");
export const CONTRACTS = join(ROOT, "contracts");

/** Loads ROOT/.env into process.env without overwriting set values. Never logs values. */
export function loadEnv(): void {
  const p = join(ROOT, ".env");
  if (!existsSync(p)) return;
  for (const line of readFileSync(p, "utf8").split("\n")) {
    const m = /^([A-Z0-9_]+)=(.*)$/.exec(line.trim());
    if (m && m[1] && process.env[m[1]] === undefined) process.env[m[1]] = m[2];
  }
}

export function mainnetRpc(): string {
  return mainnetRpcs()[0]!;
}

/**
 * Free RPCs that serve old-block state without a key (checked May 2026). The fork tries them in
 * order when one rate-limits. MAINNET_RPC in .env, if set, is tried first.
 */
export const FREE_ARCHIVE_RPCS = [
  "https://eth.drpc.org",
  "https://eth.merkle.io",
  "https://eth-mainnet.public.blastapi.io",
  "https://mainnet.gateway.tenderly.co",
  "https://rpc.flashbots.net",
];

export function mainnetRpcs(): string[] {
  loadEnv();
  const own = process.env.MAINNET_RPC;
  return own ? [own, ...FREE_ARCHIVE_RPCS.filter((u) => u !== own)] : [...FREE_ARCHIVE_RPCS];
}

/**
 * Anvil's public test keys (printed by every anvil run). Only valid on local forks; never use on mainnet.
 * 0 deployer/owner, 1 manager, 2 alice, 3 agent, 4 keeper, 5 bob.
 */
export const ANVIL_KEYS = [
  "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80",
  "0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d",
  "0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a",
  "0x7c852118294e51e653712a81e05800f419141751be58f605c371e15141b007a6",
  "0x47e179ec197488593b187f80a00eb0da91f1b9d0b13f8733639f19c30a34926a",
  "0x8b3a350cf5c34c9194ca85829a2df0ec3153be0318b5e2d3348e872092edffba",
] as const;

/** The swap window fixture made by scripts/fetch_swaps.py (175 real ETH/USDC swaps). */
export const FIXTURE = join(CONTRACTS, "test", "fixtures", "eth-usdc-500-swaps.json");
