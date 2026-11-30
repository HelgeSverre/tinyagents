(* One interface, two wire formats. The rest of the program talks only to
   this module, in provider-neutral (Anthropic-shaped) messages. *)

module type WIRE = sig
  val stream :
    Types.request -> on_delta:(Types.delta -> unit) -> cancel:bool ref -> Http.response
  val create_once : max_tokens:int -> Types.request -> Http.response
end

let wire : Config.provider -> (module WIRE) = function
  | Openai -> (module Openai)
  | Anthropic -> (module Anthropic)

(* ---- history repair (SPEC → Rebuilding a request from the log) ----
   Both APIs 400 on malformed tool history, and a crashed or cancelled turn
   or a safe-buffer cut leaves it malformed. Repair in the request only:

   2. a tool_use without a result gets a synthetic error result;
   3. a tool_result whose tool_use isn't in the request is removed;
   4. duplicate call_ids: keep the first;
   5. consecutive same-role messages merge, and a turn's tool results lead
      the following user message (required by Anthropic, harmless on
      Chat Completions, where they become separate `tool` messages).
   Rule 1 (delegate spans) is applied when the log is read. *)

let interrupted call_id =
  Types.mk_tool_result ~call_id ~content:"[tool call interrupted: no result recorded]"
    ~is_error:true

let merge_same_role (msgs : Types.message list) =
  List.fold_left (fun acc (m : Types.message) ->
    match m.content, acc with
    | [], _ -> acc
    | _, (prev : Types.message) :: rest when prev.role = m.role ->
        { prev with content = prev.content @ m.content } :: rest
    | _ -> m :: acc) [] msgs
  |> List.rev

let sanitize (msgs : Types.message list) : Types.message list =
  let visible : Types.content_block -> bool = function
    | Thinking _ -> false
    | Text s -> s <> ""
    | Tool_use _ | Tool_result _ -> true in
  let msgs =
    List.map (fun (m : Types.message) -> { m with content = List.filter visible m.content }) msgs
    |> merge_same_role
    |> (* the conversation must open with a user turn *)
       let rec drop = function { Types.role = Assistant; _ } :: r -> drop r | l -> l in drop
  in
  let seen_use = Hashtbl.create 16 and answered = Hashtbl.create 16 in
  (* [pending]: the call ids of the previous assistant turn, in order. *)
  let rec walk pending acc = function
    | [] when pending = [] -> List.rev acc
    | [] ->
        let agent = match acc with (p : Types.message) :: _ -> p.agent | [] -> Config.Coder in
        walk pending acc [ { Types.role = User; agent; content = [] } ]
    | (m : Types.message) :: rest ->
        match m.role with
        | Assistant ->
            let content = List.filter (fun (b : Types.content_block) ->
              match b with
              | Tool_use { call_id; _ } when Hashtbl.mem seen_use call_id -> false
              | Tool_use { call_id; _ } -> Hashtbl.replace seen_use call_id (); true
              | Tool_result _ -> false
              | _ -> true) m.content in
            let calls = List.filter_map (fun (b : Types.content_block) ->
              match b with Tool_use { call_id; _ } -> Some call_id | _ -> None) content in
            walk calls ({ m with content } :: acc) rest
        | User ->
            let results, other = List.partition (fun (b : Types.content_block) ->
              match b with Tool_result _ -> true | _ -> false) m.content in
            let results = List.filter (fun (b : Types.content_block) ->
              match b with
              | Tool_result { call_id; _ }
                when List.mem call_id pending && not (Hashtbl.mem answered call_id) ->
                  Hashtbl.replace answered call_id (); true
              | _ -> false) results in
            let missing = List.filter (fun id -> not (Hashtbl.mem answered id)) pending in
            List.iter (fun id -> Hashtbl.replace answered id ()) missing;
            let content = results @ List.map interrupted missing @ other in
            walk [] ({ m with content } :: acc) rest
  in
  walk [] [] msgs |> merge_same_role

(* ---- errors ---- *)

let error_message ?(provider = Config.Openai) (r : Http.response) : string option =
  let from_body () =
    match Yojson.Safe.from_string r.body with
    | exception _ -> None
    | j -> Yojson.Safe.Util.(try Some (member "error" j |> member "message" |> to_string)
                             with _ -> None)
  in
  if r.cancelled then None
  else if r.idle_timed_out then
    Some (Printf.sprintf "no data from %s for %ds"
            (Config.provider_to_string provider) (Config.idle_timeout ()))
  else if r.status = 0 || (r.status < 400 && r.curl_exit <> 0) then
    Some (Printf.sprintf "transport error (curl exit %d): %s" r.curl_exit r.curl_error)
  else if r.status >= 400 then
    Some (match from_body () with
          | Some m -> Printf.sprintf "HTTP %d: %s" r.status m
          | None -> Printf.sprintf "HTTP %d: %s" r.status
                      (Util.truncate_preview ~max_bytes:500 r.body))
  else None

let stream provider (req : Types.request) ~on_delta ~cancel =
  let module W = (val wire provider) in
  W.stream { req with messages = sanitize req.messages } ~on_delta ~cancel

let create_once provider ~max_tokens (req : Types.request) =
  let module W = (val wire provider) in
  W.create_once ~max_tokens { req with messages = sanitize req.messages }
