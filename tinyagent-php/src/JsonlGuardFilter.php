<?php

namespace TinyAgent;

/**
 * Write-side stream filter on the session handle. Stream filters only ever see
 * strings (fwrite stringifies before the chain runs), so this does NOT encode —
 * it does the cross-cutting string work: redacts obvious secrets on the way to disk.
 */
final class JsonlGuardFilter extends StreamFilter
{
    public const string NAME = 'ta.jsonl';

    /** Redact obvious secrets. Shared so the debug-echo path is redacted too, not just the file. */
    public static function redact(string $data): string
    {
        // preg_replace returns null only on engine failure (e.g. backtrack limit);
        // fall back to the original so a log line is never lost to a regex hiccup.
        return preg_replace(
            '/("(?:api_key|authorization|x-api-key)"\s*:\s*)"[^"]*"/i',
            '$1"[redacted]"',
            $data
        ) ?? $data;
    }

    public function filter($in, $out, &$consumed, $closing): int
    {
        while ($bucket = stream_bucket_make_writeable($in)) {
            $consumed += strlen($bucket->data);
            $bucket->data = self::redact($bucket->data);
            stream_bucket_append($out, $bucket);
        }

        return PSFS_PASS_ON;
    }
}
