#!/usr/bin/env bash
# Build and launch a track from anywhere.
#
#   scripts/track.sh run <lang> [args...]   no args: REPL · "text…": one --prompt turn · -flags: passed through
#   scripts/track.sh bin <lang>             build quietly, print the binary path
#   scripts/track.sh build <lang>           build with output
#
# Runs in the caller's working directory. Build output is shown only when the build fails.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cmd=${1:?usage: track.sh run|bin|build <lang> [args...]}
lang=${2:?usage: track.sh run|bin|build <lang> [args...]}
shift 2

dir="$root/tinyagent-$lang"
case $lang in
  ocaml)  bin=$dir/_build/default/bin/main.exe ;;
  fsharp) bin=$dir/src/tinyagent/bin/Debug/net10.0/tinyagent ;;
  nim)    bin=$dir/tinyagent ;;
  dart)   bin=$dir/build/debug/tinyagent-dart ;;
  kotlin) bin=$dir/build/install/tinyagent-kotlin/bin/tinyagent-kotlin ;;
  haxe)   bin=$dir/bin/Main ;;
  sema)   bin=$dir/tinyagent-sema ;;
  swift)  bin=$dir/.build/debug/tinyagent-swift ;;
  rust)   bin=$dir/target/debug/tinyagent-rust ;;
  bun)    bin=$dir/build/tinyagent-bun ;;
  c)      bin=$dir/tinyagent-c ;;
  odin)   bin=$dir/tinyagent-odin ;;
  fortran) bin=$dir/tinyagent-fortran ;;
  verilog) bin=$dir/tinyagent-verilog ;;
  make)    bin=$dir/tinyagent-make ;;
  prolog)  bin=$dir/tinyagent-prolog ;;
  forth)   bin=$dir/tinyagent-forth ;;
  janet)   bin=$dir/tinyagent-janet ;;
  tcl)     bin=$dir/tinyagent-tcl ;;
  go)      bin=$dir/tinyagent-go ;;
  zig)     bin=$dir/tinyagent-zig ;;
  lua)     bin=$dir/tinyagent-lua ;;
  racket)  bin=$dir/tinyagent-racket ;;
  ruby)    bin=$dir/tinyagent-ruby ;;
  pony)    bin=$dir/tinyagent-pony ;;
  just)    bin=$dir/tinyagent-just ;;
  jake)    bin=$dir/tinyagent-jake ;;
  v)       bin=$dir/tinyagent-v ;;
  cobol)   bin=$dir/tinyagent-cobol ;;
  *) echo "unknown track: $lang" >&2; exit 2 ;;
esac

build() {
  just --justfile "$dir/Justfile" --working-directory "$dir" build
}

quiet_build() {
  local log; log=$(mktemp)
  if ! build >"$log" 2>&1; then
    cat "$log" >&2; rm -f "$log"
    echo "build failed: $lang" >&2; exit 1
  fi
  rm -f "$log"
}

case $cmd in
  build) build ;;
  bin)   quiet_build; echo "$bin" ;;
  run)
    quiet_build
    if [[ $# -eq 0 || $1 == -* ]]; then exec "$bin" "$@"; fi
    exec "$bin" --prompt "$*"
    ;;
  *) echo "unknown command: $cmd" >&2; exit 2 ;;
esac
