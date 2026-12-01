// Shared primitives: identifiers, time, paths, bytes, display widths.
//
// Everything provider- or terminal-shaped lives elsewhere; this module stays
// dependency-free so any other module can import it.

import fs from "node:fs";
import os from "node:os";
import path from "node:path";

export type Json = null | boolean | number | string | Json[] | { [k: string]: Json };

// ── identity ────────────────────────────────────────────────────────────────

const CROCKFORD = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";

/** 26-char Crockford base32 ULID: 48-bit ms timestamp ‖ 80 random bits. */
export function newUlid(): string {
  let ts = Date.now();
  const time = new Array<string>(10);
  for (let i = 9; i >= 0; i--) {
    time[i] = CROCKFORD[ts % 32];
    ts = Math.floor(ts / 32);
  }
  let rand = "";
  for (let i = 0; i < 16; i++) rand += CROCKFORD[Math.floor(Math.random() * 32)];
  return time.join("") + rand;
}

/** RFC 3339 UTC with milliseconds: `2026-11-30T09:04:24.123Z`. */
export function nowIso(): string {
  return new Date().toISOString();
}

export function callId(): string {
  return "toolu_" + newUlid();
}

// ── configuration ───────────────────────────────────────────────────────────

/** An empty variable counts as unset, everywhere except OPENAI_REASONING_EFFORT. */
export function env(name: string): string | undefined {
  const v = process.env[name];
  return v === undefined || v === "" ? undefined : v;
}

export function envInt(name: string, fallback: number): number {
  const v = env(name);
  if (v === undefined) return fallback;
  const n = Number.parseInt(v.trim(), 10);
  return Number.isFinite(n) ? n : fallback;
}

export function contextWindow(): number {
  return envInt("TINYAGENT_CONTEXT_WINDOW", 1_000_000);
}

// ── paths ───────────────────────────────────────────────────────────────────

export function homeDir(): string {
  return env("HOME") ?? os.homedir();
}

export function homeShorten(p: string): string {
  const home = homeDir();
  return home && p.startsWith(home) ? "~" + p.slice(home.length) : p;
}

/** Mode 0700: sessions and task lists contain tool output. */
export function ensurePrivateDir(dir: string): void {
  if (!fs.existsSync(dir)) fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
}

export function sessionsDir(): string {
  const root = path.join(homeDir(), ".tinyagent");
  ensurePrivateDir(root);
  const sessions = path.join(root, "sessions");
  ensurePrivateDir(sessions);
  return sessions;
}

export function writePrivateFile(file: string, content: string): void {
  fs.writeFileSync(file, content, { mode: 0o600 });
  fs.chmodSync(file, 0o600);
}

/** Branch from the nearest `.git` (directory or worktree file); short sha when
 *  detached; `null` outside a git repository. */
export function gitBranchOf(dir: string): string | null {
  let d = path.resolve(dir);
  for (;;) {
    const dotGit = path.join(d, ".git");
    let gitDir = "";
    try {
      const st = fs.statSync(dotGit);
      if (st.isDirectory()) {
        gitDir = dotGit;
      } else if (st.isFile()) {
        const raw = fs.readFileSync(dotGit, "utf8").trim();
        if (raw.startsWith("gitdir:")) {
          gitDir = raw.slice("gitdir:".length).trim();
          if (!path.isAbsolute(gitDir)) gitDir = path.join(d, gitDir);
        }
      }
    } catch {
      /* no .git here */
    }
    if (gitDir) {
      try {
        const head = fs.readFileSync(path.join(gitDir, "HEAD"), "utf8").trim();
        if (head.startsWith("ref: refs/heads/")) return head.slice("ref: refs/heads/".length);
        if (head.length >= 7) return head.slice(0, 7);
      } catch {
        /* unreadable HEAD */
      }
      return null;
    }
    const parent = path.dirname(d);
    if (parent === d) return null;
    d = parent;
  }
}

// ── text ────────────────────────────────────────────────────────────────────

/** `999`, `1k`, `1.2k`, `12.3k`, `1M`, `1.5M`: one decimal, half up, `.0` dropped. */
export function fmtTokens(n: number): string {
  const scaled = (value: number, unit: number, suffix: string): string => {
    const tenths = Math.floor((value * 10 + unit / 2) / unit);
    const whole = Math.floor(tenths / 10);
    const frac = tenths % 10;
    return whole + (frac ? "." + frac : "") + suffix;
  };
  if (n < 1_000) return String(n);
  if (n < 1_000_000) return scaled(n, 1_000, "k");
  return scaled(n, 1_000_000, "M");
}

/** Number of lines in `s`: one per `\n`, plus one for an unterminated tail. */
export function lineCount(s: string): number {
  let n = 0;
  for (let i = 0; i < s.length; i++) if (s[i] === "\n") n++;
  if (s.length > 0 && !s.endsWith("\n")) n++;
  return n;
}

/** One-line summary text: newlines become spaces, longer than `n` codepoints →
 *  the first `n-1` plus `…`. */
export function clip(s: string, n: number): string {
  const flat = s.replace(/\r?\n/g, " ");
  const cps = Array.from(flat);
  return cps.length > n ? cps.slice(0, n - 1).join("") + "…" : flat;
}

/** The spec's display-width table, nothing more. */
export function charWidth(cp: number): number {
  if ((cp >= 0x0300 && cp <= 0x036f) || (cp >= 0x200b && cp <= 0x200f) || (cp >= 0xfe00 && cp <= 0xfe0f))
    return 0;
  if (
    (cp >= 0x1100 && cp <= 0x115f) ||
    (cp >= 0x2e80 && cp <= 0x303e) ||
    (cp >= 0x3041 && cp <= 0x33ff) ||
    (cp >= 0x3400 && cp <= 0x4dbf) ||
    (cp >= 0x4e00 && cp <= 0x9fff) ||
    (cp >= 0xa000 && cp <= 0xa4cf) ||
    (cp >= 0xac00 && cp <= 0xd7a3) ||
    (cp >= 0xf900 && cp <= 0xfaff) ||
    (cp >= 0xfe30 && cp <= 0xfe4f) ||
    (cp >= 0xff00 && cp <= 0xff60) ||
    (cp >= 0xffe0 && cp <= 0xffe6) ||
    (cp >= 0x1f300 && cp <= 0x1f64f) ||
    (cp >= 0x1f900 && cp <= 0x1f9ff) ||
    (cp >= 0x20000 && cp <= 0x3fffd)
  )
    return 2;
  return 1;
}

/** Truncate tool output at 100 KB / 2000 lines. */
export const MAX_TOOL_BYTES = 100_000;
export const MAX_TOOL_LINES = 2_000;

export function truncateOutput(s: string): { body: string; truncated: boolean; originalBytes: number } {
  const originalBytes = Buffer.byteLength(s, "utf8");
  const lines = lineCount(s);
  if (originalBytes <= MAX_TOOL_BYTES && lines <= MAX_TOOL_LINES) {
    return { body: s, truncated: false, originalBytes };
  }
  let out = "";
  let kept = 0;
  let bytes = 0;
  for (const ch of s) {
    if (bytes + Buffer.byteLength(ch, "utf8") > MAX_TOOL_BYTES) break;
    if (ch === "\n") {
      kept++;
      if (kept > MAX_TOOL_LINES) break;
    }
    out += ch;
    bytes += Buffer.byteLength(ch, "utf8");
  }
  out += `\n\n[... truncated; original_bytes=${originalBytes} ...]`;
  return { body: out, truncated: true, originalBytes };
}
