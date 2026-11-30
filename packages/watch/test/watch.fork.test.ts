import { existsSync, mkdtempSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { chromium, type Browser } from "playwright-core";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { build, preview, type PreviewServer } from "vite";
import WebSocket from "ws";
import { run, Session } from "@malta/cli";

/** Headless browser: MALTA_CHROME, else Playwright's headless shell, else system Chrome. */
const CHROME =
  process.env.MALTA_CHROME ??
  [
    join(process.env.HOME ?? "", "Library/Caches/ms-playwright/chromium_headless_shell-1194/chrome-mac/headless_shell"),
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
  ].find((p) => existsSync(p)) ??
  "";

/**
 * Phase 11 on a mainnet fork: a real agent run feeds Malta Watch; a headless browser renders the page
 * (decisions over the localhost WebSocket, rules and heatmap read straight from the fork RPC).
 */
describe.skipIf(!process.env.MALTA_FORK_TESTS || !CHROME)("Malta Watch on mainnet fork", () => {
  let s: Session;
  let web: PreviewServer;
  let browser: Browser;
  let feedPort = 0;
  let webPort = 0;
  const out = mkdtempSync(join(tmpdir(), "malta-watch-"));

  beforeAll(async () => {
    feedPort = 17000 + Math.floor(Math.random() * 500);
    webPort = feedPort + 600;
    s = new Session({ home: out, feedPort, chat: (async () => '{"choice":"B","confidence":93}') as never });
    await run(s, "/init fork");
    await run(s, "/vault new balanced");
    await run(s, "/deposit 20000 10");
    await run(s, "/brain fast");
    await run(s, "/replay 40 amount");
    const configFile = join(__dirname, "..", "vite.config.ts");
    await build({ configFile, logLevel: "silent", build: { outDir: join(out, "dist") } });
    web = await preview({
      configFile,
      build: { outDir: join(out, "dist") },
      preview: { host: "127.0.0.1", port: webPort, strictPort: true },
      logLevel: "silent",
    });
    browser = await chromium.launch({ executablePath: CHROME });
  }, 900_000);

  afterAll(async () => {
    await browser?.close();
    await new Promise<void>((r) => (web ? web.httpServer.close(() => r()) : r()));
    await s?.close();
  });

  it("feed sends history and the RPC address to any local client", async () => {
    const hello = await new Promise<{ type: string; history: unknown[]; deployment: { rpcUrl: string } }>((resolve, reject) => {
      const ws = new WebSocket(`ws://127.0.0.1:${feedPort}`);
      ws.on("message", (m) => {
        resolve(JSON.parse(String(m)));
        ws.close();
      });
      ws.on("error", reject);
    });
    expect(hello.type).toBe("hello");
    expect(hello.history.length).toBeGreaterThan(30);
    expect(hello.deployment.rpcUrl).toMatch(/^http:\/\/127\.0\.0\.1:/);
  });

  it("renders live decisions, charts, rules and the fee heatmap", async () => {
    const page = await browser.newPage({ viewport: { width: 1400, height: 1100 } });
    await page.goto(`http://127.0.0.1:${webPort}/?feed=ws://127.0.0.1:${feedPort}`);
    await page.getByText("● live").waitFor({ timeout: 20_000 });
    await page.getByText(/cooldown 12h · 2 moves\/day/).waitFor({ timeout: 20_000 }); // from the fork RPC
    const text = await page.locator("body").innerText();
    expect(text).toMatch(/FAST/);
    expect(text).toMatch(/moved|HOOK refused/);
    expect(await page.locator('svg[aria-label="price chart"] path').count()).toBeGreaterThanOrEqual(3);
    expect(await page.locator('svg[aria-label="race chart"] path').count()).toBe(2);
    expect(await page.locator('[title^="bucket "]').count()).toBe(81);

    // New decisions appear without a reload.
    const before = await page.locator(".feed .row").count();
    await run(s, "/tick");
    await page.waitForFunction((n) => document.querySelectorAll(".feed .row").length > n, before, { timeout: 10_000 });

    const png = process.env.MALTA_SCREENSHOT ?? join(out, "watch.png");
    await page.screenshot({ path: png, fullPage: true });
    expect(statSync(png).size).toBeGreaterThan(20_000);
    console.log("screenshot:", png);
    await page.close();
  }, 120_000);
});
