<?php

use TinyAgent\Agent;
use TinyAgent\Input;

require_once __DIR__ . '/../vendor/autoload.php';

// --debug flag or DEBUG env echoes every appended log entry to stdout (testing aid).
// $_SERVER['argv'] is always populated for CLI SAPI, even when register_argc_argv=Off.
$args = array_slice($_SERVER['argv'] ?? [], 1);
$debug = in_array('--debug', $args, true) || (bool) getenv('DEBUG');

// Remaining non-flag arg is the optional starting cwd (matches `just dev [path]`).
$paths = array_values(array_filter($args, static fn ($a) => ! str_starts_with($a, '--')));

$agent = new Agent(debug: $debug);
if (isset($paths[0])) {
    $agent->cwd($paths[0]);
}

$input = new Input();

while (($line = $input->readLine('> ')) !== null) {
    $line = trim($line);
    if ($line === '') {
        continue;
    }
    if ($line === '/exit') {
        break;
    }
    $agent->ask($line);
}

fwrite(STDOUT, "bye\n");
