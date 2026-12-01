// Agent specs: prompt + toolset + provider/model resolution.
//
// The markdown prompts are embedded at build time (Bun text imports), so the
// compiled binary reads no files at runtime and ships as one artifact.

import explorerPrompt from "../prompts/explorer.md" with { type: "text" };
import plannerPrompt from "../prompts/planner.md" with { type: "text" };
import coderPrompt from "../prompts/coder.md" with { type: "text" };

import { env } from "./core";
import { ConfigError, type ProviderKind, parseProvider } from "./providers/types";

export type AgentKind = "explorer" | "planner" | "coder";

export const AGENT_KINDS: AgentKind[] = ["explorer", "planner", "coder"];

export const PROMPTS: Record<AgentKind, string> = {
  explorer: explorerPrompt,
  planner: plannerPrompt,
  coder: coderPrompt,
};

export const TOOLSETS: Record<AgentKind, string[]> = {
  explorer: ["bash", "grep", "read", "read_history"],
  planner: [
    "grep",
    "read",
    "read_history",
    "task_create",
    "task_update",
    "task_list",
    "task_get_active",
    "delegate",
  ],
  coder: [
    "bash",
    "grep",
    "read",
    "write",
    "read_history",
    "task_create",
    "task_update",
    "task_list",
    "task_get_active",
    "delegate",
  ],
};

export interface AgentSpec {
  kind: AgentKind;
  provider: ProviderKind;
  model: string;
}

export function parseAgentKind(s: string): AgentKind | null {
  const v = s.trim().toLowerCase();
  return v === "explorer" || v === "planner" || v === "coder" ? v : null;
}

export function defaultModel(provider: ProviderKind, kind: AgentKind): string {
  if (provider === "anthropic") return kind === "explorer" ? "claude-haiku-5-5" : "claude-opus-5-5";
  return "gpt-6-luna";
}

export function resolveProvider(kind: AgentKind): ProviderKind {
  const prefix = "TINYAGENT_" + kind.toUpperCase();
  for (const name of [`${prefix}_PROVIDER`, "TINYAGENT_PROVIDER"]) {
    const v = env(name);
    if (v === undefined) continue;
    const parsed = parseProvider(v);
    if (parsed === null) {
      throw new ConfigError(`${name}=${v} is not a known provider (expected openai or anthropic)`);
    }
    return parsed;
  }
  return "openai";
}

export function resolveModel(kind: AgentKind, provider: ProviderKind): string {
  const prefix = "TINYAGENT_" + kind.toUpperCase();
  return env(`${prefix}_MODEL`) ?? env("TINYAGENT_MODEL") ?? defaultModel(provider, kind);
}

export function agentSpec(kind: AgentKind): AgentSpec {
  const provider = resolveProvider(kind);
  return { kind, provider, model: resolveModel(kind, provider) };
}

/** Every agent resolves cleanly, or this throws ConfigError (a startup error). */
export function validateProviders(): void {
  for (const kind of AGENT_KINDS) resolveProvider(kind);
}

export interface PromptContext {
  pwd: string;
  gitBranch: string | null;
  model: string;
  tasksMd: string;
  toolsMd: string;
}

export function renderPrompt(template: string, ctx: PromptContext): string {
  const values: Record<string, string> = {
    pwd: ctx.pwd,
    git_branch: ctx.gitBranch ?? "no git branch",
    date: new Date().toISOString().slice(0, 10),
    model: ctx.model,
    tools: ctx.toolsMd,
    task: ctx.tasksMd || "none",
    observations: "",
  };
  return template.replace(/\{\{(\w+)\}\}/g, (whole, name: string) => values[name] ?? whole);
}
