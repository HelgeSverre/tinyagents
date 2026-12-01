# Input: slurped JSONL array (.), plus --argjson inp <tool_input_object>

def trunc200:
  gsub("\r|\n"; " ") |
  if (length > 200) then (.[0:199] + "…") else . end;

. as $entries |
if ($inp | has("expand_index")) and ($inp.expand_index != null) then
  ($inp.expand_index | floor) as $ei |
  if $ei < 0 or $ei >= ($entries | length) then
    {is_error: true, content: "expand_index \($ei) out of range"}
  else
    {is_error: false, content: ($entries[$ei] | tojson)}
  end
else
  (($inp.offset // 0) | if . < 0 then 0 else . end) as $off |
  (($inp.limit // 20) | if . <= 0 then 20 else . end) as $lim |
  ($inp.types // []) as $types |
  ($inp.role // "") as $role |
  (($inp.query // "") | ascii_downcase) as $q |

  (reduce $entries[] as $e (
    {};
    if $e.type == "tool_use" and (($e.call_id // "") != "") then .[$e.call_id] = $e.name else . end
  )) as $tnames |

  [
    range($off; $entries | length) as $i |
    ($entries[$i]) as $e |
    select(($types | length) == 0 or ($types | index($e.type))) |
    select($role == "" or ($e.type == "message" and $e.role == $role)) |
    (
      if $e.type == "session_start" then
        {who: "-", prev: "cwd=\($e.cwd // "") agent=\($e.agent // "") model=\($e.model // "")"}
      elif $e.type == "message" then
        {
          who: "\($e.agent // "")/\($e.role // "")",
          prev: (
            if ($e.content | type == "string") then $e.content
            else [($e.content // [])[] |
              if .type == "text" then .text
              elif .type == "tool_use" then "[tool_use \(.name)]"
              elif .type == "tool_result" then (.content // "")
              else empty end
            ] | join(" ")
            end
          )
        }
      elif $e.type == "tool_use" then
        {who: "\($e.agent // "")/\($e.name // "")", prev: (($e.input // {}) | tojson)}
      elif $e.type == "tool_result" then
        {who: "\($e.agent // "")/\($tnames[$e.call_id] // "tool")", prev: ($e.content // "")}
      elif $e.type == "delegate_start" then
        {who: "\($e.from // "")→\($e.to // "")", prev: ($e.brief // "")}
      elif $e.type == "delegate_end" then
        {who: "\($e.from // "")→\($e.to // "")", prev: ($e.summary // "")}
      else
        {who: "-", prev: ""}
      end
    ) as $r |
    "[\($i)] \($e.ts // "") \($e.type // "") \($r.who): \($r.prev | trunc200)" |
    select($q == "" or (ascii_downcase | contains($q)))
  ] | .[0:$lim] | join("\n") | {is_error: false, content: .}
end
