/** Text charts for the terminal dashboard. Pure functions: strings in, strings out. */

export interface Line {
  values: (number | null)[];
  char: string;
}

export interface Band {
  lower: number[];
  upper: number[];
  char: string;
}

/**
 * Plots lines (and an optional band) into a width x height grid of characters. Later lines draw on top.
 * Values are resampled to the width. Returns one string per row, top row first.
 */
export function plot(
  lines: Line[],
  width: number,
  height: number,
  band?: Band,
  marks: number[] = [],
  markChar = "●",
  /** "all": scale to lines and band. "lines": scale to the lines only; the band is clipped. */
  fit: "all" | "lines" = "all",
): string[] {
  const grid: string[][] = Array.from({ length: height }, () => Array.from({ length: width }, () => " "));
  const all: number[] = [];
  for (const l of lines) for (const v of l.values) if (v !== null && Number.isFinite(v)) all.push(v);
  if (band && fit === "all") all.push(...band.lower, ...band.upper);
  if (all.length === 0 || width < 2 || height < 2) return grid.map((r) => r.join(""));
  let lo = Math.min(...all);
  let hi = Math.max(...all);
  if (hi === lo) {
    hi += 1;
    lo -= 1;
  }
  if (fit === "lines") {
    const pad = (hi - lo) * 0.15;
    hi += pad;
    lo -= pad;
  }
  const row = (v: number) => clamp(Math.round(((hi - v) / (hi - lo)) * (height - 1)), 0, height - 1);
  const n = Math.max(...lines.map((l) => l.values.length), band ? band.lower.length : 0);
  const at = <T,>(arr: T[], x: number): T | undefined => arr[Math.min(arr.length - 1, Math.floor((x / Math.max(1, width - 1)) * (arr.length - 1)))];

  if (band && band.lower.length) {
    for (let x = 0; x < width; x++) {
      const l = at(band.lower, x)!;
      const u = at(band.upper, x)!;
      for (let y = row(u); y <= row(l); y++) grid[y]![x] = band.char;
    }
  }
  for (const line of lines) {
    if (!line.values.length) continue;
    for (let x = 0; x < width; x++) {
      const v = at(line.values, x);
      if (v === null || v === undefined || !Number.isFinite(v)) continue;
      grid[row(v)]![x] = line.char;
    }
  }
  if (n > 1) {
    for (const i of marks) {
      const x = clamp(Math.round((i / (n - 1)) * (width - 1)), 0, width - 1);
      const v = lines[0]?.values[i];
      if (v !== null && v !== undefined) grid[row(v)]![x] = markChar;
    }
  }
  return grid.map((r) => r.join(""));
}

const BARS = " ▁▂▃▄▅▆▇█";

/** One-row bar strip (heatmap): each value becomes one block character scaled to the max. */
export function bars(values: number[], width: number): string {
  if (!values.length) return "";
  const max = Math.max(...values, 0);
  let s = "";
  for (let x = 0; x < width; x++) {
    const v = values[Math.min(values.length - 1, Math.floor((x / Math.max(1, width)) * values.length))]!;
    s += max <= 0 ? BARS[0] : BARS[Math.round((v / max) * (BARS.length - 1))];
  }
  return s;
}

/** Multi-row bar chart (taller heatmap). */
export function barChart(values: number[], width: number, height: number): string[] {
  const rows: string[] = [];
  const max = Math.max(...values, 0);
  const cols = Array.from({ length: width }, (_, x) => values[Math.min(values.length - 1, Math.floor((x / Math.max(1, width)) * values.length))] ?? 0);
  for (let y = height - 1; y >= 0; y--) {
    let r = "";
    for (const v of cols) {
      const h = max <= 0 ? 0 : (v / max) * height;
      const full = h - y;
      r += full >= 1 ? "█" : full > 0 ? BARS[Math.max(1, Math.round(full * 8))] : " ";
    }
    rows.push(r);
  }
  return rows;
}

export function pct(x: number, digits = 4): string {
  return `${x >= 0 ? "+" : ""}${x.toFixed(digits)}%`;
}

function clamp(v: number, a: number, b: number) {
  return Math.max(a, Math.min(b, v));
}
