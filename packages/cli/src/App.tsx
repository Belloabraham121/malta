import React, { useEffect, useRef, useState } from "react";
import { Box, Text, useApp, useInput, useStdout } from "ink";
import { formatUnits } from "viem";
import type { DecisionRecord } from "@malta/agent";
import { tickToHumanPrice } from "@malta/sdk";
import { barChart, pct, plot } from "./charts.js";
import { HELP, run, type Output } from "./commands.js";
import {
  actionLabel,
  completeMenu,
  menuItems,
  press,
  setupControls,
  sync,
  vaultControls,
  type ControlsState,
  type MenuItem,
} from "./controls.js";
import { rpcProblem } from "@malta/sim";
import type { Session, Snapshot, Wallet } from "./session.js";

const BRAIN_COLOR: Record<string, string> = { rules: "yellow", fast: "cyan", llm: "magenta", manual: "white" };
const VERDICT_COLOR: Record<string, string> = { ok: "green", refused: "red", failed: "red", hold: "gray", paused: "gray" };

/** Our pools are USDC(0)/WETH(1): tick -> USD price of 1 ETH. */
export function ethPrice(tick: number): number {
  return 1 / tickToHumanPrice(tick, 6, 18);
}

const usd = (x: number) => `$${Math.round(x).toLocaleString("en-US")}`;
const fmt = (x: bigint, d: number, dp = 2) => Number(formatUnits(x, d)).toLocaleString("en-US", { maximumFractionDigits: dp });

export function feedLine(r: DecisionRecord): string {
  const t = new Date(r.t * 1000).toISOString().slice(11, 19);
  const conf = r.brain === "rules" || r.brain === "manual" ? "" : ` conf ${r.confidence.toFixed(2)}`;
  const verdict = r.verdict === "refused" ? `HOOK refused: ${r.code}` : r.verdict === "ok" ? "moved" : r.verdict;
  return `${t} ${r.brain.toUpperCase().padEnd(6)} ${r.choice.padEnd(7)} ${verdict}${conf}${
    r.reason && r.brain !== "rules" ? `  "${r.reason.slice(0, 60)}"` : ""
  }`;
}

/** Price chart scaled to the price; the range band is drawn when it fits, else its edges are named. */
export function priceView(records: DecisionRecord[], width: number, height: number) {
  const rs = records.slice(-400);
  const marks = rs.map((r, i) => (r.verdict === "ok" ? i : -1)).filter((i) => i >= 0);
  const prices = rs.flatMap((r) => (r.twap === null ? [r.tick] : [r.tick, r.twap]));
  const top = Math.max(...prices);
  const bottom = Math.min(...prices);
  const last = rs.at(-1)!;
  const covers = rs.every((r) => r.lower < bottom && r.upper > top);
  const rows = plot(
    [
      { values: rs.map((r) => r.tick), char: "─" },
      { values: rs.map((r) => r.twap), char: "·" },
    ],
    width,
    height,
    covers ? undefined : { lower: rs.map((r) => r.lower), upper: rs.map((r) => r.upper), char: "░" },
    marks,
    "●",
    "lines",
  );
  const edge = (v: number) => (v > top ? `above view` : v < bottom ? `below view` : `in view`);
  return {
    rows,
    labels: `price ${bottom}..${top} · range ${last.lower} (${edge(last.lower)}) .. ${last.upper} (${edge(last.upper)})`,
  };
}

export function priceRows(records: DecisionRecord[], width: number, height: number): string[] {
  return priceView(records, width, height).rows;
}

export function raceSeries(records: DecisionRecord[]) {
  const rs = records.filter((r) => r.nav !== "0" && r.hold !== "0");
  const base = rs[0];
  if (!base) return { malta: [] as number[], hold: [] as number[] };
  const p = (a: string, b: string) => Number(((BigInt(a) - BigInt(b)) * 1_000_000n) / BigInt(b)) / 10_000;
  return { malta: rs.map((r) => p(r.nav, base.nav)), hold: rs.map((r) => p(r.hold, base.hold)) };
}

export interface ScreenProps {
  title: string;
  records: DecisionRecord[];
  snap: Snapshot;
  controls: ControlsState;
  agent: { running: boolean; paused: boolean; replaying: boolean };
  output: string[];
  input: string;
  menu: { items: MenuItem[]; index: number } | null;
  busy: boolean;
  confirming: string | null;
  width: number;
}

function Panel({ title, children, width, focused }: { title: string; children: React.ReactNode; width: number; focused?: boolean }) {
  return (
    <Box flexDirection="column" borderStyle="round" borderColor={focused ? "green" : "gray"} paddingX={1} width={width}>
      <Text bold color={focused ? "green" : "gray"}>
        {title.toUpperCase()}
      </Text>
      {children}
    </Box>
  );
}

function WalletLines({ w, ethUsd }: { w: Wallet | null | undefined; ethUsd: number | null }) {
  if (!w) return <Text dimColor>no wallet yet</Text>;
  const mine = ethUsd !== null ? ` (≈ ${usd(Number(formatUnits(w.myValue, 18)) * ethUsd)})` : "";
  return (
    <>
      <Text wrap="truncate-end">
        {w.address.slice(0, 6)}…{w.address.slice(-4)} · {fmt(w.usdc, 6, 0)} USDC · {fmt(w.weth, 18)} WETH
      </Text>
      <Text wrap="truncate-end">
        vault shares {w.totalShares > 0n ? `${((Number(w.shares) / Number(w.totalShares)) * 100).toFixed(2)}%` : "none"} · worth{" "}
        {fmt(w.myValue, 18, 4)} WETH{mine}
      </Text>
    </>
  );
}

function SettingsPanel({ p, width, title }: { p: ScreenProps; width: number; title: string }) {
  const ctx = { agentRunning: p.agent.running, agentPaused: p.agent.paused };
  const labelW = Math.min(22, Math.max(14, width - 24));
  let section = "";
  const rows: React.ReactNode[] = [];
  p.controls.fields.forEach((fld, i) => {
    if (fld.section !== section) {
      section = fld.section;
      rows.push(
        <Text key={`s${i}`} color="gray" bold>
          {section}
        </Text>,
      );
    }
    const sel = i === p.controls.index && !p.input;
    const value =
      fld.kind === "action"
        ? `[ ${actionLabel(fld, ctx)} ]`
        : sel && p.controls.editing
          ? `${p.controls.buffer}▏ (Enter ok · Esc cancel)`
          : fld.kind === "choice"
            ? `◀ ${fld.value} ▶`
            : fld.value;
    rows.push(
      <Text key={fld.key} inverse={sel} color={fld.kind === "action" ? "green" : undefined} wrap="truncate-end">
        {` ${fld.label.padEnd(labelW).slice(0, labelW)} ${value}`}
      </Text>,
    );
  });
  const cur = p.controls.fields[p.controls.index];
  return (
    <Panel title={title} width={width} focused={!p.input}>
      {rows}
      <Text dimColor wrap="wrap">
        {cur?.help ?? ""}
      </Text>
      <Text dimColor>↑↓ move · ←→ change · Enter edit / press</Text>
    </Panel>
  );
}

function Bottom({ p }: { p: ScreenProps }) {
  return (
    <>
      {p.menu && p.menu.items.length > 0 ? (
        <Box flexDirection="column" borderStyle="single" borderColor="cyan" paddingX={1}>
          {p.menu.items.slice(0, 12).map((m, i) => (
            <Text key={`${m.usage}${i}`} inverse={i === p.menu!.index} wrap="truncate-end">
              {` ${m.usage.padEnd(46)} ${m.help}`}
            </Text>
          ))}
          <Text dimColor>↑↓ pick · Tab/Enter use · Esc close</Text>
        </Box>
      ) : null}
      <Box flexDirection="column" paddingX={1}>
        {p.output.slice(-5).map((l, i) => (
          <Text key={i} wrap="truncate-end">
            {l}
          </Text>
        ))}
      </Box>
      <Box paddingX={1}>
        <Text color="green">{p.confirming ? `${p.confirming} ` : "› "}</Text>
        <Text>{p.input}</Text>
        {p.busy ? <Text dimColor> …working</Text> : <Text inverse> </Text>}
        {!p.input && !p.confirming ? <Text dimColor>{"   "}type / for commands, or ask a question</Text> : null}
        {p.agent.replaying ? <Text color="cyan">{"   "}replaying…</Text> : null}
      </Box>
    </>
  );
}

/** One screen: charts, heatmap, race, feed and wallet on the left; settings on the right. */
export function Screen(p: ScreenProps) {
  const setup = p.controls.screen === "setup";
  const W = Math.max(100, p.width);
  const left = Math.floor(W * 0.58);
  const right = W - left;
  const inner = left - 4;
  const st = p.snap.state;
  const race = raceSeries(p.records);
  const ethUsd = st ? ethPrice(st.pool.spotTick) : null;

  return (
    <Box flexDirection="column" width={W}>
      <Text bold inverse>
        {` ${p.title} `}
      </Text>
      <Box flexDirection="row">
        <Box flexDirection="column" width={left}>
          <Panel title="Wallet & vault" width={left}>
            <WalletLines w={p.snap.wallet} ethUsd={ethUsd} />
            {st ? (
              <>
                <Text wrap="truncate-end">
                  ETH {usd(ethUsd!)} · my range {usd(ethPrice(st.position.upper))}–{usd(ethPrice(st.position.lower))}{" "}
                  <Text color={st.position.inRange ? "green" : "red"}>{st.position.inRange ? "IN RANGE" : "OUT OF RANGE"}</Text> · {st.vaultState}
                </Text>
                <Text wrap="truncate-end">
                  vs just holding <Text color={st.vsHoldBps >= 0 ? "green" : "red"}>{(st.vsHoldBps / 100).toFixed(2)}%</Text> · moves today{" "}
                  {st.movesInWindow}/{st.rules.maxMovesPerDay} · cooldown {st.rules.cooldown / 3600}h · stop-loss −{st.rules.maxLossVsHoldBps / 100}%
                </Text>
              </>
            ) : (
              <Text dimColor>{setup ? "not started: set your settings on the right, then press Start" : "loading vault…"}</Text>
            )}
          </Panel>
          <Panel title="Price · range · moves" width={left}>
            {p.records.length < 2 ? (
              <EmptyChart width={inner} height={8} note={setup ? "the price chart starts after Start" : "waiting for swaps: Play real swaps or Auto-pilot"} />
            ) : (
              (() => {
                const v = priceView(p.records, inner, 8);
                return (
                  <>
                    {v.rows.map((row, i) => (
                      <Text key={i}>{row}</Text>
                    ))}
                    <Text dimColor wrap="truncate-end">
                      {v.labels}
                    </Text>
                  </>
                );
              })()
            )}
            <Text dimColor>─ price ·· average price ░ your range ● move</Text>
          </Panel>
          <Panel title="Race: you vs just holding" width={left}>
            {race.malta.length < 2 ? (
              <EmptyChart width={inner} height={4} note="you vs just holding, once swaps run" />
            ) : (
              <>
                {plot(
                  [
                    { values: race.hold, char: "·" },
                    { values: race.malta, char: "━" },
                  ],
                  inner,
                  4,
                ).map((row, i) => (
                  <Text key={i} color="green">
                    {row}
                  </Text>
                ))}
                <Text>
                  <Text color="green">Malta {pct(race.malta.at(-1)!)}</Text>
                  {"   "}
                  <Text dimColor>Hold {pct(race.hold.at(-1)!)}</Text>
                </Text>
              </>
            )}
          </Panel>
          <Panel title="Fee heatmap (where fees are paid)" width={left}>
            {p.snap.heat ? (
              barChart(p.snap.heat.values, inner, 2).map((row, i) => (
                <Text key={i} color="cyan">
                  {row}
                </Text>
              ))
            ) : (
              <EmptyChart width={inner} height={2} note="fees per price bucket, read from the hook" />
            )}
          </Panel>
          <Panel title="Decision feed" width={left}>
            {p.records.length === 0 ? <Text dimColor>waiting for the agent…</Text> : null}
            {p.records
              .slice(-6)
              .reverse()
              .map((r, i) => (
                <Text key={i} wrap="truncate-end">
                  <Text color={BRAIN_COLOR[r.brain] ?? "white"}>{r.brain.toUpperCase().padEnd(6)}</Text>
                  <Text> {r.choice.padEnd(7)}</Text>
                  <Text color={VERDICT_COLOR[r.verdict] ?? "white"}>
                    {r.verdict === "refused" ? `HOOK refused: ${r.code}` : r.verdict === "ok" ? "moved" : r.verdict}
                  </Text>
                  <Text dimColor>{r.brain === "fast" || r.brain === "llm" ? ` conf ${r.confidence.toFixed(2)}` : ""}</Text>
                  <Text dimColor>{r.reason && r.brain !== "rules" ? `  "${r.reason}"` : ""}</Text>
                </Text>
              ))}
          </Panel>
        </Box>
        <SettingsPanel p={p} width={right} title={setup ? "Setup: choose, then Start" : "Settings for this vault"} />
      </Box>
      <Bottom p={p} />
    </Box>
  );
}

/** A blank chart frame (dotted baseline) so the layout never jumps. */
function EmptyChart({ width, height, note }: { width: number; height: number; note: string }) {
  const rows = Array.from({ length: height }, (_, i) => (i === height - 1 ? "┈".repeat(width) : " ".repeat(width)));
  return (
    <>
      {rows.map((r, i) => (
        <Text key={i} dimColor>
          {r}
        </Text>
      ))}
      <Text dimColor wrap="truncate-end">
        {note}
      </Text>
    </>
  );
}

/** Interactive app. Arrows always drive Settings; typing goes to the prompt; "/" opens the command list. */
export function App({ session }: { session: Session }) {
  const { exit } = useApp();
  const { stdout } = useStdout();
  const [records, setRecords] = useState<DecisionRecord[]>(session.log.tail(400));
  const [snap, setSnap] = useState<Snapshot>({ state: null, heat: null, wallet: null });
  const [controls, setControls] = useState<ControlsState>(session.vault ? vaultControls() : setupControls());
  const [output, setOutput] = useState<string[]>([]);
  const [input, setInput] = useState("");
  const [menuIndex, setMenuIndex] = useState(0);
  const [menuClosed, setMenuClosed] = useState(false);
  const [busy, setBusy] = useState(false);
  const [pending, setPending] = useState<Output["confirm"] | null>(null);
  const [, setTick] = useState(0);
  const loading = useRef(false);

  const items = menuClosed ? [] : menuItems(input, HELP);
  const menu = items.length ? { items, index: Math.min(menuIndex, items.length - 1) } : null;

  useEffect(() => {
    const t = setInterval(async () => {
      setRecords(session.log.tail(400));
      // Switch to the vault screen as soon as a vault exists.
      setControls((cs) => (session.vault && cs.screen === "setup" ? vaultControls() : cs));
      if (loading.current) return;
      loading.current = true;
      try {
        const s = await session.snapshot();
        setSnap(s);
        if (s.state && s.heat) {
          const w = s.heat.width;
          const c = Math.floor(s.state.pool.spotTick / w) * w;
          setControls((cs) =>
            cs.screen !== "vault"
              ? cs
              : sync(cs, {
                  rangeLo: String(s.state!.position.lower),
                  rangeHi: String(s.state!.position.upper),
                  watchLo: String(c - 2 * w),
                  watchHi: String(c + 3 * w),
                  brain: session.strategy?.brain,
                  minConf: session.strategy ? session.strategy.fast.min_confidence.toFixed(2) : undefined,
                }),
          );
        }
      } finally {
        loading.current = false;
        setTick((x) => x + 1);
      }
    }, 1000);
    return () => clearInterval(t);
  }, [session]);

  const say = (lines: string[]) => setOutput((o) => [...o, ...lines].slice(-50));

  const exec = async (line: string) => {
    const background = /^\/(replay|run)\b/.test(line);
    if (!background) setBusy(true);
    say([`› ${line}`]);
    try {
      if (pending) {
        const p = pending;
        setPending(null);
        if (/^y(es)?$/i.test(line)) {
          const r = await p.run();
          say(r.lines);
          if (r.confirm) setPending(r.confirm);
        } else say(["cancelled: nothing was sent"]);
      } else if (line === "/quit" || line === "/exit") {
        await session.close();
        exit();
        return;
      } else {
        const r = await run(session, line);
        say(r.lines);
        if (r.confirm) setPending(r.confirm);
        // Start with "play swaps": real trades start right away, slow enough to watch.
        if (line.startsWith("/start") && (r.data as { play?: boolean } | undefined)?.play) {
          setControls(vaultControls());
          void exec("/replay 175 price 400");
        }
      }
    } catch (e) {
      const msg = (e as Error).message;
      say([`error: ${rpcProblem(msg) ?? msg.split("\n")[0]}`]);
    } finally {
      if (!background) setBusy(false);
      setRecords(session.log.tail(400));
      if (session.vault) setControls((cs) => (cs.screen === "setup" ? vaultControls() : cs));
    }
  };

  useInput((ch, key) => {
    if (key.ctrl && ch === "c") {
      void session.close().then(() => exit());
      return;
    }
    if (busy) return;

    // y/n answers always go to the prompt.
    if (pending) {
      if (key.return) {
        const line = input.trim() || "n";
        setInput("");
        void exec(line);
      } else if (key.backspace || key.delete) setInput((s) => s.slice(0, -1));
      else if (ch && !key.ctrl && !key.meta) setInput((s) => s + ch);
      return;
    }

    // Command list open: arrows pick, Tab/Enter use, Esc closes.
    if (menu) {
      if (key.upArrow) return setMenuIndex((i) => (i - 1 + menu.items.length) % menu.items.length);
      if (key.downArrow) return setMenuIndex((i) => (i + 1) % menu.items.length);
      if (key.escape) return setMenuClosed(true);
      if (key.tab || key.return) {
        const c = completeMenu(menu.items[menu.index]!);
        setMenuIndex(0);
        if (c.run && key.return) {
          setInput("");
          void exec(c.input);
        } else setInput(c.input);
        return;
      }
    }

    // Prompt empty (or editing a number): keys drive Settings.
    if (!input || controls.editing) {
      const navKey = key.upArrow || key.downArrow || key.leftArrow || key.rightArrow || key.return || key.escape;
      const digit = controls.editing && ch && /^[0-9.\-]$/.test(ch);
      if (navKey || digit || (controls.editing && (key.backspace || key.delete))) {
        const r = press(
          controls,
          {
            up: key.upArrow,
            down: key.downArrow,
            left: key.leftArrow,
            right: key.rightArrow,
            enter: key.return,
            esc: key.escape,
            backspace: key.backspace || key.delete,
            ch,
          },
          { agentRunning: !!session.stopLoop, agentPaused: !!session.agent?.paused },
        );
        setControls(r.state);
        if (r.command) void exec(r.command);
        return;
      }
    }

    // Typing.
    if (key.escape) {
      setInput("");
      setMenuClosed(false);
    } else if (key.return) {
      const line = input.trim();
      setInput("");
      setMenuClosed(false);
      if (line) void exec(line);
    } else if (key.backspace || key.delete) {
      setInput((s) => s.slice(0, -1));
      setMenuClosed(false);
    } else if (ch && !key.ctrl && !key.meta && !key.tab) {
      setInput((s) => s + ch);
      setMenuIndex(0);
      setMenuClosed(false);
    }
  });

  const title = `malta ── ${session.fork ? "mainnet fork" : session.rpcUrl || "not started"} ── vault ${
    session.vault ? `${session.vault.slice(0, 10)}…` : "none"
  } ── brain ${session.strategy?.brain ?? "fast"}${session.stopLoop ? (session.agent?.paused ? " ── auto-pilot PAUSED" : " ── auto-pilot ON") : ""}`;
  return (
    <Screen
      title={title}
      records={records}
      snap={snap}
      controls={controls}
      agent={{ running: !!session.stopLoop, paused: !!session.agent?.paused, replaying: session.replaying }}
      output={output}
      input={input}
      menu={pending ? null : menu}
      busy={busy}
      confirming={pending?.prompt ?? null}
      width={(stdout as NodeJS.WriteStream).columns ?? 120}
    />
  );
}
