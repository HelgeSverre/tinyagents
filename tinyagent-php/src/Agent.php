<?php

namespace TinyAgent;

use RuntimeException;

class Agent
{
    protected SessionLog $log;
    private bool $started = false;

    // Asymmetric visibility (8.4): the status line reads these; only the agent mutates them.
    public private(set) string $cwd;
    public private(set) string $agent = 'coder';

    public function __construct(bool $debug = false)
    {
        // getcwd() returns false (not null) on failure, so ?: not ?? for the fallback.
        $this->cwd = getcwd() ?: ($_SERVER['HOME'] ?? throw new RuntimeException('cannot determine current working directory'));
        $this->log = new SessionLog(self::sessionDir(), $this->ulid(), debug: $debug);
    }

    /**
     * Set the session working directory AND chdir into it, so every tool inherits it.
     * Must be called before the first ask(): session_start records cwd, and the
     * append-only log can't be rewritten if cwd changes after the session begins.
     */
    public function cwd(string $path): self
    {
        if ($this->started) {
            throw new RuntimeException('cwd() must be called before the first ask()');
        }

        $this->cwd = rtrim($path, '/') ?: '/';
        if (! chdir($this->cwd)) {
            throw new RuntimeException("cannot chdir to {$this->cwd}");
        }

        return $this;
    }

    public function ask(string $prompt): self
    {
        // session_start is written lazily, on the first ask, so it captures the
        // final cwd (after any cwd() call) rather than the launch dir.
        if (! $this->started) {
            $this->started = true;
            (void) $this->log->append([
                'type' => 'session_start',
                'agent' => $this->agent,
                'cwd' => $this->cwd,
            ]);
        }

        // Persist eagerly (also mirrors into the in-memory window). (void) acks #[\NoDiscard].
        // No cwd here: it's a session-level fact (session_start), not a per-message one.
        (void) $this->log->append([
            'type' => 'message',
            'agent' => $this->agent,
            'role' => 'user',
            'content' => $prompt,
        ]);

        // Build provider-bound messages from the window. Hoist $agent: the pipe stages
        // are `static` closures and can't see $this. NB: arrow fns on the RHS of |>
        // must be parenthesized in 8.5, else the arrow body swallows the next |>.
        $agent = $this->agent;
        $messages = $this->log->window()
                // per-agent filter: never mix sub-agent entries into one request (the 400 gotcha)
                |> (static fn ($e) => array_filter($e, static fn ($x) => ($x['agent'] ?? null) === $agent && ($x['type'] ?? null) === 'message'))
                |> array_values(...)
                |> (static fn ($e) => array_map(static fn ($x) => ['role' => $x['role'], 'content' => $x['content']], $e));

        // Per-turn: trim the window, rotating overflow toward the history_manifest.
        $this->log->trimWindow();

        // Provider streaming call goes here (next implementation step).
        fwrite(STDOUT, sprintf(
            "[%s] assembled %d message(s) — provider wiring is the next step\n",
            $this->agent,
            count($messages),
        ));

        return $this;
    }

    /** Sessions live under ~/.tinyagent/sessions (spec §Data model). */
    private static function sessionDir(): string
    {
        return ($_SERVER['HOME'] ?? getcwd()) . '/.tinyagent/sessions';
    }

    private function ulid(): string
    {
        // Crockford-ish base32, time-prefixed; good enough for a session filename.
        // NOT a spec ULID (no monotonic counter) — swap before it matters.
        return strtoupper(base_convert((string)hrtime(true), 10, 32)) . bin2hex(random_bytes(5));
    }
}
