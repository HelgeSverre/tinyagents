# Input: slurped JSONL array (.), plus --argjson use_color (true/false) --arg root_agent

def trunc80:
  gsub("\r|\n"; " ") | if length > 80 then (.[0:79] + "…") else . end;

def count_lines:
  if length == 0 then 0
  else (split("\n") | length) - (if endswith("\n") then 1 else 0 end)
  end;

def arg_summary($name; $inp):
  (if $name == "bash" then ($inp.command // "")
   elif $name == "read" or $name == "write" then ($inp.path // "")
   elif $name == "grep" then
     ($inp.pattern // "") + (if (($inp.path // "") != "") then " in \($inp.path)" else "" end)
   elif $name == "read_history" then
     if ($inp | has("expand_index")) and $inp.expand_index != null then "expand \($inp.expand_index)"
     else "\($inp.offset // 0)+\($inp.limit // 20)" end
   elif $name == "task_create" then ($inp.title // "")
   elif $name == "task_update" then
     "\($inp.id // "") " + (if (($inp.status // "") != "") then $inp.status else "text" end)
   else "" end) | trunc80;

def res_summary($name; $e):
  ($e.content // "") as $c |
  if $c == "[cancelled by user]" then {txt: "cancelled", err: false}
  elif $name == "bash" then
    if ($c | startswith("killed after ")) then {txt: ($c | split("\n")[0] | trunc80), err: false}
    else
      (if ($c | contains("\nexit=")) then
         ($c | split("\nexit=")) as $p | {ex: ("exit=" + $p[-1]), body: ($p[0:-1] | join("\nexit=") + "\n")}
       elif ($c | startswith("exit=")) then {ex: $c, body: ""}
       else {ex: "exit=0", body: $c} end) as $b |
      {txt: "\($b.ex | gsub("\\s+$";"")) · \($b.body | count_lines) lines", err: false}
    end
  elif ($e.is_error // false) then
    {txt: ("error: " + ($c | split("\n")[0] | trunc80)), err: true}
  elif $name == "read" then {txt: "\($c | count_lines) lines", err: false}
  elif $name == "write" then
    ((try ($c | fromjson | .bytes_written) catch ($e.original_bytes // 0))) as $n |
    {txt: "\($n) bytes", err: false}
  elif $name == "grep" then
    ($c | count_lines) as $n |
    {txt: (if $n == 0 or ($c | gsub("\\s+";"") == "") then "no matches" else "\($n) matches" end), err: false}
  elif $name == "read_history" then
    {txt: (if ($c | gsub("^\\s+";"") | startswith("{")) then "1 entries" else "\($c | count_lines) entries" end), err: false}
  else {txt: "ok", err: false}
  end;

def color_agent($a):
  if $use_color then
    (if $a == "coder" then "1;36" elif $a == "planner" then "1;33" else "1;35" end) as $code |
    "\u001b[\($code)m[\($a)]\u001b[0m "
  else "[\($a)] " end;

. as $entries |
(reduce $entries[] as $e (
  {tnames: {}, lines: []};
  if $e.type == "message" and $e.role == "user" then
    if ($e.agent // $root_agent) != $root_agent then .
    else
      ([$e.content[]? | select(.type == "text") | .text] | join("")) as $t |
      .lines += [(if $use_color then "\u001b[1m>\u001b[0m " else "> " end) + $t]
    end
  elif $e.type == "message" and $e.role == "assistant" then
    ([$e.content[]? | select(.type == "text") | .text] | join("")) as $t |
    (if ($t | length) > 0 then
       .lines += [color_agent($e.agent // $root_agent) + ($t | rtrimstr("\n"))]
     else . end) |
    if ($e.stop_reason // "") == "cancelled" then
      .lines += [(if $use_color then "\u001b[33m[cancelled]\u001b[0m" else "[cancelled]" end)]
    else . end
  elif $e.type == "tool_use" then
    .tnames[$e.call_id] = $e.name |
    if $e.name == "delegate" then .
    else
      arg_summary($e.name; $e.input // {}) as $s |
      .lines += [if $use_color then "  \u001b[33m⊙ \($e.name)(\($s))\u001b[0m" else "  ⊙ \($e.name)(\($s))" end]
    end
  elif $e.type == "tool_result" then
    (.tnames[$e.call_id] // "") as $tn |
    if $tn == "delegate" then .
    else
      res_summary($tn; $e) as $r |
      .lines += [if $use_color then "    \u001b[\(if $r.err then "31" else "90" end)m→ \($r.txt)\u001b[0m" else "    → \($r.txt)" end]
    end
  elif $e.type == "delegate_start" then
    (($e.brief // "") | gsub("\r|\n"; " ") | .[0:60]) as $b |
    .lines += [if $use_color then "  \u001b[35m∘ delegate(\($e.to), \"\($b)\")\u001b[0m" else "  ∘ delegate(\($e.to), \"\($b)\")" end]
  elif $e.type == "delegate_end" then
    .lines += [if $use_color then "  \u001b[35m∘ delegate → \($e.summary // "" | length) chars\u001b[0m" else "  ∘ delegate → \($e.summary // "" | length) chars" end]
  else .
  end
)) | .lines[]
