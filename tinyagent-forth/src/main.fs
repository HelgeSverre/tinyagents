\ tinyagent-forth entrypoint: CLI parser, env config, lazy key check, REPL

include ffi.fs
include buf.fs
include util.fs
include json.fs
include prompts.fs
include session.fs
include term.fs
include tools.fs
include provider.fs
include agent.fs

\ ── CLI Options ──────────────────────────────────────────────────────────────
AG_CODER value opt-agent
false value opt-agent-explicit?
false value opt-has-resume?
0 value opt-resume-a   0 value opt-resume-n
false value opt-has-prompt?
0 value opt-prompt-a   0 value opt-prompt-n
false value opt-has-debug?
0 value opt-debug-a    0 value opt-debug-n
false value opt-help?

: exit-with ( code -- )
  ta-term-restore
  (bye) ;

: print-help ( -- )
  s\" tinyagent-forth — minimal AI coding agent (Gforth track)\n\n" out-str
  s\" Usage:\n  tinyagent-forth [options]\n\n" out-str
  s\" Options:\n" out-str
  s\"   --agent <coder|planner|explorer>  Select session agent (default: coder)\n" out-str
  s\"   --resume <id|last>                Resume an existing session\n" out-str
  s\"   --prompt <text>                   Run one headless turn and exit\n" out-str
  s\"   --debug-prompt <text>             Send one non-streaming request and print raw JSON to stderr\n" out-str
  s\"   -h, --help                        Show this help message\n" out-str ;

: parse-cli ( -- ok? )
  \ Find "--" separator in gforth argv (passed by launcher wrapper)
  1 { i }
  argc @ { n }
  false { found-sep }
  begin i n < found-sep 0= and while
    i arg s" --" s= if true to found-sep then
    i 1+ to i
  repeat
  begin i n < while
    i arg { a l }
    a l s" -h" s= a l s" --help" s= or if
      true to opt-help?
      i 1+ to i
    else a l s" --agent" s= if
      i 1+ n >= if s\" error: missing value for --agent\n" err-str false exit then
      i 1+ arg parse-agent 0= if
        drop s" error: unknown agent: " err-str i 1+ arg err-str err-nl false exit
      then
      to opt-agent true to opt-agent-explicit?
      i 2 + to i
    else a l s" --resume" s= if
      i 1+ n >= if s\" error: missing value for --resume\n" err-str false exit then
      i 1+ arg s-dup to opt-resume-n to opt-resume-a
      true to opt-has-resume?
      i 2 + to i
    else a l s" --prompt" s= if
      i 1+ n >= if s\" error: missing value for --prompt\n" err-str false exit then
      i 1+ arg s-dup to opt-prompt-n to opt-prompt-a
      true to opt-has-prompt?
      i 2 + to i
    else a l s" --debug-prompt" s= if
      i 1+ n >= if s\" error: missing value for --debug-prompt\n" err-str false exit then
      i 1+ arg s-dup to opt-debug-n to opt-debug-a
      true to opt-has-debug?
      i 2 + to i
    else
      s" error: unknown flag: " err-str a l err-str err-nl false exit
    then then then then then
  repeat
  true ;

\ ── Environment Config Resolution ────────────────────────────────────────────
: parse-provider ( a n -- prov ok? )
  2dup s" openai"    s= if 2drop PROV_OPENAI    true exit then
  2dup s" anthropic" s= if 2drop PROV_ANTHROPIC true exit then
  2drop PROV_OPENAI false ;

: default-model-for ( prov ag -- a n )
  swap PROV_ANTHROPIC = if
    AG_EXPLORER = if s" claude-haiku-5-5" else s" claude-opus-5-5" then
  else
    drop s" gpt-6-luna"
  then ;

: resolve-agent-cfg ( ag gprov gmod-a gmod-n -- ok? )
  { ag gprov gma gmn }
  64 buf-new { ek }
  \ Check TINYAGENT_<AGENT>_PROVIDER
  s" TINYAGENT_" ek buf-app ag agent-upper ek buf-app s" _PROVIDER" ek buf-app
  gprov { prov }
  ek buf-str env-non-empty if
    2dup parse-provider 0= if
      drop s" error: unknown provider in " err-str ek buf-str err-str s" : " err-str err-str err-nl
      ek buf-free false exit
    then
    nip nip to prov
  else 2drop then
  prov cfg-ag-prov ag cells + !

  \ Check TINYAGENT_<AGENT>_MODEL
  ek buf-clear
  s" TINYAGENT_" ek buf-app ag agent-upper ek buf-app s" _MODEL" ek buf-app
  ek buf-str env-non-empty if
    s-dup
  else
    2drop
    gmn 0> if gma gmn s-dup else prov ag default-model-for s-dup then
  then
  cfg-ag-mod-n ag cells + !
  cfg-ag-mod-a ag cells + !
  ek buf-free true ;

: load-config ( -- ok? )
  PROV_OPENAI { gprov }
  s" TINYAGENT_PROVIDER" env-non-empty if
    2dup parse-provider 0= if
      drop s" error: unknown provider in TINYAGENT_PROVIDER: " err-str err-str err-nl false exit
    then
    nip nip to gprov
  else 2drop then

  s" TINYAGENT_MODEL" env-non-empty if s-dup else 2drop 0 0 then { gma gmn }

  AG_CODER    gprov gma gmn resolve-agent-cfg 0= if gma ?dup if free drop then false exit then
  AG_PLANNER  gprov gma gmn resolve-agent-cfg 0= if gma ?dup if free drop then false exit then
  AG_EXPLORER gprov gma gmn resolve-agent-cfg 0= if gma ?dup if free drop then false exit then
  gma ?dup if free drop then

  s" OPENAI_API_KEY" env-non-empty if s-dup else 2drop 0 0 then to cfg-openai-key-n to cfg-openai-key-a
  s" ANTHROPIC_API_KEY" env-non-empty if s-dup else 2drop 0 0 then to cfg-anthropic-key-n to cfg-anthropic-key-a
  s" OPENAI_BASE_URL" env-non-empty if strip-trailing-slash s-dup else 2drop s" https://api.openai.com/v1" s-dup then
  to cfg-openai-base-n to cfg-openai-base-a
  s" ANTHROPIC_BASE_URL" env-non-empty if strip-trailing-slash s-dup else 2drop s" https://api.anthropic.com" s-dup then
  to cfg-anthropic-base-n to cfg-anthropic-base-a
  s" OPENAI_REASONING_EFFORT" env-get if s-dup else 2drop s" none" s-dup then
  to cfg-reasoning-n to cfg-reasoning-a

  s" TINYAGENT_CONTEXT_WINDOW" 1000000 env-int to cfg-ctx-window
  s" TINYAGENT_IDLE_TIMEOUT_S" 60 env-int to cfg-idle-timeout-s
  true ;

: validate-keys ( -- ok? )
  false { need-o } false { need-a }
  3 0 ?do
    i ag-prov PROV_ANTHROPIC = if true to need-a else true to need-o then
  loop
  need-o cfg-openai-key-n 0= and if
    s\" error: OPENAI_API_KEY is not set\n" err-str false exit
  then
  need-a cfg-anthropic-key-n 0= and if
    s\" error: ANTHROPIC_API_KEY is not set\n" err-str false exit
  then
  true ;

\ ── Modes ────────────────────────────────────────────────────────────────────
: run-debug-prompt-mode ( cwd-a cwd-n -- )
  { ca cn }
  validate-keys 0= if 2 exit-with then
  128 buf-new { brb } brb detect-git-branch
  \ Populate temporary session metadata for prepare-system-prompt
  ca cn s-dup to sess-cwd-n to sess-cwd-a
  brb buf-str s-dup to sess-branch-n to sess-branch-a
  brb buf-free

  4096 buf-new { sysb }
  AG_CODER s" " sysb prepare-system-prompt
  4096 buf-new { outj }
  256  buf-new { oute }
  AG_CODER sysb buf-str opt-debug-a opt-debug-n outj oute provider-debug-prompt if
    outj buf-str err-str
    outj buf-len 0> if outj buf-str + 1- c@ 10 <> if err-nl then else err-nl then
    sysb buf-free outj buf-free oute buf-free
    0 exit-with
  else
    s" error: " err-str oute buf-str err-str err-nl
    sysb buf-free outj buf-free oute buf-free
    1 exit-with
  then ;

: init-or-resume-session ( cwd-a cwd-n -- active-ag )
  { ca cn }
  opt-has-resume? if
    opt-resume-a opt-resume-n session-load 0= if
      s" error: session not found: " err-str opt-resume-a opt-resume-n err-str err-nl
      2 exit-with
    then
    opt-agent-explicit? opt-agent sess-agent <> and if
      s" error: --agent " err-str opt-agent agent-name err-str
      s"  conflicts with resumed session agent " err-str sess-agent agent-name err-str err-nl
      2 exit-with
    then
    sess-cwd-n 0> if
      sess-cwd-a sess-cwd-n ta-dir-exists if
        sess-cwd-a sess-cwd-n ta-chdir drop
      else
        s" warning: session directory no longer exists: " err-str sess-cwd-a sess-cwd-n err-str err-nl
      then
    then
    sess-agent
  else
    128 buf-new { brb } brb detect-git-branch
    ca cn brb buf-str opt-agent opt-agent ag-model session-init-new
    brb buf-free
    opt-agent
  then ;

: run-prompt-mode ( ag -- )
  { ag }
  validate-keys 0= if 2 exit-with then
  ag opt-prompt-a opt-prompt-n log-user-message
  ta-sigint-clear
  512 buf-new { outt }
  ag false outt run-agent-loop { st }
  outt buf-free
  s" session: " err-str sess-path-a sess-path-n err-str err-nl
  st TR_OK = if 0 else 1 then exit-with ;

: handle-slash-command ( a n -- )
  2dup s" /help" s= if 2drop s\" /help\n/exit\n/quit\n" out-str exit then
  2dup s" /exit" s= if 2drop 0 exit-with then
  2dup s" /quit" s= if 2drop 0 exit-with then
  s" unknown command: " out-str out-str s\"   (try /help)\n" out-str ;

: run-repl-mode ( ag -- )
  { ag }
  opt-has-resume? if session-replay-transcript then
  ag session-last-used-tokens { used }
  256 buf-new { statb }
  512 buf-new { lineb }
  512 buf-new { outt }
  false { keys-ok }

  sess-cwd-a sess-cwd-n ag ag ag-model used cfg-ctx-window statb format-status-line
  statb buf-str print-status-line

  begin
    statb buf-str lineb prompt-read-line 0= if
      statb buf-free lineb buf-free outt buf-free
      0 exit-with
    then
    lineb buf-str s-trim-spaces { ta tn }
    tn 0> if
      ta c@ [char] / = if
        ta tn handle-slash-command
      else
        ta tn hist-add
        keys-ok 0= if
          validate-keys 0= if 2 exit-with then
          true to keys-ok
        then
        ta-term-cooked-turn
        ta-sigint-clear
        ag ta tn log-user-message
        ag false outt run-agent-loop { st }
        ta-term-restore
        st TR_CANCELLED <> if
          ag session-last-used-tokens to used
        then
        sess-cwd-a sess-cwd-n ag ag ag-model used cfg-ctx-window statb format-status-line
        statb buf-str print-status-line
      then
    then
  again ;

: main ( -- )
  term-init
  ta-install-signals
  parse-cli 0= if 2 exit-with then
  opt-help? if print-help 0 exit-with then
  load-config 0= if 2 exit-with then
  get-cwd-str strip-trailing-slash s-dup { ca cn }
  opt-has-debug? if
    ca cn run-debug-prompt-mode
  else
    ca cn init-or-resume-session { ag }
    opt-has-prompt? if
      ag run-prompt-mode
    else
      ag run-repl-mode
    then
  then ;

main
