import {
  createPublicClient,
  createWalletClient,
  http,
  maxUint256,
  type Account,
  type Address,
  type Chain,
  type Hex,
  type PublicClient,
  type Transport,
  type WalletClient,
} from "viem";
import { mainnet } from "viem/chains";
import { MAINNET } from "./constants.js";
import { maltaHookAbi, maltaRegistryAbi, maltaRouterAbi, maltaVaultAbi, maltaVaultBytecode } from "./generated/index.js";
import { diffBps, poolId, wadToBps } from "./math.js";
import { erc20Abi, stateViewAbi } from "./stateView.js";
import {
  ManagerState,
  Reason,
  VaultState,
  type BrainState,
  type BucketTotals,
  type Deployment,
  type GhostInfo,
  type ManagerStateName,
  type Move,
  type PoolKey,
  type ReasonName,
  type Rules,
  type VaultStateName,
} from "./types.js";

export interface MaltaOptions {
  rpcUrl: string;
  deployment: Deployment;
  account?: Account;
  chain?: Chain;
  /** First block to scan for Malta events (the deploy block). */
  startBlock?: bigint;
  /** Receipt/block polling in ms (default 50 on a local fork, 4000 otherwise). */
  pollingInterval?: number;
  /** Optional private RPC (e.g. Flashbots Protect) used only to send transactions. */
  sendRpcUrl?: string;
}

/** Typed access to every Malta contract (docs/design/build-plan.md, phase 6). */
export class Malta {
  readonly public: PublicClient<Transport, Chain>;
  readonly wallet: WalletClient<Transport, Chain, Account> | null;
  readonly d: Deployment;
  readonly startBlock: bigint;

  constructor(opts: MaltaOptions) {
    const chain = opts.chain ?? mainnet;
    const local = /127\.0\.0\.1|localhost/.test(opts.rpcUrl);
    const pollingInterval = opts.pollingInterval ?? (local ? 50 : 4000);
    this.public = createPublicClient({ chain, pollingInterval, transport: http(opts.rpcUrl) }) as PublicClient<
      Transport,
      Chain
    >;
    this.wallet = opts.account
      ? (createWalletClient({ chain, transport: http(opts.sendRpcUrl ?? opts.rpcUrl), account: opts.account }) as WalletClient<
          Transport,
          Chain,
          Account
        >)
      : null;
    this.d = opts.deployment;
    this.startBlock = opts.startBlock ?? 0n;
  }

  // ---------------- pool ----------------

  async slot0(id: Hex): Promise<{ sqrtPriceX96: bigint; tick: number; lpFee: number }> {
    const [sqrtPriceX96, tick, , lpFee] = await this.public.readContract({
      address: MAINNET.stateView,
      abi: stateViewAbi,
      functionName: "getSlot0",
      args: [id],
    });
    return { sqrtPriceX96, tick, lpFee };
  }

  async twapTick(id: Hex): Promise<number | null> {
    try {
      return await this.public.readContract({ address: this.d.hook, abi: maltaHookAbi, functionName: "twapTick", args: [id] });
    } catch {
      return null; // not enough history yet
    }
  }

  async bucketWidth(id: Hex): Promise<number> {
    const [registered, width] = await this.public.readContract({
      address: this.d.hook,
      abi: maltaHookAbi,
      functionName: "poolConfig",
      args: [id],
    });
    if (!registered) throw new Error(`pool ${id} is not a Malta pool`);
    return width;
  }

  async bucketTotals(id: Hex, from: number, to: number): Promise<BucketTotals[]> {
    const r = await this.public.readContract({
      address: this.d.hook,
      abi: maltaHookAbi,
      functionName: "bucketTotals",
      args: [id, from, to],
    });
    return r.map((b) => ({ ...b }));
  }

  // ---------------- ghosts ----------------

  async createGhost(key: PoolKey, lower: number, upper: number, liquidity: bigint): Promise<bigint> {
    const w = this.requireWallet();
    const { result, request } = await this.public.simulateContract({
      account: w.account,
      address: this.d.hook,
      abi: maltaHookAbi,
      functionName: "createGhost",
      args: [key, lower, upper, liquidity],
    });
    await this.send(request);
    return result;
  }

  /** Ghost record plus the start totals from its GhostCreated event. */
  async ghost(id: bigint): Promise<GhostInfo> {
    const g = await this.public.readContract({ address: this.d.hook, abi: maltaHookAbi, functionName: "getGhost", args: [id] });
    const active = await this.public.readContract({
      address: this.d.hook,
      abi: maltaHookAbi,
      functionName: "isGhostActive",
      args: [id],
    });
    const logs = await this.public.getContractEvents({
      address: this.d.hook,
      abi: maltaHookAbi,
      eventName: "GhostCreated",
      args: { ghostId: id },
      fromBlock: this.startBlock,
    });
    const startTotals = (logs[0]?.args.startTotals ?? []).map((b) => ({ ...b }));
    return {
      id,
      poolId: g.poolId,
      tickLower: g.tickLower,
      tickUpper: g.tickUpper,
      liquidity: g.liquidity,
      start: g.start,
      expiry: g.expiry,
      active,
      startTotals,
    };
  }

  async ghostIds(owner: Address): Promise<bigint[]> {
    return [
      ...(await this.public.readContract({ address: this.d.hook, abi: maltaHookAbi, functionName: "ghostIdsOf", args: [owner] })),
    ];
  }

  async ghostScore(id: bigint, startTotals?: BucketTotals[]) {
    const totals = startTotals ?? (await this.ghost(id)).startTotals;
    return this.public.readContract({ address: this.d.hook, abi: maltaHookAbi, functionName: "ghostScore", args: [id, totals] });
  }

  // ---------------- registry ----------------

  async register(metadataURI: string) {
    return this.write(this.d.registry, maltaRegistryAbi, "register", [metadataURI]);
  }

  async bond(amount: bigint) {
    const usdc = (await this.public.readContract({
      address: this.d.registry,
      abi: maltaRegistryAbi,
      functionName: "bondToken",
    })) as Address;
    await this.approve(usdc, this.d.registry, amount);
    return this.write(this.d.registry, maltaRegistryAbi, "bond", [amount]);
  }

  async qualify(manager: Address, ghostIds: bigint[]) {
    const starts = await Promise.all(ghostIds.map(async (g) => (await this.ghost(g)).startTotals));
    return this.write(this.d.registry, maltaRegistryAbi, "qualify", [manager, ghostIds, starts]);
  }

  async manager(account: Address): Promise<{ state: ManagerStateName; bond: bigint; vaults: Address[] }> {
    const [s, bond, , vaults] = await this.public.readContract({
      address: this.d.registry,
      abi: maltaRegistryAbi,
      functionName: "managerOf",
      args: [account],
    });
    return { state: ManagerState[s] ?? "None", bond, vaults: [...vaults] };
  }

  async openVault(p: {
    name: string;
    symbol: string;
    pools: PoolKey[];
    rules: Rules;
    tickLower: number;
    tickUpper: number;
    perfFeeBps: number;
  }): Promise<Address> {
    const w = this.requireWallet();
    const { result, request } = await this.public.simulateContract({
      account: w.account,
      address: this.d.registry,
      abi: maltaRegistryAbi,
      functionName: "openVault",
      args: [maltaVaultBytecode, p],
    });
    await this.send(request);
    return result;
  }

  async closeEpoch(vault: Address) {
    return this.write(this.d.registry, maltaRegistryAbi, "closeEpoch", [vault]);
  }

  // ---------------- vault ----------------

  async vaultState(vault: Address): Promise<VaultStateName> {
    const s = await this.readVault(vault, "state");
    return VaultState[s as number] ?? "Active";
  }

  async rules(vault: Address): Promise<Rules> {
    return (await this.readVault(vault, "getRules")) as Rules;
  }

  async position(vault: Address) {
    const [pool, tickLower, tickUpper, liquidity] = (await this.readVault(vault, "position")) as readonly [
      number,
      number,
      number,
      bigint,
    ];
    return { pool, tickLower, tickUpper, liquidity };
  }

  async pools(vault: Address): Promise<PoolKey[]> {
    const n = (await this.readVault(vault, "poolCount")) as bigint;
    const out: PoolKey[] = [];
    for (let i = 0n; i < n; i++) out.push((await this.readVault(vault, "poolKey", [i])) as PoolKey);
    return out;
  }

  async navAndHold(vault: Address): Promise<{ nav: bigint; hold: bigint } | null> {
    try {
      const [nav, hold] = (await this.readVault(vault, "navAndHold")) as readonly [bigint, bigint];
      return { nav, hold };
    } catch {
      return null;
    }
  }

  async preview(vault: Address, move: Move): Promise<ReasonName> {
    const r = (await this.readVault(vault, "preview", [move])) as number;
    return Reason[r] ?? "BadParams";
  }

  async propose(vault: Address, move: Move): Promise<Hex> {
    return this.write(vault, maltaVaultAbi, "propose", [move]);
  }

  async deposit(vault: Address, amount0Max: bigint, amount1Max: bigint): Promise<{ shares: bigint; hash: Hex }> {
    const [c0, c1] = (await Promise.all([this.readVault(vault, "currency0"), this.readVault(vault, "currency1")])) as [
      Address,
      Address,
    ];
    const shares = (await this.readVault(vault, "previewShares", [amount0Max, amount1Max])) as bigint;
    if (shares === 0n) throw new Error("amounts too small for one share");
    await this.approve(c0, vault, amount0Max);
    await this.approve(c1, vault, amount1Max);
    const deadline = (await this.public.getBlock()).timestamp + 600n;
    const hash = await this.write(vault, maltaVaultAbi, "deposit", [shares, amount0Max, amount1Max, deadline]);
    return { shares, hash };
  }

  async withdraw(vault: Address, shares: bigint): Promise<Hex> {
    const deadline = (await this.public.getBlock()).timestamp + 600n;
    return this.write(vault, maltaVaultAbi, "withdraw", [shares, 0n, 0n, deadline]);
  }

  async shares(vault: Address, owner: Address): Promise<bigint> {
    return (await this.readVault(vault, "balanceOf", [owner])) as bigint;
  }

  async switchVault(from: Address, to: Address, shares: bigint, minShares: bigint): Promise<Hex> {
    await this.approve(from, this.d.router, shares);
    const deadline = (await this.public.getBlock()).timestamp + 600n;
    return this.write(this.d.router, maltaRouterAbi, "switchVault", [from, to, shares, minShares, deadline]);
  }

  /** One read of everything a brain needs (docs/design/brains.md). */
  async brainState(vault: Address, ghostIds: bigint[] = []): Promise<BrainState> {
    const block = await this.public.getBlock();
    const [state, rules, pos, pools, nh, lastMoveAt, moves] = await Promise.all([
      this.vaultState(vault),
      this.rules(vault),
      this.position(vault),
      this.pools(vault),
      this.navAndHold(vault),
      this.readVault(vault, "lastMoveAt") as Promise<number>,
      this.readVault(vault, "movesInWindow") as Promise<number>,
    ]);
    const key = pools[pos.pool];
    if (!key) throw new Error("vault has no pool");
    const id = poolId(key);
    const [s0, twap] = await Promise.all([this.slot0(id), this.twapTick(id)]);
    const ghosts = [];
    for (const g of ghostIds) {
      try {
        const info = await this.ghost(g);
        const sc = await this.ghostScore(g, info.startTotals);
        ghosts.push({
          id: g,
          lower: info.tickLower,
          upper: info.tickUpper,
          scoreBps: wadToBps(sc.score),
          ageSec: Number(block.timestamp) - info.start,
        });
      } catch {
        // skip unscorable ghosts (no TWAP yet, unknown id)
      }
    }
    const nav = nh?.nav ?? 0n;
    const hold = nh?.hold ?? 0n;
    return {
      block: block.number,
      time: Number(block.timestamp),
      vault,
      vaultState: state,
      pool: { index: pos.pool, id, spotTick: s0.tick, twapTick: twap, tickSpacing: key.tickSpacing },
      position: {
        lower: pos.tickLower,
        upper: pos.tickUpper,
        liquidity: pos.liquidity,
        inRange: pos.liquidity > 0n && s0.tick >= pos.tickLower && s0.tick < pos.tickUpper,
      },
      navValue: nav,
      holdValue: hold,
      vsHoldBps: diffBps(nav, hold),
      ghosts,
      rules,
      lastMoveAt,
      movesInWindow: moves,
      poolCount: pools.length,
    };
  }

  // ---------------- helpers ----------------

  async approve(token: Address, spender: Address, amount: bigint) {
    const w = this.requireWallet();
    void amount;
    const { request } = await this.public.simulateContract({
      account: w.account,
      address: token,
      abi: erc20Abi,
      functionName: "approve",
      args: [spender, maxUint256],
    });
    await this.send(request);
  }

  async balance(token: Address, owner: Address): Promise<bigint> {
    return this.public.readContract({ address: token, abi: erc20Abi, functionName: "balanceOf", args: [owner] });
  }

  private readVault(vault: Address, functionName: string, args: readonly unknown[] = []) {
    return this.public.readContract({ address: vault, abi: maltaVaultAbi, functionName: functionName as never, args: args as never });
  }

  private async write(address: Address, abi: readonly unknown[], functionName: string, args: readonly unknown[]): Promise<Hex> {
    const w = this.requireWallet();
    const { request } = await this.public.simulateContract({
      account: w.account,
      address,
      abi: abi as never,
      functionName: functionName as never,
      args: args as never,
    });
    return this.send(request);
  }

  private async send(request: unknown): Promise<Hex> {
    const w = this.requireWallet();
    const hash = await w.writeContract(request as never);
    const receipt = await this.public.waitForTransactionReceipt({ hash });
    if (receipt.status !== "success") throw new Error(`tx ${hash} reverted`);
    return hash;
  }

  private requireWallet(): WalletClient<Transport, Chain, Account> {
    if (!this.wallet) throw new Error("this action needs a wallet (account)");
    return this.wallet;
  }
}
