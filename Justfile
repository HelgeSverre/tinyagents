set dotenv-load
set positional-arguments

root := justfile_directory()
tracks := "ocaml fsharp nim dart kotlin haxe sema swift rust bun c odin fortran verilog make prolog forth janet tcl go zig lua racket ruby pony just jake v cobol"

[private]
default:
    @just --list

# Agents: no args opens the REPL, "text" runs one turn, -flags pass through.
# They run in your current directory: `just -f ~/code/tinyagent/Justfile nim "…"`.

[group('agents')]
[no-cd]
ocaml *args:
    @"{{ root }}/scripts/track.sh" run ocaml "$@"

[group('agents')]
[no-cd]
fsharp *args:
    @"{{ root }}/scripts/track.sh" run fsharp "$@"

[group('agents')]
[no-cd]
nim *args:
    @"{{ root }}/scripts/track.sh" run nim "$@"

[group('agents')]
[no-cd]
dart *args:
    @"{{ root }}/scripts/track.sh" run dart "$@"

[group('agents')]
[no-cd]
kotlin *args:
    @"{{ root }}/scripts/track.sh" run kotlin "$@"

[group('agents')]
[no-cd]
haxe *args:
    @"{{ root }}/scripts/track.sh" run haxe "$@"

[group('agents')]
[no-cd]
sema *args:
    @"{{ root }}/scripts/track.sh" run sema "$@"

[group('agents')]
[no-cd]
swift *args:
    @"{{ root }}/scripts/track.sh" run swift "$@"

[group('agents')]
[no-cd]
rust *args:
    @"{{ root }}/scripts/track.sh" run rust "$@"

[group('agents')]
[no-cd]
bun *args:
    @"{{ root }}/scripts/track.sh" run bun "$@"

[group('agents')]
[no-cd]
c *args:
    @"{{ root }}/scripts/track.sh" run c "$@"

[group('agents')]
[no-cd]
odin *args:
    @"{{ root }}/scripts/track.sh" run odin "$@"

[group('agents')]
[no-cd]
fortran *args:
    @"{{ root }}/scripts/track.sh" run fortran "$@"

[group('agents')]
[no-cd]
verilog *args:
    @"{{ root }}/scripts/track.sh" run verilog "$@"

[group('agents')]
[no-cd]
make *args:
    @"{{ root }}/scripts/track.sh" run make "$@"

[group('agents')]
[no-cd]
prolog *args:
    @"{{ root }}/scripts/track.sh" run prolog "$@"

[group('agents')]
[no-cd]
forth *args:
    @"{{ root }}/scripts/track.sh" run forth "$@"

[group('agents')]
[no-cd]
janet *args:
    @"{{ root }}/scripts/track.sh" run janet "$@"

[group('agents')]
[no-cd]
tcl *args:
    @"{{ root }}/scripts/track.sh" run tcl "$@"

[group('agents')]
[no-cd]
go *args:
    @"{{ root }}/scripts/track.sh" run go "$@"

[group('agents')]
[no-cd]
zig *args:
    @"{{ root }}/scripts/track.sh" run zig "$@"

[group('agents')]
[no-cd]
lua *args:
    @"{{ root }}/scripts/track.sh" run lua "$@"

[group('agents')]
[no-cd]
racket *args:
    @"{{ root }}/scripts/track.sh" run racket "$@"

[group('agents')]
[no-cd]
ruby *args:
    @"{{ root }}/scripts/track.sh" run ruby "$@"

[group('agents')]
[no-cd]
pony *args:
    @"{{ root }}/scripts/track.sh" run pony "$@"

[group('agents')]
[no-cd]
just *args:
    @"{{ root }}/scripts/track.sh" run just "$@"

[group('agents')]
[no-cd]
jake *args:
    @"{{ root }}/scripts/track.sh" run jake "$@"

[group('agents')]
[no-cd]
v *args:
    @"{{ root }}/scripts/track.sh" run v "$@"

[group('agents')]
[no-cd]
cobol *args:
    @"{{ root }}/scripts/track.sh" run cobol "$@"


# Smoke-test one track against the real providers
[group('test')]
smoke lang:
    bin=$(scripts/track.sh bin {{ lang }}) && scripts/smoke.sh "$bin" full

# Render-test one track's terminal UI against tests/tui goldens
[group('test')]
tui lang *scenarios:
    scripts/tui-test {{ lang }} {{ scenarios }}

# Smoke + TUI tests for every track in parallel; logs in .smoke/
[group('test')]
test:
    #!/usr/bin/env bash
    set -uo pipefail
    mkdir -p .smoke
    for t in {{ tracks }}; do
      ( bin=$(scripts/track.sh bin "$t" 2>".smoke/$t.log") \
        && timeout 1500 scripts/smoke.sh "$bin" full >".smoke/$t.log" 2>&1
        timeout 900 scripts/tui-test "$bin" >".smoke/$t.tui.log" 2>&1 ) &
    done
    wait
    fail=0
    for t in {{ tracks }}; do
      smoke=$(grep -h 'passed,' ".smoke/$t.log" | sed 's/^smoke: //; s/ *(.*//' || true)
      tui=$(grep -h '^tui-test:' ".smoke/$t.tui.log" | sed 's/^tui-test: //; s/ *(.*//' || true)
      printf '%-7s smoke %-22s tui %s\n' "$t" "${smoke:-no result}" "${tui:-no result}"
      grep -q ' 0 failed' ".smoke/$t.log" && grep -q ' 0 failed' ".smoke/$t.tui.log" || fail=1
    done
    exit $fail

[group('build')]
build *langs:
    #!/usr/bin/env bash
    set -euo pipefail
    for t in ${*:-{{ tracks }}}; do echo "== $t"; scripts/track.sh build "$t"; done

# Release build → $LOCAL_BIN (default ~/.local/bin)
[group('build')]
install *langs:
    #!/usr/bin/env bash
    set -euo pipefail
    for t in ${*:-{{ tracks }}}; do just --justfile "tinyagent-$t/Justfile" install; done

[group('build')]
clean *langs:
    #!/usr/bin/env bash
    set -euo pipefail
    for t in ${*:-{{ tracks }}}; do just --justfile "tinyagent-$t/Justfile" clean; done
