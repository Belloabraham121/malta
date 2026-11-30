import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import type { Deployment } from "@malta/sdk";
import type { Hex } from "viem";

/** Where Malta keeps local, git-ignored state (deployment, runs, tapes). */
export function maltaHome(root = process.cwd()): string {
  return process.env.MALTA_HOME ?? join(root, ".malta");
}

export interface SavedDeployment extends Deployment {
  rpcUrl: string;
  startBlock: string;
  fork: boolean;
}

export function saveDeployment(d: SavedDeployment, home = maltaHome()) {
  const p = join(home, "deployment.json");
  mkdirSync(dirname(p), { recursive: true });
  writeFileSync(p, JSON.stringify(d, null, 2));
  return p;
}

export function loadDeployment(home = maltaHome()): SavedDeployment | null {
  const p = join(home, "deployment.json");
  if (!existsSync(p)) return null;
  return JSON.parse(readFileSync(p, "utf8")) as SavedDeployment;
}

/**
 * The agent key comes from the environment only (MALTA_AGENT_KEY in .env), never from a config file.
 * It should be a key with propose-only rights on the vault (vault.setAgent).
 */
export function agentKeyFromEnv(): Hex {
  const k = process.env.MALTA_AGENT_KEY;
  if (!k) throw new Error("MALTA_AGENT_KEY is not set. Put the agent key in .env (git-ignored).");
  if (!/^0x[0-9a-fA-F]{64}$/.test(k)) throw new Error("MALTA_AGENT_KEY is not a 32-byte hex key.");
  return k as Hex;
}
