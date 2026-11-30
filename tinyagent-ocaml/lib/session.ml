(* Session: one append-only JSONL file per session. Entry shapes per SPEC →
   Data model. There is no sidecar: static facts come from the
   `session_start` line, everything else is derived by scanning the log. *)

type entry =
  | Session_start of { cwd : string; git_branch : string option; agent : string; model : string }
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
  | Session_start { cwd; git_branch; agent; model } ->
      `Assoc (head "session_start" @ [
        "cwd", s cwd;
        "git_branch", Option.fold ~none:`Null ~some:s git_branch;
        "agent", s agent; "model", s model ])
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
  agent : string;                     (* from session_start: the session's one agent *)
}

let path_for id = Filename.concat (Util.sessions_dir ()) (id ^ ".jsonl")

let append (s : t) (e : entry) : unit =
  Util.append_line s.path (Yojson.Safe.to_string (entry_to_yojson e))

let create ~cwd ~agent ~model () : t =
  Util.ensure_sessions_dir ();
  let id = Util.ulid () in
  let s = { id; path = path_for id; cwd; agent } in
  append s (Session_start { cwd; git_branch = Util.git_branch (); agent; model });
  s

(* Parsed entries with their raw line. Unparseable lines are skipped, so an
   entry's position in this list is its read_history index. *)
let parse_lines path =
  Util.read_lines path
  |> List.filter_map (fun line ->
       if line = "" then None else try Some (line, Yojson.Safe.from_string line) with _ -> None)

let load_raw (s : t) = if Sys.file_exists s.path then parse_lines s.path else []
let last_index (s : t) = List.length (load_raw s) - 1
let load_entries (s : t) : Yojson.Safe.t list = List.map snd (load_raw s)

let str k j = match Yojson.Safe.Util.member k j with `String v -> v | _ -> ""

(* Resume from the .jsonl alone: cwd and agent come from the first line. *)
let resume id : t option =
  let path = path_for id in
  if not (Sys.file_exists path) then None
  else
    match parse_lines path with
    | (_, first) :: _ when str "type" first = "session_start" ->
        Some { id; path; cwd = str "cwd" first; agent = str "agent" first }
    | _ -> None

(* Usage of [agent]'s most recent assistant message (status line). *)
let last_usage ~(agent : Config.agent_kind) (s : t) : Types.usage =
  let me = Config.agent_kind_to_string agent in
  List.fold_left (fun acc j ->
    match Yojson.Safe.Util.member "usage" j with
    | `Assoc _ as u when str "type" j = "message" && str "agent" j = me -> Types.usage_of_log u
    | _ -> acc) Types.zero_usage (load_entries s)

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

(* An entry that goes into [agent]'s request: its log index, its token
   estimate (SPEC → Safe buffer: ceil(bytes of the JSON line / 4)) and the
   parsed JSON. *)
type request_entry = { index : int; tokens : int; json : Yojson.Safe.t }

(* [agent]'s entries, oldest first (SPEC → Rebuilding a request).

   - Messages and tool results tagged with [agent].
   - The sub-agent's user turn is the tagged user message logged right after
     its `delegate_start`. Sessions written before that message existed
     have none: then the `delegate_start` addressed to [agent] stands in.
   - Untagged legacy entries count only outside delegate spans (rule 1).
   - Standalone `tool_use` entries are skipped: the assistant message
     already carries its calls. *)
let request_entries ~(agent : Config.agent_kind) (s : t) : request_entry list =
  let me = Config.agent_kind_to_string agent in
  let depth = ref 0 in
  let raw = Array.of_list (load_raw s) in
  let user_msg_follows index =
    index + 1 < Array.length raw
    && (let j = snd raw.(index + 1) in
        str "type" j = "message" && str "role" j = "user" && str "agent" j = me) in
  Array.to_list raw
  |> List.mapi (fun index (line, json) -> (index, line, json))
  |> List.filter_map (fun (index, line, json) ->
       let keep = match str "type" json with
         | "delegate_start" -> incr depth; str "to" json = me && not (user_msg_follows index)
         | "delegate_end" -> depth := max 0 (!depth - 1); false
         | "message" | "tool_result" ->
             (match str "agent" json with "" -> !depth = 0 | a -> a = me)
         | _ -> false in
       if keep then Some { index; tokens = (String.length line + 3) / 4; json } else None)

(* A user turn a request may start with (rule 0). *)
let is_user_turn (e : request_entry) =
  match str "type" e.json with
  | "delegate_start" -> true
  | "message" -> str "role" e.json = "user"
  | _ -> false

(* Entries → provider-neutral messages; consecutive tool results share one
   user message. Rules 2–5 are applied per request in Provider. *)
let to_messages ~(agent : Config.agent_kind) (entries : request_entry list) : Types.message list =
  let open Yojson.Safe.Util in
  let step acc { json = j; _ } =
    match str "type" j with
    | "delegate_start" -> (* legacy sessions only, see [request_entries] *)
        { Types.role = User; agent; content = [ Text (str "brief" j) ] } :: acc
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
  List.fold_left (fun acc e -> try step acc e with _ -> acc) [] entries |> List.rev
