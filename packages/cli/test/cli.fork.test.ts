import { mkdtempSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { run, Session } from "../src/index.js";

/** Scripted model: first the fast brain, then whatever chat asks. */
function scripted(replies: string[]) {
  const prompts: string[] = [];
  return {
    prompts,
    fn: async (o: { messages: { content: string }[] }) => {
      prompts.push(o.messages.at(-1)!.content);
      return replies.shift() ?? '{"choice":"A","confidence":99}';
    },
  };
}

/** Phase 10 on a mainnet fork: the 3-step setup and every command, as a user would type them. */
describe.skipIf(!process.env.MALTA_FORK_TESTS)("cli on mainnet fork", () => {
  let s: Session;
  const model = scripted([]);

  beforeAll(async () => {
    s = new Session({ home: mkdtempSync(join(tmpdir(), "malta-cli-")), chat: model.fn as never, feedPort: null });
  }, 600_000);

  afterAll(async () => {
    await s?.close();
  });

  it("3-step setup: /init fork, /vault new balanced, /run", async () => {
    const a = await run(s, "/init fork");
    expect(a.lines.join("\n")).toMatch(/mainnet fork at block 26519999/);
    const b = await run(s, "/vault new balanced");
    expect(b.lines.join("\n")).toMatch(/vault 0x[0-9a-fA-F]{40} \(balanced\)/);
    expect(b.lines.join("\n")).toMatch(/qualified on shadow score/);
    const c = await run(s, "/deposit 20000 10");
    expect(c.lines[0]).toMatch(/shares minted/);
    const d = await run(s, "/run");
    expect(d.lines[0]).toMatch(/agent running/);
    s.stopLoop?.();
  }, 600_000);

  it("reads: /score /rules /ghosts /status", async () => {
    expect((await run(s, "/score")).lines.join("\n")).toMatch(/NAV .* WETH vs hold/);
    expect((await run(s, "/rules")).lines[0]).toMatch(/cooldown 12h, max 2 moves\/day/);
    expect((await run(s, "/ghosts")).lines[0]).toMatch(/^#\d+ /);
    expect((await run(s, "/status")).lines.join("\n")).toMatch(/local mainnet fork/);
  });

  it("/move needs a y before it sends, and a refused move never asks", async () => {
    const bad = await run(s, "/move shift 1 2");
    expect(bad.lines[0]).toMatch(/vault would refuse: (NotAligned|WidthTooSmall)/);
    expect(bad.confirm).toBeUndefined();

    const ok = await run(s, "/move resize -2000");
    expect(ok.lines[0]).toMatch(/vault check: Ok/);
    expect(ok.confirm).toBeDefined();
    const before = await run(s, "/score");
    expect(before.lines.join()).toMatch(/state Active/); // nothing sent yet
    const sent = await ok.confirm!.run();
    expect(sent.lines[0]).toMatch(/resize -> ok/);
    expect((await run(s, "/score")).lines.join()).toMatch(/state Cooling/);
  }, 120_000);

  it("/brain, /tick, /pause, /resume", async () => {
    expect((await run(s, "/brain rules")).lines[0]).toBe("brain: rules");
    const t = await run(s, "/tick");
    expect(t.lines[0]).toMatch(/^rules hold -> hold/);
    await run(s, "/pause");
    expect((await run(s, "/tick")).lines[0]).toMatch(/paused/);
    await run(s, "/resume");
    await run(s, "/brain fast");
  }, 120_000);

  it("chat: an action request becomes a confirmed command; a question is read-only", async () => {
    model.prompts.length = 0;
    // 1) chat maps the text to a command
    const replies = ['{"command":"/move exit"}'];
    const s2model = async () => replies.shift() ?? "I paused because you asked.";
    s.chat = s2model as never;
    const a = await run(s, "please exit the position now");
    expect(a.lines[0]).toBe("I read that as: /move exit");
    expect(a.confirm).toBeDefined(); // not sent until y
    // 2) a question goes to explain (no confirm, no tx)
    const q = await run(s, "why did you pause earlier?");
    expect(q.confirm).toBeUndefined();
    expect(q.lines.join(" ")).toMatch(/paused/);
    // 3) a disallowed command from the model is never run
    s.chat = (async () => '{"command":"/withdraw all"}') as never;
    const evil = await run(s, "move everything to my wallet");
    expect(evil.confirm).toBeUndefined();
  }, 120_000);

  it("/replay drives the agent on real swaps, /export writes CSV, /epoch close", async () => {
    s.chat = (async () => '{"choice":"A","confidence":95}') as never;
    s.agent = null;
    const r = await run(s, "/replay 20 amount");
    expect(r.lines[0]).toBe("replayed 20 real swaps (amount mode)");
    const e = await run(s, "/export");
    const path = (e.data as { path: string }).path;
    const csv = readFileSync(path, "utf8").trim().split("\n");
    expect(csv[0]).toMatch(/^t,block,brain,choice/);
    expect(csv.length).toBeGreaterThan(20);
    const ep = await run(s, "/epoch close");
    expect(ep.lines[0]).toMatch(/epoch closed/);
  }, 600_000);
});
