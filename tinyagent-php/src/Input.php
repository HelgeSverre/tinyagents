<?php

namespace TinyAgent;

/** Line reader over a normalized STDIN. The filter does the terminal-byte cleanup. */
final class Input
{
    public function __construct()
    {
        stream_filter_append(STDIN, StdinNormalizeFilter::register(), STREAM_FILTER_READ);
    }

    /** Blocking read of one normalized line; null on EOF (Ctrl-D). */
    public function readLine(string $prompt = ''): ?string
    {
        if ($prompt !== '') {
            fwrite(STDOUT, $prompt);
        }
        $line = fgets(STDIN);

        return $line === false ? null : rtrim($line, "\n");
    }
}
