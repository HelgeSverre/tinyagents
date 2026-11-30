(* One interface, two wire formats. The rest of the program talks only to
   this module, in provider-neutral (Anthropic-shaped) messages. *)

module type WIRE = sig
  val stream :
    Types.request -> on_delta:(Types.delta -> unit) -> cancel:bool ref -> Http.response
  val create_once : Types.request -> Http.response
end

let wire : Config.provider -> (module WIRE) = function
  | Openai -> (module Openai)
  | Anthropic -> (module Anthropic)

(* ---- history repair ----
   Both APIs 400 on a tool_use without its tool_result (or vice versa), and
   the log can contain either: a turn aborted by an error, or the safe buffer
   cutting between a call and its result. Repair once, here, for both. *)

let tool_ids (msgs : Types.message list) =
  let uses = Hashtbl.create 16 and results = Hashtbl.create 16 in
  List.iter (fun (m : Types.message) ->
    List.iter (fun (b : Types.content_block) ->
      match b with
      | Tool_use { call_id; _ } -> Hashtbl.replace uses call_id ()
      | Tool_result { call_id; _ } -> Hashtbl.replace results call_id ()
      | _ -> ()) m.content) msgs;
  (uses, results)

let sanitize (msgs : Types.message list) : Types.message list =
  let uses, results = tool_ids msgs in
  let seen = Hashtbl.create 16 in
  let keep : Types.content_block -> bool = function
    | Thinking _ -> false
    | Text s -> s <> ""
    | Tool_use { call_id; _ } ->
        Hashtbl.mem results call_id && not (Hashtbl.mem seen call_id)
        && (Hashtbl.replace seen call_id (); true)
    | Tool_result { call_id; _ } -> Hashtbl.mem uses call_id
  in
  let is_result : Types.content_block -> bool = function Tool_result _ -> true | _ -> false in
  let merged =
    List.fold_left (fun acc (m : Types.message) ->
      match List.filter keep m.content, acc with
      | [], _ -> acc
      | content, (prev : Types.message) :: rest when prev.role = m.role ->
          { prev with content = prev.content @ content } :: rest
      | content, _ -> { m with content } :: acc) [] msgs
    |> List.rev_map (fun (m : Types.message) ->
         (* tool_result blocks must lead their user message *)
         let res, other = List.partition is_result m.content in
         { m with content = res @ other })
  in
  (* the conversation must open with a user turn *)
  let rec drop_leading = function
    | ({ Types.role = Assistant; _ } :: rest) -> drop_leading rest
    | l -> l
  in
  drop_leading merged

(* ---- errors ---- *)

let error_message (r : Http.response) : string option =
  let from_body () =
    match Yojson.Safe.from_string r.body with
    | exception _ -> None
    | j -> Yojson.Safe.Util.(try Some (member "error" j |> member "message" |> to_string)
                             with _ -> None)
  in
  if r.curl_exit = -1 then None                     (* cancelled *)
  else if r.status = 0 then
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

let create_once provider (req : Types.request) =
  let module W = (val wire provider) in
  W.create_once { req with messages = sanitize req.messages }
