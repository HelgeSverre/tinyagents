#!/usr/bin/env sh
# Gemini-inspired wrapping and resize behavior reference.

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
muted="${esc}[38;5;245m"

set -- $(stty size 2>/dev/null || printf '24 72')
rows=${1:-24}
cols=${2:-72}
[ "$rows" -lt 18 ] && rows=18
[ "$cols" -lt 48 ] && cols=48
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

shorten_middle() {
  text=$1
  max=$2
  if [ "${#text}" -le "$max" ]; then
    printf '%s' "$text"
  elif [ "$max" -le 8 ]; then
    printf '%s' "$(printf '%s' "$text" | cut -c 1-"$max")"
  else
    left=$((max / 2 - 1))
    right=$((max - left - 1))
    start=$(printf '%s' "$text" | cut -c 1-"$left")
    end=$(printf '%s' "$text" | rev | cut -c 1-"$right" | rev)
    printf '%s…%s' "$start" "$end"
  fi
}

footer() {
  cwd_short=$(shorten_middle "$cwd" 24)
  activity=$(shorten_middle "running: bash(npm test -- session)" 28)
  status="${cwd_short} · tiny · gpt-5.4-codex · 18.9k/400k · ${activity}"
  if [ "${#status}" -gt "$cols" ]; then
    status=$(shorten_middle "$status" "$cols")
  fi
  printf '%s7%s[?25l' "$esc" "$esc"
  at "$footer_top" 1; clear_line
  printf '%s%s%s' "$blue" "$status" "$reset"
  at "$((footer_top + 1))" 1; clear_line
  printf '%s›%s prompt wraps above footer, not inside status%s %s' "$bold$blue" "$reset" "$reset" "${esc}[7m${reset}"
  at "$((footer_top + 2))" 1; clear_line
  printf '%sresize: re-query cols, redraw footer, never reflow old scrollback%s' "$muted" "$reset"
  at "$((footer_top + 3))" 1; clear_line
  printf '%s[?25h%s8' "$esc" "$esc"
}

printf '%s[?25l%s[2J%s[1;%dr%s[H' "$esc" "$esc" "$esc" "$scroll_end" "$esc"

line "${bold}${blue}tinyagent${reset} ${muted}/ wrapping and resize reference${reset}"
line ""
line "${bold}Rule: user prose wraps under the text column${reset}"
line "${muted}›${reset} This is a deliberately long user prompt that demonstrates how wrapped input"
line "  should align under the first text character after the prompt marker, keeping"
line "  the left gutter stable even when the terminal is narrow."
line ""
line "${bold}Rule: assistant prose wraps under the role body${reset}"
line "${blue}tiny${reset} ${cyan}⠋ thinking${reset} ${muted}spinner occupies a stable prefix and does not shift text${reset}"
line "${blue}tiny${reset} This is a long assistant response. It should wrap like normal"
line "  prose, with continuation lines indented two spaces so role labels remain"
line "  scannable in scrollback."
line ""
line "${bold}Rule: tool rows are stable columns${reset}"
line "  ${amber}◆ read ${reset} ${muted}path=src/session/writer.ts offset=0 limit=80${reset}"
line "  ${green}✓ ok   ${reset} ${muted}80 lines, 4.2 KB${reset}"
line "  ${rose}✕ err  ${reset} ${muted}binary files are rejected with a clear error${reset}"
line ""
line "${bold}Rule: code blocks preserve indentation${reset}"
line "    function append(entry) {"
line "      stream.write(JSON.stringify(entry) + \"\\n\");"
line "    }"
line ""
line "${bold}Rule: tables may wrap cells, never divider rows${reset}"
line "| field | narrow behavior |"
line "| ----- | --------------- |"
line "| cwd | shorten from the middle first |"
line "| activity | elide after model and context are visible |"
line ""
line "${bold}Rule: collapsed output reserves one line${reset}"
line "  ${muted}… bash output collapsed${reset} 183 lines hidden, head 8 + tail 8 available"
line ""
line "${bold}Resize behavior${reset}"
line "  1. receive SIGWINCH or terminal resize event"
line "  2. read rows and columns"
line "  3. set scroll region to rows - 4"
line "  4. redraw footer only"
line "  5. future text uses the new width"
line ""
line "${cyan}Try it:${reset} resize the terminal and rerun this file. The footer status elides"
line "  cwd and activity, but the transcript shape remains the same."

footer
printf '%s[r' "$esc"
at "$rows" 1
printf '%s[?25h%s\n' "$esc" "$reset"
