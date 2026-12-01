#!/usr/bin/env bun
// tinyagent — minimal AI coding agent (TypeScript on Bun).
//
// Single entrypoint: flag parsing, session resolution, and the three modes
// (interactive, --prompt, --debug-prompt).

import fs from "node:fs";
import { isatty } from "node:tty";

import {
  type AgentKind,
  agentSpec,
  parseAgentKind,
  validateProviders,
} from "./agents";
import { AgentRuntime } from "./agentloop";
import { newUlid } from "./core";
import { Terminal } from "./editor";
import { callOnce } from "./providers";
import {
  ConfigError,
  MissingKeyError,
  buildRequest,
  errorMessageOf,
  httpErrorMessage,
} from "./providers/types";
import { ensureKeys, runInteractive } from "./repl";
import {
  SessionLog,
  lastSessionId,
  sessionPath,
  sessionStart,
} from "./session";
import { Out, yellow } from "./transcript";

interface Cli {
  agent?: AgentKind;
  resume?: string;
  prompt?: string;
  debugPrompt?: string;
  help?: boolean;
}

function usage(): void {
  process.stdout.write(`tinyagent — minimal AI coding agent (TypeScript on Bun)

  tinyagent                      Start a new coder session in $PWD.
  tinyagent --agent <kind>       Run the session as this agent (coder|planner|explorer).
  tinyagent --resume <id|last>   Resume a prior session with its original agent.
  tinyagent --prompt "…"         Headless: run one turn, print \`session: <path>\` to stderr.
  tinyagent --debug-prompt "…"   Non-streaming one-shot to the coder; raw JSON to stderr.
  tinyagent -h | --help          Show this help.

Providers: TINYAGENT_[<AGENT>_]PROVIDER (openai|anthropic), TINYAGENT_[<AGENT>_]MODEL,
OPENAI_API_KEY / ANTHROPIC_API_KEY, OPENAI_BASE_URL / ANTHROPIC_BASE_URL.
Commands at the prompt: /help, /exit, /quit.
`);
}

function usageError(message: string): never {
  process.stderr.write(message + "\n");
  process.exit(2);
}

function parseArgs(argv: string[]): Cli {
  const cli: Cli = {};
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    const eq = arg.startsWith("--") ? arg.indexOf("=") : -1;
    const flag = eq >= 0 ? arg.slice(0, eq) : arg;
    const inline = eq >= 0 ? arg.slice(eq + 1) : undefined;
    const value = (): string => {
      if (inline !== undefined) return inline;
      if (i + 1 < argv.length) return argv[++i];
      return usageError(`missing value for ${flag}`);
    };
    switch (flag) {
      case "--prompt":
      case "-p":
        cli.prompt = value();
        break;
      case "--agent":
      case "-a": {
        const raw = value();
        const agent = parseAgentKind(raw);
        if (!agent) usageError(`unknown agent: ${raw}`);
        cli.agent = agent;
        break;
      }
      case "--resume":
        cli.resume = value();
        break;
      case "--debug-prompt":
        cli.debugPrompt = value();
        break;
      case "--help":
      case "-h":
        cli.help = true;
        break;
      default:
        usageError(`unknown argument: ${arg}`);
    }
  }
  return cli;
}

// ── --debug-prompt ──────────────────────────────────────────────────────────

async function debugPrompt(text: string): Promise<number> {
  const out = new Out();
  const spec = agentSpec("coder");
  // A handle that is never written: --debug-prompt writes no session file.
  const sess = new SessionLog(newUlid(), process.cwd());
  const runtime = new AgentRuntime(sess, out);
  const tools = runtime.toolsFor("coder");
  try {
    const req = buildRequest(
      spec.provider,
      spec.model,
      runtime.systemPrompt(spec, [], 0),
      [{ role: "user", content: [{ type: "text", text }] }],
      tools,
      1_024,
    );
    const { status, body } = await callOnce(req);
    process.stderr.write(body.endsWith("\n") ? body : body + "\n");
    if (status !== 200) {
      process.stderr.write(
        "error: " + spec.provider + " " + httpErrorMessage(status, body) + "\n",
      );
      return 1;
    }
    return 0;
  } catch (e) {
    if (e instanceof MissingKeyError) {
      process.stderr.write("error: " + e.message + "\n");
      return 2;
    }
    process.stderr.write("error: " + errorMessageOf(String(e)) + "\n");
    return 1;
  }
}

// ── --prompt ────────────────────────────────────────────────────────────────

async function runPrompt(sess: SessionLog, agent: AgentKind, text: string): Promise<number> {
  process.stderr.write(`session: ${sess.path}\n`);
  const out = new Out();
  const runtime = new AgentRuntime(sess, out);
  // SIGINT cancels the turn (and kills a running tool's process group).
  process.on("SIGINT", () => runtime.requestCancel());
  sess.queueSessionStart(agent, agentSpec(agent).model);
  sess.appendMessage("user", agent, [{ type: "text", text }]);
  const result = await runtime.runTurn(agent);
  if (result.stopReason === "cancelled") out.line(yellow("[cancelled]"));
  sess.close();
  return result.stopReason === "end_turn" ? 0 : 1;
}

// ── main ────────────────────────────────────────────────────────────────────

interface ResolvedSession {
  sess: SessionLog;
  agent: AgentKind;
  resumed: boolean;
}

function resolveSession(cli: Cli): ResolvedSession {
  let agent: AgentKind = cli.agent ?? "coder";
  let id = newUlid();
  let cwd = process.cwd();
  let resumed = false;

  if (cli.resume !== undefined) {
    const wanted = cli.resume === "last" ? lastSessionId() : cli.resume;
    if (!wanted || !fs.existsSync(sessionPath(wanted))) {
      usageError(`no session to resume: ${cli.resume}`);
    }
    id = wanted!;
    resumed = true;

    // One agent per session: resume continues with the original one.
    const start = sessionStart(sessionPath(id));
    const original = parseAgentKind(String(start?.agent ?? "coder")) ?? "coder";
    if (cli.agent !== undefined && cli.agent !== original) {
      usageError(
        `--agent ${cli.agent} does not match session ${id} (agent ${original}); one agent per session`,
      );
    }
    agent = original;

    // The session's cwd comes from its `session_start` line.
    const startCwd = typeof start?.cwd === "string" ? start.cwd : "";
    if (startCwd) {
      if (fs.existsSync(startCwd)) {
        process.chdir(startCwd);
        cwd = startCwd;
      } else {
        process.stderr.write(
          `warning: session cwd ${startCwd} no longer exists; staying in ${cwd}\n`,
        );
      }
    }
  }

  return { sess: new SessionLog(id, cwd), agent, resumed };
}

async function main(): Promise<void> {
  const cli = parseArgs(process.argv.slice(2));
  if (cli.help) {
    usage();
    return;
  }

  // An unknown provider value is a startup error (exit 2).
  try {
    validateProviders();
  } catch (e) {
    if (e instanceof ConfigError) usageError("error: " + e.message);
    throw e;
  }

  if (cli.debugPrompt !== undefined && cli.debugPrompt !== "") {
    process.exit(await debugPrompt(cli.debugPrompt));
  }

  const { sess, agent, resumed } = resolveSession(cli);

  if (cli.prompt !== undefined && cli.prompt !== "") {
    // Keys are checked before the session file exists.
    try {
      ensureKeys();
    } catch (e) {
      if (e instanceof MissingKeyError) usageError("error: " + e.message);
      throw e;
    }
    process.exit(await runPrompt(sess, agent, cli.prompt));
  }

  // ── interactive ──
  const out = new Out();
  const runtime = new AgentRuntime(sess, out);
  const interactive = isatty(0) && isatty(1);
  const term = new Terminal();
  if (interactive) term.save();

  const finish = (code: number): never => {
    term.restore();
    sess.close();
    process.exit(code);
  };

  // SIGINT while a request or tool runs cancels it; at a TTY prompt Ctrl-C is
  // a key (raw mode has ISIG off), so a stray signal there is dropped. Without
  // a TTY, SIGINT at the idle read exits 0.
  process.on("SIGINT", () => {
    if (runtime.busy) runtime.requestCancel();
    else if (!interactive) {
      process.stdout.write("\n");
      finish(0);
    }
  });
  for (const sig of ["SIGTERM", "SIGHUP"] as const) {
    process.on(sig, () => {
      term.restore();
      process.removeAllListeners(sig);
      try {
        process.kill(process.pid, sig);
      } catch {
        process.exit(1);
      }
    });
  }

  if (!resumed) sess.queueSessionStart(agent, agentSpec(agent).model);

  await runInteractive({ runtime, sess, agent, resumed, term, onExit: finish });
}

if (import.meta.main) {
  main().catch((e) => {
    if (e instanceof ConfigError) usageError("error: " + e.message);
    process.stderr.write("error: " + (e?.message ?? String(e)) + "\n");
    process.exit(1);
  });
}
