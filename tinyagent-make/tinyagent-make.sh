#!/usr/bin/env bash
set -uo pipefail

TRACK_DIR=$(cd "$(dirname "$0")" && pwd)
MK="$TRACK_DIR/build/tinyagent.mk"
OPS="$TRACK_DIR/helpers/ops.py"
LINEEDIT="$TRACK_DIR/helpers/lineedit.py"

# Keep real stderr on fd 3 so GNU Make's own diagnostic chatter (2>/dev/null) never leaks to the PTY
exec 3>&2

STATE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/tinyagent-make.XXXXXX")
SAVED_STTY=""
STDIN_TTY=0
STDOUT_TTY=0
[[ -t 0 ]] && STDIN_TTY=1
[[ -t 1 ]] && STDOUT_TTY=1
if [[ $STDIN_TTY == 1 ]]; then
  SAVED_STTY=$(stty -g </dev/stdin 2>/dev/null || true)
fi

cleanup() {
  if [[ -n "$SAVED_STTY" ]]; then
    stty "$SAVED_STTY" </dev/stdin 2>/dev/null || true
  fi
  rm -rf "$STATE_DIR"
}
trap cleanup EXIT
trap 'cleanup; exit 143' TERM
trap 'cleanup; exit 129' HUP

USE_COLOR=0
if [[ $STDOUT_TTY == 1 && -z "${NO_COLOR:-}" ]]; then
  USE_COLOR=1
fi

# ── Parse CLI flags ──────────────────────────────────────────────────────────
AGENT="coder"
AGENT_EXPLICIT=0
HAS_RESUME=0
RESUME_SPEC=""
HAS_PROMPT=0
PROMPT_TEXT=""
HAS_DEBUG_PROMPT=0
DEBUG_PROMPT_TEXT=""
SHOW_HELP=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) SHOW_HELP=1; shift ;;
    --agent)
      [[ $# -lt 2 ]] && { echo "error: missing value for --agent" >&3; exit 2; }
      case "$2" in
        coder|planner|explorer) AGENT="$2"; AGENT_EXPLICIT=1 ;;
        *) echo "error: unknown agent: $2" >&3; exit 2 ;;
      esac
      shift 2 ;;
    --resume)
      [[ $# -lt 2 ]] && { echo "error: missing value for --resume" >&3; exit 2; }
      HAS_RESUME=1; RESUME_SPEC="$2"; shift 2 ;;
    --prompt)
      [[ $# -lt 2 ]] && { echo "error: missing value for --prompt" >&3; exit 2; }
      HAS_PROMPT=1; PROMPT_TEXT="$2"; shift 2 ;;
    --debug-prompt)
      [[ $# -lt 2 ]] && { echo "error: missing value for --debug-prompt" >&3; exit 2; }
      HAS_DEBUG_PROMPT=1; DEBUG_PROMPT_TEXT="$2"; shift 2 ;;
    *)
      echo "error: unknown flag: $1" >&3; exit 2 ;;
  esac
done

if [[ $SHOW_HELP == 1 ]]; then
  cat <<'EOF'
tinyagent-make — minimal AI coding agent (GNU Make track)

Usage:
  tinyagent-make [options]

Options:
  --agent <coder|planner|explorer>  Select session agent (default: coder)
  --resume <id|last>                Resume an existing session
  --prompt <text>                   Run one headless turn and exit
  --debug-prompt <text>             Send one non-streaming request and print raw JSON to stderr
  -h, --help                        Show this help message
EOF
  exit 0
fi

run_make() {
  local target=$1; shift
  make --no-print-directory -s -f "$MK" "$target" \
    TRACK_DIR="$TRACK_DIR" STATE_DIR="$STATE_DIR" \
    AGENT="$AGENT" SESSION_FILE="$SESSION_FILE" SESSION_ID="$SESSION_ID" \
    CWD="$CWD" GIT_BRANCH="$GIT_BRANCH" USE_COLOR="$USE_COLOR" "$@" 2>/dev/null
}

# Validate provider env vars up front via Make
SESSION_FILE=""
SESSION_ID=""
CWD=$(pwd)
GIT_BRANCH=""
if ! run_make check-providers; then
  ec=$(cat "$STATE_DIR/exit_code" 2>/dev/null || echo 2)
  exit "$ec"
fi

detect_git_branch() {
  git rev-parse --abbrev-ref HEAD </dev/null 2>/dev/null || true
}

# ── --debug-prompt mode ──────────────────────────────────────────────────────
if [[ $HAS_DEBUG_PROMPT == 1 ]]; then
  GIT_BRANCH=$(detect_git_branch)
  printf '%s' "$DEBUG_PROMPT_TEXT" > "$STATE_DIR/prompt.txt"
  run_make debug-prompt AGENT=coder || true
  ec=$(cat "$STATE_DIR/exit_code" 2>/dev/null || echo 1)
  exit "$ec"
fi

# ── Session init / --resume ──────────────────────────────────────────────────
if [[ $HAS_RESUME == 1 ]]; then
  meta=$("$OPS" resolve_resume "$RESUME_SPEC" 2>/dev/null || true)
  if [[ -z "$meta" ]]; then
    echo "error: session not found: $RESUME_SPEC" >&3
    exit 2
  fi
  orig_agent=$(jq -r '.agent' <<<"$meta")
  if [[ $AGENT_EXPLICIT == 1 && "$AGENT" != "$orig_agent" ]]; then
    echo "error: --agent $AGENT conflicts with resumed session agent $orig_agent" >&3
    exit 2
  fi
  AGENT="$orig_agent"
  SESSION_FILE=$(jq -r '.path' <<<"$meta")
  SESSION_ID=$(jq -r '.id' <<<"$meta")
  orig_cwd=$(jq -r '.cwd' <<<"$meta")
  GIT_BRANCH=$(jq -r '.git_branch' <<<"$meta")
  if [[ -n "$orig_cwd" ]]; then
    if [[ -d "$orig_cwd" ]]; then
      cd "$orig_cwd" && CWD="$orig_cwd"
    else
      echo "warning: session directory no longer exists: $orig_cwd" >&3
    fi
  fi
else
  SESSION_ID=$("$OPS" ulid)
  SESSION_FILE="$HOME/.tinyagent/sessions/$SESSION_ID.jsonl"
  GIT_BRANCH=$(detect_git_branch)
fi

# ── --prompt headless mode ───────────────────────────────────────────────────
if [[ $HAS_PROMPT == 1 ]]; then
  printf '%s' "$PROMPT_TEXT" > "$STATE_DIR/prompt.txt"
  run_make prompt || true
  ec=$(cat "$STATE_DIR/exit_code" 2>/dev/null || echo 1)
  exit "$ec"
fi

# ── Interactive REPL mode ────────────────────────────────────────────────────
run_make status-line
if [[ $HAS_RESUME == 1 ]]; then
  run_make replay
fi

HIST_FILE="$STATE_DIR/history.json"
printf '[]' > "$HIST_FILE"
KEYS_CHECKED=0

# In interactive TTY mode, trap SIGINT in the wrapper so Ctrl-C cancels a running turn without exiting the REPL
if [[ $STDIN_TTY == 1 && $STDOUT_TTY == 1 ]]; then
  trap ':' INT
else
  trap 'exit 0' INT
fi

while true; do
  status_line=$(cat "$STATE_DIR/status_line.txt" 2>/dev/null || true)
  if [[ $STDIN_TTY == 1 && $STDOUT_TTY == 1 ]]; then
    rm -f "$STATE_DIR/line.txt"
    "$LINEEDIT" "$status_line" "$HIST_FILE" "$STATE_DIR/line.txt"
    rc=$?
    if [[ $rc -ne 0 ]]; then
      exit 0
    fi
    line=$(cat "$STATE_DIR/line.txt")
  else
    if ! IFS= read -r line; then
      if [[ -z "$line" ]]; then exit 0; fi
    fi
    line="${line%$'\r'}"
  fi

  # Trim leading and trailing spaces only
  trimmed="$line"
  trimmed="${trimmed#"${trimmed%%[! ]*}"}"
  trimmed="${trimmed%"${trimmed##*[! ]}"}"
  if [[ -z "$trimmed" ]]; then
    continue
  fi

  # Update in-session history (skip duplicate of previous entry)
  jq --arg l "$trimmed" 'if (length > 0 and .[-1] == $l) then . else . + [$l] end' "$HIST_FILE" > "$HIST_FILE.tmp" && mv "$HIST_FILE.tmp" "$HIST_FILE"

  # Interactive commands
  if [[ "$trimmed" == /* ]]; then
    case "$trimmed" in
      /help) printf '/help\n/exit\n/quit\n' ;;
      /exit|/quit) exit 0 ;;
      *) printf 'unknown command: %s  (try /help)\n' "$trimmed" ;;
    esac
    continue
  fi

  # Lazy API key check on first submit (before creating session file)
  if [[ $KEYS_CHECKED == 0 ]]; then
    if ! run_make check-keys; then
      ec=$(cat "$STATE_DIR/exit_code" 2>/dev/null || echo 2)
      exit "$ec"
    fi
    KEYS_CHECKED=1
  fi

  # Cooked mode with ECHOCTL cleared during turn so ^C is not echoed into the transcript
  if [[ -n "$SAVED_STTY" ]]; then
    stty "$SAVED_STTY" -echoctl </dev/stdin 2>/dev/null || true
  fi

  printf '%s' "$trimmed" > "$STATE_DIR/prompt.txt"
  rm -f "$STATE_DIR/d0/turn_status" "$STATE_DIR/d0/stream.json"
  run_make log-user
  run_make agent-loop || true
  if [[ ! -f "$STATE_DIR/d0/turn_status" ]]; then
    run_make cancel-cleanup || true
  fi
  run_make status-line
done
