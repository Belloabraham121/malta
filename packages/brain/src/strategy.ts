import { readFileSync } from "node:fs";
import { parse } from "yaml";
import { z } from "zod";

/** Default OpenRouter models: a fast "System 1" picker and a slower reasoner (both free tier). */
export const DEFAULT_FAST_MODEL = "nvidia/nemotron-3.5-lightning:free";
export const DEFAULT_SLOW_MODEL = "nvidia/nemotron-3-ultra-550b-a55b:free";

const pct = z
  .union([z.number(), z.string().regex(/^-?\d+(\.\d+)?%$/)])
  .transform((v) => (typeof v === "number" ? v : Number(v.slice(0, -1))));
const duration = z
  .union([z.number().int().nonnegative(), z.string().regex(/^\d+(s|m|h|d)$/)])
  .transform((v) => {
    if (typeof v === "number") return v;
    const n = Number(v.slice(0, -1));
    return n * { s: 1, m: 60, h: 3600, d: 86400 }[v.slice(-1) as "s" | "m" | "h" | "d"];
  });
const beats = z.object({ by: pct, for: duration }).strict();

/** malta.yaml (docs/design/brains.md "Strategy file"). Unknown keys are refused. */
export const strategySchema = z
  .object({
    vault: z.string().regex(/^0x[0-9a-fA-F]{40}$/),
    brain: z.enum(["rules", "fast", "llm"]).default("fast"),
    fallback: z.enum(["llm", "hold"]).default("llm"),
    ghosts: z.array(z.union([z.number().int().nonnegative(), z.string().regex(/^\d+$/)])).default([]),
    rules: z
      .object({
        exit_if_loss_vs_hold: pct.default(5),
        shift_if_out_of_range: duration.default(1800),
        shift_if_ghost_beats_me: beats.default({ by: 20, for: 21600 }),
        migrate_if_pool_beats_me: beats.default({ by: 30, for: 43200 }),
        shrink_if_falling_days: z.number().int().positive().default(3),
      })
      .strict()
      .default({
        exit_if_loss_vs_hold: 5,
        shift_if_out_of_range: 1800,
        shift_if_ghost_beats_me: { by: 20, for: 21600 },
        migrate_if_pool_beats_me: { by: 30, for: 43200 },
        shrink_if_falling_days: 3,
      }),
    fast: z
      .object({ model: z.string().default(DEFAULT_FAST_MODEL), min_confidence: z.number().min(0).max(1).default(0.8) })
      .strict()
      .default({ model: DEFAULT_FAST_MODEL, min_confidence: 0.8 }),
    llm: z.object({ model: z.string().default(DEFAULT_SLOW_MODEL) }).strict().default({ model: DEFAULT_SLOW_MODEL }),
  })
  .strict();

export type Strategy = z.infer<typeof strategySchema>;

const SECRET_KEY = /(private[_-]?key|secret|mnemonic|seed|api[_-]?key|password)/i;

/** Parses a strategy file. Refuses any field that looks like a secret: keys belong in .env only. */
export function parseStrategy(text: string): Strategy {
  const raw = parse(text) as unknown;
  findSecrets(raw, "");
  const r = strategySchema.safeParse(raw);
  if (!r.success) {
    const msg = r.error.issues.map((i) => `${i.path.join(".") || "(root)"}: ${i.message}`).join("; ");
    throw new Error(`malta.yaml is not valid: ${msg}`);
  }
  return r.data;
}

export function loadStrategy(path: string): Strategy {
  return parseStrategy(readFileSync(path, "utf8"));
}

function findSecrets(v: unknown, path: string): void {
  if (v && typeof v === "object") {
    for (const [k, child] of Object.entries(v)) {
      if (SECRET_KEY.test(k)) throw new Error(`malta.yaml must not contain secrets ("${path}${k}"). Put keys in .env.`);
      findSecrets(child, `${path}${k}.`);
    }
  } else if (typeof v === "string" && /^(0x)?[0-9a-fA-F]{64}$/.test(v)) {
    throw new Error(`malta.yaml has a value at "${path.slice(0, -1)}" that looks like a private key. Put keys in .env.`);
  } else if (typeof v === "string" && v.startsWith("sk-")) {
    throw new Error(`malta.yaml has an API key at "${path.slice(0, -1)}". Put keys in .env.`);
  }
}
