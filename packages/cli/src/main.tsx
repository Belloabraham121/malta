#!/usr/bin/env -S npx tsx
import React from "react";
import { render } from "ink";
import { App } from "./App.js";
import { rpcProblem } from "@malta/sim";
import { run } from "./commands.js";
import { Session } from "./session.js";

/**
 * `malta`                 interactive app
 * `malta score --json`    one-shot: runs "/score" against .malta/deployment.json and prints JSON
 * One-shot commands that would send a transaction need --yes.
 */
async function main() {
  const argv = process.argv.slice(2);
  const json = argv.includes("--json");
  const yes = argv.includes("--yes");
  const args = argv.filter((a) => a !== "--json" && a !== "--yes");
  const session = new Session({ feedPort: args.length ? null : undefined });

  if (args.length === 0) {
    render(<App session={session} />);
    return;
  }

  try {
    const noChain = new Set(["init", "help", "watch"]);
    if (!noChain.has(args[0]!)) session.initRpc(process.env.MALTA_RPC);
    if (process.env.MALTA_VAULT) session.vault = process.env.MALTA_VAULT as `0x${string}`;
    let r = await run(session, `/${args.join(" ")}`);
    if (r.confirm) {
      if (!yes) {
        print(json, { ...r, needsConfirm: true, hint: "add --yes to send" });
        process.exitCode = 2;
        return;
      }
      r = await r.confirm.run();
    }
    print(json, r);
  } catch (e) {
    const msg = (e as Error).message;
    print(json, { error: rpcProblem(msg) ?? msg.split("\n")[0] });
    process.exitCode = 1;
  } finally {
    if (args[0] !== "init") await session.close();
  }
}

function print(json: boolean, r: { lines?: string[]; data?: unknown; error?: string; needsConfirm?: boolean; hint?: string }) {
  if (json) {
    const { confirm: _c, ...rest } = r as Record<string, unknown>;
    console.log(JSON.stringify(rest, (_k, v) => (typeof v === "bigint" ? v.toString() : v)));
  } else if (r.error) console.error(`error: ${r.error}`);
  else console.log((r.lines ?? []).join("\n"));
}

void main();
