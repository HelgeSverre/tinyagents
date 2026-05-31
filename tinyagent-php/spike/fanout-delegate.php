<?php

/**
 * SPIKE 2 — fan-out delegation, for lolz. Doubly forbidden: the spec says
 * delegation is serial AND single (no delegate_many). This forks N explorers at
 * once, races them over N file descriptors, and merges every reply.
 *
 *   coder ──┬─ fork ─► explorer#0  (rg oauth)      ─┐
 *           ├─ fork ─► explorer#1  (rg session)    ─┤  N anonymous AF_UNIX
 *           ├─ fork ─► explorer#2  (read configs)  ─┤  sockets, one per child
 *           └─ fork ─► explorer#3  (grep csrf)     ─┘
 *                         │
 *      one stream_select() over all N fds ─► results arrive in COMPLETION order,
 *      first-back is declared the winner, coder keeps streaming throughout, then
 *      all replies are merged once the last child reports.
 *
 * Zero dependencies: pcntl_fork + stream_socket_pair + Fiber + stream_select.
 *
 *   php spike/fanout-delegate.php
 */

$T0 = microtime(true);
function clock(): string
{
    global $T0;

    return sprintf('+%05.3fs', microtime(true) - $T0);
}
function say(string $who, string $msg): void
{
    fwrite(STDOUT, sprintf("%s  %-11s %s\n", clock(), $who, $msg));
    fflush(STDOUT); // empty the buffer so a fork never duplicates pending bytes
}

/* ---- length-prefixed JSON frames (4-byte big-endian header + payload) ---- */

function send_frame($sock, array $msg): void
{
    $payload = json_encode($msg);
    fwrite($sock, pack('N', strlen($payload)) . $payload);
    fflush($sock);
}

/** Blocking whole-frame read (children use this — they have nothing else to do). */
function read_frame($sock): ?array
{
    $need = static function (int $n) use ($sock): ?string {
        $buf = '';
        while (strlen($buf) < $n) {
            $chunk = fread($sock, $n - strlen($buf));
            if ($chunk === '' || $chunk === false) {
                return null;
            }
            $buf .= $chunk;
        }

        return $buf;
    };
    $hdr = $need(4);
    if ($hdr === null) {
        return null;
    }

    $body = $need(unpack('N', $hdr)[1]);

    return $body === null ? null : json_decode($body, true);
}

/* ----------------------- the ~40-line Fiber scheduler --------------------- */

function await_readable($stream): void
{
    Fiber::suspend(['op' => 'read', 'stream' => $stream]);
}
function nap(int $ms): void
{
    Fiber::suspend(['op' => 'delay', 'ms' => $ms]);
}

final class Scheduler
{
    private SplQueue $ready;

    private array $readers = [];   // (int)stream => [stream, Fiber]

    private array $timers = [];    // [wakeAt, Fiber]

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

    private function park(Fiber $fiber, mixed $cmd): void
    {
        if (is_array($cmd) && $cmd['op'] === 'read') {
            $this->readers[(int) $cmd['stream']] = [$cmd['stream'], $fiber];
        } elseif (is_array($cmd) && $cmd['op'] === 'delay') {
            $this->timers[] = [microtime(true) + $cmd['ms'] / 1000, $fiber];
        } else {
            $this->ready->enqueue($fiber);
        }
    }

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
                foreach ($reads as $r) {        // every fd select reported ready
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

/** Non-blocking frame read after select() says a socket is readable. */
function recv_frame_nb($sock): ?array
{
    $hdr = fread($sock, 4);
    if (strlen((string) $hdr) < 4) {
        return null;
    }
    $len = unpack('N', $hdr)[1];
    $buf = '';
    while (strlen($buf) < $len) {
        $chunk = fread($sock, $len - strlen($buf));
        if ($chunk === false || $chunk === '') {
            break;
        }
        $buf .= $chunk;
    }

    return json_decode($buf, true);
}

/* ------------------------------ the explorers ----------------------------- */

/** The briefs we fan out. work_ms makes them finish out of fork order on purpose. */
const BRIEFS = [
    ['tool' => 'rg -l oauth',        'work_ms' => 520, 'finding' => 'OAuth flow in Guard.php, Token.php'],
    ['tool' => 'rg -l session',      'work_ms' => 240, 'finding' => 'sessions in Session.php (winner-ish)'],
    ['tool' => 'read config/*.php',  'work_ms' => 700, 'finding' => '3 auth providers configured'],
    ['tool' => 'grep -r csrf src/',  'work_ms' => 380, 'finding' => 'CSRF middleware on all POST routes'],
];

/** Child process: do the brief's "work", reply over the fd, exit. */
function explorer(int $id, $sock): void
{
    $brief = BRIEFS[$id];
    usleep($brief['work_ms'] * 1000);       // runs concurrently with every sibling + coder
    send_frame($sock, ['id' => $id, 'tool' => $brief['tool'], 'finding' => $brief['finding'], 'ms' => $brief['work_ms']]);
    exit(0);
}

/* -------------------------- the coder (parent) ---------------------------- */

/**
 * @param  array<int, resource>  $socks  child id => parent-side socket
 */
function coder(array $socks): array
{
    foreach ($socks as $s) {
        stream_set_blocking($s, false);
    }

    $loop = new Scheduler();
    $results = [];
    $order = 0;

    // Fiber A: coder keeps "thinking out loud" — proof it's never blocked.
    $loop->go(function () {
        foreach (['weighing', 'the', 'auth', 'redesign', 'while', 'recon', 'runs'] as $i => $tok) {
            say('coder', "  …token #{$i}: \"{$tok}\"");
            nap(130);
        }
    });

    // Fiber B..B+N: one collector per child socket. Each awaits ITS OWN fd, so the
    // scheduler's single stream_select races all of them; whoever's data lands first
    // resumes first → completion-order results, no fork-order bias.
    foreach ($socks as $id => $sock) {
        $loop->go(function () use ($id, $sock, &$results, &$order) {
            await_readable($sock);
            $reply = recv_frame_nb($sock);
            $rank = ++$order;
            $tag = $rank === 1 ? '🏆 FIRST BACK' : "#$rank";
            say('collector', sprintf('%s ← explorer#%d (%s, %dms): %s', $tag, $id, $reply['tool'], $reply['ms'], $reply['finding']));
            $results[$id] = $reply;
            fclose($sock);
        });
    }

    $loop->run();

    return $results;
}

/* --------------------------------- main ----------------------------------- */

$n = count(BRIEFS);
$socks = [];
$pids = [];

for ($id = 0; $id < $n; $id++) {
    [$parent, $child] = stream_socket_pair(STREAM_PF_UNIX, STREAM_SOCK_STREAM, STREAM_IPPROTO_IP);
    $pid = pcntl_fork();
    if ($pid === -1) {
        fwrite(STDERR, "fork failed\n");
        exit(1);
    }
    if ($pid === 0) {
        // child: keep only its own end, close every parent-side fd it inherited
        fclose($parent);
        foreach ($socks as $s) {
            fclose($s);
        }
        explorer($id, $child);
    }
    fclose($child);          // parent doesn't use the child end
    $socks[$id] = $parent;
    $pids[$id] = $pid;
}

say('main', "forked $n explorers in parallel: pids ".implode(', ', $pids));
say('main', 'coder now races all of them over '.$n.' file descriptors…');

$results = coder($socks);

foreach ($pids as $pid) {
    pcntl_waitpid($pid, $status);
}

$fastest = array_reduce($results, fn ($a, $b) => $a === null || $b['ms'] < $a['ms'] ? $b : $a);
say('main', sprintf('all %d explorers reaped. fastest: "%s" (%dms).', count($results), $fastest['tool'], $fastest['ms']));
say('main', 'merged auth map: '.implode(' | ', array_map(fn ($r) => $r['finding'], $results)));
