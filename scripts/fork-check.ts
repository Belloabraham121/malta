#!/usr/bin/env -S npx tsx
/** Starts the Malta mainnet fork once and stops it. Prints why if it cannot start. */
import { mainnetRpc, startFork } from "../packages/sim/src/index.js";

const rpc = mainnetRpc();
console.log(`RPC: ${rpc.replace(/\/\/([^/]{0,6})[^/]*@?/, "//$1…")}`);
try {
  const f = await startFork();
  console.log(`ok: fork running at ${f.url} (block ${f.forkBlock})`);
  await f.stop();
} catch (e) {
  console.log(`fork failed: ${(e as Error).message}`);
  process.exitCode = 1;
}
