# Input: slurped JSONL array (.), plus:
#   --arg agent, --arg provider, --arg model, --arg sys_prompt
#   --argjson context_window, --arg reasoning_effort, --argjson max_tokens, --argjson stream
#   --slurpfile catalog jq/tools_catalog.json

def own_entries($entries; $agent):
  reduce range(0; $entries | length) as $i (
    {depth: 0, list: []};
    ($entries[$i]) as $e |
    if $e.type == "delegate_start" and $e.from == $agent then
      .depth += 1
    elif $e.type == "delegate_end" and $e.from == $agent then
      .depth = (if .depth > 0 then .depth - 1 else 0 end)
    elif .depth == 0 and $e.agent == $agent and ($e.type == "message" or $e.type == "tool_result") then
      .list += [{orig_idx: $i, entry: $e, tokens: (((($e | tojson | utf8bytelength) + 3) / 4 | floor) | if . < 1 then 1 else . end)}]
    else .
    end
  ) | .list;

def compute_kept($own; $budget):
  ($own | length) as $n |
  if $n == 0 then {kept_start: 0}
  else
    (reduce range($n - 1; -1; -1) as $i (
      {running: 0, start: $n, stopped: false};
      if .stopped then .
      elif (.running + $own[$i].tokens) <= $budget then
        {running: (.running + $own[$i].tokens), start: $i, stopped: false}
      else
        .stopped = true
      end
    ) | .start) as $s0 |
    (if $s0 >= $n then $n - 1 else $s0 end) as $s1 |
    (if ([range($s1; $n) | $own[.].entry | select(.type == "message" and .role == "user")] | length) > 0 then
       $s1
     else
       (reduce range($s1 - 1; -1; -1) as $i (
         {start: $s1, found: false};
         if .found then .
         elif $own[$i].entry.type == "message" and $own[$i].entry.role == "user" then
           {start: $i, found: true}
         else
           {start: $i, found: false}
         end
       ) | .start)
     end) as $s2 |
    # Rule 0: drop leading non-user entries
    (reduce range($s2; $n) as $i (
      {start: $s2, found: false};
      if .found then .
      elif $own[$i].entry.type == "message" and $own[$i].entry.role == "user" then
        {start: $i, found: true}
      else
        {start: ($i + 1), found: false}
      end
    ) | .start) as $s3 |
    {kept_start: $s3}
  end;

def repair_messages($slice):
  # Collect tool_result map (dedup keep first)
  (reduce $slice[] as $it (
    {};
    ($it.entry) as $e |
    if $e.type == "tool_result" and (($e.call_id // "") != "") then
      if has($e.call_id) then .
      else .[$e.call_id] = {type: "tool_result", tool_use_id: $e.call_id, content: ($e.content // ""), is_error: ($e.is_error // false)}
      end
    elif $e.type == "message" and $e.role == "user" and ($e.content | type == "array") then
      reduce ($e.content[] | select(.type == "tool_result")) as $b (
        .;
        if has($b.tool_use_id) then . else .[$b.tool_use_id] = $b end
      )
    else .
    end
  )) as $res_map |

  # Pair assistant tool_use with matching or synthetic tool_result (rules 2, 3, 4)
  (reduce $slice[] as $it (
    {seen_use: {}, emitted: {}, msgs: []};
    ($it.entry) as $e |
    if $e.type != "message" then .
    elif $e.role == "user" then
      (if ($e.content | type == "string") then [{type: "text", text: $e.content}]
       else [($e.content // [])[] | select(.type != "tool_result")]
       end) as $blks |
      if ($blks | length) > 0 then .msgs += [{role: "user", blocks: $blks}] else . end
    elif $e.role == "assistant" then
      (reduce (($e.content // [])[]) as $b (
        {seen: .seen_use, blks: [], cids: []};
        if $b.type == "text" and (($b.text // "") != "") then
          .blks += [$b]
        elif $b.type == "tool_use" then
          if .seen[$b.id] then .
          else .seen[$b.id] = true | .blks += [$b] | .cids += [$b.id]
          end
        else .
        end
      )) as $r |
      .seen_use = $r.seen |
      if ($r.blks | length) == 0 then .
      else
        .msgs += [{role: "assistant", blocks: $r.blks}] |
        if ($r.cids | length) > 0 then
          (reduce $r.cids[] as $cid (
            {emitted: .emitted, rblks: []};
            if .emitted[$cid] then .
            else
              .emitted[$cid] = true |
              .rblks += [($res_map[$cid] // {type: "tool_result", tool_use_id: $cid, content: "[tool call interrupted: no result recorded]", is_error: true})]
            end
          )) as $rr |
          .emitted = $rr.emitted |
          if ($rr.rblks | length) > 0 then .msgs += [{role: "user", blocks: $rr.rblks}] else . end
        else .
        end
      end
    else .
    end
  ) | .msgs);

def to_openai_messages($sys; $msgs):
  [{role: "system", content: $sys}] +
  (reduce $msgs[] as $m (
    [];
    if $m.role == "user" then
      . +
      [$m.blocks[] | select(.type == "tool_result") | {
        role: "tool",
        tool_call_id: .tool_use_id,
        content: (if .is_error then ("Error: " + (.content // "")) else (.content // "") end)
      }] +
      (([$m.blocks[] | select(.type == "text") | .text] | join("")) as $t |
        if ($t | length) > 0 then [{role: "user", content: $t}] else [] end)
    elif $m.role == "assistant" then
      ([$m.blocks[] | select(.type == "text") | .text] | join("")) as $t |
      [$m.blocks[] | select(.type == "tool_use") | {
        id: .id,
        type: "function",
        function: {name: .name, arguments: ((.input // {}) | tojson)}
      }] as $tcs |
      . + [
        {
          role: "assistant",
          content: (if ($t | length) > 0 then $t elif ($tcs | length) > 0 then null else "" end)
        } + (if ($tcs | length) > 0 then {tool_calls: $tcs} else {} end)
      ]
    else .
    end
  ));

def to_anthropic_messages($msgs):
  # Rule 5: merge consecutive same-role messages; tool_result blocks go before text in user messages
  (reduce $msgs[] as $m (
    [];
    if ($m.blocks | length) == 0 then .
    elif (length > 0) and (.[-1].role == $m.role) then
      .[-1].blocks += $m.blocks
    else
      . + [$m]
    end
  )) |
  map(
    if .role == "user" then
      {
        role: "user",
        content: (
          [.blocks[] | select(.type == "tool_result") | {type: "tool_result", tool_use_id: .tool_use_id, content: (.content // ""), is_error: (.is_error // false)}] +
          [.blocks[] | select(.type == "text" and ((.text // "") != "")) | {type: "text", text: .text}]
        )
      }
    else
      {
        role: "assistant",
        content: [
          .blocks[] |
          if .type == "text" and ((.text // "") != "") then {type: "text", text: .text}
          elif .type == "tool_use" then {type: "tool_use", id: .id, name: .name, input: (.input // {})}
          else empty
          end
        ]
      }
    end
  );

. as $entries |
($entries | length) as $total |
(if $total > 0 then $total - 1 else 0 end) as $last_idx |
own_entries($entries; $agent) as $own |
((($context_window * 30) / 100 | floor) | if . < 1 then 1 else . end) as $budget |
compute_kept($own; $budget).kept_start as $ks |
(if $ks <= 0 or ($own | length) == 0 then
   "History: entries 0..\($last_idx) are all in context."
 else
   (if $ks < ($own | length) then $own[$ks].orig_idx else $last_idx end) as $fk |
   (if $fk > 0 then $fk - 1 else 0 end) as $k |
   "History: entries 0..\($k) are not in context; call read_history to fetch them. Entries \($k + 1)..\($last_idx) follow."
 end) as $manifest |
($sys_prompt + "\n\n" + $manifest) as $full_sys |
repair_messages($own[$ks:]) as $repaired |
[$catalog[0][] | select(.agents | index($agent))] as $agent_tools |

if $provider == "anthropic" then
  {
    model: $model,
    max_tokens: $max_tokens,
    stream: $stream,
    system: $full_sys,
    messages: to_anthropic_messages($repaired),
    tools: [$agent_tools[] | {name: .name, description: .description, input_schema: .input_schema}]
  }
else
  {
    model: $model,
    stream: $stream,
    max_completion_tokens: $max_tokens,
    messages: to_openai_messages($full_sys; $repaired),
    tools: [$agent_tools[] | {type: "function", function: {name: .name, description: .description, parameters: .input_schema}}]
  }
  + (if $stream then {stream_options: {include_usage: true}} else {} end)
  + (if ($reasoning_effort | length) > 0 then {reasoning_effort: $reasoning_effort} else {} end)
end
