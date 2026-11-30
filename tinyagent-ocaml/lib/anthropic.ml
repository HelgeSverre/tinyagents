(* `anthropic` wire format — Messages, SSE.

   Event shapes:
     event: message_start        data: {type:"message_start", message:{...usage...}}
     event: content_block_start  data: {type, index, content_block:{type,...}}
     event: content_block_delta  data: {type, index, delta:{type, text?, partial_json?}}
     event: content_block_stop   data: {...}
     event: message_delta        data: {type, delta:{stop_reason,...}, usage:{out}}
     event: message_stop         data: {...}
     event: error                data: {type:"error", error:{message}}
     event: ping                 — ignore
*)

(* The session log already stores Anthropic-shaped blocks, so the request is
   the log nearly verbatim. Thinking blocks are dropped upstream (they would
   need signatures). *)
let messages_out (msgs : Types.message list) : Yojson.Safe.t =
  `List (List.map (fun (m : Types.message) ->
    `Assoc [
      "role", `String (Types.role_to_string m.role);
      "content", `List (List.map Types.content_block_to_yojson m.content);
    ]) msgs)

let tools_out tools : Yojson.Safe.t =
  `List (List.map (fun (name, desc, schema) ->
    `Assoc [ "name", `String name;
             "description", `String desc;
             "input_schema", schema ]) tools)

let build_body (req : Types.request) ~stream ~max_tokens : Yojson.Safe.t =
  `Assoc (List.concat [
    [ "model", `String req.model;
      "max_tokens", `Int max_tokens;
      "system", `String req.system;
      "messages", messages_out req.messages ];
    (if req.tools = [] then [] else [ "tools", tools_out req.tools ]);
    (if stream then [ "stream", `Bool true ] else []);
  ])

let url () = Config.base_url Config.Anthropic ^ "/v1/messages"

let headers () =
  [ "x-api-key", Config.api_key Config.Anthropic;
    "anthropic-version", Config.anthropic_version ]

let usage_of j : Types.usage =
  let open Yojson.Safe.Util in
  let get k = try member k j |> to_int with _ -> 0 in
  { input_tokens = get "input_tokens";
    output_tokens = get "output_tokens";
    cache_read = get "cache_read_input_tokens" }

let create_once ~max_tokens (req : Types.request) : Http.response =
  Http.post ~url:(url ()) ~headers:(headers ())
    ~body:(Yojson.Safe.to_string (build_body req ~stream:false ~max_tokens)) ()

let stream (req : Types.request) ~on_delta ~cancel : Http.response =
  let headers = ("accept", "text/event-stream") :: headers () in
  let body = Yojson.Safe.to_string (build_body req ~stream:true ~max_tokens:Config.max_output_tokens) in
  (* content_block index → tool_use id, for routing input_json_delta. *)
  let ids : (int, string) Hashtbl.t = Hashtbl.create 4 in
  (* message_start carries input usage, message_delta the output usage and
     stop_reason; the final Stop goes out at message_stop. *)
  let usage = ref Types.zero_usage and stop = ref Types.End_turn in
  let handle_event (ev : Sse.event) =
    let open Yojson.Safe.Util in
    match Yojson.Safe.from_string ev.data with
    | exception _ -> ()
    | j ->
        let str k o = try member k o |> to_string with _ -> "" in
        let idx = try member "index" j |> to_int with _ -> 0 in
        match str "type" j with
        | "message_start" ->
            (try usage := usage_of (member "message" j |> member "usage") with _ -> ());
            on_delta Types.D_message_start
        | "content_block_start" ->
            let cb = member "content_block" j in
            if str "type" cb = "tool_use" then begin
              let id = str "id" cb in
              Hashtbl.replace ids idx id;
              on_delta (Types.D_tool_use_start { call_id = id; name = str "name" cb })
            end
        | "content_block_delta" ->
            let d = member "delta" j in
            (match str "type" d with
             | "text_delta" -> on_delta (Types.D_text (str "text" d))
             | "thinking_delta" -> on_delta (Types.D_thinking (str "thinking" d))
             | "input_json_delta" ->
                 Option.iter (fun call_id ->
                   on_delta (Types.D_tool_use_input_delta
                               { call_id; json_chunk = str "partial_json" d }))
                   (Hashtbl.find_opt ids idx)
             | _ -> ())
        | "content_block_stop" -> on_delta Types.D_content_block_stop
        | "message_delta" ->
            let u = try usage_of (member "usage" j) with _ -> Types.zero_usage in
            usage := { output_tokens = u.output_tokens;
                       input_tokens = max !usage.input_tokens u.input_tokens;
                       cache_read = max !usage.cache_read u.cache_read };
            (match str "stop_reason" (member "delta" j) with
             | "" -> ()
             | r -> stop := Types.stop_reason_of_string r)
        | "message_stop" ->
            on_delta (Types.D_message_stop { stop_reason = !stop; usage = !usage })
        | "error" ->
            on_delta (Types.D_error
                        (try member "error" j |> member "message" |> to_string
                         with _ -> ev.data))
        | _ -> ()
  in
  let p = Sse.create ~on_event:handle_event in
  Http.post ~url:(url ()) ~headers ~body ~on_chunk:(Sse.feed p) ~cancel
    ~idle_timeout:(Config.idle_timeout ()) ()
