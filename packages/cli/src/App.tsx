import React, { useEffect, useRef, useState } from "react";
import { Box, Text, useApp, useInput, useStdout } from "ink";
import type { DecisionRecord } from "@malta/agent";
import { barChart, pct, plot } from "./charts.js";
import { run, type Output } from "./commands.js";
import { actionLabel, initialControls, press, sync, type ControlsState } from "./controls.js";
import type { Session, Snapshot } from "./session.js";

const BRAIN_COLOR: Record<string, string> = { rules: "yellow", fast: "cyan", llm: "magenta", manual: "white" };
const VERDICT_COLOR: Record<string, string> = { ok: "green", refused: "red", failed: "red", hold: "gray", paused: "gray" };

export function feedLine(r: DecisionRecord): string {
  const t = new Date(r.t * 1000).toISOString().slice(11, 19);
  const conf = r.brain === "rules" || r.brain === "manual" ? "" : ` conf ${r.confidence.toFixed(2)}`;
  const verdict = r.verdict === "refused" ? `HOOK refused: ${r.code}` : r.verdict === "ok" ? "moved" : r.verdict;
  return `${t} ${r.brain.toUpperCase().padEnd(6)} ${r.choice.padEnd(7)} ${verdict}${conf}${
    r.reason && r.brain !== "rules" ? `  "${r.reason.slice(0, 60)}"` : ""
  }`;
}

/**
 * Price, TWAP, range band and move markers from the decision records. Scaled to the price so small
 * moves are visible; the range band is clipped and its edges are named in `labels`.
 */
export function priceView(records: DecisionRecord[], width: number, height: number) {
  const rs = records.slice(-400);
  const marks = rs.map((r, i) => (r.verdict === "ok" ? i : -1)).filter((i) => i >= 0);
  const prices = rs.flatMap((r) => (r.twap === null ? [r.tick] : [r.tick, r.twap]));
  const top = Math.max(...prices);
  const bottom = Math.min(...prices);
  const last = rs.at(-1)!;
  // A range wider than the price view would fill the chart; the label says where its edges are.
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

/** Malta vs hold, % since the first record with a value. */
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
  focus: "prompt" | "controls";
  agent: { running: boolean; paused: boolean; replaying: boolean };
  output: string[];
  input: string;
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

/** The dashboard (same panels as the web view, plus Controls). Pure: snapshot-tested. */
export function Screen(p: ScreenProps) {
  const W = Math.max(100, p.width);
  const left = Math.floor(W * 0.6);
  const right = W - left;
  const inner = left - 4;
  const st = p.snap.state;
  const last = p.records.at(-1);
  const race = raceSeries(p.records);
  const counts: Record<string, number> = {};
  for (const r of p.records) counts[`${r.brain}:${r.verdict}`] = (counts[`${r.brain}:${r.verdict}`] ?? 0) + 1;

  return (
    <Box flexDirection="column" width={W}>
      <Text bold inverse>
        {` ${p.title} `}
      </Text>

      <Box flexDirection="row">
        <Panel title="Price · range · moves" width={left}>
          {p.records.length < 2 ? (
            <Text dimColor>not enough data yet: Controls → Pull the replay, or /tick</Text>
          ) : (
            (() => {
              const v = priceView(p.records, inner, 9);
              return (
                <>
                  {v.rows.map((row, i) => (
                    <Text key={i}>
                      {[...row].map((ch) => (ch === "░" ? "░" : ch)).join("")}
                    </Text>
                  ))}
                  <Text dimColor wrap="truncate-end">
                    {v.labels}
                  </Text>
                </>
              );
            })()
          )}
          <Text dimColor>─ spot ·· TWAP ░ vault range ● move</Text>
        </Panel>
        <Box flexDirection="column" width={right}>
          <Panel title="Rules & now" width={right}>
            {st ? (
              <>
                <Text>
                  cooldown {st.rules.cooldown / 3600}h · {st.rules.maxMovesPerDay} moves/day · stop-loss −{st.rules.maxLossVsHoldBps / 100}%
                </Text>
                <Text>
                  tick {st.pool.spotTick} · TWAP {st.pool.twapTick ?? "n/a"} · pool {st.pool.index}
                </Text>
                <Text>
                  range {st.position.lower}..{st.position.upper}{" "}
                  <Text color={st.position.inRange ? "green" : "red"}>{st.position.inRange ? "IN" : "OUT"}</Text> · {st.vaultState}
                </Text>
                <Text>
                  vs hold <Text color={st.vsHoldBps >= 0 ? "green" : "red"}>{(st.vsHoldBps / 100).toFixed(2)}%</Text> · moves today{" "}
                  {st.movesInWindow}/{st.rules.maxMovesPerDay}
                </Text>
              </>
            ) : (
              <Text dimColor>no vault yet: /init fork, then Controls → Open a vault</Text>
            )}
            <Text dimColor wrap="truncate-end">
              {Object.entries(counts)
                .map(([k, v]) => `${k} ${v}`)
                .join(" · ") || " "}
            </Text>
          </Panel>
          <Panel title="Fee heatmap (hook)" width={right}>
            {p.snap.heat ? (
              <>
                {barChart(p.snap.heat.values, right - 4, 3).map((row, i) => (
                  <Text key={i} color="cyan">
                    {row}
                  </Text>
                ))}
                <Text dimColor>
                  ticks {p.snap.heat.from * p.snap.heat.width}..{(p.snap.heat.from + p.snap.heat.values.length) * p.snap.heat.width}
                </Text>
              </>
            ) : (
              <Text dimColor>no chain data</Text>
            )}
          </Panel>
        </Box>
      </Box>

      <Box flexDirection="row">
        <Box flexDirection="column" width={left}>
          <Panel title="Race" width={left}>
            {race.malta.length < 2 ? (
              <Text dimColor>not enough data yet</Text>
            ) : (
              <>
                {plot(
                  [
                    { values: race.hold, char: "·" },
                    { values: race.malta, char: "━" },
                  ],
                  inner,
                  5,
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
          <Panel title="Decision feed" width={left}>
            {p.records.length === 0 ? <Text dimColor>waiting for the agent…</Text> : null}
            {p.records
              .slice(-7)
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
        <ControlsPanel p={p} width={right} />
      </Box>

      <Box flexDirection="column" paddingX={1}>
        {p.output.slice(-4).map((l, i) => (
          <Text key={i} wrap="truncate-end">
            {l}
          </Text>
        ))}
      </Box>
      <Box paddingX={1}>
        <Text color={p.focus === "prompt" ? "green" : "gray"}>{p.confirming ? `${p.confirming} ` : "› "}</Text>
        <Text>{p.input}</Text>
        {p.busy ? <Text dimColor> …working</Text> : p.focus === "prompt" ? <Text inverse> </Text> : null}
        <Text dimColor>
          {"   "}Tab: {p.focus === "prompt" ? "controls" : "prompt"} · {last ? `block ${last.block}` : ""}
          {p.agent.replaying ? " · replaying…" : ""}
        </Text>
      </Box>
    </Box>
  );
}

function ControlsPanel({ p, width }: { p: ScreenProps; width: number }) {
  const ctx = { agentRunning: p.agent.running, agentPaused: p.agent.paused };
  let section = "";
  const rows: React.ReactNode[] = [];
  p.controls.fields.forEach((f, i) => {
    if (f.section !== section) {
      section = f.section;
      rows.push(
        <Text key={`s${i}`} dimColor>
          {section}
        </Text>,
      );
    }
    const sel = p.focus === "controls" && i === p.controls.index;
    const value =
      f.kind === "action"
        ? `[ ${actionLabel(f, ctx)} ]`
        : sel && p.controls.editing
          ? `${p.controls.buffer}▏`
          : f.kind === "choice"
            ? `‹ ${f.value} ›`
            : f.value;
    rows.push(
      <Text key={f.key} inverse={sel} wrap="truncate-end">
        {` ${f.label.padEnd(width < 56 ? 21 : 26).slice(0, width < 56 ? 21 : 26)}${value}`}
      </Text>,
    );
  });
  return (
    <Panel title="Controls" width={width} focused={p.focus === "controls"}>
      {rows}
      <Text dimColor wrap="truncate-end">
        ↑↓ pick · ←→ change · Enter edit/run · Esc cancel
      </Text>
    </Panel>
  );
}

/** Interactive dashboard: Controls panel, slash commands, chat, y/n before any transaction. */
export function App({ session }: { session: Session }) {
  const { exit } = useApp();
  const { stdout } = useStdout();
  const [records, setRecords] = useState<DecisionRecord[]>(session.log.tail(400));
  const [snap, setSnap] = useState<Snapshot>({ state: null, heat: null });
  const [controls, setControls] = useState<ControlsState>(initialControls());
  const [focus, setFocus] = useState<"prompt" | "controls">("controls");
  const [output, setOutput] = useState<string[]>(["malta: type /init fork to start a mainnet fork (Tab switches to Controls)"]);
  const [input, setInput] = useState("");
  const [busy, setBusy] = useState(false);
  const [pending, setPending] = useState<Output["confirm"] | null>(null);
  const [, setTick] = useState(0);
  const loading = useRef(false);

  useEffect(() => {
    const t = setInterval(async () => {
      setRecords(session.log.tail(400));
      if (loading.current) return;
      loading.current = true;
      try {
        const s = await session.snapshot();
        setSnap(s);
        if (s.state && s.heat) {
          const w = s.heat.width;
          const c = Math.floor(s.state.pool.spotTick / w) * w;
          setControls((cs) =>
            sync(cs, {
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
    // Long jobs run in the background so the dashboard keeps updating.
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
        } else say(["cancelled"]);
      } else if (line === "/quit" || line === "/exit") {
        await session.close();
        exit();
        return;
      } else {
        const r = await run(session, line);
        say(r.lines);
        if (r.confirm) {
          setPending(r.confirm);
          setFocus("prompt");
        }
      }
    } catch (e) {
      say([`error: ${(e as Error).message.split("\n")[0]}`]);
    } finally {
      if (!background) setBusy(false);
      setRecords(session.log.tail(400));
    }
  };

  useInput((ch, key) => {
    if (key.ctrl && ch === "c") {
      void session.close().then(() => exit());
      return;
    }
    if (key.tab && !pending) {
      setFocus((f) => (f === "prompt" ? "controls" : "prompt"));
      return;
    }
    if (busy) return;
    if (focus === "controls" && !pending) {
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
    if (key.return) {
      const line = input.trim();
      setInput("");
      if (line) void exec(line);
    } else if (key.backspace || key.delete) setInput((s) => s.slice(0, -1));
    else if (ch && !key.ctrl && !key.meta) setInput((s) => s + ch);
  });

  const title = `malta ── ${session.fork ? "fork:mainnet" : session.rpcUrl || "not connected"} ── vault ${
    session.vault ? `${session.vault.slice(0, 10)}…` : "none"
  } ── brain ${session.strategy?.brain ?? "fast"}→${session.strategy?.fallback ?? "llm"}${session.agent?.paused ? " ── PAUSED" : ""}`;
  return (
    <Screen
      title={title}
      records={records}
      snap={snap}
      controls={controls}
      focus={pending ? "prompt" : focus}
      agent={{ running: !!session.stopLoop, paused: !!session.agent?.paused, replaying: session.replaying }}
      output={output}
      input={input}
      busy={busy}
      confirming={pending?.prompt ?? null}
      width={(stdout as NodeJS.WriteStream).columns ?? 120}
    />
  );
}
