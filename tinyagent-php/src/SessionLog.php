<?php

namespace TinyAgent;

use SplQueue;

/**
 * Append-only JSONL session log (invariant #5: disk is the source of truth).
 *
 * The SplQueue is NOT a write-delay buffer — that would lose tool effects on a
 * mid-turn crash. It is the in-memory "safe buffer" (invariant #3): an ordered
 * mirror of recent entries that we hand to the model and TRIM per turn, while
 * every append is written to disk eagerly.
 *
 * @phpstan-type Entry array<string, mixed>
 */
final class SessionLog
{
    /** @var SplQueue<Entry> recent-window mirror handed to the provider */
    private SplQueue $window;

    /** @var resource flock'd, filtered append handle */
    private $fh;

    public function __construct(
        string                 $dir,
        public readonly string $ulid,
        private readonly int   $windowMax = 200,
        private readonly bool  $debug = false,
    ) {
        $this->window = new SplQueue();

        if (!is_dir($dir)) {
            mkdir($dir, 0755, true);
        }

        $this->fh = fopen("$dir/$ulid.jsonl", 'ab');
        flock($this->fh, LOCK_EX); // single-writer guard (incl. delegate sub-agents)
        stream_filter_append($this->fh, JsonlGuardFilter::register(), STREAM_FILTER_WRITE);
    }

    /**
     * Persist one entry. NoDiscard makes an ignored "did I save it?" return a warning.
     *
     * @param  Entry  $entry
     */
    #[\NoDiscard('a session entry must be persisted, not dropped')]
    public function append(array $entry): int
    {
        $this->window->enqueue($entry);

        $line = json_encode($entry, JSON_UNESCAPED_SLASHES) . "\n";
        if ($this->debug) {
            // Echo through the same redactor as the file, so secrets don't reach stdout.
            fwrite(STDOUT, JsonlGuardFilter::redact($line));
        }

        return fwrite($this->fh, $line);
    }

    /**
     * Per-turn: drop the oldest entries out of the window; return them for the history_manifest.
     *
     * @return list<Entry>
     */
    public function trimWindow(): array
    {
        $rotated = [];
        while (count($this->window) > $this->windowMax) {
            $rotated[] = $this->window->dequeue();
        }

        return $rotated;
    }

    /** @return list<Entry> the in-memory recent window, oldest-first (already 0-indexed) */
    public function window(): array
    {
        return iterator_to_array($this->window);
    }

    public function __destruct()
    {
        if (is_resource($this->fh)) {
            flock($this->fh, LOCK_UN);
            fclose($this->fh);
        }
    }
}
