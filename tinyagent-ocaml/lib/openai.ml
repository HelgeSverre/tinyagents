(* `openai` wire format — Chat Completions, SSE.

   Anything OpenAI-compatible works through OPENAI_BASE_URL (Groq,
   OpenRouter, Ollama, vLLM, …).

   SSE has no `event:` lines:
     data: {"choices":[{"delta":{"content":"…","tool_calls":[…]},"finish_reason":null}]}
     data: {"choices":[],"usage":{…}}          ← stream_options.include_usage
     data: [DONE]
*)

open Yojson.Safe.Util

(* Total `member`: `Null for absent keys and non-objects alike. *)
let mem k (j : Yojson.Safe.t) : Yojson.Safe.t =
  match j with `Assoc l -> Option.value ~default:`Null (List.assoc_opt k l) | _ -> `Null

(* ---- neutral log → Chat Completions messages ---- *)

let text_of blocks =
  List.filter_map (function Types.Text s -> Some s | _ -> None) blocks
  |> String.concat ""

(* One neutral message can fan out: each tool_result is its own `tool`
   message on this wire. *)
let message_out (m : Types.message) : Yojson.Safe.t list =
  match m.role with
  | User ->
      let tool_msgs = List.filter_map (function
        | Types.Tool_result { call_id; content; is_error } ->
            Some (`Assoc [ "role", `String "tool";
                           "tool_call_id", `String call_id;
                           "content", `String (if is_error then "Error: " ^ content
                                               else content) ])
        | _ -> None) m.content in
      let text = text_of m.content in
      tool_msgs @ (if text = "" then []
                   else [ `Assoc [ "role", `String "user"; "content", `String text ] ])
  | Assistant ->
      let tool_calls = List.filter_map (fun (b : Types.content_block) ->
        match b with
        | Tool_use { call_id; name; input } ->
            Some (`Assoc [
              "id", `String call_id;
              "type", `String "function";
              "function", `Assoc [ "name", `String name;
                                   "arguments", `String (Yojson.Safe.to_string input) ] ])
        | _ -> None) m.content in
      let content = match text_of m.content with "" -> `Null | t -> `String t in
      [ `Assoc ([ "role", `String "assistant"; "content", content ]
                @ if tool_calls = [] then [] else [ "tool_calls", `List tool_calls ]) ]

let tools_out tools : Yojson.Safe.t =
  `List (List.map (fun (name, desc, schema) ->
    `Assoc [ "type", `String "function";
             "function", `Assoc [ "name", `String name;
                                  "description", `String desc;
                                  "parameters", schema ] ]) tools)

let build_body (req : Types.request) ~stream ~max_tokens : Yojson.Safe.t =
  let system = `Assoc [ "role", `String "system"; "content", `String req.system ] in
  let opt cond fields = if cond then fields else [] in
  `Assoc (List.concat [
    [ "model", `String req.model ];
    opt stream [ "stream", `Bool true;
                 "stream_options", `Assoc [ "include_usage", `Bool true ] ];
    (* never "max_tokens": current OpenAI models reject it *)
    [ "max_completion_tokens", `Int max_tokens ];
    (match Config.reasoning_effort () with
     | Some e -> [ "reasoning_effort", `String e ]
     | None -> []);
    [ "messages", `List (system :: List.concat_map message_out req.messages) ];
    opt (req.tools <> []) [ "tools", tools_out req.tools ];
  ])

let url () = Config.base_url Config.Openai ^ "/chat/completions"

let headers () = [ "Authorization", "Bearer " ^ Config.api_key Config.Openai ]

(* ---- stream → Types.delta ---- *)

let stop_of_finish = function
  | "tool_calls" -> Types.Tool_use
  | "length" -> Types.Max_tokens
  | _ -> Types.End_turn                  (* "stop" and anything unknown *)

let usage_of j : Types.usage =
  let int k o = try o |> mem k |> to_int with _ -> 0 in
  { input_tokens = int "prompt_tokens" j;
    output_tokens = int "completion_tokens" j;
    cache_read = (try int "cached_tokens" (mem "prompt_tokens_details" j) with _ -> 0) }

let stream (req : Types.request) ~on_delta ~cancel : Http.response =
  let headers = ("Accept", "text/event-stream") :: headers () in
  let body = Yojson.Safe.to_string (build_body req ~stream:true ~max_tokens:Config.max_output_tokens) in
  (* tool_calls are keyed by `index`; only the first chunk carries the id. *)
  let ids : (int, string) Hashtbl.t = Hashtbl.create 4 in
  let stop = ref Types.End_turn and usage = ref Types.zero_usage in
  let on_tool_call tc =
    let idx = try mem "index" tc |> to_int with _ -> 0 in
    let fn = mem "function" tc in
    let str k o = match mem k o with `String s -> s | _ -> "" in
    let id =
      match Hashtbl.find_opt ids idx with
      | Some id -> id
      | None ->
          let id = match str "id" tc with "" -> Printf.sprintf "call_%d" idx | s -> s in
          Hashtbl.add ids idx id;
          on_delta (Types.D_tool_use_start { call_id = id; name = str "name" fn });
          id
    in
    match str "arguments" fn with
    | "" -> ()
    | chunk -> on_delta (Types.D_tool_use_input_delta { call_id = id; json_chunk = chunk })
  in
  let on_choice ch =
    let delta = mem "delta" ch in
    (match mem "content" delta with
     | `String s when s <> "" -> on_delta (Types.D_text s)
     | _ -> ());
    (match mem "tool_calls" delta with
     | `List tcs -> List.iter on_tool_call tcs
     | _ -> ());
    match mem "finish_reason" ch with
    | `String r -> stop := stop_of_finish r
    | _ -> ()
  in
  let on_event (ev : Sse.event) =
    if ev.data = "[DONE]" then
      on_delta (Types.D_message_stop { stop_reason = !stop; usage = !usage })
    else
      match Yojson.Safe.from_string ev.data with
      | exception _ -> ()
      | j ->
          (match mem "error" j with
           | `Null -> ()
           | e -> on_delta (Types.D_error
                              (try mem "message" e |> to_string
                               with _ -> Yojson.Safe.to_string e)));
          (match mem "usage" j with
           | `Assoc _ as u -> usage := usage_of u
           | _ -> ());
          (match mem "choices" j with
           | `List chs -> List.iter on_choice chs
           | _ -> ())
  in
  let p = Sse.create ~on_event in
  Http.post ~url:(url ()) ~headers ~body ~on_chunk:(Sse.feed p) ~cancel
    ~idle_timeout:(Config.idle_timeout ()) ()

let create_once ~max_tokens (req : Types.request) : Http.response =
  Http.post ~url:(url ()) ~headers:(headers ())
    ~body:(Yojson.Safe.to_string (build_body req ~stream:false ~max_tokens)) ()
