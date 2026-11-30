import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import React from "react";
import { render } from "ink-testing-library";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { Screen } from "../src/App.js";
import { run, Session, type Output } from "../src/index.js";
import { get, initialControls, press, sync, type ControlsState, type Key } from "../src/controls.js";

/**
 * The dashboard on a mainnet fork, driven only through the Controls panel keys (no typed commands
 * except /init fork). Every action goes through the same commands and confirmations as typing.
 */
describe.skipIf(!process.env.MALTA_FORK_TESTS)("dashboard controls on mainnet fork", () => {
  let s: Session;
  let c: ControlsState = initialControls();
  const ctx = () => ({ agentRunning: !!s.stopLoop, agentPaused: !!s.agent?.paused });
  const at = (key: string) => c.fields.findIndex((f) => f.key === key);

  /** Selects a field, applies keys, runs the command the panel produced (answering y when asked). */
  async function use(key: string, keys: Key[], answerYes = true): Promise<Output | null> {
    c = { ...c, index: at(key) };
    let cmd: string | undefined;
    for (const k of keys) {
      const r = press(c, k, ctx());
      c = r.state;
      cmd = r.command ?? cmd;
    }
    if (!cmd) return null;
    let o = await run(s, cmd);
    if (o.confirm && answerYes) o = await o.confirm.run();
    return o;
  }
  const typeNumber = (n: number): Key[] => [{ enter: true }, ...String(n).split("").map((ch) => ({ ch })), { enter: true }];

  beforeAll(async () => {
    s = new Session({ home: mkdtempSync(join(tmpdir(), "malta-dash-")), feedPort: null, chat: (async () => '{"choice":"A","confidence":95}') as never });
    await run(s, "/init fork");
  }, 600_000);

  afterAll(async () => {
    await s?.close();
  });

  it("open a vault with a chosen preset and deposit chosen amounts", async () => {
    await use("preset", [{ right: true }]); // balanced -> aggressive
    expect(get(c, "preset")).toBe("aggressive");
    const v = await use("newVault", [{ enter: true }]);
    expect(v!.lines.join(" ")).toMatch(/\(aggressive\)/);
    await use("usdc", typeNumber(5000));
    await use("weth", typeNumber(2));
    const d = await use("deposit", [{ enter: true }]);
    expect(d!.lines[0]).toMatch(/shares minted/);
  }, 600_000);

  it("set my price range and move there (after y)", async () => {
    const snap = await s.snapshot();
    c = sync(c, { rangeLo: String(snap.state!.position.lower), rangeHi: String(snap.state!.position.upper) });
    const lo = snap.state!.position.lower + 120;
    const hi = snap.state!.position.upper - 120;
    await use("rangeLo", typeNumber(lo));
    await use("rangeHi", typeNumber(hi));
    // First answer "no": nothing moves.
    c = { ...c, index: at("applyRange") };
    const preview = await run(s, press(c, { enter: true }, ctx()).command!);
    expect(preview.lines[0]).toMatch(/vault check: Ok/);
    expect((await s.snapshot()).state!.position.lower).not.toBe(lo);
    // Then "yes".
    const moved = await use("applyRange", [{ enter: true }]);
    expect(moved!.lines[0]).toMatch(/shift -> ok/);
    const after = (await s.snapshot()).state!;
    expect(after.position.lower).toBe(lo);
    expect(after.position.upper).toBe(hi);
  }, 300_000);

  it("tell the agent where to look, set brain and confidence", async () => {
    const snap = await s.snapshot();
    const w = snap.heat!.width;
    const base = Math.floor(snap.state!.pool.spotTick / w) * w;
    await use("watchLo", typeNumber(base - 3 * w));
    await use("watchHi", typeNumber(base + 3 * w));
    const g = await use("addWatch", [{ enter: true }]);
    expect(g!.lines[0]).toMatch(/ghost #\d+ created/);
    expect(s.ghosts.length).toBeGreaterThan(0);

    const b = await use("brain", [{ left: true }]); // fast -> rules
    expect(b!.lines[0]).toBe("brain: rules");
    const conf = await use("minConf", [{ right: true }]);
    expect(conf!.lines[0]).toMatch(/confidence >= 0\.85/);
    expect(s.strategy!.fast.min_confidence).toBe(0.85);
    expect(s.strategy!.ghosts.map(String)).toContain(String(s.ghosts.at(-1)));
  }, 300_000);

  it("pull a replay of real swaps, then the dashboard shows it all", async () => {
    await use("replayN", typeNumber(40));
    await use("replayMode", [{ right: true }]); // price -> amount
    const r = await use("replay", [{ enter: true }]);
    expect(r!.lines[0]).toBe("replayed 40 real swaps (amount mode)");

    const records = s.log.tail(400);
    const snap = await s.snapshot();
    const frame = render(
      <Screen
        title="malta ── fork:mainnet"
        records={records}
        snap={snap}
        controls={c}
        focus="controls"
        agent={{ running: false, paused: false, replaying: false }}
        output={r!.lines}
        input=""
        busy={false}
        confirming={null}
        width={100}
      />,
    ).lastFrame()!;
    writeFileSync(process.env.MALTA_DASHBOARD_TXT ?? join(s.home, "dashboard.txt"), frame);
    expect(records.length).toBeGreaterThanOrEqual(40);
    expect(frame).toMatch(/cooldown 1h · 6 moves\/day/);
    expect(frame).toMatch(/range -?\d+\.\.-?\d+ (IN|OUT)/);
    expect(frame).toContain("Malta ");
    expect(frame).toContain("RULES");
    expect(frame).toContain("█");
    expect(frame).toMatch(/RULES +hold|rules:hold/);
  }, 600_000);
});
