import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import React from "react";
import { render } from "ink-testing-library";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { Screen } from "../src/App.js";
import { run, Session, type Output } from "../src/index.js";
import { get, press, setupControls, sync, vaultControls, type ControlsState, type Key } from "../src/controls.js";

/**
 * The simple flow on a mainnet fork, using only the settings keys:
 * setup screen -> Start (fork + vault + deposit) -> change this vault's settings.
 */
describe.skipIf(!process.env.MALTA_FORK_TESTS)("simple CLI flow on mainnet fork", () => {
  let s: Session;
  let c: ControlsState = setupControls();
  const ctx = () => ({ agentRunning: !!s.stopLoop, agentPaused: !!s.agent?.paused });
  const at = (key: string) => c.fields.findIndex((f) => f.key === key);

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

  beforeAll(() => {
    s = new Session({ home: mkdtempSync(join(tmpdir(), "malta-simple-")), feedPort: null, chat: (async () => '{"choice":"A","confidence":95}') as never });
  });

  afterAll(async () => {
    await s?.close();
  });

  it("setup: pick rules, range %, money, brain; one Start does everything", async () => {
    await use("preset", [{ right: true }]); // aggressive
    await use("widthPct", typeNumber(5));
    await use("usdc", typeNumber(8000));
    await use("weth", typeNumber(3));
    await use("brain", [{ left: true }]); // fast -> rules
    await use("autoplay", [{ right: true }]); // play swaps -> wait (the test replays below)
    const o = await use("start", [{ enter: true }]);
    const text = o!.lines.join("\n");
    expect(text).toMatch(/mainnet fork at block 26519999/);
    expect(text).toMatch(/\(aggressive\)/);
    expect(text).toMatch(/shares minted/);
    expect(text).toMatch(/brain: rules/);
    expect(text).toMatch(/ready/);
    const st = (await s.snapshot()).state!;
    expect(st.position.upper - st.position.lower).toBeGreaterThanOrEqual(900); // ±5% ≈ ±488 ticks, aligned
    expect(st.position.upper - st.position.lower).toBeLessThanOrEqual(2000); // inside aggressive max
    const w = (await s.snapshot()).wallet!;
    expect(w.shares).toBeGreaterThan(0n);
    expect(w.myValue).toBeGreaterThan(0n);
  }, 600_000);

  it("vault: change my range (only after y), add a watch range, replay, withdraw", async () => {
    c = vaultControls();
    const snap = await s.snapshot();
    c = sync(c, { rangeLo: String(snap.state!.position.lower), rangeHi: String(snap.state!.position.upper) });
    const lo = snap.state!.position.lower + 60;
    const hi = snap.state!.position.upper - 60;
    await use("rangeLo", typeNumber(lo));
    await use("rangeHi", typeNumber(hi));
    const no = await use("applyRange", [{ enter: true }], false);
    expect(no!.lines[0]).toMatch(/vault check: Ok/);
    expect((await s.snapshot()).state!.position.lower).not.toBe(lo);
    const yes = await use("applyRange", [{ enter: true }]);
    expect(yes!.lines[0]).toMatch(/shift -> ok/);
    expect((await s.snapshot()).state!.position.lower).toBe(lo);

    const base = Math.floor(snap.state!.pool.spotTick / 100) * 100;
    await use("watchLo", typeNumber(base - 300));
    await use("watchHi", typeNumber(base + 300));
    expect((await use("addWatch", [{ enter: true }]))!.lines[0]).toMatch(/ghost #\d+ created/);
    expect(s.strategy!.brain).toBe("rules"); // the setup choice survives adding a watch range

    await use("replayN", typeNumber(30));
    expect((await use("replay", [{ enter: true }]))!.lines[0]).toBe("replayed 30 real swaps (price mode)");

    const view = await s.snapshot();
    const frame = render(
      <Screen
        title="malta ── mainnet fork"
        records={s.log.tail(400)}
        snap={view}
        controls={c}
        agent={{ running: false, paused: false, replaying: false }}
        output={[]}
        input=""
        menu={null}
        busy={false}
        confirming={null}
        width={150}
      />,
    ).lastFrame()!;
    writeFileSync(process.env.MALTA_DASHBOARD_TXT ?? join(s.home, "dashboard.txt"), frame);
    expect(frame).toMatch(/\d[\d,]* USDC · \d[\d,.]* WETH/);
    expect(frame).toMatch(/ETH \$[\d,]+ · my range/);
    expect(frame).toContain("SETTINGS FOR THIS VAULT");

    const before = (await s.snapshot()).wallet!;
    const wd = await use("withdraw", [{ enter: true }]);
    expect(wd!.lines[0]).toMatch(/withdrew/);
    const after = (await s.snapshot()).wallet!;
    expect(after.shares).toBe(0n);
    expect(after.usdc).toBeGreaterThan(before.usdc);
    expect(get(c, "rangeLo")).toBe(String(lo));
  }, 600_000);
});
