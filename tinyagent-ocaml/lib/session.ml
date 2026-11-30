(* Session: one append-only JSONL file per session. Entry shapes per SPEC →
   Data model. There is no sidecar: static facts come from the
   `session_start` line, everything else is derived by scanning the log. *)

type entry =
  | Session_start of { cwd : string; agent : string; model : string }
  | Msg of {
      role : string;
      agent : string;
      content : Yojson.Safe.t;      (* already-serialized list of content blocks *)
      usage : Types.usage option;
      stop_reason : string option;
    }
  | Tool_use of { agent : string; call_id : string; name : string; input : Yojson.Safe.t }
  | Tool_result of {
      agent : string;
      call_id : string;
      is_error : bool;
      content : string;
      truncated : bool;
      original_bytes : int;
    }
  | Delegate_start of { from_ : string; to_ : string; parent_call_id : string; brief : string }
  | Delegate_end of { from_ : string; to_ : string; parent_call_id : string; summary : string }

let entry_to_yojson (e : entry) : Yojson.Safe.t =
  let head ty = [ "type", `String ty; "id", `String (Util.ulid ()); "ts", `String (Util.iso_now ()) ] in
  let s v = `String v in
  match e with
  | Session_start { cwd; agent; model } ->
      `Assoc (head "session_start" @ [ "cwd", s cwd; "agent", s agent; "model", s model ])
  | Msg { role; agent; content; usage; stop_reason } ->
      `Assoc (List.concat [
        head "message";
        [ "role", s role; "agent", s agent; "content", content ];
        Option.fold ~none:[] ~some:(fun u -> [ "usage", Types.usage_to_yojson u ]) usage;
        Option.fold ~none:[] ~some:(fun r -> [ "stop_reason", s r ]) stop_reason;
      ])
  | Tool_use { agent; call_id; name; input } ->
      `Assoc (head "tool_use" @ [ "agent", s agent; "call_id", s call_id;
                                  "name", s name; "input", input ])
  | Tool_result { agent; call_id; is_error; content; truncated; original_bytes } ->
      `Assoc (head "tool_result" @ [
        "agent", s agent; "call_id", s call_id; "is_error", `Bool is_error;
        "content", s content; "truncated", `Bool truncated;
        "original_bytes", `Int original_bytes ])
  | Delegate_start { from_; to_; parent_call_id; brief } ->
      `Assoc (head "delegate_start" @ [ "from", s from_; "to", s to_;
                                        "parent_call_id", s parent_call_id; "brief", s brief ])
  | Delegate_end { from_; to_; parent_call_id; summary } ->
      `Assoc (head "delegate_end" @ [ "from", s from_; "to", s to_;
                                      "parent_call_id", s parent_call_id; "summary", s summary ])

type t = {
  id : string;
  path : string;
  cwd : string;                       (* from session_start *)
  start_agent : string;               (* from session_start *)
  mutable last_usage : Types.usage;   (* latest assistant usage: the context in use *)
}

let path_for id = Filename.concat (Util.sessions_dir ()) (id ^ ".jsonl")

let append (s : t) (e : entry) : unit =
  Util.append_line s.path (Yojson.Safe.to_string (entry_to_yojson e));
  match e with
  | Msg { usage = Some u; _ } when u.input_tokens > 0 -> s.last_usage <- u
  | _ -> ()

let create ~cwd ~agent ~model () : t =
  Util.ensure_sessions_dir ();
  let id = Util.ulid () in
  let s = { id; path = path_for id; cwd; start_agent = agent; last_usage = Types.zero_usage } in
  append s (Session_start { cwd; agent; model });
  s

let parse_lines path =
  Util.read_lines path
  |> List.filter_map (fun line ->
       if line = "" then None else try Some (Yojson.Safe.from_string line) with _ -> None)

let load_entries (s : t) : Yojson.Safe.t list =
  if Sys.file_exists s.path then parse_lines s.path else []

let str k j = match Yojson.Safe.Util.member k j with `String v -> v | _ -> ""

(* Resume from the .jsonl alone: cwd/agent from the first line, the latest
   usage from one pass over the rest. *)
let resume id : t option =
  let path = path_for id in
  if not (Sys.file_exists path) then None
  else
    match parse_lines path with
    | first :: rest when str "type" first = "session_start" ->
        let last_usage =
          List.fold_left (fun acc j ->
            match Yojson.Safe.Util.member "usage" j with
            | `Assoc _ as u when str "type" j = "message" ->
                let u = Types.usage_of_log u in
                if u.input_tokens > 0 then u else acc
            | _ -> acc) Types.zero_usage rest in
        Some { id; path; cwd = str "cwd" first; start_agent = str "agent" first; last_usage }
    | _ -> None

(* The agent of the latest top-level user message, else session_start's. *)
let last_user_agent (s : t) : string =
  List.fold_left (fun acc j ->
    if str "type" j = "message" && str "role" j = "user" && str "agent" j <> ""
    then str "agent" j else acc) s.start_agent (load_entries s)

(* Most recent session by mtime. *)
let find_last () : string option =
  let dir = Util.sessions_dir () in
  if not (Sys.file_exists dir) then None
  else
    Sys.readdir dir |> Array.to_list
    |> List.filter (Util.ends_with ~suffix:".jsonl")
    |> List.map (fun f -> ((Unix.stat (Filename.concat dir f)).st_mtime, Filename.chop_suffix f ".jsonl"))
    |> List.sort (fun (a, _) (b, _) -> compare b a)
    |> function (_, id) :: _ -> Some id | [] -> None

(* Rebuild [agent]'s conversation from the log (SPEC → Rebuilding a request).

   - Only entries tagged with [agent] are taken.
   - Entries between `delegate_start` and `delegate_end` are dropped (rule 1;
     they carry the sub-agent's tag anyway). A delegate that died mid-run
     leaves no `delegate_end`, so the next top-level user message resets.
   - Assistant `message` entries already carry their tool_use blocks, so the
     standalone `tool_use` entries are skipped.
   - The remaining repairs (rules 2–5) happen per request in Provider. *)
let reconstruct_messages ~(agent : Config.agent_kind) (s : t) : Types.message list =
  let open Yojson.Safe.Util in
  let me = Config.agent_kind_to_string agent in
  let depth = ref 0 in
  let mine j = match str "agent" j with "" -> true | a -> a = me in  (* untagged legacy *)
  let step acc j =
    match str "type" j with
    | "delegate_start" -> incr depth; acc
    | "delegate_end" -> depth := max 0 (!depth - 1); acc
    | "message" when !depth > 0 && str "role" j = "user" && mine j ->
        depth := 0;
        { Types.role = User; agent;
          content = member "content" j |> to_list |> List.map Types.content_block_of_yojson } :: acc
    | _ when !depth > 0 || not (mine j) -> acc
    | "message" ->
        let role = Types.role_of_string (str "role" j) in
        let content = member "content" j |> to_list |> List.map Types.content_block_of_yojson in
        { Types.role; agent; content } :: acc
    | "tool_result" ->
        let block = Types.mk_tool_result ~call_id:(str "call_id" j) ~content:(str "content" j)
            ~is_error:(try member "is_error" j |> to_bool with _ -> false) in
        (match acc with
         | ({ Types.role = User; content = Types.Tool_result _ :: _; _ } as prev) :: rest ->
             { prev with content = prev.content @ [ block ] } :: rest
         | _ -> { Types.role = User; agent; content = [ block ] } :: acc)
    | _ -> acc
  in
  load_entries s
  |> List.fold_left (fun acc j -> try step acc j with _ -> acc) []
  |> List.rev
