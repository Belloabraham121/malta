import { buildMove } from "./moves.js";
import { chat, extractJson, type ChatOptions } from "./openrouter.js";
import { describeState } from "./describe.js";
import { CHOICES, type BrainAnswer, type BrainContext, type Choice } from "./types.js";

const LETTERS = ["A", "B", "C", "D", "E"] as const;

export function fastPrompt(ctx: BrainContext): string {
  return [
    "You are a fast decision function for a Uniswap v4 liquidity manager.",
    'Reply with JSON only: {"choice":"<letter>","confidence":<0-100>}',
    "",
    describeState(ctx),
    "",
    "Options: A=hold B=shift to best ghost range C=shrink by half D=move to the other pool E=exit to the safe token",
  ].join("\n");
}

/** Parses the fast brain's reply. Returns null on anything malformed. */
export function parseFast(text: string): { choice: Choice; confidence: number } | null {
  const j = extractJson(text) as { choice?: unknown; confidence?: unknown } | null;
  if (!j || typeof j.choice !== "string" || typeof j.confidence !== "number") return null;
  const i = LETTERS.indexOf(j.choice.trim().toUpperCase() as (typeof LETTERS)[number]);
  if (i < 0 || !Number.isFinite(j.confidence)) return null;
  const c = j.confidence > 1 ? j.confidence / 100 : j.confidence;
  if (c < 0 || c > 1) return null;
  return { choice: CHOICES[i]!, confidence: c };
}

/**
 * System 1 brain on OpenRouter (replaces Jeff): one cheap call, a letter and a confidence.
 * Abstains (proposal null) when unsure, when the answer is malformed, or when the call fails.
 */
export async function fastBrain(
  ctx: BrainContext,
  o: { model: string; minConfidence: number; chat?: (o: ChatOptions) => Promise<string> },
): Promise<BrainAnswer> {
  const t0 = Date.now();
  const call = o.chat ?? chat;
  let text: string;
  try {
    text = await call({ model: o.model, messages: [{ role: "user", content: fastPrompt(ctx) }], maxTokens: 40, timeoutMs: 15_000 });
  } catch (e) {
    return { brain: "fast", proposal: null, note: `call failed: ${(e as Error).message}`, ms: Date.now() - t0 };
  }
  const p = parseFast(text);
  const ms = Date.now() - t0;
  if (!p) return { brain: "fast", proposal: null, note: "malformed answer", ms };
  if (p.confidence < o.minConfidence) {
    return { brain: "fast", proposal: null, note: `abstained: ${p.choice} at ${p.confidence.toFixed(2)}`, ms };
  }
  const move = buildMove(p.choice, ctx);
  if (!move) return { brain: "fast", proposal: null, note: `${p.choice} has no target`, ms };
  return {
    brain: "fast",
    proposal: { brain: "fast", choice: p.choice, move, confidence: p.confidence, reason: `fast pick at ${p.confidence.toFixed(2)}` },
    note: `${p.choice} ${p.confidence.toFixed(2)}`,
    ms,
  };
}
