<?php

namespace TinyAgent;

/**
 * Read-side STDIN filter: normalizes raw terminal bytes into clean input lines —
 * CRLF → LF, strips bracketed-paste markers and ANSI CSI escapes. This stays in
 * the cooked line stream (fgets still reads a line at a time); no raw mode, so it
 * honors axiom #4. Caveat: an escape split across two reads won't be caught — fine
 * for line-buffered interactive input and piped input, which arrive whole.
 */
final class StdinNormalizeFilter extends StreamFilter
{
    public const string NAME = 'ta.stdin';

    public function filter($in, $out, &$consumed, $closing): int
    {
        while ($bucket = stream_bucket_make_writeable($in)) {
            $consumed += strlen($bucket->data);
            $bucket->data = preg_replace(
                ['/\r\n?/', '/\e\[20[01]~/', '/\e\[[0-9;?]*[ -\/]*[@-~]/'],
                ["\n", '', ''],
                $bucket->data
            );
            stream_bucket_append($out, $bucket);
        }

        return PSFS_PASS_ON;
    }
}
