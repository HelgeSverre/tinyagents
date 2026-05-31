<?php

namespace TinyAgent;

use php_user_filter;

/**
 * Base for our self-registering stream filters. A subclass sets NAME and implements
 * the byte transform in filter(); register() registers that name once per process
 * (re-registering a name would warn) and returns it for stream_filter_append().
 */
abstract class StreamFilter extends php_user_filter
{
    public const string NAME = '';

    final public static function register(): string
    {
        static $seen = [];
        if (! isset($seen[static::NAME])) {
            stream_filter_register(static::NAME, static::class);
            $seen[static::NAME] = true;
        }

        return static::NAME;
    }
}
