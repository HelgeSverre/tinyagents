#!/usr/bin/env bash
# Headless smoke test for one tinyagent track, against the real providers.
#
#   scripts/smoke.sh <path-to-binary> [full|partial]
#
# full    (default) steps 1–8: tools, delegate, read_history, mixed providers
# partial           steps 1–6: no delegate / read_history checks
#
# Keys come from the repo-root .env (OPENAI_API_KEY) and the environment
# (ANTHROPIC_API_KEY). Runs with HOME pointed at a temp dir, so nothing lands
# in ~/.tinyagent. Uses claude-haiku-5-5 for the anthropic checks to keep cost
# down. Never prints key values.
set -uo pipefail

bin=${1:?usage: scripts/smoke.sh <binary> [full|partial]}
level=${2:-full}
bin=$(cd "$(dirname "$bin")" && pwd)/$(basename "$bin")
root=$(cd "$(dirname "$0")/.." && pwd)

if [[ -f "$root/.env" ]]; then set -a; source "$root/.env"; set +a; fi
: "${OPENAI_API_KEY:?OPENAI_API_KEY missing (put it in $root/.env)}"

work=$(mktemp -d "${TMPDIR:-/tmp}/tinyagent-smoke.XXXXXX")
export HOME="$work/home"
mkdir -p "$HOME"
pass=0 fail=0

if [[ -t 1 && -z ${NO_COLOR:-} ]]; then g=$'\033[32m' r=$'\033[31m' n=$'\033[0m'; else g='' r='' n=''; fi
ok()   { printf '  %spass%s  %s\n' "$g" "$n" "$1"; pass=$((pass + 1)); }
bad()  { printf '  %sFAIL%s  %s — %s\n' "$r" "$n" "$1" "$2"; fail=$((fail + 1)); }
case_dir() { local d="$work/$1"; mkdir -p "$d"; printf '%s' "$d"; }
session_of() { sed -n 's/^session: //p' "$1" | tail -1; }
sessions_count() { find "$HOME/.tinyagent/sessions" -name '*.jsonl' 2>/dev/null | wc -l | tr -d ' '; }

# run <dir> <args...> — runs the binary in <dir>, stdout → out, stderr → err, stdin /dev/null
run() { local d=$1; shift; (cd "$d" && "$bin" "$@" >out 2>err </dev/null); }

echo "smoke: $bin ($level) in $work"

# A — debug prompt on the default provider
d=$(case_dir A)
if run "$d" --debug-prompt "say ok" && grep -q '"gpt-6-luna"' "$d/err"; then ok "A debug-prompt gpt-6-luna"; else bad A "exit/model wrong: $(head -c 200 "$d/err")"; fi
[[ $(sessions_count) == 0 ]] && ok "A debug-prompt writes no session" || bad A "debug-prompt wrote a session file"

# B — write + read on openai
write_prompt='Use the write tool to create hello.txt whose entire content is the two characters h and i (no newline, no punctuation). Then use the read tool to read it back and confirm.'
check_b() {
  local name=$1 d=$2
  local s; s=$(session_of "$d/err")
  if [[ $(cat "$d/hello.txt" 2>/dev/null) == hi ]] && [[ -n $s ]] \
     && jq -e -s 'any(.[]; .type=="tool_use" and .name=="write") and any(.[]; .type=="tool_use" and .name=="read")' "$s" >/dev/null; then
    ok "$name write+read"
  else
    bad "$name" "hello.txt=[$(cat "$d/hello.txt" 2>/dev/null)] session=[$s] $(tail -c 200 "$d/err")"
  fi
}
d=$(case_dir B); run "$d" --prompt "$write_prompt"; check_b "B openai" "$d"
sb=$(session_of "$d/err")

# N1 — no escape sequences when piped
if grep -q $'\x1b' "$d/out"; then bad N1 "ESC bytes in piped stdout"; else ok "N1 no ANSI when piped"; fi

# T1 — transcript format (SPECIFICATION.md → Transcript format)
tline() { grep -qxE "$2" "$1/out" || { bad T1 "no line matching /$2/ in $1/out"; return 1; }; }
if tline "$d" '  ⊙ write\(hello\.txt\)' && tline "$d" '    → 2 bytes' \
   && tline "$d" '  ⊙ read\(hello\.txt\)' && tline "$d" '    → 1 lines' \
   && tline "$d" '\[coder\] .*'; then ok "T1 transcript: tool call/result + [coder] lines"; fi

# T2 — --resume with a different --agent is a usage error
d=$(case_dir T2)
run "$d" --resume "$(basename "$sb" .jsonl)" --agent planner --prompt hi; code=$?
[[ $code == 2 ]] && ok "T2 --resume + different --agent → exit 2" || bad T2 "exit=$code"

# N4 — agent tag on every message/tool entry
if [[ -n $sb ]] && jq -e -s 'all(.[] | select(.type=="message" or .type=="tool_use" or .type=="tool_result"); (.agent // "") != "")' "$sb" >/dev/null; then
  ok "N4 agent tag on message/tool entries"; else bad N4 "entry without agent in $sb"; fi

# N3 — no meta.json; resume from jsonl alone (cross-provider when anthropic key is present)
if find "$HOME/.tinyagent" -name '*.meta.json' 2>/dev/null | grep -q .; then bad N3 ".meta.json written"; else ok "N3 no .meta.json"; fi

if [[ -n ${ANTHROPIC_API_KEY:-} ]]; then
  # E — anthropic
  d=$(case_dir E); (export TINYAGENT_PROVIDER=anthropic TINYAGENT_MODEL=claude-haiku-5-5; run "$d" --prompt "$write_prompt"); check_b "E anthropic" "$d"
  # R — resume the openai session on anthropic
  d=$(case_dir R)
  if (export TINYAGENT_PROVIDER=anthropic TINYAGENT_MODEL=claude-haiku-5-5; run "$d" --resume "$(basename "$sb" .jsonl)" --prompt "Which file did you create earlier? Answer with just the filename.") && grep -q 'hello.txt' "$d/out"; then
    ok "R resume openai session on anthropic"; else bad R "$(tail -c 200 "$d/out") $(tail -c 200 "$d/err")"; fi
else
  echo "  skip  E/R (ANTHROPIC_API_KEY not set)"
fi

# G — trailing slash base URL
d=$(case_dir G)
if (export OPENAI_BASE_URL=https://api.openai.com/v1/; run "$d" --debug-prompt "say ok"); then ok "G trailing-slash base URL"; else bad G "$(head -c 200 "$d/err")"; fi

# H / N2 — missing key: exit 2, nothing written
before=$(sessions_count)
d=$(case_dir H)
(unset OPENAI_API_KEY; cd "$d" && env -u OPENAI_API_KEY "$bin" --prompt hi >out 2>err </dev/null); code=$?
if [[ $code == 2 ]] && grep -q OPENAI_API_KEY "$d/err"; then ok "H missing key → exit 2"; else bad H "exit=$code $(head -c 200 "$d/err")"; fi
[[ $(sessions_count) == "$before" ]] && ok "N2 missing key writes no session" || bad N2 "session file created before key check"

# U — unknown provider: exit 2
d=$(case_dir U)
(export TINYAGENT_PROVIDER=bogus; run "$d" --prompt hi); code=$?
[[ $code == 2 ]] && ok "U unknown provider → exit 2" || bad U "exit=$code"

# N5 — bash timeout kills the whole process group
d=$(case_dir N5)
marker="sleep 3$RANDOM"
run "$d" --prompt "Call the bash tool exactly once with command \"bash -c '$marker & $marker'\" and timeout_s 2. Then report the result in one line."
sleep 3
if pgrep -f "$marker" >/dev/null; then bad N5 "orphaned '$marker' survived the timeout"; pkill -f "$marker"; else ok "N5 timeout leaves no orphans"; fi

# N6 — interactive loop on piped stdin
d=$(case_dir N6)
(cd "$d" && printf 'Reply with the single word pong.\n' | timeout 120 "$bin" >out 2>err); code=$?
if [[ $code == 0 ]] && grep -qi pong "$d/out" && ! grep -q $'\x1b' "$d/out"; then ok "N6 piped REPL turn + clean EOF exit"; else bad N6 "exit=$code $(tail -c 200 "$d/out")"; fi
# T3 — first line is the status line (no banner)
if head -1 "$d/out" | grep -qE '^.+ · coder · gpt-6-luna · 0/1M$'; then ok "T3 first line is the status line"; else bad T3 "first line: $(head -1 "$d/out")"; fi

# T8 — bash non-zero exit is not an error
d=$(case_dir T8)
run "$d" --prompt 'Call the bash tool exactly once with command "echo x; exit 3". Then reply done.'
s=$(session_of "$d/err")
if [[ -n $s ]] && jq -e -s 'any(.[]; .type=="tool_result" and .is_error==false and (.content|test("exit=3")))' "$s" >/dev/null \
   && grep -qxE '    → exit=3 · [0-9]+ lines?' "$d/out"; then
  ok "T8 bash exit=3 is not is_error; summary line"; else bad T8 "session=[$s] $(grep '→' "$d/out" | head -2 | tr '\n' '|')"; fi

# T4 — commands: /help, unknown command (incl. the removed /agent), /quit; none reach the model
d=$(case_dir T4)
(cd "$d" && printf '/help\n/agent planner\n/nope\n/quit\nnever sent\n' | timeout 30 "$bin" >out 2>err); code=$?
if [[ $code == 0 ]] && grep -q '/exit' "$d/out" && grep -qF 'unknown command: /agent planner' "$d/out" \
   && grep -qF 'unknown command: /nope' "$d/out" && ! grep -q 'never sent' "$d/out" \
   && [[ -z $(find "$HOME/.tinyagent/sessions" -newer "$d" -name '*.jsonl' -exec grep -l '"role":"user"' {} + 2>/dev/null) ]]; then
  ok "T4 /help, unknown command, /quit; nothing sent"
else bad T4 "exit=$code $(tr '\n' '|' < "$d/out" | tail -c 300)"; fi

if [[ $level == full ]]; then
  # C — delegate to explorer
  d=$(case_dir C); touch "$d/alpha.txt" "$d/beta.md"
  run "$d" --prompt "Use the delegate tool to ask the explorer to list the files in this directory, then summarize its answer in one line."
  s=$(session_of "$d/err")
  if [[ -n $s ]] && jq -e -s 'any(.[]; .type=="delegate_start" and (.parent_call_id // "") != "") and any(.[]; .type=="delegate_end" and (.parent_call_id // "") != "") and any(.[]; .type=="message" and .role=="user" and .agent=="explorer")' "$s" >/dev/null; then
    ok "C delegate (parent_call_id on both entries, brief logged as explorer user message)"; else bad C "session=[$s] $(tail -c 200 "$d/err")"; fi
  if grep -qE '^  ∘ delegate\(explorer, ".*"\)$' "$d/out" && grep -qE '^  ∘ delegate → [0-9]+ chars$' "$d/out" && grep -qE '^\[explorer\] ' "$d/out"; then
    ok "T5 transcript: delegate start/end + [explorer] lines"; else bad T5 "delegate lines missing in $d/out"; fi

  # T6 — self-delegation is rejected with an error result
  d=$(case_dir T6)
  run "$d" --agent planner --prompt "Call the delegate tool exactly once with agent \"planner\" and brief \"test\", then report the tool result verbatim."
  s=$(session_of "$d/err")
  if [[ -n $s ]] && jq -e -s 'any(.[]; .type=="tool_result" and .is_error==true) and (any(.[]; .type=="delegate_start") | not)' "$s" >/dev/null; then
    ok "T6 self-delegation rejected"; else bad T6 "session=[$s]"; fi

  # T7 — task archive path and task_list markdown (SPECIFICATION.md → Tool semantics)
  d=$(case_dir T7)
  run "$d" --agent planner --prompt 'Call task_create with title "A" and items ["one","two"]. Then call task_create with title "B" and items ["three"]. Then call task_list once. Then reply done.'
  s=$(session_of "$d/err")
  if [[ -n $s ]]; then
    sdir="${s%.jsonl}"
    archived=$(find "$sdir/archive" -name 'tasks-*.json' 2>/dev/null | wc -l | tr -d ' ')
    listing=$(jq -r -s '[.[] | select(.type=="tool_use" and .name=="task_list") | .call_id] as $ids | .[] | select(.type=="tool_result" and (.call_id as $c | $ids | index($c))) | .content' "$s")
    if [[ $archived == 1 ]] && grep -qE '^- \[ \] t[0-9]+ three$' <<<"$listing"; then
      ok "T7 task archive path + task_list markdown"; else bad T7 "archived=$archived listing=[$(head -c 120 <<<"$listing")]"; fi
  else bad T7 "no session"; fi

  # D — read_history
  d=$(case_dir D)
  run "$d" --prompt "Call the read_history tool once and tell me how many entries exist."
  s=$(session_of "$d/err")
  if [[ -n $s ]] && jq -e -s 'any(.[]; .type=="tool_use" and .name=="read_history")' "$s" >/dev/null; then ok "D read_history"; else bad D "no read_history call"; fi

  if [[ -n ${ANTHROPIC_API_KEY:-} ]]; then
    # F — mixed providers: coder openai, explorer anthropic
    d=$(case_dir F); touch "$d/gamma.txt"
    (export TINYAGENT_EXPLORER_PROVIDER=anthropic TINYAGENT_EXPLORER_MODEL=claude-haiku-5-5
     run "$d" --prompt "Use the delegate tool to ask the explorer to list the files in this directory, then summarize its answer in one line.")
    s=$(session_of "$d/err")
    if [[ -n $s ]] && jq -e -s 'any(.[]; .type=="delegate_end") and any(.[]; .type=="tool_use" and .agent=="explorer" and (.call_id|startswith("toolu_")))' "$s" >/dev/null; then
      ok "F mixed providers (explorer on anthropic)"; else bad F "session=[$s]"; fi
  fi
fi

echo "smoke: $pass passed, $fail failed  ($work)"
[[ $fail == 0 ]]
