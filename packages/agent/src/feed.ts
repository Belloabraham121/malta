import { WebSocketServer, type WebSocket } from "ws";
import type { DecisionRecord } from "./log.js";

export type FeedMessage =
  | { type: "hello"; vault: string; history: DecisionRecord[]; deployment: unknown }
  | { type: "decision"; record: DecisionRecord }
  | { type: "status"; paused: boolean; brain: string; block: string };

const LOOPBACK = new Set(["127.0.0.1", "::1", "localhost"]);

/** Live feed for the CLI and Malta Watch (docs/design/cli-and-watch.md). Loopback only, read-only. */
export class Feed {
  private wss: WebSocketServer | null = null;
  private readonly clients = new Set<WebSocket>();

  constructor(
    readonly host: string,
    readonly port: number,
    private readonly hello: () => FeedMessage,
  ) {
    if (!LOOPBACK.has(host)) throw new Error(`feed must bind to localhost, not ${host}`);
  }

  async start(): Promise<void> {
    await new Promise<void>((resolve, reject) => {
      const wss = new WebSocketServer({ host: this.host, port: this.port });
      wss.once("listening", () => resolve());
      wss.once("error", reject);
      wss.on("connection", (ws) => {
        this.clients.add(ws);
        ws.send(stringify(this.hello()));
        ws.on("close", () => this.clients.delete(ws));
        // Read-only: incoming messages are ignored.
      });
      this.wss = wss;
    });
  }

  broadcast(m: FeedMessage) {
    const s = stringify(m);
    for (const c of this.clients) if (c.readyState === c.OPEN) c.send(s);
  }

  async stop() {
    for (const c of this.clients) c.terminate();
    await new Promise<void>((r) => (this.wss ? this.wss.close(() => r()) : r()));
  }
}

function stringify(m: unknown) {
  return JSON.stringify(m, (_k, v) => (typeof v === "bigint" ? v.toString() : v));
}
