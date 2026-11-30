import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { DEFAULT_FAST_MODEL, DEFAULT_SLOW_MODEL, chat as orChat, explain, extractJson } from "@malta/brain";
import { Kind, alignDown, emptyMove, poolId, rulePreset, type Move } from "@malta/sdk";
import { ANVIL_KEYS, advance, replay } from "@malta/sim";
import { formatUnits, type Address } from "viem";
import { WATCH_PORT, type Session } from "./session.js";

export interface Output {
  lines: string[];
  data?: unknown;
  /** Set when the command needs a "y" before it sends a transaction. */
  confirm?: { prompt: string; run: () => Promise<Output> };
}

const out = (lines: string[] | string, data?: unknown): Output => ({ lines: Array.isArray(lines) ? lines : [lines], data });

export const HELP: [string, string][] = [
  ["/start <preset> <range%> <usdc> <weth> <brain> <conf>", "fork + vault + deposit in one go (the Start button)"],
  ["/init fork", "start a local mainnet fork with Malta deployed"],
  ["/init rpc [url]", "use .malta/deployment.json on an RPC (keys from .env)"],
  ["/vault new <preset> [halfWidth]", "open a vault (safe | balanced | aggressive)"],
  ["/vault use <address>", "work with an existing vault"],
  ["/deposit <usdc> <weth>", "deposit into the vault"],
  ["/withdraw [all|shares]", "withdraw from the vault"],
  ["/ghost add <lower> <upper> [L]", "start a ghost (shadow position)"],
  ["/ghosts", "list ghosts and scores"],
  ["/score", "vault vs hold, range, price"],
  ["/rules", "show the vault rules"],
  ["/brain <rules|fast|llm>", "switch the live brain"],
  ["/run [malta.yaml]", "start the agent on every block"],
  ["/tick", "one agent decision now"],
  ["/pause | /resume", "pause or resume the agent"],
  ["/move <hold|exit|resize bps|shift lo up|migrate pool lo up>", "manual move (preview, then y)"],
  ["/replay [n] [price|amount] [pauseMs]", "replay n real swaps; agent decides every block"],
  ["/confidence <0..1>", "fast brain acts only at or above this confidence"],
  ["/epoch close", "close the vault epoch (pay or slash)"],
  ["/explain <question>", "ask why (also: just type a question)"],
  ["/watch", "Malta Watch address"],
  ["/export [file]", "decision log as CSV"],
  ["/status", "where things stand"],
  ["/help", "this list"],
];

/** Runs one slash command. Shared by the interactive app and one-shot mode. */
export async function run(s: Session, input: string): Promise<Output> {
  const [cmd, ...args] = input.trim().split(/\s+/);
  switch (cmd) {
    case "/help":
      return out(HELP.map(([c, d]) => `${c.padEnd(46)} ${d}`));
    case "/init":
      return init(s, args);
    case "/start":
      return start(s, args);
    case "/vault":
      return vault(s, args);
    case "/deposit":
      return deposit(s, args);
    case "/withdraw":
      return withdraw(s, args);
    case "/ghost":
      return ghostAdd(s, args);
    case "/ghosts":
      return ghosts(s);
    case "/score":
      return score(s);
    case "/rules":
      return rules(s);
    case "/brain":
      return brain(s, args);
    case "/run":
      return runAgent(s, args);
    case "/tick":
      return tick(s);
    case "/pause":
    case "/resume": {
      const a = await s.ensureAgent();
      a.paused = cmd === "/pause";
      return out(a.paused ? "agent paused (the vault and its rules keep working)" : "agent running");
    }
    case "/move":
      return move(s, args);
    case "/replay":
      return replayCmd(s, args);
    case "/confidence": {
      const v = Number(args[0]);
      if (!Number.isFinite(v) || v < 0 || v > 1) return out("usage: /confidence <0..1>");
      await s.ensureAgent();
      s.strategy!.fast.min_confidence = v;
      return out(`fast brain acts at confidence >= ${v.toFixed(2)}, below that it abstains`);
    }
    case "/epoch":
      return epoch(s, args);
    case "/explain":
      return explainCmd(s, args.join(" "));
    case "/watch":
      return out(`Malta Watch: http://127.0.0.1:${WATCH_PORT}  (feed ws://127.0.0.1:7457)  run: npm run watch`);
    case "/export":
      return exportCsv(s, args[0]);
    case "/status":
      return status(s);
    default:
      if (cmd?.startsWith("/")) return out(`unknown command ${cmd} (try /help)`);
      return chatText(s, input);
  }
}

async function init(s: Session, args: string[]): Promise<Output> {
  if (args[0] === "fork") {
    const d = await s.initFork();
    await s.startFeed();
    return out(
      [
        `mainnet fork at block ${s.world!.fork.forkBlock} on ${d.rpcUrl}`,
        `hook ${d.hook}`,
        `registry ${d.registry}`,
        `router ${d.router}`,
        `pools USDC/WETH 0.05% and 0.30%, seeded with the real pool's liquidity`,
        "next: /vault new balanced",
      ],
      d,
    );
  }
  if (args[0] === "rpc") {
    const d = s.initRpc(args[1]);
    await s.startFeed();
    return out([`using deployment on ${s.rpcUrl}`, `registry ${d.registry}`], d);
  }
  return out("usage: /init fork | /init rpc [url]");
}

async function vault(s: Session, args: string[]): Promise<Output> {
  const { manager, d } = s.requireReady();
  if (args[0] === "use" && args[1]) {
    s.vault = args[1] as Address;
    s.strategy = null;
    s.agent = null;
    return out(`vault ${s.vault}`);
  }
  if (args[0] !== "new") return out("usage: /vault new <safe|balanced|aggressive> [halfWidth] | /vault use <address>");
  const preset = (args[1] ?? "balanced") as "safe" | "balanced" | "aggressive";
  if (!["safe", "balanced", "aggressive"].includes(preset)) return out("preset must be safe, balanced or aggressive");
  const rules = rulePreset(preset, true);
  const me = manager.wallet!.account.address;
  const lines: string[] = [];
  let m = await manager.manager(me);
  if (m.state === "None") {
    await manager.register("ipfs://malta-cli");
    await manager.bond(10_000n * 10n ** 6n);
    lines.push("registered as manager, bonded 10,000 USDC");
    m = await manager.manager(me);
  }
  const pool = d.pools[0]!;
  const tick = (await manager.slot0(poolId(pool))).tick;
  const center = alignDown(tick, 600);
  if (m.state === "Shadow") {
    const g = await manager.createGhost(pool, center - 600, center + 600, 10n ** 15n);
    s.ghosts.push(g);
    lines.push(`ghost #${g} on ${center - 600}..${center + 600}`);
    if (!s.fork) return out([...lines, "qualify after 3 days of shadow score: /vault new again then"]);
    await advance(s.rpcUrl, 3 * 86_400 + 60);
    await manager.qualify(me, [g]);
    lines.push("fork: fast-forwarded 3 days, qualified on shadow score");
  }
  // Half width in ticks, kept inside what the rules allow (and a multiple of 60 after aligning).
  const wanted = Number(args[2] ?? Math.max(rules.minWidth, Math.min(rules.maxWidth, 2400)) / 2);
  const half = Math.max(Math.ceil(rules.minWidth / 2 / 60) * 60, Math.min(Math.floor(rules.maxWidth / 2 / 60) * 60, wanted));
  if (half !== wanted) lines.push(`range set to ±${half} ticks (the ${preset} rules allow ${rules.minWidth}..${rules.maxWidth} ticks wide)`);
  const lower = alignDown(center - half, 60);
  const upper = alignDown(center + half, 60);
  s.vault = await manager.openVault({
    name: `Malta ${preset}`,
    symbol: "mMALTA",
    pools: d.pools,
    rules,
    tickLower: lower,
    tickUpper: upper,
    perfFeeBps: 1000,
  });
  s.strategy = null;
  s.agent = null;
  await s.setAgentKey();
  lines.push(`vault ${s.vault} (${preset}) range ${lower}..${upper}, agent key set (propose only)`, "next: /deposit 20000 10  then /run");
  return out(lines, { vault: s.vault, lower, upper });
}

async function deposit(s: Session, args: string[]): Promise<Output> {
  const { manager } = s.requireReady();
  const v = s.requireVault();
  const usdc = BigInt(Math.round(Number(args[0] ?? "20000") * 1e6));
  const weth = BigInt(Math.round(Number(args[1] ?? "10") * 1e6)) * 10n ** 12n;
  const r = await manager.deposit(v, usdc, weth);
  return out(`deposited, ${r.shares} shares minted (tx ${r.hash.slice(0, 10)}…)`, { shares: r.shares.toString(), tx: r.hash });
}

async function withdraw(s: Session, args: string[]): Promise<Output> {
  const { manager } = s.requireReady();
  const v = s.requireVault();
  const mine = await manager.shares(v, manager.wallet!.account.address);
  const shares = !args[0] || args[0] === "all" ? mine : BigInt(args[0]);
  if (shares === 0n) return out("no shares to withdraw");
  return {
    lines: [`withdraw ${shares === mine ? "all your" : String(shares)} shares from the vault?`],
    confirm: {
      prompt: "withdraw? (y/n)",
      run: async () => {
        const tx = await manager.withdraw(v, shares);
        return out(`withdrew ${shares} shares (tx ${tx.slice(0, 10)}…)`, { tx });
      },
    },
  };
}

/**
 * Setup in one go (the setup screen's Start button): fork, vault with the chosen rules and a range
 * of ±pct around today's price, deposit, brain and confidence.
 * usage: /start <preset> <rangePct> <usdc> <weth> <brain> <minConfidence>
 */
async function start(s: Session, args: string[]): Promise<Output> {
  const [preset = "balanced", pctRaw = "10", usdc = "20000", weth = "10", brainName = "fast", conf = "0.8"] = args;
  const lines: string[] = [];
  if (!s.world && !s.deployment) lines.push(...(await init(s, ["fork"])).lines.slice(0, 1));
  const pct = Math.max(1, Math.min(50, Number(pctRaw)));
  const halfTicks = Math.round(Math.log(1 + pct / 100) / Math.log(1.0001));
  const v = await vault(s, ["new", preset, String(halfTicks)]);
  lines.push(...v.lines.filter((l) => !l.startsWith("next:")));
  lines.push(...(await deposit(s, [usdc, weth])).lines);
  lines.push(...(await brain(s, [brainName])).lines);
  const c = await run(s, `/confidence ${conf}`);
  lines.push(...c.lines);
  const play = args[6] === "play";
  lines.push(play ? "ready. Playing real swaps now: watch the charts." : "ready. Press Play real swaps, or start the Auto-pilot.");
  return out(lines, { ...(v.data as object), play });
}

async function ghostAdd(s: Session, args: string[]): Promise<Output> {
  if (args[0] !== "add" || args.length < 3) return out("usage: /ghost add <lower> <upper> [liquidity]");
  const { manager, d } = s.requireReady();
  const g = await manager.createGhost(d.pools[0]!, Number(args[1]), Number(args[2]), BigInt(args[3] ?? 10n ** 15n));
  s.ghosts.push(g);
  // Keep the user's brain and confidence: only add the ghost and rebuild the agent around it.
  if (s.strategy) s.strategy.ghosts = s.ghosts.map((x) => x.toString());
  s.agent = null;
  return out(`ghost #${g} created`, { id: g.toString() });
}

async function ghosts(s: Session): Promise<Output> {
  const { manager } = s.requireReady();
  const ids = await manager.ghostIds(manager.wallet!.account.address);
  const all = [...new Set([...ids, ...s.ghosts])];
  const rows: string[] = [];
  const data = [];
  for (const id of all) {
    const g = await manager.ghost(id);
    let sc = "n/a";
    try {
      const r = await manager.ghostScore(id, g.startTotals);
      sc = `${(Number(r.score) / 1e16).toFixed(3)}%`;
    } catch {
      /* no TWAP yet */
    }
    rows.push(`#${id}  ${g.tickLower}..${g.tickUpper}  score ${sc}  ${g.active ? "active" : "expired"}`);
    data.push({ id: id.toString(), lower: g.tickLower, upper: g.tickUpper, score: sc, active: g.active });
  }
  return out(rows.length ? rows : "no ghosts", data);
}

async function score(s: Session): Promise<Output> {
  const { agentClient } = s.requireReady();
  const v = s.requireVault();
  const st = await agentClient.brainState(v, s.ghosts);
  const usd = (x: bigint) => formatUnits(x, 18);
  return out(
    [
      `price tick ${st.pool.spotTick} (TWAP ${st.pool.twapTick ?? "n/a"}), pool ${st.pool.index}`,
      `range ${st.position.lower}..${st.position.upper} ${st.position.inRange ? "IN" : "OUT"} of range`,
      `NAV ${usd(st.navValue)} WETH vs hold ${usd(st.holdValue)} WETH (${(st.vsHoldBps / 100).toFixed(2)}%)`,
      `state ${st.vaultState}, moves today ${st.movesInWindow}/${st.rules.maxMovesPerDay}`,
    ],
    JSON.parse(JSON.stringify(st, (_k, x) => (typeof x === "bigint" ? x.toString() : x))),
  );
}

async function rules(s: Session): Promise<Output> {
  const { agentClient } = s.requireReady();
  const r = await agentClient.rules(s.requireVault());
  return out(
    [
      `cooldown ${r.cooldown / 3600}h, max ${r.maxMovesPerDay} moves/day`,
      `width ${r.minWidth}..${r.maxWidth} ticks, slippage ${r.maxSlippageTicks} ticks, TWAP deviation ${r.maxTwapDeviation}`,
      `stop-loss at -${r.maxLossVsHoldBps / 100}% vs hold, safe token ${r.safeIsToken0 ? "USDC" : "WETH"}`,
    ],
    r,
  );
}

async function brain(s: Session, args: string[]): Promise<Output> {
  const b = args[0] as "rules" | "fast" | "llm";
  if (!["rules", "fast", "llm"].includes(b)) return out("usage: /brain <rules|fast|llm>");
  const a = await s.ensureAgent();
  a.setBrain(b);
  return out(`brain: ${b}${b === "fast" ? ` (${s.strategy!.fast.model}, fallback ${s.strategy!.fallback})` : ""}`);
}

async function runAgent(s: Session, args: string[]): Promise<Output> {
  const a = await s.ensureAgent(args[0] ? readFileSync(args[0], "utf8") : undefined);
  s.stopLoop?.();
  s.stopLoop = a.run();
  return out(`agent running on every block (brain ${s.strategy!.brain}). /pause to stop sending.`);
}

async function tick(s: Session): Promise<Output> {
  const a = await s.ensureAgent();
  const r = await a.tick();
  if (!r) return out("busy");
  s.record(r);
  return out(`${r.brain} ${r.choice} -> ${r.verdict}${r.code ? ` (${r.code})` : ""}`, r);
}

export function parseMove(args: string[]): Move | string {
  const k = args[0];
  switch (k) {
    case "hold":
      return emptyMove(Kind.Hold);
    case "exit":
      return emptyMove(Kind.Exit);
    case "resize":
      if (!args[1]) return "usage: /move resize <bps, -10000..10000>";
      return { ...emptyMove(Kind.Resize), resizeBps: Number(args[1]) };
    case "shift":
      if (args.length < 3) return "usage: /move shift <lower> <upper>";
      return { ...emptyMove(Kind.Shift), tickLower: Number(args[1]), tickUpper: Number(args[2]) };
    case "migrate":
      if (args.length < 4) return "usage: /move migrate <pool> <lower> <upper>";
      return { ...emptyMove(Kind.Migrate), targetPool: BigInt(args[1]!), tickLower: Number(args[2]), tickUpper: Number(args[3]) };
    default:
      return "usage: /move <hold|exit|resize bps|shift lo up|migrate pool lo up>";
  }
}

async function move(s: Session, args: string[]): Promise<Output> {
  const m = parseMove(args);
  if (typeof m === "string") return out(m);
  const { agentClient } = s.requireReady();
  const v = s.requireVault();
  const verdict = await agentClient.preview(v, m);
  if (verdict !== "Ok") return out(`vault would refuse: ${verdict}`, { verdict });
  return {
    lines: [`vault check: Ok. Send ${args.join(" ")}?`],
    data: { verdict },
    confirm: {
      prompt: "send it? (y/n)",
      run: async () => {
        const a = await s.ensureAgent();
        const r = await a.manual(m, `manual: ${args.join(" ")}`);
        s.record(r);
        return out(`${r.choice} -> ${r.verdict}${r.tx ? ` (tx ${r.tx.slice(0, 10)}…)` : ""}${r.code ? ` ${r.code}` : ""}`, r);
      },
    },
  };
}

async function replayCmd(s: Session, args: string[]): Promise<Output> {
  if (!s.world) return out("/replay needs a fork: /init fork");
  const a = await s.ensureAgent();
  const n = Number(args[0] ?? 175);
  const mode = (args[1] ?? "price") as "price" | "amount";
  const w = s.world;
  const pauseMs = Number(args[2] ?? 0);
  if (s.replaying) return out("a replay is already running");
  const counts: Record<string, number> = {};
  s.replaying = true;
  let steps;
  try {
    steps = await replay(w.fx, {
      url: w.fork.url,
      key: ANVIL_KEYS[0],
      swapRouter: w.routers.swap,
      pool: w.d.pools[0]!,
      count: n,
      mode,
      pauseMs: Number.isFinite(pauseMs) ? pauseMs : 0,
      onBlock: async () => {
        const r = await a.tick();
        if (r) {
          counts[`${r.choice}:${r.verdict}`] = (counts[`${r.choice}:${r.verdict}`] ?? 0) + 1;
          s.record(r);
        }
      },
    });
  } finally {
    s.replaying = false;
  }
  return out([`replayed ${steps.length} real swaps (${mode} mode)`, ...Object.entries(counts).map(([k, v]) => `  ${k} x${v}`)], counts);
}

async function epoch(s: Session, args: string[]): Promise<Output> {
  if (args[0] !== "close") return out("usage: /epoch close");
  const { manager } = s.requireReady();
  const v = s.requireVault();
  if (s.fork) await advance(s.rpcUrl, 7 * 86_400 + 60);
  const tx = await manager.closeEpoch(v);
  const fee = await manager.shares(v, manager.wallet!.account.address);
  return out([`${s.fork ? "fork: fast-forwarded 7 days. " : ""}epoch closed (tx ${tx.slice(0, 10)}…)`, `manager shares now ${fee}`], { tx });
}

async function explainCmd(s: Session, q: string): Promise<Output> {
  if (!q) return out("usage: /explain <question>");
  let stateText = "no vault yet";
  if (s.vault && s.agentClient) stateText = (await score(s)).lines.join("\n");
  const text = await explain(q, s.log.raw(50), stateText, { model: s.strategy?.llm.model ?? DEFAULT_SLOW_MODEL, chat: s.chat });
  return out(text.split("\n"));
}

/** Allowed commands the chat may propose. Anything else is answered read-only. */
const CHAT_ACTIONS = /^\/(move (hold|exit|resize -?\d+|shift -?\d+ -?\d+|migrate \d+ -?\d+ -?\d+)|pause|resume|brain (rules|fast|llm))$/;

async function chatText(s: Session, text: string): Promise<Output> {
  if (!/\b(move|shift|exit|leave|sell|shrink|resize|migrate|pause|resume|stop)\b/i.test(text)) return explainCmd(s, text);
  const call = s.chat ?? orChat;
  const reply = await call({
    model: s.strategy?.fast.model ?? DEFAULT_FAST_MODEL,
    maxTokens: 60,
    messages: [
      {
        role: "user",
        content:
          'Turn the request into ONE Malta CLI command. Reply with JSON only: {"command":"/move exit"}. ' +
          "Allowed: /move hold, /move exit, /move resize <bps>, /move shift <lower> <upper>, /move migrate <pool> <lower> <upper>, " +
          `/pause, /resume, /brain rules|fast|llm. If unclear reply {"command":""}.\nRequest: ${text.slice(0, 300)}`,
      },
    ],
  }).catch(() => "");
  const cmd = String((extractJson(reply) as { command?: unknown } | null)?.command ?? "").trim();
  if (!CHAT_ACTIONS.test(cmd)) return explainCmd(s, text);
  if (!cmd.startsWith("/move")) {
    return { lines: [`I read that as: ${cmd}`], confirm: { prompt: "run it? (y/n)", run: () => run(s, cmd) } };
  }
  const o = await run(s, cmd);
  return { ...o, lines: [`I read that as: ${cmd}`, ...o.lines] };
}

async function exportCsv(s: Session, file?: string): Promise<Output> {
  const rows = s.log.tail(100_000);
  const head = "t,block,brain,choice,confidence,verdict,code,tick,twap,lower,upper,vsHoldBps,nav,hold,tx,reason";
  const esc = (x: unknown) => `"${String(x ?? "").replace(/"/g, '""')}"`;
  const csv = [head, ...rows.map((r) =>
    [r.t, r.block, r.brain, r.choice, r.confidence, r.verdict, r.code, r.tick, r.twap, r.lower, r.upper, r.vsHoldBps, r.nav, r.hold, r.tx, r.reason]
      .map(esc)
      .join(","),
  )].join("\n");
  const path = file ?? join(s.home, "export.csv");
  writeFileSync(path, csv + "\n");
  return out(`wrote ${rows.length} decisions to ${path}`, { path, rows: rows.length });
}

async function status(s: Session): Promise<Output> {
  return out(
    [
      `rpc ${s.rpcUrl || "none"}${s.fork ? " (local mainnet fork)" : ""}`,
      `vault ${s.vault ?? "none"}`,
      `ghosts ${s.ghosts.join(", ") || "none"}`,
      `agent ${s.agent ? (s.agent.paused ? "paused" : "ready") : "not started"}, brain ${s.strategy?.brain ?? "fast"}`,
      `log ${s.log.path}`,
    ],
    { rpc: s.rpcUrl, vault: s.vault, fork: s.fork },
  );
}
