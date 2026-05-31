#!/usr/bin/env sh
# Animated Gemini-style playback of the initial Claude Code conversation for
# /Users/helge/code/tinyagent. Content is trimmed and sanitized from the local
# Claude transcript; account details and huge internal payloads are omitted.

set -eu

esc=$(printf '\033')
reset="${esc}[0m"
bold="${esc}[1m"
dim="${esc}[2m"
blue="${esc}[38;5;75m"
cyan="${esc}[38;5;81m"
green="${esc}[38;5;77m"
amber="${esc}[38;5;221m"
rose="${esc}[38;5;203m"
violet="${esc}[38;5;141m"
muted="${esc}[38;5;245m"

set -- $(stty size 2>/dev/null || printf '30 100')
rows=${1:-30}
cols=${2:-100}
[ "$rows" -lt 18 ] && rows=18
[ "$cols" -lt 60 ] && cols=60
footer_height=4
scroll_end=$((rows - footer_height))
footer_top=$((scroll_end + 1))

cwd=${PWD}
home=${HOME:-}
case "$cwd" in
  "$home"*) cwd="~${cwd#"$home"}" ;;
esac

pause_short=0.08
pause_medium=0.35
pause_long=0.8

if [ ! -t 1 ]; then
  pause_short=0
  pause_medium=0
  pause_long=0
fi

at() { printf '%s[%s;%sH' "$esc" "$1" "$2"; }
clear_line() { printf '%s[2K' "$esc"; }

truncate() {
  text=$1
  max=$2
  if [ "${#text}" -le "$max" ]; then
    printf '%s' "$text"
  elif [ "$max" -le 2 ]; then
    printf '…'
  else
    keep=$((max - 1))
    printf '%s…' "$(printf '%s' "$text" | cut -c 1-"$keep")"
  fi
}

footer() {
  frame=$1
  activity=$2
  prompt=$3
  status="${cwd} · tiny · claude-opus-4.7 · 0.0k/1M · ${frame} ${activity}"
  hints="Esc cancel · Ctrl-D exit · /agent /model /tasks · playback reference"
  status=$(truncate "$status" "$cols")
  hints=$(truncate "$hints" "$cols")
  prompt=$(truncate "$prompt" "$((cols - 3))")

  printf '%s7%s[?25l' "$esc" "$esc"
  at "$footer_top" 1
  clear_line
  printf '%s' "$status"
  at "$((footer_top + 1))" 1
  clear_line
  printf '%s›%s %s%s %s' "$bold$blue" "$reset" "$prompt" "$reset" "${esc}[7m${reset}"
  at "$((footer_top + 2))" 1
  clear_line
  printf '%s%s%s' "$muted" "$hints" "$reset"
  at "$((footer_top + 3))" 1
  clear_line
  printf '%s[?25h%s8' "$esc" "$esc"
}

say() {
  clear_line
  printf '%s\n' "$1"
  sleep "$pause_medium"
}

say_fast() {
  clear_line
  printf '%s\n' "$1"
  sleep "$pause_short"
}

working() {
  label=$1
  frames="⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧"
  for frame in $frames; do
    footer "$frame" "$label" ""
    sleep "$pause_short"
  done
}

tool_done() {
  label=$1
  detail=$2
  say_fast "  ${violet}◆ ${label}${reset}"
  working "$label"
  say "  ${green}✓ ${label}${reset} ${muted}${detail}${reset}"
}

cleanup() {
  printf '%s[r' "$esc"
  at "$rows" 1
  printf '%s[?25h%s\n' "$esc" "$reset"
}
trap cleanup EXIT INT TERM

printf '%s[?25l%s[2J%s[1;%dr%s[H' "$esc" "$esc" "$esc" "$scroll_end" "$esc"
footer "⠋" "starting playback" ""

say "${bold}${blue}tinyagent${reset} ${muted}/ Claude Code initial-session playback${reset}"
say_fast "${muted}trimmed from local Claude transcript for /Users/helge/code/tinyagent${reset}"
say_fast ""

say "${bold}${blue}Claude Code v2.1.114${reset} ${muted}~/code/tinyagent${reset}"
say_fast "${muted}Welcome back. Model: Opus 4.7, large context. Account details omitted.${reset}"
say_fast ""

footer "⠙" "user typing" "i wanna try to make a very minimal..."
say "${muted}›${reset} i wanna try to make a very minimal, fast, purposely slim AI coding agent tool."
say_fast "  I want to try a new language, maybe functional or .NET, and use research from"
say_fast "  ${muted}/Users/helge/code/research-agentic-tools${reset}, especially pi-mono or kilo."
say_fast "  Essentials: bash, grep, read, write, explorer/planner/tiny agents, YOLO by design,"
say_fast "  JSONL sessions, task list tools, safe history buffer with read_history, and an"
say_fast "  inline TUI with fixed chrome at the bottom instead of double-buffering the screen."
say_fast "  Explore language/tooling options, data model, architecture, prompt templates, and"
say_fast "  whether claude-journal style observational memory belongs in v1."
say_fast ""

footer "⠹" "thinking" ""
say "${blue}tiny${reset} I'll kick off by exploring your research directory and claude-journal"
say_fast "  in parallel, then come back with clarifying questions before designing the plan."
say_fast ""

tool_done "Explore pi-mono architecture" "Done · 38 tool uses · 73.9k tokens · 3m 40s"
tool_done "Explore kilo and other agent tools" "Done · 33 tool uses · 73.6k tokens · 1m 49s"
tool_done "Explore claude-journal memory patterns" "Done · 16 tool uses · 54.6k tokens · 44s"
say_fast ""

footer "⠸" "planning" ""
say "${blue}tiny${reset} I have a solid picture of pi-mono's JSONL/differential-TUI model,"
say_fast "  kilo's multi-mode orchestration, and claude-journal's post-hoc insight loop."
say_fast "  Now I'll launch a plan agent to explore language and architecture options."
say_fast ""

tool_done "Plan language and architecture options" "Done · 6 tool uses · 32.7k tokens · 2m 48s"
say_fast ""

say "${blue}tiny${reset} The plan agent pushed back on Gleam: no mature TUI library,"
say_fast "  BEAM startup is not ideal for the cold-start target, and JSON/tooling would be verbose."
say_fast "  Rust + Ratatui came out strongest; F# was a serious runner-up."
say_fast ""

say "${amber}◆ AskUserQuestion${reset} ${muted}language, scope, memory, provider choices${reset}"
working "waiting for user decisions"
say "${green}✓ answered${reset} ${muted}keep the spec language-agnostic; compare implementations side by side${reset}"
say_fast ""

footer "⠹" "writing SPECIFICATION.md" "derive a minimal spec"
say "${blue}tiny${reset} I'll turn that into a small contract: specialized agents, YOLO,"
say_fast "  read_history instead of compaction, inline scrollback TUI, JSONL persistence,"
say_fast "  single binary distribution, and speed as a feature."
say_fast ""

say_fast "  ${amber}◆ write${reset} ${muted}SPECIFICATION.md${reset}"
working "writing SPECIFICATION.md"
say_fast "  ${amber}◆ write${reset} ${muted}README.md${reset}"
working "writing README.md"
say_fast "${muted}• Edited${reset} 2 files ${green}(+136 -0)${reset}"
say_fast "  ${muted}└${reset} SPECIFICATION.md ${green}(+82 -0)${reset}"
say_fast "    ${muted}001${reset}  # tinyagent spec"
say_fast "    ${green}002 +A minimal, fast, purposely slim AI coding agent contract.${reset}"
say_fast "  ${muted}└${reset} README.md ${green}(+54 -0)${reset}"
say_fast "    ${green}001 +# tinyagent${reset}"
say_fast ""

footer "⠦" "scaffolding implementations" ""
say "${blue}tiny${reset} Scaffolding initial language exhibits so the comparison has a shape."
say_fast "  ${amber}◆ write${reset} ${muted}tinyagent-ocaml/…${reset}"
say_fast "  ${amber}◆ write${reset} ${muted}tinyagent-fsharp/…${reset}"
say_fast "  ${amber}◆ write${reset} ${muted}tinyagent-nim/…${reset}"
working "building reference TUI stubs"
say_fast "  ${green}✓ done${reset} OCaml, F#, and Nim step-1 TUI stubs"
say_fast ""

footer "⠧" "summarizing" ""
say "${blue}tiny${reset} Result: tinyagent is now a small spec-first experiment."
say_fast "  ${green}✓${reset} three agents, not modes"
say_fast "  ${green}✓${reset} no permissions or sandbox layer"
say_fast "  ${green}✓${reset} no compaction; history is a readable JSONL file"
say_fast "  ${green}✓${reset} inline scrollback with fixed footer"
say_fast "  ${green}✓${reset} one binary per implementation"
say_fast ""

footer "✓" "playback complete" ""
say "${muted}playback complete · this script is a visual reference, not a transcript parser${reset}"
