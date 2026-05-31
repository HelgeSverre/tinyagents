#!/usr/bin/env sh
# Gemini-inspired state matrix for every tinyagent v1 output surface.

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

at() { printf '%s[%s;%sH' "$esc" "$1" "$2"; }
clear_line() { printf '%s[2K' "$esc"; }
line() { printf '%s[2K%s\n' "$esc" "$1"; }

footer() {
  printf '%s7%s[?25l' "$esc" "$esc"
  at "$footer_top" 1; clear_line
  printf '%s%s%s · planner · <plan-model> · 9.4k/200k · idle' "$blue" "$cwd" "$reset"
  at "$((footer_top + 1))" 1; clear_line
  printf '%s›%s inspect state rendering%s %s' "$bold$blue" "$reset" "$reset" "${esc}[7m${reset}"
  at "$((footer_top + 2))" 1; clear_line
  printf '%sEnter submit · Esc cancel · Ctrl-D exit · Ctrl-R expand collapsed output%s' "$muted" "$reset"
  at "$((footer_top + 3))" 1; clear_line
  printf '%s[?25h%s8' "$esc" "$esc"
}

printf '%s[?25l%s[2J%s[1;%dr%s[H' "$esc" "$esc" "$esc" "$scroll_end" "$esc"

line "${bold}${blue}tinyagent${reset} ${muted}/ Gemini-inspired state matrix${reset}"
line ""
line "${bold}Message states${reset}"
line "  ${muted}› user${reset} submitted prompt"
line "  ${blue}tiny${reset} assistant streaming response"
line "  ${cyan}⠋ thinking${reset} working indicator while the model is deciding"
line "  ${cyan}⠙ working${reset} working indicator while tools are queued"
line "  ${cyan}⠹ streaming${reset} working indicator while text is arriving"
line "  ${muted}thinking text${reset} optional dimmed reasoning summary, if surfaced"
line "  ${rose}✕ cancelled${reset} stream cancelled by Esc"
line ""
line "${bold}Tool call lifecycle${reset}"
line "  ${cyan}○ pending${reset} ${amber}◆ bash${reset} ${muted}command=\"npm test\"${reset}"
line "  ${amber}● running${reset} ${amber}◆ bash${reset} ${muted}npm test -- session 00:02${reset}"
line "  ${green}✓ success${reset} ${amber}◆ bash${reset} ${muted}exit 0, 6 tests passed${reset}"
line "  ${rose}✕ error${reset} ${amber}◆ bash${reset} ${muted}exit 1, see output${reset}"
line "  ${muted}… collapsed${reset} ${amber}◆ bash${reset} ${muted}184 lines hidden, 18.2 KB${reset}"
line "  ${blue}+ expanded${reset} ${amber}◆ bash${reset} ${muted}showing full output at current scroll position${reset}"
line ""
line "${bold}Codex-style grouped transcript blocks${reset}"
line "${muted}• Explored${reset}"
line "  ${muted}└ Read${reset} README.md"
line "    ${muted}Search${reset} write|tool|delegate in tui"
line "${muted}• Edited${reset} 3 files ${green}(+18 -9)${reset}"
line "  ${muted}└${reset} tui/reference-gemini-interactive.py ${green}(+10 -4)${reset}"
line "    ${muted}252${reset}  (\"/tool\", \"simulate a successful tool call with output\"),"
line "    ${green}253 +(\"/write\", \"show edited-files summary with hunks\"),${reset}"
line ""
line "${bold}Seven v1 tools${reset}"
line "  ${amber}◆ bash${reset} ${muted}command=\"git status --short\" timeout_s=120${reset}"
line "  ${green}✓${reset} ${muted}M src/session/resume.ts${reset}"
line "  ${amber}◆ grep${reset} ${muted}pattern=\"read_history\" path=\"src\" glob=\"*.ts\"${reset}"
line "  ${green}✓${reset} ${muted}7 matches${reset}"
line "  ${amber}◆ read${reset} ${muted}path=\"README.md\" offset=40 limit=20${reset}"
line "  ${green}✓${reset} ${muted}20 lines${reset}"
line "  ${amber}◆ write${reset} ${muted}path=\"src/session/resume.ts\" bytes=1432${reset}"
line "  ${green}✓${reset} ${muted}created parent dirs and wrote file${reset}"
line "  ${amber}◆ read_history${reset} ${muted}offset=120 limit=5 types=[\"message\"] query=\"resume\"${reset}"
line "  ${green}✓${reset} ${muted}5 rendered summaries; expand_index=122 for full entry${reset}"
line "  ${amber}◆ task_create${reset} ${muted}title=\"resume support\" items=4${reset}"
line "  ${green}✓${reset} ${muted}task list active${reset}"
line "  ${amber}◆ task_update${reset} ${muted}t2 in_progress${reset}"
line "  ${green}✓${reset} ${muted}updated${reset}"
line "  ${amber}◆ task_list${reset}"
line "  ${green}✓${reset} ${muted}1 done, 1 in_progress, 2 pending${reset}"
line "  ${amber}◆ task_get_active${reset}"
line "  ${green}✓${reset} ${muted}resume support${reset}"
line "  ${violet}◆ delegate${reset} ${muted}agent=\"explorer\" brief=\"map session files\"${reset}"
line "  ${green}✓${reset} ${muted}explorer returned 8-line summary${reset}"
line ""
line "${bold}Delegation display${reset}"
line "  ${violet}↳ explorer start${reset} map session persistence"
line "    ${amber}◆ grep${reset} ${muted}pattern=\"session\" path=\"src\"${reset}"
line "    ${green}✓ grep${reset} 19 matches"
line "  ${violet}↲ explorer end${reset} writer, reader, CLI, tests are the surface"
line ""
line "${bold}Task display${reset}"
line "  ${green}✓ t1${reset} inspect writer"
line "  ${amber}● t2${reset} implement resume reader"
line "  ${cyan}○ t3${reset} add crash recovery test"
line "  ${muted}– t4${reset} skipped branch sessions"
line ""
line "${bold}File write preview${reset}"
line "  ${amber}◆ write${reset} ${muted}src/session/resume.ts${reset}"
line "  ${green}✓ write${reset} 1432 bytes"
line "  ${muted}↳${reset} + export async function resumeSession(id: string) {"
line "  ${muted}↳${reset} +   return hydrateSession(await readSession(id));"
line "  ${muted}↳${reset} + }"
line ""
line "${bold}Transcript history${reset}"
line "  ${blue}- collapsed${reset} entries 0..118 available via read_history"
line "  ${blue}+ expanded [117]${reset} user asked whether cwd should restore on resume"

footer
printf '%s[r' "$esc"
at "$rows" 1
printf '%s[?25h%s\n' "$esc" "$reset"
