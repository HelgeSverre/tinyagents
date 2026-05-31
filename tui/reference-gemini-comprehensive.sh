#!/usr/bin/env sh
# Gemini-inspired comprehensive tinyagent TUI reference.
# Static renderer only: no input loop, no alternate buffer.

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

at() {
  printf '%s[%s;%sH' "$esc" "$1" "$2"
}

clear_line() {
  printf '%s[2K' "$esc"
}

line() {
  printf '%s[2K%s\n' "$esc" "$1"
}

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
  status="${cwd} · tiny · gpt-5.4-codex · 42.8k/400k · ⠹ working: delegate(explorer)"
  hints="Esc cancel · Ctrl-D exit · /agent /model /tasks · Ctrl-R expand transcript"
  status=$(truncate "$status" "$cols")
  hints=$(truncate "$hints" "$cols")

  printf '%s7%s[?25l' "$esc" "$esc"
  at "$footer_top" 1
  clear_line
  printf '%s' "$status"
  at "$((footer_top + 1))" 1
  clear_line
  printf '%s›%s summarize the risk and keep going%s %s' "$bold$blue" "$reset" "$reset" "${esc}[7m${reset}"
  at "$((footer_top + 2))" 1
  clear_line
  printf '%s%s%s' "$muted" "$hints" "$reset"
  at "$((footer_top + 3))" 1
  clear_line
  printf '%s[?25h%s8' "$esc" "$esc"
}

printf '%s[?25l%s[2J%s[1;%dr%s[H' "$esc" "$esc" "$esc" "$scroll_end" "$esc"

line "${bold}${blue}tinyagent${reset} ${muted}/ Gemini-inspired comprehensive reference${reset}"
line "${muted}scrollback is terminal-owned; footer is the only redrawn surface${reset}"
line ""
line "${muted}›${reset} Add resumable JSONL sessions, but keep the first patch small. I also want you to explain"
line "  how errors behave, show me any delegated explorer work, and include a compact diff summary"
line "  that can survive a narrow terminal without becoming unreadable."
line ""
line "${blue}tiny${reset} I'll inspect the session writer, delegate a quick map of session-related files,"
line "  then implement the smallest resumable-session path."
line "  ${cyan}⠋ thinking${reset} ${muted}choosing the smallest path before touching files${reset}"
line ""
line "  ${violet}◆ delegate${reset} explorer ${muted}\"map session persistence and resume entry points\"${reset}"
line "  ${cyan}↳ pending${reset} waiting for explorer turn"
line "  ${violet}◆ delegate${reset} explorer ${muted}\"map session persistence and resume entry points\"${reset}"
line "  ${amber}↳ running${reset} explorer reading repo"
line "  ${green}✓ explorer${reset} found writer, reader, CLI resume flag, and tests in 314 ms"
line "  ${muted}↳ response${reset} session writer is in src/session/writer.ts; CLI parses --resume in src/cli.ts"
line ""
line "  ${amber}◆ task_create${reset} ${muted}title=\"resumable JSONL sessions\" items=4${reset}"
line "  ${green}✓ task${reset} t1 in_progress inspect writer"
line "  ${cyan}○ task${reset} t2 pending add resume reader"
line ""
line "  ${amber}◆ read${reset} ${muted}path=src/session/writer.ts${reset}"
line "  ${green}✓ read${reset} 212 lines"
line "  ${muted}↳${reset} class JsonlSessionWriter { append(entry) { file.write(JSON.stringify(entry) + \"\\n\") } }"
line ""
line "  ${amber}◆ grep${reset} ${muted}pattern=\"resume|session_start|jsonl\" path=src glob=\"*.ts\"${reset}"
line "  ${green}✓ grep${reset} 11 matches"
line "  ${muted}↳${reset} src/cli.ts:42 option --resume <id>"
line "  ${muted}↳${reset} src/session/reader.ts:18 export async function readSession(path)"
line ""
line "  ${amber}◆ bash${reset} ${muted}npm test -- session${reset}"
line "  ${rose}✕ bash${reset} exit 1 after 2.4s"
line "  ${muted}↳${reset} FAIL session/resume.test.ts"
line "  ${muted}↳${reset} expected 4 entries, received 3"
line ""
line "  ${amber}◆ write${reset} ${muted}path=src/session/resume.ts bytes=1432${reset}"
line "${muted}• Edited${reset} 2 files ${green}(+18 -4)${reset}"
line "  ${muted}└${reset} src/session/resume.ts ${green}(+14 -0)${reset}"
line "    ${muted}001${reset}  import { readSession } from \"./reader\";"
line "    ${green}002 +export async function resumeSession(id: string) {${reset}"
line "    ${green}003 +  const entries = await readSession(resolveSessionPath(id));${reset}"
line "    ${green}004 +  return hydrateSession(entries);${reset}"
line "    ${green}005 +}${reset}"
line "  ${muted}└${reset} src/cli.ts ${green}(+4 -4)${reset}"
line "    ${muted}041${reset}  const opts = parseArgs(argv);"
line "    ${rose}042 -const session = createSession();${reset}"
line "    ${green}042 +const session = opts.resume ? await resumeSession(opts.resume) : createSession();${reset}"
line ""
line "  ${amber}◆ read_history${reset} ${muted}offset=0 limit=3 query=\"resume\"${reset}"
line "  ${green}✓ read_history${reset} 3 summaries"
line "  ${muted}↳ [014] user asked for --resume preserving cwd"
line "  ${muted}↳ [018] tiny wrote session metadata"
line ""
line "  ${amber}◆ bash${reset} ${muted}npm test -- session${reset}"
line "  ${green}✓ bash${reset} 6 tests passed in 1.8s"
line "  ${muted}↳ collapsed${reset} 94 output lines hidden ${blue}[expand]${reset}"
line "  ${muted}↳ expanded${reset}"
line "    PASS session/writer.test.ts"
line "    PASS session/resume.test.ts"
line "    coverage: writer 93%, reader 89%, resume 91%"
line ""
line "${blue}tiny${reset} ${bold}Patch summary${reset}"
line ""
line "| file | change | risk |"
line "| ---- | ------ | ---- |"
line "| src/session/resume.ts | new resume hydrator | low |"
line "| src/cli.ts | wires --resume to reader | medium |"
line "| tests/session/resume.test.ts | crash and cwd cases | low |"
line ""
line "${bold}Markdown kitchen sink${reset}"
line "  - bullets wrap under the bullet body, not under the role gutter"
line "  - ${bold}bold${reset}, ${dim}dim${reset}, \`inline code\`, and links stay visually quiet"
line "  - code blocks preserve whitespace and do not soft-wrap unless the terminal forces it"
line ""
line "    if (entry.type === \"session_start\") {"
line "      session.cwd = entry.cwd;"
line "    }"
line ""
line "${blue}tiny${reset} Long assistant output should stream as normal lines. When it exceeds the viewport,"
line "  the terminal scrolls naturally and the footer remains pinned. The implementation must not try"
line "  to repaint earlier prose after resize; it only recalculates footer placement and future wraps."
line ""
line "  ${amber}◆ task_update${reset} ${muted}t1 done${reset}"
line "  ${green}✓ task_update${reset} t1 done"
line "  ${amber}◆ task_list${reset}"
line "  ${green}✓ task_list${reset} 1 done, 2 pending, 1 skipped"
line ""
line "${blue}tiny${reset} Done. Resume works for complete JSONL sessions and rejects truncated final entries"
line "  with a readable recovery error."

footer
printf '%s[r' "$esc"
at "$rows" 1
printf '%s[?25h%s\n' "$esc" "$reset"
