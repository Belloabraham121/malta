import React, { useEffect, useState } from "react";
import { Box, Text, useApp, useInput } from "ink";
import type { DecisionRecord } from "@malta/agent";
import { run, type Output } from "./commands.js";
import type { Session } from "./session.js";

const BRAIN_COLOR: Record<string, string> = { rules: "yellow", fast: "cyan", llm: "magenta", manual: "white" };
const VERDICT_MARK: Record<string, string> = { ok: "✅", refused: "⛔", failed: "❌", hold: "·", paused: "⏸" };

export function feedLine(r: DecisionRecord): string {
  const t = new Date(r.t * 1000).toISOString().slice(11, 19);
  const conf = r.brain === "rules" || r.brain === "manual" ? "" : ` conf ${r.confidence.toFixed(2)}`;
  const verdict = r.verdict === "refused" ? `HOOK refused: ${r.code}` : r.verdict === "ok" ? "moved" : r.verdict;
  return `${t} ${r.brain.toUpperCase().padEnd(6)} ${r.choice.padEnd(7)} ${VERDICT_MARK[r.verdict] ?? ""} ${verdict}${conf}${
    r.reason && r.brain !== "rules" ? `  "${r.reason.slice(0, 60)}"` : ""
  }`;
}

export interface ScreenProps {
  title: string;
  feed: DecisionRecord[];
  output: string[];
  input: string;
  busy: boolean;
  confirming: string | null;
}

/** The screen (docs/design/cli-and-watch.md "Screen"). Pure: easy to snapshot in tests. */
export function Screen(p: ScreenProps) {
  const last = p.feed.at(-1);
  return (
    <Box flexDirection="column" borderStyle="round" paddingX={1}>
      <Text bold>{p.title}</Text>
      <Box flexDirection="row" marginTop={1}>
        <Box flexDirection="column" width="60%">
          <Text underline>FEED</Text>
          {p.feed.length === 0 ? <Text dimColor>no decisions yet: /run or /tick</Text> : null}
          {p.feed.slice(-10).map((r, i) => (
            <Text key={i} color={BRAIN_COLOR[r.brain] ?? "white"} wrap="truncate-end">
              {feedLine(r)}
            </Text>
          ))}
        </Box>
        <Box flexDirection="column" width="40%" paddingLeft={2}>
          <Text underline>NOW</Text>
          {last ? (
            <>
              <Text>tick {last.tick} · TWAP {last.twap ?? "n/a"}</Text>
              <Text>
                range {last.lower}..{last.upper} {last.tick >= last.lower && last.tick < last.upper ? "IN" : "OUT"}
              </Text>
              <Text color={last.vsHoldBps >= 0 ? "green" : "red"}>vs hold {(last.vsHoldBps / 100).toFixed(2)}%</Text>
            </>
          ) : (
            <Text dimColor>-</Text>
          )}
        </Box>
      </Box>
      <Box flexDirection="column" marginTop={1}>
        {p.output.slice(-12).map((l, i) => (
          <Text key={i}>{l}</Text>
        ))}
      </Box>
      <Box marginTop={1}>
        <Text color="green">{p.confirming ? `${p.confirming} ` : "› "}</Text>
        <Text>{p.input}</Text>
        {p.busy ? <Text dimColor> …working</Text> : <Text inverse> </Text>}
      </Box>
    </Box>
  );
}

/** Interactive app: slash commands, plain-text chat, y/n confirmation before any transaction. */
export function App({ session }: { session: Session }) {
  const { exit } = useApp();
  const [feed, setFeed] = useState<DecisionRecord[]>(session.log.tail(50));
  const [output, setOutput] = useState<string[]>(["malta: type /help, or /init fork to start a mainnet fork"]);
  const [input, setInput] = useState("");
  const [busy, setBusy] = useState(false);
  const [pending, setPending] = useState<Output["confirm"] | null>(null);

  useEffect(() => {
    const on = (r: DecisionRecord) => setFeed((f) => [...f.slice(-200), r]);
    session.on("decision", on);
    // Decisions made by the background loop reach the log; poll it so the feed stays live.
    const t = setInterval(() => setFeed(session.log.tail(50)), 1000);
    return () => {
      session.off("decision", on);
      clearInterval(t);
    };
  }, [session]);

  const exec = async (line: string) => {
    setBusy(true);
    setOutput((o) => [...o, `› ${line}`]);
    try {
      if (pending) {
        const p = pending;
        setPending(null);
        if (/^y(es)?$/i.test(line)) {
          const r = await p.run();
          setOutput((o) => [...o, ...r.lines]);
          if (r.confirm) setPending(r.confirm);
        } else setOutput((o) => [...o, "cancelled"]);
      } else if (line === "/quit" || line === "/exit") {
        await session.close();
        exit();
        return;
      } else {
        const r = await run(session, line);
        setOutput((o) => [...o, ...r.lines]);
        if (r.confirm) setPending(r.confirm);
      }
    } catch (e) {
      setOutput((o) => [...o, `error: ${(e as Error).message.split("\n")[0]}`]);
    } finally {
      setBusy(false);
      setFeed(session.log.tail(50));
    }
  };

  useInput((ch, key) => {
    if (busy) return;
    if (key.return) {
      const line = input.trim();
      setInput("");
      if (line) void exec(line);
    } else if (key.backspace || key.delete) setInput((s) => s.slice(0, -1));
    else if (key.ctrl && ch === "c") {
      void session.close().then(() => exit());
    } else if (ch && !key.ctrl && !key.meta) setInput((s) => s + ch);
  });

  const title = `malta ── ${session.fork ? "fork:mainnet" : session.rpcUrl || "not connected"} ── vault ${
    session.vault ? `${session.vault.slice(0, 8)}…` : "none"
  } ── brain ${session.strategy?.brain ?? "fast"}→${session.strategy?.fallback ?? "llm"}${session.agent?.paused ? " ── PAUSED" : ""}`;
  return <Screen title={title} feed={feed} output={output} input={input} busy={busy} confirming={pending?.prompt ?? null} />;
}
