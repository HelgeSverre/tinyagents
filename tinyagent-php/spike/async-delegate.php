<?php

/**
 * SPIKE — async delegation, for lolz. NOT part of the v1 contract (spec says
 * delegation is serial only; this is the forbidden parallel version).
 *
 * Three quirky primitives, zero dependencies:
 *   - pcntl_fork()        → two REAL OS processes = genuine parallelism
 *   - stream_socket_pair  → an anonymous AF_UNIX socket = the fd-as-IPC channel
 *   - Fiber               → a tiny cooperative scheduler inside the coder, so it
 *                           keeps "streaming tokens" WHILE awaiting the delegate
 *
 * The point: coder delegates "map the auth surface" to explorer and does NOT block.
 * It keeps working; explorer runs in parallel; the reply is picked up when it lands.
 *
 *   php spike/async-delegate.php
 */

$T0 = microtime(true);
function clock(): string
{
    global $T0;

    return sprintf('+%05.3fs', microtime(true) - $T0);
}
function say(string $who, string $msg): void
{
    fwrite(STDOUT, sprintf("%s  %-9s %s\n", clock(), $who, $msg));
    // Flush every line: on a TTY stdout is line-buffered, but redirected to a file
    // it's block-buffered — and a child forked mid-buffer inherits a COPY of those
    // pending bytes, so both processes later flush overlapping content → torn,
    // out-of-order, duplicated lines. Flushing keeps the buffer empty at fork time.
    fflush(STDOUT);
}

/* ---- length-prefixed JSON frames over the socket (a 4-byte header + payload) ---- */

function send_frame($sock, array $msg): void
{
    $payload = json_encode($msg);
    fwrite($sock, pack('N', strlen($payload)) . $payload);
    fflush($sock);
}

/** Blocking read of one whole frame (used in the child). null on EOF. */
function read_frame($sock): ?array
{
    $hdr = '';
    while (strlen($hdr) < 4) {
        $chunk = fread($sock, 4 - strlen($hdr));
        if ($chunk === '' || $chunk === false) {
            return null;
        }
        $hdr .= $chunk;
    }
    $len = unpack('N', $hdr)[1];
    $buf = '';
    while (strlen($buf) < $len) {
        $chunk = fread($sock, $len - strlen($buf));
        if ($chunk === '' || $chunk === false) {
            return null;
        }
        $buf .= $chunk;
    }

    return json_decode($buf, true);
}

/* ----------------------- a ~40-line Fiber scheduler ----------------------- */

/** Inside a fiber: yield until $stream is readable, without blocking the others. */
function await_readable($stream): void
{
    Fiber::suspend(['op' => 'read', 'stream' => $stream]);
}

/** Inside a fiber: yield for ~$ms, letting other fibers run meanwhile. */
function nap(int $ms): void
{
    Fiber::suspend(['op' => 'delay', 'ms' => $ms]);
}

final class Scheduler
{
    private SplQueue $ready;

    /** @var array<int, array{0: resource, 1: Fiber}> */
    private array $readers = [];

    /** @var list<array{0: float, 1: Fiber}> */
    private array $timers = [];

    public function __construct()
    {
        $this->ready = new SplQueue();
    }

    public function go(callable $fn): void
    {
        $this->ready->enqueue(new Fiber($fn));
    }

    public function run(): void
    {
        while (! $this->ready->isEmpty() || $this->readers || $this->timers) {
            while (! $this->ready->isEmpty()) {
                $fiber = $this->ready->dequeue();
                $cmd = $fiber->isStarted() ? $fiber->resume() : $fiber->start();
                if (! $fiber->isTerminated()) {
                    $this->park($fiber, $cmd);
                }
            }
            $this->tick();
        }
    }

    /** File the just-suspended fiber under what it's waiting for. */
    private function park(Fiber $fiber, mixed $cmd): void
    {
        if (is_array($cmd) && $cmd['op'] === 'read') {
            $this->readers[(int) $cmd['stream']] = [$cmd['stream'], $fiber];
        } elseif (is_array($cmd) && $cmd['op'] === 'delay') {
            $this->timers[] = [microtime(true) + $cmd['ms'] / 1000, $fiber];
        } else {
            $this->ready->enqueue($fiber); // bare yield → round-robin
        }
    }

    /** One event-loop turn: select on fds + fire due timers. */
    private function tick(): void
    {
        $now = microtime(true);
        $timeout = 0.20;
        foreach ($this->timers as [$wake]) {
            $timeout = min($timeout, max(0.0, $wake - $now));
        }

        $reads = array_column($this->readers, 0);
        if ($reads) {
            $w = $e = [];
            if (@stream_select($reads, $w, $e, 0, (int) ($timeout * 1_000_000))) {
                foreach ($reads as $r) {
                    [, $fiber] = $this->readers[(int) $r];
                    unset($this->readers[(int) $r]);
                    $this->ready->enqueue($fiber);
                }
            }
        } elseif ($this->timers) {
            usleep(max(1000, (int) ($timeout * 1_000_000)));
        }

        $now = microtime(true);
        foreach ($this->timers as $i => [$wake, $fiber]) {
            if ($wake <= $now) {
                unset($this->timers[$i]);
                $this->ready->enqueue($fiber);
            }
        }
    }
}

/* ------------------------------- the agents ------------------------------- */

/** Parent process. Streams its own work while an async delegate is in flight. */
function coder($sock): void
{
    stream_set_blocking($sock, false); // so the scheduler, not fread, decides when we wait
    $loop = new Scheduler();
    $delegateDone = false;

    // Fiber 1: keep "streaming tokens" — proves we are NOT blocked on the delegate.
    $loop->go(function () use (&$delegateDone) {
        $thought = ['I', 'will', 'wire', 'OAuth', 'once', 'the', 'map', 'is', 'back'];
        foreach ($thought as $i => $tok) {
            say('coder', "streaming token #{$i}: \"{$tok}\"");
            nap(110);
        }
        say('coder', $delegateDone ? 'done (reply already in)' : 'done streaming — still awaiting reply');
    });

    // Fiber 2: fire the delegate and await the reply WITHOUT blocking fiber 1.
    $loop->go(function () use ($sock, &$delegateDone) {
        say('coder', '→ delegate(explorer, "map the auth surface") — not blocking!');
        send_frame($sock, ['brief' => 'map the auth surface']);

        await_readable($sock);
        $reply = read_frame_nb($sock);
        $delegateDone = true;
        say('coder', "← got delegate result: {$reply['summary']}");
        say('coder', 'incorporating findings into the plan ✓');
    });

    $loop->run();
}

/** Non-blocking frame read for the parent (socket is in non-blocking mode). */
function read_frame_nb($sock): ?array
{
    // After select said "readable", the small frame is here in one go for a spike.
    $hdr = fread($sock, 4);
    if ($hdr === '' || $hdr === false || strlen($hdr) < 4) {
        return null;
    }
    $len = unpack('N', $hdr)[1];
    $buf = '';
    while (strlen($buf) < $len) {
        $chunk = fread($sock, $len - strlen($buf));
        if ($chunk === false) {
            break;
        }
        $buf .= $chunk;
    }

    return json_decode($buf, true);
}

/** Child process. Receives a brief, "works" in visible steps, replies over the fd. */
function explorer($sock): void
{
    $req = read_frame($sock);
    say('explorer', "received brief: \"{$req['brief']}\" — starting recon");

    foreach (['rg -l oauth', 'rg -l session', 'read auth/*.php'] as $step) {
        usleep(160_000); // simulate a tool call; runs in PARALLEL with coder's tokens
        say('explorer', "  ⊙ {$step}");
    }

    send_frame($sock, ['summary' => 'auth lives in 4 files: Guard, Session, Token, Middleware']);
    say('explorer', 'sent summary, exiting');
}

/* -------------------------------- main ----------------------------------- */

[$parentSock, $childSock] = stream_socket_pair(STREAM_PF_UNIX, STREAM_SOCK_STREAM, STREAM_IPPROTO_IP);

$pid = pcntl_fork();
if ($pid === -1) {
    fwrite(STDERR, "fork failed\n");
    exit(1);
}

if ($pid === 0) {
    // child = explorer
    fclose($parentSock);
    explorer($childSock);
    exit(0);
}

// parent = coder
fclose($childSock);
say('main', "forked explorer as pid {$pid}; coder and explorer now run concurrently");
coder($parentSock);
pcntl_waitpid($pid, $status);
say('main', 'explorer reaped — async delegation complete');
