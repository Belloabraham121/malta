import { spawn, spawnSync, type ChildProcess } from "node:child_process";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import {
  MAINNET,
  invertSqrtPrice,
  maltaHookAbi,
  poolId,
  poolModifyLiquidityTestAbi,
  poolModifyLiquidityTestBytecode,
  poolSwapTestAbi,
  poolSwapTestBytecode,
  stateViewAbi,
  erc20Abi,
  type Deployment,
  type PoolKey,
} from "@malta/sdk";
import {
  createPublicClient,
  createTestClient,
  createWalletClient,
  encodeAbiParameters,
  http,
  keccak256,
  maxUint256,
  numberToHex,
  parseEther,
  type Address,
  type Hex,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { mainnet } from "viem/chains";
import { ANVIL_KEYS, CONTRACTS, FIXTURE, mainnetRpc } from "./env.js";

export interface Fork {
  url: string;
  port: number;
  forkBlock: number;
  stop: () => Promise<void>;
}

/** Starts `anvil` forked from mainnet at `forkBlock` (default: the fixture's fork block). Bound to 127.0.0.1. */
export async function startFork(opts: { port?: number; forkBlock?: number; rpc?: string } = {}): Promise<Fork> {
  const port = opts.port ?? 8545 + Math.floor(Math.random() * 1000) + 100;
  const forkBlock = opts.forkBlock ?? fixtureForkBlock();
  const proc: ChildProcess = spawn(
    "anvil",
    [
      "--fork-url",
      opts.rpc ?? mainnetRpc(),
      "--fork-block-number",
      String(forkBlock),
      "--port",
      String(port),
      "--host",
      "127.0.0.1",
      // Free public RPCs rate-limit: retry 429s with backoff instead of failing the call.
      "--retries",
      "8",
      // Pace requests so the free RPC is less likely to rate-limit at all.
      "--compute-units-per-second",
      "100",
      "--fork-retry-backoff",
      "1000",
      "--timeout",
      "45000",
    ],
    { stdio: ["ignore", "pipe", "pipe"] },
  );
  // Keep anvil's last output so a failed start says why (bad RPC, port in use, …).
  let log = "";
  const keep = (d: Buffer) => {
    log = (log + String(d)).slice(-4000);
  };
  proc.stdout?.on("data", keep);
  proc.stderr?.on("data", keep);
  let spawnError: Error | null = null;
  proc.on("error", (e) => (spawnError = e));
  const url = `http://127.0.0.1:${port}`;
  const client = createPublicClient({ chain: mainnet, pollingInterval: 50, transport: http(url) });
  const started = Date.now();
  for (;;) {
    try {
      await client.getChainId();
      break;
    } catch {
      if (spawnError) throw new Error(`could not run anvil (is Foundry installed and on PATH?): ${(spawnError as Error).message}`);
      if (proc.exitCode !== null) throw new Error(`anvil exited with ${proc.exitCode}: ${anvilReason(log)}`);
      if (Date.now() - started > 60_000) {
        proc.kill();
        throw new Error(`anvil did not start in 60 s: ${anvilReason(log)}`);
      }
      await sleep(300);
    }
  }
  return {
    url,
    port,
    forkBlock,
    // SIGINT lets anvil save its RPC cache (~/.foundry/cache/rpc), so the next start needs far fewer
    // calls to the mainnet RPC.
    stop: async () => {
      if (proc.exitCode !== null) return;
      const exited = new Promise<void>((r) => proc.once("exit", () => r()));
      proc.kill("SIGINT");
      await Promise.race([exited, sleep(5000)]);
      if (proc.exitCode === null) proc.kill("SIGKILL");
    },
  };
}

/**
 * Plain-words version of an error that came from the upstream RPC through the fork, or null when the
 * error is not about the RPC.
 */
export function rpcProblem(message: string): string | null {
  // A fork read that fails upstream shows up as a revert with an empty reason.
  if (
    /429|rate limit|too many requests|upgrade to paid|failed to get (account|storage)|max retries exceeded/i.test(message) ||
    /reverted with the following reason:\s*(\n|$)/i.test(message)
  ) {
    return "The free mainnet RPC is rate-limiting this fork. Wait a minute and press Start again, or put your own RPC in .env: MAINNET_RPC=https://eth-mainnet.g.alchemy.com/v2/<key>";
  }
  if (/missing trie node|header not found|state.*not available|archive/i.test(message)) {
    return "Your RPC cannot serve old blocks. Malta forks block 26,519,999, so MAINNET_RPC in .env must be an archive RPC (Alchemy, Infura and drpc are).";
  }
  if (/ECONNREFUSED|fetch failed|ENOTFOUND|timed out|took too long|cf-error|cloudflare|<html|<!--|5\d\d |anvil exited|did not start/i.test(message)) {
    return "The fork could not reach the mainnet RPC (network or RPC down). Check your internet, or set MAINNET_RPC in .env.";
  }
  return null;
}

/** Turns anvil's output into one plain line. */
export function anvilReason(log: string): string {
  const line = log
    .split("\n")
    .map((l) => l.trim())
    .filter((l) => /error|failed|refused|denied|429|403|timed out|address already in use/i.test(l))
    .at(-1);
  const text = line ?? log.trim().split("\n").at(-1) ?? "no output";
  if (/429|rate.?limit/i.test(text)) return `${text} (the RPC is rate-limiting: set MAINNET_RPC in .env to your own RPC)`;
  if (/403|forbidden|archive|missing trie node|header not found/i.test(text))
    return `${text} (this RPC cannot serve old blocks: set MAINNET_RPC in .env to an archive RPC)`;
  if (/address already in use/i.test(text)) return `${text} (port busy: try again)`;
  return text.slice(0, 300);
}

export function fixtureForkBlock(): number {
  return JSON.parse(readFileSync(FIXTURE, "utf8")).forkBlock as number;
}

/** Runs contracts/script/Deploy.s.sol against the fork and reads the addresses back. */
export async function deployMalta(url: string): Promise<Deployment & { startBlock: bigint }> {
  const pub = createPublicClient({ chain: mainnet, pollingInterval: 50, transport: http(url) });
  const [realSqrt] = await pub.readContract({
    address: MAINNET.stateView,
    abi: stateViewAbi,
    functionName: "getSlot0",
    args: [MAINNET.realEthUsdcPool],
  });
  const owner = privateKeyToAccount(ANVIL_KEYS[0]).address;
  const startBlock = (await pub.getBlockNumber()) + 1n;
  const r = spawnSync(
    "forge",
    ["script", "script/Deploy.s.sol", "--rpc-url", url, "--private-key", ANVIL_KEYS[0], "--broadcast", "--slow"],
    {
      cwd: CONTRACTS,
      env: { ...process.env, OWNER: owner, SQRT_PRICE_X96: invertSqrtPrice(realSqrt).toString() },
      encoding: "utf8",
      maxBuffer: 64 * 1024 * 1024,
    },
  );
  if (r.status !== 0) throw new Error(`forge script failed:\n${r.stdout}\n${r.stderr}`);
  const run = JSON.parse(readFileSync(join(CONTRACTS, "broadcast", "Deploy.s.sol", "1", "run-latest.json"), "utf8"));
  const find = (name: string): Address => {
    const tx = run.transactions.find((t: { contractName?: string; contractAddress?: string }) => t.contractName === name);
    if (!tx?.contractAddress) throw new Error(`no ${name} in broadcast`);
    return tx.contractAddress as Address;
  };
  const hook = find("MaltaHook");
  const registry = find("MaltaRegistry");
  const router = find("MaltaRouter");
  const pools: PoolKey[] = [500, 3000].map((fee) => ({
    currency0: MAINNET.usdc,
    currency1: MAINNET.weth,
    fee,
    tickSpacing: fee === 500 ? 10 : 60,
    hooks: hook,
  }));
  for (const k of pools) {
    const [registered] = await pub.readContract({ address: hook, abi: maltaHookAbi, functionName: "poolConfig", args: [poolId(k)] });
    if (!registered) throw new Error(`pool ${k.fee} not registered`);
  }
  return { hook, registry, router, pools, startBlock };
}

/** Gives `who` ETH, WETH and USDC on the fork (storage writes; fork only). */
export async function fund(url: string, who: Address, usdc: bigint, weth: bigint): Promise<void> {
  const test = createTestClient({ chain: mainnet, mode: "anvil", transport: http(url) });
  await test.setBalance({ address: who, value: parseEther("1000") + weth });
  await setErc20Balance(url, MAINNET.usdc, who, usdc, 9n);
  await setErc20Balance(url, MAINNET.weth, who, weth, 3n);
}

async function setErc20Balance(url: string, token: Address, who: Address, amount: bigint, slot: bigint) {
  const test = createTestClient({ chain: mainnet, mode: "anvil", transport: http(url) });
  const key = keccak256(encodeAbiParameters([{ type: "address" }, { type: "uint256" }], [who, slot]));
  await test.setStorageAt({ address: token, index: key, value: numberToHex(amount, { size: 32 }) as Hex });
  const pub = createPublicClient({ chain: mainnet, pollingInterval: 50, transport: http(url) });
  const got = await pub.readContract({ address: token, abi: erc20Abi, functionName: "balanceOf", args: [who] });
  if (got !== amount) throw new Error(`balance slot ${slot} wrong for ${token}`);
}

export interface Routers {
  lp: Address;
  swap: Address;
}

/** Deploys the v4 test routers (liquidity and swap) from account 0 and approves them for `owners`. */
export async function deployRouters(url: string, owners: Hex[]): Promise<Routers> {
  const pub = createPublicClient({ chain: mainnet, pollingInterval: 50, transport: http(url) });
  const w = walletFor(url, ANVIL_KEYS[0]);
  const deploy = async (abi: readonly unknown[], bytecode: Hex) => {
    const hash = await w.deployContract({ abi: abi as never, bytecode, args: [MAINNET.poolManager] as never });
    const rc = await pub.waitForTransactionReceipt({ hash });
    if (!rc.contractAddress) throw new Error("router deploy failed");
    return rc.contractAddress;
  };
  const lp = await deploy(poolModifyLiquidityTestAbi, poolModifyLiquidityTestBytecode);
  const swap = await deploy(poolSwapTestAbi, poolSwapTestBytecode);
  for (const k of owners) {
    const ow = walletFor(url, k);
    for (const token of [MAINNET.usdc, MAINNET.weth]) {
      for (const spender of [lp, swap]) {
        const h = await ow.writeContract({ address: token, abi: erc20Abi, functionName: "approve", args: [spender, maxUint256] });
        await pub.waitForTransactionReceipt({ hash: h });
      }
    }
  }
  return { lp, swap };
}

/** Adds `liquidity` on [lower, upper) through the test router, paid by `key`. */
export async function addLiquidity(url: string, key: Hex, router: Address, pool: PoolKey, lower: number, upper: number, liquidity: bigint) {
  const pub = createPublicClient({ chain: mainnet, pollingInterval: 50, transport: http(url) });
  const w = walletFor(url, key);
  const hash = await w.writeContract({
    address: router,
    abi: poolModifyLiquidityTestAbi,
    functionName: "modifyLiquidity",
    args: [pool, { tickLower: lower, tickUpper: upper, liquidityDelta: liquidity, salt: "0x0000000000000000000000000000000000000000000000000000000000000000" }, "0x"],
  });
  const rc = await pub.waitForTransactionReceipt({ hash });
  if (rc.status !== "success") throw new Error("addLiquidity reverted");
}

export function walletFor(url: string, key: Hex) {
  return createWalletClient({ chain: mainnet, transport: http(url), account: privateKeyToAccount(key) });
}

/** Moves fork time forward and mines a block. */
export async function advance(url: string, seconds: number): Promise<void> {
  const test = createTestClient({ chain: mainnet, mode: "anvil", transport: http(url) });
  await test.increaseTime({ seconds });
  await test.mine({ blocks: 1 });
}

export function sleep(ms: number) {
  return new Promise((r) => setTimeout(r, ms));
}
