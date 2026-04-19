(* Anthropic messages.create — both non-streaming and streaming.

   Event shapes (Anthropic SSE):
     event: message_start        data: {type:"message_start", message:{...usage...}}
     event: content_block_start  data: {type, index, content_block:{type,...}}
     event: content_block_delta  data: {type, index, delta:{type, text?, partial_json?}}
     event: content_block_stop   data: {...}
     event: message_delta        data: {type, delta:{stop_reason,...}, usage:{out}}
     event: message_stop         data: {...}
     event: ping                 — ignore
*)

(* Content block -> Anthropic JSON (on the outgoing request). *)
let content_block_out (cb : Types.content_block) : Yojson.Safe.t =
  Types.content_block_to_yojson cb

(* Build messages array in Anthropic shape. *)
let messages_out (msgs : Types.message list) : Yojson.Safe.t =
  `List (List.map (fun (m : Types.message) ->
    `Assoc [
      "role", `String (Types.role_to_string m.role);
      "content", `List (List.map content_block_out m.content);
    ]) msgs)

(* Tools sent in the request — Anthropic format. *)
let tools_out (tools : (string * string * Yojson.Safe.t) list) : Yojson.Safe.t =
  `List (List.map (fun (name, desc, schema) ->
    `Assoc [
      "name", `String name;
      "description", `String desc;
      "input_schema", schema;
    ]) tools)

let build_body ~system ~messages ~tools ~model ~max_tokens ~stream : Yojson.Safe.t =
  let base = [
    "model", `String model;
    "max_tokens", `Int max_tokens;
    "system", `String system;
    "messages", messages_out messages;
  ] in
  let base = match tools with
    | [] -> base
    | ts -> base @ [ "tools", tools_out ts ]
  in
  let base = if stream then base @ [ "stream", `Bool true ] else base in
  `Assoc base

(* Common headers. *)
let headers () =
  match Config.anthropic_key () with
  | None -> failwith "ANTHROPIC_API_KEY not set"
  | Some k ->
      [ "x-api-key", k;
        "anthropic-version", Config.anthropic_version;
        "accept", "application/json" ]

(* Non-streaming. Returns raw JSON response body + HTTP status. *)
let create_once ~system ~messages ~tools ~model ~max_tokens : int * string =
  let url = Config.anthropic_base () ^ "/v1/messages" in
  let body = build_body ~system ~messages ~tools ~model ~max_tokens ~stream:false in
  let body_s = Yojson.Safe.to_string body in
  Http.post_json ~url ~headers:(headers ()) ~body:body_s

(* Streaming. Invokes [on_delta] for each Types.delta. *)
(* Accumulates partial JSON for tool_use input (they arrive as input_json_delta chunks). *)

type tool_use_pending = { mutable name : string; mutable id : string; mutable input_buf : Buffer.t }

let stream ~system ~messages ~tools ~model ~max_tokens ~on_delta ~(cancel : bool ref) : int =
  let url = Config.anthropic_base () ^ "/v1/messages" in
  let body = build_body ~system ~messages ~tools ~model ~max_tokens ~stream:true in
  let body_s = Yojson.Safe.to_string body in
  let headers = ("accept", "text/event-stream") :: (headers ()) in
  let pending : (int, tool_use_pending) Hashtbl.t = Hashtbl.create 4 in
  let handle_event (ev : Sse.event) =
    if ev.name = Some "ping" then ()
    else
      let j = try Yojson.Safe.from_string ev.data with _ -> `Null in
      if j = `Null then ()
      else
        let open Yojson.Safe.Util in
        let t = try member "type" j |> to_string with _ -> "" in
        match t with
        | "message_start" ->
            on_delta (Types.D_message_start)
        | "content_block_start" ->
            let idx = try member "index" j |> to_int with _ -> 0 in
            let cb = member "content_block" j in
            (match member "type" cb |> to_string with
             | "tool_use" ->
                 let id = member "id" cb |> to_string in
                 let name = member "name" cb |> to_string in
                 Hashtbl.replace pending idx
                   { name; id; input_buf = Buffer.create 64 };
                 on_delta (Types.D_tool_use_start { call_id = id; name })
             | "text" -> ()
             | _ -> ())
        | "content_block_delta" ->
            let idx = try member "index" j |> to_int with _ -> 0 in
            let d = member "delta" j in
            (match member "type" d |> to_string with
             | "text_delta" ->
                 let text = member "text" d |> to_string in
                 on_delta (Types.D_text text)
             | "thinking_delta" ->
                 let text = try member "thinking" d |> to_string with _ -> "" in
                 on_delta (Types.D_thinking text)
             | "input_json_delta" ->
                 let pj = member "partial_json" d |> to_string in
                 (match Hashtbl.find_opt pending idx with
                  | Some p ->
                      Buffer.add_string p.input_buf pj;
                      on_delta (Types.D_tool_use_input_delta
                                  { call_id = p.id; json_chunk = pj })
                  | None -> ())
             | _ -> ())
        | "content_block_stop" ->
            on_delta (Types.D_content_block_stop)
        | "message_delta" ->
            let d = member "delta" j in
            let sr = try member "stop_reason" d |> to_string |> Types.stop_reason_of_string
                     with _ -> Types.Unknown "" in
            let u  = try Types.usage_of_yojson (member "usage" j) with _ -> Types.zero_usage in
            on_delta (Types.D_message_stop { stop_reason = sr; usage = u })
        | "message_stop" -> ()
        | "error" ->
            let msg = try member "error" j |> member "message" |> to_string
                      with _ -> Yojson.Safe.to_string j in
            on_delta (Types.D_error msg)
        | _ -> ()
  in
  let p = Sse.create ~on_event:handle_event in
  let on_chunk s = Sse.feed p s in
  Http.post_json_stream ~url ~headers ~body:body_s ~on_chunk ~cancel

(* Parse a non-streaming response body into a list of content blocks +
   stop_reason + usage. *)
let parse_response (body : string) : Types.content_block list * Types.stop_reason * Types.usage =
  let j = Yojson.Safe.from_string body in
  let open Yojson.Safe.Util in
  let blocks = member "content" j |> to_list |> List.map Types.content_block_of_yojson in
  let sr = try member "stop_reason" j |> to_string |> Types.stop_reason_of_string
           with _ -> Types.Unknown "" in
  let u  = try Types.usage_of_yojson (member "usage" j) with _ -> Types.zero_usage in
  (blocks, sr, u)
