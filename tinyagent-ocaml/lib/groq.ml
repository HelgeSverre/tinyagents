(* Groq chat completions — OpenAI-compatible SSE.

   Request shape:
     { model, messages: [{role, content}], tools: [...], stream: true }

   SSE:
     data: {"choices":[{"delta":{"content":"...", "tool_calls":[...]}, "finish_reason":null}], ...}
     data: [DONE]
*)

(* Map our content blocks to OpenAI shape.
   OpenAI messages have a different structure: content is usually a string,
   tool_use becomes an assistant message with `tool_calls`, tool_result
   becomes a `role: "tool"` message. *)

let content_blocks_to_text blocks =
  List.filter_map (function Types.Text s -> Some s | _ -> None) blocks
  |> String.concat ""

let message_out (m : Types.message) : Yojson.Safe.t list =
  (* Returns a list because one of our messages may split into multiple
     OpenAI-format messages (e.g. a tool_result). *)
  match m.role with
  | User ->
      (* If it contains tool_results, emit one "tool" message per result. *)
      let tool_results =
        List.filter_map (function
          | Types.Tool_result { call_id; content; _ } -> Some (call_id, content)
          | _ -> None) m.content
      in
      if tool_results <> [] then
        List.map (fun (cid, c) : Yojson.Safe.t ->
          `Assoc [ "role", `String "tool";
                   "tool_call_id", `String cid;
                   "content", `String c ]) tool_results
      else
        let text = content_blocks_to_text m.content in
        [ `Assoc [ "role", `String "user"; "content", `String text ] ]
  | Assistant ->
      let text = content_blocks_to_text m.content in
      let tool_calls =
        List.filter_map (fun (blk : Types.content_block) ->
          match blk with
          | Types.Tool_use { call_id; name; input } ->
              Some (`Assoc [
                "id", `String call_id;
                "type", `String "function";
                "function", `Assoc [
                  "name", `String name;
                  "arguments", `String (Yojson.Safe.to_string input);
                ]
              ])
          | _ -> None) m.content
      in
      let fields = [ "role", `String "assistant" ] in
      let fields =
        if text = "" then fields else fields @ [ "content", `String text ]
      in
      let fields =
        if tool_calls = [] then fields
        else fields @ [ "tool_calls", `List tool_calls ]
      in
      (* Ensure at least one of content / tool_calls is present. *)
      let fields =
        if text = "" && tool_calls = [] then fields @ [ "content", `String "" ]
        else fields
      in
      [ `Assoc fields ]

let messages_out (msgs : Types.message list) : Yojson.Safe.t =
  `List (List.concat_map message_out msgs)

let tools_out (tools : (string * string * Yojson.Safe.t) list) : Yojson.Safe.t =
  `List (List.map (fun (name, desc, schema) : Yojson.Safe.t ->
    `Assoc [
      "type", `String "function";
      "function", `Assoc [
        "name", `String name;
        "description", `String desc;
        "parameters", schema;
      ]
    ]) tools)

let build_body ~system ~messages ~tools ~model ~max_tokens ~stream : Yojson.Safe.t =
  let sys_msg : Yojson.Safe.t =
    `Assoc [ "role", `String "system"; "content", `String system ] in
  let ms = match messages_out messages with
    | `List xs -> xs
    | _ -> []
  in
  let all_msgs : Yojson.Safe.t = `List (sys_msg :: ms) in
  let base = [
    "model", `String model;
    "max_tokens", `Int max_tokens;
    "messages", all_msgs;
  ] in
  let base = match tools with
    | [] -> base
    | ts -> base @ [ "tools", tools_out ts ]
  in
  let base = if stream then base @ [ "stream", `Bool true ] else base in
  `Assoc base

let headers () =
  match Config.groq_key () with
  | None -> failwith "GROQ_API_KEY not set"
  | Some k ->
      [ "authorization", "Bearer " ^ k;
        "accept", "application/json" ]

(* Accumulator for tool_calls — OpenAI streams arguments in fragments. *)
type tool_call_pending = {
  mutable id : string;
  mutable name : string;
  mutable args : Buffer.t;
}

let stream ~system ~messages ~tools ~model ~max_tokens ~on_delta ~(cancel : bool ref) : int =
  let url = Config.groq_base () ^ "/chat/completions" in
  let body = build_body ~system ~messages ~tools ~model ~max_tokens ~stream:true in
  let body_s = Yojson.Safe.to_string body in
  let headers = ("accept", "text/event-stream") :: (headers ()) in
  let pending : (int, tool_call_pending) Hashtbl.t = Hashtbl.create 4 in
  let final_stop = ref Types.End_turn in
  let final_usage = ref Types.zero_usage in
  let handle_event (ev : Sse.event) =
    let d = ev.data in
    if d = "[DONE]" then
      on_delta (Types.D_message_stop { stop_reason = !final_stop; usage = !final_usage })
    else
      let j = try Yojson.Safe.from_string d with _ -> `Null in
      if j = `Null then ()
      else
        let open Yojson.Safe.Util in
        (* Usage sometimes appears on the final chunk. *)
        (try
           let u = member "x_groq" j |> member "usage" in
           final_usage := {
             input_tokens  = (try member "prompt_tokens" u |> to_int with _ -> 0);
             output_tokens = (try member "completion_tokens" u |> to_int with _ -> 0);
             cache_read    = 0;
           }
         with _ -> ());
        (try
           let u = member "usage" j in
           final_usage := {
             input_tokens  = (try member "prompt_tokens" u |> to_int with _ -> 0);
             output_tokens = (try member "completion_tokens" u |> to_int with _ -> 0);
             cache_read    = 0;
           }
         with _ -> ());
        let choices = try member "choices" j |> to_list with _ -> [] in
        List.iter (fun ch ->
          let delta = try member "delta" ch with _ -> `Null in
          (match delta with
           | `Null -> ()
           | _ ->
               (match member "content" delta with
                | `String s when s <> "" -> on_delta (Types.D_text s)
                | _ -> ());
               (match member "tool_calls" delta with
                | `List tcs ->
                    List.iter (fun tc ->
                      let idx = try member "index" tc |> to_int with _ -> 0 in
                      let p =
                        match Hashtbl.find_opt pending idx with
                        | Some p -> p
                        | None ->
                            let p = { id = ""; name = ""; args = Buffer.create 64 } in
                            Hashtbl.add pending idx p; p
                      in
                      (match member "id" tc with
                       | `String s when s <> "" -> p.id <- s
                       | _ -> ());
                      let fn = try member "function" tc with _ -> `Null in
                      (match fn with
                       | `Null -> ()
                       | _ ->
                           (match member "name" fn with
                            | `String s when s <> "" ->
                                p.name <- s;
                                if p.id <> "" then
                                  on_delta (Types.D_tool_use_start
                                              { call_id = p.id; name = s })
                            | _ -> ());
                           (match member "arguments" fn with
                            | `String s when s <> "" ->
                                Buffer.add_string p.args s;
                                if p.id <> "" then
                                  on_delta (Types.D_tool_use_input_delta
                                              { call_id = p.id; json_chunk = s })
                            | _ -> ()))
                    ) tcs
                | _ -> ()));
          (match member "finish_reason" ch with
           | `String s ->
               final_stop :=
                 (match s with
                  | "stop" -> Types.End_turn
                  | "tool_calls" -> Types.Tool_use
                  | "length" -> Types.Max_tokens
                  | _ -> Types.Unknown s)
           | _ -> ())
        ) choices
  in
  let p = Sse.create ~on_event:handle_event in
  let on_chunk s = Sse.feed p s in
  Http.post_json_stream ~url ~headers ~body:body_s ~on_chunk ~cancel

(* Non-streaming, for debug-prompt. *)
let create_once ~system ~messages ~tools ~model ~max_tokens : int * string =
  let url = Config.groq_base () ^ "/chat/completions" in
  let body = build_body ~system ~messages ~tools ~model ~max_tokens ~stream:false in
  let body_s = Yojson.Safe.to_string body in
  Http.post_json ~url ~headers:(headers ()) ~body:body_s
