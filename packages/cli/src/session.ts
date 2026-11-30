import { join } from "node:path";
import { EventEmitter } from "node:events";
import { Agent, DecisionLog, Feed, loadDeployment, maltaHome, saveDeployment, type DecisionRecord, type SavedDeployment } from "@malta/agent";
import { AnswerTape, parseStrategy, type ChatOptions, type Strategy } from "@malta/brain";
import { MAINNET, Malta, maltaVaultAbi, type Deployment } from "@malta/sdk";
import { ANVIL_KEYS, buildWorld, loadEnv, loadFixture, type World } from "@malta/sim";
import type { Address, Hex } from "viem";
import { privateKeyToAccount } from "viem/accounts";

export interface Wallet {
  address: string;
  usdc: bigint; // 6 decimals
  weth: bigint; // 18 decimals
  shares: bigint;
  totalShares: bigint;
  /** Your share of the vault in WETH units at the TWAP. */
  myValue: bigint;
}

export interface Snapshot {
  state: import("@malta/sdk").BrainState | null;
  heat: { from: number; width: number; center: number; values: number[] } | null;
  wallet?: Wallet | null;
}

export const FEED_PORT = 7457;
export const WATCH_PORT = 7456;

/**
 * Everything the CLI commands act on. Keys come only from anvil (fork mode) or from the environment
 * (MALTA_MANAGER_KEY, MALTA_AGENT_KEY in .env): never from a config file.
 */
export class Session extends EventEmitter {
  world: World | null = null;
  deployment: (Deployment & { startBlock: bigint }) | null = null;
  rpcUrl = "";
  fork = false;
  manager: Malta | null = null;
  agentClient: Malta | null = null;
  vault: Address | null = null;
  ghosts: bigint[] = [];
  strategy: Strategy | null = null;
  agent: Agent | null = null;
  log: DecisionLog;
  feed: Feed | null = null;
  stopLoop: (() => void) | null = null;
  chat: ((o: ChatOptions) => Promise<string>) | undefined;
  tape: AnswerTape | undefined;
  readonly home: string;

  constructor(opts: { home?: string; chat?: (o: ChatOptions) => Promise<string>; feedPort?: number | null } = {}) {
    super();
    loadEnv();
    this.home = opts.home ?? maltaHome();
    this.log = new DecisionLog(join(this.home, "runs", new Date().toISOString().replace(/[:.]/g, "-"), "decisions.jsonl"));
    this.chat = opts.chat;
    this.feedPort = opts.feedPort === undefined ? FEED_PORT : opts.feedPort;
  }
  private readonly feedPort: number | null;

  /** Local mainnet fork with Malta deployed and seeded like the real pool. */
  async initFork(): Promise<SavedDeployment> {
    const w = await buildWorld();
    this.world = w;
    this.deployment = w.d;
    this.rpcUrl = w.fork.url;
    this.fork = true;
    this.manager = w.manager;
    this.agentClient = w.agent;
    const saved: SavedDeployment = { ...w.d, rpcUrl: w.fork.url, startBlock: w.d.startBlock.toString(), fork: true };
    saveDeployment(saved, this.home);
    return saved;
  }

  /** An existing deployment (from .malta/deployment.json) on any RPC. Keys from .env. */
  initRpc(rpcUrl?: string): SavedDeployment {
    const saved = loadDeployment(this.home);
    if (!saved) throw new Error("no .malta/deployment.json: run /init fork first or deploy with contracts/script/Deploy.s.sol");
    this.rpcUrl = rpcUrl ?? saved.rpcUrl;
    this.deployment = { ...saved, startBlock: BigInt(saved.startBlock) };
    this.fork = saved.fork;
    const mk = (envKey: string, fallback?: Hex) => {
      const k = (process.env[envKey] as Hex | undefined) ?? fallback;
      return new Malta({
        rpcUrl: this.rpcUrl,
        deployment: this.deployment!,
        account: k ? privateKeyToAccount(k) : undefined,
        startBlock: this.deployment!.startBlock,
      });
    };
    this.manager = mk("MALTA_MANAGER_KEY", saved.fork ? ANVIL_KEYS[1] : undefined);
    this.agentClient = mk("MALTA_AGENT_KEY", saved.fork ? ANVIL_KEYS[3] : undefined);
    return saved;
  }

  requireReady(): { manager: Malta; agentClient: Malta; d: Deployment & { startBlock: bigint } } {
    if (!this.manager || !this.agentClient || !this.deployment) throw new Error("not set up: run /init fork (or /init rpc)");
    return { manager: this.manager, agentClient: this.agentClient, d: this.deployment };
  }

  requireVault(): Address {
    if (!this.vault) throw new Error("no vault: run /vault new <safe|balanced|aggressive>");
    return this.vault;
  }

  /** Builds (or rebuilds) the agent from the strategy. */
  async ensureAgent(strategyText?: string): Promise<Agent> {
    const vault = this.requireVault();
    const { agentClient } = this.requireReady();
    if (strategyText !== undefined || !this.strategy) {
      this.strategy = parseStrategy(strategyText ?? `vault: "${vault}"\nghosts: [${this.ghosts.join(", ")}]\n`);
      if (this.strategy.vault.toLowerCase() !== vault.toLowerCase()) this.vault = this.strategy.vault as Address;
      this.ghosts = this.strategy.ghosts.map((g) => BigInt(g));
      this.agent = null;
    }
    if (!this.agent) {
      this.agent = new Agent({ malta: agentClient, strategy: this.strategy, log: this.log, feed: this.feed ?? undefined, chat: this.chat, tape: this.tape });
      await this.agent.init();
    }
    return this.agent;
  }

  /** Starts the localhost feed for Malta Watch (idempotent). */
  async startFeed(): Promise<number | null> {
    if (this.feed || this.feedPort === null) return this.feedPort;
    const feed = new Feed("127.0.0.1", this.feedPort, () => ({
      type: "hello",
      vault: this.vault ?? "",
      history: this.log.tail(200),
      deployment: this.deployment ? { ...this.deployment, startBlock: this.deployment.startBlock.toString(), rpcUrl: this.rpcUrl } : null,
    }));
    try {
      await feed.start();
      this.feed = feed;
    } catch {
      return null; // port in use: run without a feed
    }
    return this.feedPort;
  }

  record(r: DecisionRecord) {
    this.emit("decision", r);
  }

  /** True while /replay is running in the background. */
  replaying = false;

  /**
   * Live data for the dashboard panels, read from the chain: vault state, rules and the hook's fee
   * heatmap around the price. Null parts mean "not available yet".
   */
  async snapshot(): Promise<Snapshot> {
    const wallet = await this.wallet().catch(() => null);
    if (!this.agentClient || !this.vault) return { state: null, heat: null, wallet };
    const c = this.agentClient;
    try {
      const state = await c.brainState(this.vault, this.ghosts);
      const width = await c.bucketWidth(state.pool.id);
      const center = Math.floor(state.pool.spotTick / width);
      const from = center - 40;
      const b = await c.bucketTotals(state.pool.id, from, center + 40);
      // Fee in USDC units + WETH converted at ~1e12 raw ratio is enough for a relative picture.
      const values = b.map((x) => Number(x.fee0) + Number(x.fee1) / 1e12);
      if (wallet && wallet.totalShares > 0n) wallet.myValue = (state.navValue * wallet.shares) / wallet.totalShares;
      return { state, heat: { from, width, values, center }, wallet };
    } catch {
      return { state: null, heat: null, wallet };
    }
  }

  /** Your wallet: token balances and your share of the vault. */
  async wallet(): Promise<Wallet | null> {
    const m = this.manager;
    if (!m?.wallet) return null;
    const me = m.wallet.account.address;
    const [usdc, weth] = await Promise.all([m.balance(MAINNET.usdc, me), m.balance(MAINNET.weth, me)]);
    let shares = 0n;
    let totalShares = 0n;
    if (this.vault) {
      [shares, totalShares] = await Promise.all([
        m.shares(this.vault, me),
        m.public.readContract({ address: this.vault, abi: maltaVaultAbi, functionName: "totalSupply" }) as Promise<bigint>,
      ]);
    }
    return { address: me, usdc, weth, shares, totalShares, myValue: 0n };
  }

  fixture() {
    return loadFixture();
  }

  async setAgentKey(): Promise<void> {
    const { manager, agentClient } = this.requireReady();
    const vault = this.requireVault();
    const hash = await manager.wallet!.writeContract({
      address: vault,
      abi: maltaVaultAbi,
      functionName: "setAgent",
      args: [agentClient.wallet!.account.address],
    });
    await manager.public.waitForTransactionReceipt({ hash });
  }

  async close() {
    this.stopLoop?.();
    await this.feed?.stop();
    await this.world?.fork.stop();
  }
}
