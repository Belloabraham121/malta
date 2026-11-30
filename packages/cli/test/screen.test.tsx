import React from "react";
import { render } from "ink-testing-library";
import { describe, expect, it } from "vitest";
import type { DecisionRecord } from "@malta/agent";
import { feedLine, Screen } from "../src/App.js";
import { HELP, parseMove } from "../src/commands.js";
import { Kind } from "@malta/sdk";

const rec = (over: Partial<DecisionRecord>): DecisionRecord => ({
  t: 1_700_000_000,
  block: "1",
  brain: "fast",
  choice: "shift",
  confidence: 0.91,
  reason: "fast pick",
  verdict: "ok",
  ms: 900,
  trail: [],
  tick: 202400,
  twap: 202398,
  lower: 202000,
  upper: 202800,
  vsHoldBps: 210,
  nav: "1",
  hold: "1",
  ...over,
});

describe("screen", () => {
  it("renders the feed, now pane, output and prompt", () => {
    const { lastFrame } = render(
      <Screen
        title="malta ── fork:mainnet"
        feed={[rec({}), rec({ brain: "llm", choice: "hold", verdict: "hold", reason: "volume spike looks like wash" }), rec({ verdict: "refused", code: "Cooldown", reason: "" })]}
        output={["› /score"]}
        input="/tick"
        busy={false}
        confirming={null}
      />,
    );
    const f = lastFrame()!;
    expect(f).toContain("FEED");
    expect(f).toContain("FAST");
    expect(f).toContain("HOOK refused: Cooldown");
    // Full lines (the screen truncates to the column width).
    expect(feedLine(rec({}))).toContain("conf 0.91");
    expect(feedLine(rec({ brain: "llm", reason: "volume spike looks like wash" }))).toContain("volume spike looks like wash");
    expect(f).toContain("vs hold 2.10%");
    expect(f).toContain("range 202000..202800 IN");
    expect(f).toContain("› /tick");
  });

  it("shows the confirm prompt instead of the normal prompt", () => {
    const { lastFrame } = render(<Screen title="t" feed={[]} output={[]} input="" busy={false} confirming="send it? (y/n)" />);
    expect(lastFrame()).toContain("send it? (y/n)");
    expect(lastFrame()).toContain("no decisions yet");
  });

  it("feed line marks rules without a confidence", () => {
    expect(feedLine(rec({ brain: "rules", choice: "exit" }))).not.toContain("conf");
  });
});

describe("commands", () => {
  it("parses manual moves", () => {
    expect(parseMove(["exit"])).toMatchObject({ kind: Kind.Exit });
    expect(parseMove(["resize", "-5000"])).toMatchObject({ kind: Kind.Resize, resizeBps: -5000 });
    expect(parseMove(["shift", "100", "300"])).toMatchObject({ kind: Kind.Shift, tickLower: 100, tickUpper: 300 });
    expect(parseMove(["migrate", "1", "-60", "60"])).toMatchObject({ kind: Kind.Migrate, targetPool: 1n });
    expect(typeof parseMove(["shift"])).toBe("string");
    expect(typeof parseMove(["teleport"])).toBe("string");
  });

  it("help lists every command in the design doc", () => {
    const cmds = HELP.map(([c]) => c.split(" ")[0]);
    for (const c of ["/init", "/vault", "/deposit", "/withdraw", "/ghost", "/ghosts", "/score", "/rules", "/brain", "/run", "/pause", "/move", "/explain", "/replay", "/watch", "/export"]) {
      expect(cmds).toContain(c);
    }
  });
});
