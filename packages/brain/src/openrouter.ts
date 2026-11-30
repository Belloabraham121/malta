/**
 * Minimal OpenRouter chat client. The key comes from OPENROUTER_API_KEY (.env) and is never logged.
 * `fetchImpl` is injectable for tests.
 */
export interface ChatMessage {
  role: "system" | "user" | "assistant";
  content: string;
}

export interface ChatOptions {
  model: string;
  messages: ChatMessage[];
  maxTokens?: number;
  timeoutMs?: number;
  /** Retries on 429/5xx with backoff. */
  retries?: number;
  fetchImpl?: typeof fetch;
  apiKey?: string;
}

export class OpenRouterError extends Error {
  constructor(
    message: string,
    readonly status?: number,
  ) {
    super(message);
  }
}

export async function chat(o: ChatOptions): Promise<string> {
  const key = o.apiKey ?? process.env.OPENROUTER_API_KEY;
  if (!key) throw new OpenRouterError("OPENROUTER_API_KEY is not set (put it in .env)");
  const f = o.fetchImpl ?? fetch;
  const retries = o.retries ?? 2;
  let lastErr: unknown;
  for (let attempt = 0; attempt <= retries; attempt++) {
    const ctl = new AbortController();
    const timer = setTimeout(() => ctl.abort(), o.timeoutMs ?? 20_000);
    try {
      const res = await f("https://openrouter.ai/api/v1/chat/completions", {
        method: "POST",
        signal: ctl.signal,
        headers: {
          Authorization: `Bearer ${key}`,
          "Content-Type": "application/json",
          "X-Title": "Malta",
        },
        body: JSON.stringify({
          model: o.model,
          messages: o.messages,
          max_tokens: o.maxTokens ?? 120,
          temperature: 0,
          reasoning: { enabled: false },
        }),
      });
      if (res.status === 429 || res.status >= 500) {
        lastErr = new OpenRouterError(`OpenRouter ${res.status}`, res.status);
        await new Promise((r) => setTimeout(r, 500 * 2 ** attempt));
        continue;
      }
      if (!res.ok) throw new OpenRouterError(`OpenRouter ${res.status}`, res.status);
      const j = (await res.json()) as { choices?: { message?: { content?: string | null } }[] };
      return j.choices?.[0]?.message?.content ?? "";
    } catch (e) {
      lastErr = e;
      if (e instanceof OpenRouterError && e.status && e.status < 500 && e.status !== 429) throw e;
    } finally {
      clearTimeout(timer);
    }
  }
  throw lastErr instanceof Error ? lastErr : new OpenRouterError(String(lastErr));
}

/** Pulls the first JSON object out of a model reply (models sometimes wrap it in text or fences). */
export function extractJson(text: string): unknown {
  const start = text.indexOf("{");
  if (start < 0) return null;
  let depth = 0;
  for (let i = start; i < text.length; i++) {
    if (text[i] === "{") depth++;
    else if (text[i] === "}") {
      depth--;
      if (depth === 0) {
        try {
          return JSON.parse(text.slice(start, i + 1));
        } catch {
          return null;
        }
      }
    }
  }
  return null;
}
